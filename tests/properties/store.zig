//! The torrent store against a model of it in memory.

const std = @import("std");
const fs = @import("fs_compat");
const varuna = @import("varuna");
const hegel = @import("hegel");
const harness = @import("harness.zig");
const inputs = @import("inputs.zig");
const Allocator = std.mem.Allocator;
const TestCase = hegel.TestCase;
const gen = hegel.gen;
const store_mod = varuna.storage.torrent_store;
const TorrentStore = store_mod.TorrentStore;
const Torrent = store_mod.Torrent;
const Patch = store_mod.Patch;
const Change = store_mod.Change;
const InfoHash = store_mod.InfoHash;

const piece_count = 20;

/// Few torrents and few names, so that changes meet.
const Hash = struct {
    pub const Value = InfoHash;
    pub fn generate(_: Hash, tc: *TestCase) hegel.DrawError!InfoHash {
        return @splat(try tc.draw(gen.integers(u8, .{ .max = 3 })));
    }
};

const Name = struct {
    pub const Value = []const u8;
    pub fn generate(_: Name, tc: *TestCase) hegel.DrawError![]const u8 {
        if (try tc.draw(gen.weightedBooleans(0.7))) return tc.draw(gen.sampledFrom([]const u8, &.{ "a", "b", "A", "a'b" }));
        return inputs.concat(tc, &.{ "x", try tc.draw(inputs.Text{ .max = 20 }) });
    }
};

/// A value for a field of `Patch` with this name and type.
fn drawField(tc: *TestCase, comptime name: []const u8, comptime T: type) hegel.DrawError!T {
    const is = struct {
        fn is(comptime other: []const u8) bool {
            return comptime std.mem.eql(u8, name, other);
        }
    }.is;
    if (T == []const u8) {
        if (comptime is("metainfo")) return tc.draw(Name{});
        if (comptime is("save_path") or is("move_target") or is("download_path") or is("final_path")) {
            const path = try tc.draw(Name{});
            return if (std.mem.findScalar(u8, path, 0) == null) path else "a";
        }
        if (comptime is("file_priorities")) return tc.draw(gen.lists(gen.integers(u8, .{ .max = 7 }), .{ .max_size = 4 }));
        if (comptime is("category")) return if (try tc.draw(gen.booleans())) tc.draw(Name{}) else "";
        return tc.draw(inputs.Text{ .max = 20 });
    }
    if (T == []const []const u8) {
        const names = try tc.draw(gen.lists(Name{}, .{ .max_size = 3 }));
        return sortedSet(names);
    }
    if (T == []const varuna.storage.resume_state.TrackerOverride) {
        const count = try tc.draw(gen.integers(usize, .{ .max = 2 }));
        const trackers = inputs.oom(tc.allocator().alloc(varuna.storage.resume_state.TrackerOverride, count));
        for (trackers, 0..) |*tracker, i| tracker.* = .{
            .url = ([_][]const u8{ "http://a/announce", "udp://b" })[i],
            .tier = @intCast(i),
            .action = "edit",
            .orig_url = if (try tc.draw(gen.booleans())) try tc.draw(inputs.Text{ .max = 10 }) else null,
        };
        return trackers;
    }
    return switch (@typeInfo(T)) {
        .bool => tc.draw(gen.booleans()),
        .@"enum" => tc.draw(gen.sampledFrom(T, std.enums.values(T))),
        .float => @floatFromInt(try tc.draw(gen.integers(i8, .{}))),
        // SQLite has no unsigned type.
        .int => tc.draw(gen.integers(T, .{ .max = std.math.maxInt(i64) })),
        else => @compileError("no values for " ++ @typeName(T)),
    };
}

/// The store returns tags in order, each once.
fn sortedSet(names: []const []const u8) []const []const u8 {
    const list = @constCast(names);
    std.mem.sort([]const u8, list, {}, struct {
        fn less(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    }.less);
    var kept: usize = 0;
    for (list) |name| {
        if (kept > 0 and std.mem.eql(u8, list[kept - 1], name)) continue;
        list[kept] = name;
        kept += 1;
    }
    return list[0..kept];
}

const AnyChange = struct {
    pub const Value = Change;
    pub fn generate(_: AnyChange, tc: *TestCase) hegel.DrawError!Change {
        const info_hash = try tc.draw(Hash{});
        switch (try tc.draw(gen.sampledFrom(std.meta.Tag(Change), &.{
            .add,           .add,            .update,          .update,                          .remove,             .deletion_done,    .move_in_queue, .swap_in_queue,
            .pieces_added,  .pieces_checked, .transfer_stats,  .transfer_stats,                  .transfer_stats,     .category_removed, .tag_removed,   .dht_searches,
            .suspect_added, .suspect_added,  .suspect_removed, .suspects_of_other_boots_removed, .deletion_selection,
        }))) {
            .add => {
                var torrent: Torrent = .{ .info_hash = info_hash, .source = undefined, .name = "", .save_path = "", .added_on = 0 };
                inline for (comptime std.meta.fieldNames(Torrent)) |name| {
                    if (comptime std.mem.eql(u8, name, "info_hash") or std.mem.eql(u8, name, "source")) continue;
                    @field(torrent, name) = try drawField(tc, name, @FieldType(Torrent, name));
                }
                const source = try tc.draw(Name{});
                torrent.source = if (try tc.draw(gen.booleans())) .{ .magnet = source } else .{ .metainfo = source };
                return .{ .add = .{ .torrent = torrent, .top_of_queue = try tc.draw(gen.booleans()) } };
            },
            .update => {
                var patch: Patch = .{};
                inline for (comptime std.meta.fieldNames(Patch)) |name| {
                    if (try tc.draw(gen.weightedBooleans(0.2))) @field(patch, name) = try drawField(tc, name, std.meta.Child(@FieldType(Patch, name)));
                }
                return .{ .update = .{ .info_hash = info_hash, .patch = patch } };
            },
            .remove => return .{ .remove = .{
                .info_hash = info_hash,
                .delete_files = try tc.draw(gen.booleans()),
                .exclusive_paths = if (try tc.draw(gen.booleans())) try tc.draw(Name{}) else null,
            } },
            .deletion_done => return .{ .deletion_done = .{ .info_hash = info_hash, .save_path = try drawField(tc, "save_path", []const u8) } },
            .deletion_selection => return .{ .deletion_selection = .{
                .deletion = .{ .info_hash = info_hash, .save_path = try drawField(tc, "save_path", []const u8) },
                .exclusive_paths = try tc.draw(Name{}),
            } },
            .move_in_queue => return .{ .move_in_queue = .{ .info_hash = info_hash, .to = if (try tc.draw(gen.booleans())) .top else .bottom } },
            .swap_in_queue => return .{ .swap_in_queue = .{ info_hash, try tc.draw(Hash{}) } },
            .pieces_added => return .{ .pieces_added = .{ .info_hash = info_hash, .pieces = try pieces(tc) } },
            .pieces_checked => return .{ .pieces_checked = .{ .info_hash = info_hash, .pieces = try pieces(tc) } },
            .transfer_stats => return .{ .transfer_stats = .{ .info_hash = info_hash, .totals = .{
                .total_uploaded = try drawField(tc, "", u64),
                .total_downloaded = try drawField(tc, "", u64),
                .total_wasted = try drawField(tc, "", u64),
            } } },
            .dht_searches => {
                const searches = inputs.oom(tc.allocator().alloc(Change.Search, 2));
                for (searches) |*search| search.* = .{ .info_hash = try tc.draw(Hash{}), .time = try drawField(tc, "", i64) };
                return .{ .dht_searches = searches };
            },
            .suspect_added => return .{ .suspect_added = try suspect(tc, info_hash) },
            .suspect_removed => return .{ .suspect_removed = try suspect(tc, info_hash) },
            .suspects_of_other_boots_removed => return .{ .suspects_of_other_boots_removed = try tc.draw(gen.sampledFrom([]const u8, &.{ "a", "b" })) },
            .category_removed => return .{ .category_removed = try tc.draw(Name{}) },
            .tag_removed => return .{ .tag_removed = try tc.draw(Name{}) },
            .category_saved, .category_policy, .tag_saved, .bans, .ban_added, .preferences => unreachable,
        }
    }

    fn suspect(tc: *TestCase, info_hash: InfoHash) hegel.DrawError!store_mod.Suspect {
        return .{ .info_hash = info_hash, .path = try drawField(tc, "save_path", []const u8), .boot_id = try tc.draw(gen.sampledFrom([]const u8, &.{ "a", "b" })) };
    }

    fn pieces(tc: *TestCase) hegel.DrawError![]const u32 {
        return tc.draw(gen.lists(gen.integers(u32, .{ .max = piece_count - 1 }), .{ .max_size = 6 }));
    }
};

const Model = struct {
    a: Allocator,
    /// In the order of the queue.
    torrents: std.ArrayList(Entry) = .empty,
    deletions: std.ArrayList(store_mod.PendingDeletion) = .empty,
    /// In the order of info-hash and path.
    suspects: std.ArrayList(store_mod.Suspect) = .empty,

    const Entry = struct {
        torrent: Torrent,
        pieces: std.StaticBitSet(piece_count) = .empty,
        stats: varuna.storage.resume_state.TransferStats = .{},
    };

    fn find(self: *Model, info_hash: InfoHash) ?usize {
        for (self.torrents.items, 0..) |entry, i| if (std.mem.eql(u8, &entry.torrent.info_hash, &info_hash)) return i;
        return null;
    }

    fn apply(self: *Model, change: Change) void {
        switch (change) {
            .add => |add| {
                // What it had stays, if the new one has a default there.
                var entry: Entry = .{ .torrent = add.torrent };
                if (self.find(add.torrent.info_hash)) |i| {
                    const old = self.torrents.orderedRemove(i);
                    entry.stats = old.stats;
                    const default: Torrent = .{ .info_hash = undefined, .source = undefined, .name = "", .save_path = "", .added_on = 0 };
                    inline for (.{ "category", "tags", "trackers" }) |name| {
                        if (@field(add.torrent, name).len == 0) @field(entry.torrent, name) = @field(old.torrent, name);
                    }
                    inline for (.{ "dl_limit", "ul_limit", "ratio_limit", "seeding_time_limit", "inactive_seeding_time_limit", "share_limit_action", "completed_on" }) |name| {
                        if (@field(add.torrent, name) == @field(default, name)) @field(entry.torrent, name) = @field(old.torrent, name);
                    }
                }
                self.forgetDeletions(add.torrent.info_hash, null);
                inputs.oom(self.torrents.insert(self.a, if (add.top_of_queue) 0 else self.torrents.items.len, entry));
            },
            .update => |update| {
                const torrent = &self.torrents.items[self.find(update.info_hash) orelse return].torrent;
                inline for (comptime std.meta.fieldNames(Patch)) |name| {
                    if (@field(update.patch, name)) |value| {
                        if (comptime std.mem.eql(u8, name, "metainfo")) torrent.source = .{ .metainfo = value } else @field(torrent, name) = value;
                    }
                }
            },
            .remove => |remove| {
                const entry = self.torrents.orderedRemove(self.find(remove.info_hash) orelse return);
                if (remove.delete_files and entry.torrent.source == .metainfo) inputs.oom(self.deletions.append(self.a, .{
                    .info_hash = remove.info_hash,
                    .save_path = entry.torrent.save_path,
                    .metainfo = entry.torrent.source.metainfo,
                    .exclusive_paths = remove.exclusive_paths,
                }));
            },
            .deletion_done => |deletion| self.forgetDeletions(deletion.info_hash, deletion.save_path),
            .deletion_selection => |selection| {
                for (self.deletions.items) |*deletion| {
                    if (std.mem.eql(u8, &deletion.info_hash, &selection.deletion.info_hash) and
                        std.mem.eql(u8, deletion.save_path, selection.deletion.save_path))
                        deletion.exclusive_paths = selection.exclusive_paths;
                }
            },
            .move_in_queue => |move| {
                const entry = self.torrents.orderedRemove(self.find(move.info_hash) orelse return);
                inputs.oom(self.torrents.insert(self.a, if (move.to == .top) 0 else self.torrents.items.len, entry));
            },
            .swap_in_queue => |pair| std.mem.swap(
                Entry,
                &self.torrents.items[self.find(pair[0]) orelse return],
                &self.torrents.items[self.find(pair[1]) orelse return],
            ),
            .pieces_added => |added| {
                const entry = &self.torrents.items[self.find(added.info_hash) orelse return];
                for (added.pieces) |piece| entry.pieces.set(piece);
            },
            .pieces_checked => |checked| {
                const entry = &self.torrents.items[self.find(checked.info_hash) orelse return];
                entry.pieces = .empty;
                for (checked.pieces) |piece| entry.pieces.set(piece);
                entry.torrent.needs_recheck = false;
                entry.torrent.unverified_pieces = "";
                entry.torrent.unchecked_pieces = "";
            },
            .transfer_stats => |stats| self.torrents.items[self.find(stats.info_hash) orelse return].stats = stats.totals,
            .dht_searches => |searches| for (searches) |search| {
                self.torrents.items[self.find(search.info_hash) orelse continue].torrent.dht_searched_on = search.time;
            },
            .suspect_added => |added| {
                self.removeSuspect(added);
                var i: usize = 0;
                while (i < self.suspects.items.len and orderOf(self.suspects.items[i], added) == .lt) i += 1;
                inputs.oom(self.suspects.insert(self.a, i, added));
            },
            .suspect_removed => |removed| self.removeSuspect(removed),
            .suspects_of_other_boots_removed => |boot_id| {
                var i: usize = 0;
                while (i < self.suspects.items.len) {
                    if (std.mem.eql(u8, self.suspects.items[i].boot_id, boot_id)) i += 1 else _ = self.suspects.orderedRemove(i);
                }
            },
            .category_removed => |name| for (self.torrents.items) |*entry| {
                if (std.mem.eql(u8, entry.torrent.category, name)) entry.torrent.category = "";
            },
            .tag_removed => |name| for (self.torrents.items) |*entry| {
                const tags = inputs.oom(self.a.dupe([]const u8, entry.torrent.tags));
                var kept: usize = 0;
                for (tags) |tag| {
                    if (std.mem.eql(u8, tag, name)) continue;
                    tags[kept] = tag;
                    kept += 1;
                }
                entry.torrent.tags = tags[0..kept];
            },
            .category_saved, .category_policy, .tag_saved, .bans, .ban_added, .preferences => unreachable,
        }
    }

    fn orderOf(a: store_mod.Suspect, b: store_mod.Suspect) std.math.Order {
        const by_hash = std.mem.order(u8, &a.info_hash, &b.info_hash);
        return if (by_hash == .eq) std.mem.order(u8, a.path, b.path) else by_hash;
    }

    fn removeSuspect(self: *Model, removed: store_mod.Suspect) void {
        for (self.suspects.items, 0..) |suspect, i| if (orderOf(suspect, removed) == .eq) {
            _ = self.suspects.orderedRemove(i);
            return;
        };
    }

    fn forgetDeletions(self: *Model, info_hash: InfoHash, save_path: ?[]const u8) void {
        var i = self.deletions.items.len;
        while (i > 0) {
            i -= 1;
            const deletion = self.deletions.items[i];
            if (save_path) |path| if (!std.mem.eql(u8, deletion.save_path, path)) continue;
            if (std.mem.eql(u8, &deletion.info_hash, &info_hash)) _ = self.deletions.orderedRemove(i);
        }
    }

    fn expect(self: *Model, a: Allocator, tc: *TestCase, store: *TorrentStore) !void {
        var arena: std.heap.ArenaAllocator = .init(a);
        defer arena.deinit();
        const list = try store.list(arena.allocator());
        try tc.expectEqual(self.torrents.items.len, list.len);
        for (self.torrents.items, list) |entry, info_hash| {
            try tc.expectEqual(entry.torrent.info_hash, info_hash);
            try std.testing.expectEqualDeep(entry.torrent, try store.load(arena.allocator(), info_hash));
            try std.testing.expectEqualDeep(entry.stats, try store.loadTransferStats(info_hash));
            var found: varuna.bitfield.Bitfield = try .init(arena.allocator(), piece_count);
            try tc.expectEqual(entry.pieces.count(), try store.loadPieces(info_hash, &found));
            for (0..piece_count) |i| try tc.expectEqual(entry.pieces.isSet(i), found.has(@intCast(i)));
        }
        try std.testing.expectEqualDeep(self.deletions.items, try store.pendingDeletions(arena.allocator()));
        try std.testing.expectEqualDeep(self.suspects.items, try store.suspects(arena.allocator()));
    }
};

test "the torrent store keeps what a list of changes leads to" {
    try harness.checkSlow(@src(), struct {
        fn property(tc: *TestCase) !void {
            const changes = try tc.draw(gen.lists(AnyChange{}, .{ .max_size = 25 }));
            // Where a transaction ends, and where the daemon restarts.
            const commits = inputs.oom(tc.allocator().alloc(enum { no, yes, reopen }, changes.len));
            for (commits) |*commit| commit.* = try tc.draw(gen.sampledFrom(@TypeOf(commit.*), &.{ .no, .no, .yes, .reopen }));
            // The files of a torrent are not removed twice at once.
            var model: Model = .{ .a = tc.allocator() };
            for (changes) |change| {
                model.apply(change);
                try tc.assume(model.deletions.items.len < 2 or !std.mem.eql(u8, &model.deletions.items[0].info_hash, &model.deletions.items[model.deletions.items.len - 1].info_hash));
            }
            try harness.call(tc, 1 << 20, agrees, .{ tc, changes, commits });
        }
        fn agrees(a: Allocator, tc: *TestCase, changes: []const Change, commits: anytype) !void {
            var tmp = fs.tmpDir(.{});
            defer tmp.cleanup();
            var buffer: [100]u8 = undefined;
            // The store waits for the disk at each commit, so stay in memory if possible.
            const in_memory = try std.fmt.bufPrint(&buffer, "/dev/shm/varuna-{s}", .{tmp.sub_path});
            defer fs.cwd().deleteTree(in_memory) catch {};
            var path_buffer: [120]u8 = undefined;
            const path = if (fs.cwd().makeDir(in_memory))
                try std.fmt.bufPrintSentinel(&path_buffer, "{s}/resume.db", .{in_memory}, 0)
            else |_|
                try std.fmt.bufPrintSentinel(&path_buffer, ".zig-cache/tmp/{s}/resume.db", .{tmp.sub_path}, 0);

            var model: Model = .{ .a = tc.allocator() };
            var store: TorrentStore = try .open(path);
            defer store.close();
            var first: usize = 0;
            for (changes, commits, 1..) |change, commit, end| {
                model.apply(change);
                if (commit == .no and end < changes.len) continue;
                try store.apply(changes[first..end]);
                first = end;
                if (commit == .reopen or end == changes.len) {
                    const next: TorrentStore = try .open(path);
                    store.close();
                    store = next;
                }
                try model.expect(a, tc, &store);
            }
        }
    }.property);
}

test "the torrent store reopens the exact narrowed deletion selection" {
    try harness.checkSlow(@src(), struct {
        fn property(tc: *TestCase) !void {
            const first = try tc.draw(Name{});
            const second = try tc.draw(Name{});
            const proposed = try tc.draw(Name{});
            const initial_paths = inputs.concat(tc, &.{ first, "\x00", second, "\x00" });
            const selection = inputs.concat(tc, &.{ proposed, "\x00" });
            try harness.call(tc, 1 << 20, reopens, .{ tc, initial_paths, selection });
        }

        fn reopens(a: Allocator, tc: *TestCase, initial_paths: []const u8, selection: []const u8) !void {
            var tmp = fs.tmpDir(.{});
            defer tmp.cleanup();
            var path_buffer: [120]u8 = undefined;
            const path = try std.fmt.bufPrintSentinel(&path_buffer, ".zig-cache/tmp/{s}/resume.db", .{tmp.sub_path}, 0);
            const torrent: Torrent = .{
                .info_hash = @splat(0),
                .source = .{ .metainfo = "manifest" },
                .name = "files",
                .save_path = "/data",
                .added_on = 1,
            };
            var other = torrent;
            other.info_hash = @splat(1);
            const initial: []const Change = &.{
                .{ .add = .{ .torrent = torrent } },
                .{ .add = .{ .torrent = other } },
                .{ .remove = .{ .info_hash = torrent.info_hash, .delete_files = true, .exclusive_paths = initial_paths } },
                .{ .remove = .{ .info_hash = other.info_hash, .delete_files = true } },
            };
            const too_early: Change = .{ .deletion_selection = .{
                .deletion = .{ .info_hash = torrent.info_hash, .save_path = "/elsewhere" },
                .exclusive_paths = selection,
            } };
            const changed: Change = .{ .deletion_selection = .{
                .deletion = .{ .info_hash = torrent.info_hash, .save_path = torrent.save_path },
                .exclusive_paths = selection,
            } };
            {
                var store = try TorrentStore.open(path);
                defer store.close();
                try store.apply(initial);
                try store.apply(&.{too_early});
                var arena: std.heap.ArenaAllocator = .init(a);
                defer arena.deinit();
                const saved = try store.pendingDeletions(arena.allocator());
                try tc.expectEqual(@as(usize, 2), saved.len);
                try std.testing.expectEqualStrings(initial_paths, saved[0].exclusive_paths.?);
                try std.testing.expectEqual(null, saved[1].exclusive_paths);
                try store.apply(&.{changed});
            }
            var store = try TorrentStore.open(path);
            defer store.close();
            var arena: std.heap.ArenaAllocator = .init(a);
            defer arena.deinit();
            const saved = try store.pendingDeletions(arena.allocator());
            try tc.expectEqual(@as(usize, 2), saved.len);
            try std.testing.expectEqualStrings(selection, saved[0].exclusive_paths.?);
            try std.testing.expectEqual(null, saved[1].exclusive_paths);
        }
    }.property);
}
