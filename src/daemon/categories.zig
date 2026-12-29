const std = @import("std");
const json_body = @import("../rpc/json_body.zig");
const ShareLimitAction = @import("../share_limit_action.zig").ShareLimitAction;

/// qBittorrent 5.3.2's share-limits mode for a category or torrent.
pub const ShareLimitsMode = enum {
    default,
    alternate,
    match_all,
    match_any,

    pub fn parse(text: []const u8) ShareLimitsMode {
        if (std.mem.eql(u8, text, "MatchAll")) return .match_all;
        if (std.mem.eql(u8, text, "MatchAny")) return .match_any;
        return if (std.mem.eql(u8, text, "Alternate")) .alternate else .default;
    }

    pub fn webapiName(self: ShareLimitsMode) []const u8 {
        return switch (self) {
            .default => "Default",
            .alternate => "Alternate",
            .match_all => "MatchAll",
            .match_any => "MatchAny",
        };
    }
};

pub const DownloadPath = union(enum) {
    inherit,
    disabled,
    enabled: []const u8,

    pub fn jsonStringify(self: DownloadPath, writer: anytype) !void {
        switch (self) {
            .inherit => try writer.write(null),
            .disabled => try writer.write(false),
            .enabled => |path| try writer.write(json_body.text(path)),
        }
    }
};

/// The category options that qBittorrent 5.3.2 reports in
/// `torrents/categories` and `sync/maindata`. Every field is optional in a
/// request: what is left out keeps its previous value.
pub const Options = struct {
    save_path: ?[]const u8 = null,
    download_path: ?DownloadPath = null,
    ratio_limit: ?f64 = null,
    seeding_time_limit: ?i64 = null,
    inactive_seeding_time_limit: ?i64 = null,
    share_limit_action: ?ShareLimitAction = null,
    share_limits_mode: ?ShareLimitsMode = null,
};

/// qBittorrent's defaults. -2 means "use the global setting"; -1 means "no
/// limit".
pub const defaults = Options{
    .download_path = null,
    .ratio_limit = -2,
    .seeding_time_limit = -2,
    .inactive_seeding_time_limit = -2,
    .share_limit_action = .default,
    .share_limits_mode = .default,
};

/// A torrent category with an optional save path override and qBittorrent
/// 5.3.2's share-limit options.
pub const Category = struct {
    name: []const u8,
    save_path: []const u8,
    download_path: DownloadPath = .inherit,
    ratio_limit: f64 = -2,
    seeding_time_limit: i64 = -2,
    inactive_seeding_time_limit: i64 = -2,
    share_limit_action: ShareLimitAction = .default,
    share_limits_mode: ShareLimitsMode = .default,

    pub fn options(self: Category) Options {
        var result: Options = .{};
        inline for (comptime std.meta.fieldNames(Options)) |field| @field(result, field) = @field(self, field);
        return result;
    }

    pub fn json(self: Category) CategoryJson {
        return .{
            .name = json_body.text(self.name),
            .savePath = json_body.text(self.save_path),
            .download_path = self.download_path,
            .ratio_limit = self.ratio_limit,
            .seeding_time_limit = self.seeding_time_limit,
            .inactive_seeding_time_limit = self.inactive_seeding_time_limit,
            .share_limit_action = self.share_limit_action.webapiName(),
            .share_limits_mode = self.share_limits_mode.webapiName(),
        };
    }
};

/// qBittorrent's rule: `/` separates a category from its subcategory. Varuna
/// additionally refuses names that could act as path components, so a category
/// name can never escape a directory when it is used to build a path.
pub fn isValidName(name: []const u8) bool {
    if (name.len == 0) return false;
    if (name[0] == '/' or name[name.len - 1] == '/') return false;
    if (std.mem.indexOf(u8, name, "//") != null) return false;
    if (std.mem.indexOfScalar(u8, name, '\\') != null) return false;
    for (name) |c| {
        // NUL and every ASCII control character, including DEL.
        if (c < 0x20 or c == 0x7f) return false;
    }
    // `.` and `..` are never a valid category or subcategory component.
    var iter = std.mem.splitScalar(u8, name, '/');
    while (iter.next()) |component| {
        if (std.mem.eql(u8, component, ".") or std.mem.eql(u8, component, "..")) return false;
    }
    return true;
}

/// In-memory store for torrent categories.
/// Thread-safety: callers must hold the SessionManager mutex.
pub const CategoryStore = struct {
    allocator: std.mem.Allocator,
    categories: std.StringHashMap(Category),

    pub fn init(allocator: std.mem.Allocator) CategoryStore {
        return .{
            .allocator = allocator,
            .categories = std.StringHashMap(Category).init(allocator),
        };
    }

    pub fn deinit(self: *CategoryStore) void {
        var iter = self.categories.iterator();
        while (iter.next()) |entry| {
            self.freeCategory(entry.value_ptr.*);
        }
        self.categories.deinit();
    }

    fn freeCategory(self: *CategoryStore, category: Category) void {
        self.allocator.free(category.name);
        self.allocator.free(category.save_path);
        if (category.download_path == .enabled) self.allocator.free(category.download_path.enabled);
    }

    /// Create a new category. Returns error if it already exists.
    pub fn create(self: *CategoryStore, name: []const u8, options: Options) !void {
        if (!isValidName(name)) return error.InvalidCategoryName;
        if (self.categories.contains(name)) return error.CategoryAlreadyExists;

        const owned_name = try self.allocator.dupe(u8, name);
        errdefer self.allocator.free(owned_name);
        const owned_path = try self.allocator.dupe(u8, options.save_path orelse "");
        errdefer self.allocator.free(owned_path);
        var category: Category = .{ .name = owned_name, .save_path = owned_path };
        try self.applyOptions(&category, options);
        errdefer if (category.download_path == .enabled) self.allocator.free(category.download_path.enabled);
        try self.categories.put(owned_name, category);
    }

    /// Edit an existing category. Fields that are left out keep their value.
    /// Returns error if the category is not found.
    pub fn edit(self: *CategoryStore, name: []const u8, options: Options) !void {
        const entry = self.categories.getPtr(name) orelse return error.CategoryNotFound;
        const path = if (options.save_path) |p| try self.allocator.dupe(u8, p) else null;
        errdefer if (path) |p| self.allocator.free(p);
        try self.applyOptions(entry, options);
        if (path) |owned_path| {
            self.allocator.free(entry.save_path);
            entry.save_path = owned_path;
        }
    }

    fn applyOptions(self: *CategoryStore, category: *Category, options: Options) !void {
        if (options.download_path) |download_path| {
            const owned: DownloadPath = switch (download_path) {
                .enabled => |path| .{ .enabled = try self.allocator.dupe(u8, path) },
                else => download_path,
            };
            if (category.download_path == .enabled) self.allocator.free(category.download_path.enabled);
            category.download_path = owned;
        }
        if (options.ratio_limit) |ratio_limit| category.ratio_limit = ratio_limit;
        if (options.seeding_time_limit) |limit| category.seeding_time_limit = limit;
        if (options.inactive_seeding_time_limit) |limit| category.inactive_seeding_time_limit = limit;
        if (options.share_limit_action) |action| category.share_limit_action = action;
        if (options.share_limits_mode) |mode| category.share_limits_mode = mode;
    }

    /// Remove a category by name. No-op if it doesn't exist (matching qBittorrent behavior).
    pub fn remove(self: *CategoryStore, name: []const u8) void {
        if (self.categories.fetchRemove(name)) |kv| {
            self.freeCategory(kv.value);
        }
    }

    /// Get a category by name.
    pub fn get(self: *const CategoryStore, name: []const u8) ?Category {
        return self.categories.get(name);
    }

    /// Serialize all categories as JSON: {"name":{"name":"...","savePath":"...",
    /// "download_path":null,"ratio_limit":-2,...},...}
    pub fn serializeJson(self: *CategoryStore, allocator: std.mem.Allocator) ![]u8 {
        return json_body.alloc(allocator, self);
    }

    pub fn jsonStringify(self: *const CategoryStore, writer: anytype) !void {
        try writer.beginObject();
        var iter = self.categories.valueIterator();
        while (iter.next()) |category| {
            try json_body.text(category.name).writeField(writer);
            try writer.write(category.json());
        }
        try writer.endObject();
    }
};

/// The exact field set and names of a qBittorrent 5.3.2 category object.
pub const CategoryJson = struct {
    name: json_body.Text,
    savePath: json_body.Text,
    download_path: DownloadPath,
    ratio_limit: f64,
    seeding_time_limit: i64,
    inactive_seeding_time_limit: i64,
    share_limit_action: []const u8,
    share_limits_mode: []const u8,
};

/// In-memory store for torrent tags.
/// Thread-safety: callers must hold the SessionManager mutex.
pub const TagStore = struct {
    allocator: std.mem.Allocator,
    tags: std.StringHashMap(void),

    pub fn init(allocator: std.mem.Allocator) TagStore {
        return .{
            .allocator = allocator,
            .tags = std.StringHashMap(void).init(allocator),
        };
    }

    pub fn deinit(self: *TagStore) void {
        var iter = self.tags.iterator();
        while (iter.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
        }
        self.tags.deinit();
    }

    /// Create a tag. No-op if it already exists.
    pub fn create(self: *TagStore, name: []const u8) !void {
        if (name.len == 0) return;
        if (self.tags.contains(name)) return;
        const owned = try self.allocator.dupe(u8, name);
        errdefer self.allocator.free(owned);
        try self.tags.put(owned, {});
    }

    /// Delete a tag. No-op if it doesn't exist.
    pub fn delete(self: *TagStore, name: []const u8) void {
        if (self.tags.fetchRemove(name)) |kv| {
            self.allocator.free(kv.key);
        }
    }

    /// Check if a tag exists.
    pub fn contains(self: *const TagStore, name: []const u8) bool {
        return self.tags.contains(name);
    }

    /// Serialize all tags as JSON array: ["tag1","tag2",...]
    pub fn serializeJson(self: *TagStore, allocator: std.mem.Allocator) ![]u8 {
        return json_body.alloc(allocator, self);
    }

    pub fn jsonStringify(self: *const TagStore, writer: anytype) !void {
        try writer.beginArray();
        var iter = self.tags.keyIterator();
        while (iter.next()) |tag| try writer.write(json_body.text(tag.*));
        try writer.endArray();
    }
};

// ── Tests ─────────────────────────────────────────────────

test "category store create and list" {
    const allocator = std.testing.allocator;
    var store = CategoryStore.init(allocator);
    defer store.deinit();

    try store.create("movies", .{ .save_path = "/data/movies" });
    try store.create("tv", .{ .save_path = "/data/tv" });

    try std.testing.expectError(error.CategoryAlreadyExists, store.create("movies", .{ .save_path = "/other" }));
    try std.testing.expectError(error.InvalidCategoryName, store.create("", .{}));

    const cat = store.get("movies").?;
    try std.testing.expectEqualStrings("movies", cat.name);
    try std.testing.expectEqualStrings("/data/movies", cat.save_path);
    try std.testing.expectEqual(@as(f64, -2), cat.ratio_limit);
    try std.testing.expectEqual(ShareLimitAction.default, cat.share_limit_action);

    const json = try store.serializeJson(allocator);
    defer allocator.free(json);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"movies\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"tv\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"download_path\":null") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"ratio_limit\":-2") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"seeding_time_limit\":-2") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"share_limits_mode\":\"Default\"") != null);
}

test "category store edit keeps fields that are left out" {
    const allocator = std.testing.allocator;
    var store = CategoryStore.init(allocator);
    defer store.deinit();

    try store.create("movies", .{ .save_path = "/data/movies", .ratio_limit = 3.5 });
    // Edit without savePath must preserve it, as qBittorrent does.
    try store.edit("movies", .{ .ratio_limit = 5 });

    const cat = store.get("movies").?;
    try std.testing.expectEqualStrings("/data/movies", cat.save_path);
    try std.testing.expectEqual(@as(f64, 5), cat.ratio_limit);

    try store.edit("movies", .{ .save_path = "/new/path" });
    try std.testing.expectEqualStrings("/new/path", store.get("movies").?.save_path);
    try std.testing.expectEqual(@as(f64, 5), store.get("movies").?.ratio_limit);

    try std.testing.expectError(error.CategoryNotFound, store.edit("nonexistent", .{ .save_path = "/path" }));

    store.remove("movies");
    try std.testing.expect(store.get("movies") == null);
    store.remove("nonexistent");
}

test "category options round-trip through JSON" {
    const allocator = std.testing.allocator;
    var store = CategoryStore.init(allocator);
    defer store.deinit();
    try store.create("opts", .{
        .save_path = "/srv/opts",
        .download_path = .{ .enabled = "/srv/incomplete" },
        .ratio_limit = 2.5,
        .seeding_time_limit = 60,
        .inactive_seeding_time_limit = 30,
        .share_limit_action = .remove_with_content,
        .share_limits_mode = .alternate,
    });
    const json = try store.serializeJson(allocator);
    defer allocator.free(json);
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, json, .{});
    defer parsed.deinit();
    const cat = parsed.value.object.get("opts").?.object;
    try std.testing.expectEqualStrings("/srv/opts", cat.get("savePath").?.string);
    try std.testing.expectEqualStrings("/srv/incomplete", cat.get("download_path").?.string);
    try std.testing.expectEqual(@as(f64, 2.5), cat.get("ratio_limit").?.float);
    try std.testing.expectEqual(@as(i64, 60), cat.get("seeding_time_limit").?.integer);
    try std.testing.expectEqual(@as(i64, 30), cat.get("inactive_seeding_time_limit").?.integer);
    try std.testing.expectEqualStrings("RemoveWithContent", cat.get("share_limit_action").?.string);
    try std.testing.expectEqualStrings("Alternate", cat.get("share_limits_mode").?.string);
}

test "category names cannot be path components" {
    try std.testing.expect(isValidName("movies"));
    try std.testing.expect(isValidName("movies/2024"));
    try std.testing.expect(!isValidName(""));
    try std.testing.expect(!isValidName("."));
    try std.testing.expect(!isValidName(".."));
    try std.testing.expect(!isValidName("a/.."));
    try std.testing.expect(!isValidName("../etc"));
    try std.testing.expect(!isValidName("a/./b"));
    try std.testing.expect(!isValidName("a\x00b"));
    try std.testing.expect(!isValidName("a\x01b"));
    try std.testing.expect(!isValidName("a\x7fb"));
    try std.testing.expect(!isValidName("a\\b"));
    try std.testing.expect(!isValidName("/a"));
    try std.testing.expect(!isValidName("a//b"));
}

test "tag store create and delete" {
    const allocator = std.testing.allocator;
    var store = TagStore.init(allocator);
    defer store.deinit();

    try store.create("linux");
    try store.create("archived");
    try store.create("linux"); // duplicate is no-op

    try std.testing.expect(store.contains("linux"));
    try std.testing.expect(store.contains("archived"));

    const json = try store.serializeJson(allocator);
    defer allocator.free(json);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"linux\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"archived\"") != null);

    store.delete("linux");
    try std.testing.expect(!store.contains("linux"));

    // Deleting nonexistent tag is a no-op
    store.delete("nonexistent");
}

test "tag store empty serialization" {
    const allocator = std.testing.allocator;
    var store = TagStore.init(allocator);
    defer store.deinit();

    const json = try store.serializeJson(allocator);
    defer allocator.free(json);
    try std.testing.expectEqualStrings("[]", json);
}

test "names are escaped in JSON" {
    const allocator = std.testing.allocator;
    var categories = CategoryStore.init(allocator);
    defer categories.deinit();
    try categories.create("a \"b\"", .{ .save_path = "/c\xff\\" });
    const json = try categories.serializeJson(allocator);
    defer allocator.free(json);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"a \\\"b\\\"\":{") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"savePath\":\"/c\u{FFFD}\\\\\"") != null);
    var tags = TagStore.init(allocator);
    defer tags.deinit();
    try tags.create("\"\n");
    const tag_json = try tags.serializeJson(allocator);
    defer allocator.free(tag_json);
    try std.testing.expectEqualStrings("[\"\\\"\\n\"]", tag_json);
}

test "category store empty serialization" {
    const allocator = std.testing.allocator;
    var store = CategoryStore.init(allocator);
    defer store.deinit();

    const json = try store.serializeJson(allocator);
    defer allocator.free(json);
    try std.testing.expectEqualStrings("{}", json);
}
