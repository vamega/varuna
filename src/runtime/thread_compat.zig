//! Zig 0.15-style thread helpers on top of Zig 0.16 `std.Io`.

const std = @import("std");
const builtin = @import("builtin");
const sim = @import("posix_compat").sim;

fn io() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

pub fn sleep(nanoseconds: u64) void {
    if (comptime sim) |s| return s.sleep(nanoseconds);
    const ns: i96 = @intCast(nanoseconds);
    std.Io.sleep(io(), .fromNanoseconds(ns), .awake) catch {};
}

/// A thread that is joined in the end. The simulator runs it
/// on its own thread, at a time that it picks, but no later than `join`.
pub const Worker = if (sim) |s| s.Worker else std.Thread;

pub fn spawnWorker(comptime function: anytype, context: anytype) !Worker {
    if (comptime sim) |_| return Worker.spawn(function, context);
    return std.Thread.spawn(.{}, function, .{context});
}

/// Before a job of a thread that waits for jobs: it may be slow to notice.
pub fn delayInSimulation() void {
    if (comptime sim) |s| s.sleep(s.workerDelay());
}

/// Let the other threads go first when there are not enough cores. Elsewhere
/// than on Linux this would be for the whole process.
pub fn lowerPriority() void {
    if (comptime sim != null or builtin.os.tag != .linux) return;
    const this_thread = 0;
    _ = std.os.linux.syscall3(.setpriority, 0, this_thread, 10);
}
