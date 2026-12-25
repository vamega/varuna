//! Magnet links, URLs and what is sent to trackers.

const std = @import("std");
const varuna = @import("varuna");
const hegel = @import("hegel");
const harness = @import("harness.zig");
const inputs = @import("inputs.zig");
const Allocator = std.mem.Allocator;
const TestCase = hegel.TestCase;
const gen = hegel.gen;
const Url = varuna.net.Url;
const http_text = varuna.net.http_text;
const tracker = varuna.tracker;

fn hash(tc: *TestCase) ![20]u8 {
    return (try tc.draw(gen.bytes(.{ .min_size = 20, .max_size = 20 })))[0..20].*;
}

test "an incomplete download path respects the per-torrent switch" {
    try harness.check(@src(), struct {
        fn property(tc: *TestCase) !void {
            const enabled = try tc.draw(gen.booleans());
            const use_path = try tc.draw(gen.optionals(gen.booleans()));
            const explicit = try tc.draw(gen.sampledFrom([]const u8, &.{ "", "/outside/./dir", "a/../b", "bad\x00name" }));
            const configured = try tc.draw(gen.sampledFrom([]const u8, &.{ "", "/configured" }));
            try harness.call(tc, 1 << 10, agrees, .{ tc, enabled, use_path, explicit, configured });
        }

        fn agrees(a: Allocator, tc: *TestCase, enabled: bool, use_path: ?bool, explicit: []const u8, configured: []const u8) !void {
            const choose = use_path orelse (enabled or explicit.len != 0);
            const result = varuna.rpc.torrent_add.downloadPath(a, explicit, use_path, configured, enabled, "/data");
            if (choose and std.mem.indexOfScalar(u8, explicit, 0) != null)
                return std.testing.expectError(error.InvalidDownloadPath, result);
            const path = try result;
            defer a.free(path);
            const expected = if (!choose)
                ""
            else if (std.mem.startsWith(u8, explicit, "/"))
                "/outside/dir"
            else if (configured.len > 0)
                (if (explicit.len > 0) "/configured/b" else "/configured")
            else
                (if (explicit.len > 0) "/data/temp/b" else "/data/temp");
            try tc.expectEqualSlices(u8, expected, path);
        }
    }.property);
}

/// A URL that is accepted, or almost.
const UrlText = struct {
    pub const Value = []const u8;
    pub fn generate(_: UrlText, tc: *TestCase) hegel.DrawError![]const u8 {
        if (try tc.draw(gen.weightedBooleans(0.1))) return tc.draw(inputs.Text{});
        return inputs.concat(tc, &.{
            try tc.draw(gen.sampledFrom([]const u8, &.{ "http://", "http://", "https://", "https://", "udp://", "HTTP://", "ftp://", "//", "" })),
            try tc.draw(gen.sampledFrom([]const u8, &.{ "", "", "me:secret@", "a@b@" })),
            try tc.draw(gen.sampledFrom([]const u8, &.{ "t.example", "1.2.3.4", "[::1]", "[2001:db8::5]", "x", "t.example", "[::1", "" })),
            try tc.draw(gen.sampledFrom([]const u8, &.{ "", "", ":80", ":443", ":6969", ":0", ":65536", ":+1", ":" })),
            try tc.draw(gen.sampledFrom([]const u8, &.{ "", "/", "/a/announce", "/announce?key=a/b", "?x=1", "#top", "#a?b" })),
            if (try tc.draw(gen.booleans())) try tc.draw(inputs.Text{ .max = 20 }) else "",
        });
    }
};

test "a magnet link that we write parses to what is in it" {
    try harness.check(@src(), struct {
        fn property(tc: *TestCase) !void {
            const info_hash = try hash(tc);
            const v2_hash = info_hash ++ "the rest....".*;
            const version = try tc.draw(gen.sampledFrom(varuna.torrent.metainfo.TorrentVersion, &.{ .v1, .v2, .hybrid }));
            const name = try tc.draw(inputs.Text{ .max = 60 });
            const size = try tc.draw(gen.optionals(gen.integers(u64, .{})));
            const trackers = try tc.draw(gen.lists(inputs.Text{ .max = 60 }, .{ .max_size = 4 }));
            try harness.call(tc, 1 << 16, same, .{ tc, version, info_hash, v2_hash, name, size, trackers });
        }
        fn same(a: Allocator, tc: *TestCase, version: varuna.torrent.metainfo.TorrentVersion, info_hash: [20]u8, v2_hash: [32]u8, name: []const u8, size: ?u64, trackers: []const []const u8) !void {
            const link = try varuna.rpc.compat.buildMagnetUri(
                a,
                if (version == .v2) "" else &std.fmt.bytesToHex(info_hash, .lower),
                if (version == .v1) "" else &std.fmt.bytesToHex(v2_hash, .lower),
                name,
                size,
                trackers,
            );
            defer a.free(link);
            const parsed = try varuna.torrent.magnet.parse(a, link);
            defer parsed.deinit(a);
            try tc.expectEqual(info_hash, parsed.info_hash);
            try tc.expectEqual(if (version == .v2) v2_hash else null, parsed.info_hash_v2);
            try tc.expectEqualSlices(u8, name, parsed.display_name orelse "");
            try tc.expectEqual(trackers.len, parsed.trackers.len);
            for (trackers, parsed.trackers) |expected, found| try tc.expectEqualSlices(u8, expected, found);
        }
    }.property);
}

test "an accepted URL says the same when it is put together again" {
    try harness.check(@src(), struct {
        fn property(tc: *TestCase) !void {
            try harness.call(tc, 1 << 16, same, .{ tc, try tc.draw(UrlText{}) });
        }
        fn same(a: Allocator, tc: *TestCase, text: []const u8) !void {
            const url = Url.parse(text) catch return;
            var out: std.Io.Writer.Allocating = .init(a);
            defer out.deinit();
            try out.writer.print("{t}://", .{url.scheme});
            try url.hostHeader(&out.writer);
            if (out.written().len > "https://".len + varuna.net.url.max_host_header_len) return tc.fail("the host header is too long", .{});
            try out.writer.writeAll(url.target);
            const again = try Url.parse(out.written());
            try tc.expectEqual(url.scheme, again.scheme);
            try tc.expectEqual(url.port, again.port);
            try tc.expectEqualSlices(u8, url.host, again.host);
            try tc.expectEqualSlices(u8, url.target, again.target);
        }
    }.property);
}

test "a redirect to a path stays on its server" {
    try harness.check(@src(), struct {
        fn property(tc: *TestCase) !void {
            const url = try tc.draw(UrlText{});
            const start = try tc.draw(gen.sampledFrom([]const u8, &.{ "/", "/a", "/a/", "?", "a", "", "//t.example/", "http://t.example/" }));
            const location = inputs.concat(tc, &.{ start, try tc.draw(inputs.Text{ .max = 30 }) });
            try harness.call(tc, 1 << 16, stays, .{ tc, url, location });
        }
        fn stays(a: Allocator, tc: *TestCase, text: []const u8, location: []const u8) !void {
            const url = Url.parse(text) catch return;
            const names_server = std.mem.startsWith(u8, location, "//") or
                if (std.mem.find(u8, location, "://")) |at| std.mem.findAny(u8, location[0..at], "/?#") == null else false;
            const target = url.resolve(a, location) catch |err| {
                // Only an empty location, a bad server and control bytes may be refused.
                const refused = location.len == 0 or names_server or for (location) |c| {
                    if (std.ascii.isControl(c)) break true;
                } else false;
                return if (err == error.InvalidUrl and refused) {} else err;
            };
            defer a.free(target);
            const found = try Url.parse(target);
            if (names_server) return;
            try tc.expectEqual(url.scheme, found.scheme);
            try tc.expectEqual(url.port, found.port);
            try tc.expectEqualSlices(u8, url.host, found.host);
        }
    }.property);
}

/// The fields of a query, decoded.
const Query = struct {
    params: varuna.rpc.params.Params,

    /// The part of `url` in front must be `base`, which may have a query already.
    fn parse(a: Allocator, tc: *TestCase, base: []const u8, url: []const u8) !Query {
        if (!std.mem.startsWith(u8, url, base)) return tc.fail("does not start with the tracker's URL: {s}", .{url});
        _ = try Url.parse(url);
        const start = std.mem.findScalar(u8, url, '?') orelse return tc.fail("no query: {s}", .{url});
        const separator = url[base.len];
        if (separator != '&' and start != base.len) return tc.fail("no separator: {s}", .{url});
        return .{ .params = try .parse(a, .{
            .method = "POST",
            .path = "/",
            .body = url[@max(start, base.len) + 1 ..],
            .content_type = "application/x-www-form-urlencoded",
        }) };
    }

    fn expect(self: *const Query, tc: *TestCase, name: []const u8, value: []const u8) !void {
        try tc.expectEqualSlices(u8, value, self.params.get(name) orelse return tc.fail("no {s}", .{name}));
    }
};

test "a tracker gets the fields of an announce as they are" {
    try harness.check(@src(), struct {
        fn property(tc: *TestCase) !void {
            const base = try tc.draw(UrlText{});
            const request: tracker.types.Request = .{
                .announce_url = base,
                .info_hash = try hash(tc),
                .peer_id = try hash(tc),
                .port = try tc.draw(gen.integers(u16, .{})),
                .uploaded = try tc.draw(gen.integers(u64, .{})),
                .downloaded = try tc.draw(gen.integers(u64, .{})),
                .left = try tc.draw(gen.integers(u64, .{})),
                .event = null,
            };
            try harness.call(tc, 1 << 16, arrives, .{ tc, request });
        }
        fn arrives(a: Allocator, tc: *TestCase, request: tracker.types.Request) !void {
            _ = Url.parse(request.announce_url) catch return;
            const base = std.mem.sliceTo(request.announce_url, '#');
            const url = try tracker.announce.buildUrl(a, request);
            defer a.free(url);
            var query = try Query.parse(a, tc, base, url);
            defer query.params.deinit();
            try query.expect(tc, "info_hash", &request.info_hash);
            try query.expect(tc, "peer_id", &request.peer_id);
            var number: [20]u8 = undefined;
            try query.expect(tc, "port", try std.fmt.bufPrint(&number, "{d}", .{request.port}));
            try query.expect(tc, "uploaded", try std.fmt.bufPrint(&number, "{d}", .{request.uploaded}));
            try query.expect(tc, "downloaded", try std.fmt.bufPrint(&number, "{d}", .{request.downloaded}));
            try query.expect(tc, "left", try std.fmt.bufPrint(&number, "{d}", .{request.left}));
        }
    }.property);
}

test "the scrape URL is the announce URL with another last word" {
    try harness.check(@src(), struct {
        fn property(tc: *TestCase) !void {
            const front = try tc.draw(gen.sampledFrom([]const u8, &.{ "http://t.example/", "http://t.example/announce/", "https://t.example:8080/a/b/", "http://announce/" }));
            const back = inputs.concat(tc, &.{
                try tc.draw(gen.sampledFrom([]const u8, &.{ "", ".php", "?key=a/b", "?u=/announce", "?a", "#x?y", "#x/announce" })),
                try tc.draw(inputs.Text{ .max = 20 }),
            });
            // More path would make another word the last one.
            const path_end = std.mem.findAny(u8, back, "?#") orelse back.len;
            try tc.assume(std.mem.findScalar(u8, back[0..path_end], '/') == null);
            try harness.call(tc, 1 << 16, replaced, .{ tc, front, back, try hash(tc) });
        }
        fn replaced(a: Allocator, tc: *TestCase, front: []const u8, back: []const u8, info_hash: [20]u8) !void {
            const announce_url = try std.mem.concat(a, u8, &.{ front, "announce", back });
            defer a.free(announce_url);
            const expected = try std.mem.concat(a, u8, &.{ front, "scrape", std.mem.sliceTo(back, '#') });
            defer a.free(expected);
            _ = Url.parse(announce_url) catch return;
            const url = try tracker.scrape.buildScrapeUrl(a, announce_url, info_hash);
            defer a.free(url);
            var query = try Query.parse(a, tc, expected, url);
            defer query.params.deinit();
            try query.expect(tc, "info_hash", &info_hash);
        }
    }.property);
}
