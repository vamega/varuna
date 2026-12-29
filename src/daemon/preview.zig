//! Read-only planning for native delete and move previews. Ownership is
//! computed from in-memory torrent manifests, with the same path normalization
//! as deletion and move execution. Symlink aliases are re-checked
//! asynchronously by the real deletion and move jobs before any file changes.
const std = @import("std");
const fs = @import("fs_compat");
const manifest_mod = @import("../storage/manifest.zig");
const session_mod = @import("../torrent/session.zig");

const Allocator = std.mem.Allocator;

/// Lists stay bounded; the counts and byte sums cover the whole selection.
pub const max_entries = 200;

pub const OwnerRef = struct {
    hash: []const u8,
    name: []const u8,
};

pub const BlockedTorrent = struct {
    hash: []const u8,
    name: []const u8,
    reason: []const u8,
};

pub const DeleteFile = struct {
    path: []const u8,
    size: u64,
    torrent_hash: []const u8,
    torrent_name: []const u8,
};

pub const KeepFile = struct {
    path: []const u8,
    size: u64,
    reason: []const u8,
    other_owners: []const OwnerRef,
};

pub const DeletePreview = struct {
    selected_count: usize = 0,
    blocked: []const BlockedTorrent = &.{},
    will_delete: []const DeleteFile = &.{},
    will_delete_count: usize = 0,
    will_delete_bytes: u64 = 0,
    will_keep: []const KeepFile = &.{},
    will_keep_count: usize = 0,
    will_keep_bytes: u64 = 0,
};

pub const MoveIssue = struct {
    path: []const u8,
    size: u64,
    reason: []const u8,
    other_owners: []const OwnerRef,
};

pub const MovePreview = struct {
    hash: []const u8 = "",
    name: []const u8 = "",
    source: []const u8 = "",
    destination: []const u8 = "",
    same_destination: bool = false,
    file_count: usize = 0,
    total_bytes: u64 = 0,
    can_move: bool = true,
    reason: []const u8 = "",
    conflicts: []const MoveIssue = &.{},
    conflict_count: usize = 0,
    shared_sources: []const MoveIssue = &.{},
    shared_source_count: usize = 0,
};

const Candidate = struct {
    path: []const u8,
    size: u64,
    owners: std.ArrayListUnmanaged(OwnerRef) = .empty,
    unknown_owners: std.ArrayListUnmanaged(OwnerRef) = .empty,
    restoring: bool = false,
    unusable: bool = false,
};

const Candidates = struct {
    list: std.ArrayListUnmanaged(*Candidate) = .empty,
    by_path: std.StringHashMapUnmanaged(*Candidate) = .empty,
    arena: Allocator,

    fn add(self: *Candidates, path: []const u8, size: u64) !*Candidate {
        if (self.by_path.get(path)) |existing| {
            existing.size = size;
            return existing;
        }
        const candidate = try self.arena.create(Candidate);
        candidate.* = .{ .path = path, .size = size };
        try self.list.append(self.arena, candidate);
        try self.by_path.put(self.arena, path, candidate);
        return candidate;
    }

    fn addOwner(list: *std.ArrayListUnmanaged(OwnerRef), arena: Allocator, owner: OwnerRef) !void {
        for (list.items) |existing| if (std.mem.eql(u8, existing.hash, owner.hash)) return;
        try list.append(arena, owner);
    }
};

const SelectedFile = struct {
    candidate: *Candidate,
    session_hash: []const u8,
    session_name: []const u8,
};

fn ownershipRoots(session: anytype, include_pending_downloads: bool) [4][]const u8 {
    return .{
        session.save_path,
        session.move_target,
        if (std.mem.eql(u8, session.final_path, session.move_target)) "" else session.final_path,
        if (include_pending_downloads and session.state == .checking and !session.files_created and
            session.final_path.len == 0 and !std.mem.eql(u8, session.download_path, session.save_path))
            session.download_path
        else
            "",
    };
}

fn addCandidateFile(
    arena: Allocator,
    candidates: *Candidates,
    root: []const u8,
    relative_path: []const u8,
    size: u64,
    selected: *std.ArrayListUnmanaged(SelectedFile),
    session_hash: []const u8,
    session_name: []const u8,
) !void {
    if (root.len == 0 or !fs.path.isAbsolute(root)) return;
    const path = try fs.path.resolve(arena, &.{ root, relative_path });
    const candidate = try candidates.add(path, size);
    // The last selected owner in request order is the one whose deletion job
    // unlinks a shared file when all of its owners are selected together.
    for (selected.items) |*item| if (item.candidate == candidate) {
        item.session_hash = session_hash;
        item.session_name = session_name;
        return;
    };
    try selected.append(arena, .{ .candidate = candidate, .session_hash = session_hash, .session_name = session_name });
}

/// Scan all torrents that survive the selection and record which of
/// `candidates` they own or may own.
fn collectOtherOwners(arena: Allocator, manager: anytype, candidates: *Candidates, selected_valid: *const std.StringHashMapUnmanaged(void), include_pending_downloads: bool) !void {
    var iter = manager.sessions.valueIterator();
    while (iter.next()) |entry| {
        const session = entry.*;
        if (selected_valid.contains(session.info_hash_hex[0..])) continue;
        const owner: OwnerRef = .{ .hash = session.info_hash_hex[0..], .name = session.name };
        const roots = ownershipRoots(session.*, include_pending_downloads);
        const active_roots = roots[0..if (include_pending_downloads) 4 else 3];
        if (session.session) |*loaded| {
            for (active_roots) |root| {
                if (root.len == 0) continue;
                if (!fs.path.isAbsolute(root)) {
                    try markUnknown(candidates, arena, owner, "");
                    continue;
                }
                if (loaded.manifest.files.len == 0) continue;
                var buffer: [4 * fs.max_path_bytes]u8 = undefined;
                for (loaded.manifest.files) |file| {
                    var scratch = std.heap.FixedBufferAllocator.init(&buffer);
                    const path = fs.path.resolve(scratch.allocator(), &.{ root, file.relative_path }) catch continue;
                    const candidate = candidates.by_path.get(path) orelse continue;
                    try Candidates.addOwner(&candidate.owners, arena, owner);
                }
            }
        } else {
            const unknown = session.is_unloadable or session.torrent_bytes.len > 0;
            for (active_roots) |root| {
                if (root.len == 0) continue;
                if (!fs.path.isAbsolute(root)) {
                    try markUnknown(candidates, arena, owner, "");
                } else if (unknown) {
                    try markUnknown(candidates, arena, owner, root);
                }
            }
            if (session.save_path.len == 0 and session.is_unloadable) try markUnknown(candidates, arena, owner, "");
        }
    }
    if (manager.has_unusable_torrents) {
        for (candidates.list.items) |candidate| candidate.unusable = true;
    }
}

fn markUnknown(candidates: *Candidates, arena: Allocator, owner: OwnerRef, root: []const u8) !void {
    for (candidates.list.items) |candidate| {
        if (!rootMatches(candidate.path, root)) continue;
        try Candidates.addOwner(&candidate.unknown_owners, arena, owner);
    }
}

fn rootMatches(path: []const u8, root: []const u8) bool {
    if (root.len <= 1) return true;
    return std.mem.startsWith(u8, path, root) and (path.len == root.len or path[root.len] == '/');
}

fn copyOwners(allocator: Allocator, candidate: *const Candidate) ![]const OwnerRef {
    var count: usize = candidate.owners.items.len;
    for (candidate.unknown_owners.items) |unknown| {
        var found = false;
        for (candidate.owners.items) |known| if (std.mem.eql(u8, known.hash, unknown.hash)) {
            found = true;
            break;
        };
        if (!found) count += 1;
    }
    if (count == 0) return &.{};
    const result = try allocator.alloc(OwnerRef, count);
    var at: usize = 0;
    for (candidate.owners.items) |owner| {
        result[at] = try copyOwner(allocator, owner);
        at += 1;
    }
    for (candidate.unknown_owners.items) |unknown| {
        var found = false;
        for (result[0..at]) |known| if (std.mem.eql(u8, known.hash, unknown.hash)) {
            found = true;
            break;
        };
        if (found) continue;
        result[at] = try copyOwner(allocator, unknown);
        at += 1;
    }
    return result[0..at];
}

fn copyOwner(allocator: Allocator, owner: OwnerRef) !OwnerRef {
    return .{
        .hash = try allocator.dupe(u8, owner.hash),
        .name = try allocator.dupe(u8, owner.name),
    };
}

const DeleteBlock = enum { none, moving, unloadable, metadata_unavailable, torrent_busy };

fn deleteBlock(manager: anytype, session: anytype) DeleteBlock {
    if (manager.torrent_move_jobs.contains(session.info_hash_hex) or
        manager.relocating_torrents.contains(session.info_hash_hex)) return .moving;
    if (session.is_unloadable) return .unloadable;
    if (manager.pending_alias_removals.items.len > 0) return .torrent_busy;
    if (session.session == null and session.torrent_bytes.len == 0) return .metadata_unavailable;
    return .none;
}

fn blockReason(block: DeleteBlock) []const u8 {
    return switch (block) {
        .none => "",
        .moving => "moving",
        .unloadable => "unloadable",
        .metadata_unavailable => "metadata_unavailable",
        .torrent_busy => "torrent_busy",
    };
}

/// Plan a batch deletion without changing any session, database row or file.
pub fn deleteSelection(allocator: Allocator, manager: anytype, hashes: []const [40]u8) !DeletePreview {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    manager.mutex.lock();
    defer manager.mutex.unlock();

    var seen: std.StringHashMapUnmanaged(void) = .empty;
    var selected_valid: std.StringHashMapUnmanaged(void) = .empty;
    var blocked: std.ArrayListUnmanaged(BlockedTorrent) = .empty;
    var candidates: Candidates = .{ .arena = arena };
    var selected_files: std.ArrayListUnmanaged(SelectedFile) = .empty;
    var selected_count: usize = 0;

    for (hashes) |*hash| {
        const hash_slice = hash[0..40];
        if (seen.contains(hash_slice)) continue;
        try seen.put(arena, hash_slice, {});
        const session = manager.sessions.get(hash_slice) orelse continue;
        selected_count += 1;
        const block = deleteBlock(manager, session);
        if (block != .none) {
            if (blocked.items.len < max_entries) try blocked.append(arena, .{
                .hash = hash_slice,
                .name = session.name,
                .reason = blockReason(block),
            });
            continue;
        }
        try selected_valid.put(arena, hash_slice, {});
        try collectSelectedDeleteFiles(arena, session, &candidates, &selected_files);
    }

    try collectOtherOwners(arena, manager, &candidates, &selected_valid, true);
    const restoring = manager.restoring.count() > 0;

    var will_delete: std.ArrayListUnmanaged(DeleteFile) = .empty;
    var will_keep: std.ArrayListUnmanaged(KeepFile) = .empty;
    var delete_count: usize = 0;
    var delete_bytes: u64 = 0;
    var keep_count: usize = 0;
    var keep_bytes: u64 = 0;

    for (selected_files.items) |selected| {
        const candidate = selected.candidate;
        const reason = keepReason(candidate, restoring) orelse {
            delete_count += 1;
            delete_bytes +|= candidate.size;
            if (will_delete.items.len < max_entries) try will_delete.append(arena, .{
                .path = try allocator.dupe(u8, candidate.path),
                .size = candidate.size,
                .torrent_hash = try allocator.dupe(u8, selected.session_hash),
                .torrent_name = try allocator.dupe(u8, arena.dupe(u8, selected.session_name) catch ""),
            });
            continue;
        };
        keep_count += 1;
        keep_bytes +|= candidate.size;
        if (will_keep.items.len < max_entries) try will_keep.append(arena, .{
            .path = try allocator.dupe(u8, candidate.path),
            .size = candidate.size,
            .reason = reason,
            .other_owners = try copyOwners(allocator, candidate),
        });
    }

    const blocked_result = try allocator.alloc(BlockedTorrent, blocked.items.len);
    for (blocked.items, 0..) |item, i| blocked_result[i] = .{
        .hash = try allocator.dupe(u8, item.hash),
        .name = try allocator.dupe(u8, item.name),
        .reason = item.reason,
    };
    const delete_result = try allocator.alloc(DeleteFile, will_delete.items.len);
    for (will_delete.items, 0..) |item, i| delete_result[i] = item;
    const keep_result = try allocator.alloc(KeepFile, will_keep.items.len);
    for (will_keep.items, 0..) |item, i| keep_result[i] = item;

    return .{
        .selected_count = selected_count,
        .blocked = blocked_result,
        .will_delete = delete_result,
        .will_delete_count = delete_count,
        .will_delete_bytes = delete_bytes,
        .will_keep = keep_result,
        .will_keep_count = keep_count,
        .will_keep_bytes = keep_bytes,
    };
}

fn collectSelectedDeleteFiles(
    arena: Allocator,
    session: anytype,
    candidates: *Candidates,
    selected_files: *std.ArrayListUnmanaged(SelectedFile),
) !void {
    var fallback: ?session_mod.Session = null;
    defer if (fallback) |saved| saved.deinit(session.allocator);
    const loaded = if (session.session) |*ready| ready else blk: {
        if (session.torrent_bytes.len == 0 or session.is_unloadable) return;
        fallback = session_mod.Session.loadForSeeding(session.allocator, session.torrent_bytes, session.save_path) catch return;
        break :blk &fallback.?;
    };
    const hash = session.info_hash_hex[0..];
    const name = session.name;
    for (loaded.manifest.files) |file| {
        try addCandidateFile(arena, candidates, session.save_path, file.relative_path, file.length, selected_files, hash, name);
    }
    if (loaded.metainfo.hasPadding() and session.torrent_bytes.len > 0) {
        const padding = manifest_mod.paddingFiles(arena, session.torrent_bytes) catch &.{};
        for (padding) |file| {
            try addCandidateFile(arena, candidates, session.save_path, file.relative_path, file.length, selected_files, hash, name);
        }
    }
}

fn keepReason(candidate: *const Candidate, restoring: bool) ?[]const u8 {
    if (candidate.owners.items.len > 0) return "shared";
    if (restoring) return "restore_in_progress";
    if (candidate.unusable) return "unusable_torrents";
    if (candidate.unknown_owners.items.len > 0) return "ownership_unknown";
    return null;
}

pub const MoveError = error{ TorrentNotFound, InvalidSavePath, PathOutsideAllowedRoots, OutOfMemory };

/// Plan moving one torrent without creating directories or touching files.
/// Destination collisions with non-Varuna files on disk are not probed here;
/// the move job checks and enforces them before publishing any file.
pub fn moveOne(allocator: Allocator, manager: anytype, hash: []const u8, location: []const u8) MoveError!MovePreview {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    manager.mutex.lock();
    defer manager.mutex.unlock();

    const session = manager.sessions.get(hash) orelse return error.TorrentNotFound;
    if (!fs.path.isAbsolute(location)) return error.InvalidSavePath;
    try manager.roots.validate(location);
    try manager.roots.validate(session.save_path);
    const destination = try fs.path.resolve(allocator, &.{location});
    const source = session.save_path;
    const same = std.mem.eql(u8, source, destination);

    var preview: MovePreview = .{
        .hash = try allocator.dupe(u8, session.info_hash_hex[0..]),
        .name = try allocator.dupe(u8, session.name),
        .source = try allocator.dupe(u8, source),
        .destination = destination,
        .same_destination = same,
    };

    const block = moveBlock(manager, session, location, same);
    if (block) |reason| {
        preview.can_move = false;
        preview.reason = reason;
        return preview;
    }
    if (same) return preview;

    // A magnet link without metadata has no files to move; setLocation updates
    // its save path directly.
    if (session.session == null and session.torrent_bytes.len == 0) return preview;

    var fallback: ?session_mod.Session = null;
    defer if (fallback) |saved| saved.deinit(session.allocator);
    const loaded = if (session.session) |*ready| ready else blk: {
        fallback = session_mod.Session.loadForSeeding(session.allocator, session.torrent_bytes, source) catch {
            preview.can_move = false;
            preview.reason = "metadata_unavailable";
            return preview;
        };
        break :blk &fallback.?;
    };
    const files = loaded.manifest.files;
    preview.file_count = files.len;
    for (files) |file| preview.total_bytes +|= file.length;
    if (files.len == 0) return preview;

    var source_candidates: Candidates = .{ .arena = arena };
    var dest_candidates: Candidates = .{ .arena = arena };
    for (files) |file| {
        if (source.len > 0 and fs.path.isAbsolute(source)) {
            const path = try fs.path.resolve(arena, &.{ source, file.relative_path });
            _ = try source_candidates.add(path, file.length);
        }
        const path = try fs.path.resolve(arena, &.{ destination, file.relative_path });
        _ = try dest_candidates.add(path, file.length);
    }
    var selected_valid: std.StringHashMapUnmanaged(void) = .empty;
    try selected_valid.put(arena, session.info_hash_hex[0..], {});
    try collectOtherOwners(arena, manager, &source_candidates, &selected_valid, false);
    try collectOtherOwners(arena, manager, &dest_candidates, &selected_valid, false);
    const restoring = manager.restoring.count() > 0;

    var conflicts: std.ArrayListUnmanaged(MoveIssue) = .empty;
    var conflict_count: usize = 0;
    for (dest_candidates.list.items) |candidate| {
        const issue_reason = pathIssueReason(candidate, restoring, true) orelse continue;
        conflict_count += 1;
        if (conflicts.items.len < max_entries) try conflicts.append(arena, .{
            .path = try allocator.dupe(u8, candidate.path),
            .size = candidate.size,
            .reason = issue_reason,
            .other_owners = try copyOwners(allocator, candidate),
        });
    }

    var shared_sources: std.ArrayListUnmanaged(MoveIssue) = .empty;
    var shared_count: usize = 0;
    for (source_candidates.list.items) |candidate| {
        const issue_reason = pathIssueReason(candidate, restoring, false) orelse continue;
        shared_count += 1;
        if (shared_sources.items.len < max_entries) try shared_sources.append(arena, .{
            .path = try allocator.dupe(u8, candidate.path),
            .size = candidate.size,
            .reason = issue_reason,
            .other_owners = try copyOwners(allocator, candidate),
        });
    }

    preview.conflicts = try allocator.dupe(MoveIssue, conflicts.items);
    preview.conflict_count = conflict_count;
    preview.shared_sources = try allocator.dupe(MoveIssue, shared_sources.items);
    preview.shared_source_count = shared_count;
    if (conflict_count > 0) {
        preview.can_move = false;
        preview.reason = "destination_conflict";
    } else if (shared_count > 0) {
        preview.can_move = false;
        preview.reason = "shared_source";
    }
    return preview;
}

fn moveBlock(manager: anytype, session: anytype, location: []const u8, same_destination: bool) ?[]const u8 {
    if (manager.torrent_move_jobs.contains(session.info_hash_hex) or
        manager.relocating_torrents.contains(session.info_hash_hex)) return "already_moving";
    if (session.state == .checking) return "checking";
    if (session.is_unloadable) return "unloadable";
    const back = session.move_split and same_destination;
    if (session.move_split and !back and !std.mem.eql(u8, location, session.move_target)) return "move_unfinished";
    if (!fs.path.isAbsolute(session.save_path)) return "source_not_absolute";
    return null;
}

fn pathIssueReason(candidate: *const Candidate, restoring: bool, destination: bool) ?[]const u8 {
    if (candidate.owners.items.len > 0) return if (destination) "owned_by_torrent" else "shared";
    if (restoring) return "ownership_unknown";
    if (candidate.unusable) return "ownership_unknown";
    if (candidate.unknown_owners.items.len > 0) return "ownership_unknown";
    return null;
}
