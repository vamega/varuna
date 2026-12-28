const std = @import("std");
const merkle = @import("merkle.zig");
const Layout = @import("layout.zig").Layout;
const Bitfield = @import("../bitfield.zig").Bitfield;
const hash_exchange = @import("../net/hash_exchange.zig");
const create = @import("create.zig");
const Scanner = @import("../net/bencode_scanner.zig").BencodeScanner(error{InvalidBencode});

/// The hashes of the pieces of a v2 torrent that came without them, in part or
/// at all. Peers have them, and the roots of the files prove them.
pub const MissingHashes = struct {
    allocator: std.mem.Allocator,
    layout: *const Layout,
    /// By piece of the torrent. Only those in `known` are set.
    hashes: [][32]u8,
    known: Bitfield,
    /// Nobody is asked for these. The last is the next.
    waiting: std.ArrayList(Range) = .empty,
    asked: std.ArrayList(Asked) = .empty,
    /// How many were known when `addToTorrent` ran last.
    saved_count: usize = 0,

    /// The hashes of one request.
    pub const Range = struct {
        file_index: u32,
        /// In the pieces of the file.
        first: u32,
    };

    pub const Asked = struct { range: Range, slot: u16, at: i64 };

    pub const max_asked_per_peer = 2;

    /// Null if the torrent has all hashes.
    pub fn init(allocator: std.mem.Allocator, layout: *const Layout) !?MissingHashes {
        if (layout.version != .v2 or !hasTree(layout)) return null;
        for (layout.files, layout.v2_files.?) |file, v2_file| {
            if (file.length > layout.piece_length and v2_file.piece_layer == null) break;
        } else return null;

        const hashes = try allocator.alloc([32]u8, layout.piece_count);
        errdefer allocator.free(hashes);
        var self: MissingHashes = .{
            .allocator = allocator,
            .layout = layout,
            .hashes = hashes,
            .known = try .init(allocator, layout.piece_count),
        };
        errdefer self.known.deinit(allocator);
        errdefer self.waiting.deinit(allocator);
        // Backwards, so that the first file is asked for first.
        var i = layout.files.len;
        while (i > 0) {
            i -= 1;
            const file = layout.files[i];
            if (file.length <= layout.piece_length or layout.v2_files.?[i].piece_layer != null) {
                for (file.first_piece..file.end_piece_exclusive) |piece| self.known.set(@intCast(piece)) catch unreachable;
                continue;
            }
            const step: u64 = hash_exchange.usual_length;
            var first: u64 = std.mem.alignForward(u64, file.end_piece_exclusive - file.first_piece, step);
            while (first > 0) {
                first -= step;
                try self.waiting.append(allocator, .{ .file_index = @intCast(i), .first = @intCast(first) });
            }
        }
        self.saved_count = self.known.count;
        return self;
    }

    pub fn deinit(self: *MissingHashes) void {
        self.allocator.free(self.hashes);
        self.known.deinit(self.allocator);
        self.waiting.deinit(self.allocator);
        self.asked.deinit(self.allocator);
        self.* = undefined;
    }

    pub fn get(self: *const MissingHashes, piece_index: u32) ?[32]u8 {
        return if (self.known.has(piece_index)) self.hashes[piece_index] else null;
    }

    /// The hashes of all pieces of a file that came without them.
    pub fn ofFile(self: *const MissingHashes, file_index: u32) ?[]const [32]u8 {
        const file = self.layout.files[file_index];
        for (file.first_piece..file.end_piece_exclusive) |piece| if (!self.known.has(@intCast(piece))) return null;
        return self.hashes[file.first_piece..file.end_piece_exclusive];
    }

    pub fn hasUnsaved(self: *const MissingHashes) bool {
        return self.known.count > self.saved_count;
    }

    /// A copy of the .torrent file that has the hashes of each file of which all
    /// are known. The info-hash stays the same. Without them a restart could not
    /// check the pieces of an unfinished file.
    pub fn addToTorrent(self: *MissingHashes, allocator: std.mem.Allocator, torrent_bytes: []const u8) ![]u8 {
        var layers: std.ArrayList(create.PieceLayerEntry) = .empty;
        defer layers.deinit(allocator);
        for (self.layout.files, self.layout.v2_files.?, 0..) |file, v2_file, i| {
            if (file.length <= self.layout.piece_length) continue;
            const hashes = v2_file.piece_layer orelse self.ofFile(@intCast(i)) orelse continue;
            try layers.append(allocator, .{ .pieces_root = v2_file.pieces_root, .layer_data = std.mem.sliceAsBytes(hashes) });
        }

        const name = "piece layers";
        var result: std.ArrayList(u8) = .empty;
        errdefer result.deinit(allocator);
        try result.append(allocator, 'd');
        var scanner: Scanner = .init(torrent_bytes);
        try scanner.expectByte('d');
        var is_added = false;
        while (scanner.peek() != 'e') {
            const start = scanner.pos;
            const key = try scanner.parseBytes();
            try scanner.skipValue();
            // The keys are sorted.
            if (!is_added and std.mem.order(u8, key, name) != .lt) {
                try create.emitPieceLayers(allocator, &result, layers.items);
                is_added = true;
            }
            if (!std.mem.eql(u8, key, name)) try result.appendSlice(allocator, torrent_bytes[start..scanner.pos]);
        }
        if (!is_added) try create.emitPieceLayers(allocator, &result, layers.items);
        try result.append(allocator, 'e');
        const bytes = try result.toOwnedSlice(allocator);
        self.saved_count = self.known.count;
        return bytes;
    }

    pub fn request(self: *const MissingHashes, range: Range) hash_exchange.Request {
        const file = self.layout.files[range.file_index];
        // The layer of the pieces goes on to a power of two.
        const padded = std.math.ceilPowerOfTwoAssert(u32, file.end_piece_exclusive - file.first_piece);
        return .{
            .pieces_root = self.layout.v2_files.?[range.file_index].pieces_root,
            .base_layer = std.math.log2_int(u32, merkle.leavesPerPiece(self.layout.piece_length, self.layout.piece_length)),
            .index = range.first,
            .length = @min(hash_exchange.usual_length, padded),
            // The whole way, up to the children of the root.
            .proof_layers = std.math.log2_int(u32, padded) - 1,
        };
    }

    /// The next range that a peer with these pieces has the hashes of.
    pub fn takeFor(self: *MissingHashes, pieces: *const Bitfield, slot: u16, now: i64) !?Range {
        var i = self.waiting.items.len;
        while (i > 0) {
            i -= 1;
            const range = self.waiting.items[i];
            const first, const end = self.pieceRange(range);
            if (!pieces.hasAny(first, end)) continue;
            try self.asked.append(self.allocator, .{ .range = range, .slot = slot, .at = now });
            _ = self.waiting.orderedRemove(i);
            return range;
        }
        return null;
    }

    /// Ends the request to a peer, if there is such a one.
    pub fn takeAnswered(self: *MissingHashes, slot: u16, answered: hash_exchange.Request) ?Range {
        for (self.asked.items, 0..) |asked, i| {
            if (asked.slot != slot or !std.meta.eql(self.request(asked.range), answered)) continue;
            _ = self.asked.swapRemove(i);
            return asked.range;
        }
        return null;
    }

    /// Somebody else has to be asked. The others come first, so that a range
    /// that nobody gives does not hold them up.
    pub fn putBack(self: *MissingHashes, range: Range) void {
        // It was in this list, which never gives memory back.
        std.debug.assert(self.waiting.items.len < self.waiting.capacity);
        self.waiting.insertAssumeCapacity(0, range);
    }

    /// Puts back what a peer was asked for before `before`. Returns whether
    /// there was anything.
    pub fn giveUp(self: *MissingHashes, slot: u16, before: i64) bool {
        var any = false;
        var i = self.asked.items.len;
        while (i > 0) {
            i -= 1;
            const asked = self.asked.items[i];
            if (asked.slot != slot or asked.at >= before) continue;
            _ = self.asked.swapRemove(i);
            self.putBack(asked.range);
            any = true;
        }
        return any;
    }

    pub fn countAsked(self: *const MissingHashes, slot: u16) u32 {
        var count: u32 = 0;
        for (self.asked.items) |asked| count += @intFromBool(asked.slot == slot);
        return count;
    }

    /// Takes hashes that are proven.
    pub fn store(self: *MissingHashes, range: Range, hashes: []const [32]u8) void {
        const first, const end = self.pieceRange(range);
        @memcpy(self.hashes[first..end], hashes[0 .. end - first]);
        for (first..end) |piece| self.known.set(@intCast(piece)) catch unreachable;
    }

    /// Without the padding.
    fn pieceRange(self: *const MissingHashes, range: Range) struct { u32, u32 } {
        const file = self.layout.files[range.file_index];
        const first = file.first_piece + range.first;
        return .{ first, @min(first + hash_exchange.usual_length, file.end_piece_exclusive) };
    }
};

/// Whether the pieces are nodes of the trees, as BEP 52 demands.
pub fn hasTree(layout: *const Layout) bool {
    return layout.piece_length >= merkle.block_size and std.math.isPowerOfTwo(layout.piece_length);
}

test "each range of the missing hashes is asked for until it is there" {
    const allocator = std.testing.allocator;
    const V2File = @import("metainfo.zig").V2File;
    const size = 16384;
    // 1100 pieces without hashes, one small file, and 3 pieces with theirs.
    var files = [_]Layout.File{
        .{ .length = 1100 * size, .torrent_offset = 0, .first_piece = 0, .end_piece_exclusive = 1100, .path = &.{} },
        .{ .length = 5, .torrent_offset = 1100 * size, .first_piece = 1100, .end_piece_exclusive = 1101, .path = &.{} },
        .{ .length = 3 * size, .torrent_offset = 1101 * size, .first_piece = 1101, .end_piece_exclusive = 1104, .path = &.{} },
    };
    const v2_files = [_]V2File{
        .{ .path = &.{}, .length = 1100 * size, .pieces_root = @splat(1) },
        .{ .path = &.{}, .length = 5, .pieces_root = @splat(2) },
        .{ .path = &.{}, .length = 3 * size, .pieces_root = @splat(3), .piece_layer = &@as([3][32]u8, @splat(@splat(4))) },
    };
    const layout: Layout = .{ .piece_length = size, .piece_count = 1104, .total_size = 1104 * size, .files = &files, .version = .v2, .v2_files = &v2_files };
    var missing = (try MissingHashes.init(allocator, &layout)).?;
    defer missing.deinit();
    try std.testing.expectEqual(4, missing.known.count);

    var all: Bitfield = try .init(allocator, 1104);
    defer all.deinit(allocator);
    for (0..1104) |i| try all.set(@intCast(i));
    var last: Bitfield = try .init(allocator, 1104);
    defer last.deinit(allocator);
    try last.set(1099);

    // A peer is asked for what it can know.
    const third = (try missing.takeFor(&last, 1, 10)).?;
    try std.testing.expectEqual(1024, third.first);
    try std.testing.expectEqual(null, try missing.takeFor(&last, 1, 10));
    const expected: hash_exchange.Request = .{ .pieces_root = @splat(1), .base_layer = 0, .index = 1024, .length = 512, .proof_layers = 10 };
    try std.testing.expectEqual(expected, missing.request(third));
    try std.testing.expectEqual(null, missing.takeAnswered(2, expected));
    try std.testing.expect(!missing.giveUp(1, 10));
    try std.testing.expect(missing.giveUp(1, 11));
    try std.testing.expectEqual(null, missing.takeAnswered(1, expected));

    // The one that failed comes last.
    const hashes: [512][32]u8 = @splat(@splat(9));
    for ([_]u32{ 0, 512, 1024 }) |first| {
        try std.testing.expectEqual(null, missing.ofFile(0));
        const range = (try missing.takeFor(&all, 3, 20)).?;
        try std.testing.expectEqual(first, range.first);
        try std.testing.expectEqual(1, missing.countAsked(3));
        try std.testing.expectEqual(range, missing.takeAnswered(3, missing.request(range)).?);
        missing.store(range, &hashes);
    }
    try std.testing.expectEqual(1100, missing.ofFile(0).?.len);
    try std.testing.expectEqual(1104, missing.known.count);
    try std.testing.expectEqual(null, try missing.takeFor(&all, 3, 20));
}

test "the hashes from peers go into the .torrent file" {
    const allocator = std.testing.allocator;
    const Session = @import("session.zig").Session;
    const a = [_][32]u8{ @splat(1), @splat(2) };
    const b = [_][32]u8{ @splat(3), @splat(4) };
    const root_a = merkle.hashPair(a[0], a[1]);
    const root_b = merkle.hashPair(b[0], b[1]);
    const info = "4:infod9:file treed1:ad0:d6:lengthi32768e11:pieces root32:" ++ root_a ++ "ee1:bd0:d6:lengthi32768e11:pieces root32:" ++ root_b ++
        "eee12:meta versioni2e4:name1:t12:piece lengthi16384ee";
    const torrents = [_][]const u8{
        "d8:announce3:url" ++ info ++ "e",
        "d8:announce3:url" ++ info ++ "12:piece layersde8:url-list0:e",
        "d8:announce3:url" ++ info ++ "8:url-list0:e",
    };
    for (torrents) |bytes| {
        const session: Session = try .load(allocator, bytes, "/srv");
        defer session.deinit(allocator);
        var missing = (try MissingHashes.init(allocator, &session.layout)).?;
        defer missing.deinit();
        try std.testing.expect(!missing.hasUnsaved());

        // First only those of the second file.
        missing.store(.{ .file_index = 1, .first = 0 }, &b);
        try std.testing.expect(missing.hasUnsaved());
        const half = try missing.addToTorrent(allocator, bytes);
        defer allocator.free(half);
        try std.testing.expect(!missing.hasUnsaved());
        const second: Session = try .load(allocator, half, "/srv");
        defer second.deinit(allocator);
        try std.testing.expectEqual(session.metainfo.info_hash, second.metainfo.info_hash);
        try std.testing.expectEqual(null, second.layout.v2_files.?[0].piece_layer);
        try std.testing.expectEqual(b[1], try second.layout.v2PieceHash(3));

        var rest = (try MissingHashes.init(allocator, &second.layout)).?;
        defer rest.deinit();
        try std.testing.expect(!rest.hasUnsaved());
        rest.store(.{ .file_index = 0, .first = 0 }, &a);
        const whole = try rest.addToTorrent(allocator, half);
        defer allocator.free(whole);
        const end = if (bytes.ptr == torrents[0].ptr) "e" else "8:url-list0:e";
        const layer_a = "32:" ++ root_a ++ "64:" ++ a[0] ++ a[1];
        const layer_b = "32:" ++ root_b ++ "64:" ++ b[0] ++ b[1];
        const layers = if (std.mem.order(u8, &root_a, &root_b) == .lt) layer_a ++ layer_b else layer_b ++ layer_a;
        const expected = try std.mem.concat(allocator, u8, &.{ "d8:announce3:url" ++ info ++ "12:piece layersd" ++ layers ++ "e", end });
        defer allocator.free(expected);
        try std.testing.expectEqualStrings(expected, whole);
        const last: Session = try .load(allocator, whole, "/srv");
        defer last.deinit(allocator);
        try std.testing.expectEqual(null, try MissingHashes.init(allocator, &last.layout));
    }
}
