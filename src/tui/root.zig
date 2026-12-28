//! The terminal client without its I/O: state, input and drawing.
//! `main.zig` adds the terminal and the network, `harness/` adds the tools that
//! let tests and agents look at the screen.
pub const api = @import("api.zig");
pub const fixture = @import("fixture.zig");
pub const grid = @import("grid.zig");
pub const key = @import("key.zig");
pub const model = @import("model.zig");
pub const render = @import("render.zig");
pub const session = @import("session.zig");
pub const store = @import("store.zig");
pub const target = @import("target.zig");
pub const text = @import("text.zig");
pub const theme = @import("theme.zig");

test {
    @import("std").testing.refAllDecls(@This());
    _ = target;
    _ = @import("model_test.zig");
    _ = @import("snapshot_test.zig");
}
