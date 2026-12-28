//! Happy-path API tests: sync deltas, export, addPeers, rename (T4).
//!
//! Each test round-trips a real change through the API and verifies
//! the new state is observable through the appropriate read path.
//!
//! Notes on what's testable without a full event loop:
//! - `rename` is purely in-memory on `TorrentSession.name`. Direct
//!   inspection works.
//! - `export` returns `torrent_bytes` straight from the in-memory
//!   session; we can byte-compare against the input metainfo.
//! - `addPeers` actually queues into the event loop. Without one, the
//!   SessionManager call is a no-op past the parse step; we test that
//!   the request reaches the handler, parses, and returns 200.
//! - `sync/maindata` reads torrent stats, which works
//!   regardless of started state, so we can fully test the rid
//!   round-trip and delta semantics.

const std = @import("std");
const varuna = @import("varuna");
const Clock = varuna.runtime.Clock;
const handlers_mod = varuna.rpc.handlers;
const server_mod = varuna.rpc.server;
const SessionManager = varuna.daemon.session_manager.SessionManager;
const TorrentSession = varuna.daemon.torrent_session.TorrentSession;
const Random = varuna.runtime.random.Random;
const Bitfield = varuna.bitfield.Bitfield;
const EventLoop = varuna.io.event_loop.EventLoop;
const PieceTracker = varuna.torrent.piece_tracker.PieceTracker;

const TestCtx = struct {
    handler: handlers_mod.ApiHandler,
    sm: *SessionManager,
    sid: [32]u8,
    random: Random,

    fn init() TestCtx {
        const sm = std.testing.allocator.create(SessionManager) catch @panic("alloc");
        sm.* = SessionManager.init(std.testing.allocator);
        sm.default_save_path = "/tmp/varuna-sync-export-test";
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
        self.handler.sync_state.deinit();
        self.handler.peer_sync_state.deinit();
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

    /// Insert a torrent and return both its info-hash (hex) and a
    /// duplicate of the metainfo bytes (so the test can byte-compare
    /// against the export output without poking at internals).
    fn insertTorrent(self: *TestCtx, name: []const u8) !struct {
        hash: [40]u8,
        meta_copy: []u8,
    } {
        const allocator = std.testing.allocator;
        const meta = try buildMetainfo(allocator, name);
        const meta_copy = try allocator.dupe(u8, meta);

        const session = try allocator.create(TorrentSession);
        errdefer allocator.destroy(session);
        // `TorrentSession.create` dupes `torrent_bytes` internally, so
        // freeing `meta` here is safe.
        session.* = try TorrentSession.create(allocator, &self.random, meta, "/tmp/varuna-sync-export-test", null);
        allocator.free(meta);

        const hex = session.info_hash_hex;
        try self.sm.sessions.put(&session.info_hash_hex, session);
        return .{ .hash = hex, .meta_copy = meta_copy };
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

// ── rename happy path ─────────────────────────────────────────

test "rename updates session.name in place" {
    var ctx = TestCtx.init();
    defer ctx.deinit();

    const inserted = try ctx.insertTorrent("original-name.bin");
    defer std.testing.allocator.free(inserted.meta_copy);

    var body_buf: [256]u8 = undefined;
    const body = try std.fmt.bufPrint(&body_buf, "hash={s}&name=renamed-display", .{inserted.hash});

    {
        const resp = ctx.handle("POST", "/api/v2/torrents/rename", body);
        defer freeBody(resp);
        try std.testing.expectEqual(@as(u16, 200), resp.status);
    }

    ctx.sm.mutex.lock();
    defer ctx.sm.mutex.unlock();
    const session = ctx.sm.sessions.get(&inserted.hash) orelse return error.SessionMissing;
    try std.testing.expectEqualStrings("renamed-display", session.name);
}

test "rename rejects empty name with 409" {
    var ctx = TestCtx.init();
    defer ctx.deinit();

    const inserted = try ctx.insertTorrent("orig.bin");
    defer std.testing.allocator.free(inserted.meta_copy);

    var body_buf: [256]u8 = undefined;
    const body = try std.fmt.bufPrint(&body_buf, "hash={s}&name=", .{inserted.hash});
    const resp = ctx.handle("POST", "/api/v2/torrents/rename", body);
    defer freeBody(resp);
    try std.testing.expectEqual(@as(u16, 409), resp.status);
}

// ── export happy path ─────────────────────────────────────────

test "export returns the exact torrent bytes the session was created from" {
    var ctx = TestCtx.init();
    defer ctx.deinit();

    const inserted = try ctx.insertTorrent("export-me.bin");
    defer std.testing.allocator.free(inserted.meta_copy);

    var path_buf: [128]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, "/api/v2/torrents/export?hash={s}", .{inserted.hash});

    const resp = ctx.handle("GET", path, "");
    defer freeBody(resp);
    try std.testing.expectEqual(@as(u16, 200), resp.status);
    try std.testing.expectEqualStrings("application/x-bittorrent", resp.content_type);
    try std.testing.expectEqualSlices(u8, inserted.meta_copy, resp.body);
}

// ── addPeers reach-the-handler smoke ──────────────────────────

test "addPeers parses IP:port list and returns 200 when hash is known" {
    // `addManualPeers` walks the event loop's peer queue when one is
    // configured. Without a shared event loop the call is a no-op past
    // the parse step, but the handler must still reach
    // `session_manager.addManualPeers` and return success — that's the
    // contract this test pins. See `tests/api_endpoints_test.zig` for
    // the negative paths (missing peers / unknown hash).
    var ctx = TestCtx.init();
    defer ctx.deinit();

    const inserted = try ctx.insertTorrent("peers.bin");
    defer std.testing.allocator.free(inserted.meta_copy);

    var body_buf: [256]u8 = undefined;
    const body = try std.fmt.bufPrint(
        &body_buf,
        "hashes={s}&peers=1.2.3.4:6881,5.6.7.8:51413",
        .{inserted.hash},
    );

    const resp = ctx.handle("POST", "/api/v2/torrents/addPeers", body);
    defer freeBody(resp);
    try std.testing.expectEqual(@as(u16, 200), resp.status);
}

test "pieceStates returns a state entry for each known piece" {
    var ctx = TestCtx.init();
    defer ctx.deinit();

    const inserted = try ctx.insertTorrent("piece-states.bin");
    defer std.testing.allocator.free(inserted.meta_copy);

    var path_buf: [128]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, "/api/v2/torrents/pieceStates?hash={s}", .{inserted.hash});
    const resp = ctx.handle("GET", path, "");
    defer freeBody(resp);

    try std.testing.expectEqual(@as(u16, 200), resp.status);
    try std.testing.expectEqualStrings("[0]", resp.body);
}

test "pieceHashes returns metainfo piece hashes" {
    var ctx = TestCtx.init();
    defer ctx.deinit();

    const inserted = try ctx.insertTorrent("piece-hashes.bin");
    defer std.testing.allocator.free(inserted.meta_copy);

    var path_buf: [128]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, "/api/v2/torrents/pieceHashes?hash={s}", .{inserted.hash});
    const resp = ctx.handle("GET", path, "");
    defer freeBody(resp);

    try std.testing.expectEqual(@as(u16, 200), resp.status);
    try std.testing.expectEqualStrings("[\"6162636465666768696a6b6c6d6e6f7071727374\"]", resp.body);
}

test "pieceAvailability returns per-piece peer counts" {
    var ctx = TestCtx.init();
    defer ctx.deinit();

    const inserted = try ctx.insertTorrent("piece-availability.bin");
    defer std.testing.allocator.free(inserted.meta_copy);

    {
        ctx.sm.mutex.lock();
        defer ctx.sm.mutex.unlock();

        const session = ctx.sm.sessions.get(&inserted.hash) orelse return error.SessionMissing;
        var complete = try Bitfield.init(std.testing.allocator, 1);
        defer complete.deinit(std.testing.allocator);
        session.piece_tracker = try PieceTracker.init(std.testing.allocator, 1, 1024, 1024, &complete, 0);
        for (0..3) |_| session.piece_tracker.?.addAvailability(0);
    }

    var path_buf: [128]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, "/api/v2/torrents/pieceAvailability?hash={s}", .{inserted.hash});
    const resp = ctx.handle("GET", path, "");
    defer freeBody(resp);

    try std.testing.expectEqual(@as(u16, 200), resp.status);
    try std.testing.expectEqualStrings("[3]", resp.body);
}

// ── sync/maindata delta semantics ─────────────────────────────

test "sync/maindata first call (rid=0) returns full_update=true with rid=1" {
    var ctx = TestCtx.init();
    defer ctx.deinit();

    const inserted = try ctx.insertTorrent("sync.bin");
    defer std.testing.allocator.free(inserted.meta_copy);

    const resp = ctx.handle("GET", "/api/v2/sync/maindata?rid=0", "");
    defer freeBody(resp);
    try std.testing.expectEqual(@as(u16, 200), resp.status);

    try std.testing.expect(std.mem.indexOf(u8, resp.body, "\"full_update\":true") != null);
    try std.testing.expect(std.mem.indexOf(u8, resp.body, "\"rid\":1") != null);
    // Torrent must appear in the snapshot.
    try std.testing.expect(std.mem.indexOf(u8, resp.body, &inserted.hash) != null);
}

test "sync/maindata revision includes per-torrent share limit action" {
    var ctx = TestCtx.init();
    defer ctx.deinit();
    const inserted = try ctx.insertTorrent("sync-share-action.bin");
    defer std.testing.allocator.free(inserted.meta_copy);

    {
        const first = ctx.handle("GET", "/api/v2/sync/maindata?rid=0", "");
        defer freeBody(first);
        try std.testing.expectEqual(@as(u16, 200), first.status);
        try std.testing.expect(std.mem.indexOf(u8, first.body, "\"share_limit_action\":\"Default\"") != null);
    }

    ctx.sm.mutex.lock();
    ctx.sm.sessions.get(&inserted.hash).?.share_limit_action = .remove_with_content;
    ctx.sm.mutex.unlock();

    {
        const changed = ctx.handle("GET", "/api/v2/sync/maindata?rid=1", "");
        defer freeBody(changed);
        try std.testing.expectEqual(@as(u16, 200), changed.status);
        try std.testing.expect(std.mem.indexOf(u8, changed.body, &inserted.hash) != null);
        try std.testing.expect(std.mem.indexOf(u8, changed.body, "\"share_limit_action\":\"RemoveWithContent\"") != null);
    }
}

test "sync/maindata server_state has the free space of the default save path" {
    var ctx = TestCtx.init();
    defer ctx.deinit();

    const resp = ctx.handle("GET", "/api/v2/sync/maindata?rid=0", "");
    defer freeBody(resp);
    try std.testing.expectEqual(@as(u16, 200), resp.status);
    const ServerState = struct { free_space_on_disk: u64 };
    const parsed = try std.json.parseFromSlice(struct { server_state: ServerState }, std.testing.allocator, resp.body, .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    // 100 GiB stands for "unknown".
    try std.testing.expect(parsed.value.server_state.free_space_on_disk != 100 << 30);
    try std.testing.expect(std.mem.indexOf(u8, resp.body, "\"total_peer_connections\":0") != null);
}

test "transfer info reports total peer connections from shared event loop" {
    var ctx = TestCtx.init();
    defer ctx.deinit();

    var el = EventLoop.initBare(std.testing.allocator, 0) catch |err| {
        if (err == error.SystemResources) return error.SkipZigTest;
        return err;
    };
    defer el.deinit();

    el.peer_count = 7;
    ctx.sm.shared_event_loop = &el;

    const info = ctx.sm.withLoopInfo(.{});
    try std.testing.expectEqual(@as(u16, 7), info.total_peer_connections);
}

test "properties surfaces qBittorrent-compatible derived counters" {
    var ctx = TestCtx.init();
    defer ctx.deinit();

    const inserted = try ctx.insertTorrent("stats.bin");
    defer std.testing.allocator.free(inserted.meta_copy);

    const now = Clock.realClock().now();
    {
        ctx.sm.mutex.lock();
        defer ctx.sm.mutex.unlock();

        const session = ctx.sm.sessions.get(&inserted.hash) orelse return error.SessionMissing;
        session.state = .seeding;
        session.added_on = now - 1024;
        session.completion_on = now - 512;
        session.active_ms = 1024 * std.time.ms_per_s;
        session.seeded_ms = 512 * std.time.ms_per_s;
        session.baseline_downloaded = 512 * 1024;
        session.baseline_uploaded = 1024 * 1024;
        session.baseline_wasted = 4096;

        var complete = try Bitfield.init(std.testing.allocator, 1);
        defer complete.deinit(std.testing.allocator);
        session.piece_tracker = try PieceTracker.init(std.testing.allocator, 1, 1024, 1024, &complete, 0);
        for (0..2) |_| session.piece_tracker.?.addAvailability(0);
    }

    var path_buf: [128]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, "/api/v2/torrents/properties?hash={s}", .{inserted.hash});
    const resp = ctx.handle("GET", path, "");
    defer freeBody(resp);

    try std.testing.expectEqual(@as(u16, 200), resp.status);
    try std.testing.expect(std.mem.indexOf(u8, resp.body, "\"dl_speed_avg\":1024") != null);
    try std.testing.expect(std.mem.indexOf(u8, resp.body, "\"total_wasted\":4096") != null);
    try std.testing.expect(std.mem.indexOf(u8, resp.body, "\"availability\":") != null);
    try std.testing.expect(std.mem.indexOf(u8, resp.body, "\"availability\":-1") == null);
    try std.testing.expect(std.mem.indexOf(u8, resp.body, "\"popularity\":") != null);
    try std.testing.expect(std.mem.indexOf(u8, resp.body, "\"popularity\":0") == null);
}

test "sync/maindata second call returns full_update=false and prunes unchanged torrents" {
    var ctx = TestCtx.init();
    defer ctx.deinit();

    const inserted = try ctx.insertTorrent("delta.bin");
    defer std.testing.allocator.free(inserted.meta_copy);

    // Round 1: rid=0 → rid=1.
    {
        const resp = ctx.handle("GET", "/api/v2/sync/maindata?rid=0", "");
        defer freeBody(resp);
        try std.testing.expectEqual(@as(u16, 200), resp.status);
    }

    // Round 2: rid=1 → rid=2. Torrent unchanged → should NOT appear.
    {
        const resp = ctx.handle("GET", "/api/v2/sync/maindata?rid=1", "");
        defer freeBody(resp);
        try std.testing.expectEqual(@as(u16, 200), resp.status);

        try std.testing.expect(std.mem.indexOf(u8, resp.body, "\"full_update\":false") != null);
        try std.testing.expect(std.mem.indexOf(u8, resp.body, "\"rid\":2") != null);
        // The unchanged torrent must NOT be present in the delta.
        try std.testing.expect(std.mem.indexOf(u8, resp.body, &inserted.hash) == null);
    }
}

test "sync/maindata surfaces a torrent again after its tags change" {
    // Apply a tag, then ask for the next delta. The torrent's stats
    // hash now differs from the previous snapshot, so it must show up.
    var ctx = TestCtx.init();
    defer ctx.deinit();

    const inserted = try ctx.insertTorrent("delta-mut.bin");
    defer std.testing.allocator.free(inserted.meta_copy);

    // rid=0 → rid=1: full snapshot taken.
    {
        const r = ctx.handle("GET", "/api/v2/sync/maindata?rid=0", "");
        defer freeBody(r);
        try std.testing.expectEqual(@as(u16, 200), r.status);
    }

    // Apply a tag to mutate stats hash.
    {
        var body_buf: [256]u8 = undefined;
        const body = try std.fmt.bufPrint(&body_buf, "hashes={s}&tags=mutated", .{inserted.hash});
        const r = ctx.handle("POST", "/api/v2/torrents/addTags", body);
        defer freeBody(r);
        try std.testing.expectEqual(@as(u16, 200), r.status);
    }

    // rid=1 → rid=2: torrent must appear in the delta.
    {
        const r = ctx.handle("GET", "/api/v2/sync/maindata?rid=1", "");
        defer freeBody(r);
        try std.testing.expectEqual(@as(u16, 200), r.status);
        try std.testing.expect(std.mem.indexOf(u8, r.body, &inserted.hash) != null);
        try std.testing.expect(std.mem.indexOf(u8, r.body, "\"full_update\":false") != null);
    }
}

test "sync/maindata reports torrents_removed when a session disappears" {
    var ctx = TestCtx.init();
    defer ctx.deinit();

    const inserted = try ctx.insertTorrent("doomed.bin");
    defer std.testing.allocator.free(inserted.meta_copy);

    // Establish baseline snapshot (rid=0 → rid=1).
    {
        const r = ctx.handle("GET", "/api/v2/sync/maindata?rid=0", "");
        defer freeBody(r);
        try std.testing.expectEqual(@as(u16, 200), r.status);
    }

    // Remove the torrent directly (full SM lifecycle is wired but
    // requires an event loop; pull it out by hand to keep the test
    // event-loop-free).
    {
        ctx.sm.mutex.lock();
        defer ctx.sm.mutex.unlock();
        const sess_ptr = ctx.sm.sessions.get(&inserted.hash) orelse return error.SessionMissing;
        _ = ctx.sm.sessions.remove(&inserted.hash);
        sess_ptr.deinit();
        std.testing.allocator.destroy(sess_ptr);
    }

    // rid=1 → rid=2: hash must show up in `torrents_removed`.
    {
        const r = ctx.handle("GET", "/api/v2/sync/maindata?rid=1", "");
        defer freeBody(r);
        try std.testing.expectEqual(@as(u16, 200), r.status);

        // Locate `torrents_removed` array and confirm our hash is in it.
        const idx = std.mem.indexOf(u8, r.body, "\"torrents_removed\":[") orelse return error.MalformedSnapshot;
        const tail = r.body[idx..];
        const close = std.mem.indexOfScalar(u8, tail, ']') orelse return error.MalformedSnapshot;
        const removed_section = tail[0 .. close + 1];
        try std.testing.expect(std.mem.indexOf(u8, removed_section, &inserted.hash) != null);
    }
}

fn expectNewSyncRevision(sm: anytype, hash: []const u8, previous: ?u64) !u64 {
    const changed = try sm.getSyncTorrent(hash, previous);
    try std.testing.expect(changed.revision != 0 and previous != changed.revision);
    var actual = changed.stats orelse return error.MissingSyncStats;
    var expected = try sm.getStats(hash);
    // These wall-clock fields are refreshed when rows are sent, without
    // making a steady row change on their own.
    actual.popularity = 0;
    expected.popularity = 0;
    actual.seeding_time = 0;
    expected.seeding_time = 0;
    actual.time_active = 0;
    expected.time_active = 0;
    actual.reannounce_in = 0;
    expected.reannounce_in = 0;
    try std.testing.expectEqualDeep(expected, actual);

    const unchanged = try sm.getSyncTorrent(hash, changed.revision);
    try std.testing.expectEqual(changed.revision, unchanged.revision);
    try std.testing.expectEqualDeep(try sm.getTransferCounters(hash), unchanged.counters);
    try std.testing.expect(unchanged.stats == null);
    return changed.revision;
}

test "sync revision follows idle torrent settings, manager fields and tracker edits" {
    var ctx = TestCtx.init();
    defer ctx.deinit();

    const inserted = try ctx.insertTorrent("revision.bin");
    defer std.testing.allocator.free(inserted.meta_copy);
    const hash = &inserted.hash;
    const session = ctx.sm.sessions.get(hash) orelse return error.SessionMissing;
    var revision = try expectNewSyncRevision(ctx.sm, hash, null);

    // Loading metadata exposes the file name and count even before starting.
    try session.loadMetainfo();
    revision = try expectNewSyncRevision(ctx.sm, hash, revision);

    // An equal-length rename must still change the revision.
    try ctx.sm.renameTorrent(hash, "revision.alt");
    revision = try expectNewSyncRevision(ctx.sm, hash, revision);

    var body_buf: [64]u8 = undefined;
    const body = try std.fmt.bufPrint(&body_buf, "hashes={s}&tags=tracked", .{hash});
    const tag_response = ctx.handle("POST", "/api/v2/torrents/addTags", body);
    defer freeBody(tag_response);
    try std.testing.expectEqual(@as(u16, 200), tag_response.status);
    revision = try expectNewSyncRevision(ctx.sm, hash, revision);

    try ctx.sm.addTrackers(hash, &.{"https://one.invalid/announce"});
    revision = try expectNewSyncRevision(ctx.sm, hash, revision);
    try ctx.sm.editTracker(hash, "https://one.invalid/announce", "https://two.invalid/announce");
    revision = try expectNewSyncRevision(ctx.sm, hash, revision);

    ctx.sm.max_ratio_enabled = true;
    ctx.sm.max_ratio = 2;
    revision = try expectNewSyncRevision(ctx.sm, hash, revision);

    try ctx.sm.setShareLimits(hash, 1.5, 30, 45, .remove);
    revision = try expectNewSyncRevision(ctx.sm, hash, revision);

    ctx.sm.queue_manager.config.enabled = true;
    _ = try ctx.sm.queue_manager.addTorrent(inserted.hash);
    revision = try expectNewSyncRevision(ctx.sm, hash, revision);

    session.setError("first disk error", .{});
    revision = try expectNewSyncRevision(ctx.sm, hash, revision);
    session.setError("other disk error", .{});
    revision = try expectNewSyncRevision(ctx.sm, hash, revision);

    session.final_path = try std.testing.allocator.dupe(u8, "/tmp/revised-final");
    _ = try expectNewSyncRevision(ctx.sm, hash, revision);
}

test "sync revision follows selected bytes, piece availability and last activity" {
    var ctx = TestCtx.init();
    defer ctx.deinit();

    const inserted = try ctx.insertTorrent("revision-pieces.bin");
    defer std.testing.allocator.free(inserted.meta_copy);
    const hash = &inserted.hash;
    const session = ctx.sm.sessions.get(hash) orelse return error.SessionMissing;
    var complete = try Bitfield.init(std.testing.allocator, 1);
    defer complete.deinit(std.testing.allocator);
    session.piece_tracker = try PieceTracker.init(std.testing.allocator, 1, 1024, 1024, &complete, 0);
    session.state = .downloading;
    var revision = try expectNewSyncRevision(ctx.sm, hash, null);

    session.piece_tracker.?.addAvailability(0);
    revision = try expectNewSyncRevision(ctx.sm, hash, revision);
    _ = session.piece_tracker.?.completePiece(0, 1024);
    revision = try expectNewSyncRevision(ctx.sm, hash, revision);

    const wanted = try Bitfield.init(std.testing.allocator, 1);
    session.piece_tracker.?.setWanted(wanted);
    revision = try expectNewSyncRevision(ctx.sm, hash, revision);

    session.last_activity = session.added_on + 1;
    revision = try expectNewSyncRevision(ctx.sm, hash, revision);
    session.next_announce_time.store(session.added_on + 60, .release);
    session.seeded_ms = 12 * std.time.ms_per_s;
    const unchanged = try ctx.sm.getSyncTorrent(hash, revision);
    try std.testing.expectEqual(revision, unchanged.revision);
    try std.testing.expect(unchanged.stats == null);
}

test "sync revision materializes a new session with the same info hash" {
    var ctx = TestCtx.init();
    defer ctx.deinit();
    const inserted = try ctx.insertTorrent("revision-readded.bin");
    defer std.testing.allocator.free(inserted.meta_copy);
    const hash = &inserted.hash;
    const session = ctx.sm.sessions.get(hash) orelse return error.SessionMissing;
    const added_on = session.added_on;
    const revision = try expectNewSyncRevision(ctx.sm, hash, null);
    _ = ctx.sm.sessions.remove(hash);
    session.deinit();
    std.testing.allocator.destroy(session);
    try std.testing.expectError(error.TorrentNotFound, ctx.sm.getSyncTorrent(hash, revision));

    const replacement = try ctx.insertTorrent("revision-readded.bin");
    defer std.testing.allocator.free(replacement.meta_copy);
    try std.testing.expectEqual(inserted.hash, replacement.hash);
    ctx.sm.sessions.get(hash).?.added_on = added_on;
    _ = try expectNewSyncRevision(ctx.sm, hash, revision);
}

test "sync revision follows peer count and returns live counters as speeds fall to zero" {
    const allocator = std.testing.allocator;
    const SimIO = varuna.io.sim_io.SimIO;
    const SimLoop = varuna.io.event_loop.EventLoopOf(SimIO);
    const SimManager = varuna.daemon.session_manager.SessionManagerOf(SimIO);
    const SimSession = varuna.daemon.torrent_session.TorrentSessionOf(SimIO);

    var loop = try SimLoop.initBareWithIO(allocator, try SimIO.init(allocator, .{}), 0);
    defer loop.deinit();
    var sm = SimManager.init(allocator);
    defer sm.deinit();

    var random = Random.simRandom(17);
    const metainfo = try buildMetainfo(allocator, "revision-speeds.bin");
    defer allocator.free(metainfo);
    const session = try allocator.create(SimSession);
    {
        errdefer allocator.destroy(session);
        session.* = try SimSession.create(allocator, &random, metainfo, sm.default_save_path, null);
        errdefer session.deinit();
        try sm.sessions.put(&session.info_hash_hex, session);
    }
    const id = try loop.addTorrentContext(.{
        .shared_fds = &.{},
        .info_hash = session.info_hash,
        .peer_id = session.peer_id,
    });
    session.shared_event_loop = &loop;
    session.torrent_id_in_shared = id;
    session.state = .downloading;
    const hash = &session.info_hash_hex;

    const initial = try expectNewSyncRevision(&sm, hash, null);
    const torrent = loop.getTorrentContext(id).?;
    const connected = blk: {
        // Only the peer count is read. Remove the synthetic slot before the
        // loop processes it or the manager detaches the session.
        try torrent.peer_slots.append(allocator, 0);
        defer _ = torrent.peer_slots.pop();
        break :blk try expectNewSyncRevision(&sm, hash, initial);
    };
    const disconnected = try expectNewSyncRevision(&sm, hash, connected);
    try std.testing.expectEqual(initial, disconnected);

    torrent.current_dl_speed = 7;
    torrent.current_ul_speed = 9;
    loop.accountTorrentBytes(id, 28, 36);
    const active = try sm.getSyncTorrent(hash, disconnected);
    try std.testing.expectEqual(0, active.revision);
    try std.testing.expectEqual(7, active.counters.download_speed);
    try std.testing.expectEqual(9, active.counters.upload_speed);
    try std.testing.expectEqual(7, active.stats.?.download_speed);
    try std.testing.expect((try sm.getSyncTorrent(hash, active.revision)).stats != null);

    torrent.current_dl_speed = 0;
    torrent.current_ul_speed = 0;
    const stopped = try expectNewSyncRevision(&sm, hash, active.revision);
    const unchanged = try sm.getSyncTorrent(hash, stopped);
    try std.testing.expectEqual(0, unchanged.counters.download_speed);
    try std.testing.expectEqual(0, unchanged.counters.upload_speed);
    try std.testing.expectEqual(28, unchanged.counters.total_downloaded);
    try std.testing.expectEqual(36, unchanged.counters.total_uploaded);
}
