//! The client's copy of the daemon's torrent list, kept current with
//! `sync/maindata` deltas.
const std = @import("std");
const api = @import("api.zig");

const Allocator = std.mem.Allocator;
const Hash = api.Hash;
const ShareLimitAction = @import("varuna").share_limit_action.ShareLimitAction;

pub const State = enum {
    downloading,
    stalled_down,
    metadata,
    seeding,
    stalled_up,
    paused,
    finished,
    queued,
    checking,
    moving,
    failed,
    unknown,

    pub fn parse(name: []const u8) State {
        const map: std.StaticStringMap(State) = .initComptime(.{
            .{ "downloading", .downloading }, .{ "forcedDL", .downloading },
            .{ "stalledDL", .stalled_down },  .{ "metaDL", .metadata },
            .{ "forcedMetaDL", .metadata },   .{ "allocating", .checking },
            .{ "uploading", .seeding },       .{ "forcedUP", .seeding },
            .{ "stalledUP", .stalled_up },    .{ "pausedDL", .paused },
            .{ "stoppedDL", .paused },        .{ "pausedUP", .finished },
            .{ "stoppedUP", .finished },      .{ "queuedDL", .queued },
            .{ "queuedUP", .queued },         .{ "checkingDL", .checking },
            .{ "checkingUP", .checking },     .{ "checkingResumeData", .checking },
            .{ "moving", .moving },           .{ "error", .failed },
            .{ "missingFiles", .failed },
        });
        return map.get(name) orelse .unknown;
    }

    pub fn label(self: State) []const u8 {
        return switch (self) {
            .downloading => "Downloading",
            .stalled_down => "Stalled",
            .metadata => "Metadata",
            .seeding, .stalled_up => "Seeding",
            .paused => "Paused",
            .finished => "Finished",
            .queued => "Queued",
            .checking => "Checking",
            .moving => "Moving",
            .failed => "Error",
            .unknown => "Unknown",
        };
    }

    pub fn isStopped(self: State) bool {
        return self == .paused or self == .finished or self == .failed;
    }
};

pub const Torrent = struct {
    hash: Hash,
    name: []const u8 = "",
    category: []const u8 = "",
    /// Separated by commas.
    tags: []const u8 = "",
    tracker: []const u8 = "",
    save_path: []const u8 = "",
    state: State = .unknown,
    /// Empty when the daemon gives no reason. Read it through `failure`.
    error_msg: []const u8 = "",
    size: i64 = 0,
    progress: f64 = 0,
    dlspeed: i64 = 0,
    upspeed: i64 = 0,
    num_seeds: i64 = 0,
    num_leechs: i64 = 0,
    eta: i64 = -1,
    ratio: f64 = 0,
    priority: i64 = 0,
    force_start: ?bool = null,
    super_seeding: ?bool = null,
    ratio_limit: ?f64 = null,
    seeding_time_limit: ?i64 = null,
    inactive_seeding_time_limit: ?i64 = null,
    share_limit_action: ?ShareLimitAction = null,
    added_on: i64 = 0,
    amount_left: i64 = 0,
    downloaded: i64 = 0,
    uploaded: i64 = 0,
    dl_limit: i64 = 0,
    up_limit: i64 = 0,
    marked: bool = false,
    seen: bool = false,

    const strings = .{ "name", "category", "tags", "tracker", "save_path", "error_msg" };

    fn deinit(self: *Torrent, gpa: Allocator) void {
        inline for (strings) |f| gpa.free(@field(self, f));
    }

    fn apply(self: *Torrent, gpa: Allocator, patch: api.TorrentPatch) Allocator.Error!void {
        inline for (strings) |f| if (@field(patch, f)) |new| {
            if (!std.mem.eql(u8, @field(self, f), new)) {
                const copy = try gpa.dupe(u8, new);
                gpa.free(@field(self, f));
                @field(self, f) = copy;
            }
        };
        if (patch.state) |s| self.state = .parse(s);
        inline for (.{
            "size",     "dlspeed",    "upspeed",     "num_seeds", "num_leechs", "eta",      "priority",
            "added_on", "downloaded", "amount_left", "uploaded",  "dl_limit",   "up_limit",
        }) |f| if (@field(patch, f)) |new| {
            @field(self, f) = new;
        };
        // The JSON parser takes "nan" and "inf" for numbers. They are no values.
        inline for (.{ "progress", "ratio", "ratio_limit" }) |f| if (@field(patch, f)) |new| {
            if (std.math.isFinite(new)) @field(self, f) = new;
        };
        inline for (.{ "force_start", "super_seeding", "seeding_time_limit", "inactive_seeding_time_limit" }) |f| {
            if (@field(patch, f)) |new| @field(self, f) = new;
        }
        if (patch.share_limit_action) |new| self.share_limit_action = ShareLimitAction.parse(new);
    }

    /// Why the torrent is in the error state, or an empty string.
    pub fn failure(self: *const Torrent) []const u8 {
        return if (self.state == .failed) self.error_msg else "";
    }

    /// The host name in the tracker URL.
    pub fn trackerHost(self: *const Torrent) []const u8 {
        return hostOf(self.tracker);
    }
};

pub fn hostOf(url: []const u8) []const u8 {
    const start = if (std.mem.indexOf(u8, url, "://")) |i| i + 3 else 0;
    var rest = url[start..];
    rest = rest[0 .. std.mem.indexOfAny(u8, rest, "/?#") orelse rest.len];
    if (std.mem.lastIndexOfScalar(u8, rest, '@')) |i| rest = rest[i + 1 ..];
    if (std.mem.startsWith(u8, rest, "[")) return rest[0 .. (std.mem.indexOfScalar(u8, rest, ']') orelse rest.len - 1) + 1];
    return rest[0 .. std.mem.lastIndexOfScalar(u8, rest, ':') orelse rest.len];
}

pub const Store = struct {
    gpa: Allocator,
    torrents: std.ArrayList(Torrent) = .empty,
    index: std.AutoHashMapUnmanaged(Hash, u32) = .empty,
    /// Names, in the order in which the daemon sent them.
    categories: std.StringArrayHashMapUnmanaged(void) = .empty,
    tags: std.StringArrayHashMapUnmanaged(void) = .empty,
    rid: i64 = 0,
    dl_speed: i64 = 0,
    up_speed: i64 = 0,
    dl_limit: i64 = 0,
    up_limit: i64 = 0,
    dht_nodes: i64 = 0,
    free_space: i64 = -1,
    queueing: ?bool = null,

    pub fn init(gpa: Allocator) Store {
        return .{ .gpa = gpa };
    }

    pub fn deinit(self: *Store) void {
        for (self.torrents.items) |*t| t.deinit(self.gpa);
        self.torrents.deinit(self.gpa);
        self.index.deinit(self.gpa);
        clearNames(self.gpa, &self.categories);
        self.categories.deinit(self.gpa);
        clearNames(self.gpa, &self.tags);
        self.tags.deinit(self.gpa);
    }

    pub fn get(self: *const Store, hash: Hash) ?*Torrent {
        return &self.torrents.items[self.index.get(hash) orelse return null];
    }

    pub fn apply(self: *Store, data: api.Maindata) Allocator.Error!void {
        if (data.full_update) {
            for (self.torrents.items) |*t| t.seen = false;
            clearNames(self.gpa, &self.categories);
            clearNames(self.gpa, &self.tags);
        }
        var it = data.torrents.map.iterator();
        while (it.next()) |e| {
            if (e.key_ptr.len != 40) continue;
            const hash = e.key_ptr.*[0..40].*;
            const slot = try self.index.getOrPut(self.gpa, hash);
            if (!slot.found_existing) {
                errdefer _ = self.index.remove(hash);
                slot.value_ptr.* = @intCast(self.torrents.items.len);
                try self.torrents.append(self.gpa, .{ .hash = hash });
            }
            const t = &self.torrents.items[slot.value_ptr.*];
            t.seen = true;
            try t.apply(self.gpa, e.value_ptr.*);
        }
        for (data.torrents_removed) |h| if (h.len == 40) self.remove(h[0..40].*);
        if (data.full_update) {
            var i = self.torrents.items.len;
            while (i > 0) {
                i -= 1;
                if (!self.torrents.items[i].seen) self.remove(self.torrents.items[i].hash);
            }
        }
        for (data.categories.map.keys()) |name| try addName(self.gpa, &self.categories, name);
        for (data.categories_removed) |name| removeName(self.gpa, &self.categories, name);
        for (data.tags) |name| try addName(self.gpa, &self.tags, name);
        for (data.tags_removed) |name| removeName(self.gpa, &self.tags, name);

        const s = data.server_state;
        if (s.dl_info_speed) |v| self.dl_speed = v;
        if (s.up_info_speed) |v| self.up_speed = v;
        if (s.dl_rate_limit) |v| self.dl_limit = v;
        if (s.up_rate_limit) |v| self.up_limit = v;
        if (s.dht_nodes) |v| self.dht_nodes = v;
        if (s.free_space_on_disk) |v| self.free_space = v;
        if (s.queueing) |v| self.queueing = v;
        self.rid = data.rid;
    }

    fn remove(self: *Store, hash: Hash) void {
        const i = (self.index.fetchRemove(hash) orelse return).value;
        self.torrents.items[i].deinit(self.gpa);
        _ = self.torrents.swapRemove(i);
        if (i < self.torrents.items.len) self.index.getPtr(self.torrents.items[i].hash).?.* = i;
    }
};

const Names = std.StringArrayHashMapUnmanaged(void);

fn clearNames(gpa: Allocator, names: *Names) void {
    for (names.keys()) |k| gpa.free(k);
    names.clearRetainingCapacity();
}

fn addName(gpa: Allocator, names: *Names, name: []const u8) Allocator.Error!void {
    if (name.len == 0 or names.contains(name)) return;
    const copy = try gpa.dupe(u8, name);
    errdefer gpa.free(copy);
    try names.put(gpa, copy, {});
}

fn removeName(gpa: Allocator, names: *Names, name: []const u8) void {
    const kv = names.fetchOrderedRemove(name) orelse return;
    gpa.free(kv.key);
}

const testing = std.testing;

fn applyJson(store: *Store, json: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const r = try api.decode(arena.allocator(), .sync, 200, json);
    try store.apply(r.sync);
}

const h1 = &@as([40]u8, @splat('1'));
const h2 = &@as([40]u8, @splat('2'));
const h3 = &@as([40]u8, @splat('3'));

test "deltas change only the fields that they hold" {
    var s: Store = .init(testing.allocator);
    defer s.deinit();
    try applyJson(&s, "{\"rid\":1,\"full_update\":true,\"torrents\":{\"" ++ h1 ++
        "\":{\"name\":\"one\",\"progress\":0.5,\"state\":\"downloading\"},\"" ++ h2 ++ "\":{\"name\":\"two\"}},\"categories\":{\"tv\":{\"name\":\"tv\"}},\"tags\":[\"x\"]}");
    try applyJson(&s, "{\"rid\":2,\"torrents\":{\"" ++ h1 ++ "\":{\"progress\":0.75}}}");
    const t = s.get(h1.*).?;
    try testing.expectEqualStrings("one", t.name);
    try testing.expectEqual(@as(f64, 0.75), t.progress);
    try testing.expectEqual(State.downloading, t.state);
    try testing.expectEqual(@as(i64, 2), s.rid);
    try testing.expect(s.categories.contains("tv"));

    try applyJson(&s, "{\"rid\":3,\"torrents_removed\":[\"" ++ h1 ++ "\"],\"categories_removed\":[\"tv\"],\"tags_removed\":[\"x\"]}");
    try testing.expectEqual(null, s.get(h1.*));
    try testing.expectEqualStrings("two", s.get(h2.*).?.name);
    try testing.expectEqual(@as(usize, 0), s.categories.count() + s.tags.count());
}

test "a full update drops unknown torrents and keeps marks" {
    var s: Store = .init(testing.allocator);
    defer s.deinit();
    try applyJson(&s, "{\"rid\":1,\"full_update\":true,\"torrents\":{\"" ++ h1 ++ "\":{\"name\":\"a\"},\"" ++ h2 ++ "\":{\"name\":\"b\"}}}");
    s.get(h2.*).?.marked = true;
    try applyJson(&s, "{\"rid\":1,\"full_update\":true,\"torrents\":{\"" ++ h3 ++ "\":{\"name\":\"c\"},\"" ++ h2 ++ "\":{\"name\":\"b\"}}}");
    try testing.expectEqual(@as(usize, 2), s.torrents.items.len);
    try testing.expectEqual(null, s.get(h1.*));
    try testing.expect(s.get(h2.*).?.marked);
    try testing.expectEqualStrings("c", s.get(h3.*).?.name);
}

test "the reason of a failure arrives and goes away" {
    var s: Store = .init(testing.allocator);
    defer s.deinit();
    try applyJson(&s, "{\"rid\":1,\"full_update\":true,\"torrents\":{\"" ++ h1 ++ "\":{\"state\":\"error\"}}}");
    const t = s.get(h1.*).?;
    try testing.expectEqualStrings("", t.failure());
    try applyJson(&s, "{\"rid\":2,\"torrents\":{\"" ++ h1 ++ "\":{\"error_msg\":\"disk full\"}}}");
    try testing.expectEqualStrings("disk full", t.failure());
    try applyJson(&s, "{\"rid\":3,\"torrents\":{\"" ++ h1 ++ "\":{\"error_msg\":\"\"}}}");
    try testing.expectEqualStrings("", t.failure());
}

test "tracker host" {
    try testing.expectEqualStrings("t.example.org", hostOf("https://t.example.org:443/announce?key=1"));
    try testing.expectEqualStrings("t.example.org", hostOf("udp://user:pw@t.example.org:80"));
    try testing.expectEqualStrings("[::1]", hostOf("udp://[::1]:80/a"));
    try testing.expectEqualStrings("[::1", hostOf("udp://[::1"));
    try testing.expectEqualStrings("", hostOf(""));
}

test "a number that is not finite replaces no value" {
    var s: Store = .init(testing.allocator);
    defer s.deinit();
    try applyJson(&s, "{\"rid\":1,\"torrents\":{\"" ++ h1 ++ "\":{\"progress\":0.5,\"ratio\":2,\"ratio_limit\":1.5},\"" ++ h2 ++
        "\":{\"progress\":\"nan\",\"ratio\":\"inf\",\"ratio_limit\":\"-inf\"}}}");
    try applyJson(&s, "{\"rid\":2,\"torrents\":{\"" ++ h1 ++ "\":{\"progress\":\"nan\",\"ratio\":\"-inf\",\"ratio_limit\":\"inf\"}}}");
    const t = s.get(h1.*).?;
    try testing.expectEqual(@as(f64, 0.5), t.progress);
    try testing.expectEqual(@as(f64, 2), t.ratio);
    try testing.expectEqual(@as(?f64, 1.5), t.ratio_limit);
    const new = s.get(h2.*).?;
    try testing.expectEqual(@as(f64, 0), new.progress);
    try testing.expectEqual(@as(f64, 0), new.ratio);
    try testing.expectEqual(@as(?f64, null), new.ratio_limit);
}
