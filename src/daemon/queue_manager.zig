const std = @import("std");
const TorrentSession = @import("torrent_session.zig").TorrentSession;
const TorrentState = @import("torrent_session.zig").State;

/// Queue configuration (from TOML config or API preferences).
pub const QueueConfig = struct {
    /// Whether queueing is enabled at all. When false, all torrents are active.
    enabled: bool = false,
    /// Max number of torrents actively downloading. -1 = unlimited.
    max_active_downloads: i32 = 5,
    /// Max number of torrents actively seeding. -1 = unlimited.
    max_active_uploads: i32 = 5,
    /// Overall max active torrents (downloading + seeding). -1 = unlimited.
    max_active_torrents: i32 = -1,
};

/// Manages torrent queue ordering and enforces active-torrent limits.
///
/// Queue positions are 1-based integers. Each torrent has exactly one
/// queue position. When a torrent is removed, positions are compacted.
///
/// Thread safety: callers must hold the SessionManager mutex before
/// calling any QueueManager method.
pub const QueueManager = struct {
    allocator: std.mem.Allocator,
    config: QueueConfig = .{},

    /// Ordered list of info-hash hex keys (borrowed from TorrentSession).
    /// Index 0 = queue position 1, index 1 = position 2, etc.
    queue: std.ArrayList([40]u8) = std.ArrayList([40]u8).empty,
    /// Index in `queue` of each torrent. Empty after a removal, until the next
    /// search builds it again.
    index: std.AutoHashMapUnmanaged([40]u8, u32) = .empty,
    /// Changes when a torrent may have come nearer to the front.
    reorders: u32 = 0,

    const marked_position = std.math.maxInt(u32);

    pub fn init(allocator: std.mem.Allocator) QueueManager {
        return .{
            .allocator = allocator,
        };
    }

    pub fn deinit(self: *QueueManager) void {
        self.queue.deinit(self.allocator);
        self.index.deinit(self.allocator);
    }

    fn ensureIndex(self: *QueueManager) !void {
        if (self.index.count() == self.queue.items.len) return;
        self.index.clearRetainingCapacity();
        try self.index.ensureTotalCapacity(self.allocator, @intCast(self.queue.items.len));
        for (self.queue.items, 0..) |item, i| self.index.putAssumeCapacity(item, @intCast(i));
    }

    fn find(self: *QueueManager, info_hash_hex: [40]u8) ?usize {
        self.ensureIndex() catch {
            for (self.queue.items, 0..) |*item, i| if (std.mem.eql(u8, item, &info_hash_hex)) return i;
            return null;
        };
        return self.index.get(info_hash_hex) orelse return null;
    }

    /// Move a torrent in the queue, and shift those between the two places.
    fn move(self: *QueueManager, from: usize, to: usize) void {
        const items = self.queue.items;
        const moved = items[from];
        if (from > to) {
            std.mem.copyBackwards([40]u8, items[to + 1 .. from + 1], items[to..from]);
        } else {
            std.mem.copyForwards([40]u8, items[from..to], items[from + 1 .. to + 1]);
        }
        items[to] = moved;
        self.reorders +%= 1;
        for (@min(from, to)..@max(from, to) + 1) |i| {
            if (self.index.getPtr(items[i])) |index| index.* = @intCast(i);
        }
    }

    /// Add a torrent to the bottom of the queue. Returns its 1-based position.
    /// A torrent that is restored after a restart already has its place.
    pub fn addTorrent(self: *QueueManager, info_hash_hex: [40]u8) !u32 {
        if (self.getPosition(info_hash_hex)) |position| return position;
        try self.index.ensureUnusedCapacity(self.allocator, 1);
        try self.queue.append(self.allocator, info_hash_hex);
        self.index.putAssumeCapacity(info_hash_hex, @intCast(self.queue.items.len - 1));
        return @intCast(self.queue.items.len);
    }

    /// Remove a torrent from the queue and compact positions.
    pub fn removeTorrent(self: *QueueManager, info_hash_hex: [40]u8) void {
        const i = self.find(info_hash_hex) orelse return;
        _ = self.queue.orderedRemove(i);
        self.reorders +%= 1;
        self.index.clearRetainingCapacity();
    }

    /// The manager holds its mutex across the batch. Start with a full index so
    /// marking and compacting cannot allocate.
    pub fn beginRemovals(self: *QueueManager) !void {
        try self.ensureIndex();
    }

    pub fn markForRemoval(self: *QueueManager, info_hash_hex: [40]u8) void {
        if (self.index.getPtr(info_hash_hex)) |position| position.* = marked_position;
    }

    /// Update each surviving position once after a set of removals.
    pub fn finishRemovals(self: *QueueManager) void {
        var kept: usize = 0;
        for (self.queue.items) |hash| {
            const position = self.index.getPtr(hash).?;
            if (position.* == marked_position) {
                _ = self.index.remove(hash);
                continue;
            }
            self.queue.items[kept] = hash;
            position.* = @intCast(kept);
            kept += 1;
        }
        if (kept < self.queue.items.len) {
            self.queue.shrinkRetainingCapacity(kept);
            self.reorders +%= 1;
        }
    }

    /// Get the 1-based queue position of a torrent. Returns null if not found.
    pub fn getPosition(self: *QueueManager, info_hash_hex: [40]u8) ?u32 {
        return @intCast((self.find(info_hash_hex) orelse return null) + 1);
    }

    /// Move a torrent to the top of the queue (position 1).
    pub fn moveToTop(self: *QueueManager, info_hash_hex: [40]u8) void {
        self.move(self.find(info_hash_hex) orelse return, 0);
    }

    /// Move a torrent to the bottom of the queue.
    pub fn moveToBottom(self: *QueueManager, info_hash_hex: [40]u8) void {
        self.move(self.find(info_hash_hex) orelse return, self.queue.items.len - 1);
    }

    pub const Edge = enum { top, bottom };

    /// Equivalent to moving each hash in request order. Repeated hashes take the
    /// position of their final move. Unselected torrents keep their relative order.
    pub fn moveManyToEdge(self: *QueueManager, hashes: []const [40]u8, edge: Edge) !void {
        try self.ensureIndex();
        const items = self.queue.items;
        const moved = try self.allocator.alloc([40]u8, @min(hashes.len, items.len));
        defer self.allocator.free(moved);
        var moved_count: usize = 0;
        var remaining = hashes.len;
        while (remaining > 0) {
            remaining -= 1;
            const hash = hashes[remaining];
            const position = self.index.getPtr(hash) orelse continue;
            if (position.* == marked_position) continue;
            position.* = marked_position;
            moved[moved_count] = hash;
            moved_count += 1;
        }
        if (moved_count == 0) return;

        var kept: usize = 0;
        for (items) |hash| {
            if (self.index.get(hash).? == marked_position) continue;
            items[kept] = hash;
            kept += 1;
        }
        switch (edge) {
            .top => {
                std.mem.copyBackwards([40]u8, items[moved_count..], items[0..kept]);
                @memcpy(items[0..moved_count], moved[0..moved_count]);
            },
            .bottom => {
                for (items[kept..], 0..) |*item, i| item.* = moved[moved_count - 1 - i];
            },
        }
        for (items, 0..) |hash, i| self.index.getPtr(hash).?.* = @intCast(i);
        self.reorders +%= 1;
    }

    /// Increase priority (move up one position, lower number = higher priority).
    pub fn increasePriority(self: *QueueManager, info_hash_hex: [40]u8) void {
        const i = self.find(info_hash_hex) orelse return;
        if (i > 0) self.move(i, i - 1);
    }

    /// Decrease priority (move down one position, higher number = lower priority).
    pub fn decreasePriority(self: *QueueManager, info_hash_hex: [40]u8) void {
        const i = self.find(info_hash_hex) orelse return;
        if (i + 1 < self.queue.items.len) self.move(i, i + 1);
    }

    /// Whether this torrent may start now.
    pub fn shouldBeActive(
        self: *const QueueManager,
        info_hash_hex: [40]u8,
        sessions: anytype,
    ) bool {
        if (!self.config.enabled) return true;
        const target = sessions.get(&info_hash_hex) orelse return true;

        var slots = Slots.init(self.config);
        var room = Slots.init(self.config);
        var has_slot = true;
        for (self.queue.items) |hash| {
            const session = sessions.get(&hash) orelse continue;
            const given = slots.give(session) orelse continue;
            if (session == target) has_slot = given else if (session.state != .queued or session.resume_after_move) room.take(session);
        }
        return has_slot and (target.force_start or room.has(target));
    }

    /// Run queue enforcement: walk the queue in priority order, decide which
    /// torrents fit within active-slot limits, and return two lists:
    ///   - `to_start`: queued torrents that should become active
    ///   - `to_queue`: active torrents that exceed limits and should be demoted
    ///
    /// Who has a slot depends only on the order of the queue, on which torrents
    /// want to run, and on which of them are finished. Starting or queueing a
    /// torrent changes none of these, so the torrents do not go back and forth.
    ///
    /// The caller must actually start/queue the sessions.
    pub fn enforce(
        self: *const QueueManager,
        sessions: anytype,
    ) EnforceResult {
        var result = EnforceResult{};
        if (!self.config.enabled) return result;

        // What the torrents that stay active leave free.
        var room = Slots.init(self.config);
        var slots = Slots.init(self.config);
        for (self.queue.items) |hash| {
            const session = sessions.get(&hash) orelse continue;
            const has_slot = slots.give(session) orelse continue;
            if (session.state == .queued and !session.resume_after_move) continue;
            // A check and a move cannot be stopped, so their end must be waited for.
            const busy = session.state == .checking or session.resume_after_move;
            if (has_slot or busy or result.queue_count == result.to_queue.len) {
                room.take(session);
                continue;
            }
            result.to_queue[result.queue_count] = hash;
            result.queue_count += 1;
        }

        slots = .init(self.config);
        for (self.queue.items) |hash| {
            const session = sessions.get(&hash) orelse continue;
            const has_slot = slots.give(session) orelse continue;
            if (!has_slot or session.state != .queued or session.resume_after_move or !room.has(session)) continue;
            if (result.start_count == result.to_start.len) break;
            room.take(session);
            result.to_start[result.start_count] = hash;
            result.start_count += 1;
        }
        return result;
    }

    /// The slots that are free. Every torrent that runs or prepares to run takes
    /// one. A finished torrent counts as an upload, also before it is checked.
    const Slots = struct {
        downloads: i64,
        uploads: i64,
        total: i64,

        fn init(config: QueueConfig) Slots {
            return .{
                .downloads = limit(config.max_active_downloads),
                .uploads = limit(config.max_active_uploads),
                .total = limit(config.max_active_torrents),
            };
        }

        fn limit(value: i32) i64 {
            return if (value < 0) std.math.maxInt(i64) else value;
        }

        fn has(self: *Slots, session: anytype) bool {
            return self.total > 0 and self.ofKind(session).* > 0;
        }

        fn take(self: *Slots, session: anytype) void {
            self.ofKind(session).* -= 1;
            self.total -= 1;
        }

        fn ofKind(self: *Slots, session: anytype) *i64 {
            return if (session.isFinished()) &self.uploads else &self.downloads;
        }

        /// Whether the next torrent in the queue gets a slot. Null if it does
        /// not want one: it is forced, stopped or failed. One that starts again
        /// when its files have moved is not stopped.
        fn give(self: *Slots, session: anytype) ?bool {
            if (session.force_start) return null;
            switch (session.state) {
                .paused, .stopped => if (!session.resume_after_move) return null,
                .@"error" => return null,
                .checking, .metadata_fetching, .downloading, .seeding, .queued => {},
            }
            if (!self.has(session)) return false;
            self.take(session);
            return true;
        }
    };

    pub const EnforceResult = struct {
        const MAX_BATCH = 32;
        to_start: [MAX_BATCH][40]u8 = undefined,
        start_count: usize = 0,
        to_queue: [MAX_BATCH][40]u8 = undefined,
        queue_count: usize = 0,
    };
};

pub const QueueEntry = struct {
    info_hash_hex: [40]u8,
    position: u32,
};

// ── Tests ─────────────────────────────────────────────────

test "queue position management" {
    const allocator = std.testing.allocator;
    var qm = QueueManager.init(allocator);
    defer qm.deinit();

    const hash_a = @as([40]u8, @splat('a'));
    const hash_b = @as([40]u8, @splat('b'));
    const hash_c = @as([40]u8, @splat('c'));

    // Add three torrents
    const pos1 = try qm.addTorrent(hash_a);
    const pos2 = try qm.addTorrent(hash_b);
    const pos3 = try qm.addTorrent(hash_c);

    try std.testing.expectEqual(@as(u32, 1), pos1);
    try std.testing.expectEqual(@as(u32, 2), pos2);
    try std.testing.expectEqual(@as(u32, 3), pos3);

    try std.testing.expectEqual(@as(?u32, 1), qm.getPosition(hash_a));
    try std.testing.expectEqual(@as(?u32, 2), qm.getPosition(hash_b));
    try std.testing.expectEqual(@as(?u32, 3), qm.getPosition(hash_c));
}

test "queue remove compacts positions" {
    const allocator = std.testing.allocator;
    var qm = QueueManager.init(allocator);
    defer qm.deinit();

    const hash_a = @as([40]u8, @splat('a'));
    const hash_b = @as([40]u8, @splat('b'));
    const hash_c = @as([40]u8, @splat('c'));

    _ = try qm.addTorrent(hash_a);
    _ = try qm.addTorrent(hash_b);
    _ = try qm.addTorrent(hash_c);

    qm.removeTorrent(hash_b);

    try std.testing.expectEqual(@as(?u32, 1), qm.getPosition(hash_a));
    try std.testing.expectEqual(@as(?u32, null), qm.getPosition(hash_b));
    try std.testing.expectEqual(@as(?u32, 2), qm.getPosition(hash_c));
}

test "queue bulk removal compacts once and preserves survivor order" {
    const hash_a: [40]u8 = @splat('a');
    const hash_b: [40]u8 = @splat('b');
    const hash_c: [40]u8 = @splat('c');
    const hash_d: [40]u8 = @splat('d');
    const hash_e: [40]u8 = @splat('e');
    var queue = QueueManager.init(std.testing.allocator);
    defer queue.deinit();
    for ([_][40]u8{ hash_a, hash_b, hash_c, hash_d, hash_e }) |hash| _ = try queue.addTorrent(hash);
    queue.removeTorrent(hash_b);
    const reorders = queue.reorders;

    try queue.beginRemovals();
    queue.markForRemoval(hash_d);
    queue.markForRemoval(hash_a);
    queue.markForRemoval(hash_d);
    queue.markForRemoval(hash_b);
    queue.finishRemovals();

    try std.testing.expectEqual(reorders + 1, queue.reorders);
    try std.testing.expectEqualSlices([40]u8, &.{ hash_c, hash_e }, queue.queue.items);
    try std.testing.expectEqual(2, queue.index.count());
    try std.testing.expectEqual(@as(?u32, 1), queue.getPosition(hash_c));
    try std.testing.expectEqual(@as(?u32, 2), queue.getPosition(hash_e));
    try std.testing.expectEqual(@as(?u32, null), queue.getPosition(hash_d));
}

test "queue move to top" {
    const allocator = std.testing.allocator;
    var qm = QueueManager.init(allocator);
    defer qm.deinit();

    const hash_a = @as([40]u8, @splat('a'));
    const hash_b = @as([40]u8, @splat('b'));
    const hash_c = @as([40]u8, @splat('c'));

    _ = try qm.addTorrent(hash_a);
    _ = try qm.addTorrent(hash_b);
    _ = try qm.addTorrent(hash_c);

    qm.moveToTop(hash_c);

    try std.testing.expectEqual(@as(?u32, 1), qm.getPosition(hash_c));
    try std.testing.expectEqual(@as(?u32, 2), qm.getPosition(hash_a));
    try std.testing.expectEqual(@as(?u32, 3), qm.getPosition(hash_b));
}

test "queue move to bottom" {
    const allocator = std.testing.allocator;
    var qm = QueueManager.init(allocator);
    defer qm.deinit();

    const hash_a = @as([40]u8, @splat('a'));
    const hash_b = @as([40]u8, @splat('b'));
    const hash_c = @as([40]u8, @splat('c'));

    _ = try qm.addTorrent(hash_a);
    _ = try qm.addTorrent(hash_b);
    _ = try qm.addTorrent(hash_c);

    qm.moveToBottom(hash_a);

    try std.testing.expectEqual(@as(?u32, 1), qm.getPosition(hash_b));
    try std.testing.expectEqual(@as(?u32, 2), qm.getPosition(hash_c));
    try std.testing.expectEqual(@as(?u32, 3), qm.getPosition(hash_a));
}

test "queue increase priority" {
    const allocator = std.testing.allocator;
    var qm = QueueManager.init(allocator);
    defer qm.deinit();

    const hash_a = @as([40]u8, @splat('a'));
    const hash_b = @as([40]u8, @splat('b'));
    const hash_c = @as([40]u8, @splat('c'));

    _ = try qm.addTorrent(hash_a);
    _ = try qm.addTorrent(hash_b);
    _ = try qm.addTorrent(hash_c);

    // Move B up (from pos 2 to pos 1)
    qm.increasePriority(hash_b);

    try std.testing.expectEqual(@as(?u32, 1), qm.getPosition(hash_b));
    try std.testing.expectEqual(@as(?u32, 2), qm.getPosition(hash_a));
    try std.testing.expectEqual(@as(?u32, 3), qm.getPosition(hash_c));
}

test "queue decrease priority" {
    const allocator = std.testing.allocator;
    var qm = QueueManager.init(allocator);
    defer qm.deinit();

    const hash_a = @as([40]u8, @splat('a'));
    const hash_b = @as([40]u8, @splat('b'));
    const hash_c = @as([40]u8, @splat('c'));

    _ = try qm.addTorrent(hash_a);
    _ = try qm.addTorrent(hash_b);
    _ = try qm.addTorrent(hash_c);

    // Move B down (from pos 2 to pos 3)
    qm.decreasePriority(hash_b);

    try std.testing.expectEqual(@as(?u32, 1), qm.getPosition(hash_a));
    try std.testing.expectEqual(@as(?u32, 2), qm.getPosition(hash_c));
    try std.testing.expectEqual(@as(?u32, 3), qm.getPosition(hash_b));
}

test "queue increase priority at top is no-op" {
    const allocator = std.testing.allocator;
    var qm = QueueManager.init(allocator);
    defer qm.deinit();

    const hash_a = @as([40]u8, @splat('a'));
    _ = try qm.addTorrent(hash_a);

    qm.increasePriority(hash_a);
    try std.testing.expectEqual(@as(?u32, 1), qm.getPosition(hash_a));
}

test "queue decrease priority at bottom is no-op" {
    const allocator = std.testing.allocator;
    var qm = QueueManager.init(allocator);
    defer qm.deinit();

    const hash_a = @as([40]u8, @splat('a'));
    _ = try qm.addTorrent(hash_a);

    qm.decreasePriority(hash_a);
    try std.testing.expectEqual(@as(?u32, 1), qm.getPosition(hash_a));
}

test "queue disabled means all torrents active" {
    const allocator = std.testing.allocator;
    var qm = QueueManager.init(allocator);
    defer qm.deinit();
    qm.config.enabled = false;

    // With an empty sessions map, shouldBeActive should return true
    var sessions = std.StringHashMap(*TorrentSession).init(allocator);
    defer sessions.deinit();

    const hash = @as([40]u8, @splat('a'));
    _ = try qm.addTorrent(hash);
    try std.testing.expect(qm.shouldBeActive(hash, &sessions));
}

test "queue enforcement with limits" {
    const allocator = std.testing.allocator;
    var qm = QueueManager.init(allocator);
    defer qm.deinit();
    qm.config.enabled = true;
    qm.config.max_active_downloads = 1;
    qm.config.max_active_uploads = -1;
    qm.config.max_active_torrents = -1;

    // We cannot easily create TorrentSessions in tests without full
    // torrent bytes, so we test the enforcement logic structurally.
    // The enforce method with an empty sessions map should return
    // nothing to start or queue.
    var sessions = std.StringHashMap(*TorrentSession).init(allocator);
    defer sessions.deinit();

    const result = qm.enforce(&sessions);
    try std.testing.expectEqual(@as(usize, 0), result.start_count);
    try std.testing.expectEqual(@as(usize, 0), result.queue_count);
}

/// Stands in for a `TorrentSession`, and does what it would do next.
const FakeSession = struct {
    state: TorrentState = .queued,
    force_start: bool = false,
    finished: bool = false,
    is_magnet: bool = false,
    resume_after_move: bool = false,
    changes: u32 = 0,

    pub fn isFinished(self: *const FakeSession) bool {
        return self.finished;
    }

    fn advance(self: *FakeSession, random: std.Random) void {
        // Loading and checking take a while.
        if (random.boolean()) return;
        switch (self.state) {
            .metadata_fetching => self.state = .checking,
            .checking => self.state = if (self.finished) .seeding else .downloading,
            else => {},
        }
    }
};

const FakeQueue = struct {
    qm: QueueManager,
    sessions: std.StringHashMap(*FakeSession),
    hashes: [8][40]u8 = undefined,
    all: [8]FakeSession = @splat(.{}),

    fn init(self: *FakeQueue, config: QueueConfig) !void {
        self.* = .{ .qm = .init(std.testing.allocator), .sessions = .init(std.testing.allocator) };
        self.qm.config = config;
        self.qm.config.enabled = true;
        for (&self.hashes, &self.all, 0..) |*hash, *session, i| {
            hash.* = @splat(@intCast('a' + i));
            _ = try self.qm.addTorrent(hash.*);
            try self.sessions.put(hash, session);
        }
    }

    fn deinit(self: *FakeQueue) void {
        self.sessions.deinit();
        self.qm.deinit();
    }

    /// What `SessionManager.startSessionLocked` does when a move ends.
    fn endMove(self: *FakeQueue, i: usize) void {
        const session = &self.all[i];
        if (!session.resume_after_move) return;
        session.state = .queued;
        if (self.qm.shouldBeActive(self.hashes[i], &self.sessions)) {
            session.state = .checking;
        } else session.changes += 1;
        session.resume_after_move = false;
    }

    /// What `SessionManager.runQueueEnforcementLocked` does.
    fn enforce(self: *FakeQueue) void {
        const result = self.qm.enforce(&self.sessions);
        for (result.to_queue[0..result.queue_count]) |hash| {
            const session = self.sessions.get(&hash).?;
            session.state = .queued;
            session.changes += 1;
        }
        for (result.to_start[0..result.start_count]) |hash| {
            const session = self.sessions.get(&hash).?;
            if (!self.qm.shouldBeActive(hash, &self.sessions)) continue;
            session.state = if (session.is_magnet) .metadata_fetching else .checking;
            session.changes += 1;
        }
    }

    fn running(self: *const FakeQueue, finished: bool) i32 {
        var count: i32 = 0;
        for (&self.all) |*s| {
            const runs = switch (s.state) {
                .checking, .metadata_fetching, .downloading, .seeding => true,
                else => false,
            };
            if (runs and !s.force_start and s.finished == finished) count += 1;
        }
        return count;
    }

    /// The most that may run after the next pass. When a download finishes, it
    /// can take the upload slot of a torrent that is still checked, and a check
    /// cannot be stopped. Until it ends there is one too many, but no other
    /// torrent starts.
    fn mostRunning(self: *const FakeQueue, finished: bool, limit: i32) i32 {
        if (limit < 0) return std.math.maxInt(i32);
        for (&self.all) |*s| {
            if (s.state == .checking and s.finished == finished) return @max(limit, self.running(finished));
        }
        return limit;
    }
};

test "a torrent that is checked or fetches its metadata holds its slot" {
    for ([_]TorrentState{ .checking, .metadata_fetching, .downloading }) |state| {
        var q: FakeQueue = undefined;
        try q.init(.{ .max_active_downloads = 1, .max_active_uploads = 1 });
        defer q.deinit();
        q.all[0].state = state;
        try std.testing.expectEqual(0, q.qm.enforce(&q.sessions).start_count);
        try std.testing.expect(!q.qm.shouldBeActive(q.hashes[1], &q.sessions));
        // A finished torrent is an upload, also while it is checked or queued.
        q.all[3].finished = true;
        try std.testing.expect(q.qm.shouldBeActive(q.hashes[3], &q.sessions));
        q.all[2] = .{ .state = .checking, .finished = true };
        try std.testing.expect(!q.qm.shouldBeActive(q.hashes[3], &q.sessions));
    }
}

test "a torrent holds its slot while its files move" {
    var q: FakeQueue = undefined;
    try q.init(.{ .max_active_downloads = 1 });
    defer q.deinit();
    q.all[0] = .{ .state = .paused, .resume_after_move = true };
    for (0..2) |_| {
        const result = q.qm.enforce(&q.sessions);
        try std.testing.expectEqual(0, result.start_count);
        try std.testing.expectEqual(0, result.queue_count);
        // It was queued when the move began, and may start when it ends.
        q.all[0].state = .queued;
    }
    q.endMove(0);
    try std.testing.expectEqual(.checking, q.all[0].state);

    // Another torrent goes first now, but cannot start before the move ends.
    q.all[0] = .{ .state = .paused, .resume_after_move = true };
    q.qm.moveToTop(q.hashes[1]);
    q.enforce();
    try std.testing.expectEqual(.paused, q.all[0].state);
    try std.testing.expectEqual(.queued, q.all[1].state);
    q.endMove(0);
    q.enforce();
    try std.testing.expectEqual(.queued, q.all[0].state);
    try std.testing.expectEqual(.checking, q.all[1].state);
}

test "a finished download waits for a check that it takes the upload slot of" {
    var q: FakeQueue = undefined;
    try q.init(.{ .max_active_uploads = 1 });
    defer q.deinit();
    for (&q.all) |*s| s.* = .{ .state = .queued, .finished = true };
    q.all[0].state = .seeding;
    q.all[1].state = .checking;
    q.enforce();
    // The check goes on, and nothing else starts.
    try std.testing.expectEqual(2, q.running(true));
    try std.testing.expectEqual(.seeding, q.all[0].state);
    q.all[1].state = .seeding;
    q.enforce();
    try std.testing.expectEqual(.queued, q.all[1].state);
    try std.testing.expectEqual(1, q.running(true));
}

test "stopped, failed and forced torrents hold no slot" {
    for ([_]FakeSession{
        .{ .state = .paused },
        .{ .state = .stopped },
        .{ .state = .@"error" },
        .{ .state = .downloading, .force_start = true },
    }) |other| {
        var q: FakeQueue = undefined;
        try q.init(.{ .max_active_downloads = 1 });
        defer q.deinit();
        q.all[0] = other;
        const result = q.qm.enforce(&q.sessions);
        try std.testing.expectEqual(1, result.start_count);
        try std.testing.expectEqual(q.hashes[1], result.to_start[0]);
        try std.testing.expectEqual(0, result.queue_count);
    }
}

test "the queue changes a torrent once per user action or finished download" {
    var prng = std.Random.DefaultPrng.init(std.testing.random_seed);
    const random = prng.random();
    for (0..500) |_| {
        const config = QueueConfig{
            .max_active_downloads = random.intRangeAtMost(i32, -1, 4),
            .max_active_uploads = random.intRangeAtMost(i32, -1, 4),
            .max_active_torrents = random.intRangeAtMost(i32, -1, 6),
        };
        var q: FakeQueue = undefined;
        try q.init(config);
        defer q.deinit();
        for (&q.all) |*s| {
            s.finished = random.boolean();
            s.is_magnet = !s.finished and random.boolean();
        }
        for (0..12) |_| {
            for (0..12) |_| {
                const most_downloads = q.mostRunning(false, config.max_active_downloads);
                const most_uploads = q.mostRunning(true, config.max_active_uploads);
                q.enforce();
                for (&q.all, 0..) |*s, i| {
                    s.advance(random);
                    if (random.uintLessThan(u8, 4) == 0) q.endMove(i);
                }
                try std.testing.expect(q.running(false) <= most_downloads);
                try std.testing.expect(q.running(true) <= most_uploads);
            }
            for (&q.all) |*s| {
                try std.testing.expect(s.changes <= 1);
                s.changes = 0;
            }
            const i = random.uintLessThan(usize, q.all.len);
            const s = &q.all[i];
            switch (random.uintLessThan(u8, 6)) {
                0 => q.qm.moveToTop(q.hashes[i]),
                1 => q.qm.decreasePriority(q.hashes[i]),
                2 => if (s.state != .checking) {
                    s.state = .paused;
                    s.resume_after_move = false;
                },
                3 => if (s.state == .paused and !s.resume_after_move) {
                    s.state = .queued;
                },
                4 => if (s.state == .downloading or s.state == .seeding) {
                    s.state = .paused;
                    s.resume_after_move = true;
                },
                else => if (s.state == .downloading) {
                    s.finished = true;
                    s.state = .seeding;
                },
            }
            // A download that finishes may exceed the upload limit until the
            // next pass.
            q.enforce();
        }
    }
}

test "a torrent that is restored after a restart has one place in the queue" {
    var queue = QueueManager.init(std.testing.allocator);
    defer queue.deinit();
    const first: [40]u8 = @splat('a');
    const second: [40]u8 = @splat('b');
    _ = try queue.addTorrent(first);
    _ = try queue.addTorrent(second);
    try std.testing.expectEqual(2, try queue.addTorrent(second));
    try std.testing.expectEqual(1, try queue.addTorrent(first));
    try std.testing.expectEqual(2, queue.queue.items.len);
}
