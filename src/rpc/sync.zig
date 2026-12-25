const std = @import("std");
const Clock = @import("../runtime/clock.zig").Clock;
const TorrentStats = @import("../daemon/torrent_session.zig").Stats;
const SessionManager = @import("../daemon/session_manager.zig").SessionManager;
const compat = @import("compat.zig");
const disk_space = @import("../storage/disk_space.zig");
const json_body = @import("json_body.zig");
const UtpSocket = @import("../net/utp.zig").UtpSocket;
const BodyStream = @import("body_stream.zig").BodyStream;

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
    free_space: FreeSpace = .{},

    /// More removals than this are forgotten when no response needs them.
    const max_removals = 1000;

    /// The names in one part of the response.
    const Section = struct {
        /// Owns the names.
        entries: std.StringArrayHashMapUnmanaged(Entry) = .empty,
        removals: usize = 0,

        const Entry = struct {
            hash: u64,
            /// The response that first had this value, or first missed the name.
            rid: u64,
            exists: bool,
        };

        /// Takes note of a value, and returns the response that first had it.
        fn note(self: *Section, gpa: std.mem.Allocator, name: []const u8, hash: u64, rid: u64) !u64 {
            if (self.entries.getPtr(name)) |entry| {
                if (!entry.exists) self.removals -= 1;
                if (!entry.exists or entry.hash != hash) entry.* = .{ .hash = hash, .rid = rid, .exists = true };
                return entry.rid;
            }
            const owned = try gpa.dupe(u8, name);
            errdefer gpa.free(owned);
            try self.entries.put(gpa, owned, .{ .hash = hash, .rid = rid, .exists = true });
            return rid;
        }

        fn noteRemoval(self: *Section, entry: *Entry, rid: u64) void {
            if (!entry.exists) return;
            entry.exists = false;
            entry.rid = rid;
            self.removals += 1;
        }

        fn forgetRemovals(self: *Section, gpa: std.mem.Allocator) void {
            var i = self.entries.count();
            while (i > 0) {
                i -= 1;
                if (self.entries.values()[i].exists) continue;
                const name = self.entries.keys()[i];
                self.entries.swapRemoveAt(i);
                gpa.free(name);
            }
            self.removals = 0;
        }

        fn deinit(self: *Section, gpa: std.mem.Allocator) void {
            for (self.entries.keys()) |name| gpa.free(name);
            self.entries.deinit(gpa);
        }
    };

    pub fn init(allocator: std.mem.Allocator) SyncState {
        return .{ .allocator = allocator };
    }

    pub fn invalidateFreeSpace(self: *SyncState) void {
        self.free_space.expires = 0;
    }

    pub fn deinit(self: *SyncState) void {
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
            self.oldest_rid = self.current_rid;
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
        /// The torrents in this response.
        sent: std.AutoHashMapUnmanaged([40]u8, void) = .empty,
        /// Whether the client must get the changes of this response again.
        repeat: bool = false,
        trackers: std.StringArrayHashMapUnmanaged(TrackerUse) = .empty,
        sum: Manager.TransferInfo = .{},
        json: std.json.Stringify = undefined,
        stage: enum { torrents, removed_torrents, trackers, end } = .torrents,
        next_index: usize = 0,
        next_user: usize = 0,
        /// A test makes it small.
        part_torrents: usize = BodyStream.part_torrents,

        /// The torrents that use a tracker.
        const TrackerUse = struct {
            /// Does not depend on the order.
            hash: u64 = 0,
            /// Indices into `torrents`.
            torrents: std.ArrayList(u32) = .empty,
        };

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
                .arena = arena,
                .scratch = .init(gpa),
                .torrents = torrents,
            };
            return self;
        }

        pub fn deinit(self: *Self) void {
            self.state.walks -= 1;
            self.scratch.deinit();
            self.arena.deinit();
            self.state.allocator.destroy(self);
        }

        pub fn isShort(self: *const Self) bool {
            return self.torrents.len <= BodyStream.part_torrents;
        }

        pub fn next(self: *Self, out: *std.Io.Writer) BodyStream.Error!bool {
            switch (self.stage) {
                .torrents => try self.writeTorrents(out),
                .removed_torrents => try self.writeRemovedTorrents(),
                .trackers => try self.writeTrackers(out),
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
            const a = self.arena.allocator();
            const begin = out.end;
            const end = @min(self.next_index + self.part_torrents, self.torrents.len);
            while (self.next_index < end and out.end - begin < BodyStream.part_bytes) {
                const index: u32 = @intCast(self.next_index);
                self.next_index += 1;
                const name = &self.torrents[index];
                const stat = self.manager.getStats(name) catch continue;
                self.sum.addTorrent(stat);
                for (stat.trackers) |url| {
                    const entry = try self.trackers.getOrPut(a, url);
                    if (!entry.found_existing) {
                        entry.value_ptr.* = .{};
                        // The text goes when the torrent goes.
                        entry.key_ptr.* = a.dupe(u8, url) catch |err| {
                            self.trackers.swapRemoveAt(entry.index);
                            return err;
                        };
                    }
                    entry.value_ptr.hash +%= std.hash.Wyhash.hash(0, name);
                    try entry.value_ptr.torrents.append(a, index);
                }
                if (!self.isNew(try self.state.torrents.note(self.state.allocator, name, statsHash(stat), self.state.current_rid))) continue;
                defer _ = self.scratch.reset(.retain_capacity);
                var object: std.ArrayList(u8) = .empty;
                try compat.serializeTorrentJson(self.scratch.allocator(), &object, stat, false);
                try self.sent.put(a, name.*, {});
                try json.objectField(name);
                try json.print("{s}", .{object.items});
            }
            if (self.next_index < self.torrents.len) return;
            try json.endObject();
            try json.objectField("torrents_removed");
            try json.beginArray();
            self.next_index = 0;
            self.stage = .removed_torrents;
        }

        fn writeRemovedTorrents(self: *Self) !void {
            const section = &self.state.torrents;
            // Only a response that is alone forgets names, so the indices hold.
            const end = @min(self.next_index + 4 * self.part_torrents, section.entries.count());
            for (section.entries.keys()[self.next_index..end], section.entries.values()[self.next_index..end]) |name, *entry| {
                if (entry.exists and !self.manager.hasTorrent(name)) section.noteRemoval(entry, self.state.current_rid);
                const is_sent = self.sent.contains(name[0..40].*);
                if (entry.exists) {
                    if (is_sent or !self.isNew(entry.rid)) continue;
                    entry.rid = self.state.current_rid;
                    self.repeat = true;
                } else if (is_sent or (self.base != null and self.isNew(entry.rid))) try self.json.write(name);
            }
            self.next_index = end;
            if (end < section.entries.count()) return;
            try self.json.endArray();
            try self.writeNames();
            try self.json.objectField("trackers");
            try self.json.beginObject();
            self.next_index = 0;
            self.stage = .trackers;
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
                if (!self.isNew(try self.state.categories.note(gpa, category.name, std.hash.Wyhash.hash(0, category.save_path), rid))) continue;
                try json_body.text(category.name).writeField(json);
                try json.write(.{
                    .name = json_body.text(category.name),
                    .savePath = json_body.text(category.save_path),
                });
            }
            try json.endObject();
            try self.writeRemoved("categories", categories);

            try json.objectField("tags");
            try json.beginArray();
            var tag_iter = tags.keyIterator();
            while (tag_iter.next()) |tag| {
                if (self.isNew(try self.state.tags.note(gpa, tag.*, 0, rid))) try json.write(json_body.text(tag.*));
            }
            try json.endArray();
            try self.writeRemoved("tags", tags);
        }

        /// Writes the names that the client has and that are not in `present`.
        fn writeRemoved(self: *Self, comptime name: []const u8, present: anytype) !void {
            const section = &@field(self.state, name);
            try self.json.objectField(name ++ "_removed");
            try self.json.beginArray();
            for (section.entries.keys(), section.entries.values()) |key, *entry| {
                if (entry.exists and !present.contains(key)) section.noteRemoval(entry, self.state.current_rid);
                if (!entry.exists and self.base != null and self.isNew(entry.rid)) try self.json.write(json_body.text(key));
            }
            try self.json.endArray();
        }

        fn writeTrackers(self: *Self, out: *std.Io.Writer) !void {
            const json = &self.json;
            const begin = out.end;
            while (self.next_index < self.trackers.count()) {
                const url = self.trackers.keys()[self.next_index];
                const use = &self.trackers.values()[self.next_index];
                if (self.next_user == 0) {
                    if (!self.isNew(try self.state.trackers.note(self.state.allocator, url, use.hash, self.state.current_rid))) {
                        self.next_index += 1;
                        continue;
                    }
                    try json_body.text(url).writeField(json);
                    try json.beginArray();
                }
                while (self.next_user < use.torrents.items.len) {
                    if (out.end - begin >= BodyStream.part_bytes) return;
                    try json.write(&self.torrents[use.torrents.items[self.next_user]]);
                    self.next_user += 1;
                }
                try json.endArray();
                self.next_index += 1;
                self.next_user = 0;
            }
            try json.endObject();
            try self.writeRemoved("trackers", &self.trackers);
            self.stage = .end;
        }

        fn writeEnd(self: *Self) !void {
            const json = &self.json;
            const transfer = self.manager.withLoopInfo(self.sum);
            try json.objectField("server_state");
            try json.write(ServerState{
                .dht_nodes = transfer.dht_nodes,
                .dl_info_speed = transfer.dl_speed,
                .up_info_speed = transfer.ul_speed,
                .dl_info_data = transfer.dl_data,
                .up_info_data = transfer.ul_data,
                .dl_rate_limit = transfer.dl_limit,
                .up_rate_limit = transfer.ul_limit,
                .alltime_dl = transfer.dl_data,
                .alltime_ul = transfer.ul_data,
                .global_ratio = .{ .uploaded = transfer.ul_data, .downloaded = transfer.dl_data },
                .queueing = self.manager.queue_manager.config.enabled,
                .free_space_on_disk = self.state.free_space.get(self.manager.default_save_path),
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
    connection_status: []const u8 = "connected",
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
    read_cache_hits: []const u8 = "0",
    read_cache_overload: []const u8 = "0",
    write_cache_overload: []const u8 = "0",

    /// A string, and "-" without downloads, as in qBittorrent.
    const Ratio = struct {
        uploaded: u64,
        downloaded: u64,

        pub fn jsonStringify(self: Ratio, writer: anytype) !void {
            if (self.downloaded == 0) return writer.write("-");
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

    fn get(self: *FreeSpace, path: []const u8) u64 {
        const now = Clock.realClock().now();
        if (now >= self.expires) {
            self.value = disk_space.available(path) orelse unknown;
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
        peer_hashes: std.StringHashMap(u64),

        fn deinit(self: *Snapshot) void {
            var iter = self.peer_hashes.iterator();
            while (iter.next()) |entry| {
                self.peer_hashes.allocator.free(entry.key_ptr.*);
            }
            self.peer_hashes.deinit();
        }
    };

    pub fn init(allocator: std.mem.Allocator) PeerSyncState {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *PeerSyncState) void {
        for (&self.snapshots) |*slot| {
            if (slot.*) |*snap| {
                snap.deinit();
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

        var current_hashes = std.StringHashMap(u64).init(allocator);
        defer current_hashes.deinit();
        var current_keys = std.ArrayList([]u8).empty;
        defer {
            for (current_keys.items) |key| allocator.free(key);
            current_keys.deinit(allocator);
        }
        for (peers) |peer| {
            const key = try peerKeyAlloc(allocator, peer);
            errdefer allocator.free(key);
            try current_hashes.put(key, peerHash(peer));
            try current_keys.append(allocator, key);
        }

        self.current_rid += 1;
        const response_rid = self.current_rid;

        var out = std.Io.Writer.Allocating.init(allocator);
        errdefer out.deinit();

        var json: std.json.Stringify = .{ .writer = &out.writer, .options = .{} };

        try json.beginObject();
        try json.objectField("rid");
        try json.write(response_rid);
        try json.objectField("full_update");
        try json.write(full_update);
        try json.objectField("peers");
        try json.beginObject();

        for (peers, current_keys.items) |peer, key| {
            const include = if (full_update)
                true
            else if (prev_snapshot) |prev| blk: {
                const prev_hash = prev.peer_hashes.get(key);
                break :blk prev_hash == null or prev_hash.? != peerHash(peer);
            } else true;

            if (!include) continue;
            try json.objectField(key);
            try json.write(peerJson(peer));
        }
        try json.endObject();

        try json.objectField("peers_removed");
        try json.beginArray();
        if (!full_update) {
            if (prev_snapshot) |prev| {
                var iter = prev.peer_hashes.iterator();
                while (iter.next()) |entry| {
                    if (!current_hashes.contains(entry.key_ptr.*)) {
                        try json.write(entry.key_ptr.*);
                    }
                }
            }
        }
        try json.endArray();

        try json.objectField("show_flags");
        try json.write(true);
        try json.endObject();
        self.storeSnapshot(response_rid, torrent_hash, peers);
        return out.toOwnedSlice();
    }

    fn getSnapshot(self: *const PeerSyncState, rid: u64, torrent_hash: []const u8) ?*const Snapshot {
        if (rid == 0 or torrent_hash.len != 40) return null;
        const slot = rid % max_snapshots;
        if (self.snapshots[slot]) |*snap| {
            if (snap.rid == rid and std.mem.eql(u8, snap.torrent_hash[0..], torrent_hash)) return snap;
        }
        return null;
    }

    fn storeSnapshot(
        self: *PeerSyncState,
        rid: u64,
        torrent_hash: []const u8,
        peers: anytype,
    ) void {
        if (torrent_hash.len != 40) return;
        const slot = rid % max_snapshots;
        if (self.snapshots[slot]) |*old| old.deinit();

        var hash_buf: [40]u8 = undefined;
        @memcpy(&hash_buf, torrent_hash[0..40]);

        var peer_hashes = std.StringHashMap(u64).init(self.allocator);
        for (peers) |peer| {
            const key = peerKeyAlloc(self.allocator, peer) catch continue;
            peer_hashes.put(key, peerHash(peer)) catch {
                self.allocator.free(key);
                continue;
            };
        }

        self.snapshots[slot] = .{
            .rid = rid,
            .torrent_hash = hash_buf,
            .peer_hashes = peer_hashes,
        };
    }
};

/// Hash of everything a client sees of a torrent, except the values that change
/// every second even when nothing happens.
fn statsHash(stat: TorrentStats) u64 {
    var hasher = std.hash.Wyhash.init(0);
    inline for (comptime std.meta.fieldNames(TorrentStats)) |name| {
        if (comptime std.mem.eql(u8, name, "seeding_time") or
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

fn peerKeyAlloc(allocator: std.mem.Allocator, peer: anytype) ![]u8 {
    if (std.mem.indexOfScalar(u8, peer.ip, ':') != null and !std.mem.startsWith(u8, peer.ip, "[")) {
        return std.fmt.allocPrint(allocator, "[{s}]:{}", .{ peer.ip, peer.port });
    }
    return std.fmt.allocPrint(allocator, "{s}:{}", .{ peer.ip, peer.port });
}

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
    try manager.category_store.create("tv", "/tv");
    try manager.category_store.create("film", "");
    try manager.tag_store.create("x");

    const full = try Sync.get(&state, &manager, a, 0);
    try std.testing.expect(full.full_update);
    try std.testing.expectEqual(2, full.torrents.map.count());
    try std.testing.expectEqual(2, full.categories.map.count());
    try std.testing.expectEqual(2, full.trackers.map.count());
    try std.testing.expectEqual(1, full.tags.len);

    // The time spent seeding changes every second and does not count.
    two.seeding_time = 5;
    manager.stats = &.{ one, two };
    const same = try Sync.get(&state, &manager, a, full.rid);
    try std.testing.expect(!same.full_update);
    try std.testing.expectEqual(0, same.torrents.map.count());
    try std.testing.expectEqual(0, same.categories.map.count());
    try std.testing.expectEqual(0, same.trackers.map.count());
    try std.testing.expectEqual(0, same.tags.len);

    two.name = "renamed";
    two.trackers = &.{"http://a"};
    manager.stats = &.{two};
    try manager.category_store.edit("tv", "/other");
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

/// A client that keeps what the responses tell it.
const FakeClient = struct {
    rid: u64 = 0,
    names: std.StringArrayHashMapUnmanaged([]const u8) = .empty,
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
        if (delta.full_update) self.names.clearRetainingCapacity();
        for (delta.torrents.map.keys(), delta.torrents.map.values()) |hash, value| {
            try self.names.put(a, hash, value.object.get("name").?.string);
        }
        for (delta.torrents_removed) |hash| _ = self.names.swapRemove(hash);
        self.rid = delta.rid;
    }
};

test "clients whose responses overlap miss no change" {
    for (0..200) |seed| {
        errdefer std.debug.print("seed {d}\n", .{seed});
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var prng: std.Random.DefaultPrng = .init(seed);
        const random = prng.random();

        var state = SyncState.init(std.testing.allocator);
        defer state.deinit();
        var manager: FakeManager = .{ .category_store = .init(a), .tag_store = .init(a) };
        var stats: [6]TorrentStats = undefined;
        for (&stats, 'a'..) |*stat, char| stat.* = .{ .state = .downloading, .progress = 0, .info_hash_hex = @splat(@intCast(char)), .name = "0" };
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

test "peer sync snapshot is scoped by torrent hash" {
    var state = PeerSyncState.init(std.testing.allocator);
    defer state.deinit();

    const peers = [_]SessionManager.PeerInfo{
        .{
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
        },
    };

    state.storeSnapshot(1, "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", &peers);
    try std.testing.expect(state.getSnapshot(1, "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa") != null);
    try std.testing.expect(state.getSnapshot(1, "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb") == null);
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
