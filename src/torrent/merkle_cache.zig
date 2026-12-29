const std = @import("std");
const merkle = @import("merkle.zig");
const metainfo = @import("metainfo.zig");
const layout = @import("layout.zig");
const hash_exchange = @import("../net/hash_exchange.zig");
const Bitfield = @import("../bitfield.zig").Bitfield;
const Sha256 = @import("../crypto/root.zig").Sha256;
const Hasher = @import("../io/hasher.zig").Hasher;

/// Per-torrent Merkle tree cache for BEP 52 hash serving.
///
/// Caches per-file Merkle trees built from verified piece hashes. Trees are
/// built lazily on first hash request for a file (provided all pieces for that
/// file are complete) and evicted LRU when the cache exceeds `max_cached_trees`.
///
/// Memory usage: each cached tree stores O(2N) hashes of 32 bytes each, where
/// N is the number of pieces in the file (padded to next power of 2). A file
/// with 1024 pieces uses ~64 KiB for its tree.
///
/// Async Merkle tree building: when a hash request arrives for an uncached file,
/// the work is submitted to the Hasher threadpool instead of blocking the event
/// loop. Pending requests are tracked here so that when the async result arrives,
/// all waiting peers can be served. Multiple peers requesting the same file's
/// tree while it is being built are coalesced -- only one build job is submitted.
pub const MerkleCache = struct {
    allocator: std.mem.Allocator,

    /// Per-file cached Merkle trees. null = not yet built or evicted.
    trees: []?merkle.MerkleTree,

    /// LRU tracking: access_order[i] is the last-access timestamp for file i.
    access_order: []u64,

    /// Monotonic counter for LRU ordering.
    access_counter: u64 = 0,

    /// Number of currently cached trees.
    cached_count: u32 = 0,

    /// Maximum number of trees to keep in cache.
    max_cached_trees: u32,

    /// Layout for piece-to-file mapping.
    layout: *const layout.Layout,

    /// v2 file metadata (for pieces_root validation).
    v2_files: []const metainfo.V2File,

    /// Requests that wait for hashes from the disk.
    pending_requests: std.ArrayList(PendingRequest),

    /// The jobs that the hasher has. Several requests may wait for one job.
    jobs: std.ArrayList(Job),

    /// What the hasher computes: the hashes of all pieces of a file, or those of
    /// some blocks.
    pub const Job = struct {
        file_index: u32,
        blocks: ?Hasher.BlockRange = null,
    };

    pub const PendingRequest = struct {
        slot: u16,
        request: hash_exchange.Request,
        job: Job,
    };

    /// More than any client asks for before it reads the answers.
    pub const max_pending_per_peer = 16;

    pub fn init(
        allocator: std.mem.Allocator,
        torrent_layout: *const layout.Layout,
        v2_files: []const metainfo.V2File,
        max_cached: u32,
    ) !MerkleCache {
        const file_count = v2_files.len;
        const trees = try allocator.alloc(?merkle.MerkleTree, file_count);
        errdefer allocator.free(trees);
        @memset(trees, null);
        const access_order = try allocator.alloc(u64, file_count);
        @memset(access_order, 0);

        return .{
            .allocator = allocator,
            .trees = trees,
            .access_order = access_order,
            .max_cached_trees = if (max_cached == 0) @intCast(@max(file_count, 1)) else max_cached,
            .layout = torrent_layout,
            .v2_files = v2_files,
            .pending_requests = .empty,
            .jobs = .empty,
        };
    }

    pub fn deinit(self: *MerkleCache) void {
        for (self.trees) |*entry| {
            if (entry.*) |*tree| {
                tree.deinit();
            }
        }
        self.allocator.free(self.trees);
        self.allocator.free(self.access_order);
        self.pending_requests.deinit(self.allocator);
        self.jobs.deinit(self.allocator);

        self.* = undefined;
    }

    /// Lets a request wait for a job. Returns true if the caller has to give
    /// the job to the hasher.
    pub fn addPendingRequest(self: *MerkleCache, slot: u16, request: hash_exchange.Request, job: Job) !bool {
        var count: u32 = 0;
        for (self.pending_requests.items) |pending| count += @intFromBool(pending.slot == slot);
        if (count >= max_pending_per_peer) return error.TooManyRequests;
        try self.pending_requests.append(self.allocator, .{ .slot = slot, .request = request, .job = job });
        errdefer _ = self.pending_requests.pop();
        for (self.jobs.items) |running| if (std.meta.eql(running, job)) return false;
        try self.jobs.append(self.allocator, job);
        return true;
    }

    /// Returns true if a job matching `job` is already active in `jobs`.
    pub fn hasPendingJob(self: *const MerkleCache, job: Job) bool {
        for (self.jobs.items) |running| {
            if (std.meta.eql(running, job)) return true;
        }
        return false;
    }

    /// Allocation-free rollback: removes `job` and every pending request
    /// waiting on it in place. Used when `finishJob` fails with `OutOfMemory`
    /// so a completed or failed reader never leaves an orphaned job behind.
    pub fn dropJob(self: *MerkleCache, job: Job) void {
        for (self.jobs.items, 0..) |running, i| {
            if (!std.meta.eql(running, job)) continue;
            _ = self.jobs.swapRemove(i);
            break;
        }
        var kept: usize = 0;
        for (self.pending_requests.items) |pending| {
            if (!std.meta.eql(pending.job, job)) {
                self.pending_requests.items[kept] = pending;
                kept += 1;
            }
        }
        self.pending_requests.shrinkRetainingCapacity(kept);
    }

    /// Ends a job, and returns the requests that waited for it. The caller frees
    /// them.
    pub fn finishJob(self: *MerkleCache, job: Job) ![]PendingRequest {
        // Count and allocate the result BEFORE touching `jobs` or
        // `pending_requests`: an OutOfMemory here must leave both lists
        // untouched, not orphaning `pending_requests` whose job vanished.
        var count: usize = 0;
        for (self.pending_requests.items) |pending| count += @intFromBool(std.meta.eql(pending.job, job));
        const done = try self.allocator.alloc(PendingRequest, count);
        for (self.jobs.items, 0..) |running, i| {
            if (!std.meta.eql(running, job)) continue;
            _ = self.jobs.swapRemove(i);
            break;
        }
        var kept: usize = 0;
        count = 0;
        for (self.pending_requests.items) |pending| {
            if (std.meta.eql(pending.job, job)) {
                done[count] = pending;
                count += 1;
            } else {
                self.pending_requests.items[kept] = pending;
                kept += 1;
            }
        }
        self.pending_requests.shrinkRetainingCapacity(kept);
        return done;
    }

    /// Remove all pending requests for a given peer slot.
    /// Called when a peer disconnects before its requests are served.
    pub fn removePendingRequestsForSlot(self: *MerkleCache, slot: u16) void {
        var i: usize = self.pending_requests.items.len;
        while (i > 0) {
            i -= 1;
            if (self.pending_requests.items[i].slot == slot) {
                _ = self.pending_requests.swapRemove(i);
            }
        }
    }

    /// Get or build the Merkle tree for a file. Returns null if the file's
    /// pieces are not all complete. `piece_hashes_provider` is called to get
    /// the SHA-256 piece hashes for the file; it receives (file_index, first_piece, piece_count)
    /// and should return a slice of [32]u8 hashes or null if unavailable.
    pub fn getTree(
        self: *MerkleCache,
        file_index: u32,
    ) ?*const merkle.MerkleTree {
        if (file_index >= self.trees.len) return null;

        if (self.trees[file_index]) |*tree| {
            // Cache hit -- update LRU
            self.access_counter += 1;
            self.access_order[file_index] = self.access_counter;
            return tree;
        }

        return null;
    }

    /// Build and cache a Merkle tree for a file from pre-computed piece hashes.
    /// The caller is responsible for computing SHA-256 of each piece's data.
    /// Returns the cached tree or an error.
    ///
    /// `piece_hashes` must contain exactly the number of pieces for this file.
    /// The resulting tree root is validated against the expected `pieces_root`
    /// from the torrent metadata.
    pub fn buildAndCache(
        self: *MerkleCache,
        file_index: u32,
        piece_hashes: []const [32]u8,
    ) !*const merkle.MerkleTree {
        if (file_index >= self.trees.len) return error.InvalidFileIndex;

        // Evict if at capacity
        if (self.trees[file_index] == null and self.cached_count >= self.max_cached_trees) {
            self.evictLru();
        }

        // Build the tree
        var tree = try merkle.MerkleTree.fromPieceHashesPadded(self.allocator, piece_hashes, merkle.emptyPieceHash(self.layout.piece_length));
        errdefer tree.deinit();

        // Validate root against expected pieces_root. Don't `tree.deinit()`
        // explicitly here — `errdefer` covers cleanup on the error path.
        // (Production bug fixed 2026-04-26: double-deinit caused SIGABRT
        // in the merkle-rejects-wrong-root test once the test was actually
        // wired into `zig build test`. See Task #9 progress report.)
        const expected_root = self.v2_files[file_index].pieces_root;
        const computed_root = tree.root();
        if (!std.mem.eql(u8, &computed_root, &expected_root)) {
            return error.MerkleRootMismatch;
        }

        // Store in cache
        if (self.trees[file_index]) |*old| {
            old.deinit();
        } else {
            self.cached_count += 1;
        }
        self.trees[file_index] = tree;
        self.access_counter += 1;
        self.access_order[file_index] = self.access_counter;

        return &self.trees[file_index].?;
    }

    /// Check if all pieces for a given file are complete.
    pub fn isFileComplete(
        self: *const MerkleCache,
        file_index: u32,
        complete_pieces: *const Bitfield,
    ) bool {
        if (file_index >= self.layout.files.len) return false;
        const file = self.layout.files[file_index];
        if (file.length == 0) return true;

        for (file.first_piece..file.end_piece_exclusive) |pi| {
            if (!complete_pieces.has(@intCast(pi))) return false;
        }
        return true;
    }

    /// Return the piece range for a file: (first_piece, piece_count).
    pub fn filePieceRange(self: *const MerkleCache, file_index: u32) ?struct { first: u32, count: u32 } {
        if (file_index >= self.layout.files.len) return null;
        const file = self.layout.files[file_index];
        if (file.length == 0) return null;
        const count = file.end_piece_exclusive - file.first_piece;
        return .{ .first = file.first_piece, .count = count };
    }

    /// Evict the least recently used cached tree.
    fn evictLru(self: *MerkleCache) void {
        var min_access: u64 = std.math.maxInt(u64);
        var victim: ?usize = null;

        for (self.trees, 0..) |entry, i| {
            if (entry != null and self.access_order[i] < min_access) {
                min_access = self.access_order[i];
                victim = i;
            }
        }

        if (victim) |v| {
            if (self.trees[v]) |*tree| {
                tree.deinit();
                self.trees[v] = null;
                self.access_order[v] = 0;
                self.cached_count -= 1;
            }
        }
    }

    /// Invalidate the cached tree for a file (e.g., on piece failure).
    pub fn invalidate(self: *MerkleCache, file_index: u32) void {
        if (file_index >= self.trees.len) return;
        if (self.trees[file_index]) |*tree| {
            tree.deinit();
            self.trees[file_index] = null;
            self.access_order[file_index] = 0;
            self.cached_count -= 1;
        }
    }

    /// v2/hybrid analog of Phase 1 of the piece-hash lifecycle: drop any
    /// cached Merkle tree for a file all of whose pieces are now complete.
    /// Called from the EL after `pt.completePiece` returns true so we
    /// don't keep tens of MB of derived per-piece SHA-256 hashes around
    /// once they're no longer needed for hash-exchange serving.
    ///
    /// The per-file `pieces_root` (32 bytes) lives in the metainfo and is
    /// not affected — that's the small, permanent root, sufficient for
    /// any future verification / hash-exchange protocol response.
    pub fn evictCompletedFile(
        self: *MerkleCache,
        file_index: u32,
        complete_pieces: *const Bitfield,
    ) void {
        if (file_index >= self.trees.len) return;
        if (self.trees[file_index] == null) return;
        if (!self.isFileComplete(file_index, complete_pieces)) return;
        self.invalidate(file_index);
    }

    /// Return the number of cached trees.
    pub fn cachedCount(self: *const MerkleCache) u32 {
        return self.cached_count;
    }
};

/// Build piece hashes for a file by hashing piece data buffers.
/// `piece_data_fn` is called with (global_piece_index) and should return the
/// piece data or null if unavailable.
pub fn computePieceHashes(
    allocator: std.mem.Allocator,
    first_piece: u32,
    piece_count: u32,
    _: *const layout.Layout,
    piece_data_fn: *const fn (u32) ?[]const u8,
) !?[][32]u8 {
    const hashes = try allocator.alloc([32]u8, piece_count);
    errdefer allocator.free(hashes);

    for (0..piece_count) |i| {
        const global_piece = first_piece + @as(u32, @intCast(i));
        const data = piece_data_fn(global_piece) orelse {
            allocator.free(hashes);
            return null;
        };
        hashes[i] = merkle.hashLeaf(data);
    }

    return hashes;
}

// ── Tests ──────────────────────────────────────────────────

test "merkle cache init and deinit" {
    const allocator = std.testing.allocator;

    // Create a minimal v2 file layout
    var files = [_]layout.Layout.File{
        .{
            .length = 1024,
            .torrent_offset = 0,
            .first_piece = 0,
            .end_piece_exclusive = 2,
            .path = &.{},
            .v2_piece_offset = 0,
        },
        .{
            .length = 512,
            .torrent_offset = 1024,
            .first_piece = 2,
            .end_piece_exclusive = 3,
            .path = &.{},
            .v2_piece_offset = 2,
        },
    };

    // Build piece hashes to derive expected roots
    const h0 = merkle.hashLeaf("piece0_data");
    const h1 = merkle.hashLeaf("piece1_data");
    const h2 = merkle.hashLeaf("piece2_data");

    // Build expected roots
    var tree0 = try merkle.MerkleTree.fromPieceHashes(allocator, &[_][32]u8{ h0, h1 });
    defer tree0.deinit();
    var tree1 = try merkle.MerkleTree.fromPieceHashes(allocator, &[_][32]u8{h2});
    defer tree1.deinit();

    var v2_files = [_]metainfo.V2File{
        .{ .path = &.{}, .length = 1024, .pieces_root = tree0.root() },
        .{ .path = &.{}, .length = 512, .pieces_root = tree1.root() },
    };

    var lo = layout.Layout{
        .piece_length = 512,
        .piece_count = 3,
        .total_size = 1536,
        .files = &files,
        .piece_hashes = null,
        .version = .v2,
        .v2_files = &v2_files,
    };

    var cache = try MerkleCache.init(allocator, &lo, &v2_files, 8);
    defer cache.deinit();

    try std.testing.expectEqual(@as(u32, 0), cache.cachedCount());
    try std.testing.expect(cache.getTree(0) == null);
    try std.testing.expect(cache.getTree(1) == null);
}

test "merkle cache build and retrieve" {
    const allocator = std.testing.allocator;

    const h0 = merkle.hashLeaf("piece0_data");
    const h1 = merkle.hashLeaf("piece1_data");

    var expected_tree = try merkle.MerkleTree.fromPieceHashes(allocator, &[_][32]u8{ h0, h1 });
    defer expected_tree.deinit();

    var files = [_]layout.Layout.File{
        .{
            .length = 1024,
            .torrent_offset = 0,
            .first_piece = 0,
            .end_piece_exclusive = 2,
            .path = &.{},
            .v2_piece_offset = 0,
        },
    };
    var v2_files = [_]metainfo.V2File{
        .{ .path = &.{}, .length = 1024, .pieces_root = expected_tree.root() },
    };
    var lo = layout.Layout{
        .piece_length = 512,
        .piece_count = 2,
        .total_size = 1024,
        .files = &files,
        .piece_hashes = null,
        .version = .v2,
        .v2_files = &v2_files,
    };

    var cache = try MerkleCache.init(allocator, &lo, &v2_files, 8);
    defer cache.deinit();

    // Build and cache
    const tree_ptr = try cache.buildAndCache(0, &[_][32]u8{ h0, h1 });
    try std.testing.expectEqual(@as(u32, 1), cache.cachedCount());

    // Verify root matches
    try std.testing.expectEqual(expected_tree.root(), tree_ptr.root());

    // Get from cache
    const cached = cache.getTree(0);
    try std.testing.expect(cached != null);
    try std.testing.expectEqual(expected_tree.root(), cached.?.root());
}

test "merkle cache rejects wrong root" {
    const allocator = std.testing.allocator;

    const h0 = merkle.hashLeaf("piece0");
    const h1 = merkle.hashLeaf("piece1");

    var files = [_]layout.Layout.File{
        .{
            .length = 1024,
            .torrent_offset = 0,
            .first_piece = 0,
            .end_piece_exclusive = 2,
            .path = &.{},
            .v2_piece_offset = 0,
        },
    };
    // Wrong root -- all zeros
    var v2_files = [_]metainfo.V2File{
        .{ .path = &.{}, .length = 1024, .pieces_root = @as([32]u8, @splat(0)) },
    };
    var lo = layout.Layout{
        .piece_length = 512,
        .piece_count = 2,
        .total_size = 1024,
        .files = &files,
        .piece_hashes = null,
        .version = .v2,
        .v2_files = &v2_files,
    };

    var cache = try MerkleCache.init(allocator, &lo, &v2_files, 8);
    defer cache.deinit();

    try std.testing.expectError(error.MerkleRootMismatch, cache.buildAndCache(0, &[_][32]u8{ h0, h1 }));
    try std.testing.expectEqual(@as(u32, 0), cache.cachedCount());
}

test "merkle cache LRU eviction" {
    const allocator = std.testing.allocator;

    const h0 = merkle.hashLeaf("f0p0");
    const h1 = merkle.hashLeaf("f1p0");
    const h2 = merkle.hashLeaf("f2p0");

    var tree0 = try merkle.MerkleTree.fromPieceHashes(allocator, &[_][32]u8{h0});
    defer tree0.deinit();
    var tree1 = try merkle.MerkleTree.fromPieceHashes(allocator, &[_][32]u8{h1});
    defer tree1.deinit();
    var tree2 = try merkle.MerkleTree.fromPieceHashes(allocator, &[_][32]u8{h2});
    defer tree2.deinit();

    var files = [_]layout.Layout.File{
        .{ .length = 512, .torrent_offset = 0, .first_piece = 0, .end_piece_exclusive = 1, .path = &.{}, .v2_piece_offset = 0 },
        .{ .length = 512, .torrent_offset = 512, .first_piece = 1, .end_piece_exclusive = 2, .path = &.{}, .v2_piece_offset = 1 },
        .{ .length = 512, .torrent_offset = 1024, .first_piece = 2, .end_piece_exclusive = 3, .path = &.{}, .v2_piece_offset = 2 },
    };
    var v2_files = [_]metainfo.V2File{
        .{ .path = &.{}, .length = 512, .pieces_root = tree0.root() },
        .{ .path = &.{}, .length = 512, .pieces_root = tree1.root() },
        .{ .path = &.{}, .length = 512, .pieces_root = tree2.root() },
    };
    var lo = layout.Layout{
        .piece_length = 512,
        .piece_count = 3,
        .total_size = 1536,
        .files = &files,
        .piece_hashes = null,
        .version = .v2,
        .v2_files = &v2_files,
    };

    // max_cached = 2, so inserting a 3rd should evict the oldest
    var cache = try MerkleCache.init(allocator, &lo, &v2_files, 2);
    defer cache.deinit();

    _ = try cache.buildAndCache(0, &[_][32]u8{h0});
    _ = try cache.buildAndCache(1, &[_][32]u8{h1});
    try std.testing.expectEqual(@as(u32, 2), cache.cachedCount());

    // Access file 1 to make file 0 the LRU victim
    _ = cache.getTree(1);

    // Insert file 2 -- should evict file 0
    _ = try cache.buildAndCache(2, &[_][32]u8{h2});
    try std.testing.expectEqual(@as(u32, 2), cache.cachedCount());
    try std.testing.expect(cache.getTree(0) == null); // evicted
    try std.testing.expect(cache.getTree(1) != null);
    try std.testing.expect(cache.getTree(2) != null);
}

test "merkle cache invalidate" {
    const allocator = std.testing.allocator;

    const h0 = merkle.hashLeaf("data");
    var tree0 = try merkle.MerkleTree.fromPieceHashes(allocator, &[_][32]u8{h0});
    defer tree0.deinit();

    var files = [_]layout.Layout.File{
        .{ .length = 512, .torrent_offset = 0, .first_piece = 0, .end_piece_exclusive = 1, .path = &.{}, .v2_piece_offset = 0 },
    };
    var v2_files = [_]metainfo.V2File{
        .{ .path = &.{}, .length = 512, .pieces_root = tree0.root() },
    };
    var lo = layout.Layout{
        .piece_length = 512,
        .piece_count = 1,
        .total_size = 512,
        .files = &files,
        .piece_hashes = null,
        .version = .v2,
        .v2_files = &v2_files,
    };

    var cache = try MerkleCache.init(allocator, &lo, &v2_files, 8);
    defer cache.deinit();

    _ = try cache.buildAndCache(0, &[_][32]u8{h0});
    try std.testing.expectEqual(@as(u32, 1), cache.cachedCount());

    cache.invalidate(0);
    try std.testing.expectEqual(@as(u32, 0), cache.cachedCount());
    try std.testing.expect(cache.getTree(0) == null);
}

test "merkle cache isFileComplete" {
    const allocator = std.testing.allocator;

    var files = [_]layout.Layout.File{
        .{ .length = 1024, .torrent_offset = 0, .first_piece = 0, .end_piece_exclusive = 2, .path = &.{}, .v2_piece_offset = 0 },
        .{ .length = 512, .torrent_offset = 1024, .first_piece = 2, .end_piece_exclusive = 3, .path = &.{}, .v2_piece_offset = 2 },
    };
    var v2_files = [_]metainfo.V2File{
        .{ .path = &.{}, .length = 1024, .pieces_root = @as([32]u8, @splat(0)) },
        .{ .path = &.{}, .length = 512, .pieces_root = @as([32]u8, @splat(0)) },
    };
    var lo = layout.Layout{
        .piece_length = 512,
        .piece_count = 3,
        .total_size = 1536,
        .files = &files,
        .piece_hashes = null,
        .version = .v2,
        .v2_files = &v2_files,
    };

    var cache = try MerkleCache.init(allocator, &lo, &v2_files, 8);
    defer cache.deinit();

    var bf = try Bitfield.init(allocator, 3);
    defer bf.deinit(allocator);

    // No pieces complete
    try std.testing.expect(!cache.isFileComplete(0, &bf));
    try std.testing.expect(!cache.isFileComplete(1, &bf));

    // Complete piece 0 only -- file 0 still incomplete
    try bf.set(0);
    try std.testing.expect(!cache.isFileComplete(0, &bf));

    // Complete piece 1 -- file 0 now complete
    try bf.set(1);
    try std.testing.expect(cache.isFileComplete(0, &bf));
    try std.testing.expect(!cache.isFileComplete(1, &bf));

    // Complete piece 2 -- file 1 now complete
    try bf.set(2);
    try std.testing.expect(cache.isFileComplete(1, &bf));
}

test "merkle cache filePieceRange" {
    const allocator = std.testing.allocator;

    var files = [_]layout.Layout.File{
        .{ .length = 1024, .torrent_offset = 0, .first_piece = 0, .end_piece_exclusive = 2, .path = &.{}, .v2_piece_offset = 0 },
        .{ .length = 0, .torrent_offset = 1024, .first_piece = 2, .end_piece_exclusive = 2, .path = &.{}, .v2_piece_offset = 2 },
        .{ .length = 512, .torrent_offset = 1024, .first_piece = 2, .end_piece_exclusive = 3, .path = &.{}, .v2_piece_offset = 2 },
    };
    var v2_files = [_]metainfo.V2File{
        .{ .path = &.{}, .length = 1024, .pieces_root = @as([32]u8, @splat(0)) },
        .{ .path = &.{}, .length = 0, .pieces_root = @as([32]u8, @splat(0)) },
        .{ .path = &.{}, .length = 512, .pieces_root = @as([32]u8, @splat(0)) },
    };
    var lo = layout.Layout{
        .piece_length = 512,
        .piece_count = 3,
        .total_size = 1536,
        .files = &files,
        .piece_hashes = null,
        .version = .v2,
        .v2_files = &v2_files,
    };

    var cache = try MerkleCache.init(allocator, &lo, &v2_files, 8);
    defer cache.deinit();

    const r0 = cache.filePieceRange(0).?;
    try std.testing.expectEqual(@as(u32, 0), r0.first);
    try std.testing.expectEqual(@as(u32, 2), r0.count);

    // Zero-length file has no piece range
    try std.testing.expect(cache.filePieceRange(1) == null);

    const r2 = cache.filePieceRange(2).?;
    try std.testing.expectEqual(@as(u32, 2), r2.first);
    try std.testing.expectEqual(@as(u32, 1), r2.count);

    // Out of range
    try std.testing.expect(cache.filePieceRange(99) == null);
}

test "requests for the same hashes wait for one job" {
    const allocator = std.testing.allocator;
    const lo: layout.Layout = .{ .piece_length = 16384, .piece_count = 0, .total_size = 0, .files = &.{}, .version = .v2 };
    var cache = try MerkleCache.init(allocator, &lo, &.{}, 8);
    defer cache.deinit();
    const request: hash_exchange.Request = .{ .pieces_root = @splat(0), .base_layer = 0, .index = 0, .length = 2, .proof_layers = 0 };
    const pieces: MerkleCache.Job = .{ .file_index = 1 };
    const blocks: MerkleCache.Job = .{ .file_index = 1, .blocks = .{ .first = 0, .count = 2 } };

    try std.testing.expect(try cache.addPendingRequest(5, request, pieces));
    try std.testing.expect(!try cache.addPendingRequest(7, request, pieces));
    try std.testing.expect(try cache.addPendingRequest(5, request, blocks));
    try std.testing.expect(try cache.addPendingRequest(7, request, .{ .file_index = 2 }));
    // A peer that is gone leaves its job behind.
    cache.removePendingRequestsForSlot(5);
    try std.testing.expect(!try cache.addPendingRequest(8, request, blocks));

    for ([_]MerkleCache.Job{ pieces, blocks }, [_]u16{ 7, 8 }) |job, slot| {
        const done = try cache.finishJob(job);
        defer allocator.free(done);
        try std.testing.expectEqual(1, done.len);
        try std.testing.expectEqual(slot, done[0].slot);
        try std.testing.expect(try cache.addPendingRequest(9, request, job));
    }
}

test "finishJob keeps the cache whole when allocation fails" {
    const allocator = std.testing.allocator;
    const lo: layout.Layout = .{ .piece_length = 16384, .piece_count = 0, .total_size = 0, .files = &.{}, .version = .v2 };
    const request: hash_exchange.Request = .{ .pieces_root = @splat(0), .base_layer = 0, .index = 0, .length = 2, .proof_layers = 0 };
    const job: MerkleCache.Job = .{ .file_index = 1 };

    var failing = std.testing.FailingAllocator.init(allocator, .{});
    var cache = try MerkleCache.init(failing.allocator(), &lo, &.{}, 8);
    defer cache.deinit();
    _ = try cache.addPendingRequest(5, request, job);
    _ = try cache.addPendingRequest(6, request, job);

    // Fail the allocation that `finishJob` makes for the result slice.
    failing.fail_index = failing.alloc_index;
    try std.testing.expectError(error.OutOfMemory, cache.finishJob(job));

    // The job and its two requests are still there: nothing was dropped.
    try std.testing.expectEqual(@as(usize, 1), cache.jobs.items.len);
    try std.testing.expectEqual(@as(usize, 2), cache.pending_requests.items.len);

    // A later, successful finish still delivers both of them.
    failing.fail_index = std.math.maxInt(usize);
    const done = try cache.finishJob(job);
    defer allocator.free(done);
    try std.testing.expectEqual(@as(usize, 2), done.len);
    try std.testing.expectEqual(@as(usize, 0), cache.pending_requests.items.len);
    try std.testing.expectEqual(@as(usize, 0), cache.jobs.items.len);
}

test "dropJob clears a job and its waiting requests without allocating" {
    const allocator = std.testing.allocator;
    const lo: layout.Layout = .{ .piece_length = 16384, .piece_count = 0, .total_size = 0, .files = &.{}, .version = .v2 };
    const request: hash_exchange.Request = .{ .pieces_root = @splat(0), .base_layer = 0, .index = 0, .length = 2, .proof_layers = 0 };
    const job1: MerkleCache.Job = .{ .file_index = 1 };
    const job2: MerkleCache.Job = .{ .file_index = 2 };

    var failing = std.testing.FailingAllocator.init(allocator, .{});
    var cache = try MerkleCache.init(failing.allocator(), &lo, &.{}, 8);
    defer cache.deinit();
    _ = try cache.addPendingRequest(5, request, job1);
    _ = try cache.addPendingRequest(6, request, job1);
    _ = try cache.addPendingRequest(7, request, job2);

    try std.testing.expect(cache.hasPendingJob(job1));
    try std.testing.expect(cache.hasPendingJob(job2));

    // Deny all allocations: dropJob must still clear job1 while leaving job2 intact.
    failing.fail_index = failing.alloc_index;
    cache.dropJob(job1);
    try std.testing.expect(!cache.hasPendingJob(job1));
    try std.testing.expect(cache.hasPendingJob(job2));
    try std.testing.expectEqual(@as(usize, 1), cache.jobs.items.len);
    try std.testing.expectEqual(@as(usize, 1), cache.pending_requests.items.len);
    try std.testing.expectEqual(@as(u16, 7), cache.pending_requests.items[0].slot);
}

test "a peer cannot let any number of requests wait" {
    const allocator = std.testing.allocator;
    const lo: layout.Layout = .{ .piece_length = 16384, .piece_count = 0, .total_size = 0, .files = &.{}, .version = .v2 };
    var cache = try MerkleCache.init(allocator, &lo, &.{}, 8);
    defer cache.deinit();
    const request: hash_exchange.Request = .{ .pieces_root = @splat(0), .base_layer = 0, .index = 0, .length = 2, .proof_layers = 0 };
    for (0..MerkleCache.max_pending_per_peer) |i| _ = try cache.addPendingRequest(5, request, .{ .file_index = @intCast(i) });
    try std.testing.expectError(error.TooManyRequests, cache.addPendingRequest(5, request, .{ .file_index = 0 }));
    _ = try cache.addPendingRequest(6, request, .{ .file_index = 0 });
}

fn initForTest(allocator: std.mem.Allocator, lo: *const layout.Layout, v2_files: []const metainfo.V2File) !void {
    var cache = try MerkleCache.init(allocator, lo, v2_files, 0);
    cache.deinit();
}

test "a cache frees its tables after any allocation failure" {
    const lo: layout.Layout = .{ .piece_length = 16384, .piece_count = 0, .total_size = 0, .files = &.{}, .version = .v2 };
    const v2_files: [2]metainfo.V2File = @splat(.{ .path = &.{}, .length = 1, .pieces_root = @splat(1) });
    try std.testing.checkAllAllocationFailures(std.testing.allocator, initForTest, .{ &lo, @as([]const metainfo.V2File, &v2_files) });
}
