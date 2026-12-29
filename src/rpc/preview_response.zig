//! JSON responses for the read-only native delete and move preview endpoints.
const std = @import("std");
const server = @import("server.zig");
const json_response = @import("json_body.zig");
const preview = @import("../daemon/preview.zig");

const OwnerJson = struct {
    hash: json_response.Text,
    name: json_response.Text,
};

const BlockedJson = struct {
    hash: json_response.Text,
    name: json_response.Text,
    reason: json_response.Text,
};

const DeleteFileJson = struct {
    path: json_response.Text,
    size: u64,
    torrent_hash: json_response.Text,
    torrent_name: json_response.Text,
};

const KeepFileJson = struct {
    path: json_response.Text,
    size: u64,
    reason: json_response.Text,
    other_owners: []const OwnerJson,
};

const DeletePreviewJson = struct {
    selected_count: usize,
    blocked: []const BlockedJson,
    will_delete: []const DeleteFileJson,
    will_delete_count: usize,
    will_delete_bytes: u64,
    will_keep: []const KeepFileJson,
    will_keep_count: usize,
    will_keep_bytes: u64,
};

const MoveIssueJson = struct {
    path: json_response.Text,
    size: u64,
    reason: json_response.Text,
    other_owners: []const OwnerJson,
};

const MovePreviewJson = struct {
    hash: json_response.Text,
    name: json_response.Text,
    source: json_response.Text,
    destination: json_response.Text,
    same_destination: bool,
    file_count: usize,
    total_bytes: u64,
    can_move: bool,
    reason: json_response.Text,
    conflicts: []const MoveIssueJson,
    conflict_count: usize,
    shared_sources: []const MoveIssueJson,
    shared_source_count: usize,
};

pub fn deleteResponse(allocator: std.mem.Allocator, manager: anytype, hashes: []const [40]u8) server.Response {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const plan = preview.deleteSelection(arena, manager, hashes) catch
        return .{ .status = 500, .body = "{\"error\":\"internal\"}" };

    const blocked = arena.alloc(BlockedJson, plan.blocked.len) catch
        return oom();
    for (plan.blocked, blocked) |item, *out| out.* = .{
        .hash = json_response.text(item.hash),
        .name = json_response.text(item.name),
        .reason = json_response.text(item.reason),
    };

    const deletes = arena.alloc(DeleteFileJson, plan.will_delete.len) catch
        return oom();
    for (plan.will_delete, deletes) |item, *out| out.* = .{
        .path = json_response.text(item.path),
        .size = item.size,
        .torrent_hash = json_response.text(item.torrent_hash),
        .torrent_name = json_response.text(item.torrent_name),
    };

    const keeps = arena.alloc(KeepFileJson, plan.will_keep.len) catch
        return oom();
    for (plan.will_keep, keeps) |item, *out| out.* = .{
        .path = json_response.text(item.path),
        .size = item.size,
        .reason = json_response.text(item.reason),
        .other_owners = ownersJson(arena, item.other_owners) catch return oom(),
    };

    return json_response.response(allocator, 200, DeletePreviewJson{
        .selected_count = plan.selected_count,
        .blocked = blocked,
        .will_delete = deletes,
        .will_delete_count = plan.will_delete_count,
        .will_delete_bytes = plan.will_delete_bytes,
        .will_keep = keeps,
        .will_keep_count = plan.will_keep_count,
        .will_keep_bytes = plan.will_keep_bytes,
    });
}

pub fn moveResponse(allocator: std.mem.Allocator, manager: anytype, hash: []const u8, location: []const u8) server.Response {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const plan = preview.moveOne(arena, manager, hash, location) catch |err| return switch (err) {
        error.TorrentNotFound => .{ .status = 404, .body = "{\"error\":\"torrent not found\"}" },
        error.InvalidSavePath => .{ .status = 400, .body = "{\"error\":\"InvalidSavePath\"}" },
        error.PathOutsideAllowedRoots => .{ .status = 403, .body = "{\"error\":\"PathOutsideAllowedRoots\"}" },
        error.OutOfMemory => oom(),
    };

    const conflicts = arena.alloc(MoveIssueJson, plan.conflicts.len) catch return oom();
    for (plan.conflicts, conflicts) |item, *out| out.* = .{
        .path = json_response.text(item.path),
        .size = item.size,
        .reason = json_response.text(item.reason),
        .other_owners = ownersJson(arena, item.other_owners) catch return oom(),
    };
    const shared = arena.alloc(MoveIssueJson, plan.shared_sources.len) catch return oom();
    for (plan.shared_sources, shared) |item, *out| out.* = .{
        .path = json_response.text(item.path),
        .size = item.size,
        .reason = json_response.text(item.reason),
        .other_owners = ownersJson(arena, item.other_owners) catch return oom(),
    };

    return json_response.response(allocator, 200, MovePreviewJson{
        .hash = json_response.text(plan.hash),
        .name = json_response.text(plan.name),
        .source = json_response.text(plan.source),
        .destination = json_response.text(plan.destination),
        .same_destination = plan.same_destination,
        .file_count = plan.file_count,
        .total_bytes = plan.total_bytes,
        .can_move = plan.can_move,
        .reason = json_response.text(plan.reason),
        .conflicts = conflicts,
        .conflict_count = plan.conflict_count,
        .shared_sources = shared,
        .shared_source_count = plan.shared_source_count,
    });
}

fn ownersJson(allocator: std.mem.Allocator, owners: []const preview.OwnerRef) ![]const OwnerJson {
    const result = try allocator.alloc(OwnerJson, owners.len);
    for (owners, result) |owner, *out| out.* = .{
        .hash = json_response.text(owner.hash),
        .name = json_response.text(owner.name),
    };
    return result;
}

fn oom() server.Response {
    return .{ .status = 500, .body = "{\"error\":\"internal\"}" };
}
