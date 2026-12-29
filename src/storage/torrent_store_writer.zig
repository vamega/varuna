//! A thread that writes changes to the torrent store, because SQLite blocks and
//! must not run on the event-loop thread.
//!
//! Changes are written in the order of `submit`, and those that wait together
//! share one commit. A ticket tells whether a change is on the disk; whoever
//! deletes or moves files must wait for that first.

const std = @import("std");
const assert = std.debug.assert;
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
    /// number of changes that could not be written.
    pub fn destroy(self: *TorrentStoreWriter) u64 {
        self.mutex.lock();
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
        self.changed.broadcast();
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

    /// The next changes, or null when there are none and none will come.
    fn take(self: *TorrentStoreWriter) ?Batch {
        self.mutex.lock();
        defer self.mutex.unlock();
        while (self.waiting.changes.items.len == 0) {
            if (self.stopping) return null;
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
