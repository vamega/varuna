//! Socket, cancellation and timer checks for both Linux readiness backends.
const std = @import("std");
const net = @import("net_compat");
const testing = std.testing;
const posix = @import("posix_compat");

const varuna = @import("varuna");
const Clock = varuna.runtime.Clock;
const ifc = varuna.io.io_interface;
const Completion = ifc.Completion;
const Result = ifc.Result;
const CallbackAction = ifc.CallbackAction;

pub fn Checks(comptime IO: type) type {
    return struct {
        const HttpExecutor = varuna.io.http_executor.HttpExecutorOf(IO);

        fn makeSocketpairNonBlocking() ![2]posix.fd_t {
            return posix.socketpair(posix.AF.UNIX, posix.SOCK.STREAM | posix.SOCK.NONBLOCK, 0);
        }

        const Counter = struct {
            sent: u32 = 0,
            received: u32 = 0,
            bytes_sent: usize = 0,
            bytes_received: usize = 0,
            cancel_count: u32 = 0,
            recv_buf: [4096]u8 = undefined,
            last_send_err: ?anyerror = null,
            last_recv_err: ?anyerror = null,
        };

        fn sendCb(ud: ?*anyopaque, _: *Completion, result: Result) CallbackAction {
            const c: *Counter = @ptrCast(@alignCast(ud.?));
            c.sent += 1;
            switch (result) {
                .send => |r| if (r) |n| {
                    c.bytes_sent += n;
                } else |err| {
                    c.last_send_err = err;
                },
                else => {},
            }
            return .disarm;
        }

        fn recvCb(ud: ?*anyopaque, _: *Completion, result: Result) CallbackAction {
            const c: *Counter = @ptrCast(@alignCast(ud.?));
            c.received += 1;
            switch (result) {
                .recv => |r| {
                    if (r) |n| {
                        c.bytes_received += n;
                    } else |err| {
                        c.last_recv_err = err;
                    }
                },
                else => {},
            }
            return .disarm;
        }

        fn cancelCb(ud: ?*anyopaque, _: *Completion, _: Result) CallbackAction {
            const c: *Counter = @ptrCast(@alignCast(ud.?));
            c.cancel_count += 1;
            return .disarm;
        }

        const RecvThenEof = struct {
            calls: u32 = 0,
            first_bytes: usize = 0,
            second_bytes: usize = std.math.maxInt(usize),
            err: ?anyerror = null,
            buf: [32]u8 = undefined,
        };

        fn recvThenEofCb(ud: ?*anyopaque, _: *Completion, result: Result) CallbackAction {
            const ctx: *RecvThenEof = @ptrCast(@alignCast(ud.?));
            ctx.calls += 1;
            switch (result) {
                .recv => |r| {
                    const n = r catch |err| {
                        ctx.err = err;
                        return .disarm;
                    };
                    if (ctx.calls == 1) {
                        ctx.first_bytes = n;
                        return .rearm;
                    }
                    ctx.second_bytes = n;
                },
                else => {},
            }
            return .disarm;
        }

        fn createHttpListenSocket() !struct { fd: posix.fd_t, port: u16 } {
            const fd = try posix.socket(
                posix.AF.INET,
                posix.SOCK.STREAM | posix.SOCK.CLOEXEC | posix.SOCK.NONBLOCK,
                posix.IPPROTO.TCP,
            );
            errdefer posix.close(fd);

            var addr = try net.Address.parseIp4("127.0.0.1", 0);
            var enable: c_int = 1;
            try posix.setsockopt(fd, posix.SOL.SOCKET, posix.SO.REUSEADDR, std.mem.asBytes(&enable));
            try posix.bind(fd, &addr.any, addr.getOsSockLen());
            try posix.listen(fd, 1);

            var bound: posix.sockaddr.storage = undefined;
            var len: posix.socklen_t = @sizeOf(posix.sockaddr.storage);
            try posix.getsockname(fd, @ptrCast(&bound), &len);
            const bound_addr = net.Address{ .any = @as(*posix.sockaddr, @ptrCast(&bound)).* };
            return .{ .fd = fd, .port = bound_addr.getPort() };
        }

        const HttpResultBox = struct {
            done: bool = false,
            status: u16 = 0,
            body_len: usize = 0,
            body_matches: bool = false,
            err: ?anyerror = null,
        };

        fn httpCloseComplete(ctx: *anyopaque, result: HttpExecutor.RequestResult) void {
            const box: *HttpResultBox = @ptrCast(@alignCast(ctx));
            box.done = true;
            box.status = result.status;
            box.err = result.err;
            if (result.body) |body| {
                box.body_len = body.len;
                box.body_matches = std.mem.eql(u8, body, "hello world");
            }
        }

        pub fn roundTrip() !void {
            var io = try IO.init(testing.allocator, .{});
            defer io.deinit();

            const fds = try makeSocketpairNonBlocking();
            defer posix.close(fds[0]);
            defer posix.close(fds[1]);

            var counter = Counter{};

            // Park the recv first; it should EAGAIN and register for EPOLLIN.
            var recv_c = Completion{};
            try io.recv(.{ .fd = fds[1], .buf = &counter.recv_buf }, &recv_c, &counter, recvCb);
            try testing.expectEqual(@as(u32, 0), counter.received);

            // Now submit a send. The readiness backend reports the send completion
            // from tick(), so callers observe async ordering like io_uring even when
            // the socket is already writable.
            var send_c = Completion{};
            try io.send(.{ .fd = fds[0], .buf = "epoll-mvp" }, &send_c, &counter, sendCb);

            try testing.expectEqual(0, counter.sent);
            var attempts: u32 = 0;
            while ((counter.sent < 1 or counter.received < 1) and attempts < 100) : (attempts += 1) {
                try io.tick(1);
            }
            try testing.expectEqual(@as(u32, 1), counter.sent);
            try testing.expectEqual(@as(u32, 1), counter.received);
            try testing.expectEqual(@as(usize, 9), counter.bytes_sent);
            try testing.expectEqual(@as(usize, 9), counter.bytes_received);
            try testing.expectEqualStrings("epoll-mvp", counter.recv_buf[0..9]);
        }

        pub fn closeParkedSend() !void {
            var io = try IO.init(testing.allocator, .{});
            defer io.deinit();

            const fds = try makeSocketpairNonBlocking();
            defer posix.close(fds[1]);

            var counter = Counter{};
            var send_c = Completion{};
            try io.send(.{ .fd = fds[0], .buf = "pending-close" }, &send_c, &counter, sendCb);
            try testing.expectEqual(@as(u32, 0), counter.sent);

            io.closeSocket(fds[0]);

            try testing.expectEqual(@as(u32, 1), counter.sent);
            try testing.expectEqual(error.OperationCanceled, counter.last_send_err.?);
        }

        pub fn sendInOrder() !void {
            var io = try IO.init(testing.allocator, .{});
            defer io.deinit();

            const fds = try makeSocketpairNonBlocking();
            defer posix.close(fds[0]);
            defer posix.close(fds[1]);

            var counter = Counter{};
            var first_send = Completion{};
            var second_send = Completion{};

            try io.send(.{ .fd = fds[0], .buf = "alpha" }, &first_send, &counter, sendCb);
            try io.send(.{ .fd = fds[0], .buf = "beta" }, &second_send, &counter, sendCb);

            var attempts: u32 = 0;
            while (counter.sent < 2 and attempts < 100) : (attempts += 1) {
                try io.tick(1);
            }

            try testing.expectEqual(@as(u32, 2), counter.sent);
            try testing.expectEqual(@as(usize, 9), counter.bytes_sent);
            try testing.expectEqual(@as(?anyerror, null), counter.last_send_err);

            var got: [16]u8 = undefined;
            const n = try posix.read(fds[1], &got);
            try testing.expectEqual(@as(usize, 9), n);
            try testing.expectEqualStrings("alphabeta", got[0..n]);
        }

        pub fn rearmAfterClose() !void {
            var io = try IO.init(testing.allocator, .{});
            defer io.deinit();

            const fds = try makeSocketpairNonBlocking();
            var writer_open = true;
            defer if (writer_open) posix.close(fds[0]);
            defer posix.close(fds[1]);

            var ctx = RecvThenEof{};
            var recv_c = Completion{};
            try io.recv(.{ .fd = fds[1], .buf = &ctx.buf }, &recv_c, &ctx, recvThenEofCb);

            const n = try posix.write(fds[0], "hello");
            try testing.expectEqual(@as(usize, 5), n);
            posix.close(fds[0]);
            writer_open = false;

            var attempts: u32 = 0;
            while (ctx.calls < 2 and attempts < 100) : (attempts += 1) {
                try io.tick(1);
            }

            try testing.expectEqual(@as(u32, 2), ctx.calls);
            try testing.expectEqual(@as(?anyerror, null), ctx.err);
            try testing.expectEqual(@as(usize, 5), ctx.first_bytes);
            try testing.expectEqualStrings("hello", ctx.buf[0..5]);
            try testing.expectEqual(@as(usize, 0), ctx.second_bytes);
        }

        pub fn closeDelimitedResponse() !void {
            var io = try IO.init(testing.allocator, .{});
            defer io.deinit();

            const listen = try createHttpListenSocket();
            defer posix.close(listen.fd);

            const executor = try HttpExecutor.create(testing.allocator, &io, .{});
            defer executor.destroy();
            var url_buf: [128]u8 = undefined;
            const url = try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/announce", .{listen.port});
            var result = HttpResultBox{};
            _ = try executor.submit(try HttpExecutor.Job.init(&result, httpCloseComplete, try varuna.net.Url.parse(url)));

            // Serve the request on the same thread. EOF is the only end-of-body marker.
            var client: ?posix.fd_t = null;
            defer if (client) |fd| posix.close(fd);
            var request: [1024]u8 = undefined;
            var replied = false;
            var used: usize = 0;
            const deadline = Clock.realClock().nowNs() + 5 * std.time.ns_per_s;
            while (!result.done and Clock.realClock().nowNs() < deadline) {
                executor.tick();
                try io.tick(0);
                if (result.done or replied) continue;
                if (client == null) {
                    client = posix.accept(listen.fd, null, null, posix.SOCK.CLOEXEC | posix.SOCK.NONBLOCK) catch |err| switch (err) {
                        error.WouldBlock => continue,
                        else => return err,
                    };
                }
                const fd = client.?;
                const n = posix.recv(fd, request[used..], 0) catch |err| switch (err) {
                    error.WouldBlock => continue,
                    else => return err,
                };
                if (n == 0) return error.UnexpectedEndOfStream;
                used += n;
                if (std.mem.find(u8, request[0..used], "\r\n\r\n") == null) continue;
                const reply = "HTTP/1.1 200 OK\r\nConnection: close\r\n\r\nhello world";
                try testing.expectEqual(reply.len, try posix.send(fd, reply, 0));
                posix.close(fd);
                client = null;
                replied = true;
            }

            try testing.expect(result.done);
            try testing.expectEqual(@as(?anyerror, null), result.err);
            try testing.expectEqual(@as(u16, 200), result.status);
            try testing.expectEqual(@as(usize, "hello world".len), result.body_len);
            try testing.expect(result.body_matches);
        }

        pub fn timerOrder() !void {
            var io = try IO.init(testing.allocator, .{});
            defer io.deinit();

            const Order = struct {
                last_deadline: u64 = 0,
                count: usize = 0,
                in_order: bool = true,

                const Timer = struct { order: *OrderState, deadline: u64, completion: Completion = .{} };
                const OrderState = @This();

                fn record(ud: ?*anyopaque, _: *Completion, result: Result) CallbackAction {
                    const timer: *Timer = @ptrCast(@alignCast(ud.?));
                    const self = timer.order;
                    result.timeout catch unreachable;
                    if (timer.deadline < self.last_deadline) self.in_order = false;
                    self.last_deadline = timer.deadline;
                    self.count += 1;
                    return .disarm;
                }
            };
            var order: Order = .{};
            var timers: [3]Order.Timer = undefined;
            for (&timers, [_]u64{ 2, 1, 3 }) |*timer, ms| {
                const ns = ms * std.time.ns_per_ms;
                timer.* = .{ .order = &order, .deadline = undefined };
                try io.timeout(.{ .ns = ns }, &timer.completion, timer, Order.record);
                // Each submission samples the clock. Preemption can change the order.
                timer.deadline = io.cached_now_ns + ns;
            }
            while (order.count < timers.len) try io.tick(1);
            try testing.expect(order.in_order);
        }

        pub fn cancelRecv() !void {
            var io = try IO.init(testing.allocator, .{});
            defer io.deinit();

            const fds = try makeSocketpairNonBlocking();
            defer posix.close(fds[0]);
            defer posix.close(fds[1]);

            var counter = Counter{};
            var recv_buf: [16]u8 = undefined;
            var recv_c = Completion{};
            var cancel_c = Completion{};

            try io.recv(.{ .fd = fds[0], .buf = &recv_buf }, &recv_c, &counter, recvCb);
            try testing.expectEqual(@as(u32, 0), counter.received);

            try io.cancel(.{ .target = &recv_c }, &cancel_c, &counter, cancelCb);

            try testing.expectEqual(@as(u32, 1), counter.received);
            try testing.expectEqual(@as(u32, 1), counter.cancel_count);
            try testing.expectEqual(@as(?anyerror, error.OperationCanceled), counter.last_recv_err);
        }

        /// A submission that fails for lack of memory must leave its
        /// completion free, so that the caller can submit it again.
        pub fn resubmitAfterNoMemory() !void {
            const Kind = enum { timeout, recv, poll };
            const Fired = struct {
                count: u32 = 0,
                failed: bool = false,

                fn done(ud: ?*anyopaque, _: *Completion, result: Result) CallbackAction {
                    const self: *@This() = @ptrCast(@alignCast(ud.?));
                    self.count += 1;
                    switch (result) {
                        .timeout => |r| r catch {
                            self.failed = true;
                        },
                        .recv => |r| self.failed = (r catch 0) != 1,
                        .poll => |r| _ = r catch {
                            self.failed = true;
                        },
                        else => self.failed = true,
                    }
                    return .disarm;
                }
            };
            inline for (comptime std.enums.values(Kind)) |kind| {
                var failing: testing.FailingAllocator = .init(testing.allocator, .{});
                // No room for timers, so that the first one allocates.
                var io = try IO.init(failing.allocator(), .{ .max_completions = 0 });
                defer io.deinit();
                const fds = try makeSocketpairNonBlocking();
                defer posix.close(fds[0]);
                defer posix.close(fds[1]);

                var fired: Fired = .{};
                var buf: [1]u8 = undefined;
                var c: Completion = .{};
                for ([_]bool{ true, false }) |no_memory| {
                    failing.fail_index = if (no_memory) failing.alloc_index else std.math.maxInt(usize);
                    const submitted = switch (kind) {
                        .timeout => io.timeout(.{ .ns = 1 }, &c, &fired, Fired.done),
                        .recv => io.recv(.{ .fd = fds[1], .buf = &buf }, &c, &fired, Fired.done),
                        .poll => io.poll(.{ .fd = fds[1], .events = posix.POLL.IN }, &c, &fired, Fired.done),
                    };
                    if (no_memory) try testing.expectError(error.OutOfMemory, submitted) else try submitted;
                }
                try testing.expectEqual(1, try posix.write(fds[0], "x"));
                while (fired.count == 0) try io.tick(1);
                try testing.expectEqual(1, fired.count);
                try testing.expect(!fired.failed);
            }
        }

        pub fn nonblockingSocket() !void {
            var io = try IO.init(testing.allocator, .{});
            defer io.deinit();

            try testing.expect(io.epoll_fd >= 0);
            try testing.expect(io.wakeup_fd >= 0);

            const Box = struct {
                result: ?Result = null,

                fn completed(ud: ?*anyopaque, _: *Completion, result: Result) CallbackAction {
                    const self: *@This() = @ptrCast(@alignCast(ud.?));
                    std.debug.assert(self.result == null);
                    self.result = result;
                    return .disarm;
                }
            };
            var box: Box = .{};
            var c: Completion = .{};
            try io.socket(.{ .domain = posix.AF.INET, .sock_type = posix.SOCK.STREAM, .protocol = 0 }, &c, &box, Box.completed);
            while (box.result == null) try io.tick(1);
            const fd = try box.result.?.socket;
            defer posix.close(fd);
            const flags = try posix.fcntl(fd, posix.F.GETFL, 0);
            try testing.expect(flags & posix.SOCK.NONBLOCK != 0);
        }

        /// A callback that re-enters `tick` must trip the `in_tick` guard
        /// immediately instead of clobbering the batch on `tick`'s stack.
        pub fn reentrantTickPanics() !void {
            const Nested = struct {
                io: *IO,

                fn callback(ud: ?*anyopaque, _: *Completion, _: Result) CallbackAction {
                    const self: *@This() = @ptrCast(@alignCast(ud.?));
                    self.io.tick(0) catch {};
                    return .disarm;
                }

                fn run() !void {
                    var io = try IO.init(testing.allocator, .{});
                    defer io.deinit();
                    var nested: @This() = .{ .io = &io };
                    var c: Completion = .{};
                    try io.timeout(.{ .ns = 1 }, &c, &nested, callback);
                    try io.tick(1);
                }
            };
            try expectChildPanic(Nested.run, "reached unreachable code");
        }
    };
}

fn expectChildPanic(comptime run: fn () anyerror!void, message: []const u8) !void {
    const pipe = try posix.pipe();
    const pid = std.c.fork();
    if (pid < 0) return error.SkipZigTest;
    if (pid == 0) {
        _ = std.c.dup2(pipe[1], 2);
        posix.close(pipe[0]);
        posix.close(pipe[1]);
        run() catch std.c._exit(2);
        std.c._exit(0);
    }
    posix.close(pipe[1]);
    defer posix.close(pipe[0]);
    var output: [4096]u8 = undefined;
    var len: usize = 0;
    while (true) {
        var chunk: [4096]u8 = undefined;
        const n = try posix.read(pipe[0], &chunk);
        if (n == 0) break;
        const kept = @min(n, output.len - len);
        @memcpy(output[len..][0..kept], chunk[0..kept]);
        len += kept;
    }
    var status: c_int = 0;
    try testing.expectEqual(pid, std.c.waitpid(pid, &status, 0));
    if (status == 2 << 8) return error.SkipZigTest;
    try testing.expect(status & 0x7f != 0); // ended by a signal
    try testing.expect(std.mem.indexOf(u8, output[0..len], message) != null);
}
