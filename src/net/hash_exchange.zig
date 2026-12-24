//! The messages 21 to 23 of BEP 52, in which peers exchange the hashes of a
//! file's tree. A magnet link brings only the root of each file, so a client
//! that starts with one has to ask for the hashes of the pieces.

const std = @import("std");
const merkle = @import("../torrent/merkle.zig");

pub const msg_hash_request: u8 = 21;
pub const msg_hashes: u8 = 22;
pub const msg_hash_reject: u8 = 23;

/// BEP 52 asks for no more than this at a time.
pub const usual_length = 512;
/// A client may ask for all blocks of a piece, and a piece may have more blocks
/// than `usual_length`. libtorrent has the same limit.
pub const max_length = 8192;

/// Which hashes of a file's tree. The payload of a request and of a reject, and
/// the start of the answer.
pub const Request = struct {
    /// Names the file.
    pieces_root: [32]u8,
    /// How many layers above the hashes of the blocks.
    base_layer: u32,
    /// The first hash in that layer.
    index: u32,
    length: u32,
    /// How many layers above `base_layer` to give the uncles of, which lead to
    /// the root. See `uncleCount`.
    proof_layers: u32,

    pub const size = 48;

    pub fn encode(self: Request) [size]u8 {
        var bytes: [size]u8 = undefined;
        bytes[0..32].* = self.pieces_root;
        std.mem.writeInt(u32, bytes[32..36], self.base_layer, .big);
        std.mem.writeInt(u32, bytes[36..40], self.index, .big);
        std.mem.writeInt(u32, bytes[40..44], self.length, .big);
        std.mem.writeInt(u32, bytes[44..48], self.proof_layers, .big);
        return bytes;
    }

    pub fn decode(bytes: *const [size]u8) Request {
        return .{
            .pieces_root = bytes[0..32].*,
            .base_layer = std.mem.readInt(u32, bytes[32..36], .big),
            .index = std.mem.readInt(u32, bytes[36..40], .big),
            .length = std.mem.readInt(u32, bytes[40..44], .big),
            .proof_layers = std.mem.readInt(u32, bytes[44..48], .big),
        };
    }

    /// Whether a file has these hashes. `height` is how many layers its root is
    /// above the hashes of the blocks.
    pub fn isValid(self: Request, height: u32) bool {
        if (self.length < 2 or self.length > max_length or !std.math.isPowerOfTwo(self.length)) return false;
        if (self.index % self.length != 0 or self.base_layer >= height) return false;
        const above = height - self.base_layer;
        return @as(u64, self.index) + self.length <= @as(u64, 1) << @intCast(@min(above, 63)) and self.proof_layers < above;
    }

    /// How many uncles the answer has. The hashes themselves give the lowest
    /// layers, up to the children of their common parent. Those layers are left
    /// out of the answer, but `proof_layers` counts them.
    pub fn uncleCount(self: Request) u32 {
        return self.proof_layers -| (std.math.log2_int(u32, self.length) - 1);
    }
};

/// The payload of `msg_hashes`.
pub const Hashes = struct {
    request: Request,
    hashes: []const [32]u8,
    /// From the bottom to the top.
    uncles: []const [32]u8,

    /// The result points into `payload`.
    pub fn decode(payload: []const u8) !Hashes {
        if (payload.len < Request.size) return error.InvalidMessage;
        const request: Request = .decode(payload[0..Request.size]);
        if (request.length < 2 or request.length > max_length or !std.math.isPowerOfTwo(request.length)) return error.InvalidMessage;
        const rest = payload[Request.size..];
        if (rest.len != (@as(u64, request.length) + request.uncleCount()) * 32) return error.InvalidMessage;
        const all = std.mem.bytesAsSlice([32]u8, rest);
        return .{ .request = request, .hashes = all[0..request.length], .uncles = all[request.length..] };
    }

    /// The hash that these lead to: the root of the file if the proof is whole.
    pub fn root(self: Hashes) [32]u8 {
        var node = merkle.rootOf(self.hashes);
        var index = self.request.index / self.request.length;
        for (self.uncles) |uncle| {
            node = if (index & 1 == 0) merkle.hashPair(node, uncle) else merkle.hashPair(uncle, node);
            index >>= 1;
        }
        return node;
    }
};

/// The parts of a file's tree that an answer needs.
pub const FileTree = struct {
    /// From the hashes of the pieces to the root.
    pieces: *const merkle.MerkleTree,
    /// How many layers the hash of a piece is above those of its blocks.
    piece_layer: u32,
    /// Over the blocks from `first_block`, at least up to `piece_layer`.
    blocks: ?*const merkle.MerkleTree = null,
    first_block: u32 = 0,

    fn node(self: FileTree, height: u32, index: u32) [32]u8 {
        if (height >= self.piece_layer) return self.pieces.layers[height - self.piece_layer][index];
        return self.blocks.?.layers[height][index - (self.first_block >> @intCast(height))];
    }
};

/// The payload of the answer to a valid request. The caller frees it.
pub fn encodeHashes(allocator: std.mem.Allocator, request: Request, tree: FileTree) ![]u8 {
    const uncle_count = request.uncleCount();
    const payload = try allocator.alloc(u8, Request.size + (request.length + uncle_count) * 32);
    payload[0..Request.size].* = request.encode();
    const out = std.mem.bytesAsSlice([32]u8, payload[Request.size..]);
    for (out[0..request.length], request.index..) |*hash, index| hash.* = tree.node(request.base_layer, @intCast(index));
    var height = request.base_layer + std.math.log2_int(u32, request.length);
    var index = request.index / request.length;
    for (out[request.length..]) |*uncle| {
        uncle.* = tree.node(height, index ^ 1);
        height += 1;
        index >>= 1;
    }
    return payload;
}

// The bytes of whole messages are in the tests of `io/hash_messages.zig`.

test "a request must fit the tree of the file" {
    const good: Request = .{ .pieces_root = @splat(1), .base_layer = 1, .index = 4, .length = 4, .proof_layers = 2 };
    try std.testing.expect(good.isValid(4));
    const max = std.math.maxInt(u32);
    for ([_]struct { []const u8, u32 }{
        .{ "base_layer", 2 },   .{ "base_layer", 4 },     .{ "base_layer", max }, .{ "index", 2 },
        .{ "index", 8 },        .{ "index", max - 3 },    .{ "length", 0 },       .{ "length", 1 },
        .{ "length", 3 },       .{ "length", 8 },         .{ "length", max },     .{ "length", 1 << 31 },
        .{ "proof_layers", 3 }, .{ "proof_layers", max },
    }) |case| {
        var bad = good;
        inline for (.{ "base_layer", "index", "length", "proof_layers" }) |name| {
            if (std.mem.eql(u8, case[0], name)) @field(bad, name) = case[1];
        }
        try std.testing.expect(!bad.isValid(4));
    }
    // The root alone, as for a file of one block, is no layer that one may ask for.
    try std.testing.expect(!(Request{ .pieces_root = @splat(1), .base_layer = 0, .index = 0, .length = 2, .proof_layers = 0 }).isValid(0));
    // Longer than any piece needs.
    try std.testing.expect(!(Request{ .pieces_root = @splat(1), .base_layer = 0, .index = 0, .length = 2 * max_length, .proof_layers = 0 }).isValid(20));
}

test "an answer must be as long as it says" {
    var payload: [Request.size + 5 * 32]u8 = @splat(7);
    var request: Request = .{ .pieces_root = @splat(1), .base_layer = 1, .index = 0, .length = 4, .proof_layers = 2 };
    payload[0..Request.size].* = request.encode();
    const decoded = try Hashes.decode(&payload);
    try std.testing.expectEqual(4, decoded.hashes.len);
    try std.testing.expectEqual(1, decoded.uncles.len);
    for (0..payload.len) |len| try std.testing.expectError(error.InvalidMessage, Hashes.decode(payload[0..len]));
    // Each names more or fewer hashes than there are, and no length that is allowed.
    for ([_][2]u32{ .{ 0, 2 }, .{ 1, 4 }, .{ 3, 2 }, .{ 2, 2 }, .{ 4, 1 }, .{ 4, 3 }, .{ 8192, 2 }, .{ 1 << 31, 0 }, .{ 4, std.math.maxInt(u32) } }) |case| {
        request.length, request.proof_layers = case;
        payload[0..Request.size].* = request.encode();
        try std.testing.expectError(error.InvalidMessage, Hashes.decode(&payload));
    }
}
