//! Piece reads and writes for torrents attached to the event loop. All of
//! them go through `DiskOpOf`, which finishes short transfers, retries
//! errors that may pass, and stops the one torrent whose disk is broken.

const std = @import("std");
const posix = @import("posix_compat");
const log = @import("logging").scoped(.disk_io);
const storage = @import("../storage/root.zig");
const LayoutSpan = @import("../torrent/layout.zig").Layout.Span;
const io_interface = @import("io_interface.zig");
const disk_deadline = @import("disk_deadline.zig");
const disk_scheduler = @import("disk_scheduler.zig");
const disk_failure = @import("disk_failure.zig");
const Failure = disk_failure.Failure;
const StorageDevice = disk_failure.StorageDevice;
const DiskSchedule = @import("data_files.zig").DiskSchedule;
const file_space = @import("file_space.zig");
const types = @import("types.zig");
const TorrentId = types.TorrentId;
const peer_policy = @import("peer_policy.zig");

/// One span keeps its completion until the last short I/O or retry finishes.
pub fn DiskOpOf(comptime EL: type) type {
    return struct {
        const Self = @This();

        pub const Pool = @import("completion_pool.zig").DiskPool(Self);
        pub const Data = union(enum) { read: []u8, write: []const u8 };

        completion: io_interface.Completion = .{},
        watch: disk_deadline.Watch = .{},
        el: *EL,
        torrent_id: TorrentId,
        piece_index: u32,
        file_index: u32,
        /// Storage topology snapshotted at creation while the session was alive.
        device: ?StorageDevice = null,
        fd: posix.fd_t,
        /// See `WriteOp`.
        may_lack_space: bool = false,
        /// `offset` and `data` advance as the span is transferred.
        offset: u64,
        data: Data,
        /// The `PendingWrite.write_id` or `PendingPieceRead.read_id` that
        /// owns the buffer.
        owner_id: u32,
        /// Called once, after returning the op to its pool.
        on_done: *const fn (el: *EL, owner_id: u32, ok: bool) void,
        retries: u8 = 0,
        timeout_reported: bool = false,
        sched_lane: disk_scheduler.Lane = .fast_read,

        pub fn submit(self: *Self) void {
            if (comptime @hasField(@TypeOf(self.el.*), "disk_watchdog")) {
                if (@hasDecl(@TypeOf(self.el.*), "wireDiskWatchdog")) self.el.wireDiskWatchdog();
                // A failed submission can leave the completion marked in flight.
                self.completion = .{};
                const watchdog = &self.el.disk_watchdog;
                const clock = &self.el.clock;
                const result = switch (self.data) {
                    .read => |buf| self.el.data_files.submitWatched(
                        &self.el.io,
                        .{ .read = .{ .fd = self.fd, .buf = buf, .offset = self.offset } },
                        &self.completion,
                        self,
                        onCompletion,
                        &self.watch,
                        watchdog,
                        self,
                        onTimeout,
                        clock,
                        .{
                            .device = self.device,
                            .lane = self.sched_lane,
                            .torrent_id = self.torrent_id,
                            .file_index = self.file_index,
                            .track_file = self.sched_lane == .fast_read or self.sched_lane == .slow_read,
                        },
                    ),
                    .write => |buf| self.el.data_files.submitWatched(
                        &self.el.io,
                        .{ .write = .{ .fd = self.fd, .buf = buf, .offset = self.offset, .may_lack_space = self.may_lack_space } },
                        &self.completion,
                        self,
                        onCompletion,
                        &self.watch,
                        watchdog,
                        self,
                        onTimeout,
                        clock,
                        .{ .device = self.device, .lane = self.sched_lane },
                    ),
                };
                result catch |err| self.onError(err);
                return;
            }
            self.completion = .{};
            const result = switch (self.data) {
                .read => |buf| self.el.data_files.submit(
                    &self.el.io,
                    .{ .read = .{ .fd = self.fd, .buf = buf, .offset = self.offset } },
                    &self.completion,
                    self,
                    onCompletion,
                ),
                .write => |buf| self.el.data_files.submit(
                    &self.el.io,
                    .{ .write = .{ .fd = self.fd, .buf = buf, .offset = self.offset, .may_lack_space = self.may_lack_space } },
                    &self.completion,
                    self,
                    onCompletion,
                ),
            };
            result catch |err| self.onError(err);
        }

        fn failTimeout(self: *Self) void {
            if (self.timeout_reported) return;
            self.timeout_reported = true;
            const failure: Failure = .{
                .operation = switch (self.data) {
                    .read => .read,
                    .write => .write,
                },
                .err = error.DiskIoTimeout,
                .file_index = self.file_index,
                .piece_index = self.piece_index,
                .retries = self.retries,
            };
            if (self.el.getTorrentContext(self.torrent_id) != null) {
                failTorrent(self.el, self.torrent_id, failure);
            } else if (self.device) |device| {
                failDeviceFrom(self.el, device, failure, null, @as(u64, self.torrent_id));
            }
        }

        fn onTimeout(userdata: ?*anyopaque) void {
            const self: *Self = @ptrCast(@alignCast(userdata.?));
            self.failTimeout();
        }

        fn onCompletion(
            userdata: ?*anyopaque,
            _: *io_interface.Completion,
            result: io_interface.Result,
        ) io_interface.CallbackAction {
            const self: *Self = @ptrCast(@alignCast(userdata.?));
            switch (result) {
                .timeout => if (self.mayRetry()) self.submit() else self.finish(false),
                .read, .write => |r| if (r) |n| {
                    if (self.isWanted()) self.onTransferred(n) else self.finish(false);
                } else |err| {
                    if (err == error.DiskIoTimeout) {
                        self.failTimeout();
                        self.finish(false);
                    } else {
                        self.onError(err);
                    }
                },
                else => unreachable,
            }
            return .disarm;
        }

        fn onTransferred(self: *Self, n: usize) void {
            if (n == 0) return self.onError(switch (self.data) {
                .read => error.UnexpectedEndOfFile,
                .write => error.InputOutput,
            });
            self.offset += n;
            const remaining = switch (self.data) {
                inline else => |*buf| blk: {
                    buf.* = buf.*[n..];
                    break :blk buf.len;
                },
            };
            if (remaining == 0) return self.finish(true);
            // Unlike a retry, this goes on while the daemon shuts down.
            if (self.isWanted()) self.submit() else self.finish(false);
        }

        /// False once the torrent was removed or has failed.
        fn isWanted(self: *Self) bool {
            const tc = self.el.getTorrentContext(self.torrent_id) orelse return false;
            return tc.disk.failure == null;
        }

        fn mayRetry(self: *Self) bool {
            return self.isWanted() and !self.el.draining;
        }

        fn onError(self: *Self, err: anyerror) void {
            if (!self.mayRetry()) return self.finish(false);
            if (disk_failure.classify(err) == .busy) {
                log.warn("giving up on piece I/O", .{
                    .torrent_id = self.torrent_id,
                    .operation = self.data,
                    .piece = self.piece_index,
                    .reason = err,
                });
                return self.finish(false);
            }

            if (disk_failure.retryDelayNs(err, self.retries)) |delay_ns| {
                const tc = self.el.getTorrentContext(self.torrent_id).?;
                if (self.retries == 0) {
                    if (tc.disk.retrying == 0) log.warn("piece I/O failed, retrying", .{
                        .torrent_id = self.torrent_id,
                        .operation = self.data,
                        .piece = self.piece_index,
                        .reason = err,
                    });
                    tc.disk.retrying += 1;
                }
                self.retries += 1;
                self.completion = .{};
                self.el.io.timeout(.{ .ns = delay_ns }, &self.completion, self, onCompletion) catch |timer_err| {
                    log.warn("cannot schedule disk retry", .{ .torrent_id = self.torrent_id, .reason = timer_err });
                    self.finish(false);
                };
                return;
            }

            if (err == error.UnexpectedEndOfFile and self.data == .read) {
                const tc = self.el.getTorrentContext(self.torrent_id).?;
                if (tc.unchecked) |unchecked| if (unchecked.pieces.has(self.piece_index)) {
                    unchecked.markWrong(self.piece_index);
                    return self.finish(false);
                };
            }

            failTorrent(self.el, self.torrent_id, .{
                .operation = switch (self.data) {
                    .read => .read,
                    .write => .write,
                },
                .err = err,
                .file_index = self.file_index,
                .piece_index = self.piece_index,
                .retries = self.retries,
            });
            self.finish(false);
        }

        fn finish(self: *Self, ok: bool) void {
            const el = self.el;
            const owner_id = self.owner_id;
            const on_done = self.on_done;
            if (self.retries > 0) {
                if (el.getTorrentContext(self.torrent_id)) |tc| tc.disk.retrying -= 1;
            }
            // The owner may synchronously start another span in this slot.
            el.disk_ops.release(el.allocator, self);
            on_done(el, owner_id, ok);
        }
    };
}

/// Origin keys for timeout confirmation on multi-device pools. Torrent ids
/// occupy the low 32 bits, so these high tags never collide with a torrent.
const anonymous_timeout_source: u64 = 1 << 61;
const eviction_timeout_source: u64 = 1 << 62;
const recheck_timeout_source: u64 = 1 << 63;

/// A timeout from a recheck (its `AsyncRecheck.id` is unique on the loop).
pub fn recheckTimeoutSourceKey(id: u32) u64 {
    return recheck_timeout_source | @as(u64, id);
}

/// A timeout from a data-file eviction that no live torrent owns any more.
pub fn evictionTimeoutSourceKey(key: posix.fd_t) u64 {
    return eviction_timeout_source | (@as(u64, @bitCast(@as(i64, key))) & (eviction_timeout_source - 1));
}

/// Record the error that stops `torrent_id`. Safe from any event-loop
/// callback: it only sets a flag. The torrent takes on no more disk work,
/// and the owning session disconnects its peers on the next main-loop pass
/// (`TorrentSession.checkDiskFailure`).
pub fn failTorrent(el: anytype, torrent_id: TorrentId, failure: Failure) void {
    const tc = el.getTorrentContext(torrent_id) orelse return;
    if (tc.disk.failure != null) return;
    const device = deviceForFile(el, tc, failure.file_index);
    markFailed(el, torrent_id, failure);
    if (disk_failure.isDeviceWide(failure.err)) {
        if (device) |d| failDeviceFrom(el, d, failure, torrent_id, @as(u64, torrent_id));
    }
}

/// Set the first failure of `torrent_id`, without device propagation.
pub fn markFailed(el: anytype, torrent_id: TorrentId, failure: Failure) void {
    const tc = el.getTorrentContext(torrent_id) orelse return;
    if (tc.disk.failure != null) return;
    tc.disk.failure = failure;
    if (@hasDecl(@TypeOf(el.*), "invalidateSeedCacheForTorrent")) {
        el.invalidateSeedCacheForTorrent(torrent_id);
    }
    if (@hasDecl(@TypeOf(el.*), "noteSessionAttention")) el.noteSessionAttention(torrent_id);
}

/// Storage topology of file `file_index` of `tc`, from the pool for pooled
/// descriptors or from the startup snapshot otherwise. Null if unknown or
/// out of bounds; never guessed from another file.
pub fn deviceForFile(el: anytype, tc: *const types.TorrentContext, file_index: ?u32) ?StorageDevice {
    const index = file_index orelse return null;
    if (index >= tc.shared_fds.len) return null;
    return deviceAtIndex(el, tc, index);
}

/// Whether every scheduler domain touched by a new download piece accepts it
/// under write pressure. BEP 52 v2 pieces resolve their owning file through
/// `v2FileOf` (never `firstFile`, which is v1-only); v1/hybrid pieces walk
/// every intersecting file and sum bytes per resolved domain.
pub fn canAcceptDownloadPiece(
    el: anytype,
    tc: *const types.TorrentContext,
    piece_index: u32,
    piece_size: usize,
) bool {
    if (comptime @hasField(@TypeOf(el.*), "disk_scheduler") and
        @hasField(@TypeOf(el.*), "clock") and
        @hasField(@TypeOf(el.*), "download_budget") and
        @hasField(@TypeOf(tc.*), "session") and
        @hasField(@TypeOf(tc.*), "shared_fds") and
        @hasField(@TypeOf(tc.*), "shared_file_devices"))
    {
        const sess = tc.session orelse return true;
        const layout = &sess.layout;
        if (comptime @hasField(@TypeOf(layout.*), "version") and
            @hasField(@TypeOf(layout.*), "files") and
            @hasField(@TypeOf(layout.*), "piece_length") and
            @hasDecl(@TypeOf(layout.*), "firstFile") and
            @hasDecl(@TypeOf(layout.*), "v2FileOf"))
        {
            const now_ms = schedulerNowMs(el);
            const limit = el.download_budget.limit;
            var bytes_by_domain: [disk_scheduler.domain_slots]usize = @splat(0);
            if (layout.version == .v2) {
                const file_index = layout.v2FileOf(piece_index) catch return true;
                const id = el.disk_scheduler.resolve(deviceForFile(el, tc, @intCast(file_index)), now_ms);
                if (id != 0 and id < disk_scheduler.domain_slots) bytes_by_domain[id] +|= piece_size;
            } else {
                const piece_start = @as(u64, piece_index) * layout.piece_length;
                const piece_end = piece_start + @as(u64, @intCast(piece_size));
                var idx = layout.firstFile(piece_index);
                while (idx < layout.files.len) : (idx += 1) {
                    const file = layout.files[idx];
                    if (file.torrent_offset >= piece_end) break;
                    if (file.length == 0) continue;
                    if (comptime @hasField(@TypeOf(file), "is_padding")) {
                        if (file.is_padding) continue;
                    }
                    const lo = @max(piece_start, file.torrent_offset);
                    const hi = @min(piece_end, file.torrent_offset + file.length);
                    if (lo >= hi) continue;
                    const bytes: usize = @intCast(hi - lo);
                    const id = el.disk_scheduler.resolve(deviceForFile(el, tc, @intCast(idx)), now_ms);
                    if (id != 0 and id < disk_scheduler.domain_slots) bytes_by_domain[id] +|= bytes;
                }
            }
            for (1..disk_scheduler.domain_slots) |i| {
                if (bytes_by_domain[i] == 0) continue;
                if (!el.disk_scheduler.canAcceptDownload(@intCast(i), bytes_by_domain[i], limit)) return false;
            }
        }
    }
    return true;
}

fn deviceAtIndex(el: anytype, tc: *const types.TorrentContext, index: usize) ?StorageDevice {
    if (index < tc.shared_file_devices.len) return tc.shared_file_devices[index];
    const fd = tc.shared_fds[index];
    if (fd < -1) {
        if (@hasField(@TypeOf(el.*), "data_files")) {
            if (@hasDecl(@TypeOf(el.data_files), "storageDeviceOf")) {
                if (el.data_files.storageDeviceOf(fd)) |device| return device;
            }
            if (@hasDecl(@TypeOf(el.data_files), "deviceOf")) {
                if (el.data_files.deviceOf(fd)) |device| return StorageDevice.single(device);
            }
        }
    }
    return null;
}

/// First local file index of `tc` affected by `err` on `device`, or null when
/// none is.
fn firstFileOnDevice(el: anytype, tc: *const types.TorrentContext, device: StorageDevice, err: anyerror) ?u32 {
    for (tc.shared_fds, 0..) |_, index| {
        if (deviceAtIndex(el, tc, index)) |d| {
            if (disk_failure.matchesDevice(err, device, d)) return std.math.cast(u32, index) orelse return null;
        }
    }
    return null;
}

/// A torrent that only reads its files right now: a completed pure seed or
/// an upload-only partial seed with no writes or durability records pending.
fn isPureReadOnlySeed(el: anytype, tc: *const types.TorrentContext) bool {
    const complete = tc.upload_only or (if (tc.piece_tracker) |pt| pt.isComplete() else false);
    if (!complete) return false;
    if (tc.dirty_writes_since_sync > 0) return false;
    if (tc.pending_resume_durability.items.len > 0) return false;
    if (@hasDecl(@TypeOf(el.*), "isWriting")) return !el.isWriting(tc.id);
    if (@hasField(@TypeOf(el.*), "pending_writes")) {
        var it = el.pending_writes.valueIterator();
        while (it.next()) |write| if (write.torrent_id == tc.id) return false;
    }
    return true;
}

/// Stop every other torrent and recheck whose files lie on `device`. Used
/// for device-wide errors, and directly by callers that know the device
/// without an attached torrent context. Never propagates transitively through
/// another device of a multi-device sibling.
pub fn failDevice(el: anytype, device: StorageDevice, failure: Failure, origin_tid: ?TorrentId) void {
    const key: u64 = if (origin_tid) |tid| @as(u64, tid) else anonymous_timeout_source;
    failDeviceFrom(el, device, failure, origin_tid, key);
}

/// Like `failDevice`, with an explicit origin key for the multi-device-pool
/// timeout confirmation table.
pub fn failDeviceFrom(
    el: anytype,
    device: StorageDevice,
    failure: Failure,
    origin_tid: ?TorrentId,
    origin_key: u64,
) void {
    if (!disk_failure.isDeviceWide(failure.err)) return;

    if (failure.err == error.DiskIoTimeout and device.multi_device_pool) {
        if (comptime @hasField(@TypeOf(el.*), "timeout_confirmations")) {
            if (comptime @hasField(@TypeOf(el.*), "timeout_confirmation_next")) {
                const now_ms = if (comptime @hasField(@TypeOf(el.*), "clock")) el.clock.monotonicMs() else 0;
                if (!disk_failure.confirmMultiDeviceTimeout(
                    &el.timeout_confirmations,
                    &el.timeout_confirmation_next,
                    device.backing,
                    origin_key,
                    now_ms,
                )) return;
            }
        }
    }

    const affects_readers = disk_failure.affectsReaders(failure.err);
    if (@hasField(@TypeOf(el.*), "active_torrent_ids")) {
        for (el.active_torrent_ids.items) |tid| {
            if (origin_tid) |origin| if (tid == origin) continue;
            const tc = el.getTorrentContext(tid) orelse continue;
            if (tc.disk.failure != null) continue;
            const matching = firstFileOnDevice(el, tc, device, failure.err) orelse continue;
            if (!affects_readers and isPureReadOnlySeed(el, tc)) continue;
            var sibling = failure;
            // `enterDiskError` indexes the sibling's own manifest, and its
            // piece, if any, is not the origin's.
            sibling.piece_index = null;
            sibling.file_index = matching;
            markFailed(el, tid, sibling);
        }
    }

    if (@hasField(@TypeOf(el.*), "rechecks")) {
        if (affects_readers) {
            // Mark every match first: completing one invokes `on_complete`, which
            // may cancel or destroy rechecks and mutate this list.
            for (el.rechecks.items) |rc| {
                _ = rc.failDevice(device, failure);
            }
            while (true) {
                var progressed = false;
                for (el.rechecks.items) |rc| {
                    if (rc.failure == null or rc.done) continue;
                    if (rc.completeFailed()) {
                        progressed = true;
                        break; // restart after any synchronous list mutation
                    }
                }
                if (!progressed) break;
            }
        }
    }
}

/// Monotonic milliseconds for scheduler bookkeeping on loops that have a
/// clock; fake test loops without one use 0.
pub fn schedulerNowMs(el: anytype) i64 {
    if (comptime @hasField(@TypeOf(el.*), "clock")) {
        if (comptime @hasDecl(@TypeOf(el.clock), "monotonicMs")) return el.clock.monotonicMs();
    }
    return 0;
}

/// Add one span per piece file on its resolved scheduler domain. Allocation
/// only happens if a single piece touches more than four distinct domains.
pub fn addSpanCharges(
    el: anytype,
    tc: *const types.TorrentContext,
    spans: []const LayoutSpan,
    now_ms: i64,
    set: *disk_scheduler.ChargeSet,
) !void {
    if (comptime !@hasField(@TypeOf(el.*), "disk_scheduler")) return;
    for (spans) |span| {
        const id = el.disk_scheduler.resolve(deviceForFile(el, tc, span.file_index), now_ms);
        if (id == 0) continue;
        try set.add(el.allocator, .{
            .domain = id,
            .generation = el.disk_scheduler.domains[id].generation,
            .spans = 1,
            .bytes = span.length,
        });
    }
}

pub fn releaseChargeSet(el: anytype, set: *disk_scheduler.ChargeSet, lane: disk_scheduler.Lane) void {
    if (comptime !@hasField(@TypeOf(el.*), "disk_scheduler")) {
        set.* = .{};
        return;
    }
    set.releaseAll(&el.disk_scheduler, lane, el.allocator);
}

/// Write a verified piece to disk, then mark it complete or, if that fails,
/// release it. Takes ownership of `buf`, which must come from `el.allocator`.
pub fn startPieceWrite(
    el: anytype,
    torrent_id: TorrentId,
    piece_index: u32,
    slot: u16,
    buf: []u8,
) void {
    const EL = @TypeOf(el.*);
    const tc = el.getTorrentContext(torrent_id) orelse return el.allocator.free(buf);
    const sess = tc.session orelse return el.allocator.free(buf);

    // A recheck may forget that a piece has arrived. The first write counts.
    const key = EL.PendingWriteKey{ .piece_index = piece_index, .torrent_id = torrent_id };
    if (el.getPendingWrite(key) != null) return el.allocator.free(buf);

    if (tc.disk.failure != null) return abandonPiece(el, torrent_id, piece_index, buf);

    var span_scratch: [8]LayoutSpan = undefined;
    const plan = storage.verify.planPieceSpansWithScratch(el.allocator, sess, piece_index, &span_scratch) catch
        return abandonPiece(el, torrent_id, piece_index, buf);
    defer plan.deinit(el.allocator);

    // Every file is open, also a skipped one, because it may share a piece
    // with a wanted one. A piece that cannot be stored in full must not count
    // as ours, and would only be downloaded over and over.
    for (plan.spans) |span| {
        if (tc.shared_fds[span.file_index] != -1) continue;
        failTorrent(el, torrent_id, .{
            .operation = .write,
            .err = error.FileNotOpen,
            .file_index = span.file_index,
            .piece_index = piece_index,
        });
        return abandonPiece(el, torrent_id, piece_index, buf);
    }

    const now_ms = schedulerNowMs(el);
    var charges: disk_scheduler.ChargeSet = .{};
    addSpanCharges(el, tc, plan.spans, now_ms, &charges) catch {
        charges.discard(el.allocator);
        return abandonPiece(el, torrent_id, piece_index, buf);
    };
    if (comptime @hasField(@TypeOf(el.*), "disk_scheduler")) {
        charges.admitAll(&el.disk_scheduler, .write, now_ms);
    }

    // The extra span held here keeps the entry alive until every span has
    // been submitted, even if some fail at once.
    const write_id = el.createPendingWrite(key, .{
        .write_id = 0,
        .piece_index = piece_index,
        .torrent_id = torrent_id,
        .slot = slot,
        .buf = buf,
        .spans_remaining = 1,
        .sched_charges = charges,
    }) catch {
        releaseChargeSet(el, &charges, .write);
        return abandonPiece(el, torrent_id, piece_index, buf);
    };
    charges = .{};

    var ok = true;
    for (plan.spans) |span| {
        const op = el.disk_ops.acquire(el.allocator) catch {
            log.warn("out of memory writing piece", .{ .torrent_id = torrent_id, .piece = piece_index });
            ok = false;
            break;
        };
        op.* = .{
            .el = el,
            .torrent_id = torrent_id,
            .piece_index = piece_index,
            .file_index = span.file_index,
            .device = deviceForFile(el, tc, span.file_index),
            .fd = tc.shared_fds[span.file_index],
            .may_lack_space = file_space.mayLackSpace(tc.file_space, span.file_index),
            .offset = span.file_offset,
            .data = .{ .write = buf[span.piece_offset..][0..span.length] },
            .owner_id = write_id,
            .on_done = WriteSpanDone(EL).call,
            .sched_lane = .write,
        };
        el.getPendingWriteById(write_id).?.spans_remaining += 1;
        op.submit();
    }
    finishWriteSpan(el, write_id, ok);
}

fn abandonPiece(el: anytype, torrent_id: TorrentId, piece_index: u32, buf: []u8) void {
    peer_policy.releaseArrived(el, torrent_id, piece_index);
    el.allocator.free(buf);
}

fn WriteSpanDone(comptime EL: type) type {
    return struct {
        fn call(el: *EL, write_id: u32, ok: bool) void {
            finishWriteSpan(el, write_id, ok);
        }
    };
}

fn finishWriteSpan(el: anytype, write_id: u32, ok: bool) void {
    const pending = el.getPendingWriteById(write_id) orelse return;
    // Other spans may still read from the buffer, so a failure is only
    // acted on when the last one is done.
    if (!ok) pending.write_failed = true;
    pending.spans_remaining -= 1;
    if (pending.spans_remaining > 0) return;

    var done = el.removePendingWriteById(write_id).?;
    releaseChargeSet(el, &done.sched_charges, .write);
    // The final span has completed. Nothing below reads the payload.
    const tc = el.getTorrentContext(done.torrent_id) orelse return el.allocator.free(done.buf);
    const failed = done.write_failed or tc.disk.failure != null;
    if (failed or peer_policy.isWebSeedSentinelSlot(done.slot))
        el.allocator.free(done.buf)
    else
        el.download_pool.releasePayload(el.allocator, done.buf);

    if (failed) return peer_policy.releaseArrived(el, done.torrent_id, done.piece_index);

    // Drop any cached copy of this specific piece and mark any in-flight seed
    // read of this specific piece stale without disturbing other pieces.
    if (@hasDecl(@TypeOf(el.*), "invalidateSeedCacheForPiece")) {
        el.invalidateSeedCacheForPiece(done.torrent_id, done.piece_index);
    }

    const pt = tc.piece_tracker orelse return;
    const sess = tc.session orelse return;
    if (done.piece_index >= sess.pieceCount()) return;
    const piece_length = sess.layout.pieceSize(done.piece_index) catch 0;
    // A recheck may have found the piece in the meantime.
    if (!pt.completePiece(done.piece_index, piece_length)) return;

    // The page cache holds the piece until the next `submitTorrentSync`;
    // only then may the resume DB say that we have it.
    el.markPieceAwaitingDurability(done.torrent_id, done.piece_index) catch |err| log.warn("durability tracking failed", .{ .piece = done.piece_index, .torrent_id = done.torrent_id, .reason = err });
    peer_policy.onPieceVerifiedAndPersisted(el, done.torrent_id, done.piece_index);
}

test "a span is available for reuse inside its final callback" {
    const Loop = struct {
        const Self = @This();
        allocator: std.mem.Allocator,
        disk_ops: DiskOpOf(Self).Pool = .{},
        recycled: ?*DiskOpOf(Self) = null,
        result: ?u32 = null,

        fn getTorrentContext(_: *Self, _: TorrentId) ?*types.TorrentContext {
            return null;
        }

        fn done(self: *Self, id: u32, ok: bool) void {
            if (ok) return;
            self.result = id;
            self.recycled = self.disk_ops.acquire(self.allocator) catch null;
        }
    };
    var fail = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 1 });
    var loop: Loop = .{ .allocator = fail.allocator() };
    defer loop.disk_ops.deinit(loop.allocator);
    const op = try loop.disk_ops.acquire(loop.allocator);
    op.* = .{
        .el = &loop,
        .torrent_id = 1,
        .piece_index = 2,
        .file_index = 3,
        .fd = 4,
        .offset = 5,
        .data = .{ .write = "bytes" },
        .owner_id = 6,
        .on_done = Loop.done,
        .retries = 1,
    };
    op.finish(false);
    defer if (loop.recycled) |item| loop.disk_ops.release(loop.allocator, item);
    try std.testing.expectEqual(6, loop.result.?);
    try std.testing.expectEqual(op, loop.recycled);
}
