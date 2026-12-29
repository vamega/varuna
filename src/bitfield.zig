const std = @import("std");
const posix = @import("posix_compat");

pub const Bitfield = struct {
    bits: []u8,
    piece_count: u32,
    count: u32 = 0,

    pub fn init(allocator: std.mem.Allocator, piece_count: u32) !Bitfield {
        const bits = try allocator.alloc(u8, byteCount(piece_count));
        @memset(bits, 0);
        return .{
            .bits = bits,
            .piece_count = piece_count,
        };
    }

    pub fn deinit(self: *Bitfield, allocator: std.mem.Allocator) void {
        allocator.free(self.bits);
        self.* = undefined;
    }

    pub fn has(self: Bitfield, piece_index: u32) bool {
        if (piece_index >= self.piece_count) return false;

        const byte_index: usize = @intCast(piece_index / 8);
        const bit_index: u3 = @intCast(7 - (piece_index % 8));
        return (self.bits[byte_index] & (@as(u8, 1) << bit_index)) != 0;
    }

    /// Whether any piece from `first` to before `end` is there.
    pub fn hasAny(self: Bitfield, first: u32, end: u32) bool {
        const limit: u64 = @min(end, self.piece_count);
        var i: u64 = first;
        while (i < limit) {
            if (i % 8 == 0 and self.bits[@intCast(i / 8)] == 0) {
                i += 8;
                continue;
            }
            if (self.has(@intCast(i))) return true;
            i += 1;
        }
        return false;
    }

    /// Count set bits in the piece range [first, min(end, piece_count)).
    pub fn countRange(self: Bitfield, first: u32, end: u32) u32 {
        const limit: u32 = @min(end, self.piece_count);
        if (first >= limit) return 0;

        const first_byte: usize = @intCast(first / 8);
        const first_off: u32 = first % 8;
        const last_bit: u32 = limit - 1;
        const last_byte: usize = @intCast(last_bit / 8);
        const last_off: u32 = last_bit % 8;
        const head_shift: u3 = @intCast(first_off);
        const tail_shift: u3 = @intCast(7 - last_off);
        const head: u8 = @as(u8, 0xFF) >> head_shift;

        if (first_byte == last_byte) {
            const tail: u8 = @as(u8, 0xFF) << tail_shift;
            return @popCount(self.bits[first_byte] & head & tail);
        }

        var total: u32 = 0;
        if (first_off != 0) {
            total += @popCount(self.bits[first_byte] & head);
        }
        const start: usize = first_byte + @intFromBool(first_off != 0);
        const end_byte: usize = last_byte + @intFromBool(last_off == 7);
        var i: usize = start;
        while (i + 8 <= end_byte) : (i += 8) {
            const word = std.mem.readInt(u64, self.bits[i..][0..8], .little);
            total += @popCount(word);
        }
        while (i < end_byte) : (i += 1) {
            total += @popCount(self.bits[i]);
        }
        if (last_off != 7) {
            const tail: u8 = @as(u8, 0xFF) << tail_shift;
            total += @popCount(self.bits[last_byte] & tail);
        }
        return total;
    }

    /// Count pieces set in both bitfields, up to the shorter piece count.
    pub fn countIntersection(self: Bitfield, other: Bitfield) u32 {
        const limit: u32 = @min(self.piece_count, other.piece_count);
        const full_bytes: usize = @intCast(limit / 8);
        const rem: u32 = limit % 8;
        var total: u32 = 0;
        var i: usize = 0;
        while (i + 8 <= full_bytes) : (i += 8) {
            const a = std.mem.readInt(u64, self.bits[i..][0..8], .little);
            const b = std.mem.readInt(u64, other.bits[i..][0..8], .little);
            total += @popCount(a & b);
        }
        while (i < full_bytes) : (i += 1) {
            total += @popCount(self.bits[i] & other.bits[i]);
        }
        if (rem > 0) {
            const shift: u3 = @intCast(8 - rem);
            const mask: u8 = @as(u8, 0xFF) << shift;
            total += @popCount(self.bits[full_bytes] & other.bits[full_bytes] & mask);
        }
        return total;
    }

    /// Whether there is a piece that this bitfield has and `other` does not.
    pub fn hasDifference(self: Bitfield, other: Bitfield) bool {
        const common: u32 = @min(self.piece_count, other.piece_count);
        const full_bytes: usize = @intCast(common / 8);
        const rem: u32 = common % 8;
        var i: usize = 0;
        while (i + 8 <= full_bytes) : (i += 8) {
            const a = std.mem.readInt(u64, self.bits[i..][0..8], .little);
            const b = std.mem.readInt(u64, other.bits[i..][0..8], .little);
            if ((a & ~b) != 0) return true;
        }
        while (i < full_bytes) : (i += 1) {
            if ((self.bits[i] & ~other.bits[i]) != 0) return true;
        }
        if (rem > 0) {
            const shift: u3 = @intCast(8 - rem);
            const mask: u8 = @as(u8, 0xFF) << shift;
            if (((self.bits[full_bytes] & ~other.bits[full_bytes]) & mask) != 0) return true;
        }
        if (self.piece_count > common) {
            return self.anyBetween(common, self.piece_count);
        }
        return false;
    }

    /// Whether any piece in [first, limit) is set. Requires first < limit <= piece_count.
    fn anyBetween(self: Bitfield, first: u32, limit: u32) bool {
        const first_byte: usize = @intCast(first / 8);
        const first_off: u32 = first % 8;
        const last_bit: u32 = limit - 1;
        const last_byte: usize = @intCast(last_bit / 8);
        const last_off: u32 = last_bit % 8;
        const head_shift: u3 = @intCast(first_off);
        const tail_shift: u3 = @intCast(7 - last_off);
        const head: u8 = @as(u8, 0xFF) >> head_shift;
        const tail: u8 = @as(u8, 0xFF) << tail_shift;

        if (first_byte == last_byte) {
            return (self.bits[first_byte] & head & tail) != 0;
        }
        if (first_off != 0 and (self.bits[first_byte] & head) != 0) return true;
        const start: usize = first_byte + @intFromBool(first_off != 0);
        const end: usize = last_byte + @intFromBool(last_off == 7);
        var i: usize = start;
        while (i + 8 <= end) : (i += 8) {
            const word = std.mem.readInt(u64, self.bits[i..][0..8], .little);
            if (word != 0) return true;
        }
        while (i < end) : (i += 1) {
            if (self.bits[i] != 0) return true;
        }
        if (last_off != 7 and (self.bits[last_byte] & tail) != 0) return true;
        return false;
    }

    pub fn set(self: *Bitfield, piece_index: u32) !void {
        if (piece_index >= self.piece_count) {
            return error.InvalidPieceIndex;
        }
        if (self.has(piece_index)) {
            return;
        }

        const byte_index: usize = @intCast(piece_index / 8);
        const bit_index: u3 = @intCast(7 - (piece_index % 8));
        self.bits[byte_index] |= @as(u8, 1) << bit_index;
        self.count += 1;
    }

    pub fn clear(self: *Bitfield, piece_index: u32) void {
        if (piece_index >= self.piece_count) return;
        if (!self.has(piece_index)) return;

        const byte_index: usize = @intCast(piece_index / 8);
        const bit_index: u3 = @intCast(7 - (piece_index % 8));
        self.bits[byte_index] &= ~(@as(u8, 1) << bit_index);
        self.count -= 1;
    }

    pub fn importBitfield(self: *Bitfield, bitfield: []const u8) void {
        @memset(self.bits, 0);
        const copy_length = @min(self.bits.len, bitfield.len);
        @memcpy(self.bits[0..copy_length], bitfield[0..copy_length]);
        self.count = countSetBits(self.bits, self.piece_count);
    }

    pub fn byteCount(piece_count: u32) usize {
        if (piece_count == 0) return 0;
        return @as(usize, (piece_count - 1) / 8) + 1;
    }

    fn countSetBits(bits: []const u8, piece_count: u32) u32 {
        const full_bytes: usize = @intCast(piece_count / 8);
        var total: u32 = 0;
        var i: usize = 0;
        while (i + 8 <= full_bytes) : (i += 8) {
            const word = std.mem.readInt(u64, bits[i..][0..8], .little);
            total += @popCount(word);
        }
        while (i < full_bytes) : (i += 1) {
            total += @popCount(bits[i]);
        }
        const remaining_bits: u32 = piece_count % 8;
        if (remaining_bits > 0) {
            // Mask out trailing bits beyond piece_count (keep only the top remaining_bits)
            const shift: u3 = @intCast(8 - remaining_bits);
            const mask: u8 = @as(u8, 0xFF) << shift;
            total += @popCount(bits[full_bytes] & mask);
        }
        return total;
    }
};

test "a range has a piece only if one is between its ends" {
    var bf = try Bitfield.init(std.testing.allocator, 100);
    defer bf.deinit(std.testing.allocator);
    try bf.set(3);
    try bf.set(90);
    for (0..100) |first| for (first..110) |end| {
        const expected = (first <= 3 and end > 3) or (first <= 90 and end > 90);
        try std.testing.expectEqual(expected, bf.hasAny(@intCast(first), @intCast(end)));
    };
}

test "set and query individual bits" {
    var bf = try Bitfield.init(std.testing.allocator, 16);
    defer bf.deinit(std.testing.allocator);

    try std.testing.expect(!bf.has(0));
    try std.testing.expect(!bf.has(7));
    try std.testing.expectEqual(@as(u32, 0), bf.count);

    try bf.set(0);
    try bf.set(7);
    try bf.set(15);

    try std.testing.expect(bf.has(0));
    try std.testing.expect(bf.has(7));
    try std.testing.expect(bf.has(15));
    try std.testing.expect(!bf.has(1));
    try std.testing.expectEqual(@as(u32, 3), bf.count);
}

test "import external bitfield" {
    var bf = try Bitfield.init(std.testing.allocator, 8);
    defer bf.deinit(std.testing.allocator);

    bf.importBitfield(&.{0b1010_0000});
    try std.testing.expect(bf.has(0));
    try std.testing.expect(!bf.has(1));
    try std.testing.expect(bf.has(2));
    try std.testing.expectEqual(@as(u32, 2), bf.count);
}

test "count tracks set operations" {
    var bf = try Bitfield.init(std.testing.allocator, 4);
    defer bf.deinit(std.testing.allocator);

    try bf.set(0);
    try std.testing.expectEqual(@as(u32, 1), bf.count);
    try bf.set(0);
    try std.testing.expectEqual(@as(u32, 1), bf.count);
    try bf.set(1);
    try std.testing.expectEqual(@as(u32, 2), bf.count);
}

test "out of range index returns false for has" {
    var bf = try Bitfield.init(std.testing.allocator, 4);
    defer bf.deinit(std.testing.allocator);

    try std.testing.expect(!bf.has(4));
    try std.testing.expect(!bf.has(100));
    try std.testing.expectError(error.InvalidPieceIndex, bf.set(4));
}

test "the byte count does not overflow for the most pieces" {
    try std.testing.expectEqual(0, Bitfield.byteCount(0));
    try std.testing.expectEqual(1, Bitfield.byteCount(1));
    try std.testing.expectEqual(1, Bitfield.byteCount(8));
    try std.testing.expectEqual(2, Bitfield.byteCount(9));
    const most = std.math.maxInt(u32);
    try std.testing.expectEqual(1 << 29, Bitfield.byteCount(most));
    for (most - 6..@as(u64, most) + 1) |count| try std.testing.expectEqual(1 << 29, Bitfield.byteCount(@intCast(count)));
    try std.testing.expectEqual((1 << 29) - 1, Bitfield.byteCount(most - 7));
}

/// Only the pages that a test touches take memory.
fn zeroPages(size: usize) ![]align(std.heap.page_size_min) u8 {
    return posix.mmap(null, size, .{ .READ = true, .WRITE = true }, .{ .TYPE = .PRIVATE, .ANONYMOUS = true }, -1, 0) catch error.SkipZigTest;
}

test "a range up to the last possible piece ends" {
    if (@sizeOf(usize) < 8) return error.SkipZigTest;
    const most = std.math.maxInt(u32);
    const bits = try zeroPages(1 << 29);
    defer posix.munmap(bits);
    var bf: Bitfield = .{ .bits = bits, .piece_count = most };
    for (0..20) |back| try std.testing.expect(!bf.hasAny(most - @as(u32, @intCast(back)), most));
    try bf.set(most - 1);
    try std.testing.expect(bf.hasAny(most - 20, most));
    try std.testing.expect(!bf.hasAny(most - 20, most - 1));
}

const test_piece_counts = [_]u32{ 0, 1, 7, 8, 9, 15, 16, 63, 64, 65, 127, 128, 129, 257, 1000 };

fn testFillDirty(bf: *Bitfield, rng: std.Random) void {
    rng.bytes(bf.bits);
    const rem = bf.piece_count % 8;
    if (rem != 0 and bf.bits.len > 0) {
        const valid: u8 = @as(u8, 0xFF) << @intCast(8 - rem);
        bf.bits[bf.bits.len - 1] |= ~valid;
    }
    bf.count = Bitfield.countSetBits(bf.bits, bf.piece_count);
}

fn testNaiveCount(all: Bitfield) u32 {
    var total: u32 = 0;
    var i: u32 = 0;
    while (i < all.piece_count) : (i += 1) {
        if (all.has(i)) total += 1;
    }
    return total;
}

fn testNaiveCountRange(bf: Bitfield, first: u32, end: u32) u32 {
    var total: u32 = 0;
    const limit: u32 = @min(end, bf.piece_count);
    var i: u32 = first;
    while (i < limit) : (i += 1) {
        if (bf.has(i)) total += 1;
    }
    return total;
}

fn testNaiveCountIntersection(a: Bitfield, b: Bitfield) u32 {
    const limit: u32 = @min(a.piece_count, b.piece_count);
    var total: u32 = 0;
    var i: u32 = 0;
    while (i < limit) : (i += 1) {
        if (a.has(i) and b.has(i)) total += 1;
    }
    return total;
}

fn testNaiveHasDifference(a: Bitfield, b: Bitfield) bool {
    const limit: u32 = @max(a.piece_count, b.piece_count);
    var i: u32 = 0;
    while (i < limit) : (i += 1) {
        if (a.has(i) and !b.has(i)) return true;
    }
    return false;
}

test "word-parallel bitfield counts match scalar oracles across piece counts" {
    var prng = std.Random.DefaultPrng.init(0x5eed_1234);
    const rng = prng.random();
    for (test_piece_counts) |piece_count| {
        var a = try Bitfield.init(std.testing.allocator, piece_count);
        defer a.deinit(std.testing.allocator);
        var b = try Bitfield.init(std.testing.allocator, piece_count);
        defer b.deinit(std.testing.allocator);

        testFillDirty(&a, rng);
        testFillDirty(&b, rng);

        try std.testing.expectEqual(testNaiveCount(a), Bitfield.countSetBits(a.bits, piece_count));
        try std.testing.expectEqual(testNaiveCount(a), a.count);
        try std.testing.expectEqual(testNaiveCountIntersection(a, b), a.countIntersection(b));
        try std.testing.expectEqual(testNaiveCountIntersection(b, a), b.countIntersection(a));
        try std.testing.expectEqual(testNaiveHasDifference(a, b), a.hasDifference(b));
        try std.testing.expectEqual(testNaiveHasDifference(b, a), b.hasDifference(a));

        // Explicit all-valid-ones, all-zero, and single-bit patterns exercise
        // every u64 chunk and byte tail boundary.
        @memset(a.bits, 0xFF);
        if (piece_count % 8 != 0) {
            a.bits[a.bits.len - 1] = @as(u8, 0xFF) << @intCast(8 - piece_count % 8);
        }
        try std.testing.expectEqual(piece_count, a.countRange(0, piece_count));
        try std.testing.expectEqual(piece_count, Bitfield.countSetBits(a.bits, piece_count));
        @memset(a.bits, 0);
        @memset(b.bits, 0);
        try std.testing.expectEqual(@as(u32, 0), a.countRange(0, piece_count));
        for (0..piece_count) |idx| {
            const piece: u32 = @intCast(idx);
            a.bits[piece / 8] |= @as(u8, 0x80) >> @intCast(piece % 8);
            a.count = 1;
            try std.testing.expectEqual(@as(u32, 1), a.countRange(piece, piece + 1));
            try std.testing.expectEqual(@as(u32, 1), a.countRange(piece, piece_count));
            try std.testing.expectEqual(@as(u32, 1), testNaiveCountRange(a, piece, piece + 1));
            if (piece + 1 < piece_count) {
                try std.testing.expectEqual(@as(u32, 0), a.countRange(piece + 1, piece_count));
            }
            a.bits[piece / 8] = 0;
        }
        for (test_piece_counts) |other_count| {
            if (other_count == piece_count) continue;
            var other = try Bitfield.init(std.testing.allocator, other_count);
            defer other.deinit(std.testing.allocator);
            testFillDirty(&other, rng);
            try std.testing.expectEqual(testNaiveCountIntersection(a, other), a.countIntersection(other));
            try std.testing.expectEqual(testNaiveHasDifference(a, other), a.hasDifference(other));
            try std.testing.expectEqual(testNaiveHasDifference(other, a), other.hasDifference(a));
        }
    }
}

test "countRange matches the scalar oracle for every pair of ends" {
    const piece_count: u32 = 135;
    var prng = std.Random.DefaultPrng.init(135);
    const rng = prng.random();
    var bf = try Bitfield.init(std.testing.allocator, piece_count);
    defer bf.deinit(std.testing.allocator);
    testFillDirty(&bf, rng);
    // Force the spare bit (piece 135) on to make sure it never counts.
    bf.bits[bf.bits.len - 1] |= 0x01;

    const max_bound: u32 = 140;
    for (0..max_bound + 1) |first| {
        for (0..max_bound + 1) |end| {
            try std.testing.expectEqual(
                testNaiveCountRange(bf, @intCast(first), @intCast(end)),
                bf.countRange(@intCast(first), @intCast(end)),
            );
        }
    }
}

test "countIntersection and hasDifference handle unequal lengths and dirty spare bits" {
    var prng = std.Random.DefaultPrng.init(0xabcdef);
    const rng = prng.random();
    for (test_piece_counts) |a_count| {
        for (test_piece_counts) |b_count| {
            var a = try Bitfield.init(std.testing.allocator, a_count);
            defer a.deinit(std.testing.allocator);
            var b = try Bitfield.init(std.testing.allocator, b_count);
            defer b.deinit(std.testing.allocator);
            testFillDirty(&a, rng);
            testFillDirty(&b, rng);

            try std.testing.expectEqual(testNaiveCountIntersection(a, b), a.countIntersection(b));
            try std.testing.expectEqual(testNaiveHasDifference(a, b), a.hasDifference(b));
            try std.testing.expectEqual(testNaiveHasDifference(b, a), b.hasDifference(a));

            // Identical values have no difference in either direction.
            var same = try Bitfield.init(std.testing.allocator, a_count);
            defer same.deinit(std.testing.allocator);
            @memcpy(same.bits, a.bits);
            same.count = a.count;
            try std.testing.expect(!a.hasDifference(same));
            try std.testing.expect(!same.hasDifference(a));
            try std.testing.expectEqual(testNaiveCount(a), a.countIntersection(same));
        }
    }
}
