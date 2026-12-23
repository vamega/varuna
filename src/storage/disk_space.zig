//! How much a file system has free, and how much of it a file would take.
const std = @import("std");
const builtin = @import("builtin");
const linux = std.os.linux;

/// Free bytes at a path. The directory may not exist yet, so its nearest existing parent counts.
pub fn available(path: []const u8) ?u64 {
    if (comptime @import("posix_compat").sim) |s| return s.freeSpace();
    if (builtin.os.tag != .linux or @sizeOf(usize) != 8) return null;
    // struct statfs of the 64-bit kernel ABI.
    const Statfs = extern struct {
        type: isize,
        bsize: isize,
        blocks: u64,
        bfree: u64,
        bavail: u64,
        rest: [10]u64,
    };
    // The kernel writes all of it, so a struct that is too small breaks the stack.
    comptime std.debug.assert(@sizeOf(Statfs) == 120);
    var dir = path;
    while (dir.len > 0) {
        const dir_z = std.posix.toPosixPath(dir) catch return null;
        var info: Statfs = undefined;
        const rc = linux.syscall2(.statfs, @intFromPtr(&dir_z), @intFromPtr(&info));
        switch (linux.errno(rc)) {
            .SUCCESS => return info.bavail * @as(u64, @intCast(info.bsize)),
            .NOENT => dir = std.fs.path.dirname(dir) orelse return null,
            else => return null,
        }
    }
    return null;
}

pub const Missing = struct {
    device: u64,
    bytes: u64,
};

/// What `fallocate` would still have to take to give the file `length` bytes.
/// Null where that is not known.
pub fn missing(fd: std.posix.fd_t, length: u64) ?Missing {
    if (builtin.os.tag != .linux) return null;
    var info: linux.Statx = undefined;
    const rc = linux.statx(fd, "", linux.AT.EMPTY_PATH, linux.STATX.BASIC_STATS, &info);
    if (linux.errno(rc) != .SUCCESS) return null;
    var present = @min(info.size, info.blocks *| 512);
    // Compressed files use fewer blocks than their size, and have no holes.
    if (present < @min(info.size, length)) {
        const seek_hole = 4;
        const hole = linux.lseek(fd, 0, seek_hole);
        if (linux.errno(hole) == .SUCCESS and hole >= info.size) present = info.size;
    }
    return .{
        .device = @as(u64, info.dev_major) << 32 | info.dev_minor,
        .bytes = length -| present,
    };
}

test "a directory that does not exist yet has the free space of its parent" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const free = available("/").?;
    try std.testing.expect(free > 0);
    try std.testing.expect(available("/no such directory/at all") != null);
    try std.testing.expectEqual(null, available(""));
}
