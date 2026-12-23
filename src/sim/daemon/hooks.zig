//! What `src/runtime/` calls instead of the operating system when the root
//! file declares `varuna_sim` (see `posix_compat.sim`).

const std = @import("std");
const posix = @import("posix_compat");
const World = @import("world.zig");
const daemon = @import("daemon.zig");
const Disk = @import("disk.zig").Disk;

pub const Hooks = struct {
    pub const Worker = daemon.Worker;

    pub fn nowNs() u64 {
        return World.world.now;
    }

    pub fn sleep(ns: u64) void {
        World.world.pass(ns);
    }

    pub fn closeFile(fd: posix.fd_t) bool {
        return World.world.closeFd(fd);
    }

    pub fn pread(fd: posix.fd_t, buf: []u8, offset: u64) !usize {
        return Disk.readAt(fd, buf, offset);
    }

    pub fn createFile(path: []const u8, options: std.Io.Dir.CreateFileOptions) !posix.fd_t {
        return World.world.task.?.host.disk.?.openFile(path, options.truncate, options.exclusive);
    }

    pub fn makePath(path: []const u8) !void {
        return World.world.task.?.host.disk.?.makePath(path);
    }

    /// Not that of the machine: a seed has to give the same run everywhere.
    pub fn freeSpace() u64 {
        return 1 << 40;
    }

    pub fn randomBytes(buf: []u8) void {
        World.world.rng().bytes(buf);
    }

    pub fn lock(mutex: anytype) void {
        // Real threads must not wait here, because then no other one runs.
        // A deadlock shows as a thread that is blocked too long.
        while (!mutex.inner.tryLock()) World.world.pass(20 * World.us);
    }
};
