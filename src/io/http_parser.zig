//! One HTTP/1 message per parser. llhttp pauses at the head so callers can
//! choose a body destination, and at the end so pipelined bytes stay unread.
//! No receive buffer or callback context needs to survive an execute call.
const std = @import("std");
const c = @import("llhttp_c");
const Parser = @This();

pub const Kind = enum { request, response };
const settings: c.llhttp_settings_t = .{
    .on_url = onUrl,
    .on_headers_complete = pause,
    .on_body = onBody,
    .on_message_complete = pause,
};

raw: c.llhttp_t = undefined,
consumed: usize = 0,
head_len: usize = 0,
done: bool = false,
url_start: usize = 0,
url_len: usize = 0,
payload_end: usize = 0,

const Write = *const fn (*anyopaque, []const u8) anyerror!void;
const Feed = struct {
    parser: *Parser,
    base: [*]const u8,
    context: *anyopaque = undefined,
    write: Write = undefined,
    failure: ?anyerror = null,

    fn offset(self: *const Feed, at: [*c]const u8) usize {
        return self.parser.consumed + (@intFromPtr(at) - @intFromPtr(self.base));
    }
};

fn pause(_: [*c]c.llhttp_t) callconv(.c) c_int {
    return c.HPE_PAUSED;
}

fn onUrl(raw: [*c]c.llhttp_t, at: [*c]const u8, len: usize) callconv(.c) c_int {
    const feed: *Feed = @ptrCast(@alignCast(raw.*.data));
    if (feed.parser.url_len == 0) feed.parser.url_start = feed.offset(at);
    feed.parser.url_len += len;
    return 0;
}

// Bound chunk extensions and trailers even when the body goes straight to
// caller storage and the wire bytes are never buffered.
const max_overhead = 8192;

fn onBody(raw: [*c]c.llhttp_t, at: [*c]const u8, len: usize) callconv(.c) c_int {
    if (len == 0) return 0;
    const feed: *Feed = @ptrCast(@alignCast(raw.*.data));
    const start = feed.offset(at);
    if (start - feed.parser.payload_end > max_overhead) return c.HPE_USER;
    feed.parser.payload_end = start + len;
    feed.write(feed.context, at[0..len]) catch |err| {
        feed.failure = err;
        return c.HPE_USER;
    };
    return 0;
}

fn execute(self: *Parser, input: []const u8, feed: *Feed) !bool {
    self.raw.data = feed;
    defer self.raw.data = null;
    const code = c.llhttp_execute(&self.raw, input.ptr, input.len);
    if (feed.failure) |err| return err;
    switch (code) {
        c.HPE_OK => self.consumed += input.len,
        c.HPE_PAUSED => self.consumed = feed.offset(c.llhttp_get_error_pos(&self.raw)),
        else => return if (self.head_len != 0) error.InvalidChunkedBody else error.InvalidHttpMessage,
    }
    return code == c.HPE_PAUSED;
}

/// Returns the number of bytes consumed from this slice. head_len stays zero
/// until the entire head has passed llhttp's default checks.
pub fn readHead(self: *Parser, kind: Kind, input: []const u8) !usize {
    std.debug.assert(self.head_len == 0);
    if (self.consumed == 0) {
        c.llhttp_init(&self.raw, if (kind == .request) c.HTTP_REQUEST else c.HTTP_RESPONSE, &settings);
    }
    const before = self.consumed;
    var feed = Feed{ .parser = self, .base = input.ptr };
    if (try self.execute(input, &feed)) {
        if (self.raw.http_major != 1 or self.raw.http_minor > 1 or self.raw.upgrade != 0 or self.status() == 101)
            return error.InvalidHttpMessage;
        self.head_len = self.consumed;
        self.payload_end = self.consumed;
        c.llhttp_resume(&self.raw);
    }
    return self.consumed - before;
}

/// Call even for an empty first slice. A bodyless message completes here.
pub fn readBody(self: *Parser, input: []const u8, context: *anyopaque, write: Write) !usize {
    std.debug.assert(self.head_len != 0 and !self.done);
    const before = self.consumed;
    var feed = Feed{ .parser = self, .base = input.ptr, .context = context, .write = write };
    self.done = try self.execute(input, &feed);
    if (self.consumed - self.payload_end > max_overhead) return error.InvalidChunkedBody;
    return self.consumed - before;
}

/// Only a close-delimited response can complete at EOF. Our completion
/// callback always pauses, including when called by llhttp_finish.
pub fn finish(self: *Parser) !void {
    if (self.done) return;
    if (self.head_len == 0 or c.llhttp_finish(&self.raw) != c.HPE_PAUSED)
        return error.UnexpectedEndOfStream;
    self.done = true;
}

pub fn skipHeadResponseBody(self: *Parser) void {
    self.raw.flags |= c.F_SKIPBODY;
}

pub fn remainingLength(self: *const Parser) ?u64 {
    if (self.raw.flags & c.F_CONTENT_LENGTH == 0) return null;
    return self.raw.content_length;
}

pub fn keepAlive(self: *const Parser) bool {
    return c.llhttp_should_keep_alive(&self.raw) != 0;
}

pub fn status(self: *const Parser) u16 {
    return self.raw.status_code;
}

pub fn method(self: *const Parser) []const u8 {
    return std.mem.span(c.llhttp_method_name(self.raw.method));
}

pub fn target(self: *const Parser, head: []const u8) []const u8 {
    return head[self.url_start..][0..self.url_len];
}

pub fn isHttp10(self: *const Parser) bool {
    return self.raw.http_minor == 0;
}

test "HTTP chunk extensions and trailers are bounded across reads" {
    const ignore = struct {
        fn write(_: *anyopaque, _: []const u8) !void {}
    }.write;
    const long: [max_overhead]u8 = @splat('x');
    var context: u8 = 0;
    for ([_][]const u8{ "1;foo=", "0\r\nX: " }) |start| {
        var parser: Parser = .{};
        _ = try parser.readHead(.response, "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n");
        _ = try parser.readBody(start, &context, ignore);
        try std.testing.expectError(error.InvalidChunkedBody, parser.readBody(&long, &context, ignore));
    }
}
