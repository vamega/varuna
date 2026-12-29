//! A stream may arrive in pieces of any size. That must not change what is
//! understood.

const std = @import("std");
const net = @import("net_compat");
const posix = @import("posix_compat");
const varuna = @import("varuna");
const hegel = @import("hegel");
const harness = @import("harness.zig");
const inputs = @import("inputs.zig");
const Allocator = std.mem.Allocator;
const TestCase = hegel.TestCase;
const gen = hegel.gen;
const ifc = varuna.io.io_interface;
const SimIO = varuna.io.sim_io.SimIO;
const mse = varuna.crypto.mse;

/// The sizes of the pieces, used again and again. None means all at once.
const Sizes = struct {
    pub const Value = []const usize;
    pub fn generate(_: Sizes, tc: *TestCase) hegel.DrawError![]const usize {
        const most = try tc.draw(gen.sampledFrom(usize, &.{ 1, 5, 100, 1000 }));
        return tc.draw(gen.lists(gen.integers(usize, .{ .min = 1, .max = most }), .{ .min_size = 1, .max_size = 8 }));
    }
};

const Pieces = struct {
    rest: []const u8,
    sizes: []const usize,
    at: usize = 0,

    fn next(self: *Pieces) ?[]const u8 {
        if (self.rest.len == 0) return null;
        const n = if (self.sizes.len == 0) self.rest.len else @min(self.rest.len, self.sizes[self.at % self.sizes.len]);
        self.at += 1;
        defer self.rest = self.rest[n..];
        return self.rest[0..n];
    }
};

/// Words of a protocol put together, and sometimes other text.
fn words(tc: *TestCase, list: []const []const u8, max: usize) ![]const u8 {
    const parts = try tc.draw(gen.lists(gen.sampledFrom([]const u8, list), .{ .max_size = max }));
    const text = inputs.concat(tc, parts);
    return if (try tc.draw(gen.weightedBooleans(0.2))) inputs.concat(tc, &.{ text, try tc.draw(inputs.Text{ .max = 40 }) }) else text;
}

const chunk_words = [_][]const u8{
    "3\r\nabc\r\n", "00A ; x=\"y\"\r\n0123456789\r\n", "0\r\n\r\n", "0\r\n", "X: y\r\n", "\r\n", "1", "f", "ffffffffffffffff", "\r", "\n", ";", " ", "abc", "HTTP/1.1 200 OK\r\n",
};

// ── HTTP ──────────────────────────────────────────────────────

const Parser = varuna.io.http_parser;
const Message = struct {
    parser: Parser = .{},
    bytes: [512]u8 = undefined,
    len: usize = 0,

    fn write(context: *anyopaque, data: []const u8) !void {
        const self: *Message = @ptrCast(@alignCast(context));
        @memcpy(self.bytes[self.len..][0..data.len], data);
        self.len += data.len;
    }

    fn parse(self: *Message, kind: Parser.Kind, text: []const u8, sizes: []const usize) !void {
        var pieces = Pieces{ .rest = text, .sizes = sizes };
        while (pieces.next()) |piece| {
            const head = if (self.parser.head_len == 0) try self.parser.readHead(kind, piece) else 0;
            if (self.parser.head_len == 0) continue;
            _ = try self.parser.readBody(piece[head..], self, write);
            if (self.parser.done) return;
        }
        try self.parser.finish();
    }
};

test "HTTP chunked messages end exactly after the trailers in any pieces" {
    try harness.check(@src(), struct {
        fn property(tc: *TestCase) !void {
            const sizes = try tc.draw(Sizes{});
            const kind = try tc.draw(gen.sampledFrom(Parser.Kind, &.{ .request, .response }));
            const start = if (kind == .request) "POST /a?b=c HTTP/1.1\r\n" else "HTTP/1.1 206 Partial Content\r\n";
            const body = try tc.draw(gen.bytes(.{ .min_size = 1, .max_size = 400 }));
            const head = inputs.concat(tc, &.{ start, "Transfer-Encoding: chunked\r\n\r\n" });
            const tail = try tc.draw(gen.sampledFrom([]const u8, &.{ "\r\n", "X: y\r\nY: z\r\n\r\n" }));
            var buf: [640]u8 = undefined;
            const text = try std.fmt.bufPrint(&buf, "{s}{x};foo=1\r\n{s}\r\n2\r\nXY\r\n0\r\n{s}next", .{ head, body.len, body, tail });
            var message: Message = .{};
            try message.parse(kind, text, sizes);
            try tc.expectEqual(head.len, message.parser.head_len);
            try tc.expectEqual(text.len - 4, message.parser.consumed);
            try tc.expectEqualSlices(u8, inputs.concat(tc, &.{ body, "XY" }), message.bytes[0..message.len]);
            try std.testing.expect(message.parser.keepAlive());
            if (kind == .request) {
                try tc.expectEqualSlices(u8, "POST", message.parser.method());
                try tc.expectEqualSlices(u8, "/a?b=c", message.parser.target(head));
            } else try tc.expectEqual(@as(u16, 206), message.parser.status());
        }
    }.property);
}

test "HTTP rejects conflicting framing and truncated chunks in any pieces" {
    try harness.check(@src(), struct {
        fn property(tc: *TestCase) !void {
            const sizes = try tc.draw(Sizes{});
            const kind = try tc.draw(gen.sampledFrom(Parser.Kind, &.{ .request, .response }));
            const start = if (kind == .request) "POST / HTTP/1.1\r\n" else "HTTP/1.1 200 OK\r\n";
            const length = "Content-Length: 3\r\n";
            const chunked = "Transfer-Encoding: chunked\r\n";
            const invalid = try tc.draw(gen.sampledFrom([]const u8, &.{
                length ++ length ++ "\r\nabc",
                length ++ "Content-Length: 4\r\n\r\nabcd",
                length ++ chunked ++ "\r\n3\r\nabc\r\n0\r\n\r\n",
                chunked ++ length ++ "\r\n3\r\nabc\r\n0\r\n\r\n",
            }));
            var bad: Message = .{};
            try std.testing.expectError(error.InvalidHttpMessage, bad.parse(kind, inputs.concat(tc, &.{ start, invalid }), sizes));

            const end = "0\r\nX: y\r\n\r\n";
            const cut = try tc.draw(gen.integers(usize, .{ .max = end.len - 1 }));
            var short: Message = .{};
            try std.testing.expectError(error.UnexpectedEndOfStream, short.parse(kind, inputs.concat(tc, &.{
                start, chunked, "\r\n3\r\nabc\r\n", end[0..cut],
            }), sizes));
        }
    }.property);
}

const HttpExecutor = varuna.io.http_executor.HttpExecutorOf(SimIO);

/// The answer to one request, as its caller gets it.
const Answer = struct {
    a: Allocator,
    done: bool = false,
    status: u16 = 0,
    err: ?anyerror = null,
    headers: []const u8 = "",
    body: []const u8 = "",
    written: u32 = 0,
    target: [64]u8 = @splat(0),

    fn onComplete(context: *anyopaque, result: HttpExecutor.RequestResult) void {
        const self: *Answer = @ptrCast(@alignCast(context));
        self.done = true;
        self.status = result.status;
        self.err = result.err;
        self.headers = self.a.dupe(u8, result.headers orelse "") catch @panic("out of memory");
        self.body = self.a.dupe(u8, result.body orelse "") catch @panic("out of memory");
        self.written = result.target_bytes_written;
    }

    fn deinit(self: *Answer) void {
        self.a.free(self.headers);
        self.a.free(self.body);
    }
};

test "an HTTP answer means the same in any pieces" {
    try harness.checkSlow(@src(), struct {
        fn property(tc: *TestCase) !void {
            const text = inputs.concat(tc, &.{
                try tc.draw(gen.sampledFrom([]const u8, &.{ "HTTP/1.1 200 OK\r\n", "HTTP/1.0 404 No\r\n", "HTTP/1.1 206\r\n", "" })),
                try words(tc, &.{
                    "Content-Length: 5\r\n",  "Content-Length: 0\r\n",    "Transfer-Encoding: chunked\r\n", "Connection: close\r\n",
                    "Content-Length: +5\r\n", "Transfer-Encoding: x\r\n", "X: y\r\n",
                }, 3),
                try tc.draw(gen.sampledFrom([]const u8, &.{ "\r\n", "\r\n", "\r\n", "" })),
                try words(tc, &chunk_words, 8),
            });
            try harness.call(tc, 16 << 20, same, .{ tc, text, try tc.draw(Sizes{}), try tc.draw(gen.booleans()) });
        }
        fn same(a: Allocator, tc: *TestCase, text: []const u8, sizes: []const usize, to_buffer: bool) !void {
            var whole = try fetch(a, text, &.{}, to_buffer);
            defer whole.deinit();
            var split = try fetch(a, text, sizes, to_buffer);
            defer split.deinit();
            try std.testing.expectEqual(whole.err, split.err);
            try tc.expectEqual(whole.status, split.status);
            try tc.expectEqualSlices(u8, whole.headers, split.headers);
            try tc.expectEqualSlices(u8, whole.body, split.body);
            try tc.expectEqual(whole.written, split.written);
            try tc.expectEqualSlices(u8, &whole.target, &split.target);
        }
        /// The server closes the connection after `text`.
        fn fetch(a: Allocator, text: []const u8, sizes: []const usize, to_buffer: bool) !Answer {
            var io: SimIO = try .init(a, .{ .socket_capacity = 4, .recv_queue_capacity_bytes = 16 * 1024 });
            defer io.deinit();
            const pair = try io.createSocketpair();
            try io.enqueueSocketResult(pair[0]);
            const executor = try HttpExecutor.create(a, &io, .{ .max_concurrent = 1 });
            var answer: Answer = .{ .a = a };
            errdefer answer.deinit();
            var job: HttpExecutor.Job = try .init(&answer, Answer.onComplete, try .parse("http://127.0.0.1:1/"));
            job.method[0..3].* = "GET".*;
            job.method_len = 3;
            if (to_buffer) job.target_buf = &answer.target;
            _ = try executor.submit(job);
            for (0..10) |_| {
                executor.tick();
                try io.tick(0);
            }
            var pieces: Pieces = .{ .rest = text, .sizes = sizes };
            while (pieces.next()) |piece| {
                if (answer.done) break;
                try io.pushSocketRecvBytes(pair[0], piece);
                for (0..3) |_| try io.tick(0);
            }
            io.closeSocket(pair[1]);
            for (0..10) |_| try io.tick(0);
            if (!answer.done) return error.NoAnswer;
            executor.destroy();
            try io.endAll();
            return answer;
        }
    }.property);
}

const Server = varuna.rpc.server.ApiServerOf(SimIO);

/// The far end of a connection, which keeps all it receives.
const Far = struct {
    a: Allocator,
    fd: posix.fd_t,
    recv: ifc.Completion = .{},
    connect: ifc.Completion = .{},
    connected: bool = false,
    buf: [4096]u8 = undefined,
    inbox: std.ArrayList(u8) = .empty,

    fn listen(self: *Far, io: *SimIO) !void {
        try io.recv(.{ .fd = self.fd, .buf = &self.buf }, &self.recv, self, onRecv);
    }

    fn onRecv(context: ?*anyopaque, _: *ifc.Completion, result: ifc.Result) ifc.CallbackAction {
        const self: *Far = @ptrCast(@alignCast(context.?));
        const n = result.recv catch return .disarm;
        if (n == 0) return .disarm;
        self.inbox.appendSlice(self.a, self.buf[0..n]) catch @panic("out of memory");
        return .rearm;
    }

    fn onConnect(context: ?*anyopaque, _: *ifc.Completion, result: ifc.Result) ifc.CallbackAction {
        const self: *Far = @ptrCast(@alignCast(context.?));
        self.connected = if (result.connect) |_| true else |_| false;
        return .disarm;
    }
};

test "requests to the API are answered the same in any pieces" {
    try harness.checkSlow(@src(), struct {
        fn property(tc: *TestCase) !void {
            const text = try words(tc, &.{
                "GET /a HTTP/1.1\r\n\r\n",                                                                "POST /b?c HTTP/1.1\r\nContent-Length: 5\r\n\r\nhello",
                "GET / HTTP/1.1\r\nConnection: close\r\n\r\n",                                            "POST / HTTP/1.1\r\nCookie: SID=x\r\nContent-Type: a/b\r\nContent-Length: 0\r\n\r\n",
                "GET / HTTP/1.1\r\nContent-Length: -1\r\n\r\n",                                           "GET / HTTP/1.0\r\n\r\n",
                "POST / HTTP/1.1\r\nContent-Length: 99999999999\r\n\r\n",                                 "\r\n",
                "POST /chunk HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n2\r\nab\r\n0\r\nX: y\r\n\r\n", "POST / HTTP/1.1\r\nContent-Length: 0\r\nContent-Length: 0\r\n\r\n",
                "x",
            }, 5);
            try harness.call(tc, 32 << 20, same, .{ tc, text, try tc.draw(Sizes{}) });
        }
        fn same(a: Allocator, tc: *TestCase, text: []const u8, sizes: []const usize) !void {
            var whole = try answers(a, text, &.{});
            defer whole.deinit(a);
            var split = try answers(a, text, sizes);
            defer split.deinit(a);
            if (!std.mem.eql(u8, whole.items, split.items)) {
                return tc.fail("whole: {f}\nsplit: {f}", .{ std.zig.fmtString(whole.items), std.zig.fmtString(split.items) });
            }
        }
        fn echo(a: Allocator, request: varuna.rpc.server.Request) varuna.rpc.server.Response {
            const body = std.fmt.allocPrint(a, "{s} {s} [{s}] {s} {s}\n", .{
                request.method, request.path, request.body, request.cookie_sid orelse "-", request.content_type orelse "-",
            }) catch @panic("out of memory");
            return .{ .body = body, .owned_body = body };
        }
        fn answers(a: Allocator, text: []const u8, sizes: []const usize) !std.ArrayList(u8) {
            var io: SimIO = try .init(a, .{ .socket_capacity = 8, .recv_queue_capacity_bytes = 16 * 1024 });
            defer io.deinit();
            const server = try a.create(Server);
            defer a.destroy(server);
            server.* = try .init(a, &io, "127.0.0.1", 0);
            server.setHandler(echo);
            try server.submitAccept();

            var far: Far = .{ .a = a, .fd = try openSocket(&io) };
            errdefer far.inbox.deinit(a);
            try io.connect(.{ .fd = far.fd, .addr = .initIp4(.{ 127, 0, 0, 1 }, io.localAddress(server.listenFd()).?.getPort()) }, &far.connect, &far, Far.onConnect);
            while (!far.connected or server.clients[0].fd < 0) try io.tick(1);
            try far.listen(&io);
            var pieces: Pieces = .{ .rest = text, .sizes = sizes };
            while (pieces.next()) |piece| {
                if (server.clients[0].fd < 0) break;
                try io.pushSocketRecvBytes(server.clients[0].fd, piece);
                for (0..12) |_| try io.tick(0);
            }
            for (0..60) |_| try io.tick(0);
            server.deinit();
            io.closeSocket(far.fd);
            try io.endAll();
            return far.inbox;
        }
    }.property);
}

fn openSocket(io: *SimIO) !posix.fd_t {
    const Opened = struct {
        var fd: ?posix.fd_t = null;
        fn done(_: ?*anyopaque, _: *ifc.Completion, result: ifc.Result) ifc.CallbackAction {
            fd = result.socket catch null;
            return .disarm;
        }
    };
    Opened.fd = null;
    var c: ifc.Completion = .{};
    try io.socket(.{ .domain = posix.AF.INET, .sock_type = posix.SOCK.STREAM, .protocol = 0 }, &c, null, Opened.done);
    while (Opened.fd == null) try io.tick(1);
    return Opened.fd.?;
}

// ── Peers ─────────────────────────────────────────────────────

/// One side of an encryption handshake, and what waits for it.
const Side = struct {
    inbox: std.ArrayList(u8) = .empty,
    read: usize = 0,
    received: usize = 0,

    /// Goes on until it needs bytes that have not come.
    fn run(self: *Side, a: Allocator, handshake: anytype, action: *mse.MseAction, other: *Side, sizes: []const usize) !void {
        while (true) switch (action.*) {
            .send => |bytes| {
                try other.inbox.appendSlice(a, bytes);
                action.* = handshake.feedSend();
            },
            .recv => |buf| {
                var n = @min(buf.len, self.inbox.items.len - self.read);
                if (n == 0) return;
                if (sizes.len > 0) n = @min(n, sizes[self.received % sizes.len]);
                self.received += 1;
                @memcpy(buf[0..n], self.inbox.items[self.read..][0..n]);
                self.read += n;
                action.* = handshake.feedRecv(n);
            },
            .complete, .failed => return,
        };
    }
};

test "an encryption handshake works in any pieces" {
    try harness.checkVerySlow(@src(), struct {
        fn property(tc: *TestCase) !void {
            const Mode = mse.EncryptionMode;
            const modes = [2]Mode{
                try tc.draw(gen.sampledFrom(Mode, std.enums.values(Mode))),
                try tc.draw(gen.sampledFrom(Mode, std.enums.values(Mode))),
            };
            const message = try tc.draw(inputs.Text{});
            // The padding depends on the seed.
            const seed = try tc.draw(gen.integers(u64, .{}));
            try harness.call(tc, 1 << 16, works, .{ tc, seed, modes, message, try tc.draw(Sizes{}), try tc.draw(Sizes{}) });
        }
        fn works(a: Allocator, tc: *TestCase, seed: u64, modes: [2]mse.EncryptionMode, message: []const u8, sizes_a: []const usize, sizes_b: []const usize) !void {
            const whole = try handshake(a, tc, seed, modes, message, &.{}, &.{});
            const split = try handshake(a, tc, seed, modes, message, sizes_a, sizes_b);
            try tc.expectEqual(whole, split);
        }
        /// The method that both agreed on, or null.
        fn handshake(a: Allocator, tc: *TestCase, seed: u64, modes: [2]mse.EncryptionMode, message: []const u8, sizes_a: []const usize, sizes_b: []const usize) !?u32 {
            var random_a = varuna.runtime.Random.simRandom(seed);
            var random_b = varuna.runtime.Random.simRandom(seed +% 1);
            const hash: [20]u8 = @splat('h');
            var initiator: mse.MseInitiatorHandshake = .init(&random_a, hash, modes[0]);
            var responder: mse.MseResponderHandshake = .init(&random_b, &.{ @splat(0), hash }, modes[1]);
            var side_a: Side = .{};
            defer side_a.inbox.deinit(a);
            var side_b: Side = .{};
            defer side_b.inbox.deinit(a);
            var action_a = initiator.start();
            var action_b = responder.start();
            for (0..6) |_| {
                try side_a.run(a, &initiator, &action_a, &side_b, sizes_a);
                try side_b.run(a, &responder, &action_b, &side_a, sizes_b);
            }
            if (action_a != .complete or action_b != .complete) return null;
            try tc.expectEqual(hash, responder.matchedInfoHash().?);
            // Nothing is left over, and nothing was taken from what comes next.
            try tc.expectEqual(side_a.inbox.items.len, side_a.read);
            try tc.expectEqual(side_b.inbox.items.len, side_b.read);
            var crypto_a = initiator.result();
            var crypto_b = responder.result();
            try tc.expectEqual(crypto_a.crypto_method, crypto_b.crypto_method);
            const text = try a.dupe(u8, message);
            defer a.free(text);
            crypto_a.encryptBuf(text);
            crypto_b.decryptBuf(text);
            try tc.expectEqualSlices(u8, message, text);
            crypto_b.encryptBuf(text);
            crypto_a.decryptBuf(text);
            try tc.expectEqualSlices(u8, message, text);
            return crypto_a.crypto_method;
        }
    }.property);
}

const EventLoop = varuna.io.event_loop.EventLoopOf(SimIO);
const data_fd: posix.fd_t = 50;

const Transport = varuna.io.event_loop.Transport;

const Line = union(Transport) {
    tcp: [2]posix.fd_t,
    utp: UtpLine,

    fn say(self: *Line, el: *EventLoop, far: *Far, bytes: []const u8) !void {
        switch (self.*) {
            .tcp => |pair| try el.io.pushSocketRecvBytes(pair[0], bytes),
            .utp => |*line| try line.say(el, far, bytes),
        }
    }
};

/// The far end of a uTP connection that loses nothing.
const UtpLine = struct {
    const utp = varuna.net.utp;
    const UtpManager = varuna.net.utp_manager.UtpManager;
    const remote = net.Address.initIp4(.{ 10, 0, 0, 1 }, 6881);

    seq_nr: u16 = 0,
    ack_nr: u16 = 0,

    fn connect(el: *EventLoop) !UtpLine {
        el.utp_manager = try el.allocator.create(UtpManager); // owned by the event loop
        el.utp_manager.?.* = .initWithSettingsNoPrealloc(el.allocator, .{});
        // All that it sends stays in the queue, from where we take it.
        el.udp_fd = 1;
        for (&el.utp_send_slots) |*slot| slot.active = true;
        var line: UtpLine = .{};
        line.packet(el, .st_syn, "");
        const answer = utp.Header.decode(el.utp_send_queue.popBack().?.data[0..utp.Header.size]).?;
        line.ack_nr = answer.seq_nr -% 1;
        return line;
    }

    fn disconnect(el: *EventLoop) void {
        el.udp_fd = -1;
        for (&el.utp_send_slots) |*slot| slot.active = false;
    }

    fn packet(self: *UtpLine, el: *EventLoop, packet_type: utp.PacketType, payload: []const u8) void {
        if (packet_type != .st_state) self.seq_nr +%= 1;
        var bytes: [1400]u8 = undefined;
        bytes[0..utp.Header.size].* = (utp.Header{
            .packet_type = packet_type,
            .extension = .none,
            .connection_id = if (packet_type == .st_syn) 100 else 101,
            .timestamp_us = 0,
            .timestamp_diff_us = 0,
            .wnd_size = 1 << 20,
            .seq_nr = self.seq_nr,
            .ack_nr = self.ack_nr,
        }).encode();
        @memcpy(bytes[utp.Header.size..][0..payload.len], payload);
        varuna.io.utp_handler.handleDatagram(el, bytes[0 .. utp.Header.size + payload.len], remote);
    }

    fn say(self: *UtpLine, el: *EventLoop, far: *Far, bytes: []const u8) !void {
        var pieces: Pieces = .{ .rest = bytes, .sizes = &.{1400 - utp.Header.size} };
        while (pieces.next()) |piece| {
            self.packet(el, .st_data, piece);
            try self.listen(el, far);
        }
    }

    /// Takes what came, and says so until nothing more comes.
    fn listen(self: *UtpLine, el: *EventLoop, far: *Far) !void {
        var before = self.ack_nr -% 1;
        while (before != self.ack_nr) {
            before = self.ack_nr;
            var packet_iter = el.utp_send_queue.iterator();
            while (packet_iter.nextPtr()) |sent| {
                const header = utp.Header.decode(sent.data[0..sent.len]).?;
                if (header.packet_type != .st_data or header.seq_nr != self.ack_nr +% 1) continue;
                self.ack_nr = header.seq_nr;
                try far.inbox.appendSlice(far.a, sent.data[utp.Header.size..sent.len]);
            }
            el.utp_send_queue.len = 0;
            if (before != self.ack_nr) self.packet(el, .st_state, "");
        }
    }
};

/// What a peer got from us, and what we know about it.
const Talk = struct {
    connected: bool,
    interested: bool = false,
    choking: bool = false,
    pieces: u8 = 0,
    extensions: varuna.net.extensions.ExtensionIds = .{},
    /// Sorted, because a block from the disk may come later than other answers.
    messages: [][]const u8 = &.{},
};

const PeerMessage = struct {
    pub const Value = []const u8;
    pub fn generate(_: PeerMessage, tc: *TestCase) hegel.DrawError![]const u8 {
        var id: u8 = try tc.draw(gen.sampledFrom(u8, &.{ 0, 1, 2, 2, 3, 4, 5, 6, 6, 6, 8, 20, 20, 21, 23, 99 }));
        const payload: []const u8 = switch (id) {
            0, 1, 2, 3 => "",
            4 => inputs.oom(tc.allocator().dupe(u8, &be(try tc.draw(gen.integers(u32, .{ .max = 9 }))))),
            5 => try tc.draw(gen.sampledFrom([]const u8, &.{ "\x00", "\xe0", "\x40", "\x01" })),
            6, 8 => inputs.concat(tc, &.{
                &be(try tc.draw(gen.integers(u32, .{ .max = 3 }))),
                &be(try tc.draw(gen.sampledFrom(u32, &.{ 0, 0, 1, 64, 0xffffffff }))),
                // A cancel names a block that nothing asked for. Whether it comes in
                // time to stop an answer depends on the pieces, and may.
                &be(if (id == 8) 2 else try tc.draw(gen.sampledFrom(u32, &.{ 64, 1, 0, 65, 1 << 17 }))),
            }),
            20 => try tc.draw(gen.sampledFrom([]const u8, &.{
                "\x00d1:md11:ut_metadatai7e6:ut_pexi8eee", "\x01d8:msg_typei0e5:piecei0ee", "\x01d8:msg_typei0e5:piecei9ee",
                "\x02d5:added6:\x01\x02\x03\x04\x1a\xe1e", "\x00",                          "",
            })),
            else => try tc.draw(inputs.Text{ .max = 60 }),
        };
        if (try tc.draw(gen.weightedBooleans(0.05))) return "\x00\x00\x00\x00"; // keep-alive
        const length = if (try tc.draw(gen.weightedBooleans(0.03))) try tc.draw(gen.integers(u32, .{})) else @as(u32, @intCast(payload.len + 1));
        return inputs.concat(tc, &.{ &be(length), (&id)[0..1], payload });
    }

    fn be(x: u32) [4]u8 {
        return std.mem.toBytes(std.mem.nativeToBig(u32, x));
    }
};

test "what a peer says means the same in any pieces, over TCP and uTP" {
    try harness.checkSlow(@src(), struct {
        fn property(tc: *TestCase) !void {
            const messages = try tc.draw(gen.lists(PeerMessage{}, .{ .max_size = 10 }));
            try harness.call(tc, 256 << 20, same, .{ tc, inputs.concat(tc, messages), try tc.draw(Sizes{}) });
        }
        fn same(a: Allocator, tc: *TestCase, text: []const u8, sizes: []const usize) !void {
            var arena: std.heap.ArenaAllocator = .init(a);
            defer arena.deinit();
            const whole = try talk(a, arena.allocator(), .tcp, text, &.{});
            for ([_]Transport{ .tcp, .utp, .utp }, [_][]const usize{ sizes, sizes, &.{} }) |transport, cut| {
                const other = try talk(a, arena.allocator(), transport, text, cut);
                try tc.expectEqual(whole.connected, other.connected);
                // An answer on its way is lost with the connection.
                if (whole.connected) try std.testing.expectEqualDeep(whole, other);
            }
        }
        fn talk(a: Allocator, arena: Allocator, transport: Transport, text: []const u8, sizes: []const usize) !Talk {
            const data: [3 * 64]u8 = @splat('x');
            var torrent: std.ArrayList(u8) = .empty;
            defer torrent.deinit(a);
            try torrent.appendSlice(a, "d8:announce8:http://t4:infod6:lengthi192e4:name1:f12:piece lengthi64e6:pieces60:");
            for (0..3) |_| {
                var hash: [20]u8 = undefined;
                varuna.crypto.Sha1.hash(data[0..64], &hash, .{});
                try torrent.appendSlice(a, &hash);
            }
            try torrent.appendSlice(a, "ee");
            var session = try varuna.torrent.session.Session.load(a, torrent.items, "/unused");
            defer session.deinit(a);
            var complete: varuna.bitfield.Bitfield = try .init(a, 3);
            defer complete.deinit(a);
            for (0..3) |i| try complete.set(@intCast(i));
            var tracker: varuna.torrent.piece_tracker.PieceTracker = try .init(a, 3, 64, data.len, &complete, 0);
            defer tracker.deinit(a);

            // Lives longer than the event loop, which still delivers while it ends.
            var far: Far = .{ .a = a, .fd = undefined };
            defer far.inbox.deinit(a);
            var el = try EventLoop.initBareWithIO(a, try SimIO.init(a, .{ .socket_capacity = 8, .recv_queue_capacity_bytes = 64 * 1024 }), 0);
            defer el.deinit();
            el.encryption_mode = .disabled;
            el.clock = varuna.runtime.Clock.simAtSecs(1_000_000);
            try el.io.setFileBytes(data_fd, &data);
            const fds = [_]posix.fd_t{data_fd};
            const id = try el.addTorrentWithKey(&session, &tracker, &fds, &.{}, @splat('v'), null, false);
            el.setTorrentCompletePieces(id, &tracker.complete);

            var line: Line = switch (transport) {
                .tcp => .{ .tcp = try el.io.createSocketpair() },
                .utp => .{ .utp = try .connect(&el) },
            };
            defer if (transport == .utp) UtpLine.disconnect(&el);
            const slot = switch (line) {
                .tcp => |pair| try el.addInboundPeer(id, pair[0], UtpLine.remote),
                .utp => 0,
            };
            // The slot and the number of its socket may both go to the next peer.
            const generation = el.slot_generations[slot];
            if (line == .tcp) {
                far.fd = line.tcp[1];
                try far.listen(&el.io);
            }
            var greeting = varuna.net.peer_wire.serializeHandshake(session.metainfo.info_hash, "-XX0000-abcdefghijkl".*);
            greeting[25] = 0x10;
            try line.say(&el, &far, &greeting);
            for (0..12) |_| try el.tick();

            var pieces: Pieces = .{ .rest = text, .sizes = sizes };
            while (pieces.next()) |piece| {
                if (el.slot_generations[slot] != generation) return .{ .connected = false };
                try line.say(&el, &far, piece);
                for (0..2) |_| try el.tick();
            }
            for (0..40) |_| try el.tick();
            if (line == .utp) try line.utp.listen(&el, &far);
            const peer = &el.peers[slot];
            if (el.slot_generations[slot] != generation) return .{ .connected = false };

            var messages: std.ArrayList([]const u8) = .empty;
            var rest: []const u8 = try arena.dupe(u8, far.inbox.items);
            rest = rest[68..];
            if (transport == .utp) {
                // PEX rightly tells that this peer speaks uTP.
                const flags = std.mem.find(u8, rest, "7:added.f1:");
                if (flags) |at| @constCast(rest)[at + 11] &= ~@as(u8, 0x04);
            }
            while (rest.len >= 4) {
                const end = 4 + std.mem.readInt(u32, rest[0..4], .big);
                if (rest.len < end) return error.HalfAMessage;
                try messages.append(arena, rest[0..end]);
                rest = rest[end..];
            }
            std.mem.sort([]const u8, messages.items, {}, struct {
                fn less(_: void, x: []const u8, y: []const u8) bool {
                    return std.mem.order(u8, x, y) == .lt;
                }
            }.less);
            return .{
                .connected = true,
                .interested = peer.peer_interested,
                .choking = peer.peer_choking,
                .pieces = if (peer.availability) |bits| bits.bits[0] else 0,
                .extensions = if (peer.extension_ids) |ids| ids else .{},
                .messages = messages.items,
            };
        }
    }.property);
}
