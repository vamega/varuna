const std = @import("std");

const TorrentHash = [40]u8;

/// The tracker URLs and their torrents as last observed by the WebAPI. The
/// event loop owns this index. Walks may borrow a view within a single step or
/// copy one membership list before yielding to another walk.
pub const TrackerIndex = struct {
    by_url: UrlMap = .empty,
    /// Owns the slices, whose strings are owned by `by_url`. Keeping the input
    /// order (including duplicates) makes an unchanged poll a direct comparison.
    by_torrent: std.AutoHashMapUnmanaged(TorrentHash, [][]const u8) = .empty,
    replacement: u64 = 0,

    const UrlMap = std.StringArrayHashMapUnmanaged(Use);

    const Use = struct {
        members: std.AutoArrayHashMapUnmanaged(TorrentHash, void) = .empty,
        signature: u64 = 0,
        /// Marks URLs retained during a replacement of one torrent's list.
        retained_at: u64 = 0,
    };

    pub const View = struct {
        signature: u64,
        members: []const TorrentHash,
    };

    pub fn deinit(self: *TrackerIndex, gpa: std.mem.Allocator) void {
        var torrent_urls = self.by_torrent.valueIterator();
        while (torrent_urls.next()) |urls| gpa.free(urls.*);
        self.by_torrent.deinit(gpa);
        for (self.by_url.keys(), self.by_url.values()) |url, *use| {
            use.members.deinit(gpa);
            gpa.free(url);
        }
        self.by_url.deinit(gpa);
        self.* = .{};
    }

    /// Keys and member views are valid until the next mutation.
    pub fn keys(self: *const TrackerIndex) []const []const u8 {
        return self.by_url.keys();
    }

    pub fn get(self: *const TrackerIndex, url: []const u8) ?View {
        const use = self.by_url.getPtr(url) orelse return null;
        return .{ .signature = use.signature, .members = use.members.keys() };
    }

    /// Calls `changed(context, url, signature)` once for each changed URL, with
    /// null as the signature of a removed URL. The callback must copy any URL
    /// it keeps and cannot call back into the index. On any error, the index is
    /// emptied so the caller can discard its change history and rebuild.
    pub fn replace(
        self: *TrackerIndex,
        gpa: std.mem.Allocator,
        hash: TorrentHash,
        urls: []const []const u8,
        context: anytype,
        comptime changed: anytype,
    ) !bool {
        const slot = self.by_torrent.getPtr(hash);
        const previous: [][]const u8 = if (slot) |entry| entry.* else &.{};
        if (sameUrls(previous, urls)) return false;
        if (urls.len == 0) return self.remove(gpa, hash, context, changed);

        errdefer self.deinit(gpa);
        const next = try gpa.alloc([]const u8, urls.len);
        errdefer gpa.free(next);

        self.replacement += 1;
        const member_hash = std.hash.Wyhash.hash(0, &hash);
        var has_change = false;
        for (urls, next) |url, *canonical| {
            const entry = try self.intern(gpa, url);
            canonical.* = entry.key_ptr.*;
            const use = entry.value_ptr;
            use.retained_at = self.replacement;
            if (use.members.contains(hash)) continue;
            try use.members.put(gpa, hash, {});
            use.signature +%= member_hash;
            has_change = true;
            try changed(context, canonical.*, @as(?u64, use.signature));
        }

        const removed = try self.removeMembers(gpa, hash, previous, self.replacement, member_hash, context, changed);
        if (slot) |entry| entry.* = next else try self.by_torrent.put(gpa, hash, next);
        gpa.free(previous);
        return has_change or removed;
    }

    fn intern(self: *TrackerIndex, gpa: std.mem.Allocator, url: []const u8) !UrlMap.Entry {
        if (self.by_url.getEntry(url)) |entry| return entry;
        const owned = try gpa.dupe(u8, url);
        errdefer gpa.free(owned);
        const entry = try self.by_url.getOrPut(gpa, owned);
        entry.value_ptr.* = .{};
        return .{ .key_ptr = entry.key_ptr, .value_ptr = entry.value_ptr };
    }

    /// Removes a torrent from every URL it used. Has the same callback and error
    /// contract as `replace`.
    pub fn remove(
        self: *TrackerIndex,
        gpa: std.mem.Allocator,
        hash: TorrentHash,
        context: anytype,
        comptime changed: anytype,
    ) !bool {
        const previous = self.by_torrent.get(hash) orelse return false;
        errdefer self.deinit(gpa);
        const removed = try self.removeMembers(gpa, hash, previous, null, std.hash.Wyhash.hash(0, &hash), context, changed);
        _ = self.by_torrent.remove(hash);
        gpa.free(previous);
        return removed;
    }

    fn removeMembers(
        self: *TrackerIndex,
        gpa: std.mem.Allocator,
        hash: TorrentHash,
        previous: [][]const u8,
        keep_at: ?u64,
        member_hash: u64,
        context: anytype,
        comptime changed: anytype,
    ) !bool {
        var empty_count: usize = 0;
        var has_change = false;
        for (previous) |url| {
            const use = self.by_url.getPtr(url).?;
            if (keep_at == use.retained_at) continue;
            if (!use.members.swapRemove(hash)) continue;
            use.signature -%= member_hash;
            has_change = true;
            const empty = use.members.count() == 0;
            if (empty) {
                // The old list can refer to the same key more than once. Free
                // empty URLs only after all the old references have been read.
                previous[empty_count] = url;
                empty_count += 1;
            }
            try changed(context, url, @as(?u64, if (empty) null else use.signature));
        }
        for (previous[0..empty_count]) |url| {
            var entry = self.by_url.fetchSwapRemove(url).?;
            entry.value.members.deinit(gpa);
            gpa.free(entry.key);
        }
        return has_change;
    }
};

fn sameUrls(a: []const []const u8, b: []const []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |left, right| {
        if (!std.mem.eql(u8, left, right)) return false;
    }
    return true;
}

fn torrentHash(id: u32) TorrentHash {
    var hash: TorrentHash = @splat('a');
    std.mem.writeInt(u32, hash[0..4], id, .little);
    return hash;
}

fn ignoreChange(_: void, _: []const u8, _: ?u64) !void {}

test "tracker index owns URLs and deduplicates members" {
    const gpa = std.testing.allocator;
    var index: TrackerIndex = .{};
    defer index.deinit(gpa);
    const one = torrentHash(1);
    const two = torrentHash(2);
    var shared = "shared".*;
    try std.testing.expect(try index.replace(gpa, one, &.{ &shared, "old", &shared, "old" }, {}, ignoreChange));
    @memset(&shared, 'x');
    try std.testing.expect(try index.replace(gpa, two, &.{"shared"}, {}, ignoreChange));
    const both = index.get("shared").?;
    try std.testing.expectEqualSlices(TorrentHash, &.{ one, two }, both.members);
    try std.testing.expect(!try index.replace(gpa, one, &.{ "old", "shared" }, {}, ignoreChange));
    try std.testing.expectEqual(both.signature, index.get("shared").?.signature);

    try std.testing.expect(try index.replace(gpa, one, &.{ "shared", "old", "new", "old", "new" }, {}, ignoreChange));
    var fail = std.testing.FailingAllocator.init(gpa, .{ .fail_index = 0 });
    try std.testing.expect(!try index.replace(fail.allocator(), one, &.{ "shared", "old", "new", "old", "new" }, {}, ignoreChange));
    try std.testing.expect(!fail.has_induced_failure);
    try std.testing.expect(try index.remove(gpa, one, {}, ignoreChange));
    try std.testing.expectEqual(1, index.keys().len);
    try std.testing.expectEqualSlices(TorrentHash, &.{two}, index.get("shared").?.members);
    try std.testing.expect(try index.replace(gpa, two, &.{}, {}, ignoreChange));
    try std.testing.expectEqual(0, index.keys().len);
    try std.testing.expect(!try index.remove(gpa, two, {}, ignoreChange));
}

test "tracker index snapshots survive edits to a large shared URL" {
    const gpa = std.testing.allocator;
    var index: TrackerIndex = .{};
    defer index.deinit(gpa);
    const count = 10_000;
    for (0..count) |id| {
        try std.testing.expect(try index.replace(gpa, torrentHash(@intCast(id)), &.{"shared"}, {}, ignoreChange));
    }
    const before = index.get("shared").?;
    const snapshot = try gpa.dupe(TorrentHash, before.members);
    defer gpa.free(snapshot);
    const edit = torrentHash(count / 2);
    try std.testing.expect(try index.replace(gpa, edit, &.{"new"}, {}, ignoreChange));
    const after = index.get("shared").?;
    try std.testing.expectEqual(count - 1, after.members.len);
    for (after.members) |member| try std.testing.expect(!std.mem.eql(u8, &member, &edit));
    try std.testing.expectEqual(count, snapshot.len);
    try std.testing.expectEqual(edit, snapshot[count / 2]);
    try std.testing.expect(try index.replace(gpa, edit, &.{"shared"}, {}, ignoreChange));
    try std.testing.expectEqual(before.signature, index.get("shared").?.signature);
    try std.testing.expectEqual(null, index.get("new"));
}

const test_urls = [_][]const u8{ "a", "b", "c", "d", "e", "f", "g", "h", "i", "j", "k", "l" };

const Model = struct {
    masks: [test_urls.len]u32 = @splat(0),
    observed: [test_urls.len]?u64 = @splat(null),
    notified: u16 = 0,

    fn note(self: *Model, url: []const u8, signature: ?u64) !void {
        try std.testing.expectEqual(1, url.len);
        const id = url[0] - 'a';
        try std.testing.expect(id < test_urls.len);
        const bit = @as(u16, 1) << @intCast(id);
        try std.testing.expect(self.notified & bit == 0);
        self.notified |= bit;
        self.observed[id] = signature;
    }

    fn check(self: *Model, index: *const TrackerIndex) !void {
        var url_count: usize = 0;
        for (test_urls, self.masks, self.observed) |url, mask, observed| {
            if (mask == 0) {
                try std.testing.expectEqual(null, index.get(url));
                try std.testing.expectEqual(null, observed);
                continue;
            }
            url_count += 1;
            const view = index.get(url).?;
            try std.testing.expectEqual(@popCount(mask), view.members.len);
            var indexed: u32 = 0;
            for (view.members) |member| {
                const id = std.mem.readInt(u32, member[0..4], .little);
                try std.testing.expect(id < 32);
                try std.testing.expectEqual(torrentHash(id), member);
                indexed |= @as(u32, 1) << @intCast(id);
            }
            try std.testing.expectEqual(mask, indexed);
            var signature: u64 = 0;
            for (0..32) |id| {
                if (mask & (@as(u32, 1) << @intCast(id)) != 0) {
                    const hash = torrentHash(@intCast(id));
                    signature +%= std.hash.Wyhash.hash(0, &hash);
                }
            }
            try std.testing.expectEqual(signature, view.signature);
            try std.testing.expectEqual(signature, observed.?);
        }
        try std.testing.expectEqual(url_count, index.keys().len);
    }
};

test "tracker index matches rebuilt membership across edits and removals" {
    const gpa = std.testing.allocator;
    var index: TrackerIndex = .{};
    defer index.deinit(gpa);
    var prng: std.Random.DefaultPrng = .init(0xe80dc9b0);
    const random = prng.random();
    var model: Model = .{};
    for (0..2_000) |_| {
        const id = random.int(u5);
        const bit = @as(u32, 1) << id;
        const hash = torrentHash(id);
        var urls: [16][]const u8 = undefined;
        const delete = random.int(u2) == 0;
        const next = urls[0..if (delete) 0 else random.uintLessThan(usize, urls.len + 1)];
        for (next) |*url| url.* = test_urls[random.uintLessThan(usize, test_urls.len)];
        var expected_events: u16 = 0;
        for (test_urls, &model.masks, 0..) |url, *mask, url_id| {
            const had_url = mask.* & bit != 0;
            const wants_url = for (next) |wanted| {
                if (std.mem.eql(u8, url, wanted)) break true;
            } else false;
            if (had_url == wants_url) continue;
            expected_events |= @as(u16, 1) << @intCast(url_id);
            mask.* ^= bit;
        }
        model.notified = 0;
        const changed = if (delete)
            try index.remove(gpa, hash, &model, Model.note)
        else
            try index.replace(gpa, hash, next, &model, Model.note);
        try std.testing.expectEqual(expected_events != 0, changed);
        try std.testing.expectEqual(expected_events, model.notified);
        try model.check(&index);
    }
}

fn allocatingObserver(gpa: std.mem.Allocator, url: []const u8, _: ?u64) !void {
    const owned = try gpa.dupe(u8, url);
    gpa.free(owned);
}

fn replaceAndRemoveWithAllocationFailures(gpa: std.mem.Allocator) !void {
    var index: TrackerIndex = .{};
    defer index.deinit(gpa);
    errdefer std.testing.expectEqual(0, index.keys().len) catch unreachable;
    const one = torrentHash(1);
    const two = torrentHash(2);
    _ = try index.replace(gpa, one, test_urls[0..7], gpa, allocatingObserver);
    _ = try index.replace(gpa, two, test_urls[5..], gpa, allocatingObserver);
    _ = try index.replace(gpa, one, test_urls[2..], gpa, allocatingObserver);
    _ = try index.remove(gpa, two, gpa, allocatingObserver);
    _ = try index.remove(gpa, one, gpa, allocatingObserver);
    try std.testing.expectEqual(0, index.keys().len);
}

test "tracker index clears partial changes after allocation failure" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, replaceAndRemoveWithAllocationFailures, .{});
}
