//! The disk of one simulated machine. Paths are absolute. What was written
//! but not synced may be lost, page by page, when the machine crashes.

const std = @import("std");
const varuna = @import("varuna");
const posix = @import("posix_compat");
const linux = std.os.linux;
const ifc = varuna.io.io_interface;
const World = @import("world.zig");
const gpa = World.gpa;

pub const Disk = struct {
    host: *World.Host,
    files: std.StringArrayHashMapUnmanaged(*Inode) = .empty,
    dirs: std.StringArrayHashMapUnmanaged(void) = .empty,
    next_ino: u64 = 1,

    pub const Inode = struct {
        ino: u64,
        data: std.ArrayList(u8) = .empty,
        durable: std.ArrayList(u8) = .empty,
    };
    pub const OpenFile = struct {
        inode: *Inode,
        pub fn close(self: *OpenFile) void {
            gpa.destroy(self);
        }
    };
    pub const OpenDir = struct {
        path: []u8,
        /// Names left to report.
        entries: ?std.ArrayList(Entry) = null,
        const Entry = struct { name: []u8, kind: u8 };
        pub fn close(self: *OpenDir) void {
            if (self.entries) |*list| {
                for (list.items) |e| gpa.free(e.name);
                list.deinit(gpa);
            }
            gpa.free(self.path);
            gpa.destroy(self);
        }
    };

    pub fn init(host: *World.Host) *Disk {
        const self = gpa.create(Disk) catch @panic("OOM");
        self.* = .{ .host = host };
        self.dirs.put(gpa, "/", {}) catch @panic("OOM");
        return self;
    }

    fn dupe(bytes: []const u8) []u8 {
        return gpa.dupe(u8, bytes) catch @panic("OOM");
    }

    /// Absolute path without `.`, `..` and double slashes. Caller frees.
    fn resolve(self: *Disk, dir_fd: posix.fd_t, path: []const u8) ![]u8 {
        if (path.len > 0 and path[0] == '/') return std.fs.path.resolvePosix(gpa, &.{path}) catch @panic("OOM");
        if (dir_fd == posix.AT.FDCWD) return std.fs.path.resolvePosix(gpa, &.{ "/cwd", path }) catch @panic("OOM");
        const f = World.world.find(dir_fd) orelse return error.BadFileDescriptor;
        _ = self;
        if (f.object != .dir) return error.NotDir;
        return std.fs.path.resolvePosix(gpa, &.{ f.object.dir.path, path }) catch @panic("OOM");
    }

    fn file(fd: posix.fd_t) !*Inode {
        const f = World.world.find(fd) orelse return error.BadFileDescriptor;
        return if (f.object == .file) f.object.file.inode else error.IsDir;
    }

    pub fn makePath(self: *Disk, path: []const u8) !void {
        const full = try self.resolve(posix.AT.FDCWD, path);
        defer gpa.free(full);
        var end: usize = 1;
        while (end <= full.len) : (end += 1) {
            if (end < full.len and full[end] != '/') continue;
            const part = full[0..end];
            if (self.files.contains(part)) return error.NotDir;
            if (!self.dirs.contains(part)) self.dirs.put(gpa, dupe(part), {}) catch @panic("OOM");
        }
    }

    fn create(self: *Disk, full: []const u8) !*Inode {
        const parent = std.fs.path.dirnamePosix(full) orelse return error.IsDir;
        if (!self.dirs.contains(parent)) return if (self.files.contains(parent)) error.NotDir else error.FileNotFound;
        const inode = gpa.create(Inode) catch @panic("OOM");
        inode.* = .{ .ino = self.next_ino };
        self.next_ino += 1;
        self.files.put(gpa, dupe(full), inode) catch @panic("OOM");
        return inode;
    }

    fn openInode(self: *Disk, inode: *Inode) posix.fd_t {
        const of = gpa.create(OpenFile) catch @panic("OOM");
        of.* = .{ .inode = inode };
        return self.host.openFd(.{ .file = of });
    }

    pub fn openFile(self: *Disk, path: []const u8, truncating: bool, exclusive: bool) !posix.fd_t {
        const full = try self.resolve(posix.AT.FDCWD, path);
        defer gpa.free(full);
        if (self.dirs.contains(full)) return error.IsDir;
        if (exclusive and self.files.contains(full)) return error.PathAlreadyExists;
        const inode = self.files.get(full) orelse try self.create(full);
        if (truncating) inode.data.clearRetainingCapacity();
        return self.openInode(inode);
    }

    pub fn putFile(self: *Disk, path: []const u8, bytes: []const u8) void {
        self.makePath(std.fs.path.dirnamePosix(path).?) catch @panic("path");
        const inode = self.files.get(path) orelse (self.create(path) catch @panic("path"));
        inode.data.clearRetainingCapacity();
        inode.data.appendSlice(gpa, bytes) catch @panic("OOM");
        inode.durable.clearRetainingCapacity();
        inode.durable.appendSlice(gpa, bytes) catch @panic("OOM");
    }

    pub fn contents(self: *Disk, path: []const u8) ?[]const u8 {
        return (self.files.get(path) orelse return null).data.items;
    }

    /// Keep what was synced, and a random part of the rest.
    pub fn crash(self: *Disk, power_lost: bool) void {
        if (!power_lost) return;
        for (self.files.values()) |inode| {
            const page = 4096;
            var at: usize = 0;
            while (at < inode.data.items.len) : (at += page) {
                const end = @min(at + page, inode.data.items.len);
                const now = inode.data.items[at..end];
                const have = if (at < inode.durable.items.len) inode.durable.items[at..@min(end, inode.durable.items.len)] else &.{};
                if (std.mem.eql(u8, now, have) or World.world.rng().boolean()) continue;
                @memset(now, 0);
                @memcpy(now[0..have.len], have);
            }
            inode.durable.clearRetainingCapacity();
            inode.durable.appendSlice(gpa, inode.data.items) catch @panic("OOM");
        }
    }

    // ── Operations of the IO contract ───────────────────────

    pub fn readAt(fd: posix.fd_t, buf: []u8, offset: u64) !usize {
        const data = (try file(fd)).data.items;
        if (offset >= data.len) return 0;
        const n = @min(buf.len, data.len - offset);
        @memcpy(buf[0..n], data[offset..][0..n]);
        return n;
    }

    fn writeAt(inode: *Inode, bytes: []const u8, offset: u64) void {
        const end = offset + bytes.len;
        const old = inode.data.items.len;
        if (end > old) {
            inode.data.resize(gpa, end) catch @panic("OOM");
            @memset(inode.data.items[old..], 0);
        }
        @memcpy(inode.data.items[offset..][0..bytes.len], bytes);
    }

    pub fn read(_: *Disk, op: ifc.ReadOp) anyerror!usize {
        const n = try readAt(op.fd, op.buf, op.offset);
        if (n > 1 and World.world.faults and World.world.trouble.short_transfers and World.world.chance(10)) {
            World.world.count(.short_transfers);
            return @intCast(World.world.between(1, n));
        }
        return n;
    }

    pub fn write(_: *Disk, op: ifc.WriteOp) anyerror!usize {
        var n = op.buf.len;
        if (n > 1 and World.world.faults and World.world.trouble.short_transfers and World.world.chance(10)) {
            World.world.count(.short_transfers);
            n = @intCast(World.world.between(1, n));
        }
        writeAt(try file(op.fd), op.buf[0..n], op.offset);
        return n;
    }

    pub fn fsync(_: *Disk, op: ifc.FsyncOp) anyerror!void {
        const inode = file(op.fd) catch |err| return if (err == error.IsDir) {} else err;
        inode.durable.clearRetainingCapacity();
        inode.durable.appendSlice(gpa, inode.data.items) catch @panic("OOM");
    }

    fn setLength(inode: *Inode, len: u64) void {
        const old = inode.data.items.len;
        inode.data.resize(gpa, len) catch @panic("OOM");
        if (len > old) @memset(inode.data.items[old..], 0);
    }

    pub fn fallocate(_: *Disk, op: ifc.FallocateOp) anyerror!void {
        const inode = try file(op.fd);
        if (op.mode == 0 and op.offset + op.len > inode.data.items.len) setLength(inode, op.offset + op.len);
    }

    pub fn truncate(_: *Disk, op: ifc.TruncateOp) anyerror!void {
        setLength(try file(op.fd), op.length);
    }

    pub fn openat(self: *Disk, op: ifc.OpenAtOp) anyerror!posix.fd_t {
        const full = try self.resolve(op.dir_fd, op.path);
        defer gpa.free(full);
        if (self.dirs.contains(full)) {
            if (op.flags.ACCMODE != .RDONLY) return error.IsDir;
            const dir = gpa.create(OpenDir) catch @panic("OOM");
            dir.* = .{ .path = dupe(full) };
            return self.host.openFd(.{ .dir = dir });
        }
        if (self.files.get(full)) |inode| {
            if (op.flags.DIRECTORY) return error.NotDir;
            if (op.flags.CREAT and op.flags.EXCL) return error.PathAlreadyExists;
            if (op.flags.TRUNC) inode.data.clearRetainingCapacity();
            return self.openInode(inode);
        }
        if (!op.flags.CREAT) return error.FileNotFound;
        return self.openInode(try self.create(full));
    }

    pub fn mkdirat(self: *Disk, op: ifc.MkdirAtOp) anyerror!void {
        const full = try self.resolve(op.dir_fd, op.path);
        defer gpa.free(full);
        if (self.dirs.contains(full) or self.files.contains(full)) return error.PathAlreadyExists;
        const parent = std.fs.path.dirnamePosix(full) orelse return error.PathAlreadyExists;
        if (!self.dirs.contains(parent)) return error.FileNotFound;
        self.dirs.put(gpa, dupe(full), {}) catch @panic("OOM");
    }

    fn below(path: []const u8, dir: []const u8) bool {
        return path.len > dir.len and std.mem.startsWith(u8, path, dir) and (dir.len == 1 or path[dir.len] == '/');
    }

    fn isEmpty(self: *Disk, dir: []const u8) bool {
        for (self.files.keys()) |k| if (below(k, dir)) return false;
        for (self.dirs.keys()) |k| if (below(k, dir)) return false;
        return true;
    }

    pub fn isEmptyDir(self: *Disk, path: []const u8) !bool {
        const full = try self.resolve(posix.AT.FDCWD, path);
        defer gpa.free(full);
        if (!self.dirs.contains(full)) return error.FileNotFound;
        return self.isEmpty(full);
    }

    pub fn deleteFile(self: *Disk, path: []const u8) !void {
        const text = gpa.dupeSentinel(u8, path, 0) catch @panic("OOM");
        defer gpa.free(text);
        return self.unlinkat(.{ .dir_fd = posix.AT.FDCWD, .path = text });
    }

    pub fn stat(self: *Disk, path: []const u8) !std.Io.File.Stat {
        const full = try self.resolve(posix.AT.FDCWD, path);
        defer gpa.free(full);
        const inode = self.files.get(full);
        if (inode == null and !self.dirs.contains(full)) return error.FileNotFound;
        return .{
            .inode = if (inode) |i| i.ino else 1,
            .nlink = 1,
            .size = if (inode) |i| i.data.items.len else 4096,
            .permissions = .default_file,
            .kind = if (inode != null) .file else .directory,
            .atime = null,
            .mtime = .fromNanoseconds(0),
            .ctime = .fromNanoseconds(0),
            .block_size = 4096,
        };
    }

    pub fn unlinkat(self: *Disk, op: ifc.UnlinkAtOp) anyerror!void {
        const full = try self.resolve(op.dir_fd, op.path);
        defer gpa.free(full);
        if (op.flags & posix.AT.REMOVEDIR != 0) {
            if (!self.dirs.contains(full)) return if (self.files.contains(full)) error.NotDir else error.FileNotFound;
            if (!self.isEmpty(full)) return error.DirNotEmpty;
            _ = self.dirs.orderedRemove(full);
            return;
        }
        if (self.dirs.contains(full)) return error.IsDir;
        if (!self.files.orderedRemove(full)) return error.FileNotFound;
    }

    pub fn renameat(self: *Disk, op: ifc.RenameAtOp) anyerror!void {
        const old = try self.resolve(op.old_dir_fd, op.old_path);
        defer gpa.free(old);
        const new = try self.resolve(op.new_dir_fd, op.new_path);
        defer gpa.free(new);
        const no_replace = op.flags & 1 != 0;
        if (no_replace and (self.files.contains(new) or self.dirs.contains(new))) return error.PathAlreadyExists;
        const parent = std.fs.path.dirnamePosix(new) orelse return error.PathAlreadyExists;
        if (!self.dirs.contains(parent)) return error.FileNotFound;
        if (self.files.get(old)) |inode| {
            if (self.dirs.contains(new)) return error.IsDir;
            _ = self.files.orderedRemove(old);
            self.files.put(gpa, dupe(new), inode) catch @panic("OOM");
            return;
        }
        if (!self.dirs.contains(old)) return error.FileNotFound;
        if (self.dirs.contains(new) and !self.isEmpty(new)) return error.DirNotEmpty;
        for (self.files.keys()) |*k| if (below(k.*, old)) {
            k.* = std.mem.concat(gpa, u8, &.{ new, k.*[old.len..] }) catch @panic("OOM");
        };
        for (self.dirs.keys()) |*k| if (below(k.*, old) or std.mem.eql(u8, k.*, old)) {
            k.* = std.mem.concat(gpa, u8, &.{ new, k.*[old.len..] }) catch @panic("OOM");
        };
        self.files.reIndex(gpa) catch @panic("OOM");
        self.dirs.reIndex(gpa) catch @panic("OOM");
    }

    pub fn statx(self: *Disk, op: ifc.StatxOp) anyerror!void {
        op.buf.* = std.mem.zeroes(linux.Statx);
        op.buf.mask = linux.STATX.BASIC_STATS;
        op.buf.blksize = 4096;
        op.buf.nlink = 1;
        op.buf.dev_major = 8;
        var inode: ?*Inode = null;
        if (op.path.len == 0) {
            const f = World.world.find(op.dir_fd) orelse return error.BadFileDescriptor;
            if (f.object == .file) inode = f.object.file.inode;
        } else {
            const full = try self.resolve(op.dir_fd, op.path);
            defer gpa.free(full);
            inode = self.files.get(full);
            if (inode == null and !self.dirs.contains(full)) return error.FileNotFound;
        }
        if (inode) |i| {
            op.buf.mode = linux.S.IFREG | 0o644;
            op.buf.size = i.data.items.len;
            op.buf.blocks = (i.data.items.len + 511) / 512;
            op.buf.ino = i.ino;
        } else op.buf.mode = linux.S.IFDIR | 0o755;
    }

    pub fn getdents(self: *Disk, op: ifc.GetdentsOp) anyerror!usize {
        const f = World.world.find(op.fd) orelse return error.BadFileDescriptor;
        if (f.object != .dir) return error.NotDir;
        const dir = f.object.dir;
        if (dir.entries == null) {
            dir.entries = .empty;
            const list = &dir.entries.?;
            inline for (.{ self.files.keys(), self.dirs.keys() }, .{ linux.DT.REG, linux.DT.DIR }) |keys, kind| {
                for (keys) |k| {
                    if (!below(k, dir.path)) continue;
                    const rest = k[if (dir.path.len == 1) 1 else dir.path.len + 1..];
                    if (std.mem.indexOfScalar(u8, rest, '/') != null) continue;
                    list.append(gpa, .{ .name = dupe(rest), .kind = kind }) catch @panic("OOM");
                }
            }
            World.world.rng().shuffle(OpenDir.Entry, list.items);
        }
        var at: usize = 0;
        while (dir.entries.?.items.len > 0) {
            const e = dir.entries.?.items[dir.entries.?.items.len - 1];
            at = ifc.appendDirent64(op.buf, at, 1, 1, e.kind, e.name) orelse break;
            _ = dir.entries.?.pop();
            gpa.free(e.name);
        }
        return at;
    }

    pub fn copy_file_chunk(_: *Disk, op: ifc.CopyFileChunkOp) anyerror!usize {
        const from = try file(op.src_fd);
        const to = try file(op.dst_fd);
        if (op.src_offset >= from.data.items.len) return 0;
        const n = @min(op.len, from.data.items.len - op.src_offset);
        const copy = dupe(from.data.items[op.src_offset..][0..n]);
        defer gpa.free(copy);
        writeAt(to, copy, op.dst_offset);
        return n;
    }
};
