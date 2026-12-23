//! Zig 0.15-style thread helpers on top of Zig 0.16 `std.Io`.

const std = @import("std");
const sim = @import("posix_compat").sim;

fn io() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

pub fn sleep(nanoseconds: u64) void {
    if (comptime sim) |s| return s.sleep(nanoseconds);
    const ns: i96 = @intCast(nanoseconds);
    std.Io.sleep(io(), .fromNanoseconds(ns), .awake) catch {};
}

/// A thread that does one job and is then joined. The simulator runs the job
/// on its own thread, at a time that it picks, but no later than `join`.
pub const Worker = if (sim) |s| s.Worker else std.Thread;

pub fn spawnWorker(comptime function: anytype, context: anytype) !Worker {
    if (comptime sim) |_| return Worker.spawn(function, context);
    return std.Thread.spawn(.{}, function, .{context});
}
