const std = @import("std");
const crypto = @import("../crypto/root.zig");
const fs = @import("fs_compat");
const Sha1 = crypto.Sha1;
const Sha256 = crypto.Sha256;
const io_backend = @import("../io/backend.zig");
const torrent = @import("../torrent/root.zig");
const writer = @import("writer.zig");

pub const PieceSet = @import("../bitfield.zig").Bitfield;

pub const RecheckState = struct {
    complete_pieces: PieceSet,
    bytes_complete: u64,

    pub fn deinit(self: *RecheckState, allocator: std.mem.Allocator) void {
        self.complete_pieces.deinit(allocator);
        self.* = undefined;
    }
};

pub const HashType = enum {
    sha1, // v1: SHA-1 (20 bytes)
    sha256, // v2: SHA-256 (32 bytes)
    both, // hybrid
};

pub const Check = struct {
    valid: bool,
    /// Only one of the two hashes of a hybrid torrent is right. Then the data is
    /// what a creator hashed, and no peer can send a better piece.
    is_contradiction: bool = false,
    actual_hash_v2: [32]u8 = @splat(0),
};

/// Compares `data` with what a `PiecePlan` or `Hasher.Job` expects.
pub fn checkPiece(data: []const u8, expected: anytype) Check {
    const v1_right = expected.hash_type != .sha256 and right: {
        var actual: [20]u8 = undefined;
        Sha1.hash(data, &actual, .{});
        break :right std.mem.eql(u8, &actual, &expected.expected_hash);
    };
    if (expected.hash_type == .sha1) return .{ .valid = v1_right };

    const v2_length = if (expected.hash_type == .both) expected.v2_length else data.len;
    const actual_v2 = torrent.merkle.pieceHash(data[0..v2_length], expected.v2_leaf_count);
    const v2_right = std.mem.eql(u8, &actual_v2, &expected.expected_hash_v2);
    if (expected.hash_type == .sha256) return .{ .valid = v2_right, .actual_hash_v2 = actual_v2 };

    // The v2 hash does not cover the padding, so a peer can spoil the v1 hash alone.
    const is_spoiled = v2_right and !std.mem.allEqual(u8, data[v2_length..], 0);
    return .{
        .valid = v1_right and v2_right,
        .is_contradiction = v1_right != v2_right and !is_spoiled,
        .actual_hash_v2 = actual_v2,
    };
}

pub const PiecePlan = struct {
    piece_index: u32,
    piece_length: u32,
    expected_hash: [20]u8,
    expected_hash_v2: [32]u8 = @as([32]u8, @splat(0)),
    hash_type: HashType = .sha1,
    spans: []torrent.layout.Layout.Span,
    spans_owned: bool = true,
    /// See `merkle.pieceHash`.
    v2_leaf_count: u32 = 1,
    /// See `Layout.v2Length`. Only for `both`.
    v2_length: u32 = 0,
    /// True when only the root of the whole v2 file is known, so that its
    /// pieces are accepted together. `expected_hash_v2` is the root then.
    requires_v2_merkle_verification: bool = false,

    pub fn deinit(self: PiecePlan, allocator: std.mem.Allocator) void {
        if (self.spans_owned) allocator.free(self.spans);
    }
};

/// A piece's span layout WITHOUT the expected hash. Returned by
/// `planPieceSpans` for callers that only need to read or write piece data
/// (seed serving, post-verification disk writes, web-seed disk writes) and
/// must remain safe after `Session.freePieces()` has discarded the v1 hash
/// table — so this helper deliberately does not consult `pieceHash`.
pub const PieceSpans = struct {
    piece_index: u32,
    piece_length: u32,
    spans: []torrent.layout.Layout.Span,
    spans_owned: bool = true,

    pub fn deinit(self: PieceSpans, allocator: std.mem.Allocator) void {
        if (self.spans_owned) allocator.free(self.spans);
    }
};

/// Plan the byte spans for a piece without reading the expected hash.
///
/// Use this for serving piece data (seed handler), writing already-verified
/// pieces back to disk (peer download completion, web seed completion), and
/// any other path that does not need to compare against the expected hash.
///
/// CRUCIAL: this helper must work on a session whose v1 hash table has been
/// dropped via `Session.freePieces()`. Do NOT touch `session.layout.pieceHash`
/// here — that's `planPieceVerificationWithScratch`'s job.
pub fn planPieceSpans(
    allocator: std.mem.Allocator,
    session: *const torrent.session.Session,
    piece_index: u32,
) !PieceSpans {
    return planPieceSpansWithScratch(allocator, session, piece_index, &.{});
}

pub fn planPieceSpansWithScratch(
    allocator: std.mem.Allocator,
    session: *const torrent.session.Session,
    piece_index: u32,
    scratch: []torrent.layout.Layout.Span,
) !PieceSpans {
    // Most pieces fit the caller's stack buffer. Count and retry only
    // when a piece really does cross more files.
    var owned: ?[]torrent.layout.Layout.Span = null;
    errdefer if (owned) |buf| allocator.free(buf);
    const mapped = session.layout.mapPiece(piece_index, scratch) catch |err| switch (err) {
        error.SpanBufferTooSmall => blk: {
            const count = try session.layout.pieceSpanCount(piece_index);
            owned = try allocator.alloc(torrent.layout.Layout.Span, count);
            break :blk try session.layout.mapPiece(piece_index, owned.?);
        },
        else => return err,
    };
    const piece_size = try session.layout.pieceSize(piece_index);

    return .{
        .piece_index = piece_index,
        .piece_length = piece_size,
        .spans = mapped,
        .spans_owned = owned != null,
    };
}

pub fn planPieceVerification(
    allocator: std.mem.Allocator,
    session: *const torrent.session.Session,
    piece_index: u32,
) !PiecePlan {
    return planPieceVerificationWithScratch(allocator, session, piece_index, &.{});
}

pub fn planPieceVerificationWithScratch(
    allocator: std.mem.Allocator,
    session: *const torrent.session.Session,
    piece_index: u32,
    scratch: []torrent.layout.Layout.Span,
) !PiecePlan {
    // Span/size computation is shared with planPieceSpans; the difference is
    // that this helper additionally reads the expected hash, which fails after
    // `Session.freePieces()`. Use planPieceSpans for span-only callers.
    const piece_spans = try planPieceSpansWithScratch(allocator, session, piece_index, scratch);
    errdefer piece_spans.deinit(allocator);

    const version = session.layout.version;

    if (version == .v2) {
        const v2_hash = try session.layout.v2PieceHash(piece_index);
        return .{
            .piece_index = piece_spans.piece_index,
            .piece_length = piece_spans.piece_length,
            .expected_hash = @as([20]u8, @splat(0)),
            .expected_hash_v2 = v2_hash orelse try fileRootOfPiece(session, piece_index),
            .hash_type = .sha256,
            .spans = piece_spans.spans,
            .spans_owned = piece_spans.spans_owned,
            .v2_leaf_count = try session.layout.v2LeafCount(piece_index),
            .requires_v2_merkle_verification = v2_hash == null,
        };
    }

    // The v2 hash is not known for a large file from a magnet link.
    const v2_hash = if (version == .hybrid) try session.layout.v2PieceHash(piece_index) else null;
    const piece_hash = try session.layout.pieceHash(piece_index);
    var expected_hash: [20]u8 = undefined;
    @memcpy(expected_hash[0..], piece_hash);

    return .{
        .piece_index = piece_spans.piece_index,
        .piece_length = piece_spans.piece_length,
        .expected_hash = expected_hash,
        .expected_hash_v2 = v2_hash orelse @splat(0),
        .hash_type = if (v2_hash != null) .both else .sha1,
        .v2_leaf_count = if (v2_hash != null) try session.layout.v2LeafCount(piece_index) else 1,
        .v2_length = if (v2_hash != null) try session.layout.v2Length(piece_index) else 0,
        .spans = piece_spans.spans,
        .spans_owned = piece_spans.spans_owned,
    };
}

fn fileRootOfPiece(session: *const torrent.session.Session, piece_index: u32) ![32]u8 {
    const v2_files = session.metainfo.file_tree_v2 orelse return error.InvalidPieceIndex;
    return v2_files[try session.layout.v2FileOf(piece_index)].pieces_root;
}

pub fn freePiecePlan(allocator: std.mem.Allocator, plan: PiecePlan) void {
    plan.deinit(allocator);
}

pub fn verifyPieceBuffer(plan: PiecePlan, piece_data: []const u8) !bool {
    if (piece_data.len != plan.piece_length) {
        return error.InvalidPieceDataLength;
    }

    if (plan.requires_v2_merkle_verification) return error.DeferredMerkleVerificationRequired;
    const check = checkPiece(piece_data, plan);
    return if (check.is_contradiction) error.ContradictoryHashes else check.valid;
}

/// Whether these are the hashes of all pieces of the file with this root.
pub fn verifyV2MerkleRoot(
    allocator: std.mem.Allocator,
    pieces_root: [32]u8,
    piece_hashes: []const [32]u8,
    piece_length: u32,
) !bool {
    if (piece_hashes.len == 0) return false;
    const merkle = torrent.merkle;
    var tree = try merkle.MerkleTree.fromPieceHashesPadded(allocator, piece_hashes, merkle.emptyPieceHash(piece_length));
    defer tree.deinit();
    return std.mem.eql(u8, &tree.root(), &pieces_root);
}

/// Recheck existing data on disk, optionally skipping known-complete pieces.
/// Pass `known_complete` from resume state to avoid re-hashing verified pieces.
/// Pass `null` to force a full recheck (e.g. `varuna verify`).
///
/// If a v2 torrent does not have the hashes of its pieces, all pieces of a file
/// must be there and lead to the root of the file.
pub fn recheckExistingData(
    allocator: std.mem.Allocator,
    session: *const torrent.session.Session,
    store: *writer.PieceStore,
    io: *@import("../io/backend.zig").RealIO,
    known_complete: ?*const PieceSet,
) !RecheckState {
    var complete_pieces = try PieceSet.init(allocator, session.pieceCount());
    errdefer complete_pieces.deinit(allocator);

    const scratch = try allocator.alloc(u8, session.layout.piece_length);
    defer allocator.free(scratch);

    var bytes_complete: u64 = 0;

    // Without the hashes of the pieces, whole files are checked.
    if (session.layout.version == .v2) {
        const v2_files = session.metainfo.file_tree_v2.?;
        for (v2_files) |file| {
            if (file.length > session.layout.piece_length and file.piece_layer == null)
                return recheckV2(allocator, session, store, io, known_complete, v2_files);
        }
    }

    var piece_index: u32 = 0;
    while (piece_index < session.pieceCount()) : (piece_index += 1) {
        // Fast path: trust resume state for this piece
        if (known_complete) |kc| {
            if (kc.has(piece_index)) {
                const plan = try planPieceVerification(allocator, session, piece_index);
                defer freePiecePlan(allocator, plan);
                try complete_pieces.set(piece_index);
                bytes_complete += plan.piece_length;
                continue;
            }
        }

        const plan = try planPieceVerification(allocator, session, piece_index);
        defer freePiecePlan(allocator, plan);

        const piece_data = scratch[0..plan.piece_length];
        store.readPiece(io, plan.spans, piece_data) catch continue;
        if (try verifyPieceBuffer(plan, piece_data)) {
            try complete_pieces.set(piece_index);
            bytes_complete += plan.piece_length;
        }
    }

    return .{
        .complete_pieces = complete_pieces,
        .bytes_complete = bytes_complete,
    };
}

/// Recheck v2 torrent data using per-file Merkle root verification.
/// For each file, reads all pieces, computes their SHA-256 hashes, builds
/// the Merkle tree, and compares the root against pieces_root.
fn recheckV2(
    allocator: std.mem.Allocator,
    session: *const torrent.session.Session,
    store: *writer.PieceStore,
    io: *@import("../io/backend.zig").RealIO,
    known_complete: ?*const PieceSet,
    v2_files: []const torrent.metainfo.V2File,
) !RecheckState {
    const merkle = torrent.merkle;
    var complete_pieces = try PieceSet.init(allocator, session.pieceCount());
    errdefer complete_pieces.deinit(allocator);

    const scratch = try allocator.alloc(u8, session.layout.piece_length);
    defer allocator.free(scratch);

    var bytes_complete: u64 = 0;

    for (session.layout.files, 0..) |file, file_idx| {
        if (file.length == 0) continue;
        if (file_idx >= v2_files.len) continue;

        const file_pieces = file.end_piece_exclusive - file.first_piece;
        if (file_pieces == 0) continue;

        // Check if all pieces for this file are already known complete
        if (known_complete) |kc| {
            var all_known = true;
            var pi = file.first_piece;
            while (pi < file.end_piece_exclusive) : (pi += 1) {
                if (!kc.has(pi)) {
                    all_known = false;
                    break;
                }
            }
            if (all_known) {
                // Trust resume state for this entire file
                pi = file.first_piece;
                while (pi < file.end_piece_exclusive) : (pi += 1) {
                    const psize = session.layout.pieceSize(pi) catch continue;
                    try complete_pieces.set(pi);
                    bytes_complete += psize;
                }
                continue;
            }
        }

        // Multi-piece file: compute per-piece SHA-256 hashes, build Merkle tree
        const piece_hashes = allocator.alloc([32]u8, file_pieces) catch continue;
        defer allocator.free(piece_hashes);

        var all_readable = true;
        var pi: u32 = 0;
        while (pi < file_pieces) : (pi += 1) {
            const piece_index = file.first_piece + pi;
            const plan = planPieceVerification(allocator, session, piece_index) catch {
                all_readable = false;
                break;
            };
            defer freePiecePlan(allocator, plan);
            const piece_data = scratch[0..plan.piece_length];
            store.readPiece(io, plan.spans, piece_data) catch {
                all_readable = false;
                break;
            };
            piece_hashes[pi] = merkle.pieceHash(piece_data, plan.v2_leaf_count);
        }

        if (!all_readable) continue;

        if (verifyV2MerkleRoot(allocator, v2_files[file_idx].pieces_root, piece_hashes, session.layout.piece_length) catch continue) {
            // All pieces in this file are verified
            pi = 0;
            while (pi < file_pieces) : (pi += 1) {
                const piece_index = file.first_piece + pi;
                const psize = session.layout.pieceSize(piece_index) catch continue;
                try complete_pieces.set(piece_index);
                bytes_complete += psize;
            }
        }
    }

    return .{
        .complete_pieces = complete_pieces,
        .bytes_complete = bytes_complete,
    };
}

test "planPieceSpans returns span layout without reading hashes" {
    const input =
        "d4:infod5:filesl" ++ "d6:lengthi3e4:pathl5:alphaee" ++ "d6:lengthi7e4:pathl4:beta5:gammaeee" ++ "4:name4:root" ++ "12:piece lengthi4e" ++ "6:pieces60:abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ12345678ee";

    const loaded = try torrent.session.Session.load(std.testing.allocator, input, "/srv/torrents");
    defer loaded.deinit(std.testing.allocator);

    const ps = try planPieceSpans(std.testing.allocator, &loaded, 0);
    defer ps.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(u32, 0), ps.piece_index);
    try std.testing.expectEqual(@as(u32, 4), ps.piece_length);
    try std.testing.expectEqual(@as(usize, 2), ps.spans.len);
    try std.testing.expectEqual(@as(u32, 3), ps.spans[0].length);
    try std.testing.expectEqual(@as(u32, 1), ps.spans[1].length);
}

test "planPieceSpans works after freePieces (regression: seed-mode REQUEST)" {
    // This is the bug Defense 1 fixes: a seeder that has called
    // session.freePieces() must still be able to plan reads for piece-serve
    // requests. planPieceSpans deliberately does NOT touch the v1 hash table,
    // so it must succeed where planPieceVerificationWithScratch fails.
    const input =
        "d4:infod6:lengthi10e4:name8:test.bin12:piece lengthi4e6:pieces60:abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ12345678ee";

    var sess = try torrent.session.Session.loadForDownload(std.testing.allocator, input, "/srv/torrents");
    defer sess.deinit(std.testing.allocator);

    sess.freePieces();
    try std.testing.expect(!sess.hasPieceHashes());

    // planPieceSpans must still succeed — that's the whole point of this helper.
    const ps = try planPieceSpans(std.testing.allocator, &sess, 0);
    defer ps.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(u32, 4), ps.piece_length);

    // planPieceVerificationWithScratch, by contrast, must surface
    // PiecesNotLoaded — that's the bug-detection signal we no longer want to
    // get from seed-serve callers.
    try std.testing.expectError(
        error.PiecesNotLoaded,
        planPieceVerification(std.testing.allocator, &sess, 0),
    );
}

test "planPieceSpansWithScratch uses scratch buffer when large enough" {
    const input =
        "d4:infod5:filesl" ++ "d6:lengthi3e4:pathl5:alphaee" ++ "d6:lengthi7e4:pathl4:beta5:gammaeee" ++ "4:name4:root" ++ "12:piece lengthi4e" ++ "6:pieces60:abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ12345678ee";

    const loaded = try torrent.session.Session.load(std.testing.allocator, input, "/srv/torrents");
    defer loaded.deinit(std.testing.allocator);

    var scratch: [4]torrent.layout.Layout.Span = undefined;
    const ps = try planPieceSpansWithScratch(std.testing.allocator, &loaded, 0, scratch[0..]);
    defer ps.deinit(std.testing.allocator);

    // Scratch buffer was used (not heap-allocated): spans_owned is false.
    try std.testing.expect(!ps.spans_owned);
    try std.testing.expectEqual(@as(usize, 2), ps.spans.len);
}

test "plan verification for multi file piece" {
    const input =
        "d4:infod5:filesl" ++ "d6:lengthi3e4:pathl5:alphaee" ++ "d6:lengthi7e4:pathl4:beta5:gammaeee" ++ "4:name4:root" ++ "12:piece lengthi4e" ++ "6:pieces60:abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ12345678ee";

    const loaded = try torrent.session.Session.load(std.testing.allocator, input, "/srv/torrents");
    defer loaded.deinit(std.testing.allocator);

    const plan = try planPieceVerification(std.testing.allocator, &loaded, 0);
    defer freePiecePlan(std.testing.allocator, plan);

    try std.testing.expectEqual(@as(u32, 0), plan.piece_index);
    try std.testing.expectEqual(@as(u32, 4), plan.piece_length);
    try std.testing.expectEqualStrings("abcdefghijklmnopqrst", plan.expected_hash[0..]);
    try std.testing.expectEqual(@as(usize, 2), plan.spans.len);
    try std.testing.expectEqual(@as(u32, 3), plan.spans[0].length);
    try std.testing.expectEqual(@as(u32, 1), plan.spans[1].length);
}

test "verify piece buffer against expected hash" {
    var hash: [20]u8 = undefined;
    Sha1.hash("spam", &hash, .{});

    const plan = PiecePlan{
        .piece_index = 0,
        .piece_length = 4,
        .expected_hash = hash,
        .spans = &.{},
    };

    try std.testing.expect(try verifyPieceBuffer(plan, "spam"));
    try std.testing.expect(!(try verifyPieceBuffer(plan, "eggs")));
    try std.testing.expectError(error.InvalidPieceDataLength, verifyPieceBuffer(plan, "sp"));
}

test "verify v2 single-piece file uses direct SHA-256 comparison" {
    var expected: [32]u8 = undefined;
    Sha256.hash("test", &expected, .{});

    const plan = PiecePlan{
        .piece_index = 0,
        .piece_length = 4,
        .expected_hash = @as([20]u8, @splat(0)),
        .expected_hash_v2 = expected,
        .hash_type = .sha256,
        .spans = &.{},
    };

    try std.testing.expect(try verifyPieceBuffer(plan, "test"));
    try std.testing.expect(!(try verifyPieceBuffer(plan, "nope")));
}

test "verify v2 multi-piece file requires deferred Merkle verification" {
    const pieces_root = @as([32]u8, @splat(0xAA));
    const plan = PiecePlan{
        .piece_index = 0,
        .piece_length = 4,
        .expected_hash = @as([20]u8, @splat(0)),
        .expected_hash_v2 = pieces_root,
        .hash_type = .sha256,
        .spans = &.{},
        .requires_v2_merkle_verification = true,
    };

    try std.testing.expectError(error.DeferredMerkleVerificationRequired, verifyPieceBuffer(plan, "data"));
}

fn buildV2PlanTestTorrent(
    allocator: std.mem.Allocator,
    pieces_root: [32]u8,
    name: []const u8,
    total_len: u64,
    piece_len: u32,
) ![]u8 {
    var buf = std.ArrayList(u8).empty;
    defer buf.deinit(allocator);

    try buf.appendSlice(allocator, "d4:infod9:file treed");
    try buf.print(allocator, "{d}:{s}", .{ name.len, name });
    try buf.appendSlice(allocator, "d0:d6:lengthi");
    try buf.print(allocator, "{d}", .{total_len});
    try buf.appendSlice(allocator, "e11:pieces root32:");
    try buf.appendSlice(allocator, &pieces_root);
    try buf.appendSlice(allocator, "eee12:meta versioni2e4:name");
    try buf.print(allocator, "{d}:{s}", .{ name.len, name });
    try buf.appendSlice(allocator, "12:piece lengthi");
    try buf.print(allocator, "{d}", .{piece_len});
    try buf.appendSlice(allocator, "eee");

    return buf.toOwnedSlice(allocator);
}

test "plan verification for v2 multi-piece file exposes deferred Merkle marker" {
    const pieces_root = @as([32]u8, @splat(0xA7));
    const input = try buildV2PlanTestTorrent(std.testing.allocator, pieces_root, "plan.bin", 32 * 1024, 16 * 1024);
    defer std.testing.allocator.free(input);

    const loaded = try torrent.session.Session.load(std.testing.allocator, input, "/srv/torrents");
    defer loaded.deinit(std.testing.allocator);

    const plan = try planPieceVerification(std.testing.allocator, &loaded, 0);
    defer freePiecePlan(std.testing.allocator, plan);

    try std.testing.expect(plan.requires_v2_merkle_verification);
    try std.testing.expectEqualSlices(u8, &pieces_root, &plan.expected_hash_v2);
}

test "verifyV2MerkleRoot matches correct piece hashes" {
    const merkle = torrent.merkle;
    const h0 = merkle.hashLeaf("piece0_data");
    const h1 = merkle.hashLeaf("piece1_data");

    // Build the expected root
    var tree = try merkle.MerkleTree.fromPieceHashes(std.testing.allocator, &[_][32]u8{ h0, h1 });
    defer tree.deinit();
    const expected_root = tree.root();

    // Verify correct hashes match
    try std.testing.expect(try verifyV2MerkleRoot(
        std.testing.allocator,
        expected_root,
        &[_][32]u8{ h0, h1 },
        16 * 1024,
    ));

    // Verify wrong hashes don't match
    const wrong = merkle.hashLeaf("wrong_data");
    try std.testing.expect(!(try verifyV2MerkleRoot(
        std.testing.allocator,
        expected_root,
        &[_][32]u8{ wrong, h1 },
        16 * 1024,
    )));
}

test "recheck existing on-disk pieces" {
    var hash0: [20]u8 = undefined;
    Sha1.hash("spam", &hash0, .{});

    var hash1: [20]u8 = undefined;
    Sha1.hash("eggs", &hash1, .{});

    const hashes = hash0 ++ hash1;
    const input = try std.fmt.allocPrint(
        std.testing.allocator,
        "d4:infod6:lengthi8e4:name8:test.bin12:piece lengthi4e6:pieces40:{s}ee",
        .{hashes},
    );
    defer std.testing.allocator.free(input);

    var tmp = fs.tmpDir(.{});
    defer tmp.cleanup();

    const target_root = try fs.path.join(std.testing.allocator, &.{
        ".zig-cache",
        "tmp",
        &tmp.sub_path,
        "download",
    });
    defer std.testing.allocator.free(target_root);

    const session = try torrent.session.Session.load(std.testing.allocator, input, target_root);
    defer session.deinit(std.testing.allocator);

    var verify_io = try io_backend.initWithCapacity(std.testing.allocator, 16);
    defer verify_io.deinit();
    var store = try writer.PieceStore.init(std.testing.allocator, &session, &verify_io);
    defer store.deinit();

    const piece0 = try planPieceVerification(std.testing.allocator, &session, 0);
    defer freePiecePlan(std.testing.allocator, piece0);
    try store.writePiece(&verify_io, piece0.spans, "spam");

    var state = try recheckExistingData(std.testing.allocator, &session, &store, &verify_io, null);
    defer state.deinit(std.testing.allocator);

    try std.testing.expect(state.complete_pieces.has(0));
    try std.testing.expect(!state.complete_pieces.has(1));
    try std.testing.expectEqual(@as(u32, 1), state.complete_pieces.count);
    try std.testing.expectEqual(@as(u64, 4), state.bytes_complete);
}
