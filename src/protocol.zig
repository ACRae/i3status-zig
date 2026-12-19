//! i3bar JSON protocol: header, infinite status array framing, block serialization,
//! and click-event parsing.

const std = @import("std");
const Io = std.Io;

pub const Align = enum {
    left,
    center,
    right,
};

pub const Block = struct {
    name: []const u8 = "",
    instance: ?[]const u8 = null,
    full_text: []const u8,
    short_text: ?[]const u8 = null,
    color: ?[]const u8 = null,
    background: ?[]const u8 = null,
    min_width: ?u32 = null,
    @"align": ?Align = null,
    separator: ?bool = null,
    separator_block_width: ?u32 = null,
    urgent: ?bool = null,
    markup: ?[]const u8 = null,
};

/// First line sent to swaybar; must be followed by a newline and flushed.
pub const header = "{\"version\":1,\"click_events\":true}\n";

pub fn writeHeader(w: *Io.Writer) Io.Writer.Error!void {
    try w.writeAll(header);
}

/// Opens the never-closed outer status array.
pub fn writeBodyOpen(w: *Io.Writer) Io.Writer.Error!void {
    try w.writeAll("[\n");
}

/// Writes one status array (a complete JSON array of blocks). The caller is
/// responsible for writing `,\n` before subsequent statuses.
pub fn writeStatus(w: *Io.Writer, blocks: []const Block) Io.Writer.Error!void {
    var jws: std.json.Stringify = .{ .writer = w };
    try jws.beginArray();
    for (blocks) |block| {
        try writeBlock(&jws, block);
    }
    try jws.endArray();
}

fn writeBlock(jws: *std.json.Stringify, block: Block) Io.Writer.Error!void {
    try jws.beginObject();
    try jws.objectField("full_text");
    try jws.write(block.full_text);

    if (block.short_text) |v| {
        try jws.objectField("short_text");
        try jws.write(v);
    }
    if (block.name.len > 0) {
        try jws.objectField("name");
        try jws.write(block.name);
    }
    if (block.instance) |v| {
        try jws.objectField("instance");
        try jws.write(v);
    }
    if (block.color) |v| {
        try jws.objectField("color");
        try jws.write(v);
    }
    if (block.background) |v| {
        try jws.objectField("background");
        try jws.write(v);
    }
    if (block.min_width) |v| {
        try jws.objectField("min_width");
        try jws.write(v);
    }
    if (block.@"align") |v| {
        try jws.objectField("align");
        try jws.write(@tagName(v));
    }
    if (block.separator) |v| {
        try jws.objectField("separator");
        try jws.write(v);
    }
    if (block.separator_block_width) |v| {
        try jws.objectField("separator_block_width");
        try jws.write(v);
    }
    if (block.urgent) |v| {
        try jws.objectField("urgent");
        try jws.write(v);
    }
    if (block.markup) |v| {
        try jws.objectField("markup");
        try jws.write(v);
    }
    try jws.endObject();
}

pub const ClickEvent = struct {
    name: ?[]const u8 = null,
    instance: ?[]const u8 = null,
    button: i32 = 0,
    event: ?i32 = null,
    x: f64 = 0,
    y: f64 = 0,
    relative_x: f64 = 0,
    relative_y: f64 = 0,
    width: f64 = 0,
    height: f64 = 0,
    scale: ?f64 = null,

    /// Block centre in output-local coordinates.
    pub fn centerX(self: ClickEvent) f64 {
        return self.x - self.relative_x + self.width / 2.0;
    }
};

pub const ParsedClick = struct {
    parsed: std.json.Parsed(std.json.Value),
    event: ClickEvent,

    pub fn deinit(self: *ParsedClick) void {
        self.parsed.deinit();
    }
};

/// Parses one line from swaybar's click-event stream. Returns null for the
/// framing `[`, empty lines, malformed JSON, or non-object values.
pub fn parseClickLine(gpa: std.mem.Allocator, raw_line: []const u8) !?ParsedClick {
    var line = std.mem.trim(u8, raw_line, " \t\r\n");
    if (line.len == 0) return null;
    if (line[0] == ',') line = std.mem.trimStart(u8, line[1..], " \t\r\n");
    if (line.len == 0 or std.mem.eql(u8, line, "[")) return null;
    if (line[0] == '[') line = std.mem.trimStart(u8, line[1..], " \t\r\n");
    if (line.len > 0 and line[line.len - 1] == ']') line = std.mem.trimEnd(u8, line[0 .. line.len - 1], " \t\r\n");
    if (line.len == 0 or line[0] != '{') return null;

    const parsed = std.json.parseFromSlice(std.json.Value, gpa, line, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    switch (parsed.value) {
        .object => |obj| {
            var event: ClickEvent = .{};
            if (getString(obj.get("name"))) |v| event.name = v;
            if (getString(obj.get("instance"))) |v| event.instance = v;
            if (getNumber(obj.get("button"))) |n| event.button = @intFromFloat(n);
            if (getNumber(obj.get("event"))) |n| event.event = @intFromFloat(n);
            event.x = getNumber(obj.get("x")) orelse 0;
            event.y = getNumber(obj.get("y")) orelse 0;
            event.relative_x = getNumber(obj.get("relative_x")) orelse 0;
            event.relative_y = getNumber(obj.get("relative_y")) orelse 0;
            event.width = getNumber(obj.get("width")) orelse 0;
            event.height = getNumber(obj.get("height")) orelse 0;
            event.scale = getNumber(obj.get("scale"));
            return .{ .parsed = parsed, .event = event };
        },
        else => {
            var p = parsed;
            p.deinit();
            return null;
        },
    }
}

fn getString(v: ?std.json.Value) ?[]const u8 {
    const value = v orelse return null;
    return switch (value) {
        .string => |s| s,
        else => null,
    };
}

fn getNumber(v: ?std.json.Value) ?f64 {
    const value = v orelse return null;
    return switch (value) {
        .integer => |i| @floatFromInt(i),
        .float => |f| f,
        .number_string => |s| std.fmt.parseFloat(f64, s) catch null,
        else => null,
    };
}

test "framing: header, body open, status and separators" {
    const gpa = std.testing.allocator;
    var out: Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    const w = &out.writer;

    try writeHeader(w);
    try writeBodyOpen(w);
    const blocks1 = [_]Block{.{ .name = "time", .full_text = " Sat ", .min_width = 100 }};
    try writeStatus(w, &blocks1);
    try w.writeAll(",\n");
    const blocks2 = [_]Block{.{ .name = "cpu", .full_text = " 0% ", .separator = false }};
    try writeStatus(w, &blocks2);

    const expected =
        "{\"version\":1,\"click_events\":true}\n" ++
        "[\n" ++
        "[{\"full_text\":\" Sat \",\"name\":\"time\",\"min_width\":100}]" ++
        ",\n" ++
        "[{\"full_text\":\" 0% \",\"name\":\"cpu\",\"separator\":false}]";
    try std.testing.expectEqualStrings(expected, out.written());
}

test "block JSON escapes strings and emits align" {
    const gpa = std.testing.allocator;
    var out: Io.Writer.Allocating = .init(gpa);
    defer out.deinit();

    const blocks = [_]Block{.{
        .name = "net",
        .instance = "inst\"1",
        .full_text = " \"quoted\"\\\n",
        .color = "#cdd6f4",
        .background = "#00000000",
        .min_width = 120,
        .@"align" = .right,
        .separator = false,
        .separator_block_width = 0,
        .urgent = true,
        .markup = "none",
    }};
    try writeStatus(&out.writer, &blocks);
    const expected =
        "[{\"full_text\":\" \\\"quoted\\\"\\\\\\n\",\"name\":\"net\",\"instance\":\"inst\\\"1\"," ++
        "\"color\":\"#cdd6f4\",\"background\":\"#00000000\",\"min_width\":120," ++
        "\"align\":\"right\",\"separator\":false,\"separator_block_width\":0," ++
        "\"urgent\":true,\"markup\":\"none\"}]";
    try std.testing.expectEqualStrings(expected, out.written());
}

test "click event parsing: comma framing, geometry and integer/float coords" {
    const gpa = std.testing.allocator;

    const first = ",{\"name\":\"time\",\"instance\":\"i\",\"button\":1,\"event\":272,\"x\":1800,\"y\":12,\"relative_x\":30,\"relative_y\":0,\"width\":100,\"height\":25,\"scale\":1}";
    var p1 = (try parseClickLine(gpa, first)) orelse return error.TestExpectedEqual;
    defer p1.deinit();
    try std.testing.expectEqualStrings("time", p1.event.name.?);
    try std.testing.expectEqualStrings("i", p1.event.instance.?);
    try std.testing.expectEqual(@as(i32, 1), p1.event.button);
    try std.testing.expectEqual(@as(?i32, 272), p1.event.event);
    try std.testing.expectApproxEqAbs(@as(f64, 1820), p1.event.centerX(), 0.001);
    try std.testing.expectEqual(@as(?f64, 1), p1.event.scale);

    const float_line = "{\"name\":\"cpu\",\"button\":1,\"x\":100.5,\"y\":2.0,\"relative_x\":5.25,\"width\":80.5,\"height\":25}";
    var p2 = (try parseClickLine(gpa, float_line)) orelse return error.TestExpectedEqual;
    defer p2.deinit();
    try std.testing.expectApproxEqAbs(@as(f64, 135.5), p2.event.centerX(), 0.001);
}

test "click event parsing drops framing and malformed lines" {
    const gpa = std.testing.allocator;
    try std.testing.expect((try parseClickLine(gpa, "[\n")) == null);
    try std.testing.expect((try parseClickLine(gpa, "   \n")) == null);
    try std.testing.expect((try parseClickLine(gpa, ",not json\n")) == null);
    try std.testing.expect((try parseClickLine(gpa, "[1,2,3]\n")) == null);
}
