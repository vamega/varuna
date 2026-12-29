//! How much a file system has free, and how much of it a file would take.
const std = @import("std");
const builtin = @import("builtin");
const linux = std.os.linux;
const system_c = @import("system_c");
const disk_failure = @import("../io/disk_failure.zig");

/// Linux filesystem magic numbers used to classify a data file's backing store.
pub const FUSE_SUPER_MAGIC: u64 = 0x65735546;
pub const BCACHEFS_SUPER_MAGIC: u64 = 0xca451a4e;
pub const BTRFS_SUPER_MAGIC: u64 = 0x9123683e;
pub const ZFS_SUPER_MAGIC: u64 = 0x2fc12fc1;
pub const EXT4_SUPER_MAGIC: u64 = 0xef53;

/// Multi-device logical pools, where one hung backing device may not affect
/// every file surfaced by the mounted filesystem.
pub fn isMultiDeviceFsType(f_type: u64) bool {
    return f_type == BCACHEFS_SUPER_MAGIC or
        f_type == BTRFS_SUPER_MAGIC or
        f_type == ZFS_SUPER_MAGIC;
}

/// Extract the absolute path from a raw `user.mergerfs.fullpath` xattr value.
/// Allows at most one trailing NUL and rejects empty, non-absolute, or
/// embedded-NUL values.
pub fn parseFgetxattrPath(raw: []const u8) ?[]const u8 {
    const path = if (raw.len > 0 and raw[raw.len - 1] == 0) raw[0 .. raw.len - 1] else raw;
    if (path.len == 0 or path[0] != '/') return null;
    if (std.mem.indexOfScalar(u8, path, 0) != null) return null;
    return path;
}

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

/// Rich storage topology of an open file. Startup-only: probes filesystem
/// type and mergerfs branch metadata once while the file is open. Null where
/// the device is not known, or for the simulated kernel whose descriptors
/// are not real host files. When `confined` is true, the mergerfs branch path
/// is never resolved outside the allowed roots; a FUSE mount stays a
/// conservative multi-device pool.
pub fn storageDeviceOf(fd: std.posix.fd_t, confined: bool) ?disk_failure.StorageDevice {
    if (comptime @import("posix_compat").sim != null) return null;
    const file = fileInfo(fd) orelse return null;
    if (builtin.os.tag == .linux) {
        return linuxStorageDevice(fd, file.device, confined);
    } else {
        return disk_failure.StorageDevice.single(file.device);
    }
}

fn fsTypeValue(raw: anytype) u64 {
    const U = @Int(.unsigned, @bitSizeOf(@TypeOf(raw)));
    return @as(u64, @as(U, @bitCast(raw)));
}

const BackingBranch = struct {
    device: u64,
    fs_type: ?u64,
};

fn linuxStorageDevice(fd: std.posix.fd_t, mount_device: u64, confined: bool) disk_failure.StorageDevice {
    var info: FileSystem = undefined;
    if (linux.errno(linux.syscall2(.fstatfs, @intCast(fd), @intFromPtr(&info))) != .SUCCESS)
        return disk_failure.StorageDevice.single(mount_device);
    const f_type = fsTypeValue(info.f_type);
    if (f_type == FUSE_SUPER_MAGIC) {
        if (!confined) {
            if (mergerfsBranch(fd)) |branch| {
                return .{
                    .backing = branch.device,
                    .mount = mount_device,
                    .multi_device_pool = if (branch.fs_type) |backing_fs| isMultiDeviceFsType(backing_fs) else false,
                };
            }
        }
        // An unresolved FUSE union mount: one hung branch may not affect every file.
        return .{ .backing = mount_device, .mount = mount_device, .multi_device_pool = true };
    }
    if (isMultiDeviceFsType(f_type))
        return .{ .backing = mount_device, .mount = mount_device, .multi_device_pool = true };
    return disk_failure.StorageDevice.single(mount_device);
}

fn mergerfsBranch(fd: std.posix.fd_t) ?BackingBranch {
    var buf: [4096]u8 = undefined;
    const rc = linux.fgetxattr(fd, "user.mergerfs.fullpath", &buf, buf.len);
    if (linux.errno(rc) != .SUCCESS) return null;
    const len = rc;
    if (len == 0 or len >= buf.len) return null;
    const raw = parseFgetxattrPath(buf[0..len]) orelse return null;
    if (raw.len >= buf.len) return null;
    buf[raw.len] = 0;
    const path_z: [*:0]const u8 = @ptrCast(&buf);

    var backing_info: linux.Statx = undefined;
    const stat_rc = linux.statx(std.posix.AT.FDCWD, path_z, linux.AT.SYMLINK_NOFOLLOW, linux.STATX.BASIC_STATS, &backing_info);
    if (linux.errno(stat_rc) != .SUCCESS) return null;
    // Never let a symlink branch redirect the follow-up statfs elsewhere.
    if (!backing_info.mask.TYPE or (backing_info.mode & linux.S.IFMT) == linux.S.IFLNK) return null;
    const device = @as(u64, backing_info.dev_major) << 32 | backing_info.dev_minor;

    var fs_info: FileSystem = undefined;
    const fs_type: ?u64 = if (linux.errno(linux.syscall2(.statfs, @intFromPtr(path_z), @intFromPtr(&fs_info))) == .SUCCESS)
        fsTypeValue(fs_info.f_type)
    else
        null;
    return .{ .device = device, .fs_type = fs_type };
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

test "filesystem magic classifies multi-device pools" {
    try std.testing.expect(isMultiDeviceFsType(BCACHEFS_SUPER_MAGIC));
    try std.testing.expect(isMultiDeviceFsType(BTRFS_SUPER_MAGIC));
    try std.testing.expect(isMultiDeviceFsType(ZFS_SUPER_MAGIC));
    try std.testing.expect(!isMultiDeviceFsType(FUSE_SUPER_MAGIC));
    try std.testing.expect(!isMultiDeviceFsType(EXT4_SUPER_MAGIC));
    try std.testing.expect(!isMultiDeviceFsType(0x01021994)); // tmpfs
}

test "mergerfs fullpath xattr parsing accepts only clean absolute paths" {
    try std.testing.expectEqualStrings("/branches/disk1/file.bin", parseFgetxattrPath("/branches/disk1/file.bin").?);
    try std.testing.expectEqualStrings("/branches/disk1/file.bin", parseFgetxattrPath("/branches/disk1/file.bin\x00").?);
    try std.testing.expectEqual(null, parseFgetxattrPath("/branches/disk2/file.bin\x00trailing"));
    try std.testing.expectEqual(null, parseFgetxattrPath("/branches/disk1/file.bin\x00\x00"));
    try std.testing.expectEqual(null, parseFgetxattrPath(""));
    try std.testing.expectEqual(null, parseFgetxattrPath("\x00/branches/disk1/file.bin"));
    try std.testing.expectEqual(null, parseFgetxattrPath("relative/path"));
}
