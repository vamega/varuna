//! A thread that writes changes to the torrent store, because SQLite blocks and
//! must not run on the event-loop thread.
//!
//! Changes are written in the order of `submit`, and those that wait together
//! share one commit. A ticket tells whether a change is on the disk; whoever
//! deletes or moves files must wait for that first.

const std = @import("std");
const assert = std.debug.assert;
const is_test = @import("builtin").is_test;
const posix_sim = @import("posix_compat").sim;
const sync = @import("sync_compat");
const thread = @import("thread_compat");
const Waker = @import("../io/io_interface.zig").Waker;
const store_mod = @import("torrent_store.zig");
const TorrentStore = store_mod.TorrentStore;
const Change = store_mod.Change;

const log = @import("logging").scoped(.torrent_store);

/// Say again that saving fails, so that it is not missed in a long log. This is
/// about once a minute with the default delay.
const failures_per_warning = 60;

/// A corked batch lets the worker drain once it holds this many changes or half
/// of the configured backlog, so a large sweep cannot lose changes to
/// `StoreBacklogFull`.
const batch_drain_changes: usize = 256;

/// The number of a submitted change. They rise by one.
pub const Ticket = u64;

pub const Status = enum {
    waiting,
    saved,
    /// The database refused this change, and would again.
    rejected,
};

pub const Options = struct {
    /// Memory for changes that wait. A database that stays unusable must not
    /// use up all memory.
    backlog_bytes_max: usize = 256 * 1024 * 1024,
    /// Wait between attempts when the database is unusable.
    retry_delay_ms: u64 = 1000,
    /// Attempts after `stop`, before the changes are given up.
    stop_attempts_max: u32 = 5,
    /// Log a warning when a single commit takes at least this long (0 disables).
    slow_commit_warn_ms: u64 = 2000,
};

pub const TorrentStoreWriter = struct {
    allocator: std.mem.Allocator,
    store: TorrentStore,
    options: Options,
    thread: thread.Worker,

    mutex: sync.Mutex = .{},
    changed: sync.Condition = .{},
    waker: ?Waker = null,
    has_waker: std.atomic.Value(bool) = .init(false),
    waiting: Batch,
    /// While positive, `take` leaves submitted changes waiting for one commit
    /// until the batch reaches the pressure limit or `endBatch` releases it.
    batch_depth: u32 = 0,
    /// SQLite transactions that committed changes successfully.
    commits: u64 = 0,
    /// Test-only observable state for synchronizing with the worker in `take`.
    test_wait_count: if (is_test) u64 else void = if (is_test) 0 else {},
    test_wait_cond: if (is_test) sync.Condition else void = if (is_test) .{} else {},
    submitted: Ticket = 0,
    /// All tickets up to this one are saved or rejected.
    settled: Ticket = 0,
    rejected: std.ArrayList(Ticket) = .empty,
    /// If recording a rejection runs out of memory, later settled tickets
    /// must fail closed. We cannot distinguish their saved and rejected status.
    rejection_tracking_lost_from: ?Ticket = null,
    unrecorded_rejections: u64 = 0,
    stopping: bool = false,
    disk_full: bool = false,

    const Batch = struct {
        arena: std.heap.ArenaAllocator,
        changes: std.ArrayList(Change) = .empty,

        fn init(allocator: std.mem.Allocator) Batch {
            return .{ .arena = .init(allocator) };
        }
    };

    /// Start the thread. The writer owns the store from now on.
    pub fn create(allocator: std.mem.Allocator, store: TorrentStore, options: Options) !*TorrentStoreWriter {
        const self = try allocator.create(TorrentStoreWriter);
        errdefer allocator.destroy(self);
        self.* = .{
            .allocator = allocator,
            .store = store,
            .options = options,
            .thread = undefined,
            .waiting = .init(allocator),
        };
        self.thread = try thread.spawnWorker(work, self);
        return self;
    }

    /// Write what waits, then end the thread and close the store. Returns the
    /// number of changes that could not be written. All `beginBatch` scopes
    /// must have ended before this is called.
    pub fn destroy(self: *TorrentStoreWriter) u64 {
        self.mutex.lock();
        assert(self.batch_depth == 0);
        self.stopping = true;
        self.changed.broadcast();
        self.mutex.unlock();
        self.thread.join();

        const lost = self.submitted - self.settled + self.rejected.items.len + self.unrecorded_rejections;
        self.waiting.arena.deinit();
        self.rejected.deinit(self.allocator);
        self.store.close();
        self.allocator.destroy(self);
        return lost;
    }

    /// Hold submitted changes back from the worker until the matching
    /// `endBatch`, so that everything submitted inside the scope shares one
    /// commit unless it reaches the pressure drain limit. Every `beginBatch`
    /// must be paired with `endBatch` before calling `flush` or `destroy`.
    pub fn beginBatch(self: *TorrentStoreWriter) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        assert(!self.stopping);
        self.batch_depth += 1;
    }

    pub fn endBatch(self: *TorrentStoreWriter) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        assert(self.batch_depth > 0);
        self.batch_depth -= 1;
        if (self.batch_depth == 0 and self.waiting.changes.items.len > 0) {
            self.changed.broadcast();
        }
    }

    /// How many SQLite transactions have committed changes.
    pub fn commitCount(self: *TorrentStoreWriter) u64 {
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.commits;
    }

    /// Queue a copy of `change`. Does not wait for the database.
    pub fn submit(self: *TorrentStoreWriter, change: Change) error{ OutOfMemory, StoreBacklogFull }!Ticket {
        self.mutex.lock();
        defer self.mutex.unlock();
        assert(!self.stopping);
        if (self.waiting.arena.queryCapacity() >= self.options.backlog_bytes_max) return error.StoreBacklogFull;
        const arena = self.waiting.arena.allocator();
        const slot = try self.waiting.changes.addOne(arena);
        errdefer _ = self.waiting.changes.pop();
        try cloneInto(arena, slot, &change);
        self.submitted += 1;
        if (self.batchReadyLocked()) self.changed.broadcast();
        return self.submitted;
    }

    pub fn status(self: *TorrentStoreWriter, ticket: Ticket) Status {
        self.mutex.lock();
        defer self.mutex.unlock();
        assert(ticket > 0);
        assert(ticket <= self.submitted);
        if (ticket > self.settled) return .waiting;
        if (self.rejection_tracking_lost_from) |first| {
            if (ticket >= first) return .rejected;
        }
        return if (std.mem.findScalar(Ticket, self.rejected.items, ticket) == null) .saved else .rejected;
    }

    /// Whether changes wait because the disk with the database is full.
    pub fn isDiskFull(self: *TorrentStoreWriter) bool {
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.disk_full;
    }

    /// Whether every change is saved or rejected.
    pub fn isIdle(self: *TorrentStoreWriter) bool {
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.settled == self.submitted;
    }

    /// Attach a backend waker so the event loop wakes immediately when a ticket
    /// settles instead of waiting for its next periodic timeout.
    pub fn setWaker(self: *TorrentStoreWriter, waker: Waker) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        self.waker = waker;
        self.has_waker.store(true, .release);
    }

    pub fn clearWaker(self: *TorrentStoreWriter) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        self.waker = null;
        self.has_waker.store(false, .release);
    }

    pub fn hasWaker(self: *const TorrentStoreWriter) bool {
        return self.has_waker.load(.acquire);
    }

    /// Wait until all changes so far are saved or rejected. Not for the
    /// event-loop thread: it waits as long as the database is unusable.
    pub fn flush(self: *TorrentStoreWriter) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        assert(self.batch_depth == 0);
        const last = self.submitted;
        while (self.settled < last) self.changed.wait(&self.mutex);
    }

    fn work(self: *TorrentStoreWriter) void {
        while (self.take()) |taken| {
            var batch = taken;
            defer batch.arena.deinit();
            if (!self.write(batch.changes.items)) return;
        }
    }

    /// Whether the worker should take the waiting changes now. While corked it
    /// waits for `endBatch` unless the batch grows large enough to risk the
    /// backlog limit.
    fn batchReadyLocked(self: *const TorrentStoreWriter) bool {
        if (self.waiting.changes.items.len == 0) return false;
        if (self.batch_depth == 0 or self.stopping) return true;
        return self.waiting.changes.items.len >= batch_drain_changes or
            self.waiting.arena.queryCapacity() >= self.options.backlog_bytes_max / 2;
    }

    /// The next changes, or null when there are none and none will come.
    fn take(self: *TorrentStoreWriter) ?Batch {
        self.mutex.lock();
        defer self.mutex.unlock();
        while (!self.batchReadyLocked()) {
            if (self.waiting.changes.items.len == 0 and self.stopping) return null;
            if (comptime is_test) {
                self.test_wait_count += 1;
                self.test_wait_cond.broadcast();
            }
            self.changed.wait(&self.mutex);
        }
        const batch = self.waiting;
        self.waiting = .init(self.allocator);
        return batch;
    }

    /// Returns false if the changes had to be given up.
    fn write(self: *TorrentStoreWriter, changes: []const Change) bool {
        self.applyWithRetries(changes) catch |err| switch (err) {
            error.GivenUp => return false,
            error.SqliteRejected => {
                // One of them is bad. The others must not suffer from it.
                for (changes) |change| {
                    self.applyWithRetries(&.{change}) catch |single_err| switch (single_err) {
                        error.GivenUp => return false,
                        error.SqliteRejected => {
                            log.warn("database refused change", .{ .change = change, .reason = self.store.failureText() });
                            self.settle(1, .rejected);
                            continue;
                        },
                    };
                    self.settle(1, .saved);
                }
                return true;
            },
        };
        self.settle(changes.len, .saved);
        return true;
    }

    fn applyWithRetries(self: *TorrentStoreWriter, changes: []const Change) error{ GivenUp, SqliteRejected }!void {
        var attempts_after_stop: u32 = 0;
        var failures: u32 = 0;
        while (true) {
            const started = if (comptime posix_sim == null)
                std.Io.Timestamp.now(std.Io.Threaded.global_single_threaded.io(), .awake)
            else {};
            self.store.apply(changes) catch |err| switch (err) {
                error.SqliteRejected => return error.SqliteRejected,
                error.SqliteUnavailable => {
                    self.setDiskFull(self.store.failure.disk_full);
                    if (failures % failures_per_warning == 0) {
                        log.warn("cannot save torrents, pending changes will be lost on exit", .{ .reason = self.store.failureText(), .changes = self.countWaiting() });
                    }
                    failures += 1;
                    if (self.pauseBeforeRetry()) attempts_after_stop += 1;
                    if (attempts_after_stop < self.options.stop_attempts_max) continue;
                    log.warn("gave up saving torrents to the database", .{});
                    return error.GivenUp;
                },
            };
            if (comptime posix_sim == null) {
                if (self.options.slow_commit_warn_ms > 0) {
                    const finished = std.Io.Timestamp.now(std.Io.Threaded.global_single_threaded.io(), .awake);
                    const ns = started.durationTo(finished).nanoseconds;
                    if (ns > 0) {
                        const elapsed_ms: u64 = @intCast(@divTrunc(ns, std.time.ns_per_ms));
                        if (elapsed_ms >= self.options.slow_commit_warn_ms) {
                            log.warn("slow resume DB commit", .{ .elapsed_ms = elapsed_ms, .changes = changes.len });
                        }
                    }
                }
            }
            if (failures > 0) {
                self.setDiskFull(false);
                log.info("torrents are saved again", .{});
            }
            self.mutex.lock();
            self.commits += 1;
            self.mutex.unlock();
            return;
        }
    }

    fn setDiskFull(self: *TorrentStoreWriter, is_full: bool) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        self.disk_full = is_full;
    }

    fn countWaiting(self: *TorrentStoreWriter) u64 {
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.submitted - self.settled;
    }

    /// Returns whether the writer is stopping.
    fn pauseBeforeRetry(self: *TorrentStoreWriter) bool {
        self.mutex.lock();
        defer self.mutex.unlock();
        // New changes also end the wait. That only means an earlier attempt.
        self.changed.timedWait(&self.mutex, self.options.retry_delay_ms * std.time.ns_per_ms) catch {};
        return self.stopping;
    }

    fn settle(self: *TorrentStoreWriter, count: u64, result: Status) void {
        const waker = blk: {
            self.mutex.lock();
            defer self.mutex.unlock();
            for (0..count) |_| {
                self.settled += 1;
                if (result == .rejected) self.rejected.append(self.allocator, self.settled) catch {
                    self.unrecorded_rejections += 1;
                    if (self.rejection_tracking_lost_from == null) self.rejection_tracking_lost_from = self.settled;
                };
            }
            assert(self.settled <= self.submitted);
            self.changed.broadcast();
            break :blk self.waker;
        };
        if (waker) |w| w.wake();
    }
};

test "settling a store ticket wakes the attached waker" {
    var wakes: usize = 0;
    const waker: Waker = .{
        .ctx = &wakes,
        .wake_fn = struct {
            fn wake(ctx: ?*anyopaque) void {
                const count: *usize = @ptrCast(@alignCast(ctx.?));
                count.* += 1;
            }
        }.wake,
    };
    var writer = TorrentStoreWriter{
        .allocator = std.testing.allocator,
        .store = undefined,
        .options = .{},
        .thread = undefined,
        .waiting = .init(std.testing.allocator),
        .submitted = 2,
    };
    defer writer.waiting.arena.deinit();

    try std.testing.expect(!writer.hasWaker());
    writer.setWaker(waker);
    try std.testing.expect(writer.hasWaker());

    writer.settle(1, .saved);
    try std.testing.expectEqual(@as(usize, 1), wakes);

    writer.clearWaker();
    try std.testing.expect(!writer.hasWaker());
    writer.settle(1, .saved);
    try std.testing.expectEqual(@as(usize, 1), wakes);
}

test "a rejected store ticket cannot appear saved after allocation failure" {
    var storage: [0]u8 = .{};
    var fixed = std.heap.FixedBufferAllocator.init(&storage);
    var writer = TorrentStoreWriter{
        .allocator = fixed.allocator(),
        .store = undefined,
        .options = .{},
        .thread = undefined,
        .waiting = .init(std.testing.allocator),
        .submitted = 3,
    };
    defer writer.waiting.arena.deinit();
    writer.settle(1, .saved);
    writer.settle(1, .rejected);
    writer.settle(1, .saved);
    try std.testing.expectEqual(Status.saved, writer.status(1));
    try std.testing.expectEqual(Status.rejected, writer.status(2));
    // Conservative after losing history. No caller may delete or move files
    // on the basis of a status we can no longer prove.
    try std.testing.expectEqual(Status.rejected, writer.status(3));
    try std.testing.expectEqual(@as(u64, 1), writer.unrecorded_rejections);
}

const StoreFixture = struct {
    tmp: @import("fs_compat").TmpDir,
    path: [:0]u8,

    fn init() !StoreFixture {
        const fs = @import("fs_compat");
        var tmp = fs.tmpDir(.{});
        errdefer tmp.cleanup();
        return .{
            .tmp = tmp,
            .path = try std.fmt.allocPrintSentinel(std.testing.allocator, ".zig-cache/tmp/{s}/resume.db", .{tmp.sub_path}, 0),
        };
    }

    fn deinit(self: *StoreFixture) void {
        std.testing.allocator.free(self.path);
        self.tmp.cleanup();
    }

    fn exec(self: *StoreFixture, sql: [:0]const u8) !void {
        const sqlite = @import("sqlite3.zig");
        var db: ?*sqlite.Db = null;
        const flags = sqlite.SQLITE_OPEN_READWRITE | sqlite.SQLITE_OPEN_CREATE;
        try std.testing.expectEqual(sqlite.SQLITE_OK, sqlite.sqlite3_open_v2(self.path, &db, flags, null));
        defer _ = sqlite.sqlite3_close(db.?);
        try sqlite.exec(db.?, sql);
    }
};

fn testHash(byte: u8) store_mod.InfoHash {
    return @splat(byte);
}

fn testTorrentWithHash(info_hash: store_mod.InfoHash, name: []const u8) store_mod.Torrent {
    return .{
        .info_hash = info_hash,
        .source = .{ .metainfo = "d4:infode" },
        .name = name,
        .save_path = "/data",
        .added_on = 100,
    };
}

fn testTorrent(byte: u8, name: []const u8) store_mod.Torrent {
    return testTorrentWithHash(testHash(byte), name);
}

fn testTorrentFor(index: usize, name: []const u8) store_mod.Torrent {
    var info_hash: store_mod.InfoHash = @splat(0);
    info_hash[0] = @truncate(index);
    info_hash[1] = @truncate(index >> 8);
    info_hash[2] = @truncate(index >> 16);
    info_hash[3] = @truncate(index >> 24);
    return testTorrentWithHash(info_hash, name);
}

fn testAdd(torrent: store_mod.Torrent) Change {
    return .{ .add = .{ .torrent = torrent } };
}

fn waitForWorkerWaiting(writer: *TorrentStoreWriter, at_least: u64) void {
    writer.mutex.lock();
    defer writer.mutex.unlock();
    while (writer.test_wait_count < at_least) {
        writer.test_wait_cond.wait(&writer.mutex);
    }
}

fn waitForSettled(writer: *TorrentStoreWriter, target: Ticket) !void {
    writer.mutex.lock();
    defer writer.mutex.unlock();
    while (writer.settled < target) {
        writer.changed.timedWait(&writer.mutex, 5 * std.time.ns_per_s) catch return error.TestStoreDrainTimedOut;
    }
}

/// Wake the worker while the writer is still corked and wait for it to park
/// again. The waiting changes must remain uncommitted.
fn expectWakeStillCorked(writer: *TorrentStoreWriter, expected_waiting: usize, expected_settled: Ticket, expected_commits: u64) !void {
    writer.mutex.lock();
    defer writer.mutex.unlock();
    const before = writer.test_wait_count;
    writer.changed.broadcast();
    while (writer.test_wait_count <= before and writer.settled == expected_settled) {
        writer.test_wait_cond.wait(&writer.mutex);
    }
    try std.testing.expectEqual(expected_settled, writer.settled);
    try std.testing.expectEqual(expected_commits, writer.commits);
    try std.testing.expectEqual(expected_waiting, writer.waiting.changes.items.len);
}

test "a corked batch commits once and settles every ticket" {
    var fixture = try StoreFixture.init();
    defer fixture.deinit();
    const writer = try TorrentStoreWriter.create(std.testing.allocator, try TorrentStore.open(fixture.path), .{});

    const count = 25;
    var tickets: [count]Ticket = undefined;
    var names: [count][16]u8 = undefined;
    {
        errdefer _ = writer.destroy();
        waitForWorkerWaiting(writer, 1);
        {
            writer.beginBatch();
            defer writer.endBatch();
            for (0..count) |i| {
                const name = try std.fmt.bufPrint(&names[i], "torrent {d}", .{i});
                tickets[i] = try writer.submit(testAdd(testTorrent(@intCast(i + 1), name)));
                try std.testing.expectEqual(@as(Ticket, @intCast(i + 1)), tickets[i]);
            }
            for (tickets) |ticket| {
                try std.testing.expectEqual(Status.waiting, writer.status(ticket));
            }
            try std.testing.expectEqual(@as(u64, 0), writer.commitCount());
            // A stray wake while corked must make the worker wait again
            // instead of taking the partial batch.
            try expectWakeStillCorked(writer, count, 0, 0);
        }
        writer.flush();
        try std.testing.expectEqual(@as(u64, 1), writer.commitCount());
        for (tickets) |ticket| {
            try std.testing.expectEqual(Status.saved, writer.status(ticket));
        }
    }
    try std.testing.expectEqual(@as(u64, 0), writer.destroy());

    var store = try TorrentStore.open(fixture.path);
    defer store.close();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    try std.testing.expectEqual(@as(usize, count), (try store.list(allocator)).len);
    for (0..count) |i| {
        const loaded = try store.load(allocator, testHash(@intCast(i + 1)));
        const expected = try std.fmt.allocPrint(allocator, "torrent {d}", .{i});
        try std.testing.expectEqualStrings(expected, loaded.name);
    }
}

test "nested batches stay corked until the outermost end" {
    var fixture = try StoreFixture.init();
    defer fixture.deinit();
    const writer = try TorrentStoreWriter.create(std.testing.allocator, try TorrentStore.open(fixture.path), .{});
    var third: Ticket = undefined;
    {
        errdefer _ = writer.destroy();
        waitForWorkerWaiting(writer, 1);
        writer.beginBatch();
        defer writer.endBatch();
        const first = try writer.submit(testAdd(testTorrent(1, "one")));
        var second: Ticket = undefined;
        {
            writer.beginBatch();
            defer writer.endBatch();
            second = try writer.submit(testAdd(testTorrent(2, "two")));
            try std.testing.expectEqual(Status.waiting, writer.status(first));
            try std.testing.expectEqual(Status.waiting, writer.status(second));
            try std.testing.expectEqual(@as(u64, 0), writer.commitCount());
        }
        // The inner end leaves the outer batch open, so the worker still waits.
        try expectWakeStillCorked(writer, 2, 0, 0);
        try std.testing.expectEqual(Status.waiting, writer.status(first));
        try std.testing.expectEqual(Status.waiting, writer.status(second));
        third = try writer.submit(testAdd(testTorrent(3, "three")));
    }
    writer.flush();
    try std.testing.expectEqual(@as(u64, 1), writer.commitCount());
    try std.testing.expectEqual(Status.saved, writer.status(1));
    try std.testing.expectEqual(Status.saved, writer.status(2));
    try std.testing.expectEqual(Status.saved, writer.status(third));
    try std.testing.expectEqual(@as(u64, 0), writer.destroy());
}

test "a corked batch drains at the change pressure limit before endBatch" {
    var fixture = try StoreFixture.init();
    defer fixture.deinit();
    const writer = try TorrentStoreWriter.create(std.testing.allocator, try TorrentStore.open(fixture.path), .{});
    const total_changes = batch_drain_changes + 44;
    var tickets: [total_changes]Ticket = undefined;
    {
        errdefer _ = writer.destroy();
        waitForWorkerWaiting(writer, 1);
        {
            writer.beginBatch();
            defer writer.endBatch();
            for (0..batch_drain_changes) |i| {
                var name_buf: [16]u8 = undefined;
                const name = try std.fmt.bufPrint(&name_buf, "t{d}", .{i});
                tickets[i] = try writer.submit(testAdd(testTorrentFor(i, name)));
            }
            try waitForSettled(writer, @intCast(batch_drain_changes));
            try std.testing.expectEqual(@as(u64, 1), writer.commitCount());
            try std.testing.expectEqual(Status.saved, writer.status(@intCast(batch_drain_changes)));
            waitForWorkerWaiting(writer, 2);
            for (batch_drain_changes..total_changes) |i| {
                var name_buf: [16]u8 = undefined;
                const name = try std.fmt.bufPrint(&name_buf, "t{d}", .{i});
                tickets[i] = try writer.submit(testAdd(testTorrentFor(i, name)));
            }
            try expectWakeStillCorked(writer, 44, @intCast(batch_drain_changes), 1);
            for (tickets[batch_drain_changes..]) |ticket| {
                try std.testing.expectEqual(Status.waiting, writer.status(ticket));
            }
        }
        writer.flush();
        try std.testing.expectEqual(@as(u64, 2), writer.commitCount());
        for (tickets) |ticket| {
            try std.testing.expectEqual(Status.saved, writer.status(ticket));
        }
    }
    try std.testing.expectEqual(@as(u64, 0), writer.destroy());
}

test "a corked batch drains at half the backlog limit before StoreBacklogFull" {
    var fixture = try StoreFixture.init();
    defer fixture.deinit();
    const backlog_bytes_max: usize = 64 * 1024;
    const writer = try TorrentStoreWriter.create(std.testing.allocator, try TorrentStore.open(fixture.path), .{
        .backlog_bytes_max = backlog_bytes_max,
    });
    var tickets: std.ArrayList(Ticket) = .empty;
    defer tickets.deinit(std.testing.allocator);
    var total_bytes_at_drain: usize = 0;
    {
        errdefer _ = writer.destroy();
        waitForWorkerWaiting(writer, 1);
        {
            writer.beginBatch();
            defer writer.endBatch();
            var expected_waits: u64 = 1;
            var index: usize = 0;
            for (0..3) |_| {
                const stage_start_commits = writer.commitCount();
                const stage_start_tickets = tickets.items.len;
                var observed_capacity: usize = 0;
                while (true) {
                    writer.mutex.lock();
                    const capacity = writer.waiting.arena.queryCapacity();
                    const waiting = writer.waiting.changes.items.len;
                    const commits = writer.commits;
                    writer.mutex.unlock();
                    if (commits > stage_start_commits) {
                        observed_capacity = @max(observed_capacity, backlog_bytes_max / 2);
                        break;
                    }
                    if (capacity >= backlog_bytes_max / 2) {
                        observed_capacity = @max(observed_capacity, capacity);
                        break;
                    }
                    if (tickets.items.len > stage_start_tickets and
                        waiting < tickets.items.len - stage_start_tickets)
                    {
                        // The worker already took this stage's changes.
                        observed_capacity = @max(observed_capacity, backlog_bytes_max / 2);
                        break;
                    }
                    try std.testing.expect(tickets.items.len < 100_000);
                    var name_buf: [16]u8 = undefined;
                    const name = try std.fmt.bufPrint(&name_buf, "t{d}", .{index});
                    const ticket = try writer.submit(testAdd(testTorrentFor(index, name)));
                    try tickets.append(std.testing.allocator, ticket);
                    index += 1;
                }
                const stage_changes = tickets.items.len - stage_start_tickets;
                try std.testing.expect(stage_changes > 0);
                // The half-backlog pressure path, not the change-count path,
                // must be what drained this stage.
                try std.testing.expect(stage_changes < batch_drain_changes);
                try waitForSettled(writer, @intCast(tickets.items.len));
                try std.testing.expect(writer.commitCount() > stage_start_commits);
                writer.mutex.lock();
                const waiting = writer.waiting.changes.items.len;
                writer.mutex.unlock();
                try std.testing.expectEqual(@as(usize, 0), waiting);
                expected_waits += 1;
                waitForWorkerWaiting(writer, expected_waits);
                total_bytes_at_drain += observed_capacity;
            }
        }
        writer.flush();
        try std.testing.expectEqual(@as(u64, 3), writer.commitCount());
        for (tickets.items) |ticket| {
            try std.testing.expectEqual(Status.saved, writer.status(ticket));
        }
    }
    try std.testing.expect(tickets.items.len > 0);
    try std.testing.expect(total_bytes_at_drain > backlog_bytes_max);
    try std.testing.expectEqual(@as(u64, 0), writer.destroy());
}

test "an unbatched submit wakes the worker without beginBatch" {
    var fixture = try StoreFixture.init();
    defer fixture.deinit();
    const writer = try TorrentStoreWriter.create(std.testing.allocator, try TorrentStore.open(fixture.path), .{});
    {
        errdefer _ = writer.destroy();
        const first = try writer.submit(testAdd(testTorrent(1, "one")));
        try std.testing.expectEqual(@as(Ticket, 1), first);
        writer.flush();
        try std.testing.expectEqual(Status.saved, writer.status(first));
        try std.testing.expectEqual(@as(u64, 1), writer.commitCount());

        // After the worker settles the first change and waits again.
        const second = try writer.submit(testAdd(testTorrent(2, "two")));
        try std.testing.expectEqual(@as(Ticket, 2), second);
        writer.flush();
        try std.testing.expectEqual(Status.saved, writer.status(second));
        try std.testing.expectEqual(@as(u64, 2), writer.commitCount());
    }
    try std.testing.expectEqual(@as(u64, 0), writer.destroy());
}

test "a corked batch settles rejected changes individually in ticket order" {
    var fixture = try StoreFixture.init();
    defer fixture.deinit();
    var store = try TorrentStore.open(fixture.path);
    fixture.exec("CREATE TRIGGER reject_bad BEFORE UPDATE ON torrents WHEN new.name = 'bad' BEGIN SELECT RAISE(ABORT, 'no'); END") catch |err| {
        store.close();
        return err;
    };
    const writer = TorrentStoreWriter.create(std.testing.allocator, store, .{}) catch |err| {
        store.close();
        return err;
    };
    var tickets: [3]Ticket = undefined;
    {
        errdefer _ = writer.destroy();
        writer.beginBatch();
        defer writer.endBatch();
        tickets[0] = try writer.submit(testAdd(testTorrent(1, "one")));
        tickets[1] = try writer.submit(testAdd(testTorrent(2, "bad")));
        tickets[2] = try writer.submit(testAdd(testTorrent(3, "three")));
        for (tickets) |ticket| {
            try std.testing.expectEqual(Status.waiting, writer.status(ticket));
        }
        try std.testing.expectEqual(@as(u64, 0), writer.commitCount());
    }
    writer.flush();
    try std.testing.expectEqual(@as(Ticket, 1), tickets[0]);
    try std.testing.expectEqual(@as(Ticket, 2), tickets[1]);
    try std.testing.expectEqual(@as(Ticket, 3), tickets[2]);
    try std.testing.expectEqual(Status.saved, writer.status(tickets[0]));
    try std.testing.expectEqual(Status.rejected, writer.status(tickets[1]));
    try std.testing.expectEqual(Status.saved, writer.status(tickets[2]));
    // The rejected batch rolls back; the two good changes each commit alone.
    try std.testing.expectEqual(@as(u64, 2), writer.commitCount());
    try std.testing.expectEqual(@as(u64, 1), writer.destroy());

    var reopened = try TorrentStore.open(fixture.path);
    defer reopened.close();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    try std.testing.expectEqualStrings("one", (try reopened.load(allocator, testHash(1))).name);
    try std.testing.expectError(error.TorrentNotFound, reopened.load(allocator, testHash(2)));
    try std.testing.expectEqualStrings("three", (try reopened.load(allocator, testHash(3))).name);
}

/// Copy a value with everything that it points to directly into `dest`,
/// avoiding multi-KiB stack copies of large structs like `TorrentRecord`.
fn cloneInto(arena: std.mem.Allocator, dest: anytype, src: anytype) error{OutOfMemory}!void {
    const T = @TypeOf(dest.*);
    switch (@typeInfo(T)) {
        .pointer => |pointer| {
            comptime assert(pointer.size == .slice);
            const copy = try arena.alloc(pointer.child, src.*.len);
            for (copy, src.*) |*to, *from| try cloneInto(arena, to, from);
            dest.* = copy;
        },
        .optional => {
            if (src.*) |*v| {
                dest.* = @as(@typeInfo(T).optional.child, undefined);
                try cloneInto(arena, &dest.*.?, v);
            } else {
                dest.* = null;
            }
        },
        .@"struct" => |info| {
            inline for (info.field_names) |name| {
                try cloneInto(arena, &@field(dest.*, name), &@field(src.*, name));
            }
        },
        .@"union" => switch (src.*) {
            inline else => |*payload, tag| {
                dest.* = @unionInit(T, @tagName(tag), undefined);
                try cloneInto(arena, &@field(dest.*, @tagName(tag)), payload);
            },
        },
        else => dest.* = src.*,
    }
}
