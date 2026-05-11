//! Zig 0.15-style time helpers on top of Zig 0.16 `std.Io` time.

const std = @import("std");

fn io() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

fn now() std.Io.Timestamp {
    return std.Io.Timestamp.now(io(), .real);
}

pub fn timestamp() i64 {
    return now().toSeconds();
}

pub fn milliTimestamp() i64 {
    return now().toMilliseconds();
}

pub fn nanoTimestamp() i128 {
    return @intCast(now().toNanoseconds());
}

pub const Timer = struct {
    started: std.Io.Timestamp,

    pub fn start() error{Unsupported}!Timer {
        return .{ .started = std.Io.Timestamp.now(io(), .awake) };
    }

    pub fn read(self: *Timer) u64 {
        const current = std.Io.Timestamp.now(io(), .awake);
        const elapsed = self.started.durationTo(current).nanoseconds;
        if (elapsed <= 0) return 0;
        return @intCast(elapsed);
    }
};
