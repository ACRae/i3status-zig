//! Battery popup widget: vertical list of all battery devices (model/name,
//! level or percent, status). The bar block shows the worst battery.

const std = @import("std");
const Io = std.Io;
const blocks = @import("../blocks.zig");
const config = @import("../config.zig");
const ui = @import("../popup/ui.zig");

pub const Widget = struct {
    layout: config.BatteryConfig = .{},
    list: blocks.BatteryList = .{ .devices = undefined },
    hover_row: ?usize = null,

    pub fn init(io: Io, gpa: std.mem.Allocator, layout: *const config.BatteryConfig) Widget {
        return .{
            .layout = layout.*,
            .list = blocks.scanBatteries(io, gpa, null),
        };
    }

    pub fn size(self: *const Widget) struct { width: i32, height: i32 } {
        const rows_h: i32 = if (self.list.count == 0) 20 else @as(i32, @intCast(self.list.count)) * self.layout.row_height;
        return .{
            .width = self.layout.width,
            .height = self.layout.margin * 2 + rows_h,
        };
    }

    fn rowAt(self: *const Widget, px: i32, py: i32) ?usize {
        const layout = &self.layout;
        if (self.list.count == 0) return null;
        if (px < layout.margin or px >= layout.width - layout.margin) return null;
        const rows_y = layout.margin;
        const rows_h = @as(i32, @intCast(self.list.count)) * layout.row_height;
        if (py < rows_y or py >= rows_y + rows_h) return null;
        const row: usize = @intCast(@divTrunc(py - rows_y, layout.row_height));
        return if (row < self.list.count) row else null;
    }

    pub fn pointerMotion(self: *Widget, px: i32, py: i32) bool {
        const row = self.rowAt(px, py);
        if (row == self.hover_row) return false;
        self.hover_row = row;
        return true;
    }

    pub fn pointerLeave(self: *Widget) bool {
        if (self.hover_row == null) return false;
        self.hover_row = null;
        return true;
    }

    fn rgba(color: ui.Rgb) ui.Rgba {
        return .{ .r = color.r, .g = color.g, .b = color.b };
    }

    pub fn render(self: *const Widget, canvas: *ui.Canvas, palette: ui.Palette) void {
        const layout = &self.layout;
        const widget_size = self.size();
        canvas.fill(palette.base);
        canvas.frameRect(.{ .x = 0, .y = 0, .w = widget_size.width, .h = widget_size.height }, palette.surface2);
        if (self.list.count == 0) {
            canvas.drawTextCentered(@divTrunc(layout.width, 2), layout.margin, "No batteries", palette.text);
            return;
        }

        var value_bufs: [blocks.max_batteries][32]u8 = undefined;
        var values: [blocks.max_batteries][]const u8 = undefined;
        var max_value_w: i32 = 0;
        var max_status_w: i32 = 0;
        var i: usize = 0;
        while (i < self.list.count) : (i += 1) {
            const dev = &self.list.devices[i];
            values[i] = if (dev.info.percent) |pct|
                (std.mem.print(&value_bufs[i], "{d}%", .{pct}) catch "")
            else if (dev.info.level) |level|
                blocks.batteryLevelLabel(level)
            else
                "";
            const val_w = canvas.measureText(values[i]).width;
            const st_w = canvas.measureText(dev.status()).width;
            if (val_w > max_value_w) max_value_w = val_w;
            if (st_w > max_status_w) max_status_w = st_w;
        }

        const status_x = layout.width - layout.margin - max_status_w;
        const value_x = status_x - layout.value_gap - max_value_w;
        const text_color = rgba(palette.text);
        i = 0;
        while (i < self.list.count) : (i += 1) {
            const dev = &self.list.devices[i];
            const row_y = layout.margin + @as(i32, @intCast(i)) * layout.row_height;
            if (self.hover_row != null and self.hover_row.? == i) {
                canvas.fillRect(layout.margin, row_y, layout.width - layout.margin * 2, layout.row_height, palette.surface0);
            }
            const name_ext = canvas.measureText(dev.name());
            const value_ext = canvas.measureText(values[i]);
            const status_ext = canvas.measureText(dev.status());
            const name_y = row_y + @divTrunc(layout.row_height - name_ext.height, 2);
            const value_y = row_y + @divTrunc(layout.row_height - value_ext.height, 2);
            const status_y = row_y + @divTrunc(layout.row_height - status_ext.height, 2);
            canvas.drawTextAt(@floatFromInt(layout.margin), @floatFromInt(name_y), dev.name(), text_color);
            canvas.drawTextAt(@floatFromInt(value_x), @floatFromInt(value_y), values[i], text_color);
            canvas.drawTextAt(@floatFromInt(status_x), @floatFromInt(status_y), dev.status(), text_color);
        }
    }
};

test "battery widget hover row hit testing" {
    var w: Widget = .{ .layout = .{}, .list = .{ .devices = undefined, .count = 2 } };
    const x = w.layout.margin + 5;
    const y1 = w.layout.margin + w.layout.row_height + 4;
    try std.testing.expect(w.pointerMotion(x, y1));
    try std.testing.expectEqual(@as(?usize, 1), w.hover_row);
    try std.testing.expect(!w.pointerMotion(x + 1, y1 + 1));
    try std.testing.expect(w.pointerLeave());
    try std.testing.expectEqual(@as(?usize, null), w.hover_row);
}
