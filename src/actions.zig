//! Click dispatch: generic external commands with I3S_* geometry env vars,
//! built-in layout switching, and built-in calendar toggle/anchoring.

const std = @import("std");
const Io = std.Io;
const config = @import("config.zig");
const protocol = @import("protocol.zig");
const sway = @import("sway.zig");

pub const Outcome = struct {
    refresh_keyboard: bool = false,
};

pub fn findClickConfig(cfg: *const config.Config, event: protocol.ClickEvent) ?*const config.BlockConfig {
    const ev_name = event.name orelse return null;
    for (cfg.blocks) |*block| {
        if (!std.mem.eql(u8, config.effectiveName(block), ev_name)) continue;
        return block;
    }
    return null;
}

pub fn roundPixels(v: f64) i64 {
    return @intFromFloat(@round(v));
}

/// Builds a child environment containing the parent environment plus I3S_* click
/// geometry variables. Caller owns the returned map and must deinit it.
pub fn buildActionEnv(
    allocator: std.mem.Allocator,
    parent: *const std.process.Environ.Map,
    event: protocol.ClickEvent,
) !std.process.Environ.Map {
    var map: std.process.Environ.Map = .init(allocator);
    errdefer map.deinit();

    const keys = parent.keys();
    const values = parent.values();
    for (keys, values) |key, value| {
        try map.put(key, value);
    }

    var buf: [64]u8 = undefined;
    try map.put("I3S_BLOCK_NAME", event.name orelse "");
    try map.put("I3S_INSTANCE", event.instance orelse "");
    try map.put("I3S_BUTTON", try std.mem.print(&buf, "{d}", .{event.button}));
    if (event.event) |ev| {
        try map.put("I3S_EVENT", try std.mem.print(&buf, "{d}", .{ev}));
    } else {
        try map.put("I3S_EVENT", "");
    }
    try map.put("I3S_X", try std.mem.print(&buf, "{d}", .{roundPixels(event.x)}));
    try map.put("I3S_Y", try std.mem.print(&buf, "{d}", .{roundPixels(event.y)}));
    try map.put("I3S_RELATIVE_X", try std.mem.print(&buf, "{d}", .{roundPixels(event.relative_x)}));
    try map.put("I3S_RELATIVE_Y", try std.mem.print(&buf, "{d}", .{roundPixels(event.relative_y)}));
    try map.put("I3S_WIDTH", try std.mem.print(&buf, "{d}", .{roundPixels(event.width)}));
    try map.put("I3S_HEIGHT", try std.mem.print(&buf, "{d}", .{roundPixels(event.height)}));
    try map.put("I3S_SCALE", try std.mem.print(&buf, "{d}", .{roundPixels(event.scale orelse 1)}));
    try map.put("I3S_CENTER_X", try std.mem.print(&buf, "{d}", .{roundPixels(event.centerX())}));
    return map;
}

fn reapChild(io: Io, child_val: std.process.Child) void {
    var child = child_val;
    _ = child.wait(io) catch {};
}

fn spawnDetached(io: Io, options: std.process.SpawnOptions) !void {
    const child = try std.process.spawn(io, options);
    const reaper = std.Thread.spawn(.{}, reapChild, .{ io, child }) catch {
        var c = child;
        _ = c.kill(io);
        return;
    };
    reaper.detach();
}

fn spawnExternalCommand(io: Io, env_map: *const std.process.Environ.Map, command: []const u8) !void {
    try spawnDetached(io, .{
        .argv = &.{ "/bin/sh", "-c", command },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
        .environ_map = env_map,
    });
}

const CalendarCtx = struct {
    io: Io,
    gpa: std.mem.Allocator,
    socket_path: []const u8,
    bar_height: i32,
    bar_gap: i32,
    popup_margin: i32,
    edge_padding: i32,
    has_geometry: bool,
    center_local: f64,
    free_socket: bool = false,
};

pub const Position = struct {
    x: i32,
    y: i32,
};

pub fn calendarPosition(
    center_local: ?f64,
    output: sway.Rect,
    window_w: i32,
    window_h: i32,
    bar_height: i32,
    gap: i32,
    edge_padding: i32,
    margin: i32,
) Position {
    _ = window_h;
    var x: i32 = if (center_local) |centre| blk: {
        const centred: i64 = @intFromFloat(@round(centre - @as(f64, @floatFromInt(window_w)) / 2.0));
        break :blk output.x + @as(i32, @intCast(centred));
    } else output.x + output.width - window_w - edge_padding;

    const min_x = output.x + margin;
    const max_x = output.x + output.width - window_w - margin;
    if (max_x >= min_x) {
        x = @max(min_x, @min(max_x, x));
    } else {
        x = min_x;
    }
    const y = output.y + bar_height + gap;
    return .{ .x = x, .y = y };
}

fn spawnGsimp(io: Io) !void {
    try spawnDetached(io, .{
        .argv = &.{"gsimplecal"},
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    });
}

fn windowExists(gpa: std.mem.Allocator, io: Io, socket_path: []const u8) bool {
    const tree = sway.getTree(gpa, io, socket_path) catch return false;
    defer gpa.free(tree);
    var arena_inst = std.heap.ArenaAllocator.init(gpa);
    defer arena_inst.deinit();
    const found = sway.findWindowSize(arena_inst.allocator(), tree, "gsimplecal") catch null;
    return found != null;
}

fn runCalendar(ctx: CalendarCtx) !void {
    // If the popup is already open, re-running gsimplecal toggles it closed.
    if (windowExists(ctx.gpa, ctx.io, ctx.socket_path)) {
        try spawnGsimp(ctx.io);
        return;
    }

    try spawnGsimp(ctx.io);

    var size: ?sway.WindowSize = null;
    var attempts: usize = 0;
    while (attempts < 50) : (attempts += 1) {
        try ctx.io.sleep(.fromMilliseconds(20), .awake);
        const tree = sway.getTree(ctx.gpa, ctx.io, ctx.socket_path) catch continue;
        defer ctx.gpa.free(tree);
        var arena_inst = std.heap.ArenaAllocator.init(ctx.gpa);
        defer arena_inst.deinit();
        if (sway.findWindowSize(arena_inst.allocator(), tree, "gsimplecal") catch null) |found| {
            size = found;
            break;
        }
    }
    const window = size orelse return;

    const outputs = try sway.getOutputs(ctx.gpa, ctx.io, ctx.socket_path);
    defer ctx.gpa.free(outputs);
    var arena_inst = std.heap.ArenaAllocator.init(ctx.gpa);
    defer arena_inst.deinit();
    const output = (try sway.focusedOutputRect(arena_inst.allocator(), outputs)) orelse return;

    const pos = calendarPosition(
        if (ctx.has_geometry) ctx.center_local else null,
        output,
        window.width,
        window.height,
        ctx.bar_height,
        ctx.bar_gap,
        ctx.edge_padding,
        ctx.popup_margin,
    );
    var cmd_buf: [256]u8 = undefined;
    const cmd = std.mem.print(&cmd_buf, "[app_id=\"gsimplecal\"] move absolute position {d} {d}", .{ pos.x, pos.y }) catch return;
    try sway.runCommand(ctx.gpa, ctx.io, ctx.socket_path, cmd);
}

fn calendarThread(ctx: CalendarCtx) void {
    defer if (ctx.free_socket) ctx.gpa.free(ctx.socket_path);
    runCalendar(ctx) catch {};
}

/// One-shot calendar toggle/anchor for keybinds. Without click geometry it uses
/// the right-aligned fallback.
pub fn runCalendarOnce(io: Io, gpa: std.mem.Allocator, env: *const std.process.Environ.Map, cfg: *const config.Config) void {
    const sock = env.get("SWAYSOCK") orelse return;
    const ctx: CalendarCtx = .{
        .io = io,
        .gpa = gpa,
        .socket_path = sock,
        .bar_height = cfg.bar_height,
        .bar_gap = cfg.bar_gap,
        .popup_margin = cfg.popup_margin,
        .edge_padding = cfg.edge_padding,
        .has_geometry = false,
        .center_local = 0,
    };
    runCalendar(ctx) catch {};
}

fn startCalendar(io: Io, gpa: std.mem.Allocator, env: *const std.process.Environ.Map, cfg: *const config.Config, event: protocol.ClickEvent) void {
    const sock = env.get("SWAYSOCK") orelse return;
    const sock_copy = gpa.dupe(u8, sock) catch return;
    const ctx: CalendarCtx = .{
        .io = io,
        .gpa = gpa,
        .socket_path = sock_copy,
        .bar_height = cfg.bar_height,
        .bar_gap = cfg.bar_gap,
        .popup_margin = cfg.popup_margin,
        .edge_padding = cfg.edge_padding,
        .has_geometry = event.width > 0,
        .center_local = event.centerX(),
        .free_socket = true,
    };
    const thread = std.Thread.spawn(.{}, calendarThread, .{ctx}) catch {
        gpa.free(sock_copy);
        return;
    };
    thread.detach();
}

pub fn dispatch(
    io: Io,
    gpa: std.mem.Allocator,
    env: *const std.process.Environ.Map,
    cfg: *const config.Config,
    event: protocol.ClickEvent,
) Outcome {
    var outcome: Outcome = .{};
    const block = findClickConfig(cfg, event) orelse return outcome;
    for (block.clicks) |click| {
        if (click.button != 0 and click.button != @as(u8, @intCast(@max(0, @min(255, event.button))))) continue;

        if (click.action) |action| {
            switch (action) {
                .layout_next => {
                    if (env.get("SWAYSOCK")) |sock| {
                        sway.runCommand(gpa, io, sock, "input type:keyboard xkb_switch_layout next") catch {};
                    }
                    outcome.refresh_keyboard = true;
                },
                .calendar => startCalendar(io, gpa, env, cfg, event),
            }
        } else if (click.cmd) |cmd| {
            var action_env = buildActionEnv(gpa, env, event) catch continue;
            defer action_env.deinit();
            spawnExternalCommand(io, &action_env, cmd) catch {};
        }
    }
    return outcome;
}

// --- tests ------------------------------------------------------------------------

test "action env exposes I3S geometry variables" {
    const gpa = std.testing.allocator;
    var parent: std.process.Environ.Map = .init(gpa);
    defer parent.deinit();
    try parent.put("PATH", "/run/current-system/sw/bin");

    const event: protocol.ClickEvent = .{
        .name = "time",
        .instance = "clock",
        .button = 1,
        .event = 272,
        .x = 1800,
        .y = 12,
        .relative_x = 30,
        .relative_y = 0,
        .width = 100,
        .height = 25,
        .scale = 1,
    };
    var env = try buildActionEnv(gpa, &parent, event);
    defer env.deinit();

    try std.testing.expectEqualStrings("/run/current-system/sw/bin", env.get("PATH").?);
    try std.testing.expectEqualStrings("time", env.get("I3S_BLOCK_NAME").?);
    try std.testing.expectEqualStrings("clock", env.get("I3S_INSTANCE").?);
    try std.testing.expectEqualStrings("1", env.get("I3S_BUTTON").?);
    try std.testing.expectEqualStrings("272", env.get("I3S_EVENT").?);
    try std.testing.expectEqualStrings("1800", env.get("I3S_X").?);
    try std.testing.expectEqualStrings("30", env.get("I3S_RELATIVE_X").?);
    try std.testing.expectEqualStrings("100", env.get("I3S_WIDTH").?);
    try std.testing.expectEqualStrings("25", env.get("I3S_HEIGHT").?);
    try std.testing.expectEqualStrings("1820", env.get("I3S_CENTER_X").?);
    try std.testing.expectEqualStrings("1", env.get("I3S_SCALE").?);
}

test "calendar position centres under click, clamps and falls back" {
    const output: sway.Rect = .{ .x = 0, .y = 0, .width = 1920, .height = 1080 };
    const pos = calendarPosition(1800, output, 300, 250, 25, 4, 8, 4);
    // 1800 - 150 = 1650, clamped to 1920 - 300 - 4 = 1616
    try std.testing.expectEqual(@as(i32, 1616), pos.x);
    try std.testing.expectEqual(@as(i32, 29), pos.y);

    const pos2 = calendarPosition(500, output, 300, 250, 25, 4, 8, 4);
    try std.testing.expectEqual(@as(i32, 350), pos2.x);

    const pos3 = calendarPosition(10, output, 300, 250, 25, 4, 8, 4);
    try std.testing.expectEqual(@as(i32, 4), pos3.x);

    const fallback = calendarPosition(null, output, 300, 250, 25, 4, 8, 4);
    try std.testing.expectEqual(@as(i32, 1612), fallback.x);

    const offset_output: sway.Rect = .{ .x = 1920, .y = 100, .width = 1920, .height = 1080 };
    const pos4 = calendarPosition(500, offset_output, 300, 250, 25, 4, 8, 4);
    try std.testing.expectEqual(@as(i32, 2270), pos4.x);
    try std.testing.expectEqual(@as(i32, 129), pos4.y);
}

test "click matching by block name and button" {
    const cfg: config.Config = .{};
    const event: protocol.ClickEvent = .{ .name = "time", .button = 1 };
    const block = findClickConfig(&cfg, event).?;
    try std.testing.expectEqual(config.Kind.time, block.kind);
    try std.testing.expectEqual(config.ActionKind.calendar, block.clicks[0].action.?);
    try std.testing.expect(findClickConfig(&cfg, .{ .name = "missing", .button = 1 }) == null);
}
