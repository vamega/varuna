//! A disk error on one torrent stops that torrent, with a reason, while the
//! others keep working. Drives `TorrentSessionOf(SimIO)` on a shared
//! `EventLoopOf(SimIO)` the way the daemon's main loop does.

const std = @import("std");
const printReport = @import("logging").report;
const fs = @import("fs_compat");
const posix = @import("posix_compat");
const net = @import("net_compat");
const thread = @import("thread_compat");
const testing = std.testing;
const varuna = @import("varuna");
const crash_vfs = @import("crash_vfs.zig");
const sim_io_mod = varuna.io.sim_io;
const SimIO = sim_io_mod.SimIO;
const EventLoop = varuna.io.event_loop.EventLoopOf(SimIO);
const TorrentSession = varuna.daemon.torrent_session.TorrentSessionOf(SimIO);
const Hasher = varuna.io.hasher.Hasher;
const SimPeer = varuna.sim.SimPeer;
const Bitfield = varuna.bitfield.Bitfield;
const PieceTracker = varuna.torrent.piece_tracker.PieceTracker;
const ResumeDb = varuna.storage.resume_state.ResumeDb;
const TorrentStore = varuna.storage.torrent_store.TorrentStore;
const TorrentStoreWriter = varuna.storage.torrent_store_writer.TorrentStoreWriter;
const Sha1 = varuna.crypto.Sha1;
const disk_io = varuna.io.disk_io;
const disk_failure = varuna.io.disk_failure;
const ifc = varuna.io.io_interface;
const StorageDevice = disk_failure.StorageDevice;
const TorrentId = varuna.io.types.TorrentId;

const piece_count = 8;
const piece_size = 32;
const all_pieces = [_]u8{0xff};

const Torrent = struct {
    session: TorrentSession,
    data: [piece_count * piece_size]u8,
    /// The fd whose contents SimIO holds; reopening the file may change it.
    fd: posix.fd_t = -1,

    fn stats(self: *Torrent) varuna.daemon.torrent_session.Stats {
        return self.session.getStats();
    }
};

const World = struct {
    arena: std.heap.ArenaAllocator,
    tmp: fs.TmpDir,
    random: varuna.runtime.random.Random,
    rng: std.Random.DefaultPrng,
    db_path: [:0]const u8,
    writer: *TorrentStoreWriter,
    el: EventLoop,
    torrents: std.ArrayList(*Torrent) = .empty,
    seeders: std.ArrayList(*SimPeer) = .empty,

    fn init(self: *World) !void {
        crash_vfs.install();
        self.* = .{
            .arena = .init(testing.allocator),
            .tmp = fs.tmpDir(.{}),
            .random = varuna.runtime.random.Random.simRandom(1),
            .rng = std.Random.DefaultPrng.init(1),
            .db_path = undefined,
            .writer = undefined,
            .el = undefined,
        };
        self.db_path = try std.fmt.allocPrintSentinel(
            self.arena.allocator(),
            ".zig-cache/tmp/{s}/resume.db",
            .{self.tmp.sub_path},
            0,
        );
        self.writer = try .create(testing.allocator, try TorrentStore.open(self.db_path), .{});
        self.el = try EventLoop.initBareWithIO(testing.allocator, try SimIO.init(testing.allocator, .{
            .socket_capacity = 32,
            // In endgame a peer downloads pieces again while they are being
            // written, without limit when the network takes no time.
            .max_ops_per_tick = 128,
        }), 0);
        self.el.hasher = try Hasher.simInit(testing.allocator, 1);
        self.el.encryption_mode = .disabled;
        self.el.clock = varuna.runtime.Clock.simAtSecs(1_000_000);
    }

    fn deinit(self: *World) void {
        for (self.torrents.items) |t| t.session.deinit();
        std.debug.assert(self.writer.destroy() == 0);
        self.el.deinit();
        self.tmp.cleanup();
        self.arena.deinit();
    }

    /// Add and start a torrent, and wait until it is attached.
    fn add(self: *World, name: []const u8) !*Torrent {
        const t = try self.create(name, .file);
        t.session.start();
        try self.waitAttached(t);
        return t;
    }

    fn create(self: *World, name: []const u8, layout: enum { file, folder, two_files }) !*Torrent {
        const arena = self.arena.allocator();
        const t = try arena.create(Torrent);
        t.* = .{ .session = undefined, .data = undefined };
        for (&t.data, 0..) |*b, i| b.* = @truncate(i *% 7 +% name[0]);

        var bytes = std.ArrayList(u8).empty;
        try bytes.appendSlice(arena, "d8:announce20:http://127.0.0.1:9/a4:infod");
        switch (layout) {
            .file => try bytes.print(arena, "6:lengthi{d}e", .{t.data.len}),
            .folder => try bytes.print(arena, "5:filesld6:lengthi{d}e4:pathl5:a.bineee", .{t.data.len}),
            .two_files => try bytes.print(arena, "5:filesld6:lengthi{d}e4:pathl5:a.bineed6:lengthi{d}e4:pathl5:b.bineee", .{ t.data.len / 2, t.data.len / 2 }),
        }
        try bytes.print(arena, "4:name{d}:{s}12:piece lengthi{d}e6:pieces{d}:", .{ name.len, name, piece_size, piece_count * 20 });
        for (0..piece_count) |i| {
            var hash: [20]u8 = undefined;
            Sha1.hash(t.data[i * piece_size ..][0..piece_size], &hash, .{});
            try bytes.appendSlice(arena, &hash);
        }
        try bytes.appendSlice(arena, "ee");

        const root = try std.fmt.allocPrint(arena, ".zig-cache/tmp/{s}/{s}", .{ self.tmp.sub_path, name });
        t.session = try TorrentSession.create(testing.allocator, &self.random, bytes.items, root, null);
        t.session.shared_event_loop = &self.el;
        t.session.resume_db_path = self.db_path;
        t.session.store_writer = self.writer;
        _ = try self.writer.submit(.{ .add = .{ .torrent = try t.session.toStored(arena, .running) } });
        t.session.stored = true;
        try self.torrents.append(arena, t);
        return t;
    }

    fn waitAttached(self: *World, t: *Torrent) !void {
        try waitForStartWorker(&t.session);
        for (0..1_000) |_| {
            try self.pump(1);
            if (t.session.torrent_id_in_shared != null) return;
            if (t.session.state == .@"error") break;
        }
        printReport("{t}: {s}\n", .{ t.session.state, t.session.error_message orelse "" });
        return error.TorrentDidNotAttach;
    }

    /// Point every file of an attached torrent at a virtual single disk.
    fn setDevice(self: *World, t: *Torrent, device: ?u64) !void {
        try self.setStorageDevice(t, if (device) |dev| StorageDevice.single(dev) else null);
    }

    /// Point every file of an attached torrent at a virtual storage topology.
    fn setStorageDevice(self: *World, t: *Torrent, device: ?StorageDevice) !void {
        const devices = t.session.shared_file_devices orelse return error.NoDeviceSnapshot;
        const tid = t.session.torrent_id_in_shared orelse return error.NotAttached;
        const tc = self.el.getTorrentContext(tid) orelse return error.NotAttached;
        if (tc.shared_file_devices.ptr != devices.ptr or tc.shared_file_devices.len != devices.len) {
            return error.DeviceSliceNotBorrowed;
        }
        @memset(devices, device);
    }

    /// Connect a peer that has every piece. Returns its slot.
    fn connectSeeder(self: *World, t: *Torrent) !u16 {
        return self.connectPeerWith(t, &all_pieces);
    }

    fn connectPeerWith(self: *World, t: *Torrent, pieces: *const [1]u8) !u16 {
        const arena = self.arena.allocator();
        const fds = try self.el.io.createSocketpair();
        const peer = try arena.create(SimPeer);
        try peer.init(.{
            .io = &self.el.io,
            .fd = fds[0],
            .role = .seeder,
            .behavior = .honest,
            .info_hash = t.session.info_hash,
            .peer_id = @splat(7),
            .piece_count = piece_count,
            .piece_size = piece_size,
            .bitfield = pieces,
            .piece_data = &t.data,
            .rng = &self.rng,
        });
        try self.seeders.append(arena, peer);
        const address = net.Address.initIp4(.{ 10, 0, 0, @intCast(self.seeders.items.len) }, 0);
        return self.el.addConnectedPeerWithAddress(fds[1], t.session.torrent_id_in_shared.?, address);
    }

    /// Run the main loop for `n` passes of 250 simulated milliseconds.
    fn pump(self: *World, n: usize) !void {
        for (0..n) |_| {
            for (self.torrents.items) |t| {
                const s = &t.session;
                _ = s.checkDiskFailure();
                if (s.start_job.isDone() and s.state == .checking) {
                    try self.keepDiskContents(t);
                    _ = s.integrateIntoEventLoop();
                }
                if (s.pending_peers != null) _ = s.addPeersToEventLoop();
                _ = s.checkSeedTransition();
                if (s.pending_seed_setup) _ = s.integrateSeedIntoEventLoop();
                if (s.state == .downloading or s.state == .seeding) {
                    s.persistNewCompletions();
                    s.flushResume();
                }
            }
            try self.el.tick();
            const step_ns = 250 * std.time.ns_per_ms;
            self.el.clock.advanceNs(step_ns);
            try self.el.io.advance(step_ns);
        }
    }

    /// The start worker is a real thread on the real disk. Wait for it here, or
    /// a slow machine lets simulated time run ahead of the test.
    fn waitForStartWorker(s: *TorrentSession) !void {
        for (0..60_000) |_| {
            if (s.state != .checking or s.start_job.isDone()) return;
            thread.sleep(std.time.ns_per_ms);
        }
        return error.StartWorkerStuck;
    }

    /// SimIO keeps file contents and faults by fd; move them along when the
    /// session has reopened its file.
    fn keepDiskContents(self: *World, t: *Torrent) !void {
        const started = t.session.started.? catch return; // The files did not open.
        const fd = started.shared_fds.?[0];
        // SimIO did not make the real file longer, but the next start looks at it.
        try started.store.?.files[0].setEndPos(started.session.manifest.files[0].length);
        defer if (posix.takePageDrop(fd)) self.el.io.dropPageCache(fd);
        defer t.fd = fd;
        if (t.fd == -1 or t.fd == fd) return;
        if (self.el.io.file_state.fetchRemove(t.fd)) |kv| try self.el.io.file_state.put(fd, kv.value);
        if (self.el.io.fd_faults.fetchRemove(t.fd)) |kv| try self.el.io.setFdFault(fd, kv.value);
    }

    fn piecesInResumeDb(self: *World, t: *Torrent) !u32 {
        self.writer.flush();
        var db = try ResumeDb.open(self.db_path);
        defer db.close();
        var pieces = try Bitfield.init(testing.allocator, piece_count);
        defer pieces.deinit(testing.allocator);
        return db.loadCompletePieces(t.session.info_hash, &pieces);
    }

    /// The torrent is stopped, says why, and does no more disk or peer work.
    fn expectStopped(self: *World, t: *Torrent, reason: []const u8, op_and_cause: []const u8) !void {
        const stats = t.stats();
        try testing.expectEqual(.@"error", stats.state);
        const msg = stats.error_msg orelse return error.NoReason;
        if (std.mem.indexOf(u8, msg, reason) == null or
            std.mem.indexOf(u8, msg, op_and_cause) == null or
            std.mem.indexOf(u8, msg, t.session.name) == null)
        {
            printReport("unexpected reason: {s}\n", .{msg});
            return error.UnexpectedReason;
        }
        try testing.expectEqual(0, stats.peers_connected);
        try testing.expectEqual(null, t.session.torrent_id_in_shared);

        const hits = self.el.io.fdFaultHits(t.fd);
        try self.pump(40);
        try testing.expectEqual(.@"error", t.stats().state);
        try testing.expectEqual(hits, self.el.io.fdFaultHits(t.fd));
    }
};

test "EIO on one torrent is retried a few times, then stops only that torrent" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    const bad = try w.add("bad.bin");
    const good = try w.add("good.bin");
    const flaky = try w.add("flaky.bin");
    try w.el.io.setFdFault(bad.fd, .{ .write = error.InputOutput });
    try w.el.io.setFdFault(flaky.fd, .{ .write = error.InputOutput, .remaining = 2 });
    for ([_]*Torrent{ bad, good, flaky }) |t| _ = try w.connectSeeder(t);

    try w.pump(80);
    try testing.expectEqual(.seeding, good.stats().state);
    try testing.expectEqual(.seeding, flaky.stats().state);
    try testing.expectEqual(null, flaky.stats().error_msg);
    // One try and three retries for each piece that was in flight.
    const hits = w.el.io.fdFaultHits(bad.fd);
    try testing.expect(hits >= 4 and hits <= 4 * piece_count);
    try w.expectStopped(bad, "disk I/O error", "InputOutput after 3 retries");

    // The disk is repaired and the user resumes the torrent.
    try w.el.io.setFdFault(bad.fd, .{});
    bad.session.unpause();
    try w.waitAttached(bad);
    try testing.expectEqual(null, bad.stats().error_msg);
    _ = try w.connectSeeder(bad);
    try w.pump(20);
    try testing.expectEqual(.seeding, bad.stats().state);
    try testing.expectEqual(piece_count, try w.piecesInResumeDb(bad));
}

test "a full disk stops the torrent without retries" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    const full = try w.add("full.bin");
    try w.el.io.setFdFault(full.fd, .{ .write = error.NoSpaceLeft });
    _ = try w.connectSeeder(full);

    try w.pump(20);
    try testing.expect(w.el.io.fdFaultHits(full.fd) <= piece_count);
    try w.expectStopped(full, "disk full", "NoSpaceLeft");
    // Nothing was written, so no piece may count as ours.
    try testing.expectEqual(0, full.stats().pieces_have);
    try testing.expectEqual(0, try w.piecesInResumeDb(full));
}

test "pieces covered by a failed fsync are not trusted after resume" {
    // `dropCleanPages` does nothing elsewhere.
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    const t = try w.add("sync.bin");
    // Only the first fsync fails, as on Linux: a second one would succeed
    // although the data is lost.
    try w.el.io.setFdFault(t.fd, .{ .fsync = error.InputOutput, .remaining = 1 });
    _ = try w.connectSeeder(t);

    try w.pump(20);
    try testing.expectEqual(piece_count, t.stats().pieces_have);
    try w.expectStopped(t, "disk I/O error", "could not sync");
    try testing.expectEqual(1, w.el.io.fdFaultHits(t.fd));
    try testing.expectEqual(0, try w.piecesInResumeDb(t));

    // The write-back lost the data, so nothing on disk passes the check and
    // the pieces are downloaded again.
    t.session.unpause();
    try w.waitAttached(t);
    try testing.expectEqual(0, t.stats().pieces_have);
    _ = try w.connectSeeder(t);
    try w.pump(20);
    try testing.expectEqual(.seeding, t.stats().state);
    try testing.expectEqual(piece_count, try w.piecesInResumeDb(t));
    // And they are on disk, not just in the page cache.
    w.el.io.crash();
    try testing.expect(try t.session.forceRecheckLive());
    try w.pump(20);
    try testing.expectEqual(piece_count, t.stats().pieces_have);
}

test "a seeding torrent that cannot read its data stops while another keeps serving" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    const bad = try w.add("bad.bin");
    const good = try w.add("good.bin");
    const bad_slot = try w.connectSeeder(bad);
    const good_slot = try w.connectSeeder(good);
    try w.pump(20);
    try testing.expectEqual(.seeding, bad.stats().state);
    try testing.expectEqual(.seeding, good.stats().state);

    try w.el.io.setFdFault(bad.fd, .{ .read = error.InputOutput });
    // The same piece of both torrents: they must not share a cache entry.
    const request = [_]u8{ 0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0, piece_size };
    varuna.io.seed_handler.servePieceRequest(&w.el, good_slot, &request);
    try w.pump(1);
    varuna.io.seed_handler.servePieceRequest(&w.el, bad_slot, &request);
    try w.pump(30);
    try testing.expectEqual(0, bad.stats().total_uploaded);
    try testing.expectEqual(piece_size, good.stats().total_uploaded);
    try testing.expectEqual(4, w.el.io.fdFaultHits(bad.fd));
    try w.expectStopped(bad, "disk I/O error", "could not read");
    try testing.expectEqual(.seeding, good.stats().state);
}

test "a recheck that cannot read the disk stops the torrent and forgets no piece" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    const t = try w.add("check.bin");
    _ = try w.connectSeeder(t);
    try w.pump(20);
    try testing.expectEqual(.seeding, t.stats().state);

    try w.el.io.setFdFault(t.fd, .{ .read = error.InputOutput });
    try testing.expect(try t.session.forceRecheckLive());
    try w.pump(30);
    try w.expectStopped(t, "disk I/O error", "could not read");
    try testing.expectEqual(piece_count, try w.piecesInResumeDb(t));

    // Resuming runs the recheck again; no peer is needed.
    try w.el.io.setFdFault(t.fd, .{});
    t.session.unpause();
    try w.waitAttached(t);
    try testing.expectEqual(.seeding, t.stats().state);
}

test "pausing records only pieces that were synced, and loses none" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    const t = try w.add("pause.bin");
    // Two pieces do not complete the torrent, so nothing has synced them yet.
    _ = try w.connectPeerWith(t, &.{0xc0});
    try w.pump(20);
    try testing.expectEqual(2, t.stats().pieces_have);

    t.session.pause();
    try testing.expectEqual(0, try w.piecesInResumeDb(t));

    t.session.unpause();
    try w.waitAttached(t);
    try testing.expectEqual(2, t.stats().pieces_have);
    try testing.expectEqual(2, try w.piecesInResumeDb(t));
}

test "an exit finishes the pieces that are on their way, and asks for no others" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    defer varuna.io.signal.uninstallForTest();
    const t = try w.add("exit.bin");
    const slot = try w.connectSeeder(t);
    const peer = &w.el.peers[slot];
    for (0..100) |_| {
        if (peer.current_piece != null) break;
        try w.pump(1);
    } else return error.NothingRequested;
    // With the peer, or already with the hasher or the disk.
    const on_their_way = t.session.piece_tracker.?.in_progress.count;
    try testing.expect(on_their_way < piece_count);

    w.el.draining = true;
    w.el.drain_deadline = w.el.clock.now() + 10;
    while (w.el.running) try w.pump(1);
    try testing.expect(w.el.clock.now() < w.el.drain_deadline);
    try testing.expectEqual(on_their_way, t.stats().pieces_have);
}

test "a finished torrent counts as finished while it is loaded again" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    for ([_]bool{ true, false }) |finished| {
        const t = try w.add(if (finished) "finished.bin" else "partial.bin");
        _ = if (finished) try w.connectSeeder(t) else try w.connectPeerWith(t, &.{0xc0});
        try w.pump(20);
        t.session.pause();
        t.session.unpause();
        try testing.expectEqual(.checking, t.session.state);
        try testing.expectEqual(finished, t.session.isFinished());
        try w.waitAttached(t);
        try testing.expectEqual(finished, t.session.isFinished());
    }
}

test "a write that outlives its torrent does not count for the next one" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    w.el.io.config.faults.write_latency_ns = 10 * std.time.ns_per_s;
    const removed = try w.add("removed.bin");
    _ = try w.connectSeeder(removed);
    try w.pump(5);
    try testing.expect(w.el.pending_writes.count() > 0);
    removed.session.stop();

    const next = try w.add("next.bin");
    try testing.expect(w.el.pending_writes.count() > 0);
    // An op that has not reached the kernel yet would write to whichever file
    // has the fd number by then, so the number must not be free.
    try testing.expect(next.fd != removed.fd);
    try w.pump(50);
    try testing.expectEqual(0, w.el.pending_writes.count());
    try testing.expectEqual(0, w.el.retired_stores.items.len);
    try testing.expectEqual(0, next.stats().pieces_have);
}

test "a write cut short is not continued after its torrent is gone" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    w.el.io.config.faults.write_latency_ns = 10 * std.time.ns_per_s;
    const t = try w.add("short.bin");
    try w.el.io.setFdFault(t.fd, .{ .max_write = piece_size / 4 });
    _ = try w.connectSeeder(t);
    try w.pump(5);
    const written = if (w.el.io.file_state.get(t.fd)) |file| file.pending_dirty.count() else 0;
    try testing.expect(written < t.data.len);
    try testing.expect(w.el.pending_writes.count() > 0);

    t.session.stop();
    try w.pump(200);
    try testing.expectEqual(0, w.el.pending_writes.count());
    // Each write that was in flight may still reach the file, once.
    try testing.expect(w.el.io.file_state.get(t.fd).?.pending_dirty.count() <= piece_count * piece_size / 4);
}

test "a recheck keeps what was downloaded before it and during it" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    const t = try w.add("check.bin");
    const first = try w.connectPeerWith(t, &.{0x80});
    try w.pump(20);
    try testing.expectEqual(1, t.stats().pieces_have);
    w.el.removePeer(first);

    // The recheck reads all pieces before the second and third are there, but
    // the hash of the first one takes a while.
    const faults = &w.el.hasher.?.sim.faults;
    faults.verify_result_delay_ticks_min = 40;
    faults.verify_result_delay_ticks_max = 40;
    try testing.expect(try t.session.forceRecheckLive());
    try w.pump(4);
    faults.* = .{};
    const second = try w.connectPeerWith(t, &.{0xe0});
    try w.pump(10);
    try testing.expectEqual(1, w.el.rechecks.items.len);
    try testing.expectEqual(3, t.stats().pieces_have);
    // Nobody is left to download a lost piece from again.
    w.el.removePeer(second);
    try w.pump(80);
    try testing.expectEqual(0, w.el.rechecks.items.len);
    try testing.expectEqual(3, t.stats().pieces_have);
    try testing.expectEqual(0, t.stats().total_wasted);

    _ = try w.connectSeeder(t);
    try w.pump(20);
    try testing.expectEqual(.seeding, t.stats().state);
    try testing.expectEqual(piece_count, try w.piecesInResumeDb(t));
}

test "a download that ends during a recheck leaves the hashes for what the recheck finds broken" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    const t = try w.add("check.bin");
    const first = try w.connectPeerWith(t, &.{0x80});
    try w.pump(20);
    w.el.removePeer(first);

    try w.el.io.setFileBytes(t.fd, &@as([piece_size]u8, @splat(0xee)));
    w.el.io.config.faults.read_latency_ns = 5 * std.time.ns_per_s;
    try testing.expect(try t.session.forceRecheckLive());
    try w.pump(1);
    const second = try w.connectSeeder(t);
    try w.pump(10);
    try testing.expectEqual(piece_count, t.stats().pieces_have);
    w.el.removePeer(second);
    try w.pump(80);
    try testing.expectEqual(piece_count - 1, t.stats().pieces_have);

    _ = try w.connectSeeder(t);
    try w.pump(20);
    try testing.expectEqual(.seeding, t.stats().state);
    try testing.expectEqual(0, t.stats().total_wasted);
}

test "a download that ends during a recheck is announced as completed" {
    for ([_]bool{ true, false }) |downloads| {
        var w: World = undefined;
        try w.init();
        defer w.deinit();
        const t = try w.add("check.bin");
        const executor = try TorrentSession.HttpExecutor.create(testing.allocator, &w.el.io, .{});
        defer executor.destroy();
        if (!downloads) _ = try w.connectSeeder(t);
        try w.pump(20);

        w.el.hasher.?.sim.setFaults(.{ .verify_result_delay_ticks_min = 40, .verify_result_delay_ticks_max = 40 });
        if (downloads) try w.el.io.setFileBytes(t.fd, t.data[0..piece_size]);
        try testing.expect(try t.session.forceRecheckLive());
        try w.pump(4);
        w.el.hasher.?.sim.setFaults(.{});
        if (downloads) _ = try w.connectSeeder(t);
        try w.pump(10);
        try testing.expectEqual(1, w.el.rechecks.items.len);
        try testing.expectEqual(null, t.session.unconfirmed_event);

        t.session.tracker_executor = executor;
        defer t.session.cancelTrackerRequests();
        for (0..80) |_| {
            if (w.el.rechecks.items.len == 0) break;
            try w.pump(1);
        }
        try w.pump(1);
        try testing.expectEqual(.seeding, t.stats().state);
        // Nothing is announced for a torrent that was complete before.
        const event: ?varuna.tracker.announce.Request.Event = if (downloads) .completed else null;
        try testing.expectEqual(event, t.session.unconfirmed_event);
    }
}

test "a file that an older version put outside its folder is left alone and not trusted" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    const t = try w.create("folder", .folder);
    const old_path = try fs.path.join(w.arena.allocator(), &.{ t.session.save_path, "a.bin" });
    try fs.cwd().makePath(t.session.save_path);
    try fs.cwd().writeFile(.{ .sub_path = old_path, .data = &t.data });
    {
        var db = try ResumeDb.open(w.db_path);
        defer db.close();
        try db.replaceCompletePieces(t.session.info_hash, &.{ 0, 1, 2, 3 });
    }
    t.session.start();
    try w.waitAttached(t);
    try testing.expectEqual(0, t.stats().pieces_have);
    try testing.expectEqualStrings("folder/a.bin", t.session.session.?.manifest.files[0].relative_path);
    const old = try fs.cwd().readFileAlloc(w.arena.allocator(), old_path, 1024);
    try testing.expectEqualSlices(u8, &t.data, old);

    // The file that is in the right place now is trusted as usual.
    _ = try w.connectSeeder(t);
    try w.pump(40);
    try testing.expectEqual(.seeding, t.stats().state);
    t.session.pause();
    t.session.unpause();
    try w.waitAttached(t);
    try testing.expectEqual(piece_count, t.stats().pieces_have);
}

const RecheckMutation = struct {
    const Ctx = struct {
        state: *RecheckMutation,
    };

    el: *EventLoop,
    session: *const varuna.torrent.session.Session,
    fds: []const posix.fd_t,
    replacement_devices: []const ?StorageDevice,
    earlier_ctxs: [2]?*anyopaque = .{ null, null },
    replacement_ctxs: [2]?*anyopaque = .{ null, null },
    completed: usize = 0,
    mutated: bool = false,
    replacement_started: bool = false,
    len_preserved: bool = false,
    failed: bool = false,

    fn count(rc: *EventLoop.AsyncRecheck) void {
        const ctx: *Ctx = @ptrCast(@alignCast(rc.caller_ctx.?));
        ctx.state.completed += 1;
    }

    fn middle(rc: *EventLoop.AsyncRecheck) void {
        const ctx: *Ctx = @ptrCast(@alignCast(rc.caller_ctx.?));
        const self = ctx.state;
        self.completed += 1;
        if (self.mutated) return;
        self.mutated = true;
        const before = self.el.rechecks.items.len;
        for (self.earlier_ctxs) |ctx_ptr| _ = self.el.cancelRechecksOf(ctx_ptr.?);
        for (self.replacement_ctxs) |ctx_ptr| {
            self.el.startRecheckOf(
                self.session,
                self.fds,
                self.replacement_devices,
                4,
                null,
                null,
                null,
                ctx_ptr.?,
            ) catch {
                self.failed = true;
                return;
            };
        }
        self.replacement_started = true;
        self.len_preserved = self.el.rechecks.items.len == before;
    }
};

fn addDeviceContext(el: *EventLoop, fds: []const posix.fd_t, devices: []const ?StorageDevice, seed: u8) !TorrentId {
    return el.addTorrentContext(.{
        .shared_fds = fds,
        .shared_file_devices = devices,
        .info_hash = @splat(seed),
        .peer_id = @splat(seed +% 1),
    });
}

test "device-wide errors stop every torrent on the same device and not another" {
    var el = try EventLoop.initBareWithIO(testing.allocator, try SimIO.init(testing.allocator, .{}), 0);
    defer el.deinit();
    const one = [_]posix.fd_t{0};
    const dev_one = [_]?StorageDevice{StorageDevice.single(1)};
    const dev_two = [_]?StorageDevice{StorageDevice.single(2)};
    const a = try addDeviceContext(&el, &one, &dev_one, 1);
    const b = try addDeviceContext(&el, &one, &dev_one, 3);
    const c = try addDeviceContext(&el, &one, &dev_two, 5);

    for ([_]anyerror{
        error.NoSpaceLeft,
        error.DiskQuota,
        error.NoDevice,
        error.ReadOnlyFileSystem,
        error.SocketNotConnected,
        error.DiskIoTimeout,
    }) |err| {
        for ([_]TorrentId{ a, b, c }) |tid| el.getTorrentContext(tid).?.disk.failure = null;
        disk_io.failTorrent(&el, a, .{ .operation = .write, .err = err, .file_index = 0, .piece_index = 7 });
        try testing.expectEqual(err, el.getTorrentContext(a).?.disk.failure.?.err);
        try testing.expectEqual(@as(?u32, 0), el.getTorrentContext(a).?.disk.failure.?.file_index);
        try testing.expectEqual(@as(?u32, 7), el.getTorrentContext(a).?.disk.failure.?.piece_index);
        try testing.expectEqual(err, el.getTorrentContext(b).?.disk.failure.?.err);
        try testing.expectEqual(@as(?u32, 0), el.getTorrentContext(b).?.disk.failure.?.file_index);
        try testing.expectEqual(@as(?u32, null), el.getTorrentContext(b).?.disk.failure.?.piece_index);
        try testing.expectEqual(@as(?disk_failure.Failure, null), el.getTorrentContext(c).?.disk.failure);
    }
}

test "file-local disk errors fail only the torrent where they happened" {
    var el = try EventLoop.initBareWithIO(testing.allocator, try SimIO.init(testing.allocator, .{}), 0);
    defer el.deinit();
    const one = [_]posix.fd_t{0};
    const dev_one = [_]?StorageDevice{StorageDevice.single(1)};
    const a = try addDeviceContext(&el, &one, &dev_one, 1);
    const b = try addDeviceContext(&el, &one, &dev_one, 3);

    for ([_]anyerror{
        error.FileNotFound,
        error.StaleFileHandle,
        error.InputOutput,
        error.AccessDenied,
        error.PermissionDenied,
        error.BadFileDescriptor,
        error.UnexpectedEndOfFile,
        error.FileTooBig,
        error.ContradictoryHashes,
    }) |err| {
        for ([_]TorrentId{ a, b }) |tid| el.getTorrentContext(tid).?.disk.failure = null;
        disk_io.failTorrent(&el, a, .{ .operation = .write, .err = err, .file_index = 0 });
        try testing.expectEqual(err, el.getTorrentContext(a).?.disk.failure.?.err);
        try testing.expectEqual(@as(?disk_failure.Failure, null), el.getTorrentContext(b).?.disk.failure);
    }
}

test "device zero is a real identity while an unknown device never matches" {
    var el = try EventLoop.initBareWithIO(testing.allocator, try SimIO.init(testing.allocator, .{}), 0);
    defer el.deinit();
    const one = [_]posix.fd_t{0};
    const dev_zero = [_]?StorageDevice{StorageDevice.single(0)};
    const dev_unknown = [_]?StorageDevice{null};
    const a = try addDeviceContext(&el, &one, &dev_zero, 1);
    const b = try addDeviceContext(&el, &one, &dev_zero, 3);
    const c = try addDeviceContext(&el, &one, &dev_unknown, 5);
    const d = try addDeviceContext(&el, &one, &dev_unknown, 7);

    disk_io.failTorrent(&el, a, .{ .operation = .write, .err = error.NoSpaceLeft, .file_index = 0 });
    try testing.expect(el.getTorrentContext(a).?.disk.failure != null);
    try testing.expect(el.getTorrentContext(b).?.disk.failure != null);
    try testing.expectEqual(@as(?disk_failure.Failure, null), el.getTorrentContext(c).?.disk.failure);
    try testing.expectEqual(@as(?disk_failure.Failure, null), el.getTorrentContext(d).?.disk.failure);

    for ([_]TorrentId{ a, b, c, d }) |tid| el.getTorrentContext(tid).?.disk.failure = null;
    disk_io.failTorrent(&el, c, .{ .operation = .write, .err = error.NoSpaceLeft, .file_index = 0 });
    try testing.expect(el.getTorrentContext(c).?.disk.failure != null);
    try testing.expectEqual(@as(?disk_failure.Failure, null), el.getTorrentContext(d).?.disk.failure);
    try testing.expectEqual(@as(?disk_failure.Failure, null), el.getTorrentContext(a).?.disk.failure);
    try testing.expectEqual(@as(?disk_failure.Failure, null), el.getTorrentContext(b).?.disk.failure);
}

test "device faults do not propagate through another device of a multi-device torrent" {
    var el = try EventLoop.initBareWithIO(testing.allocator, try SimIO.init(testing.allocator, .{}), 0);
    defer el.deinit();
    const fds_one = [_]posix.fd_t{0};
    const dev_one = [_]?StorageDevice{StorageDevice.single(1)};
    const fds_two = [_]posix.fd_t{ 0, 0 };
    const dev_both = [_]?StorageDevice{ StorageDevice.single(1), StorageDevice.single(2) };
    const dev_two = [_]?StorageDevice{StorageDevice.single(2)};
    const a = try addDeviceContext(&el, &fds_one, &dev_one, 1);
    const b = try addDeviceContext(&el, &fds_two, &dev_both, 3);
    const d = try addDeviceContext(&el, &fds_one, &dev_two, 5);

    disk_io.failTorrent(&el, a, .{ .operation = .write, .err = error.NoSpaceLeft, .file_index = 0 });
    try testing.expectEqual(@as(?u32, 0), el.getTorrentContext(b).?.disk.failure.?.file_index);
    try testing.expectEqual(@as(?disk_failure.Failure, null), el.getTorrentContext(d).?.disk.failure);

    for ([_]TorrentId{ a, b, d }) |tid| el.getTorrentContext(tid).?.disk.failure = null;
    disk_io.failTorrent(&el, b, .{ .operation = .write, .err = error.NoSpaceLeft, .file_index = 1 });
    try testing.expectEqual(@as(?u32, 1), el.getTorrentContext(b).?.disk.failure.?.file_index);
    try testing.expectEqual(@as(?u32, 0), el.getTorrentContext(d).?.disk.failure.?.file_index);
    try testing.expectEqual(@as(?disk_failure.Failure, null), el.getTorrentContext(a).?.disk.failure);
}

test "a sibling failure uses its own matching file index, not the origin's" {
    var el = try EventLoop.initBareWithIO(testing.allocator, try SimIO.init(testing.allocator, .{}), 0);
    defer el.deinit();
    const origin_fds = [_]posix.fd_t{ 0, 0 };
    const origin_devices = [_]?StorageDevice{ StorageDevice.single(1), StorageDevice.single(2) };
    const sibling_fds = [_]posix.fd_t{0};
    const sibling_devices = [_]?StorageDevice{StorageDevice.single(2)};
    const origin = try addDeviceContext(&el, &origin_fds, &origin_devices, 1);
    const sibling = try addDeviceContext(&el, &sibling_fds, &sibling_devices, 3);

    disk_io.failTorrent(&el, origin, .{
        .operation = .write,
        .err = error.NoSpaceLeft,
        .file_index = 1,
        .piece_index = 9,
    });
    try testing.expectEqual(@as(?u32, 1), el.getTorrentContext(origin).?.disk.failure.?.file_index);
    try testing.expectEqual(@as(?u32, 9), el.getTorrentContext(origin).?.disk.failure.?.piece_index);
    try testing.expectEqual(@as(?u32, 0), el.getTorrentContext(sibling).?.disk.failure.?.file_index);
    try testing.expectEqual(@as(?u32, null), el.getTorrentContext(sibling).?.disk.failure.?.piece_index);
}

test "a device-wide error stops every torrent on that device and leaves another device running" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    const a = try w.add("a.bin");
    const b = try w.add("b.bin");
    const c = try w.add("c.bin");
    try w.setDevice(a, 1);
    try w.setDevice(b, 1);
    try w.setDevice(c, 2);
    try w.el.io.setFdFault(a.fd, .{ .write = error.NoSpaceLeft });
    _ = try w.connectSeeder(a);
    _ = try w.connectSeeder(b);
    _ = try w.connectSeeder(c);

    try w.pump(80);
    try w.expectStopped(a, "disk full", "NoSpaceLeft");
    try w.expectStopped(b, "disk full", "NoSpaceLeft");
    try testing.expectEqual(.seeding, c.stats().state);
    try testing.expectEqual(@as(?[]const u8, null), c.stats().error_msg);
    try testing.expectEqual(piece_count, c.stats().pieces_have);
}

test "a sibling with fewer files gets its own valid file index" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    const origin = try w.create("origin", .two_files);
    origin.session.start();
    try w.waitAttached(origin);
    const sibling = try w.add("sibling.bin");
    try w.setDevice(origin, 1);
    try w.setDevice(sibling, 1);

    // The origin fails on its second file; the sibling has only one.
    disk_io.failTorrent(&w.el, origin.session.torrent_id_in_shared.?, .{
        .operation = .write,
        .err = error.NoSpaceLeft,
        .file_index = 1,
    });
    const sibling_tc = w.el.getTorrentContext(sibling.session.torrent_id_in_shared.?).?;
    try testing.expectEqual(@as(?u32, 0), sibling_tc.disk.failure.?.file_index);
    try testing.expectEqual(@as(?u32, null), sibling_tc.disk.failure.?.piece_index);

    try w.pump(1);
    try testing.expectEqual(.@"error", origin.stats().state);
    try testing.expectEqual(.@"error", sibling.stats().state);
    const msg = sibling.stats().error_msg orelse return error.NoReason;
    try testing.expect(std.mem.indexOf(u8, msg, "sibling.bin") != null);
    try testing.expect(std.mem.indexOf(u8, msg, "NoSpaceLeft") != null);
}

test "a device-wide failure also stops active rechecks on the same device" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    const a = try w.add("ra.bin");
    const b = try w.add("rb.bin");
    const c = try w.add("rc.bin");
    _ = try w.connectSeeder(a);
    _ = try w.connectSeeder(b);
    _ = try w.connectSeeder(c);
    try w.pump(20);
    try testing.expectEqual(.seeding, a.stats().state);
    try w.setDevice(a, 1);
    try w.setDevice(b, 1);
    try w.setDevice(c, 2);

    w.el.io.config.faults.read_latency_ns = 5 * std.time.ns_per_s;
    try testing.expect(try a.session.forceRecheckLive());
    try testing.expect(try b.session.forceRecheckLive());
    try testing.expect(try c.session.forceRecheckLive());
    try w.pump(1);
    try testing.expectEqual(@as(usize, 3), w.el.rechecks.items.len);

    disk_io.failDevice(&w.el, StorageDevice.single(1), .{ .operation = .read, .err = error.NoDevice, .file_index = 0 }, null);
    var recheck_failures: usize = 0;
    for (w.el.rechecks.items) |rc| {
        if (rc.failure) |failure| {
            recheck_failures += 1;
            try testing.expectEqual(@as(?u32, 0), failure.file_index);
            try testing.expectEqual(@as(?u32, null), failure.piece_index);
        }
    }
    try testing.expectEqual(@as(usize, 2), recheck_failures);

    try w.pump(120);
    try testing.expectEqual(.@"error", a.stats().state);
    try testing.expectEqual(.@"error", b.stats().state);
    try testing.expectEqual(.seeding, c.stats().state);
}

test "a startup recheck is matched by its file device, not its placeholder torrent id" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    // The first attached torrent owns torrent id 0, but sits on another device.
    const unrelated = try w.add("other.bin");
    try w.setDevice(unrelated, 2);
    try testing.expectEqual(@as(TorrentId, 0), unrelated.session.torrent_id_in_shared.?);
    const t = try w.add("startup.bin");
    try w.setDevice(t, 1);
    try testing.expect(t.session.torrent_id_in_shared.? != 0);

    w.el.recheck_budget.max_reads = 0;
    try w.el.startRecheckOf(
        &t.session.session.?,
        t.session.shared_fds.?,
        t.session.shared_file_devices.?,
        0,
        null,
        null,
        null,
        null,
    );
    try testing.expectEqual(@as(usize, 1), w.el.rechecks.items.len);
    const rc = w.el.rechecks.items[0];
    try testing.expectEqual(@as(u32, 0), rc.torrent_id);

    disk_io.failDevice(&w.el, StorageDevice.single(1), .{ .operation = .read, .err = error.NoDevice, .file_index = 0 }, null);
    try testing.expectEqual(error.NoDevice, rc.failure.?.err);
    try testing.expectEqual(@as(?u32, 0), rc.failure.?.file_index);
    try testing.expectEqual(@as(?u32, null), rc.failure.?.piece_index);
    // The attached torrent that owns id 0 is on device 2 and must stay healthy.
    try testing.expectEqual(@as(?disk_failure.Failure, null), w.el.getTorrentContext(0).?.disk.failure);
    try testing.expectEqual(error.NoDevice, w.el.getTorrentContext(t.session.torrent_id_in_shared.?).?.disk.failure.?.err);

    try w.pump(1);
    try testing.expectEqual(.@"error", t.stats().state);
    try testing.expectEqual(@as(?disk_failure.Failure, null), w.el.getTorrentContext(0).?.disk.failure);
    try testing.expect(unrelated.stats().state != .@"error");
    try testing.expectEqual(@as(?[]const u8, null), unrelated.stats().error_msg);
    w.el.cancelAllRechecks();
}

test "device failure wakes marked rechecks when a completion mutates the recheck list" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    const t = try w.add("mutate.bin");
    try w.setDevice(t, 1);
    w.el.recheck_budget.max_reads = 0;
    const replacement_devices = [_]?StorageDevice{StorageDevice.single(2)};
    var state = RecheckMutation{
        .el = &w.el,
        .session = &t.session.session.?,
        .fds = t.session.shared_fds.?,
        .replacement_devices = &replacement_devices,
    };
    var ctx_earlier1 = RecheckMutation.Ctx{ .state = &state };
    var ctx_earlier2 = RecheckMutation.Ctx{ .state = &state };
    var ctx_middle = RecheckMutation.Ctx{ .state = &state };
    var ctx_later = RecheckMutation.Ctx{ .state = &state };
    var ctx_replacement1 = RecheckMutation.Ctx{ .state = &state };
    var ctx_replacement2 = RecheckMutation.Ctx{ .state = &state };
    const replacement1_ctx: ?*anyopaque = &ctx_replacement1;
    const replacement2_ctx: ?*anyopaque = &ctx_replacement2;
    state.earlier_ctxs = .{ &ctx_earlier1, &ctx_earlier2 };
    state.replacement_ctxs = .{ replacement1_ctx, replacement2_ctx };

    try w.el.startRecheckOf(&t.session.session.?, t.session.shared_fds.?, t.session.shared_file_devices.?, 1, null, null, RecheckMutation.count, &ctx_earlier1);
    try w.el.startRecheckOf(&t.session.session.?, t.session.shared_fds.?, t.session.shared_file_devices.?, 2, null, null, RecheckMutation.count, &ctx_earlier2);
    try w.el.startRecheckOf(&t.session.session.?, t.session.shared_fds.?, t.session.shared_file_devices.?, 3, null, null, RecheckMutation.middle, &ctx_middle);
    try w.el.startRecheckOf(&t.session.session.?, t.session.shared_fds.?, t.session.shared_file_devices.?, 4, null, null, RecheckMutation.count, &ctx_later);
    try testing.expectEqual(@as(usize, 4), w.el.rechecks.items.len);

    disk_io.failDevice(&w.el, StorageDevice.single(1), .{ .operation = .read, .err = error.NoDevice, .file_index = 0 }, null);
    try testing.expectEqual(@as(usize, 4), state.completed);
    try testing.expect(state.mutated);
    try testing.expect(state.replacement_started);
    try testing.expect(!state.failed);
    try testing.expect(state.len_preserved);

    var replacements_found: usize = 0;
    for (w.el.rechecks.items) |rc| {
        if (rc.caller_ctx == replacement1_ctx or rc.caller_ctx == replacement2_ctx) {
            replacements_found += 1;
            try testing.expectEqual(@as(?disk_failure.Failure, null), rc.failure);
        }
    }
    try testing.expectEqual(@as(usize, 2), replacements_found);
    w.el.cancelAllRechecks();
}

test "a torrent can be removed while it is rechecked" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    const t = try w.add("check.bin");
    _ = try w.connectSeeder(t);
    try w.pump(20);
    try testing.expectEqual(.seeding, t.stats().state);

    w.el.io.config.faults.read_latency_ns = 10 * std.time.ns_per_s;
    try testing.expect(try t.session.forceRecheckLive());
    try w.pump(1);
    try testing.expectEqual(1, w.el.rechecks.items.len);

    // The reads are still in flight, and the session is about to be freed.
    t.session.stop();
    try testing.expectEqual(0, w.el.rechecks.items.len);
    try testing.expectEqual(1, w.el.retired_stores.items.len);
    try w.pump(50);
    try testing.expectEqual(0, w.el.open_rechecks);
    try testing.expectEqual(0, w.el.retired_stores.items.len);
}

test "a disk deadline timeout stops same-device siblings and leaves another device serving" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    const a = try w.add("a.bin");
    const b = try w.add("b.bin");
    const c = try w.add("c.bin");
    try w.setDevice(a, 1);
    try w.setDevice(b, 1);
    try w.setDevice(c, 2);
    _ = try w.connectSeeder(b);
    _ = try w.connectSeeder(c);
    try w.pump(20);
    try testing.expectEqual(.seeding, b.stats().state);
    try testing.expectEqual(.seeding, c.stats().state);

    w.el.io.config.hostility = .none;
    w.el.io.config.faults.write_latency_ns = 10 * std.time.ns_per_s;
    w.el.io.config.faults.uncancellable_disk = true;
    w.el.disk_watchdog.timeout_ms = 1_000;
    _ = try w.connectSeeder(a);
    try w.pump(8);
    // The session notices on its next pass and detaches the failed torrent.
    try testing.expectEqual(.@"error", a.stats().state);
    try testing.expectEqual(.@"error", b.stats().state);
    try w.expectStopped(a, "storage unavailable", "DiskIoTimeout");
    try w.expectStopped(b, "storage unavailable", "DiskIoTimeout");
    try testing.expectEqual(.seeding, c.stats().state);
    try testing.expectEqual(@as(?[]const u8, null), c.stats().error_msg);
    try testing.expectEqual(@as(usize, 0), w.el.pending_writes.count());
}

test "a hung seeding read times out and keeps its buffer until the late completion" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    const bad = try w.add("bad.bin");
    const good = try w.add("good.bin");
    const bad_slot = try w.connectSeeder(bad);
    _ = try w.connectSeeder(good);
    try w.pump(20);
    try testing.expectEqual(.seeding, bad.stats().state);
    try testing.expectEqual(.seeding, good.stats().state);

    w.el.io.config.hostility = .none;
    w.el.io.config.faults.read_latency_ns = 10 * std.time.ns_per_s;
    w.el.io.config.faults.uncancellable_disk = true;
    w.el.disk_watchdog.timeout_ms = 1_000;

    const request = [_]u8{ 0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0, piece_size };
    varuna.io.seed_handler.servePieceRequest(&w.el, bad_slot, &request);
    try w.pump(1);
    try testing.expectEqual(@as(usize, 1), w.el.pending_reads.items.len);

    try w.pump(10);
    try testing.expectEqual(0, bad.stats().total_uploaded);
    const msg = bad.stats().error_msg orelse return error.NoReason;
    try testing.expect(std.mem.indexOf(u8, msg, "DiskIoTimeout") != null);
    try testing.expect(std.mem.indexOf(u8, msg, "could not read") != null);
    // The logical failure happened, but the physical read still owns its buffer.
    try testing.expectEqual(@as(usize, 1), w.el.pending_reads.items.len);
    try testing.expectEqual(@as(usize, 1), w.el.disk_watchdog.expired_pending);

    try w.pump(40);
    try testing.expectEqual(@as(usize, 0), w.el.pending_reads.items.len);
    try testing.expectEqual(@as(usize, 0), w.el.disk_watchdog.expired_pending);
    try testing.expectEqual(.seeding, good.stats().state);
    // Nothing was served from the timed-out torrent.
    try testing.expectEqual(0, bad.stats().total_uploaded);
}

test "a startup recheck timeout stops that session immediately without touching torrent id zero elsewhere" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    const unrelated = try w.add("other.bin");
    try w.setDevice(unrelated, 2);
    try testing.expectEqual(@as(TorrentId, 0), unrelated.session.torrent_id_in_shared.?);
    try testing.expect(unrelated.session.store != null);

    const t = try w.create("startup.bin", .file);
    t.session.startup_recheck_requested = true;
    t.session.start();
    try World.waitForStartWorker(&t.session);
    try w.keepDiskContents(t);

    w.el.io.config.hostility = .none;
    w.el.io.config.faults.read_latency_ns = 10 * std.time.ns_per_s;
    w.el.io.config.faults.uncancellable_disk = true;
    w.el.disk_watchdog.timeout_ms = 1_000;
    try testing.expect(t.session.integrateIntoEventLoop());
    try testing.expectEqual(@as(usize, 1), w.el.rechecks.items.len);
    try testing.expectEqual(@as(u32, 0), w.el.rechecks.items[0].torrent_id);
    // Assign the startup torrent's files to device 1 after the recheck began.
    @memset(t.session.shared_file_devices.?, @as(?StorageDevice, StorageDevice.single(1)));
    try testing.expectEqual(@as(?disk_failure.Failure, null), w.el.getTorrentContext(0).?.disk.failure);

    w.el.clock.advanceMs(1_000);
    try w.el.tick();
    // The owner is notified immediately, while the read remains physically stuck.
    try testing.expectEqual(.@"error", t.session.state);
    const msg = t.session.error_message orelse return error.NoReason;
    try testing.expect(std.mem.indexOf(u8, msg, "DiskIoTimeout") != null);
    try testing.expectEqual(@as(usize, 0), w.el.rechecks.items.len);
    try testing.expectEqual(@as(usize, 4), w.el.disk_watchdog.expired_pending);
    try testing.expectEqual(@as(?disk_failure.Failure, null), w.el.getTorrentContext(0).?.disk.failure);
    try testing.expect(unrelated.stats().state != .@"error");
    try testing.expectEqual(@as(?[]const u8, null), unrelated.stats().error_msg);

    // Let the physical reads complete and release the pinned recheck.
    try w.el.io.advance(10 * std.time.ns_per_s);
    try w.el.tick();
    try testing.expectEqual(@as(u32, 0), w.el.open_rechecks);
    try testing.expectEqual(@as(usize, 0), w.el.disk_watchdog.expired_pending);
    t.session.stop();
    unrelated.session.stop();
    try w.pump(5);
}

test "a hung write on one retired store does not keep another retired store open" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    w.el.io.config.hostility = .none;
    w.el.io.config.faults.write_latency_ns = 10 * std.time.ns_per_s;
    const held = try w.add("held.bin");
    _ = try w.connectSeeder(held);
    try w.pump(5);
    try testing.expect(w.el.pending_writes.count() > 0);
    held.session.stop();
    try testing.expectEqual(@as(usize, 1), w.el.retired_stores.items.len);

    const fresh = try w.add("fresh.bin");
    try testing.expectEqual(@as(usize, 1), w.el.retired_stores.items.len);
    fresh.session.stop();
    // The fresh store has no disk work of its own, so it retires at once even
    // though the held torrent still has a write out.
    try testing.expectEqual(@as(usize, 1), w.el.retired_stores.items.len);

    try w.pump(50);
    try testing.expectEqual(@as(usize, 0), w.el.retired_stores.items.len);
    try testing.expectEqual(@as(usize, 0), w.el.pending_writes.count());
}
test "a destroyed recheck timeout uses its snapshotted device after session slices are freed" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    const t = try w.add("moving.bin");
    _ = try w.connectSeeder(t);
    try w.pump(20);
    try testing.expectEqual(.seeding, t.stats().state);
    try w.setDevice(t, 1);
    const sibling = try w.add("sibling.bin");
    try w.setDevice(sibling, 1);

    w.el.io.config.hostility = .none;
    w.el.io.config.faults.read_latency_ns = 10 * std.time.ns_per_s;
    w.el.io.config.faults.uncancellable_disk = true;
    w.el.disk_watchdog.timeout_ms = 1_000;
    try testing.expect(try t.session.forceRecheckLive());
    try w.pump(1);
    try testing.expectEqual(@as(usize, 1), w.el.rechecks.items.len);

    // Stopping frees shared_fds and shared_file_devices while the read is hung.
    t.session.stop();
    try testing.expectEqual(@as(usize, 0), w.el.rechecks.items.len);
    try testing.expectEqual(@as(usize, 1), w.el.open_rechecks);

    try w.pump(8);
    try testing.expectEqual(.@"error", sibling.stats().state);
    try w.expectStopped(sibling, "storage unavailable", "DiskIoTimeout");

    // The late read still completes and releases the pinned recheck.
    try w.pump(50);
    try testing.expectEqual(@as(u32, 0), w.el.open_rechecks);
    try testing.expectEqual(@as(usize, 0), w.el.disk_watchdog.expired_pending);
}

test "canceling many concurrent hung rechecks tracks every ending recheck" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    const t = try w.add("many.bin");
    const unrelated = try w.add("unrelated.bin");

    w.el.io.config.hostility = .none;
    w.el.io.config.faults.read_latency_ns = 10 * std.time.ns_per_s;
    w.el.io.config.faults.uncancellable_disk = true;
    w.el.recheck_budget.max_reads = 1_000;
    const tid = t.session.torrent_id_in_shared.?;
    for (0..20) |_| {
        try w.el.startRecheckOf(
            &t.session.session.?,
            t.session.shared_fds.?,
            t.session.shared_file_devices orelse &.{},
            tid,
            null,
            null,
            null,
            null,
        );
    }
    try testing.expectEqual(@as(usize, 20), w.el.rechecks.items.len);
    try testing.expectEqual(@as(u32, 20), w.el.open_rechecks);

    w.el.cancelAllRechecks();
    try testing.expectEqual(@as(usize, 0), w.el.rechecks.items.len);
    try testing.expectEqual(@as(usize, 0), w.el.untracked_ending_rechecks);
    try testing.expectEqual(@as(usize, 20), w.el.ending_rechecks.items.len);
    try testing.expectEqual(@as(u32, 20), w.el.open_rechecks);

    // An unrelated store retires cleanly while all ending rechecks hang.
    unrelated.session.stop();
    try testing.expectEqual(@as(usize, 0), w.el.retired_stores.items.len);

    try w.el.io.advance(10 * std.time.ns_per_s);
    try w.el.tick();
    try testing.expectEqual(@as(usize, 0), w.el.ending_rechecks.items.len);
    try testing.expectEqual(@as(u32, 0), w.el.open_rechecks);
    t.session.stop();
    try w.pump(5);
}

test "a late physical completion after a fresh torrent starts does not fail the fresh torrent" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    w.el.io.config.hostility = .none;
    w.el.io.config.faults.write_latency_ns = 10 * std.time.ns_per_s;
    w.el.io.config.faults.uncancellable_disk = true;
    w.el.disk_watchdog.timeout_ms = 1_000;

    const old = try w.add("old.bin");
    try w.setDevice(old, 1);
    _ = try w.connectSeeder(old);
    try w.pump(8);
    try testing.expectEqual(.@"error", old.stats().state);
    try testing.expect(old.session.torrent_id_in_shared == null);
    try testing.expect(w.el.pending_writes.count() > 0);

    const fresh = try w.add("fresh.bin");
    try w.setDevice(fresh, 1);
    const fresh_tid = fresh.session.torrent_id_in_shared.?;
    try testing.expect(w.el.getTorrentContext(fresh_tid) != null);
    try testing.expectEqual(@as(?disk_failure.Failure, null), w.el.getTorrentContext(fresh_tid).?.disk.failure);

    // Deliver the old op's late completion. Its timeout was already reported,
    // so it must not fail the new torrent on the same device.
    try w.pump(50);
    try testing.expectEqual(@as(usize, 0), w.el.pending_writes.count());
    try testing.expect(w.el.getTorrentContext(fresh_tid) != null);
    try testing.expectEqual(@as(?disk_failure.Failure, null), w.el.getTorrentContext(fresh_tid).?.disk.failure);
    try testing.expect(fresh.stats().state != .@"error");
}

fn addTopologyContext(
    el: *EventLoop,
    fds: []const posix.fd_t,
    devices: []const ?StorageDevice,
    seed: u8,
    tracker: ?*PieceTracker,
) !TorrentId {
    return el.addTorrentContext(.{
        .shared_fds = fds,
        .shared_file_devices = devices,
        .piece_tracker = tracker,
        .info_hash = @splat(seed),
        .peer_id = @splat(seed +% 1),
    });
}

fn completeTracker(allocator: std.mem.Allocator) !PieceTracker {
    var bits = try Bitfield.init(allocator, 1);
    defer bits.deinit(allocator);
    try bits.set(0);
    return PieceTracker.init(allocator, 1, 32, 32, &bits, 32);
}

const PoolWrite = struct {
    el: *EventLoop,
    result: ?anyerror!usize = null,
    completion: ifc.Completion = .{},

    fn done(ud: ?*anyopaque, _: *ifc.Completion, result: ifc.Result) ifc.CallbackAction {
        const self: *@This() = @ptrCast(@alignCast(ud.?));
        self.result = result.write;
        return .disarm;
    }

    fn wait(self: *@This()) !void {
        for (0..100) |_| {
            if (self.result) |result| {
                _ = try result;
                return;
            }
            try self.el.io.tick(0);
        }
        return error.OperationStalled;
    }
};

test "mergerfs branch faults stop only the affected backing and dead FUSE stops the mount" {
    var el = try EventLoop.initBareWithIO(testing.allocator, try SimIO.init(testing.allocator, .{}), 0);
    defer el.deinit();
    const one = [_]posix.fd_t{0};
    const branch_one = [_]?StorageDevice{.{ .backing = 1, .mount = 100, .multi_device_pool = false }};
    const branch_two = [_]?StorageDevice{.{ .backing = 2, .mount = 100, .multi_device_pool = false }};
    const a = try addTopologyContext(&el, &one, &branch_one, 1, null);
    const b = try addTopologyContext(&el, &one, &branch_one, 3, null);
    const c = try addTopologyContext(&el, &one, &branch_two, 5, null);

    for ([_]anyerror{ error.NoSpaceLeft, error.DiskQuota, error.DiskIoTimeout }) |err| {
        for ([_]TorrentId{ a, b, c }) |tid| el.getTorrentContext(tid).?.disk.failure = null;
        disk_io.failTorrent(&el, a, .{ .operation = .write, .err = err, .file_index = 0, .piece_index = 7 });
        try testing.expectEqual(err, el.getTorrentContext(a).?.disk.failure.?.err);
        try testing.expectEqual(err, el.getTorrentContext(b).?.disk.failure.?.err);
        try testing.expectEqual(@as(?disk_failure.Failure, null), el.getTorrentContext(c).?.disk.failure);
    }

    // ENOTCONN means the FUSE daemon behind the whole mount is gone.
    for ([_]TorrentId{ a, b, c }) |tid| el.getTorrentContext(tid).?.disk.failure = null;
    disk_io.failTorrent(&el, a, .{ .operation = .write, .err = error.SocketNotConnected, .file_index = 0 });
    try testing.expectEqual(error.SocketNotConnected, el.getTorrentContext(a).?.disk.failure.?.err);
    try testing.expectEqual(error.SocketNotConnected, el.getTorrentContext(b).?.disk.failure.?.err);
    try testing.expectEqual(error.SocketNotConnected, el.getTorrentContext(c).?.disk.failure.?.err);
}

test "pure read-only seed survives a full disk while downloading siblings stop" {
    var el = try EventLoop.initBareWithIO(testing.allocator, try SimIO.init(testing.allocator, .{}), 0);
    defer el.deinit();
    var seed_tracker = try completeTracker(testing.allocator);
    defer seed_tracker.deinit(testing.allocator);
    const one = [_]posix.fd_t{0};
    const disk = [_]?StorageDevice{StorageDevice.single(1)};
    const a = try addTopologyContext(&el, &one, &disk, 1, null);
    const b = try addTopologyContext(&el, &one, &disk, 3, null);
    const c = try addTopologyContext(&el, &one, &disk, 5, &seed_tracker);

    for ([_]anyerror{ error.NoSpaceLeft, error.DiskQuota }) |err| {
        for ([_]TorrentId{ a, b, c }) |tid| el.getTorrentContext(tid).?.disk.failure = null;
        disk_io.failTorrent(&el, a, .{ .operation = .write, .err = err, .file_index = 0 });
        try testing.expectEqual(err, el.getTorrentContext(a).?.disk.failure.?.err);
        try testing.expectEqual(err, el.getTorrentContext(b).?.disk.failure.?.err);
        try testing.expectEqual(@as(?disk_failure.Failure, null), el.getTorrentContext(c).?.disk.failure);
    }

    // A complete seed with dirty or un-synced durability state is still stopped.
    for ([_]TorrentId{ a, b, c }) |tid| el.getTorrentContext(tid).?.disk.failure = null;
    el.getTorrentContext(c).?.dirty_writes_since_sync = 1;
    disk_io.failTorrent(&el, a, .{ .operation = .write, .err = error.NoSpaceLeft, .file_index = 0 });
    try testing.expectEqual(error.NoSpaceLeft, el.getTorrentContext(c).?.disk.failure.?.err);
    el.getTorrentContext(c).?.dirty_writes_since_sync = 0;

    for ([_]TorrentId{ a, b, c }) |tid| el.getTorrentContext(tid).?.disk.failure = null;
    try el.getTorrentContext(c).?.pending_resume_durability.append(testing.allocator, 0);
    disk_io.failTorrent(&el, a, .{ .operation = .write, .err = error.DiskQuota, .file_index = 0 });
    try testing.expectEqual(error.DiskQuota, el.getTorrentContext(c).?.disk.failure.?.err);
    el.getTorrentContext(c).?.pending_resume_durability.deinit(testing.allocator);
    el.getTorrentContext(c).?.pending_resume_durability = .empty;

    // Non-space device errors stop the seed too.
    for ([_]anyerror{ error.NoDevice, error.ReadOnlyFileSystem, error.SocketNotConnected }) |err| {
        for ([_]TorrentId{ a, b, c }) |tid| el.getTorrentContext(tid).?.disk.failure = null;
        disk_io.failTorrent(&el, a, .{ .operation = .write, .err = err, .file_index = 0 });
        try testing.expectEqual(err, el.getTorrentContext(a).?.disk.failure.?.err);
        try testing.expectEqual(err, el.getTorrentContext(b).?.disk.failure.?.err);
        try testing.expectEqual(err, el.getTorrentContext(c).?.disk.failure.?.err);
    }
}

test "multi-device pool timeout stops one torrent until a distinct source confirms within 120 s" {
    var el = try EventLoop.initBareWithIO(testing.allocator, try SimIO.init(testing.allocator, .{}), 0);
    defer el.deinit();
    el.clock = varuna.runtime.Clock.simAtMs(1_000_000);
    const one = [_]posix.fd_t{0};
    const pool = [_]?StorageDevice{.{ .backing = 50, .mount = 50, .multi_device_pool = true }};
    const a = try addTopologyContext(&el, &one, &pool, 1, null);
    const b = try addTopologyContext(&el, &one, &pool, 3, null);
    const c = try addTopologyContext(&el, &one, &pool, 5, null);
    const failure: disk_failure.Failure = .{ .operation = .write, .err = error.DiskIoTimeout, .file_index = 0 };

    disk_io.failTorrent(&el, a, failure);
    try testing.expectEqual(error.DiskIoTimeout, el.getTorrentContext(a).?.disk.failure.?.err);
    try testing.expectEqual(@as(?disk_failure.Failure, null), el.getTorrentContext(b).?.disk.failure);
    try testing.expectEqual(@as(?disk_failure.Failure, null), el.getTorrentContext(c).?.disk.failure);

    // A duplicate timeout from the same source never confirms the pool.
    disk_io.failDevice(&el, pool[0].?, failure, a);
    try testing.expectEqual(@as(?disk_failure.Failure, null), el.getTorrentContext(b).?.disk.failure);
    try testing.expectEqual(@as(?disk_failure.Failure, null), el.getTorrentContext(c).?.disk.failure);

    // A second distinct torrent inside 120 s confirms the pool is wedged.
    el.clock.advanceMs(60_000);
    disk_io.failTorrent(&el, b, failure);
    try testing.expectEqual(error.DiskIoTimeout, el.getTorrentContext(b).?.disk.failure.?.err);
    try testing.expectEqual(error.DiskIoTimeout, el.getTorrentContext(c).?.disk.failure.?.err);
}

test "multi-device pool timeout entry expires after 120 s and non-timeout faults propagate at once" {
    var el = try EventLoop.initBareWithIO(testing.allocator, try SimIO.init(testing.allocator, .{}), 0);
    defer el.deinit();
    el.clock = varuna.runtime.Clock.simAtMs(1_000_000);
    const one = [_]posix.fd_t{0};
    const pool = [_]?StorageDevice{.{ .backing = 50, .mount = 50, .multi_device_pool = true }};
    const a = try addTopologyContext(&el, &one, &pool, 1, null);
    const b = try addTopologyContext(&el, &one, &pool, 3, null);
    const c = try addTopologyContext(&el, &one, &pool, 5, null);
    const timeout: disk_failure.Failure = .{ .operation = .read, .err = error.DiskIoTimeout, .file_index = 0 };

    disk_io.failTorrent(&el, a, timeout);
    el.clock.advanceMs(disk_failure.timeout_confirm_window_ms + 1);
    disk_io.failTorrent(&el, b, timeout);
    try testing.expectEqual(error.DiskIoTimeout, el.getTorrentContext(b).?.disk.failure.?.err);
    try testing.expectEqual(@as(?disk_failure.Failure, null), el.getTorrentContext(c).?.disk.failure);

    // Other device-wide errors do not wait for a second source.
    for ([_]anyerror{ error.NoSpaceLeft, error.DiskQuota, error.NoDevice, error.ReadOnlyFileSystem, error.SocketNotConnected }) |err| {
        for ([_]TorrentId{ a, b, c }) |tid| el.getTorrentContext(tid).?.disk.failure = null;
        disk_io.failTorrent(&el, a, .{ .operation = .write, .err = err, .file_index = 0 });
        try testing.expectEqual(err, el.getTorrentContext(b).?.disk.failure.?.err);
        try testing.expectEqual(err, el.getTorrentContext(c).?.disk.failure.?.err);
    }
}

test "a pure seeding torrent keeps serving after a full disk stops downloading siblings" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    const a = try w.add("a.bin");
    const b = try w.add("b.bin");
    const c = try w.add("c.bin");
    try w.setDevice(a, 1);
    try w.setDevice(b, 1);
    try w.setDevice(c, 1);

    const c_slot = try w.connectSeeder(c);
    try w.pump(200);
    try testing.expectEqual(.seeding, c.stats().state);
    try testing.expectEqual(piece_count, c.stats().pieces_have);
    const c_tc = w.el.getTorrentContext(c.session.torrent_id_in_shared.?).?;
    try testing.expectEqual(@as(u32, 0), c_tc.dirty_writes_since_sync);
    try testing.expectEqual(@as(usize, 0), c_tc.pending_resume_durability.items.len);
    try testing.expect(!w.el.isWriting(c_tc.id));

    _ = try w.connectSeeder(a);
    _ = try w.connectSeeder(b);
    try w.el.io.setFdFault(a.fd, .{ .write = error.NoSpaceLeft });
    try w.pump(80);
    try w.expectStopped(a, "disk full", "NoSpaceLeft");
    try w.expectStopped(b, "disk full", "NoSpaceLeft");
    try testing.expectEqual(.seeding, c.stats().state);
    try testing.expectEqual(@as(?[]const u8, null), c.stats().error_msg);

    // The surviving pure seed still answers piece requests.
    const before = c.stats().total_uploaded;
    const request = [_]u8{ 0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0, piece_size };
    varuna.io.seed_handler.servePieceRequest(&w.el, c_slot, &request);
    try w.pump(10);
    try testing.expect(c.stats().total_uploaded > before);
}

test "live recheck timeout on a multi-device pool does not confirm itself" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    const a = try w.add("recheck-a.bin");
    const b = try w.add("recheck-b.bin");
    const pool = StorageDevice{ .backing = 50, .mount = 50, .multi_device_pool = true };
    try w.setStorageDevice(a, pool);
    try w.setStorageDevice(b, pool);
    _ = try w.connectSeeder(a);
    try w.pump(20);
    try testing.expectEqual(.seeding, a.stats().state);
    const b_tid = b.session.torrent_id_in_shared.?;

    w.el.io.config.hostility = .none;
    w.el.io.config.faults.read_latency_ns = 10 * std.time.ns_per_s;
    w.el.io.config.faults.uncancellable_disk = true;
    w.el.disk_watchdog.timeout_ms = 1_000;
    try testing.expect(try a.session.forceRecheckLive());
    try w.pump(8);
    try testing.expectEqual(.@"error", a.stats().state);
    try testing.expectEqual(@as(?disk_failure.Failure, null), w.el.getTorrentContext(b_tid).?.disk.failure);
    try testing.expect(b.stats().state != .@"error");
    try testing.expectEqual(@as(?[]const u8, null), b.stats().error_msg);

    try w.el.io.advance(10 * std.time.ns_per_s);
    try w.pump(20);
    try testing.expectEqual(@as(usize, 0), w.el.rechecks.items.len);
    try testing.expectEqual(@as(u32, 0), w.el.open_rechecks);
}

test "a read-only live recheck survives NoSpaceLeft from another torrent on the same disk" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    const full = try w.add("full-sibling.bin");
    const checked = try w.add("checked-readonly.bin");
    try w.setDevice(full, 1);
    try w.setDevice(checked, 1);
    _ = try w.connectSeeder(checked);
    try w.pump(200);
    try testing.expectEqual(.seeding, checked.stats().state);
    const full_tid = full.session.torrent_id_in_shared.?;

    w.el.recheck_budget.max_reads = 0;
    try testing.expect(try checked.session.forceRecheckLive());
    try testing.expectEqual(@as(usize, 1), w.el.rechecks.items.len);

    disk_io.failTorrent(&w.el, full_tid, .{ .operation = .write, .err = error.NoSpaceLeft, .file_index = 0 });
    try testing.expectEqual(error.NoSpaceLeft, w.el.getTorrentContext(full_tid).?.disk.failure.?.err);
    try testing.expectEqual(@as(?disk_failure.Failure, null), w.el.rechecks.items[0].failure);
    try testing.expectEqual(@as(?disk_failure.Failure, null), w.el.getTorrentContext(checked.session.torrent_id_in_shared.?).?.disk.failure);
    w.el.cancelAllRechecks();
    try w.pump(5);
}

test "live recheck and disk-op timeouts on torrent id zero share one origin on a multi-device pool" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    const a = try w.add("zero-a.bin");
    try testing.expectEqual(@as(TorrentId, 0), a.session.torrent_id_in_shared.?);
    const b = try w.add("zero-b.bin");
    const c = try w.add("zero-c.bin");
    const pool = StorageDevice{ .backing = 50, .mount = 50, .multi_device_pool = true };
    try w.setStorageDevice(a, pool);
    try w.setStorageDevice(b, pool);
    try w.setStorageDevice(c, pool);
    const a_slot = try w.connectSeeder(a);
    try w.pump(20);
    try testing.expectEqual(.seeding, a.stats().state);
    const b_tid = b.session.torrent_id_in_shared.?;
    const c_tid = c.session.torrent_id_in_shared.?;
    try testing.expect(b_tid != 0 and c_tid != 0);

    w.el.io.config.hostility = .none;
    w.el.io.config.faults.read_latency_ns = 10 * std.time.ns_per_s;
    w.el.io.config.faults.uncancellable_disk = true;
    w.el.disk_watchdog.timeout_ms = 1_000;

    // Queue the disk-op read first so its watchdog expires before the recheck.
    const request = [_]u8{ 0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0, piece_size };
    varuna.io.seed_handler.servePieceRequest(&w.el, a_slot, &request);
    try w.pump(1);
    try testing.expectEqual(@as(usize, 1), w.el.pending_reads.items.len);

    try testing.expect(try a.session.forceRecheckLive());
    try w.pump(8);
    try testing.expectEqual(.@"error", a.stats().state);
    try testing.expectEqual(@as(?disk_failure.Failure, null), w.el.getTorrentContext(b_tid).?.disk.failure);
    try testing.expect(b.stats().state != .@"error");
    try testing.expectEqual(@as(?disk_failure.Failure, null), w.el.getTorrentContext(c_tid).?.disk.failure);

    // A distinct torrent timing out on the same pool still confirms it.
    disk_io.failTorrent(&w.el, c_tid, .{ .operation = .write, .err = error.DiskIoTimeout, .file_index = 0 });
    try testing.expectEqual(error.DiskIoTimeout, w.el.getTorrentContext(b_tid).?.disk.failure.?.err);

    try w.el.io.advance(10 * std.time.ns_per_s);
    try w.pump(20);
    try testing.expectEqual(@as(usize, 0), w.el.pending_reads.items.len);
    try testing.expectEqual(@as(u32, 0), w.el.open_rechecks);
}

test "two detached eviction timeouts from one torrent do not confirm a multi-device pool" {
    const sim_io = try SimIO.init(testing.allocator, .{
        .hostility = .none,
        .faults = .{
            .fsync_latency_ns = 10 * std.time.ns_per_s,
            .uncancellable_disk = true,
        },
    });
    var el = try EventLoop.initBareWithIO(testing.allocator, sim_io, 0);
    defer el.deinit();
    el.clock = varuna.runtime.Clock.simAtMs(1_000_000);
    el.disk_watchdog.timeout_ms = 1_000;
    el.data_files = @TypeOf(el.data_files).init(testing.allocator, &el.io, 2);
    el.wireDiskWatchdog();

    const pool_device = StorageDevice{ .backing = 50, .mount = 50, .multi_device_pool = true };
    const sibling_device = [_]?StorageDevice{pool_device};
    const sibling_fds = [_]posix.fd_t{0};
    const healthy = try addTopologyContext(&el, &sibling_fds, &sibling_device, 3, null);

    try el.io.setPathBytes("/evict-a", "");
    try el.io.setPathBytes("/evict-b", "");
    const pool = &el.data_files;
    const key_a = try pool.addWithStorageDevice("/evict-a", .{ .device = 0, .inode = std.hash.Wyhash.hash(0, "/evict-a") }, pool_device);
    const key_b = try pool.addWithStorageDevice("/evict-b", .{ .device = 0, .inode = std.hash.Wyhash.hash(0, "/evict-b") }, pool_device);
    pool.setOwnerTorrentId(&.{ key_a, key_b }, 77);

    var write_a: PoolWrite = .{ .el = &el };
    try pool.submit(&el.io, .{ .write = .{ .fd = key_a, .offset = 0, .buf = "a" } }, &write_a.completion, &write_a, PoolWrite.done);
    try write_a.wait();
    var write_b: PoolWrite = .{ .el = &el };
    try pool.submit(&el.io, .{ .write = .{ .fd = key_b, .offset = 0, .buf = "b" } }, &write_b.completion, &write_b, PoolWrite.done);
    try write_b.wait();

    pool.retire(&.{ key_a, key_b });
    try testing.expectEqual(@as(usize, 2), el.disk_watchdog.active_count);
    el.clock.advanceMs(1_000);
    try el.tick();
    // Both files belong to the same detached torrent: no confirmation.
    try testing.expectEqual(@as(?disk_failure.Failure, null), el.getTorrentContext(healthy).?.disk.failure);

    // A distinct source still confirms the pool.
    disk_io.failDeviceFrom(&el, pool_device, .{ .operation = .sync, .err = error.DiskIoTimeout }, null, 78);
    try testing.expectEqual(error.DiskIoTimeout, el.getTorrentContext(healthy).?.disk.failure.?.err);

    try el.io.advance(10 * std.time.ns_per_s);
    for (0..200) |_| {
        el.data_files.pump();
        try el.io.tick(0);
        if (el.data_files.changes == 0 and el.disk_watchdog.pendingOps() == 0) break;
    }
    try testing.expectEqual(@as(usize, 0), el.data_files.changes);
    try testing.expectEqual(@as(usize, 0), el.disk_watchdog.pendingOps());
}
