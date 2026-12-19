const std = @import("std");

const pc_packages = [_][]const u8{
    "pangocairo-1.0",
    "pango-1.0",
    "cairo",
    "gobject-2.0",
    "glib-2.0",
    "xkbcommon",
};

const pc_files = [_][]const u8{
    "pangocairo.pc",
    "pango.pc",
    "cairo.pc",
    "gobject-2.0.pc",
    "glib-2.0.pc",
    "xkbcommon.pc",
};

const lib_markers = [_][]const u8{
    "libpangocairo-1.0.so.0",
    "libpango-1.0.so.0",
    "libcairo.so.2",
    "libgobject-2.0.so.0",
    "libglib-2.0.so.0",
    "libxkbcommon.so.0",
};

const LibDir = struct {
    dir: []const u8,
    marker: []const u8,
};

fn isElf64Shared(io: std.Io, path: []const u8) bool {
    var file = std.Io.Dir.cwd().openFile(io, path, .{}) catch return false;
    defer file.close(io);
    var bytes: [8]u8 = undefined;
    const n = file.readPositionalAll(io, &bytes, 0) catch return false;
    if (n < 5) return false;
    if (!std.mem.eql(u8, bytes[0..4], "\x7fELF")) return false;
    if (bytes[4] != 2) return false; // EI_CLASS == ELFCLASS64
    return true;
}

fn addUniqueDir(dirs: *std.ArrayList([]const u8), alloc: std.mem.Allocator, dir: []const u8) void {
    for (dirs.items) |existing| {
        if (std.mem.eql(u8, existing, dir)) return;
    }
    dirs.append(alloc, dir) catch @panic("OOM");
}

fn parsePcLibDir(io: std.Io, alloc: std.mem.Allocator, pc_path: []const u8) ?[]const u8 {
    const bytes = std.Io.Dir.cwd().readFileAlloc(io, pc_path, alloc, .limited(64 * 1024)) catch return null;
    var prefix: ?[]const u8 = null;
    var libdir: ?[]const u8 = null;
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (std.mem.startsWith(u8, line, "prefix=")) {
            prefix = line["prefix=".len..];
        } else if (std.mem.startsWith(u8, line, "libdir=")) {
            libdir = line["libdir=".len..];
        }
    }
    if (libdir) |ld| {
        if (std.mem.startsWith(u8, ld, "${prefix}")) {
            const p = prefix orelse return null;
            return std.mem.concat(alloc, u8, &.{ p, ld["${prefix}".len..] }) catch null;
        }
        return ld;
    }
    if (prefix) |p| return std.mem.concat(alloc, u8, &.{ p, "/lib" }) catch null;
    return null;
}

fn discoverLibDirs(b: *std.Build) []LibDir {
    const alloc = b.allocator;
    const io = b.graph.io;
    var dirs: std.ArrayList([]const u8) = .empty;

    // Preferred: pkg-config (available in `nix develop` and Nix builds).
    var pc_argv: std.ArrayList([]const u8) = .empty;
    pc_argv.append(alloc, "pkg-config") catch @panic("OOM");
    pc_argv.append(alloc, "--libs-only-L") catch @panic("OOM");
    for (pc_packages) |pkg| pc_argv.append(alloc, pkg) catch @panic("OOM");
    switch (b.runFallible(pc_argv.items, .{ .stderr_behavior = .ignore })) {
        .success => |out| {
            var toks = std.mem.tokenizeAny(u8, out, " \t\r\n");
            while (toks.next()) |tok| {
                if (std.mem.startsWith(u8, tok, "-L")) {
                    addUniqueDir(&dirs, alloc, tok[2..]);
                }
            }
            if (dirs.items.len > 0) {
                var result: std.ArrayList(LibDir) = .empty;
                for (dirs.items, 0..) |dir, i| {
                    result.append(alloc, .{
                        .dir = dir,
                        .marker = lib_markers[@min(i, lib_markers.len - 1)],
                    }) catch @panic("OOM");
                }
                return result.toOwnedSlice(alloc) catch @panic("OOM");
            }
        },
        else => {},
    }

    // Fallback for this NixOS dev machine when pkg-config is not on PATH:
    // locate the 64-bit *-dev .pc files in /nix/store directly.
    var result: std.ArrayList(LibDir) = .empty;
    for (pc_files, 0..) |pc_name, idx| {
        const cmd = std.mem.concat(alloc, u8, &.{
            "find /nix/store -maxdepth 5 -name '",
            pc_name,
            "' 2>/dev/null || true",
        }) catch @panic("OOM");
        switch (b.runFallible(&.{ "/bin/sh", "-c", cmd }, .{ .stderr_behavior = .ignore })) {
            .success => |out| {
                var lines = std.mem.tokenizeScalar(u8, out, '\n');
                while (lines.next()) |pc_path| {
                    if (std.mem.find(u8, pc_path, "fhsenv") != null) continue;
                    const dir = parsePcLibDir(io, alloc, pc_path) orelse continue;
                    const marker_path = std.mem.concat(alloc, u8, &.{ dir, "/", lib_markers[idx] }) catch continue;
                    if (!isElf64Shared(io, marker_path)) continue;
                    var duplicate = false;
                    for (result.items) |existing| {
                        if (std.mem.eql(u8, existing.dir, dir)) {
                            duplicate = true;
                            break;
                        }
                    }
                    if (!duplicate) {
                        result.append(alloc, .{ .dir = dir, .marker = lib_markers[idx] }) catch @panic("OOM");
                    }
                    break;
                }
            },
            else => {},
        }
    }
    if (result.items.len == 0) {
        std.debug.print(
            "i3status-zig: missing Pango/Cairo development libraries.\n" ++
                "Install pkg-config + pango + cairo (or run inside `nix develop`).\n",
            .{},
        );
        @panic("missing Pango/Cairo libraries");
    }
    return result.toOwnedSlice(alloc) catch @panic("OOM");
}

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const exe = b.addExecutable(.{
        .name = "i3status-zig",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });

    const lib_dirs = discoverLibDirs(b);
    for (lib_dirs) |entry| {
        exe.root_module.addLibraryPath(.{ .cwd_relative = entry.dir });
        exe.root_module.addRPath(.{ .cwd_relative = entry.dir });
    }
    exe.root_module.linkSystemLibrary("c", .{ .use_pkg_config = .no });
    for (pc_packages) |pkg| {
        exe.root_module.linkSystemLibrary(pkg, .{
            .use_pkg_config = .no,
            .search_strategy = .paths_first,
        });
    }

    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();
    const run_step = b.step("run", "Run i3status-zig");
    run_step.dependOn(&run_cmd.step);

    const exe_tests = b.addTest(.{
        .root_module = exe.root_module,
    });
    const run_exe_tests = b.addRunArtifact(exe_tests);
    const test_step = b.step("test", "Run tests");
    test_step.dependOn(&run_exe_tests.step);
}
