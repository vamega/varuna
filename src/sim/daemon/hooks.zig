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

    pub fn workerDelay() u64 {
        return daemon.Worker.startDelay();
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

    fn disk() *Disk {
        return World.world.task.?.host.disk.?;
    }

    pub fn deleteFile(path: []const u8) !void {
        return disk().deleteFile(path);
    }

    pub fn access(path: []const u8) !void {
        _ = try disk().stat(path);
    }

    pub fn statFile(path: []const u8) !std.Io.Dir.Stat {
        return disk().stat(path);
    }

    pub fn isEmptyDir(path: []const u8) !bool {
        return disk().isEmptyDir(path);
    }

    pub fn waitForSignal(condition: anytype, mutex: anytype, timeout_ns: ?u64) bool {
        const w = World.world;
        mutex.unlock();
        defer mutex.lock();
        return w.waitForSignal(@intFromPtr(condition), if (timeout_ns) |ns| w.now +| ns else std.math.maxInt(u64));
    }

    pub fn signal(condition: anytype, max: usize) void {
        World.world.signal(@intFromPtr(condition), max);
    }

    /// Not that of the machine: a seed has to give the same run everywhere.
    pub fn freeSpace() u64 {
        return disk().free();
    }

    /// The `/etc/resolv.conf` of every host, with one to three name servers.
    pub fn resolvConf() []const u8 {
        const all = "nameserver 10.0.7.1\nnameserver 10.0.7.2\nnameserver 10.0.7.3\n";
        return all[0 .. all.len / 3 * (1 + World.world.seed % 3)];
    }

    /// The daemon must see nothing of the machine that the simulator runs on,
    /// or a seed gives another run on another machine.
    pub fn refuseRealPath(path: []const u8) void {
        World.world.fail("real-path", "the daemon opens {s} of the real machine", .{path});
    }

    pub fn dropCleanPages(fd: posix.fd_t) void {
        Disk.dropCleanPages(fd);
    }

    pub fn bootNumber() u32 {
        return disk().power_cuts;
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
