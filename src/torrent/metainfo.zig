const std = @import("std");
const bencode = @import("bencode.zig");
const info_hash = @import("info_hash.zig");
const merkle = @import("merkle.zig");
const file_tree = @import("file_tree.zig");
const blocks = @import("blocks.zig");

/// The largest piece: 65535 blocks, because the downloader counts the blocks
/// of a piece in a u16. 1 GiB is one block more. A v2 piece is a power of two,
/// which makes its limit 512 MiB. libtorrent stops at 32767 blocks.
pub const max_piece_length: u32 = std.math.maxInt(u16) * blocks.default_block_size;

/// Operational ceiling on pieces per torrent (2,097,152, matching libtorrent's
/// default `max_pieces`). Prevents a tiny pure-v2 metainfo from triggering
/// multi-gigabyte `PieceTracker` / `MissingHashes` allocations while still
/// supporting 32 TiB at 16 MiB pieces (or 1 PiB at 512 MiB pieces).
pub const max_piece_count: u32 = 2 * 1024 * 1024;

comptime {
    std.debug.assert(blocks.blockCount(max_piece_length, blocks.default_block_size) == std.math.maxInt(u16));
    std.debug.assert(blocks.blockCount(max_piece_length + 1, blocks.default_block_size) > std.math.maxInt(u16));
}

/// Torrent version: v1 (BEP 3), v2 (BEP 52), or hybrid (both).
pub const TorrentVersion = enum {
    v1, // traditional: has "pieces" but no "file tree"
    v2, // pure v2: has "file tree" but no "pieces"
    hybrid, // both v1 and v2 metadata present
};

/// Per-file metadata from BEP 52 v2 file tree.
pub const V2File = struct {
    path: []const []const u8,
    length: u64,
    pieces_root: [32]u8, // SHA-256 Merkle root for this file
    /// The hashes of its pieces, checked against the root. Null if the file
    /// has one piece, whose hash is the root, or if the torrent does not say,
    /// as after a magnet link. Borrowed from the input, like all strings.
    piece_layer: ?[]const [32]u8 = null,
};

pub const Metainfo = struct {
    /// Names the torrent and its swarm. As in qBittorrent, a pure v2 torrent
    /// has the start of its v2 hash here (BEP 52), every other the SHA-1.
    info_hash: [20]u8,
    announce: ?[]const u8,
    /// Tracker URLs grouped by tier, in metainfo order.
    announce_list: []const []const []const u8 = &.{},
    comment: ?[]const u8,
    created_by: ?[]const u8,
    creation_date: ?i64 = null,
    name: []const u8,
    piece_length: u32,
    pieces: []const u8 = "", // may be empty for pure v2
    private: bool = false,
    /// Per-file metadata. `[]const File` rather than `[]File` because no
    /// production code mutates the slice contents post-parse — keeps test
    /// struct literals (which use stack-allocated const arrays) coercible
    /// without `@constCast`. Production parse path still owns the heap
    /// allocation and frees it via `freeMetainfo`.
    files: []const File,

    // BEP 19: GetRight-style web seed URLs (url-list key)
    url_list: []const []const u8 = &.{},
    // BEP 17: Hoffman-style HTTP seed URLs (httpseeds key)
    http_seeds: []const []const u8 = &.{},

    // v2 fields (BEP 52)
    version: TorrentVersion = .v1,
    info_hash_v2: ?[32]u8 = null, // SHA-256 info-hash (null for pure v1)
    file_tree_v2: ?[]V2File = null, // v2 per-file metadata

    /// There is one file, and it is in a folder. See `isMultiFile`.
    lone_file_has_folder: bool = false,

    /// The zero bytes after the last file.
    padding_at_end: u64 = 0,

    pub const File = struct {
        length: u64,
        path: []const []const u8,
        /// The zero bytes between the file before this one and this one. They
        /// come from the padding files (BEP 47), which are not in `files`: the
        /// pieces have these bytes, but the disk does not.
        padding_before: u64 = 0,
    };

    pub fn hasPadding(self: Metainfo) bool {
        for (self.files) |file| if (file.padding_before > 0) return true;
        return self.padding_at_end > 0;
    }

    pub fn pieceCount(self: Metainfo) !u32 {
        if (self.version == .v2) {
            // For v2, piece count is derived from file sizes and piece_length
            return self.pieceCountFromFiles();
        }
        // For v1/hybrid: prefer the pieces table when present (authoritative —
        // catches torrents with extra/missing trailing data), but fall back to
        // file-size-derived count when pieces have been freed for seeding-only
        // (Phase 2 of the piece-hash lifecycle).
        if (self.pieces.len > 0) {
            return std.math.cast(u32, self.pieces.len / 20) orelse error.PieceCountOverflow;
        }
        return self.pieceCountFromFileSizes();
    }

    /// Compute piece count from v1 file sizes and piece_length. Used when the
    /// v1 `pieces` table is not materialised (Phase 2 seeding-only load).
    pub fn pieceCountFromFileSizes(self: Metainfo) !u32 {
        if (self.piece_length == 0) return error.InvalidPieceLength;
        const total = self.totalSize();
        if (total == 0) return error.EmptyTorrentData;
        const count = (total + self.piece_length - 1) / self.piece_length;
        return std.math.cast(u32, count) orelse error.PieceCountOverflow;
    }

    /// Compute piece count for v2 torrents from file tree metadata.
    /// In v2, pieces are file-aligned, so each file contributes ceil(length / piece_length) pieces.
    /// Requires v2 file tree metadata; returns error.V2FileTreeRequired if absent.
    pub fn pieceCountFromFiles(self: Metainfo) !u32 {
        return v2PieceCount(self.file_tree_v2 orelse return error.V2FileTreeRequired, self.piece_length);
    }

    pub fn pieceHash(self: Metainfo, piece_index: u32) ![]const u8 {
        if (piece_index >= try self.pieceCount()) {
            return error.InvalidPieceIndex;
        }
        if (self.version == .v2) {
            return error.UnsupportedForV2;
        }
        // Phase 2 of the piece-hash lifecycle: pieces may have been skipped
        // entirely (parseSeedingOnly) or freed mid-session (Session.freePieces).
        if (self.pieces.len == 0) {
            return error.PiecesNotLoaded;
        }

        const start = @as(usize, piece_index) * 20;
        return self.pieces[start .. start + 20];
    }

    pub fn totalSize(self: Metainfo) u64 {
        var total = self.padding_at_end;
        for (self.files) |file| {
            total += file.padding_before + file.length;
        }
        return total;
    }

    /// Whether the files are in a folder with the name of the torrent. That
    /// follows from the format (BEP 3), not from the number of files.
    pub fn isMultiFile(self: Metainfo) bool {
        return self.files.len > 1 or self.lone_file_has_folder;
    }

    /// Returns true if this torrent has v2 metadata (pure v2 or hybrid).
    pub fn hasV2(self: Metainfo) bool {
        return self.version == .v2 or self.version == .hybrid;
    }

    /// Returns true if this torrent has v1 metadata (pure v1 or hybrid).
    pub fn hasV1(self: Metainfo) bool {
        return self.version == .v1 or self.version == .hybrid;
    }
};

/// As in libtorrent, `meta version` tells whether there is a v2 part, and a list
/// of files or a length whether there is a v1 part.
pub fn detectVersion(info: []const bencode.Value.Entry) !TorrentVersion {
    const has_v1 = bencode.dictGet(info, "files") != null or bencode.dictGet(info, "length") != null;
    const has_file_tree = bencode.dictGet(info, "file tree") != null;
    const meta_version = bencode.dictGet(info, "meta version") orelse bencode.Value{ .integer = 1 };
    if (meta_version != .integer or meta_version.integer < 2) {
        return if (has_file_tree and !has_v1) error.MissingMetaVersion else .v1;
    }
    if (meta_version.integer > 2) return error.UnknownMetaVersion;
    if (!has_file_tree) return error.MissingFileTree;
    return if (has_v1) .hybrid else .v2;
}

/// Each file has its own pieces. The sum never wraps: a file has fewer pieces
/// than 2^64, and the count stops at `max_piece_count`.
fn v2PieceCount(v2_files: []const V2File, piece_length: u32) error{ InvalidPieceLength, PieceCountOverflow }!u32 {
    if (piece_length == 0) return error.InvalidPieceLength;
    var total: u32 = 0;
    for (v2_files) |file| {
        const count = file.length / piece_length + @intFromBool(file.length % piece_length != 0);
        if (count > max_piece_count) return error.PieceCountOverflow;
        total = std.math.add(u32, total, @intCast(count)) catch return error.PieceCountOverflow;
        if (total > max_piece_count) return error.PieceCountOverflow;
    }
    return total;
}

pub fn parse(allocator: std.mem.Allocator, input: []const u8) !Metainfo {
    return parseWithOptions(allocator, input, .{});
}

/// Parse a torrent's metainfo without materialising the v1 `pieces` field.
///
/// Used by Phase 2 of the piece-hash lifecycle (see `docs/piece-hash-lifecycle.md`):
/// when a session is loaded for a torrent already 100% complete, the per-piece
/// SHA-1 table buys nothing for seeding (the downloading peer verifies with their
/// own copy). Skipping the field leaves its view empty until recheck.
///
/// Validation that the `pieces` field is present and well-formed is intentionally
/// skipped — for already-complete torrents the data has already been verified
/// against this table at least once. Recheck must call
/// `Session.loadPiecesForRecheck()` first to re-materialise the field.
pub fn parseSeedingOnly(allocator: std.mem.Allocator, input: []const u8) !Metainfo {
    return parseWithOptions(allocator, input, .{ .skip_pieces = true });
}

pub const ParseOptions = struct {
    /// When true, the v1 `pieces` field is not extracted from the bencode tree.
    /// The returned `Metainfo.pieces` is left as an empty slice. The field is
    /// still required to be present for v1/hybrid torrents (its presence is
    /// part of the format), but its bytes are not read.
    skip_pieces: bool = false,
    /// Tree nodes are temporary. Strings always refer to input, and all
    /// returned arrays use the result allocator.
    tree_arena: ?*std.heap.ArenaAllocator = null,
};

pub fn parseWithOptions(
    allocator: std.mem.Allocator,
    input: []const u8,
    options: ParseOptions,
) !Metainfo {
    const sha1 = try info_hash.compute(input);
    const tree_allocator = if (options.tree_arena) |arena| arena.allocator() else allocator;
    const root = try bencode.parseFile(tree_allocator, input);
    defer if (options.tree_arena == null) bencode.freeValue(allocator, root);

    const root_dict = try expectDict(root);
    const info = try expectDict(try getRequired(root_dict, "info"));

    const version = try detectVersion(info);
    const name = try expectBytes(try getRequired(info, "name"));
    const piece_length = try expectU32(try getRequired(info, "piece length"));
    if (piece_length == 0 or piece_length > max_piece_length) return error.InvalidPieceLength;
    if (version != .v1 and (piece_length < merkle.block_size or !std.math.isPowerOfTwo(piece_length))) return error.InvalidPieceLength;

    // v1 pieces field: required for v1 and hybrid, absent for pure v2.
    // skip_pieces leaves the bytes unread (Phase 2 seeding-only fast path).
    var pieces: []const u8 = "";
    if (version == .v1 or version == .hybrid) {
        if (options.skip_pieces) {
            // Sanity-check presence without reading the bytes; the actual
            // field validation runs only when pieces are materialised
            // (e.g. via Session.loadPiecesForRecheck).
            _ = try getRequired(info, "pieces");
        } else {
            pieces = try expectBytes(try getRequired(info, "pieces"));
            if (pieces.len == 0 or pieces.len % 20 != 0) {
                return error.InvalidPiecesField;
            }
            if (pieces.len / 20 > max_piece_count) return error.PieceCountOverflow;
        }
    }

    // v1 file list: required for v1, populated from v1 fields for hybrid
    var files: []Metainfo.File = &.{};
    var padding_at_end: u64 = 0;
    if (version == .v1 or version == .hybrid) {
        files = if (bencode.dictGet(info, "files")) |value|
            try parseMultiFileList(allocator, try expectList(value), &padding_at_end)
        else
            try parseSingleFileList(allocator, try expectU64(try getRequired(info, "length")), name);
    }
    errdefer freeFiles(allocator, files);

    // v2 file tree: required for v2 and hybrid
    var file_tree_v2: ?[]V2File = null;
    if (version == .v2 or version == .hybrid) {
        const ft_val = try getRequired(info, "file tree");
        const ft_dict = try expectDict(ft_val);
        file_tree_v2 = try file_tree.parseFileTree(allocator, ft_dict);
    }
    errdefer {
        if (file_tree_v2) |ft| file_tree.freeV2Files(allocator, ft);
    }

    if (file_tree_v2) |v2_files| {
        if (bencode.dictGet(root_dict, "piece layers")) |value| {
            try addPieceLayers(allocator, v2_files, try expectDict(value), piece_length);
        }
        // No piece layer bounds the lengths that a file tree claims.
        _ = try v2PieceCount(v2_files, piece_length);
    }

    // For pure v2, populate the v1 files array from the file tree for compatibility
    if (version == .v2) {
        if (file_tree_v2) |ft| {
            files = try filesFromV2Tree(allocator, ft);
        }
    }

    // Offsets in a file are signed 64-bit numbers, and rounding the size up to a
    // piece must not overflow either. Two such numbers always fit in 64 bits.
    var total = padding_at_end;
    for (files) |file| {
        for ([_]u64{ file.padding_before, file.length }) |part| {
            total = std.math.add(u64, total, part) catch return error.TorrentTooLarge;
            if (total > std.math.maxInt(i64)) return error.TorrentTooLarge;
        }
    }

    if (version == .hybrid) try matchHybridFiles(allocator, info, files, padding_at_end, &file_tree_v2.?, piece_length);

    // v2 info-hash (SHA-256)
    var info_hash_v2: ?[32]u8 = null;
    if (version == .v2 or version == .hybrid) {
        info_hash_v2 = try info_hash.computeV2(input);
    }

    const announce_list = if (bencode.dictGet(root_dict, "announce-list")) |value|
        try parseAnnounceList(allocator, value)
    else
        &.{};
    errdefer freeAnnounceList(allocator, announce_list);

    // BEP 19: url-list (GetRight-style web seeds)
    const url_list = if (bencode.dictGet(root_dict, "url-list")) |value|
        try parseUrlList(allocator, value)
    else
        try allocator.alloc([]const u8, 0);
    errdefer allocator.free(url_list);

    // BEP 17: httpseeds (Hoffman-style HTTP seeds)
    const http_seeds = if (bencode.dictGet(root_dict, "httpseeds")) |value|
        try parseStringList(allocator, value)
    else
        try allocator.alloc([]const u8, 0);
    errdefer allocator.free(http_seeds);

    const creation_date = if (bencode.dictGet(root_dict, "creation date")) |value| blk: {
        const raw = try expectU64(value);
        break :blk std.math.cast(i64, raw) orelse return error.IntegerOverflow;
    } else null;

    return .{
        .info_hash = if (version == .v2) info_hash_v2.?[0..20].* else sha1,
        .announce = if (bencode.dictGet(root_dict, "announce")) |value| try expectBytes(value) else null,
        .announce_list = announce_list,
        .url_list = url_list,
        .http_seeds = http_seeds,
        .comment = if (bencode.dictGet(root_dict, "comment")) |value| try expectBytes(value) else null,
        .created_by = if (bencode.dictGet(root_dict, "created by")) |value| try expectBytes(value) else null,
        .creation_date = creation_date,
        .name = name,
        .piece_length = piece_length,
        .pieces = pieces,
        .private = if (bencode.dictGet(info, "private")) |v| (try expectU64(v)) == 1 else false,
        .files = files,
        .padding_at_end = padding_at_end,
        .version = version,
        .info_hash_v2 = info_hash_v2,
        .file_tree_v2 = file_tree_v2,
        // A v2 torrent has no `files` list. As in libtorrent, one file at the
        // top of its tree is the torrent itself.
        .lone_file_has_folder = files.len == 1 and
            (bencode.dictGet(info, "files") != null or (version == .v2 and files[0].path.len > 1)),
    };
}

/// Both parts of a hybrid torrent must have the same files at the same places
/// (BEP 52). Then puts the v2 files in the order of `files`, with the same
/// number of them. Only empty files may differ, as in libtorrent.
fn matchHybridFiles(
    allocator: std.mem.Allocator,
    info: []const bencode.Value.Entry,
    files: []const Metainfo.File,
    padding_at_end: u64,
    v2_files: *[]V2File,
    piece_length: u32,
) !void {
    var matched: std.ArrayList(V2File) = try .initCapacity(allocator, files.len);
    errdefer {
        for (matched.items) |file| allocator.free(file.path);
        matched.deinit(allocator);
    }

    // `files` with the padding files. Programs that write `path` in another
    // encoding add one in UTF-8, like the names in the tree.
    var entries: []const bencode.Value = if (bencode.dictGet(info, "files")) |list| try expectList(list) else &.{};
    var next: usize = 0;
    // Where the last file ends, and where the piece after it begins.
    var end: u64 = 0;
    var place: u64 = 0;
    var offset: u64 = 0;
    for (files) |file| {
        while (entries.len > 0 and isPadding(try expectDict(entries[0]))) entries = entries[1..];
        const utf8_path: []const bencode.Value = if (entries.len > 0)
            (if (bencode.dictGet(try expectDict(entries[0]), "path.utf-8")) |path| try expectList(path) else &.{})
        else if (bencode.dictGet(info, "name.utf-8")) |name|
            &.{name}
        else
            &.{};
        entries = entries[@min(1, entries.len)..];

        offset += file.padding_before;
        if (file.length == 0) {
            matched.appendAssumeCapacity(.{ .path = try allocator.dupe([]const u8, file.path), .length = 0, .pieces_root = @splat(0) });
            continue;
        }
        while (next < v2_files.len and v2_files.*[next].length == 0) next += 1;
        if (next == v2_files.len) return error.HybridFilesDiffer;
        var v2_file = v2_files.*[next];
        next += 1;
        if (v2_file.length != file.length or offset != place) return error.HybridFilesDiffer;
        if (!isSamePath(v2_file.path, file.path) and !isValuePath(v2_file.path, utf8_path)) return error.HybridFilesDiffer;
        v2_file.path = try allocator.dupe([]const u8, v2_file.path);
        matched.appendAssumeCapacity(v2_file);
        offset += file.length;
        end = offset;
        place = std.mem.alignForward(u64, offset, piece_length);
    }
    for (v2_files.*[next..]) |file| if (file.length > 0) return error.HybridFilesDiffer;
    // Older versions of libtorrent leave out the padding after the last file.
    const total = offset + padding_at_end;
    if (total != end and total != place) return error.HybridFilesDiffer;

    const old = v2_files.*;
    v2_files.* = try matched.toOwnedSlice(allocator);
    file_tree.freeV2Files(allocator, old);
}

fn isSamePath(a: []const []const u8, b: []const []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| if (!std.mem.eql(u8, x, y)) return false;
    return true;
}

fn isValuePath(a: []const []const u8, b: []const bencode.Value) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| if (y != .bytes or !std.mem.eql(u8, x, y.bytes)) return false;
    return true;
}

fn addPieceLayers(allocator: std.mem.Allocator, v2_files: []V2File, layers: []const bencode.Value.Entry, piece_length: u32) !void {
    const Layer = struct { hashes: []const [32]u8, is_checked: bool = false };
    var by_root: std.StringHashMapUnmanaged(Layer) = .empty;
    defer by_root.deinit(allocator);
    for (layers) |entry| {
        const bytes = try expectBytes(entry.value);
        if (bytes.len % 32 != 0) return error.InvalidPieceLayer;
        try by_root.put(allocator, entry.key, .{ .hashes = std.mem.bytesAsSlice([32]u8, bytes) });
    }

    const padding = merkle.emptyPieceHash(piece_length);
    for (v2_files) |*file| {
        if (file.length <= piece_length) continue;
        const layer = by_root.getPtr(&file.pieces_root) orelse continue;
        if (layer.hashes.len != try std.math.divCeil(u64, file.length, piece_length)) return error.InvalidPieceLayer;
        // Many files may have the same root, and a layer may be large.
        if (!layer.is_checked) {
            var tree = try merkle.MerkleTree.fromPieceHashesPadded(allocator, layer.hashes, padding);
            defer tree.deinit();
            if (!std.mem.eql(u8, &tree.root(), &file.pieces_root)) return error.InvalidPieceLayer;
            layer.is_checked = true;
        }
        file.piece_layer = layer.hashes;
    }
}

fn parseAnnounceList(allocator: std.mem.Allocator, value: bencode.Value) ![]const []const []const u8 {
    const tiers = try expectList(value);
    const announce_list = try allocator.alloc([]const []const u8, tiers.len);
    var filled: usize = 0;
    errdefer {
        for (announce_list[0..filled]) |urls| allocator.free(urls);
        allocator.free(announce_list);
    }

    for (tiers) |tier| {
        const tier_list = try expectList(tier);
        const urls = try allocator.alloc([]const u8, tier_list.len);
        errdefer allocator.free(urls);
        for (urls, tier_list) |*url, url_value| url.* = try expectBytes(url_value);
        announce_list[filled] = urls;
        filled += 1;
    }

    return announce_list;
}

fn freeAnnounceList(allocator: std.mem.Allocator, tiers: []const []const []const u8) void {
    for (tiers) |urls| allocator.free(urls);
    allocator.free(tiers);
}

pub fn freeMetainfo(allocator: std.mem.Allocator, meta: Metainfo) void {
    freeAnnounceList(allocator, meta.announce_list);
    if (meta.url_list.len > 0) allocator.free(meta.url_list);
    if (meta.http_seeds.len > 0) allocator.free(meta.http_seeds);
    freeFiles(allocator, meta.files);
    if (meta.file_tree_v2) |ft| {
        file_tree.freeV2Files(allocator, ft);
    }
}

fn freeFiles(allocator: std.mem.Allocator, files: []const Metainfo.File) void {
    for (files) |file| {
        allocator.free(file.path);
    }
    if (files.len > 0) allocator.free(files);
}

fn filesFromV2Tree(allocator: std.mem.Allocator, ft: []const V2File) ![]Metainfo.File {
    var files = try allocator.alloc(Metainfo.File, ft.len);
    var initialized: usize = 0;
    errdefer {
        for (files[0..initialized]) |file| {
            allocator.free(file.path);
        }
        allocator.free(files);
    }

    for (ft, 0..) |v2f, i| {
        const path_copy = try allocator.alloc([]const u8, v2f.path.len);
        @memcpy(path_copy, v2f.path);
        files[i] = .{
            .length = v2f.length,
            .path = path_copy,
        };
        initialized += 1;
    }

    return files;
}

/// Parse BEP 19 url-list: can be a single string or a list of strings.
fn parseUrlList(allocator: std.mem.Allocator, value: bencode.Value) ![]const []const u8 {
    switch (value) {
        .bytes => |url| {
            const result = try allocator.alloc([]const u8, 1);
            result[0] = url;
            return result;
        },
        .list => |list| {
            var urls = std.ArrayList([]const u8).empty;
            defer urls.deinit(allocator);
            for (list) |item| {
                const url = expectBytes(item) catch continue;
                try urls.append(allocator, url);
            }
            return urls.toOwnedSlice(allocator);
        },
        else => return try allocator.alloc([]const u8, 0),
    }
}

/// Parse a bencode list of strings (used for BEP 17 httpseeds).
fn parseStringList(allocator: std.mem.Allocator, value: bencode.Value) ![]const []const u8 {
    const list = expectList(value) catch return try allocator.alloc([]const u8, 0);
    var urls = std.ArrayList([]const u8).empty;
    defer urls.deinit(allocator);
    for (list) |item| {
        const url = expectBytes(item) catch continue;
        try urls.append(allocator, url);
    }
    return urls.toOwnedSlice(allocator);
}

fn parseSingleFileList(
    allocator: std.mem.Allocator,
    length: u64,
    name: []const u8,
) ![]Metainfo.File {
    const path = try allocator.alloc([]const u8, 1);
    errdefer allocator.free(path);
    path[0] = name;

    const files = try allocator.alloc(Metainfo.File, 1);
    files[0] = .{
        .length = length,
        .path = path,
    };
    return files;
}

fn parseMultiFileList(
    allocator: std.mem.Allocator,
    values: []const bencode.Value,
    padding_at_end: *u64,
) ![]Metainfo.File {
    var files: std.ArrayList(Metainfo.File) = try .initCapacity(allocator, values.len);
    errdefer {
        for (files.items) |file| allocator.free(file.path);
        files.deinit(allocator);
    }

    var padding: u64 = 0;
    for (values) |value| {
        const entry = try expectDict(value);
        const length = try expectU64(try getRequired(entry, "length"));
        if (isPadding(entry)) {
            padding = std.math.add(u64, padding, length) catch return error.TorrentTooLarge;
            continue;
        }
        files.appendAssumeCapacity(.{
            .length = length,
            .path = try parsePath(allocator, try expectList(try getRequired(entry, "path"))),
            .padding_before = padding,
        });
        padding = 0;
    }
    if (values.len > 0 and files.items.len == 0) return error.EmptyTorrentData;
    if (padding > std.math.maxInt(i64)) return error.TorrentTooLarge;

    padding_at_end.* = padding;
    return files.toOwnedSlice(allocator);
}

/// BEP 47. BitComet marks its padding files only by their name.
pub fn isPadding(file: []const bencode.Value.Entry) bool {
    if (bencode.dictGet(file, "attr")) |attr| {
        if (attr == .bytes and std.mem.findScalar(u8, attr.bytes, 'p') != null) return true;
    }
    const path = expectList(bencode.dictGet(file, "path") orelse return false) catch return false;
    return path.len > 0 and path[path.len - 1] == .bytes and
        std.mem.startsWith(u8, path[path.len - 1].bytes, "_____padding_file_");
}

fn parsePath(
    allocator: std.mem.Allocator,
    components: []const bencode.Value,
) ![]const []const u8 {
    if (components.len == 0) {
        return error.InvalidFilePath;
    }

    const path = try allocator.alloc([]const u8, components.len);
    errdefer allocator.free(path);

    for (components, 0..) |component, index| {
        path[index] = try expectBytes(component);
    }

    return path;
}

fn getRequired(dict: []const bencode.Value.Entry, key: []const u8) !bencode.Value {
    return bencode.dictGet(dict, key) orelse error.MissingRequiredField;
}

const BencodeTypeError = error{
    UnexpectedBencodeType,
    NegativeInteger,
    IntegerOverflow,
};

fn expectDict(value: bencode.Value) BencodeTypeError![]const bencode.Value.Entry {
    return switch (value) {
        .dict => |dict| dict,
        else => error.UnexpectedBencodeType,
    };
}

fn expectList(value: bencode.Value) BencodeTypeError![]const bencode.Value {
    return switch (value) {
        .list => |list| list,
        else => error.UnexpectedBencodeType,
    };
}

fn expectBytes(value: bencode.Value) BencodeTypeError![]const u8 {
    return switch (value) {
        .bytes => |bytes| bytes,
        else => error.UnexpectedBencodeType,
    };
}

fn expectU32(value: bencode.Value) BencodeTypeError!u32 {
    const integer = try expectU64(value);
    return std.math.cast(u32, integer) orelse error.IntegerOverflow;
}

fn expectU64(value: bencode.Value) BencodeTypeError!u64 {
    return switch (value) {
        .integer => |integer| {
            if (integer < 0) return error.NegativeInteger;
            return @intCast(integer);
        },
        else => error.UnexpectedBencodeType,
    };
}

test "parse single file torrent metainfo" {
    const input =
        "d8:announce14:http://tracker" ++ "10:created by6:varuna" ++ "4:infod6:lengthi5e" ++ "4:name8:test.bin" ++ "12:piece lengthi16384e" ++ "6:pieces20:abcdefghijklmnopqrstee";

    const metainfo = try parse(std.testing.allocator, input);
    defer freeMetainfo(std.testing.allocator, metainfo);

    try std.testing.expectEqual(try info_hash.compute(input), metainfo.info_hash);
    try std.testing.expectEqualStrings("http://tracker", metainfo.announce.?);
    try std.testing.expectEqualStrings("varuna", metainfo.created_by.?);
    try std.testing.expectEqualStrings("test.bin", metainfo.name);
    try std.testing.expectEqual(@as(u32, 16384), metainfo.piece_length);
    try std.testing.expectEqualStrings("abcdefghijklmnopqrst", metainfo.pieces);
    try std.testing.expectEqual(@as(usize, 1), metainfo.files.len);
    try std.testing.expectEqual(@as(u64, 5), metainfo.files[0].length);
    try std.testing.expectEqual(@as(usize, 1), metainfo.files[0].path.len);
    try std.testing.expectEqualStrings("test.bin", metainfo.files[0].path[0]);
}

test "parse multi file torrent metainfo" {
    const input =
        "d4:infod5:filesl" ++ "d6:lengthi3e4:pathl5:alphaee" ++ "d6:lengthi7e4:pathl4:beta5:gammaeee" ++ "4:name4:root" ++ "12:piece lengthi16384e" ++ "6:pieces20:abcdefghijklmnopqrstee";

    const metainfo = try parse(std.testing.allocator, input);
    defer freeMetainfo(std.testing.allocator, metainfo);

    try std.testing.expectEqual(try info_hash.compute(input), metainfo.info_hash);
    try std.testing.expectEqualStrings("root", metainfo.name);
    try std.testing.expectEqual(@as(usize, 2), metainfo.files.len);
    try std.testing.expectEqual(@as(u64, 3), metainfo.files[0].length);
    try std.testing.expectEqualStrings("alpha", metainfo.files[0].path[0]);
    try std.testing.expectEqual(@as(u64, 7), metainfo.files[1].length);
    try std.testing.expectEqualStrings("beta", metainfo.files[1].path[0]);
    try std.testing.expectEqualStrings("gamma", metainfo.files[1].path[1]);
}

test "reject invalid pieces length" {
    const input =
        "d4:infod6:lengthi5e4:name8:test.bin12:piece lengthi16384e6:pieces3:abcee";

    try std.testing.expectError(error.InvalidPiecesField, parse(std.testing.allocator, input));
}

test "piece hash accessors expose torrent piece metadata" {
    const input =
        "d4:infod6:lengthi10e4:name8:test.bin12:piece lengthi4e6:pieces60:abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ12345678ee";

    const info = try parse(std.testing.allocator, input);
    defer freeMetainfo(std.testing.allocator, info);

    try std.testing.expectEqual(@as(u32, 3), try info.pieceCount());
    try std.testing.expectEqualStrings("abcdefghijklmnopqrst", try info.pieceHash(0));
    try std.testing.expectEqualStrings("UVWXYZ12345678", (try info.pieceHash(2))[6..]);
    try std.testing.expectEqual(@as(u64, 10), info.totalSize());
    try std.testing.expect(!info.isMultiFile());
    try std.testing.expectError(error.InvalidPieceIndex, info.pieceHash(3));
}

test "parse private flag in metainfo" {
    const input =
        "d4:infod6:lengthi5e4:name8:test.bin12:piece lengthi16384e6:pieces20:abcdefghijklmnopqrst7:privatei1eee";

    const metainfo = try parse(std.testing.allocator, input);
    defer freeMetainfo(std.testing.allocator, metainfo);

    try std.testing.expect(metainfo.private);
}

test "non-private torrent defaults to false" {
    const input =
        "d4:infod6:lengthi5e4:name8:test.bin12:piece lengthi16384e6:pieces20:abcdefghijklmnopqrstee";

    const metainfo = try parse(std.testing.allocator, input);
    defer freeMetainfo(std.testing.allocator, metainfo);

    try std.testing.expect(!metainfo.private);
}

test "reject non-dictionary torrent root" {
    // `info_hash.findInfoBytes` runs before bencode parse and rejects
    // a non-dict root with `UnexpectedByte` (it expects 'd' at offset 0).
    // The test gets the earlier error rather than the expectDict
    // `UnexpectedBencodeType` it was originally written against.
    try std.testing.expectError(
        error.UnexpectedByte,
        parse(std.testing.allocator, "li1ei2ee"),
    );
}

test "reject non-integer piece length" {
    const input =
        "d4:infod6:lengthi5e4:name8:test.bin12:piece length3:foo6:pieces20:abcdefghijklmnopqrstee";
    try std.testing.expectError(
        error.UnexpectedBencodeType,
        parse(std.testing.allocator, input),
    );
}

test "reject zero piece length" {
    const input =
        "d4:infod6:lengthi5e4:name8:test.bin12:piece lengthi0e6:pieces20:abcdefghijklmnopqrstee";
    try std.testing.expectError(
        error.InvalidPieceLength,
        parse(std.testing.allocator, input),
    );
}

test "reject negative file length" {
    const input =
        "d4:infod6:lengthi-1e4:name8:test.bin12:piece lengthi4e6:pieces20:abcdefghijklmnopqrstee";
    try std.testing.expectError(
        error.NegativeInteger,
        parse(std.testing.allocator, input),
    );
}

// ── v2 / BEP 52 tests ─────────────────────────────────────

test "v1 torrent has correct version field" {
    const input =
        "d4:infod6:lengthi5e4:name8:test.bin12:piece lengthi16384e6:pieces20:abcdefghijklmnopqrstee";

    const meta = try parse(std.testing.allocator, input);
    defer freeMetainfo(std.testing.allocator, meta);

    try std.testing.expectEqual(TorrentVersion.v1, meta.version);
    try std.testing.expect(meta.info_hash_v2 == null);
    try std.testing.expect(meta.file_tree_v2 == null);
    try std.testing.expect(meta.hasV1());
    try std.testing.expect(!meta.hasV2());
}

test "parse pure v2 torrent" {
    const pr = @as([32]u8, @splat(0xAA));
    // Pure v2: has "file tree" but no "pieces"
    // info dict: { "name": "test", "piece length": 16384, "file tree": { "test.bin": { "": { "length": 5, "pieces root": <32 bytes> } } } }
    const input = "d4:infod9:file treed8:test.bind0:d6:lengthi5e11:pieces root32:" ++ pr ++ "eee12:meta versioni2e4:name4:test12:piece lengthi16384eee";

    const meta = try parse(std.testing.allocator, input);
    defer freeMetainfo(std.testing.allocator, meta);

    try std.testing.expectEqual(TorrentVersion.v2, meta.version);
    try std.testing.expect(meta.info_hash_v2 != null);
    try std.testing.expect(meta.file_tree_v2 != null);
    try std.testing.expectEqual(@as(usize, 1), meta.file_tree_v2.?.len);
    try std.testing.expectEqual(@as(u64, 5), meta.file_tree_v2.?[0].length);
    try std.testing.expectEqual(pr, meta.file_tree_v2.?[0].pieces_root);
    try std.testing.expectEqualStrings("test.bin", meta.file_tree_v2.?[0].path[0]);
    try std.testing.expectError(error.UnsupportedForV2, meta.pieceHash(0));

    // v1 files array should be populated from file tree
    try std.testing.expectEqual(@as(usize, 1), meta.files.len);
    try std.testing.expectEqual(@as(u64, 5), meta.files[0].length);
    try std.testing.expectEqualStrings("test.bin", meta.files[0].path[0]);

    // pieces should be empty for pure v2
    try std.testing.expectEqualStrings("", meta.pieces);

    try std.testing.expect(!meta.hasV1());
    try std.testing.expect(meta.hasV2());
    try std.testing.expectEqual(meta.info_hash_v2.?[0..20].*, meta.info_hash);
}

test "the piece layer of a v2 file must lead to its root" {
    const layer = @as([32]u8, @splat('a')) ++ @as([32]u8, @splat('b')) ++ @as([32]u8, @splat('c'));
    // Two blocks in a piece, so a piece beyond the end is not zero itself.
    const root = merkle.hashPair(
        merkle.hashPair(layer[0..32].*, layer[32..64].*),
        merkle.hashPair(layer[64..96].*, merkle.hashPair(@splat(0), @splat(0))),
    );
    const with_layer = "d4:infod9:file treed1:ad0:d6:lengthi65537e11:pieces root32:" ++ root ++
        "eee12:meta versioni2e4:name1:a12:piece lengthi32768ee12:piece layersd32:" ++ root ++ "96:" ++ layer ++ "ee";
    const meta = try parse(std.testing.allocator, with_layer);
    defer freeMetainfo(std.testing.allocator, meta);
    try std.testing.expectEqualSlices(u8, &layer, std.mem.sliceAsBytes(meta.file_tree_v2.?[0].piece_layer.?));

    var wrong = with_layer.*;
    wrong[wrong.len - 3] ^= 1;
    try std.testing.expectError(error.InvalidPieceLayer, parse(std.testing.allocator, &wrong));
}

test "the piece layer of many files with one root is checked once" {
    const layer = [_][32]u8{ @splat('a'), @splat('b') };
    const length = 64 * 1024;
    const root = merkle.hashPair(layer[0], layer[1]);
    const layers = [_]bencode.Value.Entry{.{ .key = &root, .value = .{ .bytes = std.mem.asBytes(&layer) } }};
    var files: [100]V2File = @splat(.{ .path = &.{}, .length = length, .pieces_root = root });
    var allocations: [2]usize = undefined;
    for (&allocations, [_]usize{ 1, files.len }) |*count, n| {
        var counting: std.testing.FailingAllocator = .init(std.testing.allocator, .{});
        try addPieceLayers(counting.allocator(), files[0..n], &layers, length / 2);
        count.* = counting.allocations;
        for (files[0..n]) |file| try std.testing.expectEqual(&layer, file.piece_layer.?[0..2]);
    }
    try std.testing.expectEqual(allocations[0], allocations[1]);

    // The number of pieces is still checked for each file.
    files[1].length = length + 1;
    try std.testing.expectError(error.InvalidPieceLayer, addPieceLayers(std.testing.allocator, &files, &layers, length / 2));
}

test "parse hybrid torrent" {
    const pr = @as([32]u8, @splat(0xCC));
    // Hybrid: has both "pieces" and "file tree"
    const input = "d4:infod9:file treed8:test.bind0:d6:lengthi5e11:pieces root32:" ++ pr ++ "eee6:lengthi5e12:meta versioni2e4:name8:test.bin12:piece lengthi16384e6:pieces20:abcdefghijklmnopqrstee";

    const meta = try parse(std.testing.allocator, input);
    defer freeMetainfo(std.testing.allocator, meta);

    try std.testing.expectEqual(TorrentVersion.hybrid, meta.version);
    try std.testing.expect(meta.info_hash_v2 != null);
    try std.testing.expect(meta.file_tree_v2 != null);
    try std.testing.expectEqual(@as(usize, 1), meta.file_tree_v2.?.len);
    try std.testing.expectEqualStrings("abcdefghijklmnopqrst", meta.pieces);
    try std.testing.expectEqual(@as(usize, 1), meta.files.len);
    try std.testing.expect(meta.hasV1());
    try std.testing.expect(meta.hasV2());
}

// ── BEP 19 / BEP 17 web seed tests ───────────────────────

test "parse url-list as string" {
    // URL is 26 chars; bencode length prefix must match.
    const input =
        "d8:announce14:http://tracker4:infod6:lengthi5e4:name8:test.bin12:piece lengthi16384e6:pieces20:abcdefghijklmnopqrste8:url-list26:http://example.com/dl/filee";

    const meta = try parse(std.testing.allocator, input);
    defer freeMetainfo(std.testing.allocator, meta);

    try std.testing.expectEqual(@as(usize, 1), meta.url_list.len);
    try std.testing.expectEqualStrings("http://example.com/dl/file", meta.url_list[0]);
}

test "parse url-list as list" {
    // Both URLs are 26 chars; bencode length prefixes must match.
    const input =
        "d8:announce14:http://tracker4:infod6:lengthi5e4:name8:test.bin12:piece lengthi16384e6:pieces20:abcdefghijklmnopqrste8:url-listl26:http://example.com/dl/file26:http://mirror.com/dl2/fileee";

    const meta = try parse(std.testing.allocator, input);
    defer freeMetainfo(std.testing.allocator, meta);

    try std.testing.expectEqual(@as(usize, 2), meta.url_list.len);
    try std.testing.expectEqualStrings("http://example.com/dl/file", meta.url_list[0]);
    try std.testing.expectEqualStrings("http://mirror.com/dl2/file", meta.url_list[1]);
}

test "parse httpseeds" {
    // URL is 29 chars; bencode length prefix must match.
    const input =
        "d8:announce14:http://tracker9:httpseedsl29:http://seed.example.com/seed1e4:infod6:lengthi5e4:name8:test.bin12:piece lengthi16384e6:pieces20:abcdefghijklmnopqrstee";

    const meta = try parse(std.testing.allocator, input);
    defer freeMetainfo(std.testing.allocator, meta);

    try std.testing.expectEqual(@as(usize, 1), meta.http_seeds.len);
    try std.testing.expectEqualStrings("http://seed.example.com/seed1", meta.http_seeds[0]);
}

test "no url-list or httpseeds produces empty slices" {
    const input =
        "d8:announce14:http://tracker4:infod6:lengthi5e4:name8:test.bin12:piece lengthi16384e6:pieces20:abcdefghijklmnopqrstee";

    const meta = try parse(std.testing.allocator, input);
    defer freeMetainfo(std.testing.allocator, meta);

    try std.testing.expectEqual(@as(usize, 0), meta.url_list.len);
    try std.testing.expectEqual(@as(usize, 0), meta.http_seeds.len);
}

test "padding files are not files" {
    const torrent = "d4:infod5:filesl" ++
        "d4:attr1:p6:lengthi2ee" ++ // needs no path
        "d6:lengthi3e4:pathl5:alphaee" ++
        "d4:attr2:hp6:lengthi4e4:pathl4:.pad1:4ee" ++
        "d6:lengthi5e4:pathl6:folder23:_____padding_file_0_abcee" ++
        "d4:attr1:x6:lengthi6e4:pathl1:peee" ++
        "4:name4:root12:piece lengthi16e6:pieces40:" ++ @as([40]u8, @splat('h')) ++ "ee";
    const meta = try parse(std.testing.allocator, torrent);
    defer freeMetainfo(std.testing.allocator, meta);
    try std.testing.expectEqual(2, meta.files.len);
    try std.testing.expectEqualStrings("alpha", meta.files[0].path[0]);
    try std.testing.expectEqualStrings("p", meta.files[1].path[0]);
    try std.testing.expectEqual(2, meta.files[0].padding_before);
    try std.testing.expectEqual(9, meta.files[1].padding_before);
    try std.testing.expectEqual(0, meta.padding_at_end);
    try std.testing.expectEqual(20, meta.totalSize());
}

test "one file with padding after it has a folder" {
    const head = "d4:infod5:filesl";
    const tail = "e4:name4:root12:piece lengthi16e6:pieces20:" ++ @as([20]u8, @splat('h')) ++ "ee";
    const meta = try parse(std.testing.allocator, head ++ "d6:lengthi3e4:pathl1:aeed4:attr1:p6:lengthi13ee" ++ tail);
    defer freeMetainfo(std.testing.allocator, meta);
    try std.testing.expect(meta.isMultiFile());
    try std.testing.expectEqual(13, meta.padding_at_end);

    // Nothing but padding, and more of it than fits.
    const largest = "9223372036854775807";
    const padding = "d4:attr1:p6:lengthi" ++ largest ++ "ee";
    for ([_]struct { []const u8, anyerror }{
        .{ head ++ "d4:attr1:p6:lengthi13ee" ++ tail, error.EmptyTorrentData },
        .{ head ++ "d6:lengthi1e4:pathl1:aeed4:attr1:p6:lengthi" ++ largest ++ "ee" ++ tail, error.TorrentTooLarge },
        .{ head ++ padding ++ padding ++ padding ++ "d6:lengthi1e4:pathl1:aee" ++ tail, error.TorrentTooLarge },
        // Fits in 64 bits, but not in an offset.
        .{ head ++ padding ++ padding ++ "d6:lengthi1e4:pathl1:aee" ++ tail, error.TorrentTooLarge },
    }) |case| try std.testing.expectError(case[1], parse(std.testing.allocator, case[0]));
}

test "a v2 piece is a power of two of at least 16 KiB" {
    const start = "d4:infod9:file treed1:ad0:d6:lengthi5e11:pieces root32:" ++ @as([32]u8, @splat('r')) ++ "eee";
    const v1 = "6:lengthi5e";
    const middle = "12:meta versioni2e4:name1:a12:piece lengthi";
    const pieces = "e6:pieces20:" ++ @as([20]u8, @splat('h')) ++ "ee";
    inline for (.{ 8192, 16383, 24576, 49152 }) |length| {
        const text = std.fmt.comptimePrint("{d}", .{length});
        try std.testing.expectError(error.InvalidPieceLength, parse(std.testing.allocator, start ++ middle ++ text ++ "eee"));
        try std.testing.expectError(error.InvalidPieceLength, parse(std.testing.allocator, start ++ v1 ++ middle ++ text ++ pieces));
        // A v1 torrent may have any.
        freeMetainfo(std.testing.allocator, try parse(std.testing.allocator, "d4:infod" ++ v1 ++ "4:name1:a12:piece lengthi" ++ text ++ pieces));
    }
}

test "a piece has at most as many blocks as a u16 counts" {
    const tree = "9:file treed1:ad0:d6:lengthi5e11:pieces root32:" ++ @as([32]u8, @splat('r')) ++ "eee";
    const v1 = "6:lengthi5e";
    const v2 = "12:meta versioni2e";
    const middle = "4:name1:a12:piece lengthi";
    const pieces = "e6:pieces20:" ++ @as([20]u8, @splat('h')) ++ "ee";
    // One byte more than 65535 blocks, 1 GiB, and the largest number.
    inline for (.{ 1073725441, 1 << 30, 1 << 31, 4294967295 }) |length| {
        const text = std.fmt.comptimePrint("{d}", .{length});
        try std.testing.expectError(error.InvalidPieceLength, parse(std.testing.allocator, "d4:infod" ++ v1 ++ middle ++ text ++ pieces));
        try std.testing.expectError(error.InvalidPieceLength, parseSeedingOnly(std.testing.allocator, "d4:infod" ++ v1 ++ middle ++ text ++ pieces));
        try std.testing.expectError(error.InvalidPieceLength, parse(std.testing.allocator, "d4:infod" ++ tree ++ v2 ++ middle ++ text ++ "eee"));
        try std.testing.expectError(error.InvalidPieceLength, parse(std.testing.allocator, "d4:infod" ++ tree ++ v1 ++ v2 ++ middle ++ text ++ pieces));
    }
    // 65535 blocks, and the largest power of two below that.
    freeMetainfo(std.testing.allocator, try parse(std.testing.allocator, "d4:infod" ++ v1 ++ middle ++ "1073725440" ++ pieces));
    freeMetainfo(std.testing.allocator, try parse(std.testing.allocator, "d4:infod" ++ tree ++ v2 ++ middle ++ "536870912eee"));
}

test "a v2 torrent has at most max_piece_count pieces" {
    const root = "11:pieces root32:" ++ @as([32]u8, @splat('r'));
    const end = "e12:meta versioni2e4:name1:a12:piece lengthi16384eee";
    // Each file alone fits (2^20 + 1 pieces = 17,179,885,568 bytes), both together exceed 2^21.
    const half = "d0:d6:lengthi17179885568e" ++ root ++ "ee";
    try std.testing.expectError(error.PieceCountOverflow, parse(std.testing.allocator, "d4:infod9:file treed1:a" ++ half ++ "1:b" ++ half ++ end));
    // One single file with max_piece_count + 1 pieces (34,359,754,752 bytes) is refused.
    try std.testing.expectError(error.PieceCountOverflow, parse(std.testing.allocator, "d4:infod9:file treed1:ad0:d6:lengthi34359754752e" ++ root ++ "ee" ++ end));
    // A crafted 100-byte torrent claiming 2^32 - 1 pieces is refused before downstream allocation.
    try std.testing.expectError(error.PieceCountOverflow, parse(std.testing.allocator, "d4:infod9:file treed1:ad0:d6:lengthi70368744161280e" ++ root ++ "ee" ++ end));
    // Exactly max_piece_count pieces (34,359,738,368 bytes = 2^21 * 16384) loads cleanly.
    const info = try parse(std.testing.allocator, "d4:infod9:file treed1:ad0:d6:lengthi34359738368e" ++ root ++ "ee" ++ end);
    defer freeMetainfo(std.testing.allocator, info);
    try std.testing.expectEqual(max_piece_count, try info.pieceCount());
}

test "the parts of a torrent follow from its meta version" {
    const tree = "9:file treed1:ad0:d6:lengthi5e11:pieces root32:" ++ @as([32]u8, @splat('r')) ++ "eee";
    const v1 = "6:lengthi5e";
    const end = "4:name1:a12:piece lengthi16384e6:pieces20:" ++ @as([20]u8, @splat('h')) ++ "ee";
    for ([_]struct { []const u8, anyerror!TorrentVersion }{
        .{ "d4:infod" ++ tree ++ v1 ++ "12:meta versioni2e" ++ end, .hybrid },
        .{ "d4:infod" ++ tree ++ "12:meta versioni2e" ++ end, .v2 },
        // Other programs see the v1 part only.
        .{ "d4:infod" ++ tree ++ v1 ++ end, .v1 },
        .{ "d4:infod" ++ v1 ++ "12:meta versioni1e" ++ end, .v1 },
        .{ "d4:infod" ++ tree ++ end, error.MissingMetaVersion },
        .{ "d4:infod" ++ v1 ++ "12:meta versioni2e" ++ end, error.MissingFileTree },
        .{ "d4:infod" ++ tree ++ v1 ++ "12:meta versioni3e" ++ end, error.UnknownMetaVersion },
    }) |case| {
        const meta = parse(std.testing.allocator, case[0]) catch |err| {
            try std.testing.expectEqual(case[1], err);
            continue;
        };
        defer freeMetainfo(std.testing.allocator, meta);
        try std.testing.expectEqual(case[1], meta.version);
    }
}

test "both parts of a hybrid torrent must have the same files" {
    const root = "11:pieces root32:" ++ @as([32]u8, @splat('r'));
    const tree = "d4:infod9:file treed" ++
        "1:ad0:d6:lengthi5e" ++ root ++ "ee" ++
        "2:e1d0:d6:lengthi0eee" ++
        "1:sd1:bd0:d6:lengthi7e" ++ root ++ "eee" ++ "e5:filesl";
    // Keys in order: "a", "e1" and "s".
    const end = "e12:meta versioni2e4:name1:t12:piece lengthi16384e6:pieces40:" ++ @as([40]u8, @splat('h')) ++ "ee";
    const a = "d6:lengthi5e4:pathl1:aee";
    const pad = "d4:attr1:p6:lengthi16379e4:pathl4:.pad5:16379ee";
    const b = "d6:lengthi7e4:pathl1:s1:bee";
    const tail = "d4:attr1:p6:lengthi16377e4:pathl4:.pad5:16377ee";
    const empty = "d6:lengthi0e4:pathl2:e1ee";
    for ([_]struct { []const u8, bool }{
        .{ a ++ pad ++ b, true },
        .{ a ++ pad ++ b ++ tail, true },
        .{ a ++ pad ++ empty ++ b, true },
        .{ empty ++ a ++ pad ++ b, true },
        .{ a ++ pad ++ "d6:lengthi7e4:pathl1:s2:\xe4\xf6e10:path.utf-8l1:s1:bee", true },
        // No padding, too much of it, or some that is not a full piece.
        .{ a ++ b, false },
        .{ a ++ pad ++ "d4:attr1:p6:lengthi16384e4:pathl1:pee" ++ b, false },
        .{ a ++ pad ++ b ++ "d4:attr1:p6:lengthi9e4:pathl1:pee", false },
        // Another name, folder, length, order or number of files.
        .{ a ++ pad ++ "d6:lengthi7e4:pathl1:s1:cee", false },
        .{ a ++ pad ++ "d6:lengthi7e4:pathl1:bee", false },
        .{ a ++ pad ++ "d6:lengthi8e4:pathl1:s1:bee", false },
        .{ b ++ "d4:attr1:p6:lengthi16377e4:pathl1:pee" ++ a, false },
        .{ a ++ pad, false },
        .{ a ++ pad ++ b ++ tail ++ "d6:lengthi1e4:pathl1:zee", false },
    }) |case| {
        const text = try std.mem.concat(std.testing.allocator, u8, &.{ tree, case[0], end });
        defer std.testing.allocator.free(text);
        const meta = parse(std.testing.allocator, text) catch |err| {
            // Some have another number of pieces, too.
            try std.testing.expect(!case[1] and (err == error.HybridFilesDiffer or err == error.PiecesCountMismatch));
            continue;
        };
        defer freeMetainfo(std.testing.allocator, meta);
        try std.testing.expect(case[1]);
        // Whatever the order of the empty files, each file has its own root.
        for (meta.files, meta.file_tree_v2.?) |file, v2_file| {
            try std.testing.expectEqual(file.length, v2_file.length);
            try std.testing.expectEqual(file.length == 0, std.mem.allEqual(u8, &v2_file.pieces_root, 0));
        }
    }
}
