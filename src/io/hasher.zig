const std = @import("std");
const sync = @import("sync_compat");
const Waker = @import("io_interface.zig").Waker;
const crypto = @import("../crypto/root.zig");
const Sha1 = crypto.Sha1;
const Sha256 = crypto.Sha256;
const verify = @import("../storage/verify.zig");
const HashType = verify.HashType;
const merkle = @import("../torrent/merkle.zig");

const default_thread_count = 4;

/// The queue mutex protects both ends. Popping a job never moves its neighbours.
fn JobQueue(comptime T: type, comptime limit: usize) type {
    return struct {
        entries: [limit]T = undefined,
        head: usize = 0,
        len: usize = 0,

        fn push(self: *@This(), job: T) void {
            std.debug.assert(self.len < limit);
            self.entries[(self.head + self.len) % limit] = job;
            self.len += 1;
        }

        fn pop(self: *@This()) T {
            std.debug.assert(self.len > 0);
            const job = self.entries[self.head];
            self.head = (self.head + 1) % limit;
            self.len -= 1;
            return job;
        }
    };
}

/// Threadpool-based piece hasher for parallel SHA-1 / SHA-256 verification.
/// The event loop submits pieces; the pool processes them concurrently;
/// results are collected via drainResults().
///
/// Also handles pure in-memory BEP 52 Merkle chunk hashing: the event loop
/// performs all file reads asynchronously via its IO backend and hands filled
/// chunks to worker threads, which write SHA-256 digests directly into
/// caller-owned output slices and report completion via `popMerkleResult`.
///
/// **Production hasher.** Sim tests use `SimHasher` wrapped by the tagged-union
/// `Hasher` variant; this `RealHasher` struct retains the thread-pool semantics
/// for the daemon path.
pub const RealHasher = struct {
    allocator: std.mem.Allocator,
    threads: []std.Thread,
    running: std.atomic.Value(bool) = std.atomic.Value(bool).init(true),

    // Job queue: event loop pushes, worker threads pop
    queue_mutex: sync.Mutex = .{},
    queue_cond: sync.Condition = .{},
    pending_jobs: JobQueue(Job, capacity) = .{},

    // Only the event loop submits and drains. Every job owns a result
    // slot from admission through collection, even across a buffer swap.
    outstanding: usize = 0,

    // Result queue: worker threads push, event loop pops
    result_mutex: sync.Mutex = .{},
    results: [2][capacity]Result = undefined,
    writing: u1 = 0,
    completed: usize = 0,

    // Merkle chunk hashing: separate queues to avoid conflating with piece verify
    merkle_jobs: JobQueue(MerkleChunkJob, merkle_capacity) = .{},
    merkle_results: std.ArrayList(MerkleChunkResult),
    /// Jobs that have reserved space for a result. Guarded by `result_mutex`.
    merkle_result_reservations: usize = 0,

    /// Tells the event loop that there are results. Guarded by `result_mutex`.
    waker: ?Waker = null,

    // Count of jobs currently being processed by worker threads
    // (dequeued from pending_jobs but not yet added to completed_results).
    in_flight: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),

    pub const capacity = 2048;
    const merkle_capacity = 256;

    pub const Job = struct {
        slot: u16,
        piece_index: u32,
        piece_buf: []u8,
        piece_length: u32,
        expected_hash: [20]u8,
        expected_hash_v2: [32]u8 = @as([32]u8, @splat(0)),
        v2_leaf_count: u32 = 1,
        v2_length: u32 = 0,
        hash_type: HashType = .sha1,
        torrent_id: u32,
        is_recheck: bool = false,
        /// See `EventLoop.slot_generations`.
        slot_generation: u16 = 0,
        /// For the check of a read, see `seed_handler`. It keeps `piece_buf`.
        read_id: u32 = 0,
    };

    pub const Result = struct {
        slot: u16,
        piece_index: u32,
        piece_buf: []u8,
        valid: bool,
        /// See `verify.Check`.
        is_contradiction: bool = false,
        actual_hash_v2: [32]u8 = @as([32]u8, @splat(0)),
        torrent_id: u32,
        is_recheck: bool = false,
        /// See `EventLoop.slot_generations`.
        slot_generation: u16 = 0,
        /// For the check of a read, see `seed_handler`. It keeps `piece_buf`.
        read_id: u32 = 0,
    };

    /// Pure in-memory BEP 52 Merkle chunk hashing job.
    ///
    /// The event loop reads file bytes asynchronously through its IO backend
    /// and hands one filled chunk at a time to the hasher. Worker threads read
    /// `buf` and write computed SHA-256 digests directly into `out`, performing
    /// zero file I/O and zero heap allocations.
    ///
    /// Ownership: the caller keeps `buf` and `out` alive and untouched until
    /// `popMerkleResult` returns the matching `MerkleChunkResult` or
    /// `abandonMerkleJobs` joins worker threads.
    pub const MerkleChunkJob = struct {
        job_id: u64,
        buf: []const u8,
        out: [][32]u8,
        kind: Kind,

        pub const Kind = union(enum) {
            /// Hash `buf` as one piece with `leaf_count` 16 KiB leaves; writes `out[0]`.
            piece: u32,
            /// Hash `out.len` consecutive 16 KiB blocks from `buf` into `out`.
            blocks,
        };
    };

    /// It may go beyond the end of the file, where the hashes are zero.
    pub const BlockRange = struct { first: u32, count: u32 };

    pub const MerkleChunkResult = struct {
        job_id: u64,
    };

    /// Create a heap-allocated RealHasher. Must be heap-allocated because
    /// worker threads hold pointers to it.
    ///
    /// `thread_count == 0` selects the **inline mode**: no worker threads
    /// are spawned, and `submitVerify` / `submitMerkleChunk` process the
    /// job synchronously on the calling thread before returning. This is
    /// for sim tests that want deterministic step-driven hash results.
    pub fn create(allocator: std.mem.Allocator, thread_count: ?u32) !*RealHasher {
        const count = thread_count orelse default_thread_count;
        const self = try allocator.create(RealHasher);
        errdefer allocator.destroy(self);
        self.* = .{
            .allocator = allocator,
            .threads = try allocator.alloc(std.Thread, count),
            .merkle_results = std.ArrayList(MerkleChunkResult).empty,
        };

        var spawned: usize = 0;
        errdefer {
            self.running.store(false, .release);
            self.queue_cond.broadcast();
            for (self.threads[0..spawned]) |t| t.join();
            allocator.free(self.threads);
        }

        for (self.threads) |*t| {
            t.* = try std.Thread.spawn(.{}, workerFn, .{self});
            spawned += 1;
        }

        return self;
    }

    /// Whether this RealHasher runs in inline mode (no worker threads).
    inline fn isInline(self: *const RealHasher) bool {
        return self.threads.len == 0;
    }

    fn stopWorkers(self: *RealHasher) void {
        self.queue_mutex.lock();
        const was_running = self.running.swap(false, .acq_rel);
        self.queue_cond.broadcast();
        self.queue_mutex.unlock();
        if (was_running) for (self.threads) |t| t.join();
    }

    pub fn deinit(self: *RealHasher) void {
        self.stopWorkers();
        self.allocator.free(self.threads);

        while (self.pending_jobs.len > 0) {
            const job = self.pending_jobs.pop();
            if (job.read_id == 0) self.allocator.free(job.piece_buf);
        }

        // The other result buffer already belongs to the consumer.
        for (self.results[self.writing][0..self.completed]) |result| {
            if (result.read_id == 0) self.allocator.free(result.piece_buf);
        }

        // Clean up Merkle result queue (buffers are caller-owned).
        self.merkle_results.deinit(self.allocator);
    }

    pub const VerifyOptions = struct {
        hash_type: HashType = .sha1,
        expected_hash_v2: [32]u8 = @as([32]u8, @splat(0)),
        /// See `merkle.pieceHash`.
        v2_leaf_count: u32 = 1,
        /// See `Layout.v2Length`. Only for `both`.
        v2_length: u32 = 0,
        is_recheck: bool = false,
        /// See `EventLoop.slot_generations`.
        slot_generation: u16 = 0,
        /// For the check of a read, see `seed_handler`. It keeps `piece_buf`.
        read_id: u32 = 0,
    };

    /// Submit a piece for background SHA verification.
    /// Called from the event loop thread. Does not block.
    pub fn submitVerify(
        self: *RealHasher,
        slot: u16,
        piece_index: u32,
        piece_buf: []u8,
        expected_hash: [20]u8,
        torrent_id: u32,
    ) !void {
        return self.submitVerifyEx(slot, piece_index, piece_buf, expected_hash, torrent_id, .{});
    }

    /// Submit a piece for verification with extended options (hash type, recheck flag).
    pub fn submitVerifyEx(
        self: *RealHasher,
        slot: u16,
        piece_index: u32,
        piece_buf: []u8,
        expected_hash: [20]u8,
        torrent_id: u32,
        opts: VerifyOptions,
    ) !void {
        const job = Job{
            .slot = slot,
            .piece_index = piece_index,
            .piece_buf = piece_buf,
            .piece_length = @intCast(piece_buf.len),
            .expected_hash = expected_hash,
            .expected_hash_v2 = opts.expected_hash_v2,
            .v2_leaf_count = opts.v2_leaf_count,
            .v2_length = opts.v2_length,
            .hash_type = opts.hash_type,
            .torrent_id = torrent_id,
            .is_recheck = opts.is_recheck,
            .slot_generation = opts.slot_generation,
            .read_id = opts.read_id,
        };

        if (self.outstanding == capacity) return error.HashQueueFull;
        if (self.isInline()) {
            self.outstanding += 1;
            self.verifyJob(job);
            self.wakeLoop();
            return;
        }

        self.queue_mutex.lock();
        defer self.queue_mutex.unlock();
        if (!self.running.load(.acquire)) return error.Canceled;
        self.outstanding += 1;
        self.pending_jobs.push(job);
        self.queue_cond.signal();
    }

    fn verifyJob(self: *RealHasher, job: Job) void {
        const outcome = computeOutcome(job);
        self.result_mutex.lock();
        defer self.result_mutex.unlock();
        self.results[self.writing][self.completed] = .{
            .slot = job.slot,
            .piece_index = job.piece_index,
            .piece_buf = job.piece_buf,
            .valid = outcome.valid,
            .is_contradiction = outcome.is_contradiction,
            .actual_hash_v2 = outcome.actual_hash_v2,
            .torrent_id = job.torrent_id,
            .is_recheck = job.is_recheck,
            .slot_generation = job.slot_generation,
            .read_id = job.read_id,
        };
        self.completed += 1;
    }

    fn computeOutcome(job: Job) verify.Check {
        return verify.checkPiece(job.piece_buf[0..job.piece_length], job);
    }

    /// Called from the event loop thread. Does not block.
    pub fn submitMerkleChunk(self: *RealHasher, job: MerkleChunkJob) !void {
        self.queue_mutex.lock();
        errdefer self.queue_mutex.unlock();
        if (!self.running.load(.acquire)) return error.Canceled;

        {
            self.result_mutex.lock();
            defer self.result_mutex.unlock();
            // Reserve result space up front so worker threads never allocate
            // and every submitted chunk is guaranteed to return its buffer loan.
            if (self.merkle_results.items.len + self.merkle_result_reservations >= merkle_capacity) return error.HashQueueFull;
            try self.merkle_results.ensureUnusedCapacity(self.allocator, self.merkle_result_reservations + 1);
            self.merkle_result_reservations += 1;
        }
        if (self.isInline()) {
            self.queue_mutex.unlock();
            self.processMerkleChunk(job);
            self.wakeLoop();
            return;
        }
        self.merkle_jobs.push(job);
        self.queue_cond.signal();
        self.queue_mutex.unlock();
    }

    /// The event loop owns the returned buffer until the next drain.
    /// Workers write to the other half. Capacity is fixed before they start.
    pub fn drainResults(self: *RealHasher) []const Result {
        self.result_mutex.lock();
        defer self.result_mutex.unlock();
        const ready = self.results[self.writing][0..self.completed];
        self.outstanding -= self.completed;
        self.writing ^= 1;
        self.completed = 0;
        return ready;
    }

    pub fn popMerkleResult(self: *RealHasher) ?MerkleChunkResult {
        self.result_mutex.lock();
        defer self.result_mutex.unlock();
        return self.merkle_results.pop();
    }

    /// Returns true if there are pending jobs, in-flight hashes, or unread results.
    /// Called from the event loop thread to decide whether draining is complete.
    pub fn hasPendingWork(self: *RealHasher) bool {
        // In the order in which a job moves, so that none is missed while a
        // worker takes it from the queue or hands in its result.
        {
            self.queue_mutex.lock();
            defer self.queue_mutex.unlock();
            if (self.pending_jobs.len > 0) return true;
            if (self.merkle_jobs.len > 0) return true;
        }
        if (self.in_flight.load(.acquire) > 0) return true;
        {
            self.result_mutex.lock();
            defer self.result_mutex.unlock();
            if (self.completed > 0) return true;
            if (self.merkle_results.items.len > 0) return true;
        }
        return false;
    }

    pub fn setWaker(self: *RealHasher, waker: Waker) void {
        self.result_mutex.lock();
        defer self.result_mutex.unlock();
        self.waker = waker;
    }

    fn wakeLoop(self: *RealHasher) void {
        self.result_mutex.lock();
        const waker = self.waker;
        self.result_mutex.unlock();
        if (waker) |w| w.wake();
    }

    pub fn threadCount(self: *const RealHasher) usize {
        return self.threads.len;
    }

    fn workerFn(self: *RealHasher) void {
        while (self.running.load(.acquire)) {
            // Wait for any job (piece verify or Merkle)
            self.queue_mutex.lock();
            while (self.pending_jobs.len == 0 and
                self.merkle_jobs.len == 0 and
                self.running.load(.acquire))
            {
                self.queue_cond.timedWait(&self.queue_mutex, 1 * std.time.ns_per_s) catch {};
            }
            if (!self.running.load(.acquire)) {
                self.queue_mutex.unlock();
                return;
            }

            // Try Merkle chunk job first (less frequent, low per-chunk cost)
            if (self.merkle_jobs.len > 0) {
                const mjob = self.merkle_jobs.pop();
                _ = self.in_flight.fetchAdd(1, .acq_rel);
                self.queue_mutex.unlock();

                self.processMerkleChunk(mjob);

                _ = self.in_flight.fetchSub(1, .acq_rel);
                self.wakeLoop();
                continue;
            }

            if (self.pending_jobs.len == 0) {
                self.queue_mutex.unlock();
                continue;
            }

            const job = self.pending_jobs.pop();
            _ = self.in_flight.fetchAdd(1, .acq_rel);
            self.queue_mutex.unlock();

            self.verifyJob(job);
            _ = self.in_flight.fetchSub(1, .acq_rel);
            self.wakeLoop();
        }
    }

    /// Pure CPU-only Merkle chunk hashing on a worker thread (no I/O, no allocs).
    fn processMerkleChunk(self: *RealHasher, job: MerkleChunkJob) void {
        computeMerkleChunk(job);
        self.pushMerkleResult(.{ .job_id = job.job_id });
    }

    fn computeMerkleChunk(job: MerkleChunkJob) void {
        switch (job.kind) {
            .piece => |leaf_count| {
                std.debug.assert(job.out.len == 1);
                job.out[0] = merkle.pieceHash(job.buf, leaf_count);
            },
            .blocks => {
                for (job.out, 0..) |*hash, i| hash.* = merkle.blockHash(job.buf, i);
            },
        }
    }

    /// Push a Merkle result onto the result queue (called from worker thread).
    fn pushMerkleResult(self: *RealHasher, result: MerkleChunkResult) void {
        self.result_mutex.lock();
        defer self.result_mutex.unlock();
        self.merkle_result_reservations -= 1;
        self.merkle_results.appendAssumeCapacity(result);
    }
};

/// Deterministic, single-threaded hasher for simulation tests.
///
/// Mirrors `RealHasher`'s public surface (`submitVerify`,
/// `submitVerifyEx`, `submitMerkleChunk`, `drainResultsInto`,
/// `popMerkleResult`, `hasPendingWork`, `setWaker`,
/// `threadCount`, `deinit`) so the tagged-union `Hasher` can dispatch on
/// the active variant without consumers caring which backend they hold.
///
/// ## Design
///
/// Submissions hash synchronously on the caller (event-loop) thread and
/// push the result onto an internal queue. The next call to
/// `drainResultsInto` returns the queued results — the same shape as
/// the real hasher, just without the worker-thread hop. Sim tests
/// already invoke `peer_policy.processHashResults` (which calls
/// `drainResultsInto`) on every event-loop tick, so a result submitted
/// during tick N is visible during tick N+1's drain — close enough to
/// the real hasher's "best-case" latency to match the production
/// timing model.
///
/// ## Why not spawn real threads in tests
///
/// The single-daemon-deterministic simulation model
/// (`SimulatorOf(EventLoopOf(SimIO))`) cannot sequence work that
/// happens on background OS threads. SimHasher closes the last
/// thread-spawn nondeterminism boundary after SimClock + SimRandom
/// landed — every byte that comes out of a sim test now derives
/// deterministically from the seed.
///
/// ## Fault injection
///
/// Verification jobs can be delayed by drain ticks so tests can force
/// late hash completions after other simulated I/O events have advanced.
/// File read errors during BEP 52 Merkle building are injected through
/// `SimIO.FaultConfig.read_error_probability` and `SimIO.Hostility`.
const DelayedVerifyResult = struct {
    ready_drain_tick: u64,
    result: RealHasher.Result,
};

pub const SimHasher = struct {
    allocator: std.mem.Allocator,

    /// Pending verification results — drained by the EL on the next
    /// tick via `drainResultsInto`. Submitted synchronously, so this
    /// list grows during a single tick and shrinks at the next drain.
    completed_results: std.ArrayList(RealHasher.Result),

    /// Verification results intentionally held back for fault-injection
    /// scenarios. They promote to `completed_results` once the drain
    /// tick reaches `ready_drain_tick`. The loop stays awake until then.
    delayed_results: std.ArrayList(DelayedVerifyResult),

    /// Pending Merkle chunk results — same lifecycle as `completed_results`,
    /// drained via `popMerkleResult`.
    merkle_results: std.ArrayList(RealHasher.MerkleChunkResult),

    waker: ?Waker = null,

    /// Fault-injection configuration. Defaults to no faults.
    faults: FaultConfig = .{},

    /// Seeded PRNG used to roll fault-injection probabilities. Mirrors
    /// `runtime.Random`'s `.sim` variant so two test runs with the
    /// same seed produce the same fault sequence. Caller seeds via
    /// `init` or `setSeed` before running the test.
    rng: std.Random.DefaultPrng = std.Random.DefaultPrng.init(0),

    /// Logical drain tick for delayed verification results. Incremented
    /// once per `drainResultsInto` call.
    drain_tick: u64 = 0,

    pub const FaultConfig = struct {
        /// Inclusive min/max drain-tick delay for verification
        /// completions. With the defaults, verify results are available
        /// on the next drain exactly as before.
        verify_result_delay_ticks_min: u32 = 0,
        verify_result_delay_ticks_max: u32 = 0,
    };

    /// Initialise a heap-allocated SimHasher. Heap allocation matches
    /// the production hasher's lifecycle (callers store `?*Hasher`)
    /// and lets `deinit` mirror the production destruction shape
    /// (caller calls `destroy` on the allocator after `deinit`).
    pub fn create(allocator: std.mem.Allocator, seed: u64) !*SimHasher {
        const self = try allocator.create(SimHasher);
        self.* = .{
            .allocator = allocator,
            .completed_results = .empty,
            .delayed_results = .empty,
            .merkle_results = .empty,
            .rng = std.Random.DefaultPrng.init(seed),
        };
        return self;
    }

    pub fn deinit(self: *SimHasher) void {
        // Mirror RealHasher's defensive cleanup: free EVERY
        // outstanding piece_buf in case shutdown beat the EL drain.
        for (self.completed_results.items) |result| {
            if (result.read_id == 0) self.allocator.free(result.piece_buf);
        }
        self.completed_results.deinit(self.allocator);

        for (self.delayed_results.items) |delayed| {
            if (delayed.result.read_id == 0) self.allocator.free(delayed.result.piece_buf);
        }
        self.delayed_results.deinit(self.allocator);

        self.merkle_results.deinit(self.allocator);
    }

    /// Replace the fault-injection PRNG seed. Tests that share a
    /// SimHasher across scenarios call this between runs to reset the
    /// fault sequence.
    pub fn setSeed(self: *SimHasher, seed: u64) void {
        self.rng = std.Random.DefaultPrng.init(seed);
    }

    /// Replace the fault-injection configuration. No-op effect on
    /// already-queued results.
    pub fn setFaults(self: *SimHasher, faults: FaultConfig) void {
        self.faults = faults;
    }

    pub fn submitVerify(
        self: *SimHasher,
        slot: u16,
        piece_index: u32,
        piece_buf: []u8,
        expected_hash: [20]u8,
        torrent_id: u32,
    ) !void {
        return self.submitVerifyEx(slot, piece_index, piece_buf, expected_hash, torrent_id, .{});
    }

    pub fn submitVerifyEx(
        self: *SimHasher,
        slot: u16,
        piece_index: u32,
        piece_buf: []u8,
        expected_hash: [20]u8,
        torrent_id: u32,
        opts: RealHasher.VerifyOptions,
    ) !void {
        const job = RealHasher.Job{
            .slot = slot,
            .piece_index = piece_index,
            .piece_buf = piece_buf,
            .piece_length = @intCast(piece_buf.len),
            .expected_hash = expected_hash,
            .expected_hash_v2 = opts.expected_hash_v2,
            .v2_leaf_count = opts.v2_leaf_count,
            .v2_length = opts.v2_length,
            .hash_type = opts.hash_type,
            .torrent_id = torrent_id,
            .is_recheck = opts.is_recheck,
            .slot_generation = opts.slot_generation,
            .read_id = opts.read_id,
        };
        const outcome = RealHasher.computeOutcome(job);
        const result = RealHasher.Result{
            .slot = slot,
            .piece_index = piece_index,
            .piece_buf = piece_buf,
            .valid = outcome.valid,
            .is_contradiction = outcome.is_contradiction,
            .actual_hash_v2 = outcome.actual_hash_v2,
            .torrent_id = torrent_id,
            .is_recheck = opts.is_recheck,
            .slot_generation = opts.slot_generation,
            .read_id = opts.read_id,
        };

        const delay_ticks = self.verifyResultDelayTicks();
        if (delay_ticks == 0) {
            try self.completed_results.append(self.allocator, result);
            if (self.waker) |waker| waker.wake();
        } else {
            try self.delayed_results.append(self.allocator, .{
                .ready_drain_tick = self.drain_tick + delay_ticks,
                .result = result,
            });
            if (self.waker) |waker| waker.wake();
        }
    }

    pub fn submitMerkleChunk(self: *SimHasher, job: RealHasher.MerkleChunkJob) !void {
        try self.merkle_results.ensureUnusedCapacity(self.allocator, 1);
        RealHasher.computeMerkleChunk(job);
        self.merkle_results.appendAssumeCapacity(.{ .job_id = job.job_id });
        if (self.waker) |waker| waker.wake();
    }

    fn verifyResultDelayTicks(self: *SimHasher) u32 {
        const min = self.faults.verify_result_delay_ticks_min;
        const max = self.faults.verify_result_delay_ticks_max;
        if (max <= min) return min;
        const span = max - min;
        return min + self.rng.random().uintLessThan(u32, span + 1);
    }

    fn promoteReadyVerifyResults(self: *SimHasher) void {
        self.drain_tick += 1;

        var i: usize = 0;
        while (i < self.delayed_results.items.len) {
            if (self.delayed_results.items[i].ready_drain_tick <= self.drain_tick) {
                const delayed = self.delayed_results.orderedRemove(i);
                self.completed_results.append(self.allocator, delayed.result) catch unreachable;
            } else {
                i += 1;
            }
        }
        // Only the passes of the loop bring the others nearer.
        if (self.delayed_results.items.len > 0) if (self.waker) |waker| waker.wake();
    }

    pub fn drainResultsInto(
        self: *SimHasher,
        swap_buf: *std.ArrayList(RealHasher.Result),
    ) []const RealHasher.Result {
        self.promoteReadyVerifyResults();
        const tmp = self.completed_results;
        self.completed_results = swap_buf.*;
        swap_buf.* = tmp;
        return swap_buf.items;
    }

    pub fn popMerkleResult(self: *SimHasher) ?RealHasher.MerkleChunkResult {
        return self.merkle_results.pop();
    }

    pub fn hasPendingWork(self: *SimHasher) bool {
        return self.completed_results.items.len > 0 or
            self.delayed_results.items.len > 0 or
            self.merkle_results.items.len > 0;
    }

    pub fn setWaker(self: *SimHasher, waker: Waker) void {
        self.waker = waker;
    }

    /// Sim hasher spawns no threads. Returned for parity with
    /// `RealHasher.threadCount` so callers can probe the active backend.
    pub fn threadCount(_: *const SimHasher) usize {
        return 0;
    }
};

/// Tagged-union dispatcher over `RealHasher` (production thread pool)
/// and `SimHasher` (deterministic single-threaded compute for sim
/// tests). Mirrors `runtime.Clock` / `runtime.Random`'s tagged-union
/// shape (Real / Sim variants under one type; consumers stay on the
/// alias and the simulator drives everything off a seed).
///
/// ## Why pointers in the variants
///
/// `RealHasher` workers hold a pointer to their parent struct, so the
/// parent's address must be stable for the lifetime of the pool. A
/// tagged union of values would put `RealHasher` inline inside the
/// Hasher allocation — moving a `Hasher` value (an assignment, a
/// return-by-value, even a defensive `var local = h.*`) would relocate
/// the workers' parent. Pointers in each variant sidestep that
/// entirely: the inner struct keeps the address it was created at,
/// the union just discriminates between pool kinds. SimHasher carries
/// the pointer for symmetry — the dispatch layer treats both backends
/// the same.
pub const Hasher = union(enum) {
    real: *RealHasher,
    sim: *SimHasher,

    // ── Type re-exports ────────────────────────────────────
    // Consumers continue to write `Hasher.Result` / `Hasher.MerkleChunkResult`
    // / `Hasher.VerifyOptions`; both backends share the same record
    // shapes so we just hoist them up to the union.
    pub const Result = RealHasher.Result;
    pub const MerkleChunkResult = RealHasher.MerkleChunkResult;
    pub const Job = RealHasher.Job;
    pub const MerkleChunkJob = RealHasher.MerkleChunkJob;
    pub const BlockRange = RealHasher.BlockRange;
    pub const VerifyOptions = RealHasher.VerifyOptions;

    /// Checks a piece on the thread of the caller.
    pub fn check(piece: []u8, expected_hash: [20]u8, options: VerifyOptions) verify.Check {
        return RealHasher.computeOutcome(.{
            .slot = 0,
            .piece_index = 0,
            .piece_buf = piece,
            .piece_length = @intCast(piece.len),
            .expected_hash = expected_hash,
            .expected_hash_v2 = options.expected_hash_v2,
            .v2_leaf_count = options.v2_leaf_count,
            .v2_length = options.v2_length,
            .hash_type = options.hash_type,
            .torrent_id = 0,
        });
    }

    // ── Lifecycle ──────────────────────────────────────────

    /// Heap-allocate a Hasher backed by the production thread pool.
    /// Match RealHasher.create's existing semantics — caller frees the
    /// outer `*Hasher` with `allocator.destroy` after `deinit`.
    pub fn realInit(allocator: std.mem.Allocator, thread_count: u32) !*Hasher {
        const inner = try RealHasher.create(allocator, thread_count);
        errdefer {
            inner.deinit();
            allocator.destroy(inner);
        }
        const self = try allocator.create(Hasher);
        self.* = .{ .real = inner };
        return self;
    }

    /// Heap-allocate a Hasher backed by the deterministic sim hasher.
    /// `seed` drives the fault-injection PRNG — use the same seed your
    /// sim test driver uses everywhere else for reproducibility.
    pub fn simInit(allocator: std.mem.Allocator, seed: u64) !*Hasher {
        const inner = try SimHasher.create(allocator, seed);
        errdefer {
            inner.deinit();
            allocator.destroy(inner);
        }
        const self = try allocator.create(Hasher);
        self.* = .{ .sim = inner };
        return self;
    }

    /// Tear down the active variant and its inner allocation. The
    /// caller must call `allocator.destroy(self)` after this returns
    /// to free the outer union itself — same shape as the previous
    /// `RealHasher.deinit + destroy` pattern.
    pub fn deinit(self: *Hasher) void {
        switch (self.*) {
            .real => |h| {
                const a = h.allocator;
                h.deinit();
                a.destroy(h);
            },
            .sim => |h| {
                const a = h.allocator;
                h.deinit();
                a.destroy(h);
            },
        }
    }

    // ── Inner-pointer escape hatches ───────────────────────

    /// Return the production hasher pointer if this Hasher is `.real`,
    /// otherwise null. Reserved for sites that need production-only
    /// APIs.
    pub fn realInner(self: *Hasher) ?*RealHasher {
        return switch (self.*) {
            .real => |h| h,
            .sim => null,
        };
    }

    /// Return the sim hasher pointer if this Hasher is `.sim`,
    /// otherwise null. Sim tests use this to reach `setFaults` /
    /// `setSeed` without pattern-matching the union themselves.
    pub fn simInner(self: *Hasher) ?*SimHasher {
        return switch (self.*) {
            .real => null,
            .sim => |h| h,
        };
    }

    // ── Submission ─────────────────────────────────────────

    pub fn submitVerify(
        self: *Hasher,
        slot: u16,
        piece_index: u32,
        piece_buf: []u8,
        expected_hash: [20]u8,
        torrent_id: u32,
    ) !void {
        switch (self.*) {
            .real => |h| return h.submitVerify(slot, piece_index, piece_buf, expected_hash, torrent_id),
            .sim => |h| return h.submitVerify(slot, piece_index, piece_buf, expected_hash, torrent_id),
        }
    }

    pub fn submitVerifyEx(
        self: *Hasher,
        slot: u16,
        piece_index: u32,
        piece_buf: []u8,
        expected_hash: [20]u8,
        torrent_id: u32,
        opts: VerifyOptions,
    ) !void {
        switch (self.*) {
            .real => |h| return h.submitVerifyEx(slot, piece_index, piece_buf, expected_hash, torrent_id, opts),
            .sim => |h| return h.submitVerifyEx(slot, piece_index, piece_buf, expected_hash, torrent_id, opts),
        }
    }

    pub fn submitMerkleChunk(self: *Hasher, job: MerkleChunkJob) !void {
        switch (self.*) {
            .real => |h| return h.submitMerkleChunk(job),
            .sim => |h| return h.submitMerkleChunk(job),
        }
    }

    // ── Drain ──────────────────────────────────────────────

    pub fn drainResultsInto(self: *Hasher, swap_buf: *std.ArrayList(Result)) []const Result {
        switch (self.*) {
            .real => |h| return h.drainResults(),
            .sim => |h| return h.drainResultsInto(swap_buf),
        }
    }

    pub fn popMerkleResult(self: *Hasher) ?MerkleChunkResult {
        switch (self.*) {
            inline else => |h| return h.popMerkleResult(),
        }
    }

    /// Join workers before returning unconsumed Merkle chunk jobs to the event loop.
    /// After joining, no queued or running chunk can touch its caller buffers.
    pub fn abandonMerkleJobs(self: *Hasher, owner: anytype, comptime on_abandon: anytype) void {
        if (self.* == .real) {
            const h = self.real;
            h.stopWorkers();
            while (h.merkle_jobs.len > 0) on_abandon(owner, h.merkle_jobs.pop().job_id);
            h.merkle_result_reservations = 0;
        }
        while (self.popMerkleResult()) |result| {
            on_abandon(owner, result.job_id);
        }
    }

    // ── Probes ─────────────────────────────────────────────

    pub fn hasPendingWork(self: *Hasher) bool {
        switch (self.*) {
            .real => |h| return h.hasPendingWork(),
            .sim => |h| return h.hasPendingWork(),
        }
    }

    /// Wake the event loop with this for every result from now on.
    pub fn setWaker(self: *Hasher, waker: Waker) void {
        switch (self.*) {
            inline else => |h| h.setWaker(waker),
        }
    }

    /// Only for the thread that calls `setWaker`.
    /// Only queried on the submitting event loop.
    pub fn verifyRoom(self: *const Hasher) usize {
        return switch (self.*) {
            .real => |h| RealHasher.capacity - h.outstanding,
            .sim => std.math.maxInt(usize),
        };
    }

    pub fn hasWaker(self: *const Hasher) bool {
        return switch (self.*) {
            inline else => |h| h.waker != null,
        };
    }

    pub fn threadCount(self: *const Hasher) usize {
        switch (self.*) {
            .real => |h| return h.threadCount(),
            .sim => |h| return h.threadCount(),
        }
    }
};

test "job queue wraps without moving waiting jobs" {
    var q: JobQueue(u32, 3) = .{};
    q.push(11);
    q.push(13);
    q.push(17);
    try std.testing.expectEqual(11, q.pop());
    try std.testing.expectEqual(13, q.pop());
    q.push(19);
    q.push(23);
    try std.testing.expectEqual(17, q.pop());
    try std.testing.expectEqual(19, q.pop());
    try std.testing.expectEqual(23, q.pop());
    try std.testing.expectEqual(0, q.len);
}

test "hasher reserves every result and leaves full queue submissions with the caller" {
    const a = std.testing.allocator;
    var counter = std.testing.FailingAllocator.init(a, .{});
    const h = try RealHasher.create(counter.allocator(), 0);
    defer {
        h.deinit();
        counter.allocator().destroy(h);
    }
    counter.fail_index = counter.alloc_index;
    // A seed read borrows its bytes, including on shutdown.
    var byte = [_]u8{42};
    for (0..RealHasher.capacity) |i| {
        try h.submitVerifyEx(0, @intCast(i), &byte, @splat(0), 0, .{ .read_id = 1 });
    }
    try std.testing.expectError(error.HashQueueFull, h.submitVerifyEx(0, 1, &byte, @splat(0), 0, .{ .read_id = 2 }));
    const first = h.drainResults();
    try std.testing.expectEqual(RealHasher.capacity, first.len);
    try h.submitVerifyEx(0, 99, &byte, @splat(0), 0, .{ .read_id = 2 });
    for (first, 0..) |r, i| try std.testing.expectEqual(i, r.piece_index);
    const second = h.drainResults();
    try std.testing.expectEqual(1, second.len);
    try std.testing.expectEqual(99, second[0].piece_index);
    try std.testing.expect(!h.hasPendingWork());
}

test "hasher pool verifies pieces correctly" {
    var hasher = RealHasher.create(std.testing.allocator, 2) catch return error.SkipZigTest;
    defer {
        hasher.deinit();
        std.testing.allocator.destroy(hasher);
    }

    // Submit a valid piece
    const data1 = try std.testing.allocator.alloc(u8, 4);
    @memcpy(data1, "spam");
    var expected1: [20]u8 = undefined;
    Sha1.hash("spam", &expected1, .{});
    try hasher.submitVerify(0, 0, data1, expected1, 0);

    // Submit an invalid piece
    const data2 = try std.testing.allocator.alloc(u8, 4);
    @memcpy(data2, "eggs");
    var expected2: [20]u8 = undefined;
    Sha1.hash("spam", &expected2, .{}); // wrong hash for "eggs"
    try hasher.submitVerify(1, 1, data2, expected2, 0);

    var attempts: u32 = 0;
    var valid_count: u32 = 0;
    var invalid_count: u32 = 0;
    while (attempts < 100) : (attempts += 1) {
        @import("thread_compat").sleep(10 * std.time.ns_per_ms);
        const results = hasher.drainResults();
        for (results) |r| {
            if (r.valid) {
                valid_count += 1;
                std.testing.allocator.free(r.piece_buf);
            } else {
                invalid_count += 1;
                std.testing.allocator.free(r.piece_buf);
            }
        }
        if (valid_count + invalid_count >= 2) break;
    }
    try std.testing.expectEqual(@as(u32, 1), valid_count);
    try std.testing.expectEqual(@as(u32, 1), invalid_count);
}

test "hasher pool thread count" {
    var hasher = RealHasher.create(std.testing.allocator, 8) catch return error.SkipZigTest;
    defer {
        hasher.deinit();
        std.testing.allocator.destroy(hasher);
    }

    try std.testing.expectEqual(@as(usize, 8), hasher.threadCount());
}

test "a merkle chunk job hashes pieces and blocks in memory" {
    const block = 16 * 1024;
    const content: [2 * block + 10]u8 = @splat('A');
    const leaves = [_][32]u8{
        merkle.hashLeaf(content[0..block]),
        merkle.hashLeaf(content[0..block]),
        merkle.hashLeaf(content[0..10]),
        @splat(0),
    };
    const pairs = [_][32]u8{
        merkle.hashPair(leaves[0], leaves[1]),
        merkle.hashPair(leaves[2], leaves[3]),
    };
    const full_root = merkle.hashPair(pairs[0], pairs[1]);

    const wait = struct {
        fn run(hasher: *Hasher, job: Hasher.MerkleChunkJob) !Hasher.MerkleChunkResult {
            try hasher.submitMerkleChunk(job);
            for (0..2000) |_| {
                if (hasher.popMerkleResult()) |result| return result;
                @import("thread_compat").sleep(std.time.ns_per_ms);
            }
            return error.NoResult;
        }
    }.run;

    const allocator = std.testing.allocator;
    for ([_]Hasher{
        .{ .real = try RealHasher.create(allocator, 1) },
        .{ .real = try RealHasher.create(allocator, 0) },
        .{ .sim = try SimHasher.create(allocator, 0) },
    }) |backend| {
        var hasher = backend;
        defer hasher.deinit();

        // Single-block piece chunks
        var piece_out: [3][32]u8 = undefined;
        try std.testing.expectEqual(@as(u64, 1), (try wait(&hasher, .{ .job_id = 1, .buf = content[0..block], .out = piece_out[0..1], .kind = .{ .piece = 1 } })).job_id);
        try std.testing.expectEqual(@as(u64, 2), (try wait(&hasher, .{ .job_id = 2, .buf = content[block .. 2 * block], .out = piece_out[1..2], .kind = .{ .piece = 1 } })).job_id);
        try std.testing.expectEqual(@as(u64, 3), (try wait(&hasher, .{ .job_id = 3, .buf = content[2 * block ..], .out = piece_out[2..3], .kind = .{ .piece = 1 } })).job_id);
        try std.testing.expectEqualSlices([32]u8, leaves[0..3], &piece_out);

        // Two-block piece chunks
        var pair_out: [2][32]u8 = undefined;
        try std.testing.expectEqual(@as(u64, 4), (try wait(&hasher, .{ .job_id = 4, .buf = content[0 .. 2 * block], .out = pair_out[0..1], .kind = .{ .piece = 2 } })).job_id);
        try std.testing.expectEqual(@as(u64, 5), (try wait(&hasher, .{ .job_id = 5, .buf = content[2 * block ..], .out = pair_out[1..2], .kind = .{ .piece = 2 } })).job_id);
        try std.testing.expectEqualSlices([32]u8, &pairs, &pair_out);

        // Single piece covering the whole file (padded to 4 leaves)
        var whole_out: [1][32]u8 = undefined;
        try std.testing.expectEqual(@as(u64, 6), (try wait(&hasher, .{ .job_id = 6, .buf = &content, .out = &whole_out, .kind = .{ .piece = 4 } })).job_id);
        try std.testing.expectEqual(full_root, whole_out[0]);

        // Block chunks including trailing zero-hash past end of slice
        var block_out: [4][32]u8 = undefined;
        try std.testing.expectEqual(@as(u64, 7), (try wait(&hasher, .{ .job_id = 7, .buf = &content, .out = &block_out, .kind = .blocks })).job_id);
        try std.testing.expectEqualSlices([32]u8, &leaves, &block_out);

        // Tail slice of 2 blocks (10 bytes + zero pad)
        var tail_out: [2][32]u8 = undefined;
        try std.testing.expectEqual(@as(u64, 8), (try wait(&hasher, .{ .job_id = 8, .buf = content[2 * block ..], .out = &tail_out, .kind = .blocks })).job_id);
        try std.testing.expectEqualSlices([32]u8, leaves[2..4], &tail_out);
    }
}

test "hasher shutdown returns every abandoned Merkle chunk once" {
    const allocator = std.testing.allocator;
    const data: [16 * 1024]u8 = @splat('B');
    var hasher: Hasher = .{ .real = try .create(allocator, 1) };
    defer hasher.deinit();
    const count = 24;
    var outs: [count][1][32]u8 = undefined;
    for (0..count) |i| {
        try hasher.submitMerkleChunk(.{
            .job_id = i + 1,
            .buf = &data,
            .out = &outs[i],
            .kind = .{ .piece = 1 },
        });
    }
    var seen: [count]u32 = @splat(0);
    const Capture = struct {
        fn abandon(counts: *[count]u32, job_id: u64) void {
            counts[@intCast(job_id - 1)] += 1;
        }
    };
    hasher.abandonMerkleJobs(&seen, Capture.abandon);
    hasher.abandonMerkleJobs(&seen, Capture.abandon);
    const expected: [count]u32 = @splat(1);
    try std.testing.expectEqual(expected, seen);
    try std.testing.expect(!hasher.hasPendingWork());
}

// ── SimHasher tests ─────────────────────────────────────────

test "SimHasher: same input produces same valid/invalid verdict (determinism)" {
    const allocator = std.testing.allocator;

    inline for ([_]u64{ 0, 0xdeadbeef, 0xfeedface }) |seed| {
        var hasher = try SimHasher.create(allocator, seed);
        defer {
            hasher.deinit();
            allocator.destroy(hasher);
        }

        // Submit a piece whose data hashes to the expected value
        const data1 = try allocator.alloc(u8, 4);
        @memcpy(data1, "spam");
        var expected1: [20]u8 = undefined;
        Sha1.hash("spam", &expected1, .{});
        try hasher.submitVerify(0, 0, data1, expected1, 0);

        // And a piece whose data does NOT hash to the expected value
        const data2 = try allocator.alloc(u8, 4);
        @memcpy(data2, "eggs");
        var expected2: [20]u8 = undefined;
        Sha1.hash("spam", &expected2, .{}); // wrong hash for "eggs"
        try hasher.submitVerify(1, 1, data2, expected2, 0);

        // Drain — should fire immediately because submit is synchronous
        var swap_buf = std.ArrayList(RealHasher.Result).empty;
        defer swap_buf.deinit(allocator);
        const results = hasher.drainResultsInto(&swap_buf);
        try std.testing.expectEqual(@as(usize, 2), results.len);

        // Order is deterministic: submit order is preserved (no
        // worker-thread interleave to randomise it).
        try std.testing.expectEqual(@as(u32, 0), results[0].piece_index);
        try std.testing.expect(results[0].valid);
        allocator.free(results[0].piece_buf);

        try std.testing.expectEqual(@as(u32, 1), results[1].piece_index);
        try std.testing.expect(!results[1].valid);
        allocator.free(results[1].piece_buf);
    }
}

test "SimHasher: spawns no real threads" {
    const allocator = std.testing.allocator;

    // Sanity: SimHasher's create path must not call std.Thread.spawn.
    // We can't easily intercept Thread.spawn, but we can assert the
    // public-surface invariants: threadCount == 0.
    var hasher = try SimHasher.create(allocator, 0);
    defer {
        hasher.deinit();
        allocator.destroy(hasher);
    }

    try std.testing.expectEqual(@as(usize, 0), hasher.threadCount());
}

test "SimHasher: results visible on next drain (queue lifecycle)" {
    const allocator = std.testing.allocator;

    var hasher = try SimHasher.create(allocator, 1);
    defer {
        hasher.deinit();
        allocator.destroy(hasher);
    }

    var swap_buf = std.ArrayList(RealHasher.Result).empty;
    defer swap_buf.deinit(allocator);

    // Pre-submit: drain returns nothing.
    {
        const results = hasher.drainResultsInto(&swap_buf);
        try std.testing.expectEqual(@as(usize, 0), results.len);
    }
    swap_buf.clearRetainingCapacity();

    // Submit one piece — hasPendingWork should be true.
    const data = try allocator.alloc(u8, 4);
    @memcpy(data, "spam");
    var expected: [20]u8 = undefined;
    Sha1.hash("spam", &expected, .{});
    try hasher.submitVerify(0, 0, data, expected, 0);

    try std.testing.expect(hasher.hasPendingWork());

    // Drain — result is visible, queue empties.
    {
        const results = hasher.drainResultsInto(&swap_buf);
        try std.testing.expectEqual(@as(usize, 1), results.len);
        try std.testing.expect(results[0].valid);
        allocator.free(results[0].piece_buf);
    }
    swap_buf.clearRetainingCapacity();
    try std.testing.expect(!hasher.hasPendingWork());
}

test "SimHasher: verify results can be delayed by drain ticks" {
    const allocator = std.testing.allocator;

    var hasher = try SimHasher.create(allocator, 1);
    defer {
        hasher.deinit();
        allocator.destroy(hasher);
    }
    hasher.setFaults(.{
        .verify_result_delay_ticks_min = 2,
        .verify_result_delay_ticks_max = 2,
    });

    // The loop may not sleep while a result waits for its passes.
    var wakes: usize = 0;
    hasher.setWaker(.{ .ctx = &wakes, .wake_fn = struct {
        fn wake(ctx: ?*anyopaque) void {
            @as(*usize, @ptrCast(@alignCast(ctx.?))).* += 1;
        }
    }.wake });

    var swap_buf = std.ArrayList(RealHasher.Result).empty;
    defer swap_buf.deinit(allocator);

    const data = try allocator.alloc(u8, 4);
    @memcpy(data, "spam");
    var expected: [20]u8 = undefined;
    Sha1.hash("spam", &expected, .{});
    try hasher.submitVerify(0, 0, data, expected, 0);

    try std.testing.expect(hasher.hasPendingWork());
    try std.testing.expectEqual(1, wakes);

    {
        const results = hasher.drainResultsInto(&swap_buf);
        try std.testing.expectEqual(@as(usize, 0), results.len);
    }
    swap_buf.clearRetainingCapacity();
    try std.testing.expect(hasher.hasPendingWork());
    try std.testing.expectEqual(2, wakes);

    {
        const results = hasher.drainResultsInto(&swap_buf);
        try std.testing.expectEqual(@as(usize, 1), results.len);
        try std.testing.expect(results[0].valid);
        allocator.free(results[0].piece_buf);
    }
    swap_buf.clearRetainingCapacity();
    try std.testing.expect(!hasher.hasPendingWork());
    try std.testing.expectEqual(2, wakes);
}

test "SimHasher: deinit defensively frees outstanding piece bufs" {
    // Mirrors the production hasher's defensive deinit (regression for
    // the leak that motivated event_loop_health_test's third test).
    // testing.allocator panics on leaks; without the cleanup this would
    // leak the piece_buf submitted but never drained.
    var hasher = try SimHasher.create(std.testing.allocator, 0);

    const data = try std.testing.allocator.alloc(u8, 4);
    @memcpy(data, "spam");
    var expected: [20]u8 = undefined;
    Sha1.hash("spam", &expected, .{});
    try hasher.submitVerify(0, 0, data, expected, 0);

    // Skip drain — deinit must free `data` itself.
    hasher.deinit();
    std.testing.allocator.destroy(hasher);
}

test "SimHasher: same seed produces same delay sequence" {
    const allocator = std.testing.allocator;

    // Roll many verify-delay trials with two SimHashers sharing a seed;
    // their sequences must match element-for-element.
    var h1 = try SimHasher.create(allocator, 0xfeedface);
    defer {
        h1.deinit();
        allocator.destroy(h1);
    }
    h1.setFaults(.{ .verify_result_delay_ticks_min = 0, .verify_result_delay_ticks_max = 100 });

    var h2 = try SimHasher.create(allocator, 0xfeedface);
    defer {
        h2.deinit();
        allocator.destroy(h2);
    }
    h2.setFaults(.{ .verify_result_delay_ticks_min = 0, .verify_result_delay_ticks_max = 100 });

    var i: u32 = 0;
    while (i < 1024) : (i += 1) {
        try std.testing.expectEqual(
            h1.verifyResultDelayTicks(),
            h2.verifyResultDelayTicks(),
        );
    }
}
