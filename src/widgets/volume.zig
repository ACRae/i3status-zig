//! Native vertical volume controller widget: wpctl state/commands, slim rail
//! rendering and pointer hit-testing. Owns no Wayland state; the popup manager
//! hosts it.

const std = @import("std");
const Io = std.Io;
const blocks = @import("../blocks.zig");
const config = @import("../config.zig");
const ui = @import("../popup/ui.zig");

fn trackRect(layout: *const config.VolumeConfig) ui.Rect {
    return .{
        .x = @divTrunc(layout.width, 2) - @divTrunc(layout.rail_width, 2),
        .y = layout.rail_y,
        .w = layout.rail_width,
        .h = layout.rail_h,
    };
}

fn hitRect(layout: *const config.VolumeConfig) ui.Rect {
    return .{
        .x = @divTrunc(layout.width, 2) - @divTrunc(layout.knob_width, 2) - 4,
        .y = layout.rail_y - layout.knob_height,
        .w = layout.knob_width + 8,
        .h = layout.rail_h + layout.knob_height * 2,
    };
}

pub fn volumePercentForY(layout: *const config.VolumeConfig, py: i32) u8 {
    const track = trackRect(layout);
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
    layout: config.VolumeConfig = .{},
    sink: []const u8 = "@DEFAULT_AUDIO_SINK@",
    percent: u8 = 50,
    muted: bool = false,
    pending_volume: ?u8 = null,
    last_apply_ms: i64 = 0,
    dragging: bool = false,
    hovered: bool = false,
    sound_dirty: bool = false,

    pub fn init(io: Io, gpa: std.mem.Allocator, layout: *const config.VolumeConfig, sound_sink: ?[]const u8) Widget {
        var w = Widget{
            .io = io,
            .gpa = gpa,
            .layout = layout.*,
            .sink = layout.sink orelse sound_sink orelse "@DEFAULT_AUDIO_SINK@",
        };
        w.query();
        return w;
    }

    fn query(self: *Widget) void {
        const out = runShortCommand(self.gpa, self.io, &.{ "wpctl", "get-volume", self.sink }) catch return;
        defer self.gpa.free(out);
        if (blocks.parseWpctlVolume(out)) |info| {
            self.percent = info.percent;
            self.muted = info.muted;
        }
    }

    fn apply(self: *Widget, percent: u8) void {
        var pct_buf: [32]u8 = undefined;
        const pct = std.mem.print(&pct_buf, "{d}%", .{percent}) catch return;
        const out = runShortCommand(self.gpa, self.io, &.{ "wpctl", "set-volume", self.sink, pct }) catch return;
        self.gpa.free(out);
        if (self.muted) {
            const mute_out = runShortCommand(self.gpa, self.io, &.{ "wpctl", "set-mute", self.sink, "0" }) catch null;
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
        const pct = volumePercentForY(&self.layout, py);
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
        const layout = &self.layout;
        const track = trackRect(layout);
        canvas.fill(palette.base);
        canvas.frameRect(.{ .x = 0, .y = 0, .w = layout.width, .h = layout.height }, palette.surface2);

        const title = if (self.muted) "Muted" else "Volume";
        canvas.drawTextCentered(@divTrunc(layout.width, 2), layout.title_y, title, palette.text);

        var pct_buf: [16]u8 = undefined;
        const pct_text = std.mem.print(&pct_buf, "{d}%", .{self.percent}) catch "";
        canvas.drawTextCentered(@divTrunc(layout.width, 2), layout.percent_y, pct_text, palette.text);

        // Slim vertical rail; knob travels top (100%) to bottom (0%).
        const active = self.hovered or self.dragging;
        canvas.fillRect(track.x, track.y, track.w, track.h, if (active) palette.surface1 else palette.surface0);
        const knob_travel = track.h - layout.knob_height;
        const knob_offset: i32 = @intCast(@divTrunc(@as(i64, 100 - self.percent) * knob_travel + 50, 100));
        const knob_y = track.y + knob_offset;
        const filled_top = knob_y + @divTrunc(layout.knob_height, 2);
        if (filled_top < track.y + track.h) {
            canvas.fillRect(track.x, filled_top, track.w, track.y + track.h - filled_top, palette.accent);
        }
        const knob_x = @divTrunc(layout.width, 2) - @divTrunc(layout.knob_width, 2);
        canvas.fillRect(knob_x, knob_y, layout.knob_width, layout.knob_height, if (active) palette.accent else palette.text);
        canvas.frameRect(.{ .x = knob_x, .y = knob_y, .w = layout.knob_width, .h = layout.knob_height }, if (active) palette.text else palette.surface2);
    }

    /// Returns true when the visual state changed and needs a redraw.
    pub fn pointerPress(self: *Widget, px: i32, py: i32) bool {
        if (!hitRect(&self.layout).contains(px, py)) return false;
        var changed = false;
        if (!self.hovered) {
            self.hovered = true;
            changed = true;
        }
        if (!self.dragging) {
            self.dragging = true;
            changed = true;
        }
        if (self.updateFromPointer(py, false)) changed = true;
        return changed;
    }

    pub fn isHoveringInteractive(self: *const Widget) bool {
        return self.hovered or self.dragging;
    }

    /// Updates hover/drag state from pointer motion; returns true when the
    /// visual state changed.
    pub fn pointerMotion(self: *Widget, px: i32, py: i32) bool {
        var changed = false;
        const hover_now = self.dragging or hitRect(&self.layout).contains(px, py);
        if (hover_now != self.hovered) {
            self.hovered = hover_now;
            changed = true;
        }
        if (self.dragging and self.updateFromPointer(py, false)) changed = true;
        return changed;
    }

    pub fn pointerRelease(self: *Widget, px: i32, py: i32) bool {
        const was_dragging = self.dragging;
        if (was_dragging) {
            self.dragging = false;
            self.maybeApply(true);
        }
        const hover_now = hitRect(&self.layout).contains(px, py);
        const hover_changed = hover_now != self.hovered;
        self.hovered = hover_now;
        return was_dragging or hover_changed;
    }

    pub fn pointerLeave(self: *Widget) bool {
        var changed = false;
        if (self.dragging) {
            self.dragging = false;
            self.maybeApply(true);
            changed = true;
        }
        if (self.hovered) {
            self.hovered = false;
            changed = true;
        }
        return changed;
    }
};

// --- tests ------------------------------------------------------------------------

test "vertical volume slider hit math is clamped to 0..100" {
    const layout: config.VolumeConfig = .{};
    const track = trackRect(&layout);
    try std.testing.expectEqual(@as(u8, 100), volumePercentForY(&layout, 0));
    try std.testing.expectEqual(@as(u8, 100), volumePercentForY(&layout, track.y));
    try std.testing.expectEqual(@as(u8, 0), volumePercentForY(&layout, track.y + track.h));
    try std.testing.expectEqual(@as(u8, 0), volumePercentForY(&layout, 1000));
    try std.testing.expectEqual(@as(u8, 50), volumePercentForY(&layout, track.y + @divTrunc(track.h, 2)));
}

test "volume widget hover enters, stays and leaves the rail hit area" {
    const layout: config.VolumeConfig = .{};
    var w: Widget = .{ .io = std.testing.io, .gpa = std.testing.allocator, .layout = layout };
    const hit = hitRect(&layout);
    try std.testing.expect(w.pointerMotion(hit.x + 2, hit.y + 2));
    try std.testing.expect(w.hovered);
    try std.testing.expect(!w.pointerMotion(hit.x + 3, hit.y + 3));
    try std.testing.expect(w.pointerMotion(0, 0));
    try std.testing.expect(!w.hovered);
    try std.testing.expect(!w.pointerLeave());
}
