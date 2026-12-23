//! Every parser of bencode, on the same input.

const std = @import("std");
const varuna = @import("varuna");
const hegel = @import("hegel");
const harness = @import("harness.zig");
const inputs = @import("inputs.zig");
const Allocator = std.mem.Allocator;
const TestCase = hegel.TestCase;
const bencode = varuna.torrent.bencode;
const Scanner = varuna.net.bencode_scanner.BencodeScanner(error{Invalid});

test "encoded bencode parses to the same value" {
    try harness.check(@src(), struct {
        fn property(tc: *TestCase) !void {
            const value = try tc.draw(inputs.Bencode{});
            try harness.call(tc, 1 << 20, same, .{ tc, value });
        }
        fn same(a: Allocator, tc: *TestCase, value: bencode.Value) !void {
            const text = try varuna.torrent.bencode_encode.encode(a, value);
            defer a.free(text);
            const parsed = try bencode.parse(a, text);
            defer bencode.freeValue(a, parsed);
            const again = try varuna.torrent.bencode_encode.encode(a, parsed);
            defer a.free(again);
            try tc.expectEqualSlices(u8, text, again);
            try std.testing.expectEqualDeep(value, parsed);
        }
    }.property);
}

test "both bencode parsers accept the same input" {
    try harness.check(@src(), struct {
        fn property(tc: *TestCase) !void {
            try harness.call(tc, 1 << 20, agree, .{ tc, try tc.draw(inputs.BencodeText{}) });
        }
        fn agree(a: Allocator, tc: *TestCase, text: []const u8) !void {
            var scanner: Scanner = .init(text);
            const scanned = if (scanner.skipValue()) |_| scanner.isAtEnd() else |_| false;
            const value: ?bencode.Value = bencode.parse(a, text) catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => null,
            };
            defer if (value) |v| bencode.freeValue(a, v);
            if (scanned != (value != null)) return tc.fail("scanner accepts: {}, parser accepts: {}", .{ scanned, value != null });
        }
    }.property);
}

test "accepted bencode is in the one form that we write" {
    try harness.check(@src(), struct {
        fn property(tc: *TestCase) !void {
            try harness.call(tc, 1 << 20, canonical, .{ tc, try tc.draw(inputs.BencodeText{}) });
        }
        fn canonical(a: Allocator, tc: *TestCase, text: []const u8) !void {
            const value = bencode.parse(a, text) catch |err| return if (err == error.OutOfMemory) err else {};
            defer bencode.freeValue(a, value);
            const written = try varuna.torrent.bencode_encode.encode(a, value);
            defer a.free(written);
            // Like libtorrent, we also accept leading zeros, and -0.
            var i: usize = 0;
            for (text, 0..) |c, at| {
                const extra = c == '0' or (c == '-' and std.mem.startsWith(u8, text[at + 1 ..], "0"));
                if (i < written.len and c == written[i]) i += 1 else if (!extra) break;
            } else if (i == written.len) return;
            return tc.fail("written as {f}", .{std.zig.fmtString(written)});
        }
    }.property);
}
