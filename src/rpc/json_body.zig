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

    fn writeEscaped(self: Text, out: *std.Io.Writer) !void {
        var rest = self.value;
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
