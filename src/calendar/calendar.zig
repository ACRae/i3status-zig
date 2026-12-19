//! Native calendar popup widget: date math, month grid rendering and hit
//! testing. Owns no Wayland state; the popup manager hosts it.

const std = @import("std");
const Io = std.Io;
const blocks = @import("../blocks.zig");
const ui = @import("../popup/ui.zig");

pub const width: i32 = 216;
pub const height: i32 = 206;

const margin: i32 = 10;
const header_y: i32 = 10;
const header_h: i32 = 20;
const weekday_y: i32 = 34;
const grid_y: i32 = 52;
const cell_w: i32 = 28;
const cell_h: i32 = 24;
const grid_x: i32 = 10;
const prev_rect = ui.Rect{ .x = margin, .y = header_y, .w = 20, .h = header_h };
const next_rect = ui.Rect{ .x = width - margin - 20, .y = header_y, .w = 20, .h = header_h };
const title_rect = ui.Rect{ .x = margin + 24, .y = header_y, .w = width - 2 * (margin + 24), .h = header_h };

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
const weekday_names = [_][]const u8{ "Mo", "Tu", "We", "Th", "Fr", "Sa", "Su" };

pub const Widget = struct {
    today: Date = .{ .year = 1970, .month = 1, .day = 1 },
    view_year: i32 = 1970,
    view_month: u8 = 1,

    pub fn init(io: Io, gpa: std.mem.Allocator) Widget {
        const today = currentLocalDate(io, gpa);
        return .{
            .today = today,
            .view_year = today.year,
            .view_month = today.month,
        };
    }

    pub fn render(self: *const Widget, canvas: *ui.Canvas, palette: ui.Palette) void {
        canvas.fill(palette.base);
        canvas.frameRect(.{ .x = 0, .y = 0, .w = width, .h = height }, palette.surface2);

        canvas.fillRect(prev_rect.x, prev_rect.y, prev_rect.w, prev_rect.h, palette.surface0);
        canvas.frameRect(prev_rect, palette.surface2);
        canvas.drawTextCentered(prev_rect.x + @divTrunc(prev_rect.w, 2), prev_rect.y, "<", palette.text);

        canvas.fillRect(next_rect.x, next_rect.y, next_rect.w, next_rect.h, palette.surface0);
        canvas.frameRect(next_rect, palette.surface2);
        canvas.drawTextCentered(next_rect.x + @divTrunc(next_rect.w, 2), next_rect.y, ">", palette.text);

        var title_buf: [64]u8 = undefined;
        const title = std.mem.print(&title_buf, "{s} {d}", .{ month_names[self.view_month - 1], self.view_year }) catch "";
        canvas.drawTextCentered(@divTrunc(width, 2), header_y, title, palette.text);

        var col: usize = 0;
        while (col < 7) : (col += 1) {
            const cx = grid_x + @as(i32, @intCast(col)) * cell_w + @divTrunc(cell_w, 2);
            canvas.drawTextCentered(cx, weekday_y, weekday_names[col], palette.surface2);
        }

        const first_days = daysFromCivil(.{ .year = self.view_year, .month = self.view_month, .day = 1 });
        const offset: usize = weekdayMonday(first_days);
        const count: usize = daysInMonth(self.view_year, self.view_month);
        var day: usize = 1;
        while (day <= count) : (day += 1) {
            const idx_cell = offset + day - 1;
            const row = idx_cell / 7;
            const col_i = idx_cell % 7;
            if (row >= 6) continue;
            const x = grid_x + @as(i32, @intCast(col_i)) * cell_w;
            const y = grid_y + @as(i32, @intCast(row)) * cell_h;
            const is_today = self.view_year == self.today.year and
                self.view_month == self.today.month and day == self.today.day;
            if (is_today) {
                canvas.fillRect(x + 2, y + 2, cell_w - 4, cell_h - 4, palette.accent);
            }
            var day_buf: [4]u8 = undefined;
            const day_str = std.mem.print(&day_buf, "{d}", .{day}) catch "";
            canvas.drawTextCentered(x + @divTrunc(cell_w, 2), y + 2, day_str, if (is_today) palette.state_text else palette.text);
        }
    }

    fn shiftMonth(self: *Widget, delta: i32) bool {
        const next = addMonths(self.view_year, self.view_month, delta);
        if (next.year == self.view_year and next.month == self.view_month) return false;
        self.view_year = next.year;
        self.view_month = next.month;
        return true;
    }

    /// Returns true when the view changed and needs a redraw.
    pub fn pointerPress(self: *Widget, px: i32, py: i32) bool {
        if (prev_rect.contains(px, py)) return self.shiftMonth(-1);
        if (next_rect.contains(px, py)) return self.shiftMonth(1);
        if (title_rect.contains(px, py)) {
            const changed = self.view_year != self.today.year or self.view_month != self.today.month;
            self.view_year = self.today.year;
            self.view_month = self.today.month;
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
    try std.testing.expect(w.pointerPress(next_rect.x + 5, next_rect.y + 5));
    try std.testing.expectEqual(@as(i32, 2027), w.view_year);
    try std.testing.expectEqual(@as(u8, 1), w.view_month);
    try std.testing.expect(w.pointerPress(prev_rect.x + 5, prev_rect.y + 5));
    try std.testing.expect(w.pointerPress(prev_rect.x + 5, prev_rect.y + 5));
    try std.testing.expectEqual(@as(i32, 2026), w.view_year);
    try std.testing.expectEqual(@as(u8, 11), w.view_month);
    try std.testing.expect(w.pointerPress(title_rect.x + 5, title_rect.y + 5));
    try std.testing.expectEqual(@as(u8, 12), w.view_month);
    try std.testing.expect(w.key(106));
    try std.testing.expectEqual(@as(u8, 1), w.view_month);
}
