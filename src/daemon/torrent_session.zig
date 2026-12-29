const std = @import("std");
const log = @import("logging").scoped(.torrent_session);
const Clock = @import("../runtime/clock.zig").Clock;
const posix = @import("posix_compat");
const fs = @import("fs_compat");
const session_mod = @import("../torrent/session.zig");
const storage = @import("../storage/root.zig");
const tracker = @import("../tracker/root.zig");
const event_loop_mod = @import("../io/event_loop.zig");
const net = @import("net_compat");
const sync = @import("sync_compat");
const DefaultEventLoop = event_loop_mod.EventLoop;
const backend = @import("../io/backend.zig");
const disk_failure = @import("../io/disk_failure.zig");
const disk_io = @import("../io/disk_io.zig");
const file_space = @import("../io/file_space.zig");
const FileSpace = file_space.FileSpace;
const MoveJob = storage.move_job.MoveJob;
const have = @import("../io/have.zig");
const PieceTracker = @import("../torrent/piece_tracker.zig").PieceTracker;
const file_priority = @import("../torrent/file_priority.zig");
const FilePriority = file_priority.FilePriority;
const peer_id_mod = @import("../torrent/peer_id.zig");
const magnet_mod = @import("../torrent/magnet.zig");
const ResumeDb = storage.resume_state.ResumeDb;
const torrent_store = storage.torrent_store;
const SuspectFiles = @import("suspect_files.zig").SuspectFiles;
const torrent_store_writer = storage.torrent_store_writer;
const TorrentStoreWriter = torrent_store_writer.TorrentStoreWriter;
const DhtEngine = @import("../dht/dht.zig").DhtEngine;
const http_executor_mod = @import("../io/http_executor.zig");
const Url = @import("../net/url.zig").Url;
const udp_tracker_executor_mod = @import("../tracker/udp_executor.zig");
const TorrentId = @import("../io/event_loop.zig").TorrentId;
const Bitfield = @import("../bitfield.zig").Bitfield;
const WebSeedManager = @import("../net/web_seed.zig").WebSeedManager;
const UncheckedPieces = @import("../io/unchecked_pieces.zig").UncheckedPieces;
pub const ShareLimitAction = @import("../share_limit_action.zig").ShareLimitAction;

/// Mutable tracker URL storage. Tracks user-added, user-removed,
/// and user-edited tracker URLs as overlays on top of the metainfo
/// announce-list. Persisted to SQLite via the `tracker_overrides` table.
pub const TrackerOverrides = struct {
    /// URLs added by the user (not in metainfo). Each entry is (url, tier).
    added: std.ArrayList(TrackerEntry) = std.ArrayList(TrackerEntry).empty,
    /// URLs from metainfo that the user wants removed.
    removed: std.ArrayList([]const u8) = std.ArrayList([]const u8).empty,
    /// URL replacements: orig_url -> new_url.
    edits: std.ArrayList(TrackerEdit) = std.ArrayList(TrackerEdit).empty,

    pub const TrackerEntry = struct {
        url: []const u8,
        tier: u32,
    };

    pub const TrackerEdit = struct {
        orig_url: []const u8,
        new_url: []const u8,
    };

    pub fn deinit(self: *TrackerOverrides, allocator: std.mem.Allocator) void {
        for (self.added.items) |entry| allocator.free(entry.url);
        self.added.deinit(allocator);
        for (self.removed.items) |url| allocator.free(url);
        self.removed.deinit(allocator);
        for (self.edits.items) |edit| {
            allocator.free(edit.orig_url);
            allocator.free(edit.new_url);
        }
        self.edits.deinit(allocator);
    }

    /// Check if a URL is in the removed list.
    pub fn isRemoved(self: *const TrackerOverrides, url: []const u8) bool {
        for (self.removed.items) |removed_url| {
            if (std.mem.eql(u8, removed_url, url)) return true;
        }
        return false;
    }

    /// Get the replacement URL for an edited tracker, or null if not edited.
    pub fn getEdit(self: *const TrackerOverrides, orig_url: []const u8) ?[]const u8 {
        for (self.edits.items) |edit| {
            if (std.mem.eql(u8, edit.orig_url, orig_url)) return edit.new_url;
        }
        return null;
    }

    /// The form in which the resume DB keeps them. The strings are borrowed.
    pub fn toList(self: *const TrackerOverrides, allocator: std.mem.Allocator) ![]torrent_store.TrackerOverride {
        const list = try allocator.alloc(
            torrent_store.TrackerOverride,
            self.added.items.len + self.removed.items.len + self.edits.items.len,
        );
        var filled: usize = 0;
        for (self.added.items) |entry| {
            list[filled] = .{ .url = entry.url, .tier = entry.tier, .action = "add", .orig_url = null };
            filled += 1;
        }
        for (self.removed.items) |url| {
            list[filled] = .{ .url = url, .tier = 0, .action = "remove", .orig_url = null };
            filled += 1;
        }
        for (self.edits.items) |edit| {
            list[filled] = .{ .url = edit.new_url, .tier = 0, .action = "edit", .orig_url = edit.orig_url };
            filled += 1;
        }
        return list;
    }

    /// Copies the strings. An unknown action is left out.
    pub fn fromList(allocator: std.mem.Allocator, list: []const torrent_store.TrackerOverride) !TrackerOverrides {
        var result: TrackerOverrides = .{};
        errdefer result.deinit(allocator);
        for (list) |override| {
            const url = try allocator.dupe(u8, override.url);
            errdefer allocator.free(url);
            if (std.mem.eql(u8, override.action, "add")) {
                try result.added.append(allocator, .{ .url = url, .tier = override.tier });
            } else if (std.mem.eql(u8, override.action, "remove")) {
                try result.removed.append(allocator, url);
            } else if (std.mem.eql(u8, override.action, "edit") and override.orig_url != null) {
                const orig_url = try allocator.dupe(u8, override.orig_url.?);
                errdefer allocator.free(orig_url);
                try result.edits.append(allocator, .{ .orig_url = orig_url, .new_url = url });
            } else allocator.free(url);
        }
        return result;
    }

    /// Get the highest tier number across metainfo + added trackers.
    pub fn maxAddedTier(self: *const TrackerOverrides) u32 {
        var max: u32 = 0;
        for (self.added.items) |entry| {
            if (entry.tier > max) max = entry.tier;
        }
        return max;
    }
};

pub const State = enum {
    checking,
    metadata_fetching,
    downloading,
    seeding,
    paused,
    stopped,
    queued,
    @"error",
};

/// qBittorrent's one-shot `torrents/add` stop conditions.
pub const StopCondition = enum {
    none,
    metadata_received,
    files_checked,

    /// qBittorrent 5.3.2 matches these names case-sensitively. Any other
    /// value, including an empty one, means `None`.
    pub fn parse(text: []const u8) StopCondition {
        if (std.mem.eql(u8, text, "MetadataReceived")) return .metadata_received;
        if (std.mem.eql(u8, text, "FilesChecked")) return .files_checked;
        return .none;
    }
};

pub const TransferCounters = struct {
    download_speed: u64,
    upload_speed: u64,
    total_downloaded: u64,
    total_uploaded: u64,
    /// Bytes transferred in this daemon run. Unlike the lifetime totals, these
    /// do not include `baseline_*` loaded from the resume DB and they survive a
    /// pause/resume within the run.
    session_downloaded: u64 = 0,
    session_uploaded: u64 = 0,
};

pub const SyncTorrent = struct {
    revision: u64,
    counters: TransferCounters,
    stats: ?Stats,
};

/// Torrent fields used before a list page calls getStats on its rows.
pub const ListFields = struct {
    auto_tmm: bool = false,
    name: []const u8,
    category: []const u8,
    tags: []const u8,
    has_metadata: bool,
    is_private: bool,
    added_on: i64,
    time_active: i64 = 0,
    total_size: u64,
    force_start: bool,
    state: State = .stopped,
    progress: f64 = 0,
    moving: bool = false,
    download_speed: u64 = 0,
    upload_speed: u64 = 0,

    pub const Options = struct {
        state: bool,
        speed: bool,
        moving: bool,
    };
};

pub const Stats = struct {
    auto_tmm: bool = false,
    state: State,
    progress: f64,
    download_speed: u64 = 0,
    upload_speed: u64 = 0,
    pieces_have: u32 = 0,
    pieces_total: u32 = 0,
    /// Bytes selected by the current wanted-piece mask. null means unknown and
    /// callers should fall back to total_size.
    wanted_size: ?u64 = null,
    total_size: u64 = 0,
    bytes_downloaded: u64 = 0,
    bytes_uploaded: u64 = 0,
    total_downloaded: u64 = 0,
    total_uploaded: u64 = 0,
    /// Transferred bytes in this daemon run, excluding data that was already on
    /// disk and excluding `baseline_*` restored from the resume DB.
    session_downloaded: u64 = 0,
    session_uploaded: u64 = 0,
    /// Monotonic seconds while running (checking, fetching metadata,
    /// downloading or seeding), excluding stopped, queued, errored and offline
    /// time. Kept across restarts.
    time_active: i64 = 0,
    total_wasted: u64 = 0,
    peers_connected: u16 = 0,
    /// Connected peers that are seeds, and those that are not. qBittorrent's
    /// `num_seeds`/`num_leechs`; `scrape_complete`/`scrape_incomplete` are the
    /// swarm-wide tracker numbers.
    seeds_connected: u16 = 0,
    leechers_connected: u16 = 0,
    name: []const u8 = "",
    info_hash_hex: [40]u8 = @as([40]u8, @splat('0')),
    save_path: []const u8 = "",
    download_path: []const u8 = "",
    /// Where the content is right now, if different from save_path.
    storage_path: ?[]const u8 = null,
    added_on: i64 = 0,
    error_msg: ?[]const u8 = null,
    /// Per-torrent download speed limit (bytes/sec). 0 = unlimited.
    dl_limit: u64 = 0,
    /// Per-torrent upload speed limit (bytes/sec). 0 = unlimited.
    ul_limit: u64 = 0,
    /// Estimated seconds remaining. null if unknown or not downloading.
    eta: ?u64 = null,
    /// Share ratio as qBittorrent reports it (upload / downloaded, with the
    /// verified-size fallback); -1 for an unreachable ratio.
    ratio: f64 = 0.0,
    /// Whether sequential download mode is enabled.
    sequential_download: bool = false,
    /// Whether the first and last pieces of each file come first.
    first_last_piece_prio: bool = false,
    /// Whether the torrent ignores the queue limits.
    force_start: bool = false,
    /// Whether a job is moving the files.
    moving: bool = false,
    /// Whether this is a private torrent (BEP 27).
    is_private: bool = false,
    /// Whether the info dictionary is known. False for a new magnet link.
    has_metadata: bool = false,
    comment: []const u8 = "",
    created_by: []const u8 = "",
    creation_date: ?i64 = null,
    piece_size: u32 = 0,
    /// Path of the content below the save path: the file, or the folder of all
    /// the files. Empty without metadata. A rename changes only `name`.
    content_name: []const u8 = "",
    /// Top folder of the content, or empty for a single file.
    root_name: []const u8 = "",
    /// Last time that any data moved, or the time of the add.
    last_activity: i64 = 0,
    /// Seconds until the next announce, 0 if none is planned.
    reannounce_in: i64 = 0,
    connections_limit: u32 = 0,
    /// Limits in force: the torrent's own, or else the global ones. -1 for none.
    max_ratio: f64 = -1,
    max_seeding_time: i64 = -1,
    max_inactive_seeding_time: i64 = -1,
    /// Whether BEP 16 super-seeding is enabled.
    super_seeding: bool = false,
    /// BEP 21: whether we are a partial seed (upload_only). All wanted
    /// files are complete but not all pieces in the torrent.
    partial_seed: bool = false,
    /// Tracker scrape result: seeders, leechers, snatches.
    scrape_complete: u32 = 0,
    scrape_incomplete: u32 = 0,
    scrape_downloaded: u32 = 0,
    /// Category assigned to this torrent (empty string if none).
    category: []const u8 = "",
    /// Comma-separated tags assigned to this torrent (empty string if none).
    tags: []const u8 = "",

    // ── Metadata fetch progress (BEP 9 magnet links) ────
    /// Total metadata size in bytes (0 if not yet known).
    metadata_size: u32 = 0,
    /// Number of metadata pieces received so far.
    metadata_pieces_received: u32 = 0,
    /// Total number of metadata pieces needed.
    metadata_pieces_total: u32 = 0,
    /// Number of peers attempted for metadata download.
    metadata_peers_attempted: u32 = 0,
    /// Number of peers that support ut_metadata.
    metadata_peers_with_metadata: u32 = 0,
    /// BEP 52: full v2 info-hash (32 bytes, SHA-256). null for pure v1.
    info_hash_v2: ?[32]u8 = null,
    /// See `TorrentSession.info_hash_v1`.
    info_hash_v1: ?[20]u8 = null,
    /// Queue position (1-based). 0 means not queued or queueing disabled.
    queue_position: u32 = 0,
    /// Per-torrent ratio limit override (-2 = use global, -1 = no limit, >=0 = specific).
    ratio_limit: f64 = -2.0,
    /// Per-torrent seeding time limit override in minutes (-2 = use global, -1 = no limit, >=0 = specific).
    seeding_time_limit: i64 = -2,
    /// Per-torrent inactive seeding time limit override in minutes (-2 = use global, -1 = no limit, >=0 = specific).
    inactive_seeding_time_limit: i64 = -2,
    /// Per-torrent action at a share limit; `.default` uses the global one.
    share_limit_action: ShareLimitAction = .default,
    has_tracker_error: bool = false,
    has_tracker_warning: bool = false,
    has_other_announce_error: bool = false,
    /// Timestamp when the torrent completed downloading (0 if not yet complete).
    completion_on: i64 = 0,
    /// Seeding time in seconds (time since completion). Keeps its value while
    /// the torrent is stopped.
    seeding_time: i64 = 0,
    /// Monotonic seconds while seeding without payload upload. Pauses when
    /// not running and keeps its value across restarts.
    inactive_seeding_time: i64 = 0,
    availability: f64 = 0,
    popularity: f64 = 0,
    /// Trackers in use, after the user's changes. The first one is the primary
    /// tracker. Valid until the next call to getStats for this torrent.
    trackers: []const []const u8 = &.{},
    /// Number of files in this torrent.
    num_files: u32 = 0,
};

/// Stack-allocated bump-arena size for tracker announce parsing
/// (Stage 2 zero-alloc plan). Compact peers are 6 B (IPv4) or 18 B (IPv6);
/// 64 KiB covers ~10K compact-IPv4 peers plus dict overhead — well past
/// realistic tracker responses.
const tracker_announce_arena_bytes = 64 * 1024;
const qbt_seconds_per_month: i64 = 2_629_746;
pub const default_announce_interval_seconds: u32 = 1800;
pub const min_announce_interval_seconds: u32 = 300;

fn qbtPopularity(ratio: f64, active_seconds: i64) f64 {
    if (active_seconds <= 0) return 0;
    const active_months = @as(f64, @floatFromInt(active_seconds)) / @as(f64, @floatFromInt(qbt_seconds_per_month));
    if (active_months <= 0) return 0;
    return ratio / active_months;
}

/// qBittorrent 5.1.4 pairs `all_time_upload` with a download denominator that
/// carries a "seeder who lost their stats" fallback: when lifetime transferred
/// download is under 1% of the data done, the verified size stands in instead.
/// With no download at all, an upload gives an unreachable ratio (-1), and no
/// upload gives 0.
fn qbtRatio(total_uploaded: u64, total_downloaded: u64, total_done: u64) f64 {
    const download = if (@as(f64, @floatFromInt(total_downloaded)) < @as(f64, @floatFromInt(total_done)) * 0.01)
        total_done
    else
        total_downloaded;
    if (download == 0) return if (total_uploaded == 0) 0.0 else -1.0;
    return @as(f64, @floatFromInt(total_uploaded)) / @as(f64, @floatFromInt(download));
}

const SettingName = std.meta.FieldEnum(torrent_store.Patch);

pub fn TorrentSessionOf(comptime IO: type) type {
    return struct {
        const Self = @This();
        const EventLoop = event_loop_mod.EventLoopOf(IO);
        const StartWorkers = EventLoop.StartWorkers;

        /// Whoever deletes the files of removed torrents.
        pub const OldFiles = struct {
            context: *anyopaque,
            /// Whether files may be deleted at the places where `session` has
            /// its own. It must not touch them before that is over.
            in_way: *const fn (context: *anyopaque, session: *const Self) bool,
            /// Two different torrents must not write to the same temporary file.
            check_stage: ?*const fn (context: *anyopaque, session: *const Self) anyerror!void = null,
        };
        const PieceStore = storage.writer.PieceStoreOf(IO);
        pub const HttpExecutor = http_executor_mod.HttpExecutorOf(IO);
        const UdpTrackerExecutor = udp_tracker_executor_mod.UdpTrackerExecutorOf(IO);
        const AsyncRecheck = EventLoop.AsyncRecheck;
        const AsyncMetadataFetch = EventLoop.AsyncMetadataFetch;

        allocator: std.mem.Allocator,
        mutex: sync.Mutex = .{},
        state: State = .stopped,
        torrent_bytes: []const u8,
        save_path: []const u8,
        roots: storage.path_confinement.Roots = .{},
        /// Owned. A setting captured at add time, even after relocation.
        download_path: []const u8 = "",
        /// Owned. Nonempty while save_path points to the incomplete directory.
        final_path: []const u8 = "",

        // Parsed metadata
        info_hash: [20]u8,
        info_hash_hex: [40]u8,
        name: []const u8,
        total_size: u64,
        piece_count: u32,
        added_on: i64,
        peer_id: [20]u8,
        tracker_key: [8]u8,
        /// Assigned by the manager on the first sync read of this session.
        sync_instance: u64 = 0,

        // BEP 52: full v2 info-hash (32 bytes, SHA-256). null for pure v1.
        info_hash_v2: ?[32]u8 = null,
        /// Only for a hybrid torrent whose link had just the v2 hash. Its
        /// `info_hash` stays the start of that one, by which API clients know it.
        info_hash_v1: ?[20]u8 = null,

        // Runtime state (created on start, freed on stop)
        session: ?session_mod.Session = null,
        piece_tracker: ?PieceTracker = null,
        store: ?PieceStore = null,
        shared_fds: ?[]posix.fd_t = null,
        /// Device identity per file, borrowed by the event loop context.
        shared_file_devices: ?[]?disk_failure.StorageDevice = null,
        /// By file index. Empty if no file was skipped at the start.
        file_space: []FileSpace = &.{},
        shared_event_loop: ?*EventLoop = null,
        tracker_executor: ?*HttpExecutor = null,
        udp_tracker_executor: ?*UdpTrackerExecutor = null,
        torrent_id_in_shared: ?TorrentId = null,
        last_detached_torrent_id: ?TorrentId = null,
        pending_peers: ?[]PendingPeer = null, // peers waiting for main thread to add
        pending_seed_setup: bool = false, // signals main thread to set up seed mode
        /// What the start worker made. The worker writes it before
        /// `start_job` is done; after that it belongs to the main thread.
        started: ?(anyerror!Started) = null,
        /// Set with `started` if that is an error and it came from the disk.
        start_failure: ?disk_failure.Failure = null,
        /// The finished pieces while there is no piece tracker: before the first
        /// start, and between a stop and the next start.
        resume_pieces: ?Bitfield = null,
        dht_registered: bool = false, // whether DHT requestPeers has been called
        start_job: StartWorkers.Job = .{},
        /// `start_job` is not submitted yet, see `old_files` and `start_after`.
        waits_for_old_files: bool = false,
        old_files: ?OldFiles = null,
        dht_wants_peers: bool = false, // as the DHT engine knows it
        /// The last search on the DHT, as the resume DB knows it. 0 for none.
        dht_searched_on: i64 = 0,
        /// The last run of the daemon had this torrent, and this run did not
        /// stop it. It keeps its place among the DHT searches.
        continues_last_run: bool = false,
        /// Requests that this session has with a tracker executor. Their
        /// callbacks use the session, so all of them are cancelled before it
        /// leaves the event loop. Belongs to the event-loop thread.
        tracker_requests: std.ArrayList(TrackerRequest) = .empty,
        /// The swarms that this torrent has announced itself to, as
        /// `membershipKey`. `leaveTrackers` says goodbye to these.
        memberships: std.ArrayList(u64) = .empty,
        /// Only this tracker may supply peers or scrape counts for this private
        /// torrent. Borrows the owned URL from `tracker_statuses`.
        private_tracker: ?[]const u8 = null,
        tracker_statuses: std.StringHashMapUnmanaged(TrackerStatus) = .empty,
        /// A tracker is tried once in a failover pass, in tier order. A reply
        /// or an exhausted pass starts a new pass.
        private_tracker_pass: u64 = 1,
        announce_interval: std.atomic.Value(u32) = std.atomic.Value(u32).init(default_announce_interval_seconds),
        next_announce_time: std.atomic.Value(i64) = std.atomic.Value(i64).init(0),
        /// The event that no tracker has confirmed yet. The next announce
        /// repeats it.
        unconfirmed_event: ?tracker.announce.Request.Event = null,
        /// The torrent became complete and no tracker has confirmed that. Another
        /// announce can be in flight at that moment, or come first after a pause.
        completion_unconfirmed: bool = false,
        /// What was changed in this process. The start of a new torrent must not
        /// replace it by what the resume DB had before.
        changed_settings: std.EnumSet(SettingName) = .empty,
        /// Whether a tracker answered the current announce round.
        announce_answered: bool = false,
        /// Announce rounds since a tracker answered.
        failed_announces: u5 = 0,
        /// One-shot request set only by explicit force-recheck fallback paths.
        /// Normal add/start/restart must not infer recheck from files on disk.
        startup_recheck_requested: bool = false,
        /// Pieces whose fsync had not succeeded when the torrent was detached
        /// from the event loop (pause or disk error). They are not in the
        /// resume DB; the next start syncs them and reads them back before
        /// trusting them.
        unverified_pieces: ?Bitfield = null,
        /// Set for a torrent that was added with `skip_checking`, until all its
        /// pieces were checked. Before the first start it only means that the
        /// start need not check the files if they are complete.
        unchecked: ?UncheckedPieces = null,
        /// The start waits until the resume DB has this change.
        start_after: ?torrent_store_writer.Ticket = null,
        /// Starting storage must wait until the resume DB knows its new root.
        staging_saved_first: ?torrent_store_writer.Ticket = null,
        /// The next recheck must see the disk, not the page cache.
        bypass_page_cache: bool = false,
        /// The files were created once. A start does not create them again,
        /// because the disk may only be missing.
        files_created: bool = false,
        /// One-shot request to create missing files after all.
        recreate_files: bool = false,

        /// Writes this torrent to the resume DB. SQLite must not run on the
        /// event-loop thread.
        store_writer: ?*TorrentStoreWriter = null,
        suspect_files: ?*SuspectFiles = null,
        /// The resume DB has this torrent. Until then nothing is saved.
        stored: bool = false,
        /// The resume DB has this torrent, but it cannot be used. `error_message`
        /// says why. Nothing starts or changes it, and nothing of it is saved, so
        /// that a later version may still load it. The user can only remove it.
        is_unloadable: bool = false,
        /// What the resume DB knew has been taken over. From now on this
        /// session is newer.
        resume_loaded: bool = false,
        /// Finished pieces that the writer has not taken yet.
        unsaved_pieces: std.ArrayList(u32) = .empty,
        saved_totals: torrent_store.TransferStats = .{},
        /// The resume DB lists pieces in doubt.
        doubt_saved: bool = false,
        /// Doubt state changed since the last successful `saveDoubt`.
        doubt_dirty: bool = true,
        /// Event-loop torrent the last successful doubt save was for.
        saved_doubt_tid: ?TorrentId = null,
        /// Event-loop context lifetime covered by the last successful save.
        saved_doubt_context_epoch: u64 = 0,
        /// `pending_resume_gen` covered by the last successful doubt save.
        saved_doubt_pending_gen: u64 = 0,
        /// `startup_recheck_requested` covered by the last successful save.
        saved_doubt_needs_recheck: bool = false,

        // Lifetime transfer stats baseline loaded from DB on startup.
        // Current session totals (from event loop peers) are added on top.
        baseline_uploaded: u64 = 0,
        baseline_downloaded: u64 = 0,
        baseline_wasted: u64 = 0,

        // Metainfo flags
        is_private: bool = false,

        // Config
        port: u16 = 6881,
        /// Skip tracker announces and rely on DHT/PEX for peer discovery.
        /// Set from config.network.disable_trackers. Private torrents ignore this.
        disable_trackers: bool = false,
        /// Default tracker announce interval, in seconds, used until a tracker
        /// response supplies an interval and as the HTTP fallback value.
        default_announce_interval: u32 = default_announce_interval_seconds,
        /// Minimum periodic announce interval, in seconds. Tracker-provided
        /// intervals are clamped to this floor.
        min_announce_interval: u32 = min_announce_interval_seconds,
        max_peers: u32 = 50,
        hasher_threads: u32 = 4,
        resume_db_path: ?[*:0]const u8 = null,

        // Per-torrent speed limits (bytes/sec, 0 = unlimited)
        dl_limit: u64 = 0,
        ul_limit: u64 = 0,

        // Per-torrent share limits (-2 = use global, -1 = disabled, >=0 = override)
        /// Ratio limit override. -2 = use global setting, -1 = no limit, >=0 = specific limit.
        ratio_limit: f64 = -2.0,
        /// Seeding time limit override in minutes. -2 = use global, -1 = no limit, >=0 = specific.
        seeding_time_limit: i64 = -2,
        /// Inactive seeding time limit override in minutes. -2 = use global, -1 = no limit, >=0 = specific.
        inactive_seeding_time_limit: i64 = -2,
        /// Action at a share limit; `.default` uses the global `max_ratio_act`.
        share_limit_action: ShareLimitAction = .default,

        /// Timestamp when the torrent completed downloading (all pieces have).
        /// 0 means not yet completed. Used to compute seeding time accurately.
        completion_on: i64 = 0,
        /// What `isFinished` said when the piece tracker was freed.
        was_finished: ?bool = null,

        // Sequential download mode (stored, but actual piece picking depends on workstream B)
        sequential_download: bool = false,

        /// Download the first and last pieces of each file before the rest.
        first_last_piece_prio: bool = false,

        /// Ignore the queue limits.
        force_start: bool = false,

        /// One-shot add-time stop request. Not persisted: a daemon restart
        /// before it fires keeps the torrent running under its stored state.
        stop_condition: StopCondition = .none,

        /// A stop that came while the torrent was being checked. The main loop
        /// applies it when the check ends, before any announce.
        pause_requested: bool = false,

        /// The restorer made it.
        from_last_run: bool = false,

        /// Start again when the running move ends.
        resume_after_move: bool = false,
        /// The user stopped it. An error can hide that from `state`.
        stopped_by_user: bool = false,

        /// Apply the running move without waiting for a commit request.
        commit_move: bool = false,
        /// Where the files belong once a move is over, or "". Owned, and also in
        /// the resume DB. Without a job this is a move that did not end well: a
        /// resume or the next start of the daemon repeats it.
        move_target: []const u8 = "",
        move_purpose: torrent_store.MovePurpose = .move_to_final,
        auto_tmm: bool = false,
        placement_frozen: bool = false,
        placement_queued: bool = false,
        placement_node: std.DoublyLinkedList.Node = .{},
        /// Some files may be only at `move_target`, and the others at `save_path`.
        move_split: bool = false,
        /// The user wants a recheck, but the move has to end first.
        recheck_after_move: bool = false,

        /// Last time that any data moved. 0 until then.
        last_activity: i64 = 0,

        /// Finished intervals, including partial seeds. Only whole seconds go
        /// to the resume DB. The monotonic start belongs to this process.
        seeded_ms: i64 = 0,
        seeding_since_ms: ?i64 = null,
        saved_seeding_time: i64 = 0,

        /// Running seeding seconds with no payload uploaded in the interval.
        /// An upload resets it to zero; leaving seeding for downloading resets
        /// it too. Pauses and downtime preserve it.
        inactive_ms: i64 = 0,
        inactive_since_ms: ?i64 = null,
        saved_inactive_time: i64 = 0,
        /// Total uploaded bytes already observed while seeding. A growth resets
        /// the inactive timer.
        inactive_upload_seen: u64 = 0,

        /// Bytes transferred this daemon run that were already folded into the
        /// lifetime baselines by a pause/detach. They reset on restart and are
        /// never written to the resume DB, so `downloaded_session` /
        /// `uploaded_session` report this run only.
        session_flushed_downloaded: u64 = 0,
        session_flushed_uploaded: u64 = 0,

        /// Active intervals, mirroring `seeded_ms`. Whole seconds go to the
        /// resume DB; the monotonic start belongs to this process. Counts while
        /// running: checking, fetching metadata, downloading or seeding. Not
        /// while stopped, queued, errored or offline.
        active_ms: i64 = 0,
        active_since_ms: ?i64 = null,
        saved_active_time: i64 = 0,

        // BEP 16: super-seeding mode (initial seed optimization)
        super_seeding: bool = false,

        // Per-file priorities: 0=skip, 1=normal, 6=high, 7=max (stored, actual selective
        // download depends on workstream B). null means all files are normal priority.
        file_priorities: ?[]u8 = null,
        /// For the start worker, because the user may change the others meanwhile.
        start_priorities: ?[]FilePriority = null,

        error_message: ?[]const u8 = null,

        // Category and tags
        category: ?[]const u8 = null,
        tags: std.ArrayList([]const u8) = std.ArrayList([]const u8).empty,
        /// Pre-computed comma-separated tags string for Stats serialization.
        tags_string: ?[]const u8 = null,

        // Tracker URL overrides (user-added/removed/edited trackers, persisted in SQLite)
        // These are applied on top of the metainfo's announce-list.
        tracker_overrides: TrackerOverrides = .{},

        /// Derived URLs and tiers. The strings are borrowed from their sources.
        effective_trackers: std.MultiArrayList(TrackerOverrides.TrackerEntry) = .{},
        /// Null until the effective tracker list has been built successfully.
        effective_tracker_source_hash: ?u64 = null,

        // Connection diagnostics (updated from event loop callbacks)
        conn_attempts: u64 = 0,
        conn_failures: u64 = 0,
        conn_timeout_failures: u64 = 0,
        conn_refused_failures: u64 = 0,

        // Scrape state
        scrape_result: ?tracker.scrape.ScrapeResult = null,
        last_scrape_time: i64 = 0,

        // Magnet link state (BEP 9)
        is_magnet: bool = false,
        /// The link itself. Empty for a .torrent file.
        magnet_uri: []const u8 = "",
        magnet_trackers: ?[]const []const u8 = null,
        /// Everyone who may have the metadata. They stay after a failed try,
        /// because the seeder may be back later.
        magnet_peers: std.ArrayList(MagnetPeer) = .empty,
        /// The name is from the user or the link. As in qBittorrent, the metadata
        /// does not change it.
        keep_name: bool = false,

        const MagnetPeer = struct {
            address: net.Address,
            /// The running fetch has it.
            asked: bool = false,
            answers_over_utp: bool = false,
            failures: u5 = 0,
            retry_time: i64 = 0,
        };
        const max_magnet_peers = 512;

        /// For the download, once the torrent is loaded.
        pub const PendingPeer = struct { address: net.Address, answers_over_utp: bool = false };

        /// Seconds until the first retry of an announce without an answer. It
        /// doubles from there up to the announce interval.
        const announce_retry_s: i64 = 30;
        /// The same for each peer that did not give the metadata. The first retry
        /// is soon: a client that connects to us at the same moment refuses our
        /// connection, and would accept the next one.
        const metadata_retry_s: i64 = 5;
        const max_metadata_retry_s: i64 = 15 * 60;

        const TrackerRequest = struct {
            kind: Kind,
            swarm_hash: [20]u8,
            /// Borrows the status map key until the request ends or is cancelled.
            tracker_url: []const u8,
            handle: Handle,
            /// For an announce: the member that it is about.
            membership: u64 = 0,
            begins_membership: bool = false,
            /// Part of a round, which is an announce to all trackers. Its answers
            /// decide when the next round is. The other announces go to one new
            /// tracker, and change nothing for the rest.
            in_round: bool = false,

            const Kind = enum { announce, scrape };
            const Handle = union(enum) { http: HttpExecutor.Handle, udp: UdpTrackerExecutor.Handle };
        };

        pub const TrackerStatus = @import("../tracker/status.zig").TrackerStatus;

        pub fn createFromMagnet(
            allocator: std.mem.Allocator,
            random: *@import("../runtime/random.zig").Random,
            magnet_uri: []const u8,
            save_path: []const u8,
            masquerade_as: ?[]const u8,
        ) !Self {
            const parsed = try magnet_mod.parse(allocator, magnet_uri);
            errdefer parsed.deinit(allocator);

            const owned_save_path = try allocator.dupe(u8, save_path);
            errdefer allocator.free(owned_save_path);

            const owned_uri = try allocator.dupe(u8, magnet_uri);
            errdefer allocator.free(owned_uri);

            const link_name = parsed.display_name orelse "";
            const has_name = link_name.len > 0;
            const owned_name = if (has_name)
                try allocator.dupe(u8, link_name)
            else
                try allocator.dupe(u8, &std.fmt.bytesToHex(parsed.info_hash, .lower));
            errdefer allocator.free(owned_name);

            // We take ownership of the tracker URLs from the parsed magnet
            // (they are already heap-allocated by magnet.parse).
            const trackers = parsed.trackers;

            // Free display_name since we duped it above. Don't free trackers -- we own them now.
            if (parsed.display_name) |dn| allocator.free(dn);
            // Don't call parsed.deinit() -- we stole trackers ownership.

            return .{
                .allocator = allocator,
                .torrent_bytes = &.{}, // no torrent bytes yet
                .save_path = owned_save_path,
                .info_hash = parsed.info_hash,
                .info_hash_hex = std.fmt.bytesToHex(parsed.info_hash, .lower),
                .name = owned_name,
                .total_size = 0, // unknown until metadata fetched
                .piece_count = 0, // unknown until metadata fetched
                .added_on = Clock.realClock().now(),
                .peer_id = try peer_id_mod.generate(random, masquerade_as),
                .tracker_key = tracker.announce.Request.generateKey(random),
                .info_hash_v2 = parsed.info_hash_v2,
                .is_magnet = true,
                .magnet_uri = owned_uri,
                .keep_name = has_name,
                .magnet_trackers = if (trackers.len > 0) trackers else null,
            };
        }

        pub fn create(
            allocator: std.mem.Allocator,
            random: *@import("../runtime/random.zig").Random,
            torrent_bytes: []const u8,
            save_path: []const u8,
            masquerade_as: ?[]const u8,
        ) !Self {
            const owned_bytes = try allocator.dupe(u8, torrent_bytes);
            errdefer allocator.free(owned_bytes);

            const meta = try @import("../torrent/metainfo.zig").parse(allocator, owned_bytes);
            defer @import("../torrent/metainfo.zig").freeMetainfo(allocator, meta);

            const owned_save_path = try allocator.dupe(u8, save_path);
            errdefer allocator.free(owned_save_path);

            const owned_name = try allocator.dupe(u8, meta.name);
            errdefer allocator.free(owned_name);

            return .{
                .allocator = allocator,
                .torrent_bytes = owned_bytes,
                .save_path = owned_save_path,
                .info_hash = meta.info_hash,
                .info_hash_hex = std.fmt.bytesToHex(meta.info_hash, .lower),
                .name = owned_name,
                .total_size = meta.totalSize(),
                .piece_count = try meta.pieceCount(),
                .added_on = Clock.realClock().now(),
                .peer_id = try peer_id_mod.generate(random, masquerade_as),
                .tracker_key = tracker.announce.Request.generateKey(random),
                .is_private = meta.private,
                .info_hash_v2 = meta.info_hash_v2,
            };
        }

        /// For a saved torrent of which nothing but the hash is known. See
        /// `is_unloadable`.
        pub fn createUnknown(
            allocator: std.mem.Allocator,
            random: *@import("../runtime/random.zig").Random,
            info_hash: [20]u8,
            save_path: []const u8,
            masquerade_as: ?[]const u8,
        ) !Self {
            const hex = std.fmt.bytesToHex(info_hash, .lower);
            const owned_save_path = try allocator.dupe(u8, save_path);
            errdefer allocator.free(owned_save_path);
            const name = try allocator.dupe(u8, &hex);
            errdefer allocator.free(name);
            return .{
                .allocator = allocator,
                .torrent_bytes = &.{},
                .save_path = owned_save_path,
                .info_hash = info_hash,
                .info_hash_hex = hex,
                .name = name,
                .total_size = 0,
                .piece_count = 0,
                .added_on = 0,
                .peer_id = try peer_id_mod.generate(random, masquerade_as),
                .tracker_key = tracker.announce.Request.generateKey(random),
            };
        }

        /// For a hybrid torrent that came from a link with only its v2 hash.
        pub fn nameByV2Hash(self: *Self) void {
            self.info_hash_v1 = self.info_hash;
            self.info_hash = self.info_hash_v2.?[0..20].*;
            self.info_hash_hex = std.fmt.bytesToHex(self.info_hash, .lower);
        }

        pub fn deinit(self: *Self) void {
            self.stop();
            if (self.resume_pieces) |*rp| rp.deinit(self.allocator);
            if (self.unverified_pieces) |*up| up.deinit(self.allocator);
            if (self.unchecked) |*unchecked| unchecked.pieces.deinit(self.allocator);
            self.unsaved_pieces.deinit(self.allocator);
            self.allocator.free(self.magnet_uri);
            if (self.pending_peers) |pp| self.allocator.free(pp);
            self.allocator.free(self.save_path);
            self.allocator.free(self.download_path);
            self.allocator.free(self.final_path);
            if (self.move_target.len > 0) self.allocator.free(self.move_target);
            self.allocator.free(self.name);
            if (self.file_priorities) |fp| self.allocator.free(fp);
            if (self.start_priorities) |fp| self.allocator.free(fp);
            if (self.error_message) |msg| self.allocator.free(msg);
            if (self.category) |cat| self.allocator.free(cat);
            for (self.tags.items) |tag| self.allocator.free(tag);
            self.tags.deinit(self.allocator);
            if (self.tags_string) |ts| self.allocator.free(ts);
            self.tracker_overrides.deinit(self.allocator);
            self.deinitTrackerState();
            // Magnet-specific cleanup
            if (self.magnet_trackers) |trackers| {
                for (trackers) |tr| self.allocator.free(tr);
                self.allocator.free(trackers);
            }
            self.magnet_peers.deinit(self.allocator);
            if (self.session) |loaded| loaded.deinit(self.allocator);
            if (self.torrent_bytes.len > 0) self.allocator.free(self.torrent_bytes);
        }

        /// Start in daemon mode with the configured shared event loop.
        pub fn start(self: *Self) void {
            self.mutex.lock();
            defer self.mutex.unlock();
            self.startLocked();
        }

        fn startLocked(self: *Self) void {
            if (self.state == .downloading or self.state == .seeding or self.state == .checking or self.state == .metadata_fetching) return;
            if (self.error_message != null) self.savePatch(.{ .error_message = "" });
            self.clearErrorMessage();
            if (self.shared_event_loop == null) {
                self.state = .@"error";
                if (self.error_message == null) {
                    self.error_message = std.fmt.allocPrint(self.allocator, "shared event loop required", .{}) catch null;
                }
                return;
            }

            self.beginActive();

            // A magnet link has nothing to load. See `advanceMagnet`.
            if (self.is_magnet and self.torrent_bytes.len == 0) {
                self.state = .metadata_fetching;
                self.unconfirmed_event = .started;
                self.next_announce_time.store(0, .release);
                for (self.magnet_peers.items) |*peer| {
                    peer.asked = false;
                    peer.failures = 0;
                    peer.retry_time = 0;
                }
                return;
            }
            self.startLoading();
        }

        /// Load the metainfo, the files and the resume state on a worker.
        fn startLoading(self: *Self) void {
            self.state = .checking;
            self.start_failure = null;
            self.copyPriorities() catch {
                self.endActive();
                self.state = .@"error";
                return;
            };
            self.waits_for_old_files = true;
            self.submitStart();
            if (self.waits_for_old_files) log.info("waiting for deletion of removed torrent files", .{ .info_hash = self.info_hash_hex });
        }

        /// The next `advance` tries again if old files are in the way.
        fn submitStart(self: *Self) void {
            if (self.old_files) |old| if (old.in_way(old.context, self)) return;
            if (!self.settleStagingLocation()) return;
            if (self.start_after) |ticket| if (self.store_writer.?.status(ticket) == .waiting) return;
            self.start_after = null;
            self.waits_for_old_files = false;
            if (self.areFilesSuspect()) self.bypass_page_cache = true;
            const workers = self.shared_event_loop.?.getStartWorkers() catch {
                self.endActive();
                self.state = .@"error";
                return;
            };
            workers.submit(&self.start_job, runStartJob) catch {
                self.endActive();
                self.state = .@"error";
            };
        }

        fn settleStagingLocation(self: *Self) bool {
            if (self.staging_saved_first) |ticket| {
                switch (self.store_writer.?.status(ticket)) {
                    .waiting => return false,
                    .saved => {},
                    .rejected => {
                        self.staging_saved_first = null;
                        self.allocator.free(self.save_path);
                        self.save_path = self.final_path;
                        self.final_path = "";
                        self.setErrorLocked("cannot save the incomplete download location", .{});
                        return false;
                    },
                }
                self.staging_saved_first = null;
            }
            return true;
        }

        /// The first start found no pre-existing data at the final destination.
        fn stageDownloadLocked(self: *Self) !void {
            if (self.old_files) |old| if (old.check_stage) |check| try check(old.context, self);
            const path = try self.allocator.dupe(u8, self.download_path);
            errdefer self.allocator.free(path);
            if (self.store_writer) |writer| if (self.stored) {
                self.staging_saved_first = try writer.submit(.{ .update = .{
                    .info_hash = self.info_hash,
                    .patch = .{ .save_path = path, .final_path = self.save_path },
                } });
            };
            self.final_path = self.save_path;
            self.save_path = path;
            self.waits_for_old_files = true;
            if (self.pause_requested) {
                self.pause_requested = false;
                self.state = .paused;
            }
        }

        fn areFilesSuspect(self: *const Self) bool {
            const suspects = self.suspect_files orelse return false;
            return if (self.firstFile()) |file| suspects.has(self.save_path, file) else false;
        }

        fn firstFile(self: *const Self) ?[]const u8 {
            const loaded = if (self.session) |*session| session else return null;
            return if (loaded.manifest.files.len > 0) loaded.manifest.files[0].relative_path else null;
        }

        /// These files are synced, and their pages dropped.
        fn clearSuspicion(self: *Self, fds: []const posix.fd_t) void {
            const suspects = self.suspect_files orelse return;
            const file = self.firstFile() orelse return;
            // Not the skipped files, which are not open.
            for (fds, self.session.?.manifest.files) |fd, entry| if (fd == -1 and entry.length > 0) return;
            suspects.forget(self.info_hash, self.save_path, file);
        }

        /// For whoever uses these files after this torrent.
        pub fn noteSuspectFiles(self: *Self) void {
            const suspects = self.suspect_files orelse return;
            const file = self.firstFile() orelse return;
            suspects.note(self.info_hash, self.save_path, file);
            if (self.move_target.len > 0) suspects.note(self.info_hash, self.move_target, file);
        }

        /// Whether the page cache may have data of this torrent that the disk does
        /// not have, or has not yet.
        pub fn hasSuspectPages(self: *Self) bool {
            if (self.bypass_page_cache) return true;
            const sel = self.shared_event_loop orelse return false;
            const id = self.torrent_id_in_shared orelse return false;
            const tc = sel.getTorrentContext(id) orelse return false;
            return tc.dirty_writes_since_sync > 0 or tc.pending_resume_durability.items.len > 0 or sel.isWriting(id);
        }

        fn copyPriorities(self: *Self) !void {
            if (self.start_priorities) |old| self.allocator.free(old);
            self.start_priorities = null;
            const raw = self.file_priorities orelse return;
            const copy = try self.allocator.alloc(FilePriority, raw.len);
            for (raw, copy) |from, *to| to.* = apiPriorityToEnum(from);
            self.start_priorities = copy;
        }

        /// Do what is due. The main loop calls this on every pass.
        pub fn advance(self: *Self) void {
            if (self.checkDiskFailure()) return;
            if (!self.settleStagingLocation()) return;
            switch (self.state) {
                .checking => if (self.waits_for_old_files) self.submitStart() else {
                    _ = self.integrateIntoEventLoop();
                },
                .metadata_fetching => self.advanceMagnet(),
                .downloading, .seeding, .paused, .stopped, .queued, .@"error" => {},
            }
            // A stop that came during the check: apply it before the torrent
            // gets peers or announces.
            self.applyPauseRequest();

            self.recheckIfWrong();

            const sel = self.shared_event_loop orelse return;
            switch (self.state) {
                .downloading, .seeding => if (self.pending_peers != null and sel.peer_count < sel.max_connections) {
                    _ = self.addPeersToEventLoop();
                },
                .checking, .metadata_fetching => {},
                .paused, .stopped, .queued, .@"error" => return,
            }
            // Do not wait for the tracker, which may take minutes to answer.
            // Private torrents (BEP 27) are refused in `dhtRegisterPeers`.
            if (self.dht_registered) return;
            if (sel.dht_engine) |engine| {
                if (!self.dhtRegisterPeers(engine)) return;
                self.dht_registered = true;
                self.dht_wants_peers = false;
                self.tellDhtOfPeers();
                log.info("registered torrent for DHT peer search", .{ .info_hash = self.info_hash_hex });
            }
        }

        pub fn pause(self: *Self) void {
            switch (self.state) {
                .downloading, .seeding, .metadata_fetching => {},
                .queued => {
                    self.endActive();
                    self.state = .paused;
                    return;
                },
                .checking => {
                    self.endActive();
                    if (self.waits_for_old_files) self.state = .paused else self.pause_requested = true;
                    return;
                },
                .paused, .stopped, .@"error" => {
                    self.endActive();
                    return;
                },
            }
            self.endSeeding();
            self.endActive();
            self.state = .paused;
            self.leaveTrackers();
            self.detachFromSharedEventLoop(.sync_pieces);
            // Wait for background thread to exit
            self.start_job.cancel();
        }

        /// Whether nothing is left to download, as far as is known. A torrent that
        /// is not loaded yet counts as what it was before.
        pub fn isFinished(self: *Self) bool {
            if (self.state == .seeding) return true;
            if (self.piece_tracker) |*pt| return pt.isComplete();
            return self.was_finished orelse (self.completion_on > 0);
        }

        /// Apply a stop that came during a check. The main loop calls this after
        /// the check and before the torrent gets peers or announces.
        pub fn applyPauseRequest(self: *Self) void {
            if (!self.pause_requested or self.state == .checking) return;
            self.pause_requested = false;
            if (self.pending_peers) |peers| {
                self.allocator.free(peers);
                self.pending_peers = null;
            }
            self.pause();
        }

        /// The one-shot stop condition was met. Caller holds the mutex and
        /// the torrent is not attached to the event loop.
        fn finishStopConditionLocked(self: *Self) void {
            self.stop_condition = .none;
            self.stopped_by_user = true;
            self.endSeeding();
            self.endActive();
            self.state = .paused;
            self.leaveTrackers();
            self.cancelTrackerRequests();
            self.stopDhtSearch();
            self.savePatch(.{ .run_state = .stopped });
        }

        fn seedingClock(self: *const Self) Clock {
            return if (self.shared_event_loop) |el| el.clock else .real;
        }

        fn seedingMs(self: *const Self) i64 {
            const since = self.seeding_since_ms orelse return self.seeded_ms;
            return self.seeded_ms +| @max(0, self.seedingClock().monotonicMs() -| since);
        }

        fn seedingSeconds(self: *const Self) i64 {
            return @divTrunc(self.seedingMs(), std.time.ms_per_s);
        }

        fn endSeeding(self: *Self) void {
            if (self.seeding_since_ms != null) {
                self.seeded_ms = self.seedingMs();
                self.seeding_since_ms = null;
                self.saveSeedingTime(.now);
            }
            self.endInactiveSeeding();
        }

        /// Spread checkpoints over five minutes even if all seeds started
        /// together. A clean stop always saves the final whole seconds.
        pub fn saveSeedingTime(self: *Self, when: enum { periodic, now }) void {
            const seconds = self.seedingSeconds();
            if (seconds == self.saved_seeding_time) return;
            if (when == .periodic) {
                const interval = 5 * std.time.s_per_min;
                const offset = std.mem.readInt(u16, self.info_hash[0..2], .little) % interval;
                if (@divTrunc(seconds + offset, interval) == @divTrunc(self.saved_seeding_time + offset, interval)) return;
            }
            const update = torrent_store.Change{ .update = .{ .info_hash = self.info_hash, .patch = .{ .seeding_time = seconds } } };
            if (self.save(update)) self.saved_seeding_time = seconds;
        }

        // ── Inactive seeding time (monotonic while seeding without uploads) ──

        fn inactiveMs(self: *const Self) i64 {
            const since = self.inactive_since_ms orelse return self.inactive_ms;
            return self.inactive_ms +| @max(0, self.seedingClock().monotonicMs() -| since);
        }

        pub fn inactiveSeedingSeconds(self: *const Self) i64 {
            return @divTrunc(self.inactiveMs(), std.time.ms_per_s);
        }

        /// End the current inactive interval while keeping the elapsed seconds.
        fn endInactiveSeeding(self: *Self) void {
            if (self.inactive_since_ms == null) return;
            self.inactive_ms = self.inactiveMs();
            self.inactive_since_ms = null;
            self.saveInactiveSeedingTime(.now);
        }

        /// Leaving seeding for downloading forgets the previous inactive run.
        fn resetInactiveSeeding(self: *Self) void {
            self.inactive_ms = 0;
            self.inactive_since_ms = null;
            self.saveInactiveSeedingTime(.now);
        }

        /// Spread checkpoints over five minutes like `saveSeedingTime`.
        pub fn saveInactiveSeedingTime(self: *Self, when: enum { periodic, now }) void {
            const seconds = self.inactiveSeedingSeconds();
            if (seconds == self.saved_inactive_time) return;
            if (when == .periodic) {
                const interval = 5 * std.time.s_per_min;
                const offset = std.mem.readInt(u16, self.info_hash[0..2], .little) % interval;
                if (@divTrunc(seconds + offset, interval) == @divTrunc(self.saved_inactive_time + offset, interval)) return;
            }
            const update = torrent_store.Change{ .update = .{ .info_hash = self.info_hash, .patch = .{ .inactive_seeding_time = seconds } } };
            if (self.save(update)) self.saved_inactive_time = seconds;
        }

        /// Reset the inactive timer when any payload byte was uploaded while
        /// seeding. The main loop calls this while a torrent is running.
        pub fn observeUpload(self: *Self) void {
            if (self.state != .seeding) return;
            const total = self.baseline_uploaded +| self.speedStats().ul_total;
            if (total <= self.inactive_upload_seen) {
                self.inactive_upload_seen = total;
                return;
            }
            self.inactive_upload_seen = total;
            self.inactive_ms = 0;
            if (self.pause_requested) {
                self.inactive_since_ms = null;
            } else {
                self.inactive_since_ms = self.seedingClock().monotonicMs();
            }
            self.saveInactiveSeedingTime(.now);
        }

        // ── Active time (monotonic, excluding stopped/paused/offline time) ────

        fn activeClock(self: *const Self) Clock {
            return if (self.shared_event_loop) |el| el.clock else .real;
        }

        fn activeMs(self: *const Self) i64 {
            const since = self.active_since_ms orelse return self.active_ms;
            return self.active_ms +| @max(0, self.activeClock().monotonicMs() -| since);
        }

        pub fn activeSeconds(self: *const Self) i64 {
            return @divTrunc(self.activeMs(), std.time.ms_per_s);
        }

        /// Start an active interval. Called when the torrent starts running,
        /// including the startup check and metadata fetch.
        fn beginActive(self: *Self) void {
            if (self.pause_requested) return;
            if (self.active_since_ms == null) self.active_since_ms = self.activeClock().monotonicMs();
        }

        /// End the current active interval and save the accrued whole seconds.
        fn endActive(self: *Self) void {
            if (self.active_since_ms == null) return;
            self.active_ms = self.activeMs();
            self.active_since_ms = null;
            self.saveActiveTime(.now);
        }

        /// End the current interval without a database write. Used when a
        /// stopped torrent is checked and must stay inactive.
        pub fn dropActiveInterval(self: *Self) void {
            if (self.active_since_ms == null) return;
            self.active_ms = self.activeMs();
            self.active_since_ms = null;
        }

        /// Spread checkpoints over five minutes like `saveSeedingTime`. A clean
        /// stop always saves the final whole seconds.
        pub fn saveActiveTime(self: *Self, when: enum { periodic, now }) void {
            const seconds = self.activeSeconds();
            if (seconds == self.saved_active_time) return;
            if (when == .periodic) {
                const interval = 5 * std.time.s_per_min;
                const offset = std.mem.readInt(u16, self.info_hash[0..2], .little) % interval;
                if (@divTrunc(seconds + offset, interval) == @divTrunc(self.saved_active_time + offset, interval)) return;
            }
            const update = torrent_store.Change{ .update = .{ .info_hash = self.info_hash, .patch = .{ .active_time = seconds } } };
            if (self.save(update)) self.saved_active_time = seconds;
        }

        /// Record that data moved. The main loop calls this every few seconds.
        pub fn noteActivity(self: *Self) void {
            const sel = self.shared_event_loop orelse return;
            const tid = self.torrent_id_in_shared orelse return;
            const speed = sel.getSpeedStats(tid);
            if (speed.dl_speed > 0 or speed.ul_speed > 0) {
                self.last_activity = Clock.realClock().now();
            }
        }

        /// For a new torrent: seed its files without a check if they are complete.
        /// Has no effect on a magnet link, whose files are not known yet.
        pub fn skipCheck(self: *Self) !void {
            std.debug.assert(!self.files_created and self.unchecked == null);
            if (self.piece_count == 0) return;
            var pieces = try Bitfield.init(self.allocator, self.piece_count);
            for (0..self.piece_count) |piece| pieces.set(@intCast(piece)) catch unreachable;
            self.unchecked = .{ .pieces = pieces };
        }

        fn loadSession(self: *const Self) !session_mod.Session {
            // saveHashes can replace the outer bytes for v2 and hybrid.
            if (self.info_hash_v2 == null) return session_mod.Session.loadBorrowedV1(self.allocator, self.torrent_bytes, self.save_path);
            return session_mod.Session.load(self.allocator, self.torrent_bytes, self.save_path);
        }

        /// Read the metainfo of a torrent that is not started, so that its
        /// files, trackers and comment can be shown. Does not use the disk.
        pub fn loadMetainfo(self: *Self) !void {
            if (self.session != null or self.torrent_bytes.len == 0) return;
            self.session = try self.loadSession();
            self.invalidateEffectiveTrackers();
        }

        /// Start a paused torrent, or retry one that stopped with an error.
        pub fn unpause(self: *Self) void {
            self.pause_requested = false;
            if (self.state == .checking or self.state == .metadata_fetching) {
                self.beginActive();
                return;
            }
            if (self.state != .paused and self.state != .@"error") return;
            self.start_job.cancel();
            self.stopInternal();
            self.start();
        }

        fn clearErrorMessage(self: *Self) void {
            if (self.error_message) |msg| self.allocator.free(msg);
            self.error_message = null;
        }

        /// Show why this torrent stopped. It must not be attached to the event
        /// loop.
        pub fn setError(self: *Self, comptime format: []const u8, args: anytype) void {
            self.mutex.lock();
            defer self.mutex.unlock();
            self.setErrorLocked(format, args);
        }

        /// Turn an error that no longer applies into an ordinary stop.
        pub fn clearError(self: *Self) void {
            self.mutex.lock();
            defer self.mutex.unlock();
            if (self.state != .@"error") return;
            self.clearErrorMessage();
            self.state = .paused;
        }

        fn setErrorLocked(self: *Self, comptime format: []const u8, args: anytype) void {
            self.endSeeding();
            self.endActive();
            self.clearErrorMessage();
            self.error_message = std.fmt.allocPrint(self.allocator, format, args) catch null;
            self.state = .@"error";
            self.leaveTrackers();
        }

        /// Stop this torrent if the event loop reported a disk failure for
        /// it. Called on every main-loop pass, because the failure is found
        /// inside I/O callbacks where the torrent cannot be torn down.
        /// Returns true if the torrent was stopped.
        pub fn checkDiskFailure(self: *Self) bool {
            const sel = self.shared_event_loop orelse return false;
            const tid = self.torrent_id_in_shared orelse return false;
            const tc = sel.getTorrentContext(tid) orelse return false;
            const failure = tc.disk.failure orelse return false;

            {
                self.mutex.lock();
                defer self.mutex.unlock();
                // A force-recheck is cut short; run it on resume.
                if (self.state == .checking) {
                    self.startup_recheck_requested = true;
                    self.doubt_dirty = true;
                }
                self.enterDiskError(failure);
            }
            self.detachFromSharedEventLoop(.drop_pieces);
            return true;
        }

        /// Caller must hold `self.mutex`.
        fn noteUnverified(self: *Self, pieces: []const u32) void {
            if (pieces.len == 0) return;
            self.doubt_dirty = true;
            if (self.unverified_pieces == null) {
                self.unverified_pieces = Bitfield.init(self.allocator, self.piece_count) catch {
                    self.startup_recheck_requested = true;
                    self.bypass_page_cache = true;
                    return;
                };
            }
            for (pieces) |piece_index| self.unverified_pieces.?.set(piece_index) catch {};
            self.bypass_page_cache = true;
        }

        /// Remember the finished pieces beyond the life of the piece tracker,
        /// except those in doubt.
        fn keepFinishedPieces(self: *Self) void {
            const tracker_now = &(self.piece_tracker orelse return);
            var pieces = Bitfield.init(self.allocator, self.piece_count) catch {
                self.startup_recheck_requested = true;
                self.doubt_dirty = true;
                return;
            };
            for (0..self.piece_count) |i| {
                const piece: u32 = @intCast(i);
                const in_doubt = if (self.unverified_pieces) |doubt| doubt.has(piece) else false;
                if (!in_doubt and tracker_now.isPieceComplete(piece)) pieces.set(piece) catch unreachable;
            }
            if (self.resume_pieces) |*old| old.deinit(self.allocator);
            self.resume_pieces = pieces;
        }

        fn describeFileOutsideFolder(self: *Self, path: []const u8) ?[]const u8 {
            const loaded = if (self.session) |*s| s else return null;
            const old_path = (storage.manifest.pathWithoutFolder(self.allocator, loaded.manifest, loaded.metainfo) catch return null) orelse return null;
            defer self.allocator.free(old_path);
            return std.fmt.allocPrint(self.allocator, "the file belongs at {s} but is at {s}, where an older version put it. Move it, and start the torrent again", .{ path, old_path }) catch null;
        }

        /// Show `failure` as the reason this torrent stopped. Caller must
        /// hold `self.mutex` and detach the torrent if it is attached.
        fn enterDiskError(self: *Self, failure: disk_failure.Failure) void {
            self.endSeeding();
            self.endActive();
            const path = if (failure.file_index) |file_index|
                if (self.session) |*s| s.manifest.files[file_index].full_path else self.save_path
            else
                self.save_path;
            self.clearErrorMessage();
            self.error_message = if (failure.err == error.FileOutsideFolder)
                self.describeFileOutsideFolder(path)
            else
                std.fmt.allocPrint(self.allocator, "{f}", .{failure.report(path)}) catch null;
            self.state = .@"error";
            log.warn("torrent stopped", .{
                .info_hash = self.info_hash_hex,
                .reason = self.error_message orelse @errorName(failure.err),
            });

            self.leaveTrackers();

            self.bypass_page_cache = true;
            if (failure.operation == .write or failure.operation == .sync) self.noteSuspectFiles();
            // A failed open says nothing about files that were fine before.
            if (failure.operation != .open and failure.storageMayHaveChanged()) {
                self.startup_recheck_requested = true;
                self.doubt_dirty = true;
            }
            if (self.pending_peers) |peers| self.allocator.free(peers);
            self.pending_peers = null;
            self.pending_seed_setup = false;

            // A file that did not open is tried again after a restart of the
            // daemon, because the disk may be there by then. After the other
            // errors the user must look first.
            if (failure.operation != .open) self.savePatch(.{ .error_message = self.error_message orelse @errorName(failure.err) });
            self.saveDoubt();
        }

        pub fn stop(self: *Self) void {
            self.endSeeding();
            self.endActive();
            self.start_job.cancel();
            self.detachFromSharedEventLoop(.drop_pieces);
            self.stopInternal();
            self.state = .stopped;
        }

        /// Called by the main thread after the background init thread completes
        /// and the session is in .checking state. Starts async piece recheck
        /// on the event loop. Returns true if recheck was started.
        pub fn integrateIntoEventLoop(self: *Self) bool {
            // Snapshot state under lock, then release before starting async
            // operations whose completion callbacks will re-acquire the mutex.
            const Action = enum { none, recheck, skip_recheck };
            var action: Action = .none;
            var sel_ptr: ?*EventLoop = null;
            var candidates: ?*const Bitfield = null;

            {
                self.mutex.lock();
                defer self.mutex.unlock();

                if (!self.start_job.isDone()) return false;
                sel_ptr = self.shared_event_loop;
                if (sel_ptr == null) return false;

                self.adoptStarted() catch |err| {
                    if (err == error.UseDownloadPath) {
                        self.stageDownloadLocked() catch |write_error|
                            self.setErrorLocked("cannot prepare the incomplete download location: {t}", .{write_error});
                        return false;
                    }
                    if (err == error.FilesIncomplete) {
                        self.startWithCheckLocked();
                        return false;
                    }
                    if (self.start_failure) |failure| {
                        self.enterDiskError(failure);
                    } else {
                        self.setErrorLocked("{s}", .{@errorName(err)});
                    }
                    return false;
                };

                if (self.state == .checking and self.session != null and self.shared_fds != null) {
                    if (self.startup_recheck_requested) {
                        self.startup_recheck_requested = false;
                        self.doubt_dirty = true;
                        action = .recheck;
                    } else if (self.unverified_pieces) |*pieces| {
                        action = .recheck;
                        candidates = pieces;
                    } else {
                        // The resume DB is right about files that this torrent
                        // created, and a new torrent without files has no piece.
                        action = .skip_recheck;
                    }
                }
            }

            const sel = sel_ptr orelse return false;

            switch (action) {
                .recheck => {
                    // A full recheck trusts nothing. Otherwise only the
                    // pieces in doubt are read, and the resume DB covers
                    // the rest.
                    const known: ?*const Bitfield = if (candidates == null)
                        null
                    else if (self.resume_pieces) |*rp| rp else null;
                    sel.startRecheckOf(
                        &self.session.?,
                        self.shared_fds.?,
                        self.shared_file_devices orelse &.{},
                        0,
                        known,
                        candidates,
                        onRecheckComplete,
                        @ptrCast(self),
                    ) catch {
                        self.mutex.lock();
                        defer self.mutex.unlock();
                        self.endActive();
                        self.state = .@"error";
                        self.error_message = std.fmt.allocPrint(self.allocator, "failed to start async recheck", .{}) catch null;
                        return false;
                    };
                    return true;
                },
                .skip_recheck => {
                    self.mutex.lock();
                    defer self.mutex.unlock();
                    return self.finishStartupWithoutRecheckLocked();
                },
                .none => return false,
            }
        }

        /// For a torrent of the last run: take the pieces it had finished, so
        /// that its progress shows before it starts. The caller holds the only
        /// reference to this session. Takes over `pieces`.
        pub fn setFinishedPieces(self: *Self, pieces: Bitfield) !void {
            std.debug.assert(self.resume_pieces == null);
            self.resume_pieces = pieces;
            _ = try self.trackKnownPieces();
            if (self.piece_tracker.?.isFullComplete()) self.session.?.freePieces();
            _ = self.applyFilePriorities();
        }

        /// Make a PieceTracker from `resume_pieces`, which it replaces. Returns the
        /// size of the finished pieces.
        fn trackKnownPieces(self: *Self) !u64 {
            const session = &self.session.?;
            var bytes_complete: u64 = 0;
            var empty_bf: Bitfield = undefined;
            var empty_bf_active = false;
            defer if (empty_bf_active) empty_bf.deinit(self.allocator);

            const initial_bf: *const Bitfield = if (self.resume_pieces) |*rp| blk: {
                var idx: u32 = 0;
                while (idx < session.pieceCount()) : (idx += 1) {
                    if (rp.has(idx)) {
                        bytes_complete += session.layout.pieceSize(idx) catch 0;
                    }
                }
                break :blk rp;
            } else blk: {
                empty_bf = try Bitfield.init(self.allocator, session.pieceCount());
                empty_bf_active = true;
                break :blk &empty_bf;
            };

            const pt = try PieceTracker.init(
                self.allocator,
                session.pieceCount(),
                session.layout.piece_length,
                session.totalSize(),
                initial_bf,
                bytes_complete,
            );
            self.piece_tracker = pt;

            if (self.resume_pieces) |*rp| {
                rp.deinit(self.allocator);
                self.resume_pieces = null;
            }

            return bytes_complete;
        }

        /// Create the PieceTracker without reading data from disk. Caller must
        /// hold `self.mutex`. Used for trusted fast-resume state and normal
        /// fresh/startup downloads.
        fn finishStartupWithoutRecheckLocked(self: *Self) bool {
            const session = &(self.session orelse return false);

            const bytes_complete = self.trackKnownPieces() catch return false;
            if (self.stop_condition == .files_checked) {
                self.finishStopConditionLocked();
                return true;
            }
            if (bytes_complete == session.totalSize()) {
                self.beginSeeding();
                self.pending_seed_setup = true;
                // Phase 2 of the piece-hash lifecycle: skip-recheck with
                // full bitfield means we trust resume DB the torrent is
                // already verified. The seeder never consults piece hashes
                // (peers verify with their own copy), so drop the table now.
                session.freePieces();
            } else {
                self.state = .downloading;
                self.resetInactiveSeeding();
                self.beginActive();
            }

            if (self.pending_peers == null) {
                self.pending_peers = self.allocator.alloc(PendingPeer, 0) catch null;
            }
            return true;
        }

        /// Called by the main thread to add peers to the event loop after
        /// recheck completes and the session transitions to downloading/seeding.
        /// Returns true if peers were added.
        pub fn addPeersToEventLoop(self: *Self) bool {
            self.mutex.lock();
            defer self.mutex.unlock();
            const sel = self.shared_event_loop orelse {
                log.warn("addPeersToEventLoop: no shared_event_loop", .{ .info_hash = self.info_hash_hex });
                return false;
            };
            const peers = self.pending_peers orelse {
                log.warn("addPeersToEventLoop: no pending_peers", .{ .info_hash = self.info_hash_hex });
                return false;
            };
            defer {
                self.allocator.free(peers);
                self.pending_peers = null;
            }

            if (self.session == null or self.piece_tracker == null or self.shared_fds == null) {
                log.warn("cannot add peers with missing state", .{
                    .has_session = self.session != null,
                    .has_piece_tracker = self.piece_tracker != null,
                    .has_files = self.shared_fds != null,
                    .info_hash = self.info_hash_hex,
                });
                return false;
            }

            const tid = sel.addTorrentWithKey(
                &self.session.?,
                &self.piece_tracker.?,
                self.shared_fds.?,
                self.shared_file_devices orelse &.{},
                self.peer_id,
                self.tracker_key,
                self.is_private,
            ) catch return false;
            self.torrent_id_in_shared = tid;
            if (self.store) |*stored| stored.owner_torrent_id = tid;
            sel.data_files.setOwnerTorrentId(self.shared_fds.?, tid);
            sel.setUncheckedPieces(tid, if (self.unchecked) |*unchecked| unchecked else null);

            // Set complete_pieces immediately so peers see the bitfield
            // during handshake. Must happen before addPeerForTorrent.
            if (self.piece_tracker) |*pt| {
                sel.setTorrentCompletePieces(tid, &pt.complete);
            }
            self.applySuperSeeding();

            // BEP 19: create WebSeedManager if the metainfo has url-list
            if (self.session) |*sess| {
                if (sess.metainfo.url_list.len > 0) {
                    self.initWebSeedManager(sel, tid, sess);
                }
            }

            // Apply per-torrent speed limits to the event loop context
            if (self.dl_limit > 0) sel.setTorrentDlLimit(tid, self.dl_limit);
            if (self.ul_limit > 0) sel.setTorrentUlLimit(tid, self.ul_limit);

            // Apply file priorities (selective download) and sequential mode
            // to the piece tracker so claimPiece() respects them.
            _ = self.applyFilePriorities();
            self.applySequentialMode();
            self.applyFirstLastPiecePrio();

            var added: u32 = 0;
            for (peers) |peer| {
                self.conn_attempts += 1;
                _ = sel.enqueuePeerCandidate(peer.address, tid, .tracker) catch {
                    self.conn_failures += 1;
                    continue;
                };
                if (peer.answers_over_utp) sel.dialOverUtpFirst(peer.address, tid);
                added += 1;
            }
            sel.processPeerCandidates();

            // DHT peer discovery: force an immediate requery now that the torrent
            // is registered in the event loop (findTorrentIdByInfoHash will work).
            // BEP 52: requery both the v1 and (truncated) v2 hashes for hybrid
            // torrents so we discover peers that only know one of the hashes.
            // Gating on `is_private` (BEP 27) lives inside `dhtForceRequery` so
            // the privacy invariant is enforced in one place — see also
            // `tests/private_torrent_dht_test.zig`.
            // If the start was quick, `advance` has yet to register the torrent.
            // A requery would register it as a new one, and it would lose its
            // place among the searches of the last run.
            if (sel.dht_engine) |engine| {
                if (self.dht_registered) _ = self.dhtForceRequery(engine);
            }

            // Schedule initial announce now that the torrent is registered.
            // A torrent that is complete already says "started" too: BEP 3
            // allows "completed" only when a download ends. Otherwise each
            // restart of the daemon would count as a download of every seed.
            if (self.state == .seeding or self.state == .downloading) {
                self.scheduleStartedAnnounce() catch |err| {
                    log.warn("scheduleStartedAnnounce failed", .{ .reason = err, .info_hash = self.info_hash_hex });
                };
            }

            return added > 0 or self.state == .downloading or self.state == .seeding;
        }

        /// AsyncRecheck completion callback. Runs on the event loop thread.
        /// Update piece and resume state before registering the torrent.
        fn onRecheckComplete(recheck: *AsyncRecheck) void {
            const self: *Self = if (recheck.caller_ctx) |ctx|
                @ptrCast(@alignCast(ctx))
            else
                return;

            if (recheck.failure) |failure| {
                self.recheckFailed(recheck, failure);
                return;
            }

            self.mutex.lock();
            defer self.mutex.unlock();

            const session = &(self.session orelse return);

            self.saveCheckedPieces(&recheck.complete_pieces, &.{});

            // Create PieceTracker from recheck results
            // Snapshot recheck results before destroying it
            const recheck_bytes_complete = recheck.bytes_complete;
            const recheck_pieces_count = recheck.complete_pieces.count;

            const piece_tracker = PieceTracker.init(
                self.allocator,
                session.pieceCount(),
                session.layout.piece_length,
                session.totalSize(),
                &recheck.complete_pieces,
                recheck_bytes_complete,
            ) catch {
                self.endActive();
                self.state = .@"error";
                self.error_message = std.fmt.allocPrint(self.allocator, "failed to create piece tracker", .{}) catch null;
                // Still clean up the recheck
                if (self.shared_event_loop) |sel| _ = sel.cancelRechecksOf(self);
                return;
            };
            self.piece_tracker = piece_tracker;

            // Clean up the async recheck on the event loop (frees recheck struct)
            if (self.shared_event_loop) |sel| {
                _ = sel.cancelRechecksOf(self);
            }

            if (self.unverified_pieces) |*up| {
                up.deinit(self.allocator);
                self.unverified_pieces = null;
                self.doubt_dirty = true;
            }

            // Free resume_pieces now that recheck is done
            if (self.resume_pieces) |*rp| {
                rp.deinit(self.allocator);
                self.resume_pieces = null;
            }

            if (self.stop_condition == .files_checked) {
                self.finishStopConditionLocked();
                return;
            }

            if (recheck_bytes_complete == session.totalSize()) {
                self.beginSeeding();
                self.pending_seed_setup = true;
                // Phase 2 of the piece-hash lifecycle: recheck just verified
                // every piece — drop the SHA-1 hash table for the lifetime of
                // the seeding session. Piece hashes aren't needed for serving
                // blocks; peers verify with their own copy.
                session.freePieces();
                log.info("recheck complete: all pieces valid, entering seed mode", .{ .info_hash = self.info_hash_hex });
            } else {
                self.state = .downloading;
                self.resetInactiveSeeding();
                self.beginActive();
                log.info("recheck complete, entering download mode", .{
                    .valid_pieces = recheck_pieces_count,
                    .pieces = session.pieceCount(),
                    .info_hash = self.info_hash_hex,
                });
            }

            // Set pending_peers so main loop calls addPeersToEventLoop, which
            // registers the torrent context and schedules the initial announce.
            if (self.pending_peers == null) {
                self.pending_peers = self.allocator.alloc(PendingPeer, 0) catch null;
            }
        }

        /// A startup recheck stopped with a disk error. Propagate device-wide
        /// faults first, without our lock held, because waking sibling
        /// rechecks may run their completion callbacks.
        fn recheckFailed(self: *Self, recheck: *AsyncRecheck, failure: disk_failure.Failure) void {
            {
                self.mutex.lock();
                defer self.mutex.unlock();
                if (self.session == null) return;
            }
            if (self.shared_event_loop) |sel| {
                if (disk_failure.isDeviceWide(failure.err) and !recheck.failure_propagated) {
                    if (recheck.deviceOfFile(failure.file_index)) |device| {
                        disk_io.failDeviceFrom(sel, device, failure, null, disk_io.recheckTimeoutSourceKey(recheck.id));
                    }
                }
            }
            self.mutex.lock();
            defer self.mutex.unlock();
            // Leave the resume DB alone: pieces we could not read are not
            // missing. Resuming runs the same recheck again.
            if (recheck.candidates == null) {
                self.startup_recheck_requested = true;
                self.doubt_dirty = true;
            }
            self.enterDiskError(failure);
            if (self.shared_event_loop) |sel| _ = sel.cancelRechecksOf(self);
        }

        /// Live force-recheck: re-verify pieces against disk WITHOUT detaching
        /// from the shared event loop or restarting the session. Peers stay
        /// connected, the torrent keeps its EL slot, and the resume DB / tracker
        /// announce schedule continue uninterrupted.
        ///
        /// Returns `true` if the live path was taken (recheck submitted; the
        /// `onLiveRecheckComplete` callback will replace the bitfield in place).
        /// Returns `false` if the session is in a state that can't support a
        /// live recheck (e.g. paused, stopped, error) — caller should fall back
        /// to the heavyweight stop+start path.
        ///
        /// Caller need not hold `self.mutex` — this method takes it.
        pub fn forceRecheckLive(self: *Self) !bool {
            self.mutex.lock();
            defer self.mutex.unlock();

            // Live path requires a fully-attached, healthy session with
            // a live EL torrent slot. Anything else falls back.
            if (self.state != .downloading and self.state != .seeding) return false;
            const sel = self.shared_event_loop orelse return false;
            const tid = self.torrent_id_in_shared orelse return false;
            if (self.session == null or self.piece_tracker == null or self.shared_fds == null) {
                return false;
            }
            // Only a start can go past the page cache.
            if (self.areFilesSuspect()) return false;

            // Phase 3 of the piece-hash lifecycle: re-materialise the v1 hash
            // table if a previous `freePieces` (steady-state seed) dropped it.
            const session = &self.session.?;
            if (!session.hasPieceHashes()) {
                try session.loadPiecesForRecheck();
            }

            self.endSeeding();
            self.state = .checking;
            sel.startLiveRecheckOf(
                session,
                self.shared_fds.?,
                self.shared_file_devices orelse &.{},
                tid,
                null, // recheck every piece
                null,
                onLiveRecheckComplete,
                @ptrCast(self),
            ) catch |err| {
                // Roll back state. The session was downloading or seeding before;
                // a subsequent checkSeedTransition / completion check will promote
                // back to seeding if appropriate.
                self.state = .downloading;
                self.resetInactiveSeeding();
                return err;
            };
            self.savePatch(.{ .needs_recheck = true });

            return true;
        }

        /// AsyncRecheck `on_complete` callback for the live force-recheck path.
        /// Updates the existing PieceTracker in place — the EL holds a
        /// `*const Bitfield` pointer into `piece_tracker.complete`, so we
        /// must not tear down the tracker. `applyRecheckResult` reuses the
        /// existing bits storage under the tracker's mutex.
        fn onLiveRecheckComplete(recheck: *AsyncRecheck) void {
            const self: *Self = if (recheck.caller_ctx) |ctx|
                @ptrCast(@alignCast(ctx))
            else
                return;

            if (recheck.failure) |failure| {
                self.liveRecheckFailed(recheck, failure);
                return;
            }

            self.mutex.lock();
            defer self.mutex.unlock();

            const session = &(self.session orelse return);

            // The recheck may have read pieces from the page cache that no
            // fsync has covered yet. They are recorded once theirs succeeds.
            const unsynced: []const u32 = if (self.shared_event_loop) |sel|
                if (sel.getTorrentContext(recheck.torrent_id)) |tc| tc.pending_resume_durability.items else &.{}
            else
                &.{};

            self.saveCheckedPieces(&recheck.complete_pieces, unsynced);

            const recheck_bytes_complete = recheck.bytes_complete;
            const recheck_pieces_count = recheck.complete_pieces.count;

            // In-place bitfield/bytes_complete update. Holds the
            // PieceTracker's own mutex internally so EL-side reads serialise
            // safely against this swap.
            const downloaded_some = recheck.written.count > 0;
            const pt = &(self.piece_tracker orelse return);
            if (self.shared_event_loop) |sel| have.noteRecheck(sel, recheck.torrent_id, &pt.complete, &recheck.complete_pieces);
            pt.applyRecheckResult(&recheck.complete_pieces, recheck_bytes_complete);

            // Free the AsyncRecheck struct (returns slot to the EL).
            if (self.shared_event_loop) |sel| {
                _ = sel.cancelRechecksOf(self);
            }

            if (recheck_bytes_complete == session.totalSize()) {
                // Phase 2 of the piece-hash lifecycle: full verification means
                // we don't need the SHA-1 table for the rest of the seed.
                session.freePieces();
                if (downloaded_some) {
                    // The download ended during the recheck. The next
                    // `checkSeedTransition` tells the tracker.
                    self.state = .downloading;
                    self.resetInactiveSeeding();
                    self.beginActive();
                    return;
                }
                self.beginSeeding();
                log.info("force-recheck (live): all pieces valid, entering seed mode", .{ .info_hash = self.info_hash_hex });
            } else {
                self.state = .downloading;
                self.resetInactiveSeeding();
                self.beginActive();
                log.info("live recheck complete, entering download mode", .{
                    .valid_pieces = recheck_pieces_count,
                    .pieces = session.pieceCount(),
                    .info_hash = self.info_hash_hex,
                });
            }
        }

        /// A live recheck stopped with a disk error. `checkDiskFailure` stops
        /// the torrent on the next pass. Propagate without our lock held,
        /// because waking sibling rechecks may run their callbacks.
        fn liveRecheckFailed(self: *Self, recheck: *AsyncRecheck, failure: disk_failure.Failure) void {
            const sel = self.shared_event_loop orelse return;
            var tid: ?TorrentId = null;
            {
                self.mutex.lock();
                defer self.mutex.unlock();
                tid = self.torrent_id_in_shared;
            }
            if (tid) |id| {
                if (recheck.failure_propagated) {
                    // The recheck already routed its device fault once (for a
                    // timeout or another torrent's device failure). Record only
                    // this torrent's own failure so one timeout cannot confirm
                    // a multi-device pool by invoking failDeviceFrom twice.
                    disk_io.markFailed(sel, id, failure);
                } else {
                    disk_io.failTorrent(sel, id, failure);
                }
            }
            _ = sel.cancelRechecksOf(self);
        }

        /// The second swarm of a hybrid torrent: trackers and the DHT know it
        /// by the start of the v2 hash (BEP 52). The swarm of any other torrent
        /// is `info_hash`.
        pub fn otherSwarmHash(self: *const Self) ?[20]u8 {
            if (self.info_hash_v1) |hash| return hash;
            const full_v2 = self.info_hash_v2 orelse return null;
            var truncated: [20]u8 = undefined;
            @memcpy(&truncated, full_v2[0..20]);
            return if (std.mem.eql(u8, &truncated, &self.info_hash)) null else truncated;
        }

        /// Register this torrent's info-hash(es) for DHT peer discovery.
        /// **Gates on `is_private` (BEP 27)**: private torrents must not leak
        /// to the DHT, so this is a no-op for them. Returns `true` only when a
        /// registration was actually performed.
        ///
        /// All daemon DHT entry points for `requestPeers` MUST go through this
        /// helper so the privacy gate is centralised in one place.
        pub fn dhtRegisterPeers(self: *const Self, engine: *DhtEngine) bool {
            if (self.is_private) return false;
            const v2_truncated = self.otherSwarmHash();
            if (self.continues_last_run) {
                engine.continuePeers(self.info_hash, v2_truncated, self.dht_searched_on);
            } else {
                engine.requestPeers(self.info_hash, v2_truncated);
            }
            return true;
        }

        /// Force an immediate DHT requery for this torrent's info-hash(es).
        /// **Gates on `is_private` (BEP 27)**: no-op for private torrents.
        /// Returns `true` only when a requery was actually issued.
        pub fn dhtForceRequery(self: *const Self, engine: *DhtEngine) bool {
            if (self.is_private) return false;
            const v2_truncated = self.otherSwarmHash();
            engine.forceRequery(self.info_hash, v2_truncated);
            return true;
        }

        /// Announce that we have this torrent on `self.port` to the DHT.
        /// **Gates on `is_private` (BEP 27)**: no-op for private torrents.
        /// Returns `true` only when it was asked for.
        pub fn dhtAnnouncePeer(self: *const Self, engine: *DhtEngine) bool {
            if (self.is_private) return false;
            const v2_truncated = self.otherSwarmHash();
            engine.announcePeer(self.info_hash, v2_truncated, self.port);
            return true;
        }

        /// Convert raw API priority (0=skip, 1=normal, 6=high, 7=max) to FilePriority enum.
        fn apiPriorityToEnum(raw: u8) FilePriority {
            return switch (raw) {
                0 => .do_not_download,
                6, 7 => .high,
                else => .normal,
            };
        }

        /// Take the space of the files that were skipped before.
        fn reserveWantedFiles(self: *Self) void {
            for (self.file_space, 0..) |*file, index| {
                const priorities = self.file_priorities orelse {
                    file.wanted = true;
                    continue;
                };
                file.wanted = index >= priorities.len or apiPriorityToEnum(priorities[index]) != .do_not_download;
            }
            const sel = self.shared_event_loop orelse return;
            file_space.allocateWanted(sel, self.torrent_id_in_shared orelse return, self.file_space);
        }

        /// Build a wanted-piece mask from the current file_priorities and apply it
        /// to the piece_tracker via setWanted(). If no files are marked
        /// do_not_download the mask is cleared (want everything).
        /// Returns true if a mask was applied, false if all files are wanted.
        /// Create and attach a WebSeedManager to the event loop torrent context.
        /// Non-fatal: logs a warning if creation fails.
        fn initWebSeedManager(
            self: *Self,
            sel: *EventLoop,
            tid: TorrentId,
            sess: *session_mod.Session,
        ) void {
            const wsm = self.allocator.create(WebSeedManager) catch {
                log.warn("web seed: failed to allocate WebSeedManager", .{ .info_hash = self.info_hash_hex });
                return;
            };
            wsm.* = WebSeedManager.init(
                self.allocator,
                sess.metainfo.url_list,
                sess.metainfo.name,
                sess.metainfo.isMultiFile(),
                sess.metainfo.files,
                sess.layout.piece_length,
                sess.layout.total_size,
            ) catch {
                self.allocator.destroy(wsm);
                log.warn("web seed: failed to init WebSeedManager", .{ .info_hash = self.info_hash_hex });
                return;
            };
            if (sel.setWebSeeds(tid, wsm)) {
                log.info("initialized web seeds", .{
                    .seeds = wsm.seedCount(),
                    .name = sess.metainfo.name,
                    .info_hash = self.info_hash_hex,
                });
            } else |err| {
                log.warn("web seed initialization failed", .{ .reason = err, .info_hash = self.info_hash_hex });
                wsm.deinit();
                self.allocator.destroy(wsm);
            }
        }

        pub fn applyFilePriorities(self: *Self) bool {
            self.reserveWantedFiles();
            const pt = &(self.piece_tracker orelse return false);
            const sess = &(self.session orelse return false);
            const fp_raw = self.file_priorities orelse {
                // No priority array at all -- want everything.
                const old = pt.swapWanted(null);
                if (old) |o| {
                    var copy = o;
                    copy.deinit(self.allocator);
                }
                return false;
            };

            // Convert raw u8 priorities to FilePriority enums (stack-allocate up to 256 files,
            // heap-allocate for larger torrents).
            var stack_buf: [256]FilePriority = undefined;
            const fp_enums: []FilePriority = if (fp_raw.len <= stack_buf.len)
                stack_buf[0..fp_raw.len]
            else
                self.allocator.alloc(FilePriority, fp_raw.len) catch return false;
            defer if (fp_raw.len > stack_buf.len) self.allocator.free(fp_enums);

            for (fp_raw, 0..) |raw, i| {
                fp_enums[i] = apiPriorityToEnum(raw);
            }

            if (file_priority.allWanted(fp_enums)) {
                const old = pt.swapWanted(null);
                if (old) |o| {
                    var copy = o;
                    copy.deinit(self.allocator);
                }
                return false;
            }

            const mask = file_priority.buildPieceMask(
                self.allocator,
                &sess.layout,
                fp_enums,
            ) catch return false;

            // Swap in the new mask and free the old one. swapWanted atomically
            // replaces the mask under the PieceTracker mutex, so concurrent
            // claimPiece() calls see either the old or new mask, never a freed one.
            const old = pt.swapWanted(mask);
            if (old) |o| {
                var copy = o;
                copy.deinit(self.allocator);
            }
            return true;
        }

        /// Propagate the sequential_download flag to the piece_tracker.
        pub fn applySequentialMode(self: *Self) void {
            if (self.piece_tracker) |*pt| {
                pt.setSequential(self.sequential_download);
            }
        }

        /// Tell the piece tracker which pieces to claim first: with
        /// `first_last_piece_prio`, 1% at each end of every file, as qBittorrent.
        pub fn applyFirstLastPiecePrio(self: *Self) void {
            const pt = &(self.piece_tracker orelse return);
            const session = &(self.session orelse return);
            const pieces: []const u32 = if (self.first_last_piece_prio)
                firstLastPieces(self.allocator, &session.layout) catch return
            else
                &.{};
            self.allocator.free(pt.swapPreferred(pieces));
        }

        fn firstLastPieces(allocator: std.mem.Allocator, layout: anytype) ![]const u32 {
            var pieces: std.ArrayList(u32) = .empty;
            errdefer pieces.deinit(allocator);
            for (layout.files) |file| {
                const first = file.first_piece;
                const end = file.end_piece_exclusive;
                if (end <= first) continue;
                const n = std.math.divCeil(u32, end - first, 100) catch unreachable;
                for (0..n) |i| {
                    try pieces.append(allocator, first + @as(u32, @intCast(i)));
                    try pieces.append(allocator, end - 1 - @as(u32, @intCast(i)));
                }
            }
            return pieces.toOwnedSlice(allocator);
        }

        /// Enable or disable BEP 16 super-seeding mode. Only meaningful when
        /// the torrent is in seeding state. The event loop manages the actual
        /// super-seed protocol behavior.
        pub fn setSuperSeeding(self: *Self, enabled: bool) void {
            self.super_seeding = enabled;
            self.applySuperSeeding();
        }

        /// Also for a torrent that starts, because it gets a new context.
        fn applySuperSeeding(self: *Self) void {
            const el = self.shared_event_loop orelse return;
            const tid = self.torrent_id_in_shared orelse return;
            if (!self.super_seeding) return el.disableSuperSeed(tid);
            el.enableSuperSeed(tid) catch |err| log.warn("cannot super-seed torrent", .{ .name = self.name, .reason = err, .info_hash = self.info_hash_hex });
        }

        /// Returns the pre-computed comma-separated tags string.
        fn getTagsString(self: *const Self) []const u8 {
            return self.tags_string orelse "";
        }

        /// Rebuild the cached comma-separated tags string. Must be called whenever
        /// the tags list changes. Caller must hold the SessionManager mutex.
        pub fn rebuildTagsString(self: *Self) void {
            if (self.tags_string) |old| {
                self.allocator.free(old);
                self.tags_string = null;
            }
            if (self.tags.items.len == 0) return;
            std.mem.sort([]const u8, self.tags.items, {}, struct {
                fn lessThan(_: void, a: []const u8, b: []const u8) bool {
                    return std.mem.lessThan(u8, a, b);
                }
            }.lessThan);
            var total_len: usize = 0;
            for (self.tags.items, 0..) |tag, i| {
                if (i > 0) total_len += 2; // ", "
                total_len += tag.len;
            }
            const buf = self.allocator.alloc(u8, total_len) catch return;
            var pos: usize = 0;
            for (self.tags.items, 0..) |tag, i| {
                if (i > 0) {
                    buf[pos] = ',';
                    buf[pos + 1] = ' ';
                    pos += 2;
                }
                @memcpy(buf[pos..][0..tag.len], tag);
                pos += tag.len;
            }
            self.tags_string = buf;
        }

        fn isPartialSeed(self: *Self) bool {
            if (self.piece_tracker) |*pt| {
                return pt.isPartialSeed();
            }
            return false;
        }

        fn statsState(self: *const Self, pieces_have: u32, partial_seed: bool) State {
            if (self.pause_requested and self.state != .checking) return .paused;
            if (self.state == .downloading and self.piece_count > 0 and pieces_have == self.piece_count) {
                return .seeding;
            }
            if (self.state == .downloading and partial_seed) {
                return .seeding;
            }
            return self.state;
        }

        fn speedStats(self: *const Self) event_loop_mod.SpeedStats {
            const loop = self.shared_event_loop orelse return .{};
            const id = self.torrent_id_in_shared orelse return .{};
            return loop.getSpeedStats(id);
        }

        fn transferCounters(self: *const Self, speed: event_loop_mod.SpeedStats) TransferCounters {
            // Peer and web-seed bytes are the lifetime download total. Bytes
            // found already on disk count toward `completed`, not `downloaded`:
            // reporting an imported or cross-seeded file as transferred would
            // claim data that never crossed the wire. The tracker announces and
            // the share ratio already separate the two, and so must the WebAPI.
            return .{
                .download_speed = speed.dl_speed,
                .upload_speed = speed.ul_speed,
                .total_downloaded = self.baseline_downloaded + speed.dl_total,
                .total_uploaded = self.baseline_uploaded + speed.ul_total,
                .session_downloaded = self.session_flushed_downloaded + speed.dl_total,
                .session_uploaded = self.session_flushed_uploaded + speed.ul_total,
            };
        }

        pub fn getTransferCounters(self: *Self) TransferCounters {
            self.mutex.lock();
            defer self.mutex.unlock();
            return self.transferCounters(self.speedStats());
        }

        /// The caller holds the session mutex while using the borrowed strings.
        pub fn listFieldsLocked(self: *Self, options: ListFields.Options) ListFields {
            var fields: ListFields = .{
                .auto_tmm = self.auto_tmm,
                .name = self.name,
                .category = self.category orelse "",
                .tags = self.getTagsString(),
                .has_metadata = self.torrent_bytes.len > 0,
                .is_private = self.is_private,
                .added_on = self.added_on,
                .time_active = self.activeSeconds(),
                .total_size = self.total_size,
                .force_start = self.force_start,
            };
            if (options.state) {
                const pieces_have = if (self.piece_tracker) |*pt| pt.completedCount() else 0;
                const wanted_size = if (self.piece_tracker) |*pt| pt.wantedSize() else self.total_size;
                const wanted_downloaded = if (self.piece_tracker) |*pt| pt.wantedBytesComplete() else 0;
                fields.state = self.statsState(pieces_have, self.isPartialSeed());
                fields.progress = wantedProgress(wanted_size, wanted_downloaded);
            }
            if (options.speed) {
                const speed = self.speedStats();
                fields.download_speed = speed.dl_speed;
                fields.upload_speed = speed.ul_speed;
            }
            return fields;
        }

        fn wantedProgress(size: u64, downloaded: u64) f64 {
            return if (size > 0)
                @as(f64, @floatFromInt(downloaded)) / @as(f64, @floatFromInt(size))
            else
                0.0;
        }

        pub fn getStats(self: *Self) Stats {
            self.mutex.lock();
            defer self.mutex.unlock();
            return self.statsLocked();
        }

        /// The caller holds the session mutex.
        pub fn statsLocked(self: *Self) Stats {
            return self.renderStats(self.sampleStatsLocked());
        }

        const StatsSample = struct {
            pieces: PieceTracker.ProgressStats,
            counters: TransferCounters,
            state: State,
            total_wasted: u64,
            peers_connected: u16,
            seeds_connected: u16,
            leechers_connected: u16,
            connections_limit: u32,
        };

        fn sampleStatsLocked(self: *Self) StatsSample {
            const pieces: PieceTracker.ProgressStats = if (self.piece_tracker) |*pt|
                pt.progressStats()
            else
                .{ .wanted_size = self.total_size };
            const speed = self.speedStats();
            const sel = self.shared_event_loop;
            const counts = if (sel) |el|
                if (self.torrent_id_in_shared) |tid| el.connectedSeedCounts(tid) else event_loop_mod.SeedCounts{}
            else
                event_loop_mod.SeedCounts{};
            return .{
                .pieces = pieces,
                .counters = self.transferCounters(speed),
                .state = self.statsState(pieces.pieces_have, pieces.partial_seed),
                .total_wasted = self.baseline_wasted + speed.wasted_total,
                .peers_connected = if (sel) |el| if (self.torrent_id_in_shared) |tid| el.peerCountForTorrent(tid) else 0 else 0,
                .seeds_connected = counts.seeds,
                .leechers_connected = counts.leechers,
                .connections_limit = if (sel) |el| el.max_peers_per_torrent else self.max_peers,
            };
        }

        /// The caller holds the session mutex. A zero revision always returns
        /// stats. Fetching metadata and moving bytes can change the displayed
        /// fields even if ordinary torrent settings and totals are steady.
        pub fn syncTorrentLocked(self: *Self, manager_seed: u64, previous_revision: ?u64) SyncTorrent {
            const sample = self.sampleStatsLocked();
            const revision = if (self.torrent_bytes.len > 0 and self.state != .metadata_fetching and
                sample.counters.download_speed == 0 and sample.counters.upload_speed == 0)
                self.syncRevisionLocked(sample, manager_seed)
            else
                0;

            return .{
                .revision = revision,
                .counters = sample.counters,
                .stats = if (revision != 0 and previous_revision == revision) null else self.renderStats(sample),
            };
        }

        /// Fingerprint the inputs to renderStats for a torrent with metainfo
        /// and no sampled traffic. Activity is then independent of wall time.
        /// seeding_time, time_active, reannounce_in and popularity don't trigger
        /// RPC deltas.
        fn syncRevisionLocked(self: *Self, sample: StatsSample, manager_seed: u64) u64 {
            const tracker_source = self.effectiveTrackerSourceHash() orelse return 0;
            const tracker_flags = self.trackerErrorFlagsLocked();
            const loaded = if (self.session) |*session| session else null;
            const meta = if (loaded) |session| &session.metainfo else null;
            const files = if (loaded) |session| session.manifest.files else &.{};
            const scrape = self.scrape_result orelse tracker.scrape.ScrapeResult{};
            const creation_date = if (meta) |m| m.creation_date else null;
            const values = [_]u64{
                self.sync_instance,
                @intFromBool(self.auto_tmm),
                tracker_source,
                sample.pieces.pieces_have,
                self.piece_count,
                self.total_size,
                sample.pieces.wanted_size,
                sample.pieces.wanted_downloaded,
                @bitCast(sample.pieces.availability),
                sample.counters.total_downloaded,
                sample.counters.total_uploaded,
                sample.total_wasted,
                sample.peers_connected,
                @as(u64, sample.seeds_connected) << 16 | sample.leechers_connected,
                sample.connections_limit,
                self.dl_limit,
                self.ul_limit,
                @bitCast(self.ratio_limit),
                @bitCast(self.seeding_time_limit),
                @bitCast(self.inactive_seeding_time_limit),
                @backingInt(self.share_limit_action),
                @intFromBool(tracker_flags.has_tracker_error),
                @intFromBool(tracker_flags.has_tracker_warning),
                @intFromBool(tracker_flags.has_other_announce_error),
                @bitCast(self.added_on),
                @bitCast(self.completion_on),
                @bitCast(@max(self.last_activity, self.added_on)),
                scrape.complete,
                scrape.incomplete,
                scrape.downloaded,
                files.len,
                if (meta) |m| m.piece_length else 0,
                @bitCast(creation_date orelse @as(i64, 0)),
            };
            const flags = [_]u8{
                @backingInt(sample.state),
                @intFromBool(sample.pieces.partial_seed),
                @intFromBool(self.is_private),
                @intFromBool(self.sequential_download),
                @intFromBool(self.first_last_piece_prio),
                @intFromBool(self.force_start),
                @intFromBool(self.super_seeding),
                @intFromBool(self.error_message != null),
                @intFromBool(creation_date != null),
            };
            const strings = [_][]const u8{
                self.name,
                self.save_path,
                self.final_path,
                self.download_path,
                self.category orelse "",
                self.getTagsString(),
                self.error_message orelse "",
                if (self.info_hash_v1) |*hash| hash else &.{},
                if (self.info_hash_v2) |*hash| hash else &.{},
                if (meta) |m| m.comment orelse "" else "",
                if (meta) |m| m.created_by orelse "" else "",
                if (files.len != 0) files[0].relative_path else "",
            };
            var lengths: [strings.len]usize = undefined;
            for (strings, &lengths) |string, *len| len.* = string.len;
            var hasher = std.hash.Wyhash.init(manager_seed);
            hasher.update(std.mem.asBytes(&values));
            hasher.update(&flags);
            hasher.update(std.mem.asBytes(&lengths));
            for (strings) |string| if (string.len != 0) hasher.update(string);
            return hasher.final();
        }

        fn renderStats(self: *Self, sample: StatsSample) Stats {
            const wanted_size = sample.pieces.wanted_size;
            const wanted_downloaded = sample.pieces.wanted_downloaded;
            const stats_state = sample.state;
            const counters = sample.counters;
            const metadata = if (self.shared_event_loop) |sel|
                if (sel.metadataFetchOf(self)) |fetch| fetch.progress() else null
            else
                null;

            // Compute ETA: bytes_remaining / download_speed
            const bytes_remaining = if (wanted_size > wanted_downloaded)
                wanted_size - wanted_downloaded
            else
                0;
            const eta: ?u64 = if (stats_state == .downloading and counters.download_speed > 0)
                bytes_remaining / counters.download_speed
            else
                null;

            // Compute share ratio: uploaded / downloaded, with qBittorrent's
            // "seeder who lost stats" fallback to the verified bytes. The
            // denominator is transferred bytes, never bytes found on disk.
            const ratio: f64 = qbtRatio(counters.total_uploaded, counters.total_downloaded, sample.pieces.verified);
            const active_time: i64 = self.activeSeconds();
            const torrent_popularity = qbtPopularity(ratio, active_time);
            const now = Clock.realClock().now();
            const tracker_flags = self.trackerErrorFlagsLocked();

            // Extract tracker and file metadata from parsed session (if available)
            const meta_opt = if (self.session) |*s| s.metainfo else null;
            const next_announce = self.next_announce_time.load(.acquire);

            const files = if (self.session) |*s| s.manifest.files else &.{};
            const root_name = if (files.len > 0) blk: {
                const slash = std.mem.indexOfScalar(u8, files[0].relative_path, '/') orelse break :blk "";
                break :blk files[0].relative_path[0..slash];
            } else "";

            return .{
                .state = stats_state,
                .progress = wantedProgress(wanted_size, wanted_downloaded),
                .download_speed = counters.download_speed,
                .upload_speed = counters.upload_speed,
                .pieces_have = sample.pieces.pieces_have,
                .pieces_total = self.piece_count,
                .wanted_size = wanted_size,
                .total_size = self.total_size,
                .bytes_downloaded = wanted_downloaded,
                .bytes_uploaded = counters.total_uploaded,
                .total_downloaded = counters.total_downloaded,
                .total_uploaded = counters.total_uploaded,
                .session_downloaded = counters.session_downloaded,
                .session_uploaded = counters.session_uploaded,
                .time_active = active_time,
                .total_wasted = sample.total_wasted,
                .name = self.name,
                .info_hash_hex = self.info_hash_hex,
                .save_path = if (self.final_path.len > 0) self.final_path else self.save_path,
                .auto_tmm = self.auto_tmm,
                .download_path = self.download_path,
                .storage_path = if (self.final_path.len > 0) self.save_path else null,
                .added_on = self.added_on,
                .peers_connected = sample.peers_connected,
                .seeds_connected = sample.seeds_connected,
                .leechers_connected = sample.leechers_connected,
                .error_msg = self.error_message,
                .dl_limit = self.dl_limit,
                .ul_limit = self.ul_limit,
                .eta = eta,
                .ratio = ratio,
                .sequential_download = self.sequential_download,
                .is_private = self.is_private,
                .super_seeding = self.super_seeding,
                .info_hash_v2 = self.info_hash_v2,
                .info_hash_v1 = self.info_hash_v1,
                .partial_seed = sample.pieces.partial_seed,
                .scrape_complete = if (self.scrape_result) |sr| sr.complete else 0,
                .scrape_incomplete = if (self.scrape_result) |sr| sr.incomplete else 0,
                .scrape_downloaded = if (self.scrape_result) |sr| sr.downloaded else 0,
                .category = self.category orelse "",
                .tags = self.getTagsString(),
                .metadata_size = if (metadata) |p| p.metadata_size else 0,
                .metadata_pieces_received = if (metadata) |p| p.pieces_received else 0,
                .metadata_pieces_total = if (metadata) |p| p.pieces_total else 0,
                .metadata_peers_attempted = if (metadata) |p| p.peers_attempted else 0,
                .metadata_peers_with_metadata = if (metadata) |p| p.peers_with_metadata else 0,
                .ratio_limit = self.ratio_limit,
                .seeding_time_limit = self.seeding_time_limit,
                .inactive_seeding_time_limit = self.inactive_seeding_time_limit,
                .share_limit_action = self.share_limit_action,
                .has_tracker_error = tracker_flags.has_tracker_error,
                .has_tracker_warning = tracker_flags.has_tracker_warning,
                .has_other_announce_error = tracker_flags.has_other_announce_error,
                .completion_on = self.completion_on,
                .seeding_time = self.seedingSeconds(),
                .inactive_seeding_time = self.inactiveSeedingSeconds(),
                .availability = sample.pieces.availability,
                .popularity = torrent_popularity,
                .trackers = self.effectiveTrackers(),
                .num_files = @intCast(files.len),
                .first_last_piece_prio = self.first_last_piece_prio,
                .force_start = self.force_start,
                .has_metadata = self.torrent_bytes.len > 0,
                .comment = if (meta_opt) |m| m.comment orelse "" else "",
                .created_by = if (meta_opt) |m| m.created_by orelse "" else "",
                .creation_date = if (meta_opt) |m| m.creation_date else null,
                .piece_size = if (meta_opt) |m| m.piece_length else 0,
                .content_name = if (files.len == 1) files[0].relative_path else root_name,
                .root_name = root_name,
                .last_activity = if (counters.download_speed > 0 or counters.upload_speed > 0)
                    now
                else
                    @max(self.last_activity, self.added_on),
                .reannounce_in = if (stats_state == .downloading or stats_state == .seeding or stats_state == .metadata_fetching) @max(0, next_announce - now) else 0,
                .connections_limit = sample.connections_limit,
            };
        }

        // ── Background thread ─────────────────────────────────

        /// Everything that the start worker loads. Settings from the resume DB
        /// are kept apart, because the user may change them in the meantime.
        const Started = struct {
            session: session_mod.Session,
            store: ?PieceStore = null,
            shared_fds: ?[]posix.fd_t = null,
            shared_file_devices: ?[]?disk_failure.StorageDevice = null,
            file_space: []FileSpace = &.{},
            /// Files were there before this torrent created any.
            found_files: bool = false,
            /// A file, empty file or inaccessible path was present at this root.
            existing_path: bool = false,
            /// Before this torrent created any, each file had all its bytes.
            has_all_files: bool = false,
            /// Whether the fields below come from the resume DB.
            resume_loaded: bool = false,
            transfer_stats: ResumeDb.TransferStats = .{},
            rate_limits: ResumeDb.RateLimits = .{},
            share_limits: ResumeDb.ShareLimits = .{},
            category: ?[]const u8 = null,
            tags: []const []const u8 = &.{},
            tracker_overrides: TrackerOverrides = .{},

            fn deinit(self: *Started, allocator: std.mem.Allocator) void {
                if (self.shared_fds) |fds| allocator.free(fds);
                if (self.shared_file_devices) |devices| allocator.free(devices);
                allocator.free(self.file_space);
                if (self.store) |*store| store.deinit();
                self.session.deinit(allocator);
                self.deinitSettings(allocator);
            }

            /// A v2 torrent can be without those of its pieces. Then only a check
            /// of whole files can say anything.
            fn hasAllHashes(self: *const Started) bool {
                const layout = &self.session.layout;
                if (layout.version != .v2) return true;
                for (0..layout.piece_count) |piece| {
                    if ((layout.v2PieceHash(@intCast(piece)) catch null) == null) return false;
                }
                return true;
            }

            /// Make the coming recheck read the disk instead of pages that a
            /// failed write left in memory. Only clean pages can be dropped,
            /// hence the sync; its success alone proves nothing after an
            /// earlier failure.
            fn dropPageCache(self: *Started, io: *IO) !void {
                try self.store.?.sync(io);
                for (self.shared_fds.?) |fd| posix.dropCleanPages(fd);
            }

            fn deinitSettings(self: *Started, allocator: std.mem.Allocator) void {
                if (self.category) |category| allocator.free(category);
                for (self.tags) |tag| allocator.free(tag);
                allocator.free(self.tags);
                self.tracker_overrides.deinit(allocator);
            }
        };

        /// Runs beside the main thread, so it reads only fields that do not
        /// change during a start, and writes only its result. It takes no lock:
        /// creating the files of a large torrent can take seconds, and the
        /// main thread must not wait for it.
        fn runStartJob(job: *StartWorkers.Job, worker: *StartWorkers.Worker) void {
            const self: *Self = @alignCast(@fieldParentPtr("start_job", job));
            self.started = self.doStartBackground(worker, &self.start_failure);
            if (std.meta.isError(self.started.?)) worker.dropIo();
        }

        /// The worker closed its batches. Assign logical keys on the loop,
        /// before publishing a store or starting any rechecks.
        fn registerFiles(self: *Self, started: *Started) !void {
            const store = &started.store.?;
            if (store.identities.len == 0) return;
            const pool = &self.shared_event_loop.?.data_files;
            const keys = try self.allocator.alloc(posix.fd_t, store.identities.len);
            store.pool_keys = keys;
            var n: usize = 0;
            errdefer pool.retire(keys[0..n]);
            for (keys, store.identities, store.file_devices, started.session.manifest.files) |*key, identity, device, entry| {
                key.* = try pool.addWithStorageDevice(entry.full_path, identity, device);
                n += 1;
            }
            @memcpy(started.shared_fds.?, keys);
            self.allocator.free(store.identities);
            store.identities = &.{};
        }

        /// Take over what the worker made. Caller must hold `self.mutex`.
        fn adoptStarted(self: *Self) !void {
            self.start_job.reset();
            const result = self.started orelse return;
            self.started = null;
            var started = try result;
            self.registerFiles(&started) catch |err| {
                started.deinit(self.allocator);
                return err;
            };
            defer started.deinitSettings(self.allocator);

            self.invalidateEffectiveTrackers();
            if (self.session) |old| old.deinit(self.allocator);
            self.session = started.session;
            if (self.bypass_page_cache) self.clearSuspicion(started.shared_fds.?);
            self.bypass_page_cache = false;
            self.store = started.store;
            self.store.?.session = &self.session.?;
            self.shared_fds = started.shared_fds;
            self.shared_file_devices = started.shared_file_devices;
            self.file_space = started.file_space;
            self.recreate_files = false;
            if (!self.files_created) {
                self.files_created = true;
                // A torrent that is new, or whose first start did not get this
                // far, has no pieces until a check finds them in the files. If
                // the daemon dies before the end of the check, the next one
                // must check too.
                if (self.unchecked != null) {
                    try self.takeAllPieces();
                    started.found_files = false;
                }
                if (started.found_files) {
                    self.startup_recheck_requested = true;
                    self.doubt_saved = true;
                    self.doubt_dirty = true;
                }
                self.savePatch(.{ .files_created = true, .needs_recheck = if (started.found_files) true else null });
            }
            if (!started.resume_loaded or self.resume_loaded) return;
            self.resume_loaded = true;

            self.baseline_uploaded = started.transfer_stats.total_uploaded;
            self.baseline_downloaded = started.transfer_stats.total_downloaded;
            self.baseline_wasted = started.transfer_stats.total_wasted;

            // A setting that has a value by now is newer than the resume DB, and so
            // is one that the user has cleared.
            const changed = self.changed_settings;
            if (self.dl_limit == 0 and !changed.contains(.dl_limit)) self.dl_limit = started.rate_limits.dl_limit;
            if (self.ul_limit == 0 and !changed.contains(.ul_limit)) self.ul_limit = started.rate_limits.ul_limit;
            if (self.ratio_limit == -2 and !changed.contains(.ratio_limit)) self.ratio_limit = started.share_limits.ratio_limit;
            if (self.seeding_time_limit == -2 and !changed.contains(.seeding_time_limit)) self.seeding_time_limit = started.share_limits.seeding_time_limit;
            if (self.inactive_seeding_time_limit == -2 and !changed.contains(.inactive_seeding_time_limit)) self.inactive_seeding_time_limit = started.share_limits.inactive_seeding_time_limit;
            if (self.share_limit_action == .default and !changed.contains(.share_limit_action)) self.share_limit_action = started.share_limits.share_limit_action;
            if (self.completion_on == 0) self.completion_on = started.share_limits.completion_on;
            if (self.category == null and !changed.contains(.category)) std.mem.swap(?[]const u8, &self.category, &started.category);
            if (self.tags.items.len == 0 and !changed.contains(.tags)) {
                try self.tags.appendSlice(self.allocator, started.tags);
                self.allocator.free(started.tags);
                started.tags = &.{};
                self.rebuildTagsString();
            }
            const overrides = &self.tracker_overrides;
            if (overrides.added.items.len + overrides.removed.items.len + overrides.edits.items.len == 0 and !changed.contains(.trackers)) {
                self.restoreTrackerOverrides(started.tracker_overrides);
                started.tracker_overrides = .{};
            }
        }

        /// The files are all there, and the user says that they are right.
        fn takeAllPieces(self: *Self) !void {
            const count = self.piece_count;
            const indices = try self.allocator.alloc(u32, count);
            defer self.allocator.free(indices);
            var pieces = try Bitfield.init(self.allocator, count);
            for (indices, 0..) |*index, i| {
                index.* = @intCast(i);
                pieces.set(index.*) catch unreachable;
            }
            if (self.resume_pieces) |*old| old.deinit(self.allocator);
            self.resume_pieces = pieces;
            // Before `files_created`, which makes the next start believe them.
            _ = self.save(.{ .pieces_added = .{ .info_hash = self.info_hash, .pieces = indices } });
        }

        /// The files are not what `skip_checking` promised, so start as if it had
        /// not been asked for. The resume DB must know that before the start
        /// creates files: they would look complete after a crash.
        fn startWithCheckLocked(self: *Self) void {
            log.info("missing files, ignoring skip_checking", .{ .info_hash = self.info_hash_hex });
            self.forgetUnchecked();
            if (self.store_writer) |writer| if (self.stored) {
                self.start_after = writer.submit(.{ .update = .{ .info_hash = self.info_hash, .patch = .{ .unchecked_pieces = "" } } }) catch |err|
                    return self.setErrorLocked("cannot save the torrent: {t}", .{err});
            };
            self.waits_for_old_files = true;
        }

        fn forgetUnchecked(self: *Self) void {
            const unchecked = if (self.unchecked) |*unchecked| unchecked else return;
            if (self.shared_event_loop) |sel| if (self.torrent_id_in_shared) |id| sel.setUncheckedPieces(id, null);
            unchecked.pieces.deinit(self.allocator);
            self.unchecked = null;
        }

        /// A piece that nobody had checked is wrong, or not there.
        fn recheckIfWrong(self: *Self) void {
            const unchecked = if (self.unchecked) |*unchecked| unchecked else return;
            const piece = unchecked.wrong_piece orelse return;
            if (self.state != .seeding and self.state != .downloading) return;
            log.warn("wrong piece after skip_checking, rechecking whole torrent", .{ .info_hash = self.info_hash_hex, .piece = piece });
            const took_live = self.forceRecheckLive() catch |err| blk: {
                log.warn("cannot recheck without restarting", .{ .info_hash = self.info_hash_hex, .reason = err });
                break :blk false;
            };
            if (took_live) return;
            self.stop();
            self.startup_recheck_requested = true;
            self.doubt_dirty = true;
            self.savePatch(.{ .needs_recheck = true });
            self.start();
        }

        /// Caller must have joined the worker.
        fn discardStarted(self: *Self) void {
            if (self.started) |*result| {
                if (result.*) |*started| started.deinit(self.allocator) else |_| {}
                self.started = null;
            }
            self.start_job.reset();
        }

        fn fileSize(self: *const Self, io: *IO, path: []const u8) !u64 {
            if (self.roots.entries.len == 0) return (try fs.cwd().statFile(path)).size;
            const stat = try storage.path_confinement.stat(self.roots, io, path);
            if (stat.mode & std.os.linux.S.IFMT != std.os.linux.S.IFREG) return error.SourceNotRegularFile;
            return stat.size;
        }

        /// Versions before 2026-12-23 left out the folder of a torrent whose
        /// `files` list has one entry. Returns whether its file is still there and
        /// not where it belongs. A torrent that is new here starts without pieces
        /// anyway. One of the last run must stop: its pieces are not in a new file.
        fn isFileOutsideFolder(self: *const Self, session: *const session_mod.Session, io: *IO) !bool {
            const old_path = try storage.manifest.pathWithoutFolder(self.allocator, session.manifest, session.metainfo) orelse return false;
            defer self.allocator.free(old_path);
            const file = session.manifest.files[0];
            if (self.roots.entries.len == 0) {
                if (fs.cwd().access(file.full_path, .{})) |_| return false else |_| {}
                const old = fs.cwd().statFile(old_path) catch return false;
                if (old.kind != .file or old.size != file.length) return false;
            } else {
                if (self.fileSize(io, file.full_path)) |_| return false else |_| {}
                if ((self.fileSize(io, old_path) catch return false) != file.length) return false;
            }
            log.warn("unused file at old location. Stop the torrent, move the file and recheck", .{
                .info_hash = self.info_hash_hex,
                .expected_path = file.full_path,
                .actual_path = old_path,
            });
            return true;
        }

        /// Background thread phase: parse the torrent, open its files, and for a
        /// new torrent see what the resume DB knows. Does NOT do piece
        /// verification (that moves to the event loop via AsyncRecheck)
        /// and does NOT do blocking tracker announces (those use the ring-based executors).
        fn doStartBackground(self: *const Self, worker: *StartWorkers.Worker, failure: *?disk_failure.Failure) !Started {
            var started: Started = .{
                .session = try self.loadSession(),
            };
            errdefer started.deinit(self.allocator);
            const session = &started.session;

            session.roots = self.roots;
            const init_io = try worker.getIo();
            const is_outside_folder = try self.isFileOutsideFolder(session, init_io);
            if (is_outside_folder and self.files_created and !self.recreate_files) {
                failure.* = .{ .operation = .open, .err = error.FileOutsideFolder, .file_index = 0 };
                return error.FileOutsideFolder;
            }
            if (!self.resume_loaded) self.loadResumeState(&started);
            if (!self.recreate_files) try self.checkFiles(&started, failure, init_io);
            if (!self.files_created and !self.recreate_files and !started.existing_path and
                self.final_path.len == 0 and self.download_path.len > 0 and
                !std.mem.eql(u8, self.save_path, self.download_path))
                return error.UseDownloadPath;
            // Creating the files would make them look complete.
            if (self.unchecked != null and !self.files_created and !(started.has_all_files and started.hasAllHashes())) return error.FilesIncomplete;

            const priorities = if (self.start_priorities) |fp| if (fp.len == session.manifest.files.len) fp else null else null;
            if (self.shared_event_loop != null and self.shared_event_loop.?.data_files.limit != 0) {
                const batch = self.shared_event_loop.?.data_files.start_batch;
                started.store = PieceStore.initPooled(self.allocator, session, init_io, priorities, self.bypass_page_cache, batch) catch |err| {
                    failure.* = .{ .operation = .open, .err = err };
                    return err;
                };
                const ids = started.store.?.identities;
                started.shared_fds = try self.allocator.alloc(posix.fd_t, ids.len);
                started.shared_file_devices = try self.allocator.dupe(?disk_failure.StorageDevice, started.store.?.file_devices);
                if (priorities) |fp| {
                    started.file_space = try self.allocator.alloc(FileSpace, ids.len);
                    for (started.file_space, ids, session.manifest.files, fp) |*state, id, file, priority| {
                        state.* = if (priority == .do_not_download and file.length != 0)
                            .{ .state = .sparse, .wanted = false, .missing = id.missing }
                        else
                            .{};
                    }
                }
                return started;
            }
            started.store = PieceStore.initWithPriorities(self.allocator, session, init_io, priorities) catch |err| {
                failure.* = .{ .operation = .open, .err = err };
                return err;
            };
            // Needed for both recheck and serving pieces.
            started.shared_fds = try started.store.?.fileHandles(self.allocator);
            started.shared_file_devices = try self.allocator.dupe(?disk_failure.StorageDevice, started.store.?.file_devices);
            if (priorities) |fp| started.file_space = try fileSpaceOf(self.allocator, session, started.shared_fds.?, fp);
            if (self.bypass_page_cache) started.dropPageCache(init_io) catch |err| {
                failure.* = .{ .operation = .sync, .err = err };
                return err;
            };
            return started;
        }

        /// A skipped file counts as sparse even where it seems to have its space:
        /// some file systems do not tell where the holes are.
        fn fileSpaceOf(allocator: std.mem.Allocator, session: *const session_mod.Session, fds: []const posix.fd_t, priorities: []const FilePriority) ![]FileSpace {
            const space = try allocator.alloc(FileSpace, fds.len);
            for (space, fds, session.manifest.files, priorities) |*one, fd, file, priority| {
                one.* = .{};
                if (priority != .do_not_download or file.length == 0) continue;
                const missing = if (storage.disk_space.missing(fd, file.length)) |m| m.bytes else file.length;
                one.* = .{ .state = .sparse, .wanted = false, .missing = missing };
            }
            return space;
        }

        /// For a torrent that is new in this process. An older varuna kept these
        /// values after a restart but not the torrent itself, so the user had to
        /// add it again. Its pieces do not count: see `adoptStarted`.
        fn loadResumeState(self: *const Self, started: *Started) void {
            const db_path = self.resume_db_path orelse return;
            var db = ResumeDb.open(db_path) catch return;
            defer db.close();
            started.resume_loaded = true;
            // Lifetime transfer stats, so share ratio survives restarts.
            started.transfer_stats = db.loadTransferStats(self.info_hash);
            started.rate_limits = db.loadRateLimits(self.info_hash);
            started.share_limits = db.loadShareLimits(self.info_hash);
            started.category = db.loadTorrentCategory(self.allocator, self.info_hash) catch null;
            started.tags = db.loadTorrentTags(self.allocator, self.info_hash) catch &.{};
            const overrides = db.loadTrackerOverrides(self.allocator, self.info_hash) catch return;
            defer ResumeDb.freeTrackerOverrides(self.allocator, overrides);
            started.tracker_overrides = TrackerOverrides.fromList(self.allocator, overrides) catch .{};
        }

        /// Opening the files would create the missing ones, and the torrent
        /// would start again from nothing. If they were there before, their disk
        /// is probably missing, so stop instead.
        fn checkFiles(self: *const Self, started: *Started, failure: *?disk_failure.Failure, io: *IO) !void {
            const session = &started.session;
            const pieces = if (self.resume_pieces) |*pieces| pieces else null;
            var some_exist = false;
            started.has_all_files = true;
            for (session.manifest.files, session.layout.files, 0..) |file, extent, file_index| {
                const found: ?anyerror = if (self.fileSize(io, file.full_path)) |size| blk: {
                    started.existing_path = true;
                    if (size > 0) started.found_files = true;
                    break :blk if (size < file.length) error.UnexpectedEndOfFile else null;
                } else |err| blk: {
                    started.existing_path = started.existing_path or err != error.FileNotFound;
                    break :blk err;
                };
                if (found != null and file.length > 0) started.has_all_files = false;
                if (found == null) {
                    some_exist = true;
                    continue;
                }
                if (file.length == 0 or !self.files_created) continue;
                if (countPieces(pieces, extent.first_piece, extent.end_piece_exclusive) == 0) continue;
                failure.* = .{ .operation = .open, .err = found.?, .file_index = @intCast(file_index) };
                return found.?;
            }
            if (self.files_created and !some_exist) {
                failure.* = .{ .operation = .open, .err = error.FileNotFound };
                return error.FileNotFound;
            }
        }

        /// Whether the file must exist: it has a piece that is finished, or that
        /// was before the last stop and is still to be verified. `extent` is a
        /// file of the layout.
        pub fn hasFinishedPieceIn(self: *Self, extent: anytype) bool {
            if (self.piece_tracker) |*pt| {
                if (pt.countCompleteInRange(extent.first_piece, extent.end_piece_exclusive) > 0) return true;
            }
            const pieces = if (self.resume_pieces) |*finished| finished else null;
            const unverified = if (self.unverified_pieces) |*doubtful| doubtful else null;
            for ([_]?*const Bitfield{ pieces, unverified }) |some| {
                if (countPieces(some, extent.first_piece, extent.end_piece_exclusive) > 0) return true;
            }
            return false;
        }

        /// Where a skipped file may hold something of worth, for a move. Null for
        /// any other file, and wherever that is not certain.
        pub fn rangesInUse(self: *Self, allocator: std.mem.Allocator, file_index: usize) !?[]MoveJob.Range {
            const priorities = self.file_priorities orelse return null;
            if (file_index >= priorities.len or apiPriorityToEnum(priorities[file_index]) != .do_not_download) return null;
            // A check may find any piece in the files.
            if (self.startup_recheck_requested or !self.files_created) return null;
            if (self.piece_tracker == null and self.resume_pieces == null) return null;
            const layout = if (self.session) |*loaded| &loaded.layout else return null;

            const file = layout.files[file_index];
            var ranges: std.ArrayList(MoveJob.Range) = .empty;
            errdefer ranges.deinit(allocator);
            for (file.first_piece..file.end_piece_exclusive) |index| {
                const piece: u32 = @intCast(index);
                if (!self.mayHavePiece(piece)) continue;
                const part = layout.pieceInFile(file, piece);
                const last = if (ranges.items.len > 0) &ranges.items[ranges.items.len - 1] else null;
                if (last != null and last.?.end == part.start) last.?.end = part.end else try ranges.append(allocator, .{ .start = part.start, .end = part.end });
            }
            return try ranges.toOwnedSlice(allocator);
        }

        fn mayHavePiece(self: *Self, piece: u32) bool {
            if (self.piece_tracker) |*pt| {
                // One that arrived may be written at this moment.
                if (pt.isPieceComplete(piece) or pt.hasArrived(piece)) return true;
            }
            for ([_]*const ?Bitfield{ &self.resume_pieces, &self.unverified_pieces }) |some| {
                if (some.*) |*pieces| if (pieces.has(piece)) return true;
            }
            return false;
        }

        fn countPieces(pieces: ?*const Bitfield, first: u32, end: u32) u32 {
            const bitfield = pieces orelse return 0;
            var count: u32 = 0;
            for (first..end) |piece| count += @intFromBool(bitfield.has(@intCast(piece)));
            return count;
        }

        fn stopInternal(self: *Self) void {
            // The next start reads the pieces in doubt, whatever the sync says.
            if (self.shared_event_loop) |sel| sel.cancelLastSync(self);
            self.keepFinishedPieces();
            if (self.shared_fds) |fds| {
                self.allocator.free(fds);
                self.shared_fds = null;
            }
            if (self.shared_file_devices) |devices| {
                self.allocator.free(devices);
                self.shared_file_devices = null;
            }
            self.allocator.free(self.file_space);
            self.file_space = &.{};
            if (self.store) |*s| {
                if (self.shared_event_loop) |sel| sel.closeStore(s.*) else s.deinit();
                self.store = null;
            }
            if (self.piece_tracker) |*pt| {
                self.was_finished = pt.isComplete();
                pt.deinit(self.allocator);
                self.piece_tracker = null;
            }
            // `session` stays, so that the files and trackers can be shown.
            self.torrent_id_in_shared = null;
            self.pending_seed_setup = false;
            self.discardStarted();
        }

        /// Called by the main thread to set up seed mode for this session
        /// in the shared event loop. Creates the torrent context if needed,
        /// sets complete_pieces, and returns true on success.
        pub fn integrateSeedIntoEventLoop(self: *Self) bool {
            const sel = self.shared_event_loop orelse return false;
            if (self.session == null or self.piece_tracker == null or self.shared_fds == null) return false;

            // Ensure the torrent is registered in the shared event loop
            if (self.torrent_id_in_shared == null) {
                const tid = sel.addTorrentWithKey(
                    &self.session.?,
                    &self.piece_tracker.?,
                    self.shared_fds.?,
                    self.shared_file_devices orelse &.{},
                    self.peer_id,
                    self.tracker_key,
                    self.is_private,
                ) catch return false;
                self.torrent_id_in_shared = tid;
                if (self.store) |*stored| stored.owner_torrent_id = tid;
                sel.setUncheckedPieces(tid, if (self.unchecked) |*unchecked| unchecked else null);

                // Apply per-torrent speed limits to the event loop context
                if (self.dl_limit > 0) sel.setTorrentDlLimit(tid, self.dl_limit);
                if (self.ul_limit > 0) sel.setTorrentUlLimit(tid, self.ul_limit);

                // Apply file priorities and sequential mode
                _ = self.applyFilePriorities();
                self.applySequentialMode();
                self.applyFirstLastPiecePrio();
                self.applySuperSeeding();
            }

            // Set the complete_pieces bitfield so seed mode can serve pieces
            sel.setTorrentCompletePieces(
                self.torrent_id_in_shared.?,
                &self.piece_tracker.?.complete,
            );

            // DHT announce: tell the network we are seeding this torrent.
            // Disabled for private torrents (BEP 27) — gated inside
            // `dhtAnnouncePeer`, mirrored by `tests/private_torrent_dht_test.zig`.
            // BEP 52: announce against both v1 and (truncated) v2 hashes for
            // hybrid torrents so v2-only searchers can find us.
            if (sel.dht_engine) |engine| {
                _ = self.dhtAnnouncePeer(engine);
            }

            self.pending_seed_setup = false;
            return true;
        }

        /// Check if this session just completed downloading and needs seed setup,
        /// or has to download again because a skipped file is wanted now.
        /// Called from the main thread during periodic checks.
        pub fn checkSeedTransition(self: *Self) bool {
            const pt = &(self.piece_tracker orelse return false);
            if (self.state == .seeding and !pt.isComplete()) {
                self.endSeeding();
                self.state = .downloading;
                self.resetInactiveSeeding();
                // Seeds may have left us when we needed nothing.
                self.scheduleReannounce() catch {};
                return false;
            }
            if (self.state != .downloading or !pt.isComplete()) return false;

            // Transition to seeding
            self.beginSeeding();
            self.persistNewCompletions();
            self.flushResume();

            // Signal seed setup needed
            self.pending_seed_setup = true;

            self.scheduleWantedCompletionAnnounce() catch {};

            return true;
        }

        fn trackerEventForWantedCompletion(self: *Self) ?tracker.announce.Request.Event {
            const pt = &(self.piece_tracker orelse return null);
            return if (pt.isFullComplete()) .completed else null;
        }

        fn effectiveAnnounceInterval(self: *const Self, tracker_interval: u32) u32 {
            const default_interval = if (self.default_announce_interval > 0)
                self.default_announce_interval
            else
                default_announce_interval_seconds;
            const min_interval = if (self.min_announce_interval > 0)
                self.min_announce_interval
            else
                min_announce_interval_seconds;
            const base_interval = if (tracker_interval > 0) tracker_interval else default_interval;
            return @max(base_interval, min_interval);
        }

        fn recordAnnounceSchedule(self: *Self, now: i64, tracker_interval: u32) void {
            const interval = self.effectiveAnnounceInterval(tracker_interval);
            self.announce_interval.store(interval, .release);
            self.next_announce_time.store(now + @as(i64, @intCast(interval)), .release);
        }

        fn periodicAnnounceDue(self: *const Self, now: i64) bool {
            const next = self.next_announce_time.load(.acquire);
            return next == 0 or now >= next;
        }

        pub fn configureAnnounceIntervals(self: *Self, default_interval: u32, min_interval: u32) void {
            self.default_announce_interval = if (default_interval > 0)
                default_interval
            else
                default_announce_interval_seconds;
            self.min_announce_interval = if (min_interval > 0)
                min_interval
            else
                min_announce_interval_seconds;
            self.announce_interval.store(self.effectiveAnnounceInterval(0), .release);
            self.next_announce_time.store(0, .release);
        }

        fn trackerBytesLeft(self: *Self) u64 {
            if (self.piece_tracker) |*pt| return pt.bytesRemaining();
            if (self.session) |*session| return session.totalSize();
            // The size is unknown, but 0 would mean that we are a seed.
            if (self.torrent_bytes.len == 0 and self.is_magnet) return 16 * 1024;
            return self.total_size;
        }

        fn makeAnnounceRequest(self: *Self, event: ?tracker.announce.Request.Event) ?tracker.announce.Request {
            if (self.disable_trackers and !self.is_private) return null;
            const speed_stats = if (self.shared_event_loop) |sel|
                if (self.torrent_id_in_shared) |tid| sel.getSpeedStats(tid) else @import("../io/event_loop.zig").SpeedStats{}
            else
                @import("../io/event_loop.zig").SpeedStats{};
            return .{
                .announce_url = "",
                .info_hash = self.info_hash,
                .peer_id = self.peer_id,
                .port = self.port,
                .uploaded = self.baseline_uploaded + speed_stats.ul_total,
                .downloaded = self.baseline_downloaded + speed_stats.dl_total,
                .left = self.trackerBytesLeft(),
                .event = event,
                .key = self.tracker_key,
            };
        }

        /// The swarms of this torrent, each with its own announce.
        fn swarmHashes(self: *const Self) [2]?[20]u8 {
            return .{ self.info_hash, self.otherSwarmHash() };
        }

        fn submitTrackerJob(self: *Self, tracker_url: []const u8, url: []const u8, kind: TrackerRequest.Kind, swarm_hash: [20]u8, on_complete: HttpExecutor.CompletionFn) !void {
            const executor = self.tracker_executor orelse return error.MissingTrackerExecutor;
            try self.tracker_requests.ensureUnusedCapacity(self.allocator, 1);
            var job: HttpExecutor.Job = try .init(@ptrCast(self), on_complete, try Url.parse(url));
            if (kind == .announce) job.order = announceOrder(swarm_hash);
            const handle = try executor.submit(job);
            self.noteTrackerSubmission(.{ .kind = kind, .swarm_hash = swarm_hash, .tracker_url = tracker_url, .handle = .{ .http = handle } });
        }

        fn submitUdpTrackerJob(self: *Self, tracker_url: []const u8, job: UdpTrackerExecutor.Job, kind: TrackerRequest.Kind) !void {
            const executor = self.udp_tracker_executor orelse return error.MissingTrackerExecutor;
            try self.tracker_requests.ensureUnusedCapacity(self.allocator, 1);
            const handle = try executor.submit(job);
            self.noteTrackerSubmission(.{ .kind = kind, .swarm_hash = job.info_hash, .tracker_url = tracker_url, .handle = .{ .udp = handle } });
        }

        fn trackerOperation(self: *Self, request: TrackerRequest) *@import("../tracker/status.zig").Operation {
            const status = self.tracker_statuses.getPtr(request.tracker_url).?;
            return switch (request.kind) {
                .announce => &status.announce,
                .scrape => &status.scrape,
            };
        }

        fn noteTrackerSubmission(self: *Self, request: TrackerRequest) void {
            self.tracker_requests.appendAssumeCapacity(request);
            self.trackerOperation(request).start(Clock.realClock().now());
        }

        /// Whether an announce or a scrape waits for an answer.
        pub fn hasTrackerRequest(self: *const Self, kind: TrackerRequest.Kind) bool {
            for (self.tracker_requests.items) |request| {
                if (request.kind == kind) return true;
            }
            return false;
        }

        fn roundIsRunning(self: *const Self) bool {
            for (self.tracker_requests.items) |request| {
                if (request.in_round) return true;
            }
            return false;
        }

        /// Every tracker callback of this session starts with this.
        fn trackerRequestEnded(self: *Self, handle: TrackerRequest.Handle) TrackerRequest {
            for (self.tracker_requests.items, 0..) |request, i| {
                if (!std.meta.eql(request.handle, handle)) continue;
                return self.tracker_requests.swapRemove(i);
            }
            unreachable; // only `cancelTrackerRequests` forgets a request, and then no callback runs
        }

        /// None of the callbacks runs after this.
        pub fn cancelTrackerRequests(self: *Self) void {
            while (self.tracker_requests.pop()) |request| {
                self.trackerOperation(request).cancel();
                self.cancelTrackerRequest(request);
            }
        }

        fn cancelTrackerRequest(self: *Self, request: TrackerRequest) void {
            switch (request.handle) {
                .http => |handle| self.tracker_executor.?.cancel(handle),
                .udp => |handle| self.udp_tracker_executor.?.cancel(handle),
            }
        }

        fn scheduleWantedCompletionAnnounce(self: *Self) !void {
            const event = self.trackerEventForWantedCompletion();
            if (event == .completed) self.completion_unconfirmed = true;
            const request = self.makeAnnounceRequest(event orelse self.unconfirmed_event) orelse return;
            if (self.roundIsRunning()) return;
            try self.announceToAll(request);
        }

        pub fn scheduleStartedAnnounce(self: *Self) !void {
            const request = self.makeAnnounceRequest(.started) orelse return;
            if (self.roundIsRunning()) return;
            try self.announceToAll(request);
        }

        pub fn scheduleReannounce(self: *Self) !void {
            const event = if (self.unconfirmed_event == null and self.completion_unconfirmed) .completed else self.unconfirmed_event;
            const request = self.makeAnnounceRequest(event) orelse return;
            if (self.roundIsRunning()) return;
            try self.announceToAll(request);
        }

        /// A tracker can key a membership by IP and port. A port change must
        /// leave the old endpoint before joining with the new one.
        pub fn peerNetworkChanged(self: *Self, port: u16, interface_changed: bool) void {
            self.letGoOfAnnounces(null, if (interface_changed) .cancel else .finish);
            self.cancelTrackerRequests();
            if (interface_changed) {
                // The previous address may be unreachable from the new
                // source. A goodbye from here could stop a different entry.
                self.memberships.clearRetainingCapacity();
            } else {
                for (self.effectiveTrackers()) |url| self.sendGoodbyes(url);
            }
            self.port = port;
            self.unconfirmed_event = .started;
            self.failed_announces = 0;
            self.next_announce_time.store(0, .release);
        }

        /// Announce to the trackers that do not know this torrent. The others are
        /// not disturbed.
        pub fn announceToNewTrackers(self: *Self) !void {
            const request = self.makeAnnounceRequest(.started) orelse return;
            if (self.is_private) {
                if (self.private_tracker != null or self.roundIsRunning()) return;
                return self.announceToPrivateTracker(request);
            }
            if (self.memberships.items.len == 0) return self.announceToAll(request);
            _ = self.submitAnnounces(request, .new_trackers, self.effectiveTrackers());
        }

        /// Tell the trackers that this torrent is gone, each tracker and swarm that
        /// it has announced itself to. Does not wait for them, and the session may
        /// go away after this. A later announce of the same swarm, also from a new
        /// session, arrives after it: see `order` in `RequestQueueOf`.
        pub fn leaveTrackers(self: *Self) void {
            if (self.is_private) {
                self.leavePrivateTracker(.finish);
                self.private_tracker_pass +%= 1;
            } else {
                self.letGoOfAnnounces(null, .finish);
                for (self.effectiveTrackers()) |tracker_url| self.sendGoodbyes(tracker_url);
            }
            self.memberships.clearRetainingCapacity();
        }

        /// The same for one tracker, after the user has taken it away.
        fn leaveTracker(self: *Self, tracker_url: []const u8) void {
            if (self.hasTracker(tracker_url)) return;
            if (self.is_private) {
                if (self.isActivePrivateTracker(tracker_url)) {
                    self.leavePrivateTracker(.cancel);
                    self.private_tracker_pass +%= 1;
                    self.next_announce_time.store(0, .release);
                }
                self.forgetTrackerStatus(tracker_url);
                return;
            }
            const round_was_running = self.roundIsRunning();
            self.letGoOfAnnounces(tracker_url, .finish);
            var i = self.tracker_requests.items.len;
            while (i > 0) {
                i -= 1;
                const request = self.tracker_requests.items[i];
                if (request.kind != .scrape or !std.mem.eql(u8, request.tracker_url, tracker_url)) continue;
                _ = self.tracker_requests.swapRemove(i);
                self.trackerOperation(request).cancel();
                self.cancelTrackerRequest(request);
            }
            self.sendGoodbyes(tracker_url);
            self.forgetTrackerStatus(tracker_url);
            // The round may have waited only for this one.
            if (round_was_running) self.announceFailed();
        }

        const InFlight = enum { finish, cancel };

        fn leavePrivateTracker(self: *Self, in_flight: InFlight) void {
            const url = self.private_tracker orelse return;
            self.letGoOfAnnounces(null, in_flight);
            // Every remaining request is a scrape of the old tracker. Its
            // counts cannot be used for the new tracker, even if it replies late.
            self.cancelTrackerRequests();
            self.sendGoodbyes(url);
            self.private_tracker = null;
            self.scrape_result = null;
            self.last_scrape_time = 0;
            if (self.pending_peers) |peers| {
                self.allocator.free(peers);
                // Non-null tells the main loop to register a newly loaded torrent.
                self.pending_peers = &.{};
            }
            const el = self.shared_event_loop orelse return;
            if (self.torrent_id_in_shared) |tid| el.dropPrivateTrackerPeers(tid);
        }

        pub fn isActivePrivateTracker(self: *const Self, url: []const u8) bool {
            return self.private_tracker != null and std.mem.eql(u8, self.private_tracker.?, url);
        }

        /// The tracker executor, API and edits use this state on the event-loop
        /// thread. Messages are borrowed until the next change to this tracker.
        pub fn trackerStatus(self: *const Self, url: []const u8) TrackerStatus {
            return self.tracker_statuses.get(url) orelse .{};
        }

        const TrackerErrorFlags = struct {
            has_tracker_error: bool = false,
            has_tracker_warning: bool = false,
            has_other_announce_error: bool = false,
        };

        /// The caller holds the session mutex. qBittorrent exposes these
        /// aggregate announce flags in sync/maindata.
        fn trackerErrorFlagsLocked(self: *Self) TrackerErrorFlags {
            if (self.effectiveTrackerSourceHash() == null) return .{};
            var flags: TrackerErrorFlags = .{};
            for (self.effective_trackers.items(.url)) |url| {
                const status = self.trackerStatus(url);
                flags.has_tracker_error = flags.has_tracker_error or status.announce.consecutive_failures > 0;
                flags.has_tracker_warning = flags.has_tracker_warning or
                    status.announce.warning.len > 0 or status.scrape.warning.len > 0;
            }
            return flags;
        }

        fn ensureTrackerStatus(self: *Self, url: []const u8) ![]const u8 {
            if (self.tracker_statuses.getKey(url)) |key| return key;
            const owned = try self.allocator.dupe(u8, url);
            errdefer self.allocator.free(owned);
            try self.tracker_statuses.putNoClobber(self.allocator, owned, .{});
            return owned;
        }

        fn forgetTrackerStatus(self: *Self, url: []const u8) void {
            if (self.tracker_statuses.fetchRemove(url)) |entry| {
                self.allocator.free(entry.key);
                var status = entry.value;
                status.deinit(self.allocator);
            }
        }

        /// Release the request and history tables once all requests are detached.
        pub fn deinitTrackerState(self: *Self) void {
            self.invalidateEffectiveTrackers();
            self.effective_trackers.deinit(self.allocator);
            self.tracker_requests.deinit(self.allocator);
            self.clearTrackerStatuses();
            self.tracker_statuses.deinit(self.allocator);
            self.memberships.deinit(self.allocator);
        }

        fn clearTrackerStatuses(self: *Self) void {
            var iterator = self.tracker_statuses.iterator();
            while (iterator.next()) |entry| {
                self.allocator.free(entry.key_ptr.*);
                entry.value_ptr.deinit(self.allocator);
            }
            self.tracker_statuses.clearRetainingCapacity();
        }

        /// To each swarm that this tracker has us in.
        fn sendGoodbyes(self: *Self, tracker_url: []const u8) void {
            for (self.swarmHashes()) |swarm_hash| {
                const hash = swarm_hash orelse continue;
                const i = std.mem.findScalar(u64, self.memberships.items, membershipKey(tracker_url, hash)) orelse continue;
                _ = self.memberships.swapRemove(i);
                const sel = self.shared_event_loop orelse continue;
                var request = self.makeAnnounceRequest(.stopped) orelse continue;
                request.announce_url = tracker_url;
                request.info_hash = hash;
                self.sendGoodbye(sel, request) catch |err| {
                    log.warn("could not send stopped announce", .{ .info_hash = self.info_hash_hex, .reason = err });
                    continue;
                };
                sel.goodbyes_in_flight += 1;
            }
        }

        /// Detach callbacks for the selected tracker. An announce on its
        /// way may have reached the tracker, so it gets a `stopped`. Null is for all.
        fn letGoOfAnnounces(self: *Self, tracker_url: ?[]const u8, in_flight: InFlight) void {
            var i = self.tracker_requests.items.len;
            while (i > 0) {
                i -= 1;
                const request = self.tracker_requests.items[i];
                if (request.kind != .announce) continue;
                if (tracker_url) |url| if (!std.mem.eql(u8, request.tracker_url, url)) continue;
                _ = self.tracker_requests.swapRemove(i);
                self.trackerOperation(request).cancel();
                const has_started = switch (request.handle) {
                    .http => |handle| self.tracker_executor.?.letGo(handle),
                    .udp => |handle| self.udp_tracker_executor.?.letGo(handle),
                };
                // On stop the executor finishes a started request before its
                // goodbye. Only a switch to another private tracker cuts it short.
                if (has_started and in_flight == .cancel) self.cancelTrackerRequest(request);
                if (has_started or !request.begins_membership) continue;
                _ = self.memberships.swapRemove(std.mem.findScalar(u64, self.memberships.items, request.membership).?);
            }
        }

        fn sendGoodbye(self: *Self, sel: *EventLoop, request: tracker.announce.Request) !void {
            if (self.udpAnnounceJob(request, udpGoodbyeEnded)) |announce_job| {
                var job = announce_job;
                job.context = @ptrCast(sel);
                _ = try self.udp_tracker_executor.?.submit(job);
                return;
            }
            const url = try tracker.announce.buildUrl(self.allocator, request);
            defer self.allocator.free(url);
            const executor = self.tracker_executor orelse return error.MissingTrackerExecutor;
            var job: HttpExecutor.Job = try .init(@ptrCast(sel), httpGoodbyeEnded, try Url.parse(url));
            job.order = announceOrder(request.info_hash);
            _ = try executor.submit(job);
        }

        fn membershipKey(tracker_url: []const u8, swarm_hash: [20]u8) u64 {
            return std.hash.Wyhash.hash(announceOrder(swarm_hash), tracker_url);
        }

        /// A tracker gets the announces of a swarm in the order in which they
        /// were made. Otherwise the `stopped` of a pause could arrive after the
        /// `started` of the resume that follows it.
        fn announceOrder(swarm_hash: [20]u8) u64 {
            return @max(1, std.mem.readInt(u64, swarm_hash[0..8], .big));
        }

        fn announceToAll(self: *Self, base_request: tracker.announce.Request) !void {
            if (self.is_private) return self.announceToPrivateTracker(base_request);
            if (self.submitAnnounces(base_request, .round, self.effectiveTrackers()) == 0) return error.NoTrackers;
            self.startAnnounceRound(base_request.event);
        }

        fn startAnnounceRound(self: *Self, event: ?tracker.announce.Request.Event) void {
            self.unconfirmed_event = event;
            self.announce_answered = false;
            self.recordAnnounceSchedule(Clock.realClock().now(), self.announce_interval.load(.acquire));
        }

        fn announceToPrivateTracker(self: *Self, base_request: tracker.announce.Request) error{NoTrackers}!void {
            // Keep a working backup until it fails, even if an earlier tier
            // has recovered or the user adds another tracker.
            if (self.private_tracker) |url| {
                if (self.trackerStatus(url).announce.state() != .failed) {
                    if (self.submitPrivateAnnounce(base_request, url)) return;
                    self.retryAnnounceLater();
                    return error.NoTrackers;
                }
            }
            for (self.effectiveTrackers()) |url| {
                if (self.trackerStatus(url).tried_in_pass == self.private_tracker_pass) continue;
                if (self.submitPrivateAnnounce(base_request, url)) return;
            }
            self.private_tracker_pass +%= 1;
            self.retryAnnounceLater();
            return error.NoTrackers;
        }

        fn submitPrivateAnnounce(self: *Self, base_request: tracker.announce.Request, url: []const u8) bool {
            const owned_url = self.ensureTrackerStatus(url) catch return false;
            const switching = !self.isActivePrivateTracker(url);
            var request = base_request;
            if (switching) {
                self.leavePrivateTracker(.cancel);
                request.event = .started;
            }
            self.tracker_statuses.getPtr(owned_url).?.tried_in_pass = self.private_tracker_pass;
            if (self.submitAnnounces(request, .round, &.{owned_url}) == 0) return false;
            self.private_tracker = owned_url;
            self.startAnnounceRound(request.event);
            return true;
        }

        /// Returns how many it submitted.
        fn submitAnnounces(self: *Self, base_request: tracker.announce.Request, to: enum { round, new_trackers }, urls: []const []const u8) u32 {
            var submitted: u32 = 0;
            for (urls) |tracker_url| for (self.swarmHashes()) |swarm_hash| {
                var request = base_request;
                request.info_hash = swarm_hash orelse continue;
                const key = membershipKey(tracker_url, request.info_hash);
                const is_member = std.mem.findScalar(u64, self.memberships.items, key) != null;
                if (is_member and to == .new_trackers) continue;
                if (!is_member) {
                    if (self.is_private) request.event = .started;
                    self.memberships.ensureUnusedCapacity(self.allocator, 1) catch continue;
                }

                request.announce_url = self.ensureTrackerStatus(tracker_url) catch continue;
                self.submitAnnounce(request) catch |err| {
                    self.tracker_statuses.getPtr(request.announce_url).?.announce.submitFailed(self.allocator, Clock.realClock().now(), @errorName(err));
                    continue;
                };
                const submission = &self.tracker_requests.items[self.tracker_requests.items.len - 1];
                submission.membership = key;
                submission.in_round = to == .round;
                submitted += 1;
                if (is_member) continue;
                self.memberships.appendAssumeCapacity(key);
                submission.begins_membership = true;
            };
            return submitted;
        }

        fn submitAnnounce(self: *Self, request: tracker.announce.Request) !void {
            if (self.udpAnnounceJob(request, udpAnnounceComplete)) |job| return self.submitUdpTrackerJob(request.announce_url, job, .announce);
            const url = try tracker.announce.buildUrl(self.allocator, request);
            defer self.allocator.free(url);
            try self.submitTrackerJob(request.announce_url, url, .announce, request.info_hash, announceComplete);
        }

        /// The announce for the UDP executor, or null if this is not a UDP
        /// tracker or cannot be one.
        fn udpAnnounceJob(self: *Self, request: tracker.announce.Request, on_complete: UdpTrackerExecutor.CompletionFn) ?UdpTrackerExecutor.Job {
            const udp_mod = @import("../tracker/udp.zig");

            const parsed = Url.parse(request.announce_url) catch return null;
            if (parsed.scheme != .udp) return null;
            const executor = self.udp_tracker_executor orelse return null;

            const key_value: u32 = if (request.key) |k| std.mem.readInt(u32, k[0..4], .big) else udp_mod.generateTransactionId(executor.random);
            var job = UdpTrackerExecutor.Job{
                .context = @ptrCast(self),
                .on_complete = on_complete,
                .kind = .announce,
                .order = announceOrder(request.info_hash),
                .port = parsed.port,
                .info_hash = request.info_hash,
                .peer_id = request.peer_id,
                .downloaded = request.downloaded,
                .left = request.left,
                .uploaded = request.uploaded,
                .event = udp_mod.eventToUdp(request.event),
                .key = key_value,
                .num_want = @intCast(@min(request.numwant, std.math.maxInt(i32))),
                .listen_port = request.port,
            };
            job.setHost(parsed.host) catch return null;
            return job;
        }

        fn udpAnnounceComplete(context: *anyopaque, result: UdpTrackerExecutor.RequestResult) void {
            const self: *Self = @ptrCast(@alignCast(context));
            const request = self.trackerRequestEnded(.{ .udp = result.handle });

            const udp_mod = @import("../tracker/udp.zig");
            if (result.err) |err| {
                if (self.trackerNetworkChanged(request, err)) return;
                return self.announceRequestFailed(request, result.failure_message orelse @errorName(err));
            }
            const ann_resp = udp_mod.AnnounceResponse.decode(result.body orelse "") catch |err| return self.announceRequestFailed(request, @errorName(err));
            const peers = ann_resp.parsePeers(self.allocator) catch |err| return self.announceRequestFailed(request, @errorName(err));
            defer self.allocator.free(peers);
            self.announceAnswered(request, ann_resp.interval, peers, ann_resp.seeders, ann_resp.leechers, "");
        }

        /// A tracker answered an announce of this session.
        fn announceAnswered(self: *Self, request: TrackerRequest, interval: u32, peers: []const tracker.announce.Peer, seeds: ?u32, leeches: ?u32, warning: []const u8) void {
            const now = Clock.realClock().now();
            const status = self.tracker_statuses.getPtr(request.tracker_url).?;
            status.announce.succeed(self.allocator, now, warning);
            status.announce_counts = .{ .peers = @intCast(peers.len), .seeds = seeds, .leeches = leeches };
            const el = self.shared_event_loop orelse return;
            if (request.in_round) {
                if (self.private_tracker != null) self.private_tracker_pass +%= 1;
                self.announce_answered = true;
                self.failed_announces = 0;
                if (self.unconfirmed_event == .completed) self.completion_unconfirmed = false;
                self.unconfirmed_event = null;
                self.recordAnnounceSchedule(now, if (interval > 0) interval else self.announce_interval.load(.acquire));
            }
            if (peers.len == 0) return;

            self.mutex.lock();
            defer self.mutex.unlock();
            const torrent_id = self.torrent_id_in_shared;
            if (self.is_private and torrent_id != null) {
                // These callbacks run on the event loop thread. Admit private
                // peers here so switching trackers can discard them together
                // with every other candidate, including ones waiting to retry.
                for (peers) |peer| {
                    _ = el.enqueuePeerCandidateWithSwarmHash(peer.address, torrent_id.?, request.swarm_hash, .tracker) catch continue;
                }
                return;
            }
            const addrs = self.allocator.alloc(net.Address, peers.len) catch return;
            for (addrs, peers) |*addr, peer| addr.* = peer.address;
            if (torrent_id) |tid| {
                el.enqueueAnnounceResult(tid, request.swarm_hash, addrs) catch self.allocator.free(addrs);
                return;
            }
            defer self.allocator.free(addrs);
            switch (self.state) {
                .metadata_fetching => _ = self.addMagnetPeers(addrs),
                // The metadata came first. The download starts with these.
                .checking => {
                    const pending = self.allocator.alloc(PendingPeer, addrs.len) catch return;
                    defer self.allocator.free(pending);
                    for (pending, addrs) |*peer, addr| peer.* = .{ .address = addr };
                    self.addPendingPeers(pending) catch {};
                },
                .downloading, .seeding, .paused, .stopped, .queued, .@"error" => {},
            }
        }

        /// A tracker did not answer, or said no. If none of them did better, do
        /// not wait for a whole interval.
        fn announceFailed(self: *Self) void {
            if (self.roundIsRunning()) return;
            // Otherwise `announceAnswered` has set the time for the next round.
            if (self.announce_answered) return;
            self.retryAnnounceLater();
        }

        fn announceRequestFailed(self: *Self, request: TrackerRequest, message: []const u8) void {
            self.trackerOperation(request).fail(self.allocator, Clock.realClock().now(), message);
            if (!request.in_round) return;
            if (self.private_tracker == null) return self.announceFailed();
            if (self.roundIsRunning() or self.announce_answered) return;
            // Submit on the next maintenance pass. The executor may still be
            // draining this server's queue from inside this callback.
            self.next_announce_time.store(0, .release);
        }

        fn trackerNetworkChanged(self: *Self, request: TrackerRequest, err: anyerror) bool {
            if (err != error.NetworkInterfaceChanged) return false;
            self.trackerOperation(request).cancel();
            switch (request.kind) {
                .announce => {
                    self.tracker_statuses.getPtr(request.tracker_url).?.tried_in_pass = 0;
                    self.next_announce_time.store(0, .release);
                },
                .scrape => self.last_scrape_time = 0,
            }
            return true;
        }

        fn retryAnnounceLater(self: *Self) void {
            const interval: i64 = self.announce_interval.load(.acquire);
            const delay = @min(announce_retry_s << @min(self.failed_announces, 10), interval);
            const el = self.shared_event_loop orelse return;
            // The trackers are not to blame, and answer as soon as we can ask.
            if (el.source.trouble == null) self.failed_announces +|= 1;
            self.next_announce_time.store(Clock.realClock().now() + delay, .release);
        }

        fn addPendingPeers(self: *Self, new: []const PendingPeer) !void {
            const old = self.pending_peers orelse &.{};
            const all = try std.mem.concat(self.allocator, PendingPeer, &.{ old, new });
            if (self.pending_peers) |peers| self.allocator.free(peers);
            self.pending_peers = all;
        }

        fn udpGoodbyeEnded(context: *anyopaque, _: UdpTrackerExecutor.RequestResult) void {
            const sel: *EventLoop = @ptrCast(@alignCast(context));
            sel.goodbyes_in_flight -= 1;
        }

        fn announceComplete(context: *anyopaque, result: HttpExecutor.RequestResult) void {
            const self: *Self = @ptrCast(@alignCast(context));
            const request = self.trackerRequestEnded(.{ .http = result.handle });
            if (result.err) |err| {
                if (self.trackerNetworkChanged(request, err)) return;
                return self.announceRequestFailed(request, @errorName(err));
            }

            // Stage 2 zero-alloc: parse the bencoded response into a stack-
            // allocated bump arena.  Typical announces are small (compact peer
            // lists are 6 B × peers; 1500 peers ≈ 9 KB).  64 KB gives margin
            // for non-compact, dict-form, or unusual encodings without ever
            // calling the parent allocator.  Out-of-bound responses fail this
            // announce and the tracker is retried later — safe and bounded.
            var arena_buf: [tracker_announce_arena_bytes]u8 = undefined;
            var fba = std.heap.FixedBufferAllocator.init(&arena_buf);

            var reason: ?[]const u8 = null;
            const answer = tracker.announce.parseResponseWithFailure(fba.allocator(), result.body orelse "", &reason);
            if (reason) |message| return self.announceRequestFailed(request, message);
            if (result.status != 200) {
                var buffer: [32]u8 = undefined;
                return self.announceRequestFailed(request, trackerHttpError(&buffer, result.status));
            }
            const resp = answer catch |err| return self.announceRequestFailed(request, @errorName(err));
            self.announceAnswered(request, resp.interval, resp.peers, resp.complete, resp.incomplete, resp.warning_message orelse "");
        }

        fn trackerHttpError(buffer: *[32]u8, status: u16) []const u8 {
            return std.fmt.bufPrint(buffer, "Tracker returned HTTP {d}", .{status}) catch unreachable;
        }

        fn httpGoodbyeEnded(context: *anyopaque, _: HttpExecutor.RequestResult) void {
            const sel: *EventLoop = @ptrCast(@alignCast(context));
            sel.goodbyes_in_flight -= 1;
        }

        /// Trigger a periodic event-less announce when the active torrent's
        /// announce interval has elapsed. Safe to call from the daemon's
        /// maintenance sweep; overlapping announces are suppressed by
        /// `scheduleReannounce`.
        /// Returns whether it did.
        pub fn maybeAnnounce(self: *Self) bool {
            self.mutex.lock();
            defer self.mutex.unlock();
            if (self.state != .downloading and self.state != .seeding) return false;
            if (self.disable_trackers and !self.is_private) return false;

            const now = Clock.realClock().now();
            const completion_waited = self.completion_unconfirmed and self.unconfirmed_event == null and self.announce_answered;
            if (!completion_waited and !self.periodicAnnounceDue(now)) return false;

            self.scheduleReannounce() catch {};
            return true;
        }

        /// Trigger a background scrape if enough time has passed (30 minutes).
        /// Safe to call from any thread. The shared tracker executor performs the
        /// scrape and updates scrape_result atomically. Returns whether it did.
        pub fn maybeScrape(self: *Self) bool {
            self.mutex.lock();
            defer self.mutex.unlock();
            if (self.state != .downloading and self.state != .seeding) return false;
            if (self.disable_trackers and !self.is_private) return false;
            if (self.is_private) {
                const url = self.private_tracker orelse return false;
                if (self.trackerStatus(url).announce.state() != .working) return false;
            }
            const now = Clock.realClock().now();
            const scrape_interval: i64 = 30 * 60; // 30 minutes
            if (now - self.last_scrape_time < scrape_interval) return false;

            // Avoid overlapping scrapes
            if (self.hasTrackerRequest(.scrape)) return false;

            self.last_scrape_time = now;
            self.scheduleScrape() catch {};
            return true;
        }

        fn scheduleScrape(self: *Self) !void {
            // The numbers of one swarm: the clients of a hybrid torrent are in both.
            const swarm_hash = self.swarmHashes()[0].?;
            const private_url = if (self.is_private) self.private_tracker orelse return error.NoTrackers else "";
            if (self.is_private and self.trackerStatus(private_url).announce.state() != .working) return error.NoTrackers;
            const tracker_urls = if (self.is_private) &.{private_url} else self.effectiveTrackers();
            if (tracker_urls.len == 0) return error.NoTrackers;

            for (tracker_urls) |url| {
                const announce_url = self.ensureTrackerStatus(url) catch continue;
                self.submitScrape(announce_url, swarm_hash) catch |err| {
                    if (err == error.ScrapeNotSupported) continue;
                    self.tracker_statuses.getPtr(announce_url).?.scrape.submitFailed(self.allocator, Clock.realClock().now(), @errorName(err));
                };
            }
        }

        fn submitScrape(self: *Self, announce_url: []const u8, swarm_hash: [20]u8) !void {
            if (self.udpScrapeJob(announce_url, swarm_hash)) |job| return self.submitUdpTrackerJob(announce_url, job, .scrape);
            const scrape_url = try tracker.scrape.buildScrapeUrl(self.allocator, announce_url, swarm_hash);
            defer self.allocator.free(scrape_url);
            try self.submitTrackerJob(announce_url, scrape_url, .scrape, swarm_hash, scrapeComplete);
        }

        fn udpScrapeJob(self: *Self, announce_url: []const u8, info_hash: [20]u8) ?UdpTrackerExecutor.Job {
            const parsed = Url.parse(announce_url) catch return null;
            if (parsed.scheme != .udp) return null;
            if (self.udp_tracker_executor == null) return null;

            var job = UdpTrackerExecutor.Job{
                .context = @ptrCast(self),
                .on_complete = udpScrapeComplete,
                .kind = .scrape,
                .port = parsed.port,
                .info_hash = info_hash,
            };
            job.setHost(parsed.host) catch return null;
            return job;
        }

        fn udpScrapeComplete(context: *anyopaque, result: UdpTrackerExecutor.RequestResult) void {
            const self: *Self = @ptrCast(@alignCast(context));
            const request = self.trackerRequestEnded(.{ .udp = result.handle });
            if (result.err) |err| {
                if (self.trackerNetworkChanged(request, err)) return;
                return self.scrapeFailed(request, result.failure_message orelse @errorName(err));
            }

            const udp_mod = @import("../tracker/udp.zig");
            const header = udp_mod.ScrapeResponse.decodeHeader(result.body orelse "") catch |err| return self.scrapeFailed(request, @errorName(err));
            const entry = udp_mod.ScrapeResponse.parseEntry(header.entry_data, 0) catch |err| return self.scrapeFailed(request, @errorName(err));
            self.scrapeAnswered(request, .{
                .complete = entry.seeders,
                .incomplete = entry.leechers,
                .downloaded = entry.completed,
            });
        }

        fn scrapeComplete(context: *anyopaque, result: HttpExecutor.RequestResult) void {
            const self: *Self = @ptrCast(@alignCast(context));
            const request = self.trackerRequestEnded(.{ .http = result.handle });
            if (result.err) |err| {
                if (self.trackerNetworkChanged(request, err)) return;
                return self.scrapeFailed(request, @errorName(err));
            }
            var reason: ?[]const u8 = null;
            const answer = tracker.scrape.parseScrapeResponseWithFailure(self.allocator, result.body orelse "", request.swarm_hash, &reason);
            if (reason) |message| return self.scrapeFailed(request, message);
            if (result.status != 200) {
                var buffer: [32]u8 = undefined;
                return self.scrapeFailed(request, trackerHttpError(&buffer, result.status));
            }
            self.scrapeAnswered(request, answer catch |err| return self.scrapeFailed(request, @errorName(err)));
        }

        fn scrapeAnswered(self: *Self, request: TrackerRequest, stats: tracker.scrape.ScrapeResult) void {
            self.mutex.lock();
            defer self.mutex.unlock();
            const status = self.tracker_statuses.getPtr(request.tracker_url).?;
            status.scrape.succeed(self.allocator, Clock.realClock().now(), "");
            status.scrape_counts = stats;
            self.scrape_result = stats;
        }

        fn scrapeFailed(self: *Self, request: TrackerRequest, message: []const u8) void {
            self.trackerOperation(request).fail(self.allocator, Clock.realClock().now(), message);
        }

        // ── Magnet metadata fetching (BEP 9) ────────────────────

        /// Look for peers, and ask them for the metadata. This has no end of
        /// its own: a magnet link that nobody can serve stays in this state,
        /// and the user may add trackers and peers at any time.
        fn advanceMagnet(self: *Self) void {
            const sel = self.shared_event_loop orelse return;
            const now = Clock.realClock().now();
            if (self.periodicAnnounceDue(now)) {
                // Also if there is nobody to ask, or this would run on every pass.
                self.recordAnnounceSchedule(now, 0);
                self.scheduleReannounce() catch |err| switch (err) {
                    error.NoTrackers => {},
                };
            }

            self.askForMetadata(sel, now) catch |err| switch (err) {
                error.TooManyMetadataFetches => {}, // wait for a turn
                else => log.warn("could not start magnet metadata fetch", .{ .info_hash = self.info_hash_hex, .reason = err }),
            };
        }

        /// Hands every peer whose turn it is to the fetch.
        fn askForMetadata(self: *Self, sel: *EventLoop, now: i64) !void {
            // They would all fail, and then wait longer than the VPN is down.
            if (sel.source.trouble != null) return;
            var addrs: std.ArrayList(net.Address) = .empty;
            defer addrs.deinit(self.allocator);
            for (self.magnet_peers.items) |peer| {
                if (!peer.asked and now >= peer.retry_time) try addrs.append(self.allocator, peer.address);
            }
            if (addrs.items.len == 0) return;
            // First, because the calls below may already report the end.
            self.markAsked(now, true);
            // If this fails, their turn comes again after the fetch.
            if (sel.metadataFetchOf(self)) |fetch| return fetch.addPeers(addrs.items);
            errdefer self.markAsked(now, false);
            try sel.startMetadataFetch(self.info_hash, self.info_hash_v2, self.peer_id, self.port, self.is_private, addrs.items, onMetadataFetchComplete, self);
        }

        fn markAsked(self: *Self, now: i64, asked: bool) void {
            for (self.magnet_peers.items) |*peer| {
                if (now >= peer.retry_time) peer.asked = asked;
            }
        }

        /// Remember peers that may have the metadata. Returns how many are new.
        pub fn addMagnetPeers(self: *Self, addrs: []const net.Address) usize {
            const before = self.magnet_peers.items.len;
            next: for (addrs) |addr| {
                if (addr.getPort() == 0) continue;
                if (self.shared_event_loop) |sel| {
                    if (sel.ban_list) |bans| if (bans.isBanned(addr)) continue;
                }
                for (self.magnet_peers.items) |*known| {
                    if (known.address.eql(addr)) continue :next;
                }
                if (self.magnet_peers.items.len == max_magnet_peers) break;
                self.magnet_peers.append(self.allocator, .{ .address = addr }) catch break;
            }
            return self.magnet_peers.items.len - before;
        }

        /// Runs on the event loop thread, when a peer has sent the metadata or
        /// all of them have failed.
        fn onMetadataFetchComplete(fetch: *AsyncMetadataFetch) void {
            const self: *Self = @ptrCast(@alignCast(fetch.caller_ctx.?));
            self.mutex.lock();
            defer self.mutex.unlock();
            defer self.shared_event_loop.?.endMetadataFetch(fetch);
            for (fetch.utp_peers.items) |address| {
                for (self.magnet_peers.items) |*peer| if (peer.address.eql(address)) {
                    peer.answers_over_utp = true;
                };
            }

            const info_bytes = fetch.result_bytes orelse {
                const now = Clock.realClock().now();
                var asked: usize = 0;
                for (self.magnet_peers.items) |*peer| {
                    if (!peer.asked) continue;
                    asked += 1;
                    peer.asked = false;
                    peer.retry_time = now + @min(metadata_retry_s << @min(peer.failures, 10), max_metadata_retry_s);
                    peer.failures +|= 1;
                }
                log.debug("peers did not supply magnet metadata", .{ .info_hash = self.info_hash_hex, .peers = asked });
                return;
            };
            self.useMetadata(info_bytes) catch |err| {
                // The hash is right, so every other peer has the same bytes.
                self.setErrorLocked("the metadata of this magnet link cannot be used: {s}", .{@errorName(err)});
                self.cancelTrackerRequests();
                self.stopDhtSearch();
            };
        }

        /// From here on this is an ordinary torrent. Caller must hold the mutex.
        fn useMetadata(self: *Self, info_bytes: []const u8) !void {
            const torrent_bytes, const loaded, const name = blk: {
                const bytes = try self.buildTorrentBytes(info_bytes);
                errdefer self.allocator.free(bytes);
                const parsed = try session_mod.Session.load(self.allocator, bytes, self.save_path);
                errdefer parsed.deinit(self.allocator);
                // A link may have a hash that nobody else uses for such a torrent.
                if (!std.mem.eql(u8, &parsed.metainfo.info_hash, &self.info_hash) and parsed.metainfo.version != .hybrid) {
                    return error.InfoHashMismatch;
                }
                break :blk .{ bytes, parsed, if (self.keep_name) null else try self.allocator.dupe(u8, parsed.metainfo.name) };
            };
            if (loaded.metainfo.private) {
                // Tracker membership and discovered peers from a magnet were
                // acquired before we knew which private tracker to use.
                self.leaveTrackers();
                self.cancelTrackerRequests();
                self.clearTrackerStatuses();
            }
            self.invalidateEffectiveTrackers();
            self.torrent_bytes = torrent_bytes;
            self.session = loaded;
            const meta = &self.session.?.metainfo;
            if (name) |new_name| {
                self.allocator.free(self.name);
                self.name = new_name;
            }
            self.total_size = loaded.totalSize();
            self.piece_count = loaded.pieceCount();
            self.is_private = meta.private;
            // The DHT has to search for the other hash of a hybrid torrent
            // too, and for nothing if the torrent is private.
            self.stopDhtSearch();
            self.info_hash_v2 = meta.info_hash_v2;
            if (!std.mem.eql(u8, &meta.info_hash, &self.info_hash)) self.info_hash_v1 = meta.info_hash;
            // There is nothing about this torrent in the resume DB but the link.
            self.resume_loaded = true;
            // From the next start on it needs no peer for this. If the daemon dies
            // before this is saved, it asks for the metadata again. Later changes,
            // such as finished pieces, are saved after this one.
            self.savePatch(.{ .metainfo = torrent_bytes, .name = self.name });
            log.info("received magnet metadata", .{ .info_hash = self.info_hash_hex, .name = self.name, .bytes = self.total_size });

            if (self.stop_condition == .metadata_received) {
                self.magnet_peers.clearAndFree(self.allocator);
                self.finishStopConditionLocked();
                return;
            }

            // Whoever had the metadata has the data too.
            var peers: std.ArrayList(PendingPeer) = .empty;
            defer peers.deinit(self.allocator);
            if (!self.is_private) for (self.magnet_peers.items) |peer| {
                try peers.append(self.allocator, .{ .address = peer.address, .answers_over_utp = peer.answers_over_utp });
            };
            self.magnet_peers.clearAndFree(self.allocator);
            try self.addPendingPeers(peers.items);
            self.startLoading();
        }

        /// Build a minimal .torrent file wrapping the raw info dictionary.
        fn buildTorrentBytes(self: *Self, info_bytes: []const u8) ![]const u8 {
            // Build: d8:announce<url>4:info<raw info dict>e
            var buf = std.ArrayList(u8).empty;
            errdefer buf.deinit(self.allocator);

            try buf.append(self.allocator, 'd');

            // Add announce URL from magnet trackers
            if (self.magnet_trackers) |trackers| {
                if (trackers.len > 0) {
                    try buf.print(self.allocator, "8:announce{}:", .{trackers[0].len});
                    try buf.appendSlice(self.allocator, trackers[0]);

                    // Add announce-list if multiple trackers
                    if (trackers.len > 1) {
                        try buf.appendSlice(self.allocator, "13:announce-listl");
                        for (trackers) |tr| {
                            try buf.append(self.allocator, 'l');
                            try buf.print(self.allocator, "{}:", .{tr.len});
                            try buf.appendSlice(self.allocator, tr);
                            try buf.append(self.allocator, 'e');
                        }
                        try buf.append(self.allocator, 'e');
                    }
                }
            }

            // Add raw info dict
            try buf.appendSlice(self.allocator, "4:info");
            try buf.appendSlice(self.allocator, info_bytes);

            try buf.append(self.allocator, 'e');

            return buf.toOwnedSlice(self.allocator);
        }

        /// Tracker URLs in use, without duplicates: from the metainfo or the
        /// magnet link, with the user's changes. Borrowed; valid until the next
        /// call or change.
        pub fn effectiveTrackers(self: *Self) []const []const u8 {
            _ = self.effectiveTrackerSourceHash();
            return self.effective_trackers.items(.url);
        }

        /// Hashes the effective URL list once per source change. A partial
        /// list after an allocation failure must be retried on the next call.
        pub fn effectiveTrackerSourceHash(self: *Self) ?u64 {
            if (self.effective_tracker_source_hash) |hash| return hash;
            self.buildEffectiveTrackers() catch return null;
            const urls = self.effective_trackers.items(.url);
            var hasher = std.hash.Wyhash.init(0);
            hasher.update(std.mem.asBytes(&urls.len));
            for (urls) |url| {
                hasher.update(std.mem.asBytes(&url.len));
                hasher.update(url);
            }
            const hash = hasher.final();
            self.effective_tracker_source_hash = hash;
            return hash;
        }

        fn invalidateEffectiveTrackers(self: *Self) void {
            self.effective_tracker_source_hash = null;
        }

        fn buildEffectiveTrackers(self: *Self) error{OutOfMemory}!void {
            self.effective_trackers.shrinkRetainingCapacity(0);
            if (self.session) |*session| {
                const meta = &session.metainfo;
                const legacy = self.legacyTracker(meta);
                if (legacy) |url| try self.addMetainfoTracker(url, 0);
                const first_tier: u32 = if (legacy != null) 1 else 0;
                for (meta.announce_list, first_tier..) |tier, i| {
                    for (tier) |url| try self.addMetainfoTracker(url, @intCast(i));
                }
            } else {
                for (self.magnet_trackers orelse &.{}, 0..) |url, i| try self.addMetainfoTracker(url, @intCast(i));
            }
            for (self.tracker_overrides.added.items) |entry| try self.addEffectiveTracker(entry.url, entry.tier);
        }

        fn legacyTracker(self: *const Self, meta: *const @import("../torrent/metainfo.zig").Metainfo) ?[]const u8 {
            const url = meta.announce orelse return null;
            if (self.is_private and meta.announce_list.len != 0) return null;
            // Keep the tier in the announce-list when the single-tracker
            // compatibility field repeats one of its URLs.
            for (meta.announce_list) |tier| {
                for (tier) |known| {
                    if (std.mem.eql(u8, known, url)) return null;
                }
            }
            return url;
        }

        /// The tier of an entry in the last result of `effectiveTrackers`.
        pub fn effectiveTrackerTier(self: *const Self, index: usize) u32 {
            return self.effective_trackers.items(.tier)[index];
        }

        fn addMetainfoTracker(self: *Self, url: []const u8, tier: u32) error{OutOfMemory}!void {
            if (self.tracker_overrides.isRemoved(url)) return;
            try self.addEffectiveTracker(self.tracker_overrides.getEdit(url) orelse url, tier);
        }

        fn addEffectiveTracker(self: *Self, url: []const u8, tier: u32) error{OutOfMemory}!void {
            for (self.effective_trackers.items(.url)) |existing| {
                if (std.mem.eql(u8, existing, url)) return;
            }
            try self.effective_trackers.append(self.allocator, .{ .url = url, .tier = tier });
        }

        pub fn hasTracker(self: *Self, url: []const u8) bool {
            for (self.effectiveTrackers()) |existing| {
                if (std.mem.eql(u8, existing, url)) return true;
            }
            return false;
        }

        // ── Tracker override operations ─────────────────────────

        /// Takes ownership of the overrides read from the resume DB.
        pub fn restoreTrackerOverrides(self: *Self, overrides: TrackerOverrides) void {
            self.invalidateEffectiveTrackers();
            self.tracker_overrides.deinit(self.allocator);
            self.tracker_overrides = overrides;
        }

        /// Add one or more tracker URLs (each goes into a new tier).
        pub fn addTrackerUrls(self: *Self, urls: []const []const u8) !void {
            defer self.saveTrackers();
            // Determine next tier number
            var next_tier: u32 = 0;
            if (self.session) |*s| {
                if (self.legacyTracker(&s.metainfo) != null) next_tier += 1;
                next_tier += @intCast(s.metainfo.announce_list.len);
            } else if (self.magnet_trackers) |urls_from_magnet| {
                next_tier = @intCast(urls_from_magnet.len);
            }
            if (self.tracker_overrides.added.items.len > 0) {
                next_tier = @max(next_tier, self.tracker_overrides.maxAddedTier() + 1);
            }

            for (urls) |url| {
                if (url.len == 0) continue;
                // Skip duplicates
                var duplicate = false;
                for (self.tracker_overrides.added.items) |entry| {
                    if (std.mem.eql(u8, entry.url, url)) {
                        duplicate = true;
                        break;
                    }
                }
                if (duplicate) continue;

                const owned_url = try self.allocator.dupe(u8, url);
                errdefer self.allocator.free(owned_url);
                try self.tracker_overrides.added.append(self.allocator, .{
                    .url = owned_url,
                    .tier = next_tier,
                });
                self.invalidateEffectiveTrackers();
                next_tier += 1;
            }
        }

        /// Remove tracker URLs from the effective tracker list.
        /// If the URL is user-added, removes it from the added list.
        /// If the URL is from metainfo, adds a 'remove' override.
        /// `urls` must not be strings of this session.
        pub fn removeTrackerUrls(self: *Self, urls: []const []const u8) !void {
            defer self.saveTrackers();
            remove_url: for (urls) |url| {
                if (url.len == 0) continue;

                for (self.tracker_overrides.added.items, 0..) |entry, i| {
                    if (!std.mem.eql(u8, entry.url, url)) continue;
                    self.invalidateEffectiveTrackers();
                    self.allocator.free(entry.url);
                    _ = self.tracker_overrides.added.orderedRemove(i);
                    self.leaveTracker(url);
                    continue :remove_url;
                }

                // If it replaced a metainfo tracker, that one must not come back.
                for (self.tracker_overrides.edits.items, 0..) |edit, i| {
                    if (!std.mem.eql(u8, edit.new_url, url)) continue;
                    if (self.tracker_overrides.isRemoved(edit.orig_url)) {
                        self.allocator.free(edit.orig_url);
                    } else {
                        try self.tracker_overrides.removed.append(self.allocator, edit.orig_url);
                    }
                    self.invalidateEffectiveTrackers();
                    self.allocator.free(edit.new_url);
                    _ = self.tracker_overrides.edits.orderedRemove(i);
                    self.leaveTracker(url);
                    continue :remove_url;
                }

                if (!self.tracker_overrides.isRemoved(url)) {
                    const owned_url = try self.allocator.dupe(u8, url);
                    errdefer self.allocator.free(owned_url);
                    try self.tracker_overrides.removed.append(self.allocator, owned_url);
                    self.invalidateEffectiveTrackers();
                }
                self.leaveTracker(url);
            }
        }

        /// Replace one tracker URL with another.
        /// Works for metainfo URLs, user-added URLs, and previously-edited URLs.
        /// `orig_url` must not be a string of this session.
        pub fn editTrackerUrl(self: *Self, orig_url: []const u8, new_url: []const u8) !void {
            if (orig_url.len == 0 or new_url.len == 0) return error.InvalidUrl;
            if (std.mem.eql(u8, orig_url, new_url)) return; // no-op
            defer self.saveTrackers();

            // Check if orig_url is a user-added tracker
            for (self.tracker_overrides.added.items) |*entry| {
                if (std.mem.eql(u8, entry.url, orig_url)) {
                    // Replace in-place
                    const owned_new = try self.allocator.dupe(u8, new_url);
                    self.invalidateEffectiveTrackers();
                    self.allocator.free(entry.url);
                    entry.url = owned_new;
                    self.leaveTracker(orig_url);
                    return;
                }
            }

            // Check if orig_url is already an edited URL (new_url of an existing edit)
            for (self.tracker_overrides.edits.items) |*edit| {
                if (std.mem.eql(u8, edit.new_url, orig_url)) {
                    // Update the replacement
                    const owned_new = try self.allocator.dupe(u8, new_url);
                    self.invalidateEffectiveTrackers();
                    self.allocator.free(edit.new_url);
                    edit.new_url = owned_new;
                    self.leaveTracker(orig_url);
                    return;
                }
            }

            // It's a metainfo URL -- create a new edit override
            const owned_orig = try self.allocator.dupe(u8, orig_url);
            errdefer self.allocator.free(owned_orig);
            const owned_new = try self.allocator.dupe(u8, new_url);
            errdefer self.allocator.free(owned_new);
            try self.tracker_overrides.edits.append(self.allocator, .{
                .orig_url = owned_orig,
                .new_url = owned_new,
            });
            self.invalidateEffectiveTrackers();
            self.leaveTracker(orig_url);
        }

        // ── Saving ────────────────────────────────────────────

        /// All that must come back after a restart. `arena` owns the lists; the
        /// strings are borrowed.
        pub fn toStored(self: *Self, arena: std.mem.Allocator, run_state: torrent_store.RunState) !torrent_store.Torrent {
            return .{
                .info_hash = self.info_hash,
                .source = if (self.torrent_bytes.len > 0) .{ .metainfo = self.torrent_bytes } else .{ .magnet = self.magnet_uri },
                .name = self.name,
                .save_path = self.save_path,
                .download_path = self.download_path,
                .final_path = self.final_path,
                .auto_tmm = self.auto_tmm,
                .move_purpose = self.move_purpose,
                .added_on = self.added_on,
                .completed_on = self.completion_on,
                .run_state = run_state,
                .needs_recheck = self.startup_recheck_requested,
                .unchecked_pieces = if (self.unchecked) |unchecked| unchecked.pieces.bits else "",
                .files_created = self.files_created,
                .sequential_download = self.sequential_download,
                .first_last_piece_prio = self.first_last_piece_prio,
                .super_seeding = self.super_seeding,
                .file_priorities = self.file_priorities orelse "",
                .seeding_time = self.seedingSeconds(),
                .active_time = self.activeSeconds(),
                .inactive_seeding_time = self.inactiveSeedingSeconds(),
                .last_activity = self.last_activity,
                .dht_searched_on = self.dht_searched_on,
                .category = self.category orelse "",
                .tags = self.tags.items,
                .dl_limit = self.dl_limit,
                .ul_limit = self.ul_limit,
                .ratio_limit = self.ratio_limit,
                .seeding_time_limit = self.seeding_time_limit,
                .inactive_seeding_time_limit = self.inactive_seeding_time_limit,
                .share_limit_action = self.share_limit_action,
                .trackers = try self.tracker_overrides.toList(arena),
            };
        }

        /// Returns false if the change is lost. That is logged.
        fn save(self: *Self, change: torrent_store.Change) bool {
            const writer = self.store_writer orelse return true;
            if (!self.stored) return true;
            _ = writer.submit(change) catch |err| {
                log.err("torrent change was not saved", .{ .info_hash = self.info_hash_hex, .reason = err });
                return false;
            };
            return true;
        }

        fn savePatchOk(self: *Self, patch: torrent_store.Patch) bool {
            inline for (@typeInfo(torrent_store.Patch).@"struct".field_names) |name| {
                if (@field(patch, name) != null) self.changed_settings.insert(@field(SettingName, name));
            }
            return self.save(.{ .update = .{ .info_hash = self.info_hash, .patch = patch } });
        }

        pub fn savePatch(self: *Self, patch: torrent_store.Patch) void {
            _ = self.savePatchOk(patch);
        }

        /// The files stay where they are, also after a restart.
        pub fn forgetMove(self: *Self) void {
            if (self.move_target.len == 0) return;
            self.clearMove();
            self.savePatch(.{ .move_target = "", .move_purpose = .move_to_final });
        }

        /// A successful move already clears both fields in its path patch.
        /// A second ticket could clear recovery state if the first is rejected.
        pub fn clearMove(self: *Self) void {
            self.move_split = false;
            self.allocator.free(self.move_target);
            self.move_target = "";
            self.move_purpose = .move_to_final;
        }

        fn saveTrackers(self: *Self) void {
            const list = self.tracker_overrides.toList(self.allocator) catch return;
            defer self.allocator.free(list);
            self.savePatch(.{ .trackers = list });
        }

        fn beginSeeding(self: *Self) void {
            self.state = .seeding;
            self.beginActive();
            if (self.seeding_since_ms == null and !self.pause_requested) self.seeding_since_ms = self.seedingClock().monotonicMs();
            if (self.inactive_since_ms == null and !self.pause_requested) {
                self.inactive_since_ms = self.seedingClock().monotonicMs();
                self.inactive_upload_seen = self.baseline_uploaded +| self.speedStats().ul_total;
            }
            if (self.completion_on != 0) return;
            self.completion_on = self.seedingClock().now();
            self.savePatch(.{ .completed_on = self.completion_on });
        }

        /// A check found exactly these pieces. Those in `unsynced` may have been
        /// read from the page cache and are saved once an fsync covers them.
        fn saveCheckedPieces(self: *Self, found: *const Bitfield, unsynced: []const u32) void {
            self.doubt_saved = false;
            self.doubt_dirty = true;
            self.forgetUnchecked();
            self.unsaved_pieces.clearRetainingCapacity();
            var pieces: std.ArrayList(u32) = .empty;
            defer pieces.deinit(self.allocator);
            for (0..found.piece_count) |i| {
                const piece: u32 = @intCast(i);
                if (!found.has(piece) or std.mem.findScalar(u32, unsynced, piece) != null) continue;
                pieces.append(self.allocator, piece) catch return;
            }
            _ = self.save(.{ .pieces_checked = .{ .info_hash = self.info_hash, .pieces = pieces.items } });
        }

        /// Save what a restart must not trust: a check that is due, and pieces
        /// that were written but that no fsync has covered. The next start reads
        /// those pieces back, which is cheaper than downloading them again.
        pub fn saveDoubt(self: *Self) void {
            // `save()` treats an unstored torrent as written. Nothing is in
            // the resume DB yet, so doubt stays dirty for the first real save.
            if (self.store_writer == null or !self.stored) return;

            const tid = self.torrent_id_in_shared;
            const tc = if (tid) |id|
                if (self.shared_event_loop) |sel| sel.getTorrentContext(id) else null
            else
                null;
            const pending: []const u32 = if (tc) |context| context.pending_resume_durability.items else &.{};
            const context_epoch: u64 = if (tc) |context| context.context_epoch else 0;
            const pending_gen: u64 = if (tc) |context| context.pending_resume_gen else 0;

            const doubt = pending.len > 0 or self.unverified_pieces != null or self.startup_recheck_requested;
            if (!doubt and !self.doubt_saved) {
                self.doubt_dirty = false;
                self.saved_doubt_tid = tid;
                self.saved_doubt_context_epoch = context_epoch;
                self.saved_doubt_pending_gen = pending_gen;
                self.saved_doubt_needs_recheck = false;
                return;
            }
            if (doubt and self.doubt_saved and !self.doubt_dirty and
                self.saved_doubt_tid == tid and
                self.saved_doubt_context_epoch == context_epoch and
                self.saved_doubt_pending_gen == pending_gen and
                self.saved_doubt_needs_recheck == self.startup_recheck_requested)
            {
                return;
            }
            if (!doubt) {
                if (!self.savePatchOk(.{ .unverified_pieces = "" })) {
                    self.doubt_dirty = true;
                    return;
                }
                self.doubt_saved = false;
                self.doubt_dirty = false;
                self.saved_doubt_tid = tid;
                self.saved_doubt_context_epoch = context_epoch;
                self.saved_doubt_pending_gen = pending_gen;
                self.saved_doubt_needs_recheck = false;
                return;
            }

            const byte_len = Bitfield.byteCount(self.piece_count);
            var stack_bits: [4096]u8 = undefined;
            var heap_bits: ?Bitfield = null;
            defer if (heap_bits) |*pieces| pieces.deinit(self.allocator);
            const bits: []u8 = if (byte_len <= stack_bits.len)
                stack_bits[0..byte_len]
            else blk: {
                heap_bits = Bitfield.init(self.allocator, self.piece_count) catch {
                    _ = self.savePatchOk(.{ .needs_recheck = true });
                    self.doubt_dirty = true;
                    return;
                };
                break :blk heap_bits.?.bits;
            };
            @memset(bits, 0);
            if (self.unverified_pieces) |old| @memcpy(bits, old.bits);
            for (pending) |piece| {
                if (piece >= self.piece_count) continue;
                const byte_index: usize = @intCast(piece / 8);
                const bit_index: u3 = @intCast(7 - (piece % 8));
                bits[byte_index] |= @as(u8, 1) << bit_index;
            }

            // A live check that runs was saved when it began.
            const needs_recheck = self.startup_recheck_requested;
            if (!self.savePatchOk(.{
                .needs_recheck = if (needs_recheck) true else null,
                .unverified_pieces = bits,
            })) {
                self.doubt_dirty = true;
                return;
            }
            self.doubt_saved = true;
            self.doubt_dirty = false;
            self.saved_doubt_tid = tid;
            self.saved_doubt_context_epoch = context_epoch;
            self.saved_doubt_pending_gen = pending_gen;
            self.saved_doubt_needs_recheck = needs_recheck;
        }

        /// A recheck may have found a piece broken since it was written.
        fn dropBrokenPieces(self: *Self, pieces: *std.ArrayList(u32)) void {
            const pt = &(self.piece_tracker orelse return);
            var i: usize = 0;
            while (i < pieces.items.len) {
                if (pt.isPieceComplete(pieces.items[i])) i += 1 else _ = pieces.swapRemove(i);
            }
        }

        /// Save the pieces that an fsync has covered since the last call. A
        /// torrent that is not attached to the event loop has none, and
        /// detaching saves what is left.
        pub fn persistNewCompletions(self: *Self) void {
            self.saveHashes(.if_all_known);
            self.saveUnchecked();
            const sel = self.shared_event_loop orelse return;
            const tid = self.torrent_id_in_shared orelse return;
            sel.drainDurableResumePieces(tid, self.allocator, &self.unsaved_pieces) catch return;
            self.dropBrokenPieces(&self.unsaved_pieces);
            if (self.unsaved_pieces.items.len > 0) {
                if (self.save(.{ .pieces_added = .{ .info_hash = self.info_hash, .pieces = self.unsaved_pieces.items } })) {
                    self.unsaved_pieces.clearRetainingCapacity();
                }
            }
            self.saveDoubt();
        }

        /// A crash before this only makes some checks happen again.
        fn saveUnchecked(self: *Self) void {
            const unchecked = if (self.unchecked) |*unchecked| unchecked else return;
            if (!unchecked.changed) return;
            unchecked.changed = false;
            if (unchecked.pieces.count > 0) return self.savePatch(.{ .unchecked_pieces = unchecked.pieces.bits });
            self.forgetUnchecked();
            self.savePatch(.{ .unchecked_pieces = "" });
        }

        /// Save the lifetime transfer totals if they changed.
        pub fn flushResume(self: *Self) void {
            const speed_stats = if (self.shared_event_loop) |sel|
                if (self.torrent_id_in_shared) |tid| sel.getSpeedStats(tid) else @import("../io/event_loop.zig").SpeedStats{}
            else
                @import("../io/event_loop.zig").SpeedStats{};
            const totals: torrent_store.TransferStats = .{
                .total_uploaded = self.baseline_uploaded + speed_stats.ul_total,
                .total_downloaded = self.baseline_downloaded + speed_stats.dl_total,
                .total_wasted = self.baseline_wasted + speed_stats.wasted_total,
            };
            if (std.meta.eql(totals, self.saved_totals)) return;
            if (!self.save(.{ .transfer_stats = .{ .info_hash = self.info_hash, .totals = totals } })) return;
            self.saved_totals = totals;
            if (self.last_activity > 0) self.savePatch(.{ .last_activity = self.last_activity });
        }

        /// Puts the hashes of v2 pieces that peers gave into the .torrent file. The
        /// next start needs them to check the pieces in doubt, and asks no peer.
        fn saveHashes(self: *Self, when: enum { if_all_known, what_is_known }) void {
            const sel = self.shared_event_loop orelse return;
            const tc = sel.getTorrentContext(self.torrent_id_in_shared orelse return) orelse return;
            const missing = tc.missing_hashes orelse return;
            if (!missing.hasUnsaved()) return;
            if (when == .if_all_known and missing.known.count < self.piece_count) return;
            const bytes = missing.addToTorrent(self.allocator, self.torrent_bytes) catch |err| {
                log.warn("piece hashes were not saved", .{ .info_hash = self.info_hash_hex, .reason = err });
                return;
            };
            self.allocator.free(self.torrent_bytes);
            self.torrent_bytes = bytes;
            self.savePatch(.{ .metainfo = bytes });
        }

        /// The pieces that finished shortly before a pause are on the disk now.
        fn noteSynced(owner: *anyopaque, pieces: []const u32) void {
            const self: *Self = @ptrCast(@alignCast(owner));
            self.mutex.lock();
            defer self.mutex.unlock();
            // If this cannot be saved, the pieces stay in doubt.
            var finished: std.ArrayList(u32) = .empty;
            defer finished.deinit(self.allocator);
            finished.appendSlice(self.allocator, pieces) catch return;
            self.dropBrokenPieces(&finished);
            if (!self.save(.{ .pieces_added = .{ .info_hash = self.info_hash, .pieces = finished.items } })) return;
            const doubt = if (self.unverified_pieces) |*doubt| doubt else return;
            for (pieces) |piece| doubt.clear(piece);
            self.doubt_dirty = true;
            if (doubt.count == 0) {
                doubt.deinit(self.allocator);
                self.unverified_pieces = null;
                self.bypass_page_cache = self.startup_recheck_requested;
            }
            self.saveDoubt();
        }

        /// A download without peers has its turn on the DHT sooner.
        pub fn tellDhtOfPeers(self: *Self) void {
            if (!self.dht_registered) return;
            const sel = self.shared_event_loop orelse return;
            const engine = sel.dht_engine orelse return;
            const wants_peers = switch (self.state) {
                .metadata_fetching => true,
                .downloading => if (self.torrent_id_in_shared) |id| sel.establishedPeerCountForTorrent(id) == 0 else true,
                else => false,
            };
            if (wants_peers == self.dht_wants_peers) return;
            self.dht_wants_peers = wants_peers;
            engine.setWantsPeers(self.info_hash, self.otherSwarmHash(), wants_peers);
        }

        /// Append the last DHT search if it is not in the list or in the resume
        /// DB yet.
        pub fn noteDhtSearch(self: *Self, allocator: std.mem.Allocator, searches: *std.ArrayList(torrent_store.Change.Search)) void {
            if (!self.dht_registered) return;
            const sel = self.shared_event_loop orelse return;
            const engine = sel.dht_engine orelse return;
            const time = engine.searchedOn(self.info_hash, self.otherSwarmHash()) orelse return;
            if (time == self.dht_searched_on) return;
            searches.append(allocator, .{ .info_hash = self.info_hash, .time = time }) catch return;
            self.dht_searched_on = time;
        }

        fn stopDhtSearch(self: *Self) void {
            self.continues_last_run = false;
            // Also if not `dht_registered`: a requery or an announce registers too.
            self.dht_registered = false;
            const sel = self.shared_event_loop orelse return;
            const engine = sel.dht_engine orelse return;
            engine.cancelPeers(self.info_hash, self.otherSwarmHash());
        }

        /// Pieces that finished since the last sync are saved as unverified.
        /// `sync_pieces` syncs them after that, and then calls `noteSynced`.
        const DetachMode = enum { sync_pieces, drop_pieces };

        /// Leave the event loop. Nothing on it calls this session afterwards,
        /// except as `DetachMode` says and until `stopInternal`.
        fn detachFromSharedEventLoop(self: *Self, mode: DetachMode) void {
            self.mutex.lock();
            defer self.mutex.unlock();
            self.cancelTrackerRequests();
            const sel = self.shared_event_loop orelse return;
            if (sel.metadataFetchOf(self)) |fetch| sel.endMetadataFetch(fetch);
            self.stopDhtSearch();
            // They read from fds and a session that the caller may free.
            _ = sel.cancelRechecksOf(self);
            if (self.torrent_id_in_shared) |tid| {
                if (self.store) |*stored| stored.owner_torrent_id = tid;
                self.persistNewCompletions();
                self.flushResume();
                self.saveHashes(.what_is_known);
                if (sel.getTorrentContext(tid)) |tc| self.noteUnverified(tc.pending_resume_durability.items);
                const totals = sel.getSpeedStats(tid);
                self.baseline_uploaded += totals.ul_total;
                self.baseline_downloaded += totals.dl_total;
                self.baseline_wasted += totals.wasted_total;
                self.session_flushed_uploaded +%= totals.ul_total;
                self.session_flushed_downloaded +%= totals.dl_total;
                if (mode == .sync_pieces) sel.startLastSync(tid, self, noteSynced) catch |err| {
                    log.warn("last torrent sync failed", .{ .info_hash = self.info_hash_hex, .reason = err });
                };
                sel.removeTorrent(tid);
                self.torrent_id_in_shared = null;
                self.last_detached_torrent_id = tid;
                self.saveDoubt();
            }
            self.pending_seed_setup = false;
        }
    };
}

pub const TorrentSession = TorrentSessionOf(backend.RealIO);

fn initTestEventLoop(allocator: std.mem.Allocator) !DefaultEventLoop {
    return DefaultEventLoop.initBare(allocator, 0);
}

fn deinitTestEventLoop(_: std.mem.Allocator, el: *DefaultEventLoop) void {
    el.deinit();
}

test "announce request reports bytes left while downloading" {
    const allocator = std.testing.allocator;

    const pieces = @as([60]u8, @splat('x'));
    var torrent_buf = std.ArrayList(u8).empty;
    defer torrent_buf.deinit(allocator);
    try torrent_buf.appendSlice(allocator, "d8:announce19:http://tracker.test4:infod6:lengthi10e4:name8:test.bin12:piece lengthi4e6:pieces60:");
    try torrent_buf.appendSlice(allocator, &pieces);
    try torrent_buf.appendSlice(allocator, "ee");

    var loaded = try session_mod.Session.load(allocator, torrent_buf.items, "/tmp");
    defer loaded.deinit(allocator);

    var complete = try Bitfield.init(allocator, loaded.pieceCount());
    defer complete.deinit(allocator);

    var pt = try PieceTracker.init(
        allocator,
        loaded.pieceCount(),
        @intCast(loaded.layout.piece_length),
        loaded.totalSize(),
        &complete,
        0,
    );
    defer pt.deinit(allocator);

    _ = pt.completePiece(0, @intCast(try loaded.layout.pieceSize(0)));

    var ts = TorrentSession{
        .allocator = allocator,
        .state = .downloading,
        .torrent_bytes = "",
        .save_path = "",
        .info_hash = loaded.metainfo.info_hash,
        .info_hash_hex = @as([40]u8, @splat('0')),
        .name = "test.bin",
        .total_size = loaded.totalSize(),
        .piece_count = loaded.pieceCount(),
        .added_on = 0,
        .peer_id = "-VR0100-ann-left-012".*,
        .tracker_key = "abcd1234".*,
        .session = loaded,
        .piece_tracker = pt,
        .baseline_uploaded = 55,
        .baseline_downloaded = 4,
    };

    const req = ts.makeAnnounceRequest(.started).?;
    try std.testing.expectEqual(tracker.announce.Request.Event.started, req.event.?);
    try std.testing.expectEqual(@as(u64, 6), req.left);
    try std.testing.expectEqual(@as(u64, 4), req.downloaded);
    try std.testing.expectEqual(@as(u64, 55), req.uploaded);
}

test "periodic announce interval uses defaults and clamps tracker intervals" {
    var session = TorrentSession{
        .allocator = std.testing.allocator,
        .state = .downloading,
        .torrent_bytes = "",
        .save_path = "",
        .info_hash = @as([20]u8, @splat(0)),
        .info_hash_hex = @as([40]u8, @splat('0')),
        .name = "",
        .total_size = 0,
        .piece_count = 0,
        .added_on = 0,
        .peer_id = @as([20]u8, @splat(0)),
        .tracker_key = @as([8]u8, @splat(0)),
    };

    try std.testing.expectEqual(@as(u32, 1800), session.effectiveAnnounceInterval(0));
    try std.testing.expectEqual(@as(u32, 300), session.effectiveAnnounceInterval(1));
    try std.testing.expectEqual(@as(u32, 900), session.effectiveAnnounceInterval(900));

    session.default_announce_interval = 1200;
    session.min_announce_interval = 600;

    try std.testing.expectEqual(@as(u32, 1200), session.effectiveAnnounceInterval(0));
    try std.testing.expectEqual(@as(u32, 600), session.effectiveAnnounceInterval(120));
    try std.testing.expectEqual(@as(u32, 900), session.effectiveAnnounceInterval(900));
}

test "periodic announce due time follows effective interval" {
    var session = TorrentSession{
        .allocator = std.testing.allocator,
        .state = .downloading,
        .torrent_bytes = "",
        .save_path = "",
        .info_hash = @as([20]u8, @splat(0)),
        .info_hash_hex = @as([40]u8, @splat('0')),
        .name = "",
        .total_size = 0,
        .piece_count = 0,
        .added_on = 0,
        .peer_id = @as([20]u8, @splat(0)),
        .tracker_key = @as([8]u8, @splat(0)),
    };

    session.recordAnnounceSchedule(1000, 120);

    try std.testing.expectEqual(@as(u32, 300), session.announce_interval.load(.acquire));
    try std.testing.expectEqual(@as(i64, 1300), session.next_announce_time.load(.acquire));
    try std.testing.expect(!session.periodicAnnounceDue(1299));
    try std.testing.expect(session.periodicAnnounceDue(1300));
}

test "announce interval config initializes per-session schedule state" {
    var session = TorrentSession{
        .allocator = std.testing.allocator,
        .state = .downloading,
        .torrent_bytes = "",
        .save_path = "",
        .info_hash = @as([20]u8, @splat(0)),
        .info_hash_hex = @as([40]u8, @splat('0')),
        .name = "",
        .total_size = 0,
        .piece_count = 0,
        .added_on = 0,
        .peer_id = @as([20]u8, @splat(0)),
        .tracker_key = @as([8]u8, @splat(0)),
    };

    session.next_announce_time.store(1234, .release);
    session.configureAnnounceIntervals(2400, 600);

    try std.testing.expectEqual(@as(u32, 2400), session.default_announce_interval);
    try std.testing.expectEqual(@as(u32, 600), session.min_announce_interval);
    try std.testing.expectEqual(@as(u32, 2400), session.announce_interval.load(.acquire));
    try std.testing.expectEqual(@as(i64, 0), session.next_announce_time.load(.acquire));
}

test "wanted-complete partial seed announces as peer with full bytes left" {
    var complete = try Bitfield.init(std.testing.allocator, 4);
    defer complete.deinit(std.testing.allocator);

    var piece_tracker = try PieceTracker.init(std.testing.allocator, 4, 4, 16, &complete, 0);
    defer piece_tracker.deinit(std.testing.allocator);

    var wanted = try Bitfield.init(std.testing.allocator, 4);
    try wanted.set(0);
    try wanted.set(1);
    piece_tracker.setWanted(wanted);

    _ = piece_tracker.completePiece(0, 4);
    _ = piece_tracker.completePiece(1, 4);

    var session = TorrentSession{
        .allocator = std.testing.allocator,
        .state = .downloading,
        .torrent_bytes = "",
        .save_path = "",
        .info_hash = @as([20]u8, @splat(0)),
        .info_hash_hex = @as([40]u8, @splat('0')),
        .name = "partial",
        .total_size = 16,
        .piece_count = 4,
        .added_on = 0,
        .peer_id = @as([20]u8, @splat(0)),
        .tracker_key = @as([8]u8, @splat(0)),
        .piece_tracker = piece_tracker,
    };

    try std.testing.expect(session.checkSeedTransition());
    try std.testing.expectEqual(State.seeding, session.state);
    try std.testing.expect(session.trackerEventForWantedCompletion() == null);
    try std.testing.expectEqual(@as(u64, 8), session.trackerBytesLeft());
}

test "full completion is the only completion tracker event" {
    var complete = try Bitfield.init(std.testing.allocator, 2);
    defer complete.deinit(std.testing.allocator);

    var piece_tracker = try PieceTracker.init(std.testing.allocator, 2, 4, 8, &complete, 0);
    defer piece_tracker.deinit(std.testing.allocator);
    _ = piece_tracker.completePiece(0, 4);
    _ = piece_tracker.completePiece(1, 4);

    var session = TorrentSession{
        .allocator = std.testing.allocator,
        .state = .downloading,
        .torrent_bytes = "",
        .save_path = "",
        .info_hash = @as([20]u8, @splat(0)),
        .info_hash_hex = @as([40]u8, @splat('0')),
        .name = "complete",
        .total_size = 8,
        .piece_count = 2,
        .added_on = 0,
        .peer_id = @as([20]u8, @splat(0)),
        .tracker_key = @as([8]u8, @splat(0)),
        .piece_tracker = piece_tracker,
    };

    try std.testing.expectEqual(tracker.announce.Request.Event.completed, session.trackerEventForWantedCompletion().?);
}

test "getStats uses wanted progress for partial seeds" {
    var complete = try Bitfield.init(std.testing.allocator, 4);
    defer complete.deinit(std.testing.allocator);

    var piece_tracker = try PieceTracker.init(std.testing.allocator, 4, 4, 16, &complete, 0);
    defer piece_tracker.deinit(std.testing.allocator);

    var wanted = try Bitfield.init(std.testing.allocator, 4);
    try wanted.set(0);
    try wanted.set(1);
    piece_tracker.setWanted(wanted);

    _ = piece_tracker.completePiece(0, 4);
    _ = piece_tracker.completePiece(1, 4);

    var session = TorrentSession{
        .allocator = std.testing.allocator,
        .state = .downloading,
        .torrent_bytes = "",
        .save_path = "",
        .info_hash = @as([20]u8, @splat(0)),
        .info_hash_hex = @as([40]u8, @splat('0')),
        .name = "partial",
        .total_size = 16,
        .piece_count = 4,
        .added_on = 0,
        .peer_id = @as([20]u8, @splat(0)),
        .tracker_key = @as([8]u8, @splat(0)),
        .piece_tracker = piece_tracker,
    };

    const stats = session.getStats();
    try std.testing.expectEqual(State.seeding, stats.state);
    try std.testing.expect(stats.partial_seed);
    try std.testing.expectApproxEqAbs(@as(f64, 1.0), stats.progress, 0.0001);
    try std.testing.expectEqual(@as(u64, 8), stats.wanted_size.?);
    try std.testing.expectEqual(@as(u64, 8), stats.bytes_downloaded);
    try std.testing.expectEqual(@as(u64, 16), stats.total_size);
}

test "transfer counters preserve transferred bytes and separate session totals" {
    const a = std.testing.allocator;
    const SimIO = @import("../io/sim_io.zig").SimIO;
    const SimLoop = event_loop_mod.EventLoopOf(SimIO);
    const SimSession = TorrentSessionOf(SimIO);
    var loop = try SimLoop.initBareWithIO(a, try SimIO.init(a, .{}), 0);
    defer loop.deinit();

    var complete = try Bitfield.init(a, 2);
    defer complete.deinit(a);
    try complete.set(1);
    var session = SimSession{
        .allocator = a,
        .torrent_bytes = "",
        .save_path = "",
        .info_hash = @splat(1),
        .info_hash_hex = @splat('1'),
        .name = "",
        .total_size = 8,
        .piece_count = 2,
        .added_on = 0,
        .peer_id = @splat(2),
        .tracker_key = @splat(0),
        .piece_tracker = try PieceTracker.init(a, 2, 4, 8, &complete, 4),
        .baseline_downloaded = 3,
        .baseline_uploaded = 7,
        .shared_event_loop = &loop,
    };
    defer session.piece_tracker.?.deinit(a);

    // The four verified bytes are in a piece outside the current selection.
    // They count as completed, never as data transferred over the network.
    var wanted = try Bitfield.init(a, 2);
    try wanted.set(0);
    session.piece_tracker.?.setWanted(wanted);
    try std.testing.expectEqualDeep(TransferCounters{
        .download_speed = 0,
        .upload_speed = 0,
        .total_downloaded = 3,
        .total_uploaded = 7,
        .session_downloaded = 0,
        .session_uploaded = 0,
    }, session.getTransferCounters());
    try std.testing.expectEqual(0, session.getStats().bytes_downloaded);
    try std.testing.expectEqual(3, session.getStats().total_downloaded);

    const id = try loop.addTorrentContext(.{
        .shared_fds = &.{},
        .info_hash = session.info_hash,
        .peer_id = session.peer_id,
    });
    session.state = .downloading;
    session.torrent_id_in_shared = id;
    // Web seeds and peers both feed this event-loop counter.
    loop.accountTorrentBytes(id, 11, 13);
    const context = loop.getTorrentContext(id).?;
    context.current_dl_speed = 2;
    context.current_ul_speed = 5;
    const active = session.getTransferCounters();
    try std.testing.expectEqualDeep(TransferCounters{
        .download_speed = 2,
        .upload_speed = 5,
        .total_downloaded = 14,
        .total_uploaded = 20,
        .session_downloaded = 11,
        .session_uploaded = 13,
    }, active);

    const stats = session.getStats();
    try std.testing.expectEqual(active.download_speed, stats.download_speed);
    try std.testing.expectEqual(active.upload_speed, stats.upload_speed);
    try std.testing.expectEqual(active.total_downloaded, stats.total_downloaded);
    try std.testing.expectEqual(active.total_uploaded, stats.total_uploaded);
    try std.testing.expectEqual(active.session_downloaded, stats.session_downloaded);
    try std.testing.expectEqual(active.session_uploaded, stats.session_uploaded);

    session.detachFromSharedEventLoop(.drop_pieces);
    session.state = .stopped;
    try std.testing.expectEqualDeep(TransferCounters{
        .download_speed = 0,
        .upload_speed = 0,
        .total_downloaded = 14,
        .total_uploaded = 20,
        .session_downloaded = 11,
        .session_uploaded = 13,
    }, session.getTransferCounters());
}

test "qBittorrent share ratio uses the verified fallback and reports unreachable" {
    try std.testing.expectEqual(@as(f64, 0), qbtRatio(0, 0, 0));
    try std.testing.expectEqual(@as(f64, -1), qbtRatio(10, 0, 0));
    try std.testing.expectApproxEqAbs(@as(f64, 0.5), qbtRatio(10, 20, 40), 1e-9);
    // Under 1% downloaded of the verified data, the verified size is the denominator.
    try std.testing.expectApproxEqAbs(@as(f64, 1.0), qbtRatio(10, 0, 10), 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 0.2), qbtRatio(10, 0, 50), 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 0.5), qbtRatio(10, 20, 2000), 1e-9);
}

test "imported data has a ratio from verified bytes but no downloaded bytes" {
    var complete = try Bitfield.init(std.testing.allocator, 1);
    defer complete.deinit(std.testing.allocator);
    try complete.set(0);
    var session = TorrentSession{
        .allocator = std.testing.allocator,
        .torrent_bytes = "",
        .save_path = "",
        .info_hash = @splat(0),
        .info_hash_hex = @splat('0'),
        .name = "imported",
        .total_size = 1024,
        .piece_count = 1,
        .added_on = 0,
        .peer_id = @splat(0),
        .tracker_key = @splat(0),
        .piece_tracker = try PieceTracker.init(std.testing.allocator, 1, 1024, 1024, &complete, 1024),
        .baseline_downloaded = 0,
        .baseline_uploaded = 512,
    };
    defer session.piece_tracker.?.deinit(std.testing.allocator);
    const stats = session.getStats();
    try std.testing.expectEqual(@as(u64, 1024), stats.bytes_downloaded);
    try std.testing.expectEqual(@as(u64, 0), stats.total_downloaded);
    try std.testing.expectApproxEqAbs(@as(f64, 0.5), stats.ratio, 1e-9);
}

test "active time counts running intervals and ignores stopped time" {
    const a = std.testing.allocator;
    const SimIO = @import("../io/sim_io.zig").SimIO;
    const SimLoop = event_loop_mod.EventLoopOf(SimIO);
    const SimSession = TorrentSessionOf(SimIO);
    var loop = try SimLoop.initBareWithIO(a, try SimIO.init(a, .{}), 0);
    defer loop.deinit();
    loop.clock = .simAtSecs(1000);
    var session = SimSession{
        .allocator = a,
        .torrent_bytes = "",
        .save_path = "",
        .info_hash = @splat(3),
        .info_hash_hex = @splat('3'),
        .name = "",
        .total_size = 0,
        .piece_count = 0,
        .added_on = 1000,
        .peer_id = @splat(2),
        .tracker_key = @splat(0),
        .shared_event_loop = &loop,
    };
    session.beginActive();
    loop.clock.advanceMs(5000);
    try std.testing.expectEqual(@as(i64, 5), session.activeSeconds());
    session.endActive();
    loop.clock.advanceSecs(3600);
    try std.testing.expectEqual(@as(i64, 5), session.activeSeconds());
    session.beginActive();
    loop.clock.advanceMs(4500);
    try std.testing.expectEqual(@as(i64, 9), session.activeSeconds());
    // A pending stop cancels an interval started by a stopped-torrent check.
    session.pause_requested = true;
    session.dropActiveInterval();
    loop.clock.advanceSecs(30);
    session.beginActive();
    try std.testing.expectEqual(@as(i64, 9), session.activeSeconds());
    session.pause_requested = false;
    session.beginActive();
    loop.clock.advanceSecs(2);
    try std.testing.expectEqual(@as(i64, 11), session.activeSeconds());
}

test "inactive seeding time counts seeding intervals and resets on upload" {
    const a = std.testing.allocator;
    const SimIO = @import("../io/sim_io.zig").SimIO;
    const SimLoop = event_loop_mod.EventLoopOf(SimIO);
    const SimSession = TorrentSessionOf(SimIO);
    var loop = try SimLoop.initBareWithIO(a, try SimIO.init(a, .{}), 0);
    defer loop.deinit();
    loop.clock = .simAtSecs(1000);

    var session = SimSession{
        .allocator = a,
        .torrent_bytes = "",
        .save_path = "",
        .info_hash = @splat(5),
        .info_hash_hex = @splat('5'),
        .name = "",
        .total_size = 0,
        .piece_count = 0,
        .added_on = 1000,
        .peer_id = @splat(2),
        .tracker_key = @splat(0),
        .shared_event_loop = &loop,
    };
    session.beginSeeding();
    loop.clock.advanceMs(5000);
    try std.testing.expectEqual(@as(i64, 5), session.inactiveSeedingSeconds());
    session.observeUpload();
    try std.testing.expectEqual(@as(i64, 5), session.inactiveSeedingSeconds());

    const id = try loop.addTorrentContext(.{
        .shared_fds = &.{},
        .info_hash = session.info_hash,
        .peer_id = session.peer_id,
    });
    session.torrent_id_in_shared = id;
    loop.accountTorrentBytes(id, 0, 1);
    session.observeUpload();
    try std.testing.expectEqual(@as(i64, 0), session.inactiveSeedingSeconds());
    loop.clock.advanceMs(2500);
    try std.testing.expectEqual(@as(i64, 2), session.inactiveSeedingSeconds());

    // Stopping preserves the accumulated seconds; resuming continues them.
    session.endSeeding();
    loop.clock.advanceSecs(100);
    try std.testing.expectEqual(@as(i64, 2), session.inactiveSeedingSeconds());
    session.beginSeeding();
    loop.clock.advanceMs(1500);
    try std.testing.expectEqual(@as(i64, 4), session.inactiveSeedingSeconds());

    // Returning to downloading forgets the old inactive run.
    session.endSeeding();
    session.state = .downloading;
    session.resetInactiveSeeding();
    try std.testing.expectEqual(@as(i64, 0), session.inactiveSeedingSeconds());
}

test "getStats does not mutate completion state" {
    var initial_complete = try Bitfield.init(std.testing.allocator, 1);
    defer initial_complete.deinit(std.testing.allocator);
    try initial_complete.set(0);

    var piece_tracker = try PieceTracker.init(
        std.testing.allocator,
        1,
        16 * 1024,
        16 * 1024,
        &initial_complete,
        16 * 1024,
    );
    defer piece_tracker.deinit(std.testing.allocator);

    var session = TorrentSession{
        .allocator = std.testing.allocator,
        .state = .downloading,
        .torrent_bytes = "",
        .save_path = "",
        .info_hash = @as([20]u8, @splat(0)),
        .info_hash_hex = @as([40]u8, @splat('0')),
        .name = "",
        .total_size = 16 * 1024,
        .piece_count = 1,
        .added_on = 0,
        .peer_id = @as([20]u8, @splat(0)),
        .tracker_key = @as([8]u8, @splat(0)),
        .piece_tracker = piece_tracker,
    };

    const stats = session.getStats();
    try std.testing.expectEqual(State.seeding, stats.state);
    try std.testing.expectEqual(State.downloading, session.state);
    try std.testing.expectEqual(@as(i64, 0), session.completion_on);
    try std.testing.expectEqual(@as(i64, 0), stats.completion_on);
}

test "checkSeedTransition is the seeding state mutation point" {
    var initial_complete = try Bitfield.init(std.testing.allocator, 1);
    defer initial_complete.deinit(std.testing.allocator);
    try initial_complete.set(0);

    var piece_tracker = try PieceTracker.init(
        std.testing.allocator,
        1,
        16 * 1024,
        16 * 1024,
        &initial_complete,
        16 * 1024,
    );
    defer piece_tracker.deinit(std.testing.allocator);

    var session = TorrentSession{
        .allocator = std.testing.allocator,
        .state = .downloading,
        .torrent_bytes = "",
        .save_path = "",
        .info_hash = @as([20]u8, @splat(0)),
        .info_hash_hex = @as([40]u8, @splat('0')),
        .name = "",
        .total_size = 16 * 1024,
        .piece_count = 1,
        .added_on = 0,
        .peer_id = @as([20]u8, @splat(0)),
        .tracker_key = @as([8]u8, @splat(0)),
        .piece_tracker = piece_tracker,
    };

    try std.testing.expect(session.checkSeedTransition());
    try std.testing.expectEqual(State.seeding, session.state);
    try std.testing.expect(session.completion_on > 0);
    try std.testing.expect(session.pending_seed_setup);
}

test "stop detaches torrent from shared event loop" {
    var el = try initTestEventLoop(std.testing.allocator);
    defer deinitTestEventLoop(std.testing.allocator, &el);

    const empty_fds = [_]posix.fd_t{};
    _ = try el.addTorrentContext(.{
        .shared_fds = empty_fds[0..],
        .info_hash = @as([20]u8, @splat(0)),
        .peer_id = @as([20]u8, @splat(0)),
    });

    var session = TorrentSession{
        .allocator = std.testing.allocator,
        .state = .downloading,
        .torrent_bytes = "",
        .save_path = "",
        .info_hash = @as([20]u8, @splat(0)),
        .info_hash_hex = @as([40]u8, @splat('0')),
        .name = "",
        .total_size = 0,
        .piece_count = 0,
        .added_on = 0,
        .peer_id = @as([20]u8, @splat(0)),
        .tracker_key = @as([8]u8, @splat(0)),
        .shared_event_loop = &el,
        .torrent_id_in_shared = 0,
    };

    session.stop();

    try std.testing.expectEqual(State.stopped, session.state);
    try std.testing.expect(session.torrent_id_in_shared == null);
    try std.testing.expect(session.pending_seed_setup == false);
    try std.testing.expect(el.getTorrentContextConst(0) == null);
    try std.testing.expectEqual(@as(u32, 0), el.torrent_count);
}

test "unpause preserves shared event loop mode" {
    var el = try initTestEventLoop(std.testing.allocator);
    defer deinitTestEventLoop(std.testing.allocator, &el);

    var session = TorrentSession{
        .allocator = std.testing.allocator,
        .state = .paused,
        .torrent_bytes = "",
        .save_path = "",
        .info_hash = @as([20]u8, @splat(0)),
        .info_hash_hex = @as([40]u8, @splat('0')),
        .name = "",
        .total_size = 0,
        .piece_count = 0,
        .added_on = 0,
        .peer_id = @as([20]u8, @splat(0)),
        .tracker_key = @as([8]u8, @splat(0)),
        .shared_event_loop = &el,
    };

    session.unpause();
    session.start_job.cancel();

    try std.testing.expect(session.shared_event_loop == &el);

    session.stop();
    if (session.error_message) |msg| {
        std.testing.allocator.free(msg);
        session.error_message = null;
    }
}

test "effectiveTrackers includes the tracker set with overrides" {
    // Each `http://...test` URL is 19 bytes — bencode lengths must match.
    const torrent_bytes =
        "d8:announce19:http://primary.test13:announce-listll19:http://backup1.testel19:http://backup2.testee4:infod6:lengthi4e4:name8:test.bin12:piece lengthi4e6:pieces20:abcdefghijklmnopqrstee";

    const allocator = std.testing.allocator;
    var random = @import("../runtime/random.zig").Random.simRandom(1);
    var session = try TorrentSession.create(allocator, &random, torrent_bytes, "/tmp", null);
    defer session.deinit();
    try std.testing.expectEqual(@as(usize, 0), session.effectiveTrackers().len);
    try session.loadMetainfo();
    try std.testing.expectEqualStrings("http://primary.test", session.effectiveTrackers()[0]);

    session.restoreTrackerOverrides(try .fromList(allocator, &.{
        .{ .action = "edit", .url = "http://edited-primary.test", .tier = 0, .orig_url = "http://primary.test" },
        .{ .action = "remove", .url = "http://backup1.test", .tier = 0, .orig_url = null },
        .{ .action = "add", .url = "http://added.test", .tier = 3, .orig_url = null },
    }));
    const urls = session.effectiveTrackers();

    try std.testing.expectEqual(@as(usize, 3), urls.len);
    try std.testing.expectEqualStrings("http://edited-primary.test", urls[0]);
    try std.testing.expectEqualStrings("http://backup2.test", urls[1]);
    try std.testing.expectEqualStrings("http://added.test", urls[2]);
}

test "effective tracker URLs and source hash follow overrides" {
    const allocator = std.testing.allocator;
    var random = @import("../runtime/random.zig").Random.simRandom(1);
    var session = try TorrentSession.createFromMagnet(
        allocator,
        &random,
        "magnet:?xt=urn:btih:0000000000000000000000000000000000000000&tr=http://tracker.test/a",
        "/tmp",
        null,
    );
    defer session.deinit();

    const original = session.effectiveTrackerSourceHash().?;
    session.disable_trackers = true;
    try std.testing.expectEqual(original, session.effectiveTrackerSourceHash().?);
    try std.testing.expectEqualStrings("http://tracker.test/a", session.effectiveTrackers()[0]);

    try session.addTrackerUrls(&.{"http://extra.test"});
    try std.testing.expectEqual(null, session.effective_tracker_source_hash);
    const added = session.effectiveTrackerSourceHash().?;
    try std.testing.expect(added != original);
    try std.testing.expectEqual(@as(u32, 1), session.effectiveTrackerTier(1));

    try session.addTrackerUrls(&.{ "", "http://extra.test" });
    try session.editTrackerUrl("http://extra.test", "http://extra.test");
    try session.removeTrackerUrls(&.{""});
    try std.testing.expectEqual(added, session.effective_tracker_source_hash.?);

    try session.editTrackerUrl("http://tracker.test/a", "http://tracker.test/b");
    const edited = session.effectiveTrackerSourceHash().?;
    try std.testing.expect(edited != added);
    try std.testing.expectEqualStrings("http://tracker.test/b", session.effectiveTrackers()[0]);
    try session.editTrackerUrl("http://tracker.test/b", "http://tracker.test/longer");
    try std.testing.expect(session.effectiveTrackerSourceHash().? != edited);
    try std.testing.expectEqualStrings("http://tracker.test/longer", session.effectiveTrackers()[0]);
    try session.removeTrackerUrls(&.{"http://tracker.test/longer"});
    const remaining = session.effectiveTrackers();
    try std.testing.expectEqual(@as(usize, 1), remaining.len);
    try std.testing.expectEqualStrings("http://extra.test", remaining[0]);
    const removed = session.effectiveTrackerSourceHash().?;
    try session.removeTrackerUrls(&.{"http://tracker.test/a"});
    try std.testing.expectEqual(removed, session.effective_tracker_source_hash.?);

    session.restoreTrackerOverrides(try .fromList(allocator, &.{}));
    try std.testing.expectEqual(original, session.effectiveTrackerSourceHash().?);
    try std.testing.expectEqualStrings("http://tracker.test/a", session.effectiveTrackers()[0]);
}

test "effective tracker refresh retries allocation failure and preserves an edit when removal fails" {
    var allocator: std.testing.FailingAllocator = .init(std.testing.allocator, .{});
    var random = @import("../runtime/random.zig").Random.simRandom(1);
    var session = try TorrentSession.createFromMagnet(
        allocator.allocator(),
        &random,
        "magnet:?xt=urn:btih:0000000000000000000000000000000000000000&tr=http://tracker.test/original",
        "/tmp",
        null,
    );
    defer session.deinit();

    allocator.fail_index = allocator.alloc_index;
    try std.testing.expectEqual(null, session.effectiveTrackerSourceHash());
    allocator.fail_index = std.math.maxInt(usize);
    try session.editTrackerUrl("http://tracker.test/original", "http://tracker.test/replacement");
    const edited = session.effectiveTrackerSourceHash().?;
    allocator.fail_index = allocator.alloc_index;
    try std.testing.expectError(error.OutOfMemory, session.removeTrackerUrls(&.{"http://tracker.test/replacement"}));
    try std.testing.expectEqual(edited, session.effectiveTrackerSourceHash().?);
    try std.testing.expectEqualStrings("http://tracker.test/replacement", session.effectiveTrackers()[0]);
    allocator.fail_index = std.math.maxInt(usize);
    try session.removeTrackerUrls(&.{"http://tracker.test/replacement"});
    try std.testing.expectEqual(@as(usize, 0), session.effectiveTrackers().len);
}

test "effective tracker URLs switch to private torrent metadata without keeping old views" {
    const allocator = std.testing.allocator;
    const info = "d6:lengthi4e4:name8:test.bin12:piece lengthi4e6:pieces20:abcdefghijklmnopqrst7:privatei1ee";
    const hash = try @import("../torrent/info_hash.zig").compute("d4:info" ++ info ++ "e");
    const uri = try std.fmt.allocPrint(allocator, "magnet:?xt=urn:btih:{s}&tr=http://first.test&tr=http://second.test", .{
        std.fmt.bytesToHex(hash, .lower),
    });
    defer allocator.free(uri);
    var random = @import("../runtime/random.zig").Random.simRandom(1);
    var session = try TorrentSession.createFromMagnet(allocator, &random, uri, "/tmp", null);
    defer session.deinit();
    // Metadata may arrive while the files from an earlier torrent are still
    // being deleted. Hold back file opening so only the metadata is tested.
    session.old_files = .{ .context = &session, .in_way = struct {
        fn inWay(_: *anyopaque, _: *const TorrentSession) bool {
            return true;
        }
    }.inWay };

    const before = session.effectiveTrackers()[0].ptr;
    const original = session.effectiveTrackerSourceHash().?;
    session.disable_trackers = true;
    try session.useMetadata(info);
    try std.testing.expect(session.is_private);
    const urls = session.effectiveTrackers();
    try std.testing.expectEqual(@as(usize, 2), urls.len);
    try std.testing.expect(urls[0].ptr != before);
    try std.testing.expectEqualStrings("http://first.test", urls[0]);
    try std.testing.expectEqualStrings("http://second.test", urls[1]);
    try std.testing.expectEqual(@as(u32, 0), session.effectiveTrackerTier(0));
    try std.testing.expectEqual(@as(u32, 1), session.effectiveTrackerTier(1));
    try std.testing.expectEqual(original, session.effectiveTrackerSourceHash().?);
}

const DoubtTest = struct {
    const SimIO = @import("../io/sim_io.zig").SimIO;
    const SimLoop = event_loop_mod.EventLoopOf(SimIO);
    const SimSession = TorrentSessionOf(SimIO);

    allocator: std.mem.Allocator,
    tmp: fs.TmpDir,
    db_path: [:0]const u8,
    writer: *TorrentStoreWriter,
    loop: SimLoop,
    session: SimSession,
    tid: TorrentId,
    info_hash: [20]u8,

    fn init(self: *DoubtTest, piece_count: u32) !void {
        const allocator = std.testing.allocator;
        self.allocator = allocator;
        self.tmp = fs.tmpDir(.{});
        errdefer self.tmp.cleanup();
        self.db_path = try std.fmt.allocPrintSentinel(allocator, ".zig-cache/tmp/{s}/resume.db", .{self.tmp.sub_path}, 0);
        errdefer allocator.free(self.db_path);
        self.info_hash = @splat(1);
        var store = try torrent_store.TorrentStore.open(self.db_path);
        errdefer store.close();
        try store.apply(&.{.{ .add = .{ .torrent = .{
            .info_hash = self.info_hash,
            .source = .{ .magnet = "magnet:?xt=urn:btih:0101010101010101010101010101010101010101" },
            .name = "doubt",
            .save_path = "/tmp",
            .added_on = 0,
        } } }});
        self.writer = try TorrentStoreWriter.create(allocator, store, .{});
        errdefer _ = self.writer.destroy();
        self.loop = try SimLoop.initBareWithIO(allocator, try SimIO.init(allocator, .{}), 0);
        errdefer self.loop.deinit();
        self.tid = try self.loop.addTorrentContext(.{
            .shared_fds = &.{},
            .info_hash = self.info_hash,
            .peer_id = @splat(2),
        });
        const save_path = try allocator.dupe(u8, "/tmp");
        errdefer allocator.free(save_path);
        const name = try allocator.dupe(u8, "doubt");
        errdefer allocator.free(name);
        self.session = .{
            .allocator = allocator,
            .torrent_bytes = "",
            .save_path = save_path,
            .info_hash = self.info_hash,
            .info_hash_hex = std.fmt.bytesToHex(self.info_hash, .lower),
            .name = name,
            .total_size = 0,
            .piece_count = piece_count,
            .added_on = 0,
            .peer_id = @splat(2),
            .tracker_key = @splat(0),
            .shared_event_loop = &self.loop,
            .torrent_id_in_shared = self.tid,
            .store_writer = self.writer,
            .stored = true,
        };
    }

    fn deinit(self: *DoubtTest) void {
        self.session.deinit();
        std.debug.assert(self.writer.destroy() == 0);
        self.loop.deinit();
        self.allocator.free(self.db_path);
        self.tmp.cleanup();
    }

    fn saved(self: *DoubtTest, arena: std.mem.Allocator) !torrent_store.Torrent {
        self.writer.flush();
        var store = try torrent_store.TorrentStore.open(self.db_path);
        defer store.close();
        return try store.load(arena, self.info_hash);
    }

    fn expectSavedDoubt(self: *DoubtTest, piece_count: u32, pieces: []const u32) !void {
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const row = try self.saved(arena.allocator());
        var expected = try Bitfield.init(self.allocator, piece_count);
        defer expected.deinit(self.allocator);
        for (pieces) |piece| try expected.set(piece);
        try std.testing.expectEqualSlices(u8, expected.bits, row.unverified_pieces);
    }

    fn expectDoubtCleared(self: *DoubtTest) !void {
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const row = try self.saved(arena.allocator());
        try std.testing.expectEqual(@as(usize, 0), row.unverified_pieces.len);
    }

    fn drainPending(self: *DoubtTest) void {
        self.loop.data_files.limit = 1;
        self.loop.submitTorrentSync(self.tid, true);
        self.loop.data_files.limit = 0;
    }
};

test "saveDoubt saves only when the pieces in doubt change" {
    var h: DoubtTest = undefined;
    try h.init(40);
    defer h.deinit();

    try h.loop.markPieceAwaitingDurability(h.tid, 2);
    try h.loop.markPieceAwaitingDurability(h.tid, 9);
    h.session.saveDoubt();
    try std.testing.expectEqual(@as(u64, 1), h.writer.submitted);
    try h.expectSavedDoubt(40, &.{ 2, 9 });
    try std.testing.expect(h.session.doubt_saved);
    try std.testing.expect(!h.session.doubt_dirty);

    for (0..5) |_| h.session.saveDoubt();
    h.session.persistNewCompletions();
    try std.testing.expectEqual(@as(u64, 1), h.writer.submitted);

    try h.loop.markPieceAwaitingDurability(h.tid, 0);
    h.session.saveDoubt();
    try std.testing.expectEqual(@as(u64, 2), h.writer.submitted);
    try h.expectSavedDoubt(40, &.{ 0, 2, 9 });

    h.drainPending();
    try std.testing.expectEqual(@as(usize, 0), h.loop.getTorrentContext(h.tid).?.pending_resume_durability.items.len);
    h.session.saveDoubt();
    try std.testing.expectEqual(@as(u64, 3), h.writer.submitted);
    try h.expectDoubtCleared();
    try std.testing.expect(!h.session.doubt_saved);

    h.session.saveDoubt();
    try std.testing.expectEqual(@as(u64, 3), h.writer.submitted);
}

test "saveDoubt saves unverified pieces, recheck flag and torrent changes" {
    var h: DoubtTest = undefined;
    try h.init(40);
    defer h.deinit();

    h.session.noteUnverified(&.{3});
    h.session.saveDoubt();
    try std.testing.expectEqual(@as(u64, 1), h.writer.submitted);
    try h.expectSavedDoubt(40, &.{3});

    // Adding to the same bitfield must also mark it dirty.
    h.session.noteUnverified(&.{7});
    h.session.saveDoubt();
    try std.testing.expectEqual(@as(u64, 2), h.writer.submitted);
    try h.expectSavedDoubt(40, &.{ 3, 7 });

    h.session.startup_recheck_requested = true;
    h.session.doubt_dirty = true;
    h.session.saveDoubt();
    try std.testing.expectEqual(@as(u64, 3), h.writer.submitted);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expect((try h.saved(arena.allocator())).needs_recheck);
    try h.expectSavedDoubt(40, &.{ 3, 7 });

    h.session.startup_recheck_requested = false;
    h.session.doubt_dirty = true;
    h.session.saveDoubt();
    try std.testing.expectEqual(@as(u64, 4), h.writer.submitted);
    try h.expectSavedDoubt(40, &.{ 3, 7 });

    // Changing the event-loop torrent id saves the same bits again.
    h.session.torrent_id_in_shared = null;
    h.session.saveDoubt();
    try std.testing.expectEqual(@as(u64, 5), h.writer.submitted);
    try h.expectSavedDoubt(40, &.{ 3, 7 });

    // Clearing the unverified pieces saves the empty blob once.
    if (h.session.unverified_pieces) |*up| up.deinit(h.allocator);
    h.session.unverified_pieces = null;
    h.session.doubt_dirty = true;
    h.session.saveDoubt();
    try std.testing.expectEqual(@as(u64, 6), h.writer.submitted);
    try h.expectDoubtCleared();
    h.session.saveDoubt();
    try std.testing.expectEqual(@as(u64, 6), h.writer.submitted);
}

test "saveDoubt retries after the resume writer rejects a change" {
    const QuietLog = struct {
        fn send(_: *anyopaque, _: @import("logging").Level, _: @import("logging").Encoded) void {}
    };
    var quiet_context: u8 = 0;
    @import("logging").configure(.{ .level = .@"error" }, .{ .context = &quiet_context, .send = QuietLog.send });
    defer @import("logging").configure(.{}, null);

    var h: DoubtTest = undefined;
    try h.init(40);
    defer h.deinit();
    try h.loop.markPieceAwaitingDurability(h.tid, 5);

    h.writer.options.backlog_bytes_max = 0;
    h.session.saveDoubt();
    try std.testing.expectEqual(@as(u64, 0), h.writer.submitted);
    try std.testing.expect(h.session.doubt_dirty);
    try std.testing.expect(!h.session.doubt_saved);

    h.writer.options.backlog_bytes_max = 256 * 1024 * 1024;
    h.session.saveDoubt();
    try std.testing.expectEqual(@as(u64, 1), h.writer.submitted);
    try std.testing.expect(!h.session.doubt_dirty);
    try std.testing.expect(h.session.doubt_saved);
    try h.expectSavedDoubt(40, &.{5});

    h.writer.options.backlog_bytes_max = 0;
    h.drainPending();
    h.session.saveDoubt();
    try std.testing.expectEqual(@as(u64, 1), h.writer.submitted);
    try std.testing.expect(h.session.doubt_dirty);
    try std.testing.expect(h.session.doubt_saved);

    h.writer.options.backlog_bytes_max = 256 * 1024 * 1024;
    h.session.saveDoubt();
    try std.testing.expectEqual(@as(u64, 2), h.writer.submitted);
    try std.testing.expect(!h.session.doubt_dirty);
    try std.testing.expect(!h.session.doubt_saved);
    try h.expectDoubtCleared();
}

test "saveDoubt stack and heap bitfields match Bitfield.set" {
    const Case = struct { pieces: u32, pending: []const u32 };
    for ([_]Case{
        .{ .pieces = 40, .pending = &.{ 0, 7, 8, 39 } },
        .{ .pieces = 32768, .pending = &.{ 0, 7, 32767 } },
        .{ .pieces = 32769, .pending = &.{ 0, 1, 7, 32767, 32768 } },
    }) |case| {
        var h: DoubtTest = undefined;
        try h.init(case.pieces);
        defer h.deinit();
        for (case.pending) |piece| try h.loop.markPieceAwaitingDurability(h.tid, piece);
        h.session.saveDoubt();
        try std.testing.expectEqual(@as(u64, 1), h.writer.submitted);
        try h.expectSavedDoubt(case.pieces, case.pending);
    }
}

test "saveDoubt waits until persistence is active" {
    {
        var h: DoubtTest = undefined;
        try h.init(40);
        defer h.deinit();
        try h.loop.markPieceAwaitingDurability(h.tid, 3);

        h.session.stored = false;
        h.session.saveDoubt();
        try std.testing.expectEqual(@as(u64, 0), h.writer.submitted);
        try std.testing.expect(h.session.doubt_dirty);
        try std.testing.expect(!h.session.doubt_saved);

        h.session.stored = true;
        h.session.saveDoubt();
        try std.testing.expectEqual(@as(u64, 1), h.writer.submitted);
        try std.testing.expect(!h.session.doubt_dirty);
        try std.testing.expect(h.session.doubt_saved);
        try h.expectSavedDoubt(40, &.{3});
    }
    {
        var h: DoubtTest = undefined;
        try h.init(40);
        defer h.deinit();

        h.session.store_writer = null;
        h.session.noteUnverified(&.{4});
        h.session.saveDoubt();
        try std.testing.expectEqual(@as(u64, 0), h.writer.submitted);
        try std.testing.expect(h.session.doubt_dirty);
        try std.testing.expect(!h.session.doubt_saved);

        h.session.store_writer = h.writer;
        h.session.saveDoubt();
        try std.testing.expectEqual(@as(u64, 1), h.writer.submitted);
        try std.testing.expect(!h.session.doubt_dirty);
        try std.testing.expect(h.session.doubt_saved);
        try h.expectSavedDoubt(40, &.{4});
    }
}

test "saveDoubt ignores out-of-range pending pieces on the stack path" {
    var h: DoubtTest = undefined;
    try h.init(40);
    defer h.deinit();
    try h.loop.markPieceAwaitingDurability(h.tid, 2);
    try h.loop.markPieceAwaitingDurability(h.tid, 40);
    try h.loop.markPieceAwaitingDurability(h.tid, 10_000);

    h.session.saveDoubt();
    try std.testing.expectEqual(@as(u64, 1), h.writer.submitted);
    try h.expectSavedDoubt(40, &.{2});
}

test "saveDoubt writes after TorrentId reuse" {
    var h: DoubtTest = undefined;
    try h.init(40);
    defer h.deinit();

    // Save at generation zero so only the context identity distinguishes
    // the next context with the same numeric TorrentId.
    h.session.noteUnverified(&.{1});
    h.session.saveDoubt();
    try std.testing.expectEqual(@as(u64, 1), h.writer.submitted);

    h.loop.removeTorrent(h.tid);
    h.loop.free_torrent_ids.clearRetainingCapacity();
    try h.loop.free_torrent_ids.append(h.allocator, h.tid);
    const reused = try h.loop.addTorrentContext(.{
        .shared_fds = &.{},
        .info_hash = h.info_hash,
        .peer_id = @splat(2),
    });
    try std.testing.expectEqual(h.tid, reused);
    const tc = h.loop.getTorrentContext(reused).?;
    try std.testing.expectEqual(@as(u64, 0), tc.pending_resume_gen);
    try tc.pending_resume_durability.append(h.allocator, 5);
    h.session.torrent_id_in_shared = reused;

    h.session.saveDoubt();
    try std.testing.expectEqual(@as(u64, 2), h.writer.submitted);
    try h.expectSavedDoubt(40, &.{ 1, 5 });
}
