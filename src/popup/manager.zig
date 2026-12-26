//! Generic native Wayland layer-shell popup host.
//!
//! Owns the Wayland connection, shm buffers, layer-shell surface, pointer and
//! keyboard handling and popup lifecycle. Calendar and volume widgets own their
//! own state, rendering and hit-testing and are hosted through a tagged union.

const std = @import("std");
const Io = std.Io;
const linux = std.os.linux;
const config = @import("../config.zig");
const sway = @import("../sway.zig");
const wayland = @import("wayland.zig");
const ui = @import("ui.zig");
const calendar_widget = @import("../widgets/calendar.zig");
const volume_widget = @import("../widgets/volume.zig");
const disk_widget = @import("../widgets/disk.zig");
const battery_widget = @import("../widgets/battery.zig");
const wifi_widget = @import("../widgets/wifi.zig");
const removable_widget = @import("../widgets/removable.zig");
const bluetooth_widget = @import("../widgets/bluetooth.zig");
const bluetooth_service = @import("../bluetooth.zig");

pub const Kind = enum { calendar, volume, disk, battery, wifi, removable, bluetooth };

pub const Request = struct {
    kind: Kind,
    /// Output-local top-left position (layer-shell margin coordinates).
    x: i32,
    y: i32,
};

pub fn widgetSize(kind: Kind, cfg: *const config.Config) struct { width: i32, height: i32 } {
    return switch (kind) {
        .calendar => .{ .width = cfg.widgets.calendar.width, .height = cfg.widgets.calendar.height },
        .volume => .{ .width = cfg.widgets.volume.width, .height = cfg.widgets.volume.height },
        .disk => .{ .width = cfg.widgets.disk.width, .height = 0 }, // actual height computed by widget
        .battery => .{ .width = cfg.widgets.battery.width, .height = 0 },
        .wifi => .{ .width = cfg.widgets.wifi.width, .height = cfg.widgets.wifi.margin * 2 + cfg.widgets.wifi.row_height * 2 + @as(i32, @intCast(cfg.widgets.wifi.max_rows)) * cfg.widgets.wifi.row_height },
        .removable => .{ .width = cfg.widgets.removable.width, .height = 0 },
        .bluetooth => .{ .width = cfg.widgets.bluetooth.width, .height = 0 },
    };
}

const Widget = union(enum) {
    calendar: calendar_widget.Widget,
    volume: volume_widget.Widget,
    disk: disk_widget.Widget,
    battery: battery_widget.Widget,
    wifi: wifi_widget.Widget,
    removable: removable_widget.Widget,
    bluetooth: bluetooth_widget.Widget,
};

fn measureWidget(widget: *const Widget, cfg: *const config.Config) struct { width: i32, height: i32 } {
    _ = cfg;
    return switch (widget.*) {
        .calendar => |*w| .{ .width = w.layout.width, .height = w.layout.height },
        .volume => |*w| .{ .width = w.layout.width, .height = w.layout.height },
        .disk => |*w| blk: {
            const s = w.size();
            break :blk .{ .width = s.width, .height = s.height };
        },
        .battery => |*w| blk: {
            const s = w.size();
            break :blk .{ .width = s.width, .height = s.height };
        },
        .wifi => |*w| blk: {
            const s = w.size();
            break :blk .{ .width = s.width, .height = s.height };
        },
        .removable => |*w| blk: {
            const s = w.size();
            break :blk .{ .width = s.width, .height = s.height };
        },
        .bluetooth => |*w| blk: {
            const s = w.size();
            break :blk .{ .width = s.width, .height = s.height };
        },
    };
}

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
    bluetooth: ?*bluetooth_service.Service = null,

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

    widget: ?Widget = null,
    bar_info: ?sway.BarInfo = null,

    buffer_mem: ?[]align(std.heap.page_size_min) u8 = null,
    slots: [2]BufferSlot = .{ .{}, .{} },
    next_slot: usize = 0,
    needs_redraw: bool = false,

    pointer_x: i32 = 0,
    pointer_y: i32 = 0,
    pointer_serial: u32 = 0,
    cursor_shape: ?wayland.CursorShape = null,
    keyboard_focused: bool = false,

    pub fn init(io: Io, gpa: std.mem.Allocator, env: *const std.process.Environ.Map, cfg: *const config.Config, bt: ?*bluetooth_service.Service) Manager {
        var m = Manager{ .io = io, .gpa = gpa, .env = env, .cfg = cfg, .bluetooth = bt };
        m.loadSwayBarInfo();
        return m;
    }

    fn loadSwayBarInfo(self: *Manager) void {
        const sock = self.env.get("SWAYSOCK") orelse return;
        self.bar_info = sway.getBarInfo(self.gpa, self.io, sock) catch null;
    }

    pub fn deinit(self: *Manager) void {
        self.closePopup();
        if (self.bar_info) |*info| {
            info.deinit(self.gpa);
            self.bar_info = null;
        }
    }

    /// Configured override wins; otherwise use the font from the running sway
    /// bar config, with the built-in default as fallback.
    fn effectiveFont(self: *const Manager) []const u8 {
        if (self.cfg.font) |override| {
            if (override.len > 0) return override;
        }
        if (self.bar_info) |info| {
            if (info.font) |font| return font;
        }
        return config.default_font;
    }

    fn effectivePalette(self: *const Manager) ui.Palette {
        const bar_bg: ?[]const u8 = if (self.bar_info) |info| info.background else null;
        return ui.Palette.fromConfig(&self.cfg.theme, &self.cfg.widgets, bar_bg);
    }

    fn soundSink(cfg: *const config.Config) ?[]const u8 {
        for (cfg.blocks) |block| {
            if (block.kind == .sound and block.sink != null) return block.sink;
        }
        return null;
    }

    pub fn pollFd(self: *const Manager) ?std.posix.fd_t {
        if (self.display) |d| {
            if (!d.closed) return d.fd;
        }
        return null;
    }

    pub fn takeSoundDirty(self: *Manager) bool {
        if (self.widget) |*w| {
            switch (w.*) {
                .volume => |*v| return v.takeSoundDirty(),
                .calendar, .disk, .battery, .wifi, .removable, .bluetooth => {},
            }
        }
        return false;
    }

    pub fn takeRemovableDirty(self: *Manager) bool {
        if (self.widget) |*w| {
            switch (w.*) {
                .removable => |*r| return r.takeRemovableDirty(),
                .calendar, .volume, .disk, .battery, .wifi, .bluetooth => {},
            }
        }
        return false;
    }

    pub fn open(self: *Manager, req: Request) void {
        if (self.active and self.kind == req.kind) return;
        if (self.active) self.closePopup();
        self.openPopup(req) catch self.closePopup();
    }

    pub fn isKindActive(self: *const Manager, kind: Kind) bool {
        return self.active and self.kind == kind;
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
        self.surface_id = 0;
        self.layer_surface_id = 0;
        self.configured = false;
        self.keyboard_focused = false;
        self.needs_redraw = false;
        self.pointer_serial = 0;
        self.cursor_shape = null;
        self.widget = switch (req.kind) {
            .calendar => .{ .calendar = calendar_widget.Widget.init(self.io, self.gpa, &self.cfg.widgets.calendar) },
            .volume => .{ .volume = volume_widget.Widget.init(self.io, self.gpa, &self.cfg.widgets.volume, soundSink(self.cfg)) },
            .disk => .{ .disk = disk_widget.Widget.init(self.io, self.gpa, &self.cfg.widgets.disk) },
            .battery => .{ .battery = battery_widget.Widget.init(self.io, self.gpa, &self.cfg.widgets.battery) },
            .wifi => .{ .wifi = wifi_widget.Widget.init(self.io, self.gpa, &self.cfg.widgets.wifi) },
            .removable => .{ .removable = removable_widget.Widget.init(self.io, self.gpa, &self.cfg.widgets.removable) },
            .bluetooth => .{ .bluetooth = bluetooth_widget.Widget.init(self.io, self.gpa, &self.cfg.widgets.bluetooth, self.bluetooth) },
        };
        const size = measureWidget(&self.widget.?, self.cfg);
        self.width = size.width;
        self.height = size.height;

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
        try b.putU32(@intCast(size.width));
        try b.putU32(@intCast(size.height));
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
        if (self.widget) |*w| {
            switch (w.*) {
                .wifi => |*wifi| wifi.deinit(),
                .removable => |*rem| rem.deinit(),
                .bluetooth => |*bt| bt.deinit(),
                else => {},
            }
        }
        self.active = false;
        self.configured = false;
        self.surface_id = 0;
        self.layer_surface_id = 0;
        self.slots = .{ .{}, .{} };
        if (self.buffer_mem) |mem| {
            std.posix.munmap(mem);
            self.buffer_mem = null;
        }
        self.keyboard_focused = false;
        self.needs_redraw = false;
        self.pointer_serial = 0;
        self.cursor_shape = null;
    }

    fn fail(self: *Manager) void {
        self.closePopup();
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
        var canvas = ui.Canvas.init(self.gpa, @ptrCast(pixels), self.width, self.height, self.effectiveFont()) catch {
            self.fail();
            return;
        };
        defer canvas.deinit();
        const palette = self.effectivePalette();
        if (self.widget) |*w| {
            switch (w.*) {
                .calendar => |*cal| cal.render(&canvas, palette),
                .volume => |*vol| vol.render(&canvas, palette),
                .disk => |*disk| disk.render(&canvas, palette),
                .battery => |*bat| bat.render(&canvas, palette),
                .wifi => |*wifi| wifi.render(&canvas, palette),
                .removable => |*rem| rem.render(&canvas, palette),
                .bluetooth => |*bt| bt.render(&canvas, palette),
            }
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

    fn currentCursorShape(self: *const Manager) wayland.CursorShape {
        const w = &(self.widget orelse return .default);
        return switch (w.*) {
            .calendar => |*cal| if (cal.isHoveringInteractive()) .pointer else .default,
            .volume => |*vol| if (vol.isHoveringInteractive()) .pointer else .default,
            .wifi => |*wifi| if (wifi.isHoveringInteractive()) .pointer else .default,
            .removable => |*rem| if (rem.isHoveringInteractive()) .pointer else .default,
            .bluetooth => |*bt| if (bt.isHoveringInteractive()) .pointer else .default,
            .disk, .battery => .default,
        };
    }

    fn updateCursorShape(self: *Manager) void {
        if (self.pointer_serial == 0) return;
        const want = self.currentCursorShape();
        if (self.cursor_shape) |cur| {
            if (cur == want) return;
        }
        const d = &(self.display orelse return);
        d.setCursorShape(self.pointer_serial, want);
        self.cursor_shape = want;
    }

    fn handlePointerPress(self: *Manager) void {
        var changed = false;
        if (self.widget) |*w| {
            switch (w.*) {
                .calendar => |*cal| changed = cal.pointerPress(self.pointer_x, self.pointer_y),
                .volume => |*vol| changed = vol.pointerPress(self.pointer_x, self.pointer_y),
                .disk, .battery => {},
                .wifi => |*wifi| changed = wifi.pointerPress(self.pointer_x, self.pointer_y),
                .removable => |*rem| changed = rem.pointerPress(self.pointer_x, self.pointer_y),
                .bluetooth => |*bt| changed = bt.pointerPress(self.pointer_x, self.pointer_y),
            }
        }
        self.updateCursorShape();
        if (changed) self.draw();
    }

    fn handlePointerRelease(self: *Manager) void {
        var changed = false;
        if (self.widget) |*w| {
            switch (w.*) {
                .volume => |*vol| changed = vol.pointerRelease(self.pointer_x, self.pointer_y),
                .calendar, .disk, .battery, .wifi, .removable, .bluetooth => {},
            }
        }
        self.updateCursorShape();
        if (changed) self.draw();
    }

    fn handlePointerMove(self: *Manager) void {
        var changed = false;
        if (self.widget) |*w| {
            switch (w.*) {
                .calendar => |*cal| changed = cal.pointerMotion(self.pointer_x, self.pointer_y),
                .volume => |*vol| changed = vol.pointerMotion(self.pointer_x, self.pointer_y),
                .disk, .battery => {},
                .wifi => |*wifi| changed = wifi.pointerMotion(self.pointer_x, self.pointer_y),
                .removable => |*rem| changed = rem.pointerMotion(self.pointer_x, self.pointer_y),
                .bluetooth => |*bt| changed = bt.pointerMotion(self.pointer_x, self.pointer_y),
            }
        }
        self.updateCursorShape();
        if (changed) self.draw();
    }

    fn handlePointerLeave(self: *Manager) void {
        var changed = false;
        if (self.widget) |*w| {
            switch (w.*) {
                .calendar => |*cal| changed = cal.pointerLeave(),
                .volume => |*vol| changed = vol.pointerLeave(),
                .disk, .battery => {},
                .wifi => |*wifi| changed = wifi.pointerLeave(),
                .removable => |*rem| changed = rem.pointerLeave(),
                .bluetooth => |*bt| changed = bt.pointerLeave(),
            }
        }
        self.cursor_shape = null;
        if (changed) self.draw();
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
                    self.pointer_serial = std.mem.readInt(u32, ev.payload[0..4], .little);
                    self.cursor_shape = null;
                    const sx = readFixed(ev.payload[8..12]);
                    const sy = readFixed(ev.payload[12..16]);
                    self.pointer_x = @intFromFloat(@round(sx));
                    self.pointer_y = @intFromFloat(@round(sy));
                    self.handlePointerMove();
                },
                wayland.msg.pointer_motion => {
                    if (ev.payload.len < 12) return;
                    const sx = readFixed(ev.payload[4..8]);
                    const sy = readFixed(ev.payload[8..12]);
                    self.pointer_x = @intFromFloat(@round(sx));
                    self.pointer_y = @intFromFloat(@round(sy));
                    self.handlePointerMove();
                },
                wayland.msg.pointer_leave => self.handlePointerLeave(),
                wayland.msg.pointer_button => {
                    if (ev.payload.len < 16) return;
                    const button = std.mem.readInt(u32, ev.payload[8..12], .little);
                    const state = std.mem.readInt(u32, ev.payload[12..16], .little);
                    if (button != 272) return; // BTN_LEFT
                    if (state == 1) {
                        self.handlePointerPress();
                    } else {
                        self.handlePointerRelease();
                    }
                },
                wayland.msg.pointer_axis => {
                    if (ev.payload.len < 12) return;
                    const axis = std.mem.readInt(u32, ev.payload[4..8], .little);
                    const value = readFixed(ev.payload[8..12]);
                    if (axis != 0 or value == 0) return;
                    var changed = false;
                    if (self.widget) |*w| {
                        switch (w.*) {
                            .removable => |*rem| changed = rem.pointerAxis(if (value < 0) -1 else 1),
                            .bluetooth => |*bt| changed = bt.pointerAxis(if (value < 0) -1 else 1),
                            else => {},
                        }
                    }
                    if (changed) self.draw();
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
                    if (self.widget) |*w| {
                        switch (w.*) {
                            .wifi => |*wifi| {
                                var kbuf: [16]u8 = undefined;
                                const text = d.keyText(key, &kbuf);
                                const outcome = wifi.key(key, text);
                                if (outcome.close) {
                                    self.closePopup();
                                } else if (outcome.changed) {
                                    self.draw();
                                }
                                return;
                            },
                            .bluetooth => |*bt| {
                                var kbuf: [16]u8 = undefined;
                                const text = d.keyText(key, &kbuf);
                                const outcome = bt.key(key, text);
                                if (outcome.close) {
                                    self.closePopup();
                                } else if (outcome.changed) {
                                    self.draw();
                                }
                                return;
                            },
                            .calendar => |*cal| {
                                if (key == 1) {
                                    self.closePopup();
                                    return;
                                }
                                if (cal.key(key)) self.draw();
                                return;
                            },
                            .volume, .disk, .battery, .removable => {},
                        }
                    }
                    if (key == 1) { // KEY_ESC (evdev)
                        self.closePopup();
                        return;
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

    pub fn maxPollTimeoutMs(self: *const Manager) ?i32 {
        if (self.active and (self.kind == .wifi or self.kind == .removable or self.kind == .bluetooth)) return 100;
        return null;
    }

    pub fn tick(self: *Manager, now_ms: i64) void {
        if (!self.active) return;
        var close_popup = false;
        if (self.widget) |*w| {
            switch (w.*) {
                .wifi => |*wifi| {
                    if (wifi.tick(now_ms)) self.draw();
                },
                .removable => |*rem| {
                    const changed = rem.tick(now_ms);
                    close_popup = rem.shouldClose();
                    if (changed and !close_popup) self.draw();
                },
                .bluetooth => |*bt| {
                    if (bt.tick(now_ms)) self.draw();
                },
                else => {},
            }
        }
        if (close_popup) self.closePopup();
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
