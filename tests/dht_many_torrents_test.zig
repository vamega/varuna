//! The DHT engine with many torrents, in a simulated network of nodes. Nothing
//! leaves the process, and the time is simulated.

const std = @import("std");
const varuna = @import("varuna");
const net = @import("net_compat");
const side_by_side = @import("side_by_side.zig");

const Clock = varuna.runtime.Clock;
const Random = varuna.runtime.Random;
const DhtEngine = varuna.dht.DhtEngine;
const krpc = varuna.dht.krpc;
const node_id = varuna.dht.node_id;
const NodeId = node_id.NodeId;

const testing = std.testing;

/// Nodes that know others as in a real DHT: a few at every distance, and all
/// of those that are close to them.
const Network = struct {
    engine: *DhtEngine,
    random: Random,
    /// Sorted.
    nodes: [node_count]NodeId = undefined,
    /// Immutable compact encodings of `nodes`, precomputed once.
    compact_nodes: [node_count][26]u8 = undefined,
    is_alive: [node_count]bool = undefined,
    on_their_way: std.Deque(Message) = .empty,
    searches: std.AutoHashMapUnmanaged(NodeId, Search) = .empty,
    /// Memoized `closestTo(target)` results — `nodes` is immutable after init.
    closest_cache: std.AutoHashMapUnmanaged(NodeId, [k]u32) = .empty,
    /// Any node gives a peer for this torrent.
    everyone_has_peers: ?NodeId = null,
    queries: u64 = 0,
    announces: u64 = 0,
    peers_found: u64 = 0,
    /// In one pass of the event loop.
    most_packets: usize = 0,

    const node_count = 3000;
    const latency_ms = 100;
    const k = 8;
    const start_seconds = 1_000_000;

    /// What the network sees of a torrent.
    const Search = struct {
        /// When the last query came. A new search begins after a minute of quiet.
        last: i64,
        count: u32 = 1,
        /// In how many of the searches we announced ourselves.
        announced: u32 = 0,
        has_announced: bool = false,
    };

    const Message = struct { due: i64, node: u32, transaction: [2]u8, target: NodeId };

    fn create() !*Network {
        const self = try testing.allocator.create(Network);
        self.* = .{ .engine = undefined, .random = .simRandom(7) };
        const r = &self.random;
        for (&self.nodes) |*id| id.* = node_id.generateRandom(r);
        std.mem.sort(NodeId, &self.nodes, {}, struct {
            fn lessThan(_: void, a: NodeId, b: NodeId) bool {
                return node_id.order(a, b) == .lt;
            }
        }.lessThan);
        for (&self.compact_nodes, 0..) |*compact, node| {
            compact.* = node_id.encodeCompactNode(.{ .id = self.nodes[node], .address = addressOf(@intCast(node)) });
        }
        for (&self.is_alive) |*alive| alive.* = r.uintLessThan(u32, 100) < 75;
        self.engine = try DhtEngine.create(testing.allocator, r, node_id.generateRandom(r));
        self.engine.clock = .simAtSecs(start_seconds);
        for (0..200) |_| {
            const node = r.uintLessThan(u32, node_count);
            _ = self.engine.table.addNode(.{ .id = self.nodes[node], .address = addressOf(node) }, start_seconds);
        }
        return self;
    }

    fn destroy(self: *Network) void {
        self.engine.deinit();
        testing.allocator.destroy(self.engine);
        self.on_their_way.deinit(testing.allocator);
        self.searches.deinit(testing.allocator);
        self.closest_cache.deinit(testing.allocator);
        testing.allocator.destroy(self);
    }

    fn addressOf(node: u32) net.Address {
        return .initIp4(.{ 10, @intCast(node >> 16), @truncate(node >> 8), @truncate(node) }, 6881);
    }

    fn nodeAt(address: net.Address) u32 {
        const bytes: [4]u8 = @bitCast(address.in.sa.addr);
        return @as(u32, bytes[1]) << 16 | @as(u32, bytes[2]) << 8 | bytes[3];
    }

    fn now(self: *const Network) i64 {
        return self.engine.clock.now() - start_seconds;
    }

    fn run(self: *Network, seconds: i64) !void {
        const end = self.engine.clock.nowMs() + seconds * 1000;
        while (self.engine.clock.nowMs() < end) try self.step();
    }

    fn step(self: *Network) !void {
        const engine = self.engine;
        engine.clock.advanceMs(latency_ms);
        while (self.on_their_way.front()) |message| {
            if (message.due > engine.clock.nowMs()) break;
            self.answer(self.on_their_way.popFront().?);
        }
        engine.tick(engine.clock.now());

        const packets = engine.drainSendQueue();
        defer engine.freeSendQueueBatch(packets);
        self.most_packets = @max(self.most_packets, packets.len);
        for (packets) |packet| try self.receive(packet.data[0..packet.len], packet.remote);
        const results = engine.drainPeerResults();
        defer engine.freePeerResultsBatch(results);
        for (results) |result| {
            self.peers_found += 1;
            testing.allocator.free(result.peers);
        }
    }

    fn receive(self: *Network, data: []const u8, address: net.Address) !void {
        const query = (try krpc.parse(data)).query;
        const node = nodeAt(address);
        switch (query.method) {
            .announce_peer => {
                self.announces += 1;
                const search = self.searches.getPtr(query.target.?).?;
                if (!search.has_announced) search.announced += 1;
                search.has_announced = true;
                return;
            },
            .get_peers => {
                const entry = try self.searches.getOrPut(testing.allocator, query.target.?);
                const search = entry.value_ptr;
                if (!entry.found_existing) {
                    search.* = .{ .last = self.now() };
                } else if (self.now() - search.last > 60) {
                    search.count += 1;
                    search.has_announced = false;
                }
                search.last = self.now();
            },
            .find_node, .ping => {},
        }
        self.queries += 1;
        if (!self.is_alive[node]) return;
        try self.on_their_way.pushBack(testing.allocator, .{
            .due = self.engine.clock.nowMs() + latency_ms,
            .node = node,
            .transaction = query.transaction_id[0..2].*,
            .target = query.target orelse self.nodes[node],
        });
    }

    fn answer(self: *Network, message: Message) void {
        const from = self.nodes[message.node];
        var known: [k]u32 = undefined;
        var compact: [k * 26]u8 = undefined;
        const count = self.nodesKnownBy(from, message.target, &known);
        for (known[0..count], 0..) |node, i| {
            compact[i * 26 ..][0..26].* = self.compact_nodes[node];
        }
        const is_popular = if (self.everyone_has_peers) |hash| std.mem.eql(u8, &hash, &message.target) else false;
        const holds_peers = is_popular or blk: {
            if (message.target[19] % 3 != 0) break :blk false;
            var closest: [k]u32 = undefined;
            const closest_count = self.closestTo(message.target, &closest);
            break :blk std.mem.findScalar(u32, closest[0..closest_count], message.node) != null;
        };
        const values = [_][6]u8{.{ 10, 9, 9, 9, 1, 1 }};
        var buf: [1500]u8 = undefined;
        const len = krpc.encodeGetPeersResponseFull(&buf, &message.transaction, from, "token", compact[0 .. count * 26], null, if (holds_peers) &values else null, null) catch unreachable;
        self.engine.handleIncoming(buf[0..len], addressOf(message.node));
    }

    /// Those that have at least `bits` bits in common with the target.
    fn nodesNear(self: *const Network, target: NodeId, bits: u8) struct { u32, u32 } {
        const bounds = prefixBounds(target, bits);
        return .{ self.countBefore(bounds.first), self.countBefore(bounds.last) };
    }

    fn countBefore(self: *const Network, id: NodeId) u32 {
        return @intCast(std.sort.lowerBound(NodeId, &self.nodes, id, node_id.order));
    }

    fn closestTo(self: *Network, target: NodeId, buf: *[k]u32) usize {
        if (self.closest_cache.get(target)) |cached| {
            buf.* = cached;
            return k;
        }
        var bits: u8 = 16;
        var first: u32, var last: u32 = .{ 0, 0 };
        while (last - first < k) : (bits -= 1) first, last = self.nodesNear(target, bits);
        var all: [node_count]u32 = undefined;
        for (all[0 .. last - first], first..) |*node, i| node.* = @intCast(i);
        std.mem.sort(u32, all[0 .. last - first], .{ self, target }, struct {
            fn lessThan(ctx: struct { *const Network, NodeId }, a: u32, b: u32) bool {
                return node_id.isCloser(ctx[1], ctx[0].nodes[a], ctx[0].nodes[b]);
            }
        }.lessThan);
        buf.* = all[0..k].*;
        self.closest_cache.put(testing.allocator, target, buf.*) catch {};
        return k;
    }

    fn nodesKnownBy(self: *Network, from: NodeId, target: NodeId, buf: *[k]u32) usize {
        const common = if (node_id.distanceBucket(from, target)) |bucket| 159 - bucket else 160;
        const first, const last = self.nodesNear(target, @min(common + 1, 16));
        if (last - first < 4 * k) return self.closestTo(target, buf);
        for (buf) |*node| node.* = first + self.random.uintLessThan(u32, last - first);
        return k;
    }

    fn hashOf(index: u32) [20]u8 {
        var hash: [20]u8 = undefined;
        std.crypto.hash.Sha1.hash(std.mem.asBytes(&index), &hash, .{});
        return hash;
    }
};

/// The lowest and highest NodeIds that share at least `bits` leading bits with
/// `target`.
fn prefixBounds(target: NodeId, bits: u8) struct { first: NodeId, last: NodeId } {
    var first = target;
    var last = target;
    if (bits >= 160) return .{ .first = first, .last = last };
    const full_bytes: usize = @intCast(bits / 8);
    const rem: u8 = bits % 8;
    if (rem == 0) {
        @memset(first[full_bytes..], 0);
        @memset(last[full_bytes..], 0xff);
    } else {
        const keep: u8 = @as(u8, 0xff) << @intCast(8 - rem);
        first[full_bytes] &= keep;
        last[full_bytes] |= ~keep;
        @memset(first[full_bytes + 1 ..], 0);
        @memset(last[full_bytes + 1 ..], 0xff);
    }
    return .{ .first = first, .last = last };
}

test "byte-oriented prefix bounds match the bit-by-bit loop" {
    var random = Random.simRandom(0x5eed);
    const targets = [_]NodeId{
        @splat(0),
        @splat(0xff),
        @splat(0x80),
        @splat(0x7f),
    };
    for (0..64) |_| {
        var target: NodeId = undefined;
        random.bytes(&target);
        for (0..161) |bits| {
            var first = target;
            var last = target;
            for (bits..160) |bit| {
                const mask = @as(u8, 0x80) >> @intCast(bit % 8);
                first[bit / 8] &= ~mask;
                last[bit / 8] |= mask;
            }
            const got = prefixBounds(target, @intCast(bits));
            try testing.expectEqual(first, got.first);
            try testing.expectEqual(last, got.last);
        }
    }
    for (targets) |target| {
        for (0..161) |bits| {
            var first = target;
            var last = target;
            for (bits..160) |bit| {
                const mask = @as(u8, 0x80) >> @intCast(bit % 8);
                first[bit / 8] &= ~mask;
                last[bit / 8] |= mask;
            }
            const got = prefixBounds(target, @intCast(bits));
            try testing.expectEqual(first, got.first);
            try testing.expectEqual(last, got.last);
        }
    }
}

/// The packets that few torrents may send per minute, with some room for the
/// edges.
const packets_per_minute = 20 * 60 + 60;

test "every torrent is searched again and again, in turn" {
    const network = try Network.create();
    defer network.destroy();
    for (0..60) |i| network.engine.requestPeers(Network.hashOf(@intCast(i)), null);
    try network.run(10 * 60);
    try testing.expectEqual(60, network.searches.count());
    try network.run(40 * 60);
    var searches = network.searches.valueIterator();
    while (searches.next()) |search| {
        try testing.expect(network.now() - search.last < 20 * 60);
        try testing.expect(search.count >= 3);
        try testing.expectEqual(search.count, search.announced);
    }
}

test "more torrents than fit in one round take turns, and send no more packets" {
    const network = try Network.create();
    defer network.destroy();
    const engine = network.engine;
    const count = 300;
    for (0..count) |i| engine.requestPeers(Network.hashOf(@intCast(i)), null);
    // The first of them have nobody to download from.
    for (0..count / 10) |i| engine.setWantsPeers(Network.hashOf(@intCast(i)), null, true);

    const added = Network.hashOf(count);
    const gone = Network.hashOf(count - 1);
    for (0..90) |minute| {
        const before = network.queries + network.announces;
        if (minute == 60) {
            engine.requestPeers(added, null);
            engine.cancelPeers(gone, null);
        }
        try network.run(60);
        try testing.expect(network.queries + network.announces - before <= packets_per_minute);
        if (minute == 60) try testing.expect(network.searches.contains(added));
    }
    try testing.expect(network.now() - network.searches.get(gone).?.last > 28 * 60);

    var turns: [2]u32 = .{ 0, 0 };
    for (0..count - 1) |i| {
        const search = network.searches.get(Network.hashOf(@intCast(i))).?;
        try testing.expect(network.now() - search.last < 30 * 60);
        turns[@intFromBool(i < count / 10)] += search.count;
    }
    // Sooner, but not only they.
    const per_wanting = turns[1] / (count / 10);
    const per_other = turns[0] / (count - 1 - count / 10);
    try testing.expect(per_wanting >= 2 * per_other);
    try testing.expect(per_other >= 3);
}

test "the speed follows the number of torrents" {
    const network = try Network.create();
    defer network.destroy();
    const count = 1000;
    for (0..count) |i| network.engine.requestPeers(Network.hashOf(@intCast(i)), null);
    for (0..45) |_| {
        const before = network.queries + network.announces;
        try network.run(60);
        try testing.expect(network.queries + network.announces - before <= count * 50 / 15 + 60);
    }
    for (0..count) |i| {
        const search = network.searches.get(Network.hashOf(@intCast(i))).?;
        try testing.expect(network.now() - search.last <= 17 * 60);
        try testing.expect(search.count >= 2);
    }
}

test "a hundred torrents send no more than they always did" {
    const network = try Network.create();
    defer network.destroy();
    for (0..100) |i| {
        network.engine.requestPeers(Network.hashOf(@intCast(i)), null);
        network.engine.setWantsPeers(Network.hashOf(@intCast(i)), null, true);
    }
    for (0..15) |_| {
        const before = network.queries + network.announces;
        try network.run(60);
        try testing.expect(network.queries + network.announces - before <= packets_per_minute);
    }
}

test "the user limits the speed" {
    for ([_]u32{ 5, 40 }) |max| {
        const network = try Network.create();
        defer network.destroy();
        network.engine.max_packets_per_second = max;
        for (0..2000) |i| network.engine.requestPeers(Network.hashOf(@intCast(i)), null);
        try network.run(60);
        const before = network.queries + network.announces;
        try network.run(5 * 60);
        const per_minute = (network.queries + network.announces - before) / 5;
        try testing.expect(per_minute <= max * 60 + 10);
        try testing.expect(per_minute >= max * 50);
    }
}

test "at the highest speed the packets go out in small groups, and none is lost" {
    const network = try Network.create();
    defer network.destroy();
    const engine = network.engine;
    engine.max_packets_per_second = varuna.dht.dht.highest_max_packets_per_second;
    for (0..40_000) |i| engine.requestPeers(Network.hashOf(@intCast(i)), null);
    try network.run(30);
    const before = network.queries + network.announces;
    try network.run(10);
    try testing.expect(network.queries + network.announces - before >= 10 * 1800);
    // Those to nodes that are gone, for 15 seconds.
    try testing.expect(engine.pending.count > 4000);
    // The event loop was busy with something else.
    engine.clock.advance(20);
    try network.run(1);
    try testing.expect(network.most_packets <= 2000 / 10 + 20);
    // Each search that ended has announced, so no answer was missed.
    try testing.expect(network.announces > 1000);
}

test "torrents may go while their searches wait to send" {
    const network = try Network.create();
    defer network.destroy();
    network.engine.max_packets_per_second = 5;
    for (0..20) |i| network.engine.requestPeers(Network.hashOf(@intCast(i)), null);
    for (0..1000) |_| {
        const first = network.engine.ready_lookups.first orelse {
            try network.step();
            continue;
        };
        if (first.next != null) break;
        try network.step();
    } else return error.NoneWaits;
    for (1..20) |i| network.engine.cancelPeers(Network.hashOf(@intCast(i)), null);
    try testing.expect(network.engine.searches_running <= 1);
    try network.run(5 * 60);
    try testing.expectEqual(1, network.searches.get(Network.hashOf(0)).?.announced);
}

test "a slow loop does not get a burst for every torrent that waits" {
    const network = try Network.create();
    defer network.destroy();
    for (0..100) |i| network.engine.requestPeers(Network.hashOf(@intCast(i)), null);
    try network.run(5);
    network.engine.clock.advance(3600);
    try network.run(5);
    try testing.expect(network.most_packets <= 20 / 10 + 20);
}

test "few torrents need little memory for their searches" {
    const allocator = testing.allocator;
    const network = try Network.create();
    defer network.destroy();
    var counting: std.testing.FailingAllocator = .init(allocator, .{});
    network.engine.deinit();
    allocator.destroy(network.engine);
    const a = counting.allocator();
    network.engine = try DhtEngine.create(a, &network.random, node_id.generateRandom(&network.random));
    network.engine.clock = .simAtSecs(Network.start_seconds);
    for (0..200) |node| _ = network.engine.table.addNode(.{ .id = network.nodes[node], .address = Network.addressOf(@intCast(node)) }, Network.start_seconds);
    for (0..100) |i| network.engine.requestPeers(Network.hashOf(@intCast(i)), null);
    var most: usize = 0;
    for (0..600) |_| {
        try network.step();
        most = @max(most, counting.allocated_bytes - counting.freed_bytes);
    }
    try testing.expect(most < 2 << 20);
    network.engine.deinit();
    a.destroy(network.engine);
    network.engine = try DhtEngine.create(allocator, &network.random, @splat(1));
}

test "many downloads without peers do not keep the others from their turn" {
    // Too little for one turn every 15 minutes, and enough.
    try side_by_side.run(u32, &.{ 20, 200 }, .computes, struct {
        fn check(max: u32) !void {
            const network = try Network.create();
            defer network.destroy();
            network.engine.max_packets_per_second = max;
            const count = 320;
            const wanting = 300;
            for (0..count) |i| network.engine.requestPeers(Network.hashOf(@intCast(i)), null);
            for (0..wanting) |i| network.engine.setWantsPeers(Network.hashOf(@intCast(i)), null, true);
            try network.run(90 * 60);
            var turns: u32 = 0;
            for (0..count) |i| {
                const search = network.searches.get(Network.hashOf(@intCast(i))).?;
                if (i < wanting) turns += search.count;
                try testing.expect(search.count >= 2);
                if (i >= wanting and max == 200) try testing.expect(search.count >= 5);
                // No search stops halfway for a minute. The last one may still run.
                try testing.expect(search.announced + 1 >= search.count);
            }
            // They ask only the closest nodes while others wait.
            try testing.expect(turns >= 5 * wanting);
        }
    }.check);
}

test "new torrents do not keep the others from their turn" {
    const network = try Network.create();
    defer network.destroy();
    const engine = network.engine;
    for (0..20) |i| engine.requestPeers(Network.hashOf(@intCast(i)), null);
    try network.run(14 * 60);
    for (20..2000) |i| engine.requestPeers(Network.hashOf(@intCast(i)), null);
    try network.run(5 * 60);
    try testing.expect(network.searches.count() < 1500);
    for (0..20) |i| try testing.expect(network.searches.get(Network.hashOf(@intCast(i))).?.last > 14 * 60);
}

test "both swarms of a hybrid torrent are searched, and stop together" {
    const network = try Network.create();
    defer network.destroy();
    const v1, const v2 = .{ Network.hashOf(1), Network.hashOf(2) };
    network.engine.requestPeers(v1, v2);
    try network.run(20 * 60);
    for ([_]NodeId{ v1, v2 }) |hash| try testing.expect(network.searches.get(hash).?.announced >= 2);
    network.engine.cancelPeers(v1, v2);
    const before = network.searches.get(v1).?.count + network.searches.get(v2).?.count;
    try network.run(20 * 60);
    try testing.expectEqual(before, network.searches.get(v1).?.count + network.searches.get(v2).?.count);
}

test "a late answer to a search that ended gives no peers to the next one" {
    const network = try Network.create();
    defer network.destroy();
    const old, const new = .{ @as(NodeId, @splat(0x33)), @as(NodeId, @splat(0x44)) };
    network.engine.requestPeers(old, null);
    try network.step();
    try testing.expect(network.on_their_way.len > 0);
    network.engine.cancelPeers(old, null);
    network.engine.requestPeers(new, null);
    network.engine.tick(network.engine.clock.now());
    try testing.expectEqual(1, network.engine.diagnostics(new).active_lookups);
    network.everyone_has_peers = old;
    try network.run(60);
    try testing.expect(network.searches.get(new).?.announced > 0);
    try testing.expectEqual(0, network.peers_found);
}

test "the time and memory of fifty thousand torrents" {
    const allocator = testing.allocator;
    var random: Random = .simRandom(3);
    var counting: std.testing.FailingAllocator = .init(allocator, .{});
    const engine = try DhtEngine.create(counting.allocator(), &random, node_id.generateRandom(&random));
    defer {
        engine.deinit();
        counting.allocator().destroy(engine);
    }
    engine.clock = .simAtSecs(Network.start_seconds);
    const empty = counting.allocated_bytes - counting.freed_bytes;
    const count = 50_000;
    const begin = std.Io.Timestamp.now(testing.io, .awake);
    for (0..count) |i| engine.requestPeers(Network.hashOf(@intCast(i)), null);
    for (0..count) |i| engine.setWantsPeers(Network.hashOf(@intCast(i)), null, i % 2 == 0);
    const bytes = counting.allocated_bytes - counting.freed_bytes - empty;
    try testing.expect(bytes < 128 * count);
    for (0..count) |i| engine.cancelPeers(Network.hashOf(@intCast(i)), null);
    // A walk through the list for each of them takes minutes.
    const seconds = begin.durationTo(std.Io.Timestamp.now(testing.io, .awake)).toSeconds();
    try testing.expect(seconds < 20);
    try testing.expectEqual(0, engine.registeredSearchCount());
}
