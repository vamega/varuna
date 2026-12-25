//! A daemon that starts without a network, or loses it for a long time, joins
//! the DHT when the network is back. The time is simulated, and the names and
//! the nodes exist only here.

const std = @import("std");
const varuna = @import("varuna");
const net = @import("net_compat");

const SimIO = varuna.io.sim_io.SimIO;
const EventLoop = varuna.io.event_loop.EventLoopOf(SimIO);
const Clock = varuna.runtime.Clock;
const DhtEngine = varuna.dht.DhtEngine;
const krpc = varuna.dht.krpc;
const node_id = varuna.dht.node_id;
const testing = std.testing;
const a = testing.allocator;

const router_name = "router.test";
const start = 1_000_000;
const minute = 60;
const hour = 60 * minute;

const Harness = struct {
    el: EventLoop,
    engine: *DhtEngine,
    executor: *EventLoop.UdpTrackerExecutor,
    now: i64 = start,
    name_resolves: bool = false,
    /// The last byte of the address of each node that answers. 1 is the router.
    /// They know each other.
    alive: []const u8 = &.{},
    /// When the router got a ping, or its name could not be resolved.
    asked: std.ArrayList(i64) = .empty,

    fn init(self: *Harness) !void {
        self.* = .{
            .el = try EventLoop.initBareWithIO(a, try SimIO.init(a, .{ .seed = 1 }), 0),
            .engine = undefined,
            .executor = undefined,
        };
        self.engine = try DhtEngine.create(a, &self.el.random, @splat(0xff));
        self.el.dht_engine = self.engine;
        self.executor = try EventLoop.UdpTrackerExecutor.create(a, &self.el.io, &self.el.random, .{});
        self.el.udp_tracker_executor = self.executor;
        self.el.dht_bootstrap_nodes = &.{.{ .host = router_name, .port = 6881 }};
        self.setClock();
    }

    fn deinit(self: *Harness) void {
        self.el.udp_tracker_executor = null;
        self.executor.destroy();
        self.engine.deinit();
        a.destroy(self.engine);
        self.el.deinit();
        self.asked.deinit(a);
    }

    fn setClock(self: *Harness) void {
        self.el.clock = .simAtSecs(self.now);
        self.engine.clock = self.el.clock;
        self.executor.clock = self.el.clock;
    }

    fn run(self: *Harness, seconds: i64) !void {
        for (0..@intCast(seconds)) |_| {
            self.now += 1;
            self.setClock();
            try self.prepareName();
            const next = self.engine.ask_bootstrap_at;
            varuna.io.dht_handler.dhtTick(&self.el);
            if (!self.name_resolves and self.engine.ask_bootstrap_at != next) try self.asked.append(a, self.now);
            self.executor.tick();
            try self.answer();
            try self.el.io.advance(std.time.ns_per_ms);
        }
    }

    /// The cache of the resolver, so that nobody is asked for the name.
    fn prepareName(self: *Harness) !void {
        const cache = varuna.io.dns.executorCacheForTest(&self.executor.dns_resolver);
        const real_now = Clock.realClock().now();
        if (self.name_resolves) {
            try cache.putPositiveUntil(a, router_name, addressOf(1), real_now + hour);
        } else {
            try cache.putNegative(a, router_name, .server_failure, .{}, real_now);
        }
    }

    fn addressOf(node: u8) net.Address {
        return .initIp4(.{ 10, 0, 0, node }, 6881);
    }

    /// All belong in one bucket, which has room for 8.
    fn idOf(node: u8) [20]u8 {
        return @splat(node);
    }

    fn answer(self: *Harness) !void {
        for (self.engine.pending.slots) |maybe_query| {
            const query = maybe_query orelse continue;
            const node = @as([4]u8, @bitCast(query.target_addr.in.sa.addr))[3];
            if (query.method == .ping and node == 1 and query.sent_at == self.now) try self.asked.append(a, self.now);
            if (std.mem.findScalar(u8, self.alive, node) == null) continue;
            var nodes: [16 * 26]u8 = undefined;
            for (self.alive, 0..) |other, i| nodes[i * 26 ..][0..26].* = node_id.encodeCompactNode(.{ .id = idOf(other), .address = addressOf(other) });
            var transaction: [2]u8 = undefined;
            std.mem.writeInt(u16, &transaction, query.transaction_id, .big);
            var buf: [1500]u8 = undefined;
            const len = try krpc.encodeGetPeersResponseFull(&buf, &transaction, idOf(node), "token", nodes[0 .. self.alive.len * 26], null, null, null);
            self.engine.handleIncoming(buf[0..len], query.target_addr);
        }
    }

    fn goodNodes(self: *Harness) usize {
        return self.engine.table.goodNodeCount(self.now);
    }
};

test "a daemon that starts without DNS joins the DHT later" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    h.el.udp_ipv6_unreachable = true;
    try h.run(5 * minute);
    try testing.expect(!h.el.udp_ipv6_unreachable);
    // At once, and then after 1, 2 and 4 minutes.
    const at = start + 1;
    try testing.expectEqualSlices(i64, &.{ at, at + 1 * minute, at + 3 * minute }, h.asked.items);
    try h.run(3 * hour);
    const waits = h.asked.items;
    try testing.expectEqual(15 * minute, waits[waits.len - 1] - waits[waits.len - 2]);
    try testing.expectEqual(0, h.engine.table.nodeCount());

    // The name resolves, but the packets are lost.
    h.name_resolves = true;
    h.asked.clearRetainingCapacity();
    try h.run(16 * minute);
    try testing.expect(h.asked.items.len > 0);

    h.alive = &.{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10 };
    try h.run(16 * minute);
    try testing.expectEqual(8, h.goodNodes());

    // It has nodes, so it does not need the router any more.
    h.asked.clearRetainingCapacity();
    try h.run(5 * hour);
    try testing.expectEqual(8, h.goodNodes());
    try testing.expectEqualSlices(i64, &.{}, h.asked.items);
}

test "a daemon that lost all its nodes finds new ones" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    h.name_resolves = true;
    h.alive = &.{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10 };
    try h.run(minute);
    try testing.expectEqual(8, h.goodNodes());

    // A short time without a network is no reason to ask.
    h.asked.clearRetainingCapacity();
    h.alive = &.{};
    try h.run(10 * minute);
    try testing.expectEqualSlices(i64, &.{}, h.asked.items);
    h.alive = &.{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10 };
    try h.run(6 * minute);
    try testing.expectEqual(8, h.goodNodes());

    // A long one is, and none of the old nodes comes back.
    h.alive = &.{};
    try h.run(8 * hour);
    try testing.expect(h.asked.items.len > 30 and h.asked.items.len < 40);
    h.alive = &.{ 1, 21, 22, 23, 24, 25, 26, 27, 28, 29 };
    try h.run(20 * minute);
    try testing.expectEqual(8, h.goodNodes());
}

test "without the DHT, or while it is off, nobody is asked" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    h.name_resolves = true;
    h.engine.enabled = false;
    try h.run(hour);
    h.el.dht_engine = null;
    try h.run(hour);
    try testing.expectEqualSlices(i64, &.{}, h.asked.items);
    try testing.expectEqual(0, h.engine.next_txn_id - 1);
}

test "saved nodes get a minute before the bootstrap nodes are asked" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    h.name_resolves = true;
    var saved: [8]node_id.NodeInfo = undefined;
    for (&saved, 41..) |*node, i| node.* = .{ .id = Harness.idOf(@intCast(i)), .address = Harness.addressOf(@intCast(i)), .last_seen = start - 24 * hour };
    h.engine.loadPersistedNodes(&saved);
    // They are all gone.
    h.alive = &.{ 1, 2, 3 };
    try h.run(50);
    try testing.expectEqualSlices(i64, &.{}, h.asked.items);
    try h.run(5 * minute);
    try testing.expectEqual(1, h.asked.items.len);
    try testing.expectEqual(3, h.goodNodes());
}

test "a clock that is set back does not delay the next attempt" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    try h.run(5 * minute);
    h.asked.clearRetainingCapacity();
    h.now -= 24 * hour;
    try h.run(1);
    try testing.expectEqual(1, h.asked.items.len);
}
