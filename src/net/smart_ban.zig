//! Smart Ban (BEP-like, inspired by libtorrent's smart_ban.cpp)
//!
//! When a piece fails hash verification, we record per-block SHA-1 digests
//! along with peer attribution. When the piece is re-downloaded and passes,
//! we compare the new per-block hashes against the stored ones. Peers whose
//! blocks differ (i.e. sent corrupt data that polluted the failed piece)
//! are banned. Peers whose blocks matched (i.e. sent correct data but
//! another peer corrupted a different block) are NOT banned.
//!
//! This avoids false-positive bans when multiple peers contribute blocks
//! to a piece (multi-source download).
//!
//! Lifecycle:
//!   1. completePieceDownload() -> snapshotDeliveries(tid, piece, piece_buf, deliveries)
//!      records which peer sent each block, keyed by the exact piece buffer
//!      submitted for hash verification.
//!   2. processHashResults():
//!      - on FAIL: onPieceFailed(tid, piece, piece_buf, block_size)
//!        computes per-block SHA-1 and stores {peer_addr, digest} keyed by
//!        (tid, piece, block). The attribution snapshot is consumed.
//!      - on PASS: onPiecePassed(tid, piece, piece_buf, block_size)
//!        looks up prior records. For each block with a different hash,
//!        the peer that sent it is added to the ban list. The attribution
//!        snapshot for the current piece is also consumed (no longer needed).
//!   3. clearTorrent(tid) on torrent removal frees all entries for that torrent.

const std = @import("std");
const net = @import("net_compat");
const Sha1 = @import("../crypto/root.zig").Sha1;

pub const BlockKey = struct {
    torrent_id: u32,
    piece_index: u32,
    block_index: u16,
};

pub const BlockRecord = struct {
    peer_address: net.Address,
    digest: [20]u8,
};

pub const PieceKey = struct {
    torrent_id: u32,
    piece_index: u32,
};

pub const AttributionKey = struct {
    torrent_id: u32,
    piece_index: u32,
    piece_buf_addr: usize,
};

/// Keep the original IP endpoint, including IPv6 scope. A peer slot may
/// be reused by the time SmartBan needs attribution. Peer traffic never
/// uses the large Unix socket member of net.Address.
pub const Delivery = union(enum) {
    v4: net.Ip4Address,
    v6: net.Ip6Address,
    unknown,

    pub fn from(address: net.Address) Delivery {
        return switch (address.any.family) {
            std.posix.AF.INET => .{ .v4 = address.in },
            std.posix.AF.INET6 => .{ .v6 = address.in6 },
            else => .unknown,
        };
    }

    pub fn addressOf(self: Delivery) ?net.Address {
        return switch (self) {
            .v4 => |ip| .{ .in = ip },
            .v6 => |ip| .{ .in6 = ip },
            .unknown => null,
        };
    }
};

/// Most pieces have one sender. Only mixed pieces need a separate copy
/// of the delivery column while the hasher owns the payload.
pub const PieceAttribution = union(enum) {
    uniform: struct { source: Delivery, count: usize },
    mixed: []Delivery,

    fn compact(source: anytype) Delivery {
        if (@TypeOf(source) == Delivery) return source;
        return if (source) |addr| .from(addr) else .unknown;
    }

    fn capture(allocator: std.mem.Allocator, sources: anytype) !PieceAttribution {
        const first: Delivery = if (sources.len == 0) .unknown else compact(sources[0]);
        for (sources) |source| {
            if (!std.meta.eql(first, compact(source))) {
                const copy = try allocator.alloc(Delivery, sources.len);
                for (copy, sources) |*dest, src| dest.* = compact(src);
                return .{ .mixed = copy };
            }
        }
        return .{ .uniform = .{ .source = first, .count = sources.len } };
    }

    fn len(self: *const PieceAttribution) usize {
        return switch (self.*) {
            .uniform => |one| one.count,
            .mixed => |many| many.len,
        };
    }

    fn addressAt(self: *const PieceAttribution, index: usize) ?net.Address {
        return switch (self.*) {
            .uniform => |one| one.source.addressOf(),
            .mixed => |many| many[index].addressOf(),
        };
    }

    pub fn deinit(self: PieceAttribution, allocator: std.mem.Allocator) void {
        if (self == .mixed) allocator.free(self.mixed);
    }
};

pub const SmartBan = struct {
    allocator: std.mem.Allocator,

    /// Per-block records from pieces that failed hash verification, awaiting
    /// a successful re-download to determine which peer(s) sent corrupt data.
    records: std.AutoHashMap(BlockKey, BlockRecord),

    /// Transient per-buffer attribution snapshots. Populated at
    /// completePieceDownload and consumed when the matching hash result
    /// arrives in processHashResults (whether pass or fail). Including
    /// the piece-buffer address prevents a later re-download of the same
    /// (torrent, piece) from overwriting attribution for an older hasher
    /// job that has not returned yet.
    pending_attributions: std.AutoHashMap(AttributionKey, PieceAttribution),

    pub fn init(allocator: std.mem.Allocator) SmartBan {
        return .{
            .allocator = allocator,
            .records = std.AutoHashMap(BlockKey, BlockRecord).init(allocator),
            .pending_attributions = std.AutoHashMap(AttributionKey, PieceAttribution).init(allocator),
        };
    }

    pub fn deinit(self: *SmartBan) void {
        self.records.deinit();
        // Free any pending attribution slices
        var it = self.pending_attributions.iterator();
        while (it.next()) |entry| {
            entry.value_ptr.deinit(self.allocator);
        }
        self.pending_attributions.deinit();
    }

    /// Consume the caller's owned address slice on success.
    pub fn snapshotAttribution(
        self: *SmartBan,
        torrent_id: u32,
        piece_index: u32,
        piece_buf: []const u8,
        block_peers: []?net.Address,
    ) !void {
        try self.store(attributionKey(torrent_id, piece_index, piece_buf), block_peers);
        self.allocator.free(block_peers);
    }

    /// Deliveries are borrowed only for this call. The piece buffer is
    /// used solely for its address, to distinguish overlapping hash jobs.
    pub fn snapshotDeliveries(
        self: *SmartBan,
        torrent_id: u32,
        piece_index: u32,
        piece_buf: []const u8,
        deliveries: []const Delivery,
    ) !void {
        try self.store(attributionKey(torrent_id, piece_index, piece_buf), deliveries);
    }

    fn store(self: *SmartBan, key: AttributionKey, sources: anytype) !void {
        const slot = try self.pending_attributions.getOrPut(key);
        if (slot.found_existing) slot.value_ptr.deinit(self.allocator);
        slot.value_ptr.* = PieceAttribution.capture(self.allocator, sources) catch |err| {
            // Missing attribution means a solo download. Never blame the
            // final sender for a mixed piece if copying the column failed.
            slot.value_ptr.* = .{ .uniform = .{ .source = .unknown, .count = sources.len } };
            return err;
        };
    }

    pub fn discardAttribution(self: *SmartBan, torrent_id: u32, piece_index: u32, piece_buf: []const u8) void {
        if (self.pending_attributions.fetchRemove(attributionKey(torrent_id, piece_index, piece_buf))) |removed| {
            removed.value.deinit(self.allocator);
        }
    }

    /// Whether this peer sent every block of the piece, so that nobody else
    /// can be the reason if the hash is wrong. Call it before `onPieceFailed`.
    pub fn sentAlone(self: *const SmartBan, torrent_id: u32, piece_index: u32, piece_buf: []const u8, address: net.Address) bool {
        const attribution = self.pending_attributions.get(attributionKey(torrent_id, piece_index, piece_buf)) orelse return true;
        switch (attribution) {
            .mixed => return false,
            .uniform => |one| {
                if (one.count == 0) return true;
                const from = one.source.addressOf() orelse return false;
                return from.eql(address);
            },
        }
    }

    /// Whether the piece was wrong the last time. While several peers share it,
    /// it may be wrong every time, and nobody knows because of whom. When one
    /// peer sends it alone, it is either right, and the bad blocks from before
    /// are known, or that peer is to blame.
    pub fn hasFailed(self: *const SmartBan, torrent_id: u32, piece_index: u32, block_count: u32) bool {
        if (self.records.count() == 0) return false;
        for (0..block_count) |i| {
            const block = std.math.cast(u16, i) orelse return false;
            if (self.records.contains(.{ .torrent_id = torrent_id, .piece_index = piece_index, .block_index = block })) return true;
        }
        return false;
    }

    /// Called when a piece fails hash verification.  Computes per-block
    /// SHA-1 digests from the corrupt piece buffer and stores records
    /// keyed by (torrent_id, piece_index, block_index).  The attribution
    /// snapshot for this piece is consumed.
    pub fn onPieceFailed(
        self: *SmartBan,
        torrent_id: u32,
        piece_index: u32,
        piece_buf: []const u8,
        block_size: u32,
    ) !void {
        const key = attributionKey(torrent_id, piece_index, piece_buf);
        const attribution = self.pending_attributions.fetchRemove(key) orelse return;
        defer attribution.value.deinit(self.allocator);

        var offset: usize = 0;
        var block_index: u16 = 0;
        while (offset < piece_buf.len) : (block_index += 1) {
            if (block_index >= attribution.value.len()) break;
            const remaining = piece_buf.len - offset;
            const this_len = @min(@as(usize, @intCast(block_size)), remaining);

            const peer_addr = attribution.value.addressAt(block_index) orelse {
                offset += this_len;
                continue;
            };

            var digest: [20]u8 = undefined;
            Sha1.hash(piece_buf[offset .. offset + this_len], &digest, .{});

            const bkey = BlockKey{
                .torrent_id = torrent_id,
                .piece_index = piece_index,
                .block_index = block_index,
            };

            // If a record already exists (piece failed multiple times from
            // the same peer), check whether this peer's block hash differs
            // from last time.  If yes, the peer is actively corrupting —
            // return true so the caller can ban immediately.  For now we
            // simply overwrite; the on-pass comparison catches the bad peer
            // definitively.
            try self.records.put(bkey, .{
                .peer_address = peer_addr,
                .digest = digest,
            });

            offset += this_len;
        }
    }

    /// Called when a piece passes hash verification.  Compares per-block
    /// digests from the verified buffer against any stored records from a
    /// prior failure of this piece.  Returns a list of peer addresses that
    /// sent mismatching blocks (these should be banned).  Caller owns the
    /// returned slice.  The attribution snapshot for this piece is also
    /// consumed (no longer needed since the piece is now verified).
    pub fn onPiecePassed(
        self: *SmartBan,
        torrent_id: u32,
        piece_index: u32,
        piece_buf: []const u8,
        block_size: u32,
    ) ![]net.Address {
        // Always consume the attribution for the current (passing) piece.
        self.discardAttribution(torrent_id, piece_index, piece_buf);

        // Look up stored records for this piece.
        var bad_peers = std.ArrayList(net.Address).empty;
        errdefer bad_peers.deinit(self.allocator);

        // We need to iterate all records for this piece.  Since AutoHashMap
        // doesn't support prefix lookup, we scan all entries.  In practice
        // the records map only grows when pieces fail, and entries are
        // removed on successful comparison, so this is small.
        var keys_to_remove = std.ArrayList(BlockKey).empty;
        defer keys_to_remove.deinit(self.allocator);

        var it = self.records.iterator();
        while (it.next()) |entry| {
            const bkey = entry.key_ptr.*;
            if (bkey.torrent_id != torrent_id or bkey.piece_index != piece_index) continue;

            const block_offset = @as(usize, bkey.block_index) * @as(usize, block_size);
            if (block_offset >= piece_buf.len) {
                try keys_to_remove.append(self.allocator, bkey);
                continue;
            }
            const remaining = piece_buf.len - block_offset;
            const this_len = @min(@as(usize, @intCast(block_size)), remaining);

            var actual: [20]u8 = undefined;
            Sha1.hash(piece_buf[block_offset .. block_offset + this_len], &actual, .{});

            if (!std.mem.eql(u8, &actual, &entry.value_ptr.digest)) {
                // Different hash -- the peer that sent this block in the
                // failed download corrupted it.  Record for banning.
                try bad_peers.append(self.allocator, entry.value_ptr.peer_address);
            }

            try keys_to_remove.append(self.allocator, bkey);
        }

        for (keys_to_remove.items) |k| {
            _ = self.records.remove(k);
        }

        return bad_peers.toOwnedSlice(self.allocator);
    }

    /// Free all entries (records + pending attributions) for a specific
    /// torrent.  Call when a torrent is removed or becomes a seed.
    pub fn clearTorrent(self: *SmartBan, torrent_id: u32) void {
        // Remove all records for this torrent
        var rkeys = std.ArrayList(BlockKey).empty;
        defer rkeys.deinit(self.allocator);

        var rit = self.records.iterator();
        while (rit.next()) |entry| {
            if (entry.key_ptr.torrent_id == torrent_id) {
                rkeys.append(self.allocator, entry.key_ptr.*) catch continue;
            }
        }
        for (rkeys.items) |k| _ = self.records.remove(k);

        // Free and remove all pending attributions for this torrent
        var pkeys = std.ArrayList(AttributionKey).empty;
        defer pkeys.deinit(self.allocator);

        var pit = self.pending_attributions.iterator();
        while (pit.next()) |entry| {
            if (entry.key_ptr.torrent_id == torrent_id) {
                pkeys.append(self.allocator, entry.key_ptr.*) catch continue;
            }
        }
        for (pkeys.items) |k| {
            if (self.pending_attributions.fetchRemove(k)) |removed| {
                removed.value.deinit(self.allocator);
            }
        }
    }

    /// Returns the number of stored block records (for tests/observability).
    pub fn recordCount(self: *const SmartBan) usize {
        return self.records.count();
    }

    /// Returns the number of pending attribution entries (for tests/observability).
    pub fn pendingAttributionCount(self: *const SmartBan) usize {
        return self.pending_attributions.count();
    }

    fn attributionKey(torrent_id: u32, piece_index: u32, piece_buf: []const u8) AttributionKey {
        return .{
            .torrent_id = torrent_id,
            .piece_index = piece_index,
            .piece_buf_addr = @intFromPtr(piece_buf.ptr),
        };
    }
};

// ── Tests ─────────────────────────────────────────────────

test "smart ban: records and matches block hashes for failed then passed piece" {
    const testing = std.testing;
    const alloc = testing.allocator;

    var sb = SmartBan.init(alloc);
    defer sb.deinit();

    const block_size: u32 = 16;
    const piece_size: usize = 64; // 4 blocks of 16 bytes
    var piece_bad: [piece_size]u8 = undefined;
    var piece_good: [piece_size]u8 = undefined;
    @memset(&piece_bad, 0);
    @memset(&piece_good, 0);
    // Block 2 was corrupted by peer A in the failed download
    @memset(piece_bad[32..48], 0xFF);

    const peer_a = try net.Address.parseIp4("1.2.3.4", 0);
    const peer_b = try net.Address.parseIp4("5.6.7.8", 0);

    // Snapshot attribution: block 0,2 from peer A; block 1,3 from peer B
    const attr = try alloc.alloc(?net.Address, 4);
    attr[0] = peer_a;
    attr[1] = peer_b;
    attr[2] = peer_a;
    attr[3] = peer_b;
    try sb.snapshotAttribution(1, 5, piece_bad[0..], attr);

    // Piece fails
    try sb.onPieceFailed(1, 5, piece_bad[0..], block_size);
    try testing.expectEqual(@as(usize, 4), sb.recordCount());
    try testing.expectEqual(@as(usize, 0), sb.pendingAttributionCount());

    // Snapshot attribution again for the re-download (all from peer B)
    const attr2 = try alloc.alloc(?net.Address, 4);
    attr2[0] = peer_b;
    attr2[1] = peer_b;
    attr2[2] = peer_b;
    attr2[3] = peer_b;
    try sb.snapshotAttribution(1, 5, piece_good[0..], attr2);

    // Piece passes -- check that peer A is identified
    const bad = try sb.onPiecePassed(1, 5, piece_good[0..], block_size);
    defer alloc.free(bad);

    // Peers that sent different data in the failed download are banned.
    // In the bad download: block 0 (peer A, hash(zeros)), block 1 (B, zeros),
    // block 2 (A, 0xFFs), block 3 (B, zeros).
    // In the good download: all zeros.
    // So block 2 differs -> peer A is banned.
    // Blocks 0, 1, 3 match -> no ban.
    try testing.expectEqual(@as(usize, 1), bad.len);
    try testing.expect(bad[0].eql(peer_a));

    try testing.expectEqual(@as(usize, 0), sb.recordCount());
    try testing.expectEqual(@as(usize, 0), sb.pendingAttributionCount());
}

test "smart ban: returns empty when piece passes without prior failure" {
    const testing = std.testing;
    const alloc = testing.allocator;

    var sb = SmartBan.init(alloc);
    defer sb.deinit();

    var piece: [32]u8 = undefined;
    @memset(&piece, 0);

    // No attribution snapshot, no prior failure
    const bad = try sb.onPiecePassed(1, 5, piece[0..], 16);
    defer alloc.free(bad);
    try testing.expectEqual(@as(usize, 0), bad.len);
}

test "smart ban: clearTorrent removes all entries for torrent" {
    const testing = std.testing;
    const alloc = testing.allocator;

    var sb = SmartBan.init(alloc);
    defer sb.deinit();

    const peer = try net.Address.parseIp4("1.2.3.4", 0);
    const attr = try alloc.alloc(?net.Address, 2);
    attr[0] = peer;
    attr[1] = peer;
    var piece: [32]u8 = undefined;
    @memset(&piece, 0);
    try sb.snapshotAttribution(1, 0, piece[0..], attr);
    try sb.onPieceFailed(1, 0, piece[0..], 16);
    try testing.expectEqual(@as(usize, 2), sb.recordCount());

    // Attribution for a different torrent
    const attr2 = try alloc.alloc(?net.Address, 2);
    attr2[0] = peer;
    attr2[1] = peer;
    try sb.snapshotAttribution(2, 0, piece[0..], attr2);
    try testing.expectEqual(@as(usize, 1), sb.pendingAttributionCount());

    sb.clearTorrent(1);
    try testing.expectEqual(@as(usize, 0), sb.recordCount());
    try testing.expectEqual(@as(usize, 1), sb.pendingAttributionCount());

    sb.clearTorrent(2);
    try testing.expectEqual(@as(usize, 0), sb.pendingAttributionCount());
}

test "smart ban: null block_peer entries are skipped (web seed)" {
    const testing = std.testing;
    const alloc = testing.allocator;

    var sb = SmartBan.init(alloc);
    defer sb.deinit();

    const peer = try net.Address.parseIp4("1.2.3.4", 0);
    // Block 0 from web seed (null), block 1 from peer
    const attr = try alloc.alloc(?net.Address, 2);
    attr[0] = null;
    attr[1] = peer;
    var piece: [32]u8 = undefined;
    @memset(&piece, 0);
    try sb.snapshotAttribution(1, 0, piece[0..], attr);
    try sb.onPieceFailed(1, 0, piece[0..], 16);
    // Only 1 record (block 1); the null block was skipped.
    try testing.expectEqual(@as(usize, 1), sb.recordCount());
}

test "smart ban: snapshotAttribution replaces existing entry" {
    const testing = std.testing;
    const alloc = testing.allocator;

    var sb = SmartBan.init(alloc);
    defer sb.deinit();

    const peer = try net.Address.parseIp4("1.2.3.4", 0);

    const attr1 = try alloc.alloc(?net.Address, 2);
    attr1[0] = peer;
    attr1[1] = peer;
    var piece: [32]u8 = undefined;
    @memset(&piece, 0);
    try sb.snapshotAttribution(1, 0, piece[0..], attr1);

    const attr2 = try alloc.alloc(?net.Address, 3);
    attr2[0] = peer;
    attr2[1] = peer;
    attr2[2] = peer;
    try sb.snapshotAttribution(1, 0, piece[0..], attr2);

    try testing.expectEqual(@as(usize, 1), sb.pendingAttributionCount());
}

test "smart ban: same piece overlapping hash jobs keep independent attribution" {
    const testing = std.testing;
    const alloc = testing.allocator;

    var sb = SmartBan.init(alloc);
    defer sb.deinit();

    const corrupt_peer = try net.Address.parseIp4("1.2.3.4", 0);
    const honest_peer = try net.Address.parseIp4("5.6.7.8", 0);

    var failed_piece: [32]u8 = undefined;
    var passing_piece: [32]u8 = undefined;
    @memset(&failed_piece, 0);
    @memset(&passing_piece, 0);
    @memset(failed_piece[16..32], 0xCC);

    const failed_attr = try alloc.alloc(?net.Address, 2);
    failed_attr[0] = honest_peer;
    failed_attr[1] = corrupt_peer;
    try sb.snapshotAttribution(1, 0, failed_piece[0..], failed_attr);

    const passing_attr = try alloc.alloc(?net.Address, 2);
    passing_attr[0] = honest_peer;
    passing_attr[1] = honest_peer;
    try sb.snapshotAttribution(1, 0, passing_piece[0..], passing_attr);

    try testing.expectEqual(@as(usize, 2), sb.pendingAttributionCount());

    try sb.onPieceFailed(1, 0, failed_piece[0..], 16);
    try testing.expectEqual(@as(usize, 1), sb.pendingAttributionCount());

    const bad = try sb.onPiecePassed(1, 0, passing_piece[0..], 16);
    defer alloc.free(bad);

    try testing.expectEqual(@as(usize, 1), bad.len);
    try testing.expect(bad[0].eql(corrupt_peer));
    try testing.expectEqual(@as(usize, 0), sb.pendingAttributionCount());
    try testing.expectEqual(@as(usize, 0), sb.recordCount());
}

test "a peer sent a piece alone only if every block is from it" {
    const allocator = std.testing.allocator;
    var sb = SmartBan.init(allocator);
    defer sb.deinit();
    const a = try net.Address.parseIp4("10.0.0.1", 6881);
    const b = try net.Address.parseIp4("10.0.0.2", 6881);
    const cases = [_]struct { peers: [2]?net.Address, alone: bool }{
        .{ .peers = .{ a, a }, .alone = true },
        .{ .peers = .{ b, a }, .alone = false },
        .{ .peers = .{ null, a }, .alone = false },
    };
    const buf: [32 * 1024]u8 = @splat(0);
    for (cases, 0..) |case, i| {
        const piece: u32 = @intCast(i);
        try sb.snapshotAttribution(0, piece, &buf, try allocator.dupe(?net.Address, &case.peers));
        try std.testing.expectEqual(case.alone, sb.sentAlone(0, piece, &buf, a));
    }
    try std.testing.expect(sb.sentAlone(0, 9, &buf, a));
}

test "smart ban: uniform pieces need no allocation once the map is warm" {
    const testing = std.testing;
    var fail = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 1 });
    var sb = SmartBan.init(fail.allocator());
    defer sb.deinit();
    try sb.pending_attributions.ensureTotalCapacity(2);

    const addr = net.Address.initIp6(@splat(1), 8080, 0, 42);
    const other = net.Address.initIp6(@splat(1), 8080, 0, 43);
    const buf = "piece";
    var sources: [64]Delivery = @splat(.from(addr));
    try sb.snapshotDeliveries(0, 1, buf, &sources);
    try testing.expect(sb.sentAlone(0, 1, buf, addr));
    try testing.expect(!sb.sentAlone(0, 1, buf, other));
    try testing.expectEqual(1, fail.alloc_index);

    // On a failed replacement we cannot assume the whole piece is
    // attributable to the last sender, or keep the old snapshot.
    sources[0] = .from(other);
    try testing.expectError(error.OutOfMemory, sb.snapshotDeliveries(0, 1, buf, &sources));
    try testing.expect(!sb.sentAlone(0, 1, buf, addr));
    sb.discardAttribution(0, 1, buf);
    try testing.expectEqual(0, sb.pendingAttributionCount());
}

test "smart ban: mixed snapshot owns compact scoped endpoints and skips unknown blocks" {
    const testing = std.testing;
    var fail = testing.FailingAllocator.init(testing.allocator, .{});
    var sb = SmartBan.init(fail.allocator());
    defer sb.deinit();
    try sb.pending_attributions.ensureTotalCapacity(2);

    const a = net.Address.initIp6(@splat(1), 8080, 0, 42);
    const b = net.Address.initIp6(@splat(1), 8080, 0, 43);
    var sources = [_]Delivery{ .from(a), .unknown, .from(b) };
    const before = fail.allocated_bytes;
    try sb.snapshotDeliveries(0, 2, "abc", &sources);
    try testing.expectEqual(@sizeOf(Delivery) * sources.len, fail.allocated_bytes - before);
    @memset(&sources, .unknown);
    try testing.expect(!sb.sentAlone(0, 2, "abc", a));
    try sb.onPieceFailed(0, 2, "abc", 1);
    try testing.expectEqual(0, sb.pendingAttributionCount());
    try testing.expectEqual(2, sb.recordCount());
    try testing.expect(a.eql(sb.records.get(.{ .torrent_id = 0, .piece_index = 2, .block_index = 0 }).?.peer_address));
    try testing.expect(b.eql(sb.records.get(.{ .torrent_id = 0, .piece_index = 2, .block_index = 2 }).?.peer_address));
}
