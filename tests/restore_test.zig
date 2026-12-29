//! Torrents come back after the daemon ends, however it ends.
//!
//! `Daemon` is the session manager on a real event loop, driven as the main
//! loop does it. Files and database are real, but mostly in memory. A kill is simulated by
//! `crash_vfs`: no database write happens after it, and because files are only
//! moved or deleted after a write, those stop as well.

const std = @import("std");
const printReport = @import("logging").report;
const testing = std.testing;
const varuna = @import("varuna");
const fs = @import("fs_compat");
const crash_vfs = @import("crash_vfs.zig");
const fake_swarm = @import("fake_swarm.zig");
const net = @import("net_compat");
const posix = @import("posix_compat");
const manager_mod = varuna.daemon.session_manager;
const SessionManager = manager_mod.SessionManager;
const State = varuna.daemon.torrent_session.State;
const StopCondition = varuna.daemon.torrent_session.StopCondition;
const TorrentSession = varuna.daemon.torrent_session.TorrentSession;
const EventLoop = varuna.io.event_loop.EventLoop;
const DhtEngine = varuna.dht.DhtEngine;
const store_mod = varuna.storage.torrent_store;
const TorrentStore = store_mod.TorrentStore;
const Sha1 = varuna.crypto.Sha1;
const sqlite = varuna.storage.sqlite3;

const piece_size = 1024;
const file_size = 2 * piece_size;
const files_per_torrent = 3;
const piece_count = files_per_torrent * file_size / piece_size;

fn nowMs() i64 {
    return varuna.runtime.Clock.realClock().nowMs();
}

/// Run one full share-limit scan without waiting for its 30-second period.
fn scanShareLimits(daemon: *Daemon) u32 {
    daemon.sm.share_limit_scan.begun_ms = daemon.el.clock.nowMs() - 31 * std.time.ms_per_s;
    daemon.sm.share_limit_scan.visited_ms = null;
    return daemon.sm.checkShareLimits();
}

/// A directory with a database and the places where torrents are.
const World = struct {
    tmp: fs.TmpDir,
    arena: std.heap.ArenaAllocator,
    root: []const u8,
    db_path: [:0]const u8,

    fn init() !World {
        return initIn(fs.memoryTmpDir(.{}));
    }

    fn initIn(tmp: fs.TmpDir) !World {
        crash_vfs.install();
        var world: World = .{ .tmp = tmp, .arena = .init(testing.allocator), .root = undefined, .db_path = undefined };
        const arena = world.arena.allocator();
        world.root = try world.tmp.dir.realpathAlloc(arena, ".");
        world.db_path = try std.fmt.allocPrintSentinel(arena, "{s}/resume.db", .{world.root}, 0);
        return world;
    }

    fn deinit(self: *World) void {
        self.arena.deinit();
        self.tmp.cleanup();
    }

    fn path(self: *World, name: []const u8) []const u8 {
        return std.fmt.allocPrint(self.arena.allocator(), "{s}/{s}", .{ self.root, name }) catch @panic("OOM");
    }

    fn exists(self: *World, sub_path: []const u8) bool {
        self.tmp.dir.access(sub_path, .{}) catch return false;
        return true;
    }

    /// Change the database while no daemon runs.
    fn apply(self: *World, changes: []const store_mod.Change) !void {
        var store = try TorrentStore.open(self.db_path);
        defer store.close();
        try store.apply(changes);
    }

    fn sql(self: *World, text: [:0]const u8) !void {
        var db: ?*sqlite.Db = null;
        const flags = sqlite.SQLITE_OPEN_READWRITE | sqlite.SQLITE_OPEN_CREATE;
        try testing.expectEqual(sqlite.SQLITE_OK, sqlite.sqlite3_open_v2(self.db_path, &db, flags, null));
        defer _ = sqlite.sqlite3_close(db.?);
        try sqlite.exec(db.?, text);
    }

    /// Everything that the database has about torrents, except the order of the
    /// queue.
    fn dumpTorrents(self: *World) ![]const u8 {
        const db = try varuna.storage.schema.open(self.db_path);
        defer _ = sqlite.sqlite3_close(db);
        const lists = [_][]const u8{
            "info_hash, added_on, magnet, name, save_path, move_target, run_state, error_message, needs_recheck, unverified_pieces, " ++
                "files_created, sequential_download, first_last_piece_prio, super_seeding, file_priorities, seeding_time, active_time, inactive_seeding_time, last_activity FROM torrents",
            "info_hash, bytes FROM torrent_metainfo",
            "info_hash, category FROM torrent_categories",
            "info_hash, tag FROM torrent_tags",
            "info_hash, url, tier, action FROM tracker_overrides",
            "info_hash, dl_limit, ul_limit FROM rate_limits",
            "info_hash, ratio_limit, seeding_time_limit, completion_on, inactive_seeding_time_limit, share_limit_action FROM share_limits",
            "info_hash, total_uploaded, total_downloaded FROM transfer_stats",
            "info_hash, first_piece, bits FROM piece_sets",
        };
        var text: std.Io.Writer.Allocating = .init(self.arena.allocator());
        for (lists) |list| {
            const from = std.mem.find(u8, list, " FROM ").?;
            var query: std.Io.Writer.Allocating = .init(self.arena.allocator());
            try query.writer.writeAll("SELECT ");
            var names = std.mem.splitSequence(u8, list[0..from], ", ");
            while (names.next()) |name| try query.writer.print("{s}quote({s})", .{ if (query.written().len > 7) "||' '||" else "", name });
            try query.writer.print("{s} ORDER BY 1", .{list[from..]});
            try query.writer.writeByte(0);
            const sql_text = query.written();
            const stmt = try sqlite.prepare(db, sql_text[0 .. sql_text.len - 1 :0]);
            defer _ = sqlite.sqlite3_finalize(stmt);
            while (sqlite.sqlite3_step(stmt) == sqlite.SQLITE_ROW) {
                const bytes = sqlite.sqlite3_column_blob(stmt, 0).?;
                try text.writer.print("{s}\n", .{bytes[0..@intCast(sqlite.sqlite3_column_bytes(stmt, 0))]});
            }
        }
        return text.written();
    }

    fn countDeletions(self: *World) !usize {
        var store = try TorrentStore.open(self.db_path);
        defer store.close();
        return (try store.pendingDeletions(self.arena.allocator())).len;
    }

    fn saved(self: *World, info_hash: [20]u8) !store_mod.Torrent {
        var store = try TorrentStore.open(self.db_path);
        defer store.close();
        return store.load(self.arena.allocator(), info_hash);
    }
};

/// A torrent with three files of two pieces each.
const Content = struct {
    name: []const u8,
    metainfo: []const u8,
    info_hash: [20]u8,
    hex: [40]u8,
    data: [files_per_torrent * file_size]u8,

    fn init(arena: std.mem.Allocator, name: []const u8) !*Content {
        return initVariant(arena, name, "");
    }

    /// The same files in another torrent. `extra` ends the info dictionary.
    fn initVariant(arena: std.mem.Allocator, name: []const u8, extra: []const u8) !*Content {
        const self = try arena.create(Content);
        var seed = std.Random.DefaultPrng.init(std.hash.Wyhash.hash(1, name));
        seed.random().bytes(&self.data);
        var info: std.Io.Writer.Allocating = .init(arena);
        const w = &info.writer;
        try w.writeAll("d5:filesl");
        for (0..files_per_torrent) |i| try w.print("d6:lengthi{d}e4:pathl1:{d}ee", .{ file_size, i });
        try w.print("e4:name{d}:{s}12:piece lengthi{d}e6:pieces{d}:", .{ name.len, name, piece_size, piece_count * 20 });
        for (0..piece_count) |i| {
            var hash: [20]u8 = undefined;
            Sha1.hash(self.data[i * piece_size ..][0..piece_size], &hash, .{});
            try w.writeAll(&hash);
        }
        try w.print("{s}e", .{extra});
        self.name = name;
        self.metainfo = try std.fmt.allocPrint(arena, "d4:info{s}e", .{info.written()});
        Sha1.hash(info.written(), &self.info_hash, .{});
        self.hex = std.fmt.bytesToHex(self.info_hash, .lower);
        return self;
    }

    /// A peer that has the metadata, and nothing else.
    fn servePeer(self: *const Content) !fake_swarm.Peer {
        const info = self.metainfo["d4:info".len .. self.metainfo.len - 1];
        return .{ .server = .{ .listener = try .init() }, .info = info };
    }

    fn write(self: *const Content, dir: fs.Dir, place: []const u8) !void {
        var buf: [256]u8 = undefined;
        try dir.makePath(try std.fmt.bufPrint(&buf, "{s}/{s}", .{ place, self.name }));
        for (0..files_per_torrent) |i| {
            const sub_path = try std.fmt.bufPrint(&buf, "{s}/{s}/{d}", .{ place, self.name, i });
            try dir.writeFile(.{ .sub_path = sub_path, .data = self.data[i * file_size ..][0..file_size] });
        }
    }

    /// Files with the right content.
    fn countFiles(self: *const Content, dir: fs.Dir, place: []const u8) !usize {
        var count: usize = 0;
        for (0..files_per_torrent) |i| {
            var buf: [256]u8 = undefined;
            const sub_path = try std.fmt.bufPrint(&buf, "{s}/{s}/{d}", .{ place, self.name, i });
            const bytes = dir.readFileAlloc(testing.allocator, sub_path, file_size + 1) catch |err| switch (err) {
                error.FileNotFound, error.IsDir => continue,
                else => return err,
            };
            defer testing.allocator.free(bytes);
            count += @intFromBool(std.mem.eql(u8, bytes, self.data[i * file_size ..][0..file_size]));
        }
        return count;
    }
};

const Daemon = struct {
    el: EventLoop,
    sm: SessionManager,
    checks_seen: bool,
    /// As if the disk were very slow.
    deletions_halted: bool,
    /// They answer in `pass`.
    peers: []fake_swarm.Peer,

    fn start(world: *World) !*Daemon {
        const self = try create(world);
        errdefer self.stop();
        try self.sm.restoreTorrents();
        return self;
    }

    fn create(world: *World) !*Daemon {
        const self = try testing.allocator.create(Daemon);
        errdefer testing.allocator.destroy(self);
        self.checks_seen = false;
        self.deletions_halted = false;
        self.peers = &.{};
        self.el = EventLoop.initBare(testing.allocator, 1) catch |err| {
            if (err == error.SystemResources) return error.SkipZigTest;
            return err;
        };
        self.el.encryption_mode = .disabled;
        self.el.transport_disposition = .tcp_only;
        self.sm = SessionManager.init(testing.allocator);
        self.sm.shared_event_loop = &self.el;
        self.sm.resume_db_path = world.db_path;
        self.sm.store_options = .{ .retry_delay_ms = 1, .stop_attempts_max = 1 };
        errdefer {
            self.sm.deinit();
            self.el.deinit();
        }
        try self.sm.loadCategoriesAndTags();
        return self;
    }

    fn stop(self: *Daemon) void {
        self.sm.saveProgress();
        self.sm.deinit();
        self.el.deinit();
        testing.allocator.destroy(self);
    }

    /// End without another database write.
    fn kill(self: *Daemon) void {
        crash_vfs.crashNow();
        self.stop();
        crash_vfs.disarm();
    }

    fn pass(self: *Daemon) !void {
        self.sm.tickRestore();
        self.sm.tickStarts();
        _ = self.sm.tickSessions();
        self.sm.tickMoveJobs();
        if (!self.deletions_halted) self.sm.tickDeleteJobs();
        self.checks_seen = self.checks_seen or self.el.rechecks.items.len > 0;
        try self.el.submitTimeout(std.time.ns_per_ms);
        try self.el.tick();
        for (self.peers) |*peer| try peer.poll();
    }

    fn isIdle(self: *Daemon) bool {
        if (self.sm.isBusyStarting() or self.sm.hasActiveMoveJobs() or self.sm.hasActiveDeleteJobs()) return false;
        var iter = self.sm.sessions.valueIterator();
        while (iter.next()) |session| {
            if (session.*.state == .checking) return false;
            // A link without a peer to ask has nothing to do.
            if (session.*.state == .metadata_fetching and session.*.magnet_peers.items.len > 0) return false;
            if (session.*.commit_move or session.*.pending_peers != null) return false;
        }
        return true;
    }

    /// Not a number of passes: they say little about the syncs of a real disk.
    /// With other programs that write, a move of three small files took 20 s.
    const patience_ms = 120_000;

    fn settle(self: *Daemon) !void {
        const begun = nowMs();
        while (nowMs() - begun < patience_ms) {
            try self.pass();
            if (self.isIdle()) return self.sm.store_writer.?.flush();
        }
        var iter = self.sm.sessions.valueIterator();
        while (iter.next()) |session| printReport("{s}: {t}\n", .{ session.*.name, session.*.state });
        return error.DaemonNeverIdle;
    }

    fn waitForStagedCompletion(self: *Daemon, content: *const Content) !void {
        const begun = nowMs();
        while (nowMs() - begun < patience_ms) {
            try self.pass();
            const stats = try self.sm.getStats(&content.hex);
            if (stats.state == .@"error" or (stats.state == .seeding and stats.storage_path == null))
                return self.settle();
        }
        return error.CompletionMoveDidNotFinish;
    }

    fn get(self: *Daemon, content: *const Content) !*TorrentSession {
        return self.sm.sessions.get(&content.hex) orelse error.TorrentNotFound;
    }

    /// Tell the magnet link of `content` about a peer.
    fn introduce(self: *Daemon, content: *const Content, peer: *const fake_swarm.Peer) !void {
        const address = try net.Address.parseIp4("127.0.0.1", peer.server.listener.port);
        _ = try self.sm.addManualPeers(&content.hex, &.{address});
    }

    /// Add a torrent whose files are at `place`, and let a check find them.
    fn addSeed(self: *Daemon, world: *World, content: *const Content, place: []const u8, options: manager_mod.AddOptions) !void {
        try content.write(world.tmp.dir, place);
        _ = try self.sm.addTorrent(content.metainfo, world.path(place), options);
        try self.settle();
        try self.sm.forceRecheck(&content.hex);
        try testing.expect(self.sm.busy.contains(content.hex));
        try self.settle();
        try testing.expectEqual(1, (try self.sm.getStats(&content.hex)).progress);
    }
};

test "a torrent comes back with all its settings and seeds without a check" {
    var world = try World.init();
    defer world.deinit();
    const content = try Content.init(world.arena.allocator(), "seed");
    const hash = &content.hex;

    var daemon = try Daemon.start(&world);
    try daemon.addSeed(&world, content, "data", .{ .category = "films", .tags = "b,a", .name = "My film", .dl_limit = 1000 });
    const sm = &daemon.sm;
    try sm.setTorrentUlLimit(hash, 2000);
    try sm.setShareLimits(hash, 1.5, 90, 60, .enable_super_seeding);
    try sm.addTrackers(hash, &.{"http://127.0.0.1:1/announce"});
    try sm.setFilePriority(hash, &.{1}, 7);
    try sm.setSequentialDownload(hash, true);
    try sm.toggleFirstLastPiecePrio(hash);
    const session = try daemon.get(content);
    session.baseline_uploaded = 777;
    session.last_activity = 1234;
    const before = try sm.getStats(hash);
    const added_on = before.added_on;
    const completed_on = before.completion_on;
    try testing.expect(completed_on > 0);
    daemon.stop();

    daemon = try Daemon.start(&world);
    defer daemon.stop();
    try testing.expectError(error.TorrentAlreadyExists, daemon.sm.addTorrent(content.metainfo, "/elsewhere", .{}));
    try daemon.settle();
    const after = try daemon.sm.getStats(hash);
    try testing.expectEqual(.seeding, after.state);
    try testing.expect(!daemon.checks_seen);
    try testing.expectEqualStrings("My film", after.name);
    try testing.expectEqualStrings(world.path("data"), after.save_path);
    try testing.expectEqualStrings("films", after.category);
    try testing.expectEqualStrings("a, b", after.tags);
    try testing.expectEqual(added_on, after.added_on);
    try testing.expectEqual(completed_on, after.completion_on);
    try testing.expectEqual(1000, after.dl_limit);
    try testing.expectEqual(2000, after.ul_limit);
    try testing.expectEqual(1.5, after.ratio_limit);
    try testing.expectEqual(90, after.seeding_time_limit);
    try testing.expectEqual(60, after.inactive_seeding_time_limit);
    try testing.expectEqual(varuna.share_limit_action.ShareLimitAction.enable_super_seeding, after.share_limit_action);
    try testing.expectEqual(777, after.total_uploaded);
    try testing.expectEqualStrings("http://127.0.0.1:1/announce", after.trackers[0]);
    try testing.expect(after.sequential_download and after.first_last_piece_prio);
    try testing.expectEqualSlices(u8, &.{ 1, 7, 1 }, (try daemon.get(content)).file_priorities.?);
    try testing.expectEqual(files_per_torrent, try content.countFiles(world.tmp.dir, "data"));
}

test "an incomplete download stays staged across a crash and moves its selected files" {
    var world = try World.init();
    defer world.deinit();
    const content = try Content.init(world.arena.allocator(), "incomplete");
    const hash = &content.hex;
    var daemon = try Daemon.start(&world);
    _ = try daemon.sm.addTorrent(content.metainfo, world.path("final"), .{ .download_path = world.path("temp") });
    try daemon.settle();
    const during = try daemon.sm.getStats(hash);
    try testing.expectEqual(.downloading, during.state);
    try testing.expectEqualStrings(world.path("final"), during.save_path);
    try testing.expectEqualStrings(world.path("temp"), during.storage_path.?);
    try testing.expect(world.exists("temp/incomplete/0"));
    try testing.expect(!world.exists("final/incomplete/0"));
    try daemon.sm.setLocation(hash, world.path("destination"));
    try daemon.settle();
    daemon.kill();

    daemon = try Daemon.start(&world);
    defer daemon.stop();
    try daemon.settle();
    const after = try daemon.sm.getStats(hash);
    try testing.expectEqual(.downloading, after.state);
    try testing.expectEqualStrings(world.path("destination"), after.save_path);
    try testing.expectEqualStrings(world.path("temp"), after.storage_path.?);

    // Mimic one file arriving. Recheck verifies its bytes, then marking the
    // other files unwanted should trigger exactly the same completion move
    // as receiving their last wanted piece from a peer.
    try daemon.sm.pauseTorrent(hash);
    try daemon.settle();
    try world.tmp.dir.writeFile(.{ .sub_path = "temp/incomplete/0", .data = content.data[0..file_size] });
    try daemon.sm.setFilePriority(hash, &.{ 1, 2 }, 0);
    try daemon.sm.resumeTorrent(hash);
    try daemon.settle();
    try daemon.sm.forceRecheck(hash);
    try daemon.waitForStagedCompletion(content);
    const finished = try daemon.sm.getStats(hash);
    try testing.expectEqual(.seeding, finished.state);
    try testing.expectEqualStrings(world.path("destination"), finished.save_path);
    try testing.expectEqualStrings(world.path("temp"), finished.download_path);
    try testing.expect(finished.storage_path == null);
    try testing.expectEqual(1, try content.countFiles(world.tmp.dir, "destination"));
    try testing.expect(!world.exists("temp/incomplete/0"));
    const saved = try world.saved(content.info_hash);
    try testing.expectEqualStrings(world.path("destination"), saved.save_path);
    try testing.expectEqualStrings("", saved.final_path);
}

test "an incomplete download cannot create files before its location is saved" {
    var world = try World.init();
    defer world.deinit();
    const content = try Content.init(world.arena.allocator(), "durable");
    const daemon = try Daemon.start(&world);
    defer daemon.stop();
    try daemon.settle();

    var other: ?*sqlite.Db = null;
    try testing.expectEqual(sqlite.SQLITE_OK, sqlite.sqlite3_open_v2(world.db_path, &other, sqlite.SQLITE_OPEN_READWRITE, null));
    defer _ = sqlite.sqlite3_close(other.?);
    try sqlite.exec(other.?, "BEGIN IMMEDIATE");
    const session = try daemon.sm.addTorrent(content.metainfo, world.path("final"), .{ .download_path = world.path("temp") });
    const start = nowMs();
    while (session.staging_saved_first == null and nowMs() - start < Daemon.patience_ms) try daemon.pass();
    try testing.expect(session.staging_saved_first != null);
    for (0..8) |_| try daemon.pass();
    // A worker could be scheduled without having performed its first open.
    try testing.expect(session.waits_for_old_files);
    try testing.expect(session.start_job.isIdle());
    try testing.expect(!world.exists("temp/durable/0"));
    try testing.expect(!world.exists("final/durable/0"));
    try sqlite.exec(other.?, "COMMIT");
    try daemon.settle();
    try testing.expect(world.exists("temp/durable/0"));
    try testing.expectEqualStrings(world.path("temp"), (try world.saved(content.info_hash)).save_path);
}

test "the incomplete download preference keeps an existing seed where it is" {
    var world = try World.init();
    defer world.deinit();
    const content = try Content.init(world.arena.allocator(), "existing");
    const daemon = try Daemon.start(&world);
    defer daemon.stop();
    try daemon.addSeed(&world, content, "data", .{ .download_path = world.path("temp") });
    const stats = try daemon.sm.getStats(&content.hex);
    try testing.expectEqualStrings(world.path("data"), stats.save_path);
    try testing.expectEqualStrings(world.path("temp"), stats.download_path);
    try testing.expect(stats.storage_path == null);
    try testing.expect(!world.exists("temp"));
}

test "an incomplete download magnet chooses a location once its metadata arrives" {
    var world = try World.init();
    defer world.deinit();
    const a = world.arena.allocator();
    const content = try Content.init(a, "magnet-temp");
    var peers = [_]fake_swarm.Peer{try content.servePeer()};
    defer peers[0].server.deinit();
    const uri = try std.fmt.allocPrint(a, "magnet:?xt=urn:btih:{s}", .{content.hex});
    const daemon = try Daemon.start(&world);
    defer daemon.stop();
    daemon.peers = &peers;
    _ = try daemon.sm.addMagnet(uri, world.path("final"), .{ .download_path = world.path("temp") });
    try daemon.settle();
    try testing.expect(!world.exists("temp"));
    try daemon.introduce(content, &peers[0]);
    try daemon.settle();
    const stats = try daemon.sm.getStats(&content.hex);
    try testing.expectEqual(.downloading, stats.state);
    try testing.expectEqualStrings(world.path("final"), stats.save_path);
    try testing.expectEqualStrings(world.path("temp"), stats.storage_path.?);
    try testing.expect(world.exists("temp/magnet-temp/0"));
}

test "FilesChecked stops after checking existing files and resumes normally" {
    var world = try World.init();
    defer world.deinit();
    const content = try Content.init(world.arena.allocator(), "files-checked");
    try content.write(world.tmp.dir, "data");
    const daemon = try Daemon.start(&world);
    defer daemon.stop();

    _ = try daemon.sm.addTorrent(content.metainfo, world.path("data"), .{ .stop_condition = .files_checked });
    try daemon.settle();
    const stopped = try daemon.sm.getStats(&content.hex);
    try testing.expectEqual(State.paused, stopped.state);
    try testing.expectEqual(@as(f64, 1), stopped.progress);
    try testing.expectEqual(files_per_torrent, stopped.num_files);
    try testing.expect(daemon.checks_seen);
    try testing.expectEqual(StopCondition.none, (try daemon.get(content)).stop_condition);
    try testing.expectEqual(store_mod.RunState.stopped, (try world.saved(content.info_hash)).run_state);

    try daemon.sm.resumeTorrent(&content.hex);
    try daemon.settle();
    try testing.expectEqual(State.seeding, (try daemon.sm.getStats(&content.hex)).state);

    // A torrent without files stops after startup without checking too.
    const empty = try Content.init(world.arena.allocator(), "files-checked-empty");
    _ = try daemon.sm.addTorrent(empty.metainfo, world.path("data"), .{ .stop_condition = .files_checked });
    try daemon.settle();
    const stopped_empty = try daemon.sm.getStats(&empty.hex);
    try testing.expectEqual(State.paused, stopped_empty.state);
    try testing.expectEqual(@as(f64, 0), stopped_empty.progress);
    try testing.expectEqual(StopCondition.none, (try daemon.get(empty)).stop_condition);

    try daemon.sm.resumeTorrent(&empty.hex);
    try daemon.settle();
    try testing.expectEqual(State.downloading, (try daemon.sm.getStats(&empty.hex)).state);
}

test "MetadataReceived stops a magnet link after its metadata arrives and resumes normally" {
    var world = try World.init();
    defer world.deinit();
    const a = world.arena.allocator();
    const content = try Content.init(a, "magnet-stop");
    var peers = [_]fake_swarm.Peer{try content.servePeer()};
    defer peers[0].server.deinit();
    const uri = try std.fmt.allocPrint(a, "magnet:?xt=urn:btih:{s}", .{content.hex});
    const daemon = try Daemon.start(&world);
    defer daemon.stop();
    daemon.peers = &peers;

    _ = try daemon.sm.addMagnet(uri, world.path("data"), .{ .stop_condition = .metadata_received });
    try daemon.settle();
    try testing.expectEqual(State.metadata_fetching, (try daemon.sm.getStats(&content.hex)).state);
    try testing.expect(!world.exists("data"));

    try daemon.introduce(content, &peers[0]);
    try daemon.settle();
    const stopped = try daemon.sm.getStats(&content.hex);
    try testing.expect(stopped.has_metadata);
    try testing.expectEqual(@as(u64, files_per_torrent * file_size), stopped.total_size);
    try testing.expectEqual(files_per_torrent, stopped.num_files);
    try testing.expectEqual(State.paused, stopped.state);
    try testing.expectEqual(@as(u64, 0), stopped.total_downloaded);
    try testing.expect(!world.exists("data/magnet-stop/0"));
    try testing.expectEqual(StopCondition.none, (try daemon.get(content)).stop_condition);
    try testing.expectEqual(store_mod.RunState.stopped, (try world.saved(content.info_hash)).run_state);

    try daemon.sm.resumeTorrent(&content.hex);
    try daemon.settle();
    try testing.expectEqual(State.downloading, (try daemon.sm.getStats(&content.hex)).state);
}

test "an incomplete download completion move preserves a conflicting file and can be retried" {
    var world = try World.init();
    defer world.deinit();
    const content = try Content.init(world.arena.allocator(), "blocked");
    const hash = &content.hex;
    const daemon = try Daemon.start(&world);
    defer daemon.stop();
    _ = try daemon.sm.addTorrent(content.metainfo, world.path("final"), .{ .download_path = world.path("temp") });
    try daemon.settle();
    try daemon.sm.pauseTorrent(hash);
    try daemon.settle();
    try content.write(world.tmp.dir, "temp");
    try world.tmp.dir.makePath("final/blocked");
    try world.tmp.dir.writeFile(.{ .sub_path = "final/blocked/2", .data = "unrelated" });

    try daemon.sm.resumeTorrent(hash);
    try daemon.settle();
    try daemon.sm.forceRecheck(hash);
    try daemon.waitForStagedCompletion(content);
    const blocked = try daemon.sm.getStats(hash);
    try testing.expectEqual(.@"error", blocked.state);
    try testing.expect(blocked.error_msg != null);
    try testing.expectEqualStrings(world.path("temp"), blocked.storage_path.?);
    try testing.expectEqual(files_per_torrent, try content.countFiles(world.tmp.dir, "temp"));
    try testing.expect(!world.exists("final/blocked/0"));
    const marker = try world.tmp.dir.readFileAlloc(world.arena.allocator(), "final/blocked/2", file_size);
    try testing.expectEqualStrings("unrelated", marker);

    try daemon.sm.setLocation(hash, world.path("new"));
    try daemon.sm.resumeTorrent(hash);
    try daemon.waitForStagedCompletion(content);
    try testing.expectEqual(.seeding, (try daemon.sm.getStats(hash)).state);
    try testing.expectEqual(files_per_torrent, try content.countFiles(world.tmp.dir, "new"));
}

test "AutoTMM places before first open and recovers a split staging move with its final path" {
    var world = try World.init();
    defer world.deinit();
    const content = try Content.init(world.arena.allocator(), "staged");
    var daemon = try Daemon.start(&world);
    daemon.sm.category_changed_tmm_enabled = true;
    try daemon.sm.changeCategoryLocked("TV", .{ .save_path = world.path("final"), .download_path = .{ .enabled = world.path("first") } }, .create);
    _ = try daemon.sm.addTorrent(content.metainfo, world.path("ignored"), .{ .auto_tmm = true, .category = "TV" });
    try daemon.settle();
    try testing.expect(world.exists("first/staged/0"));
    try testing.expect(!world.exists("ignored/staged/0"));
    try daemon.sm.changeCategoryLocked("TV", .{ .save_path = world.path("finished") }, .edit);
    try daemon.settle();
    try testing.expectEqualStrings(world.path("finished"), (try world.saved(content.info_hash)).final_path);
    try testing.expectEqual(1, daemon.sm.next_move_job_id);
    try daemon.sm.changeCategoryLocked("TV", .{ .download_path = .{ .enabled = world.path("second") } }, .edit);
    const start = nowMs();
    while (!world.exists("second/staged/0") and nowMs() - start < Daemon.patience_ms) try daemon.pass();
    try testing.expect(world.exists("second/staged/0") and world.exists("first/staged/2"));
    daemon.kill();
    const pending = try world.saved(content.info_hash);
    try testing.expect(pending.auto_tmm and pending.move_purpose == .move_between_staging_roots);
    try testing.expectEqualStrings(world.path("second"), pending.move_target);
    daemon = try Daemon.start(&world);
    defer daemon.stop();
    try daemon.settle();
    const saved = try world.saved(content.info_hash);
    try testing.expectEqualStrings(world.path("second"), saved.save_path);
    try testing.expectEqualStrings(saved.save_path, saved.download_path);
    try testing.expectEqualStrings(world.path("finished"), saved.final_path);
    try testing.expect(saved.move_target.len == 0 and saved.move_purpose == .move_to_final);
    try testing.expect(world.exists("second/staged/2"));
    try daemon.sm.changeCategoryLocked("TV", .{ .save_path = world.path("unwanted") }, .edit);
    try daemon.settle();
    const frozen = try world.saved(content.info_hash);
    try testing.expect(!frozen.auto_tmm);
    try testing.expectEqualStrings(world.path("finished"), frozen.final_path);
}

test "AutoTMM checks a new final destination after an in-flight staging move" {
    var world = try World.init();
    defer world.deinit();
    const content = try Content.init(world.arena.allocator(), "episode");
    const other = try Content.initVariant(world.arena.allocator(), "episode", "6:source1:x");
    const daemon = try Daemon.start(&world);
    defer daemon.stop();
    daemon.sm.category_changed_tmm_enabled = true;
    try daemon.sm.changeCategoryLocked("TV", .{ .save_path = world.path("final"), .download_path = .{ .enabled = world.path("first") } }, .create);
    _ = try daemon.sm.addTorrent(content.metainfo, world.path("ignored"), .{ .auto_tmm = true, .category = "TV" });
    _ = try daemon.sm.addTorrent(other.metainfo, world.path("occupied"), .{});
    try daemon.settle();
    try daemon.sm.changeCategoryLocked("TV", .{ .download_path = .{ .enabled = world.path("second") } }, .edit);
    daemon.sm.tickMoveJobs();
    try testing.expectEqual(1, daemon.sm.torrent_move_jobs.count());
    try daemon.sm.changeCategoryLocked("TV", .{ .save_path = world.path("occupied") }, .edit);
    try daemon.settle();
    const saved = try world.saved(content.info_hash);
    try testing.expectEqualStrings(world.path("second"), saved.save_path);
    try testing.expectEqualStrings(world.path("final"), saved.final_path);
    try testing.expect(!saved.auto_tmm and daemon.sm.frozenCount() == 1);
}

test "AutoTMM restart freezes a missing category before starting files" {
    var world = try World.init();
    defer world.deinit();
    const content = try Content.init(world.arena.allocator(), "missing");
    {
        const daemon = try Daemon.start(&world);
        defer daemon.stop();
        daemon.sm.default_save_path = world.root;
        _ = try daemon.sm.addTorrent(content.metainfo, world.path("ignored"), .{ .auto_tmm = true, .category = "TV" });
        try daemon.settle();
        try testing.expect(world.exists("TV/missing/0"));
        try testing.expect(!world.exists("ignored/missing/0"));
    }
    try world.sql("DELETE FROM categories");
    const daemon = try Daemon.start(&world);
    defer daemon.stop();
    try daemon.settle();
    try testing.expectEqual(1, daemon.sm.frozenCount());
    const saved = try world.saved(content.info_hash);
    try testing.expect(!saved.auto_tmm and saved.category.len == 0);
    try testing.expectEqualStrings(world.path("TV"), saved.save_path);
}

test "AutoTMM destination collision preserves seed data and persists the freeze" {
    var world = try World.init();
    defer world.deinit();
    const content = try Content.init(world.arena.allocator(), "collision");
    const daemon = try Daemon.start(&world);
    defer daemon.stop();
    try daemon.sm.changeCategoryLocked("Films", .{ .save_path = world.path("old") }, .create);
    try content.write(world.tmp.dir, "old");
    _ = try daemon.sm.addTorrent(content.metainfo, world.path("ignored"), .{ .category = "Films", .auto_tmm = true });
    try daemon.settle();
    try world.tmp.dir.makePath("new/collision");
    try world.tmp.dir.writeFile(.{ .sub_path = "new/collision/1", .data = "unrelated" });
    daemon.sm.category_changed_tmm_enabled = true;
    try daemon.sm.changeCategoryLocked("Films", .{ .save_path = world.path("new") }, .edit);
    try daemon.settle();
    const frozen = try world.saved(content.info_hash);
    try testing.expect(!frozen.auto_tmm and frozen.move_target.len == 0);
    try testing.expectEqualStrings(world.path("old"), frozen.save_path);
    try testing.expectEqual(1, daemon.sm.frozenCount());
    try testing.expectEqual(files_per_torrent, try content.countFiles(world.tmp.dir, "old"));
    try world.tmp.dir.deleteFile("new/collision/1");
    try daemon.sm.setAutoManagement(&content.hex, true);
    try daemon.settle();
    try testing.expectEqual(0, daemon.sm.frozenCount());
    try testing.expectEqual(files_per_torrent, try content.countFiles(world.tmp.dir, "new"));
}

test "an incomplete download completion move resumes after a crash between files" {
    var world = try World.init();
    defer world.deinit();
    const content = try Content.init(world.arena.allocator(), "moving-stage");
    const hash = &content.hex;
    var daemon = try Daemon.start(&world);
    _ = try daemon.sm.addTorrent(content.metainfo, world.path("final"), .{ .download_path = world.path("temp") });
    try daemon.settle();
    try daemon.sm.pauseTorrent(hash);
    try daemon.settle();
    try content.write(world.tmp.dir, "temp");
    try daemon.sm.resumeTorrent(hash);
    try daemon.settle();
    try daemon.sm.forceRecheck(hash);

    const start = nowMs();
    while (!world.exists("final/moving-stage/0") and nowMs() - start < Daemon.patience_ms) try daemon.pass();
    try testing.expect(world.exists("final/moving-stage/0"));
    try testing.expect(world.exists("temp/moving-stage/2"));
    daemon.kill();
    const pending = try world.saved(content.info_hash);
    try testing.expectEqualStrings(world.path("temp"), pending.save_path);
    try testing.expectEqualStrings(world.path("final"), pending.move_target);

    daemon = try Daemon.start(&world);
    defer daemon.stop();
    try daemon.settle();
    const restored = try daemon.sm.getStats(hash);
    try testing.expectEqual(.seeding, restored.state);
    try testing.expectEqualStrings(world.path("final"), restored.save_path);
    try testing.expect(restored.storage_path == null);
    try testing.expectEqual(files_per_torrent, try content.countFiles(world.tmp.dir, "final"));
    try testing.expect(!world.exists("temp/moving-stage/2"));
}

test "two incomplete downloads cannot claim the same temporary file" {
    var world = try World.init();
    defer world.deinit();
    const first = try Content.init(world.arena.allocator(), "same");
    const other = try Content.initVariant(world.arena.allocator(), "same", "6:source5:other");
    const daemon = try Daemon.start(&world);
    defer daemon.stop();
    _ = try daemon.sm.addTorrent(first.metainfo, world.path("first"), .{ .download_path = world.path("temp") });
    try daemon.settle();
    _ = try daemon.sm.addTorrent(other.metainfo, world.path("other"), .{ .download_path = world.path("temp") });
    try daemon.settle();
    const blocked = try daemon.sm.getStats(&other.hex);
    try testing.expectEqual(.@"error", blocked.state);
    try testing.expect(std.mem.find(u8, blocked.error_msg.?, "SharedDownloadPath") != null);
    try testing.expectEqual(.downloading, (try daemon.sm.getStats(&first.hex)).state);
    try testing.expect(!world.exists("other/same/0"));

    try daemon.sm.removeTorrent(&first.hex);
    try daemon.sm.resumeTorrent(&other.hex);
    try daemon.settle();
    const resumed = try daemon.sm.getStats(&other.hex);
    try testing.expectEqual(.downloading, resumed.state);
    try testing.expectEqualStrings(world.path("temp"), resumed.storage_path.?);
}

test "seeding time excludes pauses, checks and downtime when enforcing a limit" {
    var world = try World.init();
    defer world.deinit();
    const content = try Content.init(world.arena.allocator(), "timed");
    const hash = &content.hex;
    const start = varuna.runtime.Clock.realClock().now();
    var daemon = try Daemon.start(&world);
    daemon.el.clock = .simAtSecs(start);
    daemon.el.disk_watchdog.timeout_ms = 7 * 24 * 3600_000;
    try daemon.addSeed(&world, content, "data", .{ .seeding_time_limit = 1 });
    daemon.el.clock.advanceMs(12_500);
    try daemon.sm.pauseTorrent(hash);
    daemon.el.clock.advanceSecs(3600);
    try testing.expectEqual(12, (try daemon.sm.getStats(hash)).seeding_time);
    try daemon.sm.resumeTorrent(hash);
    try daemon.settle();
    daemon.el.clock.advanceMs(7500);
    try daemon.sm.forceRecheck(hash);
    daemon.el.clock.advanceSecs(120);
    try daemon.settle();
    try testing.expectEqual(20, (try daemon.sm.getStats(hash)).seeding_time);
    daemon.el.clock.advanceSecs(10);
    daemon.stop();

    daemon = try Daemon.start(&world);
    defer daemon.stop();
    daemon.el.clock = .simAtSecs(start + 86400);
    daemon.el.disk_watchdog.timeout_ms = 7 * 24 * 3600_000;
    try daemon.settle();
    const restored = try daemon.sm.getStats(hash);
    try testing.expectEqual(start, restored.completion_on);
    try testing.expectEqual(30, restored.seeding_time);
    try testing.expectEqual(0, daemon.sm.checkShareLimits());
    daemon.el.clock.advanceSecs(30);
    try testing.expectEqual(1, daemon.sm.checkShareLimits());
    try testing.expectEqual(.paused, (try daemon.sm.getStats(hash)).state);
    try testing.expectEqual(60, (try daemon.sm.getStats(hash)).seeding_time);
}

test "seeding time checkpoints idle seeds before a crash" {
    var world = try World.init();
    defer world.deinit();
    const content = try Content.init(world.arena.allocator(), "idle");
    var daemon = try Daemon.start(&world);
    daemon.el.clock = .simAtSecs(varuna.runtime.Clock.realClock().now());
    try daemon.addSeed(&world, content, "data", .{});
    daemon.sm.tickActiveSessions();
    daemon.el.clock.advanceSecs(300);
    daemon.sm.tickActiveSessions();
    daemon.sm.store_writer.?.flush();
    daemon.el.clock.advanceSecs(2);
    daemon.kill();

    daemon = try Daemon.start(&world);
    defer daemon.stop();
    daemon.el.clock = .simAtSecs(varuna.runtime.Clock.realClock().now() + 86400);
    try daemon.settle();
    try testing.expectEqual(300, (try daemon.sm.getStats(&content.hex)).seeding_time);
}

test "inactive seeding time resets on upload and excludes pauses, checks and downtime" {
    var world = try World.init();
    defer world.deinit();
    const content = try Content.init(world.arena.allocator(), "inactive");
    const hash = &content.hex;
    const start = varuna.runtime.Clock.realClock().now();
    var daemon = try Daemon.start(&world);
    daemon.el.clock = .simAtSecs(start);
    daemon.el.disk_watchdog.timeout_ms = 7 * 24 * 3600_000;
    try daemon.addSeed(&world, content, "data", .{});

    daemon.el.clock.advanceMs(12_500);
    try testing.expectEqual(12, (try daemon.sm.getStats(hash)).inactive_seeding_time);
    try daemon.sm.pauseTorrent(hash);
    daemon.el.clock.advanceSecs(3600);
    const paused = try daemon.sm.getStats(hash);
    try testing.expectEqual(.paused, paused.state);
    try testing.expectEqual(12, paused.inactive_seeding_time);
    try daemon.sm.resumeTorrent(hash);
    try daemon.settle();
    daemon.el.clock.advanceMs(7500);
    try testing.expectEqual(20, (try daemon.sm.getStats(hash)).inactive_seeding_time);

    // A live check pauses the inactive timer while the check runs.
    try daemon.sm.forceRecheck(hash);
    daemon.el.clock.advanceSecs(120);
    try daemon.settle();
    const checked = try daemon.sm.getStats(hash);
    try testing.expectEqual(.seeding, checked.state);
    try testing.expectEqual(20, checked.inactive_seeding_time);
    daemon.el.clock.advanceSecs(10);
    try testing.expectEqual(30, (try daemon.sm.getStats(hash)).inactive_seeding_time);

    // One payload byte uploaded while seeding resets the inactive timer.
    const session = try daemon.get(content);
    const tid = session.torrent_id_in_shared orelse return error.TorrentNotAttached;
    daemon.el.accountTorrentBytes(tid, 0, 1);
    _ = daemon.sm.tickSessions();
    try testing.expectEqual(0, (try daemon.sm.getStats(hash)).inactive_seeding_time);
    daemon.el.clock.advanceSecs(5);
    try testing.expectEqual(5, (try daemon.sm.getStats(hash)).inactive_seeding_time);
    daemon.stop();

    daemon = try Daemon.start(&world);
    defer daemon.stop();
    daemon.el.clock = .simAtSecs(start + 86400);
    daemon.el.disk_watchdog.timeout_ms = 7 * 24 * 3600_000;
    try daemon.settle();
    const restored = try daemon.sm.getStats(hash);
    try testing.expectEqual(5, restored.inactive_seeding_time);
    daemon.el.clock.advanceSecs(10);
    try testing.expectEqual(15, (try daemon.sm.getStats(hash)).inactive_seeding_time);
}

test "inactive seeding time checkpoints idle seeds before a crash" {
    var world = try World.init();
    defer world.deinit();
    const content = try Content.init(world.arena.allocator(), "idle-inactive");
    var daemon = try Daemon.start(&world);
    daemon.el.clock = .simAtSecs(varuna.runtime.Clock.realClock().now());
    try daemon.addSeed(&world, content, "data", .{});
    daemon.sm.tickActiveSessions();
    daemon.el.clock.advanceSecs(300);
    daemon.sm.tickActiveSessions();
    daemon.sm.store_writer.?.flush();
    daemon.el.clock.advanceSecs(2);
    daemon.kill();

    daemon = try Daemon.start(&world);
    defer daemon.stop();
    daemon.el.clock = .simAtSecs(varuna.runtime.Clock.realClock().now() + 86400);
    try daemon.settle();
    try testing.expectEqual(300, (try daemon.sm.getStats(&content.hex)).inactive_seeding_time);
}

test "share limit actions stop, remove, delete content and enable super-seeding" {
    var world = try World.init();
    defer world.deinit();
    const arena = world.arena.allocator();
    var daemon = try Daemon.start(&world);
    defer daemon.stop();
    daemon.el.clock = .simAtSecs(varuna.runtime.Clock.realClock().now());
    daemon.sm.max_inactive_seeding_time_enabled = true;
    daemon.sm.max_inactive_seeding_time = 0;
    daemon.sm.max_ratio_act = 2; // EnableSuperSeeding

    // Default action inherits the global max_ratio_act, and enabling
    // super-seeding does not fire again on the next scan.
    const inherited = try Content.init(arena, "global-default");
    try daemon.addSeed(&world, inherited, "data", .{});
    try testing.expectEqual(1, scanShareLimits(daemon));
    try testing.expect((try daemon.sm.getStats(&inherited.hex)).super_seeding);
    try testing.expectEqual(.seeding, (try daemon.sm.getStats(&inherited.hex)).state);
    try testing.expectEqual(0, scanShareLimits(daemon));
    // Keep it out of the way of the later scans.
    try daemon.sm.setShareLimits(&inherited.hex, -2, -2, -1, null);

    // A per-torrent action overrides the global one.
    daemon.sm.max_ratio_act = 0; // Stop
    const overridden = try Content.init(arena, "override-super");
    try daemon.addSeed(&world, overridden, "data", .{
        .inactive_seeding_time_limit = 0,
        .share_limit_action = .enable_super_seeding,
    });
    try testing.expectEqual(1, scanShareLimits(daemon));
    const overridden_stats = try daemon.sm.getStats(&overridden.hex);
    try testing.expect(overridden_stats.super_seeding);
    try testing.expectEqual(.seeding, overridden_stats.state);

    const stopped = try Content.init(arena, "stop-limit");
    try daemon.addSeed(&world, stopped, "data", .{
        .inactive_seeding_time_limit = 0,
        .share_limit_action = .stop,
    });
    try testing.expectEqual(1, scanShareLimits(daemon));
    try testing.expectEqual(.paused, (try daemon.sm.getStats(&stopped.hex)).state);

    // Force start exempts a torrent from every action.
    const forced = try Content.init(arena, "forced-limit");
    try daemon.addSeed(&world, forced, "data", .{
        .inactive_seeding_time_limit = 0,
        .share_limit_action = .remove_with_content,
    });
    try daemon.sm.setForceStart(&forced.hex, true);
    try daemon.settle();
    try testing.expectEqual(0, scanShareLimits(daemon));
    try testing.expectEqual(.seeding, (try daemon.sm.getStats(&forced.hex)).state);
    try testing.expectEqual(files_per_torrent, try forced.countFiles(world.tmp.dir, "data"));

    const removed = try Content.init(arena, "remove-limit");
    try daemon.addSeed(&world, removed, "data", .{
        .inactive_seeding_time_limit = 0,
        .share_limit_action = .remove,
    });
    try testing.expectEqual(1, scanShareLimits(daemon));
    try testing.expectError(error.TorrentNotFound, daemon.sm.getStats(&removed.hex));
    try testing.expectEqual(files_per_torrent, try removed.countFiles(world.tmp.dir, "data"));

    // RemoveWithContent uses the ownership-checked deletion path: files
    // shared with another torrent stay while the removed torrent's own file
    // goes away.
    const removed_with_content = try Content.init(arena, "shared");
    const other = try Content.initVariant(arena, "shared", "6:source1:x");
    const edited = try arena.dupe(u8, other.metainfo);
    const path_start = std.mem.indexOf(u8, edited, "4:pathl1:2") orelse unreachable;
    edited[path_start + "4:pathl1:".len] = '9';
    other.metainfo = edited;
    Sha1.hash(edited["d4:info".len .. edited.len - 1], &other.info_hash, .{});
    other.hex = std.fmt.bytesToHex(other.info_hash, .lower);
    try daemon.addSeed(&world, removed_with_content, "data", .{
        .inactive_seeding_time_limit = 0,
        .share_limit_action = .remove_with_content,
    });
    _ = try daemon.sm.addTorrent(other.metainfo, world.path("data"), .{ .stopped = true });
    try world.tmp.dir.writeFile(.{ .sub_path = "data/shared/9", .data = other.data[2 * file_size ..] });
    try testing.expectEqual(1, scanShareLimits(daemon));
    try daemon.settle();
    try testing.expectError(error.TorrentNotFound, daemon.sm.getStats(&removed_with_content.hex));
    try testing.expectEqual(2, try removed_with_content.countFiles(world.tmp.dir, "data"));
    try testing.expect(!world.exists("data/shared/2"));
    try testing.expect(world.exists("data/shared/9"));
    try testing.expectEqual(0, try world.countDeletions());
}

test "transferred totals, session bytes and active time survive pauses and restarts" {
    var world = try World.init();
    defer world.deinit();
    const content = try Content.init(world.arena.allocator(), "accounting");
    const hash = &content.hex;
    const total_size = files_per_torrent * file_size;
    const start = varuna.runtime.Clock.realClock().now();
    var daemon = try Daemon.start(&world);
    daemon.el.clock = .simAtSecs(start);
    try daemon.addSeed(&world, content, "data", .{});

    // The files were on disk already: they count as completed, not transferred.
    const imported = try daemon.sm.getStats(hash);
    try testing.expectEqual(.seeding, imported.state);
    try testing.expectEqual(@as(u64, total_size), imported.bytes_downloaded);
    try testing.expectEqual(@as(u64, 0), imported.total_downloaded);
    try testing.expectEqual(@as(u64, 0), imported.session_downloaded);
    try testing.expectEqual(@as(u64, 0), imported.total_uploaded);
    try testing.expectEqual(@as(u64, 0), imported.session_uploaded);
    try testing.expectEqual(@as(f64, 0), imported.ratio);
    try testing.expectEqual(@as(i64, 0), imported.time_active);

    // A live check is running time but not seeding time.
    try daemon.sm.forceRecheck(hash);
    daemon.el.clock.advanceSecs(2);
    try daemon.settle();
    const checked = try daemon.sm.getStats(hash);
    try testing.expectEqual(@as(i64, 2), checked.time_active);
    try testing.expectEqual(@as(i64, 0), checked.seeding_time);

    daemon.el.clock.advanceSecs(5);
    const session = try daemon.get(content);
    const tid = session.torrent_id_in_shared orelse return error.TorrentNotAttached;
    daemon.el.accountTorrentBytes(tid, 1000, 2000);
    const active = try daemon.sm.getStats(hash);
    try testing.expectEqual(@as(u64, 1000), active.total_downloaded);
    try testing.expectEqual(@as(u64, 2000), active.total_uploaded);
    try testing.expectEqual(@as(u64, 1000), active.session_downloaded);
    try testing.expectEqual(@as(u64, 2000), active.session_uploaded);
    try testing.expectApproxEqAbs(@as(f64, 2.0), active.ratio, 0.0001);
    try testing.expectEqual(@as(i64, 7), active.time_active);
    try testing.expectEqual(@as(i64, 5), active.seeding_time);

    try daemon.sm.pauseTorrent(hash);
    try daemon.settle();
    daemon.el.clock.advanceSecs(60);
    try daemon.settle();
    const paused = try daemon.sm.getStats(hash);
    try testing.expectEqual(.paused, paused.state);
    try testing.expectEqual(@as(i64, 7), paused.time_active);
    try testing.expectEqual(@as(u64, 1000), paused.total_downloaded);
    try testing.expectEqual(@as(u64, 1000), paused.session_downloaded);

    try daemon.sm.resumeTorrent(hash);
    try daemon.settle();
    daemon.el.clock.advanceSecs(5);
    const resumed = try daemon.get(content);
    const resumed_tid = resumed.torrent_id_in_shared orelse return error.TorrentNotAttached;
    daemon.el.accountTorrentBytes(resumed_tid, 300, 400);
    try daemon.sm.pauseTorrent(hash);
    try daemon.settle();
    const after_resume = try daemon.sm.getStats(hash);
    try testing.expectEqual(@as(i64, 12), after_resume.time_active);
    try testing.expectEqual(@as(i64, 10), after_resume.seeding_time);
    try testing.expectEqual(@as(u64, 1300), after_resume.total_downloaded);
    try testing.expectEqual(@as(u64, 2400), after_resume.total_uploaded);
    // Session bytes accumulate within a daemon run, across pause/resume.
    try testing.expectEqual(@as(u64, 1300), after_resume.session_downloaded);
    try testing.expectEqual(@as(u64, 2400), after_resume.session_uploaded);
    daemon.stop();

    daemon = try Daemon.start(&world);
    defer daemon.stop();
    daemon.el.clock = .simAtSecs(start + 86400);
    try daemon.settle();
    const restored = try daemon.sm.getStats(hash);
    try testing.expectEqual(.paused, restored.state);
    try testing.expectEqual(@as(u64, total_size), restored.bytes_downloaded);
    try testing.expectEqual(@as(u64, 1300), restored.total_downloaded);
    try testing.expectEqual(@as(u64, 2400), restored.total_uploaded);
    // A new daemon run starts its session counters at zero again.
    try testing.expectEqual(@as(u64, 0), restored.session_downloaded);
    try testing.expectEqual(@as(u64, 0), restored.session_uploaded);
    try testing.expectApproxEqAbs(@as(f64, 2400.0 / 1300.0), restored.ratio, 0.0001);
    // Downtime does not count as active time, and active time is kept whole.
    try testing.expectEqual(@as(i64, 12), restored.time_active);
    try testing.expectEqual(@as(i64, 10), restored.seeding_time);
    try daemon.sm.resumeTorrent(hash);
    try daemon.settle();
    daemon.el.clock.advanceSecs(3);
    const resumed_again = try daemon.sm.getStats(hash);
    try testing.expectEqual(.seeding, resumed_again.state);
    try testing.expectEqual(@as(i64, 15), resumed_again.time_active);
    try testing.expectEqual(@as(i64, 13), resumed_again.seeding_time);

    // The startup check of a new torrent is running time too.
    const partial = try Content.init(world.arena.allocator(), "partial");
    _ = try daemon.sm.addTorrent(partial.metainfo, world.path("partial"), .{});
    daemon.el.clock.advanceSecs(2);
    try daemon.settle();
    const partial_stats = try daemon.sm.getStats(&partial.hex);
    try testing.expectEqual(.downloading, partial_stats.state);
    try testing.expectEqual(@as(i64, 2), partial_stats.time_active);
}

test "bulk queue ordering and removals survive a restart" {
    var world = try World.init();
    defer world.deinit();
    const arena = world.arena.allocator();
    const hashes: [4][40]u8 = .{
        @splat('a'), @splat('b'), @splat('c'), @splat('d'),
    };
    var daemon = try Daemon.start(&world);
    for (&hashes) |hash| {
        const link = try std.fmt.allocPrint(arena, "magnet:?xt=urn:btih:{s}", .{hash});
        _ = try daemon.sm.addMagnet(link, world.path("data"), .{ .stopped = true });
    }
    try daemon.sm.reorderTorrents(&.{ hashes[0], hashes[2], hashes[0] }, .bottom);
    try daemon.sm.removeTorrents(&.{ hashes[1], hashes[3] }, .{ .delete_files = false });
    const expected: [2][40]u8 = .{ hashes[2], hashes[0] };
    try testing.expectEqualSlices([40]u8, &expected, daemon.sm.queue_manager.queue.items);
    try daemon.settle();
    daemon.kill();

    daemon = try Daemon.start(&world);
    defer daemon.stop();
    try daemon.settle();
    try testing.expectEqual(2, daemon.sm.count());
    try testing.expectEqualSlices([40]u8, &expected, daemon.sm.queue_manager.queue.items);
}

test "stopped, running and forced torrents, magnet links and the queue come back" {
    var world = try World.init();
    defer world.deinit();
    const arena = world.arena.allocator();
    const stopped = try Content.init(arena, "stopped");
    const running = try Content.init(arena, "running");
    const forced = try Content.init(arena, "forced");
    const removed = try Content.init(arena, "removed");
    const magnet_hash = "c1c2c3c4c5c6c7c8c9cacbcccdcecfd0d1d2d3d4";
    const magnet = "magnet:?xt=urn:btih:" ++ magnet_hash ++ "&dn=link&tr=http%3A%2F%2F127.0.0.1%3A1%2F";

    var daemon = try Daemon.start(&world);
    for ([_]*Content{ stopped, running, forced, removed }) |content| try daemon.addSeed(&world, content, "data", .{});
    _ = try daemon.sm.addMagnet(magnet, world.path("data"), .{ .stopped = true, .top_of_queue = true });
    try daemon.sm.pauseTorrent(&stopped.hex);
    try daemon.sm.setForceStart(&forced.hex, true);
    try daemon.sm.queueIncreasePrio(&forced.hex);
    try daemon.sm.queueBottomPrio(&stopped.hex);
    try daemon.sm.removeTorrent(&removed.hex);
    try daemon.settle();
    const queue = try arena.dupe([40]u8, daemon.sm.queue_manager.queue.items);
    try testing.expectEqualSlices([40]u8, &.{ magnet_hash.*, forced.hex, running.hex, stopped.hex }, queue);
    daemon.stop();

    daemon = try Daemon.start(&world);
    defer daemon.stop();
    try daemon.settle();
    try testing.expectEqualSlices([40]u8, queue, daemon.sm.queue_manager.queue.items);
    try testing.expectEqual(4, daemon.sm.count());
    const at_rest = try daemon.sm.getStats(&stopped.hex);
    try testing.expectEqual(.paused, at_rest.state);
    try testing.expectEqual(1, at_rest.progress);
    try testing.expectEqual(files_per_torrent, at_rest.num_files);
    try testing.expectEqual(.seeding, (try daemon.sm.getStats(&running.hex)).state);
    try testing.expect(!(try daemon.sm.getStats(&running.hex)).force_start);
    try testing.expectEqual(.seeding, (try daemon.sm.getStats(&forced.hex)).state);
    try testing.expect((try daemon.sm.getStats(&forced.hex)).force_start);
    const link = try daemon.sm.getStats(magnet_hash);
    try testing.expectEqualStrings("link", link.name);
    try testing.expect(!link.has_metadata);
    try testing.expectEqualStrings("http://127.0.0.1:1/", link.trackers[0]);

    // A stopped torrent starts with the pieces that it had.
    try daemon.sm.resumeTorrent(&stopped.hex);
    try daemon.settle();
    try testing.expectEqual(.seeding, (try daemon.sm.getStats(&stopped.hex)).state);
    try testing.expect(!daemon.checks_seen);
}

test "magnet links come back, and as torrents once they had their metadata" {
    var world = try World.init();
    defer world.deinit();
    const arena = world.arena.allocator();
    const tracker = "http://127.0.0.1:1/link";
    const added = "http://127.0.0.1:1/added";
    const Kind = enum { unnamed, named, renamed };
    var contents: [3]*Content = undefined;
    var peers: [3]fake_swarm.Peer = undefined;
    for (&contents, &peers, [_][]const u8{ "one", "two", "three" }) |*content, *peer, name| {
        content.* = try Content.init(arena, name);
        peer.* = try content.*.servePeer();
    }
    defer for (&peers) |*peer| peer.server.deinit();

    var daemon = try Daemon.start(&world);
    for (contents, std.enums.values(Kind)) |content, kind| {
        const uri = try std.fmt.allocPrint(arena, "magnet:?xt=urn:btih:{s}&tr=http%3A%2F%2F127.0.0.1%3A1%2Flink&tr=http%3A%2F%2F127.0.0.1%3A1%2Fgone{s}", .{
            content.hex, if (kind == .named) "&dn=from+the+link" else "",
        });
        _ = try daemon.sm.addMagnet(uri, world.path("data"), .{ .category = "films", .tags = "a", .dl_limit = 1000, .sequential_download = true });
        try daemon.sm.addTrackers(&content.hex, &.{added});
        try daemon.sm.removeTrackers(&content.hex, &.{"http://127.0.0.1:1/gone"});
        if (kind == .renamed) try daemon.sm.renameTorrent(&content.hex, "mine");
    }

    // Twice without the metadata, twice after it came. The run in which it
    // comes ends at once.
    for (0..4) |run| {
        if (run > 0) daemon = try Daemon.start(&world);
        defer daemon.stop();
        daemon.peers = &peers;
        try daemon.settle();
        const has_metadata = run >= 2;
        for (contents, std.enums.values(Kind)) |content, kind| {
            errdefer printReport("{t} link in run {d}\n", .{ kind, run });
            const stats = try daemon.sm.getStats(&content.hex);
            try testing.expectEqual(has_metadata, stats.has_metadata);
            try testing.expectEqual(if (has_metadata) State.downloading else State.metadata_fetching, stats.state);
            if (has_metadata) try testing.expectEqual(files_per_torrent, stats.num_files);
            try testing.expectEqualStrings(switch (kind) {
                .unnamed => if (has_metadata) content.name else &content.hex,
                .named => "from the link",
                .renamed => "mine",
            }, stats.name);
            try testing.expectEqualStrings(world.path("data"), stats.save_path);
            try testing.expectEqualStrings("films", stats.category);
            try testing.expectEqualStrings("a", stats.tags);
            try testing.expectEqual(1000, stats.dl_limit);
            try testing.expect(stats.sequential_download);
            try testing.expectEqual(2, stats.trackers.len);
            try testing.expectEqualStrings(tracker, stats.trackers[0]);
            try testing.expectEqualStrings(added, stats.trackers[1]);
        }
        if (run != 1) continue;
        for (contents, &peers) |content, *peer| try daemon.introduce(content, peer);
        for (contents) |content| {
            const session = try daemon.get(content);
            for (0..5_000) |_| {
                if (session.session != null) break;
                try daemon.pass();
            } else return error.NoMetadata;
        }
    }
    // Nobody was asked again.
    for (&peers) |*peer| try testing.expectEqual(1, peer.pieces_sent);
}

test "a DHT peer reaches a magnet link of the last run" {
    var world = try World.init();
    defer world.deinit();
    const content = try Content.init(world.arena.allocator(), "link");
    var peers = [_]fake_swarm.Peer{try content.servePeer()};
    defer peers[0].server.deinit();
    const uri = try std.fmt.allocPrint(world.arena.allocator(), "magnet:?xt=urn:btih:{s}", .{content.hex});
    var daemon = try Daemon.start(&world);
    _ = try daemon.sm.addMagnet(uri, world.path("data"), .{});
    daemon.stop();

    daemon = try Daemon.start(&world);
    defer daemon.stop();
    daemon.peers = &peers;
    try daemon.settle();
    const finder = daemon.el.magnet_peers orelse return error.NobodyListens;
    finder.found(finder.context, content.info_hash, &.{try net.Address.parseIp4("127.0.0.1", peers[0].server.listener.port)});
    try daemon.settle();
    try testing.expectEqual(.downloading, (try daemon.sm.getStats(&content.hex)).state);
}

test "a damaged torrent does not stop the others and stays in the database" {
    var world = try World.init();
    defer world.deinit();
    const arena = world.arena.allocator();
    const good = try Content.init(arena, "good");
    const bad = try Content.init(arena, "bad");
    try good.write(world.tmp.dir, "data");
    try world.apply(&.{
        .{ .add = .{ .torrent = .{ .info_hash = bad.info_hash, .source = .{ .metainfo = "junk" }, .name = "bad", .save_path = "/x", .added_on = 1, .run_state = .running } } },
        .{ .add = .{ .torrent = .{ .info_hash = @splat(9), .source = .{ .metainfo = bad.metainfo }, .name = "other", .save_path = "/x", .added_on = 1 } } },
        .{ .add = .{ .torrent = .{ .info_hash = good.info_hash, .source = .{ .metainfo = good.metainfo }, .name = "good", .save_path = world.path("data"), .added_on = 1 } } },
    });

    const daemon = try Daemon.start(&world);
    try daemon.settle();
    try testing.expectEqual(3, daemon.sm.count());
    try testing.expectEqualStrings("good", (try daemon.sm.getStats(&good.hex)).name);
    try testing.expectEqual(.paused, (try daemon.sm.getStats(&good.hex)).state);
    // The user can add it again after a removal.
    try daemon.sm.removeTorrent(&bad.hex);
    _ = try daemon.sm.addTorrent(bad.metainfo, world.path("data"), .{ .stopped = true });
    daemon.stop();
    try testing.expectEqualStrings("other", (try world.saved(@splat(9))).name);
    try testing.expectEqualStrings(bad.metainfo, (try world.saved(bad.info_hash)).source.metainfo);
}

fn expectUnloadable(result: anyerror!void) !void {
    if (result) |_| return error.WasAccepted else |err| try testing.expectEqual(@as(anyerror, error.TorrentUnloadable), err);
}

test "a saved torrent that cannot be loaded stays in the list, unchanged, until the user deletes it" {
    const Damage = struct {
        sql: [:0]const u8,
        message: []const u8,
        name: []const u8 = "My film",
        category: []const u8 = "films",
        has_path: bool = true,
        /// The list of its files can be trusted.
        files_known: bool = true,
    };
    const cases = [_]Damage{
        .{ .sql = "UPDATE torrent_metainfo SET bytes = x'6a756e6b'", .message = "UnexpectedByte", .files_known = false },
        .{ .sql = "UPDATE torrent_metainfo SET bytes = x''", .message = "'metainfo'", .files_known = false },
        .{ .sql = "DELETE FROM torrent_metainfo", .message = "'metainfo'", .files_known = false },
        // The metainfo is valid, but the hash is of another torrent.
        .{
            .sql = "UPDATE torrent_metainfo SET bytes = CAST('d4:infod6:lengthi4e4:name2:zz12:piece lengthi16384e6:pieces20:xxxxxxxxxxxxxxxxxxxxee' AS BLOB)",
            .message = "another torrent",
            .files_known = false,
        },
        .{ .sql = "UPDATE torrents SET save_path = ''", .message = "'save_path'", .has_path = false, .files_known = false },
        .{ .sql = "UPDATE torrents SET move_target = x'01'", .message = "'move_target'", .files_known = false },
        .{ .sql = "UPDATE torrents SET name = x'00'", .message = "'name'", .name = "bad" },
        .{ .sql = "UPDATE torrents SET run_state = 3", .message = "'run_state'" },
        .{ .sql = "UPDATE torrents SET file_priorities = x'0101'", .message = "'file_priorities'" },
        .{ .sql = "UPDATE torrents SET files_created = 7", .message = "'files_created'" },
        .{ .sql = "UPDATE torrent_categories SET category = x'01'", .message = "'category'", .category = "" },
        .{ .sql = "UPDATE torrent_tags SET tag = x'01'", .message = "'tags'" },
        .{ .sql = "UPDATE rate_limits SET dl_limit = -1", .message = "'dl_limit'" },
        // The category and the tag of the torrent are gone from the lists.
        .{ .sql = "UPDATE rate_limits SET dl_limit = -1; DELETE FROM categories; DELETE FROM global_tags", .message = "'dl_limit'", .category = "" },
    };
    for (cases) |case| {
        errdefer printReport("after: {s}\n", .{case.sql});
        var world = try World.init();
        defer world.deinit();
        const content = try Content.init(world.arena.allocator(), "bad");
        const hash = &content.hex;
        var daemon = try Daemon.start(&world);
        try daemon.addSeed(&world, content, "data", .{ .category = "films", .tags = "a", .name = "My film", .dl_limit = 1000 });
        daemon.stop();
        try world.tmp.dir.writeFile(.{ .sub_path = "data/bad/mine", .data = "not of the torrent" });
        try world.sql(case.sql);
        const before = try world.dumpTorrents();

        for (0..2) |_| {
            daemon = try Daemon.start(&world);
            {
                defer daemon.stop();
                try daemon.settle();
                const sm = &daemon.sm;
                try expectUnloadable(sm.resumeTorrent(hash));
                try expectUnloadable(sm.forceRecheck(hash));
                try expectUnloadable(sm.setForceStart(hash, true));
                try expectUnloadable(sm.pauseTorrent(hash));
                try expectUnloadable(sm.setLocation(hash, "/elsewhere"));
                try expectUnloadable(sm.setTorrentCategory(hash, ""));
                try expectUnloadable(sm.renameTorrent(hash, "x"));
                try expectUnloadable(sm.addTrackers(hash, &.{"http://127.0.0.1:1/announce"}));
                try expectUnloadable(sm.forceReannounce(hash));
                try testing.expectError(error.TorrentAlreadyExists, sm.addTorrent(content.metainfo, "/elsewhere", .{}));
                try daemon.settle();
                const stats = try sm.getStats(hash);
                try testing.expectEqual(.@"error", stats.state);
                try testing.expectEqualStrings(case.name, stats.name);
                try testing.expectEqualStrings(if (case.has_path) world.path("data") else "", stats.save_path);
                try testing.expectEqualStrings(case.category, stats.category);
                try testing.expect(std.mem.find(u8, stats.error_msg.?, case.message) != null);
                try testing.expect(!daemon.checks_seen);
                try testing.expectEqual(null, (try daemon.get(content)).torrent_id_in_shared);
                try testing.expectEqual(0, daemon.el.torrent_count);
            }
            try testing.expectEqualStrings(before, try world.dumpTorrents());
            try testing.expectEqual(files_per_torrent, try content.countFiles(world.tmp.dir, "data"));
        }

        daemon = try Daemon.start(&world);
        try daemon.settle();
        try daemon.sm.removeTorrentEx(hash, true);
        try daemon.settle();
        try testing.expectEqual(@as(usize, if (case.files_known) 0 else files_per_torrent), try content.countFiles(world.tmp.dir, "data"));
        try testing.expect(world.exists("data/bad/mine"));
        try testing.expectError(error.TorrentNotFound, daemon.sm.getStats(hash));
        daemon.stop();
        try testing.expectEqual(0, try world.countDeletions());

        // It is a new torrent now, and finds what is left.
        daemon = try Daemon.start(&world);
        defer daemon.stop();
        try testing.expectEqual(0, daemon.sm.count());
        _ = try daemon.sm.addTorrent(content.metainfo, world.path("data"), .{});
        try daemon.settle();
        const stats = try daemon.sm.getStats(hash);
        try testing.expectEqual(@as(State, if (case.files_known) .downloading else .seeding), stats.state);
    }
}

test "a torrent that a stricter version refuses names the reason, and works again in one that accepts it" {
    var world = try World.init();
    defer world.deinit();
    const arena = world.arena.allocator();
    const file = "eee12:meta versioni2e4:name1:a12:piece lengthi";
    const root = "4:infod9:file treed1:ad0:d6:lengthi5e11:pieces root32:" ++ @as([32]u8, @splat('r'));
    const good = "d" ++ root ++ file ++ "16384eee";
    // Pieces of 1 KiB, which BEP 52 forbids.
    const strict = "d" ++ root ++ file ++ "1024eee";
    var hash_v2: [32]u8 = undefined;
    varuna.crypto.Sha256.hash(good["d4:info".len .. good.len - 1], &hash_v2, .{});
    const info_hash = hash_v2[0..20].*;
    const hex = std.fmt.bytesToHex(info_hash, .lower);
    try world.apply(&.{.{ .add = .{ .torrent = .{
        .info_hash = info_hash,
        .source = .{ .metainfo = strict },
        .name = "old",
        .save_path = world.path("data"),
        .added_on = 1,
    } } }});

    var daemon = try Daemon.start(&world);
    try daemon.settle();
    const stats = try daemon.sm.getStats(&hex);
    try testing.expectEqual(.@"error", stats.state);
    try testing.expect(std.mem.find(u8, stats.error_msg.?, "InvalidPieceLength") != null);
    daemon.stop();

    // As if this version accepted it.
    try world.sql(try std.fmt.allocPrintSentinel(arena, "UPDATE torrent_metainfo SET bytes = x'{x}'", .{good}, 0));
    daemon = try Daemon.start(&world);
    defer daemon.stop();
    try daemon.settle();
    try testing.expectEqual(.paused, (try daemon.sm.getStats(&hex)).state);
    try testing.expectEqual(null, (try daemon.sm.getStats(&hex)).error_msg);
}

test "the files of an unloadable torrent are read from the disk by the next one" {
    var world = try World.init();
    defer world.deinit();
    const content = try Content.init(world.arena.allocator(), "seed");
    var daemon = try Daemon.start(&world);
    try daemon.addSeed(&world, content, "data", .{});
    daemon.stop();
    try world.sql("UPDATE torrents SET run_state = 3");
    daemon = try Daemon.start(&world);
    defer daemon.stop();
    try daemon.settle();
    try testing.expect(!daemon.sm.suspect_files.has(world.path("data"), "seed/0"));
    try daemon.sm.removeTorrent(&content.hex);
    try testing.expect(daemon.sm.suspect_files.has(world.path("data"), "seed/0"));
}

test "a torrent whose saved move cannot be repeated shows that, and can be deleted" {
    var world = try World.init();
    defer world.deinit();
    const content = try Content.init(world.arena.allocator(), "moving");
    var daemon = try Daemon.start(&world);
    try daemon.addSeed(&world, content, "data", .{});
    daemon.stop();
    try world.sql("UPDATE torrents SET move_target = 'not/absolute'");
    const before = try world.dumpTorrents();
    for (0..2) |_| {
        daemon = try Daemon.start(&world);
        defer daemon.stop();
        try daemon.settle();
        const stats = try daemon.sm.getStats(&content.hex);
        try testing.expectEqual(.@"error", stats.state);
        try testing.expect(std.mem.find(u8, stats.error_msg.?, "not/absolute") != null);
        try testing.expectEqualStrings(before, try world.dumpTorrents());
    }
    daemon = try Daemon.start(&world);
    defer daemon.stop();
    try daemon.settle();
    try daemon.sm.removeTorrentEx(&content.hex, true);
    try daemon.settle();
    try testing.expectEqual(0, try content.countFiles(world.tmp.dir, "data"));
}

test "a saved magnet link that cannot be loaded asks nobody" {
    var world = try World.init();
    defer world.deinit();
    const content = try Content.init(world.arena.allocator(), "link");
    const uri = try std.fmt.allocPrint(world.arena.allocator(), "magnet:?xt=urn:btih:{s}&dn=Link", .{content.hex});
    for ([_][:0]const u8{ "UPDATE torrents SET magnet = 'magnet:?dn=x'", "UPDATE torrents SET run_state = 9" }) |damage| {
        try world.apply(&.{.{ .add = .{ .torrent = .{ .info_hash = content.info_hash, .source = .{ .magnet = uri }, .name = "Link", .save_path = world.path("data"), .added_on = 1, .run_state = .running } } }});
        try world.sql(damage);
        const daemon = try Daemon.start(&world);
        defer daemon.stop();
        try daemon.settle();
        try expectUnloadable(daemon.sm.resumeTorrent(&content.hex));
        if (daemon.sm.addManualPeers(&content.hex, &.{try net.Address.parseIp4("127.0.0.1", 1)})) |_| return error.WasAccepted else |_| {}
        try daemon.settle();
        const stats = try daemon.sm.getStats(&content.hex);
        try testing.expectEqual(.@"error", stats.state);
        try testing.expectEqualStrings("Link", stats.name);
        try testing.expectEqual(0, daemon.el.metadata_fetches.items.len);
        try daemon.sm.removeTorrentEx(&content.hex, true);
    }
}

test "a missing disk stops the torrent, and the next start finds everything" {
    var world = try World.init();
    defer world.deinit();
    const content = try Content.init(world.arena.allocator(), "seed");
    var daemon = try Daemon.start(&world);
    try daemon.addSeed(&world, content, "disk", .{});
    daemon.stop();

    try world.tmp.dir.makeDir("away");
    const moved = try std.fmt.allocPrintSentinel(world.arena.allocator(), "{s}/away/disk", .{world.root}, 0);
    const place = try std.fmt.allocPrintSentinel(world.arena.allocator(), "{s}/disk", .{world.root}, 0);
    try testing.expectEqual(0, std.c.rename(place, moved));
    daemon = try Daemon.start(&world);
    try daemon.settle();
    const stats = try daemon.sm.getStats(&content.hex);
    try testing.expectEqual(.@"error", stats.state);
    try testing.expect(std.mem.find(u8, stats.error_msg.?, "storage unavailable") != null);
    try testing.expect(!world.exists("disk"));
    // Trying again does not create an empty copy either.
    try daemon.sm.resumeTorrent(&content.hex);
    try daemon.settle();
    try testing.expect(!world.exists("disk"));
    daemon.stop();

    try testing.expectEqual(0, std.c.rename(moved, place));
    daemon = try Daemon.start(&world);
    try daemon.settle();
    try testing.expectEqual(.seeding, (try daemon.sm.getStats(&content.hex)).state);
    try testing.expect(!daemon.checks_seen);
    daemon.stop();

    // Only a check that the user asks for starts from nothing.
    try world.tmp.dir.deleteTree("disk");
    daemon = try Daemon.start(&world);
    defer daemon.stop();
    try daemon.settle();
    try testing.expectEqual(.@"error", (try daemon.sm.getStats(&content.hex)).state);
    try daemon.sm.forceRecheck(&content.hex);
    try daemon.settle();
    try testing.expectEqual(.downloading, (try daemon.sm.getStats(&content.hex)).state);
    try testing.expectEqual(0, (try daemon.sm.getStats(&content.hex)).progress);
}

test "a torrent stops if one file with finished pieces is gone" {
    var world = try World.init();
    defer world.deinit();
    const content = try Content.init(world.arena.allocator(), "hole");
    var daemon = try Daemon.start(&world);
    try daemon.addSeed(&world, content, "data", .{});
    daemon.stop();

    try world.tmp.dir.deleteFile("data/hole/1");
    daemon = try Daemon.start(&world);
    defer daemon.stop();
    try daemon.settle();
    const stats = try daemon.sm.getStats(&content.hex);
    try testing.expectEqual(.@"error", stats.state);
    try testing.expect(std.mem.find(u8, stats.error_msg.?, "hole/1") != null);
    try testing.expect(!world.exists("data/hole/1"));
}

test "a torrent whose file is outside its folder stops and names both paths" {
    var world = try World.init();
    defer world.deinit();
    const arena = world.arena.allocator();
    const data: [piece_size]u8 = @splat('d');
    var hash: [20]u8 = undefined;
    Sha1.hash(&data, &hash, .{});
    const info = try std.fmt.allocPrint(arena, "d5:filesld6:lengthi{d}e4:pathl5:a.bineee4:name4:lone12:piece lengthi{d}e6:pieces20:{s}e", .{ piece_size, piece_size, &hash });
    var info_hash: [20]u8 = undefined;
    Sha1.hash(info, &info_hash, .{});
    const hex = std.fmt.bytesToHex(info_hash, .lower);
    try world.tmp.dir.makeDir("data");
    try world.tmp.dir.writeFile(.{ .sub_path = "data/a.bin", .data = &data });
    try world.apply(&.{ .{ .add = .{ .torrent = .{
        .info_hash = info_hash,
        .source = .{ .metainfo = try std.fmt.allocPrint(arena, "d4:info{s}e", .{info}) },
        .name = "lone",
        .save_path = world.path("data"),
        .added_on = 1,
        .run_state = .running,
        .files_created = true,
    } } }, .{ .pieces_added = .{ .info_hash = info_hash, .pieces = &.{0} } } });

    const daemon = try Daemon.start(&world);
    defer daemon.stop();
    try daemon.settle();
    const stats = try daemon.sm.getStats(&hex);
    try testing.expectEqual(.@"error", stats.state);
    for ([_][]const u8{ "data/lone/a.bin", "data/a.bin" }) |path| {
        try testing.expect(std.mem.find(u8, stats.error_msg.?, world.path(path)) != null);
    }
    try testing.expect(!world.exists("data/lone"));

    // It seeds once the user has moved the file.
    try world.tmp.dir.makeDir("data/lone");
    try testing.expectEqual(0, std.c.rename(
        try arena.dupeSentinel(u8, world.path("data/a.bin"), 0),
        try arena.dupeSentinel(u8, world.path("data/lone/a.bin"), 0),
    ));
    try daemon.sm.resumeTorrent(&hex);
    try daemon.settle();
    try testing.expectEqual(.seeding, (try daemon.sm.getStats(&hex)).state);
}

test "the queue knows which torrents of the last run are finished before they start" {
    var world = try World.init();
    defer world.deinit();
    const arena = world.arena.allocator();
    const names = [_][]const u8{ "seed1", "download1", "seed2", "download2" };
    var contents: [names.len]*Content = undefined;
    for (&contents, names) |*content, name| {
        content.* = try Content.init(arena, name);
        try content.*.write(world.tmp.dir, "data");
        const finished = std.mem.startsWith(u8, name, "seed");
        try world.apply(&.{
            .{
                .add = .{
                    .torrent = .{
                        .info_hash = content.*.info_hash,
                        .source = .{ .metainfo = content.*.metainfo },
                        .name = name,
                        .save_path = world.path("data"),
                        .added_on = 1,
                        // An older version did not save when a seed was finished.
                        .completed_on = 0,
                        .run_state = .running,
                        .files_created = true,
                    },
                },
            },
            .{ .pieces_added = .{ .info_hash = content.*.info_hash, .pieces = if (finished) &.{ 0, 1, 2, 3, 4, 5 } else &.{0} } },
        });
    }
    const daemon = try Daemon.create(&world);
    defer daemon.stop();
    daemon.sm.queue_manager.config = .{ .enabled = true, .max_active_downloads = 1, .max_active_uploads = 1, .max_active_torrents = -1 };
    try daemon.sm.restoreTorrents();
    for (0..5_000) |_| {
        try daemon.pass();
        var active: usize = 0;
        for (contents) |content| {
            const session = daemon.sm.sessions.get(&content.hex) orelse continue;
            active += @intFromBool(session.state != .queued and session.state != .paused);
        }
        try testing.expect(active <= 2);
        if (daemon.isIdle()) break;
    } else return error.DaemonNeverIdle;
    for (contents, [_]State{ .seeding, .downloading, .queued, .queued }) |content, state| {
        try testing.expectEqual(state, (try daemon.sm.getStats(&content.hex)).state);
    }
    try testing.expectEqual(names.len, daemon.sm.queue_manager.queue.items.len);
}

test "a missing disk stops a download that has no finished piece yet" {
    var world = try World.init();
    defer world.deinit();
    const content = try Content.init(world.arena.allocator(), "new");
    try world.apply(&.{.{ .add = .{ .torrent = .{
        .info_hash = content.info_hash,
        .source = .{ .metainfo = content.metainfo },
        .name = "new",
        .save_path = world.path("disk"),
        .added_on = 1,
        .run_state = .running,
        .files_created = true,
    } } }});
    const daemon = try Daemon.start(&world);
    defer daemon.stop();
    try daemon.settle();
    try testing.expectEqual(.@"error", (try daemon.sm.getStats(&content.hex)).state);
    try testing.expect(!world.exists("disk"));
}

test "pieces in doubt are read again, and only those" {
    var world = try World.init();
    defer world.deinit();
    const content = try Content.init(world.arena.allocator(), "doubt");
    try content.write(world.tmp.dir, "data");
    // Piece 0 is damaged, but the resume DB trusts it. Pieces 2 and 3 were
    // written before the kill; 3 did not reach the disk.
    var file = try world.tmp.dir.openFile("data/doubt/0", .{ .mode = .read_write });
    try file.pwriteAll("xx", 0);
    file.close();
    file = try world.tmp.dir.openFile("data/doubt/1", .{ .mode = .read_write });
    try file.pwriteAll("xx", piece_size);
    file.close();
    try world.apply(&.{ .{ .add = .{ .torrent = .{
        .info_hash = content.info_hash,
        .source = .{ .metainfo = content.metainfo },
        .name = "doubt",
        .save_path = world.path("data"),
        .added_on = 1,
        .run_state = .running,
        .files_created = true,
        .unverified_pieces = &.{0b0011_0000},
    } } }, .{ .pieces_added = .{ .info_hash = content.info_hash, .pieces = &.{ 0, 1 } } } });

    const daemon = try Daemon.start(&world);
    try daemon.settle();
    try testing.expectEqual(.downloading, (try daemon.sm.getStats(&content.hex)).state);
    const tracker = &(try daemon.get(content)).piece_tracker.?;
    for ([_]bool{ true, true, true, false, false, false }, 0..) |finished, piece| {
        try testing.expectEqual(finished, tracker.isPieceComplete(@intCast(piece)));
    }
    daemon.stop();
    try testing.expectEqual(0, (try world.saved(content.info_hash)).unverified_pieces.len);
}

const Ending = enum { pause, pause_during_sync, pause_and_exit, exit, resume_at_once, failed_sync };

test "pieces that finished just before a pause or an exit are saved as finished" {
    for (std.enums.values(Ending)) |ending| {
        errdefer printReport("ending: {t}\n", .{ending});
        var world = try World.init();
        defer world.deinit();
        const content = try Content.init(world.arena.allocator(), "fresh");
        try content.write(world.tmp.dir, "data");
        try world.apply(&.{.{ .add = .{ .torrent = .{
            .info_hash = content.info_hash,
            .source = .{ .metainfo = content.metainfo },
            .name = "fresh",
            .save_path = world.path("data"),
            .added_on = 1,
            .run_state = .running,
            .files_created = true,
        } } }});

        var daemon = try Daemon.start(&world);
        try daemon.settle();
        const session = try daemon.get(content);
        const id = session.torrent_id_in_shared.?;
        for (0..3) |piece| {
            // The last piece comes after the periodic sync began.
            if (piece == 2 and ending == .pause_during_sync) daemon.el.submitTorrentSync(id, false);
            _ = session.piece_tracker.?.completePiece(@intCast(piece), piece_size);
            try daemon.el.markPieceAwaitingDurability(id, @intCast(piece));
        }

        // An error that an earlier fsync took from the kernel says that the
        // pieces may be lost, although the next fsync succeeds.
        if (ending == .failed_sync) daemon.el.getTorrentContext(id).?.disk.failure = .{ .operation = .sync, .err = error.InputOutput };
        if (ending != .exit) try daemon.sm.pauseTorrent(&content.hex);
        if (ending == .resume_at_once) {
            try daemon.sm.resumeTorrent(&content.hex);
            try daemon.settle();
        }
        if (ending == .exit or ending == .pause_and_exit) {
            defer varuna.io.signal.uninstallForTest();
            var main_loop: varuna.daemon.main_loop.MainLoopOf(varuna.io.backend.RealIO) = .{
                .event_loop = &daemon.el,
                .session_manager = &daemon.sm,
            };
            daemon.el.draining = true;
            daemon.el.drain_deadline = daemon.el.clock.now() + 20;
            while (!varuna.io.signal.isShutdownRequested()) {
                _ = main_loop.beginDrain();
                main_loop.tick();
            }
            main_loop.persistAll();
        } else {
            for (0..1_000) |_| {
                if (!daemon.el.anySyncInFlight()) break;
                try daemon.pass();
            } else return error.SyncNeverEnds;
        }
        daemon.stop();

        const saved = try world.saved(content.info_hash);
        const doubtful = ending == .failed_sync;
        try testing.expectEqual(doubtful, saved.unverified_pieces.len > 0);
        daemon = try Daemon.start(&world);
        defer daemon.stop();
        try daemon.settle();
        if (ending != .exit and ending != .resume_at_once) {
            try testing.expectEqual(.paused, (try daemon.sm.getStats(&content.hex)).state);
            try daemon.sm.resumeTorrent(&content.hex);
            try daemon.settle();
        }
        try testing.expectEqual(doubtful, daemon.checks_seen);
        try testing.expectEqual(3, (try daemon.sm.getStats(&content.hex)).pieces_have);
    }
}

test "a torrent that a disk error stopped waits for the user" {
    var world = try World.init();
    defer world.deinit();
    const content = try Content.init(world.arena.allocator(), "full");
    try content.write(world.tmp.dir, "data");
    try world.apply(&.{.{ .add = .{ .torrent = .{
        .info_hash = content.info_hash,
        .source = .{ .metainfo = content.metainfo },
        .name = "full",
        .save_path = world.path("data"),
        .added_on = 1,
        .run_state = .running,
        .error_message = "disk full",
        .needs_recheck = true,
        .files_created = true,
    } } }});
    const daemon = try Daemon.start(&world);
    try daemon.settle();
    try testing.expectEqual(.@"error", (try daemon.sm.getStats(&content.hex)).state);
    try testing.expectEqualStrings("disk full", (try daemon.sm.getStats(&content.hex)).error_msg.?);
    try daemon.sm.resumeTorrent(&content.hex);
    try daemon.settle();
    try testing.expect(daemon.checks_seen);
    try testing.expectEqual(.seeding, (try daemon.sm.getStats(&content.hex)).state);
    daemon.stop();
    const saved = try world.saved(content.info_hash);
    try testing.expectEqualStrings("", saved.error_message);
    try testing.expect(!saved.needs_recheck);
}

test "a recheck does not start a torrent that the user stopped after a disk error" {
    var world = try World.init();
    defer world.deinit();
    const content = try Content.init(world.arena.allocator(), "full");
    try content.write(world.tmp.dir, "data");
    try world.apply(&.{.{ .add = .{ .torrent = .{
        .info_hash = content.info_hash,
        .source = .{ .metainfo = content.metainfo },
        .name = "full",
        .save_path = world.path("data"),
        .added_on = 1,
        .run_state = .running,
        .error_message = "disk full",
        .files_created = true,
    } } }});
    const daemon = try Daemon.start(&world);
    defer daemon.stop();
    try daemon.settle();
    try daemon.sm.pauseTorrent(&content.hex);
    try testing.expectEqual(.@"error", (try daemon.sm.getStats(&content.hex)).state);
    try daemon.sm.forceRecheck(&content.hex);
    try testing.expect(daemon.sm.busy.contains(content.hex));
    try daemon.settle();
    try testing.expect(daemon.checks_seen);
    try testing.expectEqual(.paused, (try daemon.sm.getStats(&content.hex)).state);
}

/// The files of the torrent that was just added, not of the one before it.
fn expectFresh(daemon: *Daemon, world: *World, content: *const Content) !void {
    try daemon.settle();
    const stats = try daemon.sm.getStats(&content.hex);
    try testing.expectEqual(.downloading, stats.state);
    try testing.expectEqual(0, stats.pieces_have);
    try testing.expectEqualStrings("", stats.category);
    for ([_][]const u8{ "0", "1", "2" }) |file| {
        const bytes = try world.tmp.dir.readFileAlloc(testing.allocator, try std.fmt.allocPrint(world.arena.allocator(), "data/again/{s}", .{file}), file_size + 1);
        defer testing.allocator.free(bytes);
        try testing.expect(std.mem.allEqual(u8, bytes, 0));
        try testing.expectEqual(file_size, bytes.len);
    }
    try testing.expectEqual(0, try world.countDeletions());
}

test "a torrent can be added again while its old files are being deleted" {
    var world = try World.init();
    defer world.deinit();
    const arena = world.arena.allocator();
    const content = try Content.init(arena, "again");
    const variant = try Content.initVariant(arena, "again", "6:source1:x");
    const daemon = try Daemon.start(&world);
    defer daemon.stop();
    try daemon.addSeed(&world, content, "data", .{ .category = "films" });

    // The same torrent, and then another one with files at the same places.
    for ([_]*Content{ content, variant }) |added| {
        daemon.deletions_halted = true;
        try daemon.sm.removeTorrentEx(&content.hex, true);
        _ = try daemon.sm.addTorrent(added.metainfo, world.path("data"), .{});
        for (0..20) |_| try daemon.pass();
        try testing.expectEqual(.checking, (try daemon.sm.getStats(&added.hex)).state);
        daemon.deletions_halted = false;
        try expectFresh(daemon, &world, added);
    }
}

test "a magnet link can be added while the files of the same torrent are being deleted" {
    var world = try World.init();
    defer world.deinit();
    const arena = world.arena.allocator();
    const content = try Content.init(arena, "again");
    var peers = [_]fake_swarm.Peer{try content.servePeer()};
    defer peers[0].server.deinit();
    const daemon = try Daemon.start(&world);
    defer daemon.stop();
    try daemon.addSeed(&world, content, "data", .{});
    daemon.peers = &peers;
    daemon.deletions_halted = true;
    try daemon.sm.removeTorrentEx(&content.hex, true);
    _ = try daemon.sm.addMagnet(try std.fmt.allocPrint(arena, "magnet:?xt=urn:btih:{s}", .{content.hex}), world.path("data"), .{});
    try daemon.introduce(content, &peers[0]);
    for (0..5_000) |_| {
        if ((try daemon.sm.getStats(&content.hex)).state != .metadata_fetching) break;
        try daemon.pass();
    } else return error.NoMetadata;
    for (0..20) |_| try daemon.pass();
    try testing.expectEqual(.checking, (try daemon.sm.getStats(&content.hex)).state);
    daemon.deletions_halted = false;
    try expectFresh(daemon, &world, content);
}

test "a torrent that waits for a deletion can be stopped, removed and added again" {
    var world = try World.init();
    defer world.deinit();
    const content = try Content.init(world.arena.allocator(), "again");
    const daemon = try Daemon.start(&world);
    defer daemon.stop();
    try daemon.addSeed(&world, content, "data", .{});
    daemon.deletions_halted = true;
    try daemon.sm.removeTorrentEx(&content.hex, true);
    _ = try daemon.sm.addTorrent(content.metainfo, world.path("data"), .{});
    try daemon.pass();
    try daemon.sm.pauseTorrent(&content.hex);
    try testing.expectEqual(.paused, (try daemon.sm.getStats(&content.hex)).state);
    try daemon.sm.resumeTorrent(&content.hex);
    try testing.expectEqual(.checking, (try daemon.sm.getStats(&content.hex)).state);
    try daemon.sm.removeTorrentEx(&content.hex, true);

    // Nothing is in the way at another place.
    _ = try daemon.sm.addTorrent(content.metainfo, world.path("elsewhere"), .{});
    for (0..5_000) |_| {
        if ((try daemon.sm.getStats(&content.hex)).state == .downloading) break;
        try daemon.pass();
    } else return error.WaitsForNothing;
    try daemon.sm.removeTorrentEx(&content.hex, true);
    _ = try daemon.sm.addTorrent(content.metainfo, world.path("data"), .{});
    daemon.deletions_halted = false;
    try expectFresh(daemon, &world, content);
    try testing.expect(!world.exists("elsewhere/again"));
}

test "a torrent added right after a start waits for the deletions of the last run" {
    var world = try World.init();
    defer world.deinit();
    const content = try Content.init(world.arena.allocator(), "again");
    try content.write(world.tmp.dir, "data");
    try world.apply(&.{
        .{ .add = .{ .torrent = .{
            .info_hash = content.info_hash,
            .source = .{ .metainfo = content.metainfo },
            .name = content.name,
            .save_path = world.path("data"),
            .added_on = 1,
            .files_created = true,
        } } },
        .{ .remove = .{ .info_hash = content.info_hash, .delete_files = true } },
    });
    const daemon = try Daemon.start(&world);
    defer daemon.stop();
    _ = try daemon.sm.addTorrent(content.metainfo, world.path("data"), .{});
    try testing.expect((try daemon.get(content)).waits_for_old_files);
    try expectFresh(daemon, &world, content);
}

test "a torrent added again at another path has only the pieces that are there" {
    var world = try World.init();
    defer world.deinit();
    const content = try Content.init(world.arena.allocator(), "known");
    const daemon = try Daemon.start(&world);
    defer daemon.stop();
    try daemon.addSeed(&world, content, "first", .{});
    try testing.expectError(error.TorrentAlreadyExists, daemon.sm.addTorrent(content.metainfo, world.path("second"), .{}));
    try daemon.sm.removeTorrentEx(&content.hex, false);
    try daemon.settle();

    _ = try daemon.sm.addTorrent(content.metainfo, world.path("second"), .{});
    try daemon.settle();
    try testing.expectEqual(0, (try daemon.sm.getStats(&content.hex)).pieces_have);
    try daemon.sm.removeTorrentEx(&content.hex, false);
    try daemon.settle();
    _ = try daemon.sm.addTorrent(content.metainfo, world.path("first"), .{});
    try daemon.settle();
    try testing.expectEqual(piece_count, (try daemon.sm.getStats(&content.hex)).pieces_have);
}

test "a torrent added again after an upgrade keeps finished pieces only where files are" {
    var world = try World.init();
    defer world.deinit();
    const content = try Content.init(world.arena.allocator(), "old");
    try content.write(world.tmp.dir, "data");
    try world.tmp.dir.deleteFile("data/old/2");
    {
        var db = try varuna.storage.resume_state.ResumeDb.open(world.db_path);
        defer db.close();
        for (0..piece_count) |piece| try db.markComplete(content.info_hash, @intCast(piece));
        try db.saveTorrentCategory(content.info_hash, "films");
        try db.saveCategory("films", "");
    }
    const daemon = try Daemon.start(&world);
    _ = try daemon.sm.addTorrent(content.metainfo, world.path("data"), .{});
    try daemon.settle();
    const stats = try daemon.sm.getStats(&content.hex);
    try testing.expectEqual(piece_count - 2, stats.pieces_have);
    try testing.expectEqualStrings("films", stats.category);
    daemon.stop();

    const second = try Daemon.start(&world);
    defer second.stop();
    try second.settle();
    try testing.expectEqual(piece_count - 2, (try second.sm.getStats(&content.hex)).pieces_have);
}

test "a newer database is refused" {
    var world = try World.init();
    defer world.deinit();
    (try Daemon.start(&world)).stop();
    var db: ?*varuna.storage.sqlite3.Db = null;
    try testing.expectEqual(sqlite.SQLITE_OK, sqlite.sqlite3_open_v2(world.db_path, &db, sqlite.SQLITE_OPEN_READWRITE, null));
    try sqlite.exec(db.?, "PRAGMA user_version = 99");
    _ = sqlite.sqlite3_close(db.?);
    try testing.expectError(error.SqliteSchemaTooNew, Daemon.start(&world));
}

test "many torrents come back a few at a time and in the order of the queue" {
    var world = try World.init();
    defer world.deinit();
    const arena = world.arena.allocator();
    const total = 60;
    var contents: [total]*Content = undefined;
    for (&contents, 0..) |*content, i| {
        content.* = try Content.init(arena, try std.fmt.allocPrint(arena, "t{d}", .{i}));
        try content.*.write(world.tmp.dir, "data");
        try world.apply(&.{ .{ .add = .{ .torrent = .{
            .info_hash = content.*.info_hash,
            .source = .{ .metainfo = content.*.metainfo },
            .name = content.*.name,
            .save_path = world.path("data"),
            .added_on = 1,
            .run_state = .running,
            .files_created = true,
        } } }, .{ .pieces_added = .{ .info_hash = content.*.info_hash, .pieces = &.{ 0, 1, 2, 3, 4, 5 } } } });
    }

    {
        const daemon = try Daemon.start(&world);
        defer daemon.stop();
        while (!daemon.isIdle()) {
            try daemon.pass();
            var workers: u32 = 0;
            for (contents) |content| {
                const session = daemon.sm.sessions.get(&content.hex) orelse continue;
                workers += @intFromBool(!session.start_job.isIdle());
            }
            try testing.expect(workers <= 16);
        }
        try daemon.settle();
        for (contents) |content| try testing.expectEqual(.seeding, (try daemon.sm.getStats(&content.hex)).state);
        // A thread and a ring for each torrent would hold up the event loop.
        const start_workers = daemon.el.start_workers.?;
        try testing.expect(start_workers.started <= 8);
        try testing.expect(start_workers.ios_made.load(.monotonic) <= 8);
    }

    // With a limit, exactly the first ones seed, at any moment.
    const daemon = try Daemon.create(&world);
    defer daemon.stop();
    daemon.sm.queue_manager.config = .{ .enabled = true, .max_active_downloads = 1, .max_active_uploads = 3 };
    try daemon.sm.restoreTorrents();
    for (0..200) |_| {
        try daemon.pass();
        for (contents[3..]) |content| {
            const session = daemon.sm.sessions.get(&content.hex) orelse continue;
            try testing.expect(session.state == .queued or session.state == .paused);
        }
        if (daemon.isIdle()) break;
    }
    daemon.sm.runQueueEnforcement();
    try daemon.settle();
    for (contents[0..3]) |content| try testing.expectEqual(.seeding, (try daemon.sm.getStats(&content.hex)).state);
    for (contents[3..]) |content| try testing.expectEqual(.queued, (try daemon.sm.getStats(&content.hex)).state);

    // Without the queue nothing waits in it.
    daemon.sm.setQueueing(false);
    try daemon.settle();
    for (contents) |content| try testing.expectEqual(.seeding, (try daemon.sm.getStats(&content.hex)).state);
}

/// A daemon that knows DHT nodes, none of which answers.
const DaemonWithDht = struct {
    daemon: *Daemon,
    engine: *DhtEngine,

    fn start(world: *World) !DaemonWithDht {
        const daemon = try Daemon.create(world);
        errdefer daemon.stop();
        const engine = try DhtEngine.create(testing.allocator, &daemon.el.random, @splat(0xbb));
        for (0..20) |i| {
            const id = varuna.dht.node_id.generateRandom(&daemon.el.random);
            _ = engine.table.addNode(.{ .id = id, .address = .initIp4(.{ 127, 0, 0, 1 }, @intCast(i + 1)) }, 1);
        }
        daemon.el.dht_engine = engine;
        // The searches begin when all torrents are there.
        engine.enabled = false;
        try daemon.sm.restoreTorrents();
        // The files of a torrent may be open before the main loop looks at it.
        while (daemon.sm.isBusyStarting()) {
            daemon.sm.tickRestore();
            daemon.sm.tickStarts();
            var iter = daemon.sm.sessions.valueIterator();
            while (iter.next()) |session| {
                const job = &session.*.start_job;
                while (!job.isIdle() and !job.isDone()) std.Thread.yield() catch {};
            }
        }
        try daemon.settle();
        try daemon.pass();
        engine.enabled = true;
        return .{ .daemon = daemon, .engine = engine };
    }

    fn stop(self: DaemonWithDht) void {
        self.daemon.stop();
        self.free();
    }

    fn kill(self: DaemonWithDht) void {
        self.daemon.kill();
        self.free();
    }

    fn free(self: DaemonWithDht) void {
        self.engine.deinit();
        testing.allocator.destroy(self.engine);
    }

    /// Run until `count` torrents have been searched, however fast that goes.
    /// Nobody answers in these tests, so every search still runs at the end.
    fn searchSome(self: DaemonWithDht, count: usize, searched: *std.AutoHashMap([20]u8, void)) !void {
        while (self.engine.searches_running < count) try self.daemon.pass();
        try testing.expectEqual(count, self.engine.searches_running);
        for (self.engine.active_lookups.items) |maybe_lookup| {
            const lookup = maybe_lookup orelse continue;
            if (lookup.kind == .get_peers) try searched.put(lookup.target, {});
        }
    }
};

test "a restart goes on with the DHT searches where the last run ended" {
    var world = try World.init();
    defer world.deinit();
    const arena = world.arena.allocator();
    const runs = 7;
    const searches_per_run = 8;
    var contents: [runs * searches_per_run]*Content = undefined;
    for (&contents, 0..) |*content, i| {
        content.* = try Content.init(arena, try std.fmt.allocPrint(arena, "t{d}", .{i}));
        const uri = try std.fmt.allocPrint(arena, "magnet:?xt=urn:btih:{s}", .{content.*.hex});
        // Most are magnet links that nobody has the metadata for, because they
        // need no files.
        try world.apply(&.{.{ .add = .{ .torrent = .{
            .info_hash = content.*.info_hash,
            .source = if (i % 7 == 1) .{ .metainfo = content.*.metainfo } else .{ .magnet = uri },
            .name = content.*.name,
            .save_path = world.path("data"),
            .added_on = 1,
            .run_state = .running,
        } } }});
    }

    var searched: std.AutoHashMap([20]u8, void) = .init(testing.allocator);
    defer searched.deinit();
    defer crash_vfs.disarm();
    for (0..runs) |i| {
        // Without this, `kill` would save like `stop`.
        if (i % 2 == 1) crash_vfs.arm(std.math.maxInt(u32));
        const run: DaemonWithDht = try .start(&world);
        try testing.expectEqual(contents.len, run.engine.registeredSearchCount());
        try run.searchSome(searches_per_run, &searched);
        if (i % 2 == 0) {
            run.stop();
            continue;
        }
        // Most is saved also if the daemon is killed, but not for each search.
        const sm = &run.daemon.sm;
        sm.active_scan.period_ms = 0;
        sm.dht_searches_saved_ms = run.daemon.el.clock.nowMs();
        sm.tickActiveSessions();
        try testing.expect(sm.unsaved_dht_searches.items.len > 0);
        sm.dht_searches_saved_ms -= 11 * std.time.ms_per_min;
        sm.tickActiveSessions();
        sm.store_writer.?.flush();
        run.kill();
    }
    try testing.expectEqual(contents.len, searched.count());

    // A new torrent does not wait for those that came back.
    const run: DaemonWithDht = try .start(&world);
    defer run.stop();
    const added = try Content.init(arena, "added");
    _ = try run.daemon.sm.addTorrent(added.metainfo, world.path("data"), .{});
    run.engine.enabled = false;
    try run.daemon.settle();
    run.engine.enabled = true;
    searched.clearRetainingCapacity();
    try run.searchSome(1, &searched);
    try testing.expect(searched.contains(added.info_hash));

    // Nor does one that the user stops and starts.
    const search = run.engine.searches.get(contents[1].info_hash).?;
    try testing.expect(search.queue != .new);
    try run.daemon.sm.pauseTorrent(&contents[1].hex);
    try run.daemon.settle();
    try run.daemon.sm.resumeTorrent(&contents[1].hex);
    run.engine.enabled = false;
    try run.daemon.settle();
    try run.daemon.pass();
    try testing.expectEqual(.new, run.engine.searches.get(contents[1].info_hash).?.queue);
}

test "a seed that comes back tells its tracker that it started, not that it completed" {
    var world = try World.init();
    defer world.deinit();
    const arena = world.arena.allocator();
    const content = try Content.init(arena, "seed");
    try content.write(world.tmp.dir, "data");

    const server = try posix.socket(posix.AF.INET, posix.SOCK.STREAM | posix.SOCK.CLOEXEC | posix.SOCK.NONBLOCK, 0);
    defer posix.close(server);
    var address = net.Address.initIp4(.{ 127, 0, 0, 1 }, 0);
    try posix.bind(server, &address.any, address.getOsSockLen());
    try posix.listen(server, 8);
    var len: posix.socklen_t = @sizeOf(net.Address);
    try posix.getsockname(server, &address.any, &len);
    const url = try std.fmt.allocPrint(arena, "http://127.0.0.1:{d}/announce", .{address.getPort()});

    try world.apply(&.{ .{ .add = .{ .torrent = .{
        .info_hash = content.info_hash,
        .source = .{ .metainfo = try std.fmt.allocPrint(arena, "d8:announce{d}:{s}{s}", .{ url.len, url, content.metainfo[1..] }) },
        .name = "seed",
        .save_path = world.path("data"),
        .added_on = 1,
        .run_state = .running,
        .files_created = true,
    } } }, .{ .pieces_added = .{ .info_hash = content.info_hash, .pieces = &.{ 0, 1, 2, 3, 4, 5 } } } });

    const daemon = try Daemon.start(&world);
    defer daemon.stop();
    const connection = for (0..5_000) |_| {
        try daemon.pass();
        break posix.accept(server, null, null, posix.SOCK.CLOEXEC | posix.SOCK.NONBLOCK) catch continue;
    } else return error.NoAnnounce;
    defer posix.close(connection);
    var request: [2048]u8 = undefined;
    const size = for (0..5_000) |_| {
        try daemon.pass();
        break posix.read(connection, &request) catch continue;
    } else return error.NoRequest;
    _ = try posix.write(connection, "HTTP/1.1 200 OK\r\nContent-Length: 30\r\nConnection: close\r\n\r\nd8:intervali1800e5:peers0:e   ");
    try testing.expect(std.mem.find(u8, request[0..size], "event=started") != null);
    try testing.expect(std.mem.find(u8, request[0..size], "event=completed") == null);
}

// ── Kills ─────────────────────────────────────────────────

const Operation = enum { add, move, remove, remove_with_files };

/// What the daemon did before the kill came.
const Moment = union(enum) {
    /// At this database write.
    write: u32,
    /// After this many passes of the main loop.
    pass: u32,
};

/// Two torrents that seed from the same place, except that `victim` is not
/// added yet if the operation is to add it. Each kill starts from here.
const Victims = struct {
    world: *World,
    operation: Operation,
    content: *Content,
    /// It must not be touched by what happens to `content`.
    other: *Content,
    db: []const u8,

    fn init(world: *World, operation: Operation) !Victims {
        const arena = world.arena.allocator();
        const content = try Content.init(arena, "victim");
        const other = try Content.init(arena, "other");
        const daemon = try Daemon.start(world);
        {
            defer daemon.stop();
            try daemon.addSeed(world, other, "old", .{});
            if (operation != .add) try daemon.addSeed(world, content, "old", .{});
        }
        return .{
            .world = world,
            .operation = operation,
            .content = content,
            .other = other,
            .db = try world.tmp.dir.readFileAlloc(arena, "resume.db", 16 << 20),
        };
    }

    fn reset(self: *const Victims) !void {
        const dir = self.world.tmp.dir;
        for ([_][]const u8{ "old", "new", "resume.db-wal", "resume.db-shm" }) |name| try dir.deleteTree(name);
        try dir.writeFile(.{ .sub_path = "resume.db", .data = self.db });
        try self.other.write(dir, "old");
        try self.content.write(dir, "old");
    }
};

/// Do the operation, die at `moment`, start again, and check the result.
/// Returns whether the operation was over before the kill.
fn killDuring(victims: *const Victims, moment: Moment) !bool {
    const world = victims.world;
    const operation = victims.operation;
    const content = victims.content;
    const other = victims.other;
    errdefer printReport("{t} with a kill at {any}\n", .{ operation, moment });
    try victims.reset();

    var daemon: *Daemon = undefined;
    crash_vfs.arm(std.math.maxInt(u32));
    daemon = try Daemon.start(world);
    try daemon.settle();
    if (moment == .write) crash_vfs.arm(moment.write);
    switch (operation) {
        .add => _ = try daemon.sm.addTorrent(content.metainfo, world.path("old"), .{ .category = "films", .tags = "a", .dl_limit = 9 }),
        .move => try daemon.sm.setLocation(&content.hex, world.path("new")),
        .remove => try daemon.sm.removeTorrent(&content.hex),
        .remove_with_files => try daemon.sm.removeTorrentEx(&content.hex, true),
    }
    var over = false;
    var passes: u32 = 0;
    while (!over) : (passes += 1) {
        if (moment == .pass and moment.pass == passes) break;
        if (crash_vfs.crashed() or passes == 5000) break;
        try daemon.pass();
        if (moment == .pass) daemon.sm.store_writer.?.flush();
        over = daemon.isIdle();
    }
    if (moment == .write and over) {
        while (!crash_vfs.crashed() and !daemon.sm.store_writer.?.isIdle()) std.Thread.yield() catch {};
        over = !crash_vfs.crashed();
    }
    daemon.kill();

    daemon = try Daemon.start(world);
    defer daemon.stop();
    try daemon.settle();
    try testing.expectEqual(.seeding, (try daemon.sm.getStats(&other.hex)).state);
    try testing.expectEqual(files_per_torrent, try other.countFiles(world.tmp.dir, "old"));
    const old_files = try content.countFiles(world.tmp.dir, "old");
    const new_files = try content.countFiles(world.tmp.dir, "new");
    const stats: ?varuna.daemon.torrent_session.Stats = daemon.sm.getStats(&content.hex) catch null;
    switch (operation) {
        .add => {
            try testing.expectEqual(files_per_torrent, old_files);
            if (over) try testing.expect(stats != null);
            if (stats) |s| {
                try testing.expectEqualStrings("films", s.category);
                try testing.expectEqualStrings("a", s.tags);
                try testing.expectEqual(9, s.dl_limit);
                // Its files were there, and a check found them.
                try testing.expectEqual(.seeding, s.state);
            }
        },
        .move => {
            const s = stats orelse return error.TorrentLost;
            try testing.expectEqual(.seeding, s.state);
            try testing.expect(!daemon.checks_seen);
            const at_new = std.mem.eql(u8, s.save_path, world.path("new"));
            try testing.expectEqual(files_per_torrent, if (at_new) new_files else old_files);
            try testing.expectEqual(files_per_torrent, old_files + new_files);
            if (over) try testing.expect(at_new);
        },
        .remove => {
            try testing.expectEqual(files_per_torrent, old_files);
            if (stats) |s| try testing.expectEqual(.seeding, s.state);
            if (over) try testing.expect(stats == null);
        },
        .remove_with_files => {
            if (over) try testing.expect(stats == null);
            // Either all of it is gone, or none of it.
            if (stats) |s| {
                try testing.expectEqual(.seeding, s.state);
                try testing.expectEqual(files_per_torrent, old_files);
            } else try testing.expect(!world.exists("old/victim"));
        },
    }
    return over;
}

fn killEverywhere(operation: Operation, passes_min: u32) !void {
    var world = try World.init();
    defer world.deinit();
    const victims = try Victims.init(&world, operation);
    var write: u32 = 0;
    while (!try killDuring(&victims, .{ .write = write })) write += 1;
    try testing.expect(write >= 2);
    var pass: u32 = 0;
    while (!try killDuring(&victims, .{ .pass = pass })) pass += 1;
    try testing.expect(pass >= passes_min);
    // The kills must come at different moments, but not at thousands.
    try testing.expect(write + pass < 500);
}

test "a kill during an add leaves the torrent there completely or not at all" {
    try killEverywhere(.add, 1);
}

test "a kill during a move leaves the torrent with its files" {
    try killEverywhere(.move, files_per_torrent);
}

test "a removed torrent does not come back after a kill" {
    try killEverywhere(.remove, 0);
}

test "a kill during a removal deletes all files or none" {
    try killEverywhere(.remove_with_files, files_per_torrent);
}

test "a kill while a magnet link becomes a torrent leaves one or the other" {
    var world = try World.init();
    defer world.deinit();
    const arena = world.arena.allocator();
    const content = try Content.init(arena, "real");
    var peers = [_]fake_swarm.Peer{try content.servePeer()};
    defer peers[0].server.deinit();
    const uri = try std.fmt.allocPrint(arena, "magnet:?xt=urn:btih:{s}", .{content.hex});
    var daemon = try Daemon.start(&world);
    _ = try daemon.sm.addMagnet(uri, world.path("data"), .{ .category = "films" });
    try daemon.settle();
    daemon.stop();
    const db = try world.tmp.dir.readFileAlloc(arena, "resume.db", 16 << 20);

    var links: u32 = 0;
    var torrents: u32 = 0;
    var write: u32 = 0;
    var over = false;
    while (!over) : (write += 1) {
        errdefer printReport("with a kill at write {d}\n", .{write});
        for ([_][]const u8{ "data", "resume.db-wal", "resume.db-shm" }) |name| try world.tmp.dir.deleteTree(name);
        try world.tmp.dir.writeFile(.{ .sub_path = "resume.db", .data = db });
        crash_vfs.arm(std.math.maxInt(u32));
        daemon = try Daemon.start(&world);
        daemon.peers = &peers;
        try daemon.settle();
        try testing.expectEqual(.metadata_fetching, (try daemon.sm.getStats(&content.hex)).state);
        crash_vfs.arm(write);
        try daemon.introduce(content, &peers[0]);
        for (0..5_000) |_| {
            if (crash_vfs.crashed() or daemon.isIdle()) break;
            try daemon.pass();
        } else return error.DaemonNeverIdle;
        while (!crash_vfs.crashed() and !daemon.sm.store_writer.?.isIdle()) std.Thread.yield() catch {};
        over = !crash_vfs.crashed();
        daemon.kill();

        const saved = try world.saved(content.info_hash);
        switch (saved.source) {
            .magnet => |link| {
                links += 1;
                try testing.expectEqualStrings(uri, link);
                try testing.expectEqualStrings(&content.hex, saved.name);
            },
            .metainfo => {
                torrents += 1;
                try testing.expectEqualStrings("real", saved.name);
            },
        }
        // Either way it goes on from there.
        daemon = try Daemon.start(&world);
        defer daemon.stop();
        daemon.peers = &peers;
        try daemon.settle();
        if (saved.source == .magnet) {
            try daemon.introduce(content, &peers[0]);
            try daemon.settle();
        }
        const stats = try daemon.sm.getStats(&content.hex);
        try testing.expectEqual(.downloading, stats.state);
        try testing.expectEqualStrings("real", stats.name);
        try testing.expectEqualStrings("films", stats.category);
        try testing.expectEqual(files_per_torrent, stats.num_files);
    }
    try testing.expect(links >= 2 and torrents >= 1);
}

test "files stay where they are until the database knows about their move" {
    var world = try World.init();
    defer world.deinit();
    const content = try Content.init(world.arena.allocator(), "slow");
    const daemon = try Daemon.start(&world);
    defer daemon.stop();
    try daemon.addSeed(&world, content, "old", .{});

    // Someone else holds the database.
    var other: ?*sqlite.Db = null;
    try testing.expectEqual(sqlite.SQLITE_OK, sqlite.sqlite3_open_v2(world.db_path, &other, sqlite.SQLITE_OPEN_READWRITE, null));
    defer _ = sqlite.sqlite3_close(other.?);
    try sqlite.exec(other.?, "BEGIN IMMEDIATE");
    try daemon.sm.setLocation(&content.hex, world.path("new"));
    for (0..50) |_| try daemon.pass();
    try testing.expectEqual(files_per_torrent, try content.countFiles(world.tmp.dir, "old"));

    try sqlite.exec(other.?, "COMMIT");
    try daemon.settle();
    try testing.expectEqual(files_per_torrent, try content.countFiles(world.tmp.dir, "new"));
}

test "a move whose disk went missing waits for the disk" {
    var world = try World.init();
    defer world.deinit();
    const content = try Content.init(world.arena.allocator(), "torn");
    // One file had moved when the daemon died, and now that disk is missing.
    try content.write(world.tmp.dir, "old");
    try world.tmp.dir.deleteFile("old/torn/0");
    // What is left of the disk is the directory where it belongs.
    try world.tmp.dir.makeDir("new");
    try world.apply(&.{ .{ .add = .{ .torrent = .{
        .info_hash = content.info_hash,
        .source = .{ .metainfo = content.metainfo },
        .name = "torn",
        .save_path = world.path("old"),
        .move_target = world.path("new"),
        .added_on = 1,
        .run_state = .running,
        .files_created = true,
    } } }, .{ .pieces_added = .{ .info_hash = content.info_hash, .pieces = &.{ 0, 1, 2, 3, 4, 5 } } } });

    var daemon = try Daemon.start(&world);
    try daemon.settle();
    const stats = try daemon.sm.getStats(&content.hex);
    try testing.expectEqual(.@"error", stats.state);
    try testing.expectEqualStrings(world.path("old"), stats.save_path);
    try testing.expectEqual(files_per_torrent - 1, try content.countFiles(world.tmp.dir, "old"));
    try testing.expect(!world.exists("new/torn"));
    daemon.stop();

    var buf: [256]u8 = undefined;
    const sub_path = try std.fmt.bufPrint(&buf, "new/{s}/0", .{content.name});
    try world.tmp.dir.makeDir("new/torn");
    try world.tmp.dir.writeFile(.{ .sub_path = sub_path, .data = content.data[0..file_size] });
    daemon = try Daemon.start(&world);
    defer daemon.stop();
    try daemon.settle();
    try testing.expectEqual(.seeding, (try daemon.sm.getStats(&content.hex)).state);
    try testing.expectEqual(files_per_torrent, try content.countFiles(world.tmp.dir, "new"));
}

// ── Torrents that varuna knew before ──────────────────────

/// A database as a varuna without the `torrents` table left it, for a torrent
/// that was complete.
fn makeOldDatabase(world: *World, content: *const Content) !void {
    try world.sql(try std.fmt.allocPrintSentinel(world.arena.allocator(),
        \\PRAGMA journal_mode=wal;
        \\CREATE TABLE pieces (info_hash BLOB NOT NULL, piece_index INTEGER NOT NULL,
        \\  completed_at INTEGER NOT NULL DEFAULT (strftime('%s','now')), PRIMARY KEY (info_hash, piece_index));
        \\CREATE TABLE categories (name TEXT PRIMARY KEY, save_path TEXT NOT NULL DEFAULT '');
        \\CREATE TABLE torrent_categories (info_hash BLOB NOT NULL, category TEXT NOT NULL, PRIMARY KEY (info_hash));
        \\CREATE TABLE torrent_tags (info_hash BLOB NOT NULL, tag TEXT NOT NULL, PRIMARY KEY (info_hash, tag));
        \\CREATE TABLE global_tags (name TEXT PRIMARY KEY);
        \\CREATE TABLE rate_limits (info_hash BLOB NOT NULL PRIMARY KEY, dl_limit INTEGER NOT NULL DEFAULT 0,
        \\  ul_limit INTEGER NOT NULL DEFAULT 0);
        \\CREATE TABLE share_limits (info_hash BLOB NOT NULL PRIMARY KEY, ratio_limit REAL NOT NULL DEFAULT -2.0,
        \\  seeding_time_limit INTEGER NOT NULL DEFAULT -2, completion_on INTEGER NOT NULL DEFAULT 0);
        \\CREATE TABLE tracker_overrides (info_hash BLOB NOT NULL, url TEXT NOT NULL, tier INTEGER NOT NULL DEFAULT 0,
        \\  action TEXT NOT NULL DEFAULT 'add', orig_url TEXT, PRIMARY KEY (info_hash, url));
        \\CREATE TABLE banned_ips (address TEXT NOT NULL PRIMARY KEY, source INTEGER NOT NULL DEFAULT 0, reason TEXT,
        \\  created_at INTEGER NOT NULL DEFAULT (strftime('%s','now')));
        \\CREATE TABLE banned_ranges (id INTEGER PRIMARY KEY AUTOINCREMENT, start_addr TEXT NOT NULL,
        \\  end_addr TEXT NOT NULL, source INTEGER NOT NULL DEFAULT 0,
        \\  created_at INTEGER NOT NULL DEFAULT (strftime('%s','now')));
        \\WITH RECURSIVE p(i) AS (SELECT 0 UNION ALL SELECT i + 1 FROM p WHERE i < {[last]d})
        \\  INSERT INTO pieces (info_hash, piece_index) SELECT x'{[hash]s}', i FROM p;
        \\INSERT INTO categories VALUES ('films', '/films'), ('unused', '');
        \\INSERT INTO torrent_categories VALUES (x'{[hash]s}', 'films');
        \\INSERT INTO global_tags VALUES ('a'), ('unused');
        \\INSERT INTO torrent_tags VALUES (x'{[hash]s}', 'a');
        \\INSERT INTO rate_limits VALUES (x'{[hash]s}', 1000, 2000);
        \\INSERT INTO share_limits VALUES (x'{[hash]s}', 1.5, 90, 1234);
        \\INSERT INTO tracker_overrides (info_hash, url) VALUES (x'{[hash]s}', 'http://127.0.0.1:1/added');
        \\INSERT INTO banned_ips (address, reason) VALUES ('192.0.2.1', 'why');
        \\INSERT INTO banned_ranges (start_addr, end_addr) VALUES ('198.51.100.0', '198.51.100.255');
    , .{ .last = piece_count - 1, .hash = content.hex }, 0));
}

/// That the values from `makeOldDatabase` are in use.
fn expectOldValues(daemon: *Daemon, content: *const Content) !void {
    const stats = try daemon.sm.getStats(&content.hex);
    try testing.expectEqualStrings("films", stats.category);
    try testing.expectEqualStrings("a", stats.tags);
    try testing.expectEqual(1000, stats.dl_limit);
    try testing.expectEqual(2000, stats.ul_limit);
    try testing.expectEqual(1.5, stats.ratio_limit);
    try testing.expectEqual(90, stats.seeding_time_limit);
    try testing.expectEqual(-2, stats.inactive_seeding_time_limit);
    try testing.expectEqual(varuna.share_limit_action.ShareLimitAction.default, stats.share_limit_action);
    try testing.expectEqual(1234, stats.completion_on);
    try testing.expectEqualStrings("http://127.0.0.1:1/added", stats.trackers[0]);
    try testing.expectEqualStrings("/films", daemon.sm.category_store.get("films").?.save_path);
    try testing.expect(daemon.sm.category_store.get("unused") != null);
    try testing.expect(daemon.sm.tag_store.contains("unused"));
    for ([_][]const u8{ "192.0.2.1", "198.51.100.7" }) |address| {
        try testing.expect(daemon.sm.ban_list.?.isBanned(try net.Address.parseIp4(address, 1)));
    }
}

test "a peer that sent bad data stays banned" {
    var world = try World.init();
    defer world.deinit();
    const bad = [_]net.Address{ try .parseIp4("192.0.2.1", 6881), try .parseIp6("2001:db8::1", 6881) };
    const forgiven = try net.Address.parseIp4("192.0.2.2", 6881);
    const at_the_end = try net.Address.parseIp4("192.0.2.3", 6881);
    {
        const daemon = try Daemon.start(&world);
        varuna.io.peer_policy.smartBanCorruptPeers(&daemon.el, &bad);
        varuna.io.peer_policy.smartBanCorruptPeers(&daemon.el, &.{forgiven});
        // The user lifts this ban before it is saved.
        try testing.expect(daemon.sm.ban_list.?.unbanIp(forgiven));
        try daemon.pass();
        try testing.expectEqual(0, daemon.el.unsaved_bans.items.len);
        varuna.io.peer_policy.smartBanCorruptPeers(&daemon.el, &.{at_the_end});
        daemon.sm.saveProgress();
        daemon.sm.store_writer.?.flush();
        daemon.kill();
    }
    const daemon = try Daemon.start(&world);
    defer daemon.stop();
    const bans = daemon.sm.ban_list.?;
    for (bad ++ .{at_the_end}) |address| try testing.expect(bans.isBanned(address));
    try testing.expect(!bans.isBanned(forgiven));
}

test "everything that an old database knows about a torrent holds when it is added again" {
    var world = try World.init();
    defer world.deinit();
    const content = try Content.init(world.arena.allocator(), "old");
    try makeOldDatabase(&world, content);
    try content.write(world.tmp.dir, "data");
    for (0..3) |run| {
        const daemon = try Daemon.start(&world);
        defer daemon.stop();
        if (run == 0) _ = try daemon.sm.addTorrent(content.metainfo, world.path("data"), .{});
        try daemon.settle();
        try expectOldValues(daemon, content);
        try testing.expectEqual(.seeding, (try daemon.sm.getStats(&content.hex)).state);
        // The files are read once, and never again.
        try testing.expectEqual(run == 0, daemon.checks_seen);
    }
}

test "a setting that is cleared while a new torrent starts stays cleared" {
    var world = try World.init();
    defer world.deinit();
    const content = try Content.init(world.arena.allocator(), "cleared");
    try makeOldDatabase(&world, content);
    try content.write(world.tmp.dir, "data");
    for (0..2) |run| {
        const daemon = try Daemon.start(&world);
        defer daemon.stop();
        if (run == 0) {
            const session = try daemon.sm.addTorrent(content.metainfo, world.path("data"), .{});
            // The worker has read the old values now, and the main loop has not.
            while (!session.start_job.isDone()) std.Thread.yield() catch {};
            try daemon.sm.setTorrentCategory(&content.hex, "");
            try daemon.sm.removeTorrentTags(&content.hex, "a");
            try daemon.sm.setTorrentDlLimit(&content.hex, 0);
            try daemon.sm.setShareLimits(&content.hex, -2, -2, -2, .default);
        }
        try daemon.settle();
        const stats = try daemon.sm.getStats(&content.hex);
        try testing.expectEqualStrings("", stats.category);
        try testing.expectEqualStrings("", stats.tags);
        try testing.expectEqual(0, stats.dl_limit);
        try testing.expectEqual(-2, stats.ratio_limit);
        try testing.expectEqual(-2, stats.seeding_time_limit);
        // These were not touched.
        try testing.expectEqual(2000, stats.ul_limit);
        try testing.expectEqualStrings("http://127.0.0.1:1/added", stats.trackers[0]);
    }
}

test "a change of a torrent that is not restored yet waits for it" {
    var world = try World.init();
    defer world.deinit();
    const arena = world.arena.allocator();
    const kept = try Content.init(arena, "kept");
    const removed = try Content.init(arena, "gone");
    var daemon = try Daemon.start(&world);
    for ([_]*Content{ kept, removed }) |content| try daemon.addSeed(&world, content, "data", .{});
    daemon.stop();

    daemon = try Daemon.start(&world);
    defer daemon.stop();
    var handler: varuna.rpc.handlers.ApiHandler = .{
        .session_manager = &daemon.sm,
        .sync_state = .{ .allocator = testing.allocator },
        .peer_sync_state = .{ .allocator = testing.allocator },
    };
    var random = varuna.runtime.Random.simRandom(1);
    const sid = handler.session_store.createSession(&random);
    const calls = [_][2][]const u8{
        .{ "delete", try std.fmt.allocPrint(arena, "hashes={s}&deleteFiles=false", .{removed.hex}) },
        .{ "stop", "hashes=all" },
    };
    for ([_]bool{ true, false }) |again| {
        for (calls) |call| {
            const response = handler.handle(arena, .{
                .method = "POST",
                .path = try std.fmt.allocPrint(arena, "/api/v2/torrents/{s}", .{call[0]}),
                .body = call[1],
                .cookie_sid = &sid,
            });
            try testing.expectEqual(again, response.again);
            try testing.expectEqual(200, response.status);
        }
        try daemon.settle();
    }
    try testing.expectEqual(.paused, (try daemon.sm.getStats(&kept.hex)).state);
    try testing.expectError(error.TorrentNotFound, daemon.sm.getStats(&removed.hex));
}

const Return = enum { torrent, stopped_torrent, magnet };

/// Add a torrent whose files are gone, but whose pieces an old database has,
/// die at `write`, and start twice more. Returns whether the kill came too late.
fn addWithoutFiles(world: *World, content: *const Content, how: Return, write: u32) !bool {
    for ([_][]const u8{ "data", "resume.db", "resume.db-wal", "resume.db-shm" }) |name| try world.tmp.dir.deleteTree(name);
    try makeOldDatabase(world, content);
    var peers = [_]fake_swarm.Peer{try content.servePeer()};
    defer peers[0].server.deinit();

    crash_vfs.arm(std.math.maxInt(u32));
    var daemon = try Daemon.start(world);
    daemon.peers = &peers;
    crash_vfs.arm(write);
    const place = world.path("data");
    switch (how) {
        .torrent, .stopped_torrent => _ = try daemon.sm.addTorrent(content.metainfo, place, .{ .stopped = how == .stopped_torrent }),
        .magnet => {
            const uri = try std.fmt.allocPrint(world.arena.allocator(), "magnet:?xt=urn:btih:{s}", .{content.hex});
            _ = try daemon.sm.addMagnet(uri, place, .{});
            try daemon.introduce(content, &peers[0]);
        },
    }
    for (0..5_000) |_| {
        if (crash_vfs.crashed() or daemon.isIdle()) break;
        try daemon.pass();
    } else return error.DaemonNeverIdle;
    while (!crash_vfs.crashed() and !daemon.sm.store_writer.?.isIdle()) std.Thread.yield() catch {};
    const over = !crash_vfs.crashed();
    if (over) try testing.expectEqual(0, (try daemon.sm.getStats(&content.hex)).pieces_have);
    daemon.kill();

    for (0..2) |_| {
        daemon = try Daemon.start(world);
        defer daemon.stop();
        try daemon.settle();
        const stats = daemon.sm.getStats(&content.hex) catch |err| {
            try testing.expect(err == error.TorrentNotFound and !over);
            return false;
        };
        if (how == .stopped_torrent) {
            try daemon.sm.resumeTorrent(&content.hex);
            try daemon.settle();
        }
        if (!stats.has_metadata) {
            try testing.expect(!over);
            return false;
        }
        const now = try daemon.sm.getStats(&content.hex);
        try testing.expectEqual(State.downloading, now.state);
        try testing.expectEqual(0, now.pieces_have);
    }
    return over;
}

test "old pieces do not count for a torrent whose files are gone" {
    var world = try World.init();
    defer world.deinit();
    const content = try Content.init(world.arena.allocator(), "gone");
    for (std.enums.values(Return)) |how| {
        var write: u32 = 0;
        while (true) : (write += 1) {
            errdefer printReport("{t} with a kill at write {d}\n", .{ how, write });
            if (try addWithoutFiles(&world, content, how, write)) break;
        }
        try testing.expect(write >= 2);
    }
}

// ── Moves that do not end well ────────────────────────────

test "the next start does not repeat a move that was given up" {
    var world = try World.init();
    defer world.deinit();
    const content = try Content.init(world.arena.allocator(), "stay");
    const hash = &content.hex;
    const daemon = try Daemon.start(&world);
    defer daemon.stop();
    try daemon.addSeed(&world, content, "old", .{});
    try world.tmp.dir.writeFile(.{ .sub_path = "file", .data = "" });
    const old = world.path("old");
    const new = world.path("new");

    const End = enum { failed, cancelled, forgotten, resumed, picked };
    for (std.enums.values(End)) |end| {
        errdefer printReport("{t}\n", .{end});
        switch (end) {
            .failed, .cancelled, .forgotten => {
                const id = try daemon.sm.startMoveJob(hash, if (end == .failed) world.path("file/x") else new);
                if (end == .cancelled) try daemon.sm.cancelMoveJob(id);
                try daemon.settle();
                const state = (try daemon.sm.getMoveJobProgress(id)).state;
                switch (end) {
                    .failed => try testing.expectEqual(.failed, state),
                    .cancelled => try testing.expectEqual(.canceled, state),
                    else => {
                        try testing.expectEqual(.succeeded, state);
                        try testing.expectEqualStrings(new, (try world.saved(content.info_hash)).move_target);
                    },
                }
                if (end != .forgotten) {
                    try testing.expectEqualStrings("", (try world.saved(content.info_hash)).move_target);
                }
                try daemon.sm.forgetMoveJob(id);
                try content.write(world.tmp.dir, "old");
            },
            .resumed, .picked => {
                // The disk is missing, and comes back at the old place.
                try world.tmp.dir.deleteTree("old");
                try world.tmp.dir.deleteTree("new");
                try daemon.sm.setLocation(hash, new);
                try daemon.settle();
                try testing.expectEqual(State.@"error", (try daemon.sm.getStats(hash)).state);
                try testing.expectEqualStrings(new, (try world.saved(content.info_hash)).move_target);
                try content.write(world.tmp.dir, "old");
                if (end == .picked) try daemon.sm.setLocation(hash, old);
            },
        }
        if (end != .picked) try daemon.sm.resumeTorrent(hash);
        try daemon.settle();
        const saved = try world.saved(content.info_hash);
        try testing.expectEqualStrings("", saved.move_target);
        // A resume does what the user asked for before the disk went missing.
        try testing.expectEqualStrings(if (end == .resumed) new else old, saved.save_path);
        if (end != .picked) try testing.expectEqual(State.seeding, (try daemon.sm.getStats(hash)).state);
        if (end == .resumed) {
            try daemon.sm.setLocation(hash, old);
            try daemon.settle();
        }
    }
}

test "move collision before relocation leaves every source file in place" {
    var world = try World.init();
    defer world.deinit();
    const content = try Content.init(world.arena.allocator(), "blocked");
    const daemon = try Daemon.start(&world);
    defer daemon.stop();
    try daemon.addSeed(&world, content, "old", .{});
    try world.tmp.dir.makePath("new/blocked");
    try world.tmp.dir.writeFile(.{ .sub_path = "new/blocked/1", .data = "unrelated" });

    try daemon.sm.setLocation(&content.hex, world.path("new"));
    try daemon.settle();
    const stats = try daemon.sm.getStats(&content.hex);
    try testing.expectEqual(State.@"error", stats.state);
    try testing.expectEqualStrings(world.path("old"), stats.save_path);
    try testing.expect(std.mem.indexOf(u8, stats.error_msg.?, "destination already exists") != null);
    try testing.expectEqual(files_per_torrent, try content.countFiles(world.tmp.dir, "old"));
    try testing.expect(!world.exists("new/blocked/0"));
    const blocked = try world.tmp.dir.openFile("new/blocked/1", .{});
    defer blocked.close();
    var buf: [32]u8 = undefined;
    try testing.expectEqualStrings("unrelated", buf[0..try blocked.readAll(&buf)]);
    const saved = try world.saved(content.info_hash);
    try testing.expectEqualStrings("", saved.move_target);
    try testing.expectEqualStrings(stats.error_msg.?, saved.error_message);
}

test "a move that stops halfway can be finished or undone" {
    var world = try World.init();
    defer world.deinit();
    const old = world.path("old");
    const new = world.path("new");
    const Repair = enum { resumed, forced, restarted, moved_again, moved_back, rechecked, rechecked_while_stopped };
    for (std.enums.values(Repair)) |repair| for ([_]bool{ false, true }) |cancelled| {
        errdefer printReport("{t}, cancelled: {}\n", .{ repair, cancelled });
        const content = try Content.init(world.arena.allocator(), try std.fmt.allocPrint(world.arena.allocator(), "{t}{}", .{ repair, cancelled }));
        const hash = &content.hex;
        var daemon = try Daemon.start(&world);
        defer daemon.stop();
        try daemon.addSeed(&world, content, "old", .{});

        // A folder takes the place of the second file after the job's preflight.
        const blocker = try std.fmt.allocPrint(world.arena.allocator(), "new/{s}/1", .{content.name});
        if (cancelled) {
            const id = try daemon.sm.startMoveJob(hash, new);
            while ((try daemon.sm.getMoveJobProgress(id)).files_done == 0) try daemon.pass();
            try daemon.sm.cancelMoveJob(id);
            try daemon.settle();
            try testing.expectEqual(.canceled, (try daemon.sm.getMoveJobProgress(id)).state);
            try testing.expectEqual(State.paused, (try daemon.sm.getStats(hash)).state);
            if (repair == .resumed) try daemon.sm.forgetMoveJob(id);
        } else {
            try daemon.sm.setLocation(hash, new);
            const id = daemon.sm.torrent_move_jobs.get(content.hex).?;
            while ((try daemon.sm.getMoveJobProgress(id)).files_done == 0) try daemon.pass();
            try world.tmp.dir.makePath(blocker);
            try daemon.settle();
            try testing.expectEqual(State.@"error", (try daemon.sm.getStats(hash)).state);
            // As long as the reason is there, nothing changes.
            try daemon.sm.resumeTorrent(hash);
            try daemon.settle();
            try testing.expectEqual(State.@"error", (try daemon.sm.getStats(hash)).state);
        }
        try testing.expectEqual(1, try content.countFiles(world.tmp.dir, "new"));
        try testing.expectEqual(files_per_torrent - 1, try content.countFiles(world.tmp.dir, "old"));
        try testing.expectError(error.MoveUnfinished, daemon.sm.setLocation(hash, world.path("third")));

        if (repair != .moved_back) world.tmp.dir.deleteTree(blocker) catch {};
        daemon.checks_seen = false;
        switch (repair) {
            .resumed => try daemon.sm.resumeTorrent(hash),
            .forced => try daemon.sm.setForceStart(hash, true),
            .restarted => {
                daemon.stop();
                daemon = try Daemon.start(&world);
                try daemon.settle();
                if (!cancelled) try daemon.sm.resumeTorrent(hash);
            },
            .moved_again => try daemon.sm.setLocation(hash, new),
            .moved_back => try daemon.sm.setLocation(hash, old),
            .rechecked => try daemon.sm.forceRecheck(hash),
            .rechecked_while_stopped => {
                try daemon.sm.pauseTorrent(hash);
                try daemon.sm.forceRecheck(hash);
            },
        }
        try daemon.settle();
        const stats = try daemon.sm.getStats(hash);
        try testing.expectEqual(if (repair == .rechecked_while_stopped) State.paused else State.seeding, stats.state);
        try testing.expectEqual(1, stats.progress);
        try testing.expectEqualStrings(if (repair == .moved_back) old else new, stats.save_path);
        try testing.expectEqual(files_per_torrent, try content.countFiles(world.tmp.dir, if (repair == .moved_back) "old" else "new"));
        const rechecked = repair == .rechecked or repair == .rechecked_while_stopped;
        try testing.expectEqual(rechecked, daemon.checks_seen);
        const saved = try world.saved(content.info_hash);
        try testing.expectEqualStrings("", saved.move_target);
        try testing.expectEqualStrings("", saved.error_message);
        try daemon.sm.removeTorrent(hash);
        try daemon.settle();
    };
}

test "a recheck starts over if files stay missing after a move" {
    var world = try World.init();
    defer world.deinit();
    const content = try Content.init(world.arena.allocator(), "gone");
    const daemon = try Daemon.start(&world);
    defer daemon.stop();
    try daemon.addSeed(&world, content, "old", .{});
    try world.tmp.dir.deleteTree("old/gone");
    try daemon.sm.setLocation(&content.hex, world.path("new"));
    try daemon.settle();
    try testing.expectEqual(State.@"error", (try daemon.sm.getStats(&content.hex)).state);

    try daemon.sm.forceRecheck(&content.hex);
    try daemon.settle();
    const stats = try daemon.sm.getStats(&content.hex);
    try testing.expectEqual(State.downloading, stats.state);
    try testing.expectEqual(0, stats.progress);
    try testing.expectEqualStrings(world.path("old"), stats.save_path);
    try testing.expectEqualStrings("", (try world.saved(content.info_hash)).move_target);
}

test "a file that is skipped takes its space when it is wanted, and moves without its holes" {
    // The file system of a disk decides where the holes are.
    var world = try World.initIn(fs.tmpDir(.{}));
    defer world.deinit();
    const content = try Content.init(world.arena.allocator(), "part");
    const hash = &content.hex;
    var daemon = try Daemon.start(&world);
    try daemon.addSeed(&world, content, "old", .{});
    const sm = &daemon.sm;
    try sm.setFilePriority(hash, &.{1}, 0);
    try sm.pauseTorrent(hash);
    try daemon.settle();
    daemon.stop();

    daemon = try Daemon.start(&world);
    defer daemon.stop();
    try daemon.settle();
    try daemon.sm.resumeTorrent(hash);
    try daemon.settle();
    const session = try daemon.get(content);
    try testing.expectEqual(.sparse, session.file_space[1].state);

    // Of the skipped file, only the pieces that are there have to move.
    const id = try daemon.sm.startMoveJob(hash, world.path("new"));
    const files = daemon.sm.move_jobs.get(id).?.files;
    try testing.expectEqual(null, files[0].ranges);
    try testing.expectEqual(1, files[1].ranges.?.len);
    try testing.expectEqual(file_size, files[1].ranges.?[0].end);
    try daemon.settle();
    try testing.expectEqual(.succeeded, (try daemon.sm.getMoveJobProgress(id)).state);
    try daemon.sm.commitMoveJob(id);
    try daemon.sm.forgetMoveJob(id);
    try daemon.settle();
    try testing.expectEqual(files_per_torrent, try content.countFiles(world.tmp.dir, "new"));

    if (session.state == .paused) try daemon.sm.resumeTorrent(hash);
    try daemon.settle();
    try testing.expectEqual(.sparse, session.file_space[1].state);
    try daemon.sm.setFilePriority(hash, &.{1}, 1);
    const begun = nowMs();
    while (session.file_space[1].state != .allocated and nowMs() - begun < Daemon.patience_ms) try daemon.pass();
    try testing.expectEqual(.allocated, session.file_space[1].state);
    try testing.expectEqual(files_per_torrent, try content.countFiles(world.tmp.dir, "new"));
}

// ── Deletions ─────────────────────────────────────────────

test "files are deleted although the full disk cannot take the removal" {
    for ([_]bool{ false, true }) |killed| try removeOnFullDisk(killed);
}

fn removeOnFullDisk(killed: bool) !void {
    var world = try World.init();
    defer world.deinit();
    const content = try Content.init(world.arena.allocator(), "big");
    var daemon = try Daemon.start(&world);
    try daemon.addSeed(&world, content, "data", .{});
    try world.tmp.dir.writeFile(.{ .sub_path = "data/unrelated", .data = "" });
    crash_vfs.setFull(true);
    errdefer crash_vfs.setFull(false);
    try daemon.sm.removeTorrentEx(&content.hex, true);
    for (0..5_000) |_| {
        if (!world.exists("data/big")) break;
        try daemon.pass();
    } else return error.FilesStay;
    if (killed) {
        // The torrent comes back, says so, and can be removed.
        daemon.kill();
        daemon = try Daemon.start(&world);
        try daemon.settle();
        try testing.expectEqual(State.@"error", (try daemon.sm.getStats(&content.hex)).state);
        try daemon.sm.removeTorrentEx(&content.hex, true);
        try daemon.settle();
    } else {
        crash_vfs.setFull(false);
        daemon.sm.store_writer.?.flush();
    }
    daemon.stop();

    daemon = try Daemon.start(&world);
    defer daemon.stop();
    try daemon.settle();
    try testing.expectEqual(0, daemon.sm.count());
    try testing.expectEqual(0, try world.countDeletions());
}

test "a deletion of the last run spares files that another torrent has now" {
    var world = try World.init();
    defer world.deinit();
    const arena = world.arena.allocator();
    const removed = try Content.init(arena, "same");
    const other = try Content.initVariant(arena, "same", "6:source1:x");
    const lone = try Content.init(arena, "lone");
    try removed.write(world.tmp.dir, "data");
    try lone.write(world.tmp.dir, "data");
    for ([_]*Content{ removed, lone, other }) |content| {
        try world.apply(&.{ .{ .add = .{ .torrent = .{
            .info_hash = content.info_hash,
            .source = .{ .metainfo = content.metainfo },
            .name = content.name,
            .save_path = world.path("data"),
            .added_on = 1,
            .run_state = .running,
            .files_created = true,
        } } }, .{ .pieces_added = .{ .info_hash = content.info_hash, .pieces = &.{ 0, 1, 2, 3, 4, 5 } } } });
        if (content != other) try world.apply(&.{.{ .remove = .{ .info_hash = content.info_hash, .delete_files = true } }});
    }
    try testing.expectEqual(2, try world.countDeletions());

    const daemon = try Daemon.start(&world);
    defer daemon.stop();
    try daemon.settle();
    try testing.expect(!world.exists("data/lone"));
    try testing.expectEqual(files_per_torrent, try other.countFiles(world.tmp.dir, "data"));
    try testing.expectEqual(State.seeding, (try daemon.sm.getStats(&other.hex)).state);
    try testing.expectEqual(0, try world.countDeletions());
}

test "a deletion of the last run waits while a torrent of that run is unusable" {
    var world = try World.init();
    defer world.deinit();
    const removed = try Content.init(world.arena.allocator(), "same");
    try removed.write(world.tmp.dir, "data");
    try world.apply(&.{ .{ .add = .{ .torrent = .{
        .info_hash = removed.info_hash,
        .source = .{ .metainfo = removed.metainfo },
        .name = removed.name,
        .save_path = world.path("data"),
        .added_on = 1,
        .run_state = .running,
        .files_created = true,
    } } }, .{ .remove = .{ .info_hash = removed.info_hash, .delete_files = true } } });

    const daemon = try Daemon.create(&world);
    defer daemon.stop();
    // As after a torrent that the manager had no memory to adopt or even to
    // list: nobody knows which files it has, by which names.
    daemon.sm.has_unusable_torrents = true;
    try daemon.sm.restoreTorrents();
    try daemon.settle();
    try testing.expectEqual(files_per_torrent, try removed.countFiles(world.tmp.dir, "data"));
    try testing.expectEqual(1, try world.countDeletions());
}

test "cross-seed deletion leaves shared file names in place even if the other torrent is stopped" {
    var world = try World.init();
    defer world.deinit();
    const arena = world.arena.allocator();
    const removed = try Content.init(arena, "shared");
    const other = try Content.initVariant(arena, "shared", "6:source1:x");
    const daemon = try Daemon.start(&world);
    defer daemon.stop();
    try daemon.addSeed(&world, removed, "data", .{});
    _ = try daemon.sm.addTorrent(other.metainfo, world.path("data/./"), .{ .stopped = true });
    try daemon.sm.removeTorrentEx(&removed.hex, true);
    try daemon.settle();
    try testing.expectEqual(State.paused, (try daemon.sm.getStats(&other.hex)).state);
    try testing.expectEqual(files_per_torrent, try other.countFiles(world.tmp.dir, "data"));
    try testing.expectEqual(0, try world.countDeletions());

    try daemon.sm.removeTorrentEx(&other.hex, true);
    try daemon.settle();
    try testing.expect(!world.exists("data/shared"));
}

test "cross-seed bulk deletion removes files after the last selected owner detaches" {
    var world = try World.init();
    defer world.deinit();
    const arena = world.arena.allocator();
    const first = try Content.init(arena, "shared");
    const second = try Content.initVariant(arena, "shared", "6:source1:x");
    const daemon = try Daemon.start(&world);
    defer daemon.stop();
    try daemon.addSeed(&world, first, "data", .{});
    _ = try daemon.sm.addTorrent(second.metainfo, world.path("data"), .{ .stopped = true });
    try daemon.sm.removeTorrents(&.{ first.hex, second.hex }, .{ .delete_files = true });
    try daemon.settle();
    try testing.expectEqual(0, daemon.sm.count());
    try testing.expect(!world.exists("data/shared"));
    try testing.expectEqual(0, try world.countDeletions());
}

test "cross-seed deletion only removes exclusive files, including after a kill" {
    for ([_]bool{ false, true }) |killed| {
        var world = try World.init();
        defer world.deinit();
        const arena = world.arena.allocator();
        const removed = try Content.init(arena, "shared");
        const other = try Content.initVariant(arena, "shared", "6:source1:x");
        const edited = try arena.dupe(u8, other.metainfo);
        const name_start = std.mem.indexOf(u8, edited, "4:pathl1:2") orelse unreachable;
        edited[name_start + "4:pathl1:".len] = '9';
        other.metainfo = edited;
        Sha1.hash(edited["d4:info".len .. edited.len - 1], &other.info_hash, .{});
        other.hex = std.fmt.bytesToHex(other.info_hash, .lower);

        var daemon = try Daemon.start(&world);
        defer daemon.stop();
        try daemon.addSeed(&world, removed, "data", .{});
        _ = try daemon.sm.addTorrent(other.metainfo, world.path("data"), .{ .stopped = true });
        try world.tmp.dir.writeFile(.{ .sub_path = "data/shared/9", .data = other.data[2 * file_size ..] });
        daemon.deletions_halted = killed;
        try daemon.sm.removeTorrentEx(&removed.hex, true);
        if (killed) {
            // Dropping the other torrent with keep-files must not enlarge
            // the outstanding file deletion on restart.
            try daemon.sm.removeTorrentEx(&other.hex, false);
            daemon.sm.store_writer.?.flush();
            try testing.expectEqual(1, try world.countDeletions());
            daemon.kill();
            daemon = try Daemon.start(&world);
        }
        try daemon.settle();
        try testing.expectEqual(2, try removed.countFiles(world.tmp.dir, "data"));
        try testing.expect(!world.exists("data/shared/2"));
        try testing.expect(world.exists("data/shared/9"));
        try testing.expectEqual(0, try world.countDeletions());
    }
}

test "cross-seed ownership rejects moves away from or into file names another torrent owns" {
    var world = try World.init();
    defer world.deinit();
    const arena = world.arena.allocator();
    const original = try Content.init(arena, "shared");
    const other = try Content.initVariant(arena, "shared", "6:source1:x");
    const daemon = try Daemon.start(&world);
    defer daemon.stop();
    try daemon.addSeed(&world, original, "data", .{});
    _ = try daemon.sm.addTorrent(other.metainfo, world.path("data"), .{ .stopped = true });
    try testing.expectError(error.SharedMoveSource, daemon.sm.setLocation(&original.hex, world.path("new")));
    try testing.expectEqual(State.seeding, (try daemon.sm.getStats(&original.hex)).state);
    try daemon.sm.removeTorrentEx(&other.hex, false);
    _ = try daemon.sm.addTorrent(other.metainfo, world.path("new"), .{ .stopped = true });
    try testing.expectError(error.SharedMoveDestination, daemon.sm.startMoveJob(&original.hex, world.path("new")));
    try testing.expectEqual(files_per_torrent, try original.countFiles(world.tmp.dir, "data"));
    try testing.expect(!world.exists("new/shared"));
}

test "cross-seed deletion treats different hard-link names as independent" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var world = try World.init();
    defer world.deinit();
    const arena = world.arena.allocator();
    const original = try Content.init(arena, "shared");
    const other = try Content.initVariant(arena, "shared", "6:source1:x");
    const daemon = try Daemon.start(&world);
    defer daemon.stop();
    try daemon.addSeed(&world, original, "data", .{});
    try world.tmp.dir.makePath("linked/shared");
    const linux = std.os.linux;
    for ([_][*:0]const u8{ "data/shared/0", "data/shared/1", "data/shared/2" }, [_][*:0]const u8{ "linked/shared/0", "linked/shared/1", "linked/shared/2" }) |source, dest| {
        const fd = world.tmp.dir.fd;
        try testing.expectEqual(0, linux.linkat(fd, source, fd, dest, 0));
    }
    _ = try daemon.sm.addTorrent(other.metainfo, world.path("linked"), .{ .stopped = true });
    try daemon.sm.removeTorrentEx(&original.hex, true);
    try daemon.settle();
    try testing.expect(!world.exists("data/shared"));
    try testing.expectEqual(files_per_torrent, try other.countFiles(world.tmp.dir, "linked"));
}

test "cross-seed ownership recognizes a symlinked parent on deletion and replay" {
    for ([_]bool{ false, true }) |replay| {
        var world = try World.init();
        defer world.deinit();
        const arena = world.arena.allocator();
        const original = try Content.init(arena, "shared");
        const other = try Content.initVariant(arena, "shared", "6:source1:x");
        try original.write(world.tmp.dir, "data");
        try world.tmp.dir.symLink("data", "alias", .{ .is_directory = true });
        if (replay) {
            const saved = [_]*Content{ other, original };
            const roots = [_][]const u8{ world.path("alias"), world.path("data") };
            for (saved, roots) |content, root| try world.apply(&.{.{ .add = .{ .torrent = .{
                .info_hash = content.info_hash,
                .source = .{ .metainfo = content.metainfo },
                .name = content.name,
                .save_path = root,
                .added_on = 1,
                .run_state = .stopped,
                .files_created = true,
            } } }});
            try world.apply(&.{.{ .remove = .{ .info_hash = original.info_hash, .delete_files = true } }});
        }
        const daemon = try Daemon.start(&world);
        defer daemon.stop();
        if (!replay) {
            _ = try daemon.sm.addTorrent(original.metainfo, world.path("data"), .{ .stopped = true });
            _ = try daemon.sm.addTorrent(other.metainfo, world.path("alias"), .{ .stopped = true });
            try daemon.sm.removeTorrentEx(&original.hex, true);
            try testing.expect(daemon.sm.hasActiveDeleteJobs());
        }
        try daemon.settle();
        try testing.expectEqual(files_per_torrent, try original.countFiles(world.tmp.dir, "data"));
        try testing.expectEqual(State.paused, (try daemon.sm.getStats(&other.hex)).state);
        try testing.expectError(error.TorrentNotFound, daemon.get(original));
        try testing.expectEqual(0, try world.countDeletions());
    }
}

test "cross-seed ownership refuses an accepted move if the source has a directory alias" {
    var world = try World.init();
    defer world.deinit();
    const arena = world.arena.allocator();
    const original = try Content.init(arena, "shared");
    const other = try Content.initVariant(arena, "shared", "6:source1:x");
    const daemon = try Daemon.start(&world);
    defer daemon.stop();
    try daemon.addSeed(&world, original, "data", .{});
    try world.tmp.dir.symLink("data", "alias", .{ .is_directory = true });
    _ = try daemon.sm.addTorrent(other.metainfo, world.path("alias"), .{ .stopped = true });
    const id = try daemon.sm.startMoveJob(&original.hex, world.path("dest"));
    try daemon.settle();
    const result = try daemon.sm.getMoveJobProgress(id);
    try testing.expectEqual(.failed, result.state);
    try testing.expectEqualStrings("SharedMoveSource", result.error_message.?);
    try testing.expectEqual(0, result.files_done);
    try testing.expectEqual(files_per_torrent, try original.countFiles(world.tmp.dir, "data"));
    try testing.expect(!world.exists("dest/shared"));
}

/// A torrent whose old version wrote padding files.
const Padded = struct {
    metainfo: []const u8,
    info_hash: [20]u8,
    hex: [40]u8,

    const folder = "data/t";
    const names = [_][]const u8{ "ok", "short", "data", "link", "shared" };
    const real = "d6:lengthi4e4:pathl4:realee";

    /// `files` are the entries of the file list that are not padding.
    fn init(arena: std.mem.Allocator, files: []const u8) !Padded {
        var info: std.Io.Writer.Allocating = .init(arena);
        const w = &info.writer;
        try w.print("d5:filesl{s}", .{files});
        for (names) |name| try w.print("d4:attr1:p6:lengthi6e4:pathl4:.pad{d}:{s}ee", .{ name.len, name });
        try w.print("e4:name1:t12:piece lengthi1024e6:pieces20:xxxxxxxxxxxxxxxxxxxxe", .{});
        var self: Padded = .{ .metainfo = try std.fmt.allocPrint(arena, "d4:info{s}e", .{info.written()}), .info_hash = undefined, .hex = undefined };
        Sha1.hash(info.written(), &self.info_hash, .{});
        self.hex = std.fmt.bytesToHex(self.info_hash, .lower);
        return self;
    }

    fn write(world: *World) !void {
        const dir = world.tmp.dir;
        try dir.makePath(folder ++ "/.pad");
        try dir.writeFile(.{ .sub_path = folder ++ "/real", .data = "real" });
        try dir.writeFile(.{ .sub_path = "zeros", .data = &@as([6]u8, @splat(0)) });
        for ([_]struct { []const u8, []const u8 }{
            .{ "ok", &@as([6]u8, @splat(0)) },
            .{ "short", &@as([5]u8, @splat(0)) },
            .{ "data", "\x00\x00\x00\x00\x00!" },
            .{ "shared", &@as([6]u8, @splat(0)) },
            // The torrent does not name this one.
            .{ "other", &@as([6]u8, @splat(0)) },
        }) |file| {
            const path = try std.fmt.allocPrint(world.arena.allocator(), folder ++ "/.pad/{s}", .{file[0]});
            try dir.writeFile(.{ .sub_path = path, .data = file[1] });
        }
        try dir.symLink("../../../zeros", folder ++ "/.pad/link", .{});
    }

    fn expectLeft(world: *World, expected: []const []const u8) !void {
        for (names ++ .{"other"}) |name| {
            const path = try std.fmt.allocPrint(world.arena.allocator(), folder ++ "/.pad/{s}", .{name});
            const is_expected = for (expected) |other| {
                if (std.mem.eql(u8, name, other)) break true;
            } else false;
            errdefer printReport("{s} should {s}\n", .{ name, if (is_expected) "stay" else "go" });
            try testing.expectEqual(is_expected, world.exists(path));
        }
        try testing.expect(world.exists("zeros"));
    }

    fn add(self: Padded, world: *World, change: ?store_mod.Change) !void {
        try world.apply(&.{.{ .add = .{ .torrent = .{
            .info_hash = self.info_hash,
            .source = .{ .metainfo = self.metainfo },
            .name = "t",
            .save_path = world.path("data"),
            .added_on = 1,
            .files_created = true,
        } } }});
        if (change) |c| try world.apply(&.{c});
    }
};

test "a removal with files deletes old padding files, if nothing can be lost" {
    var world = try World.init();
    defer world.deinit();
    const arena = world.arena.allocator();
    const removed = try Padded.init(arena, Padded.real);
    // For this one, `shared` is a file and not padding.
    const other = try Padded.init(arena, "d6:lengthi6e4:pathl4:.pad6:sharedee");
    const user_files = [_][]const u8{ "short", "data", "link", "other" };

    // In this run, and after a kill during the removal.
    for ([_]bool{ false, true }) |killed| {
        try Padded.write(&world);
        try other.add(&world, null);
        try removed.add(&world, if (killed) .{ .remove = .{ .info_hash = removed.info_hash, .delete_files = true } } else null);
        const daemon = try Daemon.start(&world);
        defer daemon.stop();
        try daemon.settle();
        if (!killed) {
            // A start deletes nothing.
            try Padded.expectLeft(&world, &(user_files ++ .{ "ok", "shared" }));
            try daemon.sm.removeTorrentEx(&removed.hex, true);
            try daemon.settle();
        }
        try Padded.expectLeft(&world, &(user_files ++ .{"shared"}));
        try testing.expectEqual(0, try world.countDeletions());
        for ([_][]const u8{ "short", "data", "other", "shared" }) |name| {
            const bytes = try world.tmp.dir.readFileAlloc(arena, try std.fmt.allocPrint(arena, "data/t/.pad/{s}", .{name}), 100);
            try testing.expect(bytes.len > 0);
        }
        try world.tmp.dir.deleteTree("data");
    }
}

test "possibly shared files and old padding stay if a torrent is not restored" {
    var world = try World.init();
    defer world.deinit();
    const arena = world.arena.allocator();
    const removed = try Padded.init(arena, Padded.real);
    const other = try Padded.init(arena, "d6:lengthi6e4:pathl4:.pad6:sharedee");
    try Padded.write(&world);
    try removed.add(&world, null);
    try other.add(&world, null);
    try world.sql(try std.fmt.allocPrintSentinel(arena, "UPDATE torrent_metainfo SET bytes = x'00' WHERE info_hash = x'{s}'", .{other.hex}, 0));
    const daemon = try Daemon.start(&world);
    defer daemon.stop();
    try daemon.settle();
    try daemon.sm.removeTorrentEx(&removed.hex, true);
    try daemon.settle();
    try testing.expect(world.exists("data/t/real"));
    try Padded.expectLeft(&world, &(Padded.names ++ .{"other"}));
}

test "the folder of a torrent is gone with its old padding files" {
    var world = try World.init();
    defer world.deinit();
    const removed = try Padded.init(world.arena.allocator(), Padded.real);
    try world.tmp.dir.makePath("data/t/.pad");
    try world.tmp.dir.writeFile(.{ .sub_path = "data/t/real", .data = "real" });
    try world.tmp.dir.writeFile(.{ .sub_path = "data/t/.pad/ok", .data = &@as([6]u8, @splat(0)) });
    try removed.add(&world, null);
    const daemon = try Daemon.start(&world);
    defer daemon.stop();
    try daemon.settle();
    try daemon.sm.removeTorrentEx(&removed.hex, true);
    try daemon.settle();
    try testing.expect(!world.exists("data/t") and world.exists("data"));
}

test "a deletion waits for the disk with the files" {
    var world = try World.init();
    defer world.deinit();
    const content = try Content.init(world.arena.allocator(), "late");
    try world.apply(&.{
        .{ .add = .{ .torrent = .{
            .info_hash = content.info_hash,
            .source = .{ .metainfo = content.metainfo },
            .name = "late",
            .save_path = world.path("disk"),
            .added_on = 1,
            .files_created = true,
        } } },
        .{ .remove = .{ .info_hash = content.info_hash, .delete_files = true } },
    });
    // The directory for the disk is there, the disk is not.
    try world.tmp.dir.makeDir("disk");
    for ([_]usize{ 1, 0 }) |left| {
        const daemon = try Daemon.start(&world);
        defer daemon.stop();
        try daemon.settle();
        try testing.expectEqual(left, try world.countDeletions());
        try content.write(world.tmp.dir, "disk");
        if (left == 0) break;
    }
}

test "categories and tags that cannot be read stop the start and stay on the torrents" {
    var world = try World.init();
    defer world.deinit();
    const content = try Content.init(world.arena.allocator(), "sorted");
    var daemon = try Daemon.start(&world);
    _ = try daemon.sm.addTorrent(content.metainfo, world.path("data"), .{ .stopped = true, .category = "films", .tags = "a" });
    daemon.stop();

    for ([_][3][:0]const u8{
        .{ "categories", "name, save_path, download_path_mode, download_path, ratio_limit, seeding_time_limit, inactive_seeding_time_limit, share_limit_action, share_limits_mode", "'x', abs(-9223372036854775807 - 1), 0, '', -2, -2, -2, 0, 0" },
        .{ "global_tags", "name", "abs(-9223372036854775807 - 1)" },
        .{ "banned_ips", "address, source, reason, created_at", "'x', 0, '', abs(-9223372036854775807 - 1)" },
        .{ "banned_ranges", "start_addr, end_addr, source, id, created_at", "'x', 'x', 0, 0, abs(-9223372036854775807 - 1)" },
    }) |damage| {
        errdefer printReport("{s}\n", .{damage[0]});
        const arena = world.arena.allocator();
        // Reading this view fails after its first row, as a bad sector would.
        // Without the triggers, SQLite would refuse the statements that write.
        try world.sql(try std.fmt.allocPrintSentinel(arena,
            \\ALTER TABLE {[0]s} RENAME TO kept;
            \\CREATE VIEW {[0]s} ({[1]s}) AS SELECT {[1]s} FROM kept UNION ALL SELECT {[2]s};
            \\CREATE TRIGGER damaged_insert INSTEAD OF INSERT ON {[0]s} BEGIN SELECT 1; END;
            \\CREATE TRIGGER damaged_delete INSTEAD OF DELETE ON {[0]s} BEGIN SELECT 1; END;
        , .{ damage[0], damage[1], damage[2] }, 0));
        try testing.expectError(error.SqliteRejected, Daemon.start(&world));
        try world.sql(try std.fmt.allocPrintSentinel(arena, "DROP VIEW {[0]s}; ALTER TABLE kept RENAME TO {[0]s};", .{damage[0]}, 0));
    }
    daemon = try Daemon.start(&world);
    defer daemon.stop();
    try daemon.settle();
    const stats = try daemon.sm.getStats(&content.hex);
    try testing.expectEqualStrings("films", stats.category);
    try testing.expectEqualStrings("a", stats.tags);
}

test "a link with only a v2 hash becomes a torrent that keeps this hash" {
    const piece = "hello";
    for ([_]varuna.torrent.metainfo.TorrentVersion{ .v2, .hybrid }) |version| {
        var world = try World.init();
        defer world.deinit();
        const arena = world.arena.allocator();
        var v1_piece: [20]u8 = undefined;
        Sha1.hash(piece, &v1_piece, .{});
        const info = try std.fmt.allocPrint(arena, "d9:file treed1:ad0:d6:lengthi5e11:pieces root32:{s}eee{s}12:meta versioni2e4:name1:a12:piece lengthi16384e{s}e", .{
            &varuna.torrent.merkle.pieceHash(piece, 1),
            if (version == .hybrid) "6:lengthi5e" else "",
            if (version == .hybrid) try std.fmt.allocPrint(arena, "6:pieces20:{s}", .{&v1_piece}) else "",
        });
        var v1_hash: [20]u8 = undefined;
        Sha1.hash(info, &v1_hash, .{});
        var v2_hash: [32]u8 = undefined;
        varuna.crypto.Sha256.hash(info, &v2_hash, .{});
        const content: Content = .{
            .name = "a",
            .metainfo = try std.fmt.allocPrint(arena, "d4:info{s}e", .{info}),
            .info_hash = v2_hash[0..20].*,
            .hex = std.fmt.bytesToHex(v2_hash[0..20].*, .lower),
            .data = undefined,
        };
        var peers = [_]fake_swarm.Peer{try content.servePeer()};
        defer peers[0].server.deinit();
        const v1_link = try std.fmt.allocPrint(arena, "magnet:?xt=urn:btih:{x}", .{&v1_hash});
        const v2_link = try std.fmt.allocPrint(arena, "magnet:?xt=urn:btmh:1220{x}", .{&v2_hash});

        var daemon = try Daemon.start(&world);
        _ = try daemon.sm.addMagnet(v2_link, world.path("data"), .{});
        const other_v1: ?[20]u8 = if (version == .hybrid) v1_hash else null;
        // The second run has the metadata from the first, the third from the database.
        for (0..3) |run| {
            errdefer printReport("{t} in run {d}\n", .{ version, run });
            if (run > 0) daemon = try Daemon.start(&world);
            defer daemon.stop();
            daemon.peers = &peers;
            try daemon.settle();
            if (run == 1) {
                try daemon.introduce(&content, &peers[0]);
                const session = try daemon.get(&content);
                for (0..5_000) |_| {
                    if (session.session != null) break;
                    try daemon.pass();
                } else return error.NoMetadata;
                try daemon.settle();
            }
            const stats = try daemon.sm.getStats(&content.hex);
            try testing.expectEqual(if (run > 0) State.downloading else State.metadata_fetching, stats.state);
            try testing.expectEqual(v2_hash, stats.info_hash_v2);
            const v1_known = if (run > 0) other_v1 else null;
            try testing.expectEqual(v1_known, stats.info_hash_v1);
            // This is the second swarm for trackers and the DHT.
            try testing.expectEqual(v1_known, (try daemon.get(&content)).otherSwarmHash());
            if (run == 0) continue;
            try testing.expectError(error.TorrentAlreadyExists, daemon.sm.addTorrent(content.metainfo, world.path("data"), .{}));
        }
        try testing.expectEqual(1, peers[0].pieces_sent);
        if (version != .hybrid) continue;

        // The other way round: the torrent is there by its v1 hash.
        var second = try World.init();
        defer second.deinit();
        daemon = try Daemon.start(&second);
        defer daemon.stop();
        _ = try daemon.sm.addTorrent(content.metainfo, second.path("data"), .{});
        try testing.expectError(error.TorrentAlreadyExists, daemon.sm.addMagnet(v1_link, second.path("data"), .{}));
        try testing.expectError(error.TorrentAlreadyExists, daemon.sm.addMagnet(v2_link, second.path("data"), .{}));
    }
}

test "the hashes of v2 pieces that peers gave are kept, so a restart can check what is in doubt" {
    const merkle = varuna.torrent.merkle;
    const size = 16 * 1024;
    const file_pieces = 4;
    for ([_]enum { kill, exit, pause }{ .kill, .exit, .pause }) |ending| {
        errdefer printReport("ending: {t}\n", .{ending});
        var world = try World.init();
        defer world.deinit();
        const arena = world.arena.allocator();

        const data = try arena.alloc(u8, 2 * file_pieces * size);
        for (data, 0..) |*byte, i| byte.* = @truncate(i * 31 >> 3);
        var hashes: [2][file_pieces][32]u8 = undefined;
        var roots: [2][32]u8 = undefined;
        for (&hashes, &roots, 0..) |*layer, *root, file| {
            for (layer, 0..) |*hash, i| hash.* = merkle.hashLeaf(data[(file * file_pieces + i) * size ..][0..size]);
            root.* = merkle.hashPair(merkle.hashPair(layer[0], layer[1]), merkle.hashPair(layer[2], layer[3]));
        }
        const info = try std.fmt.allocPrint(arena, "d9:file treed1:ad0:d6:lengthi65536e11:pieces root32:{s}ee1:bd0:d6:lengthi65536e11:pieces root32:{s}eee12:meta versioni2e4:name2:v212:piece lengthi16384ee", .{ &roots[0], &roots[1] });
        const metainfo = try std.fmt.allocPrint(arena, "d4:info{s}e", .{info});
        var hash_v2: [32]u8 = undefined;
        varuna.crypto.Sha256.hash(info, &hash_v2, .{});
        const info_hash = hash_v2[0..20].*;
        const hex = std.fmt.bytesToHex(info_hash, .lower);
        try world.tmp.dir.makePath("data/v2");
        try world.tmp.dir.writeFile(.{ .sub_path = "data/v2/a", .data = data[0 .. file_pieces * size] });
        try world.tmp.dir.writeFile(.{ .sub_path = "data/v2/b", .data = data[file_pieces * size ..] });
        try world.apply(&.{ .{ .add = .{ .torrent = .{
            .info_hash = info_hash,
            .source = .{ .metainfo = metainfo },
            .name = "v2",
            .save_path = world.path("data"),
            .added_on = 1,
            .run_state = .running,
            .files_created = true,
        } } }, .{ .pieces_added = .{ .info_hash = info_hash, .pieces = &.{0} } } });

        var daemon = try Daemon.start(&world);
        try daemon.settle();
        var session = daemon.sm.sessions.get(&hex).?;
        const id = session.torrent_id_in_shared.?;
        const missing = daemon.el.getTorrentContext(id).?.missing_hashes.?;
        missing.store(.{ .file_index = 0, .first = 0 }, &hashes[0]);
        // After a kill, only what was saved during the download counts.
        if (ending == .kill) missing.store(.{ .file_index = 1, .first = 0 }, &hashes[1]);
        _ = session.piece_tracker.?.completePiece(1, size);
        try daemon.el.markPieceAwaitingDurability(id, 1);
        switch (ending) {
            .kill => {
                session.persistNewCompletions();
                daemon.sm.store_writer.?.flush();
                daemon.kill();
            },
            .exit => daemon.stop(),
            .pause => {
                try daemon.sm.pauseTorrent(&hex);
                try daemon.sm.resumeTorrent(&hex);
            },
        }
        if (ending != .pause) daemon = try Daemon.start(&world);
        defer daemon.stop();
        try daemon.settle();
        session = daemon.sm.sessions.get(&hex).?;
        try testing.expectEqual(.downloading, session.state);
        const tracker = &session.piece_tracker.?;
        try testing.expectEqual(2, tracker.completedCount());
        try testing.expect(tracker.isPieceComplete(0) and tracker.isPieceComplete(1));
        const still_missing = daemon.el.getTorrentContext(session.torrent_id_in_shared.?).?.missing_hashes;
        if (ending == .kill) try testing.expectEqual(null, still_missing) else try testing.expectEqual(hashes[0][1], try session.session.?.layout.v2PieceHash(1));
        try testing.expectEqual(info_hash, session.info_hash);
    }
}

/// Adds a torrent and says whether its files were read past the page cache.
fn readsPastCache(daemon: *Daemon, world: *World, content: *const Content, place: []const u8) !bool {
    for (0..1024) |fd| _ = posix.takePageDrop(@intCast(fd));
    _ = try daemon.sm.addTorrent(content.metainfo, world.path(place), .{});
    try daemon.settle();
    const session = try daemon.get(content);
    try testing.expectEqual(.seeding, session.state);
    var count: usize = 0;
    for (session.shared_fds.?) |fd| count += @intFromBool(posix.takePageDrop(fd));
    try testing.expect(count == 0 or count == files_per_torrent);
    return count > 0;
}

fn finishPieceWithoutSync(daemon: *Daemon, content: *const Content) !void {
    try daemon.el.markPieceAwaitingDurability((try daemon.get(content)).torrent_id_in_shared.?, 0);
}

test "files that a removed torrent did not sync are read from the disk by the next one" {
    var world = try World.init();
    defer world.deinit();
    const arena = world.arena.allocator();
    const content = try Content.init(arena, "suspect");
    const twin = try Content.initVariant(arena, "suspect", "6:source1:x");
    try content.write(world.tmp.dir, "data");
    var daemon = try Daemon.start(&world);

    // Nothing is known to be wrong.
    try testing.expect(!try readsPastCache(daemon, &world, content, "data"));
    try daemon.sm.removeTorrent(&content.hex);
    try testing.expect(!try readsPastCache(daemon, &world, content, "data"));

    try finishPieceWithoutSync(daemon, content);
    try daemon.sm.removeTorrent(&content.hex);
    // Another torrent has the same files. It checks only its own, so they stay
    // suspect for the first one, and also after a restart.
    try testing.expect(try readsPastCache(daemon, &world, twin, "data"));
    try daemon.sm.removeTorrent(&twin.hex);
    daemon.stop();
    daemon = try Daemon.start(&world);
    try testing.expect(try readsPastCache(daemon, &world, content, "data"));
    // Now it has seen the disk.
    try daemon.sm.removeTorrent(&content.hex);
    try testing.expect(!try readsPastCache(daemon, &world, content, "data"));

    // A failed sync counts at once, and a move takes the pages with it.
    const session = try daemon.get(content);
    daemon.el.getTorrentContext(session.torrent_id_in_shared.?).?.disk.failure = .{ .operation = .sync, .err = error.InputOutput };
    try daemon.pass();
    try testing.expectEqual(.@"error", session.state);
    try testing.expectEqual(1, daemon.sm.suspect_files.entries.items.len);
    try daemon.sm.setLocation(&content.hex, world.path("other"));
    try daemon.settle();
    try testing.expect(!daemon.sm.suspect_files.has(world.path("data"), "suspect/0"));
    try daemon.sm.removeTorrent(&content.hex);
    daemon.stop();

    // The pages do not survive a reboot.
    try world.sql("UPDATE suspect_files SET boot_id = 'before'");
    daemon = try Daemon.start(&world);
    defer daemon.stop();
    try testing.expect(!try readsPastCache(daemon, &world, content, "other"));
    daemon.sm.store_writer.?.flush();
    var store = try TorrentStore.open(world.db_path);
    defer store.close();
    try testing.expectEqual(0, (try store.suspects(arena)).len);
}

test "a suspect file is forgotten when it is deleted" {
    var world = try World.init();
    defer world.deinit();
    const content = try Content.init(world.arena.allocator(), "gone");
    try content.write(world.tmp.dir, "data");
    var daemon = try Daemon.start(&world);
    defer daemon.stop();
    _ = try readsPastCache(daemon, &world, content, "data");
    daemon.sm.suspect_files.note(content.info_hash, world.path("data"), "gone/0");
    // A recheck by the user looks at the disk, and that ends it too.
    for (0..1024) |fd| _ = posix.takePageDrop(@intCast(fd));
    try daemon.sm.forceRecheck(&content.hex);
    try daemon.settle();
    try testing.expect(posix.takePageDrop((try daemon.get(content)).shared_fds.?[0]));
    try testing.expectEqual(0, daemon.sm.suspect_files.entries.items.len);

    daemon.sm.suspect_files.note(content.info_hash, world.path("data"), "gone/0");
    try daemon.sm.removeTorrentEx(&content.hex, true);
    try daemon.settle();
    try testing.expectEqual(0, daemon.sm.suspect_files.entries.items.len);
}

// ── skip_checking ─────────────────────────────────────────

/// Ask for a piece as a peer does. Returns whether the peer would get it.
fn isSent(daemon: *Daemon, content: *const Content, piece: u32) !bool {
    const el = &daemon.el;
    el.peers[0].torrent_id = (try daemon.get(content)).torrent_id_in_shared.?;
    var request: [12]u8 = @splat(0);
    std.mem.writeInt(u32, request[0..4], piece, .big);
    std.mem.writeInt(u32, request[8..12], piece_size, .big);
    varuna.io.seed_handler.servePieceRequest(el, 0, &request);
    while (el.pending_reads.items.len > 0) try daemon.pass();
    return el.seed_cache.hasAnyWindow(.{ .torrent_id = el.peers[0].torrent_id, .piece_index = piece });
}

fn spoilPiece(world: *World, content: *const Content, piece: usize) !void {
    const pieces_per_file = file_size / piece_size;
    var buf: [64]u8 = undefined;
    var file = try world.tmp.dir.openFile(try std.fmt.bufPrint(&buf, "data/{s}/{d}", .{ content.name, piece / pieces_per_file }), .{ .mode = .read_write });
    defer file.close();
    try file.pwriteAll("wrong", piece % pieces_per_file * piece_size);
}

fn sizeOf(world: *World, sub_path: []const u8) u64 {
    return if (world.tmp.dir.statFile(sub_path)) |stat| stat.size else |_| 0;
}

fn uncheckedCount(daemon: *Daemon, content: *const Content) !u32 {
    return if ((try daemon.get(content)).unchecked) |unchecked| unchecked.pieces.count else 0;
}

test "a torrent added with skip_checking seeds at once and checks each piece before the first upload" {
    var world = try World.init();
    defer world.deinit();
    const content = try Content.init(world.arena.allocator(), "trusted");
    try content.write(world.tmp.dir, "data");

    // Also if it is added stopped, and starts in a later run of the daemon.
    var daemon = try Daemon.start(&world);
    _ = try daemon.sm.addTorrent(content.metainfo, world.path("data"), .{ .skip_checking = true, .stopped = true });
    try daemon.settle();
    daemon.stop();
    daemon = try Daemon.start(&world);
    try daemon.settle();
    try daemon.sm.resumeTorrent(&content.hex);
    try daemon.settle();
    const stats = try daemon.sm.getStats(&content.hex);
    try testing.expectEqual(.seeding, stats.state);
    try testing.expectEqual(1, stats.progress);
    try testing.expect(stats.completion_on > 0);
    try testing.expectEqual(piece_count, try uncheckedCount(daemon, content));

    try testing.expect(try isSent(daemon, content, 2));
    try testing.expect(try isSent(daemon, content, 3));
    try testing.expectEqual(piece_count - 2, try uncheckedCount(daemon, content));
    try testing.expect(!daemon.checks_seen);
    daemon.stop();
    try testing.expectEqualSlices(u8, &.{0b1100_1100}, (try world.saved(content.info_hash)).unchecked_pieces);

    // Another check of piece 2 would find this.
    try spoilPiece(&world, content, 2);
    daemon = try Daemon.start(&world);
    try daemon.settle();
    for ([_]u32{ 2, 0, 1, 4, 5 }) |piece| try testing.expect(try isSent(daemon, content, piece));
    try daemon.settle();
    try testing.expectEqual(.seeding, (try daemon.sm.getStats(&content.hex)).state);
    try testing.expect(!daemon.checks_seen);
    daemon.stop();
    const saved = try world.saved(content.info_hash);
    try testing.expectEqual(0, saved.unchecked_pieces.len);
    try testing.expect(!saved.needs_recheck);
}

test "a wrong piece of a torrent added with skip_checking is never sent and leads to a check" {
    const Kind = enum { damaged, cut_short, fresh_pages_needed };
    for (std.enums.values(Kind)) |kind| {
        errdefer printReport("kind: {t}\n", .{kind});
        var world = try World.init();
        defer world.deinit();
        const content = try Content.init(world.arena.allocator(), "promised");
        try content.write(world.tmp.dir, "data");
        if (kind != .cut_short) try spoilPiece(&world, content, 4);

        var daemon = try Daemon.start(&world);
        _ = try daemon.sm.addTorrent(content.metainfo, world.path("data"), .{ .skip_checking = true });
        try daemon.settle();
        try testing.expectEqual(.seeding, (try daemon.sm.getStats(&content.hex)).state);
        if (kind == .cut_short) {
            var file = try world.tmp.dir.openFile("data/promised/2", .{ .mode = .read_write });
            defer file.close();
            try file.setEndPos(10);
        }
        // Then the check needs a new start.
        if (kind == .fresh_pages_needed) (try daemon.get(content)).noteSuspectFiles();

        try testing.expect(try isSent(daemon, content, 0));
        try testing.expect(!try isSent(daemon, content, 4));
        try daemon.pass();
        try daemon.settle();
        try testing.expect(daemon.checks_seen);
        const stats = try daemon.sm.getStats(&content.hex);
        try testing.expectEqual(.downloading, stats.state);
        try testing.expectEqual(@as(u32, if (kind == .cut_short) 4 else 5), stats.pieces_have);
        try testing.expectEqual(null, (try daemon.get(content)).unchecked);
        try testing.expect(!try isSent(daemon, content, 4));
        try testing.expect(try isSent(daemon, content, 1));
        daemon.stop();

        daemon = try Daemon.start(&world);
        defer daemon.stop();
        try daemon.settle();
        try testing.expect(!daemon.checks_seen);
        try testing.expectEqual(stats.pieces_have, (try daemon.sm.getStats(&content.hex)).pieces_have);
        try testing.expectEqual(0, (try world.saved(content.info_hash)).unchecked_pieces.len);
    }
}

test "skip_checking is ignored if a file is missing or too short" {
    const Kind = enum { nothing_there, one_missing, one_short };
    for (std.enums.values(Kind)) |kind| for ([_]bool{ false, true }) |is_killed| {
        errdefer printReport("kind: {t}, killed: {}\n", .{ kind, is_killed });
        var world = try World.init();
        defer world.deinit();
        const content = try Content.init(world.arena.allocator(), "partial");
        if (kind != .nothing_there) try content.write(world.tmp.dir, "data");
        switch (kind) {
            .nothing_there => {},
            .one_missing => try world.tmp.dir.deleteFile("data/partial/1"),
            .one_short => try world.tmp.dir.writeFile(.{ .sub_path = "data/partial/1", .data = content.data[file_size..][0 .. file_size - 1] }),
        }

        var daemon = try Daemon.start(&world);
        defer daemon.stop();
        _ = try daemon.sm.addTorrent(content.metainfo, world.path("data"), .{ .skip_checking = true });
        if (is_killed) {
            // Now all files have their full size.
            while (sizeOf(&world, "data/partial/1") < file_size) try daemon.pass();
            daemon.kill();
            daemon = try Daemon.start(&world);
        }
        try daemon.settle();
        const stats = try daemon.sm.getStats(&content.hex);
        try testing.expectEqual(.downloading, stats.state);
        try testing.expectEqual(@as(u32, switch (kind) {
            .nothing_there => 0,
            .one_missing => 4,
            .one_short => 5,
        }), stats.pieces_have);
        try testing.expect(daemon.checks_seen or kind == .nothing_there);
        try testing.expectEqual(0, (try world.saved(content.info_hash)).unchecked_pieces.len);
    };
}

test "no file is created until the database knows that skip_checking is dropped" {
    var world = try World.init();
    defer world.deinit();
    const content = try Content.init(world.arena.allocator(), "partial");
    const daemon = try Daemon.start(&world);
    defer daemon.stop();

    // Someone else holds the database.
    var other: ?*sqlite.Db = null;
    try testing.expectEqual(sqlite.SQLITE_OK, sqlite.sqlite3_open_v2(world.db_path, &other, sqlite.SQLITE_OPEN_READWRITE, null));
    defer _ = sqlite.sqlite3_close(other.?);
    try sqlite.exec(other.?, "BEGIN IMMEDIATE");
    _ = try daemon.sm.addTorrent(content.metainfo, world.path("data"), .{ .skip_checking = true });
    const session = daemon.sm.sessions.get(&content.hex).?;
    while (session.unchecked != null) try daemon.pass();
    for (0..200) |_| try daemon.pass();
    try testing.expectEqual(.checking, session.state);
    try testing.expectEqual(0, sizeOf(&world, "data/partial/1"));

    try sqlite.exec(other.?, "COMMIT");
    try daemon.settle();
    try testing.expectEqual(file_size, sizeOf(&world, "data/partial/1"));
}

test "a check that the user asks for ends skip_checking" {
    var world = try World.init();
    defer world.deinit();
    const content = try Content.init(world.arena.allocator(), "asked");
    try content.write(world.tmp.dir, "data");
    const daemon = try Daemon.start(&world);
    defer daemon.stop();
    _ = try daemon.sm.addTorrent(content.metainfo, world.path("data"), .{ .skip_checking = true });
    try daemon.settle();
    try daemon.sm.forceRecheck(&content.hex);
    try daemon.settle();
    try testing.expect(daemon.checks_seen);
    try testing.expectEqual(.seeding, (try daemon.sm.getStats(&content.hex)).state);
    try testing.expectEqual(null, (try daemon.get(content)).unchecked);
    try testing.expectEqual(0, (try world.saved(content.info_hash)).unchecked_pieces.len);
    for (0..piece_count) |piece| try testing.expect(try isSent(daemon, content, @intCast(piece)));
}

test "a v2 torrent without the hashes of its pieces is checked in spite of skip_checking" {
    var world = try World.init();
    defer world.deinit();
    const merkle = varuna.torrent.merkle;
    const block = merkle.block_size;
    const data = try world.arena.allocator().alloc(u8, 2 * block);
    @memset(data, 7);
    var tree = try merkle.MerkleTree.fromPieceHashes(testing.allocator, &.{ merkle.blockHash(data, 0), merkle.blockHash(data, 1) });
    defer tree.deinit();
    const metainfo = try std.fmt.allocPrint(world.arena.allocator(), "d4:infod9:file treed1:ad0:d6:lengthi{d}e11:pieces root32:{s}eee12:meta versioni2e4:name1:a12:piece lengthi{d}eee", .{ data.len, tree.root(), block });
    try world.tmp.dir.writeFile(.{ .sub_path = "a", .data = data });

    const daemon = try Daemon.start(&world);
    defer daemon.stop();
    const session = try daemon.sm.addTorrent(metainfo, world.root, .{ .skip_checking = true });
    try daemon.settle();
    try testing.expect(daemon.checks_seen);
    try testing.expectEqual(.seeding, session.state);
    try testing.expectEqual(null, session.unchecked);
}
