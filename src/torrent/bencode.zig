const std = @import("std");

pub const Value = union(enum) {
    integer: i64,
    bytes: []const u8,
    list: []Value,
    dict: []Entry,

    pub const Entry = struct {
        key: []const u8,
        value: Value,
    };
};

pub const ParseError = std.mem.Allocator.Error || std.fmt.ParseIntError || error{
    TrailingData,
    UnexpectedEndOfStream,
    InvalidPrefix,
    InvalidInteger,
    InvalidByteStringLength,
    UnexpectedByte,
    NestingTooDeep,
    TooManyElements,
};

pub fn parse(allocator: std.mem.Allocator, input: []const u8) ParseError!Value {
    return parseInput(allocator, input, .{});
}

/// Also takes a torrent file with something after its end, such as a newline
/// from an editor. libtorrent does too.
pub fn parseFile(allocator: std.mem.Allocator, input: []const u8) ParseError!Value {
    return parseInput(allocator, input, .{ .allow_trailing = true });
}

fn parseInput(allocator: std.mem.Allocator, input: []const u8, options: struct { allow_trailing: bool = false }) ParseError!Value {
    var parser = Parser{
        .allocator = allocator,
        .input = input,
    };

    const value = try parser.parseValue();
    errdefer freeValue(allocator, value);
    if (!options.allow_trailing and !parser.isAtEnd()) {
        return error.TrailingData;
    }

    return value;
}

pub fn dictGet(dict: []const Value.Entry, key: []const u8) ?Value {
    for (dict) |entry| {
        if (std.mem.eql(u8, entry.key, key)) {
            return entry.value;
        }
    }

    return null;
}

/// The text between `i` and `e`. `std.fmt.parseInt` alone also takes `+1` and
/// `1_000`, which no other BitTorrent program accepts.
pub fn parseDecimal(text: []const u8) error{ InvalidInteger, InvalidCharacter, Overflow }!i64 {
    const digits = if (std.mem.startsWith(u8, text, "-")) text[1..] else text;
    for (digits) |c| if (!std.ascii.isDigit(c)) return error.InvalidInteger;
    return std.fmt.parseInt(i64, text, 10);
}

const max_nesting_depth: u32 = 64;
const max_container_elements: u32 = 500_000;

const Parser = struct {
    allocator: std.mem.Allocator,
    input: []const u8,
    index: usize = 0,
    depth: u32 = 0,

    fn parseValue(self: *Parser) ParseError!Value {
        const next = self.peek() orelse return error.UnexpectedEndOfStream;
        return switch (next) {
            'i' => .{ .integer = try self.parseInteger() },
            'l' => .{ .list = try self.parseList() },
            'd' => .{ .dict = try self.parseDict() },
            '0'...'9' => .{ .bytes = try self.parseBytes() },
            else => error.InvalidPrefix,
        };
    }

    fn parseInteger(self: *Parser) ParseError!i64 {
        try self.expectByte('i');
        const start = self.index;
        // i64 fits in at most 20 base-10 digits; allow 1 leading '-'
        // for the negative case (so 21 total). A longer run cannot
        // represent a valid i64 — bound the scan to defend against
        // adversarial multi-MB digit floods.
        const max_int_chars: usize = 21;
        while (self.peek()) |byte| {
            if (byte == 'e') break;
            if (self.index - start >= max_int_chars) return error.InvalidInteger;
            self.index += 1;
        }

        if (self.peek() == null) {
            return error.UnexpectedEndOfStream;
        }

        const digits = self.input[start..self.index];
        if (digits.len == 0) {
            return error.InvalidInteger;
        }

        self.index += 1;
        return parseDecimal(digits);
    }

    fn parseBytes(self: *Parser) ParseError![]const u8 {
        const length_start = self.index;
        // Bound the length-prefix digit scan: a usize fits in at most 20
        // base-10 digits (max u64 = 18446744073709551615, 20 digits). A
        // longer run cannot represent a valid offset into the input —
        // capping the scan also makes parseUnsigned trivially
        // overflow-free and stops adversarial multi-MB digit floods
        // from spinning the parser.
        const max_len_digits: usize = 20;
        while (self.peek()) |byte| {
            if (byte == ':') break;
            if (!std.ascii.isDigit(byte)) return error.InvalidByteStringLength;
            if (self.index - length_start >= max_len_digits) return error.InvalidByteStringLength;
            self.index += 1;
        }

        if (self.peek() == null) {
            return error.UnexpectedEndOfStream;
        }

        const length_slice = self.input[length_start..self.index];
        if (length_slice.len == 0) {
            return error.InvalidByteStringLength;
        }

        self.index += 1;
        const length = try std.fmt.parseUnsigned(usize, length_slice, 10);

        // Saturating-subtraction form: `length > self.input.len - self.index`
        // is overflow-safe (`self.index <= self.input.len` is invariant
        // after the `peek() == null` guard above). The naive
        // `self.index + length > self.input.len` form panicked in safe
        // mode on adversarial `length` values near `maxInt(usize)`.
        if (length > self.input.len - self.index) {
            return error.UnexpectedEndOfStream;
        }
        const end = self.index + length;

        defer self.index = end;
        return self.input[self.index..end];
    }

    fn parseList(self: *Parser) ParseError![]Value {
        try self.expectByte('l');
        if (self.depth >= max_nesting_depth) return error.NestingTooDeep;
        self.depth += 1;
        defer self.depth -= 1;

        var values: std.ArrayListUnmanaged(Value) = .empty;
        errdefer {
            for (values.items) |item| {
                freeValue(self.allocator, item);
            }
            values.deinit(self.allocator);
        }

        while (true) {
            const next = self.peek() orelse return error.UnexpectedEndOfStream;
            if (next == 'e') {
                self.index += 1;
                return try values.toOwnedSlice(self.allocator);
            }
            if (values.items.len >= max_container_elements) return error.TooManyElements;

            const value = try self.parseValue();
            var value_owned = true;
            errdefer if (value_owned) freeValue(self.allocator, value);
            try values.append(self.allocator, value);
            value_owned = false;
        }
    }

    fn parseDict(self: *Parser) ParseError![]Value.Entry {
        try self.expectByte('d');
        if (self.depth >= max_nesting_depth) return error.NestingTooDeep;
        self.depth += 1;
        defer self.depth -= 1;

        var entries: std.ArrayListUnmanaged(Value.Entry) = .empty;
        errdefer {
            for (entries.items) |entry| {
                freeValue(self.allocator, entry.value);
            }
            entries.deinit(self.allocator);
        }

        while (true) {
            const next = self.peek() orelse return error.UnexpectedEndOfStream;
            if (next == 'e') {
                self.index += 1;
                return try entries.toOwnedSlice(self.allocator);
            }
            if (entries.items.len >= max_container_elements) return error.TooManyElements;

            const key = try self.parseBytes();
            const value = try self.parseValue();
            var value_owned = true;
            errdefer if (value_owned) freeValue(self.allocator, value);
            try entries.append(self.allocator, .{
                .key = key,
                .value = value,
            });
            value_owned = false;
        }
    }

    fn expectByte(self: *Parser, byte: u8) ParseError!void {
        if (self.peek() != byte) {
            return error.UnexpectedByte;
        }
        self.index += 1;
    }

    fn peek(self: *Parser) ?u8 {
        if (self.index >= self.input.len) return null;
        return self.input[self.index];
    }

    fn isAtEnd(self: *Parser) bool {
        return self.index == self.input.len;
    }
};

pub fn freeValue(allocator: std.mem.Allocator, value: Value) void {
    switch (value) {
        .integer, .bytes => {},
        .list => |items| {
            for (items) |item| freeValue(allocator, item);
            allocator.free(items);
        },
        .dict => |entries| {
            for (entries) |entry| freeValue(allocator, entry.value);
            allocator.free(entries);
        },
    }
}

test "parse integer value" {
    const value = try parse(std.testing.allocator, "i42e");
    defer freeValue(std.testing.allocator, value);

    try std.testing.expectEqual(Value{ .integer = 42 }, value);
}

test "parse byte string value" {
    const value = try parse(std.testing.allocator, "4:spam");
    defer freeValue(std.testing.allocator, value);

    try std.testing.expectEqualStrings("spam", value.bytes);
}

test "parse nested list and dict values" {
    const input = "d3:cow3:moo4:spamli1ei2eee";
    const value = try parse(std.testing.allocator, input);
    defer freeValue(std.testing.allocator, value);

    try std.testing.expectEqual(@as(usize, 2), value.dict.len);
    try std.testing.expectEqualStrings("cow", value.dict[0].key);
    try std.testing.expectEqualStrings("moo", value.dict[0].value.bytes);
    try std.testing.expectEqualStrings("spam", value.dict[1].key);
    try std.testing.expectEqual(@as(usize, 2), value.dict[1].value.list.len);
    try std.testing.expectEqual(Value{ .integer = 1 }, value.dict[1].value.list[0]);
    try std.testing.expectEqual(Value{ .integer = 2 }, value.dict[1].value.list[1]);
}

test "reject trailing bytes after root value" {
    try std.testing.expectError(error.TrailingData, parse(std.testing.allocator, "i1ei2e"));
}

test "reject truncated list" {
    try std.testing.expectError(error.UnexpectedEndOfStream, parse(std.testing.allocator, "li1e"));
}

// ── Edge case tests ───────────────────────────────────────

test "reject empty input" {
    try std.testing.expectError(error.UnexpectedEndOfStream, parse(std.testing.allocator, ""));
}

test "reject single bytes" {
    // Every single byte value should either parse successfully or return an error, never panic.
    var buf: [1]u8 = undefined;
    for (0..256) |b| {
        buf[0] = @intCast(b);
        if (parse(std.testing.allocator, &buf)) |value| {
            freeValue(std.testing.allocator, value);
        } else |_| {}
    }
}

test "reject deeply nested lists" {
    // 256 nested lists with no closing: "llll...l". Production rejects
    // with NestingTooDeep at depth 64; the test expects that bound.
    const depth = 256;
    var buf: [depth]u8 = undefined;
    @memset(&buf, 'l');
    try std.testing.expectError(error.NestingTooDeep, parse(std.testing.allocator, &buf));
}

test "reject deeply nested dicts" {
    // "d1:ad1:ad1:a..." -- each level is a dict with key "a" and value = next dict.
    // Production rejects with NestingTooDeep once depth exceeds the
    // max_nesting_depth=64 limit.
    const depth = 128;
    // Each nesting level needs "d1:a" (4 bytes) plus "e" closers at the end
    var buf: [depth * 4 + depth]u8 = undefined;
    for (0..depth) |i| {
        buf[i * 4 + 0] = 'd';
        buf[i * 4 + 1] = '1';
        buf[i * 4 + 2] = ':';
        buf[i * 4 + 3] = 'a';
    }
    // Innermost value: "de" (empty dict)
    // Actually we need a value for the last key. Use "de" (empty dict) then close all.
    // Rewrite: we have depth keys, the last one's value is "de", then depth-1 closing 'e's.
    const prefix_len = depth * 4;
    // Replace last 4 bytes of prefix with a value
    // Actually the structure works: d1:a d1:a d1:a ... d1:a <value> e e e ... e
    // We need a value for the innermost key and then depth 'e's to close.
    // Total = prefix_len + 2 (for "de") + depth (for closing 'e's)
    var full_buf = std.testing.allocator.alloc(u8, prefix_len + 2 + depth) catch return;
    defer std.testing.allocator.free(full_buf);
    @memcpy(full_buf[0..prefix_len], buf[0..prefix_len]);
    full_buf[prefix_len] = 'd';
    full_buf[prefix_len + 1] = 'e';
    @memset(full_buf[prefix_len + 2 ..], 'e');

    try std.testing.expectError(error.NestingTooDeep, parse(std.testing.allocator, full_buf));
}

test "parse very long byte string" {
    // Build "10000:<10000 bytes of 'x'>"
    const length = 10000;
    const header = "10000:";
    var buf = std.testing.allocator.alloc(u8, header.len + length) catch return;
    defer std.testing.allocator.free(buf);
    @memcpy(buf[0..header.len], header);
    @memset(buf[header.len..], 'x');

    const value = try parse(std.testing.allocator, buf);
    freeValue(std.testing.allocator, value);
    try std.testing.expectEqual(@as(usize, length), value.bytes.len);
}

test "an integer has only digits and a minus sign" {
    for ([_][]const u8{ "i+1e", "i1_0e", "i--1e", "i-+1e", "i 1e" }) |input| {
        try std.testing.expectError(error.InvalidInteger, parse(std.testing.allocator, input));
    }
    // As in libtorrent.
    for ([_][]const u8{ "i-0e", "i00e" }) |input| {
        try std.testing.expectEqual(Value{ .integer = 0 }, try parse(std.testing.allocator, input));
    }
}

test "parse negative integer" {
    const value = try parse(std.testing.allocator, "i-42e");
    defer freeValue(std.testing.allocator, value);
    try std.testing.expectEqual(Value{ .integer = -42 }, value);
}

test "reject integer overflow" {
    // Larger than i64 max
    try std.testing.expectError(
        error.Overflow,
        parse(std.testing.allocator, "i99999999999999999999e"),
    );
    // Smaller than i64 min
    try std.testing.expectError(
        error.Overflow,
        parse(std.testing.allocator, "i-99999999999999999999e"),
    );
}

test "reject truncated inputs" {
    const truncated_cases = [_][]const u8{
        "i1",
        "3:ab",
        "l",
        "d",
        "d3:foo",
        "d3:fooi1e",
        "li1ei2e",
    };
    for (truncated_cases) |input| {
        try std.testing.expectError(
            error.UnexpectedEndOfStream,
            parse(std.testing.allocator, input),
        );
    }
}

test "reject invalid bencode byte sequences" {
    const invalid_cases = [_][]const u8{
        "xyz",
        "\x00",
        "\xff",
        "i1e trailing",
        "ie",
        "i--1e",
        "iabce",
        "-1:x",
    };
    for (invalid_cases) |input| {
        // Must produce a ParseError (or success), never a panic. The
        // catch makes the error explicitly observed; the success path
        // frees the value.
        const value = parse(std.testing.allocator, input) catch continue;
        freeValue(std.testing.allocator, value);
    }
}

test "parse empty byte string" {
    const value = try parse(std.testing.allocator, "0:");
    defer freeValue(std.testing.allocator, value);
    try std.testing.expectEqualStrings("", value.bytes);
}

test "parse empty list" {
    const value = try parse(std.testing.allocator, "le");
    defer freeValue(std.testing.allocator, value);
    try std.testing.expectEqual(@as(usize, 0), value.list.len);
}

test "parse empty dict" {
    const value = try parse(std.testing.allocator, "de");
    defer freeValue(std.testing.allocator, value);
    try std.testing.expectEqual(@as(usize, 0), value.dict.len);
}

test "parse i64 min and max" {
    {
        const value = try parse(std.testing.allocator, "i9223372036854775807e");
        defer freeValue(std.testing.allocator, value);
        try std.testing.expectEqual(Value{ .integer = std.math.maxInt(i64) }, value);
    }
    {
        const value = try parse(std.testing.allocator, "i-9223372036854775808e");
        defer freeValue(std.testing.allocator, value);
        try std.testing.expectEqual(Value{ .integer = std.math.minInt(i64) }, value);
    }
}

// ── Nesting depth limit tests ────────────────────────────

test "containers may nest to the limit and no deeper" {
    const n = max_nesting_depth;
    const lists: [n + 1]u8 = @splat('l');
    const ends: [n + 1]u8 = @splat('e');
    const dicts: [n + 1][4]u8 = @splat("d1:a".*);
    for ([_]struct { []const u8, []const u8 }{
        .{ lists[0..n], lists[0 .. n + 1] },
        // The innermost dict is empty.
        .{ std.mem.asBytes(&dicts)[0 .. n * 4 - 3], std.mem.asBytes(&dicts)[0 .. n * 4 + 1] },
    }) |pair| {
        const ok = try std.mem.concat(std.testing.allocator, u8, &.{ pair[0], ends[0..n] });
        defer std.testing.allocator.free(ok);
        freeValue(std.testing.allocator, try parse(std.testing.allocator, ok));
        const deep = try std.mem.concat(std.testing.allocator, u8, &.{ pair[1], &ends });
        defer std.testing.allocator.free(deep);
        try std.testing.expectError(error.NestingTooDeep, parse(std.testing.allocator, deep));
    }
}

test "max_container_elements constant is 500000" {
    // Compile-time assertion that the safety limit exists at the expected value.
    try std.testing.expectEqual(@as(u32, 500_000), max_container_elements);
}

test "max_nesting_depth constant is 64" {
    try std.testing.expectEqual(@as(u32, 64), max_nesting_depth);
}

// ── Adversarial bounds tests (parser hardening) ───────────────

test "byte-string length prefix > 20 digits is rejected without overflow" {
    // 21-digit length prefix exceeds usize digit cap; must reject
    // cleanly. Without the bound, parseUnsigned could succeed with
    // a value near maxInt(usize), then `index + length > input.len`
    // would overflow usize and panic in safe mode.
    const inputs = [_][]const u8{
        "999999999999999999999:",
        "9999999999999999999999999999999:",
        "12345678901234567890987654321:hi",
    };
    for (inputs) |inp| {
        try std.testing.expectError(
            error.InvalidByteStringLength,
            parse(std.testing.allocator, inp),
        );
    }
}

test "byte-string length near maxInt(usize) does not wrap" {
    // Fits in usize, but `index + length` does not.
    try std.testing.expectError(
        error.UnexpectedEndOfStream,
        parse(std.testing.allocator, "18446744073709551610:abc"),
    );
}

test "integer with > 21 chars is rejected without panic" {
    // 22-char integer (sign + 21 digits) exceeds the i64 char bound.
    // The parser rejects via either `error.InvalidInteger` (digit-cap
    // hit before 'e') or `error.Overflow` (parseInt failed on a value
    // that won't fit in i64). Both are clean rejections — the only
    // unacceptable outcome is a panic.
    const inputs = [_][]const u8{
        "i999999999999999999999e", // 21 digits
        "i-999999999999999999999e", // sign + 21 digits = 22 chars
        "i00000000000000000000000000000000e", // many digits, even though val=0
    };
    for (inputs) |inp| {
        if (parse(std.testing.allocator, inp)) |value| {
            // Should never succeed — if it does, free and fail.
            freeValue(std.testing.allocator, value);
            try std.testing.expect(false);
        } else |err| {
            try std.testing.expect(
                err == error.InvalidInteger or err == error.Overflow,
            );
        }
    }
}
