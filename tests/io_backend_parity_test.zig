//! Backend parity test — proves RealIO and SimIO satisfy the same
//! `io_interface` contract by running identical test bodies against both.
//!
//! The test bodies are written generic over the comptime IO type. Each
//! body submits a sequence of operations and asserts the observed
//! callbacks match expectations. If a backend's method signature drifts
//! from the contract, this file fails to compile — making the contract
//! enforceable at the build, not just a doc-comment promise.

const std = @import("std");
const posix = @import("posix_compat");
const linux = std.os.linux;
const net = @import("net_compat");
const thread = @import("thread_compat");
const testing = std.testing;

const varuna = @import("varuna");
const ifc = varuna.io.io_interface;
const RealIO = varuna.io.real_io.RealIO;
const SimIO = varuna.io.sim_io.SimIO;
const EpollPosixIO = varuna.io.epoll_posix_io.EpollPosixIO;
const EpollMmapIO = varuna.io.epoll_mmap_io.EpollMmapIO;
const KqueuePosixIO = varuna.io.kqueue_posix_io.KqueuePosixIO;
const KqueueMmapIO = varuna.io.kqueue_mmap_io.KqueueMmapIO;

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
    requireBackendMethods(RealIO);
    requireBackendMethods(SimIO);
    requireBackendMethods(EpollPosixIO);
    requireBackendMethods(EpollMmapIO);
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
    try testing.expectEqualStrings("keep", &buf);
}

fn expectCanceled(io: anytype, counter: *Counter) !void {
    for (0..100) |_| {
        if (counter.fires > 0) break;
        try io.tick(0);
        thread.sleep(std.time.ns_per_ms);
    }
    try testing.expectEqual(@as(u32, 1), counter.fires);
    switch (counter.last_result.?) {
        inline .recv, .recvmsg, .accept, .poll => |r| try testing.expectError(error.OperationCanceled, r),
        else => return error.TestUnexpectedResult,
    }
}

/// The same for the other operations that wait on a descriptor. An eventfd is
/// included because `shutdown(2)` would not wake it.
fn runCloseEndsWaits(comptime IO: type, io: *IO) !void {
    try runCloseEndsRecv(IO, io, try socketpair());

    var counters: [3]Counter = @splat(.{});
    var completions: [3]Completion = @splat(.{});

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
    try io.poll(.{ .fd = event, .events = linux.POLL.IN }, &completions[2], &counters[2], counterCallback);

    try io.tick(0);
    for ([_]posix.fd_t{ listener, datagram, event }, &counters) |fd, *counter| {
        try testing.expectEqual(@as(u32, 0), counter.fires);
        io.closeSocket(fd);
        try expectCanceled(io, counter);
    }
}

fn socketpair() ![2]posix.fd_t {
    var fds: [2]posix.fd_t = undefined;
    const rc = linux.socketpair(posix.AF.UNIX, posix.SOCK.STREAM | posix.SOCK.NONBLOCK | posix.SOCK.CLOEXEC, 0, &fds);
    if (linux.errno(rc) != .SUCCESS) return error.SocketpairFailed;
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

fn drainSim(io: *SimIO) !void {
    try io.advance(2_000_000); // past any 1ms deadline
}

// ── Tests ─────────────────────────────────────────────────

test "RealIO and SimIO both deliver a single timeout" {
    // SimIO branch — runs unconditionally.
    {
        var io = try SimIO.init(testing.allocator, .{});
        defer io.deinit();
        try runTimeoutOnce(SimIO, &io, drainSim);
    }

    // RealIO branch — skip if io_uring is unavailable.
    {
        var io = RealIO.init(.{ .entries = 16 }) catch return;
        defer io.deinit();
        try runTimeoutOnce(RealIO, &io, drainReal);
    }
}

test "closeSocket ends every operation waiting on the descriptor" {
    {
        var io = try SimIO.init(testing.allocator, .{ .socket_capacity = 2 });
        defer io.deinit();
        try runCloseEndsRecv(SimIO, &io, try io.createSocketpair());
    }
    {
        var io = RealIO.init(.{ .entries = 16 }) catch return error.SkipZigTest;
        defer io.deinit();
        try runCloseEndsWaits(RealIO, &io);
    }
    inline for (.{ EpollPosixIO, EpollMmapIO }) |IO| {
        var io = try IO.init(testing.allocator, .{});
        defer io.deinit();
        try runCloseEndsWaits(IO, &io);
    }
}

test "RealIO queues more operations than its ring has entries" {
    var io = RealIO.init(.{ .entries = 2 }) catch return error.SkipZigTest;
    defer io.deinit();
    var counter = Counter{};
    var completions: [5]Completion = @splat(.{});
    for (&completions) |*c| try io.timeout(.{ .ns = 1 }, c, &counter, counterCallback);
    while (counter.fires < completions.len) try io.tick(1);
}

test "RealIO and SimIO both report OperationNotFound for stray cancels" {
    {
        var io = try SimIO.init(testing.allocator, .{});
        defer io.deinit();
        try runCancelOfNothing(SimIO, &io, drainSim);
    }

    {
        var io = RealIO.init(.{ .entries = 16 }) catch return;
        defer io.deinit();
        try runCancelOfNothing(RealIO, &io, drainReal);
    }
}

test "RealIO and SimIO both perform fd-relative directory ops" {
    {
        var io = try SimIO.init(testing.allocator, .{});
        defer io.deinit();
        try runDirectoryOpsRoundTrip(SimIO, &io, posix.AT.FDCWD, drainSim);
    }

    {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();

        var io = RealIO.init(.{ .entries = 16 }) catch return;
        defer io.deinit();
        try runDirectoryOpsRoundTrip(RealIO, &io, tmp.dir.handle, drainReal);
    }
}
