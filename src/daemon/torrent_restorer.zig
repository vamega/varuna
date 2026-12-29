//! A thread that loads the torrents of the last run, because reading the
//! database and parsing metainfo take too long for the event-loop thread.
//!
//! It hands over finished sessions one by one, and then unfinished deletions,
//! because those must spare files that a torrent has now.
//! A torrent that cannot be used comes back as a session that only shows why, and
//! its rows in the database stay as they are. See `TorrentSession.is_unloadable`.

const std = @import("std");
const assert = std.debug.assert;
const fs = @import("fs_compat");
const sync = @import("sync_compat");
const thread = @import("thread_compat");
const store_mod = @import("../storage/torrent_store.zig");
const TorrentStore = store_mod.TorrentStore;
const InfoHash = store_mod.InfoHash;
const DeleteJob = @import("../storage/delete_job.zig").DeleteJob;
const confinement = @import("../storage/path_confinement.zig");
const manifest_mod = @import("../storage/manifest.zig");
const Session = @import("../torrent/session.zig").Session;
const Metainfo = @import("../torrent/metainfo.zig").Metainfo;
const Bitfield = @import("../bitfield.zig").Bitfield;
const Random = @import("../runtime/random.zig").Random;
const torrent_session = @import("torrent_session.zig");
const preferences = @import("preferences.zig");
const TrackerOverrides = torrent_session.TrackerOverrides;

const log = @import("logging").scoped(.restore);

/// Loaded torrents that the main loop has not taken yet. More would only use
/// memory earlier.
const ready_max = 256;

pub fn TorrentRestorerOf(comptime IO: type) type {
    return struct {
        const Self = @This();
        const TorrentSession = torrent_session.TorrentSessionOf(IO);

        pub const Options = struct {
            db_path: [*:0]const u8,
            /// First in the queue first. Copied.
            hashes: []const InfoHash,
            /// Copied.
            deletions: []const store_mod.PendingDeletion,
            roots: confinement.Roots = .{},
            random: Random,
            masquerade_as: ?[]const u8,
        };

        /// The receiver owns the session, on the heap, and `move_target`. The
        /// session is stopped, or has the error that stopped it.
        pub const Restored = struct {
            session: *TorrentSession,
            run_state: store_mod.RunState,
            move_target: []const u8,
        };

        pub const Item = union(enum) {
            torrent: Restored,
            /// There was not enough memory to show it. Stays in the database.
            unusable: InfoHash,
            /// The receiver owns the job.
            deletion: struct { info_hash: InfoHash, job: *DeleteJob },
            /// The disk is missing. The next run tries again.
            deletion_postponed: InfoHash,
            /// Other torrents have all of the files.
            deletion_void: store_mod.Change.Deletion,
        };

        allocator: std.mem.Allocator,
        /// Owns the lists in `options`.
        arena: std.heap.ArenaAllocator,
        options: Options,
        /// Only for `thread`, which also closes it: SQLite blocks.
        store: TorrentStore,
        /// The files that `options.deletions` names, by full path, and whether a
        /// torrent has them too.
        doomed: std.StringHashMapUnmanaged(bool) = .empty,
        thread: thread.Worker,

        mutex: sync.Mutex = .{},
        changed: sync.Condition = .{},
        ready: std.ArrayList(Item) = .empty,
        /// Items before this one were taken.
        taken: usize = 0,
        stopping: bool = false,
        finished: bool = false,

        pub fn create(allocator: std.mem.Allocator, options: Options) !*Self {
            const self = try allocator.create(Self);
            errdefer allocator.destroy(self);
            self.* = .{
                .allocator = allocator,
                .arena = .init(allocator),
                .options = options,
                .store = undefined,
                .thread = undefined,
            };
            errdefer self.arena.deinit();
            const arena = self.arena.allocator();
            self.options.hashes = try arena.dupe(InfoHash, options.hashes);
            const deletions = try arena.dupe(store_mod.PendingDeletion, options.deletions);
            for (deletions) |*deletion| {
                deletion.save_path = try arena.dupe(u8, deletion.save_path);
                deletion.metainfo = try arena.dupe(u8, deletion.metainfo);
                if (deletion.exclusive_paths) |paths| deletion.exclusive_paths = try arena.dupe(u8, paths);
            }
            self.options.deletions = deletions;
            try self.ready.ensureTotalCapacity(allocator, ready_max);
            errdefer self.ready.deinit(allocator);
            self.store = try TorrentStore.open(options.db_path);
            errdefer self.store.close();
            self.thread = try thread.spawnWorker(work, self);
            return self;
        }

        /// Ends the thread, also in the middle of its work.
        pub fn destroy(self: *Self) void {
            self.mutex.lock();
            self.stopping = true;
            self.changed.broadcast();
            self.mutex.unlock();
            self.thread.join();
            for (self.ready.items[self.taken..]) |item| self.discard(item);
            self.ready.deinit(self.allocator);
            self.arena.deinit();
            self.allocator.destroy(self);
        }

        fn discard(self: *Self, item: Item) void {
            switch (item) {
                .torrent => |restored| {
                    self.allocator.free(restored.move_target);
                    restored.session.deinit();
                    self.allocator.destroy(restored.session);
                },
                .deletion => |deletion| deletion.job.destroy(),
                .unusable, .deletion_postponed, .deletion_void => {},
            }
        }

        /// The next item, or null if none is ready. Does not wait.
        pub fn take(self: *Self) ?Item {
            self.mutex.lock();
            defer self.mutex.unlock();
            if (self.taken == self.ready.items.len) return null;
            const item = self.ready.items[self.taken];
            self.taken += 1;
            if (self.taken == self.ready.items.len) {
                self.ready.clearRetainingCapacity();
                self.taken = 0;
                self.changed.broadcast();
            }
            return item;
        }

        /// Whether `take` has returned everything.
        pub fn isFinished(self: *Self) bool {
            self.mutex.lock();
            defer self.mutex.unlock();
            return self.finished and self.taken == self.ready.items.len;
        }

        fn work(self: *Self) void {
            self.loadAll();
            self.store.close();
            self.mutex.lock();
            defer self.mutex.unlock();
            self.finished = true;
        }

        fn loadAll(self: *Self) void {
            // Without the files of every torrent, nothing may be deleted.
            var deletions_safe = true;
            self.listDoomed() catch {
                deletions_safe = false;
            };
            for (self.options.hashes) |info_hash| {
                const item: Item = if (self.restore(info_hash)) |restored| blk: {
                    self.spareFilesOf(restored) catch {
                        deletions_safe = false;
                    };
                    break :blk .{ .torrent = restored };
                } else |err| blk: {
                    deletions_safe = false;
                    const session = self.describeUnloadable(info_hash, err) catch |unknown| {
                        log.warn("torrent was not restored, still in resume DB", .{ .info_hash = std.fmt.bytesToHex(info_hash, .lower), .reason = unknown });
                        break :blk .{ .unusable = info_hash };
                    };
                    log.warn("torrent was not restored", .{
                        .info_hash = std.fmt.bytesToHex(info_hash, .lower),
                        .reason = session.error_message.?,
                    });
                    break :blk .{ .torrent = .{ .session = session, .run_state = .stopped, .move_target = "" } };
                };
                if (!self.put(item)) return;
            }
            for (self.options.deletions) |deletion| {
                const item: Item = if (deletions_safe) self.prepareDeletion(deletion) else blk: {
                    log.warn("deferred deletion because a potentially shared torrent was not restored", .{
                        .info_hash = std.fmt.bytesToHex(deletion.info_hash, .lower),
                        .path = deletion.save_path,
                    });
                    break :blk .{ .deletion_postponed = deletion.info_hash };
                };
                if (!self.put(item)) return;
            }
        }

        fn listDoomed(self: *Self) !void {
            const arena = self.arena.allocator();
            for (self.options.deletions) |deletion| {
                // A damaged row is reported when its turn comes.
                const loaded = Session.loadForSeeding(self.allocator, deletion.metainfo, deletion.save_path) catch |err| {
                    if (err == error.OutOfMemory) return err;
                    continue;
                };
                defer loaded.deinit(self.allocator);
                for (loaded.manifest.files) |file| {
                    try self.doomed.put(arena, try fs.path.resolve(arena, &.{ deletion.save_path, file.relative_path }), false);
                }
            }
        }

        fn spareFilesOf(self: *Self, restored: Restored) !void {
            if (self.doomed.count() == 0) return;
            const loaded = &(restored.session.session orelse return);
            const session = restored.session;
            for ([_][]const u8{ session.save_path, restored.move_target, session.final_path, if (!session.files_created) session.download_path else "" }) |root| {
                if (root.len == 0) continue;
                for (loaded.manifest.files) |file| {
                    const path = try fs.path.resolve(self.allocator, &.{ root, file.relative_path });
                    defer self.allocator.free(path);
                    if (self.doomed.getPtr(path)) |claimed| claimed.* = true;
                }
            }
        }

        /// Returns false if the thread must end.
        fn put(self: *Self, item: Item) bool {
            self.mutex.lock();
            defer self.mutex.unlock();
            while (self.ready.items.len == ready_max and !self.stopping) self.changed.wait(&self.mutex);
            if (self.stopping) {
                self.discard(item);
                return false;
            }
            self.ready.appendAssumeCapacity(item);
            return true;
        }

        fn prepareDeletion(self: *Self, deletion: store_mod.PendingDeletion) Item {
            const made = self.makeDeleteJob(deletion) catch |err| {
                log.warn("deferred deletion of removed torrent files", .{
                    .info_hash = std.fmt.bytesToHex(deletion.info_hash, .lower),
                    .path = deletion.save_path,
                    .reason = err,
                });
                return .{ .deletion_postponed = deletion.info_hash };
            };
            const job = made orelse {
                log.info("kept files used by other torrents", .{
                    .info_hash = std.fmt.bytesToHex(deletion.info_hash, .lower),
                    .path = deletion.save_path,
                });
                return .{ .deletion_void = .{ .info_hash = deletion.info_hash, .save_path = deletion.save_path } };
            };
            log.info("deleting removed torrent files", .{
                .info_hash = std.fmt.bytesToHex(deletion.info_hash, .lower),
                .path = deletion.save_path,
            });
            return .{ .deletion = .{ .info_hash = deletion.info_hash, .job = job } };
        }

        /// Returns null if there is no file to delete.
        fn makeDeleteJob(self: *Self, deletion: store_mod.PendingDeletion) !?*DeleteJob {
            const roots = self.options.roots;
            try roots.validate(deletion.save_path);
            var backend: ?IO = if (roots.entries.len == 0) null else try @import("../io/backend.zig").initOneshotFor(IO, self.allocator);
            defer if (backend) |*io| io.deinit();
            if (backend) |*io| {
                const dir = try confinement.stat(roots, io, deletion.save_path);
                if (dir.mode & std.os.linux.S.IFMT != std.os.linux.S.IFDIR) return error.NotDir;
            } else try fs.cwd().access(deletion.save_path, .{});
            const loaded = try Session.loadForSeeding(self.allocator, deletion.metainfo, deletion.save_path);
            defer loaded.deinit(self.allocator);
            var selection: std.StringHashMapUnmanaged(void) = .empty;
            defer selection.deinit(self.allocator);
            if (deletion.exclusive_paths) |paths| {
                if (paths.len == 0 or paths[paths.len - 1] != 0) return error.InvalidDeletionPlan;
                var names = std.mem.splitScalar(u8, paths[0 .. paths.len - 1], 0);
                while (names.next()) |name| try selection.put(self.allocator, name, {});
            }
            const files = try self.allocator.alloc(DeleteJob.File, loaded.manifest.files.len);
            defer self.allocator.free(files);
            var count: usize = 0;
            var some_exist = false;
            for (loaded.manifest.files) |entry| {
                if (deletion.exclusive_paths != null and !selection.contains(entry.relative_path)) continue;
                const path = try fs.path.resolve(self.allocator, &.{ deletion.save_path, entry.relative_path });
                defer self.allocator.free(path);
                if (self.doomed.get(path) orelse true) continue;
                files[count] = .{ .relative_path = entry.relative_path };
                count += 1;
                if (backend) |*io| {
                    if (confinement.stat(roots, io, path)) |_| {
                        some_exist = true;
                    } else |err| if (err != error.FileNotFound) return err;
                } else if (fs.cwd().access(path, .{})) |_| {
                    some_exist = true;
                } else |_| {}
            }
            if (count == 0) return null;
            // An empty directory may be the place of a disk that is missing.
            // Otherwise the last run died just after it deleted the files, and
            // their directories may be left.
            if (!some_exist and (if (backend) |*io| try confinement.isEmpty(roots, io, deletion.save_path) else try isEmpty(deletion.save_path))) return error.DiskMissing;
            const job = try DeleteJob.createForFiles(self.allocator, 0, deletion.save_path, files[0..count]);
            job.path_op.roots = roots;
            errdefer job.destroy();
            job.all_regular_files = count == loaded.manifest.files.len;
            if (loaded.metainfo.hasPadding()) {
                var arena: std.heap.ArenaAllocator = .init(self.allocator);
                defer arena.deinit();
                const padding = try manifest_mod.paddingFiles(arena.allocator(), deletion.metainfo);
                var allowed: std.ArrayList(manifest_mod.PaddingFile) = .empty;
                for (padding) |file| {
                    if (deletion.exclusive_paths == null or selection.contains(file.relative_path)) try allowed.append(arena.allocator(), file);
                }
                try job.addPadding(allowed.items);
            }
            return job;
        }

        fn isEmpty(path: []const u8) !bool {
            return fs.cwd().isEmptyDir(path);
        }

        fn restore(self: *Self, info_hash: InfoHash) !Restored {
            var arena_state = std.heap.ArenaAllocator.init(self.allocator);
            defer arena_state.deinit();
            const saved = try self.store.load(arena_state.allocator(), info_hash);
            try self.options.roots.validate(saved.save_path);
            for ([_][]const u8{ saved.download_path, saved.final_path, saved.move_target }) |path| {
                if (path.len != 0) try self.options.roots.validate(path);
            }

            const session = try self.allocator.create(TorrentSession);
            errdefer self.allocator.destroy(session);
            session.* = try self.parse(saved.source, saved.save_path, info_hash);
            errdefer session.deinit();
            try self.applySaved(session, saved);
            if (saved.source == .metainfo) try self.applyPieces(session, saved);
            return .{
                .session = session,
                .run_state = saved.run_state,
                .move_target = try self.allocator.dupe(u8, saved.move_target),
            };
        }

        /// A session that shows the torrent and `reason`. If its metainfo is right,
        /// so are its files, and they can be deleted with it.
        fn describeUnloadable(self: *Self, info_hash: InfoHash, reason: anyerror) !*TorrentSession {
            // Reading the rest changes it.
            const field = self.store.damaged_field;
            const allocator = self.allocator;
            var arena_state = std.heap.ArenaAllocator.init(allocator);
            defer arena_state.deinit();
            const remains = self.store.loadRemains(arena_state.allocator(), info_hash);

            const session = try allocator.create(TorrentSession);
            errdefer allocator.destroy(session);
            session.* = blk: {
                if (remains.source) |source| if (remains.save_path.len > 0 and !remains.may_be_moving) {
                    if (self.parse(source, remains.save_path, info_hash)) |parsed| break :blk parsed else |_| {}
                };
                break :blk try .createUnknown(allocator, &self.options.random, info_hash, remains.save_path, self.options.masquerade_as);
            };
            errdefer session.deinit();
            session.is_unloadable = true;
            if (remains.source) |source| session.is_magnet = source == .magnet;
            session.state = .@"error";
            session.added_on = remains.added_on;
            // Whoever has these files next must read them from the disk.
            session.bypass_page_cache = true;
            session.files_created = true;
            session.error_message = try switch (reason) {
                error.TorrentDamaged => std.fmt.allocPrint(allocator, "varuna cannot load this torrent: the resume DB has no valid '{s}'", .{field}),
                error.OtherTorrent => std.fmt.allocPrint(allocator, "varuna cannot load this torrent: the resume DB has the metainfo of another torrent", .{}),
                else => std.fmt.allocPrint(allocator, "varuna cannot load this torrent: {t}", .{reason}),
            };
            if (remains.name.len > 0) {
                const name = try allocator.dupe(u8, remains.name);
                allocator.free(session.name);
                session.name = name;
            }
            try applyLabels(session, remains.category, remains.tags);
            return session;
        }

        fn parse(self: *Self, source: store_mod.Source, save_path: []const u8, info_hash: InfoHash) !TorrentSession {
            const random = &self.options.random;
            const masquerade_as = self.options.masquerade_as;
            var session = switch (source) {
                .metainfo => |bytes| try TorrentSession.create(self.allocator, random, bytes, save_path, masquerade_as),
                .magnet => |uri| try TorrentSession.createFromMagnet(self.allocator, random, uri, save_path, masquerade_as),
            };
            errdefer session.deinit();
            try session.loadMetainfo();
            if (session.otherSwarmHash()) |hash| if (std.mem.eql(u8, &hash, &info_hash)) session.nameByV2Hash();
            if (!std.mem.eql(u8, &session.info_hash, &info_hash)) return error.OtherTorrent;
            return session;
        }

        fn applyLabels(session: *TorrentSession, category: []const u8, tags: []const []const u8) !void {
            const allocator = session.allocator;
            if (category.len > 0) session.category = try allocator.dupe(u8, category);
            try session.tags.ensureTotalCapacity(allocator, tags.len);
            for (tags) |tag| session.tags.appendAssumeCapacity(try allocator.dupe(u8, tag));
            session.rebuildTagsString();
        }

        fn applySaved(self: *Self, session: *TorrentSession, saved: store_mod.Torrent) !void {
            const allocator = self.allocator;
            session.state = .paused;
            session.resume_loaded = true;
            if (saved.download_path.len > 0 and !preferences.validPath(saved.download_path)) return error.InvalidDownloadPath;
            if (saved.final_path.len > 0 and (!preferences.validPath(saved.final_path) or
                !std.mem.eql(u8, saved.save_path, saved.download_path) or
                std.mem.eql(u8, saved.save_path, saved.final_path))) return error.InvalidDownloadPath;
            session.download_path = try allocator.dupe(u8, saved.download_path);
            session.final_path = try allocator.dupe(u8, saved.final_path);
            const name = try allocator.dupe(u8, saved.name);
            allocator.free(session.name);
            session.name = name;
            // A magnet link shows its hash until the user, the link or the metadata
            // gives it a name. The metadata may replace only the hash.
            session.keep_name = !std.mem.eql(u8, name, &session.info_hash_hex);
            inline for (.{
                "added_on",        "files_created",      "sequential_download",         "first_last_piece_prio",
                "super_seeding",   "last_activity",      "dl_limit",                    "ul_limit",
                "ratio_limit",     "seeding_time_limit", "inactive_seeding_time_limit", "share_limit_action",
                "dht_searched_on", "auto_tmm",           "move_purpose",
            }) |field| @field(session, field) = @field(saved, field);
            session.completion_on = saved.completed_on;
            session.seeded_ms = @max(0, saved.seeding_time) *| std.time.ms_per_s;
            session.saved_seeding_time = saved.seeding_time;
            session.inactive_ms = @max(0, saved.inactive_seeding_time) *| std.time.ms_per_s;
            session.saved_inactive_time = @max(0, saved.inactive_seeding_time);
            // Seeding is a subset of active time; an old database has no active
            // time, so the stored seeding time is the best known lower bound.
            const active_time = @max(@max(0, saved.active_time), @max(0, saved.seeding_time));
            session.active_ms = active_time *| std.time.ms_per_s;
            session.saved_active_time = active_time;
            try applyLabels(session, saved.category, saved.tags);
            session.restoreTrackerOverrides(try TrackerOverrides.fromList(allocator, saved.trackers));

            session.startup_recheck_requested = saved.needs_recheck;
            session.bypass_page_cache = saved.mustBypassPageCache();
            session.doubt_saved = saved.needs_recheck or saved.unverified_pieces.len > 0;
            session.doubt_dirty = true;
            if (saved.error_message.len > 0) {
                session.error_message = try allocator.dupe(u8, saved.error_message);
                session.state = .@"error";
            }
        }

        /// Versions before 2026-12-23 took padding files for files, and saved a
        /// priority for each.
        fn prioritiesOf(allocator: std.mem.Allocator, meta: *const Metainfo, saved: []const u8) ![]u8 {
            const files = meta.files;
            if (saved.len == files.len) return allocator.dupe(u8, saved);
            var with_padding = files.len + @intFromBool(meta.padding_at_end > 0);
            for (files) |file| with_padding += @intFromBool(file.padding_before > 0);
            if (saved.len != with_padding) return error.TorrentDamaged;
            const priorities = try allocator.alloc(u8, files.len);
            var at: usize = 0;
            for (files, priorities) |file, *priority| {
                at += @intFromBool(file.padding_before > 0);
                priority.* = saved[at];
                at += 1;
            }
            return priorities;
        }

        fn applyPieces(self: *Self, session: *TorrentSession, saved: store_mod.Torrent) !void {
            const loaded = &session.session.?;
            if (saved.file_priorities.len > 0) {
                session.file_priorities = prioritiesOf(self.allocator, &loaded.metainfo, saved.file_priorities) catch |err| {
                    if (err == error.TorrentDamaged) self.store.damaged_field = "file_priorities";
                    return err;
                };
            }
            if (saved.unverified_pieces.len > 0) {
                // A list of the wrong length says nothing about single pieces.
                if (saved.unverified_pieces.len != Bitfield.byteCount(session.piece_count)) {
                    session.startup_recheck_requested = true;
                    session.doubt_dirty = true;
                } else {
                    session.unverified_pieces = try Bitfield.init(self.allocator, session.piece_count);
                    session.unverified_pieces.?.importBitfield(saved.unverified_pieces);
                    session.doubt_dirty = true;
                }
            }

            if (saved.unchecked_pieces.len > 0) {
                if (saved.unchecked_pieces.len != Bitfield.byteCount(session.piece_count)) {
                    session.startup_recheck_requested = true;
                    session.doubt_dirty = true;
                } else {
                    session.unchecked = .{ .pieces = try Bitfield.init(self.allocator, session.piece_count) };
                    session.unchecked.?.pieces.importBitfield(saved.unchecked_pieces);
                }
            }

            const stats = try self.store.loadTransferStats(saved.info_hash);
            session.baseline_uploaded = stats.total_uploaded;
            session.baseline_downloaded = stats.total_downloaded;
            session.baseline_wasted = stats.total_wasted;
            session.saved_totals = stats;

            // Before that no piece can have been written.
            if (!saved.files_created) return;
            var pieces = try Bitfield.init(self.allocator, session.piece_count);
            _ = self.store.loadPieces(saved.info_hash, &pieces) catch |err| {
                pieces.deinit(self.allocator);
                return err;
            };
            try session.setFinishedPieces(pieces);
        }
    };
}

test "saved priorities of padding files are dropped" {
    const path = [_][]const u8{"x"};
    const files = [_]Metainfo.File{
        .{ .length = 5, .path = &path },
        .{ .length = 5, .path = &path, .padding_before = 3 },
        .{ .length = 8, .path = &path },
    };
    const meta = Metainfo{
        .info_hash = @splat(0),
        .announce = null,
        .comment = null,
        .created_by = null,
        .name = "x",
        .piece_length = 8,
        .files = &files,
        .padding_at_end = 1,
    };
    const allocator = std.testing.allocator;
    const Restorer = TorrentRestorerOf(@import("../io/backend.zig").RealIO);
    for ([_][]const u8{ &.{ 0, 6, 7 }, &.{ 0, 1, 6, 7, 1 } }) |saved| {
        const priorities = try Restorer.prioritiesOf(allocator, &meta, saved);
        defer allocator.free(priorities);
        try std.testing.expectEqualSlices(u8, &.{ 0, 6, 7 }, priorities);
    }
    try std.testing.expectError(error.TorrentDamaged, Restorer.prioritiesOf(allocator, &meta, &.{ 0, 1, 6, 7 }));
}
