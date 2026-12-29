pub const huge_page_cache = @import("huge_page_cache.zig");
pub const db_path = @import("db_path.zig");
pub const delete_job = @import("delete_job.zig");
pub const disk_space = @import("disk_space.zig");
pub const manifest = @import("manifest.zig");
pub const move_job = @import("move_job.zig");
pub const path_confinement = @import("path_confinement.zig");
pub const piece_sets = @import("piece_sets.zig");
pub const resume_state = @import("state_db.zig");
pub const schema = @import("schema.zig");
pub const sqlite3 = @import("sqlite3.zig");
pub const torrent_store = @import("torrent_store.zig");
pub const torrent_store_writer = @import("torrent_store_writer.zig");
pub const verify = @import("verify.zig");
pub const writer = @import("writer.zig");

// Wire source-side `test "..."` blocks into the test runner. Mirrors
// the pattern in `src/torrent/root.zig`, `src/crypto/root.zig`, and
// `src/io/root.zig`. The parent `src/root.zig` test block must also
// opt-in via `_ = storage;`.
test {
    _ = huge_page_cache;
    _ = db_path;
    _ = delete_job;
    _ = manifest;
    _ = move_job;
    _ = path_confinement;
    _ = piece_sets;
    _ = resume_state;
    _ = torrent_store;
    _ = torrent_store_writer;
    _ = verify;
    _ = writer;
}
