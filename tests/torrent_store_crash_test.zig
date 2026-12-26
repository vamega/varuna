//! Stop the daemon at every single write to the torrent database, and look at
//! what the next daemon finds.
//!
//! It must find the state after the last change that was confirmed, or after
//! the one that was being written, and nothing in between. This holds after a
//! kill and after a power failure.

const std = @import("std");
const printReport = @import("logging").report;
const testing = std.testing;
const varuna = @import("varuna");
const fs = @import("fs_compat");
const crash_vfs = @import("crash_vfs.zig");
const sqlite = varuna.storage.sqlite3;
const store_mod = varuna.storage.torrent_store;
const ResumeDb = varuna.storage.resume_state.ResumeDb;
const Bitfield = varuna.bitfield.Bitfield;
const TorrentStore = store_mod.TorrentStore;
const Change = store_mod.Change;

const a: store_mod.InfoHash = @splat(0xaa);
const b: store_mod.InfoHash = @splat(0xbb);
const c: store_mod.InfoHash = @splat(0xcc);
/// Many pages, so that a commit has many writes.
const metainfo: [20_000]u8 = @splat('m');

fn torrent(info_hash: store_mod.InfoHash) store_mod.Torrent {
    return .{
        .info_hash = info_hash,
        .source = .{ .metainfo = &metainfo },
        .name = "name",
        .save_path = "/old",
        .added_on = 1,
        .run_state = .running,
        .category = "category",
        .tags = &.{ "x", "y" },
        .dl_limit = 5,
        .ratio_limit = 2,
        .trackers = &.{.{ .url = "http://t", .tier = 1, .action = "add", .orig_url = null }},
    };
}

/// A day in the life of a daemon. Each line is one transaction.
const steps = [_][]const Change{
    &.{.{ .add = .{ .torrent = torrent(a) } }},
    &.{ .{ .add = .{ .torrent = torrent(b), .top_of_queue = true } }, .{ .add = .{ .torrent = .{
        .info_hash = c,
        .source = .{ .magnet = "magnet:?xt=urn:btih:cc" },
        .name = "magnet",
        .save_path = "/old",
        .added_on = 2,
    } } } },
    &.{.{ .pieces_added = .{ .info_hash = a, .pieces = &.{ 0, 1, 2 } } }},
    &.{.{ .update = .{ .info_hash = a, .patch = .{ .run_state = .stopped, .error_message = "disk", .needs_recheck = true, .unverified_pieces = "\x10" } } }},
    &.{.{ .pieces_checked = .{ .info_hash = a, .pieces = &.{ 0, 3 } } }},
    &.{.{ .update = .{ .info_hash = c, .patch = .{ .metainfo = &metainfo, .name = "real" } } }},
    &.{.{ .update = .{ .info_hash = a, .patch = .{ .move_target = "/new" } } }},
    &.{.{ .update = .{ .info_hash = a, .patch = .{ .move_target = "", .save_path = "/new", .error_message = "" } } }},
    &.{.{ .swap_in_queue = .{ a, b } }},
    &.{.{ .remove = .{ .info_hash = b, .delete_files = true } }},
    &.{.{ .deletion_done = .{ .info_hash = b, .save_path = torrent(b).save_path } }},
    &.{.{ .remove = .{ .info_hash = a } }},
    &.{.{ .add = .{ .torrent = torrent(b) } }},
};

/// All that the store and the resume DB say about the torrents, as text.
fn describe(arena: std.mem.Allocator, path: [:0]const u8) ![]const u8 {
    var text: std.Io.Writer.Allocating = .init(arena);
    var store = try TorrentStore.open(path);
    defer store.close();
    var db = try ResumeDb.open(path);
    defer db.close();
    for (try store.list(arena)) |info_hash| {
        const loaded = try store.load(arena, info_hash);
        try text.writer.print("{any}\n", .{loaded});
    }
    for (try store.pendingDeletions(arena)) |pending| try text.writer.print("{any}\n", .{pending});
    for ([_]store_mod.InfoHash{ a, b, c }) |info_hash| {
        var pieces = try Bitfield.init(arena, 8);
        _ = try db.loadCompletePieces(info_hash, &pieces);
        try text.writer.print("pieces {x}, category {any}\n", .{ pieces.bits, try db.loadTorrentCategory(arena, info_hash) });
    }
    return text.written();
}

const Paths = struct {
    tmp: fs.TmpDir,
    live: [:0]u8,
    found: [:0]u8,

    fn init() !Paths {
        crash_vfs.install();
        const tmp = fs.tmpDir(.{});
        const live = try std.fmt.allocPrintSentinel(testing.allocator, ".zig-cache/tmp/{s}/live.db", .{tmp.sub_path}, 0);
        errdefer testing.allocator.free(live);
        return .{
            .tmp = tmp,
            .live = live,
            .found = try std.fmt.allocPrintSentinel(testing.allocator, ".zig-cache/tmp/{s}/found.db", .{tmp.sub_path}, 0),
        };
    }

    fn deinit(self: *Paths) void {
        testing.allocator.free(self.live);
        testing.allocator.free(self.found);
        self.tmp.cleanup();
    }
};

/// Start with `prepare`, do the steps until the crash, and return how many were
/// confirmed. The database that the next daemon finds is at `paths.found`.
fn runUntilCrash(paths: Paths, ending: crash_vfs.Ending, after: u32, prepare: ?[:0]const u8) !struct { confirmed: usize, crashed: bool } {
    defer crash_vfs.disarm();
    for ([_][]const u8{ "live.db", "live.db-wal", "live.db-shm" }) |name| paths.tmp.dir.deleteFile(name) catch {};
    if (prepare) |sql| {
        try execute(paths.live, sql);
        const bytes = try paths.tmp.dir.readFileAlloc(testing.allocator, "live.db", 1 << 20);
        defer testing.allocator.free(bytes);
        crash_vfs.arm(after);
        // The old daemon ended long ago, so its file is on the disk.
        try crash_vfs.noteSynced("live.db", bytes);
    } else crash_vfs.arm(after);
    var confirmed: usize = 0;
    if (TorrentStore.open(paths.live)) |opened| {
        var store = opened;
        for (steps) |changes| {
            store.apply(changes) catch break;
            confirmed += 1;
        }
        const crashed = crash_vfs.crashed();
        try crash_vfs.survivors(ending, paths.live, paths.found);
        store.close();
        return .{ .confirmed = confirmed, .crashed = crashed };
    } else |err| {
        if (!crash_vfs.crashed()) return err;
        try crash_vfs.survivors(ending, paths.live, paths.found);
        return .{ .confirmed = 0, .crashed = true };
    }
}

fn execute(path: [:0]const u8, sql: [:0]const u8) !void {
    var db: ?*sqlite.Db = null;
    const flags = sqlite.SQLITE_OPEN_READWRITE | sqlite.SQLITE_OPEN_CREATE;
    try testing.expectEqual(sqlite.SQLITE_OK, sqlite.sqlite3_open_v2(path, &db, flags, null));
    defer _ = sqlite.sqlite3_close(db.?);
    try sqlite.exec(db.?, sql);
}

fn crashEverywhere(ending: crash_vfs.Ending) !void {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var paths = try Paths.init();
    defer paths.deinit();

    // The state after each step, from a run without a crash.
    var expected: [steps.len + 1][]const u8 = undefined;
    expected[0] = try describe(arena, paths.live);
    for (steps, 1..) |changes, count| {
        var store = try TorrentStore.open(paths.live);
        try store.apply(changes);
        store.close();
        expected[count] = try describe(arena, paths.live);
        try testing.expect(!std.mem.eql(u8, expected[count - 1], expected[count]));
    }

    var after: u32 = 0;
    var last_confirmed: usize = 0;
    var ahead: u32 = 0;
    while (true) : (after += 1) {
        const run = try runUntilCrash(paths, ending, after, null);
        var scratch = std.heap.ArenaAllocator.init(testing.allocator);
        defer scratch.deinit();
        const found = try describe(scratch.allocator(), paths.found);
        const next = @min(run.confirmed + 1, steps.len);
        if (!std.mem.eql(u8, found, expected[run.confirmed])) {
            testing.expectEqualStrings(expected[next], found) catch |err| {
                printReport("crash at change {d}, after {d} steps\n", .{ after, run.confirmed });
                return err;
            };
            ahead += 1;
        }
        last_confirmed = run.confirmed;
        if (!run.crashed) break;
    }
    // The run without a crash did everything, and the crashes fell in between.
    try testing.expectEqual(steps.len, last_confirmed);
    try testing.expect(after > 5 * steps.len);
    // Some crash came after the last write of a commit, but before it returned.
    if (ending == .killed) try testing.expect(ahead > 0);
}

test "a kill at any write leaves each torrent whole or absent" {
    try crashEverywhere(.killed);
}

test "a power failure at any write leaves each torrent whole or absent" {
    try crashEverywhere(.power_failed);
}

test "a kill or a power failure during the upgrade of an old database keeps its data" {
    for (std.enums.values(crash_vfs.Ending)) |ending| try crashDuringUpgrade(ending);
}

fn crashDuringUpgrade(ending: crash_vfs.Ending) !void {
    const old =
        \\PRAGMA journal_mode=wal;
        \\CREATE TABLE transfer_stats (info_hash BLOB NOT NULL PRIMARY KEY,
        \\  total_uploaded INTEGER NOT NULL DEFAULT 0, total_downloaded INTEGER NOT NULL DEFAULT 0);
        \\INSERT INTO transfer_stats VALUES (x'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa', 10, 20);
        \\CREATE TABLE pieces (info_hash BLOB NOT NULL, piece_index INTEGER NOT NULL,
        \\  completed_at INTEGER NOT NULL DEFAULT 0, PRIMARY KEY (info_hash, piece_index));
        \\WITH RECURSIVE p(i) AS (SELECT 0 UNION ALL SELECT i + 1 FROM p WHERE i < 999)
        \\  INSERT INTO pieces (info_hash, piece_index) SELECT x'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb', i FROM p;
    ;
    var paths = try Paths.init();
    defer paths.deinit();
    var after: u32 = 0;
    while (true) : (after += 1) {
        errdefer printReport("{t} at change {d}\n", .{ ending, after });
        const run = try runUntilCrash(paths, ending, after, old);
        if (run.confirmed > 0) break;
        var db = try ResumeDb.open(paths.found);
        defer db.close();
        const stats = db.loadTransferStats(a);
        try testing.expectEqual(10, stats.total_uploaded);
        try testing.expectEqual(20, stats.total_downloaded);
        try testing.expectEqual(0, stats.total_wasted);
        var pieces = try Bitfield.init(testing.allocator, 1000);
        defer pieces.deinit(testing.allocator);
        // Not of `a`: the first step may be saved, and a torrent starts without pieces.
        try testing.expectEqual(1000, try db.loadCompletePieces(b, &pieces));
        var store = try TorrentStore.open(paths.found);
        defer store.close();
        try store.apply(steps[0]);
    }
    try testing.expect(after > 5);
}
