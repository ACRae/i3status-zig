//! Native removable-storage widget: lists USB/SD/MMC partitions and whole
//! disks, mounts individual partitions via udisksctl, and unmounts every
//! partition of a device before powering it off.

const std = @import("std");
const Io = std.Io;
const blocks = @import("../blocks.zig");
const config = @import("../config.zig");
const ui = @import("../popup/ui.zig");

const status_cap: usize = 256;
const target_cap: usize = 64;

const JobKind = enum { refresh, mount_device, unmount_device };
const JobResult = enum { ok, failed };

const Job = struct {
    io: Io,
    gpa: std.mem.Allocator,
    kind: JobKind,
    target_buf: [target_cap]u8 = undefined,
    target_len: usize = 0,
    list: blocks.RemovableList = .{},
    status_buf: [status_cap]u8 = undefined,
    status_len: usize = 0,
    result: JobResult = .failed,
    done: std.atomic.Value(bool) = .init(false),

    fn target(self: *const Job) []const u8 {
        return self.target_buf[0..self.target_len];
    }
    fn statusText(self: *const Job) []const u8 {
        return self.status_buf[0..self.status_len];
    }
    fn setStatus(self: *Job, text: []const u8) void {
        const trimmed = std.mem.trim(u8, text, " \t\r\n");
        const n = @min(trimmed.len, self.status_buf.len);
        @memcpy(self.status_buf[0..n], trimmed[0..n]);
        self.status_len = n;
    }
    fn setStatusFmt(self: *Job, comptime fmt: []const u8, args: anytype) void {
        const s = std.mem.print(&self.status_buf, fmt, args) catch return;
        self.status_len = s.len;
    }
};

fn copyFirstLine(dst: []u8, dst_len: *usize, src: []const u8) void {
    var s = std.mem.trim(u8, src, " \t\r\n");
    if (std.mem.findScalar(u8, s, '\n')) |idx| s = std.mem.trimEnd(u8, s[0..idx], " \t\r");
    if (s.len == 0) s = "command failed";
    const n = @min(s.len, dst.len);
    @memcpy(dst[0..n], s[0..n]);
    dst_len.* = n;
}

fn runCommandError(job: *Job, argv: []const []const u8, timeout_ms: i64, err_out: *[status_cap]u8, err_len: *usize) bool {
    const res = std.process.run(job.gpa, job.io, .{
        .argv = argv,
        .stdout_limit = .limited(2048),
        .stderr_limit = .limited(2048),
        .timeout = .{ .duration = .{ .raw = Io.Duration.fromMilliseconds(timeout_ms), .clock = .awake } },
    }) catch |err| {
        copyFirstLine(err_out, err_len, @errorName(err));
        return false;
    };
    defer job.gpa.free(res.stdout);
    defer job.gpa.free(res.stderr);
    if (res.term.success()) return true;
    const src = if (res.stderr.len > 0) res.stderr else res.stdout;
    copyFirstLine(err_out, err_len, src);
    return false;
}

fn jobThread(job: *Job) void {
    defer job.done.store(true, .release);
    switch (job.kind) {
        .refresh => {
            job.list = blocks.scanRemovable(job.io, job.gpa);
            job.result = .ok;
        },
        .mount_device => {
            const parent = job.target();
            const before = blocks.scanRemovable(job.io, job.gpa);
            var first_err: [status_cap]u8 = undefined;
            var first_err_len: usize = 0;
            var failures: usize = 0;
            var attempted: usize = 0;
            for (before.entries[0..before.count]) |*e| {
                if (e.mounted) continue;
                if (!std.mem.eql(u8, e.parent(), parent)) continue;
                if (e.fstype().len == 0) continue;
                attempted += 1;
                var err_buf: [status_cap]u8 = undefined;
                var err_len: usize = 0;
                if (!runCommandError(job, &.{ "udisksctl", "mount", "-b", e.dev() }, 5000, &err_buf, &err_len)) {
                    failures += 1;
                    if (first_err_len == 0) {
                        @memcpy(first_err[0..err_len], err_buf[0..err_len]);
                        first_err_len = err_len;
                    }
                }
            }
            if (attempted == 0) {
                job.setStatus("Mount failed: no mountable partitions");
                job.result = .failed;
            } else if (failures > 0) {
                job.setStatusFmt("Mount failed: {s}", .{first_err[0..first_err_len]});
                job.result = .failed;
            } else {
                job.setStatusFmt("Mounted all partitions of {s}", .{parent});
                job.result = .ok;
            }
        },
        .unmount_device => {
            const parent = job.target();
            const before = blocks.scanRemovable(job.io, job.gpa);
            var first_err: [status_cap]u8 = undefined;
            var first_err_len: usize = 0;
            var failures: usize = 0;

            for (before.entries[0..before.count]) |*e| {
                if (!e.mounted) continue;
                if (!std.mem.eql(u8, e.parent(), parent)) continue;
                var err_buf: [status_cap]u8 = undefined;
                var err_len: usize = 0;
                if (!runCommandError(job, &.{ "udisksctl", "unmount", "-b", e.dev() }, 5000, &err_buf, &err_len)) {
                    failures += 1;
                    if (first_err_len == 0) {
                        @memcpy(first_err[0..err_len], err_buf[0..err_len]);
                        first_err_len = err_len;
                    }
                }
            }

            const after = blocks.scanRemovable(job.io, job.gpa);
            var any_mounted = false;
            for (after.entries[0..after.count]) |*e| {
                if (e.mounted and std.mem.eql(u8, e.parent(), parent)) {
                    any_mounted = true;
                    break;
                }
            }
            if (failures > 0 or any_mounted) {
                const msg = if (first_err_len > 0) first_err[0..first_err_len] else "device busy";
                job.setStatusFmt("Unmount failed: {s}", .{msg});
                job.result = .failed;
                return;
            }

            var err_buf: [status_cap]u8 = undefined;
            var err_len: usize = 0;
            if (runCommandError(job, &.{ "udisksctl", "power-off", "-b", parent }, 5000, &err_buf, &err_len)) {
                job.setStatusFmt("Unmounted and powered off {s}", .{parent});
                job.result = .ok;
            } else {
                job.setStatusFmt("Unmounted; power-off failed: {s}", .{err_buf[0..err_len]});
                job.result = .failed;
            }
        },
    }
}

const max_display_rows: usize = blocks.max_removable_entries + 8;
const title_height: i32 = 24;
const divider_height: i32 = 1;

const DisplayRowKind = enum { device, entry };
const DisplayRow = struct {
    kind: DisplayRowKind,
    entry_idx: usize = 0,
    branch: []const u8 = "",
    has_button: bool = false,
};

pub const Widget = struct {
    io: Io,
    gpa: std.mem.Allocator,
    layout: config.RemovableConfig = .{},

    list: blocks.RemovableList = .{},
    job: ?*Job = null,
    thread: ?std.Thread = null,
    last_refresh_ms: i64 = -1,
    scroll: usize = 0,
    hover_entry: ?usize = null,
    pending_kind: ?JobKind = null,
    pending_target_buf: [target_cap]u8 = undefined,
    pending_target_len: usize = 0,

    status_buf: [status_cap]u8 = undefined,
    status_len: usize = 0,
    removable_dirty: bool = false,
    close_if_empty: bool = false,
    close_requested: bool = false,

    pub fn init(io: Io, gpa: std.mem.Allocator, layout: *const config.RemovableConfig) Widget {
        var w = Widget{ .io = io, .gpa = gpa, .layout = layout.* };
        w.last_refresh_ms = Io.Clock.awake.now(io).toMilliseconds();
        _ = w.startJob(.refresh, "");
        return w;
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
            .height = self.layout.margin * 2 + title_height + divider_height + rows_h + self.layout.status_height,
        };
    }

    fn startJob(self: *Widget, kind: JobKind, target: []const u8) bool {
        if (self.job != null) return false;
        const job = self.gpa.create(Job) catch return false;
        job.* = .{ .io = self.io, .gpa = self.gpa, .kind = kind };
        const n = @min(target.len, job.target_buf.len);
        @memcpy(job.target_buf[0..n], target[0..n]);
        job.target_len = n;
        const thread = std.Thread.spawn(.{ .stack_size = 1 << 20 }, jobThread, .{job}) catch {
            self.gpa.destroy(job);
            return false;
        };
        self.job = job;
        self.thread = thread;
        return true;
    }

    fn requestJob(self: *Widget, kind: JobKind, target: []const u8) bool {
        if (self.job) |job| {
            if (job.kind != .refresh) return false;
            const n = @min(target.len, self.pending_target_buf.len);
            @memcpy(self.pending_target_buf[0..n], target[0..n]);
            self.pending_target_len = n;
            self.pending_kind = kind;
            return true;
        }
        return self.startJob(kind, target);
    }

    fn clearStatus(self: *Widget) void {
        self.status_len = 0;
    }

    fn copyStatus(self: *Widget, text: []const u8) void {
        const n = @min(text.len, self.status_buf.len);
        @memcpy(self.status_buf[0..n], text[0..n]);
        self.status_len = n;
    }

    pub fn takeRemovableDirty(self: *Widget) bool {
        const dirty = self.removable_dirty;
        self.removable_dirty = false;
        return dirty;
    }

    pub fn shouldClose(self: *const Widget) bool {
        return self.close_requested;
    }

    fn busyAction(self: *const Widget) bool {
        if (self.job) |job| return job.kind != .refresh;
        return false;
    }

    fn maxRows(self: *const Widget) usize {
        return @intCast(self.layout.max_rows);
    }

    fn partitionHeight(self: *const Widget) i32 {
        return self.layout.line_height * 3 + 4;
    }

    fn blockHeight(self: *const Widget, row: DisplayRow) i32 {
        return if (row.kind == .device) self.layout.row_height else self.partitionHeight();
    }

    fn displayContentHeight(self: *const Widget, rows: []const DisplayRow) i32 {
        var total: i32 = 0;
        for (rows) |row| total += self.blockHeight(row);
        return total;
    }

    fn viewportHeight(self: *const Widget) i32 {
        return @as(i32, @intCast(self.layout.max_rows)) * self.layout.row_height;
    }

    fn rowsTop(self: *const Widget) i32 {
        return self.layout.margin + title_height + divider_height;
    }

    fn buildDisplayRows(self: *const Widget, out: *[max_display_rows]DisplayRow) []const DisplayRow {
        var n: usize = 0;
        var i: usize = 0;
        while (i < self.list.count) {
            const start = i;
            const parent = self.list.entries[start].parent();
            while (i < self.list.count and std.mem.eql(u8, self.list.entries[i].parent(), parent)) : (i += 1) {}
            const group_end = i;
            if (self.list.entries[start].is_partition) {
                if (n < out.len) {
                    out[n] = .{ .kind = .device, .entry_idx = start, .has_button = true };
                    n += 1;
                }
                var j = start;
                while (j < group_end and n < out.len) : (j += 1) {
                    out[n] = .{
                        .kind = .entry,
                        .entry_idx = j,
                        .branch = if (j + 1 == group_end) "└─ " else "├─ ",
                        .has_button = false,
                    };
                    n += 1;
                }
            } else {
                var j = start;
                while (j < group_end and n < out.len) : (j += 1) {
                    out[n] = .{ .kind = .entry, .entry_idx = j, .has_button = true };
                    n += 1;
                }
            }
        }
        return out[0..n];
    }

    fn displayRowCount(self: *const Widget) usize {
        var buf: [max_display_rows]DisplayRow = undefined;
        return self.buildDisplayRows(&buf).len;
    }

    fn clampScroll(self: *Widget) void {
        var buf: [max_display_rows]DisplayRow = undefined;
        const rows = self.buildDisplayRows(&buf);
        if (rows.len == 0 or self.displayContentHeight(rows) <= self.viewportHeight()) {
            self.scroll = 0;
            return;
        }
        if (self.scroll >= rows.len) self.scroll = rows.len - 1;
    }

    fn buttonAt(self: *const Widget, px: i32, py: i32) ?usize {
        const layout = &self.layout;
        if (self.list.count == 0) return null;
        const top = self.rowsTop();
        const bottom = top + self.viewportHeight();
        if (py < top or py >= bottom) return null;
        const button_x = layout.width - layout.margin - layout.button_width;
        if (px < button_x or px >= button_x + layout.button_width) return null;
        var buf: [max_display_rows]DisplayRow = undefined;
        const rows = self.buildDisplayRows(&buf);
        var y = top;
        var pos = self.scroll;
        while (pos < rows.len) : (pos += 1) {
            const h = self.blockHeight(rows[pos]);
            if (y + h > bottom) break;
            if (py >= y and py < y + h) {
                if (!rows[pos].has_button) return null;
                if (py < y + 3 or py >= y + layout.row_height - 3) return null;
                return rows[pos].entry_idx;
            }
            y += h;
        }
        return null;
    }

    pub fn isHoveringInteractive(self: *const Widget) bool {
        return self.hover_entry != null and !self.busyAction();
    }

    pub fn pointerMotion(self: *Widget, px: i32, py: i32) bool {
        const new_hover: ?usize = if (self.busyAction()) null else self.buttonAt(px, py);
        if (new_hover == self.hover_entry) return false;
        self.hover_entry = new_hover;
        return true;
    }

    pub fn pointerLeave(self: *Widget) bool {
        if (self.hover_entry == null) return false;
        self.hover_entry = null;
        return true;
    }

    fn deviceAnyMounted(self: *const Widget, parent: []const u8) bool {
        for (self.list.entries[0..self.list.count]) |*e| {
            if (e.mounted and std.mem.eql(u8, e.parent(), parent)) return true;
        }
        return false;
    }

    pub fn pointerPress(self: *Widget, px: i32, py: i32) bool {
        if (self.busyAction()) return false;
        const idx = self.buttonAt(px, py) orelse return false;
        const parent = self.list.entries[idx].parent();
        self.hover_entry = null;
        self.clearStatus();
        var started = false;
        if (self.deviceAnyMounted(parent)) {
            self.setStatusFmt("Unmounting all partitions of {s}…", .{parent});
            started = self.requestJob(.unmount_device, parent);
        } else {
            self.setStatusFmt("Mounting all partitions of {s}…", .{parent});
            started = self.requestJob(.mount_device, parent);
        }
        if (!started) self.setStatus("Failed to start command");
        return true;
    }

    pub fn pointerAxis(self: *Widget, delta: i32) bool {
        var buf: [max_display_rows]DisplayRow = undefined;
        const rows = self.buildDisplayRows(&buf);
        if (rows.len == 0 or delta == 0) return false;
        if (self.displayContentHeight(rows) <= self.viewportHeight()) return false;
        const current: i64 = @intCast(self.scroll);
        const max_scroll: i64 = @intCast(rows.len - 1);
        var next = current + @as(i64, delta);
        if (next < 0) next = 0;
        if (next > max_scroll) next = max_scroll;
        if (@as(usize, @intCast(next)) == self.scroll) return false;
        self.scroll = @intCast(next);
        self.hover_entry = null;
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
                .refresh => {
                    self.list = job.list;
                    self.clampScroll();
                    if (self.hover_entry) |h| {
                        if (h >= self.list.count) self.hover_entry = null;
                    }
                    if (self.close_if_empty) {
                        self.close_if_empty = false;
                        if (self.list.count == 0) self.close_requested = true;
                    }
                    changed = true;
                },
                .mount_device => {
                    self.copyStatus(job.statusText());
                    self.removable_dirty = true;
                    self.last_refresh_ms = -1;
                    changed = true;
                },
                .unmount_device => {
                    self.copyStatus(job.statusText());
                    self.removable_dirty = true;
                    self.close_if_empty = true;
                    self.last_refresh_ms = -1;
                    changed = true;
                },
            }
        }

        if (self.job == null and self.pending_kind != null) {
            const pending = self.pending_kind.?;
            self.pending_kind = null;
            const pending_target = self.pending_target_buf[0..self.pending_target_len];
            if (self.startJob(pending, pending_target)) {
                changed = true;
            } else {
                self.setStatus("Failed to start command");
                changed = true;
            }
            self.pending_target_len = 0;
        }

        if (self.job == null) {
            const refresh_due = self.last_refresh_ms < 0 or
                now_ms - self.last_refresh_ms >= @as(i64, self.layout.refresh_interval_ms);
            if (refresh_due) {
                self.last_refresh_ms = now_ms;
                if (self.startJob(.refresh, "")) {
                    if (self.list.count == 0) changed = true;
                }
            }
        }
        return changed;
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

    fn entryMeta(e: *const blocks.RemovableEntry, out: []u8) []const u8 {
        var size_buf: [32]u8 = undefined;
        const sz = blocks.formatBytes(e.size, &size_buf);
        var split: usize = sz.len;
        while (split > 0) {
            const ch = sz[split - 1];
            if (ch >= '0' and ch <= '9') break;
            split -= 1;
        }
        const size_num = if (split > 0 and split < sz.len) sz[0..split] else sz;
        const size_unit = if (split > 0 and split < sz.len) sz[split..] else "";
        const fs = e.fstype();
        if (fs.len > 0) {
            if (size_unit.len > 0) {
                return std.mem.print(out, "{s} {s} · {s}", .{ size_num, size_unit, fs }) catch "";
            }
            return std.mem.print(out, "{s} · {s}", .{ sz, fs }) catch "";
        }
        if (size_unit.len > 0) {
            return std.mem.print(out, "{s} {s}", .{ size_num, size_unit }) catch "";
        }
        return std.mem.print(out, "{s}", .{sz}) catch "";
    }

    pub fn render(self: *const Widget, canvas: *ui.Canvas, palette: ui.Palette) void {
        const layout = &self.layout;
        const widget_size = self.size();
        canvas.fill(palette.base);
        canvas.frameRect(.{ .x = 0, .y = 0, .w = widget_size.width, .h = widget_size.height }, palette.surface2);

        const text_color = rgba(palette.text);
        const dim_color = rgba(palette.surface2);
        const accent = rgba(palette.accent);
        const gap: i32 = 8;
        const button_x = layout.width - layout.margin - layout.button_width;
        const button_h = @max(@as(i32, 16), layout.row_height - 6);
        const busy = self.busyAction();
        const rows_h = self.viewportHeight();
        const rows_y = self.rowsTop();
        const status_y = rows_y + rows_h + 2;

        // Title bar.
        const title_y = layout.margin + @divTrunc(title_height - canvas.measureText("Removable storage").height, 2);
        canvas.drawTextAt(@floatFromInt(layout.margin), @floatFromInt(title_y), "Removable storage", text_color);
        const divider_y = layout.margin + title_height;
        canvas.fillRect(layout.margin, divider_y, layout.width - layout.margin * 2, divider_height, palette.surface2);

        var display_buf: [max_display_rows]DisplayRow = undefined;
        const display_rows = self.buildDisplayRows(&display_buf);

        if (self.list.count == 0) {
            const label = if (self.job != null and self.job.?.kind == .refresh)
                "Scanning…"
            else
                "No removable devices";
            const ext = canvas.measureText(label);
            const y = rows_y + @divTrunc(rows_h - ext.height, 2);
            const x = @divTrunc(layout.width - ext.width, 2);
            canvas.drawTextAt(@floatFromInt(x), @floatFromInt(y), label, text_color);
        } else {
            const line_h = layout.line_height;
            const branch_w = canvas.measureText("├─ ").width;
            var y = rows_y;
            var pos = self.scroll;
            while (pos < display_rows.len) : (pos += 1) {
                const dr = display_rows[pos];
                const h = self.blockHeight(dr);
                if (y + h > rows_y + rows_h) break;

                if (dr.kind == .device) {
                    const e = &self.list.entries[dr.entry_idx];
                    var fit_buf: [132]u8 = undefined;
                    const label = fitText(canvas, e.diskName(), @max(@as(i32, 120), button_x - gap - layout.margin), &fit_buf);
                    const text_h = canvas.measureText(label).height;
                    const base_y = y + @divTrunc(layout.row_height - text_h, 2);
                    canvas.drawTextAt(@floatFromInt(layout.margin), @floatFromInt(base_y), label, text_color);

                    const button_y = y + 3;
                    const hovered = !busy and self.hover_entry != null and self.hover_entry.? == dr.entry_idx;
                    canvas.fillRect(button_x, button_y, layout.button_width, button_h, if (hovered) palette.surface1 else palette.surface0);
                    canvas.frameRect(.{ .x = button_x, .y = button_y, .w = layout.button_width, .h = button_h }, if (hovered) palette.accent else palette.surface2);
                    const btn_label = if (busy) "…" else if (self.deviceAnyMounted(e.parent())) "Unmount" else "Mount";
                    const btn_ext = canvas.measureText(btn_label);
                    const btn_x = button_x + @divTrunc(layout.button_width - btn_ext.width, 2);
                    const btn_y = button_y + @divTrunc(button_h - btn_ext.height, 2);
                    canvas.drawTextAt(@floatFromInt(btn_x), @floatFromInt(btn_y), btn_label, if (busy) dim_color else if (hovered) accent else text_color);
                    y += h;
                    continue;
                }

                const idx = dr.entry_idx;
                const e = &self.list.entries[idx];
                const line_top = y + 2;

                var label_buf: [136]u8 = undefined;
                const raw_label = std.mem.print(&label_buf, "{s}{s}", .{ dr.branch, e.name() }) catch e.name();
                const label_limit = if (dr.has_button)
                    @max(@as(i32, 80), button_x - gap - layout.margin)
                else
                    layout.width - layout.margin * 2;
                var fit_buf: [136]u8 = undefined;
                const label = fitText(canvas, raw_label, label_limit, &fit_buf);
                const text_h = canvas.measureText(label).height;
                const line1_y = line_top + @divTrunc(line_h - text_h, 2);
                canvas.drawTextAt(@floatFromInt(layout.margin), @floatFromInt(line1_y), label, text_color);

                const is_last = std.mem.eql(u8, dr.branch, "└─ ");
                const cont_prefix: []const u8 = if (dr.branch.len == 0) "" else if (is_last) "   " else "│  ";
                const text_x = layout.margin + branch_w + 4;
                var meta_buf: [64]u8 = undefined;
                const meta = entryMeta(e, &meta_buf);
                const line2_y = line_top + line_h + @divTrunc(line_h - text_h, 2);
                if (cont_prefix.len > 0) {
                    canvas.drawTextAt(@floatFromInt(layout.margin), @floatFromInt(line2_y), cont_prefix, dim_color);
                }
                canvas.drawTextAt(@floatFromInt(text_x), @floatFromInt(line2_y), meta, dim_color);

                const path_y = line_top + line_h * 2 + @divTrunc(line_h - text_h, 2);
                if (cont_prefix.len > 0) {
                    canvas.drawTextAt(@floatFromInt(layout.margin), @floatFromInt(path_y), cont_prefix, dim_color);
                }
                const mounted = e.mounted;
                const path_text = if (mounted) e.mountPoint() else "Unmounted";
                canvas.drawTextAt(@floatFromInt(text_x), @floatFromInt(path_y), path_text, if (mounted) text_color else dim_color);

                if (dr.has_button) {
                    const button_y = y + 3;
                    const hovered = !busy and self.hover_entry != null and self.hover_entry.? == idx;
                    canvas.fillRect(button_x, button_y, layout.button_width, button_h, if (hovered) palette.surface1 else palette.surface0);
                    canvas.frameRect(.{ .x = button_x, .y = button_y, .w = layout.button_width, .h = button_h }, if (hovered) palette.accent else palette.surface2);
                    const btn_label = if (busy) "…" else if (self.deviceAnyMounted(e.parent())) "Unmount" else "Mount";
                    const btn_ext = canvas.measureText(btn_label);
                    const btn_x = button_x + @divTrunc(layout.button_width - btn_ext.width, 2);
                    const btn_y = button_y + @divTrunc(button_h - btn_ext.height, 2);
                    canvas.drawTextAt(@floatFromInt(btn_x), @floatFromInt(btn_y), btn_label, if (busy) dim_color else if (hovered) accent else text_color);
                }
                y += h;
            }
        }

        if (self.status_len > 0) {
            var sfit: [260]u8 = undefined;
            const st = fitText(canvas, self.status_buf[0..self.status_len], layout.width - layout.margin * 2, &sfit);
            canvas.drawTextAt(@floatFromInt(layout.margin), @floatFromInt(status_y), st, dim_color);
        }
    }
};

// --- tests ------------------------------------------------------------------------

test "removable widget button hit testing and hover" {
    var w: Widget = .{ .io = std.testing.io, .gpa = std.testing.allocator, .layout = .{} };
    var e: blocks.RemovableEntry = .{};
    const dev = "/dev/sdd1";
    const parent = "/dev/sdd";
    const name = "SDCARD";
    @memcpy(e.dev_buf[0..dev.len], dev);
    e.dev_len = dev.len;
    @memcpy(e.parent_buf[0..parent.len], parent);
    e.parent_len = parent.len;
    @memcpy(e.name_buf[0..name.len], name);
    e.name_len = name.len;
    e.size = 4 * 1024 * 1024 * 1024;
    w.list.entries[0] = e;
    w.list.count = 1;
    w.list.physical_count = 1;

    const button_x = w.layout.width - w.layout.margin - w.layout.button_width;
    const row_y = w.rowsTop();
    try std.testing.expectEqual(@as(?usize, 0), w.buttonAt(button_x + 5, row_y + 10));
    try std.testing.expectEqual(@as(?usize, null), w.buttonAt(5, row_y + 10));
    try std.testing.expect(w.pointerMotion(button_x + 5, row_y + 10));
    try std.testing.expect(w.isHoveringInteractive());
    try std.testing.expect(!w.pointerMotion(button_x + 5, row_y + 10));
    try std.testing.expect(w.pointerMotion(5, row_y + 10));
    try std.testing.expect(!w.isHoveringInteractive());
    try std.testing.expect(w.pointerMotion(button_x + 5, row_y + 10));
    try std.testing.expect(w.pointerLeave());
    try std.testing.expect(!w.isHoveringInteractive());
}

test "removable widget groups partitions under a device header" {
    var w: Widget = .{ .io = std.testing.io, .gpa = std.testing.allocator, .layout = .{} };
    var e1: blocks.RemovableEntry = .{ .is_partition = true };
    var e2: blocks.RemovableEntry = .{ .is_partition = true };
    const parent = "/dev/sdd";
    @memcpy(e1.parent_buf[0..parent.len], parent);
    e1.parent_len = parent.len;
    @memcpy(e2.parent_buf[0..parent.len], parent);
    e2.parent_len = parent.len;
    const disk = "TDK LoR TF10";
    @memcpy(e1.disk_buf[0..disk.len], disk);
    e1.disk_len = disk.len;
    @memcpy(e2.disk_buf[0..disk.len], disk);
    e2.disk_len = disk.len;
    const n1 = "alpine";
    @memcpy(e1.name_buf[0..n1.len], n1);
    e1.name_len = n1.len;
    const n2 = "sdd2";
    @memcpy(e2.name_buf[0..n2.len], n2);
    e2.name_len = n2.len;
    w.list.entries[0] = e1;
    w.list.entries[1] = e2;
    w.list.count = 2;
    w.list.physical_count = 1;

    var buf: [max_display_rows]DisplayRow = undefined;
    const rows = w.buildDisplayRows(&buf);
    try std.testing.expectEqual(@as(usize, 3), rows.len);
    try std.testing.expectEqual(DisplayRowKind.device, rows[0].kind);
    try std.testing.expect(rows[0].has_button);
    try std.testing.expectEqual(DisplayRowKind.entry, rows[1].kind);
    try std.testing.expectEqualStrings("├─ ", rows[1].branch);
    try std.testing.expect(!rows[1].has_button);
    try std.testing.expectEqual(DisplayRowKind.entry, rows[2].kind);
    try std.testing.expectEqualStrings("└─ ", rows[2].branch);
    try std.testing.expect(!rows[2].has_button);
    const button_x = w.layout.width - w.layout.margin - w.layout.button_width;
    const row_y = w.rowsTop();
    try std.testing.expectEqual(@as(?usize, 0), w.buttonAt(button_x + 5, row_y + 10));
    try std.testing.expectEqual(@as(?usize, null), w.buttonAt(button_x + 5, row_y + w.layout.row_height + 10));
    try std.testing.expectEqual(@as(?usize, null), w.buttonAt(button_x + 5, row_y + w.layout.row_height + w.partitionHeight() + 10));
}

test "removable widget requests close after last device unmounts" {
    var w: Widget = .{
        .io = std.testing.io,
        .gpa = std.testing.allocator,
        .last_refresh_ms = 1000,
    };
    w.close_if_empty = true;
    const job = try std.testing.allocator.create(Job);
    job.* = .{ .io = std.testing.io, .gpa = std.testing.allocator, .kind = .refresh };
    job.done.store(true, .release);
    w.job = job;
    try std.testing.expect(w.tick(1000));
    try std.testing.expect(w.shouldClose());
    try std.testing.expectEqual(@as(usize, 0), w.list.count);
}
