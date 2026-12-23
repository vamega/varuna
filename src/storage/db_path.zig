//! Where the databases of the daemon are.

const std = @import("std");
const fs = @import("fs_compat");

/// The path of `filename` in the data directory of the user, `home`. Creates the
/// directory with all its parents: a new account may not have `.local` yet.
pub fn default(buf: []u8, home: ?[]const u8, filename: []const u8) ![:0]const u8 {
    const root = home orelse return error.HomeNotSet;
    if (!fs.path.isAbsolute(root)) return error.HomeNotAbsolute;
    const path = try std.fmt.bufPrintSentinel(buf, "{s}/.local/share/varuna/{s}", .{ root, filename }, 0);
    try fs.cwd().makePath(fs.path.dirname(path).?);
    return path;
}

test "the data directory is created with all its parents" {
    var tmp = fs.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realpathAlloc(std.testing.allocator, ".");
    defer std.testing.allocator.free(home);
    var buf: [1024]u8 = undefined;
    for (0..2) |_| {
        const path = try default(&buf, home, "resume.db");
        try std.testing.expect(std.mem.endsWith(u8, path, "/.local/share/varuna/resume.db"));
        try tmp.dir.access(".local/share/varuna", .{});
    }
    try std.testing.expectError(error.HomeNotSet, default(&buf, null, "resume.db"));
    try tmp.dir.writeFile(.{ .sub_path = "file", .data = "" });
    var home_buf: [1024]u8 = undefined;
    const blocked = try std.fmt.bufPrint(&home_buf, "{s}/file", .{home});
    if (default(&buf, blocked, "resume.db")) |_| return error.TestUnexpectedResult else |_| {}
}
