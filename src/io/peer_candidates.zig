const std = @import("std");
const addr_mod = @import("../net/address.zig");
const posix = @import("posix_compat");

const net = @import("net_compat");
const Transport = @import("types.zig").Transport;
pub const max_candidates_per_torrent: usize = 3000;
const retry_base_secs: i64 = 30;
const retry_max_secs: i64 = 5 * 60;

pub const PeerCandidateSource = enum(u8) {
    tracker,
    dht,
    pex,
    manual,
};

pub const PeerCandidate = struct {
    address: net.Address,
    swarm_hash: [20]u8,
    source: PeerCandidateSource,
    first_seen: i64,
    last_seen: i64,
    last_attempt_at: i64 = 0,
    next_retry_at: i64 = 0,
    attempts: u8 = 0,
    /// For the next attempt, if both are allowed.
    transport: Transport = .tcp,
    /// Once there was no connection over TCP.
    tcp_failed: bool = false,
};

const CandidateIp = union(enum) {
    v4: [4]u8,
    v6: [16]u8,
};

/// Normalized peer identity matching `addr_mod.addressEql` exactly:
/// IPv4-mapped IPv6 addresses share the IPv4 key, and unsupported address
/// families have no key at all.
const CandidateKey = struct {
    swarm_hash: [20]u8,
    ip: CandidateIp,
    port: u16,

    fn from(address: *const net.Address, swarm_hash: [20]u8) ?CandidateKey {
        const port = switch (address.any.family) {
            posix.AF.INET, posix.AF.INET6 => address.getPort(),
            else => return null,
        };
        if (addr_mod.ipv4Bytes(address)) |v4| {
            return .{ .swarm_hash = swarm_hash, .ip = .{ .v4 = v4 }, .port = port };
        }
        if (address.any.family != posix.AF.INET6) return null;
        return .{ .swarm_hash = swarm_hash, .ip = .{ .v6 = address.in6.sa.addr }, .port = port };
    }

    const Context = struct {
        pub fn hash(_: Context, key: CandidateKey) u64 {
            var h = std.hash.Wyhash.init(0x9e3779b97f4a7c15);
            h.update(&key.swarm_hash);
            h.update(std.mem.asBytes(&key.port));
            switch (key.ip) {
                .v4 => |bytes| {
                    h.update(&[_]u8{4});
                    h.update(&bytes);
                },
                .v6 => |bytes| {
                    h.update(&[_]u8{6});
                    h.update(&bytes);
                },
            }
            return h.final();
        }

        pub fn eql(_: Context, a: CandidateKey, b: CandidateKey) bool {
            if (!std.mem.eql(u8, &a.swarm_hash, &b.swarm_hash)) return false;
            if (a.port != b.port) return false;
            return switch (a.ip) {
                .v4 => |a4| switch (b.ip) {
                    .v4 => |b4| std.mem.eql(u8, &a4, &b4),
                    .v6 => false,
                },
                .v6 => |a6| switch (b.ip) {
                    .v6 => |b6| std.mem.eql(u8, &a6, &b6),
                    .v4 => false,
                },
            };
        }
    };
};

pub const PeerCandidateList = struct {
    entries: std.ArrayList(PeerCandidate) = .empty,
    index: std.HashMapUnmanaged(CandidateKey, u32, CandidateKey.Context, 80) = .empty,
    unattempted_count: u32 = 0,
    /// Every index below this has `attempts > 0`.
    first_unattempted: usize = 0,
    /// Lower bound on `next_retry_at` of every attempted entry.
    earliest_retry_at: i64 = std.math.maxInt(i64),

    pub fn deinit(self: *PeerCandidateList, allocator: std.mem.Allocator) void {
        self.entries.deinit(allocator);
        self.index.deinit(allocator);
    }

    pub fn clear(self: *PeerCandidateList) void {
        self.entries.clearRetainingCapacity();
        self.index.clearRetainingCapacity();
        self.unattempted_count = 0;
        self.first_unattempted = 0;
        self.earliest_retry_at = std.math.maxInt(i64);
    }

    pub fn count(self: *const PeerCandidateList) usize {
        return self.entries.items.len;
    }

    pub fn add(
        self: *PeerCandidateList,
        allocator: std.mem.Allocator,
        address: net.Address,
        swarm_hash: [20]u8,
        source: PeerCandidateSource,
        now: i64,
    ) !bool {
        return self.addWithLimit(allocator, address, swarm_hash, source, now, max_candidates_per_torrent);
    }

    fn addWithLimit(
        self: *PeerCandidateList,
        allocator: std.mem.Allocator,
        address: net.Address,
        swarm_hash: [20]u8,
        source: PeerCandidateSource,
        now: i64,
        max_entries: usize,
    ) !bool {
        const key = CandidateKey.from(&address, swarm_hash);
        if (key) |k| {
            if (self.index.get(k)) |idx| {
                var entry = &self.entries.items[idx];
                entry.last_seen = now;
                entry.source = mergeSource(entry.source, source);
                return false;
            }
        }

        const at_capacity = self.entries.items.len >= max_entries;
        // Reserve both allocations before changing either structure, so an
        // allocation failure leaves entries and index in agreement.
        if (!at_capacity) try self.entries.ensureUnusedCapacity(allocator, 1);
        if (key != null) try self.index.ensureUnusedCapacity(allocator, 1);

        if (at_capacity) {
            const evict_idx = self.evictIndex();
            const evicted = self.entries.items[evict_idx];
            if (CandidateKey.from(&evicted.address, evicted.swarm_hash)) |evicted_key| {
                const removed = self.index.remove(evicted_key);
                std.debug.assert(removed);
            }
            _ = self.entries.swapRemove(evict_idx);
            if (evicted.attempts == 0) self.unattempted_count -= 1;
            if (evict_idx < self.entries.items.len) {
                const moved = self.entries.items[evict_idx];
                if (CandidateKey.from(&moved.address, moved.swarm_hash)) |moved_key| {
                    const slot = self.index.getPtr(moved_key) orelse unreachable;
                    slot.* = @intCast(evict_idx);
                }
                if (moved.attempts == 0 and evict_idx < self.first_unattempted) {
                    self.first_unattempted = evict_idx;
                }
                self.advanceFirstUnattempted();
            } else if (self.first_unattempted > self.entries.items.len) {
                self.first_unattempted = self.entries.items.len;
            }
            self.recomputeEarliest();
        }

        const new_idx = self.entries.items.len;
        self.entries.appendAssumeCapacity(.{
            .address = address,
            .swarm_hash = swarm_hash,
            .source = source,
            .first_seen = now,
            .last_seen = now,
        });
        if (key) |k| {
            self.index.putAssumeCapacityNoClobber(k, @intCast(new_idx));
        }
        self.unattempted_count += 1;
        self.first_unattempted = @min(self.first_unattempted, new_idx);
        return true;
    }

    pub fn markAttempt(self: *PeerCandidateList, idx: usize, now: i64) void {
        var entry = &self.entries.items[idx];
        const was_unattempted = entry.attempts == 0;
        const old_retry_at = entry.next_retry_at;
        entry.last_attempt_at = now;
        if (entry.attempts < std.math.maxInt(u8)) entry.attempts += 1;
        entry.next_retry_at = now + retryDelaySecs(entry.attempts);
        if (was_unattempted) {
            self.unattempted_count -= 1;
            self.advanceFirstUnattempted();
            self.earliest_retry_at = @min(self.earliest_retry_at, entry.next_retry_at);
        } else if (old_retry_at <= self.earliest_retry_at) {
            self.recomputeEarliest();
        } else {
            self.earliest_retry_at = @min(self.earliest_retry_at, entry.next_retry_at);
        }
    }

    /// There was no connection. The next attempt uses the other transport, so a
    /// peer that is gone does not get more attempts than with one transport.
    /// Only the first one over uTP does not wait: a peer that has no TCP port
    /// open would otherwise always cost 30 seconds.
    pub fn connectFailed(self: *PeerCandidateList, address: net.Address, swarm_hash: [20]u8, transport: Transport, now: i64) void {
        const entry = &self.entries.items[self.find(address, swarm_hash) orelse return];
        switch (transport) {
            .utp => entry.transport = .tcp,
            .tcp => {
                entry.transport = .utp;
                if (!entry.tcp_failed) entry.next_retry_at = now;
                entry.tcp_failed = true;
            },
        }
        if (entry.attempts > 0) {
            self.earliest_retry_at = @min(self.earliest_retry_at, entry.next_retry_at);
        }
    }

    /// We had a connection over uTP with this peer already.
    pub fn dialOverUtpFirst(self: *PeerCandidateList, address: net.Address, swarm_hash: [20]u8) void {
        const entry = &self.entries.items[self.find(address, swarm_hash) orelse return];
        entry.transport = .utp;
    }

    /// Another peer has a connection over uTP with this one.
    pub fn answersOverUtp(self: *PeerCandidateList, address: net.Address, swarm_hash: [20]u8) void {
        const entry = &self.entries.items[self.find(address, swarm_hash) orelse return];
        if (entry.tcp_failed) entry.transport = .utp;
    }

    pub fn find(self: *const PeerCandidateList, address: net.Address, swarm_hash: [20]u8) ?usize {
        const key = CandidateKey.from(&address, swarm_hash) orelse return null;
        const idx = self.index.get(key) orelse return null;
        return @intCast(idx);
    }

    /// A peer that did not answer must not hold up one that nobody asked yet.
    pub fn nextConnectableIndex(self: *const PeerCandidateList, now: i64) ?usize {
        if (self.unattempted_count > 0) {
            for (self.entries.items[self.first_unattempted..], self.first_unattempted..) |entry, idx| {
                if (entry.attempts == 0) return idx;
            }
            return null;
        }
        if (now < self.earliest_retry_at) return null;
        for (self.entries.items, 0..) |entry, idx| {
            if (entry.next_retry_at <= now) return idx;
        }
        return null;
    }

    fn evictIndex(self: *const PeerCandidateList) usize {
        var best_idx: usize = 0;
        for (self.entries.items[1..], 1..) |entry, idx| {
            const best = self.entries.items[best_idx];
            if (entry.attempts > best.attempts or
                (entry.attempts == best.attempts and entry.last_seen < best.last_seen))
            {
                best_idx = idx;
            }
        }
        return best_idx;
    }

    fn advanceFirstUnattempted(self: *PeerCandidateList) void {
        while (self.first_unattempted < self.entries.items.len and
            self.entries.items[self.first_unattempted].attempts > 0)
        {
            self.first_unattempted += 1;
        }
    }

    fn recomputeEarliest(self: *PeerCandidateList) void {
        var earliest: i64 = std.math.maxInt(i64);
        for (self.entries.items) |entry| {
            if (entry.attempts > 0) earliest = @min(earliest, entry.next_retry_at);
        }
        self.earliest_retry_at = earliest;
    }
};

fn mergeSource(existing: PeerCandidateSource, incoming: PeerCandidateSource) PeerCandidateSource {
    if (existing == .manual or incoming == .manual) return .manual;
    if (existing == .tracker or incoming == .tracker) return .tracker;
    if (existing == .dht or incoming == .dht) return .dht;
    return .pex;
}

fn retryDelaySecs(attempts: u8) i64 {
    const shift: u6 = @intCast(@min(attempts -| 1, 4));
    const delay = retry_base_secs * (@as(i64, 1) << shift);
    return @min(delay, retry_max_secs);
}

const ReferenceList = struct {
    entries: std.ArrayList(PeerCandidate) = .empty,
    max_entries: usize = max_candidates_per_torrent,

    fn deinit(self: *ReferenceList, allocator: std.mem.Allocator) void {
        self.entries.deinit(allocator);
    }

    fn find(self: *const ReferenceList, address: net.Address, swarm_hash: [20]u8) ?usize {
        for (self.entries.items, 0..) |entry, idx| {
            if (!std.mem.eql(u8, &entry.swarm_hash, &swarm_hash)) continue;
            if (addr_mod.addressEql(&entry.address, &address)) return idx;
        }
        return null;
    }

    fn add(
        self: *ReferenceList,
        allocator: std.mem.Allocator,
        address: net.Address,
        swarm_hash: [20]u8,
        source: PeerCandidateSource,
        now: i64,
    ) !bool {
        if (self.find(address, swarm_hash)) |idx| {
            var entry = &self.entries.items[idx];
            entry.last_seen = now;
            entry.source = mergeSource(entry.source, source);
            return false;
        }
        if (self.entries.items.len >= self.max_entries) {
            _ = self.entries.swapRemove(self.evictIndex());
        }
        try self.entries.append(allocator, .{
            .address = address,
            .swarm_hash = swarm_hash,
            .source = source,
            .first_seen = now,
            .last_seen = now,
        });
        return true;
    }

    fn markAttempt(self: *ReferenceList, idx: usize, now: i64) void {
        var entry = &self.entries.items[idx];
        entry.last_attempt_at = now;
        if (entry.attempts < std.math.maxInt(u8)) entry.attempts += 1;
        entry.next_retry_at = now + retryDelaySecs(entry.attempts);
    }

    fn connectFailed(self: *ReferenceList, address: net.Address, swarm_hash: [20]u8, transport: Transport, now: i64) void {
        const entry = &self.entries.items[self.find(address, swarm_hash) orelse return];
        switch (transport) {
            .utp => entry.transport = .tcp,
            .tcp => {
                entry.transport = .utp;
                if (!entry.tcp_failed) entry.next_retry_at = now;
                entry.tcp_failed = true;
            },
        }
    }

    fn dialOverUtpFirst(self: *ReferenceList, address: net.Address, swarm_hash: [20]u8) void {
        const entry = &self.entries.items[self.find(address, swarm_hash) orelse return];
        entry.transport = .utp;
    }

    fn answersOverUtp(self: *ReferenceList, address: net.Address, swarm_hash: [20]u8) void {
        const entry = &self.entries.items[self.find(address, swarm_hash) orelse return];
        if (entry.tcp_failed) entry.transport = .utp;
    }

    fn nextConnectableIndex(self: *const ReferenceList, now: i64) ?usize {
        var again: ?usize = null;
        for (self.entries.items, 0..) |entry, idx| {
            if (entry.attempts == 0) return idx;
            if (again == null and entry.next_retry_at <= now) again = idx;
        }
        return again;
    }

    fn evictIndex(self: *const ReferenceList) usize {
        var best_idx: usize = 0;
        for (self.entries.items[1..], 1..) |entry, idx| {
            const best = self.entries.items[best_idx];
            if (entry.attempts > best.attempts or
                (entry.attempts == best.attempts and entry.last_seen < best.last_seen))
            {
                best_idx = idx;
            }
        }
        return best_idx;
    }
};

fn candidateAddress(id: u32) net.Address {
    const a: u8 = @truncate(id >> 24);
    const b: u8 = @truncate(id >> 16);
    const c: u8 = @truncate(id >> 8);
    const d: u8 = @truncate(id);
    if (id % 13 == 0) {
        const mapped = [_]u8{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xff, 0xff, 11, b, c, d };
        return net.Address.initIp6(mapped, 6881, 0, 0);
    }
    if (id % 17 == 0) {
        const bytes = [_]u8{ 0x20, 0x01, 0x0d, 0xb8, 0, 0, 0, 0, 0, 0, 0, 0, a, b, c, d };
        return net.Address.initIp6(bytes, 6881, 0, 0);
    }
    return net.Address.initIp4(.{ 10, a, b, c }, 6000 + @as(u16, @truncate(d)));
}

fn expectIndexConsistent(list: *const PeerCandidateList) !void {
    try std.testing.expectEqual(list.entries.items.len, list.index.count());
    var unattempted: usize = 0;
    var first: usize = list.entries.items.len;
    var earliest: i64 = std.math.maxInt(i64);
    for (list.entries.items, 0..) |entry, idx| {
        try std.testing.expectEqual(@as(?usize, idx), list.find(entry.address, entry.swarm_hash));
        if (entry.attempts == 0) {
            if (unattempted == 0) first = idx;
            unattempted += 1;
        } else {
            earliest = @min(earliest, entry.next_retry_at);
        }
    }
    try std.testing.expectEqual(@as(u32, @intCast(unattempted)), list.unattempted_count);
    try std.testing.expectEqual(first, list.first_unattempted);
    try std.testing.expect(list.earliest_retry_at <= earliest);
}

fn expectCandidateListsEqual(indexed: *const PeerCandidateList, reference: *const ReferenceList) !void {
    if (indexed.entries.items.len != reference.entries.items.len) return error.CandidateListLengthMismatch;
    if (indexed.index.count() != reference.entries.items.len) return error.CandidateIndexCountMismatch;
    var unattempted: u32 = 0;
    var first: usize = reference.entries.items.len;
    var earliest: i64 = std.math.maxInt(i64);
    for (reference.entries.items, indexed.entries.items, 0..) |want, got, idx| {
        if (!std.mem.eql(u8, &want.swarm_hash, &got.swarm_hash) or
            !addr_mod.addressEql(&want.address, &got.address) or
            want.source != got.source or
            want.first_seen != got.first_seen or
            want.last_seen != got.last_seen or
            want.last_attempt_at != got.last_attempt_at or
            want.next_retry_at != got.next_retry_at or
            want.attempts != got.attempts or
            want.transport != got.transport or
            want.tcp_failed != got.tcp_failed)
        {
            std.debug.print("candidate mismatch at {d}\n", .{idx});
            return error.CandidateListMismatch;
        }
        if (want.attempts == 0) {
            if (unattempted == 0) first = idx;
            unattempted += 1;
        } else {
            earliest = @min(earliest, want.next_retry_at);
        }
    }
    if (indexed.unattempted_count != unattempted) return error.CandidateUnattemptedCountMismatch;
    if (indexed.first_unattempted != first) return error.CandidateFirstUnattemptedMismatch;
    if (indexed.earliest_retry_at > earliest) return error.CandidateEarliestRetryTooHigh;
}

fn candidateAddForOomTest(allocator: std.mem.Allocator) !void {
    var list: PeerCandidateList = .{};
    defer list.deinit(allocator);
    const hash: [20]u8 = @splat(7);
    for (0..12) |i| {
        const address = candidateAddress(@intCast(i));
        try std.testing.expect(try list.add(allocator, address, hash, .tracker, @intCast(i)));
        try expectIndexConsistent(&list);
    }
    try std.testing.expect(!try list.add(allocator, candidateAddress(3), hash, .manual, 99));
    try std.testing.expectEqual(@as(?usize, 3), list.find(candidateAddress(3), hash));
    list.markAttempt(2, 100);
    try expectIndexConsistent(&list);
}

test "candidate index deduplicates IPv4-mapped IPv6 and distinguishes swarm hashes" {
    const allocator = std.testing.allocator;
    var list: PeerCandidateList = .{};
    defer list.deinit(allocator);

    const v4 = net.Address.initIp4(.{ 127, 0, 0, 1 }, 6881);
    const mapped = net.Address.initIp6(.{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xff, 0xff, 127, 0, 0, 1 }, 6881, 0, 0);
    const mapped_other_port = net.Address.initIp6(.{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xff, 0xff, 127, 0, 0, 1 }, 6882, 0, 0);
    const v6 = net.Address.initIp6(.{ 0x20, 0x01, 0x0d, 0xb8, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1 }, 6881, 0, 0);
    const hash_a: [20]u8 = @splat(1);
    const hash_b: [20]u8 = @splat(2);

    try std.testing.expect(try list.add(allocator, v4, hash_a, .tracker, 10));
    try std.testing.expect(!try list.add(allocator, mapped, hash_a, .dht, 20));
    try std.testing.expectEqual(@as(usize, 1), list.count());
    try std.testing.expectEqual(@as(?usize, 0), list.find(mapped, hash_a));
    try std.testing.expectEqual(@as(?usize, 0), list.find(v4, hash_a));
    try std.testing.expectEqual(@as(i64, 20), list.entries.items[0].last_seen);
    try std.testing.expectEqual(PeerCandidateSource.tracker, list.entries.items[0].source);

    try std.testing.expect(try list.add(allocator, mapped, hash_b, .pex, 30));
    try std.testing.expectEqual(@as(usize, 2), list.count());
    try std.testing.expectEqual(@as(?usize, 1), list.find(v4, hash_b));
    try std.testing.expectEqual(@as(?usize, null), list.find(mapped, @as([20]u8, @splat(3))));

    try std.testing.expect(try list.add(allocator, mapped_other_port, hash_a, .tracker, 40));
    try std.testing.expectEqual(@as(?usize, 2), list.find(mapped_other_port, hash_a));

    try std.testing.expect(try list.add(allocator, v6, hash_a, .tracker, 50));
    try std.testing.expectEqual(@as(?usize, 3), list.find(v6, hash_a));

    var odd: net.Address = undefined;
    odd.any.family = posix.AF.UNIX;
    try std.testing.expectEqual(@as(?usize, null), list.find(odd, hash_a));
    try expectIndexConsistent(&list);
}

test "eviction keeps index bookkeeping and hints consistent after swapRemove" {
    const allocator = std.testing.allocator;
    var list: PeerCandidateList = .{};
    defer list.deinit(allocator);
    const hash: [20]u8 = @splat(9);

    for (0..max_candidates_per_torrent) |i| {
        try std.testing.expect(try list.add(allocator, candidateAddress(@intCast(i)), hash, .tracker, @intCast(i)));
    }
    try std.testing.expectEqual(max_candidates_per_torrent, list.count());

    for (0..100) |i| list.markAttempt(i, 1000 + @as(i64, @intCast(i)));
    list.markAttempt(100, 5000);
    list.markAttempt(100, 5060);
    try std.testing.expectEqual(@as(usize, 101), list.first_unattempted);

    const evicted_address = list.entries.items[100].address;
    const moved_address = list.entries.items[max_candidates_per_torrent - 1].address;
    const new_address = candidateAddress(3100);
    try std.testing.expect(try list.add(allocator, new_address, hash, .dht, 6000));
    try std.testing.expectEqual(max_candidates_per_torrent, list.count());
    try std.testing.expectEqual(@as(?usize, null), list.find(evicted_address, hash));
    try std.testing.expectEqual(@as(?usize, 100), list.find(moved_address, hash));
    try std.testing.expectEqual(@as(?usize, max_candidates_per_torrent - 1), list.find(new_address, hash));
    try std.testing.expectEqual(@as(usize, 100), list.first_unattempted);
    try std.testing.expectEqual(@as(?usize, 100), list.nextConnectableIndex(6000));
    try expectIndexConsistent(&list);

    list.clear();
    try std.testing.expectEqual(@as(usize, 0), list.count());
    try std.testing.expectEqual(@as(usize, 0), list.index.count());
    try std.testing.expectEqual(@as(u32, 0), list.unattempted_count);
    try std.testing.expectEqual(@as(usize, 0), list.first_unattempted);
    try std.testing.expectEqual(std.math.maxInt(i64), list.earliest_retry_at);
    try std.testing.expectEqual(@as(?usize, null), list.nextConnectableIndex(6000));
    try std.testing.expect(try list.add(allocator, new_address, hash, .manual, 7000));
    try expectIndexConsistent(&list);
}

test "nextConnectableIndex prefers fresh peers and skips retry backoff" {
    const allocator = std.testing.allocator;
    var list: PeerCandidateList = .{};
    defer list.deinit(allocator);
    const hash: [20]u8 = @splat(5);
    const addresses = [_]net.Address{
        net.Address.initIp4(.{ 10, 0, 0, 1 }, 6881),
        net.Address.initIp4(.{ 10, 0, 0, 2 }, 6881),
        net.Address.initIp4(.{ 10, 0, 0, 3 }, 6881),
    };
    for (addresses) |address| {
        try std.testing.expect(try list.add(allocator, address, hash, .tracker, 0));
    }

    try std.testing.expectEqual(@as(?usize, 0), list.nextConnectableIndex(0));
    list.markAttempt(0, 0);
    try std.testing.expectEqual(@as(?usize, 1), list.nextConnectableIndex(0));
    list.markAttempt(1, 0);
    try std.testing.expectEqual(@as(?usize, 2), list.nextConnectableIndex(0));
    list.markAttempt(2, 0);

    try std.testing.expectEqual(@as(u32, 0), list.unattempted_count);
    try std.testing.expectEqual(@as(usize, 3), list.first_unattempted);
    try std.testing.expectEqual(@as(i64, 30), list.earliest_retry_at);
    try std.testing.expectEqual(@as(?usize, null), list.nextConnectableIndex(10));
    try std.testing.expectEqual(@as(?usize, null), list.nextConnectableIndex(29));
    try std.testing.expectEqual(@as(?usize, 0), list.nextConnectableIndex(30));

    list.markAttempt(0, 30);
    try std.testing.expectEqual(@as(?usize, 1), list.nextConnectableIndex(30));
    list.markAttempt(1, 30);
    try std.testing.expectEqual(@as(?usize, 2), list.nextConnectableIndex(30));
    list.markAttempt(2, 30);
    try std.testing.expectEqual(@as(i64, 90), list.earliest_retry_at);
    try std.testing.expectEqual(@as(?usize, null), list.nextConnectableIndex(89));
    try std.testing.expectEqual(@as(?usize, 0), list.nextConnectableIndex(90));

    var retry_list: PeerCandidateList = .{};
    defer retry_list.deinit(allocator);
    try std.testing.expect(try retry_list.add(allocator, addresses[0], hash, .tracker, 0));
    retry_list.markAttempt(0, 0);
    try std.testing.expectEqual(@as(?usize, null), retry_list.nextConnectableIndex(10));
    retry_list.connectFailed(addresses[0], hash, .tcp, 10);
    try std.testing.expectEqual(.utp, retry_list.entries.items[0].transport);
    try std.testing.expectEqual(@as(i64, 10), retry_list.earliest_retry_at);
    try std.testing.expectEqual(@as(?usize, null), retry_list.nextConnectableIndex(9));
    try std.testing.expectEqual(@as(?usize, 0), retry_list.nextConnectableIndex(10));

    retry_list.markAttempt(0, 10);
    try std.testing.expectEqual(@as(i64, 70), retry_list.earliest_retry_at);
    try std.testing.expectEqual(@as(?usize, null), retry_list.nextConnectableIndex(69));
    retry_list.connectFailed(addresses[0], hash, .tcp, 20);
    try std.testing.expectEqual(@as(i64, 70), retry_list.entries.items[0].next_retry_at);
    try std.testing.expectEqual(@as(i64, 70), retry_list.earliest_retry_at);
    try std.testing.expectEqual(@as(?usize, null), retry_list.nextConnectableIndex(20));
    try expectIndexConsistent(&list);
    try expectIndexConsistent(&retry_list);
}

test "indexed candidate list matches linear reference across randomized operations" {
    const allocator = std.testing.allocator;
    var indexed: PeerCandidateList = .{};
    defer indexed.deinit(allocator);
    var reference: ReferenceList = .{};
    defer reference.deinit(allocator);
    const test_max = 64;
    reference.max_entries = test_max;
    var prng: std.Random.DefaultPrng = .init(0x51a7c0de);
    const rng = prng.random();
    const hash_a: [20]u8 = @splat(1);
    const hash_b: [20]u8 = @splat(2);
    var now: i64 = 0;
    var next_id: u32 = 0;

    for (0..1200) |_| {
        now += rng.intRangeAtMost(i64, 0, 4);
        const add_new = next_id < test_max or
            (next_id < test_max + 400 and rng.uintLessThan(u8, 4) == 0);
        if (add_new or reference.entries.items.len == 0) {
            const address = candidateAddress(next_id);
            next_id += 1;
            const hash = if (rng.uintLessThan(u8, 5) == 0) hash_b else hash_a;
            const source: PeerCandidateSource = switch (rng.uintLessThan(u8, 4)) {
                0 => .tracker,
                1 => .dht,
                2 => .pex,
                else => .manual,
            };
            const got = try indexed.addWithLimit(allocator, address, hash, source, now, test_max);
            const want = try reference.add(allocator, address, hash, source, now);
            if (got != want) return error.CandidateAddResultMismatch;
        } else {
            const idx = rng.uintLessThan(usize, reference.entries.items.len);
            const chosen = reference.entries.items[idx];
            switch (rng.uintLessThan(u8, 6)) {
                0 => {
                    indexed.markAttempt(idx, now);
                    reference.markAttempt(idx, now);
                },
                1 => {
                    const transport: Transport = if (rng.boolean()) .tcp else .utp;
                    indexed.connectFailed(chosen.address, chosen.swarm_hash, transport, now);
                    reference.connectFailed(chosen.address, chosen.swarm_hash, transport, now);
                },
                2 => {
                    indexed.dialOverUtpFirst(chosen.address, chosen.swarm_hash);
                    reference.dialOverUtpFirst(chosen.address, chosen.swarm_hash);
                },
                3 => {
                    indexed.answersOverUtp(chosen.address, chosen.swarm_hash);
                    reference.answersOverUtp(chosen.address, chosen.swarm_hash);
                },
                else => {
                    const hash = if (rng.boolean()) hash_a else hash_b;
                    const source: PeerCandidateSource = switch (rng.uintLessThan(u8, 4)) {
                        0 => .tracker,
                        1 => .dht,
                        2 => .pex,
                        else => .manual,
                    };
                    const got = try indexed.addWithLimit(allocator, chosen.address, hash, source, now, test_max);
                    const want = try reference.add(allocator, chosen.address, hash, source, now);
                    if (got != want) return error.CandidateAddResultMismatch;
                },
            }
        }

        const probe_limit = @max(next_id, 1);
        const probe_id = rng.uintLessThan(u32, probe_limit);
        const probe_address = candidateAddress(probe_id);
        const probe_hash = if (rng.boolean()) hash_a else hash_b;
        if (indexed.find(probe_address, probe_hash) != reference.find(probe_address, probe_hash)) {
            return error.CandidateFindMismatch;
        }
        if (indexed.nextConnectableIndex(now) != reference.nextConnectableIndex(now)) {
            std.debug.print("next mismatch at now={d} idx={?d} ref={?d}\n", .{ now, indexed.nextConnectableIndex(now), reference.nextConnectableIndex(now) });
            return error.CandidateNextMismatch;
        }
        if (indexed.nextConnectableIndex(now + 30) != reference.nextConnectableIndex(now + 30)) {
            return error.CandidateNextMismatch;
        }
        if (indexed.nextConnectableIndex(now + 301) != reference.nextConnectableIndex(now + 301)) {
            return error.CandidateNextMismatch;
        }
        try expectCandidateListsEqual(&indexed, &reference);
    }
    try expectIndexConsistent(&indexed);

    indexed.clear();
    reference.entries.clearRetainingCapacity();
    try expectCandidateListsEqual(&indexed, &reference);
    try std.testing.expectEqual(@as(?usize, null), indexed.nextConnectableIndex(now + 10000));
}

test "candidate index stays consistent and leaks nothing on allocation failure" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, candidateAddForOomTest, .{});
}
