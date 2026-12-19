//! Configuration (ZON) and per-block defaults.

const std = @import("std");
const protocol = @import("protocol.zig");

pub const Kind = enum {
    cpu,
    memory,
    net,
    sound,
    keyboard,
    time,
    battery,
    disk,
    weather,
};

pub const ActionKind = enum {
    calendar,
    volume,
    layout_next,
};

pub const ClickConfig = struct {
    button: u8 = 1,
    cmd: ?[]const u8 = null,
    action: ?ActionKind = null,
};

pub const BlockConfig = struct {
    kind: Kind,
    name: ?[]const u8 = null,
    instance: ?[]const u8 = null,
    interval_ms: ?u32 = null,
    icon: ?[]const u8 = null,
    icon_width: ?u32 = null,
    value_width: ?u32 = null,
    min_width: ?u32 = null,
    text_align: ?protocol.Align = null,
    split: ?bool = null,
    /// Render this block as a native top-center bar item instead of in the
    /// right-aligned i3bar status line. Valid on at most one block.
    centered: bool = false,
    format: ?[]const u8 = null,
    info: ?f64 = null,
    warning: ?f64 = null,
    critical: ?f64 = null,
    device: ?[]const u8 = null,
    sink: ?[]const u8 = null,
    mount: ?[]const u8 = null,
    battery: ?[]const u8 = null,
    lat: ?f64 = null,
    lon: ?f64 = null,
    placeholder: ?[]const u8 = null,
    clicks: []const ClickConfig = &.{},
};

pub const Theme = struct {
    foreground: []const u8 = "#cdd6f4",
    idle_bg: []const u8 = "#00000000",
    info_bg: []const u8 = "#89b4fa",
    good_bg: []const u8 = "#a6e3a1",
    warning_bg: []const u8 = "#f9e2af",
    critical_bg: []const u8 = "#f38ba8",
    state_fg: []const u8 = "#1e1e2e",
};

pub const default_font = "JetBrainsMono Nerd Font 10.5";

pub const Config = struct {
    bar_height: i32 = 25,
    bar_gap: i32 = 4,
    popup_margin: i32 = 4,
    edge_padding: i32 = 8,
    /// Optional Pango font description override for native popup text. When
    /// null, the font is read from the running sway bar config via sway IPC
    /// (GET_BAR_CONFIG), falling back to `default_font`.
    font: ?[]const u8 = null,
    theme: Theme = .{},
    blocks: []const BlockConfig = &default_blocks,
};

pub const default_blocks = [_]BlockConfig{
    .{
        .kind = .cpu,
        .info = 20,
        .warning = 60,
        .critical = 90,
        .clicks = &.{.{ .button = 1, .cmd = "foot -e btop" }},
    },
    .{
        .kind = .memory,
    },
    .{
        .kind = .net,
        .device = "wlp7s0",
        .clicks = &.{.{ .button = 1, .cmd = "wifi-menu" }},
    },
    .{
        .kind = .sound,
        .clicks = &.{
            .{ .button = 1, .action = .volume },
            .{ .button = 3, .cmd = "pavucontrol" },
        },
    },
    .{
        .kind = .keyboard,
        .clicks = &.{.{ .button = 1, .action = .layout_next }},
    },
    .{
        .kind = .time,
        .format = "%a %d/%m %R",
        .clicks = &.{.{ .button = 1, .action = .calendar }},
    },
};

pub fn kindName(kind: Kind) []const u8 {
    return @tagName(kind);
}

pub fn effectiveName(cfg: *const BlockConfig) []const u8 {
    return cfg.name orelse kindName(cfg.kind);
}

pub fn effectiveInterval(cfg: *const BlockConfig) u32 {
    if (cfg.interval_ms) |v| return v;
    return switch (cfg.kind) {
        .cpu, .memory, .sound => 1000,
        .net, .keyboard, .time => 5000,
        .battery => 30000,
        .disk => 10000,
        .weather => 300000,
    };
}

pub fn defaultIcon(kind: Kind) ?[]const u8 {
    return switch (kind) {
        .cpu => "\u{f0e4}", // fa-dashboard
        .memory => "\u{f2db}", // fa-microchip
        .net => "\u{f1eb}", // fa-wifi
        .sound => "\u{f028}", // fa-volume-up (dynamic when cfg.icon is null)
        .battery => "\u{f240}", // fa-battery-full (dynamic when cfg.icon is null)
        .disk => "\u{f0a0}", // fa-hdd-o
        .weather => "\u{f0c2}", // fa-cloud
        .keyboard, .time => null,
    };
}

pub fn defaultIconWidth(kind: Kind) u32 {
    return switch (kind) {
        .cpu, .memory, .net, .battery, .disk, .weather => 28,
        .sound => 46, // must fit the two-glyph muted icon (43px at 10.5 Pango)
        .keyboard, .time => 0,
    };
}

pub fn defaultValueWidth(kind: Kind) u32 {
    return switch (kind) {
        .cpu => 56,
        .memory => 156, // fits "16GiB/16GiB(100%) " (~152px)
        .net => 160, // fits 17-char SSID (~143px)
        .sound => 56,
        .battery => 56,
        .disk => 96,
        .weather => 96,
        .keyboard => 36,
        .time => 148, // fits " Sat 19/12 17:36 " (~143px)
    };
}

pub fn parseZon(gpa: std.mem.Allocator, arena: std.mem.Allocator, source: [:0]const u8) !Config {
    var diagnostics: std.zon.parse.Diagnostics = undefined;
    const cfg = std.zon.parse.fromSlice(Config, .{
        .gpa = gpa,
        .arena = arena,
        .source = source,
        .diagnostics = &diagnostics,
        .ignore_unknown_fields = true,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.ParseZon => return error.InvalidConfig,
    };
    var centered_count: usize = 0;
    for (cfg.blocks) |block| {
        if (block.centered) centered_count += 1;
    }
    if (centered_count > 1) return error.InvalidConfig;
    return cfg;
}

test "default config preserves current bar blocks and theme" {
    try std.testing.expectEqual(@as(usize, 6), default_blocks.len);
    const cfg: Config = .{};
    try std.testing.expectEqualStrings("cpu", effectiveName(&cfg.blocks[0]));
    try std.testing.expectEqualStrings("wlp7s0", cfg.blocks[2].device.?);
    try std.testing.expectEqualStrings("foot -e btop", cfg.blocks[0].clicks[0].cmd.?);
    try std.testing.expectEqual(ActionKind.calendar, cfg.blocks[5].clicks[0].action.?);
    try std.testing.expectEqualStrings("#89b4fa", cfg.theme.info_bg);
    try std.testing.expectEqual(@as(?[]const u8, null), cfg.font);
    try std.testing.expectEqual(@as(u32, 1000), effectiveInterval(&cfg.blocks[0]));
    try std.testing.expectEqual(@as(u32, 5000), effectiveInterval(&cfg.blocks[5]));
    try std.testing.expectEqual(@as(usize, 0), cfg.blocks[1].clicks.len);
}

test "ZON config parses blocks, theme and click actions with defaults" {
    const gpa = std.testing.allocator;
    var arena_inst = std.heap.ArenaAllocator.init(gpa);
    defer arena_inst.deinit();

    const source: [:0]const u8 =
        \\.{
        \\    .bar_height = 30,
        \\    .font = "monospace 9",
        \\    .theme = .{ .foreground = "#ffffff" },
        \\    .blocks = .{
        \\        .{
        \\            .kind = .cpu,
        \\            .interval_ms = 500,
        \\            .min_width = 80,
        \\            .clicks = .{ .{ .button = 1, .cmd = "btop" } },
        \\        },
        \\        .{
        \\            .kind = .weather,
        \\            .lat = 38.7,
        \\            .lon = -9.1,
        \\            .placeholder = "--",
        \\        },
        \\    },
        \\}
    ;
    const cfg = try parseZon(gpa, arena_inst.allocator(), source);
    try std.testing.expectEqual(@as(i32, 30), cfg.bar_height);
    try std.testing.expectEqualStrings("monospace 9", cfg.font.?);
    try std.testing.expectEqual(@as(i32, 4), cfg.bar_gap);
    try std.testing.expectEqualStrings("#ffffff", cfg.theme.foreground);
    try std.testing.expectEqualStrings("#f38ba8", cfg.theme.critical_bg);
    try std.testing.expectEqual(@as(usize, 2), cfg.blocks.len);
    try std.testing.expectEqual(@as(u32, 500), effectiveInterval(&cfg.blocks[0]));
    try std.testing.expectEqual(@as(?u32, 80), cfg.blocks[0].min_width);
    try std.testing.expectEqualStrings("btop", cfg.blocks[0].clicks[0].cmd.?);
    try std.testing.expectEqual(Kind.weather, cfg.blocks[1].kind);
    try std.testing.expectApproxEqAbs(@as(f64, -9.1), cfg.blocks[1].lon.?, 0.0001);
    try std.testing.expectEqualStrings("--", cfg.blocks[1].placeholder.?);
}

test "ZON config rejects bad syntax" {
    const gpa = std.testing.allocator;
    var arena_inst = std.heap.ArenaAllocator.init(gpa);
    defer arena_inst.deinit();
    try std.testing.expectError(error.InvalidConfig, parseZon(gpa, arena_inst.allocator(), ".{ .blocks = oops }"));
}

test "centered block is optional and unique" {
    const gpa = std.testing.allocator;
    var arena_inst = std.heap.ArenaAllocator.init(gpa);
    defer arena_inst.deinit();
    const one: [:0]const u8 =
        \\.{
        \\    .blocks = .{
        \\        .{ .kind = .time, .centered = true },
        \\        .{ .kind = .cpu },
        \\    },
        \\}
    ;
    const cfg = try parseZon(gpa, arena_inst.allocator(), one);
    try std.testing.expect(cfg.blocks[0].centered);
    try std.testing.expect(!cfg.blocks[1].centered);

    const two: [:0]const u8 =
        \\.{
        \\    .blocks = .{
        \\        .{ .kind = .time, .centered = true },
        \\        .{ .kind = .cpu, .centered = true },
        \\    },
        \\}
    ;
    try std.testing.expectError(error.InvalidConfig, parseZon(gpa, arena_inst.allocator(), two));
}
