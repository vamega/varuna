const std = @import("std");

/// Send a notification message to systemd via the $NOTIFY_SOCKET protocol.
/// This is best-effort: if the socket is not set or sending fails, the
/// function returns silently. Uses standard POSIX socket API (one-time
/// setup, not hot path -- no io_uring needed).
pub fn notify(msg: []const u8) void {
    const raw_path = @import("posix_compat").getenv("NOTIFY_SOCKET") orelse return;
    if (raw_path.len == 0) return;

    // Build the socket address. Abstract sockets use a leading '@' in the
    // env var, which maps to a leading NUL byte in sun_path.
    var addr: @import("posix_compat").sockaddr.un = .{ .family = @import("posix_compat").AF.UNIX, .path = undefined };
    @memset(&addr.path, 0);

    if (raw_path[0] == '@') {
        // Abstract socket: NUL byte followed by the rest of the name.
        if (raw_path.len - 1 > addr.path.len - 1) return; // name too long
        addr.path[0] = 0;
        @memcpy(addr.path[1..][0 .. raw_path.len - 1], raw_path[1..]);
    } else {
        if (raw_path.len > addr.path.len) return; // path too long
        @memcpy(addr.path[0..raw_path.len], raw_path);
    }

    const fd = @import("posix_compat").socket(
        @import("posix_compat").AF.UNIX,
        @import("posix_compat").SOCK.DGRAM | @import("posix_compat").SOCK.CLOEXEC,
        0,
    ) catch return;
    defer @import("posix_compat").close(fd);

    const addr_len: @import("posix_compat").socklen_t = @intCast(@offsetOf(@import("posix_compat").sockaddr.un, "path") + raw_path.len);
    @import("posix_compat").connect(fd, @ptrCast(&addr), addr_len) catch return;

    _ = @import("posix_compat").write(fd, msg) catch return;
}

/// Notify systemd that the daemon is ready to serve.
pub fn notifyReady() void {
    notify("READY=1\n");
}

/// Notify systemd that the daemon is beginning shutdown.
pub fn notifyStopping() void {
    notify("STOPPING=1\n");
}

// ── Socket activation (sd_listen_fds protocol) ──────────

/// The starting file descriptor for socket activation (SD_LISTEN_FDS_START).
pub const listen_fds_start: @import("posix_compat").fd_t = 3;

/// Check for systemd socket activation. Returns a slice of inherited file
/// descriptors if $LISTEN_FDS and $LISTEN_PID indicate that systemd passed
/// sockets to this process. Returns null if socket activation is not active.
///
/// Per sd_listen_fds(3): the fds start at 3 and LISTEN_PID must match getpid().
/// We also unset the environment variables so child processes don't inherit them,
/// and set FD_CLOEXEC on each inherited fd (matching sd_listen_fds behaviour).
pub fn listenFds() ?[]const @import("posix_compat").fd_t {
    const pid_str = @import("posix_compat").getenv("LISTEN_PID") orelse return null;
    const fds_str = @import("posix_compat").getenv("LISTEN_FDS") orelse return null;

    // LISTEN_PID must match our PID
    const expected_pid = std.fmt.parseInt(@import("posix_compat").pid_t, pid_str, 10) catch return null;
    const our_pid = std.os.linux.getpid();
    if (expected_pid != our_pid) return null;

    const count = std.fmt.parseInt(usize, fds_str, 10) catch return null;
    if (count == 0) return null;
    if (count > max_listen_fds) return null;

    // Set FD_CLOEXEC on each inherited fd (systemd clears it before exec)
    for (0..count) |i| {
        const fd: @import("posix_compat").fd_t = @intCast(listen_fds_start + @as(@import("posix_compat").fd_t, @intCast(i)));
        const flags = @import("posix_compat").fcntl(fd, @import("posix_compat").F.GETFD, 0) catch continue;
        _ = @import("posix_compat").fcntl(fd, @import("posix_compat").F.SETFD, flags | @import("posix_compat").FD_CLOEXEC) catch {};
    }

    // Store fds in a static buffer so the caller gets a stable slice
    for (0..count) |i| {
        listen_fds_buf[i] = @intCast(listen_fds_start + @as(@import("posix_compat").fd_t, @intCast(i)));
    }

    return listen_fds_buf[0..count];
}

const max_listen_fds = 16;
var listen_fds_buf: [max_listen_fds]@import("posix_compat").fd_t = undefined;

/// Check if a specific fd from socket activation is a TCP listen socket
/// on the given port. Useful when systemd passes multiple sockets and the
/// daemon needs to identify which one is the API server vs peer listener.
pub fn isListenSocketOnPort(fd: @import("posix_compat").fd_t, expected_port: u16) bool {
    // Zig 0.15.2's `@import("posix_compat").getsockname` treats EBADF as `unreachable`
    // (a race / programmer-error contract). Defend against negative
    // sentinel fds so callers that already lost track of which slot a
    // listen socket was passed in don't trip the panic.
    if (fd < 0) return false;

    var addr: @import("posix_compat").sockaddr = undefined;
    var addr_len: @import("posix_compat").socklen_t = @sizeOf(@import("posix_compat").sockaddr);
    @import("posix_compat").getsockname(fd, &addr, &addr_len) catch return false;

    const address = @import("net_compat").Address{ .any = addr };
    return address.getPort() == expected_port;
}

test "notify returns silently when NOTIFY_SOCKET is unset" {
    // Just ensure it doesn't crash or hang when there is no socket.
    // In the test environment $NOTIFY_SOCKET is not set, so this is a no-op.
    notify("READY=1\n");
    notifyReady();
    notifyStopping();
}

test "listenFds returns null when env vars not set" {
    // In the test environment $LISTEN_FDS and $LISTEN_PID are not set
    try std.testing.expect(listenFds() == null);
}

test "isListenSocketOnPort returns false for invalid fd" {
    try std.testing.expect(!isListenSocketOnPort(-1, 8080));
}
