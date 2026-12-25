pub const clock = @import("clock.zig");
pub const Clock = clock.Clock;
pub const kernel = @import("kernel.zig");
pub const probe = @import("probe.zig");
pub const random = @import("random.zig");
pub const Random = random.Random;
pub const requirements = @import("requirements.zig");
pub const StatusLog = @import("status_log.zig");

// Pull subsystem source-side `test "..."` blocks into the test runner.
// Mirrors the pattern in `src/io/root.zig` and `src/dht/root.zig`. Wired
// into `mod_tests` via `_ = runtime;` in `src/root.zig`'s test block.
test {
    _ = clock;
    _ = kernel;
    _ = probe;
    _ = random;
    _ = requirements;
    _ = StatusLog;
}
