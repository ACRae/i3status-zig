//! Disk usage popup widget: one row per local mounted filesystem with a
//! horizontal usage bar and used/total numbers on the right. Bind-mounted
//! duplicates (such as /nix/store) are skipped.

const std = @import("std");
const Io = std.Io;
const blocks = @import("../blocks.zig");
const config = @import("../config.zig");
const ui = @import("../popup/ui.zig");

pub const max_entries: usize = 16;

const Entry = struct {
    name_buf: [128]u8 = undefined,
    name_len: usize = 0,
    used: u64 = 0,
    total: u64 = 0,
    percent: u8 = 0,

    fn name(self: *const Entry) []const u8 {
        return self.name_buf[0..self.name_len];
    }
};

fn readSmallFile(io: Io, gpa: std.mem.Allocator, path: []const u8, limit: usize) ![]u8 {
    var file = try std.Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);
    var buf: [4096]u8 = undefined;
    var reader = file.readerStreaming(io, &buf);
    return reader.interface.allocRemaining(gpa, .limited(limit));
}

pub fn isRealFilesystem(fstype: []const u8) bool {
    const allowed = [_][]const u8{
        "ext2",    "ext3", "ext4", "xfs", "btrfs", "vfat", "exfat", "ntfs", "ntfs3", "f2fs",
        "iso9660", "udf",
    };
    for (allowed) |fs| {
        if (std.mem.eql(u8, fstype, fs)) return true;
    }
    return false;
}

fn unescapeMount(src: []const u8, dst: *[128]u8) ?[]const u8 {
    var n: usize = 0;
    var i: usize = 0;
    while (i < src.len) {
        if (src[i] == '\\' and i + 3 < src.len and src[i + 1] >= '0' and src[i + 1] <= '7' and
            src[i + 2] >= '0' and src[i + 2] <= '7' and src[i + 3] >= '0' and src[i + 3] <= '7')
        {
            const v = (@as(u16, src[i + 1] - '0') << 6) |
                (@as(u16, src[i + 2] - '0') << 3) |
                @as(u16, src[i + 3] - '0');
            if (n >= dst.len) return null;
            dst[n] = @intCast(v & 0xff);
            n += 1;
            i += 4;
        } else {
            if (n >= dst.len) return null;
            dst[n] = src[i];
            n += 1;
            i += 1;
        }
    }
    return dst[0..n];
}

fn runDf(gpa: std.mem.Allocator, io: Io, mountpoint: []const u8) ?blocks.DiskInfo {
    const res = std.process.run(gpa, io, .{
        .argv = &.{ "df", "-P", "-B1", "--", mountpoint },
        .stdout_limit = .limited(4096),
        .stderr_limit = .limited(1024),
        .timeout = .{ .duration = .{ .raw = Io.Duration.fromMilliseconds(500), .clock = .awake } },
    }) catch return null;
    defer gpa.free(res.stdout);
    defer gpa.free(res.stderr);
    if (!res.term.success()) return null;
    return blocks.parseDf(res.stdout);
}

pub const Widget = struct {
    layout: config.DiskConfig = .{},
    entries: [max_entries]Entry = undefined,
    count: usize = 0,

    pub fn init(io: Io, gpa: std.mem.Allocator, layout: *const config.DiskConfig) Widget {
        var w = Widget{ .layout = layout.* };
        w.discover(io, gpa);
        return w;
    }

    fn discover(self: *Widget, io: Io, gpa: std.mem.Allocator) void {
        const mounts_text = readSmallFile(io, gpa, "/proc/mounts", 64 * 1024) catch return;
        defer gpa.free(mounts_text);

        var seen_devices: [max_entries][]const u8 = undefined;
        var seen_count: usize = 0;

        var lines = std.mem.splitScalar(u8, mounts_text, '\n');
        while (lines.next()) |raw| {
            if (self.count >= max_entries) break;
            const line = std.mem.trim(u8, raw, " \t\r");
            if (line.len == 0) continue;
            var toks = std.mem.tokenizeScalar(u8, line, ' ');
            const device = toks.next() orelse continue;
            const raw_mount = toks.next() orelse continue;
            const fstype = toks.next() orelse continue;
            if (!isRealFilesystem(fstype)) continue;
            var tmp: [128]u8 = undefined;
            const mountpoint = unescapeMount(raw_mount, &tmp) orelse continue;
            if (std.mem.eql(u8, mountpoint, "/nix/store") or std.mem.startsWith(u8, mountpoint, "/nix/store/")) continue;

            var duplicate = false;
            for (seen_devices[0..seen_count]) |seen| {
                if (std.mem.eql(u8, seen, device)) {
                    duplicate = true;
                    break;
                }
            }
            if (duplicate) continue;
            if (seen_count < seen_devices.len) {
                seen_devices[seen_count] = device;
                seen_count += 1;
            }

            const info = runDf(gpa, io, mountpoint) orelse continue;
            var entry: Entry = .{
                .used = info.used,
                .total = info.total,
                .percent = info.percent,
            };
            const n = @min(mountpoint.len, entry.name_buf.len);
            @memcpy(entry.name_buf[0..n], mountpoint[0..n]);
            entry.name_len = n;
            self.entries[self.count] = entry;
            self.count += 1;
        }
    }

    pub fn size(self: *const Widget) struct { width: i32, height: i32 } {
        const rows_h: i32 = if (self.count == 0) 20 else @as(i32, @intCast(self.count)) * self.layout.row_height;
        return .{
            .width = self.layout.width,
            .height = self.layout.margin * 2 + rows_h,
        };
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
        canvas.fill(palette.base);
        canvas.frameRect(.{ .x = 0, .y = 0, .w = widget_size.width, .h = widget_size.height }, palette.surface2);

        if (self.count == 0) {
            canvas.drawTextCentered(@divTrunc(layout.width, 2), layout.margin, "No disks", palette.text);
            return;
        }

        var num_bufs: [max_entries][80]u8 = undefined;
        var num_slices: [max_entries][]const u8 = undefined;
        var max_name_w: i32 = 0;
        var max_num_w: i32 = 0;
        var i: usize = 0;
        while (i < self.count) : (i += 1) {
            const e = &self.entries[i];
            const name_w = canvas.measureText(e.name()).width;
            if (name_w > max_name_w) max_name_w = name_w;
            var used_buf: [32]u8 = undefined;
            var total_buf: [32]u8 = undefined;
            const used_s = blocks.formatBytes(e.used, &used_buf);
            const total_s = blocks.formatBytes(e.total, &total_buf);
            num_slices[i] = std.mem.print(&num_bufs[i], "{s}/{s} {d}%", .{ used_s, total_s, e.percent }) catch "";
            const num_w = canvas.measureText(num_slices[i]).width;
            if (num_w > max_num_w) max_num_w = num_w;
        }

        const min_bar_w: i32 = 24;
        const numbers_left = layout.width - layout.margin - max_num_w;
        const name_available = @max(@as(i32, 0), numbers_left - layout.numbers_gap - min_bar_w - layout.name_gap - layout.margin);
        const name_col_w = @min(max_name_w, name_available);
        const bar_left = layout.margin + name_col_w + layout.name_gap;
        const bar_w = @max(min_bar_w, numbers_left - layout.numbers_gap - bar_left);

        const text_color = rgba(palette.text);
        i = 0;
        while (i < self.count) : (i += 1) {
            const e = &self.entries[i];
            const row_y = layout.margin + @as(i32, @intCast(i)) * layout.row_height;

            var name_buf: [132]u8 = undefined;
            const name_text = fitText(canvas, e.name(), name_col_w, &name_buf);
            const name_ext = canvas.measureText(name_text);
            const num_ext = canvas.measureText(num_slices[i]);
            const name_y = row_y + @divTrunc(layout.row_height - name_ext.height, 2);
            const num_y = row_y + @divTrunc(layout.row_height - num_ext.height, 2);
            canvas.drawTextAt(@floatFromInt(layout.margin), @floatFromInt(name_y), name_text, text_color);
            canvas.drawTextAt(@floatFromInt(layout.width - layout.margin - num_ext.width), @floatFromInt(num_y), num_slices[i], text_color);

            const bar_x = bar_left;
            const bar_y = row_y + @divTrunc(layout.row_height - layout.bar_height, 2);
            canvas.fillRect(bar_x, bar_y, bar_w, layout.bar_height, palette.surface0);
            const fill_w: i32 = @intCast(@divTrunc(@as(i64, e.percent) * bar_w + 50, 100));
            if (fill_w > 0) canvas.fillRect(bar_x, bar_y, fill_w, layout.bar_height, palette.accent);
            canvas.frameRect(.{ .x = bar_x, .y = bar_y, .w = bar_w, .h = layout.bar_height }, palette.surface2);
        }
    }
};

// --- tests ------------------------------------------------------------------------

test "disk filesystem filter and mount unescape" {
    try std.testing.expect(isRealFilesystem("ext4"));
    try std.testing.expect(isRealFilesystem("ntfs3"));
    try std.testing.expect(isRealFilesystem("iso9660"));
    try std.testing.expect(isRealFilesystem("udf"));
    try std.testing.expect(!isRealFilesystem("tmpfs"));
    try std.testing.expect(!isRealFilesystem("proc"));
    var buf: [128]u8 = undefined;
    try std.testing.expectEqualStrings("/mnt/My Disk", unescapeMount("/mnt/My\\040Disk", &buf).?);
}
