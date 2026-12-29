const std = @import("std");
const server = @import("server.zig");

pub const StatusBody = struct {
    status: []const u8,
};

pub const ErrorBody = struct {
    @"error": []const u8,
};

pub const Fixed4 = struct {
    value: f64,

    pub fn jsonStringify(self: Fixed4, writer: anytype) !void {
        try writer.print("{d:.4}", .{self.value});
    }
};

/// A string that may not be valid UTF-8, such as a name from a torrent, a peer
/// or the disk. JSON cannot carry other bytes, and `std.json` would write a list
/// of numbers instead, so each bad byte becomes U+FFFD.
pub const Text = struct {
    value: []const u8,

    pub fn jsonStringify(self: Text, writer: anytype) !void {
        try writer.beginWriteRaw();
        try writer.writer.writeByte('"');
        try self.writeEscaped(writer.writer);
        try writer.writer.writeByte('"');
        writer.endWriteRaw();
    }

    /// Writes the text as the name of a field.
    pub fn writeField(self: Text, writer: anytype) !void {
        try writer.beginObjectFieldRaw();
        try writer.writer.writeByte('"');
        try self.writeEscaped(writer.writer);
        try writer.writer.writeByte('"');
        writer.endObjectFieldRaw();
    }

    const chunk_bytes = 16;
    const Chunk = @Vector(chunk_bytes, u8);

    fn writeEscaped(self: Text, out: *std.Io.Writer) !void {
        const rest = self.value;
        var i: usize = 0;
        var run_start: usize = 0;
        while (i < rest.len) {
            if (rest.len - i >= chunk_bytes) {
                const chunk: Chunk = rest[i..][0..chunk_bytes].*;
                const unsafe = (chunk < @as(Chunk, @splat(0x20))) |
                    (chunk >= @as(Chunk, @splat(0x80))) |
                    (chunk == @as(Chunk, @splat('"'))) |
                    (chunk == @as(Chunk, @splat('\\')));
                if (!@reduce(.Or, unsafe)) {
                    i += chunk_bytes;
                    continue;
                }
                // Find the first unsafe byte inside this chunk.
                const chunk_end = i + chunk_bytes;
                while (i < chunk_end and isSafeAscii(rest[i])) : (i += 1) {}
                if (i == chunk_end) continue;
            } else if (isSafeAscii(rest[i])) {
                i += 1;
                continue;
            }

            const byte = rest[i];
            if (i > run_start) try out.writeAll(rest[run_start..i]);
            if (byte < 0x80) {
                try std.json.Stringify.encodeJsonStringChars(rest[i..][0..1], .{}, out);
                i += 1;
            } else if (std.unicode.utf8ByteSequenceLength(byte)) |seq_len| {
                if (seq_len <= rest.len - i and std.unicode.utf8ValidateSlice(rest[i..][0..seq_len])) {
                    try std.json.Stringify.encodeJsonStringChars(rest[i..][0..seq_len], .{}, out);
                    i += seq_len;
                } else {
                    try out.writeAll("\u{FFFD}");
                    i += 1;
                }
            } else |_| {
                try out.writeAll("\u{FFFD}");
                i += 1;
            }
            run_start = i;
        }
        if (i > run_start) try out.writeAll(rest[run_start..i]);
    }

    fn isSafeAscii(byte: u8) bool {
        return byte >= 0x20 and byte < 0x80 and byte != '"' and byte != '\\';
    }
};

/// The old scalar implementation, kept in tests as the byte-for-byte oracle for
/// `Text.writeEscaped`.
const ScalarEscape = struct {
    fn write(value: []const u8, out: *std.Io.Writer) !void {
        var rest = value;
        while (rest.len > 0) {
            const len = validPrefix(rest);
            try std.json.Stringify.encodeJsonStringChars(rest[0..len], .{}, out);
            if (len == rest.len) return;
            try out.writeAll("\u{FFFD}");
            rest = rest[len + 1 ..];
        }
    }

    fn validPrefix(bytes: []const u8) usize {
        var i: usize = 0;
        while (i < bytes.len) {
            const len = std.unicode.utf8ByteSequenceLength(bytes[i]) catch return i;
            if (len > bytes.len - i or !std.unicode.utf8ValidateSlice(bytes[i..][0..len])) return i;
            i += len;
        }
        return i;
    }
};

fn expectEscapedMatchesScalar(value: []const u8) !void {
    var actual_buf: [4096]u8 = undefined;
    var expected_buf: [4096]u8 = undefined;
    var actual_writer: std.Io.Writer = .fixed(&actual_buf);
    var expected_writer: std.Io.Writer = .fixed(&expected_buf);
    try text(value).writeEscaped(&actual_writer);
    try ScalarEscape.write(value, &expected_writer);
    try std.testing.expectEqualStrings(expected_writer.buffered(), actual_writer.buffered());
}

pub fn text(value: []const u8) Text {
    return .{ .value = value };
}

pub fn append(allocator: std.mem.Allocator, out: *std.ArrayList(u8), value: anytype) !void {
    // Writes to the end of `out` without a temporary buffer: a request's memory
    // comes from an arena, which would keep one buffer for each torrent.
    var writer: std.Io.Writer.Allocating = .fromArrayList(allocator, out);
    defer out.* = writer.toArrayList();
    var json: std.json.Stringify = .{ .writer = &writer.writer, .options = .{} };
    try json.write(value);
}

pub fn alloc(allocator: std.mem.Allocator, value: anytype) ![]u8 {
    var out = std.Io.Writer.Allocating.init(allocator);
    defer out.deinit();

    var json: std.json.Stringify = .{ .writer = &out.writer, .options = .{} };
    try json.write(value);
    return out.toOwnedSlice();
}

pub fn response(allocator: std.mem.Allocator, status: u16, value: anytype) server.Response {
    const body = alloc(allocator, value) catch
        return .{ .status = 500, .body = "{\"error\":\"internal\"}" };
    return .{ .status = status, .body = body, .owned_body = body };
}

pub fn ok(allocator: std.mem.Allocator) server.Response {
    return response(allocator, 200, StatusBody{ .status = "ok" });
}

pub fn errorMessage(allocator: std.mem.Allocator, status: u16, message: []const u8) server.Response {
    return response(allocator, status, ErrorBody{ .@"error" = message });
}

test "alloc serializes structures and escapes string fields" {
    const body = try alloc(std.testing.allocator, .{
        .status = "ok",
        .message = "file \"ready\"",
    });
    defer std.testing.allocator.free(body);

    try std.testing.expectEqualStrings("{\"status\":\"ok\",\"message\":\"file \\\"ready\\\"\"}", body);
}

test "any bytes become a JSON string" {
    var bytes: [256]u8 = undefined;
    for (&bytes, 0..) |*byte, i| byte.* = @intCast(i);
    const cases = [_][]const u8{ &bytes, "", "plain", "\xc3\xa9", "\xc3", "a\xffb\xe2\x82", "\xed\xa0\x80", "\"\\\n\x00\x7f" };
    for (cases) |case| {
        const body = try alloc(std.testing.allocator, .{ .field = text(case) });
        defer std.testing.allocator.free(body);
        const parsed = try std.json.parseFromSlice(struct { field: []const u8 }, std.testing.allocator, body, .{});
        defer parsed.deinit();
        if (std.unicode.utf8ValidateSlice(case)) {
            try std.testing.expectEqualStrings(case, parsed.value.field);
        } else {
            try std.testing.expect(std.mem.indexOf(u8, parsed.value.field, "\u{FFFD}") != null);
        }
    }
}

test "Fixed4 preserves qBittorrent decimal formatting" {
    const body = try alloc(std.testing.allocator, .{ .ratio = Fixed4{ .value = 1.5 } });
    defer std.testing.allocator.free(body);

    try std.testing.expectEqualStrings("{\"ratio\":1.5000}", body);
}

test "Text.writeEscaped matches scalar reference for every byte" {
    var single: [1]u8 = undefined;
    for (0..256) |byte_value| {
        single[0] = @intCast(byte_value);
        try expectEscapedMatchesScalar(&single);
    }

    var buffer: [64]u8 = undefined;
    for (0..256) |byte_value| {
        for (0..buffer.len) |offset| {
            @memset(&buffer, 'a');
            buffer[offset] = @intCast(byte_value);
            try expectEscapedMatchesScalar(&buffer);
        }
    }
}

test "Text.writeEscaped matches scalar reference for malformed UTF-8 across chunk boundaries" {
    const bad_sequences = [_][]const u8{
        "\xc3",
        "\xc3\x28",
        "\xe2\x82",
        "\xe2\x28\xa1",
        "\xf0\x9f\x92",
        "\xf0\x28\x8c\xbc",
        "\xc0\x80",
        "\xc1\xbf",
        "\xed\xa0\x80",
        "\xf4\x90\x80\x80",
        "\x80",
        "\xbf",
        "\xff",
        "\xfe",
        "\xc3\xff",
        "\xe2\x82\xff",
        "\xf0\x9f\x92\xff",
    };
    const offsets = [_]usize{ 13, 14, 15, 16, 17, 30, 31, 32 };
    var buffer: [64]u8 = undefined;
    for (bad_sequences) |sequence| {
        for (offsets) |offset| {
            @memset(&buffer, 'z');
            @memcpy(buffer[offset..][0..sequence.len], sequence);
            try expectEscapedMatchesScalar(&buffer);
        }
    }

    const mixed = "0123456789\xf0\x9f\x92\xa9 abcdefghijkl\xe2\x82\xac \"\\ \x7f\xc3\xa9\xff\x00end";
    try expectEscapedMatchesScalar(mixed);
}

test "Text.writeEscaped matches scalar reference on long ASCII strings" {
    try expectEscapedMatchesScalar("");

    var buffer: [128]u8 = undefined;
    for (0..buffer.len + 1) |len| {
        @memset(buffer[0..len], 'a');
        try expectEscapedMatchesScalar(buffer[0..len]);
    }

    const specials = [_]u8{ '"', '\\', '\n', '\r', '\t', 0x00, 0x08, 0x0C, 0x1F };
    for (0..buffer.len + 1) |len| {
        for (0..len) |pos| {
            @memset(buffer[0..len], 'a');
            buffer[pos] = specials[(len + pos) % specials.len];
            try expectEscapedMatchesScalar(buffer[0..len]);
        }
    }
}

test "Text.writeEscaped matches scalar reference on valid UTF-8" {
    const samples = [_][]const u8{
        "\xc3\xa9",
        "\xe2\x82\xac",
        "\xf0\x9f\x92\xa9",
        "\xf4\x8f\xbf\xbf",
        "plain \xc3\xa9 \"quote\" \\ slash \n \xe2\x82\xac tail",
        "\xc3\xa9\xc3\xa9\xc3\xa9\xc3\xa9\xc3\xa9\xc3\xa9\xc3\xa9\xc3\xa9",
    };
    for (samples) |sample| try expectEscapedMatchesScalar(sample);

    const pieces = [_][]const u8{
        "abc",
        "\xc3\xa9",
        "\xe2\x82\xac",
        "\xf0\x9f\x92\xa9",
        "\"",
        "\\",
        "\n",
        "\x7f",
        "\xff",
    };
    var prng: std.Random.DefaultPrng = .init(0x5eed);
    const random = prng.random();
    var buffer: [256]u8 = undefined;
    for (0..2000) |_| {
        const target_len = random.uintLessThan(usize, buffer.len - 4);
        var pos: usize = 0;
        while (pos < target_len) {
            const piece = pieces[random.uintLessThan(usize, pieces.len)];
            const take = @min(piece.len, target_len - pos);
            @memcpy(buffer[pos..][0..take], piece[0..take]);
            pos += take;
        }
        try expectEscapedMatchesScalar(buffer[0..pos]);
    }
}
