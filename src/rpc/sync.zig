const std = @import("std");
const builtin = @import("builtin");
const linux = std.os.linux;
const Clock = @import("../runtime/clock.zig").Clock;
const TorrentStats = @import("../daemon/torrent_session.zig").Stats;
const SessionManager = @import("../daemon/session_manager.zig").SessionManager;
const compat = @import("compat.zig");
const json_body = @import("json_body.zig");

/// Delta sync state for the /api/v2/sync/maindata endpoint.
///
/// Remembers what each recent response said, so that a client that polls every
/// second or two gets only the torrents, categories, tags and trackers that
/// were added, changed or removed since the response it names.
pub const SyncState = struct {
    allocator: std.mem.Allocator,
    /// ID of the last response.
    current_rid: u64 = 0,
    /// Ring buffer of snapshots, indexed by rid % max_snapshots.
    snapshots: [max_snapshots]?Snapshot = @splat(null),
    free_space: FreeSpace = .{},

    const max_snapshots = 100;

    /// The names in one section of a response, with a hash of each value.
    const Section = std.StringArrayHashMapUnmanaged(u64);

    /// Tracker URL to the torrents that use it.
    const Trackers = std.StringArrayHashMapUnmanaged(std.ArrayList([]const u8));

    const Snapshot = struct {
        rid: u64,
        /// Owns the sections and their names.
        arena: std.heap.ArenaAllocator.State,
        torrents: Section = .empty,
        categories: Section = .empty,
        tags: Section = .empty,
        trackers: Section = .empty,
    };

    pub fn init(allocator: std.mem.Allocator) SyncState {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *SyncState) void {
        for (&self.snapshots) |*slot| {
            if (slot.*) |*snapshot| snapshot.arena.promote(self.allocator).deinit();
            slot.* = null;
        }
    }

    /// Compute a response as JSON. Returns an owned slice. `request_rid` is the
    /// ID that the client sent; 0 or an unknown one gets everything.
    pub fn computeDelta(
        self: *SyncState,
        session_manager: anytype,
        allocator: std.mem.Allocator,
        request_rid: u64,
    ) ![]u8 {
        const SessionManagerType = @TypeOf(session_manager.*);
        const transfer = session_manager.getTransferInfo(allocator) catch SessionManagerType.TransferInfo{};
        const stats = try session_manager.getAllStats(allocator);
        defer allocator.free(stats);

        var scratch = std.heap.ArenaAllocator.init(allocator);
        defer scratch.deinit();
        const trackers = try trackerMap(scratch.allocator(), stats);

        session_manager.mutex.lock();
        defer session_manager.mutex.unlock();
        const categories = &session_manager.category_store.categories;
        const tags = &session_manager.tag_store.tags;

        const rid = self.current_rid + 1;
        const slot = &self.snapshots[rid % max_snapshots];
        const previous = self.getSnapshot(request_rid);

        var arena = std.heap.ArenaAllocator.init(self.allocator);
        errdefer arena.deinit();
        const a = arena.allocator();
        var current: Snapshot = .{ .rid = rid, .arena = undefined };
        for (stats) |stat| {
            try current.torrents.put(a, try a.dupe(u8, &stat.info_hash_hex), statsHash(stat));
        }
        var category_iter = categories.valueIterator();
        while (category_iter.next()) |category| {
            try current.categories.put(a, try a.dupe(u8, category.name), deepHash(category.save_path));
        }
        var tag_iter = tags.keyIterator();
        while (tag_iter.next()) |tag| try current.tags.put(a, try a.dupe(u8, tag.*), 0);
        for (trackers.keys(), trackers.values()) |url, hashes| {
            try current.trackers.put(a, try a.dupe(u8, url), deepHash(hashes.items));
        }

        var out: std.Io.Writer.Allocating = .init(allocator);
        errdefer out.deinit();
        var json: std.json.Stringify = .{ .writer = &out.writer };

        try json.beginObject();
        try json.objectField("rid");
        try json.write(rid);
        try json.objectField("full_update");
        try json.write(previous == null);

        try json.objectField("torrents");
        try json.beginObject();
        for (stats) |stat| {
            if (!isNew(&current, previous, "torrents", &stat.info_hash_hex)) continue;
            try json.objectField(&stat.info_hash_hex);
            var object: std.ArrayList(u8) = .empty;
            defer object.deinit(allocator);
            try compat.serializeTorrentJson(allocator, &object, stat, false);
            try json.print("{s}", .{object.items});
        }
        try json.endObject();
        try writeRemoved(&json, &current, previous, "torrents");

        try json.objectField("categories");
        try json.beginObject();
        category_iter = categories.valueIterator();
        while (category_iter.next()) |category| {
            if (!isNew(&current, previous, "categories", category.name)) continue;
            try json_body.text(category.name).writeField(&json);
            try json.write(.{
                .name = json_body.text(category.name),
                .savePath = json_body.text(category.save_path),
            });
        }
        try json.endObject();
        try writeRemoved(&json, &current, previous, "categories");

        try json.objectField("tags");
        try json.beginArray();
        for (current.tags.keys()) |tag| {
            if (isNew(&current, previous, "tags", tag)) try json.write(json_body.text(tag));
        }
        try json.endArray();
        try writeRemoved(&json, &current, previous, "tags");

        try json.objectField("trackers");
        try json.beginObject();
        for (trackers.keys(), trackers.values()) |url, hashes| {
            if (!isNew(&current, previous, "trackers", url)) continue;
            try json_body.text(url).writeField(&json);
            try json.write(hashes.items);
        }
        try json.endObject();
        try writeRemoved(&json, &current, previous, "trackers");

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
            .queueing = session_manager.queue_manager.config.enabled,
            .free_space_on_disk = self.free_space.get(session_manager.default_save_path),
            .total_peer_connections = transfer.total_peer_connections,
        });
        try json.endObject();
        const body = try out.toOwnedSlice();

        // The old snapshot in the slot may be `previous`, so replace it last.
        if (slot.*) |*old| old.arena.promote(self.allocator).deinit();
        current.arena = arena.state;
        slot.* = current;
        self.current_rid = rid;
        return body;
    }

    fn getSnapshot(self: *const SyncState, rid: u64) ?*const Snapshot {
        if (rid == 0) return null;
        const snapshot = if (self.snapshots[rid % max_snapshots]) |*s| s else return null;
        return if (snapshot.rid == rid) snapshot else null;
    }

    fn isNew(current: *const Snapshot, previous: ?*const Snapshot, comptime section: []const u8, name: []const u8) bool {
        const before = @field(previous orelse return true, section).get(name) orelse return true;
        return before != @field(current, section).get(name).?;
    }

    /// Writes the names that were in the previous response and are gone now.
    fn writeRemoved(json: *std.json.Stringify, current: *const Snapshot, previous: ?*const Snapshot, comptime section: []const u8) !void {
        try json.objectField(section ++ "_removed");
        try json.beginArray();
        if (previous) |before| {
            for (@field(before, section).keys()) |name| {
                if (!@field(current, section).contains(name)) try json.write(json_body.text(name));
            }
        }
        try json.endArray();
    }

    fn trackerMap(arena: std.mem.Allocator, stats: []const TorrentStats) !Trackers {
        var trackers: Trackers = .empty;
        for (stats) |*stat| {
            for (stat.trackers) |url| {
                const entry = try trackers.getOrPutValue(arena, url, .empty);
                try entry.value_ptr.append(arena, &stat.info_hash_hex);
            }
        }
        return trackers;
    }
};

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
            self.value = query(path) orelse unknown;
            self.expires = now + 10;
        }
        return self.value;
    }

    /// The directory may not exist yet, so its nearest existing parent counts.
    fn query(path: []const u8) ?u64 {
        if (builtin.os.tag != .linux or @sizeOf(usize) != 8) return null;
        // The simulator must not see the disk of the machine it runs on.
        if (comptime @import("posix_compat").sim != null) return null;
        // struct statfs of the 64-bit kernel ABI.
        const Statfs = extern struct {
            type: isize,
            bsize: isize,
            blocks: u64,
            bfree: u64,
            bavail: u64,
            rest: [9]u64,
        };
        var dir = path;
        while (dir.len > 0) {
            const dir_z = std.posix.toPosixPath(dir) catch return null;
            var info: Statfs = undefined;
            const rc = linux.syscall2(.statfs, @intFromPtr(&dir_z), @intFromPtr(&info));
            switch (linux.errno(rc)) {
                .SUCCESS => return info.bavail * @as(u64, @intCast(info.bsize)),
                .NOENT => dir = std.fs.path.dirname(dir) orelse return null,
                else => return null,
            }
        }
        return null;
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

fn deepHash(value: anytype) u64 {
    var hasher = std.hash.Wyhash.init(0);
    std.hash.autoHashStrat(&hasher, value, .DeepRecursive);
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

    fn getAllStats(self: *FakeManager, allocator: std.mem.Allocator) ![]TorrentStats {
        return allocator.dupe(TorrentStats, self.stats);
    }

    fn getTransferInfo(_: *FakeManager, _: std.mem.Allocator) !TransferInfo {
        return .{};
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

    // A response that is too old, or never was, gets everything.
    for (0..SyncState.max_snapshots) |_| _ = try Sync.get(&state, &manager, a, 0);
    try std.testing.expect((try Sync.get(&state, &manager, a, full.rid)).full_update);
    try std.testing.expect((try Sync.get(&state, &manager, a, 1 << 60)).full_update);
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
}
