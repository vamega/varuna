//! Compatibility wrappers for Zig 0.15 thread synchronization primitives.
//!
//! Zig 0.16 moved mutexes, conditions, and reset events under `std.Io`.
//! Varuna's call sites intentionally keep the old non-I/O signatures for now
//! while broader architecture stays on the in-tree I/O abstraction.

const std = @import("std");
const sim = @import("posix_compat").sim;

fn io() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

fn timeoutFromNanoseconds(ns: u64) std.Io.Timeout {
    return .{
        .duration = .{
            .raw = .fromNanoseconds(@intCast(ns)),
            .clock = .awake,
        },
    };
}

pub const Mutex = struct {
    inner: std.Io.Mutex = .init,

    pub fn lock(self: *Mutex) void {
        if (comptime sim) |s| return s.lock(self);
        self.inner.lockUncancelable(io());
    }

    pub fn tryLock(self: *Mutex) bool {
        return self.inner.tryLock();
    }

    pub fn unlock(self: *Mutex) void {
        self.inner.unlock(io());
    }
};

pub const Condition = struct {
    inner: std.Io.Condition = .init,

    pub fn wait(self: *Condition, mutex: *Mutex) void {
        if (comptime sim) |s| {
            _ = s.waitForSignal(self, mutex, null);
            return;
        }
        self.inner.waitUncancelable(io(), &mutex.inner);
    }

    pub fn timedWait(self: *Condition, mutex: *Mutex, timeout_ns: u64) error{Timeout}!void {
        if (comptime sim) |s| return if (s.waitForSignal(self, mutex, timeout_ns)) {} else error.Timeout;
        const op_io = io();
        const deadline = timeoutFromNanoseconds(timeout_ns).toDeadline(op_io);
        var epoch = self.inner.epoch.load(.acquire);

        {
            const prev_state = self.inner.state.fetchAdd(.{ .waiters = 1, .signals = 0 }, .monotonic);
            std.debug.assert(prev_state.waiters < std.math.maxInt(u16));
        }

        mutex.inner.unlock(op_io);
        defer mutex.inner.lockUncancelable(op_io);

        while (true) {
            const result = op_io.futexWaitTimeout(u32, &self.inner.epoch.raw, epoch, deadline);
            epoch = self.inner.epoch.load(.acquire);

            var prev_state = self.inner.state.load(.monotonic);
            result catch |err| {
                switch (err) {
                    error.Canceled => unreachable,
                }
            };

            while (true) {
                if (prev_state.signals > 0) {
                    prev_state = self.inner.state.cmpxchgWeak(prev_state, .{
                        .waiters = prev_state.waiters - 1,
                        .signals = prev_state.signals - 1,
                    }, .acquire, .monotonic) orelse return;
                } else {
                    std.debug.assert(prev_state.waiters > 0);
                    prev_state = self.inner.state.cmpxchgWeak(prev_state, .{
                        .waiters = prev_state.waiters - 1,
                        .signals = 0,
                    }, .acquire, .monotonic) orelse return error.Timeout;
                }
            }
        }
    }

    pub fn signal(self: *Condition) void {
        if (comptime sim) |s| return s.signal(self, 1);
        self.inner.signal(io());
    }

    pub fn broadcast(self: *Condition) void {
        if (comptime sim) |s| return s.signal(self, std.math.maxInt(usize));
        self.inner.broadcast(io());
    }
};

pub const ResetEvent = struct {
    inner: std.Io.Event = .unset,

    pub fn isSet(self: *const ResetEvent) bool {
        return self.inner.isSet();
    }

    pub fn wait(self: *ResetEvent) void {
        self.inner.waitUncancelable(io());
    }

    pub fn timedWait(self: *ResetEvent, timeout_ns: u64) error{Timeout}!void {
        self.inner.waitTimeout(io(), timeoutFromNanoseconds(timeout_ns)) catch |err| switch (err) {
            error.Timeout => return error.Timeout,
            error.Canceled => unreachable,
        };
    }

    pub fn set(self: *ResetEvent) void {
        self.inner.set(io());
    }

    pub fn reset(self: *ResetEvent) void {
        self.inner.reset();
    }
};
