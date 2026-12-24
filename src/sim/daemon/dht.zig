//! A small DHT that knows a peer for every torrent. Each of its nodes knows
//! all the others, and the daemons that have asked anything. Its answers are
//! correct.

const std = @import("std");
const varuna = @import("varuna");
const net = @import("net_compat");
const World = @import("world.zig");
const bencode = varuna.torrent.bencode;
const gpa = World.gpa;

pub const port: u16 = 6881;

/// Fewer than a bucket of the daemon holds, so there are no others to find.
pub const count = 3;

const Node = struct {
    dht: *Dht,
    host: *World.Host,
    id: [20]u8,

    /// What a daemon at this address must announce itself with.
    fn token(self: *const Node, ip: [4]u8) [8]u8 {
        var out: [8]u8 = undefined;
        std.mem.writeInt(u64, &out, std.hash.Wyhash.hash(std.mem.readInt(u32, &ip, .big), &self.id), .big);
        return out;
    }
};

pub const Dht = struct {
    world: *World.World,
    nodes: [count]Node,
    /// Address and port of the peer.
    peer: [6]u8,
    silent_until: u64 = 0,
    /// Of all nodes, compact: ID, address and port.
    known: std.ArrayList([26]u8) = .empty,
    /// A daemon looks for peers of a torrent, or says that it has it.
    onSearch: *const fn (ip: [4]u8, hash: [20]u8) void,

    pub fn create(w: *World.World, peer: [6]u8, onSearch: *const fn ([4]u8, [20]u8) void) *Dht {
        const self = gpa.create(Dht) catch @panic("OOM");
        self.* = .{ .world = w, .nodes = undefined, .peer = peer, .onSearch = onSearch };
        for (&self.nodes, 0..) |*node, i| {
            node.* = .{ .dht = self, .host = w.addHost("dht node", .{ 10, 0, 6, @intCast(i + 1) }), .id = undefined };
            w.rng().bytes(&node.id);
            _ = w.bindUdp(node.host, port, .{ .ctx = node, .onDatagram = onDatagram });
            self.remember(node.id, node.host.ip, port);
        }
        return self;
    }

    /// Where a daemon asks first. The address of the first node.
    pub const first = [_]varuna.dht.bootstrap.BootstrapEntry{.{ .host = "10.0.6.1", .port = port }};

    /// No node answers for a time, as if the daemons had no network yet.
    pub fn silence(self: *Dht, time: u64) void {
        self.silent_until = self.world.now + time;
    }

    fn onDatagram(ctx: *anyopaque, from: net.Address, data: []const u8) void {
        const node: *Node = @ptrCast(@alignCast(ctx));
        const self = node.dht;
        const w = self.world;
        if (w.now < self.silent_until) return;
        const root = bencode.parse(gpa, data) catch w.fail("bad-dht-message", "not bencode: {x}", .{data});
        defer bencode.freeValue(gpa, root);
        const kind = (bencode.dictGet(root.dict, "y") orelse w.fail("bad-dht-message", "no y: {x}", .{data})).bytes;
        if (!std.mem.eql(u8, kind, "q")) return;
        w.count(.dht_queries);
        const transaction = bencode.dictGet(root.dict, "t").?.bytes;
        const query = bencode.dictGet(root.dict, "q").?.bytes;
        const args = bencode.dictGet(root.dict, "a").?.dict;
        const id = bencode.dictGet(args, "id").?.bytes;
        const ip = World.ip4Of(from).?;
        w.log("dht node: {s} from {d}.{d}.{d}.{d}", .{ query, ip[0], ip[1], ip[2], ip[3] });
        self.remember(id[0..20].*, ip, from.getPort());

        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(gpa);
        out.print(gpa, "d1:rd2:id20:{s}", .{&node.id}) catch @panic("OOM");
        const searches = std.mem.eql(u8, query, "get_peers");
        if (searches or std.mem.eql(u8, query, "find_node")) {
            // Never more than fit in a datagram.
            const list = self.known.items[0..@min(16, self.known.items.len)];
            out.print(gpa, "5:nodes{d}:", .{list.len * 26}) catch @panic("OOM");
            for (list) |*o| out.appendSlice(gpa, o) catch @panic("OOM");
        }
        if (searches) out.print(gpa, "5:token8:{s}6:valuesl6:{s}e", .{ &node.token(ip), &self.peer }) catch @panic("OOM");
        if (searches) w.count(if (self.silent_until > 0) .dht_late_searches else .dht_searches);
        const announces = std.mem.eql(u8, query, "announce_peer");
        if (announces) {
            const token = bencode.dictGet(args, "token").?.bytes;
            if (!std.mem.eql(u8, token, &node.token(ip))) w.fail("bad-dht-token", "a daemon announces with the token {x}, which this node did not give", .{token});
            w.count(.dht_announces);
        }
        if (searches or announces) {
            const hash = bencode.dictGet(args, "info_hash").?.bytes;
            self.onSearch(ip, hash[0..20].*);
        }
        out.print(gpa, "e1:t{d}:{s}1:y1:re", .{ transaction.len, transaction }) catch @panic("OOM");
        w.sendDatagram(node.host, port, from, out.items);
    }

    fn remember(self: *Dht, id: [20]u8, ip: [4]u8, from_port: u16) void {
        var info: [26]u8 = undefined;
        info[0..20].* = id;
        info[20..24].* = ip;
        std.mem.writeInt(u16, info[24..26], from_port, .big);
        for (self.known.items) |*o| if (std.mem.eql(u8, o[20..24], &ip)) {
            o.* = info;
            return;
        };
        self.known.append(gpa, info) catch @panic("OOM");
    }
};
