//! Direct sway IPC client over $SWAYSOCK and pure JSON helpers.

const std = @import("std");
const Io = std.Io;

pub const msg_run_command: u32 = 0;
pub const msg_subscribe: u32 = 2;
pub const msg_get_outputs: u32 = 3;
pub const msg_get_tree: u32 = 4;
pub const msg_get_bar_config: u32 = 6;
pub const msg_get_inputs: u32 = 100;

pub const magic = "i3-ipc";
pub const header_len = 14;

pub const Header = struct {
    payload_len: u32,
    msg_type: u32,
};

pub fn encodeHeader(buf: *[header_len]u8, msg_type: u32, payload_len: u32) void {
    @memcpy(buf[0..6], magic);
    std.mem.writeInt(u32, buf[6..10], payload_len, .little);
    std.mem.writeInt(u32, buf[10..14], msg_type, .little);
}

pub fn decodeHeader(buf: *const [header_len]u8) !Header {
    if (!std.mem.eql(u8, buf[0..6], magic)) return error.BadMagic;
    return .{
        .payload_len = std.mem.readInt(u32, buf[6..10], .little),
        .msg_type = std.mem.readInt(u32, buf[10..14], .little),
    };
}

pub const Message = struct {
    msg_type: u32,
    payload: []u8,
};

const max_payload_len: u32 = 16 * 1024 * 1024;

fn waitReadable(fd: std.posix.fd_t, timeout_ms: i32) !void {
    var fds = [_]std.posix.pollfd{.{ .fd = fd, .events = std.posix.POLL.IN, .revents = 0 }};
    const ready = try std.posix.poll(&fds, timeout_ms);
    if (ready == 0) return error.Timeout;
    if (fds[0].revents & (std.posix.POLL.IN | std.posix.POLL.HUP | std.posix.POLL.ERR) == 0) return error.Timeout;
}

fn readExact(io: Io, stream: *const Io.net.Stream, buf: []u8) !void {
    var filled: usize = 0;
    while (filled < buf.len) {
        var bufs = [_][]u8{buf[filled..]};
        const n = try stream.read(io, &bufs);
        if (n == 0) return error.EndOfStream;
        filled += n;
    }
}

fn writeMessage(io: Io, stream: *const Io.net.Stream, msg_type: u32, payload: []const u8) !void {
    var hdr: [header_len]u8 = undefined;
    encodeHeader(&hdr, msg_type, @intCast(payload.len));
    var buf: [4096]u8 = undefined;
    var writer = stream.writer(io, &buf);
    try writer.interface.writeAll(&hdr);
    try writer.interface.writeAll(payload);
    try writer.interface.flush();
}

fn readMessage(gpa: std.mem.Allocator, io: Io, stream: *const Io.net.Stream, timeout_ms: i32) !Message {
    try waitReadable(stream.socket.handle, timeout_ms);
    var hdr_buf: [header_len]u8 = undefined;
    try readExact(io, stream, &hdr_buf);
    const hdr = try decodeHeader(&hdr_buf);
    if (hdr.payload_len > max_payload_len) return error.PayloadTooLong;
    const payload = try gpa.alloc(u8, hdr.payload_len);
    errdefer gpa.free(payload);
    try readExact(io, stream, payload);
    return .{ .msg_type = hdr.msg_type, .payload = payload };
}

fn connect(io: Io, socket_path: []const u8) !Io.net.Stream {
    const addr = try Io.net.UnixAddress.init(socket_path);
    return addr.connect(io);
}

/// Sends one IPC request and returns the owned reply payload.
pub fn request(
    gpa: std.mem.Allocator,
    io: Io,
    socket_path: []const u8,
    msg_type: u32,
    payload: []const u8,
    timeout_ms: i32,
) ![]u8 {
    var stream = try connect(io, socket_path);
    defer stream.close(io);
    try writeMessage(io, &stream, msg_type, payload);
    const msg = try readMessage(gpa, io, &stream, timeout_ms);
    if (msg.msg_type != msg_type) {
        gpa.free(msg.payload);
        return error.UnexpectedReply;
    }
    return msg.payload;
}

pub const Subscription = struct {
    stream: Io.net.Stream,

    pub fn fd(self: *const Subscription) std.posix.fd_t {
        return self.stream.socket.handle;
    }

    pub fn close(self: *Subscription, io: Io) void {
        self.stream.close(io);
    }

    /// Reads and discards one event message from the subscription socket.
    pub fn drainEvent(self: *Subscription, gpa: std.mem.Allocator, io: Io) !void {
        const msg = try readMessage(gpa, io, &self.stream, 500);
        gpa.free(msg.payload);
    }
};

/// Opens a persistent input-event subscription. The SUBSCRIBE reply is consumed.
pub fn subscribeInputs(
    gpa: std.mem.Allocator,
    io: Io,
    socket_path: []const u8,
    timeout_ms: i32,
) !Subscription {
    var stream = try connect(io, socket_path);
    errdefer stream.close(io);
    try writeMessage(io, &stream, msg_subscribe, "[\"input\"]");
    const reply = try readMessage(gpa, io, &stream, timeout_ms);
    defer gpa.free(reply.payload);
    if (reply.msg_type != msg_subscribe) return error.UnexpectedReply;
    if (std.mem.find(u8, reply.payload, "\"success\":true") == null and
        std.mem.find(u8, reply.payload, "\"success\": true") == null)
    {
        return error.SubscribeFailed;
    }
    return .{ .stream = stream };
}

pub fn runCommand(gpa: std.mem.Allocator, io: Io, socket_path: []const u8, command: []const u8) !void {
    // Sway's RUN_COMMAND takes the command string raw (not JSON-quoted), unlike
    // the historical i3 IPC documentation; verified against sway 1.12.
    const reply = try request(gpa, io, socket_path, msg_run_command, command, 500);
    defer gpa.free(reply);
    if (std.mem.find(u8, reply, "\"success\": false") != null or
        std.mem.find(u8, reply, "\"success\":false") != null)
    {
        return error.CommandFailed;
    }
}

pub fn getInputs(gpa: std.mem.Allocator, io: Io, socket_path: []const u8) ![]u8 {
    return request(gpa, io, socket_path, msg_get_inputs, "", 500);
}

pub fn getOutputs(gpa: std.mem.Allocator, io: Io, socket_path: []const u8) ![]u8 {
    return request(gpa, io, socket_path, msg_get_outputs, "", 500);
}

pub fn getTree(gpa: std.mem.Allocator, io: Io, socket_path: []const u8) ![]u8 {
    return request(gpa, io, socket_path, msg_get_tree, "", 500);
}

/// Returns the ids of all configured bars (GET_BAR_CONFIG with empty payload).
pub fn parseFirstBarId(allocator: std.mem.Allocator, json: []const u8) !?[]const u8 {
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, json, .{});
    if (parsed.value != .array) return null;
    if (parsed.value.array.items.len == 0) return null;
    const first = parsed.value.array.items[0];
    if (first != .string) return null;
    return first.string;
}

pub const BarInfo = struct {
    font: ?[]u8 = null,
    background: ?[]u8 = null,
    statusline: ?[]u8 = null,
    bar_height: ?i32 = null,
    status_edge_padding: ?i32 = null,

    pub fn deinit(self: *BarInfo, allocator: std.mem.Allocator) void {
        if (self.font) |v| allocator.free(v);
        if (self.background) |v| allocator.free(v);
        if (self.statusline) |v| allocator.free(v);
        self.* = .{};
    }
};

fn dupeStringValue(allocator: std.mem.Allocator, value: std.json.Value) !?[]u8 {
    if (value != .string or value.string.len == 0) return null;
    return try allocator.dupe(u8, value.string);
}

/// Extracts the bar font/colors/metrics from a GET_BAR_CONFIG reply object.
pub fn parseBarInfo(allocator: std.mem.Allocator, json: []const u8) !?BarInfo {
    var arena_inst = std.heap.ArenaAllocator.init(allocator);
    defer arena_inst.deinit();
    const parsed = try std.json.parseFromSlice(std.json.Value, arena_inst.allocator(), json, .{});
    if (parsed.value != .object) return null;
    const obj = parsed.value.object;
    var info: BarInfo = .{};
    errdefer info.deinit(allocator);
    if (obj.get("font")) |v| info.font = try dupeStringValue(allocator, v);
    if (obj.get("colors")) |colors_v| {
        if (colors_v == .object) {
            const colors = colors_v.object;
            if (colors.get("background")) |v| info.background = try dupeStringValue(allocator, v);
            if (colors.get("statusline")) |v| info.statusline = try dupeStringValue(allocator, v);
        }
    }
    if (obj.get("bar_height")) |v| {
        if (v == .integer) info.bar_height = @intCast(v.integer);
    }
    if (obj.get("status_edge_padding")) |v| {
        if (v == .integer) info.status_edge_padding = @intCast(v.integer);
    }
    if (info.font == null and info.background == null and info.statusline == null and
        info.bar_height == null and info.status_edge_padding == null)
    {
        info.deinit(allocator);
        return null;
    }
    return info;
}

/// Reads the first configured sway bar's font, colors and metrics via
/// GET_BAR_CONFIG. Returns null when no sway bar/socket is available.
pub fn getBarInfo(gpa: std.mem.Allocator, io: Io, socket_path: []const u8) !?BarInfo {
    const list = try request(gpa, io, socket_path, msg_get_bar_config, "", 500);
    defer gpa.free(list);
    var arena_inst = std.heap.ArenaAllocator.init(gpa);
    defer arena_inst.deinit();
    const bar_id = (try parseFirstBarId(arena_inst.allocator(), list)) orelse return null;
    const config_json = try request(gpa, io, socket_path, msg_get_bar_config, bar_id, 500);
    defer gpa.free(config_json);
    return parseBarInfo(gpa, config_json) catch null;
}

// --- keyboard layout helpers ------------------------------------------------------

pub const LayoutInfo = struct {
    active_index: ?i64 = null,
    active_name: ?[]const u8 = null,
    layout_names: []const []const u8 = &.{},
};

/// Extracts the first keyboard with an active layout name from GET_INPUTS JSON.
/// Returned slices live in `allocator`'s lifetime (typically an arena).
pub fn parseActiveLayout(allocator: std.mem.Allocator, json: []const u8) !?LayoutInfo {
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, json, .{});
    if (parsed.value != .array) return null;
    for (parsed.value.array.items) |item| {
        if (item != .object) continue;
        const obj = item.object;
        const typ = obj.get("type") orelse continue;
        if (typ != .string or !std.mem.eql(u8, typ.string, "keyboard")) continue;
        const name_value = obj.get("xkb_active_layout_name") orelse continue;
        if (name_value == .null) continue;

        var info: LayoutInfo = .{};
        if (name_value == .string) info.active_name = name_value.string;
        if (obj.get("xkb_active_layout_index")) |v| {
            if (v == .integer) info.active_index = v.integer;
        }
        if (obj.get("xkb_layout_names")) |v| {
            if (v == .array) {
                var names: std.ArrayList([]const u8) = .empty;
                for (v.array.items) |n| {
                    if (n == .string) try names.append(allocator, n.string);
                }
                info.layout_names = try names.toOwnedSlice(allocator);
            }
        }
        return info;
    }
    return null;
}

/// Parses layout codes from the first `xkb_layout "pt,us"` line in sway config.
pub fn parseXkbLayoutCodes(allocator: std.mem.Allocator, config_text: []const u8) ![]const []const u8 {
    var lines = std.mem.splitScalar(u8, config_text, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \t\r");
        if (!std.mem.startsWith(u8, line, "xkb_layout")) continue;
        if (line.len > "xkb_layout".len and line["xkb_layout".len] != ' ' and line["xkb_layout".len] != '\t') continue;
        const first_quote = std.mem.findScalar(u8, line, '"') orelse continue;
        const rest = line[first_quote + 1 ..];
        const end_quote = std.mem.findScalar(u8, rest, '"') orelse continue;
        const value = rest[0..end_quote];

        var codes: std.ArrayList([]const u8) = .empty;
        errdefer codes.deinit(allocator);
        var parts = std.mem.splitScalar(u8, value, ',');
        while (parts.next()) |part| {
            const code = std.mem.trim(u8, part, " \t\r");
            if (code.len == 0) continue;
            try codes.append(allocator, try allocator.dupe(u8, code));
        }
        return try codes.toOwnedSlice(allocator);
    }
    return &.{};
}

fn fallbackLayoutCode(name: []const u8) ?[]const u8 {
    if (containsIgnoreCase(name, "portug")) return "pt";
    if (containsIgnoreCase(name, "english") and containsIgnoreCase(name, "us")) return "us";
    if (containsIgnoreCase(name, "united states")) return "us";
    if (containsIgnoreCase(name, "english") and containsIgnoreCase(name, "uk")) return "gb";
    if (containsIgnoreCase(name, "united kingdom")) return "gb";
    if (containsIgnoreCase(name, "spanish")) return "es";
    if (containsIgnoreCase(name, "french")) return "fr";
    if (containsIgnoreCase(name, "german")) return "de";
    if (containsIgnoreCase(name, "italian")) return "it";
    if (containsIgnoreCase(name, "dutch")) return "nl";
    if (containsIgnoreCase(name, "polish")) return "pl";
    if (containsIgnoreCase(name, "swedish")) return "se";
    if (containsIgnoreCase(name, "norwegian")) return "no";
    if (containsIgnoreCase(name, "danish")) return "dk";
    if (containsIgnoreCase(name, "finnish")) return "fi";
    if (containsIgnoreCase(name, "czech")) return "cz";
    if (containsIgnoreCase(name, "japanese")) return "jp";
    if (containsIgnoreCase(name, "chinese")) return "cn";
    if (name.len == 2) return name;
    return null;
}

fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (haystack.len < needle.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        var ok = true;
        for (needle, 0..) |nc, j| {
            if (std.ascii.toLower(haystack[i + j]) != std.ascii.toLower(nc)) {
                ok = false;
                break;
            }
        }
        if (ok) return true;
    }
    return false;
}

/// Selects and uppercases the active layout code from sway config + GET_INPUTS.
/// Returns an allocated string owned by `allocator`'s lifetime.
pub fn selectLayoutCode(
    allocator: std.mem.Allocator,
    config_text: []const u8,
    inputs_json: []const u8,
) !?[]u8 {
    const info = (try parseActiveLayout(allocator, inputs_json)) orelse return null;
    const codes = try parseXkbLayoutCodes(allocator, config_text);

    var selected: ?[]const u8 = null;
    if (info.active_index) |idx| {
        if (idx >= 0 and @as(usize, @intCast(idx)) < codes.len) {
            selected = codes[@intCast(idx)];
        }
    }
    if (selected == null) {
        const name: ?[]const u8 = blk: {
            if (info.active_index) |idx| {
                if (idx >= 0 and @as(usize, @intCast(idx)) < info.layout_names.len) {
                    break :blk info.layout_names[@intCast(idx)];
                }
            }
            break :blk info.active_name;
        };
        if (name) |n| selected = fallbackLayoutCode(n);
    }
    if (selected == null and codes.len > 0) selected = codes[0];
    const code = selected orelse return null;

    const out = try allocator.alloc(u8, code.len);
    for (code, 0..) |c, i| out[i] = std.ascii.toUpper(c);
    return out;
}

// --- calendar helpers -------------------------------------------------------------

pub const Rect = struct {
    x: i32 = 0,
    y: i32 = 0,
    width: i32 = 0,
    height: i32 = 0,
};

fn intField(obj: std.json.ObjectMap, name: []const u8) ?i32 {
    const v = obj.get(name) orelse return null;
    return switch (v) {
        .integer => |i| @intCast(i),
        .float => |f| @intFromFloat(f),
        else => null,
    };
}

fn parseRect(v: std.json.Value) ?Rect {
    if (v != .object) return null;
    const obj = v.object;
    return .{
        .x = intField(obj, "x") orelse 0,
        .y = intField(obj, "y") orelse 0,
        .width = intField(obj, "width") orelse 0,
        .height = intField(obj, "height") orelse 0,
    };
}

/// Returns the rect of the focused output from GET_OUTPUTS JSON.
pub fn focusedOutputRect(allocator: std.mem.Allocator, json: []const u8) !?Rect {
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, json, .{});
    defer parsed.deinit();
    if (parsed.value != .array) return null;
    for (parsed.value.array.items) |item| {
        if (item != .object) continue;
        const obj = item.object;
        const focused = obj.get("focused") orelse continue;
        if (focused != .bool or !focused.bool) continue;
        const rect_value = obj.get("rect") orelse continue;
        return parseRect(rect_value);
    }
    return null;
}

// --- tests ------------------------------------------------------------------------

fn serveOne(
    io: Io,
    server: *Io.net.Server,
    expected_type: u32,
    expected_payload: []const u8,
    ok: *std.atomic.Value(bool),
) void {
    var conn = server.accept(io) catch return;
    defer conn.close(io);

    var hdr_buf: [header_len]u8 = undefined;
    readExact(io, &conn, &hdr_buf) catch return;
    const hdr = decodeHeader(&hdr_buf) catch return;
    if (hdr.payload_len > 512) return;
    var payload_buf: [512]u8 = undefined;
    readExact(io, &conn, payload_buf[0..hdr.payload_len]) catch return;
    const matches = hdr.msg_type == expected_type and
        std.mem.eql(u8, payload_buf[0..hdr.payload_len], expected_payload);

    const reply_payload = "{\"success\": true}";
    var reply_hdr: [header_len]u8 = undefined;
    encodeHeader(&reply_hdr, expected_type, reply_payload.len);
    var wbuf: [128]u8 = undefined;
    var writer = conn.writer(io, &wbuf);
    writer.interface.writeAll(&reply_hdr) catch return;
    writer.interface.writeAll(reply_payload) catch return;
    writer.interface.flush() catch return;
    ok.store(matches, .seq_cst);
}

test "IPC request round trip sends raw RUN_COMMAND payload" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    const sock_path = try gpa.print("/tmp/i3status-zig-sway-test-{d}.sock", .{std.os.linux.getpid()});
    defer gpa.free(sock_path);
    defer std.Io.Dir.cwd().deleteFile(io, sock_path) catch {};

    const ua = try Io.net.UnixAddress.init(sock_path);
    var server = try ua.listen(io, .{});
    defer server.deinit(io);

    var ok = std.atomic.Value(bool).init(false);
    const thread = try std.Thread.spawn(.{}, serveOne, .{ io, &server, msg_run_command, "reload", &ok });

    try runCommand(gpa, io, sock_path, "reload");
    thread.join();
    try std.testing.expect(ok.load(.seq_cst));
}

test "IPC header encode/decode" {
    var buf: [header_len]u8 = undefined;
    encodeHeader(&buf, msg_get_outputs, 4242);
    try std.testing.expectEqualStrings("i3-ipc", buf[0..6]);
    try std.testing.expectEqualSlices(u8, &.{ 0x92, 0x10, 0x00, 0x00 }, buf[6..10]);
    try std.testing.expectEqualSlices(u8, &.{ 0x03, 0x00, 0x00, 0x00 }, buf[10..14]);
    const hdr = try decodeHeader(&buf);
    try std.testing.expectEqual(@as(u32, 4242), hdr.payload_len);
    try std.testing.expectEqual(msg_get_outputs, hdr.msg_type);
    var bad: [header_len]u8 = @splat(0);
    @memcpy(bad[0..6], "not-ip");
    try std.testing.expectError(error.BadMagic, decodeHeader(&bad));
}

test "keyboard layout detection from config plus active index" {
    const gpa = std.testing.allocator;
    var arena_inst = std.heap.ArenaAllocator.init(gpa);
    defer arena_inst.deinit();

    const config =
        \\input type:keyboard {
        \\    xkb_layout "pt,us"
        \\}
    ;
    const inputs =
        \\[{"type":"keyboard","xkb_layout_names":["Portuguese","English (US)"],"xkb_active_layout_index":1,"xkb_active_layout_name":"English (US)"}]
    ;
    const code = (try selectLayoutCode(arena_inst.allocator(), config, inputs)).?;
    try std.testing.expectEqualStrings("US", code);

    const inputs0 =
        \\[{"type":"keyboard","xkb_layout_names":["Portuguese","English (US)"],"xkb_active_layout_index":0,"xkb_active_layout_name":"Portuguese"}]
    ;
    const code0 = (try selectLayoutCode(arena_inst.allocator(), config, inputs0)).?;
    try std.testing.expectEqualStrings("PT", code0);
}

test "keyboard layout fallback mapping and unusual configs" {
    const gpa = std.testing.allocator;
    var arena_inst = std.heap.ArenaAllocator.init(gpa);
    defer arena_inst.deinit();

    const config = "input type:keyboard {\n xkb_layout \",\"\n}\n";
    const inputs =
        \\[{"type":"keyboard","xkb_layout_names":["Portuguese"],"xkb_active_layout_index":0,"xkb_active_layout_name":"Portuguese"}]
    ;
    const code = (try selectLayoutCode(arena_inst.allocator(), config, inputs)).?;
    try std.testing.expectEqualStrings("PT", code);

    const no_keyboard =
        \\[{"type":"pointer","identifier":"x"}]
    ;
    try std.testing.expect((try selectLayoutCode(arena_inst.allocator(), config, no_keyboard)) == null);
}

test "xkb_layout parsing ignores other lines and trims" {
    const gpa = std.testing.allocator;
    var arena_inst = std.heap.ArenaAllocator.init(gpa);
    defer arena_inst.deinit();
    const text =
        \\set $mod Mod4
        \\xkb_layout " pt , us "
        \\xkb_variant " , intl"
    ;
    const codes = try parseXkbLayoutCodes(arena_inst.allocator(), text);
    try std.testing.expectEqual(@as(usize, 2), codes.len);
    try std.testing.expectEqualStrings("pt", codes[0]);
    try std.testing.expectEqualStrings("us", codes[1]);
}

test "focused output lookup" {
    const gpa = std.testing.allocator;
    var arena_inst = std.heap.ArenaAllocator.init(gpa);
    defer arena_inst.deinit();

    const outputs =
        \\[{"name":"DP-1","focused":false,"rect":{"x":0,"y":0,"width":1920,"height":1080}},
        \\ {"name":"HDMI-A-1","focused":true,"rect":{"x":0,"y":0,"width":2560,"height":1440}}]
    ;
    const rect = (try focusedOutputRect(arena_inst.allocator(), outputs)).?;
    try std.testing.expectEqual(@as(i32, 2560), rect.width);
    try std.testing.expectEqual(@as(i32, 1440), rect.height);
}

test "GET_BAR_CONFIG font, colors and metrics parsing" {
    const gpa = std.testing.allocator;
    var arena_inst = std.heap.ArenaAllocator.init(gpa);
    defer arena_inst.deinit();
    const ids = "[ \"bar-0\", \"bar-1\" ]";
    const id = (try parseFirstBarId(arena_inst.allocator(), ids)).?;
    try std.testing.expectEqualStrings("bar-0", id);

    const cfg_json =
        \\{ "id": "bar-0", "font": "JetBrainsMono Nerd Font 10.5", "bar_height": 25,
        \\  "status_edge_padding": 8,
        \\  "colors": { "background": "#1e1e2eff", "statusline": "#cdd6f4ff" } }
    ;
    var info = (try parseBarInfo(gpa, cfg_json)).?;
    defer info.deinit(gpa);
    try std.testing.expectEqualStrings("JetBrainsMono Nerd Font 10.5", info.font.?);
    try std.testing.expectEqualStrings("#1e1e2eff", info.background.?);
    try std.testing.expectEqualStrings("#cdd6f4ff", info.statusline.?);
    try std.testing.expectEqual(@as(?i32, 25), info.bar_height);
    try std.testing.expectEqual(@as(?i32, 8), info.status_edge_padding);
    try std.testing.expect((try parseBarInfo(gpa, "{}")) == null);
    try std.testing.expect((try parseFirstBarId(arena_inst.allocator(), "[]")) == null);
}
