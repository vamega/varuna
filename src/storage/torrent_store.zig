//! The torrents of this daemon, kept in the resume DB so that they come back
//! after a restart.
//!
//! `apply` writes a list of changes in one transaction: after a crash all of
//! them are there, or none. `list` and `load` read torrents back one by one, so
//! that a damaged one does not hide the others.
//!
//! This is only storage. It knows nothing about sessions, and it does no file
//! I/O except on the database. Every call blocks, so the event-loop thread must
//! not make any; it hands changes to `TorrentStoreWriter`. A store belongs to
//! one thread at a time.

const std = @import("std");
const assert = std.debug.assert;
const sqlite = @import("sqlite3.zig");
const PieceSets = @import("piece_sets.zig").PieceSets;
const schema = @import("schema.zig");
const state_db = @import("state_db.zig");
const Bitfield = @import("../bitfield.zig").Bitfield;
const preferences = @import("../daemon/preferences.zig");
const ShareLimitAction = @import("../share_limit_action.zig").ShareLimitAction;

pub const InfoHash = [20]u8;
pub const TrackerOverride = state_db.TrackerOverride;
pub const TransferStats = state_db.TransferStats;

const log = @import("logging").scoped(.torrent_store);

/// What the user wants. A torrent that waits in the queue is `running`, and so
/// is one that an error stopped; see `Torrent.error_message`.
pub const RunState = enum(u8) { stopped = 0, running = 1, forced = 2 };
pub const MovePurpose = enum(u8) { move_to_final = 0, move_between_staging_roots = 1 };

pub const Source = union(enum) {
    /// The bytes of the .torrent file.
    metainfo: []const u8,
    /// The link, as long as the metadata has not arrived.
    magnet: []const u8,
};

/// All that is kept of a torrent, except its finished pieces and transfer
/// totals; see `loadPieces` and `loadTransferStats`.
///
/// Strings may hold any bytes: file names on Linux need not be UTF-8. Empty
/// means none.
pub const Torrent = struct {
    info_hash: InfoHash,
    source: Source,
    name: []const u8,
    save_path: []const u8,
    /// Configured location for incomplete data.
    download_path: []const u8 = "",
    /// Final destination while the data is staged at save_path.
    final_path: []const u8 = "",
    added_on: i64,
    /// 0 until the download is complete.
    completed_on: i64 = 0,
    run_state: RunState = .stopped,

    /// Set while the files move there. Some files may be there already, and
    /// `save_path` still names the old place. Repeating the move completes it.
    move_target: []const u8 = "",
    move_purpose: MovePurpose = .move_to_final,
    auto_tmm: bool = false,
    /// The error that stopped the torrent.
    error_message: []const u8 = "",
    /// The finished pieces in the resume DB cannot be trusted: the storage may
    /// have changed, or the user asked for a check that did not end.
    needs_recheck: bool = false,
    /// A bitfield of pieces that were written, but that no fsync covered. The
    /// resume DB does not list them.
    unverified_pieces: []const u8 = "",
    /// A bitfield of the finished pieces that were never compared with their
    /// hashes, see `src/io/unchecked_pieces.zig`. Before `files_created`: the
    /// first start need not check the files.
    unchecked_pieces: []const u8 = "",
    /// The files were created once. If they are missing now, the disk is
    /// missing, and creating them again would start a second download.
    files_created: bool = false,

    sequential_download: bool = false,
    first_last_piece_prio: bool = false,
    super_seeding: bool = false,
    /// One byte per file: 0 skip, 1 normal, 6 high, 7 maximum. Empty means that
    /// all are normal.
    file_priorities: []const u8 = "",
    /// Seconds, at the last stop.
    seeding_time: i64 = 0,
    /// Monotonic seconds while running, at the last stop.
    active_time: i64 = 0,
    /// Monotonic seconds while seeding without payload upload, at the last stop.
    inactive_seeding_time: i64 = 0,
    last_activity: i64 = 0,
    /// Wall-clock seconds, or 0 for never.
    dht_searched_on: i64 = 0,

    category: []const u8 = "",
    tags: []const []const u8 = &.{},
    dl_limit: u64 = 0,
    ul_limit: u64 = 0,
    ratio_limit: f64 = -2,
    seeding_time_limit: i64 = -2,
    inactive_seeding_time_limit: i64 = -2,
    share_limit_action: ShareLimitAction = .default,
    trackers: []const TrackerOverride = &.{},

    /// Whether some data may exist only in the page cache, so that a check must
    /// read from the disk. The cache survives a restart of the daemon.
    pub fn mustBypassPageCache(self: Torrent) bool {
        return self.needs_recheck or self.unverified_pieces.len > 0 or self.error_message.len > 0;
    }
};

/// New values for some fields of a torrent. null keeps the old value.
pub const Patch = struct {
    /// The metadata of a magnet link has arrived.
    metainfo: ?[]const u8 = null,

    name: ?[]const u8 = null,
    save_path: ?[]const u8 = null,
    download_path: ?[]const u8 = null,
    final_path: ?[]const u8 = null,
    move_target: ?[]const u8 = null,
    move_purpose: ?MovePurpose = null,
    auto_tmm: ?bool = null,
    run_state: ?RunState = null,
    error_message: ?[]const u8 = null,
    needs_recheck: ?bool = null,
    unverified_pieces: ?[]const u8 = null,
    unchecked_pieces: ?[]const u8 = null,
    files_created: ?bool = null,
    sequential_download: ?bool = null,
    first_last_piece_prio: ?bool = null,
    super_seeding: ?bool = null,
    file_priorities: ?[]const u8 = null,
    seeding_time: ?i64 = null,
    active_time: ?i64 = null,
    inactive_seeding_time: ?i64 = null,
    last_activity: ?i64 = null,
    dht_searched_on: ?i64 = null,

    category: ?[]const u8 = null,
    /// Replaces all tags.
    tags: ?[]const []const u8 = null,
    dl_limit: ?u64 = null,
    ul_limit: ?u64 = null,
    ratio_limit: ?f64 = null,
    seeding_time_limit: ?i64 = null,
    inactive_seeding_time_limit: ?i64 = null,
    share_limit_action: ?ShareLimitAction = null,
    completed_on: ?i64 = null,
    /// Replaces all tracker changes.
    trackers: ?[]const TrackerOverride = null,
};

/// The fields that are columns of `torrents` and can change. They have the same
/// name in the table, in `Torrent` and in `Patch`.
const columns = [_][:0]const u8{
    "name",                "save_path",             "move_target",           "run_state",
    "error_message",       "needs_recheck",         "files_created",         "unverified_pieces",
    "sequential_download", "first_last_piece_prio", "super_seeding",         "file_priorities",
    "seeding_time",        "active_time",           "inactive_seeding_time", "last_activity",
    "dht_searched_on",     "unchecked_pieces",      "download_path",         "final_path",
    "auto_tmm",            "move_purpose",
};

fn isBlob(comptime column: []const u8) bool {
    return std.mem.endsWith(u8, column, "_pieces") or std.mem.eql(u8, column, "file_priorities");
}

/// A change to a torrent that does not exist has no effect. A piece that ends
/// after its torrent was removed must not leave a trace, because a torrent that
/// is added again trusts the finished pieces it finds.
pub const Change = union(enum) {
    /// Replaces a torrent with the same info-hash.
    add: Add,
    update: Update,
    remove: Remove,
    /// The files of a removed torrent are gone.
    deletion_done: Deletion,
    deletion_selection: struct { deletion: Deletion, exclusive_paths: []const u8 },
    move_in_queue: MoveInQueue,
    swap_in_queue: [2]InfoHash,
    /// These pieces are finished and on the disk.
    pieces_added: Pieces,
    /// A check ended: exactly these pieces are finished, and nothing is in
    /// doubt any more.
    pieces_checked: Pieces,
    transfer_stats: Stats,
    dht_searches: []const Search,
    suspect_added: Suspect,
    /// Of this torrent and path, whatever the boot.
    suspect_removed: Suspect,
    /// Keeps those with this boot ID.
    suspects_of_other_boots_removed: []const u8,

    /// The lists below are not about one torrent.
    category_saved: state_db.SavedCategory,
    /// Also takes it from all torrents.
    category_removed: []const u8,
    /// One writer ticket even when a rejected batch is retried individually.
    category_policy: struct { name: []const u8, replacement: ?state_db.SavedCategory, freeze: []const InfoHash },
    tag_saved: []const u8,
    /// Also takes it from all torrents.
    tag_removed: []const u8,
    /// Replaces all bans.
    bans: Bans,
    ban_added: state_db.SavedBannedIp,
    preferences: Preferences,

    pub const Add = struct { torrent: Torrent, top_of_queue: bool = false };
    pub const Update = struct { info_hash: InfoHash, patch: Patch };
    pub const Remove = struct {
        info_hash: InfoHash,
        delete_files: bool = false,
        /// NUL-delimited relative paths selected before the torrent was removed.
        /// A null selection is a deletion from before file ownership checks.
        exclusive_paths: ?[]const u8 = null,
    };
    /// The same torrent may have been removed in several folders.
    pub const Deletion = struct { info_hash: InfoHash, save_path: []const u8 };
    pub const MoveInQueue = struct { info_hash: InfoHash, to: enum { top, bottom } };
    pub const Pieces = struct { info_hash: InfoHash, pieces: []const u32 };
    pub const Stats = struct { info_hash: InfoHash, totals: TransferStats };
    pub const Search = struct { info_hash: InfoHash, time: i64 };
    pub const Bans = struct {
        addresses: []const state_db.SavedBannedIp,
        ranges: []const state_db.SavedBannedRange,
    };
    pub const Preferences = struct {
        rows: []const preferences.Row,
        freeze: []const InfoHash = &.{},
        bans: ?Bans = null,
    };
};

/// Files that may be better in memory than on the disk, all at or below `path`.
/// See `src/daemon/suspect_files.zig`.
pub const Suspect = struct {
    info_hash: InfoHash,
    path: []const u8,
    boot_id: []const u8,
};

/// The files of a removed torrent that are still to be deleted.
pub const PendingDeletion = struct {
    info_hash: InfoHash,
    save_path: []const u8,
    metainfo: []const u8,
    exclusive_paths: ?[]const u8 = null,
};

/// What can be read of a torrent that `load` refuses. Empty means unknown.
pub const Remains = struct {
    source: ?Source = null,
    name: []const u8 = "",
    save_path: []const u8 = "",
    category: []const u8 = "",
    tags: []const []const u8 = &.{},
    added_on: i64 = 0,
    /// The files may be in two places.
    may_be_moving: bool = true,
};

pub const LoadError = error{ TorrentNotFound, TorrentDamaged, OutOfMemory } || sqlite.Error;

pub const TorrentStore = struct {
    db: *sqlite.Db,
    statements: std.EnumArray(Query, *sqlite.Stmt),
    finished: PieceSets,
    /// After `error.TorrentDamaged`: the field that was wrong.
    damaged_field: []const u8 = "",
    /// See `failureText`.
    failure: struct { buffer: [160]u8 = undefined, len: usize = 0, disk_full: bool = false } = .{},

    /// Creates or upgrades the database if necessary.
    pub fn open(path: [*:0]const u8) !TorrentStore {
        const db = try schema.open(path);
        errdefer _ = sqlite.sqlite3_close(db);
        // Files are deleted and moved after a commit. It must hold even if the
        // power fails, and distributions differ in the default.
        try sqlite.exec(db, "PRAGMA synchronous=FULL");

        var statements = std.EnumArray(Query, *sqlite.Stmt).initUndefined();
        var prepared: usize = 0;
        errdefer for (std.enums.values(Query)[0..prepared]) |query| {
            _ = sqlite.sqlite3_finalize(statements.get(query));
        };
        for (std.enums.values(Query)) |query| {
            statements.set(query, try sqlite.prepare(db, query.sql()));
            prepared += 1;
        }
        return .{ .db = db, .statements = statements, .finished = try .init(db) };
    }

    pub fn close(self: *TorrentStore) void {
        for (self.statements.values) |stmt| _ = sqlite.sqlite3_finalize(stmt);
        self.finished.deinit();
        _ = sqlite.sqlite3_close(self.db);
        self.* = undefined;
    }

    // ── Reading ───────────────────────────────────────────

    /// The arena owns the preference values, if any.
    pub fn loadPreferences(self: *TorrentStore, arena: std.mem.Allocator) !preferences.Update {
        var update: preferences.Update = .{};
        const rows = self.begin(.load_preferences, .{});
        defer rows.end();
        while (try rows.next()) {
            const key = rows.blob(0);
            preferences.decode(arena, &update, .{ .key = key, .json = rows.blob(1) }) catch |err| {
                log.err("cannot load saved preference", .{ .preference = key, .reason = err });
                return err;
            };
        }
        return update;
    }

    /// The info-hashes of all torrents, first in the queue first.
    pub fn list(self: *TorrentStore, allocator: std.mem.Allocator) ![]InfoHash {
        var result: std.ArrayList(InfoHash) = .empty;
        errdefer result.deinit(allocator);
        const rows = self.begin(.list, .{});
        defer rows.end();
        while (try rows.next()) {
            const key = rows.blob(0);
            if (key.len != 20) {
                log.warn("skipped damaged info hash", .{ .bytes = key.len });
                continue;
            }
            try result.append(allocator, key[0..20].*);
        }
        return result.toOwnedSlice(allocator);
    }

    /// Read one torrent. `arena` owns all memory of the result.
    ///
    /// The metainfo is not parsed. The caller does that anyway, and must
    /// compare the info-hash.
    pub fn load(self: *TorrentStore, arena: std.mem.Allocator, info_hash: InfoHash) LoadError!Torrent {
        self.damaged_field = "";
        var torrent = try self.loadRow(arena, info_hash);
        try self.loadLimits(&torrent);

        {
            const rows = self.begin(.load_category, .{info_hash});
            defer rows.end();
            if (try rows.next()) torrent.category = try arena.dupe(u8, try self.column(rows, 0, []const u8, "category"));
        }

        var tags: std.ArrayList([]const u8) = .empty;
        {
            const rows = self.begin(.load_tags, .{info_hash});
            defer rows.end();
            while (try rows.next()) try tags.append(arena, try arena.dupe(u8, try self.column(rows, 0, []const u8, "tags")));
        }
        torrent.tags = tags.items;

        var trackers: std.ArrayList(TrackerOverride) = .empty;
        const rows = self.begin(.load_trackers, .{info_hash});
        defer rows.end();
        while (try rows.next()) try trackers.append(arena, .{
            .url = try arena.dupe(u8, try self.column(rows, 0, []const u8, "trackers")),
            .tier = try self.column(rows, 1, u32, "trackers"),
            .action = try arena.dupe(u8, try self.column(rows, 2, []const u8, "trackers")),
            .orig_url = if (rows.isNull(3)) null else try arena.dupe(u8, try self.column(rows, 3, []const u8, "trackers")),
        });
        torrent.trackers = trackers.items;
        return torrent;
    }

    /// Read what is readable of a torrent. Errors only leave gaps.
    pub fn loadRemains(self: *TorrentStore, arena: std.mem.Allocator, info_hash: InfoHash) Remains {
        var remains: Remains = .{};
        self.loadRemainsOf(arena, info_hash, &remains) catch |err| {
            log.warn("cannot read part of torrent row", .{ .info_hash = std.fmt.bytesToHex(info_hash, .lower), .reason = err });
        };
        return remains;
    }

    fn loadRemainsOf(self: *TorrentStore, arena: std.mem.Allocator, info_hash: InfoHash, remains: *Remains) !void {
        var magnet: []const u8 = "";
        {
            const rows = self.begin(.load_remains, .{info_hash});
            defer rows.end();
            if (!try rows.next()) return;
            remains.added_on = self.column(rows, 0, i64, "") catch 0;
            magnet = try arena.dupe(u8, self.column(rows, 1, []const u8, "") catch "");
            remains.name = try arena.dupe(u8, self.column(rows, 2, []const u8, "") catch "");
            const save_path = self.column(rows, 3, []const u8, "") catch "";
            if (std.mem.findScalar(u8, save_path, 0) == null) remains.save_path = try arena.dupe(u8, save_path);
            remains.may_be_moving = if (self.column(rows, 4, []const u8, "")) |target| target.len > 0 else |_| true;
        }
        {
            const rows = self.begin(.load_category, .{info_hash});
            defer rows.end();
            if (try rows.next()) remains.category = try arena.dupe(u8, self.column(rows, 0, []const u8, "") catch "");
        }
        {
            var tags: std.ArrayList([]const u8) = .empty;
            const rows = self.begin(.load_tags, .{info_hash});
            defer rows.end();
            while (try rows.next()) try tags.append(arena, try arena.dupe(u8, self.column(rows, 0, []const u8, "") catch continue));
            remains.tags = tags.items;
        }
        if (magnet.len > 0) {
            remains.source = .{ .magnet = magnet };
            return;
        }
        const rows = self.begin(.load_metainfo, .{info_hash});
        defer rows.end();
        if (!try rows.next()) return;
        const bytes = (self.column(rows, 0, Blob, "") catch return).bytes;
        if (bytes.len > 0) remains.source = .{ .metainfo = try arena.dupe(u8, bytes) };
    }

    fn loadRow(self: *TorrentStore, arena: std.mem.Allocator, info_hash: InfoHash) LoadError!Torrent {
        const rows = self.begin(.load_torrent, .{info_hash});
        defer rows.end();
        if (!try rows.next()) return error.TorrentNotFound;

        const magnet = try self.column(rows, 1, []const u8, "magnet");
        var torrent: Torrent = .{
            .info_hash = info_hash,
            .added_on = try self.column(rows, 0, i64, "added_on"),
            .source = if (!rows.isNull(2))
                .{ .metainfo = try arena.dupe(u8, (try self.column(rows, 2, Blob, "metainfo")).bytes) }
            else
                .{ .magnet = try arena.dupe(u8, magnet) },
            .name = undefined,
            .save_path = undefined,
        };
        const source_len = switch (torrent.source) {
            inline else => |bytes| bytes.len,
        };
        if (source_len == 0) return self.damaged("metainfo");

        inline for (columns, 3..) |name, index| {
            const field = &@field(torrent, name);
            field.* = if (comptime isBlob(name))
                try arena.dupe(u8, (try self.column(rows, index, Blob, name)).bytes)
            else if (@TypeOf(field.*) == []const u8)
                try arena.dupe(u8, try self.column(rows, index, []const u8, name))
            else
                try self.column(rows, index, @TypeOf(field.*), name);
        }
        for ([_][]const u8{ torrent.save_path, torrent.move_target, torrent.download_path, torrent.final_path }) |path| {
            if (std.mem.findScalar(u8, path, 0) != null) return self.damaged("save_path");
        }
        if (torrent.save_path.len == 0) return self.damaged("save_path");
        for (torrent.file_priorities) |priority| {
            if (priority > 7) return self.damaged("file_priorities");
        }
        return torrent;
    }

    fn loadLimits(self: *TorrentStore, torrent: *Torrent) LoadError!void {
        {
            const rows = self.begin(.load_rate_limits, .{torrent.info_hash});
            defer rows.end();
            if (try rows.next()) {
                torrent.dl_limit = try self.column(rows, 0, u64, "dl_limit");
                torrent.ul_limit = try self.column(rows, 1, u64, "ul_limit");
            }
        }
        const rows = self.begin(.load_share_limits, .{torrent.info_hash});
        defer rows.end();
        if (try rows.next()) {
            torrent.ratio_limit = try self.column(rows, 0, f64, "ratio_limit");
            torrent.seeding_time_limit = try self.column(rows, 1, i64, "seeding_time_limit");
            torrent.completed_on = try self.column(rows, 2, i64, "completed_on");
            torrent.inactive_seeding_time_limit = try self.column(rows, 3, i64, "inactive_seeding_time_limit");
            torrent.share_limit_action = try self.column(rows, 4, ShareLimitAction, "share_limit_action");
        }
    }

    /// Set the finished pieces of a torrent in `pieces`. Returns their number.
    pub fn loadPieces(self: *TorrentStore, info_hash: InfoHash, pieces: *Bitfield) sqlite.Error!u32 {
        _ = try self.finished.load(&info_hash, pieces);
        return pieces.count;
    }

    pub fn loadTransferStats(self: *TorrentStore, info_hash: InfoHash) sqlite.Error!TransferStats {
        const rows = self.begin(.load_stats, .{info_hash});
        defer rows.end();
        if (!try rows.next()) return .{};
        return .{
            .total_uploaded = std.math.cast(u64, rows.int(0)) orelse 0,
            .total_downloaded = std.math.cast(u64, rows.int(1)) orelse 0,
            .total_wasted = std.math.cast(u64, rows.int(2)) orelse 0,
        };
    }

    /// Removed torrents whose files were to be deleted when the daemon ended.
    /// The caller deletes them and then applies `deletion_done`.
    pub fn pendingDeletions(self: *TorrentStore, arena: std.mem.Allocator) ![]PendingDeletion {
        var result: std.ArrayList(PendingDeletion) = .empty;
        const rows = self.begin(.pending_deletions, .{});
        defer rows.end();
        while (try rows.next()) {
            const key = rows.blob(1);
            const save_path = rows.blob(2);
            if (key.len != 20 or save_path.len == 0) {
                log.warn("kept files because removal row is damaged", .{ .row_id = rows.int(0) });
                continue;
            }
            try result.append(arena, .{
                .info_hash = key[0..20].*,
                .save_path = try arena.dupe(u8, save_path),
                .metainfo = try arena.dupe(u8, rows.blob(3)),
                .exclusive_paths = if (rows.isNull(4)) null else try arena.dupe(u8, rows.blob(4)),
            });
        }
        return result.items;
    }

    pub fn suspects(self: *TorrentStore, arena: std.mem.Allocator) ![]Suspect {
        var result: std.ArrayList(Suspect) = .empty;
        const rows = self.begin(.suspects, .{});
        defer rows.end();
        while (try rows.next()) {
            const key = rows.blob(0);
            if (key.len != 20) continue;
            try result.append(arena, .{
                .info_hash = key[0..20].*,
                .path = try arena.dupe(u8, rows.blob(1)),
                .boot_id = try arena.dupe(u8, rows.blob(2)),
            });
        }
        return result.items;
    }

    fn damaged(self: *TorrentStore, field: []const u8) error{TorrentDamaged} {
        self.damaged_field = field;
        return error.TorrentDamaged;
    }

    /// A column that must have the type T. SQLite itself accepts any value in
    /// any column.
    fn column(self: *TorrentStore, rows: Rows, index: c_int, comptime T: type, field: []const u8) error{TorrentDamaged}!T {
        const found = sqlite.sqlite3_column_type(rows.stmt, index);
        const wanted: c_int = switch (T) {
            []const u8 => sqlite.SQLITE_TEXT,
            Blob => sqlite.SQLITE_BLOB,
            f64 => sqlite.SQLITE_FLOAT,
            else => sqlite.SQLITE_INTEGER,
        };
        if (found != wanted) return self.damaged(field);
        return switch (T) {
            []const u8 => rows.blob(index),
            Blob => .{ .bytes = rows.blob(index) },
            f64 => sqlite.sqlite3_column_double(rows.stmt, index),
            bool => switch (rows.int(index)) {
                0 => false,
                1 => true,
                else => self.damaged(field),
            },
            RunState, MovePurpose => std.enums.fromInt(T, rows.int(index)) orelse self.damaged(field),
            ShareLimitAction => std.enums.fromInt(ShareLimitAction, rows.int(index)) orelse self.damaged(field),
            i64, u64, u32 => std.math.cast(T, rows.int(index)) orelse self.damaged(field),
            else => comptime unreachable,
        };
    }

    // ── Writing ───────────────────────────────────────────

    /// Write all changes, in order, in one transaction. After an error nothing
    /// is written. After `error.SqliteUnavailable` the same call may succeed
    /// later.
    pub fn apply(self: *TorrentStore, changes: []const Change) sqlite.Error!void {
        self.failure.len = 0;
        self.failure.disk_full = false;
        self.applyAll(changes) catch |err| {
            // The rollback replaces the message, so keep it.
            const message = std.mem.span(sqlite.sqlite3_errmsg(self.db));
            self.failure.len = @min(message.len, self.failure.buffer.len);
            @memcpy(self.failure.buffer[0..self.failure.len], message[0..self.failure.len]);
            self.failure.disk_full = sqlite.sqlite3_errcode(self.db) & 0xff == sqlite.SQLITE_FULL;
            // SQLite may have rolled back already; then this fails harmlessly.
            sqlite.exec(self.db, "ROLLBACK") catch {};
            return err;
        };
    }

    /// Import and maintenance tools can stream one logical batch while keeping
    /// large source metainfo buffers short-lived. The caller must roll back
    /// after any failed `applyChange` or `commitBatch`.
    pub fn beginBatch(self: *TorrentStore) sqlite.Error!void {
        try sqlite.exec(self.db, "BEGIN IMMEDIATE");
    }

    pub fn applyChange(self: *TorrentStore, change: Change) sqlite.Error!void {
        try self.applyOne(change);
    }

    pub fn commitBatch(self: *TorrentStore) sqlite.Error!void {
        try sqlite.exec(self.db, "COMMIT");
    }

    pub fn rollbackBatch(self: *TorrentStore) void {
        sqlite.exec(self.db, "ROLLBACK") catch {};
    }

    /// Associates the daemon's v1/truncated key with the full BEP 52 hash.
    pub fn saveInfoHashV2(self: *TorrentStore, info_hash: InfoHash, hash: [32]u8) sqlite.Error!void {
        try self.run(.save_v2_hash, .{ info_hash, Blob{ .bytes = &hash } });
    }

    /// A v2 hash can identify a hybrid torrent whose canonical key is its
    /// unrelated v1 hash, so checking only the primary key is insufficient.
    pub fn hasTorrentIdentity(self: *TorrentStore, info_hash: InfoHash, info_hash_v2: ?[32]u8) sqlite.Error!bool {
        if (try self.exists(info_hash)) return true;
        const hash = info_hash_v2 orelse return false;
        const stmt = try sqlite.prepare(self.db, "SELECT 1 FROM info_hash_v2 WHERE info_hash_v2 = ?1 LIMIT 1");
        defer _ = sqlite.sqlite3_finalize(stmt);
        const bind_code = sqlite.sqlite3_bind_blob(stmt, 1, &hash, hash.len, sqlite.SQLITE_TRANSIENT);
        if (bind_code != sqlite.SQLITE_OK) return sqlite.errorOf(bind_code);
        const code = sqlite.sqlite3_step(stmt);
        return switch (code) {
            sqlite.SQLITE_ROW => true,
            sqlite.SQLITE_DONE => false,
            else => sqlite.errorOf(code),
        };
    }

    /// Why the last `apply` failed, in the words of SQLite.
    pub fn failureText(self: *const TorrentStore) []const u8 {
        return self.failure.buffer[0..self.failure.len];
    }

    fn applyAll(self: *TorrentStore, changes: []const Change) sqlite.Error!void {
        try sqlite.exec(self.db, "BEGIN IMMEDIATE");
        for (changes) |change| try self.applyOne(change);
        try sqlite.exec(self.db, "COMMIT");
    }

    fn applyOne(self: *TorrentStore, change: Change) sqlite.Error!void {
        switch (change) {
            .add => |a| try self.addTorrent(a.torrent, a.top_of_queue),
            .update => |u| if (try self.exists(u.info_hash)) try self.patchTorrent(u.info_hash, u.patch),
            .remove => |r| try self.removeTorrent(r.info_hash, r.delete_files, r.exclusive_paths),
            .deletion_selection => |d| try self.run(.set_deletion_selection, .{
                d.deletion.info_hash, Text{ .bytes = d.deletion.save_path }, Blob{ .bytes = d.exclusive_paths },
            }),
            .deletion_done => |d| try self.run(.delete_deletion, .{ d.info_hash, Text{ .bytes = d.save_path } }),
            .move_in_queue => |m| try self.run(switch (m.to) {
                .top => .queue_top,
                .bottom => .queue_bottom,
            }, .{m.info_hash}),
            .swap_in_queue => |pair| try self.swapInQueue(pair[0], pair[1]),
            .pieces_added => |p| if (try self.exists(p.info_hash)) try self.finished.add(&p.info_hash, p.pieces),
            .pieces_checked => |p| if (try self.exists(p.info_hash)) {
                try self.finished.clear(&p.info_hash);
                try self.finished.add(&p.info_hash, p.pieces);
                try self.patchTorrent(p.info_hash, .{ .needs_recheck = false, .unverified_pieces = "", .unchecked_pieces = "" });
            },
            .transfer_stats => |s| if (try self.exists(s.info_hash)) try self.run(.set_stats, .{
                s.info_hash, s.totals.total_uploaded, s.totals.total_downloaded, s.totals.total_wasted,
            }),
            .dht_searches => |searches| for (searches) |s| try self.run(.set_dht_search, .{ s.info_hash, s.time }),
            .suspect_added => |s| try self.run(.add_suspect, .{ s.info_hash, Text{ .bytes = s.path }, Text{ .bytes = s.boot_id } }),
            .suspect_removed => |s| try self.run(.delete_suspect, .{ s.info_hash, Text{ .bytes = s.path } }),
            .suspects_of_other_boots_removed => |boot_id| try self.run(.delete_old_suspects, .{Text{ .bytes = boot_id }}),
            .category_policy => |policy| {
                if (policy.replacement) |c|
                    try self.applyOne(.{ .category_saved = c })
                else
                    try self.applyOne(.{ .category_removed = policy.name });
                for (policy.freeze) |hash| try self.run(.freeze, .{hash});
            },
            .category_saved => |c| try self.run(.save_category, .{
                Text{ .bytes = c.name },                                                           Text{ .bytes = c.save_path },
                @as(i64, switch (c.download_path) {
                    .inherit => 0,
                    .disabled => 1,
                    .enabled => 2,
                }),
                Text{ .bytes = if (c.download_path == .enabled) c.download_path.enabled else "" }, c.ratio_limit,
                c.seeding_time_limit,                                                              c.inactive_seeding_time_limit,
                c.share_limit_action,                                                              @as(i64, @backingInt(c.share_limits_mode)),
            }),
            .category_removed => |name| {
                try self.run(.remove_category, .{Text{ .bytes = name }});
                try self.run(.clear_category, .{Text{ .bytes = name }});
            },
            .tag_saved => |tag| try self.run(.save_tag, .{Text{ .bytes = tag }}),
            .tag_removed => |tag| {
                try self.run(.remove_tag, .{Text{ .bytes = tag }});
                try self.run(.clear_tag, .{Text{ .bytes = tag }});
            },
            .bans => |bans| try self.replaceBans(bans),
            .ban_added => |ban| try self.addBan(ban),
            .preferences => |patch| {
                for (patch.rows) |row| try self.run(.save_preference, .{ Text{ .bytes = row.key }, Blob{ .bytes = row.json } });
                if (patch.bans) |bans| try self.replaceBans(bans);
                for (patch.freeze) |hash| try self.run(.freeze, .{hash});
            },
        }
    }

    fn addTorrent(self: *TorrentStore, torrent: Torrent, top_of_queue: bool) sqlite.Error!void {
        assert(torrent.save_path.len > 0);
        try self.run(.delete_torrent, .{torrent.info_hash});
        try self.run(.delete_metainfo, .{torrent.info_hash});
        // Pieces of an earlier life of this torrent. Its files may be gone or
        // elsewhere, so only a check can say what is there.
        try self.finished.clear(&torrent.info_hash);
        // The files belong to this torrent now.
        try self.run(.delete_deletions, .{torrent.info_hash});

        const magnet: []const u8 = switch (torrent.source) {
            .magnet => |uri| uri,
            .metainfo => "",
        };
        try self.run(if (top_of_queue) .insert_top else .insert_bottom, .{
            torrent.info_hash, torrent.added_on, Text{ .bytes = magnet },
        });

        var patch: Patch = .{};
        if (torrent.source == .metainfo) patch.metainfo = torrent.source.metainfo;
        inline for (columns) |name| @field(patch, name) = @field(torrent, name);
        // A varuna before this table kept these for a torrent that the user had
        // to add again after a restart. Its values hold unless there are others.
        const default: Torrent = .{ .info_hash = undefined, .source = undefined, .name = "", .save_path = "", .added_on = 0 };
        if (torrent.category.len > 0) patch.category = torrent.category;
        if (torrent.tags.len > 0) patch.tags = torrent.tags;
        if (torrent.trackers.len > 0) patch.trackers = torrent.trackers;
        inline for (.{ "dl_limit", "ul_limit", "ratio_limit", "seeding_time_limit", "inactive_seeding_time_limit", "share_limit_action", "completed_on" }) |name| {
            if (@field(torrent, name) != @field(default, name)) @field(patch, name) = @field(torrent, name);
        }
        try self.patchTorrent(torrent.info_hash, patch);
    }

    fn patchTorrent(self: *TorrentStore, info_hash: InfoHash, patch: Patch) sqlite.Error!void {
        if (patch.save_path) |path| assert(path.len > 0);
        const stmt = self.statement(.update);
        try bind(stmt, 1, info_hash);
        inline for (columns, 2..) |name, index| {
            const value = @field(patch, name);
            if (@TypeOf(value) == ?[]const u8) {
                if (value) |bytes| {
                    try bind(stmt, index, if (comptime isBlob(name)) Blob{ .bytes = bytes } else Text{ .bytes = bytes });
                }
            } else try bind(stmt, index, value);
        }
        try finish(stmt);

        if (patch.metainfo) |bytes| {
            assert(bytes.len > 0);
            try self.run(.set_metainfo, .{ info_hash, Blob{ .bytes = bytes } });
            try self.run(.clear_magnet, .{info_hash});
        }
        if (patch.category) |category| {
            if (category.len == 0)
                try self.run(.delete_category, .{info_hash})
            else
                try self.run(.set_category, .{ info_hash, Text{ .bytes = category } });
        }
        if (patch.tags) |tags| {
            try self.run(.delete_tags, .{info_hash});
            for (tags) |tag| try self.run(.add_tag, .{ info_hash, Text{ .bytes = tag } });
        }
        if (patch.dl_limit != null or patch.ul_limit != null) {
            try self.run(.set_rate_limits, .{ info_hash, patch.dl_limit, patch.ul_limit });
        }
        if (patch.ratio_limit != null or patch.seeding_time_limit != null or
            patch.inactive_seeding_time_limit != null or patch.share_limit_action != null or patch.completed_on != null)
        {
            try self.run(.set_share_limits, .{
                info_hash,
                patch.ratio_limit,
                patch.seeding_time_limit,
                patch.completed_on,
                patch.inactive_seeding_time_limit,
                patch.share_limit_action,
            });
        }
        if (patch.trackers) |trackers| {
            try self.run(.delete_trackers, .{info_hash});
            for (trackers) |t| try self.run(.add_tracker, .{
                info_hash,
                Text{ .bytes = t.url },
                @as(i64, t.tier),
                Text{ .bytes = t.action },
                if (t.orig_url) |url| Text{ .bytes = url } else null,
            });
        }
    }

    fn removeTorrent(self: *TorrentStore, info_hash: InfoHash, delete_files: bool, exclusive_paths: ?[]const u8) sqlite.Error!void {
        // A magnet link without metadata has no files, and no row to copy.
        if (delete_files) try self.run(.add_deletion, .{ info_hash, if (exclusive_paths) |paths| Blob{ .bytes = paths } else null });
        inline for (.{
            .delete_torrent,     .delete_metainfo,     .delete_stats,   .delete_tags,     .delete_category,
            .delete_rate_limits, .delete_share_limits, .delete_v2_hash, .delete_trackers,
        }) |query| try self.run(query, .{info_hash});
        try self.finished.clear(&info_hash);
        const hex = std.fmt.bytesToHex(info_hash, .lower);
        try self.run(.delete_queue_position, .{Text{ .bytes = &hex }});
    }

    fn replaceBans(self: *TorrentStore, bans: Change.Bans) sqlite.Error!void {
        try self.run(.clear_banned_addresses, .{});
        try self.run(.clear_banned_ranges, .{});
        for (bans.addresses) |ban| try self.addBan(ban);
        for (bans.ranges) |ban| try self.run(.ban_range, .{
            Text{ .bytes = ban.start_addr }, Text{ .bytes = ban.end_addr }, @as(i64, ban.source), ban.created_at,
        });
    }

    fn addBan(self: *TorrentStore, ban: state_db.SavedBannedIp) sqlite.Error!void {
        try self.run(.ban_address, .{
            Text{ .bytes = ban.address },
            @as(i64, ban.source),
            if (ban.reason) |reason| Text{ .bytes = reason } else null,
            ban.created_at,
        });
    }

    fn swapInQueue(self: *TorrentStore, a: InfoHash, b: InfoHash) sqlite.Error!void {
        const rank_a = try self.queueRank(a) orelse return;
        const rank_b = try self.queueRank(b) orelse return;
        try self.run(.set_rank, .{ a, rank_b });
        try self.run(.set_rank, .{ b, rank_a });
    }

    fn queueRank(self: *TorrentStore, info_hash: InfoHash) sqlite.Error!?i64 {
        const rows = self.begin(.rank, .{info_hash});
        defer rows.end();
        return if (try rows.next()) rows.int(0) else null;
    }

    fn exists(self: *TorrentStore, info_hash: InfoHash) sqlite.Error!bool {
        return try self.queueRank(info_hash) != null;
    }

    // ── Statements ────────────────────────────────────────

    fn statement(self: *TorrentStore, query: Query) *sqlite.Stmt {
        const stmt = self.statements.get(query);
        _ = sqlite.sqlite3_reset(stmt);
        _ = sqlite.sqlite3_clear_bindings(stmt);
        return stmt;
    }

    fn run(self: *TorrentStore, query: Query, arguments: anytype) sqlite.Error!void {
        const stmt = self.statement(query);
        inline for (arguments, 1..) |argument, index| try bind(stmt, index, argument);
        try finish(stmt);
    }

    /// The caller must call `end`. A bind can fail only for want of memory or
    /// for a value over SQLite's limit of a billion bytes; `next` then reports it.
    fn begin(self: *TorrentStore, query: Query, arguments: anytype) Rows {
        const stmt = self.statement(query);
        var bound: sqlite.Error!void = {};
        inline for (arguments, 1..) |argument, index| bind(stmt, index, argument) catch |err| {
            bound = err;
        };
        return .{ .stmt = stmt, .bound = bound };
    }
};

fn finish(stmt: *sqlite.Stmt) sqlite.Error!void {
    const code = sqlite.sqlite3_step(stmt);
    // An open statement would keep the transaction from ending.
    _ = sqlite.sqlite3_reset(stmt);
    if (code != sqlite.SQLITE_DONE) return sqlite.errorOf(code);
}

const Text = struct { bytes: []const u8 };
const Blob = struct { bytes: []const u8 };

/// A null leaves the parameter NULL.
fn bind(stmt: *sqlite.Stmt, index: c_int, value: anytype) sqlite.Error!void {
    const T = @TypeOf(value);
    if (@typeInfo(T) == .optional) {
        if (value) |v| return bind(stmt, index, v);
        return;
    }
    const code = switch (T) {
        InfoHash => sqlite.sqlite3_bind_blob(stmt, index, &value, value.len, sqlite.SQLITE_TRANSIENT),
        Text => sqlite.sqlite3_bind_text(stmt, index, value.bytes.ptr, try length(value.bytes), sqlite.SQLITE_TRANSIENT),
        Blob => sqlite.sqlite3_bind_blob(stmt, index, value.bytes.ptr, try length(value.bytes), sqlite.SQLITE_TRANSIENT),
        f64 => sqlite.sqlite3_bind_double(stmt, index, value),
        bool => sqlite.sqlite3_bind_int(stmt, index, @intFromBool(value)),
        RunState, MovePurpose => sqlite.sqlite3_bind_int(stmt, index, @backingInt(value)),
        ShareLimitAction => sqlite.sqlite3_bind_int(stmt, index, @backingInt(value)),
        // SQLite has no unsigned type. No limit or total comes near the end.
        i64, u64 => sqlite.sqlite3_bind_int64(stmt, index, std.math.cast(i64, value) orelse std.math.maxInt(i64)),
        @TypeOf(null) => sqlite.SQLITE_OK,
        else => @compileError("cannot bind " ++ @typeName(T)),
    };
    if (code != sqlite.SQLITE_OK) return sqlite.errorOf(code);
}

fn length(bytes: []const u8) sqlite.Error!c_int {
    return std.math.cast(c_int, bytes.len) orelse error.SqliteRejected;
}

/// The result of a query. Bytes are valid until the next call of `next`.
const Rows = struct {
    stmt: *sqlite.Stmt,
    bound: sqlite.Error!void,

    fn next(self: Rows) sqlite.Error!bool {
        try self.bound;
        const code = sqlite.sqlite3_step(self.stmt);
        return switch (code) {
            sqlite.SQLITE_ROW => true,
            sqlite.SQLITE_DONE => false,
            else => sqlite.errorOf(code),
        };
    }

    fn end(self: Rows) void {
        _ = sqlite.sqlite3_reset(self.stmt);
    }

    fn isNull(self: Rows, index: c_int) bool {
        return sqlite.sqlite3_column_type(self.stmt, index) == 5;
    }

    fn int(self: Rows, index: c_int) i64 {
        return sqlite.sqlite3_column_int64(self.stmt, index);
    }

    /// Also for text. SQLite returns no pointer for zero bytes.
    fn blob(self: Rows, index: c_int) []const u8 {
        const bytes = sqlite.sqlite3_column_blob(self.stmt, index) orelse return "";
        return bytes[0..@intCast(sqlite.sqlite3_column_bytes(self.stmt, index))];
    }
};

const Query = enum {
    load_preferences,
    save_preference,
    list,
    load_torrent,
    load_remains,
    load_metainfo,
    load_category,
    load_tags,
    load_rate_limits,
    load_share_limits,
    load_trackers,
    load_stats,
    pending_deletions,
    suspects,
    rank,
    insert_top,
    insert_bottom,
    update,
    clear_magnet,
    set_metainfo,
    set_rank,
    queue_top,
    queue_bottom,
    set_category,
    add_tag,
    set_rate_limits,
    set_share_limits,
    add_tracker,
    set_stats,
    save_v2_hash,
    set_dht_search,
    add_deletion,
    set_deletion_selection,
    delete_deletion,
    delete_deletions,
    add_suspect,
    delete_suspect,
    delete_old_suspects,
    delete_torrent,
    delete_metainfo,
    delete_stats,
    delete_tags,
    delete_category,
    delete_rate_limits,
    delete_share_limits,
    delete_v2_hash,
    delete_trackers,
    delete_queue_position,
    save_category,
    freeze,
    remove_category,
    clear_category,
    save_tag,
    remove_tag,
    clear_tag,
    clear_banned_addresses,
    clear_banned_ranges,
    ban_address,
    ban_range,

    fn sql(query: Query) [*:0]const u8 {
        return switch (query) {
            .load_preferences => "SELECT key, value FROM daemon_preferences",
            .save_preference => "INSERT INTO daemon_preferences (key, value) VALUES (?1, ?2) ON CONFLICT (key) DO UPDATE SET value = excluded.value",
            .list => "SELECT info_hash FROM torrents ORDER BY queue_rank, info_hash",
            .load_torrent => "SELECT added_on, magnet, bytes" ++ column_list ++
                " FROM torrents LEFT JOIN torrent_metainfo USING (info_hash) WHERE info_hash = ?1",
            .load_remains => "SELECT added_on, magnet, name, save_path, move_target FROM torrents WHERE info_hash = ?1",
            .load_metainfo => "SELECT bytes FROM torrent_metainfo WHERE info_hash = ?1",
            .load_category => "SELECT category FROM torrent_categories WHERE info_hash = ?1",
            .load_tags => "SELECT tag FROM torrent_tags WHERE info_hash = ?1 ORDER BY tag",
            .load_rate_limits => "SELECT dl_limit, ul_limit FROM rate_limits WHERE info_hash = ?1",
            .load_share_limits => "SELECT ratio_limit, seeding_time_limit, completion_on, inactive_seeding_time_limit, share_limit_action FROM share_limits WHERE info_hash = ?1",
            .load_trackers => "SELECT url, tier, action, orig_url FROM tracker_overrides WHERE info_hash = ?1 ORDER BY tier, url",
            .load_stats => "SELECT total_uploaded, total_downloaded, total_wasted FROM transfer_stats WHERE info_hash = ?1",
            .pending_deletions => "SELECT id, info_hash, save_path, metainfo, exclusive_paths FROM pending_deletions ORDER BY id",
            .suspects => "SELECT info_hash, path, boot_id FROM suspect_files ORDER BY info_hash, path",
            .rank => "SELECT queue_rank FROM torrents WHERE info_hash = ?1",

            // Only the order of the ranks counts. Gaps are fine, and adding or
            // moving a torrent changes one row.
            .insert_top => insert ++ "(SELECT COALESCE(MIN(queue_rank) - 1, 0) FROM torrents))",
            .insert_bottom => insert ++ "(SELECT COALESCE(MAX(queue_rank) + 1, 0) FROM torrents))",
            .queue_top => "UPDATE torrents SET queue_rank = (SELECT MIN(queue_rank) - 1 FROM torrents) WHERE info_hash = ?1",
            .queue_bottom => "UPDATE torrents SET queue_rank = (SELECT MAX(queue_rank) + 1 FROM torrents) WHERE info_hash = ?1",
            .set_rank => "UPDATE torrents SET queue_rank = ?2 WHERE info_hash = ?1",

            .update => "UPDATE torrents SET " ++ assignments ++ " WHERE info_hash = ?1",
            .clear_magnet => "UPDATE torrents SET magnet = '' WHERE info_hash = ?1",
            .set_metainfo => "INSERT OR REPLACE INTO torrent_metainfo (info_hash, bytes) VALUES (?1, ?2)",
            .set_category => "INSERT OR REPLACE INTO torrent_categories (info_hash, category) VALUES (?1, ?2)",
            .add_tag => "INSERT OR IGNORE INTO torrent_tags (info_hash, tag) VALUES (?1, ?2)",
            .set_rate_limits => "INSERT INTO rate_limits (info_hash, dl_limit, ul_limit) " ++
                "VALUES (?1, COALESCE(?2, 0), COALESCE(?3, 0)) ON CONFLICT (info_hash) DO UPDATE SET " ++
                "dl_limit = COALESCE(?2, dl_limit), ul_limit = COALESCE(?3, ul_limit)",
            .set_share_limits => "INSERT INTO share_limits (info_hash, ratio_limit, seeding_time_limit, completion_on, inactive_seeding_time_limit, share_limit_action) " ++
                "VALUES (?1, COALESCE(?2, -2.0), COALESCE(?3, -2), COALESCE(?4, 0), COALESCE(?5, -2), COALESCE(?6, 0)) " ++
                "ON CONFLICT (info_hash) DO UPDATE SET ratio_limit = COALESCE(?2, ratio_limit), " ++
                "seeding_time_limit = COALESCE(?3, seeding_time_limit), completion_on = COALESCE(?4, completion_on), " ++
                "inactive_seeding_time_limit = COALESCE(?5, inactive_seeding_time_limit), " ++
                "share_limit_action = COALESCE(?6, share_limit_action)",
            .add_tracker => "INSERT OR REPLACE INTO tracker_overrides (info_hash, url, tier, action, orig_url) VALUES (?1, ?2, ?3, ?4, ?5)",
            .freeze => "UPDATE torrents SET auto_tmm = 0 WHERE info_hash = ?1",
            .save_category => "INSERT OR REPLACE INTO categories (name, save_path, download_path_mode, download_path, ratio_limit, seeding_time_limit, inactive_seeding_time_limit, share_limit_action, share_limits_mode) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9)",
            .remove_category => "DELETE FROM categories WHERE name = ?1",
            .clear_category => "DELETE FROM torrent_categories WHERE category = ?1",
            .save_tag => "INSERT OR IGNORE INTO global_tags (name) VALUES (?1)",
            .remove_tag => "DELETE FROM global_tags WHERE name = ?1",
            .clear_tag => "DELETE FROM torrent_tags WHERE tag = ?1",
            .clear_banned_addresses => "DELETE FROM banned_ips",
            .clear_banned_ranges => "DELETE FROM banned_ranges",
            .ban_address => "INSERT OR REPLACE INTO banned_ips (address, source, reason, created_at) VALUES (?1, ?2, ?3, ?4)",
            .ban_range => "INSERT INTO banned_ranges (start_addr, end_addr, source, created_at) VALUES (?1, ?2, ?3, ?4)",
            .set_stats => "INSERT OR REPLACE INTO transfer_stats (info_hash, total_uploaded, total_downloaded, total_wasted) VALUES (?1, ?2, ?3, ?4)",
            .save_v2_hash => "INSERT INTO info_hash_v2 (info_hash, info_hash_v2) VALUES (?1, ?2) ON CONFLICT(info_hash) DO UPDATE SET info_hash_v2 = excluded.info_hash_v2",

            .set_dht_search => "UPDATE torrents SET dht_searched_on = ?2 WHERE info_hash = ?1",

            .add_deletion => "INSERT INTO pending_deletions (info_hash, save_path, metainfo, exclusive_paths) SELECT info_hash, save_path, bytes, ?2 " ++
                "FROM torrents JOIN torrent_metainfo USING (info_hash) WHERE info_hash = ?1",
            .delete_deletion => "DELETE FROM pending_deletions WHERE info_hash = ?1 AND save_path = ?2",
            .set_deletion_selection => "UPDATE pending_deletions SET exclusive_paths = ?3 WHERE info_hash = ?1 AND save_path = ?2",
            .delete_deletions => "DELETE FROM pending_deletions WHERE info_hash = ?1",
            .add_suspect => "INSERT OR REPLACE INTO suspect_files (info_hash, path, boot_id) VALUES (?1, ?2, ?3)",
            .delete_suspect => "DELETE FROM suspect_files WHERE info_hash = ?1 AND path = ?2",
            .delete_old_suspects => "DELETE FROM suspect_files WHERE boot_id <> ?1",
            .delete_torrent => "DELETE FROM torrents WHERE info_hash = ?1",
            .delete_metainfo => "DELETE FROM torrent_metainfo WHERE info_hash = ?1",
            .delete_stats => "DELETE FROM transfer_stats WHERE info_hash = ?1",
            .delete_tags => "DELETE FROM torrent_tags WHERE info_hash = ?1",
            .delete_category => "DELETE FROM torrent_categories WHERE info_hash = ?1",
            .delete_rate_limits => "DELETE FROM rate_limits WHERE info_hash = ?1",
            .delete_share_limits => "DELETE FROM share_limits WHERE info_hash = ?1",
            .delete_v2_hash => "DELETE FROM info_hash_v2 WHERE info_hash = ?1",
            .delete_trackers => "DELETE FROM tracker_overrides WHERE info_hash = ?1",
            .delete_queue_position => "DELETE FROM queue_positions WHERE info_hash_hex = ?1",
        };
    }

    const insert = "INSERT INTO torrents (info_hash, added_on, magnet, name, save_path, queue_rank) VALUES (?1, ?2, ?3, '', '', ";

    const column_list = blk: {
        var text: []const u8 = "";
        for (columns) |name| text = text ++ ", " ++ name;
        break :blk text;
    };

    const assignments = blk: {
        var text: []const u8 = "";
        for (columns, 2..) |name, index| {
            const separator = if (index == 2) "" else ", ";
            text = text ++ std.fmt.comptimePrint("{s}{s} = COALESCE(?{d}, {s})", .{ separator, name, index, name });
        }
        break :blk text;
    };
};
