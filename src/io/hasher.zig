const std = @import("std");
const log = @import("../logging.zig").scoped(.hasher);
const posix = @import("posix_compat");
const fs = @import("fs_compat");
const sync = @import("sync_compat");
const thread = @import("thread_compat");
const Waker = @import("io_interface.zig").Waker;
const crypto = @import("../crypto/root.zig");
const Sha1 = crypto.Sha1;
const Sha256 = crypto.Sha256;
const verify = @import("../storage/verify.zig");
const HashType = verify.HashType;
const merkle = @import("../torrent/merkle.zig");

const default_thread_count = 4;

/// Threadpool-based piece hasher for parallel SHA-1 verification.
/// The event loop submits pieces; the pool processes them concurrently;
/// results are collected via drainResults().
///
/// Also handles Merkle tree building jobs for BEP 52: reading piece data
/// from disk and computing SHA-256 hashes for an entire file's piece range.
/// These run on the same worker threads and deliver results through a
/// separate queue (popMerkleResult).
///
/// **Production hasher.** Sim tests should use `SimHasher` (added in a
/// follow-up commit) wrapped by the tagged-union `Hasher` variant; this
/// `RealHasher` struct retains the historical thread-pool semantics for
/// the daemon path.
pub const RealHasher = struct {
    allocator: std.mem.Allocator,
    threads: []std.Thread,
    running: std.atomic.Value(bool) = std.atomic.Value(bool).init(true),

    // Job queue: event loop pushes, worker threads pop
    queue_mutex: sync.Mutex = .{},
    queue_cond: sync.Condition = .{},
    pending_jobs: std.ArrayList(Job),

    // Result queue: worker threads push, event loop pops
    result_mutex: sync.Mutex = .{},
    completed_results: std.ArrayList(Result),

    // Merkle tree building: separate queues to avoid conflating with piece verify
    merkle_jobs: std.ArrayList(MerkleJob),
    merkle_results: std.ArrayList(MerkleResult),
    /// Jobs that have reserved space for a result. Guarded by `result_mutex`.
    merkle_result_reservations: usize = 0,

    /// Tells the event loop that there are results. Guarded by `result_mutex`.
    waker: ?Waker = null,

    // Count of jobs currently being processed by worker threads
    // (dequeued from pending_jobs but not yet added to completed_results).
    in_flight: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),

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

    /// Hashes of the tree of a file (BEP 52) from what is on disk. The
    /// submitter keeps the descriptor open until the job ends.
    pub const MerkleJob = struct {
        torrent_id: u32,
        file_index: u32,
        fd: posix.fd_t,
        /// A logical descriptor pool key or -1 when no lease is needed.
        file_key: posix.fd_t = -1,
        file_length: u64,
        piece_length: u32,
        /// Only the hashes of these blocks. Otherwise those of all pieces.
        blocks: ?BlockRange = null,
    };

    /// It may go beyond the end of the file, where the hashes are zero.
    pub const BlockRange = struct { first: u32, count: u32 };

    pub const MerkleResult = struct {
        torrent_id: u32,
        file_index: u32,
        file_key: posix.fd_t,
        blocks: ?BlockRange,
        /// The caller frees them. Null if the file could not be read.
        hashes: ?[][32]u8,
    };

    /// Create a heap-allocated RealHasher. Must be heap-allocated because
    /// worker threads hold pointers to it.
    ///
    /// `thread_count == 0` selects the **inline mode**: no worker threads
    /// are spawned, and `submitVerify` / `submitMerkleJob` process the
    /// job synchronously on the calling thread before returning. This is
    /// for sim tests that want deterministic step-driven hash results.
    pub fn create(allocator: std.mem.Allocator, thread_count: ?u32) !*RealHasher {
        const count = thread_count orelse default_thread_count;
        const self = try allocator.create(RealHasher);
        self.* = .{
            .allocator = allocator,
            .threads = try allocator.alloc(std.Thread, count),
            .pending_jobs = std.ArrayList(Job).empty,
            .completed_results = std.ArrayList(Result).empty,
            .merkle_jobs = std.ArrayList(MerkleJob).empty,
            .merkle_results = std.ArrayList(MerkleResult).empty,
        };

        var spawned: usize = 0;
        errdefer {
            self.running.store(false, .release);
            self.queue_cond.broadcast();
            for (self.threads[0..spawned]) |t| t.join();
            allocator.free(self.threads);
            allocator.destroy(self);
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

        for (self.pending_jobs.items) |job| {
            if (job.read_id == 0) self.allocator.free(job.piece_buf);
        }
        self.pending_jobs.deinit(self.allocator);

        // Defensive: free EVERY piece_buf in completed_results, not
        // just the invalid ones. In the production path,
        // peer_policy.processHashResults drains valid results into
        // pending_writes (and that loop frees the bufs after the disk
        // write fires). But on shutdown — tests calling deinit directly,
        // graceful drains that timed out, crash paths — completed_results
        // may still hold valid bufs the EL never got around to processing.
        // Without this defensive free, those bufs leak (EventLoop.deinit
        // destroys the RealHasher before its own drain phase can run).
        // Losing the verified data on disk is acceptable in shutdown;
        // leaking the buffer is not.
        for (self.completed_results.items) |result| {
            if (result.read_id == 0) self.allocator.free(result.piece_buf);
        }
        self.completed_results.deinit(self.allocator);

        // Clean up Merkle job/result queues
        self.merkle_jobs.deinit(self.allocator);
        for (self.merkle_results.items) |result| {
            if (result.hashes) |hashes| {
                self.allocator.free(hashes);
            }
        }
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

        if (self.isInline()) {
            // Process synchronously on the caller's thread and push the
            // result directly. Sim tests drain via `drainResultsInto`
            // on the next tick.
            const outcome = computeOutcome(job);
            self.result_mutex.lock();
            defer self.result_mutex.unlock();
            try self.completed_results.append(self.allocator, .{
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
            });
            if (self.waker) |waker| waker.wake();
            return;
        }

        self.queue_mutex.lock();
        defer self.queue_mutex.unlock();

        try self.pending_jobs.append(self.allocator, job);
        self.queue_cond.signal();
    }

    fn computeOutcome(job: Job) verify.Check {
        return verify.checkPiece(job.piece_buf[0..job.piece_length], job);
    }

    /// Called from the event loop thread. Does not block.
    pub fn submitMerkleJob(self: *RealHasher, job: MerkleJob) !void {
        self.queue_mutex.lock();
        errdefer self.queue_mutex.unlock();
        if (!self.running.load(.acquire)) return error.Canceled;
        if (!self.isInline()) try self.merkle_jobs.ensureUnusedCapacity(self.allocator, 1);
        {
            self.result_mutex.lock();
            defer self.result_mutex.unlock();
            // A worker must be able to report even a failed hash because
            // the result returns ownership of the file lease.
            try self.merkle_results.ensureUnusedCapacity(self.allocator, self.merkle_result_reservations + 1);
            self.merkle_result_reservations += 1;
        }
        if (self.isInline()) {
            self.queue_mutex.unlock();
            self.processMerkleJob(job);
            self.wakeLoop();
            return;
        }
        self.merkle_jobs.appendAssumeCapacity(job);
        self.queue_cond.signal();
        self.queue_mutex.unlock();
    }

    /// Atomically drain completed results into a caller-owned buffer.
    /// Called from the event loop thread. The returned slice is valid until
    /// the next call to drainResultsInto (which reuses the swap buffer).
    /// This avoids the TOCTOU race of the old drainResults+clearResults pair.
    pub fn drainResultsInto(self: *RealHasher, swap_buf: *std.ArrayList(Result)) []const Result {
        self.result_mutex.lock();
        defer self.result_mutex.unlock();

        // Swap: caller gets the completed results, hasher gets the (empty) swap buffer.
        // This is O(1) and lock-free for the caller's processing loop.
        const tmp = self.completed_results;
        self.completed_results = swap_buf.*;
        swap_buf.* = tmp;

        return swap_buf.items;
    }

    pub fn popMerkleResult(self: *RealHasher) ?MerkleResult {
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
            if (self.pending_jobs.items.len > 0) return true;
            if (self.merkle_jobs.items.len > 0) return true;
        }
        if (self.in_flight.load(.acquire) > 0) return true;
        {
            self.result_mutex.lock();
            defer self.result_mutex.unlock();
            if (self.completed_results.items.len > 0) return true;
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
            while (self.pending_jobs.items.len == 0 and
                self.merkle_jobs.items.len == 0 and
                self.running.load(.acquire))
            {
                self.queue_cond.timedWait(&self.queue_mutex, 1 * std.time.ns_per_s) catch {};
            }
            if (!self.running.load(.acquire)) {
                self.queue_mutex.unlock();
                return;
            }

            // Try Merkle job first (less frequent, higher value per job)
            if (self.merkle_jobs.items.len > 0) {
                const mjob = self.merkle_jobs.orderedRemove(0);
                _ = self.in_flight.fetchAdd(1, .acq_rel);
                self.queue_mutex.unlock();

                self.processMerkleJob(mjob);

                _ = self.in_flight.fetchSub(1, .acq_rel);
                self.wakeLoop();
                continue;
            }

            if (self.pending_jobs.items.len == 0) {
                self.queue_mutex.unlock();
                continue;
            }

            const job = self.pending_jobs.orderedRemove(0);
            _ = self.in_flight.fetchAdd(1, .acq_rel);
            self.queue_mutex.unlock();

            // Hash the piece (CPU-intensive, runs in parallel across pool)
            const outcome = computeOutcome(job);

            // Push result
            self.result_mutex.lock();
            self.completed_results.append(self.allocator, .{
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
            }) catch {
                // OOM: free the piece buffer to avoid leaking it. The piece
                // will appear stuck in-progress; the peer timeout mechanism
                // will eventually reclaim it, but at least we don't leak memory.
                if (job.read_id == 0) self.allocator.free(job.piece_buf);
                log.err("out of memory appending hash result, freed buffer", .{ .piece = job.piece_index });
                self.result_mutex.unlock();
                _ = self.in_flight.fetchSub(1, .acq_rel);
                continue;
            };
            self.result_mutex.unlock();
            _ = self.in_flight.fetchSub(1, .acq_rel);

            self.wakeLoop();
        }
    }

    /// Runs on a worker thread, so it may wait for the disk.
    fn processMerkleJob(self: *RealHasher, job: MerkleJob) void {
        self.pushMerkleResult(.{
            .torrent_id = job.torrent_id,
            .file_index = job.file_index,
            .file_key = job.file_key,
            .blocks = job.blocks,
            .hashes = hashFile(self.allocator, job, &self.running) catch null,
        });
    }

    /// A file can take minutes, and an exit does not wait for it.
    fn hashFile(allocator: std.mem.Allocator, job: MerkleJob, running: *const std.atomic.Value(bool)) ![][32]u8 {
        const block_size = merkle.block_size;
        const buf = try allocator.alloc(u8, @max(job.piece_length, block_size));
        defer allocator.free(buf);
        if (job.blocks) |range| {
            const hashes = try allocator.alloc([32]u8, range.count);
            errdefer allocator.free(hashes);
            @memset(hashes, merkle.zero_hash);
            const per_read = buf.len / block_size;
            var done: usize = 0;
            while (done < range.count) : (done += per_read) {
                if (!running.load(.acquire)) return error.Canceled;
                const count = @min(per_read, range.count - done);
                const bytes = try readFile(job, (@as(u64, range.first) + done) * block_size, buf[0 .. count * block_size]);
                if (bytes.len == 0) break;
                for (hashes[done..][0..count], 0..) |*hash, i| hash.* = merkle.blockHash(bytes, i);
            }
            return hashes;
        }
        const leaf_count = merkle.leavesPerPiece(job.piece_length, job.file_length);
        const hashes = try allocator.alloc([32]u8, @intCast(try std.math.divCeil(u64, job.file_length, job.piece_length)));
        errdefer allocator.free(hashes);
        for (hashes, 0..) |*hash, i| {
            if (!running.load(.acquire)) return error.Canceled;
            hash.* = merkle.pieceHash(try readFile(job, @as(u64, i) * job.piece_length, buf[0..job.piece_length]), leaf_count);
        }
        return hashes;
    }

    /// What the file has at `offset`: all of `buf`, or less at its end.
    fn readFile(job: MerkleJob, offset: u64, buf: []u8) ![]const u8 {
        const bytes = buf[0..@intCast(@min(buf.len, job.file_length -| offset))];
        if (bytes.len > 0 and try posix.pread(job.fd, bytes, offset) != bytes.len) return error.EndOfFile;
        return bytes;
    }

    /// Push a Merkle result onto the result queue (called from worker thread).
    fn pushMerkleResult(self: *RealHasher, result: MerkleResult) void {
        self.result_mutex.lock();
        defer self.result_mutex.unlock();
        self.merkle_result_reservations -= 1;
        self.merkle_results.appendAssumeCapacity(result);
    }
};

/// Deterministic, single-threaded hasher for simulation tests.
///
/// Mirrors `RealHasher`'s public surface (`submitVerify`,
/// `submitVerifyEx`, `submitMerkleJob`, `drainResultsInto`,
/// `popMerkleResult`, `hasPendingWork`, `setWaker`,
/// `threadCount`, `deinit`) so the tagged-union `Hasher` (next commit)
/// can dispatch on the active variant without consumers caring which
/// backend they hold.
///
/// ## Design
///
/// Submissions hash synchronously on the caller (event-loop) thread and
/// push the result onto an internal queue. The next call to
/// `drainResultsInto` returns the queued results — the same shape as
/// the real hasher, just without the worker-thread hop.  Sim tests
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
/// `FaultConfig.merkle_pread_fault_prob` lets tests simulate pread
/// failures during Merkle tree building. Verification jobs can also be
/// delayed by drain ticks, so tests can force late hash completions
/// after other simulated I/O events have advanced. The knobs are
/// consulted by a caller-supplied seeded `runtime.Random`-style PRNG
/// so two test runs with the same seed produce the same fault sequence.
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

    /// Pending Merkle results — same lifecycle as `completed_results`,
    /// drained via `popMerkleResult`.
    merkle_results: std.ArrayList(RealHasher.MerkleResult),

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
        /// Probability ([0.0, 1.0]) that the reads of a
        /// Merkle build job is treated as failed. The job returns
        /// `hashes = null` in the result, mirroring the real
        /// hasher's behaviour when a pread fails. 0 disables.
        merkle_pread_fault_prob: f32 = 0.0,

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

        for (self.merkle_results.items) |result| {
            if (result.hashes) |hashes| {
                self.allocator.free(hashes);
            }
        }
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

    pub fn submitMerkleJob(self: *SimHasher, job: RealHasher.MerkleJob) !void {
        try self.merkle_results.ensureUnusedCapacity(self.allocator, 1);
        self.merkle_results.appendAssumeCapacity(.{
            .torrent_id = job.torrent_id,
            .file_index = job.file_index,
            .file_key = job.file_key,
            .blocks = job.blocks,
            .hashes = if (self.shouldInjectMerklePreadFault()) null else RealHasher.hashFile(self.allocator, job, &.init(true)) catch null,
        });
        if (self.waker) |waker| waker.wake();
    }

    fn shouldInjectMerklePreadFault(self: *SimHasher) bool {
        if (self.faults.merkle_pread_fault_prob <= 0.0) return false;
        const roll = self.rng.random().float(f32);
        return roll < self.faults.merkle_pread_fault_prob;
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

    pub fn popMerkleResult(self: *SimHasher) ?RealHasher.MerkleResult {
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
    // Consumers continue to write `Hasher.Result` / `Hasher.MerkleResult`
    // / `Hasher.VerifyOptions`; both backends share the same record
    // shapes so we just hoist them up to the union.
    pub const Result = RealHasher.Result;
    pub const MerkleResult = RealHasher.MerkleResult;
    pub const Job = RealHasher.Job;
    pub const MerkleJob = RealHasher.MerkleJob;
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

    pub fn submitMerkleJob(self: *Hasher, job: MerkleJob) !void {
        switch (self.*) {
            .real => |h| return h.submitMerkleJob(job),
            .sim => |h| return h.submitMerkleJob(job),
        }
    }

    // ── Drain ──────────────────────────────────────────────

    pub fn drainResultsInto(self: *Hasher, swap_buf: *std.ArrayList(Result)) []const Result {
        switch (self.*) {
            .real => |h| return h.drainResultsInto(swap_buf),
            .sim => |h| return h.drainResultsInto(swap_buf),
        }
    }

    pub fn popMerkleResult(self: *Hasher) ?MerkleResult {
        switch (self.*) {
            inline else => |h| return h.popMerkleResult(),
        }
    }

    /// Join workers before returning unconsumed leases to the event loop.
    /// After joining, no queued Merkle job can read from its file.
    pub fn abandonMerkleJobs(self: *Hasher, owner: anytype, comptime release: anytype) void {
        if (self.* == .real) {
            const h = self.real;
            h.stopWorkers();
            for (h.merkle_jobs.items) |job| release(owner, job.file_key);
            h.merkle_jobs.clearRetainingCapacity();
            h.merkle_result_reservations = 0;
        }
        const allocator = switch (self.*) {
            inline else => |h| h.allocator,
        };
        while (self.popMerkleResult()) |result| {
            release(owner, result.file_key);
            if (result.hashes) |hashes| allocator.free(hashes);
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

    // Wait for results using the swap-based API
    var swap_buf = std.ArrayList(RealHasher.Result).empty;
    defer swap_buf.deinit(std.testing.allocator);

    var attempts: u32 = 0;
    var valid_count: u32 = 0;
    var invalid_count: u32 = 0;
    while (attempts < 100) : (attempts += 1) {
        thread.sleep(10 * std.time.ns_per_ms);
        const results = hasher.drainResultsInto(&swap_buf);
        for (results) |r| {
            if (r.valid) {
                valid_count += 1;
                std.testing.allocator.free(r.piece_buf);
            } else {
                invalid_count += 1;
                std.testing.allocator.free(r.piece_buf);
            }
        }
        swap_buf.clearRetainingCapacity();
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

/// A file of 2 blocks and 10 bytes, and what its jobs must give.
const HashedFile = struct {
    const block = 16 * 1024;
    const content: [2 * block + 10]u8 = @splat('A');

    dir: std.testing.TmpDir,
    fd: posix.fd_t,

    fn init() !HashedFile {
        var dir = std.testing.tmpDir(.{});
        const file = try dir.dir.createFile(std.testing.io, "a", .{ .read = true });
        try file.writeStreamingAll(std.testing.io, &content);
        return .{ .dir = dir, .fd = file.handle };
    }

    fn deinit(self: *HashedFile) void {
        posix.close(self.fd);
        self.dir.cleanup();
    }

    fn job(self: HashedFile, piece_length: u32, blocks: ?Hasher.BlockRange) Hasher.MerkleJob {
        return .{ .torrent_id = 1, .file_index = 2, .fd = self.fd, .file_length = content.len, .piece_length = piece_length, .blocks = blocks };
    }

    /// BEP 52: the leaves after the end of the file are zero, not hashes of zeros.
    fn leaves() [4][32]u8 {
        return .{ merkle.hashLeaf(content[0..block]), merkle.hashLeaf(content[0..block]), merkle.hashLeaf(content[0..10]), @splat(0) };
    }
};

test "a merkle job hashes the pieces or the blocks of a file" {
    var file = try HashedFile.init();
    defer file.deinit();
    const block = HashedFile.block;
    const leaves = HashedFile.leaves();
    const pairs = [_][32]u8{ merkle.hashPair(leaves[0], leaves[1]), merkle.hashPair(leaves[2], leaves[3]) };
    const allocator = std.testing.allocator;
    for ([_]Hasher{ .{ .real = try RealHasher.create(allocator, 1) }, .{ .sim = try SimHasher.create(allocator, 0) } }) |backend| {
        var hasher = backend;
        defer hasher.deinit();
        for ([_]struct { Hasher.MerkleJob, []const [32]u8 }{
            .{ file.job(block, null), leaves[0..3] },
            .{ file.job(2 * block, null), &pairs },
            // One piece, which is smaller than the pieces of the torrent.
            .{ file.job(8 * block, null), &.{merkle.hashPair(pairs[0], pairs[1])} },
            .{ file.job(block, .{ .first = 0, .count = 4 }), &leaves },
            .{ file.job(8 * block, .{ .first = 0, .count = 4 }), &leaves },
            .{ file.job(2 * block, .{ .first = 2, .count = 2 }), leaves[2..4] },
            .{ file.job(2 * block, .{ .first = 4, .count = 2 }), &.{ @splat(0), @splat(0) } },
        }) |case| {
            const result = try waitForMerkleResult(&hasher, case[0]);
            defer allocator.free(result.hashes.?);
            try std.testing.expectEqual(1, result.torrent_id);
            try std.testing.expectEqual(2, result.file_index);
            try std.testing.expectEqual(case[0].blocks, result.blocks);
            try std.testing.expectEqualSlices([32]u8, case[1], result.hashes.?);
        }
        // A file that is not open, and one that is too short.
        var no_file = file.job(block, null);
        no_file.fd = -1;
        try std.testing.expectEqual(null, (try waitForMerkleResult(&hasher, no_file)).hashes);
        var short = file.job(block, .{ .first = 2, .count = 2 });
        short.file_length += 1;
        try std.testing.expectEqual(null, (try waitForMerkleResult(&hasher, short)).hashes);
    }
}

test "an exit does not wait until a whole file is hashed" {
    var file = try HashedFile.init();
    defer file.deinit();
    try std.testing.expectError(error.Canceled, RealHasher.hashFile(std.testing.allocator, file.job(HashedFile.block, null), &.init(false)));
}

test "hasher shutdown returns every abandoned Merkle file lease once" {
    const allocator = std.testing.allocator;
    var file = try HashedFile.init();
    defer file.deinit();
    var hasher: Hasher = .{ .real = try .create(allocator, 1) };
    defer hasher.deinit();
    const count = 24;
    for (0..count) |i| {
        var job = file.job(HashedFile.block, null);
        job.file_key = -2 - @as(posix.fd_t, @intCast(i));
        try hasher.submitMerkleJob(job);
    }
    var seen: [count]u32 = @splat(0);
    const Capture = struct {
        fn release(counts: *[count]u32, key: posix.fd_t) void {
            counts[@intCast(-2 - key)] += 1;
        }
    };
    hasher.abandonMerkleJobs(&seen, Capture.release);
    hasher.abandonMerkleJobs(&seen, Capture.release);
    const expected: [count]u32 = @splat(1);
    try std.testing.expectEqual(expected, seen);
    try std.testing.expect(!hasher.hasPendingWork());
}

fn waitForMerkleResult(hasher: *Hasher, job: Hasher.MerkleJob) !Hasher.MerkleResult {
    try hasher.submitMerkleJob(job);
    for (0..2000) |_| {
        if (hasher.popMerkleResult()) |result| return result;
        thread.sleep(std.time.ns_per_ms);
    }
    return error.NoResult;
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

test "SimHasher: merkle pread fault knob fails the job" {
    var file = try HashedFile.init();
    defer file.deinit();
    var hasher: Hasher = .{ .sim = try .create(std.testing.allocator, 0) };
    defer hasher.deinit();
    hasher.sim.setFaults(.{ .merkle_pread_fault_prob = 1.0 });
    try std.testing.expectEqual(null, (try waitForMerkleResult(&hasher, file.job(HashedFile.block, null))).hashes);
}

test "SimHasher: same seed produces same fault sequence" {
    const allocator = std.testing.allocator;

    // Set fault prob to 0.5 and roll many trials with two SimHashers
    // sharing a seed; their roll sequences must match byte-for-byte.
    var h1 = try SimHasher.create(allocator, 0xfeedface);
    defer {
        h1.deinit();
        allocator.destroy(h1);
    }
    h1.setFaults(.{ .merkle_pread_fault_prob = 0.5 });

    var h2 = try SimHasher.create(allocator, 0xfeedface);
    defer {
        h2.deinit();
        allocator.destroy(h2);
    }
    h2.setFaults(.{ .merkle_pread_fault_prob = 0.5 });

    var i: u32 = 0;
    while (i < 1024) : (i += 1) {
        try std.testing.expectEqual(
            h1.shouldInjectMerklePreadFault(),
            h2.shouldInjectMerklePreadFault(),
        );
    }
}
