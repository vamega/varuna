//! SimIO — in-process IO backend for simulation tests.
//!
//! `SimIO` implements the same interface as `RealIO` but never touches the
//! kernel. Submissions land in an internal min-heap keyed by simulated
//! delivery time. A test driver (the `Simulator`) advances a logical clock
//! and calls `tick`, which delivers all due completions by invoking their
//! callbacks.
//!
//! In addition to the heap, `SimIO` owns a fixed pool of `SimSocket` slots.
//! `createSocketpair` allocates two slots and links them as partners; bytes
//! written to one side land in the partner's recv ring buffer. A `recv`
//! against an empty buffer is **parked** on the socket — it leaves the heap
//! and is moved back when the partner sends. This is enough machinery to
//! drive a real BitTorrent peer state machine end-to-end inside one
//! single-threaded simulation.
//!
//! Properties:
//!   * **Deterministic.** All fault decisions and ordering tiebreakers
//!     derive from a seeded `std.Random.DefaultPrng`.
//!   * **Zero-alloc on the data path.** The heap, socket pool, and per-
//!     socket recv buffers are sized at `init` with fixed capacities.
//!     Submissions past `pending_capacity` fail with
//!     `error.PendingQueueFull`; sockets past `socket_capacity` fail with
//!     `error.SocketCapacityExhausted`.
//!   * **No threads, no fds, no syscalls.** Submissions run on the test
//!     thread; delivery happens during `tick` on the same thread.
//!
//!
//! ## Hostility
//!
//! A real kernel is slower, less tidy and less forgiving than a naive
//! simulation, and the difference hides bugs. So `SimIO` uses the freedom
//! that the contract in `io_interface.zig` gives it. Driven by the seed, it
//! delays and reorders completions, does the work of an operation early or
//! late, returns short transfers, lets operations win the race against a
//! cancel, and runs callbacks inside `closeSocket`, `cancel` and `connect`.
//! `Config.hostility` sets how often.
//!
//! It also enforces the caller's side of the contract, always: see
//! `kernel_loans.zig` for borrowed memory. Using or closing a descriptor
//! after it was closed, submitting a completion that is in flight, and
//! rearming an operation that was canceled all panic. `deinit` panics if
//! anything is still in flight, and `checkAllReturned` also finds
//! descriptors that were never closed.
//!
//! See `docs/io-abstraction-plan.md` for the broader design.

const std = @import("std");
const printReport = @import("logging").report;
const builtin = @import("builtin");
const posix = @import("posix_compat");
const address_mod = @import("../net/address.zig");
const net = @import("net_compat");
const linux = std.os.linux;
const assert = std.debug.assert;

const ifc = @import("io_interface.zig");
const disk_failure = @import("disk_failure.zig");
const StorageDevice = disk_failure.StorageDevice;
const kernel_loans = @import("kernel_loans.zig");
const Loan = kernel_loans.Loan;
const Completion = ifc.Completion;
const Operation = ifc.Operation;
const Result = ifc.Result;
const Callback = ifc.Callback;
const CallbackAction = ifc.CallbackAction;

// ── Public re-exports for backend duck-typing ─────────────

pub const Op = ifc.Operation;

// ── Backend state ─────────────────────────────────────────
//
// SimIO stores per-completion bookkeeping in `Completion._backend_state`.
// That is only what identifies the operation in flight. Everything else is in
// the `Loan`, because the caller may have damaged or freed the completion.
//
// This is a regular struct because a packed one would get the alignment of
// its backing integer, which may exceed `backend_state_align`.

pub const SimState = struct {
    /// 1 while in flight. Not a bool, because it must be safe to read when
    /// the caller has overwritten it.
    in_flight: u8 = 0,
    /// `Loan.serial` of the operation in flight.
    serial: u64 = 0,
};

comptime {
    // The opaque area in the public Completion must accommodate SimState.
    assert(@sizeOf(SimState) <= ifc.backend_state_size);
    assert(@alignOf(SimState) <= ifc.backend_state_align);
}

inline fn simState(c: *Completion) *SimState {
    return c.backendStateAs(SimState);
}

/// Sentinel for heap and socket indices ("not present").
const sentinel_index: u32 = std.math.maxInt(u32);

// ── Fault injection configuration ─────────────────────────

pub const FaultConfig = struct {
    /// Probability that a given recv completion is delivered with
    /// `error.ConnectionResetByPeer` instead of bytes.
    recv_error_probability: f32 = 0.0,
    /// Same idea for send.
    send_error_probability: f32 = 0.0,
    /// Probability for read (disk EIO).
    read_error_probability: f32 = 0.0,
    /// Probability for write (disk EIO / ENOSPC).
    write_error_probability: f32 = 0.0,
    /// Probability that a fallocate completes with `error.NoSpaceLeft`
    /// (matches what the kernel surfaces when a torrent file's
    /// pre-allocation hits a full disk).
    fallocate_error_probability: f32 = 0.0,
    /// Probability that a fallocate completes with
    /// `error.OperationNotSupported`, simulating a filesystem that
    /// rejects fallocate entirely (tmpfs <5.10, FAT32, certain FUSE
    /// FSes). PieceStore.init reacts by falling back to `io.truncate`,
    /// so this knob is what tests use to drive the fallback path.
    /// Independent of `fallocate_error_probability`; checked first.
    fallocate_unsupported_probability: f32 = 0.0,
    /// Probability that a truncate completes with `error.InputOutput`
    /// (disk failure during ftruncate). Exercised by the
    /// `PieceStore.init` fallback path that fires on filesystems
    /// rejecting fallocate (tmpfs <5.10, FAT32, certain FUSE FSes).
    truncate_error_probability: f32 = 0.0,
    /// Probability that a copy_file_chunk completes with
    /// `error.InputOutput`. Used by MoveJob fault tests to exercise the
    /// cross-fs copy path's error handling.
    copy_file_chunk_error_probability: f32 = 0.0,
    fchown_error_probability: f32 = 0.0,
    fchmod_error_probability: f32 = 0.0,
    /// Directory-op fault knobs used by future MoveJob/PieceStore.init
    /// state-machine tests. Each successful op still mutates the virtual
    /// filesystem deterministically; a fault returns `error.InputOutput`
    /// and leaves state unchanged.
    openat_error_probability: f32 = 0.0,
    mkdirat_error_probability: f32 = 0.0,
    renameat_error_probability: f32 = 0.0,
    renameat_exdev_probability: f32 = 0.0,
    unlinkat_error_probability: f32 = 0.0,
    statx_error_probability: f32 = 0.0,
    getdents_error_probability: f32 = 0.0,
    close_error_probability: f32 = 0.0,
    /// Probability that an fsync completes with `error.InputOutput`
    /// (disk failure mid-flush). Distinct from
    /// `write_error_probability` so BUGGIFY can target sync-only paths.
    fsync_error_probability: f32 = 0.0,
    /// Probability that a connect completes with `error.ConnectionRefused`.
    connect_error_probability: f32 = 0.0,
    /// Probability that a connect gets no answer at all. It then ends with
    /// `error.ConnectionTimedOut` at its deadline, or never.
    connect_stall_probability: f32 = 0.0,
    /// Added to every connect delivery time.
    connect_latency_ns: u64 = 0,
    /// Added to every recv delivery time (simulates network latency).
    recv_latency_ns: u64 = 0,
    /// Added to every send delivery time.
    send_latency_ns: u64 = 0,
    /// Added to every disk read delivery time.
    read_latency_ns: u64 = 0,
    /// Added to every disk write delivery time (simulates slow disk).
    write_latency_ns: u64 = 0,
    /// Added to every disk fsync delivery time (simulates a hung flush).
    fsync_latency_ns: u64 = 0,
    /// Added to every fallocate delivery time.
    fallocate_latency_ns: u64 = 0,
    /// Model an uninterruptible disk (`D` state): cancelling a pending disk op
    /// reports failure without removing, expediting, performing or delivering
    /// the target. The target stays pending until its original deadline.
    uncancellable_disk: bool = false,
    /// Random jitter added to each completion's deadline. 0 disables.
    completion_jitter_ns: u64 = 0,
    /// Inclusive min/max logical-tick delay for reset CQEs generated by
    /// `closeSocket` when it wakes parked recv operations. Defaults to
    /// zero, preserving the strict model.
    delayed_close_cqe_min_ticks: u32 = 0,
    delayed_close_cqe_max_ticks: u32 = 0,
    /// Inclusive min/max logical-tick delay for every scheduled CQE.
    /// Tests use this to make same-time completions arrive on later
    /// ticks without advancing simulated nanoseconds.
    cqe_reorder_window_ticks_min: u32 = 0,
    cqe_reorder_window_ticks_max: u32 = 0,
};

/// How much of its freedom the simulated kernel uses. Everything here is
/// behaviour that the contract allows, so correct code must survive any
/// setting. All values are probabilities unless they say otherwise.
pub const Hostility = struct {
    /// Hold a completion back for up to `max_delay_ticks` ticks.
    delay: f32 = 0,
    max_delay_ticks: u32 = 3,
    /// Do the work of an operation just before its callback instead of at
    /// the submit, so that data arrives in a buffer late.
    late_effect: f32 = 0,
    /// Transfer less than possible on a stream socket.
    short_stream: f32 = 0,
    /// End a connection in order, instead of with a reset.
    orderly_close: f32 = 0,
    /// Transfer less than possible on a file.
    short_file: f32 = 0,
    /// Let an operation succeed that could have been canceled.
    cancel_loses: f32 = 0,
    /// Run a callback inside `closeSocket`, `cancel`, `connect` or a copy
    /// session operation, as the readiness-based backends do.
    inline_callback: f32 = 0,
    /// Fail a submit with `error.SubmissionQueueFull`.
    submit_failure: f32 = 0,
    /// Fail an operation with an error that its system call can return.
    spurious_error: f32 = 0,
    /// Lose, or duplicate, a datagram.
    datagram_loss: f32 = 0,
    /// Give a new descriptor the lowest number that was closed before, as
    /// the kernel does. Otherwise it gets a number that was never used, and
    /// then `SimIO` notices when somebody still uses the old one.
    fd_reuse: f32 = 0,

    /// A tidy kernel, for tests that check the exact behaviour of `SimIO`.
    pub const none: Hostility = .{};

    /// Never prevents progress, so it is the default.
    pub const standard: Hostility = .{
        .delay = 0.25,
        .late_effect = 0.5,
        .short_stream = 0.2,
        .orderly_close = 0.5,
        .short_file = 0.05,
        .cancel_loses = 0.5,
        .inline_callback = 0.2,
        .fd_reuse = 0.5,
    };

    /// Also fails operations. Only for simulations that check safety, or
    /// that expect the code under test to try again.
    pub const severe: Hostility = blk: {
        var h = standard;
        h.delay = 0.5;
        h.max_delay_ticks = 8;
        h.submit_failure = 0.02;
        h.spurious_error = 0.02;
        h.datagram_loss = 0.1;
        h.fd_reuse = 1;
        break :blk h;
    };
};

/// Scripted fault for one fd, so a test can break one torrent's disk while
/// the others stay healthy. `FaultConfig` probabilities apply to every fd.
pub const FdFault = struct {
    read: ?anyerror = null,
    write: ?anyerror = null,
    fsync: ?anyerror = null,
    /// A write transfers at most this many bytes.
    max_write: usize = std.math.maxInt(usize),
    /// The fault heals after this many failed ops.
    remaining: u32 = std.math.maxInt(u32),
    /// Number of ops that have failed so far.
    hits: u32 = 0,
};

/// Optional per-file service model used by disk-scheduler simulation tests.
/// When configured together with a `setDiskQueue` worker pool, read/write/fsync
/// completions are scheduled on the earliest available worker with the service
/// time below. Files without a profile keep the legacy latency/fault model.
pub const DiskProfile = struct {
    queue_id: u16 = 0,
    read_ns: u64 = 0,
    write_ns: u64 = 0,
    fsync_ns: u64 = 0,
};

pub const max_disk_queues: usize = 64;

const DiskQueue = struct {
    workers: []u64 = &.{},

    fn deinit(self: *DiskQueue, allocator: std.mem.Allocator) void {
        if (self.workers.len > 0) allocator.free(self.workers);
        self.workers = &.{};
    }
};

pub const Config = struct {
    /// Limit on operations in flight, including parked ones. Submissions past this
    /// capacity fail with `error.PendingQueueFull`.
    pending_capacity: u32 = 4096,
    /// Number of socket slots in the pool. Each `createSocketpair` consumes
    /// two slots. Submissions past this capacity fail with
    /// `error.SocketCapacityExhausted`.
    socket_capacity: u32 = 64,
    /// Per-socket recv-queue ring buffer size in bytes. A `send` writes
    /// into the partner's queue; the partner's `recv` consumes from it.
    /// Sized to comfortably hold a couple of BitTorrent block-sized
    /// payloads (16 KiB blocks) without queueing pressure.
    recv_queue_capacity_bytes: u32 = 64 * 1024,
    /// Seed for the deterministic PRNG. Tests should derive this from a
    /// per-test seed and print it on failure.
    seed: u64 = 0,
    faults: FaultConfig = .{},
    hostility: Hostility = .standard,
    /// Cap on ops processed per `tick(...)` call. Models real io_uring's
    /// batched CQE behaviour (the kernel returns to userspace after a
    /// finite batch even if more CQEs are ready). Lets the EventLoop's
    /// periodic policy passes (processHashResults, tryAssignPieces,
    /// checkPeerTimeouts, etc.) interleave with I/O completions instead
    /// of starving inside a tight callback chain. BUGGIFY tests lower
    /// this so the work spans more ticks and faults can land on
    /// in-flight ops.
    max_ops_per_tick: u32 = 4096,
    /// The space that each file takes, as `statx` reports it, in units of 512 bytes.
    file_blocks: u64 = 0,
};

// ── Pending entry ─────────────────────────────────────────
//
// A pending entry is a (deadline, ready tick, sequence, completion,
// result) tuple in the min-heap. `ready_tick` lets fault-injection hold a
// CQE after its simulated time deadline has arrived. `seq` breaks ties
// between completions sharing a deadline and ready tick — assigning
// sequence numbers from a seeded PRNG produces a deterministic but
// order-stressing schedule.
//
// `result` is the result to deliver when the entry pops. If it is null, the
// work is still to be done, and `perform` produces the result at that point.

const Pending = struct {
    deadline_ns: u64,
    ready_tick: u64,
    seq: u64,
    completion: *Completion,
    result: ?Result,
};

fn pendingLess(_: void, a: Pending, b: Pending) std.math.Order {
    if (a.deadline_ns != b.deadline_ns) return std.math.order(a.deadline_ns, b.deadline_ns);
    if (a.ready_tick != b.ready_tick) return std.math.order(a.ready_tick, b.ready_tick);
    return std.math.order(a.seq, b.seq);
}

// ── Recv ring buffer ──────────────────────────────────────

const RecvQueue = struct {
    buf: []u8 = &.{},
    head: u32 = 0,
    tail: u32 = 0,
    count: u32 = 0,

    fn append(self: *RecvQueue, data: []const u8) usize {
        const cap: usize = self.buf.len;
        assert(self.count <= cap);
        const space: usize = cap - self.count;
        const n: usize = @min(space, data.len);
        var copied: usize = 0;
        while (copied < n) {
            const remaining = n - copied;
            const tail_to_end = cap - self.tail;
            const chunk = @min(remaining, tail_to_end);
            assert(chunk > 0);
            @memcpy(self.buf[self.tail..][0..chunk], data[copied..][0..chunk]);
            copied += chunk;
            self.tail = @intCast((@as(usize, self.tail) + chunk) % cap);
        }
        self.count += @intCast(n);
        assert(self.count <= cap);
        return n;
    }

    fn consume(self: *RecvQueue, dst: []u8) usize {
        const cap: usize = self.buf.len;
        assert(self.count <= cap);
        const n: usize = @min(self.count, dst.len);
        var copied: usize = 0;
        while (copied < n) {
            const remaining = n - copied;
            const head_to_end = cap - self.head;
            const chunk = @min(remaining, head_to_end);
            assert(chunk > 0);
            @memcpy(dst[copied..][0..chunk], self.buf[self.head..][0..chunk]);
            copied += chunk;
            self.head = @intCast((@as(usize, self.head) + chunk) % cap);
        }
        self.count -= @intCast(n);
        return n;
    }

    fn reset(self: *RecvQueue) void {
        self.head = 0;
        self.tail = 0;
        self.count = 0;
    }
};

// ── Sim socket slot ───────────────────────────────────────

pub const SimSocket = struct {
    in_use: bool = false,
    closed: bool = false,
    datagram: bool = false,
    listening: bool = false,
    fd: posix.fd_t = -1,
    /// Slot index of the partner; `sentinel_index` when not paired.
    partner_index: u32 = sentinel_index,
    /// Free-list link when the slot is in the free pool. `sentinel_index`
    /// while the slot is in use.
    next_free: u32 = sentinel_index,
    /// The recv or recvmsg in flight on this socket. At most one.
    receiver: ?*Completion = null,
    /// Number of sends that wait for space in the partner's queue.
    parked_sends: u32 = 0,
    recv_queue: RecvQueue = .{},
    /// How the connection ends once `recv_queue` is empty and the partner
    /// has closed: with an error, or with an orderly end of stream.
    reset: bool = true,

    // Addressed sockets (`bind` / `listen` / `connect`).
    local: ?net.Address = null,
    remote: ?net.Address = null,
    datagrams: std.ArrayListUnmanaged(Datagram) = .empty,
    /// A datagram reached a port that nobody listens on.
    refused: bool = false,
    /// Slots of connections that no accept has taken yet.
    backlog: std.ArrayListUnmanaged(u32) = .empty,
    acceptor: ?*Completion = null,
};

const Datagram = struct {
    from: net.Address,
    bytes: []u8,
};

const SimPipeEndpointKind = enum {
    read,
    write,
};

const SimPipeEndpoint = struct {
    pipe: *SimPipe,
    kind: SimPipeEndpointKind,
};

const SimPipe = struct {
    read_fd: posix.fd_t,
    write_fd: posix.fd_t,
    read_closed: bool = false,
    write_closed: bool = false,
    buffer: std.ArrayListUnmanaged(u8) = .empty,

    fn deinit(self: *SimPipe, allocator: std.mem.Allocator) void {
        self.buffer.deinit(allocator);
    }
};

// ── Constants ─────────────────────────────────────────────

/// First descriptor that `SimIO` hands out. It is larger than any descriptor
/// the test process is likely to have open. Numbers are never used twice, so
/// a descriptor that is used after it was closed can be recognised.
/// The simulated kernels of this thread. Each hands out its own range of
/// descriptors, so a number shows whose it is.
threadlocal var kernels: [16]struct { used: bool = false, io: ?*SimIO = null } = @splat(.{});
const fds_per_sim: posix.fd_t = 1_000_000;
/// Above every number that the real kernel hands out.
const first_sim_fd: posix.fd_t = 10_000_000;

fn takeLiveIndex() ?usize {
    for (&kernels, 0..) |*entry, i| {
        if (entry.used) continue;
        entry.* = .{ .used = true };
        return i;
    }
    return null; // too many to watch
}

/// Called for every descriptor that is closed without the IO backend, for
/// example by `File.close`. Returns true if the descriptor was simulated.
fn closedOutside(fd: posix.fd_t) bool {
    for (&kernels) |*entry| {
        const io = entry.io orelse continue;
        io.checkUnused(fd, null);
        if (!io.open_fds.contains(fd)) continue;
        io.endFd(fd);
        return true;
    }
    return false;
}

/// Local ports for sockets that did not ask for one.
const first_ephemeral_port: u16 = 40_000;

// ── Sim file state (durability model) ─────────────────────
//
// Two byte-level layers per fd:
//
//   - `durable`: bytes that have been fsynced. Survives `crash()`.
//   - `pending`: bytes accepted by `write` but not yet fsynced. Dropped
//     by `crash()`.
//   - `pending_len`: file length metadata accepted by `write`,
//     `truncate`, or `fallocate` but not yet fsynced. Dropped by
//     `crash()`.
//   - `pending_dirty`: bit-per-byte mask. Bit `i` set means `pending[i]`
//     is an overlay (returned by reads in preference to `durable[i]`);
//     clear means `durable[i]` wins.
//
// `read` returns `durable[i]` when `pending_dirty[i] == 0` and
// `pending[i]` when `pending_dirty[i] == 1`. `fsync` copies each set bit
// from `pending` into `durable` (resizing `durable` to `pending_len` when
// file length metadata is dirty) then clears those bits. `crash()` clears
// all bits and resets `pending_len`.
//
//   - `lost`: bytes whose fsync failed. Linux marks such pages clean, so
//     they can still be read but a later fsync does not write them, and
//     reports success. Writing them again is the only way to save them.
//
// All these buffers grow as needed when a `write` extends past their
// current length; bytes added by growth are zeroed and marked
// non-dirty (pending bits clear).
pub const SimFile = struct {
    durable: std.ArrayListUnmanaged(u8) = .empty,
    pending: std.ArrayListUnmanaged(u8) = .empty,
    pending_len: ?usize = null,
    pending_dirty: std.DynamicBitSetUnmanaged = .{},
    lost: std.DynamicBitSetUnmanaged = .{},
    /// Virtual mount device identity reported by `statx`, encoded as
    /// `(major << 32) | minor`. Null leaves the default device 0.
    device: ?u64 = null,
    /// Rich storage topology reported by `fileStorageDevice`. `setFileDevice`
    /// installs `StorageDevice.single(d)`; `setFileStorageDevice` installs an
    /// arbitrary mergerfs or multi-device pool descriptor.
    storage_device: ?StorageDevice = null,

    pub fn deinit(self: *SimFile, allocator: std.mem.Allocator) void {
        self.lost.deinit(allocator);
        self.durable.deinit(allocator);
        self.pending.deinit(allocator);
        self.pending_dirty.deinit(allocator);
    }

    const Mask = std.DynamicBitSetUnmanaged.MaskInt;
    const mask_bits = @bitSizeOf(Mask);

    fn masksOf(set: std.DynamicBitSetUnmanaged) []Mask {
        return set.masks[0 .. std.math.divCeil(usize, set.bit_length, mask_bits) catch unreachable];
    }

    /// Copy the bytes `start` to `stop` of `from` whose bit in `mask` is set.
    /// The mask has the bits of word `word`, and `to` begins at `start`.
    fn copyMarked(mask: Mask, word: usize, start: usize, stop: usize, from: []const u8, to: []u8) void {
        if (mask == 0) return;
        if (mask == std.math.maxInt(Mask)) return @memcpy(to[0 .. stop - start], from[start..stop]);
        for (start..stop) |i| {
            if (mask >> @intCast(i - word * mask_bits) & 1 == 1) to[i - start] = from[i];
        }
    }

    /// Length the union (durable + pending overlay) claims. Equals
    /// pending metadata length when present, otherwise durable length.
    pub fn visibleLen(self: *const SimFile) usize {
        return self.pending_len orelse self.durable.items.len;
    }

    /// Grow `pending` and `pending_dirty` so they cover at least `n`
    /// bytes. Newly-grown bytes are zeroed and marked clean.
    fn ensurePending(
        self: *SimFile,
        allocator: std.mem.Allocator,
        n: usize,
    ) !void {
        if (self.pending.items.len < n) {
            const old_len = self.pending.items.len;
            try self.pending.resize(allocator, n);
            @memset(self.pending.items[old_len..], 0);
        }
        if (self.pending_dirty.bit_length < n) {
            try self.pending_dirty.resize(allocator, n, false);
        }
        if (self.lost.bit_length < n) try self.lost.resize(allocator, n, false);
    }

    fn markPendingLen(self: *SimFile, len: usize) void {
        self.pending_len = len;
    }

    fn extendPendingLen(self: *SimFile, len: usize) void {
        self.pending_len = @max(self.pending_len orelse self.durable.items.len, len);
    }

    fn markDirtyRange(self: *SimFile, start: usize, end: usize) void {
        self.pending_dirty.setRangeValue(.{ .start = start, .end = end }, true);
        self.lost.setRangeValue(.{ .start = start, .end = end }, false);
    }

    /// An fsync failed: nothing written so far will reach the disk.
    fn losePending(self: *SimFile) void {
        self.lost.setUnion(self.pending_dirty);
    }

    /// Forget the lost bytes, which only the page cache still holds.
    fn dropLost(self: *SimFile) void {
        for (masksOf(self.pending_dirty), masksOf(self.lost)) |*dirty, lost| dirty.* &= ~lost;
        self.lost.unsetAll();
    }

    fn writePendingBytes(
        self: *SimFile,
        allocator: std.mem.Allocator,
        off: usize,
        bytes: []const u8,
    ) !void {
        const end = off + bytes.len;
        try self.ensurePending(allocator, end);
        self.extendPendingLen(end);
        @memcpy(self.pending.items[off..end], bytes);
        self.markDirtyRange(off, end);
    }

    fn fillPendingBytes(
        self: *SimFile,
        allocator: std.mem.Allocator,
        off: usize,
        len: usize,
        byte: u8,
        keep_size: bool,
    ) !void {
        const visible_before = self.visibleLen();
        const end = off + len;
        if (!keep_size) self.extendPendingLen(end);

        const dirty_end = if (keep_size) @min(end, visible_before) else end;
        if (off >= dirty_end) return;

        try self.ensurePending(allocator, dirty_end);
        @memset(self.pending.items[off..dirty_end], byte);
        self.markDirtyRange(off, dirty_end);
    }

    /// Read the union of durable+pending into `dst`, starting at file
    /// offset `off`. Returns the number of bytes written into `dst`.
    /// Bytes past the visible length read as zero, mirroring real
    /// pread behaviour against a sparse file (we treat unwritten
    /// regions as zero-filled, matching what mmap or a fresh
    /// fallocate'd file would expose).
    pub fn readUnion(self: *const SimFile, off: usize, dst: []u8) usize {
        const visible = self.visibleLen();
        if (off >= visible) return 0;
        const available: usize = visible - off;
        const n: usize = @min(dst.len, available);

        const wanted = dst[0..n];
        const durable = self.durable.items[@min(off, self.durable.items.len)..];
        const from_durable = @min(n, durable.len);
        @memcpy(wanted[0..from_durable], durable[0..from_durable]);
        @memset(wanted[from_durable..], 0);

        const dirty = masksOf(self.pending_dirty);
        var at = off;
        const end = @min(off + n, self.pending_dirty.bit_length);
        while (at < end) {
            const word = at / mask_bits;
            const stop = @min((word + 1) * mask_bits, end);
            copyMarked(dirty[word], word, at, stop, self.pending.items, wanted[at - off ..]);
            at = stop;
        }
        return n;
    }

    /// Promote pending length metadata and every dirty byte into
    /// `durable`, then clear the dirty mask. After the call, `pending`
    /// retains its buffer (so the next write doesn't have to grow from
    /// zero) but no bit in `pending_dirty` is set.
    fn promotePending(
        self: *SimFile,
        allocator: std.mem.Allocator,
    ) !void {
        const target_len = self.pending_len orelse self.durable.items.len;
        const dirty = masksOf(self.pending_dirty);
        const lost = masksOf(self.lost);
        var need = target_len;

        // Grow durable to cover the highest dirty bit, if any.
        var word = dirty.len;
        while (word > 0) {
            word -= 1;
            const saved = dirty[word] & ~lost[word];
            if (saved == 0) continue;
            need = @max(need, (word + 1) * mask_bits - @clz(saved));
            break;
        }

        if (self.durable.items.len != need) {
            const old_len = self.durable.items.len;
            try self.durable.resize(allocator, need);
            if (need > old_len) @memset(self.durable.items[old_len..], 0);
        }

        for (dirty, lost, 0..) |*d, l, i| {
            const saved = d.* & ~l;
            if (saved == 0) continue;
            const start = i * mask_bits;
            const stop = @min(start + mask_bits, self.durable.items.len);
            copyMarked(saved, i, start, stop, self.pending.items, self.durable.items[start..]);
            d.* &= l;
        }
        self.pending_len = null;
    }

    /// Drop every dirty bit (i.e. forget all pending writes). The
    /// pending buffer is shrunk-in-place but its capacity is retained
    /// — a subsequent write reuses the allocation. Mirrors a
    /// power-loss between write CQE and fsync CQE.
    fn dropPending(self: *SimFile) void {
        self.pending_len = null;
        self.pending_dirty.unsetAll();
        self.lost.unsetAll();
        self.pending.clearRetainingCapacity();
    }
};

test "a file agrees with a model that keeps each byte by itself" {
    const Byte = struct { durable: u8 = 0, pending: ?u8 = null, lost: bool = false };
    const allocator = std.testing.allocator;
    const size = 300;
    for (0..50) |seed| {
        var prng = std.Random.DefaultPrng.init(seed);
        const random = prng.random();
        var sim_file: SimFile = .{};
        defer sim_file.deinit(allocator);
        var model: [size]Byte = @splat(.{});
        var len: usize = 0;
        var durable_len: usize = 0;
        for (0..200) |_| {
            const start = random.uintLessThan(usize, size);
            const end = random.intRangeAtMost(usize, start + 1, size);
            switch (random.enumValue(enum { write, fill, fsync, failed_fsync, drop_lost, power_failure })) {
                .write => {
                    var bytes: [size]u8 = undefined;
                    random.bytes(&bytes);
                    try sim_file.writePendingBytes(allocator, start, bytes[start..end]);
                    for (model[start..end], bytes[start..end]) |*m, b| m.* = .{ .durable = m.durable, .pending = b };
                    len = @max(len, end);
                },
                .fill => {
                    try sim_file.fillPendingBytes(allocator, start, end - start, 7, false);
                    for (model[start..end]) |*m| m.* = .{ .durable = m.durable, .pending = 7 };
                    len = @max(len, end);
                },
                .fsync => {
                    try sim_file.promotePending(allocator);
                    for (&model) |*m| if (!m.lost) {
                        m.* = .{ .durable = m.pending orelse m.durable };
                    };
                    durable_len = len;
                },
                .failed_fsync => {
                    sim_file.losePending();
                    for (&model) |*m| m.lost = m.pending != null;
                },
                .drop_lost => {
                    sim_file.dropLost();
                    for (&model) |*m| if (m.lost) {
                        m.* = .{ .durable = m.durable };
                    };
                },
                .power_failure => {
                    sim_file.dropPending();
                    for (&model) |*m| m.* = .{ .durable = m.durable };
                    len = durable_len;
                },
            }
            var bytes: [size]u8 = undefined;
            const from = random.uintLessThan(usize, size);
            const n = sim_file.readUnion(from, bytes[from..]);
            try std.testing.expectEqual(len -| from, n);
            for (model[from..][0..n], bytes[from..][0..n]) |m, b| try std.testing.expectEqual(m.pending orelse m.durable, b);
        }
    }
}

const SimFsKind = enum {
    file,
    dir,
    symlink,
};

const SimMetadata = struct {
    uid: u32 = 0,
    gid: u32 = 0,
    mode: u16,

    fn default(kind: SimFsKind) SimMetadata {
        return .{
            .uid = 0,
            .gid = 0,
            .mode = switch (kind) {
                .file => 0o644,
                .dir => 0o755,
                .symlink => 0o777,
            },
        };
    }
};

const SimCopyFileSessionState = struct {
    open: bool = false,
    poisoned: bool = false,
};

// ── SimIO ─────────────────────────────────────────────────

pub const SimIO = struct {
    allocator: std.mem.Allocator,
    rng: std.Random.DefaultPrng,
    /// How many receives were submitted.
    receives: u64 = 0,
    config: Config,
    /// Inject a backend error before the next completion dispatch.
    fail_next_tick: bool = false,
    fail_all_ticks: bool = false,

    /// Wall-time-in-nanoseconds of the simulated clock. The driver
    /// (`Simulator.step`) advances this; `tick` delivers everything due.
    now_ns: u64 = 0,
    /// Disk read operations and requested bytes seen by this backend (tests).
    disk_read_ops: u64 = 0,
    disk_read_bytes: u64 = 0,

    /// Strictly-increasing submission counter. Combined with the PRNG it
    /// becomes the heap tiebreaker.
    submit_seq: u64 = 0,

    /// Logical CQE drain tick. Incremented once per `tick` call, so
    /// tests can defer completions by event-loop iterations without
    /// advancing simulated nanoseconds.
    delivery_tick: u64 = 0,

    /// Min-heap of pending completions keyed by deadline_ns, ready_tick,
    /// then seq.
    /// Backed by a single allocation made at init.
    pending: []Pending,
    pending_len: u32 = 0,

    /// What the simulated kernel has borrowed, one entry for each operation
    /// in flight. Kept outside the test's allocator so that a test for leaks
    /// or allocation failures does not see it.
    loans: std.ArrayListUnmanaged(Loan) = .empty,
    loan_index: std.AutoHashMapUnmanaged(*Completion, u32) = .empty,
    next_serial: u64 = 1,

    /// Decides on hostile behaviour. Separate from `rng` so that the fault
    /// probabilities do not depend on the hostility.
    hostile_rng: std.Random.DefaultPrng,
    /// Number of callbacks on the stack that were started inside a submit.
    inline_depth: u32 = 0,
    resubmitting: bool = false,

    /// Re-entrancy guard for `tick`. Callbacks may submit new operations,
    /// but they may not call `tick` recursively.
    in_tick: bool = false,
    /// See `ifc.Waker`.
    woken: bool = false,

    /// Pool of socket slots. Allocated at init; never reclaimed mid-life.
    sockets: []SimSocket,
    /// Backing memory for all per-socket recv ring buffers; freed in
    /// deinit. Sized as `socket_capacity * recv_queue_capacity_bytes`.
    recv_queue_pool: []u8,
    /// Head of the free-list of unallocated socket slots.
    free_socket_head: u32 = sentinel_index,

    /// Which slot belongs to a descriptor.
    fd_slots: std.AutoHashMapUnmanaged(posix.fd_t, u32) = .empty,
    /// Descriptors handed out by `socket`, `accept` and `openat` that were
    /// not closed yet, with the operation that made them.
    open_fds: std.AutoArrayHashMapUnmanaged(posix.fd_t, OpenFd) = .empty,
    /// Descriptors of the real kernel that the code under test polls, such as
    /// an eventfd. `closeSocket` really closes them.
    real_fds: std.AutoHashMapUnmanaged(posix.fd_t, void) = .empty,
    next_fd: posix.fd_t,
    first_fd: posix.fd_t,
    /// Position in `kernels`.
    live_index: ?usize,
    next_port: u16 = first_ephemeral_port,
    /// Once a simulation has a listener, addresses are taken seriously: a
    /// connect to an address without a listener is refused.
    has_network: bool = false,

    /// Synthetic pipes used by MoveJob's file -> pipe -> file splice
    /// fallback. These are not socket-pool entries; they exist only so
    /// SimIO can model byte movement through `splice` without touching
    /// the host kernel.
    pipe_endpoints: std.AutoHashMap(posix.fd_t, SimPipeEndpoint),
    pipe_states: std.ArrayListUnmanaged(*SimPipe) = .empty,

    /// Optional per-fd file state, populated by `setFileBytes` (seed)
    /// and by subsequent `write` / `fsync` ops (durability model). When
    /// a `read` op targets a registered fd, SimIO returns the union of
    /// `durable` overlaid with `pending` (most-recent byte wins) instead
    /// of the default zero-byte success.
    ///
    /// Used by recheck/disk tests *and* by durability-aware tests that
    /// model the kernel's pagecache barrier:
    ///   * `write(buf, offset)` extends `pending` (sized to cover
    ///     offset+len) and marks the affected bytes dirty.
    ///   * `fsync` (success path) promotes the dirty pending region
    ///     into `durable` and clears the dirty mask.
    ///   * `crash()` drops every fd's pending bytes, leaving only
    ///     durable. Models a power-loss between write CQE and fsync
    ///     CQE.
    ///
    /// The map is empty by default; production data-path reads against
    /// fds that were never seeded or written still hit the legacy
    /// zero-byte path.
    ///
    /// Tradeoff: flat `ArrayListUnmanaged(u8)` per layer plus a
    /// `pending_dirty` bit-per-byte mask. Simpler than a sparse-extent
    /// representation and good enough for the test piece sizes (KB to a
    /// few MB). If a future test wants to model a multi-GB sparse file
    /// the storage shape can switch to extents without changing the
    /// public API. Bytes are owned by SimIO (`setFileBytes` copies); the
    /// caller may free its source slice immediately after the call.
    file_state: std.AutoHashMap(posix.fd_t, SimFile),
    fd_faults: std.AutoHashMapUnmanaged(posix.fd_t, FdFault) = .empty,
    /// Descriptors whose pending disk operations ignore cancellation.
    uncancellable_fds: std.AutoHashMapUnmanaged(posix.fd_t, void) = .empty,
    /// Bounded service-capacity queues and per-file profiles for scheduler tests.
    disk_queues: [max_disk_queues]DiskQueue = @splat(.{}),
    fd_disk_profiles: std.AutoHashMapUnmanaged(posix.fd_t, DiskProfile) = .empty,

    /// Minimal virtual namespace for fd-relative directory ops. Keys are
    /// normalized path strings owned by SimIO; fd handles opened through
    /// `openat` store an owned copy in `fd_paths`.
    fs_nodes: std.StringHashMapUnmanaged(SimFsKind) = .{},
    fs_metadata: std.StringHashMapUnmanaged(SimMetadata) = .{},
    path_file_state: std.StringHashMapUnmanaged(SimFile) = .{},
    fd_paths: std.AutoHashMap(posix.fd_t, []u8),
    fd_dir_offsets: std.AutoHashMap(posix.fd_t, usize),
    closed_fds: std.AutoHashMap(posix.fd_t, void),

    /// FIFO of pre-prepared fds returned by future `socket()` calls.
    /// Each `socket` submission consumes one entry; if the queue is
    /// empty the op falls back to `nextSyntheticFd()`.
    ///
    /// Lets tests script "next call to `io.socket()` returns this
    /// specific fd" — used by AsyncMetadataFetchOf(SimIO) happy-path
    /// tests to wire the fetcher to a `createSocketpair` half whose
    /// recv queue has been pre-loaded with scripted protocol responses.
    prepared_socket_fds: std.ArrayList(posix.fd_t) = .empty,

    /// Optional pre-tick hook invoked at the top of every `tick` call
    /// (after the re-entrancy guard, before any completions are
    /// delivered). Lets BUGGIFY harnesses inject `injectRandomFault`
    /// rolls into the same drain loops that the system-under-test
    /// runs internally — `PieceStore.writePiece`, `sync`, `init` all
    /// own their own `while (pending > 0) try io.tick(1)` loops, so
    /// the only way to mutate an in-flight op's result mid-method is
    /// from inside `tick` itself.
    ///
    /// The hook may call `injectRandomFault`, log, or examine
    /// `self.pending_len`, but MUST NOT call `tick` recursively.
    pre_tick_hook: ?*const fn (sim: *SimIO, ctx: ?*anyopaque) void = null,
    pre_tick_ctx: ?*anyopaque = null,
    /// This machine has no other addresses and interfaces than those of
    /// loopback. Use `setVpnDown` so existing binds follow the change.
    vpn_down: bool = false,

    const OpenFd = struct {
        made_by: std.meta.Tag(Operation),
        datagram: bool = false,
        device: enum { none, loopback, vpn, removed } = .none,
    };

    /// Removing an interface invalidates its existing binds, even when the
    /// same name comes back before the daemon next checks its listeners.
    pub fn setVpnDown(self: *SimIO, down: bool) void {
        self.vpn_down = down;
        if (!down) return;
        for (self.open_fds.values()) |*info| {
            if (info.device == .vpn) info.device = .removed;
        }
    }

    pub fn hasLostDevice(self: *const SimIO, fd: posix.fd_t) bool {
        return self.open_fds.get(fd).?.device == .removed;
    }

    const loan_allocator = std.heap.page_allocator;

    pub fn init(allocator: std.mem.Allocator, config: Config) !SimIO {
        const slots = try allocator.alloc(Pending, config.pending_capacity);
        errdefer allocator.free(slots);

        const sockets = try allocator.alloc(SimSocket, config.socket_capacity);
        errdefer allocator.free(sockets);

        const queue_total: usize = @as(usize, config.socket_capacity) * config.recv_queue_capacity_bytes;
        // `alloc` and `free` fill the memory in a debug build. That takes long
        // and makes all of it resident, but most sockets hold little.
        const queue_buf = (allocator.rawAlloc(queue_total, .@"1", @returnAddress()) orelse return error.OutOfMemory)[0..queue_total];
        errdefer allocator.rawFree(queue_buf, .@"1", @returnAddress());

        // Build the free list by linking slot i → slot i-1 → ...; the
        // head is the highest index so allocations come out in descending
        // order. The order doesn't matter for correctness.
        var i: u32 = 0;
        var head: u32 = sentinel_index;
        while (i < config.socket_capacity) : (i += 1) {
            const offset: usize = @as(usize, i) * config.recv_queue_capacity_bytes;
            sockets[i] = .{
                .in_use = false,
                .closed = false,
                .partner_index = sentinel_index,
                .next_free = head,
                .recv_queue = .{
                    .buf = queue_buf[offset..][0..config.recv_queue_capacity_bytes],
                },
            };
            head = i;
        }

        const live_index = takeLiveIndex();
        const own_fds = first_sim_fd + fds_per_sim * @as(posix.fd_t, @intCast(live_index orelse kernels.len));
        if (builtin.is_test) posix.close_observer = closedOutside;

        var self = SimIO{
            .allocator = allocator,
            .next_fd = own_fds,
            .first_fd = own_fds,
            .live_index = live_index,
            .rng = std.Random.DefaultPrng.init(config.seed),
            .hostile_rng = std.Random.DefaultPrng.init(config.seed ^ 0x9e37_79b9_7f4a_7c15),
            .config = config,
            .pending = slots,
            .sockets = sockets,
            .recv_queue_pool = queue_buf,
            .free_socket_head = head,
            .pipe_endpoints = std.AutoHashMap(posix.fd_t, SimPipeEndpoint).init(allocator),
            .file_state = std.AutoHashMap(posix.fd_t, SimFile).init(allocator),
            .fd_paths = std.AutoHashMap(posix.fd_t, []u8).init(allocator),
            .fd_dir_offsets = std.AutoHashMap(posix.fd_t, usize).init(allocator),
            .closed_fds = std.AutoHashMap(posix.fd_t, void).init(allocator),
        };
        errdefer self.deinit();

        try self.putFsNode(".", .dir);
        try self.putFsNode("/", .dir);
        return self;
    }

    /// Everything must have been returned by now. A kernel may go on writing
    /// for a moment after its ring was closed, so the owner has to end all
    /// operations (contract item 9) before it frees their memory.
    pub fn deinit(self: *SimIO) void {
        self.checkNothingLent();
        if (self.live_index) |i| kernels[i] = .{};
        self.loans.deinit(loan_allocator);
        self.loan_index.deinit(loan_allocator);
        self.fd_slots.deinit(self.allocator);
        self.open_fds.deinit(self.allocator);
        for (self.sockets) |*sock| {
            clearDatagrams(self.allocator, sock);
            sock.datagrams.deinit(self.allocator);
            sock.backlog.deinit(self.allocator);
        }
        var it = self.file_state.iterator();
        while (it.next()) |entry| entry.value_ptr.deinit(self.allocator);
        self.file_state.deinit();
        self.fd_faults.deinit(self.allocator);
        self.uncancellable_fds.deinit(self.allocator);
        for (&self.disk_queues) |*queue| queue.deinit(self.allocator);
        self.fd_disk_profiles.deinit(self.allocator);
        var path_file_it = self.path_file_state.iterator();
        while (path_file_it.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
            entry.value_ptr.deinit(self.allocator);
        }
        self.path_file_state.deinit(self.allocator);
        var meta_it = self.fs_metadata.iterator();
        while (meta_it.next()) |entry| self.allocator.free(entry.key_ptr.*);
        self.fs_metadata.deinit(self.allocator);
        var node_it = self.fs_nodes.iterator();
        while (node_it.next()) |entry| self.allocator.free(entry.key_ptr.*);
        self.fs_nodes.deinit(self.allocator);
        var fd_it = self.fd_paths.iterator();
        while (fd_it.next()) |entry| self.allocator.free(entry.value_ptr.*);
        self.fd_paths.deinit();
        self.fd_dir_offsets.deinit();
        self.closed_fds.deinit();
        self.real_fds.deinit(self.allocator);
        for (self.pipe_states.items) |pipe| {
            pipe.deinit(self.allocator);
            self.allocator.destroy(pipe);
        }
        self.pipe_states.deinit(self.allocator);
        self.pipe_endpoints.deinit();
        self.prepared_socket_fds.deinit(self.allocator);
        self.allocator.free(self.pending);
        self.allocator.rawFree(self.recv_queue_pool, .@"1", @returnAddress());
        self.allocator.free(self.sockets);
        self.* = undefined;
    }

    /// Panic if any completion or buffer is still lent to the kernel.
    pub fn checkNothingLent(self: *const SimIO) void {
        if (self.loans.items.len == 0) return;
        for (self.loans.items) |*loan| {
            printReport("still in flight: {f}\n", .{loan});
            loan.printCallback();
        }
        std.debug.panic("IO contract broken: {d} operations are still in flight at the end of the simulation", .{self.loans.items.len});
    }

    /// Panic if any completion, buffer or descriptor was not given back. For
    /// the end of a simulation, once the code under test is gone. Socketpair
    /// halves do not count unless they went through `socket`.
    pub fn checkAllReturned(self: *const SimIO) void {
        self.checkNothingLent();
        if (self.open_fds.count() == 0) return;
        for (self.open_fds.keys(), self.open_fds.values()) |fd, info| {
            printReport("never closed: fd {d}, made by {t}\n", .{ fd, info.made_by });
        }
        std.debug.panic("{d} descriptors were never closed", .{self.open_fds.count()});
    }

    /// End every operation in flight and run the callbacks, for the end of a
    /// test whose operations belong to the test itself. Code under test has
    /// to end its own operations, so do not use this to clean up after it.
    pub fn endAll(self: *SimIO) !void {
        for (0..1000) |_| {
            if (self.loans.items.len == 0) return;
            var i = self.loans.items.len;
            while (i > 0) : (i -= 1) {
                _ = self.tryCancel(self.loans.items[i - 1].completion);
            }
            try self.advance(std.time.ns_per_s);
        }
        printReport("callbacks keep submitting new operations\n", .{});
        self.checkNothingLent();
    }

    /// Seed durable byte content for `fd`. Subsequent `read` submissions
    /// on `fd` see these bytes overlaid with any pending (un-fsynced)
    /// writes. Used by recheck/disk tests that need the read result to
    /// reflect "what's on disk" rather than always returning zero.
    ///
    /// SimIO copies `bytes` into an owned buffer, so the caller may free
    /// or reuse its slice immediately. (This differs from the original
    /// no-copy contract; the new durability model needs to own + grow
    /// the byte storage, so the slice can no longer be aliased.)
    ///
    /// Calling twice with the same fd replaces the durable layer and
    /// drops any pending bytes.
    pub fn setFileBytes(self: *SimIO, fd: posix.fd_t, bytes: []const u8) !void {
        _ = self.closed_fds.remove(fd);
        const sf = try self.getOrPutFileStateForFd(fd);
        try self.resetFileBytes(sf, bytes);
    }

    /// Configure a bounded simulated disk service queue. `parallelism` is the
    /// number of independent workers; each file operation occupies the worker
    /// that becomes available earliest.
    pub fn setDiskQueue(self: *SimIO, queue_id: u16, parallelism: u16) !void {
        if (queue_id >= max_disk_queues or parallelism == 0) return error.InvalidDiskQueue;
        const queue = &self.disk_queues[queue_id];
        if (queue.workers.len == parallelism) {
            @memset(queue.workers, 0);
            return;
        }
        const workers = try self.allocator.alloc(u64, parallelism);
        @memset(workers, 0);
        if (queue.workers.len > 0) self.allocator.free(queue.workers);
        queue.workers = workers;
    }

    /// Attach a service profile to `fd`. `fd` may be a synthetic descriptor
    /// registered through `setFileBytes` as well as one opened by `openat`.
    pub fn setFileDiskProfile(self: *SimIO, fd: posix.fd_t, profile: DiskProfile) !void {
        if (profile.queue_id >= max_disk_queues) return error.InvalidDiskQueue;
        try self.fd_disk_profiles.put(self.allocator, fd, profile);
    }

    fn fileOpDelay(self: *SimIO, fd: posix.fd_t, kind: enum { read, write, fsync }, fallback_ns: u64) u64 {
        const profile = self.fd_disk_profiles.get(fd) orelse return fallback_ns;
        const queue = &self.disk_queues[profile.queue_id];
        if (queue.workers.len == 0) return fallback_ns;
        const service_ns = switch (kind) {
            .read => profile.read_ns,
            .write => profile.write_ns,
            .fsync => profile.fsync_ns,
        };
        var best: usize = 0;
        for (queue.workers[1..], 1..) |available, i| {
            if (available < queue.workers[best]) best = i;
        }
        const start = @max(self.now_ns, queue.workers[best]);
        const finish = start +| service_ns;
        queue.workers[best] = finish;
        return finish - self.now_ns;
    }

    /// Set the virtual device identity that `statx` reports for `fd`'s file.
    /// Null leaves the default device 0. Also installs the matching single
    /// `StorageDevice`.
    pub fn setFileDevice(self: *SimIO, fd: posix.fd_t, device: ?u64) !void {
        const sf = try self.getOrPutFileStateForFd(fd);
        sf.device = device;
        sf.storage_device = if (device) |d| StorageDevice.single(d) else null;
    }

    /// Set the rich storage topology reported by `fileStorageDevice` and the
    /// mount identity (`storage_device.mount`) that `statx` reports.
    pub fn setFileStorageDevice(self: *SimIO, fd: posix.fd_t, device: ?StorageDevice) !void {
        const sf = try self.getOrPutFileStateForFd(fd);
        sf.storage_device = device;
        sf.device = if (device) |d| d.mount else null;
    }

    /// The configured virtual device identity of `fd`'s file, or null when
    /// none is configured or the descriptor is not known to the simulator.
    /// Never touches the host kernel.
    pub fn fileDevice(self: *const SimIO, fd: posix.fd_t) ?u64 {
        if (self.closed_fds.contains(fd)) return null;
        if (self.fd_paths.get(fd)) |path| {
            const sf = self.path_file_state.get(path) orelse return null;
            return sf.device;
        }
        const sf = self.file_state.get(fd) orelse return null;
        return sf.device;
    }

    /// The configured rich storage topology of `fd`'s file, or null when
    /// none is configured or the descriptor is not known to the simulator.
    /// Never touches the host kernel.
    pub fn fileStorageDevice(self: *const SimIO, fd: posix.fd_t) ?StorageDevice {
        if (self.closed_fds.contains(fd)) return null;
        if (self.fd_paths.get(fd)) |path| {
            const sf = self.path_file_state.get(path) orelse return null;
            return sf.storage_device;
        }
        const sf = self.file_state.get(fd) orelse return null;
        return sf.storage_device;
    }

    /// The simulated `statx` view of a descriptor that SimIO itself opened
    /// or tracks, or null when the descriptor belongs to the host kernel.
    pub fn fileStatx(self: *const SimIO, fd: posix.fd_t) ?linux.Statx {
        if (self.closed_fds.contains(fd)) return null;
        var info = std.mem.zeroes(linux.Statx);
        info.mask = linux.STATX.BASIC_STATS;
        info.blksize = 4096;
        info.nlink = 1;
        info.blocks = self.config.file_blocks;
        if (self.fd_paths.get(fd)) |path| {
            const kind = self.fs_nodes.get(path) orelse return null;
            const metadata = self.fs_metadata.get(path) orelse SimMetadata.default(kind);
            info.uid = metadata.uid;
            info.gid = metadata.gid;
            info.mode = switch (kind) {
                .file => linux.S.IFREG | metadata.mode,
                .dir => linux.S.IFDIR | metadata.mode,
                .symlink => linux.S.IFLNK | metadata.mode,
            };
            info.ino = std.hash.Wyhash.hash(0, path);
            const file_state = self.path_file_state.get(path);
            info.size = if (kind == .file)
                @intCast(if (file_state) |sf| sf.visibleLen() else 0)
            else
                0;
            if (file_state) |sf| setStatxDevice(&info, sf.device);
            return info;
        }
        const sf = self.file_state.get(fd) orelse return null;
        info.mode = linux.S.IFREG | 0o644;
        info.ino = @as(u64, @intCast(@max(0, @as(i64, fd)))) +% 1;
        info.size = @intCast(sf.pending_len orelse sf.durable.items.len);
        setStatxDevice(&info, sf.device);
        return info;
    }

    /// Install a file the simulated kernel exposes by absolute path, such
    /// as a network interface's current index or link state in sysfs.
    pub fn setPathBytes(self: *SimIO, path: []const u8, bytes: []const u8) !void {
        std.debug.assert(path.len > 0 and path[0] == '/');
        try self.putFsNode(path, .file);
        try self.resetFileBytes(try self.getOrPutPathFileState(path), bytes);
    }

    /// An opaque link is enough to model no-link traversal. Confined
    /// resolution must reject it before looking up any subsequent name.
    pub fn setPathSymlink(self: *SimIO, path: []const u8) !void {
        try self.putFsNode(path, .symlink);
    }

    /// Make ops on `fd` fail with the errors named in `fault`. Replaces any
    /// earlier fault for the fd; pass `.{}` to heal it.
    pub fn setFdFault(self: *SimIO, fd: posix.fd_t, fault: FdFault) !void {
        try self.fd_faults.put(self.allocator, fd, fault);
    }

    pub fn fdFaultHits(self: *const SimIO, fd: posix.fd_t) u32 {
        return if (self.fd_faults.get(fd)) |fault| fault.hits else 0;
    }

    /// Make pending disk operations on `fd` resist cancellation, modelling a
    /// drive stuck in uninterruptible kernel I/O.
    pub fn setUncancellable(self: *SimIO, fd: posix.fd_t, uncancellable: bool) !void {
        if (uncancellable) {
            try self.uncancellable_fds.put(self.allocator, fd, {});
        } else {
            _ = self.uncancellable_fds.remove(fd);
        }
    }

    fn takeFdFault(self: *SimIO, fd: posix.fd_t, comptime op: []const u8) ?anyerror {
        const fault = self.fd_faults.getPtr(fd) orelse return null;
        const err = @field(fault, op) orelse return null;
        if (fault.remaining == 0) return null;
        fault.remaining -= 1;
        fault.hits += 1;
        return err;
    }

    /// Drop every fd's pending (un-fsynced) bytes; durable bytes stay.
    /// Models a power-loss / kernel-panic between a write CQE and the
    /// matching fsync CQE. Subsequent reads see only durable content.
    /// Test-only — the public daemon code never calls this.
    pub fn crash(self: *SimIO) void {
        self.settleFiles();
        var it = self.file_state.iterator();
        while (it.next()) |entry| entry.value_ptr.dropPending();
        var path_it = self.path_file_state.iterator();
        while (path_it.next()) |entry| entry.value_ptr.dropPending();
    }

    /// What `fadvise(DONTNEED)` does: reads of clean pages go to the disk
    /// again. The daemon does it to the real file, so a test has to call this
    /// when `posix_compat.takePageDrop` says so.
    pub fn dropPageCache(self: *SimIO, fd: posix.fd_t) void {
        if (self.file_state.getPtr(fd)) |file| file.dropLost();
    }

    /// Enqueue `fd` so the next `socket()` submission returns it
    /// instead of a fresh synthetic fd. FIFO across multiple calls.
    ///
    /// Pair with `createSocketpair` to script "the metadata fetch's
    /// next socket() resolves to side-A of this pair" — caller pushes
    /// scripted bytes onto the partner side via
    /// `pushSocketRecvBytes` and the fetch state machine drives
    /// against it as if it were a live peer.
    pub fn enqueueSocketResult(self: *SimIO, fd: posix.fd_t) !void {
        try self.prepared_socket_fds.append(self.allocator, fd);
    }

    /// Append `bytes` directly to the recv queue for `fd`, the
    /// scripted-peer mirror of `setFileBytes`. The fetcher consumes
    /// these bytes through normal `recv` ops as if a live partner had
    /// `send`-ed them.
    ///
    /// Returns `error.InvalidFd` if `fd` is not in the socket pool
    /// (i.e. not allocated by `createSocketpair`), `error.SocketClosed`
    /// if the slot has been closed, or `error.RecvQueueFull` if the
    /// queue lacks the capacity for the full slice. Pre-load all
    /// scripted bytes upfront so a parked recv never has to wait —
    /// the queue's ring-buffer write is atomic per call.
    ///
    /// If a recv is currently parked on `fd`, this wakes it (mirrors
    /// the wake-up path in `send`).
    pub fn pushSocketRecvBytes(self: *SimIO, fd: posix.fd_t, bytes: []const u8) !void {
        const slot = self.slotForFd(fd) orelse return error.InvalidFd;
        const sock = &self.sockets[slot];
        if (sock.closed) return error.SocketClosed;

        const written = sock.recv_queue.append(bytes);
        if (written != bytes.len) return error.RecvQueueFull;
        self.wakeReceiver(slot);
    }

    /// Current simulated time.
    pub fn now(self: *const SimIO) u64 {
        return self.now_ns;
    }

    /// Advance the simulated clock and deliver all due completions.
    /// Equivalent to `now_ns += delta_ns; try self.tick()`.
    pub fn advance(self: *SimIO, delta_ns: u64) !void {
        self.now_ns += delta_ns;
        try self.tick(0);
    }

    /// Deliver every completion with `deadline_ns <= now_ns`. Callbacks
    /// may submit new operations during delivery — including a fresh op
    /// on the same completion. If a callback returns `.rearm`, the
    /// operation is re-submitted via the public path (so socket / heap
    /// routing is recomputed each time).
    ///
    /// Contract: state is cleared to "not in flight" before the callback
    /// runs, so a callback that submits a new op on the same completion
    /// (e.g. recv into a different buffer slice after the previous chunk
    /// was processed) sees a clean completion. Callbacks must not both
    /// submit a new op AND return `.rearm`.
    ///
    /// With `wait_at_least` > 0 the call does not return empty-handed while
    /// a completion is due but held back. A real backend blocks in that
    /// case, and callers wait for their results in loops around `tick(1)`.
    /// Time does not advance, so completions that are due later do not count.
    pub fn tick(self: *SimIO, wait_at_least: u32) !void {
        assert(!self.in_tick); // no recursive ticks
        self.noteAddress();
        for (self.loans.items) |*loan| verifyLoan(loan, false);
        if (self.fail_next_tick or self.fail_all_ticks) {
            self.fail_next_tick = false;
            return error.InjectedTickFailure;
        }

        // Pre-tick hook (BUGGIFY harness entry-point). Fires before the
        // `in_tick` flag is set so the hook may invoke any non-tick
        // public method — `injectRandomFault` is the canonical use, but
        // the hook is generic. Recursive `tick` is still rejected by the
        // assertion above on re-entry.
        if (self.pre_tick_hook) |hook| hook(self, self.pre_tick_ctx);

        self.in_tick = true;
        defer self.in_tick = false;

        while (true) {
            self.delivery_tick +%= 1;
            self.wakePolls();
            // Cap ops processed per tick (Config.max_ops_per_tick). See
            // Config docstring for rationale.
            var ops: u32 = 0;
            while (ops < self.config.max_ops_per_tick) : (ops += 1) {
                const ready_idx = self.findReadyPendingIndex() orelse break;
                try self.deliver(ready_idx);
            }
            if (wait_at_least == 0) return;
            const woken = self.woken;
            self.woken = false;
            if (ops > 0 or woken or !self.isHoldingBack()) return;
        }
    }

    pub fn flush(self: *SimIO) !void {
        return self.tick(0);
    }

    /// Only for the thread of the loop: a simulation has no other.
    pub fn waker(self: *SimIO) ifc.Waker {
        return .{ .ctx = self, .wake_fn = struct {
            fn wake(ctx: ?*anyopaque) void {
                const io: *SimIO = @ptrCast(@alignCast(ctx.?));
                io.woken = true;
            }
        }.wake };
    }

    /// Whether something is due but has to wait for a later tick.
    fn isHoldingBack(self: *const SimIO) bool {
        for (self.pending[0..self.pending_len]) |entry| {
            if (entry.deadline_ns <= self.now_ns) return true;
        }
        return false;
    }

    /// Finish the operation at `pending[idx]` and run its callback.
    fn deliver(self: *SimIO, idx: u32) !void {
        const entry = self.removeAt(idx);
        const c = entry.completion;
        const live = self.loanOf(c).?;
        verifyLoan(live, true);
        const result = entry.result orelse self.perform(c);

        // Like io_uring, a multishot accept is still in flight while its
        // callback runs.
        if (isMultishot(live.op) and newFdIn(result) != null) return self.deliverMultishot(c, result);

        var loan = live.*;
        self.forgetWaiter(c, loan.op);
        self.endLoan(c);
        simState(c).* = .{};

        switch (loan.callback(loan.userdata, c, result)) {
            .disarm => {},
            .rearm => {
                if (self.isInFlight(c)) loan.fail("its callback submitted a new operation and also returned .rearm", .{});
                if (isCanceled(result)) loan.fail("it was canceled, and its callback returned .rearm", .{});
                if (self.chance(self.config.hostility.submit_failure)) {
                    self.resubmitting = true;
                    defer self.resubmitting = false;
                    try self.armCompletion(c, c.op, c.userdata, c.callback.?);
                    return self.schedule(c, ifc.failedResult(c.op, error.SubmissionQueueFull), 0);
                }
                try self.resubmit(c);
            },
        }
    }

    fn deliverMultishot(self: *SimIO, c: *Completion, result: Result) void {
        const loan = self.loanOf(c).?;
        const serial = loan.serial;
        const callback = loan.callback;
        const fd = loan.op.accept.fd;
        if (loan.ending) {
            self.scheduleCloseReset(c, cancelResultFor(loan.op));
        } else {
            self.parkUntilWoken(c);
            self.completeAccept(self.slotForFd(fd).?);
        }

        if (callback(c.userdata, c, result) == .rearm) return;
        const after = self.loanOf(c) orelse return;
        // The kernel would go on accepting connections that nobody expects.
        if (after.serial == serial and !after.ending) {
            after.fail("its callback returned .disarm, which does not end a multishot accept", .{});
        }
    }

    /// Run the callback of `c` now, in the middle of a submit.
    fn deliverInline(self: *SimIO, c: *Completion) void {
        self.inline_depth += 1;
        defer self.inline_depth -= 1;
        const idx = self.loanOf(c).?.heap_index.?;
        self.deliver(idx) catch |err| std.debug.panic("rearm inside a submit failed: {t}", .{err});
    }

    fn mayRunInline(self: *SimIO) bool {
        return self.inline_depth < 4 and self.chance(self.config.hostility.inline_callback);
    }

    // ── Loans ─────────────────────────────────────────────

    fn loanOf(self: *const SimIO, c: *Completion) ?*Loan {
        const index = self.loan_index.get(c) orelse return null;
        return &self.loans.items[index];
    }

    fn isInFlight(self: *const SimIO, c: *Completion) bool {
        return self.loan_index.contains(c);
    }

    fn endLoan(self: *SimIO, c: *Completion) void {
        const index = self.loan_index.fetchRemove(c).?.value;
        self.loans.items[index].release();
        _ = self.loans.swapRemove(index);
        if (index < self.loans.items.len) {
            self.loan_index.getPtr(self.loans.items[index].completion).?.* = index;
        }
    }

    fn verifyLoan(loan: *const Loan, thorough: bool) void {
        if (!loan.completionIsMapped()) loan.fail("its completion was unmapped", .{});
        const st = simState(loan.completion);
        loan.verify(if (st.in_flight == 1) st.serial else null, thorough);
    }

    /// Resubmit a completion through the appropriate public method.
    /// Used by the rearm path; callers shouldn't invoke directly.
    fn resubmit(self: *SimIO, c: *Completion) !void {
        self.resubmitting = true;
        defer self.resubmitting = false;
        const ud = c.userdata;
        const cb = c.callback orelse return;
        switch (c.op) {
            .none => {},
            .recv => |op| try self.recv(op, c, ud, cb),
            .send => |op| try self.send(op, c, ud, cb),
            .recvmsg => |op| try self.recvmsg(op, c, ud, cb),
            .sendmsg => |op| try self.sendmsg(op, c, ud, cb),
            .read => |op| try self.read(op, c, ud, cb),
            .write => |op| try self.write(op, c, ud, cb),
            .fsync => |op| try self.fsync(op, c, ud, cb),
            .close => |op| try self.close(op, c, ud, cb),
            .fallocate => |op| try self.fallocate(op, c, ud, cb),
            .truncate => |op| try self.truncate(op, c, ud, cb),
            .openat => |op| try self.openat(op, c, ud, cb),
            .mkdirat => |op| try self.mkdirat(op, c, ud, cb),
            .renameat => |op| try self.renameat(op, c, ud, cb),
            .unlinkat => |op| try self.unlinkat(op, c, ud, cb),
            .statx => |op| try self.statx(op, c, ud, cb),
            .getdents => |op| try self.getdents(op, c, ud, cb),
            .open_copy_file_session => |op| try self.open_copy_file_session(op, c, ud, cb),
            .copy_file_chunk => |op| try self.copy_file_chunk(op, c, ud, cb),
            .close_copy_file_session => |op| try self.close_copy_file_session(op, c, ud, cb),
            .fchown => |op| try self.fchown(op, c, ud, cb),
            .fchmod => |op| try self.fchmod(op, c, ud, cb),
            .socket => |op| try self.socket(op, c, ud, cb),
            .connect => |op| try self.connect(op, c, ud, cb),
            .accept => |op| try self.accept(op, c, ud, cb),
            .bind => |op| try self.bind(op, c, ud, cb),
            .listen => |op| try self.listen(op, c, ud, cb),
            .setsockopt => |op| try self.setsockopt(op, c, ud, cb),
            .timeout => |op| try self.timeout(op, c, ud, cb),
            .poll => |op| try self.poll(op, c, ud, cb),
            .cancel => |op| try self.cancel(op, c, ud, cb),
        }
    }

    // ── Heap operations ───────────────────────────────────

    /// Every entry has a loan, and `armCompletion` limits the loans.
    fn pushPending(self: *SimIO, entry: Pending) void {
        assert(self.pending_len < self.pending.len);
        const i = self.pending_len;
        self.pending[i] = entry;
        self.loanOf(entry.completion).?.heap_index = i;
        self.pending_len += 1;
        self.siftUp(i);
    }

    fn siftUp(self: *SimIO, idx: u32) void {
        var i = idx;
        while (i > 0) {
            const parent = (i - 1) / 2;
            if (pendingLess({}, self.pending[i], self.pending[parent]) == .lt) {
                self.swap(i, parent);
                i = parent;
            } else break;
        }
    }

    fn siftDown(self: *SimIO, idx: u32) void {
        var i = idx;
        while (true) {
            const l = 2 * i + 1;
            const r = 2 * i + 2;
            var best = i;
            if (l < self.pending_len and pendingLess({}, self.pending[l], self.pending[best]) == .lt) best = l;
            if (r < self.pending_len and pendingLess({}, self.pending[r], self.pending[best]) == .lt) best = r;
            if (best == i) break;
            self.swap(i, best);
            i = best;
        }
    }

    fn swap(self: *SimIO, a: u32, b: u32) void {
        const tmp = self.pending[a];
        self.pending[a] = self.pending[b];
        self.pending[b] = tmp;
        self.loanOf(self.pending[a].completion).?.heap_index = a;
        self.loanOf(self.pending[b].completion).?.heap_index = b;
    }

    fn removeAt(self: *SimIO, idx: u32) Pending {
        assert(idx < self.pending_len);
        const removed = self.pending[idx];
        self.loanOf(removed.completion).?.heap_index = null;

        self.pending_len -= 1;
        if (idx != self.pending_len) {
            const moved = self.pending[self.pending_len];
            self.pending[idx] = moved;
            self.loanOf(moved.completion).?.heap_index = idx;
            // Restore heap order from idx (could need to sift either way).
            self.siftDown(idx);
            self.siftUp(idx);
        }
        return removed;
    }

    fn findReadyPendingIndex(self: *const SimIO) ?u32 {
        var best: ?u32 = null;
        var i: u32 = 0;
        while (i < self.pending_len) : (i += 1) {
            const entry = self.pending[i];
            if (entry.deadline_ns > self.now_ns) continue;
            if (entry.ready_tick > self.delivery_tick) continue;

            if (best) |best_idx| {
                if (pendingLess({}, entry, self.pending[best_idx]) == .lt) {
                    best = i;
                }
            } else {
                best = i;
            }
        }
        return best;
    }

    // ── Submission helpers ────────────────────────────────

    /// Initialise a completion for a new submission and lend its memory to
    /// the kernel. Nothing is borrowed if this fails.
    fn armCompletion(self: *SimIO, c: *Completion, op: Operation, ud: ?*anyopaque, cb: Callback) !void {
        self.noteAddress();
        if (self.loanOf(c)) |loan| loan.fail("{t} was submitted on the same completion", .{op});
        const st = simState(c);
        if (st.in_flight != 0) std.debug.panic(
            "IO contract broken: {t} was submitted on a completion that was never initialised, or is a copy of one in flight",
            .{op},
        );
        for (kernel_loans.fdsOf(op)) |maybe_fd| {
            const fd = maybe_fd orelse continue;
            if (self.closed_fds.contains(fd)) {
                std.debug.panic("IO contract broken: {t} on fd {d}, which was closed before", .{ op, fd });
            }
        }
        if (copySession(op)) |session| for (self.loans.items) |*loan| {
            if (copySession(loan.op) == session) loan.fail("{t} was submitted on the same copy session", .{op});
        };

        if (!self.resubmitting and self.chance(self.config.hostility.submit_failure)) return error.SubmissionQueueFull;
        if (self.loans.items.len >= self.pending.len) return error.PendingQueueFull;
        try self.loans.ensureUnusedCapacity(loan_allocator, 1);
        try self.loan_index.ensureUnusedCapacity(loan_allocator, 1);

        c.op = op;
        c.userdata = ud;
        c.callback = cb;
        c.next = null;
        st.* = .{ .in_flight = 1, .serial = self.next_serial };
        self.next_serial += 1;
        self.loan_index.putAssumeCapacity(c, @intCast(self.loans.items.len));
        self.loans.appendAssumeCapacity(Loan.init(c, st.serial, self.delivery_tick));
    }

    fn chance(self: *SimIO, probability: f32) bool {
        if (probability <= 0) return false;
        return self.hostile_rng.random().float(f32) < probability;
    }

    /// How much of a transfer of `n` bytes happens.
    fn shorten(self: *SimIO, n: usize, probability: f32) usize {
        if (n < 2 or !self.chance(probability)) return n;
        return self.hostile_rng.random().intRangeLessThan(usize, 1, n);
    }

    /// Fail the operation for no reason the caller can see.
    fn failsSpuriously(self: *SimIO, c: *Completion) bool {
        if (!self.chance(self.config.hostility.spurious_error)) return false;
        self.schedule(c, buggifyResultFor(c.op), 0);
        return true;
    }

    /// Start an operation whose work can be done now, or as late as just
    /// before the callback.
    fn startEffect(self: *SimIO, c: *Completion, delay_ns: u64) void {
        if (self.failsSpuriously(c)) return;
        self.schedule(c, if (self.chance(self.config.hostility.late_effect)) null else self.perform(c), delay_ns);
    }

    /// Do the work of an operation that was armed before.
    fn perform(self: *SimIO, c: *Completion) Result {
        const loan = self.loanOf(c).?;
        verifyLoan(loan, true);
        loan.performed = true;
        const result: Result = switch (loan.op) {
            .recv => |op| .{ .recv = self.doReceive(op.fd, .{ .recv = op }) },
            .recvmsg => |op| .{ .recvmsg = self.doReceive(op.fd, .{ .recvmsg = op }) },
            .read => |op| .{ .read = self.doRead(op) },
            .write => |op| .{ .write = self.doWrite(op) },
            .fsync => |op| .{ .fsync = self.doFsync(op) },
            .fallocate => |op| .{ .fallocate = self.doFallocate(op) },
            .truncate => |op| .{ .truncate = self.doTruncate(op) },
            .openat => |op| .{ .openat = self.doOpenat(op) },
            .mkdirat => |op| .{ .mkdirat = self.doMkdirat(op) },
            .renameat => |op| .{ .renameat = self.doRenameat(op) },
            .unlinkat => |op| .{ .unlinkat = self.doUnlinkat(op) },
            .statx => |op| .{ .statx = self.doStatx(op) },
            .getdents => |op| .{ .getdents = self.doGetdents(op) },
            .open_copy_file_session => |op| .{ .open_copy_file_session = self.doOpenCopySession(op) },
            .copy_file_chunk => |op| .{ .copy_file_chunk = self.doCopyFileChunk(op) },
            .close_copy_file_session => |op| .{ .close_copy_file_session = self.doCloseCopySession(op) },
            .fchown => |op| .{ .fchown = self.doFchown(op) },
            .fchmod => |op| .{ .fchmod = self.doFchmod(op) },
            else => unreachable,
        };
        loan.seal();
        return result;
    }

    /// Do the outstanding work on files, because the names or descriptors
    /// it refers to are about to change.
    fn settleFiles(self: *SimIO) void {
        for (self.pending[0..self.pending_len]) |*entry| {
            if (entry.result != null) continue;
            switch (self.loanOf(entry.completion).?.op) {
                .read, .write, .fsync, .fallocate, .truncate, .statx, .getdents, .copy_file_chunk, .fchown, .fchmod => {},
                else => continue,
            }
            entry.result = self.perform(entry.completion);
        }
    }

    /// Queue the result of an operation that `armCompletion` has armed. A
    /// null result means that `perform` still has to run.
    fn schedule(self: *SimIO, c: *Completion, result: ?Result, delay_ns: u64) void {
        self.scheduleWithTickDelay(c, result, delay_ns, self.cqeReorderDelayTicks());
    }

    fn scheduleCloseReset(self: *SimIO, c: *Completion, result: ?Result) void {
        const close_delay = self.closeCqeDelayTicks();
        const reorder_delay = self.cqeReorderDelayTicks();
        self.scheduleWithTickDelay(c, result, 0, close_delay +| reorder_delay);
    }

    fn scheduleWithTickDelay(
        self: *SimIO,
        c: *Completion,
        result: ?Result,
        delay_ns: u64,
        delay_ticks: u32,
    ) void {
        assert(self.loanOf(c).?.heap_index == null);
        const jitter_ns = self.jitter();
        self.pushPending(.{
            .deadline_ns = self.now_ns +| delay_ns +| jitter_ns,
            .ready_tick = self.readyTick(delay_ticks),
            .seq = self.nextSeq(),
            .completion = c,
            .result = result,
        });
    }

    /// Keep an operation in the heap that only another event can finish.
    fn parkUntilWoken(self: *SimIO, c: *Completion) void {
        self.pushPending(.{
            .deadline_ns = std.math.maxInt(u64),
            .ready_tick = 0,
            .seq = self.nextSeq(),
            .completion = c,
            .result = null,
        });
    }

    fn nextSeq(self: *SimIO) u64 {
        self.submit_seq +%= 1;
        return self.submit_seq ^ self.rng.random().int(u64);
    }

    fn readyTick(self: *const SimIO, delay_ticks: u32) u64 {
        if (delay_ticks == 0) return self.delivery_tick;
        return self.delivery_tick +| @as(u64, delay_ticks) +| 1;
    }

    fn jitter(self: *SimIO) u64 {
        const max = self.config.faults.completion_jitter_ns;
        if (max == 0) return 0;
        return self.rng.random().uintLessThan(u64, max);
    }

    fn closeCqeDelayTicks(self: *SimIO) u32 {
        return self.sampleTickDelay(
            self.config.faults.delayed_close_cqe_min_ticks,
            self.config.faults.delayed_close_cqe_max_ticks,
        );
    }

    fn cqeReorderDelayTicks(self: *SimIO) u32 {
        const hostile = if (self.chance(self.config.hostility.delay))
            self.hostile_rng.random().intRangeAtMost(u32, 0, self.config.hostility.max_delay_ticks)
        else
            0;
        return hostile +| self.sampleTickDelay(
            self.config.faults.cqe_reorder_window_ticks_min,
            self.config.faults.cqe_reorder_window_ticks_max,
        );
    }

    fn sampleTickDelay(self: *SimIO, min: u32, max: u32) u32 {
        if (max <= min) return min;
        const span = max - min;
        return min + self.rng.random().uintLessThan(u32, span + 1);
    }

    fn newFd(self: *SimIO) posix.fd_t {
        if (self.chance(self.config.hostility.fd_reuse)) {
            if (self.lowestClosedFd()) |fd| {
                _ = self.closed_fds.remove(fd);
                // Nothing may be left of the old owner.
                if (self.file_state.fetchRemove(fd)) |kv| {
                    var file = kv.value;
                    file.deinit(self.allocator);
                }
                _ = self.fd_faults.remove(fd);
                _ = self.uncancellable_fds.remove(fd);
                if (self.fd_slots.fetchRemove(fd)) |kv| self.sockets[kv.value].fd = -1;
                return fd;
            }
        }
        defer self.next_fd += 1;
        assert(self.next_fd < self.first_fd + fds_per_sim);
        return self.next_fd;
    }

    fn lowestClosedFd(self: *const SimIO) ?posix.fd_t {
        var lowest: ?posix.fd_t = null;
        var it = self.closed_fds.keyIterator();
        while (it.next()) |fd| {
            if (fd.* < self.first_fd or fd.* >= self.next_fd) continue; // the test made it up
            if (lowest == null or fd.* < lowest.?) lowest = fd.*;
        }
        return lowest;
    }

    /// The owner may move a `SimIO` until it is used.
    fn noteAddress(self: *SimIO) void {
        if (self.live_index) |i| kernels[i].io = self;
    }

    /// Panic if an operation other than `except` still needs `fd`. It may
    /// look the number up late, and find a file that was opened meanwhile.
    fn checkUnused(self: *const SimIO, fd: posix.fd_t, except: ?*const Completion) void {
        for (self.loans.items) |*loan| {
            if (loan.completion == except or loan.fd_closed or !usesFd(loan.op, fd)) continue;
            loan.fail("fd {d} was closed", .{fd});
        }
    }

    fn putFsNode(self: *SimIO, path: []const u8, kind: SimFsKind) !void {
        if (self.fs_nodes.getPtr(path)) |existing| {
            existing.* = kind;
            try self.ensureMetadata(path, kind);
            return;
        }
        const owned = try self.allocator.dupe(u8, path);
        errdefer self.allocator.free(owned);
        try self.fs_nodes.put(self.allocator, owned, kind);
        try self.putMetadata(path, SimMetadata.default(kind));
    }

    fn removeFsNode(self: *SimIO, path: []const u8) void {
        if (self.fs_nodes.fetchRemove(path)) |kv| self.allocator.free(kv.key);
        if (self.fs_metadata.fetchRemove(path)) |kv| self.allocator.free(kv.key);
    }

    fn ensureMetadata(self: *SimIO, path: []const u8, kind: SimFsKind) !void {
        if (self.fs_metadata.contains(path)) return;
        try self.putMetadata(path, SimMetadata.default(kind));
    }

    fn putMetadata(self: *SimIO, path: []const u8, metadata: SimMetadata) !void {
        if (self.fs_metadata.getPtr(path)) |existing| {
            existing.* = metadata;
            return;
        }
        const owned = try self.allocator.dupe(u8, path);
        errdefer self.allocator.free(owned);
        try self.fs_metadata.put(self.allocator, owned, metadata);
    }

    fn setPathMode(self: *SimIO, path: []const u8, kind: SimFsKind, mode: posix.mode_t) !void {
        try self.ensureMetadata(path, kind);
        const metadata = self.fs_metadata.getPtr(path).?;
        metadata.mode = @intCast(mode & 0o7777);
    }

    fn setFdMode(self: *SimIO, fd: posix.fd_t, mode: posix.mode_t) !void {
        if (self.closed_fds.contains(fd)) return error.BadFileDescriptor;
        const path = self.fd_paths.get(fd) orelse return error.BadFileDescriptor;
        const kind = self.fs_nodes.get(path) orelse return error.FileNotFound;
        try self.setPathMode(path, kind, mode);
    }

    fn setFdOwner(self: *SimIO, fd: posix.fd_t, uid: u32, gid: u32) !void {
        if (self.closed_fds.contains(fd)) return error.BadFileDescriptor;
        const path = self.fd_paths.get(fd) orelse return error.BadFileDescriptor;
        const kind = self.fs_nodes.get(path) orelse return error.FileNotFound;
        try self.ensureMetadata(path, kind);
        const metadata = self.fs_metadata.getPtr(path).?;
        metadata.uid = uid;
        metadata.gid = gid;
    }

    fn getOrPutPathFileState(self: *SimIO, path: []const u8) !*SimFile {
        if (self.path_file_state.getPtr(path)) |sf| return sf;
        const owned = try self.allocator.dupe(u8, path);
        errdefer self.allocator.free(owned);
        try self.path_file_state.put(self.allocator, owned, .{});
        return self.path_file_state.getPtr(path).?;
    }

    fn getOrPutRawFileState(self: *SimIO, fd: posix.fd_t) !*SimFile {
        const gop = try self.file_state.getOrPut(fd);
        if (!gop.found_existing) gop.value_ptr.* = .{};
        return gop.value_ptr;
    }

    fn getOrPutFileStateForFd(self: *SimIO, fd: posix.fd_t) !*SimFile {
        if (self.closed_fds.contains(fd)) return error.BadFileDescriptor;
        if (self.fd_paths.get(fd)) |path| return self.getOrPutPathFileState(path);
        return self.getOrPutRawFileState(fd);
    }

    fn fileStatePtrForFd(self: *SimIO, fd: posix.fd_t) !?*SimFile {
        if (self.closed_fds.contains(fd)) return error.BadFileDescriptor;
        if (self.fd_paths.get(fd)) |path| return self.path_file_state.getPtr(path);
        return self.file_state.getPtr(fd);
    }

    fn resetFileBytes(self: *SimIO, sf: *SimFile, bytes: []const u8) !void {
        sf.deinit(self.allocator);
        sf.* = .{};
        var owned = std.ArrayListUnmanaged(u8).empty;
        errdefer owned.deinit(self.allocator);
        try owned.appendSlice(self.allocator, bytes);
        sf.durable = owned;
    }

    fn removePathFileState(self: *SimIO, path: []const u8) void {
        if (self.path_file_state.fetchRemove(path)) |kv| {
            self.allocator.free(kv.key);
            var value = kv.value;
            value.deinit(self.allocator);
        }
    }

    fn movePathFileState(self: *SimIO, old_path: []const u8, new_path: []const u8) !void {
        const kv = self.path_file_state.fetchRemove(old_path) orelse return;
        var value = kv.value;
        errdefer value.deinit(self.allocator);
        self.allocator.free(kv.key);

        self.removePathFileState(new_path);
        const owned_new = try self.allocator.dupe(u8, new_path);
        errdefer self.allocator.free(owned_new);
        try self.path_file_state.put(self.allocator, owned_new, value);
    }

    fn resolveAt(self: *SimIO, dir_fd: posix.fd_t, path: [:0]const u8) ![]u8 {
        if (path.len == 0) return error.FileNotFound;
        if (path[0] == '/') return try self.allocator.dupe(u8, path);

        const base = if (dir_fd == posix.AT.FDCWD)
            "."
        else
            self.fd_paths.get(dir_fd) orelse return error.BadFileDescriptor;

        if (std.mem.eql(u8, base, ".")) return try self.allocator.dupe(u8, path);
        if (std.mem.eql(u8, path, ".")) return self.allocator.dupe(u8, base);
        if (std.mem.eql(u8, base, "/")) return std.fmt.allocPrint(self.allocator, "/{s}", .{path});
        return try std.fmt.allocPrint(self.allocator, "{s}/{s}", .{ base, path });
    }

    fn parentPath(path: []const u8) []const u8 {
        if (std.mem.lastIndexOfScalar(u8, path, '/')) |idx| {
            if (idx == 0) return "/";
            return path[0..idx];
        }
        return ".";
    }

    fn hasDir(self: *SimIO, path: []const u8) bool {
        return if (self.fs_nodes.get(path)) |kind| kind == .dir else false;
    }

    fn hasChild(self: *SimIO, dir_path: []const u8) bool {
        var iter = self.fs_nodes.iterator();
        while (iter.next()) |entry| {
            const path = entry.key_ptr.*;
            if (path.len <= dir_path.len) continue;
            if (!std.mem.startsWith(u8, path, dir_path)) continue;
            if (std.mem.eql(u8, dir_path, ".") or path[dir_path.len] == '/') return true;
        }
        return false;
    }

    fn directChildName(dir_path: []const u8, child_path: []const u8) ?[]const u8 {
        if (std.mem.eql(u8, child_path, dir_path)) return null;

        if (std.mem.eql(u8, dir_path, ".")) {
            if (std.mem.indexOfScalar(u8, child_path, '/') != null) return null;
            return child_path;
        }

        if (std.mem.eql(u8, dir_path, "/")) {
            if (child_path.len <= 1 or child_path[0] != '/') return null;
            const rest = child_path[1..];
            if (std.mem.indexOfScalar(u8, rest, '/') != null) return null;
            return rest;
        }

        if (child_path.len <= dir_path.len + 1) return null;
        if (!std.mem.startsWith(u8, child_path, dir_path)) return null;
        if (child_path[dir_path.len] != '/') return null;
        const rest = child_path[dir_path.len + 1 ..];
        if (std.mem.indexOfScalar(u8, rest, '/') != null) return null;
        return rest;
    }

    fn direntType(kind: SimFsKind) u8 {
        return switch (kind) {
            .file => linux.DT.REG,
            .dir => linux.DT.DIR,
            .symlink => linux.DT.LNK,
        };
    }

    // ── Socket pool helpers ───────────────────────────────

    fn allocSocketSlot(self: *SimIO, fd: posix.fd_t) !u32 {
        if (self.free_socket_head == sentinel_index) return error.SocketCapacityExhausted;
        const slot = self.free_socket_head;
        const sock = &self.sockets[slot];
        assert(!sock.in_use);
        try self.fd_slots.putNoClobber(self.allocator, fd, slot);
        self.free_socket_head = sock.next_free;
        sock.* = .{
            .in_use = true,
            .fd = fd,
            .recv_queue = .{ .buf = sock.recv_queue.buf },
            .reset = !self.chance(self.config.hostility.orderly_close),
        };
        return slot;
    }

    fn releaseSocketSlot(self: *SimIO, slot: u32) void {
        const sock = &self.sockets[slot];
        assert(sock.in_use);
        if (sock.fd >= 0) _ = self.fd_slots.remove(sock.fd);
        clearDatagrams(self.allocator, sock);
        sock.datagrams.deinit(self.allocator);
        sock.backlog.deinit(self.allocator);
        sock.* = .{ .recv_queue = .{ .buf = sock.recv_queue.buf }, .next_free = self.free_socket_head };
        self.free_socket_head = slot;
    }

    fn clearDatagrams(allocator: std.mem.Allocator, sock: *SimSocket) void {
        for (sock.datagrams.items) |datagram| allocator.free(datagram.bytes);
        sock.datagrams.clearRetainingCapacity();
    }

    fn slotForFd(self: *const SimIO, fd: posix.fd_t) ?u32 {
        return self.fd_slots.get(fd);
    }

    fn partnerOf(self: *SimIO, slot: u32) ?*SimSocket {
        const index = self.sockets[slot].partner_index;
        return if (index == sentinel_index) null else &self.sockets[index];
    }

    /// Allocate two paired socket slots and return their fake fds. The
    /// fds are linked so a `send` on one delivers to the other's recv
    /// queue. Use `closeSocket` to release a side; the slots can be used
    /// again when both sides are closed, but the fds are not.
    pub fn createSocketpair(self: *SimIO) ![2]posix.fd_t {
        const a = try self.allocSocketSlot(self.newFd());
        errdefer self.releaseSocketSlot(a);
        const b = try self.allocSocketSlot(self.newFd());
        self.link(a, b);
        return .{ self.sockets[a].fd, self.sockets[b].fd };
    }

    fn link(self: *SimIO, a: u32, b: u32) void {
        assert(a != b);
        self.sockets[a].partner_index = b;
        self.sockets[b].partner_index = a;
    }

    pub fn createPipe(self: *SimIO) ![2]posix.fd_t {
        const read_fd = self.newFd();
        const write_fd = self.newFd();

        const pipe = try self.allocator.create(SimPipe);
        errdefer self.allocator.destroy(pipe);
        pipe.* = .{
            .read_fd = read_fd,
            .write_fd = write_fd,
        };
        errdefer pipe.deinit(self.allocator);

        try self.pipe_states.append(self.allocator, pipe);
        errdefer _ = self.pipe_states.pop();

        try self.pipe_endpoints.put(read_fd, .{ .pipe = pipe, .kind = .read });
        errdefer _ = self.pipe_endpoints.remove(read_fd);
        try self.pipe_endpoints.put(write_fd, .{ .pipe = pipe, .kind = .write });
        return .{ read_fd, write_fd };
    }

    fn closePipeEndpoint(self: *SimIO, fd: posix.fd_t) bool {
        const kv = self.pipe_endpoints.fetchRemove(fd) orelse return false;
        switch (kv.value.kind) {
            .read => kv.value.pipe.read_closed = true,
            .write => kv.value.pipe.write_closed = true,
        }
        if (kv.value.pipe.read_closed and kv.value.pipe.write_closed) {
            for (self.pipe_states.items, 0..) |pipe, idx| {
                if (pipe == kv.value.pipe) {
                    _ = self.pipe_states.swapRemove(idx);
                    break;
                }
            }
            kv.value.pipe.deinit(self.allocator);
            self.allocator.destroy(kv.value.pipe);
        }
        return true;
    }

    /// Close `fd` and end every operation on it, as `io_interface.zig`
    /// promises. An operation that already had its data may still succeed.
    /// Each callback runs either in here or on a later tick.
    pub fn closeSocket(self: *SimIO, fd: posix.fd_t) void {
        if (fd < 0) std.debug.panic("IO contract broken: closeSocket on fd {d}", .{fd});
        if (self.closed_fds.contains(fd)) std.debug.panic("IO contract broken: fd {d} was closed twice", .{fd});

        const Ended = struct { completion: *Completion, serial: u64 };
        var ended: std.ArrayListUnmanaged(Ended) = .empty;
        defer ended.deinit(loan_allocator);
        for (self.loans.items) |*loan| {
            if (loan.fd_closed or !usesFd(loan.op, fd)) continue;
            loan.fd_closed = true;
            ended.append(loan_allocator, .{ .completion = loan.completion, .serial = loan.serial }) catch @panic("out of memory");
        }
        for (ended.items) |e| _ = self.tryCancel(e.completion);
        self.endFd(fd);

        // Everything is in its final state now, so callbacks can run.
        for (ended.items) |e| {
            const loan = self.loanOf(e.completion) orelse continue;
            if (loan.serial == e.serial and self.mayRunInline()) self.deliverInline(e.completion);
        }
    }

    /// Forget a descriptor that nothing uses any more.
    fn endFd(self: *SimIO, fd: posix.fd_t) void {
        self.settleFiles();
        if (self.real_fds.remove(fd)) {
            _ = std.c.close(fd);
        } else self.closed_fds.put(fd, {}) catch @panic("out of memory");
        _ = self.open_fds.swapRemove(fd);
        _ = self.fd_disk_profiles.remove(fd);
        if (self.fd_paths.fetchRemove(fd)) |kv| {
            self.allocator.free(kv.value);
            _ = self.fd_dir_offsets.remove(fd);
        }
        _ = self.closePipeEndpoint(fd);
        if (self.slotForFd(fd)) |slot| self.shutSlot(slot);
    }

    /// The socket is gone: tell the other side.
    fn shutSlot(self: *SimIO, slot: u32) void {
        const sock = &self.sockets[slot];
        sock.closed = true;
        while (sock.backlog.pop()) |waiting| self.shutSlot(waiting);

        const partner_index = sock.partner_index;
        if (partner_index == sentinel_index) return self.releaseSocketSlot(slot);
        const partner = &self.sockets[partner_index];
        if (partner.closed) {
            self.releaseSocketSlot(slot);
            self.releaseSocketSlot(partner_index);
            return;
        }
        self.wakeReceiver(partner_index);
        self.unparkSends(partner_index);
    }

    /// `c` no longer waits on the socket of `op`.
    fn forgetWaiter(self: *SimIO, c: *Completion, op: Operation) void {
        const fd = kernel_loans.fdsOf(op)[0] orelse return;
        const slot = self.slotForFd(fd) orelse return;
        const sock = &self.sockets[slot];
        if (sock.receiver == c) {
            sock.receiver = null;
            if (sock.datagram) self.nextReceiver(slot, c);
        }
        if (sock.acceptor == c) sock.acceptor = null;
    }

    /// Datagrams go to the receives in the order in which those came.
    fn nextReceiver(self: *SimIO, slot: u32, ended: *Completion) void {
        const sock = &self.sockets[slot];
        var first: ?*Loan = null;
        for (self.loans.items) |*loan| {
            if (loan.op != .recv and loan.op != .recvmsg) continue;
            if (loan.completion == ended or loan.heap_index != null or !usesFd(loan.op, sock.fd)) continue;
            if (first == null or loan.serial < first.?.serial) first = loan;
        }
        sock.receiver = (first orelse return).completion;
        self.wakeReceiver(slot);
    }

    fn isReadable(self: *SimIO, slot: u32) bool {
        const sock = &self.sockets[slot];
        if (sock.datagram) return sock.datagrams.items.len > 0 or sock.refused;
        const partner = self.partnerOf(slot) orelse return true; // not connected
        return sock.recv_queue.count > 0 or partner.closed;
    }

    /// Finish the receive that waits on `slot`, if there is something for it.
    fn wakeReceiver(self: *SimIO, slot: u32) void {
        const sock = &self.sockets[slot];
        const c = sock.receiver orelse return;
        const loan = self.loanOf(c).?;
        // Taking bytes out of the queue lets the other side send more, which
        // leads back here.
        if (loan.performed or loan.heap_index != null or !self.isReadable(slot)) return;
        const at_end = !sock.datagram and sock.recv_queue.count == 0;
        const result = if (self.chance(self.config.hostility.late_effect)) null else self.perform(c);
        if (at_end) return self.scheduleCloseReset(c, result);
        self.schedule(c, result, self.config.faults.recv_latency_ns);
    }

    /// Finish the sends that wait on `slot`, as far as there is space. They
    /// were submitted in the order of their serials.
    fn unparkSends(self: *SimIO, slot: u32) void {
        const sock = &self.sockets[slot];
        while (sock.parked_sends > 0) {
            var first: ?*Loan = null;
            for (self.loans.items) |*loan| {
                if (loan.op != .send and loan.op != .sendmsg) continue;
                if (loan.heap_index != null or loan.fd_closed or !usesFd(loan.op, sock.fd)) continue;
                if (first == null or loan.serial < first.?.serial) first = loan;
            }
            const loan = first.?;
            const sent = self.sendStream(slot, loan.op) orelse return;
            sock.parked_sends -= 1;
            self.schedule(loan.completion, sendResult(loan.op, sent), self.config.faults.send_latency_ns);
        }
    }

    fn sendResult(op: Operation, n: anyerror!usize) Result {
        return if (op == .send) .{ .send = n } else .{ .sendmsg = n };
    }

    fn payloadLen(op: Operation) usize {
        switch (op) {
            .send => |o| return o.buf.len,
            .sendmsg => |o| {
                var total: usize = 0;
                for (o.msg.iov[0..@intCast(o.msg.iovlen)]) |iov| total += iov.len;
                return total;
            },
            else => unreachable,
        }
    }

    /// Put bytes into the partner's queue. Null means that it is full.
    fn sendStream(self: *SimIO, slot: u32, op: Operation) ?anyerror!usize {
        const partner_index = self.sockets[slot].partner_index;
        const len = payloadLen(op);
        if (partner_index == sentinel_index or self.sockets[partner_index].closed) {
            // The first send after the other side has closed is accepted;
            // the reset that it causes comes later.
            if (partner_index != sentinel_index and self.chance(self.config.hostility.orderly_close)) return len;
            return error.BrokenPipe;
        }
        const queue = &self.sockets[partner_index].recv_queue;
        const space = queue.buf.len - queue.count;
        if (space == 0 and len > 0) return null;
        const total = self.shorten(@min(space, len), self.config.hostility.short_stream);
        var left = total;
        switch (op) {
            .send => |o| assert(queue.append(o.buf[0..left]) == left),
            .sendmsg => |o| for (o.msg.iov[0..@intCast(o.msg.iovlen)]) |iov| {
                const part = @min(iov.len, left);
                assert(queue.append(iov.base[0..part]) == part);
                left -= part;
            },
            else => unreachable,
        }
        self.wakeReceiver(partner_index);
        return total;
    }

    fn sendDatagram(self: *SimIO, slot: u32, op: Operation) !usize {
        const sock = &self.sockets[slot];
        const to = if (op == .sendmsg and op.sendmsg.msg.name != null)
            net.Address.initPosix(@ptrCast(@alignCast(op.sendmsg.msg.name.?)))
        else
            sock.remote orelse return error.DestinationAddressRequired;
        if (sock.local == null) sock.local = self.ephemeralAddress();

        const len = payloadLen(op);
        if (self.chance(self.config.hostility.datagram_loss)) return len;
        const target_index = self.findBound(to, true) orelse {
            if (sock.remote != null) sock.refused = true;
            self.wakeReceiver(slot);
            return len;
        };
        const target = &self.sockets[target_index];
        const copies: u32 = if (self.chance(self.config.hostility.datagram_loss)) 2 else 1;
        for (0..copies) |_| {
            const bytes = try self.allocator.alloc(u8, len);
            errdefer self.allocator.free(bytes);
            var at: usize = 0;
            switch (op) {
                .send => |o| @memcpy(bytes, o.buf),
                .sendmsg => |o| for (o.msg.iov[0..@intCast(o.msg.iovlen)]) |iov| {
                    @memcpy(bytes[at..][0..iov.len], iov.base[0..iov.len]);
                    at += iov.len;
                },
                else => unreachable,
            }
            try target.datagrams.append(self.allocator, .{ .from = sock.local.?, .bytes = bytes });
        }
        self.wakeReceiver(target_index);
        return len;
    }

    const Receive = union(enum) { recv: ifc.RecvOp, recvmsg: ifc.RecvmsgOp };

    fn doReceive(self: *SimIO, fd: posix.fd_t, into: Receive) anyerror!usize {
        // Descriptors that are not sockets of ours have nothing to say.
        const slot = self.slotForFd(fd) orelse return 0;
        const sock = &self.sockets[slot];
        if (sock.datagram) {
            if (sock.datagrams.items.len == 0) {
                sock.refused = false;
                return error.ConnectionRefused;
            }
            // UDP does not promise any order.
            const any = self.chance(self.config.hostility.datagram_loss);
            const pick = if (any) self.hostile_rng.random().uintLessThan(usize, sock.datagrams.items.len) else 0;
            const datagram = sock.datagrams.orderedRemove(pick);
            defer self.allocator.free(datagram.bytes);
            if (into == .recvmsg) setSender(into.recvmsg.msg, datagram.from);
            return scatter(into, datagram.bytes);
        }
        if (sock.recv_queue.count == 0) return if (sock.reset) error.ConnectionResetByPeer else 0;

        const n = self.shorten(@min(sock.recv_queue.count, capacityOf(into)), self.config.hostility.short_stream);
        switch (into) {
            .recv => |op| assert(sock.recv_queue.consume(op.buf[0..n]) == n),
            .recvmsg => |op| {
                var left = n;
                for (op.msg.iov[0..@intCast(op.msg.iovlen)]) |iov| {
                    const part = @min(iov.len, left);
                    assert(sock.recv_queue.consume(iov.base[0..part]) == part);
                    left -= part;
                }
                op.msg.namelen = 0;
            },
        }
        if (self.sockets[slot].partner_index != sentinel_index) self.unparkSends(sock.partner_index);
        return n;
    }

    fn capacityOf(into: Receive) usize {
        switch (into) {
            .recv => |op| return op.buf.len,
            .recvmsg => |op| {
                var total: usize = 0;
                for (op.msg.iov[0..@intCast(op.msg.iovlen)]) |iov| total += iov.len;
                return total;
            },
        }
    }

    /// Copy a datagram out. What does not fit is lost.
    fn scatter(into: Receive, bytes: []const u8) usize {
        switch (into) {
            .recv => |op| {
                const n = @min(op.buf.len, bytes.len);
                @memcpy(op.buf[0..n], bytes[0..n]);
                return n;
            },
            .recvmsg => |op| {
                var at: usize = 0;
                for (op.msg.iov[0..@intCast(op.msg.iovlen)]) |iov| {
                    const part = @min(iov.len, bytes.len - at);
                    @memcpy(iov.base[0..part], bytes[at..][0..part]);
                    at += part;
                }
                return at;
            },
        }
    }

    fn setSender(msg: *posix.msghdr, from: net.Address) void {
        const name = msg.name orelse return;
        const len = from.getOsSockLen();
        const n = @min(len, msg.namelen);
        @memcpy(@as([*]u8, @ptrCast(name))[0..n], @as([*]const u8, @ptrCast(&from.any))[0..n]);
        msg.namelen = len;
    }

    // ── Public submission methods (interface) ─────────────

    /// The descriptor must have nothing in flight. IORING_OP_CLOSE ends
    /// nothing: a recv goes on, and can still fill its buffer.
    pub fn close(self: *SimIO, op: ifc.CloseOp, c: *Completion, ud: ?*anyopaque, cb: Callback) !void {
        try self.armCompletion(c, .{ .close = op }, ud, cb);
        self.checkUnused(op.fd, c);
        const known = self.open_fds.contains(op.fd) or self.fd_paths.contains(op.fd) or
            self.pipe_endpoints.contains(op.fd) or self.fd_slots.contains(op.fd) or self.file_state.contains(op.fd);
        if (!known) return self.schedule(c, .{ .close = error.BadFileDescriptor }, 0);

        // The descriptor is gone even when close reports an error.
        self.endFd(op.fd);
        const failed = self.rng.random().float(f32) < self.config.faults.close_error_probability;
        self.schedule(c, .{ .close = if (failed) error.InputOutput else {} }, 0);
    }

    pub fn recv(self: *SimIO, op: ifc.RecvOp, c: *Completion, ud: ?*anyopaque, cb: Callback) !void {
        try self.armCompletion(c, .{ .recv = op }, ud, cb);
        self.startReceive(op.fd, c, .{ .recv = error.ConnectionResetByPeer });
    }

    pub fn recvmsg(self: *SimIO, op: ifc.RecvmsgOp, c: *Completion, ud: ?*anyopaque, cb: Callback) !void {
        try self.armCompletion(c, .{ .recvmsg = op }, ud, cb);
        self.startReceive(op.fd, c, .{ .recvmsg = error.ConnectionResetByPeer });
    }

    fn startReceive(self: *SimIO, fd: posix.fd_t, c: *Completion, fault: Result) void {
        self.receives += 1;
        const latency = self.config.faults.recv_latency_ns;
        // Fault injection — applies to socket and legacy fds alike, so
        // tests can stress every recv site uniformly.
        if (self.rng.random().float(f32) < self.config.faults.recv_error_probability) {
            return self.schedule(c, fault, latency);
        }
        const slot = self.slotForFd(fd) orelse return self.startEffect(c, latency);
        if (self.failsSpuriously(c)) return;
        const sock = &self.sockets[slot];
        if (sock.receiver) |other| {
            if (sock.datagram) return; // `nextReceiver` finds it
            self.loanOf(other).?.fail("a second receive was submitted on its socket, and either could get the data", .{});
        }
        sock.receiver = c;
        self.wakeReceiver(slot);
    }

    pub fn send(self: *SimIO, op: ifc.SendOp, c: *Completion, ud: ?*anyopaque, cb: Callback) !void {
        try self.armCompletion(c, .{ .send = op }, ud, cb);
        self.startSend(op.fd, c);
    }

    pub fn sendmsg(self: *SimIO, op: ifc.SendmsgOp, c: *Completion, ud: ?*anyopaque, cb: Callback) !void {
        try self.armCompletion(c, .{ .sendmsg = op }, ud, cb);
        self.startSend(op.fd, c);
    }

    fn startSend(self: *SimIO, fd: posix.fd_t, c: *Completion) void {
        const latency = self.config.faults.send_latency_ns;
        if (self.rng.random().float(f32) < self.config.faults.send_error_probability) {
            return self.schedule(c, sendResult(c.op, error.BrokenPipe), latency);
        }
        if (self.failsSpuriously(c)) return;
        // Descriptors that are not sockets of ours take nothing.
        const slot = self.slotForFd(fd) orelse return self.schedule(c, sendResult(c.op, 0), latency);
        const sock = &self.sockets[slot];
        if (sock.datagram) return self.schedule(c, sendResult(c.op, self.sendDatagram(slot, c.op)), latency);
        const sent = self.sendStream(slot, c.op) orelse {
            sock.parked_sends += 1; // until the partner reads
            return;
        };
        self.schedule(c, sendResult(c.op, sent), latency);
    }

    // Files. `perform` calls the `do…` function of each one.

    pub fn read(self: *SimIO, op: ifc.ReadOp, c: *Completion, ud: ?*anyopaque, cb: Callback) !void {
        try self.armCompletion(c, .{ .read = op }, ud, cb);
        const delay = self.fileOpDelay(op.fd, .read, self.config.faults.read_latency_ns);
        self.startEffect(c, delay);
    }

    pub fn write(self: *SimIO, op: ifc.WriteOp, c: *Completion, ud: ?*anyopaque, cb: Callback) !void {
        try self.armCompletion(c, .{ .write = op }, ud, cb);
        const delay = self.fileOpDelay(op.fd, .write, self.config.faults.write_latency_ns);
        self.startEffect(c, delay);
    }

    pub fn fsync(self: *SimIO, op: ifc.FsyncOp, c: *Completion, ud: ?*anyopaque, cb: Callback) !void {
        try self.armCompletion(c, .{ .fsync = op }, ud, cb);
        const delay = self.fileOpDelay(op.fd, .fsync, self.config.faults.fsync_latency_ns);
        self.startEffect(c, delay);
    }

    pub fn fallocate(self: *SimIO, op: ifc.FallocateOp, c: *Completion, ud: ?*anyopaque, cb: Callback) !void {
        try self.armCompletion(c, .{ .fallocate = op }, ud, cb);
        self.startEffect(c, self.config.faults.fallocate_latency_ns);
    }

    pub fn truncate(self: *SimIO, op: ifc.TruncateOp, c: *Completion, ud: ?*anyopaque, cb: Callback) !void {
        try self.armCompletion(c, .{ .truncate = op }, ud, cb);
        self.startEffect(c, 0);
    }

    pub fn openat(self: *SimIO, op: ifc.OpenAtOp, c: *Completion, ud: ?*anyopaque, cb: Callback) !void {
        if (op.confined) try op.checkRelative();
        try self.armCompletion(c, .{ .openat = op }, ud, cb);
        self.startEffect(c, 0);
    }

    pub fn mkdirat(self: *SimIO, op: ifc.MkdirAtOp, c: *Completion, ud: ?*anyopaque, cb: Callback) !void {
        try self.armCompletion(c, .{ .mkdirat = op }, ud, cb);
        self.startEffect(c, 0);
    }

    pub fn renameat(self: *SimIO, op: ifc.RenameAtOp, c: *Completion, ud: ?*anyopaque, cb: Callback) !void {
        try self.armCompletion(c, .{ .renameat = op }, ud, cb);
        self.startEffect(c, 0);
    }

    pub fn unlinkat(self: *SimIO, op: ifc.UnlinkAtOp, c: *Completion, ud: ?*anyopaque, cb: Callback) !void {
        try self.armCompletion(c, .{ .unlinkat = op }, ud, cb);
        self.startEffect(c, 0);
    }

    pub fn statx(self: *SimIO, op: ifc.StatxOp, c: *Completion, ud: ?*anyopaque, cb: Callback) !void {
        try self.armCompletion(c, .{ .statx = op }, ud, cb);
        self.startEffect(c, 0);
    }

    pub fn getdents(self: *SimIO, op: ifc.GetdentsOp, c: *Completion, ud: ?*anyopaque, cb: Callback) !void {
        try self.armCompletion(c, .{ .getdents = op }, ud, cb);
        self.startEffect(c, 0);
    }

    pub fn fchown(self: *SimIO, op: ifc.FchownOp, c: *Completion, ud: ?*anyopaque, cb: Callback) !void {
        try self.armCompletion(c, .{ .fchown = op }, ud, cb);
        self.startEffect(c, 0);
    }

    pub fn fchmod(self: *SimIO, op: ifc.FchmodOp, c: *Completion, ud: ?*anyopaque, cb: Callback) !void {
        try self.armCompletion(c, .{ .fchmod = op }, ud, cb);
        self.startEffect(c, 0);
    }

    pub fn open_copy_file_session(self: *SimIO, op: ifc.OpenCopyFileSessionOp, c: *Completion, ud: ?*anyopaque, cb: Callback) !void {
        try self.armCompletion(c, .{ .open_copy_file_session = op }, ud, cb);
        self.startEffect(c, 0);
        if (self.mayRunInline()) self.deliverInline(c);
    }

    pub fn copy_file_chunk(self: *SimIO, op: ifc.CopyFileChunkOp, c: *Completion, ud: ?*anyopaque, cb: Callback) !void {
        try self.armCompletion(c, .{ .copy_file_chunk = op }, ud, cb);
        self.startEffect(c, 0);
    }

    pub fn close_copy_file_session(self: *SimIO, op: ifc.CloseCopyFileSessionOp, c: *Completion, ud: ?*anyopaque, cb: Callback) !void {
        try self.armCompletion(c, .{ .close_copy_file_session = op }, ud, cb);
        self.startEffect(c, 0);
        if (self.mayRunInline()) self.deliverInline(c);
    }

    fn doRead(self: *SimIO, op: ifc.ReadOp) anyerror!usize {
        self.disk_read_ops +|= 1;
        self.disk_read_bytes +|= op.buf.len;
        if (self.takeFdFault(op.fd, "read")) |err| return err;
        const r = self.rng.random();
        // Fault injection is the higher-priority signal: when both a
        // registered content map and a fault probability fire, the fault
        // wins. BUGGIFY tests that inject `read_error_probability == 1.0`
        // against a fd with `setFileBytes` need to see `error.InputOutput`,
        // not the registered bytes.
        if (r.float(f32) < self.config.faults.read_error_probability) {
            return error.InputOutput;
        }

        // If content was registered via setFileBytes (or grown by prior
        // writes), return the union of durable+pending at the requested
        // offset. Otherwise fall through to the legacy zero-byte
        // success for callers that don't care about disk content.
        const maybe_sf = self.fileStatePtrForFd(op.fd) catch |err| {
            return err;
        };
        if (maybe_sf) |sf| {
            const off: usize = @intCast(op.offset);
            const available = @min(op.buf.len, sf.visibleLen() -| off);
            return sf.readUnion(off, op.buf[0..self.shorten(available, self.config.hostility.short_file)]);
        }

        return @as(usize, 0);
    }

    fn doWrite(self: *SimIO, op: ifc.WriteOp) anyerror!usize {
        if (self.takeFdFault(op.fd, "write")) |err| return err;
        const r = self.rng.random();
        if (r.float(f32) < self.config.faults.write_error_probability) {
            return error.NoSpaceLeft;
        }

        // Apply the write into the per-fd pending layer (auto-creating
        // the SimFile entry if missing). This models pagecache acceptance
        // — bytes are visible to subsequent reads but are NOT durable
        // until an fsync CQE lands. `crash()` will drop them.
        //
        // We populate the SimFile even when the caller has not previously
        // called `setFileBytes` so that a fully-write-driven test still
        // exercises the durability model end-to-end.
        const max_write = if (self.fd_faults.get(op.fd)) |fault| fault.max_write else op.buf.len;
        const buf = op.buf[0..@min(op.buf.len, max_write)];
        // A write to a connected datagram socket (the journal) is atomic.
        // Keep explicit max_write faults available to test broken backends.
        const datagram = op.offset == ifc.WriteOp.stream and
            if (self.open_fds.get(op.fd)) |info| info.datagram else false;
        const bytes = if (datagram) buf else buf[0..self.shorten(buf.len, self.config.hostility.short_file)];
        const sf = self.getOrPutFileStateForFd(op.fd) catch |err| {
            // Out of memory while creating the entry — surface as EIO
            // through the normal completion path so the caller's error
            // handling fires.
            const result_err = if (err == error.BadFileDescriptor) err else error.NoSpaceLeft;
            return result_err;
        };
        const off: usize = if (op.offset == ifc.WriteOp.stream) sf.visibleLen() else @intCast(op.offset);
        const end: usize = off + bytes.len;
        sf.ensurePending(self.allocator, end) catch {
            return error.NoSpaceLeft;
        };
        sf.extendPendingLen(end);
        @memcpy(sf.pending.items[off..end], bytes);
        sf.markDirtyRange(off, end);

        return bytes.len;
    }

    fn doFsync(self: *SimIO, op: ifc.FsyncOp) anyerror!void {
        const r = self.rng.random();
        var fault: ?anyerror = null;
        if (r.float(f32) < self.config.faults.fsync_error_probability) fault = error.InputOutput;
        if (self.takeFdFault(op.fd, "fsync")) |err| fault = err;
        if (fault) |err| {
            if (self.fileStatePtrForFd(op.fd) catch null) |sf| sf.losePending();
            return err;
        }
        // Success: promote dirty pending bytes into durable. This is
        // the kernel-pagecache barrier the daemon is supposed to wait
        // for before recording resume-DB completions.
        const maybe_sf = self.fileStatePtrForFd(op.fd) catch |err| {
            return err;
        };
        if (maybe_sf) |sf| {
            sf.promotePending(self.allocator) catch {
                // Allocation failure during promotePending — surface as
                // EIO so the caller's error path runs.
                return error.InputOutput;
            };
        }
        return;
    }

    fn doFallocate(self: *SimIO, op: ifc.FallocateOp) anyerror!void {
        const r = self.rng.random();
        if (r.float(f32) < self.config.faults.fallocate_unsupported_probability) {
            return error.OperationNotSupported;
        }
        if (r.float(f32) < self.config.faults.fallocate_error_probability) {
            return error.NoSpaceLeft;
        }

        const keep_size = (op.mode & linux.FALLOC.FL_KEEP_SIZE) != 0;
        const zero_range = (op.mode & linux.FALLOC.FL_ZERO_RANGE) != 0;
        const modeled_bits: i32 =
            linux.FALLOC.FL_KEEP_SIZE |
            linux.FALLOC.FL_ZERO_RANGE;

        if ((op.mode & ~modeled_bits) != 0) {
            return error.OperationNotSupported;
        }

        const off: usize = @intCast(op.offset);
        const len: usize = @intCast(op.len);

        // Supported visible behaviours:
        //   * mode 0 extends pending length with zero-filled bytes.
        //   * KEEP_SIZE allocates without changing visible bytes/length.
        //   * ZERO_RANGE zeros the byte range and extends length unless
        //     paired with KEEP_SIZE.
        //
        // Intentionally unsupported: PUNCH_HOLE, COLLAPSE_RANGE,
        // INSERT_RANGE, UNSHARE_RANGE, NO_HIDE_STALE, unknown bits, and
        // mixed range-edit modes whose sparse extent, shifting, or
        // shared-block semantics do not fit this byte-layer model.
        if (zero_range) {
            const sf = self.getOrPutFileStateForFd(op.fd) catch |err| {
                const result_err = if (err == error.BadFileDescriptor) err else error.NoSpaceLeft;
                return result_err;
            };
            sf.fillPendingBytes(self.allocator, off, len, 0, keep_size) catch {
                return error.NoSpaceLeft;
            };
        } else if (!keep_size) {
            const end = off + len;
            const sf = self.getOrPutFileStateForFd(op.fd) catch |err| {
                const result_err = if (err == error.BadFileDescriptor) err else error.NoSpaceLeft;
                return result_err;
            };
            sf.extendPendingLen(end);
        }
        return;
    }

    /// Truncate updates the simulated visible file length, but the
    /// metadata is pending until `fsync` promotes it. A later `crash()`
    /// reverts the length to the durable layer.
    fn doTruncate(self: *SimIO, op: ifc.TruncateOp) anyerror!void {
        const r = self.rng.random();
        if (r.float(f32) < self.config.faults.truncate_error_probability) {
            return error.InputOutput;
        }
        const sf = self.getOrPutFileStateForFd(op.fd) catch |err| {
            const result_err = if (err == error.BadFileDescriptor) err else error.InputOutput;
            return result_err;
        };
        sf.markPendingLen(@intCast(op.length));
        return;
    }

    fn doOpenCopySession(_: *SimIO, op: ifc.OpenCopyFileSessionOp) anyerror!void {
        const st = op.session.backendStateAs(SimCopyFileSessionState);
        if (st.open) return error.InvalidState;
        st.* = .{ .open = true };
        return;
    }

    /// Sim copy_file_chunk copies visible source bytes into the
    /// destination's pending layer when the source fd is content-aware.
    /// The copied bytes are readable immediately but need `fsync` to
    /// become durable; `crash()` drops them like write-accepted bytes.
    /// If the source fd has no SimFile state, preserve the legacy opaque
    /// full-count success used by state-machine tests that do not inspect
    /// file content.
    fn doCopyFileChunk(self: *SimIO, op: ifc.CopyFileChunkOp) anyerror!usize {
        const st = op.session.backendStateAs(SimCopyFileSessionState);
        if (!st.open or st.poisoned) return error.InvalidState;
        if (op.len == 0) return error.InvalidArgument;

        const r = self.rng.random();
        if (r.float(f32) < self.config.faults.copy_file_chunk_error_probability) {
            st.poisoned = true;
            return error.InputOutput;
        }

        const src = (self.fileStatePtrForFd(op.src_fd) catch |err| {
            return err;
        }) orelse {
            return op.len;
        };

        const in_off: usize = @intCast(op.src_offset);
        const visible = src.visibleLen();
        if (in_off >= visible) {
            return @as(usize, 0);
        }

        const copied_len = self.shorten(@min(op.len, visible - in_off), self.config.hostility.short_file);
        const scratch = self.allocator.alloc(u8, copied_len) catch {
            return error.NoSpaceLeft;
        };
        defer self.allocator.free(scratch);

        const read_n = src.readUnion(in_off, scratch);
        assert(read_n == copied_len);

        const out_off: usize = @intCast(op.dst_offset);
        const dst = self.getOrPutFileStateForFd(op.dst_fd) catch |err| {
            const result_err = if (err == error.BadFileDescriptor) err else error.NoSpaceLeft;
            return result_err;
        };
        dst.writePendingBytes(self.allocator, out_off, scratch) catch {
            return error.NoSpaceLeft;
        };

        return copied_len;
    }

    fn doCloseCopySession(_: *SimIO, op: ifc.CloseCopyFileSessionOp) anyerror!void {
        const st = op.session.backendStateAs(SimCopyFileSessionState);
        st.* = .{};
        return;
    }

    fn doOpenat(self: *SimIO, op: ifc.OpenAtOp) anyerror!posix.fd_t {
        self.settleFiles();
        const r = self.rng.random();
        if (r.float(f32) < self.config.faults.openat_error_probability) {
            return error.InputOutput;
        }

        const path = self.resolveAt(op.dir_fd, op.path) catch |err| {
            return err;
        };
        defer self.allocator.free(path);

        if (op.confined) {
            const base = self.fd_paths.get(op.dir_fd) orelse return error.BadFileDescriptor;
            if (!self.hasDir(base)) return error.NotDir;
            // Resolve from the pinned root outwards: a link must still be
            // rejected when a later component has no simulated node.
            for (path[base.len..], base.len..) |byte, index| {
                if (byte != '/' or index == base.len) continue;
                switch (self.fs_nodes.get(path[0..index]) orelse return error.FileNotFound) {
                    .dir => {},
                    .file => return error.NotDir,
                    .symlink => return error.SymLinkLoop,
                }
            }
        }
        const kind = self.fs_nodes.get(path);
        if (kind == .symlink) return error.SymLinkLoop;
        if (kind == null) {
            if (!op.flags.CREAT) return error.FileNotFound;
            if (!self.hasDir(parentPath(path))) return error.FileNotFound;
            self.putFsNode(path, .file) catch {
                return error.NoSpaceLeft;
            };
            self.setPathMode(path, .file, op.mode) catch {
                return error.NoSpaceLeft;
            };
            _ = self.getOrPutPathFileState(path) catch {
                return error.NoSpaceLeft;
            };
        } else if (op.flags.CREAT and op.flags.EXCL) {
            return error.PathAlreadyExists;
        } else if (op.flags.DIRECTORY and kind.? != .dir) {
            return error.NotDir;
        } else if (kind.? == .file and op.flags.TRUNC) {
            const sf = self.getOrPutPathFileState(path) catch {
                return error.NoSpaceLeft;
            };
            self.resetFileBytes(sf, "") catch {
                return error.NoSpaceLeft;
            };
        }

        const fd = self.newFd();
        try self.open_fds.put(self.allocator, fd, .{ .made_by = .openat });
        const owned = self.allocator.dupe(u8, path) catch {
            return error.NoSpaceLeft;
        };
        self.fd_paths.put(fd, owned) catch {
            self.allocator.free(owned);
            return error.NoSpaceLeft;
        };
        if (self.fs_nodes.get(path)) |opened_kind| {
            if (opened_kind == .dir) {
                self.fd_dir_offsets.put(fd, 0) catch {
                    _ = self.fd_paths.remove(fd);
                    self.allocator.free(owned);
                    return error.NoSpaceLeft;
                };
            }
        }
        return fd;
    }

    fn doMkdirat(self: *SimIO, op: ifc.MkdirAtOp) anyerror!void {
        const r = self.rng.random();
        if (r.float(f32) < self.config.faults.mkdirat_error_probability) {
            return error.InputOutput;
        }

        const path = self.resolveAt(op.dir_fd, op.path) catch |err| {
            return err;
        };
        defer self.allocator.free(path);
        if (self.fs_nodes.contains(path)) return error.PathAlreadyExists;
        if (!self.hasDir(parentPath(path))) return error.FileNotFound;
        self.putFsNode(path, .dir) catch {
            return error.NoSpaceLeft;
        };
        self.setPathMode(path, .dir, op.mode) catch {
            return error.NoSpaceLeft;
        };
        return;
    }

    fn doRenameat(self: *SimIO, op: ifc.RenameAtOp) anyerror!void {
        self.settleFiles();
        const r = self.rng.random();
        if (r.float(f32) < self.config.faults.renameat_error_probability) {
            return error.InputOutput;
        }
        const cross_device = self.rng.random().float(f32) < self.config.faults.renameat_exdev_probability;
        if (op.flags != 0 and op.flags != ifc.RenameAtOp.no_replace) return error.OperationNotSupported;

        const old_path = self.resolveAt(op.old_dir_fd, op.old_path) catch |err| {
            return err;
        };
        defer self.allocator.free(old_path);
        const new_path = self.resolveAt(op.new_dir_fd, op.new_path) catch |err| {
            return err;
        };
        defer self.allocator.free(new_path);
        if (cross_device and !std.mem.eql(u8, parentPath(old_path), parentPath(new_path))) return error.RenameAcrossMountPoints;

        const kind = self.fs_nodes.get(old_path) orelse {
            return error.FileNotFound;
        };
        if (!self.hasDir(parentPath(new_path))) return error.FileNotFound;
        if (op.flags == ifc.RenameAtOp.no_replace and self.fs_nodes.contains(new_path)) return error.PathAlreadyExists;
        const metadata = self.fs_metadata.get(old_path) orelse SimMetadata.default(kind);

        self.removeFsNode(old_path);
        self.putFsNode(new_path, kind) catch {
            return error.NoSpaceLeft;
        };
        self.putMetadata(new_path, metadata) catch {
            return error.NoSpaceLeft;
        };
        self.movePathFileState(old_path, new_path) catch {
            return error.NoSpaceLeft;
        };
        return;
    }

    fn doUnlinkat(self: *SimIO, op: ifc.UnlinkAtOp) anyerror!void {
        self.settleFiles();
        const r = self.rng.random();
        if (r.float(f32) < self.config.faults.unlinkat_error_probability) {
            return error.InputOutput;
        }

        const path = self.resolveAt(op.dir_fd, op.path) catch |err| {
            return err;
        };
        defer self.allocator.free(path);
        const kind = self.fs_nodes.get(path) orelse {
            return error.FileNotFound;
        };
        const remove_dir = (op.flags & posix.AT.REMOVEDIR) != 0;
        if (remove_dir and kind != .dir) return error.NotDir;
        if (!remove_dir and kind == .dir) return error.IsDir;
        if (remove_dir and self.hasChild(path)) return error.DirNotEmpty;

        self.removeFsNode(path);
        if (kind == .file) self.removePathFileState(path);
        return;
    }

    fn doStatx(self: *SimIO, op: ifc.StatxOp) anyerror!void {
        const r = self.rng.random();
        if (r.float(f32) < self.config.faults.statx_error_probability) {
            return error.InputOutput;
        }

        // The cache verifies the opened file by descriptor. For this
        // operation an empty path refers to the fd itself.
        const by_fd = op.path.len == 0 and op.flags & linux.AT.EMPTY_PATH != 0;
        if (by_fd and !self.fd_paths.contains(op.dir_fd)) {
            // A raw descriptor seeded with `setFileBytes`, not opened
            // through the simulated path namespace.
            if (self.closed_fds.contains(op.dir_fd)) return error.BadFileDescriptor;
            const sf = self.file_state.getPtr(op.dir_fd) orelse return error.BadFileDescriptor;
            op.buf.* = std.mem.zeroes(linux.Statx);
            op.buf.mask = op.mask;
            op.buf.blksize = 4096;
            op.buf.nlink = 1;
            op.buf.mode = linux.S.IFREG | 0o644;
            op.buf.ino = @as(u64, @intCast(@max(0, @as(i64, op.dir_fd)))) +% 1;
            op.buf.size = @intCast(sf.pending_len orelse sf.durable.items.len);
            op.buf.blocks = self.config.file_blocks;
            setStatxDevice(&op.buf.*, sf.device);
            return;
        }
        const path = if (by_fd)
            try self.allocator.dupe(u8, self.fd_paths.get(op.dir_fd) orelse return error.BadFileDescriptor)
        else
            try self.resolveAt(op.dir_fd, op.path);
        defer self.allocator.free(path);

        const kind = self.fs_nodes.get(path) orelse {
            return error.FileNotFound;
        };

        op.buf.* = std.mem.zeroes(linux.Statx);
        const metadata = self.fs_metadata.get(path) orelse SimMetadata.default(kind);
        op.buf.mask = op.mask;
        op.buf.blksize = 4096;
        op.buf.nlink = 1;
        op.buf.uid = metadata.uid;
        op.buf.gid = metadata.gid;
        op.buf.mode = switch (kind) {
            .file => linux.S.IFREG | metadata.mode,
            .dir => linux.S.IFDIR | metadata.mode,
            .symlink => linux.S.IFLNK | metadata.mode,
        };
        op.buf.ino = std.hash.Wyhash.hash(0, path);
        const file_state = self.path_file_state.getPtr(path);
        op.buf.size = if (kind == .file)
            @intCast(if (file_state) |sf| sf.visibleLen() else 0)
        else
            0;
        op.buf.blocks = self.config.file_blocks;
        if (file_state) |sf| setStatxDevice(&op.buf.*, sf.device);
        return;
    }

    fn setStatxDevice(info: *linux.Statx, device: ?u64) void {
        const value = device orelse return;
        info.dev_major = @truncate(value >> 32);
        info.dev_minor = @truncate(value);
    }

    fn doFchown(self: *SimIO, op: ifc.FchownOp) anyerror!void {
        const r = self.rng.random();
        if (r.float(f32) < self.config.faults.fchown_error_probability) {
            return error.PermissionDenied;
        }
        self.setFdOwner(op.fd, op.uid, op.gid) catch |err| {
            return err;
        };
        return;
    }

    fn doFchmod(self: *SimIO, op: ifc.FchmodOp) anyerror!void {
        const r = self.rng.random();
        if (r.float(f32) < self.config.faults.fchmod_error_probability) {
            return error.PermissionDenied;
        }
        self.setFdMode(op.fd, op.mode) catch |err| {
            return err;
        };
        return;
    }

    fn doGetdents(self: *SimIO, op: ifc.GetdentsOp) anyerror!usize {
        const r = self.rng.random();
        if (r.float(f32) < self.config.faults.getdents_error_probability) {
            return error.InputOutput;
        }

        const dir_path = self.fd_paths.get(op.fd) orelse {
            return error.BadFileDescriptor;
        };
        if (!self.hasDir(dir_path)) {
            return error.NotDir;
        }

        const start_index = self.fd_dir_offsets.get(op.fd) orelse 0;
        var seen: usize = 0;
        var emitted: usize = 0;
        var out: usize = 0;
        var iter = self.fs_nodes.iterator();
        while (iter.next()) |entry| {
            const child_path = entry.key_ptr.*;
            const name = directChildName(dir_path, child_path) orelse continue;
            if (seen < start_index) {
                seen += 1;
                continue;
            }

            const next = ifc.appendDirent64(
                op.buf,
                out,
                @as(u64, 1 + seen),
                @as(u64, seen + 1),
                direntType(entry.value_ptr.*),
                name,
            ) orelse {
                if (out == 0) {
                    return error.InvalidArgument;
                }
                break;
            };
            out = next;
            seen += 1;
            emitted += 1;
        }

        self.fd_dir_offsets.put(op.fd, start_index + emitted) catch {
            return error.NoSpaceLeft;
        };
        return out;
    }

    pub fn socket(self: *SimIO, op: ifc.SocketOp, c: *Completion, ud: ?*anyopaque, cb: Callback) !void {
        try self.armCompletion(c, .{ .socket = op }, ud, cb);
        if (self.failsSpuriously(c)) return;
        // Consume a pre-prepared fd if any, so tests can script which
        // fd the caller's next `socket()` resolves to.
        const fd = if (self.prepared_socket_fds.items.len > 0)
            self.prepared_socket_fds.orderedRemove(0)
        else
            self.newFd();
        const kind = op.sock_type & 0xf;
        const made: anyerror!posix.fd_t = if (self.open_fds.put(self.allocator, fd, .{
            .made_by = .socket,
            .datagram = kind == posix.SOCK.DGRAM,
        })) |_| fd else |err| err;
        self.schedule(c, .{ .socket = made }, 0);
    }

    pub fn connect(self: *SimIO, op: ifc.ConnectOp, c: *Completion, ud: ?*anyopaque, cb: Callback) !void {
        try self.armCompletion(c, .{ .connect = op }, ud, cb);
        const faults = self.config.faults;
        const r = self.rng.random();
        if (r.float(f32) < faults.connect_error_probability) {
            return self.schedule(c, .{ .connect = error.ConnectionRefused }, 0);
        }
        if (self.failsSpuriously(c)) return;

        const stalls = faults.connect_stall_probability > 0 and r.float(f32) < faults.connect_stall_probability;
        const late = if (op.deadline_ns) |deadline| faults.connect_latency_ns > deadline else false;
        if (stalls or late) {
            const deadline = op.deadline_ns orelse return self.parkUntilWoken(c);
            return self.schedule(c, .{ .connect = error.ConnectionTimedOut }, deadline);
        }
        self.schedule(c, .{ .connect = self.doConnect(op) }, faults.connect_latency_ns);
        if (faults.connect_latency_ns == 0 and self.mayRunInline()) self.deliverInline(c);
    }

    fn doConnect(self: *SimIO, op: ifc.ConnectOp) !void {
        const info = self.open_fds.get(op.fd) orelse return;
        if (info.datagram) {
            // Without a free slot this socket stays silent.
            const slot = self.slotForFd(op.fd) orelse self.allocSocketSlot(op.fd) catch return;
            self.sockets[slot].datagram = true;
            self.sockets[slot].remote = op.addr;
            return;
        }
        if (self.slotForFd(op.fd)) |slot| {
            if (self.partnerOf(slot) != null) return; // one half of a socketpair
        }
        // Script a local service with a prepared socketpair. A Unix
        // pathname cannot match an IP listener or supply a port.
        if (op.addr.any.family == posix.AF.UNIX) return error.FileNotFound;
        const listener = self.findBound(op.addr, false) orelse
            return if (self.has_network) error.ConnectionRefused else {};

        const client = self.slotForFd(op.fd) orelse try self.allocSocketSlot(op.fd);
        const server = try self.allocSocketSlot(self.newFd());
        self.link(client, server);
        const from = self.sockets[client].local orelse self.ephemeralAddress();
        self.sockets[client].local = from;
        self.sockets[client].remote = op.addr;
        self.sockets[server].local = op.addr;
        self.sockets[server].remote = from;
        try self.sockets[listener].backlog.append(self.allocator, server);
        self.completeAccept(listener);
    }

    /// The socket that receives what is sent to `address`.
    fn findBound(self: *const SimIO, address: net.Address, datagram: bool) ?u32 {
        for (self.sockets, 0..) |*sock, i| {
            if (!sock.in_use or sock.closed or sock.datagram != datagram) continue;
            if (!datagram and !sock.listening) continue;
            const local = sock.local orelse continue;
            if (local.getPort() != address.getPort()) continue;
            if (local.eql(address) or isAnyAddress(local)) return @intCast(i);
        }
        return null;
    }

    fn isAnyAddress(address: net.Address) bool {
        var any = address;
        any.setPort(0);
        return any.eql(net.Address.initIp4(.{ 0, 0, 0, 0 }, 0)) or
            any.eql(net.Address.initIp6(@splat(0), 0, 0, 0));
    }

    fn ephemeralAddress(self: *SimIO) net.Address {
        defer self.next_port +%= 1;
        return net.Address.initIp4(.{ 127, 0, 0, 1 }, self.next_port);
    }

    /// Accepts connections from `connect` calls on the same `SimIO` if the
    /// socket was bound and listens. Otherwise nothing will ever arrive.
    pub fn accept(self: *SimIO, op: ifc.AcceptOp, c: *Completion, ud: ?*anyopaque, cb: Callback) !void {
        try self.armCompletion(c, .{ .accept = op }, ud, cb);
        self.parkUntilWoken(c);
        const slot = self.slotForFd(op.fd) orelse return;
        const sock = &self.sockets[slot];
        if (!sock.listening) return;
        if (sock.acceptor) |other| self.loanOf(other).?.fail("a second accept was submitted on its socket", .{});
        sock.acceptor = c;
        self.completeAccept(slot);
    }

    /// Give the oldest connection in the backlog to the accept in flight.
    fn completeAccept(self: *SimIO, listener: u32) void {
        const sock = &self.sockets[listener];
        const c = sock.acceptor orelse return;
        const loan = self.loanOf(c).?;
        const idx = loan.heap_index orelse return;
        if (self.pending[idx].deadline_ns != std.math.maxInt(u64)) return; // has a connection
        if (sock.backlog.items.len == 0) return;

        const server = &self.sockets[sock.backlog.orderedRemove(0)];
        const from = server.remote.?;
        self.open_fds.put(self.allocator, server.fd, .{ .made_by = .accept }) catch @panic("out of memory");
        if (loan.op.accept.addr) |buffer| {
            buffer.len = from.getOsSockLen();
            @memcpy(std.mem.asBytes(&buffer.storage)[0..buffer.len], @as([*]const u8, @ptrCast(&from.any))[0..buffer.len]);
        }
        _ = self.removeAt(idx);
        self.schedule(c, .{ .accept = .{ .fd = server.fd, .addr = from } }, 0);
    }

    /// Only a socket that came from the `socket` operation has an address.
    /// For any other descriptor this just succeeds.
    pub fn bind(self: *SimIO, op: ifc.BindOp, c: *Completion, ud: ?*anyopaque, cb: Callback) !void {
        try self.armCompletion(c, .{ .bind = op }, ud, cb);
        if (self.failsSpuriously(c)) return;
        self.schedule(c, .{ .bind = self.doBind(op) }, 0);
    }

    fn doBind(self: *SimIO, op: ifc.BindOp) !void {
        const info = self.open_fds.get(op.fd) orelse return;
        var address = op.addr;
        if (self.vpn_down and !isAnyAddress(address) and !address_mod.isLoopback(&address)) return error.AddressNotAvailable;
        if (address.getPort() == 0) address.setPort(self.ephemeralAddress().getPort());
        for (self.sockets) |*sock| {
            if (!sock.in_use or sock.closed or sock.datagram != info.datagram) continue;
            if (sock.partner_index != sentinel_index) continue; // a connection
            if (sock.local) |local| if (local.eql(address)) return error.AddressInUse;
        }
        const slot = self.slotForFd(op.fd) orelse self.allocSocketSlot(op.fd) catch return;
        self.sockets[slot].datagram = info.datagram;
        self.sockets[slot].local = address;
    }

    pub fn listen(self: *SimIO, op: ifc.ListenOp, c: *Completion, ud: ?*anyopaque, cb: Callback) !void {
        try self.armCompletion(c, .{ .listen = op }, ud, cb);
        if (self.failsSpuriously(c)) return;
        if (self.slotForFd(op.fd)) |slot| {
            self.sockets[slot].listening = true;
            self.has_network = true;
        }
        self.schedule(c, .{ .listen = {} }, 0);
    }

    /// The address that a socket got from `bind` or `connect`. The simulated
    /// `getsockname`.
    pub fn localAddress(self: *const SimIO, fd: posix.fd_t) ?net.Address {
        return self.sockets[self.slotForFd(fd) orelse return null].local;
    }

    pub fn setsockopt(self: *SimIO, op: ifc.SetsockoptOp, c: *Completion, ud: ?*anyopaque, cb: Callback) !void {
        try self.armCompletion(c, .{ .setsockopt = op }, ud, cb);
        if (self.failsSpuriously(c)) return;
        self.schedule(c, .{ .setsockopt = self.setOption(op) }, 0);
    }

    fn setOption(self: *SimIO, op: ifc.SetsockoptOp) !void {
        if (op.level != posix.SOL.SOCKET or op.optname != posix.bind_to_device) return;
        const loopback = std.mem.eql(u8, std.mem.sliceTo(op.optval, 0), "lo");
        if (!loopback and self.vpn_down) return error.NoDevice;
        if (self.open_fds.getPtr(op.fd)) |info| info.device = if (loopback) .loopback else .vpn;
    }

    pub fn timeout(self: *SimIO, op: ifc.TimeoutOp, c: *Completion, ud: ?*anyopaque, cb: Callback) !void {
        try self.armCompletion(c, .{ .timeout = op }, ud, cb);
        self.schedule(c, .{ .timeout = {} }, op.ns);
    }

    pub fn poll(self: *SimIO, op: ifc.PollOp, c: *Completion, ud: ?*anyopaque, cb: Callback) !void {
        try self.armCompletion(c, .{ .poll = op }, ud, cb);
        self.parkUntilWoken(c);
        self.wakePoll(self.loanOf(c).?);
    }

    fn wakePolls(self: *SimIO) void {
        for (self.loans.items) |*loan| {
            if (loan.op == .poll) self.wakePoll(loan);
        }
    }

    fn wakePoll(self: *SimIO, loan: *const Loan) void {
        const idx = loan.heap_index orelse return;
        if (self.pending[idx].deadline_ns != std.math.maxInt(u64)) return; // has a result
        const events = self.readyEvents(loan.op.poll);
        if (events == 0) return;
        const c = loan.completion;
        _ = self.removeAt(idx);
        self.schedule(c, .{ .poll = events }, 0);
    }

    fn readyEvents(self: *SimIO, op: ifc.PollOp) u32 {
        if (self.slotForFd(op.fd)) |slot| {
            var events: u32 = 0;
            if (self.isReadable(slot)) events |= posix.POLL.IN;
            if (self.partnerOf(slot)) |partner| {
                if (partner.closed) events |= posix.POLL.HUP;
                if (partner.recv_queue.count < partner.recv_queue.buf.len) events |= posix.POLL.OUT;
            } else events |= posix.POLL.OUT;
            return events & (op.events | @as(u32, posix.POLL.HUP));
        }
        if (op.fd >= self.first_fd) return op.events; // a file is always ready
        // Not one of ours, such as an eventfd that a thread writes to.
        var fds = [_]std.posix.pollfd{.{ .fd = op.fd, .events = @intCast(op.events), .revents = 0 }};
        _ = std.posix.poll(&fds, 0) catch return 0;
        const revents: u16 = @bitCast(fds[0].revents);
        if (revents & @as(u16, @bitCast(@as(i16, posix.POLL.NVAL))) == 0) {
            self.real_fds.put(self.allocator, op.fd, {}) catch @panic("out of memory");
        }
        return revents;
    }

    /// Result of a BUGGIFY fault injection — describes the op kind that
    /// got its result mutated, for telemetry/logging on the simulator side.
    pub const BuggifyHit = struct {
        op_tag: std.meta.Tag(Operation),
    };

    /// Replace the result of a randomly-chosen in-flight heap entry with
    /// a fault appropriate to its op type. Returns the op kind whose
    /// result was overridden so the simulator can log "fault injected:
    /// <op>", or `null` if no schedulable entry was available.
    ///
    /// Heap order is unchanged (deadline isn't touched), so the entry
    /// fires at its original time but with the fault result. Parked
    /// completions are not eligible (they're not in the heap), and the
    /// `accept` sentinel deadline (`u64.maxInt`) is skipped.
    pub fn injectRandomFault(self: *SimIO, rng: *std.Random.DefaultPrng) ?BuggifyHit {
        if (self.pending_len == 0) return null;
        // Probe a few entries. Some cannot fail: a kernel never ends a timer,
        // a poll or a cancel with an error of its own, and a result that
        // holds a new descriptor is too late to change.
        for (0..8) |_| {
            const idx = rng.random().uintLessThan(u32, self.pending_len);
            const entry = &self.pending[idx];
            if (entry.deadline_ns == std.math.maxInt(u64)) continue;
            const op = self.loanOf(entry.completion).?.op;
            switch (op) {
                .timeout, .poll, .cancel => continue,
                else => {},
            }
            if (entry.result) |result| if (newFdIn(result) != null) continue;
            entry.result = buggifyResultFor(op);
            return .{ .op_tag = op };
        }
        return null;
    }

    /// Cancel an in-flight operation by completion pointer.
    ///
    /// If the cancel wins, it reports success and the target ends with
    /// `error.OperationCanceled`. If the target could not be stopped any
    /// more, it ends normally, and the cancel reports
    /// `error.OperationNotFound` or `error.AlreadyCompleted`. The two
    /// callbacks can come in either order, and can run inside this call.
    pub fn cancel(self: *SimIO, op: ifc.CancelOp, c: *Completion, ud: ?*anyopaque, cb: Callback) !void {
        const target = op.target;
        try self.armCompletion(c, .{ .cancel = op }, ud, cb);

        if (!self.isInFlight(target)) {
            self.schedule(c, .{ .cancel = error.OperationNotFound }, 0);
            if (self.mayRunInline()) self.deliverInline(c);
            return;
        }
        const cancel_serial = self.loanOf(c).?.serial;
        const lost = if (self.chance(0.5)) error.AlreadyCompleted else error.OperationNotFound;
        const uncancellable = self.isUncancellableDiskOp(target);
        const stopped = if (uncancellable) false else self.tryCancel(target);
        self.schedule(c, .{ .cancel = if (stopped) {} else lost }, 0);

        if (!uncancellable and self.mayRunInline()) self.deliverInline(target);
        // The callback may have submitted something new on either one.
        if (self.loanOf(c)) |own| {
            if (own.serial == cancel_serial and self.mayRunInline()) self.deliverInline(c);
        }
    }

    fn isUncancellableDiskOp(self: *const SimIO, c: *Completion) bool {
        const loan = self.loanOf(c) orelse return false;
        switch (loan.op) {
            .read, .write, .fsync, .fallocate, .truncate => {},
            else => return false,
        }
        if (self.config.faults.uncancellable_disk) return true;
        for (kernel_loans.fdsOf(loan.op)) |maybe_fd| {
            const fd = maybe_fd orelse continue;
            if (self.uncancellable_fds.contains(fd)) return true;
        }
        return false;
    }

    /// End an operation early. Returns false if it completes normally.
    fn tryCancel(self: *SimIO, c: *Completion) bool {
        const loan = self.loanOf(c).?;
        const op = loan.op;
        if (loan.heap_index) |idx| {
            if (self.pending[idx].result != null) {
                if (isMultishot(op) and newFdIn(self.pending[idx].result.?) != null) {
                    // It ends after it has delivered this connection.
                    loan.ending = true;
                    self.expedite(idx);
                    self.forgetWaiter(c, op);
                    return true;
                }
                if (self.isTooLateToCancel(idx)) {
                    self.expedite(idx);
                    return false;
                }
            } else if (self.pending[idx].deadline_ns != std.math.maxInt(u64) and
                self.chance(self.config.hostility.cancel_loses))
            {
                const result = self.perform(c); // may move heap entries
                const at = self.loanOf(c).?.heap_index.?;
                self.pending[at].result = result;
                self.expedite(at);
                return false;
            }
            _ = self.removeAt(self.loanOf(c).?.heap_index.?);
        } else if (op == .send or op == .sendmsg) {
            self.sockets[self.slotForFd(kernel_loans.fdsOf(op)[0].?).?].parked_sends -= 1;
        }
        self.scheduleCloseReset(c, cancelResultFor(op));
        self.forgetWaiter(c, op);
        return true;
    }

    /// The work is done, so report it without the simulated latency.
    fn expedite(self: *SimIO, idx: u32) void {
        if (self.pending[idx].deadline_ns <= self.now_ns) return;
        var entry = self.removeAt(idx);
        entry.deadline_ns = self.now_ns;
        self.pushPending(entry);
    }

    fn isTooLateToCancel(self: *SimIO, idx: u32) bool {
        const entry = &self.pending[idx];
        const result = entry.result.?;
        // Something happened that the caller has to know about.
        if (newFdIn(result) != null or bytesMoved(result) > 0 or isError(result)) {
            return entry.deadline_ns <= self.now_ns or !isError(result);
        }
        if (entry.deadline_ns > self.now_ns) return false;
        return self.chance(self.config.hostility.cancel_loses);
    }
};

fn isMultishot(op: Operation) bool {
    return op == .accept and op.accept.multishot and op.accept.addr == null;
}

fn usesFd(op: Operation, fd: posix.fd_t) bool {
    const fds = kernel_loans.fdsOf(op);
    return fds[0] == fd or fds[1] == fd;
}

fn copySession(op: Operation) ?*ifc.CopyFileSession {
    return switch (op) {
        inline .open_copy_file_session, .copy_file_chunk, .close_copy_file_session => |o| o.session,
        else => null,
    };
}

/// The descriptor that the owner has to close once it gets this result.
fn newFdIn(result: Result) ?posix.fd_t {
    return switch (result) {
        .socket, .openat => |r| r catch null,
        .accept => |r| if (r) |accepted| accepted.fd else |_| null,
        else => null,
    };
}

fn bytesMoved(result: Result) usize {
    return switch (result) {
        .recv, .send, .recvmsg, .sendmsg, .read, .write, .getdents, .copy_file_chunk => |r| r catch 0,
        else => 0,
    };
}

fn isError(result: Result) bool {
    switch (result) {
        inline else => |r| {
            _ = r catch return true;
            return false;
        },
    }
}

fn isCanceled(result: Result) bool {
    switch (result) {
        inline else => |r| {
            _ = r catch |err| return err == error.OperationCanceled;
            return false;
        },
    }
}

fn cancelResultFor(op: Operation) Result {
    return switch (op) {
        .none => .{ .timeout = error.OperationCanceled },
        .recv => .{ .recv = error.OperationCanceled },
        .send => .{ .send = error.OperationCanceled },
        .recvmsg => .{ .recvmsg = error.OperationCanceled },
        .sendmsg => .{ .sendmsg = error.OperationCanceled },
        .read => .{ .read = error.OperationCanceled },
        .write => .{ .write = error.OperationCanceled },
        .fsync => .{ .fsync = error.OperationCanceled },
        .close => .{ .close = error.OperationCanceled },
        .fallocate => .{ .fallocate = error.OperationCanceled },
        .truncate => .{ .truncate = error.OperationCanceled },
        .openat => .{ .openat = error.OperationCanceled },
        .mkdirat => .{ .mkdirat = error.OperationCanceled },
        .renameat => .{ .renameat = error.OperationCanceled },
        .unlinkat => .{ .unlinkat = error.OperationCanceled },
        .statx => .{ .statx = error.OperationCanceled },
        .getdents => .{ .getdents = error.OperationCanceled },
        .open_copy_file_session => .{ .open_copy_file_session = error.OperationCanceled },
        .copy_file_chunk => .{ .copy_file_chunk = error.OperationCanceled },
        .close_copy_file_session => .{ .close_copy_file_session = error.OperationCanceled },
        .fchown => .{ .fchown = error.OperationCanceled },
        .fchmod => .{ .fchmod = error.OperationCanceled },
        .socket => .{ .socket = error.OperationCanceled },
        .connect => .{ .connect = error.OperationCanceled },
        .accept => .{ .accept = error.OperationCanceled },
        .bind => .{ .bind = error.OperationCanceled },
        .listen => .{ .listen = error.OperationCanceled },
        .setsockopt => .{ .setsockopt = error.OperationCanceled },
        .timeout => .{ .timeout = error.OperationCanceled },
        .poll => .{ .poll = error.OperationCanceled },
        .cancel => .{ .cancel = error.OperationCanceled },
    };
}

/// Per-op fault chosen by BUGGIFY. The errors are picked to match what
/// the kernel would surface for the corresponding syscall under stress
/// (transient network failure, EIO on disk, ENOSPC on write, etc.).
fn buggifyResultFor(op: Operation) Result {
    return switch (op) {
        .none => .{ .timeout = error.UnknownOperation },
        .recv => .{ .recv = error.ConnectionResetByPeer },
        .send => .{ .send = error.BrokenPipe },
        .recvmsg => .{ .recvmsg = error.ConnectionResetByPeer },
        .sendmsg => .{ .sendmsg = error.BrokenPipe },
        .read => .{ .read = error.InputOutput },
        .write => .{ .write = error.NoSpaceLeft },
        .fsync => .{ .fsync = error.InputOutput },
        .close => .{ .close = error.InputOutput },
        .fallocate => .{ .fallocate = error.NoSpaceLeft },
        .truncate => .{ .truncate = error.InputOutput },
        .openat => .{ .openat = error.InputOutput },
        .mkdirat => .{ .mkdirat = error.InputOutput },
        .renameat => .{ .renameat = error.InputOutput },
        .unlinkat => .{ .unlinkat = error.InputOutput },
        .statx => .{ .statx = error.InputOutput },
        .getdents => .{ .getdents = error.InputOutput },
        .open_copy_file_session => .{ .open_copy_file_session = error.InputOutput },
        .copy_file_chunk => .{ .copy_file_chunk = error.InputOutput },
        .close_copy_file_session => .{ .close_copy_file_session = error.InputOutput },
        .fchown => .{ .fchown = error.PermissionDenied },
        .fchmod => .{ .fchmod = error.PermissionDenied },
        .socket => .{ .socket = error.ProcessFdQuotaExceeded },
        .connect => .{ .connect = error.ConnectionRefused },
        .accept => .{ .accept = error.ConnectionAborted },
        // bind/listen/setsockopt aren't naturally fault-prone in the
        // simulator (no I/O wait, no flaky-network surface). Pick
        // plausible local-failure errnos so callers' switch arms
        // exercise the error branch when BUGGIFY hits.
        .bind => .{ .bind = error.AddressInUse },
        .listen => .{ .listen = error.AddressInUse },
        .setsockopt => .{ .setsockopt = error.InvalidArgument },
        .timeout => .{ .timeout = error.OperationCanceled },
        .poll => .{ .poll = error.OperationCanceled },
        .cancel => .{ .cancel = error.OperationCanceled },
    };
}

// ── Tests ─────────────────────────────────────────────────

const testing = std.testing;

const TestCtx = struct {
    calls: u32 = 0,
    last_result: ?Result = null,
};

fn testCallback(
    userdata: ?*anyopaque,
    _: *Completion,
    result: Result,
) CallbackAction {
    const ctx: *TestCtx = @ptrCast(@alignCast(userdata.?));
    ctx.last_result = result;
    ctx.calls += 1;
    return .disarm;
}

test "SimIO timeout fires after specified delay" {
    var io = try SimIO.init(testing.allocator, .{ .hostility = .none });
    defer io.deinit();

    var c = Completion{};
    var ctx = TestCtx{};
    try io.timeout(.{ .ns = 1_000_000 }, &c, &ctx, testCallback);

    // No fire yet (now_ns = 0, deadline = 1_000_000).
    try io.tick(0);
    try testing.expectEqual(@as(u32, 0), ctx.calls);

    // Halfway — still no fire.
    try io.advance(500_000);
    try testing.expectEqual(@as(u32, 0), ctx.calls);

    // Past the deadline — fires once.
    try io.advance(600_000);
    try testing.expectEqual(@as(u32, 1), ctx.calls);
    switch (ctx.last_result.?) {
        .timeout => |r| try r,
        else => try testing.expect(false),
    }
}

test "SimIO multiple timeouts deliver in deadline order" {
    var io = try SimIO.init(testing.allocator, .{ .hostility = .none });
    defer io.deinit();

    const N: u32 = 8;
    var completions: [N]Completion = @splat(Completion{});

    const OrderLog = struct {
        slots: [N]u32 = @splat(0),
        next_index: u32 = 0,
    };
    var log = OrderLog{};

    // Submit timeouts in submission order 0..N-1, but with deadlines that
    // run from N down to 1 — so the *delivery* order should be the reverse
    // of the *submission* order.
    const cb = struct {
        fn cb(ud: ?*anyopaque, c: *Completion, _: Result) CallbackAction {
            const owner: *OrderLog = @ptrCast(@alignCast(ud.?));
            const base_addr = @intFromPtr(c) - @intFromPtr(&completions_for_test[0]);
            const idx: u32 = @intCast(base_addr / @sizeOf(Completion));
            owner.slots[owner.next_index] = idx;
            owner.next_index += 1;
            return .disarm;
        }
    }.cb;
    completions_for_test = &completions;

    var i: u32 = 0;
    while (i < N) : (i += 1) {
        try io.timeout(.{ .ns = (N - i) * 1_000_000 }, &completions[i], &log, cb);
    }

    try io.advance(N * 1_000_000 + 1);
    try testing.expectEqual(N, log.next_index);
    // The deadline schedule was N, N-1, ..., 1 ms — so callback i=N-1
    // fires first (deadline 1 ms), down to i=0 last (deadline N ms).
    var k: u32 = 0;
    while (k < N) : (k += 1) {
        try testing.expectEqual(N - 1 - k, log.slots[k]);
    }
}

// File-scope mutable so the inline test callback can derive a slot index
// from the completion pointer arithmetic.
var completions_for_test: []Completion = &.{};

test "SimIO recv with fault probability 1.0 always errors" {
    var io = try SimIO.init(testing.allocator, .{
        .hostility = .none,
        .seed = 12345,
        .faults = .{ .recv_error_probability = 1.0 },
    });
    defer io.deinit();

    var buf: [16]u8 = undefined;
    var c = Completion{};
    var ctx = TestCtx{};
    try io.recv(.{ .fd = 7, .buf = &buf }, &c, &ctx, testCallback);
    try io.tick(0);

    try testing.expectEqual(@as(u32, 1), ctx.calls);
    switch (ctx.last_result.?) {
        .recv => |r| try testing.expectError(error.ConnectionResetByPeer, r),
        else => try testing.expect(false),
    }
}

test "SimIO connect with fault probability 0.0 always succeeds" {
    var io = try SimIO.init(testing.allocator, .{
        .hostility = .none,
        .seed = 1,
        .faults = .{ .connect_error_probability = 0.0 },
    });
    defer io.deinit();

    var c = Completion{};
    var ctx = TestCtx{};
    const addr = try net.Address.parseIp4("127.0.0.1", 6881);
    try io.connect(.{ .fd = 3, .addr = addr }, &c, &ctx, testCallback);
    try io.tick(0);

    try testing.expectEqual(@as(u32, 1), ctx.calls);
    switch (ctx.last_result.?) {
        .connect => |r| try r,
        else => try testing.expect(false),
    }
}

test "SimIO PendingQueueFull when capacity exhausted" {
    var io = try SimIO.init(testing.allocator, .{ .hostility = .none, .pending_capacity = 4 });
    defer io.deinit();

    var completions: [5]Completion = @splat(Completion{});
    var ctx = TestCtx{};

    var i: usize = 0;
    while (i < 4) : (i += 1) {
        try io.timeout(.{ .ns = 1_000_000_000 }, &completions[i], &ctx, testCallback);
    }
    try testing.expectError(
        error.PendingQueueFull,
        io.timeout(.{ .ns = 1_000_000_000 }, &completions[4], &ctx, testCallback),
    );
    try io.advance(1_000_000_000);
}

test "SimIO cancel removes target and delivers OperationCanceled" {
    var io = try SimIO.init(testing.allocator, .{ .hostility = .none });
    defer io.deinit();

    var target = Completion{};
    var canceller = Completion{};

    const TestState = struct {
        target_calls: u32 = 0,
        target_result: ?Result = null,
        cancel_calls: u32 = 0,
        cancel_result: ?Result = null,
    };
    var state = TestState{};

    const target_cb = struct {
        fn cb(ud: ?*anyopaque, _: *Completion, result: Result) CallbackAction {
            const s: *TestState = @ptrCast(@alignCast(ud.?));
            s.target_calls += 1;
            s.target_result = result;
            return .disarm;
        }
    }.cb;
    const cancel_cb = struct {
        fn cb(ud: ?*anyopaque, _: *Completion, result: Result) CallbackAction {
            const s: *TestState = @ptrCast(@alignCast(ud.?));
            s.cancel_calls += 1;
            s.cancel_result = result;
            return .disarm;
        }
    }.cb;

    var buf: [16]u8 = undefined;
    try io.recv(.{ .fd = 7, .buf = &buf }, &target, &state, target_cb);
    try io.cancel(.{ .target = &target }, &canceller, &state, cancel_cb);

    try io.tick(0);

    try testing.expectEqual(@as(u32, 1), state.target_calls);
    try testing.expectEqual(@as(u32, 1), state.cancel_calls);
    switch (state.target_result.?) {
        .recv => |r| try testing.expectError(error.OperationCanceled, r),
        else => try testing.expect(false),
    }
    switch (state.cancel_result.?) {
        .cancel => |r| try r,
        else => try testing.expect(false),
    }
}

test "SimIO cancel returns OperationNotFound for unsubmitted target" {
    var io = try SimIO.init(testing.allocator, .{ .hostility = .none });
    defer io.deinit();

    var unsubmitted = Completion{};
    var canceller = Completion{};
    var ctx = TestCtx{};

    try io.cancel(.{ .target = &unsubmitted }, &canceller, &ctx, testCallback);
    try io.tick(0);

    try testing.expectEqual(@as(u32, 1), ctx.calls);
    switch (ctx.last_result.?) {
        .cancel => |r| try testing.expectError(error.OperationNotFound, r),
        else => try testing.expect(false),
    }
}

test "SimIO bind/listen/setsockopt deliver synchronous-success" {
    // SimIO doesn't model real socket binding — bind/listen/setsockopt
    // succeed inline through `schedule(.., 0)` and the result fires on
    // the next `advance(1)`. This mirrors the truncate path: useful as a
    // no-fault stub so listener bring-up code under test exercises the
    // happy path without needing a real ring.
    var io = try SimIO.init(testing.allocator, .{ .hostility = .none });
    defer io.deinit();

    const addr = try net.Address.parseIp4("127.0.0.1", 0);
    var bind_c = Completion{};
    var listen_c = Completion{};
    var sso_c = Completion{};
    var bind_ctx = TestCtx{};
    var listen_ctx = TestCtx{};
    var sso_ctx = TestCtx{};

    try io.bind(.{ .fd = 7, .addr = addr }, &bind_c, &bind_ctx, testCallback);
    try io.listen(.{ .fd = 7, .backlog = 8 }, &listen_c, &listen_ctx, testCallback);
    const enable = std.mem.toBytes(@as(c_int, 1));
    try io.setsockopt(.{
        .fd = 7,
        .level = 1, // SOL_SOCKET (Linux)
        .optname = 2, // SO_REUSEADDR (Linux)
        .optval = &enable,
    }, &sso_c, &sso_ctx, testCallback);

    try io.advance(1);
    try testing.expect(bind_ctx.last_result != null);
    try testing.expect(listen_ctx.last_result != null);
    try testing.expect(sso_ctx.last_result != null);
    switch (bind_ctx.last_result.?) {
        .bind => |r| try r,
        else => try testing.expect(false),
    }
    switch (listen_ctx.last_result.?) {
        .listen => |r| try r,
        else => try testing.expect(false),
    }
    switch (sso_ctx.last_result.?) {
        .setsockopt => |r| r catch |e| return e,
        else => try testing.expect(false),
    }
}

test "SimIO bind cancellation delivers OperationCanceled" {
    // Submit `bind` (deadline 0) and cancel it before `advance` runs.
    // The cancel pulls the entry out of the heap and delivers
    // OperationCanceled on the target completion via cancelResultFor —
    // exercises the bind arm of that switch.
    var io = try SimIO.init(testing.allocator, .{ .hostility = .none });
    defer io.deinit();

    const addr = try net.Address.parseIp4("127.0.0.1", 0);
    var target_c = Completion{};
    var cancel_c = Completion{};
    var target_ctx = TestCtx{};
    var cancel_ctx = TestCtx{};

    try io.bind(.{ .fd = 9, .addr = addr }, &target_c, &target_ctx, testCallback);
    try io.cancel(.{ .target = &target_c }, &cancel_c, &cancel_ctx, testCallback);
    try io.advance(1);

    switch (target_ctx.last_result.?) {
        .bind => |r| try testing.expectError(error.OperationCanceled, r),
        else => try testing.expect(false),
    }
    switch (cancel_ctx.last_result.?) {
        .cancel => |r| try r,
        else => try testing.expect(false),
    }
}

test "SimIO rearm resubmits the same operation" {
    var io = try SimIO.init(testing.allocator, .{ .hostility = .none });
    defer io.deinit();

    const Counter = struct { fires: u32 = 0, target: u32 = 3 };
    var counter = Counter{};

    var c = Completion{};
    const cb = struct {
        fn cb(ud: ?*anyopaque, _: *Completion, _: Result) CallbackAction {
            const s: *Counter = @ptrCast(@alignCast(ud.?));
            s.fires += 1;
            return if (s.fires < s.target) .rearm else .disarm;
        }
    }.cb;

    try io.timeout(.{ .ns = 0 }, &c, &counter, cb);
    try io.advance(1);
    try io.advance(1);
    try io.advance(1);
    try testing.expectEqual(@as(u32, 3), counter.fires);
}

test "SimIO closeSocket can delay parked recv reset by ticks" {
    var io = try SimIO.init(testing.allocator, .{
        .hostility = .none,
        .faults = .{
            .delayed_close_cqe_min_ticks = 1,
            .delayed_close_cqe_max_ticks = 1,
        },
    });
    defer io.deinit();

    const fds = try io.createSocketpair();
    var buf: [1]u8 = undefined;
    var c = Completion{};
    var ctx = TestCtx{};

    try io.recv(.{ .fd = fds[1], .buf = &buf }, &c, &ctx, testCallback);
    io.closeSocket(fds[0]);

    try io.tick(0);
    try testing.expectEqual(@as(u32, 0), ctx.calls);

    try io.tick(0);
    try testing.expectEqual(@as(u32, 1), ctx.calls);
    switch (ctx.last_result.?) {
        .recv => |r| try testing.expectError(error.ConnectionResetByPeer, r),
        else => try testing.expect(false),
    }
}

test "SimIO CQE reorder window defers otherwise ready completions by ticks" {
    var io = try SimIO.init(testing.allocator, .{
        .hostility = .none,
        .faults = .{
            .cqe_reorder_window_ticks_min = 1,
            .cqe_reorder_window_ticks_max = 1,
        },
    });
    defer io.deinit();

    var c = Completion{};
    var ctx = TestCtx{};
    try io.timeout(.{ .ns = 0 }, &c, &ctx, testCallback);

    try io.tick(0);
    try testing.expectEqual(@as(u32, 0), ctx.calls);

    try io.tick(0);
    try testing.expectEqual(@as(u32, 1), ctx.calls);
    switch (ctx.last_result.?) {
        .timeout => |r| try r,
        else => try testing.expect(false),
    }
}
