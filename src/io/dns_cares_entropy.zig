//! Entropy for the bundled Linux c-ares library.
const std = @import("std");
const linux = std.os.linux;

/// c-ares fills its cache with blocking getrandom calls using flags zero.
/// Use the kernel directly for the same behavior on both C libraries. The
/// caller handles partial reads, but retries errors or falls back to its own
/// generator. Stop if the kernel cannot provide secure randomness.
export fn varuna_cares_getrandom(buf: [*]u8, len: usize, flags: c_uint) isize {
    std.debug.assert(flags == 0);
    if (len == 0) return 0;
    while (true) {
        const result = linux.getrandom(buf, len, flags);
        switch (linux.errno(result)) {
            .SUCCESS => if (result != 0) return @intCast(result),
            .INTR => continue,
            else => {},
        }
        @panic("c-ares: secure OS randomness unavailable");
    }
}
