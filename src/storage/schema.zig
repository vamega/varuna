//! The tables of the resume DB, and how to open a database that an older or a
//! newer varuna made.
//!
//! The version is SQLite's `user_version`. 0 is a new file, or one from before
//! versions existed; both get every table. A change that an older varuna could
//! not live with needs a new version and a step in `upgrade`.

const std = @import("std");
const piece_sets = @import("piece_sets.zig");
const sqlite = @import("sqlite3.zig");

pub const version = 9;

/// Several connections write to this file. Without a timeout, a write that
/// meets another one fails at once, and the caller loses it.
const busy_timeout_ms = 5000;

/// Open the database, and create or upgrade its tables.
/// `error.SqliteSchemaTooNew` means that a newer varuna made it; nothing has
/// been written to it then.
pub fn open(path: [*:0]const u8) !*sqlite.Db {
    var handle: ?*sqlite.Db = null;
    const flags = sqlite.SQLITE_OPEN_READWRITE | sqlite.SQLITE_OPEN_CREATE | sqlite.SQLITE_OPEN_FULLMUTEX;
    const opened = sqlite.sqlite3_open_v2(path, &handle, flags, null);
    const db = handle orelse return error.SqliteOpenFailed;
    errdefer _ = sqlite.sqlite3_close(db);
    if (opened != sqlite.SQLITE_OK) return error.SqliteOpenFailed;
    _ = sqlite.sqlite3_busy_timeout(db, busy_timeout_ms);

    if (try supportedVersion(db) == version) return db;

    // The journal mode stays in the file. It cannot change in a transaction.
    sqlite.exec(db, "PRAGMA journal_mode=wal") catch return error.SqlitePragmaFailed;
    try upgrade(db);
    // Give back the space of what the upgrade dropped. Without it, as on a full
    // disk, SQLite uses that space for new rows.
    sqlite.exec(db, "VACUUM") catch {};
    return db;
}

fn supportedVersion(db: *sqlite.Db) !i64 {
    const stmt = sqlite.prepare(db, "PRAGMA user_version") catch return error.SqliteSchemaFailed;
    defer _ = sqlite.sqlite3_finalize(stmt);
    if (sqlite.sqlite3_step(stmt) != sqlite.SQLITE_ROW) return error.SqliteSchemaFailed;
    const found = sqlite.sqlite3_column_int64(stmt, 0);
    if (found < 0 or found > version) return error.SqliteSchemaTooNew;
    return found;
}

/// One transaction, so that a crash leaves the old version or the new one.
fn upgrade(db: *sqlite.Db) !void {
    sqlite.exec(db, "BEGIN IMMEDIATE") catch return error.SqliteSchemaFailed;
    errdefer sqlite.exec(db, "ROLLBACK") catch {};

    // Another connection may have done it while this one waited.
    const found = try supportedVersion(db);
    if (found < 1) {
        for (tables) |sql| sqlite.exec(db, sql) catch return error.SqliteSchemaFailed;
        try addWastedColumn(db);
    }
    if (found < 2) {
        sqlite.exec(db, piece_sets.table) catch return error.SqliteSchemaFailed;
        piece_sets.takeOver(db) catch return error.SqliteSchemaFailed;
    }
    if (found < 3) {
        sqlite.exec(db, "ALTER TABLE torrents ADD COLUMN dht_searched_on INTEGER NOT NULL DEFAULT 0") catch return error.SqliteSchemaFailed;
    }
    if (found < 4) sqlite.exec(db, suspect_files) catch return error.SqliteSchemaFailed;
    if (found < 5) {
        sqlite.exec(db, "ALTER TABLE torrents ADD COLUMN unchecked_pieces BLOB NOT NULL DEFAULT x''") catch return error.SqliteSchemaFailed;
    }
    if (found < 6) {
        sqlite.exec(db, "ALTER TABLE torrents ADD COLUMN download_path TEXT NOT NULL DEFAULT ''") catch return error.SqliteSchemaFailed;
        sqlite.exec(db, "ALTER TABLE torrents ADD COLUMN final_path TEXT NOT NULL DEFAULT ''") catch return error.SqliteSchemaFailed;
        sqlite.exec(db, "ALTER TABLE pending_deletions ADD COLUMN exclusive_paths BLOB") catch return error.SqliteSchemaFailed;
        sqlite.exec(db, daemon_preferences) catch return error.SqliteSchemaFailed;
    }
    if (found < 7) {
        sqlite.exec(db, "ALTER TABLE torrents ADD COLUMN active_time INTEGER NOT NULL DEFAULT 0") catch return error.SqliteSchemaFailed;
        // Seeding is a subset of active time. Older databases only stored the
        // seeding time; keep it as the lower bound of the new counter.
        sqlite.exec(db, "UPDATE torrents SET active_time = seeding_time WHERE active_time < seeding_time") catch return error.SqliteSchemaFailed;
    }
    if (found < 8) {
        sqlite.exec(db, "ALTER TABLE torrents ADD COLUMN inactive_seeding_time INTEGER NOT NULL DEFAULT 0") catch return error.SqliteSchemaFailed;
        sqlite.exec(db, "ALTER TABLE share_limits ADD COLUMN inactive_seeding_time_limit INTEGER NOT NULL DEFAULT -2") catch return error.SqliteSchemaFailed;
        sqlite.exec(db, "ALTER TABLE share_limits ADD COLUMN share_limit_action INTEGER NOT NULL DEFAULT 0") catch return error.SqliteSchemaFailed;
    }
    if (found < 9) {
        sqlite.exec(db,
            \\ALTER TABLE torrents ADD COLUMN auto_tmm INTEGER NOT NULL DEFAULT 0;
            \\ALTER TABLE torrents ADD COLUMN move_purpose INTEGER NOT NULL DEFAULT 0;
            \\ALTER TABLE categories ADD COLUMN download_path_mode INTEGER NOT NULL DEFAULT 0;
            \\ALTER TABLE categories ADD COLUMN download_path TEXT NOT NULL DEFAULT '';
            \\ALTER TABLE categories ADD COLUMN ratio_limit REAL NOT NULL DEFAULT -2;
            \\ALTER TABLE categories ADD COLUMN seeding_time_limit INTEGER NOT NULL DEFAULT -2;
            \\ALTER TABLE categories ADD COLUMN inactive_seeding_time_limit INTEGER NOT NULL DEFAULT -2;
            \\ALTER TABLE categories ADD COLUMN share_limit_action INTEGER NOT NULL DEFAULT 0;
            \\ALTER TABLE categories ADD COLUMN share_limits_mode INTEGER NOT NULL DEFAULT 0;
        ) catch return error.SqliteSchemaFailed;
    }
    comptime std.debug.assert(version == 9);
    sqlite.exec(db, "PRAGMA user_version = 9") catch return error.SqliteSchemaFailed;
    sqlite.exec(db, "COMMIT") catch return error.SqliteSchemaFailed;
}

/// Early databases have a `transfer_stats` table without this column.
fn addWastedColumn(db: *sqlite.Db) !void {
    sqlite.exec(db, "ALTER TABLE transfer_stats ADD COLUMN total_wasted INTEGER NOT NULL DEFAULT 0") catch {
        const message = std.mem.span(sqlite.sqlite3_errmsg(db));
        if (std.mem.find(u8, message, "duplicate column name") == null) return error.SqliteSchemaFailed;
    };
}

/// See `src/daemon/suspect_files.zig`.
const suspect_files =
    \\CREATE TABLE suspect_files (
    \\  info_hash BLOB NOT NULL,
    \\  path TEXT NOT NULL,
    \\  boot_id TEXT NOT NULL,
    \\  PRIMARY KEY (info_hash, path)
    \\)
;

/// Sparse persisted overrides to the administrator's TOML.
const daemon_preferences =
    \\CREATE TABLE daemon_preferences (
    \\  key TEXT PRIMARY KEY NOT NULL,
    \\  value BLOB NOT NULL
    \\)
;

/// The tables of version 1.
const tables = [_][*:0]const u8{
    \\CREATE TABLE IF NOT EXISTS pieces (
    \\  info_hash BLOB NOT NULL,
    \\  piece_index INTEGER NOT NULL,
    \\  completed_at INTEGER NOT NULL DEFAULT (strftime('%s','now')),
    \\  PRIMARY KEY (info_hash, piece_index)
    \\)
    ,
    \\CREATE TABLE IF NOT EXISTS transfer_stats (
    \\  info_hash BLOB NOT NULL PRIMARY KEY,
    \\  total_uploaded INTEGER NOT NULL DEFAULT 0,
    \\  total_downloaded INTEGER NOT NULL DEFAULT 0,
    \\  total_wasted INTEGER NOT NULL DEFAULT 0
    \\)
    ,
    \\CREATE TABLE IF NOT EXISTS categories (
    \\  name TEXT PRIMARY KEY,
    \\  save_path TEXT NOT NULL DEFAULT ''
    \\)
    ,
    \\CREATE TABLE IF NOT EXISTS torrent_categories (
    \\  info_hash BLOB NOT NULL,
    \\  category TEXT NOT NULL,
    \\  PRIMARY KEY (info_hash)
    \\)
    ,
    \\CREATE TABLE IF NOT EXISTS torrent_tags (
    \\  info_hash BLOB NOT NULL,
    \\  tag TEXT NOT NULL,
    \\  PRIMARY KEY (info_hash, tag)
    \\)
    ,
    \\CREATE TABLE IF NOT EXISTS rate_limits (
    \\  info_hash BLOB NOT NULL PRIMARY KEY,
    \\  dl_limit INTEGER NOT NULL DEFAULT 0,
    \\  ul_limit INTEGER NOT NULL DEFAULT 0
    \\)
    ,
    \\CREATE TABLE IF NOT EXISTS global_tags (
    \\  name TEXT PRIMARY KEY
    \\)
    ,
    // BEP 52: the 32-byte v2 info-hash of a hybrid torrent.
    \\CREATE TABLE IF NOT EXISTS info_hash_v2 (
    \\  info_hash BLOB NOT NULL PRIMARY KEY,
    \\  info_hash_v2 BLOB NOT NULL
    \\)
    ,
    \\CREATE TABLE IF NOT EXISTS tracker_overrides (
    \\  info_hash BLOB NOT NULL,
    \\  url TEXT NOT NULL,
    \\  tier INTEGER NOT NULL DEFAULT 0,
    \\  action TEXT NOT NULL DEFAULT 'add',
    \\  orig_url TEXT,
    \\  PRIMARY KEY (info_hash, url)
    \\)
    ,
    \\CREATE TABLE IF NOT EXISTS banned_ips (
    \\  address TEXT NOT NULL PRIMARY KEY,
    \\  source INTEGER NOT NULL DEFAULT 0,
    \\  reason TEXT,
    \\  created_at INTEGER NOT NULL DEFAULT (strftime('%s','now'))
    \\)
    ,
    \\CREATE TABLE IF NOT EXISTS banned_ranges (
    \\  id INTEGER PRIMARY KEY AUTOINCREMENT,
    \\  start_addr TEXT NOT NULL,
    \\  end_addr TEXT NOT NULL,
    \\  source INTEGER NOT NULL DEFAULT 0,
    \\  created_at INTEGER NOT NULL DEFAULT (strftime('%s','now'))
    \\)
    ,
    \\CREATE TABLE IF NOT EXISTS share_limits (
    \\  info_hash BLOB NOT NULL PRIMARY KEY,
    \\  ratio_limit REAL NOT NULL DEFAULT -2.0,
    \\  seeding_time_limit INTEGER NOT NULL DEFAULT -2,
    \\  completion_on INTEGER NOT NULL DEFAULT 0
    \\)
    ,
    \\CREATE TABLE IF NOT EXISTS ipfilter_config (
    \\  id INTEGER PRIMARY KEY CHECK (id = 1),
    \\  path TEXT,
    \\  enabled INTEGER NOT NULL DEFAULT 0,
    \\  rule_count INTEGER NOT NULL DEFAULT 0
    \\)
    ,
    \\CREATE TABLE IF NOT EXISTS queue_positions (
    \\  info_hash_hex TEXT NOT NULL PRIMARY KEY,
    \\  position INTEGER NOT NULL
    \\)
    ,
    // The torrents of this daemon. A torrent exists if it has a row here. The
    // tables above that have an info_hash hold more of its state, and may have
    // rows for a torrent that a varuna without this table knew.
    //
    // `magnet` is empty if there is a row in torrent_metainfo. Text and blob
    // columns are empty rather than NULL, so that NULL can mean "keep" in an
    // update.
    \\CREATE TABLE IF NOT EXISTS torrents (
    \\  info_hash BLOB NOT NULL PRIMARY KEY,
    \\  queue_rank INTEGER NOT NULL,
    \\  added_on INTEGER NOT NULL,
    \\  magnet TEXT NOT NULL,
    \\  name TEXT NOT NULL,
    \\  save_path TEXT NOT NULL,
    \\  move_target TEXT NOT NULL DEFAULT '',
    \\  run_state INTEGER NOT NULL DEFAULT 0,
    \\  error_message TEXT NOT NULL DEFAULT '',
    \\  needs_recheck INTEGER NOT NULL DEFAULT 0,
    \\  unverified_pieces BLOB NOT NULL DEFAULT x'',
    \\  files_created INTEGER NOT NULL DEFAULT 0,
    \\  sequential_download INTEGER NOT NULL DEFAULT 0,
    \\  first_last_piece_prio INTEGER NOT NULL DEFAULT 0,
    \\  super_seeding INTEGER NOT NULL DEFAULT 0,
    \\  file_priorities BLOB NOT NULL DEFAULT x'',
    \\  seeding_time INTEGER NOT NULL DEFAULT 0,
    \\  last_activity INTEGER NOT NULL DEFAULT 0
    \\)
    ,
    \\CREATE INDEX IF NOT EXISTS torrents_queue ON torrents (queue_rank)
    ,
    // Apart from `torrents`, because SQLite rewrites a whole row for every
    // update, and a .torrent file can have megabytes.
    \\CREATE TABLE IF NOT EXISTS torrent_metainfo (
    \\  info_hash BLOB NOT NULL PRIMARY KEY,
    \\  bytes BLOB NOT NULL
    \\)
    ,
    // Removed torrents whose files are not deleted yet.
    \\CREATE TABLE IF NOT EXISTS pending_deletions (
    \\  id INTEGER PRIMARY KEY AUTOINCREMENT,
    \\  info_hash BLOB NOT NULL,
    \\  save_path TEXT NOT NULL,
    \\  metainfo BLOB NOT NULL
    \\)
    ,
};
