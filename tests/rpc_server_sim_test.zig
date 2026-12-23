//! The API server on `SimIO`, which stops a program that frees memory the
//! kernel still uses. `rpc_server_stress_test.zig` uses real sockets.

const std = @import("std");
const testing = std.testing;
const net = @import("net_compat");
const posix = @import("posix_compat");
const varuna = @import("varuna");

const ifc = varuna.io.io_interface;
const kernel_loans = varuna.io.kernel_loans;
const rpc = varuna.rpc.server;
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
    connected: bool = false,
    done: bool = false,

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
        if (n == 0) {
            self.done = true;
            return .disarm;
        }
        self.received += n;
        return .rearm;
    }

    /// Like `onRecv`, but what comes next does not overwrite what came.
    fn onRecvKeep(ud: ?*anyopaque, c: *ifc.Completion, result: ifc.Result) ifc.CallbackAction {
        const self: *Client = @ptrCast(@alignCast(ud.?));
        const action = onRecv(ud, c, result);
        if (action == .rearm) c.op.recv.buf = self.buf[self.received..];
        return action;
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

const Stage = enum { listening, receiving, answering };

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
    server.setHandler(bigAnswer);
    const port = io.localAddress(server.listen_fd).?.getPort();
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

    server.deinit();
    a.destroy(server);
    io.closeSocket(client.fd);
    for (0..40) |_| try io.tick(0);
}

test "nothing uses the server after deinit" {
    for (std.enums.values(Stage)) |stage| {
        for (0..32) |seed| {
            endServer(stage, seed) catch |err| {
                std.debug.print("stage {t}, seed {d}\n", .{ stage, seed });
                return err;
            };
        }
    }
}

/// The answer is made of the bytes of the request.
fn echo(_: std.mem.Allocator, request: rpc.Request) rpc.Response {
    return .{ .body = request.path };
}

test "a request stays whole when the next one has already come" {
    const a = testing.allocator;
    var io = try SimIO.init(a, .{});
    defer io.deinit();
    const server = try a.create(Server);
    defer a.destroy(server);
    server.* = try Server.init(a, &io, "127.0.0.1", 0);
    defer server.deinit();
    server.setHandler(echo);
    const port = io.localAddress(server.listen_fd).?.getPort();
    try server.submitAccept();

    const client = try a.create(Client);
    defer a.destroy(client);
    client.* = .{ .fd = try Socket.open(&io) };
    try client.connect(&io, port);
    const requests = "GET /first HTTP/1.1\r\n\r\n" ++ "POST /second HTTP/1.1\r\n\r\n" ++ "PUT /3 HTTP/1.1\r\nConnection: close\r\n\r\n";
    try io.send(.{ .fd = client.fd, .buf = requests }, &client.c, null, Client.ignore);
    try io.recv(.{ .fd = client.fd, .buf = &client.buf }, &client.recv, client, Client.onRecvKeep);
    for (0..100) |_| try io.tick(0);
    io.closeSocket(client.fd);

    const text = client.buf[0..client.received];
    for ([_][]const u8{ "/first", "/second", "/3" }) |path| {
        try testing.expectEqual(1, std.mem.count(u8, text, path));
    }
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
        defer {
            io.closeSocket(client.fd);
            io.endAll() catch unreachable;
        }
        try client.connect(&io, io.localAddress(server.listen_fd).?.getPort());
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
