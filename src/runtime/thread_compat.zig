//! Zig 0.15-style thread helpers on top of Zig 0.16 `std.Io`.

const std = @import("std");

fn io() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

pub fn sleep(nanoseconds: u64) void {
    const ns: i96 = @intCast(nanoseconds);
    std.Io.sleep(io(), .fromNanoseconds(ns), .awake) catch {};
}
