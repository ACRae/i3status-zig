//! Bluetooth backend: BlueZ JSON snapshot parsing, persistent bluetoothctl
//! pairing agent, discovery child, actions, and desktop notifications.
//! The service lives for the daemon lifetime; the popup widget is UI-only.

const std = @import("std");
const Io = std.Io;
const config = @import("config.zig");

pub const glyph_off = "\u{f00b2}"; // bluetooth off
pub const glyph_on = "\u{f00af}"; // bluetooth on
pub const glyph_connected = "\u{f00b1}"; // connected devices

pub const max_devices: usize = 24;
pub const addr_cap: usize = 18;
pub const name_cap: usize = 96;
pub const icon_cap: usize = 32;
pub const status_cap: usize = 256;
pub const error_cap: usize = 160;
pub const prompt_code_cap: usize = 16;
pub const prompt_text_cap: usize = 96;

const adapter_id_cap: usize = 16;
const adapter_name_cap: usize = 64;
const agent_buf_cap: usize = 2048;
const action_addr_cap: usize = addr_cap;
const action_name_cap: usize = name_cap;

fn copyInto(buf: []u8, len: *usize, text: []const u8) void {
    const n = @min(text.len, buf.len);
    @memcpy(buf[0..n], text[0..n]);
    len.* = n;
}

fn copyTrimmed(buf: []u8, len: *usize, text: []const u8) void {
    copyInto(buf, len, std.mem.trim(u8, text, " \t\r\n"));
}

pub const Device = struct {
    addr_buf: [addr_cap]u8 = @splat(0),
    addr_len: usize = 0,
    name_buf: [name_cap]u8 = @splat(0),
    name_len: usize = 0,
    icon_buf: [icon_cap]u8 = @splat(0),
    icon_len: usize = 0,
    battery: ?u8 = null,
    rssi: ?i32 = null,
    paired: bool = false,
    bonded: bool = false,
    trusted: bool = false,
    connected: bool = false,

    pub fn address(self: *const Device) []const u8 {
        return self.addr_buf[0..self.addr_len];
    }
    pub fn name(self: *const Device) []const u8 {
        return self.name_buf[0..self.name_len];
    }
    pub fn icon(self: *const Device) []const u8 {
        return self.icon_buf[0..self.icon_len];
    }
};

pub const Snapshot = struct {
    has_adapter: bool = false,
    powered: bool = false,
    discovering: bool = false,
    discoverable: bool = false,
    adapter_id_buf: [adapter_id_cap]u8 = @splat(0),
    adapter_id_len: usize = 0,
    adapter_name_buf: [adapter_name_cap]u8 = @splat(0),
    adapter_name_len: usize = 0,
    adapter_addr_buf: [addr_cap]u8 = @splat(0),
    adapter_addr_len: usize = 0,
    devices: [max_devices]Device = @splat(.{}),
    count: usize = 0,
    connected_count: usize = 0,

    pub fn adapterId(self: *const Snapshot) []const u8 {
        return self.adapter_id_buf[0..self.adapter_id_len];
    }
    pub fn adapterName(self: *const Snapshot) []const u8 {
        return self.adapter_name_buf[0..self.adapter_name_len];
    }
    pub fn adapterAddress(self: *const Snapshot) []const u8 {
        return self.adapter_addr_buf[0..self.adapter_addr_len];
    }
    pub fn findByAddress(self: *const Snapshot, addr: []const u8) ?*const Device {
        var i: usize = 0;
        while (i < self.count) : (i += 1) {
            if (std.mem.eql(u8, self.devices[i].address(), addr)) return &self.devices[i];
        }
        return null;
    }
};

pub fn snapshotsEqual(a: *const Snapshot, b: *const Snapshot) bool {
    if (a.has_adapter != b.has_adapter or a.powered != b.powered or
        a.discovering != b.discovering or a.discoverable != b.discoverable)
        return false;
    if (!std.mem.eql(u8, a.adapterId(), b.adapterId())) return false;
    if (!std.mem.eql(u8, a.adapterName(), b.adapterName())) return false;
    if (!std.mem.eql(u8, a.adapterAddress(), b.adapterAddress())) return false;
    if (a.count != b.count) return false;
    var i: usize = 0;
    while (i < a.count) : (i += 1) {
        const da = &a.devices[i];
        const db = &b.devices[i];
        if (!std.mem.eql(u8, da.address(), db.address())) return false;
        if (!std.mem.eql(u8, da.name(), db.name())) return false;
        if (!std.mem.eql(u8, da.icon(), db.icon())) return false;
        if (da.battery != db.battery or da.rssi != db.rssi) return false;
        if (da.paired != db.paired or da.bonded != db.bonded or
            da.trusted != db.trusted or da.connected != db.connected)
            return false;
    }
    return true;
}

fn jsonObject(v: std.json.Value) ?std.json.ObjectMap {
    return if (v == .object) v.object else null;
}

fn propData(iface: std.json.ObjectMap, name: []const u8) ?std.json.Value {
    const pv = iface.get(name) orelse return null;
    if (pv == .object) {
        if (pv.object.get("data")) |d| return d;
    }
    return pv;
}

fn propString(iface: std.json.ObjectMap, name: []const u8) ?[]const u8 {
    const v = propData(iface, name) orelse return null;
    return if (v == .string) v.string else null;
}

fn propBool(iface: std.json.ObjectMap, name: []const u8) ?bool {
    const v = propData(iface, name) orelse return null;
    return if (v == .bool) v.bool else null;
}

fn propInt(iface: std.json.ObjectMap, name: []const u8) ?i64 {
    const v = propData(iface, name) orelse return null;
    return switch (v) {
        .integer => |i| i,
        .float => |f| @intFromFloat(f),
        else => null,
    };
}

pub fn parseBluetoothSnapshot(gpa: std.mem.Allocator, json_text: []const u8) Snapshot {
    var out: Snapshot = .{};
    var parsed = std.json.parseFromSlice(std.json.Value, gpa, json_text, .{}) catch return out;
    defer parsed.deinit();
    if (parsed.value != .object) return out;
    const data_val = parsed.value.object.get("data") orelse return out;
    if (data_val != .array or data_val.array.items.len == 0) return out;
    const objects = jsonObject(data_val.array.items[0]) orelse return out;

    // Find the first /org/bluez/hciN object exposing Adapter1.
    var adapter_path: []const u8 = "";
    var found_adapter = false;
    var it = objects.iterator();
    while (it.next()) |entry| {
        const path = entry.key_ptr.*;
        if (!std.mem.startsWith(u8, path, "/org/bluez/hci")) continue;
        if (std.mem.findScalar(u8, path["/org/bluez/".len..], '/') != null) continue;
        const val = entry.value_ptr.*;
        if (val != .object) continue;
        if (val.object.get("org.bluez.Adapter1") != null) {
            adapter_path = path;
            found_adapter = true;
            break;
        }
    }
    if (!found_adapter) return out;

    out.has_adapter = true;
    var adapter_id = adapter_path;
    if (std.mem.lastIndexOfScalar(u8, adapter_path, '/')) |slash| {
        adapter_id = adapter_path[slash + 1 ..];
    }
    copyTrimmed(&out.adapter_id_buf, &out.adapter_id_len, adapter_id);

    var it2 = objects.iterator();
    while (it2.next()) |entry| {
        const path = entry.key_ptr.*;
        const val = entry.value_ptr.*;
        if (val != .object) continue;
        const ifaces = val.object;

        if (std.mem.eql(u8, path, adapter_path)) {
            const aiv = ifaces.get("org.bluez.Adapter1") orelse continue;
            const ai = jsonObject(aiv) orelse continue;
            out.powered = propBool(ai, "Powered") orelse false;
            out.discovering = propBool(ai, "Discovering") orelse false;
            out.discoverable = propBool(ai, "Discoverable") orelse false;
            const aname = propString(ai, "Alias") orelse propString(ai, "Name") orelse "";
            copyTrimmed(&out.adapter_name_buf, &out.adapter_name_len, aname);
            const addr = propString(ai, "Address") orelse "";
            copyTrimmed(&out.adapter_addr_buf, &out.adapter_addr_len, addr);
            continue;
        }

        if (!std.mem.startsWith(u8, path, adapter_path)) continue;
        const tail = path[adapter_path.len..];
        if (!std.mem.startsWith(u8, tail, "/dev_")) continue;
        if (std.mem.findScalar(u8, tail["/dev_".len..], '/') != null) continue;
        if (out.count >= max_devices) continue;

        const div = ifaces.get("org.bluez.Device1") orelse continue;
        const di = jsonObject(div) orelse continue;

        var d: Device = .{};
        const addr = propString(di, "Address") orelse "";
        copyTrimmed(&d.addr_buf, &d.addr_len, addr);
        if (d.addr_len == 0) continue;

        const alias_raw = propString(di, "Alias");
        const alias = if (alias_raw) |s| std.mem.trim(u8, s, " \t\r\n") else "";
        const name_raw = propString(di, "Name");
        const prop_name = if (name_raw) |s| std.mem.trim(u8, s, " \t\r\n") else "";
        const display = if (alias.len > 0) alias else if (prop_name.len > 0) prop_name else d.address();
        copyTrimmed(&d.name_buf, &d.name_len, display);

        const icon = propString(di, "Icon") orelse "";
        copyTrimmed(&d.icon_buf, &d.icon_len, icon);

        d.paired = propBool(di, "Paired") orelse false;
        d.bonded = propBool(di, "Bonded") orelse false;
        d.trusted = propBool(di, "Trusted") orelse false;
        d.connected = propBool(di, "Connected") orelse false;

        if (ifaces.get("org.bluez.Battery1")) |biv| {
            if (jsonObject(biv)) |bi| {
                if (propInt(bi, "Percentage")) |pct| {
                    const clamped: i64 = @max(@as(i64, 0), @min(@as(i64, 100), pct));
                    d.battery = @intCast(clamped);
                }
            }
        }
        if (propInt(di, "RSSI")) |rssi| {
            const clamped: i64 = @max(@as(i64, -127), @min(@as(i64, 127), rssi));
            d.rssi = @intCast(clamped);
        }

        out.devices[out.count] = d;
        out.count += 1;
        if (d.connected) out.connected_count += 1;
    }

    // Deterministic order simplifies snapshot equality and tests.
    var i: usize = 1;
    while (i < out.count) : (i += 1) {
        const key = out.devices[i];
        var j = i;
        while (j > 0 and std.mem.order(u8, out.devices[j - 1].address(), key.address()) == .gt) : (j -= 1) {
            out.devices[j] = out.devices[j - 1];
        }
        out.devices[j] = key;
    }
    return out;
}

pub fn scanBluetooth(io: Io, gpa: std.mem.Allocator) ![]u8 {
    const res = try std.process.run(gpa, io, .{
        .argv = &.{
            "busctl",                             "--system",          "--json=short", "call", "org.bluez", "/",
            "org.freedesktop.DBus.ObjectManager", "GetManagedObjects",
        },
        .stdout_limit = .limited(512 * 1024),
        .stderr_limit = .limited(4096),
        .timeout = .{ .duration = .{ .raw = Io.Duration.fromMilliseconds(1500), .clock = .awake } },
    });
    defer gpa.free(res.stderr);
    if (!res.term.success()) {
        gpa.free(res.stdout);
        return error.CommandFailed;
    }
    return res.stdout;
}

pub fn glyphForIcon(icon: []const u8) []const u8 {
    if (std.mem.eql(u8, icon, "input-keyboard")) return "\u{f11c}";
    if (std.mem.eql(u8, icon, "input-gaming")) return "\u{f11b}";
    if (std.mem.eql(u8, icon, "audio-headphones") or std.mem.eql(u8, icon, "audio-headset") or std.mem.eql(u8, icon, "audio-card")) return "\u{f025}";
    if (std.mem.eql(u8, icon, "input-mouse")) return "\u{f245}";
    if (std.mem.eql(u8, icon, "phone")) return "\u{f10b}";
    if (std.mem.eql(u8, icon, "computer") or std.mem.eql(u8, icon, "video-display")) return "\u{f108}";
    return "\u{f294}";
}

// --- pairing agent output parsing -------------------------------------------------

pub const PromptKind = enum { none, confirm, accept, pin, passkey, display_pin, display_passkey, authorize };

pub const Prompt = struct {
    kind: PromptKind = .none,
    code_buf: [prompt_code_cap]u8 = @splat(0),
    code_len: usize = 0,
    text_buf: [prompt_text_cap]u8 = @splat(0),
    text_len: usize = 0,

    pub fn code(self: *const Prompt) []const u8 {
        return self.code_buf[0..self.code_len];
    }
    pub fn text(self: *const Prompt) []const u8 {
        return self.text_buf[0..self.text_len];
    }
    pub fn expectsResponse(self: *const Prompt) bool {
        return switch (self.kind) {
            .confirm, .accept, .pin, .passkey, .authorize => true,
            .none, .display_pin, .display_passkey => false,
        };
    }
};

fn copyPromptDigits(text: []const u8, start: usize, out: *Prompt) bool {
    var i = start;
    while (i < text.len and (text[i] == ' ' or text[i] == ':' or text[i] == '\t')) i += 1;
    var n: usize = 0;
    while (i < text.len and text[i] >= '0' and text[i] <= '9' and n < out.code_buf.len) : (i += 1) {
        out.code_buf[n] = text[i];
        n += 1;
    }
    if (n == 0) return false;
    out.code_len = n;
    return true;
}

pub fn parseAgentPrompt(text: []const u8) ?Prompt {
    var p: Prompt = .{};
    if (std.mem.find(u8, text, "Confirm passkey ")) |idx| {
        p.kind = .confirm;
        if (!copyPromptDigits(text, idx + "Confirm passkey ".len, &p)) return null;
        return p;
    }
    if (std.mem.find(u8, text, "Enter PIN code")) |_| {
        p.kind = .pin;
        return p;
    }
    if (std.mem.find(u8, text, "Enter passkey")) |_| {
        p.kind = .passkey;
        return p;
    }
    if (std.mem.find(u8, text, "Accept pairing")) |_| {
        p.kind = .accept;
        return p;
    }
    if (std.mem.find(u8, text, "Authorize service")) |idx| {
        p.kind = .authorize;
        var start = idx + "Authorize service".len;
        while (start < text.len and (text[start] == ':' or text[start] == ' ' or text[start] == '\t')) start += 1;
        var end = start;
        while (end < text.len and text[end] != '\n' and text[end] != '\r') : (end += 1) {
            if (end + 8 <= text.len and std.mem.eql(u8, text[end .. end + 8], "(yes/no)")) break;
        }
        const service = std.mem.trim(u8, text[start..end], " \t\r\n");
        copyInto(&p.text_buf, &p.text_len, if (service.len > 0) service else "service");
        return p;
    }
    if (std.mem.find(u8, text, "PIN code:")) |idx| {
        p.kind = .display_pin;
        if (!copyPromptDigits(text, idx + "PIN code:".len, &p)) return null;
        return p;
    }
    if (std.mem.find(u8, text, "Passkey:")) |idx| {
        p.kind = .display_passkey;
        if (!copyPromptDigits(text, idx + "Passkey:".len, &p)) return null;
        return p;
    }
    return null;
}

fn findMac(text: []const u8, out: *[addr_cap]u8, out_len: *usize) bool {
    var i: usize = 0;
    while (i + 17 <= text.len) : (i += 1) {
        var ok = true;
        var k: usize = 0;
        while (k < 17) : (k += 1) {
            const ch = text[i + k];
            if (k == 2 or k == 5 or k == 8 or k == 11 or k == 14) {
                if (ch != ':') {
                    ok = false;
                    break;
                }
            } else {
                if (!std.ascii.isHex(ch)) {
                    ok = false;
                    break;
                }
            }
        }
        if (!ok) continue;
        for (0..17) |j| out[j] = std.ascii.toUpper(text[i + j]);
        out_len.* = 17;
        return true;
    }
    return false;
}

pub fn feedSanitized(dst: []u8, len: *usize, chunk: []const u8, esc: *u8) void {
    for (chunk) |b| {
        switch (esc.*) {
            0 => {
                if (b == 0x1b) {
                    esc.* = 1;
                } else if (b == '\r' or b == 0x07 or b == 0x00 or b == 0x7f) {
                    // Drop carriage returns, bell and control noise.
                } else if (b == '\n' or b == '\t' or b >= 0x20) {
                    if (len.* >= dst.len) {
                        const keep = dst.len / 2;
                        std.mem.copyForwards(u8, dst[0..keep], dst[dst.len - keep .. dst.len]);
                        len.* = keep;
                    }
                    dst[len.*] = b;
                    len.* += 1;
                }
            },
            1 => {
                if (b == '[') {
                    esc.* = 2;
                } else if (b == ']') {
                    esc.* = 3;
                } else {
                    esc.* = 0;
                }
            },
            2 => {
                if (b >= 0x40 and b <= 0x7e) esc.* = 0;
            },
            3 => {
                if (b == 0x07) esc.* = 0 else if (b == 0x1b) esc.* = 4;
            },
            4 => {
                if (b == '\\') esc.* = 0 else esc.* = 3;
            },
            else => esc.* = 0,
        }
    }
}

fn copySanitizedErrorLine(src: []const u8, out: *[error_cap]u8) []const u8 {
    var tmp: [1024]u8 = undefined;
    var tlen: usize = 0;
    var esc: u8 = 0;
    feedSanitized(&tmp, &tlen, src, &esc);
    var lines = std.mem.splitScalar(u8, tmp[0..tlen], '\n');
    var fallback: []const u8 = "";
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0) continue;
        if (std.mem.find(u8, line, "org.bluez.Error") != null) {
            const n = @min(line.len, out.len);
            @memcpy(out[0..n], line[0..n]);
            return out[0..n];
        }
        if (fallback.len == 0 and std.mem.find(u8, line, "Failed to pair") != null) fallback = line;
    }
    const chosen = if (fallback.len > 0) fallback else "Failed to pair";
    const n = @min(chosen.len, out.len);
    @memcpy(out[0..n], chosen[0..n]);
    return out[0..n];
}

// --- notifications ----------------------------------------------------------------

pub const ConnEventKind = enum { connected, disconnected };

pub const ConnEvent = struct {
    kind: ConnEventKind = .disconnected,
    addr_buf: [addr_cap]u8 = @splat(0),
    addr_len: usize = 0,
    name_buf: [name_cap]u8 = @splat(0),
    name_len: usize = 0,
    icon_buf: [icon_cap]u8 = @splat(0),
    icon_len: usize = 0,
    battery: ?u8 = null,

    pub fn address(self: *const ConnEvent) []const u8 {
        return self.addr_buf[0..self.addr_len];
    }
    pub fn name(self: *const ConnEvent) []const u8 {
        return self.name_buf[0..self.name_len];
    }
    pub fn icon(self: *const ConnEvent) []const u8 {
        return self.icon_buf[0..self.icon_len];
    }
};

fn eventFromDevice(kind: ConnEventKind, d: *const Device) ConnEvent {
    var ev: ConnEvent = .{ .kind = kind, .battery = d.battery };
    copyInto(&ev.addr_buf, &ev.addr_len, d.address());
    copyInto(&ev.name_buf, &ev.name_len, d.name());
    copyInto(&ev.icon_buf, &ev.icon_len, d.icon());
    return ev;
}

pub fn diffConnected(prev: *const Snapshot, cur: *const Snapshot, out: []ConnEvent) []ConnEvent {
    var n: usize = 0;
    var i: usize = 0;
    while (i < cur.count) : (i += 1) {
        const d = &cur.devices[i];
        if (!d.connected) continue;
        var was = false;
        if (prev.findByAddress(d.address())) |pd| was = pd.connected;
        if (!was and n < out.len) {
            out[n] = eventFromDevice(.connected, d);
            n += 1;
        }
    }
    i = 0;
    while (i < prev.count) : (i += 1) {
        const d = &prev.devices[i];
        if (!d.connected) continue;
        var still = false;
        if (cur.findByAddress(d.address())) |cd| still = cd.connected;
        if (!still and n < out.len) {
            out[n] = eventFromDevice(.disconnected, d);
            n += 1;
        }
    }
    return out[0..n];
}

pub fn connectedNotificationBody(battery: ?u8, out: []u8) []const u8 {
    if (battery) |pct| {
        return std.mem.print(out, "Connected {d}%", .{pct}) catch "Connected";
    }
    return "Connected";
}

pub const disconnected_body = "Disconnected";

// --- service ----------------------------------------------------------------------

pub const PairState = enum { idle, pairing, success, canceled, failed, timeout };

pub const PromptResponseKind = enum { yes, no, text };

const PromptResponse = struct {
    kind: PromptResponseKind = .text,
    text_buf: [32]u8 = @splat(0),
    text_len: usize = 0,

    fn text(self: *const PromptResponse) []const u8 {
        return self.text_buf[0..self.text_len];
    }
};

pub const ActionKind = enum {
    power_on,
    power_off,
    connect,
    disconnect,
    trust,
    untrust,
    remove,
    discoverable_on,
    discoverable_off,
};

const ActionRequest = struct {
    kind: ActionKind = .power_on,
    addr_buf: [action_addr_cap]u8 = @splat(0),
    addr_len: usize = 0,
    name_buf: [action_name_cap]u8 = @splat(0),
    name_len: usize = 0,

    fn address(self: *const ActionRequest) []const u8 {
        return self.addr_buf[0..self.addr_len];
    }
    fn name(self: *const ActionRequest) []const u8 {
        return self.name_buf[0..self.name_len];
    }
};

const Shared = struct {
    snapshot: Snapshot = .{},
    revision: u64 = 0,
    status_buf: [status_cap]u8 = @splat(0),
    status_len: usize = 0,
    action_pending: bool = false,
    action_busy: bool = false,
    pending_action: ActionRequest = .{},

    pair_state: PairState = .idle,
    pair_addr_buf: [addr_cap]u8 = @splat(0),
    pair_addr_len: usize = 0,
    pair_name_buf: [name_cap]u8 = @splat(0),
    pair_name_len: usize = 0,
    pair_error_buf: [error_cap]u8 = @splat(0),
    pair_error_len: usize = 0,
    prompt: Prompt = .{},
    pair_request_pending: bool = false,
    response_pending: bool = false,
    response: PromptResponse = .{},
    cancel_requested: bool = false,

    scan_wanted: bool = false,
    scanning: bool = false,
    refresh_now: bool = false,
    shutdown: bool = false,
};

pub const ViewState = struct {
    snapshot: Snapshot = .{},
    revision: u64 = 0,
    status_buf: [status_cap]u8 = @splat(0),
    status_len: usize = 0,
    action_busy: bool = false,
    pair_state: PairState = .idle,
    pair_addr_buf: [addr_cap]u8 = @splat(0),
    pair_addr_len: usize = 0,
    pair_name_buf: [name_cap]u8 = @splat(0),
    pair_name_len: usize = 0,
    pair_error_buf: [error_cap]u8 = @splat(0),
    pair_error_len: usize = 0,
    prompt: Prompt = .{},
    response_pending: bool = false,
    scanning: bool = false,

    pub fn status(self: *const ViewState) []const u8 {
        return self.status_buf[0..self.status_len];
    }
    pub fn pairAddr(self: *const ViewState) []const u8 {
        return self.pair_addr_buf[0..self.pair_addr_len];
    }
    pub fn pairName(self: *const ViewState) []const u8 {
        return self.pair_name_buf[0..self.pair_name_len];
    }
    pub fn pairError(self: *const ViewState) []const u8 {
        return self.pair_error_buf[0..self.pair_error_len];
    }
};

const NotifRecord = struct {
    addr_buf: [addr_cap]u8 = @splat(0),
    addr_len: usize = 0,
    pending_battery: bool = false,
    id: u32 = 0,

    fn address(self: *const NotifRecord) []const u8 {
        return self.addr_buf[0..self.addr_len];
    }
};

pub const Service = struct {
    io: Io,
    gpa: std.mem.Allocator,
    layout: config.BluetoothConfig,
    mutex: Io.Mutex = .init,
    shared: Shared = .{},
    initial_ok: bool = false,
    worker_thread: ?std.Thread = null,
    agent_thread: ?std.Thread = null,

    pub fn hasBlock(cfg: *const config.Config) bool {
        for (cfg.blocks) |block| {
            if (block.kind == .bluetooth) return true;
        }
        return false;
    }

    pub fn create(io: Io, gpa: std.mem.Allocator, cfg: *const config.Config) !*Service {
        const self = try gpa.create(Service);
        self.* = .{
            .io = io,
            .gpa = gpa,
            .layout = cfg.widgets.bluetooth,
        };
        if (scanBluetooth(io, gpa)) |text| {
            defer gpa.free(text);
            const snap = parseBluetoothSnapshot(gpa, text);
            self.shared.snapshot = snap;
            self.shared.revision = 1;
            self.initial_ok = true;
        } else |_| {}

        const worker = std.Thread.spawn(.{ .stack_size = 1 << 20 }, workerThread, .{self}) catch |err| {
            gpa.destroy(self);
            return err;
        };
        self.worker_thread = worker;
        const agent = std.Thread.spawn(.{ .stack_size = 1 << 20 }, agentThread, .{self}) catch |err| {
            self.mutex.lockUncancelable(io);
            self.shared.shutdown = true;
            self.mutex.unlock(io);
            worker.join();
            self.worker_thread = null;
            gpa.destroy(self);
            return err;
        };
        self.agent_thread = agent;
        return self;
    }

    pub fn destroy(self: *Service) void {
        self.mutex.lockUncancelable(self.io);
        self.shared.shutdown = true;
        self.mutex.unlock(self.io);
        if (self.worker_thread) |t| {
            t.join();
            self.worker_thread = null;
        }
        if (self.agent_thread) |t| {
            t.join();
            self.agent_thread = null;
        }
        self.gpa.destroy(self);
    }

    pub fn revision(self: *Service) u64 {
        self.mutex.lockUncancelable(self.io);
        const rev = self.shared.revision;
        self.mutex.unlock(self.io);
        return rev;
    }

    pub fn snapshotCopy(self: *Service) Snapshot {
        self.mutex.lockUncancelable(self.io);
        const snap = self.shared.snapshot;
        self.mutex.unlock(self.io);
        return snap;
    }

    pub fn copyState(self: *Service) ViewState {
        self.mutex.lockUncancelable(self.io);
        var out: ViewState = .{
            .snapshot = self.shared.snapshot,
            .revision = self.shared.revision,
            .action_busy = self.shared.action_busy,
            .pair_state = self.shared.pair_state,
            .prompt = self.shared.prompt,
            .response_pending = self.shared.response_pending,
            .scanning = self.shared.scanning,
        };
        copyInto(&out.status_buf, &out.status_len, self.shared.status_buf[0..self.shared.status_len]);
        copyInto(&out.pair_addr_buf, &out.pair_addr_len, self.shared.pair_addr_buf[0..self.shared.pair_addr_len]);
        copyInto(&out.pair_name_buf, &out.pair_name_len, self.shared.pair_name_buf[0..self.shared.pair_name_len]);
        copyInto(&out.pair_error_buf, &out.pair_error_len, self.shared.pair_error_buf[0..self.shared.pair_error_len]);
        self.mutex.unlock(self.io);
        return out;
    }

    pub fn promptActive(self: *Service) bool {
        self.mutex.lockUncancelable(self.io);
        const active = self.shared.prompt.kind != .none;
        self.mutex.unlock(self.io);
        return active;
    }

    pub fn setStatus(self: *Service, text: []const u8) void {
        self.mutex.lockUncancelable(self.io);
        setStatusLocked(&self.shared, text);
        self.mutex.unlock(self.io);
    }

    pub fn clearStatus(self: *Service) void {
        self.setStatus("");
    }

    pub fn enqueueAction(self: *Service, kind: ActionKind, addr: []const u8, name: []const u8) bool {
        self.mutex.lockUncancelable(self.io);
        if (self.shared.action_busy) {
            self.mutex.unlock(self.io);
            return false;
        }
        self.shared.action_busy = true;
        self.shared.action_pending = true;
        self.shared.pending_action = .{ .kind = kind };
        copyInto(&self.shared.pending_action.addr_buf, &self.shared.pending_action.addr_len, addr);
        copyInto(&self.shared.pending_action.name_buf, &self.shared.pending_action.name_len, name);
        self.shared.revision += 1;
        self.mutex.unlock(self.io);
        return true;
    }

    pub fn requestPair(self: *Service, addr: []const u8, name: []const u8) bool {
        self.mutex.lockUncancelable(self.io);
        if (self.shared.pair_state == .pairing) {
            self.mutex.unlock(self.io);
            return false;
        }
        self.shared.pair_state = .pairing;
        copyInto(&self.shared.pair_addr_buf, &self.shared.pair_addr_len, addr);
        copyInto(&self.shared.pair_name_buf, &self.shared.pair_name_len, name);
        self.shared.pair_error_len = 0;
        self.shared.prompt = .{};
        self.shared.response_pending = false;
        self.shared.cancel_requested = false;
        self.shared.pair_request_pending = true;
        self.shared.scan_wanted = false;
        self.shared.scanning = false;
        self.shared.revision += 1;
        self.mutex.unlock(self.io);
        return true;
    }

    pub fn cancelPair(self: *Service) void {
        self.mutex.lockUncancelable(self.io);
        if (self.shared.pair_state == .pairing or self.shared.prompt.kind != .none or self.shared.pair_request_pending) {
            self.shared.pair_state = .canceled;
            self.shared.prompt = .{};
            self.shared.response_pending = false;
            self.shared.pair_request_pending = false;
            self.shared.cancel_requested = true;
            self.shared.revision += 1;
        }
        self.mutex.unlock(self.io);
    }

    pub fn clearPairResult(self: *Service) void {
        self.mutex.lockUncancelable(self.io);
        switch (self.shared.pair_state) {
            .success, .canceled, .failed, .timeout => {
                self.shared.pair_state = .idle;
                self.shared.pair_error_len = 0;
                self.shared.prompt = .{};
                self.shared.response_pending = false;
                self.shared.revision += 1;
            },
            else => {},
        }
        self.mutex.unlock(self.io);
    }

    pub fn submitPromptResponse(self: *Service, kind: PromptResponseKind, text: []const u8) void {
        self.mutex.lockUncancelable(self.io);
        if (self.shared.prompt.kind == .none or self.shared.response_pending) {
            self.mutex.unlock(self.io);
            return;
        }
        self.shared.response = .{ .kind = kind };
        copyInto(&self.shared.response.text_buf, &self.shared.response.text_len, text);
        self.shared.response_pending = true;
        self.shared.revision += 1;
        self.mutex.unlock(self.io);
    }

    pub fn requestScanStart(self: *Service) void {
        self.mutex.lockUncancelable(self.io);
        if (!self.shared.scan_wanted or !self.shared.scanning) {
            self.shared.scan_wanted = true;
            self.shared.scanning = true;
            self.shared.revision += 1;
        }
        self.mutex.unlock(self.io);
    }

    pub fn requestScanStop(self: *Service) void {
        self.mutex.lockUncancelable(self.io);
        if (self.shared.scan_wanted or self.shared.scanning) {
            self.shared.scan_wanted = false;
            self.shared.scanning = false;
            self.shared.revision += 1;
        }
        self.mutex.unlock(self.io);
    }
};

fn nowMs(io: Io) i64 {
    return Io.Clock.awake.now(io).toMilliseconds();
}

fn setStatusLocked(shared: *Shared, text: []const u8) void {
    copyInto(&shared.status_buf, &shared.status_len, text);
    shared.revision += 1;
}

fn setStatusFmtLocked(shared: *Shared, comptime fmt: []const u8, args: anytype) void {
    const text = std.mem.print(&shared.status_buf, fmt, args) catch return;
    shared.status_len = text.len;
    shared.revision += 1;
}

fn fetchSnapshot(self: *Service) !Snapshot {
    const text = try scanBluetooth(self.io, self.gpa);
    defer self.gpa.free(text);
    return parseBluetoothSnapshot(self.gpa, text);
}

fn actionDisplayName(act: *const ActionRequest) []const u8 {
    return if (act.name().len > 0) act.name() else act.address();
}

fn setActionProgressLocked(shared: *Shared, act: *const ActionRequest) void {
    const name = actionDisplayName(act);
    switch (act.kind) {
        .power_on => setStatusLocked(shared, "Powering on…"),
        .power_off => setStatusLocked(shared, "Powering off…"),
        .connect => setStatusFmtLocked(shared, "Connecting {s}…", .{name}),
        .disconnect => setStatusFmtLocked(shared, "Disconnecting {s}…", .{name}),
        .trust => setStatusFmtLocked(shared, "Trusting {s}…", .{name}),
        .untrust => setStatusFmtLocked(shared, "Untrusting {s}…", .{name}),
        .remove => setStatusFmtLocked(shared, "Forgetting {s}…", .{name}),
        .discoverable_on => setStatusLocked(shared, "Enabling discoverable…"),
        .discoverable_off => setStatusLocked(shared, "Disabling discoverable…"),
    }
}

fn setActionSuccessLocked(shared: *Shared, act: *const ActionRequest) void {
    const name = actionDisplayName(act);
    switch (act.kind) {
        .power_on => setStatusLocked(shared, "Powered on"),
        .power_off => setStatusLocked(shared, "Powered off"),
        .connect => setStatusFmtLocked(shared, "Connected {s}", .{name}),
        .disconnect => setStatusFmtLocked(shared, "Disconnected {s}", .{name}),
        .trust => setStatusFmtLocked(shared, "Trusted {s}", .{name}),
        .untrust => setStatusFmtLocked(shared, "Untrusted {s}", .{name}),
        .remove => setStatusFmtLocked(shared, "Forgot {s}", .{name}),
        .discoverable_on => setStatusLocked(shared, "Discoverable on"),
        .discoverable_off => setStatusLocked(shared, "Discoverable off"),
    }
}

fn actionFailurePrefix(kind: ActionKind) []const u8 {
    return switch (kind) {
        .power_on => "Power on failed",
        .power_off => "Power off failed",
        .connect => "Connect failed",
        .disconnect => "Disconnect failed",
        .trust => "Trust failed",
        .untrust => "Untrust failed",
        .remove => "Forget failed",
        .discoverable_on, .discoverable_off => "Discoverable failed",
    };
}

fn setActionFailureLocked(shared: *Shared, act: *const ActionRequest, error_text: []const u8) void {
    const msg = if (error_text.len > 0) error_text else "command failed";
    setStatusFmtLocked(shared, "{s}: {s}", .{ actionFailurePrefix(act.kind), msg });
}

fn runActionCommand(self: *Service, act: *const ActionRequest, err_out: *[error_cap]u8, err_len: *usize) bool {
    const verb: []const u8 = switch (act.kind) {
        .power_on, .power_off => "power",
        .connect => "connect",
        .disconnect => "disconnect",
        .trust => "trust",
        .untrust => "untrust",
        .remove => "remove",
        .discoverable_on, .discoverable_off => "discoverable",
    };
    const arg: []const u8 = switch (act.kind) {
        .power_on, .discoverable_on => "on",
        .power_off, .discoverable_off => "off",
        .connect, .disconnect, .trust, .untrust, .remove => act.address(),
    };
    const timeout_ms: i64 = switch (act.kind) {
        .connect => 15000,
        .disconnect => 8000,
        else => 5000,
    };
    const res = std.process.run(self.gpa, self.io, .{
        .argv = &.{ "bluetoothctl", verb, arg },
        .stdout_limit = .limited(4096),
        .stderr_limit = .limited(4096),
        .timeout = .{ .duration = .{ .raw = Io.Duration.fromMilliseconds(timeout_ms), .clock = .awake } },
    }) catch |err| {
        copyInto(err_out, err_len, @errorName(err));
        return false;
    };
    defer self.gpa.free(res.stdout);
    defer self.gpa.free(res.stderr);
    if (res.term.success()) return true;
    const src = if (res.stderr.len > 0) res.stderr else res.stdout;
    const line = copySanitizedErrorLine(src, err_out);
    err_len.* = line.len;
    if (err_len.* == 0) copyInto(err_out, err_len, "command failed");
    return false;
}

fn notifySend(self: *Service, summary: []const u8, body: []const u8, icon: ?[]const u8, replace_id: ?u32, want_id: bool) ?u32 {
    if (!self.layout.notifications) return null;
    var argv_buf: [12][]const u8 = undefined;
    var argc: usize = 0;
    argv_buf[argc] = "notify-send";
    argc += 1;
    argv_buf[argc] = "--transient";
    argc += 1;
    argv_buf[argc] = "-a";
    argv_buf[argc + 1] = "i3status-zig";
    argc += 2;
    var id_buf: [16]u8 = undefined;
    if (replace_id) |rid| {
        argv_buf[argc] = "-r";
        argv_buf[argc + 1] = std.mem.print(&id_buf, "{d}", .{rid}) catch "0";
        argc += 2;
    }
    if (icon) |ic| {
        if (ic.len > 0) {
            argv_buf[argc] = "-i";
            argv_buf[argc + 1] = ic;
            argc += 2;
        }
    }
    if (want_id) {
        argv_buf[argc] = "-p";
        argc += 1;
    }
    argv_buf[argc] = summary;
    argc += 1;
    argv_buf[argc] = body;
    argc += 1;

    const res = std.process.run(self.gpa, self.io, .{
        .argv = argv_buf[0..argc],
        .stdout_limit = .limited(128),
        .stderr_limit = .limited(256),
        .timeout = .{ .duration = .{ .raw = Io.Duration.fromMilliseconds(1000), .clock = .awake } },
    }) catch return null;
    defer self.gpa.free(res.stdout);
    defer self.gpa.free(res.stderr);
    if (!res.term.success()) return null;
    if (!want_id and replace_id == null) return null;
    const trimmed = std.mem.trim(u8, res.stdout, " \t\r\n");
    return std.fmt.parseInt(u32, trimmed, 10) catch null;
}

fn recordFind(records: *[max_devices]NotifRecord, record_count: usize, addr: []const u8) ?usize {
    var i: usize = 0;
    while (i < record_count) : (i += 1) {
        if (std.mem.eql(u8, records[i].address(), addr)) return i;
    }
    return null;
}

fn recordAdd(records: *[max_devices]NotifRecord, record_count: *usize, addr: []const u8, pending_battery: bool, id: u32) void {
    if (recordFind(records, record_count.*, addr)) |idx| {
        records[idx].pending_battery = pending_battery;
        records[idx].id = id;
        return;
    }
    if (record_count.* >= records.len) return;
    const idx = record_count.*;
    records[idx] = .{ .pending_battery = pending_battery, .id = id };
    copyInto(&records[idx].addr_buf, &records[idx].addr_len, addr);
    record_count.* += 1;
}

fn recordRemove(records: *[max_devices]NotifRecord, record_count: *usize, addr: []const u8) void {
    const idx = recordFind(records, record_count.*, addr) orelse return;
    const last = record_count.* - 1;
    if (idx != last) records[idx] = records[last];
    record_count.* = last;
}

fn handleSnapshot(
    self: *Service,
    prev: *Snapshot,
    have_baseline: *bool,
    records: *[max_devices]NotifRecord,
    record_count: *usize,
    new_snap: Snapshot,
) void {
    self.mutex.lockUncancelable(self.io);
    if (!snapshotsEqual(&self.shared.snapshot, &new_snap)) {
        self.shared.snapshot = new_snap;
        self.shared.revision += 1;
    }
    self.mutex.unlock(self.io);

    if (!have_baseline.*) {
        have_baseline.* = true;
        prev.* = new_snap;
        return;
    }
    if (self.layout.notifications) {
        var events_buf: [max_devices * 2]ConnEvent = @splat(.{});
        const events = diffConnected(prev, &new_snap, events_buf[0..]);
        for (events) |ev| {
            switch (ev.kind) {
                .connected => {
                    var body_buf: [32]u8 = undefined;
                    const body = connectedNotificationBody(ev.battery, &body_buf);
                    const icon: ?[]const u8 = if (ev.battery != null)
                        "battery"
                    else if (ev.icon().len > 0)
                        ev.icon()
                    else
                        null;
                    const id = notifySend(self, ev.name(), body, icon, null, true) orelse 0;
                    recordAdd(records, record_count, ev.address(), ev.battery == null, id);
                },
                .disconnected => {
                    recordRemove(records, record_count, ev.address());
                    const icon: ?[]const u8 = if (ev.icon().len > 0) ev.icon() else null;
                    _ = notifySend(self, ev.name(), disconnected_body, icon, null, false);
                },
            }
        }
        var i: usize = 0;
        while (i < record_count.*) : (i += 1) {
            const rec = &records[i];
            if (!rec.pending_battery) continue;
            const dev = new_snap.findByAddress(rec.address()) orelse continue;
            if (!dev.connected) continue;
            if (dev.battery) |pct| {
                var body_buf: [32]u8 = undefined;
                const body = connectedNotificationBody(pct, &body_buf);
                const new_id = notifySend(self, dev.name(), body, "battery", if (rec.id != 0) rec.id else null, true);
                if (new_id) |id| rec.id = id;
                rec.pending_battery = false;
            }
        }
    }
    prev.* = new_snap;
}

fn workerThread(self: *Service) void {
    var prev_snapshot: Snapshot = .{};
    var have_baseline = false;
    {
        self.mutex.lockUncancelable(self.io);
        prev_snapshot = self.shared.snapshot;
        have_baseline = self.initial_ok;
        self.mutex.unlock(self.io);
    }
    var records: [max_devices]NotifRecord = @splat(.{});
    var record_count: usize = 0;
    var scan_child: ?std.process.Child = null;
    var scan_deadline_ms: i64 = 0;
    var next_poll_ms: i64 = 0;

    while (true) {
        self.mutex.lockUncancelable(self.io);
        const shutdown = self.shared.shutdown;
        const scan_wanted = self.shared.scan_wanted;
        const action_busy = self.shared.action_busy;
        const action_pending = self.shared.action_pending;
        var action_opt: ?ActionRequest = null;
        if (action_busy and action_pending) {
            action_opt = self.shared.pending_action;
            self.shared.action_pending = false;
        }
        const refresh_now = self.shared.refresh_now;
        self.shared.refresh_now = false;
        self.mutex.unlock(self.io);
        if (shutdown) break;

        const now = nowMs(self.io);
        var do_poll = refresh_now or now >= next_poll_ms;

        if (scan_wanted) {
            if (scan_child == null) {
                if (std.process.spawn(self.io, .{
                    .argv = &.{ "bluetoothctl", "--timeout", "30", "scan", "on" },
                    .stdin = .ignore,
                    .stdout = .ignore,
                    .stderr = .ignore,
                })) |child| {
                    scan_child = child;
                    scan_deadline_ms = now + @as(i64, @intCast(self.layout.scan_duration_ms));
                    do_poll = true;
                } else |err| {
                    self.mutex.lockUncancelable(self.io);
                    self.shared.scan_wanted = false;
                    self.shared.scanning = false;
                    setStatusFmtLocked(&self.shared, "Scan failed: {s}", .{@errorName(err)});
                    self.mutex.unlock(self.io);
                }
            } else if (now >= scan_deadline_ms) {
                var c = scan_child.?;
                c.kill(self.io);
                scan_child = null;
                self.mutex.lockUncancelable(self.io);
                if (self.shared.scan_wanted or self.shared.scanning) {
                    self.shared.scan_wanted = false;
                    self.shared.scanning = false;
                    self.shared.revision += 1;
                }
                self.mutex.unlock(self.io);
            }
        } else if (scan_child != null) {
            var c = scan_child.?;
            c.kill(self.io);
            scan_child = null;
            self.mutex.lockUncancelable(self.io);
            if (self.shared.scanning) {
                self.shared.scanning = false;
                self.shared.revision += 1;
            }
            self.mutex.unlock(self.io);
        }

        if (action_opt) |act_val| {
            var act = act_val;
            self.mutex.lockUncancelable(self.io);
            setActionProgressLocked(&self.shared, &act);
            self.mutex.unlock(self.io);

            var err_buf: [error_cap]u8 = @splat(0);
            var err_len: usize = 0;
            const ok = runActionCommand(self, &act, &err_buf, &err_len);

            if (fetchSnapshot(self)) |snap| {
                handleSnapshot(self, &prev_snapshot, &have_baseline, &records, &record_count, snap);
            } else |_| {}
            next_poll_ms = now + @as(i64, @intCast(self.layout.refresh_interval_ms));
            do_poll = false;

            self.mutex.lockUncancelable(self.io);
            if (ok) {
                setActionSuccessLocked(&self.shared, &act);
            } else {
                setActionFailureLocked(&self.shared, &act, err_buf[0..err_len]);
            }
            self.shared.action_busy = false;
            self.shared.revision += 1;
            self.mutex.unlock(self.io);
        }

        if (do_poll) {
            if (fetchSnapshot(self)) |snap| {
                handleSnapshot(self, &prev_snapshot, &have_baseline, &records, &record_count, snap);
            } else |_| {}
            next_poll_ms = now + @as(i64, @intCast(self.layout.refresh_interval_ms));
        }

        self.io.sleep(.fromMilliseconds(50), .awake) catch {};
    }

    if (scan_child) |*c| {
        var child = c.*;
        child.kill(self.io);
    }
}

fn writeChild(self: *Service, child: *std.process.Child, bytes: []const u8) bool {
    const f = child.stdin orelse return false;
    f.writeStreamingAll(self.io, bytes) catch return false;
    return true;
}

fn spawnAgent(self: *Service) ?std.process.Child {
    var child = std.process.spawn(self.io, .{
        .argv = &.{ "bluetoothctl", "--agent", "KeyboardDisplay" },
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .pipe,
    }) catch return null;
    if (!writeChild(self, &child, "default-agent\n")) {
        child.kill(self.io);
        return null;
    }
    return child;
}

fn agentThread(self: *Service) void {
    var child: ?std.process.Child = null;
    var next_spawn_ms: i64 = 0;
    var buf: [agent_buf_cap]u8 = @splat(0);
    var buf_len: usize = 0;
    var esc_state: u8 = 0;
    var pair_active = false;
    var pair_started_ms: i64 = 0;
    var local_prompt_kind: PromptKind = .none;

    while (true) {
        self.mutex.lockUncancelable(self.io);
        const shutdown = self.shared.shutdown;
        self.mutex.unlock(self.io);
        if (shutdown) break;

        const now = nowMs(self.io);
        if (child == null) {
            if (now < next_spawn_ms) {
                self.io.sleep(.fromMilliseconds(50), .awake) catch {};
                continue;
            }
            if (spawnAgent(self)) |c| {
                child = c;
                buf_len = 0;
                esc_state = 0;
                next_spawn_ms = 0;
            } else {
                next_spawn_ms = now + 1000;
                self.mutex.lockUncancelable(self.io);
                if (self.shared.pair_request_pending or self.shared.pair_state == .pairing) {
                    self.shared.pair_request_pending = false;
                    self.shared.pair_state = .failed;
                    self.shared.prompt = .{};
                    self.shared.response_pending = false;
                    copyInto(&self.shared.pair_error_buf, &self.shared.pair_error_len, "Pairing agent unavailable");
                    self.shared.refresh_now = true;
                    self.shared.revision += 1;
                }
                self.mutex.unlock(self.io);
                self.io.sleep(.fromMilliseconds(50), .awake) catch {};
                continue;
            }
        }
        if (child == null) continue;

        // Pull commands from shared state.
        var pending_pair: ?[addr_cap]u8 = null;
        var pending_pair_len: usize = 0;
        var response: ?PromptResponse = null;
        var cancel_req = false;
        self.mutex.lockUncancelable(self.io);
        if (self.shared.cancel_requested) {
            self.shared.cancel_requested = false;
            cancel_req = true;
            self.shared.pair_request_pending = false;
        }
        if (self.shared.pair_request_pending and self.shared.pair_state == .pairing) {
            self.shared.pair_request_pending = false;
            pending_pair = @splat(0);
            pending_pair_len = self.shared.pair_addr_len;
            @memcpy(pending_pair.?[0..pending_pair_len], self.shared.pair_addr_buf[0..pending_pair_len]);
        } else if (self.shared.pair_request_pending) {
            self.shared.pair_request_pending = false;
        }
        if (self.shared.response_pending and self.shared.prompt.kind != .none) {
            response = self.shared.response;
        }
        self.mutex.unlock(self.io);

        var dead = false;

        if (cancel_req) {
            pair_active = false;
            local_prompt_kind = .none;
            buf_len = 0;
            if (!writeChild(self, &child.?, "cancel-pairing\n")) dead = true;
        }

        if (pending_pair) |addr| {
            buf_len = 0;
            pair_active = true;
            pair_started_ms = now;
            local_prompt_kind = .none;
            if (!writeChild(self, &child.?, "scan off\n")) {
                dead = true;
            } else {
                var cmd_buf: [64]u8 = undefined;
                const cmd = std.mem.print(&cmd_buf, "pair {s}\n", .{addr[0..pending_pair_len]}) catch "";
                if (cmd.len == 0 or !writeChild(self, &child.?, cmd)) dead = true;
            }
        }

        if (response) |resp| {
            if (local_prompt_kind != .none) {
                var ok = false;
                switch (resp.kind) {
                    .yes => ok = writeChild(self, &child.?, "yes\n"),
                    .no => ok = writeChild(self, &child.?, "no\n"),
                    .text => {
                        if (resp.text().len > 0) {
                            var line_buf: [40]u8 = undefined;
                            const line = std.mem.print(&line_buf, "{s}\n", .{resp.text()}) catch "";
                            ok = line.len > 0 and writeChild(self, &child.?, line);
                        }
                    },
                }
                if (!ok) {
                    dead = true;
                } else {
                    self.mutex.lockUncancelable(self.io);
                    if (self.shared.prompt.kind != .none) {
                        self.shared.prompt = .{};
                        self.shared.response_pending = false;
                        self.shared.revision += 1;
                    }
                    self.mutex.unlock(self.io);
                    local_prompt_kind = .none;
                }
            }
        }

        if (pair_active and now - pair_started_ms >= 30000) {
            if (!writeChild(self, &child.?, "cancel-pairing\n")) dead = true;
            pair_active = false;
            local_prompt_kind = .none;
            buf_len = 0;
            self.mutex.lockUncancelable(self.io);
            if (self.shared.pair_state == .pairing) {
                self.shared.pair_state = .timeout;
                self.shared.prompt = .{};
                self.shared.response_pending = false;
                copyInto(&self.shared.pair_error_buf, &self.shared.pair_error_len, "Pairing timed out");
                self.shared.refresh_now = true;
                self.shared.revision += 1;
            }
            self.mutex.unlock(self.io);
        }

        if (dead) {
            if (child) |*c| c.kill(self.io);
            child = null;
            buf_len = 0;
            esc_state = 0;
            if (pair_active) {
                pair_active = false;
                local_prompt_kind = .none;
                self.mutex.lockUncancelable(self.io);
                if (self.shared.pair_state == .pairing) {
                    self.shared.pair_state = .failed;
                    self.shared.prompt = .{};
                    self.shared.response_pending = false;
                    copyInto(&self.shared.pair_error_buf, &self.shared.pair_error_len, "Pairing agent exited");
                    self.shared.refresh_now = true;
                    self.shared.revision += 1;
                }
                self.mutex.unlock(self.io);
            }
            next_spawn_ms = now + 1000;
            self.io.sleep(.fromMilliseconds(50), .awake) catch {};
            continue;
        }

        // Poll agent pipes (stdout + stderr).
        var fds = [_]std.posix.pollfd{
            .{ .fd = child.?.stdout.?.handle, .events = std.posix.POLL.IN, .revents = 0 },
            .{ .fd = child.?.stderr.?.handle, .events = std.posix.POLL.IN, .revents = 0 },
        };
        const ready = std.posix.poll(&fds, 50) catch 0;
        if (ready > 0) {
            for (fds) |f| {
                if (f.revents & (std.posix.POLL.IN | std.posix.POLL.HUP | std.posix.POLL.ERR) == 0) continue;
                var tmp: [512]u8 = undefined;
                const n: usize = std.posix.read(f.fd, &tmp) catch |err| blk: {
                    if (err == error.WouldBlock) break :blk 0;
                    dead = true;
                    break :blk 0;
                };
                if (n == 0) {
                    // EOF/HUP means the persistent agent exited; restart it.
                    dead = true;
                } else {
                    feedSanitized(&buf, &buf_len, tmp[0..n], &esc_state);
                }
            }
        }
        if (dead) {
            if (child) |*c| c.kill(self.io);
            child = null;
            buf_len = 0;
            esc_state = 0;
            if (pair_active) {
                pair_active = false;
                local_prompt_kind = .none;
                self.mutex.lockUncancelable(self.io);
                if (self.shared.pair_state == .pairing) {
                    self.shared.pair_state = .failed;
                    self.shared.prompt = .{};
                    self.shared.response_pending = false;
                    copyInto(&self.shared.pair_error_buf, &self.shared.pair_error_len, "Pairing agent exited");
                    self.shared.refresh_now = true;
                    self.shared.revision += 1;
                }
                self.mutex.unlock(self.io);
            }
            next_spawn_ms = now + 1000;
            self.io.sleep(.fromMilliseconds(50), .awake) catch {};
            continue;
        }

        if (buf_len > 0) {
            if (parseAgentPrompt(buf[0..buf_len])) |prompt| {
                if (!pair_active) {
                    pair_active = true;
                    pair_started_ms = now;
                }
                var mac_buf: [addr_cap]u8 = @splat(0);
                var mac_len: usize = 0;
                const has_mac = findMac(buf[0..buf_len], &mac_buf, &mac_len);

                self.mutex.lockUncancelable(self.io);
                const was_pairing = self.shared.pair_state == .pairing;
                if (!was_pairing) {
                    self.shared.pair_state = .pairing;
                    self.shared.pair_name_len = 0;
                    self.shared.pair_error_len = 0;
                    if (has_mac) {
                        copyInto(&self.shared.pair_addr_buf, &self.shared.pair_addr_len, mac_buf[0..mac_len]);
                    } else {
                        self.shared.pair_addr_len = 0;
                    }
                } else if (has_mac and self.shared.pair_addr_len == 0) {
                    copyInto(&self.shared.pair_addr_buf, &self.shared.pair_addr_len, mac_buf[0..mac_len]);
                    if (self.shared.pair_name_len == 0) {
                        // The widget resolves the display name from the snapshot by MAC.
                    }
                }
                self.shared.prompt = prompt;
                self.shared.response_pending = false;
                self.shared.revision += 1;
                local_prompt_kind = if (prompt.expectsResponse()) prompt.kind else .none;
                self.mutex.unlock(self.io);
                buf_len = 0;
            } else if (std.mem.find(u8, buf[0..buf_len], "Pairing successful") != null) {
                if (pair_active) {
                    pair_active = false;
                    local_prompt_kind = .none;
                    self.mutex.lockUncancelable(self.io);
                    if (self.shared.pair_state == .pairing) {
                        self.shared.pair_state = .success;
                        self.shared.prompt = .{};
                        self.shared.response_pending = false;
                        self.shared.pair_error_len = 0;
                        self.shared.refresh_now = true;
                        self.shared.revision += 1;
                    }
                    self.mutex.unlock(self.io);
                    buf_len = 0;
                }
            } else if (std.mem.find(u8, buf[0..buf_len], "Failed to pair") != null or
                std.mem.find(u8, buf[0..buf_len], "org.bluez.Error") != null)
            {
                if (pair_active) {
                    var err_buf: [error_cap]u8 = @splat(0);
                    const err_line = copySanitizedErrorLine(buf[0..buf_len], &err_buf);
                    pair_active = false;
                    local_prompt_kind = .none;
                    self.mutex.lockUncancelable(self.io);
                    if (self.shared.pair_state == .pairing) {
                        self.shared.pair_state = .failed;
                        self.shared.prompt = .{};
                        self.shared.response_pending = false;
                        copyInto(&self.shared.pair_error_buf, &self.shared.pair_error_len, err_line);
                        self.shared.refresh_now = true;
                        self.shared.revision += 1;
                    }
                    self.mutex.unlock(self.io);
                    buf_len = 0;
                }
            }
        }
    }

    if (child) |*c| {
        var ch = c.*;
        ch.kill(self.io);
    }
}

// --- tests ------------------------------------------------------------------------

test "snapshot parsing: adapter, discoverable, devices, battery, RSSI and fallback name" {
    const gpa = std.testing.allocator;
    const json =
        \\{"type":"a{oa{sa{sv}}}","data":[{
        \\ "/org/bluez":{"org.bluez.AgentManager1":{}},
        \\ "/org/bluez/hci0":{"org.bluez.Adapter1":{
        \\   "Address":{"type":"s","data":"3C:E9:F7:DE:16:CD"},
        \\   "Name":{"type":"s","data":"nixos"},
        \\   "Powered":{"type":"b","data":true},
        \\   "Discoverable":{"type":"b","data":true},
        \\   "Discovering":{"type":"b","data":false}
        \\ }},
        \\ "/org/bluez/hci0/dev_D3_A5_4E_38_24_AA":{
        \\   "org.bluez.Device1":{
        \\     "Address":{"type":"s","data":"D3:A5:4E:38:24:AA"},
        \\     "Alias":{"type":"s","data":"Keychron B6 Pro  "},
        \\     "Name":{"type":"s","data":"Keychron"},
        \\     "Icon":{"type":"s","data":"input-keyboard"},
        \\     "Paired":{"type":"b","data":true},
        \\     "Bonded":{"type":"b","data":true},
        \\     "Trusted":{"type":"b","data":true},
        \\     "Connected":{"type":"b","data":true},
        \\     "RSSI":{"type":"n","data":-48}
        \\   },
        \\   "org.bluez.Battery1":{"Percentage":{"type":"y","data":97}}
        \\ },
        \\ "/org/bluez/hci0/dev_94_DB_56_AA_BB_CC":{
        \\   "org.bluez.Device1":{
        \\     "Address":{"type":"s","data":"94:DB:56:AA:BB:CC"},
        \\     "Name":{"type":"s","data":"WF-1000XM5"},
        \\     "Paired":{"type":"b","data":false},
        \\     "Connected":{"type":"b","data":false}
        \\   }
        \\ },
        \\ "/org/bluez/hci0/dev_D3_A5_4E_38_24_AA/service0021":{
        \\   "org.bluez.GattService1":{"UUID":{"type":"s","data":"00001812"}}
        \\ }
        \\}]}
    ;
    const snap = parseBluetoothSnapshot(gpa, json);
    try std.testing.expect(snap.has_adapter);
    try std.testing.expect(snap.powered);
    try std.testing.expect(snap.discoverable);
    try std.testing.expectEqualStrings("hci0", snap.adapterId());
    try std.testing.expectEqualStrings("nixos", snap.adapterName());
    try std.testing.expectEqualStrings("3C:E9:F7:DE:16:CD", snap.adapterAddress());
    try std.testing.expectEqual(@as(usize, 2), snap.count);
    try std.testing.expectEqual(@as(usize, 1), snap.connected_count);

    // Sorted by address: 94... before D3...
    const wf = &snap.devices[0];
    try std.testing.expectEqualStrings("94:DB:56:AA:BB:CC", wf.address());
    try std.testing.expectEqualStrings("WF-1000XM5", wf.name());
    try std.testing.expectEqual(@as(?u8, null), wf.battery);
    try std.testing.expect(!wf.paired);
    try std.testing.expect(!wf.connected);

    const kb = &snap.devices[1];
    try std.testing.expectEqualStrings("Keychron B6 Pro", kb.name());
    try std.testing.expectEqualStrings("input-keyboard", kb.icon());
    try std.testing.expectEqual(@as(?u8, 97), kb.battery);
    try std.testing.expectEqual(@as(?i32, -48), kb.rssi);
    try std.testing.expect(kb.paired and kb.bonded and kb.trusted and kb.connected);
    try std.testing.expectEqualStrings("Keychron B6 Pro", snap.findByAddress("D3:A5:4E:38:24:AA").?.name());

    try std.testing.expectEqual(glyph_off, "\u{f00b2}");
    try std.testing.expectEqual(glyph_on, "\u{f00af}");
    try std.testing.expectEqual(glyph_connected, "\u{f00b1}");
    try std.testing.expectEqualStrings("\u{f11c}", glyphForIcon("input-keyboard"));
    try std.testing.expectEqualStrings("\u{f11b}", glyphForIcon("input-gaming"));
    try std.testing.expectEqualStrings("\u{f025}", glyphForIcon("audio-headset"));
    try std.testing.expectEqualStrings("\u{f025}", glyphForIcon("audio-headphones"));
    try std.testing.expectEqualStrings("\u{f245}", glyphForIcon("input-mouse"));
    try std.testing.expectEqualStrings("\u{f10b}", glyphForIcon("phone"));
    try std.testing.expectEqualStrings("\u{f108}", glyphForIcon("computer"));
    try std.testing.expectEqualStrings("\u{f294}", glyphForIcon("unknown"));
}

test "snapshot parsing handles missing adapter and malformed JSON" {
    const gpa = std.testing.allocator;
    const none = parseBluetoothSnapshot(gpa, "{\"type\":\"a{oa{sa{sv}}}\",\"data\":[{}]}");
    try std.testing.expect(!none.has_adapter);
    try std.testing.expectEqual(@as(usize, 0), none.count);
    const bad = parseBluetoothSnapshot(gpa, "not json");
    try std.testing.expect(!bad.has_adapter);
}

test "agent output sanitization and prompt parsing" {
    var dst: [512]u8 = @splat(0);
    var len: usize = 0;
    var esc: u8 = 0;
    const raw = "\x1b[0;94m[bluetooth]\x1b[0m# \r\x1b[1;93mConfirm passkey 123456 (yes/no):\x1b[0m ";
    feedSanitized(&dst, &len, raw, &esc);
    const clean = dst[0..len];
    try std.testing.expect(std.mem.find(u8, clean, "\x1b") == null);
    try std.testing.expect(std.mem.find(u8, clean, "\r") == null);
    const p = parseAgentPrompt(clean).?;
    try std.testing.expectEqual(PromptKind.confirm, p.kind);
    try std.testing.expectEqualStrings("123456", p.code());
    try std.testing.expect(p.expectsResponse());

    const pin = parseAgentPrompt("Enter PIN code: ").?;
    try std.testing.expectEqual(PromptKind.pin, pin.kind);
    const passkey = parseAgentPrompt("Enter passkey (number in 0-999999): ").?;
    try std.testing.expectEqual(PromptKind.passkey, passkey.kind);
    const accept = parseAgentPrompt("Accept pairing (yes/no): ").?;
    try std.testing.expectEqual(PromptKind.accept, accept.kind);
    const authorize = parseAgentPrompt("Authorize service Audio Sink (yes/no): ").?;
    try std.testing.expectEqual(PromptKind.authorize, authorize.kind);
    try std.testing.expectEqualStrings("Audio Sink", authorize.text());
    const dpin = parseAgentPrompt("PIN code: 654321").?;
    try std.testing.expectEqual(PromptKind.display_pin, dpin.kind);
    try std.testing.expectEqualStrings("654321", dpin.code());
    try std.testing.expect(!dpin.expectsResponse());
    const dpass = parseAgentPrompt("Passkey: 123456 (entered 0)").?;
    try std.testing.expectEqual(PromptKind.display_passkey, dpass.kind);
    try std.testing.expectEqualStrings("123456", dpass.code());

    // Ensure Enter PIN code is not misclassified as display PIN code.
    try std.testing.expectEqual(PromptKind.pin, parseAgentPrompt("Enter PIN code: ").?.kind);
    try std.testing.expect(parseAgentPrompt("[bluetooth]# ") == null);

    var mac_buf: [addr_cap]u8 = @splat(0);
    var mac_len: usize = 0;
    try std.testing.expect(findMac("Device D3:A5:4E:38:24:AA pairing", &mac_buf, &mac_len));
    try std.testing.expectEqualStrings("D3:A5:4E:38:24:AA", mac_buf[0..mac_len]);
}

test "notification body formatting and connected diff" {
    var buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings("Connected 98%", connectedNotificationBody(98, &buf));
    try std.testing.expectEqualStrings("Connected", connectedNotificationBody(null, &buf));
    try std.testing.expectEqualStrings("Disconnected", disconnected_body);

    var prev: Snapshot = .{ .has_adapter = true, .powered = true };
    var d1: Device = .{};
    const a1 = "D3:A5:4E:38:24:AA";
    copyInto(&d1.addr_buf, &d1.addr_len, a1);
    copyInto(&d1.name_buf, &d1.name_len, "Keychron B6 Pro");
    copyInto(&d1.icon_buf, &d1.icon_len, "input-keyboard");
    d1.battery = 97;
    d1.connected = false;
    prev.devices[0] = d1;
    prev.count = 1;

    var cur = prev;
    cur.devices[0].connected = true;
    cur.connected_count = 1;

    var events_buf: [max_devices * 2]ConnEvent = @splat(.{});
    const ev1 = diffConnected(&prev, &cur, events_buf[0..]);
    try std.testing.expectEqual(@as(usize, 1), ev1.len);
    try std.testing.expectEqual(ConnEventKind.connected, ev1[0].kind);
    try std.testing.expectEqualStrings("Keychron B6 Pro", ev1[0].name());
    try std.testing.expectEqual(@as(?u8, 97), ev1[0].battery);

    // Now disconnect.
    var cur2 = cur;
    cur2.devices[0].connected = false;
    cur2.connected_count = 0;
    const ev2 = diffConnected(&cur, &cur2, events_buf[0..]);
    try std.testing.expectEqual(@as(usize, 1), ev2.len);
    try std.testing.expectEqual(ConnEventKind.disconnected, ev2[0].kind);
    try std.testing.expectEqualStrings("D3:A5:4E:38:24:AA", ev2[0].address());

    // Unchanged snapshot produces no events and compares equal.
    try std.testing.expect(snapshotsEqual(&cur, &cur));
    try std.testing.expectEqual(@as(usize, 0), diffConnected(&cur, &cur, events_buf[0..]).len);
}
