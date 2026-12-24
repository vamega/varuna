//! A SQLite file layer that stops the "process" at a chosen write.
//!
//! It passes everything to the real files. At the chosen write, sync, truncate
//! or delete it does half of the write and then refuses every later one, as if
//! the daemon had been killed there. `survivors` gives the files as the next
//! daemon finds them: all that was written after a kill, or only what was
//! synced after a power failure.
//!
//! It never waits for the disk. A process that is killed leaves the same files
//! with or without a sync, and `survivors` knows what a sync has saved.
//!
//! `install` makes it the default layer. It refuses nothing while no test has
//! called `arm` or `setFull`. One test at a time.

const std = @import("std");
const fs = @import("fs_compat");

const sync = @import("sync_compat");
const ok = 0;
const io_error = 10;
const disk_full = 13;
const allocator = std.testing.allocator;

pub const Ending = enum { killed, power_failed };

const Mode = union(enum) {
    off,
    /// Changes to go before the crash.
    counting: u32,
    crashed,
    full,
};

/// Guards `mode`: a daemon has several connections.
var mutex: sync.Mutex = .{};
var mode: Mode = .off;
/// Whether to keep synced contents, by path.
var recording = false;
var synced: std.StringHashMapUnmanaged([]u8) = .empty;
pub var changes_seen: u32 = 0;

/// Crash at change `after`, counted from 0. Call before the database is opened.
pub fn arm(after: u32) void {
    install();
    forget();
    mode = .{ .counting = after };
    recording = true;
    changes_seen = 0;
}

/// `bytes` of the file `name` are on the disk already. Call after `arm`.
pub fn noteSynced(name: []const u8, bytes: []const u8) !void {
    const copy = try allocator.dupe(u8, bytes);
    errdefer allocator.free(copy);
    const key = try allocator.dupe(u8, name);
    errdefer allocator.free(key);
    try synced.putNoClobber(allocator, key, copy);
}

/// Crash before the next change.
pub fn crashNow() void {
    mutex.lock();
    defer mutex.unlock();
    mode = .crashed;
}

pub fn setFull(is_full: bool) void {
    install();
    mode = if (is_full) .full else .off;
}

/// End the test. Frees what was recorded.
pub fn disarm() void {
    mode = .off;
    recording = false;
    forget();
}

pub fn crashed() bool {
    return mode == .crashed;
}

/// Copy the database as the next daemon would find it. Call before closing the
/// old connection.
pub fn survivors(ending: Ending, from: []const u8, to: []const u8) !void {
    var from_buf: [512]u8 = undefined;
    var to_buf: [512]u8 = undefined;
    for ([_][]const u8{ "", "-wal", "-shm" }) |suffix| {
        const source = try std.fmt.bufPrint(&from_buf, "{s}{s}", .{ from, suffix });
        const target = try std.fmt.bufPrint(&to_buf, "{s}{s}", .{ to, suffix });
        fs.cwd().deleteFile(target) catch {};
        // The next process builds the shared memory file anew.
        if (std.mem.eql(u8, suffix, "-shm")) continue;
        const bytes = switch (ending) {
            .killed => fs.cwd().readFileAlloc(allocator, source, 1 << 30) catch |err| switch (err) {
                error.FileNotFound => continue,
                else => return err,
            },
            .power_failed => try allocator.dupe(u8, synced.get(std.fs.path.basename(source)) orelse continue),
        };
        defer allocator.free(bytes);
        try fs.cwd().writeFile(.{ .sub_path = target, .data = bytes });
    }
}

fn forget() void {
    var entries = synced.iterator();
    while (entries.next()) |entry| {
        allocator.free(entry.key_ptr.*);
        allocator.free(entry.value_ptr.*);
    }
    synced.deinit(allocator);
    synced = .empty;
}

const Verdict = enum { proceed, stop_here, refuse_io, refuse_full };

fn judge() Verdict {
    mutex.lock();
    defer mutex.unlock();
    switch (mode) {
        .off => return .proceed,
        .crashed => return .refuse_io,
        .full => return .refuse_full,
        .counting => |left| {
            changes_seen += 1;
            if (left > 0) {
                mode = .{ .counting = left - 1 };
                return .proceed;
            }
            mode = .crashed;
            return .stop_here;
        },
    }
}

fn refusal(verdict: Verdict) c_int {
    return if (verdict == .refuse_full) disk_full else io_error;
}

// ── SQLite's interface ────────────────────────────────────

const File = extern struct {
    methods: ?*const Methods,
};

const Methods = extern struct {
    version: c_int,
    close: *const fn (*File) callconv(.c) c_int,
    read: *const fn (*File, *anyopaque, c_int, i64) callconv(.c) c_int,
    write: *const fn (*File, *const anyopaque, c_int, i64) callconv(.c) c_int,
    truncate: *const fn (*File, i64) callconv(.c) c_int,
    sync: *const fn (*File, c_int) callconv(.c) c_int,
    file_size: *const fn (*File, *i64) callconv(.c) c_int,
    lock: *const fn (*File, c_int) callconv(.c) c_int,
    unlock: *const fn (*File, c_int) callconv(.c) c_int,
    check_reserved_lock: *const fn (*File, *c_int) callconv(.c) c_int,
    file_control: *const fn (*File, c_int, ?*anyopaque) callconv(.c) c_int,
    sector_size: *const fn (*File) callconv(.c) c_int,
    device_characteristics: *const fn (*File) callconv(.c) c_int,
    shm_map: *const fn (*File, c_int, c_int, c_int, *?*anyopaque) callconv(.c) c_int,
    shm_lock: *const fn (*File, c_int, c_int, c_int) callconv(.c) c_int,
    shm_barrier: *const fn (*File) callconv(.c) void,
    shm_unmap: *const fn (*File, c_int) callconv(.c) c_int,
};

const Vfs = extern struct {
    version: c_int,
    file_bytes: c_int,
    path_bytes_max: c_int,
    next: ?*Vfs,
    name: [*:0]const u8,
    app_data: ?*anyopaque,
    open: *const fn (*Vfs, ?[*:0]const u8, *File, c_int, ?*c_int) callconv(.c) c_int,
    delete: *const fn (*Vfs, [*:0]const u8, c_int) callconv(.c) c_int,
    // Used through the copy of the real layer, which does not look at the
    // `Vfs` that it gets in these.
    access: *const anyopaque,
    full_pathname: *const anyopaque,
    dl_open: ?*const anyopaque,
    dl_error: ?*const anyopaque,
    dl_sym: ?*const anyopaque,
    dl_close: ?*const anyopaque,
    randomness: *const anyopaque,
    sleep: *const anyopaque,
    current_time: *const anyopaque,
    get_last_error: ?*const anyopaque,
    current_time_int64: ?*const anyopaque,
};

extern "sqlite3" fn sqlite3_vfs_find(name: ?[*:0]const u8) ?*Vfs;
extern "sqlite3" fn sqlite3_vfs_register(vfs: *Vfs, make_default: c_int) c_int;
extern "sqlite3" fn sqlite3_initialize() c_int;

var real: *Vfs = undefined;
var ours: Vfs = undefined;
var installed = false;

/// Memory that SQLite gives us for a file: this, then the real file.
const Wrapped = extern struct {
    file: File,
    name: [64]u8,
    name_len: usize,

    fn of(file: *File) *Wrapped {
        return @fieldParentPtr("file", file);
    }

    fn inner(self: *Wrapped) *File {
        const bytes: [*]align(8) u8 = @ptrCast(@alignCast(self));
        return @ptrCast(@alignCast(bytes + inner_offset));
    }

    const inner_offset = std.mem.alignForward(usize, @sizeOf(Wrapped), 8);
};

/// Call before a database is opened. The later calls do nothing.
pub fn install() void {
    if (installed) return;
    std.debug.assert(sqlite3_initialize() == ok);
    real = sqlite3_vfs_find(null).?;
    ours = real.*;
    ours.version = 2;
    ours.next = null;
    ours.name = "varuna-crash";
    ours.file_bytes = @as(c_int, Wrapped.inner_offset) + real.file_bytes;
    ours.open = open;
    ours.delete = delete;
    std.debug.assert(sqlite3_vfs_register(&ours, 1) == ok);
    installed = true;
}

fn inner(file: *File) *File {
    return Wrapped.of(file).inner();
}

fn open(_: *Vfs, path: ?[*:0]const u8, file: *File, flags: c_int, out_flags: ?*c_int) callconv(.c) c_int {
    const self = Wrapped.of(file);
    const name = if (path) |p| std.fs.path.basename(std.mem.span(p)) else "";
    self.name_len = @min(name.len, self.name.len);
    @memcpy(self.name[0..self.name_len], name[0..self.name_len]);
    self.inner().methods = null;
    const code = real.open(real, path, self.inner(), flags, out_flags);
    file.methods = if (self.inner().methods == null) null else &methods;
    return code;
}

fn delete(_: *Vfs, path: [*:0]const u8, _: c_int) callconv(.c) c_int {
    const verdict = judge();
    if (verdict != .proceed) return refusal(verdict);
    if (synced.fetchRemove(std.fs.path.basename(std.mem.span(path)))) |entry| {
        allocator.free(entry.key);
        allocator.free(entry.value);
    }
    return real.delete(real, path, 0);
}

const methods: Methods = .{
    .version = 2,
    .close = close,
    .read = read,
    .write = write,
    .truncate = truncate,
    .sync = syncFile,
    .file_size = fileSize,
    .lock = lock,
    .unlock = unlock,
    .check_reserved_lock = checkReservedLock,
    .file_control = fileControl,
    .sector_size = sectorSize,
    .device_characteristics = deviceCharacteristics,
    .shm_map = shmMap,
    .shm_lock = shmLock,
    .shm_barrier = shmBarrier,
    .shm_unmap = shmUnmap,
};

fn write(file: *File, bytes: *const anyopaque, len: c_int, offset: i64) callconv(.c) c_int {
    const f = inner(file);
    const verdict = judge();
    if (verdict == .stop_here) _ = f.methods.?.write(f, bytes, @divTrunc(len, 2), offset);
    if (verdict != .proceed) return refusal(verdict);
    return f.methods.?.write(f, bytes, len, offset);
}

fn truncate(file: *File, size: i64) callconv(.c) c_int {
    const verdict = judge();
    if (verdict != .proceed) return refusal(verdict);
    return inner(file).methods.?.truncate(inner(file), size);
}

fn syncFile(file: *File, _: c_int) callconv(.c) c_int {
    const verdict = judge();
    if (verdict != .proceed) return refusal(verdict);
    if (recording) record(Wrapped.of(file)) catch @panic("cannot record a synced file");
    return ok;
}

fn record(self: *Wrapped) !void {
    const f = self.inner();
    var size: i64 = 0;
    if (f.methods.?.file_size(f, &size) != ok) return error.Unexpected;
    const bytes = try allocator.alloc(u8, @intCast(size));
    errdefer allocator.free(bytes);
    if (size > 0 and f.methods.?.read(f, bytes.ptr, @intCast(size), 0) != ok) return error.Unexpected;
    const name = self.name[0..self.name_len];
    if (synced.getPtr(name)) |old| {
        allocator.free(old.*);
        old.* = bytes;
        return;
    }
    const key = try allocator.dupe(u8, name);
    errdefer allocator.free(key);
    try synced.put(allocator, key, bytes);
}

fn close(file: *File) callconv(.c) c_int {
    return inner(file).methods.?.close(inner(file));
}
fn read(file: *File, buf: *anyopaque, len: c_int, offset: i64) callconv(.c) c_int {
    return inner(file).methods.?.read(inner(file), buf, len, offset);
}
fn fileSize(file: *File, size: *i64) callconv(.c) c_int {
    return inner(file).methods.?.file_size(inner(file), size);
}
fn lock(file: *File, level: c_int) callconv(.c) c_int {
    return inner(file).methods.?.lock(inner(file), level);
}
fn unlock(file: *File, level: c_int) callconv(.c) c_int {
    return inner(file).methods.?.unlock(inner(file), level);
}
fn checkReservedLock(file: *File, result: *c_int) callconv(.c) c_int {
    return inner(file).methods.?.check_reserved_lock(inner(file), result);
}
fn fileControl(file: *File, op: c_int, arg: ?*anyopaque) callconv(.c) c_int {
    return inner(file).methods.?.file_control(inner(file), op, arg);
}
fn sectorSize(file: *File) callconv(.c) c_int {
    return inner(file).methods.?.sector_size(inner(file));
}
fn deviceCharacteristics(file: *File) callconv(.c) c_int {
    return inner(file).methods.?.device_characteristics(inner(file));
}
fn shmMap(file: *File, region: c_int, size: c_int, extend: c_int, memory: *?*anyopaque) callconv(.c) c_int {
    return inner(file).methods.?.shm_map(inner(file), region, size, extend, memory);
}
fn shmLock(file: *File, offset: c_int, count: c_int, flags: c_int) callconv(.c) c_int {
    return inner(file).methods.?.shm_lock(inner(file), offset, count, flags);
}
fn shmBarrier(file: *File) callconv(.c) void {
    inner(file).methods.?.shm_barrier(inner(file));
}
fn shmUnmap(file: *File, delete_flag: c_int) callconv(.c) c_int {
    return inner(file).methods.?.shm_unmap(inner(file), delete_flag);
}
