//! The finished pieces of each torrent, as bits in the table `piece_sets`.
//!
//! A row holds the pieces from `first_piece` on, `row_pieces` of them, in the bit
//! order of the peer protocol and without the zeros at the end. So one more
//! piece rewrites at most 512 bytes, however large the torrent is.

const std = @import("std");
const assert = std.debug.assert;
const sqlite = @import("sqlite3.zig");
const Bitfield = @import("../bitfield.zig").Bitfield;

const row_bytes = 512;
const row_pieces = row_bytes * 8;

pub const table =
    \\CREATE TABLE piece_sets (
    \\  info_hash BLOB NOT NULL,
    \\  first_piece INTEGER NOT NULL,
    \\  bits BLOB NOT NULL,
    \\  PRIMARY KEY (info_hash, first_piece)
    \\) WITHOUT ROWID
;

pub const PieceSets = struct {
    statements: std.EnumArray(Query, *sqlite.Stmt),

    const Query = enum {
        all,
        one,
        put,
        clear,

        fn sql(query: Query) [*:0]const u8 {
            return switch (query) {
                .all => "SELECT first_piece, bits FROM piece_sets WHERE info_hash = ?1",
                .one => "SELECT bits FROM piece_sets WHERE info_hash = ?1 AND first_piece = ?2",
                .put => "INSERT OR REPLACE INTO piece_sets (info_hash, first_piece, bits) VALUES (?1, ?2, ?3)",
                .clear => "DELETE FROM piece_sets WHERE info_hash = ?1",
            };
        }
    };

    /// The caller calls `deinit` before it closes the database.
    pub fn init(db: *sqlite.Db) sqlite.Error!PieceSets {
        var statements = std.EnumArray(Query, *sqlite.Stmt).initUndefined();
        var prepared: usize = 0;
        errdefer for (std.enums.values(Query)[0..prepared]) |query| {
            _ = sqlite.sqlite3_finalize(statements.get(query));
        };
        for (std.enums.values(Query)) |query| {
            statements.set(query, try sqlite.prepare(db, query.sql()));
            prepared += 1;
        }
        return .{ .statements = statements };
    }

    pub fn deinit(self: *PieceSets) void {
        for (self.statements.values) |stmt| _ = sqlite.sqlite3_finalize(stmt);
        self.* = undefined;
    }

    /// Call it in a transaction.
    pub fn add(self: *PieceSets, info_hash: *const [20]u8, pieces: []const u32) sqlite.Error!void {
        var row: Row = .{};
        for (pieces) |piece| try self.addTo(&row, info_hash, piece);
        try self.save(&row, info_hash);
    }

    /// As `add`, but piece by piece: the pieces wait in `row` until one belongs
    /// to another row, or until `save`.
    pub fn addTo(self: *PieceSets, row: *Row, info_hash: *const [20]u8, piece: u32) sqlite.Error!void {
        const first = piece - piece % row_pieces;
        if (row.first_piece != first) {
            try self.save(row, info_hash);
            try self.read(row, info_hash, first);
        }
        const offset = piece - first;
        row.bits[offset / 8] |= @as(u8, 0x80) >> @intCast(offset % 8);
        row.changed = true;
    }

    pub fn save(self: *PieceSets, row: *Row, info_hash: *const [20]u8) sqlite.Error!void {
        if (!row.changed) return;
        const bits = std.mem.trimEnd(u8, &row.bits, "\x00");
        assert(bits.len > 0);
        const stmt = try self.begin(.put, info_hash);
        defer end(stmt);
        try check(sqlite.sqlite3_bind_int64(stmt, 2, row.first_piece.?));
        try check(sqlite.sqlite3_bind_blob(stmt, 3, bits.ptr, @intCast(bits.len), sqlite.SQLITE_TRANSIENT));
        const code = sqlite.sqlite3_step(stmt);
        if (code != sqlite.SQLITE_DONE) return sqlite.errorOf(code);
        row.changed = false;
    }

    /// Set the finished pieces in `pieces`, and return how many the database has.
    /// One beyond the end of `pieces` is damage, and is left out: a piece less is
    /// only downloaded again.
    pub fn load(self: *PieceSets, info_hash: *const [20]u8, pieces: *Bitfield) sqlite.Error!u32 {
        const stmt = try self.begin(.all, info_hash);
        defer end(stmt);
        var count: u32 = 0;
        while (true) {
            const code = sqlite.sqlite3_step(stmt);
            if (code == sqlite.SQLITE_DONE) return count;
            if (code != sqlite.SQLITE_ROW) return sqlite.errorOf(code);
            const first = std.math.cast(u32, sqlite.sqlite3_column_int64(stmt, 0)) orelse continue;
            for (columnBits(stmt, 1), 0..) |byte, index| {
                var left = byte;
                while (left != 0) {
                    const bit = @clz(left);
                    left &= ~(@as(u8, 0x80) >> @intCast(bit));
                    pieces.set(std.math.add(u32, first, @intCast(index * 8 + bit)) catch break) catch break;
                    count += 1;
                }
            }
        }
    }

    pub fn clear(self: *PieceSets, info_hash: *const [20]u8) sqlite.Error!void {
        const stmt = try self.begin(.clear, info_hash);
        defer end(stmt);
        const code = sqlite.sqlite3_step(stmt);
        if (code != sqlite.SQLITE_DONE) return sqlite.errorOf(code);
    }

    fn read(self: *PieceSets, row: *Row, info_hash: *const [20]u8, first: u32) sqlite.Error!void {
        row.* = .{ .first_piece = first };
        const stmt = try self.begin(.one, info_hash);
        defer end(stmt);
        try check(sqlite.sqlite3_bind_int64(stmt, 2, first));
        const code = sqlite.sqlite3_step(stmt);
        if (code == sqlite.SQLITE_DONE) return;
        if (code != sqlite.SQLITE_ROW) return sqlite.errorOf(code);
        const bits = columnBits(stmt, 0);
        const count = @min(bits.len, row_bytes);
        @memcpy(row.bits[0..count], bits[0..count]);
    }

    fn begin(self: *PieceSets, query: Query, info_hash: *const [20]u8) sqlite.Error!*sqlite.Stmt {
        const stmt = self.statements.get(query);
        try check(sqlite.sqlite3_bind_blob(stmt, 1, info_hash, info_hash.len, sqlite.SQLITE_TRANSIENT));
        return stmt;
    }
};

pub const Row = struct {
    first_piece: ?u32 = null,
    bits: [row_bytes]u8 = @splat(0),
    changed: bool = false,
};

/// A statement that is not reset would keep its transaction open.
fn end(stmt: *sqlite.Stmt) void {
    _ = sqlite.sqlite3_reset(stmt);
}

fn check(code: c_int) sqlite.Error!void {
    if (code != sqlite.SQLITE_OK) return sqlite.errorOf(code);
}

fn columnBits(stmt: *sqlite.Stmt, column: c_int) []const u8 {
    const bytes = sqlite.sqlite3_column_blob(stmt, column) orelse return "";
    return bytes[0..@intCast(sqlite.sqlite3_column_bytes(stmt, column))];
}

/// Move the rows of the table `pieces`, which had one for each piece. The caller
/// has a transaction.
pub fn takeOver(db: *sqlite.Db) sqlite.Error!void {
    {
        var sets = try PieceSets.init(db);
        defer sets.deinit();
        const old = try sqlite.prepare(db, "SELECT info_hash, piece_index FROM pieces ORDER BY info_hash, piece_index");
        defer _ = sqlite.sqlite3_finalize(old);
        var row: Row = .{};
        var info_hash: [20]u8 = @splat(0);
        while (true) {
            const code = sqlite.sqlite3_step(old);
            if (code == sqlite.SQLITE_DONE) break;
            if (code != sqlite.SQLITE_ROW) return sqlite.errorOf(code);
            const key = columnBits(old, 0);
            const piece = std.math.cast(u32, sqlite.sqlite3_column_int64(old, 1)) orelse continue;
            if (key.len != info_hash.len) continue;
            if (!std.mem.eql(u8, key, &info_hash)) {
                try sets.save(&row, &info_hash);
                row = .{};
                info_hash = key[0..20].*;
            }
            try sets.addTo(&row, &info_hash, piece);
        }
        try sets.save(&row, &info_hash);
    }
    try sqlite.exec(db, "DROP TABLE pieces");
}

test "pieces come back from any row, in any order" {
    const testing = std.testing;
    var handle: ?*sqlite.Db = null;
    try testing.expectEqual(sqlite.SQLITE_OK, sqlite.sqlite3_open_v2(":memory:", &handle, sqlite.SQLITE_OPEN_READWRITE, null));
    const db = handle.?;
    defer _ = sqlite.sqlite3_close(db);
    try sqlite.exec(db, table);
    var sets = try PieceSets.init(db);
    defer sets.deinit();

    const count = 3 * row_pieces + 5;
    var expected = try Bitfield.init(testing.allocator, count);
    defer expected.deinit(testing.allocator);
    var random = std.Random.DefaultPrng.init(1);
    const one: [20]u8 = @splat(1);
    const other: [20]u8 = @splat(2);
    try sets.add(&other, &.{ 0, count - 1 });
    for (0..40) |_| {
        var pieces: [60]u32 = undefined;
        for (&pieces) |*piece| {
            piece.* = random.random().uintLessThan(u32, count);
            try expected.set(piece.*);
        }
        try sets.add(&one, &pieces);
        var found = try Bitfield.init(testing.allocator, count);
        defer found.deinit(testing.allocator);
        _ = try sets.load(&one, &found);
        try testing.expectEqualSlices(u8, expected.bits, found.bits);
        try testing.expectEqual(expected.count, found.count);
    }
    // Pieces that the torrent does not have are left out.
    var short = try Bitfield.init(testing.allocator, 3);
    defer short.deinit(testing.allocator);
    try sets.add(&other, &.{ std.math.maxInt(u32), 2 });
    _ = try sets.load(&other, &short);
    try testing.expectEqualSlices(u8, &.{0b1010_0000}, short.bits);
    try sets.clear(&other);
    var none = try Bitfield.init(testing.allocator, count);
    defer none.deinit(testing.allocator);
    _ = try sets.load(&other, &none);
    try testing.expectEqual(0, none.count);
}
