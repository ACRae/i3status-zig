//! Block implementations: cpu, memory, net, sound, keyboard layout, time,
//! battery, disk and weather placeholder. Data collection is in refresh();
//! parsing/formatting helpers are pure and unit-tested.

const std = @import("std");
const Io = std.Io;
const config = @import("config.zig");
const protocol = @import("protocol.zig");
const sway = @import("sway.zig");
const bluetooth = @import("bluetooth.zig");

pub const State = enum {
    idle,
    info,
    good,
    warning,
    critical,
};

pub const BlockState = struct {
    cfg: *const config.BlockConfig,
    name: []const u8,
    interval_ms: u32,
    next_due_ms: i64 = 0,

    icon_buf: [128]u8 = undefined,
    icon_len: usize = 0,
    value_buf: [384]u8 = undefined,
    value_len: usize = 0,
    state: State = .idle,

    // Render buffers (valid until next refresh/render).
    icon_ft_buf: [160]u8 = undefined,
    icon_ft_len: usize = 0,
    value_ft_buf: [448]u8 = undefined,
    value_ft_len: usize = 0,
    single_ft_buf: [576]u8 = undefined,
    single_ft_len: usize = 0,

    // Cached per-block data.
    prev_cpu_total: u64 = 0,
    prev_cpu_idle: u64 = 0,
    have_cpu: bool = false,
    net_cached: [128]u8 = undefined,
    net_cached_len: usize = 0,
    hidden: bool = false,

    pub fn init(cfg: *const config.BlockConfig) BlockState {
        var s = BlockState{
            .cfg = cfg,
            .name = config.effectiveName(cfg),
            .interval_ms = config.effectiveInterval(cfg),
        };
        s.setValue("--");
        if (cfg.icon) |ic| {
            if (ic.len > 0) s.setIcon(ic);
        } else if (config.defaultIcon(cfg.kind)) |ic| {
            s.setIcon(ic);
        }
        return s;
    }

    fn setIcon(self: *BlockState, text: []const u8) void {
        const n = @min(text.len, self.icon_buf.len);
        @memcpy(self.icon_buf[0..n], text[0..n]);
        self.icon_len = n;
    }

    fn setValue(self: *BlockState, text: []const u8) void {
        const n = @min(text.len, self.value_buf.len);
        @memcpy(self.value_buf[0..n], text[0..n]);
        self.value_len = n;
    }

    fn setValueFmt(self: *BlockState, comptime fmt: []const u8, args: anytype) void {
        const s = std.mem.print(&self.value_buf, fmt, args) catch return;
        self.value_len = s.len;
    }

    pub fn icon(self: *const BlockState) []const u8 {
        return self.icon_buf[0..self.icon_len];
    }

    pub fn value(self: *const BlockState) []const u8 {
        return self.value_buf[0..self.value_len];
    }

    fn colors(self: *const BlockState, theme: *const config.Theme) struct { fg: []const u8, bg: []const u8 } {
        return switch (self.state) {
            .idle => .{ .fg = theme.foreground, .bg = theme.idle_bg },
            .info => .{ .fg = theme.state_fg, .bg = theme.info_bg },
            .good => .{ .fg = theme.state_fg, .bg = theme.good_bg },
            .warning => .{ .fg = theme.state_fg, .bg = theme.warning_bg },
            .critical => .{ .fg = theme.state_fg, .bg = theme.critical_bg },
        };
    }

    /// Appends one or two protocol blocks (split icon/value slots when the block
    /// has an icon and splitting is enabled).
    pub fn appendBlocks(self: *BlockState, out: []protocol.Block, n: *usize, theme: *const config.Theme) void {
        if (self.hidden) return;
        const c = self.colors(theme);
        const split = self.cfg.split orelse (self.icon_len > 0);
        const instance = self.cfg.instance;

        if (split and self.icon_len > 0) {
            const icon_text = std.mem.print(&self.icon_ft_buf, " {s} ", .{self.icon()}) catch self.icon();
            self.icon_ft_len = icon_text.len;
            if (n.* >= out.len) return;
            out[n.*] = .{
                .name = self.name,
                .instance = instance,
                .full_text = self.icon_ft_buf[0..self.icon_ft_len],
                .color = c.fg,
                .background = c.bg,
                .min_width = self.cfg.icon_width orelse config.defaultIconWidth(self.cfg.kind),
                .@"align" = .center,
                .separator = false,
                .separator_block_width = 0,
            };
            n.* += 1;
            if (self.value_len == 0) return;
            const value_text = std.mem.print(&self.value_ft_buf, "{s} ", .{self.value()}) catch self.value();
            self.value_ft_len = value_text.len;
            if (n.* >= out.len) return;
            out[n.*] = .{
                .name = self.name,
                .instance = instance,
                .full_text = self.value_ft_buf[0..self.value_ft_len],
                .color = c.fg,
                .background = c.bg,
                .min_width = self.cfg.value_width orelse config.defaultValueWidth(self.cfg.kind),
                .@"align" = self.cfg.text_align orelse .left,
                .separator = false,
                .separator_block_width = 0,
            };
            n.* += 1;
        } else {
            const text = if (self.icon_len > 0 and self.value_len > 0)
                std.mem.print(&self.single_ft_buf, " {s} {s} ", .{ self.icon(), self.value() }) catch self.value()
            else if (self.icon_len > 0)
                std.mem.print(&self.single_ft_buf, " {s} ", .{self.icon()}) catch self.icon()
            else if (self.value_len > 0)
                std.mem.print(&self.single_ft_buf, " {s} ", .{self.value()}) catch self.value()
            else
                "";
            self.single_ft_len = text.len;

            if (n.* >= out.len) return;
            out[n.*] = .{
                .name = self.name,
                .instance = instance,
                .full_text = self.single_ft_buf[0..self.single_ft_len],
                .color = c.fg,
                .background = c.bg,
                .min_width = self.cfg.min_width orelse config.defaultValueWidth(self.cfg.kind),
                .@"align" = self.cfg.text_align orelse .center,
                .separator = false,
                .separator_block_width = 0,
            };
            n.* += 1;
        }
    }

    pub fn refresh(self: *BlockState, io: Io, gpa: std.mem.Allocator, env: *const std.process.Environ.Map, bt: ?*bluetooth.Service) void {
        switch (self.cfg.kind) {
            .cpu => self.refreshCpu(io, gpa),
            .memory => self.refreshMemory(io, gpa),
            .net => self.refreshNet(io, gpa),
            .sound => self.refreshSound(io, gpa),
            .keyboard => self.refreshKeyboard(io, gpa, env),
            .time => self.refreshTime(io, gpa),
            .battery => self.refreshBattery(io, gpa),
            .disk => self.refreshDisk(io, gpa),
            .removable => self.refreshRemovable(io, gpa),
            .bluetooth => self.refreshBluetooth(bt),
            .weather => self.refreshWeather(io, gpa),
        }
    }

    fn setStaticIcon(self: *BlockState) void {
        if (self.cfg.icon) |ic| {
            self.setIcon(ic);
            return;
        }
        if (config.defaultIcon(self.cfg.kind)) |ic| self.setIcon(ic);
    }

    fn refreshCpu(self: *BlockState, io: Io, gpa: std.mem.Allocator) void {
        self.setStaticIcon();
        const data = readSmallFile(io, gpa, "/proc/stat", 8192) catch return;
        defer gpa.free(data);
        const cur = parseCpuStat(data) orelse return;
        var percent: u8 = 0;
        if (self.have_cpu) percent = cpuUsagePercent(.{ .total = self.prev_cpu_total, .idle = self.prev_cpu_idle }, cur);
        self.prev_cpu_total = cur.total;
        self.prev_cpu_idle = cur.idle;
        self.have_cpu = true;
        self.setValueFmt("{d}%", .{percent});
        const v: f64 = @floatFromInt(percent);
        self.state = stateAtLeast(v, config.effectiveInfo(self.cfg), config.effectiveWarning(self.cfg), config.effectiveCritical(self.cfg));
    }

    fn refreshMemory(self: *BlockState, io: Io, gpa: std.mem.Allocator) void {
        self.setStaticIcon();
        const data = readSmallFile(io, gpa, "/proc/meminfo", 8192) catch return;
        defer gpa.free(data);
        const info = parseMeminfo(data) orelse return;
        if (info.total == 0) return;
        const used = if (info.total > info.available) info.total - info.available else 0;
        const pct: u8 = @intCast(@min(@as(u64, 100), (used * 100 + info.total / 2) / info.total));
        var used_buf: [32]u8 = undefined;
        var total_buf: [32]u8 = undefined;
        const used_s = formatBytes(used, &used_buf);
        const total_s = formatBytes(info.total, &total_buf);
        self.setValueFmt("{s}/{s}({d}%)", .{ used_s, total_s, pct });
        self.state = stateAtLeast(@floatFromInt(pct), config.effectiveInfo(self.cfg), config.effectiveWarning(self.cfg), config.effectiveCritical(self.cfg));
    }

    fn refreshNet(self: *BlockState, io: Io, gpa: std.mem.Allocator) void {
        self.setStaticIcon();
        const out = runCmd(gpa, io, &.{ "nmcli", "-t", "-f", "DEVICE,TYPE,STATE,CONNECTION", "device" }, 500) catch {
            self.useNetCache();
            return;
        };
        defer gpa.free(out);
        var ssid_buf: [128]u8 = undefined;
        if (parseNmcliSsid(out, self.cfg.device, &ssid_buf)) |ssid| {
            if (ssid.len == 0) {
                self.setValue("--");
                return;
            }
            self.setValue(ssid);
            const n = @min(ssid.len, self.net_cached.len);
            @memcpy(self.net_cached[0..n], ssid[0..n]);
            self.net_cached_len = n;
        } else {
            self.net_cached_len = 0;
            self.setValue("--");
        }
    }

    fn useNetCache(self: *BlockState) void {
        if (self.net_cached_len > 0) {
            self.setValue(self.net_cached[0..self.net_cached_len]);
        } else {
            self.setValue("--");
        }
    }

    fn refreshSound(self: *BlockState, io: Io, gpa: std.mem.Allocator) void {
        const sink = self.cfg.sink orelse "@DEFAULT_AUDIO_SINK@";
        const out = runCmd(gpa, io, &.{ "wpctl", "get-volume", sink }, 500) catch return;
        defer gpa.free(out);
        const info = parseWpctlVolume(out) orelse return;
        if (self.cfg.icon) |ic| {
            self.setIcon(ic);
        } else if (info.muted) {
            self.setIcon("\u{f026} \u{f00d}");
        } else if (info.percent < 34) {
            self.setIcon("\u{f026}");
        } else if (info.percent < 67) {
            self.setIcon("\u{f027}");
        } else {
            self.setIcon("\u{f028}");
        }
        self.setValueFmt("{d}%", .{info.percent});
        self.state = .idle;
    }

    fn refreshKeyboard(self: *BlockState, io: Io, gpa: std.mem.Allocator, env: *const std.process.Environ.Map) void {
        const sock = env.get("SWAYSOCK") orelse return;
        const inputs = sway.getInputs(gpa, io, sock) catch return;
        defer gpa.free(inputs);

        var config_owned: ?[]u8 = null;
        defer if (config_owned) |text| gpa.free(text);
        const config_text: []const u8 = blk: {
            if (sway.getConfig(gpa, io, sock)) |text| {
                config_owned = text;
                break :blk text;
            } else |_| {}
            var path_buf: [512]u8 = undefined;
            const config_path = if (env.get("SWAY_CONFIG")) |p| p else blk_path: {
                const home = env.get("HOME") orelse return;
                break :blk_path std.mem.print(&path_buf, "{s}/.config/sway/config", .{home}) catch return;
            };
            const text = readSmallFile(io, gpa, config_path, 256 * 1024) catch return;
            config_owned = text;
            break :blk text;
        };

        var arena_inst = std.heap.ArenaAllocator.init(gpa);
        defer arena_inst.deinit();
        const code = sway.selectLayoutCode(arena_inst.allocator(), config_text, inputs) catch return;
        if (code) |c| self.setValue(c);
    }

    fn refreshTime(self: *BlockState, io: Io, gpa: std.mem.Allocator) void {
        const epoch = Io.Clock.real.now(io).toSeconds();
        const offset = localOffsetSeconds(io, gpa);
        const fmt = self.cfg.format orelse "%a %d/%m %R";
        const text = formatTime(epoch, offset, fmt, &self.value_buf) catch return;
        self.value_len = text.len;
        self.state = .idle;
    }

    fn refreshBattery(self: *BlockState, io: Io, gpa: std.mem.Allocator) void {
        const list = scanBatteries(io, gpa, self.cfg.battery);
        const dev = worstBattery(&list) orelse return;
        const info = dev.info;
        if (self.cfg.icon) |ic| {
            self.setIcon(ic);
        } else if (info.charging) {
            self.setIcon("\u{f1e6}");
        } else if (info.percent) |pct| {
            if (pct <= 10) self.setIcon("\u{f244}") else if (pct <= 25) self.setIcon("\u{f243}") else if (pct <= 50) self.setIcon("\u{f242}") else if (pct <= 75) self.setIcon("\u{f241}") else self.setIcon("\u{f240}");
        } else if (info.level) |level| {
            self.setIcon(switch (level) {
                .critical => "\u{f244}",
                .low => "\u{f243}",
                .normal => "\u{f242}",
                .high => "\u{f241}",
                .full => "\u{f240}",
            });
        }
        if (info.percent) |pct| {
            self.setValueFmt("{d}%", .{pct});
            self.state = stateLow(@floatFromInt(pct), config.effectiveWarning(self.cfg), config.effectiveCritical(self.cfg));
        } else if (info.level) |level| {
            self.setValue(batteryLevelLabel(level));
            self.state = switch (level) {
                .critical => .critical,
                .low => .warning,
                else => .idle,
            };
        }
    }

    fn refreshDisk(self: *BlockState, io: Io, gpa: std.mem.Allocator) void {
        self.setStaticIcon();
        const mount = self.cfg.mount orelse "/";
        const out = runCmd(gpa, io, &.{ "df", "-P", "-B1", "--", mount }, 500) catch return;
        defer gpa.free(out);
        const pct = parseDfPercent(out) orelse return;
        self.setValueFmt("{d}%", .{pct});
        self.state = stateAtLeast(@floatFromInt(pct), config.effectiveInfo(self.cfg), config.effectiveWarning(self.cfg), config.effectiveCritical(self.cfg));
    }

    fn refreshRemovable(self: *BlockState, io: Io, gpa: std.mem.Allocator) void {
        self.setStaticIcon();
        const list = scanRemovable(io, gpa);
        if (list.physical_count == 0) {
            self.hidden = true;
            self.value_len = 0;
            return;
        }
        self.hidden = false;
        self.setValueFmt("{d}", .{list.physical_count});
        self.state = .idle;
    }

    fn refreshBluetooth(self: *BlockState, service: ?*bluetooth.Service) void {
        const svc = service orelse {
            self.hidden = true;
            self.value_len = 0;
            return;
        };
        const snap = svc.snapshotCopy();
        if (!snap.has_adapter) {
            self.hidden = true;
            self.value_len = 0;
            return;
        }
        self.hidden = false;
        if (self.cfg.icon) |ic| {
            if (ic.len > 0) self.setIcon(ic);
        } else if (!snap.powered) {
            self.setIcon(bluetooth.glyph_off);
        } else if (snap.connected_count > 0) {
            self.setIcon(bluetooth.glyph_connected);
        } else {
            self.setIcon(bluetooth.glyph_on);
        }
        if (snap.powered and snap.connected_count > 0) {
            self.setValueFmt("{d}", .{snap.connected_count});
        } else {
            self.value_len = 0;
        }
        self.state = .idle;
    }

    fn refreshWeather(self: *BlockState, io: Io, gpa: std.mem.Allocator) void {
        self.setStaticIcon();
        self.state = .idle;
        const api_url_template = self.cfg.api_url orelse {
            self.setValue(self.cfg.placeholder orelse "--");
            return;
        };
        if (api_url_template.len == 0) {
            self.setValue(self.cfg.placeholder orelse "--");
            return;
        }
        const value_path = self.cfg.value_path orelse {
            self.setValue(self.cfg.placeholder orelse "--");
            return;
        };

        const default_loc: config.WeatherLocation = .{ .lat = self.cfg.lat, .lon = self.cfg.lon };
        const locations: []const config.WeatherLocation = if (self.cfg.locations.len > 0)
            self.cfg.locations
        else
            &.{default_loc};
        const format = self.cfg.format orelse "{value}";
        const api_key = self.cfg.api_key orelse "";

        var arena_inst = std.heap.ArenaAllocator.init(gpa);
        defer arena_inst.deinit();
        const arena = arena_inst.allocator();

        var out_buf: [384]u8 = undefined;
        var out_len: usize = 0;
        var got_any = false;
        const max_locations = @min(locations.len, 4);
        for (locations[0..max_locations]) |loc| {
            const url = expandWeatherTemplate(arena, api_url_template, api_key, loc, "") catch continue;
            var argv: std.ArrayList([]const u8) = .empty;
            defer argv.deinit(arena);
            const curl_base = [_][]const u8{
                "curl", "--silent", "--show-error", "--fail", "--location", "--max-time", "5", url,
            };
            for (curl_base[0 .. curl_base.len - 1]) |arg| argv.append(arena, arg) catch break;
            for (self.cfg.headers) |header| {
                const hv = expandWeatherTemplate(arena, header.value, api_key, loc, "") catch continue;
                argv.append(arena, "--header") catch break;
                argv.append(arena, std.mem.print(newHeaderBuf(arena) catch break, "{s}: {s}", .{ header.name, hv }) catch break) catch break;
            }
            argv.append(arena, url) catch continue;
            const body = runCmd(gpa, io, argv.items, 6000) catch continue;
            defer gpa.free(body);
            const extracted = extractJsonPathValue(arena, body, value_path) catch continue;
            const v = extracted orelse continue;
            const text = expandWeatherTemplate(arena, format, api_key, loc, v) catch continue;

            if (out_len > 0) {
                const sep = "  |  ";
                if (out_len + sep.len + text.len > out_buf.len) break;
                @memcpy(out_buf[out_len .. out_len + sep.len], sep);
                out_len += sep.len;
            }
            if (out_len + text.len > out_buf.len) break;
            @memcpy(out_buf[out_len .. out_len + text.len], text);
            out_len += text.len;
            got_any = true;
        }
        if (got_any) {
            self.setValue(out_buf[0..out_len]);
        } else {
            self.setValue(self.cfg.placeholder orelse "--");
        }
    }
};

pub fn initStates(gpa: std.mem.Allocator, cfg: *const config.Config) ![]BlockState {
    const states = try gpa.alloc(BlockState, cfg.blocks.len);
    for (cfg.blocks, 0..) |*block_cfg, i| {
        states[i] = BlockState.init(block_cfg);
    }
    return states;
}

// --- data collection helpers ------------------------------------------------------

fn readSmallFile(io: Io, gpa: std.mem.Allocator, path: []const u8, limit: usize) ![]u8 {
    var file = try std.Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);
    var buf: [4096]u8 = undefined;
    var reader = file.readerStreaming(io, &buf);
    return reader.interface.allocRemaining(gpa, .limited(limit));
}

fn runCmd(gpa: std.mem.Allocator, io: Io, argv: []const []const u8, timeout_ms: i64) ![]u8 {
    const res = try std.process.run(gpa, io, .{
        .argv = argv,
        .stdout_limit = .limited(64 * 1024),
        .stderr_limit = .limited(4096),
        .timeout = .{ .duration = .{ .raw = Io.Duration.fromMilliseconds(timeout_ms), .clock = .awake } },
    });
    defer gpa.free(res.stderr);
    if (!res.term.success()) {
        gpa.free(res.stdout);
        return error.CommandFailed;
    }
    return res.stdout;
}

pub fn stateAtLeast(value: f64, info: ?f64, warning: ?f64, critical: ?f64) State {
    if (critical) |t| if (value >= t) return .critical;
    if (warning) |t| if (value >= t) return .warning;
    if (info) |t| if (value >= t) return .info;
    return .idle;
}

pub fn stateLow(value: f64, warning: ?f64, critical: ?f64) State {
    if (critical) |t| if (value <= t) return .critical;
    if (warning) |t| if (value <= t) return .warning;
    return .idle;
}

// --- CPU --------------------------------------------------------------------------

pub const CpuStat = struct {
    total: u64,
    idle: u64,
};

pub fn parseCpuStat(text: []const u8) ?CpuStat {
    var lines = std.mem.splitScalar(u8, text, '\n');
    const first = lines.next() orelse return null;
    const line = std.mem.trim(u8, first, " \t\r");
    if (!std.mem.startsWith(u8, line, "cpu")) return null;
    var toks = std.mem.tokenizeAny(u8, line, " \t");
    _ = toks.next() orelse return null; // "cpu"
    var values: [8]u64 = @splat(0);
    var count: usize = 0;
    while (toks.next()) |tok| {
        if (count >= values.len) break;
        values[count] = std.fmt.parseInt(u64, tok, 10) catch return null;
        count += 1;
    }
    if (count < 4) return null;
    var total: u64 = 0;
    for (values[0..count]) |v| total += v;
    const idle = values[3] + (if (count > 4) values[4] else 0);
    return .{ .total = total, .idle = idle };
}

pub fn cpuUsagePercent(prev: CpuStat, cur: CpuStat) u8 {
    if (cur.total <= prev.total or cur.idle < prev.idle) return 0;
    const total_delta = cur.total - prev.total;
    const idle_delta = cur.idle - prev.idle;
    if (idle_delta > total_delta) return 0;
    const busy = total_delta - idle_delta;
    const pct = (busy * 100 + total_delta / 2) / total_delta;
    return @intCast(@min(@as(u64, 100), pct));
}

// --- memory -----------------------------------------------------------------------

pub const MemInfo = struct {
    total: u64,
    available: u64,
};

pub fn parseMeminfo(text: []const u8) ?MemInfo {
    var total: ?u64 = null;
    var available: ?u64 = null;
    var free: ?u64 = null;
    var buffers: ?u64 = null;
    var cached: ?u64 = null;

    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0) continue;
        var toks = std.mem.tokenizeAny(u8, line, " \t");
        const key = toks.next() orelse continue;
        const val_tok = toks.next() orelse continue;
        const kb = std.fmt.parseInt(u64, val_tok, 10) catch continue;
        const bytes = kb * 1024;
        if (std.mem.eql(u8, key, "MemTotal:")) total = bytes;
        if (std.mem.eql(u8, key, "MemAvailable:")) available = bytes;
        if (std.mem.eql(u8, key, "MemFree:")) free = bytes;
        if (std.mem.eql(u8, key, "Buffers:")) buffers = bytes;
        if (std.mem.eql(u8, key, "Cached:")) cached = bytes;
    }
    const total_v = total orelse return null;
    const avail_v = available orelse ((free orelse 0) + (buffers orelse 0) + (cached orelse 0));
    return .{ .total = total_v, .available = avail_v };
}

pub fn formatBytes(bytes: u64, out: []u8) []const u8 {
    const gib: u64 = 1024 * 1024 * 1024;
    const mib: u64 = 1024 * 1024;
    if (bytes >= gib) {
        return std.mem.print(out, "{d}GiB", .{bytes / gib}) catch "?";
    }
    if (bytes >= mib) {
        return std.mem.print(out, "{d}MiB", .{bytes / mib}) catch "?";
    }
    if (bytes >= 1024) {
        return std.mem.print(out, "{d}KiB", .{bytes / 1024}) catch "?";
    }
    return std.mem.print(out, "{d}B", .{bytes}) catch "?";
}

// --- sound ------------------------------------------------------------------------

pub const VolumeInfo = struct {
    percent: u8,
    muted: bool,
};

pub fn parseWpctlVolume(text: []const u8) ?VolumeInfo {
    const line = std.mem.trim(u8, text, " \t\r\n");
    if (!std.mem.startsWith(u8, line, "Volume:")) return null;
    const rest = std.mem.trim(u8, line["Volume:".len..], " \t\r\n");
    var toks = std.mem.tokenizeAny(u8, rest, " \t");
    const num = toks.next() orelse return null;
    const vol = std.fmt.parseFloat(f64, num) catch return null;
    const scaled = vol * 100.0;
    const rounded: i64 = @intFromFloat(@round(scaled));
    const clamped: u8 = @intCast(@min(@as(i64, 100), @max(@as(i64, 0), rounded)));
    const muted = std.mem.find(u8, line, "[MUTED]") != null;
    return .{ .percent = clamped, .muted = muted };
}

// --- network ----------------------------------------------------------------------

const NmcliFields = struct {
    fields: [6][]const u8 = @splat(""),
    count: usize = 0,
};

fn splitNmcliLine(line: []const u8) NmcliFields {
    var result: NmcliFields = .{};
    var start: usize = 0;
    var i: usize = 0;
    while (i < line.len) : (i += 1) {
        if (line[i] == '\\' and i + 1 < line.len) {
            i += 1;
            continue;
        }
        if (line[i] == ':') {
            if (result.count < result.fields.len) {
                result.fields[result.count] = line[start..i];
                result.count += 1;
            }
            start = i + 1;
        }
    }
    if (result.count < result.fields.len) {
        result.fields[result.count] = line[start..];
        result.count += 1;
    }
    return result;
}

fn unescapeNmcli(src: []const u8, dst: []u8) []const u8 {
    var n: usize = 0;
    var i: usize = 0;
    while (i < src.len and n < dst.len) : (i += 1) {
        if (src[i] == '\\' and i + 1 < src.len) {
            i += 1;
        }
        dst[n] = src[i];
        n += 1;
    }
    return dst[0..n];
}

/// Finds the configured (or first wifi) device and copies the connected SSID
/// into `out_ssid`. Returns null when no device is connected.
pub fn parseNmcliSsid(text: []const u8, device: ?[]const u8, out_ssid: []u8) ?[]const u8 {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0) continue;
        const parsed = splitNmcliLine(line);
        if (parsed.count < 4) continue;
        const dev = parsed.fields[0];
        const typ = parsed.fields[1];
        const state = parsed.fields[2];
        const conn = parsed.fields[3];
        const matches = if (device) |want| std.mem.eql(u8, dev, want) else std.mem.eql(u8, typ, "wifi");
        if (!matches) continue;
        if (!std.mem.startsWith(u8, state, "connected")) continue;
        return unescapeNmcli(conn, out_ssid);
    }
    return null;
}

// --- disk -------------------------------------------------------------------------

pub const DiskInfo = struct {
    total: u64,
    used: u64,
    percent: u8,
};

pub fn parseDf(text: []const u8) ?DiskInfo {
    var last: ?[]const u8 = null;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len > 0) last = line;
    }
    const line = last orelse return null;
    var toks = std.mem.tokenizeAny(u8, line, " \t");
    var fields: [6][]const u8 = @splat("");
    var count: usize = 0;
    while (toks.next()) |tok| {
        if (count < fields.len) fields[count] = tok;
        count += 1;
    }
    if (count < 5) return null;
    const total = std.fmt.parseInt(u64, fields[1], 10) catch return null;
    const used = std.fmt.parseInt(u64, fields[2], 10) catch return null;
    const pct_tok = fields[4];
    if (pct_tok.len == 0 or pct_tok[pct_tok.len - 1] != '%') return null;
    const pct = std.fmt.parseInt(u8, pct_tok[0 .. pct_tok.len - 1], 10) catch return null;
    return .{ .total = total, .used = used, .percent = @min(pct, 100) };
}

pub fn parseDfPercent(text: []const u8) ?u8 {
    return if (parseDf(text)) |info| info.percent else null;
}

// --- removable storage -------------------------------------------------------------

pub const max_removable_entries = 24;

pub const RemovableEntry = struct {
    dev_buf: [64]u8 = undefined,
    dev_len: usize = 0,
    parent_buf: [64]u8 = undefined,
    parent_len: usize = 0,
    disk_buf: [128]u8 = undefined,
    disk_len: usize = 0,
    name_buf: [128]u8 = undefined,
    name_len: usize = 0,
    fstype_buf: [24]u8 = undefined,
    fstype_len: usize = 0,
    mount_buf: [256]u8 = undefined,
    mount_len: usize = 0,
    size: u64 = 0,
    mounted: bool = false,
    is_partition: bool = false,

    pub fn dev(self: *const RemovableEntry) []const u8 {
        return self.dev_buf[0..self.dev_len];
    }
    pub fn parent(self: *const RemovableEntry) []const u8 {
        return self.parent_buf[0..self.parent_len];
    }
    pub fn diskName(self: *const RemovableEntry) []const u8 {
        return self.disk_buf[0..self.disk_len];
    }
    pub fn name(self: *const RemovableEntry) []const u8 {
        return self.name_buf[0..self.name_len];
    }
    pub fn fstype(self: *const RemovableEntry) []const u8 {
        return self.fstype_buf[0..self.fstype_len];
    }
    pub fn mountPoint(self: *const RemovableEntry) []const u8 {
        return self.mount_buf[0..self.mount_len];
    }
};

pub const RemovableList = struct {
    entries: [max_removable_entries]RemovableEntry = undefined,
    count: usize = 0,
    physical_count: usize = 0,
};

fn jsonString(obj: std.json.ObjectMap, name: []const u8) ?[]const u8 {
    const v = obj.get(name) orelse return null;
    return if (v == .string) v.string else null;
}

fn jsonBool(obj: std.json.ObjectMap, name: []const u8) ?bool {
    const v = obj.get(name) orelse return null;
    return if (v == .bool) v.bool else null;
}

fn jsonU64(obj: std.json.ObjectMap, name: []const u8) ?u64 {
    const v = obj.get(name) orelse return null;
    if (v == .integer) {
        if (v.integer <= 0) return null;
        return @intCast(v.integer);
    }
    if (v == .float) {
        if (v.float <= 0) return null;
        return @intFromFloat(v.float);
    }
    return null;
}

fn trimmedOrNull(value: ?[]const u8) ?[]const u8 {
    const v = value orelse return null;
    const t = std.mem.trim(u8, v, " \t\r\n");
    return if (t.len > 0) t else null;
}

fn jsonMountpoint(obj: std.json.ObjectMap) ?[]const u8 {
    const v = obj.get("mountpoints") orelse return null;
    if (v != .array) return null;
    for (v.array.items) |item| {
        if (item != .string) continue;
        const t = std.mem.trim(u8, item.string, " \t\r\n");
        if (t.len > 0) return t;
    }
    return null;
}

fn copyInto(buf: []u8, len: *usize, text: []const u8) void {
    const n = @min(text.len, buf.len);
    @memcpy(buf[0..n], text[0..n]);
    len.* = n;
}

fn appendRemovableEntry(
    list: *RemovableList,
    dev: []const u8,
    parent: []const u8,
    disk_name: []const u8,
    name: []const u8,
    fstype: []const u8,
    mountpoint: ?[]const u8,
    size: u64,
    is_partition: bool,
) void {
    if (list.count >= max_removable_entries) return;
    var e: RemovableEntry = .{
        .size = size,
        .mounted = mountpoint != null,
        .is_partition = is_partition,
    };
    copyInto(&e.dev_buf, &e.dev_len, dev);
    copyInto(&e.parent_buf, &e.parent_len, parent);
    copyInto(&e.disk_buf, &e.disk_len, disk_name);
    copyInto(&e.name_buf, &e.name_len, name);
    copyInto(&e.fstype_buf, &e.fstype_len, fstype);
    if (mountpoint) |mp| copyInto(&e.mount_buf, &e.mount_len, mp);
    list.entries[list.count] = e;
    list.count += 1;
}

fn wholeDiskName(label: ?[]const u8, model: ?[]const u8, vendor: ?[]const u8, fallback: []const u8, buf: []u8) []const u8 {
    if (label) |l| return l;
    if (model) |m| {
        if (vendor) |v| {
            return std.mem.print(buf, "{s} {s}", .{ v, m }) catch m;
        }
        return m;
    }
    return fallback;
}

fn diskDisplayName(model: ?[]const u8, vendor: ?[]const u8, fallback: []const u8, buf: []u8) []const u8 {
    if (model) |m| {
        if (vendor) |v| {
            return std.mem.print(buf, "{s} {s}", .{ v, m }) catch m;
        }
        return m;
    }
    if (vendor) |v| return v;
    return fallback;
}

pub fn parseRemovableList(gpa: std.mem.Allocator, json_text: []const u8) RemovableList {
    var out: RemovableList = .{};
    var parsed = std.json.parseFromSlice(std.json.Value, gpa, json_text, .{}) catch return out;
    defer parsed.deinit();
    if (parsed.value != .object) return out;
    const devices_val = parsed.value.object.get("blockdevices") orelse return out;
    if (devices_val != .array) return out;

    for (devices_val.array.items) |dev_val| {
        if (dev_val != .object) continue;
        const obj = dev_val.object;
        const typ = jsonString(obj, "type") orelse continue;
        if (!std.mem.eql(u8, typ, "disk")) continue;

        const rm = jsonBool(obj, "rm") orelse false;
        const hotplug = jsonBool(obj, "hotplug") orelse false;
        const tran = trimmedOrNull(jsonString(obj, "tran")) orelse "";
        const removable = rm or hotplug or
            std.mem.eql(u8, tran, "usb") or std.mem.eql(u8, tran, "mmc");
        if (!removable) continue;

        const size = jsonU64(obj, "size") orelse continue;
        const disk_path = trimmedOrNull(jsonString(obj, "path")) orelse continue;
        const disk_name = trimmedOrNull(jsonString(obj, "name")) orelse disk_path;
        const disk_fstype = trimmedOrNull(jsonString(obj, "fstype"));
        const model = trimmedOrNull(jsonString(obj, "model"));
        const vendor = trimmedOrNull(jsonString(obj, "vendor"));
        var disk_display_buf: [160]u8 = undefined;
        const disk_display = diskDisplayName(model, vendor, disk_name, &disk_display_buf);

        var added = false;
        if (obj.get("children")) |children_val| {
            if (children_val == .array) {
                for (children_val.array.items) |child_val| {
                    if (child_val != .object) continue;
                    const child = child_val.object;
                    const ctyp = jsonString(child, "type") orelse continue;
                    if (!std.mem.eql(u8, ctyp, "part")) continue;
                    const csize = jsonU64(child, "size") orelse continue;
                    const cpath = trimmedOrNull(jsonString(child, "path")) orelse continue;
                    const cname = trimmedOrNull(jsonString(child, "name")) orelse cpath;
                    const clabel = trimmedOrNull(jsonString(child, "label"));
                    const cfstype = trimmedOrNull(jsonString(child, "fstype")) orelse "";
                    const cmount = jsonMountpoint(child);
                    appendRemovableEntry(
                        &out,
                        cpath,
                        disk_path,
                        disk_display,
                        if (clabel) |l| l else cname,
                        cfstype,
                        cmount,
                        csize,
                        true,
                    );
                    added = true;
                }
            }
        }

        if (!added) {
            if (disk_fstype) |fs| {
                var name_buf: [160]u8 = undefined;
                const name = wholeDiskName(trimmedOrNull(jsonString(obj, "label")), model, vendor, disk_name, &name_buf);
                appendRemovableEntry(
                    &out,
                    disk_path,
                    disk_path,
                    disk_display,
                    name,
                    fs,
                    jsonMountpoint(obj),
                    size,
                    false,
                );
                added = true;
            }
        }

        if (added) out.physical_count += 1;
    }
    return out;
}

pub fn scanRemovable(io: Io, gpa: std.mem.Allocator) RemovableList {
    const out = runCmd(gpa, io, &.{
        "lsblk",                                                                     "-J", "-b", "-o",
        "PATH,TYPE,SIZE,FSTYPE,LABEL,MOUNTPOINTS,RM,HOTPLUG,TRAN,MODEL,VENDOR,NAME",
    }, 1000) catch return .{};
    defer gpa.free(out);
    return parseRemovableList(gpa, out);
}

// --- battery ----------------------------------------------------------------------

pub const BatteryLevel = enum { critical, low, normal, high, full };

pub const BatteryInfo = struct {
    percent: ?u8 = null,
    level: ?BatteryLevel = null,
    charging: bool = false,
};

pub const max_batteries = 8;

pub const BatteryDevice = struct {
    id_buf: [64]u8 = undefined,
    id_len: usize = 0,
    name_buf: [128]u8 = undefined,
    name_len: usize = 0,
    status_buf: [32]u8 = undefined,
    status_len: usize = 0,
    info: BatteryInfo = .{},

    pub fn id(self: *const BatteryDevice) []const u8 {
        return self.id_buf[0..self.id_len];
    }
    pub fn name(self: *const BatteryDevice) []const u8 {
        return self.name_buf[0..self.name_len];
    }
    pub fn status(self: *const BatteryDevice) []const u8 {
        return self.status_buf[0..self.status_len];
    }
};

pub const BatteryList = struct {
    devices: [max_batteries]BatteryDevice,
    count: usize = 0,
};

fn parseBatteryLevel(text: []const u8) ?BatteryLevel {
    const s = std.mem.trim(u8, text, " \t\r\n");
    if (std.ascii.eqlIgnoreCase(s, "critical")) return .critical;
    if (std.ascii.eqlIgnoreCase(s, "low")) return .low;
    if (std.ascii.eqlIgnoreCase(s, "normal")) return .normal;
    if (std.ascii.eqlIgnoreCase(s, "high")) return .high;
    if (std.ascii.eqlIgnoreCase(s, "full")) return .full;
    return null;
}

pub fn parseBatteryInfo(capacity_text: ?[]const u8, level_text: ?[]const u8, status_text: []const u8) ?BatteryInfo {
    var info: BatteryInfo = .{};
    if (capacity_text) |cap| {
        const trim = std.mem.trim(u8, cap, " \t\r\n");
        if (std.fmt.parseInt(u8, trim, 10)) |pct| {
            info.percent = @min(pct, 100);
        } else |_| {}
    }
    if (level_text) |lvl| info.level = parseBatteryLevel(lvl);
    if (info.percent == null and info.level == null) return null;
    const status = std.mem.trim(u8, status_text, " \t\r\n");
    info.charging = std.mem.startsWith(u8, status, "Charging");
    return info;
}

pub fn parseBattery(capacity_text: []const u8, status_text: []const u8) ?BatteryInfo {
    return parseBatteryInfo(capacity_text, null, status_text);
}

pub fn batteryLevelLabel(level: BatteryLevel) []const u8 {
    return switch (level) {
        .critical => "Critical",
        .low => "Low",
        .normal => "Normal",
        .high => "High",
        .full => "Full",
    };
}

pub fn batteryScore(info: BatteryInfo) u8 {
    if (info.percent) |p| return p;
    if (info.level) |level| {
        return switch (level) {
            .critical => 0,
            .low => 20,
            .normal => 50,
            .high => 80,
            .full => 100,
        };
    }
    return 100;
}

fn readBatteryDevice(io: Io, gpa: std.mem.Allocator, base: []const u8, id: []const u8, fallback_name: []const u8) ?BatteryDevice {
    var cap_path_buf: [560]u8 = undefined;
    var level_path_buf: [560]u8 = undefined;
    var status_path_buf: [560]u8 = undefined;
    var model_path_buf: [560]u8 = undefined;
    const cap_path = std.mem.print(&cap_path_buf, "{s}/capacity", .{base}) catch return null;
    const level_path = std.mem.print(&level_path_buf, "{s}/capacity_level", .{base}) catch return null;
    const status_path = std.mem.print(&status_path_buf, "{s}/status", .{base}) catch return null;
    const model_path = std.mem.print(&model_path_buf, "{s}/model_name", .{base}) catch return null;

    const cap_buf: ?[]u8 = readSmallFile(io, gpa, cap_path, 128) catch null;
    defer if (cap_buf) |b| gpa.free(b);
    const level_buf: ?[]u8 = readSmallFile(io, gpa, level_path, 128) catch null;
    defer if (level_buf) |b| gpa.free(b);
    const status_buf: ?[]u8 = readSmallFile(io, gpa, status_path, 128) catch null;
    defer if (status_buf) |b| gpa.free(b);
    const model_buf: ?[]u8 = readSmallFile(io, gpa, model_path, 256) catch null;
    defer if (model_buf) |b| gpa.free(b);

    const info = parseBatteryInfo(cap_buf, level_buf, if (status_buf) |b| b else "") orelse return null;
    var dev: BatteryDevice = .{ .info = info };
    const id_n = @min(id.len, dev.id_buf.len);
    @memcpy(dev.id_buf[0..id_n], id[0..id_n]);
    dev.id_len = id_n;

    const model_trim = if (model_buf) |b| std.mem.trim(u8, b, " \t\r\n") else "";
    const name = if (model_trim.len > 0) model_trim else fallback_name;
    const name_n = @min(name.len, dev.name_buf.len);
    @memcpy(dev.name_buf[0..name_n], name[0..name_n]);
    dev.name_len = name_n;

    const status_trim = if (status_buf) |b| std.mem.trim(u8, b, " \t\r\n") else "";
    const st = if (status_trim.len > 0) status_trim else "Unknown";
    const st_n = @min(st.len, dev.status_buf.len);
    @memcpy(dev.status_buf[0..st_n], st[0..st_n]);
    dev.status_len = st_n;
    return dev;
}

fn finalizeUpowerDevice(
    list: *BatteryList,
    native_path: []const u8,
    model: []const u8,
    state: []const u8,
    percentage: ?u8,
    level: ?BatteryLevel,
) void {
    if (list.count >= max_batteries) return;
    // Skip synthetic UPower entries such as DisplayDevice (no native-path/model).
    if (native_path.len == 0) return;
    const is_bluez = std.mem.startsWith(u8, native_path, "/org/bluez/");
    if (percentage == null and level == null) return;
    const id_src = if (native_path.len > 0) native_path else model;
    const id_base = if (std.mem.lastIndexOfScalar(u8, id_src, '/')) |idx| id_src[idx + 1 ..] else id_src;
    if (!is_bluez) {
        // UPower also mirrors sysfs/HID++ devices; keep the sysfs entry when
        // present and only use UPower as a fallback if sysfs missed it.
        var i: usize = 0;
        while (i < list.count) : (i += 1) {
            if (std.mem.eql(u8, list.devices[i].id(), id_base)) return;
        }
    }
    var dev: BatteryDevice = .{
        .info = .{ .percent = percentage, .level = level, .charging = false },
    };
    const id_n = @min(id_base.len, dev.id_buf.len);
    @memcpy(dev.id_buf[0..id_n], id_base[0..id_n]);
    dev.id_len = id_n;
    const name = if (model.len > 0) model else id_base;
    const name_n = @min(name.len, dev.name_buf.len);
    @memcpy(dev.name_buf[0..name_n], name[0..name_n]);
    dev.name_len = name_n;

    const status = if (std.ascii.eqlIgnoreCase(state, "charging"))
        "Charging"
    else if (std.ascii.eqlIgnoreCase(state, "discharging"))
        "Discharging"
    else if (std.ascii.eqlIgnoreCase(state, "fully-charged"))
        "Full"
    else if (std.ascii.eqlIgnoreCase(state, "pending-charge"))
        "Pending"
    else if (std.ascii.eqlIgnoreCase(state, "empty"))
        "Empty"
    else
        "Unknown";
    const st_n = @min(status.len, dev.status_buf.len);
    @memcpy(dev.status_buf[0..st_n], status[0..st_n]);
    dev.status_len = st_n;
    dev.info.charging = std.ascii.eqlIgnoreCase(state, "charging");
    list.devices[list.count] = dev;
    list.count += 1;
}

/// Parses `upower -d` output and appends BlueZ (Bluetooth) battery devices.
pub fn parseUpowerBatteries(list: *BatteryList, text: []const u8) void {
    var native_buf: [160]u8 = undefined;
    var native_len: usize = 0;
    var model_buf: [128]u8 = undefined;
    var model_len: usize = 0;
    var state_buf: [32]u8 = undefined;
    var state_len: usize = 0;
    var percentage: ?u8 = null;
    var level: ?BatteryLevel = null;
    var active = false;

    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (std.mem.startsWith(u8, line, "Device:")) {
            if (active) finalizeUpowerDevice(list, native_buf[0..native_len], model_buf[0..model_len], state_buf[0..state_len], percentage, level);
            active = true;
            native_len = 0;
            model_len = 0;
            state_len = 0;
            percentage = null;
            level = null;
            continue;
        }
        if (!active) continue;
        if (std.mem.startsWith(u8, line, "Daemon:")) {
            finalizeUpowerDevice(list, native_buf[0..native_len], model_buf[0..model_len], state_buf[0..state_len], percentage, level);
            active = false;
            break;
        }
        const colon = std.mem.findScalar(u8, line, ':') orelse continue;
        const key = std.mem.trim(u8, line[0..colon], " \t");
        const val = std.mem.trim(u8, line[colon + 1 ..], " \t");
        if (std.mem.eql(u8, key, "native-path")) {
            native_len = @min(val.len, native_buf.len);
            @memcpy(native_buf[0..native_len], val[0..native_len]);
        } else if (std.mem.eql(u8, key, "model")) {
            model_len = @min(val.len, model_buf.len);
            @memcpy(model_buf[0..model_len], val[0..model_len]);
        } else if (std.mem.eql(u8, key, "state")) {
            state_len = @min(val.len, state_buf.len);
            @memcpy(state_buf[0..state_len], val[0..state_len]);
        } else if (std.mem.eql(u8, key, "percentage")) {
            if (std.mem.find(u8, val, "should be ignored") == null) {
                if (std.mem.findScalar(u8, val, '%')) |pct_idx| {
                    if (std.fmt.parseInt(u8, val[0..pct_idx], 10)) |pct| {
                        percentage = @min(pct, 100);
                    } else |_| {}
                }
            }
        } else if (std.mem.eql(u8, key, "battery-level")) {
            level = parseBatteryLevel(val);
        }
    }
    if (active) finalizeUpowerDevice(list, native_buf[0..native_len], model_buf[0..model_len], state_buf[0..state_len], percentage, level);
}

pub fn scanBatteries(io: Io, gpa: std.mem.Allocator, pin: ?[]const u8) BatteryList {
    var list: BatteryList = .{ .devices = undefined };
    if (pin) |target| {
        var path_buf: [512]u8 = undefined;
        const base = if (target.len > 0 and target[0] == '/')
            target
        else
            std.mem.print(&path_buf, "/sys/class/power_supply/{s}", .{target}) catch return list;
        const id = if (target.len > 0 and target[0] == '/') blk: {
            const idx = std.mem.lastIndexOfScalar(u8, target, '/') orelse break :blk target;
            break :blk target[idx + 1 ..];
        } else target;
        if (readBatteryDevice(io, gpa, base, id, id)) |dev| {
            list.devices[0] = dev;
            list.count = 1;
        }
        return list;
    }

    var dir = std.Io.Dir.openDirAbsolute(io, "/sys/class/power_supply", .{ .iterate = true }) catch return list;
    defer dir.close(io);
    var it = dir.iterate();
    while (it.next(io) catch null) |entry| {
        if (list.count >= max_batteries) break;
        var type_buf: [512]u8 = undefined;
        const type_path = std.mem.print(&type_buf, "/sys/class/power_supply/{s}/type", .{entry.name}) catch continue;
        const type_text = readSmallFile(io, gpa, type_path, 64) catch continue;
        const is_battery = std.ascii.eqlIgnoreCase(std.mem.trim(u8, type_text, " \t\r\n"), "Battery");
        gpa.free(type_text);
        if (!is_battery) continue;

        var base_buf: [512]u8 = undefined;
        const base = std.mem.print(&base_buf, "/sys/class/power_supply/{s}", .{entry.name}) catch continue;
        if (readBatteryDevice(io, gpa, base, entry.name, entry.name)) |dev| {
            list.devices[list.count] = dev;
            list.count += 1;
        }
    }
    // BlueZ/Bluetooth batteries are exposed through UPower, not sysfs.
    if (runCmd(gpa, io, &.{ "upower", "-d" }, 1000)) |upower_out| {
        defer gpa.free(upower_out);
        parseUpowerBatteries(&list, upower_out);
    } else |_| {}
    return list;
}

pub fn worstBattery(list: *const BatteryList) ?*const BatteryDevice {
    if (list.count == 0) return null;
    var best_idx: usize = 0;
    var best_score = batteryScore(list.devices[0].info);
    var i: usize = 1;
    while (i < list.count) : (i += 1) {
        const score = batteryScore(list.devices[i].info);
        if (score < best_score) {
            best_score = score;
            best_idx = i;
        }
    }
    return &list.devices[best_idx];
}

// --- time -------------------------------------------------------------------------

const Civil = struct {
    year: i64,
    month: u8,
    day: u8,
};

fn civilFromDays(days_since_epoch: i64) Civil {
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
        .year = y + (if (m <= 2) @as(i64, 1) else 0),
        .month = @intCast(m),
        .day = @intCast(d),
    };
}

const weekday_short = [_][]const u8{ "Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat" };
const weekday_long = [_][]const u8{ "Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday" };

fn writeTwo(w: *Io.Writer, value: i64) Io.Writer.Error!void {
    const v = @mod(value, 100);
    try w.writeByte(@intCast('0' + @divTrunc(v, 10)));
    try w.writeByte(@intCast('0' + @mod(v, 10)));
}

fn writeYear(w: *Io.Writer, year: i64) Io.Writer.Error!void {
    const y = @mod(year, 10000);
    try w.writeByte(@intCast('0' + @divTrunc(y, 1000)));
    try w.writeByte(@intCast('0' + @divTrunc(@mod(y, 1000), 100)));
    try w.writeByte(@intCast('0' + @divTrunc(@mod(y, 100), 10)));
    try w.writeByte(@intCast('0' + @mod(y, 10)));
}

/// Formats epoch seconds with a fixed offset using a small strftime subset:
/// %a %A %d %m %Y %H %M %S %R %%.
pub fn formatTime(epoch_secs: i64, offset_secs: i32, fmt: []const u8, out: []u8) ![]const u8 {
    const local = epoch_secs + offset_secs;
    const days = @divFloor(local, 86400);
    const secs_of_day = @mod(local, 86400);
    const civil = civilFromDays(days);
    const weekday: usize = @intCast(@mod(days + 4, 7));
    const hour = @divTrunc(secs_of_day, 3600);
    const minute = @divTrunc(@mod(secs_of_day, 3600), 60);
    const second = @mod(secs_of_day, 60);

    var fw = Io.Writer.fixed(out);
    const w = &fw;
    var i: usize = 0;
    while (i < fmt.len) : (i += 1) {
        if (fmt[i] != '%') {
            try w.writeByte(fmt[i]);
            continue;
        }
        i += 1;
        if (i >= fmt.len) {
            try w.writeByte('%');
            break;
        }
        switch (fmt[i]) {
            'a' => try w.writeAll(weekday_short[weekday]),
            'A' => try w.writeAll(weekday_long[weekday]),
            'd' => try writeTwo(w, civil.day),
            'm' => try writeTwo(w, civil.month),
            'Y' => try writeYear(w, civil.year),
            'H' => try writeTwo(w, hour),
            'M' => try writeTwo(w, minute),
            'S' => try writeTwo(w, second),
            'R' => {
                try writeTwo(w, hour);
                try w.writeByte(':');
                try writeTwo(w, minute);
            },
            '%' => try w.writeByte('%'),
            else => {
                try w.writeByte('%');
                try w.writeByte(fmt[i]);
            },
        }
    }
    return fw.buffered();
}

// --- TZif (/etc/localtime) --------------------------------------------------------

fn readU32BE(data: []const u8, off: usize) !u32 {
    if (off + 4 > data.len) return error.Truncated;
    return (@as(u32, data[off]) << 24) |
        (@as(u32, data[off + 1]) << 16) |
        (@as(u32, data[off + 2]) << 8) |
        @as(u32, data[off + 3]);
}

fn readI32BE(data: []const u8, off: usize) !i32 {
    return @bitCast(try readU32BE(data, off));
}

fn readI64BE(data: []const u8, off: usize) !i64 {
    if (off + 8 > data.len) return error.Truncated;
    const hi = try readU32BE(data, off);
    const lo = try readU32BE(data, off + 4);
    return @bitCast((@as(u64, hi) << 32) | @as(u64, lo));
}

const TzCounts = struct {
    ttisgmtcnt: u32,
    ttisstdcnt: u32,
    leapcnt: u32,
    timecnt: u32,
    typecnt: u32,
    charcnt: u32,
};

fn parseTzHeader(data: []const u8, off: usize) !struct { version: u8, counts: TzCounts } {
    if (off + 44 > data.len) return error.Truncated;
    if (!std.mem.eql(u8, data[off .. off + 4], "TZif")) return error.BadTzif;
    const version = data[off + 4];
    const counts: TzCounts = .{
        .ttisgmtcnt = try readU32BE(data, off + 20),
        .ttisstdcnt = try readU32BE(data, off + 24),
        .leapcnt = try readU32BE(data, off + 28),
        .timecnt = try readU32BE(data, off + 32),
        .typecnt = try readU32BE(data, off + 36),
        .charcnt = try readU32BE(data, off + 40),
    };
    return .{ .version = version, .counts = counts };
}

fn tzBodySize(counts: TzCounts, time_size: usize) !usize {
    const t = @as(usize, counts.timecnt);
    const ty = @as(usize, counts.typecnt);
    const c = @as(usize, counts.charcnt);
    const l = @as(usize, counts.leapcnt);
    const stdcnt = @as(usize, counts.ttisstdcnt);
    const gmt = @as(usize, counts.ttisgmtcnt);
    return t * time_size + t + ty * 6 + c + l * (time_size + 4) + stdcnt + gmt;
}

fn parseTzBody(data: []const u8, body_off: usize, counts: TzCounts, time_size: usize, epoch: i64) !i32 {
    const timecnt: usize = @intCast(counts.timecnt);
    const typecnt: usize = @intCast(counts.typecnt);
    if (typecnt == 0) return error.BadTzif;
    const trans_off = body_off;
    const idx_off = trans_off + timecnt * time_size;
    const types_off = idx_off + timecnt;
    if (types_off + typecnt * 6 > data.len) return error.Truncated;

    var chosen: usize = 0;
    if (timecnt > 0) {
        var found = false;
        var i: usize = 0;
        while (i < timecnt) : (i += 1) {
            const t = if (time_size == 8)
                try readI64BE(data, trans_off + i * 8)
            else
                @as(i64, try readI32BE(data, trans_off + i * 4));
            if (t <= epoch) {
                const idx = data[idx_off + i];
                if (idx < typecnt) chosen = idx;
                found = true;
            } else break;
        }
        if (!found) {
            // Before the first transition: first non-DST type, else offset 0.
            var j2: usize = 0;
            var found_std = false;
            while (j2 < typecnt) : (j2 += 1) {
                const isdst = data[types_off + j2 * 6 + 4];
                if (isdst == 0) {
                    chosen = j2;
                    found_std = true;
                    break;
                }
            }
            if (!found_std) chosen = 0;
        }
    } else {
        var j2: usize = 0;
        while (j2 < typecnt) : (j2 += 1) {
            if (data[types_off + j2 * 6 + 4] == 0) {
                chosen = j2;
                break;
            }
        }
    }
    return try readI32BE(data, types_off + chosen * 6);
}

/// Returns the UTC offset (seconds) at `epoch` from TZif bytes.
pub fn parseTZifOffset(data: []const u8, epoch: i64) ?i32 {
    const first = parseTzHeader(data, 0) catch return null;
    var counts = first.counts;
    var body_off: usize = 44;
    var time_size: usize = 4;

    if (first.version == '2' or first.version == '3' or first.version == '4') {
        const v1_size = tzBodySize(counts, 4) catch return null;
        const second_off = 44 + v1_size;
        if (second_off + 44 <= data.len) {
            if (parseTzHeader(data, second_off)) |second| {
                counts = second.counts;
                body_off = second_off + 44;
                time_size = 8;
            } else |_| {}
        }
    }
    return parseTzBody(data, body_off, counts, time_size, epoch) catch null;
}

pub fn localOffsetSeconds(io: Io, gpa: std.mem.Allocator) i32 {
    const data = readSmallFile(io, gpa, "/etc/localtime", 64 * 1024) catch return 0;
    defer gpa.free(data);
    const epoch = Io.Clock.real.now(io).toSeconds();
    return parseTZifOffset(data, epoch) orelse 0;
}

fn expandWeatherTemplate(
    allocator: std.mem.Allocator,
    template: []const u8,
    api_key: []const u8,
    loc: config.WeatherLocation,
    value: []const u8,
) ![]u8 {
    var out: Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    var i: usize = 0;
    while (i < template.len) {
        if (template[i] != '{') {
            try out.writer.writeByte(template[i]);
            i += 1;
            continue;
        }
        const end = std.mem.findScalarPos(u8, template, i + 1, '}') orelse {
            try out.writer.writeByte(template[i]);
            i += 1;
            continue;
        };
        const key = template[i + 1 .. end];
        if (std.mem.eql(u8, key, "lat")) {
            if (loc.lat) |v| try out.writer.print("{d}", .{v});
        } else if (std.mem.eql(u8, key, "lon")) {
            if (loc.lon) |v| try out.writer.print("{d}", .{v});
        } else if (std.mem.eql(u8, key, "location")) {
            try out.writer.writeAll(loc.query orelse loc.name);
        } else if (std.mem.eql(u8, key, "api_key")) {
            try out.writer.writeAll(api_key);
        } else if (std.mem.eql(u8, key, "value")) {
            try out.writer.writeAll(value);
        } else {
            try out.writer.writeAll(template[i .. end + 1]);
        }
        i = end + 1;
    }
    return out.toOwnedSlice();
}

fn extractJsonPathValue(allocator: std.mem.Allocator, json: []const u8, path: []const u8) !?[]const u8 {
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, json, .{});
    var cur = parsed.value;
    var parts = std.mem.splitScalar(u8, path, '.');
    while (parts.next()) |part| {
        if (part.len == 0) continue;
        switch (cur) {
            .object => |obj| cur = obj.get(part) orelse return null,
            .array => |arr| {
                const idx = std.fmt.parseInt(usize, part, 10) catch return null;
                if (idx >= arr.items.len) return null;
                cur = arr.items[idx];
            },
            else => return null,
        }
    }
    return switch (cur) {
        .string => |str| try allocator.dupe(u8, str),
        .integer => |n| try std.mem.print(newValueBuf(allocator) catch return null, "{d}", .{n}),
        .float => |f| try std.mem.print(newValueBuf(allocator) catch return null, "{d}", .{f}),
        .bool => |b| try allocator.dupe(u8, if (b) "true" else "false"),
        .number_string => |str| try allocator.dupe(u8, str),
        else => null,
    };
}

// Small helper allocators for fixed-size formatting buffers.
fn newHeaderBuf(allocator: std.mem.Allocator) ![]u8 {
    return try allocator.alloc(u8, 256);
}
fn newValueBuf(allocator: std.mem.Allocator) ![]u8 {
    return try allocator.alloc(u8, 128);
}

// --- tests ------------------------------------------------------------------------

test "cpu parsing and delta usage" {
    const s1 = parseCpuStat("cpu  100 0 50 850 0 0 0 0\ncpu0 50 0 25 425 0 0 0 0\n").?;
    try std.testing.expectEqual(@as(u64, 1000), s1.total);
    try std.testing.expectEqual(@as(u64, 850), s1.idle);
    const s2 = parseCpuStat("cpu  160 0 70 870 0 0 0 0\n").?;
    try std.testing.expectEqual(@as(u64, 1100), s2.total);
    // busy delta = 100 - 20 = 80 over 100 -> 80%
    try std.testing.expectEqual(@as(u8, 80), cpuUsagePercent(s1, s2));
    try std.testing.expectEqual(@as(u8, 0), cpuUsagePercent(s1, s1));
}

test "memory parsing, formatting and thresholds" {
    const text =
        \\MemTotal:       16384000 kB
        \\MemFree:          500000 kB
        \\MemAvailable:    2500000 kB
        \\Buffers:          100000 kB
        \\Cached:          1500000 kB
    ;
    const info = parseMeminfo(text).?;
    try std.testing.expectEqual(@as(u64, 16384000 * 1024), info.total);
    try std.testing.expectEqual(@as(u64, 2500000 * 1024), info.available);
    var buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings("2GiB", formatBytes(2 * 1024 * 1024 * 1024, &buf));
    try std.testing.expectEqualStrings("512MiB", formatBytes(512 * 1024 * 1024, &buf));
    try std.testing.expectEqual(State.info, stateAtLeast(25, 20, 60, 90));
    try std.testing.expectEqual(State.warning, stateAtLeast(60, 20, 60, 90));
    try std.testing.expectEqual(State.critical, stateAtLeast(100, 20, 60, 90));
    try std.testing.expectEqual(State.idle, stateAtLeast(19, 20, 60, 90));
}

test "wpctl volume parsing" {
    const v = parseWpctlVolume("Volume: 0.70\n").?;
    try std.testing.expectEqual(@as(u8, 70), v.percent);
    try std.testing.expect(!v.muted);
    const muted = parseWpctlVolume("Volume: 0.35 [MUTED]\n").?;
    try std.testing.expectEqual(@as(u8, 35), muted.percent);
    try std.testing.expect(muted.muted);
    const one = parseWpctlVolume("Volume: 1.00\n").?;
    try std.testing.expectEqual(@as(u8, 100), one.percent);
    try std.testing.expect(parseWpctlVolume("garbage") == null);
}

test "nmcli device parsing with escaping and cache fallback" {
    const output =
        "wlp7s0:wifi:connected:UZO-61D9F0-EXT5G\n" ++
        "eth0:ethernet:unavailable:\\\n";
    var ssid_buf: [64]u8 = undefined;
    const ssid = parseNmcliSsid(output, "wlp7s0", &ssid_buf).?;
    try std.testing.expectEqualStrings("UZO-61D9F0-EXT5G", ssid);

    var escaped_buf: [64]u8 = undefined;
    const escaped = parseNmcliSsid("wlp7s0:wifi:connected:My\\:Net \\\\ X\n", "wlp7s0", &escaped_buf).?;
    try std.testing.expectEqualStrings("My:Net \\ X", escaped);

    var down_buf: [64]u8 = undefined;
    try std.testing.expect(parseNmcliSsid("wlp7s0:wifi:disconnected:\n", "wlp7s0", &down_buf) == null);

    var auto_buf: [64]u8 = undefined;
    const auto = parseNmcliSsid("lo:loopback:connected:lo\nwlp7s0:wifi:connected:Home\n", null, &auto_buf).?;
    try std.testing.expectEqualStrings("Home", auto);
}

test "df percent and battery parsing" {
    const df =
        "Filesystem 1-blocks Used Available Capacity Mounted on\n" ++
        "/dev/nvme0n1p2 472046772224 249925083136 198067834880 56% /\n";
    try std.testing.expectEqual(@as(?u8, 56), parseDfPercent(df));
    try std.testing.expect(parseDfPercent("garbage") == null);

    const b = parseBattery("85\n", "Charging\n").?;
    try std.testing.expectEqual(@as(?u8, 85), b.percent);
    try std.testing.expect(b.charging);
    const b2 = parseBattery("12\n", "Discharging\n").?;
    try std.testing.expectEqual(@as(?u8, 12), b2.percent);
    try std.testing.expect(!b2.charging);
    try std.testing.expect(parseBattery("bad", "Full") == null);
    const lvl = parseBatteryInfo(null, "Low\n", "Discharging\n").?;
    try std.testing.expectEqual(@as(?u8, null), lvl.percent);
    try std.testing.expectEqual(@as(?BatteryLevel, .low), lvl.level);
    try std.testing.expect(!lvl.charging);
    try std.testing.expectEqual(State.warning, stateLow(15, 20, 10));
    try std.testing.expectEqual(State.critical, stateLow(8, 20, 10));
}

test "time formatting with offset and strftime subset" {
    var buf: [128]u8 = undefined;
    // 2026-12-19 16:40:00 UTC = Sat 19/12 16:40
    const epoch: i64 = 1797698400;
    const s = try formatTime(epoch, 0, "%a %d/%m %R", &buf);
    try std.testing.expectEqualStrings("Sat 19/12 16:40", s);
    const s2 = try formatTime(epoch, 3600, "%Y-%m-%d %H:%M:%S %A %%", &buf);
    try std.testing.expectEqualStrings("2026-12-19 17:40:00 Saturday %", s2);
}

test "split icon/value fixed slots and muted icon width" {
    const gpa = std.testing.allocator;
    var arena_inst = std.heap.ArenaAllocator.init(gpa);
    defer arena_inst.deinit();

    const source: [:0]const u8 =
        \\.{
        \\    .blocks = .{
        \\        .{ .kind = .sound, .icon_width = 36, .value_width = 56 },
        \\    },
        \\}
    ;
    const cfg = try config.parseZon(gpa, arena_inst.allocator(), source);
    var state = BlockState.init(&cfg.blocks[0]);
    state.setIcon("\u{f026} \u{f00d}");
    state.setValue("70%");

    const theme: config.Theme = .{};
    var out: [2]protocol.Block = undefined;
    var n: usize = 0;
    state.appendBlocks(&out, &n, &theme);
    try std.testing.expectEqual(@as(usize, 2), n);
    try std.testing.expectEqualStrings("sound", out[0].name);
    try std.testing.expectEqualStrings("sound", out[1].name);
    try std.testing.expectEqual(@as(?u32, 36), out[0].min_width);
    try std.testing.expectEqual(@as(?u32, 56), out[1].min_width);
    try std.testing.expectEqual(@as(?bool, false), out[0].separator);
    try std.testing.expectEqual(@as(?u32, 0), out[0].separator_block_width);
    try std.testing.expect(std.mem.find(u8, out[0].full_text, "\u{f026}") != null);
    try std.testing.expectEqualStrings("70% ", out[1].full_text);

    // Unmuted single-glyph icon still occupies the same fixed slot.
    state.setIcon("\u{f028}");
    var out2: [2]protocol.Block = undefined;
    var n2: usize = 0;
    state.appendBlocks(&out2, &n2, &theme);
    try std.testing.expectEqual(@as(?u32, 36), out2[0].min_width);
    try std.testing.expectEqual(@as(?u32, 56), out2[1].min_width);
}

test "natural-width mode: split=false and min_width=0 emits one unwidthed block" {
    const gpa = std.testing.allocator;
    var arena_inst = std.heap.ArenaAllocator.init(gpa);
    defer arena_inst.deinit();
    const source: [:0]const u8 =
        \\.{
        \\    .blocks = .{
        \\        .{ .kind = .cpu, .icon = "\u{f0e4}", .split = false, .min_width = 0 },
        \\    },
        \\}
    ;
    const cfg = try config.parseZon(gpa, arena_inst.allocator(), source);
    var state = BlockState.init(&cfg.blocks[0]);
    state.setValue("0%");
    const theme: config.Theme = .{};
    var out: [2]protocol.Block = undefined;
    var n: usize = 0;
    state.appendBlocks(&out, &n, &theme);
    try std.testing.expectEqual(@as(usize, 1), n);
    try std.testing.expectEqual(@as(?u32, 0), out[0].min_width);
    try std.testing.expect(std.mem.find(u8, out[0].full_text, "0%") != null);
}

test "bluetooth icon-only block omits empty value and hidden emits nothing" {
    const gpa = std.testing.allocator;
    var arena_inst = std.heap.ArenaAllocator.init(gpa);
    defer arena_inst.deinit();
    const source: [:0]const u8 =
        \\.{
        \\    .blocks = .{
        \\        .{ .kind = .bluetooth, .split = false, .min_width = 0 },
        \\    },
        \\}
    ;
    const cfg = try config.parseZon(gpa, arena_inst.allocator(), source);
    var state = BlockState.init(&cfg.blocks[0]);
    state.hidden = false;
    state.setIcon(bluetooth.glyph_connected);
    state.value_len = 0;
    const theme: config.Theme = .{};
    var out: [2]protocol.Block = undefined;
    var n: usize = 0;
    state.appendBlocks(&out, &n, &theme);
    try std.testing.expectEqual(@as(usize, 1), n);
    try std.testing.expectEqualStrings(" \u{f00b1} ", out[0].full_text);
    try std.testing.expectEqual(@as(?u32, 0), out[0].min_width);

    state.hidden = true;
    n = 0;
    state.appendBlocks(&out, &n, &theme);
    try std.testing.expectEqual(@as(usize, 0), n);
}

test "TZif offset parsing from synthetic v2 file" {
    var data: [44 + 44 + 8 + 1 + 6]u8 = @splat(0);
    @memcpy(data[0..5], "TZif2");
    // v1 header counts all zero
    // second header at 44
    @memcpy(data[44..49], "TZif2");
    // timecnt = 1, typecnt = 1, charcnt = 0
    std.mem.writeInt(u32, data[44 + 32 ..][0..4], 1, .big);
    std.mem.writeInt(u32, data[44 + 36 ..][0..4], 1, .big);
    const body = 88;
    // transition at epoch 0 (i64 big endian)
    std.mem.writeInt(u64, data[body..][0..8], 0, .big);
    data[body + 8] = 0; // type index
    // ttinfo: utoff = 3600, isdst = 0, desigidx = 0
    std.mem.writeInt(u32, data[body + 9 ..][0..4], 3600, .big);
    data[body + 13] = 0;
    data[body + 14] = 0;
    try std.testing.expectEqual(@as(?i32, 3600), parseTZifOffset(&data, 100));
    try std.testing.expectEqual(@as(?i32, null), parseTZifOffset("nope", 100));
}

test "weather template expansion and JSON path extraction" {
    const gpa = std.testing.allocator;
    var arena_inst = std.heap.ArenaAllocator.init(gpa);
    defer arena_inst.deinit();
    const a = arena_inst.allocator();
    const loc: config.WeatherLocation = .{ .name = "Lisbon", .lat = 38.7, .lon = -9.1 };
    const url = try expandWeatherTemplate(a, "https://x/?lat={lat}&lon={lon}&q={location}&k={api_key}", "secret", loc, "");
    try std.testing.expectEqualStrings("https://x/?lat=38.7&lon=-9.1&q=Lisbon&k=secret", url);
    const fmt = try expandWeatherTemplate(a, "{location}: {value}°C", "", loc, "21.5");
    try std.testing.expectEqualStrings("Lisbon: 21.5°C", fmt);

    const json =
        \\{"current":{"temperature_2m":18.7,"code":3},"list":[{"v":"ok"}]}
    ;
    const v1 = (try extractJsonPathValue(a, json, "current.temperature_2m")).?;
    try std.testing.expectEqualStrings("18.7", v1);
    const v2 = (try extractJsonPathValue(a, json, "list.0.v")).?;
    try std.testing.expectEqualStrings("ok", v2);
    try std.testing.expect((try extractJsonPathValue(a, json, "missing.path")) == null);
}

test "battery ranking picks lowest/worst device" {
    var list: BatteryList = .{ .devices = undefined };
    list.devices[0].info = .{ .percent = 80 };
    list.devices[1].info = .{ .level = .low };
    list.devices[2].info = .{ .level = .critical };
    list.count = 3;
    const worst = worstBattery(&list).?;
    try std.testing.expectEqual(@as(?BatteryLevel, .critical), worst.info.level);
    try std.testing.expectEqual(@as(u8, 0), batteryScore(list.devices[2].info));
    try std.testing.expectEqual(@as(u8, 80), batteryScore(list.devices[0].info));
}

test "UPower BlueZ battery parsing and sysfs fallback" {
    const sample =
        \\Device: /org/freedesktop/UPower/devices/keyboard_dev_D3_A5_4E_38_24_AA
        \\  native-path:          /org/bluez/hci0/dev_D3_A5_4E_38_24_AA
        \\  model:                Keychron B6 Pro
        \\  state:                unknown
        \\  percentage:           100%
        \\
        \\Device: /org/freedesktop/UPower/devices/mouse_hidpp_battery_0
        \\  native-path:          hidpp_battery_0
        \\  model:                Logitech M720 Triathlon
        \\  state:                discharging
        \\  battery-level:        low
        \\  percentage:           10% (should be ignored)
        \\
        \\Device: /org/freedesktop/UPower/devices/DisplayDevice
        \\  power supply:         no
        \\  warning-level:        none
        \\  percentage:           0%
        \\Daemon:
        \\  on-battery: no
    ;
    // Empty list: UPower fallback includes both the sysfs-less mouse and BlueZ keyboard.
    var fallback: BatteryList = .{ .devices = undefined };
    parseUpowerBatteries(&fallback, sample);
    try std.testing.expectEqual(@as(usize, 2), fallback.count);
    try std.testing.expectEqualStrings("Keychron B6 Pro", fallback.devices[0].name());
    try std.testing.expectEqual(@as(?u8, 100), fallback.devices[0].info.percent);
    try std.testing.expectEqualStrings("Unknown", fallback.devices[0].status());
    try std.testing.expectEqualStrings("dev_D3_A5_4E_38_24_AA", fallback.devices[0].id());
    try std.testing.expectEqualStrings("hidpp_battery_0", fallback.devices[1].id());
    try std.testing.expectEqual(@as(?BatteryLevel, .low), fallback.devices[1].info.level);
    try std.testing.expectEqualStrings("Discharging", fallback.devices[1].status());

    // Existing sysfs entry: UPower does not duplicate it; only BlueZ is appended.
    var with_sysfs: BatteryList = .{ .devices = undefined };
    with_sysfs.devices[0] = .{ .info = .{ .level = .low } };
    @memcpy(with_sysfs.devices[0].id_buf[0.."hidpp_battery_0".len], "hidpp_battery_0");
    with_sysfs.devices[0].id_len = "hidpp_battery_0".len;
    with_sysfs.count = 1;
    parseUpowerBatteries(&with_sysfs, sample);
    try std.testing.expectEqual(@as(usize, 2), with_sysfs.count);
    try std.testing.expectEqualStrings("Keychron B6 Pro", with_sysfs.devices[1].name());
}

test "removable lsblk filtering: physical count, partitions, empty reader and optical" {
    const gpa = std.testing.allocator;
    const json =
        \\{"blockdevices":[
        \\ {"name":"nvme0n1","path":"/dev/nvme0n1","type":"disk","size":500107862016,"rm":false,"hotplug":false,"tran":"nvme","children":[
        \\   {"name":"nvme0n1p1","path":"/dev/nvme0n1p1","type":"part","size":1073741824,"fstype":"vfat","mountpoints":["/boot"]}
        \\ ]},
        \\ {"name":"sdc","path":"/dev/sdc","type":"disk","size":0,"rm":true,"hotplug":false,"tran":"usb","model":"STORAGE DEVICE"},
        \\ {"name":"sdd","path":"/dev/sdd","type":"disk","size":7743995904,"rm":true,"hotplug":false,"tran":"usb","model":"TF10","vendor":"TDK LoR ","fstype":"iso9660","label":"alpine-std","mountpoints":[],"children":[
        \\   {"name":"sdd1","path":"/dev/sdd1","type":"part","size":370147328,"fstype":"iso9660","label":"alpine-std","mountpoints":["/run/media/acrae/alpine-std"]},
        \\   {"name":"sdd2","path":"/dev/sdd2","type":"part","size":1474560,"fstype":"vfat","mountpoints":[]}
        \\ ]},
        \\ {"name":"sde","path":"/dev/sde","type":"disk","size":8000000000,"rm":true,"hotplug":false,"tran":"usb","model":"USB Stick","fstype":"vfat","label":"STICK","mountpoints":[]},
        \\ {"name":"sr0","path":"/dev/sr0","type":"rom","size":1073741312,"rm":true,"hotplug":false,"tran":"sata"}
        \\]}
    ;
    const list = parseRemovableList(gpa, json);
    try std.testing.expectEqual(@as(usize, 3), list.count);
    try std.testing.expectEqual(@as(usize, 2), list.physical_count);
    try std.testing.expectEqualStrings("/dev/sdd1", list.entries[0].dev());
    try std.testing.expectEqualStrings("/dev/sdd", list.entries[0].parent());
    try std.testing.expectEqualStrings("TDK LoR TF10", list.entries[0].diskName());
    try std.testing.expectEqualStrings("TDK LoR TF10", list.entries[1].diskName());
    try std.testing.expectEqualStrings("alpine-std", list.entries[0].name());
    try std.testing.expect(list.entries[0].mounted);
    try std.testing.expectEqualStrings("/run/media/acrae/alpine-std", list.entries[0].mountPoint());
    try std.testing.expectEqualStrings("/dev/sdd2", list.entries[1].dev());
    try std.testing.expect(!list.entries[1].mounted);
    try std.testing.expectEqualStrings("sdd2", list.entries[1].name());
    try std.testing.expectEqualStrings("/dev/sde", list.entries[2].dev());
    try std.testing.expectEqualStrings("/dev/sde", list.entries[2].parent());
    try std.testing.expect(!list.entries[2].is_partition);
}
