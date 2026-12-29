//! The store that keeps torrents across a restart, and its writer thread.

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
const TorrentStoreWriter = varuna.storage.torrent_store_writer.TorrentStoreWriter;
const Torrent = store_mod.Torrent;
const Change = store_mod.Change;
const InfoHash = store_mod.InfoHash;
const preferences = varuna.daemon.preferences;

const Fixture = struct {
    tmp: fs.TmpDir,
    path: [:0]u8,
    arena: std.heap.ArenaAllocator,

    fn init() !Fixture {
        crash_vfs.install();
        const tmp = fs.tmpDir(.{});
        return .{
            .tmp = tmp,
            .path = try std.fmt.allocPrintSentinel(testing.allocator, ".zig-cache/tmp/{s}/resume.db", .{tmp.sub_path}, 0),
            .arena = .init(testing.allocator),
        };
    }

    fn deinit(self: *Fixture) void {
        self.arena.deinit();
        testing.allocator.free(self.path);
        self.tmp.cleanup();
    }

    fn sql(self: *Fixture, text: [:0]const u8) !void {
        var db: ?*sqlite.Db = null;
        const flags = sqlite.SQLITE_OPEN_READWRITE | sqlite.SQLITE_OPEN_CREATE;
        try testing.expectEqual(sqlite.SQLITE_OK, sqlite.sqlite3_open_v2(self.path, &db, flags, null));
        defer _ = sqlite.sqlite3_close(db.?);
        sqlite.exec(db.?, text) catch |err| {
            printReport("{s}: {s}\n", .{ text, sqlite.sqlite3_errmsg(db.?) });
            return err;
        };
    }

    /// The first column of the first row.
    fn number(self: *Fixture, text: [:0]const u8) !i64 {
        var db: ?*sqlite.Db = null;
        try testing.expectEqual(sqlite.SQLITE_OK, sqlite.sqlite3_open_v2(self.path, &db, sqlite.SQLITE_OPEN_READWRITE, null));
        defer _ = sqlite.sqlite3_close(db.?);
        const stmt = try sqlite.prepare(db.?, text);
        defer _ = sqlite.sqlite3_finalize(stmt);
        try testing.expectEqual(sqlite.SQLITE_ROW, sqlite.sqlite3_step(stmt));
        return sqlite.sqlite3_column_int64(stmt, 0);
    }
};

fn hash(byte: u8) InfoHash {
    return @splat(byte);
}

fn simple(byte: u8) Torrent {
    return .{
        .info_hash = hash(byte),
        .source = .{ .metainfo = "d4:infode" },
        .name = "simple",
        .save_path = "/data",
        .added_on = 100,
    };
}

/// Every field differs from its default. The strings are not UTF-8, because
/// file names on Linux need not be.
const full: Torrent = .{
    .info_hash = @splat(0xf1),
    .source = .{ .metainfo = "d4:info\x00\xff'e" },
    .name = "na'me \xff\xfe \"q\"; DROP TABLE torrents",
    .save_path = "/data/\xc3\x28 dir",
    .added_on = 1_700_000_000,
    .completed_on = 1_700_000_100,
    .run_state = .forced,
    .move_target = "/new \xff",
    .error_message = "disk full",
    .needs_recheck = true,
    .unverified_pieces = "\x00\x80\x01",
    .unchecked_pieces = "\x00\x40\x02",
    .files_created = true,
    .sequential_download = true,
    .first_last_piece_prio = true,
    .super_seeding = true,
    .file_priorities = &.{ 0, 1, 6, 7 },
    .seeding_time = 77,
    .active_time = 88,
    .inactive_seeding_time = 66,
    .last_activity = 1_700_000_050,
    .dht_searched_on = 1_700_000_060,
    .category = "films \xff",
    .tags = &.{ "a", "b c" },
    .dl_limit = 1000,
    .ul_limit = 2000,
    .ratio_limit = 1.25,
    .seeding_time_limit = 60,
    .inactive_seeding_time_limit = 45,
    .share_limit_action = .remove_with_content,
    .trackers = &.{
        .{ .url = "http://new/announce", .tier = 0, .action = "edit", .orig_url = "http://old/announce" },
        .{ .url = "udp://added", .tier = 3, .action = "add", .orig_url = null },
    },
};

fn add(torrent: Torrent) Change {
    return .{ .add = .{ .torrent = torrent } };
}

test "a torrent comes back with every field after the database is reopened" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    {
        var store = try TorrentStore.open(fixture.path);
        defer store.close();
        try store.apply(&.{ add(full), add(simple(2)) });
    }
    var store = try TorrentStore.open(fixture.path);
    defer store.close();
    const arena = fixture.arena.allocator();
    try testing.expectEqualDeep(full, try store.load(arena, full.info_hash));
    try testing.expectEqualDeep(simple(2), try store.load(arena, hash(2)));
    try testing.expectError(error.TorrentNotFound, store.load(arena, hash(3)));
}

test "saved preferences merge sparse patches and survive reopening the database" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena.allocator();
    var first: [preferences.field_count]preferences.Row = undefined;
    var second: [preferences.field_count]preferences.Row = undefined;
    var writer = try TorrentStoreWriter.create(testing.allocator, try TorrentStore.open(fixture.path), .{});
    {
        errdefer _ = writer.destroy();
        _ = try writer.submit(.{ .preferences = .{ .rows = try preferences.encode(arena, .{
            .dl_limit = 10,
            .up_limit = std.math.maxInt(u64),
            .save_path = "/files/\xff",
            .auto_tmm_enabled = true,
            .torrent_changed_tmm_enabled = false,
            .save_path_changed_tmm_enabled = true,
            .category_changed_tmm_enabled = true,
            .current_network_interface = "",
            .max_inactive_seeding_time_enabled = true,
            .max_inactive_seeding_time = 12,
            .queueing_enabled = true,
        }, &first) } });
        const ticket = try writer.submit(.{ .preferences = .{ .rows = try preferences.encode(arena, .{
            .dl_limit = 0,
            .max_inactive_seeding_time = -1,
            .queueing_enabled = false,
        }, &second) } });
        writer.flush();
        try testing.expectEqual(.saved, writer.status(ticket));
    }
    try testing.expectEqual(0, writer.destroy());

    var store = try TorrentStore.open(fixture.path);
    defer store.close();
    try testing.expectEqualDeep(preferences.Update{
        .dl_limit = 0,
        .up_limit = std.math.maxInt(u64),
        .save_path = "/files/\xff",
        .auto_tmm_enabled = true,
        .torrent_changed_tmm_enabled = false,
        .save_path_changed_tmm_enabled = true,
        .category_changed_tmm_enabled = true,
        .current_network_interface = "",
        .max_inactive_seeding_time_enabled = true,
        .max_inactive_seeding_time = -1,
        .queueing_enabled = false,
    }, try store.loadPreferences(arena));
}

test "preference origin distinguishes TOML, saved updates and unsaved runtime changes" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const Manager = varuna.daemon.session_manager.SessionManager;
    var manager = Manager.init(testing.allocator);
    defer manager.deinit();
    manager.resume_db_path = fixture.path;
    manager.preference_origins.toml.insert(.dl_limit);
    manager.noteRestoredPreferences(.{ .up_limit = 20 });
    try testing.expectEqual(.toml, manager.preferenceOrigin(.dl_limit));
    try testing.expectEqual(.saved_api, manager.preferenceOrigin(.up_limit));
    try testing.expectEqual(.builtin_default, manager.preferenceOrigin(.save_path));
    try testing.expectEqual(null, try manager.savePreferences(.{ .dl_limit = 30 }));
    try testing.expectEqual(.api_in_memory, manager.preferenceOrigin(.dl_limit));
    {
        var store = try TorrentStore.open(fixture.path);
        errdefer store.close();
        manager.store_writer = try TorrentStoreWriter.create(testing.allocator, store, .{});
    }
    const ticket = (try manager.savePreferences(.{ .dl_limit = 40 })).?;
    const writer = manager.store_writer.?;
    writer.flush();
    try testing.expectEqual(.saved, writer.status(ticket));
    try testing.expectEqual(.saved_api, manager.preferenceOrigin(.dl_limit));
}

test "a patch changes the fields that it names and no others" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    var store = try TorrentStore.open(fixture.path);
    defer store.close();
    const arena = fixture.arena.allocator();

    // From the defaults to `full` and back, one field at a time.
    inline for (.{ .{ simple(1), full }, .{ full, simple(1) } }) |pair| {
        var expected: Torrent = pair[0];
        const target: Torrent = pair[1];
        try store.apply(&.{ .{ .remove = .{ .info_hash = expected.info_hash } }, add(expected) });
        inline for (@typeInfo(store_mod.Patch).@"struct".field_names) |name| {
            var patch: store_mod.Patch = .{};
            if (comptime std.mem.eql(u8, name, "metainfo")) {
                patch.metainfo = target.source.metainfo;
                expected.source = target.source;
            } else {
                @field(patch, name) = @field(target, name);
                @field(expected, name) = @field(target, name);
            }
            try store.apply(&.{.{ .update = .{ .info_hash = expected.info_hash, .patch = patch } }});
            testing.expectEqualDeep(expected, try store.load(arena, expected.info_hash)) catch |err| {
                printReport("after a patch of {s}\n", .{name});
                return err;
            };
        }
    }
}

test "a magnet link comes back as one until its metadata arrives" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    var store = try TorrentStore.open(fixture.path);
    defer store.close();
    const arena = fixture.arena.allocator();
    var torrent = simple(1);
    torrent.source = .{ .magnet = "magnet:?xt=urn:btih:0101010101010101010101010101010101010101&dn=x" };
    try store.apply(&.{add(torrent)});
    try testing.expectEqualDeep(torrent, try store.load(arena, hash(1)));

    try store.apply(&.{.{ .update = .{ .info_hash = hash(1), .patch = .{ .metainfo = "d4:infode", .name = "real name" } } }});
    torrent.source = .{ .metainfo = "d4:infode" };
    torrent.name = "real name";
    try testing.expectEqualDeep(torrent, try store.load(arena, hash(1)));
}

test "the queue order follows adds, moves and removals" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    var store = try TorrentStore.open(fixture.path);
    defer store.close();
    const Step = struct { change: Change, order: []const u8 };
    const steps = [_]Step{
        .{ .change = add(simple(1)), .order = &.{1} },
        .{ .change = add(simple(2)), .order = &.{ 1, 2 } },
        .{ .change = .{ .add = .{ .torrent = simple(3), .top_of_queue = true } }, .order = &.{ 3, 1, 2 } },
        .{ .change = add(simple(4)), .order = &.{ 3, 1, 2, 4 } },
        .{ .change = .{ .move_in_queue = .{ .info_hash = hash(2), .to = .top } }, .order = &.{ 2, 3, 1, 4 } },
        .{ .change = .{ .move_in_queue = .{ .info_hash = hash(3), .to = .bottom } }, .order = &.{ 2, 1, 4, 3 } },
        .{ .change = .{ .swap_in_queue = .{ hash(1), hash(4) } }, .order = &.{ 2, 4, 1, 3 } },
        .{ .change = .{ .swap_in_queue = .{ hash(1), hash(9) } }, .order = &.{ 2, 4, 1, 3 } },
        .{ .change = .{ .remove = .{ .info_hash = hash(4) } }, .order = &.{ 2, 1, 3 } },
    };
    for (steps) |step| {
        try store.apply(&.{step.change});
        const order = try store.list(testing.allocator);
        defer testing.allocator.free(order);
        try testing.expectEqual(step.order.len, order.len);
        for (step.order, order) |byte, info_hash| try testing.expectEqual(hash(byte), info_hash);
    }
}

test "a removed torrent leaves nothing behind, even if a change comes late" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    var store = try TorrentStore.open(fixture.path);
    defer store.close();
    const v2_hash: [32]u8 = @splat(1);
    {
        var db = try ResumeDb.open(fixture.path);
        defer db.close();
        try db.saveInfoHashV2(full.info_hash, v2_hash);
        try db.saveQueuePosition(std.fmt.bytesToHex(full.info_hash, .lower), 1);
    }
    const stats: Change = .{ .transfer_stats = .{ .info_hash = full.info_hash, .totals = .{ .total_uploaded = 5 } } };
    const pieces: Change = .{ .pieces_added = .{ .info_hash = full.info_hash, .pieces = &.{ 0, 7 } } };
    const checked: Change = .{ .pieces_checked = .{ .info_hash = full.info_hash, .pieces = &.{1} } };
    const patch: Change = .{ .update = .{ .info_hash = full.info_hash, .patch = .{
        .category = "x",
        .tags = &.{"y"},
        .dl_limit = 1,
        .ratio_limit = 1,
        .trackers = full.trackers,
        .metainfo = "late",
    } } };
    const everything =
        \\SELECT (SELECT count(*) FROM torrents) + (SELECT count(*) FROM torrent_metainfo) +
        \\ (SELECT count(*) FROM piece_sets) + (SELECT count(*) FROM transfer_stats) +
        \\ (SELECT count(*) FROM torrent_categories) + (SELECT count(*) FROM torrent_tags) +
        \\ (SELECT count(*) FROM rate_limits) + (SELECT count(*) FROM share_limits) +
        \\ (SELECT count(*) FROM info_hash_v2) + (SELECT count(*) FROM tracker_overrides) +
        \\ (SELECT count(*) FROM queue_positions) + (SELECT count(*) FROM pending_deletions)
    ;
    try store.apply(&.{ add(full), stats, pieces });
    // The metainfo, 2 tags and 2 trackers, and one row in the others.
    try testing.expectEqual(13, try fixture.number(everything));
    try store.apply(&.{.{ .remove = .{ .info_hash = full.info_hash } }});
    try testing.expectEqual(0, try fixture.number(everything));
    try store.apply(&.{ stats, pieces, checked, patch });
    try testing.expectEqual(0, try fixture.number(everything));
}

test "the files of a removed torrent are remembered until they are deleted" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    var store = try TorrentStore.open(fixture.path);
    defer store.close();
    const arena = fixture.arena.allocator();
    var magnet = simple(2);
    magnet.source = .{ .magnet = "magnet:?" };
    try store.apply(&.{
        add(full),                                                             add(magnet),                                                    add(simple(3)),
        .{ .remove = .{ .info_hash = full.info_hash, .delete_files = true } }, .{ .remove = .{ .info_hash = hash(2), .delete_files = true } }, .{ .remove = .{ .info_hash = hash(3), .delete_files = true } },
    });
    try testing.expectEqual(0, (try store.list(arena)).len);

    const pending = try store.pendingDeletions(arena);
    try testing.expectEqual(2, pending.len);
    try testing.expectEqual(full.info_hash, pending[0].info_hash);
    try testing.expectEqualStrings(full.save_path, pending[0].save_path);
    try testing.expectEqualStrings(full.source.metainfo, pending[0].metainfo);

    // It was removed in another folder too.
    try store.apply(&.{.{ .deletion_done = .{ .info_hash = full.info_hash, .save_path = "/elsewhere" } }});
    try testing.expectEqual(2, (try store.pendingDeletions(arena)).len);

    // The third torrent is added again. Its files are wanted now.
    try store.apply(&.{ .{ .deletion_done = .{ .info_hash = full.info_hash, .save_path = full.save_path } }, add(simple(3)) });
    try testing.expectEqual(0, (try store.pendingDeletions(arena)).len);
}

test "the end of a check replaces the pieces and settles the doubt" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    var store = try TorrentStore.open(fixture.path);
    defer store.close();
    const arena = fixture.arena.allocator();
    var torrent = simple(1);
    torrent.needs_recheck = true;
    torrent.unverified_pieces = "\x40";
    torrent.unchecked_pieces = "\x80";
    try testing.expect(torrent.mustBypassPageCache());
    try store.apply(&.{ add(torrent), .{ .pieces_added = .{ .info_hash = hash(1), .pieces = &.{ 0, 2 } } } });
    try store.apply(&.{.{ .pieces_checked = .{ .info_hash = hash(1), .pieces = &.{ 1, 2 } } }});

    const loaded = try store.load(arena, hash(1));
    try testing.expectEqualDeep(simple(1), loaded);
    try testing.expect(!loaded.mustBypassPageCache());
    var db = try ResumeDb.open(fixture.path);
    defer db.close();
    var pieces = try Bitfield.init(arena, 8);
    try testing.expectEqual(2, try db.loadCompletePieces(hash(1), &pieces));
    try testing.expectEqual(0b0110_0000, pieces.bits[0]);
}

test "a damaged torrent is reported and does not stop the others" {
    const hex = "x'0202020202020202020202020202020202020202'";
    const Damage = struct { sql: [:0]const u8, field: []const u8 };
    const cases = [_]Damage{
        .{ .sql = "UPDATE torrents SET name = x'00'", .field = "name" },
        .{ .sql = "UPDATE torrents SET save_path = ''", .field = "save_path" },
        .{ .sql = "UPDATE torrents SET save_path = CAST(x'2f6100' AS TEXT)", .field = "save_path" },
        .{ .sql = "UPDATE torrents SET run_state = 3", .field = "run_state" },
        .{ .sql = "UPDATE torrents SET run_state = 'on'", .field = "run_state" },
        .{ .sql = "UPDATE torrents SET needs_recheck = 2", .field = "needs_recheck" },
        .{ .sql = "UPDATE torrents SET unverified_pieces = 5", .field = "unverified_pieces" },
        .{ .sql = "UPDATE torrents SET file_priorities = x'0108'", .field = "file_priorities" },
        .{ .sql = "UPDATE torrents SET added_on = 1.5", .field = "added_on" },
        .{ .sql = "DELETE FROM torrent_metainfo", .field = "metainfo" },
        .{ .sql = "UPDATE torrent_metainfo SET bytes = x''", .field = "metainfo" },
        .{ .sql = "UPDATE rate_limits SET dl_limit = -1", .field = "dl_limit" },
        .{ .sql = "UPDATE share_limits SET ratio_limit = 'x'", .field = "ratio_limit" },
        .{ .sql = "UPDATE share_limits SET share_limit_action = 9", .field = "share_limit_action" },
        .{ .sql = "UPDATE torrent_categories SET category = x'01'", .field = "category" },
        .{ .sql = "UPDATE torrent_tags SET tag = CAST(tag AS BLOB)", .field = "tags" },
        .{ .sql = "UPDATE tracker_overrides SET tier = 9999999999", .field = "trackers" },
    };
    for (cases) |case| {
        var fixture = try Fixture.init();
        defer fixture.deinit();
        var store = try TorrentStore.open(fixture.path);
        defer store.close();
        const arena = fixture.arena.allocator();
        var victim = full;
        victim.info_hash = hash(2);
        try store.apply(&.{ add(simple(1)), add(victim), add(full) });
        try fixture.sql(try std.fmt.allocPrintSentinel(arena, "{s} WHERE info_hash = {s}", .{ case.sql, hex }, 0));

        const all = try store.list(arena);
        try testing.expectEqual(3, all.len);
        try testing.expectEqualDeep(simple(1), try store.load(arena, all[0]));
        try testing.expectError(error.TorrentDamaged, store.load(arena, all[1]));
        try testing.expectEqualStrings(case.field, store.damaged_field);
        try testing.expectEqualDeep(full, try store.load(arena, all[2]));

        // Adding it again repairs it.
        try store.apply(&.{add(victim)});
        try testing.expectEqualDeep(victim, try store.load(arena, hash(2)));
    }

    var fixture = try Fixture.init();
    defer fixture.deinit();
    var store = try TorrentStore.open(fixture.path);
    defer store.close();
    try store.apply(&.{ add(simple(1)), add(simple(2)) });
    try fixture.sql("UPDATE torrents SET info_hash = x'01' WHERE info_hash = " ++ hex);
    try testing.expectEqualSlices(InfoHash, &.{hash(1)}, try store.list(fixture.arena.allocator()));
}

test "a database from before torrents were kept opens with its data" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena.allocator();
    // From the time before transfer_stats counted wasted bytes.
    try fixture.sql(
        \\PRAGMA journal_mode=wal;
        \\CREATE TABLE pieces (info_hash BLOB NOT NULL, piece_index INTEGER NOT NULL,
        \\  completed_at INTEGER NOT NULL DEFAULT (strftime('%s','now')), PRIMARY KEY (info_hash, piece_index));
        \\CREATE TABLE transfer_stats (info_hash BLOB NOT NULL PRIMARY KEY,
        \\  total_uploaded INTEGER NOT NULL DEFAULT 0, total_downloaded INTEGER NOT NULL DEFAULT 0);
        \\CREATE TABLE torrent_categories (info_hash BLOB NOT NULL, category TEXT NOT NULL, PRIMARY KEY (info_hash));
        \\INSERT INTO pieces (info_hash, piece_index) VALUES (x'0101010101010101010101010101010101010101', 3);
        \\INSERT INTO transfer_stats VALUES (x'0101010101010101010101010101010101010101', 10, 20);
        \\INSERT INTO torrent_categories VALUES (x'0101010101010101010101010101010101010101', 'old');
    );
    var store = try TorrentStore.open(fixture.path);
    defer store.close();
    try testing.expectEqual(9, try fixture.number("PRAGMA user_version"));
    try testing.expectEqual(0, (try store.list(arena)).len);

    // That version forgot the torrents, so the user adds them again. Their
    // files may be gone, so the pieces do not count before a check.
    try store.apply(&.{add(simple(1))});
    try testing.expectEqualStrings("old", (try store.load(arena, hash(1))).category);
    var db = try ResumeDb.open(fixture.path);
    defer db.close();
    var pieces = try Bitfield.init(arena, 8);
    try testing.expectEqual(0, try db.loadCompletePieces(hash(1), &pieces));
    try testing.expectEqual(20, db.loadTransferStats(hash(1)).total_downloaded);
}

test "the upgrade keeps the finished pieces and makes the file small" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena.allocator();
    const count = 9000;
    const stored = "x'0101010101010101010101010101010101010101'";
    // Version 1. Every third piece of one torrent is missing, and the other
    // torrent has one piece. A row with a piece that no torrent has is damage.
    try fixture.sql("PRAGMA journal_mode=wal;\n" ++
        "CREATE TABLE pieces (info_hash BLOB NOT NULL, piece_index INTEGER NOT NULL,\n" ++
        "  completed_at INTEGER NOT NULL DEFAULT (strftime('%s','now')), PRIMARY KEY (info_hash, piece_index));\n" ++
        "WITH RECURSIVE p(i) AS (SELECT 0 UNION ALL SELECT i + 1 FROM p WHERE i < 8999)\n" ++
        "  INSERT INTO pieces (info_hash, piece_index) SELECT " ++ stored ++ ", i FROM p WHERE i % 3 > 0;\n" ++
        "INSERT INTO pieces (info_hash, piece_index) VALUES (" ++ stored ++ ", -1), (x'0202020202020202020202020202020202020202', 5000);");
    try testing.expect(try fixture.number("PRAGMA page_count") > 100);
    var store = try TorrentStore.open(fixture.path);
    defer store.close();
    for ([_]u8{ 1, 2 }) |byte| {
        var pieces = try Bitfield.init(arena, count);
        _ = try store.loadPieces(hash(byte), &pieces);
        for (0..count) |i| try testing.expectEqual(if (byte == 1) i % 3 > 0 else i == 5000, pieces.has(@intCast(i)));
    }
    try testing.expect(try fixture.number("PRAGMA page_count") < 50);
    try testing.expectEqual(0, try fixture.number("PRAGMA freelist_count"));
}

const remove_v9 =
    \\ALTER TABLE torrents DROP COLUMN auto_tmm;
    \\ALTER TABLE torrents DROP COLUMN move_purpose;
    \\ALTER TABLE categories DROP COLUMN download_path_mode;
    \\ALTER TABLE categories DROP COLUMN download_path;
    \\ALTER TABLE categories DROP COLUMN ratio_limit;
    \\ALTER TABLE categories DROP COLUMN seeding_time_limit;
    \\ALTER TABLE categories DROP COLUMN inactive_seeding_time_limit;
    \\ALTER TABLE categories DROP COLUMN share_limit_action;
    \\ALTER TABLE categories DROP COLUMN share_limits_mode;
;

test "AutoTMM v8 migration is manual and category options survive reopen" {
    var f = try Fixture.init();
    defer f.deinit();
    {
        var store = try TorrentStore.open(f.path);
        defer store.close();
        try store.apply(&.{add(simple(1))});
    }
    try f.sql(remove_v9 ++ "PRAGMA user_version=8");
    const arena = f.arena.allocator();
    {
        var store = try TorrentStore.open(f.path);
        defer store.close();
        try testing.expectEqualDeep(simple(1), try store.load(arena, hash(1)));
        try store.apply(&.{.{ .category_saved = .{ .name = "TV", .save_path = "shows", .download_path = .{ .enabled = "" }, .ratio_limit = 1.25, .seeding_time_limit = 30, .inactive_seeding_time_limit = 7, .share_limit_action = .remove_with_content, .share_limits_mode = .match_all } }});
    }
    var db = try ResumeDb.open(f.path);
    defer db.close();
    const cat = (try db.loadCategories(arena))[0];
    try testing.expectEqualStrings("", cat.download_path.enabled);
    try testing.expectEqual(1.25, cat.ratio_limit);
    try testing.expectEqual(30, cat.seeding_time_limit);
    try testing.expectEqual(7, cat.inactive_seeding_time_limit);
    try testing.expect(cat.share_limit_action == .remove_with_content and cat.share_limits_mode == .match_all);
}

test "AutoTMM writer retries a category edit and every freeze as one change" {
    var f = try Fixture.init();
    defer f.deinit();
    var torrent = simple(1);
    torrent.auto_tmm = true;
    torrent.download_path = torrent.save_path;
    torrent.final_path = "/final";
    var store = try TorrentStore.open(f.path);
    try store.apply(&.{add(torrent)});
    try f.sql("CREATE TRIGGER reject_freeze BEFORE UPDATE OF auto_tmm ON torrents BEGIN SELECT RAISE(ABORT, 'freeze failed'); END");
    const writer = try TorrentStoreWriter.create(testing.allocator, store, .{});
    const change: Change = .{ .category_policy = .{ .name = "TV", .replacement = .{ .name = "TV", .save_path = "/tv" }, .freeze = &.{hash(1)} } };
    const ticket = try writer.submit(change);
    writer.flush();
    try testing.expect(writer.status(ticket) == .rejected);
    try testing.expectEqual(0, try f.number("SELECT count(*) FROM categories"));
    try testing.expectEqual(1, try f.number("SELECT auto_tmm FROM torrents"));
    try f.sql("DROP TRIGGER reject_freeze");
    _ = try writer.submit(change);
    try testing.expectEqual(1, writer.destroy());
    try testing.expectEqual(1, try f.number("SELECT count(*) FROM categories"));
    try testing.expectEqual(1, try f.number("SELECT count(*) FROM torrents WHERE auto_tmm=0 AND final_path='/final'"));
}

test "DHT searches are saved, also in a database from before that" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena.allocator();
    {
        var store = try TorrentStore.open(fixture.path);
        defer store.close();
        try store.apply(&.{ add(simple(1)), add(simple(2)) });
    }
    try fixture.sql(remove_v9 ++
        \\ALTER TABLE torrents DROP COLUMN dht_searched_on;
        \\ALTER TABLE torrents DROP COLUMN unchecked_pieces;
        \\ALTER TABLE torrents DROP COLUMN download_path;
        \\ALTER TABLE torrents DROP COLUMN final_path;
        \\ALTER TABLE torrents DROP COLUMN active_time;
        \\ALTER TABLE torrents DROP COLUMN inactive_seeding_time;
        \\ALTER TABLE share_limits DROP COLUMN inactive_seeding_time_limit;
        \\ALTER TABLE share_limits DROP COLUMN share_limit_action;
        \\ALTER TABLE pending_deletions DROP COLUMN exclusive_paths;
        \\DROP TABLE suspect_files;
        \\DROP TABLE daemon_preferences;
        \\PRAGMA user_version = 2;
    );
    var store = try TorrentStore.open(fixture.path);
    defer store.close();
    try testing.expectEqualDeep(simple(1), try store.load(arena, hash(1)));
    // The third one was removed.
    try store.apply(&.{.{ .dht_searches = &.{ .{ .info_hash = hash(1), .time = 50 }, .{ .info_hash = hash(3), .time = 60 } } }});
    try testing.expectEqual(50, (try store.load(arena, hash(1))).dht_searched_on);
    try testing.expectEqual(0, (try store.load(arena, hash(2))).dht_searched_on);
    try testing.expectError(error.TorrentNotFound, store.load(arena, hash(3)));
}

test "an older database keeps its seeding time as the active time lower bound" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    {
        var store = try TorrentStore.open(fixture.path);
        defer store.close();
        try store.apply(&.{add(simple(1))});
    }
    try fixture.sql(remove_v9 ++
        \\ALTER TABLE torrents DROP COLUMN active_time;
        \\ALTER TABLE torrents DROP COLUMN inactive_seeding_time;
        \\ALTER TABLE share_limits DROP COLUMN inactive_seeding_time_limit;
        \\ALTER TABLE share_limits DROP COLUMN share_limit_action;
        \\UPDATE torrents SET seeding_time = 77;
        \\PRAGMA user_version = 6;
    );
    var store = try TorrentStore.open(fixture.path);
    defer store.close();
    const arena = fixture.arena.allocator();
    var loaded = try store.load(arena, hash(1));
    try testing.expectEqual(77, loaded.active_time);
    try testing.expectEqual(77, loaded.seeding_time);
    try store.apply(&.{.{ .update = .{ .info_hash = hash(1), .patch = .{ .active_time = 90 } } }});
    loaded = try store.load(arena, hash(1));
    try testing.expectEqual(90, loaded.active_time);
}

test "an older database gains inactive seeding columns with defaults" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    {
        var store = try TorrentStore.open(fixture.path);
        defer store.close();
        try store.apply(&.{add(full)});
    }
    try fixture.sql(remove_v9 ++
        \\ALTER TABLE torrents DROP COLUMN inactive_seeding_time;
        \\ALTER TABLE share_limits DROP COLUMN inactive_seeding_time_limit;
        \\ALTER TABLE share_limits DROP COLUMN share_limit_action;
        \\PRAGMA user_version = 7;
    );
    var store = try TorrentStore.open(fixture.path);
    defer store.close();
    const arena = fixture.arena.allocator();
    const loaded = try store.load(arena, full.info_hash);
    try testing.expectEqual(@as(f64, 1.25), loaded.ratio_limit);
    try testing.expectEqual(@as(i64, 60), loaded.seeding_time_limit);
    try testing.expectEqual(@as(i64, -2), loaded.inactive_seeding_time_limit);
    try testing.expectEqual(varuna.share_limit_action.ShareLimitAction.default, loaded.share_limit_action);
    try testing.expectEqual(@as(i64, 0), loaded.inactive_seeding_time);
    try testing.expectEqual(@as(i64, 9), try fixture.number("PRAGMA user_version"));
}

test "a database from a newer varuna is refused and left alone" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena.allocator();
    try fixture.sql("CREATE TABLE torrents (future TEXT); INSERT INTO torrents VALUES ('x'); PRAGMA user_version = 99");
    const before = try fs.cwd().readFileAlloc(arena, fixture.path, 1 << 20);
    try testing.expectError(error.SqliteSchemaTooNew, TorrentStore.open(fixture.path));
    try testing.expectError(error.SqliteSchemaTooNew, ResumeDb.open(fixture.path));
    try testing.expectEqualSlices(u8, before, try fs.cwd().readFileAlloc(arena, fixture.path, 1 << 20));
}

// ── Writer ────────────────────────────────────────────────

const quick: varuna.storage.torrent_store_writer.Options = .{ .retry_delay_ms = 5 };

fn waitWhileWaiting(writer: *TorrentStoreWriter, ticket: u64) void {
    while (writer.status(ticket) == .waiting) @import("thread_compat").sleep(std.time.ns_per_ms);
}

test "the writer saves copies of all changes, in order" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const writer = try TorrentStoreWriter.create(testing.allocator, try TorrentStore.open(fixture.path), quick);
    for (0..200) |index| {
        var name: [16]u8 = undefined;
        var torrent = full;
        torrent.info_hash = hash(@intCast(index));
        torrent.name = try std.fmt.bufPrint(&name, "first {d}", .{index});
        _ = try writer.submit(add(torrent));
        const patched = try std.fmt.bufPrint(&name, "second {d}", .{index});
        const ticket = try writer.submit(.{ .update = .{ .info_hash = torrent.info_hash, .patch = .{ .name = patched } } });
        if (index == 100) {
            waitWhileWaiting(writer, ticket);
            try testing.expectEqual(.saved, writer.status(ticket));
        }
    }
    try testing.expectEqual(0, writer.destroy());

    var store = try TorrentStore.open(fixture.path);
    defer store.close();
    const arena = fixture.arena.allocator();
    const all = try store.list(arena);
    try testing.expectEqual(200, all.len);
    for (all, 0..) |info_hash, index| {
        var expected = full;
        expected.info_hash = hash(@intCast(index));
        expected.name = try std.fmt.allocPrint(arena, "second {d}", .{index});
        try testing.expectEqualDeep(expected, try store.load(arena, info_hash));
    }
}

test "the writer loses nothing when the disk is full for a while" {
    defer crash_vfs.disarm();
    crash_vfs.setFull(false);
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const writer = try TorrentStoreWriter.create(testing.allocator, try TorrentStore.open(fixture.path), quick);
    crash_vfs.setFull(true);
    const first = try writer.submit(add(simple(1)));
    _ = try writer.submit(.{ .update = .{ .info_hash = hash(1), .patch = .{ .name = "patched" } } });
    const last = try writer.submit(add(simple(2)));
    @import("thread_compat").sleep(30 * std.time.ns_per_ms);
    try testing.expectEqual(.waiting, writer.status(first));
    crash_vfs.setFull(false);
    waitWhileWaiting(writer, last);
    try testing.expectEqual(.saved, writer.status(first));
    try testing.expectEqual(0, writer.destroy());

    var store = try TorrentStore.open(fixture.path);
    defer store.close();
    try testing.expectEqualStrings("patched", (try store.load(fixture.arena.allocator(), hash(1))).name);
}

test "the writer ends and reports the loss if the disk stays full" {
    defer crash_vfs.disarm();
    crash_vfs.setFull(false);
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const writer = try TorrentStoreWriter.create(testing.allocator, try TorrentStore.open(fixture.path), quick);
    crash_vfs.setFull(true);
    _ = try writer.submit(add(simple(1)));
    _ = try writer.submit(add(simple(2)));
    try testing.expectEqual(2, writer.destroy());
}

test "a change that the database refuses does not stop the others" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const store = try TorrentStore.open(fixture.path);
    try fixture.sql("CREATE TRIGGER t BEFORE UPDATE ON torrents WHEN new.name = 'bad' BEGIN SELECT RAISE(ABORT, 'no'); END");
    const writer = try TorrentStoreWriter.create(testing.allocator, store, quick);
    var bad = simple(2);
    bad.name = "bad";
    const tickets = [_]u64{ try writer.submit(add(simple(1))), try writer.submit(add(bad)), try writer.submit(add(simple(3))) };
    waitWhileWaiting(writer, tickets[2]);
    try testing.expectEqual(.saved, writer.status(tickets[0]));
    try testing.expectEqual(.rejected, writer.status(tickets[1]));
    try testing.expectEqual(.saved, writer.status(tickets[2]));
    try testing.expectEqual(1, writer.destroy());
}

test "the writer refuses more changes than its memory limit" {
    defer crash_vfs.disarm();
    crash_vfs.setFull(false);
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const writer = try TorrentStoreWriter.create(testing.allocator, try TorrentStore.open(fixture.path), .{
        .backlog_bytes_max = 64 * 1024,
        .retry_delay_ms = 5,
    });
    crash_vfs.setFull(true);
    const accepted = for (0..100_000) |count| {
        _ = writer.submit(add(full)) catch |err| {
            try testing.expectEqual(error.StoreBacklogFull, err);
            break count;
        };
    } else return error.TestNoLimit;
    try testing.expect(accepted > 10);
    crash_vfs.setFull(false);
    try testing.expectEqual(0, writer.destroy());
}

test "categories, tags and bans are saved, and removing one takes it from the torrents" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    var store = try TorrentStore.open(fixture.path);
    defer store.close();
    const arena = fixture.arena.allocator();
    const category = full.category;
    try store.apply(&.{
        add(full),
        .{ .category_saved = .{ .name = category, .save_path = "/films" } },
        .{ .category_saved = .{ .name = "other", .save_path = "" } },
        .{ .tag_saved = full.tags[0] },
        .{ .tag_saved = "other" },
        .{ .bans = .{
            .addresses = &.{.{ .address = "10.0.0.1", .source = 0, .reason = null, .created_at = 5 }},
            .ranges = &.{.{ .start_addr = "10.1.0.0", .end_addr = "10.1.0.9", .source = 1, .created_at = 6 }},
        } },
    });
    try store.apply(&.{ .{ .category_removed = category }, .{ .tag_removed = full.tags[0] } });

    const torrent = try store.load(arena, full.info_hash);
    try testing.expectEqualStrings("", torrent.category);
    try testing.expectEqual(full.tags.len - 1, torrent.tags.len);
    var db = try ResumeDb.open(fixture.path);
    defer db.close();
    const categories = try db.loadCategories(arena);
    try testing.expectEqual(1, categories.len);
    try testing.expectEqualStrings("other", categories[0].name);
    try testing.expectEqual(1, (try db.loadGlobalTags(arena)).len);
    try testing.expectEqualStrings("10.0.0.1", (try db.loadBannedIps(arena))[0].address);
    try testing.expectEqualStrings("10.1.0.9", (try db.loadBannedRanges(arena))[0].end_addr);
}

test "places with suspect files are saved until the next boot" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena.allocator();
    const now: Change = .{ .suspect_added = .{ .info_hash = hash(1), .path = "/a", .boot_id = "now" } };
    {
        var store = try TorrentStore.open(fixture.path);
        defer store.close();
        // It need not be a torrent that exists.
        try store.apply(&.{
            now,
            .{ .suspect_added = .{ .info_hash = hash(1), .path = "/b", .boot_id = "now" } },
            .{ .suspect_added = .{ .info_hash = hash(2), .path = "/a", .boot_id = "before" } },
        });
        try testing.expectEqual(3, (try store.suspects(arena)).len);
        try store.apply(&.{ .{ .suspects_of_other_boots_removed = "now" }, .{ .suspect_removed = .{ .info_hash = hash(1), .path = "/b", .boot_id = "" } } });
    }
    var store = try TorrentStore.open(fixture.path);
    defer store.close();
    try testing.expectEqualDeep(&[_]store_mod.Suspect{now.suspect_added}, try store.suspects(arena));
}
