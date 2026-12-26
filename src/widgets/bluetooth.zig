//! Native Bluetooth popup widget: paired list, details, scan/Pair, pairing
//! prompts and forget confirmation. UI-only; state/actions live in the
//! daemon-lifetime bluetooth service.

const std = @import("std");
const Io = std.Io;
const config = @import("../config.zig");
const bluetooth = @import("../bluetooth.zig");
const ui = @import("../popup/ui.zig");

const title_height: i32 = 24;
const divider_height: i32 = 1;
const content_pad_top: i32 = 6;
const back_advance: i32 = 82;
const prompt_button_gap: i32 = 16;
const detail_button_gap: i32 = 8;
const input_cap: usize = 32;

const key_esc: u32 = 1;
const key_backspace: u32 = 14;
const key_enter: u32 = 28;

pub const KeyOutcome = struct {
    changed: bool = false,
    close: bool = false,
};

const View = enum { paired, detail, scan, ask_forget, pair_failed };

const HitAction = enum {
    none,
    back,
    header_scan,
    header_discoverable,
    header_power,
    row_open,
    row_action,
    detail_connect_toggle,
    detail_trust_toggle,
    detail_forget,
    forget_confirm,
    forget_cancel,
    scan_toggle,
    scan_pair,
    pair_confirm,
    pair_cancel,
    pair_back,
};

const Hit = struct {
    action: HitAction = .none,
    index: usize = 0,
};

fn hitEql(a: Hit, b: Hit) bool {
    return a.action == b.action and a.index == b.index;
}

const Mode = enum { no_adapter, off, paired, scan, detail, ask_forget, pairing, pair_failed };

const ButtonStyle = struct {
    active: bool = false,
    hovered: bool = false,
    disabled: bool = false,
};

pub const Widget = struct {
    io: Io,
    gpa: std.mem.Allocator,
    layout: config.BluetoothConfig = .{},
    service: ?*bluetooth.Service = null,

    state: bluetooth.ViewState = .{},
    synced: bool = false,

    view: View = .paired,
    pairing_active: bool = false,
    widget_pairing: bool = false,
    pair_return_view: View = .paired,
    pair_failed_timeout: bool = false,
    pair_failed_error_buf: [bluetooth.error_cap]u8 = @splat(0),
    pair_failed_error_len: usize = 0,

    selected_addr_buf: [bluetooth.addr_cap]u8 = @splat(0),
    selected_addr_len: usize = 0,
    input_buf: [input_cap]u8 = @splat(0),
    input_len: usize = 0,
    scroll: usize = 0,
    hover: Hit = .{},

    pending_action: HitAction = .none,
    pending_addr_buf: [bluetooth.addr_cap]u8 = @splat(0),
    pending_addr_len: usize = 0,

    pub fn init(
        io: Io,
        gpa: std.mem.Allocator,
        layout: *const config.BluetoothConfig,
        service: ?*bluetooth.Service,
    ) Widget {
        var w = Widget{
            .io = io,
            .gpa = gpa,
            .layout = layout.*,
            .service = service,
        };
        _ = w.syncState();
        return w;
    }

    pub fn deinit(self: *Widget) void {
        const svc = self.service orelse return;
        if (self.state.scanning) svc.requestScanStop();
        if (self.pairing_active or self.state.prompt.kind != .none or self.state.pair_state == .pairing) {
            svc.cancelPair();
            svc.clearPairResult();
        }
    }

    pub fn size(self: *const Widget) struct { width: i32, height: i32 } {
        const rows_h = @as(i32, @intCast(self.layout.max_rows)) * self.layout.row_height;
        return .{
            .width = self.layout.width,
            .height = self.layout.margin * 3 + title_height + divider_height + rows_h + self.layout.status_height,
        };
    }

    fn buttonHeight(self: *const Widget) i32 {
        return @max(@as(i32, 16), self.layout.row_height - 6);
    }
    fn headerButtonY(self: *const Widget) i32 {
        return self.layout.margin + @divTrunc(title_height - self.buttonHeight(), 2);
    }
    fn headerLastX(self: *const Widget) i32 {
        return self.layout.width - self.layout.margin - self.layout.button_width;
    }
    fn headerButtonX(self: *const Widget, index_from_right: usize) i32 {
        const gap: i32 = 8;
        const step: i32 = self.layout.button_width + gap;
        return self.headerLastX() - @as(i32, @intCast(index_from_right)) * step;
    }
    fn headerButtonRect(self: *const Widget, index_from_right: usize) ui.Rect {
        return .{
            .x = self.headerButtonX(index_from_right),
            .y = self.headerButtonY(),
            .w = self.layout.button_width,
            .h = self.buttonHeight(),
        };
    }
    fn rowsTop(self: *const Widget) i32 {
        return self.layout.margin * 2 + title_height + divider_height;
    }
    fn dividerY(self: *const Widget) i32 {
        return self.layout.margin * 2 + title_height;
    }
    fn contentTop(self: *const Widget) i32 {
        return self.rowsTop() + content_pad_top;
    }
    fn viewportHeight(self: *const Widget) i32 {
        return @as(i32, @intCast(self.layout.max_rows)) * self.layout.row_height;
    }
    fn backRect(self: *const Widget) ui.Rect {
        return .{ .x = self.layout.margin - 2, .y = self.layout.margin, .w = back_advance, .h = title_height };
    }
    fn promptContentTop(self: *const Widget) i32 {
        return self.contentTop();
    }
    fn promptButtonsY(self: *const Widget) i32 {
        return self.promptContentTop() + self.layout.line_height * 3 + 8;
    }
    fn promptPrimaryRect(self: *const Widget) ui.Rect {
        return .{ .x = self.layout.margin, .y = self.promptButtonsY(), .w = self.layout.button_width, .h = self.buttonHeight() };
    }
    fn promptSecondaryRect(self: *const Widget) ui.Rect {
        return .{
            .x = self.layout.margin + self.layout.button_width + prompt_button_gap,
            .y = self.promptButtonsY(),
            .w = self.layout.button_width,
            .h = self.buttonHeight(),
        };
    }
    fn detailButtonsY(self: *const Widget) i32 {
        return self.contentTop() + self.layout.line_height * 4 + 20;
    }
    fn detailButtonRect(self: *const Widget, i: usize) ui.Rect {
        return .{
            .x = self.layout.margin + @as(i32, @intCast(i)) * (self.layout.button_width + detail_button_gap),
            .y = self.detailButtonsY(),
            .w = self.layout.button_width,
            .h = self.buttonHeight(),
        };
    }
    fn forgetButtonsY(self: *const Widget) i32 {
        return self.contentTop() + self.layout.line_height + 20;
    }
    fn forgetButtonRect(self: *const Widget, i: usize) ui.Rect {
        return .{
            .x = self.layout.margin + if (i == 0) @as(i32, 0) else (self.layout.button_width + prompt_button_gap),
            .y = self.forgetButtonsY(),
            .w = self.layout.button_width,
            .h = self.buttonHeight(),
        };
    }
    fn rowButtonRect(self: *const Widget, row: usize) ui.Rect {
        const row_y = self.rowsTop() + @as(i32, @intCast(row)) * self.layout.row_height;
        return .{
            .x = self.headerLastX(),
            .y = row_y + 3,
            .w = self.layout.button_width,
            .h = self.buttonHeight(),
        };
    }

    fn pairDisplayName(self: *const Widget) []const u8 {
        const name = self.state.pairName();
        if (name.len > 0) return name;
        const addr = self.state.pairAddr();
        if (addr.len > 0) {
            if (self.state.snapshot.findByAddress(addr)) |dev| return dev.name();
            return addr;
        }
        return "device";
    }

    fn selectedAddress(self: *const Widget) []const u8 {
        return self.selected_addr_buf[0..self.selected_addr_len];
    }

    fn selectedDevice(self: *const Widget) ?*const bluetooth.Device {
        if (self.selected_addr_len == 0) return null;
        return self.state.snapshot.findByAddress(self.selectedAddress());
    }

    fn setSelected(self: *Widget, addr: []const u8) void {
        const n = @min(addr.len, self.selected_addr_buf.len);
        @memcpy(self.selected_addr_buf[0..n], addr[0..n]);
        self.selected_addr_len = n;
    }

    fn pendingAddr(self: *const Widget) []const u8 {
        return self.pending_addr_buf[0..self.pending_addr_len];
    }

    fn setPendingAddr(self: *Widget, addr: []const u8) void {
        const n = @min(addr.len, self.pending_addr_buf.len);
        @memcpy(self.pending_addr_buf[0..n], addr[0..n]);
        self.pending_addr_len = n;
    }

    fn showPairing(self: *const Widget) bool {
        return self.view != .pair_failed and
            (self.state.prompt.kind != .none or self.state.pair_state == .pairing);
    }

    fn mode(self: *const Widget) Mode {
        if (self.showPairing()) return .pairing;
        if (self.view == .pair_failed) return .pair_failed;
        if (!self.state.snapshot.has_adapter) return .no_adapter;
        if (!self.state.snapshot.powered) return .off;
        return switch (self.view) {
            .paired => .paired,
            .scan => .scan,
            .detail => .detail,
            .ask_forget => .ask_forget,
            .pair_failed => .pair_failed,
        };
    }

    fn clearLocalStatus(self: *Widget) void {
        if (self.service) |svc| svc.clearStatus();
    }

    fn setStatusFmt(self: *Widget, comptime fmt: []const u8, args: anytype) void {
        var buf: [bluetooth.status_cap]u8 = undefined;
        const text = std.mem.print(&buf, fmt, args) catch return;
        if (self.service) |svc| svc.setStatus(text);
    }

    fn syncState(self: *Widget) bool {
        const svc = self.service orelse return false;
        const rev = svc.revision();
        if (self.synced and rev == self.state.revision) return false;

        const old_mode = self.mode();
        const old_action_busy = self.state.action_busy;
        const old_prompt_kind = self.state.prompt.kind;
        var old_addr: [bluetooth.addr_cap]u8 = @splat(0);
        const old_addr_len = @min(self.state.pair_addr_len, old_addr.len);
        @memcpy(old_addr[0..old_addr_len], self.state.pair_addr_buf[0..old_addr_len]);

        self.state = svc.copyState();
        self.synced = true;

        if (self.state.prompt.kind != old_prompt_kind or
            !std.mem.eql(u8, self.state.pairAddr(), old_addr[0..old_addr_len]))
        {
            self.input_len = 0;
        }

        switch (self.state.pair_state) {
            .success => {
                if (self.pairing_active) {
                    const name = self.pairDisplayName();
                    self.setStatusFmt("Paired {s}", .{name});
                    self.view = .paired;
                    self.pairing_active = false;
                    self.widget_pairing = false;
                    self.pair_return_view = .paired;
                    self.scroll = 0;
                    self.hover = .{};
                }
                svc.clearPairResult();
            },
            .canceled => {
                if (self.pairing_active) {
                    self.view = self.pair_return_view;
                    self.pairing_active = false;
                    self.widget_pairing = false;
                    self.pair_return_view = .paired;
                    self.hover = .{};
                    self.setStatusFmt("Pairing canceled", .{});
                }
                svc.clearPairResult();
            },
            .failed, .timeout => {
                if (self.pairing_active) {
                    self.pair_failed_timeout = self.state.pair_state == .timeout;
                    const err_text = self.state.pairError();
                    const fallback = if (self.pair_failed_timeout) "Pairing timed out" else "Failed to pair";
                    const src = if (err_text.len > 0) err_text else fallback;
                    const n = @min(src.len, self.pair_failed_error_buf.len);
                    @memcpy(self.pair_failed_error_buf[0..n], src[0..n]);
                    self.pair_failed_error_len = n;
                    self.view = .pair_failed;
                    self.pairing_active = false;
                    self.widget_pairing = false;
                    self.hover = .{};
                    if (self.pair_failed_timeout) {
                        self.setStatusFmt("Pairing timed out", .{});
                    } else {
                        self.setStatusFmt("Pairing failed", .{});
                    }
                }
                svc.clearPairResult();
            },
            .pairing => {
                if (!self.pairing_active) {
                    self.pairing_active = true;
                    if (!self.widget_pairing) self.pair_return_view = .paired;
                    self.hover = .{};
                }
            },
            .idle => {},
        }

        if (self.state.prompt.kind != .none and !self.pairing_active) {
            self.pairing_active = true;
            if (!self.widget_pairing) self.pair_return_view = .paired;
        }

        if (old_mode == .scan and self.mode() == .scan and !self.state.scanning and !self.pairing_active) {
            // Auto-stopped scanning while the scan view is open.
            if (self.view == .scan) self.setStatusFmt("Scan stopped", .{});
        }

        if ((self.view == .detail or self.view == .ask_forget)) {
            if (!self.state.snapshot.has_adapter or !self.state.snapshot.powered or self.selectedDevice() == null) {
                self.view = .paired;
                self.hover = .{};
            }
        }
        if (self.view == .scan and (!self.state.snapshot.has_adapter or !self.state.snapshot.powered)) {
            self.view = .paired;
            self.hover = .{};
        }

        if (self.state.action_busy) {
            if (old_action_busy == false) self.hover = .{};
        } else if (old_action_busy) {
            self.pending_action = .none;
            self.pending_addr_len = 0;
            self.hover = .{};
        }

        if (old_mode != self.mode()) self.hover = .{};
        if (self.hover.action == .none) {
            // no-op; kept for clarity
        } else {
            // If the pointer hovered something that became disabled, clear it.
            if (self.state.action_busy and self.hover.action != .back and
                self.hover.action != .forget_cancel and self.hover.action != .pair_cancel and
                self.hover.action != .pair_back)
            {
                self.hover = .{};
            }
        }

        self.clampScroll();
        return true;
    }

    fn pairedOrder(self: *const Widget, out: *[bluetooth.max_devices]usize) []usize {
        var n: usize = 0;
        var i: usize = 0;
        while (i < self.state.snapshot.count) : (i += 1) {
            const d = &self.state.snapshot.devices[i];
            if (!d.paired) continue;
            out[n] = i;
            n += 1;
        }
        var k: usize = 1;
        while (k < n) : (k += 1) {
            const key_idx = out[k];
            const kd = &self.state.snapshot.devices[key_idx];
            var j = k;
            while (j > 0) : (j -= 1) {
                const prev = &self.state.snapshot.devices[out[j - 1]];
                if (deviceBeforePaired(prev, kd)) break;
                out[j] = out[j - 1];
            }
            out[j] = key_idx;
        }
        return out[0..n];
    }

    fn scanOrder(self: *const Widget, out: *[bluetooth.max_devices]usize) []usize {
        var n: usize = 0;
        var i: usize = 0;
        while (i < self.state.snapshot.count) : (i += 1) {
            const d = &self.state.snapshot.devices[i];
            if (d.paired) continue;
            out[n] = i;
            n += 1;
        }
        var k: usize = 1;
        while (k < n) : (k += 1) {
            const key_idx = out[k];
            const kd = &self.state.snapshot.devices[key_idx];
            var j = k;
            while (j > 0) : (j -= 1) {
                const prev = &self.state.snapshot.devices[out[j - 1]];
                if (deviceBeforeScan(prev, kd)) break;
                out[j] = out[j - 1];
            }
            out[j] = key_idx;
        }
        return out[0..n];
    }

    fn clampScroll(self: *Widget) void {
        const m = self.mode();
        if (m != .paired and m != .scan) {
            self.scroll = 0;
            return;
        }
        var buf: [bluetooth.max_devices]usize = undefined;
        const count = if (m == .paired) self.pairedOrder(&buf).len else self.scanOrder(&buf).len;
        const max_rows: usize = @intCast(self.layout.max_rows);
        const max_scroll = if (count > max_rows) count - max_rows else 0;
        if (self.scroll > max_scroll) self.scroll = max_scroll;
    }

    // --- hit testing -------------------------------------------------------------

    fn rectHit(r: ui.Rect, px: i32, py: i32) bool {
        return r.contains(px, py);
    }

    fn hitAt(self: *const Widget, px: i32, py: i32) Hit {
        const sz = self.size();
        if (px < 0 or py < 0 or px >= sz.width or py >= sz.height) return .{};
        const busy = self.state.action_busy;
        switch (self.mode()) {
            .no_adapter => return .{},
            .off => {
                if (!busy and rectHit(self.headerButtonRect(0), px, py)) return .{ .action = .header_power };
                return .{};
            },
            .paired => {
                if (!busy) {
                    if (rectHit(self.headerButtonRect(0), px, py)) return .{ .action = .header_power };
                    if (rectHit(self.headerButtonRect(1), px, py)) return .{ .action = .header_discoverable };
                    if (rectHit(self.headerButtonRect(2), px, py)) return .{ .action = .header_scan };
                }
                if (busy) return .{};
                const top = self.rowsTop();
                if (py < top or py >= top + self.viewportHeight()) return .{};
                if (px < self.layout.margin or px >= self.layout.width - self.layout.margin) return .{};
                const row: usize = @intCast(@divTrunc(py - top, self.layout.row_height));
                const pos = self.scroll + row;
                var buf: [bluetooth.max_devices]usize = undefined;
                const order = self.pairedOrder(&buf);
                if (pos >= order.len) return .{};
                const dev_idx = order[pos];
                const btn = self.rowButtonRect(row);
                if (rectHit(btn, px, py)) return .{ .action = .row_action, .index = dev_idx };
                return .{ .action = .row_open, .index = dev_idx };
            },
            .scan => {
                if (rectHit(self.backRect(), px, py)) return .{ .action = .back };
                if (!busy and rectHit(self.headerButtonRect(0), px, py)) return .{ .action = .scan_toggle };
                if (busy) return .{};
                const top = self.rowsTop();
                if (py < top or py >= top + self.viewportHeight()) return .{};
                if (px < self.layout.margin or px >= self.layout.width - self.layout.margin) return .{};
                const row: usize = @intCast(@divTrunc(py - top, self.layout.row_height));
                const pos = self.scroll + row;
                var buf: [bluetooth.max_devices]usize = undefined;
                const order = self.scanOrder(&buf);
                if (pos >= order.len) return .{};
                const dev_idx = order[pos];
                const btn = self.rowButtonRect(row);
                if (rectHit(btn, px, py)) return .{ .action = .scan_pair, .index = dev_idx };
                return .{};
            },
            .detail => {
                if (rectHit(self.backRect(), px, py)) return .{ .action = .back };
                if (busy) return .{};
                if (rectHit(self.detailButtonRect(0), px, py)) return .{ .action = .detail_connect_toggle };
                if (rectHit(self.detailButtonRect(1), px, py)) return .{ .action = .detail_trust_toggle };
                if (rectHit(self.detailButtonRect(2), px, py)) return .{ .action = .detail_forget };
                return .{};
            },
            .ask_forget => {
                if (rectHit(self.backRect(), px, py)) return .{ .action = .back };
                if (!busy and rectHit(self.forgetButtonRect(0), px, py)) return .{ .action = .forget_confirm };
                if (rectHit(self.forgetButtonRect(1), px, py)) return .{ .action = .forget_cancel };
                return .{};
            },
            .pairing => {
                const prompt = &self.state.prompt;
                if (prompt.kind == .none) {
                    if (rectHit(self.promptPrimaryRect(), px, py)) return .{ .action = .pair_cancel };
                    return .{};
                }
                switch (prompt.kind) {
                    .display_pin, .display_passkey => {
                        if (rectHit(self.promptPrimaryRect(), px, py)) return .{ .action = .pair_cancel };
                    },
                    .pin, .passkey => {
                        if (!self.state.response_pending and self.input_len > 0 and rectHit(self.promptPrimaryRect(), px, py))
                            return .{ .action = .pair_confirm };
                        if (rectHit(self.promptSecondaryRect(), px, py)) return .{ .action = .pair_cancel };
                    },
                    .confirm, .accept, .authorize => {
                        if (!self.state.response_pending and rectHit(self.promptPrimaryRect(), px, py))
                            return .{ .action = .pair_confirm };
                        if (rectHit(self.promptSecondaryRect(), px, py)) return .{ .action = .pair_cancel };
                    },
                    .none => {},
                }
                return .{};
            },
            .pair_failed => {
                if (rectHit(self.promptPrimaryRect(), px, py)) return .{ .action = .pair_back };
                return .{};
            },
        }
    }

    pub fn isHoveringInteractive(self: *const Widget) bool {
        return self.hover.action != .none;
    }

    pub fn pointerMotion(self: *Widget, px: i32, py: i32) bool {
        const h = self.hitAt(px, py);
        if (hitEql(h, self.hover)) return false;
        self.hover = h;
        return true;
    }

    pub fn pointerLeave(self: *Widget) bool {
        if (self.hover.action == .none) return false;
        self.hover = .{};
        return true;
    }

    fn startScan(self: *Widget) void {
        self.clearLocalStatus();
        self.view = .scan;
        self.scroll = 0;
        self.hover = .{};
        if (self.service) |svc| svc.requestScanStart();
        _ = self.syncState();
    }

    fn stopScanAndBack(self: *Widget) void {
        if (self.service) |svc| svc.requestScanStop();
        self.view = .paired;
        self.hover = .{};
        self.clearLocalStatus();
        _ = self.syncState();
    }

    fn cancelPairing(self: *Widget) void {
        if (self.service) |svc| {
            svc.cancelPair();
            _ = self.syncState();
        } else {
            self.pairing_active = false;
            self.input_len = 0;
        }
    }

    fn backFromPairFailure(self: *Widget) void {
        self.view = self.pair_return_view;
        self.pair_return_view = .paired;
        self.widget_pairing = false;
        self.hover = .{};
        self.input_len = 0;
    }

    fn startPair(self: *Widget, dev: *const bluetooth.Device) void {
        const svc = self.service orelse return;
        if (svc.requestPair(dev.address(), dev.name())) {
            self.widget_pairing = true;
            self.pair_return_view = .scan;
            self.pairing_active = true;
            self.input_len = 0;
            self.hover = .{};
            _ = self.syncState();
        }
    }

    fn enqueueAction(
        self: *Widget,
        kind: bluetooth.ActionKind,
        addr: []const u8,
        name: []const u8,
        hit_action: HitAction,
    ) bool {
        const svc = self.service orelse return false;
        if (!svc.enqueueAction(kind, addr, name)) return false;
        self.pending_action = hit_action;
        self.setPendingAddr(addr);
        self.hover = .{};
        _ = self.syncState();
        return true;
    }

    pub fn pointerPress(self: *Widget, px: i32, py: i32) bool {
        _ = self.syncState();
        const h = self.hitAt(px, py);
        if (h.action == .none) return false;
        self.hover = .{};

        switch (h.action) {
            .back => {
                switch (self.mode()) {
                    .scan => {
                        self.stopScanAndBack();
                    },
                    .ask_forget => {
                        self.view = .detail;
                        self.clearLocalStatus();
                    },
                    else => {
                        self.view = .paired;
                        self.clearLocalStatus();
                    },
                }
            },
            .header_scan => self.startScan(),
            .header_discoverable => {
                const snap = &self.state.snapshot;
                const kind: bluetooth.ActionKind = if (snap.discoverable) .discoverable_off else .discoverable_on;
                _ = self.enqueueAction(kind, snap.adapterAddress(), "", .header_discoverable);
            },
            .header_power => {
                const snap = &self.state.snapshot;
                const kind: bluetooth.ActionKind = if (snap.powered) .power_off else .power_on;
                _ = self.enqueueAction(kind, snap.adapterAddress(), "", .header_power);
            },
            .row_open => {
                const dev = &self.state.snapshot.devices[h.index];
                self.setSelected(dev.address());
                self.view = .detail;
                self.clearLocalStatus();
            },
            .row_action => {
                const dev = &self.state.snapshot.devices[h.index];
                const kind: bluetooth.ActionKind = if (dev.connected) .disconnect else .connect;
                _ = self.enqueueAction(kind, dev.address(), dev.name(), .row_action);
            },
            .detail_connect_toggle => {
                const dev = self.selectedDevice() orelse return true;
                const kind: bluetooth.ActionKind = if (dev.connected) .disconnect else .connect;
                _ = self.enqueueAction(kind, dev.address(), dev.name(), .detail_connect_toggle);
            },
            .detail_trust_toggle => {
                const dev = self.selectedDevice() orelse return true;
                const kind: bluetooth.ActionKind = if (dev.trusted) .untrust else .trust;
                _ = self.enqueueAction(kind, dev.address(), dev.name(), .detail_trust_toggle);
            },
            .detail_forget => {
                self.view = .ask_forget;
                self.clearLocalStatus();
            },
            .forget_confirm => {
                const dev = self.selectedDevice() orelse return true;
                _ = self.enqueueAction(.remove, dev.address(), dev.name(), .forget_confirm);
            },
            .forget_cancel => {
                self.view = .detail;
                self.clearLocalStatus();
            },
            .scan_toggle => {
                if (self.state.scanning) {
                    if (self.service) |svc| svc.requestScanStop();
                    self.hover = .{};
                    self.clearLocalStatus();
                    self.setStatusFmt("Scan stopped", .{});
                    _ = self.syncState();
                } else {
                    self.clearLocalStatus();
                    if (self.service) |svc| svc.requestScanStart();
                    self.scroll = 0;
                    _ = self.syncState();
                }
            },
            .scan_pair => {
                const dev = &self.state.snapshot.devices[h.index];
                self.startPair(dev);
            },
            .pair_confirm => {
                const prompt = &self.state.prompt;
                if (self.state.response_pending) return true;
                switch (prompt.kind) {
                    .confirm, .accept, .authorize => {
                        if (self.service) |svc| svc.submitPromptResponse(.yes, "");
                        _ = self.syncState();
                    },
                    .pin, .passkey => {
                        if (self.input_len == 0) return true;
                        if (self.service) |svc| svc.submitPromptResponse(.text, self.input_buf[0..self.input_len]);
                        self.input_len = 0;
                        _ = self.syncState();
                    },
                    else => {},
                }
            },
            .pair_cancel => self.cancelPairing(),
            .pair_back => self.backFromPairFailure(),
            .none => {},
        }
        return true;
    }

    pub fn pointerAxis(self: *Widget, delta: i32) bool {
        if (delta == 0) return false;
        const m = self.mode();
        if (m != .paired and m != .scan) return false;
        var buf: [bluetooth.max_devices]usize = undefined;
        const count = if (m == .paired) self.pairedOrder(&buf).len else self.scanOrder(&buf).len;
        const max_rows: usize = @intCast(self.layout.max_rows);
        const max_scroll = if (count > max_rows) count - max_rows else 0;
        const cur: i64 = @intCast(self.scroll);
        var next = cur + @as(i64, delta);
        if (next < 0) next = 0;
        if (next > @as(i64, @intCast(max_scroll))) next = @intCast(max_scroll);
        if (@as(usize, @intCast(next)) == self.scroll) return false;
        self.scroll = @intCast(next);
        self.hover = .{};
        return true;
    }

    pub fn tick(self: *Widget, now_ms: i64) bool {
        _ = now_ms;
        return self.syncState();
    }

    pub fn key(self: *Widget, raw_key: u32, text: []const u8) KeyOutcome {
        _ = self.syncState();
        if (self.showPairing()) {
            const prompt = &self.state.prompt;
            if (raw_key == key_esc) {
                self.cancelPairing();
                return .{ .changed = true };
            }
            if (prompt.kind == .pin or prompt.kind == .passkey) {
                if (self.state.response_pending) return .{};
                if (raw_key == key_enter) {
                    if (self.input_len == 0) return .{};
                    if (self.service) |svc| svc.submitPromptResponse(.text, self.input_buf[0..self.input_len]);
                    self.input_len = 0;
                    _ = self.syncState();
                    return .{ .changed = true };
                }
                if (raw_key == key_backspace) {
                    if (self.input_len > 0) {
                        self.input_len -= 1;
                        return .{ .changed = true };
                    }
                    return .{};
                }
                var changed = false;
                for (text) |ch| {
                    if (ch >= '0' and ch <= '9' and self.input_len < input_cap) {
                        self.input_buf[self.input_len] = ch;
                        self.input_len += 1;
                        changed = true;
                    }
                }
                return .{ .changed = changed };
            }
            return .{};
        }
        if (self.view == .pair_failed) {
            if (raw_key == key_esc) {
                self.backFromPairFailure();
                return .{ .changed = true };
            }
            return .{};
        }
        if (self.mode() == .off or self.mode() == .no_adapter) {
            if (raw_key == key_esc) return .{ .close = true };
            return .{};
        }
        if (raw_key == key_esc) {
            switch (self.view) {
                .paired => return .{ .close = true },
                .scan => {
                    self.stopScanAndBack();
                    return .{ .changed = true };
                },
                .detail => {
                    self.view = .paired;
                    self.hover = .{};
                    self.clearLocalStatus();
                    return .{ .changed = true };
                },
                .ask_forget => {
                    self.view = .detail;
                    self.hover = .{};
                    self.clearLocalStatus();
                    return .{ .changed = true };
                },
                .pair_failed => unreachable,
            }
        }
        return .{};
    }

    // --- rendering ---------------------------------------------------------------

    fn rgba(color: ui.Rgb) ui.Rgba {
        return .{ .r = color.r, .g = color.g, .b = color.b };
    }

    fn fitText(canvas: *ui.Canvas, text: []const u8, max_w: i32, out: []u8) []const u8 {
        if (max_w <= 0) return "";
        if (canvas.measureText(text).width <= max_w) return text;
        const ellipsis = "...";
        const ell_w = canvas.measureText(ellipsis).width;
        var n = text.len;
        while (n > 0) : (n -= 1) {
            if (canvas.measureText(text[0..n]).width + ell_w <= max_w) break;
        }
        while (n > 0 and (text[n - 1] & 0xC0) == 0x80) n -= 1;
        const total = @min(out.len, n + ellipsis.len);
        if (total <= ellipsis.len) return ellipsis[0..@min(ellipsis.len, out.len)];
        @memcpy(out[0 .. total - ellipsis.len], text[0 .. total - ellipsis.len]);
        @memcpy(out[total - ellipsis.len .. total], ellipsis[0..@min(ellipsis.len, total)]);
        return out[0..total];
    }

    fn drawButton(canvas: *ui.Canvas, palette: ui.Palette, rect: ui.Rect, label: []const u8, style: ButtonStyle) void {
        const text_color = rgba(palette.text);
        const dim_color = rgba(palette.surface2);
        const accent = rgba(palette.accent);
        const state_color = rgba(palette.state_text);
        const fill = if (style.disabled) palette.surface0 else if (style.active) palette.accent else if (style.hovered) palette.surface1 else palette.surface0;
        const frame = if (style.disabled) palette.surface2 else if (style.active) palette.accent else if (style.hovered) palette.accent else palette.surface2;
        const fg = if (style.disabled) dim_color else if (style.active) state_color else if (style.hovered) accent else text_color;
        canvas.fillRect(rect.x, rect.y, rect.w, rect.h, fill);
        canvas.frameRect(rect, frame);
        var fit_buf: [64]u8 = undefined;
        const text = fitText(canvas, label, rect.w - 8, &fit_buf);
        const ext = canvas.measureText(text);
        const tx = rect.x + @divTrunc(rect.w - ext.width, 2);
        const ty = rect.y + @divTrunc(rect.h - ext.height, 2);
        canvas.drawTextAt(@floatFromInt(tx), @floatFromInt(ty), text, fg);
    }

    fn drawBase(self: *const Widget, canvas: *ui.Canvas, palette: ui.Palette) void {
        const sz = self.size();
        canvas.fill(palette.base);
        canvas.frameRect(.{ .x = 0, .y = 0, .w = sz.width, .h = sz.height }, palette.surface2);
    }

    fn drawDivider(self: *const Widget, canvas: *ui.Canvas, palette: ui.Palette) void {
        canvas.fillRect(self.layout.margin, self.dividerY(), self.layout.width - self.layout.margin * 2, divider_height, palette.surface2);
    }

    fn drawStatus(self: *const Widget, canvas: *ui.Canvas, palette: ui.Palette) void {
        const text = self.state.status();
        if (text.len == 0) return;
        var buf: [bluetooth.status_cap]u8 = undefined;
        const fitted = fitText(canvas, text, self.layout.width - self.layout.margin * 2, &buf);
        const ext = canvas.measureText(fitted);
        const area_top = self.rowsTop() + self.viewportHeight();
        const y = area_top + @divTrunc(self.layout.status_height - ext.height, 2);
        canvas.drawTextAt(@floatFromInt(self.layout.margin), @floatFromInt(y), fitted, rgba(palette.surface2));
    }

    fn titleY(canvas: *ui.Canvas, text: []const u8, margin: i32) i32 {
        const h = canvas.measureText(text).height;
        return margin + @divTrunc(title_height - h, 2);
    }

    fn drawHeaderTitle(self: *const Widget, canvas: *ui.Canvas, palette: ui.Palette, text: []const u8, x: i32, max_w: i32) void {
        var buf: [128]u8 = undefined;
        const fitted = fitText(canvas, text, max_w, &buf);
        const y = titleY(canvas, fitted, self.layout.margin);
        canvas.drawTextAt(@floatFromInt(x), @floatFromInt(y), fitted, rgba(palette.text));
    }

    fn drawBack(self: *const Widget, canvas: *ui.Canvas, palette: ui.Palette) void {
        const hovered = self.hover.action == .back;
        const color = if (hovered) rgba(palette.accent) else rgba(palette.text);
        const y = titleY(canvas, "<- Back", self.layout.margin);
        canvas.drawTextAt(@floatFromInt(self.layout.margin), @floatFromInt(y), "<- Back", color);
    }

    fn drawHeaderButton(
        self: *const Widget,
        canvas: *ui.Canvas,
        palette: ui.Palette,
        index_from_right: usize,
        label: []const u8,
        hit_action: HitAction,
        active: bool,
    ) void {
        const hovered = self.hover.action == hit_action and
            (hit_action != .row_action and hit_action != .row_open and hit_action != .scan_pair);
        drawButton(canvas, palette, self.headerButtonRect(index_from_right), label, .{
            .active = active,
            .hovered = hovered and !self.state.action_busy,
            .disabled = self.state.action_busy,
        });
    }

    fn drawLine(canvas: *ui.Canvas, x: i32, top: i32, line_h: i32, text: []const u8, color: ui.Rgba) void {
        const ext = canvas.measureText(text);
        const y = top + @divTrunc(line_h - ext.height, 2);
        canvas.drawTextAt(@floatFromInt(x), @floatFromInt(y), text, color);
    }

    pub fn render(self: *const Widget, canvas: *ui.Canvas, palette: ui.Palette) void {
        self.drawBase(canvas, palette);
        switch (self.mode()) {
            .no_adapter => self.renderNoAdapter(canvas, palette),
            .off => self.renderOff(canvas, palette),
            .paired => self.renderPaired(canvas, palette),
            .scan => self.renderScan(canvas, palette),
            .detail => self.renderDetail(canvas, palette),
            .ask_forget => self.renderForget(canvas, palette),
            .pairing => self.renderPairing(canvas, palette),
            .pair_failed => self.renderPairFailure(canvas, palette),
        }
    }

    fn renderNoAdapter(self: *const Widget, canvas: *ui.Canvas, palette: ui.Palette) void {
        self.drawHeaderTitle(canvas, palette, "Bluetooth", self.layout.margin, self.layout.width - self.layout.margin * 2);
        self.drawDivider(canvas, palette);
        drawLine(canvas, self.layout.margin, self.contentTop(), self.layout.line_height, "No Bluetooth adapter found.", rgba(palette.text));
        self.drawStatus(canvas, palette);
    }

    fn renderOff(self: *const Widget, canvas: *ui.Canvas, palette: ui.Palette) void {
        self.drawHeaderTitle(canvas, palette, "Bluetooth · Off", self.layout.margin, self.headerLastX() - self.layout.margin - 10);
        self.drawHeaderButton(canvas, palette, 0, "Power On", .header_power, false);
        self.drawDivider(canvas, palette);
        drawLine(canvas, self.layout.margin, self.contentTop(), self.layout.line_height, "Bluetooth is powered off.", rgba(palette.text));
        self.drawStatus(canvas, palette);
    }

    fn renderPaired(self: *const Widget, canvas: *ui.Canvas, palette: ui.Palette) void {
        const snap = &self.state.snapshot;
        var title_buf: [64]u8 = undefined;
        const title = std.mem.print(&title_buf, "Bluetooth · {s}", .{snap.adapterId()}) catch "Bluetooth";
        const first_button_x = self.headerButtonX(2);
        self.drawHeaderTitle(canvas, palette, title, self.layout.margin, first_button_x - self.layout.margin - 10);
        self.drawHeaderButton(canvas, palette, 0, "Off", .header_power, false);
        self.drawHeaderButton(canvas, palette, 1, "Discoverable", .header_discoverable, snap.discoverable);
        self.drawHeaderButton(canvas, palette, 2, "Scan", .header_scan, false);
        self.drawDivider(canvas, palette);

        var order_buf: [bluetooth.max_devices]usize = undefined;
        const order = self.pairedOrder(&order_buf);
        if (order.len == 0) {
            drawLine(canvas, self.layout.margin, self.contentTop(), self.layout.line_height, "No paired devices.", rgba(palette.text));
            drawLine(canvas, self.layout.margin, self.contentTop() + self.layout.line_height, self.layout.line_height, "Use [ Scan ] to find nearby devices.", rgba(palette.text));
            self.drawStatus(canvas, palette);
            return;
        }

        const button_x = self.headerLastX();
        const state_right = button_x - 10;
        var max_state_w: i32 = canvas.measureText("Disconnected").width;
        var max_battery_w: i32 = canvas.measureText("100%").width;
        for (order) |dev_idx| {
            const d = &snap.devices[dev_idx];
            const st = if (d.connected) "Connected" else "Disconnected";
            const sw = canvas.measureText(st).width;
            if (sw > max_state_w) max_state_w = sw;
            var bbuf: [16]u8 = undefined;
            const bt = if (d.battery) |pct| (std.mem.print(&bbuf, "{d}%", .{pct}) catch "—") else "—";
            const bw = canvas.measureText(bt).width;
            if (bw > max_battery_w) max_battery_w = bw;
        }
        const battery_right = state_right - max_state_w - 12;
        const name_x = self.layout.margin + 26;
        const name_max_w = @max(@as(i32, 40), battery_right - max_battery_w - 10 - name_x);

        const max_rows: usize = @intCast(self.layout.max_rows);
        var row: usize = 0;
        while (row < max_rows) : (row += 1) {
            const pos = self.scroll + row;
            if (pos >= order.len) break;
            const dev_idx = order[pos];
            const d = &snap.devices[dev_idx];
            const row_y = self.rowsTop() + @as(i32, @intCast(row)) * self.layout.row_height;
            const row_hovered = self.hover.action == .row_open and self.hover.index == dev_idx and !self.state.action_busy;
            if (row_hovered) {
                canvas.fillRect(self.layout.margin, row_y, self.layout.width - self.layout.margin * 2, self.layout.row_height, palette.surface0);
            }
            const text_top = row_y + @divTrunc(self.layout.row_height - canvas.measureText(d.name()).height, 2);
            const glyph = bluetooth.glyphForIcon(d.icon());
            canvas.drawTextAt(@floatFromInt(self.layout.margin), @floatFromInt(text_top), glyph, rgba(palette.text));

            var name_fit: [bluetooth.name_cap]u8 = undefined;
            const name_text = fitText(canvas, d.name(), name_max_w, &name_fit);
            const name_h = canvas.measureText(name_text).height;
            canvas.drawTextAt(@floatFromInt(name_x), @floatFromInt(row_y + @divTrunc(self.layout.row_height - name_h, 2)), name_text, rgba(palette.text));

            var bbuf: [16]u8 = undefined;
            const bt = if (d.battery) |pct| (std.mem.print(&bbuf, "{d}%", .{pct}) catch "—") else "—";
            const bw = canvas.measureText(bt).width;
            const b_top = row_y + @divTrunc(self.layout.row_height - canvas.measureText(bt).height, 2);
            canvas.drawTextAt(@floatFromInt(battery_right - bw), @floatFromInt(b_top), bt, rgba(palette.text));

            const st = if (d.connected) "Connected" else "Disconnected";
            const sw = canvas.measureText(st).width;
            const st_top = row_y + @divTrunc(self.layout.row_height - canvas.measureText(st).height, 2);
            canvas.drawTextAt(@floatFromInt(state_right - sw), @floatFromInt(st_top), st, rgba(palette.text));

            const busy_match = self.state.action_busy and self.pending_action == .row_action and
                std.mem.eql(u8, self.pendingAddr(), d.address());
            const btn_label = if (busy_match) "…" else if (d.connected) "Disconnect" else "Connect";
            const btn_hovered = self.hover.action == .row_action and self.hover.index == dev_idx and !self.state.action_busy;
            drawButton(canvas, palette, self.rowButtonRect(row), btn_label, .{
                .hovered = btn_hovered,
                .disabled = self.state.action_busy,
            });
        }
        self.drawStatus(canvas, palette);
    }

    fn renderScan(self: *const Widget, canvas: *ui.Canvas, palette: ui.Palette) void {
        self.drawBack(canvas, palette);
        const title = if (self.state.scanning) "Scanning…" else "Scan";
        const first_button_x = self.headerButtonX(0);
        self.drawHeaderTitle(canvas, palette, title, self.layout.margin + back_advance, first_button_x - (self.layout.margin + back_advance) - 10);
        self.drawHeaderButton(canvas, palette, 0, if (self.state.scanning) "Stop" else "Scan", .scan_toggle, false);
        self.drawDivider(canvas, palette);

        var order_buf: [bluetooth.max_devices]usize = undefined;
        const order = self.scanOrder(&order_buf);
        if (order.len == 0) {
            if (self.state.scanning) {
                drawLine(canvas, self.layout.margin, self.contentTop(), self.layout.line_height, "Searching for nearby devices…", rgba(palette.text));
            } else {
                drawLine(canvas, self.layout.margin, self.contentTop(), self.layout.line_height, "No nearby unpaired devices.", rgba(palette.text));
                drawLine(canvas, self.layout.margin, self.contentTop() + self.layout.line_height, self.layout.line_height, "Press [ Scan ] to search.", rgba(palette.text));
            }
            self.drawStatus(canvas, palette);
            return;
        }

        const snap = &self.state.snapshot;
        const button_x = self.headerLastX();
        const rssi_right = button_x - 10;
        var max_rssi_w: i32 = canvas.measureText("—").width;
        for (order) |dev_idx| {
            const d = &snap.devices[dev_idx];
            var rbuf: [24]u8 = undefined;
            const rt = if (d.rssi) |r| (std.mem.print(&rbuf, "{d} dBm", .{r}) catch "—") else "—";
            const rw = canvas.measureText(rt).width;
            if (rw > max_rssi_w) max_rssi_w = rw;
        }
        const name_x = self.layout.margin + 26;
        const name_max_w = @max(@as(i32, 40), rssi_right - max_rssi_w - 10 - name_x);
        const max_rows: usize = @intCast(self.layout.max_rows);
        var row: usize = 0;
        while (row < max_rows) : (row += 1) {
            const pos = self.scroll + row;
            if (pos >= order.len) break;
            const dev_idx = order[pos];
            const d = &snap.devices[dev_idx];
            const row_y = self.rowsTop() + @as(i32, @intCast(row)) * self.layout.row_height;
            const glyph = bluetooth.glyphForIcon(d.icon());
            const text_top = row_y + @divTrunc(self.layout.row_height - canvas.measureText(d.name()).height, 2);
            canvas.drawTextAt(@floatFromInt(self.layout.margin), @floatFromInt(text_top), glyph, rgba(palette.text));
            var name_fit: [bluetooth.name_cap]u8 = undefined;
            const name_text = fitText(canvas, d.name(), name_max_w, &name_fit);
            const name_h = canvas.measureText(name_text).height;
            canvas.drawTextAt(@floatFromInt(name_x), @floatFromInt(row_y + @divTrunc(self.layout.row_height - name_h, 2)), name_text, rgba(palette.text));

            var rbuf: [24]u8 = undefined;
            const rt = if (d.rssi) |r| (std.mem.print(&rbuf, "{d} dBm", .{r}) catch "—") else "—";
            const rw = canvas.measureText(rt).width;
            const r_top = row_y + @divTrunc(self.layout.row_height - canvas.measureText(rt).height, 2);
            canvas.drawTextAt(@floatFromInt(rssi_right - rw), @floatFromInt(r_top), rt, if (d.rssi == null) rgba(palette.surface2) else rgba(palette.text));

            const btn_hovered = self.hover.action == .scan_pair and self.hover.index == dev_idx and !self.state.action_busy;
            drawButton(canvas, palette, self.rowButtonRect(row), "Pair", .{
                .hovered = btn_hovered,
                .disabled = self.state.action_busy,
            });
        }
        self.drawStatus(canvas, palette);
    }

    fn renderDetail(self: *const Widget, canvas: *ui.Canvas, palette: ui.Palette) void {
        const dev = self.selectedDevice() orelse {
            self.renderPaired(canvas, palette);
            return;
        };
        self.drawBack(canvas, palette);
        self.drawHeaderTitle(canvas, palette, dev.name(), self.layout.margin + back_advance, self.layout.width - (self.layout.margin + back_advance) - self.layout.margin);
        self.drawDivider(canvas, palette);

        const content_top = self.contentTop();
        const x = self.layout.margin;
        const max_w = self.layout.width - self.layout.margin * 2;
        const line_h = self.layout.line_height;

        var line_buf: [bluetooth.name_cap + 32]u8 = undefined;
        const line0 = std.mem.print(&line_buf, "{s}  {s}", .{ bluetooth.glyphForIcon(dev.icon()), dev.name() }) catch dev.name();
        var fit0: [bluetooth.name_cap + 32]u8 = undefined;
        drawLine(canvas, x, content_top, line_h, fitText(canvas, line0, max_w, &fit0), rgba(palette.text));

        var meta_buf: [bluetooth.icon_cap + bluetooth.addr_cap + 8]u8 = undefined;
        const meta = if (dev.icon().len > 0)
            (std.mem.print(&meta_buf, "{s} · {s}", .{ dev.icon(), dev.address() }) catch dev.address())
        else
            dev.address();
        var fit1: [bluetooth.icon_cap + bluetooth.addr_cap + 8]u8 = undefined;
        drawLine(canvas, x, content_top + line_h, line_h, fitText(canvas, meta, max_w, &fit1), rgba(palette.surface2));

        const status_text = if (dev.connected) "Status: Connected" else "Status: Disconnected";
        drawLine(canvas, x, content_top + line_h * 2, line_h, status_text, rgba(palette.text));

        var flags_buf: [160]u8 = undefined;
        var batt_buf: [16]u8 = undefined;
        const batt = if (dev.battery) |pct| (std.mem.print(&batt_buf, "{d}%", .{pct}) catch "—") else "—";
        const flags = std.mem.print(&flags_buf, "Paired: {s}  Bonded: {s}  Trusted: {s}  Battery: {s}", .{
            if (dev.paired) "yes" else "no",
            if (dev.bonded) "yes" else "no",
            if (dev.trusted) "yes" else "no",
            batt,
        }) catch "";
        var fit3: [160]u8 = undefined;
        drawLine(canvas, x, content_top + line_h * 3, line_h, fitText(canvas, flags, max_w, &fit3), rgba(palette.text));

        const busy = self.state.action_busy;
        const busy_addr_match = std.mem.eql(u8, self.pendingAddr(), dev.address());
        const connect_label = if (busy and busy_addr_match and self.pending_action == .detail_connect_toggle)
            "…"
        else if (dev.connected)
            "Disconnect"
        else
            "Connect";
        const trust_label = if (busy and busy_addr_match and self.pending_action == .detail_trust_toggle)
            "…"
        else if (dev.trusted)
            "Untrust"
        else
            "Trust";
        const forget_label = if (busy and busy_addr_match and self.pending_action == .detail_forget) "…" else "Forget / Remove";

        drawButton(canvas, palette, self.detailButtonRect(0), connect_label, .{
            .hovered = self.hover.action == .detail_connect_toggle and !busy,
            .disabled = busy,
        });
        drawButton(canvas, palette, self.detailButtonRect(1), trust_label, .{
            .hovered = self.hover.action == .detail_trust_toggle and !busy,
            .disabled = busy,
        });
        drawButton(canvas, palette, self.detailButtonRect(2), forget_label, .{
            .hovered = self.hover.action == .detail_forget and !busy,
            .disabled = busy,
        });
        self.drawStatus(canvas, palette);
    }

    fn renderForget(self: *const Widget, canvas: *ui.Canvas, palette: ui.Palette) void {
        const dev = self.selectedDevice() orelse {
            self.renderPaired(canvas, palette);
            return;
        };
        self.drawBack(canvas, palette);
        self.drawHeaderTitle(canvas, palette, "Forget device?", self.layout.margin + back_advance, self.layout.width - (self.layout.margin + back_advance) - self.layout.margin);
        self.drawDivider(canvas, palette);

        const content_top = self.contentTop();
        var msg_buf: [bluetooth.name_cap + 40]u8 = undefined;
        const msg = std.mem.print(&msg_buf, "Remove pairing for \"{s}\"?", .{dev.name()}) catch "Remove pairing?";
        var fit_buf: [bluetooth.name_cap + 40]u8 = undefined;
        drawLine(canvas, self.layout.margin, content_top, self.layout.line_height, fitText(canvas, msg, self.layout.width - self.layout.margin * 2, &fit_buf), rgba(palette.text));

        const busy = self.state.action_busy;
        const busy_match = std.mem.eql(u8, self.pendingAddr(), dev.address());
        const forget_label = if (busy and busy_match and self.pending_action == .forget_confirm) "…" else "Forget";
        drawButton(canvas, palette, self.forgetButtonRect(0), forget_label, .{
            .hovered = self.hover.action == .forget_confirm and !busy,
            .disabled = busy,
        });
        drawButton(canvas, palette, self.forgetButtonRect(1), "Cancel", .{
            .hovered = self.hover.action == .forget_cancel,
        });
        self.drawStatus(canvas, palette);
    }

    fn renderPairing(self: *const Widget, canvas: *ui.Canvas, palette: ui.Palette) void {
        var title_buf: [bluetooth.name_cap + 16]u8 = undefined;
        const title = std.mem.print(&title_buf, "Pairing {s}", .{self.pairDisplayName()}) catch "Pairing";
        self.drawHeaderTitle(canvas, palette, title, self.layout.margin, self.layout.width - self.layout.margin * 2);
        self.drawDivider(canvas, palette);

        const content_top = self.promptContentTop();
        const line_h = self.layout.line_height;
        const x = self.layout.margin;
        const max_w = self.layout.width - self.layout.margin * 2;
        const prompt = &self.state.prompt;

        if (prompt.kind == .none) {
            drawLine(canvas, x, content_top, line_h, "Waiting for device…", rgba(palette.text));
            drawButton(canvas, palette, self.promptPrimaryRect(), "Cancel", .{
                .hovered = self.hover.action == .pair_cancel,
            });
            self.drawStatus(canvas, palette);
            return;
        }

        switch (prompt.kind) {
            .confirm => {
                var code_buf: [48]u8 = undefined;
                const line = std.mem.print(&code_buf, "Confirm passkey: {s}", .{prompt.code()}) catch "Confirm passkey";
                drawLine(canvas, x, content_top, line_h, line, rgba(palette.text));
                drawLine(canvas, x, content_top + line_h, line_h, "Does this match the code on the device?", rgba(palette.surface2));
            },
            .accept => {
                drawLine(canvas, x, content_top, line_h, "Accept pairing request from this device?", rgba(palette.text));
            },
            .authorize => {
                drawLine(canvas, x, content_top, line_h, "Authorize service:", rgba(palette.text));
                var fit_buf: [bluetooth.prompt_text_cap]u8 = undefined;
                const svc_text = fitText(canvas, prompt.text(), max_w, &fit_buf);
                drawLine(canvas, x, content_top + line_h, line_h, svc_text, rgba(palette.text));
            },
            .display_pin, .display_passkey => {
                var code_buf: [96]u8 = undefined;
                const line = if (prompt.kind == .display_pin)
                    (std.mem.print(&code_buf, "Enter this PIN on the device: {s}", .{prompt.code()}) catch "Enter this PIN on the device")
                else
                    (std.mem.print(&code_buf, "Enter this passkey on the device: {s}", .{prompt.code()}) catch "Enter this passkey on the device");
                var fit_buf: [96]u8 = undefined;
                drawLine(canvas, x, content_top, line_h, fitText(canvas, line, max_w, &fit_buf), rgba(palette.text));
            },
            .pin, .passkey => {
                const label = if (prompt.kind == .pin) "Enter PIN: " else "Enter passkey (0-999999): ";
                const text_h = canvas.measureText(label).height;
                const top_y = content_top + @divTrunc(line_h - text_h, 2);
                canvas.drawTextAt(@floatFromInt(x), @floatFromInt(top_y), label, rgba(palette.text));
                const label_ext = canvas.measureText(label);
                const input_x = x + label_ext.width;
                var stars: [input_cap]u8 = undefined;
                const n = @min(self.input_len, stars.len);
                @memset(stars[0..n], '*');
                const input_text = stars[0..n];
                const input_ext = canvas.measureText(input_text);
                canvas.drawTextAt(@floatFromInt(input_x), @floatFromInt(top_y), input_text, rgba(palette.text));
                const caret_h = @max(@as(i32, 1), text_h - 2);
                canvas.fillRect(input_x + input_ext.width + 1, content_top + @divTrunc(line_h - caret_h, 2), 2, caret_h, palette.accent);
            },
            .none => {},
        }

        const disabled_primary = self.state.response_pending or
            ((prompt.kind == .pin or prompt.kind == .passkey) and self.input_len == 0);
        switch (prompt.kind) {
            .confirm, .accept, .authorize => {
                const label = if (prompt.kind == .authorize) "Authorize" else "Confirm";
                drawButton(canvas, palette, self.promptPrimaryRect(), label, .{
                    .hovered = self.hover.action == .pair_confirm and !disabled_primary,
                    .disabled = disabled_primary,
                });
                drawButton(canvas, palette, self.promptSecondaryRect(), "Cancel", .{
                    .hovered = self.hover.action == .pair_cancel,
                });
            },
            .pin, .passkey => {
                drawButton(canvas, palette, self.promptPrimaryRect(), "Pair", .{
                    .hovered = self.hover.action == .pair_confirm and !disabled_primary,
                    .disabled = disabled_primary,
                });
                drawButton(canvas, palette, self.promptSecondaryRect(), "Cancel", .{
                    .hovered = self.hover.action == .pair_cancel,
                });
            },
            .display_pin, .display_passkey => {
                drawButton(canvas, palette, self.promptPrimaryRect(), "Cancel", .{
                    .hovered = self.hover.action == .pair_cancel,
                });
            },
            .none => {},
        }
        self.drawStatus(canvas, palette);
    }

    fn renderPairFailure(self: *const Widget, canvas: *ui.Canvas, palette: ui.Palette) void {
        var title_buf: [bluetooth.name_cap + 16]u8 = undefined;
        const title = std.mem.print(&title_buf, "Pairing {s}", .{self.pairDisplayName()}) catch "Pairing";
        self.drawHeaderTitle(canvas, palette, title, self.layout.margin, self.layout.width - self.layout.margin * 2);
        self.drawDivider(canvas, palette);

        const content_top = self.promptContentTop();
        const line_h = self.layout.line_height;
        const x = self.layout.margin;
        const max_w = self.layout.width - self.layout.margin * 2;
        if (self.pair_failed_timeout) {
            drawLine(canvas, x, content_top, line_h, "Pairing timed out", rgba(palette.text));
        } else {
            drawLine(canvas, x, content_top, line_h, "Failed to pair", rgba(palette.text));
            var fit_buf: [bluetooth.error_cap]u8 = undefined;
            const err_text = self.pair_failed_error_buf[0..self.pair_failed_error_len];
            drawLine(canvas, x, content_top + line_h, line_h, fitText(canvas, err_text, max_w, &fit_buf), rgba(palette.text));
        }
        drawButton(canvas, palette, self.promptPrimaryRect(), "Back", .{
            .hovered = self.hover.action == .pair_back,
        });
        self.drawStatus(canvas, palette);
    }
};

fn nameLess(a: []const u8, b: []const u8) bool {
    var i: usize = 0;
    while (i < a.len and i < b.len) : (i += 1) {
        const ca = std.ascii.toLower(a[i]);
        const cb = std.ascii.toLower(b[i]);
        if (ca != cb) return ca < cb;
    }
    return a.len < b.len;
}

fn deviceBeforePaired(a: *const bluetooth.Device, b: *const bluetooth.Device) bool {
    if (a.connected != b.connected) return a.connected;
    if (!std.mem.eql(u8, a.name(), b.name())) return nameLess(a.name(), b.name());
    return std.mem.order(u8, a.address(), b.address()) == .lt;
}

fn deviceBeforeScan(a: *const bluetooth.Device, b: *const bluetooth.Device) bool {
    if (a.rssi != null or b.rssi != null) {
        if (a.rssi == null) return false;
        if (b.rssi == null) return true;
        if (a.rssi.? != b.rssi.?) return a.rssi.? > b.rssi.?;
    }
    if (!std.mem.eql(u8, a.name(), b.name())) return nameLess(a.name(), b.name());
    return std.mem.order(u8, a.address(), b.address()) == .lt;
}

// --- tests ------------------------------------------------------------------------

fn testDevice(addr: []const u8, name: []const u8, paired: bool, connected: bool, rssi: ?i32) bluetooth.Device {
    var d: bluetooth.Device = .{};
    const n_addr = @min(addr.len, d.addr_buf.len);
    @memcpy(d.addr_buf[0..n_addr], addr[0..n_addr]);
    d.addr_len = n_addr;
    const n_name = @min(name.len, d.name_buf.len);
    @memcpy(d.name_buf[0..n_name], name[0..n_name]);
    d.name_len = n_name;
    d.paired = paired;
    d.connected = connected;
    d.rssi = rssi;
    return d;
}

test "widget sorting, glyph and hit testing" {
    var w: Widget = .{ .io = std.testing.io, .gpa = std.testing.allocator, .layout = .{} };
    w.state.snapshot = .{ .has_adapter = true, .powered = true, .discoverable = true };
    w.state.snapshot.adapter_id_len = 4;
    @memcpy(w.state.snapshot.adapter_id_buf[0..4], "hci0");
    w.state.snapshot.devices[0] = testDevice("AA:00:00:00:00:03", "Zeta", true, false, -70);
    w.state.snapshot.devices[1] = testDevice("AA:00:00:00:00:02", "alpha", true, true, -40);
    w.state.snapshot.devices[2] = testDevice("AA:00:00:00:00:01", "Beta", true, false, -60);
    w.state.snapshot.devices[3] = testDevice("AA:00:00:00:00:04", "New Device", false, false, null);
    w.state.snapshot.devices[4] = testDevice("AA:00:00:00:00:05", "Strong", false, false, -45);
    w.state.snapshot.devices[5] = testDevice("AA:00:00:00:00:06", "Alpha Phone", false, false, -45);
    w.state.snapshot.count = 6;
    w.state.snapshot.connected_count = 1;
    w.synced = true;
    w.state.revision = 1;

    var order_buf: [bluetooth.max_devices]usize = undefined;
    const paired = w.pairedOrder(&order_buf);
    try std.testing.expectEqual(@as(usize, 3), paired.len);
    try std.testing.expectEqualStrings("alpha", w.state.snapshot.devices[paired[0]].name());
    try std.testing.expectEqualStrings("Beta", w.state.snapshot.devices[paired[1]].name());
    try std.testing.expectEqualStrings("Zeta", w.state.snapshot.devices[paired[2]].name());

    var scan_buf: [bluetooth.max_devices]usize = undefined;
    const scan = w.scanOrder(&scan_buf);
    try std.testing.expectEqual(@as(usize, 3), scan.len);
    try std.testing.expectEqualStrings("Alpha Phone", w.state.snapshot.devices[scan[0]].name());
    try std.testing.expectEqualStrings("Strong", w.state.snapshot.devices[scan[1]].name());
    try std.testing.expectEqualStrings("New Device", w.state.snapshot.devices[scan[2]].name());

    // Header three buttons: right=power, middle=discoverable, left=scan.
    const power_rect = w.headerButtonRect(0);
    try std.testing.expectEqual(HitAction.header_power, w.hitAt(power_rect.x + 5, power_rect.y + 5).action);
    const disc_rect = w.headerButtonRect(1);
    try std.testing.expectEqual(HitAction.header_discoverable, w.hitAt(disc_rect.x + 5, disc_rect.y + 5).action);
    const scan_rect = w.headerButtonRect(2);
    try std.testing.expectEqual(HitAction.header_scan, w.hitAt(scan_rect.x + 5, scan_rect.y + 5).action);

    // Row button and row click.
    const row_btn = w.rowButtonRect(0);
    const hb = w.hitAt(row_btn.x + 5, row_btn.y + 5);
    try std.testing.expectEqual(HitAction.row_action, hb.action);
    try std.testing.expectEqual(paired[0], hb.index);
    const row_y = w.rowsTop() + 5;
    const hr = w.hitAt(w.layout.margin + 100, row_y);
    try std.testing.expectEqual(HitAction.row_open, hr.action);
    try std.testing.expectEqual(paired[0], hr.index);

    // Hover motion/leave.
    try std.testing.expect(w.pointerMotion(row_btn.x + 5, row_btn.y + 5));
    try std.testing.expect(w.isHoveringInteractive());
    try std.testing.expect(!w.pointerMotion(row_btn.x + 5, row_btn.y + 5));
    try std.testing.expect(w.pointerLeave());
    try std.testing.expect(!w.isHoveringInteractive());

    // Wheel scroll only when list exceeds max rows.
    try std.testing.expect(!w.pointerAxis(1));
}

test "widget detail and scan hit testing" {
    var w: Widget = .{ .io = std.testing.io, .gpa = std.testing.allocator, .layout = .{} };
    w.state.snapshot = .{ .has_adapter = true, .powered = true };
    w.state.snapshot.devices[0] = testDevice("D3:A5:4E:38:24:AA", "Keychron B6 Pro", true, true, -48);
    w.state.snapshot.devices[1] = testDevice("94:DB:56:AA:BB:CC", "WF-1000XM5", false, false, -61);
    w.state.snapshot.count = 2;
    w.synced = true;
    w.view = .detail;
    w.setSelected("D3:A5:4E:38:24:AA");

    try std.testing.expectEqual(HitAction.back, w.hitAt(w.layout.margin + 10, w.layout.margin + 5).action);
    try std.testing.expectEqual(HitAction.detail_connect_toggle, w.hitAt(w.detailButtonRect(0).x + 5, w.detailButtonRect(0).y + 5).action);
    try std.testing.expectEqual(HitAction.detail_trust_toggle, w.hitAt(w.detailButtonRect(1).x + 5, w.detailButtonRect(1).y + 5).action);
    try std.testing.expectEqual(HitAction.detail_forget, w.hitAt(w.detailButtonRect(2).x + 5, w.detailButtonRect(2).y + 5).action);

    w.view = .ask_forget;
    try std.testing.expectEqual(HitAction.forget_confirm, w.hitAt(w.forgetButtonRect(0).x + 5, w.forgetButtonRect(0).y + 5).action);
    try std.testing.expectEqual(HitAction.forget_cancel, w.hitAt(w.forgetButtonRect(1).x + 5, w.forgetButtonRect(1).y + 5).action);

    w.view = .scan;
    w.scroll = 0;
    try std.testing.expectEqual(HitAction.back, w.hitAt(w.layout.margin + 10, w.layout.margin + 5).action);
    try std.testing.expectEqual(HitAction.scan_toggle, w.hitAt(w.headerButtonRect(0).x + 5, w.headerButtonRect(0).y + 5).action);
    const btn = w.rowButtonRect(0);
    const sh = w.hitAt(btn.x + 5, btn.y + 5);
    try std.testing.expectEqual(HitAction.scan_pair, sh.action);
    // Row body is not clickable in scan view.
    try std.testing.expectEqual(HitAction.none, w.hitAt(w.layout.margin + 100, w.rowsTop() + 5).action);
}

test "widget header padding and detail content symmetry" {
    const w: Widget = .{ .io = std.testing.io, .gpa = std.testing.allocator, .layout = .{} };
    // Header content region has equal top/bottom padding before the divider.
    const header_content_top = w.layout.margin;
    const header_content_bottom = w.dividerY() - w.layout.margin;
    try std.testing.expectEqual(w.layout.margin, header_content_top);
    try std.testing.expectEqual(header_content_top + title_height, header_content_bottom);
    try std.testing.expectEqual(w.layout.margin, w.dividerY() - (w.layout.margin + title_height));
    try std.testing.expectEqual(45, w.rowsTop());
    // Detail content sits below the rows start with a small top pad.
    try std.testing.expectEqual(w.rowsTop() + content_pad_top, w.contentTop());
    try std.testing.expectEqual(w.contentTop() + w.layout.line_height * 4 + 20, w.detailButtonsY());
    try std.testing.expectEqual(w.contentTop() + w.layout.line_height + 20, w.forgetButtonsY());
    // Popup height includes the header bottom pad, rows, status line and bottom margin.
    try std.testing.expectEqual(w.rowsTop() + w.viewportHeight() + w.layout.status_height + w.layout.margin, w.size().height);
}

test "widget key input: digits, backspace, enter and Esc" {
    var w: Widget = .{ .io = std.testing.io, .gpa = std.testing.allocator, .layout = .{} };
    w.synced = true;
    w.state.snapshot = .{ .has_adapter = true, .powered = true };
    w.state.pair_state = .pairing;
    w.state.prompt = .{ .kind = .pin };
    w.pairing_active = true;
    try std.testing.expect(w.showPairing());
    // Non-digits ignored.
    try std.testing.expect(!w.key(30, "a").changed);
    try std.testing.expect(w.key(30, "1").changed);
    try std.testing.expect(w.key(30, "2").changed);
    try std.testing.expectEqualStrings("12", w.input_buf[0..w.input_len]);
    try std.testing.expect(w.key(key_backspace, "").changed);
    try std.testing.expectEqualStrings("1", w.input_buf[0..w.input_len]);
    // Enter with digits submits (service null -> still clears input).
    try std.testing.expect(w.key(key_enter, "").changed);
    try std.testing.expectEqual(@as(usize, 0), w.input_len);

    // Esc in normal paired view closes; in scan view it goes back.
    w.state.prompt = .{ .kind = .none };
    w.state.pair_state = .idle;
    w.pairing_active = false;
    w.view = .paired;
    try std.testing.expect(w.key(key_esc, "").close);
    w.view = .scan;
    try std.testing.expect(w.key(key_esc, "").changed);
    try std.testing.expectEqual(View.paired, w.view);

    // Prompt confirmation (no input): buttons are hit-testable, Esc cancels.
    w.state.prompt = .{ .kind = .confirm, .code_len = 6 };
    @memcpy(w.state.prompt.code_buf[0..6], "123456");
    w.state.pair_state = .pairing;
    w.pairing_active = true;
    try std.testing.expectEqual(HitAction.pair_confirm, w.hitAt(w.promptPrimaryRect().x + 5, w.promptPrimaryRect().y + 5).action);
    try std.testing.expectEqual(HitAction.pair_cancel, w.hitAt(w.promptSecondaryRect().x + 5, w.promptSecondaryRect().y + 5).action);
    try std.testing.expect(w.key(key_esc, "").changed);
    try std.testing.expect(!w.pairing_active);
}
