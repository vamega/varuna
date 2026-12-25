//! A request must stop using its buffers, and give its slot back, whatever
//! the server does. These tests drive the HTTP and UDP tracker executors, and
//! a web seed download, against real loopback servers that stall or answer
//! too late.

const std = @import("std");
const net = @import("net_compat");
const posix = @import("posix_compat");
const thread = @import("thread_compat");
const varuna = @import("varuna");

const backend = varuna.io.backend;
const udp = varuna.tracker.udp;
const EventLoop = varuna.io.event_loop.EventLoop;
const HttpExecutor = varuna.io.http_executor.HttpExecutor;
const PieceTracker = varuna.torrent.piece_tracker.PieceTracker;
const Random = varuna.runtime.random.Random;
const Session = varuna.torrent.session.Session;
const UdpTrackerExecutor = varuna.tracker.udp_executor.UdpTrackerExecutor;
const WebSeedManager = varuna.net.web_seed.WebSeedManager;

const testing = std.testing;

/// Ticks to wait for something that must happen, about a millisecond each.
const patience = 5000;
/// Ticks that give something that must not happen the chance to.
const settle_ticks = 20;

const Server = struct {
    fd: posix.fd_t,
    port: u16,

    fn init(sock_type: u32) !Server {
        const fd = try posix.socket(posix.AF.INET, sock_type | posix.SOCK.CLOEXEC | posix.SOCK.NONBLOCK, 0);
        errdefer posix.close(fd);
        const any = net.Address.initIp4(.{ 127, 0, 0, 1 }, 0);
        try posix.bind(fd, &any.any, any.getOsSockLen());
        if (sock_type == posix.SOCK.STREAM) try posix.listen(fd, 8);
        var bound = any;
        var len: posix.socklen_t = @sizeOf(net.Address);
        try posix.getsockname(fd, &bound.any, &len);
        return .{ .fd = fd, .port = bound.getPort() };
    }

    fn deinit(self: Server) void {
        posix.close(self.fd);
    }
};

fn Harness(comptime Executor: type) type {
    return struct {
        io: *backend.RealIO,
        executor: *Executor,

        const Self = @This();

        fn tick(self: Self) !void {
            self.executor.tick();
            try self.io.tick(0);
            thread.sleep(std.time.ns_per_ms);
        }

        /// Accept a connection and read the start of its request.
        fn acceptRequest(self: Self, server: Server) !posix.fd_t {
            for (0..patience) |_| {
                try self.tick();
                const conn = posix.accept(server.fd, null, null, posix.SOCK.NONBLOCK) catch continue;
                errdefer posix.close(conn);
                for (0..patience) |_| {
                    var buf: [2048]u8 = undefined;
                    if (posix.recv(conn, &buf, 0)) |_| return conn else |_| try self.tick();
                }
            }
            return error.TestTimedOut;
        }

        /// Destroy the executor, then run the loop as its owner would.
        fn deinit(self: Self) void {
            self.executor.destroy();
            for (0..settle_ticks) |_| self.io.tick(0) catch {};
            self.io.deinit();
        }
    };
}

const Outcome = struct {
    calls: u32 = 0,
    err: ?anyerror = null,
    status: u16 = 0,

    fn http(ctx: *anyopaque, result: HttpExecutor.RequestResult) void {
        const self: *Outcome = @ptrCast(@alignCast(ctx));
        self.* = .{ .calls = self.calls + 1, .err = result.err, .status = result.status };
    }

    fn udpDone(ctx: *anyopaque, result: UdpTrackerExecutor.RequestResult) void {
        const self: *Outcome = @ptrCast(@alignCast(ctx));
        self.* = .{ .calls = self.calls + 1, .err = result.err };
    }

    fn wait(self: *const Outcome, harness: anytype) !void {
        for (0..patience) |_| {
            if (self.calls > 0) return;
            try harness.tick();
        }
        return error.TestTimedOut;
    }
};

fn httpJob(outcome: *Outcome, url: []const u8, target: ?[]u8) HttpExecutor.Job {
    var job = HttpExecutor.Job{
        .context = outcome,
        .on_complete = Outcome.http,
        .url_len = @intCast(url.len),
        .host_len = "127.0.0.1".len,
        .target_buf = target,
    };
    @memcpy(job.url[0..url.len], url);
    @memcpy(job.host[0..job.host_len], "127.0.0.1");
    return job;
}

fn announceJob(outcome: *Outcome, host: []const u8, port: u16) !UdpTrackerExecutor.Job {
    var job = UdpTrackerExecutor.Job{
        .context = outcome,
        .on_complete = Outcome.udpDone,
        .port = port,
        .info_hash = @splat(1),
        .peer_id = @splat(2),
    };
    try job.setHost(host);
    return job;
}

const HttpHarness = Harness(HttpExecutor);
const UdpHarness = Harness(UdpTrackerExecutor);

fn initHttp(io: *backend.RealIO) !HttpHarness {
    io.* = backend.initWithCapacity(testing.allocator, 64) catch return error.SkipZigTest;
    errdefer io.deinit();
    return .{ .io = io, .executor = try HttpExecutor.create(testing.allocator, io, .{ .max_concurrent = 1 }) };
}

fn initUdp(io: *backend.RealIO, random: *Random) !UdpHarness {
    io.* = backend.initWithCapacity(testing.allocator, 64) catch return error.SkipZigTest;
    errdefer io.deinit();
    return .{ .io = io, .executor = try UdpTrackerExecutor.create(testing.allocator, io, random, .{ .max_slots = 1 }) };
}

fn waitForRecv(h: UdpHarness) !void {
    for (0..patience) |_| {
        if (h.executor.slots[0].recv_in_flight) return;
        try h.tick();
    }
    return error.TestTimedOut;
}

/// Answer the connect and the announce of one BEP 15 request.
fn serveAnnounce(h: UdpHarness, server: Server, outcome: *const Outcome) !void {
    for (0..patience) |_| {
        if (outcome.calls > 0) return;
        try h.tick();
        var buf: [256]u8 = undefined;
        var from: net.Address = undefined;
        var from_len: posix.socklen_t = @sizeOf(net.Address);
        if (std.c.recvfrom(server.fd, &buf, buf.len, 0, &from.any, &from_len) < 0) continue;
        const action = std.mem.readInt(u32, buf[8..12], .big);
        var reply: [20]u8 = @splat(0);
        std.mem.writeInt(u32, reply[0..4], action, .big);
        @memcpy(reply[4..8], buf[12..16]); // transaction id
        const len: usize = if (action == 0) 16 else 20;
        _ = std.c.sendto(server.fd, &reply, len, 0, &from.any, from_len);
    }
    return error.TestTimedOut;
}

test "a timed-out HTTP request reports at once and leaves its slot usable" {
    const server = try Server.init(posix.SOCK.STREAM);
    defer server.deinit();
    var io: backend.RealIO = undefined;
    const h = try initHttp(&io);
    defer h.deinit();

    var url_buf: [64]u8 = undefined;
    const url = try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/x", .{server.port});

    var target: [4]u8 = "keep".*;
    var stalled = Outcome{};
    _ = try h.executor.submit(httpJob(&stalled, url, &target));
    const conn = try h.acceptRequest(server);
    defer posix.close(conn);

    h.executor.slots[0].deadline = 0;
    h.executor.tick();
    try testing.expectEqual(@as(?anyerror, error.RequestTimedOut), stalled.err);
    var healthy = Outcome{};
    _ = try h.executor.submit(httpJob(&healthy, url, null));

    // The late answer must reach neither the finished request nor its successor.
    _ = posix.send(conn, "HTTP/1.1 404 No\r\nContent-Length: 4\r\n\r\nlate", posix.MSG.NOSIGNAL) catch 0;
    const conn2 = try h.acceptRequest(server);
    defer posix.close(conn2);
    _ = try posix.send(conn2, "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok", 0);
    try healthy.wait(h);

    try testing.expectEqual(@as(?anyerror, null), healthy.err);
    try testing.expectEqual(@as(u16, 200), healthy.status);
    try testing.expectEqual(@as(u32, 1), stalled.calls);
    try testing.expectEqualStrings("keep", &target);
}

test "a request on a pooled connection that the server closed is sent once more" {
    const server = try Server.init(posix.SOCK.STREAM);
    defer server.deinit();
    const other = try Server.init(posix.SOCK.STREAM);
    defer other.deinit();
    var io: backend.RealIO = undefined;
    const h = try initHttp(&io);
    defer h.deinit();
    var url_buf: [64]u8 = undefined;
    const url = try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/x", .{server.port});
    var other_buf: [64]u8 = undefined;
    const other_url = try std.fmt.bufPrint(&other_buf, "http://127.0.0.1:{d}/x", .{other.port});

    const Case = struct { method: []const u8, answer_again: bool, requests: u32, err: ?anyerror };
    for ([_]Case{
        .{ .method = "GET", .answer_again = true, .requests = 1, .err = null },
        .{ .method = "GET", .answer_again = false, .requests = 1, .err = error.ConnectionClosed },
        // Nobody knows whether the server acted on it.
        .{ .method = "POST", .answer_again = true, .requests = 0, .err = error.ConnectionClosed },
    }) |case| {
        var first = Outcome{};
        _ = try h.executor.submit(httpJob(&first, url, null));
        const conn = try h.acceptRequest(server);
        _ = try posix.send(conn, "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok", 0);
        try first.wait(h);
        // Only the end of the stream tells the client, after it has sent.
        _ = std.c.shutdown(conn, std.posix.SHUT.WR);
        defer posix.close(conn);

        // The slot must not remember the address of this server.
        var between = Outcome{};
        _ = try h.executor.submit(httpJob(&between, other_url, null));
        const other_conn = try h.acceptRequest(other);
        defer posix.close(other_conn);
        _ = try posix.send(other_conn, "HTTP/1.1 200 OK\r\nContent-Length: 0\r\nConnection: close\r\n\r\n", 0);
        try between.wait(h);

        var second = Outcome{};
        var job = httpJob(&second, url, null);
        try job.setMethodOn(case.method);
        _ = try h.executor.submit(job);
        var requests: u32 = 0;
        for (0..patience) |_| {
            if (second.calls > 0) break;
            try h.tick();
            const again = posix.accept(server.fd, null, null, posix.SOCK.NONBLOCK) catch continue;
            defer posix.close(again);
            requests += 1;
            var buf: [2048]u8 = undefined;
            while (true) {
                _ = posix.recv(again, &buf, 0) catch {
                    try h.tick();
                    continue;
                };
                break;
            }
            if (case.answer_again) _ = try posix.send(again, "HTTP/1.1 204 No\r\nContent-Length: 0\r\nConnection: close\r\n\r\n", 0);
        }
        try testing.expectEqual(@as(u32, 1), second.calls);
        try testing.expectEqual(case.requests, requests);
        try testing.expectEqual(case.err, second.err);
        if (case.err == null) try testing.expectEqual(@as(u16, 204), second.status);
    }
}

test "response bodies are decoded, bounded and checked" {
    const server = try Server.init(posix.SOCK.STREAM);
    defer server.deinit();
    var url_buf: [64]u8 = undefined;
    const url = try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/x", .{server.port});

    const Capture = struct {
        outcome: Outcome = .{},
        body: [16]u8 = undefined,
        len: usize = 0,
        fn done(ctx: *anyopaque, result: HttpExecutor.RequestResult) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            const body = result.body orelse "";
            @memcpy(self.body[0..body.len], body);
            self.len = body.len;
            Outcome.http(&self.outcome, result);
        }
    };
    const chunked = "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n";
    const Case = struct { reply: []const u8, body: []const u8 = "", err: ?anyerror = null, reused: bool = false, method: []const u8 = "GET" };
    for ([_]Case{
        .{ .reply = chunked ++ "\r\n3\r\nabc\r\n2;x=y\r\nde\r\n0\r\nT: 1\r\n\r\n", .body = "abcde", .reused = true },
        .{ .reply = chunked ++ "\r\n3\r\nabc\r\n0\r\n\r\nHTTP/1.1 666 No", .body = "abc" },
        .{ .reply = chunked ++ "Content-Length: 1\r\n\r\n3\r\nabc\r\n0\r\n\r\n", .err = error.InvalidHttpMessage },
        .{ .reply = chunked ++ "\r\n3\r\nabc\r\n0\r\n", .err = error.UnexpectedEndOfStream },
        .{ .reply = "HTTP/1.1 200 OK\r\nContent-Length: 3\r\nContent-Length: 3\r\n\r\nabc", .err = error.InvalidHttpMessage },
        .{ .reply = "HTTP/1.1 103 Early Hints\r\n\r\nHTTP/1.1 200 OK\r\nContent-Length: 3\r\n\r\nabc", .body = "abc", .reused = true },
        .{ .reply = "HTTP/1.0 200 OK\r\nContent-Length: 3\r\n\r\nabc", .body = "abc" },
        .{ .reply = "HTTP/1.1 200 OK\r\nContent-Length: 500\r\n\r\n", .method = "HEAD", .reused = true },
        .{ .reply = "HTTP/1.1 204 No Content\r\n\r\n", .reused = true },
        .{ .reply = "HTTP/1.1 304 Not Modified\r\nContent-Length: 45\r\n\r\n", .reused = true },
        .{ .reply = "HTTP/1.1 200 OK\r\nContent-Length: 1\r\nConnection: keep-alive, close\r\n\r\nx", .body = "x" },
        .{ .reply = chunked ++ "\r\n5\r\nabc", .err = error.UnexpectedEndOfStream },
        .{ .reply = chunked ++ "\r\n3\r\nabcde\r\n0\r\n\r\n", .err = error.InvalidChunkedBody },
        .{ .reply = chunked ++ "\r\n11111111111111111\r\n", .err = error.InvalidChunkedBody },
        .{ .reply = "HTTP/1.1 200 OK\r\nTransfer-Encoding: gzip, chunked\r\n\r\n0\r\n\r\n", .err = error.UnsupportedTransferEncoding },
        .{ .reply = "HTTP/1.1 200 OK\r\nContent-Length: 3\r\n\r\nabcHTTP/1.1 666 No", .body = "abc" },
        .{ .reply = "HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\nabc", .err = error.UnexpectedEndOfStream },
        .{ .reply = "HTTP/1.1 200 OK\r\n\r\nabc", .body = "abc" },
    }) |case| {
        var target: [8]u8 = @splat('-');
        // The same reply, for a body in memory and for one in the buffer of the caller.
        for ([_]?[]u8{ null, &target }) |into| {
            // Every case expects a fresh accept. A previous response can
            // leave a pooled socket that the test server has already closed.
            var io: backend.RealIO = undefined;
            const h = try initHttp(&io);
            defer h.deinit();
            var capture = Capture{};
            var job = httpJob(&capture.outcome, url, into);
            try job.setMethodOn(case.method);
            job.context = &capture;
            job.on_complete = Capture.done;
            _ = try h.executor.submit(job);
            const conn = try h.acceptRequest(server);
            defer posix.close(conn);
            _ = try posix.send(conn, case.reply, 0);
            _ = std.c.shutdown(conn, std.posix.SHUT.WR);
            try capture.outcome.wait(h);
            try testing.expectEqual(case.err, capture.outcome.err);
            var pooled: u32 = 0;
            for (h.executor.pool.entries) |entry| pooled += @intFromBool(entry.fd >= 0);
            try testing.expectEqual(@intFromBool(case.reused), pooled);
            if (case.err != null) continue;
            const got = if (into != null) target[0..case.body.len] else capture.body[0..capture.len];
            try testing.expectEqualStrings(case.body, got);
        }
        if (case.err == null) try testing.expectEqual(@as(u8, '-'), target[case.body.len]);
    }

    // A server that never stops does not fill the memory.
    var io: backend.RealIO = undefined;
    const h = try initHttp(&io);
    defer h.deinit();
    var capture = Outcome{};
    _ = try h.executor.submit(httpJob(&capture, url, null));
    const conn = try h.acceptRequest(server);
    defer posix.close(conn);
    _ = try posix.send(conn, chunked ++ "\r\nffffffffffffffff\r\n", 0);
    const block: [65536]u8 = @splat('x');
    var sent: usize = 0;
    while (capture.calls == 0 and sent < 4 * (HttpExecutor.Config{}).max_response_size) {
        sent += posix.send(conn, &block, posix.MSG.NOSIGNAL) catch 0;
        h.executor.tick();
        try io.tick(0);
    }
    try testing.expectEqual(@as(?anyerror, error.ResponseTooLarge), capture.err);
}

test "requests that fail before any I/O still report and free their slot" {
    {
        var io: backend.RealIO = undefined;
        const h = try initHttp(&io);
        defer h.deinit();
        for (0..2) |_| {
            var outcome = Outcome{};
            try testing.expectError(error.InvalidUrl, h.executor.submit(httpJob(&outcome, "http://127.0.0.1:port/", null)));
            try h.tick();
            try testing.expectEqual(@as(u32, 0), outcome.calls);
        }
    }
    // Only the default DNS backend offers a way to fail at once.
    if (!@hasField(@FieldType(UdpTrackerExecutor, "dns_resolver"), "pool")) return;
    {
        var io: backend.RealIO = undefined;
        var random = Random.simRandom(1);
        const h = try initUdp(&io, &random);
        defer h.deinit();
        h.executor.dns_resolver.pool.shutdown = true;
        for (0..2) |_| {
            var outcome = Outcome{};
            _ = try h.executor.submit(try announceJob(&outcome, "tracker.invalid", 1));
            try outcome.wait(h);
            try testing.expectEqual(@as(?anyerror, error.DnsResolutionFailed), outcome.err);
        }
    }
}

test "a UDP tracker that never answers does not keep its slot" {
    const silent = try Server.init(posix.SOCK.DGRAM);
    defer silent.deinit();
    const server = try Server.init(posix.SOCK.DGRAM);
    defer server.deinit();
    var io: backend.RealIO = undefined;
    var random = Random.simRandom(1);
    const h = try initUdp(&io, &random);
    defer h.deinit();

    var timed_out = Outcome{};
    _ = try h.executor.submit(try announceJob(&timed_out, "127.0.0.1", silent.port));
    try waitForRecv(h);
    h.executor.slots[0].deadline = 0;
    h.executor.tick();
    try testing.expectEqual(@as(?anyerror, error.TrackerTimeout), timed_out.err);
    for (0..settle_ticks) |_| try h.tick();

    var healthy = Outcome{};
    _ = try h.executor.submit(try announceJob(&healthy, "127.0.0.1", server.port));
    try serveAnnounce(h, server, &healthy);
    try testing.expectEqual(@as(?anyerror, null), healthy.err);
}

test "a UDP tracker that starts after the first packet is still heard" {
    // Reserve a port with nothing listening, so the first packet is refused.
    var server = try Server.init(posix.SOCK.DGRAM);
    const port = server.port;
    server.deinit();

    var io: backend.RealIO = undefined;
    var random = Random.simRandom(1);
    const h = try initUdp(&io, &random);
    defer h.deinit();

    var outcome = Outcome{};
    _ = try h.executor.submit(try announceJob(&outcome, "127.0.0.1", port));
    for (0..settle_ticks) |_| try h.tick();
    try testing.expectEqual(@as(u32, 0), outcome.calls);

    server.fd = try posix.socket(posix.AF.INET, posix.SOCK.DGRAM | posix.SOCK.CLOEXEC | posix.SOCK.NONBLOCK, 0);
    defer server.deinit();
    const addr = net.Address.initIp4(.{ 127, 0, 0, 1 }, port);
    try posix.bind(server.fd, &addr.any, addr.getOsSockLen());

    h.executor.slots[0].last_send_time = 0; // the retransmit is due
    try serveAnnounce(h, server, &outcome);
    try testing.expectEqual(@as(?anyerror, null), outcome.err);
}

test "a socket that is created after its request ended is closed" {
    const silent = try Server.init(posix.SOCK.DGRAM);
    defer silent.deinit();
    var random = Random.simRandom(1);
    {
        var io: backend.RealIO = undefined;
        const h = try initHttp(&io);
        defer h.deinit();
        var outcome = Outcome{};
        try expectSocketClosed(h, &outcome, httpJob(&outcome, "http://127.0.0.1:1/", null));
    }
    {
        var io: backend.RealIO = undefined;
        const h = try initUdp(&io, &random);
        defer h.deinit();
        var outcome = Outcome{};
        try expectSocketClosed(h, &outcome, try announceJob(&outcome, "127.0.0.1", silent.port));
    }
}

test "destroying a metadata fetch while it opens a socket closes the socket" {
    var io = backend.initWithCapacity(testing.allocator, 16) catch return error.SkipZigTest;
    defer io.deinit();
    const lowest_free_fd = try nextFd();
    const peer = net.Address.initIp4(.{ 127, 0, 0, 1 }, 1);
    const fetch = try varuna.io.metadata_handler.AsyncMetadataFetch.create(testing.allocator, &io, @splat(1), @splat(2), 6881, false, &.{peer}, null, null);
    fetch.start();
    fetch.destroy();
    for (0..settle_ticks) |_| {
        try io.tick(0);
        thread.sleep(std.time.ns_per_ms);
    }
    try testing.expectEqual(lowest_free_fd, try nextFd());
}

fn expectSocketClosed(h: anytype, outcome: *Outcome, job: anytype) !void {
    const lowest_free_fd = try nextFd();
    _ = try h.executor.submit(job);
    h.executor.tick(); // asks for the socket
    h.executor.slots[0].deadline = 0;
    h.executor.tick();
    try testing.expectEqual(@as(u32, 1), outcome.calls);
    for (0..settle_ticks) |_| try h.tick();
    try testing.expectEqual(lowest_free_fd, try nextFd());
    try testing.expect(h.executor.slots[0].state == .free);
}

fn nextFd() !posix.fd_t {
    const fd = try posix.socket(posix.AF.INET, posix.SOCK.DGRAM | posix.SOCK.CLOEXEC, 0);
    posix.close(fd);
    return fd;
}

test "destroying an executor with a request in flight is safe" {
    const server = try Server.init(posix.SOCK.STREAM);
    defer server.deinit();
    const silent = try Server.init(posix.SOCK.DGRAM);
    defer silent.deinit();
    {
        var io: backend.RealIO = undefined;
        const h = try initHttp(&io);
        var url_buf: [64]u8 = undefined;
        var outcome = Outcome{};
        _ = try h.executor.submit(httpJob(&outcome, try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/x", .{server.port}), null));
        const conn = try h.acceptRequest(server);
        defer posix.close(conn);
        h.executor.destroy();
        _ = posix.send(conn, "HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n", posix.MSG.NOSIGNAL) catch 0;
        for (0..settle_ticks) |_| try io.tick(0);
        io.deinit();
        try testing.expectEqual(@as(u32, 0), outcome.calls);
    }
    {
        var io: backend.RealIO = undefined;
        var random = Random.simRandom(1);
        const h = try initUdp(&io, &random);
        var outcome = Outcome{};
        _ = try h.executor.submit(try announceJob(&outcome, "127.0.0.1", silent.port));
        try waitForRecv(h);
        h.deinit();
        try testing.expectEqual(@as(u32, 0), outcome.calls);
    }
}

test "a web seed that answers after its timeout does not write into the freed piece" {
    const allocator = testing.allocator;
    const piece_len = 1024 * 1024;

    const server = try Server.init(posix.SOCK.STREAM);
    defer server.deinit();

    const torrent = std.fmt.comptimePrint("d8:announce14:http://tracker4:infod6:lengthi{d}e4:name5:x.bin" ++
        "12:piece lengthi{d}e6:pieces20:", .{ piece_len, piece_len }) ++ @as([20]u8, @splat('h')) ++ "ee";
    const session = try Session.load(allocator, torrent, "unused");
    defer session.deinit(allocator);

    var none = try varuna.bitfield.Bitfield.init(allocator, 1);
    defer none.deinit(allocator);
    var pieces = try PieceTracker.init(allocator, 1, piece_len, piece_len, &none, 0);
    defer pieces.deinit(allocator);

    var url_buf: [64]u8 = undefined;
    const url = try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/x.bin", .{server.port});

    var el = EventLoop.initBare(allocator, 0) catch return error.SkipZigTest;
    defer el.deinit();
    const executor = try EventLoop.HttpExecutor.create(allocator, &el.io, .{});
    defer executor.destroy();
    el.http_executor = executor;
    const torrent_id = try el.addTorrent(&session, &pieces, &.{-1}, @splat('p'));
    const seeds = try allocator.create(WebSeedManager); // owned by the event loop
    seeds.* = try WebSeedManager.init(allocator, &.{url}, "x.bin", false, session.metainfo.files, piece_len, piece_len);
    try el.setWebSeeds(torrent_id, seeds);

    const conn = for (0..patience) |_| {
        try tickLoop(&el);
        break posix.accept(server.fd, null, null, 0) catch continue;
    } else return error.TestTimedOut;
    defer posix.close(conn);
    for (0..settle_ticks) |_| try tickLoop(&el);

    // The piece may be requested more than once; time out every request.
    seeds.disable(0);
    for (0..patience) |_| {
        for (executor.slots) |*slot| slot.deadline = 0;
        try tickLoop(&el);
        for (&el.web_seed_slots) |*slot| {
            if (slot.state != .free) break;
        } else break;
    } else return error.TestTimedOut;

    // Without the fix the body lands in the buffer that was just freed.
    _ = posix.send(conn, "HTTP/1.1 206 P\r\nContent-Length: 1048576\r\n\r\n" ++ @as([1024]u8, @splat('x')), posix.MSG.NOSIGNAL) catch 0;
    for (0..settle_ticks) |_| try tickLoop(&el);
}

test "the web seed requests of a removed torrent end at once" {
    const allocator = testing.allocator;
    const piece_len = 1024 * 1024;
    const server = try Server.init(posix.SOCK.STREAM);
    defer server.deinit();
    const torrent = std.fmt.comptimePrint("d8:announce14:http://tracker4:infod6:lengthi{d}e4:name5:x.bin" ++
        "12:piece lengthi{d}e6:pieces20:", .{ piece_len, piece_len }) ++ @as([20]u8, @splat('h')) ++ "ee";
    const session = try Session.load(allocator, torrent, "unused");
    defer session.deinit(allocator);
    var none = try varuna.bitfield.Bitfield.init(allocator, 1);
    defer none.deinit(allocator);
    var pieces = try PieceTracker.init(allocator, 1, piece_len, piece_len, &none, 0);
    defer pieces.deinit(allocator);
    var url_buf: [64]u8 = undefined;
    const url = try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/x.bin", .{server.port});

    // The second time the program ends in the middle of the download.
    for ([_]bool{ true, false }) |remove| {
        var el = EventLoop.initBare(allocator, 0) catch return error.SkipZigTest;
        defer el.deinit();
        const executor = try EventLoop.HttpExecutor.create(allocator, &el.io, .{});
        defer executor.destroy();
        el.http_executor = executor;
        const torrent_id = try el.addTorrent(&session, &pieces, &.{-1}, @splat('p'));
        const seeds = try allocator.create(WebSeedManager); // owned by the event loop
        seeds.* = try WebSeedManager.init(allocator, &.{url}, "x.bin", false, session.metainfo.files, piece_len, piece_len);
        try el.setWebSeeds(torrent_id, seeds);

        const conn = for (0..patience) |_| {
            try tickLoop(&el);
            break posix.accept(server.fd, null, null, 0) catch continue;
        } else return error.TestTimedOut;
        defer posix.close(conn);
        _ = try posix.send(conn, "HTTP/1.1 206 P\r\nContent-Length: 1048576\r\n\r\n" ++ @as([1024]u8, @splat('x')), posix.MSG.NOSIGNAL);
        for (0..settle_ticks) |_| try tickLoop(&el);
        if (!remove) continue;

        el.removeTorrent(torrent_id);
        for (&el.web_seed_slots) |*slot| try testing.expectEqual(.free, slot.state);
        try testing.expect(pieces.claimSpecificPiece(0));
        pieces.releasePiece(0);
        for (0..settle_ticks) |_| try tickLoop(&el);
        for (executor.slots) |*slot| try testing.expectEqual(.free, slot.state);
        _ = posix.send(conn, &@as([1024]u8, @splat('x')), posix.MSG.NOSIGNAL) catch 0;
        for (0..settle_ticks) |_| try tickLoop(&el);
    }
}

fn tickLoop(el: *EventLoop) !void {
    try el.submitTimeout(std.time.ns_per_ms);
    try el.tick();
}

/// Cancels another request when its own is over.
const Canceller = struct {
    executor: *HttpExecutor,
    victim: HttpExecutor.Handle = undefined,
    outcome: Outcome = .{},

    fn done(ctx: *anyopaque, result: HttpExecutor.RequestResult) void {
        const self: *Canceller = @ptrCast(@alignCast(ctx));
        self.executor.cancel(self.victim);
        self.executor.cancel(result.handle); // over already
        Outcome.http(&self.outcome, result);
    }
};

test "a cancelled HTTP request never reports and never writes its buffer" {
    const server = try Server.init(posix.SOCK.STREAM);
    defer server.deinit();
    var io: backend.RealIO = undefined;
    const h = try initHttp(&io);
    defer h.deinit();
    const executor = h.executor;
    var url_buf: [64]u8 = undefined;
    const url = try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/x", .{server.port});

    var outcome = Outcome{};
    var target: [4]u8 = "keep".*;
    const job = httpJob(&outcome, url, &target);

    // Before the event loop has seen it.
    executor.cancel(try executor.submit(job));
    try h.tick();
    try testing.expect(executor.slots[0].state == .free);

    // While its socket is being created.
    const early = try executor.submit(job);
    executor.tick();
    try testing.expect(executor.slots[0].state != .free);
    executor.cancel(early);
    for (0..settle_ticks) |_| try h.tick();
    try testing.expect(executor.slots[0].state == .free);

    // While it waits for the answer, with a second one behind it.
    const running = try executor.submit(job);
    const conn = try h.acceptRequest(server);
    defer posix.close(conn);
    const waiting = try executor.submit(job);
    executor.tick();
    executor.cancel(waiting);
    executor.cancel(running);
    executor.cancel(running);
    _ = posix.send(conn, "HTTP/1.1 200 OK\r\nContent-Length: 4\r\n\r\nlate", posix.MSG.NOSIGNAL) catch 0;
    for (0..settle_ticks) |_| try h.tick();
    try testing.expect(executor.slots[0].state == .free);

    // From the callback of another request.
    var canceller = Canceller{ .executor = executor };
    var first = httpJob(&canceller.outcome, url, null);
    first.context = &canceller;
    first.on_complete = Canceller.done;
    _ = try executor.submit(first);
    canceller.victim = try executor.submit(job);
    const conn2 = try h.acceptRequest(server);
    defer posix.close(conn2);
    _ = try posix.send(conn2, "HTTP/1.1 200 OK\r\nContent-Length: 0\r\nConnection: close\r\n\r\n", 0);
    try canceller.outcome.wait(h);
    for (0..settle_ticks) |_| try h.tick();

    try testing.expectEqual(0, outcome.calls);
    try testing.expectEqualStrings("keep", &target);
    try testing.expectEqual(@as(?anyerror, null), canceller.outcome.err);
}

test "a cancelled UDP announce never reports, and the next one gets its slot" {
    const silent = try Server.init(posix.SOCK.DGRAM);
    defer silent.deinit();
    const server = try Server.init(posix.SOCK.DGRAM);
    defer server.deinit();
    var io: backend.RealIO = undefined;
    var random = Random.simRandom(1);
    const h = try initUdp(&io, &random);
    defer h.deinit();
    const executor = h.executor;

    var cancelled = Outcome{};
    const job = try announceJob(&cancelled, "127.0.0.1", silent.port);
    executor.cancel(try executor.submit(job));
    const early = try executor.submit(job);
    executor.tick();
    executor.cancel(early);
    for (0..settle_ticks) |_| try h.tick();

    const running = try executor.submit(job);
    try waitForRecv(h);
    const waiting = try executor.submit(job);
    var healthy = Outcome{};
    // It has to wait for the only slot; that is not an error.
    _ = try executor.submit(try announceJob(&healthy, "127.0.0.1", server.port));
    executor.tick();
    executor.cancel(waiting);
    executor.cancel(running);
    try serveAnnounce(h, server, &healthy);
    try testing.expectEqual(@as(?anyerror, null), healthy.err);
    try testing.expectEqual(0, cancelled.calls);
}
