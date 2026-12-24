const std = @import("std");
const http_text = @import("../net/http_text.zig");
const url_mod = @import("../net/url.zig");
const Url = url_mod.Url;

/// `Url` as `HttpExecutor` reads it. Other code uses `Url` directly.
pub const ParsedUrl = struct {
    url: Url,
    host: []const u8,
    port: u16,
    path: []const u8,
    is_https: bool,
};

pub const Header = http_text.Header;

pub const Request = struct {
    method: []const u8 = "GET",
    host: []const u8,
    /// `Url.target`. A leading slash is added if there is none.
    path: []const u8,
    body: []const u8 = "",
    content_type: ?[]const u8 = null,
    cookie: ?[]const u8 = null,
    extra_headers: []const Header = &.{},
    connection: []const u8 = "keep-alive",
    user_agent: []const u8 = "varuna/0.1",
};

pub const ParsedResponse = struct {
    status: u16,
    headers: []const u8,
    body: []const u8,

    pub fn headerValue(self: ParsedResponse, name: []const u8) ?[]const u8 {
        return http_text.findHeader(self.headers, name);
    }
};

/// Rejects a value that could end its line early and so add a header, or
/// split the request line. Every request that varuna sends is written here.
fn validateRequest(request: Request) error{InvalidRequest}!void {
    if (request.method.len == 0 or request.host.len == 0) return error.InvalidRequest;
    for ([_][]const u8{ request.method, request.path, request.host }) |token| {
        for (token) |c| if (c <= ' ' or c == 0x7f) return error.InvalidRequest;
    }
    try validateHeader("Connection", request.connection);
    try validateHeader("User-Agent", request.user_agent);
    if (request.content_type) |value| try validateHeader("Content-Type", value);
    if (request.cookie) |value| try validateHeader("Cookie", value);
    for (request.extra_headers) |header| {
        if (header.name.len == 0) continue;
        try validateHeader(header.name, header.value);
    }
}

fn validateHeader(name: []const u8, value: []const u8) error{InvalidRequest}!void {
    for (name) |c| if (c <= ' ' or c == 0x7f or c == ':') return error.InvalidRequest;
    // A value may contain spaces and tabs.
    for (value) |c| if ((c < ' ' and c != '\t') or c == 0x7f) return error.InvalidRequest;
}

/// Writes nothing if the request is invalid.
pub fn appendRequest(
    allocator: std.mem.Allocator,
    buf: *std.ArrayList(u8),
    request: Request,
) error{ InvalidRequest, OutOfMemory }!void {
    try validateRequest(request);
    const slash = if (std.mem.startsWith(u8, request.path, "/")) "" else "/";
    try buf.print(allocator, "{s} {s}{s} HTTP/1.1\r\n", .{ request.method, slash, request.path });
    try buf.print(allocator, "Host: {s}\r\n", .{request.host});
    try buf.print(allocator, "Connection: {s}\r\n", .{request.connection});
    try buf.print(allocator, "User-Agent: {s}\r\n", .{request.user_agent});
    if (request.content_type) |content_type| {
        try buf.print(allocator, "Content-Type: {s}\r\n", .{content_type});
    }
    if (request.cookie) |cookie| {
        try buf.print(allocator, "Cookie: {s}\r\n", .{cookie});
    }
    for (request.extra_headers) |header| {
        if (header.name.len == 0) continue;
        try buf.print(allocator, "{s}: {s}\r\n", .{ header.name, header.value });
    }
    if (request.body.len > 0 or !std.mem.eql(u8, request.method, "GET")) {
        try buf.print(allocator, "Content-Length: {}\r\n", .{request.body.len});
    }
    try buf.appendSlice(allocator, "\r\n");
    try buf.appendSlice(allocator, request.body);
}

/// The returned slices point into `text`.
pub fn parseUrl(text: []const u8) error{InvalidUrl}!ParsedUrl {
    const url = try Url.parse(text);
    if (url.scheme == .udp) return error.InvalidUrl;
    return .{
        .url = url,
        .host = url.host,
        .port = url.port,
        .path = url.target,
        .is_https = url.scheme == .https,
    };
}

// ── HTTP response parsing ─────────────────────────────────
//
// Pure functions for parsing HTTP/1.1 response headers and status lines.
// Used by HttpExecutor plus parser-focused tests and benchmarks.

/// Find the start of the HTTP response body (after the \r\n\r\n separator).
pub fn findBodyStart(data: []const u8) ?usize {
    const sep = "\r\n\r\n";
    if (std.mem.indexOf(u8, data, sep)) |pos| {
        return pos + sep.len;
    }
    return null;
}

/// Null for a missing length and for a bad one. New code should use
/// `http_text.contentLength`, which tells them apart.
pub fn parseContentLength(headers: []const u8) ?usize {
    const length = http_text.contentLength(headers) catch return null;
    return std.math.cast(usize, length orelse return null);
}

pub fn bodyEndOffset(body_start: usize, content_length: usize) ?usize {
    return std.math.add(usize, body_start, content_length) catch null;
}

/// Check if the Connection header is set to "close".
pub fn parseConnectionClose(headers: []const u8) bool {
    const value = http_text.findHeader(headers, "connection") orelse return false;
    return std.ascii.eqlIgnoreCase(value, "close");
}

/// Parse the HTTP status code from the response status line.
pub fn parseStatusCode(data: []const u8) ?u16 {
    if (data.len < 12) return null;
    if (!std.mem.startsWith(u8, data, "HTTP/")) return null;
    const space1 = std.mem.indexOfScalar(u8, data, ' ') orelse return null;
    if (space1 + 4 > data.len) return null;
    return std.fmt.parseInt(u16, data[space1 + 1 .. space1 + 4], 10) catch null;
}

pub fn parseResponse(data: []const u8) !ParsedResponse {
    const body_start = findBodyStart(data) orelse return error.IncompleteResponse;
    const status = parseStatusCode(data) orelse return error.InvalidStatusLine;
    return .{
        .status = status,
        .headers = data[0..body_start],
        .body = data[body_start..],
    };
}

test "parseStatusCode" {
    try std.testing.expectEqual(@as(?u16, 200), parseStatusCode("HTTP/1.1 200 OK\r\n"));
    try std.testing.expectEqual(@as(?u16, 404), parseStatusCode("HTTP/1.1 404 Not Found\r\n"));
    try std.testing.expectEqual(@as(?u16, null), parseStatusCode("garbage"));
}

test "a status line that ends before the code has none" {
    // The first space comes late, and the text ends right after it.
    const text = "HTTP/1.1\r\n\r\n 200";
    for (12..text.len) |len| try std.testing.expectEqual(null, parseStatusCode(text[0..len]));
    try std.testing.expectEqual(200, parseStatusCode(text));
}

test "findBodyStart" {
    try std.testing.expectEqual(@as(?usize, 19), findBodyStart("HTTP/1.1 200 OK\r\n\r\nbody"));
    try std.testing.expectEqual(@as(?usize, null), findBodyStart("no separator"));
}

test "parseContentLength" {
    const headers = "HTTP/1.1 200 OK\r\nContent-Length: 42\r\nConnection: close\r\n";
    try std.testing.expectEqual(@as(?usize, 42), parseContentLength(headers));
}

test "parseConnectionClose" {
    try std.testing.expect(parseConnectionClose("HTTP/1.1 200 OK\r\nConnection: close\r\n"));
    try std.testing.expect(!parseConnectionClose("HTTP/1.1 200 OK\r\nConnection: keep-alive\r\n"));
}

test "appendRequest includes method body content type cookie and custom headers" {
    const allocator = std.testing.allocator;
    var buf = std.ArrayList(u8).empty;
    defer buf.deinit(allocator);

    try appendRequest(allocator, &buf, .{
        .method = "POST",
        .host = "127.0.0.1",
        .path = "/api/v2/app/setPreferences",
        .body = "dht=false",
        .content_type = "application/x-www-form-urlencoded",
        .cookie = "SID=abc123",
        .extra_headers = &.{
            .{ .name = "X-Test", .value = "yes" },
        },
        .connection = "close",
        .user_agent = "varuna-ctl/test",
    });

    try std.testing.expectEqualStrings(
        "POST /api/v2/app/setPreferences HTTP/1.1\r\n" ++
            "Host: 127.0.0.1\r\n" ++
            "Connection: close\r\n" ++
            "User-Agent: varuna-ctl/test\r\n" ++
            "Content-Type: application/x-www-form-urlencoded\r\n" ++
            "Cookie: SID=abc123\r\n" ++
            "X-Test: yes\r\n" ++
            "Content-Length: 9\r\n" ++
            "\r\n" ++
            "dht=false",
        buf.items,
    );
}

test "appendRequest rejects every control byte and space outside header values" {
    const allocator = std.testing.allocator;
    var buf = std.ArrayList(u8).empty;
    defer buf.deinit(allocator);

    const good = Request{ .host = "h", .path = "/p" };
    for (0..256) |byte| {
        const c: u8 = @intCast(byte);
        const text = [_]u8{ 'a', c, 'b' };
        const is_control = c < ' ' or c == 0x7f;

        var in_token = [_]Request{ good, good, good };
        in_token[0].method = &text;
        in_token[1].path = &text;
        in_token[2].host = &text;
        for (in_token) |request| {
            buf.clearRetainingCapacity();
            if (is_control or c == ' ') {
                try std.testing.expectError(error.InvalidRequest, appendRequest(allocator, &buf, request));
                try std.testing.expectEqual(0, buf.items.len);
            } else try appendRequest(allocator, &buf, request);
        }

        var in_value = [_]Request{ good, good, good, good, good };
        in_value[0].content_type = &text;
        in_value[1].cookie = &text;
        in_value[2].connection = &text;
        in_value[3].user_agent = &text;
        in_value[4].extra_headers = &.{.{ .name = "X", .value = &text }};
        for (in_value) |request| {
            buf.clearRetainingCapacity();
            if (is_control and c != '\t') {
                try std.testing.expectError(error.InvalidRequest, appendRequest(allocator, &buf, request));
            } else try appendRequest(allocator, &buf, request);
        }
    }
    try std.testing.expectError(error.InvalidRequest, appendRequest(allocator, &buf, .{
        .host = "h",
        .path = "/p",
        .extra_headers = &.{.{ .name = "X: y\r\nZ", .value = "" }},
    }));
}

test "a URL from a torrent, magnet or redirect cannot add a header" {
    const announce = @import("../tracker/announce.zig");
    const magnet = @import("../torrent/magnet.zig");
    const allocator = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const evil = "http://t:1/x HTTP/1.1\r\nX-Injected: yes\r\nX-Rest: ";
    const uri = "magnet:?xt=urn:btih:0102030405060708091011121314151617181920" ++
        "&tr=http://t:1/x%20HTTP/1.1%0D%0AX-Injected:%20yes%0D%0AX-Rest:%20";
    const from_magnet = (try magnet.parse(arena, uri)).trackers[0];
    try std.testing.expectEqualStrings(evil, from_magnet);
    const announce_url = try announce.buildUrl(arena, .{
        .announce_url = from_magnet,
        .info_hash = @splat(0),
        .peer_id = @splat(0),
        .port = 1,
        .left = 1,
    });

    var buf = std.ArrayList(u8).empty;
    for ([_][]const u8{ announce_url, evil, "http://t:1/redirected\nX-Injected: yes" }) |text| {
        try std.testing.expectError(error.InvalidUrl, Url.parse(text));
        try std.testing.expectError(error.InvalidRequest, appendRequest(arena, &buf, .{ .host = "t", .path = text }));
    }
}

test "no accepted URL changes the lines of a request" {
    const allocator = std.testing.allocator;
    var buf = std.ArrayList(u8).empty;
    defer buf.deinit(allocator);

    const seeds = [_][]const u8{
        "http://t.example:81/announce?k=v#f",
        "https://user:pw@[2001:db8::1]:444/a%0d%0ab",
        "t.example?x=http://y/",
    };
    const special = "\r\n\t \x00\x7f:/?#@[]%&+";
    var prng = std.Random.DefaultPrng.init(0x7572_6c);
    const random = prng.random();
    var accepted: usize = 0;
    for (0..20_000) |_| {
        var text_buf: [64]u8 = undefined;
        const seed = seeds[random.uintLessThan(usize, seeds.len)];
        const text = text_buf[0..seed.len];
        @memcpy(text, seed);
        for (0..random.uintAtMost(usize, 3)) |_| {
            text[random.uintLessThan(usize, text.len)] = if (random.boolean())
                special[random.uintLessThan(usize, special.len)]
            else
                random.int(u8);
        }
        const url = Url.parse(text) catch continue;
        accepted += 1;

        var host_buf: [url_mod.max_host_header_len]u8 = undefined;
        var host = std.Io.Writer.fixed(&host_buf);
        try url.hostHeader(&host);
        buf.clearRetainingCapacity();
        try appendRequest(allocator, &buf, .{ .host = host.buffered(), .path = url.target });

        var lines = std.mem.splitSequence(u8, buf.items, "\r\n");
        const start_line = lines.next().?;
        try std.testing.expect(std.mem.startsWith(u8, start_line, "GET /"));
        try std.testing.expectEqual(2, std.mem.countScalar(u8, start_line, ' '));
        for ([_][]const u8{ "Host: ", "Connection: ", "User-Agent: " }) |name| {
            try std.testing.expect(std.mem.startsWith(u8, lines.next().?, name));
        }
        try std.testing.expectEqualStrings("\r\n", lines.rest());
        for (buf.items, 0..) |c, i| switch (c) {
            '\r' => try std.testing.expectEqual('\n', buf.items[i + 1]),
            '\n' => try std.testing.expectEqual('\r', buf.items[i - 1]),
            else => try std.testing.expect(c >= ' ' and c != 0x7f),
        };
    }
    // The mutations must leave enough URLs that parse.
    try std.testing.expect(accepted > 2000);
}

test "parseResponse returns status headers and complete body" {
    const raw = "HTTP/1.1 403 Forbidden\r\n" ++
        "Content-Type: text/plain\r\n" ++
        "Content-Length: 9\r\n" ++
        "\r\n" ++
        "Forbidden";

    const parsed = try parseResponse(raw);
    try std.testing.expectEqual(@as(u16, 403), parsed.status);
    try std.testing.expectEqualStrings("Forbidden", parsed.body);
    try std.testing.expectEqualStrings("text/plain", parsed.headerValue("content-type").?);
}
