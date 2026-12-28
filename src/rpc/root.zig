pub const auth = @import("auth.zig");
pub const body_stream = @import("body_stream.zig");
pub const compat = @import("compat.zig");
pub const handlers = @import("handlers.zig");
pub const health = @import("health.zig");
pub const listen_places = @import("listen_places.zig");
pub const json_body = @import("json_body.zig");
pub const multipart = @import("multipart.zig");
pub const params = @import("params.zig");
pub const preview_response = @import("preview_response.zig");
pub const scratch = @import("scratch.zig");
pub const server = @import("server.zig");
pub const sync = @import("sync.zig");
pub const torrent_add = @import("torrent_add.zig");
pub const torrent_list = @import("torrent_list.zig");

// Pull subsystem source-side `test "..."` blocks into the test runner.
// Mirrors the pattern in `src/io/root.zig` and `src/dht/root.zig`. Wired
// into `mod_tests` via `_ = rpc;` in `src/root.zig`'s test block.
test {
    _ = auth;
    _ = body_stream;
    _ = compat;
    _ = handlers;
    _ = health;
    _ = listen_places;
    _ = json_body;
    _ = multipart;
    _ = params;
    _ = preview_response;
    _ = scratch;
    _ = server;
    _ = sync;
    _ = torrent_add;
    _ = torrent_list;
}
