const std = @import("std");
const builtin = @import("builtin");
const posix = @import("posix_compat");
const linux = std.os.linux;

var shutdown_requested = std.atomic.Value(bool).init(false);

/// Without signalfd, the signal handler writes to this descriptor instead.
var handler_fd = std.atomic.Value(posix.fd_t).init(-1);

pub fn isShutdownRequested() bool {
    return shutdown_requested.load(.acquire);
}

/// Set the shutdown flag programmatically (e.g., from signalfd dispatch).
pub fn requestShutdown() void {
    shutdown_requested.store(true, .release);
}

/// Install traditional signal handlers as a fallback (e.g., for CLI tools
/// or if signalfd is not used). For the daemon event loop, prefer
/// createSignalFd() + io_uring POLL_ADD instead.
pub fn installHandlers() void {
    setDisposition(handleSignal);
}

/// Blocks SIGINT and SIGTERM on the calling thread and on every thread that it
/// starts from now on. Call it before the daemon starts any thread: the kernel
/// gives a signal to any thread that does not block it, and then `createSignalFd`
/// never sees it.
pub fn blockSignals() void {
    if (comptime builtin.os.tag != .linux) return;
    changeMask(posix.SIG.BLOCK);
}

/// Lets the handlers of `installHandlers` run on the calling thread again.
pub fn unblockSignals() void {
    if (comptime builtin.os.tag != .linux) return;
    changeMask(posix.SIG.UNBLOCK);
}

fn changeMask(how: u32) void {
    var mask = posix.sigemptyset();
    std.posix.sigaddset(&mask, posix.SIG.INT);
    std.posix.sigaddset(&mask, posix.SIG.TERM);
    std.posix.sigprocmask(how, &mask, null);
}

/// Create a signalfd for SIGINT and SIGTERM, and block those signals on
/// the calling thread so they are delivered to the signalfd instead of
/// invoking the default handler. Returns the signalfd file descriptor.
///
/// The caller should register this fd with io_uring POLL_ADD. When a
/// signal arrives, the poll CQE fires, and the caller takes the signal with
/// `consume`. Call `releaseSignalFd` before closing the descriptor.
///
/// Other systems have no signalfd. There, the descriptor becomes readable
/// because the signal handler writes to it.
pub fn createSignalFd() !posix.fd_t {
    if (comptime builtin.os.tag != .linux) {
        const fd = try posix.eventfd(0, linux.EFD.NONBLOCK | linux.EFD.CLOEXEC);
        handler_fd.store(fd, .release);
        installHandlers();
        return fd;
    }

    var mask = linux.sigemptyset();
    linux.sigaddset(&mask, posix.SIG.INT);
    linux.sigaddset(&mask, posix.SIG.TERM);

    // Block SIGINT/SIGTERM on this thread so they go to the signalfd
    const rc = linux.sigprocmask(linux.SIG.BLOCK, &mask, null);
    if (rc != 0) return error.SigprocmaskFailed;

    const fd_rc = linux.signalfd(-1, &mask, linux.SFD.CLOEXEC | linux.SFD.NONBLOCK);
    const e = posix.errno(fd_rc);
    if (e != .SUCCESS) return posix.unexpectedErrno(e);
    return @intCast(fd_rc);
}

/// Takes one signal from the descriptor. Until then it stays readable, and a
/// new poll would report the same signal again.
pub fn consume(fd: posix.fd_t) void {
    var info: [@sizeOf(linux.signalfd_siginfo)]u8 = undefined;
    _ = posix.read(fd, &info) catch {};
}

/// Call before closing the descriptor, so that the handler cannot write to an
/// unrelated file that reuses its number.
pub fn releaseSignalFd() void {
    handler_fd.store(-1, .release);
}

/// Undoes `createSignalFd` and `installHandlers`, and forgets past signals.
pub fn uninstallForTest() void {
    // Ignoring a signal drops it if it is pending.
    setDisposition(posix.SIG.IGN);
    var mask = posix.sigemptyset();
    std.posix.sigaddset(&mask, posix.SIG.INT);
    std.posix.sigaddset(&mask, posix.SIG.TERM);
    std.posix.sigprocmask(posix.SIG.UNBLOCK, &mask, null);
    setDisposition(posix.SIG.DFL);
    shutdown_requested.store(false, .release);
}

fn setDisposition(handler: ?posix.Sigaction.handler_fn) void {
    const action = posix.Sigaction{
        .handler = .{ .handler = handler },
        .mask = posix.sigemptyset(),
        .flags = 0,
    };
    posix.sigaction(posix.SIG.INT, &action, null);
    posix.sigaction(posix.SIG.TERM, &action, null);
}

fn handleSignal(sig: posix.SIG) callconv(.c) void {
    _ = sig;
    const fd = handler_fd.load(.acquire);
    if (fd >= 0) {
        const one: u64 = 1;
        if (posix.write(fd, std.mem.asBytes(&one))) |_| return else |_| {}
    }
    shutdown_requested.store(true, .release);
}
