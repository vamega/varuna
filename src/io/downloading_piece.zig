const std = @import("std");

const net = @import("net_compat");
const block_size = @import("../torrent/blocks.zig").default_block_size;

/// Per-block state in a DownloadingPiece.
pub const BlockState = enum(u2) {
    /// No peer has claimed or received this block.
    none,
    /// A peer has sent a REQUEST for this block.
    requested,
    /// A peer has delivered a valid PIECE message for this block.
    received,
};

/// Per-block metadata: tracks which peer owns (requested or received) each block.
pub const BlockInfo = struct {
    state: BlockState = .none,
    /// Peer slot that requested or received this block. Used by the
    /// picker for live tracking (`releaseBlocksForPeer`,
    /// `attributedCountForPeer`, etc.). NOT used for smart-ban
    /// attribution — that needs the address (slot indices reuse on
    /// peer churn). See Delivery below.
    peer_slot: u16 = 0,
    /// In the endgame, the second peer that was asked for this block and has
    /// not answered yet. Only set while `state` is `.requested`.
    second_slot: ?u16 = null,
};

const Delivery = @import("../net/smart_ban.zig").Delivery;

/// Shared per-piece download state.  Multiple peers can reference the same
/// DownloadingPiece to contribute blocks concurrently.  All access is
/// single-threaded (event loop) so no synchronisation is required.
pub const DownloadingPiece = struct {
    piece_index: u32,
    torrent_id: u32,
    /// Shared piece buffer; all participating peers write into this.
    buf: []u8,
    /// Per-block state and peer attribution.
    block_infos: []BlockInfo,
    /// Initialized only for received blocks. Keep request scans dense.
    deliveries: []Delivery,
    first_free: u16 = 0,
    /// Charged once on publication in the event loop's piece registry.
    assembly_bytes: ?*usize = null,

    /// A typical piece has at most three holders. Remember the slots that
    /// ever held it, including prefetch. Always check the pointer on use.
    /// More distinct slots (churn or endgame) trigger a full scan.
    holders: [4]u16 = undefined,
    holder_count: u8 = 0,
    blocks_total: u16,
    blocks_received: u16 = 0,
    blocks_requested: u16 = 0,
    /// Number of peers currently referencing this DownloadingPiece
    /// (via `downloading_piece` or `next_downloading_piece`).
    peer_count: u16 = 0,
    /// Second at which the download of this piece began.
    started_at: i64 = 0,
    /// The piece was wrong before. Only one peer at a time may work on it, so
    /// that it is clear who sent the bad blocks.
    one_peer_only: bool = false,

    pub fn noteHolder(self: *DownloadingPiece, slot: u16) void {
        if (self.holder_count > self.holders.len) return;
        for (self.holders[0..self.holder_count]) |old| if (old == slot) return;
        if (self.holder_count < self.holders.len) self.holders[self.holder_count] = slot;
        self.holder_count += 1;
    }

    pub fn deliveredAddress(self: *const DownloadingPiece, index: usize) ?net.Address {
        if (self.block_infos[index].state != .received) return null;
        return self.deliveries[index].addressOf();
    }

    /// A peer begins to work on this piece. If it has to be from one peer, the
    /// blocks from others are forgotten. Returns how many these were.
    pub fn addPeer(self: *DownloadingPiece, address: net.Address) u16 {
        self.peer_count += 1;
        if (!self.one_peer_only) return 0;
        var forgotten: u16 = 0;
        for (self.block_infos, 0..) |*bi, i| {
            if (bi.state != .received) continue;
            if (self.deliveredAddress(i)) |source| if (source.eql(address)) continue;
            bi.* = .{};
            self.first_free = @min(self.first_free, @as(u16, @intCast(i)));
            forgotten += 1;
        }
        self.blocks_received -= forgotten;
        self.blocks_requested -= forgotten;
        return forgotten;
    }

    /// Return the index of the next unrequested block, or null if all
    /// blocks have been requested or received.
    pub fn nextUnrequestedBlock(self: *const DownloadingPiece) ?u16 {
        if (self.first_free == self.blocks_total) return null;
        return self.first_free;
    }

    fn advanceCursor(self: *DownloadingPiece, index: u16) void {
        if (index != self.first_free) return;
        while (self.first_free < self.blocks_total and self.block_infos[self.first_free].state != .none)
            self.first_free += 1;
    }

    /// Mark a block as requested by a peer.  Returns true if the block
    /// was previously unrequested (.none), false otherwise.
    pub fn markBlockRequested(self: *DownloadingPiece, block_index: u16, peer_slot: u16) bool {
        if (block_index >= self.blocks_total) return false;
        const bi = &self.block_infos[block_index];
        if (bi.state != .none) return false;
        bi.state = .requested;
        bi.peer_slot = peer_slot;
        self.blocks_requested += 1;
        self.advanceCursor(block_index);
        return true;
    }

    /// Mark a block as received.  Writes the block data into the shared
    /// buffer.  Returns true if this block was not yet received (first
    /// delivery wins), false for duplicates and for anything but the exact
    /// bytes of the block.
    ///
    /// Capture the endpoint now, before the slot can be reused.
    pub fn markBlockReceived(
        self: *DownloadingPiece,
        block_index: u16,
        peer_slot: u16,
        peer_address: net.Address,
        block_offset: u32,
        block_data: []const u8,
    ) bool {
        if (block_index >= self.blocks_total) return false;
        const bi = &self.block_infos[block_index];
        if (bi.state == .received) return false; // duplicate
        if (block_offset / block_size != block_index) return false;
        if (!isWholeBlock(self.buf.len, block_offset, block_data.len)) return false;
        @memcpy(self.buf[block_offset..][0..block_data.len], block_data);
        if (bi.state == .none) {
            // Was unrequested (e.g. unsolicited block) -- count it as requested too
            self.blocks_requested += 1;
        }
        bi.state = .received;
        bi.peer_slot = peer_slot;
        bi.second_slot = null;
        self.deliveries[block_index] = .from(peer_address);
        self.advanceCursor(block_index);
        self.blocks_received += 1;
        return true;
    }

    /// Returns true when every block in the piece has been received.
    pub fn isComplete(self: *const DownloadingPiece) bool {
        return self.blocks_received >= self.blocks_total;
    }

    /// Release all blocks owned by a specific peer (requested but not
    /// yet received).  Used when a peer is choked, disconnects, or is
    /// removed.  Already-received blocks are kept. A block that a second
    /// peer still owes us stays requested, from that peer.
    /// Returns how many blocks it owed us.
    pub fn releaseBlocksForPeer(self: *DownloadingPiece, peer_slot: u16) u16 {
        var count: u16 = 0;
        for (0..self.block_infos.len) |i| count += @intFromBool(self.releaseBlock(@intCast(i), peer_slot));
        return count;
    }

    /// Release one block. Returns false if it is not requested from this peer.
    pub fn releaseBlock(self: *DownloadingPiece, block_index: u32, peer_slot: u16) bool {
        if (block_index >= self.blocks_total) return false;
        const bi = &self.block_infos[block_index];
        if (bi.state != .requested) return false;
        if (bi.second_slot) |second| {
            if (bi.peer_slot == peer_slot) bi.peer_slot = second else if (second != peer_slot) return false;
            bi.second_slot = null;
            return true;
        }
        if (bi.peer_slot != peer_slot) return false;
        bi.state = .none;
        self.first_free = @min(self.first_free, @as(u16, @intCast(block_index)));
        bi.peer_slot = 0;
        if (self.blocks_requested > 0) self.blocks_requested -= 1;
        return true;
    }

    /// Returns the count of blocks in .none state (available for requesting).
    pub fn unrequestedCount(self: *const DownloadingPiece) u16 {
        return self.blocks_total - self.blocks_requested;
    }

    /// Returns the count of blocks currently requested by a specific peer.
    pub fn requestedCountForPeer(self: *const DownloadingPiece, peer_slot: u16) u16 {
        var count: u16 = 0;
        for (self.block_infos) |bi| {
            if (bi.peer_slot == peer_slot and bi.state == .requested) count += 1;
        }
        return count;
    }

    /// Returns the count of blocks attributed to a specific peer in any
    /// non-`.none` state (requested *or* received). Used by the
    /// multi-source picker as the "fair share" bound: a peer should
    /// not claim more blocks than its share of `blocks_total /
    /// peer_count`. Counts all attributed blocks (not just in-flight)
    /// because `.received` blocks still represent work done by this
    /// peer — the downloader shouldn't keep claiming blocks for a peer
    /// that has already pulled its share.
    pub fn attributedCountForPeer(self: *const DownloadingPiece, peer_slot: u16) u16 {
        var count: u16 = 0;
        for (self.block_infos) |bi| {
            if (bi.peer_slot == peer_slot and bi.state != .none) count += 1;
        }
        return count;
    }

    /// A block that `peer_slot` may be asked for although another peer owes
    /// it to us: only one has been asked, and it is not this one. The last
    /// such block, because peers answer in order, so that is the one that
    /// would take the longest.
    pub fn nextStealableBlock(self: *const DownloadingPiece, peer_slot: u16) ?u16 {
        var i = self.block_infos.len;
        while (i > 0) {
            i -= 1;
            const bi = self.block_infos[i];
            if (bi.state == .requested and bi.second_slot == null and bi.peer_slot != peer_slot) return @intCast(i);
        }
        return null;
    }

    /// Record that a second peer was asked for a block.
    pub fn markBlockStolen(self: *DownloadingPiece, block_index: u16, peer_slot: u16) void {
        const bi = &self.block_infos[block_index];
        std.debug.assert(bi.state == .requested and bi.second_slot == null and bi.peer_slot != peer_slot);
        bi.second_slot = peer_slot;
    }

    /// The peers that were asked for a block and have not answered yet.
    pub fn askedPeers(self: *const DownloadingPiece, block_index: u16) [2]?u16 {
        if (block_index >= self.blocks_total) return .{ null, null };
        const bi = self.block_infos[block_index];
        if (bi.state != .requested) return .{ null, null };
        return .{ bi.peer_slot, bi.second_slot };
    }
};

/// Whether a peer sent all bytes of one block and no others. More would cover the
/// blocks of other peers, who then get the blame. With fewer, the piece would
/// keep bytes that nobody sent.
pub fn isWholeBlock(piece_len: usize, block_offset: u32, data_len: usize) bool {
    if (block_offset % block_size != 0 or block_offset >= piece_len) return false;
    return data_len == @min(block_size, piece_len - block_offset);
}

/// Composite key for the downloading_pieces registry.
pub const DownloadingPieceKey = struct {
    torrent_id: u32,
    piece_index: u32,
};

/// HashMap context for DownloadingPieceKey (used by std.HashMapUnmanaged).
pub const DownloadingPieceContext = struct {
    pub fn hash(_: DownloadingPieceContext, key: DownloadingPieceKey) u64 {
        var h = std.hash.Wyhash.init(0);
        h.update(std.mem.asBytes(&key.torrent_id));
        h.update(std.mem.asBytes(&key.piece_index));
        return h.final();
    }

    pub fn eql(_: DownloadingPieceContext, a: DownloadingPieceKey, b: DownloadingPieceKey) bool {
        return a.torrent_id == b.torrent_id and a.piece_index == b.piece_index;
    }
};

pub const DownloadingPieceMap = std.HashMapUnmanaged(
    DownloadingPieceKey,
    *DownloadingPiece,
    DownloadingPieceContext,
    std.hash_map.default_max_load_percentage,
);

// The header and both columns die together. Only the payload can move
// on to the hasher. The wire block count is u16, even on 32-bit targets.
const MetadataLayout = struct {
    deliveries_offset: usize,
    size: usize,

    fn init(count: u16) MetadataLayout {
        const end = @sizeOf(DownloadingPiece) + @as(usize, count) * @sizeOf(BlockInfo);
        const offset = std.mem.alignForward(usize, end, @alignOf(Delivery));
        return .{
            .deliveries_offset = offset,
            .size = offset + @as(usize, count) * @sizeOf(Delivery),
        };
    }
};

comptime {
    std.debug.assert(@alignOf(DownloadingPiece) >= @max(@alignOf(BlockInfo), @alignOf(Delivery)));
}

const Metadata = []align(@alignOf(DownloadingPiece)) u8;

/// Only the event loop touches idle storage. A hit is still an exact
/// allocation from the loop's allocator, so every error path can free it.
pub const DownloadPool = struct {
    // One spare for each power of two from 1 to 256 blocks. A handoff
    // typically precedes the next piece assignment on the same loop.
    metadata: [9]?Metadata = @splat(null),

    // Index idle buffers by exact length. Keep links out of the payload so
    // taking a cold piece never touches its data or exposes pool pointers.
    bins: [max_shift - min_shift + 1]Bin = @splat(.{}),
    payloads: [empty][*]u8 = undefined,
    next: [empty]u16 = undefined,
    unused: u16 = empty,
    payload_count: u16 = 0,
    retained_bytes: usize = 0,
    trim_at: i64 = 0,

    payload_hits: u64 = 0,
    payload_misses: u64 = 0,
    payload_discards: u64 = 0,

    const min_shift = 14;
    const max_shift = 23;
    pub const payload_limit = 16 << 20;
    const empty = 256;
    const Bin = struct {
        head: u16 = empty,
        count: u16 = 0,
        low: u16 = 0,
    };

    fn bin(self: *DownloadPool, size: usize) ?*Bin {
        if (size < 1 << min_shift or size > 1 << max_shift or !std.math.isPowerOfTwo(size)) return null;
        return &self.bins[@ctz(size) - min_shift];
    }

    fn takePayload(self: *DownloadPool, size: usize) ?[]u8 {
        const b = self.bin(size) orelse return null;
        if (b.head == empty) return null;
        const i = b.head;
        b.head = self.next[i];
        b.count -= 1;
        b.low = @min(b.low, b.count);
        self.next[i] = self.unused;
        self.unused = i;
        self.payload_count -= 1;
        self.retained_bytes -= size;
        return self.payloads[i][0..size];
    }

    /// Only after all the file spans have completed.
    pub fn releasePayload(self: *DownloadPool, allocator: std.mem.Allocator, buf: []u8) void {
        const b = self.bin(buf.len) orelse return allocator.free(buf);
        if (self.payload_count == self.payloads.len or self.retained_bytes + buf.len > payload_limit) {
            self.payload_discards +|= 1;
            return allocator.free(buf);
        }

        // With no recycled indices, all indices below payload_count are in use.
        const i = if (self.unused == empty) self.payload_count else self.unused;
        if (self.unused != empty) self.unused = self.next[i];
        self.payloads[i] = buf.ptr;
        self.next[i] = b.head;
        b.head = i;
        b.count += 1;
        self.payload_count += 1;
        self.retained_bytes += buf.len;
    }

    /// Keep a burst's capacity for at least one full interval. The smallest
    /// idle count seen since the last sample is the capacity we could spare.
    pub fn trim(self: *DownloadPool, allocator: std.mem.Allocator, now: i64) void {
        if (now < self.trim_at) return;
        self.trim_at = now + 5;
        for (&self.bins, min_shift..) |*b, shift| {
            const size = @as(usize, 1) << @intCast(shift);
            const spare = b.low;
            for (0..spare) |_| allocator.free(self.takePayload(size).?);
            b.low = b.count;
        }
    }

    pub fn clearPayloads(self: *DownloadPool, allocator: std.mem.Allocator) void {
        for (&self.bins, min_shift..) |*b, shift| {
            const size = @as(usize, 1) << @intCast(shift);
            while (b.count != 0) allocator.free(self.takePayload(size).?);
        }
        self.unused = empty;
        self.trim_at = 0;
    }

    fn slot(self: *DownloadPool, blocks: u16) ?*?Metadata {
        if (blocks == 0 or !std.math.isPowerOfTwo(blocks)) return null;
        const index = @ctz(blocks);
        if (index >= self.metadata.len) return null;
        return &self.metadata[index];
    }

    fn takeMetadata(self: *DownloadPool, blocks: u16) ?Metadata {
        const spare = self.slot(blocks) orelse return null;
        const bytes = spare.*;
        spare.* = null;
        return bytes;
    }

    /// The payload has moved to the hasher or the disk writer.
    pub fn releaseMetadata(self: *DownloadPool, allocator: std.mem.Allocator, dp: *DownloadingPiece) void {
        const spare = self.slot(dp.blocks_total);
        const bytes = detachMetadata(dp);
        if (spare) |entry| {
            if (entry.* == null) {
                entry.* = bytes;
                return;
            }
        }
        allocator.free(bytes);
    }

    pub fn deinit(self: *DownloadPool, allocator: std.mem.Allocator) void {
        self.clearPayloads(allocator);
        for (self.metadata) |maybe| if (maybe) |bytes| allocator.free(bytes);
        self.* = .{};
    }
};

pub fn createDownloadingPiece(
    allocator: std.mem.Allocator,
    piece_index: u32,
    torrent_id: u32,
    piece_size: u32,
    block_count: u16,
) !*DownloadingPiece {
    return createPiece(allocator, null, piece_index, torrent_id, piece_size, block_count);
}

pub fn createPiece(
    allocator: std.mem.Allocator,
    pool: ?*DownloadPool,
    piece_index: u32,
    torrent_id: u32,
    piece_size: u32,
    block_count: u16,
) !*DownloadingPiece {
    const payload = if (pool) |p| p.takePayload(piece_size) else null;
    // Trimming and shutdown also call takePayload, but never request a piece.
    if (pool) |p| {
        if (payload != null) p.payload_hits +|= 1 else p.payload_misses +|= 1;
    }
    const buf = payload orelse try allocator.alloc(u8, piece_size);
    errdefer allocator.free(buf);
    const layout = MetadataLayout.init(block_count);
    const recycled = if (pool) |p| p.takeMetadata(block_count) else null;
    const bytes = recycled orelse try allocator.alignedAlloc(u8, .of(DownloadingPiece), layout.size);
    const dp: *DownloadingPiece = @ptrCast(bytes.ptr);
    const infos: [*]BlockInfo = @ptrCast(bytes[@sizeOf(DownloadingPiece)..].ptr);
    const block_infos = infos[0..block_count];
    const deliveries: []Delivery = @alignCast(std.mem.bytesAsSlice(Delivery, bytes[layout.deliveries_offset..]));
    @memset(block_infos, BlockInfo{});
    dp.* = .{
        .piece_index = piece_index,
        .torrent_id = torrent_id,
        .buf = buf,
        .block_infos = block_infos,
        .deliveries = deliveries,
        .blocks_total = block_count,
    };
    return dp;
}

/// Release the piece metadata.  The piece buffer
/// (dp.buf) is NOT freed here because it may have been handed off to
/// the hasher.  The caller is responsible for freeing buf when appropriate.
pub fn destroyDownloadingPiece(allocator: std.mem.Allocator, dp: *DownloadingPiece) void {
    allocator.free(detachMetadata(dp));
}

fn detachMetadata(dp: *DownloadingPiece) Metadata {
    if (dp.assembly_bytes) |bytes| bytes.* -= dp.buf.len;
    const bytes: [*]align(@alignOf(DownloadingPiece)) u8 = @ptrCast(dp);
    return bytes[0..MetadataLayout.init(dp.blocks_total).size];
}

/// Destroy a DownloadingPiece AND free its piece buffer.  Use this when
/// the piece is being abandoned (no hasher submission).
pub fn destroyDownloadingPieceFull(allocator: std.mem.Allocator, dp: *DownloadingPiece) void {
    allocator.free(dp.buf);
    destroyDownloadingPiece(allocator, dp);
}

/// Sentinel address for tests that don't care about per-peer
/// attribution. Real callers (`protocol.processMessage`) pass the
/// peer's actual `peer.address`.
const test_address = net.Address.initIp4(.{ 0, 0, 0, 0 }, 0);

// ── Unit tests ──────────────────────────────────────────

const testing = std.testing;
const test_block: [block_size]u8 = @splat(0xab);

test "nextUnrequestedBlock returns first unrequested" {
    const allocator = testing.allocator;
    const dp = try createDownloadingPiece(allocator, 0, 0, 64 * 1024, 4);
    defer destroyDownloadingPieceFull(allocator, dp);

    try testing.expectEqual(@as(?u16, 0), dp.nextUnrequestedBlock());

    _ = dp.markBlockRequested(0, 10);
    try testing.expectEqual(@as(?u16, 1), dp.nextUnrequestedBlock());

    _ = dp.markBlockRequested(1, 10);
    _ = dp.markBlockRequested(2, 10);
    try testing.expectEqual(@as(?u16, 3), dp.nextUnrequestedBlock());

    _ = dp.markBlockRequested(3, 10);
    try testing.expectEqual(@as(?u16, null), dp.nextUnrequestedBlock());
}

test "markBlockReceived writes data and increments counter" {
    const allocator = testing.allocator;
    const dp = try createDownloadingPiece(allocator, 0, 0, 2 * block_size, 2);
    defer destroyDownloadingPieceFull(allocator, dp);

    _ = dp.markBlockRequested(0, 5);
    const ok = dp.markBlockReceived(0, 5, test_address, 0, &test_block);
    try testing.expect(ok);
    try testing.expectEqual(@as(u16, 1), dp.blocks_received);
    try testing.expectEqualSlices(u8, &test_block, dp.buf[0..block_size]);
    try testing.expectEqual(BlockState.received, dp.block_infos[0].state);
}

test "markBlockReceived rejects duplicate" {
    const allocator = testing.allocator;
    const dp = try createDownloadingPiece(allocator, 0, 0, 2 * block_size, 2);
    defer destroyDownloadingPieceFull(allocator, dp);

    _ = dp.markBlockRequested(0, 5);
    _ = dp.markBlockReceived(0, 5, test_address, 0, &test_block);
    const dup = dp.markBlockReceived(0, 7, test_address, 0, &@as([block_size]u8, @splat(0xCC)));
    try testing.expect(!dup);
    try testing.expectEqual(@as(u16, 1), dp.blocks_received);
    // Original data preserved
    try testing.expectEqualSlices(u8, &test_block, dp.buf[0..block_size]);
}

test "isComplete returns true when all blocks received" {
    const allocator = testing.allocator;
    const dp = try createDownloadingPiece(allocator, 0, 0, 2 * block_size, 2);
    defer destroyDownloadingPieceFull(allocator, dp);

    try testing.expect(!dp.isComplete());
    _ = dp.markBlockReceived(0, 1, test_address, 0, &test_block);
    try testing.expect(!dp.isComplete());
    _ = dp.markBlockReceived(1, 2, test_address, block_size, &test_block);
    try testing.expect(dp.isComplete());
}

test "releaseBlocksForPeer frees requested blocks" {
    const allocator = testing.allocator;
    const dp = try createDownloadingPiece(allocator, 0, 0, 64 * 1024, 4);
    defer destroyDownloadingPieceFull(allocator, dp);

    _ = dp.markBlockRequested(0, 10);
    _ = dp.markBlockRequested(1, 10);
    _ = dp.markBlockRequested(2, 20);
    _ = dp.markBlockReceived(0, 10, test_address, 0, &test_block);

    _ = dp.releaseBlocksForPeer(10);

    // Block 0 was received -- should stay received
    try testing.expectEqual(BlockState.received, dp.block_infos[0].state);
    // Block 1 was only requested by peer 10 -- should be released
    try testing.expectEqual(BlockState.none, dp.block_infos[1].state);
    // Block 2 was requested by peer 20 -- should stay
    try testing.expectEqual(BlockState.requested, dp.block_infos[2].state);
    // Block 3 was never requested -- stays none
    try testing.expectEqual(BlockState.none, dp.block_infos[3].state);
    // blocks_requested counts currently-requested blocks. After release
    // of block 1, blocks 0 (received) and 1 (none) no longer count;
    // only block 2 (.requested by peer 20) remains -> 1.
    // (Note: markBlockReceived doesn't decrement blocks_requested even
    // though it transitions out of .requested. The counter therefore
    // tracks "blocks marked requested whose state hasn't been released
    // back to .none." Three started requested, block 1 was released =>
    // 2 still on the counter.)
    try testing.expectEqual(@as(u16, 2), dp.blocks_requested);
}

test "a block is asked of two peers at most, and stays requested until both are gone" {
    const allocator = testing.allocator;
    const dp = try createDownloadingPiece(allocator, 0, 0, 64 * 1024, 4);
    defer destroyDownloadingPieceFull(allocator, dp);
    for (0..3) |i| _ = dp.markBlockRequested(@intCast(i), 10);

    try testing.expectEqual(null, dp.nextStealableBlock(10));
    try testing.expectEqual(2, dp.nextStealableBlock(20));
    dp.markBlockStolen(2, 20);
    try testing.expectEqual(1, dp.nextStealableBlock(20));
    dp.markBlockStolen(1, 30);
    try testing.expectEqual(0, dp.nextStealableBlock(40));
    try testing.expectEqual([2]?u16{ 10, 20 }, dp.askedPeers(2));

    // The second one leaves, then the first one.
    _ = dp.releaseBlocksForPeer(30);
    try testing.expectEqual(1, dp.nextStealableBlock(20));
    _ = dp.releaseBlocksForPeer(10);
    try testing.expectEqual(BlockState.none, dp.block_infos[0].state);
    try testing.expectEqual(BlockState.none, dp.block_infos[1].state);
    try testing.expectEqual([2]?u16{ 20, null }, dp.askedPeers(2));
    try testing.expectEqual(1, dp.blocks_requested);
}

test "unrequestedCount tracks available blocks" {
    const allocator = testing.allocator;
    const dp = try createDownloadingPiece(allocator, 0, 0, 64 * 1024, 4);
    defer destroyDownloadingPieceFull(allocator, dp);

    try testing.expectEqual(@as(u16, 4), dp.unrequestedCount());
    _ = dp.markBlockRequested(0, 1);
    try testing.expectEqual(@as(u16, 3), dp.unrequestedCount());
    _ = dp.markBlockReceived(1, 2, test_address, block_size, &test_block);
    try testing.expectEqual(@as(u16, 2), dp.unrequestedCount());
}

test "markBlockReceived on unsolicited block counts as requested" {
    const allocator = testing.allocator;
    const dp = try createDownloadingPiece(allocator, 0, 0, 2 * block_size, 2);
    defer destroyDownloadingPieceFull(allocator, dp);

    // Receive block 0 without prior request
    const ok = dp.markBlockReceived(0, 5, test_address, 0, &test_block);
    try testing.expect(ok);
    try testing.expectEqual(@as(u16, 1), dp.blocks_requested);
    try testing.expectEqual(@as(u16, 1), dp.blocks_received);
}

test "only the exact bytes of a block are taken" {
    // The last block is short.
    const dp = try createDownloadingPiece(testing.allocator, 0, 0, 2 * block_size + 100, 3);
    defer destroyDownloadingPieceFull(testing.allocator, dp);
    @memset(dp.buf, 0);
    try testing.expect(dp.markBlockReceived(1, 1, test_address, block_size, &test_block));

    const garbage: [3 * block_size]u8 = @splat(0xee);
    for ([_]struct { u16, u32, usize }{
        .{ 0, 0, 2 * block_size },
        .{ 0, 0, block_size + 1 },
        .{ 0, 0, block_size - 1 },
        .{ 0, 0, 100 },
        .{ 0, 0, 0 },
        .{ 0, 1, block_size },
        .{ 0, block_size, block_size },
        .{ 0, std.math.maxInt(u32), block_size },
        .{ 2, 2 * block_size, 99 },
        .{ 2, 2 * block_size, 101 },
        .{ 2, 2 * block_size + 1, 99 },
        .{ 2, 2 * block_size, 0 },
        .{ 3, 3 * block_size, 0 },
    }) |case| {
        const index, const offset, const len = case;
        try testing.expect(!dp.markBlockReceived(index, 2, test_address, offset, garbage[0..len]));
    }
    try testing.expectEqual(1, dp.blocks_received);
    try testing.expect(std.mem.allEqual(u8, dp.buf[0..block_size], 0));
    try testing.expectEqualSlices(u8, &test_block, dp.buf[block_size..][0..block_size]);
    try testing.expect(std.mem.allEqual(u8, dp.buf[2 * block_size ..], 0));

    try testing.expect(dp.markBlockReceived(2, 2, test_address, 2 * block_size, garbage[0..100]));
    try testing.expect(dp.markBlockReceived(0, 2, test_address, 0, garbage[0..block_size]));
    try testing.expect(dp.isComplete());
}

test "a block past the end of the piece is not released" {
    const dp = try createDownloadingPiece(testing.allocator, 0, 0, block_size, 1);
    defer destroyDownloadingPieceFull(testing.allocator, dp);
    try testing.expect(dp.markBlockRequested(0, 7));
    for ([_]u32{ 1, std.math.maxInt(u32) }) |index| try testing.expect(!dp.releaseBlock(index, 7));
    try testing.expectEqual(1, dp.blocks_requested);
    try testing.expect(dp.releaseBlock(0, 7));
}

test "peer_count tracks references" {
    const allocator = testing.allocator;
    const dp = try createDownloadingPiece(allocator, 0, 0, 4, 2);
    defer destroyDownloadingPieceFull(allocator, dp);

    try testing.expectEqual(@as(u8, 0), dp.peer_count);
    dp.peer_count += 1;
    try testing.expectEqual(@as(u8, 1), dp.peer_count);
    dp.peer_count += 1;
    try testing.expectEqual(@as(u8, 2), dp.peer_count);
    dp.peer_count -= 1;
    try testing.expectEqual(@as(u8, 1), dp.peer_count);
}

test "a piece for one peer only keeps no blocks of another peer" {
    const a = try net.Address.parseIp4("10.0.0.1", 1);
    const b = try net.Address.parseIp4("10.0.0.2", 1);
    for ([_]bool{ false, true }) |one_peer_only| {
        const dp = try createDownloadingPiece(std.testing.allocator, 0, 0, 2 * block_size, 2);
        defer destroyDownloadingPieceFull(std.testing.allocator, dp);
        dp.one_peer_only = one_peer_only;
        try std.testing.expectEqual(0, dp.addPeer(a));
        try std.testing.expect(dp.markBlockRequested(0, 0));
        try std.testing.expect(dp.markBlockReceived(0, 0, a, 0, &test_block));
        try std.testing.expectEqual(0, dp.addPeer(a));
        const forgotten: u16 = if (one_peer_only) 1 else 0;
        try std.testing.expectEqual(forgotten, dp.addPeer(b));
        try std.testing.expectEqual(1 + forgotten, dp.unrequestedCount());
        try std.testing.expectEqual(1 - forgotten, dp.blocks_received);
    }
}

test "block cursor handles holes, unsolicited blocks and a second endgame request" {
    const dp = try createDownloadingPiece(testing.allocator, 0, 0, 4 * block_size, 4);
    defer destroyDownloadingPieceFull(testing.allocator, dp);
    try testing.expect(dp.markBlockRequested(2, 7));
    try testing.expect(dp.markBlockReceived(0, 7, test_address, 0, &test_block));
    try testing.expectEqual(1, dp.nextUnrequestedBlock().?);
    try testing.expect(dp.markBlockRequested(1, 9));
    try testing.expectEqual(3, dp.nextUnrequestedBlock().?);
    dp.markBlockStolen(1, 8);
    try testing.expect(dp.releaseBlock(1, 9));
    try testing.expectEqual(3, dp.nextUnrequestedBlock().?);
    try testing.expect(dp.releaseBlock(1, 8));
    try testing.expectEqual(1, dp.nextUnrequestedBlock().?);
    try testing.expectEqual(2, dp.unrequestedCount());
}

test "block delivery preserves a scoped IPv6 address" {
    const dp = try createDownloadingPiece(testing.allocator, 0, 0, 4, 1);
    defer destroyDownloadingPieceFull(testing.allocator, dp);
    const addr = net.Address.initIp6(@splat(1), 8080, 123, 42);
    try testing.expect(dp.deliveredAddress(0) == null);
    try testing.expect(dp.markBlockReceived(0, 3, addr, 0, "data"));
    try testing.expect(addr.eql(dp.deliveredAddress(0).?));
    try testing.expect(@sizeOf(BlockInfo) <= 8);
    try testing.expect(@sizeOf(Delivery) <= 32);
}

test "piece metadata needs one allocation and leaves the payload with its owner" {
    for ([_]u16{ 0, 1, 3, 256, std.math.maxInt(u16) }) |blocks| {
        var fail = std.testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 2 });
        const a = fail.allocator();
        const dp = try createDownloadingPiece(a, 1, 2, 16, blocks);
        const payload = dp.buf;
        defer a.free(payload);
        payload[0] = 99;
        {
            defer destroyDownloadingPiece(a, dp);
            try testing.expectEqual(blocks, dp.block_infos.len);
            try testing.expectEqual(blocks, dp.deliveries.len);
            if (blocks != 0) {
                dp.deliveries[blocks - 1] = .unknown;
                try testing.expectEqual(BlockState.none, dp.block_infos[0].state);
                try testing.expectEqual(BlockState.none, dp.block_infos[blocks - 1].state);
            }
        }
        try testing.expectEqual(99, payload[0]);
    }
    var fail = std.testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 1 });
    try testing.expectError(error.OutOfMemory, createDownloadingPiece(fail.allocator(), 1, 2, 16, 3));
}

test "download pool reuses only detached metadata and clears peer state" {
    var counter = testing.FailingAllocator.init(testing.allocator, .{});
    const a = counter.allocator();
    var pool: DownloadPool = .{};
    defer pool.deinit(a);
    var charged: usize = 3 * block_size + 1;
    const first = try createPiece(a, &pool, 1, 2, 3 * block_size + 1, 4);
    first.assembly_bytes = &charged;
    const payload = first.buf;
    defer a.free(payload);
    first.noteHolder(42);
    try testing.expect(first.markBlockReceived(0, 42, test_address, 0, &test_block));
    pool.releaseMetadata(a, first);
    try testing.expectEqual(0, charged);

    // The hasher still owns the payload. Only a new payload can allocate.
    counter.fail_index = counter.alloc_index + 1;
    const second = try createPiece(a, &pool, 8, 9, 3 * block_size + 1, 4);
    defer destroyDownloadingPieceFull(a, second);
    try testing.expectEqual(first, second);
    try testing.expect(second.buf.ptr != payload.ptr);
    try testing.expectEqualSlices(u8, &test_block, payload[0..block_size]);
    try testing.expectEqual(0, second.holder_count);
    try testing.expectEqual(4, second.unrequestedCount());
    try testing.expect(second.deliveredAddress(0) == null);
    try testing.expectEqual(null, second.assembly_bytes);
}

test "download pool keeps one metadata allocation per supported block count" {
    var counter = testing.FailingAllocator.init(testing.allocator, .{});
    const a = counter.allocator();
    var pool: DownloadPool = .{};
    defer pool.deinit(a);
    for ([_]u16{ 0, 1, 1, 6, 64, 256, 512 }) |blocks| {
        const dp = try createDownloadingPiece(a, 0, 1, 16, blocks);
        const buf = dp.buf;
        pool.releaseMetadata(a, dp);
        a.free(buf);
    }
    try testing.expectEqual(3, counter.allocations - counter.deallocations);
}

test "download pool limits idle payloads in bytes and slots and matches exact lengths" {
    const a = testing.allocator;
    var pool: DownloadPool = .{};
    defer pool.deinit(a);
    for (0..5) |_| pool.releasePayload(a, try a.alloc(u8, 4 << 20));
    try testing.expectEqual(16 << 20, pool.retained_bytes);
    try testing.expectEqual(1, pool.payload_discards);
    try testing.expect(pool.takePayload(65536) == null);
    a.free(pool.takePayload(4 << 20).?);
    try testing.expectEqual(12 << 20, pool.retained_bytes);
    pool.clearPayloads(a);
    try testing.expectEqual(0, pool.retained_bytes);

    for ([_]usize{ 0, 8192, 65535, 3 << 20 }) |len| pool.releasePayload(a, try a.alloc(u8, len));
    try testing.expectEqual(0, pool.retained_bytes);
    pool.releasePayload(a, try a.alloc(u8, 65536));
    for (0..260) |_| pool.releasePayload(a, try a.alloc(u8, 16384));
    try testing.expectEqual(pool.payloads.len, pool.payload_count);
    try testing.expectEqual(6, pool.payload_discards);
    a.free(pool.takePayload(65536).?);
    try testing.expectEqual(255 * 16384, pool.retained_bytes);
    try testing.expect(pool.takePayload(65536) == null);
}

test "download pool trims only capacity unused over a full interval" {
    const a = testing.allocator;
    var pool: DownloadPool = .{};
    defer pool.deinit(a);
    for (0..3) |_| pool.releasePayload(a, try a.alloc(u8, 1 << 20));
    pool.releasePayload(a, try a.alloc(u8, 4 << 20));
    pool.trim(a, 10);
    const used = pool.takePayload(1 << 20).?;
    pool.releasePayload(a, used);
    pool.trim(a, 14);
    try testing.expectEqual(7 << 20, pool.retained_bytes);
    pool.trim(a, 15);
    try testing.expectEqual(1 << 20, pool.retained_bytes);
    try testing.expect(pool.takePayload(4 << 20) == null);
    const again = pool.takePayload(1 << 20).?;
    pool.releasePayload(a, again);
    pool.trim(a, 20);
    try testing.expectEqual(1 << 20, pool.retained_bytes);
    pool.trim(a, 25);
    try testing.expectEqual(0, pool.payload_count);
    pool.releasePayload(a, try a.alloc(u8, 8 << 20));
    try testing.expectEqual(8 << 20, pool.retained_bytes);
}

test "runtime metrics separate download cache hits from trimming" {
    const a = testing.allocator;
    var pool: DownloadPool = .{};
    defer pool.deinit(a);
    for (0..2) |_| {
        const piece = try createPiece(a, &pool, 1, 2, 16384, 1);
        const buf = piece.buf;
        pool.releaseMetadata(a, piece);
        pool.releasePayload(a, buf);
    }
    pool.trim(a, 5);
    pool.trim(a, 10);
    try testing.expectEqual(0, pool.retained_bytes);
    try testing.expectEqual(1, pool.payload_hits);
    try testing.expectEqual(1, pool.payload_misses);
    try testing.expectEqual(0, pool.payload_discards);
}
