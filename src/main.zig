//! i3status-zig — minimal i3bar status generator for swaybar, in pure Zig.

const std = @import("std");
const Io = std.Io;
const config = @import("config.zig");
const protocol = @import("protocol.zig");
const blocks = @import("blocks.zig");
const actions = @import("actions.zig");
const sway = @import("sway.zig");
const popup = @import("popup/manager.zig");
const centered_mod = @import("centered/centered.zig");
const bluetooth = @import("bluetooth.zig");

pub const version = "0.1.7";

var stop_requested: std.atomic.Value(bool) = .init(false);

fn onSignal(_: std.posix.SIG) callconv(.c) void {
    stop_requested.store(true, .seq_cst);
}

fn nowMs(io: Io) i64 {
    return Io.Clock.awake.now(io).toMilliseconds();
}

const Cli = struct {
    config_path: ?[]const u8 = null,
    show_help: bool = false,
    show_version: bool = false,
    calendar: bool = false,
};

fn parseCli(args: []const [:0]const u8) !Cli {
    var cli: Cli = .{};
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const arg: []const u8 = args[i];
        if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            cli.show_help = true;
        } else if (std.mem.eql(u8, arg, "--version") or std.mem.eql(u8, arg, "-V")) {
            cli.show_version = true;
        } else if (std.mem.eql(u8, arg, "--config") or std.mem.eql(u8, arg, "-c")) {
            i += 1;
            if (i >= args.len) return error.MissingConfigPath;
            cli.config_path = args[i];
        } else if (std.mem.startsWith(u8, arg, "--config=")) {
            cli.config_path = arg["--config=".len..];
        } else if (std.mem.eql(u8, arg, "--calendar")) {
            cli.calendar = true;
        } else {
            return error.UnknownArgument;
        }
    }
    return cli;
}

const help_text =
    \\i3status-zig — minimal i3bar status generator for swaybar
    \\
    \\Usage: i3status-zig [OPTIONS]
    \\
    \\Options:
    \\  -c, --config PATH   ZON configuration file
    \\  -h, --help          Show this help and exit
    \\  -V, --version       Show version and exit
    \\      --calendar      Open the native calendar popup with the fallback position
    \\
;

fn loadConfig(
    io: Io,
    gpa: std.mem.Allocator,
    config_arena: std.mem.Allocator,
    env: *const std.process.Environ.Map,
    explicit_path: ?[]const u8,
) !config.Config {
    var path_buf: [512]u8 = undefined;
    const path: ?[]const u8 = if (explicit_path) |p| p else blk: {
        if (env.get("XDG_CONFIG_HOME")) |xdg| {
            break :blk std.mem.print(&path_buf, "{s}/i3status-zig/config.zon", .{xdg}) catch null;
        }
        if (env.get("HOME")) |home| {
            break :blk std.mem.print(&path_buf, "{s}/.config/i3status-zig/config.zon", .{home}) catch null;
        }
        break :blk null;
    };
    const p = path orelse return .{};

    const raw = std.Io.Dir.cwd().readFileAlloc(io, p, gpa, .limited(1024 * 1024)) catch |err| {
        if (explicit_path != null) {
            std.debug.print("i3status-zig: cannot read config {s}: {t}\n", .{ p, err });
            return error.ConfigReadFailed;
        }
        return .{};
    };
    defer gpa.free(raw);
    const source = try config_arena.dupeSentinel(u8, raw, 0);
    return config.parseZonAt(gpa, config_arena, source, p) catch |err| {
        std.debug.print("i3status-zig: invalid config {s}\n", .{p});
        return err;
    };
}

fn emitStatus(out: *Io.Writer, states: []blocks.BlockState, cfg: *const config.Config) !void {
    var arr: [64]protocol.Block = undefined;
    var n: usize = 0;
    for (states) |*state| {
        if (state.cfg.centered) continue;
        state.appendBlocks(&arr, &n, &cfg.theme);
    }
    try protocol.writeStatus(out, arr[0..n]);
}

fn processClickEvent(
    io: Io,
    gpa: std.mem.Allocator,
    env: *const std.process.Environ.Map,
    cfg: *const config.Config,
    states: []blocks.BlockState,
    popups: *popup.Manager,
    event: protocol.ClickEvent,
    now: i64,
) void {
    const outcome = actions.dispatch(io, gpa, env, cfg, event);
    if (outcome.refresh_keyboard) {
        for (states) |*state| {
            if (state.cfg.kind == .keyboard) state.next_due_ms = now;
        }
    }
    if (outcome.popup_request) |req| popups.toggle(req);
}

fn pumpClickLines(
    io: Io,
    gpa: std.mem.Allocator,
    env: *const std.process.Environ.Map,
    cfg: *const config.Config,
    states: []blocks.BlockState,
    popups: *popup.Manager,
    line_buf: []u8,
    line_len: *usize,
    now: i64,
) void {
    while (std.mem.findScalar(u8, line_buf[0..line_len.*], '\n')) |idx| {
        const line = line_buf[0..idx];
        const parsed = protocol.parseClickLine(gpa, line) catch null;
        const consumed = idx + 1;
        const remaining = line_len.* - consumed;
        if (remaining > 0) std.mem.copyForwards(u8, line_buf[0..remaining], line_buf[consumed..line_len.*]);
        line_len.* = remaining;

        if (parsed) |p_val| {
            var p = p_val;
            defer p.deinit();
            processClickEvent(io, gpa, env, cfg, states, popups, p.event, now);
        }
    }
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const gpa = init.gpa;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    const env = init.environ_map;

    const cli = parseCli(args) catch |err| {
        switch (err) {
            error.MissingConfigPath => std.debug.print("i3status-zig: --config requires a path\n", .{}),
            error.UnknownArgument => std.debug.print("i3status-zig: unknown argument\n", .{}),
        }
        std.debug.print("{s}", .{help_text});
        std.process.exit(1);
    };
    if (cli.show_help) {
        var buf: [256]u8 = undefined;
        var fw = Io.File.stdout().writerStreaming(io, &buf);
        try fw.interface.writeAll(help_text);
        try fw.interface.flush();
        return;
    }
    if (cli.show_version) {
        var buf: [128]u8 = undefined;
        var fw = Io.File.stdout().writerStreaming(io, &buf);
        try fw.interface.print("i3status-zig {s}\n", .{version});
        try fw.interface.flush();
        return;
    }

    var config_arena_inst = std.heap.ArenaAllocator.init(gpa);
    defer config_arena_inst.deinit();
    const cfg = loadConfig(io, gpa, config_arena_inst.allocator(), env, cli.config_path) catch |err| {
        if (err == error.OutOfMemory) return err;
        std.process.exit(1);
    };

    if (cli.calendar) {
        const req = actions.fallbackPopupRequest(io, gpa, env, &cfg, .calendar) orelse return;
        var cal_popup = popup.Manager.init(io, gpa, env, &cfg, null);
        defer cal_popup.deinit();
        cal_popup.toggle(req);
        cal_popup.runUntilClosed();
        return;
    }

    const act: std.posix.Sigaction = .{
        .handler = .{ .handler = onSignal },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    std.posix.sigaction(std.posix.SIG.TERM, &act, null);
    std.posix.sigaction(std.posix.SIG.INT, &act, null);

    var bt_service: ?*bluetooth.Service = null;
    if (bluetooth.Service.hasBlock(&cfg)) {
        bt_service = bluetooth.Service.create(io, gpa, &cfg) catch |err| blk: {
            std.debug.print("i3status-zig: bluetooth service failed: {s}\n", .{@errorName(err)});
            break :blk null;
        };
    }
    defer if (bt_service) |svc| svc.destroy();

    const states = try blocks.initStates(gpa, &cfg);
    defer gpa.free(states);

    var popups = popup.Manager.init(io, gpa, env, &cfg, bt_service);
    defer popups.deinit();

    var centered = centered_mod.Manager.init(io, gpa, env, &cfg);
    defer centered.deinit();

    var sway_sub: ?sway.Subscription = null;
    defer if (sway_sub) |*sub| sub.close(io);
    var next_sway_attempt_ms: i64 = 0;

    if (env.get("SWAYSOCK")) |sock| {
        sway_sub = sway.subscribeInputs(gpa, io, sock, 300) catch null;
    }

    const start_ms = nowMs(io);
    for (states) |*state| {
        state.refresh(io, gpa, env, bt_service);
        state.next_due_ms = start_ms + state.interval_ms;
        if (state.cfg.centered) centered.update(state);
    }
    var last_bt_rev: u64 = if (bt_service) |svc| svc.revision() else 0;

    var stdout_buffer: [8192]u8 = undefined;
    var file_writer = Io.File.stdout().writerStreaming(io, &stdout_buffer);
    const out = &file_writer.interface;

    try protocol.writeHeader(out);
    try out.flush();
    try protocol.writeBodyOpen(out);
    emitStatus(out, states, &cfg) catch return;
    try out.flush();

    var line_buf: [8192]u8 = undefined;
    var line_len: usize = 0;

    while (!stop_requested.load(.seq_cst)) {
        var now = nowMs(io);

        if (sway_sub == null and now >= next_sway_attempt_ms) {
            if (env.get("SWAYSOCK")) |sock| {
                sway_sub = sway.subscribeInputs(gpa, io, sock, 300) catch null;
            }
            next_sway_attempt_ms = now + 5000;
        }

        var min_due: i64 = now + 1000;
        for (states) |state| {
            if (state.next_due_ms < min_due) min_due = state.next_due_ms;
        }
        var timeout_i64: i64 = min_due - now;
        if (timeout_i64 < 0) timeout_i64 = 0;
        if (timeout_i64 > 1000) timeout_i64 = 1000;
        var timeout_ms: i32 = @intCast(timeout_i64);
        if (popups.maxPollTimeoutMs()) |cap| {
            if (timeout_ms > cap) timeout_ms = cap;
        }
        if (bt_service != null and timeout_ms > 250) timeout_ms = 250;

        var fds: [4]std.posix.pollfd = undefined;
        var nfds: usize = 0;
        fds[nfds] = .{ .fd = std.posix.STDIN_FILENO, .events = std.posix.POLL.IN, .revents = 0 };
        nfds += 1;
        var sway_idx: ?usize = null;
        if (sway_sub) |*sub| {
            fds[nfds] = .{ .fd = sub.fd(), .events = std.posix.POLL.IN, .revents = 0 };
            sway_idx = nfds;
            nfds += 1;
        }
        var wl_idx: ?usize = null;
        if (popups.pollFd()) |wl_fd| {
            fds[nfds] = .{ .fd = wl_fd, .events = std.posix.POLL.IN, .revents = 0 };
            wl_idx = nfds;
            nfds += 1;
        }
        var centered_idx: ?usize = null;
        if (centered.pollFd()) |cfd| {
            fds[nfds] = .{ .fd = cfd, .events = std.posix.POLL.IN, .revents = 0 };
            centered_idx = nfds;
            nfds += 1;
        }

        const ready = std.posix.poll(fds[0..nfds], timeout_ms) catch |err| {
            if (err == error.SystemResources) continue;
            return err;
        };

        var changed = false;
        if (ready > 0) {
            const stdin_revents = fds[0].revents;
            if (stdin_revents & (std.posix.POLL.IN | std.posix.POLL.HUP | std.posix.POLL.ERR) != 0) {
                var tmp: [2048]u8 = undefined;
                const got = std.posix.read(std.posix.STDIN_FILENO, &tmp) catch 0;
                if (got == 0) break;
                if (line_len + got > line_buf.len) line_len = 0;
                const space = line_buf.len - line_len;
                const take = @min(space, got);
                @memcpy(line_buf[line_len .. line_len + take], tmp[0..take]);
                line_len += take;
                now = nowMs(io);
                pumpClickLines(io, gpa, env, &cfg, states, &popups, &line_buf, &line_len, now);
            }

            if (sway_idx) |idx| {
                const sway_revents = fds[idx].revents;
                if (sway_revents & (std.posix.POLL.IN | std.posix.POLL.HUP | std.posix.POLL.ERR) != 0) {
                    if (sway_sub) |*sub| {
                        sub.drainEvent(gpa, io) catch {
                            sub.close(io);
                            sway_sub = null;
                            next_sway_attempt_ms = now + 1000;
                        };
                    }
                    if (sway_sub != null) {
                        for (states) |*state| {
                            if (state.cfg.kind == .keyboard) state.next_due_ms = now;
                        }
                    }
                }
            }

            if (wl_idx) |idx| {
                const wl_revents = fds[idx].revents;
                if (wl_revents & (std.posix.POLL.IN | std.posix.POLL.HUP | std.posix.POLL.ERR) != 0) {
                    popups.handleEvents();
                }
            }

            if (centered_idx) |idx| {
                const c_revents = fds[idx].revents;
                if (c_revents & (std.posix.POLL.IN | std.posix.POLL.HUP | std.posix.POLL.ERR) != 0) {
                    centered.handleEvents();
                    now = nowMs(io);
                    while (centered.takeClick()) |ev| {
                        processClickEvent(io, gpa, env, &cfg, states, &popups, ev, now);
                    }
                }
            }
        }

        const popup_now = nowMs(io);
        popups.tick(popup_now);

        if (popups.takeSoundDirty()) {
            for (states) |*state| {
                if (state.cfg.kind == .sound) state.next_due_ms = popup_now;
            }
        }
        if (popups.takeRemovableDirty()) {
            for (states) |*state| {
                if (state.cfg.kind == .removable) state.next_due_ms = popup_now;
            }
        }
        if (bt_service) |svc| {
            if (svc.promptActive() and !popups.isKindActive(.bluetooth)) {
                if (actions.fallbackPopupRequest(io, gpa, env, &cfg, .bluetooth)) |req| popups.open(req);
            }
            const rev = svc.revision();
            if (rev != last_bt_rev) {
                last_bt_rev = rev;
                for (states) |*state| {
                    if (state.cfg.kind == .bluetooth) state.next_due_ms = popup_now;
                }
            }
        }

        now = nowMs(io);
        for (states) |*state| {
            if (now >= state.next_due_ms) {
                state.refresh(io, gpa, env, bt_service);
                state.next_due_ms = now + state.interval_ms;
                if (state.cfg.centered) {
                    centered.update(state);
                } else {
                    changed = true;
                }
            }
        }

        if (changed) {
            try out.writeAll(",\n");
            emitStatus(out, states, &cfg) catch return;
            out.flush() catch break;
        }
    }
}

test "version string is semver" {
    var it = std.mem.splitScalar(u8, version, '.');
    var n: usize = 0;
    while (it.next()) |_| n += 1;
    try std.testing.expectEqual(@as(usize, 3), n);
}

test "CLI parsing" {
    const args: []const [:0]const u8 = &.{ "i3status-zig", "--config", "/tmp/x.zon", "--version" };
    const cli = try parseCli(args);
    try std.testing.expectEqualStrings("/tmp/x.zon", cli.config_path.?);
    try std.testing.expect(cli.show_version);
    try std.testing.expectError(error.MissingConfigPath, parseCli(&.{ "i3status-zig", "--config" }));
    try std.testing.expectError(error.UnknownArgument, parseCli(&.{ "i3status-zig", "--nope" }));
}

test {
    _ = @import("protocol.zig");
    _ = @import("config.zig");
    _ = @import("sway.zig");
    _ = @import("blocks.zig");
    _ = @import("actions.zig");
    _ = @import("popup/manager.zig");
    _ = @import("popup/wayland.zig");
    _ = @import("popup/ui.zig");
    _ = @import("widgets/calendar.zig");
    _ = @import("widgets/volume.zig");
    _ = @import("centered/centered.zig");
    _ = @import("widgets/disk.zig");
    _ = @import("widgets/battery.zig");
    _ = @import("widgets/wifi.zig");
    _ = @import("widgets/removable.zig");
    _ = @import("bluetooth.zig");
    _ = @import("widgets/bluetooth.zig");
}
