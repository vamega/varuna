//! A torrent must get its peers from the tracker whatever HTTP the tracker
//! speaks. The session, the event loop and the HTTP executor are the real
//! ones; `SimIO` carries the bytes, and the test plays tracker and peers.

const std = @import("std");
const posix = @import("posix_compat");
const varuna = @import("varuna");

const ifc = varuna.io.io_interface;
const SimIO = varuna.io.sim_io.SimIO;
const EventLoop = varuna.io.event_loop.EventLoopOf(SimIO);
const HttpExecutor = EventLoop.HttpExecutor;
const TorrentSession = varuna.daemon.torrent_session.TorrentSessionOf(SimIO);
const Session = varuna.torrent.session.Session;

const testing = std.testing;
const patience = 200;

/// The far side of a connection that the event loop opens.
const Remote = struct {
    io: *SimIO,
    fd: posix.fd_t = -1,
    /// The side of the event loop.
    near: posix.fd_t = -1,
    completion: ifc.Completion = .{},
    buf: [2048]u8 = undefined,
    len: usize = 0,
    expects: enum { http_request, handshake },

    /// The next socket that the event loop opens leads here.
    fn listen(self: *Remote) !void {
        const pair = try self.io.createSocketpair();
        try self.io.enqueueSocketResult(pair[0]);
        self.near, self.fd = pair;
        try self.receive();
    }

    fn receive(self: *Remote) !void {
        try self.io.recv(.{ .fd = self.fd, .buf = self.buf[self.len..] }, &self.completion, self, received);
    }

    /// The bytes may arrive in pieces.
    fn isComplete(self: *const Remote) bool {
        return switch (self.expects) {
            .http_request => std.mem.endsWith(u8, self.buf[0..self.len], "\r\n\r\n"),
            .handshake => self.len >= 68,
        };
    }

    fn received(ctx: ?*anyopaque, _: *ifc.Completion, result: ifc.Result) ifc.CallbackAction {
        const self: *Remote = @ptrCast(@alignCast(ctx.?));
        const n = result.recv catch 0;
        self.len += n;
        if (n > 0 and !self.isComplete()) self.receive() catch {};
        return .disarm;
    }

    fn wait(self: *const Remote, el: *EventLoop) ![]const u8 {
        for (0..patience) |_| {
            if (self.isComplete()) return self.buf[0..self.len];
            try el.tick();
        }
        return error.NothingArrived;
    }
};

const Torrent = struct {
    loaded: Session,
    session: TorrentSession,

    fn init(self: *Torrent, el: *EventLoop, executor: *HttpExecutor, name: u8) !void {
        const text = "d8:announce20:http://127.0.0.1:1/a4:infod6:lengthi4e4:name1:" ++
            [_]u8{name} ++ "12:piece lengthi4e6:pieces20:xxxxxxxxxxxxxxxxxxxxee";
        self.loaded = try Session.load(testing.allocator, text, "/tmp");
        errdefer self.loaded.deinit(testing.allocator);
        const peer_id: [20]u8 = @splat('p');
        self.session = .{
            .allocator = testing.allocator,
            .state = .downloading,
            .torrent_bytes = "",
            .save_path = "",
            .info_hash = self.loaded.metainfo.info_hash,
            .info_hash_hex = @splat('0'),
            .name = "",
            .total_size = 4,
            .piece_count = 1,
            .added_on = 0,
            .peer_id = peer_id,
            .tracker_key = @splat('k'),
            .session = self.loaded,
            .shared_event_loop = el,
            .tracker_executor = executor,
            .torrent_id_in_shared = try el.addTorrentContext(.{
                .shared_fds = &.{},
                .info_hash = self.loaded.metainfo.info_hash,
                .peer_id = peer_id,
            }),
        };
    }
};

/// Announce a torrent per connection. The tracker answers with `head` and
/// `body` and closes the connection without a word about it. Every torrent
/// must reach its peer.
fn expectPeers(head: []const u8, body: []const u8) !void {
    const allocator = testing.allocator;
    var el = EventLoop.initBareWithIO(allocator, try SimIO.init(allocator, .{ .socket_capacity = 32 }), 0) catch |err|
        return if (err == error.SystemResources) error.SkipZigTest else err;
    defer el.deinit();
    el.encryption_mode = .disabled;
    el.transport_disposition = .tcp_only;

    const executor = try HttpExecutor.create(allocator, &el.io, .{});
    el.http_executor = executor;
    defer executor.destroy();

    var torrents: [3]Torrent = undefined;
    var ready: usize = 0;
    defer for (torrents[0..ready]) |*t| {
        t.session.tracker_requests.deinit(allocator);
        t.session.effective_trackers.deinit(allocator);
        t.loaded.deinit(allocator);
    };
    var trackers: [3]Remote = @splat(.{ .io = &el.io, .expects = .http_request });
    var peers: [3]Remote = @splat(.{ .io = &el.io, .expects = .handshake });
    for (&torrents, &trackers, &peers, 0..) |*torrent, *tracker, *peer, i| {
        try torrent.init(&el, executor, 'a' + @as(u8, @intCast(i)));
        ready += 1;

        try tracker.listen();
        try torrent.session.scheduleStartedAnnounce();
        const request = try tracker.wait(&el);
        try testing.expect(std.mem.startsWith(u8, request, "GET /a?info_hash="));

        try peer.listen();
        try el.io.pushSocketRecvBytes(tracker.near, head);
        try el.io.pushSocketRecvBytes(tracker.near, body);
        // The executor has the answer before the connection ends.
        for (0..10) |_| try el.tick();
        el.io.closeSocket(tracker.fd);

        const handshake = try peer.wait(&el);
        try testing.expectEqualStrings("\x13BitTorrent protocol", handshake[0..20]);
        try testing.expectEqualSlices(u8, &torrent.loaded.metainfo.info_hash, handshake[28..48]);
        try testing.expect(!torrent.session.hasTrackerRequest(.announce));
    }
}

const peers_reply = "d8:intervali1800e5:peers6:\x0a\x00\x00\x01\x1a\xe1e";

test "every torrent gets its peers when the tracker closes idle connections" {
    try expectPeers("HTTP/1.1 200 OK\r\nContent-Length: " ++ std.fmt.comptimePrint("{d}", .{peers_reply.len}) ++ "\r\n\r\n", peers_reply);
}

test "a chunked tracker reply gives the peers" {
    try expectPeers(
        "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n",
        std.fmt.comptimePrint("{x};why=not\r\n", .{8}) ++ peers_reply[0..8] ++
            std.fmt.comptimePrint("\r\n{x}\r\n", .{peers_reply.len - 8}) ++ peers_reply[8..] ++ "\r\n0\r\nExpires: 0\r\n\r\n",
    );
}

test "the trackers hear of a completion that comes while another announce is in flight" {
    const allocator = testing.allocator;
    const reply = std.fmt.comptimePrint("HTTP/1.1 200 OK\r\nContent-Length: {d}\r\n\r\n{s}", .{ peers_reply.len, peers_reply });
    for ([_][]const u8{ reply, "HTTP/1.1 500 No\r\nContent-Length: 0\r\n\r\n" }) |first_answer| {
        var el = EventLoop.initBareWithIO(allocator, try SimIO.init(allocator, .{ .socket_capacity = 32 }), 0) catch |err|
            return if (err == error.SystemResources) error.SkipZigTest else err;
        defer el.deinit();
        const executor = try HttpExecutor.create(allocator, &el.io, .{});
        el.http_executor = executor;
        defer executor.destroy();

        var complete = try varuna.bitfield.Bitfield.init(allocator, 1);
        defer complete.deinit(allocator);
        var torrent: Torrent = undefined;
        try torrent.init(&el, executor, 'a');
        const session = &torrent.session;
        defer {
            session.cancelTrackerRequests();
            session.tracker_requests.deinit(allocator);
            session.effective_trackers.deinit(allocator);
            torrent.loaded.deinit(allocator);
        }
        session.piece_tracker = try .init(allocator, 1, 4, 4, &complete, 0);
        defer session.piece_tracker.?.deinit(allocator);

        var tracker: Remote = .{ .io = &el.io, .expects = .http_request };
        try tracker.listen();
        try session.scheduleStartedAnnounce();
        try testing.expect(std.mem.find(u8, try tracker.wait(&el), "event=started") != null);

        _ = session.piece_tracker.?.completePiece(0, 4);
        try testing.expect(session.checkSeedTransition());
        session.maybeAnnounce();
        try testing.expectEqual(1, session.tracker_requests.items.len);

        // A tracker that said no is asked again later, first about the start.
        for ([_][]const u8{ first_answer, reply }) |answer| {
            tracker.len = 0;
            try tracker.receive();
            try el.io.pushSocketRecvBytes(tracker.near, answer);
            for (0..patience) |_| {
                if (session.tracker_requests.items.len == 0) break;
                try el.tick();
            }
            try testing.expectEqual(0, session.tracker_requests.items.len);
            session.maybeAnnounce();
            if (session.unconfirmed_event != .started) break;
            try testing.expectEqual(0, session.tracker_requests.items.len);
            session.next_announce_time.store(0, .release);
            session.maybeAnnounce();
            try testing.expect(std.mem.find(u8, try tracker.wait(&el), "event=started") != null);
        }
        try testing.expect(std.mem.find(u8, try tracker.wait(&el), "event=completed") != null);

        tracker.len = 0;
        try tracker.receive();
        try el.io.pushSocketRecvBytes(tracker.near, reply);
        for (0..patience) |_| try el.tick();
        session.maybeAnnounce();
        try testing.expectEqual(0, session.tracker_requests.items.len);
        try testing.expect(!session.completion_unconfirmed);
    }
}
