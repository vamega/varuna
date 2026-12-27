const std = @import("std");
const layout = @import("layout.zig");
const blocks = @This();

pub const default_block_size: u32 = 16 * 1024;

/// How many blocks a piece of this size has, for every size. Rounding up by
/// adding `block_size - 1` first would wrap for the largest ones.
pub fn blockCount(piece_size: u32, block_size: u32) u32 {
    if (piece_size == 0) return 0;
    return (piece_size - 1) / block_size + 1;
}

pub const Geometry = struct {
    layout: *const layout.Layout,
    block_size: u32 = default_block_size,

    pub const Request = struct {
        piece_index: u32,
        piece_offset: u32,
        length: u32,
    };

    pub fn blockCount(self: Geometry, piece_index: u32) !u32 {
        return blocks.blockCount(try self.layout.pieceSize(piece_index), self.block_size);
    }

    pub fn blockSize(self: Geometry, piece_index: u32, block_index: u32) !u32 {
        const block_count = try self.blockCount(piece_index);
        if (block_index >= block_count) {
            return error.InvalidBlockIndex;
        }

        if (block_index + 1 < block_count) {
            return self.block_size;
        }

        const piece_size = try self.layout.pieceSize(piece_index);
        const consumed = block_index * self.block_size;
        return piece_size - consumed;
    }

    pub fn requestForBlock(self: Geometry, piece_index: u32, block_index: u32) !Request {
        const length = try self.blockSize(piece_index, block_index);
        return .{
            .piece_index = piece_index,
            .piece_offset = block_index * self.block_size,
            .length = length,
        };
    }
};

test "derive block geometry from layout" {
    const path = [_][]const u8{"test.bin"};
    const files = [_]@import("metainfo.zig").Metainfo.File{
        .{ .length = 40_000, .path = path[0..] },
    };
    const hashes = "aaaaaaaaaaaaaaaaaaaabbbbbbbbbbbbbbbbbbbbcccccccccccccccccccc";
    const source = @import("metainfo.zig").Metainfo{
        .info_hash = @as([20]u8, @splat(0)),
        .announce = null,
        .created_by = null,
        .comment = null,
        .name = "test.bin",
        .piece_length = 16_384,
        .pieces = hashes,
        .files = files[0..],
    };

    const built = try layout.build(std.testing.allocator, &source);
    defer layout.freeLayout(std.testing.allocator, built);

    const geometry = Geometry{ .layout = &built };

    try std.testing.expectEqual(@as(u32, 1), try geometry.blockCount(0));
    try std.testing.expectEqual(@as(u32, 1), try geometry.blockCount(1));
    try std.testing.expectEqual(@as(u32, 1), try geometry.blockCount(2));

    const last = try geometry.requestForBlock(2, 0);
    try std.testing.expectEqual(@as(u32, 7_232), last.length);
    try std.testing.expectEqual(@as(u32, 0), last.piece_offset);
}

test "split large pieces into multiple blocks" {
    const path = [_][]const u8{"test.bin"};
    const files = [_]@import("metainfo.zig").Metainfo.File{
        .{ .length = 70_000, .path = path[0..] },
    };
    // 70_000 bytes / 32_768 piece_length = 3 pieces → 60 bytes of hash.
    const hashes =
        "aaaaaaaaaaaaaaaaaaaabbbbbbbbbbbbbbbbbbbbcccccccccccccccccccc";
    const source = @import("metainfo.zig").Metainfo{
        .info_hash = @as([20]u8, @splat(0)),
        .announce = null,
        .created_by = null,
        .comment = null,
        .name = "test.bin",
        .piece_length = 32_768,
        .pieces = hashes,
        .files = files[0..],
    };

    const built = try layout.build(std.testing.allocator, &source);
    defer layout.freeLayout(std.testing.allocator, built);

    const geometry = Geometry{ .layout = &built };

    try std.testing.expectEqual(@as(u32, 2), try geometry.blockCount(0));
    try std.testing.expectEqual(@as(u32, 16_384), try geometry.blockSize(0, 0));
    try std.testing.expectEqual(@as(u32, 16_384), try geometry.blockSize(0, 1));

    try std.testing.expectEqual(@as(u32, 1), try geometry.blockCount(2));
    try std.testing.expectEqual(@as(u32, 4_464), try geometry.blockSize(2, 0));
    try std.testing.expectError(error.InvalidBlockIndex, geometry.blockSize(2, 1));
}

test "the block count of the largest piece does not overflow" {
    const largest = std.math.maxInt(u32);
    const whole: layout.Layout = .{ .piece_length = largest, .piece_count = 2, .total_size = 2 * @as(u64, largest), .files = &.{} };
    const geometry = Geometry{ .layout = &whole };

    try std.testing.expectEqual(@as(u32, 1 << 18), try geometry.blockCount(0));
    try std.testing.expectEqual(@as(u32, default_block_size - 1), try geometry.blockSize(0, (1 << 18) - 1));
}

test "the block count rounds up at every size" {
    for ([_][2]u32{
        .{ 0, 0 },
        .{ 1, 1 },
        .{ default_block_size - 1, 1 },
        .{ default_block_size, 1 },
        .{ default_block_size + 1, 2 },
        .{ 65535 * default_block_size, 65535 },
        .{ 65535 * default_block_size + 1, 65536 },
        // From here on, adding `block_size - 1` first would wrap.
        .{ std.math.maxInt(u32) - default_block_size + 1, (1 << 18) - 1 },
        .{ std.math.maxInt(u32) - default_block_size + 2, 1 << 18 },
        .{ std.math.maxInt(u32), 1 << 18 },
    }) |case| try std.testing.expectEqual(case[1], blockCount(case[0], default_block_size));
    try std.testing.expectEqual(@as(u32, std.math.maxInt(u32)), blockCount(std.math.maxInt(u32), 1));
}
