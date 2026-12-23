//! Drives an `ApiServer` from the test's own thread. Waiting on the client
//! socket, rather than for a fixed time, keeps these tests fast when the
//! machine is idle and correct when it is busy.

const std = @import("std");
const thread = @import("thread_compat");
const posix = @import("posix_compat");
const varuna = @import("varuna");
const ApiServer = varuna.rpc.server.ApiServer;

/// Let the server absorb loopback events that the client cannot observe, such
/// as an accept or a close. Do not assert on the outcome; wait for it instead.
pub fn settle(server: *ApiServer) void {
    for (0..5) |_| {
        _ = server.poll() catch return;
        thread.sleep(std.time.ns_per_ms);
    }
}

/// Run the server until `fd` has data or EOF. Fails after about five seconds.
pub fn untilReadable(server: *ApiServer, fd: posix.fd_t) !void {
    for (0..5000) |_| {
        _ = try server.poll();
        var fds = [_]std.posix.pollfd{.{ .fd = fd, .events = std.posix.POLL.IN, .revents = 0 }};
        if (try std.posix.poll(&fds, 1) > 0) return;
    }
    return error.TestTimedOut;
}
