//! The API server on `SimIO`, which stops a program that frees memory the
//! kernel still uses. `rpc_server_stress_test.zig` uses real sockets.

const std = @import("std");
const printReport = @import("logging").report;
const testing = std.testing;
const net = @import("net_compat");
const posix = @import("posix_compat");
const varuna = @import("varuna");

const ifc = varuna.io.io_interface;
const kernel_loans = varuna.io.kernel_loans;
const rpc = varuna.rpc.server;
const BodyStream = varuna.rpc.body_stream.BodyStream;
const SimIO = varuna.io.sim_io.SimIO;
const Server = rpc.ApiServerOf(SimIO);

/// Larger than what a simulated socket takes at once.
const body_size = 300 * 1024;

fn bigAnswer(allocator: std.mem.Allocator, _: rpc.Request) rpc.Response {
    const body = allocator.alloc(u8, body_size) catch return .{ .status = 500 };
    @memset(body, 'x');
    return .{ .body = body, .owned_body = body };
}

const Client = struct {
    fd: posix.fd_t,
    c: ifc.Completion = .{},
    recv: ifc.Completion = .{},
    buf: [4096]u8 = undefined,
    received: usize = 0,
    /// Everything that came, for tests that look at it. `testing.allocator` owns it.
    text: std.ArrayList(u8) = .empty,
    connected: bool = false,
    done: bool = false,
    leaving: bool = false,

    fn connect(self: *Client, io: *SimIO, port: u16) !void {
        try io.connect(.{ .fd = self.fd, .addr = .initIp4(.{ 127, 0, 0, 1 }, port) }, &self.c, self, onConnect);
        while (!self.connected) try io.tick(1);
    }

    fn onConnect(ud: ?*anyopaque, _: *ifc.Completion, result: ifc.Result) ifc.CallbackAction {
        const self: *Client = @ptrCast(@alignCast(ud.?));
        result.connect catch return .disarm;
        self.connected = true;
        return .disarm;
    }

    fn ignore(_: ?*anyopaque, _: *ifc.Completion, _: ifc.Result) ifc.CallbackAction {
        return .disarm;
    }

    fn onRecv(ud: ?*anyopaque, _: *ifc.Completion, result: ifc.Result) ifc.CallbackAction {
        const self: *Client = @ptrCast(@alignCast(ud.?));
        const n = result.recv catch 0;
        if (n == 0 or self.leaving) {
            self.done = true;
            return .disarm;
        }
        self.received += n;
        self.text.appendSlice(testing.allocator, self.buf[0..n]) catch @panic("out of memory");
        return .rearm;
    }
};

const Socket = struct {
    fd: ?posix.fd_t = null,

    fn done(ud: ?*anyopaque, _: *ifc.Completion, result: ifc.Result) ifc.CallbackAction {
        const self: *Socket = @ptrCast(@alignCast(ud.?));
        self.fd = result.socket catch unreachable;
        return .disarm;
    }

    fn open(io: *SimIO) !posix.fd_t {
        var self: Socket = .{};
        var c: ifc.Completion = .{};
        try io.socket(.{ .domain = posix.AF.INET, .sock_type = posix.SOCK.STREAM, .protocol = 0 }, &c, &self, done);
        while (self.fd == null) try io.tick(1);
        return self.fd.?;
    }
};

fn putOff(_: std.mem.Allocator, _: rpc.Request) rpc.Response {
    return .{ .again = true };
}

const Stage = enum { listening, receiving, answering, pausing };

/// Ends the server in the given stage. Nothing may use its memory afterwards,
/// not even the event loop, which ticks on while the daemon shuts down.
fn endServer(stage: Stage, seed: u64) !void {
    var loans: kernel_loans.LoanCheckingAllocator = .{ .child = testing.allocator };
    const a = loans.allocator();
    var io = try SimIO.init(testing.allocator, .{ .seed = seed });
    defer io.deinit();

    const server = try a.create(Server);
    server.* = Server.init(a, &io, "127.0.0.1", 0) catch |err| {
        a.destroy(server);
        return err;
    };
    server.setHandler(if (stage == .pausing) putOff else bigAnswer);
    const port = io.localAddress(server.listenFd()).?.getPort();
    try server.submitAccept();

    const client = try testing.allocator.create(Client);
    defer testing.allocator.destroy(client);
    client.* = .{ .fd = try Socket.open(&io) };
    if (stage != .listening) {
        try client.connect(&io, port);
        const request = "GET / HTTP/1.1\r\nHost: x\r\n\r\n";
        const sent = if (stage == .receiving) request[0..20] else request;
        try io.send(.{ .fd = client.fd, .buf = sent }, &client.c, null, Client.ignore);
        // Nobody reads the answer, so the server cannot finish it.
        for (0..40) |_| try io.tick(1);
    }

    // The kernel may have no room for a cancel at first.
    io.config.hostility.submit_failure = 0.5;
    server.deinit();
    io.config.hostility.submit_failure = 0;
    a.destroy(server);
    io.closeSocket(client.fd);
    for (0..40) |_| try io.tick(0);
}

test "nothing uses the server after deinit" {
    for (std.enums.values(Stage)) |stage| {
        for (0..32) |seed| {
            endServer(stage, seed) catch |err| {
                printReport("stage {t}, seed {d}\n", .{ stage, seed });
                return err;
            };
        }
    }
}

const Loss = enum { idle, sending, uploading, pausing };

/// The interface of a connection goes away while the kernel still uses the
/// memory of its slot.
fn loseInterface(loss: Loss, hostility: varuna.io.sim_io.Hostility) !void {
    var loans: kernel_loans.LoanCheckingAllocator = .{ .child = testing.allocator };
    const a = loans.allocator();
    var io = try SimIO.init(testing.allocator, .{ .hostility = hostility });
    defer io.deinit();

    const server = try a.create(Server);
    defer a.destroy(server);
    server.* = try Server.initAt(a, &io, &.{.{ .address = .initIp4(@splat(0), 8080), .device = "wg0" }});
    server.setHandler(if (loss == .pausing) putOff else bigAnswer);
    try server.submitAccept();
    var client: Client = .{ .fd = try Socket.open(&io) };
    try client.connect(&io, 8080);
    while (server.clients[0].fd < 0) try io.tick(1);
    const fd = server.clients[0].fd;
    for (0..8) |_| try io.tick(0);
    switch (loss) {
        .idle => {},
        .sending, .pausing => try io.pushSocketRecvBytes(fd, "GET / HTTP/1.1\r\nHost: x\r\n\r\n"),
        .uploading => {
            try io.pushSocketRecvBytes(fd, "POST / HTTP/1.1\r\nContent-Length: 1000000\r\n\r\n");
            const part: [30_000]u8 = @splat('x');
            for (0..10) |_| {
                try io.pushSocketRecvBytes(fd, &part);
                for (0..20) |_| try io.tick(0);
            }
            try testing.expect(server.clients[0].recv_buf.?.len > 256 * 1024);
        },
    }
    for (0..20) |_| try io.tick(0);
    // The accept, and what this connection waits for.
    try testing.expectEqual(2, server.ops_in_flight);

    io.setVpnDown(true);
    server.checkListeners();
    for (0..40) |_| try io.tick(0);
    try testing.expectEqual(0, server.ops_in_flight);
    try testing.expectEqual(-1, server.clients[0].fd);
    try testing.expect(server.clients[0].owned_body == null);
    if (loss == .uploading) try testing.expect(server.clients[0].recv_buf == null);

    server.deinit();
    io.closeSocket(client.fd);
    try io.tick(0);
    try testing.expectEqual(0, io.open_fds.count());
}

test "a lost interface ends its connections once and only then frees their memory" {
    for ([_]varuna.io.sim_io.Hostility{ .none, .{ .inline_callback = 1 } }) |hostility| {
        for (std.enums.values(Loss)) |loss| {
            errdefer printReport("{t}, inline {d}\n", .{ loss, hostility.inline_callback });
            try loseInterface(loss, hostility);
        }
    }
}

test "a closing connection keeps its slot until the kernel is done" {
    var io = try SimIO.init(testing.allocator, .{
        .hostility = .none,
        .faults = .{ .delayed_close_cqe_min_ticks = 16, .delayed_close_cqe_max_ticks = 16 },
    });
    defer io.deinit();
    var server = try Server.initAt(testing.allocator, &io, &.{
        .{ .address = .initIp4(@splat(0), 8080), .device = "wg0" },
        .{ .address = .initIp4(.{ 127, 0, 0, 1 }, 8081) },
    });
    defer server.deinit();
    try server.submitAccept();
    var clients: [2]Client = undefined;
    for (&clients) |*client| client.* = .{ .fd = try Socket.open(&io) };
    defer for (&clients) |*client| io.closeSocket(client.fd);

    try clients[0].connect(&io, 8080);
    while (server.clients[0].fd < 0) try io.tick(1);
    for (0..4) |_| try io.tick(0);
    io.setVpnDown(true);
    server.checkListeners();
    try clients[1].connect(&io, 8081);
    for (0..4) |_| try io.tick(0);
    try testing.expectEqual(-1, server.clients[0].fd);
    try testing.expect(server.clients[1].fd >= 0);

    // Afterwards it is free again.
    for (0..40) |_| try io.tick(0);
    var third: Client = .{ .fd = try Socket.open(&io) };
    defer io.closeSocket(third.fd);
    try third.connect(&io, 8081);
    for (0..4) |_| try io.tick(0);
    try testing.expect(server.clients[0].fd >= 0);
}

/// Makes the tick after the bind fail, which is the one that waits for `listen`.
fn failListenTick(io: *SimIO, _: ?*anyopaque) void {
    for (io.loans.items) |*loan| if (loan.op == .bind) {
        io.fail_next_tick = true;
    };
}

test "a listen survives a tick error until its completion" {
    for ([_]varuna.io.sim_io.Hostility{ .none, .{ .inline_callback = 1 } }) |hostility| {
        var io = try SimIO.init(testing.allocator, .{ .hostility = hostility, .max_ops_per_tick = 1 });
        defer io.deinit();
        const place: varuna.rpc.listen_places.Place = .{ .address = .initIp4(@splat(0), 8080), .device = "wg0" };

        io.pre_tick_hook = failListenTick;
        try testing.expectError(error.InjectedTickFailure, Server.initAt(testing.allocator, &io, &.{place}));
        for (0..4) |_| try io.tick(0);
        try testing.expectEqual(0, io.loans.items.len);
        try testing.expectEqual(0, io.open_fds.count());

        io.setVpnDown(true);
        var server = try Server.initAt(testing.allocator, &io, &.{place});
        defer server.deinit();
        try server.submitAccept();
        io.setVpnDown(false);
        server.checkListeners();
        try testing.expectEqual(-1, server.listenFd());
        try testing.expectEqual(error.InjectedTickFailure, server.listeners[0].failure.?);
        for (0..4) |_| try io.tick(0);
        try testing.expectEqual(0, io.loans.items.len);
        try testing.expectEqual(0, io.open_fds.count());

        io.pre_tick_hook = null;
        server.checkListeners();
        try testing.expect(server.listenFd() >= 0);
    }
}

/// An answer on the heap whose header finds no memory.
const NoRoomForHeader = struct {
    var failing: std.testing.FailingAllocator = undefined;

    fn respond(_: std.mem.Allocator, _: rpc.Request) rpc.Response {
        const a = failing.allocator();
        const body = a.dupe(u8, "answer") catch unreachable;
        const headers = a.dupe(u8, "X-Long: " ++ @as([600]u8, @splat('x')) ++ "\r\n") catch unreachable;
        failing.fail_index = failing.alloc_index;
        return .{ .body = body, .owned_body = body, .extra_headers = headers, .owned_extra_headers = headers };
    }
};

test "a connection is closed when its answer finds no memory" {
    NoRoomForHeader.failing = .init(testing.allocator, .{});
    var io = try SimIO.init(testing.allocator, .{});
    defer io.deinit();
    var server = try Server.init(NoRoomForHeader.failing.allocator(), &io, "127.0.0.1", 0);
    defer server.deinit();
    server.setHandler(NoRoomForHeader.respond);
    try server.submitAccept();
    var client: Client = .{ .fd = try Socket.open(&io) };
    defer io.closeSocket(client.fd);
    try client.connect(&io, io.localAddress(server.listenFd()).?.getPort());
    while (server.clients[0].fd < 0) try io.tick(1);
    try io.pushSocketRecvBytes(server.clients[0].fd, "GET / HTTP/1.1\r\nHost: x\r\n\r\n");
    for (0..40) |_| try io.tick(0);
    try testing.expect(NoRoomForHeader.failing.has_induced_failure);
    try testing.expectEqual(-1, server.clients[0].fd);
}

/// The answer is made of the bytes of the request.
fn echo(_: std.mem.Allocator, request: rpc.Request) rpc.Response {
    return .{ .body = if (request.body.len > 0) request.body else request.path };
}

fn deferredEcho(allocator: std.mem.Allocator, request: rpc.Request) rpc.Response {
    if (request.in_io_callback) return .{ .outside_io = true };
    return echo(allocator, request);
}

test "a deferred RPC waits for completion dispatch to end" {
    const allocator = testing.allocator;
    var io = try SimIO.init(allocator, .{});
    defer io.deinit();
    var server = try Server.init(allocator, &io, "127.0.0.1", 0);
    defer server.deinit();
    server.setHandler(deferredEcho);
    try server.submitAccept();

    var client: Client = .{ .fd = try Socket.open(&io) };
    defer client.text.deinit(allocator);
    defer {
        io.closeSocket(client.fd);
        io.endAll() catch unreachable;
    }
    try client.connect(&io, io.localAddress(server.listenFd()).?.getPort());
    const request = "GET /deferred HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n";
    try io.send(.{ .fd = client.fd, .buf = request }, &client.c, null, Client.ignore);
    for (0..32) |_| {
        if (server.clients[0].outside_io) break;
        try io.tick(0);
    }
    try testing.expect(server.clients[0].outside_io);

    server.dispatchDeferredRequests();
    try testing.expect(!server.clients[0].outside_io);
    try io.recv(.{ .fd = client.fd, .buf = &client.buf }, &client.recv, &client, Client.onRecv);
    for (0..32) |_| {
        if (client.done) break;
        try io.tick(0);
    }
    try testing.expect(client.done);
    try testing.expect(std.mem.endsWith(u8, client.text.items, "\r\n\r\n/deferred"));
}

/// Sends `requests` one after the other, without waiting for an answer, and
/// returns all that comes back. The caller frees it.
fn echoed(requests: []const []const u8) ![]u8 {
    const a = testing.allocator;
    var io = try SimIO.init(a, .{});
    defer io.deinit();
    var server = try Server.init(a, &io, "127.0.0.1", 0);
    defer server.deinit();
    server.setHandler(echo);
    try server.submitAccept();
    var client: Client = .{ .fd = try Socket.open(&io) };
    defer client.text.deinit(a);
    defer {
        io.closeSocket(client.fd);
        io.endAll() catch unreachable;
    }
    try client.connect(&io, io.localAddress(server.listenFd()).?.getPort());
    while (server.clients[0].fd < 0) try io.tick(1);
    // The client reads nothing until it has sent all, so an answer that is larger
    // than the socket takes is still being sent when the last bytes come.
    for (requests) |part| {
        try io.pushSocketRecvBytes(server.clients[0].fd, part);
        for (0..8) |_| try io.tick(0);
    }
    try io.recv(.{ .fd = client.fd, .buf = &client.buf }, &client.recv, &client, Client.onRecv);
    for (0..10_000) |_| {
        if (client.done) return client.text.toOwnedSlice(a);
        try io.tick(1);
    }
    return error.AnswerNotFinished;
}

test "a request stays whole when the next one has already come" {
    const text = try echoed(&.{"GET /first HTTP/1.1\r\n\r\nPOST /second HTTP/1.1\r\n\r\nPUT /3 HTTP/1.1\r\nConnection: close\r\n\r\n"});
    defer testing.allocator.free(text);
    for ([_][]const u8{ "/first", "/second", "/3" }) |path| {
        try testing.expectEqual(1, std.mem.count(u8, text, path));
    }
}

test "a chunked request keeps its body and the next request separate" {
    const text = try echoed(&.{
        "POST / HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n3\r\nab",
        "c\r\n2;foo=bar\r\nde\r\n0\r\nX: y\r\n\r\nGET /next HTTP/1.1\r\nConnection: close\r\n\r\n",
    });
    defer testing.allocator.free(text);
    try testing.expect(std.mem.indexOf(u8, text, "\r\n\r\nabcdeHTTP/1.1 200") != null);
    try testing.expect(std.mem.endsWith(u8, text, "\r\n\r\n/next"));
}

test "ambiguous requests close the connection before dispatch" {
    for ([_][]const u8{
        "Content-Length: 0\r\nContent-Length: 0\r\n",
        "Transfer-Encoding: chunked\r\nContent-Length: 0\r\n",
        "Transfer-Encoding: gzip, chunked\r\n",
        "Content-Length : 0\r\n",
    }) |fields| {
        var buf: [256]u8 = undefined;
        const wire = try std.fmt.bufPrint(&buf, "POST /first HTTP/1.1\r\n{s}\r\nGET /next HTTP/1.1\r\nConnection: close\r\n\r\n", .{fields});
        const text = try echoed(&.{wire});
        defer testing.allocator.free(text);
        try testing.expect(std.mem.startsWith(u8, text, "HTTP/1.1 400"));
        try testing.expectEqual(1, std.mem.count(u8, text, "HTTP/1.1 "));
    }
}

test "a request that comes during a large answer is answered next" {
    const part: [40_000]u8 = @splat('x');
    // The answer is in the receive buffer, and the next request begins behind it.
    const text = try echoed(&.{
        std.fmt.comptimePrint("POST / HTTP/1.1\r\nContent-Length: {d}\r\n\r\n", .{4 * part.len}),
        &part,
        &part,
        &part,
        &part ++ "GET /ne",
        "xt HTTP/1.1\r\nConnection: ",
        "close\r\n\r\n",
    });
    defer testing.allocator.free(text);
    const start = std.mem.indexOf(u8, text, "\r\n\r\n").? + 4;
    try testing.expect(std.mem.allEqual(u8, text[start..][0 .. 4 * part.len], 'x'));
    const rest = text[start + 4 * part.len ..];
    try testing.expect(std.mem.startsWith(u8, rest, "HTTP/1.1 200"));
    try testing.expect(std.mem.endsWith(u8, rest, "\r\n\r\n/next"));
}

test "a client that reads slowly gets the whole answer" {
    for (0..8) |seed| {
        var io = try SimIO.init(testing.allocator, .{ .seed = seed });
        defer io.deinit();
        var server = try Server.init(testing.allocator, &io, "127.0.0.1", 0);
        defer server.deinit();
        server.setHandler(bigAnswer);
        try server.submitAccept();
        var client: Client = .{ .fd = try Socket.open(&io) };
        defer client.text.deinit(testing.allocator);
        defer {
            io.closeSocket(client.fd);
            io.endAll() catch unreachable;
        }
        try client.connect(&io, io.localAddress(server.listenFd()).?.getPort());
        while (server.clients[0].fd < 0) try io.tick(1);
        const request = "GET / HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n";
        try io.pushSocketRecvBytes(server.clients[0].fd, request);
        try io.recv(.{ .fd = client.fd, .buf = &client.buf }, &client.recv, &client, Client.onRecv);
        for (0..100_000) |_| {
            if (client.done) break;
            try io.tick(1);
        } else return error.AnswerNotFinished;
        try testing.expect(client.received > body_size);
    }
}

/// A reply whose parts have the lengths in `lengths`, and which may then fail.
const FakeWalk = struct {
    next_part: usize = 0,

    var lengths: []const usize = &.{};
    var fails: bool = false;
    var alive: u32 = 0;
    var flush_bytes: usize = 1;
    /// How often the handler puts a request off before it answers it.
    var put_off: u32 = 0;
    var put_off_left: u32 = 0;
    /// The last character of each path that was asked for.
    var paths: std.ArrayList(u8) = .empty;

    fn respond(allocator: std.mem.Allocator, request: rpc.Request) rpc.Response {
        paths.append(testing.allocator, request.path[request.path.len - 1]) catch unreachable;
        if (put_off_left > 0) {
            put_off_left -= 1;
            return .{ .again = true };
        }
        put_off_left = put_off;
        const walk = testing.allocator.create(FakeWalk) catch unreachable;
        walk.* = .{};
        alive += 1;
        const response = BodyStream.respond(testing.allocator, allocator, walk);
        if (response.stream) |stream| stream.min_chunk_bytes = flush_bytes;
        return response;
    }

    pub fn isShort(_: *const FakeWalk) bool {
        return false;
    }

    pub fn next(self: *FakeWalk, out: *std.Io.Writer) BodyStream.Error!bool {
        const part = self.next_part;
        self.next_part += 1;
        if (part == lengths.len) {
            std.debug.assert(fails);
            return error.OutOfMemory;
        }
        try out.splatByteAll('a' + @as(u8, @intCast(part)), lengths[part]);
        return fails or part + 1 < lengths.len;
    }

    pub fn deinit(self: *FakeWalk) void {
        alive -= 1;
        testing.allocator.destroy(self);
    }

    fn appendAll(out: *std.ArrayList(u8), allocator: std.mem.Allocator) !void {
        for (lengths, 'a'..) |length, char| try out.appendNTimes(allocator, @intCast(char), length);
    }
};

/// What a client receives until the server closes the connection, or until
/// `leave_after` bytes, when the client closes it.
fn receiveParts(seed: u64, request: []const u8, leave_after: usize) !std.ArrayList(u8) {
    FakeWalk.paths.clearAndFree(testing.allocator);
    var text = try receiveReply(seed, request, leave_after, FakeWalk.respond);
    errdefer text.deinit(testing.allocator);
    try testing.expectEqual(0, FakeWalk.alive);
    return text;
}

fn receiveReply(
    seed: u64,
    request: []const u8,
    leave_after: usize,
    handler: *const fn (std.mem.Allocator, rpc.Request) rpc.Response,
) !std.ArrayList(u8) {
    var io = try SimIO.init(testing.allocator, .{ .seed = seed });
    defer io.deinit();
    var server = try Server.init(testing.allocator, &io, "127.0.0.1", 0);
    server.setHandler(handler);
    try server.submitAccept();
    var client: Client = .{ .fd = try Socket.open(&io) };
    errdefer client.text.deinit(testing.allocator);
    {
        defer {
            client.leaving = true;
            server.deinit();
            io.closeSocket(client.fd);
            io.endAll() catch unreachable;
        }
        try client.connect(&io, io.localAddress(server.listenFd()).?.getPort());
        while (server.clients[0].fd < 0) try io.tick(1);
        try io.pushSocketRecvBytes(server.clients[0].fd, request);
        try io.recv(.{ .fd = client.fd, .buf = &client.buf }, &client.recv, &client, Client.onRecv);
        for (0..100_000) |_| {
            if (client.done or client.received >= leave_after) break;
            server.dispatchDeferredRequests();
            try io.tick(1);
            try io.advance(std.time.ns_per_ms);
        } else return error.AnswerNotFinished;
    }
    return client.text;
}

/// Reads one reply in chunks from the begin of `text`, and returns its body.
fn takeChunked(allocator: std.mem.Allocator, text: *[]const u8) !struct { body: []u8, chunks: usize } {
    const head_end = (std.mem.find(u8, text.*, "\r\n\r\n") orelse return error.NoHeader) + 4;
    const head = text.*[0..head_end];
    try testing.expect(std.mem.find(u8, head, "Transfer-Encoding: chunked\r\n") != null);
    try testing.expect(std.mem.find(u8, head, "Content-Length") == null);
    text.* = text.*[head_end..];
    var body: std.ArrayList(u8) = .empty;
    var chunks: usize = 0;
    while (true) {
        const line_end = std.mem.find(u8, text.*, "\r\n") orelse return error.ReplyIsCut;
        const size = try std.fmt.parseInt(usize, text.*[0..line_end], 16);
        text.* = text.*[line_end + 2 ..];
        if (text.len < size + 2) return error.ReplyIsCut;
        try body.appendSlice(allocator, text.*[0..size]);
        try testing.expectEqualStrings("\r\n", text.*[size..][0..2]);
        text.* = text.*[size + 2 ..];
        if (size == 0) return .{ .body = body.items, .chunks = chunks };
        chunks += 1;
    }
}

test "a reply in parts arrives whole, and the connection takes the next request" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    FakeWalk.fails = false;
    defer FakeWalk.paths.clearAndFree(testing.allocator);
    for ([_][]const usize{
        &.{ 0, 5, 0, 0, body_size, 1 },
        &.{ 7, 0, 3 },
        &.{ 0, 0, 2 },
        &.{ 4, 0 },
    }) |lengths| {
        FakeWalk.lengths = lengths;
        var expected: std.ArrayList(u8) = .empty;
        try FakeWalk.appendAll(&expected, a);
        for (0..8) |seed| {
            const request = "GET /1 HTTP/1.1\r\nHost: x\r\n\r\nGET /2 HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n";
            var text = try receiveParts(seed, request, std.math.maxInt(usize));
            defer text.deinit(testing.allocator);
            var rest: []const u8 = text.items;
            try testing.expectEqualStrings("12", FakeWalk.paths.items);
            for (0..2) |_| try testing.expectEqualStrings(expected.items, (try takeChunked(a, &rest)).body);
            try testing.expectEqual(0, rest.len);
        }
    }
}

test "a request that is put off is answered later, before the next one" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    FakeWalk.fails = false;
    FakeWalk.lengths = &.{ 7, 0, 3 };
    FakeWalk.put_off = 2;
    FakeWalk.put_off_left = 2;
    defer {
        FakeWalk.put_off = 0;
        FakeWalk.put_off_left = 0;
        FakeWalk.paths.clearAndFree(testing.allocator);
    }
    for (0..8) |seed| {
        const request = "GET /1 HTTP/1.1\r\nHost: x\r\n\r\nGET /2 HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n";
        var text = try receiveParts(seed, request, std.math.maxInt(usize));
        defer text.deinit(testing.allocator);
        try testing.expectEqualStrings("111222", FakeWalk.paths.items);
        var rest: []const u8 = text.items;
        for (0..2) |_| try testing.expectEqual(10, (try takeChunked(a, &rest)).body.len);
        try testing.expectEqual(0, rest.len);
    }
}

test "a client of HTTP/1.0 gets a reply in parts without chunks" {
    defer FakeWalk.paths.clearAndFree(testing.allocator);
    FakeWalk.fails = false;
    FakeWalk.lengths = &.{ 0, 5, 0, body_size, 1 };
    var expected: std.ArrayList(u8) = .empty;
    defer expected.deinit(testing.allocator);
    try FakeWalk.appendAll(&expected, testing.allocator);
    var text = try receiveParts(1, "GET / HTTP/1.0\r\nHost: x\r\nConnection: keep-alive\r\n\r\n", std.math.maxInt(usize));
    defer text.deinit(testing.allocator);
    const head_end = std.mem.find(u8, text.items, "\r\n\r\n").? + 4;
    try testing.expect(std.mem.find(u8, text.items[0..head_end], "chunked") == null);
    try testing.expectEqualStrings(expected.items, text.items[head_end..]);
}

test "a reply that fails halfway does not look complete" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const request = "GET / HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n";
    defer FakeWalk.paths.clearAndFree(testing.allocator);
    FakeWalk.fails = true;
    FakeWalk.flush_bytes = 4 * 1024;
    defer FakeWalk.flush_bytes = 1;
    {
        FakeWalk.lengths = &.{ 100, FakeWalk.flush_bytes };
        var text = try receiveParts(1, request, std.math.maxInt(usize));
        defer text.deinit(testing.allocator);
        var rest: []const u8 = text.items;
        try testing.expectError(error.ReplyIsCut, takeChunked(arena.allocator(), &rest));
    }
    {
        // A buffered fragment can be discarded in favor of a proper error.
        FakeWalk.lengths = &.{ 0, 100 };
        var text = try receiveParts(1, request, std.math.maxInt(usize));
        defer text.deinit(testing.allocator);
        try testing.expect(std.mem.startsWith(u8, text.items, "HTTP/1.1 500 "));
    }
}

test "a reply in parts is given up when the client leaves" {
    defer FakeWalk.paths.clearAndFree(testing.allocator);
    FakeWalk.fails = false;
    FakeWalk.flush_bytes = 4 * 1024;
    defer FakeWalk.flush_bytes = 1;
    FakeWalk.lengths = &.{ 10, body_size, body_size };
    for (0..16) |seed| {
        var text = try receiveParts(seed, "GET / HTTP/1.1\r\nHost: x\r\n\r\n", 1 + seed * 20_000);
        text.deinit(testing.allocator);
    }
}

/// The handler of the daemon, behind a function without a context.
const Api = struct {
    var handler: varuna.rpc.handlers.ApiHandler = undefined;
    var sid: [32]u8 = undefined;

    fn respond(allocator: std.mem.Allocator, request: rpc.Request) rpc.Response {
        var with_session = request;
        with_session.cookie_sid = &sid;
        return handler.handle(allocator, with_session);
    }
};

test "maindata coalesces small deltas and streams large replies" {
    const allocator = testing.allocator;
    const count = BodyStream.part_torrents + 1;
    var sm: varuna.daemon.session_manager.SessionManager = .init(allocator);
    defer sm.deinit();
    Api.handler = .{
        .session_manager = &sm,
        .sync_state = .init(allocator),
        .peer_sync_state = .{ .allocator = allocator },
    };
    defer Api.handler.sync_state.deinit();
    var rng = varuna.runtime.Random.simRandom(1);
    Api.sid = Api.handler.session_store.createSession(&rng);

    const TorrentSession = varuna.daemon.torrent_session.TorrentSession;
    for (0..count) |i| {
        var meta_buf: [128]u8 = undefined;
        const meta = try std.fmt.bufPrint(&meta_buf, "d4:infod6:lengthi4e4:name3:{d:0>3}12:piece lengthi4e6:pieces20:xxxxxxxxxxxxxxxxxxxxee", .{i});
        const session = try allocator.create(TorrentSession);
        session.* = TorrentSession.create(allocator, &rng, meta, "/tmp", null) catch |err| {
            allocator.destroy(session);
            return err;
        };
        errdefer {
            session.deinit();
            allocator.destroy(session);
        }
        try sm.sessions.put(&session.info_hash_hex, session);
    }

    const hashes = try sm.listTorrents(allocator);
    defer allocator.free(hashes);
    for ([_]usize{ count, 0, 5, count }, 0..) |expected, rid| {
        // The first five changes are in the first pass. The later passes
        // still have to scan the rest of the list and write the JSON tail.
        if (rid >= 2) for (hashes[0..expected]) |*hash| {
            try sm.renameTorrent(hash, if (rid == 2) "few changed torrents" else "many changed torrents");
        };
        var request_buf: [160]u8 = undefined;
        const request = try std.fmt.bufPrint(&request_buf, "GET /api/v2/sync/maindata?rid={d} HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n", .{rid});
        var wire = try receiveReply(rid, request, std.math.maxInt(usize), Api.respond);
        defer wire.deinit(allocator);
        var arena: std.heap.ArenaAllocator = .init(allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var rest: []const u8 = wire.items;
        const reply = try takeChunked(a, &rest);
        try testing.expectEqual(0, rest.len);
        if (expected == count) {
            try testing.expect(reply.chunks > 1);
        } else {
            try testing.expectEqual(1, reply.chunks);
        }
        const json = try std.json.parseFromSliceLeaky(std.json.Value, a, reply.body, .{});
        try testing.expectEqual(rid == 0, json.object.get("full_update").?.bool);
        try testing.expectEqual(@as(i64, @intCast(rid + 1)), json.object.get("rid").?.integer);
        try testing.expectEqual(expected, json.object.get("torrents").?.object.count());
    }
}

test "all torrents of a request are added before the reply" {
    const count = 300;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var body: std.ArrayList(u8) = .empty;
    try body.appendSlice(a, "--b\r\nContent-Disposition: form-data; name=\"stopped\"\r\n\r\ntrue\r\n");
    try body.appendSlice(a, "--b\r\nContent-Disposition: form-data; name=\"urls\"\r\n\r\n");
    for (0..count / 2) |i| try body.print(a, "magnet:?xt=urn:btih:{x:0>40}\n", .{i + 1});
    try body.appendSlice(a, "\r\n");
    for (0..count / 2) |i| {
        try body.print(a, "--b\r\nContent-Disposition: form-data; name=\"torrents\"; filename=\"a.torrent\"\r\n\r\n" ++
            "d4:infod6:lengthi4e4:name3:{d:0>3}12:piece lengthi4e6:pieces20:xxxxxxxxxxxxxxxxxxxxee\r\n", .{i});
    }
    try body.appendSlice(a, "--b--\r\n");
    const head = try std.fmt.allocPrint(a, "POST /api/v2/torrents/add HTTP/1.1\r\nHost: x\r\n" ++
        "Content-Type: multipart/form-data; boundary=b\r\nContent-Length: {d}\r\n\r\n", .{body.items.len});
    const request = try std.mem.concat(a, u8, &.{ head, body.items });

    for ([_]bool{ false, true }) |busy| {
        var el = varuna.io.event_loop.EventLoop.initBare(testing.allocator, 0) catch |err| {
            if (err == error.SystemResources) return error.SkipZigTest;
            return err;
        };
        defer el.deinit();
        var sm: varuna.daemon.session_manager.SessionManager = .init(testing.allocator);
        defer sm.deinit();
        sm.default_save_path = "/tmp/test-downloads";
        sm.shared_event_loop = &el;
        Api.handler = .{
            .session_manager = &sm,
            .sync_state = .{ .allocator = testing.allocator },
            .peer_sync_state = .{ .allocator = testing.allocator },
        };
        var rng = varuna.runtime.Random.simRandom(1);
        Api.sid = Api.handler.session_store.createSession(&rng);

        var io = try SimIO.init(testing.allocator, .{ .recv_queue_capacity_bytes = 128 * 1024, .max_ops_per_tick = 1 });
        defer io.deinit();
        var server = try Server.init(testing.allocator, &io, "127.0.0.1", 0);
        server.setHandler(Api.respond);
        try server.submitAccept();
        var client: Client = .{ .fd = try Socket.open(&io) };
        defer {
            server.deinit();
            io.endAll() catch unreachable;
        }
        try client.connect(&io, io.localAddress(server.listenFd()).?.getPort());
        while (server.clients[0].fd < 0) try io.tick(1);
        try io.pushSocketRecvBytes(server.clients[0].fd, request);
        while (sm.sessions.count() == 0) try io.tick(1);
        // qBittorrent's status and counts cover the whole request, so every
        // torrent is added before the reply starts.
        try testing.expectEqual(count, sm.sessions.count());
        io.closeSocket(client.fd);
        // The kernel takes no more operations.
        if (busy) io.config.hostility.submit_failure = 1;
        for (0..10_000) |_| {
            if (server.clients[0].fd < 0) break;
            try io.tick(1);
            try io.advance(std.time.ns_per_ms);
        }
        io.config.hostility.submit_failure = 0;
        try testing.expectEqual(count, sm.sessions.count());
        try testing.expectEqual(-1, server.clients[0].fd);
    }
}
