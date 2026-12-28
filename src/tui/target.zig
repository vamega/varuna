//! Parses the address of the daemon that `varuna-tui` connects to.
//!
//! A bare `host:port` keeps the old HTTP default and port 8080. A URL with a
//! scheme uses that scheme's default port (80 or 443) and may carry a path
//! prefix for a reverse proxy, for example `https://box.example/varuna`.
const std = @import("std");
const net = @import("net_compat");

pub const Scheme = enum { http, https };

pub const Error = error{
    EmptyTarget,
    InvalidCharacter,
    UnsupportedScheme,
    UserInfoNotAllowed,
    QueryOrFragmentNotAllowed,
    MissingHost,
    InvalidHost,
    BracketsRequired,
    InvalidPort,
};

pub const Target = struct {
    scheme: Scheme = .http,
    host: []const u8,
    port: u16,
    /// Empty, or starts with `/` and has no trailing slash.
    base_path: []const u8 = "",

    /// A short address for the screen and error messages.
    pub fn display(self: Target, allocator: std.mem.Allocator) std.mem.Allocator.Error![]const u8 {
        const is_ip6 = std.mem.indexOfScalar(u8, self.host, ':') != null;
        switch (self.scheme) {
            .https => if (self.port == 443)
                return std.fmt.allocPrint(allocator, "https://{s}{s}{s}{s}", .{
                    if (is_ip6) "[" else "",
                    self.host,
                    if (is_ip6) "]" else "",
                    self.base_path,
                })
            else
                return std.fmt.allocPrint(allocator, "https://{s}{s}{s}:{d}{s}", .{
                    if (is_ip6) "[" else "",
                    self.host,
                    if (is_ip6) "]" else "",
                    self.port,
                    self.base_path,
                }),
            .http => return std.fmt.allocPrint(allocator, "{s}{s}{s}:{d}{s}", .{
                if (is_ip6) "[" else "",
                self.host,
                if (is_ip6) "]" else "",
                self.port,
                self.base_path,
            }),
        }
    }
};

pub fn parse(text: []const u8) Error!Target {
    if (text.len == 0) return error.EmptyTarget;
    for (text) |c| if (c <= ' ' or c == 0x7f) return error.InvalidCharacter;

    var scheme: Scheme = .http;
    var default_port: u16 = 8080;
    var rest = text;
    if (std.mem.indexOf(u8, text, "://")) |separator| {
        const name = text[0..separator];
        if (std.ascii.eqlIgnoreCase(name, "http")) {
            scheme = .http;
            default_port = 80;
        } else if (std.ascii.eqlIgnoreCase(name, "https")) {
            scheme = .https;
            default_port = 443;
        } else return error.UnsupportedScheme;
        rest = text[separator + 3 ..];
    }
    if (rest.len == 0) return error.MissingHost;

    const path_start = std.mem.indexOfAny(u8, rest, "/?#") orelse rest.len;
    const authority = rest[0..path_start];
    const tail = rest[path_start..];
    if (std.mem.indexOfAny(u8, tail, "?#") != null) return error.QueryOrFragmentNotAllowed;
    if (authority.len == 0) return error.MissingHost;
    if (std.mem.indexOfScalar(u8, authority, '@') != null) return error.UserInfoNotAllowed;

    var host: []const u8 = undefined;
    var port: u16 = default_port;
    if (authority[0] == '[') {
        const close = std.mem.indexOfScalar(u8, authority, ']') orelse return error.InvalidHost;
        host = authority[1..close];
        _ = net.Address.parseIp6(host, 0) catch return error.InvalidHost;
        const after = authority[close + 1 ..];
        if (after.len > 0) {
            if (after[0] != ':') return error.InvalidHost;
            port = try parsePort(after[1..]);
        }
    } else {
        if (std.mem.indexOfAny(u8, authority, "[]") != null) return error.InvalidHost;
        if (std.mem.indexOfScalar(u8, authority, ':')) |colon| {
            if (std.mem.indexOfScalarPos(u8, authority, colon + 1, ':') != null) return error.BracketsRequired;
            host = authority[0..colon];
            port = try parsePort(authority[colon + 1 ..]);
        } else host = authority;
        if (host.len == 0) return error.MissingHost;
        for (host) |c| switch (c) {
            'A'...'Z', 'a'...'z', '0'...'9', '-', '.', '_', 0x80...0xff => {},
            else => return error.InvalidHost,
        };
    }
    if (host.len == 0) return error.MissingHost;
    if (host.len > 253) return error.InvalidHost;

    // A prefix of just slashes means no prefix.
    const base_path = std.mem.trimEnd(u8, tail, "/");
    return .{ .scheme = scheme, .host = host, .port = port, .base_path = base_path };
}

pub fn describe(err: Error) []const u8 {
    return switch (err) {
        error.EmptyTarget => "the address is empty",
        error.InvalidCharacter => "the address contains a space or control character",
        error.UnsupportedScheme => "only http:// and https:// addresses are supported",
        error.UserInfoNotAllowed => "credentials in the address are not supported; use --username and --password-file",
        error.QueryOrFragmentNotAllowed => "the address must not contain a query or fragment",
        error.MissingHost => "the address has no host",
        error.InvalidHost => "the host name is not valid",
        error.BracketsRequired => "put an IPv6 address in brackets, such as [::1]:8080",
        error.InvalidPort => "the port must be between 1 and 65535",
    };
}

fn parsePort(text: []const u8) Error!u16 {
    if (text.len == 0) return error.InvalidPort;
    for (text) |c| if (!std.ascii.isDigit(c)) return error.InvalidPort;
    const port = std.fmt.parseInt(u16, text, 10) catch return error.InvalidPort;
    if (port == 0) return error.InvalidPort;
    return port;
}

const testing = std.testing;

test "bare addresses keep HTTP and port 8080" {
    const host = try parse("127.0.0.1:8080");
    try testing.expectEqual(Scheme.http, host.scheme);
    try testing.expectEqualStrings("127.0.0.1", host.host);
    try testing.expectEqual(@as(u16, 8080), host.port);
    try testing.expectEqualStrings("", host.base_path);

    const plain = try parse("box.example");
    try testing.expectEqual(Scheme.http, plain.scheme);
    try testing.expectEqual(@as(u16, 8080), plain.port);

    const ipv6 = try parse("[::1]:8080");
    try testing.expectEqualStrings("::1", ipv6.host);
    try testing.expectEqual(@as(u16, 8080), ipv6.port);
}

test "http and https URLs use their scheme and default port" {
    const http = try parse("http://box.example");
    try testing.expectEqual(Scheme.http, http.scheme);
    try testing.expectEqual(@as(u16, 80), http.port);

    const custom = try parse("http://box.example:8080/prefix/");
    try testing.expectEqual(@as(u16, 8080), custom.port);
    try testing.expectEqualStrings("/prefix", custom.base_path);

    const https = try parse("https://box.example");
    try testing.expectEqual(Scheme.https, https.scheme);
    try testing.expectEqual(@as(u16, 443), https.port);
    try testing.expectEqualStrings("", https.base_path);

    const secure_port = try parse("https://box.example:8443/varuna");
    try testing.expectEqual(Scheme.https, secure_port.scheme);
    try testing.expectEqual(@as(u16, 8443), secure_port.port);
    try testing.expectEqualStrings("/varuna", secure_port.base_path);

    const secure_ipv6 = try parse("https://[::1]:8443/varuna/");
    try testing.expectEqualStrings("::1", secure_ipv6.host);
    try testing.expectEqual(@as(u16, 8443), secure_ipv6.port);
    try testing.expectEqualStrings("/varuna", secure_ipv6.base_path);

    const upper = try parse("HTTPS://BOX.EXAMPLE/");
    try testing.expectEqual(Scheme.https, upper.scheme);
    try testing.expectEqualStrings("", upper.base_path);
}

test "bad addresses are refused with a specific error" {
    try testing.expectError(error.EmptyTarget, parse(""));
    try testing.expectError(error.InvalidCharacter, parse("host\x00"));
    try testing.expectError(error.InvalidCharacter, parse("host name"));
    try testing.expectError(error.UnsupportedScheme, parse("ftp://box.example"));
    try testing.expectError(error.UserInfoNotAllowed, parse("http://user:pass@box.example"));
    try testing.expectError(error.QueryOrFragmentNotAllowed, parse("http://box.example?x=1"));
    try testing.expectError(error.QueryOrFragmentNotAllowed, parse("https://box.example/varuna#top"));
    try testing.expectError(error.MissingHost, parse("http://"));
    try testing.expectError(error.MissingHost, parse(":8080"));
    try testing.expectError(error.InvalidHost, parse("box!example"));
    try testing.expectError(error.InvalidHost, parse("http://[::1"));
    try testing.expectError(error.BracketsRequired, parse("::1"));
    try testing.expectError(error.InvalidHost, parse("[::1]extra"));
    try testing.expectError(error.InvalidPort, parse("box.example:0"));
    try testing.expectError(error.InvalidPort, parse("box.example:65536"));
    try testing.expectError(error.InvalidPort, parse("box.example:"));
    try testing.expectError(error.InvalidPort, parse("box.example:+80"));
}

test "the display shows the scheme for HTTPS" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    try testing.expectEqualStrings("127.0.0.1:8080", try (try parse("127.0.0.1:8080")).display(allocator));
    try testing.expectEqualStrings("[::1]:8080", try (try parse("[::1]:8080")).display(allocator));
    try testing.expectEqualStrings("https://box.example", try (try parse("https://box.example")).display(allocator));
    try testing.expectEqualStrings("https://box.example:8443/varuna", try (try parse("https://box.example:8443/varuna")).display(allocator));
    try testing.expectEqualStrings("https://[::1]:8443/varuna", try (try parse("https://[::1]:8443/varuna")).display(allocator));
}
