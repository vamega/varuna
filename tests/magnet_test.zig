//! Magnet links, from the link to the download, in a daemon without a
//! process: its main loop, session manager and event loop are the real ones.
//! The tracker and the peers are sockets on loopback that the test answers.

const std = @import("std");
const fs = @import("fs_compat");
const net = @import("net_compat");
const posix = @import("posix_compat");
const varuna = @import("varuna");

const ext = varuna.net.extensions;
const mse = varuna.crypto.mse;
const ut_metadata = varuna.net.ut_metadata;
const EventLoop = varuna.io.event_loop.EventLoop;
const MetadataFetch = varuna.io.metadata_handler.AsyncMetadataFetch;
const MainLoop = varuna.daemon.main_loop.MainLoopOf(varuna.io.backend.RealIO);
const SessionManager = varuna.daemon.session_manager.SessionManager;
const Clock = varuna.runtime.Clock;
const State = varuna.daemon.torrent_session.State;
const Stats = varuna.daemon.torrent_session.Stats;

const testing = std.testing;
/// Passes of the main loop to wait for something that must happen. One takes
/// at most 100 ms.
const patience = 300;

const Listener = struct {
    fd: posix.fd_t,
    port: u16,

    fn init() !Listener {
        const fd = try posix.socket(posix.AF.INET, posix.SOCK.STREAM | posix.SOCK.CLOEXEC | posix.SOCK.NONBLOCK, 0);
        errdefer posix.close(fd);
        var address = net.Address.initIp4(.{ 127, 0, 0, 1 }, 0);
        try posix.bind(fd, &address.any, address.getOsSockLen());
        try posix.listen(fd, 16);
        var len: posix.socklen_t = @sizeOf(net.Address);
        try posix.getsockname(fd, &address.any, &len);
        return .{ .fd = fd, .port = address.getPort() };
    }
};

/// Connections that a test server has accepted, with what it has read.
const Connections = struct {
    const Conn = struct { fd: posix.fd_t = -1, buf: [4096]u8 = undefined, len: usize = 0, greeted: bool = false, responder: ?mse.MseResponderHandshake = null, wanted: []u8 = &.{}, crypto: ?mse.PeerCrypto = null };

    listener: Listener,
    all: [16]Conn = @splat(.{}),
    accepted: u32 = 0,

    fn deinit(self: *Connections) void {
        for (&self.all) |*conn| self.close(conn);
        posix.close(self.listener.fd);
    }

    fn close(_: *Connections, conn: *Conn) void {
        if (conn.fd >= 0) posix.close(conn.fd);
        conn.* = .{};
    }

    /// Take new connections and new bytes.
    fn poll(self: *Connections) void {
        for (&self.all) |*conn| {
            if (conn.fd < 0) {
                conn.fd = posix.accept(self.listener.fd, null, null, posix.SOCK.NONBLOCK) catch continue;
                self.accepted += 1;
            }
            const n = posix.recv(conn.fd, conn.buf[conn.len..], 0) catch continue;
            if (n == 0) {
                self.close(conn);
                continue;
            }
            if (conn.crypto) |*crypto| crypto.decryptBuf(conn.buf[conn.len..][0..n]);
            conn.len += n;
        }
    }

    fn open(self: *const Connections) u32 {
        var count: u32 = 0;
        for (self.all) |conn| count += @intFromBool(conn.fd >= 0);
        return count;
    }
};

const Tracker = struct {
    server: Connections,
    announces: u32 = 0,
    scrapes: u32 = 0,
    last: [1024]u8 = undefined,
    last_len: usize = 0,
    /// null leaves requests without an answer.
    status: ?u16 = 200,
    peers: []const u16 = &.{},

    fn poll(self: *Tracker) !void {
        self.server.poll();
        for (&self.server.all) |*conn| {
            if (conn.fd < 0 or conn.greeted) continue;
            const end = std.mem.indexOf(u8, conn.buf[0..conn.len], "\r\n") orelse continue;
            conn.greeted = true;
            if (std.mem.startsWith(u8, &conn.buf, "GET /announce?")) {
                self.announces += 1;
                self.last_len = @min(end, self.last.len);
                @memcpy(self.last[0..self.last_len], conn.buf[0..self.last_len]);
            }
            // A scrape never gets an answer.
            if (std.mem.startsWith(u8, &conn.buf, "GET /scrape?")) {
                self.scrapes += 1;
                continue;
            }
            const status = self.status orelse continue;
            var body: [512]u8 = undefined;
            var w = std.Io.Writer.fixed(&body);
            try w.print("d8:intervali1800e5:peers{d}:", .{self.peers.len * 6});
            for (self.peers) |port| {
                try w.writeAll(&.{ 127, 0, 0, 1 });
                try w.writeInt(u16, port, .big);
            }
            try w.writeAll("e");
            if (status != 200) {
                w.end = 0;
                try w.writeAll("busy");
            }
            var reply: [1024]u8 = undefined;
            _ = try posix.send(conn.fd, try std.fmt.bufPrint(&reply, "HTTP/1.1 {d} X\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}", .{ status, w.end, w.buffered() }), posix.MSG.NOSIGNAL);
        }
    }

    fn request(self: *const Tracker) []const u8 {
        return self.last[0..self.last_len];
    }
};

const Peer = struct {
    server: Connections,
    info: []const u8,
    /// What this peer says that the size of the metadata is.
    claimed_size: ?u32 = null,
    /// Metadata pieces in which one byte is wrong.
    wrong: bool = false,
    /// How far the peer goes before it says nothing more.
    stops_at: Stage = .never,
    pieces_sent: u32 = 0,
    /// Refuses a plaintext handshake. Without it, the peer knows no other.
    needs_encryption: bool = false,
    hashes: [1][20]u8,
    random: varuna.runtime.Random = .simRandom(1),

    const Stage = enum { handshake, extension_handshake, piece, never };
    const their_id = 7;

    fn poll(self: *Peer) !void {
        self.server.poll();
        for (&self.server.all) |*conn| {
            if (conn.fd >= 0) self.answer(conn) catch self.server.close(conn);
        }
    }

    fn answer(self: *Peer, conn: *Connections.Conn) !void {
        if (self.needs_encryption and conn.crypto == null and !try self.negotiate(conn)) return;
        if (!conn.greeted) {
            if (conn.len < 68 or self.stops_at == .handshake) return;
            if (!isHandshake(conn)) return error.NotAHandshake;
            conn.greeted = true;
            var hello: [68]u8 = conn.buf[0..68].*;
            hello[20 + ext.reserved_byte] = ext.reserved_mask;
            hello[48..68].* = "-XX0001-abcdefghijkl".*;
            try send(conn, &hello);
            take(conn, 68);
            if (self.stops_at == .extension_handshake) return;
            var buf: [128]u8 = undefined;
            const dict = try std.fmt.bufPrint(&buf, "d1:md11:ut_metadatai{d}ee13:metadata_sizei{d}ee", .{ their_id, self.claimed_size orelse self.info.len });
            try sendExtended(conn, ext.handshake_sub_id, dict, "");
        }
        while (conn.len >= 4) {
            const len = std.mem.readInt(u32, conn.buf[0..4], .big);
            if (len > conn.buf.len - 4) return error.TooLong;
            if (conn.len < 4 + len) return;
            if (len > 2 and conn.buf[4] == ext.msg_id and conn.buf[5] == their_id) try self.sendPiece(conn, conn.buf[6 .. 4 + len]);
            take(conn, 4 + len);
        }
    }

    fn isHandshake(conn: *const Connections.Conn) bool {
        return std.mem.startsWith(u8, conn.buf[0..conn.len], "\x13BitTorrent protocol");
    }

    /// Go on with the MSE handshake. Returns whether it is complete.
    fn negotiate(self: *Peer, conn: *Connections.Conn) !bool {
        if (conn.responder == null) {
            if (conn.len < 20) return false;
            if (isHandshake(conn)) return error.NotEncrypted;
            conn.responder = .init(&self.random, &self.hashes, .forced);
            conn.wanted = conn.responder.?.start().recv;
        }
        const responder = &conn.responder.?;
        while (conn.len > 0) {
            const n = @min(conn.len, conn.wanted.len);
            @memcpy(conn.wanted[0..n], conn.buf[0..n]);
            take(conn, n);
            next: switch (responder.feedRecv(n)) {
                .recv => |buf| conn.wanted = buf,
                .send => |bytes| {
                    try send(conn, bytes);
                    continue :next responder.feedSend();
                },
                .complete => {
                    conn.crypto = responder.result();
                    conn.crypto.?.decryptBuf(conn.buf[0..conn.len]);
                    return true;
                },
                .failed => return error.MseFailed,
            }
        }
        return false;
    }

    fn sendPiece(self: *Peer, conn: *Connections.Conn, message: []const u8) !void {
        if (self.stops_at == .piece) return;
        const request = try ut_metadata.decode(testing.allocator, message);
        const size: u32 = @intCast(self.info.len);
        const start = @min(request.piece * ut_metadata.metadata_piece_size, size);
        var piece: [ut_metadata.metadata_piece_size]u8 = undefined;
        const data = piece[0..@min(piece.len, size - start)];
        @memcpy(data, self.info[start..][0..data.len]);
        if (self.wrong and data.len > 0) data[data.len / 2] ^= 1;
        const head = try ut_metadata.encodeData(testing.allocator, request.piece, size);
        defer testing.allocator.free(head);
        try sendExtended(conn, ext.local_ut_metadata_id, head, data);
        self.pieces_sent += 1;
    }

    fn sendExtended(conn: *Connections.Conn, id: u8, head: []const u8, data: []const u8) !void {
        var prefix: [6]u8 = undefined;
        std.mem.writeInt(u32, prefix[0..4], @intCast(2 + head.len + data.len), .big);
        prefix[4..6].* = .{ ext.msg_id, id };
        for ([_][]const u8{ &prefix, head, data }) |part| try send(conn, part);
    }

    fn send(conn: *Connections.Conn, bytes: []const u8) !void {
        if (bytes.len == 0) return;
        var buf: [ut_metadata.metadata_piece_size]u8 = undefined;
        @memcpy(buf[0..bytes.len], bytes);
        if (conn.crypto) |*crypto| crypto.encryptBuf(buf[0..bytes.len]);
        if (try posix.send(conn.fd, buf[0..bytes.len], posix.MSG.NOSIGNAL) != bytes.len) return error.SendTooShort;
    }

    fn take(conn: *Connections.Conn, n: usize) void {
        std.mem.copyForwards(u8, conn.buf[0 .. conn.len - n], conn.buf[n..conn.len]);
        conn.len -= n;
    }
};

/// A daemon, a tracker and peers.
const World = struct {
    el: EventLoop,
    manager: SessionManager,
    loop: MainLoop,
    listen_fd: posix.fd_t = -1,
    dir: fs.TmpDir,
    path: []const u8,
    tracker: Tracker,
    peers: [4]Peer,
    ports: [4]u16,
    info: []const u8,
    hash: [40]u8,

    const Metadata = struct { private: bool = false, pieces: u32 = 1000, name: []const u8 = "real" };

    fn create(metadata: Metadata) !*World {
        const allocator = testing.allocator;
        const self = try allocator.create(World);
        errdefer allocator.destroy(self);
        self.el = EventLoop.initBare(allocator, 1) catch |err| return if (err == error.SystemResources) error.SkipZigTest else err;
        self.el.port = 1;
        self.el.encryption_mode = .disabled;
        self.el.transport_disposition = .tcp_only;
        // Keeps the main loop going, as in the daemon.
        self.el.startPeriodicSync();
        self.manager = .init(allocator);
        self.manager.shared_event_loop = &self.el;
        self.listen_fd = -1;
        self.loop = .{ .event_loop = &self.el, .session_manager = &self.manager, .listen_fd = &self.listen_fd };
        self.dir = fs.tmpDir(.{});
        self.path = try self.dir.dir.realpathAlloc(allocator, ".");

        const hashes = try allocator.alloc(u8, metadata.pieces * 20);
        defer allocator.free(hashes);
        @memset(hashes, 'x');
        self.info = try std.fmt.allocPrint(allocator, "d5:filesld6:lengthi{d}e4:pathl5:a.binee" ++
            "d6:lengthi{d}e4:pathl5:b.bineee4:name{d}:{s}12:piece lengthi4e6:pieces{d}:{s}{s}e", .{
            metadata.pieces * 4 - 1, 1, metadata.name.len, metadata.name, hashes.len, hashes, if (metadata.private) "7:privatei1e" else "",
        });
        var digest: [20]u8 = undefined;
        std.crypto.hash.Sha1.hash(self.info, &digest, .{});
        self.hash = std.fmt.bytesToHex(digest, .lower);

        self.tracker = .{ .server = .{ .listener = try .init() } };
        for (&self.peers, &self.ports) |*peer, *port| {
            peer.* = .{ .server = .{ .listener = try .init() }, .info = self.info, .hashes = .{digest} };
            port.* = peer.server.listener.port;
        }
        return self;
    }

    fn destroy(self: *World) void {
        self.manager.deinit();
        self.el.deinit();
        self.tracker.server.deinit();
        for (&self.peers) |*peer| peer.server.deinit();
        testing.allocator.free(self.info);
        testing.allocator.free(self.path);
        self.dir.cleanup();
        testing.allocator.destroy(self);
    }

    fn tick(self: *World) !void {
        self.loop.tick();
        try self.tracker.poll();
        for (&self.peers) |*peer| try peer.poll();
    }

    fn link(self: *const World, buf: []u8) ![]const u8 {
        return std.fmt.bufPrint(buf, "magnet:?xt=urn:btih:{s}&tr=http%3A%2F%2F127.0.0.1%3A{d}%2Fannounce", .{ &self.hash, self.tracker.server.listener.port });
    }

    fn add(self: *World) !void {
        var buf: [256]u8 = undefined;
        _ = try self.manager.addMagnet(try self.link(&buf), self.path, .{});
    }

    fn session(self: *World) *varuna.daemon.torrent_session.TorrentSession {
        return self.manager.sessions.get(&self.hash).?;
    }

    fn pauseAndExpectSilence(self: *World) !void {
        try self.manager.pauseTorrent(&self.hash);
        try testing.expectEqual(State.paused, (try self.stats()).state);
        for (0..5) |_| try self.tick();
        const announces = self.tracker.announces;
        const connections = self.peers[0].server.accepted;
        for (0..5) |_| try self.tick();
        try testing.expectEqual(announces, self.tracker.announces);
        try testing.expectEqual(connections, self.peers[0].server.accepted);
        try testing.expectEqual(0, self.tracker.server.open() + self.peers[0].server.open());
    }

    /// Let time pass for the metadata fetches.
    fn skipSeconds(self: *World, seconds: i64) !void {
        for (self.el.metadata_fetches.items) |fetch| {
            for (&fetch.slots) |*slot| {
                if (slot.waiting_since) |*since| since.* -= seconds;
            }
        }
        try self.tick();
    }

    fn stats(self: *World) !Stats {
        return self.manager.getStats(&self.hash);
    }

    fn waitForState(self: *World, state: State) !void {
        for (0..patience) |_| {
            const now = try self.stats();
            if (now.state == state) return;
            if (now.state == .@"error") {
                std.debug.print("torrent stopped: {s}\n", .{now.error_msg orelse "?"});
                return error.TorrentFailed;
            }
            try self.tick();
        }
        return error.TestTimedOut;
    }

    fn waitFor(self: *World, counter: *const u32, value: u32) !void {
        for (0..patience) |_| {
            if (counter.* >= value) return;
            try self.tick();
        }
        return error.TestTimedOut;
    }

    fn expectMetadata(self: *World) !void {
        const now = try self.stats();
        try testing.expect(now.has_metadata);
        try testing.expectEqualStrings("real", now.name);
        try testing.expectEqual(4000, now.total_size);
        const files = try self.manager.getSessionFiles(testing.allocator, &self.hash);
        defer SessionManager.freeFileInfos(testing.allocator, files);
        try testing.expectEqual(2, files.len);
        try testing.expectEqualStrings("real/a.bin", files[0].name);
    }
};

test "removing a torrent whose tracker does not answer returns at once" {
    const Request = enum { announce, scrape };
    for (std.enums.values(Request)) |waiting_for| {
        errdefer std.debug.print("waiting for: {t}\n", .{waiting_for});
        const w = try World.create(.{});
        defer w.destroy();
        if (waiting_for == .announce) w.tracker.status = null;
        var buf = std.ArrayList(u8).empty;
        defer buf.deinit(testing.allocator);
        var url_buf: [64]u8 = undefined;
        const url = try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/announce", .{w.tracker.server.listener.port});
        try buf.print(testing.allocator, "d8:announce{d}:{s}4:info{s}e", .{ url.len, url, w.info });

        _ = try w.manager.addTorrent(buf.items, w.path, .{});
        try w.waitFor(switch (waiting_for) {
            .announce => &w.tracker.announces,
            .scrape => &w.tracker.scrapes,
        }, 1);
        try testing.expect(w.tracker.server.open() > 0);
        try w.manager.removeTorrent(&w.hash);
        // The slot of the request is free again, and the tracker sees the end.
        for (0..patience) |_| {
            if (w.tracker.server.open() == 0) break;
            try w.tick();
        } else return error.TestTimedOut;
    }
}

test "a magnet link becomes a download" {
    const w = try World.create(.{});
    defer w.destroy();
    w.tracker.peers = w.ports[0..1];
    try w.add();
    try testing.expectEqual(State.metadata_fetching, (try w.stats()).state);
    try testing.expectEqualStrings(&w.hash, (try w.stats()).name);
    try w.waitForState(.downloading);
    try w.expectMetadata();
    // The peers are known already: the download does not wait for the tracker.
    try w.waitFor(&w.peers[0].server.accepted, 2);
}

test "metadata is asked for with the encryption that is set" {
    const Case = struct { mode: mse.EncryptionMode, peer_needs_encryption: bool, connections: u32, gets_metadata: bool = true };
    for ([_]Case{
        .{ .mode = .forced, .peer_needs_encryption = true, .connections = 1 },
        .{ .mode = .preferred, .peer_needs_encryption = true, .connections = 1 },
        .{ .mode = .preferred, .peer_needs_encryption = false, .connections = 2 },
        .{ .mode = .forced, .peer_needs_encryption = false, .connections = 1, .gets_metadata = false },
    }) |case| {
        errdefer std.debug.print("case: {any}\n", .{case});
        const w = try World.create(.{});
        defer w.destroy();
        w.el.encryption_mode = case.mode;
        w.peers[0].needs_encryption = case.peer_needs_encryption;
        w.tracker.peers = w.ports[0..1];
        try w.add();
        if (case.gets_metadata) {
            try w.waitFor(&w.peers[0].pieces_sent, 1);
            try testing.expectEqual(case.connections, w.peers[0].server.accepted);
            try w.waitForState(.downloading);
            try w.expectMetadata();
        } else {
            try w.waitFor(&w.peers[0].server.accepted, 1);
            for (0..10) |_| try w.tick();
            try testing.expectEqual(case.connections, w.peers[0].server.accepted);
            try testing.expectEqual(0, w.peers[0].pieces_sent);
        }
    }
}

test "a magnet link whose tracker knows no peers waits before it asks again" {
    const w = try World.create(.{});
    defer w.destroy();
    try w.add();
    try w.waitFor(&w.tracker.announces, 1);
    for (0..20) |_| try w.tick();
    try testing.expectEqual(1, w.tracker.announces);
    try testing.expectEqual(State.metadata_fetching, (try w.stats()).state);
}

test "removing a magnet link in any phase leaves nothing behind that uses it" {
    const Phase = enum { added, announcing, connecting, handshake, waiting_for_a_piece, waiting_to_retry };
    for (std.enums.values(Phase)) |phase| {
        errdefer std.debug.print("phase: {t}\n", .{phase});
        const w = try World.create(.{});
        defer w.destroy();
        w.tracker.peers = w.ports[0..1];
        switch (phase) {
            .added, .connecting, .waiting_to_retry => {},
            .announcing => w.tracker.status = null,
            .handshake => w.peers[0].stops_at = .handshake,
            .waiting_for_a_piece => w.peers[0].stops_at = .piece,
        }
        if (phase == .waiting_to_retry) w.tracker.peers = &.{};
        try w.add();
        if (phase != .added) try w.waitFor(&w.tracker.announces, 1);
        switch (phase) {
            .added, .announcing => {},
            .connecting => for (0..patience) |_| {
                if (w.el.metadata_fetches.items.len > 0) break;
                try w.tick();
            } else return error.TestTimedOut,
            .handshake, .waiting_for_a_piece => {
                try w.waitFor(&w.peers[0].server.accepted, 1);
                for (0..5) |_| try w.tick();
            },
            .waiting_to_retry => for (0..5) |_| try w.tick(),
        }
        try w.manager.removeTorrent(&w.hash);
        w.tracker.status = 200;
        for (0..5) |_| try w.tick();
        try testing.expectEqual(0, w.el.metadata_fetches.items.len);
        try testing.expectEqual(0, w.tracker.server.open() + w.peers[0].server.open());
    }
}

test "a magnet link pauses and resumes in any phase" {
    const w = try World.create(.{});
    defer w.destroy();
    w.tracker.peers = w.ports[0..1];
    w.tracker.status = null;
    try w.add();
    try w.waitFor(&w.tracker.announces, 1);
    try w.pauseAndExpectSilence();

    w.tracker.status = 200;
    w.peers[0].stops_at = .piece;
    try w.manager.resumeTorrent(&w.hash);
    try w.waitFor(&w.peers[0].server.accepted, 1);
    for (0..5) |_| try w.tick();
    try testing.expect(std.mem.indexOf(u8, w.tracker.request(), "event=started") != null);
    try testing.expect(std.mem.indexOf(u8, w.tracker.request(), "left=0") == null);
    try w.pauseAndExpectSilence();

    w.peers[0].stops_at = .never;
    try w.manager.resumeTorrent(&w.hash);
    try w.waitForState(.downloading);
    try w.expectMetadata();
    try w.pauseAndExpectSilence();
    try w.manager.resumeTorrent(&w.hash);
    try w.waitForState(.downloading);
}

test "a pause while a magnet link becomes a torrent holds" {
    const w = try World.create(.{});
    defer w.destroy();
    w.tracker.peers = w.ports[0..1];
    try w.add();
    try w.waitForState(.checking);
    try w.manager.pauseTorrent(&w.hash);
    try w.waitForState(.paused);
    try w.expectMetadata();
}

test "peers that lie about the metadata, or say nothing, do not hide the honest one" {
    const w = try World.create(.{});
    defer w.destroy();
    w.tracker.peers = &w.ports;
    w.peers[0].wrong = true;
    w.peers[1].claimed_size = 100;
    w.peers[2].claimed_size = @intCast(w.info.len + 1);
    try w.add();
    try w.waitForState(.downloading);
    try w.expectMetadata();
    try testing.expect(w.peers[0].pieces_sent > 0);
}

test "a silent peer makes room for the next one" {
    const w = try World.create(.{});
    defer w.destroy();
    w.tracker.peers = &w.ports;
    w.peers[0].stops_at = .handshake;
    w.peers[1].stops_at = .extension_handshake;
    w.peers[2].stops_at = .piece;
    try w.add();
    for (0..3) |i| try w.waitFor(&w.peers[i].server.accepted, 1);
    for (0..5) |_| try w.tick();
    try testing.expectEqual(0, w.peers[3].server.accepted);
    try w.skipSeconds(MetadataFetch.patience_s + 1);
    try w.waitForState(.downloading);
}

test "a magnet link asks again when all peers have failed" {
    const w = try World.create(.{});
    defer w.destroy();
    w.tracker.peers = w.ports[0..1];
    w.peers[0].wrong = true;
    try w.add();
    try w.waitFor(&w.peers[0].pieces_sent, 1);
    for (0..10) |_| try w.tick();
    try testing.expectEqual(State.metadata_fetching, (try w.stats()).state);
    try testing.expectEqual(1, w.peers[0].server.accepted);

    // It is asked again later, not at once, and less often each time.
    const known = &w.session().magnet_peers.items[0];
    for ([_]i64{ 5, 10, 20 }, 1..) |delay, tries| {
        for (0..patience) |_| {
            if (!known.asked) break;
            try w.tick();
        } else return error.TestTimedOut;
        try testing.expectEqual(tries, w.peers[0].server.accepted);
        const wait = known.retry_time - Clock.realClock().now();
        try testing.expect(wait <= delay and wait > @divTrunc(delay, 2));
        known.retry_time = 0;
        try w.waitFor(&w.peers[0].server.accepted, @intCast(tries + 1));
    }

    // A peer that is new does not have to wait for the next round.
    const late = try net.Address.parseIp4("127.0.0.1", w.ports[1]);
    try testing.expectEqual(1, try w.manager.addManualPeers(&w.hash, &.{late}));
    try testing.expectEqual(0, try w.manager.addManualPeers(&w.hash, &.{late}));
    try w.waitForState(.downloading);
}

test "a magnet link without trackers waits for peers from the user or the DHT" {
    for ([_]enum { user, dht }{ .user, .dht }) |source| {
        const w = try World.create(.{});
        defer w.destroy();
        var buf: [128]u8 = undefined;
        _ = try w.manager.addMagnet(try std.fmt.bufPrint(&buf, "magnet:?xt=urn:btih:{s}", .{&w.hash}), w.path, .{});
        for (0..10) |_| try w.tick();
        try testing.expectEqual(State.metadata_fetching, (try w.stats()).state);

        const peer = try net.Address.parseIp4("127.0.0.1", w.ports[0]);
        switch (source) {
            .user => _ = try w.manager.addManualPeers(&w.hash, &.{peer}),
            .dht => {
                const finder = w.el.magnet_peers.?;
                finder.found(finder.context, @splat(9), &.{peer}); // nobody's
                var hash: [20]u8 = undefined;
                _ = try std.fmt.hexToBytes(&hash, &w.hash);
                finder.found(finder.context, hash, &.{peer});
            },
        }
        try w.waitForState(.downloading);
        try w.expectMetadata();
    }
}

test "a tracker that the user adds to a magnet link is asked at once" {
    const w = try World.create(.{});
    defer w.destroy();
    w.tracker.peers = w.ports[0..1];
    var buf: [128]u8 = undefined;
    _ = try w.manager.addMagnet(try std.fmt.bufPrint(&buf, "magnet:?xt=urn:btih:{s}", .{&w.hash}), w.path, .{});
    for (0..5) |_| try w.tick();
    var url_buf: [64]u8 = undefined;
    const url = try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/announce", .{w.tracker.server.listener.port});
    try w.manager.addTrackers(&w.hash, &.{url});
    try w.waitForState(.downloading);
}

test "a private magnet link uses only the peers of its tracker for the download" {
    const w = try World.create(.{ .private = true });
    defer w.destroy();
    w.tracker.peers = w.ports[1..2];
    w.peers[1].stops_at = .handshake;
    try w.add();
    // Nobody knows that it is private before the metadata is here.
    _ = try w.manager.addManualPeers(&w.hash, &.{try net.Address.parseIp4("127.0.0.1", w.ports[0])});
    try w.waitFor(&w.peers[1].server.accepted, 1);
    try w.waitForState(.downloading);
    try testing.expect((try w.stats()).is_private);
    const before = w.peers[0].server.accepted;
    try w.waitFor(&w.peers[1].server.accepted, 2);
    for (0..10) |_| try w.tick();
    try testing.expectEqual(before, w.peers[0].server.accepted);
}

test "a failed announce is repeated soon, with its event" {
    const w = try World.create(.{});
    defer w.destroy();
    w.tracker.status = 503;
    try w.add();
    try w.waitFor(&w.tracker.announces, 1);
    for (0..10) |_| try w.tick();
    try testing.expectEqual(1, w.tracker.announces);
    const wait = (try w.stats()).reannounce_in;
    try testing.expect(wait > 20 and wait <= 30);

    w.tracker.status = 200;
    w.session().next_announce_time.store(1, .release);
    try w.waitFor(&w.tracker.announces, 2);
    try testing.expect(std.mem.indexOf(u8, w.tracker.request(), "event=started") != null);
    for (0..10) |_| try w.tick();
    try testing.expect((try w.stats()).reannounce_in > 1000);
}

test "a magnet link that exists already is refused and stays as it is" {
    const w = try World.create(.{});
    defer w.destroy();
    w.tracker.peers = w.ports[0..1];
    try w.add();
    try testing.expectError(error.TorrentAlreadyExists, w.add());
    try w.waitForState(.downloading);
    try testing.expectError(error.TorrentAlreadyExists, w.add());
    try w.expectMetadata();
}

test "a name from the user or the link survives the metadata" {
    for ([_]?[]const u8{ "mine", null }) |from_user| {
        const w = try World.create(.{});
        defer w.destroy();
        w.tracker.peers = w.ports[0..1];
        var link_buf: [256]u8 = undefined;
        var buf: [300]u8 = undefined;
        const link = try std.fmt.bufPrint(&buf, "{s}&dn=from+the+link", .{try w.link(&link_buf)});
        _ = try w.manager.addMagnet(link, w.path, if (from_user) |name| .{ .name = name } else .{});
        try w.waitForState(.downloading);
        try testing.expectEqualStrings(from_user orelse "from the link", (try w.stats()).name);
    }
}

test "metadata that cannot be used stops the magnet link with a reason" {
    const w = try World.create(.{ .name = "../../evil" });
    defer w.destroy();
    w.tracker.peers = w.ports[0..1];
    try w.add();
    for (0..patience) |_| {
        if ((try w.stats()).state == .@"error") break;
        try w.tick();
    } else return error.TestTimedOut;
    try testing.expect(std.mem.indexOf(u8, (try w.stats()).error_msg.?, "cannot be used") != null);
}

test "crafted metadata stops only its own magnet link" {
    const w = try World.create(.{});
    defer w.destroy();
    const levels = 200_000;
    const nested = try testing.allocator.alloc(u8, 2 * levels);
    defer testing.allocator.free(nested);
    @memset(nested[0..levels], 'l');
    @memset(nested[levels..], 'e');
    const deep = try std.fmt.allocPrint(testing.allocator, "d1:a{s}e", .{nested});
    defer testing.allocator.free(deep);

    const huge_file = "d6:lengthi9223372036854775807e4:pathl1:aee";
    const crafted = [_][]const u8{
        deep,
        "d6:lengthi4e4:name18446744073709551610:real12:piece lengthi4e6:pieces20:xxxxxxxxxxxxxxxxxxxxe",
        // The sum is 2^64 + 4: it fits the one piece if it wraps.
        "d5:filesl" ++ huge_file ++ huge_file ++ "d6:lengthi6e4:pathl1:bee" ++
            "e4:name4:real12:piece lengthi4e6:pieces20:xxxxxxxxxxxxxxxxxxxxe",
    };
    for (crafted, 0..) |info, i| {
        errdefer std.debug.print("crafted metadata {d}\n", .{i});
        w.peers[1].info = info;
        var digest: [20]u8 = undefined;
        std.crypto.hash.Sha1.hash(info, &digest, .{});
        const hash = std.fmt.bytesToHex(digest, .lower);
        var buf: [64]u8 = undefined;
        _ = try w.manager.addMagnet(try std.fmt.bufPrint(&buf, "magnet:?xt=urn:btih:{s}", .{&hash}), w.path, .{});
        const peer = try net.Address.parseIp4("127.0.0.1", w.ports[1]);
        try testing.expectEqual(1, try w.manager.addManualPeers(&hash, &.{peer}));
        for (0..patience) |_| {
            if ((try w.manager.getStats(&hash)).state != .metadata_fetching) break;
            try w.tick();
        } else return error.TestTimedOut;
        const stats = try w.manager.getStats(&hash);
        try testing.expectEqual(State.@"error", stats.state);
        try testing.expect(std.mem.indexOf(u8, stats.error_msg.?, "cannot be used") != null);
    }

    // The daemon goes on with the others.
    w.tracker.peers = w.ports[0..1];
    try w.add();
    try w.waitForState(.downloading);
    try w.expectMetadata();
}
