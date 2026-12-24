//! A tracker and peers that have metadata: sockets on loopback that answer when
//! the test calls `poll`.

const std = @import("std");
const net = @import("net_compat");
const posix = @import("posix_compat");
const varuna = @import("varuna");

const ext = varuna.net.extensions;
const mse = varuna.crypto.mse;
const ut_metadata = varuna.net.ut_metadata;
const testing = std.testing;

pub const Listener = struct {
    fd: posix.fd_t,
    port: u16,

    pub fn init() !Listener {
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
pub const Connections = struct {
    const Conn = struct { fd: posix.fd_t = -1, number: u32 = 0, buf: [4096]u8 = undefined, len: usize = 0, greeted: bool = false, answered: bool = false, responder: ?mse.MseResponderHandshake = null, wanted: []u8 = &.{}, crypto: ?mse.PeerCrypto = null };

    listener: Listener,
    all: [16]Conn = @splat(.{}),
    accepted: u32 = 0,

    pub fn deinit(self: *Connections) void {
        for (&self.all) |*conn| self.close(conn);
        posix.close(self.listener.fd);
    }

    fn close(_: *Connections, conn: *Conn) void {
        if (conn.fd >= 0) posix.close(conn.fd);
        conn.* = .{};
    }

    /// Take new connections and new bytes.
    pub fn poll(self: *Connections) void {
        for (&self.all) |*conn| {
            if (conn.fd < 0) {
                conn.fd = posix.accept(self.listener.fd, null, null, posix.SOCK.NONBLOCK) catch continue;
                conn.number = self.accepted;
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

    pub fn open(self: *const Connections) u32 {
        var count: u32 = 0;
        for (self.all) |conn| count += @intFromBool(conn.fd >= 0);
        return count;
    }
};

pub const Tracker = struct {
    server: Connections,
    announces: u32 = 0,
    scrapes: u32 = 0,
    last: [1024]u8 = undefined,
    last_len: usize = 0,
    /// null leaves requests without an answer until it is set.
    status: ?u16 = 200,
    peers: []const u16 = &.{},

    pub fn poll(self: *Tracker) !void {
        self.server.poll();
        for (&self.server.all) |*conn| {
            if (conn.fd < 0 or conn.answered) continue;
            const end = std.mem.indexOf(u8, conn.buf[0..conn.len], "\r\n") orelse continue;
            const is_new = !conn.greeted;
            conn.greeted = true;
            if (is_new and std.mem.startsWith(u8, &conn.buf, "GET /announce?")) {
                self.announces += 1;
                self.last_len = @min(end, self.last.len);
                @memcpy(self.last[0..self.last_len], conn.buf[0..self.last_len]);
            }
            // A scrape never gets an answer.
            if (std.mem.startsWith(u8, &conn.buf, "GET /scrape?")) {
                self.scrapes += 1;
                conn.answered = true;
                continue;
            }
            const status = self.status orelse continue;
            conn.answered = true;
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

    pub fn request(self: *const Tracker) []const u8 {
        return self.last[0..self.last_len];
    }
};

/// Our public key for a shared secret with a zero byte in front.
fn keyForShortSecret(other_public: [mse.dh_key_size]u8) [mse.dh_key_size]u8 {
    const prime: mse.U768 = .fromBytes(mse.dh_prime_bytes);
    const other: mse.U768 = .fromBytes(other_public);
    // The private key is 1, 2, 3 and so on.
    var public: mse.U768 = .fromU64(2);
    var secret = other;
    while (secret.toBytes()[0] != 0) {
        public = mse.U768.mulMod(public, .fromU64(2), prime);
        secret = mse.U768.mulMod(secret, other, prime);
    }
    return public.toBytes();
}

pub const Peer = struct {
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
    /// Those that it knows.
    hashes: [1][20]u8 = .{@splat(0)},
    random: varuna.runtime.Random = .simRandom(1),
    /// The connections, from bit 0 on, that get a shared secret which starts with
    /// a zero byte. Like libtorrent, the peer then finds no torrent and hangs up.
    short_secrets: u16 = 0,
    encrypted: u32 = 0,

    const Stage = enum { handshake, extension_handshake, piece, never };
    const their_id = 7;

    pub fn poll(self: *Peer) !void {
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
            if (self.short_secrets >> @intCast(conn.number) & 1 == 1) return sendKeyForShortSecret(conn);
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
                    self.encrypted += 1;
                    conn.crypto = responder.result();
                    conn.crypto.?.decryptBuf(conn.buf[0..conn.len]);
                    return true;
                },
                .failed => return error.MseFailed,
            }
        }
        return false;
    }

    fn sendKeyForShortSecret(conn: *Connections.Conn) !bool {
        if (conn.answered) return error.TorrentNotFound;
        if (conn.len < mse.dh_key_size) return false;
        const dialed: [mse.dh_key_size]u8 = conn.buf[0..mse.dh_key_size].*;
        try send(conn, &keyForShortSecret(dialed));
        conn.answered = true;
        conn.len = 0;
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
