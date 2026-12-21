//! Unique centered bar item: a persistent layer-shell surface anchored to the
//! top edge and horizontally centered by the compositor, independent of
//! swaybar's right-aligned status line and tray width.

const std = @import("std");
const Io = std.Io;
const linux = std.os.linux;
const config = @import("../config.zig");
const blocks = @import("../blocks.zig");
const protocol = @import("../protocol.zig");
const sway = @import("../sway.zig");
const wayland = @import("../popup/wayland.zig");
const ui = @import("../popup/ui.zig");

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

fn readFixed(bytes: []const u8) f64 {
    const raw: i32 = @bitCast(std.mem.readInt(u32, bytes[0..4], .little));
    return @as(f64, @floatFromInt(raw)) / 256.0;
}

pub const Manager = struct {
    io: Io,
    gpa: std.mem.Allocator,
    env: *const std.process.Environ.Map,
    cfg: *const config.Config,

    display: ?wayland.Display = null,
    surface_id: u32 = 0,
    layer_surface_id: u32 = 0,
    configured: bool = false,
    width: i32 = 0,
    height: i32 = 0,

    state: ?*blocks.BlockState = null,
    bar_info: ?sway.BarInfo = null,

    buffer_mem: ?[]align(std.heap.page_size_min) u8 = null,
    slots: [2]BufferSlot = .{ .{}, .{} },
    next_slot: usize = 0,
    needs_redraw: bool = false,

    pointer_x: i32 = 0,
    pointer_y: i32 = 0,
    pending_click: ?protocol.ClickEvent = null,
    output_width: ?i32 = null,

    pub fn init(io: Io, gpa: std.mem.Allocator, env: *const std.process.Environ.Map, cfg: *const config.Config) Manager {
        var m = Manager{ .io = io, .gpa = gpa, .env = env, .cfg = cfg };
        m.loadSwayBarInfo();
        return m;
    }

    pub fn deinit(self: *Manager) void {
        self.closeSurface();
        if (self.bar_info) |*info| {
            info.deinit(self.gpa);
            self.bar_info = null;
        }
    }

    pub fn pollFd(self: *const Manager) ?std.posix.fd_t {
        if (self.display) |d| {
            if (!d.closed) return d.fd;
        }
        return null;
    }

    fn loadSwayBarInfo(self: *Manager) void {
        const sock = self.env.get("SWAYSOCK") orelse return;
        self.bar_info = sway.getBarInfo(self.gpa, self.io, sock) catch null;
    }

    fn effectiveFont(self: *const Manager) []const u8 {
        if (self.cfg.font) |override| {
            if (override.len > 0) return override;
        }
        if (self.bar_info) |info| {
            if (info.font) |font| return font;
        }
        return config.default_font;
    }

    fn barHeight(self: *const Manager) i32 {
        if (self.bar_info) |info| {
            if (info.bar_height) |h| return h;
        }
        return self.cfg.bar_height;
    }

    fn effectivePalette(self: *const Manager) ui.Palette {
        const bar_bg: ?[]const u8 = if (self.bar_info) |info| info.background else null;
        return ui.Palette.fromConfig(&self.cfg.theme, &self.cfg.widgets, bar_bg);
    }

    fn connect(self: *Manager) !void {
        if (self.display != null) return;
        self.display = try wayland.Display.connect(self.gpa, self.io, self.env);
    }

    fn hasLeftClickAction(self: *const Manager) bool {
        const state = self.state orelse return false;
        for (state.cfg.clicks) |click| {
            if (click.button != 0 and click.button != 1) continue;
            if (click.action != null or click.cmd != null) return true;
        }
        return false;
    }

    fn measureWidth(self: *Manager, state: *blocks.BlockState) i32 {
        var dummy: [4]u8 align(4) = .{ 0, 0, 0, 0 };
        var canvas = ui.Canvas.init(self.gpa, &dummy, 1, 1, self.effectiveFont()) catch return 0;
        defer canvas.deinit();
        var out: [4]protocol.Block = undefined;
        var n: usize = 0;
        state.appendBlocks(&out, &n, &self.cfg.theme);
        var total: i32 = 0;
        for (out[0..n]) |block| {
            const tw = canvas.measureText(block.full_text).width;
            const min_w: i32 = @intCast(block.min_width orelse 0);
            total += @max(tw, min_w);
        }
        return total;
    }

    pub fn update(self: *Manager, state: *blocks.BlockState) void {
        self.state = state;
        self.connect() catch return;
        const desired = self.measureWidth(state);
        if (desired <= 0) return;

        if (self.surface_id == 0) {
            self.createSurface(desired) catch self.closeSurface();
            return;
        }
        if (desired != self.width) {
            const d = &self.display.?;
            var b = wayland.Builder.init(self.layer_surface_id, wayland.msg.layer_surface_set_size);
            b.putU32(@intCast(desired)) catch return;
            b.putU32(@intCast(self.barHeight())) catch return;
            d.send(b.finish(), null) catch return;
            self.width = desired;
            self.height = self.barHeight();
            self.configured = false;
            return;
        }
        if (self.configured) self.draw();
    }

    fn createSurface(self: *Manager, width: i32) !void {
        try self.connect();
        const d = &self.display.?;
        const height = self.barHeight();
        const surface_id = try d.allocId(.surface);
        var b = wayland.Builder.init(d.compositor_id, wayland.msg.compositor_create_surface);
        try b.putU32(surface_id);
        try d.send(b.finish(), null);

        const layer_id = try d.allocId(.layer_surface);
        b = wayland.Builder.init(d.layer_shell_id, wayland.msg.layer_shell_get_layer_surface);
        try b.putU32(layer_id);
        try b.putU32(surface_id);
        try b.putU32(0); // compositor-chosen output
        try b.putU32(1); // bottom layer like swaybar (hidden by sway in fullscreen)
        try b.string("i3status-zig-centered");
        try d.send(b.finish(), null);

        b = wayland.Builder.init(layer_id, wayland.msg.layer_surface_set_size);
        try b.putU32(@intCast(width));
        try b.putU32(@intCast(height));
        try d.send(b.finish(), null);

        // Anchor top only: with neither left nor right anchored, layer-shell
        // centers the surface horizontally on the output.
        b = wayland.Builder.init(layer_id, wayland.msg.layer_surface_set_anchor);
        try b.putU32(1);
        try d.send(b.finish(), null);

        b = wayland.Builder.init(layer_id, wayland.msg.layer_surface_set_exclusive_zone);
        try b.putI32(-1);
        try d.send(b.finish(), null);

        b = wayland.Builder.init(layer_id, wayland.msg.layer_surface_set_margin);
        try b.putI32(0);
        try b.putI32(0);
        try b.putI32(0);
        try b.putI32(0);
        try d.send(b.finish(), null);

        b = wayland.Builder.init(layer_id, wayland.msg.layer_surface_set_keyboard_interactivity);
        try b.putU32(0); // none; never steal keyboard focus from the bar
        try d.send(b.finish(), null);

        b = wayland.Builder.init(surface_id, wayland.msg.surface_commit);
        try d.send(b.finish(), null);

        self.surface_id = surface_id;
        self.layer_surface_id = layer_id;
        self.width = width;
        self.height = height;
        self.configured = false;
    }

    fn destroyBuffers(self: *Manager) void {
        if (self.display) |*d| {
            if (!d.closed) {
                for (self.slots) |slot| {
                    if (slot.buffer_id != 0) {
                        var b = wayland.Builder.init(slot.buffer_id, wayland.msg.buffer_destroy);
                        d.send(b.finish(), null) catch {};
                    }
                }
            }
        }
        self.slots = .{ .{}, .{} };
        if (self.buffer_mem) |mem| {
            std.posix.munmap(mem);
            self.buffer_mem = null;
        }
    }

    fn closeSurface(self: *Manager) void {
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
            }
        }
        self.destroyBuffers();
        if (self.display) |*d| d.deinit();
        self.display = null;
        self.surface_id = 0;
        self.layer_surface_id = 0;
        self.configured = false;
        self.needs_redraw = false;
    }

    fn createBuffers(self: *Manager) !void {
        const d = &self.display.?;
        const stride: usize = @intCast(self.width * 4);
        const buf_bytes: usize = stride * @as(usize, @intCast(self.height));
        const total = buf_bytes * 2;

        const fd = try std.posix.memfd_create("i3status-zig-centered", 0);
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
            try b.putU32(1); // WL_SHM_FORMAT_XRGB8888 (opaque bar-colored surface)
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
        if (!self.configured or self.state == null) return;
        if (self.buffer_mem == null) {
            self.destroyBuffers();
            self.createBuffers() catch {
                self.closeSurface();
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
        var canvas = ui.Canvas.init(self.gpa, @ptrCast(pixels), self.width, self.height, self.effectiveFont()) catch return;
        defer canvas.deinit();
        const palette = self.effectivePalette();
        // Opaque base matching the bar background so subpixel text rendering
        // matches swaybar and transparent idle blocks blend seamlessly.
        canvas.fill(palette.base);

        var out: [4]protocol.Block = undefined;
        var n: usize = 0;
        self.state.?.appendBlocks(&out, &n, &self.cfg.theme);
        var x: i32 = 0;
        for (out[0..n]) |block| {
            const ext = canvas.measureText(block.full_text);
            const min_w: i32 = @intCast(block.min_width orelse 0);
            const bw = @max(ext.width, min_w);
            if (ui.parseHexColorRgba(block.background orelse "#00000000")) |bg| {
                if (bg.a > 0) canvas.fillRectRgba(x, 0, bw, self.height, bg);
            }
            const fg = ui.parseHexColorRgba(block.color orelse self.cfg.theme.foreground) orelse
                ui.Rgba{ .r = palette.text.r, .g = palette.text.g, .b = palette.text.b };
            const alignment = block.@"align" orelse .left;
            const tx: f64 = switch (alignment) {
                .left => @floatFromInt(x),
                .center => @as(f64, @floatFromInt(x)) + @as(f64, @floatFromInt(bw - ext.width)) / 2.0,
                .right => @floatFromInt(x + bw - ext.width),
            };
            const ty: f64 = @floor(@as(f64, @floatFromInt(self.height)) / 2.0 - @as(f64, @floatFromInt(ext.height)) / 2.0);
            canvas.drawTextAt(tx, ty, block.full_text, fg);
            x += bw;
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

    fn queryOutputWidth(self: *Manager) ?i32 {
        const sock = self.env.get("SWAYSOCK") orelse return null;
        const outputs = sway.getOutputs(self.gpa, self.io, sock) catch return null;
        defer self.gpa.free(outputs);
        var arena_inst = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_inst.deinit();
        const rect = (sway.focusedOutputRect(arena_inst.allocator(), outputs) catch null) orelse return null;
        return rect.width;
    }

    /// Maps a Wayland/evdev mouse button to swaybar's X11 button number
    /// (same mapping as swaybar's event_to_x11_button; 0 = unmapped).
    pub fn x11Button(raw_button: u32) i32 {
        return switch (raw_button) {
            272 => 1, // BTN_LEFT
            274 => 2, // BTN_MIDDLE
            273 => 3, // BTN_RIGHT
            275 => 8, // BTN_SIDE
            276 => 9, // BTN_EXTRA
            else => 0,
        };
    }

    fn synthesizeClick(self: *Manager, button: i32, raw_event: i32) void {
        const state = self.state orelse return;
        const ow = self.output_width orelse blk: {
            const q = self.queryOutputWidth() orelse 1920;
            self.output_width = q;
            break :blk q;
        };
        const center = @as(f64, @floatFromInt(ow)) / 2.0;
        const w: f64 = @floatFromInt(self.width);
        const px: f64 = @floatFromInt(self.pointer_x);
        const py: f64 = @floatFromInt(self.pointer_y);
        const cfg = state.cfg;
        self.pending_click = .{
            .name = config.effectiveName(cfg),
            .instance = cfg.instance,
            .button = button,
            .event = raw_event,
            .x = center - w / 2.0 + px,
            .y = py,
            .relative_x = px,
            .relative_y = py,
            .width = w,
            .height = @floatFromInt(self.height),
            .scale = 1,
        };
    }

    pub fn takeClick(self: *Manager) ?protocol.ClickEvent {
        const ev = self.pending_click;
        self.pending_click = null;
        return ev;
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
                    if (self.width != @as(i32, @intCast(cw)) or self.height != @as(i32, @intCast(ch))) {
                        self.destroyBuffers();
                    }
                    self.width = @intCast(cw);
                    self.height = @intCast(ch);
                }
                self.configured = true;
                self.draw();
            } else if (ev.opcode == wayland.msg.layer_surface_closed) {
                self.closeSurface();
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
                    const serial = std.mem.readInt(u32, ev.payload[0..4], .little);
                    d.setCursorShape(serial, if (self.hasLeftClickAction()) .pointer else .default);
                    self.pointer_x = @intFromFloat(@round(readFixed(ev.payload[8..12])));
                    self.pointer_y = @intFromFloat(@round(readFixed(ev.payload[12..16])));
                },
                wayland.msg.pointer_motion => {
                    if (ev.payload.len < 12) return;
                    self.pointer_x = @intFromFloat(@round(readFixed(ev.payload[4..8])));
                    self.pointer_y = @intFromFloat(@round(readFixed(ev.payload[8..12])));
                },
                wayland.msg.pointer_button => {
                    if (ev.payload.len < 16) return;
                    const raw = std.mem.readInt(u32, ev.payload[8..12], .little);
                    const state = std.mem.readInt(u32, ev.payload[12..16], .little);
                    if (state == 1) self.synthesizeClick(x11Button(raw), @intCast(raw));
                },
                wayland.msg.pointer_axis => {
                    if (ev.payload.len < 12) return;
                    const axis = std.mem.readInt(u32, ev.payload[4..8], .little);
                    const value = readFixed(ev.payload[8..12]);
                    if (value == 0) return;
                    const button: i32 = if (axis == 0)
                        (if (value < 0) 4 else 5) // wheel up / down
                    else if (axis == 1)
                        (if (value < 0) 6 else 7) // wheel left / right
                    else
                        return;
                    self.synthesizeClick(button, 0);
                },
                else => {},
            }
        }
    }

    pub fn handleEvents(self: *Manager) void {
        if (self.display == null) return;
        while (self.display != null) {
            if (self.display) |*d| {
                const ev = d.nextEvent() catch {
                    self.closeSurface();
                    return;
                };
                if (ev == null) return;
                self.handleEvent(ev.?) catch {
                    self.closeSurface();
                    return;
                };
            }
        }
    }
};

test "centered click button mapping matches swaybar X11 buttons" {
    try std.testing.expectEqual(@as(i32, 1), Manager.x11Button(272));
    try std.testing.expectEqual(@as(i32, 2), Manager.x11Button(274));
    try std.testing.expectEqual(@as(i32, 3), Manager.x11Button(273));
    try std.testing.expectEqual(@as(i32, 8), Manager.x11Button(275));
    try std.testing.expectEqual(@as(i32, 9), Manager.x11Button(276));
    try std.testing.expectEqual(@as(i32, 0), Manager.x11Button(999));
}
