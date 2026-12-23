//! A BitTorrent client that has complete torrents and uploads them. It keeps
//! to the protocol. While the run has faults it is slow, chokes, disconnects
//! and goes away.

const std = @import("std");
const varuna = @import("varuna");
const World = @import("world.zig");
const Torrent = @import("content.zig").Torrent;
const gpa = World.gpa;
const sec = World.sec;
const ms = World.ms;

pub const port = 6881;

/// What a daemon did on a connection to a seed.
pub const Observed = union(enum) { handshake, request: u32, block: u32, metadata };

pub const Seed = struct {
    world: *World.World,
    host: *World.Host,
    torrents: std.ArrayList(*Torrent) = .empty,
    connections: std.ArrayList(*Connection) = .empty,
    /// Percent chance per served block to disconnect or to choke.
    moody: u8,
    /// Longest delay of an answer.
    delay: u64,
    /// `opened` is when the connection began.
    observe: ?*const fn (ip: [4]u8, opened: u64, *Torrent, Observed) void = null,

    pub fn create(w: *World.World, index: usize, moody: u8, delay: u64) *Seed {
        const self = gpa.create(Seed) catch @panic("OOM");
        const name = std.fmt.allocPrint(gpa, "seed{d}", .{index}) catch @panic("OOM");
        self.* = .{ .world = w, .host = w.addHost(name, .{ 10, 0, 2, @intCast(index + 1) }), .moody = moody, .delay = delay };
        _ = w.listen(self.host, port, .{ .ctx = self, .onOpen = onOpen, .onData = onData, .onClose = onClose });
        return self;
    }

    fn onOpen(ctx: *anyopaque, tcp: *World.Tcp) void {
        const self: *Seed = @ptrCast(@alignCast(ctx));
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
            if (c.torrent == torrent and c.tcp.isOpen() and std.mem.eql(u8, &c.tcp.remote_ip, &ip)) return true;
        }
        return false;
    }
};

const Connection = struct {
    seed: *Seed,
    tcp: *World.Tcp,
    opened: u64,
    torrent: ?*Torrent = null,
    choking: bool = true,
    interested: bool = false,
    metadata_id: u8 = 0,
    /// Changes when a choke drops the requests that were not answered.
    round: u32 = 0,
    /// How often this connection was asked for each block (piece and offset).
    asked: std.AutoHashMapUnmanaged([2]u32, u32) = .empty,

    /// A block may be lost by a choke or a recheck, so once is not enough.
    const ask_limit = 10;

    const Later = struct {
        c: *Connection,
        what: union(enum) { unchoke, block: struct { index: u32, begin: u32, len: u32, round: u32 } },
    };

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
                var head: [8]u8 = undefined;
                std.mem.writeInt(u32, head[0..4], b.index, .big);
                std.mem.writeInt(u32, head[4..8], b.begin, .big);
                const block = std.mem.concat(gpa, u8, &.{ &head, self.torrent.?.piece(b.index)[b.begin..][0..b.len] }) catch @panic("OOM");
                defer gpa.free(block);
                self.message(7, block);
                w.count(.pieces_served);
                if (self.seed.observe) |f| f(self.tcp.remote_ip, self.opened, self.torrent.?, .{ .block = b.len });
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
        }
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
                if (std.mem.eql(u8, &t.hash, bytes[28..48])) self.torrent = t;
            }
            const t = self.torrent orelse return self.hangUp();
            if (self.seed.observe) |f| f(self.tcp.remote_ip, self.opened, t, .handshake);
            var hello: [68]u8 = undefined;
            hello[0..20].* = magic.*;
            hello[20..28].* = @splat(0);
            hello[25] = 0x10;
            hello[28..48].* = t.hash;
            hello[48..68].* = "-SM0001-abcdefghijkl".*;
            hello[67] = self.seed.host.ip[3];
            self.tcp.write(&hello);
            if (bytes[25] & 0x10 != 0) {
                var ext: std.ArrayList(u8) = .empty;
                defer ext.deinit(gpa);
                ext.append(gpa, 0) catch @panic("OOM");
                ext.print(gpa, "d1:md11:ut_metadatai3ee13:metadata_sizei{d}e1:pi{d}ee", .{ t.info.len, port }) catch @panic("OOM");
                self.message(20, ext.items);
            }
            const field = gpa.alloc(u8, (t.pieceCount() + 7) / 8) catch @panic("OOM");
            defer gpa.free(field);
            @memset(field, 0xff);
            const spare: u3 = @intCast(field.len * 8 - t.pieceCount());
            field[field.len - 1] = @as(u8, 0xff) << spare;
            self.message(5, field);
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
                if (self.seed.observe) |f| f(self.tcp.remote_ip, self.opened, t, .{ .request = index });
                if (!self.choking) {
                    const times = self.asked.getOrPutValue(gpa, .{ index, begin }, 0) catch @panic("OOM");
                    times.value_ptr.* += 1;
                    if (times.value_ptr.* > ask_limit and w.known.repeated_requests) w.fail("asked-again", "{d}.{d}.{d}.{d} asked {s} {d} times on one connection for piece {d}, offset {d}, of torrent {d}", .{
                        self.tcp.remote_ip[0], self.tcp.remote_ip[1], self.tcp.remote_ip[2], self.tcp.remote_ip[3],
                        self.seed.host.name,   times.value_ptr.*,     index,                 begin,
                        t.index,
                    });
                }
                if (!self.choking) self.later(w.between(ms, self.seed.delay), .{ .block = .{ .index = index, .begin = begin, .len = want, .round = self.round } });
            },
            20 => if (body.len > 0) self.extended(t, body[0], body[1..]),
            0, 1, 4, 5, 7, 8, 9, 14, 15, 16, 17, 21, 22, 23 => {},
            else => |id| self.broken("message with id {d}", .{id}),
        }
        return 4 + len;
    }

    fn extended(self: *Connection, t: *Torrent, id: u8, payload: []const u8) void {
        const bencode = varuna.torrent.bencode;
        if (id == 0) {
            const root = bencode.parse(gpa, payload) catch self.broken("extended handshake is not bencode: {x}", .{payload});
            defer bencode.freeValue(gpa, root);
            const m = bencode.dictGet(root.dict, "m") orelse return;
            if (bencode.dictGet(m.dict, "ut_metadata")) |v| self.metadata_id = @intCast(v.integer);
            return;
        }
        if (id != 3 or self.metadata_id == 0) return;
        const request = varuna.net.ut_metadata.decode(gpa, payload) catch self.broken("bad ut_metadata message", .{});
        if (request.msg_type != .request) return;
        if (self.seed.observe) |f| f(self.tcp.remote_ip, self.opened, t, .metadata);
        const from = @as(usize, request.piece) * 16384;
        if (from >= t.info.len) self.broken("metadata piece {d}", .{request.piece});
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(gpa);
        out.append(gpa, self.metadata_id) catch @panic("OOM");
        out.print(gpa, "d8:msg_typei1e5:piecei{d}e10:total_sizei{d}ee", .{ request.piece, t.info.len }) catch @panic("OOM");
        out.appendSlice(gpa, t.info[from..@min(from + 16384, t.info.len)]) catch @panic("OOM");
        self.message(20, out.items);
    }
};
