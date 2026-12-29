//! Physical disk-operation deadline watchdog.
//!
//! A hung disk can keep an io_uring CQE pending forever. The watchdog separates
//! logical failure from physical completion:
//!
//!   * When an operation reaches its deadline, the watchdog unlinks it, calls
//!     the caller's `on_timeout` immediately (so the affected torrent and its
//!     `st_dev` siblings stop), and submits a best-effort `io.cancel`.
//!   * The watched `Completion`, its buffers, and any cancel completion stay
//!     owned by the kernel until BOTH the target operation and the cancel
//!     operation have returned through their callbacks. Only then is the
//!     original callback invoked, exactly once, with `error.DiskIoTimeout` in
//!     the original result variant.
//!
//! The deadline queue is an intrusive FIFO ordered by activation time. Callers
//! embed a `Watch` node in their own stable operation state, so there is no
//! per-op timer SQE and no heap allocation for the timer queue.

const std = @import("std");
const io_interface = @import("io_interface.zig");
const disk_scheduler = @import("disk_scheduler.zig");
const Clock = @import("clock.zig").Clock;

const WatchNode = struct {
    /// `*WatchdogOf(IO)` that owns this watch.
    owner: *anyopaque = undefined,
    prev: ?*Watch = null,
    next: ?*Watch = null,
    in_queue: bool = false,

    target: *io_interface.Completion = undefined,
    cancel_completion: io_interface.Completion = .{},
    deadline_ms: i64 = 0,
    /// Physical operation ticket for scheduler accounting; supplied by the
    /// submit boundary and never overwritten by `watch`.
    sample: disk_scheduler.Sample = .{},
    scheduler: ?*disk_scheduler.Scheduler = null,

    original_userdata: ?*anyopaque = null,
    original_cb: io_interface.Callback = undefined,
    on_timeout_userdata: ?*anyopaque = null,
    on_timeout: *const fn (?*anyopaque) void = undefined,

    /// The target completion is still held by the backend.
    target_pending: bool = false,
    /// A cancel completion is still held by the backend.
    cancel_pending: bool = false,
    /// A cancel has been submitted for this target at least once.
    cancel_submitted: bool = false,
    /// The logical deadline has passed.
    expired: bool = false,
    /// Result delivered by the target completion when it returns.
    target_result: ?io_interface.Result = null,
    /// Re-entrancy guard for callbacks and expiration.
    lifecycle_depth: u32 = 0,
    /// The original callback has been invoked.
    delivered: bool = false,
};

pub const Watch = WatchNode;

pub fn WatchdogOf(comptime IO: type) type {
    return struct {
        const Self = @This();
        pub const Watch = WatchNode;

        /// Default physical deadline. Tests may lower `timeout_ms`.
        pub const default_timeout_ms: i64 = 60 * std.time.ms_per_s;

        /// Physical deadline applied to newly watched operations.
        timeout_ms: i64 = default_timeout_ms,
        /// Optional adaptive scheduler; when set, physical targets feed its
        /// completion/timeout accounting without changing quiescence rules.
        scheduler: ?*disk_scheduler.Scheduler = null,
        /// Monotonic clock used to timestamp target completion latency.
        clock: ?*const Clock = null,

        head: ?*WatchNode = null,
        tail: ?*WatchNode = null,
        active_count: usize = 0,
        /// Expired watches awaiting their target (and cancel) completions.
        expired_pending: usize = 0,
        /// Cancel completions still held by the backend.
        cancels_in_flight: usize = 0,

        /// Link `node` at the tail after a successful physical submission.
        /// The completion must have been submitted with `WatchdogOf(IO).onTargetDone`
        /// and `node` as its userdata.
        pub fn watch(
            self: *Self,
            node: *WatchNode,
            target: *io_interface.Completion,
            original_userdata: ?*anyopaque,
            original_cb: io_interface.Callback,
            on_timeout_userdata: ?*anyopaque,
            on_timeout: *const fn (?*anyopaque) void,
            now_ms: i64,
            sample: disk_scheduler.Sample,
        ) void {
            std.debug.assert(!node.in_queue);
            std.debug.assert(!node.target_pending);
            std.debug.assert(!node.cancel_pending);
            std.debug.assert(node.lifecycle_depth == 0);

            node.* = .{
                .owner = @ptrCast(self),
                .target = target,
                .cancel_completion = .{},
                .deadline_ms = now_ms +| self.timeout_ms,
                .sample = sample,
                .scheduler = self.scheduler,
                .original_userdata = original_userdata,
                .original_cb = original_cb,
                .on_timeout_userdata = on_timeout_userdata,
                .on_timeout = on_timeout,
                .target_pending = true,
            };
            node.prev = self.tail;
            if (self.tail) |tail| tail.next = node else self.head = node;
            self.tail = node;
            node.in_queue = true;
            self.active_count += 1;
        }

        /// Undo a watch armed just before a submission that failed. The
        /// backend did not take the completion, so it has no callback to run.
        pub fn rollbackSubmit(self: *Self, node: *WatchNode) void {
            std.debug.assert(!node.expired);
            std.debug.assert(!node.cancel_pending);
            std.debug.assert(!node.cancel_submitted);
            std.debug.assert(node.lifecycle_depth == 0);
            if (node.in_queue) self.unlink(node);
            node.target_pending = false;
            if (node.scheduler) |scheduler| {
                scheduler.onPhysicalRollback(node.sample);
                node.sample = .{};
            }
        }

        fn unlink(self: *Self, node: *WatchNode) void {
            if (!node.in_queue) return;
            if (node.prev) |prev| prev.next = node.next else self.head = node.next;
            if (node.next) |next| next.prev = node.prev else self.tail = node.prev;
            node.prev = null;
            node.next = null;
            node.in_queue = false;
            std.debug.assert(self.active_count > 0);
            self.active_count -= 1;
        }

        /// Deadline of the earliest live node, if there is one.
        pub fn nextDeadlineMs(self: *const Self) ?i64 {
            return if (self.head) |node| node.deadline_ms else null;
        }

        pub fn hasWatches(self: *const Self) bool {
            return self.head != null;
        }

        /// Quarantined operations or cancels still owed a kernel completion.
        pub fn pendingOps(self: *const Self) usize {
            return self.expired_pending + self.cancels_in_flight;
        }

        /// Expire every node whose deadline has passed. Re-entrant callbacks
        /// may unlink other entries from the queue.
        pub fn expire(self: *Self, io: *IO, now_ms: i64) void {
            while (self.head) |node| {
                if (node.deadline_ms > now_ms) break;
                self.expireOne(io, node, now_ms);
            }
        }

        fn expireOne(self: *Self, io: *IO, node: *WatchNode, now_ms: i64) void {
            self.unlink(node);
            node.expired = true;
            self.expired_pending += 1;
            node.lifecycle_depth += 1;
            if (node.scheduler) |scheduler| scheduler.onPhysicalTimeout(node.sample, now_ms);

            node.on_timeout(node.on_timeout_userdata);

            // The timeout hook may have already routed a cancel through
            // `cancelWatch` (for example recheck destruction). Never submit a
            // second cancel for the same target, even if that first cancel
            // completed synchronously.
            if (node.target_pending and !node.cancel_pending and !node.cancel_submitted) {
                self.startCancel(io, node);
            }

            node.lifecycle_depth -= 1;
            if (node.lifecycle_depth == 0) self.maybeFinish(node);
        }

        fn startCancel(self: *Self, io: *IO, node: *WatchNode) void {
            if (node.cancel_submitted or node.cancel_pending or !node.target_pending) return;
            node.cancel_pending = true;
            node.cancel_submitted = true;
            self.cancels_in_flight += 1;
            io.cancel(
                .{ .target = node.target },
                &node.cancel_completion,
                node,
                onCancelDone,
            ) catch {
                node.cancel_pending = false;
                node.cancel_submitted = false;
                self.cancels_in_flight -= 1;
            };
        }

        /// Best-effort cancellation routed through this node's single cancel
        /// completion. The original callback waits until both the target and
        /// the cancel have returned.
        pub fn cancelWatch(self: *Self, io: *IO, node: *WatchNode) void {
            if (node.cancel_submitted or node.cancel_pending or !node.target_pending) return;
            node.lifecycle_depth += 1;
            self.startCancel(io, node);
            node.lifecycle_depth -= 1;
            if (node.lifecycle_depth == 0) self.maybeFinish(node);
        }

        pub fn onTargetDone(
            userdata: ?*anyopaque,
            _: *io_interface.Completion,
            result: io_interface.Result,
        ) io_interface.CallbackAction {
            const node: *WatchNode = @ptrCast(@alignCast(userdata.?));
            const self: *Self = @ptrCast(@alignCast(node.owner));
            node.lifecycle_depth += 1;

            if (!node.expired and node.in_queue) self.unlink(node);
            node.target_result = result;
            node.target_pending = false;

            if (node.scheduler) |scheduler| {
                const now_us = if (self.clock) |clock| clock.monotonicUs() else node.sample.started_us;
                const success = !node.expired and !node.cancel_submitted and resultSucceeded(result);
                scheduler.onPhysicalComplete(node.sample, now_us, success);
            }

            node.lifecycle_depth -= 1;
            if (node.lifecycle_depth == 0) self.maybeFinish(node);
            return .disarm;
        }

        fn resultSucceeded(result: io_interface.Result) bool {
            switch (result) {
                .read => |r| {
                    const n = r catch return false;
                    return n > 0;
                },
                .write => |r| {
                    const n = r catch return false;
                    return n > 0;
                },
                .fsync => |r| {
                    r catch return false;
                    return true;
                },
                .fallocate => |r| {
                    r catch return false;
                    return true;
                },
                else => return false,
            }
        }

        fn onCancelDone(
            userdata: ?*anyopaque,
            _: *io_interface.Completion,
            _: io_interface.Result,
        ) io_interface.CallbackAction {
            const node: *WatchNode = @ptrCast(@alignCast(userdata.?));
            const self: *Self = @ptrCast(@alignCast(node.owner));
            node.lifecycle_depth += 1;

            node.cancel_pending = false;
            std.debug.assert(self.cancels_in_flight > 0);
            self.cancels_in_flight -= 1;

            node.lifecycle_depth -= 1;
            if (node.lifecycle_depth == 0) self.maybeFinish(node);
            return .disarm;
        }

        fn maybeFinish(self: *Self, node: *WatchNode) void {
            if (node.lifecycle_depth != 0 or node.delivered) return;
            if (node.target_pending or node.cancel_pending) return;
            if (node.in_queue) self.unlink(node);

            node.delivered = true;
            if (node.expired) {
                std.debug.assert(self.expired_pending > 0);
                self.expired_pending -= 1;
            }

            const target = node.target;
            const original_userdata = node.original_userdata;
            const original_cb = node.original_cb;
            const result = if (node.expired)
                io_interface.failedResult(node.target.op, error.DiskIoTimeout)
            else
                node.target_result orelse io_interface.failedResult(node.target.op, error.OperationCanceled);

            _ = original_cb(original_userdata, target, result);
        }

        /// End every watched operation, releasing every loan. Used by tests and
        /// final teardown after the backend has been closed.
        pub fn reset(self: *Self) void {
            self.* = .{
                .timeout_ms = self.timeout_ms,
                .scheduler = self.scheduler,
                .clock = self.clock,
            };
        }
    };
}

// ── Tests ─────────────────────────────────────────────────

const testing = std.testing;

const FakeIO = struct {
    const Self = @This();
    const CancelMode = enum { hold, inline_cb, fail };

    cancel_mode: CancelMode = .hold,
    held: ?struct {
        target: *io_interface.Completion,
        completion: *io_interface.Completion,
        userdata: ?*anyopaque,
        callback: io_interface.Callback,
    } = null,
    cancels: u32 = 0,

    fn cancel(
        self: *Self,
        op: io_interface.CancelOp,
        completion: *io_interface.Completion,
        userdata: ?*anyopaque,
        callback: io_interface.Callback,
    ) !void {
        self.cancels += 1;
        switch (self.cancel_mode) {
            .fail => return error.PendingQueueFull,
            .hold => self.held = .{
                .target = op.target,
                .completion = completion,
                .userdata = userdata,
                .callback = callback,
            },
            .inline_cb => {
                completion.arm(.{ .cancel = op }, userdata, callback);
                _ = callback(userdata, completion, .{ .cancel = {} });
            },
        }
    }

    fn completeCancel(self: *Self, result: io_interface.Result) void {
        const held = self.held orelse return;
        self.held = null;
        _ = held.callback(held.userdata, held.completion, result);
    }
};

const Observed = struct {
    results: [8]io_interface.Result = undefined,
    count: usize = 0,
    timeouts: usize = 0,

    fn onDone(ud: ?*anyopaque, _: *io_interface.Completion, result: io_interface.Result) io_interface.CallbackAction {
        const self: *Observed = @ptrCast(@alignCast(ud.?));
        if (self.count < self.results.len) self.results[self.count] = result;
        self.count += 1;
        return .disarm;
    }

    fn onTimeout(ud: ?*anyopaque) void {
        const self: *Observed = @ptrCast(@alignCast(ud.?));
        self.timeouts += 1;
    }

    fn readAt(self: *const Observed, index: usize) anyerror!usize {
        return self.results[index].read;
    }
};

test "watchdog delivers a normal completion and unlinks" {
    const Watchdog = WatchdogOf(FakeIO);
    var dog: Watchdog = .{ .timeout_ms = 1000 };
    var target: io_interface.Completion = .{};
    target.op = .{ .read = .{ .fd = 1, .buf = &.{}, .offset = 0 } };
    var watch: Watch = .{};
    var seen: Observed = .{};
    dog.watch(&watch, &target, &seen, Observed.onDone, &seen, Observed.onTimeout, 100, .{});
    try testing.expectEqual(@as(?i64, 1100), dog.nextDeadlineMs());
    try testing.expectEqual(@as(usize, 1), dog.active_count);

    _ = Watchdog.onTargetDone(&watch, &target, .{ .read = @as(anyerror!usize, 17) });
    try testing.expectEqual(@as(usize, 1), seen.count);
    try testing.expectEqual(@as(usize, 17), try seen.readAt(0));
    try testing.expectEqual(@as(usize, 0), seen.timeouts);
    try testing.expectEqual(@as(usize, 0), dog.active_count);
    try testing.expectEqual(@as(?i64, null), dog.nextDeadlineMs());
}

test "watchdog cancel submission failure keeps the target quarantined" {
    const Watchdog = WatchdogOf(FakeIO);
    var io: FakeIO = .{ .cancel_mode = .fail };
    var dog: Watchdog = .{ .timeout_ms = 1000 };
    var target: io_interface.Completion = .{};
    target.op = .{ .read = .{ .fd = 1, .buf = &.{}, .offset = 0 } };
    var watch: Watch = .{};
    var seen: Observed = .{};
    dog.watch(&watch, &target, &seen, Observed.onDone, &seen, Observed.onTimeout, 0, .{});

    dog.expire(&io, 1_000);
    try testing.expectEqual(@as(usize, 1), seen.timeouts);
    try testing.expectEqual(@as(usize, 0), seen.count);
    try testing.expectEqual(@as(usize, 1), dog.expired_pending);
    try testing.expectEqual(@as(usize, 0), dog.cancels_in_flight);
    try testing.expect(!watch.cancel_pending);
    try testing.expect(watch.target_pending);

    // A late target still terminates exactly once with DiskIoTimeout.
    _ = Watchdog.onTargetDone(&watch, &target, .{ .read = @as(anyerror!usize, 12) });
    try testing.expectEqual(@as(usize, 1), seen.count);
    try testing.expectError(error.DiskIoTimeout, seen.readAt(0));
    try testing.expectEqual(@as(usize, 0), dog.expired_pending);
}

test "watchdog waits for both target and cancel after expiration" {
    const Watchdog = WatchdogOf(FakeIO);
    var io: FakeIO = .{ .cancel_mode = .hold };
    var dog: Watchdog = .{ .timeout_ms = 1000 };
    var target: io_interface.Completion = .{};
    target.op = .{ .read = .{ .fd = 1, .buf = &.{}, .offset = 0 } };
    var watch: Watch = .{};
    var seen: Observed = .{};
    dog.watch(&watch, &target, &seen, Observed.onDone, &seen, Observed.onTimeout, 0, .{});

    dog.expire(&io, 1_000);
    try testing.expectEqual(@as(usize, 1), seen.timeouts);
    try testing.expectEqual(@as(usize, 0), seen.count);
    try testing.expectEqual(@as(usize, 1), dog.expired_pending);
    try testing.expectEqual(@as(usize, 1), dog.cancels_in_flight);

    // Cancel finishes first. The target is still pending, so no callback yet.
    io.completeCancel(.{ .cancel = {} });
    try testing.expectEqual(@as(usize, 0), seen.count);
    try testing.expectEqual(@as(usize, 0), dog.cancels_in_flight);
    try testing.expectEqual(@as(usize, 1), dog.expired_pending);

    // Late success must be turned into DiskIoTimeout.
    _ = Watchdog.onTargetDone(&watch, &target, .{ .read = @as(anyerror!usize, 9) });
    try testing.expectEqual(@as(usize, 1), seen.count);
    try testing.expectError(error.DiskIoTimeout, seen.readAt(0));
    try testing.expectEqual(@as(usize, 0), dog.expired_pending);
}

test "watchdog target before cancel keeps the callback until cancel returns" {
    const Watchdog = WatchdogOf(FakeIO);
    var io: FakeIO = .{ .cancel_mode = .hold };
    var dog: Watchdog = .{ .timeout_ms = 1000 };
    var target: io_interface.Completion = .{};
    target.op = .{ .read = .{ .fd = 1, .buf = &.{}, .offset = 0 } };
    var watch: Watch = .{};
    var seen: Observed = .{};
    dog.watch(&watch, &target, &seen, Observed.onDone, &seen, Observed.onTimeout, 0, .{});

    dog.expire(&io, 1_000);
    _ = Watchdog.onTargetDone(&watch, &target, .{ .read = @as(anyerror!usize, 9) });
    try testing.expectEqual(@as(usize, 0), seen.count);
    try testing.expectEqual(@as(usize, 1), dog.cancels_in_flight);

    io.completeCancel(.{ .cancel = error.OperationNotFound });
    try testing.expectEqual(@as(usize, 1), seen.count);
    try testing.expectError(error.DiskIoTimeout, seen.readAt(0));
}

test "watchdog timeout hook cancelWatch inline completes only one cancel" {
    const Watchdog = WatchdogOf(FakeIO);
    const Host = struct {
        dog: *Watchdog,
        io: *FakeIO,
        watch: *Watch,
        timeouts: usize = 0,

        fn onTimeout(ud: ?*anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ud.?));
            self.timeouts += 1;
            self.dog.cancelWatch(self.io, self.watch);
        }
    };
    var io: FakeIO = .{ .cancel_mode = .inline_cb };
    var dog: Watchdog = .{ .timeout_ms = 1000 };
    var target: io_interface.Completion = .{};
    target.op = .{ .read = .{ .fd = 1, .buf = &.{}, .offset = 0 } };
    var watch: Watch = .{};
    var seen: Observed = .{};
    var host: Host = .{ .dog = &dog, .io = &io, .watch = &watch };
    dog.watch(&watch, &target, &seen, Observed.onDone, &host, Host.onTimeout, 0, .{});

    dog.expire(&io, 1_000);
    try testing.expectEqual(@as(usize, 1), host.timeouts);
    try testing.expectEqual(@as(u32, 1), io.cancels);
    try testing.expectEqual(@as(usize, 0), seen.count);
    try testing.expectEqual(@as(usize, 1), dog.expired_pending);
    try testing.expect(watch.cancel_submitted);
    try testing.expect(!watch.cancel_pending);

    _ = Watchdog.onTargetDone(&watch, &target, .{ .read = @as(anyerror!usize, 7) });
    try testing.expectEqual(@as(usize, 1), seen.count);
    try testing.expectError(error.DiskIoTimeout, seen.readAt(0));
    try testing.expectEqual(@as(usize, 0), dog.expired_pending);
}

test "watchdog rollbackSubmit unlinks a failed submission" {
    const Watchdog = WatchdogOf(FakeIO);
    var dog: Watchdog = .{ .timeout_ms = 1000 };
    var target: io_interface.Completion = .{};
    target.op = .{ .read = .{ .fd = 1, .buf = &.{}, .offset = 0 } };
    var watch: Watch = .{};
    var seen: Observed = .{};
    dog.watch(&watch, &target, &seen, Observed.onDone, &seen, Observed.onTimeout, 0, .{});
    try testing.expectEqual(@as(usize, 1), dog.active_count);
    dog.rollbackSubmit(&watch);
    try testing.expectEqual(@as(usize, 0), dog.active_count);
    try testing.expectEqual(@as(?i64, null), dog.nextDeadlineMs());
    try testing.expect(!watch.target_pending);
    try testing.expect(!watch.in_queue);
    try testing.expectEqual(@as(usize, 0), seen.count);
}

test "watchdog handles an inline cancel callback" {
    const Watchdog = WatchdogOf(FakeIO);
    var io: FakeIO = .{ .cancel_mode = .inline_cb };
    var dog: Watchdog = .{ .timeout_ms = 1000 };
    var target: io_interface.Completion = .{};
    target.op = .{ .write = .{ .fd = 1, .buf = "abcd", .offset = 0 } };
    var watch: Watch = .{};
    var seen: Observed = .{};
    dog.watch(&watch, &target, &seen, Observed.onDone, &seen, Observed.onTimeout, 0, .{});

    dog.expire(&io, 1_000);
    try testing.expectEqual(@as(usize, 1), seen.timeouts);
    try testing.expectEqual(@as(usize, 0), seen.count);
    try testing.expectEqual(@as(usize, 0), dog.cancels_in_flight);

    _ = Watchdog.onTargetDone(&watch, &target, .{ .write = @as(anyerror!usize, 4) });
    try testing.expectEqual(@as(usize, 1), seen.count);
    try testing.expectError(error.DiskIoTimeout, seen.results[0].write);
}

test "watchdog early cancelWatch waits for both completions then uses the target result" {
    const Watchdog = WatchdogOf(FakeIO);
    var io: FakeIO = .{ .cancel_mode = .hold };
    var dog: Watchdog = .{ .timeout_ms = 1000 };
    var target: io_interface.Completion = .{};
    target.op = .{ .fsync = .{ .fd = 1 } };
    var watch: Watch = .{};
    var seen: Observed = .{};
    dog.watch(&watch, &target, &seen, Observed.onDone, &seen, Observed.onTimeout, 0, .{});

    dog.cancelWatch(&io, &watch);
    try testing.expectEqual(@as(usize, 1), dog.cancels_in_flight);
    _ = Watchdog.onTargetDone(&watch, &target, .{ .fsync = error.OperationCanceled });
    try testing.expectEqual(@as(usize, 0), seen.count);

    io.completeCancel(.{ .cancel = {} });
    try testing.expectEqual(@as(usize, 1), seen.count);
    try testing.expectEqual(error.OperationCanceled, seen.results[0].fsync);
    try testing.expectEqual(@as(usize, 0), seen.timeouts);
}

test "watchdog expiration tolerates callbacks unlinking another watch" {
    const Watchdog = WatchdogOf(FakeIO);
    const Host = struct {
        dog: *Watchdog,
        io: *FakeIO,
        other: *Watch,
        other_target: *io_interface.Completion,
        other_seen: *Observed,
        timeouts: usize = 0,

        fn onTimeout(ud: ?*anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ud.?));
            self.timeouts += 1;
            _ = Watchdog.onTargetDone(self.other, self.other_target, .{ .read = @as(anyerror!usize, 1) });
        }
    };
    var io: FakeIO = .{};
    var dog: Watchdog = .{ .timeout_ms = 1000 };
    var first: io_interface.Completion = .{};
    first.op = .{ .read = .{ .fd = 1, .buf = &.{}, .offset = 0 } };
    var second: io_interface.Completion = .{};
    second.op = .{ .read = .{ .fd = 1, .buf = &.{}, .offset = 0 } };
    var w1: Watch = .{};
    var w2: Watch = .{};
    var s1: Observed = .{};
    var s2: Observed = .{};
    var host: Host = .{ .dog = &dog, .io = &io, .other = &w2, .other_target = &second, .other_seen = &s2 };
    dog.watch(&w1, &first, &s1, Observed.onDone, &host, Host.onTimeout, 0, .{});
    dog.watch(&w2, &second, &s2, Observed.onDone, &s2, Observed.onTimeout, 0, .{});

    dog.expire(&io, 1_000);
    try testing.expectEqual(@as(usize, 1), host.timeouts);
    try testing.expectEqual(@as(usize, 1), s2.count);
    try testing.expectEqual(@as(usize, 0), s1.count);
    try testing.expectEqual(@as(usize, 0), dog.active_count);
}
