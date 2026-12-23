//! Bugs in the daemon that the simulator finds and that are not fixed yet.
//!
//! While a switch is off, runs stay away from what triggers the bug, so that
//! they get further and find other things. When you fix a bug, delete its
//! switch here and what uses it. `--with NAME` turns one on, `--all` all.

const std = @import("std");

pub const Known = struct {
    /// Pieces are saved only after the periodic sync. A pause or a normal exit
    /// loses those of the last 30 s, and they are downloaded again.
    unsynced_pieces: bool = false,
    /// With queueing on, torrents stop and start every few seconds, and announce
    /// each time.
    queue_flaps: bool = false,
    /// A torrent that is added again with another path counts as complete,
    /// because the database says so. Its files are not there.
    trusted_path: bool = false,
    /// The folder of a torrent whose `files` list has one entry is left out.
    lone_file: bool = false,
    /// `loadTransferStats` leaves its statement open. From the second time that
    /// a torrent is loaded, SQLite then refuses to save its pieces.
    unsaved_pieces: bool = false,
    /// At the end of a piece, a peer is asked for the same block again and
    /// again, because block stealing does not remember what it asked for.
    repeated_requests: bool = false,
};
