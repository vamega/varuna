const std = @import("std");
const crypto = @import("../crypto/root.zig");
const Sha1 = crypto.Sha1;
const Sha256 = crypto.Sha256;

/// Compute the v1 info-hash (SHA-1 of the bencoded info dict).
pub fn compute(torrent_bytes: []const u8) ![20]u8 {
    const info_bytes = try findInfoBytes(torrent_bytes);

    var digest: [20]u8 = undefined;
    Sha1.hash(info_bytes, &digest, .{});
    return digest;
}

/// Compute the v2 info-hash (SHA-256 of the bencoded info dict).
/// Used for BEP 52 v2 and hybrid torrents.
pub fn computeV2(torrent_bytes: []const u8) ![32]u8 {
    const info_bytes = try findInfoBytes(torrent_bytes);

    var digest: [32]u8 = undefined;
    Sha256.hash(info_bytes, &digest, .{});
    return digest;
}

const Scanner = @import("../net/bencode_scanner.zig").BencodeScanner(error{InvalidBencode});

/// The bytes come from anyone, and nothing has checked them yet.
pub fn findInfoBytes(torrent_bytes: []const u8) ![]const u8 {
    var scanner: Scanner = .init(torrent_bytes);
    scanner.expectByte('d') catch return error.UnexpectedByte;
    while (scanner.peek() != 'e') {
        const key = try scanner.parseBytes();
        const value_start = scanner.pos;
        try scanner.skipValue();
        if (std.mem.eql(u8, key, "info")) return torrent_bytes[value_start..scanner.pos];
    }
    return error.MissingInfoDictionary;
}

test "find raw info dictionary bytes" {
    const input =
        "d8:announce14:http://tracker" ++ "4:infod6:lengthi5e4:name8:test.bin12:piece lengthi16384e6:pieces20:abcdefghijklmnopqrstee";

    const info = try findInfoBytes(input);
    try std.testing.expectEqualStrings(
        "d6:lengthi5e4:name8:test.bin12:piece lengthi16384e6:pieces20:abcdefghijklmnopqrste",
        info,
    );
}

test "compute info hash matches direct sha1 of raw info bytes" {
    const input =
        "d8:announce14:http://tracker" ++ "4:infod6:lengthi5e4:name8:test.bin12:piece lengthi16384e6:pieces20:abcdefghijklmnopqrstee";

    const expected_info = "d6:lengthi5e4:name8:test.bin12:piece lengthi16384e6:pieces20:abcdefghijklmnopqrste";
    var expected: [20]u8 = undefined;
    Sha1.hash(expected_info, &expected, .{});

    try std.testing.expectEqual(expected, try compute(input));
}

test "compute v2 info hash matches direct sha256 of raw info bytes" {
    const input =
        "d8:announce14:http://tracker" ++ "4:infod6:lengthi5e4:name8:test.bin12:piece lengthi16384e6:pieces20:abcdefghijklmnopqrstee";

    const expected_info = "d6:lengthi5e4:name8:test.bin12:piece lengthi16384e6:pieces20:abcdefghijklmnopqrste";
    var expected: [32]u8 = undefined;
    Sha256.hash(expected_info, &expected, .{});

    try std.testing.expectEqual(expected, try computeV2(input));
}

test "deep nesting is an error and does not use up the stack" {
    // An upload can have 4 MiB, metadata from peers 10 MiB.
    const input = try std.testing.allocator.alloc(u8, 4 * 1024 * 1024);
    defer std.testing.allocator.free(input);
    @memset(input, 'l');
    @memcpy(input[0..7], "d4:info");
    try std.testing.expectError(error.InvalidBencode, findInfoBytes(input));
    for (input[7..], 0..) |*byte, i| byte.* = "d1:a"[i % 4];
    try std.testing.expectError(error.InvalidBencode, findInfoBytes(input));
}

test "a string length past the end of the address space is an error" {
    try std.testing.expectError(error.InvalidBencode, findInfoBytes("d18446744073709551610:"));
    try std.testing.expectError(error.InvalidBencode, findInfoBytes("d4:infod18446744073709551610:"));
}
