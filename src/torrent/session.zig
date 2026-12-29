const std = @import("std");
const blocks = @import("blocks.zig");
const layout = @import("layout.zig");
const metainfo = @import("metainfo.zig");
const manifest = @import("../storage/manifest.zig");

/// Per-torrent loaded session state.
///
/// Hash views refer to the immutable encoded input. Full seeds drop the
/// working views. The original bytes remain available for verification.
pub const Session = struct {
    arena_state: ?std.heap.ArenaAllocator = null,
    torrent_bytes: []const u8,
    metainfo: metainfo.Metainfo,
    layout: layout.Layout,
    manifest: manifest.Manifest,
    /// Borrowed from the daemon for PieceStore preparation.
    roots: @import("../storage/path_confinement.zig").Roots = .{},
    block_size: u32 = blocks.default_block_size,

    /// Active view, absent for a seed or a pure v2 torrent.
    pieces: ?[]const u8 = null,
    /// Validated v1 hashes in torrent_bytes, also after freePieces.
    hashes_in_torrent: []const u8 = "",
    /// Allocator for temporary parsing when a seed first needs hashes.
    pieces_allocator: std.mem.Allocator = undefined,

    /// Own the input independently of the caller.
    pub fn load(
        allocator: std.mem.Allocator,
        torrent_bytes: []const u8,
        target_root: []const u8,
    ) !Session {
        return loadForDownload(allocator, torrent_bytes, target_root);
    }

    /// Phase-explicit alias for `Session.load`. Materialises the v1 piece
    /// hash table; required for any session that may verify pieces it
    /// downloads.
    pub fn loadForDownload(
        allocator: std.mem.Allocator,
        torrent_bytes: []const u8,
        target_root: []const u8,
    ) !Session {
        return loadInternal(allocator, torrent_bytes, target_root, .{ .seeding_only = false });
    }

    /// Phase 2 of the piece-hash lifecycle: load a session WITHOUT
    /// materialising the v1 piece hash table. Suitable only for torrents
    /// already 100% complete and verified (the seeder never consults
    /// piece hashes — peers verify with their own copy).
    ///
    /// Calling `layout.pieceHash(...)` on a seeding-only session returns
    /// `error.PiecesNotLoaded`. Operator-triggered recheck must call
    /// `loadPiecesForRecheck()` first.
    pub fn loadForSeeding(
        allocator: std.mem.Allocator,
        torrent_bytes: []const u8,
        target_root: []const u8,
    ) !Session {
        return loadInternal(allocator, torrent_bytes, target_root, .{ .seeding_only = true });
    }

    /// The caller owns immutable v1 bytes until after deinit. A v2 or
    /// hybrid torrent may replace its encoded piece layers during a run.
    pub fn loadBorrowedV1(
        allocator: std.mem.Allocator,
        torrent_bytes: []const u8,
        target_root: []const u8,
    ) !Session {
        return loadInternal(allocator, torrent_bytes, target_root, .{ .seeding_only = false, .borrow_v1 = true });
    }

    const LoadOptions = struct {
        seeding_only: bool,
        borrow_v1: bool = false,
    };

    fn loadInternal(
        allocator: std.mem.Allocator,
        torrent_bytes: []const u8,
        target_root: []const u8,
        opts: LoadOptions,
    ) !Session {
        var arena_state = std.heap.ArenaAllocator.init(allocator);
        errdefer arena_state.deinit();
        const arena = arena_state.allocator();

        const input = if (opts.borrow_v1) torrent_bytes else try arena.dupe(u8, torrent_bytes);
        const parsed = blk: {
            var tree = std.heap.ArenaAllocator.init(allocator);
            defer tree.deinit();
            break :blk try metainfo.parseWithOptions(arena, input, .{
                .skip_pieces = opts.seeding_only,
                .tree_arena = &tree,
            });
        };
        if (opts.borrow_v1 and parsed.version != .v1) return error.ExpectedV1;
        const built_layout = try layout.build(arena, &parsed);
        const built_manifest = try manifest.build(arena, target_root, parsed, built_layout);

        return .{
            .arena_state = arena_state,
            .torrent_bytes = input,
            .metainfo = parsed,
            .layout = built_layout,
            .manifest = built_manifest,
            .pieces = built_layout.piece_hashes,
            .hashes_in_torrent = parsed.pieces,
            .pieces_allocator = allocator,
        };
    }

    pub fn deinit(self: Session, allocator: std.mem.Allocator) void {
        if (self.arena_state) |arena_state| {
            var arena = arena_state;
            arena.deinit();
        } else {
            manifest.freeManifest(allocator, self.manifest);
            layout.freeLayout(allocator, self.layout);
            metainfo.freeMetainfo(allocator, self.metainfo);
            allocator.free(self.torrent_bytes);
        }
    }

    pub fn geometry(self: *const Session) blocks.Geometry {
        return .{
            .layout = &self.layout,
            .block_size = self.block_size,
        };
    }

    pub fn fileCount(self: Session) usize {
        return self.manifest.files.len;
    }

    pub fn pieceCount(self: Session) u32 {
        return self.layout.piece_count;
    }

    pub fn totalSize(self: Session) u64 {
        return self.layout.total_size;
    }

    /// True if v1 piece hashes are currently in memory.
    pub fn hasPieceHashes(self: *const Session) bool {
        return self.pieces != null;
    }

    /// The v1 hash of a piece, also after `freePieces`.
    pub fn pieceHash(self: *const Session, piece_index: u32) ![20]u8 {
        if (self.layout.pieceHash(piece_index)) |hash| return hash[0..20].* else |err| {
            const at = @as(usize, piece_index) * 20;
            if (at + 20 > self.hashes_in_torrent.len) return err;
            return self.hashes_in_torrent[at..][0..20].*;
        }
    }

    /// Stop exposing the working table to the picker and layout.
    pub fn freePieces(self: *Session) void {
        self.pieces = null;
        self.layout.piece_hashes = null;
        self.metainfo.pieces = "";
    }

    pub fn loadPiecesForRecheck(self: *Session) !void {
        if (self.pieces != null) return;
        if (self.layout.version == .v2) return error.UnsupportedForV2;
        if (self.hashes_in_torrent.len == 0) {
            var scratch = std.heap.ArenaAllocator.init(self.pieces_allocator);
            defer scratch.deinit();
            const parsed = try metainfo.parse(scratch.allocator(), self.torrent_bytes);
            if (parsed.pieces.len == 0) return error.PiecesNotLoaded;
            self.hashes_in_torrent = parsed.pieces;
        }
        self.pieces = self.hashes_in_torrent;
        self.metainfo.pieces = self.hashes_in_torrent;
        self.layout.piece_hashes = self.hashes_in_torrent;
    }
};

test "load single file torrent session" {
    const input =
        "d8:announce14:http://tracker" ++ "4:infod6:lengthi10e4:name8:test.bin12:piece lengthi4e" ++ "6:pieces60:abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ12345678ee";

    var loaded = try Session.load(std.testing.allocator, input, "/srv/torrents");
    defer loaded.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 1), loaded.fileCount());
    try std.testing.expectEqual(@as(u32, 3), loaded.pieceCount());
    try std.testing.expectEqual(@as(u64, 10), loaded.totalSize());
    try std.testing.expectEqualStrings("/srv/torrents/test.bin", loaded.manifest.files[0].full_path);

    const geometry = loaded.geometry();
    try std.testing.expectEqual(@as(u32, 1), try geometry.blockCount(2));
    try std.testing.expectEqual(@as(u32, 2), try geometry.blockSize(2, 0));
}

test "load multi file torrent session" {
    const input =
        "d4:infod5:filesl" ++ "d6:lengthi3e4:pathl5:alphaee" ++ "d6:lengthi7e4:pathl4:beta5:gammaeee" ++ "4:name4:root" ++ "12:piece lengthi4e" ++ "6:pieces60:abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ12345678ee";

    var loaded = try Session.load(std.testing.allocator, input, "/srv/torrents");
    defer loaded.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 2), loaded.fileCount());
    try std.testing.expectEqualStrings("root/alpha", loaded.manifest.files[0].relative_path);
    try std.testing.expectEqualStrings("/srv/torrents/root/beta/gamma", loaded.manifest.files[1].full_path);

    var spans: [2]layout.Layout.Span = undefined;
    const mapped = try loaded.layout.mapPiece(0, spans[0..]);
    try std.testing.expectEqual(@as(usize, 2), mapped.len);
    try std.testing.expectEqual(@as(u32, 3), mapped[0].length);
    try std.testing.expectEqual(@as(u32, 1), mapped[1].length);
}

test "session owns torrent bytes after load" {
    const torrent_bytes = try std.testing.allocator.dupe(
        u8,
        "d4:infod6:lengthi4e4:name8:test.bin12:piece lengthi4e6:pieces20:abcdefghijklmnopqrstee",
    );
    defer std.testing.allocator.free(torrent_bytes);

    var loaded = try Session.load(std.testing.allocator, torrent_bytes, "/srv/torrents");
    defer loaded.deinit(std.testing.allocator);

    @memset(torrent_bytes, 'x');
    try std.testing.expectEqualStrings("test.bin", loaded.metainfo.name);
}

// ── Piece hash lifecycle tests ─────────────────────────────

test "loadForDownload exposes the encoded hash table" {
    const input =
        "d4:infod6:lengthi10e4:name8:test.bin12:piece lengthi4e6:pieces60:abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ12345678ee";

    var sess = try Session.loadForDownload(std.testing.allocator, input, "/srv/torrents");
    defer sess.deinit(std.testing.allocator);

    try std.testing.expect(sess.hasPieceHashes());
    try std.testing.expect(sess.pieces != null);
    try std.testing.expect(sess.layout.piece_hashes != null);

    // Hash for piece 0 reads back correctly.
    const h0 = try sess.layout.pieceHash(0);
    try std.testing.expectEqualStrings("abcdefghijklmnopqrst", h0);
}

test "loadForSeeding skips pieces parsing entirely" {
    const input =
        "d4:infod6:lengthi10e4:name8:test.bin12:piece lengthi4e6:pieces60:abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ12345678ee";

    var sess = try Session.loadForSeeding(std.testing.allocator, input, "/srv/torrents");
    defer sess.deinit(std.testing.allocator);

    // Phase 2 invariant: no pieces in memory.
    try std.testing.expect(!sess.hasPieceHashes());
    try std.testing.expect(sess.pieces == null);
    try std.testing.expect(sess.layout.piece_hashes == null);

    // Layout still answers piece_count from file sizes.
    try std.testing.expectEqual(@as(u32, 3), sess.pieceCount());
    try std.testing.expectEqual(@as(u64, 10), sess.totalSize());

    // pieceHash is unavailable until loadPiecesForRecheck.
    try std.testing.expectError(error.PiecesNotLoaded, sess.layout.pieceHash(0));
}

test "freePieces drops the working view and clears layout pointer" {
    const input =
        "d4:infod6:lengthi10e4:name8:test.bin12:piece lengthi4e6:pieces60:abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ12345678ee";

    var sess = try Session.loadForDownload(std.testing.allocator, input, "/srv/torrents");
    defer sess.deinit(std.testing.allocator);

    try std.testing.expect(sess.hasPieceHashes());

    sess.freePieces();
    try std.testing.expect(!sess.hasPieceHashes());
    try std.testing.expect(sess.layout.piece_hashes == null);
    try std.testing.expectError(error.PiecesNotLoaded, sess.layout.pieceHash(0));

    // Idempotent.
    sess.freePieces();
    try std.testing.expect(!sess.hasPieceHashes());
}

test "loadPiecesForRecheck restores the hash table from torrent_bytes" {
    const input =
        "d4:infod6:lengthi10e4:name8:test.bin12:piece lengthi4e6:pieces60:abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ12345678ee";

    var sess = try Session.loadForSeeding(std.testing.allocator, input, "/srv/torrents");
    defer sess.deinit(std.testing.allocator);

    try std.testing.expect(!sess.hasPieceHashes());
    try sess.loadPiecesForRecheck();
    try std.testing.expect(sess.hasPieceHashes());

    const h0 = try sess.layout.pieceHash(0);
    try std.testing.expectEqualStrings("abcdefghijklmnopqrst", h0);

    // Re-call is a no-op (already loaded).
    try sess.loadPiecesForRecheck();
    try std.testing.expect(sess.hasPieceHashes());
}

test "pure v2 sessions have no piece hashes regardless of load mode" {
    const pr = @as([32]u8, @splat(0xAA));
    const input = "d4:infod9:file treed8:test.bind0:d6:lengthi5e11:pieces root32:" ++ pr ++ "eee12:meta versioni2e4:name4:test12:piece lengthi16384eee";

    var sess = try Session.loadForDownload(std.testing.allocator, input, "/srv/torrents");
    defer sess.deinit(std.testing.allocator);

    try std.testing.expectError(error.ExpectedV1, Session.loadBorrowedV1(std.testing.allocator, input, "/data"));
    try std.testing.expect(sess.layout.version == .v2);
    try std.testing.expect(sess.pieces == null);
    try std.testing.expect(sess.layout.piece_hashes == null);

    // freePieces is a safe no-op on v2.
    sess.freePieces();
    // loadPiecesForRecheck rejects v2.
    try std.testing.expectError(error.UnsupportedForV2, sess.loadPiecesForRecheck());
}

test "file lengths whose sum does not fit are an error" {
    const huge = "d6:lengthi9223372036854775807e4:pathl1:aee";
    const end = "e4:name1:x12:piece lengthi16384e6:pieces20:aaaaaaaaaaaaaaaaaaaaee";
    const torrents = [_][]const u8{
        // The sum wraps to 1 byte, which is one piece, as `pieces` says.
        "d4:infod5:filesl" ++ huge ++ huge ++ "d6:lengthi3e4:pathl1:bee" ++ end,
        // The sum fits in 64 bits, but not when it is rounded up to a piece.
        "d4:infod5:filesl" ++ huge ++ huge ++ end,
    };
    for (torrents) |torrent| {
        try std.testing.expectError(error.TorrentTooLarge, Session.loadForDownload(std.testing.allocator, torrent, "/srv/torrents"));
        try std.testing.expectError(error.TorrentTooLarge, Session.loadForSeeding(std.testing.allocator, torrent, "/srv/torrents"));
    }
}

test "a session refuses a piece with more blocks than a u16 counts" {
    const start = "d4:infod6:lengthi5e4:name1:a12:piece lengthi";
    const end = "e6:pieces20:aaaaaaaaaaaaaaaaaaaaee";
    inline for (.{ "1073741824", "4294967295" }) |length| {
        const torrent = start ++ length ++ end;
        try std.testing.expectError(error.InvalidPieceLength, Session.load(std.testing.allocator, torrent, "/srv/torrents"));
        try std.testing.expectError(error.InvalidPieceLength, Session.loadForSeeding(std.testing.allocator, torrent, "/srv/torrents"));
        try std.testing.expectError(error.InvalidPieceLength, Session.loadBorrowedV1(std.testing.allocator, torrent, "/srv/torrents"));
    }
    const largest = try Session.load(std.testing.allocator, start ++ "1073725440" ++ end, "/srv/torrents");
    defer largest.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(u32, 1), try largest.geometry().blockCount(0));
}

test "borrowed v1 session reuses the input for paths and hashes across recheck" {
    const input = "d4:infod5:filesld6:lengthi4e4:pathl1:aeee4:name1:t12:piece lengthi4e6:pieces20:abcdefghijklmnopqrstee";
    var loaded = try Session.loadBorrowedV1(std.testing.allocator, input, "/data");
    defer loaded.deinit(std.testing.allocator);
    try std.testing.expect(loaded.torrent_bytes.ptr == input.ptr);
    try std.testing.expectEqualStrings("a", loaded.layout.files[0].path[0]);
    const hashes = loaded.pieces.?;
    try std.testing.expect(hashes.ptr == input.ptr + input.len - 22);
    loaded.freePieces();
    try std.testing.expectEqualStrings("abcdefghijklmnopqrst", &(try loaded.pieceHash(0)));
    try loaded.loadPiecesForRecheck();
    try std.testing.expect(loaded.pieces.?.ptr == hashes.ptr);
}
