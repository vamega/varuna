//! Places with files that may be better in memory than on the disk.
//!
//! When the kernel cannot write a page, it reports the error once and then takes
//! the page for written. Whoever reads the file gets the right bytes until the
//! kernel needs the memory. So a check of such files has to go past the page
//! cache. A torrent knows this about its own files (`bypass_page_cache`), but
//! that is lost when it is removed, and another torrent may have the same files.
//!
//! An entry is made when a torrent stops with an error of a write or a sync, and
//! when a torrent is removed that has data which no sync has covered. It ends
//! - when the same torrent starts there: it syncs its files and drops the pages,
//! - when the files are deleted by us, or
//! - at a reboot, because the pages do not survive that.
//! So there is at most one for each torrent and place since the last reboot.
//!
//! What this does not see: files that somebody else moves, a second path to the
//! same files through a symbolic link, and entries that the resume DB could not
//! save before the daemon ended.

const std = @import("std");
const fs = @import("fs_compat");
const posix = @import("posix_compat");
const torrent_store = @import("../storage/torrent_store.zig");
const TorrentStoreWriter = @import("../storage/torrent_store_writer.zig").TorrentStoreWriter;
const log = @import("../logging.zig").scoped(.suspect_files);

pub const SuspectFiles = struct {
    allocator: std.mem.Allocator,
    entries: std.ArrayList(Entry) = .empty,
    store_writer: ?*TorrentStoreWriter = null,
    boot_id: posix.BootId = .{},
    /// Without memory for an entry, every place counts as one.
    is_incomplete: bool = false,

    /// Every file of the torrent is at or below `path`.
    const Entry = torrent_store.Suspect;

    pub fn deinit(self: *SuspectFiles) void {
        for (self.entries.items) |entry| self.allocator.free(entry.path);
        self.entries.deinit(self.allocator);
    }

    /// Takes over those of the last run, and has the older ones deleted.
    pub fn restore(self: *SuspectFiles, saved: []const Entry, writer: *TorrentStoreWriter) !void {
        for (saved) |entry| {
            if (!std.mem.eql(u8, entry.boot_id, self.boot_id.text())) continue;
            const path = try self.allocator.dupe(u8, entry.path);
            errdefer self.allocator.free(path);
            try self.entries.append(self.allocator, .{ .info_hash = entry.info_hash, .path = path, .boot_id = self.boot_id.text() });
        }
        self.store_writer = writer;
        if (self.entries.items.len < saved.len) self.save(.{ .suspects_of_other_boots_removed = self.boot_id.text() });
    }

    pub fn note(self: *SuspectFiles, info_hash: [20]u8, root: []const u8, relative_path: []const u8) void {
        self.add(info_hash, root, relative_path) catch |err| {
            log.warn("all files are suspect from now on", .{ .reason = err });
            self.is_incomplete = true;
        };
    }

    fn add(self: *SuspectFiles, info_hash: [20]u8, root: []const u8, relative_path: []const u8) !void {
        const path = try topOf(self.allocator, root, relative_path);
        errdefer self.allocator.free(path);
        if (self.find(info_hash, path) != null) return self.allocator.free(path);
        const entry: Entry = .{ .info_hash = info_hash, .path = path, .boot_id = self.boot_id.text() };
        try self.entries.append(self.allocator, entry);
        self.save(.{ .suspect_added = entry });
    }

    /// The files of this torrent, and no others, are as they are on the disk.
    pub fn forget(self: *SuspectFiles, info_hash: [20]u8, root: []const u8, relative_path: []const u8) void {
        if (self.entries.items.len == 0) return;
        const path = topOf(self.allocator, root, relative_path) catch return;
        defer self.allocator.free(path);
        const entry = self.entries.swapRemove(self.find(info_hash, path) orelse return);
        defer self.allocator.free(entry.path);
        self.save(.{ .suspect_removed = entry });
    }

    /// Whether some files of a torrent may be suspect.
    pub fn has(self: *const SuspectFiles, root: []const u8, relative_path: []const u8) bool {
        if (self.is_incomplete) return true;
        if (self.entries.items.len == 0) return false;
        const path = topOf(self.allocator, root, relative_path) catch return true;
        defer self.allocator.free(path);
        for (self.entries.items) |entry| if (isInside(path, entry.path) or isInside(entry.path, path)) return true;
        return false;
    }

    /// The files of a torrent moved, and the pages with them.
    pub fn move(self: *SuspectFiles, info_hash: [20]u8, old_root: []const u8, new_root: []const u8, relative_path: []const u8) void {
        if (!self.has(old_root, relative_path)) return;
        self.note(info_hash, new_root, relative_path);
        self.forget(info_hash, old_root, relative_path);
    }

    fn find(self: *const SuspectFiles, info_hash: [20]u8, path: []const u8) ?usize {
        for (self.entries.items, 0..) |entry, i| {
            if (std.mem.eql(u8, &entry.info_hash, &info_hash) and std.mem.eql(u8, entry.path, path)) return i;
        }
        return null;
    }

    fn save(self: *SuspectFiles, change: torrent_store.Change) void {
        const writer = self.store_writer orelse return;
        _ = writer.submit(change) catch |err| log.err("change was not saved", .{ .change = change, .reason = err });
    }
};

/// All files of a torrent are at or below this path.
pub fn topOf(allocator: std.mem.Allocator, root: []const u8, relative_path: []const u8) ![]u8 {
    const end = std.mem.findScalar(u8, relative_path, '/') orelse relative_path.len;
    return fs.path.resolve(allocator, &.{ root, relative_path[0..end] });
}

pub fn isInside(path: []const u8, folder: []const u8) bool {
    return std.mem.startsWith(u8, path, folder) and (path.len == folder.len or path[folder.len] == '/');
}

test "a place is suspect for every torrent with files there, until its own torrent looked" {
    var suspects: SuspectFiles = .{ .allocator = std.testing.allocator };
    defer suspects.deinit();
    const a: [20]u8 = @splat(1);
    const b: [20]u8 = @splat(2);
    try std.testing.expect(!suspects.has("/data", "show/1"));
    suspects.note(a, "/data", "show/1");
    suspects.note(a, "/data/", "show/2");
    try std.testing.expectEqual(1, suspects.entries.items.len);
    try std.testing.expect(suspects.has("/data", "show/9"));
    try std.testing.expect(suspects.has("/data/show", "1"));
    try std.testing.expect(suspects.has("/", "data/show/1"));
    try std.testing.expect(!suspects.has("/data", "show2"));
    try std.testing.expect(!suspects.has("/other", "show/1"));

    // Another torrent has looked at its own files only.
    suspects.forget(b, "/data", "show/1");
    try std.testing.expect(suspects.has("/data", "show/1"));
    // One that moves takes what is suspect with it.
    suspects.move(b, "/data", "/new", "show/1");
    try std.testing.expect(suspects.has("/new", "show/1") and suspects.has("/data", "show/1"));
    suspects.move(a, "/data", "/old", "show/1");
    try std.testing.expect(!suspects.has("/data", "show/1"));
    suspects.forget(a, "/old", "show/1");
    suspects.forget(b, "/new", "show/1");
    try std.testing.expectEqual(0, suspects.entries.items.len);
}

test "without memory every place is suspect" {
    var failing: std.testing.FailingAllocator = .init(std.testing.allocator, .{ .fail_index = 0 });
    var suspects: SuspectFiles = .{ .allocator = failing.allocator() };
    defer suspects.deinit();
    suspects.note(@splat(1), "/data", "a");
    try std.testing.expect(suspects.has("/other", "b"));
}
