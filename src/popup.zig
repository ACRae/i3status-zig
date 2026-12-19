//! Native Wayland popup widgets: calendar and volume controller.
//!
//! Both widgets are layer-shell surfaces with square (hard-edged) rectangles and
//! an embedded antialiased bitmap font. No GTK/gsimplecal/C dependencies.

const std = @import("std");
const Io = std.Io;
const linux = std.os.linux;
const config = @import("config.zig");
const blocks = @import("blocks.zig");
const wayland = @import("wayland.zig");
const font = @import("font_data.zig");

pub const Kind = enum { calendar, volume };

pub const Request = struct {
    kind: Kind,
    /// Output-local top-left position (layer-shell margin coordinates).
    x: i32,
    y: i32,
    width: i32,
    height: i32,
};

pub const calendar_width: i32 = 216;
pub const calendar_height: i32 = 206;
pub const volume_width: i32 = 72;
pub const volume_height: i32 = 210;

const margin: i32 = 10;
const header_y: i32 = 10;
const header_h: i32 = 20;
const weekday_y: i32 = 34;
const weekday_h: i32 = 18;
const grid_y: i32 = 52;
const cell_w: i32 = 28;
const cell_h: i32 = 24;
const grid_x: i32 = 10;
const prev_rect = Rect{ .x = margin, .y = header_y, .w = 20, .h = header_h };
const next_rect = Rect{ .x = calendar_width - margin - 20, .y = header_y, .w = 20, .h = header_h };
const title_rect = Rect{ .x = margin + 24, .y = header_y, .w = calendar_width - 2 * (margin + 24), .h = header_h };
const volume_track_rect = Rect{ .x = @divTrunc(volume_width, 2) - 2, .y = 52, .w = 4, .h = 146 };
const volume_knob_w: i32 = 20;
const volume_knob_h: i32 = 8;
const volume_title_y: i32 = 10;
const volume_percent_y: i32 = 28;

pub const Rect = struct {
    x: i32,
    y: i32,
    w: i32,
    h: i32,

    fn contains(self: Rect, px: i32, py: i32) bool {
        return px >= self.x and px < self.x + self.w and py >= self.y and py < self.y + self.h;
    }
};

// --- calendar dates ---------------------------------------------------------------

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
    const days = @divFloor(local, 86400);
    return civilFromDays(days);
}

fn addMonths(year: i32, month: u8, delta: i32) struct { year: i32, month: u8 } {
    const idx: i64 = @as(i64, year) * 12 + @as(i64, month - 1) + delta;
    const y = @divFloor(idx, 12);
    const m = @mod(idx, 12) + 1;
    return .{ .year = @intCast(y), .month = @intCast(m) };
}

const month_names = [_][]const u8{
    "January", "February", "March",     "April",   "May",      "June",
    "July",    "August",   "September", "October", "November", "December",
};
const weekday_names = [_][]const u8{ "Mo", "Tu", "We", "Th", "Fr", "Sa", "Su" };

// --- colors / canvas --------------------------------------------------------------

pub const Rgb = struct {
    r: u8,
    g: u8,
    b: u8,
};

pub fn parseHexColor(text: []const u8) ?Rgb {
    var s = std.mem.trim(u8, text, " \t\r\n");
    if (s.len == 0 or s[0] != '#') return null;
    s = s[1..];
    if (s.len != 6 and s.len != 8) return null;
    const r = std.fmt.parseInt(u8, s[0..2], 16) catch return null;
    const g = std.fmt.parseInt(u8, s[2..4], 16) catch return null;
    const b = std.fmt.parseInt(u8, s[4..6], 16) catch return null;
    return .{ .r = r, .g = g, .b = b };
}

fn colorOr(text: []const u8, fallback: Rgb) Rgb {
    return parseHexColor(text) orelse fallback;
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
        return .{
            .text = colorOr(theme.foreground, .{ .r = 0xcd, .g = 0xd6, .b = 0xf4 }),
            .state_text = colorOr(theme.state_fg, .{ .r = 0x1e, .g = 0x1e, .b = 0x2e }),
            .accent = colorOr(theme.info_bg, .{ .r = 0x89, .g = 0xb4, .b = 0xfa }),
        };
    }
};

const Canvas = struct {
    pixels: [*]u32,
    width: i32,
    height: i32,

    fn fill(self: Canvas, color: Rgb) void {
        const v: u32 = (@as(u32, color.r) << 16) | (@as(u32, color.g) << 8) | color.b;
        var i: usize = 0;
        const count: usize = @intCast(self.width * self.height);
        while (i < count) : (i += 1) self.pixels[i] = v;
    }

    fn fillRect(self: Canvas, x: i32, y: i32, w: i32, h: i32, color: Rgb) void {
        var y0 = @max(y, 0);
        const y1 = @min(y + h, self.height);
        const x0 = @max(x, 0);
        const x1 = @min(x + w, self.width);
        if (x0 >= x1 or y0 >= y1) return;
        const v: u32 = (@as(u32, color.r) << 16) | (@as(u32, color.g) << 8) | color.b;
        while (y0 < y1) : (y0 += 1) {
            var px = x0;
            const row: usize = @intCast(y0 * self.width);
            while (px < x1) : (px += 1) {
                self.pixels[row + @as(usize, @intCast(px))] = v;
            }
        }
    }

    fn frameRect(self: Canvas, r: Rect, color: Rgb) void {
        self.fillRect(r.x, r.y, r.w, 1, color);
        self.fillRect(r.x, r.y + r.h - 1, r.w, 1, color);
        self.fillRect(r.x, r.y, 1, r.h, color);
        self.fillRect(r.x + r.w - 1, r.y, 1, r.h, color);
    }

    fn blendPixel(self: Canvas, x: i32, y: i32, color: Rgb, alpha: u8) void {
        if (x < 0 or y < 0 or x >= self.width or y >= self.height) return;
        const idx = @as(usize, @intCast(y)) * @as(usize, @intCast(self.width)) + @as(usize, @intCast(x));
        const dst = self.pixels[idx];
        const dr: u32 = (dst >> 16) & 0xff;
        const dg: u32 = (dst >> 8) & 0xff;
        const db: u32 = dst & 0xff;
        const a: u32 = alpha;
        const inv: u32 = 255 - a;
        const r = (@as(u32, color.r) * a + dr * inv + 127) / 255;
        const g = (@as(u32, color.g) * a + dg * inv + 127) / 255;
        const b = (@as(u32, color.b) * a + db * inv + 127) / 255;
        self.pixels[idx] = (r << 16) | (g << 8) | b;
    }

    fn drawText(self: Canvas, x: i32, y: i32, text: []const u8, color: Rgb) void {
        var cursor = x;
        for (text) |ch| {
            if (ch >= font.first_ascii and ch < font.first_ascii + font.glyph_count) {
                const idx: usize = ch - font.first_ascii;
                const glyph = font.glyphs[idx];
                var gy: usize = 0;
                while (gy < font.cell_height) : (gy += 1) {
                    var gx: usize = 0;
                    while (gx < font.cell_width) : (gx += 1) {
                        const alpha = glyph[gy][gx];
                        if (alpha != 0) {
                            self.blendPixel(cursor + @as(i32, @intCast(gx)), y + @as(i32, @intCast(gy)), color, alpha);
                        }
                    }
                }
            }
            cursor += @intCast(font.cell_width);
        }
    }

    fn drawTextCentered(self: Canvas, center_x: i32, y: i32, text: []const u8, color: Rgb) void {
        const w: i32 = @as(i32, @intCast(text.len)) * @as(i32, @intCast(font.cell_width));
        self.drawText(center_x - @divTrunc(w, 2), y, text, color);
    }
};

// --- buffers / Wayland state ------------------------------------------------------

const BufferSlot = struct {
    buffer_id: u32 = 0,
    offset: usize = 0,
    in_use: bool = false,
    released: bool = false,
};

fn closeRawFd(fd: std.posix.fd_t) void {
    _ = linux.close(fd);
}

fn checkSys(rc: usize) !usize {
    const signed: isize = @bitCast(rc);
    if (signed < 0 and signed > -4096) return error.SyscallFailed;
    return rc;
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

pub const Manager = struct {
    io: Io,
    gpa: std.mem.Allocator,
    env: *const std.process.Environ.Map,
    cfg: *const config.Config,

    display: ?wayland.Display = null,
    active: bool = false,
    kind: Kind = .calendar,
    x: i32 = 0,
    y: i32 = 0,
    width: i32 = 0,
    height: i32 = 0,
    configured: bool = false,
    surface_id: u32 = 0,
    layer_surface_id: u32 = 0,

    buffer_mem: ?[]align(std.heap.page_size_min) u8 = null,
    slots: [2]BufferSlot = .{ .{}, .{} },
    next_slot: usize = 0,
    needs_redraw: bool = false,

    pointer_x: i32 = 0,
    pointer_y: i32 = 0,
    dragging: bool = false,
    keyboard_focused: bool = false,

    today: Date = .{ .year = 1970, .month = 1, .day = 1 },
    view_year: i32 = 1970,
    view_month: u8 = 1,

    volume_percent: u8 = 50,
    volume_muted: bool = false,
    pending_volume: ?u8 = null,
    last_volume_apply_ms: i64 = 0,
    sound_dirty: bool = false,

    pub fn init(io: Io, gpa: std.mem.Allocator, env: *const std.process.Environ.Map, cfg: *const config.Config) Manager {
        return .{ .io = io, .gpa = gpa, .env = env, .cfg = cfg };
    }

    pub fn deinit(self: *Manager) void {
        self.closePopup();
    }

    pub fn pollFd(self: *const Manager) ?std.posix.fd_t {
        if (self.display) |d| {
            if (!d.closed) return d.fd;
        }
        return null;
    }

    pub fn takeSoundDirty(self: *Manager) bool {
        const v = self.sound_dirty;
        self.sound_dirty = false;
        return v;
    }

    pub fn toggle(self: *Manager, req: Request) void {
        if (self.active and self.kind == req.kind) {
            self.closePopup();
            return;
        }
        if (self.active) self.closePopup();
        self.openPopup(req) catch self.closePopup();
    }

    fn openPopup(self: *Manager, req: Request) !void {
        if (self.display == null) {
            self.display = try wayland.Display.connect(self.gpa, self.io, self.env);
        }
        self.kind = req.kind;
        self.x = req.x;
        self.y = req.y;
        self.width = req.width;
        self.height = req.height;
        self.surface_id = 0;
        self.layer_surface_id = 0;
        self.configured = false;
        self.keyboard_focused = false;
        self.dragging = false;
        self.needs_redraw = false;
        self.today = currentLocalDate(self.io, self.gpa);
        self.view_year = self.today.year;
        self.view_month = self.today.month;
        if (self.kind == .volume) self.queryVolume();

        const d = &self.display.?;
        const surface_id = try d.allocId(.surface);
        var b = wayland.Builder.init(d.compositor_id, wayland.msg.compositor_create_surface);
        try b.putU32(surface_id);
        try d.send(b.finish(), null);

        const layer_id = try d.allocId(.layer_surface);
        b = wayland.Builder.init(d.layer_shell_id, wayland.msg.layer_shell_get_layer_surface);
        try b.putU32(layer_id);
        try b.putU32(surface_id);
        try b.putU32(0); // compositor-chosen output; documented single/focused-output v1
        try b.putU32(3); // overlay layer
        try b.string("i3status-zig");
        try d.send(b.finish(), null);

        b = wayland.Builder.init(layer_id, wayland.msg.layer_surface_set_size);
        try b.putU32(@intCast(req.width));
        try b.putU32(@intCast(req.height));
        try d.send(b.finish(), null);

        b = wayland.Builder.init(layer_id, wayland.msg.layer_surface_set_anchor);
        try b.putU32(5); // top | left
        try d.send(b.finish(), null);

        b = wayland.Builder.init(layer_id, wayland.msg.layer_surface_set_exclusive_zone);
        try b.putI32(-1);
        try d.send(b.finish(), null);

        b = wayland.Builder.init(layer_id, wayland.msg.layer_surface_set_margin);
        try b.putI32(req.y);
        try b.putI32(0);
        try b.putI32(0);
        try b.putI32(req.x);
        try d.send(b.finish(), null);

        b = wayland.Builder.init(layer_id, wayland.msg.layer_surface_set_keyboard_interactivity);
        try b.putU32(1); // exclusive
        try d.send(b.finish(), null);

        b = wayland.Builder.init(surface_id, wayland.msg.surface_commit);
        try d.send(b.finish(), null);

        self.surface_id = surface_id;
        self.layer_surface_id = layer_id;
        self.active = true;
    }

    fn closePopup(self: *Manager) void {
        const had_display = self.display != null;
        if (self.display) |*d| {
            if (!d.closed) {
                if (self.layer_surface_id != 0) {
                    var b = wayland.Builder.init(self.layer_surface_id, wayland.msg.layer_surface_destroy);
                    d.send(b.finish(), null) catch {};
                }
                if (self.surface_id != 0) {
                    var b = wayland.Builder.init(self.surface_id, wayland.msg.surface_destroy);
                    d.send(b.finish(), null) catch {};
                }
                for (self.slots) |slot| {
                    if (slot.buffer_id != 0) {
                        var b = wayland.Builder.init(slot.buffer_id, wayland.msg.buffer_destroy);
                        d.send(b.finish(), null) catch {};
                    }
                }
            }
            d.deinit();
            self.display = null;
        }
        if (!had_display and self.display != null) self.display = null;
        self.active = false;
        self.configured = false;
        self.surface_id = 0;
        self.layer_surface_id = 0;
        self.slots = .{ .{}, .{} };
        if (self.buffer_mem) |mem| {
            std.posix.munmap(mem);
            self.buffer_mem = null;
        }
        self.dragging = false;
        self.keyboard_focused = false;
        self.needs_redraw = false;
    }

    fn fail(self: *Manager) void {
        self.closePopup();
    }

    fn queryVolume(self: *Manager) void {
        const out = runShortCommand(self.gpa, self.io, &.{ "wpctl", "get-volume", "@DEFAULT_AUDIO_SINK@" }) catch return;
        defer self.gpa.free(out);
        if (blocks.parseWpctlVolume(out)) |info| {
            self.volume_percent = info.percent;
            self.volume_muted = info.muted;
        }
    }

    fn applyVolume(self: *Manager, percent: u8) void {
        var pct_buf: [32]u8 = undefined;
        const pct = std.mem.print(&pct_buf, "{d}%", .{percent}) catch return;
        const out = runShortCommand(self.gpa, self.io, &.{ "wpctl", "set-volume", "@DEFAULT_AUDIO_SINK@", pct }) catch return;
        self.gpa.free(out);
        if (self.volume_muted) {
            const mute_out = runShortCommand(self.gpa, self.io, &.{ "wpctl", "set-mute", "@DEFAULT_AUDIO_SINK@", "0" }) catch null;
            if (mute_out) |m| self.gpa.free(m);
            self.volume_muted = false;
        }
        self.sound_dirty = true;
    }

    fn maybeApplyVolume(self: *Manager, force: bool) void {
        const now = Io.Clock.awake.now(self.io).toMilliseconds();
        if (!force and now - self.last_volume_apply_ms < 40) {
            self.pending_volume = self.volume_percent;
            return;
        }
        const pct = self.pending_volume orelse self.volume_percent;
        self.pending_volume = null;
        self.last_volume_apply_ms = now;
        self.applyVolume(pct);
    }

    fn updateVolumeFromPointer(self: *Manager, py: i32, force: bool) void {
        const pct = volumePercentForY(py);
        if (pct != self.volume_percent or self.volume_muted) {
            self.volume_percent = pct;
            self.volume_muted = false;
            self.maybeApplyVolume(force);
            self.draw();
        }
    }

    fn createBuffers(self: *Manager) !void {
        const d = &self.display.?;
        const stride: usize = @intCast(self.width * 4);
        const buf_bytes: usize = stride * @as(usize, @intCast(self.height));
        const total = buf_bytes * 2;

        const fd = try std.posix.memfd_create("i3status-zig-popup", 0);
        defer closeRawFd(fd);
        _ = try checkSys(linux.ftruncate(fd, @intCast(total)));
        const mem = try std.posix.mmap(
            null,
            total,
            .{ .READ = true, .WRITE = true },
            .{ .TYPE = .SHARED },
            fd,
            0,
        );
        errdefer std.posix.munmap(mem);

        const pool_id = try d.allocId(.shm_pool);
        var b = wayland.Builder.init(d.shm_id, wayland.msg.shm_create_pool);
        try b.putU32(pool_id);
        try b.putI32(@intCast(total));
        try d.send(b.finish(), fd);

        var i: usize = 0;
        while (i < 2) : (i += 1) {
            const buffer_id = try d.allocId(.buffer);
            b = wayland.Builder.init(pool_id, wayland.msg.shm_pool_create_buffer);
            try b.putU32(buffer_id);
            try b.putI32(@intCast(i * buf_bytes));
            try b.putI32(self.width);
            try b.putI32(self.height);
            try b.putI32(@intCast(stride));
            try b.putU32(1); // WL_SHM_FORMAT_XRGB8888
            try d.send(b.finish(), null);
            self.slots[i] = .{
                .buffer_id = buffer_id,
                .offset = i * buf_bytes,
                .in_use = false,
                .released = false,
            };
        }
        b = wayland.Builder.init(pool_id, wayland.msg.shm_pool_destroy);
        try d.send(b.finish(), null);

        self.buffer_mem = mem;
        self.next_slot = 0;
    }

    fn draw(self: *Manager) void {
        if (!self.active or !self.configured) return;
        if (self.buffer_mem == null) {
            self.createBuffers() catch {
                self.fail();
                return;
            };
        }
        const mem = self.buffer_mem orelse return;
        var slot_index: ?usize = null;
        var i: usize = 0;
        while (i < 2) : (i += 1) {
            const idx = (self.next_slot + i) % 2;
            if (!self.slots[idx].in_use or self.slots[idx].released) {
                slot_index = idx;
                break;
            }
        }
        const idx = slot_index orelse {
            self.needs_redraw = true;
            return;
        };
        const slot = &self.slots[idx];
        const ptr_bytes = mem.ptr + slot.offset;
        const pixels: [*]u32 = @ptrCast(@alignCast(ptr_bytes));
        const canvas = Canvas{ .pixels = pixels, .width = self.width, .height = self.height };
        const palette = Palette.fromTheme(&self.cfg.theme);
        switch (self.kind) {
            .calendar => self.renderCalendar(canvas, palette),
            .volume => self.renderVolume(canvas, palette),
        }

        const d = &self.display.?;
        var b = wayland.Builder.init(self.surface_id, wayland.msg.surface_attach);
        b.putU32(slot.buffer_id) catch return;
        b.putI32(0) catch return;
        b.putI32(0) catch return;
        d.send(b.finish(), null) catch return;

        b = wayland.Builder.init(self.surface_id, wayland.msg.surface_damage);
        b.putI32(0) catch return;
        b.putI32(0) catch return;
        b.putI32(self.width) catch return;
        b.putI32(self.height) catch return;
        d.send(b.finish(), null) catch return;

        b = wayland.Builder.init(self.surface_id, wayland.msg.surface_commit);
        d.send(b.finish(), null) catch return;

        slot.in_use = true;
        slot.released = false;
        self.next_slot = (idx + 1) % 2;
        self.needs_redraw = false;
    }

    fn renderCalendar(self: *Manager, canvas: Canvas, palette: Palette) void {
        canvas.fill(palette.base);
        canvas.frameRect(.{ .x = 0, .y = 0, .w = self.width, .h = self.height }, palette.surface2);

        // Prev / next buttons with square edges.
        canvas.fillRect(prev_rect.x, prev_rect.y, prev_rect.w, prev_rect.h, palette.surface0);
        canvas.frameRect(prev_rect, palette.surface2);
        canvas.drawTextCentered(prev_rect.x + @divTrunc(prev_rect.w, 2), prev_rect.y + 1, "<", palette.text);

        canvas.fillRect(next_rect.x, next_rect.y, next_rect.w, next_rect.h, palette.surface0);
        canvas.frameRect(next_rect, palette.surface2);
        canvas.drawTextCentered(next_rect.x + @divTrunc(next_rect.w, 2), next_rect.y + 1, ">", palette.text);

        var title_buf: [64]u8 = undefined;
        const month_name = month_names[self.view_month - 1];
        const title = std.mem.print(&title_buf, "{s} {d}", .{ month_name, self.view_year }) catch "";
        canvas.drawTextCentered(@divTrunc(self.width, 2), header_y + 1, title, palette.text);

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
            canvas.drawTextCentered(x + @divTrunc(cell_w, 2), y + 4, day_str, if (is_today) palette.state_text else palette.text);
        }
    }

    fn renderVolume(self: *Manager, canvas: Canvas, palette: Palette) void {
        canvas.fill(palette.base);
        canvas.frameRect(.{ .x = 0, .y = 0, .w = self.width, .h = self.height }, palette.surface2);

        const title = if (self.volume_muted) "Muted" else "Volume";
        canvas.drawTextCentered(@divTrunc(self.width, 2), volume_title_y, title, palette.text);

        var pct_buf: [16]u8 = undefined;
        const pct_text = std.mem.print(&pct_buf, "{d}%", .{self.volume_percent}) catch "";
        canvas.drawTextCentered(@divTrunc(self.width, 2), volume_percent_y, pct_text, palette.text);

        // Slim vertical rail; knob travels top (100%) to bottom (0%).
        canvas.fillRect(volume_track_rect.x, volume_track_rect.y, volume_track_rect.w, volume_track_rect.h, palette.surface0);
        const knob_travel = volume_track_rect.h - volume_knob_h;
        const knob_offset: i32 = @intCast(@divTrunc(@as(i64, 100 - self.volume_percent) * knob_travel + 50, 100));
        const knob_y = volume_track_rect.y + knob_offset;
        const filled_top = knob_y + @divTrunc(volume_knob_h, 2);
        if (filled_top < volume_track_rect.y + volume_track_rect.h) {
            canvas.fillRect(volume_track_rect.x, filled_top, volume_track_rect.w, volume_track_rect.y + volume_track_rect.h - filled_top, palette.accent);
        }
        const knob_x = @divTrunc(self.width, 2) - @divTrunc(volume_knob_w, 2);
        canvas.fillRect(knob_x, knob_y, volume_knob_w, volume_knob_h, palette.text);
        canvas.frameRect(.{ .x = knob_x, .y = knob_y, .w = volume_knob_w, .h = volume_knob_h }, palette.surface2);
    }

    fn shiftMonth(self: *Manager, delta: i32) void {
        const next = addMonths(self.view_year, self.view_month, delta);
        self.view_year = next.year;
        self.view_month = next.month;
        self.draw();
    }

    fn handlePointerPress(self: *Manager, px: i32, py: i32) void {
        switch (self.kind) {
            .calendar => {
                if (prev_rect.contains(px, py)) {
                    self.shiftMonth(-1);
                } else if (next_rect.contains(px, py)) {
                    self.shiftMonth(1);
                } else if (title_rect.contains(px, py)) {
                    self.view_year = self.today.year;
                    self.view_month = self.today.month;
                    self.draw();
                }
            },
            .volume => {
                const hit = Rect{
                    .x = @divTrunc(self.width, 2) - @divTrunc(volume_knob_w, 2) - 4,
                    .y = volume_track_rect.y - volume_knob_h,
                    .w = volume_knob_w + 8,
                    .h = volume_track_rect.h + volume_knob_h * 2,
                };
                if (hit.contains(px, py)) {
                    self.dragging = true;
                    self.updateVolumeFromPointer(py, false);
                }
            },
        }
    }

    fn handlePointerRelease(self: *Manager) void {
        if (self.kind == .volume and self.dragging) {
            self.dragging = false;
            self.maybeApplyVolume(true);
        }
    }

    fn handleEvent(self: *Manager, ev: wayland.Event) !void {
        const d = &(self.display orelse return);
        if (ev.object_id == self.layer_surface_id) {
            if (ev.opcode == wayland.msg.layer_surface_configure) {
                if (ev.payload.len < 12) return;
                const serial = std.mem.readInt(u32, ev.payload[0..4], .little);
                const cw = std.mem.readInt(u32, ev.payload[4..8], .little);
                const ch = std.mem.readInt(u32, ev.payload[8..12], .little);
                var b = wayland.Builder.init(self.layer_surface_id, wayland.msg.layer_surface_ack_configure);
                try b.putU32(serial);
                try d.send(b.finish(), null);
                if (cw > 0 and ch > 0) {
                    self.width = @intCast(cw);
                    self.height = @intCast(ch);
                }
                self.configured = true;
                self.draw();
            } else if (ev.opcode == wayland.msg.layer_surface_closed) {
                self.closePopup();
            }
            return;
        }
        for (&self.slots) |*slot| {
            if (slot.buffer_id != 0 and ev.object_id == slot.buffer_id) {
                if (ev.opcode == wayland.msg.buffer_release) {
                    slot.released = true;
                    if (self.needs_redraw) self.draw();
                }
                return;
            }
        }
        if (d.pointer_id != 0 and ev.object_id == d.pointer_id) {
            switch (ev.opcode) {
                wayland.msg.pointer_enter => {
                    if (ev.payload.len < 16) return;
                    const sx = readFixed(ev.payload[8..12]);
                    const sy = readFixed(ev.payload[12..16]);
                    self.pointer_x = @intFromFloat(@round(sx));
                    self.pointer_y = @intFromFloat(@round(sy));
                },
                wayland.msg.pointer_motion => {
                    if (ev.payload.len < 12) return;
                    const sx = readFixed(ev.payload[4..8]);
                    const sy = readFixed(ev.payload[8..12]);
                    self.pointer_x = @intFromFloat(@round(sx));
                    self.pointer_y = @intFromFloat(@round(sy));
                    if (self.dragging and self.kind == .volume) {
                        self.updateVolumeFromPointer(self.pointer_y, false);
                    }
                },
                wayland.msg.pointer_leave => {
                    self.dragging = false;
                },
                wayland.msg.pointer_button => {
                    if (ev.payload.len < 16) return;
                    const button = std.mem.readInt(u32, ev.payload[8..12], .little);
                    const state = std.mem.readInt(u32, ev.payload[12..16], .little);
                    if (button != 272) return; // BTN_LEFT
                    if (state == 1) {
                        self.handlePointerPress(self.pointer_x, self.pointer_y);
                    } else {
                        self.handlePointerRelease();
                    }
                },
                else => {},
            }
            return;
        }
        if (d.keyboard_id != 0 and ev.object_id == d.keyboard_id) {
            switch (ev.opcode) {
                wayland.msg.keyboard_enter => self.keyboard_focused = true,
                wayland.msg.keyboard_leave => {
                    if (self.keyboard_focused and self.active) self.closePopup();
                    self.keyboard_focused = false;
                },
                wayland.msg.keyboard_key => {
                    if (ev.payload.len < 16) return;
                    const key = std.mem.readInt(u32, ev.payload[8..12], .little);
                    const state = std.mem.readInt(u32, ev.payload[12..16], .little);
                    if (state != 1) return;
                    if (key == 1 or key == 9) { // KEY_ESC (evdev and xkb-offset variants)
                        self.closePopup();
                    } else if (self.kind == .calendar and (key == 105 or key == 113)) {
                        self.shiftMonth(-1);
                    } else if (self.kind == .calendar and (key == 106 or key == 114)) {
                        self.shiftMonth(1);
                    }
                },
                else => {},
            }
            return;
        }
    }

    pub fn handleEvents(self: *Manager) void {
        if (self.display == null) return;
        while (self.display != null) {
            if (self.display) |*d| {
                const ev = d.nextEvent() catch {
                    self.fail();
                    return;
                };
                if (ev == null) return;
                self.handleEvent(ev.?) catch {
                    self.fail();
                    return;
                };
            }
        }
    }

    /// Blocks until the popup is closed (used by the `--calendar` keybind helper).
    pub fn runUntilClosed(self: *Manager) void {
        while (self.active) {
            const fd = self.pollFd() orelse break;
            var fds = [_]std.posix.pollfd{.{ .fd = fd, .events = std.posix.POLL.IN, .revents = 0 }};
            _ = std.posix.poll(&fds, 500) catch break;
            self.handleEvents();
        }
    }
};

fn readFixed(bytes: []const u8) f64 {
    const raw: i32 = @bitCast(std.mem.readInt(u32, bytes[0..4], .little));
    return @as(f64, @floatFromInt(raw)) / 256.0;
}

// --- pure helpers for tests -------------------------------------------------------

pub fn volumePercentForY(py: i32) u8 {
    const rel = std.math.clamp(py - volume_track_rect.y, 0, volume_track_rect.h);
    const inverted = volume_track_rect.h - rel;
    return @intCast(@divTrunc(inverted * 100 + @divTrunc(volume_track_rect.h, 2), volume_track_rect.h));
}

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

test "vertical volume slider hit math is clamped to 0..100" {
    try std.testing.expectEqual(@as(u8, 100), volumePercentForY(0));
    try std.testing.expectEqual(@as(u8, 100), volumePercentForY(volume_track_rect.y));
    try std.testing.expectEqual(@as(u8, 0), volumePercentForY(volume_track_rect.y + volume_track_rect.h));
    try std.testing.expectEqual(@as(u8, 0), volumePercentForY(1000));
    try std.testing.expectEqual(@as(u8, 50), volumePercentForY(volume_track_rect.y + @divTrunc(volume_track_rect.h, 2)));
}

test "palette parses config colors and falls back" {
    const p = Palette.fromTheme(&.{ .foreground = "#ffffff", .info_bg = "#112233ff", .state_fg = "#000000" });
    try std.testing.expectEqual(@as(u8, 0xff), p.text.r);
    try std.testing.expectEqual(@as(u8, 0x33), p.accent.b);
    try std.testing.expectEqual(@as(u8, 0), p.state_text.r);
    try std.testing.expectEqual(@as(?Rgb, .{ .r = 0x12, .g = 0x34, .b = 0x56 }), parseHexColor("#12345678"));
    try std.testing.expect(parseHexColor("bogus") == null);

    const p2 = Palette.fromTheme(&.{ .foreground = "bad", .info_bg = "#", .state_fg = "" });
    try std.testing.expectEqual(@as(u8, 0xcd), p2.text.r);
}
