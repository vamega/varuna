//! Resolve a snapshot of the settings without touching the filesystem. The
//! caller owns the arena and checks containment before publishing the result.
const std = @import("std");
const categories = @import("categories.zig");
const preferences = @import("preferences.zig");
const Roots = @import("../storage/path_confinement.zig").Roots;

pub const DesiredPlacement = struct {
    save_path: []const u8,
    download_path: []const u8,

    pub fn validate(self: DesiredPlacement, roots: Roots) !void {
        try preferences.validateStorage(roots, self.save_path, self.download_path);
    }

    pub fn eql(self: DesiredPlacement, other: DesiredPlacement) bool {
        return std.mem.eql(u8, self.save_path, other.save_path) and std.mem.eql(u8, self.download_path, other.download_path);
    }
};

/// 5.3.2 ignores useDownloadPath alone for this decision.
pub fn automatic(explicit: ?bool, default: bool, save: []const u8, download: []const u8) bool {
    return explicit orelse (default and save.len == 0 and download.len == 0);
}

pub const Policy = struct {
    store: *const categories.CategoryStore,
    save: []const u8,
    temp: []const u8,
    temp_enabled: bool,
    /// Preview an edit before modifying the live store.
    edit: ?struct { name: []const u8, replacement: ?categories.Category } = null,

    fn get(self: Policy, name: []const u8) ?categories.Category {
        if (self.edit) |edit| if (std.mem.eql(u8, name, edit.name)) return edit.replacement;
        return self.store.get(name);
    }

    pub fn resolve(self: Policy, arena: std.mem.Allocator, name: []const u8) !DesiredPlacement {
        if (name.len > 0 and (!categories.isValidName(name) or name.len >= std.Io.Dir.max_path_bytes)) return error.InvalidCategoryName;
        var save: ?[]const u8 = null;
        var download: categories.DownloadPath = .inherit;
        var ancestor = name;
        var depth: usize = 0;
        // Walk up once. Missing intermediate categories inherit implicitly.
        while (ancestor.len > 0) {
            if (self.get(ancestor)) |cat| {
                if (save == null and cat.save_path.len > 0) {
                    const base = try resolvePath(arena, self.save, cat.save_path);
                    save = if (ancestor.len == name.len) base else try resolvePath(arena, base, name[ancestor.len + 1 ..]);
                }
                if (download == .inherit) download = cat.download_path;
            }
            if (download == .inherit) depth += 1;
            ancestor = ancestor[0 .. std.mem.lastIndexOfScalar(u8, ancestor, '/') orelse 0];
        }
        const final = save orelse try resolvePath(arena, self.save, name);
        const staging = switch (download) {
            .disabled => "",
            .inherit => if (self.temp_enabled) try resolvePath(arena, self.temp, name) else "",
            .enabled => |path| blk: {
                const temp = if (self.temp.len > 0) self.temp else try resolvePath(arena, self.save, "temp");
                if (path.len == 0) break :blk try resolvePath(arena, temp, name);
                if (std.fs.path.isAbsolute(path) or depth == 0) break :blk try resolvePath(arena, temp, path);
                // qBittorrent reapplies an inherited relative override at
                // each subcategory. Bound the expansion before allocating.
                if ((path.len +| 1) *| (depth + 1) > std.Io.Dir.max_path_bytes) return error.InvalidCategoryPath;
                const parts = try arena.alloc([]const u8, depth + 1);
                @memset(parts, path);
                break :blk try resolvePath(arena, temp, try std.mem.join(arena, "/", parts));
            },
        };
        return .{ .save_path = final, .download_path = staging };
    }
};

fn resolvePath(arena: std.mem.Allocator, base: []const u8, path: []const u8) ![]const u8 {
    var parts = std.mem.tokenizeScalar(u8, path, '/');
    while (parts.next()) |part| if (std.mem.eql(u8, part, "..")) return error.InvalidCategoryPath;
    const result = try std.fs.path.resolve(arena, &.{ base, path });
    if (!preferences.validPath(result)) return error.InvalidCategoryPath;
    return result;
}

test "AutoTMM resolves category inheritance, staging modes and containment" {
    var memory = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    var store = categories.CategoryStore.init(arena);
    const p: Policy = .{ .store = &store, .save = "/data", .temp = "/tmp", .temp_enabled = true };
    try store.create("Movies", .{ .save_path = "films" });
    try store.create("Movies/UHD", .{});
    const a = try p.resolve(arena, "Movies/UHD");
    try std.testing.expectEqualStrings("/data/films/UHD", a.save_path);
    try std.testing.expectEqualStrings("/tmp/Movies/UHD", a.download_path);
    try std.testing.expectError(error.PathOutsideAllowedRoots, a.validate(.{ .entries = &.{.{ .path = "/data", .fd = 1 }} }));
    try store.edit("Movies", .{ .save_path = "/other//", .download_path = .disabled });
    const b = try p.resolve(arena, "Movies/UHD");
    try std.testing.expectEqualStrings("/other/UHD", b.save_path);
    try std.testing.expectEqualStrings("", b.download_path);
    try store.edit("Movies/UHD", .{ .download_path = .{ .enabled = "/stage" } });
    try std.testing.expectEqualStrings("/stage", (try p.resolve(arena, "Movies/UHD")).download_path);
    try std.testing.expectError(error.InvalidCategoryName, p.resolve(arena, "Movies/.."));
    try store.edit("Movies", .{ .save_path = "../bad" });
    try std.testing.expectError(error.InvalidCategoryPath, p.resolve(arena, "Movies"));
}

test "AutoTMM explicit add overrides paths and defaults" {
    try std.testing.expect(automatic(true, false, "/manual", "/tmp"));
    try std.testing.expect(!automatic(false, true, "", ""));
    try std.testing.expect(automatic(null, true, "", ""));
    try std.testing.expect(!automatic(null, true, "", "/tmp"));
    try std.testing.expect(!automatic(null, true, "/manual", ""));
}
