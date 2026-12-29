//! Torrent paths are names relative to pinned directories. A string match
//! selects a descriptor; only the backend may resolve the remaining path.
const std = @import("std");
const posix = @import("posix_compat");
const ifc = @import("../io/io_interface.zig");
const Allocator = std.mem.Allocator;
const fd_t = posix.fd_t;
const directory: posix.O = .{ .DIRECTORY = true, .CLOEXEC = true, .NOFOLLOW = true };
const outside = error.PathOutsideAllowedRoots;

pub const Root = struct { path: []const u8, fd: fd_t };
pub const RootMatch = struct { root_fd: fd_t, relative_path: []const u8 };

fn clean(path: []const u8) bool {
    if (path.len == 0 or path[0] != '/' or path.len >= std.Io.Dir.max_path_bytes or
        std.mem.indexOfScalar(u8, path, 0) != null) return false;
    if (path.len == 1) return true;
    var parts = std.mem.splitScalar(u8, path[1..], '/');
    while (parts.next()) |part| {
        if (part.len == 0 or part.len > std.Io.Dir.max_name_bytes or
            std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..")) return false;
    }
    return true;
}

fn relative(root: []const u8, path: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, path, root)) return null;
    if (path.len == root.len) return path[path.len..];
    if (root.len == 1) return path[1..];
    if (path[root.len] != '/') return null;
    return path[root.len + 1 ..];
}

pub fn validateConfig(paths: []const []const u8, save: []const u8, temp: []const u8) !void {
    if (paths.len == 0) return;
    for (paths) |path| if (!clean(path)) return error.InvalidAllowedRoot;
    for ([_][]const u8{ save, temp }, 0..) |path, i| {
        if (i == 1 and path.len == 0) continue;
        if (!clean(path)) return outside;
        for (paths) |root| {
            if (relative(root, path) != null) break;
        } else return outside;
    }
}

pub const Roots = struct {
    entries: []const Root = &.{},

    /// Borrow names from the loaded config. Open through the selected backend
    /// before accepting requests: this also probes its actual confined open.
    pub fn init(allocator: Allocator, io: anytype, paths: []const []const u8) !Roots {
        if (paths.len == 0) return .{};
        const entries = try allocator.alloc(Root, paths.len);
        errdefer allocator.free(entries);
        const base = try open(io, .{ .dir_fd = posix.AT.FDCWD, .path = "/", .flags = directory });
        defer close(io, base);
        var count: usize = 0;
        errdefer for (entries[0..count]) |entry| close(io, entry.fd);
        for (paths, entries) |path, *entry| {
            if (!clean(path)) return error.InvalidAllowedRoot;
            const name = try std.posix.toPosixPath(if (path.len == 1) "." else path[1..]);
            const fd = try open(io, .{ .dir_fd = base, .path = std.mem.sliceTo(&name, 0), .flags = directory, .confined = true });
            entry.* = .{ .path = path, .fd = fd };
            count += 1;
        }
        return .{ .entries = entries };
    }

    pub fn deinit(self: Roots, allocator: Allocator, io: anytype) void {
        for (self.entries) |entry| close(io, entry.fd);
        allocator.free(self.entries);
    }

    pub fn match(self: Roots, path: []const u8) error{PathOutsideAllowedRoots}!RootMatch {
        if (!clean(path)) return outside;
        var best: ?RootMatch = null;
        for (self.entries) |root| {
            const rel = relative(root.path, path) orelse continue;
            if (best == null or rel.len < best.?.relative_path.len)
                best = .{ .root_fd = root.fd, .relative_path = rel };
        }
        return best orelse outside;
    }

    pub fn validate(self: Roots, path: []const u8) error{PathOutsideAllowedRoots}!void {
        if (self.entries.len > 0) _ = try self.match(path);
    }

    /// Check defaults at startup and on edits. Missing subdirectories can
    /// be made later. Confined open rejects even dangling links.
    pub fn checkDirectory(self: Roots, io: anytype, path: []const u8) !void {
        if (self.entries.len == 0) return;
        const name = try std.posix.toPosixPath(path);
        const fd = open(io, try self.openOp(.{ .dir_fd = posix.AT.FDCWD, .path = std.mem.sliceTo(&name, 0), .flags = directory })) catch |err| switch (err) {
            error.FileNotFound => return,
            else => return err,
        };
        close(io, fd);
    }

    pub fn openOp(self: Roots, op: ifc.OpenAtOp) !ifc.OpenAtOp {
        if (self.entries.len == 0) return op;
        const m = try self.match(op.path);
        var result = op;
        result.dir_fd = m.root_fd;
        result.path = if (m.relative_path.len == 0) "." else op.path[op.path.len - m.relative_path.len ..];
        result.confined = true;
        return result;
    }
};

/// One pending metadata operation per job (or alias-scan slot). Each tick
/// consumes a completion and submits at most one operation. Keep both rename
/// parents open through the leaf completion and close them even on failure.
pub const PathOp = struct {
    pub const Op = union(enum) {
        mkdirat: ifc.MkdirAtOp,
        statx: ifc.StatxOp,
        renameat: ifc.RenameAtOp,
        unlinkat: ifc.UnlinkAtOp,
    };
    roots: Roots = .{},
    phase: enum { idle, parent, leaf, closing } = .idle,
    op: Op = undefined,
    parents: [2]fd_t = undefined,
    count: usize = 0,
    name: [std.Io.Dir.max_path_bytes]u8 = undefined,
    c: *ifc.Completion = undefined,
    ud: ?*anyopaque = null,
    cb: ifc.Callback = undefined,
    pending: bool = false,
    result: ifc.Result = undefined,

    pub fn openat(self: *PathOp, io: anytype, op: ifc.OpenAtOp, c: *ifc.Completion, ud: ?*anyopaque, cb: ifc.Callback) !void {
        try io.openat(try self.roots.openOp(op), c, ud, cb);
    }

    pub fn submit(self: *PathOp, io: anytype, op: Op, c: *ifc.Completion, ud: ?*anyopaque, cb: ifc.Callback) !void {
        std.debug.assert(self.phase == .idle);
        self.op = op;
        self.c = c;
        self.ud = ud;
        self.cb = cb;
        if (self.roots.entries.len == 0) return self.leaf(io, ud, cb);
        self.phase = .parent;
        self.tick(io);
    }

    fn leaf(self: *PathOp, io: anytype, ud: ?*anyopaque, cb: ifc.Callback) !void {
        switch (self.op) {
            inline else => |op, tag| {
                const IO = @TypeOf(io.*);
                if (!@hasDecl(IO, @tagName(tag))) return error.OperationNotSupported;
                try @field(IO, @tagName(tag))(io, op, self.c, ud, cb);
            },
        }
    }

    fn resolve(self: *PathOp, io: anytype, path: *[:0]const u8) !void {
        const m = try self.roots.match(path.*);
        if (m.relative_path.len == 0 and self.op != .statx and self.op != .mkdirat) return outside;
        const parent = std.fs.path.dirname(m.relative_path) orelse ".";
        @memcpy(self.name[0..parent.len], parent);
        self.name[parent.len] = 0;
        const basename = std.fs.path.basename(m.relative_path);
        path.* = if (basename.len == 0) "." else path.*[path.len - basename.len ..];
        try io.openat(.{ .dir_fd = m.root_fd, .path = self.name[0..parent.len :0], .flags = directory, .confined = true }, self.c, self, complete);
    }

    fn fail(self: *PathOp, err: anyerror) void {
        self.result = switch (self.op) {
            inline else => |_, tag| @unionInit(ifc.Result, @tagName(tag), err),
        };
        self.phase = .closing;
    }

    fn finish(self: *PathOp) void {
        std.debug.assert(self.count == 0 and !self.pending);
        self.phase = .idle;
        _ = self.cb(self.ud, self.c, self.result);
    }

    fn complete(ud: ?*anyopaque, _: *ifc.Completion, result: ifc.Result) ifc.CallbackAction {
        const self: *PathOp = @ptrCast(@alignCast(ud.?));
        self.pending = false;
        switch (self.phase) {
            .parent => {
                const fd = result.openat catch |err| {
                    self.fail(err);
                    if (self.count == 0) self.finish();
                    return .disarm;
                };
                self.parents[self.count] = fd;
                self.count += 1;
                switch (self.op) {
                    .renameat => |*op| if (self.count == 1) {
                        op.old_dir_fd = fd;
                        return .disarm;
                    } else {
                        op.new_dir_fd = fd;
                    },
                    inline else => |*op| op.dir_fd = fd,
                }
                self.phase = .leaf;
            },
            .leaf => {
                self.result = result;
                self.phase = .closing;
            },
            .closing => {
                result.close catch {};
                self.count -= 1;
                if (self.count == 0) self.finish();
            },
            .idle => unreachable,
        }
        return .disarm;
    }

    pub fn tick(self: *PathOp, io: anytype) void {
        if (self.pending or self.phase == .idle) return;
        self.c.* = .{};
        switch (self.phase) {
            .parent => {
                if (self.op == .statx) self.op.statx.flags |= std.os.linux.AT.SYMLINK_NOFOLLOW;
                const submission = switch (self.op) {
                    .renameat => |*op| if (self.count == 0)
                        self.resolve(io, &op.old_path)
                    else
                        self.resolve(io, &op.new_path),
                    inline else => |*op| self.resolve(io, &op.path),
                };
                submission catch |err| {
                    self.fail(err);
                    return self.tick(io);
                };
            },
            .leaf => self.leaf(io, self, complete) catch |err| {
                self.fail(err);
                return self.tick(io);
            },
            .closing => {
                if (self.count == 0) return self.finish();
                // A full queue has borrowed nothing; retry on the next pass.
                io.close(.{ .fd = self.parents[self.count - 1] }, self.c, self, complete) catch return;
            },
            .idle => unreachable,
        }
        self.pending = true;
    }
};

/// Startup and torrent-start workers have their own backend. Drain each
/// operation before releasing the borrowed stack buffers.
const Wait = struct {
    c: ifc.Completion = .{},
    result: ?ifc.Result = null,

    fn done(ud: ?*anyopaque, _: *ifc.Completion, result: ifc.Result) ifc.CallbackAction {
        const self: *Wait = @ptrCast(@alignCast(ud.?));
        self.result = result;
        return .disarm;
    }

    fn drain(self: *Wait, io: anytype) ifc.Result {
        while (self.result == null) drainOne(io);
        return self.result.?;
    }
};

fn drainOne(io: anytype) void {
    io.tick(1) catch |err| {
        if (@as(anyerror, err) != error.SignalInterrupt) @panic("cannot drain storage path operation");
    };
}

pub fn open(io: anytype, op: ifc.OpenAtOp) !fd_t {
    var w: Wait = .{};
    try io.openat(op, &w.c, &w, Wait.done);
    return w.drain(io).openat;
}

pub fn close(io: anytype, fd: fd_t) void {
    var w: Wait = .{};
    io.close(.{ .fd = fd }, &w.c, &w, Wait.done) catch @panic("cannot submit directory close");
    w.drain(io).close catch {};
}

pub fn run(roots: Roots, io: anytype, op: PathOp.Op) !void {
    var w: Wait = .{};
    var path: PathOp = .{ .roots = roots };
    try path.submit(io, op, &w.c, &w, Wait.done);
    while (w.result == null) {
        if (path.pending or path.phase == .idle) drainOne(io);
        path.tick(io);
    }
    switch (op) {
        inline else => |_, tag| return @field(w.result.?, @tagName(tag)),
    }
}

pub fn stat(roots: Roots, io: anytype, path: []const u8) !std.os.linux.Statx {
    try roots.validate(path);
    const name = try std.posix.toPosixPath(path);
    var info: std.os.linux.Statx = undefined;
    try run(roots, io, .{ .statx = .{ .dir_fd = posix.AT.FDCWD, .path = std.mem.sliceTo(&name, 0), .buf = &info } });
    return info;
}

pub fn createFile(roots: Roots, io: anytype, path: []const u8, created: *bool) !fd_t {
    const m = try roots.match(path);
    if (m.relative_path.len == 0) return error.IsDir;
    var name = try std.posix.toPosixPath(path);
    // Only create missing ancestors below the selected root. Every subsequent
    // lookup reopens its parent securely, including after EEXIST.
    const start = path.len - m.relative_path.len;
    for (path[start..], start..) |byte, index| {
        if (byte != '/') continue;
        name[index] = 0;
        defer name[index] = '/';
        run(roots, io, .{ .mkdirat = .{ .dir_fd = posix.AT.FDCWD, .path = name[0..index :0], .mode = 0o755 } }) catch |err| {
            if (err != error.PathAlreadyExists) return err;
        };
    }
    var op = try roots.openOp(.{
        .dir_fd = posix.AT.FDCWD,
        .path = name[0..path.len :0],
        .flags = .{ .ACCMODE = .RDWR, .CREAT = true, .EXCL = true, .NONBLOCK = true },
        .mode = 0o666,
    });
    const fd = open(io, op) catch |err| {
        if (err != error.PathAlreadyExists) return err;
        op.flags.CREAT = false;
        op.flags.EXCL = false;
        return open(io, op);
    };
    created.* = true;
    return fd;
}

pub fn unlink(roots: Roots, io: anytype, path: []const u8) !void {
    try roots.validate(path);
    const name = try std.posix.toPosixPath(path);
    try run(roots, io, .{ .unlinkat = .{ .dir_fd = posix.AT.FDCWD, .path = std.mem.sliceTo(&name, 0) } });
}

pub fn isEmpty(roots: Roots, io: anytype, path: []const u8) !bool {
    try roots.validate(path);
    const name = try std.posix.toPosixPath(path);
    const fd = try open(io, try roots.openOp(.{ .dir_fd = posix.AT.FDCWD, .path = std.mem.sliceTo(&name, 0), .flags = directory }));
    defer close(io, fd);
    const Dirent = std.os.linux.dirent64;
    var buf: [4096]u8 align(@alignOf(Dirent)) = undefined;
    while (true) {
        var w: Wait = .{};
        try io.getdents(.{ .fd = fd, .buf = &buf }, &w.c, &w, Wait.done);
        const bytes = try w.drain(io).getdents;
        if (bytes == 0) return true;
        var offset: usize = 0;
        while (offset < bytes) {
            const entry: *align(1) Dirent = @ptrCast(&buf[offset]);
            if (entry.reclen == 0 or offset + entry.reclen > bytes) return error.InvalidDirent;
            const part = ifc.direntName(entry);
            if (!std.mem.eql(u8, part, ".") and !std.mem.eql(u8, part, "..")) return false;
            offset += entry.reclen;
        }
    }
}

test "allowed roots require whole components and choose the most specific descriptor" {
    const roots: Roots = .{ .entries = &.{
        .{ .path = "/mnt/movies", .fd = 3 },
        .{ .path = "/mnt/movies/hd", .fd = 4 },
        .{ .path = "/mnt/ssd", .fd = 5 },
    } };
    const t = std.testing;
    const m = try roots.match("/mnt/movies/hd/test.mkv");
    try t.expectEqual(4, m.root_fd);
    try t.expectEqualStrings("test.mkv", m.relative_path);
    try t.expectEqualStrings("", (try roots.match("/mnt/ssd")).relative_path);
    for ([_][]const u8{ "/mnt/movies_evil", "/mnt/movies/../ssd", "/mnt/movies/../../outside", "/mnt/movies//a", "/mnt/movies/./a", "foo", "", "/mnt/movies/\x00" }) |bad|
        try t.expectError(outside, roots.validate(bad));
    for ([_][]const u8{ "", "relative", "/a/../b", "/a\x00", "/a//b" }) |bad|
        try t.expectError(error.InvalidAllowedRoot, validateConfig(&.{bad}, "/a", ""));
    try (Roots{}).validate("/any/absolute/path");
}
