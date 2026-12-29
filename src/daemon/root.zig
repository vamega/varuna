pub const categories = @import("categories.zig");
pub const main_loop = @import("main_loop.zig");
pub const placement_policy = @import("placement_policy.zig");
pub const preferences = @import("preferences.zig");
pub const preview = @import("preview.zig");
pub const queue_manager = @import("queue_manager.zig");
pub const session_manager = @import("session_manager.zig");
pub const session_scan = @import("session_scan.zig");
pub const suspect_files = @import("suspect_files.zig");
pub const torrent_restorer = @import("torrent_restorer.zig");
pub const systemd = @import("systemd.zig");
pub const torrent_session = @import("torrent_session.zig");

// Pull subsystem source-side `test "..."` blocks into the test runner.
// Mirrors the pattern in `src/io/root.zig` and `src/dht/root.zig`. Wired
// into `mod_tests` via `_ = daemon;` in `src/root.zig`'s test block.
test {
    _ = categories;
    _ = @import("file_owners.zig");
    _ = main_loop;
    _ = placement_policy;
    _ = preview;
    _ = queue_manager;
    _ = session_manager;
    _ = session_scan;
    _ = suspect_files;
    _ = systemd;
    _ = torrent_restorer;
    _ = torrent_session;
}
