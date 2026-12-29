//! Per-torrent durability sync wiring tests.
//!
//! Drives `EventLoopOf(SimIO).submitTorrentSync` and the periodic-sync
//! timer with synthetic torrents to verify:
//!
//!   * Dirty-write tracking on `TorrentContext.dirty_writes_since_sync`
//!     bumps from `disk_io.finishWriteSpan` and decrements
//!     after a sync sweep drains.
//!   * `submitTorrentSync` submits one fsync per non-skipped fd in
//!     `tc.shared_fds`, marks `sync_in_flight` while sweeping, and
//!     clears it when every CQE lands.
//!   * `submitShutdownSync` returns 0 when no torrent is dirty.
//!   * Concurrent `submitTorrentSync` calls coalesce — the second
//!     returns immediately while a sweep is already in flight.
//!   * `force_even_if_clean = true` overrides the dirty-count gate so
//!     the on-completion + shutdown paths can fsync regardless.
//!
//! Closes Gap 1 (R6 from `docs/mmap-durability-audit.md`): without
//! `submitTorrentSync` the daemon never calls fsync — the OS dirty-
//! writeback policy controlled durability instead.

const std = @import("std");
const posix = @import("posix_compat");
const varuna = @import("varuna");
const fs = @import("fs_compat");
const event_loop_mod = varuna.io.event_loop;
const sim_io_mod = varuna.io.sim_io;
const SimIO = sim_io_mod.SimIO;
const Session = varuna.torrent.session.Session;
const PieceTracker = varuna.torrent.piece_tracker.PieceTracker;
const Bitfield = varuna.bitfield.Bitfield;

const EL_SimIO = event_loop_mod.EventLoopOf(SimIO);

/// Single-piece, single-file v1 torrent with a deterministic hash. The
/// content of the piece doesn't matter for sync tests — we only need
/// the layout machinery to spin up.
const single_piece_torrent =
    "d4:infod" ++
    "6:lengthi3e" ++
    "4:name3:abc" ++
    "12:piece lengthi4e" ++
    "6:pieces20:01234567890123456789" ++
    "ee";

fn buildEventLoop(allocator: std.mem.Allocator) !EL_SimIO {
    const sim = try SimIO.init(allocator, .{ .seed = 0xC0FFEE });
    return try EL_SimIO.initBareWithIO(allocator, sim, 0);
}

fn registerTorrent(
    el: *EL_SimIO,
    session: *const Session,
    pt: *PieceTracker,
    fds: []const posix.fd_t,
) !u32 {
    return try el.addTorrent(session, pt, fds, @as([20]u8, @splat(0)));
}

test "submitTorrentSync: clean torrent (dirty=0, no force) is no-op" {
    const allocator = std.testing.allocator;

    var el = try buildEventLoop(allocator);
    defer el.deinit();

    var tmp = fs.tmpDir(.{});
    defer tmp.cleanup();
    const target_root = try tmp.dir.realpathAlloc(allocator, ".");
    defer allocator.free(target_root);

    const session = try Session.load(allocator, single_piece_torrent, target_root);
    defer session.deinit(allocator);

    var resume_pieces = try Bitfield.init(allocator, session.pieceCount());
    defer resume_pieces.deinit(allocator);

    var pt = try PieceTracker.init(
        allocator,
        session.pieceCount(),
        session.layout.piece_length,
        session.totalSize(),
        &resume_pieces,
        0,
    );
    defer pt.deinit(allocator);

    const fds = [_]posix.fd_t{42};
    const tid = try registerTorrent(&el, &session, &pt, &fds);

    const tc = el.getTorrentContext(tid).?;
    try std.testing.expectEqual(@as(u32, 0), tc.dirty_writes_since_sync);
    try std.testing.expect(!tc.sync_in_flight);

    el.submitTorrentSync(tid, false);

    // Clean + non-forced => no submission.
    try std.testing.expect(!tc.sync_in_flight);
    try std.testing.expectEqual(@as(u32, 0), tc.dirty_writes_since_sync);
}

test "submitTorrentSync: dirty torrent submits fsync per non-skipped fd" {
    const allocator = std.testing.allocator;

    var el = try buildEventLoop(allocator);
    defer el.deinit();

    var tmp = fs.tmpDir(.{});
    defer tmp.cleanup();
    const target_root = try tmp.dir.realpathAlloc(allocator, ".");
    defer allocator.free(target_root);

    const session = try Session.load(allocator, single_piece_torrent, target_root);
    defer session.deinit(allocator);

    var resume_pieces = try Bitfield.init(allocator, session.pieceCount());
    defer resume_pieces.deinit(allocator);

    var pt = try PieceTracker.init(
        allocator,
        session.pieceCount(),
        session.layout.piece_length,
        session.totalSize(),
        &resume_pieces,
        0,
    );
    defer pt.deinit(allocator);

    // Two fds, one skipped (fd == -1). Only the live one should fsync.
    const fds = [_]posix.fd_t{ 42, -1 };
    const tid = try registerTorrent(&el, &session, &pt, &fds);

    const tc = el.getTorrentContext(tid).?;
    tc.dirty_writes_since_sync = 7;

    el.submitTorrentSync(tid, false);
    // Sweep is in flight until SimIO's scheduled fsync CQE lands.
    try std.testing.expect(tc.sync_in_flight);

    // Tick the ring until the fsync CQE drains.
    var ticks: u32 = 0;
    while (ticks < 64 and tc.sync_in_flight) : (ticks += 1) {
        el.io.tick(1) catch {};
    }
    try std.testing.expect(!tc.sync_in_flight);
    // Snapshot of 7 subtracted from dirty count of 7 → 0.
    try std.testing.expectEqual(@as(u32, 0), tc.dirty_writes_since_sync);
}

test "submitTorrentSync: writes during sweep stay dirty for next pass" {
    const allocator = std.testing.allocator;

    var el = try buildEventLoop(allocator);
    defer el.deinit();

    var tmp = fs.tmpDir(.{});
    defer tmp.cleanup();
    const target_root = try tmp.dir.realpathAlloc(allocator, ".");
    defer allocator.free(target_root);

    const session = try Session.load(allocator, single_piece_torrent, target_root);
    defer session.deinit(allocator);

    var resume_pieces = try Bitfield.init(allocator, session.pieceCount());
    defer resume_pieces.deinit(allocator);

    var pt = try PieceTracker.init(
        allocator,
        session.pieceCount(),
        session.layout.piece_length,
        session.totalSize(),
        &resume_pieces,
        0,
    );
    defer pt.deinit(allocator);

    const fds = [_]posix.fd_t{42};
    const tid = try registerTorrent(&el, &session, &pt, &fds);

    const tc = el.getTorrentContext(tid).?;
    tc.dirty_writes_since_sync = 3;

    el.submitTorrentSync(tid, false);
    try std.testing.expect(tc.sync_in_flight);

    // Simulate two fresh writes landing while the sweep is still in
    // flight. The snapshot was 3; new dirty count is 5; after drain
    // it should be 2 (saturating subtract).
    tc.dirty_writes_since_sync += 2;

    var ticks: u32 = 0;
    while (ticks < 64 and tc.sync_in_flight) : (ticks += 1) {
        el.io.tick(1) catch {};
    }
    try std.testing.expectEqual(@as(u32, 2), tc.dirty_writes_since_sync);
}

test "submitTorrentSync: resume completion rows wait for successful durability barrier" {
    const allocator = std.testing.allocator;

    var el = try buildEventLoop(allocator);
    defer el.deinit();

    var tmp = fs.tmpDir(.{});
    defer tmp.cleanup();
    const target_root = try tmp.dir.realpathAlloc(allocator, ".");
    defer allocator.free(target_root);

    const session = try Session.load(allocator, single_piece_torrent, target_root);
    defer session.deinit(allocator);

    var resume_pieces = try Bitfield.init(allocator, session.pieceCount());
    defer resume_pieces.deinit(allocator);

    var pt = try PieceTracker.init(
        allocator,
        session.pieceCount(),
        session.layout.piece_length,
        session.totalSize(),
        &resume_pieces,
        0,
    );
    defer pt.deinit(allocator);

    const fds = [_]posix.fd_t{42};
    const tid = try registerTorrent(&el, &session, &pt, &fds);

    try el.markPieceAwaitingDurability(tid, 0);
    try el.markPieceAwaitingDurability(tid, 1);

    var durable = std.ArrayList(u32).empty;
    defer durable.deinit(allocator);

    try el.drainDurableResumePieces(tid, allocator, &durable);
    try std.testing.expectEqual(@as(usize, 0), durable.items.len);

    el.submitTorrentSync(tid, false);
    try std.testing.expect(el.getTorrentContext(tid).?.sync_in_flight);

    // This completion lands after the sweep was submitted. It must stay
    // dirty and must not be exposed to resume persistence with the first
    // barrier's pieces.
    try el.markPieceAwaitingDurability(tid, 2);

    var ticks: u32 = 0;
    while (ticks < 64 and el.getTorrentContext(tid).?.sync_in_flight) : (ticks += 1) {
        el.io.tick(1) catch {};
    }

    try std.testing.expectEqual(@as(u32, 1), el.getTorrentContext(tid).?.dirty_writes_since_sync);

    try el.drainDurableResumePieces(tid, allocator, &durable);
    try std.testing.expectEqualSlices(u32, &[_]u32{ 0, 1 }, durable.items);

    durable.clearRetainingCapacity();
    try el.drainDurableResumePieces(tid, allocator, &durable);
    try std.testing.expectEqual(@as(usize, 0), durable.items.len);

    el.submitTorrentSync(tid, false);
    ticks = 0;
    while (ticks < 64 and el.getTorrentContext(tid).?.sync_in_flight) : (ticks += 1) {
        el.io.tick(1) catch {};
    }

    try std.testing.expectEqual(@as(u32, 0), el.getTorrentContext(tid).?.dirty_writes_since_sync);
    try el.drainDurableResumePieces(tid, allocator, &durable);
    try std.testing.expectEqualSlices(u32, &[_]u32{2}, durable.items);
}

test "submitTorrentSync: idempotent when sweep already in flight" {
    const allocator = std.testing.allocator;

    var el = try buildEventLoop(allocator);
    defer el.deinit();

    var tmp = fs.tmpDir(.{});
    defer tmp.cleanup();
    const target_root = try tmp.dir.realpathAlloc(allocator, ".");
    defer allocator.free(target_root);

    const session = try Session.load(allocator, single_piece_torrent, target_root);
    defer session.deinit(allocator);

    var resume_pieces = try Bitfield.init(allocator, session.pieceCount());
    defer resume_pieces.deinit(allocator);

    var pt = try PieceTracker.init(
        allocator,
        session.pieceCount(),
        session.layout.piece_length,
        session.totalSize(),
        &resume_pieces,
        0,
    );
    defer pt.deinit(allocator);

    const fds = [_]posix.fd_t{42};
    const tid = try registerTorrent(&el, &session, &pt, &fds);

    const tc = el.getTorrentContext(tid).?;
    tc.dirty_writes_since_sync = 3;

    el.submitTorrentSync(tid, false);
    try std.testing.expect(tc.sync_in_flight);

    // Second call while sweep in flight: must be a no-op.
    el.submitTorrentSync(tid, false);
    try std.testing.expect(tc.sync_in_flight);

    var ticks: u32 = 0;
    while (ticks < 64 and tc.sync_in_flight) : (ticks += 1) {
        el.io.tick(1) catch {};
    }
    try std.testing.expectEqual(@as(u32, 0), tc.dirty_writes_since_sync);
}

test "submitTorrentSync: force_even_if_clean fsyncs a clean torrent" {
    const allocator = std.testing.allocator;

    var el = try buildEventLoop(allocator);
    defer el.deinit();

    var tmp = fs.tmpDir(.{});
    defer tmp.cleanup();
    const target_root = try tmp.dir.realpathAlloc(allocator, ".");
    defer allocator.free(target_root);

    const session = try Session.load(allocator, single_piece_torrent, target_root);
    defer session.deinit(allocator);

    var resume_pieces = try Bitfield.init(allocator, session.pieceCount());
    defer resume_pieces.deinit(allocator);

    var pt = try PieceTracker.init(
        allocator,
        session.pieceCount(),
        session.layout.piece_length,
        session.totalSize(),
        &resume_pieces,
        0,
    );
    defer pt.deinit(allocator);

    const fds = [_]posix.fd_t{42};
    const tid = try registerTorrent(&el, &session, &pt, &fds);

    const tc = el.getTorrentContext(tid).?;
    try std.testing.expectEqual(@as(u32, 0), tc.dirty_writes_since_sync);

    el.submitTorrentSync(tid, true);
    try std.testing.expect(tc.sync_in_flight);

    var ticks: u32 = 0;
    while (ticks < 64 and tc.sync_in_flight) : (ticks += 1) {
        el.io.tick(1) catch {};
    }
    try std.testing.expect(!tc.sync_in_flight);
    try std.testing.expectEqual(@as(u32, 0), tc.dirty_writes_since_sync);
}

test "submitShutdownSync: returns count of dirty torrents" {
    const allocator = std.testing.allocator;

    var el = try buildEventLoop(allocator);
    defer el.deinit();

    var tmp = fs.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realpathAlloc(allocator, ".");
    defer allocator.free(root);

    const sess = try Session.load(allocator, single_piece_torrent, root);
    defer sess.deinit(allocator);

    var bf = try Bitfield.init(allocator, sess.pieceCount());
    defer bf.deinit(allocator);

    var pt = try PieceTracker.init(allocator, sess.pieceCount(), sess.layout.piece_length, sess.totalSize(), &bf, 0);
    defer pt.deinit(allocator);

    const fds = [_]posix.fd_t{10};
    const tid = try registerTorrent(&el, &sess, &pt, &fds);

    // No dirty torrents → submitShutdownSync returns 0.
    try std.testing.expectEqual(@as(u32, 0), el.submitShutdownSync());
    try std.testing.expect(!el.anySyncInFlight());

    // Mark dirty → submitShutdownSync returns 1, sweep is in flight.
    el.getTorrentContext(tid).?.dirty_writes_since_sync = 4;
    try std.testing.expectEqual(@as(u32, 1), el.submitShutdownSync());
    try std.testing.expect(el.anySyncInFlight());

    var ticks: u32 = 0;
    while (ticks < 64 and el.anySyncInFlight()) : (ticks += 1) {
        el.io.tick(1) catch {};
    }
    try std.testing.expect(!el.anySyncInFlight());
    try std.testing.expectEqual(@as(u32, 0), el.getTorrentContext(tid).?.dirty_writes_since_sync);
}

test "submitTorrentSync: all-skipped fds (fd == -1) is no-op" {
    const allocator = std.testing.allocator;

    var el = try buildEventLoop(allocator);
    defer el.deinit();

    var tmp = fs.tmpDir(.{});
    defer tmp.cleanup();
    const target_root = try tmp.dir.realpathAlloc(allocator, ".");
    defer allocator.free(target_root);

    const session = try Session.load(allocator, single_piece_torrent, target_root);
    defer session.deinit(allocator);

    var resume_pieces = try Bitfield.init(allocator, session.pieceCount());
    defer resume_pieces.deinit(allocator);

    var pt = try PieceTracker.init(
        allocator,
        session.pieceCount(),
        session.layout.piece_length,
        session.totalSize(),
        &resume_pieces,
        0,
    );
    defer pt.deinit(allocator);

    // Every file skipped (do_not_download).
    const fds = [_]posix.fd_t{ -1, -1 };
    const tid = try registerTorrent(&el, &session, &pt, &fds);

    const tc = el.getTorrentContext(tid).?;
    tc.dirty_writes_since_sync = 5; // pretend a write completed before priorities flipped

    el.submitTorrentSync(tid, false);
    // No live fds → no fsync submitted → no in-flight sweep.
    try std.testing.expect(!tc.sync_in_flight);
}

test "submitTorrentSync: missing torrent_id is no-op" {
    const allocator = std.testing.allocator;

    var el = try buildEventLoop(allocator);
    defer el.deinit();

    // No torrents registered.
    el.submitTorrentSync(999, true);
    try std.testing.expect(!el.anySyncInFlight());
    try std.testing.expectEqual(@as(u32, 0), el.submitShutdownSync());
}

test "sync_timer_interval_ms default is 30 seconds" {
    const allocator = std.testing.allocator;

    var el = try buildEventLoop(allocator);
    defer el.deinit();

    try std.testing.expectEqual(@as(u64, 30_000), el.sync_timer_interval_ms);
    try std.testing.expect(!el.sync_timer_armed);
}

const SyncedPieces = struct {
    count: usize = 0,

    fn onSynced(owner: *anyopaque, pieces: []const u32) void {
        const self: *SyncedPieces = @ptrCast(@alignCast(owner));
        self.count += pieces.len;
    }
};

/// Remove a torrent while a sweep runs, and count the pieces that the last sync
/// reports.
fn countLastSynced(options: struct { earlier_fails: bool = false, last_fails: bool = false, cancel: bool = false }) !usize {
    const allocator = std.testing.allocator;
    var el = try buildEventLoop(allocator);
    defer el.deinit();
    const session = try Session.load(allocator, single_piece_torrent, "/unused");
    defer session.deinit(allocator);
    var no_pieces = try Bitfield.init(allocator, session.pieceCount());
    defer no_pieces.deinit(allocator);
    var pt = try PieceTracker.init(allocator, session.pieceCount(), session.layout.piece_length, session.totalSize(), &no_pieces, 0);
    defer pt.deinit(allocator);
    const tid = try registerTorrent(&el, &session, &pt, &.{ 42, -1, 43 });
    try el.markPieceAwaitingDurability(tid, 0);

    el.io.config.faults.fsync_error_probability = if (options.earlier_fails) 1 else 0;
    el.submitTorrentSync(tid, false);
    try el.markPieceAwaitingDurability(tid, 1);
    var synced: SyncedPieces = .{};
    try el.startLastSync(tid, &synced, SyncedPieces.onSynced);
    el.removeTorrent(tid);
    if (options.cancel) el.cancelLastSync(&synced);
    el.io.config.faults.fsync_error_probability = if (options.last_fails) 1 else 0;
    for (0..64) |_| {
        if (!el.anySyncInFlight()) break;
        try el.io.tick(1);
    } else return error.SyncNeverEnds;
    try std.testing.expectEqual(0, el.last_syncs.items.len);
    return synced.count;
}

test "the last sync of a removed torrent reports its pieces only if no sync failed" {
    try std.testing.expectEqual(2, try countLastSynced(.{}));
    // The kernel reports a lost write once. Here the sweep before took the error.
    try std.testing.expectEqual(0, try countLastSynced(.{ .earlier_fails = true }));
    try std.testing.expectEqual(0, try countLastSynced(.{ .last_fails = true }));
    try std.testing.expectEqual(0, try countLastSynced(.{ .cancel = true }));
}

test "periodic sync watchdog timeout never publishes durable pieces" {
    const allocator = std.testing.allocator;
    var el = try buildEventLoop(allocator);
    defer el.deinit();
    const session = try Session.load(allocator, single_piece_torrent, "/unused");
    defer session.deinit(allocator);
    var no_pieces = try Bitfield.init(allocator, session.pieceCount());
    defer no_pieces.deinit(allocator);
    var pt = try PieceTracker.init(allocator, session.pieceCount(), session.layout.piece_length, session.totalSize(), &no_pieces, 0);
    defer pt.deinit(allocator);
    const tid = try registerTorrent(&el, &session, &pt, &.{42});
    const tc = el.getTorrentContext(tid).?;
    tc.dirty_writes_since_sync = 1;
    try el.markPieceAwaitingDurability(tid, 0);

    el.io.config.hostility = .none;
    el.io.config.faults.fsync_latency_ns = 10 * std.time.ns_per_s;
    el.io.config.faults.uncancellable_disk = true;
    el.clock = event_loop_mod.Clock.simAtMs(1_000);
    el.disk_watchdog.timeout_ms = 1_000;

    el.submitTorrentSync(tid, false);
    try std.testing.expect(tc.sync_in_flight);
    try std.testing.expectEqual(@as(usize, 1), el.disk_watchdog.active_count);

    el.clock.advanceNs(1_000 * std.time.ns_per_ms);
    try el.tick();
    try std.testing.expectEqual(error.DiskIoTimeout, tc.disk.failure.?.err);
    // Physical completion is still pending, so the sync and its context stay.
    try std.testing.expect(tc.sync_in_flight);
    try std.testing.expectEqual(@as(usize, 1), el.disk_watchdog.expired_pending);

    var durable = std.ArrayList(u32).empty;
    defer durable.deinit(allocator);
    try el.drainDurableResumePieces(tid, allocator, &durable);
    try std.testing.expectEqual(@as(usize, 0), durable.items.len);

    // The late fsync success must end with DiskIoTimeout and publish nothing.
    try el.io.advance(10 * std.time.ns_per_s);
    try std.testing.expect(!tc.sync_in_flight);
    try std.testing.expectEqual(@as(usize, 0), el.disk_watchdog.expired_pending);
    try std.testing.expectEqual(@as(usize, 0), el.disk_watchdog.cancels_in_flight);
    try el.drainDurableResumePieces(tid, allocator, &durable);
    try std.testing.expectEqual(@as(usize, 0), durable.items.len);
    try std.testing.expectEqual(@as(usize, 1), tc.pending_resume_durability.items.len);
}

test "detached last sync watchdog timeout never reports its pieces" {
    const allocator = std.testing.allocator;
    var el = try buildEventLoop(allocator);
    defer el.deinit();
    const session = try Session.load(allocator, single_piece_torrent, "/unused");
    defer session.deinit(allocator);
    var no_pieces = try Bitfield.init(allocator, session.pieceCount());
    defer no_pieces.deinit(allocator);
    var pt = try PieceTracker.init(allocator, session.pieceCount(), session.layout.piece_length, session.totalSize(), &no_pieces, 0);
    defer pt.deinit(allocator);
    const tid = try registerTorrent(&el, &session, &pt, &.{42});
    try el.markPieceAwaitingDurability(tid, 0);

    el.io.config.hostility = .none;
    el.io.config.faults.fsync_latency_ns = 10 * std.time.ns_per_s;
    el.io.config.faults.uncancellable_disk = true;
    el.clock = event_loop_mod.Clock.simAtMs(1_000);
    el.disk_watchdog.timeout_ms = 1_000;

    var synced: SyncedPieces = .{};
    try el.startLastSync(tid, &synced, SyncedPieces.onSynced);
    el.removeTorrent(tid);
    try std.testing.expect(el.anySyncInFlight());

    el.clock.advanceNs(1_000 * std.time.ns_per_ms);
    try el.tick();
    try std.testing.expectEqual(@as(usize, 0), synced.count);
    // The target is still lent to the backend.
    try std.testing.expect(el.anySyncInFlight());
    try std.testing.expectEqual(@as(usize, 1), el.disk_watchdog.expired_pending);

    try el.io.advance(10 * std.time.ns_per_s);
    try std.testing.expect(!el.anySyncInFlight());
    try std.testing.expectEqual(@as(usize, 0), synced.count);
    try std.testing.expectEqual(@as(usize, 0), el.last_syncs.items.len);
    try std.testing.expectEqual(@as(usize, 0), el.disk_watchdog.expired_pending);
}

test "a last sync waiting behind a timed-out periodic sweep finalizes without another fsync" {
    const allocator = std.testing.allocator;
    var el = try buildEventLoop(allocator);
    defer el.deinit();
    const session = try Session.load(allocator, single_piece_torrent, "/unused");
    defer session.deinit(allocator);
    var no_pieces = try Bitfield.init(allocator, session.pieceCount());
    defer no_pieces.deinit(allocator);
    var pt = try PieceTracker.init(allocator, session.pieceCount(), session.layout.piece_length, session.totalSize(), &no_pieces, 0);
    defer pt.deinit(allocator);
    const tid = try registerTorrent(&el, &session, &pt, &.{42});
    try el.markPieceAwaitingDurability(tid, 0);

    el.io.config.hostility = .none;
    el.io.config.faults.fsync_latency_ns = 10 * std.time.ns_per_s;
    el.io.config.faults.uncancellable_disk = true;
    el.clock = event_loop_mod.Clock.simAtMs(1_000);
    el.disk_watchdog.timeout_ms = 1_000;

    el.submitTorrentSync(tid, false);
    try std.testing.expectEqual(@as(usize, 1), el.syncing_torrents.items.len);
    var synced: SyncedPieces = .{};
    try el.startLastSync(tid, &synced, SyncedPieces.onSynced);
    try std.testing.expectEqual(@as(usize, 1), el.last_syncs.items.len);
    try std.testing.expect(el.last_syncs.items[0].waiting);
    el.removeTorrent(tid);

    el.clock.advanceNs(1_000 * std.time.ns_per_ms);
    try el.tick();
    try std.testing.expect(el.anySyncInFlight());
    try std.testing.expectEqual(@as(usize, 1), el.disk_watchdog.expired_pending);

    // The timed-out periodic sweep ends with DiskIoTimeout. The waiting last
    // sync must fail closed instead of submitting a second fsync.
    try el.io.advance(10 * std.time.ns_per_s);
    try std.testing.expect(!el.anySyncInFlight());
    try std.testing.expectEqual(@as(usize, 0), el.last_syncs.items.len);
    try std.testing.expectEqual(@as(usize, 0), synced.count);
    try std.testing.expectEqual(@as(usize, 0), el.disk_watchdog.active_count);
    try std.testing.expectEqual(@as(usize, 0), el.disk_watchdog.expired_pending);
}
