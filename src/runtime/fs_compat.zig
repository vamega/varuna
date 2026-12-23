//! Small Zig 0.15-style filesystem facade over Zig 0.16 `std.Io` filesystem APIs.
//!
//! This keeps tools, tests, and existing one-time setup code compiling while
//! Varuna's daemon I/O continues to use the in-tree event-loop abstraction.

const std = @import("std");
const posix = std.posix;
const linux = std.os.linux;

pub const path = std.fs.path;
pub const max_path_bytes = std.Io.Dir.max_path_bytes;
pub const AccessOptions = std.Io.Dir.AccessOptions;
pub const OpenOptions = std.Io.Dir.OpenOptions;
pub const OpenFileOptions = std.Io.Dir.OpenFileOptions;
pub const CreateFileOptions = std.Io.Dir.CreateFileOptions;
pub const Stat = std.Io.Dir.Stat;

fn io() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

pub const File = struct {
    handle: posix.fd_t,

    pub const Kind = std.Io.File.Kind;
    pub const Stat = std.Io.File.Stat;
    pub const Lock = std.Io.File.Lock;
    pub const OpenMode = std.Io.File.OpenMode;
    pub const OpenFlags = std.Io.File.OpenFlags;
    pub const CreateFlags = std.Io.File.CreateFlags;

    fn toIo(self: File) std.Io.File {
        return .{ .handle = self.handle, .flags = .{ .nonblocking = false } };
    }

    fn fromIo(file: std.Io.File) File {
        return .{ .handle = file.handle };
    }

    pub fn stdout() File {
        return fromIo(std.Io.File.stdout());
    }

    pub fn stderr() File {
        return fromIo(std.Io.File.stderr());
    }

    pub fn stdin() File {
        return fromIo(std.Io.File.stdin());
    }

    pub fn close(self: File) void {
        self.toIo().close(io());
    }

    pub fn stat(self: File) !std.Io.File.Stat {
        return self.toIo().stat(io());
    }

    pub fn sync(self: File) !void {
        return self.toIo().sync(io());
    }

    pub fn read(self: File, buffer: []u8) !usize {
        var vec = [_][]u8{buffer};
        return self.toIo().readStreaming(io(), &vec) catch |err| switch (err) {
            error.EndOfStream => 0,
            else => |e| return e,
        };
    }

    pub fn readAll(self: File, buffer: []u8) !usize {
        var done: usize = 0;
        while (done < buffer.len) {
            const n = try self.read(buffer[done..]);
            if (n == 0) break;
            done += n;
        }
        return done;
    }

    pub fn preadAll(self: File, buffer: []u8, offset: u64) !usize {
        return self.toIo().readPositionalAll(io(), buffer, offset);
    }

    pub fn pwriteAll(self: File, bytes: []const u8, offset: u64) !void {
        return self.toIo().writePositionalAll(io(), bytes, offset);
    }

    pub fn write(self: File, bytes: []const u8) !usize {
        var vec = [_][]const u8{bytes};
        return self.toIo().writeStreaming(io(), "", &vec, 0);
    }

    pub fn writeAll(self: File, bytes: []const u8) !void {
        return self.toIo().writeStreamingAll(io(), bytes);
    }

    pub fn seekFromEnd(self: File, offset: i64) !void {
        const rc = linux.lseek(self.handle, offset, linux.SEEK.END);
        switch (linux.errno(rc)) {
            .SUCCESS => return,
            .BADF => return error.FileNotOpen,
            .INVAL => return error.Unseekable,
            .OVERFLOW => return error.Overflow,
            .SPIPE => return error.Unseekable,
            else => return error.Unexpected,
        }
    }

    pub fn setEndPos(self: File, length: u64) !void {
        if (length > std.math.maxInt(i64)) return error.FileTooBig;
        const rc = linux.ftruncate(self.handle, @intCast(length));
        switch (linux.errno(rc)) {
            .SUCCESS => return,
            .FBIG => return error.FileTooBig,
            .INVAL => return error.InvalidArgument,
            .IO => return error.InputOutput,
            .NOSPC => return error.NoSpaceLeft,
            .PERM, .ACCES => return error.AccessDenied,
            else => return error.Unexpected,
        }
    }

    pub fn writer(self: File, buffer: []u8) std.Io.File.Writer {
        return self.toIo().writer(io(), buffer);
    }
};

pub const Dir = struct {
    fd: posix.fd_t,

    pub const Entry = std.Io.Dir.Entry;

    fn toIo(self: Dir) std.Io.Dir {
        return .{ .handle = self.fd };
    }

    fn fromIo(dir: std.Io.Dir) Dir {
        return .{ .fd = dir.handle };
    }

    pub fn close(self: Dir) void {
        self.toIo().close(io());
    }

    pub fn openDir(self: Dir, sub_path: []const u8, options: OpenOptions) !Dir {
        return fromIo(try self.toIo().openDir(io(), sub_path, options));
    }

    pub fn createFile(self: Dir, sub_path: []const u8, options: CreateFileOptions) !File {
        return File.fromIo(try self.toIo().createFile(io(), sub_path, options));
    }

    pub fn openFile(self: Dir, sub_path: []const u8, options: OpenFileOptions) !File {
        return File.fromIo(try self.toIo().openFile(io(), sub_path, options));
    }

    pub fn writeFile(self: Dir, options: std.Io.Dir.WriteFileOptions) !void {
        return self.toIo().writeFile(io(), options);
    }

    pub fn readFileAlloc(self: Dir, allocator: std.mem.Allocator, sub_path: []const u8, max_bytes: usize) ![]u8 {
        return self.toIo().readFileAlloc(io(), sub_path, allocator, .limited(max_bytes));
    }

    pub fn makePath(self: Dir, sub_path: []const u8) !void {
        return self.toIo().createDirPath(io(), sub_path);
    }

    pub fn makeDir(self: Dir, sub_path: []const u8) !void {
        return self.toIo().createDir(io(), sub_path, .default_dir);
    }

    pub fn deleteTree(self: Dir, sub_path: []const u8) !void {
        return self.toIo().deleteTree(io(), sub_path);
    }

    pub fn deleteFile(self: Dir, sub_path: []const u8) !void {
        return self.toIo().deleteFile(io(), sub_path);
    }

    pub fn access(self: Dir, sub_path: []const u8, options: AccessOptions) !void {
        return self.toIo().access(io(), sub_path, options);
    }

    pub fn statFile(self: Dir, sub_path: []const u8) !std.Io.Dir.Stat {
        return self.toIo().statFile(io(), sub_path, .{});
    }

    pub fn realpathAlloc(self: Dir, allocator: std.mem.Allocator, sub_path: []const u8) ![]u8 {
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const len = try self.toIo().realPathFile(io(), sub_path, &buffer);
        return allocator.dupe(u8, buffer[0..len]);
    }

    pub fn realpath(self: Dir, sub_path: []const u8, buffer: []u8) ![]u8 {
        const len = try self.toIo().realPathFile(io(), sub_path, buffer);
        return buffer[0..len];
    }

    pub fn setAsCwd(self: Dir) !void {
        switch (linux.errno(linux.fchdir(self.fd))) {
            .SUCCESS => return,
            .ACCES => return error.AccessDenied,
            .BADF => return error.FileNotFound,
            .NOTDIR => return error.NotDir,
            .IO => return error.InputOutput,
            else => return error.Unexpected,
        }
    }

    pub fn symLink(self: Dir, target_path: []const u8, sym_link_path: []const u8, flags: std.Io.Dir.SymLinkFlags) !void {
        return self.toIo().symLink(io(), target_path, sym_link_path, flags);
    }

    pub fn readLink(self: Dir, sub_path: []const u8, buffer: []u8) ![]u8 {
        const n = try self.toIo().readLink(io(), sub_path, buffer);
        return buffer[0..n];
    }

    pub fn iterateAssumeFirstIteration(self: Dir) Iterator {
        return .{ .inner = self.toIo().iterateAssumeFirstIteration() };
    }

    pub fn iterate(self: Dir) Iterator {
        return .{ .inner = self.toIo().iterate() };
    }
};

pub const Iterator = struct {
    inner: std.Io.Dir.Iterator,

    pub fn next(self: *Iterator) !?std.Io.Dir.Entry {
        return self.inner.next(io());
    }
};

pub fn cwd() Dir {
    return Dir.fromIo(std.Io.Dir.cwd());
}

pub fn openDirAbsolute(absolute_path: []const u8, options: OpenOptions) !Dir {
    return Dir.fromIo(try std.Io.Dir.openDirAbsolute(io(), absolute_path, options));
}

pub fn openFileAbsolute(absolute_path: []const u8, options: OpenFileOptions) !File {
    return File.fromIo(try std.Io.Dir.openFileAbsolute(io(), absolute_path, options));
}

pub fn makeDirAbsolute(absolute_path: []const u8) !void {
    return std.Io.Dir.createDirAbsolute(io(), absolute_path, .default_dir);
}

pub const TmpDir = struct {
    dir: Dir,
    parent_dir: Dir,
    sub_path: [sub_path_len]u8,

    pub const random_bytes_count = 12;
    pub const sub_path_len = std.base64.url_safe.Encoder.calcSize(random_bytes_count);

    pub fn cleanup(self: *TmpDir) void {
        self.parent_dir.deleteTree(&self.sub_path) catch {};
        self.parent_dir.close();
        self.* = undefined;
    }
};

pub fn tmpDir(options: OpenOptions) TmpDir {
    comptime std.debug.assert(@import("builtin").is_test);
    var random_bytes: [TmpDir.random_bytes_count]u8 = undefined;
    io().random(&random_bytes);
    var sub_path: [TmpDir.sub_path_len]u8 = undefined;
    _ = std.base64.url_safe.Encoder.encode(&sub_path, &random_bytes);

    const cwd_dir = std.Io.Dir.cwd();
    var cache_dir = cwd_dir.createDirPathOpen(io(), ".zig-cache", .{}) catch
        @panic("unable to make tmp dir for testing: unable to make and open .zig-cache dir");
    defer cache_dir.close(io());
    const parent_dir = cache_dir.createDirPathOpen(io(), "tmp", .{}) catch
        @panic("unable to make tmp dir for testing: unable to make and open .zig-cache/tmp dir");
    const dir = parent_dir.createDirPathOpen(io(), &sub_path, .{ .open_options = options }) catch
        @panic("unable to make tmp dir for testing: unable to make and open the tmp dir");

    return .{
        .dir = Dir.fromIo(dir),
        .parent_dir = Dir.fromIo(parent_dir),
        .sub_path = sub_path,
    };
}
