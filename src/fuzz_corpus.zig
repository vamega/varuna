//! Corpus entries for `std.testing.fuzz`.
const std = @import("std");

/// `Smith.slice` reads a 4-byte length and then the data. Without the length,
/// the first bytes of the text are taken for it.
pub fn slices(comptime inputs: []const []const u8) []const []const u8 {
    return comptime blk: {
        var entries: [inputs.len][]const u8 = undefined;
        for (inputs, &entries) |input, *entry| {
            entry.* = &std.mem.toBytes(std.mem.nativeToLittle(u32, input.len)) ++ input;
        }
        const result = entries;
        break :blk &result;
    };
}

test "a corpus entry arrives as it was written" {
    inline for (.{ "", "d", "a longer text" }) |input| {
        var smith: std.testing.Smith = .{ .in = slices(&.{input})[0] };
        var buffer: [64]u8 = undefined;
        try std.testing.expectEqualStrings(input, buffer[0..smith.slice(&buffer)]);
    }
}
