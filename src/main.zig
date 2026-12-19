//! zingthingtray — minimal Syncthing status icon for the system tray.
//!
//! Targets the org.kde.StatusNotifierItem protocol over D-Bus (what swaybar,
//! waybar and most modern trays speak) and talks to Syncthing's REST API.

const std = @import("std");
const Io = std.Io;

pub const version = "0.0.1";

pub fn main(init: std.process.Init) !void {
    var stdout_buffer: [512]u8 = undefined;
    var file_writer: Io.File.Writer = .initStreaming(.stdout(), init.io, &stdout_buffer);
    const stdout = &file_writer.interface;
    try stdout.print("zingthingtray {s}\n", .{version});
    try stdout.flush();
}

test "version string is semver" {
    var it = std.mem.splitScalar(u8, version, '.');
    var n: usize = 0;
    while (it.next()) |_| n += 1;
    try std.testing.expectEqual(@as(usize, 3), n);
}
