//! i3status-zig — minimal i3bar status generator for swaybar, in pure Zig.
//!
//! M0 scaffold: prints the version. The i3bar JSON protocol loop, blocks and
//! sway integration arrive in M1–M4; see doc/plan.md and doc/milestones.md.

const std = @import("std");
const Io = std.Io;

pub const version = "0.0.1";

pub fn main(init: std.process.Init) !void {
    var stdout_buffer: [512]u8 = undefined;
    var file_writer: Io.File.Writer = .initStreaming(.stdout(), init.io, &stdout_buffer);
    const stdout = &file_writer.interface;
    try stdout.print("i3status-zig {s}\n", .{version});
    try stdout.flush();
}

test "version string is semver" {
    var it = std.mem.splitScalar(u8, version, '.');
    var n: usize = 0;
    while (it.next()) |_| n += 1;
    try std.testing.expectEqual(@as(usize, 3), n);
}
