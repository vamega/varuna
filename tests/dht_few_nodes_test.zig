//! The DHT engine in a network that is smaller than one bucket: a private one,
//! or the few nodes that can be reached. The time is simulated.

const std = @import("std");
const varuna = @import("varuna");
const net = @import("net_compat");

const DhtEngine = varuna.dht.DhtEngine;
const krpc = varuna.dht.krpc;
const node_id = varuna.dht.node_id;
const testing = std.testing;

const node_count = 3;

fn addressOf(node: u8) net.Address {
    return .initIp4(.{ 10, 0, 0, node }, 6881);
}

const Seen = struct { find_node: u32 = 0, get_peers: u32 = 0, announces: u32 = 0 };

/// Every node answers at once and knows the others.
fn run(engine: *DhtEngine, seconds: u32, answers: bool, seen: *Seen) !void {
    for (0..seconds * 10) |_| {
        engine.clock.advanceMs(100);
        engine.tick(engine.clock.now());
        const packets = engine.drainSendQueue();
        defer engine.freeSendQueueBatch(packets);
        for (packets) |packet| {
            const query = (try krpc.parse(packet.data[0..packet.len])).query;
            switch (query.method) {
                .find_node => seen.find_node += 1,
                .get_peers => seen.get_peers += 1,
                .announce_peer => seen.announces += 1,
                .ping => {},
            }
            if (!answers) continue;
            var nodes: [node_count * 26]u8 = undefined;
            for (0..node_count) |i| nodes[i * 26 ..][0..26].* = node_id.encodeCompactNode(.{ .id = @splat(@intCast(i + 1)), .address = addressOf(@intCast(i)) });
            const from = @as([4]u8, @bitCast(packet.remote.in.sa.addr))[3];
            var buf: [1500]u8 = undefined;
            const len = try krpc.encodeGetPeersResponseFull(&buf, query.transaction_id, @splat(from + 1), "token", &nodes, null, null, null);
            engine.handleIncoming(buf[0..len], packet.remote);
        }
        const results = engine.drainPeerResults();
        defer engine.freePeerResultsBatch(results);
        for (results) |result| testing.allocator.free(result.peers);
    }
}

test "a DHT with less than eight nodes is searched, and is not asked for more all the time" {
    var random = varuna.runtime.Random.simRandom(1);
    var engine = DhtEngine.init(testing.allocator, &random, node_id.generateRandom(&random));
    defer engine.deinit();
    engine.clock = .simAtSecs(1_000_000);
    engine.requestPeers(@splat(9), null);
    engine.addBootstrapNodes(&.{addressOf(0)});

    var seen = Seen{};
    try run(&engine, 60, true, &seen);
    try testing.expectEqual(node_count, engine.table.nodeCount());
    try testing.expectEqual(node_count, seen.get_peers);
    try testing.expectEqual(node_count, seen.announces);
    try testing.expect(seen.find_node <= 40);

    // It goes on looking for others, with two lookups in a minute.
    seen = .{};
    try run(&engine, 600, true, &seen);
    try testing.expect(seen.find_node >= 20 and seen.find_node <= 100);

    // The same when they are gone.
    seen = .{};
    try run(&engine, 600, false, &seen);
    try testing.expect(seen.find_node <= 100);
}
