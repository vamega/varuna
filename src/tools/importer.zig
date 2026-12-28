//! Offline, read-only dry-run inspector for qBittorrent and rTorrent
//! collections (`varuna-tools import`).
//!
//! This module never opens a socket, starts the daemon, or touches payload
//! bytes. Inspection is read-only; the opt-in apply path writes only to the
//! explicit target resume DB. Payload validation uses `stat` only.
//!
//! Every path computation keeps the resolved root non-empty before touching
//! the filesystem, and every source file read has a fixed byte bound.

const std = @import("std");
const bencode = @import("../torrent/bencode.zig");
const metainfo_mod = @import("../torrent/metainfo.zig");
const layout_mod = @import("../torrent/layout.zig");
const manifest_mod = @import("../storage/manifest.zig");
const sqlite = @import("../storage/sqlite3.zig");
const store_mod = @import("../storage/torrent_store.zig");
const categories = @import("../daemon/categories.zig");
const Bitfield = @import("../bitfield.zig").Bitfield;
const ShareLimitAction = @import("../share_limit_action.zig").ShareLimitAction;
const http_text = @import("../net/http_text.zig");
const fs = @import("fs_compat");

pub const max_state_bytes: usize = 16 * 1024 * 1024;
pub const max_torrent_bytes: usize = 16 * 1024 * 1024;

pub const SourceClient = enum {
    qbittorrent,
    rtorrent,

    pub fn name(self: SourceClient) []const u8 {
        return switch (self) {
            .qbittorrent => "qbittorrent",
            .rtorrent => "rtorrent",
        };
    }
};

pub const From = enum { auto, qbittorrent, rtorrent };
pub const Format = enum { human, json };
pub const StartState = enum { stopped, preserve };
pub const Outcome = enum {
    not_applied,
    imported,
    skipped_existing,
    skipped_duplicate,
    skipped_conflict,
    skipped_incomplete,
    skipped_unparseable,
    failed,

    pub fn label(self: Outcome) []const u8 {
        return switch (self) {
            .not_applied => "not_applied",
            .imported => "imported",
            .skipped_existing => "skipped_existing",
            .skipped_duplicate => "skipped_duplicate",
            .skipped_conflict => "skipped_conflict",
            .skipped_incomplete => "skipped_incomplete",
            .skipped_unparseable => "skipped_unparseable",
            .failed => "failed",
        };
    }
};

pub const RawTracker = struct {
    url: []const u8,
    tier: u32,
};

pub const PathMap = struct {
    from: []const u8,
    to: []const u8,
};

pub const Options = struct {
    source_dir: []const u8,
    from: From = .auto,
    path_maps: []const PathMap = &.{},
    resume_db: ?[]const u8 = null,
    format: Format = .human,
    limit: ?usize = null,
    apply: bool = false,
    start_state: StartState = .stopped,
    include_incomplete: bool = false,
    batch_size: usize = 64,
    atomic: bool = false,
};

pub const DataStatus = enum {
    ready,
    missing_files,
    size_mismatch,
    renamed_conflict,
    unparseable,

    pub fn label(self: DataStatus) []const u8 {
        return switch (self) {
            .ready => "ready",
            .missing_files => "missing_files",
            .size_mismatch => "size_mismatch",
            .renamed_conflict => "renamed_conflict",
            .unparseable => "unparseable",
        };
    }
};

pub const Warning = struct {
    code: []const u8,
    message: []const u8,
};

pub const Entry = struct {
    source_client: SourceClient,
    source_file: []const u8,
    torrent_file: []const u8,
    info_hash: []const u8 = "",
    info_hash_v2: []const u8 = "",
    /// Internal identity bytes; not emitted directly.
    info_hash_bytes: ?[20]u8 = null,
    /// Absolute manifest paths used for cross-seed detection; not emitted.
    file_paths: []const []const u8 = &.{},
    name: []const u8 = "",
    version: []const u8 = "",
    multi_file: bool = false,
    total_size: u64 = 0,
    file_count: usize = 0,
    original_save_path: []const u8 = "",
    save_path: []const u8 = "",
    download_path: []const u8 = "",
    category: []const u8 = "",
    tags: []const []const u8 = &.{},
    paused: bool = false,
    sequential_download: bool = false,
    super_seeding: bool = false,
    content_layout: []const u8 = "",
    /// Normalized Varuna file priorities: 0 skip, 1 normal, 6 high, 7 maximum.
    file_priorities: []const u8 = "",
    skipped_files: usize = 0,
    dl_limit: u64 = 0,
    ul_limit: u64 = 0,
    ratio_limit: f64 = -2,
    seeding_time_limit: i64 = -2,
    inactive_seeding_time_limit: i64 = -2,
    share_limit_action: ShareLimitAction = .default,
    trackers: []const []const u8 = &.{},
    /// Unredacted source URLs are retained only for the apply path and are
    /// deliberately excluded from both report formats.
    raw_trackers: []const RawTracker = &.{},
    total_uploaded: u64 = 0,
    total_downloaded: u64 = 0,
    added_time: i64 = 0,
    completed_time: i64 = 0,
    started_time: i64 = 0,
    active_time: i64 = 0,
    seeding_time: i64 = 0,
    pieces_done: u32 = 0,
    piece_count: u32 = 0,
    resume_completed_bytes: u64 = 0,
    resume_latest_mtime: i64 = 0,
    files_present: usize = 0,
    files_missing: usize = 0,
    files_wrong_size: usize = 0,
    bytes_present: u64 = 0,
    bytes_missing: u64 = 0,
    data_status: DataStatus = .unparseable,
    eligible_for_skip_checking: bool = false,
    already_imported: bool = false,
    shared_paths: usize = 0,
    warnings: []const Warning = &.{},
    outcome: Outcome = .not_applied,
};

pub const Summary = struct {
    source_client: SourceClient,
    discovered: usize,
    inspected: usize,
    ready_for_skip_checking: usize,
    already_imported: usize,
    missing_files: usize,
    size_mismatch: usize,
    renamed_conflict: usize,
    unparseable: usize,
    malformed_entries: usize,
    with_warnings: usize,
    warnings_total: usize,
    duplicate_info_hashes: usize,
    shared_file_paths: usize,
    orphan_torrents: usize,
    imported: usize = 0,
    skipped_existing: usize = 0,
    skipped_duplicate: usize = 0,
    skipped_conflict: usize = 0,
    skipped_incomplete: usize = 0,
    skipped_unparseable: usize = 0,
    failed: usize = 0,
};

pub const Report = struct {
    summary: Summary,
    orphans: []const []const u8,
    warnings: []const Warning,
    entries: []const Entry,
    applied: bool = false,
};

const MutableEntry = struct {
    entry: Entry,
    warnings: std.ArrayList(Warning) = .empty,
};

const EntryFieldContext = struct {
    arena: std.mem.Allocator,
    source_dir: []const u8,
    names: []const []const u8,
    options: *const Options,
};

pub fn inspect(arena: std.mem.Allocator, options: Options) !Report {
    var dir = fs.cwd().openDir(options.source_dir, .{ .iterate = true }) catch
        return error.SourceDirectoryNotFound;
    defer dir.close();

    var names: std.ArrayList([]const u8) = .empty;
    var it = dir.iterate();
    while (try it.next()) |item| {
        if (item.kind == .directory) continue;
        try names.append(arena, try arena.dupe(u8, item.name));
    }
    std.mem.sort([]const u8, names.items, {}, struct {
        fn lessThan(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.lessThan);

    const has_qbit = hasSuffix(names.items, ".fastresume");
    const has_rtorrent = hasSuffix(names.items, ".torrent.rtorrent");
    const client: SourceClient = switch (options.from) {
        .auto => blk: {
            if (has_qbit and has_rtorrent) return error.AmbiguousSourceClient;
            if (!has_qbit and !has_rtorrent) return error.NoTorrentsFound;
            break :blk if (has_qbit) .qbittorrent else .rtorrent;
        },
        .qbittorrent => .qbittorrent,
        .rtorrent => .rtorrent,
    };

    var state_files: std.ArrayList([]const u8) = .empty;
    for (names.items) |name| {
        const matches = switch (client) {
            .qbittorrent => std.mem.endsWith(u8, name, ".fastresume"),
            .rtorrent => std.mem.endsWith(u8, name, ".torrent.rtorrent"),
        };
        if (matches) try state_files.append(arena, name);
    }
    if (state_files.items.len == 0) return error.NoTorrentsFound;

    var orphans: std.ArrayList([]const u8) = .empty;
    var top_warnings: std.ArrayList(Warning) = .empty;
    for (names.items) |name| {
        if (!std.mem.endsWith(u8, name, ".torrent")) continue;
        const paired = switch (client) {
            .qbittorrent => blk: {
                const stem = name[0 .. name.len - ".torrent".len];
                const state_name = try std.fmt.allocPrint(arena, "{s}.fastresume", .{stem});
                break :blk hasName(names.items, state_name);
            },
            .rtorrent => blk: {
                const state_name = try std.fmt.allocPrint(arena, "{s}.rtorrent", .{name});
                break :blk hasName(names.items, state_name);
            },
        };
        if (paired) continue;
        try orphans.append(arena, name);
        try top_warnings.append(arena, .{
            .code = "orphan_torrent",
            .message = try std.fmt.allocPrint(arena, "torrent file {s} has no matching client state file", .{name}),
        });
    }

    const resume_hashes: ?std.AutoHashMap([20]u8, void) = if (options.resume_db) |path|
        try loadResumeInfoHashes(arena, path)
    else
        null;

    const inspect_count = @min(state_files.items.len, options.limit orelse state_files.items.len);
    var entries: std.ArrayList(MutableEntry) = .empty;
    try entries.ensureTotalCapacity(arena, inspect_count);

    for (state_files.items[0..inspect_count]) |state_name| {
        var item_arena_state = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer item_arena_state.deinit();
        const item_arena = item_arena_state.allocator();
        const field_ctx: EntryFieldContext = .{
            .arena = item_arena,
            .source_dir = options.source_dir,
            .names = names.items,
            .options = &options,
        };
        const inspected: MutableEntry = switch (client) {
            .qbittorrent => try inspectQbittorrent(&field_ctx, state_name),
            .rtorrent => try inspectRtorrent(&field_ctx, state_name),
        };
        var mutable = try cloneMutableEntry(arena, inspected);
        if (resume_hashes) |hashes| {
            if (mutable.entry.info_hash_bytes) |hash| {
                if (hashes.contains(hash)) mutable.entry.already_imported = true;
            }
        }
        try entries.append(arena, mutable);
    }

    const duplicate_groups = try markDuplicateHashes(arena, entries.items);
    const shared_paths = try markSharedPaths(arena, entries.items);

    var summary: Summary = .{
        .source_client = client,
        .discovered = state_files.items.len,
        .inspected = entries.items.len,
        .ready_for_skip_checking = 0,
        .already_imported = 0,
        .missing_files = 0,
        .size_mismatch = 0,
        .renamed_conflict = 0,
        .unparseable = 0,
        .malformed_entries = 0,
        .with_warnings = 0,
        .warnings_total = top_warnings.items.len,
        .duplicate_info_hashes = duplicate_groups,
        .shared_file_paths = shared_paths,
        .orphan_torrents = orphans.items.len,
    };

    const report_entries = try arena.alloc(Entry, entries.items.len);
    for (entries.items, 0..) |*mutable, i| {
        mutable.entry.warnings = try mutable.warnings.toOwnedSlice(arena);
        report_entries[i] = mutable.entry;

        const entry = &report_entries[i];
        if (entry.eligible_for_skip_checking) summary.ready_for_skip_checking += 1;
        if (entry.already_imported) summary.already_imported += 1;
        switch (entry.data_status) {
            .missing_files => summary.missing_files += 1,
            .size_mismatch => summary.size_mismatch += 1,
            .renamed_conflict => summary.renamed_conflict += 1,
            .unparseable => {
                summary.unparseable += 1;
                summary.malformed_entries += 1;
            },
            .ready => {},
        }
        if (entry.warnings.len > 0) summary.with_warnings += 1;
        summary.warnings_total += entry.warnings.len;
    }

    return .{
        .summary = summary,
        .orphans = try orphans.toOwnedSlice(arena),
        .warnings = try top_warnings.toOwnedSlice(arena),
        .entries = report_entries,
    };
}

/// Apply only to the explicit database selected by the caller. Each source
/// item's bytes and parsed metainfo live in a temporary arena; atomic mode
/// streams the writes through one SQLite transaction without retaining them.
pub fn apply(arena: std.mem.Allocator, report: *Report, options: Options) !void {
    if (!options.apply) return error.ApplyNotRequested;
    const db_path = options.resume_db orelse return error.ResumeDbRequired;
    if (options.batch_size == 0) return error.InvalidBatchSize;
    report.applied = true;
    const db_z = try std.fmt.allocPrintSentinel(arena, "{s}", .{db_path}, 0);
    var store = store_mod.TorrentStore.open(db_z) catch |err| {
        if (err == error.SqliteBusy or err == error.SqliteLocked or err == error.SqlitePragmaFailed)
            return error.DatabaseBusy;
        return err;
    };
    defer store.close();

    var seen_v1 = std.AutoHashMap([20]u8, void).init(arena);
    var seen_v2 = std.AutoHashMap([32]u8, void).init(arena);
    const indexes = try arena.alloc(usize, if (options.atomic) report.entries.len else options.batch_size);
    var batch_len: usize = 0;
    var transaction_open = false;
    defer if (transaction_open) store.rollbackBatch();

    if (options.atomic) {
        store.beginBatch() catch return error.DatabaseBusy;
        transaction_open = true;
    }

    for (report.entries, 0..) |entry, index| {
        const entries = @constCast(report.entries);
        if (entry.info_hash_bytes) |hash| {
            if (store.hasTorrentIdentity(hash, null) catch return error.DatabaseBusy) {
                entries[index].outcome = .skipped_existing;
                continue;
            }
            if (seen_v1.contains(hash)) {
                entries[index].outcome = .skipped_duplicate;
                continue;
            }
        }
        switch (entry.data_status) {
            .renamed_conflict => {
                entries[index].outcome = .skipped_conflict;
                continue;
            },
            .unparseable => {
                entries[index].outcome = .skipped_unparseable;
                continue;
            },
            .missing_files, .size_mismatch => if (!options.include_incomplete) {
                entries[index].outcome = .skipped_incomplete;
                continue;
            },
            .ready => {},
        }

        var item_arena_state = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer item_arena_state.deinit();
        const item_arena = item_arena_state.allocator();
        const torrent_path = try fs.path.join(item_arena, &.{ options.source_dir, entry.torrent_file });
        const torrent_bytes = fs.cwd().readFileAlloc(item_arena, torrent_path, max_torrent_bytes) catch {
            entries[index].outcome = .skipped_unparseable;
            continue;
        };
        const meta = metainfo_mod.parse(item_arena, torrent_bytes) catch {
            entries[index].outcome = .skipped_unparseable;
            continue;
        };
        const info_hash = entry.info_hash_bytes orelse {
            entries[index].outcome = .skipped_unparseable;
            continue;
        };
        if (!std.mem.eql(u8, &meta.info_hash, &info_hash)) {
            entries[index].outcome = .skipped_unparseable;
            continue;
        }
        if (try store.hasTorrentIdentity(info_hash, meta.info_hash_v2)) {
            entries[index].outcome = .skipped_existing;
            continue;
        }
        if (seen_v1.contains(info_hash) or (meta.info_hash_v2 != null and seen_v2.contains(meta.info_hash_v2.?))) {
            entries[index].outcome = .skipped_duplicate;
            continue;
        }

        const apply_status = try revalidateEntry(item_arena, entry, meta);
        const incomplete = apply_status != .ready;
        if (apply_status == .renamed_conflict or apply_status == .unparseable) {
            entries[index].outcome = if (apply_status == .renamed_conflict) .skipped_conflict else .skipped_unparseable;
            continue;
        }
        if (incomplete and !options.include_incomplete) {
            entries[index].outcome = .skipped_incomplete;
            continue;
        }

        if (!transaction_open) {
            store.beginBatch() catch {
                entries[index].outcome = .failed;
                markRemainingFailed(entries, index + 1);
                break;
            };
            transaction_open = true;
        }
        indexes[batch_len] = index;
        batch_len += 1;
        try seen_v1.put(info_hash, {});
        if (meta.info_hash_v2) |v2| try seen_v2.put(v2, {});

        const exists_now = store.hasTorrentIdentity(info_hash, meta.info_hash_v2) catch {
            store.rollbackBatch();
            transaction_open = false;
            markFailed(entries, indexes[0..batch_len]);
            batch_len = 0;
            markRemainingFailed(entries, index + 1);
            break;
        };
        if (exists_now) {
            entries[index].outcome = .skipped_existing;
            batch_len -= 1;
            continue;
        }
        applyEntryChanges(item_arena, &store, entry, meta, torrent_bytes, incomplete, options) catch {
            store.rollbackBatch();
            transaction_open = false;
            markFailed(entries, indexes[0..batch_len]);
            batch_len = 0;
            if (options.atomic) {
                markRemainingFailed(entries, index + 1);
                break;
            }
            continue;
        };

        if (!options.atomic and batch_len == options.batch_size) {
            if (store.commitBatch()) |_| {
                markImported(entries, indexes[0..batch_len]);
            } else |_| {
                store.rollbackBatch();
                markFailed(entries, indexes[0..batch_len]);
            }
            batch_len = 0;
            transaction_open = false;
        }
    }

    if (transaction_open and batch_len > 0) {
        if (store.commitBatch()) |_| {
            markImported(@constCast(report.entries), indexes[0..batch_len]);
        } else |_| {
            store.rollbackBatch();
            markFailed(@constCast(report.entries), indexes[0..batch_len]);
            if (options.atomic) markRemainingFailed(@constCast(report.entries), 0);
        }
    } else if (transaction_open) {
        store.commitBatch() catch store.rollbackBatch();
    }
    recountOutcomes(report);
}

fn markImported(entries: []Entry, indexes: []const usize) void {
    for (indexes) |index| entries[index].outcome = .imported;
}

fn markFailed(entries: []Entry, indexes: []const usize) void {
    for (indexes) |index| entries[index].outcome = .failed;
}

fn markRemainingFailed(entries: []Entry, start: usize) void {
    for (entries[start..]) |*entry| if (entry.outcome == .not_applied) {
        entry.outcome = .failed;
    };
}

fn recountOutcomes(report: *Report) void {
    report.summary.imported = 0;
    report.summary.skipped_existing = 0;
    report.summary.skipped_duplicate = 0;
    report.summary.skipped_conflict = 0;
    report.summary.skipped_incomplete = 0;
    report.summary.skipped_unparseable = 0;
    report.summary.failed = 0;
    for (report.entries) |entry| switch (entry.outcome) {
        .imported => report.summary.imported += 1,
        .skipped_existing => report.summary.skipped_existing += 1,
        .skipped_duplicate => report.summary.skipped_duplicate += 1,
        .skipped_conflict => report.summary.skipped_conflict += 1,
        .skipped_incomplete => report.summary.skipped_incomplete += 1,
        .skipped_unparseable => report.summary.skipped_unparseable += 1,
        .failed => report.summary.failed += 1,
        .not_applied => {},
    };
}

fn revalidateEntry(arena: std.mem.Allocator, entry: Entry, meta: metainfo_mod.Metainfo) !DataStatus {
    const layout = try layout_mod.build(arena, &meta);
    const manifest = manifest_mod.build(arena, entry.save_path, meta, layout) catch return .unparseable;
    var missing = false;
    var wrong_size = false;
    for (manifest.files, 0..) |file, index| {
        const stat = fs.cwd().statFile(file.full_path) catch {
            if (index >= entry.file_priorities.len or entry.file_priorities[index] != 0) missing = true;
            continue;
        };
        if (stat.kind != .file or stat.size != file.length) {
            if (index >= entry.file_priorities.len or entry.file_priorities[index] != 0) wrong_size = true;
        }
    }
    if (wrong_size) return .size_mismatch;
    if (missing) return .missing_files;
    return .ready;
}

fn canSkipCheck(meta: metainfo_mod.Metainfo) bool {
    if (meta.version != .v2) {
        const count = meta.pieceCount() catch return false;
        if (meta.pieces.len != @as(usize, count) * 20) return false;
    }
    if (meta.info_hash_v2 != null) {
        const files = meta.file_tree_v2 orelse return false;
        for (files) |file| {
            if (file.length == 0 or file.length <= meta.piece_length) continue;
            if (file.piece_layer == null) return false;
        }
    }
    return true;
}

fn applyEntryChanges(
    arena: std.mem.Allocator,
    store: *store_mod.TorrentStore,
    entry: Entry,
    meta: metainfo_mod.Metainfo,
    torrent_bytes: []const u8,
    incomplete: bool,
    options: Options,
) !void {
    if (entry.category.len > 0 and categories.isValidName(entry.category)) {
        try store.applyChange(.{ .category_saved = .{ .name = entry.category, .save_path = entry.save_path } });
    }
    for (entry.tags) |tag| if (tag.len > 0) {
        try store.applyChange(.{ .tag_saved = tag });
    };

    const info_hash = entry.info_hash_bytes.?;
    const skip_check = !incomplete and canSkipCheck(meta) and allManifestFilesPresent(arena, entry, meta);
    const unchecked = if (skip_check) try allPiecesBitfield(arena, entry.piece_count) else "";
    const state: store_mod.RunState = if (incomplete or options.start_state == .stopped or entry.paused) .stopped else .running;
    const added_on = if (entry.added_time > 0) entry.added_time else 1;
    const priorities = if (allPriorityOne(entry.file_priorities)) "" else entry.file_priorities;
    const trackers = try makeTrackerOverrides(arena, entry.raw_trackers, meta);
    const torrent = store_mod.Torrent{
        .info_hash = info_hash,
        .source = .{ .metainfo = torrent_bytes },
        .name = entry.name,
        .save_path = entry.save_path,
        .download_path = entry.download_path,
        .added_on = added_on,
        .completed_on = @max(0, entry.completed_time),
        .run_state = state,
        .needs_recheck = incomplete or (!skip_check and !incomplete),
        .unchecked_pieces = unchecked,
        .files_created = false,
        .sequential_download = entry.sequential_download,
        .super_seeding = entry.super_seeding,
        .file_priorities = priorities,
        .seeding_time = @max(0, entry.seeding_time),
        .active_time = @max(@max(0, entry.active_time), @max(0, entry.seeding_time)),
        .inactive_seeding_time = 0,
        .category = if (categories.isValidName(entry.category)) entry.category else "",
        .tags = entry.tags,
        .dl_limit = entry.dl_limit,
        .ul_limit = entry.ul_limit,
        .ratio_limit = entry.ratio_limit,
        .seeding_time_limit = entry.seeding_time_limit,
        .inactive_seeding_time_limit = entry.inactive_seeding_time_limit,
        .share_limit_action = entry.share_limit_action,
        .trackers = trackers,
    };
    try store.applyChange(.{ .add = .{ .torrent = torrent } });
    try store.applyChange(.{ .transfer_stats = .{
        .info_hash = info_hash,
        .totals = .{ .total_uploaded = entry.total_uploaded, .total_downloaded = entry.total_downloaded, .total_wasted = 0 },
    } });
    if (meta.info_hash_v2) |v2| try store.saveInfoHashV2(info_hash, v2);
}

fn allPriorityOne(priorities: []const u8) bool {
    for (priorities) |priority| if (priority != 1) return false;
    return true;
}

fn allManifestFilesPresent(arena: std.mem.Allocator, entry: Entry, meta: metainfo_mod.Metainfo) bool {
    const layout = layout_mod.build(arena, &meta) catch return false;
    const manifest = manifest_mod.build(arena, entry.save_path, meta, layout) catch return false;
    for (manifest.files) |file| {
        const stat = fs.cwd().statFile(file.full_path) catch return false;
        if (stat.kind != .file or stat.size != file.length) return false;
    }
    return true;
}

fn allPiecesBitfield(arena: std.mem.Allocator, piece_count: u32) ![]const u8 {
    var bits = try Bitfield.init(arena, piece_count);
    for (0..piece_count) |piece| try bits.set(@intCast(piece));
    return bits.bits;
}

fn makeTrackerOverrides(arena: std.mem.Allocator, source: []const RawTracker, meta: metainfo_mod.Metainfo) ![]const store_mod.TrackerOverride {
    if (source.len == 0) return &.{};
    var meta_urls: std.ArrayList([]const u8) = .empty;
    if (meta.announce) |url| try meta_urls.append(arena, url);
    for (meta.announce_list) |tier| for (tier) |url| try meta_urls.append(arena, url);
    var result: std.ArrayList(store_mod.TrackerOverride) = .empty;
    for (source) |tracker| if (!containsString(meta_urls.items, tracker.url)) {
        try result.append(arena, .{ .url = tracker.url, .tier = tracker.tier, .action = "add", .orig_url = null });
    };
    for (meta_urls.items) |url| if (!containsRawTracker(source, url)) {
        try result.append(arena, .{ .url = url, .tier = 0, .action = "remove", .orig_url = null });
    };
    return result.toOwnedSlice(arena);
}

fn containsRawTracker(trackers: []const RawTracker, url: []const u8) bool {
    for (trackers) |tracker| if (std.mem.eql(u8, tracker.url, url)) return true;
    return false;
}

fn cloneMutableEntry(arena: std.mem.Allocator, source: MutableEntry) !MutableEntry {
    var result = source;
    inline for (.{
        "source_file",        "torrent_file", "info_hash",     "info_hash_v2", "name",           "version",
        "original_save_path", "save_path",    "download_path", "category",     "content_layout",
    }) |field| {
        @field(result.entry, field) = try arena.dupe(u8, @field(source.entry, field));
    }
    result.entry.tags = try cloneStrings(arena, source.entry.tags);
    result.entry.file_paths = try cloneStrings(arena, source.entry.file_paths);
    result.entry.file_priorities = try arena.dupe(u8, source.entry.file_priorities);
    result.entry.trackers = try cloneStrings(arena, source.entry.trackers);
    const raw_trackers = try arena.alloc(RawTracker, source.entry.raw_trackers.len);
    for (raw_trackers, source.entry.raw_trackers) |*dst, src| {
        dst.* = .{ .url = try arena.dupe(u8, src.url), .tier = src.tier };
    }
    result.entry.raw_trackers = raw_trackers;
    result.warnings = .empty;
    try result.warnings.ensureTotalCapacity(arena, source.warnings.items.len);
    for (source.warnings.items) |warning| {
        result.warnings.appendAssumeCapacity(.{
            .code = try arena.dupe(u8, warning.code),
            .message = try arena.dupe(u8, warning.message),
        });
    }
    return result;
}

fn cloneStrings(arena: std.mem.Allocator, strings: []const []const u8) ![]const []const u8 {
    const result = try arena.alloc([]const u8, strings.len);
    for (strings, result) |source, *target| target.* = try arena.dupe(u8, source);
    return result;
}

fn hasSuffix(names: []const []const u8, suffix: []const u8) bool {
    for (names) |name| if (std.mem.endsWith(u8, name, suffix)) return true;
    return false;
}

fn hasName(names: []const []const u8, needle: []const u8) bool {
    var lo: usize = 0;
    var hi: usize = names.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        switch (std.mem.order(u8, names[mid], needle)) {
            .lt => lo = mid + 1,
            .gt => hi = mid,
            .eq => return true,
        }
    }
    return false;
}

fn addWarning(arena: std.mem.Allocator, list: *std.ArrayList(Warning), code: []const u8, comptime fmt: []const u8, args: anytype) !void {
    try list.append(arena, .{
        .code = code,
        .message = try std.fmt.allocPrint(arena, fmt, args),
    });
}

fn appendWarning(arena: std.mem.Allocator, entry: *MutableEntry, code: []const u8, message: []const u8) !void {
    try entry.warnings.append(arena, .{ .code = code, .message = message });
}

fn warnEntry(arena: std.mem.Allocator, entry: *MutableEntry, code: []const u8, comptime fmt: []const u8, args: anytype) !void {
    try addWarning(arena, &entry.warnings, code, fmt, args);
}

fn baseEntry(client: SourceClient, state_file: []const u8, torrent_file: []const u8) MutableEntry {
    return .{ .entry = .{
        .source_client = client,
        .source_file = state_file,
        .torrent_file = torrent_file,
    } };
}

const MetainfoParts = struct {
    metainfo: metainfo_mod.Metainfo,
    layout: layout_mod.Layout,
};

fn parseMetainfoForEntry(field_ctx: *const EntryFieldContext, entry: *MutableEntry, torrent_file: []const u8) !?MetainfoParts {
    const arena = field_ctx.arena;
    if (!hasName(field_ctx.names, torrent_file)) {
        try warnEntry(arena, entry, "missing_torrent_file", "torrent file {s} is missing", .{torrent_file});
        entry.entry.data_status = .unparseable;
        return null;
    }
    const torrent_path = try fs.path.join(arena, &.{ field_ctx.source_dir, torrent_file });
    const bytes = fs.cwd().readFileAlloc(arena, torrent_path, max_torrent_bytes) catch |err| {
        try warnEntry(arena, entry, "corrupt_torrent_file", "cannot read {s}: {s}", .{ torrent_file, @errorName(err) });
        entry.entry.data_status = .unparseable;
        return null;
    };
    const parsed = metainfo_mod.parse(arena, bytes) catch |err| {
        try warnEntry(arena, entry, "corrupt_torrent_file", "cannot parse {s}: {s}", .{ torrent_file, @errorName(err) });
        entry.entry.data_status = .unparseable;
        return null;
    };
    const built_layout = layout_mod.build(arena, &parsed) catch |err| {
        try warnEntry(arena, entry, "corrupt_torrent_file", "cannot build layout for {s}: {s}", .{ torrent_file, @errorName(err) });
        entry.entry.data_status = .unparseable;
        return null;
    };

    const hex = std.fmt.bytesToHex(parsed.info_hash, .lower);
    entry.entry.info_hash = try arena.dupe(u8, &hex);
    entry.entry.info_hash_bytes = parsed.info_hash;
    if (parsed.info_hash_v2) |v2| {
        const v2_hex = std.fmt.bytesToHex(v2, .lower);
        entry.entry.info_hash_v2 = try arena.dupe(u8, &v2_hex);
    }
    entry.entry.name = try arena.dupe(u8, parsed.name);
    entry.entry.version = @tagName(parsed.version);
    entry.entry.multi_file = parsed.isMultiFile();
    entry.entry.total_size = parsed.totalSize();
    entry.entry.file_count = parsed.files.len;
    entry.entry.piece_count = built_layout.piece_count;
    return .{ .metainfo = parsed, .layout = built_layout };
}

fn inspectQbittorrent(field_ctx: *const EntryFieldContext, state_name: []const u8) !MutableEntry {
    const arena = field_ctx.arena;
    const stem = state_name[0 .. state_name.len - ".fastresume".len];
    const torrent_name = try std.fmt.allocPrint(arena, "{s}.torrent", .{stem});
    var entry = baseEntry(.qbittorrent, state_name, torrent_name);

    const parts = (try parseMetainfoForEntry(field_ctx, &entry, torrent_name)) orelse return entry;
    const meta = parts.metainfo;

    const state_path = try fs.path.join(arena, &.{ field_ctx.source_dir, state_name });
    const state_bytes = fs.cwd().readFileAlloc(arena, state_path, max_state_bytes) catch |err| {
        try warnEntry(arena, &entry, "corrupt_state_file", "cannot read {s}: {s}", .{ state_name, @errorName(err) });
        entry.entry.data_status = .unparseable;
        return entry;
    };
    const root_value = bencode.parseFile(arena, state_bytes) catch |err| {
        try warnEntry(arena, &entry, "corrupt_state_file", "cannot parse {s}: {s}", .{ state_name, @errorName(err) });
        entry.entry.data_status = .unparseable;
        return entry;
    };
    const state = switch (root_value) {
        .dict => |d| d,
        else => {
            try warnEntry(arena, &entry, "corrupt_state_file", "{s} is not a bencoded dictionary", .{state_name});
            entry.entry.data_status = .unparseable;
            return entry;
        },
    };

    // Verify saved info hashes against the torrent.
    if (dictBytes(state, "info-hash")) |saved| {
        if (saved.len != 20) {
            try warnEntry(arena, &entry, "invalid_info_hash", "info-hash field has {d} bytes, expected 20", .{saved.len});
        } else if (!(meta.version == .v2 and allZero(saved))) {
            if (!std.mem.eql(u8, saved, &meta.info_hash)) {
                try warnEntry(arena, &entry, "info_hash_mismatch", "resume info-hash does not match torrent info-hash", .{});
            }
        }
    }
    if (dictBytes(state, "info-hash2")) |saved2| {
        if (saved2.len != 32) {
            try warnEntry(arena, &entry, "invalid_info_hash", "info-hash2 field has {d} bytes, expected 32", .{saved2.len});
        } else if (meta.info_hash_v2) |v2| {
            if (!std.mem.eql(u8, saved2, &v2)) {
                try warnEntry(arena, &entry, "info_hash_v2_mismatch", "resume info-hash2 does not match torrent v2 info-hash", .{});
            }
        } else if (!allZero(saved2)) {
            try warnEntry(arena, &entry, "info_hash_v2_mismatch", "resume has a v2 info-hash but torrent is v1-only", .{});
        }
    }

    const display_name = dictBytes(state, "qBt-name") orelse "";
    entry.entry.name = if (display_name.len > 0)
        try arena.dupe(u8, display_name)
    else
        try arena.dupe(u8, meta.name);

    const save_path = blk: {
        const qbt = dictBytes(state, "qBt-savePath") orelse "";
        if (qbt.len > 0) break :blk qbt;
        break :blk dictBytes(state, "save_path") orelse "";
    };
    entry.entry.original_save_path = try arena.dupe(u8, save_path);
    entry.entry.save_path = try applyPathMap(arena, field_ctx.options.path_maps, save_path);
    const download_path = dictBytes(state, "qBt-downloadPath") orelse "";
    entry.entry.download_path = try applyPathMap(arena, field_ctx.options.path_maps, download_path);

    entry.entry.category = try arena.dupe(u8, dictBytes(state, "qBt-category") orelse "");
    entry.entry.tags = try parseTags(arena, state, "qBt-tags");
    entry.entry.paused = (dictInt(state, "paused") orelse 0) != 0;
    entry.entry.sequential_download = (dictInt(state, "sequential_download") orelse 0) != 0;
    entry.entry.super_seeding = (dictInt(state, "super_seeding") orelse 0) != 0;

    const layout = try parseContentLayout(arena, state);
    entry.entry.content_layout = layout.name;
    if (contentLayoutChangesRoot(layout.value, meta.isMultiFile())) {
        try warnEntry(arena, &entry, "content_layout", "qBt-contentLayout={s} changes the on-disk root layout", .{layout.name});
    }

    const dl_raw = dictInt(state, "max_download") orelse dictInt(state, "download_rate_limit") orelse 0;
    const ul_raw = dictInt(state, "max_upload") orelse dictInt(state, "upload_rate_limit") orelse 0;
    entry.entry.dl_limit = if (dl_raw > 0) @intCast(dl_raw) else 0;
    entry.entry.ul_limit = if (ul_raw > 0) @intCast(ul_raw) else 0;
    if (dictInt(state, "qBt-ratioLimit")) |raw| entry.entry.ratio_limit = normalizeQbitRatio(raw);
    entry.entry.seeding_time_limit = dictInt(state, "qBt-seedingTimeLimit") orelse -2;
    entry.entry.inactive_seeding_time_limit = dictInt(state, "qBt-inactiveSeedingTimeLimit") orelse -2;
    entry.entry.share_limit_action = parseShareLimitAction(state);

    try extractQbitPriorities(arena, state, meta.files.len, &entry);
    try extractQbitMappedFiles(arena, state, &entry);

    entry.entry.total_uploaded = nonNegative(dictInt(state, "total_uploaded") orelse 0);
    entry.entry.total_downloaded = nonNegative(dictInt(state, "total_downloaded") orelse 0);
    entry.entry.added_time = dictInt(state, "added_time") orelse 0;
    entry.entry.completed_time = dictInt(state, "completed_time") orelse 0;
    entry.entry.active_time = dictInt(state, "active_time") orelse 0;
    entry.entry.seeding_time = dictInt(state, "seeding_time") orelse 0;
    if (dictBytes(state, "pieces")) |pieces| entry.entry.pieces_done = countPiecesBytes(pieces);

    try extractQbitTrackers(arena, state, meta, &entry);

    if (entry.entry.save_path.len == 0) {
        try warnEntry(arena, &entry, "missing_save_path", "resume file has no qBt-savePath or save_path", .{});
        entry.entry.data_status = .unparseable;
        return entry;
    }

    try validateFiles(arena, &entry, meta, parts.layout, entry.entry.save_path.len > 0);
    return entry;
}

fn inspectRtorrent(field_ctx: *const EntryFieldContext, state_name: []const u8) !MutableEntry {
    const arena = field_ctx.arena;
    const rtorrent_suffix = ".torrent.rtorrent";
    const stem = state_name[0 .. state_name.len - rtorrent_suffix.len];
    const torrent_name = try std.fmt.allocPrint(arena, "{s}.torrent", .{stem});
    const resume_name = try std.fmt.allocPrint(arena, "{s}.torrent.libtorrent_resume", .{stem});
    var entry = baseEntry(.rtorrent, state_name, torrent_name);

    const parts = (try parseMetainfoForEntry(field_ctx, &entry, torrent_name)) orelse return entry;
    const meta = parts.metainfo;

    if (stem.len == 40 and isHex40(stem)) {
        var decoded: [20]u8 = undefined;
        _ = std.fmt.hexToBytes(&decoded, stem) catch unreachable;
        if (!std.mem.eql(u8, &decoded, &meta.info_hash)) {
            try warnEntry(arena, &entry, "info_hash_filename_mismatch", "session filename hash does not match torrent info-hash", .{});
        }
    }

    const state_path = try fs.path.join(arena, &.{ field_ctx.source_dir, state_name });
    const state_bytes = fs.cwd().readFileAlloc(arena, state_path, max_state_bytes) catch |err| {
        try warnEntry(arena, &entry, "corrupt_state_file", "cannot read {s}: {s}", .{ state_name, @errorName(err) });
        entry.entry.data_status = .unparseable;
        return entry;
    };
    const root_value = bencode.parseFile(arena, state_bytes) catch |err| {
        try warnEntry(arena, &entry, "corrupt_state_file", "cannot parse {s}: {s}", .{ state_name, @errorName(err) });
        entry.entry.data_status = .unparseable;
        return entry;
    };
    const state = switch (root_value) {
        .dict => |d| d,
        else => {
            try warnEntry(arena, &entry, "corrupt_state_file", "{s} is not a bencoded dictionary", .{state_name});
            entry.entry.data_status = .unparseable;
            return entry;
        },
    };

    const resume_present = hasName(field_ctx.names, resume_name);
    var resume_state: ?[]const bencode.Value.Entry = null;
    if (resume_present) {
        const resume_path = try fs.path.join(arena, &.{ field_ctx.source_dir, resume_name });
        if (fs.cwd().readFileAlloc(arena, resume_path, max_state_bytes)) |resume_bytes| {
            if (bencode.parseFile(arena, resume_bytes)) |value| {
                switch (value) {
                    .dict => |d| resume_state = d,
                    else => try warnEntry(arena, &entry, "corrupt_resume_file", "{s} is not a bencoded dictionary", .{resume_name}),
                }
            } else |err| {
                try warnEntry(arena, &entry, "corrupt_resume_file", "cannot parse {s}: {s}", .{ resume_name, @errorName(err) });
            }
        } else |err| {
            try warnEntry(arena, &entry, "corrupt_resume_file", "cannot read {s}: {s}", .{ resume_name, @errorName(err) });
        }
    } else {
        try warnEntry(arena, &entry, "missing_resume_file", "missing optional {s}; per-file priorities default to normal", .{resume_name});
    }

    const directory = dictBytes(state, "directory") orelse "";
    const directory_base = dictBytes(state, "directory_base") orelse "";
    const resolved = try resolveRtorrentPath(arena, directory, directory_base, meta.name, meta.isMultiFile());
    entry.entry.original_save_path = try arena.dupe(u8, resolved.save_path);
    entry.entry.save_path = try applyPathMap(arena, field_ctx.options.path_maps, resolved.save_path);
    if (resolved.renamed_root) {
        try warnEntry(arena, &entry, "renamed_root_directory", "rTorrent directory basename does not match torrent name {s}", .{meta.name});
    }
    if (entry.entry.save_path.len == 0) {
        try warnEntry(arena, &entry, "missing_directory", "session file has no directory or directory_base", .{});
        entry.entry.data_status = .unparseable;
        return entry;
    }

    const custom1 = try decodeLabel(arena, dictBytes(state, "custom1") orelse "");
    entry.entry.category = custom1;
    entry.entry.tags = try extractRtorrentTags(arena, state);
    entry.entry.paused = (dictInt(state, "state") orelse 1) == 0;

    if (dictBytes(state, "throttle_name")) |throttle| {
        if (throttle.len > 0) {
            try warnEntry(arena, &entry, "throttle_name", "rTorrent throttle_name is set; Varuna uses numeric rate limits", .{});
        }
    }
    if (dictBytes(state, "tied_to_file")) |tied| {
        if (tied.len > 0) {
            try warnEntry(arena, &entry, "tied_to_file", "rTorrent tied_to_file is set; Varuna does not bind a torrent to a file", .{});
        }
    }

    try extractRtorrentPriorities(arena, resume_state, meta.files.len, &entry);

    const state_uploaded = dictInt(state, "total_uploaded") orelse dictIntOpt(resume_state, "total_uploaded") orelse 0;
    const state_downloaded = dictInt(state, "total_downloaded") orelse dictIntOpt(resume_state, "total_downloaded") orelse 0;
    entry.entry.total_uploaded = nonNegative(state_uploaded);
    entry.entry.total_downloaded = nonNegative(state_downloaded);
    entry.entry.added_time = dictInt(state, "custom_addtime") orelse 0;
    entry.entry.completed_time = dictInt(state, "timestamp.finished") orelse 0;
    entry.entry.started_time = dictInt(state, "timestamp.started") orelse 0;

    const chunks_done = dictInt(state, "chunks_done");
    if (dictBytesOpt(resume_state, "bitfield")) |bits| {
        entry.entry.pieces_done = @min(countBits(bits), entry.entry.piece_count);
    } else if (dictBytes(state, "bitfield")) |bits| {
        entry.entry.pieces_done = @min(countBits(bits), entry.entry.piece_count);
    }
    if (chunks_done) |done| {
        if (done >= 0) entry.entry.pieces_done = @min(@as(u32, @intCast(done)), entry.entry.piece_count);
    }

    // Effective trackers come from the metainfo; rTorrent session state
    // does not carry a tracker override list.
    try extractTrackersFromMetainfo(arena, meta, &entry);

    try validateFilesWithConflict(arena, &entry, meta, parts.layout, resolved.renamed_root);
    return entry;
}

fn validateFilesWithConflict(
    arena: std.mem.Allocator,
    entry: *MutableEntry,
    meta: metainfo_mod.Metainfo,
    layout: layout_mod.Layout,
    renamed_root: bool,
) !void {
    try validateFiles(arena, entry, meta, layout, true);
    if (renamed_root) {
        entry.entry.data_status = .renamed_conflict;
        entry.entry.eligible_for_skip_checking = false;
    }
}

fn validateFiles(
    arena: std.mem.Allocator,
    entry: *MutableEntry,
    meta: metainfo_mod.Metainfo,
    layout: layout_mod.Layout,
    can_stat: bool,
) !void {
    if (!can_stat) {
        entry.entry.data_status = .unparseable;
        entry.entry.eligible_for_skip_checking = false;
        return;
    }
    const manifest = manifest_mod.build(arena, entry.entry.save_path, meta, layout) catch |err| {
        try warnEntry(arena, entry, "invalid_path", "cannot build manifest paths: {s}", .{@errorName(err)});
        entry.entry.data_status = .unparseable;
        entry.entry.eligible_for_skip_checking = false;
        return;
    };

    const file_paths = try arena.alloc([]const u8, manifest.files.len);
    for (manifest.files, 0..) |file, index| file_paths[index] = file.full_path;
    entry.entry.file_paths = file_paths;

    const priority_slice = entry.entry.file_priorities;
    for (manifest.files, 0..) |file, index| {
        const priority: u8 = if (index < priority_slice.len) priority_slice[index] else 1;
        if (priority == 0) continue;

        const stat = fs.cwd().statFile(file.full_path) catch {
            entry.entry.files_missing += 1;
            entry.entry.bytes_missing += file.length;
            continue;
        };
        if (stat.kind != .file or stat.size != file.length) {
            entry.entry.files_wrong_size += 1;
            entry.entry.bytes_missing += file.length;
            continue;
        }
        entry.entry.files_present += 1;
        entry.entry.bytes_present += file.length;
    }

    const rename_conflict = hasCode(entry.warnings.items, "renamed_files") or hasCode(entry.warnings.items, "renamed_root_directory");
    if (rename_conflict) {
        entry.entry.data_status = .renamed_conflict;
    } else if (entry.entry.files_wrong_size > 0) {
        entry.entry.data_status = .size_mismatch;
    } else if (entry.entry.files_missing > 0) {
        entry.entry.data_status = .missing_files;
    } else {
        entry.entry.data_status = .ready;
    }
    entry.entry.eligible_for_skip_checking = entry.entry.data_status == .ready;
}

fn isHex40(text: []const u8) bool {
    if (text.len != 40) return false;
    for (text) |c| {
        if (!std.ascii.isHex(c)) return false;
    }
    return true;
}

fn hasCode(warnings: []const Warning, code: []const u8) bool {
    for (warnings) |warning| if (std.mem.eql(u8, warning.code, code)) return true;
    return false;
}

fn allZero(bytes: []const u8) bool {
    for (bytes) |b| if (b != 0) return false;
    return true;
}

fn nonNegative(value: i64) u64 {
    return if (value > 0) @intCast(value) else 0;
}

fn dictBytes(dict: []const bencode.Value.Entry, key: []const u8) ?[]const u8 {
    const value = bencode.dictGet(dict, key) orelse return null;
    return switch (value) {
        .bytes => |bytes| bytes,
        else => null,
    };
}

fn dictBytesOpt(dict_opt: ?[]const bencode.Value.Entry, key: []const u8) ?[]const u8 {
    const dict = dict_opt orelse return null;
    return dictBytes(dict, key);
}

fn dictInt(dict: []const bencode.Value.Entry, key: []const u8) ?i64 {
    const value = bencode.dictGet(dict, key) orelse return null;
    return switch (value) {
        .integer => |integer| integer,
        else => null,
    };
}

fn dictIntOpt(dict_opt: ?[]const bencode.Value.Entry, key: []const u8) ?i64 {
    const dict = dict_opt orelse return null;
    return dictInt(dict, key);
}

fn parseTags(arena: std.mem.Allocator, state: []const bencode.Value.Entry, key: []const u8) ![]const []const u8 {
    const value = bencode.dictGet(state, key) orelse return &.{};
    const list = switch (value) {
        .list => |l| l,
        else => return &.{},
    };
    var tags: std.ArrayList([]const u8) = .empty;
    for (list) |item| {
        switch (item) {
            .bytes => |bytes| try tags.append(arena, try arena.dupe(u8, bytes)),
            else => {},
        }
    }
    return try tags.toOwnedSlice(arena);
}

const ContentLayout = enum { original, subfolder, no_subfolder, unknown };

const ParsedContentLayout = struct {
    value: ContentLayout,
    name: []const u8,
};

fn parseContentLayout(arena: std.mem.Allocator, state: []const bencode.Value.Entry) !ParsedContentLayout {
    _ = arena;
    const value = bencode.dictGet(state, "qBt-contentLayout") orelse
        return .{ .value = .original, .name = "" };
    return switch (value) {
        .bytes => |bytes| blk: {
            if (std.ascii.eqlIgnoreCase(bytes, "Original")) break :blk .{ .value = .original, .name = "original" };
            if (std.ascii.eqlIgnoreCase(bytes, "Subfolder")) break :blk .{ .value = .subfolder, .name = "subfolder" };
            if (std.ascii.eqlIgnoreCase(bytes, "NoSubfolder") or
                std.ascii.eqlIgnoreCase(bytes, "No Subfolder") or
                std.ascii.eqlIgnoreCase(bytes, "no_subfolder")) break :blk .{ .value = .no_subfolder, .name = "no_subfolder" };
            if (std.fmt.parseInt(i64, bytes, 10)) |number| {
                break :blk .{ .value = contentLayoutFromInt(number), .name = contentLayoutName(contentLayoutFromInt(number)) };
            } else |_| {}
            break :blk .{ .value = .unknown, .name = "unknown" };
        },
        .integer => |number| .{ .value = contentLayoutFromInt(number), .name = contentLayoutName(contentLayoutFromInt(number)) },
        else => .{ .value = .unknown, .name = "unknown" },
    };
}

fn contentLayoutFromInt(value: i64) ContentLayout {
    return switch (value) {
        0 => .original,
        1 => .subfolder,
        2 => .no_subfolder,
        else => .unknown,
    };
}

fn contentLayoutName(value: ContentLayout) []const u8 {
    return switch (value) {
        .original => "original",
        .subfolder => "subfolder",
        .no_subfolder => "no_subfolder",
        .unknown => "unknown",
    };
}

fn contentLayoutChangesRoot(layout: ContentLayout, multi_file: bool) bool {
    return switch (layout) {
        .original => false,
        .unknown => true,
        .subfolder => !multi_file,
        .no_subfolder => multi_file,
    };
}

fn extractQbitPriorities(arena: std.mem.Allocator, state: []const bencode.Value.Entry, file_count: usize, entry: *MutableEntry) !void {
    const priorities = try arena.alloc(u8, file_count);
    @memset(priorities, 1);
    var skipped: usize = 0;

    if (bencode.dictGet(state, "file_priority")) |value| {
        if (value == .list) {
            const list = value.list;
            if (list.len != file_count) {
                try warnEntry(arena, entry, "file_priority_count_mismatch", "file_priority has {d} entries for {d} files", .{ list.len, file_count });
            }
            const count = @min(list.len, file_count);
            for (list[0..count], 0..) |item, i| {
                const raw: i64 = switch (item) {
                    .integer => |number| number,
                    else => 1,
                };
                priorities[i] = normalizeQbitPriority(raw);
            }
        } else {
            try warnEntry(arena, entry, "file_priority_count_mismatch", "file_priority is not a list", .{});
        }
    }
    for (priorities) |priority| {
        if (priority == 0) skipped += 1;
    }
    entry.entry.file_priorities = priorities;
    entry.entry.skipped_files = skipped;
}

fn extractQbitMappedFiles(arena: std.mem.Allocator, state: []const bencode.Value.Entry, entry: *MutableEntry) !void {
    const value = bencode.dictGet(state, "mapped_files") orelse return;
    if (value != .list) return;
    var renamed: usize = 0;
    for (value.list) |item| {
        switch (item) {
            .bytes => |bytes| if (bytes.len > 0) {
                renamed += 1;
            },
            else => {},
        }
    }
    if (renamed > 0) {
        try warnEntry(arena, entry, "renamed_files", "qBittorrent mapped_files renames {d} file(s); Varuna keeps metainfo paths", .{renamed});
    }
}

fn extractQbitTrackers(arena: std.mem.Allocator, state: []const bencode.Value.Entry, meta: metainfo_mod.Metainfo, entry: *MutableEntry) !void {
    const value = bencode.dictGet(state, "trackers");
    if (value) |v| {
        if (v == .list) {
            var state_trackers: std.ArrayList(RawTracker) = .empty;
            for (v.list, 0..) |tier, tier_index| {
                switch (tier) {
                    .bytes => |url| try state_trackers.append(arena, .{ .url = url, .tier = 0 }),
                    .list => |urls| for (urls) |url_value| switch (url_value) {
                        .bytes => |url| try state_trackers.append(arena, .{ .url = url, .tier = @intCast(tier_index) }),
                        else => {},
                    },
                    else => {},
                }
            }
            const raw_urls = try arena.alloc([]const u8, state_trackers.items.len);
            for (state_trackers.items, raw_urls) |tracker, *url| url.* = tracker.url;
            if (!sameTrackerSet(arena, raw_urls, meta)) {
                try warnEntry(arena, entry, "trackers_differ", "resume tracker list differs from torrent metainfo", .{});
                entry.entry.raw_trackers = try arena.dupe(RawTracker, state_trackers.items);
            }
            entry.entry.trackers = try redactTrackers(arena, raw_urls);
            return;
        }
    }
    try extractTrackersFromMetainfo(arena, meta, entry);
}

fn parseShareLimitAction(state: []const bencode.Value.Entry) ShareLimitAction {
    const value = bencode.dictGet(state, "qBt-shareLimitAction") orelse return .default;
    return switch (value) {
        .bytes => |text| ShareLimitAction.parse(text),
        .integer => |number| switch (number) {
            1 => .stop,
            2 => .remove,
            3 => .remove_with_content,
            4 => .enable_super_seeding,
            else => .default,
        },
        else => .default,
    };
}

fn sameTrackerSet(arena: std.mem.Allocator, state_trackers: []const []const u8, meta: metainfo_mod.Metainfo) bool {
    var meta_trackers: std.ArrayList([]const u8) = .empty;
    if (meta.announce) |announce| meta_trackers.append(arena, announce) catch return false;
    for (meta.announce_list) |tier| {
        for (tier) |url| meta_trackers.append(arena, url) catch return false;
    }
    for (state_trackers) |url| {
        if (!containsString(meta_trackers.items, url)) return false;
    }
    for (meta_trackers.items) |url| {
        if (!containsString(state_trackers, url)) return false;
    }
    return true;
}

fn containsString(items: []const []const u8, needle: []const u8) bool {
    for (items) |item| if (std.mem.eql(u8, item, needle)) return true;
    return false;
}

fn extractTrackersFromMetainfo(arena: std.mem.Allocator, meta: metainfo_mod.Metainfo, entry: *MutableEntry) !void {
    var raw: std.ArrayList([]const u8) = .empty;
    if (meta.announce) |announce| try raw.append(arena, announce);
    for (meta.announce_list) |tier| {
        for (tier) |url| try raw.append(arena, url);
    }
    entry.entry.trackers = try redactTrackers(arena, raw.items);
}

fn redactTrackers(arena: std.mem.Allocator, urls: []const []const u8) ![]const []const u8 {
    var result: std.ArrayList([]const u8) = .empty;
    for (urls) |url| {
        const redacted = try redactTrackerUrl(arena, url);
        if (!containsString(result.items, redacted)) try result.append(arena, redacted);
    }
    return try result.toOwnedSlice(arena);
}

/// Keep only scheme and host[:port]. All path segments, query strings,
/// fragments and userinfo are dropped, so passkeys cannot leak.
pub fn redactTrackerUrl(allocator: std.mem.Allocator, url: []const u8) ![]const u8 {
    const scheme_end = std.mem.indexOf(u8, url, "://") orelse return allocator.dupe(u8, "<redacted>");
    if (scheme_end == 0) return allocator.dupe(u8, "<redacted>");
    const rest = url[scheme_end + 3 ..];
    var authority_end = rest.len;
    for (rest, 0..) |c, i| {
        if (c == '/' or c == '?' or c == '#') {
            authority_end = i;
            break;
        }
    }
    var authority = rest[0..authority_end];
    if (std.mem.lastIndexOfScalar(u8, authority, '@')) |at| {
        authority = authority[at + 1 ..];
    }
    if (authority.len == 0) return allocator.dupe(u8, "<redacted>");
    return std.fmt.allocPrint(allocator, "{s}://{s}", .{ url[0..scheme_end], authority });
}

fn extractRtorrentTags(arena: std.mem.Allocator, state: []const bencode.Value.Entry) ![]const []const u8 {
    var tags: std.ArrayList([]const u8) = .empty;
    const keys = [_][]const u8{ "custom2", "custom3", "custom4", "custom5" };
    for (keys) |key| {
        const raw = dictBytes(state, key) orelse continue;
        if (raw.len == 0) continue;
        try tags.append(arena, try decodeLabel(arena, raw));
    }
    return try tags.toOwnedSlice(arena);
}

fn decodeLabel(arena: std.mem.Allocator, raw: []const u8) ![]const u8 {
    if (std.mem.indexOfScalar(u8, raw, '%') == null) return arena.dupe(u8, raw);
    return http_text.percentDecode(arena, raw, .literal);
}

fn extractRtorrentPriorities(arena: std.mem.Allocator, resume_state: ?[]const bencode.Value.Entry, file_count: usize, entry: *MutableEntry) !void {
    const priorities = try arena.alloc(u8, file_count);
    @memset(priorities, 1);
    var skipped: usize = 0;
    var completed_bytes: u64 = 0;
    var latest_mtime: i64 = 0;

    if (resume_state) |resume_data| {
        if (bencode.dictGet(resume_data, "files")) |files_value| {
            if (files_value == .list) {
                const list = files_value.list;
                if (list.len != file_count) {
                    try warnEntry(arena, entry, "resume_file_count_mismatch", "resume files has {d} entries for {d} files", .{ list.len, file_count });
                }
                const count = @min(list.len, file_count);
                for (list[0..count], 0..) |item, i| {
                    if (item != .dict) continue;
                    const raw = dictInt(item.dict, "priority") orelse 1;
                    priorities[i] = normalizeRtorrentPriority(raw);
                    completed_bytes += nonNegative(dictInt(item.dict, "completed") orelse 0);
                    const mtime = dictInt(item.dict, "mtime") orelse 0;
                    if (mtime > latest_mtime) latest_mtime = mtime;
                }
            }
        }
    }
    for (priorities) |priority| {
        if (priority == 0) skipped += 1;
    }
    entry.entry.file_priorities = priorities;
    entry.entry.skipped_files = skipped;
    entry.entry.resume_completed_bytes = completed_bytes;
    entry.entry.resume_latest_mtime = latest_mtime;
}

const ResolvedRtorrentPath = struct {
    save_path: []const u8,
    renamed_root: bool,
};

/// rTorrent's `directory` for a single-file torrent is the parent folder.
/// For a multi-file torrent it usually points to the torrent's own folder
/// (`<parent>/<name>`), while Varuna's save_path is `<parent>` because the
/// manifest adds `<name>/` itself.
pub fn resolveRtorrentPath(
    arena: std.mem.Allocator,
    directory: []const u8,
    directory_base: []const u8,
    torrent_name: []const u8,
    multi_file: bool,
) !ResolvedRtorrentPath {
    var effective = if (directory.len > 0) directory else directory_base;
    if (effective.len == 0) return .{ .save_path = "", .renamed_root = false };

    if (directory.len > 0 and directory_base.len > 0 and !std.fs.path.isAbsolute(directory)) {
        effective = try std.fs.path.join(arena, &.{ directory_base, directory });
    }

    const trimmed = trimTrailingSlashes(effective);
    if (!multi_file) {
        return .{ .save_path = try arena.dupe(u8, trimmed), .renamed_root = false };
    }

    if (basenameOf(trimmed)) |base| {
        if (std.mem.eql(u8, base, torrent_name)) {
            const parent = std.fs.path.dirname(trimmed) orelse ".";
            return .{ .save_path = try arena.dupe(u8, parent), .renamed_root = false };
        }
    }

    // Some rTorrent versions store the parent itself in `directory` (and
    // usually the same path in `directory_base`). Recognize that case instead
    // of stripping a path component and inventing a wrong parent.
    if (directory_base.len > 0) {
        const base_trimmed = trimTrailingSlashes(directory_base);
        if (std.mem.eql(u8, trimmed, base_trimmed)) {
            return .{ .save_path = try arena.dupe(u8, trimmed), .renamed_root = false };
        }
        return .{ .save_path = try arena.dupe(u8, base_trimmed), .renamed_root = true };
    }
    const parent = std.fs.path.dirname(trimmed) orelse ".";
    return .{ .save_path = try arena.dupe(u8, parent), .renamed_root = true };
}

fn trimTrailingSlashes(path: []const u8) []const u8 {
    if (path.len <= 1) return path;
    var end = path.len;
    while (end > 1 and path[end - 1] == '/') end -= 1;
    return path[0..end];
}

fn basenameOf(path: []const u8) ?[]const u8 {
    if (path.len == 0) return null;
    const trimmed = trimTrailingSlashes(path);
    if (trimmed.len == 0) return null;
    if (std.mem.eql(u8, trimmed, "/")) return "/";
    return std.fs.path.basename(trimmed);
}

pub fn normalizeQbitPriority(value: i64) u8 {
    if (value == 0) return 0;
    if (value >= 7) return 7;
    if (value == 6) return 6;
    return 1;
}

pub fn normalizeRtorrentPriority(value: i64) u8 {
    return switch (value) {
        0 => 0,
        2 => 6,
        6 => 6,
        7 => 7,
        else => 1,
    };
}

/// qBittorrent stores qBt-ratioLimit in thousandths, with -2 for global
/// and -1 for unlimited.
pub fn normalizeQbitRatio(raw: i64) f64 {
    if (raw < 0) return @floatFromInt(raw);
    return @as(f64, @floatFromInt(raw)) / 1000.0;
}

pub fn countBits(bytes: []const u8) u32 {
    var count: u32 = 0;
    for (bytes) |byte| count += @popCount(byte);
    return count;
}

fn countPiecesBytes(bytes: []const u8) u32 {
    var count: u32 = 0;
    for (bytes) |byte| {
        if ((byte & 1) != 0) count += 1;
    }
    return count;
}

/// Translate a path by the longest matching prefix map. Matches happen on
/// component boundaries so `/data` does not rewrite `/database`.
pub fn applyPathMap(allocator: std.mem.Allocator, maps: []const PathMap, path: []const u8) ![]const u8 {
    if (path.len == 0 or maps.len == 0) return allocator.dupe(u8, path);
    var best: ?usize = null;
    var best_len: usize = 0;
    for (maps, 0..) |map, i| {
        const old = trimTrailingSlashes(map.from);
        if (old.len == 0 or old.len > path.len) continue;
        if (!std.mem.eql(u8, path[0..old.len], old)) continue;
        if (old.len != path.len and old[old.len - 1] != '/' and path[old.len] != '/') continue;
        if (best == null or old.len > best_len) {
            best = i;
            best_len = old.len;
        }
    }
    const index = best orelse return allocator.dupe(u8, path);
    const old = trimTrailingSlashes(maps[index].from);
    const new_prefix = trimTrailingSlashes(maps[index].to);
    const remainder = path[old.len..];
    if (remainder.len == 0) return allocator.dupe(u8, new_prefix);
    if (std.mem.eql(u8, new_prefix, "/")) {
        const rest = if (remainder[0] == '/') remainder[1..] else remainder;
        return std.mem.concat(allocator, u8, &.{ "/", rest });
    }
    if (remainder[0] == '/') return std.mem.concat(allocator, u8, &.{ new_prefix, remainder });
    return std.mem.concat(allocator, u8, &.{ new_prefix, "/", remainder });
}

fn loadResumeInfoHashes(arena: std.mem.Allocator, path: []const u8) !std.AutoHashMap([20]u8, void) {
    // Never create or modify the database: check existence first, then open
    // with SQLITE_OPEN_READONLY only.
    _ = fs.cwd().statFile(path) catch return error.ResumeDbNotFound;
    const path_z = try std.fmt.allocPrintSentinel(arena, "{s}", .{path}, 0);
    var handle: ?*sqlite.Db = null;
    const opened = sqlite.sqlite3_open_v2(path_z, &handle, sqlite.SQLITE_OPEN_READONLY | sqlite.SQLITE_OPEN_FULLMUTEX, null);
    const db = handle orelse return error.ResumeDbOpenFailed;
    defer _ = sqlite.sqlite3_close(db);
    if (opened != sqlite.SQLITE_OK) return error.ResumeDbOpenFailed;

    const stmt = sqlite.prepare(db, "SELECT info_hash FROM torrents") catch return error.ResumeDbInvalid;
    defer _ = sqlite.sqlite3_finalize(stmt);

    var hashes = std.AutoHashMap([20]u8, void).init(arena);
    while (true) {
        const code = sqlite.sqlite3_step(stmt);
        if (code == sqlite.SQLITE_DONE) break;
        if (code != sqlite.SQLITE_ROW) return error.ResumeDbInvalid;
        const blob = sqlite.sqlite3_column_blob(stmt, 0) orelse continue;
        const len = sqlite.sqlite3_column_bytes(stmt, 0);
        if (len != 20) continue;
        var hash: [20]u8 = undefined;
        @memcpy(&hash, blob[0..20]);
        try hashes.put(hash, {});
    }
    return hashes;
}

fn markDuplicateHashes(arena: std.mem.Allocator, entries: []MutableEntry) !usize {
    var counts = std.AutoHashMap([20]u8, usize).init(arena);
    for (entries) |entry| {
        const hash = entry.entry.info_hash_bytes orelse continue;
        const gop = try counts.getOrPut(hash);
        if (!gop.found_existing) gop.value_ptr.* = 0;
        gop.value_ptr.* += 1;
    }
    var groups: usize = 0;
    var it = counts.iterator();
    while (it.next()) |item| {
        if (item.value_ptr.* > 1) groups += 1;
    }
    for (entries) |*entry| {
        const hash = entry.entry.info_hash_bytes orelse continue;
        const count = counts.get(hash) orelse continue;
        if (count > 1) {
            try warnEntry(arena, entry, "duplicate_info_hash", "info hash appears {d} times in the source directory", .{count});
        }
    }
    return groups;
}

fn markSharedPaths(arena: std.mem.Allocator, entries: []MutableEntry) !usize {
    const Shared = struct {
        first_entry: usize,
        shared: bool = false,
    };
    var paths = std.StringHashMap(Shared).init(arena);
    var shared_paths: usize = 0;
    for (entries, 0..) |*entry, entry_index| {
        for (entry.entry.file_paths) |path| {
            const gop = try paths.getOrPut(path);
            if (!gop.found_existing) {
                gop.value_ptr.* = .{ .first_entry = entry_index };
                continue;
            }
            if (gop.value_ptr.first_entry == entry_index) continue;
            if (!gop.value_ptr.shared) {
                gop.value_ptr.shared = true;
                shared_paths += 1;
                entries[gop.value_ptr.first_entry].entry.shared_paths += 1;
            }
            entry.entry.shared_paths += 1;
        }
    }
    return shared_paths;
}

pub fn writeHuman(report: Report, writer: *std.Io.Writer) !void {
    const s = report.summary;
    try writer.print("source: {s}\n", .{s.source_client.name()});
    try writer.print("discovered: {d}\n", .{s.discovered});
    try writer.print("inspected: {d}\n", .{s.inspected});
    try writer.print("ready for skip_checking: {d}\n", .{s.ready_for_skip_checking});
    try writer.print("already imported: {d}\n", .{s.already_imported});
    try writer.print("missing files: {d}\n", .{s.missing_files});
    try writer.print("size mismatch: {d}\n", .{s.size_mismatch});
    try writer.print("renamed conflict: {d}\n", .{s.renamed_conflict});
    try writer.print("unparseable: {d}\n", .{s.unparseable});
    try writer.print("malformed entries: {d}\n", .{s.malformed_entries});
    try writer.print("warnings: {d}\n", .{s.warnings_total});
    try writer.print("duplicate info hashes: {d}\n", .{s.duplicate_info_hashes});
    try writer.print("shared file paths (cross-seeds): {d}\n", .{s.shared_file_paths});
    try writer.print("orphan torrent files: {d}\n", .{s.orphan_torrents});
    if (report.applied) {
        try writer.print("apply: imported={d} existing={d} duplicate={d} conflict={d} incomplete={d} unparseable={d} failed={d}\n", .{
            s.imported,           s.skipped_existing,    s.skipped_duplicate, s.skipped_conflict,
            s.skipped_incomplete, s.skipped_unparseable, s.failed,
        });
    }

    for (report.warnings) |warning| {
        try writer.print("warning: {s}: {s}\n", .{ warning.code, warning.message });
    }
    if (report.entries.len > 0) try writer.writeAll("torrents:\n");
    for (report.entries) |entry| {
        const display = if (entry.name.len > 0) entry.name else entry.source_file;
        try writer.print("  {s} {s}", .{ entry.data_status.label(), display });
        if (entry.outcome != .not_applied) try writer.print(" outcome={s}", .{entry.outcome.label()});
        if (entry.info_hash.len > 0) {
            try writer.print(" hash={s}", .{entry.info_hash});
        }
        if (entry.save_path.len > 0) {
            try writer.print(" save_path={s}", .{entry.save_path});
        }
        try writer.print(" files_present={d} files_missing={d} files_wrong_size={d} skipped={d}", .{
            entry.files_present,
            entry.files_missing,
            entry.files_wrong_size,
            entry.skipped_files,
        });
        try writer.print(" bytes_present={d} bytes_missing={d}", .{ entry.bytes_present, entry.bytes_missing });
        try writer.print(" eligible_for_skip_checking={s}", .{if (entry.eligible_for_skip_checking) "yes" else "no"});
        try writer.print(" already_imported={s}", .{if (entry.already_imported) "yes" else "no"});
        if (entry.paused) try writer.writeAll(" paused=yes");
        if (entry.shared_paths > 0) try writer.print(" shared_paths={d}", .{entry.shared_paths});
        try writer.writeByte('\n');
        for (entry.warnings) |warning| {
            try writer.print("    warning: {s}: {s}\n", .{ warning.code, warning.message });
        }
    }
}

fn jsonString(writer: *std.Io.Writer, text: []const u8) !void {
    if (std.unicode.utf8ValidateSlice(text)) return std.json.Stringify.encodeJsonString(text, .{}, writer);
    // Preserve arbitrary bytes as valid JSON without leaking raw control bytes.
    try writer.writeByte('"');
    for (text) |c| {
        if (c >= 128) {
            try writer.print("\\u00{x:0>2}", .{c});
        } else try std.json.Stringify.encodeJsonStringChars(&.{c}, .{}, writer);
    }
    try writer.writeByte('"');
}

fn writeJsonWarnings(writer: *std.Io.Writer, warnings: []const Warning) !void {
    try writer.writeByte('[');
    for (warnings, 0..) |warning, i| {
        if (i != 0) try writer.writeByte(',');
        try writer.writeAll("{\"code\":");
        try jsonString(writer, warning.code);
        try writer.writeAll(",\"message\":");
        try jsonString(writer, warning.message);
        try writer.writeByte('}');
    }
    try writer.writeByte(']');
}

fn writeJsonStrings(writer: *std.Io.Writer, items: []const []const u8) !void {
    try writer.writeByte('[');
    for (items, 0..) |item, i| {
        if (i != 0) try writer.writeByte(',');
        try jsonString(writer, item);
    }
    try writer.writeByte(']');
}

pub fn writeJson(report: Report, writer: *std.Io.Writer) !void {
    const s = report.summary;
    try writer.writeAll("{\"summary\":{");
    try writer.writeAll("\"source_client\":");
    try jsonString(writer, s.source_client.name());
    try writer.print(",\"discovered\":{d},\"inspected\":{d},\"ready_for_skip_checking\":{d},\"already_imported\":{d}", .{
        s.discovered,
        s.inspected,
        s.ready_for_skip_checking,
        s.already_imported,
    });
    try writer.print(",\"missing_files\":{d},\"size_mismatch\":{d},\"renamed_conflict\":{d},\"unparseable\":{d}", .{
        s.missing_files,
        s.size_mismatch,
        s.renamed_conflict,
        s.unparseable,
    });
    try writer.print(",\"malformed_entries\":{d},\"with_warnings\":{d},\"warnings_total\":{d}", .{
        s.malformed_entries,
        s.with_warnings,
        s.warnings_total,
    });
    try writer.print(",\"duplicate_info_hashes\":{d},\"shared_file_paths\":{d},\"orphan_torrents\":{d}}}", .{
        s.duplicate_info_hashes,
        s.shared_file_paths,
        s.orphan_torrents,
    });
    // Apply totals are separate from the inspection summary and are zero in a
    // dry run, preserving the original report's meaning.
    if (report.applied) {
        try writer.writeAll(",\"apply_summary\":{");
        try writer.print("\"imported\":{d},\"skipped_existing\":{d},\"skipped_duplicate\":{d},\"skipped_conflict\":{d},\"skipped_incomplete\":{d},\"skipped_unparseable\":{d},\"failed\":{d}}}", .{
            s.imported,           s.skipped_existing,    s.skipped_duplicate, s.skipped_conflict,
            s.skipped_incomplete, s.skipped_unparseable, s.failed,
        });
    }
    try writer.writeAll(",\"orphans\":");
    try writeJsonStrings(writer, report.orphans);
    try writer.writeAll(",\"warnings\":");
    try writeJsonWarnings(writer, report.warnings);
    try writer.writeAll(",\"torrents\":[");
    for (report.entries, 0..) |entry, i| {
        if (i != 0) try writer.writeByte(',');
        try writer.writeAll("{\"source_client\":");
        try jsonString(writer, entry.source_client.name());
        try writer.writeAll(",\"source_file\":");
        try jsonString(writer, entry.source_file);
        try writer.writeAll(",\"torrent_file\":");
        try jsonString(writer, entry.torrent_file);
        try writer.writeAll(",\"info_hash\":");
        try jsonString(writer, entry.info_hash);
        try writer.writeAll(",\"info_hash_v2\":");
        try jsonString(writer, entry.info_hash_v2);
        try writer.writeAll(",\"name\":");
        try jsonString(writer, entry.name);
        try writer.writeAll(",\"version\":");
        try jsonString(writer, entry.version);
        try writer.print(",\"multi_file\":{s}", .{if (entry.multi_file) "true" else "false"});
        try writer.print(",\"total_size\":{d},\"file_count\":{d}", .{ entry.total_size, entry.file_count });
        try writer.writeAll(",\"save_path\":");
        try jsonString(writer, entry.save_path);
        try writer.writeAll(",\"original_save_path\":");
        try jsonString(writer, entry.original_save_path);
        try writer.writeAll(",\"download_path\":");
        try jsonString(writer, entry.download_path);
        try writer.writeAll(",\"category\":");
        try jsonString(writer, entry.category);
        try writer.writeAll(",\"tags\":");
        try writeJsonStrings(writer, entry.tags);
        try writer.print(",\"paused\":{s},\"sequential_download\":{s},\"super_seeding\":{s}", .{
            if (entry.paused) "true" else "false",
            if (entry.sequential_download) "true" else "false",
            if (entry.super_seeding) "true" else "false",
        });
        try writer.writeAll(",\"content_layout\":");
        try jsonString(writer, entry.content_layout);
        try writer.writeAll(",\"file_priorities\":[");
        for (entry.file_priorities, 0..) |priority, pi| {
            if (pi != 0) try writer.writeByte(',');
            try writer.print("{d}", .{priority});
        }
        try writer.writeAll("]");
        try writer.print(",\"skipped_files\":{d},\"dl_limit\":{d},\"ul_limit\":{d}", .{
            entry.skipped_files,
            entry.dl_limit,
            entry.ul_limit,
        });
        try writer.print(",\"ratio_limit\":{d},\"seeding_time_limit\":{d}", .{
            entry.ratio_limit,
            entry.seeding_time_limit,
        });
        try writer.print(",\"inactive_seeding_time_limit\":{d}", .{entry.inactive_seeding_time_limit});
        try writer.writeAll(",\"share_limit_action\":");
        try jsonString(writer, @tagName(entry.share_limit_action));
        try writer.writeAll(",\"trackers\":");
        try writeJsonStrings(writer, entry.trackers);
        try writer.print(",\"total_uploaded\":{d},\"total_downloaded\":{d}", .{ entry.total_uploaded, entry.total_downloaded });
        try writer.print(",\"added_time\":{d},\"completed_time\":{d},\"started_time\":{d},\"active_time\":{d},\"seeding_time\":{d}", .{
            entry.added_time,
            entry.completed_time,
            entry.started_time,
            entry.active_time,
            entry.seeding_time,
        });
        try writer.print(",\"pieces_done\":{d},\"piece_count\":{d}", .{ entry.pieces_done, entry.piece_count });
        try writer.print(",\"resume_completed_bytes\":{d},\"resume_latest_mtime\":{d}", .{ entry.resume_completed_bytes, entry.resume_latest_mtime });
        try writer.print(",\"files_present\":{d},\"files_missing\":{d},\"files_wrong_size\":{d},\"bytes_present\":{d},\"bytes_missing\":{d}", .{
            entry.files_present,
            entry.files_missing,
            entry.files_wrong_size,
            entry.bytes_present,
            entry.bytes_missing,
        });
        try writer.writeAll(",\"data_status\":");
        try jsonString(writer, entry.data_status.label());
        try writer.print(",\"eligible_for_skip_checking\":{s},\"already_imported\":{s},\"shared_paths\":{d}", .{
            if (entry.eligible_for_skip_checking) "true" else "false",
            if (entry.already_imported) "true" else "false",
            entry.shared_paths,
        });
        if (report.applied) {
            try writer.writeAll(",\"outcome\":");
            try jsonString(writer, entry.outcome.label());
        }
        try writer.writeAll(",\"warnings\":");
        try writeJsonWarnings(writer, entry.warnings);
        try writer.writeByte('}');
    }
    try writer.writeAll("]}\n");
}

pub fn writeUsage(writer: *std.Io.Writer) !void {
    try writer.writeAll(
        "usage:\n" ++
            "  varuna-tools import [options] <source-dir>\n" ++
            "    --from <auto|qbittorrent|rtorrent>  Source format (default: auto)\n" ++
            "    --path-map <old>=<new>             Prefix-translate save paths (repeatable)\n" ++
            "    --resume-db <path>                 Dry-run check or explicit --apply target\n" ++
            "    --apply                            Apply offline into explicit --resume-db\n" ++
            "    --start-state <stopped|preserve>   Initial state (default: stopped)\n" ++
            "    --include-incomplete               Import missing/size-mismatch as stopped\n" ++
            "    --batch-size <n>                   Torrents per transaction (default: 64)\n" ++
            "    --atomic                           One transaction for the whole import\n" ++
            "    --format <human|json>              Output format (default: human)\n" ++
            "    --limit <n>                        Inspect at most n torrents\n" ++
            "    -h, --help                         Show this help\n" ++
            "\n" ++
            "Offline read-only inspection. Never contacts trackers or modifies source files.\n",
    );
}

test "redact tracker URLs removes passkeys in paths and queries" {
    const a = std.testing.allocator;
    const cases = [_]struct { input: []const u8, expected: []const u8 }{
        .{ .input = "https://tracker.example/announce?passkey=secret123", .expected = "https://tracker.example" },
        .{ .input = "http://user:pass@tracker.example:8080/announce/SECRET", .expected = "http://tracker.example:8080" },
        .{ .input = "udp://tracker.example:6969/announce", .expected = "udp://tracker.example:6969" },
        .{ .input = "https://tracker.example/passkey/token", .expected = "https://tracker.example" },
        .{ .input = "not a url with secret", .expected = "<redacted>" },
    };
    for (cases) |case| {
        const out = try redactTrackerUrl(a, case.input);
        defer a.free(out);
        try std.testing.expectEqualStrings(case.expected, out);
        try std.testing.expect(std.mem.indexOf(u8, out, "secret") == null);
        try std.testing.expect(std.mem.indexOf(u8, out, "SECRET") == null);
        try std.testing.expect(std.mem.indexOf(u8, out, "token") == null);
    }
}

test "path map matches only on path component boundaries" {
    const a = std.testing.allocator;
    const maps = [_]PathMap{.{ .from = "/downloads", .to = "/mnt/data" }};
    const same = try applyPathMap(a, &maps, "/downloads/a/b");
    defer a.free(same);
    try std.testing.expectEqualStrings("/mnt/data/a/b", same);
    const exact = try applyPathMap(a, &maps, "/downloads");
    defer a.free(exact);
    try std.testing.expectEqualStrings("/mnt/data", exact);
    const other = try applyPathMap(a, &maps, "/downloads-old/a");
    defer a.free(other);
    try std.testing.expectEqualStrings("/downloads-old/a", other);
}

test "longest path map wins" {
    const a = std.testing.allocator;
    const maps = [_]PathMap{
        .{ .from = "/data", .to = "/short" },
        .{ .from = "/data/tv", .to = "/long" },
    };
    const out = try applyPathMap(a, &maps, "/data/tv/show");
    defer a.free(out);
    try std.testing.expectEqualStrings("/long/show", out);
}

test "rtorrent single file uses directory as save path" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const result = try resolveRtorrentPath(a, "/downloads", "/downloads", "movie.mkv", false);
    try std.testing.expectEqualStrings("/downloads", result.save_path);
    try std.testing.expect(!result.renamed_root);
}

test "rtorrent multi file directory ending in torrent name uses parent" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const result = try resolveRtorrentPath(a, "/downloads/My Torrent", "/downloads", "My Torrent", true);
    try std.testing.expectEqualStrings("/downloads", result.save_path);
    try std.testing.expect(!result.renamed_root);
}

test "rtorrent multi file renamed folder flags conflict" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const result = try resolveRtorrentPath(a, "/downloads/Renamed", "/downloads", "Original", true);
    try std.testing.expectEqualStrings("/downloads", result.save_path);
    try std.testing.expect(result.renamed_root);
}

test "rtorrent relative directory joins directory_base" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const result = try resolveRtorrentPath(a, "My Torrent", "/downloads", "My Torrent", true);
    try std.testing.expectEqualStrings("/downloads", result.save_path);
    try std.testing.expect(!result.renamed_root);
}

test "priority mapping normalizes client values for Varuna" {
    try std.testing.expectEqual(@as(u8, 0), normalizeQbitPriority(0));
    try std.testing.expectEqual(@as(u8, 1), normalizeQbitPriority(1));
    try std.testing.expectEqual(@as(u8, 6), normalizeQbitPriority(6));
    try std.testing.expectEqual(@as(u8, 7), normalizeQbitPriority(7));
    try std.testing.expectEqual(@as(u8, 0), normalizeRtorrentPriority(0));
    try std.testing.expectEqual(@as(u8, 1), normalizeRtorrentPriority(1));
    try std.testing.expectEqual(@as(u8, 6), normalizeRtorrentPriority(2));
}

test "qBittorrent ratio limit is normalized from thousandths" {
    try std.testing.expectEqual(@as(f64, -2), normalizeQbitRatio(-2));
    try std.testing.expectEqual(@as(f64, -1), normalizeQbitRatio(-1));
    try std.testing.expectEqual(@as(f64, 1.5), normalizeQbitRatio(1500));
}

test "bitfield bit counting" {
    try std.testing.expectEqual(@as(u32, 0), countBits(""));
    try std.testing.expectEqual(@as(u32, 8), countBits(&.{0xff}));
    try std.testing.expectEqual(@as(u32, 1), countBits(&.{0x80}));
}

test "json string escapes invalid bytes as valid JSON" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    const bytes = [_]u8{ 'a', '"', '\n', 0xff, 0x00 };
    try jsonString(&out.writer, &bytes);
    const owned = try out.toOwnedSlice();
    defer std.testing.allocator.free(owned);
    const parsed = try std.json.parseFromSlice([]const u8, std.testing.allocator, owned, .{});
    defer parsed.deinit();
    try std.testing.expectEqual(@as(u8, 'a'), parsed.value[0]);
    try std.testing.expectEqual(@as(u8, '"'), parsed.value[1]);
    try std.testing.expectEqual(@as(u8, '\n'), parsed.value[2]);
    try std.testing.expectEqual(@as(u8, 0), parsed.value[parsed.value.len - 1]);
}
