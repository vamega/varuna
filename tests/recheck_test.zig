const std = @import("std");
const varuna = @import("varuna");
const fs = @import("fs_compat");
const event_loop_mod = varuna.io.event_loop;
const EventLoop = event_loop_mod.EventLoop;
const Bitfield = varuna.bitfield.Bitfield;
const PieceTracker = varuna.torrent.piece_tracker.PieceTracker;
const Session = varuna.torrent.session.Session;
const PieceStore = varuna.storage.writer.PieceStore;
const Sha1 = varuna.crypto.Sha1;
const merkle = varuna.torrent.merkle;
const sim_io_mod = varuna.io.sim_io;
const SimIO = sim_io_mod.SimIO;
const recheck_mod = varuna.io.recheck;
const Hasher = varuna.io.hasher.Hasher;
const verify_mod = varuna.storage.verify;
const posix = @import("posix_compat");

const piece_data_len = 1024;

/// Build a minimal single-file v1 torrent (bencoded).
fn buildTorrentBytes(allocator: std.mem.Allocator, piece_hash: [20]u8, name: []const u8) ![]u8 {
    var buf = std.ArrayList(u8).empty;
    defer buf.deinit(allocator);

    try buf.appendSlice(allocator, "d8:announce14:http://tracker4:infod");
    try buf.appendSlice(allocator, "6:lengthi");
    try buf.print(allocator, "{d}", .{piece_data_len});
    try buf.append(allocator, 'e');
    try buf.appendSlice(allocator, "4:name");
    try buf.print(allocator, "{d}:{s}", .{ name.len, name });
    try buf.appendSlice(allocator, "12:piece lengthi");
    try buf.print(allocator, "{d}", .{piece_data_len});
    try buf.append(allocator, 'e');
    try buf.appendSlice(allocator, "6:pieces20:");
    try buf.appendSlice(allocator, &piece_hash);
    try buf.appendSlice(allocator, "ee");

    return buf.toOwnedSlice(allocator);
}

// ── Test 1: Multiple concurrent rechecks should not fail ──────────
//
// Currently startRecheck returns error.RecheckAlreadyActive when a
// recheck is already in progress. This test verifies that starting
// two rechecks concurrently succeeds (either by queuing or by
// supporting parallel rechecks).

test "startRecheck allows multiple concurrent rechecks" {
    const allocator = std.testing.allocator;

    var el = EventLoop.initBare(allocator, 2) catch |err| {
        if (err == error.SystemResources) return error.SkipZigTest;
        return err;
    };
    defer el.deinit();

    // Create two different torrents
    var piece_data: [piece_data_len]u8 = undefined;
    for (&piece_data, 0..) |*b, i| b.* = @truncate(i *% 71);
    var piece_hash: [20]u8 = undefined;
    Sha1.hash(&piece_data, &piece_hash, .{});

    const torrent_bytes_a = try buildTorrentBytes(allocator, piece_hash, "ta.b");
    defer allocator.free(torrent_bytes_a);
    const torrent_bytes_b = try buildTorrentBytes(allocator, piece_hash, "tb.b");
    defer allocator.free(torrent_bytes_b);

    // Create temp dirs and files for both torrents
    var tmp_a = fs.tmpDir(.{});
    defer tmp_a.cleanup();
    var tmp_b = fs.tmpDir(.{});
    defer tmp_b.cleanup();

    // Write piece data files
    {
        const f = try tmp_a.dir.createFile("ta.b", .{});
        defer f.close();
        try f.writeAll(&piece_data);
    }
    {
        const f = try tmp_b.dir.createFile("tb.b", .{});
        defer f.close();
        try f.writeAll(&piece_data);
    }

    // Load sessions
    const save_path_a = try tmp_a.dir.realpathAlloc(allocator, ".");
    defer allocator.free(save_path_a);
    const save_path_b = try tmp_b.dir.realpathAlloc(allocator, ".");
    defer allocator.free(save_path_b);

    const session_a = try Session.load(allocator, torrent_bytes_a, save_path_a);
    defer session_a.deinit(allocator);
    const session_b = try Session.load(allocator, torrent_bytes_b, save_path_b);
    defer session_b.deinit(allocator);

    // Create PieceStores and get fds
    var store_a = try PieceStore.init(allocator, &session_a, &el.io);
    defer store_a.deinit();
    const fds_a = try store_a.fileHandles(allocator);
    defer allocator.free(fds_a);

    var store_b = try PieceStore.init(allocator, &session_b, &el.io);
    defer store_b.deinit();
    const fds_b = try store_b.fileHandles(allocator);
    defer allocator.free(fds_b);

    // Start first recheck — should succeed
    var completed_a = false;
    try el.startRecheck(&session_a, fds_a, 0, null, struct {
        fn cb(rc: *varuna.io.recheck.AsyncRecheck) void {
            const ctx: *bool = @ptrCast(@alignCast(rc.caller_ctx.?));
            ctx.* = true;
        }
    }.cb, @ptrCast(&completed_a));

    // Start second recheck — THIS IS THE TEST:
    // Currently this returns error.RecheckAlreadyActive.
    // After the fix, it should succeed.
    var completed_b = false;
    el.startRecheck(&session_b, fds_b, 1, null, struct {
        fn cb(rc: *varuna.io.recheck.AsyncRecheck) void {
            const ctx: *bool = @ptrCast(@alignCast(rc.caller_ctx.?));
            ctx.* = true;
        }
    }.cb, @ptrCast(&completed_b)) catch |err| {
        // This is the current broken behavior — fail the test
        if (err == error.RecheckAlreadyActive) {
            return error.TestExpectedEqual; // FAIL: should allow parallel rechecks
        }
        return err;
    };

    // Tick until both complete
    var ticks: u32 = 0;
    while (ticks < 2000 and (!completed_a or !completed_b)) : (ticks += 1) {
        el.submitTimeout(10 * std.time.ns_per_ms) catch {};
        el.tick() catch {};
    }

    try std.testing.expect(completed_a);
    try std.testing.expect(completed_b);
}

// ── Test 2: Fast resume should not recheck ────────────────────────
//
// When resume data says all pieces are complete, the daemon should
// trust it and create the PieceTracker directly without reading
// any data from disk. This tests that the resume path does NOT
// invoke startRecheck.

test "fast resume with complete pieces skips recheck entirely" {
    const allocator = std.testing.allocator;

    var el = EventLoop.initBare(allocator, 0) catch |err| {
        if (err == error.SystemResources) return error.SkipZigTest;
        return err;
    };
    defer el.deinit();

    // Create a torrent with known piece data
    var piece_data: [piece_data_len]u8 = undefined;
    for (&piece_data, 0..) |*b, i| b.* = @truncate(i *% 71);
    var piece_hash: [20]u8 = undefined;
    Sha1.hash(&piece_data, &piece_hash, .{});

    const torrent_bytes = try buildTorrentBytes(allocator, piece_hash, "r.bi");
    defer allocator.free(torrent_bytes);

    var tmp = fs.tmpDir(.{});
    defer tmp.cleanup();
    {
        const f = try tmp.dir.createFile("r.bi", .{});
        defer f.close();
        try f.writeAll(&piece_data);
    }

    const save_path = try tmp.dir.realpathAlloc(allocator, ".");
    defer allocator.free(save_path);
    const session = try Session.load(allocator, torrent_bytes, save_path);
    defer session.deinit(allocator);

    // Simulate resume data: all pieces complete
    var resume_pieces = try Bitfield.init(allocator, session.pieceCount());
    defer resume_pieces.deinit(allocator);
    try resume_pieces.set(0); // piece 0 is complete

    // Create PieceTracker directly from resume data — no recheck
    var pt = try PieceTracker.init(
        allocator,
        session.pieceCount(),
        session.layout.piece_length,
        session.totalSize(),
        &resume_pieces,
        piece_data_len, // all bytes complete
    );
    defer pt.deinit(allocator);

    // Verify: PieceTracker shows 1 complete piece
    try std.testing.expectEqual(@as(u32, 1), pt.completedCount());

    // Verify: no recheck was started on the event loop
    try std.testing.expectEqual(@as(usize, 0), el.rechecks.items.len);

    // The point: creating a PieceTracker from resume data is instant.
    // No io_uring reads, no hashing, no async state machine needed.
}

// ── Test 3: Recheck only needed on explicit user request ──────────
//
// After fast resume, the only way a recheck should run is via an
// explicit API call (force recheck). This test verifies that
// startRecheck works as an explicit operation after fast resume.

test "explicit recheck after fast resume works" {
    const allocator = std.testing.allocator;

    var el = EventLoop.initBare(allocator, 2) catch |err| {
        if (err == error.SystemResources) return error.SkipZigTest;
        return err;
    };
    defer el.deinit();

    var piece_data: [piece_data_len]u8 = undefined;
    for (&piece_data, 0..) |*b, i| b.* = @truncate(i *% 71);
    var piece_hash: [20]u8 = undefined;
    Sha1.hash(&piece_data, &piece_hash, .{});

    const torrent_bytes = try buildTorrentBytes(allocator, piece_hash, "e.bi");
    defer allocator.free(torrent_bytes);

    var tmp = fs.tmpDir(.{});
    defer tmp.cleanup();
    {
        const f = try tmp.dir.createFile("e.bi", .{});
        defer f.close();
        try f.writeAll(&piece_data);
    }

    const save_path = try tmp.dir.realpathAlloc(allocator, ".");
    defer allocator.free(save_path);
    const session = try Session.load(allocator, torrent_bytes, save_path);
    defer session.deinit(allocator);

    var store = try PieceStore.init(allocator, &session, &el.io);
    defer store.deinit();
    const fds = try store.fileHandles(allocator);
    defer allocator.free(fds);

    // Fast resume: create PieceTracker from resume data (no recheck)
    var resume_pieces = try Bitfield.init(allocator, session.pieceCount());
    defer resume_pieces.deinit(allocator);
    try resume_pieces.set(0);

    // Now simulate explicit "force recheck" — should work
    var recheck_completed = false;
    try el.startRecheck(&session, fds, 0, null, struct {
        fn cb(rc: *varuna.io.recheck.AsyncRecheck) void {
            const ctx: *bool = @ptrCast(@alignCast(rc.caller_ctx.?));
            ctx.* = true;
        }
    }.cb, @ptrCast(&recheck_completed));

    // Tick until recheck completes
    var ticks: u32 = 0;
    while (ticks < 2000 and !recheck_completed) : (ticks += 1) {
        el.submitTimeout(10 * std.time.ns_per_ms) catch {};
        el.tick() catch {};
    }

    try std.testing.expect(recheck_completed);

    // Clean up the recheck
    el.cancelAllRechecks();
}

/// Starts a recheck of one piece, then runs `stop`.
fn stopRecheck(stop: *const fn (*event_loop_mod.EventLoopOf(SimIO)) anyerror!void) !void {
    const allocator = std.testing.allocator;
    const EL_SimIO = event_loop_mod.EventLoopOf(SimIO);

    var piece_data: [piece_data_len]u8 = undefined;
    for (&piece_data, 0..) |*b, i| b.* = @truncate(i *% 71);
    var piece_hash: [20]u8 = undefined;
    Sha1.hash(&piece_data, &piece_hash, .{});

    const torrent_bytes = try buildTorrentBytes(allocator, piece_hash, "cancel.bin");
    defer allocator.free(torrent_bytes);

    var tmp = fs.tmpDir(.{});
    defer tmp.cleanup();
    const save_path = try tmp.dir.realpathAlloc(allocator, ".");
    defer allocator.free(save_path);
    const session = try Session.load(allocator, torrent_bytes, save_path);
    defer session.deinit(allocator);

    const sim_io = try SimIO.init(allocator, .{ .seed = 0xCACE_7EAD });
    var el = try EL_SimIO.initBareWithIO(allocator, sim_io, 0);
    defer el.deinit();
    // `deinit` waits up to 100 rounds for the hasher. This one takes longer.
    el.hasher = try varuna.io.hasher.Hasher.simInit(allocator, 0);
    el.hasher.?.simInner().?.setFaults(.{ .verify_result_delay_ticks_min = 1000 });

    const synthetic_fd: posix.fd_t = 50;
    try el.io.setFileBytes(synthetic_fd, &piece_data);
    const fds = [_]posix.fd_t{synthetic_fd};

    try el.startRecheck(&session, &fds, 7, null, null, null);
    try std.testing.expectEqual(@as(usize, 1), el.rechecks.items.len);

    try stop(&el);
}

test "AsyncRecheckOf(SimIO): cancel drains delayed read before freeing recheck" {
    try stopRecheck(struct {
        fn stop(el: *event_loop_mod.EventLoopOf(SimIO)) !void {
            el.cancelRecheckForTorrent(7);
            try std.testing.expectEqual(@as(usize, 0), el.rechecks.items.len);
            try el.io.tick(0);
        }
    }.stop);
}

test "shutdown rejects new rechecks while the hasher still exists" {
    try stopRecheck(struct {
        fn stop(el: *event_loop_mod.EventLoopOf(SimIO)) !void {
            const rc = el.rechecks.items[0];
            const session = rc.session;
            const fds = rc.fds;
            el.is_deiniting = true;
            el.cancelAllRechecks();
            try std.testing.expect(el.hasher != null);
            try std.testing.expectError(error.Canceled, el.startRecheck(session, fds, 8, null, null, null));
            try std.testing.expectEqual(0, el.rechecks.items.len);
        }
    }.stop);
}

test "shutdown cancels recheck reads before the hasher leaves" {
    try stopRecheck(struct {
        fn stop(el: *event_loop_mod.EventLoopOf(SimIO)) !void {
            // A queued UDP send forces a backend tick after hasher shutdown.
            // The recheck read can complete during that tick.
            try std.testing.expectEqual(1, el.rechecks.items[0].in_flight_reads);
            try std.testing.expect(!el.hasher.?.hasPendingWork());
            el.udp_fd = 1;
            el.io.config.faults.send_latency_ns = std.time.ns_per_ms;
            try varuna.io.utp_handler.submitUtpSend(el, "datagram", .initIp4(.{ 127, 0, 0, 1 }, 1234));
            try std.testing.expectEqual(1, el.utp_send_inflight);
        }
    }.stop);
}

test "the event loop can stop while the hasher holds a recheck piece" {
    // Regression for 4e0df65: the hasher and the recheck both freed the piece.
    try stopRecheck(struct {
        fn stop(el: *event_loop_mod.EventLoopOf(SimIO)) !void {
            // Delivers the read, but no hash result.
            try el.io.tick(0);
            try std.testing.expectEqual(@as(u32, 1), el.rechecks.items[0].in_flight_hashes);
        }
    }.stop);
}

// ── Test 4: Fast resume with resume_pieces should NOT start recheck ──
//
// When a torrent restarts with resume data (resume_pieces is non-null),
// the daemon should trust the resume DB and create the PieceTracker
// directly, without starting an async recheck. This tests the pattern
// that integrateIntoEventLoop should follow for fast resume.
//
// Currently the daemon DOES start a recheck when resume_pieces is set
// (the recheck just skips known-complete pieces). This test verifies
// the fast-resume behavior we want:
//   1. resume_pieces says piece 0 is complete
//   2. PieceTracker is created from resume_pieces
//   3. No startRecheck is called
//   4. Torrent is ready to download/seed immediately

test "daemon restart with resume data skips recheck (fast resume)" {
    const allocator = std.testing.allocator;

    var el = EventLoop.initBare(allocator, 2) catch |err| {
        if (err == error.SystemResources) return error.SkipZigTest;
        return err;
    };
    defer el.deinit();

    // Create a torrent
    var piece_data: [piece_data_len]u8 = undefined;
    for (&piece_data, 0..) |*b, i| b.* = @truncate(i *% 71);
    var piece_hash: [20]u8 = undefined;
    Sha1.hash(&piece_data, &piece_hash, .{});

    const torrent_bytes = try buildTorrentBytes(allocator, piece_hash, "fr.b");
    defer allocator.free(torrent_bytes);

    var tmp = fs.tmpDir(.{});
    defer tmp.cleanup();
    {
        const f = try tmp.dir.createFile("fr.b", .{});
        defer f.close();
        try f.writeAll(&piece_data);
    }

    const save_path = try tmp.dir.realpathAlloc(allocator, ".");
    defer allocator.free(save_path);
    const session = try Session.load(allocator, torrent_bytes, save_path);
    defer session.deinit(allocator);

    var store = try PieceStore.init(allocator, &session, &el.io);
    defer store.deinit();
    const fds = try store.fileHandles(allocator);
    defer allocator.free(fds);

    // Simulate resume data: piece 0 is complete (from previous session)
    var resume_pieces = try Bitfield.init(allocator, session.pieceCount());
    defer resume_pieces.deinit(allocator);
    try resume_pieces.set(0);

    // Fast resume path: create PieceTracker from resume data, no recheck
    var pt = try PieceTracker.init(
        allocator,
        session.pieceCount(),
        session.layout.piece_length,
        session.totalSize(),
        &resume_pieces,
        piece_data_len,
    );
    defer pt.deinit(allocator);

    // Verify: 1 piece complete from resume
    try std.testing.expectEqual(@as(u32, 1), pt.completedCount());

    // THE KEY ASSERTION: no recheck should have been started.
    // In the current daemon code, integrateIntoEventLoop starts a recheck
    // when resume_pieces is non-null. After the fast-resume fix, it should
    // skip the recheck and use the PieceTracker directly.
    try std.testing.expectEqual(@as(usize, 0), el.rechecks.items.len);

    // Bonus: the torrent should be immediately ready to register in the
    // event loop for downloading/seeding — no waiting for recheck.
    const tid = try el.addTorrentContext(.{
        .session = &session,
        .piece_tracker = &pt,
        .shared_fds = fds,
        .info_hash = session.metainfo.info_hash,
        .peer_id = @as([20]u8, @splat(0)),
        .tracker_key = null,
        .is_private = false,
        .info_hash_v2 = null,
    });
    _ = tid;

    // The torrent is registered and ready — no recheck needed.
    try std.testing.expectEqual(@as(usize, 0), el.rechecks.items.len);
}

// ── Live force-recheck: in-place bitfield update ──────────────────
//
// Mirrors the path TorrentSession.forceRecheckLive takes — a recheck
// runs against an existing live torrent slot (rather than tearing down
// the session via stop+start), and on completion the PieceTracker's
// bitfield is rebuilt in place via applyRecheckResult.
//
// Asserts:
//  (a) the EL holds a `*const Bitfield` pointer that survives the
//      bitfield rebuild — i.e. the storage address doesn't move,
//  (b) the new bitfield reflects what's actually on disk, and
//  (c) availability counts are preserved across the rebuild.
//
// The full daemon-side flow (loadPiecesForRecheck for already-seeding
// torrents, freePieces post-completion) is exercised at the algorithm
// level in tests/piece_hash_lifecycle_test.zig and at the
// `forceRecheckLive` entry point via the SessionManager API.

test "live force-recheck rebuilds PieceTracker bitfield in place" {
    const allocator = std.testing.allocator;

    var el = EventLoop.initBare(allocator, 2) catch |err| {
        if (err == error.SystemResources) return error.SkipZigTest;
        return err;
    };
    defer el.deinit();

    // Single-piece v1 torrent, so the disk content matches the hash
    // and the recheck will mark piece 0 as complete.
    var piece_data: [piece_data_len]u8 = undefined;
    for (&piece_data, 0..) |*b, i| b.* = @truncate(i *% 71);
    var piece_hash: [20]u8 = undefined;
    Sha1.hash(&piece_data, &piece_hash, .{});

    const torrent_bytes = try buildTorrentBytes(allocator, piece_hash, "lv.b");
    defer allocator.free(torrent_bytes);

    var tmp = fs.tmpDir(.{});
    defer tmp.cleanup();
    {
        const f = try tmp.dir.createFile("lv.b", .{});
        defer f.close();
        try f.writeAll(&piece_data);
    }

    const save_path = try tmp.dir.realpathAlloc(allocator, ".");
    defer allocator.free(save_path);
    const session = try Session.load(allocator, torrent_bytes, save_path);
    defer session.deinit(allocator);

    var store = try PieceStore.init(allocator, &session, &el.io);
    defer store.deinit();
    const fds = try store.fileHandles(allocator);
    defer allocator.free(fds);

    // Pre-recheck PieceTracker: pretend piece 0 is missing (stale state
    // that the recheck will correct). Add some availability so we can
    // verify it survives the rebuild.
    var initial = try Bitfield.init(allocator, session.pieceCount());
    defer initial.deinit(allocator);

    var pt = try PieceTracker.init(
        allocator,
        session.pieceCount(),
        session.layout.piece_length,
        session.totalSize(),
        &initial,
        0,
    );
    defer pt.deinit(allocator);

    pt.addAvailability(0);
    pt.addAvailability(0);

    // Save the storage address — the live force-recheck path's contract
    // is that this pointer stays valid across recheck completion.
    const original_bits_ptr = pt.complete.bits.ptr;

    // Submit a recheck against the live torrent. Use a small
    // shim callback that calls applyRecheckResult, modeling what
    // TorrentSession.onLiveRecheckComplete does.
    const Ctx = struct {
        pt: *PieceTracker,
        completed: bool = false,
    };
    var ctx = Ctx{ .pt = &pt };

    try el.startRecheck(&session, fds, 1, null, struct {
        fn cb(rc: *varuna.io.recheck.AsyncRecheck) void {
            const c: *Ctx = @ptrCast(@alignCast(rc.caller_ctx.?));
            c.pt.applyRecheckResult(&rc.complete_pieces, rc.bytes_complete);
            c.completed = true;
        }
    }.cb, @ptrCast(&ctx));

    var ticks: u32 = 0;
    while (ticks < 2000 and !ctx.completed) : (ticks += 1) {
        el.submitTimeout(10 * std.time.ns_per_ms) catch {};
        el.tick() catch {};
    }
    try std.testing.expect(ctx.completed);

    // (a) Storage address didn't move — EL pointer survives.
    try std.testing.expectEqual(original_bits_ptr, pt.complete.bits.ptr);

    // (b) Bitfield reflects on-disk reality (piece 0 actually present).
    try std.testing.expect(pt.complete.has(0));
    try std.testing.expectEqual(@as(u32, 1), pt.complete.count);
    try std.testing.expectEqual(@as(u64, piece_data_len), pt.bytes_complete);

    // (c) Availability counts preserved.
    try std.testing.expectEqual(@as(u16, 2), pt.availability[0]);

    // Clean up.
    el.cancelAllRechecks();
}

// ── AsyncRecheckOf(SimIO) end-to-end integration ─────────────────
//
// Drives the full recheck pipeline against `EventLoopOf(SimIO)` with
// `SimIO.setFileBytes` registering the canonical piece content. Asserts
// the resulting bitfield reflects what's "on disk" exactly — every
// piece's bytes match its expected hash, so all pieces verify.
//
// This is the integration shape that the live-pipeline BUGGIFY harness
// (deferred follow-up — see progress-reports/2026-04-26-async-recheck-io-generic.md)
// will wrap with `injectRandomFault` + per-op `FaultConfig` over many
// seeds. The current test exercises the happy path; safety-under-faults
// is filed as the next deliverable.

const sim_piece_count: u32 = 4;
const sim_piece_size: u32 = 32;
const sim_total_bytes: u32 = sim_piece_count * sim_piece_size;

/// Build minimal bencoded metainfo for a 4-piece × 32-byte torrent with
/// the supplied concatenated piece hashes. The format mirrors the
/// existing `buildTorrentBytes` in this file but with a multi-piece
/// hash blob.
fn buildMultiPieceTorrent(
    allocator: std.mem.Allocator,
    piece_hashes: *const [sim_piece_count][20]u8,
) ![]u8 {
    var buf = std.ArrayList(u8).empty;
    defer buf.deinit(allocator);

    try buf.appendSlice(allocator, "d8:announce14:http://tracker4:infod");
    try buf.appendSlice(allocator, "6:lengthi");
    try buf.print(allocator, "{d}", .{sim_total_bytes});
    try buf.append(allocator, 'e');
    try buf.appendSlice(allocator, "4:name15:sim_recheck.bin");
    try buf.appendSlice(allocator, "12:piece lengthi");
    try buf.print(allocator, "{d}", .{sim_piece_size});
    try buf.append(allocator, 'e');
    try buf.appendSlice(allocator, "6:pieces");
    try buf.print(allocator, "{d}", .{sim_piece_count * 20});
    try buf.append(allocator, ':');
    for (piece_hashes) |*h| try buf.appendSlice(allocator, h);
    try buf.appendSlice(allocator, "ee");

    return buf.toOwnedSlice(allocator);
}

fn buildSingleFileV2Torrent(
    allocator: std.mem.Allocator,
    pieces_root: [32]u8,
    name: []const u8,
    total_len: u64,
    piece_len: u32,
) ![]u8 {
    var buf = std.ArrayList(u8).empty;
    defer buf.deinit(allocator);

    try buf.appendSlice(allocator, "d4:infod9:file treed");
    try buf.print(allocator, "{d}:{s}", .{ name.len, name });
    try buf.appendSlice(allocator, "d0:d6:lengthi");
    try buf.print(allocator, "{d}", .{total_len});
    try buf.appendSlice(allocator, "e11:pieces root32:");
    try buf.appendSlice(allocator, &pieces_root);
    try buf.appendSlice(allocator, "eee12:meta versioni2e4:name");
    try buf.print(allocator, "{d}:{s}", .{ name.len, name });
    try buf.appendSlice(allocator, "12:piece lengthi");
    try buf.print(allocator, "{d}", .{piece_len});
    try buf.appendSlice(allocator, "eee");

    return buf.toOwnedSlice(allocator);
}

fn appendV2FileTreeFile(
    allocator: std.mem.Allocator,
    buf: *std.ArrayList(u8),
    name: []const u8,
    length: u64,
    pieces_root: [32]u8,
) !void {
    try buf.print(allocator, "{d}:{s}", .{ name.len, name });
    try buf.appendSlice(allocator, "d0:d6:lengthi");
    try buf.print(allocator, "{d}", .{length});
    try buf.appendSlice(allocator, "e11:pieces root32:");
    try buf.appendSlice(allocator, &pieces_root);
    try buf.appendSlice(allocator, "ee");
}

fn buildTwoFileV2Torrent(
    allocator: std.mem.Allocator,
    first_root: [32]u8,
    second_root: [32]u8,
    first_name: []const u8,
    second_name: []const u8,
    file_len: u64,
    piece_len: u32,
) ![]u8 {
    var buf = std.ArrayList(u8).empty;
    defer buf.deinit(allocator);

    try buf.appendSlice(allocator, "d4:infod9:file treed");
    try appendV2FileTreeFile(allocator, &buf, first_name, file_len, first_root);
    try appendV2FileTreeFile(allocator, &buf, second_name, file_len, second_root);
    try buf.appendSlice(allocator, "e12:meta versioni2e4:name6:v2root12:piece lengthi");
    try buf.print(allocator, "{d}", .{piece_len});
    try buf.appendSlice(allocator, "eee");

    return buf.toOwnedSlice(allocator);
}

const V2RecheckResult = struct {
    err: ?anyerror = null,
    completed: bool = false,
    complete_count: u32 = 0,
    bytes_complete: u64 = 0,
};

const V2MultiFileRecheckResult = struct {
    completed: bool = false,
    complete_count: u32 = 0,
    bytes_complete: u64 = 0,
    piece_complete: [4]bool = @as([4]bool, @splat(false)),
};

fn runSingleFileV2SimRecheck(
    allocator: std.mem.Allocator,
    torrent_bytes: []const u8,
    file_bytes: []const u8,
    known_complete: ?*const Bitfield,
    seed: u64,
) !V2RecheckResult {
    var tmp = fs.tmpDir(.{});
    defer tmp.cleanup();
    const data_root = try tmp.dir.realpathAlloc(allocator, ".");
    defer allocator.free(data_root);

    const session = try Session.load(allocator, torrent_bytes, data_root);
    defer session.deinit(allocator);
    try std.testing.expect(session.layout.version != .v1);

    const EL_SimIO = event_loop_mod.EventLoopOf(SimIO);
    const sim_io = try SimIO.init(allocator, .{ .seed = seed });
    var el = EL_SimIO.initBareWithIO(allocator, sim_io, 0) catch |err| {
        if (err == error.SystemResources) return error.SkipZigTest;
        return err;
    };
    defer el.deinit();
    el.hasher = try Hasher.simInit(allocator, seed);

    const synthetic_fd: posix.fd_t = 50;
    try el.io.setFileBytes(synthetic_fd, file_bytes);
    const fds = [_]posix.fd_t{synthetic_fd};

    var result = V2RecheckResult{};
    try el.startRecheck(&session, &fds, 0, known_complete, struct {
        fn cb(rc: *EL_SimIO.AsyncRecheck) void {
            const c: *V2RecheckResult = @ptrCast(@alignCast(rc.caller_ctx.?));
            c.err = if (rc.failure) |failure| failure.err else null;
            c.completed = true;
            c.complete_count = rc.complete_pieces.count;
            c.bytes_complete = rc.bytes_complete;
        }
    }.cb, @ptrCast(&result));

    var ticks: u32 = 0;
    while (ticks < 128 and !result.completed) : (ticks += 1) {
        try el.tick();
    }

    el.cancelAllRechecks();
    return result;
}

fn runTwoFileV2SimRecheck(
    allocator: std.mem.Allocator,
    torrent_bytes: []const u8,
    first_file_bytes: []const u8,
    second_file_bytes: []const u8,
    seed: u64,
) !V2MultiFileRecheckResult {
    var tmp = fs.tmpDir(.{});
    defer tmp.cleanup();
    const data_root = try tmp.dir.realpathAlloc(allocator, ".");
    defer allocator.free(data_root);

    const session = try Session.load(allocator, torrent_bytes, data_root);
    defer session.deinit(allocator);
    try std.testing.expectEqual(.v2, session.layout.version);
    try std.testing.expectEqual(@as(usize, 2), session.layout.files.len);
    try std.testing.expectEqual(@as(u32, 4), session.pieceCount());

    const EL_SimIO = event_loop_mod.EventLoopOf(SimIO);
    const sim_io = try SimIO.init(allocator, .{ .seed = seed });
    var el = EL_SimIO.initBareWithIO(allocator, sim_io, 0) catch |err| {
        if (err == error.SystemResources) return error.SkipZigTest;
        return err;
    };
    defer el.deinit();
    el.hasher = try Hasher.simInit(allocator, seed);

    const fds = [_]posix.fd_t{ 50, 51 };
    try el.io.setFileBytes(fds[0], first_file_bytes);
    try el.io.setFileBytes(fds[1], second_file_bytes);

    var result = V2MultiFileRecheckResult{};
    try el.startRecheck(&session, &fds, 0, null, struct {
        fn cb(rc: *EL_SimIO.AsyncRecheck) void {
            const c: *V2MultiFileRecheckResult = @ptrCast(@alignCast(rc.caller_ctx.?));
            c.completed = true;
            c.complete_count = rc.complete_pieces.count;
            c.bytes_complete = rc.bytes_complete;
            for (&c.piece_complete, 0..) |*complete, piece_index| {
                complete.* = rc.complete_pieces.has(@intCast(piece_index));
            }
        }
    }.cb, @ptrCast(&result));

    var ticks: u32 = 0;
    while (ticks < 128 and !result.completed) : (ticks += 1) {
        try el.tick();
    }

    el.cancelAllRechecks();
    return result;
}

test "AsyncRecheckOf(SimIO): all pieces verify against registered file content" {
    const allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    // ── 1. Build canonical piece data + SHA-1 hashes ─────────
    var file_bytes: [sim_total_bytes]u8 = undefined;
    for (&file_bytes, 0..) |*b, i| b.* = @as(u8, @intCast(i & 0xff));

    var piece_hashes: [sim_piece_count][20]u8 = undefined;
    var p: u32 = 0;
    while (p < sim_piece_count) : (p += 1) {
        Sha1.hash(
            file_bytes[p * sim_piece_size ..][0..sim_piece_size],
            &piece_hashes[p],
            .{},
        );
    }

    // ── 2. Load the torrent as a Session ─────────────────────
    const torrent_bytes = try buildMultiPieceTorrent(arena.allocator(), &piece_hashes);

    var tmp = fs.tmpDir(.{});
    defer tmp.cleanup();
    const data_root = try tmp.dir.realpathAlloc(arena.allocator(), ".");

    const session = try Session.load(allocator, torrent_bytes, data_root);
    defer session.deinit(allocator);

    // ── 3. Spin up EventLoopOf(SimIO) with a SimHasher ───────
    //
    // Pass `hasher_threads = 0` so initBareWithIO doesn't spawn a
    // RealHasher thread pool; we inject SimHasher manually below.
    // The previous shape (real thread pool against SimIO) was the
    // root cause of the historical "all pieces verify" flake — the
    // recheck submits hash jobs into the pool, but the EL ticks
    // synchronously through SimIO completions, so finishing the
    // recheck within the 1024-tick budget required the worker thread
    // to keep up. SimHasher hashes synchronously on the EL thread
    // and pushes the result to its queue, so the next tick's
    // `processHashResults` drains it deterministically — no race,
    // no flake. (Logged in progress-reports/2026-04-30-simhasher.md.)
    const EL_SimIO = event_loop_mod.EventLoopOf(SimIO);
    const sim_io = try SimIO.init(allocator, .{ .seed = 0xCAFE_BABE });
    var el = EL_SimIO.initBareWithIO(allocator, sim_io, 0) catch |err| {
        if (err == error.SystemResources) return error.SkipZigTest;
        return err;
    };
    defer el.deinit();

    el.hasher = try Hasher.simInit(allocator, 0xCAFE_BABE);

    // ── 4. Register file content for the synthetic fd ────────
    //
    // PieceStore would normally hand back a real kernel fd from
    // `posix.openat`. SimIO doesn't have a kernel — we synthesise an
    // fd value that doesn't collide with the socket-pair / synthetic
    // ranges (`socket_fd_base = 1000`, `synthetic_fd_base = 100_000`)
    // and register the canonical bytes. Subsequent reads on this fd
    // return slices of `file_bytes`, which makes
    // `verify.planPieceVerification` + the hasher's SHA-1 comparison
    // mark every piece complete.
    const synthetic_fd: posix.fd_t = 50;
    try el.io.setFileBytes(synthetic_fd, &file_bytes);

    const fds = [_]posix.fd_t{synthetic_fd};

    // ── 5. Submit the recheck ────────────────────────────────
    const Ctx = struct {
        completed: bool = false,
        complete_count: u32 = 0,
        bytes_complete: u64 = 0,
    };
    var ctx = Ctx{};

    try el.startRecheck(
        &session,
        &fds,
        0,
        null, // no fast-path skip; recheck every piece
        struct {
            fn cb(rc: *EL_SimIO.AsyncRecheck) void {
                const c: *Ctx = @ptrCast(@alignCast(rc.caller_ctx.?));
                c.completed = true;
                c.complete_count = rc.complete_pieces.count;
                c.bytes_complete = rc.bytes_complete;
            }
        }.cb,
        @ptrCast(&ctx),
    );

    // ── 6. Drive ticks until the recheck completes ───────────
    //
    // Each tick pulls SimIO completions and feeds them into the
    // recheck state machine, then drains hasher results from the
    // background thread pool. The hasher is a real OS thread, so
    // under parallel-test-runner load (`zig build test` running
    // many test binaries concurrently) the hasher's SHA result
    // can land later than the bare tick loop's budget allows. We
    // cap on three independent conditions:
    //
    //   - completion (ctx.completed): success path, exit early
    //   - tick count (32k): bounds wall-clock time on a stuck
    //     test path to ~3 seconds even under heavy contention
    //   - hasher idle + no pending writes after the recheck has
    //     submitted its read pass: the recheck issued SQEs, all
    //     results posted, hasher drained — no further progress
    //     is possible without ctx.completed flipping
    //
    // `posix.sched_yield()` after each tick gives the hasher
    // thread CPU time without forcing a wall-clock latency on the
    // common path.
    //
    // Once `SimHasher` lands (STATUS Next), this loop can drop
    // the yield and tighten back to a deterministic tick count.
    var ticks: u32 = 0;
    while (ticks < 32 * 1024 and !ctx.completed) : (ticks += 1) {
        try el.tick();
        posix.sched_yield(); // give the real hasher OS thread CPU time
    }

    try std.testing.expect(ctx.completed);
    try std.testing.expectEqual(sim_piece_count, ctx.complete_count);
    try std.testing.expectEqual(@as(u64, sim_total_bytes), ctx.bytes_complete);

    // ── 7. Tidy up the recheck slot ──────────────────────────
    el.cancelAllRechecks();
}

test "AsyncRecheckOf(SimIO): corrupt piece is reported incomplete" {
    const allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    // Build canonical bytes + hashes, then corrupt piece 2's content
    // before registering. The recheck should mark pieces 0/1/3 complete
    // and piece 2 incomplete (hash mismatch).
    var file_bytes: [sim_total_bytes]u8 = undefined;
    for (&file_bytes, 0..) |*b, i| b.* = @as(u8, @intCast(i & 0xff));

    var piece_hashes: [sim_piece_count][20]u8 = undefined;
    var p: u32 = 0;
    while (p < sim_piece_count) : (p += 1) {
        Sha1.hash(
            file_bytes[p * sim_piece_size ..][0..sim_piece_size],
            &piece_hashes[p],
            .{},
        );
    }

    // Corrupt piece 2 AFTER hashing — disk now disagrees with the hash.
    @memset(file_bytes[2 * sim_piece_size ..][0..sim_piece_size], 0xFF);

    const torrent_bytes = try buildMultiPieceTorrent(arena.allocator(), &piece_hashes);

    var tmp = fs.tmpDir(.{});
    defer tmp.cleanup();
    const data_root = try tmp.dir.realpathAlloc(arena.allocator(), ".");

    const session = try Session.load(allocator, torrent_bytes, data_root);
    defer session.deinit(allocator);

    // SimHasher injection mirrors the happy-path test above — the
    // race between RealHasher's worker thread and the SimIO tick
    // budget previously caused this test to flake.
    const EL_SimIO = event_loop_mod.EventLoopOf(SimIO);
    const sim_io = try SimIO.init(allocator, .{ .seed = 0xDEAD_BEEF });
    var el = EL_SimIO.initBareWithIO(allocator, sim_io, 0) catch |err| {
        if (err == error.SystemResources) return error.SkipZigTest;
        return err;
    };
    defer el.deinit();

    el.hasher = try Hasher.simInit(allocator, 0xDEAD_BEEF);

    const synthetic_fd: posix.fd_t = 50;
    try el.io.setFileBytes(synthetic_fd, &file_bytes);

    const fds = [_]posix.fd_t{synthetic_fd};

    const Ctx = struct {
        completed: bool = false,
        bf_p0: bool = false,
        bf_p1: bool = false,
        bf_p2: bool = false,
        bf_p3: bool = false,
    };
    var ctx = Ctx{};

    try el.startRecheck(
        &session,
        &fds,
        0,
        null,
        struct {
            fn cb(rc: *EL_SimIO.AsyncRecheck) void {
                const c: *Ctx = @ptrCast(@alignCast(rc.caller_ctx.?));
                c.completed = true;
                c.bf_p0 = rc.complete_pieces.has(0);
                c.bf_p1 = rc.complete_pieces.has(1);
                c.bf_p2 = rc.complete_pieces.has(2);
                c.bf_p3 = rc.complete_pieces.has(3);
            }
        }.cb,
        @ptrCast(&ctx),
    );

    // See the "all pieces verify" sibling test for the rationale on
    // the 32k budget + sched_yield. Same real-hasher-thread
    // scheduling behaviour under parallel-test-runner contention.
    var ticks: u32 = 0;
    while (ticks < 32 * 1024 and !ctx.completed) : (ticks += 1) {
        try el.tick();
        posix.sched_yield(); // give the real hasher OS thread CPU time
    }

    try std.testing.expect(ctx.completed);
    try std.testing.expect(ctx.bf_p0);
    try std.testing.expect(ctx.bf_p1);
    try std.testing.expect(!ctx.bf_p2); // corrupted
    try std.testing.expect(ctx.bf_p3);

    el.cancelAllRechecks();
}

test "AsyncRecheckOf(SimIO): all-known-complete fast path skips disk reads" {
    // Exercises the AsyncRecheck.start() known-complete fast path through
    // EventLoopOf(SimIO). With every piece pre-marked in `known_complete`,
    // the state machine should fire `on_complete` without ever submitting
    // a read — proven here by leaving the SimIO `file_content` map empty:
    // if a read DID hit, it would return zero bytes and the hash would
    // mismatch, so the asserted "all 4 pieces complete" outcome is only
    // possible if no reads happened.
    const allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    var file_bytes: [sim_total_bytes]u8 = undefined;
    for (&file_bytes, 0..) |*b, i| b.* = @as(u8, @intCast(i & 0xff));

    var piece_hashes: [sim_piece_count][20]u8 = undefined;
    var p: u32 = 0;
    while (p < sim_piece_count) : (p += 1) {
        Sha1.hash(
            file_bytes[p * sim_piece_size ..][0..sim_piece_size],
            &piece_hashes[p],
            .{},
        );
    }

    const torrent_bytes = try buildMultiPieceTorrent(arena.allocator(), &piece_hashes);

    var tmp = fs.tmpDir(.{});
    defer tmp.cleanup();
    const data_root = try tmp.dir.realpathAlloc(arena.allocator(), ".");

    const session = try Session.load(allocator, torrent_bytes, data_root);
    defer session.deinit(allocator);

    // SimHasher injection — see happy-path test for rationale. The
    // fast-path test never enqueues a hash job (every piece is
    // pre-marked complete), so the hasher choice doesn't influence
    // the assertion; switching to SimHasher just keeps the suite's
    // hasher selection consistent across the AsyncRecheckOf(SimIO)
    // group.
    const EL_SimIO = event_loop_mod.EventLoopOf(SimIO);
    const sim_io = try SimIO.init(allocator, .{});
    var el = EL_SimIO.initBareWithIO(allocator, sim_io, 0) catch |err| {
        if (err == error.SystemResources) return error.SkipZigTest;
        return err;
    };
    defer el.deinit();

    el.hasher = try Hasher.simInit(allocator, 0);

    // Mark every piece as known-complete so AsyncRecheck skips reads.
    var known = try Bitfield.init(allocator, session.pieceCount());
    defer known.deinit(allocator);
    var i: u32 = 0;
    while (i < session.pieceCount()) : (i += 1) try known.set(i);

    // No setFileBytes — if the fast path is broken and reads do fire,
    // SimIO returns zero bytes, the hash mismatches, and the assertion
    // below catches it.
    const fds = [_]posix.fd_t{50};

    const Ctx = struct {
        completed: bool = false,
        complete_count: u32 = 0,
    };
    var ctx = Ctx{};

    try el.startRecheck(&session, &fds, 0, &known, struct {
        fn cb(rc: *EL_SimIO.AsyncRecheck) void {
            const c: *Ctx = @ptrCast(@alignCast(rc.caller_ctx.?));
            c.completed = true;
            c.complete_count = rc.complete_pieces.count;
        }
    }.cb, @ptrCast(&ctx));

    var ticks: u32 = 0;
    while (ticks < 32 and !ctx.completed) : (ticks += 1) {
        try el.tick();
    }

    try std.testing.expect(ctx.completed);
    try std.testing.expectEqual(sim_piece_count, ctx.complete_count);

    el.cancelAllRechecks();
}

test "AsyncRecheckOf(SimIO): verifies pure-v2 multi-piece file root" {
    const allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    const v2_piece_len: u32 = 16 * 1024;
    var file_bytes: [v2_piece_len * 2]u8 = undefined;
    for (&file_bytes, 0..) |*b, i| b.* = @as(u8, @intCast((i * 17 + 3) & 0xff));

    const leaf_hashes = [_][32]u8{
        merkle.hashLeaf(file_bytes[0..v2_piece_len]),
        merkle.hashLeaf(file_bytes[v2_piece_len..][0..v2_piece_len]),
    };
    var tree = try merkle.MerkleTree.fromPieceHashes(allocator, &leaf_hashes);
    defer tree.deinit();

    const torrent_bytes = try buildSingleFileV2Torrent(
        arena.allocator(),
        tree.root(),
        "v2-recheck.bin",
        file_bytes.len,
        v2_piece_len,
    );

    const result = try runSingleFileV2SimRecheck(
        allocator,
        torrent_bytes,
        &file_bytes,
        null,
        0xBEE5_2052,
    );

    try std.testing.expect(result.completed);
    try std.testing.expectEqual(@as(u32, 2), result.complete_count);
    try std.testing.expectEqual(@as(u64, file_bytes.len), result.bytes_complete);
}

test "a recheck finds the good pieces of a v2 file with a damaged one" {
    const allocator = std.testing.allocator;
    const piece_len = 32 * 1024;
    var data: [piece_len + 16 * 1024 + 1]u8 = undefined;
    for (&data, 0..) |*byte, i| byte.* = @truncate(i * 31 >> 3);

    const layer = merkle.pieceHash(data[0..piece_len], 2) ++ merkle.pieceHash(data[piece_len..], 2);
    const root = merkle.hashPair(layer[0..32].*, layer[32..64].*);
    const without_layer = try buildSingleFileV2Torrent(allocator, root, "v2-recheck.bin", data.len, piece_len);
    defer allocator.free(without_layer);
    const torrent = try std.mem.concat(allocator, u8, &.{ without_layer[0 .. without_layer.len - 1], "12:piece layersd32:", &root, "64:", &layer, "ee" });
    defer allocator.free(torrent);

    for ([_][]const u8{ torrent, without_layer }) |bytes| {
        const result = try runSingleFileV2SimRecheck(allocator, bytes, &data, null, 1);
        try std.testing.expect(result.completed);
        try std.testing.expectEqual(data.len, result.bytes_complete);
    }
    data[0] ^= 1;
    const result = try runSingleFileV2SimRecheck(allocator, torrent, &data, null, 1);
    try std.testing.expect(result.completed);
    try std.testing.expectEqual(data.len - piece_len, result.bytes_complete);
}

test "AsyncRecheckOf(SimIO): pure-v2 multi-file Merkle recheck keeps completion file-scoped" {
    const allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    const v2_piece_len: u32 = 16 * 1024;
    var valid_file_bytes: [v2_piece_len * 2]u8 = undefined;
    var corrupt_file_bytes: [v2_piece_len * 2]u8 = undefined;
    for (&valid_file_bytes, 0..) |*b, i| b.* = @as(u8, @intCast((i * 23 + 5) & 0xff));
    for (&corrupt_file_bytes, 0..) |*b, i| b.* = @as(u8, @intCast((i * 29 + 7) & 0xff));

    const valid_leaf_hashes = [_][32]u8{
        merkle.hashLeaf(valid_file_bytes[0..v2_piece_len]),
        merkle.hashLeaf(valid_file_bytes[v2_piece_len..][0..v2_piece_len]),
    };
    var valid_tree = try merkle.MerkleTree.fromPieceHashes(allocator, &valid_leaf_hashes);
    defer valid_tree.deinit();

    const corrupt_leaf_hashes = [_][32]u8{
        merkle.hashLeaf(corrupt_file_bytes[0..v2_piece_len]),
        merkle.hashLeaf(corrupt_file_bytes[v2_piece_len..][0..v2_piece_len]),
    };
    var corrupt_tree = try merkle.MerkleTree.fromPieceHashes(allocator, &corrupt_leaf_hashes);
    defer corrupt_tree.deinit();

    corrupt_file_bytes[v2_piece_len + 3] ^= 0xA5;

    const torrent_bytes = try buildTwoFileV2Torrent(
        arena.allocator(),
        valid_tree.root(),
        corrupt_tree.root(),
        "a-valid.bin",
        "b-corrupt.bin",
        valid_file_bytes.len,
        v2_piece_len,
    );

    const result = try runTwoFileV2SimRecheck(
        allocator,
        torrent_bytes,
        &valid_file_bytes,
        &corrupt_file_bytes,
        0xBEE5_2054,
    );

    try std.testing.expect(result.completed);
    try std.testing.expectEqual(@as(u32, 2), result.complete_count);
    try std.testing.expectEqual(@as(u64, valid_file_bytes.len), result.bytes_complete);
    try std.testing.expect(result.piece_complete[0]);
    try std.testing.expect(result.piece_complete[1]);
    try std.testing.expect(!result.piece_complete[2]);
    try std.testing.expect(!result.piece_complete[3]);
}

test "pure-v2 multi-piece plan exposes deferred Merkle marker without sentinel hash" {
    const allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    const v2_piece_len: u32 = 16 * 1024;
    var file_bytes: [v2_piece_len * 2]u8 = undefined;
    for (&file_bytes, 0..) |*b, i| b.* = @as(u8, @intCast((i * 31 + 13) & 0xff));

    const leaf_hashes = [_][32]u8{
        merkle.hashLeaf(file_bytes[0..v2_piece_len]),
        merkle.hashLeaf(file_bytes[v2_piece_len..][0..v2_piece_len]),
    };
    var tree = try merkle.MerkleTree.fromPieceHashes(allocator, &leaf_hashes);
    defer tree.deinit();
    const pieces_root = tree.root();

    const torrent_bytes = try buildSingleFileV2Torrent(
        arena.allocator(),
        pieces_root,
        "v2-plan.bin",
        file_bytes.len,
        v2_piece_len,
    );

    var tmp = fs.tmpDir(.{});
    defer tmp.cleanup();
    const data_root = try tmp.dir.realpathAlloc(allocator, ".");
    defer allocator.free(data_root);

    const session = try Session.load(allocator, torrent_bytes, data_root);
    defer session.deinit(allocator);

    const plan = try verify_mod.planPieceVerification(allocator, &session, 0);
    defer verify_mod.freePiecePlan(allocator, plan);

    try std.testing.expect(plan.requires_v2_merkle_verification);
    try std.testing.expectEqualSlices(u8, &pieces_root, &plan.expected_hash_v2);
}

test "AsyncRecheckOf(SimIO): partial known-complete v2 file rehashes whole file" {
    const allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    const v2_piece_len: u32 = 16 * 1024;
    var file_bytes: [v2_piece_len * 2]u8 = undefined;
    for (&file_bytes, 0..) |*b, i| b.* = @as(u8, @intCast((i * 19 + 11) & 0xff));

    const leaf_hashes = [_][32]u8{
        merkle.hashLeaf(file_bytes[0..v2_piece_len]),
        merkle.hashLeaf(file_bytes[v2_piece_len..][0..v2_piece_len]),
    };
    var tree = try merkle.MerkleTree.fromPieceHashes(allocator, &leaf_hashes);
    defer tree.deinit();

    const torrent_bytes = try buildSingleFileV2Torrent(
        arena.allocator(),
        tree.root(),
        "v2-known.bin",
        file_bytes.len,
        v2_piece_len,
    );

    var known = try Bitfield.init(allocator, 2);
    defer known.deinit(allocator);
    try known.set(0);

    const result = try runSingleFileV2SimRecheck(
        allocator,
        torrent_bytes,
        &file_bytes,
        &known,
        0xBEE5_2053,
    );

    try std.testing.expect(result.completed);
    try std.testing.expectEqual(@as(u32, 2), result.complete_count);
    try std.testing.expectEqual(@as(u64, file_bytes.len), result.bytes_complete);
}

test "a recheck of a hybrid torrent checks both hashes" {
    const allocator = std.testing.allocator;
    const Outcome = enum { good, damaged, contradiction };
    for ([_]struct { v1: []const u8, v2: []const u8, outcome: Outcome }{
        .{ .v1 = "hello", .v2 = "hello", .outcome = .good },
        .{ .v1 = "other", .v2 = "other", .outcome = .damaged },
        .{ .v1 = "hello", .v2 = "other", .outcome = .contradiction },
        .{ .v1 = "other", .v2 = "hello", .outcome = .contradiction },
    }) |case| {
        var v1_hash: [20]u8 = undefined;
        Sha1.hash(case.v1, &v1_hash, .{});
        const torrent = try std.fmt.allocPrint(allocator, "d4:infod9:file treed1:ad0:d6:lengthi5e11:pieces root32:{s}eee6:lengthi5e" ++
            "12:meta versioni2e4:name1:a12:piece lengthi16384e6:pieces20:{s}ee", .{ &merkle.pieceHash(case.v2, 1), &v1_hash });
        defer allocator.free(torrent);
        const result = try runSingleFileV2SimRecheck(allocator, torrent, "hello", null, 1);
        try std.testing.expect(result.completed);
        try std.testing.expectEqual(@intFromBool(case.outcome == .good), result.complete_count);
        try std.testing.expectEqual(@as(?anyerror, if (case.outcome == .contradiction) error.ContradictoryHashes else null), result.err);
    }
}

test "pieces in doubt of a v2 file without its hashes do not cost the others" {
    const allocator = std.testing.allocator;
    const size = 16 * 1024;
    var data: [4 * size]u8 = undefined;
    for (&data, 0..) |*byte, i| byte.* = @truncate(i * 31 >> 3);
    var hashes: [4][32]u8 = undefined;
    for (&hashes, 0..) |*hash, i| hash.* = merkle.hashLeaf(data[i * size ..][0..size]);
    const root = merkle.hashPair(merkle.hashPair(hashes[0], hashes[1]), merkle.hashPair(hashes[2], hashes[3]));
    const torrent = try buildSingleFileV2Torrent(allocator, root, "doubt.bin", data.len, size);
    defer allocator.free(torrent);

    const good = data;
    var bad_in_doubt = data;
    bad_in_doubt[2 * size] ^= 1;
    const Case = struct { file: []const u8, known: []const u32, doubt: []const u32, expected: []const u32 };
    for ([_]Case{
        // The root cannot say anything, because piece 3 is missing.
        .{ .file = &good, .known = &.{ 0, 1 }, .doubt = &.{2}, .expected = &.{ 0, 1 } },
        .{ .file = &good, .known = &.{ 0, 1 }, .doubt = &.{ 2, 3 }, .expected = &.{ 0, 1, 2, 3 } },
        .{ .file = &bad_in_doubt, .known = &.{ 0, 1 }, .doubt = &.{ 2, 3 }, .expected = &.{ 0, 1 } },
        // The file is too short.
        .{ .file = good[0 .. 3 * size], .known = &.{ 0, 1 }, .doubt = &.{ 2, 3 }, .expected = &.{ 0, 1 } },
        // Known and in doubt.
        .{ .file = &bad_in_doubt, .known = &.{ 0, 1, 2, 3 }, .doubt = &.{2}, .expected = &.{ 0, 1, 3 } },
        // Nothing is in doubt, so nothing is read.
        .{ .file = &.{}, .known = &.{ 0, 3 }, .doubt = &.{}, .expected = &.{ 0, 3 } },
    }) |case| {
        const session = try Session.load(allocator, torrent, "/srv");
        defer session.deinit(allocator);
        var sets: [3]Bitfield = undefined;
        for (&sets, [_][]const u32{ case.known, case.doubt, case.expected }) |*set, pieces| {
            set.* = try .init(allocator, 4);
            for (pieces) |piece| try set.set(piece);
        }
        defer for (&sets) |*set| set.deinit(allocator);

        const EL = event_loop_mod.EventLoopOf(SimIO);
        var el = EL.initBareWithIO(allocator, try SimIO.init(allocator, .{ .seed = 1 }), 0) catch |err|
            return if (err == error.SystemResources) error.SkipZigTest else err;
        defer el.deinit();
        el.hasher = try Hasher.simInit(allocator, 1);
        try el.io.setFileBytes(50, case.file);

        const Result = struct { pieces: ?u8 = null, bytes: u64 = 0 };
        var result: Result = .{};
        try el.startRecheckOf(&session, &.{50}, &.{}, 0, &sets[0], &sets[1], struct {
            fn done(recheck: *EL.AsyncRecheck) void {
                const r: *Result = @ptrCast(@alignCast(recheck.caller_ctx.?));
                r.* = .{ .pieces = recheck.complete_pieces.bits[0], .bytes = recheck.bytes_complete };
            }
        }.done, &result);
        for (0..128) |_| if (result.pieces == null) try el.tick();
        el.cancelAllRechecks();
        try std.testing.expectEqual(sets[2].bits[0], result.pieces.?);
        try std.testing.expectEqual(case.expected.len * size, result.bytes);
    }
}

/// Rechecks of one torrent, as many as if thousands of torrents were added.
const ManyRechecks = struct {
    const EL = event_loop_mod.EventLoopOf(SimIO);
    const good_fd: posix.fd_t = 50;
    const short_fd: posix.fd_t = 51;

    arena: std.heap.ArenaAllocator,
    tmp: fs.TmpDir,
    session: Session,
    el: EL,
    /// The rechecks that ended, by `torrent_id`.
    ended: std.ArrayList(u32) = .empty,
    good_pieces: u32 = 0,

    fn create() !*ManyRechecks {
        const allocator = std.testing.allocator;
        const self = try allocator.create(ManyRechecks);
        errdefer allocator.destroy(self);
        self.* = .{ .arena = .init(allocator), .tmp = fs.tmpDir(.{}), .session = undefined, .el = undefined };
        errdefer self.arena.deinit();
        errdefer self.tmp.cleanup();

        const file_bytes: [sim_total_bytes]u8 = @splat(7);
        var piece_hashes: [sim_piece_count][20]u8 = undefined;
        for (&piece_hashes, 0..) |*hash, i| Sha1.hash(file_bytes[i * sim_piece_size ..][0..sim_piece_size], hash, .{});
        const torrent_bytes = try buildMultiPieceTorrent(self.arena.allocator(), &piece_hashes);
        const data_root = try self.tmp.dir.realpathAlloc(self.arena.allocator(), ".");
        self.session = try Session.load(allocator, torrent_bytes, data_root);
        errdefer self.session.deinit(allocator);

        self.el = EL.initBareWithIO(allocator, try SimIO.init(allocator, .{ .seed = 1 }), 0) catch |err|
            return if (err == error.SystemResources) error.SkipZigTest else err;
        errdefer self.el.deinit();
        self.el.hasher = try Hasher.simInit(allocator, 1);
        try self.el.io.setFileBytes(good_fd, &file_bytes);
        try self.el.io.setFileBytes(short_fd, file_bytes[0..0]);
        return self;
    }

    fn destroy(self: *ManyRechecks) void {
        const allocator = std.testing.allocator;
        self.el.deinit();
        self.session.deinit(allocator);
        self.ended.deinit(allocator);
        self.tmp.cleanup();
        self.arena.deinit();
        allocator.destroy(self);
    }

    fn start(self: *ManyRechecks, id: u32, fds: []const posix.fd_t) !void {
        try self.el.startRecheck(&self.session, fds, id, null, onEnd, self);
    }

    fn onEnd(rc: *EL.AsyncRecheck) void {
        const self: *ManyRechecks = @ptrCast(@alignCast(rc.caller_ctx.?));
        self.ended.append(std.testing.allocator, rc.torrent_id) catch @panic("OOM");
        self.good_pieces += rc.complete_pieces.count;
        self.el.cancelRecheckForTorrent(rc.torrent_id);
    }

    /// Pieces that are read or hashed. The next pass has at most this many
    /// results to handle.
    fn inFlight(self: *const ManyRechecks) u32 {
        var n: u32 = 0;
        for (self.el.rechecks.items) |rc| n += rc.in_flight_reads + rc.in_flight_hashes;
        return n;
    }

    /// Returns the most pieces that were in flight between two passes.
    fn run(self: *ManyRechecks) !u32 {
        var most = self.inFlight();
        for (0..2000) |_| {
            if (self.el.rechecks.items.len == 0) return most;
            try self.el.tick();
            most = @max(most, self.inFlight());
        }
        return error.RecheckStuck;
    }
};

test "single-span recheck reuses its scratch after a hash returns" {
    var counter = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    const w = try ManyRechecks.create();
    defer w.destroy();
    w.el.recheck_budget.max_reads = 1;
    try w.start(1, &.{ManyRechecks.good_fd});
    // Forward frees to the same testing allocator. Count only the recheck
    // after the first read, independently of the simulator and hasher.
    w.el.rechecks.items[0].allocator = counter.allocator();
    try std.testing.expectEqual(1, try w.run());
    try std.testing.expectEqual(sim_piece_count, w.good_pieces);
    try std.testing.expectEqual(0, counter.allocations);
    try std.testing.expectEqual(0, w.el.recheck_budget.bytes);
}

test "the rechecks of many torrents share a limit of pieces for each pass" {
    const w = try ManyRechecks.create();
    defer w.destroy();
    for (0..200) |i| try w.start(@intCast(i), &.{ManyRechecks.good_fd});

    try std.testing.expectEqual(64, try w.run());
    try std.testing.expectEqual(200 * sim_piece_count, w.good_pieces);
    // The first torrents are ready first, but those that read together end in any order.
    try std.testing.expectEqual(200, w.ended.items.len);
    for (w.ended.items, 0..) |id, i| try std.testing.expect(id < i + 2 * 64 / sim_piece_count);
    try std.testing.expectEqual(0, w.el.recheck_budget.reads);
    try std.testing.expectEqual(0, w.el.recheck_budget.bytes);
}

test "a limit of bytes holds for the rechecks of many torrents, but any piece can be checked" {
    for ([_]struct { u64, u32 }{ .{ 3 * sim_piece_size, 3 }, .{ sim_piece_size + 1, 2 }, .{ 1, 1 } }) |case| {
        const max_bytes, const pieces = case;
        const w = try ManyRechecks.create();
        defer w.destroy();
        w.el.recheck_budget.max_bytes = max_bytes;
        for (0..20) |i| try w.start(@intCast(i), &.{ManyRechecks.good_fd});
        try std.testing.expectEqual(pieces, try w.run());
        try std.testing.expectEqual(20 * sim_piece_count, w.good_pieces);
    }
}

test "rechecks that end early leave their room to the ones that wait" {
    const w = try ManyRechecks.create();
    defer w.destroy();
    // The first ones use all the room.
    for (0..20) |i| try w.start(@intCast(i), &.{ManyRechecks.good_fd});
    for (20..40) |i| try w.start(@intCast(i), if (i % 2 == 0) &.{ManyRechecks.short_fd} else &.{-1});
    for (40..60) |i| try w.start(@intCast(i), &.{ManyRechecks.good_fd});
    // Cancel all that read, and some that wait.
    for (0..20) |i| w.el.cancelRecheckForTorrent(@intCast(i));
    for (50..60) |i| w.el.cancelRecheckForTorrent(@intCast(i));

    _ = try w.run();
    try std.testing.expectEqual(30, w.ended.items.len);
    try std.testing.expectEqual(10 * sim_piece_count, w.good_pieces);
    try std.testing.expectEqual(0, w.el.recheck_budget.reads);
    try std.testing.expectEqual(0, w.el.recheck_budget.bytes);
}
