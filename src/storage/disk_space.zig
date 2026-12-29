//! How much a file system has free, and how much of it a file would take.
const std = @import("std");
const builtin = @import("builtin");
const linux = std.os.linux;
const system_c = @import("system_c");

/// Never follow a path that may have been redirected since startup.
pub fn availableWithin(roots: @import("path_confinement.zig").Roots, path: []const u8) ?u64 {
    if (roots.entries.len == 0) return available(path);
    const m = roots.match(path) catch return null;
    return availableFd(m.root_fd);
}

/// Free bytes at a path. The directory may not exist yet, so its nearest existing parent counts.
pub fn available(path: []const u8) ?u64 {
    if (comptime @import("posix_compat").sim) |s| return s.freeSpace();
    var dir = path;
    while (dir.len > 0) {
        const dir_z = std.posix.toPosixPath(dir) catch return null;
        var info: FileSystem = undefined;
        switch (read(&dir_z, &info)) {
            .SUCCESS => {
                // Blocks are counted in fragments. Linux leaves that size 0 where it equals the block size.
                const unit = if (info.f_frsize != 0) info.f_frsize else info.f_bsize;
                return @as(u64, @intCast(info.f_bavail)) *| @as(u64, @intCast(unit));
            },
            .NOENT => dir = std.fs.path.dirname(dir) orelse return null,
            else => return null,
        }
    }
    return null;
}

// The system fills in this struct, and would write past one that is too small.
const FileSystem = if (builtin.os.tag == .linux) system_c.struct_statfs else system_c.struct_statvfs;

pub fn availableFd(fd: std.posix.fd_t) ?u64 {
    if (comptime @import("posix_compat").sim) |s| return s.freeSpace();
    var info: FileSystem = undefined;
    if (builtin.os.tag == .linux) {
        if (linux.errno(linux.syscall2(.fstatfs, @intCast(fd), @intFromPtr(&info))) != .SUCCESS) return null;
    } else if (system_c.fstatvfs(fd, &info) != 0) return null;
    const unit = if (info.f_frsize != 0) info.f_frsize else info.f_bsize;
    return @as(u64, @intCast(info.f_bavail)) *| @as(u64, @intCast(unit));
}

fn read(path: [*:0]const u8, info: *FileSystem) std.posix.E {
    if (builtin.os.tag == .linux) return linux.errno(linux.syscall2(.statfs, @intFromPtr(path), @intFromPtr(info)));
    return std.posix.errno(system_c.statvfs(path, info));
}

pub const Missing = struct {
    device: u64,
    bytes: u64,
};

/// What `fallocate` would still have to take to give the file `length` bytes.
/// Null where that is not known.
pub fn missing(fd: std.posix.fd_t, length: u64) ?Missing {
    const file = fileInfo(fd) orelse return null;
    var present = @min(file.size, file.blocks *| 512);
    // Compressed files use fewer blocks than their size, and have no holes.
    if (present < @min(file.size, length)) {
        const seek_hole: c_int = if (builtin.os.tag == .linux) 4 else 3;
        const hole = std.c.lseek(fd, 0, seek_hole);
        if (hole >= 0 and hole >= file.size) present = file.size;
    }
    return .{ .device = file.device, .bytes = length -| present };
}

const FileInfo = struct { device: u64, size: u64, blocks: u64 };

/// Device identity of an open file, encoded like `data_files.Identity.device`.
/// Null where the device is not known, or for the simulated kernel whose
/// descriptors are not real host files.
pub fn deviceOf(fd: std.posix.fd_t) ?u64 {
    if (comptime @import("posix_compat").sim != null) return null;
    const file = fileInfo(fd) orelse return null;
    return file.device;
}

fn fileInfo(fd: std.posix.fd_t) ?FileInfo {
    if (builtin.os.tag == .linux) {
        var info: linux.Statx = undefined;
        const rc = linux.statx(fd, "", linux.AT.EMPTY_PATH, linux.STATX.BASIC_STATS, &info);
        if (linux.errno(rc) != .SUCCESS) return null;
        return .{ .device = @as(u64, info.dev_major) << 32 | info.dev_minor, .size = info.size, .blocks = info.blocks };
    }
    var info: std.c.Stat = undefined;
    if (std.c.fstat(fd, &info) != 0) return null;
    return .{ .device = @as(u32, @bitCast(info.dev)), .size = @intCast(info.size), .blocks = @intCast(info.blocks) };
}

test "a directory that does not exist yet has the free space of its parent" {
    const free = available("/").?;
    try std.testing.expect(free > 0);
    try std.testing.expect(available("/no such directory/at all") != null);
    try std.testing.expectEqual(null, available(""));
}

test "the system writes no more than the struct holds" {
    var buffer: [4096]u8 align(@alignOf(FileSystem)) = @splat(0xa5);
    try std.testing.expectEqual(.SUCCESS, read("/", @ptrCast(&buffer)));
    try std.testing.expect(std.mem.allEqual(u8, buffer[@sizeOf(FileSystem)..], 0xa5));
}
