const std = @import("std");
const addr_mod = @import("../net/address.zig");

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

pub const PeerCandidateList = struct {
    entries: std.ArrayList(PeerCandidate) = .empty,

    pub fn deinit(self: *PeerCandidateList, allocator: std.mem.Allocator) void {
        self.entries.deinit(allocator);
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
        if (self.find(address, swarm_hash)) |idx| {
            var entry = &self.entries.items[idx];
            entry.last_seen = now;
            entry.source = mergeSource(entry.source, source);
            return false;
        }

        if (self.entries.items.len >= max_candidates_per_torrent) {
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

    pub fn markAttempt(self: *PeerCandidateList, idx: usize, now: i64) void {
        var entry = &self.entries.items[idx];
        entry.last_attempt_at = now;
        if (entry.attempts < std.math.maxInt(u8)) entry.attempts += 1;
        entry.next_retry_at = now + retryDelaySecs(entry.attempts);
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
        for (self.entries.items, 0..) |entry, idx| {
            if (!std.mem.eql(u8, entry.swarm_hash[0..], swarm_hash[0..])) continue;
            if (addr_mod.addressEql(&entry.address, &address)) return idx;
        }
        return null;
    }

    /// A peer that did not answer must not hold up one that nobody asked yet.
    pub fn nextConnectableIndex(self: *const PeerCandidateList, now: i64) ?usize {
        var again: ?usize = null;
        for (self.entries.items, 0..) |entry, idx| {
            if (entry.attempts == 0) return idx;
            if (again == null and entry.next_retry_at <= now) again = idx;
        }
        return again;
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
