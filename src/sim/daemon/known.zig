//! Bugs in the daemon that the simulator finds and that are not fixed yet.
//!
//! While a switch is off, runs stay away from what triggers the bug, so that
//! they get further and find other things. When you fix a bug, delete its
//! switch here and what uses it. `--with NAME` turns one on, `--all` all.

const std = @import("std");

pub const Known = struct {
    /// B4: delete, pause, resume and shutdown wait for tracker requests on the
    /// thread that has to finish those requests.
    busy_tracker: bool = false,
    /// B5: chunked HTTP answers of trackers are not decoded.
    chunked: bool = false,
    /// B6: a request on a connection that the tracker just closed is lost.
    idle_close: bool = false,
    /// A failed announce is not repeated before the normal interval, which is
    /// 30 minutes for a torrent that never got an answer.
    slow_retry: bool = false,
    /// B9: a magnet link never starts.
    magnets: bool = false,
    /// A pause is ignored, though the API answers 200, while the torrent still
    /// loads or is checked.
    lost_pause: bool = false,
    /// A recheck that overlaps a download overwrites what completed meanwhile.
    /// The piece hashes are gone by then, so every piece fails and honest peers
    /// are banned.
    live_recheck: bool = false,
    /// Pieces are saved only after the periodic sync. A pause or a normal exit
    /// loses those of the last 30 s, and they are downloaded again.
    unsynced_pieces: bool = false,
    /// Partly downloaded pieces outlive a paused or deleted torrent. The next
    /// torrent with its number joins them: blocks of two torrents mix, honest
    /// peers are banned, or the download waits for ever.
    stale_pieces: bool = false,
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
    /// At exit the executors are not freed if a request is still open. This does
    /// no harm, because the process ends.
    leak_at_exit: bool = false,
    /// `ApiServer.deinit` frees an answer that the kernel still sends.
    api_at_exit: bool = false,

    /// Failures that cannot be avoided by staying away from something. A run
    /// that ends so counts as "stopped by a known bug", not as passed.
    pub const Signature = struct { bug: []const u8, name: []const u8 };
    pub const signatures = [_]Signature{
        .{ .bug = "busy_tracker", .name = "thread-blocked in waitForBackgroundNetworkJobs (daemon/torrent_session.zig)" },
        .{ .bug = "leak_at_exit", .name = "memory-leaked in create (io/http_executor.zig)" },
        .{ .bug = "leak_at_exit", .name = "memory-leaked in create (tracker/udp_executor.zig)" },
        .{ .bug = "api_at_exit", .name = "freed-in-flight in deinit (rpc/scratch.zig)" },
    };

    pub fn isKnown(self: Known, name: []const u8) bool {
        inline for (signatures) |s| {
            if (!@field(self, s.bug) and std.mem.eql(u8, s.name, name)) return true;
        }
        return false;
    }
};
