//! The property tests, in a program of their own: `zig build test-properties`.
//!
//! A property says what is true for every input. Hegel makes the inputs, and when
//! one fails it looks for the shortest one that still does. Write one with
//! `harness.check`, draw the inputs first, and then call the code under test
//! through `harness.call`.

test {
    _ = @import("harness.zig");
    _ = @import("bencode.zig");
    _ = @import("text.zig");
    _ = @import("torrents.zig");
    _ = @import("links.zig");
    _ = @import("parsers.zig");
    _ = @import("dns.zig");
    _ = @import("bans.zig");
    _ = @import("store.zig");
    _ = @import("fragments.zig");
    _ = @import("tracker_status.zig");
    _ = @import("logging.zig");
}
