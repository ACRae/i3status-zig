//! Shared popup UI primitives: rectangles, Catppuccin palette and the Cairo
//! canvas used by the calendar and volume widgets.

const std = @import("std");
const config = @import("../config.zig");
const pango_text = @import("text.zig");

pub const Rgb = pango_text.Rgb;
pub const Rgba = pango_text.Rgba;

pub const Rect = struct {
    x: i32,
    y: i32,
    w: i32,
    h: i32,

    pub fn contains(self: Rect, px: i32, py: i32) bool {
        return px >= self.x and px < self.x + self.w and py >= self.y and py < self.y + self.h;
    }
};

pub fn parseHexColorRgba(spec: []const u8) ?Rgba {
    var s = std.mem.trim(u8, spec, " \t\r\n");
    if (s.len == 0 or s[0] != '#') return null;
    s = s[1..];
    if (s.len != 6 and s.len != 8) return null;
    const r = std.fmt.parseInt(u8, s[0..2], 16) catch return null;
    const g = std.fmt.parseInt(u8, s[2..4], 16) catch return null;
    const b = std.fmt.parseInt(u8, s[4..6], 16) catch return null;
    const a = if (s.len == 8) (std.fmt.parseInt(u8, s[6..8], 16) catch return null) else 255;
    return .{ .r = r, .g = g, .b = b, .a = a };
}

pub fn parseHexColor(spec: []const u8) ?Rgb {
    var s = std.mem.trim(u8, spec, " \t\r\n");
    if (s.len == 0 or s[0] != '#') return null;
    s = s[1..];
    if (s.len != 6 and s.len != 8) return null;
    const r = std.fmt.parseInt(u8, s[0..2], 16) catch return null;
    const g = std.fmt.parseInt(u8, s[2..4], 16) catch return null;
    const b = std.fmt.parseInt(u8, s[4..6], 16) catch return null;
    return .{ .r = r, .g = g, .b = b };
}

fn colorOr(spec: []const u8, fallback: Rgb) Rgb {
    return parseHexColor(spec) orelse fallback;
}

pub const Palette = struct {
    base: Rgb = .{ .r = 0x1e, .g = 0x1e, .b = 0x2e },
    surface0: Rgb = .{ .r = 0x31, .g = 0x32, .b = 0x44 },
    surface1: Rgb = .{ .r = 0x45, .g = 0x47, .b = 0x5a },
    surface2: Rgb = .{ .r = 0x58, .g = 0x5b, .b = 0x70 },
    text: Rgb = .{ .r = 0xcd, .g = 0xd6, .b = 0xf4 },
    state_text: Rgb = .{ .r = 0x1e, .g = 0x1e, .b = 0x2e },
    accent: Rgb = .{ .r = 0x89, .g = 0xb4, .b = 0xfa },

    pub fn fromTheme(theme: *const config.Theme) Palette {
        const defaults: config.WidgetsConfig = .{};
        return fromConfig(theme, &defaults, null);
    }

    pub fn fromConfig(theme: *const config.Theme, widgets: *const config.WidgetsConfig, bar_background: ?[]const u8) Palette {
        const base_default = Rgb{ .r = 0x1e, .g = 0x1e, .b = 0x2e };
        const base = if (widgets.background) |bg|
            colorOr(bg, base_default)
        else if (bar_background) |bg|
            colorOr(bg, base_default)
        else
            base_default;
        return .{
            .base = base,
            .surface0 = colorOr(widgets.surface, .{ .r = 0x31, .g = 0x32, .b = 0x44 }),
            .surface1 = colorOr(widgets.surface_alt, .{ .r = 0x45, .g = 0x47, .b = 0x5a }),
            .surface2 = colorOr(widgets.border, .{ .r = 0x58, .g = 0x5b, .b = 0x70 }),
            .text = colorOr(theme.foreground, .{ .r = 0xcd, .g = 0xd6, .b = 0xf4 }),
            .state_text = colorOr(theme.state_fg, .{ .r = 0x1e, .g = 0x1e, .b = 0x2e }),
            .accent = colorOr(theme.info_bg, .{ .r = 0x89, .g = 0xb4, .b = 0xfa }),
        };
    }
};

pub const Canvas = struct {
    context: pango_text.Context,
    width: i32,
    height: i32,

    pub fn init(allocator: std.mem.Allocator, pixels: [*]u8, width: i32, height: i32, font: []const u8) !Canvas {
        return .{
            .context = try pango_text.Context.init(pixels, width, height, width * 4, allocator, font),
            .width = width,
            .height = height,
        };
    }

    pub fn deinit(self: *Canvas) void {
        self.context.deinit();
    }

    pub fn fill(self: *Canvas, color: Rgb) void {
        self.context.fill(color);
    }

    pub fn fillRect(self: *Canvas, x: i32, y: i32, w: i32, h: i32, color: Rgb) void {
        self.context.fillRect(x, y, w, h, color);
    }

    pub fn frameRect(self: *Canvas, r: Rect, color: Rgb) void {
        self.fillRect(r.x, r.y, r.w, 1, color);
        self.fillRect(r.x, r.y + r.h - 1, r.w, 1, color);
        self.fillRect(r.x, r.y, 1, r.h, color);
        self.fillRect(r.x + r.w - 1, r.y, 1, r.h, color);
    }

    pub fn drawText(self: *Canvas, x: i32, y: i32, value: []const u8, color: Rgb) void {
        self.context.drawText(@floatFromInt(x), @floatFromInt(y), value, color);
    }

    pub fn drawTextCentered(self: *Canvas, center_x: i32, y: i32, value: []const u8, color: Rgb) void {
        self.context.drawTextCentered(@floatFromInt(center_x), @floatFromInt(y), value, color);
    }

    pub fn fillRectRgba(self: *Canvas, x: i32, y: i32, w: i32, h: i32, color: Rgba) void {
        self.context.fillRectRgba(x, y, w, h, color);
    }

    pub fn measureText(self: *Canvas, value: []const u8) pango_text.TextExtents {
        return self.context.measureText(value);
    }

    pub fn drawTextAt(self: *Canvas, x: f64, y: f64, value: []const u8, color: Rgba) void {
        self.context.drawTextRgba(x, y, value, color);
    }
};

test "palette parses config colors and falls back" {
    const p = Palette.fromTheme(&.{ .foreground = "#ffffff", .info_bg = "#112233ff", .state_fg = "#000000" });
    try std.testing.expectEqual(@as(u8, 0xff), p.text.r);
    try std.testing.expectEqual(@as(u8, 0x33), p.accent.b);
    try std.testing.expectEqual(@as(u8, 0), p.state_text.r);
    try std.testing.expectEqual(@as(?Rgb, .{ .r = 0x12, .g = 0x34, .b = 0x56 }), parseHexColor("#12345678"));
    try std.testing.expect(parseHexColor("bogus") == null);

    const p2 = Palette.fromTheme(&.{ .foreground = "bad", .info_bg = "#", .state_fg = "" });
    try std.testing.expectEqual(@as(u8, 0xcd), p2.text.r);

    const widgets: config.WidgetsConfig = .{ .surface = "#010203", .border = "#040506" };
    const p3 = Palette.fromConfig(&.{}, &widgets, "#0a0b0cff");
    try std.testing.expectEqual(@as(u8, 0x0a), p3.base.r);
    try std.testing.expectEqual(@as(u8, 0x02), p3.surface0.g);
    try std.testing.expectEqual(@as(u8, 0x06), p3.surface2.b);
}
