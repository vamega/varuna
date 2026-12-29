//! Async data-file move job — backs the new
//! `POST /api/v2/varuna/torrents/move` endpoint and replaces the
//! synchronous `setLocation` path that used to block the RPC handler
//! thread for the duration of a multi-GB cross-filesystem copy.
//!
//! ## Event-loop production path
//!
//! Production moves are manifest-scoped and run as an event-loop state
//! machine through the IO contract (`mkdirat`, `renameat`, `openat`,
//! `copy_file_chunk`, `fchown`, `fchmod`, `fsync`, `unlinkat`). This keeps daemon relocation
//! out of ad hoc blocking filesystem threads and lets the main loop
//! schedule move progress alongside peer, tracker, RPC, and recheck I/O.
//!
//! ## State machine
//!
//!   created → running → succeeded
//!                    ↘  failed
//!                    ↘  canceled
//!
//! Transitions are one-shot and `compareAndSwap`-driven; once a job
//! reaches a terminal state it stays there until `destroy`. Cancel
//! requests flip an atomic flag — the event-loop mover observes it between
//! files and between copy chunks.
//!
//! ## Same-FS fast path and copy fallback
//!
//! Manifest-scoped jobs check each destination first, then try a
//! no-replace rename for each file. Same-fs moves
//! complete with one namespace operation per file; cross-fs `EXDEV`
//! falls back to a copy under a temporary name next to the destination:
//! exclusive `openat` + copy chunks + metadata + fsync + no-replace rename. The source
//! is unlinked only after the directories of the destination are fsynced too.
//! After either route the source directory is fsynced.
//!
//! ## What a job that does not end well leaves
//!
//! Completed files stay at the new location. If the source of a published copy
//! still exists after an interruption, leave both paths alone. Undo keeps the
//! original. A forward retry requires the duplicate to be moved aside first.
//! `split` says whether some file may be at the new place.
//!
//! ## Progress accounting
//!
//! `total_bytes` is computed during a one-shot pre-scan; `bytes_copied`
//! advances as `copy_file_chunk` returns positive byte counts. The
//! same-FS rename path sets both to the same value at completion (the
//! "we moved zero bytes through userspace, but conceptually all of it
//! moved" interpretation). Files-counter analogous.
//!
//! ## Scheduling policy
//!
//! `SessionManager.tickMoveJobs` gives each active event-loop job one
//! `tickOnEventLoop` call per daemon loop pass. A job tick consumes at
//! most one completed IO result and submits at most one follow-up IO op;
//! it never drains a full copy by itself. This keeps concurrent moves
//! fair without adding a global relocation scheduler yet.

const std = @import("std");
const printReport = @import("logging").report;
const log = @import("logging").scoped(.move_job);
const builtin = @import("builtin");
const posix = @import("posix_compat");
const fs = @import("fs_compat");
const sync = @import("sync_compat");
const thread = @import("thread_compat");
const linux = std.os.linux;
const assert = std.debug.assert;
const ifc = @import("../io/io_interface.zig");
const TorrentId = @import("../io/types.zig").TorrentId;
const disk_space = @import("disk_space.zig");

const copy_chunk_bytes: u64 = 4 * 1024 * 1024;
const metadata_mode_mask: u32 = 0o7777;

// ── Public types ──────────────────────────────────────────

pub const JobId = u64;

pub const State = enum(u8) {
    /// Created but event-loop state machine has not started yet.
    created = 0,
    /// Event-loop state machine running.
    running = 1,
    /// Data successfully moved.
    succeeded = 2,
    /// Move failed with an error.
    failed = 3,
    /// Cancellation observed.
    canceled = 4,
};

pub const Progress = struct {
    state: State,
    bytes_copied: u64,
    total_bytes: u64,
    files_done: u32,
    total_files: u32,
    /// True when the same-fs rename fast path was used. In that case
    /// `bytes_copied` jumps to `total_bytes` in one tick (no userspace
    /// data movement happens).
    used_rename: bool,
    /// Owning copy of any error message; null when state != .failed.
    /// Caller must not free; lifetime tied to the job.
    error_message: ?[]const u8,
};

test "MoveJob: exposes only event-loop start API" {
    try std.testing.expect(!@hasDecl(MoveJob, "start"));
    try std.testing.expect(!@hasDecl(MoveJob, "startWithSpawner"));
}

/// Optional one-shot completion callback. Fires from the event-loop tick
/// once the job exits its terminal state. The callback **must not**
/// block, must not call back into the job's `requestCancel`, and must
/// be safe to invoke from the event-loop thread.
pub const CompletionCallback = *const fn (
    ctx: ?*anyopaque,
    id: JobId,
    state: State,
) void;

// ── MoveJob ───────────────────────────────────────────────

pub const MoveJob = struct {
    const at_fdcwd: posix.fd_t = if (builtin.target.os.tag == .linux)
        linux.AT.FDCWD
    else
        -100;

    const Runner = enum {
        none,
        event_loop,
    };

    const EventStage = enum {
        idle,
        find_at_src,
        find_at_dst,
        mkdir_next,
        stat_kept_file,
        rename_file,
        stat_src_file,
        open_copy_session,
        open_src,
        open_dst,
        copy_chunk,
        size_dst_file,
        fchown_dst_file,
        fchmod_dst_file,
        fsync_dst_file,
        close_src_file,
        close_dst_file,
        rename_copy,
        unlink_src_file,
        open_fsync_dir,
        fsync_dir,
        close_dir,
        stat_dir_metadata,
        open_dir_metadata,
        fchown_dir_metadata,
        fchmod_dir_metadata,
        close_dir_metadata,
        close_copy_session,
        cleanup_copy_session,
        cleanup_src_file,
        cleanup_dst_file,
        cleanup_dst_path,
        cleanup_dir,
        finish_file,
        done,
    };

    const DirectorySyncKind = enum {
        dst_parent,
        src_parent,
    };

    pub const File = struct {
        relative_path: []const u8,
        length: u64,
        /// Nothing moves if this file is neither at the old place nor at the
        /// new one: one of the disks is probably missing, and the directory
        /// where it belongs would get the files.
        needed: bool = false,
        /// The rest of the file should hold nothing. If the file takes no more space
        /// than this, a copy on another file system gets holes there. In order, and not overlapping. Null copies it all.
        ranges: ?[]const Range = null,
    };

    pub const Range = struct { start: u64, end: u64 };

    const OwnedFile = struct {
        relative_path: []u8,
        length: u64,
        ranges: ?[]Range = null,
        needed: bool = false,
        /// The file is neither at the old place nor at the new one.
        missing: bool = false,
        /// An earlier attempt left this file at the destination.
        kept: bool = false,
    };

    const DirMetadataEntry = struct {
        relative_path: []u8,
        src_path_z: ?[:0]u8 = null,
        dst_path_z: ?[:0]u8 = null,
        stat: linux.Statx = std.mem.zeroes(linux.Statx),
        fd: posix.fd_t = -1,
    };

    id: JobId,
    allocator: std.mem.Allocator,

    /// Owned copies of source and destination root directories. Both
    /// MUST be absolute (the SessionManager validates this on submit).
    src_root: []u8,
    dst_root: []u8,
    /// Undo an earlier job from `dst_root` to `src_root`: a file that is at
    /// `dst_root` stays as it is, whatever `src_root` has.
    back: bool = false,
    recovering: bool = false,
    /// The manager waits for outstanding file changes from this session.
    previous_torrent_id: ?TorrentId = null,
    files: []OwnedFile = &.{},

    // ── Atomic progress (pollable from RPC / manager code) ─
    bytes_copied: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    total_bytes: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    files_done: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    total_files: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    state_atomic: std.atomic.Value(u8) = std.atomic.Value(u8).init(@backingInt(State.created)),
    cancel_requested: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    /// Some file may be only at the place that is not the torrent's `save_path`.
    /// Set it before the start if an earlier job left files there.
    split: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    used_rename: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

    // ── Error storage (lazy; only populated on failure) ───
    error_mutex: sync.Mutex = .{},
    error_message: ?[]u8 = null,
    /// Set by the session manager for bounded policy relocations only.
    policy_move: bool = false,
    collision: std.atomic.Value(bool) = .init(false),

    runner: Runner = .none,

    // ── Event-loop move state ─────────────────────────────
    io_completion: ifc.Completion = .{},
    path_op: @import("path_confinement.zig").PathOp = .{},
    io_pending: bool = false,
    io_result: ?ifc.Result = null,
    event_stage: EventStage = .idle,
    current_file_index: usize = 0,
    mkdir_paths: [][:0]u8 = &.{},
    mkdir_index: usize = 0,
    /// The first of `mkdir_paths` that did not exist.
    mkdir_created: ?usize = null,
    /// Which of `mkdir_paths` is synced now.
    dst_sync_index: usize = 0,
    dir_metadata: []DirMetadataEntry = &.{},
    dir_metadata_index: usize = 0,
    src_path_z: ?[:0]u8 = null,
    dst_path_z: ?[:0]u8 = null,
    copy_path_z: ?[:0]u8 = null,
    src_parent_z: ?[:0]u8 = null,
    src_fd: posix.fd_t = -1,
    dst_fd: posix.fd_t = -1,
    dir_fd: posix.fd_t = -1,
    copy_session: ifc.CopyFileSession = .{},
    copy_session_open: bool = false,
    src_file_stat: linux.Statx = std.mem.zeroes(linux.Statx),
    source_kind: enum { absent, regular, other } = .absent,
    copy_offset: u64 = 0,
    copy_attempt: u32 = 0,
    /// Only clean up a name we successfully opened with O_EXCL. A failed
    /// publish or interrupted copy must never unlink the final destination.
    owns_staging_path: bool = false,
    /// The copy now has a final name. The source stays until that name is synced.
    copy_published: bool = false,
    pending_dir_sync: DirectorySyncKind = .dst_parent,
    cleanup_terminal: State = .failed,

    // ── Optional completion callback ──────────────────────
    completion_ctx: ?*anyopaque = null,
    completion_cb: ?CompletionCallback = null,

    /// Allocate a new MoveJob. The job is in state `.created` and is
    /// not running — call `startOnEventLoop` before ticking it.
    pub fn create(
        allocator: std.mem.Allocator,
        id: JobId,
        src_root: []const u8,
        dst_root: []const u8,
    ) !*MoveJob {
        const self = try allocator.create(MoveJob);
        errdefer allocator.destroy(self);

        const owned_src = try allocator.dupe(u8, src_root);
        errdefer allocator.free(owned_src);
        const owned_dst = try allocator.dupe(u8, dst_root);
        errdefer allocator.free(owned_dst);

        self.* = .{
            .id = id,
            .allocator = allocator,
            .src_root = owned_src,
            .dst_root = owned_dst,
        };
        return self;
    }

    /// Allocate a manifest-scoped move job. Only the listed relative paths
    /// are relocated; sibling files under `src_root` are left alone.
    pub fn createForFiles(
        allocator: std.mem.Allocator,
        id: JobId,
        src_root: []const u8,
        dst_root: []const u8,
        files: []const File,
    ) !*MoveJob {
        const self = try create(allocator, id, src_root, dst_root);
        errdefer self.destroy();

        const owned_files = try allocator.alloc(OwnedFile, files.len);
        errdefer allocator.free(owned_files);

        var initialized: usize = 0;
        errdefer {
            for (owned_files[0..initialized]) |file| {
                allocator.free(file.relative_path);
                if (file.ranges) |ranges| allocator.free(ranges);
            }
        }

        for (files, 0..) |file, index| {
            if (fs.path.isAbsolute(file.relative_path)) return error.InvalidMovePath;
            var parts = std.mem.splitScalar(u8, file.relative_path, fs.path.sep);
            while (parts.next()) |part| {
                if (part.len == 0 or std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..")) {
                    return error.InvalidMovePath;
                }
            }
            const relative_path = try allocator.dupe(u8, file.relative_path);
            errdefer allocator.free(relative_path);
            owned_files[index] = .{
                .relative_path = relative_path,
                .ranges = if (file.ranges) |ranges| try allocator.dupe(Range, ranges) else null,
                .length = file.length,
                .needed = file.needed,
            };
            initialized = index + 1;
        }

        self.files = owned_files;
        return self;
    }

    /// Free the job. Safe to call after `state` is terminal; if the
    /// event-loop state machine is still running, callers must drain or
    /// cancel it before destroying the job.
    pub fn destroy(self: *MoveJob) void {
        self.freeEventLoopFileState();
        self.allocator.free(self.src_root);
        self.allocator.free(self.dst_root);
        for (self.files) |file| {
            self.allocator.free(file.relative_path);
            if (file.ranges) |ranges| self.allocator.free(ranges);
        }
        if (self.files.len > 0) self.allocator.free(self.files);
        self.freeDirMetadataEntries();
        if (self.error_message) |m| self.allocator.free(m);
        const allocator = self.allocator;
        allocator.destroy(self);
    }

    /// Start a manifest-scoped job on the caller's event loop. The caller
    /// must periodically call `tickOnEventLoop` until the job reaches a
    /// terminal state.
    pub fn startOnEventLoop(
        self: *MoveJob,
        completion_ctx: ?*anyopaque,
        completion_cb: ?CompletionCallback,
    ) !void {
        if (self.files.len == 0) return error.ManifestRequiredForEventLoopMove;
        try self.path_op.roots.validate(self.src_root);
        try self.path_op.roots.validate(self.dst_root);
        const dir_metadata = try buildDirMetadataEntries(self.allocator, self.files);
        errdefer freeDirMetadataSlice(self.allocator, dir_metadata);

        const prev = self.state_atomic.cmpxchgStrong(
            @backingInt(State.created),
            @backingInt(State.running),
            .acq_rel,
            .acquire,
        );
        if (prev != null) return error.AlreadyStarted;

        self.completion_ctx = completion_ctx;
        self.completion_cb = completion_cb;
        self.runner = .event_loop;
        self.recovering = self.split.load(.acquire);
        self.event_stage = .find_at_src;
        self.total_files.store(@intCast(self.files.len), .release);
        self.dir_metadata = dir_metadata;
        var total_bytes: u64 = 0;
        for (self.files) |file| total_bytes += file.length;
        self.total_bytes.store(total_bytes, .release);
    }

    pub fn isEventLoopRunning(self: *MoveJob) bool {
        return self.runner == .event_loop and self.progress().state == .running;
    }

    pub fn hasPendingEventLoopIo(self: *MoveJob) bool {
        return self.runner == .event_loop and self.io_pending;
    }

    pub fn tickOnEventLoop(self: *MoveJob, io: anytype) void {
        if (self.runner != .event_loop) return;
        if (self.progress().state != .running) return;
        self.tickOnEventLoopInternal(io) catch |err| switch (self.event_stage) {
            // All files are at the new place, and safe.
            .stat_dir_metadata, .open_dir_metadata, .fchown_dir_metadata, .fchmod_dir_metadata, .close_dir_metadata => self.skipDirMetadata(err),
            .close_copy_session => {
                log.warn("cannot close copy session", .{ .job_id = self.id, .reason = err });
                self.copy_session_open = false;
                self.event_stage = .done;
            },
            else => if (err == error.MoveCanceled)
                self.beginEventLoopCleanup(io, .canceled)
            else
                self.failEventLoop(io, err),
        };
    }

    fn tickOnEventLoopInternal(self: *MoveJob, io: anytype) !void {
        self.path_op.tick(io);
        if (self.io_result) |result| {
            self.io_result = null;
            try self.handleEventLoopResult(result);
        }
        if (self.progress().state != .running or self.io_pending) return;

        if (self.event_stage == .find_at_src) try self.preflightNextFile();
        if (self.event_stage == .mkdir_next and self.src_path_z == null) {
            try self.prepareCurrentEventLoopFile();
        }

        if (self.progress().state != .running or self.io_pending) return;

        switch (self.event_stage) {
            .idle => {},
            .find_at_src => try self.submitStatFile(io, self.src_path_z.?),
            .find_at_dst => try self.submitStatFile(io, self.dst_path_z.?),
            .mkdir_next => try self.submitMkdir(io),
            .stat_kept_file => try self.submitStatFile(io, self.dst_path_z.?),
            .rename_file => try self.submitRename(io, self.src_path_z.?),
            .stat_src_file => try self.submitStatFile(io, self.src_path_z.?),
            .open_copy_session => try self.submitOpenCopySession(io),
            .open_src => try self.submitOpenSource(io),
            .open_dst => try self.submitOpenDestination(io),
            .copy_chunk => try self.submitCopyChunk(io),
            .size_dst_file => try self.submitSizeDestinationFile(io),
            .fchown_dst_file => try self.submitFchownDestinationFile(io),
            .fchmod_dst_file => try self.submitFchmodDestinationFile(io),
            .fsync_dst_file => try self.submitFsyncDestinationFile(io),
            .close_src_file => try self.submitCloseSourceFile(io),
            .close_dst_file => try self.submitCloseDestinationFile(io),
            .rename_copy => try self.submitRename(io, self.copy_path_z.?),
            .unlink_src_file => try self.submitUnlinkSource(io),
            .open_fsync_dir => try self.submitOpenDirectoryForFsync(io),
            .fsync_dir => try self.submitFsyncDirectory(io),
            .close_dir => try self.submitCloseDirectory(io),
            .stat_dir_metadata => try self.submitStatDirectoryMetadata(io),
            .open_dir_metadata => try self.submitOpenDirectoryMetadata(io),
            .fchown_dir_metadata => try self.submitFchownDirectoryMetadata(io),
            .fchmod_dir_metadata => try self.submitFchmodDirectoryMetadata(io),
            .close_dir_metadata => try self.submitCloseDirectoryMetadata(io),
            .close_copy_session => try self.submitCloseCopySession(io, .done),
            .cleanup_copy_session, .cleanup_src_file, .cleanup_dst_file, .cleanup_dst_path, .cleanup_dir => try self.submitNextCleanupClose(io),
            .finish_file => try self.finishCurrentEventLoopFile(),
            .done => self.completeEventLoop(.succeeded),
        }
    }

    /// Check the entire manifest before moving anything, including paths for
    /// skipped files. Atomic no-replace publishes cover changes after this pass.
    fn preflightNextFile(self: *MoveJob) !void {
        self.freeEventLoopFileState();
        if (self.current_file_index == self.files.len) {
            self.current_file_index = 0;
            self.event_stage = .mkdir_next;
            for (self.files) |file| if (file.missing and file.needed) return error.FilesMissing;
            return;
        }
        if (self.cancel_requested.load(.acquire)) return self.completeEventLoop(.canceled);
        const relative_path = self.files[self.current_file_index].relative_path;
        self.src_path_z = try joinPathZ(self.allocator, self.src_root, relative_path);
        self.dst_path_z = try joinPathZ(self.allocator, self.dst_root, relative_path);
    }

    fn prepareCurrentEventLoopFile(self: *MoveJob) !void {
        self.freeEventLoopFileState();

        if (self.cancel_requested.load(.acquire)) {
            return error.MoveCanceled;
        }

        if (self.current_file_index >= self.files.len) {
            self.freeEventLoopFileState();
            if (self.dir_metadata.len > 0) {
                self.dir_metadata_index = 0;
                self.event_stage = .stat_dir_metadata;
            } else if (self.copy_session_open) {
                self.event_stage = .close_copy_session;
            } else {
                self.event_stage = .done;
                self.completeEventLoop(.succeeded);
            }
            return;
        }

        const file = self.files[self.current_file_index];
        if (file.missing) {
            self.event_stage = .finish_file;
            return;
        }
        self.src_path_z = try joinPathZ(self.allocator, self.src_root, file.relative_path);
        errdefer {
            if (self.src_path_z) |path| self.allocator.free(path);
            self.src_path_z = null;
        }
        self.dst_path_z = try joinPathZ(self.allocator, self.dst_root, file.relative_path);
        errdefer {
            if (self.dst_path_z) |path| self.allocator.free(path);
            self.dst_path_z = null;
        }

        const src_parent = fs.path.dirname(self.src_path_z.?[0..self.src_path_z.?.len]) orelse self.src_root;
        self.src_parent_z = try self.allocator.dupeSentinel(u8, src_parent, 0);
        errdefer {
            if (self.src_parent_z) |path| self.allocator.free(path);
            self.src_parent_z = null;
        }
        const dst_parent = fs.path.dirname(self.dst_path_z.?) orelse self.dst_root;
        self.mkdir_paths = try buildDirectoryPrefixes(self.allocator, dst_parent);
        self.mkdir_index = 0;
        // Never make or sync ancestors above the pinned destination.
        if (self.path_op.roots.entries.len != 0) {
            const match = try self.path_op.roots.match(dst_parent);
            const root_len = dst_parent.len - match.relative_path.len;
            while (self.mkdir_index + 1 < self.mkdir_paths.len and self.mkdir_paths[self.mkdir_index].len + 1 < root_len)
                self.mkdir_index += 1;
        }
        self.copy_offset = 0;
        self.src_file_stat = std.mem.zeroes(linux.Statx);
        self.event_stage = .mkdir_next;
    }

    fn handleEventLoopResult(self: *MoveJob, result: ifc.Result) !void {
        switch (self.event_stage) {
            .find_at_src => {
                const exists = switch (result) {
                    .statx => |r| if (r) |_| true else |err| switch (err) {
                        error.FileNotFound => false,
                        else => return err,
                    },
                    else => return error.UnexpectedMoveJobCompletion,
                };
                self.source_kind = if (!exists) .absent else if (self.statIsRegular()) .regular else .other;
                self.event_stage = .find_at_dst;
            },
            .find_at_dst => {
                const exists = switch (result) {
                    .statx => |r| if (r) |_| true else |err| switch (err) {
                        error.FileNotFound => false,
                        error.NotDir => return error.DestinationParentNotDirectory,
                        else => return err,
                    },
                    else => return error.UnexpectedMoveJobCompletion,
                };
                const file = &self.files[self.current_file_index];
                if (exists) {
                    const belongs_at_dst = self.back or (self.recovering and self.source_kind == .absent);
                    if (!belongs_at_dst or !self.statMatches(file)) return error.DestinationFileExists;
                    file.kept = true;
                    self.split.store(true, .release);
                } else switch (self.source_kind) {
                    .absent => file.missing = true,
                    .regular => {},
                    .other => return error.SourceNotRegularFile,
                }
                self.event_stage = .find_at_src;
                self.current_file_index += 1;
            },
            .mkdir_next => {
                switch (result) {
                    .mkdirat => |r| if (r) |_| {
                        if (self.mkdir_created == null) self.mkdir_created = self.mkdir_index;
                    } else |err| switch (err) {
                        error.PathAlreadyExists => {},
                        error.NotDir => return error.DestinationParentNotDirectory,
                        else => return err,
                    },
                    else => return error.UnexpectedMoveJobCompletion,
                }
                self.mkdir_index += 1;
                if (self.mkdir_index >= self.mkdir_paths.len) {
                    self.event_stage = if (self.files[self.current_file_index].kept) .stat_kept_file else .rename_file;
                }
            },
            .stat_kept_file => {
                const file = &self.files[self.current_file_index];
                switch (result) {
                    .statx => |r| r catch |err| {
                        if (err == error.FileNotFound) file.missing = true;
                        return err;
                    },
                    else => return error.UnexpectedMoveJobCompletion,
                }
                if (!self.statMatches(file)) return error.DestinationFileExists;
                // An earlier attempt may have stopped before directory sync.
                self.startDirectorySync();
            },
            .rename_file => {
                switch (result) {
                    .renameat => |r| r catch |err| switch (err) {
                        error.RenameAcrossMountPoints => {
                            self.event_stage = .stat_src_file;
                            return;
                        },
                        error.PathAlreadyExists, error.IsDir => return error.DestinationFileExists,
                        error.NotDir => return error.DestinationParentNotDirectory,
                        error.FileNotFound => {
                            self.files[self.current_file_index].missing = true;
                            return err;
                        },
                        else => {
                            // Nobody knows whether it happened.
                            if (err == error.InputOutput) self.split.store(true, .release);
                            return err;
                        },
                    },
                    else => return error.UnexpectedMoveJobCompletion,
                }
                const file = self.files[self.current_file_index];
                _ = self.bytes_copied.fetchAdd(file.length, .acq_rel);
                self.used_rename.store(true, .release);
                self.split.store(true, .release);
                self.startDirectorySync();
            },
            .stat_src_file => {
                switch (result) {
                    .statx => |r| r catch |err| {
                        if (err == error.FileNotFound) self.files[self.current_file_index].missing = true;
                        return err;
                    },
                    else => return error.UnexpectedMoveJobCompletion,
                }
                if (!self.statIsRegular()) return error.SourceNotRegularFile;
                const file = &self.files[self.current_file_index];
                if (file.ranges) |ranges| if (holdsMore(self.src_file_stat, ranges, file.length)) {
                    self.allocator.free(ranges);
                    file.ranges = null;
                };
                self.event_stage = if (self.copy_session_open) .open_src else .open_copy_session;
            },
            .open_copy_session => {
                switch (result) {
                    .open_copy_file_session => |r| try r,
                    else => return error.UnexpectedMoveJobCompletion,
                }
                self.copy_session_open = true;
                self.event_stage = .open_src;
            },
            .open_src => {
                switch (result) {
                    .openat => |r| self.src_fd = try r,
                    else => return error.UnexpectedMoveJobCompletion,
                }
                self.event_stage = .open_dst;
            },
            .open_dst => {
                switch (result) {
                    .openat => |r| self.dst_fd = r catch |err| switch (err) {
                        error.PathAlreadyExists => {
                            self.copy_attempt += 1;
                            if (self.copy_attempt >= 1024) return error.NoStagingPathAvailable;
                            self.allocator.free(self.copy_path_z.?);
                            self.copy_path_z = null;
                            return;
                        },
                        error.NotDir => return error.DestinationParentNotDirectory,
                        else => return err,
                    },
                    else => return error.UnexpectedMoveJobCompletion,
                }
                self.owns_staging_path = true;
                self.event_stage = .copy_chunk;
            },
            .copy_chunk => {
                const n = switch (result) {
                    .copy_file_chunk => |r| try r,
                    else => return error.UnexpectedMoveJobCompletion,
                };
                if (n == 0) return error.UnexpectedEndOfFile;
                self.copy_offset += n;
                _ = self.bytes_copied.fetchAdd(n, .acq_rel);
                if (self.copy_offset > self.files[self.current_file_index].length) return error.UnexpectedMoveJobCompletion;
            },
            .size_dst_file => {
                switch (result) {
                    .truncate => |r| try r,
                    else => return error.UnexpectedMoveJobCompletion,
                }
                self.event_stage = .fchown_dst_file;
            },
            .fchown_dst_file => {
                switch (result) {
                    .fchown => |r| try r,
                    else => return error.UnexpectedMoveJobCompletion,
                }
                self.event_stage = .fchmod_dst_file;
            },
            .fchmod_dst_file => {
                switch (result) {
                    .fchmod => |r| try r,
                    else => return error.UnexpectedMoveJobCompletion,
                }
                self.event_stage = .fsync_dst_file;
            },
            .fsync_dst_file => {
                switch (result) {
                    .fsync => |r| try r,
                    else => return error.UnexpectedMoveJobCompletion,
                }
                self.event_stage = .close_src_file;
            },
            .close_src_file => {
                const r = switch (result) {
                    .close => |r| r,
                    else => return error.UnexpectedMoveJobCompletion,
                };
                self.src_fd = -1;
                try r;
                self.event_stage = .close_dst_file;
            },
            .close_dst_file => {
                const r = switch (result) {
                    .close => |r| r,
                    else => return error.UnexpectedMoveJobCompletion,
                };
                self.dst_fd = -1;
                try r;
                self.event_stage = .rename_copy;
            },
            .rename_copy => {
                switch (result) {
                    .renameat => |r| r catch |err| switch (err) {
                        error.PathAlreadyExists, error.IsDir => return error.DestinationFileExists,
                        error.NotDir => return error.DestinationParentNotDirectory,
                        else => {
                            if (err == error.InputOutput) self.split.store(true, .release);
                            return err;
                        },
                    },
                    else => return error.UnexpectedMoveJobCompletion,
                }
                self.owns_staging_path = false;
                self.copy_published = true;
                self.split.store(true, .release);
                self.startDirectorySync();
            },
            .unlink_src_file => {
                switch (result) {
                    .unlinkat => |r| r catch |err| switch (err) {
                        error.FileNotFound => {},
                        else => return err,
                    },
                    else => return error.UnexpectedMoveJobCompletion,
                }
                self.pending_dir_sync = .src_parent;
                self.event_stage = .open_fsync_dir;
            },
            .open_fsync_dir => {
                switch (result) {
                    .openat => |r| self.dir_fd = r catch |err| {
                        // An earlier job emptied it, and someone removed it.
                        if (err != error.FileNotFound or self.pending_dir_sync != .src_parent) return err;
                        self.event_stage = .finish_file;
                        return;
                    },
                    else => return error.UnexpectedMoveJobCompletion,
                }
                self.event_stage = .fsync_dir;
            },
            .fsync_dir => {
                switch (result) {
                    .fsync => |r| try r,
                    else => return error.UnexpectedMoveJobCompletion,
                }
                self.event_stage = .close_dir;
            },
            .close_dir => {
                const r = switch (result) {
                    .close => |r| r,
                    else => return error.UnexpectedMoveJobCompletion,
                };
                self.dir_fd = -1;
                try r;
                self.nextDirectorySync();
            },
            .stat_dir_metadata => {
                switch (result) {
                    .statx => |r| r catch |err| switch (err) {
                        error.FileNotFound => return self.nextDirMetadata(),
                        else => return err,
                    },
                    else => return error.UnexpectedMoveJobCompletion,
                }
                self.event_stage = .open_dir_metadata;
            },
            .open_dir_metadata => {
                switch (result) {
                    .openat => |r| self.currentDirMetadata().fd = try r,
                    else => return error.UnexpectedMoveJobCompletion,
                }
                self.event_stage = .fchown_dir_metadata;
            },
            .fchown_dir_metadata => {
                switch (result) {
                    .fchown => |r| try r,
                    else => return error.UnexpectedMoveJobCompletion,
                }
                self.event_stage = .fchmod_dir_metadata;
            },
            .fchmod_dir_metadata => {
                switch (result) {
                    .fchmod => |r| try r,
                    else => return error.UnexpectedMoveJobCompletion,
                }
                self.event_stage = .close_dir_metadata;
            },
            .close_dir_metadata => {
                const r = switch (result) {
                    .close => |r| r,
                    else => return error.UnexpectedMoveJobCompletion,
                };
                self.currentDirMetadata().fd = -1;
                try r;
                self.nextDirMetadata();
            },
            .close_copy_session => {
                switch (result) {
                    .close_copy_file_session => |r| try r,
                    else => return error.UnexpectedMoveJobCompletion,
                }
                self.copy_session_open = false;
                self.event_stage = .done;
            },
            .cleanup_copy_session => {
                switch (result) {
                    .close_copy_file_session => |r| r catch |err| {
                        self.recordErrorIfNone(err);
                        self.cleanup_terminal = .failed;
                    },
                    else => return error.UnexpectedMoveJobCompletion,
                }
                self.copy_session_open = false;
                self.event_stage = .cleanup_src_file;
            },
            .cleanup_src_file, .cleanup_dst_file, .cleanup_dir => {
                const r = switch (result) {
                    .close => |r| r,
                    else => return error.UnexpectedMoveJobCompletion,
                };
                switch (self.event_stage) {
                    .cleanup_src_file => self.src_fd = -1,
                    .cleanup_dst_file => self.dst_fd = -1,
                    .cleanup_dir => self.dir_fd = -1,
                    else => unreachable,
                }
                r catch |err| {
                    self.recordErrorIfNone(err);
                    self.cleanup_terminal = .failed;
                };
                self.event_stage = switch (self.event_stage) {
                    .cleanup_src_file => .cleanup_dst_file,
                    .cleanup_dst_file => .cleanup_dst_path,
                    .cleanup_dir => .done,
                    else => unreachable,
                };
                if (self.event_stage == .done) {
                    self.completeEventLoop(self.cleanup_terminal);
                }
            },
            .cleanup_dst_path => {
                switch (result) {
                    .unlinkat => |r| r catch |err| switch (err) {
                        error.FileNotFound => {},
                        else => {
                            self.recordErrorIfNone(err);
                            self.cleanup_terminal = .failed;
                        },
                    },
                    else => return error.UnexpectedMoveJobCompletion,
                }
                self.owns_staging_path = false;
                self.event_stage = .cleanup_dir;
            },
            else => return error.UnexpectedMoveJobCompletion,
        }
    }

    /// New directories are durable once their own parents are synced.
    fn startDirectorySync(self: *MoveJob) void {
        self.dst_sync_index = if (self.mkdir_created) |index| index -| 1 else self.mkdir_paths.len - 1;
        self.pending_dir_sync = .dst_parent;
        self.event_stage = .open_fsync_dir;
    }

    fn nextDirectorySync(self: *MoveJob) void {
        if (self.pending_dir_sync == .src_parent) {
            self.event_stage = .finish_file;
            return;
        }
        self.dst_sync_index += 1;
        if (self.dst_sync_index < self.mkdir_paths.len) {
            self.event_stage = .open_fsync_dir;
        } else if (self.copy_published) {
            self.event_stage = .unlink_src_file;
        } else {
            self.pending_dir_sync = .src_parent;
            self.event_stage = .open_fsync_dir;
        }
    }

    fn skipDirMetadata(self: *MoveJob, err: anyerror) void {
        const entry = self.currentDirMetadata();
        log.warn("cannot restore file owner and mode", .{
            .job_id = self.id,
            .path = entry.relative_path,
            .root = self.dst_root,
            .reason = err,
        });
        if (entry.fd >= 0 and self.event_stage != .close_dir_metadata) {
            self.event_stage = .close_dir_metadata;
        } else {
            entry.fd = -1;
            self.nextDirMetadata();
        }
    }

    fn nextDirMetadata(self: *MoveJob) void {
        self.dir_metadata_index += 1;
        if (self.dir_metadata_index >= self.dir_metadata.len) {
            self.freeDirMetadataRuntimePaths();
            self.event_stage = if (self.copy_session_open) .close_copy_session else .done;
        } else {
            self.event_stage = .stat_dir_metadata;
        }
    }

    fn submitMkdir(self: *MoveJob, io: anytype) !void {
        const path = self.mkdir_paths[self.mkdir_index];
        self.io_pending = true;
        self.path_op.submit(io, .{ .mkdirat = .{
            .dir_fd = at_fdcwd,
            .path = path,
            .mode = 0o755,
        } }, &self.io_completion, self, eventLoopCallback) catch |err| {
            self.io_pending = false;
            return err;
        };
    }

    fn submitRename(self: *MoveJob, io: anytype, from: [:0]const u8) !void {
        self.io_pending = true;
        self.path_op.submit(io, .{ .renameat = .{
            .old_dir_fd = at_fdcwd,
            .old_path = from,
            .new_dir_fd = at_fdcwd,
            .new_path = self.dst_path_z.?,
            .flags = ifc.RenameAtOp.no_replace,
        } }, &self.io_completion, self, eventLoopCallback) catch |err| {
            self.io_pending = false;
            return err;
        };
    }

    fn submitOpenSource(self: *MoveJob, io: anytype) !void {
        self.io_pending = true;
        self.path_op.openat(io, .{
            .dir_fd = at_fdcwd,
            .path = self.src_path_z.?,
            .flags = .{ .ACCMODE = .RDONLY, .NOFOLLOW = true },
            .mode = 0,
        }, &self.io_completion, self, eventLoopCallback) catch |err| {
            self.io_pending = false;
            return err;
        };
    }

    fn submitStatFile(self: *MoveJob, io: anytype, path: [:0]const u8) !void {
        self.io_pending = true;
        self.path_op.submit(io, .{ .statx = .{
            .dir_fd = at_fdcwd,
            .path = path,
            .flags = linux.AT.SYMLINK_NOFOLLOW,
            .mask = .{ .TYPE = true, .MODE = true, .UID = true, .GID = true, .BLOCKS = true, .SIZE = true },
            .buf = &self.src_file_stat,
        } }, &self.io_completion, self, eventLoopCallback) catch |err| {
            self.io_pending = false;
            return err;
        };
    }

    fn statIsRegular(self: *const MoveJob) bool {
        return self.src_file_stat.mode & linux.S.IFMT == linux.S.IFREG;
    }

    fn statMatches(self: *const MoveJob, file: *const OwnedFile) bool {
        return self.statIsRegular() and self.src_file_stat.mask.SIZE and self.src_file_stat.size == file.length;
    }

    fn submitOpenCopySession(self: *MoveJob, io: anytype) !void {
        self.io_pending = true;
        io.open_copy_file_session(.{
            .session = &self.copy_session,
        }, &self.io_completion, self, eventLoopCallback) catch |err| {
            self.io_pending = false;
            return err;
        };
    }

    fn submitOpenDestination(self: *MoveJob, io: anytype) !void {
        if (self.copy_path_z == null) {
            const parent = fs.path.dirname(self.dst_path_z.?) orelse self.dst_root;
            self.copy_path_z = try std.fmt.allocPrintSentinel(self.allocator, "{s}/.varuna-move-{x:0>16}-{x}", .{
                parent, std.hash.Wyhash.hash(self.id, self.dst_path_z.?), self.copy_attempt,
            }, 0);
        }
        const mode: posix.mode_t = @intCast(self.src_file_stat.mode & metadata_mode_mask);
        self.io_pending = true;
        self.path_op.openat(io, .{
            .dir_fd = at_fdcwd,
            .path = self.copy_path_z.?,
            .flags = .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true, .NOFOLLOW = true },
            .mode = mode,
        }, &self.io_completion, self, eventLoopCallback) catch |err| {
            self.io_pending = false;
            return err;
        };
    }

    /// Whether the file takes more space than `ranges` can explain. Somebody else
    /// may have written to it, and then all of it must be copied. Extends the
    /// ranges to whole blocks, because a block has no hole.
    fn holdsMore(stat: linux.Statx, ranges: []Range, length: u64) bool {
        if (!stat.mask.BLOCKS) return true;
        const block = @max(stat.blksize, 1);
        var explained: u64 = 0;
        var covered_to: u64 = 0;
        for (ranges) |*range| {
            const start = range.start / block * block;
            const end = std.mem.alignForwardAnyAlign(u64, range.end, block);
            explained += end - @min(@max(start, covered_to), end);
            covered_to = end;
            range.* = .{ .start = start, .end = @min(end, length) };
        }
        return stat.blocks *| 512 > explained;
    }

    /// Go over a hole, and return where the bytes after it end.
    fn nextToCopy(self: *MoveJob, file: OwnedFile) u64 {
        const next: Range = for (file.ranges orelse return file.length) |range| {
            if (range.end > self.copy_offset) break range;
        } else .{ .start = file.length, .end = file.length };
        const start = @max(next.start, self.copy_offset);
        _ = self.bytes_copied.fetchAdd(start - self.copy_offset, .acq_rel);
        self.copy_offset = start;
        return next.end;
    }

    /// There may be a hole at the end.
    fn submitSizeDestinationFile(self: *MoveJob, io: anytype) !void {
        self.io_pending = true;
        io.truncate(.{
            .fd = self.dst_fd,
            .length = self.files[self.current_file_index].length,
        }, &self.io_completion, self, eventLoopCallback) catch |err| {
            self.io_pending = false;
            return err;
        };
    }

    fn submitCopyChunk(self: *MoveJob, io: anytype) !void {
        if (self.cancel_requested.load(.acquire)) {
            self.beginEventLoopCleanup(io, .canceled);
            return;
        }
        const file = self.files[self.current_file_index];
        const end = self.nextToCopy(file);
        if (self.copy_offset >= end) {
            self.event_stage = if (file.ranges == null) .fchown_dst_file else .size_dst_file;
            return;
        }
        const remaining = end - self.copy_offset;
        const chunk: usize = @intCast(@min(remaining, copy_chunk_bytes));
        // Cross-filesystem moves cannot use the same-filesystem reflink
        // wins that make copy_file_range attractive. Stay on io_uring's
        // native splice-backed copy session for now; reconsider
        // copy_file_range on a backend threadpool only if profiling gives
        // a concrete reason.
        self.io_pending = true;
        io.copy_file_chunk(.{
            .session = &self.copy_session,
            .src_fd = self.src_fd,
            .src_offset = self.copy_offset,
            .dst_fd = self.dst_fd,
            .dst_offset = self.copy_offset,
            .len = chunk,
        }, &self.io_completion, self, eventLoopCallback) catch |err| {
            self.io_pending = false;
            return err;
        };
    }

    fn submitFchownDestinationFile(self: *MoveJob, io: anytype) !void {
        self.io_pending = true;
        io.fchown(.{
            .fd = self.dst_fd,
            .uid = self.src_file_stat.uid,
            .gid = self.src_file_stat.gid,
        }, &self.io_completion, self, eventLoopCallback) catch |err| {
            self.io_pending = false;
            return err;
        };
    }

    fn submitFchmodDestinationFile(self: *MoveJob, io: anytype) !void {
        self.io_pending = true;
        io.fchmod(.{
            .fd = self.dst_fd,
            .mode = @intCast(self.src_file_stat.mode & metadata_mode_mask),
        }, &self.io_completion, self, eventLoopCallback) catch |err| {
            self.io_pending = false;
            return err;
        };
    }

    fn submitFsyncDestinationFile(self: *MoveJob, io: anytype) !void {
        self.io_pending = true;
        io.fsync(.{
            .fd = self.dst_fd,
            .datasync = false,
        }, &self.io_completion, self, eventLoopCallback) catch |err| {
            self.io_pending = false;
            return err;
        };
    }

    fn submitCloseSourceFile(self: *MoveJob, io: anytype) !void {
        if (self.src_fd < 0) {
            self.event_stage = .close_dst_file;
            return;
        }
        try self.submitCloseFd(io, self.src_fd);
    }

    fn submitCloseDestinationFile(self: *MoveJob, io: anytype) !void {
        if (self.dst_fd < 0) {
            self.event_stage = .rename_copy;
            return;
        }
        try self.submitCloseFd(io, self.dst_fd);
    }

    fn submitUnlinkSource(self: *MoveJob, io: anytype) !void {
        // From here on the published destination may be the only copy.
        self.split.store(true, .release);
        self.io_pending = true;
        self.path_op.submit(io, .{ .unlinkat = .{
            .dir_fd = at_fdcwd,
            .path = self.src_path_z.?,
            .flags = 0,
        } }, &self.io_completion, self, eventLoopCallback) catch |err| {
            self.io_pending = false;
            return err;
        };
    }

    fn submitOpenDirectoryForFsync(self: *MoveJob, io: anytype) !void {
        const path = switch (self.pending_dir_sync) {
            .dst_parent => self.mkdir_paths[self.dst_sync_index],
            .src_parent => self.src_parent_z.?,
        };
        self.io_pending = true;
        self.path_op.openat(io, .{
            .dir_fd = at_fdcwd,
            .path = path,
            .flags = .{ .ACCMODE = .RDONLY, .DIRECTORY = true },
            .mode = 0,
        }, &self.io_completion, self, eventLoopCallback) catch |err| {
            self.io_pending = false;
            return err;
        };
    }

    fn submitFsyncDirectory(self: *MoveJob, io: anytype) !void {
        self.io_pending = true;
        io.fsync(.{
            .fd = self.dir_fd,
            .datasync = false,
        }, &self.io_completion, self, eventLoopCallback) catch |err| {
            self.io_pending = false;
            return err;
        };
    }

    fn submitCloseDirectory(self: *MoveJob, io: anytype) !void {
        if (self.dir_fd < 0) {
            self.nextDirectorySync();
            return;
        }
        try self.submitCloseFd(io, self.dir_fd);
    }

    fn submitStatDirectoryMetadata(self: *MoveJob, io: anytype) !void {
        if (self.dir_metadata_index >= self.dir_metadata.len) {
            self.event_stage = if (self.copy_session_open) .close_copy_session else .done;
            return;
        }
        const entry = self.currentDirMetadata();
        if (entry.src_path_z == null) {
            entry.src_path_z = try joinPathZ(self.allocator, self.src_root, entry.relative_path);
            errdefer {
                if (entry.src_path_z) |path| self.allocator.free(path);
                entry.src_path_z = null;
            }
            entry.dst_path_z = try joinPathZ(self.allocator, self.dst_root, entry.relative_path);
        }
        self.io_pending = true;
        self.path_op.submit(io, .{ .statx = .{
            .dir_fd = at_fdcwd,
            .path = entry.src_path_z.?,
            .flags = linux.AT.SYMLINK_NOFOLLOW,
            .mask = .{ .TYPE = true, .MODE = true, .UID = true, .GID = true },
            .buf = &entry.stat,
        } }, &self.io_completion, self, eventLoopCallback) catch |err| {
            self.io_pending = false;
            return err;
        };
    }

    fn submitOpenDirectoryMetadata(self: *MoveJob, io: anytype) !void {
        const entry = self.currentDirMetadata();
        self.io_pending = true;
        self.path_op.openat(io, .{
            .dir_fd = at_fdcwd,
            .path = entry.dst_path_z.?,
            .flags = .{ .ACCMODE = .RDONLY, .DIRECTORY = true },
            .mode = 0,
        }, &self.io_completion, self, eventLoopCallback) catch |err| {
            self.io_pending = false;
            return err;
        };
    }

    fn submitFchownDirectoryMetadata(self: *MoveJob, io: anytype) !void {
        const entry = self.currentDirMetadata();
        self.io_pending = true;
        io.fchown(.{
            .fd = entry.fd,
            .uid = entry.stat.uid,
            .gid = entry.stat.gid,
        }, &self.io_completion, self, eventLoopCallback) catch |err| {
            self.io_pending = false;
            return err;
        };
    }

    fn submitFchmodDirectoryMetadata(self: *MoveJob, io: anytype) !void {
        const entry = self.currentDirMetadata();
        self.io_pending = true;
        io.fchmod(.{
            .fd = entry.fd,
            .mode = @intCast(entry.stat.mode & metadata_mode_mask),
        }, &self.io_completion, self, eventLoopCallback) catch |err| {
            self.io_pending = false;
            return err;
        };
    }

    fn submitCloseDirectoryMetadata(self: *MoveJob, io: anytype) !void {
        const entry = self.currentDirMetadata();
        if (entry.fd < 0) {
            self.dir_metadata_index += 1;
            self.event_stage = .stat_dir_metadata;
            return;
        }
        self.io_pending = true;
        io.close(.{
            .fd = entry.fd,
        }, &self.io_completion, self, eventLoopCallback) catch |err| {
            self.io_pending = false;
            return err;
        };
    }

    fn submitCloseCopySession(self: *MoveJob, io: anytype, next: EventStage) !void {
        _ = next;
        if (!self.copy_session_open) {
            self.event_stage = .done;
            return;
        }
        self.io_pending = true;
        io.close_copy_file_session(.{
            .session = &self.copy_session,
        }, &self.io_completion, self, eventLoopCallback) catch |err| {
            self.io_pending = false;
            return err;
        };
    }

    fn submitCloseFd(self: *MoveJob, io: anytype, fd: posix.fd_t) !void {
        self.io_pending = true;
        io.close(.{
            .fd = fd,
        }, &self.io_completion, self, eventLoopCallback) catch |err| {
            self.io_pending = false;
            return err;
        };
    }

    fn submitNextCleanupClose(self: *MoveJob, io: anytype) !void {
        while (true) {
            switch (self.event_stage) {
                .cleanup_copy_session => {
                    if (self.copy_session_open) {
                        self.io_pending = true;
                        io.close_copy_file_session(.{
                            .session = &self.copy_session,
                        }, &self.io_completion, self, eventLoopCallback) catch |err| {
                            self.io_pending = false;
                            return err;
                        };
                        return;
                    }
                    self.event_stage = .cleanup_src_file;
                },
                .cleanup_src_file => {
                    if (self.src_fd >= 0) return self.submitCloseFd(io, self.src_fd);
                    self.event_stage = .cleanup_dst_file;
                },
                .cleanup_dst_file => {
                    if (self.dst_fd >= 0) return self.submitCloseFd(io, self.dst_fd);
                    self.event_stage = .cleanup_dst_path;
                },
                .cleanup_dst_path => {
                    const unfinished = if (self.owns_staging_path) self.copy_path_z else null;
                    if (unfinished) |path| {
                        self.io_pending = true;
                        self.path_op.submit(io, .{ .unlinkat = .{
                            .dir_fd = at_fdcwd,
                            .path = path,
                            .flags = 0,
                        } }, &self.io_completion, self, eventLoopCallback) catch |err| {
                            self.io_pending = false;
                            return err;
                        };
                        return;
                    }
                    self.event_stage = .cleanup_dir;
                },
                .cleanup_dir => {
                    if (self.dir_fd >= 0) return self.submitCloseFd(io, self.dir_fd);
                    self.completeEventLoop(self.cleanup_terminal);
                    return;
                },
                else => unreachable,
            }
        }
    }

    fn finishCurrentEventLoopFile(self: *MoveJob) !void {
        _ = self.files_done.fetchAdd(1, .acq_rel);
        self.current_file_index += 1;
        self.freeEventLoopFileState();
        if (self.cancel_requested.load(.acquire)) return error.MoveCanceled;
        self.event_stage = .mkdir_next;
    }

    fn completeEventLoop(self: *MoveJob, terminal: State) void {
        self.freeEventLoopFileState();
        self.event_stage = .done;
        self.state_atomic.store(@backingInt(terminal), .release);
        if (self.completion_cb) |cb| cb(self.completion_ctx, self.id, terminal);
    }

    fn failEventLoop(self: *MoveJob, io: anytype, err: anyerror) void {
        if (err == error.DestinationFileExists or err == error.DestinationParentNotDirectory)
            self.collision.store(true, .release);
        self.recordError(err);
        self.beginEventLoopCleanup(io, .failed);
    }

    fn beginEventLoopCleanup(self: *MoveJob, io: anytype, terminal: State) void {
        self.cleanup_terminal = terminal;
        self.event_stage = .cleanup_copy_session;
        self.submitNextCleanupClose(io) catch |err| {
            self.recordErrorIfNone(err);
            self.copy_session_open = false;
            self.src_fd = -1;
            self.dst_fd = -1;
            self.dir_fd = -1;
            self.completeEventLoop(.failed);
        };
    }

    fn freeEventLoopFileState(self: *MoveJob) void {
        assert(self.src_fd < 0);
        assert(self.dst_fd < 0);
        assert(self.dir_fd < 0);
        for (self.mkdir_paths) |path| self.allocator.free(path);
        if (self.mkdir_paths.len > 0) self.allocator.free(self.mkdir_paths);
        self.mkdir_paths = &.{};
        self.mkdir_index = 0;
        if (self.src_path_z) |path| self.allocator.free(path);
        if (self.dst_path_z) |path| self.allocator.free(path);
        if (self.src_parent_z) |path| self.allocator.free(path);
        if (self.copy_path_z) |path| self.allocator.free(path);
        self.src_path_z = null;
        self.dst_path_z = null;
        self.src_parent_z = null;
        self.copy_path_z = null;
        self.copy_offset = 0;
        self.copy_attempt = 0;
        self.source_kind = .absent;
        self.mkdir_created = null;
        self.owns_staging_path = false;
        self.copy_published = false;
    }

    pub fn destinationCollision(self: *const MoveJob) bool {
        return self.collision.load(.acquire);
    }

    pub fn refuseOwnership(self: *MoveJob, reason: anyerror) void {
        std.debug.assert(self.progress().state == .created);
        self.recordErrorIfNone(reason);
        self.collision.store(true, .release);
        self.completeEventLoop(.failed);
    }

    fn eventLoopCallback(
        userdata: ?*anyopaque,
        _: *ifc.Completion,
        result: ifc.Result,
    ) ifc.CallbackAction {
        const self: *MoveJob = @ptrCast(@alignCast(userdata.?));
        self.io_pending = false;
        self.io_result = result;
        return .disarm;
    }

    /// Request cancellation. Idempotent. The event-loop state machine
    /// observes this between files and after each copy chunk.
    /// The caller polls `progress()` for the final state.
    pub fn requestCancel(self: *MoveJob) void {
        self.cancel_requested.store(true, .release);
    }

    /// Snapshot the job's current progress. Race-free: every field is
    /// atomic, the state enum is a single-byte atomic, and the error
    /// message — when present — is read under the error mutex.
    pub fn progress(self: *MoveJob) Progress {
        const state_byte = self.state_atomic.load(.acquire);
        const state: State = @fromBackingInt(@intCast(state_byte));
        var msg: ?[]const u8 = null;
        if (state == .failed) {
            self.error_mutex.lock();
            defer self.error_mutex.unlock();
            msg = self.error_message;
        }
        return .{
            .state = state,
            .bytes_copied = self.bytes_copied.load(.acquire),
            .total_bytes = self.total_bytes.load(.acquire),
            .files_done = self.files_done.load(.acquire),
            .total_files = self.total_files.load(.acquire),
            .used_rename = self.used_rename.load(.acquire),
            .error_message = msg,
        };
    }

    fn recordError(self: *MoveJob, err: anyerror) void {
        self.error_mutex.lock();
        defer self.error_mutex.unlock();
        if (self.error_message) |m| self.allocator.free(m);
        if (self.dst_path_z) |path| switch (err) {
            error.DestinationFileExists => {
                self.error_message = std.fmt.allocPrint(self.allocator, "destination already exists at {s}", .{path}) catch null;
                return;
            },
            error.DestinationParentNotDirectory => {
                self.error_message = std.fmt.allocPrint(self.allocator, "a parent of {s} is not a directory", .{path}) catch null;
                return;
            },
            else => {},
        };
        self.error_message = std.fmt.allocPrint(
            self.allocator,
            "{s}",
            .{@errorName(err)},
        ) catch null;
    }

    fn recordErrorIfNone(self: *MoveJob, err: anyerror) void {
        self.error_mutex.lock();
        defer self.error_mutex.unlock();
        if (self.error_message != null) return;
        self.error_message = std.fmt.allocPrint(
            self.allocator,
            "{s}",
            .{@errorName(err)},
        ) catch null;
    }

    fn currentDirMetadata(self: *MoveJob) *DirMetadataEntry {
        assert(self.dir_metadata_index < self.dir_metadata.len);
        return &self.dir_metadata[self.dir_metadata_index];
    }

    fn freeDirMetadataRuntimePaths(self: *MoveJob) void {
        for (self.dir_metadata) |*entry| {
            if (entry.src_path_z) |path| self.allocator.free(path);
            if (entry.dst_path_z) |path| self.allocator.free(path);
            entry.src_path_z = null;
            entry.dst_path_z = null;
        }
    }

    fn freeDirMetadataEntries(self: *MoveJob) void {
        freeDirMetadataSlice(self.allocator, self.dir_metadata);
        self.dir_metadata = &.{};
        self.dir_metadata_index = 0;
    }
};

// ── Helpers ───────────────────────────────────────────────

fn joinPathZ(allocator: std.mem.Allocator, root: []const u8, relative_path: []const u8) ![:0]u8 {
    const joined = try fs.path.join(allocator, &.{ root, relative_path });
    defer allocator.free(joined);
    return try allocator.dupeSentinel(u8, joined, 0);
}

fn buildDirectoryPrefixes(allocator: std.mem.Allocator, directory_path: []const u8) ![][:0]u8 {
    var paths = std.ArrayListUnmanaged([:0]u8).empty;
    errdefer {
        for (paths.items) |path| allocator.free(path);
        paths.deinit(allocator);
    }

    if (directory_path.len == 0) return &.{};

    var cursor: usize = if (directory_path[0] == fs.path.sep) 1 else 0;
    while (cursor < directory_path.len) : (cursor += 1) {
        if (directory_path[cursor] == fs.path.sep) {
            if (cursor > 0) {
                try paths.append(allocator, try allocator.dupeSentinel(u8, directory_path[0..cursor], 0));
            }
        }
    }
    try paths.append(allocator, try allocator.dupeSentinel(u8, directory_path, 0));
    return try paths.toOwnedSlice(allocator);
}

fn buildDirMetadataEntries(allocator: std.mem.Allocator, files: []const MoveJob.OwnedFile) ![]MoveJob.DirMetadataEntry {
    var entries = std.ArrayListUnmanaged(MoveJob.DirMetadataEntry).empty;
    errdefer freeDirMetadataSlice(allocator, entries.items);

    for (files) |file| {
        const parent = fs.path.dirname(file.relative_path) orelse continue;
        if (parent.len == 0) continue;

        var cursor: usize = 0;
        while (cursor < parent.len) : (cursor += 1) {
            if (parent[cursor] == fs.path.sep) {
                if (cursor > 0) try appendDirMetadataEntry(allocator, &entries, parent[0..cursor]);
            }
        }
        try appendDirMetadataEntry(allocator, &entries, parent);
    }

    std.sort.heap(MoveJob.DirMetadataEntry, entries.items, {}, struct {
        fn lessThan(_: void, a: MoveJob.DirMetadataEntry, b: MoveJob.DirMetadataEntry) bool {
            return pathDepth(a.relative_path) > pathDepth(b.relative_path);
        }
    }.lessThan);

    return try entries.toOwnedSlice(allocator);
}

fn appendDirMetadataEntry(
    allocator: std.mem.Allocator,
    entries: *std.ArrayListUnmanaged(MoveJob.DirMetadataEntry),
    relative_path: []const u8,
) !void {
    for (entries.items) |entry| {
        if (std.mem.eql(u8, entry.relative_path, relative_path)) return;
    }
    try entries.append(allocator, .{
        .relative_path = try allocator.dupe(u8, relative_path),
    });
}

fn pathDepth(path: []const u8) usize {
    if (path.len == 0) return 0;
    var depth: usize = 1;
    for (path) |ch| {
        if (ch == fs.path.sep) depth += 1;
    }
    return depth;
}

fn freeDirMetadataSlice(allocator: std.mem.Allocator, entries: []MoveJob.DirMetadataEntry) void {
    for (entries) |*entry| {
        allocator.free(entry.relative_path);
        if (entry.src_path_z) |path| allocator.free(path);
        if (entry.dst_path_z) |path| allocator.free(path);
    }
    if (entries.len > 0) allocator.free(entries);
}

// ── Tests ─────────────────────────────────────────────────

const testing = std.testing;
const backend = @import("../io/backend.zig");
const RealIO = backend.RealIO;
const SimIO = @import("../io/sim_io.zig").SimIO;
const Completion = ifc.Completion;
const Result = ifc.Result;
const CallbackAction = ifc.CallbackAction;

fn expectEventLoopEventuallyState(job: *MoveJob, io: *RealIO, want: State, timeout_ms: u32) !void {
    var elapsed: u32 = 0;
    while (elapsed < timeout_ms) : (elapsed += 5) {
        job.tickOnEventLoop(io);
        if (job.progress().state == want) return;
        if (job.io_pending) {
            try io.tick(1);
        } else {
            thread.sleep(5 * std.time.ns_per_ms);
        }
    }
    return error.TimedOutWaitingForJobState;
}

fn expectSimEventLoopEventuallyState(job: *MoveJob, io: *SimIO, want: State, max_ticks: u32) !void {
    var ticks: u32 = 0;
    while (ticks < max_ticks) : (ticks += 1) {
        job.tickOnEventLoop(io);
        if (job.progress().state == want) return;
        try io.tick(1);
    }
    return error.TimedOutWaitingForJobState;
}

const SimCtx = struct {
    calls: u32 = 0,
    result: ?Result = null,
};

fn simCallback(userdata: ?*anyopaque, _: *Completion, result: Result) CallbackAction {
    const ctx: *SimCtx = @ptrCast(@alignCast(userdata.?));
    ctx.calls += 1;
    ctx.result = result;
    return .disarm;
}

fn simMkdir(io: *SimIO, path: [:0]const u8) !void {
    var c = Completion{};
    var ctx = SimCtx{};
    try io.mkdirat(.{ .dir_fd = MoveJob.at_fdcwd, .path = path, .mode = 0o755 }, &c, &ctx, simCallback);
    try io.tick(1);
    try testing.expectEqual(@as(u32, 1), ctx.calls);
    return switch (ctx.result.?) {
        .mkdirat => |r| try r,
        else => error.UnexpectedMoveJobCompletion,
    };
}

fn simOpen(io: *SimIO, path: [:0]const u8, flags: posix.O, mode: posix.mode_t) !posix.fd_t {
    var c = Completion{};
    var ctx = SimCtx{};
    try io.openat(.{ .dir_fd = MoveJob.at_fdcwd, .path = path, .flags = flags, .mode = mode }, &c, &ctx, simCallback);
    try io.tick(1);
    try testing.expectEqual(@as(u32, 1), ctx.calls);
    return switch (ctx.result.?) {
        .openat => |r| try r,
        else => error.UnexpectedMoveJobCompletion,
    };
}

fn simWrite(io: *SimIO, fd: posix.fd_t, offset: u64, bytes: []const u8) anyerror!void {
    var c = Completion{};
    var ctx = SimCtx{};
    try io.write(.{ .fd = fd, .buf = bytes, .offset = offset }, &c, &ctx, simCallback);
    try io.tick(1);
    try testing.expectEqual(@as(u32, 1), ctx.calls);
    switch (ctx.result.?) {
        .write => |r| {
            // A write may be short.
            const written = try r;
            if (written < bytes.len) try simWrite(io, fd, offset + written, bytes[written..]);
        },
        else => return error.UnexpectedMoveJobCompletion,
    }
}

fn simRead(io: *SimIO, fd: posix.fd_t, offset: u64, buf: []u8) !usize {
    var c = Completion{};
    var ctx = SimCtx{};
    try io.read(.{ .fd = fd, .buf = buf, .offset = offset }, &c, &ctx, simCallback);
    try io.tick(1);
    try testing.expectEqual(@as(u32, 1), ctx.calls);
    return switch (ctx.result.?) {
        .read => |r| try r,
        else => error.UnexpectedMoveJobCompletion,
    };
}

fn simFsync(io: *SimIO, fd: posix.fd_t) !void {
    var c = Completion{};
    var ctx = SimCtx{};
    try io.fsync(.{ .fd = fd, .datasync = false }, &c, &ctx, simCallback);
    try io.tick(1);
    try testing.expectEqual(@as(u32, 1), ctx.calls);
    return switch (ctx.result.?) {
        .fsync => |r| try r,
        else => error.UnexpectedMoveJobCompletion,
    };
}

fn simClose(io: *SimIO, fd: posix.fd_t) !void {
    var c = Completion{};
    var ctx = SimCtx{};
    try io.close(.{ .fd = fd }, &c, &ctx, simCallback);
    try io.tick(1);
    try testing.expectEqual(@as(u32, 1), ctx.calls);
    return switch (ctx.result.?) {
        .close => |r| try r,
        else => error.UnexpectedMoveJobCompletion,
    };
}

fn simFchmod(io: *SimIO, fd: posix.fd_t, mode: posix.mode_t) !void {
    var c = Completion{};
    var ctx = SimCtx{};
    try io.fchmod(.{ .fd = fd, .mode = mode }, &c, &ctx, simCallback);
    try io.tick(1);
    try testing.expectEqual(@as(u32, 1), ctx.calls);
    return switch (ctx.result.?) {
        .fchmod => |r| try r,
        else => error.UnexpectedMoveJobCompletion,
    };
}

fn simFchown(io: *SimIO, fd: posix.fd_t, uid: u32, gid: u32) !void {
    var c = Completion{};
    var ctx = SimCtx{};
    try io.fchown(.{ .fd = fd, .uid = uid, .gid = gid }, &c, &ctx, simCallback);
    try io.tick(1);
    try testing.expectEqual(@as(u32, 1), ctx.calls);
    return switch (ctx.result.?) {
        .fchown => |r| try r,
        else => error.UnexpectedMoveJobCompletion,
    };
}

fn simSetMetadata(io: *SimIO, path: [:0]const u8, flags: posix.O, uid: u32, gid: u32, mode: posix.mode_t) !void {
    const fd = try simOpen(io, path, flags, 0);
    try simFchown(io, fd, uid, gid);
    try simFchmod(io, fd, mode);
    try simClose(io, fd);
}

fn simStatPath(io: *SimIO, path: [:0]const u8) !linux.Statx {
    var stat_buf: linux.Statx = undefined;
    var c = Completion{};
    var ctx = SimCtx{};
    try io.statx(.{
        .dir_fd = MoveJob.at_fdcwd,
        .path = path,
        .flags = linux.AT.SYMLINK_NOFOLLOW,
        .mask = linux.STATX.BASIC_STATS,
        .buf = &stat_buf,
    }, &c, &ctx, simCallback);
    try io.tick(1);
    try testing.expectEqual(@as(u32, 1), ctx.calls);
    switch (ctx.result.?) {
        .statx => |r| try r,
        else => return error.UnexpectedMoveJobCompletion,
    }
    return stat_buf;
}

fn simSeedFile(io: *SimIO, path: [:0]const u8, bytes: []const u8) !void {
    const fd = try simOpen(io, path, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o644);
    try simWrite(io, fd, 0, bytes);
    try simFsync(io, fd);
    try simClose(io, fd);
}

fn simReadPath(io: *SimIO, path: [:0]const u8, buf: []u8) !usize {
    const fd = try simOpen(io, path, .{ .ACCMODE = .RDONLY }, 0);
    var n: usize = 0;
    while (n < buf.len) {
        const got = try simRead(io, fd, n, buf[n..]);
        if (got == 0) break;
        n += got;
    }
    try simClose(io, fd);
    return n;
}

const CountingIO = struct {
    submitted: u32 = 0,
    mkdirat_submitted: u32 = 0,
    open_copy_file_session_submitted: u32 = 0,
    copy_file_chunk_submitted: u32 = 0,
    close_copy_file_session_submitted: u32 = 0,
    fchown_submitted: u32 = 0,
    fchmod_submitted: u32 = 0,
    close_submitted: u32 = 0,
    last_close_fd: posix.fd_t = -1,

    fn arm(self: *CountingIO, c: *Completion, op: ifc.Operation, ud: ?*anyopaque, cb: ifc.Callback) !void {
        self.submitted += 1;
        c.arm(op, ud, cb);
    }

    pub fn mkdirat(self: *CountingIO, op: ifc.MkdirAtOp, c: *Completion, ud: ?*anyopaque, cb: ifc.Callback) !void {
        self.mkdirat_submitted += 1;
        try self.arm(c, .{ .mkdirat = op }, ud, cb);
    }

    pub fn renameat(self: *CountingIO, op: ifc.RenameAtOp, c: *Completion, ud: ?*anyopaque, cb: ifc.Callback) !void {
        try self.arm(c, .{ .renameat = op }, ud, cb);
    }

    pub fn openat(self: *CountingIO, op: ifc.OpenAtOp, c: *Completion, ud: ?*anyopaque, cb: ifc.Callback) !void {
        try self.arm(c, .{ .openat = op }, ud, cb);
    }

    pub fn statx(self: *CountingIO, op: ifc.StatxOp, c: *Completion, ud: ?*anyopaque, cb: ifc.Callback) !void {
        op.buf.* = std.mem.zeroes(linux.Statx);
        op.buf.mode = linux.S.IFREG | 0o640;
        op.buf.uid = 1000;
        op.buf.gid = 1001;
        try self.arm(c, .{ .statx = op }, ud, cb);
    }

    pub fn open_copy_file_session(self: *CountingIO, op: ifc.OpenCopyFileSessionOp, c: *Completion, ud: ?*anyopaque, cb: ifc.Callback) !void {
        self.open_copy_file_session_submitted += 1;
        try self.arm(c, .{ .open_copy_file_session = op }, ud, cb);
    }

    pub fn copy_file_chunk(self: *CountingIO, op: ifc.CopyFileChunkOp, c: *Completion, ud: ?*anyopaque, cb: ifc.Callback) !void {
        self.copy_file_chunk_submitted += 1;
        try self.arm(c, .{ .copy_file_chunk = op }, ud, cb);
    }

    pub fn close_copy_file_session(self: *CountingIO, op: ifc.CloseCopyFileSessionOp, c: *Completion, ud: ?*anyopaque, cb: ifc.Callback) !void {
        self.close_copy_file_session_submitted += 1;
        try self.arm(c, .{ .close_copy_file_session = op }, ud, cb);
    }

    pub fn truncate(self: *CountingIO, op: ifc.TruncateOp, c: *Completion, ud: ?*anyopaque, cb: ifc.Callback) !void {
        try self.arm(c, .{ .truncate = op }, ud, cb);
    }

    pub fn fchown(self: *CountingIO, op: ifc.FchownOp, c: *Completion, ud: ?*anyopaque, cb: ifc.Callback) !void {
        self.fchown_submitted += 1;
        try self.arm(c, .{ .fchown = op }, ud, cb);
    }

    pub fn fchmod(self: *CountingIO, op: ifc.FchmodOp, c: *Completion, ud: ?*anyopaque, cb: ifc.Callback) !void {
        self.fchmod_submitted += 1;
        try self.arm(c, .{ .fchmod = op }, ud, cb);
    }

    pub fn fsync(self: *CountingIO, op: ifc.FsyncOp, c: *Completion, ud: ?*anyopaque, cb: ifc.Callback) !void {
        try self.arm(c, .{ .fsync = op }, ud, cb);
    }

    pub fn unlinkat(self: *CountingIO, op: ifc.UnlinkAtOp, c: *Completion, ud: ?*anyopaque, cb: ifc.Callback) !void {
        try self.arm(c, .{ .unlinkat = op }, ud, cb);
    }

    pub fn close(self: *CountingIO, op: ifc.CloseOp, c: *Completion, ud: ?*anyopaque, cb: ifc.Callback) !void {
        self.close_submitted += 1;
        self.last_close_fd = op.fd;
        try self.arm(c, .{ .close = op }, ud, cb);
    }

    pub fn closeSocket(_: *CountingIO, _: posix.fd_t) void {}
};

test "MoveJob: EXDEV fallback submits semantic copy session and chunk op" {
    var files = [_]MoveJob.File{.{ .relative_path = "piece.bin", .length = 7 }};
    var job = try MoveJob.createForFiles(testing.allocator, 15, "/src", "/dst", &files);
    defer {
        job.io_pending = false;
        job.src_fd = -1;
        job.dst_fd = -1;
        job.destroy();
    }
    try job.startOnEventLoop(null, null);

    var io = CountingIO{};
    job.tickOnEventLoop(&io);
    job.src_file_stat.mode = linux.S.IFREG;
    job.io_pending = false;
    job.io_result = .{ .statx = {} };
    job.tickOnEventLoop(&io);
    job.io_pending = false;
    job.io_result = .{ .statx = error.FileNotFound };
    job.tickOnEventLoop(&io);
    try testing.expectEqual(@as(u32, 1), io.mkdirat_submitted);

    job.io_pending = false;
    job.io_result = .{ .mkdirat = {} };
    job.tickOnEventLoop(&io);

    job.io_pending = false;
    job.io_result = .{ .renameat = error.RenameAcrossMountPoints };
    job.tickOnEventLoop(&io);

    job.io_pending = false;
    job.io_result = .{ .statx = {} };
    job.src_file_stat.mode = linux.S.IFREG;
    job.tickOnEventLoop(&io);

    job.io_pending = false;
    job.io_result = .{ .open_copy_file_session = {} };
    job.tickOnEventLoop(&io);

    job.io_pending = false;
    job.io_result = .{ .openat = @as(posix.fd_t, 10) };
    job.tickOnEventLoop(&io);

    job.io_pending = false;
    job.io_result = .{ .openat = @as(posix.fd_t, 11) };
    job.tickOnEventLoop(&io);

    try testing.expectEqual(@as(u32, 1), io.open_copy_file_session_submitted);
    try testing.expectEqual(@as(u32, 1), io.copy_file_chunk_submitted);
}

test "MoveJob: requestCancel before event-loop start has no effect on a fresh job" {
    var tmp = fs.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.makeDir("src");

    var src_buf: [4096]u8 = undefined;
    var root_buf: [4096]u8 = undefined;
    const src_abs = try tmp.dir.realpath("src", &src_buf);
    const tmp_root = try tmp.dir.realpath(".", &root_buf);
    const dst_abs = try std.fmt.allocPrint(testing.allocator, "{s}/dst", .{tmp_root});
    defer testing.allocator.free(dst_abs);

    var job = try MoveJob.create(testing.allocator, 5, src_abs, dst_abs);
    defer job.destroy();
    job.requestCancel();
    // Without startOnEventLoop, state stays `.created`.
    try testing.expectEqual(State.created, job.progress().state);
}

test "MoveJob: event-loop manifest move relocates one file without sibling damage" {
    var io = backend.initWithCapacity(testing.allocator, 32) catch return error.SkipZigTest;
    defer io.deinit();

    var tmp = fs.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.makePath("src/torrent/sub");
    {
        const f = try tmp.dir.createFile("src/torrent/sub/piece.bin", .{});
        defer f.close();
        try f.writeAll("payload");
    }
    {
        const f = try tmp.dir.createFile("src/unrelated.bin", .{});
        defer f.close();
        try f.writeAll("keep");
    }

    var src_buf: [4096]u8 = undefined;
    var root_buf: [4096]u8 = undefined;
    const src_abs = try tmp.dir.realpath("src", &src_buf);
    const tmp_root = try tmp.dir.realpath(".", &root_buf);
    const dst_abs = try std.fmt.allocPrint(testing.allocator, "{s}/dst", .{tmp_root});
    defer testing.allocator.free(dst_abs);

    var files = [_]MoveJob.File{.{
        .relative_path = "torrent/sub/piece.bin",
        .length = 7,
    }};
    var job = try MoveJob.createForFiles(testing.allocator, 9, src_abs, dst_abs, &files);
    defer job.destroy();

    try job.startOnEventLoop(null, null);
    try expectEventLoopEventuallyState(job, &io, .succeeded, 5000);

    const p = job.progress();
    try testing.expectEqual(State.succeeded, p.state);
    try testing.expectEqual(@as(u32, 1), p.files_done);
    try testing.expectEqual(@as(u64, 7), p.bytes_copied);

    const moved = try tmp.dir.openFile("dst/torrent/sub/piece.bin", .{});
    defer @constCast(&moved).close();
    var moved_buf: [16]u8 = undefined;
    const moved_n = try moved.readAll(&moved_buf);
    try testing.expectEqualStrings("payload", moved_buf[0..moved_n]);

    const sibling = try tmp.dir.openFile("src/unrelated.bin", .{});
    defer @constCast(&sibling).close();
    var sibling_buf: [16]u8 = undefined;
    const sibling_n = try sibling.readAll(&sibling_buf);
    try testing.expectEqualStrings("keep", sibling_buf[0..sibling_n]);

    try testing.expectError(error.FileNotFound, tmp.dir.openFile("src/torrent/sub/piece.bin", .{}));
}

test "MoveJob: event-loop EXDEV copy fallback copies bytes and fsyncs destination in SimIO" {
    var io = try SimIO.init(testing.allocator, .{
        .faults = .{ .renameat_exdev_probability = 1.0 },
    });
    defer io.deinit();

    try simMkdir(&io, "/src");
    try simMkdir(&io, "/src/torrent");
    try simSeedFile(&io, "/src/torrent/piece.bin", "payload");

    var files = [_]MoveJob.File{.{
        .relative_path = "torrent/piece.bin",
        .length = 7,
    }};
    var job = try MoveJob.createForFiles(testing.allocator, 10, "/src", "/dst", &files);
    defer job.destroy();

    try job.startOnEventLoop(null, null);
    try expectSimEventLoopEventuallyState(job, &io, .succeeded, 200);

    const p = job.progress();
    try testing.expectEqual(State.succeeded, p.state);
    try testing.expectEqual(@as(u64, 7), p.bytes_copied);
    try testing.expectEqual(@as(u32, 1), p.files_done);
    try testing.expect(!p.used_rename);

    io.crash();

    var dst_buf: [16]u8 = undefined;
    const dst_n = try simReadPath(&io, "/dst/torrent/piece.bin", &dst_buf);
    try testing.expectEqualStrings("payload", dst_buf[0..dst_n]);
    try testing.expectError(error.FileNotFound, simOpen(&io, "/src/torrent/piece.bin", .{ .ACCMODE = .RDONLY }, 0));
}

test "MoveJob: EXDEV fallback preserves ownership and permission metadata in SimIO" {
    var io = try SimIO.init(testing.allocator, .{
        .faults = .{ .renameat_exdev_probability = 1.0 },
    });
    defer io.deinit();

    try simMkdir(&io, "/src");
    try simMkdir(&io, "/src/torrent");
    try simSetMetadata(&io, "/src/torrent", .{ .ACCMODE = .RDONLY, .DIRECTORY = true }, 2000, 2001, 0o2750);
    try simSeedFile(&io, "/src/torrent/piece.bin", "payload");
    try simSetMetadata(&io, "/src/torrent/piece.bin", .{ .ACCMODE = .RDONLY }, 1000, 1001, 0o4750);

    var files = [_]MoveJob.File{.{
        .relative_path = "torrent/piece.bin",
        .length = 7,
    }};
    var job = try MoveJob.createForFiles(testing.allocator, 16, "/src", "/dst", &files);
    defer job.destroy();

    try job.startOnEventLoop(null, null);
    try expectSimEventLoopEventuallyState(job, &io, .succeeded, 200);

    const file_stat = try simStatPath(&io, "/dst/torrent/piece.bin");
    try testing.expectEqual(@as(u32, 1000), file_stat.uid);
    try testing.expectEqual(@as(u32, 1001), file_stat.gid);
    try testing.expectEqual(@as(u16, 0o4750), @as(u16, @intCast(file_stat.mode & 0o7777)));

    const dir_stat = try simStatPath(&io, "/dst/torrent");
    try testing.expectEqual(@as(u32, 2000), dir_stat.uid);
    try testing.expectEqual(@as(u32, 2001), dir_stat.gid);
    try testing.expectEqual(@as(u16, 0o2750), @as(u16, @intCast(dir_stat.mode & 0o7777)));
}

test "MoveJob: event-loop copy fallback removes destination when copy fails" {
    var io = try SimIO.init(testing.allocator, .{
        .faults = .{
            .renameat_exdev_probability = 1.0,
            .copy_file_chunk_error_probability = 1.0,
        },
    });
    defer io.deinit();

    try simMkdir(&io, "/src");
    try simMkdir(&io, "/src/torrent");
    try simSeedFile(&io, "/src/torrent/piece.bin", "payload");

    var files = [_]MoveJob.File{.{
        .relative_path = "torrent/piece.bin",
        .length = 7,
    }};
    var job = try MoveJob.createForFiles(testing.allocator, 18, "/src", "/dst", &files);
    defer job.destroy();

    try job.startOnEventLoop(null, null);
    try expectSimEventLoopEventuallyState(job, &io, .failed, 200);

    var src_buf: [16]u8 = undefined;
    const src_n = try simReadPath(&io, "/src/torrent/piece.bin", &src_buf);
    try testing.expectEqualStrings("payload", src_buf[0..src_n]);
    try testing.expectError(error.FileNotFound, simOpen(&io, "/dst/torrent/piece.bin", .{ .ACCMODE = .RDONLY }, 0));
}

test "MoveJob: event-loop copy fallback keeps source when destination fsync fails" {
    var io = try SimIO.init(testing.allocator, .{
        .faults = .{ .renameat_exdev_probability = 1.0 },
    });
    defer io.deinit();

    try simMkdir(&io, "/src");
    try simMkdir(&io, "/src/torrent");
    try simSeedFile(&io, "/src/torrent/piece.bin", "payload");
    io.config.faults.fsync_error_probability = 1.0;

    var files = [_]MoveJob.File{.{
        .relative_path = "torrent/piece.bin",
        .length = 7,
    }};
    var job = try MoveJob.createForFiles(testing.allocator, 11, "/src", "/dst", &files);
    defer job.destroy();

    try job.startOnEventLoop(null, null);
    try expectSimEventLoopEventuallyState(job, &io, .failed, 200);

    const p = job.progress();
    try testing.expectEqual(State.failed, p.state);
    try testing.expectEqualStrings("InputOutput", p.error_message.?);
    try testing.expectEqual(@as(u32, 0), p.files_done);

    var src_buf: [16]u8 = undefined;
    const src_n = try simReadPath(&io, "/src/torrent/piece.bin", &src_buf);
    try testing.expectEqualStrings("payload", src_buf[0..src_n]);
}

test "MoveJob: event-loop copy fallback keeps source when file close fails" {
    var io = try SimIO.init(testing.allocator, .{
        .faults = .{ .renameat_exdev_probability = 1.0 },
    });
    defer io.deinit();

    try simMkdir(&io, "/src");
    try simMkdir(&io, "/src/torrent");
    try simSeedFile(&io, "/src/torrent/piece.bin", "payload");
    io.config.faults.close_error_probability = 1.0;

    var files = [_]MoveJob.File{.{
        .relative_path = "torrent/piece.bin",
        .length = 7,
    }};
    var job = try MoveJob.createForFiles(testing.allocator, 12, "/src", "/dst", &files);
    defer job.destroy();

    try job.startOnEventLoop(null, null);
    try expectSimEventLoopEventuallyState(job, &io, .failed, 200);

    const p = job.progress();
    try testing.expectEqual(State.failed, p.state);
    try testing.expectEqualStrings("InputOutput", p.error_message.?);
    try testing.expectEqual(@as(u32, 0), p.files_done);

    io.config.faults.close_error_probability = 0.0;
    var src_buf: [16]u8 = undefined;
    const src_n = try simReadPath(&io, "/src/torrent/piece.bin", &src_buf);
    try testing.expectEqualStrings("payload", src_buf[0..src_n]);
}

test "MoveJob: scheduler policy submits one operation per active job tick" {
    var files_a = [_]MoveJob.File{.{ .relative_path = "a.bin", .length = 1 }};
    var files_b = [_]MoveJob.File{.{ .relative_path = "b.bin", .length = 1 }};

    var job_a = try MoveJob.createForFiles(testing.allocator, 13, "/src-a", "/dst-a", &files_a);
    defer job_a.destroy();
    var job_b = try MoveJob.createForFiles(testing.allocator, 14, "/src-b", "/dst-b", &files_b);
    defer job_b.destroy();

    try job_a.startOnEventLoop(null, null);
    try job_b.startOnEventLoop(null, null);

    var io = CountingIO{};
    job_a.tickOnEventLoop(&io);
    job_b.tickOnEventLoop(&io);

    try testing.expectEqual(@as(u32, 2), io.submitted);
    try testing.expectEqual(@as(u32, 0), io.mkdirat_submitted);

    job_a.tickOnEventLoop(&io);
    job_b.tickOnEventLoop(&io);
    try testing.expectEqual(@as(u32, 2), io.submitted);
}

test "MoveJob: a missing file does not stop the others" {
    var io = try SimIO.init(testing.allocator, .{});
    defer io.deinit();

    try simMkdir(&io, "/src");
    try simMkdir(&io, "/src/torrent");
    try simSeedFile(&io, "/src/torrent/b.bin", "payload");

    var files = [_]MoveJob.File{
        .{ .relative_path = "missing/a.bin", .length = 7 },
        .{ .relative_path = "torrent/b.bin", .length = 7 },
    };
    var job = try MoveJob.createForFiles(testing.allocator, 15, "/src", "/dst", &files);
    defer job.destroy();

    try job.startOnEventLoop(null, null);
    try expectSimEventLoopEventuallyState(job, &io, .succeeded, 200);

    var buf: [16]u8 = undefined;
    const n = try simReadPath(&io, "/dst/torrent/b.bin", &buf);
    try testing.expectEqualStrings("payload", buf[0..n]);
}

test "MoveJob: a conflict anywhere in the manifest prevents all moves" {
    var io = try SimIO.init(testing.allocator, .{});
    defer io.deinit();
    try simMkdir(&io, "/src");
    try simMkdir(&io, "/dst");
    try simSeedFile(&io, "/src/a", "first");
    try simSeedFile(&io, "/dst/b", "different");

    const job = try MoveJob.createForFiles(testing.allocator, 1, "/src", "/dst", &.{
        .{ .relative_path = "a", .length = 5 },
        // A missing, skipped file still has a destination that would be used.
        .{ .relative_path = "b", .length = 9 },
    });
    defer job.destroy();
    try job.startOnEventLoop(null, null);
    try expectSimEventLoopEventuallyState(job, &io, .failed, 200);
    try testing.expect(job.destinationCollision());
    try testing.expectEqualStrings("destination already exists at /dst/b", job.progress().error_message.?);
    try testing.expectEqual(@as(u32, 0), job.progress().files_done);
    var buf: [16]u8 = undefined;
    try testing.expectEqualStrings("first", buf[0..try simReadPath(&io, "/src/a", &buf)]);
    try testing.expectEqualStrings("different", buf[0..try simReadPath(&io, "/dst/b", &buf)]);
    try testing.expectError(error.FileNotFound, simReadPath(&io, "/dst/a", &buf));
}

test "MoveJob: a late destination conflict keeps both existing files" {
    for ([_]bool{ false, true }) |cross_device| {
        var io = try SimIO.init(testing.allocator, .{
            .faults = .{ .renameat_exdev_probability = if (cross_device) 1.0 else 0.0 },
        });
        defer io.deinit();
        try simMkdir(&io, "/src");
        try simMkdir(&io, "/dst");
        try simSeedFile(&io, "/src/a", "original");
        const job = try MoveJob.createForFiles(testing.allocator, 1, "/src", "/dst", &.{
            .{ .relative_path = "a", .length = 8 },
        });
        defer job.destroy();
        try job.startOnEventLoop(null, null);

        const inject_after: MoveJob.EventStage = if (cross_device) .copy_chunk else .mkdir_next;
        var injected = false;
        for (0..200) |_| {
            job.tickOnEventLoop(&io);
            try io.tick(1);
            if (!injected and job.event_stage == inject_after) {
                try simSeedFile(&io, "/dst/a", "unrelated");
                injected = true;
            }
            if (!job.isEventLoopRunning()) break;
        }
        try testing.expect(injected);
        try testing.expectEqual(.failed, job.progress().state);
        try testing.expect(job.destinationCollision());
        try testing.expect(!job.split.load(.acquire));
        var buf: [16]u8 = undefined;
        try testing.expectEqualStrings("original", buf[0..try simReadPath(&io, "/src/a", &buf)]);
        try testing.expectEqualStrings("unrelated", buf[0..try simReadPath(&io, "/dst/a", &buf)]);
    }
}

test "MoveJob: a cross-device copy leaves an existing staging name alone" {
    var io = try SimIO.init(testing.allocator, .{
        .faults = .{ .renameat_exdev_probability = 1.0 },
    });
    defer io.deinit();
    try simMkdir(&io, "/src");
    try simMkdir(&io, "/dst");
    try simSeedFile(&io, "/src/a", "payload");

    var temp_buf: [128]u8 = undefined;
    const id: JobId = 1;
    const blocker = try std.fmt.bufPrintSentinel(&temp_buf, "/dst/.varuna-move-{x:0>16}-0", .{
        std.hash.Wyhash.hash(id, "/dst/a"),
    }, 0);
    try simSeedFile(&io, blocker, "unrelated");
    const job = try MoveJob.createForFiles(testing.allocator, id, "/src", "/dst", &.{
        .{ .relative_path = "a", .length = 7 },
    });
    defer job.destroy();
    try job.startOnEventLoop(null, null);
    try expectSimEventLoopEventuallyState(job, &io, .succeeded, 200);

    var buf: [16]u8 = undefined;
    try testing.expectEqualStrings("unrelated", buf[0..try simReadPath(&io, blocker, &buf)]);
    try testing.expectEqualStrings("payload", buf[0..try simReadPath(&io, "/dst/a", &buf)]);
}

/// Runs on `SimIO`, but one operation fails, or all from there on.
const FailingIO = struct {
    sim: *SimIO,
    allocator: std.mem.Allocator = testing.allocator,
    fail_at: u32 = std.math.maxInt(u32),
    fail_rest: bool = false,
    /// The operation takes place, and then the caller hears that it failed.
    in_secret: bool = false,
    count: u32 = 0,
    /// There was a `truncate`.
    sized: bool = false,
    log: std.ArrayList(std.meta.Tag(Result)) = .empty,
    userdata: ?*anyopaque = null,
    callback: ifc.Callback = undefined,

    fn hasFailed(self: *const FailingIO) bool {
        return self.count > self.fail_at;
    }

    fn submit(self: *FailingIO, comptime tag: std.meta.Tag(Result), op: anytype, c: *Completion, ud: ?*anyopaque, cb: ifc.Callback) !void {
        const name = @tagName(tag);
        const index = self.count;
        self.count += 1;
        try self.log.append(self.allocator, tag);
        const fails = index == self.fail_at or (self.fail_rest and index > self.fail_at);
        if (!fails) return @field(SimIO, name)(self.sim, op, c, ud, cb);
        const happens = switch (tag) {
            .close, .close_copy_file_session => true, // The kernel gives it back in any case.
            .openat, .open_copy_file_session => false, // There would be a leak that nobody can end.
            else => self.in_secret,
        };
        if (!happens) {
            _ = cb(ud, c, @unionInit(Result, name, error.InputOutput));
            return;
        }
        self.userdata = ud;
        self.callback = cb;
        try @field(SimIO, name)(self.sim, op, c, self, struct {
            fn done(ctx: ?*anyopaque, completion: *Completion, _: Result) CallbackAction {
                const failing: *FailingIO = @ptrCast(@alignCast(ctx.?));
                return failing.callback(failing.userdata, completion, @unionInit(Result, name, error.InputOutput));
            }
        }.done);
    }

    pub fn mkdirat(self: *FailingIO, op: ifc.MkdirAtOp, c: *Completion, ud: ?*anyopaque, cb: ifc.Callback) !void {
        return self.submit(.mkdirat, op, c, ud, cb);
    }
    pub fn renameat(self: *FailingIO, op: ifc.RenameAtOp, c: *Completion, ud: ?*anyopaque, cb: ifc.Callback) !void {
        return self.submit(.renameat, op, c, ud, cb);
    }
    pub fn openat(self: *FailingIO, op: ifc.OpenAtOp, c: *Completion, ud: ?*anyopaque, cb: ifc.Callback) !void {
        return self.submit(.openat, op, c, ud, cb);
    }
    pub fn statx(self: *FailingIO, op: ifc.StatxOp, c: *Completion, ud: ?*anyopaque, cb: ifc.Callback) !void {
        return self.submit(.statx, op, c, ud, cb);
    }
    pub fn open_copy_file_session(self: *FailingIO, op: ifc.OpenCopyFileSessionOp, c: *Completion, ud: ?*anyopaque, cb: ifc.Callback) !void {
        return self.submit(.open_copy_file_session, op, c, ud, cb);
    }
    pub fn copy_file_chunk(self: *FailingIO, op: ifc.CopyFileChunkOp, c: *Completion, ud: ?*anyopaque, cb: ifc.Callback) !void {
        return self.submit(.copy_file_chunk, op, c, ud, cb);
    }
    pub fn close_copy_file_session(self: *FailingIO, op: ifc.CloseCopyFileSessionOp, c: *Completion, ud: ?*anyopaque, cb: ifc.Callback) !void {
        return self.submit(.close_copy_file_session, op, c, ud, cb);
    }
    pub fn truncate(self: *FailingIO, op: ifc.TruncateOp, c: *Completion, ud: ?*anyopaque, cb: ifc.Callback) !void {
        self.sized = true;
        return self.submit(.truncate, op, c, ud, cb);
    }
    pub fn fchown(self: *FailingIO, op: ifc.FchownOp, c: *Completion, ud: ?*anyopaque, cb: ifc.Callback) !void {
        return self.submit(.fchown, op, c, ud, cb);
    }
    pub fn fchmod(self: *FailingIO, op: ifc.FchmodOp, c: *Completion, ud: ?*anyopaque, cb: ifc.Callback) !void {
        return self.submit(.fchmod, op, c, ud, cb);
    }
    pub fn fsync(self: *FailingIO, op: ifc.FsyncOp, c: *Completion, ud: ?*anyopaque, cb: ifc.Callback) !void {
        return self.submit(.fsync, op, c, ud, cb);
    }
    pub fn unlinkat(self: *FailingIO, op: ifc.UnlinkAtOp, c: *Completion, ud: ?*anyopaque, cb: ifc.Callback) !void {
        return self.submit(.unlinkat, op, c, ud, cb);
    }
    pub fn close(self: *FailingIO, op: ifc.CloseOp, c: *Completion, ud: ?*anyopaque, cb: ifc.Callback) !void {
        return self.submit(.close, op, c, ud, cb);
    }
};

/// A torrent of three files in `/old`.
const TornMove = struct {
    const names = [_][:0]const u8{ "t/a", "t/b", "t/sub/c" };
    const contents = [_][]const u8{ "first file", "second", "the third" };

    sim: SimIO,
    allocator: std.mem.Allocator = testing.allocator,
    split: bool = false,

    fn init(copies: bool, allocator: std.mem.Allocator) !TornMove {
        // MoveJob uses no sockets and keeps one operation in flight, so a
        // small SimIO avoids allocating and zeroing the default 4 MiB queues
        // for each of the many fault-injection runs.
        var self: TornMove = .{
            .allocator = allocator,
            .sim = try .init(allocator, .{
                .pending_capacity = 64,
                .socket_capacity = 1,
                .recv_queue_capacity_bytes = 1,
                .faults = .{ .renameat_exdev_probability = if (copies) 1.0 else 0.0 },
            }),
        };
        errdefer self.sim.deinit();
        for ([_][:0]const u8{ "/old", "/old/t", "/old/t/sub", "/new", "/new/t" }) |dir| try simMkdir(&self.sim, dir);
        for (names, contents) |name, content| {
            var buf: [32]u8 = undefined;
            try simSeedFile(&self.sim, try std.fmt.bufPrintSentinel(&buf, "/old/{s}", .{name}, 0), content);
        }
        return self;
    }

    /// Run a job and check that no file is lost. Cancels at the given pass.
    fn run(self: *TornMove, back: bool, io: *FailingIO, cancel_at: u32) !State {
        io.allocator = self.allocator;
        defer io.log.deinit(self.allocator);
        var files: [names.len]MoveJob.File = undefined;
        for (&files, names, contents) |*file, name, content| file.* = .{ .relative_path = name, .length = content.len, .needed = true };
        // This one may have holes, so its copy gets its size in an extra step.
        files[1].ranges = &.{.{ .start = 0, .end = contents[1].len }};
        const job = try MoveJob.createForFiles(self.allocator, 1, if (back) "/new" else "/old", if (back) "/old" else "/new", &files);
        defer job.destroy();
        job.back = back;
        job.split.store(self.split, .release);
        try job.startOnEventLoop(null, null);
        var pass: u32 = 0;
        while (job.progress().state == .running) : (pass += 1) {
            try testing.expect(pass < 1000);
            if (pass == cancel_at) job.requestCancel();
            job.tickOnEventLoop(io);
            try self.sim.tick(1);
        }
        const state = job.progress().state;
        if (state == .failed and !io.hasFailed() and !job.destinationCollision())
            printReport("without a fault: {s} in {any}\n", .{ job.progress().error_message.?, io.log.items });
        self.split = state != .succeeded and job.split.load(.acquire);
        for (names, contents) |name, content| {
            const at_old = try self.holds("/old", name, content);
            const at_new = try self.holds("/new", name, content);
            if (state == .succeeded) {
                try testing.expectEqual(true, if (back) at_old else at_new);
                if (!back) try testing.expectEqual(null, at_old);
            } else {
                // The one at the old place counts.
                try testing.expectEqual(true, at_old orelse at_new);
                if (!self.split) try testing.expectEqual(true, at_old);
            }
        }
        return state;
    }

    /// Null if there is no such file.
    fn holds(self: *TornMove, root: []const u8, name: []const u8, content: []const u8) !?bool {
        var path: [32]u8 = undefined;
        var buf: [32]u8 = undefined;
        const fd = simOpen(&self.sim, try std.fmt.bufPrintSentinel(&path, "{s}/{s}", .{ root, name }, 0), .{ .ACCMODE = .RDONLY }, 0) catch |err| switch (err) {
            error.FileNotFound => return null,
            else => return err,
        };
        var n: usize = 0;
        // A read may be short.
        while (true) {
            const got = try simRead(&self.sim, fd, n, buf[n..]);
            if (got == 0) break;
            n += got;
        }
        try simClose(&self.sim, fd);
        return std.mem.eql(u8, content, buf[0..n]);
    }
};

test "MoveJob: whatever fails, no file is lost, and the move can be undone" {
    const Shared = struct {
        next: std.atomic.Value(usize) = .init(0),
        failed: ?anyerror = null,
        mutex: std.atomic.Mutex = .unlocked,

        fn check(bits: usize) !void {
            // Each case checks its own leaks with a private allocator. Without
            // stack traces, parallel cases do not contend on the global debug
            // info lock that std.testing.allocator's stack capture takes.
            var allocator_state: std.heap.SafeAllocator = .init(std.heap.page_allocator, .{
                .stack_trace_frames = 0,
            });
            defer if (allocator_state.deinit() != 0) @panic("leaked allocations in MoveJob fault case");
            const alloc = allocator_state.allocator();
            const never = std.math.maxInt(u32);
            const copies = bits & 1 != 0;
            const undo = bits & 2 != 0;
            const fail_rest = bits & 4 != 0;
            const in_secret = bits & 8 != 0;
            var fail_at: u32 = 0;
            while (true) : (fail_at += 1) {
                errdefer printReport("copies={} undo={} fail_rest={} in_secret={} fail_at={d}\n", .{ copies, undo, fail_rest, in_secret, fail_at });
                var move = try TornMove.init(copies, alloc);
                defer move.sim.deinit();
                var io: FailingIO = .{ .sim = &move.sim, .fail_at = fail_at, .fail_rest = fail_rest, .in_secret = in_secret };
                const state = try move.run(false, &io, never);
                if (!io.hasFailed()) {
                    try testing.expectEqual(.succeeded, state);
                    try testing.expect(fail_at > 20);
                    try testing.expectEqual(copies, io.sized);
                    break;
                }
                if (state == .succeeded) continue;
                // The next try fails too, somewhere else.
                io = .{ .sim = &move.sim, .fail_at = (fail_at * 7 + 3) % 40, .fail_rest = fail_rest, .in_secret = in_secret };
                if (try move.run(undo, &io, never) == .succeeded) continue;
                io = .{ .sim = &move.sim };
                if (try move.run(undo, &io, never) == .succeeded) continue;
                // A copied file may have been published before the fault, with
                // both paths still present. Undo must always preserve the original.
                try testing.expect(copies);
                try testing.expect(!undo);
                io = .{ .sim = &move.sim };
                try testing.expectEqual(.succeeded, try move.run(true, &io, never));
            }
        }

        fn work(self: *@This()) void {
            while (true) {
                const bits = self.next.fetchAdd(1, .monotonic);
                if (bits >= 16) return;
                check(bits) catch |err| {
                    while (!self.mutex.tryLock()) std.atomic.spinLoopHint();
                    defer self.mutex.unlock();
                    if (self.failed == null) self.failed = err;
                };
            }
        }
    };
    var shared: Shared = .{};
    const worker_count = @min(16, @max(1, std.Thread.getCpuCount() catch 1));
    var threads: [16]std.Thread = undefined;
    var started: usize = 0;
    // This thread works too, and does everything if no other can start.
    while (started + 1 < worker_count) : (started += 1) {
        threads[started] = std.Thread.spawn(.{}, Shared.work, .{&shared}) catch break;
    }
    shared.work();
    for (threads[0..started]) |worker| worker.join();
    if (shared.failed) |err| return err;
}

test "MoveJob: a move that is canceled anywhere can be repeated or undone" {
    for (0..4) |bits| {
        const copies = bits & 1 != 0;
        const undo = bits & 2 != 0;
        var cancel_at: u32 = 0;
        while (true) : (cancel_at += 1) {
            errdefer printReport("copies={} undo={} cancel_at={d}\n", .{ copies, undo, cancel_at });
            var move = try TornMove.init(copies, testing.allocator);
            defer move.sim.deinit();
            var io: FailingIO = .{ .sim = &move.sim };
            if (try move.run(false, &io, cancel_at) == .succeeded) break;
            io = .{ .sim = &move.sim };
            try testing.expectEqual(.succeeded, try move.run(undo, &io, std.math.maxInt(u32)));
        }
        try testing.expect(cancel_at > 20);
    }
}

test "MoveJob: a copied file is safe on disk before its source goes" {
    var sim = try SimIO.init(testing.allocator, .{
        .faults = .{ .renameat_exdev_probability = 1.0 },
        .hostility = .{ .short_file = 0 },
    });
    defer sim.deinit();
    try simMkdir(&sim, "/src");
    try simSeedFile(&sim, "/src/a", "payload");
    const job = try MoveJob.createForFiles(testing.allocator, 1, "/src", "/disk/dst", &.{.{ .relative_path = "a", .length = 7 }});
    defer job.destroy();
    try job.startOnEventLoop(null, null);
    var io: FailingIO = .{ .sim = &sim };
    defer io.log.deinit(testing.allocator);
    for (0..100) |_| {
        job.tickOnEventLoop(&io);
        try sim.tick(1);
    }
    try testing.expectEqual(.succeeded, job.progress().state);
    try testing.expectEqualSlices(std.meta.Tag(Result), &.{
        .statx,                   .statx,
        .mkdirat,                 .mkdirat,
        .renameat,                .statx,
        .open_copy_file_session,  .openat,
        .openat,                  .copy_file_chunk,
        .fchown,                  .fchmod,
        .fsync,                   .close,
        .close,                   .renameat,
        // `/disk` and `/disk/dst` are both new.
        .openat,                  .fsync,
        .close,                   .openat,
        .fsync,                   .close,
        .unlinkat,                .openat,
        .fsync,                   .close,
        .close_copy_file_session,
    }, io.log.items);
}

test "MoveJob: the owner and mode of a directory do not stop a move" {
    var move = try TornMove.init(false, testing.allocator);
    defer move.sim.deinit();
    move.sim.config.faults.fchown_error_probability = 1.0;
    var io: FailingIO = .{ .sim = &move.sim };
    try testing.expectEqual(.succeeded, try move.run(false, &io, std.math.maxInt(u32)));
}

test "MoveJob: a copy leaves out what the file does not hold" {
    const block = 4096;
    const length = 4 * block + 7;
    var data: [length]u8 = undefined;
    for (&data, 0..) |*byte, i| byte.* = @truncate(i % 251 + 1);

    for ([_]struct { ranges: ?[]const MoveJob.Range, copied: [5]bool, blocks: u64 }{
        .{ .ranges = null, .copied = @splat(true), .blocks = 0 },
        .{ .ranges = &.{}, .copied = @splat(false), .blocks = 0 },
        // Somebody else has written to it.
        .{ .ranges = &.{}, .copied = @splat(true), .blocks = 1 },
        // Only whole blocks can be holes.
        .{ .ranges = &.{ .{ .start = 0, .end = 9 }, .{ .start = 2 * block + 1, .end = 2 * block + 2 } }, .copied = .{ true, false, true, false, false }, .blocks = 2 },
        .{ .ranges = &.{ .{ .start = 0, .end = 9 }, .{ .start = 10, .end = 20 } }, .copied = @splat(true), .blocks = 2 },
        .{ .ranges = &.{.{ .start = length - 1, .end = length }}, .copied = .{ false, false, false, false, true }, .blocks = 1 },
        .{ .ranges = &.{.{ .start = length - 1, .end = length }}, .copied = @splat(true), .blocks = 2 },
    }) |case| {
        var io = try SimIO.init(testing.allocator, .{
            .faults = .{ .renameat_exdev_probability = 1.0 },
            .file_blocks = case.blocks * (block / 512),
        });
        defer io.deinit();
        try simMkdir(&io, "/src");
        try simSeedFile(&io, "/src/a", &data);
        const job = try MoveJob.createForFiles(testing.allocator, 1, "/src", "/dst", &.{.{ .relative_path = "a", .length = length, .ranges = case.ranges }});
        defer job.destroy();
        try job.startOnEventLoop(null, null);
        try expectSimEventLoopEventuallyState(job, &io, .succeeded, 200);
        try testing.expectEqual(length, job.progress().bytes_copied);
        io.crash();
        var expected = data;
        for (case.copied, 0..) |copied, i| if (!copied) @memset(expected[i * block .. @min((i + 1) * block, length)], 0);
        var buffer: [length + 1]u8 = undefined;
        try testing.expectEqualSlices(u8, &expected, buffer[0..try simReadPath(&io, "/dst/a", &buffer)]);
    }
}

test "MoveJob: the holes of a real file stay on another file system" {
    if (builtin.target.os.tag != .linux) return error.SkipZigTest;
    var io = backend.initWithCapacity(testing.allocator, 32) catch return error.SkipZigTest;
    defer io.deinit();
    var tmp = fs.tmpDir(.{});
    defer tmp.cleanup();
    var source_buf: [4096]u8 = undefined;
    const source = try tmp.dir.realpath(".", &source_buf);
    var target_buf: [64]u8 = undefined;
    const target = try std.fmt.bufPrint(&target_buf, "/dev/shm/varuna-{s}", .{&tmp.sub_path});
    fs.cwd().makePath(target) catch return error.SkipZigTest;
    defer fs.cwd().deleteTree(target) catch {};

    const length = 8 << 20;
    const at = 5 << 20;
    var name_buf: [4096]u8 = undefined;
    {
        const file = try fs.cwd().createFile(try std.fmt.bufPrint(&name_buf, "{s}/a", .{source}), .{});
        defer file.close();
        try file.setEndPos(length);
        try testing.expectEqual(5, try posix.pwrite(file.handle, "piece", at));
    }
    const job = try MoveJob.createForFiles(testing.allocator, 1, source, target, &.{.{ .relative_path = "a", .length = length, .ranges = &.{.{ .start = at, .end = at + 5 }} }});
    defer job.destroy();
    try job.startOnEventLoop(null, null);
    try expectEventLoopEventuallyState(job, &io, .succeeded, 5000);
    if (job.progress().used_rename) return error.SkipZigTest; // One file system.

    const copy = try fs.cwd().openFile(try std.fmt.bufPrint(&name_buf, "{s}/a", .{target}), .{});
    defer copy.close();
    try testing.expectEqual(length, (try copy.stat()).size);
    var buf: [6]u8 = undefined;
    try testing.expectEqual(6, try posix.pread(copy.handle, &buf, at));
    try testing.expectEqualStrings("piece\x00", &buf);
    try testing.expect(disk_space.missing(copy.handle, length).?.bytes > length / 2);
}
