/// Minimal SQLite3 bindings for resume state persistence.
/// Links against system libsqlite3. Install libsqlite3-dev for headers,
/// or use these direct function declarations.
const std = @import("std");

pub const SQLITE_OK = 0;
pub const SQLITE_BUSY = 5;
pub const SQLITE_LOCKED = 6;
pub const SQLITE_NOMEM = 7;
pub const SQLITE_READONLY = 8;
pub const SQLITE_IOERR = 10;
pub const SQLITE_FULL = 13;
pub const SQLITE_CANTOPEN = 14;
pub const SQLITE_PROTOCOL = 15;
pub const SQLITE_ROW = 100;
pub const SQLITE_DONE = 101;
pub const SQLITE_OPEN_READWRITE = 0x00000002;
pub const SQLITE_OPEN_CREATE = 0x00000004;
pub const SQLITE_OPEN_FULLMUTEX = 0x00010000;

pub const SQLITE_INTEGER = 1;
pub const SQLITE_FLOAT = 2;
pub const SQLITE_TEXT = 3;
pub const SQLITE_BLOB = 4;

pub const Db = opaque {};
pub const Stmt = opaque {};
pub const Destructor = ?*align(1) const fn (?*anyopaque) callconv(.c) void;

pub extern "sqlite3" fn sqlite3_open_v2(
    filename: [*:0]const u8,
    ppDb: *?*Db,
    flags: c_int,
    zVfs: ?[*:0]const u8,
) c_int;

pub extern "sqlite3" fn sqlite3_close(db: *Db) c_int;

pub extern "sqlite3" fn sqlite3_exec(
    db: *Db,
    sql: [*:0]const u8,
    callback: ?*const fn (?*anyopaque, c_int, [*c][*c]u8, [*c][*c]u8) callconv(.c) c_int,
    arg: ?*anyopaque,
    errmsg: ?*?[*:0]u8,
) c_int;

pub extern "sqlite3" fn sqlite3_prepare_v2(
    db: *Db,
    sql: [*:0]const u8,
    nByte: c_int,
    ppStmt: *?*Stmt,
    pzTail: ?*?[*:0]const u8,
) c_int;

pub extern "sqlite3" fn sqlite3_step(stmt: *Stmt) c_int;
pub extern "sqlite3" fn sqlite3_finalize(stmt: *Stmt) c_int;
pub extern "sqlite3" fn sqlite3_reset(stmt: *Stmt) c_int;

pub extern "sqlite3" fn sqlite3_bind_blob(
    stmt: *Stmt,
    col: c_int,
    value: [*]const u8,
    n: c_int,
    destructor: Destructor,
) c_int;

pub extern "sqlite3" fn sqlite3_bind_int(stmt: *Stmt, col: c_int, value: c_int) c_int;
pub extern "sqlite3" fn sqlite3_bind_int64(stmt: *Stmt, col: c_int, value: i64) c_int;
pub extern "sqlite3" fn sqlite3_bind_double(stmt: *Stmt, col: c_int, value: f64) c_int;
pub extern "sqlite3" fn sqlite3_bind_null(stmt: *Stmt, col: c_int) c_int;

pub extern "sqlite3" fn sqlite3_column_int(stmt: *Stmt, col: c_int) c_int;
pub extern "sqlite3" fn sqlite3_column_int64(stmt: *Stmt, col: c_int) i64;
pub extern "sqlite3" fn sqlite3_column_double(stmt: *Stmt, col: c_int) f64;
pub extern "sqlite3" fn sqlite3_bind_text(
    stmt: *Stmt,
    col: c_int,
    value: [*]const u8,
    n: c_int,
    destructor: Destructor,
) c_int;

pub extern "sqlite3" fn sqlite3_column_blob(stmt: *Stmt, col: c_int) ?[*]const u8;
pub extern "sqlite3" fn sqlite3_column_bytes(stmt: *Stmt, col: c_int) c_int;
pub extern "sqlite3" fn sqlite3_column_text(stmt: *Stmt, col: c_int) ?[*:0]const u8;

pub extern "sqlite3" fn sqlite3_column_type(stmt: *Stmt, col: c_int) c_int;
pub extern "sqlite3" fn sqlite3_clear_bindings(stmt: *Stmt) c_int;
pub extern "sqlite3" fn sqlite3_busy_timeout(db: *Db, ms: c_int) c_int;

pub extern "sqlite3" fn sqlite3_errcode(db: *Db) c_int;
pub extern "sqlite3" fn sqlite3_errmsg(db: *Db) [*:0]const u8;
pub extern "sqlite3" fn sqlite3_free(ptr: ?*anyopaque) void;

/// SQLite's C API defines this as `(sqlite3_destructor_type)-1`, a sentinel
/// value that asks SQLite to copy the bytes before `sqlite3_bind_*` returns.
pub const SQLITE_TRANSIENT: Destructor = @ptrFromInt(@as(usize, std.math.maxInt(usize)));

pub const Error = error{
    /// The database cannot be used now: busy, disk full, an I/O error. The
    /// same call may work later.
    SqliteUnavailable,
    /// The call or the database is wrong. It would fail again.
    SqliteRejected,
};

/// `code` must not be a success.
pub fn errorOf(code: c_int) Error {
    std.debug.assert(code != SQLITE_OK);
    return switch (code & 0xff) {
        SQLITE_BUSY,
        SQLITE_LOCKED,
        SQLITE_NOMEM,
        SQLITE_READONLY,
        SQLITE_IOERR,
        SQLITE_FULL,
        SQLITE_CANTOPEN,
        SQLITE_PROTOCOL,
        => error.SqliteUnavailable,
        else => error.SqliteRejected,
    };
}

pub fn exec(db: *Db, sql: [*:0]const u8) Error!void {
    const code = sqlite3_exec(db, sql, null, null, null);
    if (code != SQLITE_OK) return errorOf(code);
}

/// The caller finalizes the statement.
pub fn prepare(db: *Db, sql: [*:0]const u8) Error!*Stmt {
    var stmt: ?*Stmt = null;
    const code = sqlite3_prepare_v2(db, sql, -1, &stmt, null);
    if (code != SQLITE_OK) return errorOf(code);
    return stmt.?;
}
