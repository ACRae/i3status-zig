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
    removable,
    bluetooth,
    weather,
};

pub const WidgetKind = enum {
    volume,
    calendar,
    disk,
    battery,
    wifi,
    removable,
    bluetooth,
};

pub const Action = union(enum) {
    widget: WidgetKind,
    layout_next: void,
};

pub const WeatherHeader = struct {
    name: []const u8,
    value: []const u8,
};

pub const WeatherLocation = struct {
    name: []const u8 = "",
    lat: ?f64 = null,
    lon: ?f64 = null,
    /// Optional query/location string substituted as {location}; falls back to
    /// `name`.
    query: ?[]const u8 = null,
};

pub const ClickConfig = struct {
    button: u8 = 1,
    cmd: ?[]const u8 = null,
    action: ?Action = null,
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
    /// Weather HTTP API URL template. Placeholders: {lat}, {lon}, {location},
    /// {api_key}.
    api_url: ?[]const u8 = null,
    api_key: ?[]const u8 = null,
    headers: []const WeatherHeader = &.{},
    locations: []const WeatherLocation = &.{},
    /// Dot-separated JSON path to the weather value in the API response.
    value_path: ?[]const u8 = null,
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

pub const WeekStart = enum { monday, sunday };

pub const CalendarConfig = struct {
    width: i32 = 216,
    height: i32 = 206,
    margin: i32 = 10,
    header_y: i32 = 10,
    header_h: i32 = 20,
    weekday_y: i32 = 34,
    grid_y: i32 = 52,
    cell_w: i32 = 28,
    cell_h: i32 = 24,
    grid_x: i32 = 10,
    week_start: WeekStart = .monday,
};

pub const VolumeConfig = struct {
    /// PipeWire sink for the volume popup; when null, uses the sound block's
    /// `sink` if configured, else `@DEFAULT_AUDIO_SINK@`.
    sink: ?[]const u8 = null,
    width: i32 = 72,
    height: i32 = 210,
    rail_width: i32 = 4,
    rail_y: i32 = 52,
    rail_h: i32 = 146,
    knob_width: i32 = 20,
    knob_height: i32 = 8,
    title_y: i32 = 10,
    percent_y: i32 = 28,
};

pub const DiskConfig = struct {
    width: i32 = 480,
    row_height: i32 = 28,
    margin: i32 = 10,
    bar_height: i32 = 8,
    name_gap: i32 = 10,
    numbers_gap: i32 = 10,
};

pub const BatteryConfig = struct {
    width: i32 = 480,
    row_height: i32 = 28,
    margin: i32 = 10,
    name_gap: i32 = 12,
    value_gap: i32 = 12,
};

pub const WifiConfig = struct {
    width: i32 = 392,
    row_height: i32 = 24,
    margin: i32 = 8,
    max_rows: u32 = 8,
    refresh_interval_ms: u32 = 1000,
    rescan_interval_ms: u32 = 10000,
    prompt: []const u8 = "wifi > ",
    scanning_label: []const u8 = "Scanning for networks…",
};

pub const RemovableConfig = struct {
    width: i32 = 560,
    row_height: i32 = 28,
    line_height: i32 = 18,
    margin: i32 = 10,
    max_rows: u32 = 8,
    status_height: i32 = 22,
    button_width: i32 = 84,
    refresh_interval_ms: u32 = 1000,
};

pub const BluetoothConfig = struct {
    width: i32 = 620,
    row_height: i32 = 28,
    line_height: i32 = 18,
    margin: i32 = 10,
    max_rows: u32 = 8,
    status_height: i32 = 22,
    button_width: i32 = 140,
    refresh_interval_ms: u32 = 1000,
    scan_duration_ms: u32 = 20000,
    notifications: bool = true,
};

pub const WidgetsConfig = struct {
    /// Popup/centered background; null uses the sway bar background from
    /// GET_BAR_CONFIG, falling back to #1e1e2e.
    background: ?[]const u8 = null,
    surface: []const u8 = "#313244",
    surface_alt: []const u8 = "#45475a",
    border: []const u8 = "#585b70",
    calendar: CalendarConfig = .{},
    volume: VolumeConfig = .{},
    disk: DiskConfig = .{},
    battery: BatteryConfig = .{},
    wifi: WifiConfig = .{},
    removable: RemovableConfig = .{},
    bluetooth: BluetoothConfig = .{},
};

pub const Config = struct {
    bar_height: i32 = 25,
    bar_gap: i32 = 4,
    widget_margin: i32 = 4,
    edge_padding: i32 = 8,
    /// Optional Pango font description override for native popup text. When
    /// null, the font is read from the running sway bar config via sway IPC
    /// (GET_BAR_CONFIG), falling back to `default_font`.
    font: ?[]const u8 = null,
    theme: Theme = .{},
    widgets: WidgetsConfig = .{},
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
        .clicks = &.{.{ .button = 1, .action = .{ .widget = .wifi } }},
    },
    .{
        .kind = .sound,
        .clicks = &.{
            .{ .button = 1, .action = .{ .widget = .volume } },
            .{ .button = 3, .cmd = "pavucontrol" },
        },
    },
    .{
        .kind = .keyboard,
        .clicks = &.{.{ .button = 1, .action = .{ .layout_next = {} } }},
    },
    .{
        .kind = .time,
        .format = "%a %d/%m %R",
        .clicks = &.{.{ .button = 1, .action = .{ .widget = .calendar } }},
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
        .removable => 2000,
        .bluetooth => 5000,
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
        .removable => "\u{f287}", // fa-usb
        .bluetooth => "\u{f00af}", // bluetooth on (dynamic when cfg.icon is null)
        .weather => "\u{f0c2}", // fa-cloud
        .keyboard, .time => null,
    };
}

pub fn defaultIconWidth(kind: Kind) u32 {
    return switch (kind) {
        .cpu, .memory, .net, .battery, .disk, .removable, .bluetooth, .weather => 28,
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
        .removable => 56,
        .bluetooth => 36,
        .weather => 96,
        .keyboard => 36,
        .time => 148, // fits " Sat 19/12 17:36 " (~143px)
    };
}

pub const Thresholds = struct {
    info: ?f64 = null,
    warning: ?f64 = null,
    critical: ?f64 = null,
};

pub fn defaultThresholds(kind: Kind) Thresholds {
    return switch (kind) {
        .cpu => .{ .info = 20, .warning = 60, .critical = 90 },
        .disk => .{ .info = 80, .warning = 90, .critical = 95 },
        .battery => .{ .warning = 20, .critical = 10 },
        else => .{},
    };
}

pub fn effectiveInfo(cfg: *const BlockConfig) ?f64 {
    return cfg.info orelse defaultThresholds(cfg.kind).info;
}

pub fn effectiveWarning(cfg: *const BlockConfig) ?f64 {
    return cfg.warning orelse defaultThresholds(cfg.kind).warning;
}

pub fn effectiveCritical(cfg: *const BlockConfig) ?f64 {
    return cfg.critical orelse defaultThresholds(cfg.kind).critical;
}

pub fn parseZon(gpa: std.mem.Allocator, arena: std.mem.Allocator, source: [:0]const u8) !Config {
    return parseZonInternal(gpa, arena, source, null);
}

/// Parse a ZON config and report syntax diagnostics against `path` on stderr.
pub fn parseZonAt(gpa: std.mem.Allocator, arena: std.mem.Allocator, source: [:0]const u8, path: []const u8) !Config {
    return parseZonInternal(gpa, arena, source, path);
}

fn parseZonInternal(gpa: std.mem.Allocator, arena: std.mem.Allocator, source: [:0]const u8, path: ?[]const u8) !Config {
    var diagnostics: std.zon.parse.Diagnostics = undefined;
    const cfg = std.zon.parse.fromSlice(Config, .{
        .gpa = gpa,
        .arena = arena,
        .source = source,
        .diagnostics = &diagnostics,
        .ignore_unknown_fields = true,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.ParseZon => {
            if (path) |p| std.debug.print("{f}\n", .{diagnostics.fmt(p)});
            return error.InvalidConfig;
        },
    };
    var centered_count: usize = 0;
    for (cfg.blocks) |block| {
        if (block.centered) centered_count += 1;
    }
    if (centered_count > 1) {
        if (path) |p| std.debug.print("{s}: error: more than one block has .centered = true (at most one allowed)\n", .{p});
        return error.InvalidConfig;
    }
    return cfg;
}

test "default config preserves current bar blocks and theme" {
    try std.testing.expectEqual(@as(usize, 6), default_blocks.len);
    const cfg: Config = .{};
    try std.testing.expectEqualStrings("cpu", effectiveName(&cfg.blocks[0]));
    try std.testing.expectEqualStrings("wlp7s0", cfg.blocks[2].device.?);
    try std.testing.expectEqualStrings("foot -e btop", cfg.blocks[0].clicks[0].cmd.?);
    try std.testing.expectEqual(Action{ .widget = .calendar }, cfg.blocks[5].clicks[0].action.?);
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

test "popup config parses colors, calendar and volume layouts" {
    const gpa = std.testing.allocator;
    var arena_inst = std.heap.ArenaAllocator.init(gpa);
    defer arena_inst.deinit();
    const source: [:0]const u8 =
        \\.{
        \\    .widgets = .{
        \\        .background = "#111111",
        \\        .surface = "#222222",
        \\        .surface_alt = "#333333",
        \\        .border = "#444444",
        \\        .calendar = .{ .width = 240, .height = 220, .week_start = .sunday },
        \\        .volume = .{ .sink = "sink_1", .width = 80, .height = 190, .rail_width = 6, .rail_h = 120 },
        \\    },
        \\}
    ;
    const cfg = try parseZon(gpa, arena_inst.allocator(), source);
    try std.testing.expectEqualStrings("#111111", cfg.widgets.background.?);
    try std.testing.expectEqualStrings("#222222", cfg.widgets.surface);
    try std.testing.expectEqualStrings("#444444", cfg.widgets.border);
    try std.testing.expectEqual(@as(i32, 240), cfg.widgets.calendar.width);
    try std.testing.expectEqual(WeekStart.sunday, cfg.widgets.calendar.week_start);
    try std.testing.expectEqualStrings("sink_1", cfg.widgets.volume.sink.?);
    try std.testing.expectEqual(@as(i32, 6), cfg.widgets.volume.rail_width);
    try std.testing.expectEqual(@as(i32, 120), cfg.widgets.volume.rail_h);
    // Defaults remain for unspecified blocks/fields.
    try std.testing.expectEqual(@as(i32, 20), cfg.widgets.volume.knob_width);
    try std.testing.expectEqual(@as(i32, 480), cfg.widgets.disk.width);
    try std.testing.expectEqual(@as(usize, 6), cfg.blocks.len);
}

test "bluetooth block and widget config defaults" {
    const gpa = std.testing.allocator;
    var arena_inst = std.heap.ArenaAllocator.init(gpa);
    defer arena_inst.deinit();
    const source: [:0]const u8 =
        \\.{
        \\    .blocks = .{
        \\        .{ .kind = .bluetooth, .clicks = .{ .{ .button = 1, .action = .{ .widget = .bluetooth } } } },
        \\    },
        \\    .widgets = .{ .bluetooth = .{ .width = 600, .notifications = false, .scan_duration_ms = 15000 } },
        \\}
    ;
    const cfg = try parseZon(gpa, arena_inst.allocator(), source);
    try std.testing.expectEqual(Kind.bluetooth, cfg.blocks[0].kind);
    try std.testing.expectEqual(Action{ .widget = .bluetooth }, cfg.blocks[0].clicks[0].action.?);
    try std.testing.expectEqual(@as(u32, 5000), effectiveInterval(&cfg.blocks[0]));
    try std.testing.expectEqualStrings("\u{f00af}", defaultIcon(.bluetooth).?);
    try std.testing.expectEqual(@as(u32, 28), defaultIconWidth(.bluetooth));
    try std.testing.expectEqual(@as(u32, 36), defaultValueWidth(.bluetooth));
    try std.testing.expectEqual(@as(i32, 600), cfg.widgets.bluetooth.width);
    try std.testing.expect(!cfg.widgets.bluetooth.notifications);
    try std.testing.expectEqual(@as(u32, 15000), cfg.widgets.bluetooth.scan_duration_ms);

    const defaults: BluetoothConfig = .{};
    try std.testing.expectEqual(@as(i32, 620), defaults.width);
    try std.testing.expectEqual(@as(i32, 140), defaults.button_width);
    try std.testing.expectEqual(@as(u32, 20000), defaults.scan_duration_ms);
    try std.testing.expect(defaults.notifications);
}

test "weather block config parses api, credentials, headers and locations" {
    const gpa = std.testing.allocator;
    var arena_inst = std.heap.ArenaAllocator.init(gpa);
    defer arena_inst.deinit();
    const source: [:0]const u8 =
        \\.{
        \\    .blocks = .{
        \\        .{
        \\            .kind = .weather,
        \\            .api_url = "https://api.example/v1?lat={lat}&lon={lon}&key={api_key}&q={location}",
        \\            .api_key = "secret",
        \\            .headers = .{ .{ .name = "Authorization", .value = "Bearer {api_key}" } },
        \\            .locations = .{
        \\                .{ .name = "Lisbon", .lat = 38.7, .lon = -9.1 },
        \\                .{ .name = "Porto", .query = "Porto,PT" },
        \\            },
        \\            .value_path = "current.temperature_2m",
        \\            .format = "{location} {value}°C",
        \\        },
        \\    },
        \\}
    ;
    const cfg = try parseZon(gpa, arena_inst.allocator(), source);
    const w = &cfg.blocks[0];
    try std.testing.expectEqualStrings("secret", w.api_key.?);
    try std.testing.expectEqual(@as(usize, 1), w.headers.len);
    try std.testing.expectEqualStrings("Bearer {api_key}", w.headers[0].value);
    try std.testing.expectEqual(@as(usize, 2), w.locations.len);
    try std.testing.expectEqualStrings("Porto,PT", w.locations[1].query.?);
    try std.testing.expectEqualStrings("current.temperature_2m", w.value_path.?);
    try std.testing.expectEqualStrings("{location} {value}°C", w.format.?);
}
