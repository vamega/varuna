//! One iteration of the daemon's main loop, and the state it keeps between
//! iterations. `main.zig` runs it until shutdown. The whole-daemon simulator
//! (`src/sim/daemon/`) runs the same code, so what belongs to the behaviour of
//! the daemon belongs here and not in `main.zig`.

const std = @import("std");
const posix = @import("posix_compat");
const thread = @import("thread_compat");
const event_loop_mod = @import("../io/event_loop.zig");
const session_manager_mod = @import("session_manager.zig");

pub fn MainLoopOf(comptime IO: type) type {
    return struct {
        const Self = @This();

        event_loop: *event_loop_mod.EventLoopOf(IO),
        session_manager: *session_manager_mod.SessionManagerOf(IO),
        /// Listen socket for inbound peers, or -1. The caller closes it.
        listen_fd: *posix.fd_t,
        tick_count: u32 = 0,
        /// Whether the stopped announces have been sent.
        drain_announced: bool = false,

        /// Call before each `tick`. On the first call after draining began, it
        /// leaves the swarms, saves state and returns true.
        pub fn beginDrain(self: *Self) bool {
            if (!self.event_loop.draining or self.drain_announced) return false;
            self.drain_announced = true;
            self.session_manager.mutex.lock();
            defer self.session_manager.mutex.unlock();
            var iter = self.session_manager.sessions.iterator();
            while (iter.next()) |entry| {
                const sess = entry.value_ptr.*;
                if (sess.state == .metadata_fetching) sess.scheduleStoppedAnnounce();
                if (sess.state == .downloading or sess.state == .seeding) {
                    sess.scheduleStoppedAnnounce();
                    sess.persistNewCompletions();
                    sess.flushResume();
                }
            }
            return true;
        }

        /// Save the state of all running torrents, before the process exits.
        pub fn persistAll(self: *Self) void {
            self.session_manager.saveProgress();
        }

        pub fn tick(self: *Self) void {
            // Skip new work when draining: only keep ticking the event loop to
            // let in-flight transfers complete.
            if (!self.event_loop.draining) self.advanceSessions();

            // Tick shared event loop (non-blocking poll).
            // Also tick when the DHT/uTP UDP socket is open so DHT bootstrap
            // messages and incoming datagrams are processed even without TCP peers.
            // Always tick during drain so the drain timeout and completion checks run.
            const has_io = self.event_loop.draining or self.session_manager.hasActiveMoveJobs() or self.session_manager.hasActiveDeleteJobs() or self.event_loop.peer_count > 0 or self.event_loop.listen_fd >= 0 or self.event_loop.udp_fd >= 0 or self.event_loop.rechecks.items.len > 0 or self.event_loop.retired_stores.items.len > 0 or self.event_loop.metadata_fetches.items.len > 0 or self.event_loop.timer_pending;
            if (has_io) {
                self.session_manager.tickMoveJobs();
                self.session_manager.tickDeleteJobs();
                // Torrents that come back wait for this loop, not for I/O.
                const timeout_ms: u64 = if (self.session_manager.isBusyStarting()) 5 else 100;
                self.event_loop.submitTimeout(timeout_ms * std.time.ns_per_ms) catch {};
                self.event_loop.tick() catch {};
            } else {
                thread.sleep(10 * std.time.ns_per_ms);
            }
        }

        fn advanceSessions(self: *Self) void {
            self.session_manager.tickRestore();
            self.session_manager.tickStarts();
            const new_seed = self.session_manager.tickSessions();
            // Create the listen socket once for the first seeding torrent.
            if (new_seed and self.listen_fd.* < 0 and self.event_loop.transport_disposition.incoming_tcp) {
                self.event_loop.startTcpListener() catch {};
                if (self.event_loop.listen_fd >= 0) self.listen_fd.* = self.event_loop.listen_fd;
            }

            // Periodically run queue enforcement (~every 5s at 100ms tick).
            // This catches state transitions (download->seed) that free up slots.
            self.tick_count +%= 1;
            if (self.tick_count % 50 == 0) {
                self.session_manager.runQueueEnforcement();
            }

            // Periodically persist completed pieces to resume DB (~every 5s at 100ms tick),
            // refresh tracker announces when due, and trigger tracker scrapes for swarm
            // health stats.
            if (self.tick_count % 50 == 0) {
                self.session_manager.tickActiveSessions();
            }

            // Check share ratio / seeding time limits (~every 30s at 100ms tick)
            if (self.tick_count % 300 == 150) {
                _ = self.session_manager.checkShareLimits();
            }
        }
    };
}
