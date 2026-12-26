//! Compatibility facade for the subset of Zig 0.15 `std.posix` that Varuna
//! still uses in tests, tooling, and fallback backends.

const std = @import("std");
const builtin = @import("builtin");
const linux = std.os.linux;
const is_linux = builtin.os.tag == .linux;
/// Linux system calls, or libc on other systems.
const sys = if (is_linux) linux else std.c;
const mem = std.mem;

pub const system = std.posix.system;
pub const E = std.posix.E;
pub const UnexpectedError = std.posix.UnexpectedError;
pub const errno = std.posix.errno;
pub const toPosixPath = std.posix.toPosixPath;

pub const AF = std.posix.AF;
pub const AT = std.posix.AT;
pub const F = std.posix.F;
pub const FD_CLOEXEC = std.posix.FD_CLOEXEC;
pub const IPPROTO = std.posix.IPPROTO;
pub const MADV = std.posix.MADV;
pub const MAP = std.posix.MAP;
pub const MSF = std.posix.MSF;
pub const MSG = std.posix.MSG;
pub const O = std.posix.O;
pub const POLL = std.posix.POLL;
pub const PROT = std.posix.PROT;
pub const SIG = std.posix.SIG;
pub const SO = std.posix.SO;
pub const SOCK = std.posix.SOCK;
pub const SOL = std.posix.SOL;

/// IPV6_V6ONLY.
pub const ipv6_v6only: u32 = if (is_linux) linux.IPV6.V6ONLY else 27;

/// Only Linux has SO_BINDTODEVICE. Elsewhere this is an option that no system
/// has, so that a configured `bind_device` fails instead of being ignored.
pub const bind_to_device: u32 = if (is_linux) SO.BINDTODEVICE else std.math.maxInt(i32);

pub const Sigaction = std.posix.Sigaction;
pub const addrinfo = std.posix.addrinfo;
pub const blkcnt_t = std.posix.blkcnt_t;
pub const blksize_t = std.posix.blksize_t;
pub const clockid_t = std.posix.clockid_t;
pub const fd_t = std.posix.fd_t;
pub const gid_t = std.posix.gid_t;
pub const iovec = std.posix.iovec;
pub const iovec_const = std.posix.iovec_const;
pub const mode_t = std.posix.mode_t;
// Linux submits these directly to the kernel, whose length fields differ
// from the libc structs under musl. Darwin submits through libc.
pub const msghdr = if (is_linux) linux.msghdr else std.posix.msghdr;
pub const msghdr_const = if (is_linux) linux.msghdr_const else std.posix.msghdr_const;
pub const off_t = std.posix.off_t;
pub const pid_t = std.posix.pid_t;
pub const sa_family_t = std.posix.sa_family_t;
pub const sockaddr = std.posix.sockaddr;
pub const socklen_t = std.posix.socklen_t;
pub const timespec = std.posix.timespec;
pub const timeval = std.posix.timeval;
pub const uid_t = std.posix.uid_t;

pub const Kevent = if (@hasDecl(std.posix, "Kevent")) std.posix.Kevent else void;

pub const read = std.posix.read;
pub const openat = std.posix.openat;
pub const mmap = std.posix.mmap;
pub const munmap = std.posix.munmap;
pub const msync = std.posix.msync;
pub const madvise = std.posix.madvise;
pub const fdatasync = std.posix.fdatasync;
pub const setsockopt = std.posix.setsockopt;
pub const raise = std.posix.raise;
pub const sigaction = std.posix.sigaction;
pub const sigemptyset = std.posix.sigemptyset;
pub const uname = std.posix.uname;

pub const Stat = struct {
    size: i64 = 0,
    blksize: i64 = 0,
    nlink: i64 = 0,
    uid: uid_t = 0,
    gid: gid_t = 0,
    mode: mode_t = 0,
    ino: i64 = 0,
    blocks: i64 = 0,
};

/// Also takes errors from Linux backends, which other systems compile but
/// never run.
pub fn unexpectedErrno(e: anytype) UnexpectedError {
    return if (@TypeOf(e) == E) std.posix.unexpectedErrno(e) else error.Unexpected;
}

fn errnoToError(e: E) anyerror {
    return switch (e) {
        .SUCCESS => unreachable,
        .AGAIN => error.WouldBlock,
        .INPROGRESS => error.WouldBlock,
        .CONNREFUSED => error.ConnectionRefused,
        .CONNRESET => error.ConnectionResetByPeer,
        .CONNABORTED => error.ConnectionAborted,
        .NOTCONN => error.SocketNotConnected,
        .NETUNREACH => error.NetworkUnreachable,
        .HOSTUNREACH => error.HostUnreachable,
        .TIMEDOUT => error.ConnectionTimedOut,
        .PIPE => error.BrokenPipe,
        .DESTADDRREQ => error.DestinationAddressRequired,
        .ADDRINUSE => error.AddressInUse,
        .ADDRNOTAVAIL => error.AddressNotAvailable,
        .AFNOSUPPORT => error.AddressFamilyNotSupported,
        .NOTSOCK => error.NotSocket,
        .BADF => error.BadFileDescriptor,
        .INTR => error.Interrupted,
        .INVAL => error.InvalidArgument,
        .IO => error.InputOutput,
        .NOENT => error.FileNotFound,
        .EXIST => error.PathAlreadyExists,
        .NOTDIR => error.NotDir,
        .ISDIR => error.IsDir,
        .ACCES, .PERM => error.AccessDenied,
        .NOSPC => error.NoSpaceLeft,
        .NOSYS, .OPNOTSUPP => error.OperationNotSupported,
        .MFILE => error.ProcessFdQuotaExceeded,
        .NFILE => error.SystemFdQuotaExceeded,
        .NOMEM, .NOBUFS => error.SystemResources,
        .NODEV => error.NoDevice,
        .XDEV => error.RenameAcrossMountPoints,
        .FBIG => error.FileTooBig,
        .ROFS => error.ReadOnlyFileSystem,
        .DQUOT => error.DiskQuota,
        .NXIO => error.NoDevice,
        .STALE => error.StaleFileHandle,
        else => unexpectedErrno(e),
    };
}

fn sysErrno(rc: anytype) E {
    return if (is_linux) linux.errno(rc) else std.posix.errno(rc);
}

fn check(rc: anytype) anyerror!usize {
    return switch (sysErrno(rc)) {
        .SUCCESS => @intCast(rc),
        else => |err| errnoToError(err),
    };
}

/// The whole-daemon simulator (`src/sim/daemon/`) stands in for the clock,
/// sleeping, threads, randomness and files that the daemon reaches without the
/// IO contract. It takes over when the root source file of the program declares
/// `varuna_sim`; in every other program this is null and costs nothing.
pub const sim: ?type = if (@hasDecl(@import("root"), "varuna_sim")) @import("root").varuna_sim else null;

fn checkVoid(rc: anytype) anyerror!void {
    _ = try check(rc);
}

/// Lets a simulated kernel see a close that does not go through it. Returns
/// true if the descriptor was its own, so that no real one is closed.
pub threadlocal var close_observer: ?*const fn (fd: fd_t) bool = null;

pub fn observeClose(fd: fd_t) bool {
    if (!builtin.is_test) return false;
    const observer = close_observer orelse return false;
    return observer(fd);
}

/// Make later reads of `fd` come from the disk. The kernel keeps pages that
/// still have to be written, so sync first. Only Linux can do this.
pub fn dropCleanPages(fd: fd_t) void {
    if (comptime sim) |s| return s.dropCleanPages(fd);
    if (fd < 0) return;
    if (builtin.is_test and fd < page_drops.len) page_drops[@intCast(fd)].store(true, .release);
    if (builtin.os.tag != .linux) return;
    _ = linux.fadvise(fd, 0, 0, linux.POSIX_FADV.DONTNEED);
}

/// Differs after each reboot. Empty if the system has nothing like it.
pub const BootId = struct {
    buffer: [36]u8 = undefined,
    len: usize = 0,

    pub fn text(self: *const BootId) []const u8 {
        return self.buffer[0..self.len];
    }

    pub fn read() BootId {
        var self: BootId = .{};
        if (comptime sim) |s| {
            self.len = (std.fmt.bufPrint(&self.buffer, "{d}", .{s.bootNumber()}) catch unreachable).len;
            return self;
        }
        if (builtin.os.tag != .linux) return self;
        const fd = std.posix.openat(std.posix.AT.FDCWD, "/proc/sys/kernel/random/boot_id", .{ .CLOEXEC = true }, 0) catch return self;
        defer close(fd);
        self.len = std.posix.read(fd, &self.buffer) catch 0;
        return self;
    }
};

/// The daemon drops pages of real files on a worker thread, while a test keeps
/// their content in `SimIO`.
var page_drops: [if (builtin.is_test) 4096 else 0]std.atomic.Value(bool) = @splat(.init(false));

/// For tests: whether `dropCleanPages` was called for `fd` since the last time.
pub fn takePageDrop(fd: fd_t) bool {
    return page_drops[@intCast(fd)].swap(false, .acq_rel);
}

pub fn close(fd: fd_t) void {
    if (comptime sim) |s| if (s.closeFile(fd)) return;
    if (observeClose(fd)) return;
    switch (sysErrno(sys.close(fd))) {
        .SUCCESS, .BADF => return,
        else => return,
    }
}

pub fn write(fd: fd_t, bytes: []const u8) anyerror!usize {
    if (bytes.len == 0) return 0;
    const max_count = @min(bytes.len, @as(usize, 0x7ffff000));
    return @intCast(try check(sys.write(fd, bytes.ptr, max_count)));
}

pub fn pread(fd: fd_t, buf: []u8, offset: u64) anyerror!usize {
    if (buf.len == 0) return 0;
    if (comptime sim) |s| return s.pread(fd, buf, offset);
    if (offset > std.math.maxInt(i64)) return error.InvalidArgument;
    const max_count = @min(buf.len, @as(usize, 0x7ffff000));
    const rc = sys.pread(fd, buf.ptr, max_count, @intCast(offset));
    return switch (sysErrno(rc)) {
        .SUCCESS => @intCast(rc),
        .BADF => error.NotOpenForReading,
        else => |err| errnoToError(err),
    };
}

pub fn pwrite(fd: fd_t, bytes: []const u8, offset: u64) anyerror!usize {
    if (bytes.len == 0) return 0;
    if (offset > std.math.maxInt(i64)) return error.InvalidArgument;
    const max_count = @min(bytes.len, @as(usize, 0x7ffff000));
    const rc = sys.pwrite(fd, bytes.ptr, max_count, @intCast(offset));
    return switch (sysErrno(rc)) {
        .SUCCESS => @intCast(rc),
        .BADF => error.NotOpenForWriting,
        else => |err| errnoToError(err),
    };
}

pub fn socket(domain: u32, socket_type: u32, protocol: u32) anyerror!fd_t {
    if (is_linux) return @intCast(try check(linux.socket(domain, socket_type, protocol)));

    const fd: fd_t = @intCast(try check(sys.socket(domain, socket_type & ~sock_flags, protocol)));
    errdefer close(fd);
    try setSockFlags(fd, socket_type);
    return fd;
}

/// Zig defines these flags on systems whose `socket` does not accept them.
const sock_flags: u32 = SOCK.NONBLOCK | SOCK.CLOEXEC;

fn setSockFlags(fd: fd_t, flags: u32) anyerror!void {
    if (flags & SOCK.CLOEXEC != 0) _ = try fcntl(fd, F.SETFD, FD_CLOEXEC);
    if (flags & SOCK.NONBLOCK != 0) try setNonblocking(fd);
}

pub fn setNonblocking(fd: fd_t) anyerror!void {
    const nonblock: u32 = @bitCast(O{ .NONBLOCK = true });
    _ = try fcntl(fd, F.SETFL, try fcntl(fd, F.GETFL, 0) | nonblock);
}

pub fn bind(fd: fd_t, addr: *const sockaddr, len: socklen_t) anyerror!void {
    return checkVoid(sys.bind(fd, addr, len));
}

pub fn listen(fd: fd_t, backlog: u32) anyerror!void {
    return checkVoid(sys.listen(fd, backlog));
}

pub fn connect(fd: fd_t, addr: *const anyopaque, len: socklen_t) anyerror!void {
    return checkVoid(sys.connect(fd, @ptrCast(@alignCast(addr)), len));
}

/// Ends both directions. Best effort, for cleanup.
pub fn shutdownBoth(fd: fd_t) void {
    _ = sys.shutdown(fd, 2);
}

pub fn socketpair(domain: u32, socket_type: u32, protocol: u32) anyerror![2]fd_t {
    var fds: [2]fd_t = undefined;
    try checkVoid(sys.socketpair(domain, socket_type, protocol, &fds));
    return fds;
}

pub fn getsockname(fd: fd_t, addr: *sockaddr, len: *socklen_t) anyerror!void {
    return checkVoid(sys.getsockname(fd, addr, len));
}

pub fn accept(fd: fd_t, addr: ?*sockaddr, len: ?*socklen_t, flags: u32) anyerror!fd_t {
    if (is_linux) return @intCast(try check(linux.accept4(fd, addr, len, flags)));

    const accepted: fd_t = @intCast(try check(sys.accept(fd, addr, len)));
    errdefer close(accepted);
    // BSD sockets inherit O_NONBLOCK from the listener; accept4 sockets do not.
    if (flags & SOCK.NONBLOCK == 0) {
        const nonblock: u32 = @bitCast(O{ .NONBLOCK = true });
        _ = try fcntl(accepted, F.SETFL, try fcntl(accepted, F.GETFL, 0) & ~@as(usize, nonblock));
    }
    try setSockFlags(accepted, flags);
    return accepted;
}

pub fn recv(fd: fd_t, buf: []u8, flags: u32) anyerror!usize {
    if (buf.len == 0) return 0;
    return @intCast(try check(sys.recvfrom(fd, buf.ptr, buf.len, flags, null, null)));
}

pub fn send(fd: fd_t, bytes: []const u8, flags: u32) anyerror!usize {
    if (bytes.len == 0) return 0;
    return @intCast(try check(sys.sendto(fd, bytes.ptr, bytes.len, flags, null, 0)));
}

/// From now on a send to a peer that is gone gives `error.BrokenPipe`. The
/// default is that SIGPIPE ends the process. A ring write to a closed pipe
/// can also raise this signal, including when stderr goes to a collector.
pub fn ignoreBrokenPipes() void {
    const action: Sigaction = .{ .handler = .{ .handler = SIG.IGN }, .mask = sigemptyset(), .flags = 0 };
    sigaction(SIG.PIPE, &action, null);
}

pub fn fcntl(fd: fd_t, cmd: i32, arg: usize) anyerror!usize {
    return @intCast(try check(sys.fcntl(fd, cmd, arg)));
}

/// Takes Linux `EFD` flags. A descriptor from this function is only for wakeups:
/// write 8 bytes to make it readable, read 8 bytes to take a wakeup.
pub fn eventfd(count: u32, flags: u32) anyerror!fd_t {
    if (is_linux) return @intCast(try check(linux.eventfd(count, flags)));

    // Elsewhere, a UDP socket connected to itself is the closest single
    // descriptor. Unlike an eventfd, it needs one read per write.
    std.debug.assert(count == 0);
    std.debug.assert(flags == linux.EFD.NONBLOCK | linux.EFD.CLOEXEC);
    const fd = try socket(AF.INET, SOCK.DGRAM | SOCK.NONBLOCK | SOCK.CLOEXEC, 0);
    errdefer close(fd);
    var addr: sockaddr.in = .{ .port = 0, .addr = mem.nativeToBig(u32, 0x7f00_0001) };
    var len: socklen_t = @sizeOf(sockaddr.in);
    try bind(fd, @ptrCast(&addr), len);
    try getsockname(fd, @ptrCast(&addr), &len);
    try connect(fd, @ptrCast(&addr), len);
    return fd;
}

pub fn epoll_create1(flags: u32) anyerror!fd_t {
    return @intCast(try check(linux.epoll_create1(flags)));
}

pub fn epoll_ctl(epfd: fd_t, op: u32, fd: fd_t, event: ?*linux.epoll_event) anyerror!void {
    const rc = linux.epoll_ctl(epfd, op, fd, event);
    return switch (linux.errno(rc)) {
        .SUCCESS => {},
        .EXIST => error.FileDescriptorAlreadyPresentInSet,
        else => |err| errnoToError(err),
    };
}

/// Returns the number of ready events; 0 means the timeout elapsed.
pub fn epoll_wait(epfd: fd_t, events: []linux.epoll_event, timeout_ms: i32) anyerror!usize {
    while (true) {
        const rc = linux.epoll_wait(epfd, events.ptr, @intCast(events.len), timeout_ms);
        return switch (linux.errno(rc)) {
            .SUCCESS => rc,
            .INTR => continue,
            else => |err| errnoToError(err),
        };
    }
}

pub fn pipe() anyerror![2]fd_t {
    var fds: [2]fd_t = undefined;
    try checkVoid(sys.pipe(&fds));
    return fds;
}

pub fn pipe2(flags: O) anyerror![2]fd_t {
    var fds: [2]fd_t = undefined;
    if (is_linux) {
        try checkVoid(linux.pipe2(&fds, flags));
        return fds;
    }
    fds = try pipe();
    errdefer for (fds) |fd| close(fd);
    for (fds) |fd| {
        if (flags.CLOEXEC) _ = try fcntl(fd, F.SETFD, FD_CLOEXEC);
        if (flags.NONBLOCK) try setNonblocking(fd);
    }
    return fds;
}

pub fn fsync(fd: fd_t) anyerror!void {
    return checkVoid(sys.fsync(fd));
}

pub fn ftruncate(fd: fd_t, length: u64) anyerror!void {
    if (length > std.math.maxInt(i64)) return error.FileTooBig;
    return checkVoid(sys.ftruncate(fd, @intCast(length)));
}

pub fn fchdir(fd: fd_t) anyerror!void {
    return checkVoid(sys.fchdir(fd));
}

pub fn seekFromEnd(fd: fd_t, offset: i64) anyerror!void {
    const rc = if (is_linux) linux.lseek(fd, offset, linux.SEEK.END) else std.c.lseek(fd, offset, std.c.SEEK.END);
    return checkVoid(rc);
}

pub fn fchmod(fd: fd_t, mode: mode_t) anyerror!void {
    return checkVoid(sys.fchmod(fd, mode));
}

pub fn fchown(fd: fd_t, owner: uid_t, group: gid_t) anyerror!void {
    return checkVoid(sys.fchown(fd, owner, group));
}

pub fn mkdirat(dirfd: fd_t, path: [:0]const u8, mode: mode_t) anyerror!void {
    return checkVoid(sys.mkdirat(dirfd, path.ptr, mode));
}

pub fn renameat(oldfd: fd_t, oldpath: [:0]const u8, newfd: fd_t, newpath: [:0]const u8) anyerror!void {
    return checkVoid(sys.renameat(oldfd, oldpath.ptr, newfd, newpath.ptr));
}

pub fn renameatFlags(oldfd: fd_t, oldpath: [:0]const u8, newfd: fd_t, newpath: [:0]const u8, flags: u32) anyerror!void {
    if (flags == 0) return renameat(oldfd, oldpath, newfd, newpath);
    if (is_linux) {
        return checkVoid(linux.renameat2(oldfd, oldpath.ptr, newfd, newpath.ptr, @bitCast(flags)));
    }
    if (builtin.os.tag == .macos) {
        const no_replace: u32 = @bitCast(linux.RENAME{ .NOREPLACE = true });
        if (flags == no_replace) return checkVoid(std.c.renameatx_np(oldfd, oldpath.ptr, newfd, newpath.ptr, .{ .EXCL = true }));
    }
    return error.OperationNotSupported;
}

pub fn unlinkat(dirfd: fd_t, path: [:0]const u8, flags: u32) anyerror!void {
    return checkVoid(sys.unlinkat(dirfd, path.ptr, flags));
}

fn statFromStatx(st: linux.Statx) Stat {
    return .{
        .size = @intCast(@min(st.size, @as(u64, @intCast(std.math.maxInt(i64))))),
        .blksize = st.blksize,
        .nlink = st.nlink,
        .uid = st.uid,
        .gid = st.gid,
        .mode = st.mode,
        .ino = @intCast(@min(st.ino, @as(u64, @intCast(std.math.maxInt(i64))))),
        .blocks = @intCast(@min(st.blocks, @as(u64, @intCast(std.math.maxInt(i64))))),
    };
}

fn statFromLibc(st: std.c.Stat) Stat {
    return .{
        .size = @intCast(st.size),
        .blksize = @intCast(st.blksize),
        .nlink = @intCast(st.nlink),
        .uid = st.uid,
        .gid = st.gid,
        .mode = st.mode,
        .ino = @intCast(@min(st.ino, @as(u64, std.math.maxInt(i64)))),
        .blocks = @intCast(st.blocks),
    };
}

pub fn fstat(fd: fd_t) anyerror!Stat {
    if (!is_linux) {
        var st: std.c.Stat = undefined;
        try checkVoid(sys.fstat(fd, &st));
        return statFromLibc(st);
    }
    var st: linux.Statx = undefined;
    try checkVoid(linux.statx(fd, "", linux.AT.EMPTY_PATH, linux.STATX.BASIC_STATS, &st));
    return statFromStatx(st);
}

pub fn fstatatZ(dirfd: fd_t, path: [:0]const u8, flags: u32) anyerror!Stat {
    if (!is_linux) {
        var st: std.c.Stat = undefined;
        try checkVoid(sys.fstatat(dirfd, path.ptr, &st, flags));
        return statFromLibc(st);
    }
    var st: linux.Statx = undefined;
    try checkVoid(linux.statx(dirfd, path.ptr, flags, linux.STATX.BASIC_STATS, &st));
    return statFromStatx(st);
}

pub fn clock_gettime(clk_id: clockid_t) anyerror!timespec {
    if (comptime sim) |s| {
        const ns = s.nowNs();
        return .{ .sec = @intCast(ns / std.time.ns_per_s), .nsec = @intCast(ns % std.time.ns_per_s) };
    }
    var tp: timespec = undefined;
    try checkVoid(sys.clock_gettime(clk_id, &tp));
    return tp;
}

pub fn sched_yield() void {
    _ = sys.sched_yield();
}

pub fn getenv(name: []const u8) ?[]const u8 {
    if (comptime sim != null) return null;
    if (builtin.link_libc) {
        var i: usize = 0;
        while (std.c.environ[i]) |entry_z| : (i += 1) {
            const entry = mem.span(entry_z);
            if (entry.len > name.len and entry[name.len] == '=' and mem.eql(u8, entry[0..name.len], name)) {
                return entry[name.len + 1 ..];
            }
        }
    }
    return null;
}

pub fn getsockoptError(fd: fd_t) anyerror!void {
    var raw: i32 = 0;
    var raw_len: socklen_t = @sizeOf(i32);
    const rc = sys.getsockopt(fd, SOL.SOCKET, SO.ERROR, @ptrCast(&raw), &raw_len);
    try checkVoid(rc);
    if (raw == 0) return;
    return errnoToError(@fromBackingInt(@intCast(raw)));
}

pub fn kqueue() anyerror!fd_t {
    if (Kevent == void) return error.UnsupportedPlatform;
    return @intCast(try check(std.c.kqueue()));
}

pub fn kevent(
    kq: fd_t,
    changes: []const Kevent,
    events: []Kevent,
    timeout: ?*const timespec,
) anyerror!usize {
    if (Kevent == void) return error.UnsupportedPlatform;
    while (true) {
        const rc = std.c.kevent(kq, changes.ptr, @intCast(changes.len), events.ptr, @intCast(events.len), timeout);
        return switch (sysErrno(rc)) {
            .SUCCESS => @intCast(rc),
            .INTR => continue,
            else => |err| errnoToError(err),
        };
    }
}
