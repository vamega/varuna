//! API tests for per-torrent share limits, global preferences and their
//! properties/info round trips.

const std = @import("std");
const varuna = @import("varuna");
const handlers_mod = varuna.rpc.handlers;
const server_mod = varuna.rpc.server;
const SessionManager = varuna.daemon.session_manager.SessionManager;
const TorrentSession = varuna.daemon.torrent_session.TorrentSession;
const ShareLimitAction = varuna.share_limit_action.ShareLimitAction;
const Random = varuna.runtime.random.Random;
const EventLoop = varuna.io.event_loop.EventLoop;

const TestCtx = struct {
    handler: handlers_mod.ApiHandler,
    sm: *SessionManager,
    sid: [32]u8,
    random: Random,

    fn init() TestCtx {
        const sm = std.testing.allocator.create(SessionManager) catch @panic("alloc");
        sm.* = SessionManager.init(std.testing.allocator);
        sm.default_save_path = "/tmp/varuna-share-limits-test";
        var handler = handlers_mod.ApiHandler{
            .session_manager = sm,
            .sync_state = .{ .allocator = std.testing.allocator },
            .peer_sync_state = .{ .allocator = std.testing.allocator },
        };
        var random = Random.simRandom(0xDEADBEEF);
        const sid = handler.session_store.createSession(&random);
        return .{ .handler = handler, .sm = sm, .sid = sid, .random = random };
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

    fn insertTorrent(self: *TestCtx, name: []const u8) ![40]u8 {
        const allocator = std.testing.allocator;
        const meta = try buildMetainfo(allocator, name);
        defer allocator.free(meta);

        const session = try allocator.create(TorrentSession);
        errdefer allocator.destroy(session);
        session.* = try TorrentSession.create(allocator, &self.random, meta, "/tmp/varuna-share-limits-test", null);

        const hex = session.info_hash_hex;
        try self.sm.sessions.put(&session.info_hash_hex, session);
        return hex;
    }
};

fn buildMetainfo(allocator: std.mem.Allocator, name: []const u8) ![]u8 {
    var buf = std.ArrayList(u8).empty;
    defer buf.deinit(allocator);

    try buf.appendSlice(allocator, "d4:infod");
    try buf.appendSlice(allocator, "6:lengthi1024e");
    try buf.print(allocator, "4:name{d}:{s}", .{ name.len, name });
    try buf.appendSlice(allocator, "12:piece lengthi1024e");
    try buf.appendSlice(allocator, "6:pieces20:abcdefghijklmnopqrst");
    try buf.appendSlice(allocator, "ee");

    return buf.toOwnedSlice(allocator);
}

fn freeBody(resp: server_mod.Response) void {
    if (resp.owned_body) |b| std.testing.allocator.free(b);
}

fn expectField(body: []const u8, comptime name: []const u8, value: []const u8) !void {
    const needle = try std.fmt.allocPrint(std.testing.allocator, "\"{s}\":{s}", .{ name, value });
    defer std.testing.allocator.free(needle);
    try std.testing.expect(std.mem.indexOf(u8, body, needle) != null);
}

// ── Round-trip: setShareLimits → torrents/properties ───────────

test "setShareLimits stores ratio, seeding time and inactive time, properties surfaces them" {
    var ctx = TestCtx.init();
    defer ctx.deinit();

    const hash = try ctx.insertTorrent("torrent-share.bin");

    var body_buf: [256]u8 = undefined;
    const body = try std.fmt.bufPrint(&body_buf, "hashes={s}&ratioLimit=2.5&seedingTimeLimit=4320&inactiveSeedingTimeLimit=720", .{hash});

    {
        const resp = ctx.handle("POST", "/api/v2/torrents/setShareLimits", body);
        defer freeBody(resp);
        try std.testing.expectEqual(@as(u16, 200), resp.status);
    }

    // Verify in-memory state.
    {
        ctx.sm.mutex.lock();
        defer ctx.sm.mutex.unlock();
        const session = ctx.sm.sessions.get(&hash) orelse return error.SessionMissing;
        try std.testing.expectEqual(@as(f64, 2.5), session.ratio_limit);
        try std.testing.expectEqual(@as(i64, 4320), session.seeding_time_limit);
        try std.testing.expectEqual(@as(i64, 720), session.inactive_seeding_time_limit);
        try std.testing.expectEqual(ShareLimitAction.default, session.share_limit_action);
    }

    // Verify the user-visible API surface (properties) reflects them.
    var prop_buf: [128]u8 = undefined;
    const prop_path = try std.fmt.bufPrint(&prop_buf, "/api/v2/torrents/properties?hash={s}", .{hash});
    {
        const resp = ctx.handle("GET", prop_path, "");
        defer freeBody(resp);
        try std.testing.expectEqual(@as(u16, 200), resp.status);
        try expectField(resp.body, "ratio_limit", "2.5000");
        try expectField(resp.body, "seeding_time_limit", "4320");
        try expectField(resp.body, "inactive_seeding_time_limit", "720");
        try expectField(resp.body, "share_limit_action", "\"Default\"");
    }
}

test "per-torrent share limit action is serialized by info and properties" {
    var ctx = TestCtx.init();
    defer ctx.deinit();
    const hash = try ctx.insertTorrent("torrent-action-json.bin");

    const set = try std.fmt.allocPrint(
        std.testing.allocator,
        "hashes={s}&ratioLimit=2&seedingTimeLimit=60&inactiveSeedingTimeLimit=30&shareLimitAction=RemoveWithContent",
        .{hash},
    );
    defer std.testing.allocator.free(set);
    const changed = ctx.handle("POST", "/api/v2/torrents/setShareLimits", set);
    defer freeBody(changed);
    try std.testing.expectEqual(@as(u16, 200), changed.status);

    var info_path: [128]u8 = undefined;
    const path = try std.fmt.bufPrint(&info_path, "/api/v2/torrents/info?hashes={s}", .{hash});
    const info = ctx.handle("GET", path, "");
    defer freeBody(info);
    try expectField(info.body, "share_limit_action", "\"RemoveWithContent\"");

    var prop_path: [128]u8 = undefined;
    const properties_path = try std.fmt.bufPrint(&prop_path, "/api/v2/torrents/properties?hash={s}", .{hash});
    const properties = ctx.handle("GET", properties_path, "");
    defer freeBody(properties);
    try expectField(properties.body, "share_limit_action", "\"RemoveWithContent\"");
}

test "setShareLimits with -1 stores 'no limit' sentinel" {
    var ctx = TestCtx.init();
    defer ctx.deinit();

    const hash = try ctx.insertTorrent("torrent-nolimit.bin");

    var body_buf: [256]u8 = undefined;
    const body = try std.fmt.bufPrint(&body_buf, "hashes={s}&ratioLimit=-1&seedingTimeLimit=-1&inactiveSeedingTimeLimit=-1", .{hash});

    {
        const resp = ctx.handle("POST", "/api/v2/torrents/setShareLimits", body);
        defer freeBody(resp);
        try std.testing.expectEqual(@as(u16, 200), resp.status);
    }

    ctx.sm.mutex.lock();
    defer ctx.sm.mutex.unlock();
    const session = ctx.sm.sessions.get(&hash) orelse return error.SessionMissing;
    try std.testing.expectEqual(@as(f64, -1.0), session.ratio_limit);
    try std.testing.expectEqual(@as(i64, -1), session.seeding_time_limit);
    try std.testing.expectEqual(@as(i64, -1), session.inactive_seeding_time_limit);
}

test "setShareLimits needs all three limits and rejects invalid values" {
    var ctx = TestCtx.init();
    defer ctx.deinit();

    const hash = try ctx.insertTorrent("torrent-default.bin");
    {
        ctx.sm.mutex.lock();
        defer ctx.sm.mutex.unlock();
        const session = ctx.sm.sessions.get(&hash) orelse return error.SessionMissing;
        try std.testing.expectEqual(@as(f64, -2.0), session.ratio_limit);
        try std.testing.expectEqual(@as(i64, -2), session.seeding_time_limit);
        try std.testing.expectEqual(@as(i64, -2), session.inactive_seeding_time_limit);
    }

    const bad_suffixes = [_][]const u8{
        "",
        "&ratioLimit=2&seedingTimeLimit=60",
        "&ratioLimit=2&inactiveSeedingTimeLimit=30",
        "&seedingTimeLimit=60&inactiveSeedingTimeLimit=30",
        "&shareLimitAction=Remove",
        "&ratioLimit=2&seedingTimeLimit=60&inactiveSeedingTimeLimit=abc",
        "&ratioLimit=abc&seedingTimeLimit=60&inactiveSeedingTimeLimit=30",
    };
    for (bad_suffixes) |suffix| {
        var body_buf: [256]u8 = undefined;
        const body = try std.fmt.bufPrint(&body_buf, "hashes={s}{s}", .{ hash, suffix });
        const resp = ctx.handle("POST", "/api/v2/torrents/setShareLimits", body);
        defer freeBody(resp);
        try std.testing.expectEqual(@as(u16, 400), resp.status);
    }

    {
        ctx.sm.mutex.lock();
        defer ctx.sm.mutex.unlock();
        const session = ctx.sm.sessions.get(&hash) orelse return error.SessionMissing;
        try std.testing.expectEqual(@as(f64, -2.0), session.ratio_limit);
        try std.testing.expectEqual(@as(i64, -2), session.seeding_time_limit);
        try std.testing.expectEqual(@as(i64, -2), session.inactive_seeding_time_limit);
        try std.testing.expectEqual(ShareLimitAction.default, session.share_limit_action);
    }
}

test "setShareLimits with multiple pipe-separated hashes applies to all" {
    var ctx = TestCtx.init();
    defer ctx.deinit();

    const a = try ctx.insertTorrent("torrent-a.bin");
    const b = try ctx.insertTorrent("torrent-b.bin");

    var body_buf: [320]u8 = undefined;
    const body = try std.fmt.bufPrint(&body_buf, "hashes={s}|{s}&ratioLimit=3.0&seedingTimeLimit=600&inactiveSeedingTimeLimit=300&shareLimitAction=RemoveWithContent", .{ a, b });

    {
        const resp = ctx.handle("POST", "/api/v2/torrents/setShareLimits", body);
        defer freeBody(resp);
        try std.testing.expectEqual(@as(u16, 200), resp.status);
    }

    ctx.sm.mutex.lock();
    defer ctx.sm.mutex.unlock();
    inline for (.{ a, b }) |hash| {
        const session = ctx.sm.sessions.get(&hash) orelse return error.SessionMissing;
        try std.testing.expectEqual(@as(f64, 3.0), session.ratio_limit);
        try std.testing.expectEqual(@as(i64, 600), session.seeding_time_limit);
        try std.testing.expectEqual(@as(i64, 300), session.inactive_seeding_time_limit);
        try std.testing.expectEqual(ShareLimitAction.remove_with_content, session.share_limit_action);
    }
}

test "setShareLimits action names and omission keep qBittorrent behavior" {
    var ctx = TestCtx.init();
    defer ctx.deinit();
    const hash = try ctx.insertTorrent("torrent-action.bin");

    var buf: [320]u8 = undefined;
    const set_remove = try std.fmt.bufPrint(&buf, "hashes={s}&ratioLimit=2&seedingTimeLimit=60&inactiveSeedingTimeLimit=30&shareLimitAction=Remove", .{hash});
    {
        const resp = ctx.handle("POST", "/api/v2/torrents/setShareLimits", set_remove);
        defer freeBody(resp);
        try std.testing.expectEqual(@as(u16, 200), resp.status);
    }
    {
        ctx.sm.mutex.lock();
        defer ctx.sm.mutex.unlock();
        const session = ctx.sm.sessions.get(&hash) orelse return error.SessionMissing;
        try std.testing.expectEqual(ShareLimitAction.remove, session.share_limit_action);
    }

    // Omitting shareLimitAction preserves the stored per-torrent action.
    const set_inactive_only = try std.fmt.bufPrint(&buf, "hashes={s}&ratioLimit=2&seedingTimeLimit=60&inactiveSeedingTimeLimit=45", .{hash});
    {
        const resp = ctx.handle("POST", "/api/v2/torrents/setShareLimits", set_inactive_only);
        defer freeBody(resp);
        try std.testing.expectEqual(@as(u16, 200), resp.status);
    }
    {
        ctx.sm.mutex.lock();
        defer ctx.sm.mutex.unlock();
        const session = ctx.sm.sessions.get(&hash) orelse return error.SessionMissing;
        try std.testing.expectEqual(@as(i64, 45), session.inactive_seeding_time_limit);
        try std.testing.expectEqual(ShareLimitAction.remove, session.share_limit_action);
    }

    // qBittorrent names are case-sensitive; unknown names fall back to Default.
    for ([_]struct { []const u8, ShareLimitAction }{
        .{ "Stop", .stop },
        .{ "EnableSuperSeeding", .enable_super_seeding },
        .{ "RemoveWithContent", .remove_with_content },
        .{ "Default", .default },
        .{ "Bogus", .default },
    }) |case| {
        const body = try std.fmt.bufPrint(&buf, "hashes={s}&ratioLimit=2&seedingTimeLimit=60&inactiveSeedingTimeLimit=30&shareLimitAction={s}", .{ hash, case[0] });
        const resp = ctx.handle("POST", "/api/v2/torrents/setShareLimits", body);
        defer freeBody(resp);
        try std.testing.expectEqual(@as(u16, 200), resp.status);
        ctx.sm.mutex.lock();
        defer ctx.sm.mutex.unlock();
        const session = ctx.sm.sessions.get(&hash) orelse return error.SessionMissing;
        try std.testing.expectEqual(case[1], session.share_limit_action);
    }
}

test "torrents/add wires share limits and action into a new torrent" {
    var el = EventLoop.initBare(std.testing.allocator, 0) catch |err| {
        if (err == error.SystemResources) return error.SkipZigTest;
        return err;
    };
    defer el.deinit();
    var ctx = TestCtx.init();
    defer ctx.deinit();
    ctx.sm.shared_event_loop = &el;

    const hash_hex = "a1a2a3a4a5a6a7a8a9aaabacadaeafb0b1b2b3b4";
    var body_buf: [512]u8 = undefined;
    const body = try std.fmt.bufPrint(
        &body_buf,
        "urls=magnet%3A%3Fxt%3Durn%3Abtih%3A{s}&stopped=true&ratioLimit=2.5&seedingTimeLimit=90&inactiveSeedingTimeLimit=45&shareLimitAction=RemoveWithContent",
        .{hash_hex},
    );
    {
        const resp = ctx.handle("POST", "/api/v2/torrents/add", body);
        defer freeBody(resp);
        try std.testing.expectEqual(@as(u16, 200), resp.status);
    }
    {
        ctx.sm.mutex.lock();
        defer ctx.sm.mutex.unlock();
        const session = ctx.sm.sessions.get(hash_hex) orelse return error.SessionMissing;
        try std.testing.expectEqual(@as(f64, 2.5), session.ratio_limit);
        try std.testing.expectEqual(@as(i64, 90), session.seeding_time_limit);
        try std.testing.expectEqual(@as(i64, 45), session.inactive_seeding_time_limit);
        try std.testing.expectEqual(ShareLimitAction.remove_with_content, session.share_limit_action);
    }
}

test "app preferences round-trip inactive seeding limits and all four actions" {
    var el = EventLoop.initBare(std.testing.allocator, 0) catch |err| {
        if (err == error.SystemResources) return error.SkipZigTest;
        return err;
    };
    defer el.deinit();
    var ctx = TestCtx.init();
    defer ctx.deinit();
    ctx.sm.shared_event_loop = &el;
    ctx.sm.default_save_path = "/tmp/varuna-share-limits-test";

    const hash = try ctx.insertTorrent("torrent-prefs.bin");

    {
        const resp = ctx.handle("GET", "/api/v2/app/preferences", "");
        defer freeBody(resp);
        try std.testing.expectEqual(@as(u16, 200), resp.status);
        try expectField(resp.body, "max_ratio_act", "0");
        try expectField(resp.body, "max_inactive_seeding_time_enabled", "false");
        try expectField(resp.body, "max_inactive_seeding_time", "-1");
    }

    {
        const body = "json={\"max_ratio_enabled\":true,\"max_ratio\":2.5,\"max_seeding_time_enabled\":true,\"max_seeding_time\":120,\"max_inactive_seeding_time_enabled\":true,\"max_inactive_seeding_time\":25,\"max_ratio_act\":3}";
        const resp = ctx.handle("POST", "/api/v2/app/setPreferences", body);
        defer freeBody(resp);
        try std.testing.expectEqual(@as(u16, 200), resp.status);
    }
    try std.testing.expect(ctx.sm.max_ratio_enabled);
    try std.testing.expectEqual(@as(f64, 2.5), ctx.sm.max_ratio);
    try std.testing.expect(ctx.sm.max_seeding_time_enabled);
    try std.testing.expectEqual(@as(i64, 120), ctx.sm.max_seeding_time);
    try std.testing.expect(ctx.sm.max_inactive_seeding_time_enabled);
    try std.testing.expectEqual(@as(i64, 25), ctx.sm.max_inactive_seeding_time);
    try std.testing.expectEqual(@as(u8, 3), ctx.sm.max_ratio_act);

    {
        const resp = ctx.handle("GET", "/api/v2/app/preferences", "");
        defer freeBody(resp);
        try std.testing.expectEqual(@as(u16, 200), resp.status);
        try expectField(resp.body, "max_ratio_act", "3");
        try expectField(resp.body, "max_inactive_seeding_time_enabled", "true");
        try expectField(resp.body, "max_inactive_seeding_time", "25");
    }

    // The effective global limit is visible in torrents/info, while the
    // per-torrent value stays at its inherited sentinel.
    {
        var path_buf: [128]u8 = undefined;
        const path = try std.fmt.bufPrint(&path_buf, "/api/v2/torrents/info?hashes={s}", .{hash});
        const resp = ctx.handle("GET", path, "");
        defer freeBody(resp);
        try std.testing.expectEqual(@as(u16, 200), resp.status);
        try expectField(resp.body, "max_inactive_seeding_time", "25");
        try expectField(resp.body, "inactive_seeding_time_limit", "-2");
        try expectField(resp.body, "max_ratio", "2.5000");
        try expectField(resp.body, "max_seeding_time", "120");
    }

    // Per-torrent overrides win over the global limit.
    {
        var body_buf: [200]u8 = undefined;
        const body = try std.fmt.bufPrint(&body_buf, "hashes={s}&ratioLimit=2&seedingTimeLimit=60&inactiveSeedingTimeLimit=45", .{hash});
        const set = ctx.handle("POST", "/api/v2/torrents/setShareLimits", body);
        defer freeBody(set);
        try std.testing.expectEqual(@as(u16, 200), set.status);

        var path_buf: [128]u8 = undefined;
        const path = try std.fmt.bufPrint(&path_buf, "/api/v2/torrents/info?hashes={s}", .{hash});
        const resp = ctx.handle("GET", path, "");
        defer freeBody(resp);
        try expectField(resp.body, "max_inactive_seeding_time", "45");
        try expectField(resp.body, "inactive_seeding_time_limit", "45");
    }

    // qBittorrent maps out-of-range max_ratio_act values to 0.
    for ([_]struct { []const u8, u8 }{
        .{ "0", 0 },
        .{ "1", 1 },
        .{ "2", 2 },
        .{ "3", 3 },
        .{ "4", 0 },
    }) |case| {
        var body_buf: [64]u8 = undefined;
        const body = try std.fmt.bufPrint(&body_buf, "json={{\"max_ratio_act\":{s}}}", .{case[0]});
        const resp = ctx.handle("POST", "/api/v2/app/setPreferences", body);
        defer freeBody(resp);
        try std.testing.expectEqual(@as(u16, 200), resp.status);
        try std.testing.expectEqual(case[1], ctx.sm.max_ratio_act);
    }
}

test "saved preferences for inactive seeding survive a restart" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try std.fmt.allocPrintSentinel(std.testing.allocator, ".zig-cache/tmp/{s}/resume.db", .{tmp.sub_path}, 0);
    defer std.testing.allocator.free(path);

    {
        var el = EventLoop.initBare(std.testing.allocator, 0) catch |err| {
            if (err == error.SystemResources) return error.SkipZigTest;
            return err;
        };
        defer el.deinit();
        var ctx = TestCtx.init();
        defer ctx.deinit();
        ctx.sm.shared_event_loop = &el;
        ctx.sm.resume_db_path = path;

        const store = try varuna.storage.torrent_store.TorrentStore.open(path);
        var writer = try varuna.storage.torrent_store_writer.TorrentStoreWriter.create(std.testing.allocator, store, .{});
        ctx.sm.store_writer = writer;
        ctx.sm.store_options = .{};

        const body = "json={\"max_ratio_enabled\":true,\"max_ratio\":3.0,\"max_seeding_time_enabled\":true,\"max_seeding_time\":240,\"max_inactive_seeding_time_enabled\":true,\"max_inactive_seeding_time\":35,\"max_ratio_act\":2}";
        const resp = ctx.handle("POST", "/api/v2/app/setPreferences", body);
        if (resp.stream) |stream| {
            defer stream.deinit();
            while (!stream.done) {
                try stream.next();
                @import("thread_compat").sleep(std.time.ns_per_ms);
            }
        } else freeBody(resp);
        try std.testing.expectEqual(@as(u16, 200), resp.status);
        writer.flush();
        ctx.sm.store_writer = null;
        _ = writer.destroy();
    }

    // A fresh Config applies the saved WebAPI values as the daemon does on start.
    var config = varuna.config.Config{};
    {
        var store = try varuna.storage.torrent_store.TorrentStore.open(path);
        defer store.close();
        const arena = std.testing.allocator;
        const saved = try store.loadPreferences(arena);
        // Paths are optional and none were stored.
        defer {
            if (saved.save_path) |p| arena.free(p);
            if (saved.current_network_interface) |p| arena.free(p);
            if (saved.temp_path) |p| arena.free(p);
        }
        try std.testing.expectEqual(@as(?bool, true), saved.max_inactive_seeding_time_enabled);
        try std.testing.expectEqual(@as(?i64, 35), saved.max_inactive_seeding_time);
        try std.testing.expectEqual(@as(?u8, 2), saved.max_ratio_act);
        try config.applySavedPreferences(saved);
    }
    try std.testing.expect(config.daemon.max_inactive_seeding_time_enabled);
    try std.testing.expectEqual(@as(i64, 35), config.daemon.max_inactive_seeding_time);
    try std.testing.expectEqual(@as(u8, 2), config.daemon.max_ratio_act);
}
