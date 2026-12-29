const std = @import("std");
const printReport = @import("logging").report;
const Clock = @import("../runtime/clock.zig").Clock;
const TorrentStats = @import("../daemon/torrent_session.zig").Stats;
const SessionManager = @import("../daemon/session_manager.zig").SessionManager;
const compat = @import("compat.zig");
const disk_space = @import("../storage/disk_space.zig");
const json_body = @import("json_body.zig");
const UtpSocket = @import("../net/utp.zig").UtpSocket;
const BodyStream = @import("body_stream.zig").BodyStream;
const TrackerIndex = @import("tracker_index.zig").TrackerIndex;
const Journal = @import("sync_journal.zig");

test {
    _ = @import("tracker_index.zig");
    _ = Journal;
}

/// What clients of /api/v2/sync/maindata know.
///
/// Remembers the last value of each torrent, category, tag and tracker, and the
/// response that first had it. So a client that polls every second or two gets
/// only what was added, changed or removed since the response it names.
pub const SyncState = struct {
    allocator: std.mem.Allocator,
    /// ID of the last response that was begun.
    current_rid: u64 = 0,
    /// Removals before this response are forgotten.
    oldest_rid: u64 = 0,
    /// Responses that are being made.
    walks: u32 = 0,
    torrents: Section = .{},
    categories: Section = .{},
    tags: Section = .{},
    trackers: Section = .{},
    membership: TrackerIndex = .{},
    free_space: FreeSpace = .{},

    /// More removals than this are forgotten when no response needs them.
    const max_removals = 1000;

    const Section = Journal;

    fn trackerChanged(self: *SyncState, url: []const u8, signature: ?u64) !void {
        if (signature) |value| {
            _ = try self.trackers.note(self.allocator, url, value, self.current_rid);
        } else if (self.trackers.entries.getIndex(url)) |i| {
            self.trackers.removeAt(i, self.current_rid);
        }
    }

    /// A failed index edit may have updated only some URLs. Drop the
    /// dependent revisions too. Readers with indices into the old layout
    /// must abort before their next step and retry with a full response.
    fn discardIndex(self: *SyncState) void {
        self.membership.deinit(self.allocator);
        self.torrents.deinit(self.allocator);
        self.trackers.deinit(self.allocator);
        self.oldest_rid = self.current_rid + 1;
    }

    pub fn init(allocator: std.mem.Allocator) SyncState {
        return .{ .allocator = allocator };
    }

    pub fn invalidateFreeSpace(self: *SyncState) void {
        self.free_space.expires = 0;
    }

    pub fn deinit(self: *SyncState) void {
        self.membership.deinit(self.allocator);
        inline for (.{ "torrents", "categories", "tags", "trackers" }) |name| @field(self, name).deinit(self.allocator);
    }

    /// The whole response at once, for a caller without an event loop. Returns
    /// an owned slice. `request_rid` is the ID that the client sent; 0 or an
    /// unknown one gets everything.
    pub fn computeDelta(self: *SyncState, session_manager: anytype, allocator: std.mem.Allocator, request_rid: u64) ![]u8 {
        const walk = try SyncWalk(@TypeOf(session_manager.*)).create(self, session_manager, request_rid);
        defer walk.deinit();
        var out: std.Io.Writer.Allocating = .init(allocator);
        errdefer out.deinit();
        while (try walk.next(&out.writer)) {}
        return out.toOwnedSlice();
    }

    /// The response that the client has, or null if it needs everything.
    fn begin(self: *SyncState, request_rid: u64) ?u64 {
        const removals = self.torrents.removals + self.categories.removals + self.tags.removals + self.trackers.removals;
        if (self.walks == 0 and removals > max_removals) {
            inline for (.{ "torrents", "categories", "tags", "trackers" }) |name| @field(self, name).forgetRemovals(self.allocator);
            self.oldest_rid = @max(self.oldest_rid, self.current_rid);
        }
        const known = request_rid > 0 and request_rid >= self.oldest_rid and request_rid <= self.current_rid;
        self.walks += 1;
        self.current_rid += 1;
        return if (known) request_rid else null;
    }
};

/// Makes one response of /api/v2/sync/maindata, in parts.
///
/// Two of them can be on their way at the same time, and each notes changes that
/// the other may have passed already. A change gets the newest ID, and a response
/// that was not alone gets the ID before its own. So its client may get a value
/// twice, but misses none. The same goes for a torrent that came back after this
/// response had passed it.
pub fn SyncWalk(comptime Manager: type) type {
    return struct {
        const Self = @This();

        /// Idle polls can fit in one send even when the scan takes many passes.
        /// Full updates still stream as soon as they fill a part.
        pub const min_chunk_bytes = 16 * 1024;

        state: *SyncState,
        manager: *Manager,
        /// The response that the client has. Null for a full update.
        base: ?u64,
        rid: u64,
        was_alone: bool,
        arena: std.heap.ArenaAllocator,
        /// Emptied after each torrent.
        scratch: std.heap.ArenaAllocator,
        torrents: []const [40]u8,
        /// A revision check and transfer-counter sample per current torrent.
        observed: usize = 0,
        initial_deletions: u64,
        repeat: bool = false,
        sum: Manager.TransferInfo = .{},
        json: std.json.Stringify = undefined,
        stage: enum { torrents, reconcile, removed_torrents, trackers, removed_trackers, end } = .torrents,
        next_index: usize = 0,
        selection: Journal.Selection = .{},
        /// A URL can have thousands of members. Copy only the unfinished
        /// suffix if we have to yield in the middle of its array.
        pending: std.ArrayList([40]u8) = .empty,
        next_user: usize = 0,
        /// A test makes it small.
        part_torrents: usize = BodyStream.part_torrents,

        pub fn create(state: *SyncState, manager: *Manager, request_rid: u64) !*Self {
            const gpa = state.allocator;
            const self = try gpa.create(Self);
            errdefer gpa.destroy(self);
            var arena: std.heap.ArenaAllocator = .init(gpa);
            errdefer arena.deinit();
            const torrents = try manager.listTorrents(arena.allocator());
            const base = state.begin(request_rid);
            self.* = .{
                .state = state,
                .manager = manager,
                .base = base,
                .rid = state.current_rid,
                .was_alone = state.walks == 1,
                .initial_deletions = state.torrents.deletions,
                .arena = arena,
                .scratch = .init(gpa),
                .torrents = torrents,
            };
            return self;
        }

        pub fn deinit(self: *Self) void {
            self.state.walks -= 1;
            self.pending.deinit(self.state.allocator);
            self.scratch.deinit();
            self.arena.deinit();
            self.state.allocator.destroy(self);
        }

        pub fn isShort(self: *const Self) bool {
            return self.torrents.len <= BodyStream.part_torrents;
        }

        pub fn next(self: *Self, out: *std.Io.Writer) BodyStream.Error!bool {
            if (self.rid < self.state.oldest_rid) return error.OutOfMemory;
            switch (self.stage) {
                .torrents => try self.writeTorrents(out),
                .reconcile => try self.reconcile(),
                .removed_torrents => try self.writeRemovedTorrents(out),
                .trackers => try self.writeTrackers(out),
                .removed_trackers => try self.writeRemovedTrackers(out),
                .end => {
                    try self.writeEnd();
                    return false;
                },
            }
            return true;
        }

        fn isNew(self: *const Self, rid: u64) bool {
            return rid > self.base orelse return true;
        }

        fn writeTorrents(self: *Self, out: *std.Io.Writer) !void {
            const json = &self.json;
            if (self.next_index == 0) {
                json.* = .{ .writer = out };
                try json.beginObject();
                try json.objectField("full_update");
                try json.write(self.base == null);
                try json.objectField("torrents");
                try json.beginObject();
            }
            const begin = out.end;
            const end = @min(self.next_index + self.part_torrents, self.torrents.len);
            while (self.next_index < end and out.end - begin < BodyStream.part_bytes) {
                const hash = &self.torrents[self.next_index];
                self.next_index += 1;
                const stat = try self.observe(hash) orelse continue;
                defer _ = self.scratch.reset(.retain_capacity);
                try json.objectField(hash);
                try compat.writeTorrentJson(self.scratch.allocator(), json, stat, false);
            }
            if (self.next_index < self.torrents.len) return;
            try json.endObject();
            try json.objectField("torrents_removed");
            try json.beginArray();
            self.next_index = 0;
            // With no intervening removals every observed hash is still in
            // the journal. Only then does a count prove we saw every live row.
            const journal = &self.state.torrents;
            if (self.observed != journal.live() or self.initial_deletions != journal.deletions) {
                self.stage = .reconcile;
            } else self.beginRemovals();
        }

        /// The RID tells us what this client has. The revision tells us if
        /// building and hashing a full row can discover anything new. Older
        /// clients still get the current row after another client observed it.
        fn observe(self: *Self, hash: *const [40]u8) !?TorrentStats {
            const state = self.state;
            const prior = state.torrents.entries.getPtr(hash);
            var revision: u64 = 0;
            const stat = if (@hasDecl(Manager, "getSyncTorrent")) stat: {
                const previous = if (prior) |p| if (p.exists and !self.isNew(p.rid)) p.revision else null else null;
                const row = self.manager.getSyncTorrent(hash, previous) catch return null;
                self.observed += 1;
                self.sum.addTorrent(row.counters);
                revision = row.revision;
                if (row.stats) |stats| break :stat stats;
                const entry = prior.?;
                entry.observed = self.rid;
                return null;
            } else stat: {
                // Small test and TUI managers supply only full rows.
                const stats = self.manager.getStats(hash) catch return null;
                self.observed += 1;
                self.sum.addTorrent(stats);
                break :stat stats;
            };
            const signature = statsHash(stat);
            const changed = if (prior) |p| !p.exists or p.hash != signature else true;
            const entry = try state.torrents.note(state.allocator, hash, signature, state.current_rid);
            entry.revision = revision;
            entry.observed = self.rid;
            if (changed) {
                errdefer state.discardIndex();
                _ = try state.membership.replace(state.allocator, hash.*, stat.trackers, state, SyncState.trackerChanged);
            }
            return if (self.isNew(entry.rid)) stat else null;
        }

        fn reconcile(self: *Self) !void {
            const state = self.state;
            const entries = &state.torrents.entries;
            const end = @min(self.next_index + 4 * self.part_torrents, entries.count());
            while (self.next_index < end) : (self.next_index += 1) {
                const entry = &entries.values()[self.next_index];
                if (!entry.exists or entry.observed == self.rid) continue;
                const hash = entries.keys()[self.next_index][0..40].*;
                if (self.manager.hasTorrent(&hash)) {
                    // This hash may have returned since our key snapshot.
                    // Keep its change ahead of this response's cursor.
                    if (self.isNew(entry.rid)) {
                        state.torrents.touch(@intCast(self.next_index), state.current_rid);
                        self.repeat = true;
                    }
                    continue;
                }
                state.torrents.removeAt(self.next_index, state.current_rid);
                errdefer state.discardIndex();
                _ = try state.membership.remove(state.allocator, hash, state, SyncState.trackerChanged);
            }
            if (end == entries.count()) self.beginRemovals();
        }

        fn beginRemovals(self: *Self) void {
            self.next_index = 0;
            self.stage = .removed_torrents;
            if (self.state.torrents.removals > 0) self.selection.select(&self.state.torrents, self.base);
        }

        fn writeRemovedTorrents(self: *Self, out: *std.Io.Writer) !void {
            if (!try self.writeTombstones(&self.state.torrents, out)) return;
            try self.writeNames();
            try self.json.objectField("trackers");
            try self.json.beginObject();
            self.selection.select(&self.state.trackers, self.base);
            self.stage = .trackers;
        }

        /// A fresh full view also needs corrections for rows removed by an
        /// overlapping walk after this response started writing them.
        fn writeTombstones(self: *Self, journal: *const Journal, out: *std.Io.Writer) !bool {
            const begin = out.end;
            if (journal.removals != 0) {
                const end = @min(self.next_index + 4 * self.part_torrents, self.selection.len);
                while (self.next_index < end) : (self.next_index += 1) {
                    if (out.end - begin >= BodyStream.part_bytes) return false;
                    const i = self.selection.at(self.next_index);
                    const entry = journal.entries.values()[i];
                    if (!entry.exists and entry.rid > (self.base orelse self.rid - 1)) {
                        try self.json.write(json_body.text(journal.entries.keys()[i]));
                    }
                }
                if (end < self.selection.len) return false;
            }
            try self.json.endArray();
            self.next_index = 0;
            return true;
        }

        fn writeNames(self: *Self) !void {
            const json = &self.json;
            const gpa = self.state.allocator;
            const rid = self.state.current_rid;
            self.manager.mutex.lock();
            defer self.manager.mutex.unlock();
            const categories = &self.manager.category_store.categories;
            const tags = &self.manager.tag_store.tags;

            try json.objectField("categories");
            try json.beginObject();
            var category_iter = categories.valueIterator();
            while (category_iter.next()) |category| {
                var signature = std.hash.Wyhash.init(0);
                std.hash.autoHashStrat(&signature, .{
                    category.save_path,          category.download_path,               @as(u64, @bitCast(category.ratio_limit)),
                    category.seeding_time_limit, category.inactive_seeding_time_limit, category.share_limit_action,
                    category.share_limits_mode,
                }, .DeepRecursive);
                if (!self.isNew((try self.state.categories.note(gpa, category.name, signature.final(), rid)).rid)) continue;
                try json_body.text(category.name).writeField(json);
                try json.write(category.json());
            }
            try json.endObject();
            try self.writeRemoved("categories", categories);

            try json.objectField("tags");
            try json.beginArray();
            var tag_iter = tags.keyIterator();
            while (tag_iter.next()) |tag| {
                if (self.isNew((try self.state.tags.note(gpa, tag.*, 0, rid)).rid)) try json.write(json_body.text(tag.*));
            }
            try json.endArray();
            try self.writeRemoved("tags", tags);
        }

        /// Writes the names that the client has and that are not in `present`.
        fn writeRemoved(self: *Self, comptime name: []const u8, present: anytype) !void {
            const section = &@field(self.state, name);
            try self.json.objectField(name ++ "_removed");
            try self.json.beginArray();
            for (section.entries.keys(), section.entries.values(), 0..) |key, *entry, i| {
                if (entry.exists and !present.contains(key)) section.removeAt(i, self.state.current_rid);
                if (!entry.exists and self.base != null and self.isNew(entry.rid)) try self.json.write(json_body.text(key));
            }
            try self.json.endArray();
        }

        fn writeTrackers(self: *Self, out: *std.Io.Writer) !void {
            const json = &self.json;
            const begin = out.end;
            const entries = &self.state.trackers.entries;
            const end = @min(self.next_index + self.part_torrents, self.selection.len);
            while (self.next_index < end) : (self.next_index += 1) {
                if (out.end - begin >= BodyStream.part_bytes) return;
                const i = self.selection.at(self.next_index);
                const members = if (self.pending.items.len != 0) self.pending.items else members: {
                    const entry = entries.values()[i];
                    if (!entry.exists or !self.isNew(entry.rid)) continue;
                    const url = entries.keys()[i];
                    const view = self.state.membership.get(url).?;
                    try json_body.text(url).writeField(json);
                    try json.beginArray();
                    break :members view.members;
                };
                while (self.next_user < members.len) {
                    if (out.end - begin >= BodyStream.part_bytes) {
                        if (self.pending.items.len == 0) {
                            try self.pending.appendSlice(self.state.allocator, members[self.next_user..]);
                            self.next_user = 0;
                        }
                        return;
                    }
                    try json.write(&members[self.next_user]);
                    self.next_user += 1;
                }
                try json.endArray();
                self.pending.clearRetainingCapacity();
                self.next_user = 0;
            }
            if (end < self.selection.len) return;
            try json.endObject();
            try json.objectField("trackers_removed");
            try json.beginArray();
            self.next_index = 0;
            self.stage = .removed_trackers;
        }

        fn writeRemovedTrackers(self: *Self, out: *std.Io.Writer) !void {
            if (try self.writeTombstones(&self.state.trackers, out)) self.stage = .end;
        }

        fn writeEnd(self: *Self) !void {
            const json = &self.json;
            const transfer = self.manager.withLoopInfo(self.sum);
            try json.objectField("server_state");
            try json.write(ServerState{
                .connection_status = transfer.connection_status.text(),
                .dht_nodes = transfer.dht_nodes,
                .dl_info_speed = transfer.dl_speed,
                .up_info_speed = transfer.ul_speed,
                .dl_info_data = transfer.dl_session,
                .up_info_data = transfer.ul_session,
                .dl_rate_limit = transfer.dl_limit,
                .up_rate_limit = transfer.ul_limit,
                .alltime_dl = transfer.dl_data,
                .alltime_ul = transfer.ul_data,
                .global_ratio = .{ .uploaded = transfer.ul_data, .downloaded = transfer.dl_data },
                .queueing = self.manager.queue_manager.config.enabled,
                .free_space_on_disk = self.state.free_space.get(self.manager),
                .total_peer_connections = transfer.total_peer_connections,
            });
            const is_whole = self.was_alone and !self.repeat and self.state.current_rid == self.rid;
            try json.objectField("rid");
            try json.write(if (is_whole) self.rid else self.rid - 1);
            try json.endObject();
        }
    };
}

const ServerState = struct {
    connection_status: []const u8 = "disconnected",
    dht_nodes: usize,
    dl_info_speed: u64,
    up_info_speed: u64,
    dl_info_data: u64,
    up_info_data: u64,
    dl_rate_limit: u64,
    up_rate_limit: u64,
    alltime_dl: u64,
    alltime_ul: u64,
    global_ratio: Ratio,
    queueing: bool,
    use_alt_speed_limits: bool = false,
    use_subcategories: bool = false,
    refresh_interval: u16 = 1500,
    free_space_on_disk: u64,
    total_peer_connections: u16,
    last_external_address_v4: []const u8 = "",
    last_external_address_v6: []const u8 = "",
    // varuna has no such disk queue or cache.
    average_time_queue: u64 = 0,
    queued_io_jobs: u64 = 0,
    total_buffers_size: u64 = 0,
    total_queued_size: u64 = 0,
    total_wasted_session: u64 = 0,
    queued_tracker_announces: u64 = 0,
    request_latency: u32 = 0,
    session_state: bool = false,
    read_cache_hits: []const u8 = "0",
    read_cache_overload: []const u8 = "0",
    write_cache_overload: []const u8 = "0",

    /// A string, and "-" without downloads, as in qBittorrent.
    const Ratio = struct {
        uploaded: u64,
        downloaded: u64,

        pub fn jsonStringify(self: Ratio, writer: anytype) !void {
            if (self.downloaded == 0 or self.uploaded == 0) return writer.write("-");
            const ratio = @as(f64, @floatFromInt(self.uploaded)) / @as(f64, @floatFromInt(self.downloaded));
            try writer.print("\"{d:.2}\"", .{ratio});
        }
    };
};

/// Free space of a directory's filesystem. Asks the kernel at most once in ten
/// seconds, and only when a client asks. io_uring has no such operation, so this
/// is a direct call; see DECISIONS.md.
const FreeSpace = struct {
    value: u64 = 0,
    expires: i64 = 0,

    /// Shown where the free space is not known.
    const unknown: u64 = 100 * 1024 * 1024 * 1024;

    fn get(self: *FreeSpace, manager: anytype) u64 {
        const now = Clock.realClock().now();
        if (now >= self.expires) {
            self.value = disk_space.availableWithin(manager.roots, manager.default_save_path) orelse unknown;
            self.expires = now + 10;
        }
        return self.value;
    }
};

/// Delta sync state for /api/v2/sync/torrentPeers.
/// Snapshots are scoped by torrent hash so rid-based polling can return only
/// changed peers and removed peer keys.
pub const PeerSyncState = struct {
    allocator: std.mem.Allocator,
    current_rid: u64 = 0,
    snapshots: [max_snapshots]?Snapshot = @as([max_snapshots]?Snapshot, @splat(null)),

    const max_snapshots = 100;

    const Snapshot = struct {
        rid: u64,
        torrent_hash: [40]u8,
        peer_hashes: PeerEndpointKey.Map,
        /// Heap keys are rare (endpoint strings longer than 64 bytes).
        /// Skipping the map walk keeps deinit O(1) for real peers.
        has_heap_keys: bool = false,

        fn deinit(self: *Snapshot, allocator: std.mem.Allocator) void {
            if (self.has_heap_keys) {
                var iter = self.peer_hashes.keyIterator();
                while (iter.next()) |key| key.deinit(allocator);
            }
            self.peer_hashes.deinit(allocator);
        }
    };

    pub fn init(allocator: std.mem.Allocator) PeerSyncState {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *PeerSyncState) void {
        for (&self.snapshots) |*slot| {
            if (slot.*) |*snap| {
                snap.deinit(self.allocator);
                slot.* = null;
            }
        }
    }

    pub fn computeDelta(
        self: *PeerSyncState,
        session_manager: anytype,
        allocator: std.mem.Allocator,
        torrent_hash: []const u8,
        request_rid: u64,
    ) ![]u8 {
        const SessionManagerType = @TypeOf(session_manager.*);
        const peers = try session_manager.getTorrentPeers(allocator, torrent_hash);
        defer SessionManagerType.freePeerInfos(allocator, peers);

        const prev_snapshot = self.getSnapshot(request_rid, torrent_hash);
        const full_update = request_rid == 0 or prev_snapshot == null;

        const response_rid = self.current_rid + 1;
        var current: Snapshot = .{
            .rid = response_rid,
            .torrent_hash = if (torrent_hash.len == 40) torrent_hash[0..40].* else @splat(0),
            .peer_hashes = .empty,
        };
        errdefer current.deinit(self.allocator);
        try current.peer_hashes.ensureTotalCapacity(self.allocator, @intCast(peers.len));

        const estimate = @min(128 +| peers.len *| @as(usize, if (full_update) 512 else 64), 1024 * 1024);
        var out = try std.Io.Writer.Allocating.initCapacity(allocator, estimate);
        errdefer out.deinit();

        var json: std.json.Stringify = .{ .writer = &out.writer, .options = .{} };

        try json.beginObject();
        try json.objectField("rid");
        try json.write(response_rid);
        try json.objectField("full_update");
        try json.write(full_update);
        try json.objectField("peers");
        try json.beginObject();

        for (peers) |peer| {
            // Several connections can share the WebAPI's address and port.
            // The first slot represents the endpoint in both the reply and
            // the snapshot, even if it is unchanged since the last poll.
            var key = try PeerEndpointKey.fromPeer(self.allocator, peer.ip, peer.port);
            const entry = current.peer_hashes.getOrPut(self.allocator, key) catch |err| {
                key.deinit(self.allocator);
                return err;
            };
            if (entry.found_existing) {
                key.deinit(self.allocator);
                continue;
            }
            if (key.isHeap()) current.has_heap_keys = true;
            const hash = peerHash(peer);
            entry.value_ptr.* = hash;
            if (prev_snapshot) |prev| {
                if (prev.peer_hashes.get(key) == hash) continue;
            }
            try json.objectField(key.slice());
            try json.write(peerJson(peer));
        }
        try json.endObject();

        try json.objectField("peers_removed");
        try json.beginArray();
        if (prev_snapshot) |prev| {
            var iter = prev.peer_hashes.keyIterator();
            while (iter.next()) |key| {
                if (!current.peer_hashes.contains(key.*)) {
                    try json.write(key.slice());
                }
            }
        }
        try json.endArray();

        try json.objectField("show_flags");
        try json.write(true);
        try json.endObject();
        // Publish only complete snapshots. The previous rid may occupy
        // this same slot until the last removal has been written.
        const body = try out.toOwnedSlice();
        self.current_rid = response_rid;
        if (torrent_hash.len == 40) {
            const slot = response_rid % max_snapshots;
            if (self.snapshots[slot]) |*old| old.deinit(self.allocator);
            self.snapshots[slot] = current;
        } else current.deinit(self.allocator);
        return body;
    }

    fn getSnapshot(self: *const PeerSyncState, rid: u64, torrent_hash: []const u8) ?*const Snapshot {
        if (rid == 0 or torrent_hash.len != 40) return null;
        const slot = rid % max_snapshots;
        if (self.snapshots[slot]) |*snap| {
            if (snap.rid == rid and std.mem.eql(u8, snap.torrent_hash[0..], torrent_hash)) return snap;
        }
        return null;
    }
};

/// Hash of everything a client sees of a torrent, except the values that change
/// every second even when nothing happens.
fn statsHash(stat: TorrentStats) u64 {
    var hasher = std.hash.Wyhash.init(0);
    inline for (comptime std.meta.fieldNames(TorrentStats)) |name| {
        if (comptime std.mem.eql(u8, name, "seeding_time") or
            std.mem.eql(u8, name, "inactive_seeding_time") or
            std.mem.eql(u8, name, "time_active") or
            std.mem.eql(u8, name, "popularity") or
            std.mem.eql(u8, name, "reannounce_in")) continue;
        const value = @field(stat, name);
        if (@TypeOf(value) == f64) {
            hasher.update(std.mem.asBytes(&value));
        } else {
            std.hash.autoHashStrat(&hasher, value, .DeepRecursive);
        }
    }
    return hasher.final();
}

fn peerHash(peer: anytype) u64 {
    var hasher = std.hash.Wyhash.init(0);
    hasher.update(peer.ip);
    hasher.update(std.mem.asBytes(&peer.port));
    hasher.update(peer.state);
    hasher.update(peer.mode);
    hasher.update(peer.transport);
    hasher.update(peer.client);
    hasher.update(peer.flags);
    hasher.update(std.mem.asBytes(&peer.dl_speed));
    hasher.update(std.mem.asBytes(&peer.ul_speed));
    hasher.update(std.mem.asBytes(&peer.downloaded));
    hasher.update(std.mem.asBytes(&peer.uploaded));
    hasher.update(std.mem.asBytes(&peer.progress));
    hasher.update(std.mem.asBytes(&peer.upload_only));
    hasher.update(std.mem.asBytes(&peer.hashfails));
    hasher.update(std.mem.asBytes(&peer.availability_known));
    hasher.update(std.mem.asBytes(&peer.availability_count));
    hasher.update(std.mem.asBytes(&peer.availability_pieces));
    hasher.update(std.mem.asBytes(&peer.current_piece));
    hasher.update(std.mem.asBytes(&peer.next_piece));
    hasher.update(std.mem.asBytes(&peer.inflight_requests));
    hasher.update(std.mem.asBytes(&peer.request_target_depth));
    hasher.update(std.mem.asBytes(&peer.request_age_secs));
    hasher.update(std.mem.asBytes(&peer.last_piece_age_secs));
    hasher.update(std.mem.asBytes(&peer.pipeline_sent));
    hasher.update(std.mem.asBytes(&peer.next_pipeline_sent));
    hasher.update(std.mem.asBytes(&peer.blocks_received));
    hasher.update(std.mem.asBytes(&peer.blocks_expected));
    hasher.update(std.mem.asBytes(&peer.send_pending));
    hasher.update(std.mem.asBytes(&peer.recv_pending));
    hasher.update(std.mem.asBytes(&peer.connect_pending));
    hasher.update(std.mem.asBytes(&peer.peer_choking));
    hasher.update(std.mem.asBytes(&peer.am_interested));
    hasher.update(std.mem.asBytes(&peer.extensions_supported));
    hasher.update(std.mem.asBytes(&peer.utp_cwnd));
    hasher.update(std.mem.asBytes(&peer.utp_bytes_in_flight));
    hasher.update(std.mem.asBytes(&peer.utp_out_buf_count));
    hasher.update(std.mem.asBytes(&peer.utp_pending_send_bytes));
    hasher.update(std.mem.asBytes(&peer.utp_rto_us));
    if (peer.utp) |utp| {
        var steady = utp;
        steady.timer_age_ms = 0;
        steady.silence_ms = 0;
        std.hash.autoHash(&hasher, steady);
    }
    return hasher.final();
}

/// A peer endpoint key ("ip:port" or "[ipv6]:port") stored inline when it fits.
/// Real endpoints fit well within 64 bytes, so snapshots avoid per-peer heap
/// allocations and can be freed without walking the map. Rare longer strings
/// fall back to heap storage with identical behavior.
const PeerEndpointKey = union(enum) {
    inline_buf: Inline,
    heap: []u8,

    pub const max_inline = 64;

    const Inline = struct {
        len: u8,
        buf: [max_inline]u8,
    };

    pub const Context = struct {
        pub fn hash(_: Context, key: PeerEndpointKey) u64 {
            return std.hash.Wyhash.hash(0, key.slice());
        }

        pub fn eql(_: Context, a: PeerEndpointKey, b: PeerEndpointKey) bool {
            return std.mem.eql(u8, a.slice(), b.slice());
        }
    };

    pub const Map = std.HashMapUnmanaged(PeerEndpointKey, u64, Context, 80);

    fn fromPeer(allocator: std.mem.Allocator, ip: []const u8, port: u16) !PeerEndpointKey {
        const bracketed = std.mem.indexOfScalar(u8, ip, ':') != null and !std.mem.startsWith(u8, ip, "[");
        var buf: [max_inline]u8 = undefined;
        const formatted = if (bracketed)
            std.fmt.bufPrint(&buf, "[{s}]:{d}", .{ ip, port })
        else
            std.fmt.bufPrint(&buf, "{s}:{d}", .{ ip, port });
        if (formatted) |bytes| {
            var key: PeerEndpointKey = .{ .inline_buf = .{ .len = @intCast(bytes.len), .buf = undefined } };
            @memcpy(key.inline_buf.buf[0..bytes.len], bytes);
            return key;
        } else |_| {
            const owned = if (bracketed)
                try std.fmt.allocPrint(allocator, "[{s}]:{d}", .{ ip, port })
            else
                try std.fmt.allocPrint(allocator, "{s}:{d}", .{ ip, port });
            return .{ .heap = owned };
        }
    }

    fn slice(self: *const PeerEndpointKey) []const u8 {
        if (self.* == .inline_buf) return self.inline_buf.buf[0..self.inline_buf.len];
        return self.heap;
    }

    fn isHeap(self: *const PeerEndpointKey) bool {
        return self.* == .heap;
    }

    fn deinit(self: *PeerEndpointKey, allocator: std.mem.Allocator) void {
        if (self.* == .heap) allocator.free(self.heap);
    }
};

const PeerJson = struct {
    client: json_body.Text,
    connection: []const u8 = "",
    country: []const u8 = "",
    country_code: []const u8 = "",
    dl_speed: u64,
    downloaded: u64,
    files: []const u8 = "",
    flags: []const u8,
    flags_desc: []const u8 = "",
    hashfails: u8,
    ip: []const u8,
    port: u16,
    progress: f64,
    relevance: u8 = 1,
    up_speed: u64,
    uploaded: u64,
    upload_only: bool,
    state: []const u8,
    mode: []const u8,
    transport: []const u8,
    availability_known: bool,
    availability_count: u32,
    availability_pieces: u32,
    current_piece: ?u32,
    next_piece: ?u32,
    inflight_requests: u32,
    request_target_depth: u32,
    request_age_secs: i64,
    last_piece_age_secs: i64,
    pipeline_sent: u32,
    next_pipeline_sent: u32,
    blocks_received: u32,
    blocks_expected: u32,
    send_pending: bool,
    recv_pending: bool,
    connect_pending: bool,
    peer_choking: bool,
    am_interested: bool,
    extensions_supported: bool,
    utp_cwnd: u32,
    utp_bytes_in_flight: u32,
    utp_out_buf_count: u16,
    utp_pending_send_bytes: u32,
    utp_rto_us: u32,
    utp: ?UtpSocket.Snapshot,
};

fn peerJson(peer: anytype) PeerJson {
    return .{
        .client = json_body.text(peer.client),
        .dl_speed = peer.dl_speed,
        .downloaded = peer.downloaded,
        .flags = peer.flags,
        .hashfails = peer.hashfails,
        .ip = peer.ip,
        .port = peer.port,
        .progress = peer.progress,
        .up_speed = peer.ul_speed,
        .uploaded = peer.uploaded,
        .upload_only = peer.upload_only,
        .state = peer.state,
        .mode = peer.mode,
        .transport = peer.transport,
        .availability_known = peer.availability_known,
        .availability_count = peer.availability_count,
        .availability_pieces = peer.availability_pieces,
        .current_piece = peer.current_piece,
        .next_piece = peer.next_piece,
        .inflight_requests = peer.inflight_requests,
        .request_target_depth = peer.request_target_depth,
        .request_age_secs = peer.request_age_secs,
        .last_piece_age_secs = peer.last_piece_age_secs,
        .pipeline_sent = peer.pipeline_sent,
        .next_pipeline_sent = peer.next_pipeline_sent,
        .blocks_received = peer.blocks_received,
        .blocks_expected = peer.blocks_expected,
        .send_pending = peer.send_pending,
        .recv_pending = peer.recv_pending,
        .connect_pending = peer.connect_pending,
        .peer_choking = peer.peer_choking,
        .am_interested = peer.am_interested,
        .extensions_supported = peer.extensions_supported,
        .utp_cwnd = peer.utp_cwnd,
        .utp_bytes_in_flight = peer.utp_bytes_in_flight,
        .utp_out_buf_count = peer.utp_out_buf_count,
        .utp_pending_send_bytes = peer.utp_pending_send_bytes,
        .utp_rto_us = peer.utp_rto_us,
        .utp = peer.utp,
    };
}

// ── Tests ─────────────────────────────────────────────────

/// Holds only what computeDelta reads.
const FakeManager = struct {
    const TransferInfo = SessionManager.TransferInfo;

    mutex: struct {
        fn lock(_: *@This()) void {}
        fn unlock(_: *@This()) void {}
    } = .{},
    stats: []const TorrentStats = &.{},
    category_store: @import("../daemon/categories.zig").CategoryStore,
    tag_store: @import("../daemon/categories.zig").TagStore,
    queue_manager: struct { config: struct { enabled: bool = false } = .{} } = .{},
    default_save_path: []const u8 = "/",
    roots: @import("../storage/path_confinement.zig").Roots = .{},

    pub fn listTorrents(self: *FakeManager, allocator: std.mem.Allocator) ![][40]u8 {
        const hashes = try allocator.alloc([40]u8, self.stats.len);
        for (hashes, self.stats) |*hash, stat| hash.* = stat.info_hash_hex;
        return hashes;
    }

    pub fn getStats(self: *FakeManager, hash: []const u8) !TorrentStats {
        for (self.stats) |stat| if (std.mem.eql(u8, &stat.info_hash_hex, hash)) return stat;
        return error.TorrentNotFound;
    }

    pub fn hasTorrent(self: *FakeManager, hash: []const u8) bool {
        return if (self.getStats(hash)) |_| true else |_| false;
    }

    pub fn withLoopInfo(_: *FakeManager, sum: TransferInfo) TransferInfo {
        return sum;
    }
};

const Delta = struct {
    const Names = std.json.ArrayHashMap(std.json.Value);

    rid: u64,
    full_update: bool,
    torrents: Names,
    torrents_removed: []const []const u8,
    categories: Names,
    categories_removed: []const []const u8,
    tags: []const []const u8,
    tags_removed: []const []const u8,
    trackers: Names,
    trackers_removed: []const []const u8,
};

test "maindata sends what was added, changed and removed" {
    const allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const Sync = struct {
        fn get(state: *SyncState, manager: *FakeManager, scratch: std.mem.Allocator, rid: u64) !Delta {
            const body = try state.computeDelta(manager, scratch, rid);
            return std.json.parseFromSliceLeaky(Delta, scratch, body, .{ .ignore_unknown_fields = true });
        }
    };
    const a = arena.allocator();

    var state = SyncState.init(allocator);
    defer state.deinit();
    var manager: FakeManager = .{ .category_store = .init(allocator), .tag_store = .init(allocator) };
    defer manager.category_store.deinit();
    defer manager.tag_store.deinit();

    const one: TorrentStats = .{
        .state = .downloading,
        .progress = 0.5,
        .info_hash_hex = @splat('1'),
        .trackers = &.{ "http://a", "http://b" },
    };
    var two = one;
    two.info_hash_hex = @splat('2');
    manager.stats = &.{ one, two };
    try manager.category_store.create("tv", .{ .save_path = "/tv" });
    try manager.category_store.create("film", .{});
    try manager.tag_store.create("x");

    const full = try Sync.get(&state, &manager, a, 0);
    try std.testing.expect(full.full_update);
    try std.testing.expectEqual(2, full.torrents.map.count());
    try std.testing.expectEqual(2, full.categories.map.count());
    try std.testing.expectEqual(2, full.trackers.map.count());
    try std.testing.expectEqual(1, full.tags.len);

    // The time spent seeding and active changes every second and does not count.
    two.seeding_time = 5;
    two.time_active = 7;
    manager.stats = &.{ one, two };
    const same = try Sync.get(&state, &manager, a, full.rid);
    try std.testing.expect(!same.full_update);
    try std.testing.expectEqual(0, same.torrents.map.count());
    try std.testing.expectEqual(0, same.categories.map.count());
    try std.testing.expectEqual(0, same.trackers.map.count());
    try std.testing.expectEqual(0, same.tags.len);

    two.auto_tmm = true;
    manager.stats = &.{ one, two };
    try manager.category_store.edit("tv", .{ .download_path = .disabled });
    const management = try Sync.get(&state, &manager, a, same.rid);
    try std.testing.expect(management.torrents.map.contains(&two.info_hash_hex));
    try std.testing.expect(management.categories.map.contains("tv"));

    two.name = "renamed";
    two.trackers = &.{"http://a"};
    manager.stats = &.{two};
    try manager.category_store.edit("tv", .{ .save_path = "/other" });
    manager.category_store.remove("film");
    manager.tag_store.delete("x");
    try manager.tag_store.create("y");

    // An older response is still a valid base.
    const changed = try Sync.get(&state, &manager, a, full.rid);
    try std.testing.expect(!changed.full_update);
    try std.testing.expectEqual(1, changed.torrents.map.count());
    try std.testing.expect(changed.torrents.map.contains(&two.info_hash_hex));
    try std.testing.expectEqualDeep(&[_][]const u8{&one.info_hash_hex}, changed.torrents_removed);
    try std.testing.expect(changed.categories.map.contains("tv"));
    try std.testing.expectEqualDeep(&[_][]const u8{"film"}, changed.categories_removed);
    try std.testing.expectEqualDeep(&[_][]const u8{"y"}, changed.tags);
    try std.testing.expectEqualDeep(&[_][]const u8{"x"}, changed.tags_removed);
    try std.testing.expect(changed.trackers.map.contains("http://a"));
    try std.testing.expectEqualDeep(&[_][]const u8{"http://b"}, changed.trackers_removed);

    // A response that never was gets everything.
    try std.testing.expect((try Sync.get(&state, &manager, a, 1 << 60)).full_update);
}

test "maindata resumes from a full snapshot after an index allocation fails" {
    const a = std.testing.allocator;
    var bad = std.testing.FailingAllocator.init(a, .{});
    var state = SyncState.init(bad.allocator());
    defer state.deinit();
    var row: TorrentStats = .{ .info_hash_hex = @splat('a'), .state = .seeding, .progress = 1, .trackers = &.{"one"} };
    var manager: FakeManager = .{ .stats = (&row)[0..1], .category_store = .init(a), .tag_store = .init(a) };
    a.free(try state.computeDelta(&manager, a, 0));
    const rid = state.current_rid;
    const slow = try SyncWalk(FakeManager).create(&state, &manager, rid);
    defer slow.deinit();
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    try std.testing.expect(try slow.next(&out.writer));

    row.trackers = &.{ "one", "two" };
    const failed = try SyncWalk(FakeManager).create(&state, &manager, rid);
    defer failed.deinit();
    var second: std.Io.Writer.Allocating = .init(a);
    defer second.deinit();
    bad.fail_index = bad.alloc_index;
    try std.testing.expectError(error.OutOfMemory, failed.next(&second.writer));
    bad.fail_index = std.math.maxInt(usize);
    try std.testing.expectError(error.OutOfMemory, slow.next(&out.writer));
    const body = try state.computeDelta(&manager, a, rid);
    defer a.free(body);
    const response = try std.json.parseFromSlice(Delta, a, body, .{ .ignore_unknown_fields = true });
    defer response.deinit();
    try std.testing.expect(response.value.full_update);
    try std.testing.expectEqual(2, response.value.trackers.map.count());
    try std.testing.expectEqual(1, response.value.torrents.map.count());
}

test "maindata keeps a streamed tracker array intact when the index changes between chunks" {
    const a = std.testing.allocator;
    var state = SyncState.init(a);
    defer state.deinit();
    var manager: FakeManager = .{ .category_store = .init(a), .tag_store = .init(a) };
    const walk = try SyncWalk(FakeManager).create(&state, &manager, 0);
    defer walk.deinit();
    const count = BodyStream.part_bytes / 40 + 32;
    var hash: [40]u8 = undefined;
    for (0..count) |i| {
        _ = try std.fmt.bufPrint(&hash, "{d:0>40}", .{i});
        _ = try state.membership.replace(a, hash, &.{"shared"}, &state, SyncState.trackerChanged);
    }
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    walk.json = .{ .writer = &out.writer };
    try walk.json.beginObject();
    try walk.json.objectField("trackers");
    try walk.json.beginObject();
    walk.stage = .trackers;
    walk.selection.select(&state.trackers, null);
    try std.testing.expect(try walk.next(&out.writer));
    try std.testing.expect(walk.pending.items.len > 0);
    // Removing the first member moves the last into a slot we already sent.
    _ = try state.membership.remove(a, @splat('0'), &state, SyncState.trackerChanged);
    while (try walk.next(&out.writer)) {}
    const body = try std.json.parseFromSlice(std.json.Value, a, out.written(), .{});
    defer body.deinit();
    const members = body.value.object.get("trackers").?.object.get("shared").?.array.items;
    try std.testing.expectEqual(count, members.len);
    try std.testing.expectEqualStrings(&hash, members[count - 1].string);
    try std.testing.expectEqual(count - 1, state.membership.get("shared").?.members.len);
}

/// A client that keeps what the responses tell it.
const FakeClient = struct {
    rid: u64 = 0,
    names: std.StringArrayHashMapUnmanaged([]const u8) = .empty,
    trackers: std.StringArrayHashMapUnmanaged(u8) = .empty,
    walk: ?*SyncWalk(FakeManager) = null,
    out: std.Io.Writer.Allocating,

    fn begin(self: *FakeClient, state: *SyncState, manager: *FakeManager) !void {
        self.walk = try .create(state, manager, self.rid);
        self.walk.?.part_torrents = 1;
    }

    fn step(self: *FakeClient, a: std.mem.Allocator) !void {
        const walk = self.walk orelse return;
        if (try walk.next(&self.out.writer)) return;
        try self.apply(a, try std.json.parseFromSliceLeaky(Delta, a, try a.dupe(u8, self.out.written()), .{ .ignore_unknown_fields = true }));
        self.leave();
    }

    fn leave(self: *FakeClient) void {
        const walk = self.walk orelse return;
        walk.deinit();
        self.walk = null;
        self.out.clearRetainingCapacity();
    }

    fn apply(self: *FakeClient, a: std.mem.Allocator, delta: Delta) !void {
        if (delta.full_update) {
            self.names.clearRetainingCapacity();
            self.trackers.clearRetainingCapacity();
        }
        for (delta.torrents.map.keys(), delta.torrents.map.values()) |hash, value| {
            try self.names.put(a, hash, value.object.get("name").?.string);
        }
        for (delta.torrents_removed) |hash| _ = self.names.swapRemove(hash);
        for (delta.trackers.map.keys(), delta.trackers.map.values()) |url, list| {
            var members: u8 = 0;
            for (list.array.items) |hash| {
                const bit = @as(u8, 1) << @intCast(hash.string[0] - 'a');
                try std.testing.expect(members & bit == 0);
                members |= bit;
            }
            try self.trackers.put(a, url, members);
        }
        for (delta.trackers_removed) |url| _ = self.trackers.swapRemove(url);
        self.rid = delta.rid;
    }
};

test "clients whose responses overlap miss no change" {
    for (0..200) |seed| {
        errdefer printReport("seed {d}\n", .{seed});
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var prng: std.Random.DefaultPrng = .init(seed);
        const random = prng.random();

        var state = SyncState.init(std.testing.allocator);
        defer state.deinit();
        var manager: FakeManager = .{ .category_store = .init(a), .tag_store = .init(a) };
        var stats: [6]TorrentStats = undefined;
        for (&stats, 'a'..) |*stat, char| stat.* = .{ .state = .downloading, .progress = 0, .info_hash_hex = @splat(@intCast(char)), .name = "0", .trackers = &.{"one"} };
        var count: usize = 3;
        manager.stats = stats[0..count];
        var clients: [3]FakeClient = @splat(.{ .out = .init(a) });
        defer for (&clients) |*client| client.leave();

        for (0..300) |i| {
            const client = &clients[random.uintLessThan(usize, clients.len)];
            switch (random.uintLessThan(u8, 16)) {
                0 => stats[random.uintLessThan(usize, count)].name = try std.fmt.allocPrint(a, "{d}", .{i}),
                1 => if (count < stats.len) {
                    count += 1;
                },
                2 => if (count > 1) {
                    count -= 1;
                    std.mem.swap(TorrentStats, &stats[count], &stats[random.uintLessThan(usize, count + 1)]);
                },
                3 => client.leave(),
                4, 5, 6 => if (client.walk == null) try client.begin(&state, &manager),
                7 => {
                    const row = &stats[i % count];
                    row.trackers = switch (i % 4) {
                        0 => &.{},
                        1 => &.{"one"},
                        2 => &.{"two"},
                        else => &.{ "one", "two" },
                    };
                    try client.step(a);
                },
                else => try client.step(a),
            }
            manager.stats = stats[0..count];
        }
        for (&clients) |*client| {
            while (client.walk != null) try client.step(a);
        }
        for (&clients) |*client| {
            try client.begin(&state, &manager);
            while (client.walk != null) try client.step(a);
            try std.testing.expectEqual(count, client.names.count());
            for (manager.stats) |*stat| try std.testing.expectEqualStrings(stat.name, client.names.get(&stat.info_hash_hex) orelse return error.MissingTorrent);
            for ([_][]const u8{ "one", "two" }) |url| {
                var expected: u8 = 0;
                for (manager.stats) |*stat| {
                    for (stat.trackers) |tracker| {
                        if (std.mem.eql(u8, tracker, url)) expected |= @as(u8, 1) << @intCast(stat.info_hash_hex[0] - 'a');
                    }
                }
                try std.testing.expectEqual(expected, client.trackers.get(url) orelse 0);
            }
        }
    }
}

test "maindata forgets old removals, and tells clients that need them everything" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var state = SyncState.init(std.testing.allocator);
    defer state.deinit();
    var manager: FakeManager = .{ .category_store = .init(a), .tag_store = .init(a) };

    const names = try a.alloc([]const u8, SyncState.max_removals + 1);
    for (names, 0..) |*name, i| {
        name.* = try std.fmt.allocPrint(a, "tag-{d}", .{i});
        try manager.tag_store.create(name.*);
    }
    _ = try state.computeDelta(&manager, a, 0);
    for (names) |name| manager.tag_store.delete(name);
    _ = try state.computeDelta(&manager, a, 1);
    try std.testing.expectEqual(names.len, state.tags.entries.count());
    const recent = try std.json.parseFromSliceLeaky(Delta, a, try state.computeDelta(&manager, a, 2), .{ .ignore_unknown_fields = true });
    try std.testing.expect(!recent.full_update);
    try std.testing.expectEqual(0, state.tags.entries.count());
    const old = try std.json.parseFromSliceLeaky(Delta, a, try state.computeDelta(&manager, a, 1), .{ .ignore_unknown_fields = true });
    try std.testing.expect(old.full_update);
}

fn syncWalkAllocationFailure(a: std.mem.Allocator) !void {
    const stat: TorrentStats = .{
        .state = .downloading,
        .progress = 0.25,
        .total_size = 4096,
        .bytes_downloaded = 1024,
        .name = "oom \"torrent\" \xff",
        .info_hash_hex = @splat('a'),
        .save_path = "/downloads",
        .content_name = "file.bin",
        .root_name = "folder",
        .has_metadata = true,
        .category = "tv",
        .tags = "one,two",
        .trackers = &.{ "http://tracker.invalid/announce", "udp://tracker.invalid:80" },
    };
    var state = SyncState.init(a);
    defer state.deinit();
    var manager: FakeManager = .{
        .stats = (&stat)[0..1],
        .category_store = .init(a),
        .tag_store = .init(a),
    };
    defer manager.category_store.deinit();
    defer manager.tag_store.deinit();
    try manager.category_store.create("tv", .{ .save_path = "/tv" });
    try manager.tag_store.create("tag");

    const body = state.computeDelta(&manager, a, 0) catch |err| {
        // The allocating JSON writer reports allocation failure as WriteFailed.
        return if (err == error.WriteFailed) error.OutOfMemory else err;
    };
    defer a.free(body);
    const parsed = try std.json.parseFromSlice(Delta, a, body, .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    try std.testing.expect(parsed.value.full_update);
    try std.testing.expectEqual(1, parsed.value.torrents.map.count());
    try std.testing.expectEqual(2, parsed.value.trackers.map.count());
    try std.testing.expectEqual(1, parsed.value.categories.map.count());
    try std.testing.expectEqual(1, parsed.value.tags.len);
    const torrent = parsed.value.torrents.map.get(&stat.info_hash_hex).?.object;
    try std.testing.expect(torrent.get("partial_seed") == null);
    try std.testing.expect(torrent.get("has_tracker_error") != null);
}

test "maindata sync walk handles allocation failure at every point" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, syncWalkAllocationFailure, .{});
}

const TestPeerList = struct {
    rows: []const SessionManager.PeerInfo,

    const peer = SessionManager.PeerInfo{
        .ip = "127.0.0.1",
        .port = 6881,
        .client = "first",
        .flags = "DX",
        .dl_speed = 1,
        .ul_speed = 2,
        .downloaded = 3,
        .uploaded = 4,
        .progress = 0.5,
    };
    const hash = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";

    fn getTorrentPeers(self: *@This(), _: std.mem.Allocator, _: []const u8) ![]const SessionManager.PeerInfo {
        return self.rows;
    }

    fn freePeerInfos(_: std.mem.Allocator, _: []const SessionManager.PeerInfo) void {}

    fn poll(self: *@This(), state: *PeerSyncState, a: std.mem.Allocator) !std.json.Value {
        const body = try state.computeDelta(self, a, hash, state.current_rid);
        return std.json.parseFromSliceLeaky(std.json.Value, a, body, .{});
    }
};

test "peer sync uses one connection per endpoint in full replies, changes and removals" {
    var state = PeerSyncState.init(std.testing.allocator);
    defer state.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var rows = [_]SessionManager.PeerInfo{ TestPeerList.peer, TestPeerList.peer };
    rows[1].client = "second";
    var manager = TestPeerList{ .rows = &rows };
    const key = "127.0.0.1:6881";

    const full = try manager.poll(&state, a);
    const peers = full.object.get("peers").?.object;
    try std.testing.expectEqual(1, peers.count());
    try std.testing.expectEqualStrings("first", peers.get(key).?.object.get("client").?.string);
    try std.testing.expect(state.getSnapshot(1, TestPeerList.hash) != null);
    try std.testing.expect(state.getSnapshot(1, "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb") == null);

    rows[1].downloaded += 1;
    const same = try manager.poll(&state, a);
    try std.testing.expectEqual(0, same.object.get("peers").?.object.count());
    manager.rows = rows[1..];
    const changed = try manager.poll(&state, a);
    try std.testing.expectEqualStrings("second", changed.object.get("peers").?.object.get(key).?.object.get("client").?.string);
    try std.testing.expectEqual(0, changed.object.get("peers_removed").?.array.items.len);

    manager.rows = &.{};
    const gone = try manager.poll(&state, a);
    const removed = gone.object.get("peers_removed").?.array.items;
    try std.testing.expectEqual(1, removed.len);
    try std.testing.expectEqualStrings(key, removed[0].string);
}

fn peerSnapshotAllocationFailure(a: std.mem.Allocator) !void {
    var state = PeerSyncState.init(a);
    defer state.deinit();
    var manager = TestPeerList{ .rows = &.{ TestPeerList.peer, TestPeerList.peer } };
    const body = state.computeDelta(&manager, a, TestPeerList.hash, 0) catch |err| {
        try std.testing.expectEqual(0, state.current_rid);
        try std.testing.expect(state.getSnapshot(1, TestPeerList.hash) == null);
        // The allocating JSON writer reports allocation failure as WriteFailed.
        return if (err == error.WriteFailed) error.OutOfMemory else err;
    };
    defer a.free(body);
    try std.testing.expect(state.getSnapshot(1, TestPeerList.hash) != null);
}

test "peer sync publishes only complete snapshots on allocation failure" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, peerSnapshotAllocationFailure, .{});
}

test "peer sync endpoint keys format inline and fall back to heap" {
    const a = std.testing.allocator;
    var v4 = try PeerEndpointKey.fromPeer(a, "127.0.0.1", 6881);
    defer v4.deinit(a);
    try std.testing.expect(!v4.isHeap());
    try std.testing.expectEqualStrings("127.0.0.1:6881", v4.slice());

    var v6 = try PeerEndpointKey.fromPeer(a, "2001:db8::1", 6881);
    defer v6.deinit(a);
    try std.testing.expect(!v6.isHeap());
    try std.testing.expectEqualStrings("[2001:db8::1]:6881", v6.slice());

    var bracketed = try PeerEndpointKey.fromPeer(a, "[2001:db8::1]", 6881);
    defer bracketed.deinit(a);
    try std.testing.expect(!bracketed.isHeap());
    try std.testing.expectEqualStrings("[2001:db8::1]:6881", bracketed.slice());

    var expected_buf: [128]u8 = undefined;
    var long_ip: [70]u8 = @splat('a');
    var long = try PeerEndpointKey.fromPeer(a, &long_ip, 6881);
    defer long.deinit(a);
    try std.testing.expect(long.isHeap());
    try std.testing.expectEqualStrings(
        try std.fmt.bufPrint(&expected_buf, "{s}:6881", .{@as([]const u8, &long_ip)}),
        long.slice(),
    );

    var long_v6_ip: [64]u8 = @splat('a');
    long_v6_ip[8] = ':';
    var long_v6 = try PeerEndpointKey.fromPeer(a, &long_v6_ip, 6881);
    defer long_v6.deinit(a);
    try std.testing.expect(long_v6.isHeap());
    try std.testing.expectEqualStrings(
        try std.fmt.bufPrint(&expected_buf, "[{s}]:6881", .{@as([]const u8, &long_v6_ip)}),
        long_v6.slice(),
    );
}

test "peer sync delta handles IPv6 endpoints, changes and removals" {
    var state = PeerSyncState.init(std.testing.allocator);
    defer state.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var first = TestPeerList.peer;
    first.ip = "2001:db8::1";
    first.port = 6881;
    first.client = "v6";
    var duplicate = first;
    duplicate.client = "duplicate";
    var second = TestPeerList.peer;
    second.ip = "[2001:db8::2]";
    second.port = 6882;
    second.client = "bracketed";
    var rows = [_]SessionManager.PeerInfo{ first, duplicate, second };
    var manager = TestPeerList{ .rows = &rows };
    const key_first = "[2001:db8::1]:6881";
    const key_second = "[2001:db8::2]:6882";

    const full = try manager.poll(&state, a);
    const peers = full.object.get("peers").?.object;
    try std.testing.expectEqual(2, peers.count());
    try std.testing.expectEqualStrings("v6", peers.get(key_first).?.object.get("client").?.string);
    try std.testing.expectEqualStrings("bracketed", peers.get(key_second).?.object.get("client").?.string);

    rows[2].downloaded += 1;
    const changed = try manager.poll(&state, a);
    const changed_peers = changed.object.get("peers").?.object;
    try std.testing.expectEqual(1, changed_peers.count());
    try std.testing.expectEqual(@as(i64, 4), changed_peers.get(key_second).?.object.get("downloaded").?.integer);
    try std.testing.expectEqual(0, changed.object.get("peers_removed").?.array.items.len);

    const unchanged = try manager.poll(&state, a);
    try std.testing.expectEqual(0, unchanged.object.get("peers").?.object.count());
    try std.testing.expectEqual(0, unchanged.object.get("peers_removed").?.array.items.len);

    manager.rows = rows[0..2];
    const removed = try manager.poll(&state, a);
    const removed_items = removed.object.get("peers_removed").?.array.items;
    try std.testing.expectEqual(1, removed_items.len);
    try std.testing.expectEqualStrings(key_second, removed_items[0].string);

    manager.rows = &.{};
    const gone = try manager.poll(&state, a);
    const gone_items = gone.object.get("peers_removed").?.array.items;
    try std.testing.expectEqual(1, gone_items.len);
    try std.testing.expectEqualStrings(key_first, gone_items[0].string);
}

test "peer sync frees long endpoint keys held by snapshots" {
    var state = PeerSyncState.init(std.testing.allocator);
    defer state.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var long_ip: [70]u8 = @splat('b');
    var rows = [_]SessionManager.PeerInfo{TestPeerList.peer};
    rows[0].ip = &long_ip;
    var manager = TestPeerList{ .rows = &rows };
    const key = try std.fmt.allocPrint(a, "{s}:6881", .{@as([]const u8, &long_ip)});

    const full = try manager.poll(&state, a);
    try std.testing.expect(full.object.get("peers").?.object.get(key) != null);
    const unchanged = try manager.poll(&state, a);
    try std.testing.expectEqual(0, unchanged.object.get("peers").?.object.count());

    manager.rows = &.{};
    const gone = try manager.poll(&state, a);
    const removed_items = gone.object.get("peers_removed").?.array.items;
    try std.testing.expectEqual(1, removed_items.len);
    try std.testing.expectEqualStrings(key, removed_items[0].string);
}

test "peer sync snapshots allocate once per poll regardless of peer count" {
    var counting = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var state = PeerSyncState.init(counting.allocator());
    defer state.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const count = 50;
    var rows: [count]SessionManager.PeerInfo = undefined;
    var ips: [count][32]u8 = undefined;
    for (&rows, &ips, 0..) |*row, *buf, i| {
        const ip = if (i % 2 == 0)
            try std.fmt.bufPrint(buf, "10.0.{d}.{d}", .{ i / 256, i % 256 })
        else
            try std.fmt.bufPrint(buf, "2001:db8::{x}", .{i});
        row.* = TestPeerList.peer;
        row.ip = ip;
        row.port = @intCast(6881 + i);
    }
    var manager = TestPeerList{ .rows = &rows };

    const before_full = counting.allocations;
    const full_body = try state.computeDelta(&manager, a, TestPeerList.hash, 0);
    try std.testing.expectEqual(before_full + 1, counting.allocations);
    const full = try std.json.parseFromSliceLeaky(std.json.Value, a, full_body, .{});
    try std.testing.expectEqual(@as(usize, count), full.object.get("peers").?.object.count());

    const before_delta = counting.allocations;
    const delta_body = try state.computeDelta(&manager, a, TestPeerList.hash, state.current_rid);
    try std.testing.expectEqual(before_delta + 1, counting.allocations);
    const delta = try std.json.parseFromSliceLeaky(std.json.Value, a, delta_body, .{});
    try std.testing.expectEqual(@as(usize, 0), delta.object.get("peers").?.object.count());
    try std.testing.expectEqual(@as(usize, 0), delta.object.get("peers_removed").?.array.items.len);
}

test "global ratio is a string and is - without downloads or uploads" {
    const cases = [_]struct { u64, u64, []const u8 }{
        .{ 0, 0, "\"-\"" },
        .{ 10, 0, "\"-\"" },
        .{ 0, 10, "\"-\"" },
        .{ 3, 2, "\"1.50\"" },
    };
    for (cases) |case| {
        var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
        defer out.deinit();
        try std.json.Stringify.value(ServerState.Ratio{ .uploaded = case[0], .downloaded = case[1] }, .{}, &out.writer);
        try std.testing.expectEqualStrings(case[2], out.written());
    }
}

test "peer hash changes when peer fields change" {
    const base = SessionManager.PeerInfo{
        .ip = "127.0.0.1:6881",
        .port = 6881,
        .client = "qBittorrent",
        .flags = "DX",
        .dl_speed = 1,
        .ul_speed = 2,
        .downloaded = 3,
        .uploaded = 4,
        .progress = 0.5,
        .upload_only = false,
    };
    var changed = base;
    changed.dl_speed = 99;
    try std.testing.expect(peerHash(base) != peerHash(changed));

    // Ages rise all the time, and would send every idle peer again.
    var utp = base;
    utp.utp = .{ .state = .connected, .next_seq = 9, .first_unacked = 7, .taken_seq = 3, .peer_window = 0, .timeouts = 1, .timer_age_ms = 10, .silence_ms = 20 };
    changed = utp;
    changed.utp.?.timer_age_ms = 30;
    changed.utp.?.silence_ms = 40;
    try std.testing.expectEqual(peerHash(utp), peerHash(changed));
    changed.utp.?.timeouts = 2;
    try std.testing.expect(peerHash(utp) != peerHash(changed));
}
