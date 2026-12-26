const proxy_mod = @import("proxy.zig");
const std = @import("std");
const net = @import("net_compat");
const log = @import("logging").scoped(.dht_handler);
const DhtEngine = @import("../dht/dht.zig").DhtEngine;
const EventLoop = @import("event_loop.zig").EventLoop;
const utp_handler = @import("utp_handler.zig");

/// Process a UDP datagram as a DHT/KRPC message.
/// Called from the uTP recv handler when the first byte is 'd' (bencode dict).
pub fn handleDhtRecv(self: anytype, data: []const u8, sender: net.Address) void {
    const engine = self.dht_engine orelse return;
    engine.handleIncoming(data, sender);

    // Immediately drain any outbound packets queued by the DHT engine
    drainDhtSendQueue(self);
}

/// Periodic DHT tick. Called from the event loop's main tick().
pub fn dhtTick(self: anytype) void {
    const engine = self.dht_engine orelse return;
    if (self.source.trouble != null or (self.proxy != null and self.proxy_udp.relay == null)) {
        // The nodes would only seem to be silent. Ask as soon as we can.
        engine.ask_bootstrap_at = 0;
        return;
    }
    const now = self.clock.now();
    engine.tick(now);
    askBootstrapNodes(self, engine, now);

    // Drain outbound packets
    drainDhtSendQueue(self);

    // Collect discovered peers and feed them into the peer pipeline
    drainDhtPeerResults(self);
}

/// Without nodes that answer, find the addresses of the bootstrap nodes. The
/// executor of UDP trackers does that, so the event loop does not wait for DNS.
fn askBootstrapNodes(self: anytype, engine: *DhtEngine, now: i64) void {
    if (self.draining or self.dht_bootstrap_nodes.len == 0 or !engine.needsBootstrapNodes(now)) return;
    log.info("DHT: nobody answers, asking the bootstrap nodes", .{});
    // There may have been no network when it was found unreachable.
    self.udp_ipv6_unreachable = false;
    if (self.proxy != null) {
        for (self.dht_bootstrap_nodes) |node| {
            const target = proxy_mod.Destination.from_host(node.host, node.port) catch continue;
            if (target == .ip) {
                engine.addBootstrapNodes(&.{target.ip});
                continue;
            }
            var buf: [512]u8 = undefined;
            const len = engine.make_proxied_bootstrap_ping(node.port, &buf) catch continue;
            utp_handler.submit_datagram(self, buf[0..len], target) catch |err|
                log.debug("cannot send a proxied bootstrap ping", .{ .host = node.host, .reason = err });
        }
        return;
    }
    const executor = self.udp_tracker_executor orelse return;
    for (self.dht_bootstrap_nodes) |node| {
        var job = @TypeOf(executor.*).Job{
            .context = self,
            .on_complete = bootstrapNodeResolved(@TypeOf(self.*)),
            .kind = .resolve,
            .port = node.port,
        };
        job.setHost(node.host) catch continue;
        _ = executor.submit(job) catch |err| log.warn("cannot resolve DHT bootstrap node", .{ .host = node.host, .reason = err });
    }
}

fn bootstrapNodeResolved(comptime EL: type) EL.UdpTrackerExecutor.CompletionFn {
    return struct {
        fn cb(context: *anyopaque, result: EL.UdpTrackerExecutor.RequestResult) void {
            const self: *EL = @ptrCast(@alignCast(context));
            const engine = self.dht_engine orelse return;
            const address = result.address orelse {
                log.info("DHT: a bootstrap node has no address", .{ .reason = result.err orelse error.DnsResolutionFailed });
                return;
            };
            engine.addBootstrapNodes(&.{address});
        }
    }.cb;
}

/// Drain the DHT engine's outbound send queue and send packets via
/// the shared UDP socket (reusing the uTP send path).
fn drainDhtSendQueue(self: anytype) void {
    const engine = self.dht_engine orelse return;

    const batch = engine.drainSendQueue();
    defer engine.freeSendQueueBatch(batch);

    for (batch) |pkt| {
        // Use the uTP/UDP send path (shared UDP socket)
        utp_handler.utpSendPacket(self, pkt.data[0..pkt.len], pkt.remote);
    }
}

/// Drain DHT peer results and feed discovered peers into the peer
/// connection pipeline.
fn drainDhtPeerResults(self: anytype) void {
    const engine = self.dht_engine orelse return;

    const batch = engine.drainPeerResults();
    defer engine.freePeerResultsBatch(batch);

    for (batch) |result| {
        defer self.allocator.free(result.peers);

        const tid = self.findTorrentIdByInfoHash(&result.info_hash) orelse {
            if (self.magnet_peers) |magnets| magnets.found(magnets.context, result.info_hash, result.peers);
            continue;
        };

        for (result.peers) |peer_addr| {
            // Preserve the DHT lookup target as the outbound handshake hash,
            // so v2 lookups connect to the v2 swarm even for hybrid torrents.
            _ = self.enqueuePeerCandidateWithSwarmHash(peer_addr, tid, result.info_hash, .dht) catch continue;
        }

        log.info("received DHT peers", .{
            .peers = result.peers.len,
            .hash_prefix = std.fmt.bytesToHex(result.info_hash[0..4].*, .lower),
        });
    }
}
