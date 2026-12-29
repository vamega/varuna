const std = @import("std");
const printReport = @import("logging").report;
const varuna = @import("varuna");
const handlers_mod = varuna.rpc.handlers;
const server_mod = varuna.rpc.server;
const SessionManager = varuna.daemon.session_manager.SessionManager;
const State = varuna.daemon.torrent_session.State;

// ── API endpoint tests ─────────────────────────────────────────
//
// These tests verify the new API handler routing and response structure
// by constructing an ApiHandler with a minimal SessionManager (no event
// loop) and exercising each endpoint through the handle() dispatch path.

const TestCtx = struct {
    handler: handlers_mod.ApiHandler,
    sm: *SessionManager,
    sid: [32]u8,

    fn init() TestCtx {
        const sm = std.testing.allocator.create(SessionManager) catch @panic("alloc");
        sm.* = SessionManager.init(std.testing.allocator);
        sm.default_save_path = "/tmp/test-downloads";
        var handler = handlers_mod.ApiHandler{
            .session_manager = sm,
            .sync_state = .{ .allocator = std.testing.allocator },
            .peer_sync_state = .{ .allocator = std.testing.allocator },
        };
        // Test SessionStore directly without an event loop — use a
        // local sim-seeded CSPRNG. Production goes through
        // `ApiHandler.handleLogin` which pulls from the daemon-wide
        // event-loop random.
        var test_rng = @import("varuna").runtime.Random.simRandom(0xa11ce);
        const sid = handler.session_store.createSession(&test_rng);
        return .{ .handler = handler, .sm = sm, .sid = sid };
    }

    fn deinit(self: *TestCtx) void {
        self.sm.deinit();
        std.testing.allocator.destroy(self.sm);
    }

    fn handle(self: *TestCtx, method: []const u8, path: []const u8, body: []const u8) server_mod.Response {
        return self.handler.handle(std.testing.allocator, .{
            .method = method,
            .path = path,
            .body = body,
            .cookie_sid = &self.sid,
        });
    }
};

// ── Route existence tests ──────────────────────────────────────

test "main log authenticates, filters levels and returns only unseen IDs" {
    const allocator = std.testing.allocator;
    var el = varuna.io.event_loop.EventLoop.initBare(allocator, 0) catch |err| {
        if (err == error.SystemResources) return error.SkipZigTest;
        return err;
    };
    defer el.deinit();
    var ctx = TestCtx.init();
    defer ctx.deinit();
    ctx.sm.shared_event_loop = &el;
    const path = "/api/v2/log/main";
    const denied = ctx.handler.handle(allocator, .{ .method = "GET", .path = path, .body = "" });
    try std.testing.expectEqual(403, denied.status);
    const empty = ctx.handle("GET", path, "");
    defer if (empty.owned_body) |body| allocator.free(body);
    try std.testing.expectEqualStrings("[]", empty.body);

    const log = &el.status_log;
    _ = log.add(100, .normal, "normal", .{});
    _ = log.add(101, .warning, "system DNS and \"wg0\"", .{});
    _ = log.add(102, .info, "removed", .{});
    _ = log.add(102, .critical, "critical", .{});

    const Row = struct { id: usize, timestamp: i64, type: u8, message: []const u8 };
    const response = ctx.handle("GET", path, "");
    defer if (response.owned_body) |body| allocator.free(body);
    try std.testing.expectEqual(200, response.status);
    const rows = try std.json.parseFromSlice([]Row, allocator, response.body, .{});
    defer rows.deinit();
    try std.testing.expectEqual(4, rows.value.len);
    for (rows.value, [_]u8{ 1, 4, 2, 8 }, 0..) |row, level, id| {
        try std.testing.expectEqual(id, row.id);
        try std.testing.expectEqual(level, row.type);
    }
    try std.testing.expectEqual(101, rows.value[1].timestamp);
    try std.testing.expectEqualStrings("system DNS and \"wg0\"", rows.value[1].message);

    for ([_]struct { []const u8, []const usize }{
        .{ "?normal=false&info=false&critical=false&last_known_id=-1", &.{1} },
        .{ "?last_known_id=1", &.{ 2, 3 } },
        .{ "?warning=0&last_known_id=0", &.{ 2, 3 } },
        .{ "?last_known_id=bad&warning=bad", &.{ 0, 1, 2, 3 } },
        .{ "?last_known_id=3", &.{} },
        .{ "?last_known_id=2147483647", &.{} },
    }) |case| {
        const query, const expected = case;
        var buf: [128]u8 = undefined;
        const filtered = ctx.handle("GET", try std.fmt.bufPrint(&buf, path ++ "{s}", .{query}), "");
        defer if (filtered.owned_body) |body| allocator.free(body);
        const result = try std.json.parseFromSlice([]Row, allocator, filtered.body, .{});
        defer result.deinit();
        try std.testing.expectEqual(expected.len, result.value.len);
        for (result.value, expected) |row, id| try std.testing.expectEqual(id, row.id);
    }
    const peers = ctx.handle("GET", "/api/v2/log/peers", "");
    defer if (peers.owned_body) |body| allocator.free(body);
    try std.testing.expectEqualStrings("[]", peers.body);
}

test "defaultSavePath returns plain text" {
    var ctx = TestCtx.init();
    defer ctx.deinit();
    const resp = ctx.handle("GET", "/api/v2/app/defaultSavePath", "");
    defer if (resp.owned_body) |body| std.testing.allocator.free(body);
    try std.testing.expectEqual(@as(u16, 200), resp.status);
    try std.testing.expectEqualStrings("text/plain", resp.content_type);
    try std.testing.expectEqualStrings("/tmp/test-downloads", resp.body);
}

test "RPC parser routes exact API endpoints with query strings" {
    var ctx = TestCtx.init();
    defer ctx.deinit();
    const resp = ctx.handle("GET", "/api/v2/app/defaultSavePath?rid=42", "");
    defer if (resp.owned_body) |body| std.testing.allocator.free(body);
    try std.testing.expectEqual(@as(u16, 200), resp.status);
    try std.testing.expectEqualStrings("text/plain", resp.content_type);
    try std.testing.expectEqualStrings("/tmp/test-downloads", resp.body);
}

test "login uses qBittorrent 5.3.2 success and failure statuses" {
    var ctx = TestCtx.init();
    defer ctx.deinit();
    ctx.handler.api_username = "admin&password=evil";
    ctx.handler.api_password = "real";

    const good = ctx.handle("POST", "/api/v2/auth/login", "username=admin%26password%3Devil&password=real");
    defer if (good.owned_extra_headers) |h| std.testing.allocator.free(h);
    try std.testing.expectEqual(@as(u16, 204), good.status);
    try std.testing.expectEqualStrings("", good.body);

    const bad = ctx.handle("POST", "/api/v2/auth/login", "username=admin&password=wrong");
    try std.testing.expectEqual(@as(u16, 401), bad.status);
    try std.testing.expectEqualStrings("Unauthorized", bad.body);
}

test "adding only an existing magnet returns qBittorrent conflict status and text" {
    var el = varuna.io.event_loop.EventLoop.initBare(std.testing.allocator, 0) catch |err| {
        if (err == error.SystemResources) return error.SkipZigTest;
        return err;
    };
    defer el.deinit();
    var ctx = TestCtx.init();
    defer ctx.deinit();
    ctx.sm.shared_event_loop = &el;
    try addStoppedMagnets(&ctx, 1);
    const hash = try std.fmt.allocPrint(std.testing.allocator, "{x:0>40}", .{1});
    defer std.testing.allocator.free(hash);
    var body_buf: [128]u8 = undefined;
    const body = try std.fmt.bufPrint(&body_buf, "urls=magnet%3A%3Fxt%3Durn%3Abtih%3A{s}", .{hash});
    const response = ctx.handle("POST", "/api/v2/torrents/add", body);
    defer if (response.owned_body) |b| std.testing.allocator.free(b);
    try std.testing.expectEqual(@as(u16, 409), response.status);
    try std.testing.expectEqualStrings("Conflict", response.body);
}

test "toggleSpeedLimitsMode returns 501 Not Implemented" {
    var ctx = TestCtx.init();
    defer ctx.deinit();
    const resp = ctx.handle("POST", "/api/v2/transfer/toggleSpeedLimitsMode", "");
    try std.testing.expectEqual(@as(u16, 501), resp.status);
    try std.testing.expect(std.mem.indexOf(u8, resp.body, "intentionally unsupported") != null);
}

test "banPeers does not call its empty answer JSON" {
    var ctx = TestCtx.init();
    defer ctx.deinit();
    // The session manager frees it.
    const bans = try std.testing.allocator.create(varuna.net.ban_list.BanList);
    bans.* = .init(std.testing.allocator);
    ctx.sm.ban_list = bans;
    const resp = ctx.handle("POST", "/api/v2/transfer/banPeers", "peers=10.0.0.9%3A6881");
    try std.testing.expectEqual(200, resp.status);
    try std.testing.expectEqualStrings("", resp.body);
    try std.testing.expectEqualStrings("text/plain", resp.content_type);
    try std.testing.expect(bans.isBanned(varuna.net.ban_list.BanList.parseIpPort("10.0.0.9:1").?));
}

test "transfer/downloadLimit returns 0 without event loop" {
    var ctx = TestCtx.init();
    defer ctx.deinit();
    const resp = ctx.handle("GET", "/api/v2/transfer/downloadLimit", "");
    defer if (resp.owned_body) |b| std.testing.allocator.free(b);
    try std.testing.expectEqual(@as(u16, 200), resp.status);
    try std.testing.expectEqualStrings("text/plain", resp.content_type);
    try std.testing.expectEqualStrings("0", resp.body);
}

test "transfer/uploadLimit returns 0 without event loop" {
    var ctx = TestCtx.init();
    defer ctx.deinit();
    const resp = ctx.handle("GET", "/api/v2/transfer/uploadLimit", "");
    defer if (resp.owned_body) |b| std.testing.allocator.free(b);
    try std.testing.expectEqual(@as(u16, 200), resp.status);
    try std.testing.expectEqualStrings("0", resp.body);
}

test "transfer/setDownloadLimit requires limit param" {
    var ctx = TestCtx.init();
    defer ctx.deinit();
    const resp = ctx.handle("POST", "/api/v2/transfer/setDownloadLimit", "");
    try std.testing.expectEqual(@as(u16, 400), resp.status);
}

test "transfer/setUploadLimit requires limit param" {
    var ctx = TestCtx.init();
    defer ctx.deinit();
    const resp = ctx.handle("POST", "/api/v2/transfer/setUploadLimit", "");
    try std.testing.expectEqual(@as(u16, 400), resp.status);
}

test "torrents/rename requires hash and name" {
    var ctx = TestCtx.init();
    defer ctx.deinit();
    const resp = ctx.handle("POST", "/api/v2/torrents/rename", "");
    try std.testing.expectEqual(@as(u16, 400), resp.status);
}

test "torrents/rename with unknown hash returns 404" {
    var ctx = TestCtx.init();
    defer ctx.deinit();
    const resp = ctx.handle("POST", "/api/v2/torrents/rename", "hash=0000000000000000000000000000000000000000&name=newname");
    defer if (resp.owned_body) |b| std.testing.allocator.free(b);
    try std.testing.expectEqual(@as(u16, 404), resp.status);
}

test "torrents/toggleSequentialDownload requires hashes" {
    var ctx = TestCtx.init();
    defer ctx.deinit();
    const resp = ctx.handle("POST", "/api/v2/torrents/toggleSequentialDownload", "");
    try std.testing.expectEqual(@as(u16, 400), resp.status);
}

test "torrents/setAutoManagement skips unknown hashes and requires enable" {
    var ctx = TestCtx.init();
    defer ctx.deinit();
    const resp = ctx.handle("POST", "/api/v2/torrents/setAutoManagement", "hashes=abc&enable=true");
    try std.testing.expectEqual(@as(u16, 200), resp.status);
    try std.testing.expectEqual(@as(u16, 400), ctx.handle("POST", "/api/v2/torrents/setAutoManagement", "hashes=all").status);
}

test "a GET cannot change torrents" {
    var ctx = TestCtx.init();
    defer ctx.deinit();
    for ([_][]const u8{ "delete", "stop", "pause", "add", "setLocation" }) |action| {
        var path_buf: [64]u8 = undefined;
        const path = try std.fmt.bufPrint(&path_buf, "/api/v2/torrents/{s}", .{action});
        try std.testing.expectEqual(@as(u16, 405), ctx.handle("GET", path, "").status);
    }
}

test "torrents/setForceStart requires hashes" {
    var ctx = TestCtx.init();
    defer ctx.deinit();
    const resp = ctx.handle("POST", "/api/v2/torrents/setForceStart", "");
    try std.testing.expectEqual(@as(u16, 400), resp.status);
}

test "torrents/pieceStates requires hash" {
    var ctx = TestCtx.init();
    defer ctx.deinit();
    const resp = ctx.handle("GET", "/api/v2/torrents/pieceStates", "");
    try std.testing.expectEqual(@as(u16, 400), resp.status);
}

test "torrents/pieceStates with unknown hash returns 404" {
    var ctx = TestCtx.init();
    defer ctx.deinit();
    const resp = ctx.handle("GET", "/api/v2/torrents/pieceStates?hash=0000000000000000000000000000000000000000", "");
    try std.testing.expectEqual(@as(u16, 404), resp.status);
}

test "torrents/pieceHashes requires hash" {
    var ctx = TestCtx.init();
    defer ctx.deinit();
    const resp = ctx.handle("GET", "/api/v2/torrents/pieceHashes", "");
    try std.testing.expectEqual(@as(u16, 400), resp.status);
}

test "torrents/pieceHashes with unknown hash returns 404" {
    var ctx = TestCtx.init();
    defer ctx.deinit();
    const resp = ctx.handle("GET", "/api/v2/torrents/pieceHashes?hash=0000000000000000000000000000000000000000", "");
    try std.testing.expectEqual(@as(u16, 404), resp.status);
}

test "torrents/pieceAvailability requires hash" {
    var ctx = TestCtx.init();
    defer ctx.deinit();
    const resp = ctx.handle("GET", "/api/v2/torrents/pieceAvailability", "");
    try std.testing.expectEqual(@as(u16, 400), resp.status);
}

test "torrents/pieceAvailability with unknown hash returns 404" {
    var ctx = TestCtx.init();
    defer ctx.deinit();
    const resp = ctx.handle("GET", "/api/v2/torrents/pieceAvailability?hash=0000000000000000000000000000000000000000", "");
    try std.testing.expectEqual(@as(u16, 404), resp.status);
}

test "torrents/renameFile returns 501 Not Implemented" {
    var ctx = TestCtx.init();
    defer ctx.deinit();
    const resp = ctx.handle("POST", "/api/v2/torrents/renameFile", "hash=abc&oldPath=a&newPath=b");
    try std.testing.expectEqual(@as(u16, 501), resp.status);
    try std.testing.expect(std.mem.indexOf(u8, resp.body, "hard links") != null);
}

test "torrents/renameFolder returns 501 Not Implemented" {
    var ctx = TestCtx.init();
    defer ctx.deinit();
    const resp = ctx.handle("POST", "/api/v2/torrents/renameFolder", "hash=abc&oldPath=a&newPath=b");
    try std.testing.expectEqual(@as(u16, 501), resp.status);
    try std.testing.expect(std.mem.indexOf(u8, resp.body, "hard links") != null);
}

test "torrents/export with unknown hash returns 404" {
    var ctx = TestCtx.init();
    defer ctx.deinit();
    const resp = ctx.handle("GET", "/api/v2/torrents/export?hash=0000000000000000000000000000000000000000", "");
    try std.testing.expectEqual(@as(u16, 404), resp.status);
}

test "torrents/addPeers requires hashes and peers" {
    var ctx = TestCtx.init();
    defer ctx.deinit();
    const resp = ctx.handle("POST", "/api/v2/torrents/addPeers", "");
    try std.testing.expectEqual(@as(u16, 400), resp.status);
}

test "torrents/addPeers requires peers param" {
    var ctx = TestCtx.init();
    defer ctx.deinit();
    const resp = ctx.handle("POST", "/api/v2/torrents/addPeers", "hashes=abc");
    try std.testing.expectEqual(@as(u16, 400), resp.status);
}

// ── SessionManager unit tests ──────────────────────────────────

test "parseIpPort parses valid IPv4:port" {
    const addr = SessionManager.parseIpPort("192.168.1.1:6881");
    try std.testing.expect(addr != null);
    try std.testing.expectEqual(@as(u16, 6881), addr.?.getPort());
}

test "parseIpPort returns null for garbage" {
    try std.testing.expect(SessionManager.parseIpPort("not-an-address") == null);
    try std.testing.expect(SessionManager.parseIpPort("") == null);
    try std.testing.expect(SessionManager.parseIpPort(":1234") == null);
}

// ── Async file-move endpoint tests ──────────────────────────────

test "varuna/torrents/move requires hashes" {
    var ctx = TestCtx.init();
    defer ctx.deinit();
    const resp = ctx.handle("POST", "/api/v2/varuna/torrents/move", "");
    defer if (resp.owned_body) |b| std.testing.allocator.free(b);
    try std.testing.expectEqual(@as(u16, 400), resp.status);
}

test "varuna/torrents/move requires location" {
    var ctx = TestCtx.init();
    defer ctx.deinit();
    const resp = ctx.handle("POST", "/api/v2/varuna/torrents/move", "hashes=0000000000000000000000000000000000000000");
    defer if (resp.owned_body) |b| std.testing.allocator.free(b);
    try std.testing.expectEqual(@as(u16, 400), resp.status);
}

test "varuna/torrents/move with unknown hash returns 404" {
    var ctx = TestCtx.init();
    defer ctx.deinit();
    const resp = ctx.handle("POST", "/api/v2/varuna/torrents/move", "hashes=0000000000000000000000000000000000000000&location=/tmp/foo");
    defer if (resp.owned_body) |b| std.testing.allocator.free(b);
    try std.testing.expectEqual(@as(u16, 404), resp.status);
}

test "varuna/torrents/move/<id> with unknown id returns 404" {
    var ctx = TestCtx.init();
    defer ctx.deinit();
    const resp = ctx.handle("GET", "/api/v2/varuna/torrents/move/9999", "");
    defer if (resp.owned_body) |b| std.testing.allocator.free(b);
    try std.testing.expectEqual(@as(u16, 404), resp.status);
}

test "varuna/torrents/move/<id>/cancel with unknown id returns 404" {
    var ctx = TestCtx.init();
    defer ctx.deinit();
    const resp = ctx.handle("POST", "/api/v2/varuna/torrents/move/9999/cancel", "");
    defer if (resp.owned_body) |b| std.testing.allocator.free(b);
    try std.testing.expectEqual(@as(u16, 404), resp.status);
}

test "varuna/torrents/move/<id>/commit with unknown id returns 404" {
    var ctx = TestCtx.init();
    defer ctx.deinit();
    const resp = ctx.handle("POST", "/api/v2/varuna/torrents/move/9999/commit", "");
    defer if (resp.owned_body) |b| std.testing.allocator.free(b);
    try std.testing.expectEqual(@as(u16, 404), resp.status);
}

test "varuna/torrents/move/<id> with bad id returns 400" {
    var ctx = TestCtx.init();
    defer ctx.deinit();
    const resp = ctx.handle("GET", "/api/v2/varuna/torrents/move/not-a-number", "");
    defer if (resp.owned_body) |b| std.testing.allocator.free(b);
    try std.testing.expectEqual(@as(u16, 400), resp.status);
}

test "varuna/torrents/move/<id> with wrong method returns 405" {
    var ctx = TestCtx.init();
    defer ctx.deinit();
    // PATCH is not in our supported method list for the move endpoint.
    const resp = ctx.handle("PATCH", "/api/v2/varuna/torrents/move/1", "");
    defer if (resp.owned_body) |b| std.testing.allocator.free(b);
    try std.testing.expectEqual(@as(u16, 405), resp.status);
}

test "varuna/torrents/move with PATCH returns 405" {
    var ctx = TestCtx.init();
    defer ctx.deinit();
    const resp = ctx.handle("PATCH", "/api/v2/varuna/torrents/move", "hashes=x&location=/tmp/y");
    defer if (resp.owned_body) |b| std.testing.allocator.free(b);
    try std.testing.expectEqual(@as(u16, 405), resp.status);
}

// ── Unauthorized request tests ──────────────────────────────────

test "only the session cookie we issued is accepted" {
    var ctx = TestCtx.init();
    defer ctx.deinit();
    var near_miss = ctx.sid;
    near_miss[31] ^= 1;
    const cases = [_]struct { cookie: ?[]const u8, status: u16 }{
        .{ .cookie = &ctx.sid, .status = 200 },
        .{ .cookie = null, .status = 403 },
        .{ .cookie = "", .status = 403 },
        .{ .cookie = "x", .status = 403 },
        .{ .cookie = &near_miss, .status = 403 },
        .{ .cookie = ctx.sid[0..31], .status = 403 },
    };
    for (cases) |case| {
        const resp = ctx.handler.handle(std.testing.allocator, .{
            .method = "GET",
            .path = "/api/v2/app/defaultSavePath",
            .body = "",
            .cookie_sid = case.cookie,
        });
        defer if (resp.owned_body) |body| std.testing.allocator.free(body);
        try std.testing.expectEqual(case.status, resp.status);
    }
    // Logging out ends the session.
    _ = ctx.handle("POST", "/api/v2/auth/logout", "");
    try std.testing.expectEqual(@as(u16, 403), ctx.handle("GET", "/api/v2/app/defaultSavePath", "").status);
}

fn addStoppedMagnets(ctx: *TestCtx, count: usize) !void {
    for (0..count) |i| {
        var buf: [160]u8 = undefined;
        const magnet = try std.fmt.bufPrint(&buf, "magnet:?xt=urn:btih:{x:0>40}&dn=a+name+of+usual+length+for+a+torrent-{d}", .{ i + 1, i });
        _ = try ctx.sm.addMagnet(magnet, "/data/torrents/of/some/category", .{ .stopped = true });
    }
}

/// Reads a reply that comes in parts, and checks that no part is long.
fn readParts(allocator: std.mem.Allocator, response: server_mod.Response) ![]u8 {
    const stream = response.stream orelse return error.TestExpectedParts;
    defer stream.deinit();
    var body: std.ArrayList(u8) = .empty;
    while (true) {
        const part = stream.out.written();
        try std.testing.expect(part.len < 2 * @TypeOf(stream.*).part_bytes);
        try body.appendSlice(allocator, part);
        if (stream.done) return body.items;
        stream.out.clearRetainingCapacity();
        try stream.next();
    }
}

test "a long list of torrents is made in parts" {
    var el = varuna.io.event_loop.EventLoop.initBare(std.testing.allocator, 0) catch |err| {
        if (err == error.SystemResources) return error.SkipZigTest;
        return err;
    };
    defer el.deinit();
    var ctx = TestCtx.init();
    defer ctx.deinit();
    defer ctx.handler.sync_state.deinit();
    ctx.sm.shared_event_loop = &el;
    const count = 1_500;
    try addStoppedMagnets(&ctx, count);

    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    {
        const body = try readParts(a, ctx.handle("GET", "/api/v2/torrents/info?sort=hash&reverse=true", ""));
        const rows = try std.json.parseFromSliceLeaky([]const struct { hash: []const u8 }, a, body, .{ .ignore_unknown_fields = true });
        try std.testing.expectEqual(count, rows.len);
        for (rows, 0..) |row, i| try std.testing.expectEqual(count - i, try std.fmt.parseInt(u160, row.hash, 16));
    }
    {
        const body = try readParts(a, ctx.handle("GET", "/api/v2/sync/maindata", ""));
        const data = try std.json.parseFromSliceLeaky(struct { rid: u64, torrents: std.json.ArrayHashMap(std.json.Value) }, a, body, .{ .ignore_unknown_fields = true });
        try std.testing.expectEqual(1, data.rid);
        try std.testing.expectEqual(count, data.torrents.map.count());
    }
    {
        const body = try readParts(a, ctx.handle("GET", "/api/v2/transfer/info", ""));
        try std.testing.expect(std.mem.find(u8, body, "\"connection_status\":\"disconnected\"") != null);
    }
}

test "a torrent that goes while a list is made does not spoil the list" {
    var el = varuna.io.event_loop.EventLoop.initBare(std.testing.allocator, 0) catch |err| {
        if (err == error.SystemResources) return error.SkipZigTest;
        return err;
    };
    defer el.deinit();
    var ctx = TestCtx.init();
    defer ctx.deinit();
    defer ctx.handler.sync_state.deinit();
    ctx.sm.shared_event_loop = &el;
    const count = 600;
    try addStoppedMagnets(&ctx, count);

    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{ "/api/v2/torrents/info?sort=hash", "/api/v2/sync/maindata" }) |path| {
        const response = ctx.handle("GET", path, "");
        // Only the first 512 were looked at so far.
        const last = try std.fmt.allocPrint(a, "{x:0>40}", .{count});
        if (ctx.sm.hasTorrent(last)) try ctx.sm.removeTorrent(last);
        const body = try readParts(a, response);
        _ = try std.json.parseFromSliceLeaky(std.json.Value, a, body, .{});
        try std.testing.expect(std.mem.find(u8, body, last) == null);
    }
}

test "torrents/add takes skip_checking for torrent files, and ignores it for magnet links" {
    var el = varuna.io.event_loop.EventLoop.initBare(std.testing.allocator, 0) catch |err| {
        if (err == error.SystemResources) return error.SkipZigTest;
        return err;
    };
    defer el.deinit();
    var ctx = TestCtx.init();
    defer ctx.deinit();
    ctx.sm.shared_event_loop = &el;

    for ([_]struct { field: []const u8, skips: bool }{
        .{ .field = "", .skips = false },
        .{ .field = "--b\r\nContent-Disposition: form-data; name=\"skip_checking\"\r\n\r\nfalse\r\n", .skips = false },
        .{ .field = "--b\r\nContent-Disposition: form-data; name=\"skip_checking\"\r\n\r\ntrue\r\n", .skips = true },
    }) |case| {
        const body = try std.mem.concat(std.testing.allocator, u8, &.{
            "--b\r\nContent-Disposition: form-data; name=\"torrents\"; filename=\"a.torrent\"\r\n\r\n",
            "d4:infod6:lengthi4e4:name2:aa12:piece lengthi4e6:pieces20:xxxxxxxxxxxxxxxxxxxxee\r\n",
            "--b\r\nContent-Disposition: form-data; name=\"urls\"\r\n\r\nmagnet:?xt=urn:btih:c1c2c3c4c5c6c7c8c9cacbcccdcecfd0d1d2d3d4\r\n",
            case.field,
            "--b\r\nContent-Disposition: form-data; name=\"stopped\"\r\n\r\ntrue\r\n--b--\r\n",
        });
        defer std.testing.allocator.free(body);
        const response = ctx.handler.handle(std.testing.allocator, .{
            .method = "POST",
            .path = "/api/v2/torrents/add",
            .content_type = "multipart/form-data; boundary=b",
            .body = body,
            .cookie_sid = &ctx.sid,
        });
        defer if (response.owned_body) |b| std.testing.allocator.free(b);
        try std.testing.expectEqual(200, response.status);
        try std.testing.expectEqual(2, ctx.sm.sessions.count());
        var iter = ctx.sm.sessions.valueIterator();
        while (iter.next()) |session| {
            try std.testing.expectEqual(case.skips and !session.*.is_magnet, session.*.unchecked != null);
        }
        const hashes = try ctx.sm.listTorrents(std.testing.allocator);
        defer std.testing.allocator.free(hashes);
        for (hashes) |*hash| try ctx.sm.removeTorrent(hash);
    }
}

test "torrents/add keeps an incomplete download path per torrent" {
    var el = varuna.io.event_loop.EventLoop.initBare(std.testing.allocator, 0) catch |err| {
        if (err == error.SystemResources) return error.SkipZigTest;
        return err;
    };
    defer el.deinit();
    var ctx = TestCtx.init();
    defer ctx.deinit();
    ctx.sm.shared_event_loop = &el;
    ctx.sm.temp_path = "/incoming";
    ctx.sm.temp_path_enabled = true;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    for ([_]struct { form: []const u8, path: []const u8 }{
        .{ .form = "", .path = "/incoming" },
        .{ .form = "&downloadPath=%2Foverridden", .path = "/overridden" },
        .{ .form = "&useDownloadPath=false&downloadPath=%2Foverridden", .path = "" },
    }, 1..) |case, i| {
        const hash = try std.fmt.allocPrint(a, "{x:0>40}", .{i});
        const request = try std.fmt.allocPrint(a, "urls=magnet%3A%3Fxt%3Durn%3Abtih%3A{s}&stopped=true{s}", .{ hash, case.form });
        const added = ctx.handle("POST", "/api/v2/torrents/add", request);
        defer if (added.owned_body) |b| std.testing.allocator.free(b);
        try std.testing.expectEqual(200, added.status);

        const path = try std.fmt.allocPrint(a, "/api/v2/torrents/properties?hash={s}", .{hash});
        const props = ctx.handle("GET", path, "");
        defer if (props.owned_body) |b| std.testing.allocator.free(b);
        try std.testing.expectEqual(200, props.status);
        const json = try std.json.parseFromSliceLeaky(std.json.Value, a, props.body, .{});
        try std.testing.expectEqualStrings(case.path, json.object.get("download_path").?.string);
        try std.testing.expectEqualStrings("/tmp/test-downloads", json.object.get("save_path").?.string);
    }
}

test "many torrents in one request are added a few at a time" {
    var el = varuna.io.event_loop.EventLoop.initBare(std.testing.allocator, 0) catch |err| {
        if (err == error.SystemResources) return error.SkipZigTest;
        return err;
    };
    defer el.deinit();
    var ctx = TestCtx.init();
    defer ctx.deinit();
    ctx.sm.shared_event_loop = &el;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const count = 30;
    for ([_]struct { links: usize = 0, damaged: ?usize = null, status: u16, added: usize }{
        .{ .links = 25, .damaged = 20, .status = 415, .added = 25 + 20 },
        // The links and the first 20 files are there already.
        .{ .links = 25, .status = 200, .added = 25 + count },
        .{ .damaged = 0, .status = 415, .added = 25 + count },
    }) |case| {
        var body: std.ArrayList(u8) = .empty;
        try body.appendSlice(a, "--b\r\nContent-Disposition: form-data; name=\"urls\"\r\n\r\n");
        for (0..case.links) |i| try body.print(a, "magnet:?xt=urn:btih:{x:0>40}\n", .{i + 1});
        try body.appendSlice(a, "\r\n");
        for (0..count) |i| {
            const torrent = if (i == case.damaged) "junk" else try std.fmt.allocPrint(a, "d4:infod6:lengthi4e4:name2:{d:0>2}12:piece lengthi4e6:pieces20:xxxxxxxxxxxxxxxxxxxxee", .{i});
            try body.print(a, "--b\r\nContent-Disposition: form-data; name=\"torrents\"; filename=\"a.torrent\"\r\n\r\n{s}\r\n", .{torrent});
        }
        try body.appendSlice(a, "--b\r\nContent-Disposition: form-data; name=\"stopped\"\r\n\r\ntrue\r\n--b--\r\n");
        const response = ctx.handler.handle(a, .{
            .method = "POST",
            .path = "/api/v2/torrents/add",
            .content_type = "multipart/form-data; boundary=b",
            .body = body.items,
            .cookie_sid = &ctx.sid,
        });
        // The walk must not use the request any more.
        @memset(body.items, 'x');
        defer if (response.owned_body) |b| a.free(b);
        // Every torrent is handled before the status is known, so the reply is
        // one body even for more than one batch.
        try std.testing.expect(response.stream == null);
        try std.testing.expectEqual(case.status, response.status);
        try std.testing.expectEqual(case.added, ctx.sm.sessions.count());
        if (case.status == 415) {
            try std.testing.expectEqualStrings("application/json", response.content_type);
        } else {
            const summary = try std.json.parseFromSliceLeaky(struct {
                success_count: usize,
                failure_count: usize,
                pending_count: usize,
            }, a, response.body, .{ .ignore_unknown_fields = true });
            try std.testing.expectEqual(10, summary.success_count);
            try std.testing.expectEqual(45, summary.failure_count);
            try std.testing.expectEqual(0, summary.pending_count);
        }
    }
}

test "transfer/info and sync/maindata report passive connection status" {
    var el = varuna.io.event_loop.EventLoop.initBare(std.testing.allocator, 0) catch |err| {
        if (err == error.SystemResources) return error.SkipZigTest;
        return err;
    };
    defer el.deinit();
    var ctx = TestCtx.init();
    defer ctx.deinit();
    ctx.sm.shared_event_loop = &el;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const readStatus = struct {
        fn transfer(ctx_ptr: *TestCtx, alloc: std.mem.Allocator) ![]const u8 {
            const resp = ctx_ptr.handle("GET", "/api/v2/transfer/info", "");
            defer if (resp.owned_body) |b| std.testing.allocator.free(b);
            const parsed = try std.json.parseFromSliceLeaky(struct { connection_status: []const u8 }, alloc, resp.body, .{ .ignore_unknown_fields = true });
            return alloc.dupe(u8, parsed.connection_status);
        }
        fn sync(ctx_ptr: *TestCtx, alloc: std.mem.Allocator, rid: u64) !struct { []const u8, u64 } {
            const path = try std.fmt.allocPrint(alloc, "/api/v2/sync/maindata?rid={d}", .{rid});
            const resp = ctx_ptr.handle("GET", path, "");
            defer if (resp.owned_body) |b| std.testing.allocator.free(b);
            const parsed = try std.json.parseFromSliceLeaky(struct {
                rid: u64,
                server_state: struct { connection_status: []const u8 },
            }, alloc, resp.body, .{ .ignore_unknown_fields = true });
            return .{ try alloc.dupe(u8, parsed.server_state.connection_status), parsed.rid };
        }
    };

    try std.testing.expectEqualStrings("disconnected", try readStatus.transfer(&ctx, a));
    const idle = try readStatus.sync(&ctx, a, 0);
    try std.testing.expectEqualStrings("disconnected", idle[0]);

    el.peer_count = 2;
    try std.testing.expectEqualStrings("firewalled", try readStatus.transfer(&ctx, a));
    const firewalled = try readStatus.sync(&ctx, a, idle[1]);
    try std.testing.expectEqualStrings("firewalled", firewalled[0]);

    const public = try @import("net_compat").Address.parseIp4("1.1.1.1", 6881);
    el.noteInboundHandshake(&public);
    try std.testing.expectEqualStrings("connected", try readStatus.transfer(&ctx, a));
    const connected = try readStatus.sync(&ctx, a, firewalled[1]);
    try std.testing.expectEqualStrings("connected", connected[0]);

    el.source.trouble = error.BindAddressUnavailable;
    try std.testing.expectEqualStrings("disconnected", try readStatus.transfer(&ctx, a));
    const trouble = try readStatus.sync(&ctx, a, connected[1]);
    try std.testing.expectEqualStrings("disconnected", trouble[0]);
}

test "torrents/add applies forced only when the torrent starts" {
    var el = varuna.io.event_loop.EventLoop.initBare(std.testing.allocator, 0) catch |err| {
        if (err == error.SystemResources) return error.SkipZigTest;
        return err;
    };
    defer el.deinit();
    var ctx = TestCtx.init();
    defer ctx.deinit();
    ctx.sm.shared_event_loop = &el;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    for ([_]struct { forced: bool, stopped: bool, expected: bool }{
        .{ .forced = true, .stopped = false, .expected = true },
        .{ .forced = false, .stopped = false, .expected = false },
        .{ .forced = true, .stopped = true, .expected = false },
    }, 1..) |case, index| {
        const hash = try std.fmt.allocPrint(a, "{x:0>40}", .{index});
        const body = try std.fmt.allocPrint(a, "urls=magnet%3A%3Fxt%3Durn%3Abtih%3A{s}&forced={}&stopped={}", .{
            hash,
            case.forced,
            case.stopped,
        });
        const resp = ctx.handle("POST", "/api/v2/torrents/add", body);
        defer if (resp.owned_body) |b| std.testing.allocator.free(b);
        try std.testing.expectEqual(@as(u16, 200), resp.status);
        var key: [40]u8 = undefined;
        @memcpy(&key, hash);
        const saved = ctx.sm.sessions.get(&key) orelse return error.MissingTorrent;
        try std.testing.expectEqual(case.expected, saved.force_start);
    }
}

test "torrents/add parses stopCondition and drops it when added stopped" {
    var el = varuna.io.event_loop.EventLoop.initBare(std.testing.allocator, 0) catch |err| {
        if (err == error.SystemResources) return error.SkipZigTest;
        return err;
    };
    defer el.deinit();
    var ctx = TestCtx.init();
    defer ctx.deinit();
    ctx.sm.shared_event_loop = &el;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const StopCondition = varuna.daemon.torrent_session.StopCondition;

    for ([_]struct { text: []const u8, stopped: bool, expected: StopCondition }{
        .{ .text = "MetadataReceived", .stopped = false, .expected = .metadata_received },
        .{ .text = "FilesChecked", .stopped = false, .expected = .files_checked },
        .{ .text = "None", .stopped = false, .expected = .none },
        .{ .text = "Bogus", .stopped = false, .expected = .none },
        .{ .text = "fileschecked", .stopped = false, .expected = .none },
        .{ .text = "FilesChecked", .stopped = true, .expected = .none },
    }, 1..) |case, index| {
        const hash = try std.fmt.allocPrint(a, "{x:0>40}", .{index});
        const body = try std.fmt.allocPrint(a, "urls=magnet%3A%3Fxt%3Durn%3Abtih%3A{s}&stopCondition={s}&stopped={}", .{
            hash,
            case.text,
            case.stopped,
        });
        const resp = ctx.handle("POST", "/api/v2/torrents/add", body);
        defer if (resp.owned_body) |b| std.testing.allocator.free(b);
        try std.testing.expectEqual(@as(u16, 200), resp.status);
        var key: [40]u8 = undefined;
        @memcpy(&key, hash);
        const session = ctx.sm.sessions.get(&key) orelse return error.MissingTorrent;
        try std.testing.expectEqual(case.expected, session.stop_condition);
    }

    // A torrent file already has its metadata, so MetadataReceived stops it at once.
    const multipart =
        "--b\r\nContent-Disposition: form-data; name=\"torrents\"; filename=\"a.torrent\"\r\n\r\n" ++
        "d4:infod6:lengthi4e4:name2:aa12:piece lengthi4e6:pieces20:xxxxxxxxxxxxxxxxxxxxee\r\n" ++
        "--b\r\nContent-Disposition: form-data; name=\"stopCondition\"\r\n\r\nMetadataReceived\r\n--b--\r\n";
    const response = ctx.handler.handle(std.testing.allocator, .{
        .method = "POST",
        .path = "/api/v2/torrents/add",
        .content_type = "multipart/form-data; boundary=b",
        .body = multipart,
        .cookie_sid = &ctx.sid,
    });
    defer if (response.owned_body) |b| std.testing.allocator.free(b);
    try std.testing.expectEqual(@as(u16, 200), response.status);
    var iter = ctx.sm.sessions.valueIterator();
    while (iter.next()) |session| {
        if (session.*.is_magnet) continue;
        try std.testing.expectEqual(State.paused, session.*.state);
        try std.testing.expectEqual(StopCondition.none, session.*.stop_condition);
        try std.testing.expect(session.*.stopped_by_user);
    }
}

test "torrents/add rejects cookies that could break the header line" {
    var ctx = TestCtx.init();
    defer ctx.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const too_long = @as([513]u8, @splat('x'));
    for ([_][]const u8{
        "cookie=uid%3D42%0D%0AX-Injected%3A+yes&urls=http%3A%2F%2F127.0.0.1%3A1%2Fa.torrent",
        "cookie=bad%0Aheader&urls=http%3A%2F%2F127.0.0.1%3A1%2Fa.torrent",
        "cookie=bad%00value&urls=http%3A%2F%2F127.0.0.1%3A1%2Fa.torrent",
        try std.fmt.allocPrint(a, "cookie={s}&urls=http%3A%2F%2F127.0.0.1%3A1%2Fa.torrent", .{too_long}),
    }) |body| {
        const resp = ctx.handle("POST", "/api/v2/torrents/add", body);
        defer if (resp.owned_body) |b| std.testing.allocator.free(b);
        try std.testing.expectEqual(@as(u16, 400), resp.status);
        try std.testing.expect(std.mem.indexOf(u8, resp.body, "InvalidCookie") != null);
    }
}

test "a torrent that cannot be loaded refuses changes, but not those of all torrents" {
    var el = varuna.io.event_loop.EventLoop.initBare(std.testing.allocator, 0) catch |err| {
        if (err == error.SystemResources) return error.SkipZigTest;
        return err;
    };
    defer el.deinit();
    var ctx = TestCtx.init();
    defer ctx.deinit();
    ctx.sm.shared_event_loop = &el;
    try addStoppedMagnets(&ctx, 2);
    var bad: [40]u8 = @splat('0');
    bad[39] = '1';
    ctx.sm.sessions.get(&bad).?.is_unloadable = true;
    for ([_][]const u8{ "start", "stop", "recheck", "toggleSequentialDownload" }) |action| {
        errdefer printReport("{s}\n", .{action});
        var path: [64]u8 = undefined;
        const url = try std.fmt.bufPrint(&path, "/api/v2/torrents/{s}", .{action});
        try std.testing.expectEqual(200, ctx.handle("POST", url, "hashes=all").status);
        const response = ctx.handle("POST", url, "hashes=" ++ @as([39]u8, @splat('0')) ++ "1");
        defer if (response.owned_body) |body| std.testing.allocator.free(body);
        try std.testing.expectEqual(409, response.status);
        try std.testing.expectEqualStrings("{\"error\":\"TorrentUnloadable\"}", response.body);
    }
}

test "bulk queue removal compacts once, skips unknown torrents and reports a busy one" {
    var el = varuna.io.event_loop.EventLoop.initBare(std.testing.allocator, 0) catch |err| {
        if (err == error.SystemResources) return error.SkipZigTest;
        return err;
    };
    defer el.deinit();
    var ctx = TestCtx.init();
    defer ctx.deinit();
    ctx.sm.shared_event_loop = &el;
    try addStoppedMagnets(&ctx, 5);
    const queue = &ctx.sm.queue_manager;
    const reorders = queue.reorders;
    const keep_first = queue.queue.items[0];
    const remove_one = queue.queue.items[1];
    const busy = queue.queue.items[2];
    const keep_last = queue.queue.items[3];
    const remove_two = queue.queue.items[4];
    const unknown: [40]u8 = @splat('f');
    try ctx.sm.relocating_torrents.put(busy, {});
    const body = try std.fmt.allocPrint(std.testing.allocator, "hashes={s}|{s}|{s}|{s}|{s}&deleteFiles=false", .{
        remove_one, busy, remove_one, unknown, remove_two,
    });
    defer std.testing.allocator.free(body);
    const response = ctx.handle("POST", "/api/v2/torrents/delete", body);
    defer if (response.owned_body) |mem| std.testing.allocator.free(mem);
    try std.testing.expectEqual(409, response.status);
    try std.testing.expectEqualStrings("{\"error\":\"TorrentBusy\"}", response.body);
    try std.testing.expectEqual(reorders + 1, queue.reorders);
    try std.testing.expectEqualSlices([40]u8, &.{ keep_first, busy, keep_last }, queue.queue.items);
    try std.testing.expectEqual(3, ctx.sm.sessions.count());

    _ = ctx.sm.relocating_torrents.remove(busy);
    try std.testing.expectEqual(200, ctx.handle("POST", "/api/v2/torrents/delete", "hashes=all&deleteFiles=false").status);
    try std.testing.expectEqual(reorders + 2, queue.reorders);
    try std.testing.expectEqual(0, queue.queue.items.len);
    try std.testing.expectEqual(0, ctx.sm.sessions.count());
}

test "bulk queue priority requests move each named torrent in request order" {
    var el = varuna.io.event_loop.EventLoop.initBare(std.testing.allocator, 0) catch |err| {
        if (err == error.SystemResources) return error.SkipZigTest;
        return err;
    };
    defer el.deinit();
    var ctx = TestCtx.init();
    defer ctx.deinit();
    ctx.sm.shared_event_loop = &el;
    try addStoppedMagnets(&ctx, 5);
    const queue = &ctx.sm.queue_manager;
    queue.config.enabled = true;
    var original: [5][40]u8 = undefined;
    @memcpy(&original, queue.queue.items);
    const selection = try std.fmt.allocPrint(std.testing.allocator, "hashes={s}|{s}|{s}|{s}", .{ original[1], original[3], original[1], original[2] });
    defer std.testing.allocator.free(selection);
    const reorders = queue.reorders;
    try std.testing.expectEqual(200, ctx.handle("POST", "/api/v2/torrents/topPrio", selection).status);
    try std.testing.expectEqual(reorders + 1, queue.reorders);
    try std.testing.expectEqualSlices([40]u8, &.{ original[2], original[1], original[3], original[0], original[4] }, queue.queue.items);
    try std.testing.expectEqual(200, ctx.handle("POST", "/api/v2/torrents/bottomPrio", selection).status);
    try std.testing.expectEqual(reorders + 2, queue.reorders);
    try std.testing.expectEqualSlices([40]u8, &.{ original[0], original[4], original[3], original[1], original[2] }, queue.queue.items);
    try std.testing.expectEqual(@as(?u32, 4), queue.getPosition(original[1]));
}

test "turning the queue off lets go of what waits in it" {
    var el = varuna.io.event_loop.EventLoop.initBare(std.testing.allocator, 0) catch |err| {
        if (err == error.SystemResources) return error.SkipZigTest;
        return err;
    };
    defer el.deinit();
    var ctx = TestCtx.init();
    defer ctx.deinit();
    ctx.sm.shared_event_loop = &el;
    for ([_]bool{ true, false }) |enabled| {
        const body = if (enabled) "json={\"queueing_enabled\":true}" else "json={\"queueing_enabled\":false}";
        try std.testing.expectEqual(200, ctx.handle("POST", "/api/v2/app/setPreferences", body).status);
        try std.testing.expectEqual(enabled, ctx.sm.queue_manager.config.enabled);
        try std.testing.expectEqual(!enabled, ctx.sm.starts_waiting);
    }
}

test "preferences report live values and default path replies own their bytes" {
    const allocator = std.testing.allocator;
    var el = varuna.io.event_loop.EventLoop.initBare(allocator, 0) catch |err| {
        if (err == error.SystemResources) return error.SkipZigTest;
        return err;
    };
    defer el.deinit();
    var engine = varuna.dht.DhtEngine.init(allocator, &el.random, varuna.dht.node_id.generateRandom(&el.random));
    defer engine.deinit();
    el.dht_engine = &engine;
    defer el.dht_engine = null;
    el.source = try varuna.io.bound_socket.Source.init("wg0", "2001:db8::1");
    el.transport_disposition = .{ .outgoing_tcp = true, .incoming_tcp = false, .incoming_utp = false, .outgoing_utp = false };
    el.max_peers_per_torrent = 123;
    var ctx = TestCtx.init();
    defer ctx.deinit();
    ctx.sm.shared_event_loop = &el;
    ctx.sm.port = 4567;
    ctx.handler.sync_state.free_space.expires = std.math.maxInt(i64);

    const updated = ctx.handle("POST", "/api/v2/app/setPreferences", "save_path=%2Fmnt%2Fnew&temp_path=%2Fmnt%2Fincomplete&temp_path_enabled=true&max_connec=17&encryption=1&dht=false");
    defer if (updated.owned_body) |body| allocator.free(body);
    try std.testing.expectEqual(200, updated.status);
    try std.testing.expectEqual(0, ctx.handler.sync_state.free_space.expires);
    try std.testing.expectEqual(17, el.max_connections);
    el.peer_count = 17;
    try std.testing.expect(!el.hasRoomForConnection());
    el.peer_count = 0;
    try std.testing.expectEqual(.forced, el.encryption_mode);
    try std.testing.expect(!engine.enabled);

    // This response may be sent after the default is changed again.
    const old_path = ctx.handle("GET", "/api/v2/app/defaultSavePath", "");
    defer if (old_path.owned_body) |body| allocator.free(body);
    try std.testing.expect(old_path.owned_body != null);

    const next_update = ctx.handle("POST", "/api/v2/app/setPreferences", "{\"save_path\":\"/mnt/newer\",\"max_connec\":-1,\"encryption\":2}");
    defer if (next_update.owned_body) |body| allocator.free(body);
    try std.testing.expectEqual(200, next_update.status);
    try std.testing.expectEqualStrings("/mnt/new", old_path.body);
    try std.testing.expectEqual(std.math.maxInt(u32), el.max_connections);
    try std.testing.expectEqual(.disabled, el.encryption_mode);

    el.transport_disposition = .utp_only;
    const response = ctx.handle("GET", "/api/v2/app/preferences", "");
    defer if (response.owned_body) |body| allocator.free(body);
    try std.testing.expectEqual(200, response.status);
    const fields = try std.json.parseFromSlice(std.json.Value, allocator, response.body, .{});
    defer fields.deinit();
    const object = fields.value.object;
    try std.testing.expectEqualStrings("/mnt/newer", object.get("save_path").?.string);
    try std.testing.expectEqualStrings("/mnt/incomplete", object.get("temp_path").?.string);
    try std.testing.expect(object.get("temp_path_enabled").?.bool);
    try std.testing.expectEqual(4567, object.get("listen_port").?.integer);
    try std.testing.expectEqual(-1, object.get("max_connec").?.integer);
    try std.testing.expectEqual(123, object.get("max_connec_per_torrent").?.integer);
    try std.testing.expectEqual(2, object.get("encryption").?.integer);
    try std.testing.expectEqual(2, object.get("bittorrent_protocol").?.integer);
    try std.testing.expectEqual(varuna.io.event_loop.tcp_listen_backlog, object.get("socket_backlog_size").?.integer);
    try std.testing.expect(!object.get("dht").?.bool);
    try std.testing.expectEqualStrings("wg0", object.get("current_network_interface").?.string);
    try std.testing.expectEqualStrings("2001:db8::1", object.get("current_interface_address").?.string);
}

test "invalid preferences do not apply any of the request" {
    const allocator = std.testing.allocator;
    var el = varuna.io.event_loop.EventLoop.initBare(allocator, 0) catch |err| {
        if (err == error.SystemResources) return error.SkipZigTest;
        return err;
    };
    defer el.deinit();
    var ctx = TestCtx.init();
    defer ctx.deinit();
    ctx.sm.shared_event_loop = &el;
    const deferred_update = ctx.handler.handle(allocator, .{
        .method = "POST",
        .path = "/api/v2/app/setPreferences",
        .body = "dl_limit=100",
        .cookie_sid = &ctx.sid,
        .in_io_callback = true,
    });
    try std.testing.expect(deferred_update.outside_io);
    try std.testing.expectEqual(0, el.getGlobalDlLimit());
    const path_segments: [(std.Io.Dir.max_path_bytes + 1) / 2][2]u8 = @splat("/x".*);
    const long_path: [path_segments.len * 2]u8 = @bitCast(path_segments);
    for ([_][]const u8{
        "dl_limit=100&save_path=relative",
        "dl_limit=100&temp_path=%2Fmnt%2Fbad%00path",
        "dl_limit=100&save_path=/" ++ @as([std.Io.Dir.max_name_bytes + 1]u8, @splat('x')),
        "dl_limit=100&temp_path=" ++ long_path,
        "dl_limit=100&temp_path_enabled=true",
        "dl_limit=100&encryption=3",
        "dl_limit=100&max_connec=4294967296",
        "dl_limit=100&listen_port=0",
    }) |body| {
        const response = ctx.handle("POST", "/api/v2/app/setPreferences", body);
        defer if (response.owned_body) |owned| allocator.free(owned);
        try std.testing.expectEqual(400, response.status);
        try std.testing.expectEqual(0, el.getGlobalDlLimit());
    }
    const response = ctx.handle("POST", "/api/v2/app/setPreferences", "dl_limit=100&dht=true");
    defer if (response.owned_body) |owned| allocator.free(owned);
    try std.testing.expectEqual(409, response.status);
    try std.testing.expectEqual(0, el.getGlobalDlLimit());
}

test "a request without a session is refused before its body is parsed" {
    var ctx = TestCtx.init();
    defer ctx.deinit();
    const cases = [_]struct { cookie: ?[]const u8, status: u16 }{
        .{ .cookie = &ctx.sid, .status = 400 },
        .{ .cookie = null, .status = 403 },
        .{ .cookie = "00000000000000000000000000000000", .status = 403 },
    };
    for (cases) |case| {
        const resp = ctx.handler.handle(std.testing.allocator, .{
            .method = "POST",
            .path = "/api/v2/torrents/add",
            .content_type = "multipart/form-data",
            .body = "no boundary",
            .cookie_sid = case.cookie,
        });
        try std.testing.expectEqual(case.status, resp.status);
    }
}

test "structured logging recovers the only output on an idle daemon and reports both transitions" {
    const testing = std.testing;
    const a = testing.allocator;
    const SimIO = varuna.io.sim_io.SimIO;
    const Output = varuna.io.LogOutput;
    var out = try Output.init(a, .logfmt, false, false, .native);
    defer out.deinit(a);
    var el = try varuna.io.event_loop.EventLoopOf(SimIO).initBareWithIO(a, try SimIO.init(a, .{}), 0);
    defer el.deinit();
    el.clock = .{ .sim = 0 };
    try out.openJournal(&el.io, "/private-journal");
    el.log_output = &out;
    var manager = varuna.daemon.session_manager.SessionManagerOf(SimIO).init(a);
    defer manager.deinit();
    manager.shared_event_loop = &el;
    var loop: varuna.daemon.main_loop.MainLoopOf(SimIO) = .{ .event_loop = &el, .session_manager = &manager };
    var handler: handlers_mod.ApiHandlerOf(SimIO) = .{
        .session_manager = &manager,
        .sync_state = .{ .allocator = a },
        .peer_sync_state = .{ .allocator = a },
    };
    const sid = handler.session_store.createSession(&el.random);
    const sink = out.sink();
    try el.io.setFdFault(out.journal_fd.?, .{ .write = error.Timeout });
    sink.send(sink.context, .warn, .{ .datagram = "MESSAGE=private-record\n" });
    for (0..2) |stage| {
        if (stage == 1) el.clock.advanceSecs(1);
        for (0..8) |_| loop.tick();
        const response = handler.handle(a, .{ .method = "GET", .path = "/api/v2/varuna/log/stats", .cookie_sid = &sid, .body = "" });
        defer if (response.owned_body) |body| a.free(body);
        try testing.expectEqual(200, response.status);
        try testing.expect(std.mem.indexOf(u8, response.body, "private-") == null);
        const parsed = try std.json.parseFromSlice(Output.Stats, a, response.body, .{});
        defer parsed.deinit();
        const journal = parsed.value.journal.?;
        try testing.expectEqual(stage, journal.recoveries);
        try testing.expectEqual(stage, journal.retry_attempts);
        try testing.expectEqual(stage, journal.records_written);
        try testing.expectEqual(0, journal.dropped);
        try testing.expectEqual(stage + 1, el.status_log.next_id);
        if (stage == 0) {
            try testing.expectEqual(.retrying, journal.state);
            try testing.expectEqual(1000, journal.retry_delay_ms);
            try testing.expectEqual(.critical, el.status_log.get(0).level);
        } else {
            try testing.expectEqual(.healthy, journal.state);
            try testing.expectEqual(0, journal.retry_delay_ms);
            try testing.expectEqual(.info, el.status_log.get(1).level);
        }
    }
}

test "structured logging statistics require a session and polling preserves loss counts" {
    const testing = std.testing;
    const a = testing.allocator;
    const SimIO = varuna.io.sim_io.SimIO;
    const Output = varuna.io.LogOutput;
    var out = try Output.init(a, .logfmt, false, true, .off);
    defer out.deinit(a);
    var el = try varuna.io.event_loop.EventLoopOf(SimIO).initBareWithIO(a, try SimIO.init(a, .{}), 0);
    defer el.deinit();
    var manager = varuna.daemon.session_manager.SessionManagerOf(SimIO).init(a);
    defer manager.deinit();
    manager.shared_event_loop = &el;
    var handler: handlers_mod.ApiHandlerOf(SimIO) = .{
        .session_manager = &manager,
        .sync_state = .{ .allocator = a },
        .peer_sync_state = .{ .allocator = a },
    };
    const path = "/api/v2/varuna/log/stats";
    var request = server_mod.Request{ .method = "GET", .path = path, .body = "" };
    try testing.expectEqual(403, handler.handle(a, request).status);
    const sid = handler.session_store.createSession(&el.random);
    request.cookie_sid = &sid;
    try testing.expectEqual(503, handler.handle(a, request).status);
    try el.io.setFileBytes(2, "");
    try out.open(&el.io, "/private-events.log");
    el.log_output = &out;
    request.method = "POST";
    try testing.expectEqual(405, handler.handle(a, request).status);
    request.method = "GET";
    const sink = out.sink();
    for (0..100) |_| sink.send(sink.context, .debug, .{ .line = "msg=private-message\n" });
    sink.send(sink.context, .warn, .{ .line = "msg=warning\n" });
    for (0..2) |_| {
        const response = handler.handle(a, request);
        defer if (response.owned_body) |body| a.free(body);
        try testing.expectEqual(200, response.status);
        try testing.expectEqualStrings("application/json", response.content_type);
        try testing.expect(std.mem.indexOf(u8, response.body, "private-") == null);
        const parsed = try std.json.parseFromSlice(Output.Stats, a, response.body, .{});
        defer parsed.deinit();
        const snapshot = parsed.value;
        try testing.expect(snapshot.console == null);
        try testing.expectEqual(128, snapshot.queue_capacity);
        try testing.expectEqual(96, snapshot.admission_limits.debug);
        try testing.expectEqual(100, snapshot.offered_by_level.debug);
        const file = snapshot.file.?;
        try testing.expectEqual(.healthy, file.state);
        try testing.expectEqual(97, file.queue_depth);
        try testing.expectEqual(97, file.queue_high_water);
        try testing.expectEqual(4, file.dropped_by_level.debug);
        try testing.expectEqual(0, file.dropped_by_level.warn);
    }
    try el.io.setFdFault(out.file_fd.?, .{ .write = error.NoSpaceLeft });
    out.pump(&el.io, el.clock);
    try el.io.tick(1);
    out.pump(&el.io, el.clock);
    const fallback = handler.handle(a, request);
    defer if (fallback.owned_body) |body| a.free(body);
    try testing.expect(std.mem.indexOf(u8, fallback.body, "private-") == null);
    const parsed = try std.json.parseFromSlice(Output.Stats, a, fallback.body, .{});
    defer parsed.deinit();
    const file = parsed.value.file.?;
    try testing.expectEqual(.fallback_stderr, file.state);
    try testing.expectEqualStrings("NoSpaceLeft", file.last_error.?);
    try testing.expectEqual(4, file.dropped);
    try testing.expect(file.pending_bytes != 0);
}

test "runtime metrics are read-only, aggregate and repeatable with either credential" {
    const t = std.testing;
    const a = t.allocator;
    const SimIO = varuna.io.sim_io.SimIO;
    var el = try varuna.io.event_loop.EventLoopOf(SimIO).initBareWithIO(a, try SimIO.init(a, .{}), 0);
    defer el.deinit();
    var manager = varuna.daemon.session_manager.SessionManagerOf(SimIO).init(a);
    defer manager.deinit();
    var handler: handlers_mod.ApiHandlerOf(SimIO) = .{
        .session_manager = &manager,
        .sync_state = .{ .allocator = a },
        .peer_sync_state = .{ .allocator = a },
        .api_password = "private-password",
    };
    const token = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";
    const bearer = "Bearer " ++ token;
    var req = server_mod.Request{ .method = "GET", .path = "/metrics" };
    try t.expectEqual(403, handler.handle(a, req).status);
    req.authorization = bearer;
    try t.expectEqual(403, handler.handle(a, req).status);
    handler.metrics_token = token;
    try t.expectEqual(503, handler.handle(a, req).status);
    manager.shared_event_loop = &el;
    req.method = "POST";
    try t.expectEqual(405, handler.handle(a, req).status);
    req.method = "GET";
    for ([_][]const u8{ "/api/v2/app/preferences", "/api/v2/varuna/log/stats", "/metrics?token=" ++ token }) |path| {
        req.path = path;
        try t.expectEqual(403, handler.handle(a, req).status);
    }
    req.path = "/metrics";
    for ([_][]const u8{ "Basic " ++ token, "Bearer short", bearer ++ "a", "Bearer f" ++ token[1..] }) |bad| {
        req.authorization = bad;
        try t.expectEqual(403, handler.handle(a, req).status);
    }
    try t.expectEqual(0, handler.session_store.activeCount());

    const id = try el.addTorrentContext(.{ .shared_fds = &.{}, .info_hash = "private-torrent-hash".*, .peer_id = "private-peer-name---".* });
    el.accountTorrentBytes(id, 16384, 2048);
    el.download_budget.assembling = 32768;
    el.pending_send_pool.exhausted = 3;
    req.authorization = bearer;
    var slab: [server_mod.request_arena_slab]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&slab);
    const first = handler.handle(fixed.allocator(), req);
    try t.expectEqual(200, first.status);
    try t.expectEqualStrings("text/plain; version=0.0.4; charset=utf-8", first.content_type);
    try t.expect(std.mem.endsWith(u8, first.body, "\n"));
    for ([_][]const u8{ "private-", token, "varuna_process_cpu", "varuna_event_loop_cpu" }) |secret|
        try t.expect(std.mem.indexOf(u8, first.body, secret) == null);
    for ([_][]const u8{
        "# TYPE varuna_payload_received_bytes_total counter\nvaruna_payload_received_bytes_total 16384\n",
        "varuna_payload_submitted_bytes_total 2048\n",
        "varuna_download_bytes{stage=\"assembling\"} 32768\n",
        "varuna_send_pool_exhaustions_total{pool=\"pending\"} 3\n",
        "varuna_utp_packet_allocation_failures_total 0\n",
    }) |sample| try t.expectEqual(1, std.mem.count(u8, first.body, sample));
    const sid = handler.session_store.createSession(&el.random);
    req.cookie_sid = &sid;
    req.authorization = null;
    const second = handler.handle(a, req);
    defer a.free(second.owned_body.?);
    try t.expectEqualStrings(first.body, second.body);
    var tiny: [64]u8 = undefined;
    var small = std.heap.FixedBufferAllocator.init(&tiny);
    try t.expectEqual(500, handler.handle(small.allocator(), req).status);

    // A delayed procfs read must never hold the client for a second retry.
    el.clock = .simAtMs(10);
    var memory = varuna.io.process_memory.Sampler(SimIO){ .io = &el.io };
    defer memory.deinit();
    handler.process_memory = &memory;
    try el.io.setPathBytes("/proc/self/status", "Name: private-process\nVmRSS: 5 kB\nRssAnon: 4 kB\nRssFile: 1 kB\nRssShmem: 0 kB\n");
    try t.expect(handler.handle(a, req).again);
    req.retry = true;
    const delayed = handler.handle(a, req);
    defer a.free(delayed.owned_body.?);
    try t.expectEqualStrings(first.body, delayed.body);
    while (memory.pending) try el.io.tick(1);
    handler.started_at = .init(el.clock);
    el.clock.advanceMs(20);
    req.retry = false;
    const cached = handler.handle(a, req);
    defer a.free(cached.owned_body.?);
    try t.expect(std.mem.indexOf(u8, cached.body, "varuna_process_resident_memory_bytes 5120\n") != null);
    try t.expect(std.mem.indexOf(u8, cached.body, "varuna_process_memory_sample_age_seconds 0.020\n") != null);
    try t.expect(std.mem.indexOf(u8, cached.body, "private-process") == null);
    try t.expect(std.mem.indexOf(u8, cached.body, "varuna_uptime_seconds 0.020\n") != null);
    el.clock.advanceMs(10_987);
    handler.process_memory = null;
    const later = handler.handle(a, req);
    defer a.free(later.owned_body.?);
    try t.expect(std.mem.indexOf(u8, later.body, "varuna_start_time_seconds 0\n") != null);
    try t.expect(std.mem.indexOf(u8, later.body, "varuna_uptime_seconds 11.007\n") != null);
}

test "torrents/add accepts seedMode as the name of skip_checking" {
    var el = varuna.io.event_loop.EventLoop.initBare(std.testing.allocator, 0) catch |err| {
        if (err == error.SystemResources) return error.SkipZigTest;
        return err;
    };
    defer el.deinit();
    var ctx = TestCtx.init();
    defer ctx.deinit();
    ctx.sm.shared_event_loop = &el;

    const body =
        "--b\r\nContent-Disposition: form-data; name=\"torrents\"; filename=\"a.torrent\"\r\n\r\n" ++
        "d4:infod6:lengthi4e4:name2:aa12:piece lengthi4e6:pieces20:xxxxxxxxxxxxxxxxxxxxee\r\n" ++
        "--b\r\nContent-Disposition: form-data; name=\"seedMode\"\r\n\r\ntrue\r\n" ++
        "--b\r\nContent-Disposition: form-data; name=\"stopped\"\r\n\r\ntrue\r\n--b--\r\n";
    const response = ctx.handler.handle(std.testing.allocator, .{
        .method = "POST",
        .path = "/api/v2/torrents/add",
        .content_type = "multipart/form-data; boundary=b",
        .body = body,
        .cookie_sid = &ctx.sid,
    });
    defer if (response.owned_body) |b| std.testing.allocator.free(b);
    try std.testing.expectEqual(@as(u16, 200), response.status);
    try std.testing.expectEqualStrings("application/json", response.content_type);
    var iter = ctx.sm.sessions.valueIterator();
    var seen = false;
    while (iter.next()) |session| {
        seen = true;
        try std.testing.expect(session.*.unchecked != null);
    }
    try std.testing.expect(seen);
}

test "torrents/add answers with counts and reports more than one batch of duplicates" {
    var el = varuna.io.event_loop.EventLoop.initBare(std.testing.allocator, 0) catch |err| {
        if (err == error.SystemResources) return error.SkipZigTest;
        return err;
    };
    defer el.deinit();
    var ctx = TestCtx.init();
    defer ctx.deinit();
    ctx.sm.shared_event_loop = &el;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var body: std.ArrayList(u8) = .empty;
    for (0..20) |i| {
        try body.print(a, "--b\r\nContent-Disposition: form-data; name=\"torrents\"; filename=\"a.torrent\"\r\n\r\n" ++
            "d4:infod6:lengthi4e4:name3:{d:0>3}12:piece lengthi4e6:pieces20:xxxxxxxxxxxxxxxxxxxxee\r\n", .{i});
    }
    try body.appendSlice(a, "--b\r\nContent-Disposition: form-data; name=\"stopped\"\r\n\r\ntrue\r\n--b--\r\n");

    for (0..2) |pass| {
        const response = ctx.handler.handle(a, .{
            .method = "POST",
            .path = "/api/v2/torrents/add",
            .content_type = "multipart/form-data; boundary=b",
            .body = body.items,
            .cookie_sid = &ctx.sid,
        });
        defer if (response.owned_body) |b| a.free(b);
        try std.testing.expect(response.stream == null);
        if (pass == 0) {
            try std.testing.expectEqual(@as(u16, 200), response.status);
            const summary = try std.json.parseFromSliceLeaky(struct {
                success_count: usize,
                failure_count: usize,
                pending_count: usize,
            }, a, response.body, .{ .ignore_unknown_fields = true });
            try std.testing.expectEqual(20, summary.success_count);
            try std.testing.expectEqual(0, summary.failure_count);
        } else {
            // Twenty duplicate files take more than one 16-file batch. The
            // status must still wait for all of them.
            try std.testing.expectEqual(@as(u16, 409), response.status);
            try std.testing.expectEqualStrings("Conflict", response.body);
        }
    }
}

test "app processInfo and getFreeSpaceAtPath answer as qBittorrent 5.3.2 does" {
    var ctx = TestCtx.init();
    defer ctx.deinit();

    const info = ctx.handle("GET", "/api/v2/app/processInfo", "");
    defer if (info.owned_body) |b| std.testing.allocator.free(b);
    try std.testing.expectEqual(@as(u16, 200), info.status);
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const parsed = try std.json.parseFromSliceLeaky(struct { launch_time: i64 }, arena.allocator(), info.body, .{ .ignore_unknown_fields = true });
    try std.testing.expect(parsed.launch_time > 0);

    const free = ctx.handle("GET", "/api/v2/app/getFreeSpaceAtPath?path=%2F", "");
    defer if (free.owned_body) |b| std.testing.allocator.free(b);
    try std.testing.expectEqual(@as(u16, 200), free.status);
    try std.testing.expectEqualStrings("text/plain", free.content_type);
    try std.testing.expect((std.fmt.parseInt(i64, free.body, 10) catch -1) >= 0);

    const empty = ctx.handle("GET", "/api/v2/app/getFreeSpaceAtPath?path=", "");
    defer if (empty.owned_body) |b| std.testing.allocator.free(b);
    try std.testing.expectEqual(@as(u16, 200), empty.status);
    try std.testing.expectEqualStrings("-1", empty.body);

    const missing = ctx.handle("GET", "/api/v2/app/getFreeSpaceAtPath", "");
    defer if (missing.owned_body) |b| std.testing.allocator.free(b);
    try std.testing.expectEqual(@as(u16, 400), missing.status);
    try std.testing.expectEqualStrings("Missing required parameters: path", missing.body);
}

test "torrents/properties reports connected and swarm peer counts separately" {
    var el = varuna.io.event_loop.EventLoop.initBare(std.testing.allocator, 0) catch |err| {
        if (err == error.SystemResources) return error.SkipZigTest;
        return err;
    };
    defer el.deinit();
    var ctx = TestCtx.init();
    defer ctx.deinit();
    ctx.sm.shared_event_loop = &el;
    try addStoppedMagnets(&ctx, 1);
    const hash = "0000000000000000000000000000000000000001";
    var key: [40]u8 = undefined;
    @memcpy(&key, hash);
    const session = ctx.sm.sessions.get(&key) orelse return error.MissingTorrent;
    session.scrape_result = .{ .complete = 5, .incomplete = 3, .downloaded = 2 };

    const resp = ctx.handle("GET", "/api/v2/torrents/properties?hash=" ++ hash, "");
    defer if (resp.owned_body) |b| std.testing.allocator.free(b);
    try std.testing.expectEqual(@as(u16, 200), resp.status);
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const parsed = try std.json.parseFromSliceLeaky(struct {
        peers: i64,
        peers_total: i64,
        seeds: i64,
        seeds_total: i64,
    }, arena.allocator(), resp.body, .{ .ignore_unknown_fields = true });
    try std.testing.expectEqual(@as(i64, 0), parsed.seeds);
    try std.testing.expectEqual(@as(i64, 0), parsed.peers);
    try std.testing.expectEqual(@as(i64, 5), parsed.seeds_total);
    try std.testing.expectEqual(@as(i64, 3), parsed.peers_total);
}

test "torrents/info accepts share_limits_mode as a sort key" {
    var ctx = TestCtx.init();
    defer ctx.deinit();
    const resp = ctx.handle("GET", "/api/v2/torrents/info?sort=share_limits_mode", "");
    defer if (resp.owned_body) |b| std.testing.allocator.free(b);
    try std.testing.expectEqual(@as(u16, 200), resp.status);
    try std.testing.expectEqualStrings("[]", resp.body);
}

test "multi-hash addTrackers and removeTrackers return 204" {
    var el = varuna.io.event_loop.EventLoop.initBare(std.testing.allocator, 0) catch |err| {
        if (err == error.SystemResources) return error.SkipZigTest;
        return err;
    };
    defer el.deinit();
    var ctx = TestCtx.init();
    defer ctx.deinit();
    ctx.sm.shared_event_loop = &el;
    try addStoppedMagnets(&ctx, 2);
    const first = "0000000000000000000000000000000000000001";
    const second = "0000000000000000000000000000000000000002";
    var buf: [256]u8 = undefined;

    const add = try std.fmt.bufPrint(&buf, "hash={s}%7C{s}&urls=http%3A%2F%2Fmulti.example%2Fannounce", .{ first, second });
    {
        const resp = ctx.handle("POST", "/api/v2/torrents/addTrackers", add);
        defer if (resp.owned_body) |b| std.testing.allocator.free(b);
        try std.testing.expectEqual(@as(u16, 204), resp.status);
    }
    for ([_][]const u8{ first, second }) |hash| {
        var key: [40]u8 = undefined;
        @memcpy(&key, hash);
        const session = ctx.sm.sessions.get(&key) orelse return error.MissingTorrent;
        try std.testing.expect(session.hasTracker("http://multi.example/announce"));
    }

    const remove = try std.fmt.bufPrint(&buf, "hashes={s}%7C{s}&urls=http%3A%2F%2Fmulti.example%2Fannounce", .{ first, second });
    {
        const resp = ctx.handle("POST", "/api/v2/torrents/removeTrackers", remove);
        defer if (resp.owned_body) |b| std.testing.allocator.free(b);
        try std.testing.expectEqual(@as(u16, 204), resp.status);
    }
}

test "setTags answers 204 for several hashes" {
    var el = varuna.io.event_loop.EventLoop.initBare(std.testing.allocator, 0) catch |err| {
        if (err == error.SystemResources) return error.SkipZigTest;
        return err;
    };
    defer el.deinit();
    var ctx = TestCtx.init();
    defer ctx.deinit();
    ctx.sm.shared_event_loop = &el;
    try addStoppedMagnets(&ctx, 2);
    const body = "hashes=0000000000000000000000000000000000000001%7C0000000000000000000000000000000000000002&tags=blue";
    const resp = ctx.handle("POST", "/api/v2/torrents/setTags", body);
    defer if (resp.owned_body) |b| std.testing.allocator.free(b);
    try std.testing.expectEqual(@as(u16, 204), resp.status);
}
