const std = @import("std");
const assert = std.debug.assert;
const address = @import("../net/address.zig");
const net = @import("net_compat");
const posix = @import("posix_compat");

/// The peers that others announced to us (BEP 5), for our answers to
/// `get_peers`.
///
/// Anybody can announce any info-hash, so the size is fixed. All peers of all
/// torrents are in one table with a column for each field. The first announce
/// allocates it, and it never grows. A torrent is in it only through its peers,
/// so there are never more torrents than `max_peers`. Every operation passes
/// over the table a few times, however the remote nodes choose their hashes.
///
/// A new peer may take the place of an old one:
///  - A source, see `sourceOf`, has at most `max_peers_per_source` places. Then
///    its own oldest announce goes.
///  - In a torrent with `max_peers_per_hash` peers the oldest one of the same
///    source goes, or else the oldest one.
///  - When the table is full, the source with the most places loses its oldest.
///    So one that has few does not lose them to those that have many.
pub const PeerStore = struct {
    entries: Entries = .empty,
    /// No peer expires before this time.
    next_expiry: i64 = std.math.maxInt(i64),
    /// No peer expires after this time (needed to detect backward clock jumps).
    max_expiry: i64 = std.math.minInt(i64),
    announces: u64 = 0,

    /// Peers announce again after about 30 minutes.
    pub const ttl_secs: i64 = 30 * 60;
    pub const max_peers: usize = 4096;
    /// As many as fit in one answer, with some room for nodes.
    pub const max_peers_per_hash: usize = 100;
    /// In a small DHT, one client may announce many torrents to each node.
    pub const max_peers_per_source: usize = 128;
    pub const size_bytes = Entries.capacityInBytes(max_peers);

    const Entries = std.MultiArrayList(Entry);
    const Entry = struct {
        info_hash: [20]u8,
        source: u64,
        /// How many places this source has.
        held: u16,
        /// Which announce this was. The lowest is the oldest.
        number: u64,
        expires_at: i64,
        ip: [16]u8,
        port: u16,
        is_ipv6: bool,
    };

    comptime {
        assert(max_peers_per_source < max_peers);
        assert(max_peers_per_hash < max_peers);
        assert(size_bytes <= 272 * 1024);
    }

    pub fn deinit(self: *PeerStore, allocator: std.mem.Allocator) void {
        self.entries.deinit(allocator);
    }

    /// Add a peer of a torrent, or keep it for another `ttl_secs`.
    pub fn announce(self: *PeerStore, allocator: std.mem.Allocator, info_hash: [20]u8, peer: net.Address, now: i64) !void {
        const source = sourceOf(&peer) orelse return error.UnknownAddressFamily;
        if (self.entries.capacity == 0) try self.entries.setCapacity(allocator, max_peers);

        const expires_at = now +| ttl_secs;
        self.announces += 1;
        self.next_expiry = @min(self.next_expiry, expires_at);
        self.max_expiry = @max(self.max_expiry, expires_at);
        var entry: Entry = .{
            .info_hash = info_hash,
            .source = source,
            .held = 0,
            .number = self.announces,
            .expires_at = expires_at,
            .ip = @splat(0),
            .port = peer.getPort(),
            .is_ipv6 = false,
        };
        if (address.ipv4Bytes(&peer)) |ip| {
            entry.ip[0..4].* = ip;
        } else {
            entry.ip = peer.in6.sa.addr;
            entry.is_ipv6 = true;
        }
        if (self.find(&entry)) |index| {
            self.entries.items(.number)[index] = entry.number;
            self.entries.items(.expires_at)[index] = entry.expires_at;
            return;
        }
        while (self.inTheWay(info_hash, source)) |index| self.remove(index);
        self.append(entry);
    }

    fn find(self: *const PeerStore, wanted: *const Entry) ?usize {
        const columns = self.entries.slice();
        const hashes = columns.items(.info_hash);
        for (columns.items(.source), columns.items(.port), 0..) |source, port, index| {
            if (source != wanted.source or port != wanted.port) continue;
            if (!sameHash(&hashes[index], &wanted.info_hash)) continue;
            if (columns.items(.is_ipv6)[index] != wanted.is_ipv6) continue;
            if (std.mem.eql(u8, &columns.items(.ip)[index], &wanted.ip)) return index;
        }
        return null;
    }

    /// Which peer has to go before one more fits, if any.
    fn inTheWay(self: *const PeerStore, info_hash: [20]u8, source: u64) ?usize {
        var in_hash: usize = 0;
        var of_source: usize = 0;
        var oldest_in_hash: Oldest = .{};
        var oldest_of_source: Oldest = .{};
        var oldest_of_largest: Oldest = .{};
        const columns = self.entries.slice();
        for (
            columns.items(.info_hash),
            columns.items(.source),
            columns.items(.held),
            columns.items(.number),
            0..,
        ) |*other_hash, other_source, held, number, index| {
            const is_own = other_source == source;
            if (is_own) {
                of_source += 1;
                oldest_of_source.offer(0, number, index);
            }
            if (sameHash(other_hash, &info_hash)) {
                in_hash += 1;
                oldest_in_hash.offer(@intFromBool(is_own), number, index);
            }
            oldest_of_largest.offer(2 * @as(u32, held) + @intFromBool(is_own), number, index);
        }
        assert(in_hash <= max_peers_per_hash);
        assert(of_source <= max_peers_per_source);
        if (in_hash == max_peers_per_hash) return oldest_in_hash.index;
        if (of_source == max_peers_per_source) return oldest_of_source.index;
        if (self.entries.len == max_peers) return oldest_of_largest.index;
        return null;
    }

    /// The oldest of those with the highest rank.
    const Oldest = struct {
        index: ?usize = null,
        rank: u32 = 0,
        number: u64 = 0,

        fn offer(self: *Oldest, rank: u32, number: u64, index: usize) void {
            if (self.index != null) {
                if (rank < self.rank) return;
                if (rank == self.rank and number >= self.number) return;
            }
            self.* = .{ .index = index, .rank = rank, .number = number };
        }
    };

    fn append(self: *PeerStore, entry: Entry) void {
        assert(self.entries.len < max_peers);
        self.entries.appendAssumeCapacity(entry);
        const sources = self.entries.items(.source);
        const held = self.entries.items(.held);
        var count: u16 = 0;
        for (sources) |source| count += @intFromBool(source == entry.source);
        assert(count <= max_peers_per_source);
        for (sources, held) |source, *places| {
            if (source == entry.source) places.* = count;
        }
    }

    fn remove(self: *PeerStore, index: usize) void {
        const gone = self.entries.items(.source)[index];
        for (self.entries.items(.source), self.entries.items(.held)) |source, *places| {
            places.* -= @intFromBool(source == gone);
        }
        self.entries.swapRemove(index);
    }

    /// Remove all peers that expired. This is cheap if there are none, so every
    /// tick may do it.
    pub fn sweep(self: *PeerStore, now: i64) void {
        const latest = now +| ttl_secs;
        // The second case is a clock that was set back; check max_expiry so
        // an older peer's smaller expiry cannot hide a newer peer past `latest`.
        if (now < self.next_expiry and self.max_expiry <= latest) return;
        self.next_expiry = std.math.maxInt(i64);
        self.max_expiry = std.math.minInt(i64);
        var index = self.entries.len;
        while (index > 0) {
            index -= 1;
            const expires_at = &self.entries.items(.expires_at)[index];
            expires_at.* = @min(expires_at.*, latest);
            if (expires_at.* <= now) {
                self.remove(index);
            } else {
                self.next_expiry = @min(self.next_expiry, expires_at.*);
                self.max_expiry = @max(self.max_expiry, expires_at.*);
            }
        }
    }

    /// The peers of a torrent in the compact form of BEP 5 and BEP 32.
    pub fn encodeValues(
        self: *const PeerStore,
        info_hash: [20]u8,
        v4_buf: *[max_peers_per_hash][6]u8,
        v6_buf: *[max_peers_per_hash][18]u8,
        now: i64,
    ) struct { v4: usize, v6: usize } {
        var v4: usize = 0;
        var v6: usize = 0;
        const columns = self.entries.slice();
        for (columns.items(.info_hash), 0..) |*other_hash, index| {
            if (!sameHash(other_hash, &info_hash)) continue;
            if (columns.items(.expires_at)[index] <= now) continue;
            const ip = columns.items(.ip)[index];
            var port: [2]u8 = undefined;
            std.mem.writeInt(u16, &port, columns.items(.port)[index], .big);
            if (columns.items(.is_ipv6)[index]) {
                v6_buf[v6] = ip ++ port;
                v6 += 1;
            } else {
                v4_buf[v4] = ip[0..4].* ++ port;
                v4 += 1;
            }
        }
        assert(v4 + v6 <= max_peers_per_hash);
        return .{ .v4 = v4, .v6 = v6 };
    }

    /// How many torrents have peers. Slow, for tests.
    pub fn hashCount(self: *const PeerStore) usize {
        const hashes = self.entries.items(.info_hash);
        var count: usize = 0;
        for (hashes, 0..) |*hash, index| {
            count += for (hashes[0..index]) |*earlier| {
                if (sameHash(earlier, hash)) break 0;
            } else 1;
        }
        return count;
    }

    /// How many peers a torrent has, for tests.
    pub fn peerCount(self: *const PeerStore, info_hash: [20]u8) usize {
        var count: usize = 0;
        for (self.entries.items(.info_hash)) |*hash| count += @intFromBool(sameHash(hash, &info_hash));
        return count;
    }
};

/// Each search compares thousands of them. The first bytes nearly always differ,
/// and then this is much faster than `std.mem.eql` alone.
inline fn sameHash(a: *const [20]u8, b: *const [20]u8) bool {
    const first_a: u32 = @bitCast(a[0..4].*);
    const first_b: u32 = @bitCast(b[0..4].*);
    return first_a == first_b and std.mem.eql(u8, a, b);
}

/// Who shares places: an IPv4 address, or an IPv6 network of 64 bits, because
/// one host can use all addresses of its network. No IPv6 network looks like an
/// IPv4 address here, because ::/32 is reserved.
fn sourceOf(peer: *const net.Address) ?u64 {
    if (address.ipv4Bytes(peer)) |ip| return std.mem.readInt(u32, &ip, .big);
    if (peer.any.family != posix.AF.INET6) return null;
    return std.mem.readInt(u64, peer.in6.sa.addr[0..8], .big);
}

const testing = std.testing;

fn testPeer(source: u16, port: u16) net.Address {
    return .initIp4(.{ 10, 0, @intCast(source >> 8), @truncate(source) }, port);
}

fn testHash(number: u32) [20]u8 {
    var hash: [20]u8 = @splat(0);
    std.mem.writeInt(u32, hash[0..4], number, .big);
    return hash;
}

test "the peers of the DHT take one allocation of a fixed size" {
    var counting = testing.FailingAllocator.init(testing.allocator, .{});
    const allocator = counting.allocator();
    var store: PeerStore = .{};
    defer store.deinit(allocator);
    for (0..2 * PeerStore.max_peers) |i| {
        try store.announce(allocator, testHash(@intCast(i)), testPeer(@intCast(i), 1), 100);
    }
    try testing.expectEqual(PeerStore.max_peers, store.entries.len);
    try testing.expectEqual(1, counting.allocations);
    try testing.expectEqual(PeerStore.size_bytes, counting.allocated_bytes);
}

test "without memory an announce fails and the next one works" {
    var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 0 });
    var store: PeerStore = .{};
    defer store.deinit(testing.allocator);
    try testing.expectError(error.OutOfMemory, store.announce(failing.allocator(), testHash(1), testPeer(1, 1), 100));
    try testing.expectEqual(0, store.hashCount());
    try store.announce(testing.allocator, testHash(1), testPeer(1, 1), 100);
    try testing.expectEqual(1, store.peerCount(testHash(1)));
}

test "one source gives up its own oldest announce" {
    var store: PeerStore = .{};
    defer store.deinit(testing.allocator);
    try store.announce(testing.allocator, testHash(0), testPeer(1, 1), 100);
    for (0..PeerStore.max_peers_per_source + 1) |i| {
        try store.announce(testing.allocator, testHash(@intCast(i + 1)), testPeer(2, 1), 100);
    }
    try testing.expectEqual(1, store.peerCount(testHash(0)));
    try testing.expectEqual(0, store.peerCount(testHash(1)));
    try testing.expectEqual(1, store.peerCount(testHash(2)));
    try testing.expectEqual(PeerStore.max_peers_per_source + 1, store.entries.len);
}

test "a source takes at most one place in a full torrent" {
    var store: PeerStore = .{};
    defer store.deinit(testing.allocator);
    const hash = testHash(1);
    for (0..PeerStore.max_peers_per_hash) |i| try store.announce(testing.allocator, hash, testPeer(@intCast(i), 1), 100);
    for (0..1000) |port| try store.announce(testing.allocator, hash, testPeer(500, @intCast(port)), 100);
    try testing.expectEqual(PeerStore.max_peers_per_hash, store.peerCount(hash));
    const key = sourceOf(&testPeer(500, 1)).?;
    try testing.expectEqual(1, std.mem.countScalar(u64, store.entries.items(.source), key));
}

test "a full store takes places from the source with the most" {
    var store: PeerStore = .{};
    defer store.deinit(testing.allocator);
    const few = 10;
    for (0..few) |i| try store.announce(testing.allocator, testHash(@intCast(i)), testPeer(@intCast(i), 1), 100);
    var next: u32 = few;
    // More sources than fit with all that each may have.
    for (0..3 * PeerStore.max_peers / PeerStore.max_peers_per_source) |source| {
        for (0..PeerStore.max_peers_per_source) |_| {
            try store.announce(testing.allocator, testHash(next), testPeer(@intCast(1000 + source), 1), 100);
            next += 1;
        }
    }
    try testing.expectEqual(PeerStore.max_peers, store.entries.len);
    for (0..few) |i| try testing.expectEqual(1, store.peerCount(testHash(@intCast(i))));
    for (store.entries.items(.source), store.entries.items(.held)) |source, held| {
        try testing.expectEqual(std.mem.countScalar(u64, store.entries.items(.source), source), held);
    }
}

test "the addresses of one IPv6 network are one source" {
    var store: PeerStore = .{};
    defer store.deinit(testing.allocator);
    var ip: [16]u8 = .{ 0x20, 0x01, 0x0d, 0xb8 } ++ @as([12]u8, @splat(0));
    for (0..500) |i| {
        std.mem.writeInt(u64, ip[8..16], i, .big);
        try store.announce(testing.allocator, testHash(@intCast(i)), .initIp6(ip, 1, 0, 0), 100);
    }
    try testing.expectEqual(PeerStore.max_peers_per_source, store.entries.len);
    ip[7] = 1;
    try store.announce(testing.allocator, testHash(1000), .initIp6(ip, 1, 0, 0), 100);
    try testing.expectEqual(PeerStore.max_peers_per_source + 1, store.entries.len);
}

test "peers expire after a clock that is set back" {
    var store: PeerStore = .{};
    defer store.deinit(testing.allocator);
    try store.announce(testing.allocator, testHash(1), testPeer(1, 1), 1_000_000);
    store.sweep(100);
    try testing.expectEqual(1, store.hashCount());
    store.sweep(100 + PeerStore.ttl_secs);
    try testing.expectEqual(0, store.hashCount());
}

test "a newer peer is clamped on backward clock jump even when an older peer is within ttl" {
    var store: PeerStore = .{};
    defer store.deinit(testing.allocator);
    // Peer 1 expires at 1000 + 1800 = 2800; Peer 2 expires at 2000 + 1800 = 3800.
    try store.announce(testing.allocator, testHash(1), testPeer(1, 1), 1000);
    try store.announce(testing.allocator, testHash(2), testPeer(2, 2), 2000);
    // Clock jumps back to 1500 (`latest = 3300`). Peer 1 is <= 3300, but Peer 2 (3800) must clamp!
    store.sweep(1500);
    try testing.expectEqual(2, store.entries.len);
    store.sweep(1500 + PeerStore.ttl_secs);
    try testing.expectEqual(0, store.entries.len);
}

test "one sweep removes all peers that expired and no others" {
    var store: PeerStore = .{};
    defer store.deinit(testing.allocator);
    for (0..500) |i| try store.announce(testing.allocator, testHash(@intCast(i)), testPeer(@intCast(i), 1), 100 + @as(i64, @intCast(i % 2)));
    store.sweep(99 + PeerStore.ttl_secs);
    try testing.expectEqual(500, store.entries.len);
    store.sweep(100 + PeerStore.ttl_secs);
    try testing.expectEqual(250, store.entries.len);
    store.sweep(101 + PeerStore.ttl_secs);
    try testing.expectEqual(0, store.entries.len);
}
