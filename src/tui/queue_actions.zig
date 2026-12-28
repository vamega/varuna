//! The WebAPI applies queue changes in request order. Order marked torrents so
//! moving them together preserves their places relative to each other.
const std = @import("std");
const store_mod = @import("store.zig");
const Allocator = std.mem.Allocator;
const Store = store_mod.Store;
const Hash = @import("api.zig").Hash;
pub const ShareLimitAction = @import("varuna").share_limit_action.ShareLimitAction;

pub const Action = enum {
    up,
    down,
    top,
    bottom,
    force_start,
    normal_start,
    super_seeding,
    share_limits,

    pub fn shortcut(self: Action) u8 {
        return switch (self) {
            .up => 'u',
            .down => 'd',
            .top => 't',
            .bottom => 'b',
            .force_start => 'f',
            .normal_start => 'n',
            .super_seeding => 's',
            .share_limits => 'l',
        };
    }

    pub fn label(self: Action, all_super_seeding: bool) []const u8 {
        return switch (self) {
            .up => "Move up",
            .down => "Move down",
            .top => "Move to top",
            .bottom => "Move to bottom",
            .force_start => "Force start",
            .normal_start => "Start normally",
            .super_seeding => if (all_super_seeding) "Disable super-seeding" else "Enable super-seeding",
            .share_limits => "Set share limits",
        };
    }

    pub fn reorder_path(self: Action) ?[]const u8 {
        return switch (self) {
            .up => "torrents/increasePrio",
            .down => "torrents/decreasePrio",
            .top => "torrents/topPrio",
            .bottom => "torrents/bottomPrio",
            else => null,
        };
    }
};

pub const Common = struct {
    force_start: ?bool = null,
    super_seeding: ?bool = null,
    ratio_limit: ?f64 = null,
    seeding_time_limit: ?i64 = null,
    inactive_seeding_time_limit: ?i64 = null,
    share_limit_action: ?ShareLimitAction = null,

    /// Null means the selected torrents report different values, or the
    /// server did not supply that field.
    pub fn read(store: *const Store, hashes: []const u8) Common {
        var result: Common = .{};
        var first = true;
        var it = std.mem.splitScalar(u8, hashes, '|');
        while (it.next()) |hash| {
            if (hash.len != @sizeOf(Hash)) continue;
            const torrent = store.get(hash[0..40].*) orelse continue;
            inline for (comptime std.meta.fieldNames(Common)) |name| {
                const value = @field(torrent, name);
                if (first or @field(result, name) != value)
                    @field(result, name) = if (first) value else null;
            }
            first = false;
        }
        return result;
    }
};

const Entry = struct {
    hash: Hash,
    position: i64,

    fn before(descending: bool, lhs: Entry, rhs: Entry) bool {
        return if (descending) lhs.position > rhs.position else lhs.position < rhs.position;
    }
};

pub fn ordered_hashes(allocator: Allocator, store: *const Store, hashes: []const u8, action: Action) Allocator.Error![]u8 {
    var entries: std.ArrayList(Entry) = .empty;
    defer entries.deinit(allocator);
    var it = std.mem.splitScalar(u8, hashes, '|');
    while (it.next()) |text| {
        if (text.len != @sizeOf(Hash)) continue;
        const hash = text[0..40].*;
        if (store.get(hash)) |torrent| try entries.append(allocator, .{ .hash = hash, .position = torrent.priority });
    }
    std.mem.sort(Entry, entries.items, action == .top or action == .down, Entry.before);

    // Skip a contiguous selected block pinned against the edge, so the
    // daemon does not move those torrents past one another.
    var blocked: usize = 0;
    if (action == .up or action == .down) {
        var edge: i64 = 1;
        const step: i64 = if (action == .up) 1 else -1;
        if (action == .down) {
            for (store.torrents.items) |torrent| edge = @max(edge, torrent.priority);
        }
        for (entries.items) |entry| {
            if (entry.position != edge or edge <= 0) break;
            blocked += 1;
            edge += step;
        }
    }

    var result: std.ArrayList(u8) = .empty;
    errdefer result.deinit(allocator);
    for (entries.items[blocked..]) |entry| {
        if (result.items.len > 0) try result.append(allocator, '|');
        try result.appendSlice(allocator, &entry.hash);
    }
    return result.toOwnedSlice(allocator);
}
