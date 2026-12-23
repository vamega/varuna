//! Files that are skipped and wanted again. Two promises: a torrent claims
//! only pieces that are on the disk, and a peer that sends good data is never
//! banned. `World.pump` checks both on every pass.

const std = @import("std");
const fs = @import("fs_compat");
const net = @import("net_compat");
const posix = @import("posix_compat");
const thread = @import("thread_compat");
const testing = std.testing;
const varuna = @import("varuna");
const SimIO = varuna.io.sim_io.SimIO;
const EventLoop = varuna.io.event_loop.EventLoopOf(SimIO);
const TorrentSession = varuna.daemon.torrent_session.TorrentSessionOf(SimIO);
const Hasher = varuna.io.hasher.Hasher;
const SimPeer = varuna.sim.SimPeer;
const BanList = varuna.net.ban_list.BanList;
const Bitfield = varuna.bitfield.Bitfield;
const TorrentStore = varuna.storage.torrent_store.TorrentStore;
const TorrentStoreWriter = varuna.storage.torrent_store_writer.TorrentStoreWriter;
const Sha1 = varuna.crypto.Sha1;

const piece_size = 32;
const piece_count = 8;
/// Piece 2 holds the end of the first file and the start of the second.
const file_sizes = [_]usize{ 80, 176 };
const total = piece_count * piece_size;
const all_pieces = [_]u8{0xff};
const skip = 0;
const normal = 1;

const World = struct {
    arena: std.heap.ArenaAllocator,
    tmp: fs.TmpDir,
    random: varuna.runtime.random.Random,
    rng: std.Random.DefaultPrng,
    db_path: [:0]const u8,
    root: []const u8,
    torrent: []const u8,
    data: [total]u8,
    writer: *TorrentStoreWriter,
    ban_list: BanList,
    el: EventLoop,
    session: TorrentSession,
    fds: [file_sizes.len]posix.fd_t = undefined,
    /// What the files hold while the torrent is closed.
    closed_files: ?[file_sizes.len][]const u8 = null,
    peers: u8 = 0,
    last_peer: *SimPeer = undefined,
    /// The test has damaged the files.
    damaged: bool = false,

    fn init(self: *World) !void {
        self.* = .{
            .arena = .init(testing.allocator),
            .tmp = fs.tmpDir(.{}),
            .random = .simRandom(1),
            .rng = .init(1),
            .db_path = undefined,
            .root = undefined,
            .torrent = undefined,
            .data = undefined,
            .writer = undefined,
            .ban_list = .init(testing.allocator),
            .el = undefined,
            .session = undefined,
        };
        const arena = self.arena.allocator();
        for (&self.data, 0..) |*b, i| b.* = @truncate(i *% 7 +% 1);
        var bytes: std.ArrayList(u8) = .empty;
        try bytes.print(arena, "d4:infod5:filesld6:lengthi{d}e4:pathl1:aeed6:lengthi{d}e4:pathl1:beee4:name1:t12:piece lengthi{d}e6:pieces{d}:", .{
            file_sizes[0], file_sizes[1], piece_size, piece_count * 20,
        });
        for (0..piece_count) |i| {
            var hash: [20]u8 = undefined;
            Sha1.hash(self.data[i * piece_size ..][0..piece_size], &hash, .{});
            try bytes.appendSlice(arena, &hash);
        }
        try bytes.appendSlice(arena, "ee");
        self.torrent = bytes.items;
        self.root = try std.fmt.allocPrint(arena, ".zig-cache/tmp/{s}", .{self.tmp.sub_path});
        self.db_path = try std.fmt.allocPrintSentinel(arena, "{s}/resume.db", .{self.root}, 0);
        self.writer = try .create(testing.allocator, try TorrentStore.open(self.db_path), .{});

        self.el = try EventLoop.initBareWithIO(testing.allocator, try SimIO.init(testing.allocator, .{
            .socket_capacity = 32,
            .max_ops_per_tick = 128,
        }), 0);
        self.el.hasher = try Hasher.simInit(testing.allocator, 1);
        self.el.encryption_mode = .disabled;
        self.el.clock = varuna.runtime.Clock.simAtSecs(1_000_000);
        self.el.ban_list = &self.ban_list;
    }

    fn deinit(self: *World) void {
        self.session.deinit();
        std.debug.assert(self.writer.destroy() == 0);
        self.el.deinit();
        self.ban_list.deinit();
        self.tmp.cleanup();
        self.arena.deinit();
    }

    fn open(self: *World, second_file: u8) !void {
        self.session = try TorrentSession.create(testing.allocator, &self.random, self.torrent, self.root, null);
        self.session.shared_event_loop = &self.el;
        self.session.store_writer = self.writer;
        self.session.file_priorities = try testing.allocator.dupe(u8, &.{ normal, second_file });
        self.session.resume_loaded = true;
        if (self.closed_files == null) {
            _ = try self.writer.submit(.{ .add = .{ .torrent = try self.session.toStored(self.arena.allocator(), .running) } });
        } else {
            // As `TorrentRestorer` does it.
            self.session.files_created = true;
            // The files exist only in SimIO, so do not look for them.
            self.session.recreate_files = true;
            try self.session.loadMetainfo();
            try self.session.setFinishedPieces(try self.savedPieces());
        }
        self.session.stored = true;
        self.session.state = .paused;
        self.session.unpause();
        for (0..60_000) |_| {
            if (self.session.background_init_done.load(.acquire)) break;
            thread.sleep(std.time.ns_per_ms);
        }
        const started = try self.session.started.?;
        @memcpy(&self.fds, started.shared_fds.?);
        if (self.closed_files) |files| {
            for (self.fds, files) |fd, bytes| try self.el.io.setFileBytes(fd, bytes);
        }
        for (0..100) |_| {
            try self.pump(1);
            if (self.session.torrent_id_in_shared != null) return;
        }
        return error.TorrentDidNotAttach;
    }

    /// End the session. What no fsync has covered is lost.
    fn close(self: *World) !void {
        self.el.io.crash();
        var files: [file_sizes.len][]const u8 = undefined;
        for (&files, self.fds) |*file, fd| {
            const state = self.el.io.file_state.getPtr(fd);
            file.* = try self.arena.allocator().dupe(u8, if (state) |s| s.durable.items else "");
        }
        self.session.deinit();
        for (self.fds) |fd| {
            if (self.el.io.file_state.fetchRemove(fd)) |kv| {
                var state = kv.value;
                state.deinit(testing.allocator);
            }
        }
        self.closed_files = files;
    }

    fn want(self: *World, second_file: u8) void {
        self.session.file_priorities.?[1] = second_file;
        _ = self.session.applyFilePriorities();
    }

    fn connect(self: *World, pieces: *const [1]u8) !void {
        const fds = try self.el.io.createSocketpair();
        const peer = try self.arena.allocator().create(SimPeer);
        try peer.init(.{
            .io = &self.el.io,
            .fd = fds[0],
            .role = .seeder,
            .behavior = .honest,
            .info_hash = self.session.info_hash,
            .peer_id = @splat(7),
            .piece_count = piece_count,
            .piece_size = piece_size,
            .bitfield = pieces,
            .piece_data = &self.data,
            .rng = &self.rng,
        });
        self.peers += 1;
        self.last_peer = peer;
        _ = try self.el.addConnectedPeerWithAddress(fds[1], self.session.torrent_id_in_shared.?, .initIp4(.{ 10, 0, 0, self.peers }, 0));
    }

    /// Run the main loop for `n` passes of 250 simulated milliseconds.
    fn pump(self: *World, n: usize) !void {
        const s = &self.session;
        for (0..n) |_| {
            _ = s.checkDiskFailure();
            if (s.background_init_done.load(.acquire) and s.state == .checking) _ = s.integrateIntoEventLoop();
            if (s.pending_peers != null) _ = s.addPeersToEventLoop();
            _ = s.checkSeedTransition();
            if (s.pending_seed_setup) _ = s.integrateSeedIntoEventLoop();
            if (s.state == .downloading or s.state == .seeding) {
                s.persistNewCompletions();
                s.flushResume();
            }
            try self.el.tick();
            const step_ns = 250 * std.time.ns_per_ms;
            self.el.clock.advanceNs(step_ns);
            try self.el.io.advance(step_ns);

            for (1..@as(usize, self.peers) + 1) |i| {
                try testing.expect(!self.ban_list.isBanned(.initIp4(.{ 10, 0, 0, @intCast(i) }, 0)));
            }
            if (self.damaged) continue;
            const pt = &(s.piece_tracker orelse continue);
            for (0..piece_count) |i| if (pt.isPieceComplete(@intCast(i))) try self.expectOnDisk(i);
        }
    }

    fn contents(self: *World) ![total]u8 {
        var disk: [total]u8 = @splat(0);
        var rest: []u8 = &disk;
        for (self.fds, file_sizes) |fd, size| {
            if (self.el.io.file_state.getPtr(fd)) |file| _ = file.readUnion(0, rest[0..size]);
            rest = rest[size..];
        }
        return disk;
    }

    fn expectOnDisk(self: *World, piece: usize) !void {
        const disk = try self.contents();
        const start = piece * piece_size;
        try testing.expectEqualSlices(u8, self.data[start..][0..piece_size], disk[start..][0..piece_size]);
    }

    fn expectPieces(self: *World, expected: []const u32) !void {
        const pt = &self.session.piece_tracker.?;
        for (0..piece_count) |i| {
            const have = std.mem.findScalar(u32, expected, @intCast(i)) != null;
            try testing.expectEqual(have, pt.isPieceComplete(@intCast(i)));
        }
    }

    fn savedPieces(self: *World) !Bitfield {
        self.writer.flush();
        var store = try TorrentStore.open(self.db_path);
        defer store.close();
        var pieces = try Bitfield.init(testing.allocator, piece_count);
        errdefer pieces.deinit(testing.allocator);
        _ = try store.loadPieces(self.session.info_hash, &pieces);
        return pieces;
    }

    fn expectResumeDb(self: *World, expected: []const u32) !void {
        var pieces = try self.savedPieces();
        defer pieces.deinit(testing.allocator);
        for (0..piece_count) |i| {
            const have = std.mem.findScalar(u32, expected, @intCast(i)) != null;
            try testing.expectEqual(have, pieces.has(@intCast(i)));
        }
    }

    /// Everything is there, also after a power loss, and the hashes are freed.
    fn expectWholeTorrent(self: *World) !void {
        const stats = self.session.getStats();
        try testing.expectEqual(.seeding, stats.state);
        try testing.expectEqual(1, stats.progress);
        try testing.expect(!stats.partial_seed);
        try self.expectPieces(&.{ 0, 1, 2, 3, 4, 5, 6, 7 });
        try self.expectResumeDb(&.{ 0, 1, 2, 3, 4, 5, 6, 7 });
        self.el.io.crash();
        try testing.expectEqualSlices(u8, &self.data, &try self.contents());
        try testing.expect(!self.session.session.?.hasPieceHashes());
    }
};

test "a file that was skipped from the start is downloaded when it is wanted" {
    var w: World = undefined;
    try w.init();
    try w.open(skip);
    defer w.deinit();
    try w.connect(&all_pieces);
    try w.pump(20);
    // The shared piece is there, and so are both of its parts.
    try w.expectPieces(&.{ 0, 1, 2 });
    try w.expectResumeDb(&.{ 0, 1, 2 });
    try testing.expectEqual(.seeding, w.session.getStats().state);
    try testing.expect(w.session.getStats().partial_seed);

    w.want(normal);
    try w.pump(1);
    try testing.expectEqual(.downloading, w.session.state);
    try w.pump(40);
    try w.expectWholeTorrent();
}

test "a file that is skipped in the middle of the download is finished later" {
    var w: World = undefined;
    try w.init();
    try w.open(normal);
    defer w.deinit();
    // Only the first piece and one of the second file.
    try w.connect(&.{0b1000_1000});
    try w.pump(10);
    try w.expectPieces(&.{ 0, 4 });
    w.want(skip);
    try w.connect(&all_pieces);
    try w.pump(20);
    try w.expectPieces(&.{ 0, 1, 2, 4 });
    try testing.expectEqual(.seeding, w.session.getStats().state);

    w.want(normal);
    try w.pump(40);
    try w.expectWholeTorrent();
}

test "skipping a file of a complete torrent and wanting it again changes nothing" {
    var w: World = undefined;
    try w.init();
    try w.open(normal);
    defer w.deinit();
    try w.connect(&all_pieces);
    try w.pump(20);
    try w.expectWholeTorrent();
    const downloaded = w.session.getStats().total_downloaded;
    for ([_]u8{ skip, normal }) |priority| {
        w.want(priority);
        try w.pump(20);
        try w.expectWholeTorrent();
    }
    try testing.expectEqual(downloaded, w.session.getStats().total_downloaded);
}

test "after a restart a skipped file is still missing and can be wanted" {
    var w: World = undefined;
    try w.init();
    try w.open(skip);
    defer w.deinit();
    try w.connect(&all_pieces);
    try w.pump(20);
    try w.close();

    try w.open(skip);
    try w.expectPieces(&.{ 0, 1, 2 });
    try w.pump(10);
    try testing.expectEqual(.seeding, w.session.getStats().state);
    try w.connect(&all_pieces);
    try w.pump(10);
    try w.expectPieces(&.{ 0, 1, 2 });
    w.want(normal);
    try w.pump(40);
    try w.expectWholeTorrent();
}

test "a recheck in the middle of a download keeps the pieces that are there" {
    var w: World = undefined;
    try w.init();
    try w.open(normal);
    defer w.deinit();
    try w.connect(&.{0b1000_1000});
    try w.pump(10);
    try testing.expect(try w.session.forceRecheckLive());
    try w.pump(10);
    try w.expectPieces(&.{ 0, 4 });
    try w.connect(&all_pieces);
    try w.pump(40);
    try w.expectWholeTorrent();
}

test "the last piece may arrive during a recheck" {
    // Start the recheck at each moment between the connection and the end.
    for (0..12) |passes| {
        var w: World = undefined;
        try w.init();
        try w.open(normal);
        defer w.deinit();
        try w.connect(&.{0b1111_1110});
        try w.pump(10);
        try w.expectPieces(&.{ 0, 1, 2, 3, 4, 5, 6 });
        try w.connect(&all_pieces);
        try w.pump(passes);
        try testing.expect(try w.session.forceRecheckLive());
        try w.pump(40);
        try w.expectWholeTorrent();
        try testing.expectEqual(2, w.el.peer_count);
    }
}

test "a recheck keeps the pieces that arrive after it looked for them" {
    var w: World = undefined;
    try w.init();
    try w.open(normal);
    defer w.deinit();
    try w.connect(&.{0b1000_0000});
    const leecher = w.last_peer;
    try w.pump(10);
    // It reads now, and gets to know the result in ten seconds.
    w.el.io.config.hostility.late_effect = 0;
    w.el.io.config.faults.read_latency_ns = 10 * std.time.ns_per_s;
    try testing.expect(try w.session.forceRecheckLive());
    try w.pump(1);
    w.el.io.config.faults.read_latency_ns = 0;
    try w.connect(&all_pieces);
    try w.pump(20);
    try testing.expectEqual(.checking, w.session.state);
    try w.expectPieces(&.{ 0, 1, 2, 3, 4, 5, 6, 7 });
    const downloaded = w.session.getStats().total_downloaded;
    try w.pump(40);
    try w.expectWholeTorrent();
    try testing.expectEqual(downloaded, w.session.getStats().total_downloaded);
    try testing.expectEqual(2, w.el.peer_count);
    try testing.expectEqual(0b1111_1110, leecher.told.mask);
}

test "peers are told about each new piece that they do not have" {
    var w: World = undefined;
    try w.init();
    try w.open(normal);
    defer w.deinit();
    try w.connect(&.{0b1000_1000});
    const leecher = w.last_peer;
    try w.pump(10);
    try w.connect(&all_pieces);
    const seeder = w.last_peer;
    try w.pump(40);
    try w.expectWholeTorrent();
    try testing.expectEqual(0b1110_1110, leecher.told.mask);
    try testing.expectEqual(0, seeder.told.mask);
}

test "a recheck of a running torrent tells the peers what it finds" {
    var w: World = undefined;
    try w.init();
    try w.open(normal);
    defer w.deinit();
    try w.connect(&.{0b1000_0000});
    const peer = w.last_peer;
    try w.pump(10);
    try w.expectPieces(&.{0});

    // Somebody copies the files into place.
    try w.el.io.setFileBytes(w.fds[0], w.data[0..file_sizes[0]]);
    try w.el.io.setFileBytes(w.fds[1], w.data[file_sizes[0]..]);
    try testing.expect(try w.session.forceRecheckLive());
    try w.pump(10);
    try w.expectPieces(&.{ 0, 1, 2, 3, 4, 5, 6, 7 });
    try testing.expectEqual(0b1111_1110, peer.told.mask);
    try testing.expectEqual(1, w.el.peer_count);
}

test "a recheck that misses pieces ends the connections of those who were promised them" {
    var w: World = undefined;
    try w.init();
    try w.open(normal);
    defer w.deinit();
    try w.connect(&all_pieces);
    try w.pump(40);
    try w.connect(&.{0});
    try w.pump(10);
    try testing.expect(w.el.peer_count > 0);

    w.damaged = true;
    try w.el.io.setFileBytes(w.fds[0], &@as([file_sizes[0]]u8, @splat(0)));
    try testing.expect(try w.session.forceRecheckLive());
    try w.pump(10);
    try testing.expect(!w.session.piece_tracker.?.isPieceComplete(0));
    try testing.expectEqual(0, w.el.peer_count);
    w.damaged = false;

    try w.connect(&all_pieces);
    try w.pump(40);
    try w.expectWholeTorrent();
}

test "a piece that cannot be stored stops the torrent instead of being claimed" {
    var w: World = undefined;
    try w.init();
    try w.open(normal);
    defer w.deinit();
    w.session.shared_fds.?[1] = -1;
    try w.connect(&all_pieces);
    try w.pump(20);
    const stats = w.session.getStats();
    try testing.expectEqual(.@"error", stats.state);
    try testing.expect(std.mem.endsWith(u8, stats.error_msg.?, "FileNotOpen"));
    for (2..piece_count) |i| try testing.expect(!w.session.piece_tracker.?.isPieceComplete(@intCast(i)));
}
