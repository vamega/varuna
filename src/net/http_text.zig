//! Text rules shared by everything that speaks HTTP: percent-encoding, form
//! bodies and header blocks. Only pure functions, no sockets.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;

/// Encodes every byte that RFC 3986 does not call unreserved, so the result
/// is safe as a path segment, a query value or a form value.
pub fn percentEncode(w: *Writer, bytes: []const u8) Writer.Error!void {
    for (bytes) |c| switch (c) {
        'A'...'Z', 'a'...'z', '0'...'9', '-', '.', '_', '~' => try w.writeByte(c),
        else => try w.print("%{X:0>2}", .{c}),
    };
}

/// `.space` is the rule for forms and queries, `.literal` for paths.
pub const Plus = enum { space, literal };

/// A `%` without two hex digits stays as it is. Caller owns the result.
pub fn percentDecode(allocator: Allocator, text: []const u8, plus: Plus) Allocator.Error![]u8 {
    var out = try std.ArrayList(u8).initCapacity(allocator, text.len);
    errdefer out.deinit(allocator);
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        var c = text[i];
        if (c == '+' and plus == .space) {
            c = ' ';
        } else if (c == '%' and text.len - i > 2) {
            var byte: [1]u8 = undefined;
            if (std.fmt.hexToBytes(&byte, text[i + 1 ..][0..2])) |_| {
                c = byte[0];
                i += 2;
            } else |_| {}
        }
        out.appendAssumeCapacity(c);
    }
    return out.toOwnedSlice(allocator);
}

/// Writes `a=1&b=2`. Names and values are always encoded.
pub const FormWriter = struct {
    w: *Writer,
    first: bool = true,

    pub fn field(self: *FormWriter, name: []const u8, value: []const u8) Writer.Error!void {
        if (!self.first) try self.w.writeByte('&');
        self.first = false;
        try percentEncode(self.w, name);
        try self.w.writeByte('=');
        try percentEncode(self.w, value);
    }
};

pub const Header = struct {
    name: []const u8,
    value: []const u8,
};

/// Goes through the headers of a raw request or response. The start line and
/// malformed lines are skipped, and the body is never read as headers.
pub const HeaderIterator = struct {
    lines: std.mem.SplitIterator(u8, .sequence),

    pub fn init(headers: []const u8) HeaderIterator {
        return .{ .lines = std.mem.splitSequence(u8, headers, "\r\n") };
    }

    pub fn next(self: *HeaderIterator) ?Header {
        while (self.lines.next()) |line| {
            if (line.len == 0) return null;
            const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
            const name = line[0..colon];
            // RFC 9112 does not allow a space before the colon.
            if (name.len == 0 or std.mem.indexOfAny(u8, name, " \t") != null) continue;
            return .{ .name = name, .value = std.mem.trim(u8, line[colon + 1 ..], " \t") };
        }
        return null;
    }
};

/// The first header with this name, in any case.
pub fn findHeader(headers: []const u8, name: []const u8) ?[]const u8 {
    var it = HeaderIterator.init(headers);
    while (it.next()) |header| {
        if (std.ascii.eqlIgnoreCase(header.name, name)) return header.value;
    }
    return null;
}

/// Null only when there is no Content-Length. A value that is not plain
/// decimal digits, or two values that differ, is an error.
pub fn contentLength(headers: []const u8) error{InvalidContentLength}!?u64 {
    var found: ?u64 = null;
    var it = HeaderIterator.init(headers);
    while (it.next()) |header| {
        if (!std.ascii.eqlIgnoreCase(header.name, "content-length")) continue;
        // parseInt also accepts a sign and underscores.
        for (header.value) |c| if (!std.ascii.isDigit(c)) return error.InvalidContentLength;
        const value = std.fmt.parseInt(u64, header.value, 10) catch return error.InvalidContentLength;
        if (found) |previous| if (previous != value) return error.InvalidContentLength;
        found = value;
    }
    return found;
}

/// True if the body is chunked, false if its coding needs no decoding.
pub fn isChunked(headers: []const u8) error{UnsupportedTransferEncoding}!bool {
    var chunked = false;
    var it = HeaderIterator.init(headers);
    while (it.next()) |header| {
        if (!std.ascii.eqlIgnoreCase(header.name, "transfer-encoding")) continue;
        var codings = std.mem.splitScalar(u8, header.value, ',');
        while (codings.next()) |raw| {
            const coding = std.mem.trim(u8, raw, " \t");
            if (coding.len == 0 or std.ascii.eqlIgnoreCase(coding, "identity")) continue;
            // Chunked must be the last coding, and we know no other.
            if (chunked or !std.ascii.eqlIgnoreCase(coding, "chunked")) return error.UnsupportedTransferEncoding;
            chunked = true;
        }
    }
    return chunked;
}

const testing = std.testing;

test "isChunked accepts only the coding that we can decode" {
    for ([_]struct { []const u8, error{UnsupportedTransferEncoding}!bool }{
        .{ "", false },
        .{ "Transfer-Encoding: identity\r\n", false },
        .{ "TRANSFER-encoding:\tChunked \r\n", true },
        .{ "Transfer-Encoding: identity\r\nTransfer-Encoding: chunked\r\n", true },
        .{ "Transfer-Encoding: gzip, chunked\r\n", error.UnsupportedTransferEncoding },
        .{ "Transfer-Encoding: chunked\r\nTransfer-Encoding: gzip\r\n", error.UnsupportedTransferEncoding },
        .{ "Transfer-Encoding: chunked, chunked\r\n", error.UnsupportedTransferEncoding },
        .{ "Transfer-Encoding: xchunked\r\n", error.UnsupportedTransferEncoding },
        .{ "\r\nTransfer-Encoding: chunked\r\n", false },
    }) |case| {
        var buf: [128]u8 = undefined;
        const headers = try std.fmt.bufPrint(&buf, "HTTP/1.1 200 OK\r\n{s}\r\n", .{case[0]});
        try testing.expectEqualDeep(case[1], isChunked(headers));
    }
}

test "percent-encoding round-trips and uses only safe bytes" {
    var prng = std.Random.DefaultPrng.init(0x6874_7470);
    const random = prng.random();
    for (0..2000) |_| {
        var input_buf: [64]u8 = undefined;
        const input = input_buf[0..random.uintAtMost(usize, input_buf.len)];
        random.bytes(input);

        var out_buf: [3 * input_buf.len]u8 = undefined;
        var w = Writer.fixed(&out_buf);
        try percentEncode(&w, input);
        for (w.buffered()) |c| try testing.expect(std.ascii.isAlphanumeric(c) or
            std.mem.indexOfScalar(u8, "-._~%", c) != null);

        for ([_]Plus{ .space, .literal }) |plus| {
            const decoded = try percentDecode(testing.allocator, w.buffered(), plus);
            defer testing.allocator.free(decoded);
            try testing.expectEqualSlices(u8, input, decoded);
        }
    }
}

test "percentDecode keeps malformed escapes and follows the plus rule" {
    const cases = [_]struct { []const u8, Plus, []const u8 }{
        .{ "hello%20world%21", .space, "hello world!" },
        .{ "hello%2", .space, "hello%2" },
        .{ "%", .space, "%" },
        .{ "%zz%4", .space, "%zz%4" },
        .{ "%%41", .space, "%A" },
        .{ "a+b", .space, "a b" },
        .{ "a+b", .literal, "a+b" },
    };
    for (cases) |case| {
        const decoded = try percentDecode(testing.allocator, case[0], case[1]);
        defer testing.allocator.free(decoded);
        try testing.expectEqualStrings(case[2], decoded);
    }
}

test "FormWriter separates and encodes fields" {
    var buf: [64]u8 = undefined;
    var w = Writer.fixed(&buf);
    var form = FormWriter{ .w = &w };
    try form.field("user", "AT&T");
    try form.field("a=b", "1+1 =\n");
    try testing.expectEqualStrings("user=AT%26T&a%3Db=1%2B1%20%3D%0A", w.buffered());
}

test "findHeader has one trim rule and stops before the body" {
    const raw = "HTTP/1.1 200 OK\r\nLocation:\t /x \t\r\nBad Name: 1\r\nX-Pad : 1\r\n\r\nX-Body: 1\r\n";
    try testing.expectEqualStrings("/x", findHeader(raw, "LOCATION").?);
    for ([_][]const u8{ "Bad Name", "X-Pad", "X-Body", "Missing", "HTTP/1.1 200 OK" }) |name| {
        try testing.expectEqual(null, findHeader(raw, name));
    }
}

test "contentLength tells a bad length from no length" {
    try testing.expectEqual(null, contentLength("HTTP/1.1 200 OK\r\nX: 1\r\n\r\n"));
    try testing.expectEqual(42, contentLength("content-length:\t42 \r\n"));
    try testing.expectEqual(7, contentLength("Content-Length: 7\r\nContent-Length: 7\r\n"));
    for ([_][]const u8{ "", "-1", "+1", "1_0", "1 0", "0x10", "7,7", "18446744073709551616" }) |bad| {
        var buf: [64]u8 = undefined;
        const headers = try std.fmt.bufPrint(&buf, "Content-Length: {s}\r\n", .{bad});
        try testing.expectError(error.InvalidContentLength, contentLength(headers));
    }
    try testing.expectError(error.InvalidContentLength, contentLength("Content-Length: 7\r\nContent-Length: 8\r\n"));
}
