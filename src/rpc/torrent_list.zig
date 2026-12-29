//! `torrents/info` and `transfer/info` can reply in parts (see `body_stream.zig`).
//! A torrent can go or change between parts. A list shows each row as it is when
//! its part is made.

const std = @import("std");
const Stats = @import("../daemon/torrent_session.zig").Stats;
const ListFields = @import("../daemon/torrent_session.zig").ListFields;
const PageWindow = @import("../daemon/session_manager.zig").TorrentListWindow;
const BodyStream = @import("body_stream.zig").BodyStream;
const compat = @import("compat.zig");
const json_body = @import("json_body.zig");

pub const Query = struct {
    /// Hashes separated by `|`, or `all`.
    hashes: ?[]const u8 = null,
    filter: []const u8 = "all",
    category: ?[]const u8 = null,
    tag: ?[]const u8 = null,
    private: ?bool = null,
    sort: ?[]const u8 = null,
    reverse: bool = false,
    limit: i64 = -1,
    offset: i64 = 0,
    include_trackers: bool = false,

    fn clone(self: Query, arena: std.mem.Allocator) !Query {
        var copy = self;
        if (self.hashes) |text| copy.hashes = try arena.dupe(u8, text);
        copy.filter = try arena.dupe(u8, self.filter);
        if (self.category) |text| copy.category = try arena.dupe(u8, text);
        if (self.tag) |text| copy.tag = try arena.dupe(u8, text);
        if (self.sort) |text| copy.sort = try arena.dupe(u8, text);
        return copy;
    }
};

/// The reply of `torrents/info`.
pub fn ListWalk(comptime Manager: type) type {
    return struct {
        const Self = @This();

        gpa: std.mem.Allocator,
        manager: *Manager,
        arena: std.heap.ArenaAllocator,
        /// Emptied after each part.
        scratch: std.heap.ArenaAllocator,
        query: Query,
        filter: Filter,
        sort: ?SortKey,
        field_options: ListFields.Options,
        /// Candidate hashes. Compacted in place when filtering without a sort.
        torrents: [][40]u8,
        match_count: usize = 0,
        /// Enough matches to fill a bounded page from the front of the list.
        match_target: u64,
        found: std.ArrayList(Item) = .empty,
        sorter: Sorter = .{},
        stage: enum { find, sort, write_page, write } = .find,
        /// The next torrent of the stage, and where it ends.
        next_index: usize = 0,
        window: PageWindow = undefined,
        wrote_one: bool = false,

        pub fn create(gpa: std.mem.Allocator, manager: *Manager, query: Query) !*Self {
            const self = try gpa.create(Self);
            errdefer gpa.destroy(self);
            var arena: std.heap.ArenaAllocator = .init(gpa);
            errdefer arena.deinit();
            const a = arena.allocator();
            const copy = try query.clone(a);
            const filter = std.meta.stringToEnum(Filter, copy.filter) orelse .all;
            const sort = if (copy.sort) |key| std.meta.stringToEnum(SortKey, key) else null;
            const all = copy.hashes == null or std.mem.eql(u8, copy.hashes.?, "all");
            const direct = all and copy.sort == null and filter == .all and
                copy.category == null and copy.tag == null and copy.private == null;
            const torrents = if (direct)
                try manager.listTorrentsPage(a, copy.offset, copy.limit)
            else if (all)
                try manager.listTorrents(a)
            else
                try namedTorrents(a, copy.hashes.?);
            self.* = .{
                .gpa = gpa,
                .manager = manager,
                .arena = arena,
                .scratch = .init(gpa),
                .query = copy,
                .filter = filter,
                .sort = sort,
                .field_options = .{
                    .state = (filter != .all and filter != .moving) or sort == .state or sort == .progress,
                    .speed = filter.usesSpeed() or sort == .state or sort == .dlspeed or sort == .upspeed,
                    .moving = filter.usesMoving() or sort == .state,
                },
                .torrents = torrents,
                .stage = if (direct) .write_page else .find,
                .match_target = if (copy.offset >= 0 and copy.limit > 0)
                    @abs(copy.offset) + @abs(copy.limit)
                else
                    std.math.maxInt(u64),
            };
            return self;
        }

        pub fn deinit(self: *Self) void {
            self.scratch.deinit();
            self.arena.deinit();
            self.gpa.destroy(self);
        }

        pub fn isShort(self: *const Self) bool {
            return self.torrents.len <= BodyStream.part_torrents;
        }

        pub fn next(self: *Self, out: *std.Io.Writer) BodyStream.Error!bool {
            switch (self.stage) {
                .find => {
                    const end = @min(self.next_index + BodyStream.part_torrents, self.torrents.len);
                    for (self.torrents[self.next_index..end]) |hash| {
                        try self.find(hash);
                        if (self.match_count == self.match_target) break;
                    }
                    self.next_index = end;
                    if (end < self.torrents.len and self.match_count != self.match_target) return true;
                    if (self.sort != null) {
                        try self.sorter.begin(self.arena.allocator(), self.found.items, self.query.reverse);
                        self.stage = .sort;
                    } else return self.beginToWrite(PageWindow.init(self.match_count, self.query.offset, self.query.limit), out);
                },
                .sort => if (self.sorter.step()) |sorted| {
                    self.found.items = sorted;
                    return self.beginToWrite(PageWindow.init(sorted.len, self.query.offset, self.query.limit), out);
                },
                .write_page => return self.beginToWrite(.{ .start = 0, .end = self.torrents.len }, out),
                .write => return self.write(out),
            }
            return true;
        }

        const Match = struct {
            walk: *Self,
            matched: bool = false,
            key: ?Item.Key = null,

            fn inspect(self: *Match, fields: ListFields) !bool {
                const walk = self.walk;
                if (walk.query.category) |category| {
                    if (!std.mem.eql(u8, fields.category, category)) return false;
                }
                if (!matchesTag(fields.tags, walk.query.tag)) return false;
                if (walk.query.private) |private| {
                    if (!fields.has_metadata or fields.is_private != private) return false;
                }
                if (!walk.filter.matches(fields)) return false;
                self.matched = true;
                const sort = walk.sort orelse return false;
                self.key = try sortListKey(sort, fields, walk.arena.allocator());
                return self.key == null;
            }

            fn inspectDetails(self: *Match, stat: Stats) !void {
                const sort = self.walk.sort.?;
                self.key = if (sortText(sort, &stat)) |text|
                    .{ .text = try self.walk.arena.allocator().dupe(u8, text) }
                else
                    .{ .number = sortNumber(sort, &stat) };
            }
        };

        fn find(self: *Self, hash: [40]u8) !void {
            var match: Match = .{ .walk = self };
            try self.manager.visitTorrentListFields(&hash, self.field_options, &match, Match.inspect, Match.inspectDetails);
            if (!match.matched) return;
            if (self.sort == null) {
                if (self.query.sort != null) return error.InvalidSortKey;
                self.torrents[self.match_count] = hash;
                self.match_count += 1;
                return;
            }
            try self.found.append(self.arena.allocator(), .{ .hash = hash, .key = match.key.? });
        }

        fn beginToWrite(self: *Self, window: PageWindow, out: *std.Io.Writer) !bool {
            self.window = window;
            self.next_index = self.window.start;
            self.stage = .write;
            try out.writeByte('[');
            return self.write(out);
        }

        fn write(self: *Self, out: *std.Io.Writer) !bool {
            const begin = out.end;
            const end = @min(self.next_index + BodyStream.part_torrents, self.window.end);
            while (self.next_index < end) {
                if (out.end - begin >= BodyStream.part_bytes) return true;
                const hash = if (self.sort != null) &self.found.items[self.next_index].hash else &self.torrents[self.next_index];
                self.next_index += 1;
                const stat = self.manager.getStats(hash) catch continue;
                if (self.wrote_one) try out.writeByte(',');
                self.wrote_one = true;
                try self.writeTorrent(out, stat);
            }
            if (end < self.window.end) return true;
            try out.writeByte(']');
            return false;
        }

        fn writeTorrent(self: *Self, out: *std.Io.Writer, stat: Stats) !void {
            const a = self.scratch.allocator();
            defer _ = self.scratch.reset(.retain_capacity);
            var json: std.ArrayList(u8) = .empty;
            try compat.serializeTorrentJson(a, &json, stat, true);
            if (!self.query.include_trackers) return out.writeAll(json.items);
            const trackers = self.manager.getSessionTrackers(a, &stat.info_hash_hex) catch |err| switch (err) {
                error.TorrentNotFound => return out.writeAll(json.items),
                error.OutOfMemory => return error.OutOfMemory,
            };
            const rows = try a.alloc(TorrentTrackerResponse, trackers.len);
            for (rows, trackers) |*row, tracker| row.* = .init(tracker);
            const brace = json.pop();
            std.debug.assert(brace == '}');
            try json.appendSlice(a, ",\"trackers\":");
            try json_body.append(a, &json, rows);
            try out.writeAll(json.items);
            try out.writeByte('}');
        }
    };
}

/// The hashes in a list separated by `|`, each once. Leaves out text that cannot
/// be a hash.
fn namedTorrents(arena: std.mem.Allocator, selection: []const u8) ![][40]u8 {
    var hashes: std.AutoArrayHashMapUnmanaged([40]u8, void) = .empty;
    var iter = std.mem.splitScalar(u8, selection, '|');
    while (iter.next()) |item| {
        const text = std.mem.trim(u8, item, " \t\r\n");
        if (text.len != 40) continue;
        var hash: [40]u8 = undefined;
        _ = std.ascii.lowerString(&hash, text);
        try hashes.put(arena, hash, {});
    }
    return hashes.keys();
}

/// The reply of `transfer/info`: the sum over all torrents.
pub fn TransferWalk(comptime Manager: type) type {
    return struct {
        const Self = @This();

        gpa: std.mem.Allocator,
        manager: *Manager,
        torrents: []const [40]u8,
        next_index: usize = 0,
        sum: Manager.TransferInfo = .{},

        pub fn create(gpa: std.mem.Allocator, manager: *Manager) !*Self {
            const self = try gpa.create(Self);
            errdefer gpa.destroy(self);
            self.* = .{ .gpa = gpa, .manager = manager, .torrents = try manager.listTorrents(gpa) };
            return self;
        }

        pub fn deinit(self: *Self) void {
            self.gpa.free(self.torrents);
            self.gpa.destroy(self);
        }

        pub fn isShort(self: *const Self) bool {
            return self.torrents.len <= BodyStream.part_torrents;
        }

        pub fn next(self: *Self, out: *std.Io.Writer) BodyStream.Error!bool {
            const end = @min(self.next_index + BodyStream.part_torrents, self.torrents.len);
            for (self.torrents[self.next_index..end]) |*hash| {
                self.sum.addTorrent(self.manager.getTransferCounters(hash) catch continue);
            }
            self.next_index = end;
            if (end < self.torrents.len) return true;

            const total = self.manager.withLoopInfo(self.sum);
            try std.json.Stringify.value(TransferInfoResponse{
                .connection_status = total.connection_status.text(),
                .dht_nodes = total.dht_nodes,
                .dl_info_speed = total.dl_speed,
                .up_info_speed = total.ul_speed,
                .dl_info_data = total.dl_session,
                .up_info_data = total.ul_session,
                .dl_rate_limit = total.dl_limit,
                .up_rate_limit = total.ul_limit,
            }, .{}, out);
            return false;
        }
    };
}

const TransferInfoResponse = struct {
    connection_status: []const u8 = "disconnected",
    dht_nodes: usize,
    dl_info_speed: u64,
    up_info_speed: u64,
    dl_info_data: u64,
    up_info_data: u64,
    dl_rate_limit: u64,
    up_rate_limit: u64,
    last_external_address_v4: []const u8 = "",
    last_external_address_v6: []const u8 = "",
};

test "transfer info streams counters and skips a torrent removed between parts" {
    const allocator = std.testing.allocator;
    const count = BodyStream.part_torrents + 1;
    const TestManager = struct {
        const TransferInfo = @import("../daemon/session_manager.zig").SessionManager.TransferInfo;
        const TransferCounters = @import("../daemon/torrent_session.zig").TransferCounters;

        const last_hash = "face000000000000000000000000000000000000";
        removed: bool = false,

        fn listTorrents(_: *@This(), a: std.mem.Allocator) ![][40]u8 {
            const hashes = try a.alloc([40]u8, count);
            for (hashes[0 .. count - 1], 0..) |*hash, i| {
                _ = std.fmt.bufPrint(hash, "{x:0>40}", .{i}) catch unreachable;
            }
            hashes[count - 1] = last_hash.*;
            return hashes;
        }

        fn getTransferCounters(self: *@This(), hash: []const u8) error{TorrentNotFound}!TransferCounters {
            if (self.removed and std.mem.eql(u8, hash, last_hash)) return error.TorrentNotFound;
            return .{ .download_speed = 1, .upload_speed = 2, .total_downloaded = 3, .total_uploaded = 4, .session_downloaded = 3, .session_uploaded = 4 };
        }

        fn withLoopInfo(_: *@This(), sum: TransferInfo) TransferInfo {
            var total = sum;
            total.dht_nodes = 5;
            total.dl_limit = 6;
            total.ul_limit = 7;
            total.connection_status = .firewalled;
            return total;
        }
    };

    var manager: TestManager = .{};
    const walk = try TransferWalk(TestManager).create(allocator, &manager);
    defer walk.deinit();
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try std.testing.expect(try walk.next(&out.writer));
    try std.testing.expectEqual(0, out.written().len);
    manager.removed = true;
    try std.testing.expect(!try walk.next(&out.writer));

    const parsed = try std.json.parseFromSlice(TransferInfoResponse, allocator, out.written(), .{});
    defer parsed.deinit();
    const present = count - 1;
    try std.testing.expectEqualDeep(TransferInfoResponse{
        .connection_status = "firewalled",
        .dl_info_speed = present,
        .up_info_speed = 2 * present,
        .dl_info_data = 3 * present,
        .up_info_data = 4 * present,
        .dht_nodes = 5,
        .dl_rate_limit = 6,
        .up_rate_limit = 7,
    }, parsed.value);
}

pub const TorrentTrackerResponse = struct {
    url: json_body.Text,
    status: u8,
    tier: i32,
    num_peers: i64,
    num_seeds: i64,
    num_leeches: i64,
    num_downloaded: i64,
    msg: json_body.Text,
    bt_version: ?u8 = null,
    min_announce: ?i64 = null,
    next_announce: ?i64 = null,
    updating: ?bool = null,

    pub fn init(tracker: anytype) TorrentTrackerResponse {
        return .{
            .url = json_body.text(tracker.url),
            .status = tracker.status,
            .tier = tracker.tier,
            .num_peers = tracker.num_peers,
            .num_seeds = tracker.num_seeds,
            .num_leeches = tracker.num_leeches,
            .num_downloaded = tracker.num_downloaded,
            .msg = json_body.text(tracker.msg),
            .bt_version = 1,
            .next_announce = tracker.next_announce,
            .updating = tracker.status == 3,
        };
    }

    pub fn peerSource(name: []const u8, enabled: bool, is_private: bool) TorrentTrackerResponse {
        return .{
            .url = json_body.text(name),
            .status = if (enabled and !is_private) 2 else 0,
            .tier = -1,
            .num_peers = 0,
            .num_seeds = 0,
            .num_leeches = 0,
            .num_downloaded = 0,
            .msg = json_body.text(if (is_private) "This torrent is private" else ""),
        };
    }
};

/// Unknown filters are treated as `all`, as in qBittorrent.
const Filter = enum {
    all,
    downloading,
    seeding,
    completed,
    stopped,
    paused,
    running,
    resumed,
    active,
    inactive,
    stalled,
    stalled_uploading,
    stalled_downloading,
    checking,
    moving,
    errored,

    fn usesSpeed(self: Filter) bool {
        return switch (self) {
            .active, .inactive, .stalled, .stalled_uploading, .stalled_downloading => true,
            else => false,
        };
    }

    fn usesMoving(self: Filter) bool {
        return switch (self) {
            .moving, .stalled, .stalled_uploading, .stalled_downloading => true,
            else => false,
        };
    }

    fn matches(self: Filter, fields: ListFields) bool {
        const running = fields.state == .downloading or fields.state == .seeding;
        const complete = fields.progress >= 1.0 or fields.state == .seeding;
        const stopped = fields.state == .paused or fields.state == .stopped;
        const failed = fields.state == .@"error";
        const active = fields.state == .metadata_fetching or
            (running and (fields.force_start or fields.download_speed > 0 or fields.upload_speed > 0));
        return switch (self) {
            .all => true,
            .downloading => !complete and !failed,
            .seeding => complete and !stopped and !failed,
            .completed => complete,
            .stopped, .paused => stopped,
            .running, .resumed => !stopped,
            .active => active,
            .inactive => !active,
            .stalled, .stalled_uploading, .stalled_downloading => blk: {
                const state = compat.torrentStateString(fields);
                const stalled_up = std.mem.eql(u8, state, "stalledUP");
                const stalled_down = std.mem.eql(u8, state, "stalledDL");
                break :blk (self != .stalled_downloading and stalled_up) or (self != .stalled_uploading and stalled_down);
            },
            .checking => fields.state == .checking,
            .moving => fields.moving,
            .errored => failed,
        };
    }
};

/// An empty tag selects torrents with no tags, just as for categories.
fn matchesTag(tags: []const u8, tag: ?[]const u8) bool {
    const wanted = tag orelse return true;
    if (wanted.len == 0) return tags.len == 0;

    var iter = std.mem.splitScalar(u8, tags, ',');
    while (iter.next()) |raw_tag| {
        const current = std.mem.trim(u8, raw_tag, " ");
        if (std.mem.eql(u8, current, wanted)) return true;
    }
    return false;
}

test "a page stays inside the list" {
    const limits = std.math.maxInt(i64);
    const cases = [_]struct { i64, i64, usize, usize }{
        .{ 0, 0, 0, 5 },
        .{ 1, 2, 1, 3 },
        .{ -2, -1, 3, 5 },
        .{ 5, 1, 0, 1 },
        .{ -6, 9, 0, 5 },
        .{ limits, limits, 0, 5 },
        .{ std.math.minInt(i64), std.math.minInt(i64), 0, 5 },
    };
    for (cases) |case| {
        const offset, const limit, const start, const end = case;
        try std.testing.expectEqual(PageWindow{ .start = start, .end = end }, PageWindow.init(5, offset, limit));
    }
    try std.testing.expectEqual(PageWindow{ .start = 0, .end = 0 }, PageWindow.init(0, -1, 1));
}

const Item = struct {
    hash: [40]u8,
    key: Key,

    const Key = union(enum) { number: f64, text: []const u8 };

    /// The hash decides between equal values.
    fn lessThan(reverse: bool, lhs: Item, rhs: Item) bool {
        var order = switch (lhs.key) {
            .number => |number| std.math.order(number, rhs.key.number),
            .text => |text| std.mem.order(u8, text, rhs.key.text),
        };
        if (order == .eq) order = std.mem.order(u8, &lhs.hash, &rhs.hash);
        return if (reverse) order == .gt else order == .lt;
    }
};

/// A merge sort that stops after each run and each merge.
const Sorter = struct {
    items: []Item = &.{},
    buffer: []Item = &.{},
    reverse: bool = false,
    /// Length of the sorted runs, or 0 while the first ones are made.
    width: usize = 0,
    position: usize = 0,

    const run_length = 2048;

    fn begin(self: *Sorter, arena: std.mem.Allocator, items: []Item, reverse: bool) !void {
        self.* = .{ .items = items, .buffer = try arena.alloc(Item, items.len), .reverse = reverse };
    }

    /// Returns the items when they are sorted.
    fn step(self: *Sorter) ?[]Item {
        const len = self.items.len;
        if (self.width == 0) {
            const end = @min(self.position + run_length, len);
            std.mem.sortUnstable(Item, self.items[self.position..end], self.reverse, Item.lessThan);
            self.position = end;
        } else {
            const middle = @min(self.position + self.width, len);
            const end = @min(middle + self.width, len);
            self.merge(self.position, middle, end);
            self.position = end;
        }
        if (self.position < len) return null;
        if (self.width > 0) std.mem.swap([]Item, &self.items, &self.buffer);
        self.position = 0;
        self.width = if (self.width == 0) run_length else self.width * 2;
        return if (self.width >= len) self.items else null;
    }

    fn merge(self: *Sorter, start: usize, middle: usize, end: usize) void {
        var left = start;
        var right = middle;
        for (self.buffer[start..end]) |*to| {
            const take_right = left == middle or (right < end and Item.lessThan(self.reverse, self.items[right], self.items[left]));
            const from = if (take_right) &right else &left;
            to.* = self.items[from.*];
            from.* += 1;
        }
    }
};

test "a long list is sorted in steps" {
    const allocator = std.testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(allocator);
    defer arena.deinit();
    var random: std.Random.DefaultPrng = .init(1);
    for ([_]usize{ 0, 1, Sorter.run_length, Sorter.run_length + 1, 7 * Sorter.run_length + 5 }) |count| for ([_]bool{ false, true }) |reverse| {
        const items = try arena.allocator().alloc(Item, count);
        for (items) |*item| {
            // Few values, so that the hash often decides.
            item.key = .{ .number = @floatFromInt(random.random().uintLessThan(u8, 50)) };
            random.random().bytes(&item.hash);
        }
        const expected = try arena.allocator().dupe(Item, items);
        std.mem.sort(Item, expected, reverse, Item.lessThan);
        var sorter: Sorter = .{};
        try sorter.begin(arena.allocator(), items, reverse);
        const sorted = while (true) if (sorter.step()) |sorted| break sorted;
        try std.testing.expectEqual(count, sorted.len);
        for (expected, sorted) |want, got| try std.testing.expectEqualStrings(&want.hash, &got.hash);
    };
}

const SortKey = enum {
    // Text.
    name,
    hash,
    infohash_v1,
    infohash_v2,
    magnet_uri,
    state,
    category,
    tags,
    save_path,
    content_path,
    root_path,
    tracker,
    comment,
    created_by,
    share_limit_action,
    share_limits_mode,
    // Numbers.
    size,
    total_size,
    progress,
    dlspeed,
    upspeed,
    priority,
    num_seeds,
    num_complete,
    num_leechs,
    num_incomplete,
    ratio,
    popularity,
    eta,
    seq_dl,
    f_l_piece_prio,
    force_start,
    super_seeding,
    private,
    has_metadata,
    added_on,
    creation_date,
    completion_on,
    trackers_count,
    dl_limit,
    up_limit,
    downloaded,
    downloaded_session,
    uploaded,
    uploaded_session,
    amount_left,
    completed,
    piece_size,
    pieces_num,
    pieces_have,
    connections_count,
    connections_limit,
    total_wasted,
    ratio_limit,
    seeding_time_limit,
    max_ratio,
    max_seeding_time,
    availability,
    last_activity,
    seeding_time,
    time_active,
    reannounce,
    reannounce_in,
    auto_tmm,
    download_path,
    seen_complete,
    inactive_seeding_time_limit,
    max_inactive_seeding_time,
};

fn sortListKey(key: SortKey, fields: ListFields, allocator: std.mem.Allocator) !?Item.Key {
    return switch (key) {
        // The sort's tie-breaker already orders these by hash.
        .hash, .infohash_v1, .magnet_uri => .{ .number = 0 },
        // Copy text that can change or be freed before the sort finishes.
        .name => .{ .text = try allocator.dupe(u8, fields.name) },
        .category => .{ .text = try allocator.dupe(u8, fields.category) },
        .auto_tmm => .{ .number = toF64(@intFromBool(fields.auto_tmm)) },
        .tags => .{ .text = try allocator.dupe(u8, fields.tags) },
        .state => .{ .text = compat.torrentStateString(fields) },
        .total_size => .{ .number = toF64(fields.total_size) },
        .progress => .{ .number = fields.progress },
        .dlspeed => .{ .number = toF64(fields.download_speed) },
        .upspeed => .{ .number = toF64(fields.upload_speed) },
        .private => .{ .number = toF64(@intFromBool(fields.is_private)) },
        .has_metadata => .{ .number = toF64(@intFromBool(fields.has_metadata)) },
        .added_on => .{ .number = toF64(fields.added_on) },
        .time_active => .{ .number = toF64(fields.time_active) },
        else => null,
    };
}

fn sortText(key: SortKey, stat: *const Stats) ?[]const u8 {
    return switch (key) {
        .infohash_v2 => if (stat.info_hash_v2) |*hash| hash else "",
        .save_path => stat.save_path,
        .download_path => stat.download_path,
        .content_path => stat.content_name,
        .root_path => stat.root_name,
        .tracker => if (stat.trackers.len > 0) stat.trackers[0] else "",
        .comment => stat.comment,
        .created_by => stat.created_by,
        .share_limit_action => stat.share_limit_action.webapiName(),
        .share_limits_mode => "Default",
        else => null,
    };
}

fn sortNumber(key: SortKey, stat: *const Stats) f64 {
    return switch (key) {
        .size => toF64(compat.wantedSize(stat.*)),
        .priority => toF64(stat.queue_position),
        .num_seeds => toF64(stat.seeds_connected),
        .num_complete => toF64(stat.scrape_complete),
        .num_leechs, .connections_count => toF64(if (key == .num_leechs) stat.leechers_connected else stat.peers_connected),
        .num_incomplete => toF64(stat.scrape_incomplete),
        .ratio => stat.ratio,
        .popularity => stat.popularity,
        .eta => toF64(stat.eta orelse compat.unknown_eta),
        .seq_dl => toF64(@intFromBool(stat.sequential_download)),
        .f_l_piece_prio => toF64(@intFromBool(stat.first_last_piece_prio)),
        .force_start => toF64(@intFromBool(stat.force_start)),
        .super_seeding => toF64(@intFromBool(stat.super_seeding)),
        .creation_date => toF64(stat.creation_date orelse -1),
        .completion_on => toF64(stat.completion_on),
        .trackers_count => toF64(stat.trackers.len),
        .dl_limit => toF64(stat.dl_limit),
        .up_limit => toF64(stat.ul_limit),
        .downloaded => toF64(stat.total_downloaded),
        .downloaded_session => toF64(stat.session_downloaded),
        .uploaded => toF64(stat.total_uploaded),
        .uploaded_session => toF64(stat.session_uploaded),
        .amount_left => toF64(compat.wantedSize(stat.*) -| stat.bytes_downloaded),
        .completed => toF64(stat.bytes_downloaded),
        .piece_size => toF64(stat.piece_size),
        .pieces_num => toF64(stat.pieces_total),
        .pieces_have => toF64(stat.pieces_have),
        .connections_limit => toF64(stat.connections_limit),
        .total_wasted => toF64(stat.total_wasted),
        .ratio_limit => stat.ratio_limit,
        .seeding_time_limit => toF64(stat.seeding_time_limit),
        .inactive_seeding_time_limit => toF64(stat.inactive_seeding_time_limit),
        .max_ratio => stat.max_ratio,
        .max_seeding_time => toF64(stat.max_seeding_time),
        .max_inactive_seeding_time => toF64(stat.max_inactive_seeding_time),
        .availability => stat.availability,
        .last_activity => toF64(stat.last_activity),
        .seeding_time => toF64(stat.seeding_time),
        .reannounce, .reannounce_in => toF64(stat.reannounce_in),
        else => 0,
    };
}

fn toF64(value: anytype) f64 {
    return @floatFromInt(value);
}
