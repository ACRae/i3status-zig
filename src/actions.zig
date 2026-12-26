//! Click dispatch: generic external commands with I3S_* geometry env vars,
//! built-in layout switching, and native popup requests (calendar/volume).th

const std = @import("std");
const Io = std.Io;
const config = @import("config.zig");
const protocol = @import("protocol.zig");
const sway = @import("sway.zig");
const popup = @import("popup/manager.zig");

pub const Outcome = struct {
    refresh_keyboard: bool = false,
    popup_request: ?popup.Request = null,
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

fn lockHash(command: []const u8) u64 {
    var h: u64 = 14695981039346656037;
    for (command) |b| {
        h ^= b;
        h *%= 1099511628211;
    }
    return h;
}

fn actionLockPath(buf: []u8, env_map: *const std.process.Environ.Map, command: []const u8) []const u8 {
    const dir = env_map.get("XDG_RUNTIME_DIR") orelse "/tmp";
    return std.mem.print(buf, "{s}/i3status-zig-{d}-action-{x}.lock", .{
        dir,
        std.os.linux.getuid(),
        lockHash(command),
    }) catch "/tmp/i3status-zig-action.lock";
}

fn spawnExternalCommand(io: Io, env_map: *const std.process.Environ.Map, command: []const u8) !void {
    var lock_buf: [512]u8 = undefined;
    const lock_path = actionLockPath(&lock_buf, env_map, command);
    // Hold an advisory lock for the lifetime of the action command so repeated
    // clicks on the same action do not spawn duplicate instances. The lock
    // lives in a separate `flock` process, so it also survives a bar restart.
    try spawnDetached(io, .{
        .argv = &.{
            "/bin/sh",
            "-c",
            "exec flock -n \"$1\" /bin/sh -c \"$2\"",
            "i3status-zig",
            lock_path,
            command,
        },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
        .environ_map = env_map,
    });
}

pub const Position = struct {
    x: i32,
    y: i32,
};

/// Computes an absolute top-left position anchored under a clicked block (or
/// right-aligned when there is no click geometry), clamped to the output.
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

fn focusedOutput(io: Io, gpa: std.mem.Allocator, env: *const std.process.Environ.Map) ?sway.Rect {
    const sock = env.get("SWAYSOCK") orelse return null;
    const outputs = sway.getOutputs(gpa, io, sock) catch return null;
    defer gpa.free(outputs);
    var arena_inst = std.heap.ArenaAllocator.init(gpa);
    defer arena_inst.deinit();
    return sway.focusedOutputRect(arena_inst.allocator(), outputs) catch null;
}

fn splitSlotWidths(block: *const config.BlockConfig) ?struct { icon_w: i32, value_w: i32 } {
    if (block.split) |split| {
        if (!split) return null;
    }
    const icon: []const u8 = if (block.icon) |ic| ic else (config.defaultIcon(block.kind) orelse return null);
    if (icon.len == 0) return null;
    return .{
        .icon_w = @intCast(block.icon_width orelse config.defaultIconWidth(block.kind)),
        .value_w = @intCast(block.value_width orelse config.defaultValueWidth(block.kind)),
    };
}

/// Anchor popups under the whole logical block rather than the clicked
/// icon/value sub-slot, so split blocks have a stable anchor regardless of
/// which half was clicked.
pub fn logicalCenter(block: *const config.BlockConfig, event: protocol.ClickEvent) f64 {
    if (event.width <= 0) return event.centerX();
    const widths = splitSlotWidths(block) orelse return event.centerX();
    const clicked_w: i32 = @intFromFloat(@round(event.width));
    if (clicked_w == widths.icon_w) {
        const left = event.x - event.relative_x;
        return left + @as(f64, @floatFromInt(widths.icon_w + widths.value_w)) / 2.0;
    }
    if (clicked_w == widths.value_w) {
        const left = event.x - event.relative_x - @as(f64, @floatFromInt(widths.icon_w));
        return left + @as(f64, @floatFromInt(widths.icon_w + widths.value_w)) / 2.0;
    }
    return event.centerX();
}

fn makePopupRequest(
    io: Io,
    gpa: std.mem.Allocator,
    env: *const std.process.Environ.Map,
    cfg: *const config.Config,
    kind: popup.Kind,
    center_local: ?f64,
) ?popup.Request {
    const output = focusedOutput(io, gpa, env) orelse return null;
    const size = popup.widgetSize(kind, cfg);
    const w = size.width;
    const h = size.height;
    const pos = calendarPosition(
        center_local,
        output,
        w,
        h,
        cfg.bar_height,
        cfg.bar_gap,
        cfg.edge_padding,
        cfg.widget_margin,
    );
    return .{
        .kind = kind,
        .x = pos.x - output.x,
        .y = pos.y - output.y,
    };
}

/// Fallback popup request (no click geometry; right-aligned) for `--calendar`.
pub fn fallbackPopupRequest(
    io: Io,
    gpa: std.mem.Allocator,
    env: *const std.process.Environ.Map,
    cfg: *const config.Config,
    kind: popup.Kind,
) ?popup.Request {
    return makePopupRequest(io, gpa, env, cfg, kind, null);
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
        const event_button: u8 = @intCast(@max(0, @min(255, event.button)));
        if (click.button != 0 and click.button != event_button) continue;

        if (click.action) |action| {
            switch (action) {
                .layout_next => {
                    if (env.get("SWAYSOCK")) |sock| {
                        sway.runCommand(gpa, io, sock, "input type:keyboard xkb_switch_layout next") catch {};
                    }
                    outcome.refresh_keyboard = true;
                },
                .widget => |kind| {
                    const centre: ?f64 = if (event.width > 0) logicalCenter(block, event) else null;
                    const popup_kind: popup.Kind = switch (kind) {
                        .calendar => .calendar,
                        .volume => .volume,
                        .disk => .disk,
                        .battery => .battery,
                        .wifi => .wifi,
                        .removable => .removable,
                        .bluetooth => .bluetooth,
                    };
                    outcome.popup_request = makePopupRequest(io, gpa, env, cfg, popup_kind, centre);
                },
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

test "action lock path is stable per command in the runtime dir" {
    const gpa = std.testing.allocator;
    var parent: std.process.Environ.Map = .init(gpa);
    defer parent.deinit();
    try parent.put("XDG_RUNTIME_DIR", "/run/user/1000");

    var b1: [512]u8 = undefined;
    var b2: [512]u8 = undefined;
    var b3: [512]u8 = undefined;
    const p1 = actionLockPath(&b1, &parent, "foot -e btop");
    const p2 = actionLockPath(&b2, &parent, "foot -e btop");
    const p3 = actionLockPath(&b3, &parent, "pavucontrol");
    try std.testing.expectEqualStrings(p1, p2);
    try std.testing.expect(!std.mem.eql(u8, p1, p3));
    try std.testing.expect(std.mem.startsWith(u8, p1, "/run/user/1000/i3status-zig-"));
    try std.testing.expect(std.mem.endsWith(u8, p1, ".lock"));
}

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

test "popup position centres under click, clamps and falls back" {
    const output: sway.Rect = .{ .x = 0, .y = 0, .width = 1920, .height = 1080 };
    const pos = calendarPosition(1800, output, 300, 250, 25, 4, 8, 4);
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

test "default clicks map time to calendar, sound left to volume, right to pavucontrol" {
    const cfg: config.Config = .{};
    const time_block = findClickConfig(&cfg, .{ .name = "time", .button = 1 }).?;
    try std.testing.expectEqual(config.Kind.time, time_block.kind);
    try std.testing.expectEqual(config.Action{ .widget = .calendar }, time_block.clicks[0].action.?);

    const sound_block = findClickConfig(&cfg, .{ .name = "sound", .button = 1 }).?;
    try std.testing.expectEqual(config.Kind.sound, sound_block.kind);
    try std.testing.expectEqual(@as(usize, 2), sound_block.clicks.len);
    try std.testing.expectEqual(config.Action{ .widget = .volume }, sound_block.clicks[0].action.?);
    try std.testing.expectEqualStrings("pavucontrol", sound_block.clicks[1].cmd.?);

    try std.testing.expect(findClickConfig(&cfg, .{ .name = "missing", .button = 1 }) == null);
}

test "split-block popup anchor is stable across icon/value clicks" {
    const cfg: config.Config = .{};
    const sound_block = &cfg.blocks[3];
    const icon_event: protocol.ClickEvent = .{
        .name = "sound",
        .button = 1,
        .x = 1560,
        .relative_x = 10,
        .width = 46,
    };
    const value_event: protocol.ClickEvent = .{
        .name = "sound",
        .button = 1,
        .x = 1610,
        .relative_x = 14,
        .width = 56,
    };
    try std.testing.expectApproxEqAbs(@as(f64, 1601), logicalCenter(sound_block, icon_event), 0.001);
    try std.testing.expectApproxEqAbs(@as(f64, 1601), logicalCenter(sound_block, value_event), 0.001);

    const single_event: protocol.ClickEvent = .{
        .name = "time",
        .button = 1,
        .x = 1800,
        .relative_x = 30,
        .width = 140,
    };
    const time_block = &cfg.blocks[5];
    try std.testing.expectApproxEqAbs(@as(f64, 1840), logicalCenter(time_block, single_event), 0.001);
}
