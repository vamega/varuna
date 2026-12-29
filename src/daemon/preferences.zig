//! Preference patches and their origin. A missing field keeps its prior
//! value, including when an API update is saved across daemon runs.

const std = @import("std");
pub const default_save_path = "/tmp/varuna-downloads";

pub fn validateStorage(roots: @import("../storage/path_confinement.zig").Roots, save: ?[]const u8, temp: ?[]const u8) !void {
    if (save) |path| try roots.validate(path);
    if (temp) |path| if (path.len != 0) try roots.validate(path);
}

/// Settings and torrent storage pass these paths to the local filesystem.
pub fn validPath(path: []const u8) bool {
    if (!std.fs.path.isAbsolute(path) or path.len >= std.Io.Dir.max_path_bytes or
        std.mem.indexOfScalar(u8, path, 0) != null)
    {
        return false;
    }
    var components = std.mem.tokenizeScalar(u8, path, std.fs.path.sep);
    while (components.next()) |name| {
        if (name.len > std.Io.Dir.max_name_bytes) return false;
    }
    return true;
}

pub const Update = struct {
    dl_limit: ?u64 = null,
    up_limit: ?u64 = null,
    max_ratio_enabled: ?bool = null,
    max_ratio: ?f64 = null,
    max_ratio_act: ?u8 = null,
    max_seeding_time_enabled: ?bool = null,
    max_seeding_time: ?i64 = null,
    max_inactive_seeding_time_enabled: ?bool = null,
    max_inactive_seeding_time: ?i64 = null,
    queueing_enabled: ?bool = null,
    max_active_downloads: ?i32 = null,
    max_active_uploads: ?i32 = null,
    max_active_torrents: ?i32 = null,
    dht: ?bool = null,
    pex: ?bool = null,
    enable_utp: ?bool = null,
    outgoing_tcp: ?bool = null,
    outgoing_utp: ?bool = null,
    incoming_tcp: ?bool = null,
    incoming_utp: ?bool = null,
    transport_disposition: ?u8 = null,
    web_seed_max_request_bytes: ?u32 = null,
    banned_IPs: ?[]const u8 = null,
    listen_port: ?u16 = null,
    current_network_interface: ?[]const u8 = null,
    max_connec: ?i64 = null,
    save_path: ?[]const u8 = null,
    encryption: ?u8 = null,
    temp_path: ?[]const u8 = null,
    temp_path_enabled: ?bool = null,
    auto_tmm_enabled: ?bool = null,
    torrent_changed_tmm_enabled: ?bool = null,
    save_path_changed_tmm_enabled: ?bool = null,
    category_changed_tmm_enabled: ?bool = null,

    pub fn fields(self: Update) Fields {
        var result: Fields = .empty;
        inline for (comptime std.enums.values(Field)) |field| {
            if (@field(self, @tagName(field)) != null) result.insert(field);
        }
        return result;
    }

    pub fn changesTransport(self: Update) bool {
        return self.transport_disposition != null or self.enable_utp != null or
            self.incoming_tcp != null or self.incoming_utp != null or
            self.outgoing_tcp != null or self.outgoing_utp != null;
    }
};

pub const Field = std.meta.FieldEnum(Update);
pub const field_count = std.meta.fieldNames(Field).len;
pub const Fields = std.EnumSet(Field);
pub const transport_fields = Fields.init(.{
    .transport_disposition = true,
    .enable_utp = true,
    .incoming_tcp = true,
    .incoming_utp = true,
    .outgoing_tcp = true,
    .outgoing_utp = true,
});

pub const Origin = enum {
    builtin_default,
    toml,
    saved_api,
    api_save_pending,
    api_in_memory,
};

pub const Origins = struct {
    toml: Fields = .empty,
    /// Set at startup for fields restored from the resume database.
    saved: Fields = .empty,
    /// Set as soon as a runtime setting is updated. A new write replaces the
    /// ticket for that field so an older commit cannot report it as saved.
    latest: std.EnumArray(Field, Latest) = .initFill(.{}),

    pub const Latest = struct { changed: bool = false, ticket: ?u64 = null };

    pub fn note(self: *Origins, changed: Fields, ticket: ?u64) void {
        var iter = changed.iterator();
        while (iter.next()) |field| self.latest.set(field, .{ .changed = true, .ticket = ticket });
    }
};

pub const Row = struct { key: []const u8, json: []const u8 };

/// Encode fields separately so SQL can update a sparse patch in one transaction
/// without relying on the SQLite JSON extension.
pub fn encode(allocator: std.mem.Allocator, update: Update, rows: *[field_count]Row) ![]const Row {
    var len: usize = 0;
    inline for (comptime std.enums.values(Field)) |field| {
        if (field != .banned_IPs) {
            if (@field(update, @tagName(field))) |value| {
                rows[len] = .{ .key = @tagName(field), .json = try std.json.Stringify.valueAlloc(allocator, value, .{}) };
                len += 1;
            }
        }
    }
    return rows[0..len];
}

/// The arena owns path fields. An older daemon can skip a field it cannot read.
pub fn decode(arena: std.mem.Allocator, update: *Update, row: Row) !void {
    inline for (comptime std.enums.values(Field)) |field| {
        if (std.mem.eql(u8, row.key, @tagName(field))) {
            const T = @typeInfo(@FieldType(Update, @tagName(field))).optional.child;
            @field(update, @tagName(field)) = try std.json.parseFromSliceLeaky(T, arena, row.json, .{ .allocate = .alloc_always });
            return;
        }
    }
}
