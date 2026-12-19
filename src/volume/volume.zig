//! Native vertical volume controller widget: wpctl state/commands, slim rail
//! rendering and pointer hit-testing. Owns no Wayland state; the popup manager
//! hosts it.

const std = @import("std");
const Io = std.Io;
const blocks = @import("../blocks.zig");
const ui = @import("../popup/ui.zig");

pub const width: i32 = 72;
pub const height: i32 = 210;

const track = ui.Rect{ .x = @divTrunc(width, 2) - 2, .y = 52, .w = 4, .h = 146 };
const knob_w: i32 = 20;
const knob_h: i32 = 8;
const title_y: i32 = 10;
const percent_y: i32 = 28;

pub fn volumePercentForY(py: i32) u8 {
    const rel = std.math.clamp(py - track.y, 0, track.h);
    const inverted = track.h - rel;
    return @intCast(@divTrunc(inverted * 100 + @divTrunc(track.h, 2), track.h));
}

fn runShortCommand(gpa: std.mem.Allocator, io: Io, argv: []const []const u8) ![]u8 {
    const res = try std.process.run(gpa, io, .{
        .argv = argv,
        .stdout_limit = .limited(4096),
        .stderr_limit = .limited(1024),
        .timeout = .{ .duration = .{ .raw = Io.Duration.fromMilliseconds(400), .clock = .awake } },
    });
    defer gpa.free(res.stderr);
    if (!res.term.success()) {
        gpa.free(res.stdout);
        return error.CommandFailed;
    }
    return res.stdout;
}

pub const Widget = struct {
    io: Io,
    gpa: std.mem.Allocator,
    percent: u8 = 50,
    muted: bool = false,
    pending_volume: ?u8 = null,
    last_apply_ms: i64 = 0,
    dragging: bool = false,
    sound_dirty: bool = false,

    pub fn init(io: Io, gpa: std.mem.Allocator) Widget {
        var w = Widget{ .io = io, .gpa = gpa };
        w.query();
        return w;
    }

    fn query(self: *Widget) void {
        const out = runShortCommand(self.gpa, self.io, &.{ "wpctl", "get-volume", "@DEFAULT_AUDIO_SINK@" }) catch return;
        defer self.gpa.free(out);
        if (blocks.parseWpctlVolume(out)) |info| {
            self.percent = info.percent;
            self.muted = info.muted;
        }
    }

    fn apply(self: *Widget, percent: u8) void {
        var pct_buf: [32]u8 = undefined;
        const pct = std.mem.print(&pct_buf, "{d}%", .{percent}) catch return;
        const out = runShortCommand(self.gpa, self.io, &.{ "wpctl", "set-volume", "@DEFAULT_AUDIO_SINK@", pct }) catch return;
        self.gpa.free(out);
        if (self.muted) {
            const mute_out = runShortCommand(self.gpa, self.io, &.{ "wpctl", "set-mute", "@DEFAULT_AUDIO_SINK@", "0" }) catch null;
            if (mute_out) |m| self.gpa.free(m);
            self.muted = false;
        }
        self.sound_dirty = true;
    }

    fn maybeApply(self: *Widget, force: bool) void {
        const now = Io.Clock.awake.now(self.io).toMilliseconds();
        if (!force and now - self.last_apply_ms < 40) {
            self.pending_volume = self.percent;
            return;
        }
        const pct = self.pending_volume orelse self.percent;
        self.pending_volume = null;
        self.last_apply_ms = now;
        self.apply(pct);
    }

    fn updateFromPointer(self: *Widget, py: i32, force: bool) bool {
        const pct = volumePercentForY(py);
        if (pct == self.percent and !self.muted) return false;
        self.percent = pct;
        self.muted = false;
        self.maybeApply(force);
        return true;
    }

    pub fn takeSoundDirty(self: *Widget) bool {
        const dirty = self.sound_dirty;
        self.sound_dirty = false;
        return dirty;
    }

    pub fn render(self: *const Widget, canvas: *ui.Canvas, palette: ui.Palette) void {
        canvas.fill(palette.base);
        canvas.frameRect(.{ .x = 0, .y = 0, .w = width, .h = height }, palette.surface2);

        const title = if (self.muted) "Muted" else "Volume";
        canvas.drawTextCentered(@divTrunc(width, 2), title_y, title, palette.text);

        var pct_buf: [16]u8 = undefined;
        const pct_text = std.mem.print(&pct_buf, "{d}%", .{self.percent}) catch "";
        canvas.drawTextCentered(@divTrunc(width, 2), percent_y, pct_text, palette.text);

        // Slim vertical rail; knob travels top (100%) to bottom (0%).
        canvas.fillRect(track.x, track.y, track.w, track.h, palette.surface0);
        const knob_travel = track.h - knob_h;
        const knob_offset: i32 = @intCast(@divTrunc(@as(i64, 100 - self.percent) * knob_travel + 50, 100));
        const knob_y = track.y + knob_offset;
        const filled_top = knob_y + @divTrunc(knob_h, 2);
        if (filled_top < track.y + track.h) {
            canvas.fillRect(track.x, filled_top, track.w, track.y + track.h - filled_top, palette.accent);
        }
        const knob_x = @divTrunc(width, 2) - @divTrunc(knob_w, 2);
        canvas.fillRect(knob_x, knob_y, knob_w, knob_h, palette.text);
        canvas.frameRect(.{ .x = knob_x, .y = knob_y, .w = knob_w, .h = knob_h }, palette.surface2);
    }

    /// Returns true when the visual state changed and needs a redraw.
    pub fn pointerPress(self: *Widget, px: i32, py: i32) bool {
        const hit = ui.Rect{
            .x = @divTrunc(width, 2) - @divTrunc(knob_w, 2) - 4,
            .y = track.y - knob_h,
            .w = knob_w + 8,
            .h = track.h + knob_h * 2,
        };
        if (!hit.contains(px, py)) return false;
        self.dragging = true;
        return self.updateFromPointer(py, false);
    }

    /// Returns true when drag motion changed the visual state.
    pub fn pointerMotion(self: *Widget, px: i32, py: i32) bool {
        _ = px;
        if (!self.dragging) return false;
        return self.updateFromPointer(py, false);
    }

    pub fn pointerRelease(self: *Widget) void {
        if (!self.dragging) return;
        self.dragging = false;
        self.maybeApply(true);
    }

    pub fn pointerLeave(self: *Widget) void {
        if (!self.dragging) return;
        self.dragging = false;
        self.maybeApply(true);
    }
};

// --- tests ------------------------------------------------------------------------

test "vertical volume slider hit math is clamped to 0..100" {
    try std.testing.expectEqual(@as(u8, 100), volumePercentForY(0));
    try std.testing.expectEqual(@as(u8, 100), volumePercentForY(track.y));
    try std.testing.expectEqual(@as(u8, 0), volumePercentForY(track.y + track.h));
    try std.testing.expectEqual(@as(u8, 0), volumePercentForY(1000));
    try std.testing.expectEqual(@as(u8, 50), volumePercentForY(track.y + @divTrunc(track.h, 2)));
}
