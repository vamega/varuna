//! The disk of one simulated machine. Paths are absolute. What was written
//! but not synced may be lost, page by page, when the machine crashes. The disk
//! can also be full or broken, see `Fault`.

const std = @import("std");
const varuna = @import("varuna");
const posix = @import("posix_compat");
const linux = std.os.linux;
const ifc = varuna.io.io_interface;
const World = @import("world.zig");
const gpa = World.gpa;

/// What is wrong with a disk, or with one file on it.
pub const Fault = enum {
    /// One operation in four fails.
    flaky,
    /// Nothing can be read, written or synced.
    broken,
    /// Only syncs fail. The kernel then forgets that some pages were not written.
    unsynced,
    read_only,
    /// Unplugged.
    gone,
};

const page_size = 4096;

pub const Disk = struct {
    host: *World.Host,
    /// Small, because the files are in memory.
    capacity: u64 = 64 << 20,
    /// What other programs take of it.
    taken: u64 = 0,
    fault: ?Fault = null,
    /// Only this file has the fault.
    bad_file: ?[]const u8 = null,
    /// Told of each operation that failed for the reasons above, and with null of
    /// each write that worked.
    onOutcome: ?*const fn (*Disk, []const u8, Kind, ?anyerror) void = null,
    files: std.StringArrayHashMapUnmanaged(*Inode) = .empty,
    dirs: std.StringArrayHashMapUnmanaged(void) = .empty,
    next_ino: u64 = 1,

    pub const Inode = struct {
        ino: u64,
        data: std.ArrayList(u8) = .empty,
        durable: std.ArrayList(u8) = .empty,
        /// Pages that take space. The others are holes, which read as zeros.
        pages: std.ArrayList(bool) = .empty,
        /// Pages that a failed sync did not write and that the kernel takes for
        /// written. When it needs the memory, the old content comes back.
        lost: std.AutoArrayHashMapUnmanaged(u64, void) = .empty,
        /// Where it was opened last.
        path: []const u8 = "",

        /// How many pages of these bytes are holes.
        fn holes(inode: *const Inode, offset: u64, len: u64) u64 {
            if (len == 0) return 0;
            var n: u64 = 0;
            for (offset / page_size..(offset +| len - 1) / page_size + 1) |page| {
                n += @intFromBool(page >= inode.pages.items.len or !inode.pages.items[page]);
            }
            return n;
        }

        fn space(inode: *const Inode) u64 {
            return std.mem.count(bool, inode.pages.items, &.{true}) * page_size;
        }

        fn take(inode: *Inode, offset: u64, len: u64) void {
            if (len == 0) return;
            const end = (offset + len - 1) / page_size + 1;
            if (end > inode.pages.items.len) inode.pages.appendNTimes(gpa, false, end - inode.pages.items.len) catch @panic("OOM");
            @memset(inode.pages.items[offset / page_size .. end], true);
        }

        /// What a longer file gains is a hole.
        fn setLength(inode: *Inode, len: u64) void {
            const old = inode.data.items.len;
            inode.data.resize(gpa, len) catch @panic("OOM");
            if (len > old) @memset(inode.data.items[old..], 0);
            const pages = (len + page_size - 1) / page_size;
            if (pages < inode.pages.items.len) inode.pages.shrinkRetainingCapacity(pages);
        }

        fn revert(inode: *Inode, page: u64) void {
            const at: usize = @intCast(page * page_size);
            if (at >= inode.data.items.len) return;
            const now = inode.data.items[at..@min(at + page_size, inode.data.items.len)];
            @memset(now, 0);
            if (at < inode.durable.items.len) {
                const have = inode.durable.items[at..@min(at + now.len, inode.durable.items.len)];
                @memcpy(now[0..have.len], have);
            }
        }

        fn dropLost(inode: *Inode) void {
            for (inode.lost.keys()) |page| inode.revert(page);
            inode.lost.clearRetainingCapacity();
        }

        fn isDirty(inode: *const Inode, at: usize) bool {
            const now = inode.data.items[at..@min(at + page_size, inode.data.items.len)];
            const have = if (at < inode.durable.items.len) inode.durable.items[at..@min(at + now.len, inode.durable.items.len)] else &.{};
            return !std.mem.eql(u8, now, have);
        }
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

    pub fn free(self: *const Disk) u64 {
        var used = self.taken;
        for (self.files.values()) |inode| used += inode.space();
        return self.capacity -| used;
    }

    pub const Kind = enum { read, write, sync, change };

    /// Fails if the disk has a fault that `kind` runs into.
    fn check(self: *Disk, path: []const u8, kind: Kind) !void {
        const fault = self.fault orelse return;
        if (self.bad_file) |bad| if (!std.mem.eql(u8, bad, path)) return;
        const err: ?anyerror = switch (fault) {
            .flaky => if (World.world.chance(25)) error.InputOutput else null,
            .broken => error.InputOutput,
            .unsynced => if (kind == .sync) error.InputOutput else null,
            .read_only => if (kind == .read) null else error.ReadOnlyFileSystem,
            .gone => error.NoDevice,
        };
        if (err) |e| return self.failed(path, kind, e);
    }

    fn failed(self: *Disk, path: []const u8, kind: Kind, err: anyerror) anyerror {
        World.world.count(.disk_errors);
        World.world.log("{s}: disk: {s}: {s}", .{ self.host.name, path, @errorName(err) });
        if (self.onOutcome) |f| f(self, path, kind, err);
        return err;
    }

    /// Fails if the holes in these bytes need more space than there is.
    fn reserve(self: *Disk, inode: *const Inode, offset: u64, len: u64) !void {
        const too_much = len > self.capacity or inode.holes(offset, len) * page_size > self.free();
        if (too_much) return self.failed(inode.path, .write, error.NoSpaceLeft);
    }

    /// The end of a fault. What the kernel forgot is still lost.
    pub fn repair(self: *Disk) void {
        self.fault = null;
        self.bad_file = null;
        self.taken = 0;
    }

    /// Forget what is in memory and need not be written, as `fadvise` asks.
    pub fn dropCleanPages(fd: posix.fd_t) void {
        (file(fd) catch return).dropLost();
    }

    pub fn dropAllCleanPages(self: *Disk) void {
        for (self.files.values()) |inode| inode.dropLost();
    }

    fn dupe(bytes: []const u8) []u8 {
        return gpa.dupe(u8, bytes) catch @panic("OOM");
    }

    /// Absolute path without `.`, `..` and double slashes. Caller frees.
    fn resolve(self: *Disk, dir_fd: posix.fd_t, path: []const u8) ![]u8 {
        const full = try self.resolveAny(dir_fd, path);
        var parts = std.mem.splitScalar(u8, full, '/');
        while (parts.next()) |part| if (part.len > 255) return error.NameTooLong;
        return if (full.len >= 4096) error.NameTooLong else full;
    }

    fn resolveAny(self: *Disk, dir_fd: posix.fd_t, path: []const u8) ![]u8 {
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
            if (!self.dirs.contains(part)) try self.check(part, .change);
            if (!self.dirs.contains(part)) self.dirs.put(gpa, dupe(part), {}) catch @panic("OOM");
        }
    }

    fn create(self: *Disk, full: []const u8) !*Inode {
        const parent = std.fs.path.dirnamePosix(full) orelse return error.IsDir;
        if (!self.dirs.contains(parent)) return if (self.files.contains(parent)) error.NotDir else error.FileNotFound;
        try self.check(full, .change);
        const inode = gpa.create(Inode) catch @panic("OOM");
        inode.* = .{ .ino = self.next_ino };
        self.next_ino += 1;
        self.files.put(gpa, dupe(full), inode) catch @panic("OOM");
        return inode;
    }

    fn openInode(self: *Disk, inode: *Inode, path: []const u8) posix.fd_t {
        if (!std.mem.eql(u8, inode.path, path)) inode.path = dupe(path);
        const of = gpa.create(OpenFile) catch @panic("OOM");
        of.* = .{ .inode = inode };
        return self.host.openFd(.{ .file = of });
    }

    pub fn openFile(self: *Disk, path: []const u8, truncating: bool, exclusive: bool) !posix.fd_t {
        const full = try self.resolve(posix.AT.FDCWD, path);
        defer gpa.free(full);
        if (self.dirs.contains(full)) return error.IsDir;
        if (exclusive and self.files.contains(full)) return error.PathAlreadyExists;
        if (self.files.contains(full)) try self.check(full, .change);
        const inode = self.files.get(full) orelse try self.create(full);
        if (truncating) inode.setLength(0);
        return self.openInode(inode, full);
    }

    pub fn putFile(self: *Disk, path: []const u8, bytes: []const u8) void {
        self.makePath(std.fs.path.dirnamePosix(path).?) catch @panic("path");
        const inode = self.files.get(path) orelse (self.create(path) catch @panic("path"));
        inode.setLength(0);
        writeAt(inode, bytes, 0);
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
            inode.dropLost();
            var at: usize = 0;
            while (at < inode.data.items.len) : (at += page_size) {
                if (inode.isDirty(at) and !World.world.rng().boolean()) inode.revert(at / page_size);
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
        if (end > inode.data.items.len) inode.setLength(end);
        inode.take(offset, bytes.len);
        @memcpy(inode.data.items[offset..][0..bytes.len], bytes);
        if (inode.lost.count() > 0 and bytes.len > 0) for (offset / page_size..(end - 1) / page_size + 1) |page| {
            _ = inode.lost.swapRemove(page);
        };
    }

    pub fn read(self: *Disk, op: ifc.ReadOp) anyerror!usize {
        try self.check((try file(op.fd)).path, .read);
        const n = try readAt(op.fd, op.buf, op.offset);
        if (n > 1 and World.world.faults and World.world.trouble.short_transfers and World.world.chance(10)) {
            World.world.count(.short_transfers);
            return @intCast(World.world.between(1, n));
        }
        return n;
    }

    pub fn write(self: *Disk, op: ifc.WriteOp) anyerror!usize {
        const inode = try file(op.fd);
        try self.check(inode.path, .write);
        try self.reserve(inode, op.offset, op.buf.len);
        if (self.onOutcome) |f| f(self, inode.path, .write, null);
        var n = op.buf.len;
        if (n > 1 and World.world.faults and World.world.trouble.short_transfers and World.world.chance(10)) {
            World.world.count(.short_transfers);
            n = @intCast(World.world.between(1, n));
        }
        writeAt(inode, op.buf[0..n], op.offset);
        return n;
    }

    pub fn fsync(self: *Disk, op: ifc.FsyncOp) anyerror!void {
        const inode = file(op.fd) catch |err| return if (err == error.IsDir) {} else err;
        self.check(inode.path, .sync) catch |err| {
            var at: usize = 0;
            while (at < inode.data.items.len) : (at += page_size) {
                if (inode.isDirty(at) and World.world.rng().boolean()) inode.lost.put(gpa, at / page_size, {}) catch @panic("OOM");
            }
            return err;
        };
        const old = inode.durable.items.len;
        inode.durable.resize(gpa, inode.data.items.len) catch @panic("OOM");
        if (inode.durable.items.len > old) @memset(inode.durable.items[old..], 0);
        var at: usize = 0;
        while (at < inode.data.items.len) : (at += page_size) {
            if (inode.lost.contains(at / page_size)) continue;
            const end = @min(at + page_size, inode.data.items.len);
            @memcpy(inode.durable.items[at..end], inode.data.items[at..end]);
        }
    }

    pub fn fallocate(self: *Disk, op: ifc.FallocateOp) anyerror!void {
        const inode = try file(op.fd);
        try self.check(inode.path, .write);
        try self.reserve(inode, op.offset, op.len);
        if (op.mode == 0 and op.offset + op.len > inode.data.items.len) inode.setLength(op.offset + op.len);
        inode.take(op.offset, op.len);
    }

    pub fn truncate(self: *Disk, op: ifc.TruncateOp) anyerror!void {
        const inode = try file(op.fd);
        try self.check(inode.path, .write);
        // The holes take no space on the disk, but they are in memory here.
        if (op.length > self.capacity) return error.FileTooBig;
        inode.setLength(op.length);
    }

    pub fn openat(self: *Disk, op: ifc.OpenAtOp) anyerror!posix.fd_t {
        const full = try self.resolve(op.dir_fd, op.path);
        defer gpa.free(full);
        const exists = self.files.contains(full) or self.dirs.contains(full);
        const is_dir = self.dirs.contains(full);
        const spared = is_dir and !World.world.known.renamed_file_lost;
        if (exists and !spared) try self.check(full, if (op.flags.ACCMODE == .RDONLY) .read else .change);
        if (self.dirs.contains(full)) {
            if (op.flags.ACCMODE != .RDONLY) return error.IsDir;
            const dir = gpa.create(OpenDir) catch @panic("OOM");
            dir.* = .{ .path = dupe(full) };
            return self.host.openFd(.{ .dir = dir });
        }
        if (self.files.get(full)) |inode| {
            if (op.flags.DIRECTORY) return error.NotDir;
            if (op.flags.CREAT and op.flags.EXCL) return error.PathAlreadyExists;
            if (op.flags.TRUNC) inode.setLength(0);
            return self.openInode(inode, full);
        }
        if (!op.flags.CREAT) return error.FileNotFound;
        return self.openInode(try self.create(full), full);
    }

    pub fn mkdirat(self: *Disk, op: ifc.MkdirAtOp) anyerror!void {
        const full = try self.resolve(op.dir_fd, op.path);
        defer gpa.free(full);
        if (self.dirs.contains(full) or self.files.contains(full)) return error.PathAlreadyExists;
        const parent = std.fs.path.dirnamePosix(full) orelse return error.PathAlreadyExists;
        if (!self.dirs.contains(parent)) return error.FileNotFound;
        try self.check(full, .change);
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
        try self.check(full, .read);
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
        if (self.files.contains(full) or self.dirs.contains(full)) try self.check(full, .change);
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
        if (self.files.contains(old) or self.dirs.contains(old)) {
            try self.check(old, .change);
            try self.check(new, .change);
        }
        const no_replace = op.flags & 1 != 0;
        if (no_replace and (self.files.contains(new) or self.dirs.contains(new))) return error.PathAlreadyExists;
        const parent = std.fs.path.dirnamePosix(new) orelse return error.PathAlreadyExists;
        if (!self.dirs.contains(parent)) return error.FileNotFound;
        if (self.files.get(old)) |inode| {
            if (self.dirs.contains(new)) return error.IsDir;
            _ = self.files.orderedRemove(old);
            inode.path = dupe(new);
            self.files.put(gpa, inode.path, inode) catch @panic("OOM");
            return;
        }
        if (!self.dirs.contains(old)) return error.FileNotFound;
        if (self.dirs.contains(new) and !self.isEmpty(new)) return error.DirNotEmpty;
        for (self.files.keys(), 0..) |*k, i| if (below(k.*, old)) {
            const inode = self.files.values()[i];
            inode.path = std.mem.concat(gpa, u8, &.{ new, k.*[old.len..] }) catch @panic("OOM");
            k.* = inode.path;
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
            try self.check(full, .read);
        }
        if (inode) |i| {
            op.buf.mode = linux.S.IFREG | 0o644;
            op.buf.size = i.data.items.len;
            op.buf.blocks = i.space() / 512;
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

    pub fn copy_file_chunk(self: *Disk, op: ifc.CopyFileChunkOp) anyerror!usize {
        const from = try file(op.src_fd);
        const to = try file(op.dst_fd);
        try self.check(from.path, .read);
        try self.check(to.path, .write);
        if (op.src_offset >= from.data.items.len) return 0;
        const n = @min(op.len, from.data.items.len - op.src_offset);
        try self.reserve(to, op.dst_offset, n);
        const copy = dupe(from.data.items[op.src_offset..][0..n]);
        defer gpa.free(copy);
        writeAt(to, copy, op.dst_offset);
        return n;
    }
};
