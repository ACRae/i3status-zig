//! Native calendar popup widget: date math, month grid rendering and hit
//! testing. Owns no Wayland state; the popup manager hosts it.

const std = @import("std");
const Io = std.Io;
const blocks = @import("../blocks.zig");
const config = @import("../config.zig");
const ui = @import("../popup/ui.zig");

fn prevRect(layout: *const config.CalendarConfig) ui.Rect {
    return .{ .x = layout.margin, .y = layout.header_y, .w = layout.header_h, .h = layout.header_h };
}
fn nextRect(layout: *const config.CalendarConfig) ui.Rect {
    return .{ .x = layout.width - layout.margin - layout.header_h, .y = layout.header_y, .w = layout.header_h, .h = layout.header_h };
}
fn titleRect(layout: *const config.CalendarConfig) ui.Rect {
    const side = layout.margin + layout.header_h + 4;
    return .{ .x = side, .y = layout.header_y, .w = layout.width - 2 * side, .h = layout.header_h };
}

pub const Date = struct {
    year: i32,
    month: u8,
    day: u8,
};

pub fn isLeapYear(year: i32) bool {
    return (@mod(year, 4) == 0 and @mod(year, 100) != 0) or @mod(year, 400) == 0;
}

pub fn daysInMonth(year: i32, month: u8) u8 {
    return switch (month) {
        1, 3, 5, 7, 8, 10, 12 => 31,
        4, 6, 9, 11 => 30,
        2 => if (isLeapYear(year)) 29 else 28,
        else => 30,
    };
}

pub fn civilFromDays(days_since_epoch: i64) Date {
    const z = days_since_epoch + 719468;
    const era = @divFloor(z, 146097);
    const doe = z - era * 146097;
    const yoe = @divFloor(doe - @divFloor(doe, 1460) + @divFloor(doe, 36524) - @divFloor(doe, 146096), 365);
    const y = yoe + era * 400;
    const doy = doe - (365 * yoe + @divFloor(yoe, 4) - @divFloor(yoe, 100));
    const mp = @divFloor(5 * doy + 2, 153);
    const d = doy - @divFloor(153 * mp + 2, 5) + 1;
    const m = if (mp < 10) mp + 3 else mp - 9;
    return .{
        .year = @intCast(y + (if (m <= 2) @as(i64, 1) else 0)),
        .month = @intCast(m),
        .day = @intCast(d),
    };
}

pub fn daysFromCivil(date: Date) i64 {
    const y: i64 = @as(i64, date.year) - (if (date.month <= 2) @as(i64, 1) else 0);
    const era = @divFloor(y, 400);
    const yoe = y - era * 400;
    const m: i64 = date.month;
    const doy = @divFloor(153 * (m + (if (m > 2) @as(i64, -3) else @as(i64, 9))) + 2, 5) + @as(i64, date.day) - 1;
    const doe = yoe * 365 + @divFloor(yoe, 4) - @divFloor(yoe, 100) + doy;
    return era * 146097 + doe - 719468;
}

/// Monday = 0 ... Sunday = 6.
pub fn weekdayMonday(days_since_epoch: i64) u8 {
    return @intCast(@mod(days_since_epoch + 3, 7));
}

pub fn currentLocalDate(io: Io, gpa: std.mem.Allocator) Date {
    const epoch = Io.Clock.real.now(io).toSeconds();
    const offset = blocks.localOffsetSeconds(io, gpa);
    const local = epoch + offset;
    return civilFromDays(@divFloor(local, 86400));
}

fn addMonths(year: i32, month: u8, delta: i32) struct { year: i32, month: u8 } {
    const idx: i64 = @as(i64, year) * 12 + @as(i64, month - 1) + delta;
    return .{
        .year = @intCast(@divFloor(idx, 12)),
        .month = @intCast(@mod(idx, 12) + 1),
    };
}

const month_names = [_][]const u8{
    "January", "February", "March",     "April",   "May",      "June",
    "July",    "August",   "September", "October", "November", "December",
};
const weekday_names_monday = [_][]const u8{ "Mo", "Tu", "We", "Th", "Fr", "Sa", "Su" };
const weekday_names_sunday = [_][]const u8{ "Su", "Mo", "Tu", "We", "Th", "Fr", "Sa" };

pub const Hover = enum { none, prev, next, title, day };

pub const Widget = struct {
    layout: config.CalendarConfig = .{},
    today: Date = .{ .year = 1970, .month = 1, .day = 1 },
    view_year: i32 = 1970,
    view_month: u8 = 1,
    hover: Hover = .none,
    hover_day: u8 = 0,

    pub fn init(io: Io, gpa: std.mem.Allocator, layout: *const config.CalendarConfig) Widget {
        const today = currentLocalDate(io, gpa);
        return .{
            .layout = layout.*,
            .today = today,
            .view_year = today.year,
            .view_month = today.month,
        };
    }

    pub fn render(self: *const Widget, canvas: *ui.Canvas, palette: ui.Palette) void {
        const layout = &self.layout;
        const prev = prevRect(layout);
        const next = nextRect(layout);
        canvas.fill(palette.base);
        canvas.frameRect(.{ .x = 0, .y = 0, .w = layout.width, .h = layout.height }, palette.surface2);

        canvas.fillRect(prev.x, prev.y, prev.w, prev.h, if (self.hover == .prev) palette.surface1 else palette.surface0);
        canvas.frameRect(prev, if (self.hover == .prev) palette.accent else palette.surface2);
        canvas.drawTextCentered(prev.x + @divTrunc(prev.w, 2), prev.y, "<", palette.text);

        canvas.fillRect(next.x, next.y, next.w, next.h, if (self.hover == .next) palette.surface1 else palette.surface0);
        canvas.frameRect(next, if (self.hover == .next) palette.accent else palette.surface2);
        canvas.drawTextCentered(next.x + @divTrunc(next.w, 2), next.y, ">", palette.text);

        var title_buf: [64]u8 = undefined;
        const title = std.mem.print(&title_buf, "{s} {d}", .{ month_names[self.view_month - 1], self.view_year }) catch "";
        if (self.hover == .title) {
            const tr = titleRect(layout);
            canvas.fillRect(tr.x, tr.y, tr.w, tr.h, palette.surface0);
        }
        canvas.drawTextCentered(@divTrunc(layout.width, 2), layout.header_y, title, if (self.hover == .title) palette.accent else palette.text);

        const names = if (layout.week_start == .monday) &weekday_names_monday else &weekday_names_sunday;
        var col: usize = 0;
        while (col < 7) : (col += 1) {
            const cx = layout.grid_x + @as(i32, @intCast(col)) * layout.cell_w + @divTrunc(layout.cell_w, 2);
            canvas.drawTextCentered(cx, layout.weekday_y, names[col], palette.surface2);
        }

        const first_days = daysFromCivil(.{ .year = self.view_year, .month = self.view_month, .day = 1 });
        const monday_offset = weekdayMonday(first_days);
        const offset: usize = if (layout.week_start == .monday) monday_offset else (monday_offset + 1) % 7;
        const count: usize = daysInMonth(self.view_year, self.view_month);
        var day: usize = 1;
        while (day <= count) : (day += 1) {
            const idx_cell = offset + day - 1;
            const row = idx_cell / 7;
            const col_i = idx_cell % 7;
            if (row >= 6) continue;
            const x = layout.grid_x + @as(i32, @intCast(col_i)) * layout.cell_w;
            const y = layout.grid_y + @as(i32, @intCast(row)) * layout.cell_h;
            const is_today = self.view_year == self.today.year and
                self.view_month == self.today.month and day == self.today.day;
            const is_hovered = self.hover == .day and self.hover_day == day;
            if (is_today) {
                canvas.fillRect(x + 2, y + 2, layout.cell_w - 4, layout.cell_h - 4, palette.accent);
            } else if (is_hovered) {
                canvas.fillRect(x + 2, y + 2, layout.cell_w - 4, layout.cell_h - 4, palette.surface0);
            }
            var day_buf: [8]u8 = undefined;
            const day_str = std.mem.print(&day_buf, "{d}", .{day}) catch "";
            canvas.drawTextCentered(x + @divTrunc(layout.cell_w, 2), y + 2, day_str, if (is_today) palette.state_text else palette.text);
        }
    }

    fn dayAt(self: *const Widget, px: i32, py: i32) ?u8 {
        const layout = &self.layout;
        const grid_w = layout.cell_w * 7;
        const grid_h = layout.cell_h * 6;
        if (px < layout.grid_x or px >= layout.grid_x + grid_w) return null;
        if (py < layout.grid_y or py >= layout.grid_y + grid_h) return null;
        const col: usize = @intCast(@divTrunc(px - layout.grid_x, layout.cell_w));
        const row: usize = @intCast(@divTrunc(py - layout.grid_y, layout.cell_h));
        const first_days = daysFromCivil(.{ .year = self.view_year, .month = self.view_month, .day = 1 });
        const monday_offset = weekdayMonday(first_days);
        const offset: usize = if (layout.week_start == .monday) monday_offset else (monday_offset + 1) % 7;
        const cell = row * 7 + col;
        if (cell < offset) return null;
        const day = cell - offset + 1;
        const count: usize = daysInMonth(self.view_year, self.view_month);
        if (day > count) return null;
        return @intCast(day);
    }

    fn shiftMonth(self: *Widget, delta: i32) bool {
        const next = addMonths(self.view_year, self.view_month, delta);
        if (next.year == self.view_year and next.month == self.view_month) return false;
        self.view_year = next.year;
        self.view_month = next.month;
        if (self.hover == .day) {
            self.hover = .none;
            self.hover_day = 0;
        }
        return true;
    }

    /// Updates hover state from pointer motion; returns true when the
    /// highlighted element changed and a redraw is needed.
    pub fn pointerMotion(self: *Widget, px: i32, py: i32) bool {
        var new_hover: Hover = .none;
        var new_day: u8 = 0;
        if (prevRect(&self.layout).contains(px, py)) {
            new_hover = .prev;
        } else if (nextRect(&self.layout).contains(px, py)) {
            new_hover = .next;
        } else if (titleRect(&self.layout).contains(px, py)) {
            new_hover = .title;
        } else if (self.dayAt(px, py)) |day| {
            new_hover = .day;
            new_day = day;
        }
        if (new_hover == self.hover and new_day == self.hover_day) return false;
        self.hover = new_hover;
        self.hover_day = new_day;
        return true;
    }

    pub fn pointerLeave(self: *Widget) bool {
        if (self.hover == .none) return false;
        self.hover = .none;
        self.hover_day = 0;
        return true;
    }

    /// Returns true when the view changed and needs a redraw.
    pub fn pointerPress(self: *Widget, px: i32, py: i32) bool {
        if (prevRect(&self.layout).contains(px, py)) return self.shiftMonth(-1);
        if (nextRect(&self.layout).contains(px, py)) return self.shiftMonth(1);
        if (titleRect(&self.layout).contains(px, py)) {
            const changed = self.view_year != self.today.year or self.view_month != self.today.month;
            self.view_year = self.today.year;
            self.view_month = self.today.month;
            if (self.hover == .day) {
                self.hover = .none;
                self.hover_day = 0;
            }
            return changed;
        }
        return false;
    }

    /// Keyboard navigation; returns true when the view changed.
    pub fn key(self: *Widget, key_code: u32) bool {
        // KEY_LEFT/KEY_RIGHT (evdev and xkb-offset variants).
        if (key_code == 105 or key_code == 113) return self.shiftMonth(-1);
        if (key_code == 106 or key_code == 114) return self.shiftMonth(1);
        return false;
    }
};

pub fn calendarFirstOffset(year: i32, month: u8) u8 {
    return weekdayMonday(daysFromCivil(.{ .year = year, .month = month, .day = 1 }));
}

// --- tests ------------------------------------------------------------------------

test "calendar date math and month navigation" {
    const d: Date = .{ .year = 2026, .month = 12, .day = 19 };
    try std.testing.expectEqual(@as(i64, 20806), daysFromCivil(d));
    const roundtrip = civilFromDays(daysFromCivil(d));
    try std.testing.expectEqual(d.year, roundtrip.year);
    try std.testing.expectEqual(d.month, roundtrip.month);
    try std.testing.expectEqual(d.day, roundtrip.day);
    try std.testing.expectEqual(@as(u8, 5), weekdayMonday(daysFromCivil(d))); // Saturday

    try std.testing.expectEqual(@as(u8, 1), calendarFirstOffset(2026, 12)); // Tue
    try std.testing.expectEqual(@as(u8, 31), daysInMonth(2026, 12));
    try std.testing.expectEqual(@as(u8, 29), daysInMonth(2024, 2));
    try std.testing.expectEqual(@as(u8, 28), daysInMonth(2026, 2));

    const next = addMonths(2026, 12, 1);
    try std.testing.expectEqual(@as(i32, 2027), next.year);
    try std.testing.expectEqual(@as(u8, 1), next.month);
    const prev = addMonths(2026, 1, -1);
    try std.testing.expectEqual(@as(i32, 2025), prev.year);
    try std.testing.expectEqual(@as(u8, 12), prev.month);
}

test "calendar widget buttons and title hit testing" {
    const today: Date = .{ .year = 2026, .month = 12, .day = 19 };
    var w: Widget = .{ .today = today, .view_year = today.year, .view_month = today.month };
    const next = nextRect(&w.layout);
    try std.testing.expect(w.pointerPress(next.x + 5, next.y + 5));
    try std.testing.expectEqual(@as(i32, 2027), w.view_year);
    try std.testing.expectEqual(@as(u8, 1), w.view_month);
    const prev = prevRect(&w.layout);
    try std.testing.expect(w.pointerPress(prev.x + 5, prev.y + 5));
    try std.testing.expect(w.pointerPress(prev.x + 5, prev.y + 5));
    try std.testing.expectEqual(@as(i32, 2026), w.view_year);
    try std.testing.expectEqual(@as(u8, 11), w.view_month);
    const title = titleRect(&w.layout);
    try std.testing.expect(w.pointerPress(title.x + 5, title.y + 5));
    try std.testing.expectEqual(@as(u8, 12), w.view_month);
    try std.testing.expect(w.key(106));
    try std.testing.expectEqual(@as(u8, 1), w.view_month);
}

test "calendar widget hover tracks buttons, title and day cells" {
    const today: Date = .{ .year = 2026, .month = 12, .day = 19 };
    var w: Widget = .{ .today = today, .view_year = today.year, .view_month = today.month };
    const next = nextRect(&w.layout);
    try std.testing.expect(w.pointerMotion(next.x + 5, next.y + 5));
    try std.testing.expectEqual(Hover.next, w.hover);
    try std.testing.expect(!w.pointerMotion(next.x + 5, next.y + 5));
    const prev = prevRect(&w.layout);
    try std.testing.expect(w.pointerMotion(prev.x + 5, prev.y + 5));
    try std.testing.expectEqual(Hover.prev, w.hover);
    const title = titleRect(&w.layout);
    try std.testing.expect(w.pointerMotion(title.x + 5, title.y + 5));
    try std.testing.expectEqual(Hover.title, w.hover);
    // First weekday cell row (December 2026 starts on Tuesday -> Monday cell empty).
    const day_x = w.layout.grid_x + w.layout.cell_w + 5;
    const day_y = w.layout.grid_y + 5;
    try std.testing.expect(w.pointerMotion(day_x, day_y));
    try std.testing.expectEqual(Hover.day, w.hover);
    try std.testing.expectEqual(@as(u8, 1), w.hover_day);
    try std.testing.expect(w.pointerLeave());
    try std.testing.expectEqual(Hover.none, w.hover);
    try std.testing.expect(!w.pointerLeave());
}
