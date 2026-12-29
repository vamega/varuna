//! Ownership by directory entry. Distinct hard-link names have independent
//! claims, even if reads from both names go to the same inode.
const std = @import("std");
const fs = @import("fs_compat");
const File = @import("../storage/manifest.zig").Manifest.File;
const ifc = @import("../io/io_interface.zig");
const linux = std.os.linux;
const confinement = @import("../storage/path_confinement.zig");

/// Who claims a file. A torrent is named by the address of its session, which
/// is never one of the small values of the others.
pub const Owner = enum(usize) {
    /// Torrents of the last run that this run could not load, so that nobody
    /// knows their files.
    unusable_torrents = 1,
    /// A deletion of the last run. Its torrent has no session any more.
    restored_deletion = 2,
    _,

    pub fn of(session: *const anyopaque) Owner {
        const owner: Owner = @fromBackingInt(@intFromPtr(session));
        std.debug.assert(owner != .unusable_torrents and owner != .restored_deletion);
        return owner;
    }
};

/// Resolve parent directories through the same I/O backend that unlinks
/// data. Keep the basename so separate hard links remain independent.
pub const AliasScan = struct {
    const Identity = struct { device_major: u32, device_minor: u32, inode: u64 };
    const Request = struct {
        scan: *AliasScan = undefined,
        index: usize = 0,
        active: bool = false,
        completion: ifc.Completion = .{},
        path_op: confinement.PathOp = .{},
        stat: linux.Statx = undefined,

        fn complete(context: ?*anyopaque, _: *ifc.Completion, result: ifc.Result) ifc.CallbackAction {
            const req: *Request = @ptrCast(@alignCast(context.?));
            req.active = false;
            req.scan.pending -= 1;
            const path = req.scan.directories.keys()[req.index];
            result.statx catch |err| {
                switch (err) {
                    error.FileNotFound, error.NotDir => {},
                    else => req.scan.failure = err,
                }
                return .disarm;
            };
            const stat = &req.stat;
            if (stat.mode & linux.S.IFMT != linux.S.IFDIR) return .disarm;
            if (!stat.mask.INO) {
                req.scan.failure = error.DirectoryIdentityUnavailable;
                return .disarm;
            }
            const id: Identity = .{ .device_major = stat.dev_major, .device_minor = stat.dev_minor, .inode = stat.ino };
            const canonical = req.scan.identities.getOrPutAssumeCapacity(id);
            if (!canonical.found_existing) canonical.value_ptr.* = path;
            req.scan.directories.values()[req.index] = canonical.value_ptr.*;
            return .disarm;
        }
    };

    arena: std.heap.ArenaAllocator,
    directories: std.StringArrayHashMapUnmanaged([]const u8) = .empty,
    identities: std.AutoHashMapUnmanaged(Identity, []const u8) = .empty,
    requests: [16]Request = @splat(.{}),
    next_index: usize = 0,
    pending: usize = 0,
    failure: ?anyerror = null,

    pub fn create(allocator: std.mem.Allocator) !*AliasScan {
        const self = try allocator.create(AliasScan);
        self.* = .{ .arena = .init(allocator) };
        return self;
    }

    pub fn destroy(self: *AliasScan, allocator: std.mem.Allocator) void {
        std.debug.assert(self.pending == 0);
        self.arena.deinit();
        allocator.destroy(self);
    }

    pub fn add(self: *AliasScan, file_path: []const u8) !void {
        std.debug.assert(self.next_index == 0);
        const dir = fs.path.dirname(file_path) orelse return error.DirectoryIdentityUnavailable;
        if (self.directories.contains(dir)) return;
        const allocator = self.arena.allocator();
        const path = try allocator.dupeSentinel(u8, dir, 0);
        try self.directories.put(allocator, path, path);
    }

    pub fn tick(self: *AliasScan, io: anytype) void {
        for (&self.requests) |*req| if (req.active) req.path_op.tick(io);
        if (self.next_index == 0) self.identities.ensureTotalCapacity(self.arena.allocator(), @intCast(self.directories.count())) catch |err| {
            self.failure = err;
            return;
        };
        for (&self.requests) |*req| {
            if (self.failure != null or self.next_index == self.directories.count()) return;
            if (req.active) continue;
            const path = self.directories.keys()[self.next_index];
            req.scan = self;
            req.index = self.next_index;
            req.active = true;
            self.pending += 1;
            req.path_op.submit(io, .{
                .statx = .{
                    .dir_fd = if (@import("builtin").os.tag == .linux) linux.AT.FDCWD else -100,
                    // Keys are stored by add as slices with a trailing NUL.
                    .path = @as([*:0]const u8, @ptrCast(path.ptr))[0..path.len :0],
                    .buf = &req.stat,
                },
            }, &req.completion, req, Request.complete) catch |err| {
                req.active = false;
                self.pending -= 1;
                if (err != error.SubmissionQueueFull) self.failure = err;
                return;
            };
            self.next_index += 1;
        }
    }

    pub fn done(self: *const AliasScan) bool {
        return self.pending == 0 and (self.failure != null or self.next_index == self.directories.count());
    }

    pub fn covers(self: *const AliasScan, other: *const AliasScan) bool {
        for (other.directories.keys()) |path| {
            if (!self.directories.contains(path)) return false;
        }
        return true;
    }

    /// Stop submitting requests and drain callbacks before discarding a scan.
    pub fn cancelAndDrain(self: *AliasScan, io: anytype) void {
        self.failure = error.OperationCanceled;
        while (self.pending > 0) {
            self.tick(io);
            if (self.pending > 0) io.tick(1) catch @panic("cannot drain directory ownership scan");
        }
    }

    pub fn canonicalPath(self: *const AliasScan, allocator: std.mem.Allocator, path: []const u8) ![]const u8 {
        std.debug.assert(self.done() and self.failure == null);
        const dir = fs.path.dirname(path) orelse return path;
        const canonical = self.directories.get(dir) orelse return path;
        if (std.mem.eql(u8, canonical, dir)) return path;
        return try fs.path.join(allocator, &.{ canonical, fs.path.basename(path) });
    }
};

/// Restrict directory I/O to alternate paths that can actually name an
/// entry being unlinked or moved. On directories, aliasing requires the
/// same basename. Different directory names are examined once per batch.
pub const Candidates = struct {
    allocator: std.mem.Allocator,
    files: std.ArrayList([]const u8) = .empty,
    /// Maps basename -> the unique parent directory across candidates with that
    /// basename, or `null` once two distinct candidate parents share the name.
    /// With two distinct parents, any claimed path with the same basename
    /// differs from at least one candidate parent and must enter the alias scan.
    parent_for_name: std.StringHashMapUnmanaged(?[]const u8) = .empty,

    pub fn add(self: *Candidates, root: []const u8, relative_path: []const u8) !void {
        const path = try fs.path.resolve(self.allocator, &.{ root, relative_path });
        if (!fs.path.isAbsolute(path)) return error.DirectoryIdentityUnavailable;
        const parent = fs.path.dirname(path) orelse return error.DirectoryIdentityUnavailable;
        try self.files.append(self.allocator, path);
        const entry = try self.parent_for_name.getOrPut(self.allocator, fs.path.basename(path));
        if (!entry.found_existing) {
            entry.value_ptr.* = parent;
        } else if (entry.value_ptr.*) |existing| {
            if (!std.mem.eql(u8, existing, parent)) entry.value_ptr.* = null;
        }
    }

    pub fn scan(self: *const Candidates, allocator: std.mem.Allocator, claims: *const Claims) !?*AliasScan {
        return self.scanWithin(allocator, claims, .{});
    }

    pub fn scanWithin(self: *const Candidates, allocator: std.mem.Allocator, claims: *const Claims, roots: confinement.Roots) !?*AliasScan {
        var scan_result: ?*AliasScan = null;
        errdefer if (scan_result) |result| result.destroy(allocator);
        var paths = claims.files.iterator();
        while (paths.next()) |item| {
            if (item.value_ptr.count == 0) continue;
            const path = item.key_ptr.*;
            const maybe_parent = self.parent_for_name.get(fs.path.basename(path)) orelse continue;
            const dir = fs.path.dirname(path) orelse continue;
            if (maybe_parent) |parent| {
                if (std.mem.eql(u8, parent, dir)) continue;
            }
            const result = scan_result orelse blk: {
                scan_result = try AliasScan.create(allocator);
                for (&scan_result.?.requests) |*req| req.path_op.roots = roots;
                break :blk scan_result.?;
            };
            try result.add(path);
        }
        if (scan_result) |result| for (self.files.items) |path| try result.add(path);
        return scan_result;
    }
};

pub const Claims = struct {
    const Claim = struct {
        count: usize = 0,
        owners_xor: usize = 0,
        last_added: ?Owner = null,
        last_removed: ?Owner = null,
    };
    const Unknown = struct { owner: Owner, root: []const u8 };

    arena: std.heap.ArenaAllocator,
    files: std.StringHashMapUnmanaged(Claim) = .empty,
    unknown: std.ArrayList(Unknown) = .empty,
    aliases: ?*const AliasScan = null,

    pub fn init(allocator: std.mem.Allocator) Claims {
        return .{ .arena = .init(allocator) };
    }

    pub fn deinit(self: *Claims) void {
        self.arena.deinit();
    }

    pub fn addFiles(self: *Claims, owner: Owner, root: []const u8, files: []const File) !void {
        const arena = self.arena.allocator();
        var buffer: [4 * fs.max_path_bytes]u8 = undefined;
        for (files) |file| {
            var scratch: std.heap.FixedBufferAllocator = .init(&buffer);
            const path = try self.fileKey(scratch.allocator(), root, file.relative_path);
            const item = try self.files.getOrPut(arena, path);
            if (!item.found_existing) {
                item.key_ptr.* = try arena.dupe(u8, path);
                item.value_ptr.* = .{};
            }
            if (item.value_ptr.last_added == owner) continue;
            item.value_ptr.last_added = owner;
            item.value_ptr.count += 1;
            item.value_ptr.owners_xor ^= @backingInt(owner);
        }
    }

    pub fn removeFiles(self: *Claims, owner: Owner, root: []const u8, files: []const File) void {
        var buffer: [4 * fs.max_path_bytes]u8 = undefined;
        for (files) |file| {
            var scratch: std.heap.FixedBufferAllocator = .init(&buffer);
            const path = self.fileKey(scratch.allocator(), root, file.relative_path) catch continue;
            const item = self.files.getPtr(path) orelse continue;
            if (item.last_removed == owner) continue;
            item.last_removed = owner;
            std.debug.assert(item.count > 0);
            item.count -= 1;
            item.owners_xor ^= @backingInt(owner);
        }
    }

    pub fn addUnknown(self: *Claims, owner: Owner, root: []const u8) !void {
        const arena = self.arena.allocator();
        const path = if (fs.path.isAbsolute(root)) try fs.path.resolve(arena, &.{root}) else "";
        try self.unknown.append(arena, .{ .owner = owner, .root = path });
    }

    pub fn removeUnknown(self: *Claims, owner: Owner) void {
        var i: usize = 0;
        while (i < self.unknown.items.len) {
            if (self.unknown.items[i].owner == owner) {
                _ = self.unknown.swapRemove(i);
            } else i += 1;
        }
    }

    pub fn mayBelongToAnother(self: *const Claims, owner: Owner, root: []const u8, relative_path: []const u8) !bool {
        var buffer: [4 * fs.max_path_bytes]u8 = undefined;
        var scratch: std.heap.FixedBufferAllocator = .init(&buffer);
        const path = try fs.path.resolve(scratch.allocator(), &.{ root, relative_path });
        const key = if (self.aliases) |aliases| try aliases.canonicalPath(scratch.allocator(), path) else path;
        if (self.files.get(key)) |item| {
            if (item.count > 1 or (item.count == 1 and item.owners_xor != @backingInt(owner))) return true;
        }
        for (self.unknown.items) |item| {
            if (item.owner == owner) continue;
            if (item.root.len == 0 or item.root.len == 1) return true;
            if (std.mem.startsWith(u8, path, item.root) and
                (path.len == item.root.len or path[item.root.len] == '/')) return true;
        }
        return false;
    }

    fn fileKey(self: *const Claims, allocator: std.mem.Allocator, root: []const u8, relative_path: []const u8) ![]const u8 {
        const path = try fs.path.resolve(allocator, &.{ root, relative_path });
        return if (self.aliases) |aliases| aliases.canonicalPath(allocator, path) else path;
    }
};

test "file claims include normalized aliases and are withdrawn per owner" {
    const files = [_]File{.{ .length = 0, .relative_path = "t/shared", .full_path = "", .offset = 0 }};
    var claims = Claims.init(std.testing.allocator);
    defer claims.deinit();
    const one: Owner = .of(&files);
    const two: Owner = .of(&claims);
    try claims.addFiles(one, "/data", &files);
    try claims.addFiles(two, "/data/./", &files);
    try std.testing.expect(try claims.mayBelongToAnother(one, "/data", "t/shared"));
    try std.testing.expect(!(try claims.mayBelongToAnother(one, "/data", "t/other")));
    claims.removeFiles(two, "/data/./", &files);
    try std.testing.expect(!(try claims.mayBelongToAnother(one, "/data", "t/shared")));
    try claims.addUnknown(two, "/data/t");
    try std.testing.expect(try claims.mayBelongToAnother(one, "/data", "t/other"));
    try std.testing.expect(!(try claims.mayBelongToAnother(one, "/data", "t-other/other")));
}

test "a deletion of the last run does not own what an unusable torrent may have" {
    var claims = Claims.init(std.testing.allocator);
    defer claims.deinit();
    try claims.addUnknown(.unusable_torrents, "");
    try std.testing.expect(try claims.mayBelongToAnother(.restored_deletion, "/data", "t/file"));
}

test "candidates sharing a basename across directories still trigger alias scan" {
    const files = [_]File{.{ .length = 0, .relative_path = "shared.bin", .full_path = "", .offset = 0 }};
    var claims = Claims.init(std.testing.allocator);
    defer claims.deinit();
    const survivor: Owner = .of(&files);
    // Surviving torrent owns /dir2/shared.bin.
    try claims.addFiles(survivor, "/dir2", &files);

    // Batch deletes both /dir1/shared.bin (which may symlink to /dir2) and
    // /dir2/shared.bin. Adding /dir2 last must not hide /dir1 from AliasScan.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var candidates: Candidates = .{ .allocator = arena.allocator() };
    try candidates.add("/dir1", "shared.bin");
    try candidates.add("/dir2", "shared.bin");

    const maybe_scan = try candidates.scan(std.testing.allocator, &claims);
    try std.testing.expect(maybe_scan != null);
    defer maybe_scan.?.destroy(std.testing.allocator);
    try std.testing.expect(maybe_scan.?.directories.contains("/dir1"));
    try std.testing.expect(maybe_scan.?.directories.contains("/dir2"));
}
