//! Bugs in the daemon that the simulator finds and that are not fixed yet.
//!
//! While a switch is off, runs stay away from what triggers the bug, so that
//! they get further and find other things. When you fix a bug, delete its
//! switch here and what uses it. `--with NAME` turns one on, `--all` all.

const std = @import("std");

pub const Known = struct {
    /// At the end of a piece, a peer is asked for the same block again and
    /// again, because block stealing does not remember what it asked for.
    repeated_requests: bool = false,
    /// A call for a torrent that the daemon still restores after its start is
    /// answered with 200 and forgotten.
    early_calls: bool = false,
};
