//! Bugs in the daemon that the simulator finds and that are not fixed yet.
//!
//! While a switch is off, runs stay away from what triggers the bug, so that
//! they get further and find other things. When you fix a bug, delete its
//! switch here and what uses it. `--with NAME` turns one on, `--all` all.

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
    /// Send buffers are freed or used again while the kernel may still read
    /// them: when a peer is removed, and when the API server stops.
    send_buffers: bool = false,
    /// At exit, memory is freed although receives were only asked to end.
    exit_drain: bool = false,
};
