//! The only URL parser for trackers, web seeds and downloads.

const std = @import("std");
const printReport = @import("logging").report;
const net = @import("net_compat");
const Writer = std.Io.Writer;

pub const Url = struct {
    /// The text that was parsed. The other slices point into it.
    text: []const u8,
    scheme: Scheme,
    /// Without brackets, port or login, so it can be resolved as it is.
    host: []const u8,
    port: u16,
    /// Path and query as written, without the fragment. Empty, or starts with
    /// `/` or `?`. `http_parse.appendRequest` adds a missing slash.
    target: []const u8,

    pub const Scheme = enum { http, https, udp };
    pub const max_host_len = 253;

    /// No accepted URL holds a control byte or a space. A URL without a scheme
    /// is HTTP, because such trackers exist. A login is skipped, not sent.
    pub fn parse(text: []const u8) error{InvalidUrl}!Url {
        for (text) |c| if (c <= ' ' or c == 0x7f) return error.InvalidUrl;

        var scheme: Scheme = .http;
        var rest = text;
        if (schemeLen(text)) |len| {
            scheme = for (std.enums.values(Scheme)) |known| {
                if (std.ascii.eqlIgnoreCase(text[0..len], @tagName(known))) break known;
            } else return error.InvalidUrl;
            rest = text[len + "://".len ..];
        }

        const authority_len = std.mem.indexOfAny(u8, rest, "/?#") orelse rest.len;
        const target = std.mem.sliceTo(rest[authority_len..], '#');
        const login_len = if (std.mem.lastIndexOfScalar(u8, rest[0..authority_len], '@')) |at| at + 1 else 0;
        const host_port = rest[login_len..authority_len];

        var host: []const u8 = undefined;
        var after_host: []const u8 = undefined;
        if (std.mem.startsWith(u8, host_port, "[")) {
            const close = std.mem.indexOfScalar(u8, host_port, ']') orelse return error.InvalidUrl;
            host = host_port[1..close];
            after_host = host_port[close + 1 ..];
            _ = net.Address.parseIp6(host, 0) catch return error.InvalidUrl;
        } else {
            host = std.mem.sliceTo(host_port, ':');
            after_host = host_port[host.len..];
            for (host) |c| switch (c) {
                'A'...'Z', 'a'...'z', '0'...'9', '-', '.', '_', 0x80...0xff => {},
                else => return error.InvalidUrl,
            };
        }
        if (host.len == 0 or host.len > max_host_len) return error.InvalidUrl;

        const port = if (after_host.len == 0)
            defaultPort(scheme) orelse return error.InvalidUrl
        else
            try parsePort(after_host);

        return .{ .text = text, .scheme = scheme, .host = host, .port = port, .target = target };
    }

    /// The absolute URL that a `Location` header means on this page.
    /// The result always parses. Caller owns it.
    pub fn resolve(
        self: Url,
        allocator: std.mem.Allocator,
        location: []const u8,
    ) error{ InvalidUrl, OutOfMemory }![]u8 {
        if (location.len == 0) return error.InvalidUrl;

        var out = Writer.Allocating.init(allocator);
        defer out.deinit();
        self.writeResolved(&out.writer, location) catch return error.OutOfMemory;
        _ = try parse(out.written());
        return out.toOwnedSlice();
    }

    fn writeResolved(self: Url, w: *Writer, location: []const u8) Writer.Error!void {
        if (schemeLen(location) == null) {
            try w.print("{t}:", .{self.scheme});
            if (!std.mem.startsWith(u8, location, "//")) {
                try w.writeAll("//");
                try self.hostHeader(w);
                const path = std.mem.sliceTo(self.target, '?');
                switch (location[0]) {
                    '/' => {},
                    '?' => try w.writeAll(path),
                    else => if (std.mem.lastIndexOfScalar(u8, path, '/')) |slash| {
                        try w.writeAll(path[0 .. slash + 1]);
                    } else try w.writeByte('/'),
                }
            }
        }
        try writeWithoutSpaces(w, location);
    }

    /// The value for a `Host` header. The port is left out if it is the default.
    pub fn hostHeader(self: Url, w: *Writer) Writer.Error!void {
        const is_ip6 = std.mem.indexOfScalar(u8, self.host, ':') != null;
        if (is_ip6) try w.print("[{s}]", .{self.host}) else try w.writeAll(self.host);
        if (self.port != defaultPort(self.scheme)) try w.print(":{d}", .{self.port});
    }
};

/// Servers and torrents do publish URLs with raw spaces. Browsers send them
/// as `%20`, so do the same. Everything else is left for `parse` to judge.
pub fn writeWithoutSpaces(w: *Writer, text: []const u8) Writer.Error!void {
    var parts = std.mem.splitScalar(u8, text, ' ');
    try w.writeAll(parts.first());
    while (parts.next()) |part| try w.print("%20{s}", .{part});
}

/// Room for any `hostHeader`: brackets, a colon and five digits.
pub const max_host_header_len = Url.max_host_len + 8;

/// Null for `host/x?u=http://y`: a scheme comes before everything else.
fn schemeLen(text: []const u8) ?usize {
    const len = std.mem.indexOf(u8, text, "://") orelse return null;
    return if (std.mem.indexOfAny(u8, text[0..len], "/?#") == null) len else null;
}

fn defaultPort(scheme: Url.Scheme) ?u16 {
    return switch (scheme) {
        .http => 80,
        .https => 443,
        .udp => null,
    };
}

fn parsePort(text: []const u8) error{InvalidUrl}!u16 {
    if (text[0] != ':') return error.InvalidUrl;
    // parseInt also accepts a sign and underscores.
    for (text[1..]) |c| if (!std.ascii.isDigit(c)) return error.InvalidUrl;
    const port = std.fmt.parseInt(u16, text[1..], 10) catch return error.InvalidUrl;
    return if (port == 0) error.InvalidUrl else port;
}

const testing = std.testing;

test "Url.parse splits valid URLs" {
    const Case = struct { []const u8, Url.Scheme, []const u8, u16, []const u8, []const u8 };
    const cases = [_]Case{
        .{ "http://t.example/announce", .http, "t.example", 80, "/announce", "t.example" },
        .{ "http://t.example:80/", .http, "t.example", 80, "/", "t.example" },
        .{ "http://t.example:8080/a/b?k=v", .http, "t.example", 8080, "/a/b?k=v", "t.example:8080" },
        .{ "https://t.example", .https, "t.example", 443, "", "t.example" },
        .{ "https://t.example:80", .https, "t.example", 80, "", "t.example:80" },
        .{ "HTTP://T_1.example?x=1", .http, "T_1.example", 80, "?x=1", "T_1.example" },
        .{ "http://t.example/a#part?x", .http, "t.example", 80, "/a", "t.example" },
        .{ "http://t.example#part", .http, "t.example", 80, "", "t.example" },
        .{ "t.example:6969/announce", .http, "t.example", 6969, "/announce", "t.example:6969" },
        .{ "t.example/a?u=http://x:1/", .http, "t.example", 80, "/a?u=http://x:1/", "t.example" },
        .{ "http://user:p@ss@t.example:1/@x", .http, "t.example", 1, "/@x", "t.example:1" },
        .{ "http://[::1]/a", .http, "::1", 80, "/a", "[::1]" },
        .{ "http://[2001:db8::1]:81/a", .http, "2001:db8::1", 81, "/a", "[2001:db8::1]:81" },
        .{ "udp://t.example:1337/announce", .udp, "t.example", 1337, "/announce", "t.example:1337" },
        .{ "udp://t.example:1337", .udp, "t.example", 1337, "", "t.example:1337" },
        .{ "http://h/caf\xe9", .http, "h", 80, "/caf\xe9", "h" },
    };
    for (cases) |case| {
        errdefer printReport("url: {s}\n", .{case[0]});
        const url = try Url.parse(case[0]);
        try testing.expectEqual(case[1], url.scheme);
        try testing.expectEqualStrings(case[2], url.host);
        try testing.expectEqual(case[3], url.port);
        try testing.expectEqualStrings(case[4], url.target);
        var buf: [max_host_header_len]u8 = undefined;
        var w = Writer.fixed(&buf);
        try url.hostHeader(&w);
        try testing.expectEqualStrings(case[5], w.buffered());
    }
}

test "Url.parse rejects bad URLs" {
    const long_host: [Url.max_host_len + 1]u8 = @splat('a');
    for ([_][]const u8{
        "",               "http://",             "http:///x",         "http://:80/",      "http://user@/",
        "wss://t:1/",     "ftp://t/",            "http://t:/",        "http://t:0/",      "http://t:65536/",
        "http://t:+1/",   "http://t:1_0/",       "http://t:1x/",      "http://a:b:80/",   "http://::1/",
        "http://[::1/",   "http://[::1]x/",      "http://[zz]/",      "http://t%41/",     "http://t\"/",
        "udp://t/x",      "http://t/a b",        "http://t/\r\nX: y", "http://t/\x7f",    " http://t/",
        "http://t/a\x00", "http://t\r\nX: y/a",  "http://u\r\n@t/",   "http://t/#\nX: y", "://t/",
        &long_host,       "magnet:?xt=urn:btih",
    }) |bad| {
        errdefer printReport("url: {s}\n", .{bad});
        try testing.expectError(error.InvalidUrl, Url.parse(bad));
    }
}

test "Url.resolve follows Location forms" {
    const base = try Url.parse("http://t.example:81/dir/file?q=1");
    const cases = [_]struct { []const u8, []const u8 }{
        .{ "https://other/x", "https://other/x" },
        .{ "//other/x", "http://other/x" },
        .{ "/x?y", "http://t.example:81/x?y" },
        .{ "x", "http://t.example:81/dir/x" },
        .{ "?z=http://y", "http://t.example:81/dir/file?z=http://y" },
        .{ "/a b?c d", "http://t.example:81/a%20b?c%20d" },
    };
    for (cases) |case| {
        const text = try base.resolve(testing.allocator, case[0]);
        defer testing.allocator.free(text);
        try testing.expectEqualStrings(case[1], text);
    }
    const no_path = try (try Url.parse("https://t.example?q")).resolve(testing.allocator, "x");
    defer testing.allocator.free(no_path);
    try testing.expectEqualStrings("https://t.example/x", no_path);

    for ([_][]const u8{ "", "/a\nX: y", "ftp://t/" }) |bad| {
        try testing.expectError(error.InvalidUrl, base.resolve(testing.allocator, bad));
    }
}
