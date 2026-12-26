//! A coalescing journal for one section of sync/maindata. Each name has
//! one record regardless of how often it changes. A client only needs the
//! latest value or removal after its RID. The same record serves every client.
const std = @import("std");
const Journal = @This();

/// Owns keys. Entries can move in memory but keep their index while any
/// response is active. Only forgetRemovals can reorder them.
entries: std.StringArrayHashMapUnmanaged(Entry) = .empty,
removals: usize = 0,
/// Unlike removals, this never decreases on re-add. A walk can tell if
/// another reader removed an already-counted row and added a different one.
deletions: u64 = 0,
newest: u32 = none,
const none = std.math.maxInt(u32);

pub const Entry = struct {
    hash: u64,
    rid: u64,
    exists: bool,
    older: u32 = none,
    newer: u32 = none,
    /// Only used by the torrent section. Zero disables the fast path.
    revision: u64 = 0,
    /// The last walk that actually observed this torrent.
    observed: u64 = 0,
};

pub fn deinit(self: *Journal, gpa: std.mem.Allocator) void {
    for (self.entries.keys()) |name| gpa.free(name);
    self.entries.deinit(gpa);
    self.* = .{};
}

pub fn live(self: *const Journal) usize {
    return self.entries.count() - self.removals;
}

/// Move the latest change to the front. A shared tracker can gain thousands
/// of members in one pass and still only appear once.
pub fn touch(self: *Journal, index: u32, rid: u64) void {
    const entries = self.entries.values();
    const entry = &entries[index];
    if (entry.rid == rid) return;
    entry.rid = rid;
    if (self.newest == index) return;
    if (entry.newer != none) entries[entry.newer].older = entry.older;
    if (entry.older != none) entries[entry.older].newer = entry.newer;
    if (self.newest != none) entries[self.newest].newer = index;
    entry.newer = none;
    entry.older = self.newest;
    self.newest = index;
}

pub fn note(self: *Journal, gpa: std.mem.Allocator, name: []const u8, hash: u64, rid: u64) !*Entry {
    const result = try self.entries.getOrPut(gpa, name);
    const entry = result.value_ptr;
    if (result.found_existing) {
        if (entry.exists and entry.hash == hash) return entry;
        if (!entry.exists) self.removals -= 1;
        entry.exists = true;
        entry.hash = hash;
    } else {
        errdefer self.entries.swapRemoveAt(result.index);
        result.key_ptr.* = try gpa.dupe(u8, name);
        entry.* = .{ .hash = hash, .rid = 0, .exists = true };
    }
    self.touch(@intCast(result.index), rid);
    return entry;
}

pub fn removeAt(self: *Journal, index: usize, rid: u64) void {
    const entry = &self.entries.values()[index];
    if (!entry.exists) return;
    entry.exists = false;
    entry.revision = 0;
    self.removals += 1;
    self.deletions += 1;
    self.touch(@intCast(index), rid);
}

/// After compaction all older clients must get a full response. None of
/// the links into the previous layout are needed.
pub fn forgetRemovals(self: *Journal, gpa: std.mem.Allocator) void {
    var i = self.entries.count();
    while (i > 0) {
        i -= 1;
        const entry = &self.entries.values()[i];
        if (entry.exists) {
            entry.older = none;
            entry.newer = none;
            continue;
        }
        const name = self.entries.keys()[i];
        self.entries.swapRemoveAt(i);
        gpa.free(name);
    }
    self.newest = none;
    self.removals = 0;
}

/// Freeze a small set of recent indices for streaming. Another walk can
/// relink the journal while this one yields. For a large delta or a full
/// update the caller scans stable indices in bounded steps instead.
pub const Selection = struct {
    recent: [512]u32 = undefined,
    sparse: bool = false,
    len: usize = 0,

    pub fn select(self: *Selection, journal: *const Journal, base: ?u64) void {
        self.* = .{};
        if (base) |rid| {
            var index = journal.newest;
            while (index != none) {
                const entry = journal.entries.values()[index];
                if (entry.rid <= rid) break;
                if (self.len == self.recent.len) break;
                self.recent[self.len] = index;
                self.len += 1;
                index = entry.older;
            }
            if (index == none or journal.entries.values()[index].rid <= rid) {
                self.sparse = true;
                return;
            }
        }
        self.len = journal.entries.count();
    }

    pub fn at(self: *const Selection, i: usize) usize {
        return if (self.sparse) self.recent[i] else i;
    }
};

test "sync journal coalesces repeated changes, retains tombstones and freezes active selections" {
    const a = std.testing.allocator;
    var journal: Journal = .{};
    defer journal.deinit(a);
    _ = try journal.note(a, "a", 1, 1);
    _ = try journal.note(a, "b", 2, 1);
    _ = try journal.note(a, "c", 3, 2);
    _ = try journal.note(a, "b", 4, 3);
    _ = try journal.note(a, "b", 5, 3);
    journal.removeAt(0, 4);
    var before: Selection = .{};
    before.select(&journal, 1);
    try std.testing.expectEqual(3, before.len);
    try std.testing.expectEqual(0, before.at(0));
    try std.testing.expectEqual(1, before.at(1));
    try std.testing.expectEqual(2, before.at(2));
    _ = try journal.note(a, "c", 6, 5);
    try std.testing.expectEqual(2, before.at(2));
    var after: Selection = .{};
    after.select(&journal, 3);
    try std.testing.expectEqual(2, after.len);
    try std.testing.expectEqual(2, after.at(0));
    try std.testing.expectEqual(0, after.at(1));
    journal.forgetRemovals(a);
    after.select(&journal, 5);
    try std.testing.expectEqual(0, after.len);
    _ = try journal.note(a, "c", 7, 6);
    after.select(&journal, 5);
    try std.testing.expectEqual(1, after.len);
    try std.testing.expectEqualStrings("c", journal.entries.keys()[after.at(0)]);
}

test "sync journal falls back to stable indices for a large replay" {
    const a = std.testing.allocator;
    var journal: Journal = .{};
    defer journal.deinit(a);
    var selection: Selection = .{};
    for (0..selection.recent.len + 1) |i| {
        _ = try journal.note(a, std.mem.asBytes(&i), i, 2);
    }
    selection.select(&journal, 1);
    try std.testing.expect(!selection.sparse);
    try std.testing.expectEqual(journal.live(), selection.len);
    selection.select(&journal, 2);
    try std.testing.expect(selection.sparse);
    try std.testing.expectEqual(0, selection.len);
}
