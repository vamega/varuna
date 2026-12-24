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

    /// Answers a request, and waits for the next one on the same connection.
    fn answer(self: *Remote, reply: []const u8) !void {
        self.len = 0;
        try self.receive();
        try self.io.pushSocketRecvBytes(self.near, reply);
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

    fn init(self: *Torrent, el: *EventLoop, executor: *HttpExecutor, comptime info: []const u8) !void {
        self.loaded = try Session.load(testing.allocator, "d8:announce20:http://127.0.0.1:1/a4:info" ++ info ++ "e", "/tmp");
        errdefer self.loaded.deinit(testing.allocator);
        const peer_id: [20]u8 = @splat('p');
        const metainfo = &self.loaded.metainfo;
        self.session = .{
            .allocator = testing.allocator,
            .state = .downloading,
            .torrent_bytes = "",
            .save_path = "",
            .info_hash = metainfo.info_hash,
            .info_hash_v2 = metainfo.info_hash_v2,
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
                .info_hash = metainfo.info_hash,
                .info_hash_v2 = if (metainfo.info_hash_v2) |hash| hash[0..20].* else null,
                .peer_id = peer_id,
            }),
        };
    }

    fn deinit(self: *Torrent) void {
        self.session.tracker_requests.deinit(testing.allocator);
        self.session.memberships.deinit(testing.allocator);
        self.session.effective_trackers.deinit(testing.allocator);
        self.loaded.deinit(testing.allocator);
    }
};

/// Announce a torrent per connection. The tracker answers with `head` and
/// `body` and closes the connection without a word about it. Every torrent
/// must reach its peer. If the tracker has moved, the first answer says so.
fn expectPeers(head: []const u8, body: []const u8, moved: bool) !void {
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
    defer for (torrents[0..ready]) |*t| t.deinit();
    var trackers: [3]Remote = @splat(.{ .io = &el.io, .expects = .http_request });
    var peers: [3]Remote = @splat(.{ .io = &el.io, .expects = .handshake });
    inline for (&torrents, &trackers, &peers, .{ "a", "b", "c" }) |*torrent, *tracker, *peer, name| {
        try torrent.init(&el, executor, "d6:lengthi4e4:name1:" ++ name ++ "12:piece lengthi4e6:pieces20:xxxxxxxxxxxxxxxxxxxxe");
        ready += 1;

        try tracker.listen();
        try torrent.session.scheduleStartedAnnounce();
        const request = try tracker.wait(&el);
        try testing.expect(std.mem.startsWith(u8, request, "GET /a?info_hash="));
        if (moved) {
            try tracker.answer("HTTP/1.1 302 Found\r\nLocation: b?c\r\nContent-Length: 0\r\n\r\n");
            try testing.expect(std.mem.startsWith(u8, try tracker.wait(&el), "GET /b?c HTTP/1.1\r\nHost: 127.0.0.1:1\r\n"));
        }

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
const plain_head = std.fmt.comptimePrint("HTTP/1.1 200 OK\r\nContent-Length: {d}\r\n\r\n", .{peers_reply.len});

test "every torrent gets its peers when the tracker closes idle connections" {
    try expectPeers(plain_head, peers_reply, false);
}

test "an announce follows a redirect" {
    try expectPeers(plain_head, peers_reply, true);
}

test "a chunked tracker reply gives the peers" {
    try expectPeers(
        "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n",
        std.fmt.comptimePrint("{x};why=not\r\n", .{8}) ++ peers_reply[0..8] ++
            std.fmt.comptimePrint("\r\n{x}\r\n", .{peers_reply.len - 8}) ++ peers_reply[8..] ++ "\r\n0\r\nExpires: 0\r\n\r\n",
        false,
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
        try torrent.init(&el, executor, "d6:lengthi4e4:name1:a12:piece lengthi4e6:pieces20:xxxxxxxxxxxxxxxxxxxxe");
        const session = &torrent.session;
        defer {
            session.cancelTrackerRequests();
            session.tracker_requests.deinit(allocator);
            session.memberships.deinit(allocator);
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
        _ = session.maybeAnnounce();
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
            _ = session.maybeAnnounce();
            if (session.unconfirmed_event != .started) break;
            try testing.expectEqual(0, session.tracker_requests.items.len);
            session.next_announce_time.store(0, .release);
            _ = session.maybeAnnounce();
            try testing.expect(std.mem.find(u8, try tracker.wait(&el), "event=started") != null);
        }
        try testing.expect(std.mem.find(u8, try tracker.wait(&el), "event=completed") != null);

        tracker.len = 0;
        try tracker.receive();
        try el.io.pushSocketRecvBytes(tracker.near, reply);
        for (0..patience) |_| try el.tick();
        _ = session.maybeAnnounce();
        try testing.expectEqual(0, session.tracker_requests.items.len);
        try testing.expect(!session.completion_unconfirmed);
    }
}

const v2_file_tree = "9:file treed1:ad0:d6:lengthi5e11:pieces root32:" ++ @as([32]u8, @splat('r')) ++ "eee";

/// Every announce has one info hash, which must be the next of `hashes`, and
/// the peers of an answer must be asked for the torrent under that hash.
fn expectAnnouncePerSwarm(comptime info: []const u8, count: usize) !void {
    const allocator = testing.allocator;
    var el = EventLoop.initBareWithIO(allocator, try SimIO.init(allocator, .{ .socket_capacity = 32 }), 0) catch |err|
        return if (err == error.SystemResources) error.SkipZigTest else err;
    defer el.deinit();
    el.encryption_mode = .disabled;
    el.transport_disposition = .tcp_only;

    const executor = try HttpExecutor.create(allocator, &el.io, .{});
    el.http_executor = executor;
    defer executor.destroy();

    var torrent: Torrent = undefined;
    try torrent.init(&el, executor, info);
    defer torrent.deinit();
    const v2_hash = torrent.loaded.metainfo.info_hash_v2.?[0..20].*;
    const all_hashes = [_][20]u8{ torrent.loaded.metainfo.info_hash, v2_hash };
    const hashes = all_hashes[all_hashes.len - count ..];

    // All requests come over one connection, the next one after the answer.
    var tracker: Remote = .{ .io = &el.io, .expects = .http_request };
    try tracker.listen();
    try torrent.session.scheduleStartedAnnounce();
    try testing.expectEqual(count, torrent.session.tracker_requests.items.len);
    var peers: [2]Remote = @splat(.{ .io = &el.io, .expects = .handshake });
    for (peers[0..count], hashes, 0..) |*peer, hash, i| {
        try expectAnnounce(try tracker.wait(&el), hash, "started");
        try peer.listen();
        var reply = (plain_head ++ peers_reply).*;
        reply[reply.len - 2] += @intCast(i); // another peer in every swarm
        try tracker.answer(&reply);
        const handshake = try peer.wait(&el);
        try testing.expectEqualSlices(u8, &hash, handshake[28..48]);
    }
    try testing.expect(!torrent.session.hasTrackerRequest(.announce));

    torrent.session.leaveTrackers();
    for (hashes) |hash| {
        try expectAnnounce(try tracker.wait(&el), hash, "stopped");
        try tracker.answer(plain_head ++ peers_reply);
    }
}

fn expectAnnounce(request: []const u8, hash: [20]u8, event: []const u8) !void {
    const name = "info_hash=";
    try testing.expectEqual(1, std.mem.count(u8, request, name));
    const start = std.mem.indexOf(u8, request, name).? + name.len;
    var buf: [60]u8 = undefined;
    const value = std.mem.sliceTo(request[start..], '&');
    try testing.expectEqualSlices(u8, &hash, std.Uri.percentDecodeBackwards(&buf, value));
    try testing.expect(std.mem.indexOf(u8, request, event) != null);
}

test "a hybrid torrent joins both of its swarms" {
    try expectAnnouncePerSwarm("d" ++ v2_file_tree ++ "6:lengthi5e12:meta versioni2e4:name1:a12:piece lengthi16384e6:pieces20:xxxxxxxxxxxxxxxxxxxxe", 2);
}

test "a v2 torrent joins the swarm of its v2 hash alone" {
    try expectAnnouncePerSwarm("d" ++ v2_file_tree ++ "12:meta versioni2e4:name1:a12:piece lengthi16384ee", 1);
}
