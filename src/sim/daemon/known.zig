//! Bugs in the daemon that the simulator finds and that are not fixed yet.
//!
//! While a switch is off, runs stay away from what triggers the bug, so that
//! they get further and find other things. When you fix a bug, delete its
//! switch here and what uses it. `--with NAME` turns one on, `--all` all.

const std = @import("std");

pub const Known = struct {
    /// B2, B8: the API writes a name that is not UTF-8 as a list of numbers.
    odd_names: bool = false,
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
    /// A speed limit above 2^63 - 1 ends the daemon with a panic.
    huge_limits: bool = false,
    /// A pause is ignored, though the API answers 200, while the torrent still
    /// loads or is checked.
    lost_pause: bool = false,
    /// A recheck of a paused torrent makes it run again.
    recheck_resumes: bool = false,
    /// A recheck during a download: blocks of honest peers fail their hash, the
    /// peers are banned, and pieces stay claimed for ever.
    live_recheck: bool = false,
    /// Files of length zero are never created.
    empty_files: bool = false,
    /// The folder of a torrent whose `files` list has one entry is left out.
    lone_file: bool = false,
    /// `loadTransferStats` leaves its statement open. From the second time that
    /// a torrent is loaded, SQLite then refuses to save its pieces.
    unsaved_pieces: bool = false,
    /// `ApiServer.deinit` frees an answer that the kernel still sends.
    api_at_exit: bool = false,

    /// Failures that cannot be avoided by staying away from something. A run
    /// that ends so counts as "stopped by a known bug", not as passed.
    pub const Signature = struct { bug: []const u8, name: []const u8 };
    pub const signatures = [_]Signature{
        .{ .bug = "busy_tracker", .name = "thread-blocked in waitForBackgroundNetworkJobs (daemon/torrent_session.zig)" },
        .{ .bug = "api_at_exit", .name = "freed-in-flight in deinit (rpc/scratch.zig)" },
    };

    pub fn isKnown(self: Known, name: []const u8) bool {
        inline for (signatures) |s| {
            if (!@field(self, s.bug) and std.mem.eql(u8, s.name, name)) return true;
        }
        return false;
    }
};
