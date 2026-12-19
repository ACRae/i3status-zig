//! Native Wi-Fi widget: NetworkManager list with auto refresh, keyboard/mouse
//! selection, type-to-filter and inline masked password input.

const std = @import("std");
const Io = std.Io;
const config = @import("../config.zig");
const ui = @import("../popup/ui.zig");

const max_networks: usize = 64;
const ssid_cap: usize = 96;
const security_cap: usize = 48;
const filter_cap: usize = 128;
const password_cap: usize = 128;
const status_cap: usize = 256;

const key_esc: u32 = 1;
const key_backspace: u32 = 14;
const key_enter: u32 = 28;
const key_up: u32 = 103;
const key_down: u32 = 108;

pub const KeyOutcome = struct {
    changed: bool = false,
    close: bool = false,
};

const Network = struct {
    in_use: bool = false,
    ssid_buf: [ssid_cap]u8 = undefined,
    ssid_len: usize = 0,
    signal: u8 = 0,
    security_buf: [security_cap]u8 = undefined,
    security_len: usize = 0,

    fn ssid(self: *const Network) []const u8 {
        return self.ssid_buf[0..self.ssid_len];
    }
    fn security(self: *const Network) []const u8 {
        return self.security_buf[0..self.security_len];
    }
    fn isOpen(self: *const Network) bool {
        return self.security_len == 0;
    }
};

const JobKind = enum { rescan, list, connect };
const JobResult = enum { ok, need_password, failed };

const Job = struct {
    io: Io,
    gpa: std.mem.Allocator,
    kind: JobKind,
    ssid_buf: [ssid_cap]u8 = undefined,
    ssid_len: usize = 0,
    password_buf: [password_cap]u8 = undefined,
    password_len: usize = 0,
    check_saved: bool = false,
    out_buf: [16384]u8 = undefined,
    out_len: usize = 0,
    err_buf: [256]u8 = undefined,
    err_len: usize = 0,
    result: JobResult = .failed,
    done: std.atomic.Value(bool) = .init(false),

    fn ssid(self: *const Job) []const u8 {
        return self.ssid_buf[0..self.ssid_len];
    }
    fn password(self: *const Job) []const u8 {
        return self.password_buf[0..self.password_len];
    }
    fn errorText(self: *const Job) []const u8 {
        return self.err_buf[0..self.err_len];
    }
    fn setError(self: *Job, text: []const u8) void {
        var trimmed = std.mem.trim(u8, text, " \t\r\n");
        if (trimmed.len == 0) trimmed = "Connection failed";
        // Keep only the first line.
        if (std.mem.findScalar(u8, trimmed, '\n')) |idx| trimmed = std.mem.trimEnd(u8, trimmed[0..idx], " \t\r");
        const n = @min(trimmed.len, self.err_buf.len);
        @memcpy(self.err_buf[0..n], trimmed[0..n]);
        self.err_len = n;
    }
};

fn jobCommand(job: *Job, argv: []const []const u8, timeout_ms: i64, dest: []u8, dest_len: *usize) bool {
    const res = std.process.run(job.gpa, job.io, .{
        .argv = argv,
        .stdout_limit = .limited(16384),
        .stderr_limit = .limited(2048),
        .timeout = .{ .duration = .{ .raw = Io.Duration.fromMilliseconds(timeout_ms), .clock = .awake } },
    }) catch |err| {
        job.setError(@errorName(err));
        return false;
    };
    defer job.gpa.free(res.stdout);
    defer job.gpa.free(res.stderr);
    if (!res.term.success()) {
        const src = if (res.stderr.len > 0) res.stderr else res.stdout;
        job.setError(src);
        return false;
    }
    const n = @min(res.stdout.len, dest.len);
    @memcpy(dest[0..n], res.stdout[0..n]);
    dest_len.* = n;
    return true;
}

fn hasLine(text: []const u8, needle: []const u8) bool {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (std.mem.eql(u8, line, needle)) return true;
    }
    return false;
}

fn jobThread(job: *Job) void {
    defer job.done.store(true, .release);
    switch (job.kind) {
        .rescan => {
            var dummy: [64]u8 = undefined;
            var dummy_len: usize = 0;
            const ok = jobCommand(job, &.{ "nmcli", "device", "wifi", "rescan" }, 2000, &dummy, &dummy_len);
            job.result = if (ok) .ok else .failed;
        },
        .list => {
            var out_len: usize = 0;
            const ok = jobCommand(job, &.{
                "nmcli", "-t", "-f", "IN-USE,SSID,SIGNAL,SECURITY", "device", "wifi", "list", "--rescan", "no",
            }, 1500, &job.out_buf, &out_len);
            job.out_len = out_len;
            job.result = if (ok) .ok else .failed;
        },
        .connect => {
            const ssid = job.ssid();
            if (job.check_saved) {
                var prof_buf: [4096]u8 = undefined;
                var prof_len: usize = 0;
                var saved = false;
                if (jobCommand(job, &.{ "nmcli", "-t", "-f", "NAME", "connection", "show" }, 1200, &prof_buf, &prof_len)) {
                    saved = hasLine(prof_buf[0..prof_len], ssid);
                }
                if (saved) {
                    var out_len: usize = 0;
                    if (jobCommand(job, &.{ "nmcli", "connection", "up", "id", ssid }, 10000, &job.out_buf, &out_len)) {
                        job.out_len = out_len;
                        job.result = .ok;
                        return;
                    }
                }
                job.result = .need_password;
                return;
            }
            var out_len: usize = 0;
            const ok = if (job.password_len > 0)
                jobCommand(job, &.{ "nmcli", "device", "wifi", "connect", ssid, "password", job.password() }, 10000, &job.out_buf, &out_len)
            else
                jobCommand(job, &.{ "nmcli", "device", "wifi", "connect", ssid }, 10000, &job.out_buf, &out_len);
            job.out_len = out_len;
            job.result = if (ok) .ok else .failed;
        },
    }
}

fn splitNmcliLine(line: []const u8, fields: *[4][]const u8) usize {
    var count: usize = 0;
    var start: usize = 0;
    var i: usize = 0;
    while (i < line.len) : (i += 1) {
        if (line[i] == '\\' and i + 1 < line.len) {
            i += 1;
            continue;
        }
        if (line[i] == ':') {
            if (count < fields.len) {
                fields[count] = line[start..i];
                count += 1;
            }
            start = i + 1;
        }
    }
    if (count < fields.len) {
        fields[count] = line[start..];
        count += 1;
    }
    return count;
}

fn unescapeNmcli(src: []const u8, dst: []u8) []const u8 {
    var n: usize = 0;
    var i: usize = 0;
    while (i < src.len and n < dst.len) : (i += 1) {
        if (src[i] == '\\' and i + 1 < src.len) i += 1;
        dst[n] = src[i];
        n += 1;
    }
    return dst[0..n];
}

fn parseNetworkList(text: []const u8, out: *[max_networks]Network) usize {
    var count: usize = 0;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0) continue;
        var fields: [4][]const u8 = @splat("");
        if (splitNmcliLine(line, &fields) < 4) continue;
        const in_use = std.mem.eql(u8, fields[0], "*");
        var ssid_buf: [ssid_cap]u8 = undefined;
        const ssid = unescapeNmcli(fields[1], &ssid_buf);
        if (ssid.len == 0 or std.mem.eql(u8, ssid, "--")) continue;
        const signal = std.fmt.parseInt(u8, fields[2], 10) catch 0;
        var sec_buf: [security_cap]u8 = undefined;
        var security = unescapeNmcli(fields[3], &sec_buf);
        if (std.mem.eql(u8, security, "--")) security = "";

        var found: ?usize = null;
        var i: usize = 0;
        while (i < count) : (i += 1) {
            if (std.mem.eql(u8, out[i].ssid(), ssid)) {
                found = i;
                break;
            }
        }
        if (found) |idx| {
            if (in_use or signal > out[idx].signal) {
                out[idx].in_use = out[idx].in_use or in_use;
                if (signal > out[idx].signal) out[idx].signal = signal;
            }
        } else if (count < max_networks) {
            var net: Network = .{ .in_use = in_use, .signal = signal };
            const sn = @min(ssid.len, net.ssid_buf.len);
            @memcpy(net.ssid_buf[0..sn], ssid[0..sn]);
            net.ssid_len = sn;
            const scn = @min(security.len, net.security_buf.len);
            @memcpy(net.security_buf[0..scn], security[0..scn]);
            net.security_len = scn;
            out[count] = net;
            count += 1;
        }
    }
    // Sort by signal descending.
    var i: usize = 1;
    while (i < count) : (i += 1) {
        const key = out[i];
        var j = i;
        while (j > 0 and out[j - 1].signal < key.signal) : (j -= 1) {
            out[j] = out[j - 1];
        }
        out[j] = key;
    }
    return count;
}

pub const Widget = struct {
    io: Io,
    gpa: std.mem.Allocator,
    layout: config.WifiConfig = .{},

    networks: [max_networks]Network = undefined,
    count: usize = 0,

    filter_buf: [filter_cap]u8 = undefined,
    filter_len: usize = 0,
    selected: usize = 0,
    scroll: usize = 0,
    hover_pos: ?usize = null,

    password_mode: bool = false,
    password_ssid_buf: [ssid_cap]u8 = undefined,
    password_ssid_len: usize = 0,
    password_buf: [password_cap]u8 = undefined,
    password_len: usize = 0,

    status_buf: [status_cap]u8 = undefined,
    status_len: usize = 0,
    scanning: bool = false,

    job: ?*Job = null,
    thread: ?std.Thread = null,
    last_list_ms: i64 = -1,
    last_rescan_ms: i64 = -1,

    pending_connect: bool = false,
    pending_ssid_buf: [ssid_cap]u8 = undefined,
    pending_ssid_len: usize = 0,
    pending_password_buf: [password_cap]u8 = undefined,
    pending_password_len: usize = 0,
    pending_check_saved: bool = false,

    pub fn init(io: Io, gpa: std.mem.Allocator, layout: *const config.WifiConfig) Widget {
        return .{
            .io = io,
            .gpa = gpa,
            .layout = layout.*,
            .scanning = true,
        };
    }

    pub fn deinit(self: *Widget) void {
        if (self.job != null) {
            if (self.thread) |t| t.join();
            self.thread = null;
            if (self.job) |job| self.gpa.destroy(job);
            self.job = null;
        }
    }

    pub fn size(self: *const Widget) struct { width: i32, height: i32 } {
        const rows_h = @as(i32, @intCast(self.layout.max_rows)) * self.layout.row_height;
        return .{
            .width = self.layout.width,
            .height = self.layout.margin * 2 + self.layout.row_height * 2 + rows_h,
        };
    }

    fn setStatus(self: *Widget, text: []const u8) void {
        const n = @min(text.len, self.status_buf.len);
        @memcpy(self.status_buf[0..n], text[0..n]);
        self.status_len = n;
    }

    fn setStatusFmt(self: *Widget, comptime fmt: []const u8, args: anytype) void {
        const s = std.mem.print(&self.status_buf, fmt, args) catch return;
        self.status_len = s.len;
    }

    fn clearStatus(self: *Widget) void {
        self.status_len = 0;
    }

    fn filter(self: *const Widget) []const u8 {
        return self.filter_buf[0..self.filter_len];
    }

    fn passwordSsid(self: *const Widget) []const u8 {
        return self.password_ssid_buf[0..self.password_ssid_len];
    }

    fn matchesFilter(self: *const Widget, ssid: []const u8) bool {
        if (self.filter_len == 0) return true;
        const f = self.filter();
        if (ssid.len < f.len) return false;
        var i: usize = 0;
        while (i + f.len <= ssid.len) : (i += 1) {
            var ok = true;
            for (f, 0..) |fc, j| {
                if (std.ascii.toLower(ssid[i + j]) != std.ascii.toLower(fc)) {
                    ok = false;
                    break;
                }
            }
            if (ok) return true;
        }
        return false;
    }

    fn visibleCount(self: *const Widget) usize {
        var n: usize = 0;
        var i: usize = 0;
        while (i < self.count) : (i += 1) {
            if (self.matchesFilter(self.networks[i].ssid())) n += 1;
        }
        return n;
    }

    fn visibleNetwork(self: *const Widget, visible_pos: usize) ?usize {
        var n: usize = 0;
        var i: usize = 0;
        while (i < self.count) : (i += 1) {
            if (!self.matchesFilter(self.networks[i].ssid())) continue;
            if (n == visible_pos) return i;
            n += 1;
        }
        return null;
    }

    fn selectedNetworkIndex(self: *const Widget) ?usize {
        return self.visibleNetwork(self.selected);
    }

    fn ensureScroll(self: *Widget) void {
        const visible = self.visibleCount();
        const max_rows: usize = @intCast(self.layout.max_rows);
        if (visible == 0) {
            self.selected = 0;
            self.scroll = 0;
            return;
        }
        if (self.selected >= visible) self.selected = visible - 1;
        if (self.selected < self.scroll) self.scroll = self.selected;
        if (self.selected >= self.scroll + max_rows) self.scroll = self.selected - max_rows + 1;
        if (self.scroll > 0 and self.scroll + max_rows > visible) {
            self.scroll = if (visible > max_rows) visible - max_rows else 0;
        }
    }

    fn startJob(self: *Widget, kind: JobKind, ssid: []const u8, password: []const u8, check_saved: bool) void {
        if (self.job != null) return;
        const job = self.gpa.create(Job) catch return;
        job.* = .{
            .io = self.io,
            .gpa = self.gpa,
            .kind = kind,
            .check_saved = check_saved,
        };
        const sn = @min(ssid.len, job.ssid_buf.len);
        @memcpy(job.ssid_buf[0..sn], ssid[0..sn]);
        job.ssid_len = sn;
        const pn = @min(password.len, job.password_buf.len);
        @memcpy(job.password_buf[0..pn], password[0..pn]);
        job.password_len = pn;
        const thread = std.Thread.spawn(.{ .stack_size = 1 << 20 }, jobThread, .{job}) catch {
            self.gpa.destroy(job);
            return;
        };
        self.job = job;
        self.thread = thread;
    }

    fn applyNetworkList(self: *Widget, text: []const u8) void {
        var selected_ssid_buf: [ssid_cap]u8 = undefined;
        var selected_ssid_len: usize = 0;
        if (self.selectedNetworkIndex()) |idx| {
            const ssid = self.networks[idx].ssid();
            selected_ssid_len = @min(ssid.len, selected_ssid_buf.len);
            @memcpy(selected_ssid_buf[0..selected_ssid_len], ssid[0..selected_ssid_len]);
        }

        var new_list: [max_networks]Network = undefined;
        const new_count = parseNetworkList(text, &new_list);
        self.networks = new_list;
        self.count = new_count;

        var found_pos: ?usize = null;
        if (selected_ssid_len > 0) {
            const target = selected_ssid_buf[0..selected_ssid_len];
            var vis: usize = 0;
            var i: usize = 0;
            while (i < self.count) : (i += 1) {
                if (!self.matchesFilter(self.networks[i].ssid())) continue;
                if (std.mem.eql(u8, self.networks[i].ssid(), target)) {
                    found_pos = vis;
                    break;
                }
                vis += 1;
            }
        }
        if (found_pos) |pos| self.selected = pos;
        self.ensureScroll();
    }

    fn requestConnect(self: *Widget, ssid: []const u8, password: []const u8, check_saved: bool) void {
        if (self.job) |job| {
            if (job.kind == .connect) return;
            const sn = @min(ssid.len, self.pending_ssid_buf.len);
            @memcpy(self.pending_ssid_buf[0..sn], ssid[0..sn]);
            self.pending_ssid_len = sn;
            const pn = @min(password.len, self.pending_password_buf.len);
            @memcpy(self.pending_password_buf[0..pn], password[0..pn]);
            self.pending_password_len = pn;
            self.pending_check_saved = check_saved;
            self.pending_connect = true;
            return;
        }
        self.startJob(.connect, ssid, password, check_saved);
    }

    fn activateNetwork(self: *Widget, idx: usize) void {
        if (self.job) |job| {
            if (job.kind == .connect) return;
        }
        const net = &self.networks[idx];
        if (net.in_use) {
            self.setStatusFmt("Already connected to {s}", .{net.ssid()});
            return;
        }
        self.clearStatus();
        self.setStatusFmt("Connecting to {s}…", .{net.ssid()});
        if (net.isOpen()) {
            self.requestConnect(net.ssid(), "", false);
        } else {
            self.requestConnect(net.ssid(), "", true);
        }
    }

    fn activateSelected(self: *Widget) void {
        const idx = self.selectedNetworkIndex() orelse return;
        self.activateNetwork(idx);
    }

    fn submitPassword(self: *Widget) void {
        if (self.password_len == 0) return;
        if (self.job) |job| {
            if (job.kind == .connect) return;
        }
        self.setStatusFmt("Connecting to {s}…", .{self.passwordSsid()});
        self.requestConnect(self.passwordSsid(), self.password_buf[0..self.password_len], false);
    }

    fn appendText(buf: []u8, len: *usize, text: []const u8) bool {
        if (text.len == 0) return false;
        for (text) |ch| {
            if (ch < 0x20 or ch == 0x7f) return false;
        }
        if (len.* + text.len > buf.len) return false;
        @memcpy(buf[len.* .. len.* + text.len], text);
        len.* += text.len;
        return true;
    }

    fn removeLastCodepoint(buf: []u8, len: *usize) bool {
        if (len.* == 0) return false;
        var n = len.*;
        n -= 1;
        while (n > 0 and (buf[n] & 0xC0) == 0x80) n -= 1;
        len.* = n;
        return true;
    }

    fn moveSelection(self: *Widget, delta: i32) void {
        const visible = self.visibleCount();
        if (visible == 0) return;
        if (delta < 0) {
            if (self.selected > 0) self.selected -= 1;
        } else {
            if (self.selected + 1 < visible) self.selected += 1;
        }
        self.ensureScroll();
    }

    pub fn key(self: *Widget, raw_key: u32, text: []const u8) KeyOutcome {
        if (self.job != null) {
            if (self.job.?.kind == .connect) return .{};
        }
        if (raw_key == key_esc) {
            if (self.password_mode) {
                self.password_mode = false;
                self.password_len = 0;
                self.clearStatus();
                return .{ .changed = true };
            }
            return .{ .close = true };
        }

        if (self.password_mode) {
            if (raw_key == key_enter) {
                self.submitPassword();
                return .{ .changed = true };
            }
            if (raw_key == key_backspace) {
                if (removeLastCodepoint(&self.password_buf, &self.password_len)) return .{ .changed = true };
                return .{};
            }
            if (appendText(&self.password_buf, &self.password_len, text)) return .{ .changed = true };
            return .{};
        }

        if (raw_key == key_enter) {
            self.activateSelected();
            return .{ .changed = true };
        }
        if (raw_key == key_backspace) {
            if (removeLastCodepoint(&self.filter_buf, &self.filter_len)) {
                self.selected = 0;
                self.ensureScroll();
                return .{ .changed = true };
            }
            return .{};
        }
        if (raw_key == key_up) {
            self.moveSelection(-1);
            return .{ .changed = true };
        }
        if (raw_key == key_down) {
            self.moveSelection(1);
            return .{ .changed = true };
        }
        if (appendText(&self.filter_buf, &self.filter_len, text)) {
            self.selected = 0;
            self.ensureScroll();
            return .{ .changed = true };
        }
        return .{};
    }

    fn rowAt(self: *const Widget, px: i32, py: i32) ?usize {
        if (px < self.layout.margin or px >= self.layout.width - self.layout.margin) return null;
        const rows_y = self.layout.margin + self.layout.row_height * 2;
        const row_area_h = @as(i32, @intCast(self.layout.max_rows)) * self.layout.row_height;
        if (py < rows_y or py >= rows_y + row_area_h) return null;
        const row: usize = @intCast(@divTrunc(py - rows_y, self.layout.row_height));
        const pos = self.scroll + row;
        if (pos >= self.visibleCount()) return null;
        return pos;
    }

    pub fn isHoveringInteractive(self: *const Widget) bool {
        if (self.hover_pos) |pos| return pos < self.visibleCount();
        return false;
    }

    pub fn pointerMotion(self: *Widget, px: i32, py: i32) bool {
        const pos = self.rowAt(px, py);
        if (pos == self.hover_pos) return false;
        self.hover_pos = pos;
        return true;
    }

    pub fn pointerLeave(self: *Widget) bool {
        if (self.hover_pos == null) return false;
        self.hover_pos = null;
        return true;
    }

    pub fn pointerPress(self: *Widget, px: i32, py: i32) bool {
        const pos = self.rowAt(px, py) orelse return false;
        self.selected = pos;
        self.ensureScroll();
        self.activateSelected();
        return true;
    }

    pub fn tick(self: *Widget, now_ms: i64) bool {
        var changed = false;
        if (self.job) |job| {
            if (!job.done.load(.acquire)) return false;
            if (self.thread) |t| t.join();
            self.thread = null;
            self.job = null;
            defer self.gpa.destroy(job);

            switch (job.kind) {
                .rescan => {
                    if (job.result == .failed) {
                        self.scanning = false;
                        changed = true;
                    }
                },
                .list => {
                    self.scanning = false;
                    if (job.result == .ok) {
                        self.applyNetworkList(job.out_buf[0..job.out_len]);
                    } else if (self.count == 0) {
                        self.setStatus(job.errorText());
                    }
                    changed = true;
                },
                .connect => {
                    if (job.result == .ok) {
                        self.password_mode = false;
                        self.password_len = 0;
                        self.setStatusFmt("Connected to {s}", .{job.ssid()});
                        self.last_list_ms = -1;
                        self.last_rescan_ms = -1;
                    } else if (job.result == .need_password) {
                        self.password_mode = true;
                        self.password_len = 0;
                        const sn = @min(job.ssid().len, self.password_ssid_buf.len);
                        @memcpy(self.password_ssid_buf[0..sn], job.ssid()[0..sn]);
                        self.password_ssid_len = sn;
                        self.clearStatus();
                    } else {
                        self.setStatus(job.errorText());
                    }
                    changed = true;
                },
            }
        }

        if (self.job == null and self.pending_connect) {
            self.pending_connect = false;
            self.startJob(
                .connect,
                self.pending_ssid_buf[0..self.pending_ssid_len],
                self.pending_password_buf[0..self.pending_password_len],
                self.pending_check_saved,
            );
            self.pending_ssid_len = 0;
            self.pending_password_len = 0;
            changed = true;
        }

        if (self.job == null) {
            const rescan_due = self.last_rescan_ms < 0 or now_ms - self.last_rescan_ms >= self.layout.rescan_interval_ms;
            const list_due = self.last_list_ms < 0 or now_ms - self.last_list_ms >= self.layout.refresh_interval_ms;
            if (rescan_due) {
                self.last_rescan_ms = now_ms;
                self.scanning = true;
                self.startJob(.rescan, "", "", false);
                changed = true;
            } else if (list_due) {
                self.last_list_ms = now_ms;
                self.startJob(.list, "", "", false);
                changed = true;
            }
        }
        return changed;
    }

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

    pub fn render(self: *const Widget, canvas: *ui.Canvas, palette: ui.Palette) void {
        const layout = &self.layout;
        const widget_size = self.size();
        const text_color = rgba(palette.text);
        const dim_color = rgba(palette.surface2);
        const accent = rgba(palette.accent);

        canvas.fill(palette.base);
        canvas.frameRect(.{ .x = 0, .y = 0, .w = widget_size.width, .h = widget_size.height }, palette.surface2);

        var prompt_buf: [ssid_cap + 32]u8 = undefined;
        const prompt = if (self.password_mode)
            (std.mem.print(&prompt_buf, "Password for {s} > ", .{self.passwordSsid()}) catch "Password > ")
        else
            layout.prompt;
        const prompt_ext = canvas.measureText(prompt);
        const input_y = layout.margin + @divTrunc(layout.row_height - prompt_ext.height, 2);
        canvas.drawTextAt(@floatFromInt(layout.margin), @floatFromInt(input_y), prompt, text_color);

        var input_buf: [filter_cap]u8 = undefined;
        var input_slice: []const u8 = "";
        if (self.password_mode) {
            const n = @min(self.password_len, input_buf.len);
            @memset(input_buf[0..n], '*');
            input_slice = input_buf[0..n];
        } else {
            input_slice = self.filter();
        }
        const input_x = layout.margin + prompt_ext.width;
        const input_ext = canvas.measureText(input_slice);
        canvas.drawTextAt(@floatFromInt(input_x), @floatFromInt(input_y), input_slice, text_color);
        canvas.fillRect(input_x + input_ext.width + 1, layout.margin + 3, 2, @max(1, layout.row_height - 6), palette.accent);

        const status_y = layout.margin + layout.row_height + 2;
        if (self.status_len > 0) {
            canvas.drawTextAt(@floatFromInt(layout.margin), @floatFromInt(status_y), self.status_buf[0..self.status_len], text_color);
        } else if (self.scanning) {
            canvas.drawTextAt(@floatFromInt(layout.margin), @floatFromInt(status_y), layout.scanning_label, dim_color);
        }

        const rows_y0 = layout.margin + layout.row_height * 2;
        const visible = self.visibleCount();
        if (visible == 0) {
            canvas.drawTextAt(@floatFromInt(layout.margin), @floatFromInt(rows_y0 + 2), if (self.scanning) "Scanning…" else "No networks", dim_color);
            return;
        }

        const marker_text = "●";
        const marker_w = canvas.measureText(marker_text).width;
        var max_signal_w: i32 = canvas.measureText("100%").width;
        var max_security_w: i32 = canvas.measureText("open").width;
        var i: usize = 0;
        while (i < self.count) : (i += 1) {
            const net = &self.networks[i];
            var sig_buf: [16]u8 = undefined;
            const sig = std.mem.print(&sig_buf, "{d}%", .{net.signal}) catch "";
            const sw = canvas.measureText(sig).width;
            if (sw > max_signal_w) max_signal_w = sw;
            const sec = if (net.isOpen()) "open" else net.security();
            const secw = canvas.measureText(sec).width;
            if (secw > max_security_w) max_security_w = secw;
        }

        const gap: i32 = 10;
        const security_x = layout.width - layout.margin - max_security_w;
        const signal_x = security_x - gap - max_signal_w;
        const ssid_x = layout.margin + marker_w + 8;
        const ssid_max_w = signal_x - 8 - ssid_x;

        const max_rows: usize = @intCast(layout.max_rows);
        var row: usize = 0;
        while (row < max_rows) : (row += 1) {
            const pos = self.scroll + row;
            const idx = self.visibleNetwork(pos) orelse break;
            const net = &self.networks[idx];
            const row_y = rows_y0 + @as(i32, @intCast(row)) * layout.row_height;
            if (pos == self.selected) {
                canvas.fillRect(layout.margin, row_y, layout.width - layout.margin * 2, layout.row_height, palette.surface1);
            } else if (self.hover_pos != null and self.hover_pos.? == pos) {
                canvas.fillRect(layout.margin, row_y, layout.width - layout.margin * 2, layout.row_height, palette.surface0);
            }
            const base_y = row_y + 2;
            if (net.in_use) canvas.drawTextAt(@floatFromInt(layout.margin), @floatFromInt(base_y), marker_text, accent);

            var fit_buf: [ssid_cap + 4]u8 = undefined;
            const ssid_text = fitText(canvas, net.ssid(), ssid_max_w, &fit_buf);
            canvas.drawTextAt(@floatFromInt(ssid_x), @floatFromInt(base_y), ssid_text, text_color);

            var sig_buf: [16]u8 = undefined;
            const sig = std.mem.print(&sig_buf, "{d}%", .{net.signal}) catch "";
            const sw = canvas.measureText(sig).width;
            canvas.drawTextAt(@floatFromInt(signal_x + max_signal_w - sw), @floatFromInt(base_y), sig, text_color);

            const sec = if (net.isOpen()) "open" else net.security();
            canvas.drawTextAt(@floatFromInt(security_x), @floatFromInt(base_y), sec, dim_color);
        }
    }
};

test "network list parsing, dedupe, sorting and escaped colons" {
    const sample =
        " :UZO-61D9F0-EXT2G:80:WPA1 WPA2\n" ++
        "*:UZO-61D9F0-EXT5G:60:WPA1 WPA2\n" ++
        " :My\\:AP:90:WPA2\n" ++
        " :UZO-61D9F0-EXT2G:40:WPA1 WPA2\n" ++
        " :--:10:\n" ++
        " :OpenNet:30:\n";
    var list: [max_networks]Network = undefined;
    const n = parseNetworkList(sample, &list);
    try std.testing.expectEqual(@as(usize, 4), n);
    try std.testing.expectEqualStrings("My:AP", list[0].ssid());
    try std.testing.expectEqual(@as(u8, 90), list[0].signal);
    try std.testing.expectEqualStrings("UZO-61D9F0-EXT2G", list[1].ssid());
    try std.testing.expectEqual(@as(u8, 80), list[1].signal);
    try std.testing.expectEqualStrings("UZO-61D9F0-EXT5G", list[2].ssid());
    try std.testing.expect(list[2].in_use);
    try std.testing.expectEqualStrings("WPA1 WPA2", list[2].security());
    try std.testing.expectEqualStrings("OpenNet", list[3].ssid());
    try std.testing.expect(list[3].isOpen());
}

test "wifi key input: filter, arrows, Esc and password mode" {
    const gpa = std.testing.allocator;
    var w = Widget{ .io = std.testing.io, .gpa = gpa };
    try std.testing.expect(w.key(30, "u").changed);
    try std.testing.expectEqualStrings("u", w.filter());
    try std.testing.expect(w.key(key_backspace, "").changed);
    try std.testing.expectEqual(@as(usize, 0), w.filter_len);
    try std.testing.expect(w.key(key_esc, "").close);

    w.password_mode = true;
    w.password_ssid_len = "Net".len;
    @memcpy(w.password_ssid_buf[0..3], "Net");
    try std.testing.expect(w.key(30, "p").changed);
    try std.testing.expectEqual(@as(usize, 1), w.password_len);
    try std.testing.expect(!w.key(key_esc, "").close);
    try std.testing.expect(!w.password_mode);
}

test "wifi widget hover row hit testing" {
    var w: Widget = .{ .io = std.testing.io, .gpa = std.testing.allocator, .layout = .{} };
    var net: Network = .{};
    const ssid = "TestNet";
    @memcpy(net.ssid_buf[0..ssid.len], ssid);
    net.ssid_len = ssid.len;
    w.networks[0] = net;
    w.count = 1;
    const x = w.layout.margin + 5;
    const y = w.layout.margin + w.layout.row_height * 2 + 5;
    try std.testing.expect(w.pointerMotion(x, y));
    try std.testing.expectEqual(@as(?usize, 0), w.hover_pos);
    try std.testing.expect(!w.pointerMotion(x + 1, y + 1));
    try std.testing.expect(w.pointerMotion(x, 0));
    try std.testing.expectEqual(@as(?usize, null), w.hover_pos);
    try std.testing.expect(w.pointerMotion(x, y));
    try std.testing.expect(w.pointerLeave());
    try std.testing.expectEqual(@as(?usize, null), w.hover_pos);
}
