const std = @import("std");
const torrent_session_mod = @import("torrent_session.zig");
const fs = @import("fs_compat");
const manifest_mod = @import("../storage/manifest.zig");
const file_owners = @import("file_owners.zig");
const net = @import("net_compat");
const sync = @import("sync_compat");
const DefaultTorrentSession = torrent_session_mod.TorrentSession;
const Stats = torrent_session_mod.Stats;
const TorrentState = torrent_session_mod.State;
const ListFields = torrent_session_mod.ListFields;
const categories_mod = @import("categories.zig");
pub const CategoryStore = categories_mod.CategoryStore;
const suspect_files = @import("suspect_files.zig");
const topOf = suspect_files.topOf;
const isInside = suspect_files.isInside;
pub const TagStore = categories_mod.TagStore;
pub const QueueManager = @import("queue_manager.zig").QueueManager;
pub const QueueConfig = @import("queue_manager.zig").QueueConfig;
const state_db = @import("../storage/state_db.zig");
const ResumeDb = state_db.ResumeDb;
const SavedBannedIp = state_db.SavedBannedIp;
const SavedBannedRange = state_db.SavedBannedRange;
const Clock = @import("../runtime/clock.zig").Clock;
const SessionScan = @import("session_scan.zig").SessionScan;
const torrent_store = @import("../storage/torrent_store.zig");
const TorrentStore = torrent_store.TorrentStore;
const writer_mod = @import("../storage/torrent_store_writer.zig");
const preferences = @import("preferences.zig");
const placement = @import("placement_policy.zig");
const ShareLimitAction = @import("../share_limit_action.zig").ShareLimitAction;
const TorrentStoreWriter = writer_mod.TorrentStoreWriter;
const TorrentRestorerOf = @import("torrent_restorer.zig").TorrentRestorerOf;
const BanList = @import("../net/ban_list.zig").BanList;
const SmartBan = @import("../net/smart_ban.zig").SmartBan;
const UtpSocket = @import("../net/utp.zig").UtpSocket;
const http_executor_mod = @import("../io/http_executor.zig");
const udp_tracker_executor_mod = @import("../tracker/udp_executor.zig");
const session_mod = @import("../torrent/session.zig");
const move_job_mod = @import("../storage/move_job.zig");
const delete_job_mod = @import("../storage/delete_job.zig");
const Url = @import("../net/url.zig").Url;
pub const MoveJob = move_job_mod.MoveJob;
pub const MoveJobId = move_job_mod.JobId;
pub const MoveJobState = move_job_mod.State;
pub const MoveJobProgress = move_job_mod.Progress;
pub const DeleteJob = delete_job_mod.DeleteJob;
pub const DeleteJobId = delete_job_mod.JobId;
pub const DeleteJobState = delete_job_mod.State;
pub const DeleteJobProgress = delete_job_mod.Progress;

pub const TorrentListWindow = struct {
    start: usize,
    end: usize,

    /// A negative offset counts from the end. An offset outside the list means
    /// 0, and a limit of 0 or less means no limit, as in qBittorrent.
    pub fn init(len: usize, offset: i64, limit: i64) TorrentListWindow {
        const distance = @abs(offset);
        var start: usize = 0;
        if (offset > 0 and distance < len) start = @intCast(distance);
        if (offset < 0 and distance <= len) start = len - @as(usize, @intCast(distance));
        const count: usize = if (limit > 0) @intCast(@min(@abs(limit), len - start)) else len - start;
        return .{ .start = start, .end = start + count };
    }
};

/// Manages multiple torrent sessions for the daemon.
/// Thread-safe: the API server and event loop can access concurrently.
const event_loop_mod = @import("../io/event_loop.zig");
const DefaultEventLoop = event_loop_mod.EventLoop;
const dns_mod = @import("../io/dns.zig");
const backend = @import("../io/backend.zig");
const log = @import("logging").scoped(.session_manager);

/// Torrents that load at the same time, or that wait for the main loop to take
/// them over. After a restart thousands of torrents start at once.
const starts_max = 16;
/// Places of the queue that one pass of the main loop looks at to start torrents.
pub const start_walk_part = 512;
/// Torrents that start or are checked, and get a step in one pass.
pub const busy_walk_part = 512;
/// Torrents that announce or scrape on their schedule in one pass.
pub const tracker_requests_max = 32;
/// How long the URL of a torrent waits for the VPN of the user.
const url_wait_max_ms = std.time.ms_per_day;
/// Hundreds of torrents are searched in this time, and share one write.
const dht_save_interval_ms = 10 * std.time.ms_per_min;
/// Main-loop time for torrents that come back, per pass.
const restore_budget_ns = 5 * std.time.ns_per_ms;

/// Settings of a new torrent. The strings are borrowed.
pub const AddOptions = struct {
    auto_tmm: bool = false,
    category: []const u8 = "",
    /// Comma-separated.
    tags: []const u8 = "",
    /// Display name; empty for the name in the metainfo.
    name: []const u8 = "",
    /// Absolute incomplete-content directory, captured when accepting the add.
    download_path: []const u8 = "",
    /// Cookie header for fetching a remote `.torrent` URL.
    cookie: []const u8 = "",
    /// Add the torrent without starting it.
    stopped: bool = false,
    /// Ignore the queue limits when starting. Ignored with `stopped`.
    forced: bool = false,
    /// One-shot stop after metadata arrives or the first check finishes.
    stop_condition: torrent_session_mod.StopCondition = .none,
    /// Believe that the files are complete and right. See `skipCheck`.
    skip_checking: bool = false,
    sequential_download: bool = false,
    first_last_piece_prio: bool = false,
    top_of_queue: bool = false,
    dl_limit: u64 = 0,
    ul_limit: u64 = 0,
    ratio_limit: f64 = -2,
    seeding_time_limit: i64 = -2,
    inactive_seeding_time_limit: i64 = -2,
    share_limit_action: ShareLimitAction = .default,

    pub fn clone(self: AddOptions, allocator: std.mem.Allocator) !AddOptions {
        var copy = self;
        copy.category = try allocator.dupe(u8, self.category);
        errdefer allocator.free(copy.category);
        copy.tags = try allocator.dupe(u8, self.tags);
        errdefer allocator.free(copy.tags);
        copy.name = try allocator.dupe(u8, self.name);
        errdefer allocator.free(copy.name);
        copy.download_path = try allocator.dupe(u8, self.download_path);
        errdefer allocator.free(copy.download_path);
        copy.cookie = try allocator.dupe(u8, self.cookie);
        return copy;
    }

    fn free(self: AddOptions, allocator: std.mem.Allocator) void {
        allocator.free(self.category);
        allocator.free(self.tags);
        allocator.free(self.name);
        allocator.free(self.download_path);
        allocator.free(self.cookie);
    }
};

pub fn SessionManagerOf(comptime IO: type) type {
    return struct {
        const Self = @This();
        const TorrentSession = torrent_session_mod.TorrentSessionOf(IO);
        const EventLoop = event_loop_mod.EventLoopOf(IO);
        const UdpTrackerExecutor = udp_tracker_executor_mod.UdpTrackerExecutorOf(IO);
        const HttpExecutor = http_executor_mod.HttpExecutorOf(IO);
        const Restorer = TorrentRestorerOf(IO);

        /// A file job of this process, and the change that must be on the disk
        /// before it touches a file. null for none.
        const SavedFirst = ?writer_mod.Ticket;
        const Deletion = struct {
            job: *DeleteJob,
            info_hash: [20]u8,
            saved_first: SavedFirst,
            /// A batch stops all detached writers before committing any file removal.
            ready_for_unlink: bool = true,
            /// A job replayed from disk checks old and newly restored aliases
            /// before doing any work at the stored names.
            needs_alias_preflight: bool = false,
            alias_preflight: ?*file_owners.AliasScan = null,
            requires_saved_selection: bool = false,
            /// The torrent had created its files. If the job finds none of them,
            /// their disk is probably missing, and the next run tries again.
            files_expected: bool,
        };
        const MoveAliasPreflight = struct {
            hash: [40]u8,
            scan: *file_owners.AliasScan,
        };

        pub const TorrentAddUrlKind = enum {
            magnet,
            remote_torrent,
        };

        pub const TorrentAddUrl = struct {
            kind: TorrentAddUrlKind,
            value: []const u8,
        };

        /// What one URL entry of `torrents/add` did. qBittorrent reports an HTTP
        /// URL whose .torrent file is still downloading as pending, and a magnet
        /// link or duplicate as an immediate outcome.
        pub const TorrentAddOutcome = struct {
            outcome: enum { added, duplicate, pending },
            /// The hash of a torrent that was added at once (magnet links).
            info_hash_hex: ?[40]u8 = null,
        };

        const TorrentUrlFetchContext = struct {
            manager: *Self,
            url: []u8,
            save_path: []u8,
            options: AddOptions,
            added_ms: i64,
            /// Until `network.bind_device` or `network.bind_address` works.
            waiting: bool = false,

            // Paths and queries may contain private tracker passkeys.
            fn host(ctx: *const TorrentUrlFetchContext) []const u8 {
                return (Url.parse(ctx.url) catch return "<invalid>").host;
            }
        };

        allocator: std.mem.Allocator,
        mutex: sync.Mutex = .{},
        sessions: std.StringHashMap(*TorrentSession),
        next_sync_instance: u64 = 1,
        shared_event_loop: ?*EventLoop = null,
        roots: @import("../storage/path_confinement.zig").Roots = .{},
        validation_io: ?*IO = null,
        default_save_path: []const u8 = preferences.default_save_path,
        temp_path: []const u8 = "",
        temp_path_enabled: bool = false,
        auto_tmm_enabled: bool = false,
        torrent_changed_tmm_enabled: bool = true,
        save_path_changed_tmm_enabled: bool = false,
        category_changed_tmm_enabled: bool = false,
        placement_queue: std.DoublyLinkedList = .{},
        placement_count: usize = 0,
        owned_default_save_path: ?[]u8 = null,
        owned_temp_path: ?[]u8 = null,
        port: u16 = 6881,
        /// DNS resolver mode selected at startup, for runtime health.
        dns_mode: dns_mod.Mode = dns_mod.default_mode,
        max_peers: u32 = 50,
        hasher_threads: u32 = 4,
        resume_db_path: ?[*:0]const u8 = null,
        /// Masquerade as a different client for peer ID generation (e.g. "qBittorrent 5.1.4").
        masquerade_as: ?[]const u8 = null,
        /// Disable tracker announces; rely on DHT/PEX for peer discovery.
        disable_trackers: bool = false,
        /// Default periodic tracker announce interval, in seconds.
        default_announce_interval: u32 = torrent_session_mod.default_announce_interval_seconds,
        /// Minimum periodic tracker announce interval, in seconds.
        min_announce_interval: u32 = torrent_session_mod.min_announce_interval_seconds,

        // ── Global share ratio / seeding time limits ──────────
        /// Whether global ratio limit enforcement is enabled.
        max_ratio_enabled: bool = false,
        /// Target share ratio. -1 = disabled.
        max_ratio: f64 = -1.0,
        /// Action when a share limit is reached: 0 = stop, 1 = remove,
        /// 2 = enable super-seeding, 3 = remove torrent and content.
        max_ratio_act: u8 = 0,
        /// Whether global seeding time limit enforcement is enabled.
        max_seeding_time_enabled: bool = false,
        /// Maximum minutes to seed after completion. -1 = disabled.
        max_seeding_time: i64 = -1,
        /// Whether global inactive seeding time limit enforcement is enabled.
        max_inactive_seeding_time_enabled: bool = false,
        /// Maximum minutes to seed without uploading payload. -1 = disabled.
        max_inactive_seeding_time: i64 = -1,

        /// In-memory category and tag stores.
        category_store: CategoryStore,
        tag_store: TagStore,

        /// Queue manager for controlling how many torrents are active.
        queue_manager: QueueManager,
        /// Torrents currently being relocated by setLocation().
        relocating_torrents: std.AutoHashMap([40]u8, void),

        /// Active and recently-completed async file-move jobs. The map is
        /// keyed by `MoveJobId` (a monotonic counter assigned by
        /// `startMoveJob`). Entries persist after completion so the client
        /// can still poll the final status; the operator (or a periodic
        /// cleanup) calls `forgetMoveJob(id)` to free a finished job.
        move_jobs: std.AutoHashMap(MoveJobId, *MoveJob) = undefined,
        /// Monotonic counter assigning the next `MoveJobId`. Starts at 1
        /// so 0 is a valid sentinel ("no job").
        next_move_job_id: MoveJobId = 1,
        /// Maps `info_hash_hex` → currently-active `MoveJobId`. The fixed
        /// array key is stored by value so entries do not borrow from a
        /// `TorrentSession`. Prevents
        /// concurrent moves of the same torrent (the relocating_torrents
        /// guard catches this for the legacy path; this is the new
        /// equivalent).
        torrent_move_jobs: std.AutoHashMap([40]u8, MoveJobId) = undefined,
        /// Fire-and-forget `deleteFiles=true` jobs. These own manifest
        /// path copies and are destroyed once their event-loop state
        /// machines reach a terminal state.
        delete_jobs: std.AutoHashMap(DeleteJobId, Deletion) = undefined,
        next_delete_job_id: DeleteJobId = 1,
        /// Reused while one bulk removal detaches its selected torrents.
        delete_ownership_walk: ?file_owners.Claims = null,
        pending_alias_removals: std.ArrayList(PendingAliasRemoval) = .empty,

        /// Move jobs that wait for the resume DB to know about them.
        moves_saved_first: std.AutoHashMap(MoveJobId, writer_mod.Ticket),
        move_alias_preflights: std.AutoHashMapUnmanaged(MoveJobId, MoveAliasPreflight) = .empty,
        /// Torrents that the last run removed, whose files are to be deleted. The
        /// restorer has not made a job for them yet.
        unread_deletions: std.AutoHashMap([20]u8, void),

        /// The only writer of the resume DB. null without a `resume_db_path`.
        store_writer: ?*TorrentStoreWriter = null,
        preference_origins: preferences.Origins = .{},
        suspect_files: suspect_files.SuspectFiles,
        /// There was not enough memory for some torrents of the resume DB. They
        /// are not in `sessions`, and nobody knows their files.
        has_unusable_torrents: bool = false,
        /// DHT searches since the last save. A crash loses them, and then those
        /// torrents have their next turn too early.
        unsaved_dht_searches: std.ArrayList(torrent_store.Change.Search) = .empty,
        dht_searches_saved_ms: i64 = 0,
        store_options: writer_mod.Options = .{},
        /// Loads the torrents of the last run. null when all are here.
        restorer: ?*Restorer = null,
        /// Torrents of the last run that are not in `sessions` yet.
        restoring: std.AutoHashMap([20]u8, void),
        /// Torrents removed since the start. The resume DB may not have
        /// forgotten them yet, so nothing there counts when one comes back.
        removed: std.AutoHashMap([20]u8, void),
        /// Some queued torrents may start as soon as a start worker is free.
        starts_waiting: bool = false,
        /// The walk along the queue that starts them.
        start_walk: ?StartWalk = null,
        /// How many places of the queue `tickStarts` has looked at, for tests.
        start_steps: usize = 0,
        /// Sessions that need steps soon. A pass of the main loop takes up to
        /// `busy_walk_part` of them, because thousands may wait for a check. The scan
        /// finds those that are not here yet.
        busy: std.AutoArrayHashMapUnmanaged([40]u8, void) = .empty,
        /// The walk along `busy` goes on below this place in the next pass.
        busy_next: usize = 0,
        /// How many sessions `tickSessions` has looked at, for tests.
        busy_steps: usize = 0,
        /// How many sessions `stepSession` has stepped, for tests.
        step_steps: usize = 0,
        step_scan: SessionScan = .{ .period_ms = 0 },
        active_scan: SessionScan = .{ .period_ms = 5 * std.time.ms_per_s },
        share_limit_scan: SessionScan = .{ .period_ms = 30 * std.time.ms_per_s },

        /// Shared ban list for peer IP filtering. Owned by SessionManager,
        /// shared with EventLoop (read-only ban checks) and API handlers (mutations).
        ban_list: ?*BanList = null,
        smart_ban: ?*SmartBan = null,

        /// Shared tracker executor for daemon-side announces and scrapes.
        tracker_executor: ?*HttpExecutor = null,

        /// Shared UDP tracker executor for daemon-side UDP announces and scrapes (BEP 15).
        udp_tracker_executor: ?*UdpTrackerExecutor = null,
        remote_torrent_fetches: std.AutoHashMap(*TorrentUrlFetchContext, void),

        pub fn init(allocator: std.mem.Allocator) Self {
            return .{
                .allocator = allocator,
                .sessions = std.StringHashMap(*TorrentSession).init(allocator),
                .category_store = CategoryStore.init(allocator),
                .tag_store = TagStore.init(allocator),
                .queue_manager = QueueManager.init(allocator),
                .relocating_torrents = std.AutoHashMap([40]u8, void).init(allocator),
                .move_jobs = std.AutoHashMap(MoveJobId, *MoveJob).init(allocator),
                .torrent_move_jobs = std.AutoHashMap([40]u8, MoveJobId).init(allocator),
                .delete_jobs = .init(allocator),
                .moves_saved_first = .init(allocator),
                .unread_deletions = .init(allocator),
                .suspect_files = .{ .allocator = allocator },
                .restoring = .init(allocator),
                .removed = .init(allocator),
                .remote_torrent_fetches = std.AutoHashMap(*TorrentUrlFetchContext, void).init(allocator),
            };
        }

        /// Take over the torrents of the last run. This call only reads their
        /// list, so that the API can start; the torrents follow in
        /// `tickRestore`. Call it before the event loop runs.
        pub fn restoreTorrents(self: *Self) !void {
            const db_path = self.resume_db_path orelse return;
            const el = self.shared_event_loop orelse return error.SharedEventLoopNotConfigured;
            std.debug.assert(self.store_writer == null);

            var arena_state = std.heap.ArenaAllocator.init(self.allocator);
            defer arena_state.deinit();
            const arena = arena_state.allocator();

            var store = try TorrentStore.open(db_path);
            const hashes, const deletions, const suspects = blk: {
                errdefer store.close();
                break :blk .{ try store.list(arena), try store.pendingDeletions(arena), try store.suspects(arena) };
            };
            {
                errdefer store.close();
                for (hashes) |info_hash| {
                    try self.restoring.put(info_hash, {});
                    _ = try self.queue_manager.addTorrent(std.fmt.bytesToHex(info_hash, .lower));
                }
                for (deletions) |deletion| try self.unread_deletions.put(deletion.info_hash, {});
                self.store_writer = try .create(self.allocator, store, self.store_options);
            }
            self.suspect_files.boot_id = .read();
            try self.suspect_files.restore(suspects, self.store_writer.?);
            if (hashes.len + deletions.len == 0) return;
            if (hashes.len > 0) log.info("restoring torrents", .{ .torrents = hashes.len });
            self.restorer = try .create(self.allocator, .{
                .roots = self.roots,
                .db_path = db_path,
                .hashes = hashes,
                .deletions = deletions,
                .random = el.random.fork(),
                .masquerade_as = self.masquerade_as,
            });
        }

        /// Whether one of these torrents of the last run is not here yet. `selection`
        /// has hashes separated by `|`, or is `all`.
        pub fn isRestoring(self: *Self, selection: []const u8) bool {
            if (self.restorer == null) return false;
            self.mutex.lock();
            defer self.mutex.unlock();
            if (std.mem.eql(u8, selection, "all")) return self.restoring.count() > 0;
            var iter = std.mem.splitScalar(u8, selection, '|');
            while (iter.next()) |item| {
                var info_hash: [20]u8 = undefined;
                const bytes = std.fmt.hexToBytes(&info_hash, std.mem.trim(u8, item, " \t\r\n")) catch continue;
                if (bytes.len == info_hash.len and self.restoring.contains(info_hash)) return true;
            }
            return false;
        }

        /// Add the torrents that the restorer has ready. The main loop calls
        /// this on each pass.
        pub fn tickRestore(self: *Self) void {
            const restorer = self.restorer orelse return;
            self.mutex.lock();
            defer self.mutex.unlock();
            const begin_ns = Clock.realClock().nowNs();
            while (Clock.realClock().nowNs() -| begin_ns < restore_budget_ns) {
                const item = restorer.take() orelse {
                    if (!restorer.isFinished()) return;
                    restorer.destroy();
                    self.restorer = null;
                    self.resumeRestoredMovesLocked();
                    log.info("torrent restore complete", .{ .torrents = self.sessions.count() });
                    return;
                };
                self.adopt(item);
            }
        }

        fn adopt(self: *Self, item: Restorer.Item) void {
            switch (item) {
                .torrent => |restored| {
                    const session = restored.session;
                    const info_hash = session.info_hash;
                    defer _ = self.restoring.remove(info_hash);
                    defer self.allocator.free(restored.move_target);
                    self.adoptTorrent(restored) catch |err| self.showUnloadable(session, err) catch |put_err| {
                        log.warn("torrent was not restored, still in resume DB", .{ .info_hash = session.info_hash_hex, .reason = put_err });
                        self.has_unusable_torrents = true;
                        self.queue_manager.removeTorrent(session.info_hash_hex);
                        session.deinit();
                        self.allocator.destroy(session);
                    };
                },
                // The restorer has logged why.
                .unusable => |info_hash| {
                    self.has_unusable_torrents = true;
                    _ = self.restoring.remove(info_hash);
                    self.queue_manager.removeTorrent(std.fmt.bytesToHex(info_hash, .lower));
                },
                .deletion => |deletion| self.addDeletion(.{
                    .job = deletion.job,
                    .info_hash = deletion.info_hash,
                    .saved_first = null,
                    // The restorer has looked for the disk.
                    .files_expected = false,
                }) catch {
                    deletion.job.destroy();
                    _ = self.unread_deletions.remove(deletion.info_hash);
                },
                .deletion_postponed => |info_hash| _ = self.unread_deletions.remove(info_hash),
                .deletion_void => |deletion| {
                    _ = self.unread_deletions.remove(deletion.info_hash);
                    self.saveShared(.{ .deletion_done = deletion });
                },
            }
        }

        /// The torrent is fine, but this run of the daemon cannot use it.
        fn showUnloadable(self: *Self, session: *TorrentSession, reason: anyerror) !void {
            try self.sessions.put(&session.info_hash_hex, session);
            session.is_unloadable = true;
            session.stored = false;
            session.setError("varuna cannot load this torrent: {t}", .{reason});
            log.warn("torrent was not restored", .{ .info_hash = session.info_hash_hex, .reason = reason });
        }

        fn adoptTorrent(self: *Self, restored: Restorer.Restored) !void {
            const session = restored.session;
            try self.configureManagedSession(session);
            session.stored = !session.is_unloadable;
            session.from_last_run = true;
            if (restored.move_target.len > 0) {
                session.move_target = try self.allocator.dupe(u8, restored.move_target);
                session.move_split = true;
            }
            try self.dropRemovedLabels(session);
            session.force_start = restored.run_state == .forced;
            session.stopped_by_user = restored.run_state == .stopped;
            try self.sessions.put(&session.info_hash_hex, session);
            if (session.auto_tmm) self.queuePlacement(session);

            // The user must look at the error first.
            if (session.state == .@"error") return;
            const run = restored.run_state != .stopped;
            session.continues_last_run = run;
            // Wait until the other saved torrents' claims are known.
            if (restored.move_target.len == 0 and run) {
                session.state = .queued;
                self.starts_waiting = true;
            }
        }

        fn resumeRestoredMovesLocked(self: *Self) void {
            var sessions = self.sessions.valueIterator();
            while (sessions.next()) |entry| {
                const session = entry.*;
                if (!session.from_last_run or session.state == .@"error" or !session.move_split or !self.hasUnfinishedMove(session)) continue;
                self.repeatMoveLocked(session, !session.stopped_by_user) catch |err|
                    session.setError("the files cannot be moved to '{s}': {t}", .{ session.move_target, err });
            }
        }

        /// A category or tag may have been removed since the restorer read this
        /// torrent.
        fn dropRemovedLabels(self: *Self, session: *TorrentSession) !void {
            if (session.category) |category| {
                if (self.category_store.get(category) == null) {
                    if (session.auto_tmm) {
                        session.auto_tmm = false;
                        session.placement_frozen = true;
                    }
                    self.allocator.free(category);
                    session.category = null;
                    session.savePatch(.{ .category = "", .auto_tmm = false });
                }
            }
            var i: usize = session.tags.items.len;
            while (i > 0) {
                i -= 1;
                if (self.tag_store.contains(session.tags.items[i])) continue;
                self.allocator.free(session.tags.orderedRemove(i));
                session.savePatch(.{ .tags = session.tags.items });
            }
            session.rebuildTagsString();
        }

        /// Save something that is not about one torrent.
        pub fn saveShared(self: *Self, change: torrent_store.Change) void {
            const writer = self.store_writer orelse return;
            _ = writer.submit(change) catch |err| {
                log.err("change was not saved", .{ .change = change, .reason = err });
            };
        }

        pub fn noteRestoredPreferences(self: *Self, update: preferences.Update) void {
            self.preference_origins.saved = preferenceFields(update);
            self.applyManagementPreferences(update);
        }

        pub fn applyManagementPreferences(self: *Self, update: preferences.Update) void {
            inline for (.{ "auto_tmm_enabled", "torrent_changed_tmm_enabled", "save_path_changed_tmm_enabled", "category_changed_tmm_enabled" }) |field| {
                if (@field(update, field)) |value| @field(self, field) = value;
            }
        }

        fn preferenceFields(update: preferences.Update) preferences.Fields {
            const changed = update.fields();
            return if (update.changesTransport()) changed.unionWith(preferences.transport_fields) else changed;
        }

        /// Called on the event loop after the update took effect.
        pub fn savePreferences(self: *Self, update: preferences.Update) !?writer_mod.Ticket {
            return self.savePreferencePolicy(update, &.{});
        }

        pub fn savePreferencePolicy(self: *Self, update: preferences.Update, frozen: []const [20]u8) !?writer_mod.Ticket {
            try preferences.validateStorage(self.roots, update.save_path, update.temp_path);
            const changed = preferenceFields(update);
            if (changed.count() == 0) return null;
            self.preference_origins.note(changed, null);
            const writer = self.store_writer orelse return null;
            if (writer.isDiskFull()) return error.StoreDiskFull;

            var patch = update;
            if (patch.changesTransport()) {
                const loop = self.shared_event_loop orelse return error.SharedEventLoopNotConfigured;
                // Store the resulting bitfield. Saving aliases independently
                // could replay an older bitfield over a newer change.
                patch.transport_disposition = loop.transport_disposition.toBitfield();
                patch.enable_utp = null;
                patch.outgoing_tcp = null;
                patch.incoming_tcp = null;
                patch.outgoing_utp = null;
                patch.incoming_utp = null;
            }
            if (patch.max_ratio_act != null) patch.max_ratio_act = self.max_ratio_act;

            var arena = std.heap.ArenaAllocator.init(self.allocator);
            defer arena.deinit();
            var buffer: [preferences.field_count]preferences.Row = undefined;
            const rows = try preferences.encode(arena.allocator(), patch, &buffer);
            const bans = if (patch.banned_IPs != null) try self.snapshotBans(arena.allocator(), self.ban_list orelse return error.BanListUnavailable) else null;
            const ticket = try writer.submit(.{ .preferences = .{ .rows = rows, .bans = bans, .freeze = frozen } });
            self.preference_origins.note(changed, ticket);
            return ticket;
        }

        /// Effective origin for a future API. This and update methods run on
        /// the event loop, as do readers of the effective runtime values.
        pub fn preferenceOrigin(self: *Self, field: preferences.Field) preferences.Origin {
            const origins = &self.preference_origins;
            const latest = origins.latest.get(field);
            if (latest.changed) {
                const writer = self.store_writer orelse return .api_in_memory;
                const path = self.resume_db_path orelse return .api_in_memory;
                if (std.mem.eql(u8, std.mem.span(path), ":memory:")) return .api_in_memory;
                const ticket = latest.ticket orelse return .api_in_memory;
                return switch (writer.status(ticket)) {
                    .waiting => .api_save_pending,
                    .saved => .saved_api,
                    .rejected => .api_in_memory,
                };
            }
            if (origins.saved.contains(field)) return .saved_api;
            if (origins.toml.contains(field)) return .toml;
            return .builtin_default;
        }

        /// Whether the main loop should not sleep for long.
        pub fn isBusyStarting(self: *Self) bool {
            return self.restorer != null or self.starts_waiting or self.start_walk != null;
        }

        /// Open the resume DB and load persisted categories, tags and bans. Call
        /// after setting resume_db_path and before accepting API requests. An
        /// error must stop the start: a list that is not complete would be saved
        /// as if the user had removed the rest.
        pub fn loadCategoriesAndTags(self: *Self) !void {
            const db_path = self.resume_db_path orelse return;
            var arena_state = std.heap.ArenaAllocator.init(self.allocator);
            defer arena_state.deinit();
            const arena = arena_state.allocator();
            var db = try ResumeDb.open(db_path);
            defer db.close();

            for (try db.loadCategories(arena)) |saved| {
                self.category_store.create(saved.name, saved.options()) catch |err| switch (err) {
                    error.OutOfMemory => return err,
                    error.InvalidCategoryName, error.CategoryAlreadyExists => {},
                };
            }
            for (try db.loadGlobalTags(arena)) |tag| try self.tag_store.create(tag);
            try self.loadBanList(arena, &db);

            // Initialize smart ban (per-block peer attribution for hash failures)
            self.initSmartBan();
        }

        fn initSmartBan(self: *Self) void {
            const sb = self.allocator.create(SmartBan) catch return;
            sb.* = SmartBan.init(self.allocator);
            self.smart_ban = sb;
            if (self.shared_event_loop) |el| el.smart_ban = sb;
        }

        /// Enable or disable DHT at runtime. If no engine was created at startup,
        /// toggling remains a no-op.
        pub fn setDhtEnabled(self: *Self, enabled: bool) void {
            const el = self.shared_event_loop orelse return;
            const engine = el.dht_engine orelse return;
            engine.enabled = enabled;
        }

        /// Called outside IO completion dispatch. Socket setup can dispatch
        /// callbacks, so it runs without the session mutex held.
        pub fn setPeerNetwork(self: *Self, new_port: ?u16, new_device: ?[]const u8, transport: ?@import("../config.zig").TransportDisposition, dht: ?bool) !void {
            const el = self.shared_event_loop orelse return error.SharedEventLoopNotConfigured;
            const change = try el.rebindPeerNetwork(new_port, new_device, transport, dht);
            if (change == .unchanged) return;

            self.mutex.lock();
            self.port = el.port;
            var sessions = self.sessions.valueIterator();
            while (sessions.next()) |session| session.*.peerNetworkChanged(el.port, change == .interface);
            self.mutex.unlock();
            el.finishPeerNetworkChange(change);

            // Magnet sessions do not participate in the periodic announce scan.
            self.mutex.lock();
            defer self.mutex.unlock();
            sessions = self.sessions.valueIterator();
            while (sessions.next()) |session| {
                if (session.*.state == .metadata_fetching) session.*.scheduleReannounce() catch {};
            }
        }

        /// Probe existing ancestors before changing live preferences.
        pub fn validateStoragePreferences(self: *Self, update: preferences.Update) !void {
            try preferences.validateStorage(self.roots, update.save_path, update.temp_path);
            if (self.roots.entries.len == 0) return;
            for ([_]?[]const u8{ update.save_path, update.temp_path }) |value| {
                const path = value orelse continue;
                if (path.len == 0) continue;
                const io = self.validation_io orelse return error.OperationNotSupported;
                self.roots.checkDirectory(io, path) catch return error.PathOutsideAllowedRoots;
            }
        }

        /// Takes ownership of the prepared paths. This runs on the event loop,
        /// which also reads the defaults when it handles new torrent adds.
        pub fn applyStoragePreferences(self: *Self, save_path: ?[]u8, temp_path: ?[]u8, temp_path_enabled: ?bool) void {
            if (save_path) |path| {
                if (self.owned_default_save_path) |old| self.allocator.free(old);
                self.owned_default_save_path = path;
                self.default_save_path = path;
            }
            if (temp_path) |path| {
                if (self.owned_temp_path) |old| self.allocator.free(old);
                self.owned_temp_path = path;
                self.temp_path = path;
            }
            if (temp_path_enabled) |enabled| self.temp_path_enabled = enabled;
        }

        pub fn deinit(self: *Self) void {
            defer if (self.owned_default_save_path) |path| self.allocator.free(path);
            defer if (self.owned_temp_path) |path| self.allocator.free(path);
            if (self.restorer) |restorer| restorer.destroy();
            defer self.unsaved_dht_searches.deinit(self.allocator);
            // What these leave unfinished is in the resume DB, and the next run
            // continues it.
            self.cancelAndDrainMoveJobsForDeinit();
            self.cancelAndDrainDeleteJobsForDeinit();
            var move_aliases = self.move_alias_preflights.valueIterator();
            while (move_aliases.next()) |preflight| {
                if (self.shared_event_loop) |el| preflight.scan.cancelAndDrain(&el.io);
                preflight.scan.destroy(self.allocator);
            }
            self.move_alias_preflights.deinit(self.allocator);

            if (self.shared_event_loop) |el| el.magnet_peers = null;
            // Sessions first: they cancel their requests with the executors.
            var iter = self.sessions.iterator();
            while (iter.next()) |entry| {
                const session = entry.value_ptr.*;
                session.deinit();
                self.allocator.destroy(session);
            }
            self.sessions.deinit();
            self.busy.deinit(self.allocator);
            self.category_store.deinit();
            self.tag_store.deinit();
            self.queue_manager.deinit();
            self.relocating_torrents.deinit();
            self.moves_saved_first.deinit();
            self.unread_deletions.deinit();
            self.suspect_files.deinit();
            self.restoring.deinit();
            self.removed.deinit();
            if (self.store_writer) |writer| {
                writer.clearWaker();
                const lost = writer.destroy();
                if (lost > 0) log.warn("resume DB changes lost", .{ .changes = lost });
            }

            // Move jobs: cancel any still-running jobs and join their
            // worker threads before destroying them. Event-loop jobs are
            // drained above so their embedded completion/userdata is no
            // longer owned by the IO backend when destroy frees the job.
            var jobs_it = self.move_jobs.iterator();
            while (jobs_it.next()) |entry| {
                entry.value_ptr.*.requestCancel();
                if (entry.value_ptr.*.isEventLoopRunning() or
                    entry.value_ptr.*.hasPendingEventLoopIo())
                {
                    log.err("retained move job at shutdown due to outstanding I/O", .{ .job_id = entry.key_ptr.* });
                    continue;
                }
                entry.value_ptr.*.destroy();
            }
            self.move_jobs.deinit();
            self.torrent_move_jobs.deinit();
            var delete_jobs_it = self.delete_jobs.iterator();
            while (delete_jobs_it.next()) |entry| {
                if (entry.value_ptr.alias_preflight) |scan| scan.destroy(self.allocator);
                const job = entry.value_ptr.job;
                job.requestCancel();
                if (job.isEventLoopRunning() or job.hasPendingEventLoopIo()) {
                    log.err("retained delete job at shutdown due to outstanding I/O", .{ .job_id = entry.key_ptr.* });
                    continue;
                }
                job.destroy();
            }
            self.delete_jobs.deinit();
            if (self.ban_list) |bl| {
                bl.deinit();
                self.allocator.destroy(bl);
            }
            if (self.smart_ban) |sb| {
                // Null out event loop reference before destroying.
                if (self.shared_event_loop) |el| el.smart_ban = null;
                sb.deinit();
                self.allocator.destroy(sb);
            }
            // Ticking the shared backend for HTTP can run UDP callbacks.
            // End both sets of requests before waiting on either one.
            if (self.udp_tracker_executor) |executor| executor.stopRequests();
            if (self.tracker_executor) |executor| {
                if (self.shared_event_loop) |el| el.http_executor = null;
                executor.destroyAndDrain();
                self.tracker_executor = null;
            }
            if (self.udp_tracker_executor) |executor| {
                if (self.shared_event_loop) |el| el.udp_tracker_executor = null;
                executor.destroyAndDrain();
                self.udp_tracker_executor = null;
            }
            self.destroyRemoteTorrentFetchesForDeinit();
        }

        fn cancelAndDrainMoveJobsForDeinit(self: *Self) void {
            if (self.move_jobs.count() == 0) return;

            var cancel_it = self.move_jobs.iterator();
            while (cancel_it.next()) |entry| {
                entry.value_ptr.*.requestCancel();
            }

            const el = self.shared_event_loop orelse return;

            var rounds: u32 = 0;
            while (rounds < 1024) : (rounds += 1) {
                var any_running = false;
                var any_pending = false;

                var tick_it = self.move_jobs.iterator();
                while (tick_it.next()) |entry| {
                    const job = entry.value_ptr.*;
                    if (!job.isEventLoopRunning()) continue;
                    any_running = true;
                    job.tickOnEventLoop(&el.io);
                    any_pending = any_pending or job.hasPendingEventLoopIo();
                }

                if (!any_running) return;
                if (any_pending) {
                    el.io.tick(1) catch return;
                }
            }
        }

        fn cancelAndDrainDeleteJobsForDeinit(self: *Self) void {
            if (self.shared_event_loop) |el| {
                for (self.pending_alias_removals.items) |pending| pending.scan.cancelAndDrain(&el.io);
            }
            for (self.pending_alias_removals.items) |pending| pending.deinit(self.allocator);
            self.pending_alias_removals.deinit(self.allocator);
            if (self.delete_jobs.count() == 0) return;

            var cancel_it = self.delete_jobs.iterator();
            while (cancel_it.next()) |entry| {
                entry.value_ptr.job.requestCancel();
                if (entry.value_ptr.alias_preflight) |scan|
                    if (self.shared_event_loop) |el| scan.cancelAndDrain(&el.io);
            }

            const el = self.shared_event_loop orelse return;

            var rounds: u32 = 0;
            while (rounds < 1024) : (rounds += 1) {
                var any_running = false;
                var any_pending = false;

                var tick_it = self.delete_jobs.iterator();
                while (tick_it.next()) |entry| {
                    const job = entry.value_ptr.job;
                    if (!job.isEventLoopRunning()) continue;
                    any_running = true;
                    job.tickOnEventLoop(&el.io);
                    any_pending = any_pending or job.hasPendingEventLoopIo();
                }

                if (!any_running) return;
                if (any_pending) {
                    el.io.tick(1) catch return;
                }
            }
        }

        /// Add a torrent from raw .torrent bytes.
        pub fn addTorrent(
            self: *Self,
            torrent_bytes: []const u8,
            save_path: []const u8,
            options: AddOptions,
        ) !*TorrentSession {
            try preferences.validateStorage(self.roots, save_path, options.download_path);
            const session = try self.allocator.create(TorrentSession);
            errdefer self.allocator.destroy(session);

            const el = self.shared_event_loop orelse return error.SharedEventLoopNotConfigured;
            session.* = try TorrentSession.create(self.allocator, &el.random, torrent_bytes, save_path, self.masquerade_as);
            errdefer session.deinit();

            try self.configureManagedSession(session);
            return try self.registerSession(session, options);
        }

        /// Add a torrent from a magnet URI (BEP 9).
        /// Metadata will be fetched from peers before the download begins.
        pub fn addMagnet(
            self: *Self,
            magnet_uri: []const u8,
            save_path: []const u8,
            options: AddOptions,
        ) !*TorrentSession {
            try preferences.validateStorage(self.roots, save_path, options.download_path);
            const session = try self.allocator.create(TorrentSession);
            errdefer self.allocator.destroy(session);

            const el = self.shared_event_loop orelse return error.SharedEventLoopNotConfigured;
            session.* = try TorrentSession.createFromMagnet(self.allocator, &el.random, magnet_uri, save_path, self.masquerade_as);
            errdefer session.deinit();

            try self.configureManagedSession(session);
            return try self.registerSession(session, options);
        }

        /// The DHT found peers for a hash that the event loop does not know.
        fn foundMagnetPeers(context: *anyopaque, info_hash: [20]u8, peers: []const net.Address) void {
            const self: *Self = @ptrCast(@alignCast(context));
            self.mutex.lock();
            defer self.mutex.unlock();
            const session = self.sessions.get(&std.fmt.bytesToHex(info_hash, .lower)) orelse return;
            if (session.state == .metadata_fetching) _ = session.addMagnetPeers(peers);
        }

        /// Add an entry of the `urls` field of qBittorrent. A magnet link is
        /// registered at once. The .torrent file of an HTTP(S) URL is fetched
        /// first, and its torrent is added when it has arrived. Returns whether
        /// the entry was accepted; a torrent that exists already is not.
        pub fn addTorrentUrl(self: *Self, item: TorrentAddUrl, save_path: []const u8, options: AddOptions) !TorrentAddOutcome {
            try preferences.validateStorage(self.roots, save_path, options.download_path);
            switch (item.kind) {
                .magnet => {
                    const session = self.addMagnet(item.value, save_path, options) catch |err| switch (err) {
                        error.OutOfMemory => return err,
                        error.TorrentAlreadyExists => return .{ .outcome = .duplicate },
                        else => {
                            log.info("magnet link not added", .{ .reason = err });
                            return .{ .outcome = .duplicate };
                        },
                    };
                    return .{ .outcome = .added, .info_hash_hex = session.info_hash_hex };
                },
                .remote_torrent => {
                    try self.queueTorrentUrlFetch(item.value, save_path, options);
                    return .{ .outcome = .pending };
                },
            }
        }

        /// The entries of the `urls` field, which has one in each line.
        pub fn collectTorrentAddUrls(allocator: std.mem.Allocator, urls_text: []const u8) ![]TorrentAddUrl {
            var items = std.ArrayList(TorrentAddUrl).empty;
            errdefer {
                for (items.items) |item| allocator.free(item.value);
                items.deinit(allocator);
            }

            var iter = std.mem.splitScalar(u8, urls_text, '\n');
            while (iter.next()) |raw| {
                const value = std.mem.trim(u8, raw, " \t\r\n");
                if (value.len == 0) continue;

                const kind = classifyTorrentAddUrl(value) orelse return error.UnsupportedTorrentUrl;
                const owned = try allocator.dupe(u8, value);
                errdefer allocator.free(owned);
                try items.append(allocator, .{ .kind = kind, .value = owned });
            }

            return items.toOwnedSlice(allocator);
        }

        fn classifyTorrentAddUrl(value: []const u8) ?TorrentAddUrlKind {
            if (std.ascii.startsWithIgnoreCase(value, "magnet:")) return .magnet;
            if (std.ascii.startsWithIgnoreCase(value, "http://")) return .remote_torrent;
            if (std.ascii.startsWithIgnoreCase(value, "https://")) return .remote_torrent;
            return null;
        }

        fn queueTorrentUrlFetch(self: *Self, url: []const u8, save_path: []const u8, options: AddOptions) !void {
            const ctx = try self.createTorrentUrlFetchContext(url, save_path, options);
            errdefer self.retireTorrentUrlFetchContext(ctx);
            try self.fetchTorrentUrl(ctx);
        }

        fn fetchTorrentUrl(self: *Self, ctx: *TorrentUrlFetchContext) !void {
            const executor = try self.ensureTrackerExecutor();
            const job = try Self.buildTorrentUrlFetchJob(ctx);
            if (self.shared_event_loop.?.source.trouble != null) return waitForSource(ctx);
            _ = try executor.submit(job);
        }

        fn waitForSource(ctx: *TorrentUrlFetchContext) void {
            ctx.waiting = true;
            log.warn("torrent URL waiting for network binding", .{ .host = ctx.host(), .source = ctx.manager.shared_event_loop.?.source });
        }

        /// Go on with the torrent files that wait for the VPN, one in each pass.
        pub fn tickTorrentUrlFetches(self: *Self) void {
            // Only this thread changes the map.
            if (self.remote_torrent_fetches.count() == 0) return;
            const works = self.shared_event_loop.?.source.trouble == null;
            const now_ms = self.nowMs();
            var iter = self.remote_torrent_fetches.keyIterator();
            const ctx = while (iter.next()) |key| {
                if (key.*.waiting and (works or now_ms - key.*.added_ms > url_wait_max_ms)) break key.*;
            } else return;
            if (!works) {
                log.warn("torrent URL abandoned after a day without network binding", .{ .host = ctx.host(), .source = self.shared_event_loop.?.source });
                return self.retireTorrentUrlFetchContext(ctx);
            }
            ctx.waiting = false;
            self.fetchTorrentUrl(ctx) catch |err| {
                log.warn("torrent URL fetch failed", .{ .host = ctx.host(), .reason = err });
                self.retireTorrentUrlFetchContext(ctx);
            };
        }

        fn createTorrentUrlFetchContext(
            self: *Self,
            url: []const u8,
            save_path: []const u8,
            options: AddOptions,
        ) !*TorrentUrlFetchContext {
            const ctx = try self.allocator.create(TorrentUrlFetchContext);
            errdefer self.allocator.destroy(ctx);

            const owned_url = try self.allocator.dupe(u8, url);
            errdefer self.allocator.free(owned_url);
            const owned_save_path = try self.allocator.dupe(u8, save_path);
            errdefer self.allocator.free(owned_save_path);
            const owned_options = try options.clone(self.allocator);
            errdefer owned_options.free(self.allocator);

            ctx.* = .{
                .manager = self,
                .url = owned_url,
                .save_path = owned_save_path,
                .options = owned_options,
                .added_ms = self.nowMs(),
            };

            self.mutex.lock();
            defer self.mutex.unlock();
            try self.remote_torrent_fetches.put(ctx, {});

            return ctx;
        }

        fn buildTorrentUrlFetchJob(ctx: *TorrentUrlFetchContext) !HttpExecutor.Job {
            var job = try HttpExecutor.Job.init(ctx, torrentUrlFetchComplete, try Url.parse(ctx.url));
            job.extra_headers[0] = try HttpExecutor.ExtraHeader.set(
                "Accept: application/x-bittorrent, application/octet-stream;q=0.9, */*;q=0.1",
            );
            if (ctx.options.cookie.len > 0) try job.setCookie(ctx.options.cookie);
            return job;
        }

        fn torrentUrlFetchComplete(context: *anyopaque, result: HttpExecutor.RequestResult) void {
            const ctx: *TorrentUrlFetchContext = @ptrCast(@alignCast(context));
            ctx.manager.handleTorrentUrlFetchComplete(ctx, result);
        }

        fn handleTorrentUrlFetchComplete(self: *Self, ctx: *TorrentUrlFetchContext, result: HttpExecutor.RequestResult) void {
            if (result.err) |err| {
                if (err == error.NetworkInterfaceChanged) {
                    ctx.waiting = true;
                    return;
                }
                if (self.shared_event_loop.?.source.trouble != null) return waitForSource(ctx);
                log.warn("torrent URL fetch failed", .{ .host = ctx.host(), .reason = err });
                self.retireTorrentUrlFetchContext(ctx);
                return;
            }

            if (result.status < 200 or result.status >= 300) {
                log.warn("torrent URL fetch returned HTTP error", .{ .status = result.status, .host = ctx.host() });
                self.retireTorrentUrlFetchContext(ctx);
                return;
            }

            const body = result.body orelse {
                log.warn("torrent URL fetch returned no body", .{ .host = ctx.host() });
                self.retireTorrentUrlFetchContext(ctx);
                return;
            };
            if (body.len == 0) {
                log.warn("torrent URL fetch returned an empty body", .{ .host = ctx.host() });
                self.retireTorrentUrlFetchContext(ctx);
                return;
            }

            _ = self.addTorrent(body, ctx.save_path, ctx.options) catch |err| {
                log.warn("failed to add fetched torrent", .{ .host = ctx.host(), .reason = err });
                self.retireTorrentUrlFetchContext(ctx);
                return;
            };
            self.retireTorrentUrlFetchContext(ctx);
        }

        fn retireTorrentUrlFetchContext(self: *Self, ctx: *TorrentUrlFetchContext) void {
            self.mutex.lock();
            _ = self.remote_torrent_fetches.remove(ctx);
            self.mutex.unlock();
            self.freeTorrentUrlFetchContext(ctx);
        }

        fn destroyRemoteTorrentFetchesForDeinit(self: *Self) void {
            var iter = self.remote_torrent_fetches.keyIterator();
            while (iter.next()) |key| {
                self.freeTorrentUrlFetchContext(key.*);
            }
            self.remote_torrent_fetches.deinit();
        }

        fn freeTorrentUrlFetchContext(self: *Self, ctx: *TorrentUrlFetchContext) void {
            self.allocator.free(ctx.url);
            self.allocator.free(ctx.save_path);
            ctx.options.free(self.allocator);
            self.allocator.destroy(ctx);
        }

        fn configureManagedSession(self: *Self, session: *TorrentSession) !void {
            session.roots = self.roots;
            session.port = self.port;
            session.max_peers = self.max_peers;
            session.hasher_threads = self.hasher_threads;
            session.store_writer = self.store_writer;
            session.suspect_files = &self.suspect_files;
            const el = self.shared_event_loop orelse return error.SharedEventLoopNotConfigured;
            session.shared_event_loop = el;
            // Not in `init`, which returns the manager by value.
            el.magnet_peers = .{ .context = self, .found = foundMagnetPeers };
            session.old_files = .{ .context = self, .in_way = areOldFilesInWay, .check_stage = checkStageOwnership };
            session.tracker_executor = try self.ensureTrackerExecutor();
            session.udp_tracker_executor = try self.ensureUdpTrackerExecutor();
            session.disable_trackers = self.disable_trackers;
            session.configureAnnounceIntervals(self.default_announce_interval, self.min_announce_interval);
        }

        /// Take over the session, apply the options, save it, and start it unless
        /// it was added stopped. On error the caller still owns the session.
        fn registerSession(self: *Self, session: *TorrentSession, options: AddOptions) !*TorrentSession {
            const hash = &session.info_hash_hex;
            {
                self.mutex.lock();
                defer self.mutex.unlock();

                if (self.sessions.contains(hash)) return error.TorrentAlreadyExists;
                if (self.restoring.contains(session.info_hash)) return error.TorrentAlreadyExists;
                if (self.hasOtherName(session)) return error.TorrentAlreadyExists;
                if (options.auto_tmm) {
                    // A URL fetch may have outlived the original settings.
                    var memory = std.heap.ArenaAllocator.init(self.allocator);
                    defer memory.deinit();
                    const category = std.mem.trim(u8, options.category, " \t\r\n");
                    const desired = try self.placementPolicy().resolve(memory.allocator(), category);
                    try desired.validate(self.roots);
                    try self.replacePlacement(session, desired.save_path, desired.download_path, "");
                    if (category.len != 0) {
                        if (self.category_store.get(category) == null) try self.changeCategoryLocked(category, .{}, .create);
                        session.category = try self.allocator.dupe(u8, category);
                    }
                    session.auto_tmm = true;
                } else if (options.download_path.len > 0) {
                    if (!preferences.validPath(options.download_path)) return error.InvalidDownloadPath;
                    if (!preferences.validPath(session.save_path)) return error.InvalidSavePath;
                    session.download_path = try fs.path.resolve(self.allocator, &.{options.download_path});
                    const normalized_save_path = try fs.path.resolve(self.allocator, &.{session.save_path});
                    self.allocator.free(session.save_path);
                    session.save_path = normalized_save_path;
                }
                try session.loadMetainfo();
                if (self.removed.contains(session.info_hash))
                    session.resume_loaded = true
                else
                    session.resume_db_path = self.resume_db_path;
                session.state = .paused;
                session.stopped_by_user = options.stopped;
                session.stop_condition = if (options.stopped) .none else options.stop_condition;
                session.sequential_download = options.sequential_download;
                session.first_last_piece_prio = options.first_last_piece_prio;
                if (options.skip_checking) try session.skipCheck();
                try self.sessions.put(hash, session);
                errdefer _ = self.sessions.remove(hash);
                _ = try self.queue_manager.addTorrent(session.info_hash_hex);
                if (options.top_of_queue) self.queue_manager.moveToTop(session.info_hash_hex);
            }

            self.applyAddOptions(hash, options) catch |err| {
                log.warn("torrent added without some options", .{ .info_hash = hash, .reason = err });
            };

            self.mutex.lock();
            defer self.mutex.unlock();
            const stop_immediately = session.stop_condition == .metadata_received and session.torrent_bytes.len > 0;
            if (stop_immediately) {
                session.stop_condition = .none;
                session.stopped_by_user = true;
                session.state = .paused;
            }
            self.saveNewTorrentLocked(session, options, stop_immediately) catch |err| {
                self.queue_manager.removeTorrent(session.info_hash_hex);
                _ = self.sessions.remove(hash);
                return err;
            };
            if (!options.stopped and !stop_immediately) self.startSessionLocked(session, options.forced);
            return session;
        }

        /// Whether this hybrid torrent is here already, named by its other hash.
        fn hasOtherName(self: *Self, session: *const TorrentSession) bool {
            if (session.otherSwarmHash()) |hash|
                return self.sessions.contains(&std.fmt.bytesToHex(hash, .lower)) or self.restoring.contains(hash);
            // A link with only a v2 hash. It is rare enough to look at them all.
            if (!session.is_magnet or session.info_hash_v2 == null) return false;
            var it = self.sessions.valueIterator();
            while (it.next()) |known| {
                const hash = known.*.otherSwarmHash() orelse continue;
                if (std.mem.eql(u8, &hash, &session.info_hash)) return true;
            }
            return false;
        }

        fn saveNewTorrentLocked(self: *Self, session: *TorrentSession, options: AddOptions, stopped_now: bool) !void {
            const writer = self.store_writer orelse return;
            var arena = std.heap.ArenaAllocator.init(self.allocator);
            defer arena.deinit();
            const run_state: torrent_store.RunState = if (options.stopped or stopped_now)
                .stopped
            else if (options.forced)
                .forced
            else
                .running;
            _ = try writer.submit(.{ .add = .{
                .torrent = try session.toStored(arena.allocator(), run_state),
                .top_of_queue = options.top_of_queue,
            } });
            session.stored = true;
        }

        /// The torrent is saved after this, with all options at once.
        fn applyAddOptions(self: *Self, hash: []const u8, options: AddOptions) !void {
            if (!options.auto_tmm) try self.applyTorrentAddCategory(hash, options.category);
            if (options.tags.len > 0) try self.addTorrentTags(hash, options.tags);
            if (options.name.len > 0) try self.renameTorrent(hash, options.name);
            if (options.dl_limit > 0) try self.setTorrentDlLimit(hash, options.dl_limit);
            if (options.ul_limit > 0) try self.setTorrentUlLimit(hash, options.ul_limit);
            if (options.ratio_limit != -2 or options.seeding_time_limit != -2 or
                options.inactive_seeding_time_limit != -2 or options.share_limit_action != .default)
            {
                try self.setShareLimits(
                    hash,
                    options.ratio_limit,
                    options.seeding_time_limit,
                    options.inactive_seeding_time_limit,
                    options.share_limit_action,
                );
            }
        }

        /// Start a session, or queue it. A forced start ignores the queue. A
        /// torrent whose files are moving starts when the move ends.
        /// Make sure the next pass steps this session, without waiting for the
        /// periodic scan of a large collection. The caller holds `self.mutex`.
        fn noteBusy(self: *Self, session: *const TorrentSession) void {
            // Without memory for this, the scan finds it.
            self.busy.put(self.allocator, session.info_hash_hex, {}) catch {};
        }

        fn startSessionLocked(self: *Self, session: *TorrentSession, forced: bool) void {
            session.force_start = forced;
            self.noteBusy(session);
            if (self.torrent_move_jobs.contains(session.info_hash_hex)) {
                session.resume_after_move = true;
                return;
            }
            if (session.placement_queued and session.auto_tmm and !session.files_created and session.state != .checking) {
                session.state = .queued;
                self.starts_waiting = true;
                return;
            }
            switch (session.state) {
                .queued, .paused, .stopped => {
                    session.state = .queued;
                    if (forced or self.queue_manager.shouldBeActive(session.info_hash_hex, &self.sessions)) {
                        if (self.countStarts() >= starts_max) {
                            self.starts_waiting = true;
                            return;
                        }
                        session.state = .paused; // so unpause sees .paused
                        session.unpause();
                    }
                },
                else => session.unpause(),
            }
        }

        fn countStarts(self: *Self) u32 {
            const el = self.shared_event_loop orelse return 0;
            return if (el.start_workers) |workers| workers.open_jobs else 0;
        }

        const StartWalk = struct {
            position: usize = 0,
            /// `QueueManager.reorders` at its begin.
            reorders: u32,
        };

        /// Start torrents that waited for a start worker, first in the queue
        /// first. The main loop calls this on each pass. With many torrents a
        /// walk along the queue takes several passes.
        pub fn tickStarts(self: *Self) void {
            self.mutex.lock();
            defer self.mutex.unlock();
            const queue = &self.queue_manager;
            if (self.start_walk == null) {
                if (!self.starts_waiting) return;
                self.starts_waiting = false;
                self.start_walk = .{ .reorders = queue.reorders };
            }
            const walk = &self.start_walk.?;
            const end = @min(queue.queue.items.len, walk.position + start_walk_part);
            while (walk.position < end) : (walk.position += 1) {
                self.start_steps += 1;
                const session = self.sessions.get(&queue.queue.items[walk.position]) orelse continue;
                if (session.state != .queued) continue;
                if (queue.config.enabled and !session.force_start) continue;
                if (self.countStarts() >= starts_max) return;
                self.startSessionLocked(session, session.force_start);
            }
            if (walk.position < queue.queue.items.len) return;
            // One that came nearer to the front may have been missed.
            if (walk.reorders != queue.reorders) self.starts_waiting = true;
            self.start_walk = null;
            if (queue.config.enabled) self.runQueueEnforcementLocked();
        }

        /// Remove a torrent by info hash hex string.
        pub fn removeTorrent(self: *Self, hash: []const u8) !void {
            return self.removeTorrentEx(hash, false);
        }

        /// Remove a torrent with optional data-file deletion. When
        /// `delete_files` is true, deletion is queued as a manifest-scoped
        /// event-loop job; this method performs session bookkeeping and
        /// returns without running filesystem syscalls inline.
        pub fn removeTorrentEx(self: *Self, hash: []const u8, delete_files: bool) !void {
            if (hash.len != 40) return error.TorrentNotFound;
            if (delete_files and try self.queueAliasRemoval(&.{hash[0..40].*}, .{ .delete_files = true })) return;
            try self.removeOneNow(hash, delete_files, null);
        }

        fn removeOneNow(self: *Self, hash: []const u8, delete_files: bool, aliases: ?*const file_owners.AliasScan) !void {
            const removal = blk: {
                self.mutex.lock();
                defer self.mutex.unlock();
                if (aliases != null) try self.beginDeleteOwnershipWalkLocked(aliases);
                defer if (aliases != null) self.endDeleteOwnershipWalkLocked();
                const removal = try self.detachForRemovalLocked(hash[0..40], delete_files);
                self.queue_manager.removeTorrent(removal.session.info_hash_hex);
                break :blk removal;
            };
            self.finishRemovals(&.{removal});
        }

        const Removal = struct {
            session: *TorrentSession,
            delete_job: ?DeleteJobId,
        };

        pub const RemovalOptions = struct {
            delete_files: bool,
            ignore_unloadable: bool = false,
        };

        const PendingAliasRemoval = struct {
            hashes: [][40]u8,
            options: RemovalOptions,
            scan: *file_owners.AliasScan,

            fn deinit(self: PendingAliasRemoval, allocator: std.mem.Allocator) void {
                allocator.free(self.hashes);
                self.scan.destroy(allocator);
            }
        };

        /// Remove a selection in request order, compacting the queue once.
        /// As with the API's other bulk actions, a failed operation leaves the
        /// torrent in place and does not prevent removing the others.
        pub fn removeTorrents(self: *Self, hashes: []const [40]u8, options: RemovalOptions) !void {
            if (options.delete_files and try self.queueAliasRemoval(hashes, options)) return;
            try self.removeTorrentsNow(hashes, options, null);
        }

        fn removeTorrentsNow(self: *Self, hashes: []const [40]u8, options: RemovalOptions, aliases: ?*const file_owners.AliasScan) !void {
            if (hashes.len == 0) return;
            if (hashes.len == 1) return self.removeOneNow(&hashes[0], options.delete_files, aliases) catch |err| {
                if (err == error.TorrentNotFound or (options.ignore_unloadable and err == error.TorrentUnloadable)) return;
                return err;
            };

            const removed = try self.allocator.alloc(Removal, hashes.len);
            defer self.allocator.free(removed);
            var removed_count: usize = 0;
            var first_failure: ?anyerror = null;
            {
                self.mutex.lock();
                defer self.mutex.unlock();
                if (options.delete_files) try self.beginDeleteOwnershipWalkLocked(aliases);
                defer if (options.delete_files) self.endDeleteOwnershipWalkLocked();
                try self.queue_manager.beginRemovals();
                for (hashes) |*hash| {
                    const removal = self.detachForRemovalLocked(hash, options.delete_files) catch |err| {
                        if (err == error.TorrentNotFound or (options.ignore_unloadable and err == error.TorrentUnloadable)) continue;
                        if (first_failure == null) first_failure = err;
                        continue;
                    };
                    removed[removed_count] = removal;
                    removed_count += 1;
                    self.queue_manager.markForRemoval(removal.session.info_hash_hex);
                }
                if (removed_count > 0) self.queue_manager.finishRemovals();
            }
            if (removed_count > 0) self.finishRemovals(removed[0..removed_count]);
            if (first_failure) |err| return err;
        }

        fn scanRemovalLocked(self: *Self, hashes: []const [40]u8) !?*file_owners.AliasScan {
            if (self.sessions.count() < 2 or hashes.len == 0) return null;
            var arena: std.heap.ArenaAllocator = .init(self.allocator);
            defer arena.deinit();
            var candidates: file_owners.Candidates = .{ .allocator = arena.allocator() };
            for (hashes) |*hash| {
                const session = self.sessions.get(hash) orelse continue;
                if (self.torrent_move_jobs.contains(hash.*) or self.relocating_torrents.contains(hash.*)) continue;
                const loaded = &(session.session orelse continue);
                for (loaded.manifest.files) |file|
                    try candidates.add(session.save_path, file.relative_path);
                if (loaded.metainfo.hasPadding() and session.torrent_bytes.len > 0) {
                    for (try manifest_mod.paddingFiles(arena.allocator(), session.torrent_bytes)) |file|
                        try candidates.add(session.save_path, file.relative_path);
                }
            }
            if (candidates.files.items.len == 0) return null;
            var known = try self.collectFileClaimsLocked(&.{}, true);
            defer known.deinit();
            return candidates.scanWithin(self.allocator, &known, self.roots);
        }

        fn queueAliasRemoval(self: *Self, hashes: []const [40]u8, options: RemovalOptions) !bool {
            self.mutex.lock();
            defer self.mutex.unlock();
            if (self.pending_alias_removals.items.len > 0) return error.TorrentBusy;
            const scan = try self.scanRemovalLocked(hashes) orelse return false;
            errdefer scan.destroy(self.allocator);
            const owned = try self.allocator.dupe([40]u8, hashes);
            errdefer self.allocator.free(owned);
            try self.pending_alias_removals.append(self.allocator, .{ .hashes = owned, .options = options, .scan = scan });
            return true;
        }

        /// Only checked, still-current observations may narrow an unlink
        /// plan. Write the final plan to SQLite before beginning the job.
        fn tickAliasRemovals(self: *Self) void {
            const ready = blk: {
                self.mutex.lock();
                defer self.mutex.unlock();
                if (self.pending_alias_removals.items.len == 0) return;
                const pending = &self.pending_alias_removals.items[0];
                const el = self.shared_event_loop orelse return;
                pending.scan.tick(&el.io);
                if (!pending.scan.done()) return;
                if (pending.scan.failure == null) check: {
                    const next_scan = self.scanRemovalLocked(pending.hashes) catch |err| {
                        pending.scan.failure = err;
                        break :check;
                    } orelse break :check;
                    if (!pending.scan.covers(next_scan)) {
                        pending.scan.destroy(self.allocator);
                        pending.scan = next_scan;
                        return;
                    }
                    next_scan.destroy(self.allocator);
                }
                break :blk self.pending_alias_removals.orderedRemove(0);
            };
            defer ready.deinit(self.allocator);
            if (ready.scan.failure) |err| {
                log.warn("kept torrent files and entries because directory ownership could not be checked", .{ .reason = err });
                return;
            }
            self.removeTorrentsNow(ready.hashes, ready.options, ready.scan) catch |err|
                log.warn("torrent removal did not finish after checking directory ownership", .{ .reason = err });
        }

        fn detachForRemovalLocked(self: *Self, hash: *const [40]u8, delete_files: bool) !Removal {
            if (self.pending_alias_removals.items.len > 0) return error.TorrentBusy;
            if (self.relocating_torrents.contains(hash.*) or self.torrent_move_jobs.contains(hash.*)) return error.TorrentBusy;
            const session = self.sessions.get(hash) orelse return error.TorrentNotFound;
            const job_id = try self.saveRemovalLocked(session, delete_files);
            if (job_id) |id| self.delete_jobs.getPtr(id).?.ready_for_unlink = false;
            _ = self.sessions.remove(hash);
            self.dequeuePlacement(session);
            self.noteRemovedOwnerLocked(session);
            return .{ .session = session, .delete_job = job_id };
        }

        fn finishRemovals(self: *Self, removed: []const Removal) void {
            for (removed) |entry| {
                entry.session.leaveTrackers();
                entry.session.deinit();
                self.allocator.destroy(entry.session);
            }
            self.mutex.lock();
            defer self.mutex.unlock();
            for (removed) |entry| if (entry.delete_job) |id| {
                self.delete_jobs.getPtr(id).?.ready_for_unlink = true;
                self.startDeletionLocked(id);
            };
            self.runQueueEnforcementLocked();
        }

        /// The point of no return of a removal. Returns the job that deletes the
        /// files, if there are any; it starts when the removal is on the disk, so
        /// that no torrent without its files comes back after a crash. A full disk
        /// cannot take the removal before files are gone, so then it does not wait.
        /// If the daemon dies in that moment, the torrent comes back and says that
        /// its files are missing.
        fn saveRemovalLocked(self: *Self, session: *TorrentSession, delete_files: bool) !?DeleteJobId {
            const job_id = if (delete_files) try self.prepareDeleteFilesJobLocked(session) else null;
            errdefer if (job_id) |id| self.dropDeletionLocked(id);
            const keeps_files = if (job_id) |id| !self.delete_jobs.get(id).?.job.all_regular_files else true;
            // Save before the removal. The daemon may die between the two.
            if (keeps_files and session.hasSuspectPages()) session.noteSuspectFiles();
            const removed_entry = try self.removed.getOrPut(session.info_hash);
            errdefer if (!removed_entry.found_existing) {
                _ = self.removed.remove(session.info_hash);
            };
            const writer = self.store_writer orelse return job_id;
            var exclusive_paths: std.ArrayList(u8) = .empty;
            defer exclusive_paths.deinit(self.allocator);
            if (job_id) |id| {
                const job = self.delete_jobs.get(id).?.job;
                try self.writeDeletionSelection(job, &exclusive_paths);
            }
            const ticket = try writer.submit(.{ .remove = .{
                .info_hash = session.info_hash,
                .delete_files = job_id != null,
                .exclusive_paths = if (job_id != null) exclusive_paths.items else null,
            } });
            if (job_id) |id| self.delete_jobs.getPtr(id).?.saved_first = ticket;
            return job_id;
        }

        fn writeDeletionSelection(self: *Self, job: *const DeleteJob, paths: *std.ArrayList(u8)) !void {
            for (job.files) |file| {
                if (!file.is_ours) continue;
                try paths.appendSlice(self.allocator, file.relative_path);
                try paths.append(self.allocator, 0);
            }
            for (job.padding) |file| {
                if (!file.authorized) continue;
                try paths.appendSlice(self.allocator, file.relative_path);
                try paths.append(self.allocator, 0);
            }
        }

        fn prepareDeleteFilesJobLocked(self: *Self, session: *TorrentSession) !?DeleteJobId {
            try self.roots.validate(session.save_path);
            _ = self.shared_event_loop orelse return error.SharedEventLoopNotConfigured;
            if (session.torrent_bytes.len == 0 and session.session == null) {
                if (session.is_unloadable and !session.is_magnet) log.warn("torrent removed, kept files with unknown ownership", .{
                    .info_hash = session.info_hash_hex,
                    .name = session.name,
                    .path = session.save_path,
                });
                return null;
            }

            var fallback_session: ?session_mod.Session = null;
            defer if (fallback_session) |fallback| fallback.deinit(self.allocator);

            const loaded = if (session.session) |*loaded_session| loaded_session else blk: {
                fallback_session = try session_mod.Session.loadForSeeding(self.allocator, session.torrent_bytes, session.save_path);
                break :blk &fallback_session.?;
            };
            const manifest_files_src = loaded.manifest.files;
            if (manifest_files_src.len == 0) return null;

            var local_claims: ?file_owners.Claims = null;
            defer if (local_claims) |*claims| claims.deinit();
            const owners = if (self.delete_ownership_walk) |*claims| claims else blk: {
                var buffer: [4 * fs.max_path_bytes]u8 = undefined;
                var scratch: std.heap.FixedBufferAllocator = .init(&buffer);
                const top = try topOf(scratch.allocator(), session.save_path, manifest_files_src[0].relative_path);
                local_claims = try self.collectFileClaimsLocked(&.{top}, true);
                break :blk &local_claims.?;
            };
            const owner: file_owners.Owner = .of(session);
            const manifest_files = try self.allocator.alloc(DeleteJob.File, manifest_files_src.len);
            defer self.allocator.free(manifest_files);
            var file_count: usize = 0;
            for (manifest_files_src) |file| {
                if (try owners.mayBelongToAnother(owner, session.save_path, file.relative_path)) continue;
                manifest_files[file_count] = .{ .relative_path = file.relative_path };
                file_count += 1;
            }
            if (file_count != manifest_files_src.len)
                log.warn("kept files potentially shared with another torrent", .{
                    .info_hash = session.info_hash_hex,
                    .name = session.name,
                    .files = manifest_files_src.len - file_count,
                    .path = session.save_path,
                });
            if (file_count == 0) return null;

            const id = self.next_delete_job_id;
            self.next_delete_job_id += 1;

            const job = try DeleteJob.createForFiles(self.allocator, id, session.save_path, manifest_files[0..file_count]);
            job.path_op.roots = self.roots;
            errdefer job.destroy();
            job.all_regular_files = file_count == manifest_files_src.len;
            if (loaded.metainfo.hasPadding() and session.torrent_bytes.len > 0) {
                var arena: std.heap.ArenaAllocator = .init(self.allocator);
                defer arena.deinit();
                const padding = try manifest_mod.paddingFiles(arena.allocator(), session.torrent_bytes);
                var allowed: std.ArrayList(manifest_mod.PaddingFile) = .empty;
                for (padding) |file| {
                    if (!try owners.mayBelongToAnother(owner, session.save_path, file.relative_path)) try allowed.append(arena.allocator(), file);
                }
                try job.addPadding(allowed.items);
            }
            try self.delete_jobs.put(id, .{
                .job = job,
                .info_hash = session.info_hash,
                .saved_first = null,
                .files_expected = session.files_created,
            });
            return id;
        }

        fn beginDeleteOwnershipWalkLocked(self: *Self, aliases: ?*const file_owners.AliasScan) !void {
            std.debug.assert(self.delete_ownership_walk == null);
            self.delete_ownership_walk = try self.collectCanonicalClaimsLocked(&.{}, true, aliases);
        }

        fn endDeleteOwnershipWalkLocked(self: *Self) void {
            self.delete_ownership_walk.?.deinit();
            self.delete_ownership_walk = null;
        }

        pub fn ownershipRoots(session: *const TorrentSession) [4][]const u8 {
            return .{
                session.save_path,
                session.move_target,
                if (std.mem.eql(u8, session.final_path, session.move_target)) "" else session.final_path,
                if (session.state == .checking and !session.files_created and session.final_path.len == 0 and
                    !std.mem.eql(u8, session.download_path, session.save_path)) session.download_path else "",
            };
        }

        /// A single-file operation only indexes torrents under the relevant
        /// top-level paths. A batch builds one index and removes claims as it goes.
        fn collectFileClaimsLocked(self: *Self, scoped_tops: []const []const u8, include_pending_downloads: bool) !file_owners.Claims {
            return self.collectCanonicalClaimsLocked(scoped_tops, include_pending_downloads, null);
        }

        fn collectCanonicalClaimsLocked(self: *Self, scoped_tops: []const []const u8, include_pending_downloads: bool, aliases: ?*const file_owners.AliasScan) !file_owners.Claims {
            if (self.restoring.count() > 0) return error.TorrentOwnershipUnknown;
            var claims = file_owners.Claims.init(self.allocator);
            errdefer claims.deinit();
            claims.aliases = aliases;
            if (self.has_unusable_torrents) try claims.addUnknown(.unusable_torrents, "");
            var buffer: [4 * fs.max_path_bytes]u8 = undefined;
            var sessions = self.sessions.valueIterator();
            while (sessions.next()) |entry| {
                const session = entry.*;
                const owner: file_owners.Owner = .of(session);
                const roots = ownershipRoots(session);
                for (roots[0..if (include_pending_downloads) 4 else 3]) |root| {
                    if (root.len == 0) continue;
                    if (!fs.path.isAbsolute(root)) {
                        try claims.addUnknown(owner, "");
                        continue;
                    }
                    if (session.session) |*loaded| {
                        if (loaded.manifest.files.len == 0) continue;
                        if (scoped_tops.len > 0) {
                            var scratch: std.heap.FixedBufferAllocator = .init(&buffer);
                            const top = try topOf(scratch.allocator(), root, loaded.manifest.files[0].relative_path);
                            for (scoped_tops) |scope| {
                                if (isInside(top, scope) or isInside(scope, top)) break;
                            } else continue;
                        }
                        try claims.addFiles(owner, root, loaded.manifest.files);
                    } else if (session.is_unloadable or session.torrent_bytes.len > 0) {
                        try claims.addUnknown(owner, root);
                    }
                }
                if (session.save_path.len == 0 and session.is_unloadable) try claims.addUnknown(owner, "");
            }
            return claims;
        }

        fn noteRemovedOwnerLocked(self: *Self, session: *const TorrentSession) void {
            const claims = if (self.delete_ownership_walk) |*claims| claims else return;
            const owner: file_owners.Owner = .of(session);
            if (session.session) |*loaded| {
                for (ownershipRoots(session)) |root| {
                    if (root.len > 0) claims.removeFiles(owner, root, loaded.manifest.files);
                }
            }
            claims.removeUnknown(owner);
        }

        /// Take over a deletion that the last run did not finish.
        fn addDeletion(self: *Self, deletion: Deletion) !void {
            const id = self.next_delete_job_id;
            self.next_delete_job_id += 1;
            deletion.job.id = id;
            try self.delete_jobs.put(id, deletion);
            self.delete_jobs.getPtr(id).?.needs_alias_preflight = true;
            _ = self.unread_deletions.remove(deletion.info_hash);
            self.startDeletionLocked(id);
        }

        fn dropDeletionLocked(self: *Self, id: DeleteJobId) void {
            const kv = self.delete_jobs.fetchRemove(id) orelse return;
            if (kv.value.alias_preflight) |scan| scan.destroy(self.allocator);
            kv.value.job.destroy();
        }

        /// See `TorrentSession.OldFiles`. Empty folders are deleted too, so a file
        /// anywhere in the folder of a torrent that is being deleted has to wait.
        fn areOldFilesInWay(context: *anyopaque, session: *const TorrentSession) bool {
            const self: *Self = @ptrCast(@alignCast(context));
            if (self.restoring.count() > 0 and !session.files_created and session.download_path.len > 0)
                return true;
            // The restorer spares the files of the torrents that it restores, but
            // does not know of others.
            if (self.unread_deletions.count() > 0 and !session.from_last_run) return true;
            var iter = self.delete_jobs.valueIterator();
            while (iter.next()) |deletion| {
                if (sharesFolder(deletion.job, session) catch true) return true;
            }
            var moves = self.torrent_move_jobs.iterator();
            while (moves.next()) |move| {
                if (std.mem.eql(u8, move.key_ptr, &session.info_hash_hex)) continue;
                const job = self.move_jobs.get(move.value_ptr.*) orelse continue;
                if (job.files.len == 0) continue;
                if (sharesFolderWith(session, job.src_root, job.files[0].relative_path) catch true) return true;
                if (sharesFolderWith(session, job.dst_root, job.files[0].relative_path) catch true) return true;
            }
            return false;
        }

        fn checkStageOwnership(context: *anyopaque, session: *const TorrentSession) !void {
            const self: *Self = @ptrCast(@alignCast(context));
            const loaded = &(session.session orelse return error.TorrentNotLoaded);
            const files = loaded.manifest.files;
            if (files.len == 0) return;
            var buffer: [4 * fs.max_path_bytes]u8 = undefined;
            var scratch: std.heap.FixedBufferAllocator = .init(&buffer);
            const root = session.download_path;
            const top = try topOf(scratch.allocator(), root, files[0].relative_path);
            // A pending request for this directory does not reserve it. The
            // first staging decision under the manager lock claims its files.
            var owners = try self.collectFileClaimsLocked(&.{top}, false);
            defer owners.deinit();
            for (files) |file| {
                if (try owners.mayBelongToAnother(.of(session), root, file.relative_path))
                    return error.SharedDownloadPath;
            }
        }

        fn sharesFolder(job: *const DeleteJob, session: *const TorrentSession) !bool {
            return sharesFolderWith(session, job.root, job.files[0].relative_path);
        }

        fn sharesFolderWith(session: *const TorrentSession, their_root: []const u8, their_file: []const u8) !bool {
            var buffer: [4 * fs.max_path_bytes]u8 = undefined;
            var scratch: std.heap.FixedBufferAllocator = .init(&buffer);
            const loaded = session.session orelse return error.TorrentNotLoaded;
            if (loaded.manifest.files.len == 0) return false;
            const ours = try topOf(scratch.allocator(), session.save_path, loaded.manifest.files[0].relative_path);
            const old = try topOf(scratch.allocator(), their_root, their_file);
            return isInside(ours, old) or isInside(old, ours);
        }

        fn startDeletionLocked(self: *Self, id: DeleteJobId) void {
            const deletion = self.delete_jobs.getPtr(id) orelse return;
            if (!deletion.ready_for_unlink) return;
            if (deletion.needs_alias_preflight) {
                if (self.restoring.count() > 0) return;
                const proceed = self.checkRestoredDeletionAliases(deletion) catch |err| {
                    log.warn("kept removed torrent files because directory ownership could not be checked", .{ .info_hash = std.fmt.bytesToHex(deletion.info_hash, .lower), .reason = err });
                    self.dropDeletionLocked(id);
                    return;
                };
                if (!proceed) return;
            }
            if (deletion.saved_first) |ticket| switch (self.store_writer.?.status(ticket)) {
                .waiting => {
                    if (deletion.requires_saved_selection or !self.store_writer.?.isDiskFull()) return; // `tickDeleteJobs` tries again.
                    log.warn("resume disk full, deleting files before saving removal", .{ .info_hash = std.fmt.bytesToHex(deletion.info_hash, .lower) });
                },
                .saved => {},
                .rejected => {
                    log.err("kept files because torrent remains in resume DB", .{ .info_hash = std.fmt.bytesToHex(deletion.info_hash, .lower) });
                    self.dropDeletionLocked(id);
                    return;
                },
            };
            deletion.job.owner = .{ .context = self, .spare = spareSharedPadding };
            deletion.job.startOnEventLoop(null, null) catch |err| {
                self.dropDeletionLocked(id);
                log.err("failed to start delete job", .{ .job_id = id, .reason = err });
            };
        }

        fn scanDeleteJobAliases(self: *Self, job: *const DeleteJob) !?*file_owners.AliasScan {
            if (self.sessions.count() == 0) return null;
            var arena: std.heap.ArenaAllocator = .init(self.allocator);
            defer arena.deinit();
            var candidates: file_owners.Candidates = .{ .allocator = arena.allocator() };
            for (job.files) |file| try candidates.add(job.root, file.relative_path);
            for (job.padding) |file| try candidates.add(job.root, file.relative_path);
            var known = try self.collectFileClaimsLocked(&.{}, true);
            defer known.deinit();
            return candidates.scanWithin(self.allocator, &known, self.roots);
        }

        fn checkRestoredDeletionAliases(self: *Self, deletion: *Deletion) !bool {
            // Its files may be these, by any name. The deletion stays in the
            // database for a run that knows every torrent.
            if (self.has_unusable_torrents) return error.TorrentNotRestored;
            const el = self.shared_event_loop orelse return error.SharedEventLoopNotConfigured;
            if (deletion.alias_preflight == null)
                deletion.alias_preflight = try self.scanDeleteJobAliases(deletion.job);
            const scan = deletion.alias_preflight orelse {
                deletion.needs_alias_preflight = false;
                return true;
            };
            scan.tick(&el.io);
            if (!scan.done()) return false;
            if (scan.failure) |err| return err;
            if (try self.scanDeleteJobAliases(deletion.job)) |latest| {
                if (!scan.covers(latest)) {
                    scan.destroy(self.allocator);
                    deletion.alias_preflight = latest;
                    return false;
                }
                latest.destroy(self.allocator);
            }

            var owners = try self.collectCanonicalClaimsLocked(&.{}, true, scan);
            defer owners.deinit();
            const job = deletion.job;
            var changed = false;
            for (job.files) |*file| {
                if (!try owners.mayBelongToAnother(.restored_deletion, job.root, file.relative_path)) continue;
                file.is_ours = false;
                job.all_regular_files = false;
                changed = true;
            }
            for (job.padding) |*file| {
                if (!try owners.mayBelongToAnother(.restored_deletion, job.root, file.relative_path)) continue;
                file.authorized = false;
                changed = true;
            }
            if (changed) {
                log.warn("kept files because another torrent uses an alias", .{ .info_hash = std.fmt.bytesToHex(deletion.info_hash, .lower), .path = job.root });
                if (self.store_writer) |writer| {
                    var paths: std.ArrayList(u8) = .empty;
                    defer paths.deinit(self.allocator);
                    try self.writeDeletionSelection(job, &paths);
                    // Store a zero byte for an empty selection. A null value
                    // would replay the full manifest of an older deletion.
                    if (paths.items.len == 0) try paths.append(self.allocator, 0);
                    deletion.saved_first = try writer.submit(.{ .deletion_selection = .{
                        .deletion = .{ .info_hash = deletion.info_hash, .save_path = job.root },
                        .exclusive_paths = paths.items,
                    } });
                    deletion.requires_saved_selection = true;
                }
            }
            scan.destroy(self.allocator);
            deletion.alias_preflight = null;
            deletion.needs_alias_preflight = false;
            return true;
        }

        /// See `DeleteJob.Owner`. Runs in `tickDeleteJobs`, with the mutex held.
        fn spareSharedPadding(context: *anyopaque, job: *DeleteJob) bool {
            const self: *Self = @ptrCast(@alignCast(context));
            // The files of some torrents are not known yet.
            if (self.restorer != null) return false;
            self.keepSharedPadding(job) catch |err| {
                log.info("kept old padding files that another torrent may use", .{ .path = job.root, .reason = err });
                for (job.padding) |*file| file.is_ours = false;
            };
            return true;
        }

        fn keepSharedPadding(self: *Self, job: *DeleteJob) !void {
            if (self.has_unusable_torrents) return error.TorrentNotRestored;
            var arena_state: std.heap.ArenaAllocator = .init(self.allocator);
            defer arena_state.deinit();
            const arena = arena_state.allocator();
            var ours: std.StringHashMapUnmanaged(*DeleteJob.Padding) = .empty;
            for (job.padding) |*file| {
                if (file.is_ours) try ours.put(arena, try fs.path.resolve(arena, &.{ job.root, file.relative_path }), file);
            }
            const first = job.padding[0].relative_path;
            const folder = try fs.path.resolve(arena, &.{ job.root, first[0..std.mem.findScalar(u8, first, '/').?] });

            var buffer: [4 * fs.max_path_bytes]u8 = undefined;
            var iter = self.sessions.valueIterator();
            while (iter.next()) |entry| {
                const session = entry.*;
                if (session.is_unloadable) return error.TorrentNotRestored;
                const loaded = &(session.session orelse {
                    // A magnet link has no files before its metadata is there.
                    if (session.torrent_bytes.len == 0) continue;
                    return error.TorrentNotLoaded;
                });
                for (ownershipRoots(session)) |root| {
                    if (root.len == 0 or loaded.manifest.files.len == 0) continue;
                    var scratch: std.heap.FixedBufferAllocator = .init(&buffer);
                    // All files of a torrent are below one name, so most torrents
                    // need only one comparison.
                    const path = loaded.manifest.files[0].relative_path;
                    const top = try topOf(scratch.allocator(), root, path);
                    if (!isInside(folder, top) and !isInside(top, folder)) continue;
                    for (loaded.manifest.files) |file| {
                        scratch.reset();
                        const shared = ours.get(try fs.path.resolve(scratch.allocator(), &.{ root, file.relative_path })) orelse continue;
                        shared.is_ours = false;
                    }
                }
            }
        }

        // ── Ban list management ──────────────────────────────

        /// Initialize the ban list and load persisted bans from SQLite.
        fn loadBanList(self: *Self, arena: std.mem.Allocator, db: *ResumeDb) !void {
            const addresses = try db.loadBannedIps(arena);
            const ranges = try db.loadBannedRanges(arena);
            const bl = try self.allocator.create(BanList);
            bl.* = BanList.init(self.allocator);

            for (addresses) |item| {
                const source: BanList.BanSource = if (item.source == 1) .ipfilter else .manual;
                _ = bl.banIpStr(item.address, item.reason, source, item.created_at) catch continue;
            }
            for (ranges) |item| {
                const source: BanList.BanSource = if (item.source == 1) .ipfilter else .manual;
                const text = try std.fmt.allocPrint(arena, "{s}-{s}", .{ item.start_addr, item.end_addr });
                switch (BanList.parseRange(text) orelse continue) {
                    .v4 => |r| bl.banRangeV4(r.start, r.end, source) catch {},
                    .v6 => |r| bl.banRangeV6(r.start, r.end, source) catch {},
                }
            }

            self.ban_list = bl;

            // Also set ban list on event loop if already running
            if (self.shared_event_loop) |el| {
                el.ban_list = bl;
            }
        }

        /// Save the current ban list. Called from API handlers.
        pub fn persistBanList(self: *Self) void {
            const bl = self.ban_list orelse return;
            var arena_state = std.heap.ArenaAllocator.init(self.allocator);
            defer arena_state.deinit();
            self.saveBans(arena_state.allocator(), bl) catch |err| log.err("the bans are not saved", .{ .reason = err });
        }

        fn saveBans(self: *Self, arena: std.mem.Allocator, bl: *BanList) !void {
            self.saveShared(.{ .bans = try self.snapshotBans(arena, bl) });
        }

        fn snapshotBans(_: *Self, arena: std.mem.Allocator, bl: *BanList) !torrent_store.Change.Bans {
            const bans = try bl.listBans(arena);
            const addresses = try arena.alloc(SavedBannedIp, bans.len);
            for (addresses, bans) |*saved, info| saved.* = .{
                .address = info.ip_str,
                .source = @backingInt(info.source),
                .reason = info.reason,
                .created_at = info.created_at,
            };
            const listed = try bl.listRanges(arena);
            const ranges = try arena.alloc(SavedBannedRange, listed.len);
            for (ranges, listed) |*saved, info| saved.* = .{
                .start_addr = info.start_str,
                .end_addr = info.end_str,
                .source = @backingInt(info.source),
                .created_at = Clock.realClock().now(),
            };
            return .{ .addresses = addresses, .ranges = ranges };
        }

        /// Save the bans of peers that sent bad data. One row each, because the
        /// list can have many thousands of ranges.
        fn saveNewBans(self: *Self) void {
            const el = self.shared_event_loop orelse return;
            if (el.unsaved_bans.items.len == 0) return;
            defer el.unsaved_bans.clearRetainingCapacity();
            const bl = self.ban_list orelse return;
            for (el.unsaved_bans.items) |ban| {
                // The user may have lifted it meanwhile.
                if (!bl.isBanned(ban.address)) continue;
                const text = BanList.addressText(self.allocator, ban.address) catch continue;
                defer self.allocator.free(text);
                self.saveShared(.{ .ban_added = .{
                    .address = text,
                    .source = @backingInt(BanList.BanSource.manual),
                    .reason = ban.reason,
                    .created_at = Clock.realClock().now(),
                } });
            }
        }

        /// A torrent that the user may start or change.
        fn getLoaded(self: *Self, hash: []const u8) error{ TorrentNotFound, TorrentUnloadable }!*TorrentSession {
            const session = self.sessions.get(hash) orelse return error.TorrentNotFound;
            return if (session.is_unloadable) error.TorrentUnloadable else session;
        }

        /// Pause a torrent.
        pub fn pauseTorrent(self: *Self, hash: []const u8) !void {
            self.mutex.lock();
            defer self.mutex.unlock();

            const session = try self.getLoaded(hash);
            session.resume_after_move = false;
            session.stopped_by_user = true;
            session.pause();
            session.savePatch(.{ .run_state = .stopped });

            // A slot opened up -- start queued torrents if applicable
            self.runQueueEnforcementLocked();
        }

        /// Resume a torrent. If queueing is enabled, the torrent may go to
        /// queued state instead of immediately starting.
        pub fn resumeTorrent(self: *Self, hash: []const u8) !void {
            self.mutex.lock();
            defer self.mutex.unlock();

            const session = try self.getLoaded(hash);
            session.stopped_by_user = false;
            session.savePatch(.{ .run_state = .running });
            if (self.hasUnfinishedMove(session)) {
                session.force_start = false;
                return self.repeatMoveLocked(session, true);
            }
            self.startSessionLocked(session, false);
        }

        /// The hashes of all torrents.
        pub fn listTorrents(self: *Self, allocator: std.mem.Allocator) ![][40]u8 {
            return self.listTorrentsPage(allocator, 0, -1);
        }

        /// Copy only the requested hashes in map iteration order. The caller
        /// owns a window that can survive insertions and removals.
        pub fn listTorrentsPage(self: *Self, allocator: std.mem.Allocator, offset: i64, limit: i64) ![][40]u8 {
            self.mutex.lock();
            defer self.mutex.unlock();
            const window = TorrentListWindow.init(self.sessions.count(), offset, limit);
            const hashes = try allocator.alloc([40]u8, window.end - window.start);
            var iter = self.sessions.keyIterator();
            for (0..window.start) |_| _ = iter.next();
            for (hashes) |*hash| hash.* = iter.next().?.*[0..40].*;
            return hashes;
        }

        /// Inspect the fields used to select and order torrent rows. If the
        /// visitor returns true, also visit detailed stats under the same lock.
        /// Borrowed strings are valid only within these calls.
        pub fn visitTorrentListFields(
            self: *Self,
            hash: []const u8,
            options: ListFields.Options,
            context: anytype,
            comptime visit_fields: anytype,
            comptime visit_details: anytype,
        ) !void {
            self.mutex.lock();
            defer self.mutex.unlock();
            const session = self.sessions.get(hash) orelse return;
            session.mutex.lock();
            defer session.mutex.unlock();
            var fields = session.listFieldsLocked(options);
            if (options.moving) fields.moving = self.torrentMovingLocked(session);
            if (try visit_fields(context, fields)) {
                try visit_details(context, self.statsWithManagerValues(session, session.statsLocked()));
            }
        }

        pub fn hasTorrent(self: *Self, hash: []const u8) bool {
            self.mutex.lock();
            defer self.mutex.unlock();
            return self.sessions.contains(hash);
        }

        /// Stats of all torrents at once. A reply to a client must not use this,
        /// because it takes long with many torrents.
        pub fn getAllStats(self: *Self, allocator: std.mem.Allocator) ![]Stats {
            self.mutex.lock();
            defer self.mutex.unlock();

            var stats = std.ArrayList(Stats).empty;
            errdefer stats.deinit(allocator);
            try stats.ensureTotalCapacityPrecise(allocator, self.sessions.count());
            var iter = self.sessions.iterator();
            while (iter.next()) |entry| {
                try stats.append(allocator, self.statsLocked(entry.value_ptr.*));
            }
            return stats.toOwnedSlice(allocator);
        }

        /// Stats of a session, with the values that only the manager knows.
        fn statsLocked(self: *Self, session: *TorrentSession) Stats {
            return self.statsWithManagerValues(session, session.getStats());
        }

        const ManagerStats = struct {
            queue_position: u32,
            moving: bool,
            max_ratio: f64,
            max_seeding_time: i64,
            max_inactive_seeding_time: i64,

            fn apply(self: ManagerStats, stats: *Stats) void {
                stats.queue_position = self.queue_position;
                stats.moving = self.moving;
                stats.max_ratio = self.max_ratio;
                stats.max_seeding_time = self.max_seeding_time;
                stats.max_inactive_seeding_time = self.max_inactive_seeding_time;
            }

            fn syncSeed(self: ManagerStats) u64 {
                const values = [_]u64{
                    self.queue_position,
                    @intFromBool(self.moving),
                    @bitCast(self.max_ratio),
                    @bitCast(self.max_seeding_time),
                    @bitCast(self.max_inactive_seeding_time),
                };
                return std.hash.Wyhash.hash(0, std.mem.asBytes(&values));
            }
        };

        fn managerStatsLocked(self: *Self, session: *TorrentSession) ManagerStats {
            return .{
                .queue_position = if (self.queue_manager.config.enabled)
                    self.queue_manager.getPosition(session.info_hash_hex) orelse 0
                else
                    0,
                .moving = self.torrentMovingLocked(session),
                .max_ratio = self.effectiveRatioLimit(session),
                .max_seeding_time = self.effectiveSeedingTimeLimit(session),
                .max_inactive_seeding_time = self.effectiveInactiveSeedingTimeLimit(session),
            };
        }

        fn statsWithManagerValues(self: *Self, session: *TorrentSession, stats: Stats) Stats {
            var s = stats;
            self.managerStatsLocked(session).apply(&s);
            return s;
        }

        fn torrentMovingLocked(self: *Self, session: *TorrentSession) bool {
            return self.torrent_move_jobs.contains(session.info_hash_hex) or
                (session.final_path.len > 0 and session.state == .seeding);
        }

        /// Aggregated global transfer statistics for the /api/v2/transfer/info
        /// and /api/v2/sync/maindata server_state sections.
        pub const TransferInfo = struct {
            dl_speed: u64 = 0,
            ul_speed: u64 = 0,
            dl_data: u64 = 0,
            ul_data: u64 = 0,
            /// Bytes transferred this daemon run (the session totals).
            dl_session: u64 = 0,
            ul_session: u64 = 0,
            dl_limit: u64 = 0,
            ul_limit: u64 = 0,
            dht_nodes: usize = 0,
            total_peer_connections: u16 = 0,
            connection_status: event_loop_mod.ConnectionStatus = .disconnected,

            /// Add the counters from either a transfer-poll row or full stats.
            pub fn addTorrent(self: *TransferInfo, counters: anytype) void {
                self.dl_speed += counters.download_speed;
                self.ul_speed += counters.upload_speed;
                self.dl_data += counters.total_downloaded;
                self.ul_data += counters.total_uploaded;
                self.dl_session += counters.session_downloaded;
                self.ul_session += counters.session_uploaded;
            }
        };

        /// A sum over the torrents, with the values that belong to no torrent.
        pub fn withLoopInfo(self: *Self, sum: TransferInfo) TransferInfo {
            const el = self.shared_event_loop orelse return sum;
            var info = sum;
            info.dl_limit = el.getGlobalDlLimit();
            info.ul_limit = el.getGlobalUlLimit();
            info.dht_nodes = el.getDhtNodeCount();
            info.total_peer_connections = el.peer_count;
            info.connection_status = el.connectionStatus();
            return info;
        }

        pub fn getTransferCounters(self: *Self, hash: []const u8) error{TorrentNotFound}!torrent_session_mod.TransferCounters {
            self.mutex.lock();
            defer self.mutex.unlock();

            const session = self.sessions.get(hash) orelse return error.TorrentNotFound;
            return session.getTransferCounters();
        }

        pub const SyncTorrent = torrent_session_mod.SyncTorrent;

        /// Read current global-counter contributions and materialize the row
        /// only if its revision is new to the caller.
        pub fn getSyncTorrent(self: *Self, hash: []const u8, previous_revision: ?u64) error{TorrentNotFound}!SyncTorrent {
            self.mutex.lock();
            defer self.mutex.unlock();

            const session = self.sessions.get(hash) orelse return error.TorrentNotFound;
            session.mutex.lock();
            defer session.mutex.unlock();

            if (session.sync_instance == 0) {
                session.sync_instance = self.next_sync_instance;
                self.next_sync_instance += 1;
            }

            const manager_stats = self.managerStatsLocked(session);
            var row = session.syncTorrentLocked(manager_stats.syncSeed(), previous_revision);
            if (row.stats) |*stats| manager_stats.apply(stats);
            return row;
        }

        /// Get stats for a single torrent.
        pub fn getStats(self: *Self, hash: []const u8) !Stats {
            self.mutex.lock();
            defer self.mutex.unlock();

            const session = self.sessions.get(hash) orelse return error.TorrentNotFound;
            return self.statsLocked(session);
        }

        /// Toggle sequential download mode for a torrent.
        pub fn setSequentialDownload(self: *Self, hash: []const u8, enabled: bool) !void {
            self.mutex.lock();
            defer self.mutex.unlock();

            const session = try self.getLoaded(hash);
            session.sequential_download = enabled;
            // Propagate to the piece tracker so claimPiece() uses the right strategy.
            session.applySequentialMode();
            session.savePatch(.{ .sequential_download = session.sequential_download });
        }

        /// Set file priority for specific file indices.
        /// priority: 0=skip, 1=normal, 6=high, 7=max
        pub fn setFilePriority(self: *Self, hash: []const u8, file_indices: []const u32, priority: u8) !void {
            self.mutex.lock();
            defer self.mutex.unlock();

            const session = try self.getLoaded(hash);
            const meta = if (session.session) |*s| s.metainfo else return error.TorrentNotReady;
            const file_count = meta.files.len;

            for (file_indices) |idx| {
                if (idx >= file_count) return error.FileNotFound;
            }

            // Lazily allocate file_priorities array (default all to 1=normal)
            if (session.file_priorities == null) {
                const fp = try self.allocator.alloc(u8, file_count);
                @memset(fp, 1);
                session.file_priorities = fp;
            }

            const fp = session.file_priorities.?;
            for (file_indices) |idx| fp[idx] = priority;

            // Rebuild the wanted-piece mask and apply it to the piece tracker
            // so claimPiece() immediately respects the new priorities.
            _ = session.applyFilePriorities();
            session.savePatch(.{ .file_priorities = fp });
        }

        /// Enable or disable BEP 16 super-seeding for a torrent.
        pub fn setSuperSeeding(self: *Self, hash: []const u8, enabled: bool) !void {
            self.mutex.lock();
            defer self.mutex.unlock();

            const session = try self.getLoaded(hash);
            session.setSuperSeeding(enabled);
            session.savePatch(.{ .super_seeding = enabled });
        }

        /// Add tracker URLs to a torrent (user override), and announce to them.
        pub fn addTrackers(self: *Self, hash: []const u8, urls: []const []const u8) !void {
            self.mutex.lock();
            defer self.mutex.unlock();
            const session = try self.getLoaded(hash);
            for (urls) |url| {
                if (!session.hasTracker(url)) try session.addTrackerUrls(&.{url});
            }
            announceToNewTrackers(session);
        }

        /// Remove tracker URLs from a torrent (user override). Persists removal.
        /// A tracker that knows the torrent hears that it leaves.
        pub fn removeTrackers(self: *Self, hash: []const u8, urls: []const []const u8) !void {
            self.mutex.lock();
            defer self.mutex.unlock();

            const session = try self.getLoaded(hash);
            for (urls) |url| {
                if (session.hasTracker(url)) try session.removeTrackerUrls(&.{url});
            }
            if (session.is_private) announceToNewTrackers(session);
        }

        /// Replace one tracker URL with another (user override). The old one hears
        /// that the torrent leaves, and only the new one gets an announce.
        pub fn editTracker(self: *Self, hash: []const u8, orig_url: []const u8, new_url: []const u8) !void {
            self.mutex.lock();
            defer self.mutex.unlock();
            const session = try self.getLoaded(hash);
            if (std.mem.eql(u8, orig_url, new_url)) return;
            if (!session.hasTracker(orig_url)) return error.TrackerNotFound;
            if (session.hasTracker(new_url)) return error.TrackerAlreadyExists;
            try session.editTrackerUrl(orig_url, new_url);
            announceToNewTrackers(session);
        }

        /// Whether it is time for a tracker to hear of this torrent.
        fn mayAnnounce(session: *const TorrentSession) bool {
            return switch (session.state) {
                .downloading, .seeding, .metadata_fetching => true,
                .checking, .paused, .stopped, .queued, .@"error" => false,
            };
        }

        fn announceToNewTrackers(session: *TorrentSession) void {
            if (!mayAnnounce(session)) return;
            session.announceToNewTrackers() catch |err| switch (err) {
                error.NoTrackers => {},
            };
        }

        /// Force re-announce to tracker for a torrent.
        pub fn forceReannounce(self: *Self, hash: []const u8) !void {
            self.mutex.lock();
            defer self.mutex.unlock();

            const session = try self.getLoaded(hash);
            if (!mayAnnounce(session)) return;
            session.scheduleReannounce() catch |err| switch (err) {
                error.NoTrackers => {},
            };
        }

        /// For trackers, web seeds, and torrents that are added by URL.
        pub fn ensureTrackerExecutor(self: *Self) !*HttpExecutor {
            if (self.tracker_executor == null) {
                const el = self.shared_event_loop orelse return error.SharedEventLoopNotConfigured;
                self.tracker_executor = try HttpExecutor.create(self.allocator, &el.io, .{
                    .source = &el.source,
                    .proxy = el.proxy,
                });
                // Wire into the event loop for tick().
                el.http_executor = self.tracker_executor;
            }
            return self.tracker_executor.?;
        }

        /// The DHT needs it too, to resolve the names of its bootstrap nodes.
        pub fn ensureUdpTrackerExecutor(self: *Self) !*UdpTrackerExecutor {
            if (self.udp_tracker_executor == null) {
                const el = self.shared_event_loop orelse return error.SharedEventLoopNotConfigured;
                self.udp_tracker_executor = try UdpTrackerExecutor.create(self.allocator, &el.io, &el.random, .{
                    .source = &el.source,
                    .proxy = el.proxy,
                });
                // Wire into event loop for CQE dispatch
                el.udp_tracker_executor = self.udp_tracker_executor;
            }
            return self.udp_tracker_executor.?;
        }

        /// Force piece recheck for a torrent.
        ///
        /// Prefers the **live** path on `TorrentSession.forceRecheckLive` when
        /// the session is downloading or seeding: re-materialises the SHA-1 hash
        /// table (if Phase 2 of the lifecycle dropped it), submits an
        /// `AsyncRecheck` against the existing torrent slot, and updates the
        /// `PieceTracker` bitfield in place from the EL-thread completion
        /// callback. Peers stay connected; tracker schedule untouched.
        ///
        /// Falls back to the heavyweight **stop + start** path when the session
        /// is in any other state (paused, stopped, error, checking,
        /// metadata_fetching) — those paths need full re-init anyway.
        pub fn forceRecheck(self: *Self, hash: []const u8) !void {
            self.mutex.lock();
            defer self.mutex.unlock();

            const session = try self.getLoaded(hash);

            if (self.torrent_move_jobs.contains(session.info_hash_hex)) return error.TorrentBusy;
            // A stopped torrent is checked, and then stays stopped.
            const stopped = session.stopped_by_user or session.state == .paused or session.pause_requested;

            if (self.hasUnfinishedMove(session)) {
                // A check at the old place would miss the files that moved. The
                // move may have stopped the torrent, and not the user.
                try self.repeatMoveLocked(session, !session.stopped_by_user);
                session.recheck_after_move = true;
                return;
            }

            const took_live = session.forceRecheckLive() catch |err| blk: {
                log.warn("live recheck failed, restarting torrent", .{ .reason = err });
                break :blk false;
            };
            if (took_live) {
                self.noteBusy(session);
                return;
            }

            self.recheckFromStart(session, stopped);
        }

        /// Full session teardown + re-init. The user asks for a fresh look, so
        /// missing files are created again.
        fn recheckFromStart(self: *Self, session: *TorrentSession, stopped: bool) void {
            session.forgetMove();
            session.stop();
            session.startup_recheck_requested = true;
            session.doubt_dirty = true;
            session.recreate_files = true;
            session.savePatch(.{
                .needs_recheck = true,
                .run_state = if (stopped) .stopped else if (session.force_start) .forced else .running,
            });
            session.start();
            self.noteBusy(session);
            session.pause_requested = stopped;
            if (stopped) session.dropActiveInterval();
        }

        // ── Queue management ─────────────────────────────────

        /// Move torrent to top of queue (highest priority).
        pub fn queueTopPrio(self: *Self, hash: []const u8) !void {
            self.mutex.lock();
            defer self.mutex.unlock();

            const session = self.sessions.get(hash) orelse return error.TorrentNotFound;
            self.queue_manager.moveToTop(session.info_hash_hex);
            self.saveShared(.{ .move_in_queue = .{ .info_hash = session.info_hash, .to = .top } });
            self.runQueueEnforcementLocked();
        }

        /// Move torrent to bottom of queue (lowest priority).
        pub fn queueBottomPrio(self: *Self, hash: []const u8) !void {
            self.mutex.lock();
            defer self.mutex.unlock();

            const session = self.sessions.get(hash) orelse return error.TorrentNotFound;
            self.queue_manager.moveToBottom(session.info_hash_hex);
            self.saveShared(.{ .move_in_queue = .{ .info_hash = session.info_hash, .to = .bottom } });
            self.runQueueEnforcementLocked();
        }

        /// Increase torrent priority (move up in queue).
        pub fn queueIncreasePrio(self: *Self, hash: []const u8) !void {
            self.mutex.lock();
            defer self.mutex.unlock();

            const session = self.sessions.get(hash) orelse return error.TorrentNotFound;
            if (self.swapInQueueLocked(session, .up)) self.runQueueEnforcementLocked();
        }

        /// Decrease torrent priority (move down in queue).
        pub fn queueDecreasePrio(self: *Self, hash: []const u8) !void {
            self.mutex.lock();
            defer self.mutex.unlock();

            const session = self.sessions.get(hash) orelse return error.TorrentNotFound;
            if (self.swapInQueueLocked(session, .down)) self.runQueueEnforcementLocked();
        }

        pub const PriorityChange = enum { top, bottom, increase, decrease };

        /// Apply the same sequence as individual priority requests. Wait until
        /// the final order to choose which torrents get active slots.
        pub fn reorderTorrents(self: *Self, hashes: []const [40]u8, change: PriorityChange) !void {
            if (hashes.len == 0) return;
            self.mutex.lock();
            defer self.mutex.unlock();
            switch (change) {
                .top, .bottom => {
                    const edge: QueueManager.Edge = if (change == .top) .top else .bottom;
                    const known = try self.allocator.alloc([40]u8, hashes.len);
                    defer self.allocator.free(known);
                    var known_count: usize = 0;
                    for (hashes) |*hash| {
                        if (!self.sessions.contains(hash)) continue;
                        known[known_count] = hash.*;
                        known_count += 1;
                    }
                    if (known_count == 0) return;
                    if (known_count == 1) {
                        switch (edge) {
                            .top => self.queue_manager.moveToTop(known[0]),
                            .bottom => self.queue_manager.moveToBottom(known[0]),
                        }
                    } else try self.queue_manager.moveManyToEdge(known[0..known_count], edge);
                    for (known[0..known_count]) |*hash| {
                        const session = self.sessions.get(hash).?;
                        self.saveShared(.{ .move_in_queue = .{
                            .info_hash = session.info_hash,
                            .to = if (edge == .top) .top else .bottom,
                        } });
                    }
                },
                .increase, .decrease => {
                    var changed = false;
                    for (hashes) |*hash| {
                        const session = self.sessions.get(hash) orelse continue;
                        changed = self.swapInQueueLocked(session, if (change == .increase) .up else .down) or changed;
                    }
                    if (!changed) return;
                },
            }
            self.runQueueEnforcementLocked();
        }

        /// Run queue enforcement: start queued torrents if slots are available.
        /// Called from contexts where the mutex is NOT held.
        pub fn runQueueEnforcement(self: *Self) void {
            self.mutex.lock();
            defer self.mutex.unlock();
            self.runQueueEnforcementLocked();
        }

        /// Without the queue, everything that waits in it starts, a few at a time.
        pub fn setQueueing(self: *Self, enabled: bool) void {
            self.mutex.lock();
            defer self.mutex.unlock();
            const config = &self.queue_manager.config;
            if (config.enabled and !enabled) self.starts_waiting = true;
            config.enabled = enabled;
        }

        /// Run queue enforcement while the mutex is already held.
        fn runQueueEnforcementLocked(self: *Self) void {
            const result = self.queue_manager.enforce(&self.sessions);

            for (result.to_queue[0..result.queue_count]) |hash| {
                if (self.sessions.get(&hash)) |session| {
                    session.pause();
                    if (session.state == .paused) session.state = .queued;
                }
            }

            // More of them may fit than one batch holds.
            if (result.start_count == result.to_start.len) self.starts_waiting = true;
            for (result.to_start[0..result.start_count]) |hash| {
                if (self.sessions.get(&hash)) |session| {
                    if (session.state == .queued) self.startSessionLocked(session, false);
                }
            }
        }

        fn swapInQueueLocked(self: *Self, session: *TorrentSession, direction: enum { up, down }) bool {
            const queue = &self.queue_manager;
            const position = queue.getPosition(session.info_hash_hex) orelse return false;
            const neighbour = switch (direction) {
                .up => if (position == 1) return false else position - 1,
                .down => if (position == queue.queue.items.len) return false else position + 1,
            };
            var other: [20]u8 = undefined;
            _ = std.fmt.hexToBytes(&other, &queue.queue.items[neighbour - 1]) catch unreachable;
            switch (direction) {
                .up => queue.increasePriority(session.info_hash_hex),
                .down => queue.decreasePriority(session.info_hash_hex),
            }
            self.saveShared(.{ .swap_in_queue = .{ session.info_hash, other } });
            return true;
        }

        // ── Category / Tag operations ─────────────────────────

        pub const placement_limit = 2;

        pub fn placementPolicy(self: *Self) placement.Policy {
            return .{ .store = &self.category_store, .save = self.default_save_path, .temp = self.temp_path, .temp_enabled = self.temp_path_enabled };
        }

        /// Compare resolved paths, so a change above an explicit override
        /// does not freeze the torrents below it. Never compute a partial
        /// freeze set while the reader still has torrents to deliver.
        fn affectedLocked(self: *Self, allocator: std.mem.Allocator, next: placement.Policy) ![]const [20]u8 {
            if (self.restoring.count() != 0) return error.TorrentOwnershipUnknown;
            var affected: std.ArrayList([20]u8) = .empty;
            // A large collection often uses only a handful of categories.
            // Resolve each affected category once while its names are stable.
            var changed = std.StringHashMap(bool).init(self.allocator);
            defer changed.deinit();
            var scratch = std.heap.ArenaAllocator.init(self.allocator);
            defer scratch.deinit();
            const old = self.placementPolicy();
            var it = self.sessions.valueIterator();
            while (it.next()) |ptr| {
                const session = ptr.*;
                if (!session.auto_tmm) continue;
                const name = session.category orelse "";
                var removed = false;
                if (next.edit) |edit| {
                    const exact = std.mem.eql(u8, name, edit.name);
                    if (!exact and !(std.mem.startsWith(u8, name, edit.name) and name[edit.name.len] == '/')) continue;
                    removed = exact and edit.replacement == null;
                }
                const entry = try changed.getOrPut(name);
                if (!entry.found_existing) {
                    defer _ = scratch.reset(.retain_capacity);
                    const after = try next.resolve(scratch.allocator(), if (removed) "" else name);
                    try after.validate(self.roots);
                    const before = old.resolve(scratch.allocator(), name) catch |err| switch (err) {
                        error.OutOfMemory => return err,
                        else => null,
                    };
                    entry.value_ptr.* = removed or before == null or !after.eql(before.?);
                }
                if (entry.value_ptr.*) try affected.append(allocator, session.info_hash);
            }
            return affected.items;
        }

        pub fn preferenceImpact(self: *Self, arena: std.mem.Allocator, update: preferences.Update) ![]const [20]u8 {
            if (update.save_path == null and update.temp_path == null and update.temp_path_enabled == null) return &.{};
            self.mutex.lock();
            defer self.mutex.unlock();
            var next = self.placementPolicy();
            next.save = update.save_path orelse next.save;
            next.temp = update.temp_path orelse next.temp;
            next.temp_enabled = update.temp_path_enabled orelse next.temp_enabled;
            return self.affectedLocked(arena, next);
        }

        fn applyImpactLocked(self: *Self, hashes: []const [20]u8, follow: bool) void {
            for (hashes) |hash| {
                const session = self.sessions.get(&std.fmt.bytesToHex(hash, .lower)) orelse continue;
                if (follow) self.queuePlacement(session) else self.freeze(session, false);
            }
        }

        pub fn applyPreferenceImpact(self: *Self, hashes: []const [20]u8) []const [20]u8 {
            self.mutex.lock();
            defer self.mutex.unlock();
            self.applyImpactLocked(hashes, self.save_path_changed_tmm_enabled);
            return if (self.save_path_changed_tmm_enabled) &.{} else hashes;
        }

        pub const CategoryChange = enum { create, edit, remove };
        pub fn changeCategoryLocked(self: *Self, name: []const u8, options: categories_mod.Options, change: CategoryChange) !void {
            const old = self.category_store.get(name);
            if (change == .create and old != null) return error.CategoryAlreadyExists;
            if (change == .edit and old == null) return error.CategoryNotFound;
            if (change == .remove and old == null) return;
            // Prepare the replacement before submitting its transaction.
            var prepared = CategoryStore.init(self.allocator);
            defer prepared.deinit();
            var arena = std.heap.ArenaAllocator.init(self.allocator);
            defer arena.deinit();
            var next = self.placementPolicy();
            if (change != .remove) {
                try prepared.create(name, if (old) |cat| cat.options() else options);
                if (old != null) try prepared.edit(name, options);
                try self.category_store.categories.ensureUnusedCapacity(1);
            }
            const replacement = prepared.get(name);
            next.edit = .{ .name = name, .replacement = replacement };
            if (replacement != null) {
                const paths = try next.resolve(arena.allocator(), name);
                try paths.validate(self.roots);
            }
            const affected = try self.affectedLocked(arena.allocator(), next);
            const follow = self.category_changed_tmm_enabled;
            if (self.store_writer) |writer| _ = try writer.submit(.{ .category_policy = .{
                .name = name,
                .replacement = replacement,
                .freeze = if (follow) &.{} else affected,
            } });
            if (change == .remove) {
                var iter = self.sessions.valueIterator();
                while (iter.next()) |ptr| {
                    const session = ptr.*;
                    const cat = session.category orelse continue;
                    if (!std.mem.eql(u8, cat, name)) continue;
                    self.allocator.free(cat);
                    session.category = null;
                    session.changed_settings.insert(.category);
                }
            }
            self.category_store.remove(name);
            if (replacement) |cat| {
                _ = prepared.categories.remove(cat.name);
                self.category_store.categories.putAssumeCapacity(cat.name, cat);
            }
            self.applyImpactLocked(affected, follow);
        }

        /// Apply qBittorrent-compatible add-time category behavior.
        ///
        /// qBittorrent creates a missing category when `category` is supplied
        /// during torrent creation. Explicit `setCategory` remains stricter.
        pub fn applyTorrentAddCategory(self: *Self, hash: []const u8, raw_name: []const u8) !void {
            const name = std.mem.trim(u8, raw_name, " \t\r\n");
            if (!categories_mod.isValidName(name)) return;

            self.mutex.lock();
            {
                defer self.mutex.unlock();
                if (self.sessions.get(hash) == null) return error.TorrentNotFound;
                if (self.category_store.get(name) == null) {
                    try self.category_store.create(name, .{});
                    self.saveShared(.{ .category_saved = .{ .name = name, .save_path = "" } });
                }
            }

            try self.setTorrentCategory(hash, name);
        }

        /// Assign a category to a torrent. Empty string clears the category.
        pub fn setTorrentCategory(self: *Self, hash: []const u8, category_name: []const u8) !void {
            self.mutex.lock();
            defer self.mutex.unlock();

            const session = try self.getLoaded(hash);

            // Validate that the category exists (unless clearing)
            if (category_name.len > 0) {
                if (self.category_store.get(category_name) == null) return error.CategoryNotFound;
            }

            if (std.mem.eql(u8, category_name, session.category orelse "")) {
                // A first-start reader may still hold a legacy assignment.
                if (!session.resume_loaded) session.savePatch(.{ .category = category_name });
                return;
            }
            if (session.auto_tmm) {
                var scratch = std.heap.ArenaAllocator.init(self.allocator);
                defer scratch.deinit();
                const desired = try self.placementPolicy().resolve(scratch.allocator(), category_name);
                try desired.validate(self.roots);
            }
            const owned = if (category_name.len > 0) try self.allocator.dupe(u8, category_name) else null;
            if (session.category) |old| self.allocator.free(old);
            session.category = owned;
            if (session.auto_tmm) {
                if (self.torrent_changed_tmm_enabled) self.queuePlacement(session) else self.freeze(session, false);
            }
            session.savePatch(.{ .category = category_name, .auto_tmm = session.auto_tmm });
        }

        fn queuePlacement(self: *Self, session: *TorrentSession) void {
            if (session.placement_queued) return;
            self.placement_queue.append(&session.placement_node);
            session.placement_queued = true;
            self.placement_count += 1;
        }

        fn dequeuePlacement(self: *Self, session: *TorrentSession) void {
            if (!session.placement_queued) return;
            self.placement_queue.remove(&session.placement_node);
            session.placement_queued = false;
            self.placement_count -= 1;
        }

        /// The caller includes auto_tmm in its transaction.
        fn freeze(self: *Self, session: *TorrentSession, warning: bool) void {
            self.dequeuePlacement(session);
            session.auto_tmm = false;
            session.placement_frozen = warning;
        }

        pub fn frozenCount(self: *Self) usize {
            self.mutex.lock();
            defer self.mutex.unlock();
            var frozen: usize = 0;
            var it = self.sessions.valueIterator();
            while (it.next()) |ptr| frozen += @intFromBool(ptr.*.placement_frozen);
            return frozen;
        }

        fn replacePlacement(self: *Self, session: *TorrentSession, save: []const u8, download: []const u8, final: []const u8) !void {
            const path = try self.allocator.dupe(u8, save);
            errdefer self.allocator.free(path);
            const incomplete = try self.allocator.dupe(u8, download);
            errdefer self.allocator.free(incomplete);
            const destination = try self.allocator.dupe(u8, final);
            self.allocator.free(session.save_path);
            self.allocator.free(session.download_path);
            self.allocator.free(session.final_path);
            session.save_path = path;
            session.download_path = incomplete;
            session.final_path = destination;
        }

        fn desiredPlacement(self: *Self, session: *TorrentSession, arena: std.mem.Allocator) !placement.DesiredPlacement {
            if (session.category) |name| if (self.category_store.get(name) == null) return error.CategoryNotFound;
            const desired = try self.placementPolicy().resolve(arena, session.category orelse "");
            try desired.validate(self.roots);
            return desired;
        }

        fn useStaging(session: *TorrentSession, desired: placement.DesiredPlacement) bool {
            if (!session.files_created or desired.download_path.len == 0 or session.isFinished()) return false;
            if (std.mem.eql(u8, desired.download_path, desired.save_path)) return false;
            // Existing data found at the final location takes precedence.
            return session.final_path.len != 0 or !std.mem.eql(u8, session.download_path, desired.download_path);
        }

        pub fn setAutoManagement(self: *Self, hash: []const u8, enable: bool) !void {
            self.mutex.lock();
            defer self.mutex.unlock();
            const session = try self.getLoaded(hash);
            if (enable) {
                if (session.move_target.len != 0) return error.TorrentBusy;
                var memory = std.heap.ArenaAllocator.init(self.allocator);
                defer memory.deinit();
                const desired = try self.desiredPlacement(session, memory.allocator());
                if (session.session) |loaded| {
                    const target = if (useStaging(session, desired)) desired.download_path else desired.save_path;
                    if (!std.mem.eql(u8, target, session.save_path))
                        try self.checkMoveOwnershipLocked(session, loaded.manifest.files, session.save_path, target);
                    if (!std.mem.eql(u8, target, desired.save_path) and !std.mem.eql(u8, desired.save_path, session.final_path))
                        try self.checkMoveOwnershipLocked(session, loaded.manifest.files, session.save_path, desired.save_path);
                }
                session.auto_tmm = true;
                session.placement_frozen = false;
                self.queuePlacement(session);
            } else self.freeze(session, session.placement_frozen);
            session.savePatch(.{ .auto_tmm = enable });
        }

        fn reconcileLocked(self: *Self, session: *TorrentSession) !void {
            if (session.state == .checking or session.staging_saved_first != null or self.torrent_move_jobs.contains(session.info_hash_hex)) return error.TorrentBusy;
            if (session.move_target.len != 0 or session.is_unloadable) return;
            var memory = std.heap.ArenaAllocator.init(self.allocator);
            defer memory.deinit();
            const desired = try self.desiredPlacement(session, memory.allocator());
            // A completed staged torrent must go through the completion
            // path (including its error and retry handling), even on restore.
            if (session.final_path.len != 0 and session.isFinished() and !std.mem.eql(u8, desired.save_path, session.save_path)) {
                if (!std.mem.eql(u8, desired.save_path, session.final_path)) {
                    const final = try self.allocator.dupe(u8, desired.save_path);
                    self.allocator.free(session.final_path);
                    session.final_path = final;
                    session.savePatch(.{ .final_path = final });
                }
                return;
            }
            const stage = useStaging(session, desired);
            const target = if (stage) desired.download_path else desired.save_path;
            const final = if (stage) desired.save_path else "";
            if (!session.files_created and !std.mem.eql(u8, session.save_path, target)) {
                if (session.session) |loaded| try self.checkMoveOwnershipLocked(session, loaded.manifest.files, session.save_path, target);
            }
            if (stage and !std.mem.eql(u8, session.final_path, final)) {
                if (session.session) |loaded| try self.checkMoveOwnershipLocked(session, loaded.manifest.files, session.save_path, final);
            }
            if (session.files_created and !std.mem.eql(u8, target, session.save_path)) {
                const id = try self.startMoveJobLocked(session, target, if (stage) .staging else .policy);
                self.move_jobs.get(id).?.policy_move = true;
                session.commit_move = true;
                return;
            }
            if (std.mem.eql(u8, target, session.save_path) and std.mem.eql(u8, final, session.final_path) and
                std.mem.eql(u8, desired.download_path, session.download_path)) return;
            try self.replacePlacement(session, target, desired.download_path, final);
            session.savePatch(.{ .save_path = session.save_path, .download_path = session.download_path, .final_path = session.final_path });
        }

        /// Intrusive FIFO: no allocations on enqueue, at most one pending
        /// entry per torrent. Manual moves bypass this budget and take priority.
        fn tickPlacements(self: *Self) void {
            self.mutex.lock();
            defer self.mutex.unlock();
            if (self.restorer != null) return;
            for (0..@min(self.placement_count, 16)) |_| {
                if (self.torrent_move_jobs.count() >= placement_limit) return;
                const session: *TorrentSession = @alignCast(@fieldParentPtr("placement_node", self.placement_queue.first.?));
                self.dequeuePlacement(session);
                if (!session.auto_tmm) continue;
                self.reconcileLocked(session) catch |err| switch (err) {
                    error.TorrentBusy, error.StoreBacklogFull, error.OutOfMemory => self.queuePlacement(session),
                    else => {
                        self.freeze(session, true);
                        session.savePatch(.{ .auto_tmm = false });
                    },
                };
                if (session.state == .queued and !session.placement_queued) self.starts_waiting = true;
            }
        }

        /// Add tags to a torrent. Tags are also registered in the global tag store.
        pub fn addTorrentTags(self: *Self, hash: []const u8, tag_names: []const u8) !void {
            self.mutex.lock();
            defer self.mutex.unlock();

            const session = try self.getLoaded(hash);

            var iter = std.mem.splitScalar(u8, tag_names, ',');
            while (iter.next()) |raw_tag| {
                const tag = std.mem.trim(u8, raw_tag, " \t\r\n");
                if (tag.len == 0) continue;

                // Register globally
                try self.tag_store.create(tag);
                self.saveShared(.{ .tag_saved = tag });

                // Check if torrent already has this tag
                var found = false;
                for (session.tags.items) |existing| {
                    if (std.mem.eql(u8, existing, tag)) {
                        found = true;
                        break;
                    }
                }
                if (!found) {
                    const owned = try self.allocator.dupe(u8, tag);
                    try session.tags.append(self.allocator, owned);
                }
            }
            session.rebuildTagsString();
            session.savePatch(.{ .tags = session.tags.items });
        }

        /// Give a torrent exactly these tags.
        pub fn setTorrentTags(self: *Self, hash: []const u8, tag_names: []const u8) !void {
            {
                self.mutex.lock();
                defer self.mutex.unlock();
                const session = try self.getLoaded(hash);
                for (session.tags.items) |tag| {
                    self.allocator.free(tag);
                }
                session.tags.clearRetainingCapacity();
                session.rebuildTagsString();
            }
            try self.addTorrentTags(hash, tag_names);
        }

        /// Remove tags from a torrent (does not remove from global tag store).
        pub fn removeTorrentTags(self: *Self, hash: []const u8, tag_names: []const u8) !void {
            self.mutex.lock();
            defer self.mutex.unlock();

            const session = try self.getLoaded(hash);

            var iter = std.mem.splitScalar(u8, tag_names, ',');
            while (iter.next()) |raw_tag| {
                const tag = std.mem.trim(u8, raw_tag, " ");
                if (tag.len == 0) continue;

                // Find and remove from torrent's tag list
                var i: usize = 0;
                while (i < session.tags.items.len) {
                    if (std.mem.eql(u8, session.tags.items[i], tag)) {
                        self.allocator.free(session.tags.items[i]);
                        _ = session.tags.swapRemove(i);
                        break;
                    }
                    i += 1;
                }
            }
            session.rebuildTagsString();
            session.savePatch(.{ .tags = session.tags.items });
        }

        /// Start an async file-move job. Returns the assigned job id
        /// immediately; the caller polls `getMoveJobProgress(id)` until
        /// the job is in a terminal state (`succeeded` / `failed` /
        /// `canceled`) and then calls `commitMoveJob(id)` to update the
        /// torrent's save_path and `forgetMoveJob(id)` to free the job
        /// record.
        ///
        /// Pauses the torrent before starting the move and unpauses it on
        /// terminal success.
        /// On failure or cancel, the torrent stays paused so the operator
        /// can investigate without spurious peer-wire activity.
        pub fn startMoveJob(self: *Self, hash: []const u8, new_path: []const u8) !MoveJobId {
            self.mutex.lock();
            defer self.mutex.unlock();

            const session = try self.getLoaded(hash);
            return self.startMoveJobLocked(session, new_path, .manual);
        }

        fn hasUnfinishedMove(self: *Self, session: *TorrentSession) bool {
            return session.move_target.len > 0 and !self.torrent_move_jobs.contains(session.info_hash_hex);
        }

        /// Do the rest of a move that did not end well.
        fn repeatMoveLocked(self: *Self, session: *TorrentSession, run: bool) !void {
            _ = try self.startMoveJobLocked(session, session.move_target, .recovery);
            if (session.error_message != null) session.savePatch(.{ .error_message = "" });
            session.clearError();
            session.commit_move = true;
            session.resume_after_move = run;
        }

        const MoveOrigin = enum { manual, recovery, completion, staging, policy };
        fn startMoveJobLocked(self: *Self, session: *TorrentSession, new_path: []const u8, origin: MoveOrigin) !MoveJobId {
            const purpose: torrent_store.MovePurpose = switch (origin) {
                .staging => .move_between_staging_roots,
                .recovery => session.move_purpose,
                else => .move_to_final,
            };
            try self.roots.validate(session.save_path);
            try self.roots.validate(new_path);
            if (session.move_split) try self.roots.validate(session.move_target);
            if (self.torrent_move_jobs.contains(session.info_hash_hex)) {
                return error.TorrentBusy;
            }
            if (self.relocating_torrents.contains(session.info_hash_hex)) {
                return error.TorrentBusy;
            }

            // The files are in use during a check, which cannot be stopped.
            if (session.state == .checking) return error.TorrentBusy;

            // Until the files of the last move are together again, a job could
            // not find them all.
            const back = session.move_split and std.mem.eql(u8, new_path, session.save_path);
            if (session.move_split and !back and !std.mem.eql(u8, new_path, session.move_target)) return error.MoveUnfinished;

            const old_path = try self.allocator.dupe(u8, session.save_path);
            errdefer self.allocator.free(old_path);

            // Allocate the job. Pre-validate path arguments before we
            // touch any session state so a bad request leaves no residue.
            if (!fs.path.isAbsolute(old_path)) return error.SrcPathNotAbsolute;
            if (!fs.path.isAbsolute(new_path)) return error.DstPathNotAbsolute;

            const id = self.next_move_job_id;
            self.next_move_job_id += 1;

            _ = self.shared_event_loop orelse return error.SharedEventLoopNotConfigured;

            var fallback_session: ?session_mod.Session = null;
            defer if (fallback_session) |loaded| loaded.deinit(self.allocator);

            const manifest_files_src = if (session.session) |loaded_session|
                loaded_session.manifest.files
            else blk: {
                fallback_session = try session_mod.Session.loadForSeeding(self.allocator, session.torrent_bytes, old_path);
                break :blk fallback_session.?.manifest.files;
            };

            try self.checkMoveOwnershipLocked(session, manifest_files_src, if (back) session.move_target else old_path, new_path);
            const alias_check = try self.scanMoveAliases(session, manifest_files_src, if (back) session.move_target else old_path, new_path);
            errdefer if (alias_check) |scan| scan.destroy(self.allocator);

            const manifest_files = try self.allocator.alloc(MoveJob.File, manifest_files_src.len);
            defer self.allocator.free(manifest_files);
            const extents = if (session.session) |*loaded| loaded.layout.files else &.{};
            for (manifest_files) |*file| file.ranges = null;
            defer for (manifest_files) |file| if (file.ranges) |ranges| self.allocator.free(ranges);
            for (manifest_files_src, 0..) |file, index| {
                manifest_files[index] = .{
                    .ranges = try session.rangesInUse(self.allocator, index),
                    .relative_path = file.relative_path,
                    .length = file.length,
                    .needed = session.files_created and index < extents.len and session.hasFinishedPieceIn(extents[index]),
                };
            }

            const target = try self.allocator.dupe(u8, if (back) session.move_target else new_path);
            errdefer self.allocator.free(target);
            // After hand-off MoveJob owns its own copies of the paths.
            const job = try MoveJob.createForFiles(self.allocator, id, if (back) target else old_path, new_path, manifest_files);
            job.path_op.roots = self.roots;
            errdefer job.destroy();
            job.back = back;
            job.split.store(session.move_split, .release);
            job.previous_torrent_id = session.torrent_id_in_shared orelse session.last_detached_torrent_id;

            try self.move_jobs.put(id, job);
            errdefer _ = self.move_jobs.remove(id);
            try self.torrent_move_jobs.put(session.info_hash_hex, id);
            errdefer _ = self.torrent_move_jobs.remove(session.info_hash_hex);
            if (alias_check) |scan| try self.move_alias_preflights.put(self.allocator, id, .{ .hash = session.info_hash_hex, .scan = scan });
            errdefer _ = self.move_alias_preflights.remove(id);

            // Files that are at the new place already when the daemon dies would
            // be lost to the torrent, so the plan must be on the disk first.
            const ticket: ?writer_mod.Ticket = if (self.store_writer) |writer| blk: {
                try self.moves_saved_first.ensureUnusedCapacity(1);
                break :blk try writer.submit(.{ .update = .{
                    .info_hash = session.info_hash,
                    .patch = .{ .move_target = target, .move_purpose = purpose, .auto_tmm = if (origin == .manual) false else null },
                } });
            } else null;

            // Pause the torrent so the move doesn't race ongoing writes.
            const was_active = session.state == .downloading or session.state == .seeding;
            if (was_active) session.pause();
            // An error may have stopped it, and not the user.
            session.resume_after_move = was_active or (session.move_split and !session.stopped_by_user);
            session.commit_move = false;
            session.recheck_after_move = false;

            // Start on the shared event loop. No completion callback —
            // clients poll for the terminal state and then call commitMoveJob
            // to apply the save-path update synchronously under the
            // SessionManager mutex.
            if (ticket) |saved_first|
                self.moves_saved_first.putAssumeCapacity(id, saved_first)
            else if (alias_check == null)
                try job.startOnEventLoop(null, null);

            if (session.move_target.len > 0) self.allocator.free(session.move_target);
            session.move_target = target;
            session.move_purpose = purpose;
            if (origin == .manual) self.freeze(session, false);
            // The temporary `old_path` was duped into the job; free our copy.
            self.allocator.free(old_path);
            return id;
        }

        fn checkMoveOwnershipLocked(self: *Self, session: *const TorrentSession, files: []const manifest_mod.Manifest.File, source: []const u8, destination: []const u8) !void {
            if (files.len == 0) return;
            var buffer: [4 * fs.max_path_bytes]u8 = undefined;
            var scratch: std.heap.FixedBufferAllocator = .init(&buffer);
            const from = try topOf(scratch.allocator(), source, files[0].relative_path);
            const to = try topOf(scratch.allocator(), destination, files[0].relative_path);
            var owners = try self.collectFileClaimsLocked(&.{ from, to }, false);
            defer owners.deinit();
            const owner: file_owners.Owner = .of(session);
            for (files) |file| {
                if (try owners.mayBelongToAnother(owner, source, file.relative_path)) return error.SharedMoveSource;
                if (try owners.mayBelongToAnother(owner, destination, file.relative_path)) return error.SharedMoveDestination;
            }
        }

        fn scanMoveAliases(self: *Self, session: *const TorrentSession, files: anytype, source: []const u8, destination: []const u8) !?*file_owners.AliasScan {
            if (files.len == 0 or self.sessions.count() < 2) return null;
            var arena: std.heap.ArenaAllocator = .init(self.allocator);
            defer arena.deinit();
            var candidates: file_owners.Candidates = .{ .allocator = arena.allocator() };
            for (files) |file| {
                try candidates.add(source, file.relative_path);
                try candidates.add(destination, file.relative_path);
            }
            var other = try self.collectFileClaimsLocked(&.{}, false);
            defer other.deinit();
            if (session.session) |*loaded| {
                const roots = ownershipRoots(session);
                for (roots[0..3]) |root| {
                    if (root.len > 0) other.removeFiles(.of(session), root, loaded.manifest.files);
                }
            }
            return candidates.scanWithin(self.allocator, &other, self.roots);
        }

        /// Move a torrent to `new_path`, as qBittorrent's setLocation does:
        /// start the job and return. `tickMoveJobs` applies the new path when
        /// the job ends.
        pub fn setLocation(self: *Self, hash: []const u8, new_path: []const u8) !void {
            try self.roots.validate(new_path);
            {
                self.mutex.lock();
                defer self.mutex.unlock();
                const session = try self.getLoaded(hash);
                if (!fs.path.isAbsolute(new_path)) return error.DstPathNotAbsolute;
                if (session.final_path.len > 0 and session.move_target.len == 0) {
                    if (session.state == .checking or session.staging_saved_first != null)
                        return error.TorrentBusy;
                    if (!preferences.validPath(new_path)) return error.InvalidSavePath;
                    const path = try fs.path.resolve(self.allocator, &.{new_path});
                    const same = std.mem.eql(u8, session.save_path, path);
                    self.allocator.free(session.final_path);
                    session.final_path = if (same) "" else path;
                    if (same) self.allocator.free(path);
                    self.freeze(session, false);
                    session.savePatch(.{ .final_path = session.final_path, .auto_tmm = false });
                    return;
                }
                if (std.mem.eql(u8, session.save_path, new_path) and !(session.move_split and self.hasUnfinishedMove(session))) {
                    if (!self.torrent_move_jobs.contains(session.info_hash_hex)) session.forgetMove();
                    self.freeze(session, false);
                    session.savePatch(.{ .auto_tmm = false });
                    return;
                }
                if (session.torrent_bytes.len == 0) {
                    // A magnet link without metadata has no files yet.
                    const path = try self.allocator.dupe(u8, new_path);
                    self.allocator.free(session.save_path);
                    session.save_path = path;
                    self.freeze(session, false);
                    session.savePatch(.{ .save_path = path, .auto_tmm = false });
                    return;
                }
            }
            _ = try self.startMoveJob(hash, new_path);

            self.mutex.lock();
            defer self.mutex.unlock();
            const session = self.sessions.get(hash) orelse return error.TorrentNotFound;
            session.commit_move = true;
        }

        /// Snapshot a job's current progress. Returns
        /// `error.JobNotFound` if the id is unknown.
        pub fn getMoveJobProgress(self: *Self, id: MoveJobId) !MoveJobProgress {
            self.mutex.lock();
            defer self.mutex.unlock();
            const job = self.move_jobs.get(id) orelse return error.JobNotFound;
            return job.progress();
        }

        /// Request cancellation of a running job. Idempotent. Returns
        /// `error.JobNotFound` if the id is unknown.
        pub fn cancelMoveJob(self: *Self, id: MoveJobId) !void {
            self.mutex.lock();
            defer self.mutex.unlock();
            const job = self.move_jobs.get(id) orelse return error.JobNotFound;
            job.requestCancel();
        }

        /// Apply the destination path to the torrent's `save_path` and
        /// unpause the session if it was active before the move. Caller must
        /// only invoke this after the job reaches `.succeeded`. Returns
        /// `error.JobNotFound`, `error.JobNotFinished`, `error.FilesMissing`, or
        /// `error.TorrentNotFound`.
        pub fn commitMoveJob(self: *Self, id: MoveJobId) !void {
            self.mutex.lock();
            defer self.mutex.unlock();
            const job = self.move_jobs.get(id) orelse return error.JobNotFound;
            const p = job.progress();
            if (p.state != .succeeded) return error.JobNotFinished;

            // Find the torrent that this job was for. We don't keep a
            // direct back-pointer on the job (it's intentionally
            // ignorant of session ownership); look it up by reverse-
            // mapping torrent_move_jobs.
            var iter = self.torrent_move_jobs.iterator();
            while (iter.next()) |entry| {
                if (entry.value_ptr.* == id) {
                    const hash = entry.key_ptr.*;
                    const session = self.sessions.get(hash[0..]) orelse return error.TorrentNotFound;
                    if (countMissingFiles(session, job) > 0) return error.FilesMissing;
                    const staging = session.move_purpose == .move_between_staging_roots or (job.back and session.final_path.len > 0);
                    // Commit only the move we actually made. An edit during
                    // the move can point at files claimed by another torrent.
                    // Reconcile that edit with normal ownership checks below.
                    const final = if (session.final_path.len > 0) session.final_path else session.save_path;
                    const keep_final = staging and !std.mem.eql(u8, final, job.dst_root);
                    const download = if (staging) job.dst_root else session.download_path;
                    self.suspect_files.move(session.info_hash, session.save_path, job.dst_root, job.files[0].relative_path);
                    try self.replacePlacement(session, job.dst_root, download, if (keep_final) final else "");
                    // The error was about the old place. The torrent stays
                    // stopped, and a recheck that it needs is still noted.
                    session.clearError();
                    session.savePatch(.{
                        .save_path = session.save_path,
                        .download_path = session.download_path,
                        .final_path = session.final_path,
                        .move_target = "",
                        .move_purpose = .move_to_final,
                        .error_message = "",
                    });

                    _ = self.torrent_move_jobs.remove(hash);
                    session.commit_move = false;
                    session.clearMove();
                    if (session.auto_tmm) self.queuePlacement(session);
                    if (session.recheck_after_move)
                        self.recheckFromStart(session, !session.resume_after_move)
                    else if (session.resume_after_move) self.startSessionLocked(session, session.force_start);
                    session.recheck_after_move = false;
                    session.resume_after_move = false;
                    return;
                }
            }
            return error.TorrentNotFound;
        }

        /// Files that the torrent needs, and that are neither at the old place
        /// nor at the new one. A move skips a missing file, because a torrent
        /// need not have all of them.
        fn countMissingFiles(session: *TorrentSession, job: *MoveJob) usize {
            if (!session.files_created) return 0;
            const loaded = &(session.session orelse return 0);
            var missing: usize = 0;
            var needed: usize = 0;
            for (job.files, 0..) |file, index| {
                if (!file.missing) continue;
                missing += 1;
                if (index < loaded.layout.files.len and session.hasFinishedPieceIn(loaded.layout.files[index])) needed += 1;
            }
            return if (missing == job.files.len) missing else needed;
        }

        /// Free a finished job's bookkeeping. Returns `error.JobNotFound`
        /// if the id is unknown, or `error.JobStillRunning` if the worker
        /// thread hasn't exited yet (caller should `cancelMoveJob` first).
        pub fn forgetMoveJob(self: *Self, id: MoveJobId) !void {
            self.mutex.lock();
            defer self.mutex.unlock();
            const job = self.move_jobs.get(id) orelse return error.JobNotFound;
            const p = job.progress();
            if (p.state == .running or p.state == .created) return error.JobStillRunning;
            // Drop the reverse mapping if it still points here.
            var iter = self.torrent_move_jobs.iterator();
            while (iter.next()) |entry| {
                if (entry.value_ptr.* == id) {
                    const hash = entry.key_ptr.*;
                    _ = self.torrent_move_jobs.remove(hash);
                    if (self.sessions.get(&hash)) |session| {
                        if (p.state == .succeeded) session.forgetMove() else noteFailedMove(session, job);
                    }
                    break;
                }
            }
            _ = self.move_jobs.remove(id);
            _ = self.moves_saved_first.remove(id);
            job.destroy();
        }

        pub fn hasActiveMoveJobs(self: *Self) bool {
            self.mutex.lock();
            defer self.mutex.unlock();
            if (self.placement_count != 0) return true;
            var iter = self.move_jobs.iterator();
            while (iter.next()) |entry| {
                if (entry.value_ptr.*.isEventLoopRunning()) return true;
            }
            return self.moves_saved_first.count() > 0;
        }

        fn attachStoreWaker(self: *Self, el: *EventLoop) void {
            // `SimIO.waker` mutates a non-atomic flag on the loop thread; only
            // attach real cross-thread backend wakers to the SQLite writer thread.
            if (comptime IO == @import("../io/sim_io.zig").SimIO) return;
            const writer = self.store_writer orelse return;
            if (!writer.hasWaker()) writer.setWaker(el.io.waker());
        }

        pub fn tickMoveJobs(self: *Self) void {
            const el = self.shared_event_loop orelse return;
            self.attachStoreWaker(el);
            self.tickActiveMoveJobs(el);
            while (self.takeFinishedMove()) |id| {
                self.commitMoveJob(id) catch |err| {
                    const p = self.getMoveJobProgress(id) catch continue;
                    log.warn("move job failed", .{
                        .job_id = id,
                        .state = @tagName(p.state),
                        .files_done = p.files_done,
                        .files_total = p.total_files,
                        .reason = p.error_message orelse @errorName(err),
                    });
                    self.endMoveJob(id);
                };
                self.forgetMoveJob(id) catch |err| {
                    log.err("cannot forget move job", .{ .job_id = id, .reason = err });
                };
            }
            self.tickPlacements();
        }

        /// Keep the target if files may be there or are missing.
        fn noteFailedMove(session: *TorrentSession, job: *MoveJob) void {
            if (job.split.load(.acquire)) {
                session.move_split = true;
            } else if (countMissingFiles(session, job) == 0) session.forgetMove();
        }

        /// Resume the torrent of a job that moved nothing. Otherwise the torrent
        /// gets an error, because it would download the moved files again. The
        /// target stays saved, and a resume repeats the move.
        fn endMoveJob(self: *Self, id: MoveJobId) void {
            self.mutex.lock();
            defer self.mutex.unlock();
            var iter = self.torrent_move_jobs.iterator();
            while (iter.next()) |entry| {
                if (entry.value_ptr.* != id) continue;
                const hash = entry.key_ptr.*;
                _ = self.torrent_move_jobs.remove(hash);
                const session = self.sessions.get(&hash) orelse return;
                const job = self.move_jobs.get(id) orelse return;
                const p = job.progress();
                noteFailedMove(session, job);
                const recheck = session.recheck_after_move;
                session.recheck_after_move = false;
                const missing = countMissingFiles(session, job);
                if (missing > 0 and recheck) {
                    // The files are not coming back. Start with what is there.
                    self.recheckFromStart(session, !session.resume_after_move);
                    session.resume_after_move = false;
                    return;
                }
                if (missing > 0) {
                    // The disk may be there at the next try.
                    session.resume_after_move = false;
                    session.setError("{d} files are neither in {s} nor in {s}. If a disk is missing, connect it and resume the torrent. A recheck downloads them again", .{
                        missing, job.src_root, job.dst_root,
                    });
                    return;
                }
                if (session.move_split) {
                    session.resume_after_move = false;
                    session.setError("the move to {s} stopped after {d} of {d} files: {s}. Resume the torrent to move the rest, or move it to {s} to undo it", .{
                        session.move_target, p.files_done, p.total_files, p.error_message orelse @tagName(p.state), session.save_path,
                    });
                    session.savePatch(.{ .error_message = session.error_message orelse "a move failed" });
                    return;
                }
                if (!job.policy_move and session.final_path.len > 0 and std.mem.eql(u8, session.final_path, job.dst_root)) {
                    session.resume_after_move = false;
                    session.setError("the completed files stay in {s}: could not move to {s}: {s}", .{
                        session.save_path, job.dst_root, p.error_message orelse @tagName(p.state),
                    });
                    session.savePatch(.{ .error_message = session.error_message orelse "completion move failed" });
                    return;
                }
                if (job.policy_move and session.auto_tmm) {
                    self.freeze(session, true);
                    session.savePatch(.{ .auto_tmm = false });
                } else if (!job.policy_move and job.destinationCollision()) {
                    session.resume_after_move = false;
                    noteMoveCollision(session, job);
                    return;
                }
                if (session.resume_after_move) self.startSessionLocked(session, session.force_start);
                session.resume_after_move = false;
                return;
            }
        }

        /// One finished job from `setLocation`, or null. The flag is cleared, so
        /// that each job is returned once.
        fn takeFinishedMove(self: *Self) ?MoveJobId {
            self.mutex.lock();
            defer self.mutex.unlock();
            var iter = self.torrent_move_jobs.iterator();
            while (iter.next()) |entry| {
                const session = self.sessions.get(entry.key_ptr) orelse continue;
                if (!session.commit_move) continue;
                const job = self.move_jobs.get(entry.value_ptr.*) orelse continue;
                switch (job.progress().state) {
                    .created, .running => continue,
                    .succeeded, .failed, .canceled => {},
                }
                session.commit_move = false;
                return entry.value_ptr.*;
            }
            return null;
        }

        fn tickActiveMoveJobs(self: *Self, el: *EventLoop) void {
            self.mutex.lock();
            defer self.mutex.unlock();

            // Scheduling policy: every active MoveJob gets one state-machine
            // tick per daemon loop pass. MoveJob itself limits a tick to at
            // most one completed result and one newly-submitted IO op, so
            // several moves make round-robin progress without a separate
            // global relocation queue.
            var iter = self.move_jobs.iterator();
            while (iter.next()) |entry| {
                const job = entry.value_ptr.*;
                if (job.previous_torrent_id) |torrent_id| {
                    if (el.hasFileChangesInFlight(torrent_id)) continue;
                    job.previous_torrent_id = null;
                }
                self.startSavedMove(entry.key_ptr.*, job);
                job.tickOnEventLoop(&el.io);
            }

            // A client that started a job itself sees how it ended. The torrent
            // is free for the next try. `endMoveJob` handles the others.
            while (self.takeFailedMove()) |hash| {
                const id = self.torrent_move_jobs.fetchRemove(hash).?.value;
                const session = self.sessions.get(&hash).?;
                const job = self.move_jobs.get(id).?;
                noteFailedMove(session, job);
                if (job.destinationCollision()) noteMoveCollision(session, job);
                session.resume_after_move = false;
            }
        }

        fn noteMoveCollision(session: *TorrentSession, job: *MoveJob) void {
            session.setError("could not move files to {s}: {s}", .{
                job.dst_root, job.progress().error_message orelse "destination already exists",
            });
            session.savePatch(.{ .error_message = session.error_message orelse "destination already exists" });
        }

        fn takeFailedMove(self: *Self) ?[40]u8 {
            var iter = self.torrent_move_jobs.iterator();
            while (iter.next()) |entry| {
                const session = self.sessions.get(entry.key_ptr) orelse continue;
                if (session.commit_move) continue;
                const job = self.move_jobs.get(entry.value_ptr.*) orelse continue;
                const state = job.progress().state;
                if (state == .failed or state == .canceled) return entry.key_ptr.*;
            }
            return null;
        }

        fn startSavedMove(self: *Self, id: MoveJobId, job: *MoveJob) void {
            if (job.progress().state != .created) return;
            if (self.moves_saved_first.get(id)) |ticket| switch (self.store_writer.?.status(ticket)) {
                .waiting => return,
                .saved => {},
                // A cancelled job moves nothing, and the torrent goes on.
                .rejected => job.requestCancel(),
            };
            if (self.move_alias_preflights.getPtr(id)) |preflight| {
                const proceed = self.checkMoveAliases(job, preflight) catch |err| {
                    job.refuseOwnership(err);
                    preflight.scan.destroy(self.allocator);
                    _ = self.move_alias_preflights.remove(id);
                    _ = self.moves_saved_first.remove(id);
                    return;
                };
                if (!proceed) return;
                preflight.scan.destroy(self.allocator);
                _ = self.move_alias_preflights.remove(id);
            }
            // Without memory it starts at a later pass.
            job.startOnEventLoop(null, null) catch return;
            _ = self.moves_saved_first.remove(id);
        }

        fn checkMoveAliases(self: *Self, job: *const MoveJob, preflight: *MoveAliasPreflight) !bool {
            const scan = preflight.scan;
            const el = self.shared_event_loop orelse unreachable;
            scan.tick(&el.io);
            if (!scan.done()) return false;
            if (scan.failure) |err| return err;
            const session = self.sessions.get(&preflight.hash) orelse return error.TorrentNotFound;
            if (try self.scanMoveAliases(session, job.files, job.src_root, job.dst_root)) |latest| {
                if (!scan.covers(latest)) {
                    scan.destroy(self.allocator);
                    preflight.scan = latest;
                    return false;
                }
                latest.destroy(self.allocator);
            }
            var owners = try self.collectCanonicalClaimsLocked(&.{}, false, scan);
            defer owners.deinit();
            const owner: file_owners.Owner = .of(session);
            for (job.files) |file| {
                if (try owners.mayBelongToAnother(owner, job.src_root, file.relative_path)) return error.SharedMoveSource;
                if (try owners.mayBelongToAnother(owner, job.dst_root, file.relative_path)) return error.SharedMoveDestination;
            }
            return true;
        }

        pub fn hasActiveDeleteJobs(self: *Self) bool {
            self.mutex.lock();
            defer self.mutex.unlock();
            if (self.pending_alias_removals.items.len > 0) return true;
            var iter = self.delete_jobs.iterator();
            while (iter.next()) |entry| {
                if (entry.value_ptr.job.progress().state == .created) return true;
                if (entry.value_ptr.job.isEventLoopRunning()) return true;
            }
            return false;
        }

        pub fn tickDeleteJobs(self: *Self) void {
            self.tickAliasRemovals();
            self.mutex.lock();
            defer self.mutex.unlock();
            const el = self.shared_event_loop orelse return;
            self.attachStoreWaker(el);

            var terminal_ids = std.ArrayList(DeleteJobId).empty;
            defer terminal_ids.deinit(self.allocator);

            var waiting = std.ArrayList(DeleteJobId).empty;
            defer waiting.deinit(self.allocator);
            var iter = self.delete_jobs.iterator();
            while (iter.next()) |entry| {
                const job = entry.value_ptr.job;
                if (job.progress().state == .created) {
                    waiting.append(self.allocator, entry.key_ptr.*) catch {};
                    continue;
                }
                job.tickOnEventLoop(&el.io);
                const p = job.progress();
                if (isTerminalDeleteJobState(p.state) and !job.hasPendingEventLoopIo()) {
                    terminal_ids.append(self.allocator, entry.key_ptr.*) catch continue;
                }
            }

            for (waiting.items) |id| {
                self.startDeletionLocked(id);
                if (self.delete_jobs.get(id)) |deletion| {
                    if (deletion.job.isEventLoopRunning()) {
                        deletion.job.tickOnEventLoop(&el.io);
                        const p = deletion.job.progress();
                        if (isTerminalDeleteJobState(p.state) and !deletion.job.hasPendingEventLoopIo()) {
                            terminal_ids.append(self.allocator, id) catch {};
                        }
                    }
                }
            }
            for (terminal_ids.items) |id| {
                const p = self.delete_jobs.get(id).?.job.progress();
                if (p.errors_seen > 0) {
                    log.warn("delete job completed with cleanup errors", .{
                        .job_id = id,
                        .errors = p.errors_seen,
                        .reason = p.error_message orelse "unknown",
                    });
                } else if (p.state != .succeeded) {
                    log.warn("delete job ended", .{ .job_id = id, .state = @tagName(p.state) });
                }
                const deletion = self.delete_jobs.get(id).?;
                if (deletion.files_expected and p.files_missing == p.total_files) {
                    log.warn("removed torrent files missing, retrying deletion on next start", .{
                        .info_hash = std.fmt.bytesToHex(deletion.info_hash, .lower),
                        .path = deletion.job.root,
                    });
                } else {
                    // A file that could not be deleted now would not be later either.
                    self.saveShared(.{ .deletion_done = .{ .info_hash = deletion.info_hash, .save_path = deletion.job.root } });
                    if (deletion.job.all_regular_files and p.errors_seen == 0 and p.state == .succeeded)
                        self.suspect_files.forget(deletion.info_hash, deletion.job.root, deletion.job.files[0].relative_path);
                }
                self.dropDeletionLocked(id);
            }
        }

        fn isTerminalDeleteJobState(state: DeleteJobState) bool {
            return switch (state) {
                .succeeded, .failed, .canceled => true,
                .created, .running => false,
            };
        }

        pub fn count(self: *Self) usize {
            self.mutex.lock();
            defer self.mutex.unlock();
            return self.sessions.count();
        }

        /// Torrents that stopped with an error. A single pass over session
        /// states, without building statistics or hashing pieces.
        pub fn countErrorTorrents(self: *Self) usize {
            self.mutex.lock();
            defer self.mutex.unlock();
            var failures: usize = 0;
            var iter = self.sessions.valueIterator();
            while (iter.next()) |session| {
                if (session.*.state == .@"error") failures += 1;
            }
            return failures;
        }

        /// The DNS resolver answering lookups in this build and runtime mode.
        pub fn dnsBackend(self: *const Self) dns_mod.Backend {
            if (comptime !dns_mod.uses_cares) return .threadpool;
            if (self.tracker_executor) |executor| return executor.dns_resolver.activeBackend();
            return dns_mod.backendFor(self.dns_mode, if (self.shared_event_loop) |el| &el.source else null, false);
        }

        /// Set per-torrent download speed limit (bytes/sec). 0 = unlimited.
        /// Persists to SQLite so the limit survives daemon restarts.
        pub fn setTorrentDlLimit(self: *Self, hash: []const u8, limit: u64) !void {
            self.mutex.lock();
            defer self.mutex.unlock();

            const session = try self.getLoaded(hash);
            session.dl_limit = limit;

            // Apply to event loop if running
            if (self.shared_event_loop) |el| {
                if (session.torrent_id_in_shared) |tid| {
                    el.setTorrentDlLimit(tid, limit);
                }
            }

            session.savePatch(.{ .dl_limit = limit });
        }

        /// Set per-torrent upload speed limit (bytes/sec). 0 = unlimited.
        /// Persists to SQLite so the limit survives daemon restarts.
        pub fn setTorrentUlLimit(self: *Self, hash: []const u8, limit: u64) !void {
            self.mutex.lock();
            defer self.mutex.unlock();

            const session = try self.getLoaded(hash);
            session.ul_limit = limit;

            // Apply to event loop if running
            if (self.shared_event_loop) |el| {
                if (session.torrent_id_in_shared) |tid| {
                    el.setTorrentUlLimit(tid, limit);
                }
            }

            session.savePatch(.{ .ul_limit = limit });
        }

        // ── Share limit management ─────────────────────────────

        /// Set per-torrent share limits. `null` action keeps the current
        /// per-torrent action.
        /// ratio_limit: -2 = use global, -1 = no limit, >=0 = specific ratio.
        /// seeding_time_limit: -2 = use global, -1 = no limit, >=0 = minutes.
        /// inactive_seeding_time_limit: -2 = use global, -1 = no limit, >=0 = minutes.
        pub fn setShareLimits(
            self: *Self,
            hash: []const u8,
            ratio_limit: f64,
            seeding_time_limit: i64,
            inactive_seeding_time_limit: i64,
            share_limit_action: ?ShareLimitAction,
        ) !void {
            self.mutex.lock();
            defer self.mutex.unlock();

            const session = try self.getLoaded(hash);
            session.ratio_limit = ratio_limit;
            session.seeding_time_limit = seeding_time_limit;
            session.inactive_seeding_time_limit = inactive_seeding_time_limit;
            if (share_limit_action) |action| session.share_limit_action = action;

            session.savePatch(.{
                .ratio_limit = ratio_limit,
                .seeding_time_limit = seeding_time_limit,
                .inactive_seeding_time_limit = inactive_seeding_time_limit,
                .share_limit_action = share_limit_action,
            });
        }

        /// Check all seeding torrents against share ratio, seeding time and
        /// inactive seeding time limits. Stops, removes, or enables super-seeding
        /// as their effective action says.
        /// The main loop calls this in each pass, and it visits a torrent every 30
        /// seconds.
        /// Returns the number of torrents acted upon.
        pub fn checkShareLimits(self: *Self) u32 {
            self.mutex.lock();

            // Collect hashes of torrents that need action (we can't modify sessions
            // map while iterating, and pauseTorrent/removeTorrent need to lock mutex).
            var to_stop: [64][40]u8 = undefined;
            var to_remove: [64][40]u8 = undefined;
            var to_remove_with_content: [64][40]u8 = undefined;
            var to_super_seed: [64][40]u8 = undefined;
            var stop_count: u32 = 0;
            var remove_count: u32 = 0;
            var remove_with_content_count: u32 = 0;
            var super_seed_count: u32 = 0;

            var budget = self.share_limit_scan.begin(self.sessions.count(), self.nowMs());
            while (budget > 0) : (budget -= 1) {
                const session = self.share_limit_scan.next(&self.sessions) orelse break;
                if (session.state == .seeding) session.observeUpload();
                if (session.state != .seeding or session.final_path.len > 0 or session.is_unloadable) continue;
                if (self.effectiveRatioLimit(session) < 0 and
                    self.effectiveSeedingTimeLimit(session) < 0 and
                    self.effectiveInactiveSeedingTimeLimit(session) < 0) continue;

                const stats = session.getStats();
                const act = self.checkTorrentShareLimit(session, stats);
                switch (act) {
                    .none => {},
                    .stop => if (stop_count < to_stop.len) {
                        to_stop[stop_count] = stats.info_hash_hex;
                        stop_count += 1;
                    },
                    .remove => if (remove_count < to_remove.len) {
                        to_remove[remove_count] = stats.info_hash_hex;
                        remove_count += 1;
                    },
                    .remove_with_content => if (remove_with_content_count < to_remove_with_content.len) {
                        to_remove_with_content[remove_with_content_count] = stats.info_hash_hex;
                        remove_with_content_count += 1;
                    },
                    .enable_super_seeding => if (super_seed_count < to_super_seed.len) {
                        to_super_seed[super_seed_count] = stats.info_hash_hex;
                        super_seed_count += 1;
                    },
                }
            }

            self.mutex.unlock();

            // Apply actions outside the lock
            var acted: u32 = 0;
            for (to_stop[0..stop_count]) |*hash_hex| {
                self.pauseTorrent(hash_hex) catch continue;
                log.info("paused torrent at share limit", .{ .info_hash = hash_hex });
                acted += 1;
            }
            for (to_remove[0..remove_count]) |*hash_hex| {
                self.removeTorrent(hash_hex) catch continue;
                log.info("removed torrent at share limit", .{ .info_hash = hash_hex });
                acted += 1;
            }
            for (to_remove_with_content[0..remove_with_content_count]) |*hash_hex| {
                self.removeTorrentEx(hash_hex, true) catch continue;
                log.info("removed torrent and its content at share limit", .{ .info_hash = hash_hex });
                acted += 1;
            }
            for (to_super_seed[0..super_seed_count]) |*hash_hex| {
                self.setSuperSeeding(hash_hex, true) catch continue;
                log.info("enabled super-seeding at share limit", .{ .info_hash = hash_hex });
                acted += 1;
            }

            return acted;
        }

        /// The torrent's own ratio limit, or else the global one. -1 for none.
        fn effectiveRatioLimit(self: *const Self, session: *const TorrentSession) f64 {
            if (session.ratio_limit != -2) return @max(session.ratio_limit, -1);
            return if (self.max_ratio_enabled) @max(self.max_ratio, -1) else -1;
        }

        /// The same for the seeding time, in minutes.
        fn effectiveSeedingTimeLimit(self: *const Self, session: *const TorrentSession) i64 {
            if (session.seeding_time_limit != -2) return @max(session.seeding_time_limit, -1);
            return if (self.max_seeding_time_enabled) @max(self.max_seeding_time, -1) else -1;
        }

        /// The same for inactive seeding time, in minutes.
        fn effectiveInactiveSeedingTimeLimit(self: *const Self, session: *const TorrentSession) i64 {
            if (session.inactive_seeding_time_limit != -2) return @max(session.inactive_seeding_time_limit, -1);
            return if (self.max_inactive_seeding_time_enabled) @max(self.max_inactive_seeding_time, -1) else -1;
        }

        fn effectiveShareLimitAction(self: *const Self, session: *const TorrentSession) ShareLimitAction {
            if (session.share_limit_action != .default) return session.share_limit_action;
            return ShareLimitAction.fromGlobal(self.max_ratio_act);
        }

        const ShareLimitOutcome = enum { none, stop, remove, remove_with_content, enable_super_seeding };

        /// Determine what action (if any) should be taken for a single torrent
        /// based on its effective share limits.
        fn checkTorrentShareLimit(self: *const Self, session: *const TorrentSession, stats: Stats) ShareLimitOutcome {
            // Forced seeds still accrue time, but qBittorrent exempts them
            // from automatic actions until force start is turned off.
            if (session.force_start) return .none;
            const effective_ratio = self.effectiveRatioLimit(session);
            const effective_seeding_time = self.effectiveSeedingTimeLimit(session);
            const effective_inactive_seeding_time = self.effectiveInactiveSeedingTimeLimit(session);

            const reached =
                (effective_ratio >= 0.0 and (stats.ratio == -1.0 or stats.ratio >= effective_ratio)) or
                (effective_seeding_time >= 0 and @divTrunc(stats.seeding_time, std.time.s_per_min) >= effective_seeding_time) or
                (effective_inactive_seeding_time >= 0 and @divTrunc(stats.inactive_seeding_time, std.time.s_per_min) >= effective_inactive_seeding_time);
            if (!reached) return .none;

            return switch (self.effectiveShareLimitAction(session)) {
                .default, .stop => .stop,
                .remove => .remove,
                .remove_with_content => .remove_with_content,
                .enable_super_seeding => if (session.super_seeding) .none else .enable_super_seeding,
            };
        }

        /// Let the sessions go on: those that are starting as soon as possible, and with
        /// many torrents the others about once a second. Returns whether there is a
        /// new seed.
        pub fn tickSessions(self: *Self) bool {
            self.mutex.lock();
            defer self.mutex.unlock();
            self.saveNewBans();
            var new_seed = false;
            var completing_move = false;
            var i = self.busy_next;
            defer self.busy_next = i;
            for (0..@min(self.busy.count(), busy_walk_part)) |_| {
                i = @min(i, self.busy.count());
                if (i == 0) i = self.busy.count();
                if (i == 0) break;
                i -= 1;
                self.busy_steps += 1;
                const session = self.sessions.get(&self.busy.keys()[i]) orelse {
                    self.busy.swapRemoveAt(i);
                    continue;
                };
                if (self.stepSession(session, &completing_move)) new_seed = true;
                if (!isBusy(session)) self.busy.swapRemoveAt(i);
            }

            // Disk failures and completed downloads asked to be stepped at
            // once, even when the periodic scan waits a second.
            if (self.shared_event_loop) |el| {
                while (el.urgent_torrents.pop()) |torrent_id| {
                    const tc = el.getTorrentContext(torrent_id) orelse continue;
                    const hex = std.fmt.bytesToHex(tc.info_hash, .lower);
                    const session = blk: {
                        if (self.sessions.get(&hex)) |candidate| {
                            if (candidate.torrent_id_in_shared == torrent_id) break :blk candidate;
                        }
                        const v2 = tc.info_hash_v2 orelse continue;
                        const v2_hex = std.fmt.bytesToHex(v2, .lower);
                        if (self.sessions.get(&v2_hex)) |candidate| {
                            if (candidate.torrent_id_in_shared == torrent_id) break :blk candidate;
                        }
                        continue;
                    };
                    if (self.stepSession(session, &completing_move)) new_seed = true;
                    if (isBusy(session)) self.noteBusy(session);
                }
            }

            const total = self.sessions.count();
            self.step_scan.period_ms = if (total <= SessionScan.per_pass_max) 0 else std.time.ms_per_s;
            var budget = self.step_scan.begin(total, self.nowMs());
            while (budget > 0) : (budget -= 1) {
                const session = self.step_scan.next(&self.sessions) orelse break;
                if (self.busy.contains(session.info_hash_hex)) continue;
                if (self.stepSession(session, &completing_move)) new_seed = true;
                if (isBusy(session)) self.noteBusy(session);
            }
            return new_seed;
        }

        fn stepSession(self: *Self, session: *TorrentSession, completing_move: *bool) bool {
            self.step_steps += 1;
            session.advance();
            _ = session.checkSeedTransition();
            session.observeUpload();
            if (session.state == .seeding and session.final_path.len > 0) {
                if (session.placement_queued or completing_move.* or self.restoring.count() > 0) return false;
                completing_move.* = true;
                _ = self.startMoveJobLocked(session, session.final_path, .completion) catch |err| {
                    session.pause();
                    session.setError("could not move the completed files to {s}: {t}", .{ session.final_path, err });
                    session.savePatch(.{ .error_message = session.error_message orelse "completion move failed" });
                    return false;
                };
                session.commit_move = true;
                return true;
            }
            return session.pending_seed_setup and session.integrateSeedIntoEventLoop();
        }

        fn isBusy(session: *const TorrentSession) bool {
            return session.state == .checking or session.state == .metadata_fetching or session.pending_seed_setup;
        }

        fn nowMs(self: *const Self) i64 {
            const el = self.shared_event_loop orelse return Clock.realClock().nowMs();
            return el.clock.nowMs();
        }

        /// Save progress, refresh announces that are due, and scrape. The main
        /// loop calls this in each pass, and it visits a torrent every 5 seconds.
        /// Torrents that started together are due together, so those above the
        /// limit wait for their next visit.
        pub fn tickActiveSessions(self: *Self) void {
            self.mutex.lock();
            defer self.mutex.unlock();
            const writer = self.store_writer;
            if (writer) |w| w.beginBatch();
            defer {
                if (writer) |w| w.endBatch();
            }
            var requests: u32 = 0;
            var budget = self.active_scan.begin(self.sessions.count(), self.nowMs());
            while (budget > 0) : (budget -= 1) {
                const session = self.active_scan.next(&self.sessions) orelse break;
                // Also a magnet link that nobody has the metadata for.
                session.noteDhtSearch(self.allocator, &self.unsaved_dht_searches);
                session.saveActiveTime(.periodic);
                if (session.state != .downloading and session.state != .seeding) continue;
                session.noteActivity();
                if (session.state == .seeding) {
                    session.observeUpload();
                    session.saveSeedingTime(.periodic);
                    session.saveInactiveSeedingTime(.periodic);
                }
                session.persistNewCompletions();
                session.flushResume();
                if (requests < tracker_requests_max) requests += @intFromBool(session.maybeAnnounce());
                if (requests < tracker_requests_max) requests += @intFromBool(session.maybeScrape());
                session.tellDhtOfPeers();
            }
            const now_ms = self.nowMs();
            if (@abs(now_ms - self.dht_searches_saved_ms) >= dht_save_interval_ms) {
                self.dht_searches_saved_ms = now_ms;
                self.saveDhtSearches();
            }
        }

        fn saveDhtSearches(self: *Self) void {
            if (self.unsaved_dht_searches.items.len == 0) return;
            self.saveShared(.{ .dht_searches = self.unsaved_dht_searches.items });
            self.unsaved_dht_searches.clearRetainingCapacity();
        }

        /// Save the progress of all active torrents, for a daemon that is about to
        /// end.
        pub fn saveProgress(self: *Self) void {
            self.mutex.lock();
            defer self.mutex.unlock();
            const writer = self.store_writer;
            if (writer) |w| w.beginBatch();
            defer {
                if (writer) |w| w.endBatch();
            }
            self.saveNewBans();
            var iter = self.sessions.valueIterator();
            while (iter.next()) |entry| {
                const session = entry.*;
                session.noteDhtSearch(self.allocator, &self.unsaved_dht_searches);
                session.saveActiveTime(.now);
                if (session.state != .downloading and session.state != .seeding) continue;
                if (session.state == .seeding) {
                    session.observeUpload();
                    session.saveSeedingTime(.now);
                    session.saveInactiveSeedingTime(.now);
                }
                session.persistNewCompletions();
                session.flushResume();
            }
            self.saveDhtSearches();
        }

        // ── Connection diagnostics ─────────────────────────────

        /// Per-torrent connection health diagnostics.
        pub const ConnDiagnostics = struct {
            connection_attempts: u64 = 0,
            connection_failures: u64 = 0,
            timeout_failures: u64 = 0,
            refused_failures: u64 = 0,
            peers_connected: u16 = 0,
            peers_half_open: u16 = 0,
            dht_enabled: bool = false,
            dht_bootstrapped: bool = false,
            dht_bootstrap_pending: bool = false,
            dht_nodes: usize = 0,
            dht_registered_searches: usize = 0,
            dht_registered_searches_done: usize = 0,
            dht_active_lookups: usize = 0,
            dht_pending_queries: usize = 0,
            dht_send_queue_len: usize = 0,
            dht_peer_result_queue_len: usize = 0,
            utp_send_queue_len: usize = 0,
            utp_send_pending: bool = false,
            web_seed_idle: usize = 0,
            web_seed_active: usize = 0,
            web_seed_backoff: usize = 0,
            web_seed_disabled: usize = 0,
            web_seed_active_requests: usize = 0,
            web_seed_downloading_slots: usize = 0,
            web_seed_hashing_slots: usize = 0,
            web_seed_bytes_downloaded: u64 = 0,
            web_seed_failed_requests: u64 = 0,
            dht_search_registered: bool = false,
            dht_search_done: bool = false,
            dht_active_lookup_for_hash: bool = false,
        };

        /// Get connection diagnostics for a torrent.
        pub fn getConnDiagnostics(self: *Self, hash: []const u8) !ConnDiagnostics {
            self.mutex.lock();
            defer self.mutex.unlock();

            const session = self.sessions.get(hash) orelse return error.TorrentNotFound;

            var diag = ConnDiagnostics{};

            // Get peer count from event loop
            if (self.shared_event_loop) |el| {
                // Of all torrents, and also for a magnet link without metadata.
                diag.peers_half_open = @min(el.halfOpenCount(), std.math.maxInt(u16));
                if (session.torrent_id_in_shared) |tid| {
                    diag.peers_connected = el.establishedPeerCountForTorrent(tid);
                    if (el.getTorrentContext(tid)) |tc| {
                        if (tc.web_seed_manager) |wsm| {
                            for (wsm.seeds) |seed| {
                                switch (seed.state) {
                                    .idle => diag.web_seed_idle += 1,
                                    .active => diag.web_seed_active += 1,
                                    .backoff => diag.web_seed_backoff += 1,
                                    .disabled => diag.web_seed_disabled += 1,
                                }
                                diag.web_seed_active_requests += seed.active_requests;
                                diag.web_seed_bytes_downloaded += seed.bytes_downloaded;
                                diag.web_seed_failed_requests += seed.failed_requests;
                            }
                        }
                    }
                }
                diag.utp_send_queue_len = el.utp_send_queue.len;
                diag.utp_send_pending = el.utp_send_pending;
                for (&el.web_seed_slots) |*slot| {
                    switch (slot.state) {
                        .free => {},
                        .downloading => diag.web_seed_downloading_slots += 1,
                        .hashing => diag.web_seed_hashing_slots += 1,
                    }
                }
                if (el.dht_engine) |engine| {
                    const dht_diag = engine.diagnostics(session.info_hash);
                    diag.dht_enabled = dht_diag.enabled;
                    diag.dht_bootstrapped = dht_diag.bootstrapped;
                    diag.dht_bootstrap_pending = dht_diag.bootstrap_pending;
                    diag.dht_nodes = dht_diag.node_count;
                    diag.dht_registered_searches = dht_diag.registered_searches;
                    diag.dht_registered_searches_done = dht_diag.registered_searches_done;
                    diag.dht_active_lookups = dht_diag.active_lookups;
                    diag.dht_pending_queries = dht_diag.pending_queries;
                    diag.dht_send_queue_len = dht_diag.send_queue_len;
                    diag.dht_peer_result_queue_len = dht_diag.peer_result_queue_len;
                    diag.dht_search_registered = dht_diag.search_registered;
                    diag.dht_search_done = dht_diag.search_done;
                    diag.dht_active_lookup_for_hash = dht_diag.active_lookup_for_hash;
                }
            }

            // Get per-torrent connection stats from the session
            diag.connection_attempts = session.conn_attempts;
            diag.connection_failures = session.conn_failures;
            diag.timeout_failures = session.conn_timeout_failures;
            diag.refused_failures = session.conn_refused_failures;

            return diag;
        }

        // ── Thread-safe data accessors for RPC handlers ────────────
        // These methods copy data while holding the mutex so that RPC handlers
        // never hold a raw TorrentSession pointer after the mutex is released.

        /// Per-file information returned by getSessionFiles().
        pub const FileInfo = struct {
            name: []const u8, // owned, caller must free
            size: u64,
            progress: f64,
            priority: u8,
            first_piece: u32,
            last_piece: u32,
        };

        /// Free a FileInfo slice returned by getSessionFiles().
        pub fn freeFileInfos(allocator: std.mem.Allocator, infos: []const FileInfo) void {
            for (infos) |fi| allocator.free(fi.name);
            allocator.free(infos);
        }

        /// Return per-file info for a torrent, copying all data under the mutex.
        pub fn getSessionFiles(self: *Self, allocator: std.mem.Allocator, hash: []const u8) ![]const FileInfo {
            self.mutex.lock();
            defer self.mutex.unlock();

            const session = self.sessions.get(hash) orelse return error.TorrentNotFound;
            const sess = session.session orelse return error.TorrentNotReady;
            const meta = sess.metainfo;
            const layout = sess.layout;

            var result = try allocator.alloc(FileInfo, meta.files.len);
            var built: usize = 0;
            errdefer {
                for (result[0..built]) |fi| allocator.free(fi.name);
                allocator.free(result);
            }

            for (meta.files, 0..) |file, i| {
                const name_buf = try allocator.dupe(u8, sess.manifest.files[i].relative_path);

                // Compute per-file progress while taking the PieceTracker's own lock.
                const layout_file = layout.files[i];
                var file_progress: f64 = 0.0;
                if (session.piece_tracker) |*pt| {
                    const total_file_pieces = layout_file.end_piece_exclusive - layout_file.first_piece;
                    if (total_file_pieces > 0) {
                        const pieces_complete = pt.countCompleteInRange(layout_file.first_piece, layout_file.end_piece_exclusive);
                        file_progress = @as(f64, @floatFromInt(pieces_complete)) / @as(f64, @floatFromInt(total_file_pieces));
                    }
                }

                const priority: u8 = if (session.file_priorities) |fp|
                    if (i < fp.len) fp[i] else 1
                else
                    1;

                // Piece range from layout (end_piece_exclusive - 1 = last piece index)
                const last_piece: u32 = if (layout_file.end_piece_exclusive > layout_file.first_piece)
                    layout_file.end_piece_exclusive - 1
                else
                    layout_file.first_piece;

                result[i] = .{
                    .name = name_buf,
                    .size = file.length,
                    .progress = file_progress,
                    .priority = priority,
                    .first_piece = layout_file.first_piece,
                    .last_piece = last_piece,
                };
                built += 1;
            }

            return result;
        }

        /// Tracker information returned by getSessionTrackers().
        pub const TrackerInfo = struct {
            url: []const u8, // owned, caller must free
            status: u8,
            msg: []const u8 = "", // owned, caller must free
            tier: i32,
            /// -1 for each count that is unknown.
            num_peers: i64,
            num_seeds: i64,
            num_leeches: i64,
            num_downloaded: i64,
            last_attempt: ?i64,
            last_success: ?i64,
            last_failure: ?i64,
            consecutive_failures: u32,
            /// Next torrent-wide announce round, if this tracker is eligible.
            next_announce: ?i64,
        };

        /// Free a TrackerInfo slice returned by getSessionTrackers().
        pub fn freeTrackerInfos(allocator: std.mem.Allocator, infos: []const TrackerInfo) void {
            for (infos) |ti| {
                allocator.free(ti.url);
                allocator.free(ti.msg);
            }
            allocator.free(infos);
        }

        /// Return tracker info for a torrent, copying all data under the mutex.
        /// Applies tracker overrides (user-added, removed, edited URLs).
        pub fn getSessionTrackers(self: *Self, allocator: std.mem.Allocator, hash: []const u8) ![]const TrackerInfo {
            self.mutex.lock();
            defer self.mutex.unlock();

            const session = self.sessions.get(hash) orelse return error.TorrentNotFound;
            const active = session.state == .downloading or session.state == .seeding or
                session.state == .metadata_fetching;

            var result: std.ArrayList(TrackerInfo) = .empty;
            errdefer {
                for (result.items) |info| {
                    allocator.free(info.url);
                    allocator.free(info.msg);
                }
                result.deinit(allocator);
            }
            for (session.effectiveTrackers(), 0..) |url, i| {
                const owned = try allocator.dupe(u8, url);
                errdefer allocator.free(owned);
                const status = session.trackerStatus(url);
                const valid = if (Url.parse(url)) |_| true else |_| false;
                const enabled = !session.disable_trackers or session.is_private;
                const scheduled = valid and enabled and active and
                    (!session.is_private or (session.isActivePrivateTracker(url) and status.announce.state() != .failed));
                const announce_at = session.next_announce_time.load(.acquire);
                const message = try allocator.dupe(u8, if (valid) status.announce.message() else "Invalid tracker URL");
                errdefer allocator.free(message);
                const scrape = status.scrape_counts;
                const prefer_announce = (status.announce.last_success orelse 0) > (status.scrape.last_success orelse 0);
                const ann = status.announce_counts;
                try result.append(allocator, .{
                    .url = owned,
                    .status = if (!valid) 4 else if (!enabled) 0 else @backingInt(status.announce.state()),
                    .msg = message,
                    .tier = @intCast(session.effectiveTrackerTier(i)),
                    .num_seeds = trackerCount(ann.seeds, if (scrape) |s| s.complete else null, prefer_announce),
                    .num_leeches = trackerCount(ann.leeches, if (scrape) |s| s.incomplete else null, prefer_announce),
                    .num_downloaded = if (scrape) |s| s.downloaded else -1,
                    .num_peers = ann.peers orelse 0,
                    .last_attempt = status.announce.last_attempt,
                    .last_success = status.announce.last_success,
                    .last_failure = status.announce.last_failure,
                    .consecutive_failures = status.announce.consecutive_failures,
                    .next_announce = if (scheduled and announce_at != 0) announce_at else null,
                });
            }

            return result.toOwnedSlice(allocator);
        }

        fn trackerCount(announce: ?u32, scrape: ?u32, prefer_announce: bool) i64 {
            const reported = if (prefer_announce) announce orelse scrape else scrape orelse announce;
            return if (reported) |value| value else -1;
        }

        /// Properties information returned by getSessionProperties().
        pub const PropertiesInfo = struct {
            progress: f64,
            has_metadata: bool,
            connections_limit: u32,
            reannounce_in: i64,
            last_activity: i64,
            state: TorrentState,
            total_size: u64,
            pieces_have: u32,
            pieces_total: u32,
            download_speed: u64,
            upload_speed: u64,
            dl_limit: u64,
            ul_limit: u64,
            eta: ?u64,
            ratio: f64,
            peers_connected: u16,
            /// Connected seeds and leechers (qBittorrent `seeds`/`peers`).
            seeds_connected: u16 = 0,
            leechers_connected: u16 = 0,
            added_on: i64,
            bytes_downloaded: u64,
            bytes_uploaded: u64,
            total_downloaded: u64,
            total_uploaded: u64,
            /// Transferred bytes this daemon run.
            session_downloaded: u64 = 0,
            session_uploaded: u64 = 0,
            /// Monotonic active seconds (not stopped/paused/offline).
            time_active: i64 = 0,
            total_wasted: u64,
            sequential_download: bool,
            is_private: bool,
            super_seeding: bool,
            partial_seed: bool,
            save_path: []const u8, // owned, caller must free
            download_path: []const u8, // owned, caller must free
            comment: []const u8, // owned, caller must free
            piece_size: u32,
            info_hash_hex: [40]u8 = @as([40]u8, @splat('0')),
            /// BEP 52: full v2 info-hash (32 bytes). null for pure v1.
            info_hash_v2: ?[32]u8 = null,
            /// See `TorrentSession.info_hash_v1`.
            info_hash_v1: ?[20]u8 = null,
            name: []const u8, // owned, caller must free
            created_by: []const u8, // owned, caller must free
            creation_date: ?i64,
            trackers_count: u32,
            web_seeds_count: u32 = 0, // BEP 19 url-list + BEP 17 httpseeds
            /// Tracker scrape: total seeders.
            scrape_complete: u32 = 0,
            /// Tracker scrape: total leechers.
            scrape_incomplete: u32 = 0,
            /// Per-torrent ratio limit (-2 = use global, -1 = no limit, >=0 = specific).
            ratio_limit: f64 = -2.0,
            /// Per-torrent seeding time limit in minutes (-2 = use global, -1 = no limit, >=0 = minutes).
            seeding_time_limit: i64 = -2,
            /// Per-torrent inactive seeding time limit in minutes (-2 = use global, -1 = no limit, >=0 = minutes).
            inactive_seeding_time_limit: i64 = -2,
            share_limit_action: ShareLimitAction = .default,
            /// Seeding time in seconds (since completion).
            seeding_time: i64 = 0,
            /// Timestamp when the torrent completed downloading.
            completion_on: i64 = 0,
            availability: f64 = 0,
            popularity: f64 = 0,
        };

        /// Free a PropertiesInfo returned by getSessionProperties().
        pub fn freePropertiesInfo(allocator: std.mem.Allocator, info: PropertiesInfo) void {
            allocator.free(info.save_path);
            allocator.free(info.download_path);
            allocator.free(info.comment);
            allocator.free(info.name);
            allocator.free(info.created_by);
        }

        /// Return torrent properties, copying all data under the mutex.
        pub fn getSessionProperties(self: *Self, allocator: std.mem.Allocator, hash: []const u8) !PropertiesInfo {
            self.mutex.lock();
            defer self.mutex.unlock();

            const session = self.sessions.get(hash) orelse return error.TorrentNotFound;
            const stats = self.statsLocked(session);
            const meta_opt = if (session.session) |*sess| &sess.metainfo else null;
            const comment: []const u8 = if (meta_opt) |m| (m.comment orelse "") else "";
            const piece_size: u32 = if (meta_opt) |m| m.piece_length else 0;
            const created_by: []const u8 = if (meta_opt) |m| (m.created_by orelse "") else "";
            const name = stats.name;
            const download_path = try allocator.dupe(u8, stats.download_path);
            errdefer allocator.free(download_path);

            return .{
                .progress = stats.progress,
                .has_metadata = stats.has_metadata,
                .connections_limit = stats.connections_limit,
                .reannounce_in = stats.reannounce_in,
                .last_activity = stats.last_activity,
                .state = stats.state,
                .total_size = stats.total_size,
                .pieces_have = stats.pieces_have,
                .pieces_total = stats.pieces_total,
                .download_speed = stats.download_speed,
                .upload_speed = stats.upload_speed,
                .dl_limit = stats.dl_limit,
                .ul_limit = stats.ul_limit,
                .eta = stats.eta,
                .ratio = stats.ratio,
                .peers_connected = stats.peers_connected,
                .seeds_connected = stats.seeds_connected,
                .leechers_connected = stats.leechers_connected,
                .added_on = stats.added_on,
                .bytes_downloaded = stats.bytes_downloaded,
                .bytes_uploaded = stats.bytes_uploaded,
                .total_downloaded = stats.total_downloaded,
                .total_uploaded = stats.total_uploaded,
                .session_downloaded = stats.session_downloaded,
                .session_uploaded = stats.session_uploaded,
                .time_active = stats.time_active,
                .total_wasted = stats.total_wasted,
                .sequential_download = stats.sequential_download,
                .is_private = stats.is_private,
                .super_seeding = stats.super_seeding,
                .partial_seed = stats.partial_seed,
                .save_path = try allocator.dupe(u8, stats.save_path),
                .download_path = download_path,
                .comment = try allocator.dupe(u8, comment),
                .piece_size = piece_size,
                .info_hash_hex = stats.info_hash_hex,
                .info_hash_v2 = stats.info_hash_v2,
                .info_hash_v1 = stats.info_hash_v1,
                .name = try allocator.dupe(u8, name),
                .created_by = try allocator.dupe(u8, created_by),
                .creation_date = if (meta_opt) |m| m.creation_date else null,
                .trackers_count = @intCast(stats.trackers.len),
                .web_seeds_count = if (meta_opt) |m| @intCast(m.url_list.len + m.http_seeds.len) else 0,
                .scrape_complete = stats.scrape_complete,
                .scrape_incomplete = stats.scrape_incomplete,
                .ratio_limit = stats.ratio_limit,
                .seeding_time_limit = stats.seeding_time_limit,
                .inactive_seeding_time_limit = stats.inactive_seeding_time_limit,
                .share_limit_action = stats.share_limit_action,
                .seeding_time = stats.seeding_time,
                .completion_on = stats.completion_on,
                .availability = stats.availability,
                .popularity = stats.popularity,
            };
        }

        /// Return web seed URLs (BEP 19 url-list + BEP 17 httpseeds) for a torrent.
        /// Caller owns the returned slice and each string within it.
        pub fn getWebSeedUrls(self: *Self, allocator: std.mem.Allocator, hash: []const u8) ![][]const u8 {
            self.mutex.lock();
            defer self.mutex.unlock();

            const session = self.sessions.get(hash) orelse return error.TorrentNotFound;
            const meta_opt = if (session.session) |*sess| &sess.metainfo else null;
            const meta = meta_opt orelse return try allocator.alloc([]const u8, 0);

            const total = meta.url_list.len + meta.http_seeds.len;
            var urls = try allocator.alloc([]const u8, total);
            errdefer {
                for (urls) |u| allocator.free(u);
                allocator.free(urls);
            }

            var i: usize = 0;
            for (meta.url_list) |url| {
                urls[i] = try allocator.dupe(u8, url);
                i += 1;
            }
            for (meta.http_seeds) |url| {
                urls[i] = try allocator.dupe(u8, url);
                i += 1;
            }

            return urls;
        }

        /// Set global download speed limit (bytes/sec). 0 = unlimited.
        pub fn setGlobalDlLimit(self: *Self, limit: u64) void {
            if (self.shared_event_loop) |el| {
                el.setGlobalDlLimit(limit);
            }
        }

        /// Set global upload speed limit (bytes/sec). 0 = unlimited.
        pub fn setGlobalUlLimit(self: *Self, limit: u64) void {
            if (self.shared_event_loop) |el| {
                el.setGlobalUlLimit(limit);
            }
        }

        /// Rename a torrent (update its display name).
        pub fn renameTorrent(self: *Self, hash: []const u8, new_name: []const u8) !void {
            self.mutex.lock();
            defer self.mutex.unlock();

            const session = try self.getLoaded(hash);
            const owned_name = try self.allocator.dupe(u8, new_name);
            self.allocator.free(session.name);
            session.name = owned_name;
            session.keep_name = true;
            session.savePatch(.{ .name = owned_name });
        }

        /// Toggle sequential download mode for a torrent (flip current value).
        pub fn toggleSequentialDownload(self: *Self, hash: []const u8) !void {
            self.mutex.lock();
            defer self.mutex.unlock();

            const session = try self.getLoaded(hash);
            session.sequential_download = !session.sequential_download;
            session.applySequentialMode();
            session.savePatch(.{ .sequential_download = session.sequential_download });
        }

        /// Flip whether the first and last pieces of each file come first.
        pub fn toggleFirstLastPiecePrio(self: *Self, hash: []const u8) !void {
            self.mutex.lock();
            defer self.mutex.unlock();

            const session = try self.getLoaded(hash);
            session.first_last_piece_prio = !session.first_last_piece_prio;
            session.applyFirstLastPiecePrio();
            session.savePatch(.{ .first_last_piece_prio = session.first_last_piece_prio });
        }

        /// Start a torrent. With `enabled` it ignores the queue limits.
        pub fn setForceStart(self: *Self, hash: []const u8, enabled: bool) !void {
            self.mutex.lock();
            defer self.mutex.unlock();

            const session = try self.getLoaded(hash);
            session.stopped_by_user = false;
            session.savePatch(.{ .run_state = if (enabled) .forced else .running });
            if (self.hasUnfinishedMove(session)) {
                session.force_start = enabled;
                return self.repeatMoveLocked(session, true);
            }
            self.startSessionLocked(session, enabled);
        }

        /// Get piece states for a torrent: 0=not downloaded, 1=downloading, 2=downloaded.
        pub fn getPieceStates(self: *Self, allocator: std.mem.Allocator, hash: []const u8) ![]u16 {
            self.mutex.lock();
            defer self.mutex.unlock();

            const session = self.sessions.get(hash) orelse return error.TorrentNotFound;
            if (session.piece_count == 0 and session.torrent_bytes.len == 0) return error.TorrentNotReady;

            const piece_count = session.piece_count;
            if (piece_count == 0) return try allocator.alloc(u16, 0);

            const states = try allocator.alloc(u16, piece_count);
            @memset(states, 0);

            if (session.piece_tracker) |*pt| {
                var i: u32 = 0;
                while (i < piece_count) : (i += 1) {
                    if (pt.complete.has(i)) {
                        states[i] = 2;
                    } else if (pt.in_progress.has(i)) {
                        states[i] = 1;
                    }
                }
            }

            return states;
        }

        /// Get piece availability counts for a torrent.
        pub fn getPieceAvailability(self: *Self, allocator: std.mem.Allocator, hash: []const u8) ![]u16 {
            self.mutex.lock();
            defer self.mutex.unlock();

            const session = self.sessions.get(hash) orelse return error.TorrentNotFound;
            if (session.piece_count == 0 and session.torrent_bytes.len == 0) return error.TorrentNotReady;

            const piece_count = session.piece_count;
            if (piece_count == 0) return try allocator.alloc(u16, 0);

            const availability = try allocator.alloc(u16, piece_count);
            @memset(availability, 0);

            if (session.piece_tracker) |*pt| {
                @memcpy(availability, pt.availability[0..piece_count]);
            }

            return availability;
        }

        /// Snapshot the contiguous binary table. The caller can format it
        /// after unlocking, even if the torrent is removed meanwhile.
        pub fn copyPieceHashes(self: *Self, allocator: std.mem.Allocator, hash: []const u8) ![]u8 {
            self.mutex.lock();
            defer self.mutex.unlock();
            const session = self.sessions.get(hash) orelse return error.TorrentNotFound;
            if (session.torrent_bytes.len == 0) return error.TorrentNotReady;
            if (session.session) |*loaded| {
                if (loaded.hashes_in_torrent.len != 0 or loaded.layout.version == .v2)
                    return allocator.dupe(u8, loaded.hashes_in_torrent);
            }
            // A stopped torrent may never have had a loaded session.
            const meta = try @import("../torrent/metainfo.zig").parse(allocator, session.torrent_bytes);
            defer @import("../torrent/metainfo.zig").freeMetainfo(allocator, meta);
            return allocator.dupe(u8, meta.pieces);
        }

        /// Add manually-specified peers to a torrent.
        /// Returns the number of peers taken.
        pub fn addManualPeers(self: *Self, hash: []const u8, peers: []const net.Address) !usize {
            self.mutex.lock();
            defer self.mutex.unlock();

            const session = try self.getLoaded(hash);
            const el = self.shared_event_loop orelse return 0;
            if (session.state == .metadata_fetching) return session.addMagnetPeers(peers);
            const tid = session.torrent_id_in_shared orelse return 0;

            var added: usize = 0;
            for (peers) |addr| {
                if (el.enqueuePeerCandidate(addr, tid, .manual) catch false) added += 1;
            }
            el.processPeerCandidates();
            return added;
        }

        /// Parse an "IP:port" string into a net.Address.
        pub fn parseIpPort(str: []const u8) ?net.Address {
            // Find the last ':' for port separator
            const colon = std.mem.lastIndexOfScalar(u8, str, ':') orelse return null;
            if (colon == 0 or colon + 1 >= str.len) return null;

            const ip_str = str[0..colon];
            const port_str = str[colon + 1 ..];
            const port = std.fmt.parseInt(u16, port_str, 10) catch return null;

            return net.Address.parseIp4(ip_str, port) catch
                net.Address.parseIp6(ip_str, port) catch return null;
        }

        /// Format the IP portion of a peer address as a heap-allocated string,
        /// without the trailing port and (for IPv6) without surrounding brackets.
        /// Caller owns the returned slice.
        ///
        /// The qBittorrent peer-list JSON `ip` field expects just the address;
        /// the port is reported separately. The previous implementation used
        /// `"{any}"` which under Zig 0.15.2 falls back to a generic struct
        /// dump (~640 bytes per address) instead of invoking
        /// `net.Address.format`, breaking the web UI peer table.
        pub fn formatPeerIp(allocator: std.mem.Allocator, addr: net.Address) ![]const u8 {
            // `{f}` invokes `Address.format` which emits `IP:port` for IPv4
            // and `[IP]:port` for IPv6. The longest plausible output is an
            // IPv6 form with full hex groups and a 5-digit port, well under 80
            // bytes. Format into a stack buffer, then strip brackets/port.
            var stack_buf: [80]u8 = undefined;
            const full = std.fmt.bufPrint(&stack_buf, "{f}", .{addr}) catch
                return error.OutOfMemory;

            if (full.len > 0 and full[0] == '[') {
                const close = std.mem.lastIndexOfScalar(u8, full, ']') orelse
                    return allocator.dupe(u8, full);
                return allocator.dupe(u8, full[1..close]);
            }
            const colon = std.mem.lastIndexOfScalar(u8, full, ':') orelse
                return allocator.dupe(u8, full);
            return allocator.dupe(u8, full[0..colon]);
        }

        /// Peer information returned by getTorrentPeers().
        pub const PeerInfo = struct {
            /// IP:port string, owned by caller.
            ip: []const u8,
            port: u16,
            state: []const u8 = "",
            mode: []const u8 = "",
            transport: []const u8 = "",
            /// Peer client identification string (from peer ID convention).
            client: []const u8,
            /// Connection flags: D=downloading, U=uploading, d=interested, u=peer interested,
            /// E=encrypted, X=extension protocol, I=incoming, O=outbound, u=uTP.
            flags: []const u8,
            dl_speed: u64,
            ul_speed: u64,
            downloaded: u64,
            uploaded: u64,
            /// Peer progress (0.0-1.0).
            progress: f64,
            /// BEP 21: peer is a partial seed (upload_only).
            upload_only: bool = false,
            /// Smart Ban Phase 0: pieces that failed hash verification from this peer.
            hashfails: u8 = 0,
            availability_known: bool = false,
            availability_count: u32 = 0,
            availability_pieces: u32 = 0,
            current_piece: ?u32 = null,
            next_piece: ?u32 = null,
            inflight_requests: u32 = 0,
            request_target_depth: u32 = 0,
            request_age_secs: i64 = 0,
            last_piece_age_secs: i64 = 0,
            pipeline_sent: u32 = 0,
            next_pipeline_sent: u32 = 0,
            blocks_received: u32 = 0,
            blocks_expected: u32 = 0,
            send_pending: bool = false,
            recv_pending: bool = false,
            connect_pending: bool = false,
            peer_choking: bool = true,
            am_interested: bool = false,
            extensions_supported: bool = false,
            utp_cwnd: u32 = 0,
            utp_bytes_in_flight: u32 = 0,
            utp_out_buf_count: u16 = 0,
            utp_pending_send_bytes: u32 = 0,
            utp_rto_us: u32 = 0,
            utp: ?UtpSocket.Snapshot = null,
        };

        pub fn freePeerInfos(allocator: std.mem.Allocator, infos: []const PeerInfo) void {
            for (infos) |pi| {
                allocator.free(pi.ip);
                allocator.free(pi.client);
                allocator.free(pi.flags);
            }
            allocator.free(infos);
        }

        /// Return peer info for a torrent, copying all data under the mutex.
        pub fn getTorrentPeers(self: *Self, allocator: std.mem.Allocator, hash: []const u8) ![]const PeerInfo {
            self.mutex.lock();
            defer self.mutex.unlock();

            const session = self.sessions.get(hash) orelse return error.TorrentNotFound;
            // Get the event loop and torrent ID
            const el = session.shared_event_loop orelse return try allocator.alloc(PeerInfo, 0);
            const tid = session.torrent_id_in_shared orelse return try allocator.alloc(PeerInfo, 0);
            const now = el.clock.now();

            var result = std.ArrayList(PeerInfo).empty;
            errdefer {
                for (result.items) |pi| {
                    allocator.free(pi.ip);
                    allocator.free(pi.client);
                    allocator.free(pi.flags);
                }
                result.deinit(allocator);
            }

            for (el.peerSlots(), 0..) |*peer, slot| {
                if (peer.state == .free) continue;
                if (peer.torrent_id != tid) continue;
                const times = el.peer_times[slot];

                // Format IP address (just the IP, no port). See `formatPeerIp`
                // for why this used to be a `{any}` struct-dump bug.
                const ip_str = try formatPeerIp(allocator, peer.address);
                errdefer allocator.free(ip_str);

                const port: u16 = peer.address.getPort();

                // Build flags string
                var flags_buf: [16]u8 = undefined;
                var fpos: usize = 0;
                if (!peer.peer_choking and peer.am_interested) {
                    flags_buf[fpos] = 'D';
                    fpos += 1;
                }
                if (!peer.am_choking and peer.peer_interested) {
                    flags_buf[fpos] = 'U';
                    fpos += 1;
                }
                if (peer.am_interested) {
                    flags_buf[fpos] = 'd';
                    fpos += 1;
                }
                if (peer.peer_interested) {
                    flags_buf[fpos] = 'u';
                    fpos += 1;
                }
                if (peer.crypto.isEncrypted()) {
                    flags_buf[fpos] = 'E';
                    fpos += 1;
                }
                if (peer.extensions_supported) {
                    flags_buf[fpos] = 'X';
                    fpos += 1;
                }
                if (peer.transport == .utp) {
                    flags_buf[fpos] = 'P'; // uTP protocol
                    fpos += 1;
                }
                const flags_str = try allocator.dupe(u8, flags_buf[0..fpos]);
                errdefer allocator.free(flags_str);

                // Peer progress from bitfield
                const availability_count: u32 = if (peer.availability) |*bf| bf.count else 0;
                const availability_pieces: u32 = if (peer.availability) |*bf| bf.piece_count else 0;
                const progress: f64 = if (availability_pieces > 0)
                    @as(f64, @floatFromInt(availability_count)) / @as(f64, @floatFromInt(availability_pieces))
                else
                    0.0;

                // Client ID from peer handshake peer ID
                const peer_id_mod = @import("../net/peer_id.zig");
                const client_str = if (peer.has_peer_id)
                    peer_id_mod.peerIdToClientName(allocator, &peer.remote_peer_id) catch try allocator.dupe(u8, "")
                else
                    try allocator.dupe(u8, "");

                var utp_cwnd: u32 = 0;
                var utp_bytes_in_flight: u32 = 0;
                var utp_out_buf_count: u16 = 0;
                var utp_pending_send_bytes: u32 = 0;
                var utp_rto_us: u32 = 0;
                var utp: ?UtpSocket.Snapshot = null;
                if (peer.transport == .utp) {
                    if (peer.utp_slot) |utp_slot| {
                        if (el.utp_manager) |mgr| {
                            if (mgr.getSocket(utp_slot)) |sock| {
                                utp_cwnd = sock.ledbat.window();
                                utp_bytes_in_flight = sock.bytesInFlight();
                                utp_out_buf_count = sock.outBufCount();
                                utp_pending_send_bytes = @intCast(@min(
                                    sock.pendingSendSlice().len,
                                    std.math.maxInt(u32),
                                ));
                                utp_rto_us = sock.rto;
                                utp = sock.snapshot(el.clock.nowUs32());
                            }
                        }
                    }
                }
                var prefetch_pipeline_sent = peer.next_pipeline_sent;
                for (peer.extra_prefetch_pieces) |prefetch_slot| {
                    prefetch_pipeline_sent += prefetch_slot.pipeline_sent;
                }
                const request_age_secs: i64 = if (times.request_started_at > 0 and now >= times.request_started_at)
                    now - times.request_started_at
                else
                    0;
                const last_piece_age_secs: i64 = if (peer.last_piece_received_at > 0 and now >= peer.last_piece_received_at)
                    now - peer.last_piece_received_at
                else
                    0;

                try result.append(allocator, .{
                    .ip = ip_str,
                    .port = port,
                    .state = @tagName(peer.state),
                    .mode = @tagName(peer.mode),
                    .transport = @tagName(peer.transport),
                    .client = client_str,
                    .flags = flags_str,
                    .dl_speed = peer.current_dl_speed,
                    .ul_speed = peer.current_ul_speed,
                    .downloaded = peer.bytes_downloaded_from,
                    .uploaded = peer.bytes_uploaded_to,
                    .progress = progress,
                    .upload_only = peer.upload_only,
                    .hashfails = peer.hashfails,
                    .availability_known = peer.availability_known,
                    .availability_count = availability_count,
                    .availability_pieces = availability_pieces,
                    .current_piece = peer.current_piece,
                    .next_piece = peer.next_piece,
                    .inflight_requests = peer.inflight_requests,
                    .request_target_depth = peer.request_target_depth,
                    .request_age_secs = request_age_secs,
                    .last_piece_age_secs = last_piece_age_secs,
                    .pipeline_sent = peer.pipeline_sent,
                    .next_pipeline_sent = prefetch_pipeline_sent,
                    .blocks_received = peer.blocks_received,
                    .blocks_expected = peer.blocks_expected,
                    .send_pending = peer.send_pending,
                    .recv_pending = peer.recv_pending,
                    .connect_pending = peer.connect_pending,
                    .peer_choking = peer.peer_choking,
                    .am_interested = peer.am_interested,
                    .extensions_supported = peer.extensions_supported,
                    .utp_cwnd = utp_cwnd,
                    .utp_bytes_in_flight = utp_bytes_in_flight,
                    .utp_out_buf_count = utp_out_buf_count,
                    .utp_pending_send_bytes = utp_pending_send_bytes,
                    .utp_rto_us = utp_rto_us,
                    .utp = utp,
                });
            }

            return result.toOwnedSlice(allocator);
        }
    };
}

pub const SessionManager = SessionManagerOf(backend.RealIO);

test "formatPeerIp emits bare IPv4 with no port" {
    const allocator = std.testing.allocator;
    const addr = net.Address.initIp4(.{ 192, 168, 1, 100 }, 6881);
    const out = try SessionManager.formatPeerIp(allocator, addr);
    defer allocator.free(out);
    try std.testing.expectEqualStrings("192.168.1.100", out);
}

test "formatPeerIp emits bare IPv6 with no brackets or port" {
    const allocator = std.testing.allocator;
    const addr = net.Address.initIp6(
        .{ 0x20, 0x01, 0x0d, 0xb8 } ++ (@as([11]u8, @splat(0))) ++ [_]u8{0x01},
        6881,
        0,
        0,
    );
    const out = try SessionManager.formatPeerIp(allocator, addr);
    defer allocator.free(out);
    try std.testing.expectEqualStrings("2001:db8::1", out);
}

test "formatPeerIp does not emit a struct dump for IPv4 (regression: {any} on Address)" {
    const allocator = std.testing.allocator;
    const addr = net.Address.initIp4(.{ 127, 0, 0, 1 }, 8080);
    const out = try SessionManager.formatPeerIp(allocator, addr);
    defer allocator.free(out);
    // Regression: `{any}` on `net.Address` (an extern union) under
    // Zig 0.15.2 produces a 600+ byte struct dump containing literal
    // `.{`, `.family`, etc. The fixed implementation must not.
    try std.testing.expect(out.len < 64);
    try std.testing.expect(std.mem.indexOf(u8, out, ".{") == null);
    try std.testing.expect(std.mem.indexOf(u8, out, ".family") == null);
    try std.testing.expectEqualStrings("127.0.0.1", out);
}

test "collectTorrentAddUrls accepts newline separated magnet and HTTP torrent URLs" {
    const allocator = std.testing.allocator;
    const items = try SessionManager.collectTorrentAddUrls(
        allocator,
        " magnet:?xt=urn:btih:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\r\n" ++
            "https://distrowatch.com/dwres/torrents/deepin-desktop-community-25.1.0-amd64.iso.torrent\n" ++
            "http://example.test/file.torrent\n",
    );
    defer {
        for (items) |item| allocator.free(item.value);
        allocator.free(items);
    }

    try std.testing.expectEqual(@as(usize, 3), items.len);
    try std.testing.expectEqual(SessionManager.TorrentAddUrlKind.magnet, items[0].kind);
    try std.testing.expectEqual(SessionManager.TorrentAddUrlKind.remote_torrent, items[1].kind);
    try std.testing.expectEqual(SessionManager.TorrentAddUrlKind.remote_torrent, items[2].kind);
    try std.testing.expectEqualStrings("magnet:?xt=urn:btih:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", items[0].value);
    try std.testing.expectEqualStrings(
        "https://distrowatch.com/dwres/torrents/deepin-desktop-community-25.1.0-amd64.iso.torrent",
        items[1].value,
    );
}

test "an invalid tracker URL shows an error on its entry" {
    const allocator = std.testing.allocator;
    const torrent_bytes = "d8:announce10:http://a/b13:announce-listll12:http://a/\r\nXel9:wss://a/bel5:a:1/bee" ++
        "4:infod6:lengthi4e4:name8:test.bin12:piece lengthi4e6:pieces20:abcdefghijklmnopqrstee";
    var loaded = try @import("../torrent/session.zig").Session.load(allocator, torrent_bytes, "/tmp");
    defer loaded.deinit(allocator);

    var session = DefaultTorrentSession{
        .allocator = allocator,
        .torrent_bytes = "",
        .save_path = "",
        .info_hash = @splat(0),
        .info_hash_hex = @splat('0'),
        .name = "",
        .total_size = 0,
        .piece_count = 0,
        .added_on = 0,
        .peer_id = @splat(0),
        .tracker_key = @splat(0),
        .session = loaded,
    };
    defer session.effective_trackers.deinit(allocator);
    var sm = SessionManager.init(allocator);
    defer sm.deinit();
    try sm.sessions.put(&session.info_hash_hex, &session);
    defer _ = sm.sessions.remove(&session.info_hash_hex);

    const infos = try sm.getSessionTrackers(allocator, &session.info_hash_hex);
    defer SessionManager.freeTrackerInfos(allocator, infos);
    try std.testing.expectEqual(4, infos.len);
    for (infos, [_]bool{ true, false, false, true }) |info, valid| {
        try std.testing.expectEqual(!valid, info.status == 4);
        try std.testing.expectEqualStrings(if (valid) "" else "Invalid tracker URL", info.msg);
    }
}

test "checkTorrentShareLimit ratio enforcement" {
    var sm = SessionManager.init(std.testing.allocator);
    defer sm.deinit();

    // Global ratio limit: 2.0, action = pause
    sm.max_ratio_enabled = true;
    sm.max_ratio = 2.0;
    sm.max_ratio_act = 0;

    // Simulated torrent session with no per-torrent override
    var session = DefaultTorrentSession{
        .allocator = std.testing.allocator,
        .torrent_bytes = &.{},
        .save_path = "",
        .info_hash = @as([20]u8, @splat(0)),
        .info_hash_hex = @as([40]u8, @splat('0')),
        .name = "test",
        .total_size = 1000,
        .piece_count = 10,
        .added_on = 0,
        .peer_id = @as([20]u8, @splat(0)),
        .tracker_key = @as([8]u8, @splat(0)),
    };

    // Ratio below limit: no action
    var stats = Stats{ .state = .seeding, .progress = 1.0, .ratio = 1.5, .seeding_time = 0 };
    try std.testing.expectEqual(SessionManager.ShareLimitOutcome.none, sm.checkTorrentShareLimit(&session, stats));

    // The unreachable sentinel (-1) is infinite and reaches any limit.
    stats.ratio = -1.0;
    try std.testing.expectEqual(SessionManager.ShareLimitOutcome.stop, sm.checkTorrentShareLimit(&session, stats));

    // Ratio at limit: should pause
    stats.ratio = 2.0;
    try std.testing.expectEqual(SessionManager.ShareLimitOutcome.stop, sm.checkTorrentShareLimit(&session, stats));

    // Ratio above limit: should pause
    stats.ratio = 3.0;
    try std.testing.expectEqual(SessionManager.ShareLimitOutcome.stop, sm.checkTorrentShareLimit(&session, stats));

    // Change action to remove
    sm.max_ratio_act = 1;
    try std.testing.expectEqual(SessionManager.ShareLimitOutcome.remove, sm.checkTorrentShareLimit(&session, stats));
}

test "a move that ends halfway shows which files moved" {
    const allocator = std.testing.allocator;
    var session = DefaultTorrentSession{
        .allocator = allocator,
        .torrent_bytes = "",
        .save_path = "/old",
        .info_hash = @splat(0),
        .info_hash_hex = @splat('0'),
        .name = "",
        .total_size = 0,
        .piece_count = 0,
        .added_on = 0,
        .peer_id = @splat(0),
        .tracker_key = @splat(0),
        .state = .paused,
        .resume_after_move = true,
        .move_target = try allocator.dupe(u8, "/new"),
    };
    defer allocator.free(session.move_target);
    defer if (session.error_message) |msg| allocator.free(msg);
    var sm = SessionManager.init(allocator);
    defer sm.deinit();
    try sm.sessions.put(&session.info_hash_hex, &session);
    defer _ = sm.sessions.remove(&session.info_hash_hex);

    const job = try MoveJob.create(allocator, 1, "/old", "/new");
    job.files_done.store(2, .release);
    job.split.store(true, .release);
    job.total_files.store(5, .release);
    job.state_atomic.store(@backingInt(move_job_mod.State.canceled), .release);
    try sm.move_jobs.put(1, job);
    try sm.torrent_move_jobs.put(session.info_hash_hex, 1);

    sm.endMoveJob(1);
    try std.testing.expectEqual(.@"error", session.state);
    try std.testing.expect(session.move_split);
    try std.testing.expect(!session.resume_after_move);
    try std.testing.expectEqualStrings(
        "the move to /new stopped after 2 of 5 files: canceled. Resume the torrent to move the rest, or move it to /old to undo it",
        session.error_message.?,
    );
    try sm.forgetMoveJob(1);
}

test "move job reverse map owns hash key bytes" {
    var sm = SessionManager.init(std.testing.allocator);
    defer sm.deinit();

    const original_hash = @as([40]u8, @splat('a'));
    var mutable_hash = original_hash;
    try sm.torrent_move_jobs.put(mutable_hash, 41);

    mutable_hash = @as([40]u8, @splat('b'));

    const got = sm.torrent_move_jobs.get(original_hash) orelse return error.MissingOwnedMoveJobKey;
    try std.testing.expectEqual(@as(MoveJobId, 41), got);
    try std.testing.expect(!sm.torrent_move_jobs.contains(mutable_hash));
}

test "checkTorrentShareLimit seeding time enforcement" {
    var sm = SessionManager.init(std.testing.allocator);
    defer sm.deinit();

    // Global seeding time limit: 60 minutes, action = pause
    sm.max_seeding_time_enabled = true;
    sm.max_seeding_time = 60;
    sm.max_ratio_act = 0;

    var session = DefaultTorrentSession{
        .allocator = std.testing.allocator,
        .torrent_bytes = &.{},
        .save_path = "",
        .info_hash = @as([20]u8, @splat(0)),
        .info_hash_hex = @as([40]u8, @splat('0')),
        .name = "test",
        .total_size = 1000,
        .piece_count = 10,
        .added_on = 0,
        .peer_id = @as([20]u8, @splat(0)),
        .tracker_key = @as([8]u8, @splat(0)),
    };

    // Seeding time below limit: no action
    var stats = Stats{ .state = .seeding, .progress = 1.0, .ratio = 0.5, .seeding_time = 30 * 60 }; // 30 min
    try std.testing.expectEqual(SessionManager.ShareLimitOutcome.none, sm.checkTorrentShareLimit(&session, stats));

    // Seeding time at limit: should pause (60 min = 3600 sec)
    stats.seeding_time = 60 * 60;
    try std.testing.expectEqual(SessionManager.ShareLimitOutcome.stop, sm.checkTorrentShareLimit(&session, stats));

    // Seeding time above limit
    stats.seeding_time = 90 * 60;
    try std.testing.expectEqual(SessionManager.ShareLimitOutcome.stop, sm.checkTorrentShareLimit(&session, stats));

    session.force_start = true;
    try std.testing.expectEqual(SessionManager.ShareLimitOutcome.none, sm.checkTorrentShareLimit(&session, stats));
    session.force_start = false;
    session.seeding_time_limit = std.math.maxInt(i64);
    try std.testing.expectEqual(SessionManager.ShareLimitOutcome.none, sm.checkTorrentShareLimit(&session, stats));
    session.seeding_time_limit = 0;
    stats.seeding_time = 0;
    try std.testing.expectEqual(SessionManager.ShareLimitOutcome.stop, sm.checkTorrentShareLimit(&session, stats));
}

test "checkTorrentShareLimit per-torrent override" {
    var sm = SessionManager.init(std.testing.allocator);
    defer sm.deinit();

    // Global ratio limit: 2.0
    sm.max_ratio_enabled = true;
    sm.max_ratio = 2.0;
    sm.max_ratio_act = 0;

    var session = DefaultTorrentSession{
        .allocator = std.testing.allocator,
        .torrent_bytes = &.{},
        .save_path = "",
        .info_hash = @as([20]u8, @splat(0)),
        .info_hash_hex = @as([40]u8, @splat('0')),
        .name = "test",
        .total_size = 1000,
        .piece_count = 10,
        .added_on = 0,
        .peer_id = @as([20]u8, @splat(0)),
        .tracker_key = @as([8]u8, @splat(0)),
    };

    // Per-torrent override: ratio_limit = 5.0 (higher than global)
    session.ratio_limit = 5.0;

    // Ratio 3.0 exceeds global (2.0) but not per-torrent (5.0): no action
    var stats = Stats{ .state = .seeding, .progress = 1.0, .ratio = 3.0, .seeding_time = 0 };
    try std.testing.expectEqual(SessionManager.ShareLimitOutcome.none, sm.checkTorrentShareLimit(&session, stats));

    // Ratio 5.0 meets per-torrent limit: should pause
    stats.ratio = 5.0;
    try std.testing.expectEqual(SessionManager.ShareLimitOutcome.stop, sm.checkTorrentShareLimit(&session, stats));

    // Per-torrent override: -1 = no limit (disables even global)
    session.ratio_limit = -1.0;
    stats.ratio = 100.0;
    try std.testing.expectEqual(SessionManager.ShareLimitOutcome.none, sm.checkTorrentShareLimit(&session, stats));
}

test "checkTorrentShareLimit disabled by default" {
    var sm = SessionManager.init(std.testing.allocator);
    defer sm.deinit();

    // All limits disabled (default)
    var session = DefaultTorrentSession{
        .allocator = std.testing.allocator,
        .torrent_bytes = &.{},
        .save_path = "",
        .info_hash = @as([20]u8, @splat(0)),
        .info_hash_hex = @as([40]u8, @splat('0')),
        .name = "test",
        .total_size = 1000,
        .piece_count = 10,
        .added_on = 0,
        .peer_id = @as([20]u8, @splat(0)),
        .tracker_key = @as([8]u8, @splat(0)),
    };

    // Even with high ratio and long seeding time, no action
    const stats = Stats{ .state = .seeding, .progress = 1.0, .ratio = 100.0, .seeding_time = 999999, .inactive_seeding_time = 999999 };
    try std.testing.expectEqual(SessionManager.ShareLimitOutcome.none, sm.checkTorrentShareLimit(&session, stats));
}

test "checkTorrentShareLimit inactive seeding time and per-torrent actions" {
    var sm = SessionManager.init(std.testing.allocator);
    defer sm.deinit();
    sm.max_inactive_seeding_time_enabled = true;
    sm.max_inactive_seeding_time = 30;
    sm.max_ratio_act = 0;

    var session = DefaultTorrentSession{
        .allocator = std.testing.allocator,
        .torrent_bytes = &.{},
        .save_path = "",
        .info_hash = @as([20]u8, @splat(0)),
        .info_hash_hex = @as([40]u8, @splat('0')),
        .name = "test",
        .total_size = 1000,
        .piece_count = 10,
        .added_on = 0,
        .peer_id = @as([20]u8, @splat(0)),
        .tracker_key = @as([8]u8, @splat(0)),
    };

    var stats = Stats{ .state = .seeding, .progress = 1.0, .ratio = 0, .seeding_time = 0, .inactive_seeding_time = 29 * 60 };
    try std.testing.expectEqual(SessionManager.ShareLimitOutcome.none, sm.checkTorrentShareLimit(&session, stats));
    stats.inactive_seeding_time = 30 * 60;
    try std.testing.expectEqual(SessionManager.ShareLimitOutcome.stop, sm.checkTorrentShareLimit(&session, stats));

    // Per-torrent limit wins over the global one.
    session.inactive_seeding_time_limit = 60;
    stats.inactive_seeding_time = 45 * 60;
    try std.testing.expectEqual(SessionManager.ShareLimitOutcome.none, sm.checkTorrentShareLimit(&session, stats));
    session.inactive_seeding_time_limit = 0;
    stats.inactive_seeding_time = 0;
    try std.testing.expectEqual(SessionManager.ShareLimitOutcome.stop, sm.checkTorrentShareLimit(&session, stats));

    session.force_start = true;
    try std.testing.expectEqual(SessionManager.ShareLimitOutcome.none, sm.checkTorrentShareLimit(&session, stats));
    session.force_start = false;

    // Global max_ratio_act codes: 0 stop, 1 remove, 2 super-seeding, 3 remove content.
    session.share_limit_action = .default;
    const global_cases = [_]struct { u8, SessionManager.ShareLimitOutcome }{
        .{ 0, .stop },
        .{ 1, .remove },
        .{ 2, .enable_super_seeding },
        .{ 3, .remove_with_content },
        .{ 9, .stop },
    };
    for (global_cases) |case| {
        sm.max_ratio_act = case[0];
        try std.testing.expectEqual(case[1], sm.checkTorrentShareLimit(&session, stats));
    }

    // Per-torrent actions override the global one.
    sm.max_ratio_act = 0;
    const action_cases = [_]struct { ShareLimitAction, SessionManager.ShareLimitOutcome }{
        .{ .default, .stop },
        .{ .stop, .stop },
        .{ .remove, .remove },
        .{ .remove_with_content, .remove_with_content },
        .{ .enable_super_seeding, .enable_super_seeding },
    };
    for (action_cases) |case| {
        session.share_limit_action = case[0];
        try std.testing.expectEqual(case[1], sm.checkTorrentShareLimit(&session, stats));
    }

    // Super-seeding is already on, so the action does not fire again.
    session.share_limit_action = .enable_super_seeding;
    session.super_seeding = true;
    try std.testing.expectEqual(SessionManager.ShareLimitOutcome.none, sm.checkTorrentShareLimit(&session, stats));
}

test "the walk that starts waiting torrents takes a part of the queue in each pass" {
    var sm = SessionManager.init(std.testing.allocator);
    defer sm.deinit();
    const count = 2 * start_walk_part + 7;
    for (0..count) |i| {
        var hash: [40]u8 = @splat('0');
        _ = try std.fmt.bufPrint(&hash, "{d:0>40}", .{i});
        _ = try sm.queue_manager.addTorrent(hash);
    }
    sm.starts_waiting = true;
    for (0..3) |pass| {
        try std.testing.expect(sm.isBusyStarting());
        sm.tickStarts();
        try std.testing.expectEqual(@min(count, (pass + 1) * start_walk_part), sm.start_steps);
    }
    try std.testing.expect(!sm.isBusyStarting());

    // A removal moves the others to places that the walk has passed.
    sm.starts_waiting = true;
    sm.tickStarts();
    sm.queue_manager.removeTorrent(sm.queue_manager.queue.items[0]);
    for (0..2) |_| sm.tickStarts();
    try std.testing.expect(sm.starts_waiting);
}

test "many sessions are stepped once a second, not on every pass" {
    const a = std.testing.allocator;
    const SimIO = @import("../io/sim_io.zig").SimIO;
    const SimLoop = event_loop_mod.EventLoopOf(SimIO);
    const SimSession = torrent_session_mod.TorrentSessionOf(SimIO);
    const SimManager = SessionManagerOf(SimIO);
    var loop = try SimLoop.initBareWithIOCapacity(a, try SimIO.init(a, .{}), 0, 1);
    defer loop.deinit();
    loop.clock = Clock.simAtMs(0);
    var sm = SimManager.init(a);
    defer sm.deinit();
    defer sm.sessions.clearRetainingCapacity();
    sm.shared_event_loop = &loop;

    const count = SessionScan.per_pass_max + 1;
    const sessions = try a.alloc(SimSession, count);
    defer a.free(sessions);
    for (sessions, 0..) |*session, i| {
        session.* = .{
            .allocator = a,
            .state = .paused,
            .torrent_bytes = "",
            .save_path = "",
            .info_hash = @splat(0),
            .info_hash_hex = undefined,
            .name = "",
            .total_size = 0,
            .piece_count = 0,
            .added_on = 0,
            .peer_id = @splat(0),
            .tracker_key = @splat(0),
            .shared_event_loop = &loop,
        };
        var suffix: [8]u8 = undefined;
        std.mem.writeInt(u64, &suffix, i, .big);
        @memcpy(session.info_hash[12..20], &suffix);
        session.info_hash_hex = std.fmt.bytesToHex(session.info_hash, .lower);
        try sm.sessions.put(&session.info_hash_hex, session);
    }

    // Start the one-second schedule; nothing has been stepped yet.
    _ = sm.tickSessions();
    try std.testing.expectEqual(@as(i64, std.time.ms_per_s), sm.step_scan.period_ms);
    try std.testing.expectEqual(@as(usize, 0), sm.step_steps);

    // The first pass after a period steps every session once.
    loop.clock.advanceMs(std.time.ms_per_s);
    _ = sm.tickSessions();
    try std.testing.expectEqual(@as(usize, count), sm.step_steps);

    // The next pass at the same millisecond steps no idle session.
    _ = sm.tickSessions();
    try std.testing.expectEqual(@as(usize, count), sm.step_steps);

    // One period later they are stepped again.
    loop.clock.advanceMs(std.time.ms_per_s);
    _ = sm.tickSessions();
    try std.testing.expectEqual(@as(usize, 2 * count), sm.step_steps);

    // A small collection is still stepped on every pass.
    for (sessions[1..]) |*session| _ = sm.sessions.remove(&session.info_hash_hex);
    _ = sm.tickSessions();
    try std.testing.expectEqual(@as(i64, 0), sm.step_scan.period_ms);
    const before = sm.step_steps;
    _ = sm.tickSessions();
    try std.testing.expectEqual(before + 1, sm.step_steps);
}

test "disk failure and completion step a large collection on the next pass" {
    const a = std.testing.allocator;
    const SimIO = @import("../io/sim_io.zig").SimIO;
    const SimLoop = event_loop_mod.EventLoopOf(SimIO);
    const SimSession = torrent_session_mod.TorrentSessionOf(SimIO);
    const SimManager = SessionManagerOf(SimIO);
    var loop = try SimLoop.initBareWithIOCapacity(a, try SimIO.init(a, .{}), 0, 1);
    defer loop.deinit();
    loop.clock = Clock.simAtMs(0);
    var sm = SimManager.init(a);
    defer sm.deinit();
    defer sm.sessions.clearRetainingCapacity();
    sm.shared_event_loop = &loop;

    const count = SessionScan.per_pass_max + 1;
    const sessions = try a.alloc(SimSession, count);
    defer a.free(sessions);
    for (sessions, 0..) |*session, i| {
        session.* = .{
            .allocator = a,
            .state = .paused,
            .torrent_bytes = "",
            .save_path = "",
            .info_hash = @splat(0),
            .info_hash_hex = undefined,
            .name = "",
            .total_size = 0,
            .piece_count = 0,
            .added_on = 0,
            .peer_id = @splat(0),
            .tracker_key = @splat(0),
            .shared_event_loop = &loop,
        };
        var suffix: [8]u8 = undefined;
        std.mem.writeInt(u64, &suffix, i, .big);
        @memcpy(session.info_hash[12..20], &suffix);
        session.info_hash_hex = std.fmt.bytesToHex(session.info_hash, .lower);
        try sm.sessions.put(&session.info_hash_hex, session);
    }
    // Start the one-second schedule.
    _ = sm.tickSessions();
    try std.testing.expectEqual(@as(usize, 0), sm.step_steps);
    defer if (sessions[0].error_message) |message| a.free(message);

    // A disk failure steps its torrent at once, not after the period.
    const failed = &sessions[0];
    const failed_tid = try loop.addTorrentContext(.{
        .shared_fds = &.{},
        .info_hash = failed.info_hash,
        .peer_id = @splat(0),
    });
    failed.torrent_id_in_shared = failed_tid;
    @import("../io/disk_io.zig").failTorrent(&loop, failed_tid, .{
        .operation = .write,
        .err = error.AccessDenied,
        .piece_index = 0,
    });
    try std.testing.expectEqual(@as(usize, 1), loop.urgent_torrents.items.len);
    _ = sm.tickSessions();
    try std.testing.expectEqual(@as(usize, 1), sm.step_steps);
    try std.testing.expectEqual(TorrentState.@"error", failed.state);

    // A completed download asks for the same immediate step.
    const completed = &sessions[1];
    const completed_tid = try loop.addTorrentContext(.{
        .shared_fds = &.{},
        .info_hash = completed.info_hash,
        .peer_id = @splat(0),
    });
    completed.torrent_id_in_shared = completed_tid;
    loop.noteSessionAttention(completed_tid);
    _ = sm.tickSessions();
    try std.testing.expectEqual(@as(usize, 2), sm.step_steps);

    // Busy sessions (such as forced rechecks) also step before the period.
    sm.noteBusy(&sessions[2]);
    _ = sm.tickSessions();
    try std.testing.expectEqual(@as(usize, 3), sm.step_steps);

    // The other idle sessions wait until the one-second scan.
    loop.clock.advanceMs(std.time.ms_per_s);
    _ = sm.tickSessions();
    try std.testing.expectEqual(@as(usize, 3 + count), sm.step_steps);
}

test "a hybrid torrent keyed by its v2 hash steps immediately on an urgent notification" {
    const a = std.testing.allocator;
    const SimIO = @import("../io/sim_io.zig").SimIO;
    const SimLoop = event_loop_mod.EventLoopOf(SimIO);
    const SimSession = torrent_session_mod.TorrentSessionOf(SimIO);
    const SimManager = SessionManagerOf(SimIO);
    var loop = try SimLoop.initBareWithIOCapacity(a, try SimIO.init(a, .{}), 0, 1);
    defer loop.deinit();
    loop.clock = Clock.simAtMs(0);
    var sm = SimManager.init(a);
    defer sm.deinit();
    defer sm.sessions.clearRetainingCapacity();
    sm.shared_event_loop = &loop;

    const count = SessionScan.per_pass_max + 2;
    const sessions = try a.alloc(SimSession, count);
    defer a.free(sessions);
    var v2: [32]u8 = undefined;
    for (&v2, 0..) |*byte, i| byte.* = @truncate(0x80 + i);
    const v2_truncated: [20]u8 = v2[0..20].*;
    for (sessions, 0..) |*session, i| {
        session.* = .{
            .allocator = a,
            .state = .paused,
            .torrent_bytes = "",
            .save_path = "",
            .info_hash = @splat(0x33),
            .info_hash_hex = undefined,
            .name = "",
            .total_size = 0,
            .piece_count = 0,
            .added_on = 0,
            .peer_id = @splat(0),
            .tracker_key = @splat(0),
            .shared_event_loop = &loop,
        };
        if (i == 0) {
            // A hybrid torrent added through a v2-only magnet is keyed by
            // its truncated v2 hash, which differs from its v1 info hash.
            session.info_hash_v2 = v2;
            session.info_hash_hex = std.fmt.bytesToHex(v2_truncated, .lower);
        } else if (i == 1) {
            // A paused v1-only magnet shares the hybrid's v1 info hash.
            session.info_hash_hex = std.fmt.bytesToHex(session.info_hash, .lower);
        } else {
            var suffix: [8]u8 = undefined;
            std.mem.writeInt(u64, &suffix, i, .big);
            @memcpy(session.info_hash[12..20], &suffix);
            session.info_hash_hex = std.fmt.bytesToHex(session.info_hash, .lower);
        }
        try sm.sessions.put(&session.info_hash_hex, session);
    }
    // Start the one-second schedule.
    _ = sm.tickSessions();
    try std.testing.expectEqual(@as(usize, 0), sm.step_steps);

    const hybrid = &sessions[0];
    const v1_twin = &sessions[1];
    try std.testing.expect(!std.mem.eql(u8, &hybrid.info_hash, &v2_truncated));
    try std.testing.expectEqual(hybrid.info_hash, v1_twin.info_hash);
    try std.testing.expect(v1_twin.torrent_id_in_shared == null);
    const tid = try loop.addTorrentContext(.{
        .shared_fds = &.{},
        .info_hash = hybrid.info_hash,
        .peer_id = @splat(0),
        .info_hash_v2 = v2_truncated,
    });
    hybrid.torrent_id_in_shared = tid;
    loop.noteSessionAttention(tid);
    _ = sm.tickSessions();
    try std.testing.expectEqual(@as(usize, 1), sm.step_steps);
}

test "torrents that wait for a check get their steps a part in each pass" {
    const count = 2 * busy_walk_part + 7;
    const sessions = try std.testing.allocator.alloc(DefaultTorrentSession, count);
    defer std.testing.allocator.free(sessions);
    var sm = SessionManager.init(std.testing.allocator);
    defer sm.deinit();
    defer sm.sessions.clearRetainingCapacity();
    for (sessions, 0..) |*session, i| {
        session.* = .{
            .allocator = std.testing.allocator,
            .state = .checking,
            .torrent_bytes = "",
            .save_path = "",
            .info_hash = @splat(0),
            .info_hash_hex = undefined,
            .name = "",
            .total_size = 0,
            .piece_count = 0,
            .added_on = 0,
            .peer_id = @splat(0),
            .tracker_key = @splat(0),
        };
        _ = try std.fmt.bufPrint(&session.info_hash_hex, "{d:0>40}", .{i});
        try sm.sessions.put(&session.info_hash_hex, session);
        try sm.busy.put(std.testing.allocator, session.info_hash_hex, {});
    }
    for (1..5) |pass| {
        _ = sm.tickSessions();
        try std.testing.expectEqual(pass * busy_walk_part, sm.busy_steps);
    }
    // Every one gets its turn, also the last in the walk.
    sessions[0].state = .paused;
    for (0..3) |_| _ = sm.tickSessions();
    try std.testing.expectEqual(count - 1, sm.busy.count());
}

test "torrents that are due together ask their trackers a part in each pass" {
    const count = 3 * tracker_requests_max;
    var sessions: [count]DefaultTorrentSession = undefined;
    var sm = SessionManager.init(std.testing.allocator);
    defer sm.deinit();
    defer sm.sessions.clearRetainingCapacity();
    for (&sessions, 0..) |*session, i| {
        session.* = .{
            .allocator = std.testing.allocator,
            .state = .seeding,
            .torrent_bytes = "",
            .save_path = "",
            .info_hash = @splat(0),
            .info_hash_hex = undefined,
            .name = "",
            .total_size = 0,
            .piece_count = 0,
            .added_on = 0,
            .peer_id = @splat(0),
            .tracker_key = @splat(0),
            .next_announce_time = .init(std.math.maxInt(i64)),
            // Their trackers are off.
            .disable_trackers = i < tracker_requests_max,
        };
        _ = try std.fmt.bufPrint(&session.info_hash_hex, "{d:0>40}", .{i});
        try sm.sessions.put(&session.info_hash_hex, session);
    }
    for ([_]usize{ 1, 2, 2 }) |parts| {
        sm.active_scan = .{ .period_ms = 0 };
        sm.tickActiveSessions();
        var asked: usize = 0;
        for (&sessions) |*session| asked += @intFromBool(session.last_scrape_time > 0);
        try std.testing.expectEqual(parts * tracker_requests_max, asked);
    }
}
