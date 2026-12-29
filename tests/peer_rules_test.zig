//! Rules a peer connection must follow, checked over the wire: a remote peer
//! sends real frames into `EventLoopOf(SimIO)` and the tests look at what it gets
//! back. Every test here catches a seeded bug that the rest of the suite missed.

const std = @import("std");
const printReport = @import("logging").report;
const testing = std.testing;
const net = @import("net_compat");
const posix = @import("posix_compat");
const varuna = @import("varuna");
const property = @import("property.zig");

const ifc = varuna.io.io_interface;
const SimIO = varuna.io.sim_io.SimIO;
const EventLoop = varuna.io.event_loop.EventLoopOf(SimIO);
const Hasher = varuna.io.hasher.Hasher;
const Session = varuna.torrent.session.Session;
const PieceTracker = varuna.torrent.piece_tracker.PieceTracker;
const Bitfield = varuna.bitfield.Bitfield;
const BanList = varuna.net.ban_list.BanList;
const SmartBan = varuna.net.smart_ban.SmartBan;
const Sha1 = varuna.crypto.Sha1;

const block_size = 16 * 1024;
const data_fd: posix.fd_t = 50;

const Id = enum(u8) { choke = 0, unchoke = 1, interested = 2, have = 4, bitfield = 5, request = 6, piece = 7, cancel = 8, extended = 20, _ };
const Direction = enum { we_dialed, they_dialed };

const Remote = struct {
    slot: u16,
    /// The event loop's end of the connection, and ours.
    local: posix.fd_t,
    far: posix.fd_t,
    address: net.Address,
    recv: ifc.Completion = .{},
    buf: [64 * 1024]u8 = undefined,
    inbox: std.ArrayList(u8) = .empty,
    /// Number of requests that `Swarm.answerOne` has answered.
    answered: usize = 0,
    /// It reads no more.
    is_deaf: bool = false,

    fn onRecv(ud: ?*anyopaque, _: *ifc.Completion, result: ifc.Result) ifc.CallbackAction {
        const self: *Remote = @ptrCast(@alignCast(ud.?));
        const n = result.recv catch return .disarm;
        if (n == 0) return .disarm;
        self.inbox.appendSlice(testing.allocator, self.buf[0..n]) catch @panic("OOM");
        return if (self.is_deaf) .disarm else .rearm;
    }

    /// The `n`th message with this id that the event loop sent, without its id.
    fn heard(self: *const Remote, id: Id, n: usize) ?[]const u8 {
        var rest: []const u8 = self.inbox.items;
        if (rest.len < 68) return null;
        rest = rest[68..]; // handshake
        var seen: usize = 0;
        while (rest.len >= 4) {
            const len = std.mem.readInt(u32, rest[0..4], .big);
            if (rest.len < 4 + len) return null;
            const msg = rest[4..][0..len];
            rest = rest[4 + len ..];
            if (len == 0 or msg[0] != @backingInt(id)) continue;
            if (seen == n) return msg[1..];
            seen += 1;
        }
        return null;
    }

    fn requestsFor(self: *const Remote, piece: u32) usize {
        var count: usize = 0;
        var i: usize = 0;
        while (self.heard(.request, i)) |msg| : (i += 1) {
            if (std.mem.readInt(u32, msg[0..4], .big) == piece) count += 1;
        }
        return count;
    }
};

const Swarm = struct {
    el: EventLoop,
    tid: varuna.io.event_loop.TorrentId,
    session: Session,
    tracker: PieceTracker,
    ban_list: BanList,
    smart_ban: SmartBan,
    data: []u8,
    torrent: []u8,
    piece_size: u32,
    fds: [1]posix.fd_t = .{data_fd},
    remotes: std.ArrayList(*Remote) = .empty,

    const Options = struct {
        pieces: u32,
        piece_size: u32 = block_size,
        /// Size of the last piece.
        last_piece: ?u32 = null,
        have: []const u32 = &.{},
        private: bool = false,
        /// The torrent holds only this byte.
        fill: ?u8 = null,
        seed: u64 = 0,
    };

    fn create(opts: Options) !*Swarm {
        const a = testing.allocator;
        const self = try a.create(Swarm);
        errdefer a.destroy(self);
        const total = opts.piece_size * (opts.pieces - 1) + (opts.last_piece orelse opts.piece_size);

        const data = try a.alloc(u8, total);
        errdefer a.free(data);
        for (data, 0..) |*b, i| b.* = opts.fill orelse @truncate(i *% 31 +% i / 256);

        var torrent: std.ArrayList(u8) = .empty;
        errdefer torrent.deinit(a);
        try torrent.print(a, "d8:announce8:http://t4:infod6:lengthi{d}e4:name1:f12:piece lengthi{d}e6:pieces{d}:", .{ total, opts.piece_size, opts.pieces * 20 });
        for (0..opts.pieces) |i| {
            const start = i * opts.piece_size;
            var hash: [20]u8 = undefined;
            Sha1.hash(data[start..@min(start + opts.piece_size, total)], &hash, .{});
            try torrent.appendSlice(a, &hash);
        }
        try torrent.appendSlice(a, if (opts.private) "7:privatei1eee" else "ee");

        var complete = try Bitfield.init(a, opts.pieces);
        defer complete.deinit(a);
        for (opts.have) |i| try complete.set(i);

        self.* = .{
            .el = undefined,
            .tid = undefined,
            .session = undefined,
            .tracker = undefined,
            .ban_list = .init(a),
            .smart_ban = .init(a),
            .data = data,
            .torrent = try torrent.toOwnedSlice(a),
            .piece_size = opts.piece_size,
        };
        self.session = try Session.load(a, self.torrent, "/unused");
        self.tracker = try PieceTracker.init(a, opts.pieces, opts.piece_size, total, &complete, 0);
        self.el = try EventLoop.initBareWithIO(a, try SimIO.init(a, .{
            .socket_capacity = 16,
            .recv_queue_capacity_bytes = 256 * 1024,
            .pending_capacity = 1024,
            .seed = opts.seed,
        }), 0);
        self.el.hasher = try Hasher.simInit(a, 0);
        self.el.encryption_mode = .disabled;
        self.el.clock = varuna.runtime.Clock.simAtSecs(1_000_000);
        self.el.ban_list = &self.ban_list;
        self.el.smart_ban = &self.smart_ban;
        try self.el.io.setFileBytes(data_fd, data);
        self.tid = try self.el.addTorrentWithKey(&self.session, &self.tracker, &self.fds, &.{}, @splat('v'), null, opts.private);
        self.el.setTorrentCompletePieces(self.tid, &self.tracker.complete);
        return self;
    }

    fn destroy(self: *Swarm) void {
        const a = testing.allocator;
        self.el.deinit();
        for (self.remotes.items) |r| {
            r.inbox.deinit(a);
            a.destroy(r);
        }
        self.remotes.deinit(a);
        self.smart_ban.deinit();
        self.ban_list.deinit();
        self.tracker.deinit(a);
        self.session.deinit(a);
        a.free(self.torrent);
        a.free(self.data);
        a.destroy(self);
    }

    fn run(self: *Swarm) !void {
        for (0..12) |_| try self.el.tick();
    }

    /// Connects a remote peer and finishes the BitTorrent handshake.
    fn connect(self: *Swarm, direction: Direction) !*Remote {
        return self.connectWithHash(direction, self.session.metainfo.info_hash);
    }

    fn connectWithHash(self: *Swarm, direction: Direction, info_hash: [20]u8) !*Remote {
        const r = try self.open(direction);
        try self.el.io.pushSocketRecvBytes(r.local, &handshakeFor(info_hash));
        try self.run();
        return r;
    }

    /// Opens the connection only.
    fn open(self: *Swarm, direction: Direction) !*Remote {
        const pair = try self.el.io.createSocketpair();
        const r = try testing.allocator.create(Remote);
        r.* = .{
            .slot = undefined,
            .local = pair[0],
            .far = pair[1],
            .address = .initIp4(.{ 10, 0, 0, @intCast(self.remotes.items.len + 1) }, 6881),
        };
        try self.remotes.append(testing.allocator, r);
        r.slot = switch (direction) {
            .we_dialed => try self.el.addConnectedPeerWithAddress(r.local, self.tid, r.address),
            .they_dialed => try self.el.addInboundPeer(self.tid, r.local, r.address),
        };
        try self.el.io.recv(.{ .fd = r.far, .buf = &r.buf }, &r.recv, r, Remote.onRecv);
        return r;
    }

    fn say(self: *Swarm, r: *Remote, id: Id, parts: []const []const u8) !void {
        var len: u32 = 1;
        for (parts) |p| len += @intCast(p.len);
        var head: [5]u8 = undefined;
        std.mem.writeInt(u32, head[0..4], len, .big);
        head[4] = @backingInt(id);
        try self.el.io.pushSocketRecvBytes(r.local, &head);
        for (parts) |p| try self.el.io.pushSocketRecvBytes(r.local, p);
        try self.run();
    }

    fn request(self: *Swarm, r: *Remote, piece: u32, offset: u32, len: u32) !void {
        try self.say(r, .request, &.{ &be(piece), &be(offset), &be(len) });
    }

    /// Delivers the block. A corrupt one differs from the real data in one byte.
    fn deliver(self: *Swarm, r: *Remote, piece: u32, block: u32, quality: enum { good, corrupt }) !void {
        const start = piece * self.piece_size + block * block_size;
        const bytes = try testing.allocator.dupe(u8, self.data[start..@min(start + block_size, self.data.len)]);
        defer testing.allocator.free(bytes);
        if (quality == .corrupt) bytes[7] ^= 0xff;
        try self.say(r, .piece, &.{ &be(piece), &be(block * block_size), bytes });
    }

    /// Answers the oldest request that has no answer yet.
    fn answerOne(self: *Swarm, r: *Remote) !bool {
        const msg = r.heard(.request, r.answered) orelse return false;
        r.answered += 1;
        const piece = std.mem.readInt(u32, msg[0..4], .big);
        const offset = std.mem.readInt(u32, msg[4..8], .big);
        try self.deliver(r, piece, offset / block_size, .good);
        return true;
    }

    fn hangUp(self: *Swarm, r: *Remote) !void {
        self.el.io.closeSocket(r.far);
        try self.run();
    }

    fn isConnected(self: *Swarm, r: *const Remote) bool {
        return self.el.peers[r.slot].fd == r.local;
    }

    fn isBanned(self: *Swarm, r: *const Remote) bool {
        return self.ban_list.isBanned(r.address);
    }
};

fn handshakeFor(info_hash: [20]u8) [68]u8 {
    var hs: [68]u8 = @splat(0);
    hs[0] = 19;
    @memcpy(hs[1..20], "BitTorrent protocol");
    hs[25] = 0x10; // extension protocol
    @memcpy(hs[28..48], &info_hash);
    @memcpy(hs[48..68], "-XX0000-abcdefghijkl");
    return hs;
}

fn be(x: u32) [4]u8 {
    return std.mem.toBytes(std.mem.nativeToBig(u32, x));
}

test "a peer may announce a frame of at most one MiB" {
    const limit = 1024 * 1024;
    for ([_]u32{ limit - 1, limit, limit + 1, std.math.maxInt(u32) }) |len| {
        const s = try Swarm.create(.{ .pieces = 1 });
        defer s.destroy();
        const r = try s.connect(.they_dialed);
        try testing.expect(s.isConnected(r));

        // The length alone must decide whether to wait for the body.
        try s.el.io.pushSocketRecvBytes(r.local, &be(len));
        try s.run();
        try testing.expectEqual(len <= limit, s.isConnected(r));
        if (len <= limit) {
            const peer = &s.el.peers[r.slot];
            try testing.expectEqual(.active_recv_body, peer.state);
            try testing.expectEqual(len, peer.body_expected);
        }
    }
}

// ── Serving ──────────────────────────────────────────────────

test "a REQUEST over 128 KiB spends no upload allowance and starts no read" {
    const limit = 128 * 1024;
    // Both requests fit in the piece. Only the block size limit can refuse one.
    const s = try Swarm.create(.{ .pieces = 1, .piece_size = 2 * limit, .have = &.{0} });
    defer s.destroy();
    const r = try s.connect(.they_dialed);
    try s.say(r, .interested, &.{});
    s.el.setGlobalUlLimit(limit);
    s.el.io.config.faults.read_latency_ns = std.time.ns_per_s;

    try s.request(r, 0, 0, limit + 1);
    try testing.expectEqual(limit, s.el.allowance(s.tid, .upload));
    try testing.expectEqual(0, s.el.pending_reads.items.len);
    try testing.expectEqual(null, r.heard(.piece, 0));

    // No time has passed on the rate limiter's clock.
    try s.request(r, 0, 0, limit);
    try testing.expectEqual(0, s.el.allowance(s.tid, .upload));
    try testing.expectEqual(1, s.el.pending_reads.items.len);
    try s.el.io.advance(2 * std.time.ns_per_s);
    try s.run();
    const answer = r.heard(.piece, 0) orelse return error.RequestIgnored;
    try testing.expectEqualSlices(u8, s.data[0..limit], answer[8..]);
    try testing.expectEqual(null, r.heard(.piece, 1));
}

test "REQUEST is answered whichever side opened the connection" {
    // Regression for 3af560a: only peers that had dialed us were served.
    for ([_]Direction{ .we_dialed, .they_dialed }) |direction| {
        const s = try Swarm.create(.{ .pieces = 2, .have = &.{0} });
        defer s.destroy();
        const r = try s.connect(direction);
        try s.say(r, .interested, &.{});
        try s.request(r, 0, 0, block_size);
        const answer = r.heard(.piece, 0) orelse return error.RequestIgnored;
        try testing.expectEqualSlices(u8, s.data[0..block_size], answer[8..]);
    }
}

test "a piece we have not verified is never served" {
    const s = try Swarm.create(.{ .pieces = 2, .have = &.{0} });
    defer s.destroy();
    const r = try s.connect(.they_dialed);
    try s.say(r, .interested, &.{});
    try s.request(r, 1, 0, block_size);
    try testing.expectEqual(null, r.heard(.piece, 0));
}

test "a REQUEST past the end of a piece is not served" {
    const s = try Swarm.create(.{ .pieces = 2, .last_piece = 1000, .have = &.{ 0, 1 } });
    defer s.destroy();
    const r = try s.connect(.they_dialed);
    try s.say(r, .interested, &.{});
    try s.request(r, 0, 1, block_size);
    try s.request(r, 0, block_size, 1);
    try s.request(r, 1, 0, 1001);
    try s.request(r, 1, std.math.maxInt(u32), 1000);
    try testing.expectEqual(null, r.heard(.piece, 0));
    // The very end of the short last piece is fine.
    try s.request(r, 1, 999, 1);
    try testing.expectEqualSlices(u8, s.data[s.data.len - 1 ..], r.heard(.piece, 0).?[8..]);
}

fn showsPiece(r: *const Remote, piece: u32) bool {
    var i: usize = 0;
    while (r.heard(.have, i)) |shown| : (i += 1) if (std.mem.eql(u8, shown, &be(piece))) return true;
    return false;
}

test "super-seeding shows two pieces at a time, whoever opened the connection" {
    for ([_]Direction{ .we_dialed, .they_dialed }) |direction| {
        const s = try Swarm.create(.{ .pieces = 8, .have = &.{ 0, 1, 2, 3, 4, 5, 6, 7 } });
        defer s.destroy();
        try s.el.enableSuperSeed(s.tid);
        const a = try s.connect(direction);
        try testing.expectEqual(null, a.heard(.bitfield, 0));
        try testing.expectEqual(2, countAll(a, .have));
        try testing.expect(showsPiece(a, 0) and showsPiece(a, 1));
        // The next peer is shown others.
        const b = try s.connect(direction);
        try testing.expect(showsPiece(b, 2) and showsPiece(b, 3));

        // Each piece that it gets shows it one more.
        try s.say(a, .have, &.{&be(1)});
        try testing.expectEqual(3, countAll(a, .have));
        // It says so again, or has one that it got from someone else.
        try s.say(a, .have, &.{&be(1)});
        try s.say(a, .have, &.{&be(7)});
        try testing.expectEqual(3, countAll(a, .have));
        try s.say(a, .have, &.{&be(0)});
        try testing.expectEqual(4, countAll(a, .have));

        // The end of it shows the rest: once, and not what the peer was shown.
        s.el.disableSuperSeed(s.tid);
        try s.run();
        try testing.expectEqual(8, countAll(a, .have));
        for (0..8) |piece| try testing.expect(showsPiece(b, @intCast(piece)));
        try testing.expectEqual(8, countAll(b, .have));
    }
}

test "super-seeding goes on with a peer that has the pieces that it was shown" {
    const s = try Swarm.create(.{ .pieces = 8, .have = &.{ 0, 1, 2, 3, 4, 5, 6, 7 } });
    defer s.destroy();
    try s.el.enableSuperSeed(s.tid);
    const r = try s.connect(.they_dialed);
    try s.say(r, .bitfield, &.{"\xf0"});
    try testing.expectEqual(4, countAll(r, .have));
    try testing.expect(showsPiece(r, 4) and showsPiece(r, 5));
}

test "a torrent that is not complete does not super-seed" {
    const s = try Swarm.create(.{ .pieces = 3, .have = &.{ 0, 1 } });
    defer s.destroy();
    try s.el.enableSuperSeed(s.tid);
    const r = try s.connect(.they_dialed);
    try testing.expectEqualStrings("\xc0", r.heard(.bitfield, 0).?);
    const seeder_of_last = try s.connect(.we_dialed);
    try s.say(seeder_of_last, .bitfield, &.{"\x20"});
    try s.say(seeder_of_last, .unchoke, &.{});
    while (try s.answerOne(seeder_of_last)) {}
    try testing.expect(s.tracker.isComplete());
    // It knows the others, so it has to learn this one.
    try s.run();
    try testing.expect(showsPiece(r, 2));
}

test "a peer that has a piece hears that we got it, unless it has everything" {
    const s = try Swarm.create(.{ .pieces = 2 });
    defer s.destroy();
    const part = try s.connect(.we_dialed);
    try s.say(part, .bitfield, &.{"\x80"});
    const all = try s.connect(.we_dialed);
    try s.say(all, .bitfield, &.{"\xc0"});
    try s.say(all, .unchoke, &.{});
    while (try s.answerOne(all)) {}
    try s.run();
    // One that super-seeds waits for this before it shows another piece.
    try testing.expect(showsPiece(part, 0));
    try testing.expectEqual(0, countAll(all, .have));
}

test "the upload limit delays answers, and peers take turns" {
    const blocks = 12;
    for ([_]bool{ true, false }) |global| {
        const s = try Swarm.create(.{ .pieces = 1, .piece_size = blocks * block_size, .have = &.{0} });
        defer s.destroy();
        if (global) s.el.setGlobalUlLimit(2 * block_size) else s.el.setTorrentUlLimit(s.tid, 2 * block_size);
        const peers = [_]*Remote{ try s.connect(.they_dialed), try s.connect(.they_dialed) };
        for (peers) |r| try s.say(r, .interested, &.{});
        for (peers) |r| for (0..blocks) |b| try s.request(r, 0, @intCast(b * block_size), block_size);
        // The first one asked for everything before the other one came.
        try testing.expectEqual(2, countAll(peers[0], .piece));
        try testing.expectEqual(0, countAll(peers[1], .piece));
        // One of the blocks is not needed any more.
        try s.say(peers[1], .cancel, &.{ &be(0), &be(5 * block_size), &be(block_size) });
        for (1..6) |second| {
            s.el.clock.advance(1);
            try s.run();
            try testing.expectEqual(2 + second, countAll(peers[0], .piece));
            try testing.expectEqual(second, countAll(peers[1], .piece));
        }
        for (0..20) |_| {
            s.el.clock.advance(1);
            try s.run();
        }
        for (0..blocks) |b| {
            try testing.expectEqual(1, countBlock(peers[0], .piece, @intCast(b)));
            try testing.expectEqual(@intFromBool(b != 5), countBlock(peers[1], .piece, @intCast(b)));
        }
    }
}

// ── Peer exchange ────────────────────────────────────────────

test "answers to one peer do not mix when a send stops half way" {
    const count = 6;
    for (0..32) |seed| {
        const s = try Swarm.create(.{ .pieces = count, .have = &.{ 0, 1, 2, 3, 4, 5 }, .seed = seed });
        defer s.destroy();
        const r = try s.connect(.they_dialed);
        try s.say(r, .interested, &.{});
        // One at a time, so that each answer is a send of its own.
        for (0..count) |piece| {
            const msg = be(13) ++ [_]u8{@backingInt(Id.request)} ++ be(@intCast(piece)) ++ be(0) ++ be(block_size);
            try s.el.io.pushSocketRecvBytes(r.local, &msg);
            try s.el.tick();
        }
        for (0..10) |_| try s.run();
        var seen: [count]bool = @splat(false);
        for (0..count) |i| {
            const msg = r.heard(.piece, i) orelse return error.StreamBroken;
            const piece = std.mem.readInt(u32, msg[0..4], .big);
            try testing.expect(piece < count and !seen[piece]);
            seen[piece] = true;
            try testing.expectEqualSlices(u8, s.data[piece * block_size ..][0..block_size], msg[8..]);
        }
    }
}

test "a private torrent neither offers PEX nor learns peers from it" {
    const added = "\x02d5:added6:\x01\x02\x03\x04\x1a\xe17:added.f1:\x00e";
    for ([_]bool{ false, true }) |private| {
        const s = try Swarm.create(.{ .pieces = 1, .private = private });
        defer s.destroy();
        const r = try s.connect(.they_dialed);
        const offer = r.heard(.extended, 0) orelse return error.NoExtensionHandshake;
        try testing.expectEqual(!private, std.mem.indexOf(u8, offer, "ut_pex") != null);

        try s.say(r, .extended, &.{added});
        const learned = s.el.peer_count > 1 or s.el.getTorrentContext(s.tid).?.peer_candidates.count() > 0;
        try testing.expectEqual(!private, learned);
    }
}

test "a peer that asks for metadata and reads no answer is dropped" {
    // The hashes of its pieces take more than one part of the metadata.
    const s = try Swarm.create(.{ .pieces = 1000, .have = &.{0} });
    defer s.destroy();
    const r = try s.connect(.they_dialed);
    try s.say(r, .extended, &.{"\x00d1:md11:ut_metadatai3eee"});
    const ask = "\x01d8:msg_typei0e5:piecei0ee";
    try s.say(r, .extended, &.{ask});
    try testing.expect(r.heard(.extended, 1).?.len > block_size);

    r.is_deaf = true;
    const limit = 16 * 1024 * 1024;
    for (0..2 * limit / block_size) |_| {
        if (!s.isConnected(r)) break;
        try s.say(r, .extended, &.{ask});
        var waiting: usize = 0;
        for (s.el.pending_sends.items) |send| waiting += send.storage.owned.buf.len;
        try testing.expect(waiting <= limit + 2 * block_size);
    }
    try testing.expect(!s.isConnected(r));
}

// ── Handshake ────────────────────────────────────────────────

test "a peer we dialed must answer with our info-hash" {
    const s = try Swarm.create(.{ .pieces = 1 });
    defer s.destroy();
    try testing.expect(s.isConnected(try s.connect(.we_dialed)));
    var other = s.session.metainfo.info_hash;
    other[19] ^= 1;
    try testing.expect(!s.isConnected(try s.connectWithHash(.we_dialed, other)));
}

test "an encrypted connection from libtorrent is answered" {
    const recording = @import("mse_vectors_test.zig");
    const s = try Swarm.create(.{ .pieces = 1, .fill = 'x' });
    defer s.destroy();
    try testing.expectEqual(recording.info_hash, s.session.metainfo.info_hash);
    s.el.encryption_mode = .forced;
    const r = try s.open(.they_dialed);
    // The recording belongs to a known private key.
    try s.el.io.pushSocketRecvBytes(r.local, recording.dialed[0..1]);
    try s.run();
    s.el.peers[r.slot].mse_responder.?.private_key = recording.private_key;
    try s.el.io.pushSocketRecvBytes(r.local, recording.dialed[1..]);
    try s.run();
    try testing.expect(s.isConnected(r));
    try testing.expectEqualStrings(recording.dialed_handshake[48..], &s.el.peers[r.slot].remote_peer_id);
    try testing.expectEqual(.active_recv_header, s.el.peers[r.slot].state);
}

/// A remote that dialed us with encryption, and has sent its handshake.
const EncryptedRemote = struct {
    r: *Remote,
    crypto: varuna.crypto.mse.PeerCrypto,
    read: usize,

    fn connect(s: *Swarm) !EncryptedRemote {
        const info_hash = s.session.metainfo.info_hash;
        return connectWithHashes(s, info_hash, info_hash);
    }

    /// The torrent that the encryption is for, and the one in the handshake.
    fn connectWithHashes(s: *Swarm, key_hash: [20]u8, info_hash: [20]u8) !EncryptedRemote {
        const r = try s.open(.they_dialed);
        var rng = varuna.runtime.Random.simRandom(1);
        // Unlike libtorrent, some clients leave the initial payload empty.
        var remote = varuna.crypto.mse.MseInitiatorHandshake.init(&rng, key_hash, .forced);
        var read: usize = 0;
        var action = remote.start();
        while (true) switch (action) {
            .send => |bytes| {
                try s.el.io.pushSocketRecvBytes(r.local, bytes);
                try s.run();
                action = remote.feedSend();
            },
            .recv => |buf| {
                const n = @min(buf.len, r.inbox.items.len - read);
                if (n == 0) return error.NoAnswer;
                @memcpy(buf[0..n], r.inbox.items[read..][0..n]);
                read += n;
                action = remote.feedRecv(n);
            },
            .complete => break,
            .failed => return error.EncryptionHandshakeFailed,
        };
        var self: EncryptedRemote = .{ .r = r, .crypto = remote.result(), .read = read };
        var hs = handshakeFor(info_hash);
        self.crypto.encryptBuf(&hs);
        try s.el.io.pushSocketRecvBytes(r.local, &hs);
        try s.run();
        return self;
    }

    /// Decrypts everything that has arrived since the last call.
    fn hear(self: *EncryptedRemote) []const u8 {
        const news = self.r.inbox.items[self.read..];
        self.read += news.len;
        self.crypto.decryptBuf(news);
        return news;
    }
};

test "a handshake that follows the encryption handshake is answered" {
    const s = try Swarm.create(.{ .pieces = 1 });
    defer s.destroy();
    s.el.encryption_mode = .forced;
    const remote = try EncryptedRemote.connect(s);
    try testing.expect(s.isConnected(remote.r));
    try testing.expectEqual(.active_recv_header, s.el.peers[remote.r.slot].state);
}

test "a peer that encrypts for one torrent cannot join another" {
    const s = try Swarm.create(.{ .pieces = 1, .private = true });
    defer s.destroy();
    s.el.encryption_mode = .enabled;
    const own = s.session.metainfo.info_hash;
    const v1: [20]u8 = @splat(0xb1);
    const v2: [20]u8 = @splat(0xb2);
    const hybrid = try s.el.addTorrentContext(.{ .shared_fds = &.{}, .info_hash = v1, .info_hash_v2 = v2, .peer_id = @splat('v') });
    const honest = try s.connectWithHash(.they_dialed, v1);

    for ([_]struct { key: [20]u8, named: [20]u8, joins: bool }{
        .{ .key = own, .named = v1, .joins = false },
        .{ .key = own, .named = v2, .joins = false },
        .{ .key = v1, .named = own, .joins = false },
        .{ .key = own, .named = own, .joins = true },
        .{ .key = v1, .named = v2, .joins = true },
        .{ .key = v2, .named = v1, .joins = true },
    }) |case| {
        const remote = try EncryptedRemote.connectWithHashes(s, case.key, case.named);
        const has_joined = s.isConnected(remote.r);
        try s.hangUp(remote.r);
        // It leaves no trace in one torrent, and takes no peer of the other.
        try testing.expectEqualSlices(u16, &.{}, s.el.getTorrentContext(s.tid).?.peer_slots.items);
        try testing.expectEqualSlices(u16, &.{honest.slot}, s.el.getTorrentContext(hybrid).?.peer_slots.items);
        try testing.expectEqual(case.joins, has_joined);
    }
    try s.hangUp(honest);
    try testing.expectEqualSlices(u16, &.{}, s.el.getTorrentContext(hybrid).?.peer_slots.items);
    s.el.dropPrivateTrackerPeers(s.tid);
}

test "a peer that dialed us and gives up the encryption handshake is not dialed back" {
    const s = try Swarm.create(.{ .pieces = 1 });
    defer s.destroy();
    s.el.encryption_mode = .preferred;
    const r = try s.open(.they_dialed);
    try s.el.io.pushSocketRecvBytes(r.local, &@as([20]u8, @splat(0x55)));
    try s.run();
    try testing.expectEqual(.mse_resp_recv, s.el.peers[r.slot].state);
    // A new connection would still be under way at the end.
    s.el.io.config.faults.connect_latency_ns = std.time.ns_per_s;
    try s.hangUp(r);
    var sockets = s.el.io.open_fds.iterator();
    while (sockets.next()) |entry| try testing.expect(entry.value_ptr.made_by != .socket);
    try testing.expectEqual(.free, s.el.peers[r.slot].state);
    try testing.expectEqual(0, s.el.peer_count);
}

test "an encrypted stream stays intact when a message cannot be sent at once" {
    const submitMessage = varuna.io.protocol.submitMessage;
    const s = try Swarm.create(.{ .pieces = 1 });
    defer s.destroy();
    s.el.encryption_mode = .forced;
    var remote = try EncryptedRemote.connect(s);
    const slot = remote.r.slot;
    for (0..3) |_| try s.run();
    try testing.expect(std.mem.startsWith(u8, remote.hear()[1..], "BitTorrent protocol"));

    // No room for the bookkeeping of the message. It is lost as a whole.
    var claimed: std.ArrayList(@typeInfo(@TypeOf(s.el.pending_send_pool.claim())).optional.child) = .empty;
    defer claimed.deinit(testing.allocator);
    while (s.el.pending_send_pool.claim()) |send| {
        send.storage = .{ .owned = .{ .buf = &.{} } };
        try claimed.append(testing.allocator, send);
    }
    try testing.expectError(error.OutOfMemory, submitMessage(&s.el, slot, 4, &be(1)));
    for (claimed.items) |send| s.el.pending_send_pool.release(send);

    // No room in the queue of the kernel. These go out later, in order.
    s.el.io.config.hostility.submit_failure = 1;
    submitMessage(&s.el, slot, 4, &be(2)) catch {};
    s.el.io.config.hostility.submit_failure = 0;
    submitMessage(&s.el, slot, 4, &be(3)) catch {};
    // Large messages have a buffer of their own.
    const large: [2000]u8 = @splat(7);
    s.el.io.config.hostility.submit_failure = 1;
    submitMessage(&s.el, slot, 20, &large) catch {};
    s.el.io.config.hostility.submit_failure = 0;
    for (0..5) |_| try s.run();

    const have = be(5) ++ [_]u8{4};
    try testing.expectEqualSlices(u8, &(have ++ be(2) ++ have ++ be(3) ++ be(2001) ++ [_]u8{20} ++ large), remote.hear());
    try testing.expect(s.isConnected(remote.r));
}

test "a peer whose message cannot be sent for long is dropped" {
    const s = try Swarm.create(.{ .pieces = 1 });
    defer s.destroy();
    const r = try s.connect(.they_dialed);
    try s.run();
    s.el.io.config.hostility.submit_failure = 1;
    varuna.io.protocol.submitMessage(&s.el, r.slot, 4, &be(0)) catch {};
    try s.el.tick();
    s.el.io.config.hostility.submit_failure = 0;
    try testing.expect(!s.isConnected(r));
}

// ── The stream of messages ───────────────────────────────────

fn writeMessage(stream: *std.ArrayList(u8), id: u8, parts: []const []const u8) !void {
    var len: u32 = 1;
    for (parts) |part| len += @intCast(part.len);
    try stream.appendSlice(testing.allocator, &be(len));
    try stream.append(testing.allocator, id);
    for (parts) |part| try stream.appendSlice(testing.allocator, part);
}

test "a stream of messages needs one receive for each" {
    const count = 40;
    const s = try Swarm.create(.{ .pieces = count });
    defer s.destroy();
    s.el.io.config.hostility = .{};
    const r = try s.connect(.they_dialed);
    var stream: std.ArrayList(u8) = .empty;
    defer stream.deinit(testing.allocator);
    // Short messages, and longer ones with a buffer from the pool.
    for (0..count) |i| {
        try writeMessage(&stream, @backingInt(Id.have), &.{&be(@intCast(i))});
        try writeMessage(&stream, 99, &.{s.data[0..200]});
    }
    try s.el.io.pushSocketRecvBytes(r.local, stream.items);
    const before = s.el.io.receives;
    for (0..20) |_| try s.run();
    try testing.expectEqual(count, s.el.peers[r.slot].availability.?.count);
    // One more waits for the message after the last one, and one is the peer's.
    try testing.expectEqual(2 * count + 2, s.el.io.receives - before);
}

/// What a peer sends, and where the network cuts the stream near its end.
const StreamPart = struct {
    kind: enum { keep_alive, have, request, block, unknown },
    size: u16,
    cut: enum { none, in_message, one_missing, at_end, in_header, after_header, in_next },

    fn unknownLen(self: StreamPart) usize {
        // Around the ends of the small buffer and the pooled one.
        const edges = [_]usize{ 0, 11, 14, 15, 16, 19, 20, 500, 16379, 16383, 16384, 16388, 16392, 16393, 16396, 16397, 40_000 };
        return edges[self.size % edges.len];
    }

    fn cutAt(self: StreamPart, start: usize, end: usize) ?usize {
        return switch (self.cut) {
            .none => null,
            .in_message => start + 1 + self.size % (end - start),
            .one_missing => end - 1,
            .at_end => end,
            .in_header => end + 1 + self.size % 3,
            .after_header => end + 4,
            .in_next => end + 5 + self.size % 7,
        };
    }
};

fn everyMessageArrives(parts: []const StreamPart, encrypted: bool) !void {
    const have = 4;
    const missing = 8;
    const a = testing.allocator;
    const s = try Swarm.create(.{ .pieces = 40, .have = &.{ 0, 1, 2, 3 }, .seed = parts.len });
    defer s.destroy();
    var remote: ?EncryptedRemote = null;
    if (encrypted) {
        s.el.encryption_mode = .forced;
        remote = try EncryptedRemote.connect(s);
        _ = remote.?.hear();
        // So that `heard` finds the handshake at the start.
        const head = std.mem.indexOf(u8, remote.?.r.inbox.items, "\x13BitTorrent protocol").?;
        remote.?.r.inbox.replaceRangeAssumeCapacity(0, head, &.{});
        remote.?.read -= head;
    }
    const r = if (remote) |e| e.r else try s.connect(.they_dialed);

    var stream: std.ArrayList(u8) = .empty;
    defer stream.deinit(a);
    for (have..have + missing) |piece| try writeMessage(&stream, @backingInt(Id.have), &.{&be(@intCast(piece))});
    try writeMessage(&stream, @backingInt(Id.interested), &.{});
    try writeMessage(&stream, @backingInt(Id.unchoke), &.{});
    if (remote) |*e| e.crypto.encryptBuf(stream.items);
    try s.el.io.pushSocketRecvBytes(r.local, stream.items);
    for (0..10) |_| try s.run();
    if (remote) |*e| _ = e.hear();
    stream.clearRetainingCapacity();

    var haves: std.StaticBitSet(40) = .empty;
    haves.setRangeValue(.{ .start = have, .end = have + missing }, true);
    var asked: std.ArrayList([12]u8) = .empty;
    defer asked.deinit(a);
    var blocks: usize = 0;
    var cuts: std.ArrayList(usize) = .empty;
    defer cuts.deinit(a);
    for (parts) |part| {
        const start = stream.items.len;
        switch (part.kind) {
            .keep_alive => try stream.appendSlice(a, &be(0)),
            .have => {
                const piece = have + missing + part.size % (40 - have - missing);
                haves.set(piece);
                try writeMessage(&stream, @backingInt(Id.have), &.{&be(@intCast(piece))});
            },
            .request => {
                const request = be(part.size % have) ++ be(part.size % 9000) ++ be(1 + part.size % 7000);
                try asked.append(a, request);
                try writeMessage(&stream, @backingInt(Id.request), &.{&request});
            },
            .block => if (r.heard(.request, blocks)) |request| {
                blocks += 1;
                const piece = std.mem.readInt(u32, request[0..4], .big);
                try writeMessage(&stream, @backingInt(Id.piece), &.{ request[0..8], s.data[piece * block_size ..][0..block_size] });
            } else try stream.appendSlice(a, &be(0)),
            .unknown => {
                const body = try a.alloc(u8, part.unknownLen());
                defer a.free(body);
                @memset(body, @truncate(part.size));
                try writeMessage(&stream, 99, &.{body});
            },
        }
        if (part.cutAt(start, stream.items.len)) |at| try cuts.append(a, at);
    }
    // The message after the last one.
    try writeMessage(&stream, @backingInt(Id.have), &.{&be(have)});
    if (remote) |*e| e.crypto.encryptBuf(stream.items);

    // The cuts of a short message can be past those of the next one.
    std.mem.sort(usize, cuts.items, {}, std.sort.asc(usize));
    try cuts.append(a, stream.items.len);
    var sent: usize = 0;
    for (cuts.items) |cut| {
        const end = @min(cut, stream.items.len);
        if (end <= sent) continue;
        try s.el.io.pushSocketRecvBytes(r.local, stream.items[sent..end]);
        sent = end;
        try s.run();
    }
    for (0..20) |_| try s.run();
    if (remote) |*e| _ = e.hear();

    try testing.expect(s.isConnected(r));
    for (0..40) |piece| try testing.expectEqual(haves.isSet(piece), s.el.peers[r.slot].availability.?.has(@intCast(piece)));
    try testing.expectEqual(have + blocks, s.tracker.complete.count);
    try testing.expectEqual(asked.items.len, countAll(r, .piece));
    for (asked.items) |request| {
        const piece = std.mem.readInt(u32, request[0..4], .big);
        const offset = std.mem.readInt(u32, request[4..8], .big);
        const len = std.mem.readInt(u32, request[8..12], .big);
        var i: usize = 0;
        while (r.heard(.piece, i)) |answer| : (i += 1) {
            if (std.mem.eql(u8, answer[0..8], request[0..8]) and std.mem.eql(u8, answer[8..], s.data[piece * block_size + offset ..][0..len])) break;
        } else return error.RequestIgnored;
    }
}

test "every message arrives, wherever the network cuts the stream" {
    const Case = struct {
        fn plain(parts: []const StreamPart) !void {
            try everyMessageArrives(parts, false);
        }
        fn encrypted(parts: []const StreamPart) !void {
            try everyMessageArrives(parts, true);
        }
    };
    try property.check(StreamPart, 40, Case.plain);
    try property.check(StreamPart, 40, Case.encrypted);
}

// ── Listening ────────────────────────────────────────────────

const Dialer = struct {
    fd: ?posix.fd_t = null,
    connected: bool = false,

    fn done(ud: ?*anyopaque, _: *ifc.Completion, result: ifc.Result) ifc.CallbackAction {
        const self: *Dialer = @ptrCast(@alignCast(ud.?));
        switch (result) {
            .socket => |r| self.fd = r catch unreachable,
            .connect => |r| self.connected = if (r) true else |_| false,
            else => unreachable,
        }
        return .disarm;
    }
};

test "a listener that was restarted at once accepts connections" {
    for (0..32) |seed| {
        const s = try Swarm.create(.{ .pieces = 1, .seed = seed });
        defer s.destroy();
        s.el.port = 6881;
        // Opening the new socket takes a few ticks. The end of the old accept
        // has to come after that.
        s.el.io.config.hostility.max_delay_ticks = 30;
        try s.el.startTcpListener();
        for (0..seed % 3) |_| try s.el.tick();
        s.el.stopTcpListener();
        try s.el.startTcpListener();

        var dialer: Dialer = .{};
        var c: ifc.Completion = .{};
        try s.el.io.socket(.{ .domain = posix.AF.INET, .sock_type = posix.SOCK.STREAM, .protocol = 0 }, &c, &dialer, Dialer.done);
        for (0..5) |_| try s.run();
        try s.el.io.connect(.{ .fd = dialer.fd.?, .addr = .initIp4(.{ 127, 0, 0, 1 }, 6881) }, &c, &dialer, Dialer.done);
        for (0..10) |_| try s.run();
        try testing.expect(dialer.connected);
        try testing.expectEqual(1, s.el.peer_count);
        s.el.io.closeSocket(dialer.fd.?);
        s.el.stopTcpListener();
        for (0..5) |_| try s.run();
    }
}

test "a failed connect is no longer half-open, but the others still are" {
    const s = try Swarm.create(.{ .pieces = 1 });
    defer s.destroy();
    const faults = &s.el.io.config.faults;
    faults.connect_stall_probability = 1;
    _ = try s.el.addPeerForTorrent(.initIp4(.{ 10, 0, 1, 1 }, 6881), s.tid);
    try s.run();
    try testing.expectEqual(1, s.el.half_open_count);
    faults.* = .{ .connect_error_probability = 1 };
    _ = try s.el.addPeerForTorrent(.initIp4(.{ 10, 0, 1, 2 }, 6881), s.tid);
    try testing.expectEqual(2, s.el.half_open_count);
    try s.run();
    try testing.expectEqual(1, s.el.peer_count);
    try testing.expectEqual(1, s.el.half_open_count);
}

// ── Availability ─────────────────────────────────────────────

test "availability is the number of connected peers that have the piece" {
    const s = try Swarm.create(.{ .pieces = 3 });
    defer s.destroy();
    const a = try s.connect(.they_dialed);
    const b = try s.connect(.we_dialed);
    try s.say(a, .bitfield, &.{&.{0b110_00000}});
    try s.say(b, .have, &.{&be(1)});
    try testing.expectEqualSlices(u16, &.{ 1, 2, 0 }, s.tracker.availability);
    // A peer may repeat itself. It is still one peer.
    try s.say(b, .have, &.{&be(1)});
    try s.say(a, .have, &.{&be(0)});
    try testing.expectEqualSlices(u16, &.{ 1, 2, 0 }, s.tracker.availability);
    // A second BITFIELD replaces the first.
    try s.say(a, .bitfield, &.{&.{0b011_00000}});
    try testing.expectEqualSlices(u16, &.{ 0, 2, 1 }, s.tracker.availability);
    try s.hangUp(a);
    try testing.expectEqualSlices(u16, &.{ 0, 1, 0 }, s.tracker.availability);
    try s.hangUp(b);
    try testing.expectEqualSlices(u16, &.{ 0, 0, 0 }, s.tracker.availability);
}

// ── Downloading ──────────────────────────────────────────────

test "blocks lost to a choke are requested again" {
    const s = try Swarm.create(.{ .pieces = 1, .piece_size = 2 * block_size });
    defer s.destroy();
    const r = try s.connect(.they_dialed);
    try s.say(r, .bitfield, &.{&.{0x80}});
    try s.say(r, .unchoke, &.{});
    try testing.expectEqual(@as(usize, 2), r.requestsFor(0));
    // A choking peer drops what it was asked for.
    try s.say(r, .choke, &.{});
    try s.say(r, .unchoke, &.{});
    try testing.expectEqual(@as(usize, 4), r.requestsFor(0));
}

test "blocks whose request could not be sent are requested again" {
    const s = try Swarm.create(.{ .pieces = 1, .piece_size = 4 * block_size });
    defer s.destroy();
    const r = try s.connect(.they_dialed);
    try s.say(r, .bitfield, &.{&.{0x80}});
    s.el.peers[r.slot].peer_choking = false;
    try testing.expect(s.tracker.claimSpecificPiece(0));

    // There is no memory for the message.
    const free = s.el.pending_send_pool.free_head;
    s.el.pending_send_pool.free_head = null;
    try varuna.io.peer_policy.startPieceDownload(&s.el, r.slot, 0);
    s.el.pending_send_pool.free_head = free;
    try testing.expectEqual(@as(usize, 0), r.requestsFor(0));

    try s.run();
    try testing.expectEqual(@as(usize, 4), r.requestsFor(0));
    for (0..4) |block| try s.deliver(r, 0, @intCast(block), .good);
    try testing.expect(s.tracker.isPieceComplete(0));
}

/// Connects a peer that has all pieces and lets us download.
fn seederOfAll(s: *Swarm) !*Remote {
    const r = try s.connect(.they_dialed);
    try s.say(r, .bitfield, &.{&.{@as(u8, 0xff) << @intCast(8 - s.session.pieceCount())}});
    try s.say(r, .unchoke, &.{});
    return r;
}

/// Delivers what the peer was asked for, from its request `next` on.
fn answerRequests(s: *Swarm, r: *Remote, next: *usize) !void {
    while (r.heard(.request, next.*)) |msg| : (next.* += 1) {
        const piece = std.mem.readInt(u32, msg[0..4], .big);
        try s.deliver(r, piece, std.mem.readInt(u32, msg[4..8], .big) / block_size, .good);
    }
}

fn countAll(r: *const Remote, id: Id) usize {
    var n: usize = 0;
    while (r.heard(id, n) != null) n += 1;
    return n;
}

/// How often a message about this block of piece 0 was sent to the peer.
fn countBlock(r: *const Remote, id: Id, block: u32) usize {
    var count: usize = 0;
    var i: usize = 0;
    while (r.heard(id, i)) |msg| : (i += 1) {
        if (std.mem.eql(u8, msg[0..8], &be(0) ++ &be(block * block_size))) count += 1;
    }
    return count;
}

test "in the endgame a block is asked of two peers at most, and once of each" {
    const blocks = 12;
    const s = try Swarm.create(.{ .pieces = 1, .piece_size = blocks * block_size });
    defer s.destroy();
    const slow = try seederOfAll(s);
    const quick = try seederOfAll(s);
    const third = try seederOfAll(s);
    for (0..blocks) |b| {
        const asked = countBlock(slow, .request, @intCast(b)) + countBlock(quick, .request, @intCast(b)) + countBlock(third, .request, @intCast(b));
        try testing.expect(asked == 1 or asked == 2);
    }
    // The slow peer owes us everything; the others were asked for one block each.
    try testing.expectEqual(blocks, slow.requestsFor(0));
    try testing.expectEqual(1, quick.requestsFor(0));
    try testing.expectEqual(1, third.requestsFor(0));

    // The one that answers gets the next block, and never the same again.
    var next: usize = 0;
    try answerRequests(s, quick, &next);
    try testing.expectEqual(blocks - 1, next);
    for (0..blocks) |b| try testing.expect(countBlock(quick, .request, @intCast(b)) <= 1);
    // The other peers need not send what has come.
    for (0..blocks) |b| {
        try testing.expectEqual(countBlock(quick, .request, @intCast(b)), countBlock(slow, .cancel, @intCast(b)));
        try testing.expectEqual(0, countBlock(quick, .cancel, @intCast(b)));
    }
    try testing.expectEqual(1, s.el.peers[slow.slot].inflight_requests);

    // A block that crossed our CANCEL changes nothing.
    try s.deliver(slow, 0, 0, .good);
    try testing.expectEqual(1, s.el.peers[slow.slot].inflight_requests);
    try testing.expectEqual(block_size, s.el.getTorrentContext(s.tid).?.wasted_bytes);

    next = 0;
    try answerRequests(s, third, &next);
    try testing.expect(s.tracker.isPieceComplete(0));
}

test "the download limit holds requests back" {
    const blocks = 32;
    for ([_]bool{ true, false }) |global| {
        const s = try Swarm.create(.{ .pieces = 8, .piece_size = blocks / 8 * block_size });
        defer s.destroy();
        if (global) s.el.setGlobalDlLimit(4 * block_size) else s.el.setTorrentDlLimit(s.tid, 4 * block_size);
        const r = try seederOfAll(s);
        try testing.expectEqual(4, countAll(r, .request));
        // What a peer will not send does not count.
        try s.say(r, .choke, &.{});
        try s.say(r, .unchoke, &.{});
        try testing.expectEqual(8, countAll(r, .request));
        var next: usize = 4;
        for (1..blocks / 4) |second| {
            try answerRequests(s, r, &next);
            try testing.expectEqual(4 * (second + 1), countAll(r, .request));
            s.el.clock.advance(1);
            try s.run();
        }
        try answerRequests(s, r, &next);
        try testing.expect(s.tracker.isComplete());
    }
}

test "a download limit below one block per second is kept" {
    const s = try Swarm.create(.{ .pieces = 4 });
    defer s.destroy();
    s.el.setGlobalDlLimit(block_size / 16);
    const r = try seederOfAll(s);
    var next: usize = 0;
    try answerRequests(s, r, &next);
    s.el.clock.advance(14);
    try s.run();
    try testing.expectEqual(1, countAll(r, .request));
    s.el.clock.advance(2);
    try s.run();
    try testing.expectEqual(2, countAll(r, .request));
}

test "a block of a prefetched piece answers one request" {
    const s = try Swarm.create(.{ .pieces = 2, .piece_size = 2 * block_size });
    defer s.destroy();
    const r = try seederOfAll(s);
    const peer = &s.el.peers[r.slot];
    const later = 1 - peer.current_piece.?;
    try testing.expectEqual(4, peer.inflight_requests);

    // Without a piece before it, as when somebody else has finished that one.
    varuna.io.peer_policy.detachPeerFromDownloadingPiece(&s.el, peer);
    peer.current_piece = null;
    peer.piece_buf = null;
    peer.inflight_requests = 2;
    try s.deliver(r, later, 0, .good);
    try testing.expectEqual(1, peer.inflight_requests);
}

test "a quick peer gets the free blocks of a piece before one that is owed" {
    const blocks = 240;
    const s = try Swarm.create(.{ .pieces = 1, .piece_size = blocks * block_size });
    defer s.destroy();
    // Each of them takes a part of the piece. The first two never answer.
    const a = try seederOfAll(s);
    const b = try seederOfAll(s);
    const quick = try seederOfAll(s);
    const owed = a.requestsFor(0) + b.requestsFor(0);
    try testing.expect(quick.requestsFor(0) < blocks - owed);
    var next: usize = 0;
    try answerRequests(s, quick, &next);
    for (0..blocks - owed) |i| {
        const block = std.mem.readInt(u32, quick.heard(.request, i).?[4..8], .big) / block_size;
        try testing.expectEqual(0, countBlock(a, .request, block) + countBlock(b, .request, block));
    }
    // Then come the blocks that they owe. `b` was asked for the last one of `a`.
    try testing.expectEqual(blocks - 1, quick.requestsFor(0));
}

test "a choke makes a block askable again, and leaves it with the other peer" {
    const s = try Swarm.create(.{ .pieces = 1, .piece_size = 2 * block_size });
    defer s.destroy();
    const a = try seederOfAll(s);
    const b = try seederOfAll(s);
    try testing.expectEqual(1, countBlock(b, .request, 1));
    try s.say(b, .choke, &.{});
    try s.say(b, .unchoke, &.{});
    try testing.expectEqual(2, countBlock(b, .request, 1));
    // Now `b` alone owes it, and `a` is asked for all again.
    try s.say(a, .choke, &.{});
    try s.say(a, .unchoke, &.{});
    try testing.expectEqual(2, countBlock(b, .request, 1));
    try testing.expectEqual(2, countBlock(a, .request, 0));
}

test "a block of the wrong size does not cancel the request of another peer" {
    const s = try Swarm.create(.{ .pieces = 1, .piece_size = 2 * block_size });
    defer s.destroy();
    const honest = try seederOfAll(s);
    const bad = try seederOfAll(s);
    try testing.expectEqual(1, countBlock(bad, .request, 1));
    try s.say(bad, .piece, &.{ &be(0), &be(block_size), s.data[0 .. block_size + 1] });
    try testing.expectEqual(null, honest.heard(.cancel, 0));
    for (0..2) |block| try s.deliver(honest, 0, @intCast(block), .good);
    try testing.expect(s.tracker.isPieceComplete(0));
}

test "a peer that waits gets the block of one that leaves or chokes us" {
    for ([_]enum { chokes, leaves }{ .chokes, .leaves }) |what| {
        const s = try Swarm.create(.{ .pieces = 1, .piece_size = 12 * block_size });
        defer s.destroy();
        _ = try seederOfAll(s);
        const slow = try seederOfAll(s);
        const quick = try seederOfAll(s);
        var next: usize = 0;
        try answerRequests(s, quick, &next);
        // Two peers were asked for the block that is left.
        try testing.expect(!s.tracker.isPieceComplete(0));
        try testing.expectEqual(0, s.el.peers[quick.slot].inflight_requests);
        if (what == .chokes) try s.say(slow, .choke, &.{}) else try s.hangUp(slow);
        try answerRequests(s, quick, &next);
        try testing.expect(s.tracker.isPieceComplete(0));
    }
}

test "peers that choke us do not keep others away from a piece" {
    const s = try Swarm.create(.{ .pieces = 1, .piece_size = 8 * block_size });
    defer s.destroy();
    for (0..3) |i| {
        const r = try seederOfAll(s);
        if (i == 0) try s.deliver(r, 0, 0, .good);
    }
    for (s.remotes.items) |r| try s.say(r, .choke, &.{});
    const last = try seederOfAll(s);
    try testing.expectEqual(@as(usize, 7), last.requestsFor(0));
}

test "a piece left by a peer that chokes us is finished before a new one is started" {
    const s = try Swarm.create(.{ .pieces = 6, .piece_size = 64 * block_size });
    defer s.destroy();
    const r = try seederOfAll(s);
    const first = s.el.peers[r.slot].current_piece.?;
    try s.deliver(r, first, 0, .good);
    try s.say(r, .choke, &.{});
    try s.say(r, .unchoke, &.{});
    try testing.expectEqual(first, s.el.peers[r.slot].current_piece.?);
    try testing.expectEqual(@as(u16, 1), s.el.downloading_pieces.get(.{ .torrent_id = s.tid, .piece_index = first }).?.blocks_received);
}

test "a peer is only asked for pieces it has" {
    const s = try Swarm.create(.{ .pieces = 3, .piece_size = 2 * block_size });
    defer s.destroy();
    // The only peer with piece 0 leaves halfway.
    const a = try s.connect(.they_dialed);
    try s.say(a, .bitfield, &.{&.{0x80}});
    try s.say(a, .unchoke, &.{});
    try s.deliver(a, 0, 0, .good);
    try s.hangUp(a);
    // The next peer finishes what it has. The rest of piece 0 is not for it.
    const b = try s.connect(.they_dialed);
    try s.say(b, .bitfield, &.{&.{0x40}});
    try s.say(b, .unchoke, &.{});
    for (0..2) |block| try s.deliver(b, 1, @intCast(block), .good);
    try testing.expect(s.tracker.isPieceComplete(1));
    try testing.expectEqual(@as(usize, 0), b.requestsFor(0));
    // But it is for a peer that does have it.
    const c = try s.connect(.they_dialed);
    try s.say(c, .bitfield, &.{&.{0x80}});
    try s.say(c, .unchoke, &.{});
    try testing.expectEqual(@as(usize, 1), c.requestsFor(0));
}

test "a piece that fails its hash is downloaded again" {
    // Nobody has piece 1, so this is not the endgame, which would ask again anyway.
    const s = try Swarm.create(.{ .pieces = 2 });
    defer s.destroy();
    const r = try s.connect(.they_dialed);
    try s.say(r, .bitfield, &.{&.{0x80}});
    try s.say(r, .unchoke, &.{});
    try s.deliver(r, 0, 0, .corrupt);
    try testing.expect(!s.tracker.isPieceComplete(0));
    try testing.expectEqual(@as(usize, 2), r.requestsFor(0));
    try s.deliver(r, 0, 0, .good);
    try testing.expect(s.tracker.isPieceComplete(0));
}

test "a piece is finished with its last block, also when another piece is still open" {
    const s = try Swarm.create(.{ .pieces = 2 });
    defer s.destroy();
    const r = try s.connect(.they_dialed);
    try s.say(r, .bitfield, &.{&.{0xc0}});
    try s.say(r, .unchoke, &.{});
    try testing.expectEqual(1, r.requestsFor(0));
    try testing.expectEqual(1, r.requestsFor(1));
    try s.deliver(r, 1, 0, .good);
    try testing.expect(s.tracker.isPieceComplete(1));
    try s.deliver(r, 0, 0, .good);
    try testing.expect(s.tracker.isPieceComplete(0));
}

test "a peer goes on with its next piece when another peer finished the current one" {
    // A piece has more blocks than a peer is asked for at once. Nobody has
    // the third piece, so this is not the endgame, which would ask again anyway.
    const s = try Swarm.create(.{ .pieces = 3, .piece_size = 80 * block_size, .last_piece = block_size });
    defer s.destroy();
    const a = try s.connect(.they_dialed);
    try s.say(a, .bitfield, &.{&.{0xc0}});
    try s.say(a, .unchoke, &.{});
    while (a.requestsFor(1) == 0) try testing.expect(try s.answerOne(a));

    const b = try s.connect(.they_dialed);
    try s.say(b, .bitfield, &.{&.{0x80}});
    try s.say(b, .unchoke, &.{});
    while (!s.tracker.isPieceComplete(0)) try testing.expect(try s.answerOne(b));

    while (try s.answerOne(a)) {}
    try testing.expect(s.tracker.isPieceComplete(1));
}

test "a downloaded piece is recorded for resume only after it was synced" {
    const s = try Swarm.create(.{ .pieces = 2 });
    defer s.destroy();
    const r = try s.connect(.they_dialed);
    try s.say(r, .bitfield, &.{&.{0x80}});
    try s.say(r, .unchoke, &.{});
    try s.deliver(r, 0, 0, .good);
    try testing.expect(s.tracker.isPieceComplete(0));

    var recorded: std.ArrayList(u32) = .empty;
    defer recorded.deinit(testing.allocator);
    try s.el.drainDurableResumePieces(s.tid, testing.allocator, &recorded);
    try testing.expectEqualSlices(u32, &.{}, recorded.items);
    s.el.submitTorrentSync(s.tid, false);
    try s.run();
    try s.el.drainDurableResumePieces(s.tid, testing.allocator, &recorded);
    try testing.expectEqualSlices(u32, &.{0}, recorded.items);
}

// ── What outlives its owner ──────────────────────────────────

/// Removes the torrent and adds it again, as a pause and a resume do.
fn replaceTorrent(s: *Swarm) !void {
    const a = testing.allocator;
    s.el.removeTorrent(s.tid);
    var none = try Bitfield.init(a, s.session.pieceCount());
    defer none.deinit(a);
    s.tracker.deinit(a);
    s.tracker = try PieceTracker.init(a, s.session.pieceCount(), s.piece_size, s.data.len, &none, 0);
    s.tid = try s.el.addTorrentWithKey(&s.session, &s.tracker, &s.fds, &.{}, @splat('v'), null, false);
}

test "blocks downloaded for a removed torrent are not used for the next one" {
    const s = try Swarm.create(.{ .pieces = 1, .piece_size = 2 * block_size });
    defer s.destroy();
    const old = try seeder(s);
    // As if it came from another torrent.
    try s.deliver(old, 0, 0, .corrupt);
    const old_tid = s.tid;
    try replaceTorrent(s);
    try testing.expectEqual(@as(u32, 0), s.el.downloading_pieces.count());
    try testing.expect(s.tid != old_tid);

    const honest = try seeder(s);
    try testing.expectEqual(@as(usize, 2), honest.requestsFor(0));
    try s.deliver(honest, 0, 0, .good);
    try s.deliver(honest, 0, 1, .good);
    try testing.expect(s.tracker.isPieceComplete(0));
    try testing.expectEqual(@as(u8, 0), s.el.peers[honest.slot].hashfails);
}

test "a hash result does not count for or against the next peer in the slot" {
    for ([_]bool{ true, false }) |good| {
        errdefer printReport("good: {}\n", .{good});
        const s = try Swarm.create(.{ .pieces = 1 });
        defer s.destroy();
        s.el.hasher.?.sim.setFaults(.{ .verify_result_delay_ticks_min = 400, .verify_result_delay_ticks_max = 400 });
        const gone = try seeder(s);
        try s.deliver(gone, 0, 0, if (good) .good else .corrupt);
        try s.hangUp(gone);
        const heir = try seeder(s);
        try testing.expectEqual(gone.slot, heir.slot);
        // Good pieces win back lost trust. The result is not there yet.
        try testing.expect(!s.tracker.isComplete());
        s.el.peers[heir.slot].trust_points = -2;
        for (0..50) |_| try s.run();
        try testing.expectEqual(!good, s.el.getTorrentContext(s.tid).?.wasted_bytes > 0);
        try testing.expectEqual(good, s.tracker.isComplete());
        try testing.expectEqual(0, s.el.peers[heir.slot].hashfails);
        try testing.expectEqual(-2, s.el.peers[heir.slot].trust_points);
    }
}

test "a peer that sent all of a bad piece may leave before its hash is known" {
    const s = try Swarm.create(.{ .pieces = 1, .piece_size = 2 * block_size });
    defer s.destroy();
    s.el.hasher.?.sim.setFaults(.{ .verify_result_delay_ticks_min = 400, .verify_result_delay_ticks_max = 400 });
    const gone = try seeder(s);
    try s.deliver(gone, 0, 0, .corrupt);
    try s.deliver(gone, 0, 1, .good);
    try s.hangUp(gone);
    try testing.expectEqual(.free, s.el.peers[gone.slot].state);
    for (0..50) |_| try s.run();
    try testing.expect(s.el.getTorrentContext(s.tid).?.wasted_bytes > 0);
}

test "a block read for a peer is not sent to the next one in its slot" {
    const s = try Swarm.create(.{ .pieces = 1, .have = &.{0} });
    defer s.destroy();
    const gone = try s.connect(.they_dialed);
    try s.say(gone, .interested, &.{});
    s.el.io.config.faults.read_latency_ns = std.time.ns_per_s;
    try s.request(gone, 0, 0, block_size);
    try s.hangUp(gone);
    const heir = try s.connect(.they_dialed);
    try testing.expectEqual(gone.slot, heir.slot);
    try testing.expectEqual(@as(usize, 1), s.el.pending_reads.items.len);
    try s.el.io.advance(2 * std.time.ns_per_s);
    try s.run();
    try testing.expectEqual(@as(usize, 0), s.el.pending_reads.items.len);
    try testing.expectEqual(null, heir.heard(.piece, 0));
}

test "a piece is read once for all requests that wait for it" {
    const blocks = 4;
    const s = try Swarm.create(.{ .pieces = 1, .piece_size = blocks * block_size, .have = &.{0} });
    defer s.destroy();
    const peers = [_]*Remote{ try s.connect(.they_dialed), try s.connect(.they_dialed), try s.connect(.they_dialed) };
    for (peers) |r| try s.say(r, .interested, &.{});
    s.el.io.config.faults.read_latency_ns = std.time.ns_per_s;
    for (0..blocks) |b| for (peers) |r| try s.request(r, 0, @intCast(b * block_size), block_size);
    try testing.expectEqual(1, s.el.pending_reads.items.len);
    // The first one asked first, but it does not wait for the answer.
    try s.hangUp(peers[0]);
    try s.el.io.advance(2 * std.time.ns_per_s);
    try s.run();
    for (peers[1..]) |r| for (0..blocks) |b| {
        const answer = r.heard(.piece, b) orelse return error.RequestIgnored;
        try testing.expectEqualSlices(u8, &be(@intCast(b * block_size)), answer[4..8]);
        try testing.expectEqualSlices(u8, s.data[b * block_size ..][0..block_size], answer[8..]);
    };
    try testing.expectEqual(0, s.el.read_followers.items.len);
}

// ── Smart ban ────────────────────────────────────────────────

/// Connects a peer that has the only piece and lets us download.
fn seeder(s: *Swarm) !*Remote {
    const r = try s.connect(.they_dialed);
    try s.say(r, .bitfield, &.{&.{0x80}});
    try s.say(r, .unchoke, &.{});
    return r;
}

test "a peer that sent a bad block is banned after it left, not the peer in its slot" {
    // Regression for 371582d: the ban looked up the slot after the fact.
    const s = try Swarm.create(.{ .pieces = 1, .piece_size = 3 * block_size });
    defer s.destroy();
    const bad = try seeder(s);
    try s.deliver(bad, 0, 0, .corrupt);
    try s.hangUp(bad);
    const heir = try seeder(s);
    try testing.expectEqual(bad.slot, heir.slot);
    try s.deliver(heir, 0, 1, .good);
    try s.deliver(heir, 0, 2, .good);
    try testing.expect(!s.tracker.isPieceComplete(0));
    for (0..3) |block| try s.deliver(heir, 0, @intCast(block), .good);
    try testing.expect(s.tracker.isPieceComplete(0));
    try testing.expect(s.isBanned(bad));
    try testing.expect(!s.isBanned(heir));
}

test "every peer that sent a bad block for a piece is banned, and no other" {
    const s = try Swarm.create(.{ .pieces = 1, .piece_size = 3 * block_size });
    defer s.destroy();
    const bad = try seeder(s);
    const also_bad = try seeder(s);
    const honest = try seeder(s);
    try s.deliver(bad, 0, 0, .corrupt);
    try s.deliver(also_bad, 0, 1, .corrupt);
    try s.deliver(honest, 0, 2, .good);
    try testing.expect(!s.tracker.isPieceComplete(0));
    try s.hangUp(bad);
    try s.hangUp(also_bad);
    for (0..3) |block| try s.deliver(honest, 0, @intCast(block), .good);
    try testing.expect(s.tracker.isPieceComplete(0));
    try testing.expect(s.isBanned(bad));
    try testing.expect(s.isBanned(also_bad));
    try testing.expect(!s.isBanned(honest));
}

test "the peer that ends a shared piece is not blamed for the block of another one" {
    const s = try Swarm.create(.{ .pieces = 1, .piece_size = 2 * block_size });
    defer s.destroy();
    const bad = try seeder(s);
    const honest = try seeder(s);
    try s.deliver(bad, 0, 0, .corrupt);
    try s.deliver(honest, 0, 1, .good);
    try testing.expect(!s.tracker.isPieceComplete(0));
    try testing.expectEqual(0, s.el.peers[honest.slot].hashfails);
}

test "a block never covers the blocks of other peers" {
    // One of them put bad bytes where three blocks of an honest peer were. The
    // piece was wrong then, and the next time the honest peer got the blame.
    const s = try Swarm.create(.{ .pieces = 1, .piece_size = 4 * block_size });
    defer s.destroy();
    const honest = try seeder(s);
    const bad = try seeder(s);
    for (1..4) |block| try s.deliver(honest, 0, @intCast(block), .good);
    const garbage: [4 * block_size]u8 = @splat(0xee);
    for ([_]struct { u32, u32 }{
        .{ 0, 4 * block_size },
        .{ 0, 2 * block_size },
        .{ 1, block_size },
        .{ 0, block_size - 1 },
        .{ 0, 100 },
        .{ 0, 0 },
    }) |case| {
        const offset, const len = case;
        try s.say(bad, .piece, &.{ &be(0), &be(offset), garbage[0..len] });
    }
    try s.deliver(honest, 0, 0, .good);
    for (0..4) |block| try s.deliver(bad, 0, @intCast(block), .good);
    try testing.expect(s.tracker.isPieceComplete(0));
    try testing.expect(!s.isBanned(honest));
    try testing.expectEqual(0, s.el.peers[honest.slot].hashfails);
}

test "a banned peer loses its other connections too" {
    const s = try Swarm.create(.{ .pieces = 1 });
    defer s.destroy();
    const bad = try seeder(s);
    // For another torrent it would come from the same address.
    const again = try s.connect(.they_dialed);
    s.el.peers[again.slot].address = bad.address;
    for (0..4) |_| try s.deliver(bad, 0, 0, .corrupt);
    try s.run();
    try testing.expect(s.isBanned(bad));
    try testing.expect(!s.isConnected(again));
}

test "a peer that always sends bad blocks cannot spoil a shared piece for good" {
    // Before, the piece was shared every time, was wrong every time, and
    // nobody was to blame.
    const s = try Swarm.create(.{ .pieces = 1, .piece_size = 4 * block_size });
    defer s.destroy();
    const bad = try seeder(s);
    const honest = try seeder(s);
    try s.deliver(bad, 0, 0, .corrupt);
    for (1..4) |block| try s.deliver(honest, 0, @intCast(block), .good);
    try testing.expect(!s.tracker.isPieceComplete(0));

    var next = [_]usize{ 0, 0 };
    for (0..100) |_| for ([_]*Remote{ bad, honest }, &next) |r, *n| {
        if (s.isBanned(r) or s.tracker.isPieceComplete(0)) break;
        const msg = r.heard(.request, n.*) orelse continue;
        n.* += 1;
        const block = std.mem.readInt(u32, msg[4..8], .big) / block_size;
        try s.deliver(r, 0, block, if (r == bad) .corrupt else .good);
    };
    try testing.expect(s.tracker.isPieceComplete(0));
    try testing.expect(s.isBanned(bad));
    try testing.expect(!s.isBanned(honest));
}

test "download pool reuses a written payload then drains when seeding" {
    const s = try Swarm.create(.{ .pieces = 2 });
    defer s.destroy();
    const r = try s.connect(.they_dialed);
    try s.say(r, .bitfield, &.{&.{0x80}});
    try s.say(r, .unchoke, &.{});
    const buf = s.el.peers[r.slot].piece_buf.?.ptr;
    try s.deliver(r, 0, 0, .good);
    try testing.expectEqual(block_size, s.el.download_pool.retained_bytes);
    try s.say(r, .have, &.{&be(1)});
    try testing.expectEqual(buf, s.el.peers[r.slot].piece_buf.?.ptr);
    try testing.expectEqual(0, s.el.download_pool.retained_bytes);
    try s.deliver(r, 1, 0, .good);
    try testing.expect(s.tracker.isComplete());
    try testing.expectEqual(0, s.el.download_pool.retained_bytes);
}
