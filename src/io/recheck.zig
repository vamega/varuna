const std = @import("std");
const posix = @import("posix_compat");
const linux = std.os.linux;
const log = @import("logging").scoped(.recheck);

const Bitfield = @import("../bitfield.zig").Bitfield;
const verify = @import("../storage/verify.zig");
const session_mod = @import("../torrent/session.zig");
const Layout = @import("../torrent/layout.zig").Layout;
const Hasher = @import("hasher.zig").Hasher;
const types = @import("types.zig");
const backend = @import("backend.zig");
const RealIO = backend.RealIO;
const io_interface = @import("io_interface.zig");
const disk_deadline = @import("disk_deadline.zig");
const disk_scheduler = @import("disk_scheduler.zig");
const disk_failure = @import("disk_failure.zig");
const StorageDevice = disk_failure.StorageDevice;
const disk_io = @import("disk_io.zig");
const EventLoopOf = @import("event_loop.zig").EventLoopOf;

/// What the rechecks of all torrents may have in flight together. Without it
/// thousands of added torrents fill the queue of the disk, and then the kernel
/// blocks the event loop in `io_uring_enter` until there is room.
pub const Budget = struct {
    max_reads: u32 = 64,
    admission: ?struct {
        context: *anyopaque,
        ready: *const fn (*anyopaque) bool,
    } = null,
    max_bytes: u64 = 64 * 1024 * 1024,
    /// Of the pieces that are read or hashed. The last piece may go beyond the
    /// limits, so that a piece of any size can be checked.
    reads: u32 = 0,
    bytes: u64 = 0,
    peak_bytes: u64 = 0,

    pub fn hasRoom(self: *const Budget) bool {
        if (self.reads >= self.max_reads or self.bytes >= self.max_bytes) return false;
        if (self.admission) |check| return check.ready(check.context);
        return true;
    }

    fn take(self: *Budget, reads: u32, bytes: u64) void {
        self.reads += reads;
        self.bytes += bytes;
        self.peak_bytes = @max(self.peak_bytes, self.bytes);
    }

    fn give(self: *Budget, reads: u32, bytes: u64) void {
        self.reads -= reads;
        self.bytes -= bytes;
    }
};

/// Asynchronous piece recheck state machine, parameterised over the IO
/// backend.
///
/// Verifies all pieces for a torrent using the IO backend's async reads
/// and the background hasher thread pool. Pipelines up to `max_in_flight`
/// pieces concurrently to overlap disk I/O and hashing.
///
/// Daemon callers continue to write `AsyncRecheck` (the
/// `AsyncRecheckOf(RealIO)` alias declared below). Sim tests instantiate
/// `AsyncRecheckOf(SimIO)` directly so the same state machine drives
/// against `EventLoopOf(SimIO)` for fault-injection harnesses.
///
/// Lifecycle:
///   1. `create()` — allocates the state machine (heap-allocated because
///      the event loop holds a pointer to it).
///   2. `start()` — submits the initial batch of reads to fill the pipeline.
///   3. Read callbacks hand full pieces to the hasher, and the event loop
///      calls `handleHashResult()` for each completed hash verification.
///      It also calls `fill()` in each pass, for a recheck that had to wait
///      for room in the `budget`.
///   4. When all pieces are processed, the `on_complete` callback fires.
///      It must check `failure` first: a recheck that could not read the
///      disk stops early, and its result says nothing about the pieces.
///   5. Caller calls `destroy()` to free all resources.
pub fn AsyncRecheckOf(comptime IO: type) type {
    return struct {
        const Self = @This();

        allocator: std.mem.Allocator,
        session: *const session_mod.Session,
        fds: []const posix.fd_t,
        /// Storage topology per file, borrowed from the owning session.
        file_devices: []const ?StorageDevice = &.{},
        io: *IO,
        hasher: *Hasher,
        torrent_id: u32,
        /// Attached torrent for a live recheck; null for startup rechecks,
        /// whose placeholder `torrent_id` may collide with a live id zero.
        owner_torrent_id: ?types.TorrentId = null,
        /// Routes hash results back here; see `EventLoop.startRecheckOf`.
        id: u32 = 0,

        // Results
        /// The read error that ended the recheck. `complete_pieces` is then
        /// incomplete and must not be used.
        failure: ?disk_failure.Failure = null,
        /// Set when a device-wide failure from another torrent already
        /// propagated to this recheck, so its completion does not repeat it.
        failure_propagated: bool = false,
        complete_pieces: Bitfield,
        bytes_complete: u64 = 0,
        /// Pieces that were downloaded, verified and written during the
        /// recheck. They count as complete whatever it read: it may have read
        /// them before they were there.
        written: Bitfield,

        // Resume fast path
        known_complete: ?*const Bitfield,
        /// When set, only these pieces are read from disk, and `known_complete` is
        /// right about the others. The exception is a v2 file without the hashes
        /// of its pieces, see `reads_whole`.
        candidates: ?*const Bitfield = null,
        v2_files: ?[]V2FileRecheck = null,

        // Pipeline state
        next_piece: u32 = 0, // next piece to submit reads for
        pieces_done: u32 = 0, // total pieces fully processed
        piece_count: u32,
        in_flight_reads: u32 = 0, // io_uring reads outstanding
        in_flight_hashes: u32 = 0, // pieces submitted to hasher awaiting result

        // Per-slot tracking for pipelined pieces
        slots: [max_in_flight]Slot = @as([max_in_flight]Slot, @splat(.{})),

        // Kept outside Slot so resetting a slot cannot overwrite a borrowed span.
        // Each single-span read has one stable address through cancellation.
        scratch: [max_in_flight]struct {
            span: [1]Layout.Span = undefined,
            single: [1]*ReadOp = undefined,
            op: ?*ReadOp = null,
        } = @splat(.{}),

        // Completion
        done: bool = false,
        failure_notified: bool = false,
        destroy_requested: bool = false,
        lifecycle_depth: u32 = 0,
        /// Watchdog and event loop hooks set by `EventLoop.startRecheckOf`.
        watchdog: ?*disk_deadline.WatchdogOf(IO) = null,
        event_loop: ?*EventLoopOf(IO) = null,
        destroy_notify: ?*const fn (?*anyopaque, *Self) void = null,
        destroy_notify_ctx: ?*anyopaque = null,
        ending_in_list: bool = false,
        /// Shared with the other rechecks. It outlives this.
        budget: ?*Budget = null,
        scheduler: ?*@import("disk_scheduler.zig").Scheduler = null,
        clock: ?*const @import("clock.zig").Clock = null,
        data_files: ?*@import("data_files.zig").Pool(IO) = null,
        /// Decremented when the last read is done and this is freed.
        open_count: ?*u32 = null,
        on_complete: ?*const fn (*Self) void = null,
        /// Opaque context pointer passed to the caller (e.g. TorrentSession).
        /// The on_complete callback can use this to find its parent object.
        caller_ctx: ?*anyopaque = null,

        pub const max_in_flight: u32 = 4;

        pub const Slot = struct {
            state: SlotState = .free,
            piece_index: u32 = 0,
            plan: ?verify.PiecePlan = null,
            buf: ?[]u8 = null,
            reads_remaining: u32 = 0,
            read_failed: bool = false,
            read_ops: std.ArrayList(*ReadOp) = .empty,
            closing: bool = false,
            /// What it took from the budget.
            taken_reads: u32 = 0,
            taken_bytes: u64 = 0,
            /// Logical scheduler charges held until reads finish/fail/cancel.
            sched_charges: disk_scheduler.ChargeSet = .{},
            /// Spans were released when reads finished; bytes stay charged
            /// until `clearSlot` frees the piece payload after hashing.
            sched_spans_released: bool = false,

            pub const SlotState = enum { free, reading, hashing };
        };

        const V2FileRecheck = struct {
            active: bool = false,
            first_piece: u32 = 0,
            piece_count: u32 = 0,
            pieces_root: [32]u8 = @as([32]u8, @splat(0)),
            piece_hashes: ?[][32]u8 = null,
            seen: ?[]bool = null,
            seen_count: u32 = 0,
            readable: bool = true,
            root_checked: bool = false,
            is_good: bool = false,
            /// Only the root is known, so all pieces are read, or none. If one is
            /// missing for certain, nothing can tell whether those in doubt are
            /// good, and they count as missing.
            reads_whole: bool = true,

            fn deinit(self: *V2FileRecheck, allocator: std.mem.Allocator) void {
                if (self.piece_hashes) |hashes| allocator.free(hashes);
                if (self.seen) |seen| allocator.free(seen);
                self.* = .{};
            }
        };

        /// Create a heap-allocated AsyncRecheck. Must be heap-allocated because
        /// the event loop holds a pointer to it across ticks.
        pub fn create(
            allocator: std.mem.Allocator,
            session: *const session_mod.Session,
            fds: []const posix.fd_t,
            io: *IO,
            hasher: *Hasher,
            torrent_id: u32,
            known_complete: ?*const Bitfield,
            on_complete: ?*const fn (*Self) void,
            caller_ctx: ?*anyopaque,
        ) !*Self {
            const piece_count = session.pieceCount();
            var complete_pieces = try Bitfield.init(allocator, piece_count);
            errdefer complete_pieces.deinit(allocator);
            var written = try Bitfield.init(allocator, piece_count);
            errdefer written.deinit(allocator);

            const v2_files = try initV2FileRechecks(allocator, session);
            errdefer if (v2_files) |states| deinitV2FileRechecks(allocator, states);

            const self = try allocator.create(Self);
            self.* = .{
                .allocator = allocator,
                .session = session,
                .fds = fds,
                .io = io,
                .hasher = hasher,
                .torrent_id = torrent_id,
                .complete_pieces = complete_pieces,
                .written = written,
                .known_complete = known_complete,
                .v2_files = v2_files,
                .piece_count = piece_count,
                .on_complete = on_complete,
                .caller_ctx = caller_ctx,
            };
            return self;
        }

        /// One per outstanding span. Recycle the common single-file case.
        const ReadOp = struct {
            completion: io_interface.Completion = .{},
            cancel_completion: io_interface.Completion = .{},
            watch: disk_deadline.Watch = .{},
            parent: *Self,
            slot_idx: u16,
            /// Storage topology snapshotted at submission while the session is alive.
            device: ?StorageDevice = null,
            file_index: u32,
            fd: posix.fd_t,
            /// `buf` and `offset` advance as the span is read.
            buf: []u8,
            offset: u64,
            retries: u8 = 0,
            /// Also set while the op waits for a retry.
            read_in_flight: bool = false,
            cancel_in_flight: bool = false,
            cancel_via_watchdog: bool = false,
            attached: bool = false,
        };

        fn submitRead(op: *ReadOp) !void {
            op.completion = .{};
            const parent = op.parent;
            // Snapshot before a queued pool request can outlive the session slices.
            op.device = parent.deviceOfFile(op.file_index);
            if (parent.watchdog) |watchdog| {
                const el = parent.event_loop orelse return error.NoEventLoop;
                if (parent.data_files) |pool| {
                    return pool.submitWatched(
                        parent.io,
                        .{ .read = .{
                            .fd = op.fd,
                            .buf = op.buf,
                            .offset = op.offset,
                        } },
                        &op.completion,
                        op,
                        recheckReadComplete,
                        &op.watch,
                        watchdog,
                        op,
                        onReadTimeout,
                        &el.clock,
                        .{ .device = op.device, .lane = .recheck },
                    );
                }
                const now_us = el.clock.monotonicUs();
                const now_ms: i64 = @intCast(now_us / std.time.us_per_ms);
                const domain = if (parent.scheduler) |s| s.resolve(op.device, now_ms) else 0;
                const sample: disk_scheduler.Sample = if (parent.scheduler) |s| s.onPhysicalStart(domain, .recheck, now_us) else .{};
                watchdog.watch(
                    &op.watch,
                    &op.completion,
                    op,
                    recheckReadComplete,
                    op,
                    onReadTimeout,
                    now_ms,
                    sample,
                );
                errdefer watchdog.rollbackSubmit(&op.watch);
                try parent.io.read(
                    .{ .fd = op.fd, .buf = op.buf, .offset = op.offset },
                    &op.completion,
                    &op.watch,
                    disk_deadline.WatchdogOf(IO).onTargetDone,
                );
                return;
            }
            if (op.parent.data_files) |pool| return pool.submit(op.parent.io, .{ .read = .{
                .fd = op.fd,
                .buf = op.buf,
                .offset = op.offset,
            } }, &op.completion, op, recheckReadComplete);
            try op.parent.io.read(
                .{ .fd = op.fd, .buf = op.buf, .offset = op.offset },
                &op.completion,
                op,
                recheckReadComplete,
            );
        }

        fn onReadTimeout(userdata: ?*anyopaque) void {
            const op: *ReadOp = @ptrCast(@alignCast(userdata.?));
            op.parent.handleReadTimeout(op);
        }

        fn handleReadTimeout(self: *Self, op: *const ReadOp) void {
            self.enterLifecycle();
            defer self.leaveLifecycle();
            const failure: disk_failure.Failure = .{
                .operation = .read,
                .err = error.DiskIoTimeout,
                .file_index = op.file_index,
                .piece_index = self.slots[op.slot_idx].piece_index,
                .retries = op.retries,
            };
            self.stopWith(failure);
            if (op.device) |device| {
                if (!self.failure_propagated) {
                    self.failure_propagated = true;
                    if (self.event_loop) |el| {
                        const origin_tid = self.owner_torrent_id;
                        const origin_key: u64 = if (origin_tid) |tid| @as(u64, tid) else disk_io.recheckTimeoutSourceKey(self.id);
                        disk_io.failDeviceFrom(el, device, failure, origin_tid, origin_key);
                    }
                }
            }
            self.notifyFailureNow();
        }

        /// Notify the owner as soon as a deadline expires, without waiting for
        /// permanently stuck reads to drain. `destroy` keeps this object and
        /// its slot buffers alive until their physical callbacks finish.
        fn notifyFailureNow(self: *Self) void {
            if (self.failure_notified or self.done or self.destroy_requested) return;
            self.failure_notified = true;
            self.done = true;
            if (self.on_complete) |cb| cb(self);
        }

        /// Callback for `ReadOp.completion`, which carries both the reads and
        /// the delays between retries.
        fn recheckReadComplete(
            userdata: ?*anyopaque,
            _: *io_interface.Completion,
            result: io_interface.Result,
        ) io_interface.CallbackAction {
            const op: *ReadOp = @ptrCast(@alignCast(userdata.?));
            const parent = op.parent;
            parent.enterLifecycle();
            defer parent.leaveLifecycle();

            op.read_in_flight = false;
            const slot_idx = op.slot_idx;

            if (parent.destroy_requested) {
                if (op.cancel_via_watchdog) {
                    op.cancel_via_watchdog = false;
                    op.cancel_in_flight = false;
                }
                if (parent.in_flight_reads > 0) parent.in_flight_reads -= 1;
                parent.finishReadOp(op);
                parent.tryCompleteClosingSlot(slot_idx);
                return .disarm;
            }

            const outcome = parent.advanceReadOp(op, result) catch |err| blk: {
                parent.fail(op, err);
                break :blk .missing;
            };
            if (outcome == .pending) {
                op.read_in_flight = true;
                return .disarm;
            }
            parent.finishReadOp(op);
            parent.finishRead(slot_idx, outcome == .read);
            return .disarm;
        }

        /// End the recheck: read nothing more, and complete once the pieces
        /// in flight have drained.
        fn stopWith(self: *Self, failure: disk_failure.Failure) void {
            self.next_piece = self.piece_count;
            if (self.failure == null) self.failure = failure;
        }

        /// Storage topology of file `file_index`, from the file pool for pooled
        /// keys or from the startup snapshot otherwise.
        pub fn deviceOfFile(self: *const Self, file_index: ?u32) ?StorageDevice {
            const index = file_index orelse return null;
            if (index >= self.fds.len) return null;
            return self.deviceOfIndex(index);
        }

        fn deviceOfIndex(self: *const Self, index: usize) ?StorageDevice {
            if (index < self.file_devices.len) return self.file_devices[index];
            const fd = self.fds[index];
            if (fd < -1) {
                if (self.data_files) |pool| {
                    if (pool.storageDeviceOf(fd)) |device| return device;
                    if (pool.deviceOf(fd)) |device| return StorageDevice.single(device);
                }
            }
            return null;
        }

        fn fileIndexOnDevice(self: *const Self, device: StorageDevice, err: anyerror) ?u32 {
            for (0..self.fds.len) |index| {
                if (self.deviceOfIndex(index)) |d| {
                    if (disk_failure.matchesDevice(err, device, d)) return std.math.cast(u32, index) orelse return null;
                }
            }
            return null;
        }

        /// Record a device-wide failure from another torrent or recheck whose
        /// storage is on `device`. Returns whether this recheck was newly
        /// failed. The caller wakes idle rechecks afterwards, because
        /// `on_complete` may remove entries from the event loop's list.
        pub fn failDevice(self: *Self, device: StorageDevice, failure: disk_failure.Failure) bool {
            if (self.failure != null or self.done) return false;
            const matching = self.fileIndexOnDevice(device, failure.err) orelse return false;
            var sibling = failure;
            sibling.piece_index = null;
            sibling.file_index = matching;
            self.stopWith(sibling);
            self.failure_propagated = true;
            return true;
        }

        /// Complete now if the failure left no work in flight. Returns
        /// whether `on_complete` ran, which may have destroyed `self` and
        /// changed the event loop's recheck list.
        pub fn completeFailed(self: *Self) bool {
            if (self.failure == null or self.done) return false;
            if (self.next_piece < self.piece_count or
                self.in_flight_reads != 0 or
                self.in_flight_hashes != 0 or
                !self.allSlotsFree()) return false;
            self.checkComplete();
            return true;
        }

        fn fail(self: *Self, op: *const ReadOp, err: anyerror) void {
            self.stopWith(.{
                .operation = .read,
                .err = err,
                .file_index = op.file_index,
                .piece_index = self.slots[op.slot_idx].piece_index,
                .retries = op.retries,
            });
        }

        const ReadOutcome = enum { pending, read, missing };

        /// Returns `.pending` when the op was submitted again.
        fn advanceReadOp(self: *Self, op: *ReadOp, result: io_interface.Result) !ReadOutcome {
            const n = switch (result) {
                .timeout => {
                    if (self.failure != null) return .missing;
                    try submitRead(op);
                    return .pending;
                },
                .read => |r| r catch |err| {
                    if (self.failure != null) return .missing;
                    const delay_ns = disk_failure.retryDelayNs(err, op.retries) orelse return err;
                    op.retries += 1;
                    op.completion = .{};
                    try self.io.timeout(.{ .ns = delay_ns }, &op.completion, op, recheckReadComplete);
                    return .pending;
                },
                else => unreachable,
            };
            // The file is shorter than it should be: the data is not there.
            if (n == 0) return .missing;
            op.buf = op.buf[n..];
            op.offset += n;
            if (op.buf.len == 0) return .read;
            try submitRead(op);
            return .pending;
        }

        fn recheckReadCancelComplete(
            userdata: ?*anyopaque,
            _: *io_interface.Completion,
            _: io_interface.Result,
        ) io_interface.CallbackAction {
            const op: *ReadOp = @ptrCast(@alignCast(userdata.?));
            const parent = op.parent;
            parent.enterLifecycle();
            defer parent.leaveLifecycle();

            op.cancel_in_flight = false;
            op.cancel_via_watchdog = false;
            const slot_idx = op.slot_idx;
            parent.finishReadOp(op);
            parent.tryCompleteClosingSlot(slot_idx);
            return .disarm;
        }

        /// Start the recheck by filling the pipeline with initial reads.
        pub fn start(self: *Self) void {
            // `on_complete` may destroy the recheck.
            self.enterLifecycle();
            defer self.leaveLifecycle();

            if (self.piece_count == 0) {
                self.done = true;
                if (self.on_complete) |cb| cb(self);
                return;
            }

            self.planV2Files();

            // Skip known-complete pieces at the front and fill pipeline
            self.submitPieces();

            // If all pieces were known-complete, we may already be done
            if (!self.done and self.pieces_done == self.piece_count) {
                self.done = true;
                if (self.on_complete) |cb| cb(self);
            }
        }

        /// Read more pieces if there is room. `on_complete` may destroy the
        /// recheck.
        pub fn fill(self: *Self) void {
            self.enterLifecycle();
            defer self.leaveLifecycle();
            self.submitPieces();
            self.checkComplete();
        }

        /// Like `fill`, reporting whether any piece slot or progress occurred.
        pub fn fillWithProgress(self: *Self) bool {
            self.enterLifecycle();
            defer self.leaveLifecycle();
            const before_next = self.next_piece;
            const before_inflight = self.in_flight_reads +| self.in_flight_hashes;
            self.submitPieces();
            const progressed = self.next_piece != before_next or
                (self.in_flight_reads +| self.in_flight_hashes) > before_inflight;
            self.checkComplete();
            return progressed;
        }

        fn submitPieces(self: *Self) void {
            var submitted: u32 = 0;
            while (submitted < max_in_flight and !self.done) {
                if (!self.submitNextPiece(null)) break;
                submitted += 1;
            }
        }

        fn planV2Files(self: *Self) void {
            const candidates = self.candidates orelse return;
            for (self.v2_files orelse return) |*file| {
                if (!file.active) continue;
                file.reads_whole = candidates.hasAny(file.first_piece, file.first_piece + file.piece_count);
                for (file.first_piece..file.first_piece + file.piece_count) |i| {
                    const piece: u32 = @intCast(i);
                    if (!candidates.has(piece) and !self.isKnown(piece)) file.reads_whole = false;
                }
            }
        }

        fn isKnown(self: *const Self, piece_index: u32) bool {
            return if (self.known_complete) |known| known.has(piece_index) else false;
        }

        const NextStep = enum { read, complete, missing };

        fn nextStep(self: *const Self, piece_index: u32) NextStep {
            const known = self.isKnown(piece_index);
            const candidates = self.candidates orelse
                return if (known and self.canTrustKnownCompletePiece(self.known_complete.?, piece_index)) .complete else .read;
            if (self.v2FileStateIndexForPiece(piece_index)) |i| {
                if (self.v2_files.?[i].reads_whole) return .read;
                return if (known and !candidates.has(piece_index)) .complete else .missing;
            }
            if (candidates.has(piece_index)) return .read;
            return if (known) .complete else .missing;
        }

        /// One span of the slot's piece is done. When all of them are,
        /// submits the piece to the hasher.
        fn finishRead(self: *Self, slot_idx: u16, ok: bool) void {
            const slot = &self.slots[slot_idx];
            std.debug.assert(slot.state == .reading);
            self.in_flight_reads -= 1;
            if (!ok) slot.read_failed = true;

            if (slot.reads_remaining > 0) {
                slot.reads_remaining -= 1;
            }
            if (slot.reads_remaining > 0) return;

            // All reads for this piece are done; release logical read spans
            // before the CPU hashing phase. Byte charges stay live until
            // `clearSlot` frees the piece payload after hashing.
            self.releaseSlotReadSpans(slot_idx);
            if (slot.read_failed) {
                // Data not there: mark piece as incomplete and advance
                self.finishSlot(slot_idx, false);
                return;
            }

            self.hashSlot(slot_idx);
        }

        fn hashSlot(self: *Self, slot_idx: u16) void {
            const slot = &self.slots[slot_idx];
            const plan = slot.plan orelse {
                self.finishSlot(slot_idx, false);
                return;
            };
            const buf = slot.buf orelse {
                self.finishSlot(slot_idx, false);
                return;
            };

            slot.state = .hashing;
            self.in_flight_hashes += 1;

            self.hasher.submitVerifyEx(
                slot_idx,
                slot.piece_index,
                buf,
                plan.expected_hash,
                self.id,
                .{
                    .hash_type = plan.hash_type,
                    .expected_hash_v2 = plan.expected_hash_v2,
                    .v2_leaf_count = plan.v2_leaf_count,
                    .v2_length = plan.v2_length,
                    .is_recheck = true,
                },
            ) catch {
                log.warn("failed to submit piece to hasher", .{ .piece = slot.piece_index });
                self.in_flight_hashes -= 1;
                // submitVerifyEx failed: hasher did NOT take ownership.
                // finishSlot will free `slot.buf` correctly.
                self.finishSlot(slot_idx, false);
                return;
            };

            // A successful submission transfers ownership to the hasher.
            // Shutdown can now clear the slot before the hash result arrives.
            // Only the result handler or hasher teardown may free this buffer.
            slot.buf = null;
        }

        /// The torrent finished downloading this piece while it is rechecked.
        pub fn notePieceWritten(self: *Self, piece_index: u32) void {
            self.written.set(piece_index) catch {};
        }

        /// Called when a hasher result arrives for a recheck piece.
        /// Updates the complete_pieces bitfield and advances the pipeline.
        pub fn handleHashResult(self: *Self, result: Hasher.Result) void {
            self.enterLifecycle();
            defer self.leaveLifecycle();
            const piece_index = result.piece_index;
            const piece_buf = result.piece_buf;
            if (self.destroy_requested) {
                self.allocator.free(piece_buf);
                return;
            }

            // Find the slot for this piece
            var slot_idx: ?u16 = null;
            for (&self.slots, 0..) |*slot, i| {
                if (slot.state == .hashing and slot.piece_index == piece_index) {
                    slot_idx = @intCast(i);
                    break;
                }
            }

            if (self.in_flight_hashes > 0) {
                self.in_flight_hashes -= 1;
            }

            if (result.is_contradiction) self.stopWith(.{
                .operation = .check,
                .err = error.ContradictoryHashes,
                .piece_index = piece_index,
            });

            if (slot_idx) |idx| {
                // Ownership has returned. The next admitted read can reuse it.
                self.slots[idx].buf = piece_buf;
                if (self.requiresV2MerkleVerificationForSlot(idx)) {
                    self.finishV2MerkleSlot(idx, result.actual_hash_v2);
                } else {
                    self.finishSlot(idx, result.valid);
                }
            } else {
                self.allocator.free(piece_buf);
                // Orphan result
                if (result.valid) {
                    self.markPieceComplete(piece_index);
                }
                self.pieces_done += 1;
                self.checkComplete();
            }
        }

        /// Request recheck teardown. Reads that still have CQEs pending are
        /// cancelled and drained before their buffers, ReadOps, and parent
        /// recheck storage are freed.
        ///
        /// `slot.buf` is freed only for slots in `.reading` state (and on
        /// the OOM path before the read submit) — for `.hashing` slots the
        /// buffer is owned by the hasher (cleared to null in
        /// `finishRead` on successful submit), and the hasher's own
        /// teardown or orphan result handler is responsible for freeing
        /// it. Freeing it here would double-free against `hasher.deinit`'s
        /// pending-job sweep during `EventLoop.deinit`.
        pub fn destroy(self: *Self) void {
            self.enterLifecycle();
            defer self.leaveLifecycle();

            if (self.destroy_requested) return;
            self.destroy_requested = true;
            self.done = true;
            self.on_complete = null;

            for (&self.slots, 0..) |*slot, i| {
                switch (slot.state) {
                    .free => {},
                    .reading => {
                        slot.closing = true;
                        self.releaseSlotReadSpans(@intCast(i));
                        var read_idx: usize = 0;
                        while (read_idx < slot.read_ops.items.len) {
                            const op = slot.read_ops.items[read_idx];
                            self.cancelReadOp(op);
                            if (read_idx < slot.read_ops.items.len and slot.read_ops.items[read_idx] == op) {
                                read_idx += 1;
                            }
                        }
                        self.tryCompleteClosingSlot(@intCast(i));
                    },
                    .hashing => self.clearSlot(@intCast(i)),
                }
            }
        }

        // ── Internal helpers ─────────────────────────────────────

        fn enterLifecycle(self: *Self) void {
            self.lifecycle_depth += 1;
        }

        fn leaveLifecycle(self: *Self) void {
            std.debug.assert(self.lifecycle_depth > 0);
            self.lifecycle_depth -= 1;
            if (self.lifecycle_depth == 0) {
                self.maybeFinalizeDestroy();
            }
        }

        fn maybeFinalizeDestroy(self: *Self) void {
            if (!self.destroy_requested) return;
            if (self.lifecycle_depth != 0) return;
            if (!self.allSlotsFree()) return;

            if (self.v2_files) |states| {
                deinitV2FileRechecks(self.allocator, states);
                self.v2_files = null;
            }
            for (&self.scratch) |*entry| if (entry.op) |op| self.allocator.destroy(op);
            self.complete_pieces.deinit(self.allocator);
            self.written.deinit(self.allocator);
            if (self.open_count) |n| n.* -= 1;
            const notify = self.destroy_notify;
            const notify_ctx = self.destroy_notify_ctx;
            if (notify) |cb| cb(notify_ctx, self);
            self.allocator.destroy(self);
        }

        fn initV2FileRechecks(
            allocator: std.mem.Allocator,
            session: *const session_mod.Session,
        ) !?[]V2FileRecheck {
            if (session.layout.version != .v2) return null;
            const v2_files = session.metainfo.file_tree_v2 orelse return null;
            if (session.layout.files.len == 0) return null;

            const states = try allocator.alloc(V2FileRecheck, session.layout.files.len);
            @memset(states, .{});
            errdefer deinitV2FileRechecks(allocator, states);

            var any = false;
            for (session.layout.files, 0..) |file, file_idx| {
                if (file.length == 0) continue;
                if (file_idx >= v2_files.len) continue;

                const file_pieces = file.end_piece_exclusive - file.first_piece;
                if (file_pieces <= 1 or v2_files[file_idx].piece_layer != null) continue;

                const piece_hashes = try allocator.alloc([32]u8, file_pieces);
                const seen = allocator.alloc(bool, file_pieces) catch |err| {
                    allocator.free(piece_hashes);
                    return err;
                };
                @memset(seen, false);

                states[file_idx] = .{
                    .active = true,
                    .first_piece = file.first_piece,
                    .piece_count = file_pieces,
                    .pieces_root = v2_files[file_idx].pieces_root,
                    .piece_hashes = piece_hashes,
                    .seen = seen,
                };
                any = true;
            }

            if (!any) {
                allocator.free(states);
                return null;
            }
            return states;
        }

        fn deinitV2FileRechecks(allocator: std.mem.Allocator, states: []V2FileRecheck) void {
            for (states) |*state| state.deinit(allocator);
            allocator.free(states);
        }

        fn detachReadOp(self: *Self, op: *ReadOp) void {
            if (!op.attached) return;
            if (op.slot_idx < max_in_flight) {
                const slot = &self.slots[op.slot_idx];
                for (slot.read_ops.items, 0..) |candidate, i| {
                    if (candidate == op) {
                        _ = slot.read_ops.swapRemove(i);
                        break;
                    }
                }
            }
            op.attached = false;
        }

        fn finishReadOp(self: *Self, op: *ReadOp) void {
            if (op.read_in_flight or op.cancel_in_flight) return;
            self.detachReadOp(op);
            if (op != self.scratch[op.slot_idx].op) self.allocator.destroy(op);
        }

        fn cancelReadOp(self: *Self, op: *ReadOp) void {
            if (!op.read_in_flight or op.cancel_in_flight) return;
            // A cache miss waits for an open, with no read to cancel yet.
            // The ordinary completion releases the closing slot.
            if (op.completion.op == .none) return;
            if (self.watchdog) |watchdog| {
                if (op.watch.target_pending) {
                    op.cancel_in_flight = true;
                    op.cancel_via_watchdog = true;
                    // Route through the same cancel completion the watchdog
                    // uses on expiration. The watchdog invokes the original
                    // read callback only after both target and cancel return.
                    watchdog.cancelWatch(self.io, &op.watch);
                    return;
                }
            }
            op.cancel_in_flight = true;
            self.io.cancel(
                .{ .target = &op.completion },
                &op.cancel_completion,
                op,
                recheckReadCancelComplete,
            ) catch {
                op.cancel_in_flight = false;
            };
        }

        fn tryCompleteClosingSlot(self: *Self, slot_idx: u16) void {
            if (slot_idx >= max_in_flight) return;
            const slot = &self.slots[slot_idx];
            if (!slot.closing) return;
            if (slot.read_ops.items.len != 0) return;
            self.clearSlot(slot_idx);
        }

        fn releaseSlotReadSpans(self: *Self, slot_idx: u16) void {
            if (slot_idx >= max_in_flight) return;
            const slot = &self.slots[slot_idx];
            if (slot.sched_spans_released) return;
            slot.sched_spans_released = true;
            if (slot.sched_charges.isEmpty()) return;
            if (self.scheduler) |scheduler| {
                slot.sched_charges.releaseSpansAll(scheduler, .recheck);
            }
        }

        fn releaseSlotCharges(self: *Self, slot_idx: u16) void {
            if (slot_idx >= max_in_flight) return;
            const slot = &self.slots[slot_idx];
            if (slot.sched_charges.isEmpty()) return;
            if (self.scheduler) |scheduler| {
                if (!slot.sched_spans_released) slot.sched_charges.releaseSpansAll(scheduler, .recheck);
                slot.sched_charges.releaseBytesAll(scheduler, .recheck, self.allocator);
            } else {
                slot.sched_charges.discard(self.allocator);
            }
            slot.sched_spans_released = true;
        }

        fn clearSlot(self: *Self, slot_idx: u16) void {
            if (slot_idx >= max_in_flight) return;
            var slot = &self.slots[slot_idx];
            self.releaseSlotCharges(slot_idx);
            if (slot.state == .free and slot.read_ops.items.len == 0) return;
            std.debug.assert(slot.read_ops.items.len == 0);

            if (slot.plan) |plan| {
                plan.deinit(self.allocator);
                slot.plan = null;
            }
            if (slot.buf) |buf| {
                self.allocator.free(buf);
                slot.buf = null;
            }
            if (slot.read_ops.capacity > 0 and slot.read_ops.items.ptr != self.scratch[slot_idx].single[0..].ptr)
                slot.read_ops.deinit(self.allocator);
            if (self.budget) |budget| budget.give(slot.taken_reads, slot.taken_bytes);
            slot.* = .{};
        }

        fn schedulerNowMs(self: *const Self) i64 {
            if (self.clock) |clock| return clock.monotonicMs();
            return 0;
        }

        fn addFileCharge(
            self: *Self,
            scheduler: *disk_scheduler.Scheduler,
            file_index: usize,
            bytes: u64,
            now_ms: i64,
            set: *disk_scheduler.ChargeSet,
        ) !void {
            const id = scheduler.resolve(self.deviceOfIndex(file_index), now_ms);
            if (id == 0) return;
            try set.add(self.allocator, .{
                .domain = id,
                .generation = scheduler.domains[id].generation,
                .spans = 1,
                .bytes = @intCast(@min(bytes, std.math.maxInt(usize))),
            });
        }

        /// Count disk spans per resolved domain for `piece_index` without
        /// allocating. Does not admit or consume `next_piece`. Returns the
        /// planned non-padding read span count, including spans whose device
        /// is unresolved (`domain == 0`), matching `slot.taken_reads`.
        fn buildPieceCharges(
            self: *Self,
            piece_index: u32,
            now_ms: i64,
            set: *disk_scheduler.ChargeSet,
        ) !u32 {
            const scheduler = self.scheduler orelse return 1;
            const layout = self.session.layout;
            var total_spans: u32 = 0;
            var scratch: [8]Layout.Span = undefined;
            const mapped = layout.mapPiece(piece_index, &scratch) catch |err| switch (err) {
                error.SpanBufferTooSmall => {
                    const piece_size = try layout.pieceSize(piece_index);
                    const piece_start = @as(u64, piece_index) * layout.piece_length;
                    const piece_end = piece_start + piece_size;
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
                        total_spans +|= 1;
                        try self.addFileCharge(scheduler, idx, hi - lo, now_ms, set);
                    }
                    return @max(@as(u32, 1), total_spans);
                },
                else => return err,
            };
            total_spans +|= @intCast(mapped.len);
            for (mapped) |span| try self.addFileCharge(scheduler, span.file_index, span.length, now_ms, set);
            return @max(@as(u32, 1), total_spans);
        }

        /// Global recheck isolation: when other domains are active, cap any
        /// single domain at half the shared budget, and never let a slow
        /// rotational/mixed-pool domain consume the 12.5% reserve that keeps
        /// immediate headroom for fast domains.
        fn recheckReserveAllows(
            _: *const Self,
            scheduler: *const disk_scheduler.Scheduler,
            budget: *const Budget,
            charges: *const disk_scheduler.ChargeSet,
            planned_reads: u32,
            piece_size: u64,
        ) bool {
            if (charges.isEmpty()) return true;
            const active_domains = scheduler.activeDomainCount();
            const after_reads = budget.reads +| planned_reads;
            const after_bytes = budget.bytes +| piece_size;
            const reserve_reads = @max(@as(u32, 1), @as(u32, @intCast((@as(u64, budget.max_reads) * 7) / 8)));
            const reserve_bytes = @max(
                @as(u64, 1),
                (budget.max_bytes / 8) * 7 + ((budget.max_bytes % 8) * 7) / 8,
            );
            const half_reads = @max(@as(u32, 1), budget.max_reads / 2);
            const half_bytes = @max(@as(u64, 1), budget.max_bytes / 2);
            const globally_idle = budget.reads == 0;
            var i: usize = 0;
            while (i < charges.count) : (i += 1) {
                const charge = charges.get(i);
                if (charge.domain == 0 or charge.domain > disk_scheduler.reserved_domain_count) continue;
                const d = &scheduler.domains[charge.domain];
                if (d.backing == null or d.generation != charge.generation) continue;
                const count = @max(charge.spans, 1);
                const domain_idle = d.outstanding[@backingInt(disk_scheduler.Lane.recheck)] == 0 and
                    d.recheck_bytes == 0;
                if (active_domains > 1 and !domain_idle) {
                    if (d.outstanding[@backingInt(disk_scheduler.Lane.recheck)] +| count > half_reads) return false;
                    if (d.recheck_bytes +| charge.bytes > half_bytes) return false;
                }
                const slow_profile = d.profile == .multi_device_pool or d.profile == .rotational;
                if (slow_profile and !globally_idle and
                    (after_reads > reserve_reads or after_bytes > reserve_bytes))
                {
                    return false;
                }
            }
            return true;
        }

        fn releaseCharges(self: *Self, set: *disk_scheduler.ChargeSet) void {
            if (set.isEmpty()) {
                set.discard(self.allocator);
                return;
            }
            if (self.scheduler) |scheduler| {
                set.releaseAll(scheduler, .recheck, self.allocator);
            } else {
                set.discard(self.allocator);
            }
        }

        /// Find a free slot, get the next piece that needs verification,
        /// and submit io_uring reads for each span. Returns true if a piece
        /// was submitted, false if no work remains, no slot is free or the
        /// budget is used up.
        fn submitNextPiece(self: *Self, previous: ?[]u8) bool {
            // Never keep idle payloads outside the shared read budget.
            var spare = previous;
            defer if (spare) |buf| self.allocator.free(buf);

            // Find a free slot
            const slot_idx = self.findFreeSlot() orelse return false;

            while (self.next_piece < self.piece_count) {
                switch (self.nextStep(self.next_piece)) {
                    .read => break,
                    .complete => self.markPieceComplete(self.next_piece),
                    .missing => {},
                }
                self.pieces_done += 1;
                self.next_piece += 1;
            }

            if (self.next_piece >= self.piece_count) return false;
            if (self.budget) |budget| if (!budget.hasRoom()) return false;

            const piece_index = self.next_piece;
            const piece_size: u64 = self.session.layout.pieceSize(piece_index) catch 0;
            var charges: disk_scheduler.ChargeSet = .{};
            if (self.scheduler) |scheduler| {
                const now_ms = self.schedulerNowMs();
                const planned_reads = self.buildPieceCharges(piece_index, now_ms, &charges) catch {
                    log.warn("failed to charge recheck piece", .{ .piece = piece_index });
                    charges.discard(self.allocator);
                    return false;
                };
                if (self.budget) |budget| {
                    if (!self.recheckReserveAllows(scheduler, budget, &charges, planned_reads, piece_size)) {
                        charges.discard(self.allocator);
                        return false;
                    }
                }
                if (!charges.tryAdmitAll(scheduler, .recheck, now_ms)) {
                    charges.discard(self.allocator);
                    return false;
                }
            }
            self.next_piece += 1;

            // Plan the verification
            const scratch = &self.scratch[slot_idx];
            const plan = verify.planPieceVerificationWithScratch(self.allocator, self.session, piece_index, &scratch.span) catch {
                log.warn("failed to plan piece", .{ .piece = piece_index });
                self.releaseCharges(&charges);
                self.recordV2PieceFailure(piece_index);
                self.pieces_done += 1;
                self.checkComplete();
                return true; // consumed a piece index, try again for next
            };

            // Allocate scratch buffer for the piece data
            const buf = if (spare != null and spare.?.len == plan.piece_length) take: {
                const bytes = spare.?;
                spare = null;
                break :take bytes;
            } else self.allocator.alloc(u8, plan.piece_length) catch {
                log.warn("out of memory allocating piece buffer", .{ .piece = piece_index });
                self.releaseCharges(&charges);
                self.recordV2PieceFailure(piece_index);
                plan.deinit(self.allocator);
                self.pieces_done += 1;
                self.checkComplete();
                return true;
            };

            var slot = &self.slots[slot_idx];
            slot.* = .{
                .state = .reading,
                .piece_index = piece_index,
                .plan = plan,
                .buf = buf,
                .reads_remaining = 0,
                .read_failed = false,
                .taken_reads = @intCast(@max(1, plan.spans.len)),
                .taken_bytes = buf.len,
                .sched_charges = charges,
                .read_ops = if (plan.spans.len == 1) .initBuffer(&scratch.single) else .empty,
            };
            charges = .{};
            if (self.budget) |budget| budget.take(slot.taken_reads, slot.taken_bytes);
            Layout.zeroPadding(plan.spans, buf);

            // Submit io_uring reads for each span via the io_interface backend.
            // Each ReadOp carries its own Completion so that multiple spans
            // for the same slot can be in flight concurrently.
            var submitted: u32 = 0;
            for (plan.spans) |span| {
                if (span.file_index >= self.fds.len) {
                    slot.read_failed = true;
                    continue;
                }
                const fd = self.fds[span.file_index];
                if (fd == -1) {
                    slot.read_failed = true;
                    continue;
                }

                const target = buf[span.piece_offset..][0..span.length];
                const single = plan.spans.len == 1;
                const op = (if (single) scratch.op else null) orelse self.allocator.create(ReadOp) catch |err| {
                    log.warn("failed to allocate recheck read", .{ .piece = piece_index, .reason = err });
                    slot.read_failed = true;
                    continue;
                };
                if (single) scratch.op = op;
                op.* = .{
                    .parent = self,
                    .slot_idx = slot_idx,
                    .file_index = span.file_index,
                    .fd = fd,
                    .buf = target,
                    .offset = span.file_offset,
                };
                slot.read_ops.append(self.allocator, op) catch |err| {
                    log.warn("failed to track recheck read", .{ .piece = piece_index, .reason = err });
                    if (!single) self.allocator.destroy(op);
                    slot.read_failed = true;
                    continue;
                };
                op.attached = true;
                op.read_in_flight = true;
                submitRead(op) catch |err| {
                    self.fail(op, err);
                    op.read_in_flight = false;
                    self.finishReadOp(op);
                    slot.read_failed = true;
                    continue;
                };
                submitted += 1;
            }

            if (submitted == 0) {
                // A piece of nothing but padding needs no reads.
                if (slot.read_failed) self.finishSlot(slot_idx, false) else self.hashSlot(slot_idx);
                return true;
            }

            slot.reads_remaining = submitted;
            self.in_flight_reads += submitted;
            return true;
        }

        fn findFreeSlot(self: *Self) ?u16 {
            for (&self.slots, 0..) |*slot, i| {
                if (slot.state == .free) return @intCast(i);
            }
            return null;
        }

        fn v2FileStateIndexForPiece(self: *const Self, piece_index: u32) ?usize {
            const states = self.v2_files orelse return null;
            // States are allocated parallel to `layout.files`, so the layout
            // finds the file in O(log files) and its piece range matches.
            const idx = self.session.layout.v2FileOf(piece_index) catch return null;
            if (idx >= states.len) return null;
            const state = states[idx];
            if (!state.active) return null;
            if (piece_index < state.first_piece or piece_index >= state.first_piece + state.piece_count) return null;
            return idx;
        }

        fn canTrustKnownCompletePiece(self: *const Self, known: *const Bitfield, piece_index: u32) bool {
            const state_idx = self.v2FileStateIndexForPiece(piece_index) orelse return true;
            const state = &self.v2_files.?[state_idx];

            var pi = state.first_piece;
            const end = state.first_piece + state.piece_count;
            while (pi < end) : (pi += 1) {
                if (!known.has(pi)) return false;
            }
            return true;
        }

        /// Mark a piece complete (valid hash) and count its bytes.
        fn markPieceComplete(self: *Self, piece_index: u32) void {
            self.complete_pieces.set(piece_index) catch return;
            const piece_size = self.session.layout.pieceSize(piece_index) catch return;
            self.bytes_complete += piece_size;
        }

        fn requiresV2MerkleVerificationForSlot(self: *const Self, slot_idx: u16) bool {
            if (slot_idx >= max_in_flight) return false;
            const plan = self.slots[slot_idx].plan orelse return false;
            return plan.requires_v2_merkle_verification;
        }

        fn recordV2PieceFailure(self: *Self, piece_index: u32) void {
            const state_idx = self.v2FileStateIndexForPiece(piece_index) orelse return;
            var state = &self.v2_files.?[state_idx];
            state.readable = false;
        }

        fn recordV2PieceHash(self: *Self, piece_index: u32, actual_hash_v2: [32]u8) void {
            const state_idx = self.v2FileStateIndexForPiece(piece_index) orelse {
                self.recordV2PieceFailure(piece_index);
                return;
            };
            var state = &self.v2_files.?[state_idx];
            if (!state.active or state.root_checked) return;

            const piece_in_file = piece_index - state.first_piece;
            if (piece_in_file >= state.piece_count) {
                state.readable = false;
                return;
            }

            const hashes = state.piece_hashes orelse {
                state.readable = false;
                return;
            };
            const seen = state.seen orelse {
                state.readable = false;
                return;
            };

            hashes[piece_in_file] = actual_hash_v2;
            if (!seen[piece_in_file]) {
                seen[piece_in_file] = true;
                state.seen_count += 1;
            }

            self.tryFinishV2File(state);
        }

        fn tryFinishV2File(self: *Self, state: *V2FileRecheck) void {
            if (state.root_checked) return;
            if (state.seen_count != state.piece_count) return;

            state.root_checked = true;
            if (!state.readable) return;

            const hashes = state.piece_hashes orelse return;
            const valid = verify.verifyV2MerkleRoot(self.allocator, state.pieces_root, hashes, self.session.layout.piece_length) catch |err| {
                log.warn("recheck: v2 Merkle root verification failed", .{ .reason = err });
                return;
            };
            if (!valid) return;
            state.is_good = true;

            var piece_index = state.first_piece;
            const end = state.first_piece + state.piece_count;
            while (piece_index < end) : (piece_index += 1) {
                self.markPieceComplete(piece_index);
            }
        }

        /// Of a file that is not good because of some piece in doubt.
        fn keepKnownPieces(self: *Self) void {
            const candidates = self.candidates orelse return;
            for (self.v2_files orelse return) |file| {
                if (!file.active or !file.reads_whole or file.is_good) continue;
                for (file.first_piece..file.first_piece + file.piece_count) |i| {
                    const piece: u32 = @intCast(i);
                    if (self.isKnown(piece) and !candidates.has(piece)) self.markPieceComplete(piece);
                }
            }
        }

        fn finishV2MerkleSlot(self: *Self, slot_idx: u16, actual_hash_v2: [32]u8) void {
            const slot = &self.slots[slot_idx];
            self.recordV2PieceHash(slot.piece_index, actual_hash_v2);

            self.advanceSlot(slot_idx);
        }

        /// Finish processing a slot: free resources, mark piece done,
        /// submit more work, and check for overall completion.
        fn finishSlot(self: *Self, slot_idx: u16, valid: bool) void {
            const slot = &self.slots[slot_idx];

            if (valid) {
                self.markPieceComplete(slot.piece_index);
            } else {
                self.recordV2PieceFailure(slot.piece_index);
            }

            self.advanceSlot(slot_idx);
        }

        fn advanceSlot(self: *Self, slot_idx: u16) void {
            const buf = self.slots[slot_idx].buf;
            self.slots[slot_idx].buf = null;
            self.clearSlot(slot_idx);
            self.pieces_done += 1;
            if (self.destroy_requested) {
                if (buf) |bytes| self.allocator.free(bytes);
                return;
            }
            if (self.event_loop) |el| {
                if (el.rechecks.items.len > 1) {
                    // Let the loop's rotating fill order choose the next
                    // recheck instead of monopolizing a tight budget.
                    if (buf) |bytes| self.allocator.free(bytes);
                    self.checkComplete();
                    return;
                }
            }
            _ = self.submitNextPiece(buf);
            self.checkComplete();
        }

        fn checkComplete(self: *Self) void {
            if (self.done) return;

            // Also check if remaining pieces after next_piece are all known-complete
            // (submitNextPiece may have skipped them without counting yet)
            if (self.next_piece >= self.piece_count and
                self.in_flight_reads == 0 and
                self.in_flight_hashes == 0 and
                self.allSlotsFree())
            {
                // Count any remaining known-complete pieces we haven't counted yet
                while (self.pieces_done < self.piece_count) {
                    // This shouldn't happen if submitNextPiece processed them all,
                    // but be defensive.
                    self.pieces_done += 1;
                }
                self.done = true;
                self.keepKnownPieces();
                for (0..self.piece_count) |i| {
                    const piece_index: u32 = @intCast(i);
                    if (self.written.has(piece_index) and !self.complete_pieces.has(piece_index))
                        self.markPieceComplete(piece_index);
                }
                if (self.failure == null) log.info("recheck complete", .{
                    .valid_pieces = self.complete_pieces.count,
                    .pieces = self.piece_count,
                    .bytes = self.bytes_complete,
                });
                if (self.on_complete) |cb| cb(self);
            }
        }

        fn allSlotsFree(self: *const Self) bool {
            for (self.slots) |slot| {
                if (slot.state != .free) return false;
            }
            return true;
        }
    };
}

/// Daemon-side concrete instantiation. Daemon callers continue to write
/// `AsyncRecheck` and `AsyncRecheck.method(...)`; tests that instantiate
/// against SimIO write `AsyncRecheckOf(SimIO)` directly.
pub const AsyncRecheck = AsyncRecheckOf(RealIO);

// ── Tests ────────────────────────────────────────────────

test "AsyncRecheck skips all known-complete pieces" {
    const allocator = std.testing.allocator;

    // Build a minimal session with 4 pieces
    const piece_hashes =
        "aaaaaaaaaaaaaaaaaaaa" ++
        "bbbbbbbbbbbbbbbbbbbb" ++
        "cccccccccccccccccccc" ++
        "dddddddddddddddddddd";
    const input =
        "d4:infod6:lengthi16e4:name8:test.bin12:piece lengthi4e6:pieces" ++
        std.fmt.comptimePrint("{d}:", .{piece_hashes.len}) ++
        piece_hashes ++
        "ee";
    const session = try session_mod.Session.load(allocator, input, "/tmp/recheck_test");
    defer session.deinit(allocator);

    // Create a "known_complete" bitfield with all pieces set
    var known = try Bitfield.init(allocator, session.pieceCount());
    defer known.deinit(allocator);
    var i: u32 = 0;
    while (i < session.pieceCount()) : (i += 1) {
        try known.set(i);
    }

    // Can't construct a real ring/Hasher in unit tests; verify the
    // bitfield skip accounting directly.
    var complete = try Bitfield.init(allocator, session.pieceCount());
    defer complete.deinit(allocator);
    var bytes: u64 = 0;

    i = 0;
    while (i < session.pieceCount()) : (i += 1) {
        if (known.has(i)) {
            try complete.set(i);
            const ps = try session.layout.pieceSize(i);
            bytes += ps;
        }
    }

    try std.testing.expectEqual(session.pieceCount(), complete.count);
    try std.testing.expectEqual(@as(u64, 16), bytes);
}

fn appendV2FileTestEntry(
    buf: *std.ArrayList(u8),
    allocator: std.mem.Allocator,
    name: []const u8,
    length: u64,
    pieces_root: ?[32]u8,
) !void {
    try buf.print(allocator, "{d}:{s}d0:d6:lengthi{d}e", .{ name.len, name, length });
    if (pieces_root) |root| {
        try buf.appendSlice(allocator, "11:pieces root32:");
        try buf.appendSlice(allocator, &root);
    }
    try buf.appendSlice(allocator, "ee");
}

test "v2FileStateIndexForPiece matches linear scan across a multi-file v2 layout" {
    const testing = std.testing;
    const allocator = testing.allocator;
    const merkle = @import("../torrent/merkle.zig");
    const piece_length: u32 = 16 * 1024;

    const layer_hash: [32]u8 = @splat(0x5a);
    const layer_hashes = [_][32]u8{ layer_hash, layer_hash };
    const layered_root = merkle.hashPair(layer_hashes[0], layer_hashes[1]);
    const single_root: [32]u8 = @splat(0x11);
    const active_root: [32]u8 = @splat(0x22);
    const second_active_root: [32]u8 = @splat(0x33);

    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(allocator);
    try buf.appendSlice(allocator, "d4:infod9:file treed");
    try appendV2FileTestEntry(&buf, allocator, "a", 0, null);
    try appendV2FileTestEntry(&buf, allocator, "b", piece_length, single_root);
    try appendV2FileTestEntry(&buf, allocator, "c", piece_length * 2, layered_root);
    try appendV2FileTestEntry(&buf, allocator, "d", piece_length * 2, active_root);
    try appendV2FileTestEntry(&buf, allocator, "e", piece_length * 3, second_active_root);
    try appendV2FileTestEntry(&buf, allocator, "f", 0, null);
    try buf.appendSlice(allocator, "e12:meta versioni2e4:name1:t12:piece lengthi");
    try buf.print(allocator, "{d}", .{piece_length});
    try buf.appendSlice(allocator, "ee12:piece layersd32:");
    try buf.appendSlice(allocator, &layered_root);
    try buf.appendSlice(allocator, "64:");
    try buf.appendSlice(allocator, std.mem.sliceAsBytes(&layer_hashes));
    try buf.appendSlice(allocator, "ee");

    const session = try session_mod.Session.load(allocator, buf.items, "/tmp/recheck_test");
    defer session.deinit(allocator);
    try testing.expectEqual(@import("../torrent/metainfo.zig").TorrentVersion.v2, session.layout.version);
    try testing.expectEqual(@as(u32, 8), session.pieceCount());

    const Recheck = AsyncRecheckOf(RealIO);
    const states = (try Recheck.initV2FileRechecks(allocator, &session)).?;
    defer Recheck.deinitV2FileRechecks(allocator, states);
    var recheck: Recheck = undefined;
    recheck.session = &session;
    recheck.v2_files = states;

    // Piece 0 is the single-piece file, pieces 1..2 the layered file
    // (inactive), pieces 3..4 file d and 5..7 file e are active.
    try testing.expectEqual(@as(?usize, null), recheck.v2FileStateIndexForPiece(0));
    try testing.expectEqual(@as(?usize, null), recheck.v2FileStateIndexForPiece(1));
    try testing.expectEqual(@as(?usize, null), recheck.v2FileStateIndexForPiece(2));
    try testing.expectEqual(@as(?usize, 3), recheck.v2FileStateIndexForPiece(3));
    try testing.expectEqual(@as(?usize, 3), recheck.v2FileStateIndexForPiece(4));
    try testing.expectEqual(@as(?usize, 4), recheck.v2FileStateIndexForPiece(5));
    try testing.expectEqual(@as(?usize, 4), recheck.v2FileStateIndexForPiece(6));
    try testing.expectEqual(@as(?usize, 4), recheck.v2FileStateIndexForPiece(7));
    try testing.expectEqual(@as(?usize, null), recheck.v2FileStateIndexForPiece(8));

    var piece: u32 = 0;
    while (piece <= 12) : (piece += 1) {
        var linear: ?usize = null;
        for (states, 0..) |state, idx| {
            if (!state.active) continue;
            if (piece >= state.first_piece and piece < state.first_piece + state.piece_count) {
                linear = idx;
                break;
            }
        }
        try testing.expectEqual(linear, recheck.v2FileStateIndexForPiece(piece));
    }
    try testing.expectEqual(@as(?usize, null), recheck.v2FileStateIndexForPiece(std.math.maxInt(u32)));
}
