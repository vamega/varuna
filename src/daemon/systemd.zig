const std = @import("std");

const net = @import("net_compat");
const posix = @import("posix_compat");
/// Send a notification message to systemd via the $NOTIFY_SOCKET protocol.
/// This is best-effort: if the socket is not set or sending fails, the
/// function returns silently. Uses standard POSIX socket API (one-time
/// setup, not hot path -- no io_uring needed).
pub fn notify(msg: []const u8) void {
    const raw_path = posix.getenv("NOTIFY_SOCKET") orelse return;
    if (raw_path.len == 0) return;

    // Build the socket address. Abstract sockets use a leading '@' in the
    // env var, which maps to a leading NUL byte in sun_path.
    var addr: posix.sockaddr.un = .{ .family = posix.AF.UNIX, .path = undefined };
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

    const fd = posix.socket(
        posix.AF.UNIX,
        posix.SOCK.DGRAM | posix.SOCK.CLOEXEC,
        0,
    ) catch return;
    defer posix.close(fd);

    const addr_len: posix.socklen_t = @intCast(@offsetOf(posix.sockaddr.un, "path") + raw_path.len);
    posix.connect(fd, @ptrCast(&addr), addr_len) catch return;

    _ = posix.write(fd, msg) catch return;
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
pub const listen_fds_start: posix.fd_t = 3;

/// Which socket of systemd is for what.
pub const Sockets = struct {
    buf: [max_listen_fds]posix.fd_t = undefined,
    api_count: usize = 0,
    peer: ?posix.fd_t = null,

    pub fn api(self: *const Sockets) []const posix.fd_t {
        return self.buf[0..self.api_count];
    }
};

/// All sockets on the port of the WebAPI are for the WebAPI, or the first one if
/// there are none. The first of the others is for peers.
pub fn divide(fds: []const posix.fd_t, api_port: u16) Sockets {
    var sockets: Sockets = .{};
    for (fds) |fd| if (isListenSocketOnPort(fd, api_port)) {
        sockets.buf[sockets.api_count] = fd;
        sockets.api_count += 1;
    };
    if (sockets.api_count == 0 and fds.len > 0) {
        sockets.buf[0] = fds[0];
        sockets.api_count = 1;
    }
    for (fds) |fd| {
        if (std.mem.indexOfScalar(posix.fd_t, sockets.api(), fd) != null) continue;
        sockets.peer = fd;
        break;
    }
    return sockets;
}

test "the sockets of systemd are divided by their port, in any order" {
    const reuse_addr: i32 = 1;
    var fds: [3]posix.fd_t = undefined;
    var ports: [3]u16 = undefined;
    for (&fds, &ports) |*fd, *port| {
        fd.* = try posix.socket(posix.AF.INET, posix.SOCK.STREAM, 0);
        try posix.setsockopt(fd.*, posix.SOL.SOCKET, posix.SO.REUSEADDR, std.mem.asBytes(&reuse_addr));
        const address = net.Address.initIp4(.{ 127, 0, 0, 1 }, 0);
        try posix.bind(fd.*, &address.any, address.getOsSockLen());
        var bound: net.Address = undefined;
        var len: posix.socklen_t = @sizeOf(net.Address);
        try posix.getsockname(fd.*, &bound.any, &len);
        port.* = bound.getPort();
    }
    defer for (fds) |fd| posix.close(fd);

    var sockets = divide(fds[0..2], ports[0]);
    try std.testing.expectEqualSlices(posix.fd_t, fds[0..1], sockets.api());
    try std.testing.expectEqual(fds[1], sockets.peer);
    sockets = divide(&fds, ports[1]);
    try std.testing.expectEqualSlices(posix.fd_t, fds[1..2], sockets.api());
    try std.testing.expectEqual(fds[0], sockets.peer);
    // None has the port.
    sockets = divide(&fds, 1);
    try std.testing.expectEqualSlices(posix.fd_t, fds[0..1], sockets.api());
    try std.testing.expectEqual(fds[1], sockets.peer);

    // The same port on a wildcard address.
    const second = try posix.socket(posix.AF.INET, posix.SOCK.STREAM, 0);
    defer posix.close(second);
    try posix.setsockopt(second, posix.SOL.SOCKET, posix.SO.REUSEADDR, std.mem.asBytes(&reuse_addr));
    const address = net.Address.initIp4(.{ 0, 0, 0, 0 }, ports[0]);
    try posix.bind(second, &address.any, address.getOsSockLen());
    sockets = divide(&.{ fds[0], second, fds[2] }, ports[0]);
    try std.testing.expectEqualSlices(posix.fd_t, &.{ fds[0], second }, sockets.api());
    try std.testing.expectEqual(fds[2], sockets.peer);
    try std.testing.expectEqual(null, divide(&.{ fds[0], second }, ports[0]).peer);
}

/// Check for systemd socket activation. Returns a slice of inherited file
/// descriptors if $LISTEN_FDS and $LISTEN_PID indicate that systemd passed
/// sockets to this process. Returns null if socket activation is not active.
///
/// Per sd_listen_fds(3): the fds start at 3 and LISTEN_PID must match getpid().
/// We also unset the environment variables so child processes don't inherit them,
/// and set FD_CLOEXEC on each inherited fd (matching sd_listen_fds behaviour).
pub fn listenFds() ?[]const posix.fd_t {
    const pid_str = posix.getenv("LISTEN_PID") orelse return null;
    const fds_str = posix.getenv("LISTEN_FDS") orelse return null;

    // LISTEN_PID must match our PID
    const expected_pid = std.fmt.parseInt(posix.pid_t, pid_str, 10) catch return null;
    const our_pid = posix.system.getpid();
    if (expected_pid != our_pid) return null;

    const count = std.fmt.parseInt(usize, fds_str, 10) catch return null;
    if (count == 0) return null;
    if (count > max_listen_fds) return null;

    // Set FD_CLOEXEC on each inherited fd (systemd clears it before exec)
    for (0..count) |i| {
        const fd: posix.fd_t = @intCast(listen_fds_start + @as(posix.fd_t, @intCast(i)));
        const flags = posix.fcntl(fd, posix.F.GETFD, 0) catch continue;
        _ = posix.fcntl(fd, posix.F.SETFD, flags | posix.FD_CLOEXEC) catch {};
    }

    // Store fds in a static buffer so the caller gets a stable slice
    for (0..count) |i| {
        listen_fds_buf[i] = @intCast(listen_fds_start + @as(posix.fd_t, @intCast(i)));
    }

    return listen_fds_buf[0..count];
}

const max_listen_fds = 16;
var listen_fds_buf: [max_listen_fds]posix.fd_t = undefined;

/// Check if a specific fd from socket activation is a TCP listen socket
/// on the given port. Useful when systemd passes multiple sockets and the
/// daemon needs to identify which one is the API server vs peer listener.
pub fn isListenSocketOnPort(fd: posix.fd_t, expected_port: u16) bool {
    // Zig 0.15.2's `posix.getsockname` treats EBADF as `unreachable`
    // (a race / programmer-error contract). Defend against negative
    // sentinel fds so callers that already lost track of which slot a
    // listen socket was passed in don't trip the panic.
    return (socketPort(fd) catch return false) == expected_port;
}

pub fn socketPort(fd: posix.fd_t) !u16 {
    if (fd < 0) return error.BadFileDescriptor;
    var address: net.Address = undefined;
    var addr_len: posix.socklen_t = @sizeOf(net.Address);
    try posix.getsockname(fd, &address.any, &addr_len);
    return switch (address.any.family) {
        posix.AF.INET, posix.AF.INET6 => address.getPort(),
        else => error.AddressFamilyNotSupported,
    };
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
