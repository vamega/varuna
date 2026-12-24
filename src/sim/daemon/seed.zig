//! A BitTorrent client that has complete torrents and uploads them. It keeps
//! to the protocol. While the run has faults it is slow, chokes, disconnects
//! and goes away.
//!
//! With a `Lie` it is a hostile peer instead, and it never gets better.
//! With `takes` it has nothing, and downloads.

const std = @import("std");
const varuna = @import("varuna");
const World = @import("world.zig");
const Torrent = @import("content.zig").Torrent;
const utp = @import("utp.zig");
const gpa = World.gpa;
const sec = World.sec;
const ms = World.ms;

pub const port = World.peer_port;

/// What happened on a connection between a daemon and a seed.
pub const Observed = union(enum) {
    handshake,
    request: u32,
    block: u32,
    /// A block with other bytes than the torrent has. True: it was asked for.
    wrong_block: bool,
    metadata,
    /// The daemon told about other peers (PEX), or offered to.
    gossip,
};

pub const Lie = enum {
    none,
    /// Some or all of its blocks have wrong bytes.
    wrong_data,
    /// It has everything and lets others ask, but it never answers.
    promises,
    /// It says that it has everything, but it never sends some pieces.
    half,
    /// Its bitfield has the wrong length or claims pieces beyond the end.
    bad_bitfield,
    /// Many messages that make no sense.
    flood,
    /// Blocks that nobody asked for.
    unasked,
};

/// A peer that others tell about: address and port as in a compact list.
pub const Rumour = [6]u8;

pub const Seed = struct {
    world: *World.World,
    host: *World.Host,
    utp: *utp.Port = undefined,
    torrents: std.ArrayList(*Torrent) = .empty,
    connections: std.ArrayList(*Connection) = .empty,
    /// Percent chance per served block to disconnect or to choke.
    moody: u8,
    /// Longest delay of an answer.
    delay: u64,
    /// `opened` is when the connection began.
    observe: ?*const fn (seed: *Seed, ip: [4]u8, opened: u64, *Torrent, Observed) void = null,
    lie: Lie = .none,
    /// Percent of its blocks that are wrong.
    wrong: u8 = 0,
    /// It also gives wrong metadata for magnet links.
    wrong_metadata: bool = false,
    /// It downloads from the daemons that it dials.
    takes: bool = false,
    /// It tells every daemon about this peer, also for private torrents.
    rumour: ?Rumour = null,

    pub fn create(w: *World.World, name: []const u8, ip: [4]u8, moody: u8, delay: u64) *Seed {
        const self = gpa.create(Seed) catch @panic("OOM");
        self.* = .{ .world = w, .host = w.addHost(name, ip), .moody = moody, .delay = delay };
        const handler: World.Handler = .{ .ctx = self, .onOpen = onOpen, .onData = onData, .onClose = onClose };
        _ = w.listen(self.host, port, handler);
        self.utp = .open(w, self.host, port, handler);
        return self;
    }

    /// Connect to a daemon, instead of waiting for it.
    pub fn dial(self: *Seed, ip: [4]u8, to: u16, torrent: *Torrent, over: enum { tcp, utp }) void {
        const c = gpa.create(Connection) catch @panic("OOM");
        c.* = .{ .seed = self, .tcp = undefined, .opened = self.world.now, .dialed = torrent };
        c.tcp = switch (over) {
            .tcp => self.world.dial(self.host, ip, to, .{ .ctx = self, .onOpen = onOpen, .onData = onData, .onClose = onClose }),
            .utp => self.utp.dial(ip, to),
        };
        self.connections.append(gpa, c) catch @panic("OOM");
    }

    fn onOpen(ctx: *anyopaque, tcp: *World.Tcp) void {
        const self: *Seed = @ptrCast(@alignCast(ctx));
        if (self.find(tcp)) |c| {
            const t = c.dialed.?;
            return c.hello(if (t.hash2 != null and self.world.rng().boolean()) t.hash2.? else t.hash);
        }
        const c = gpa.create(Connection) catch @panic("OOM");
        c.* = .{ .seed = self, .tcp = tcp, .opened = self.world.now };
        self.connections.append(gpa, c) catch @panic("OOM");
    }

    fn find(self: *Seed, tcp: *World.Tcp) ?*Connection {
        for (self.connections.items) |c| if (c.tcp == tcp) return c;
        return null;
    }

    fn onData(ctx: *anyopaque, tcp: *World.Tcp) void {
        const self: *Seed = @ptrCast(@alignCast(ctx));
        const c = self.find(tcp) orelse return;
        while (tcp.isOpen()) {
            const used = c.take(tcp.received());
            if (used == 0) return;
            if (tcp.isOpen()) tcp.consume(used);
        }
    }

    fn onClose(ctx: *anyopaque, tcp: *World.Tcp) void {
        const self: *Seed = @ptrCast(@alignCast(ctx));
        for (self.connections.items, 0..) |c, i| if (c.tcp == tcp) {
            _ = self.connections.orderedRemove(i);
            return;
        };
    }

    pub fn connectedTo(self: *Seed, ip: [4]u8, torrent: *Torrent) bool {
        for (self.connections.items) |c| {
            if ((c.torrent orelse c.dialed) == torrent and c.tcp.isOpen() and std.mem.eql(u8, &c.tcp.remote_ip, &ip)) return true;
        }
        return false;
    }

    fn tell(self: *Seed, c: *const Connection, what: Observed) void {
        if (self.observe) |f| f(self, c.tcp.remote_ip, c.opened, c.torrent.?, what);
    }
};

const Connection = struct {
    seed: *Seed,
    tcp: *World.Tcp,
    opened: u64,
    /// What this peer wanted when it opened the connection.
    dialed: ?*Torrent = null,
    torrent: ?*Torrent = null,
    offered_gossip: bool = false,
    choking: bool = true,
    interested: bool = false,
    metadata_id: u8 = 0,
    /// Changes when a choke drops the requests that were not answered.
    round: u32 = 0,
    /// The pieces that the daemon has, and those of which it sent something.
    offered: std.DynamicBitSetUnmanaged = .{},
    took: std.DynamicBitSetUnmanaged = .{},
    /// How often this connection was asked for each block (piece and offset).
    asked: std.AutoHashMapUnmanaged([2]u32, u32) = .empty,

    /// A block may be lost by a choke or a recheck, so once is not enough.
    const ask_limit = 10;
    /// The number that this client gives to PEX messages.
    const pex_id = 1;

    const Later = struct {
        c: *Connection,
        what: union(enum) { unchoke, block: Block, hashes: [48]u8, unasked: u32, noise: u32, rumour },
    };
    const Block = struct { index: u32, begin: u32, len: u32, round: u32 };

    fn later(self: *Connection, delay: u64, what: @FieldType(Later, "what")) void {
        const l = gpa.create(Later) catch @panic("OOM");
        l.* = .{ .c = self, .what = what };
        self.seed.world.after(delay, l, runLater);
    }

    fn runLater(l: *Later) void {
        defer gpa.destroy(l);
        const self = l.c;
        const w = self.seed.world;
        if (!self.tcp.isOpen()) return;
        switch (l.what) {
            .unchoke => if (self.choking and self.interested) {
                self.choking = false;
                self.message(1, &.{});
            },
            .block => |b| {
                if (b.round != self.round) return;
                const wrong = w.chance(self.seed.wrong);
                self.sendBlock(b.index, b.begin, b.len, wrong);
                if (wrong) w.count(.wrong_blocks) else w.count(.pieces_served);
                if (self.tcp.stream != null) w.count(.utp_blocks);
                self.seed.tell(self, if (wrong) .{ .wrong_block = true } else .{ .block = b.len });
                if (w.faults and w.chance(self.seed.moody)) {
                    if (w.rng().boolean()) {
                        w.count(.peer_disconnects);
                        if (w.rng().boolean()) self.tcp.close() else self.tcp.reset();
                        Seed.onClose(self.seed, self.tcp);
                    } else {
                        self.choking = true;
                        self.round += 1;
                        self.message(0, &.{});
                        self.later(w.between(sec, 20 * sec), .unchoke);
                    }
                }
            },
            .hashes => |request| {
                const answer = self.torrent.?.answerHashes(&request) orelse self.broken("hash request {x}", .{&request});
                defer gpa.free(answer);
                if (w.faults and w.rng().uintLessThan(u8, 6) == 0) return self.message(23, &request);
                if (self.seed.wrong > 0 and w.rng().boolean()) {
                    answer[w.rng().intRangeLessThan(usize, 48, answer.len)] ^= 1;
                    w.count(.wrong_hashes);
                }
                self.message(22, answer);
            },
            .unasked => |left| {
                const t = self.torrent.?;
                const index = w.rng().uintLessThan(u32, t.pieceCount());
                const piece = t.piece(index);
                const begin = w.rng().uintLessThan(u32, @intCast((piece.len + 16383) / 16384)) * 16384;
                const wrong = w.rng().boolean();
                self.sendBlock(index, begin, @min(16384, @as(u32, @intCast(piece.len)) - begin), wrong);
                w.count(.unasked_blocks);
                if (wrong) self.seed.tell(self, .{ .wrong_block = false });
                if (left > 0) self.later(w.between(0, 2 * sec), .{ .unasked = left - 1 });
            },
            .noise => |left| {
                for (0..w.between(1, 40)) |_| {
                    if (!self.tcp.isOpen()) return;
                    self.noise();
                }
                if (left > 0) self.later(w.between(0, 5 * sec), .{ .noise = left - 1 });
            },
            .rumour => {
                var out: std.ArrayList(u8) = .empty;
                defer out.deinit(gpa);
                out.append(gpa, varuna.net.extensions.local_ut_pex_id) catch @panic("OOM");
                out.print(gpa, "d5:added6:{s}7:added.f1:\x02e", .{&self.seed.rumour.?}) catch @panic("OOM");
                self.message(20, out.items);
            },
        }
    }

    fn sendBlock(self: *Connection, index: u32, begin: u32, len: u32, wrong: bool) void {
        const block = gpa.alloc(u8, 8 + len) catch @panic("OOM");
        defer gpa.free(block);
        std.mem.writeInt(u32, block[0..4], index, .big);
        std.mem.writeInt(u32, block[4..8], begin, .big);
        @memcpy(block[8..], self.torrent.?.piece(index)[begin..][0..len]);
        if (wrong) block[8 + self.seed.world.rng().uintLessThan(usize, len)] ^= 1;
        self.message(7, block);
    }

    /// One message that no honest peer sends, or not so often.
    fn noise(self: *Connection) void {
        const w = self.seed.world;
        const r = w.rng();
        const n = self.torrent.?.pieceCount();
        w.count(.noise);
        var bytes: [64]u8 = undefined;
        r.bytes(&bytes);
        const odd = [_]u32{ 0, n - 1, n, n + 1, 0x7fffffff, 0xffffffff };
        for (0..3) |i| std.mem.writeInt(u32, bytes[i * 4 ..][0..4], odd[r.uintLessThan(usize, odd.len)], .big);
        switch (r.uintLessThan(u8, 40)) {
            0...9 => self.message(4, bytes[0..4]),
            10...13 => self.message(r.uintLessThan(u8, 4), &.{}),
            14...17 => self.message(6, bytes[0..12]),
            18...19 => self.message(8, bytes[0..12]),
            20...21 => self.message(9, bytes[0..2]),
            22...23 => self.message(r.intRangeAtMost(u8, 13, 17), bytes[0 .. 4 * r.uintLessThan(usize, 4)]),
            24...26 => self.message(20, bytes[0..r.uintLessThan(usize, 64)]),
            27 => self.message(20, "\x00d1:md11:ut_metadatai-1e6:ut_pexi999999999999ee13:metadata_sizei-5e4:reqqi0ee"),
            28 => self.message(20, "\x02d5:added5:abcde7:added.f0:e"),
            29...30 => self.message(r.intRangeAtMost(u8, 21, 23), bytes[0..r.uintLessThan(usize, 64)]),
            31 => self.message(5, bytes[0..r.uintLessThan(usize, 64)]),
            32...34 => self.message(r.intRangeAtMost(u8, 24, 255), bytes[0..r.uintLessThan(usize, 64)]),
            35...37 => self.tcp.write(&.{ 0, 0, 0, 0 }),
            38 => self.message(7, bytes[0 .. 8 + r.uintLessThan(usize, 56)]),
            else => if (r.uintLessThan(u8, 10) == 0) self.tcp.write(bytes[0..16]),
        }
    }

    fn hello(self: *Connection, hash: [20]u8) void {
        var bytes: [68]u8 = undefined;
        bytes[0..20].* = "\x13BitTorrent protocol".*;
        bytes[20..28].* = @splat(0);
        bytes[25] = 0x10;
        bytes[28..48].* = hash;
        bytes[48..68].* = "-SM0001-abcdefghijkl".*;
        bytes[66..68].* = self.seed.host.ip[2..4].*;
        self.tcp.write(&bytes);
    }

    fn bitfield(self: *Connection, t: *const Torrent) void {
        const r = self.seed.world.rng();
        const field = gpa.alloc(u8, (t.pieceCount() + 7) / 8 + 4) catch @panic("OOM");
        defer gpa.free(field);
        @memset(field, 0xff);
        var len = field.len - 4;
        const spare: u3 = @intCast(len * 8 - t.pieceCount());
        const lies = self.seed.lie == .bad_bitfield;
        if (lies) switch (r.uintLessThan(u8, 4)) {
            0 => len -= 1,
            1 => len += r.intRangeAtMost(usize, 1, 4),
            2 => len = 0,
            else => {},
        } else field[len - 1] = @as(u8, 0xff) << spare;
        self.message(5, field[0..len]);
        if (lies and r.boolean()) self.message(5, field[0..len]);
    }

    fn message(self: *Connection, id: u8, payload: []const u8) void {
        self.seed.world.log("{s}: sends message {d}: {x}", .{ self.seed.host.name, id, payload[0..@min(12, payload.len)] });
        var head: [5]u8 = undefined;
        std.mem.writeInt(u32, head[0..4], @intCast(payload.len + 1), .big);
        head[4] = id;
        const bytes = std.mem.concat(gpa, u8, &.{ &head, payload }) catch @panic("OOM");
        defer gpa.free(bytes);
        self.tcp.write(bytes);
    }

    fn hangUp(self: *Connection) usize {
        self.tcp.close();
        Seed.onClose(self.seed, self.tcp);
        return 0;
    }

    fn broken(self: *Connection, comptime fmt: []const u8, args: anytype) noreturn {
        self.seed.world.fail("bad-peer-message", "{s}: " ++ fmt, .{self.seed.host.name} ++ args);
    }

    /// Handle one message. Returns its length, or 0 if more bytes are needed.
    fn take(self: *Connection, bytes: []const u8) usize {
        const w = self.seed.world;
        if (self.torrent == null) {
            if (bytes.len == 0) return 0;
            // An encrypted handshake looks random. This client has no
            // encryption, so it closes, and the daemon has to try without.
            const magic = "\x13BitTorrent protocol";
            if (!std.mem.startsWith(u8, magic, bytes[0..@min(bytes.len, magic.len)])) return self.hangUp();
            if (bytes.len < 68) return 0;
            for (self.seed.torrents.items) |t| {
                if (t.has(bytes[28..48])) self.torrent = t;
            }
            const t = self.torrent orelse return self.hangUp();
            self.seed.tell(self, .handshake);
            if (self.dialed == null) self.hello(bytes[28..48].*);
            if (bytes[25] & 0x10 != 0) {
                var ext: std.ArrayList(u8) = .empty;
                defer ext.deinit(gpa);
                ext.append(gpa, 0) catch @panic("OOM");
                ext.print(gpa, "d1:md11:ut_metadatai3e6:ut_pexi{d}ee13:metadata_sizei{d}e1:pi{d}ee", .{ pex_id, t.info.len, port }) catch @panic("OOM");
                self.message(20, ext.items);
            }
            if (self.seed.takes) {
                self.offered = std.DynamicBitSetUnmanaged.initEmpty(gpa, t.pieceCount()) catch @panic("OOM");
                self.took = std.DynamicBitSetUnmanaged.initEmpty(gpa, t.pieceCount()) catch @panic("OOM");
                self.message(2, &.{});
                return 68;
            }
            self.bitfield(t);
            if (self.seed.rumour != null) self.later(w.between(0, 10 * sec), .rumour);
            switch (self.seed.lie) {
                .unasked => self.later(w.between(0, 2 * sec), .{ .unasked = 40 }),
                .flood => self.later(w.between(0, 2 * sec), .{ .noise = 20 }),
                else => {},
            }
            return 68;
        }
        const t = self.torrent.?;
        if (bytes.len < 4) return 0;
        const len = std.mem.readInt(u32, bytes[0..4], .big);
        if (len == 0) return 4;
        if (len > 1 << 20) self.broken("message of {d} bytes", .{len});
        if (bytes.len < 4 + len) return 0;
        const body = bytes[5 .. 4 + len];
        switch (bytes[4]) {
            2 => {
                self.interested = true;
                self.later(w.between(ms, if (w.faults) 5 * sec else 200 * ms), .unchoke);
            },
            3 => self.interested = false,
            6 => {
                w.log("{s}: gets a request of torrent {d}: {x}", .{ self.seed.host.name, t.index, body });
                if (body.len != 12) self.broken("request with {d} bytes", .{body.len});
                const index = std.mem.readInt(u32, body[0..4], .big);
                const begin = std.mem.readInt(u32, body[4..8], .big);
                const want = std.mem.readInt(u32, body[8..12], .big);
                if (index >= t.pieceCount() or want == 0 or want > 128 * 1024 or @as(u64, begin) + want > t.piece(index).len)
                    self.broken("request for piece {d}, offset {d}, length {d}", .{ index, begin, want });
                self.seed.tell(self, .{ .request = index });
                if (self.offered_gossip) self.seed.tell(self, .gossip);
                if (self.seed.lie == .promises or (self.seed.lie == .half and index % 2 == 0)) return 4 + len;
                if (!self.choking) {
                    const times = self.asked.getOrPutValue(gpa, .{ index, begin }, 0) catch @panic("OOM");
                    times.value_ptr.* += 1;
                    if (times.value_ptr.* > ask_limit and self.seed.lie == .none) w.fail("asked-again", "{d}.{d}.{d}.{d} asked {s} {d} times on one connection for piece {d}, offset {d}, of torrent {d}", .{
                        self.tcp.remote_ip[0], self.tcp.remote_ip[1], self.tcp.remote_ip[2], self.tcp.remote_ip[3],
                        self.seed.host.name,   times.value_ptr.*,     index,                 begin,
                        t.index,
                    });
                }
                if (!self.choking) self.later(w.between(ms, self.seed.delay), .{ .block = .{ .index = index, .begin = begin, .len = want, .round = self.round } });
            },
            20 => if (body.len > 0) self.extended(t, body[0], body[1..]),
            21 => {
                if (body.len != 48) self.broken("hash request with {d} bytes", .{body.len});
                if (self.seed.lie != .promises) self.later(w.between(ms, self.seed.delay), .{ .hashes = body[0..48].* });
            },
            1 => if (self.seed.takes) self.askForPieces(t),
            4 => if (self.seed.takes) self.offered.set(std.mem.readInt(u32, body[0..4], .big)),
            5 => if (self.seed.takes) for (0..t.pieceCount()) |i| {
                if (body[i / 8] & @as(u8, 0x80) >> @intCast(i % 8) != 0) self.offered.set(i);
            },
            7 => self.checkBlock(t, body),
            0, 8, 9, 14, 15, 16, 17, 22, 23 => {},
            else => |id| self.broken("message with id {d}", .{id}),
        }
        return 4 + len;
    }

    /// One block of each piece is enough: the daemon reads and checks whole
    /// pieces. A choke drops these requests, and the next unchoke repeats them.
    fn askForPieces(self: *Connection, t: *const Torrent) void {
        for (0..t.pieceCount()) |i| {
            if (!self.offered.isSet(i) or self.took.isSet(i)) continue;
            const len = t.piece(@intCast(i)).len;
            const begin = self.seed.world.between(0, (len - 1) / 16384) * 16384;
            var request: [12]u8 = undefined;
            for ([_]usize{ i, begin, @min(16384, len - begin) }, 0..) |n, k| std.mem.writeInt(u32, request[4 * k ..][0..4], @intCast(n), .big);
            self.message(6, &request);
        }
    }

    fn checkBlock(self: *Connection, t: *const Torrent, body: []const u8) void {
        const w = self.seed.world;
        // The noise of a hostile peer has requests in it.
        if ((!self.seed.takes and self.seed.lie == .none) or body.len < 8) self.broken("a block that nobody asked for", .{});
        const index = std.mem.readInt(u32, body[0..4], .big);
        const begin = std.mem.readInt(u32, body[4..8], .big);
        if (index >= t.pieceCount() or begin + body.len - 8 > t.piece(index).len) self.broken("a block outside piece {d}", .{index});
        const ip = self.tcp.remote_ip;
        if (!std.mem.eql(u8, t.piece(index)[begin..][0 .. body.len - 8], body[8..]))
            w.fail("bad-block-sent", "{d}.{d}.{d}.{d} sent wrong bytes of torrent {d}, piece {d}, offset {d}", .{ ip[0], ip[1], ip[2], ip[3], t.index, index, begin });
        if (!self.seed.takes) return;
        self.took.set(index);
        w.count(.blocks_taken);
    }

    fn extended(self: *Connection, t: *Torrent, id: u8, payload: []const u8) void {
        const bencode = varuna.torrent.bencode;
        const w = self.seed.world;
        if (id == 0) {
            const root = bencode.parse(gpa, payload) catch self.broken("extended handshake is not bencode: {x}", .{payload});
            defer bencode.freeValue(gpa, root);
            const m = bencode.dictGet(root.dict, "m") orelse return;
            if (bencode.dictGet(m.dict, "ut_metadata")) |v| self.metadata_id = @intCast(v.integer);
            if (bencode.dictGet(m.dict, "ut_pex") != null) self.offered_gossip = true;
            return;
        }
        if (id == pex_id) {
            w.count(.gossip);
            // It learns only from the metadata that a torrent is private.
            if (self.asked.count() > 0) self.seed.tell(self, .gossip);
            return;
        }
        if (id != 3 or self.metadata_id == 0) return;
        const request = varuna.net.ut_metadata.decode(gpa, payload) catch self.broken("bad ut_metadata message", .{});
        if (request.msg_type != .request) return;
        self.seed.tell(self, .metadata);
        if (self.tcp.stream != null) w.count(.utp_metadata);
        const from = @as(usize, request.piece) * 16384;
        if (from >= t.info.len) self.broken("metadata piece {d}", .{request.piece});
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(gpa);
        out.append(gpa, self.metadata_id) catch @panic("OOM");
        out.print(gpa, "d8:msg_typei1e5:piecei{d}e10:total_sizei{d}ee", .{ request.piece, t.info.len }) catch @panic("OOM");
        out.appendSlice(gpa, t.info[from..@min(from + 16384, t.info.len)]) catch @panic("OOM");
        if (self.seed.wrong_metadata) {
            w.count(.wrong_metadata);
            switch (w.between(0, 2)) {
                0 => out.items[out.items.len - 1 - w.rng().uintLessThan(usize, out.items.len - 40)] ^= 1,
                1 => out.shrinkRetainingCapacity(out.items.len - w.between(1, 30)),
                else => return,
            }
        }
        self.message(20, out.items);
    }
};
