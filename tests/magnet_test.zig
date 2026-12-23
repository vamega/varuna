//! Magnet links, from the link to the download, in a daemon without a
//! process: its main loop, session manager and event loop are the real ones.
//! The tracker and the peers are sockets on loopback that the test answers.

const std = @import("std");
const fs = @import("fs_compat");
const net = @import("net_compat");
const posix = @import("posix_compat");
const varuna = @import("varuna");

const ext = varuna.net.extensions;
const ut_metadata = varuna.net.ut_metadata;
const EventLoop = varuna.io.event_loop.EventLoop;
const MainLoop = varuna.daemon.main_loop.MainLoopOf(varuna.io.backend.RealIO);
const SessionManager = varuna.daemon.session_manager.SessionManager;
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
    const Conn = struct { fd: posix.fd_t = -1, buf: [4096]u8 = undefined, len: usize = 0, greeted: bool = false };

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
            if (n == 0) self.close(conn) else conn.len += n;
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
            const status = self.status orelse continue;
            var body: [512]u8 = undefined;
            var w = std.Io.Writer.fixed(&body);
            try w.print("d8:intervali1800e5:peers{d}:", .{self.peers.len * 6});
            for (self.peers) |port| {
                try w.writeAll(&.{ 127, 0, 0, 1 });
                try w.writeInt(u16, port, .big);
            }
            try w.writeAll("e");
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

    const Stage = enum { handshake, extension_handshake, piece, never };
    const their_id = 7;

    fn poll(self: *Peer) !void {
        self.server.poll();
        for (&self.server.all) |*conn| {
            if (conn.fd >= 0) self.answer(conn) catch self.server.close(conn);
        }
    }

    fn answer(self: *Peer, conn: *Connections.Conn) !void {
        if (!conn.greeted) {
            if (conn.len < 68 or self.stops_at == .handshake) return;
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
        if (bytes.len > 0 and try posix.send(conn.fd, bytes, posix.MSG.NOSIGNAL) != bytes.len) return error.SendTooShort;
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

    const Metadata = struct { private: bool = false, pieces: u32 = 1000 };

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
            "d6:lengthi{d}e4:pathl5:b.bineee4:name4:real12:piece lengthi4e6:pieces{d}:{s}{s}e", .{
            metadata.pieces * 4 - 1, 1, hashes.len, hashes, if (metadata.private) "7:privatei1e" else "",
        });
        var digest: [20]u8 = undefined;
        std.crypto.hash.Sha1.hash(self.info, &digest, .{});
        self.hash = std.fmt.bytesToHex(digest, .lower);

        self.tracker = .{ .server = .{ .listener = try .init() } };
        for (&self.peers, &self.ports) |*peer, *port| {
            peer.* = .{ .server = .{ .listener = try .init() }, .info = self.info };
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
        return std.fmt.bufPrint(buf, "magnet:?xt=urn:btih:{s}&dn=from+the+link&tr=http%3A%2F%2F127.0.0.1%3A{d}%2Fannounce", .{ &self.hash, self.tracker.server.listener.port });
    }

    fn add(self: *World) !void {
        var buf: [256]u8 = undefined;
        _ = try self.manager.addMagnet(try self.link(&buf), self.path, .{});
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
    const w = try World.create(.{});
    defer w.destroy();
    w.tracker.status = null;
    var buf = std.ArrayList(u8).empty;
    defer buf.deinit(testing.allocator);
    var url_buf: [64]u8 = undefined;
    const url = try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/announce", .{w.tracker.server.listener.port});
    try buf.print(testing.allocator, "d8:announce{d}:{s}4:info{s}e", .{ url.len, url, w.info });

    _ = try w.manager.addTorrent(buf.items, w.path, .{});
    try w.waitFor(&w.tracker.announces, 1);
    try w.manager.removeTorrent(&w.hash);
    // The slot of the request is free again, and the tracker sees the end.
    for (0..patience) |_| {
        if (w.tracker.server.open() == 0) break;
        try w.tick();
    } else return error.TestTimedOut;
}
