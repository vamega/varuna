//! Backend parity test — proves RealIO and SimIO satisfy the same
//! `io_interface` contract by running identical test bodies against both.
//!
//! The test bodies are written generic over the comptime IO type. Each
//! body submits a sequence of operations and asserts the observed
//! callbacks match expectations. If a backend's method signature drifts
//! from the contract, this file fails to compile — making the contract
//! enforceable at the build, not just a doc-comment promise.

const std = @import("std");
const builtin = @import("builtin");
const fs = @import("fs_compat");
const posix = @import("posix_compat");
const linux = std.os.linux;
const net = @import("net_compat");
const thread = @import("thread_compat");
const testing = std.testing;

const varuna = @import("varuna");
const ifc = varuna.io.io_interface;
const SimIO = varuna.io.sim_io.SimIO;
const KqueuePosixIO = varuna.io.kqueue_posix_io.KqueuePosixIO;
const KqueueMmapIO = varuna.io.kqueue_mmap_io.KqueueMmapIO;

const is_linux = builtin.os.tag == .linux;
const RealIO = if (is_linux) varuna.io.real_io.RealIO else void;
/// The backends of this system that wait for readiness.
const ready_backends = if (is_linux)
    .{ varuna.io.epoll_posix_io.EpollPosixIO, varuna.io.epoll_mmap_io.EpollMmapIO }
else
    .{ KqueuePosixIO, KqueueMmapIO };

const BlockingOpPool = varuna.io.posix_file_pool.BlockingOpPool;
const Completion = ifc.Completion;
const Result = ifc.Result;
const CallbackAction = ifc.CallbackAction;

test "Linux errno mapping covers datagram socket send failures" {
    try testing.expect(ifc.linuxErrnoToError(.NOTCONN) == error.SocketNotConnected);
    try testing.expect(ifc.linuxErrnoToError(.DESTADDRREQ) == error.DestinationAddressRequired);
}

// ── Compile-time interface check ──────────────────────────
//
// Forces both backends to expose the same set of submission methods. A
// missing or renamed method fails to compile here, before any test runs.

fn requireBackendMethods(comptime IO: type) void {
    comptime {
        const required = [_][]const u8{
            "init",                    "deinit",
            "tick",                    "closeSocket",
            "flush",                   "waker",
            "recv",                    "send",
            "recvmsg",                 "sendmsg",
            "read",                    "write",
            "fsync",                   "fallocate",
            "truncate",                "close",
            "openat",                  "mkdirat",
            "renameat",                "unlinkat",
            "statx",                   "getdents",
            "open_copy_file_session",  "copy_file_chunk",
            "close_copy_file_session", "fchown",
            "fchmod",                  "socket",
            "connect",                 "accept",
            "bind",                    "listen",
            "setsockopt",              "timeout",
            "poll",                    "cancel",
        };
        for (required) |name| {
            if (!@hasDecl(IO, name)) {
                @compileError(@typeName(IO) ++ " is missing required method: " ++ name);
            }
        }
    }
}

comptime {
    if (is_linux) requireBackendMethods(RealIO);
    requireBackendMethods(SimIO);
    for (ready_backends) |IO| requireBackendMethods(IO);
    requireBackendMethods(KqueuePosixIO);
    requireBackendMethods(KqueueMmapIO);
}

// ── Shared test bodies ────────────────────────────────────

const Counter = struct {
    fires: u32 = 0,
    last_result: ?Result = null,
};

fn counterCallback(
    userdata: ?*anyopaque,
    _: *Completion,
    result: Result,
) CallbackAction {
    const c: *Counter = @ptrCast(@alignCast(userdata.?));
    c.fires += 1;
    c.last_result = result;
    return .disarm;
}

/// Submit a single timeout, drain it, expect exactly one call.
/// Generic over the IO backend.
fn runTimeoutOnce(
    comptime IO: type,
    io: *IO,
    drain_fn: fn (io: *IO) anyerror!void,
) !void {
    var c = Completion{};
    var counter = Counter{};
    try io.timeout(.{ .ns = 1_000_000 }, &c, &counter, counterCallback);
    try drain_fn(io);
    try testing.expectEqual(@as(u32, 1), counter.fires);
    switch (counter.last_result.?) {
        .timeout => |r| try r,
        else => try testing.expect(false),
    }
}

/// Submit a cancel against an unsubmitted target, drain, expect
/// OperationNotFound. Generic over the IO backend.
fn runCancelOfNothing(
    comptime IO: type,
    io: *IO,
    drain_fn: fn (io: *IO) anyerror!void,
) !void {
    var unsubmitted = Completion{};
    var canceller = Completion{};
    var counter = Counter{};
    try io.cancel(.{ .target = &unsubmitted }, &canceller, &counter, counterCallback);
    try drain_fn(io);
    try testing.expectEqual(@as(u32, 1), counter.fires);
    switch (counter.last_result.?) {
        .cancel => |r| try testing.expectError(error.OperationNotFound, r),
        else => try testing.expect(false),
    }
}

fn runDirectoryOpsRoundTrip(
    comptime IO: type,
    io: *IO,
    root_fd: posix.fd_t,
    drain_fn: fn (io: *IO) anyerror!void,
) !void {
    {
        var c = Completion{};
        var counter = Counter{};
        try io.mkdirat(.{ .dir_fd = root_fd, .path = "stage", .mode = 0o755 }, &c, &counter, counterCallback);
        if (counter.fires == 0) try drain_fn(io);
        try testing.expectEqual(@as(u32, 1), counter.fires);
        switch (counter.last_result.?) {
            .mkdirat => |r| try r,
            else => try testing.expect(false),
        }
    }

    {
        var c = Completion{};
        var counter = Counter{};
        try io.openat(
            .{
                .dir_fd = root_fd,
                .path = "stage/file.tmp",
                .flags = .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true },
                .mode = 0o644,
            },
            &c,
            &counter,
            counterCallback,
        );
        if (counter.fires == 0) try drain_fn(io);
        try testing.expectEqual(@as(u32, 1), counter.fires);
        const fd = switch (counter.last_result.?) {
            .openat => |r| try r,
            else => return error.UnexpectedResult,
        };
        var close_c = Completion{};
        var close_counter = Counter{};
        try io.close(.{ .fd = fd }, &close_c, &close_counter, counterCallback);
        if (close_counter.fires == 0) try drain_fn(io);
        try testing.expectEqual(@as(u32, 1), close_counter.fires);
        switch (close_counter.last_result.?) {
            .close => |r| try r,
            else => try testing.expect(false),
        }
    }

    {
        var st: linux.Statx = undefined;
        var c = Completion{};
        var counter = Counter{};
        try io.statx(
            .{
                .dir_fd = root_fd,
                .path = "stage/file.tmp",
                .flags = linux.AT.SYMLINK_NOFOLLOW,
                .mask = .{ .TYPE = true, .SIZE = true },
                .buf = &st,
            },
            &c,
            &counter,
            counterCallback,
        );
        if (counter.fires == 0) try drain_fn(io);
        try testing.expectEqual(@as(u32, 1), counter.fires);
        switch (counter.last_result.?) {
            .statx => |r| try r,
            else => try testing.expect(false),
        }
        try testing.expect(st.mask.TYPE);
        try testing.expect(st.mask.SIZE);
        try testing.expectEqual(@as(u64, 0), st.size);
        try testing.expect((st.mode & linux.S.IFMT) == linux.S.IFREG);
    }

    {
        var c = Completion{};
        var counter = Counter{};
        try io.renameat(
            .{
                .old_dir_fd = root_fd,
                .old_path = "stage/file.tmp",
                .new_dir_fd = root_fd,
                .new_path = "stage/file.dat",
            },
            &c,
            &counter,
            counterCallback,
        );
        if (counter.fires == 0) try drain_fn(io);
        try testing.expectEqual(@as(u32, 1), counter.fires);
        switch (counter.last_result.?) {
            .renameat => |r| try r,
            else => try testing.expect(false),
        }
    }

    {
        var c = Completion{};
        var counter = Counter{};
        try io.openat(
            .{
                .dir_fd = root_fd,
                .path = "stage/file.dat",
                .flags = .{ .ACCMODE = .RDONLY },
                .mode = 0,
            },
            &c,
            &counter,
            counterCallback,
        );
        if (counter.fires == 0) try drain_fn(io);
        try testing.expectEqual(@as(u32, 1), counter.fires);
        const fd = switch (counter.last_result.?) {
            .openat => |r| try r,
            else => return error.UnexpectedResult,
        };
        var close_c = Completion{};
        var close_counter = Counter{};
        try io.close(.{ .fd = fd }, &close_c, &close_counter, counterCallback);
        if (close_counter.fires == 0) try drain_fn(io);
        try testing.expectEqual(@as(u32, 1), close_counter.fires);
        switch (close_counter.last_result.?) {
            .close => |r| try r,
            else => try testing.expect(false),
        }
    }

    {
        var c = Completion{};
        var counter = Counter{};
        try io.openat(
            .{
                .dir_fd = root_fd,
                .path = "stage",
                .flags = .{ .ACCMODE = .RDONLY, .DIRECTORY = true },
                .mode = 0,
            },
            &c,
            &counter,
            counterCallback,
        );
        if (counter.fires == 0) try drain_fn(io);
        try testing.expectEqual(@as(u32, 1), counter.fires);
        const dir_fd = switch (counter.last_result.?) {
            .openat => |r| try r,
            else => return error.UnexpectedResult,
        };

        var dir_buf: [512]u8 align(@alignOf(linux.dirent64)) = undefined;
        var dents = Completion{};
        var dents_counter = Counter{};
        try io.getdents(.{ .fd = dir_fd, .buf = &dir_buf }, &dents, &dents_counter, counterCallback);
        if (dents_counter.fires == 0) try drain_fn(io);
        try testing.expectEqual(@as(u32, 1), dents_counter.fires);
        const bytes = switch (dents_counter.last_result.?) {
            .getdents => |r| try r,
            else => return error.UnexpectedResult,
        };
        try testing.expect(bytes > 0);

        var saw_file = false;
        var offset: usize = 0;
        while (offset < bytes) {
            const entry: *align(1) linux.dirent64 = @ptrCast(&dir_buf[offset]);
            const name = ifc.direntName(entry);
            if (std.mem.eql(u8, name, "file.dat")) {
                saw_file = true;
                try testing.expectEqual(linux.DT.REG, entry.type);
            }
            offset += entry.reclen;
        }
        try testing.expect(saw_file);

        var eof = Completion{};
        var eof_counter = Counter{};
        try io.getdents(.{ .fd = dir_fd, .buf = &dir_buf }, &eof, &eof_counter, counterCallback);
        if (eof_counter.fires == 0) try drain_fn(io);
        try testing.expectEqual(@as(u32, 1), eof_counter.fires);
        const eof_bytes = switch (eof_counter.last_result.?) {
            .getdents => |r| try r,
            else => return error.UnexpectedResult,
        };
        try testing.expectEqual(@as(usize, 0), eof_bytes);

        var close_c = Completion{};
        var close_counter = Counter{};
        try io.close(.{ .fd = dir_fd }, &close_c, &close_counter, counterCallback);
        if (close_counter.fires == 0) try drain_fn(io);
        try testing.expectEqual(@as(u32, 1), close_counter.fires);
        switch (close_counter.last_result.?) {
            .close => |r| try r,
            else => try testing.expect(false),
        }
    }

    {
        var c = Completion{};
        var counter = Counter{};
        try io.unlinkat(.{ .dir_fd = root_fd, .path = "stage/file.dat" }, &c, &counter, counterCallback);
        if (counter.fires == 0) try drain_fn(io);
        try testing.expectEqual(@as(u32, 1), counter.fires);
        switch (counter.last_result.?) {
            .unlinkat => |r| try r,
            else => try testing.expect(false),
        }
    }

    {
        var c = Completion{};
        var counter = Counter{};
        try io.openat(
            .{
                .dir_fd = root_fd,
                .path = "stage/file.dat",
                .flags = .{ .ACCMODE = .RDONLY },
                .mode = 0,
            },
            &c,
            &counter,
            counterCallback,
        );
        if (counter.fires == 0) try drain_fn(io);
        try testing.expectEqual(@as(u32, 1), counter.fires);
        switch (counter.last_result.?) {
            .openat => |r| try testing.expectError(error.FileNotFound, r),
            else => try testing.expect(false),
        }
    }

    {
        var c = Completion{};
        var counter = Counter{};
        try io.unlinkat(
            .{ .dir_fd = root_fd, .path = "stage", .flags = posix.AT.REMOVEDIR },
            &c,
            &counter,
            counterCallback,
        );
        if (counter.fires == 0) try drain_fn(io);
        try testing.expectEqual(@as(u32, 1), counter.fires);
        switch (counter.last_result.?) {
            .unlinkat => |r| try r,
            else => try testing.expect(false),
        }
    }
}

/// `closeSocket` must complete a recv that is waiting on the socket, and the
/// buffer must be the caller's again from then on.
fn runCloseEndsRecv(comptime IO: type, io: *IO, fds: [2]posix.fd_t) !void {
    var buf: [4]u8 = "keep".*;
    var c = Completion{};
    var counter = Counter{};
    try io.recv(.{ .fd = fds[0], .buf = &buf }, &c, &counter, counterCallback);
    try io.tick(0);
    io.closeSocket(fds[0]);
    try expectCanceled(io, &counter);

    var send_c = Completion{};
    var send_counter = Counter{};
    try io.send(.{ .fd = fds[1], .buf = "late", .flags = posix.MSG.NOSIGNAL }, &send_c, &send_counter, counterCallback);
    while (send_counter.fires == 0) try io.tick(1);
    try testing.expect(!std.mem.eql(u8, "late", &buf)); // undefined, but not from the peer
}

fn tickUntil(io: anytype, fires: *const u32, expected: u32) !void {
    for (0..1000) |_| {
        if (fires.* >= expected) break;
        try io.tick(0);
        thread.sleep(std.time.ns_per_ms);
    }
    try testing.expectEqual(expected, fires.*);
}

/// Run the loop for long enough that a stale event or timer would show up.
fn settle(io: anytype) !void {
    for (0..30) |_| {
        try io.tick(0);
        thread.sleep(std.time.ns_per_ms);
    }
}

fn expectCanceled(io: anytype, counter: *Counter) !void {
    try tickUntil(io, &counter.fires, 1);
    switch (counter.last_result.?) {
        inline .recv, .send, .recvmsg, .accept, .poll => |r| try testing.expectError(error.OperationCanceled, r),
        else => return error.TestUnexpectedResult,
    }
}

/// The same for the other operations that wait on a descriptor. An eventfd is
/// included because `shutdown(2)` would not wake it. `tick_first` decides if
/// the backend has handed the operations to the kernel before the close.
fn runCloseEndsWaits(comptime IO: type, io: *IO, tick_first: bool) !void {
    var counters: [5]Counter = @splat(.{});
    var completions: [5]Completion = @splat(.{});

    const listener = try boundSocket(posix.SOCK.STREAM);
    try posix.listen(listener, 1);
    try io.accept(.{ .fd = listener, .multishot = true }, &completions[0], &counters[0], counterCallback);

    const datagram = try boundSocket(posix.SOCK.DGRAM);
    var buf: [16]u8 = undefined;
    var iov = [1]posix.iovec{.{ .base = &buf, .len = buf.len }};
    var msg = std.mem.zeroes(posix.msghdr);
    msg.iov = &iov;
    msg.iovlen = 1;
    try io.recvmsg(.{ .fd = datagram, .msg = &msg }, &completions[1], &counters[1], counterCallback);

    const event = try posix.eventfd(0, linux.EFD.NONBLOCK | linux.EFD.CLOEXEC);
    try io.poll(.{ .fd = event, .events = posix.POLL.IN }, &completions[2], &counters[2], counterCallback);

    // Two sends wait on the same socket.
    const stream = try socketpair();
    defer posix.close(stream[1]);
    while (posix.send(stream[0], &@as([1024]u8, @splat('x')), 0)) |_| {} else |_| {}
    for (completions[3..], counters[3..]) |*c, *counter| {
        try io.send(.{ .fd = stream[0], .buf = &@as([1024]u8, @splat('x')) }, c, counter, counterCallback);
    }

    if (tick_first) try io.tick(0);
    for (&counters) |counter| try testing.expectEqual(@as(u32, 0), counter.fires);
    for ([_]posix.fd_t{ listener, datagram, event, stream[0] }) |fd| io.closeSocket(fd);
    for (&counters) |*counter| try expectCanceled(io, counter);
}

/// Once `cancel` has ended a recv, readiness must not reach its completion.
fn runCancelEndsRecv(comptime IO: type, io: *IO) !void {
    const fds = try socketpair();
    defer for (fds) |fd| posix.close(fd);

    var buf: [4]u8 = "keep".*;
    var c = Completion{};
    var counter = Counter{};
    try io.recv(.{ .fd = fds[0], .buf = &buf }, &c, &counter, counterCallback);
    try io.tick(0);

    var cancel_c = Completion{};
    var cancel_counter = Counter{};
    try io.cancel(.{ .target = &c }, &cancel_c, &cancel_counter, counterCallback);
    try expectCanceled(io, &counter);
    try tickUntil(io, &cancel_counter.fires, 1);

    _ = try posix.send(fds[1], "late", 0);
    try settle(io);
    try testing.expectEqual(@as(u32, 1), counter.fires);
    try testing.expectEqualStrings("keep", &buf);
}

const Listener = struct {
    fd: posix.fd_t,
    addr: net.Address,

    fn init(backlog: u32) !Listener {
        const fd = try boundSocket(posix.SOCK.STREAM);
        try posix.listen(fd, backlog);
        var self = Listener{ .fd = fd, .addr = undefined };
        var len: posix.socklen_t = @sizeOf(net.Address);
        try posix.getsockname(fd, &self.addr.any, &len);
        return self;
    }

    /// Start a connection outside the backend under test.
    fn dial(self: *const Listener) !posix.fd_t {
        const fd = try boundSocket(posix.SOCK.STREAM);
        posix.connect(fd, &self.addr.any, self.addr.getOsSockLen()) catch {};
        return fd;
    }
};

/// A connect that succeeds must not leave its deadline behind.
fn runConnectBeforeDeadline(comptime IO: type, io: *IO) !void {
    const listener = try Listener.init(1);
    defer posix.close(listener.fd);
    const fd = try boundSocket(posix.SOCK.STREAM);
    defer posix.close(fd);

    var c = Completion{};
    var counter = Counter{};
    try io.connect(.{ .fd = fd, .addr = listener.addr, .deadline_ns = 20 * std.time.ns_per_ms }, &c, &counter, counterCallback);
    try tickUntil(io, &counter.fires, 1);
    try counter.last_result.?.connect;
    try settle(io);
    try testing.expectEqual(@as(u32, 1), counter.fires);
}

/// A connect that reaches its deadline must get no event from the socket.
fn runConnectAfterDeadline(comptime IO: type, io: *IO) !void {
    // With a full backlog, the handshake stops until something is accepted.
    const listener = try Listener.init(1);
    defer posix.close(listener.fd);
    var fillers: [8]posix.fd_t = undefined;
    for (&fillers) |*fd| fd.* = try listener.dial();
    defer for (fillers) |fd| posix.close(fd);

    const fd = try boundSocket(posix.SOCK.STREAM);
    defer posix.close(fd);
    var c = Completion{};
    var counter = Counter{};
    try io.connect(.{ .fd = fd, .addr = listener.addr, .deadline_ns = std.time.ns_per_ms }, &c, &counter, counterCallback);
    try tickUntil(io, &counter.fires, 1);
    try testing.expectError(error.ConnectionTimedOut, counter.last_result.?.connect);

    // Linux tries again after about a second, and connects. macOS may refuse.
    for (0..5000) |_| {
        if (posix.accept(listener.fd, null, null, 0)) |conn| posix.close(conn) else |_| {}
        try io.tick(0);
        thread.sleep(std.time.ns_per_ms);
        var peer: net.Address = undefined;
        var peer_len: posix.socklen_t = @sizeOf(net.Address);
        if (std.c.getpeername(fd, &peer.any, &peer_len) == 0) break;
    } else if (is_linux) return error.TestTimedOut;
    try settle(io);
    try testing.expectEqual(@as(u32, 1), counter.fires);
}

const Thief = struct {
    counter: Counter = .{},
    other_fd: posix.fd_t,

    fn callback(userdata: ?*anyopaque, c: *Completion, result: Result) CallbackAction {
        const self: *Thief = @ptrCast(@alignCast(userdata.?));
        var buf: [16]u8 = undefined;
        _ = posix.recv(self.other_fd, &buf, posix.MSG.DONTWAIT) catch 0;
        return counterCallback(&self.counter, c, result);
    }
};

/// A recv waits for data. If the data is gone when the backend looks, for
/// example because another reader was faster, it goes on waiting.
fn runRecvAfterTheft(comptime IO: type, io: *IO) !void {
    const pairs = [_][2]posix.fd_t{ try socketpair(), try socketpair() };
    defer for (pairs) |fds| for (fds) |fd| posix.close(fd);

    var bufs: [2][16]u8 = undefined;
    var completions: [2]Completion = @splat(.{});
    var thieves = [_]Thief{ .{ .other_fd = pairs[1][0] }, .{ .other_fd = pairs[0][0] } };
    for (&completions, &thieves, &bufs, pairs) |*c, *thief, *buf, fds| {
        try io.recv(.{ .fd = fds[0], .buf = buf }, c, thief, Thief.callback);
        _ = try posix.send(fds[1], "data", 0);
    }
    for (0..5) |_| try io.tick(0);
    for (pairs) |fds| _ = try posix.send(fds[1], "more", 0);
    for (&thieves) |*thief| {
        try tickUntil(io, &thief.counter.fires, 1);
        try testing.expectEqual(@as(usize, 4), try thief.counter.last_result.?.recv);
    }
}

fn Closer(comptime IO: type) type {
    return struct {
        io: *IO,
        fd: posix.fd_t,

        fn callback(userdata: ?*anyopaque, _: *Completion, _: Result) CallbackAction {
            const self: *@This() = @ptrCast(@alignCast(userdata.?));
            self.io.closeSocket(self.fd);
            thread.sleep(5 * std.time.ns_per_ms); // the fd is really closed now
            return .disarm;
        }
    };
}

/// Both directions of a socket are ready, and the callback of the send closes
/// it. The recv must not go on to use the number of the closed descriptor.
fn runCloseInCallback(comptime IO: type, io: *IO) !void {
    const fds = try socketpair();
    defer posix.close(fds[1]);
    _ = try posix.send(fds[1], "data", 0);

    var closer = Closer(IO){ .io = io, .fd = fds[0] };
    var send_c = Completion{};
    try io.send(.{ .fd = fds[0], .buf = "bye" }, &send_c, &closer, Closer(IO).callback);
    var buf: [16]u8 = undefined;
    var recv_c = Completion{};
    var counter = Counter{};
    try io.recv(.{ .fd = fds[0], .buf = &buf }, &recv_c, &counter, counterCallback);
    try tickUntil(io, &counter.fires, 1);
    if (counter.last_result.?.recv) |n| {
        try testing.expectEqualStrings("data", buf[0..n]);
    } else |err| try testing.expectEqual(error.OperationCanceled, err);
}

const AcceptLog = struct {
    accepted: u32 = 0,
    canceled: u32 = 0,
    failed: u32 = 0,

    fn callback(userdata: ?*anyopaque, _: *Completion, result: Result) CallbackAction {
        const self: *AcceptLog = @ptrCast(@alignCast(userdata.?));
        if (result.accept) |accepted| {
            posix.close(accepted.fd);
            self.accepted += 1;
        } else |err| if (err == error.OperationCanceled) {
            self.canceled += 1;
        } else {
            self.failed += 1;
        }
        return .rearm;
    }
};

/// A multishot accept delivers every connection, and ends once when its
/// listener closes, although the callback always asks for more.
fn runMultishotAccept(comptime IO: type, io: *IO) !void {
    for ([_]bool{ true, false }) |tick_before_close| {
        const listener = try Listener.init(8);
        var clients: [3]posix.fd_t = @splat(-1);
        defer for (clients) |fd| if (fd >= 0) posix.close(fd);
        clients[0] = try listener.dial();
        thread.sleep(10 * std.time.ns_per_ms);

        var c = Completion{};
        var log = AcceptLog{};
        try io.accept(.{ .fd = listener.fd, .multishot = true }, &c, &log, AcceptLog.callback);
        if (tick_before_close) {
            for (clients[1..], 1..) |*fd, n| {
                try tickUntil(io, &log.accepted, @intCast(n));
                fd.* = try listener.dial();
            }
            try tickUntil(io, &log.accepted, 3);
        }
        // Without a tick, a backend may still hold the accepted connection.
        io.closeSocket(listener.fd);
        try tickUntil(io, &log.canceled, 1);
        try settle(io);
        try testing.expectEqual(AcceptLog{ .accepted = log.accepted, .canceled = 1 }, log);
    }
}

/// The send of a peer that is gone fails, and the process goes on.
fn runSendToClosed(comptime IO: type, io: *IO) !void {
    const fds = try socketpair();
    defer io.closeSocket(fds[0]);
    posix.close(fds[1]);
    var c = Completion{};
    var counter = Counter{};
    try io.send(.{ .fd = fds[0], .buf = "x" }, &c, &counter, counterCallback);
    try tickUntil(io, &counter.fires, 1);
    try testing.expectError(error.BrokenPipe, counter.last_result.?.send);
}

fn socketpair() ![2]posix.fd_t {
    const fds = try posix.socketpair(posix.AF.UNIX, posix.SOCK.STREAM, 0);
    for (fds) |fd| try posix.setNonblocking(fd);
    return fds;
}

fn boundSocket(sock_type: u32) !posix.fd_t {
    const fd = try posix.socket(posix.AF.INET, sock_type | posix.SOCK.NONBLOCK | posix.SOCK.CLOEXEC, 0);
    const addr = net.Address.initIp4(.{ 127, 0, 0, 1 }, 0);
    try posix.bind(fd, &addr.any, addr.getOsSockLen());
    return fd;
}

// ── Drain helpers per backend ─────────────────────────────

fn drainReal(io: *RealIO) !void {
    try io.tick(1);
}

fn drainReady(comptime IO: type) fn (io: *IO) anyerror!void {
    return struct {
        fn drain(io: *IO) !void {
            try io.tick(1);
        }
    }.drain;
}

fn drainSim(io: *SimIO) !void {
    try io.advance(2_000_000); // past any 1ms deadline
    for (0..16) |_| try io.tick(0); // past any hostile delay
}

// ── Tests ─────────────────────────────────────────────────

test "every backend delivers a single timeout" {
    {
        var io = try SimIO.init(testing.allocator, .{});
        defer io.deinit();
        try runTimeoutOnce(SimIO, &io, drainSim);
    }
    inline for (ready_backends) |IO| {
        var io = try IO.init(testing.allocator, .{});
        defer io.deinit();
        try runTimeoutOnce(IO, &io, drainReady(IO));
    }
    if (!is_linux) return;
    var io = RealIO.init(.{ .entries = 16 }) catch return;
    defer io.deinit();
    try runTimeoutOnce(RealIO, &io, drainReal);
}

test "closeSocket ends every operation waiting on the descriptor" {
    {
        var io = try SimIO.init(testing.allocator, .{ .socket_capacity = 2 });
        defer io.deinit();
        try runCloseEndsRecv(SimIO, &io, try io.createSocketpair());
    }
    inline for (ready_backends) |IO| {
        var io = try IO.init(testing.allocator, .{});
        defer io.deinit();
        try runCloseEndsRecv(IO, &io, try socketpair());
        for ([_]bool{ true, false }) |tick_first| try runCloseEndsWaits(IO, &io, tick_first);
    }
    if (!is_linux) return;
    var io = RealIO.init(.{ .entries = 16 }) catch return error.SkipZigTest;
    defer io.deinit();
    try runCloseEndsRecv(RealIO, &io, try socketpair());
    for ([_]bool{ true, false }) |tick_first| try runCloseEndsWaits(RealIO, &io, tick_first);
}

test "a canceled recv gets no later event" {
    inline for (ready_backends) |IO| {
        var io = try IO.init(testing.allocator, .{});
        defer io.deinit();
        try runCancelEndsRecv(IO, &io);
    }
    if (!is_linux) return;
    var io = RealIO.init(.{ .entries = 16 }) catch return error.SkipZigTest;
    defer io.deinit();
    try runCancelEndsRecv(RealIO, &io);
}

test "a connect that succeeds drops its deadline" {
    inline for (ready_backends) |IO| {
        var io = try IO.init(testing.allocator, .{});
        defer io.deinit();
        try runConnectBeforeDeadline(IO, &io);
    }
    if (!is_linux) return;
    var io = RealIO.init(.{ .entries = 16 }) catch return error.SkipZigTest;
    defer io.deinit();
    try runConnectBeforeDeadline(RealIO, &io);
}

test "a connect that reaches its deadline gets no later event" {
    inline for (ready_backends) |IO| {
        var io = try IO.init(testing.allocator, .{});
        defer io.deinit();
        try runConnectAfterDeadline(IO, &io);
    }
    if (!is_linux) return;
    var io = RealIO.init(.{ .entries = 16 }) catch return error.SkipZigTest;
    defer io.deinit();
    try runConnectAfterDeadline(RealIO, &io);
}

test "a recv never ends because there is nothing to read" {
    inline for (ready_backends) |IO| {
        var io = try IO.init(testing.allocator, .{});
        defer io.deinit();
        try runRecvAfterTheft(IO, &io);
    }
    if (!is_linux) return;
    var io = RealIO.init(.{ .entries = 16 }) catch return error.SkipZigTest;
    defer io.deinit();
    try runRecvAfterTheft(RealIO, &io);
}

test "a socket closed by one callback is not used for the next" {
    inline for (ready_backends) |IO| {
        var io = try IO.init(testing.allocator, .{});
        defer io.deinit();
        try runCloseInCallback(IO, &io);
    }
    if (!is_linux) return;
    var io = RealIO.init(.{ .entries = 16 }) catch return error.SkipZigTest;
    defer io.deinit();
    try runCloseInCallback(RealIO, &io);
}

test "a send to a peer that is gone does not end the process" {
    // The test program ignores the signal already, and a daemon does not.
    const default: posix.Sigaction = .{ .handler = .{ .handler = posix.SIG.DFL }, .mask = posix.sigemptyset(), .flags = 0 };
    var before: posix.Sigaction = undefined;
    posix.sigaction(posix.SIG.PIPE, &default, &before);
    defer posix.sigaction(posix.SIG.PIPE, &before, null);
    if (is_linux) {
        var io = RealIO.init(.{ .entries = 16 }) catch return error.SkipZigTest;
        defer io.deinit();
        try runSendToClosed(RealIO, &io);
    }
    inline for (ready_backends) |IO| {
        posix.sigaction(posix.SIG.PIPE, &default, null);
        var io = try IO.init(testing.allocator, .{});
        defer io.deinit();
        try runSendToClosed(IO, &io);
    }
}

test "closing a listener ends its multishot accept once" {
    inline for (ready_backends) |IO| {
        var io = try IO.init(testing.allocator, .{});
        defer io.deinit();
        try runMultishotAccept(IO, &io);
    }
}

test "RealIO queues more operations than its ring has entries" {
    if (!is_linux) return error.SkipZigTest;
    var io = RealIO.init(.{ .entries = 2 }) catch return error.SkipZigTest;
    defer io.deinit();
    var counter = Counter{};
    var completions: [5]Completion = @splat(.{});
    for (&completions) |*c| try io.timeout(.{ .ns = 1 }, c, &counter, counterCallback);
    while (counter.fires < completions.len) try io.tick(1);
}

fn setsockoptIsHeld(pool: *BlockingOpPool) void {
    pool.held_op.store(@backingInt(@as(std.meta.Tag(varuna.io.posix_file_pool.BlockingOp), .setsockopt)), .release);
}

fn releaseLater(pool: *BlockingOpPool) void {
    thread.sleep(100 * std.time.ns_per_ms);
    pool.held_op.store(std.math.maxInt(u8), .release);
}

test "the event loop keeps its peers until the pool has read their socket options" {
    inline for (ready_backends) |IO| {
        const EventLoop = varuna.io.event_loop.EventLoopOf(IO);
        var el = try EventLoop.initBareWithIO(testing.allocator, try IO.init(testing.allocator, .{}), 0);
        const pool = el.io.pool;
        const no_fds = [_]posix.fd_t{};
        const torrent = try el.addTorrentContext(.{
            .shared_fds = no_fds[0..],
            .info_hash = @splat(1),
            .peer_id = @splat(2),
        });
        setsockoptIsHeld(pool);
        const slot = try el.addPeerForTorrent(try net.Address.parseIp4("127.0.0.1", 6882), torrent);
        // A worker has the operation now, so it cannot be canceled any more.
        while (el.peers[slot].fd < 0 or !pool.uses(el.peers[slot].fd) or pool.in_flight.load(.acquire) == 0) {
            try el.io.tick(0);
            thread.sleep(std.time.ns_per_ms);
        }
        const releaser = try std.Thread.spawn(.{}, releaseLater, .{pool});
        el.deinit();
        releaser.join();
    }
}

// ── A rearm that cannot be submitted ─────────────────────

const PoolTag = std.meta.Tag(varuna.io.posix_file_pool.BlockingOp);

fn hold(pool: *BlockingOpPool, op: PoolTag) void {
    pool.held_op.store(@backingInt(op), .release);
}

fn release(pool: *BlockingOpPool) void {
    pool.held_op.store(std.math.maxInt(u8), .release);
}

/// Asks to go again when the pool takes nothing more.
fn Rearmer(comptime IO: type) type {
    return struct {
        io: *IO,
        c: Completion = .{},
        fires: u32 = 0,
        last: anyerror!void = {},

        fn done(ud: ?*anyopaque, _: *Completion, result: Result) CallbackAction {
            const self: *@This() = @ptrCast(@alignCast(ud.?));
            self.fires += 1;
            self.last = result.fchmod;
            if (self.fires > 1) return .disarm;
            self.io.pool.no_memory = true;
            return .rearm;
        }
    };
}

fn runRearmWithoutRoom(comptime IO: type, io: *IO) !void {
    var tmp = fs.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile("f", .{});
    defer file.close();

    var r: Rearmer(IO) = .{ .io = io };
    try io.fchmod(.{ .fd = file.handle, .mode = 0o600 }, &r.c, &r, Rearmer(IO).done);
    while (r.fires == 0) try io.tick(1);
    // The operation ends with the reason. It does not just disappear.
    for (0..200) |_| {
        if (r.fires > 1) break;
        try io.tick(0);
        thread.sleep(std.time.ns_per_ms);
    }
    try testing.expectEqual(2, r.fires);
    try testing.expectError(error.PendingQueueFull, r.last);
}

fn runHashWakesLoop(comptime IO: type) !void {
    const EventLoop = varuna.io.event_loop.EventLoopOf(IO);
    const el = try testing.allocator.create(EventLoop);
    defer testing.allocator.destroy(el);
    el.* = try EventLoop.initBare(testing.allocator, 1);
    defer el.deinit();
    try el.submitTimeout(1);
    try el.tick();
    while (el.timeout_pending) try el.tick();

    // From here on, the loop waits for nothing but this.
    try el.submitTimeout(5 * std.time.ns_per_s);
    const hasher = el.hasher.?;
    var results: std.ArrayList(varuna.io.hasher.Hasher.Result) = .empty;
    defer results.deinit(testing.allocator);
    for (0..20) |i| {
        const piece = try testing.allocator.alloc(u8, @as(usize, 1024) << @intCast(i % 11));
        defer testing.allocator.free(piece);
        @memset(piece, 0);
        try hasher.submitVerify(0, 0, piece, @splat(0), 1);
        while (hasher.drainResultsInto(&results).len == 0) try el.io.tick(1);
        results.clearRetainingCapacity();
        try testing.expect(el.timeout_pending);
    }
}

test "a finished hash wakes a loop that waits for something else" {
    if (is_linux) try runHashWakesLoop(RealIO);
    inline for (ready_backends) |IO| try runHashWakesLoop(IO);
}

test "an operation whose rearm fails ends with the error" {
    inline for (ready_backends) |IO| {
        var io = try IO.init(testing.allocator, .{ .file_pool_workers = 1 });
        defer io.deinit();
        try runRearmWithoutRoom(IO, &io);
    }
    if (!is_linux) return;
    var io = RealIO.init(.{ .entries = 16, .file_pool_workers = 1 }) catch return;
    defer io.deinit();
    try runRearmWithoutRoom(RealIO, &io);
}

test "RealIO does not enter the kernel to flush nothing" {
    if (!is_linux) return error.SkipZigTest;
    var io = RealIO.init(.{ .entries = 4 }) catch return error.SkipZigTest;
    defer io.deinit();
    try io.tick(0);
    {
        // A call with this descriptor would panic.
        const fd = io.ring.fd;
        io.ring.fd = -1;
        defer io.ring.fd = fd;
        try io.flush();
    }
    _ = try io.ring.nop(std.math.maxInt(u64) - 2);
    try io.flush();
    try testing.expectEqual(0, io.ring.sq_ready());
}

test "RealIO ticks with a full submission queue" {
    if (!is_linux) return error.SkipZigTest;
    var io = RealIO.init(.{ .entries = 4 }) catch return error.SkipZigTest;
    defer io.deinit();
    // The pool has woken the ring, so the next tick has to listen again.
    io.wakeup_armed = false;
    while (io.ring.sq_ready() < io.ring.sq.sqes.len) _ = try io.ring.nop(std.math.maxInt(u64) - 2);
    try io.tick(0);
}

// ── Mappings ─────────────────────────────────────────────

const EpollMmapIO = if (is_linux) varuna.io.epoll_mmap_io.EpollMmapIO else void;

const MappedFile = struct {
    tmp: fs.TmpDir,
    file: fs.File,
    /// `closeSocket` has closed the descriptor.
    gave_up: bool = false,

    fn init(name: []const u8) !MappedFile {
        var tmp = fs.tmpDir(.{});
        errdefer tmp.cleanup();
        const file = try tmp.dir.createFile(name, .{ .read = true });
        try file.writeAll("0123456789");
        return .{ .tmp = tmp, .file = file };
    }

    fn deinit(self: *MappedFile) void {
        if (!self.gave_up) self.file.close();
        self.tmp.cleanup();
    }

    /// How often this process maps a file with this name.
    fn countMappings(name: []const u8) !usize {
        const maps = try fs.openFileAbsolute("/proc/self/maps", .{});
        defer maps.close();
        var text: std.ArrayList(u8) = .empty;
        defer text.deinit(testing.allocator);
        // The kernel reports the size of this file as 0.
        while (true) {
            const n = try maps.read(try text.addManyAsSlice(testing.allocator, 4096));
            text.items.len -= 4096 - n;
            if (n == 0) return std.mem.count(u8, text.items, name);
        }
    }

    fn expectUnmapped(io: anytype, name: []const u8) !void {
        for (0..200) |_| {
            try io.tick(0);
            if (try countMappings(name) == 0) return;
            thread.sleep(std.time.ns_per_ms);
        }
        return error.StillMapped;
    }
};

test "closeSocket ends a read whose mapping is not installed yet" {
    if (!is_linux) return error.SkipZigTest;
    const name = "varuna-mapped-late";
    for ([_]enum { finished, running }{ .finished, .running }) |when| {
        var io = try EpollMmapIO.init(testing.allocator, .{ .file_pool_workers = 1 });
        defer io.deinit();
        defer release(io.pool);
        var f = try MappedFile.init(name);
        defer f.deinit();
        if (when == .running) hold(io.pool, .mmap_setup);
        var c: Completion = .{};
        var counter: Counter = .{};
        var buf: [4]u8 = undefined;
        try io.read(.{ .fd = f.file.handle, .buf = &buf, .offset = 0 }, &c, &counter, counterCallback);
        while (if (when == .running) io.pool.in_flight.load(.acquire) == 0 else !hasResult(io.pool)) thread.sleep(std.time.ns_per_ms);
        io.closeSocket(f.file.handle);
        f.gave_up = true;
        release(io.pool);
        while (counter.fires == 0) try io.tick(1);
        try testing.expectError(error.OperationCanceled, counter.last_result.?.read);
        // The next file with this number must not get the old content.
        try testing.expectEqual(0, io.file_mappings.count());
        try MappedFile.expectUnmapped(&io, name);
    }
}

fn hasResult(pool: *BlockingOpPool) bool {
    pool.completed_mutex.lock();
    defer pool.completed_mutex.unlock();
    return pool.completed.items.len > 0;
}

test "closeSocket unmaps a file whose resize still waits" {
    if (!is_linux) return error.SkipZigTest;
    const name = "varuna-mapped-resize";
    var io = try EpollMmapIO.init(testing.allocator, .{ .file_pool_workers = 1 });
    defer io.deinit();
    defer release(io.pool);
    var f = try MappedFile.init(name);
    defer f.deinit();
    var c: Completion = .{};
    var counter: Counter = .{};
    var buf: [4]u8 = undefined;
    try io.read(.{ .fd = f.file.handle, .buf = &buf, .offset = 0 }, &c, &counter, counterCallback);
    while (counter.fires == 0) try io.tick(1);
    try testing.expectEqualStrings("0123", &buf);
    try testing.expectEqual(1, try MappedFile.countMappings(name));

    // The only worker is busy, so the resize stays in the queue.
    hold(io.pool, .fchmod);
    var busy: Completion = .{};
    try io.fchmod(.{ .fd = f.tmp.dir.fd, .mode = 0o700 }, &busy, &counter, counterCallback);
    while (io.pool.in_flight.load(.acquire) == 0) thread.sleep(std.time.ns_per_ms);
    try io.truncate(.{ .fd = f.file.handle, .length = 5 }, &c, &counter, counterCallback);
    io.closeSocket(f.file.handle);
    f.gave_up = true;
    release(io.pool);
    while (counter.fires < 3) try io.tick(1);
    try MappedFile.expectUnmapped(&io, name);
}

test "a resize leaves the mapping to a sync that still reads it" {
    if (!is_linux) return error.SkipZigTest;
    const name = "varuna-mapped-sync-resize";
    var io = try EpollMmapIO.init(testing.allocator, .{ .file_pool_workers = 2 });
    defer io.deinit();
    defer release(io.pool);
    var f = try MappedFile.init(name);
    defer f.deinit();
    var cs: [3]Completion = @splat(.{});
    var counter: Counter = .{};
    var buf: [4]u8 = undefined;
    try io.read(.{ .fd = f.file.handle, .buf = &buf, .offset = 0 }, &cs[0], &counter, counterCallback);
    while (counter.fires == 0) try io.tick(1);
    try testing.expectEqual(1, try MappedFile.countMappings(name));

    hold(io.pool, .msync);
    try io.fsync(.{ .fd = f.file.handle }, &cs[1], &counter, counterCallback);
    while (io.pool.in_flight.load(.acquire) == 0) thread.sleep(std.time.ns_per_ms);
    // The other worker is free to run the resize, which unmaps the file first.
    try io.truncate(.{ .fd = f.file.handle, .length = 5 }, &cs[2], &counter, counterCallback);
    while (io.pool.in_flight.load(.acquire) < 2 and !hasResult(io.pool)) thread.sleep(std.time.ns_per_ms);
    thread.sleep(20 * std.time.ns_per_ms);
    try testing.expectEqual(1, try MappedFile.countMappings(name));
    try testing.expect(!hasResult(io.pool));

    release(io.pool);
    while (counter.fires < 3) try io.tick(1);
    try counter.last_result.?.truncate;
    try MappedFile.expectUnmapped(&io, name);
}

test "closeSocket leaves the mapping of a canceled resize to a sync that still reads it" {
    if (!is_linux) return error.SkipZigTest;
    const name = "varuna-mapped-sync-cancel";
    var io = try EpollMmapIO.init(testing.allocator, .{ .file_pool_workers = 1 });
    defer io.deinit();
    defer release(io.pool);
    var f = try MappedFile.init(name);
    defer f.deinit();
    var cs: [3]Completion = @splat(.{});
    var counter: Counter = .{};
    var buf: [4]u8 = undefined;
    try io.read(.{ .fd = f.file.handle, .buf = &buf, .offset = 0 }, &cs[0], &counter, counterCallback);
    while (counter.fires == 0) try io.tick(1);

    hold(io.pool, .msync);
    try io.fsync(.{ .fd = f.file.handle }, &cs[1], &counter, counterCallback);
    while (io.pool.in_flight.load(.acquire) == 0) thread.sleep(std.time.ns_per_ms);
    // The only worker is busy, so the resize stays in the queue with the mapping.
    try io.truncate(.{ .fd = f.file.handle, .length = 5 }, &cs[2], &counter, counterCallback);
    io.closeSocket(f.file.handle);
    f.gave_up = true;
    try testing.expectEqual(1, try MappedFile.countMappings(name));

    release(io.pool);
    while (counter.fires < 3) try io.tick(1);
    try MappedFile.expectUnmapped(&io, name);
}

test "a larger mapping of a file leaves the first one to a sync that still reads it" {
    if (!is_linux) return error.SkipZigTest;
    const name = "varuna-mapped-grown";
    var io = try EpollMmapIO.init(testing.allocator, .{ .file_pool_workers = 2 });
    defer io.deinit();
    defer release(io.pool);
    var f = try MappedFile.init(name);
    defer f.deinit();

    const Scene = struct {
        io: *EpollMmapIO,
        fd: posix.fd_t,
        sync: Completion = .{},
        fires: u32 = 0,

        /// Syncs the mapping that this read has installed.
        fn firstRead(ud: ?*anyopaque, _: *Completion, _: Result) CallbackAction {
            const scene: *@This() = @ptrCast(@alignCast(ud.?));
            scene.fires += 1;
            scene.io.fsync(.{ .fd = scene.fd }, &scene.sync, scene, done) catch unreachable;
            return .disarm;
        }

        fn done(ud: ?*anyopaque, _: *Completion, _: Result) CallbackAction {
            const scene: *@This() = @ptrCast(@alignCast(ud.?));
            scene.fires += 1;
            return .disarm;
        }
    };
    var scene: Scene = .{ .io = &io, .fd = f.file.handle };
    var reads: [2]Completion = @splat(.{});
    var bufs: [2][4]u8 = undefined;

    // Two reads map the file, the second one after it has grown.
    try io.read(.{ .fd = f.file.handle, .buf = &bufs[0], .offset = 0 }, &reads[0], &scene, Scene.firstRead);
    while (resultCount(io.pool) < 1) thread.sleep(std.time.ns_per_ms);
    try f.file.setEndPos(64 * 1024);
    try io.read(.{ .fd = f.file.handle, .buf = &bufs[1], .offset = 4 }, &reads[1], &scene, Scene.done);
    while (resultCount(io.pool) < 2) thread.sleep(std.time.ns_per_ms);

    hold(io.pool, .msync);
    while (scene.fires < 2) try io.tick(1);
    // The other worker is free to unmap the first mapping.
    while (io.pool.in_flight.load(.acquire) < 2 and try MappedFile.countMappings(name) == 2) thread.sleep(std.time.ns_per_ms);
    thread.sleep(20 * std.time.ns_per_ms);
    try testing.expectEqual(2, try MappedFile.countMappings(name));

    release(io.pool);
    while (scene.fires < 3) try io.tick(1);
    for (0..200) |_| {
        if (try MappedFile.countMappings(name) == 1) break;
        thread.sleep(std.time.ns_per_ms);
    } else return error.StillMapped;
}

fn resultCount(pool: *BlockingOpPool) usize {
    pool.completed_mutex.lock();
    defer pool.completed_mutex.unlock();
    return pool.completed.items.len;
}

test "two first reads of a file leave one mapping" {
    if (!is_linux) return error.SkipZigTest;
    const name = "varuna-mapped-twice";
    var io = try EpollMmapIO.init(testing.allocator, .{ .file_pool_workers = 1 });
    defer io.deinit();
    defer release(io.pool);
    var f = try MappedFile.init(name);
    defer f.deinit();
    var cs: [2]Completion = @splat(.{});
    var counter: Counter = .{};
    var bufs: [2][4]u8 = undefined;
    for (&cs, &bufs, 0..) |*c, *buf, i| {
        try io.read(.{ .fd = f.file.handle, .buf = buf, .offset = 4 * i }, c, &counter, counterCallback);
    }
    while (counter.fires < 2) try io.tick(1);
    try testing.expectEqualStrings("0123", &bufs[0]);
    try testing.expectEqualStrings("4567", &bufs[1]);
    try testing.expectEqual(1, try MappedFile.countMappings(name));
}

test "every backend reports OperationNotFound for stray cancels" {
    {
        var io = try SimIO.init(testing.allocator, .{});
        defer io.deinit();
        try runCancelOfNothing(SimIO, &io, drainSim);
    }
    inline for (ready_backends) |IO| {
        var io = try IO.init(testing.allocator, .{});
        defer io.deinit();
        try runCancelOfNothing(IO, &io, drainReady(IO));
    }
    if (!is_linux) return;
    var io = RealIO.init(.{ .entries = 16 }) catch return;
    defer io.deinit();
    try runCancelOfNothing(RealIO, &io, drainReal);
}

test "RealIO and SimIO both perform fd-relative directory ops" {
    {
        var io = try SimIO.init(testing.allocator, .{});
        defer io.deinit();
        try runDirectoryOpsRoundTrip(SimIO, &io, posix.AT.FDCWD, drainSim);
    }
    if (!is_linux) return;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var io = RealIO.init(.{ .entries = 16 }) catch return;
    defer io.deinit();
    try runDirectoryOpsRoundTrip(RealIO, &io, tmp.dir.handle, drainReal);
}

const confinement = varuna.storage.path_confinement;
const MoveJob = varuna.storage.move_job.MoveJob;
const DeleteJob = varuna.storage.delete_job.DeleteJob;

fn finishStorageJob(job: anytype, io: anytype) !void {
    try job.startOnEventLoop(null, null);
    for (0..512) |_| {
        job.tickOnEventLoop(io);
        if (!job.isEventLoopRunning()) return;
        if (job.hasPendingEventLoopIo()) try io.tick(1);
    }
    return error.JobDidNotFinish;
}

fn runConfinedMove(io: anytype, roots: confinement.Roots, src: []const u8, dst: []const u8, path: []const u8, success: bool) !void {
    const job = try MoveJob.createForFiles(testing.allocator, 1, src, dst, &.{.{ .relative_path = path, .length = 7 }});
    defer job.destroy();
    job.path_op.roots = roots;
    try finishStorageJob(job, io);
    try testing.expectEqual(if (success) varuna.storage.move_job.State.succeeded else .failed, job.progress().state);
}

fn runConfinedDisk(io: anytype) !void {
    const a = testing.allocator;
    var tmp = fs.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.makePath("movies");
    try tmp.dir.makePath("ssd/sub/deep");
    try tmp.dir.makePath("outside/deep");
    try tmp.dir.writeFile(.{ .sub_path = "outside/deep/file.bin", .data = "outside" });
    try tmp.dir.writeFile(.{ .sub_path = "ssd/sub/deep/file.bin", .data = "payload" });
    try tmp.dir.writeFile(.{ .sub_path = "ssd/sub/deep/new.bin", .data = "payload" });
    try tmp.dir.symLink("../outside", "movies/sub", .{ .is_directory = true });
    const movies = try tmp.dir.realpathAlloc(a, "movies");
    defer a.free(movies);
    const ssd = try tmp.dir.realpathAlloc(a, "ssd");
    defer a.free(ssd);
    const missing = try fs.path.join(a, &.{ movies, "missing" });
    defer a.free(missing);
    try testing.expectError(error.FileNotFound, confinement.Roots.init(a, io, &.{ movies, missing }));
    const roots = try confinement.Roots.init(a, io, &.{ movies, ssd });
    defer roots.deinit(a, io);
    try roots.checkDirectory(io, missing);
    const sub = try fs.path.join(a, &.{ movies, "sub", "deep" });
    defer a.free(sub);
    if (roots.checkDirectory(io, sub)) |_| return error.SymlinkEscaped else |_| {}
    const path = "sub/deep/file.bin";
    const input = "d4:infod6:lengthi7e4:name8:file.bin12:piece lengthi16384e6:pieces20:abcdefghijklmnopqrstee";
    var session = try varuna.torrent.session.Session.load(a, input, sub);
    defer session.deinit(a);
    session.roots = roots;
    const Store = varuna.storage.writer.PieceStoreOf(@TypeOf(io.*));
    if (Store.init(a, &session, io)) |value| {
        var store = value;
        store.deinit();
        return error.SymlinkEscaped;
    } else |_| {}
    const nested = try fs.path.join(a, &.{ ssd, "target" });
    defer a.free(nested);
    try runConfinedMove(io, roots, movies, nested, path, false);
    // Use a missing destination: no-replace alone would reject a collision.
    try runConfinedMove(io, roots, ssd, movies, "sub/deep/new.bin", false);
    try testing.expectError(error.FileNotFound, tmp.dir.access("outside/deep/new.bin", .{}));
    const deletion = try DeleteJob.createForFiles(a, 2, movies, &.{.{ .relative_path = path }});
    defer deletion.destroy();
    deletion.path_op.roots = roots;
    try finishStorageJob(deletion, io);
    try testing.expect(deletion.progress().errors_seen != 0);
    const untouched = try tmp.dir.readFileAlloc(a, "outside/deep/file.bin", 16);
    defer a.free(untouched);
    try testing.expectEqualStrings("outside", untouched);
    try tmp.dir.deleteFile("movies/sub");
    try runConfinedMove(io, roots, ssd, movies, path, true);
    const moved = try tmp.dir.readFileAlloc(a, "movies/sub/deep/file.bin", 16);
    defer a.free(moved);
    try testing.expectEqualStrings("payload", moved);
    var store = try Store.init(a, &session, io);
    store.deinit();
    const cleanup = try DeleteJob.createForFiles(a, 3, movies, &.{.{ .relative_path = path }});
    defer cleanup.destroy();
    cleanup.path_op.roots = roots;
    try finishStorageJob(cleanup, io);
    try testing.expectEqual(0, cleanup.progress().errors_seen);
    try testing.expectError(error.FileNotFound, tmp.dir.access("movies/sub", .{}));

    // Replacing the configured name must not redirect the already pinned fd.
    try posix.renameat(tmp.dir.fd, "movies", tmp.dir.fd, "original");
    try tmp.dir.symLink("outside", "movies", .{ .is_directory = true });
    var pinned = try Store.init(a, &session, io);
    pinned.deinit();
    try tmp.dir.access("original/sub/deep/file.bin", .{});
    try testing.expectError(error.FileNotFound, tmp.dir.access("outside/sub", .{}));
}

test "allowed roots block intermediate symlinks during piece creation, move and deletion" {
    inline for (ready_backends) |IO| {
        var io = try IO.init(testing.allocator, .{});
        defer io.deinit();
        try runConfinedDisk(&io);
    }
    if (is_linux) {
        var io = RealIO.init(.{ .entries = 16 }) catch return;
        defer io.deinit();
        try runConfinedDisk(&io);
        io.feature_support.supports_openat2 = false;
        try testing.expectError(error.OperationNotSupported, confinement.Roots.init(testing.allocator, &io, &.{"/"}));
    }
}

test "allowed roots support cross-mount copy and publish in SimIO" {
    var io = try SimIO.init(testing.allocator, .{ .faults = .{ .renameat_exdev_probability = 1.0 } });
    defer io.deinit();
    for ([_][:0]const u8{ "/ssd", "/movies" }) |path|
        try confinement.run(.{}, &io, .{ .mkdirat = .{ .dir_fd = posix.AT.FDCWD, .path = path, .mode = 0o755 } });
    const roots = try confinement.Roots.init(testing.allocator, &io, &.{ "/movies", "/ssd" });
    defer roots.deinit(testing.allocator, &io);
    var created = false;
    const fd = try confinement.createFile(roots, &io, "/ssd/sub/file", &created);
    try io.setFileBytes(fd, "payload");
    confinement.close(&io, fd);
    try runConfinedMove(&io, roots, "/ssd", "/movies", "sub/file", true);
    try testing.expectEqual(7, (try confinement.stat(roots, &io, "/movies/sub/file")).size);
    try testing.expectError(error.FileNotFound, confinement.stat(roots, &io, "/ssd/sub/file"));
    try testing.expectError(error.PathOutsideAllowedRoots, confinement.open(&io, .{ .confined = true, .dir_fd = roots.entries[0].fd, .path = "../ssd", .flags = .{} }));
    if (is_linux) {
        const input = "d4:infod6:lengthi7e4:name4:file12:piece lengthi16384e6:pieces20:abcdefghijklmnopqrstee";
        var session = try varuna.torrent.session.Session.load(testing.allocator, input, "/movies/sub");
        defer session.deinit(testing.allocator);
        session.roots = roots;
        const Store = varuna.storage.writer.PieceStoreOf(SimIO);
        var pooled = try Store.initPooled(testing.allocator, &session, &io, null, false, 1);
        defer pooled.deinit();
        try testing.expectEqual(1, pooled.identities.len);
    }
    try io.setPathSymlink("/movies/sub");
    try testing.expectError(error.SymLinkLoop, confinement.open(&io, .{ .confined = true, .dir_fd = roots.entries[0].fd, .path = "sub/file", .flags = .{} }));
}
