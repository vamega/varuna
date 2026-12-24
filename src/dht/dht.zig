const std = @import("std");
const Clock = @import("../runtime/clock.zig").Clock;
const net = @import("net_compat");
const posix = @import("posix_compat");
const log = std.log.scoped(.dht);
const address = @import("../net/address.zig");
const node_id = @import("node_id.zig");
const NodeId = node_id.NodeId;
const NodeInfo = node_id.NodeInfo;
const routing_table = @import("routing_table.zig");
const RoutingTable = routing_table.RoutingTable;
const krpc = @import("krpc.zig");
const token = @import("token.zig");
const TokenManager = token.TokenManager;
const lookup = @import("lookup.zig");
const Lookup = lookup.Lookup;
const bootstrap = @import("bootstrap.zig");
const Random = @import("../runtime/random.zig").Random;

/// Maximum number of concurrent lookups.
const max_lookups: usize = 16;

/// Lookups for torrents that run at once. The others are for the routing table.
const max_searches_running: usize = max_lookups - 2;

/// Packets per second for all torrents together: `get_peers` and
/// `announce_peer`. A search takes about 45, so 1,700 torrents have a turn in an
/// hour: 5,000 take 3 hours, and 50,000 take 30. A node forgets an announce
/// after 30 minutes (BEP 5), so with more than about 800 torrents, peers find
/// each of them on the DHT only some of the time. 50,000 would need 1,250
/// packets per second for that. libtorrent sends even more: it searches for
/// each torrent every 15 minutes. We stay polite, and slow.
const search_packets_per_second: i64 = 20;

/// Shortest time between two searches for a torrent. libtorrent has 15 minutes
/// for all of them.
const search_interval_secs: i64 = 15 * 60;
/// The same for one that has no peers to download from.
const wanting_interval_secs: i64 = 5 * 60;

/// Maximum pending outbound queries.
const max_pending: usize = 256;

/// Maximum queued outbound UDP packets waiting for the event loop.
const max_send_queue: usize = 512;

/// Maximum queued peer-result batches waiting for the event loop.
const max_peer_result_queue: usize = 128;

/// Query timeout in seconds.
const query_timeout_secs: i64 = 15;

/// DHT tick interval (seconds). The event loop calls dhtTick at this rate.
pub const tick_interval_secs: i64 = 5;

/// With fewer nodes than a bucket holds, look for more after this time.
const bootstrap_interval_secs: i64 = 60;

/// Even without torrents each bucket is refreshed every 15 minutes. If nobody
/// has answered for longer than that, the nodes that we know are of no use.
const silence_secs: i64 = 20 * 60;

/// Between two attempts to reach the bootstrap nodes. It doubles each time.
const first_bootstrap_retry_secs: i64 = 60;
const last_bootstrap_retry_secs: i64 = 15 * 60;

/// Announce refresh interval (seconds).
const announce_refresh_secs: i64 = 30 * 60;

/// Node save interval (seconds).
const save_interval_secs: i64 = 30 * 60;

/// Pending outbound query (awaiting response).
const PendingQuery = struct {
    transaction_id: u16,
    target_id: NodeId, // node we queried
    target_addr: net.Address,
    sent_at: i64,
    lookup_idx: ?usize = null, // index into active_lookups
    /// What that lookup is for. Its slot may have another one by now.
    lookup_target: NodeId = @splat(0),
    method: krpc.Method,
};

/// A torrent, or one swarm of a hybrid one, that is searched again and again.
const Search = struct {
    hash: [20]u8,
    wants_peers: bool = false,
    /// In this run of the daemon.
    was_searched: bool = false,
    queue: Queue = undefined,
    node: Turns.Node = undefined,

    /// The order in which the torrents of a queue have their turn.
    const Turns = std.Treap(Turn, Turn.compare);

    const Turn = struct {
        /// When the last search began, or when it was asked for if it is new.
        /// Wall-clock seconds, because it outlives the daemon.
        waiting_since: i64,
        /// First come, first served within a second.
        number: u64,

        fn compare(a: Turn, b: Turn) std.math.Order {
            return std.math.order(a.waiting_since, b.waiting_since).differ() orelse std.math.order(a.number, b.number);
        }
    };

    fn waitingSince(self: *const Search) i64 {
        return self.node.key.waiting_since;
    }

    const Queue = enum {
        /// Not searched yet, or asked for again.
        new,
        /// Wanted peers at its last search.
        wanting,
        rest,

        fn interval(self: Queue) i64 {
            return switch (self) {
                .new => 0,
                .wanting => wanting_interval_secs,
                .rest => search_interval_secs,
            };
        }
    };
};

/// An outbound packet queued for sending via io_uring.
pub const OutboundPacket = struct {
    data: [1500]u8 = undefined,
    len: usize = 0,
    remote: net.Address,
};

/// Peer-store for `announce_peer` per BEP 5 §"Peers".
///
/// Acts as a tiny ephemeral peer tracker: peers tell us "I have this
/// info-hash on this port" via `announce_peer`, and later `get_peers`
/// queries return the list back in `values` / `values6`. Without this,
/// our DHT would lie ("yes, I'll remember") but never serve any
/// announced peer back — every `get_peers` would fall through to
/// closest-nodes only.
///
/// Per BEP 5 the peer is reachable for ~30 minutes; the announcer is
/// expected to refresh every ~30 minutes, so any unrefreshed entry is
/// safely evicted at TTL. Per-info-hash capacity is bounded to defend
/// against memory exhaustion from a single hash flooded with announces;
/// at-cap eviction is FIFO (oldest entry replaced first).
const PeerStore = struct {
    /// BEP 5 default expiry. Sender re-announces every ~30 minutes.
    pub const ttl_secs: i64 = 30 * 60;
    /// Bounded per-info-hash capacity. libtorrent and rakshasa cap
    /// somewhere between 30 and 100; we use 100 as a defensive ceiling
    /// so a single hash cannot dominate memory.
    pub const max_peers_per_hash: usize = 100;

    const Entry = struct {
        address: net.Address,
        expires_at: i64,
    };

    const PeerList = std.ArrayListUnmanaged(Entry);

    map: std.AutoHashMap([20]u8, PeerList),

    pub fn init(allocator: std.mem.Allocator) PeerStore {
        return .{ .map = std.AutoHashMap([20]u8, PeerList).init(allocator) };
    }

    pub fn deinit(self: *PeerStore, allocator: std.mem.Allocator) void {
        var it = self.map.valueIterator();
        while (it.next()) |list| list.deinit(allocator);
        self.map.deinit();
    }

    /// Record an announce for `info_hash` from `peer_addr`.
    ///
    /// If `peer_addr` is already in the list for this hash, refresh its
    /// expiry. Otherwise append. When the list is at capacity, evict
    /// the oldest entry (FIFO) and replace with the new one.
    ///
    /// The `peer_addr` parameter is named to avoid shadowing the
    /// outer-module `const address = @import("../net/address.zig")`.
    pub fn announce(
        self: *PeerStore,
        allocator: std.mem.Allocator,
        info_hash: [20]u8,
        peer_addr: net.Address,
        now: i64,
    ) void {
        const gop = self.map.getOrPut(info_hash) catch return;
        if (!gop.found_existing) {
            gop.value_ptr.* = .empty;
        }
        var list = gop.value_ptr;

        // Refresh existing entry: same family, same address.
        for (list.items) |*e| {
            if (addressesEqual(e.address, peer_addr)) {
                e.expires_at = now + ttl_secs;
                return;
            }
        }

        // New entry. FIFO eviction at capacity.
        if (list.items.len >= max_peers_per_hash) {
            // Drop the oldest entry; later items shift down. ArrayList
            // does not expose a dedicated "pop_front" primitive, so we
            // do it explicitly. The list is bounded to <=100, so
            // O(n) shift is fine.
            const tail = list.items[1..];
            std.mem.copyForwards(Entry, list.items[0 .. list.items.len - 1], tail);
            list.items.len -= 1;
        }
        list.append(allocator, .{
            .address = peer_addr,
            .expires_at = now + ttl_secs,
        }) catch return;
    }

    /// Pack non-expired peers for `info_hash` into the caller-supplied
    /// IPv4 and IPv6 buffers and return the populated counts.
    /// Capped at the buffer lengths.
    pub fn encodeValues(
        self: *PeerStore,
        info_hash: [20]u8,
        v4_buf: *[max_peers_per_hash][6]u8,
        v6_buf: *[max_peers_per_hash][18]u8,
        now: i64,
    ) struct { v4: usize, v6: usize } {
        const list = self.map.getPtr(info_hash) orelse return .{ .v4 = 0, .v6 = 0 };
        var v4: usize = 0;
        var v6: usize = 0;
        for (list.items) |e| {
            if (e.expires_at <= now) continue;
            switch (e.address.any.family) {
                posix.AF.INET => {
                    if (v4 >= v4_buf.len) continue;
                    const addr_bytes: [4]u8 = @bitCast(e.address.in.sa.addr);
                    @memcpy(v4_buf[v4][0..4], &addr_bytes);
                    std.mem.writeInt(u16, v4_buf[v4][4..6], e.address.getPort(), .big);
                    v4 += 1;
                },
                posix.AF.INET6 => {
                    if (v6 >= v6_buf.len) continue;
                    @memcpy(v6_buf[v6][0..16], &e.address.in6.sa.addr);
                    std.mem.writeInt(u16, v6_buf[v6][16..18], e.address.getPort(), .big);
                    v6 += 1;
                },
                else => continue,
            }
        }
        return .{ .v4 = v4, .v6 = v6 };
    }

    /// Drop expired entries everywhere. Empty per-hash lists are
    /// removed entirely so memory does not accumulate after a churn
    /// of one-shot announces.
    pub fn sweep(self: *PeerStore, allocator: std.mem.Allocator, now: i64) void {
        // Two-pass: first prune expired entries from each list (in
        // place, swap-remove), then collect-and-remove now-empty lists.
        // Iterators don't allow deletion during traversal, so we pre-
        // collect keys to remove.
        var stale_keys: [16][20]u8 = undefined;
        var stale_count: usize = 0;

        var it = self.map.iterator();
        while (it.next()) |kv| {
            var list = kv.value_ptr;
            var i: usize = 0;
            while (i < list.items.len) {
                if (list.items[i].expires_at <= now) {
                    _ = list.swapRemove(i);
                } else {
                    i += 1;
                }
            }
            if (list.items.len == 0) {
                if (stale_count < stale_keys.len) {
                    stale_keys[stale_count] = kv.key_ptr.*;
                    stale_count += 1;
                }
                // If the prune batch is full this iteration, the
                // remaining empty lists get reaped on the next sweep —
                // not a leak, just deferred work.
            }
        }
        for (stale_keys[0..stale_count]) |k| {
            if (self.map.fetchRemove(k)) |kv| {
                var list = kv.value;
                list.deinit(allocator);
            }
        }
    }

    /// Number of unique info-hashes currently tracked (for tests).
    pub fn hashCount(self: *const PeerStore) usize {
        return self.map.count();
    }

    /// Number of peers stored for an info-hash (for tests).
    pub fn peerCount(self: *PeerStore, info_hash: [20]u8) usize {
        const list = self.map.getPtr(info_hash) orelse return 0;
        return list.items.len;
    }
};

/// Compare two `net.Address` values for equality of the on-wire
/// peer identity (family + IP + port). Mirrors `address.addressEql`'s
/// shape but is restricted to v4/v6 and includes the port.
fn addressesEqual(a: net.Address, b: net.Address) bool {
    if (a.any.family != b.any.family) return false;
    if (a.getPort() != b.getPort()) return false;
    return switch (a.any.family) {
        posix.AF.INET => a.in.sa.addr == b.in.sa.addr,
        posix.AF.INET6 => std.mem.eql(u8, &a.in6.sa.addr, &b.in6.sa.addr),
        else => false,
    };
}

/// DHT engine (BEP 5). Manages the routing table, processes incoming
/// KRPC messages, drives iterative lookups, and produces outbound packets
/// for the event loop to send via io_uring SENDMSG.
pub const DhtEngine = struct {
    allocator: std.mem.Allocator,
    /// Daemon-wide CSPRNG. Borrowed (not owned) — typically points
    /// into the shared `EventLoop.random`. Used for node-ID
    /// generation (bucket refresh, lookup target seeding) and token
    /// rotation. Same source for production and sim.
    random: *Random,
    /// Tests set a simulated one, and give its time to `tick`.
    clock: Clock = .real,
    own_id: NodeId,
    table: RoutingTable,
    tokens: TokenManager,
    next_txn_id: u16 = 1,
    pending: [max_pending]?PendingQuery = @as([max_pending]?PendingQuery, @splat(null)),
    active_lookups: [max_lookups]?*Lookup = @as([max_lookups]?*Lookup, @splat(null)),
    /// Outbound packet queue. The event loop drains this via dhtDrainSendQueue.
    send_queue: std.ArrayList(OutboundPacket),
    /// Peer results from completed get_peers lookups.
    /// The event loop picks these up and feeds them into the peer pipeline.
    peer_results: std.ArrayList(PeerResult),
    /// Peers announced to us via `announce_peer` (BEP 5). Returned in
    /// `values` / `values6` of subsequent `get_peers` responses.
    peer_store: PeerStore,
    /// Listen port for announce_peer (the daemon's peer listen port).
    listen_port: u16 = 6881,
    /// Bootstrapping state. `bootstrapped` when a bootstrap has found K nodes,
    /// or has ended with fewer because there are no more.
    bootstrapped: bool = false,
    bootstrap_pending: bool = false,
    /// When the last bootstrap began, and how many nodes we knew then.
    last_bootstrap: i64 = 0,
    nodes_at_bootstrap: usize = 0,
    /// When a node last answered us.
    last_answer: ?i64 = null,
    /// When to ask the bootstrap nodes, if nobody has answered until then.
    ask_bootstrap_at: i64 = 0,
    bootstrap_retry_secs: i64 = first_bootstrap_retry_secs,
    /// All torrents that are searched. Each is also in one queue.
    searches: std.AutoHashMapUnmanaged([20]u8, *Search) = .empty,
    queues: std.EnumArray(Search.Queue, Search.Turns) = .initFill(.{}),
    turns_given: u64 = 0,
    /// New torrents take only every second turn when others wait longer.
    last_turn_was_new: bool = false,
    /// Packets that searches may still send. See `search_packets_per_second`.
    packets_left: i64 = 0,
    packets_left_time: i64 = 0,
    /// Timing.
    last_refresh_check: i64 = 0,
    last_save_time: i64 = 0,
    /// Whether DHT is enabled (disabled for private-only sessions).
    enabled: bool = true,

    pub const PeerResult = struct {
        info_hash: [20]u8,
        peers: []net.Address,
    };

    pub const Diagnostics = struct {
        enabled: bool,
        bootstrapped: bool,
        bootstrap_pending: bool,
        node_count: usize,
        registered_searches: usize,
        registered_searches_done: usize,
        active_lookups: usize,
        pending_queries: usize,
        send_queue_len: usize,
        peer_result_queue_len: usize,
        search_registered: bool = false,
        search_done: bool = false,
        active_lookup_for_hash: bool = false,
    };

    pub fn diagnostics(self: *const DhtEngine, hash: ?[20]u8) Diagnostics {
        var done_count: usize = 0;
        var search_registered = false;
        var search_done = false;
        var searches = self.searches.valueIterator();
        while (searches.next()) |search| {
            if (search.*.was_searched) done_count += 1;
        }
        if (hash) |h| if (self.searches.get(h)) |search| {
            search_registered = true;
            search_done = search.was_searched;
        };

        var active_count: usize = 0;
        var active_lookup_for_hash = false;
        for (self.active_lookups) |maybe_lookup| {
            if (maybe_lookup) |lk| {
                active_count += 1;
                if (hash) |h| {
                    if (std.mem.eql(u8, &lk.target, &h)) {
                        active_lookup_for_hash = true;
                    }
                }
            }
        }

        var pending_count: usize = 0;
        for (self.pending) |pending| {
            if (pending != null) pending_count += 1;
        }

        return .{
            .enabled = self.enabled,
            .bootstrapped = self.bootstrapped,
            .bootstrap_pending = self.bootstrap_pending,
            .node_count = self.table.nodeCount(),
            .registered_searches = self.searches.count(),
            .registered_searches_done = done_count,
            .active_lookups = active_count,
            .pending_queries = pending_count,
            .send_queue_len = self.send_queue.items.len,
            .peer_result_queue_len = self.peer_results.items.len,
            .search_registered = search_registered,
            .search_done = search_done,
            .active_lookup_for_hash = active_lookup_for_hash,
        };
    }

    /// Export all nodes from the routing table for persistence.
    /// Caller owns the returned slice.
    pub fn exportNodes(self: *const DhtEngine, allocator: std.mem.Allocator) ![]NodeInfo {
        var nodes = std.ArrayList(NodeInfo).empty;
        errdefer nodes.deinit(allocator);
        for (&self.table.buckets) |*bucket| {
            for (bucket.getNodes()) |node| {
                try nodes.append(allocator, node);
            }
        }
        return nodes.toOwnedSlice(allocator);
    }

    /// Seed the routing table from previously persisted nodes.
    pub fn loadPersistedNodes(self: *DhtEngine, nodes: []const NodeInfo) void {
        for (nodes) |node| {
            _ = self.table.addNode(node, node.last_seen);
        }
        // If we loaded enough nodes, skip the slow bootstrap process
        if (self.table.nodeCount() >= 8) {
            self.bootstrapped = true;
            // They may all be gone, but give them the time to answer.
            self.ask_bootstrap_at = self.clock.now() + first_bootstrap_retry_secs;
        }
    }

    pub fn init(allocator: std.mem.Allocator, random: *Random, own_id: NodeId) DhtEngine {
        return .{
            .allocator = allocator,
            .random = random,
            .own_id = own_id,
            .table = RoutingTable.init(own_id),
            .tokens = TokenManager.init(random),
            .send_queue = std.ArrayList(OutboundPacket).empty,
            .peer_results = std.ArrayList(PeerResult).empty,
            .peer_store = PeerStore.init(allocator),
        };
    }

    /// Heap-allocate and initialize a DhtEngine without placing a large
    /// (~1 MB) struct value on the caller's stack. DhtEngine contains:
    ///   - RoutingTable: 160 KBuckets × 8 NodeInfos = ~183 KB
    ///   - pending[256]?PendingQuery = ~39 KB
    ///   - historical active_lookups[16]?Lookup payloads were ~688 KB
    /// Assigning these as struct literals would create large stack temporaries.
    /// Instead we initialize each field individually via pointer dereference,
    /// and use explicit loops for the large arrays so Zig writes directly
    /// into the heap allocation.
    pub fn create(allocator: std.mem.Allocator, random: *Random, own_id: NodeId) !*DhtEngine {
        const self = try allocator.create(DhtEngine);
        self.allocator = allocator;
        self.random = random;
        self.clock = .real;
        self.own_id = own_id;
        // Initialize the routing table in place (160 KBuckets).
        self.table.own_id = own_id;
        for (&self.table.buckets) |*b| {
            b.count = 0;
            b.last_changed = 0;
            // nodes[] intentionally left undefined (count=0, so never read).
        }
        self.tokens = TokenManager.init(random);
        self.next_txn_id = 1;
        // Initialize nullable arrays via explicit loops to avoid ~38 KB / ~688 KB
        // stack temporaries that would arise from array-literal assignment.
        for (&self.pending) |*p| p.* = null;
        for (&self.active_lookups) |*l| l.* = null;
        self.send_queue = std.ArrayList(OutboundPacket).empty;
        self.peer_results = std.ArrayList(PeerResult).empty;
        self.peer_store = PeerStore.init(allocator);
        self.listen_port = 6881;
        self.bootstrapped = false;
        self.bootstrap_pending = false;
        self.last_bootstrap = 0;
        self.nodes_at_bootstrap = 0;
        self.last_answer = null;
        self.ask_bootstrap_at = 0;
        self.bootstrap_retry_secs = first_bootstrap_retry_secs;
        self.searches = .empty;
        self.queues = .initFill(.{});
        self.turns_given = 0;
        self.last_turn_was_new = false;
        self.packets_left = 0;
        self.packets_left_time = 0;
        self.last_refresh_check = 0;
        self.last_save_time = 0;
        self.enabled = true;
        return self;
    }

    pub fn deinit(self: *DhtEngine) void {
        for (&self.active_lookups) |*slot| {
            if (slot.*) |lk| {
                self.allocator.destroy(lk);
                slot.* = null;
            }
        }
        for (self.peer_results.items) |result| {
            self.allocator.free(result.peers);
        }
        self.peer_results.deinit(self.allocator);
        self.send_queue.deinit(self.allocator);
        var searches = self.searches.valueIterator();
        while (searches.next()) |search| self.allocator.destroy(search.*);
        self.searches.deinit(self.allocator);
        self.peer_store.deinit(self.allocator);
    }

    /// Process an incoming UDP datagram that starts with 'd' (KRPC).
    /// Called from the event loop's UDP recv handler.
    pub fn handleIncoming(self: *DhtEngine, data: []const u8, sender: net.Address) void {
        if (!self.enabled) return;
        if (data.len < 2 or data[0] != 'd') return;

        const msg = krpc.parse(data) catch {
            log.debug("malformed KRPC from {f}", .{sender});
            return;
        };

        switch (msg) {
            .query => |q| self.handleQuery(q, sender),
            .response => |r| self.handleResponse(r, sender),
            .@"error" => |e| self.handleError(e, sender),
        }
    }

    /// Periodic tick. Called every ~5 seconds from the event loop.
    pub fn tick(self: *DhtEngine, now: i64) void {
        if (!self.enabled) return;

        // Rotate token secrets
        self.tokens.maybeRotate(self.random, now);

        // Sweep expired peer-store entries so memory stays bounded
        // even when no `get_peers` query triggers the lazy sweep.
        self.peer_store.sweep(self.allocator, now);

        // Check for query timeouts
        self.checkTimeouts(now);

        self.refillPackets(now);

        // Drive active lookups forward
        self.driveLookups(now);

        // A bootstrap ends with its lookups. If it found few nodes, there may be
        // no more, as in a private DHT. They are searched as they are.
        if (self.bootstrap_pending) {
            const has_active = for (self.active_lookups) |lk| {
                if (lk != null) break true;
            } else false;
            if (!has_active) {
                self.bootstrap_pending = false;
                self.bootstrapped = self.table.nodeCount() > 0;
            }
        }
        if (!self.bootstrap_pending) {
            const known = self.table.usableNodeCount();
            self.nodes_at_bootstrap = @min(self.nodes_at_bootstrap, known);
            if (known >= routing_table.K) {
                self.bootstrapped = true;
            } else if (known > self.nodes_at_bootstrap or @abs(now - self.last_bootstrap) >= bootstrap_interval_secs) {
                self.startBootstrap(now);
            }
        }

        // Bucket refresh
        if (now - self.last_refresh_check >= tick_interval_secs) {
            self.last_refresh_check = now;
            if (self.table.needsRefresh(now)) |bucket_idx| {
                self.refreshBucket(bucket_idx, now);
            }
        }

        if (self.bootstrapped) self.startSearches(now);
    }

    fn refillPackets(self: *DhtEngine, now: i64) void {
        // The clock may go back.
        const elapsed = std.math.clamp(now -| self.packets_left_time, 0, 2);
        self.packets_left_time = now;
        self.packets_left = @min(self.packets_left + elapsed * search_packets_per_second, 2 * search_packets_per_second);
    }

    fn startSearches(self: *DhtEngine, now: i64) void {
        var running: usize = 0;
        for (self.active_lookups) |maybe_lookup| {
            const lk = maybe_lookup orelse continue;
            if (lk.kind == .get_peers) running += 1;
        }
        while (running < max_searches_running and self.packets_left >= lookup.alpha) : (running += 1) {
            const search = self.nextSearch(now) orelse return;
            self.getPeers(search.hash) catch |err| {
                log.debug("getPeers for {x} failed: {s}", .{ search.hash[0..4].*, @errorName(err) });
                return;
            };
            self.last_turn_was_new = search.queue == .new;
            search.was_searched = true;
            self.enqueue(search, if (search.wants_peers) .wanting else .rest, now);
        }
    }

    /// Whose turn it is, if anyone may be searched now.
    fn nextSearch(self: *DhtEngine, now: i64) ?*Search {
        const waiting = self.longestWaiting(now);
        const new = self.firstOf(.new) orelse return waiting;
        // Those that began to wait first are not kept waiting by new ones. When
        // many are added at once, this lets each have its first turn before the
        // second one of anybody.
        if (waiting) |search| {
            if (self.last_turn_was_new and search.waitingSince() < new.waitingSince()) return search;
        }
        return new;
    }

    /// One that wants peers waits a third as long as the others. Each waits
    /// longer when there are many, but nobody is passed over for good.
    fn longestWaiting(self: *DhtEngine, now: i64) ?*Search {
        var best: ?*Search = null;
        var longest: i64 = 0;
        for ([_]Search.Queue{ .wanting, .rest }) |queue| {
            const search = self.firstOf(queue) orelse continue;
            const waited = now - search.waitingSince();
            // Do not wait for a clock that was set back.
            if (waited >= 0 and waited < queue.interval()) continue;
            const weighted = @max(waited, 0) * @divExact(search_interval_secs, queue.interval());
            if (best != null and weighted <= longest) continue;
            best = search;
            longest = weighted;
        }
        return best;
    }

    fn firstOf(self: *DhtEngine, queue: Search.Queue) ?*Search {
        const node = self.queues.getPtr(queue).getMin() orelse return null;
        return @fieldParentPtr("node", node);
    }

    /// Move a search to another place in the order.
    fn enqueue(self: *DhtEngine, search: *Search, queue: Search.Queue, waiting_since: i64) void {
        self.leaveQueue(search);
        self.joinQueue(search, queue, waiting_since);
    }

    fn joinQueue(self: *DhtEngine, search: *Search, queue: Search.Queue, waiting_since: i64) void {
        self.turns_given += 1;
        search.queue = queue;
        var place = self.queues.getPtr(queue).getEntryFor(.{ .waiting_since = waiting_since, .number = self.turns_given });
        place.set(&search.node);
    }

    fn leaveQueue(self: *DhtEngine, search: *Search) void {
        var place = self.queues.getPtr(search.queue).getEntryForExisting(&search.node);
        place.set(null);
    }

    /// Search for the peers of a torrent, and announce us to them, from now on
    /// until `cancelPeers`. All torrents take turns. Works before the engine is
    /// bootstrapped too.
    ///
    /// BEP 52: for hybrid torrents, pass the v2 info_hash truncated to its
    /// first 20 bytes as `info_hash_v2_truncated`. Both hashes are
    /// registered as independent searches so that v1-only and v2-only
    /// peers both find us via the DHT. Pure-v1 callers pass `null`.
    pub fn requestPeers(
        self: *DhtEngine,
        info_hash: [20]u8,
        info_hash_v2_truncated: ?[20]u8,
    ) void {
        self.registerSearch(info_hash);
        if (info_hash_v2_truncated) |v2| self.registerSearch(v2);
    }

    /// As `requestPeers`, for a torrent that the last run of the daemon had too.
    /// It keeps its place among the others, so that they all have a turn even if
    /// the daemon restarts often. `searched_on` is what `searchedOn` gave, or 0.
    pub fn continuePeers(self: *DhtEngine, info_hash: [20]u8, info_hash_v2_truncated: ?[20]u8, searched_on: i64) void {
        // The clock may have been wrong then. Whoever waits for the time to come
        // would starve, so it counts as never searched.
        const waiting_since = if (searched_on < 0 or searched_on > self.clock.now()) 0 else searched_on;
        for ([_]?[20]u8{ info_hash, info_hash_v2_truncated }) |maybe_hash| {
            const hash = maybe_hash orelse continue;
            self.addSearch(hash, .rest, waiting_since) catch |err| logNoSearch(hash, err);
        }
    }

    /// When this run last searched for a torrent, or null if it did not yet. For
    /// a hybrid it is the earlier time of the two swarms.
    pub fn searchedOn(self: *const DhtEngine, info_hash: [20]u8, info_hash_v2_truncated: ?[20]u8) ?i64 {
        var earliest: i64 = std.math.maxInt(i64);
        for ([_]?[20]u8{ info_hash, info_hash_v2_truncated }) |hash| {
            const search = self.searches.get(hash orelse continue) orelse return null;
            if (!search.was_searched) return null;
            earliest = @min(earliest, search.waitingSince());
        }
        return earliest;
    }

    /// Search for a torrent again as soon as for a new one, unless its search in
    /// this run is still to come. Used when a torrent is integrated into the
    /// event loop after the initial get_peers results were dropped (torrent
    /// wasn't registered yet).
    ///
    /// BEP 52: pass the truncated v2 hash for hybrid torrents so both
    /// hashes are requeried. See `requestPeers` for the v2 truncation rule.
    pub fn forceRequery(
        self: *DhtEngine,
        info_hash: [20]u8,
        info_hash_v2_truncated: ?[20]u8,
    ) void {
        self.requerySearch(info_hash);
        if (info_hash_v2_truncated) |v2| self.requerySearch(v2);
    }

    /// Whether this torrent downloads and has nobody to download from. Then its
    /// turn comes sooner.
    pub fn setWantsPeers(self: *DhtEngine, info_hash: [20]u8, info_hash_v2_truncated: ?[20]u8, wants_peers: bool) void {
        for ([_]?[20]u8{ info_hash, info_hash_v2_truncated }) |hash| {
            const search = self.searches.get(hash orelse continue) orelse continue;
            search.wants_peers = wants_peers;
            // Otherwise its next search moves it.
            if (wants_peers and search.queue == .rest) self.enqueue(search, .wanting, search.waitingSince());
        }
    }

    /// Forget the searches of `requestPeers`, and stop the lookups that run for
    /// them. A lookup also announces us, so a torrent that stops needs this.
    pub fn cancelPeers(self: *DhtEngine, info_hash: [20]u8, info_hash_v2_truncated: ?[20]u8) void {
        self.cancelSearch(info_hash);
        if (info_hash_v2_truncated) |v2| self.cancelSearch(v2);
    }

    fn cancelSearch(self: *DhtEngine, hash: [20]u8) void {
        if (self.searches.fetchRemove(hash)) |entry| {
            self.leaveQueue(entry.value);
            self.allocator.destroy(entry.value);
        }
        for (&self.active_lookups) |*slot| {
            const lk = slot.* orelse continue;
            if (lk.kind != .get_peers or !std.mem.eql(u8, &lk.target, &hash)) continue;
            self.allocator.destroy(lk);
            slot.* = null;
        }
    }

    fn registerSearch(self: *DhtEngine, hash: [20]u8) void {
        self.addSearch(hash, .new, self.clock.now()) catch |err| logNoSearch(hash, err);
    }

    fn logNoSearch(hash: [20]u8, err: anyerror) void {
        log.warn("cannot search for {x}: {s}", .{ hash[0..4].*, @errorName(err) });
    }

    fn addSearch(self: *DhtEngine, hash: [20]u8, queue: Search.Queue, waiting_since: i64) !void {
        const entry = try self.searches.getOrPut(self.allocator, hash);
        if (entry.found_existing) return;
        errdefer _ = self.searches.remove(hash);
        const search = try self.allocator.create(Search);
        search.* = .{ .hash = hash };
        entry.value_ptr.* = search;
        self.joinQueue(search, queue, waiting_since);
    }

    fn requerySearch(self: *DhtEngine, hash: [20]u8) void {
        const search = self.searches.get(hash) orelse return self.registerSearch(hash);
        if (!search.was_searched) return;
        search.was_searched = false;
        self.enqueue(search, .new, self.clock.now());
    }

    /// Start a get_peers lookup for a torrent info-hash.
    /// Discovered peers will appear in peer_results.
    pub fn getPeers(self: *DhtEngine, info_hash: [20]u8) !void {
        if (!self.enabled) return error.DhtDisabled;

        // Skip if a lookup for this hash is already active
        for (0..max_lookups) |i| {
            if (self.active_lookups[i]) |lk| {
                if (std.mem.eql(u8, &lk.target, &info_hash)) return;
            }
        }

        // Find a free lookup slot
        const idx = for (0..max_lookups) |i| {
            if (self.active_lookups[i] == null) break i;
        } else return error.TooManyLookups;

        const lk = try self.createSeededLookup(info_hash, .get_peers);
        errdefer self.allocator.destroy(lk);
        if (lk.candidate_count == 0) return error.NoNodes;
        self.active_lookups[idx] = lk;
        self.sendLookupQueries(idx);
    }

    /// Announce soon that we have a torrent on this port. A search does it when
    /// it ends, because an announce needs the tokens that the nodes give.
    /// Both hashes of a hybrid torrent are announced: see `requestPeers`.
    pub fn announcePeer(self: *DhtEngine, info_hash: [20]u8, info_hash_v2_truncated: ?[20]u8, port: u16) void {
        self.listen_port = port;
        self.forceRequery(info_hash, info_hash_v2_truncated);
    }

    /// Drain the outbound send queue. Returns packets for the event loop to send.
    pub fn drainSendQueue(self: *DhtEngine) []OutboundPacket {
        const items = self.send_queue.items;
        if (items.len == 0) return &.{};
        // Move items out
        const result = self.allocator.alloc(OutboundPacket, items.len) catch return &.{};
        @memcpy(result, items);
        self.send_queue.clearRetainingCapacity();
        return result;
    }

    pub fn freeSendQueueBatch(self: *DhtEngine, batch: []OutboundPacket) void {
        if (batch.len == 0) return;
        self.allocator.free(batch);
    }

    /// Drain peer results. Returns discovered peers for the event loop.
    pub fn drainPeerResults(self: *DhtEngine) []PeerResult {
        const items = self.peer_results.items;
        if (items.len == 0) return &.{};
        const result = self.allocator.alloc(PeerResult, items.len) catch return &.{};
        @memcpy(result, items);
        self.peer_results.clearRetainingCapacity();
        return result;
    }

    pub fn freePeerResultsBatch(self: *DhtEngine, batch: []PeerResult) void {
        if (batch.len == 0) return;
        self.allocator.free(batch);
    }

    /// Number of nodes in the routing table.
    pub fn nodeCount(self: *const DhtEngine) usize {
        return self.table.nodeCount();
    }

    /// Number of hashes that are searched again and again.
    pub fn registeredSearchCount(self: *const DhtEngine) usize {
        return self.searches.count();
    }

    // ── Query handling ──────────────────────────────────

    fn handleQuery(self: *DhtEngine, q: krpc.Query, sender: net.Address) void {
        const now = self.clock.now();

        // Add the querying node to our routing table
        _ = self.table.addNode(.{
            .id = q.sender_id,
            .address = sender,
            .ever_responded = false, // they queried us, not responded
        }, now);

        switch (q.method) {
            .ping => self.respondPing(q.transaction_id, sender),
            .find_node => self.respondFindNode(q, sender),
            .get_peers => self.respondGetPeers(q, sender),
            .announce_peer => self.respondAnnouncePeer(q, sender),
        }
    }

    fn respondPing(self: *DhtEngine, txn_id: []const u8, sender: net.Address) void {
        var buf: [512]u8 = undefined;
        const len = krpc.encodePingResponse(&buf, txn_id, self.own_id) catch return;
        self.queueSend(buf[0..len], sender);
    }

    fn respondFindNode(self: *DhtEngine, q: krpc.Query, sender: net.Address) void {
        const target = q.target orelse return;

        var closest_buf: [routing_table.K]NodeInfo = undefined;
        const count = self.table.findClosest(target, routing_table.K, &closest_buf);

        // Split closest nodes by address family. Per BEP 32 a dual-stack
        // DHT echoes IPv4 nodes in `nodes` (26 bytes each: 20-byte id +
        // 4-byte addr + 2-byte port) and IPv6 nodes in `nodes6` (38
        // bytes each: 20 + 16 + 2). Either field is omitted when empty.
        var nodes_buf: [routing_table.K * 26]u8 = undefined;
        var nodes_len: usize = 0;
        var nodes6_buf: [routing_table.K * 38]u8 = undefined;
        var nodes6_len: usize = 0;
        for (0..count) |i| {
            switch (closest_buf[i].address.any.family) {
                posix.AF.INET => {
                    const compact = node_id.encodeCompactNode(closest_buf[i]);
                    @memcpy(nodes_buf[nodes_len..][0..26], &compact);
                    nodes_len += 26;
                },
                posix.AF.INET6 => {
                    const compact = node_id.encodeCompactNode6(closest_buf[i]);
                    @memcpy(nodes6_buf[nodes6_len..][0..38], &compact);
                    nodes6_len += 38;
                },
                else => continue,
            }
        }

        var buf: [1500]u8 = undefined;
        const len = krpc.encodeFindNodeResponseDual(
            &buf,
            q.transaction_id,
            self.own_id,
            if (nodes_len > 0) nodes_buf[0..nodes_len] else null,
            if (nodes6_len > 0) nodes6_buf[0..nodes6_len] else null,
        ) catch return;
        self.queueSend(buf[0..len], sender);
    }

    fn respondGetPeers(self: *DhtEngine, q: krpc.Query, sender: net.Address) void {
        const info_hash = q.target orelse return;

        // Generate token for this querier
        const ip_bytes = addressTokenBytes(sender);
        const peer_token = self.tokens.generateToken(ip_bytes.slice());

        // Per BEP 5 the response carries either `values` (announced peers
        // we know about) or a fallback list of closest nodes — and BEP 32
        // splits the latter into `nodes` (IPv4) and `nodes6` (IPv6). Look
        // up announced peers in our peer-store and emit them in the
        // appropriate `values` / `values6` fields, then always include
        // the closest known nodes so well-behaved clients can continue
        // iterating if they want more breadth.
        const now = self.clock.now();
        // Sweep expired peers lazily on each lookup so the announce table
        // does not accumulate entries past their BEP 5 TTL.
        self.peer_store.sweep(self.allocator, now);

        var values_v4_buf: [PeerStore.max_peers_per_hash][6]u8 = undefined;
        var values_v6_buf: [PeerStore.max_peers_per_hash][18]u8 = undefined;
        const values_counts = self.peer_store.encodeValues(
            info_hash,
            &values_v4_buf,
            &values_v6_buf,
            now,
        );

        var closest_buf: [routing_table.K]NodeInfo = undefined;
        const count = self.table.findClosest(info_hash, routing_table.K, &closest_buf);

        var nodes_buf: [routing_table.K * 26]u8 = undefined;
        var nodes_len: usize = 0;
        var nodes6_buf: [routing_table.K * 38]u8 = undefined;
        var nodes6_len: usize = 0;
        for (0..count) |i| {
            switch (closest_buf[i].address.any.family) {
                posix.AF.INET => {
                    const compact = node_id.encodeCompactNode(closest_buf[i]);
                    @memcpy(nodes_buf[nodes_len..][0..26], &compact);
                    nodes_len += 26;
                },
                posix.AF.INET6 => {
                    const compact = node_id.encodeCompactNode6(closest_buf[i]);
                    @memcpy(nodes6_buf[nodes6_len..][0..38], &compact);
                    nodes6_len += 38;
                },
                else => continue,
            }
        }

        var buf: [1500]u8 = undefined;
        const len = krpc.encodeGetPeersResponseFull(
            &buf,
            q.transaction_id,
            self.own_id,
            &peer_token,
            if (nodes_len > 0) nodes_buf[0..nodes_len] else null,
            if (nodes6_len > 0) nodes6_buf[0..nodes6_len] else null,
            if (values_counts.v4 > 0) values_v4_buf[0..values_counts.v4] else null,
            if (values_counts.v6 > 0) values_v6_buf[0..values_counts.v6] else null,
        ) catch return;
        self.queueSend(buf[0..len], sender);
    }

    fn respondAnnouncePeer(self: *DhtEngine, q: krpc.Query, sender: net.Address) void {
        // Validate token
        const announce_token = q.token orelse {
            self.sendError(q.transaction_id, @backingInt(krpc.ErrorCode.protocol), "missing token", sender);
            return;
        };

        const ip_bytes = addressTokenBytes(sender);
        if (!self.tokens.validateToken(announce_token, ip_bytes.slice())) {
            self.sendError(q.transaction_id, @backingInt(krpc.ErrorCode.protocol), "invalid token", sender);
            return;
        }

        // The info_hash is required in announce_peer (BEP 5). Without
        // it we have nothing to key the announcement under.
        const info_hash = q.target orelse {
            self.sendError(q.transaction_id, @backingInt(krpc.ErrorCode.protocol), "missing info_hash", sender);
            return;
        };

        // Per BEP 5, `implied_port=1` means "use the source port of this
        // datagram instead of the announced port" — protects clients
        // behind NAT that don't know their externally-visible port.
        // Otherwise use `port` from the query.
        var peer_addr = sender;
        if (!q.implied_port) {
            const announced_port = q.port orelse {
                self.sendError(q.transaction_id, @backingInt(krpc.ErrorCode.protocol), "missing port", sender);
                return;
            };
            peer_addr.setPort(announced_port);
        }

        const now = self.clock.now();
        self.peer_store.announce(self.allocator, info_hash, peer_addr, now);

        // BEP 5: a successful announce_peer is acknowledged by a `ping`-
        // shaped response containing the responder's id.
        var buf: [512]u8 = undefined;
        const len = krpc.encodePingResponse(&buf, q.transaction_id, self.own_id) catch return;
        self.queueSend(buf[0..len], sender);

        log.debug("accepted announce_peer from {f} for hash {x}", .{ peer_addr, info_hash[0..4].* });
    }

    fn sendError(self: *DhtEngine, txn_id: []const u8, code: u32, message: []const u8, sender: net.Address) void {
        var buf: [512]u8 = undefined;
        const len = krpc.encodeError(&buf, txn_id, code, message) catch return;
        self.queueSend(buf[0..len], sender);
    }

    // ── Response handling ───────────────────────────────

    fn handleResponse(self: *DhtEngine, r: krpc.Response, sender: net.Address) void {
        const now = self.clock.now();

        // Find and remove the pending query
        const pending = self.findAndRemovePending(r.transaction_id, sender) orelse {
            log.debug("response for unknown txn from {f}", .{sender});
            return;
        };
        self.last_answer = now;

        // Mark node as good in routing table
        self.table.markResponded(r.sender_id, now);

        // Add/update the responding node
        _ = self.table.addNode(.{
            .id = r.sender_id,
            .address = sender,
            .ever_responded = true,
        }, now);

        // If this was part of a bootstrap, check if we're done
        if (self.bootstrap_pending and self.table.usableNodeCount() >= routing_table.K) {
            self.bootstrapped = true;
            self.bootstrap_pending = false;
            log.info("DHT bootstrap complete: {d} nodes", .{self.table.nodeCount()});
        }

        // If this was part of a lookup, feed the response
        if (self.lookupOf(&pending)) |lk| {
            // Decode compact IPv4 nodes (26 bytes each: 20 ID + 4 IP + 2 port)
            var new_nodes_buf: [routing_table.K * 2]NodeInfo = undefined;
            var new_node_count: usize = 0;
            if (r.nodes) |nodes_data| {
                if (nodes_data.len % 26 == 0) {
                    const count = nodes_data.len / 26;
                    for (0..@min(count, routing_table.K)) |i| {
                        if (new_node_count >= new_nodes_buf.len) break;
                        new_nodes_buf[new_node_count] = node_id.decodeCompactNode(
                            nodes_data[i * 26 ..][0..26],
                        );
                        new_node_count += 1;
                    }
                }
            }
            // Decode compact IPv6 nodes (BEP 32, 38 bytes each: 20 ID + 16 IP + 2 port)
            if (r.nodes6) |nodes_data| {
                if (nodes_data.len % 38 == 0) {
                    const count = nodes_data.len / 38;
                    for (0..@min(count, routing_table.K)) |i| {
                        if (new_node_count >= new_nodes_buf.len) break;
                        new_nodes_buf[new_node_count] = node_id.decodeCompactNode6(
                            nodes_data[i * 38 ..][0..38],
                        );
                        new_node_count += 1;
                    }
                }
            }

            // Add discovered nodes to routing table too
            for (new_nodes_buf[0..new_node_count]) |info| {
                _ = self.table.addNode(info, now);
            }

            // Parse compact peers from "values" (IPv4, 6 bytes each) and
            // "values6" (IPv6, 18 bytes each, BEP 32).
            var peer_addrs: [50]net.Address = undefined;
            var peer_count: usize = 0;

            // IPv4 peers: 4-byte IP + 2-byte port. The element-length
            // prefix is bounded to MTU-sized values to defend against
            // adversarial digit floods that would overflow `dlen` in
            // safe-mode (panic) or wrap in release-mode (UB).
            if (r.values_raw) |raw| {
                parseCompactPeers(raw, .v4, &peer_addrs, &peer_count);
            }

            // IPv6 peers (BEP 32): 16-byte IP + 2-byte port.
            if (r.values6_raw) |raw| {
                parseCompactPeers(raw, .v6, &peer_addrs, &peer_count);
            }

            lk.handleResponse(
                r.sender_id,
                if (new_node_count > 0) new_nodes_buf[0..new_node_count] else null,
                if (peer_count > 0) peer_addrs[0..peer_count] else null,
                r.token,
            );
            if (peer_count > 0) {
                self.emitPeerResultCopy(lk.target, peer_addrs[0..peer_count]);
            }
        }
    }

    fn handleError(self: *DhtEngine, e: krpc.Error, sender: net.Address) void {
        _ = self;
        log.debug("KRPC error from {f}: [{d}] {s}", .{ sender, e.code, e.message });
    }

    // ── Lookup driving ──────────────────────────────────

    fn driveLookups(self: *DhtEngine, now: i64) void {
        for (0..max_lookups) |i| {
            const lk = self.active_lookups[i] orelse continue;
            if (lk.isDone() or self.isGoodEnough(lk, now)) {
                self.completeLookup(i, now);
                continue;
            }
            // Nobody is passed over for long: a new search begins only when
            // packets are left after all that run have sent theirs.
            if (lk.kind == .get_peers and self.packets_left < lookup.alpha) continue;
            self.sendLookupQueries(i);
        }
    }

    /// The nodes that are closest to a torrent know its peers. Nodes farther
    /// away may know more of them, so a torrent that wants peers asks those too,
    /// unless others wait for their turn.
    fn isGoodEnough(self: *DhtEngine, lk: *const Lookup, now: i64) bool {
        if (lk.kind != .get_peers or !lk.closestAnswered()) return false;
        const search = self.searches.get(lk.target) orelse return true;
        return !search.wants_peers or self.nextSearch(now) != null;
    }

    /// The lookup that sent a query, if it still runs.
    fn lookupOf(self: *DhtEngine, query: *const PendingQuery) ?*Lookup {
        const lk = self.active_lookups[query.lookup_idx orelse return null] orelse return null;
        return if (std.mem.eql(u8, &lk.target, &query.lookup_target)) lk else null;
    }

    fn sendLookupQueries(self: *DhtEngine, lookup_idx: usize) void {
        const lk = self.active_lookups[lookup_idx] orelse return;
        var buf: [lookup.alpha]NodeInfo = undefined;
        const count = lk.nextToQuery(&buf);

        for (0..count) |i| {
            const info = buf[i];
            const txn_id = self.allocTxnId();

            // Send query
            var pkt_buf: [1024]u8 = undefined;
            const len = switch (lk.kind) {
                .find_node => krpc.encodeFindNodeQuery(&pkt_buf, txn_id, self.own_id, lk.target) catch continue,
                .get_peers => krpc.encodeGetPeersQuery(&pkt_buf, txn_id, self.own_id, lk.target) catch continue,
            };

            if (!self.addPending(.{
                .transaction_id = txn_id,
                .target_id = info.id,
                .target_addr = info.address,
                .sent_at = self.clock.now(),
                .lookup_idx = lookup_idx,
                .lookup_target = lk.target,
                .method = if (lk.kind == .find_node) .find_node else .get_peers,
            })) {
                lk.markPending(info.id);
                break;
            }
            if (lk.kind == .get_peers) self.packets_left -= 1;
            self.queueSend(pkt_buf[0..len], info.address);
        }
    }

    /// Like sendLookupQueries but sends to ALL candidates (up to K=8),
    /// not just alpha=3. Used during bootstrap to maximize initial discovery.
    fn sendLookupQueriesAll(self: *DhtEngine, lookup_idx: usize) void {
        const lk = self.active_lookups[lookup_idx] orelse return;

        // Query all candidates, not just alpha
        var buf: [routing_table.K]NodeInfo = undefined;
        const count = lk.nextToQueryN(&buf);

        for (0..count) |i| {
            const info = buf[i];
            const txn_id = self.allocTxnId();

            var pkt_buf: [1024]u8 = undefined;
            const len = switch (lk.kind) {
                .find_node => krpc.encodeFindNodeQuery(&pkt_buf, txn_id, self.own_id, lk.target) catch continue,
                .get_peers => krpc.encodeGetPeersQuery(&pkt_buf, txn_id, self.own_id, lk.target) catch continue,
            };

            if (!self.addPending(.{
                .transaction_id = txn_id,
                .target_id = info.id,
                .target_addr = info.address,
                .sent_at = self.clock.now(),
                .lookup_idx = lookup_idx,
                .lookup_target = lk.target,
                .method = if (lk.kind == .find_node) .find_node else .get_peers,
            })) {
                lk.markPending(info.id);
                break;
            }
            self.queueSend(pkt_buf[0..len], info.address);
        }
    }

    fn completeLookup(self: *DhtEngine, idx: usize, now: i64) void {
        const lk = self.active_lookups[idx] orelse return;

        if (lk.kind == .get_peers) {
            const peers = lk.getPeers();
            self.emitPeerResultCopy(lk.target, peers);

            // Send announce_peer to the closest responded nodes
            var closest: [lookup.K]NodeInfo = undefined;
            const closest_count = lk.getClosestResponded(&closest);
            for (0..closest_count) |i| {
                const tok = lk.getToken(closest[i].id) orelse continue;
                var buf: [1024]u8 = undefined;
                const len = krpc.encodeAnnouncePeerQuery(
                    &buf,
                    self.allocTxnId(),
                    self.own_id,
                    lk.target,
                    self.listen_port,
                    tok,
                    true, // implied_port
                ) catch continue;
                self.packets_left -= 1;
                self.queueSend(buf[0..len], closest[i].address);
            }

            log.info("get_peers for {x}: {d} peers, {d} nodes queried", .{
                lk.target[0..4].*,
                peers.len,
                lk.candidate_count,
            });
        }

        _ = now;
        self.allocator.destroy(lk);
        self.active_lookups[idx] = null;
    }

    // ── Bootstrap ───────────────────────────────────────

    fn startBootstrap(self: *DhtEngine, now: i64) void {
        const known = self.table.usableNodeCount();
        if (known == 0) return;
        self.bootstrap_pending = true;
        self.last_bootstrap = now;
        self.nodes_at_bootstrap = known;

        // Strategy: launch multiple parallel find_node lookups to populate
        // the routing table as fast as possible.
        // 1. Find our own ID (populates nearby buckets)
        // 2. Find a random ID (populates distant buckets)
        // This doubles the discovery rate vs a single lookup.

        const targets = [_][20]u8{
            self.own_id,
            node_id.generateRandom(self.random), // random target for breadth
        };

        for (targets) |target| {
            const idx = for (0..max_lookups) |i| {
                if (self.active_lookups[i] == null) break i;
            } else break;

            const lk = self.createSeededLookup(target, .find_node) catch {
                log.warn("DHT bootstrap lookup allocation failed", .{});
                break;
            };
            if (lk.candidate_count > 0) {
                self.active_lookups[idx] = lk;
                // Send to ALL candidates during bootstrap (not just alpha=3)
                // to maximize the number of nodes discovered in parallel.
                self.sendLookupQueriesAll(idx);
            } else {
                self.allocator.destroy(lk);
            }
        }
    }

    /// Whether the caller has to resolve the names of the bootstrap nodes now,
    /// and to give their addresses to `addBootstrapNodes`. This is so at the
    /// start, and when nobody answers any more. The next attempts come later
    /// and later. The clock may be set at any time, also back.
    pub fn needsBootstrapNodes(self: *DhtEngine, now: i64) bool {
        if (!self.enabled) return false;
        if (self.last_answer) |answered| if (@abs(now - answered) < silence_secs) {
            self.ask_bootstrap_at = 0;
            self.bootstrap_retry_secs = first_bootstrap_retry_secs;
            return false;
        };
        if (now < self.ask_bootstrap_at and self.ask_bootstrap_at - now <= last_bootstrap_retry_secs) return false;
        self.ask_bootstrap_at = now + self.bootstrap_retry_secs;
        self.bootstrap_retry_secs = @min(2 * self.bootstrap_retry_secs, last_bootstrap_retry_secs);
        return true;
    }

    /// Ping bootstrap nodes. Those that answer come into the routing table.
    pub fn addBootstrapNodes(self: *DhtEngine, addrs: []const net.Address) void {
        const now = self.clock.now();
        for (addrs) |addr| {
            // Send a ping to each bootstrap node
            const txn_id = self.allocTxnId();
            var buf: [512]u8 = undefined;
            const len = krpc.encodePingQuery(&buf, txn_id, self.own_id) catch continue;
            if (!self.addPending(.{
                .transaction_id = txn_id,
                .target_id = @as([20]u8, @splat(0)), // unknown ID
                .target_addr = addr,
                .sent_at = now,
                .lookup_idx = null,
                .method = .ping,
            })) continue;
            self.queueSend(buf[0..len], addr);
        }
    }

    // ── Bucket refresh ──────────────────────────────────

    fn refreshBucket(self: *DhtEngine, bucket_idx: u8, now: i64) void {
        _ = now;
        // Generate a random ID in the bucket range and do a find_node
        const target = node_id.randomIdInBucket(self.random, self.own_id, bucket_idx);

        const idx = for (0..max_lookups) |i| {
            if (self.active_lookups[i] == null) break i;
        } else return;

        const lk = self.createSeededLookup(target, .find_node) catch {
            log.warn("DHT refresh lookup allocation failed", .{});
            return;
        };
        if (lk.candidate_count > 0) {
            self.active_lookups[idx] = lk;
            self.sendLookupQueries(idx);
        } else {
            self.allocator.destroy(lk);
        }
    }

    // ── Timeout handling ────────────────────────────────

    fn checkTimeouts(self: *DhtEngine, now: i64) void {
        for (&self.pending) |*slot| {
            if (slot.*) |pending| {
                if (now - pending.sent_at >= query_timeout_secs) {
                    // Mark as failed in routing table
                    self.table.markFailed(pending.target_id);

                    if (self.lookupOf(&pending)) |lk| lk.markFailed(pending.target_id);

                    slot.* = null;
                }
            }
        }
    }

    // ── Internal helpers ────────────────────────────────

    fn queueSend(self: *DhtEngine, data: []const u8, remote: net.Address) void {
        if (self.send_queue.items.len >= max_send_queue) {
            log.debug("DHT send queue full at {d} packets, dropping packet", .{max_send_queue});
            return;
        }

        var pkt = OutboundPacket{ .remote = remote };
        const len = @min(data.len, pkt.data.len);
        @memcpy(pkt.data[0..len], data[0..len]);
        pkt.len = len;
        self.send_queue.append(self.allocator, pkt) catch {
            log.warn("DHT send queue full, dropping packet", .{});
        };
    }

    /// Queue a discovered peer batch. Takes ownership of `peers` either way.
    fn emitPeerResult(self: *DhtEngine, info_hash: [20]u8, peers: []net.Address) void {
        if (self.peer_results.items.len >= max_peer_result_queue) {
            self.allocator.free(peers);
            log.debug("DHT peer result queue full at {d} batches, dropping result", .{max_peer_result_queue});
            return;
        }

        self.peer_results.append(self.allocator, .{
            .info_hash = info_hash,
            .peers = peers,
        }) catch {
            self.allocator.free(peers);
            log.warn("DHT peer result queue allocation failed, dropping result", .{});
        };
    }

    fn emitPeerResultCopy(self: *DhtEngine, info_hash: [20]u8, peers: []const net.Address) void {
        if (peers.len == 0) return;
        const peers_copy = self.allocator.alloc(net.Address, peers.len) catch return;
        @memcpy(peers_copy, peers);
        self.emitPeerResult(info_hash, peers_copy);
    }

    fn allocTxnId(self: *DhtEngine) u16 {
        const id = self.next_txn_id;
        self.next_txn_id +%= 1;
        if (self.next_txn_id == 0) self.next_txn_id = 1;
        return id;
    }

    fn createSeededLookup(self: *DhtEngine, target: NodeId, kind: Lookup.Kind) !*Lookup {
        const lk = try self.allocator.create(Lookup);
        lk.* = Lookup.init(target, kind);
        lk.seed(&self.table);
        return lk;
    }

    fn addPending(self: *DhtEngine, query: PendingQuery) bool {
        for (&self.pending) |*slot| {
            if (slot.* == null) {
                slot.* = query;
                return true;
            }
        }
        log.warn("DHT pending query table full", .{});
        return false;
    }

    fn findAndRemovePending(self: *DhtEngine, txn_id_bytes: []const u8, sender: net.Address) ?PendingQuery {
        if (txn_id_bytes.len != 2) return null;
        const txn_id = std.mem.readInt(u16, txn_id_bytes[0..2], .big);

        for (&self.pending) |*slot| {
            if (slot.*) |pending| {
                if (pending.transaction_id == txn_id and address.addressEql(&pending.target_addr, &sender)) {
                    const result = pending;
                    slot.* = null;
                    return result;
                }
            }
        }
        return null;
    }
};

const AddressTokenBytes = struct {
    bytes: [16]u8 = @as([16]u8, @splat(0)),
    len: u8 = 0,

    fn slice(self: *const AddressTokenBytes) []const u8 {
        return self.bytes[0..self.len];
    }
};

/// Return the stable on-wire address bytes used for announce tokens.
/// IPv4 binds 4 bytes. IPv6 binds all 16 bytes so two peers sharing a
/// /32 cannot replay each other's get_peers token.
fn addressTokenBytes(addr: net.Address) AddressTokenBytes {
    var result = AddressTokenBytes{};
    switch (addr.any.family) {
        posix.AF.INET => {
            const addr_bytes: [4]u8 = @bitCast(addr.in.sa.addr);
            @memcpy(result.bytes[0..4], &addr_bytes);
            result.len = 4;
        },
        posix.AF.INET6 => {
            @memcpy(result.bytes[0..16], &addr.in6.sa.addr);
            result.len = 16;
        },
        else => {},
    }
    return result;
}

const PeerWire = enum { v4, v6 };

/// Parse a bencoded list of compact peer entries (`l<n:...><n:...>e`)
/// into a fixed-size address buffer. Each entry's length prefix is
/// bounded to defend against adversarial digit floods:
///   * Without bounds, `dlen = dlen * 10 + d` and `vpos += dlen`
///     overflow `usize` on inputs like `999999999999999999999:...`,
///     panicking in safe mode or producing UB in release mode.
///   * With the cap, malformed entries are skipped and parsing
///     advances safely.
///
/// Entries with the wrong length (≠6 for IPv4, ≠18 for IPv6) are
/// skipped per BEP 5; the loop continues until `e` or `peer_addrs` is
/// full. SAFETY-only: we promise no panic, no UB, no out-of-bounds
/// writes; we do not promise to recover every conceivable encoding.
fn parseCompactPeers(
    raw: []const u8,
    wire: PeerWire,
    peer_addrs: *[50]net.Address,
    peer_count: *usize,
) void {
    if (raw.len == 0 or raw[0] != 'l') return;
    var vpos: usize = 1; // skip 'l'

    // Each entry's length prefix: ASCII decimal of `entry_len`, capped
    // at a small bound. Full UDP MTU is ≤1500; no legitimate compact
    // peer entry exceeds 18 bytes, so 5-digit bound is far more than
    // enough.
    const max_len_digits: usize = 5;

    while (vpos < raw.len and raw[vpos] != 'e') {
        if (peer_count.* >= peer_addrs.len) break;

        const digit_start = vpos;
        while (vpos < raw.len and
            raw[vpos] >= '0' and raw[vpos] <= '9' and
            (vpos - digit_start) < max_len_digits) : (vpos += 1)
        {}

        // Either we hit a non-digit (need ':'), exceeded the digit cap,
        // or ran off the buffer. Anything but a ':' here is malformed.
        if (vpos >= raw.len or raw[vpos] != ':') return;
        if (vpos == digit_start) return; // empty length prefix
        vpos += 1;

        // Parse the bounded digit run; cannot overflow usize because
        // <= 5 digits fits easily.
        var dlen: usize = 0;
        for (raw[digit_start .. vpos - 1]) |d| {
            dlen = dlen * 10 + (d - '0');
        }

        // The remaining body must fit; `dlen <= 99999 < raw.len + small`
        // already, but we still verify against the actual remainder
        // (saturating-subtraction form, overflow-safe).
        if (dlen > raw.len - vpos) return;

        switch (wire) {
            .v4 => if (dlen == 6) {
                const ip = std.mem.readInt(u32, raw[vpos..][0..4], .big);
                const port = std.mem.readInt(u16, raw[vpos + 4 ..][0..2], .big);
                peer_addrs[peer_count.*] = net.Address.initIp4(
                    @bitCast(std.mem.nativeToBig(u32, ip)),
                    port,
                );
                peer_count.* += 1;
            },
            .v6 => if (dlen == 18) {
                const ip6: [16]u8 = raw[vpos..][0..16].*;
                const port = std.mem.readInt(u16, raw[vpos + 16 ..][0..2], .big);
                peer_addrs[peer_count.*] = net.Address.initIp6(ip6, port, 0, 0);
                peer_count.* += 1;
            },
        }
        // Advance past the entry body regardless of whether we kept it
        // (BEP 5 lists may contain entries we don't recognize). `dlen`
        // is bounded above and `dlen <= raw.len - vpos` is checked.
        vpos += dlen;
    }
}

// ── Tests ──────────────────────────────────────────────

test "DhtEngine init and deinit" {
    const allocator = std.testing.allocator;
    var rng = Random.simRandom(0x300);
    const own_id = node_id.generateRandom(&rng);
    var engine = DhtEngine.init(allocator, &rng, own_id);
    defer engine.deinit();

    try std.testing.expectEqual(own_id, engine.own_id);
    try std.testing.expectEqual(@as(usize, 0), engine.nodeCount());
}

test "DhtEngine handles ping query" {
    const allocator = std.testing.allocator;
    var rng = Random.simRandom(0x301);
    const own_id = node_id.generateRandom(&rng);
    var engine = DhtEngine.init(allocator, &rng, own_id);
    defer engine.deinit();

    // Build a ping query
    var query_buf: [512]u8 = undefined;
    var sender_id: NodeId = undefined;
    @memset(&sender_id, 0x42);
    const len = try krpc.encodePingQuery(&query_buf, 0x1234, sender_id);

    const sender_addr = net.Address.initIp4(.{ 10, 0, 0, 1 }, 6881);

    engine.handleIncoming(query_buf[0..len], sender_addr);

    // Should have queued a response
    try std.testing.expectEqual(@as(usize, 1), engine.send_queue.items.len);

    // Node should be in routing table
    try std.testing.expectEqual(@as(usize, 1), engine.nodeCount());
}

test "DhtEngine handles find_node query" {
    const allocator = std.testing.allocator;
    var rng = Random.simRandom(0x302);
    const own_id = node_id.generateRandom(&rng);
    var engine = DhtEngine.init(allocator, &rng, own_id);
    defer engine.deinit();

    // Add some nodes to the table first
    const now: i64 = 1000000;
    for (0..5) |i| {
        _ = engine.table.addNode(.{
            .id = node_id.generateRandom(&rng),
            .address = net.Address.initIp4(.{ 10, 0, 0, @intCast(i + 1) }, 6881),
        }, now);
    }

    var query_buf: [512]u8 = undefined;
    var sender_id: NodeId = undefined;
    @memset(&sender_id, 0x42);
    const target = node_id.generateRandom(&rng);
    const len = try krpc.encodeFindNodeQuery(&query_buf, 0x1234, sender_id, target);

    const sender_addr = net.Address.initIp4(.{ 10, 0, 0, 99 }, 6881);

    engine.handleIncoming(query_buf[0..len], sender_addr);

    // Should have queued a response with nodes
    try std.testing.expectEqual(@as(usize, 1), engine.send_queue.items.len);
}

test "DhtEngine disabled ignores messages" {
    const allocator = std.testing.allocator;
    var rng = Random.simRandom(0x303);
    var engine = DhtEngine.init(allocator, &rng, node_id.generateRandom(&rng));
    defer engine.deinit();
    engine.enabled = false;

    var query_buf: [512]u8 = undefined;
    var sender_id: NodeId = undefined;
    @memset(&sender_id, 0x42);
    const len = try krpc.encodePingQuery(&query_buf, 0x1234, sender_id);

    engine.handleIncoming(query_buf[0..len], net.Address.initIp4(.{ 10, 0, 0, 1 }, 6881));

    try std.testing.expectEqual(@as(usize, 0), engine.send_queue.items.len);
}

test "DhtEngine tick rotates tokens" {
    const allocator = std.testing.allocator;
    var rng = Random.simRandom(0x304);
    var engine = DhtEngine.init(allocator, &rng, node_id.generateRandom(&rng));
    defer engine.deinit();

    const ip = [_]u8{ 10, 0, 0, 1 };
    const token_before = engine.tokens.generateToken(&ip);

    // Tick past rotation interval
    const now = Clock.realClock().now() + TokenManager.rotation_interval_secs + 1;
    engine.tick(now);

    // Token should still validate (within rotation window)
    try std.testing.expect(engine.tokens.validateToken(&token_before, &ip));
}

test "DHT announce tokens bind all IPv6 address bytes" {
    var rng = Random.simRandom(0x3041);
    const mgr = TokenManager.init(&rng);

    const addr1 = net.Address.initIp6(
        .{ 0x20, 0x01, 0x0d, 0xb8, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1 },
        6881,
        0,
        0,
    );
    const addr2 = net.Address.initIp6(
        .{ 0x20, 0x01, 0x0d, 0xb8, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 2 },
        6881,
        0,
        0,
    );

    const token_addr1 = addressTokenBytes(addr1);
    const token_addr2 = addressTokenBytes(addr2);
    try std.testing.expectEqual(@as(u8, 16), token_addr1.len);
    try std.testing.expectEqual(@as(u8, 16), token_addr2.len);
    try std.testing.expect(!std.mem.eql(u8, token_addr1.slice(), token_addr2.slice()));

    const tok = mgr.generateToken(token_addr1.slice());
    try std.testing.expect(mgr.validateToken(&tok, token_addr1.slice()));
    try std.testing.expect(!mgr.validateToken(&tok, token_addr2.slice()));
}

test "DHT outbound packet queue is bounded and batch drained" {
    const allocator = std.testing.allocator;
    var rng = Random.simRandom(0x3042);
    var engine = DhtEngine.init(allocator, &rng, node_id.generateRandom(&rng));
    defer engine.deinit();

    const payload = [_]u8{ 'd', '1', ':', 't', '0', ':' };
    for (0..max_send_queue + 8) |i| {
        const remote = net.Address.initIp4(.{ 10, 0, 0, @intCast(i % 250 + 1) }, 6881);
        engine.queueSend(&payload, remote);
    }

    try std.testing.expectEqual(@as(usize, max_send_queue), engine.send_queue.items.len);

    const batch = engine.drainSendQueue();
    defer engine.freeSendQueueBatch(batch);
    try std.testing.expectEqual(@as(usize, max_send_queue), batch.len);
    try std.testing.expectEqual(@as(usize, 0), engine.send_queue.items.len);
}

test "DHT lookup does not queue untracked packet when pending table is full" {
    const allocator = std.testing.allocator;
    var rng = Random.simRandom(0x30421);
    var engine = DhtEngine.init(allocator, &rng, node_id.generateRandom(&rng));
    defer engine.deinit();

    const now = Clock.realClock().now();
    for (&engine.pending, 0..) |*slot, i| {
        var id: NodeId = @as([20]u8, @splat(0));
        id[19] = @intCast(i % 251);
        slot.* = .{
            .transaction_id = @intCast(i + 1),
            .target_id = id,
            .target_addr = net.Address.initIp4(.{ 10, 0, 0, @intCast(i % 250 + 1) }, 6881),
            .sent_at = now,
            .lookup_idx = 0,
            .method = .get_peers,
        };
    }

    const info = NodeInfo{
        .id = node_id.generateRandom(&rng),
        .address = net.Address.initIp4(.{ 192, 0, 2, 1 }, 6881),
    };
    const lk = try allocator.create(Lookup);
    lk.* = Lookup.init(node_id.generateRandom(&rng), .get_peers);
    lk.seedNodes(&.{info});
    engine.active_lookups[0] = lk;

    engine.sendLookupQueries(0);
    try std.testing.expectEqual(@as(usize, 0), engine.send_queue.items.len);

    var retry_buf: [lookup.alpha]NodeInfo = undefined;
    try std.testing.expectEqual(@as(u8, 1), engine.active_lookups[0].?.nextToQuery(&retry_buf));
}

test "DHT lookup keeps successfully queued query outstanding" {
    const allocator = std.testing.allocator;
    var rng = Random.simRandom(0x30422);
    var engine = DhtEngine.init(allocator, &rng, node_id.generateRandom(&rng));
    defer engine.deinit();

    const info = NodeInfo{
        .id = node_id.generateRandom(&rng),
        .address = net.Address.initIp4(.{ 192, 0, 2, 2 }, 6881),
    };
    const lk = try allocator.create(Lookup);
    lk.* = Lookup.init(node_id.generateRandom(&rng), .get_peers);
    lk.seedNodes(&.{info});
    engine.active_lookups[0] = lk;

    engine.sendLookupQueries(0);
    try std.testing.expectEqual(@as(usize, 1), engine.send_queue.items.len);

    var pending_count: usize = 0;
    for (engine.pending) |slot| {
        if (slot != null) pending_count += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), pending_count);

    var retry_buf: [lookup.alpha]NodeInfo = undefined;
    try std.testing.expectEqual(@as(u8, 0), engine.active_lookups[0].?.nextToQuery(&retry_buf));
    try std.testing.expect(!engine.active_lookups[0].?.isDone());
}

test "DHT peer result queue is bounded and batch drained" {
    const allocator = std.testing.allocator;
    var rng = Random.simRandom(0x3043);
    var engine = DhtEngine.init(allocator, &rng, node_id.generateRandom(&rng));
    defer engine.deinit();

    for (0..max_peer_result_queue + 8) |i| {
        const peers = try allocator.alloc(net.Address, 1);
        peers[0] = net.Address.initIp4(.{ 10, 1, 0, @intCast(i % 250 + 1) }, 6881);
        var hash: [20]u8 = @as([20]u8, @splat(0));
        hash[19] = @intCast(i % 251);
        engine.emitPeerResult(hash, peers);
    }

    try std.testing.expectEqual(@as(usize, max_peer_result_queue), engine.peer_results.items.len);

    const batch = engine.drainPeerResults();
    defer engine.freePeerResultsBatch(batch);
    try std.testing.expectEqual(@as(usize, max_peer_result_queue), batch.len);
    try std.testing.expectEqual(@as(usize, 0), engine.peer_results.items.len);
    for (batch) |result| allocator.free(result.peers);
}

test "DhtEngine requestPeers registers both v1 and v2 hashes for hybrid torrents" {
    const allocator = std.testing.allocator;
    var rng = Random.simRandom(0x305);
    var engine = DhtEngine.init(allocator, &rng, node_id.generateRandom(&rng));
    defer engine.deinit();

    const v1_hash: [20]u8 = @as([20]u8, @splat(0xAA));
    const v2_truncated: [20]u8 = @as([20]u8, @splat(0xBB));

    engine.requestPeers(v1_hash, v2_truncated);
    try std.testing.expectEqual(@as(usize, 2), engine.registeredSearchCount());
    try std.testing.expect(engine.searches.contains(v1_hash) and engine.searches.contains(v2_truncated));

    // Re-registering is idempotent.
    engine.requestPeers(v1_hash, v2_truncated);
    try std.testing.expectEqual(@as(usize, 2), engine.registeredSearchCount());
}

test "DhtEngine requestPeers v1-only (null v2) registers only one hash" {
    const allocator = std.testing.allocator;
    var rng = Random.simRandom(0x306);
    var engine = DhtEngine.init(allocator, &rng, node_id.generateRandom(&rng));
    defer engine.deinit();

    const v1_hash: [20]u8 = @as([20]u8, @splat(0xAA));
    engine.requestPeers(v1_hash, null);
    try std.testing.expectEqual(@as(usize, 1), engine.registeredSearchCount());
    try std.testing.expect(engine.searches.contains(v1_hash));
}

test "DhtEngine diagnostics reports registered search state" {
    const allocator = std.testing.allocator;
    var rng = Random.simRandom(0x3061);
    var engine = DhtEngine.init(allocator, &rng, node_id.generateRandom(&rng));
    defer engine.deinit();

    const v1_hash: [20]u8 = @as([20]u8, @splat(0xAA));
    engine.requestPeers(v1_hash, null);
    engine.searches.get(v1_hash).?.was_searched = true;

    const diag = engine.diagnostics(v1_hash);
    try std.testing.expect(diag.enabled);
    try std.testing.expectEqual(@as(usize, 1), diag.registered_searches);
    try std.testing.expectEqual(@as(usize, 1), diag.registered_searches_done);
    try std.testing.expect(diag.search_registered);
    try std.testing.expect(diag.search_done);
}

test "DhtEngine forceRequery makes both hashes new again" {
    const allocator = std.testing.allocator;
    var rng = Random.simRandom(0x307);
    var engine = DhtEngine.init(allocator, &rng, node_id.generateRandom(&rng));
    defer engine.deinit();

    const v1_hash: [20]u8 = @as([20]u8, @splat(0xAA));
    const v2_truncated: [20]u8 = @as([20]u8, @splat(0xBB));

    engine.requestPeers(v1_hash, v2_truncated);
    // Pretend both have already been queried at least once.
    for ([_][20]u8{ v1_hash, v2_truncated }) |hash| {
        const search = engine.searches.get(hash).?;
        search.was_searched = true;
        engine.enqueue(search, .rest, 1);
    }

    engine.forceRequery(v1_hash, v2_truncated);
    for ([_][20]u8{ v1_hash, v2_truncated }) |hash| try std.testing.expectEqual(.new, engine.searches.get(hash).?.queue);
}

test "torrents of the last run go on in the order in which they waited" {
    var rng = Random.simRandom(0x309);
    var engine = DhtEngine.init(std.testing.allocator, &rng, node_id.generateRandom(&rng));
    defer engine.deinit();
    const now = 1_000_000;
    const hour = 60 * 60;
    engine.clock = .simAtSecs(now);
    // The time of the last one is in the future, so it is as good as never.
    const waited = [_]i64{ 3 * hour, hour, 4 * hour, 2 * hour, -hour };
    const swarms = struct {
        fn of(i: usize) [2][20]u8 {
            return .{ @splat(@intCast(2 * i)), @splat(@intCast(2 * i + 1)) };
        }
    };
    for (waited, 0..) |seconds, i| engine.continuePeers(swarms.of(i)[0], swarms.of(i)[1], now - seconds);
    // This one does not lose its place when the event loop has it.
    engine.forceRequery(swarms.of(1)[0], swarms.of(1)[1]);
    for ([_]usize{ 4, 2, 0, 3, 1 }) |i| {
        const pair = swarms.of(i);
        for (pair) |hash| {
            try std.testing.expectEqual(null, engine.searchedOn(pair[0], pair[1]));
            const search = engine.nextSearch(now).?;
            try std.testing.expectEqualSlices(u8, &hash, &search.hash);
            search.was_searched = true;
            engine.enqueue(search, .rest, now);
        }
        try std.testing.expectEqual(now, engine.searchedOn(pair[0], pair[1]));
    }
    try std.testing.expectEqual(null, engine.nextSearch(now));
}

test "a torrent that loses its peers keeps the time that it waited" {
    var rng = Random.simRandom(0x30a);
    var engine = DhtEngine.init(std.testing.allocator, &rng, node_id.generateRandom(&rng));
    defer engine.deinit();
    const now = 1_000_000;
    engine.clock = .simAtSecs(now);
    const seed: [20]u8, const download: [20]u8 = .{ @splat(1), @splat(2) };
    engine.continuePeers(seed, null, now - 40 * 60);
    engine.continuePeers(download, null, now - 20 * 60);
    try std.testing.expectEqualSlices(u8, &seed, &engine.nextSearch(now).?.hash);
    // 20 minutes count as 60 now.
    engine.setWantsPeers(download, null, true);
    try std.testing.expectEqualSlices(u8, &download, &engine.nextSearch(now).?.hash);
}

test "DhtEngine announcePeer fans out to v1 and v2 hashes" {
    const allocator = std.testing.allocator;
    var rng = Random.simRandom(0x308);
    var engine = DhtEngine.init(allocator, &rng, node_id.generateRandom(&rng));
    defer engine.deinit();

    // Seed routing table so both lookups have candidates.
    const now: i64 = 1_000_000;
    for (0..10) |i| {
        _ = engine.table.addNode(.{
            .id = node_id.generateRandom(&rng),
            .address = net.Address.initIp4(.{ 10, 0, 0, @intCast(i + 1) }, 6881),
        }, now);
    }

    const v1_hash: [20]u8 = @as([20]u8, @splat(0xAA));
    const v2_truncated: [20]u8 = @as([20]u8, @splat(0xBB));
    engine.announcePeer(v1_hash, v2_truncated, 6881);
    engine.tick(now);

    // Two active lookups should now be running, one for each hash.
    var v1_seen = false;
    var v2_seen = false;
    for (engine.active_lookups) |lk| {
        if (lk) |l| {
            if (std.mem.eql(u8, &l.target, &v1_hash)) v1_seen = true;
            if (std.mem.eql(u8, &l.target, &v2_truncated)) v2_seen = true;
        }
    }
    try std.testing.expect(v1_seen);
    try std.testing.expect(v2_seen);
    try std.testing.expectEqual(@as(u16, 6881), engine.listen_port);
}

test "DhtEngine get_peers starts lookup" {
    const allocator = std.testing.allocator;
    var rng = Random.simRandom(0x309);
    var engine = DhtEngine.init(allocator, &rng, node_id.generateRandom(&rng));
    defer engine.deinit();

    // Add nodes so lookup has candidates
    const now: i64 = 1000000;
    for (0..10) |i| {
        _ = engine.table.addNode(.{
            .id = node_id.generateRandom(&rng),
            .address = net.Address.initIp4(.{ 10, 0, 0, @intCast(i + 1) }, 6881),
        }, now);
    }

    var info_hash: [20]u8 = undefined;
    @memset(&info_hash, 0xAA);
    try engine.getPeers(info_hash);

    // Should have an active lookup and queued some packets
    var has_lookup = false;
    for (engine.active_lookups) |lk| {
        if (lk != null) {
            has_lookup = true;
            break;
        }
    }
    try std.testing.expect(has_lookup);
    try std.testing.expect(engine.send_queue.items.len > 0);
}
