//! Linux daemon data files. A PieceStore owns keys (-2 and down), not
//! descriptors. -1 is still a missing file, and a non-negative number is a
//! borrowed descriptor (standalone tools and tests). Only the event loop
//! changes this pool. Its addresses never cross into the startup workers.
const std = @import("std");
const posix = @import("posix_compat");
const linux = std.os.linux;
const ifc = @import("io_interface.zig");
const disk_deadline = @import("disk_deadline.zig");
const disk_scheduler = @import("disk_scheduler.zig");
const disk_failure = @import("disk_failure.zig");
const StorageDevice = disk_failure.StorageDevice;
const Clock = @import("clock.zig").Clock;

pub const DiskSchedule = struct {
    device: ?StorageDevice = null,
    lane: disk_scheduler.Lane = .fast_read,
    /// Foreground read classification identity for per-file history.
    torrent_id: u32 = 0,
    file_index: u32 = 0,
    track_file: bool = false,
};
const log = @import("logging").scoped(.data_files);
const Key = posix.fd_t;
const Allocator = std.mem.Allocator;
const start_threads_max = 8;

/// Startup workers can prepare files while the resident cache is full.
/// Keep half the limit for other descriptors, and scale down the workers
/// and their batches together on hosts with small limits.
pub const Budget = struct {
    handles: usize,
    workers: usize,
    batch: usize,

    pub fn forLimit(requested: u32, soft: u64) Budget {
        const target: u64 = if (requested == 0) 512 else requested;
        const handles = @max(1, @min(target, soft / 2, soft -| 48));
        const workers = std.math.clamp(soft / 32, 1, start_threads_max);
        // At most an eighth of the soft limit goes to the startup batches.
        const batch = @max(1, @min(8, handles, soft / 8 / workers));
        return .{ .handles = @intCast(handles), .workers = @intCast(workers), .batch = @intCast(batch) };
    }
};

pub const Identity = struct {
    device: u64,
    inode: u64,
    missing: u64 = 0,

    pub fn matches(id: Identity, stat: linux.Statx) bool {
        return stat.mask.TYPE and stat.mask.INO and stat.mode & linux.S.IFMT == linux.S.IFREG and
            id.inode == stat.ino and id.device == (@as(u64, stat.dev_major) << 32 | stat.dev_minor);
    }
};

pub const Waiter = struct {
    next: ?*Waiter = null,
    context: *anyopaque = undefined,
    ready: *const fn (*anyopaque, anyerror!Key) void = undefined,
};

pub fn Pool(comptime IO: type) type {
    return struct {
        const Self = @This();
        const Watchdog = disk_deadline.WatchdogOf(IO);
        // Leave room for transfers and the control plane on a busy ring.
        const max_changes = 16;
        const Entry = struct {
            path: [:0]const u8,
            identity: Identity,
            storage_device: ?StorageDevice = null,
            /// Torrent that owns this pooled file, retained after detach for
            /// multi-device timeout confirmation.
            owner_torrent_id: ?u32 = null,
            resident: ?*Handle = null,
            failed: ?anyerror = null,
            waiters: ?*Waiter = null,
            tail: ?*Waiter = null,
            next: ?Key = null,
            retiring: bool = false,
        };
        const Handle = struct {
            pool: *Self,
            key: Key,
            fd: Key = -1,
            pins: usize = 0,
            phase: enum { opening, checking, ready, flushing, closing } = .opening,
            dirty: bool = false,
            write_generation: u64 = 0,
            node: std.DoublyLinkedList.Node = .{},
            c: ifc.Completion = .{},
            watch: disk_deadline.Watch = .{},
            timeout_counted: bool = false,
            info: linux.Statx = undefined,
            sched_charge: disk_scheduler.Charge = .{},
        };

        allocator: Allocator = undefined,
        roots: @import("../storage/path_confinement.zig").Roots = .{},
        io: *IO = undefined,
        limit: usize = 0,
        start_workers: usize = start_threads_max,
        start_batch: usize = 8,
        count: usize = 0,
        peak: usize = 0,
        changes: usize = 0,
        /// Changes whose physical callback is already timed out and quarantined.
        /// Admission gates on the remaining active changes.
        timed_out_changes: usize = 0,
        hits: u64 = 0,
        opens: u64 = 0,
        evictions: u64 = 0,
        slots: std.ArrayList(Entry) = .empty,
        free: ?Key = null,
        cold: ?Key = null,
        tail: ?Key = null,
        idle: std.DoublyLinkedList = .{},
        pumping: bool = false,
        requests: @import("completion_pool.zig").DiskPool(Request) = .{},
        /// Set by the event loop so physical pool submissions and evictions
        /// can be watched against the shared watchdog.
        watchdog: ?*Watchdog = null,
        clock: ?*const Clock = null,
        device_timeout_context: ?*anyopaque = null,
        on_device_timeout: ?*const fn (?*anyopaque, StorageDevice, Key, ?u32) void = null,

        pub fn init(allocator: Allocator, io: *IO, limit: usize) Self {
            return .{ .allocator = allocator, .io = io, .limit = limit };
        }

        fn activeChanges(self: *const Self) usize {
            return self.changes -| self.timed_out_changes;
        }

        fn entry(self: *Self, key: Key) *Entry {
            std.debug.assert(key < -1);
            return &self.slots.items[@intCast(-2 - key)];
        }

        /// The device identity stored for a pooled descriptor. Null for a
        /// borrowed descriptor (`key >= -1`) or a key outside this pool.
        pub fn deviceOf(self: *const Self, key: Key) ?u64 {
            if (key >= -1) return null;
            const raw: i64 = -2 - @as(i64, key);
            if (raw < 0) return null;
            const index: usize = @intCast(raw);
            if (index >= self.slots.items.len) return null;
            return self.slots.items[index].identity.device;
        }

        /// Rich storage topology stored for a pooled descriptor. Null for a
        /// borrowed descriptor (`key >= -1`) or an unknown key.
        pub fn storageDeviceOf(self: *const Self, key: Key) ?StorageDevice {
            if (key >= -1) return null;
            const raw: i64 = -2 - @as(i64, key);
            if (raw < 0) return null;
            const index: usize = @intCast(raw);
            if (index >= self.slots.items.len) return null;
            return self.slots.items[index].storage_device;
        }

        pub fn add(self: *Self, path: []const u8, identity: Identity) !Key {
            return self.addWithStorageDevice(path, identity, StorageDevice.single(identity.device));
        }

        pub fn addWithStorageDevice(self: *Self, path: []const u8, identity: Identity, storage_device: ?StorageDevice) !Key {
            std.debug.assert(self.limit != 0);
            const owned = try self.allocator.dupeSentinel(u8, path, 0);
            errdefer self.allocator.free(owned);
            const key = if (self.free) |key| blk: {
                self.free = self.entry(key).next;
                break :blk key;
            } else blk: {
                if (self.slots.items.len >= std.math.maxInt(Key)) return error.TooManyFiles;
                try self.slots.append(self.allocator, undefined);
                break :blk -1 - @as(Key, @intCast(self.slots.items.len));
            };
            self.entry(key).* = .{ .path = owned, .identity = identity, .storage_device = storage_device };
            return key;
        }

        /// Remember which torrent owns these pooled files so detached
        /// eviction timeouts keep a stable origin across all its files.
        pub fn setOwnerTorrentId(self: *Self, keys: []const Key, owner_torrent_id: ?u32) void {
            for (keys) |key| {
                if (key >= -1) continue;
                const raw: i64 = -2 - @as(i64, key);
                if (raw < 0) continue;
                const index: usize = @intCast(raw);
                if (index >= self.slots.items.len) continue;
                self.slots.items[index].owner_torrent_id = owner_torrent_id;
            }
        }

        fn forget(self: *Self, key: Key) void {
            const e = self.entry(key);
            std.debug.assert(e.resident == null and e.waiters == null);
            self.allocator.free(e.path);
            e.next = self.free;
            self.free = key;
        }

        /// A store is retired only after its users (including a last sync)
        /// have drained. An eviction may still have its own I/O outstanding.
        pub fn retire(self: *Self, keys: []const Key) void {
            for (keys) |key| {
                const e = self.entry(key);
                e.retiring = true;
                const h = e.resident orelse {
                    if (e.waiters == null) self.forget(key);
                    continue;
                };
                if (h.phase == .ready and h.pins == 0) {
                    self.idle.remove(&h.node);
                    self.idle.prepend(&h.node);
                }
            }
            self.pump();
        }

        /// If the descriptor is ready, return it with a pin. Otherwise the
        /// caller keeps waiter alive until ready is called from a completion.
        pub fn pin(self: *Self, key: Key, waiter: *Waiter, context: *anyopaque, ready: *const fn (*anyopaque, anyerror!Key) void) !?Key {
            if (key >= 0) return key;
            const e = self.entry(key);
            if (e.failed) |err| return err;
            if (e.retiring) return error.OperationCanceled;
            if (e.resident) |h| {
                if (h.phase == .ready) {
                    self.hits += 1;
                    if (h.pins == 0) self.idle.remove(&h.node);
                    h.pins += 1;
                    return h.fd;
                }
            } else if (e.waiters == null) {
                if (self.count < self.limit and self.activeChanges() < max_changes and self.cold == null) {
                    try self.open(key);
                } else {
                    if (self.activeChanges() == 0) if (self.idle.first) |node| try self.evict(@fieldParentPtr("node", node));
                    self.enqueue(key);
                }
            }
            waiter.* = .{ .context = context, .ready = ready };
            if (e.tail) |last| last.next = waiter else e.waiters = waiter;
            e.tail = waiter;
            return null;
        }

        pub fn release(self: *Self, key: Key) void {
            if (key >= -1) return;
            const h = self.entry(key).resident.?;
            std.debug.assert(h.phase == .ready and h.pins > 0);
            h.pins -= 1;
            if (h.pins == 0) {
                if (self.entry(key).retiring) self.idle.prepend(&h.node) else self.idle.append(&h.node);
                self.pump();
            }
        }

        fn enqueue(self: *Self, key: Key) void {
            if (self.tail) |tail| self.entry(tail).next = key else self.cold = key;
            self.tail = key;
            self.entry(key).next = null;
        }

        // During fan-out keep a pin of our own. A callback can release its
        // pin, stop the torrent or submit the next span before returning.
        fn notify(self: *Self, key: Key, result: anyerror!Key) void {
            const e = self.entry(key);
            var next = e.waiters;
            e.waiters = null;
            e.tail = null;
            while (next) |w| {
                next = w.next;
                if (result) |_| self.entry(key).resident.?.pins += 1 else |_| {}
                w.ready(w.context, result);
            }
        }

        fn open(self: *Self, key: Key) !void {
            const e = self.entry(key);
            const h = try self.allocator.create(Handle);
            errdefer self.allocator.destroy(h);
            h.* = .{ .pool = self, .key = key };
            // Never create or truncate on a cache miss. Verify *the opened
            // descriptor* before allowing even one write through it.
            try self.io.openat(try self.roots.openOp(.{
                .dir_fd = if (@import("builtin").os.tag == .linux) linux.AT.FDCWD else std.c.AT.FDCWD,
                .path = e.path,
                .flags = .{ .ACCMODE = .RDWR, .CLOEXEC = true, .NONBLOCK = true },
            }), &h.c, h, onChange);
            e.resident = h;
            self.count += 1;
            self.peak = @max(self.peak, self.count);
            self.opens += 1;
            self.changes += 1;
        }

        fn evict(self: *Self, h: *Handle) !void {
            std.debug.assert(h.phase == .ready and h.pins == 0);
            h.c = .{};
            const slot_entry = self.entry(h.key);
            const flush = h.dirty and slot_entry.failed == null;
            // Publish the new state before submitting: a backend may invoke
            // the callback inline inside the submit call.
            h.phase = if (flush) .flushing else .closing;
            self.idle.remove(&h.node);
            if (!slot_entry.retiring) self.evictions += 1;
            self.changes += 1;
            const rollback = struct {
                fn call(pool: *Self, handle: *Handle, counted: bool) void {
                    pool.changes -= 1;
                    if (counted) pool.evictions -= 1;
                    handle.phase = .ready;
                    pool.idle.prepend(&handle.node);
                }
            }.call;
            const counted = !slot_entry.retiring;
            if (flush) {
                if (self.watchdog) |watchdog| {
                    const clock = self.clock orelse @panic("data_files watchdog without clock");
                    const now_us = clock.monotonicUs();
                    const now_ms: i64 = @intCast(now_us / std.time.us_per_ms);
                    const sched_device = slot_entry.storage_device orelse StorageDevice.single(slot_entry.identity.device);
                    const sched_domain = if (watchdog.scheduler) |s| s.resolve(sched_device, now_ms) else 0;
                    if (watchdog.scheduler) |s| {
                        if (sched_domain != 0) {
                            s.admitUnconditional(sched_domain, .write, 1, now_ms);
                            h.sched_charge = .{
                                .domain = sched_domain,
                                .generation = s.domains[sched_domain].generation,
                                .spans = 1,
                            };
                        }
                    }
                    const sample: disk_scheduler.Sample = if (watchdog.scheduler) |s| s.onPhysicalStart(sched_domain, .write, now_us) else .{};
                    watchdog.watch(&h.watch, &h.c, h, onChange, h, evictTimeout, now_ms, sample);
                    errdefer watchdog.rollbackSubmit(&h.watch);
                    self.io.fsync(.{ .fd = h.fd, .datasync = true }, &h.c, &h.watch, Watchdog.onTargetDone) catch |err| {
                        if (watchdog.scheduler) |s| if (h.sched_charge.domain != 0) {
                            s.releaseCharged(h.sched_charge, .write);
                            h.sched_charge = .{};
                        };
                        rollback(self, h, counted);
                        return err;
                    };
                } else {
                    self.io.fsync(.{ .fd = h.fd, .datasync = true }, &h.c, h, onChange) catch |err| {
                        rollback(self, h, counted);
                        return err;
                    };
                }
            } else {
                self.io.close(.{ .fd = h.fd }, &h.c, h, onChange) catch |err| {
                    rollback(self, h, counted);
                    return err;
                };
            }
        }

        fn evictTimeout(userdata: ?*anyopaque) void {
            const h: *Handle = @ptrCast(@alignCast(userdata.?));
            const self = h.pool;
            const slot_entry = self.entry(h.key);
            slot_entry.failed = error.DiskIoTimeout;
            if (!h.timeout_counted) {
                h.timeout_counted = true;
                self.timed_out_changes += 1;
            }
            log.warn("data file eviction sync timed out", .{ .path = slot_entry.path });
            const device = slot_entry.storage_device orelse StorageDevice.single(slot_entry.identity.device);
            if (self.on_device_timeout) |cb| cb(self.device_timeout_context, device, h.key, slot_entry.owner_torrent_id);
        }

        /// Whether any descriptor of `keys` is pinned, waiting, or has a
        /// physical request or eviction in flight.
        pub fn hasPendingOpsFor(self: *const Self, keys: []const Key) bool {
            for (keys) |key| {
                if (key >= -1) continue;
                if (self.entryConst(key).waiters != null) return true;
                if (self.entryConst(key).resident) |h| {
                    if (h.pins > 0 or h.phase != .ready) return true;
                }
            }
            return false;
        }

        fn entryConst(self: *const Self, key: Key) *const Entry {
            std.debug.assert(key < -1);
            return &self.slots.items[@intCast(-2 - key)];
        }

        /// Files waiting in the queue for a free open handle.
        pub fn waitingCount(self: *const Self) usize {
            var count: usize = 0;
            var key = self.cold;
            while (key) |current| : (key = self.slots.items[@intCast(-2 - current)].next) count += 1;
            return count;
        }

        /// Only evict when a file is needed, or when a store has gone away.
        /// Retried every pass of the loop if a submission queue was full.
        pub fn pump(self: *Self) void {
            if (self.limit == 0 or self.pumping) return;
            self.pumping = true;
            defer self.pumping = false;
            while (self.activeChanges() < max_changes) {
                if (self.idle.first) |node| {
                    const h: *Handle = @fieldParentPtr("node", node);
                    if (self.entry(h.key).retiring or self.entry(h.key).failed != null or self.entry(h.key).waiters != null or (self.cold != null and self.count >= self.limit and self.activeChanges() == 0)) {
                        self.evict(h) catch return;
                        continue;
                    }
                }
                const key = self.cold orelse return;
                if (self.count >= self.limit) return;
                const e = self.entry(key);
                self.cold = e.next;
                if (self.cold == null) self.tail = null;
                e.next = null;
                self.open(key) catch |err| self.notify(key, err);
            }
        }

        fn closed(self: *Self, h: *Handle) void {
            const key = h.key;
            const e = self.entry(key);
            e.resident = null;
            self.count -= 1;
            self.allocator.destroy(h);
            if (e.waiters != null) {
                if (e.failed) |err| self.notify(key, err) else self.enqueue(key);
            } else if (e.retiring) self.forget(key);
        }

        fn discard(self: *Self, h: *Handle, err: ?anyerror) void {
            self.discardEx(h, err, false);
        }

        fn discardEx(self: *Self, h: *Handle, err: ?anyerror, keep_dirty: bool) void {
            if (err) |reason| {
                self.entry(h.key).failed = reason;
                log.warn("data file unavailable", .{ .path = self.entry(h.key).path, .reason = reason });
            }
            if (!keep_dirty) h.dirty = false;
            h.phase = .ready;
            self.idle.prepend(&h.node);
            self.evict(h) catch {};
        }

        fn onChange(userdata: ?*anyopaque, _: *ifc.Completion, result: ifc.Result) ifc.CallbackAction {
            const h: *Handle = @ptrCast(@alignCast(userdata.?));
            const self = h.pool;
            const key = h.key;
            self.changes -= 1;
            if (h.timeout_counted) {
                h.timeout_counted = false;
                std.debug.assert(self.timed_out_changes > 0);
                self.timed_out_changes -= 1;
            }
            defer self.pump();
            switch (h.phase) {
                .opening => {
                    h.fd = result.openat catch |err| {
                        self.notify(key, err);
                        self.closed(h);
                        return .disarm;
                    };
                    h.c = .{};
                    self.io.statx(.{ .dir_fd = h.fd, .path = "", .flags = linux.AT.EMPTY_PATH, .buf = &h.info }, &h.c, h, onChange) catch |err| {
                        self.discard(h, err);
                        return .disarm;
                    };
                    h.phase = .checking;
                    self.changes += 1;
                },
                .checking => {
                    result.statx catch |err| {
                        self.discard(h, err);
                        return .disarm;
                    };
                    if (!self.entry(key).identity.matches(h.info)) {
                        self.discard(h, error.StaleFileHandle);
                        return .disarm;
                    }
                    h.phase = .ready;
                    h.pins = 1;
                    self.notify(key, h.fd);
                    self.release(key);
                },
                .flushing => {
                    if (self.watchdog) |watchdog| {
                        if (watchdog.scheduler) |s| if (h.sched_charge.domain != 0) {
                            s.releaseCharged(h.sched_charge, .write);
                            h.sched_charge = .{};
                        };
                    }
                    result.fsync catch |err| {
                        if (err == error.DiskIoTimeout) {
                            self.entry(key).failed = err;
                            self.discardEx(h, err, true);
                            return .disarm;
                        }
                        self.discard(h, err);
                        return .disarm;
                    };
                    self.discard(h, null);
                },
                .closing => {
                    result.close catch |err| {
                        self.entry(key).failed = err;
                    };
                    self.closed(h);
                },
                .ready => unreachable,
            }
            return .disarm;
        }

        // A previously evicted file has already crossed a successful sync
        // barrier. Keep a failed barrier visible to the next durability sweep.
        pub fn needsSync(self: *Self, key: Key) bool {
            if (key >= -1) return key >= 0;
            const e = self.entry(key);
            if (e.failed != null) return true;
            const h = e.resident orelse return false;
            return h.dirty or h.phase == .flushing;
        }

        const Op = union(enum) {
            read: ifc.ReadOp,
            write: ifc.WriteOp,
            fsync: ifc.FsyncOp,
            fallocate: ifc.FallocateOp,
        };
        const Request = struct {
            pool: *Self,
            op: Op,
            key: Key,
            completion: *ifc.Completion,
            userdata: ?*anyopaque,
            callback: ifc.Callback,
            wait: Waiter = undefined,
            generation: u64 = 0,
            watch: ?*disk_deadline.Watch = null,
            watchdog: ?*Watchdog = null,
            timeout_ud: ?*anyopaque = null,
            timeout_cb: ?*const fn (?*anyopaque) void = null,
            clock: ?*const Clock = null,
            sched: DiskSchedule = .{},

            fn start(r: *Request, fd: Key) !void {
                if (r.op == .fsync and r.key < -1) r.generation = r.pool.entry(r.key).resident.?.write_generation;
                switch (r.op) {
                    inline else => |args, tag| {
                        var real = args;
                        real.fd = fd;
                        if (r.watchdog) |watchdog| {
                            const now_us = r.clock.?.monotonicUs();
                            const now_ms: i64 = @intCast(now_us / std.time.us_per_ms);
                            const domain = if (watchdog.scheduler) |s| s.resolve(r.sched.device, now_ms) else 0;
                            const sample: disk_scheduler.Sample = if (watchdog.scheduler) |s|
                                s.onPhysicalStartTracked(
                                    domain,
                                    r.sched.lane,
                                    now_us,
                                    r.sched.torrent_id,
                                    r.sched.file_index,
                                    r.sched.track_file,
                                )
                            else
                                .{};
                            watchdog.watch(
                                r.watch.?,
                                r.completion,
                                r,
                                done,
                                r.timeout_ud,
                                r.timeout_cb.?,
                                now_ms,
                                sample,
                            );
                            errdefer watchdog.rollbackSubmit(r.watch.?);
                            try @field(IO, @tagName(tag))(r.pool.io, real, r.completion, r.watch.?, Watchdog.onTargetDone);
                        } else {
                            try @field(IO, @tagName(tag))(r.pool.io, real, r.completion, r, done);
                        }
                    },
                }
            }

            fn acquired(context: *anyopaque, result: anyerror!Key) void {
                const r: *Request = @ptrCast(@alignCast(context));
                const fd = result catch |err| return r.fail(err);
                r.start(fd) catch |err| {
                    r.pool.release(r.key);
                    r.fail(err);
                };
            }

            fn fail(r: *Request, err: anyerror) void {
                const result: ifc.Result = switch (r.op) {
                    inline else => |_, tag| @unionInit(ifc.Result, @tagName(tag), err),
                };
                r.finish(result);
            }

            fn done(ud: ?*anyopaque, _: *ifc.Completion, result: ifc.Result) ifc.CallbackAction {
                const r: *Request = @ptrCast(@alignCast(ud.?));
                const pooled = r.key < -1;
                const e = if (pooled) r.pool.entry(r.key) else undefined;
                const timed_out = isDiskTimeoutResult(result) or (if (r.watch) |watch| watch.expired else false);
                if (pooled) switch (result) {
                    .write, .fallocate => {
                        e.resident.?.dirty = true;
                        e.resident.?.write_generation +%= 1;
                    },
                    .fsync => |outcome| if (outcome) |_| {
                        // A write completed after submission needs its own barrier.
                        // A timed-out barrier must never clear the dirty flag.
                        if (!timed_out and r.generation == e.resident.?.write_generation) e.resident.?.dirty = false;
                    } else |err| {
                        if (@import("disk_failure.zig").classify(err) != .busy) e.failed = err;
                    },
                    else => {},
                };
                r.pool.release(r.key);
                r.finish(result);
                return .disarm;
            }

            fn isDiskTimeoutResult(result: ifc.Result) bool {
                return switch (result) {
                    .read => |r| if (r) |_| false else |err| err == error.DiskIoTimeout,
                    .write => |r| if (r) |_| false else |err| err == error.DiskIoTimeout,
                    .fsync => |r| if (r) |_| false else |err| err == error.DiskIoTimeout,
                    .fallocate => |r| if (r) |_| false else |err| err == error.DiskIoTimeout,
                    else => false,
                };
            }

            fn finish(r: *Request, result: ifc.Result) void {
                const cb = r.callback;
                const c = r.completion;
                const ud = r.userdata;
                // The callback can immediately reuse this request.
                r.pool.requests.release(r.pool.allocator, r);
                _ = cb(ud, c, result);
            }
        };

        pub fn submit(self: *Self, io: *IO, op: Op, c: *ifc.Completion, ud: ?*anyopaque, cb: ifc.Callback) !void {
            const key = switch (op) {
                inline else => |args| args.fd,
            };
            if (key >= -1) return switch (op) {
                inline else => |args, tag| @field(IO, @tagName(tag))(io, args, c, ud, cb),
            };
            const r = try self.requests.acquire(self.allocator);
            errdefer self.requests.release(self.allocator, r);
            r.* = .{ .pool = self, .key = key, .op = op, .completion = c, .userdata = ud, .callback = cb };
            const fd = try self.pin(key, &r.wait, r, Request.acquired) orelse return;
            errdefer self.release(key);
            try r.start(fd);
        }

        /// Submit through the watchdog at the actual physical boundary. A
        /// pooled request waiting for an open is watched only once `Request.start`
        /// hands it to the backend; direct descriptors are watched immediately.
        pub fn submitWatched(
            self: *Self,
            io: *IO,
            op: Op,
            c: *ifc.Completion,
            ud: ?*anyopaque,
            cb: ifc.Callback,
            watch: *disk_deadline.Watch,
            watchdog: *Watchdog,
            timeout_ud: ?*anyopaque,
            timeout_cb: *const fn (?*anyopaque) void,
            clock: *const Clock,
            schedule: DiskSchedule,
        ) !void {
            const key = switch (op) {
                inline else => |args| args.fd,
            };
            if (key >= -1) {
                switch (op) {
                    inline else => |args, tag| {
                        const now_us = clock.monotonicUs();
                        const now_ms: i64 = @intCast(now_us / std.time.us_per_ms);
                        const domain = if (watchdog.scheduler) |s| s.resolve(schedule.device, now_ms) else 0;
                        const sample: disk_scheduler.Sample = if (watchdog.scheduler) |s|
                            s.onPhysicalStartTracked(
                                domain,
                                schedule.lane,
                                now_us,
                                schedule.torrent_id,
                                schedule.file_index,
                                schedule.track_file,
                            )
                        else
                            .{};
                        watchdog.watch(watch, c, ud, cb, timeout_ud, timeout_cb, now_ms, sample);
                        errdefer watchdog.rollbackSubmit(watch);
                        try @field(IO, @tagName(tag))(io, args, c, watch, Watchdog.onTargetDone);
                    },
                }
                return;
            }
            const r = try self.requests.acquire(self.allocator);
            errdefer self.requests.release(self.allocator, r);
            r.* = .{
                .pool = self,
                .key = key,
                .op = op,
                .completion = c,
                .userdata = ud,
                .callback = cb,
                .watch = watch,
                .watchdog = watchdog,
                .timeout_ud = timeout_ud,
                .timeout_cb = timeout_cb,
                .clock = clock,
                .sched = schedule,
            };
            const fd = try self.pin(key, &r.wait, r, Request.acquired) orelse return;
            errdefer self.release(key);
            try r.start(fd);
        }

        pub fn deinit(self: *Self) void {
            if (self.limit == 0) return;
            std.debug.assert(self.count == 0 and self.cold == null and self.changes == 0);
            self.requests.deinit(self.allocator);
            self.slots.deinit(self.allocator);
        }
    };
}

const SimIO = @import("sim_io.zig").SimIO;
const testing = std.testing;
const Trial = struct {
    result: ?ifc.Result = null,
    completion: ifc.Completion = .{},

    fn done(ud: ?*anyopaque, _: *ifc.Completion, result: ifc.Result) ifc.CallbackAction {
        const trial: *Trial = @ptrCast(@alignCast(ud.?));
        std.debug.assert(trial.result == null);
        trial.result = result;
        return .disarm;
    }

    fn wait(t: *Trial, io: *SimIO) !ifc.Result {
        for (0..100) |_| {
            if (t.result) |result| return result;
            try io.tick(0);
        }
        return error.OperationStalled;
    }

    fn make(io: *SimIO, path: [:0]const u8) !Identity {
        var create: Trial = .{};
        try io.openat(.{ .dir_fd = posix.AT.FDCWD, .path = path, .flags = .{ .ACCMODE = .RDWR, .CREAT = true } }, &create.completion, &create, done);
        const fd = try (try create.wait(io)).openat;
        var info: linux.Statx = undefined;
        var stat: Trial = .{};
        try io.statx(.{ .dir_fd = fd, .path = "", .flags = linux.AT.EMPTY_PATH, .buf = &info }, &stat.completion, &stat, done);
        try (try stat.wait(io)).statx;
        var close: Trial = .{};
        try io.close(.{ .fd = fd }, &close.completion, &close, done);
        try (try close.wait(io)).close;
        return .{
            .inode = info.ino,
            .device = @as(u64, info.dev_major) << 32 | info.dev_minor,
        };
    }

    fn finish(pool: *Pool(SimIO), keys: []const Key) !void {
        pool.retire(keys);
        for (0..100) |_| {
            if (pool.count == 0) break;
            try pool.io.tick(0);
        }
        try testing.expectEqual(0, pool.count);
        try testing.expectEqual(0, pool.io.open_fds.count());
        pool.deinit();
    }
};

test "data file pool leaves room for simultaneous multi-file starts" {
    const budget = Budget.forLimit(0, 128);
    try testing.expectEqual(64, budget.handles);
    try testing.expect(budget.workers * budget.batch <= 16);
    try testing.expectEqual(1, Budget.forLimit(1, 1024).batch);
    try testing.expectEqual(512, Budget.forLimit(0, std.math.maxInt(u64)).handles);
    for (64..4097) |soft| {
        const b = Budget.forLimit(65536, soft);
        try testing.expect(b.workers > 0 and b.batch > 0 and b.handles > 0);
        try testing.expect(b.handles <= soft / 2);
        try testing.expect(b.handles + b.workers * b.batch + 32 <= soft);
    }
}

test "data file pool coalesces cold pins and never evicts a pending write" {
    var io = try SimIO.init(testing.allocator, .{});
    defer io.deinit();
    var pool = Pool(SimIO).init(testing.allocator, &io, 1);
    const a = try pool.add("/a", try Trial.make(&io, "/a"));
    const b = try pool.add("/b", try Trial.make(&io, "/b"));
    var first: Trial = .{};
    var second: Trial = .{};
    var other: Trial = .{};
    try pool.submit(&io, .{ .write = .{ .fd = a, .offset = 0, .buf = "a" } }, &first.completion, &first, Trial.done);
    try pool.submit(&io, .{ .write = .{ .fd = a, .offset = 1, .buf = "b" } }, &second.completion, &second, Trial.done);
    try pool.submit(&io, .{ .write = .{ .fd = b, .offset = 0, .buf = "x" } }, &other.completion, &other, Trial.done);
    try testing.expectEqual(1, try (try other.wait(&io)).write);
    try testing.expectEqual(1, try first.result.?.write);
    try testing.expectEqual(1, try second.result.?.write);
    try testing.expectEqual(2, pool.opens);
    try testing.expect(!pool.needsSync(a));
    try testing.expect(pool.needsSync(b));
    var sync: Trial = .{};
    try pool.submit(&io, .{ .fsync = .{ .fd = b } }, &sync.completion, &sync, Trial.done);
    try (try sync.wait(&io)).fsync;
    try testing.expect(!pool.needsSync(b));
    var reader: Trial = .{};
    var buf: [2]u8 = undefined;
    try pool.submit(&io, .{ .read = .{ .fd = a, .offset = 0, .buf = &buf } }, &reader.completion, &reader, Trial.done);
    try testing.expectEqual(2, try (try reader.wait(&io)).read);
    try testing.expectEqualStrings("ab", &buf);
    try testing.expectEqual(1, pool.peak);
    try testing.expectEqual(3, pool.opens);
    try Trial.finish(&pool, &.{ a, b });
}

test "data file pool reports files waiting for a free handle" {
    var io = try SimIO.init(testing.allocator, .{});
    defer io.deinit();
    var pool = Pool(SimIO).init(testing.allocator, &io, 1);
    const a = try pool.add("/a", try Trial.make(&io, "/a"));
    const b = try pool.add("/b", try Trial.make(&io, "/b"));
    try testing.expectEqual(0, pool.waitingCount());
    var first: Trial = .{};
    var second: Trial = .{};
    try pool.submit(&io, .{ .write = .{ .fd = a, .offset = 0, .buf = "a" } }, &first.completion, &first, Trial.done);
    try pool.submit(&io, .{ .write = .{ .fd = b, .offset = 0, .buf = "b" } }, &second.completion, &second, Trial.done);
    try testing.expectEqual(1, pool.waitingCount());
    try testing.expectEqual(1, try (try first.wait(&io)).write);
    try testing.expectEqual(1, try (try second.wait(&io)).write);
    try testing.expectEqual(0, pool.waitingCount());
    try Trial.finish(&pool, &.{ a, b });
}

test "data file pool remembers a failed eviction barrier after closing the file" {
    var io = try SimIO.init(testing.allocator, .{});
    defer io.deinit();
    var pool = Pool(SimIO).init(testing.allocator, &io, 1);
    const a = try pool.add("/a", try Trial.make(&io, "/a"));
    const b = try pool.add("/b", try Trial.make(&io, "/b"));
    var first: Trial = .{};
    try pool.submit(&io, .{ .write = .{ .fd = a, .offset = 0, .buf = "a" } }, &first.completion, &first, Trial.done);
    try testing.expectEqual(1, try (try first.wait(&io)).write);
    io.config.faults.fsync_error_probability = 1.0;
    var reader: Trial = .{};
    var buf: [1]u8 = undefined;
    try pool.submit(&io, .{ .read = .{ .fd = b, .offset = 0, .buf = &buf } }, &reader.completion, &reader, Trial.done);
    try testing.expectEqual(0, try (try reader.wait(&io)).read);
    try testing.expect(pool.needsSync(a));
    var sync: Trial = .{};
    try testing.expectError(error.InputOutput, pool.submit(&io, .{ .fsync = .{ .fd = a } }, &sync.completion, &sync, Trial.done));
    try Trial.finish(&pool, &.{ a, b });
}

test "allowed roots protect a cold data file reopen after a directory is replaced" {
    const confinement = @import("../storage/path_confinement.zig");
    var io = try SimIO.init(testing.allocator, .{});
    defer io.deinit();
    const roots = try confinement.Roots.init(testing.allocator, &io, &.{"/"});
    defer roots.deinit(testing.allocator, &io);
    var pool = Pool(SimIO).init(testing.allocator, &io, 1);
    defer pool.deinit();
    pool.roots = roots;
    var created = false;
    const fd = try confinement.createFile(roots, &io, "/data/sub/file", &created);
    confinement.close(&io, fd);
    const key = try pool.add("/data/sub/file", try Trial.make(&io, "/data/sub/file"));
    try io.setPathSymlink("/data/sub");
    var write: Trial = .{};
    try pool.submit(&io, .{ .write = .{ .fd = key, .offset = 0, .buf = "x" } }, &write.completion, &write, Trial.done);
    try testing.expectError(error.SymLinkLoop, (try write.wait(&io)).write);
    pool.retire(&.{key});
    try testing.expectEqual(0, pool.count);
}

test "data file pool rejects a replacement inode before submitting a write" {
    var io = try SimIO.init(testing.allocator, .{});
    defer io.deinit();
    var pool = Pool(SimIO).init(testing.allocator, &io, 1);
    _ = try Trial.make(&io, "/a");
    const a = try pool.add("/a", .{ .device = 0, .inode = 5 });
    var write: Trial = .{};
    try pool.submit(&io, .{ .write = .{ .fd = a, .offset = 0, .buf = "x" } }, &write.completion, &write, Trial.done);
    try testing.expectError(error.StaleFileHandle, (try write.wait(&io)).write);
    try Trial.finish(&pool, &.{a});
}

test "data file pool stores device identity, including zero, and rejects borrowed keys" {
    var io = try SimIO.init(testing.allocator, .{});
    defer io.deinit();
    var pool = Pool(SimIO).init(testing.allocator, &io, 1);
    const a = try pool.add("/a", .{ .device = 0, .inode = 1 });
    const b = try pool.add("/b", .{ .device = 42, .inode = 2 });
    try testing.expectEqual(@as(?u64, 0), pool.deviceOf(a));
    try testing.expectEqual(@as(?u64, 42), pool.deviceOf(b));
    try testing.expectEqual(@as(?u64, null), pool.deviceOf(0));
    try testing.expectEqual(@as(?u64, null), pool.deviceOf(-1));
    try testing.expectEqual(@as(?u64, null), pool.deviceOf(-100));
    try Trial.finish(&pool, &.{ a, b });
}

test "SimIO statx reports the configured device for path and raw descriptors" {
    var io = try SimIO.init(testing.allocator, .{});
    defer io.deinit();
    var create: Trial = .{};
    try io.openat(.{ .dir_fd = posix.AT.FDCWD, .path = "/a", .flags = .{ .ACCMODE = .RDWR, .CREAT = true } }, &create.completion, &create, Trial.done);
    const fd = try (try create.wait(&io)).openat;
    try io.setFileDevice(fd, @as(u64, 7) << 32 | 3);
    var info: linux.Statx = undefined;
    var stat: Trial = .{};
    try io.statx(.{ .dir_fd = fd, .path = "", .flags = linux.AT.EMPTY_PATH, .buf = &info }, &stat.completion, &stat, Trial.done);
    try (try stat.wait(&io)).statx;
    try testing.expectEqual(@as(u32, 7), info.dev_major);
    try testing.expectEqual(@as(u32, 3), info.dev_minor);
    try testing.expectEqual(@as(u64, 7) << 32 | 3, @as(u64, info.dev_major) << 32 | info.dev_minor);
    var close: Trial = .{};
    try io.close(.{ .fd = fd }, &close.completion, &close, Trial.done);
    try (try close.wait(&io)).close;

    // Device 0 is valid, and raw descriptors seeded by tests report it too.
    try io.setFileBytes(999, "abc");
    try io.setFileDevice(999, 0);
    var raw: linux.Statx = undefined;
    var raw_stat: Trial = .{};
    try io.statx(.{ .dir_fd = 999, .path = "", .flags = linux.AT.EMPTY_PATH, .buf = &raw }, &raw_stat.completion, &raw_stat, Trial.done);
    try (try raw_stat.wait(&io)).statx;
    try testing.expectEqual(@as(u32, 0), raw.dev_major);
    try testing.expectEqual(@as(u32, 0), raw.dev_minor);
    try testing.expect(raw.mask.TYPE);
    try testing.expectEqual(@as(u16, linux.S.IFREG), raw.mode & linux.S.IFMT);
    try testing.expectEqual(@as(u64, 3), raw.size);
}

test "data file pool eviction fsync timeout fails the device and keeps dirty state" {
    const DeviceSeen = struct {
        value: ?StorageDevice = null,
        owner: ?u32 = null,
        fn note(ctx: ?*anyopaque, device: StorageDevice, _: Key, owner: ?u32) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.value = device;
            self.owner = owner;
        }
    };
    var seen: DeviceSeen = .{};
    var io = try SimIO.init(testing.allocator, .{
        .hostility = .none,
        .faults = .{
            .fsync_latency_ns = 10 * std.time.ns_per_s,
            .uncancellable_disk = true,
        },
    });
    defer io.deinit();
    var pool = Pool(SimIO).init(testing.allocator, &io, 1);
    const a = try pool.add("/a", try Trial.make(&io, "/a"));
    const b = try pool.add("/b", try Trial.make(&io, "/b"));
    pool.setOwnerTorrentId(&.{ a, b }, 7);

    var clock = @import("clock.zig").Clock.simAtMs(1_000);
    var watchdog: disk_deadline.WatchdogOf(SimIO) = .{ .timeout_ms = 1_000 };
    pool.watchdog = &watchdog;
    pool.clock = &clock;
    pool.device_timeout_context = &seen;
    pool.on_device_timeout = DeviceSeen.note;

    var first: Trial = .{};
    try pool.submit(&io, .{ .write = .{ .fd = a, .offset = 0, .buf = "a" } }, &first.completion, &first, Trial.done);
    try testing.expectEqual(1, try (try first.wait(&io)).write);
    try testing.expect(pool.entry(a).resident.?.dirty);

    var reader: Trial = .{};
    var buf: [1]u8 = undefined;
    try pool.submit(&io, .{ .read = .{ .fd = b, .offset = 0, .buf = &buf } }, &reader.completion, &reader, Trial.done);
    try testing.expectEqual(@as(usize, 1), watchdog.active_count);

    watchdog.expire(&io, 2_000);
    try testing.expectEqual(@as(?StorageDevice, StorageDevice.single(0)), seen.value);
    try testing.expectEqual(@as(?u32, 7), seen.owner);
    try testing.expectEqual(@as(?anyerror, error.DiskIoTimeout), pool.entry(a).failed);
    try testing.expect(pool.entry(a).resident.?.dirty);
    try testing.expect(pool.needsSync(a));
    try testing.expectEqual(@as(usize, 1), watchdog.expired_pending);

    // The cancel arrives first; the target still owns the handle.
    try io.tick(0);
    try testing.expect(pool.entry(a).resident.?.phase == .flushing);
    try testing.expectEqual(@as(usize, 1), watchdog.expired_pending);

    // A late fsync success ends with DiskIoTimeout and closes the handle
    // without clearing the failed dirty state.
    try io.advance(10 * std.time.ns_per_s);
    try testing.expectEqual(@as(usize, 0), watchdog.expired_pending);
    try testing.expect(pool.needsSync(a));
    if (pool.entry(a).resident) |handle| {
        try testing.expect(handle.phase != .flushing);
    }

    try testing.expectEqual(0, try (try reader.wait(&io)).read);
    try Trial.finish(&pool, &.{ a, b });
}

test "data file pool arms watchdog before inline completion during submission" {
    const InlineIO = struct {
        const Self = @This();
        fail_next: bool = false,

        fn read(self: *Self, op: ifc.ReadOp, c: *ifc.Completion, ud: ?*anyopaque, cb: ifc.Callback) !void {
            if (self.fail_next) {
                self.fail_next = false;
                return error.SubmissionQueueFull;
            }
            c.op = .{ .read = op };
            _ = cb(ud, c, .{ .read = @as(anyerror!usize, op.buf.len) });
        }

        fn write(_: *Self, _: ifc.WriteOp, _: *ifc.Completion, _: ?*anyopaque, _: ifc.Callback) !void {
            return error.UnexpectedWrite;
        }

        fn fsync(_: *Self, _: ifc.FsyncOp, _: *ifc.Completion, _: ?*anyopaque, _: ifc.Callback) !void {
            return error.UnexpectedFsync;
        }

        fn fallocate(_: *Self, _: ifc.FallocateOp, _: *ifc.Completion, _: ?*anyopaque, _: ifc.Callback) !void {
            return error.UnexpectedFallocate;
        }

        fn openat(_: *Self, _: anytype, _: *ifc.Completion, _: ?*anyopaque, _: ifc.Callback) !void {
            return error.UnexpectedOpen;
        }

        fn close(_: *Self, _: ifc.CloseOp, _: *ifc.Completion, _: ?*anyopaque, _: ifc.Callback) !void {
            return error.UnexpectedClose;
        }

        fn statx(_: *Self, _: anytype, _: *ifc.Completion, _: ?*anyopaque, _: ifc.Callback) !void {
            return error.UnexpectedStatx;
        }
    };
    const NoTimeout = struct {
        fn call(_: ?*anyopaque) void {}
    };
    var io: InlineIO = .{};
    var pool: Pool(InlineIO) = .{};
    var watchdog: disk_deadline.WatchdogOf(InlineIO) = .{ .timeout_ms = 1_000 };
    const clock = @import("clock.zig").Clock.simAtMs(0);
    var buf = [4]u8{ 1, 2, 3, 4 };
    var completion: ifc.Completion = .{};
    var watch: disk_deadline.Watch = .{};
    var trial: Trial = .{};
    try pool.submitWatched(
        &io,
        .{ .read = .{ .fd = 5, .offset = 0, .buf = &buf } },
        &completion,
        &trial,
        Trial.done,
        &watch,
        &watchdog,
        &trial,
        NoTimeout.call,
        &clock,
        .{},
    );
    try testing.expectEqual(@as(usize, 4), try trial.result.?.read);
    try testing.expectEqual(@as(usize, 0), watchdog.active_count);
    try testing.expect(watch.delivered);
    try testing.expect(!watch.target_pending);

    io.fail_next = true;
    var failed_completion: ifc.Completion = .{};
    var failed_watch: disk_deadline.Watch = .{};
    var failed_trial: Trial = .{};
    try testing.expectError(error.SubmissionQueueFull, pool.submitWatched(
        &io,
        .{ .read = .{ .fd = 5, .offset = 0, .buf = &buf } },
        &failed_completion,
        &failed_trial,
        Trial.done,
        &failed_watch,
        &watchdog,
        &failed_trial,
        NoTimeout.call,
        &clock,
        .{},
    ));
    try testing.expectEqual(@as(usize, 0), watchdog.active_count);
    try testing.expectEqual(@as(?i64, null), watchdog.nextDeadlineMs());
    try testing.expect(!failed_watch.target_pending);
    try testing.expect(failed_trial.result == null);
}

test "a hung eviction on one file does not starve healthy files in the pool" {
    const IgnoreDevice = struct {
        fn call(_: ?*anyopaque, _: StorageDevice, _: Key, _: ?u32) void {}
    };
    var io = try SimIO.init(testing.allocator, .{
        .hostility = .none,
        .faults = .{
            .fsync_latency_ns = 10 * std.time.ns_per_s,
            .uncancellable_disk = true,
        },
    });
    defer io.deinit();
    var pool = Pool(SimIO).init(testing.allocator, &io, 2);
    const a = try pool.add("/a", try Trial.make(&io, "/a"));
    const b = try pool.add("/b", try Trial.make(&io, "/b"));
    const c = try pool.add("/c", try Trial.make(&io, "/c"));

    var clock = @import("clock.zig").Clock.simAtMs(1_000);
    var watchdog: disk_deadline.WatchdogOf(SimIO) = .{ .timeout_ms = 1_000 };
    pool.watchdog = &watchdog;
    pool.clock = &clock;
    pool.device_timeout_context = null;
    pool.on_device_timeout = IgnoreDevice.call;

    var write_a: Trial = .{};
    try pool.submit(&io, .{ .write = .{ .fd = a, .offset = 0, .buf = "a" } }, &write_a.completion, &write_a, Trial.done);
    try testing.expectEqual(@as(usize, 1), try (try write_a.wait(&io)).write);
    var write_b: Trial = .{};
    try pool.submit(&io, .{ .write = .{ .fd = b, .offset = 0, .buf = "b" } }, &write_b.completion, &write_b, Trial.done);
    try testing.expectEqual(@as(usize, 1), try (try write_b.wait(&io)).write);

    var read_c: Trial = .{};
    var buf: [1]u8 = undefined;
    try pool.submit(&io, .{ .read = .{ .fd = c, .offset = 0, .buf = &buf } }, &read_c.completion, &read_c, Trial.done);
    try testing.expectEqual(@as(usize, 1), watchdog.active_count);
    try testing.expect(pool.entry(a).resident.?.phase == .flushing);

    watchdog.expire(&io, 2_000);
    try testing.expectEqual(@as(usize, 1), pool.timed_out_changes);
    try testing.expectEqual(@as(usize, 1), pool.changes);
    try testing.expectEqual(@as(usize, 1), watchdog.expired_pending);

    // New operations on healthy files complete at once while A stays hung.
    io.config.faults.fsync_latency_ns = 0;
    for (0..64) |_| {
        if (read_c.result != null) break;
        pool.pump();
        try io.tick(0);
    }
    try testing.expect(read_c.result != null);
    try testing.expectEqual(@as(usize, 0), try read_c.result.?.read);
    try testing.expectEqual(@as(usize, 1), watchdog.expired_pending);
    try testing.expect(pool.entry(a).resident.?.phase == .flushing);

    // Release the hung target and retire everything.
    try io.advance(10 * std.time.ns_per_s);
    try testing.expectEqual(@as(usize, 0), watchdog.expired_pending);
    try testing.expect(pool.needsSync(a));
    try Trial.finish(&pool, &.{ a, b, c });
}

test "data file callback can reuse its request and a failed pin gives it back" {
    const Followup = struct {
        pool: *Pool(SimIO),
        key: Key,
        fail: *testing.FailingAllocator,
        read: Trial = .{},
        buf: [1]u8 = undefined,
        err: ?anyerror = null,

        fn done(ud: ?*anyopaque, _: *ifc.Completion, result: ifc.Result) ifc.CallbackAction {
            const self: *@This() = @ptrCast(@alignCast(ud.?));
            _ = result.write catch |err| {
                self.err = err;
                return .disarm;
            };
            self.fail.fail_index = self.fail.alloc_index;
            self.pool.submit(self.pool.io, .{ .read = .{
                .fd = self.key,
                .offset = 0,
                .buf = &self.buf,
            } }, &self.read.completion, &self.read, Trial.done) catch |err| {
                self.err = err;
            };
            return .disarm;
        }
    };
    var io = try SimIO.init(testing.allocator, .{});
    defer io.deinit();
    var fail = testing.FailingAllocator.init(testing.allocator, .{});
    var pool = Pool(SimIO).init(fail.allocator(), &io, 1);
    const key = try pool.add("/a", try Trial.make(&io, "/a"));
    defer Trial.finish(&pool, &.{key}) catch unreachable;
    var next: Followup = .{ .pool = &pool, .key = key, .fail = &fail };
    var write: ifc.Completion = .{};
    try pool.submit(&io, .{ .write = .{ .fd = key, .offset = 0, .buf = "a" } }, &write, &next, Followup.done);
    const result = next.read.wait(&io) catch |err| return next.err orelse err;
    try testing.expectEqual(1, try result.read);
    try testing.expectEqual('a', next.buf[0]);

    pool.entry(key).failed = error.StaleFileHandle;
    for (0..2) |_| {
        try testing.expectError(error.StaleFileHandle, pool.submit(&io, .{ .fsync = .{ .fd = key } }, &write, null, Trial.done));
    }
}
