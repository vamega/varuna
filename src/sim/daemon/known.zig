//! Bugs in the daemon that the simulator finds and that are not fixed yet.
//!
//! While a switch is off, runs stay away from what triggers the bug, so that
//! they get further and find other things. When you fix a bug, delete its
//! switch here and what uses it. `--with NAME` turns one on, `--all` all.

const std = @import("std");

pub const Known = struct {
    /// A piece is fetched again while it is hashed or written.
    repeated_requests: bool = false,
    /// A call for a torrent that the daemon still restores after its start is
    /// answered with 200 and forgotten.
    early_calls: bool = false,
    /// A tag or limit that is removed while the worker thread of a new torrent
    /// starts comes back, because the thread has read it from the database.
    cleared_settings: bool = false,
};
