const varuna = @import("varuna");
const std = @import("std");
const posix = @import("posix_compat");

const fs = @import("fs_compat");
const net = @import("net_compat");
const thread = @import("thread_compat");
const Bitfield = varuna.bitfield.Bitfield;
const EventLoop = varuna.io.event_loop.EventLoop;
const PieceTracker = varuna.torrent.piece_tracker.PieceTracker;
const Session = varuna.torrent.session.Session;
const TorrentSession = varuna.daemon.torrent_session.TorrentSession;
const TorrentState = varuna.daemon.torrent_session.State;
const Transport = varuna.io.event_loop.Transport;
const Random = varuna.runtime.random.Random;

test {
    _ = varuna.daemon.torrent_session;
}

test "addPeersToEventLoop honors uTP-only transport for tracker peers" {
    const allocator = std.testing.allocator;
    const torrent_bytes =
        "d8:announce14:http://tracker4:infod6:lengthi4e4:name8:test.bin12:piece lengthi4e6:pieces20:abcdefghijklmnopqrstee";

    var loaded = try Session.load(allocator, torrent_bytes, "/tmp");
    defer loaded.deinit(allocator);

    var empty_bf = try Bitfield.init(allocator, loaded.pieceCount());
    defer empty_bf.deinit(allocator);

    var piece_tracker = try PieceTracker.init(
        allocator,
        loaded.pieceCount(),
        loaded.layout.piece_length,
        loaded.totalSize(),
        &empty_bf,
        0,
    );
    defer piece_tracker.deinit(allocator);

    var el = EventLoop.initBare(allocator, 0) catch |err| {
        if (err == error.SystemResources) return error.SkipZigTest;
        return err;
    };
    defer el.deinit();
    el.transport_disposition = .utp_only;
    // Keep the fixture from matching the self-announcement filter or a live daemon port.
    el.port = 0;

    const pending = try allocator.alloc(TorrentSession.PendingPeer, 1);
    pending[0] = .{ .address = try net.Address.parseIp4("127.0.0.1", 6882) };
    const empty_fds = [_]posix.fd_t{};

    var session = TorrentSession{
        .allocator = allocator,
        .state = TorrentState.downloading,
        .torrent_bytes = "",
        .save_path = "",
        .info_hash = loaded.metainfo.info_hash,
        .info_hash_hex = std.fmt.bytesToHex(loaded.metainfo.info_hash, .lower),
        .name = "",
        .total_size = loaded.totalSize(),
        .piece_count = loaded.pieceCount(),
        .added_on = 0,
        .peer_id = "-VR0001-test00000001".*,
        .tracker_key = @as([8]u8, @splat(0)),
        .session = loaded,
        .piece_tracker = piece_tracker,
        .shared_fds = empty_fds[0..],
        .shared_event_loop = &el,
        .pending_peers = pending,
    };
    defer session.deinitTrackerState();

    try std.testing.expect(session.addPeersToEventLoop());
    try std.testing.expectEqual(@as(u64, 1), session.conn_attempts);
    try std.testing.expectEqual(@as(u64, 0), session.conn_failures);
    try std.testing.expect(session.pending_peers == null);
    // The first dial over uTP waits for the UDP socket.
    try el.tick();
    try std.testing.expectEqual(@as(u32, 1), el.peer_count);

    var found_utp_peer = false;
    for (el.peers) |*peer| {
        if (peer.state == .free) continue;
        found_utp_peer = true;
        try std.testing.expectEqual(Transport.utp, peer.transport);
        try std.testing.expect(peer.utp_slot != null);
    }
    try std.testing.expect(found_utp_peer);
}

// The API reads a session while its worker runs, without a lock.
test "a starting torrent does not change before the main thread takes the result" {
    const allocator = std.testing.allocator;
    const torrent_bytes =
        "d8:announce14:http://tracker4:infod6:lengthi4e4:name8:test.bin12:piece lengthi4e6:pieces20:abcdefghijklmnopqrstee";

    var tmp = fs.tmpDir(.{});
    defer tmp.cleanup();
    const save_path = try tmp.dir.realpathAlloc(allocator, ".");
    defer allocator.free(save_path);
    const db_path = try std.fmt.allocPrintSentinel(allocator, "{s}/resume.db", .{save_path}, 0);
    defer allocator.free(db_path);

    var el = EventLoop.initBare(allocator, 0) catch |err| {
        if (err == error.SystemResources) return error.SkipZigTest;
        return err;
    };
    defer el.deinit();
    var random = Random.simRandom(0x516b1e);
    var session = try TorrentSession.create(allocator, &random, torrent_bytes, save_path, null);
    defer session.deinit();
    session.shared_event_loop = &el;
    session.resume_db_path = db_path.ptr;
    try session.loadMetainfo();
    {
        var db = try varuna.storage.resume_state.ResumeDb.open(db_path);
        defer db.close();
        try db.saveTrackerOverride(session.info_hash, "http://added", 1, "add", null);
        try db.saveTorrentCategory(session.info_hash, "old");
        try db.saveRateLimits(session.info_hash, 10, 20);
    }

    const url = session.effectiveTrackers()[0];
    session.start();
    session.dl_limit = 30; // The user changes a limit during the start.
    var waited: u32 = 0;
    while (!session.start_job.isDone() and waited < 10_000) : (waited += 1) {
        thread.sleep(std.time.ns_per_ms);
    }
    try std.testing.expect(session.store == null);
    try std.testing.expect(session.category == null);
    try std.testing.expectEqual(1, session.effectiveTrackers().len);
    try std.testing.expectEqual(url.ptr, session.effectiveTrackers()[0].ptr);

    try std.testing.expect(session.integrateIntoEventLoop());
    try std.testing.expectEqualStrings("old", session.category.?);
    try std.testing.expectEqual(2, session.effectiveTrackers().len);
    try std.testing.expectEqual(30, session.dl_limit);
    try std.testing.expectEqual(20, session.ul_limit);
}

// As in libtorrent, which checks when it has no resume data and any file exists.
test "a new torrent whose file exists already is checked first" {
    const allocator = std.testing.allocator;
    const torrent_bytes =
        "d8:announce14:http://tracker4:infod6:lengthi4e4:name8:test.bin12:piece lengthi4e6:pieces20:abcdefghijklmnopqrstee";

    var tmp = fs.tmpDir(.{});
    defer tmp.cleanup();

    {
        const f = try tmp.dir.createFile("test.bin", .{});
        defer f.close();
        try f.writeAll("junk");
    }

    const save_path = try tmp.dir.realpathAlloc(allocator, ".");
    defer allocator.free(save_path);

    const resume_db_path_raw = try std.fmt.allocPrint(allocator, "{s}/resume.db", .{save_path});
    defer allocator.free(resume_db_path_raw);
    const resume_db_path = try allocator.dupeSentinel(u8, resume_db_path_raw, 0);
    defer allocator.free(resume_db_path);

    var el = EventLoop.initBare(allocator, 1) catch |err| {
        if (err == error.SystemResources) return error.SkipZigTest;
        return err;
    };
    defer el.deinit();

    var random = Random.simRandom(0x516b1d);
    var session = try TorrentSession.create(allocator, &random, torrent_bytes, save_path, null);
    defer session.deinit();
    session.shared_event_loop = &el;
    session.resume_db_path = resume_db_path.ptr;

    session.start();

    var waited: u32 = 0;
    while (!session.start_job.isDone() and waited < 10_000) : (waited += 1) {
        thread.sleep(std.time.ns_per_ms);
    }
    try std.testing.expect(session.start_job.isDone());

    try std.testing.expect(session.integrateIntoEventLoop());
    try std.testing.expectEqual(1, el.rechecks.items.len);
    for (0..10_000) |_| {
        if (session.state != .checking) break;
        try el.submitTimeout(std.time.ns_per_ms);
        try el.tick();
    }
    try std.testing.expectEqual(TorrentState.downloading, session.state);
    try std.testing.expectEqual(0, session.getStats().pieces_have);
    try std.testing.expect(session.pending_peers != null);
}
