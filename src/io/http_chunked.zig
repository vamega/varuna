//! Decoder for `Transfer-Encoding: chunked` bodies (RFC 9112, section 7.1).
//! Pure: it takes bytes in pieces of any size and allocates nothing.

const std = @import("std");

pub const ChunkedDecoder = struct {
    /// The most bytes that may follow each other without body data: a size
    /// line with its extensions, or all trailers.
    pub const max_overhead = 8192;

    state: State = .size_start,
    /// Body bytes that are left in the current chunk.
    left: u64 = 0,
    overhead: usize = 0,

    const State = enum {
        size_start,
        size,
        size_space,
        extension,
        size_lf,
        data,
        data_cr,
        data_lf,
        // The last chunk has been read when these begin.
        trailer_start,
        trailer,
        trailer_lf,
        end_lf,
        done,
    };

    /// Takes bytes off the front of `input` and returns the next body bytes in
    /// them. Null means that more input is needed or that the body is done.
    /// What is then left in `input` does not belong to the body.
    pub fn next(self: *ChunkedDecoder, input: *[]const u8) error{InvalidChunkedBody}!?[]const u8 {
        while (input.len > 0 and self.state != .done) {
            if (self.state == .data) {
                const n: usize = @intCast(@min(self.left, input.len));
                const run = input.*[0..n];
                input.* = input.*[n..];
                self.left -= n;
                if (self.left == 0) self.state = .data_cr;
                return run;
            }
            const c = input.*[0];
            input.* = input.*[1..];
            self.overhead += 1;
            if (self.overhead > max_overhead) return error.InvalidChunkedBody;
            self.state = try self.step(c);
        }
        return null;
    }

    fn step(self: *ChunkedDecoder, c: u8) error{InvalidChunkedBody}!State {
        switch (self.state) {
            .size_start, .size => {
                if (std.fmt.charToDigit(c, 16)) |digit| {
                    if (self.left >> 60 != 0) return error.InvalidChunkedBody;
                    self.left = self.left << 4 | digit;
                    return .size;
                } else |_| {}
                if (self.state == .size) return afterSize(c);
            },
            .size_space => return afterSize(c),
            .extension => return if (c == '\r') .size_lf else if (c == '\n') error.InvalidChunkedBody else .extension,
            .size_lf => if (c == '\n') {
                if (self.left == 0) return .trailer_start;
                self.overhead = 0;
                return .data;
            },
            .data_cr => if (c == '\r') return .data_lf,
            .data_lf => if (c == '\n') return .size_start,
            .trailer_start => return if (c == '\r') .end_lf else if (c == '\n') error.InvalidChunkedBody else .trailer,
            .trailer => return if (c == '\r') .trailer_lf else if (c == '\n') error.InvalidChunkedBody else .trailer,
            .trailer_lf => if (c == '\n') return .trailer_start,
            .end_lf => if (c == '\n') return .done,
            .data, .done => unreachable,
        }
        return error.InvalidChunkedBody;
    }

    /// Some servers pad the size with spaces.
    fn afterSize(c: u8) error{InvalidChunkedBody}!State {
        return switch (c) {
            ' ', '\t' => .size_space,
            ';' => .extension,
            '\r' => .size_lf,
            else => error.InvalidChunkedBody,
        };
    }

    /// Every body byte has arrived, even if the trailers have not.
    pub fn hasWholeBody(self: *const ChunkedDecoder) bool {
        return switch (self.state) {
            .trailer_start, .trailer, .trailer_lf, .end_lf, .done => true,
            else => false,
        };
    }
};

const testing = std.testing;

const Decoded = struct { body: []const u8, rest: usize, decoder: ChunkedDecoder };

/// Decodes `text` given in pieces of `step` bytes.
fn decode(buf: []u8, text: []const u8, step: usize) !Decoded {
    var decoder = ChunkedDecoder{};
    var len: usize = 0;
    var rest: usize = 0;
    var at: usize = 0;
    while (at < text.len) : (at += step) {
        var input = text[at..@min(at + step, text.len)];
        while (try decoder.next(&input)) |run| {
            @memcpy(buf[len..][0..run.len], run);
            len += run.len;
        }
        rest += input.len;
    }
    return .{ .body = buf[0..len], .rest = rest, .decoder = decoder };
}

test "chunked bodies decode the same however they are split" {
    const text = "4\r\nWiki\r\n005 ; name=\"va;l\"\r\npedia\r\n9\r\n\r\n0\r\n\r\n12\r\n" ++
        "00\r\nExpires: never\r\nX: y\r\n\r\nHTTP/1.1 junk";
    var buf: [64]u8 = undefined;
    for (1..text.len + 1) |step| {
        const got = try decode(&buf, text, step);
        try testing.expectEqualStrings("Wikipedia\r\n0\r\n\r\n12", got.body);
        try testing.expectEqual(.done, got.decoder.state);
        try testing.expectEqual("HTTP/1.1 junk".len, got.rest);
    }
}

test "every chunked body round-trips" {
    var prng = std.Random.DefaultPrng.init(0x6368_756e);
    const random = prng.random();
    for (0..2000) |_| {
        var body: [100]u8 = undefined;
        random.bytes(&body);
        var text_buf: [1024]u8 = undefined;
        var text = std.Io.Writer.fixed(&text_buf);
        var at: usize = 0;
        while (at < body.len) {
            const n = random.intRangeAtMost(usize, 1, body.len - at);
            try text.print("{x}\r\n{s}\r\n", .{ n, body[at..][0..n] });
            at += n;
        }
        const whole_body = text.end + 3;
        try text.writeAll("0\r\n\r\n");

        var buf: [100]u8 = undefined;
        const got = try decode(&buf, text.buffered(), random.intRangeAtMost(usize, 1, 40));
        try testing.expectEqualSlices(u8, &body, got.body);
        // A body that is cut anywhere before the end of its last chunk is not whole.
        const cut = random.uintAtMost(usize, text.end);
        const part = try decode(&buf, text.buffered()[0..cut], 7);
        try testing.expectEqual(cut >= whole_body, part.decoder.hasWholeBody());
    }
}

test "malformed chunked bodies are errors" {
    var buf: [64]u8 = undefined;
    for ([_][]const u8{
        "\r\n",                  "g\r\n",        "-1\r\n",         "+4\r\nWiki\r\n",  "0x4\r\nWiki\r\n",
        "4_0\r\n",               ";a=b\r\n",     " 4\r\nWiki\r\n", "4 4\r\nWiki\r\n", "4\nWiki\r\n",
        "4\rWiki",               "4;a\nWiki",    "4\r\nWiki0\r\n", "4\r\nWiki\n0",    "4\r\nWiki\rx",
        "0\r\nTrailer\n",        "0\r\nA: b\rc", "0\r\n\rx",       "0\r\n\n",         "10000000000000000\r\n",
        "fffffffffffffffff\r\n",
    }) |bad| {
        for (1..bad.len + 1) |step| {
            try testing.expectError(error.InvalidChunkedBody, decode(&buf, bad, step));
        }
    }
    // The largest size is legal, and the data simply does not arrive.
    const huge = try decode(&buf, "ffffffffffffffff\r\nabc", 5);
    try testing.expectEqualStrings("abc", huge.body);
    try testing.expect(!huge.decoder.hasWholeBody());
}

test "endless sizes, extensions and trailers are errors" {
    for ([_][]const u8{ "0", "4;", "0\r\n", "0\r\nA: b\r\n" }, [_][]const u8{ "0", "x", "y", "A: b\r\n" }) |start, again| {
        var decoder = ChunkedDecoder{};
        var input = start;
        try testing.expectEqual(null, try decoder.next(&input));
        for (0..ChunkedDecoder.max_overhead) |_| {
            input = again;
            if (decoder.next(&input)) |run| try testing.expectEqual(null, run) else |_| break;
        } else return error.NoLimit;
    }
}
