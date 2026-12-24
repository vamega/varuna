const std = @import("std");
const thread = @import("thread_compat");
const sync = @import("sync_compat");
const backend = @import("backend.zig");

/// Threads for jobs that block, each with an IO of its own. Both are kept for
/// the next job: to make and to free a thread and a ring costs the caller
/// milliseconds when other threads map memory at the same time, and a ring has
/// threads too.
pub fn WorkerPoolOf(comptime IO: type) type {
    return struct {
        const Self = @This();

        allocator: std.mem.Allocator,
        threads: []thread.Worker,
        /// How many of `threads` run. They are started when there is work.
        started: usize = 0,
        mutex: sync.Mutex = .{},
        work_cond: sync.Condition = .{},
        done_cond: sync.Condition = .{},
        first: ?*Job = null,
        last: ?*Job = null,
        stopping: bool = false,
        /// Jobs that are not idle. Belongs to the thread that submits.
        open_jobs: u32 = 0,
        /// Over the life of the pool, for tests.
        ios_made: std.atomic.Value(u32) = .init(0),

        /// Part of what the job works on. It must stay in place until the job is
        /// done.
        pub const Job = struct {
            run: *const fn (*Job, *Worker) void = undefined,
            next: ?*Job = null,
            pool: ?*Self = null,
            state: std.atomic.Value(State) = .init(.idle),

            const State = enum(u8) { idle, submitted, done };

            pub fn isIdle(self: *const Job) bool {
                return self.state.load(.acquire) == .idle;
            }

            pub fn isDone(self: *const Job) bool {
                return self.state.load(.acquire) == .done;
            }

            /// Take the job back, or if a thread has begun it, wait for its end.
            /// Then it is done, or it was idle.
            pub fn cancel(self: *Job) void {
                if (self.state.load(.acquire) != .submitted) return;
                // The pool finishes all jobs before it goes away.
                const pool = self.pool.?;
                pool.mutex.lock();
                defer pool.mutex.unlock();
                if (pool.withdraw(self)) return self.state.store(.done, .release);
                while (self.state.load(.acquire) == .submitted) pool.done_cond.wait(&pool.mutex);
            }

            /// The result has been taken, so the job can run again. Only for the
            /// thread that submits.
            pub fn reset(self: *Job) void {
                switch (self.state.load(.acquire)) {
                    .idle => return,
                    .submitted => unreachable,
                    .done => {},
                }
                self.state.store(.idle, .release);
                self.pool.?.open_jobs -= 1;
            }
        };

        /// What a job may use of the thread that runs it.
        pub const Worker = struct {
            pool: *Self,
            io: ?IO = null,

            pub fn getIo(self: *Worker) !*IO {
                if (self.io == null) {
                    self.io = try backend.initOneshotFor(IO, self.pool.allocator);
                    _ = self.pool.ios_made.fetchAdd(1, .monotonic);
                }
                return &self.io.?;
            }

            /// After an error, operations of the failed job may still be under way.
            pub fn dropIo(self: *Worker) void {
                if (self.io) |*io| io.deinit();
                self.io = null;
            }
        };

        pub fn create(allocator: std.mem.Allocator, max_threads: usize) !*Self {
            const self = try allocator.create(Self);
            errdefer allocator.destroy(self);
            self.* = .{ .allocator = allocator, .threads = try allocator.alloc(thread.Worker, max_threads) };
            return self;
        }

        /// Finishes the jobs that were submitted.
        pub fn destroy(self: *Self) void {
            self.mutex.lock();
            self.stopping = true;
            self.mutex.unlock();
            self.work_cond.broadcast();
            for (self.threads[0..self.started]) |t| t.join();
            self.allocator.free(self.threads);
            self.allocator.destroy(self);
        }

        /// Only one thread may submit.
        pub fn submit(self: *Self, job: *Job, run: *const fn (*Job, *Worker) void) !void {
            std.debug.assert(job.isIdle());
            if (self.started < self.threads.len and self.open_jobs >= self.started) {
                if (thread.spawnWorker(work, self)) |t| {
                    self.threads[self.started] = t;
                    self.started += 1;
                } else |err| if (self.started == 0) return err;
            }

            job.run = run;
            job.next = null;
            job.pool = self;
            job.state.store(.submitted, .release);
            {
                self.mutex.lock();
                defer self.mutex.unlock();
                if (self.last) |last| last.next = job else self.first = job;
                self.last = job;
            }
            self.open_jobs += 1;
            self.work_cond.signal();
        }

        fn work(self: *Self) void {
            var worker: Worker = .{ .pool = self };
            defer worker.dropIo();
            // On a machine with few cores a job would hold up the event loop.
            thread.lowerPriority();
            while (self.takeJob()) |job| {
                thread.delayInSimulation();
                job.run(job, &worker);
                {
                    self.mutex.lock();
                    defer self.mutex.unlock();
                    // The owner may free the job from here on.
                    job.state.store(.done, .release);
                }
                self.done_cond.broadcast();
            }
        }

        /// Whether the job was still waiting for a thread.
        fn withdraw(self: *Self, job: *Job) bool {
            var before: ?*Job = null;
            var next = self.first;
            while (next) |one| : (next = one.next) {
                if (one == job) {
                    if (before) |b| b.next = job.next else self.first = job.next;
                    if (self.last == job) self.last = before;
                    return true;
                }
                before = one;
            }
            return false;
        }

        fn takeJob(self: *Self) ?*Job {
            self.mutex.lock();
            defer self.mutex.unlock();
            while (true) {
                if (self.first) |job| {
                    self.first = job.next;
                    if (self.first == null) self.last = null;
                    return job;
                }
                if (self.stopping) return null;
                self.work_cond.wait(&self.mutex);
            }
        }
    };
}

test "a job that has not begun is taken back without a wait for the others" {
    const Pool = WorkerPoolOf(backend.RealIO);
    const Item = struct {
        job: Pool.Job = .{},
        may_end: std.atomic.Value(bool) = .init(true),
        began: std.atomic.Value(bool) = .init(false),

        fn run(job: *Pool.Job, _: *Pool.Worker) void {
            const self: *@This() = @alignCast(@fieldParentPtr("job", job));
            self.began.store(true, .release);
            while (!self.may_end.load(.acquire)) std.Thread.yield() catch {};
        }
    };
    const pool = try Pool.create(std.testing.allocator, 1);
    var items: [4]Item = @splat(.{});
    {
        defer pool.destroy();
        items[0].may_end.store(false, .release);
        for (&items) |*item| try pool.submit(&item.job, Item.run);
        while (!items[0].began.load(.acquire)) std.Thread.yield() catch {};

        for ([_]usize{ 1, 3 }) |i| items[i].job.cancel();
        items[3].job.reset();
        try pool.submit(&items[3].job, Item.run);
        items[0].may_end.store(true, .release);
    }
    for (&items, [_]bool{ true, false, true, true }) |*item, began| {
        try std.testing.expect(item.job.isDone());
        try std.testing.expectEqual(began, item.began.load(.acquire));
    }
}
