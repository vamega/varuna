//! One iteration of the daemon's main loop, and the state it keeps between
//! iterations. `main.zig` runs it until shutdown. The whole-daemon simulator
//! (`src/sim/daemon/`) runs the same code, so what belongs to the behaviour of
//! the daemon belongs here and not in `main.zig`.

const std = @import("std");
const thread = @import("thread_compat");
const event_loop_mod = @import("../io/event_loop.zig");
const session_manager_mod = @import("session_manager.zig");

pub fn MainLoopOf(comptime IO: type) type {
    return struct {
        const Self = @This();

        event_loop: *event_loop_mod.EventLoopOf(IO),
        session_manager: *session_manager_mod.SessionManagerOf(IO),
        /// When the queue was last looked at.
        queue_checked_ms: i64 = 0,
        /// Whether the stopped announces have been sent.
        drain_announced: bool = false,
        /// Idle event-loop wait timeout per pass (tests may lower this to avoid
        /// sleeping 100 ms per idle poll).
        idle_timeout_ms: u64 = 100,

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
                sess.leaveTrackers();
                if (sess.state == .downloading or sess.state == .seeding) {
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
            const has_io = self.event_loop.draining or self.session_manager.hasActiveMoveJobs() or self.session_manager.hasActiveDeleteJobs() or self.event_loop.peer_count > 0 or self.event_loop.listen_fd >= 0 or self.event_loop.udp_fd >= 0 or self.event_loop.rechecks.items.len > 0 or self.event_loop.merkle_jobs_running > 0 or self.event_loop.retired_stores.items.len > 0 or !self.event_loop.file_space.isIdle() or self.event_loop.metadata_fetches.items.len > 0 or self.event_loop.timer_pending or self.event_loop.disk_watchdog.hasWatches() or self.event_loop.disk_watchdog.pendingOps() > 0;
            // The ring's periodic wakeup must drive journal retries even
            // when no torrent listener or peer is active.
            if (has_io or self.event_loop.log_output != null) {
                self.session_manager.tickMoveJobs();
                self.session_manager.tickDeleteJobs();
                // Torrents that come back wait for this loop, not for I/O.
                var timeout_ms: u64 = if (self.session_manager.isBusyStarting()) @min(5, self.idle_timeout_ms) else self.idle_timeout_ms;
                if (self.event_loop.disk_watchdog.nextDeadlineMs()) |deadline_ms| {
                    const now_ms = self.event_loop.clock.monotonicMs();
                    const remaining_ms = deadline_ms -| now_ms;
                    timeout_ms = @min(timeout_ms, @as(u64, @intCast(@max(0, remaining_ms))));
                }
                self.event_loop.submitTimeout(timeout_ms * std.time.ns_per_ms) catch {};
                self.event_loop.tick() catch {};
            } else {
                thread.sleep(10 * std.time.ns_per_ms);
            }
        }

        fn advanceSessions(self: *Self) void {
            self.session_manager.tickRestore();
            self.session_manager.tickStarts();
            _ = self.session_manager.tickSessions();
            self.session_manager.tickTorrentUrlFetches();
            // A download that became a seed frees a place in the queue.
            const now_ms = self.event_loop.clock.nowMs();
            if (@abs(now_ms - self.queue_checked_ms) >= 5 * std.time.ms_per_s) {
                self.queue_checked_ms = now_ms;
                self.session_manager.runQueueEnforcement();
            }
            // These two choose when they have something to do.
            self.session_manager.tickActiveSessions();
            _ = self.session_manager.checkShareLimits();
        }
    };
}
