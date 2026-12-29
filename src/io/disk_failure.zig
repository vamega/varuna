//! Policy for disk errors: how serious an error is, when to retry it, and
//! how it is reported. Pure data and functions; `disk_io.zig` and
//! `recheck.zig` run the I/O.

const std = @import("std");

pub const Operation = enum { open, allocate, read, write, sync, check };

/// Storage topology of one open data file, captured once at startup.
/// `backing` is the physical backing device (`st_dev`), or the resolved
/// mergerfs branch `st_dev`; `mount` is the mounted filesystem `st_dev`
/// (different from `backing` under mergerfs). `multi_device_pool` marks
/// logical pools where one hung backing drive may not affect every file.
pub const StorageDevice = struct {
    backing: u64,
    mount: u64,
    multi_device_pool: bool = false,

    pub fn single(dev: u64) StorageDevice {
        return .{ .backing = dev, .mount = dev, .multi_device_pool = false };
    }
};

pub const Class = enum {
    /// Our own queue was full or the op was cancelled. Says nothing about
    /// the disk, so the caller drops the op and the torrent keeps running.
    busy,
    /// May succeed on a retry (EIO and anything not listed below).
    transient,
    disk_full,
    /// The storage is gone, read-only, or not ours to use.
    unavailable,
};

pub fn classify(err: anyerror) Class {
    return switch (err) {
        error.SubmissionQueueFull,
        error.PendingQueueFull,
        error.OperationCanceled,
        => .busy,

        error.NoSpaceLeft,
        error.DiskQuota,
        => .disk_full,

        error.FileNotFound,
        error.NotDir,
        error.IsDir,
        error.NoDevice,
        error.StaleFileHandle,
        error.ReadOnlyFileSystem,
        error.AccessDenied,
        error.PermissionDenied,
        error.BadFileDescriptor,
        error.NotOpenForReading,
        error.NotOpenForWriting,
        error.UnexpectedEndOfFile,
        error.FileTooBig,
        // ENOTCONN: the process behind a FUSE mount died.
        error.SocketNotConnected,
        // A hung disk is a fault of the device; the watchdog reports it.
        error.DiskIoTimeout,
        => .unavailable,

        else => .transient,
    };
}

/// Whether `err` describes a fault of the whole storage device rather than of
/// one file on it. Only these errors stop sibling torrents whose files sit on
/// the same `st_dev`. File-local errors such as `FileNotFound`, `AccessDenied`
/// and `StaleFileHandle` are also `.unavailable`, but must not cross files.
pub fn isDeviceWide(err: anyerror) bool {
    return switch (err) {
        error.NoSpaceLeft,
        error.DiskQuota,
        error.NoDevice,
        error.ReadOnlyFileSystem,
        // ENOTCONN: the process behind a FUSE mount died.
        error.SocketNotConnected,
        // A hung disk is a property of the device.
        error.DiskIoTimeout,
        => true,

        else => false,
    };
}

/// Whether a device-wide fault `err` also affects operations that only read.
/// Read-only seeds and rechecks survive a full disk or quota error.
pub fn affectsReaders(err: anyerror) bool {
    return switch (err) {
        error.NoSpaceLeft, error.DiskQuota => false,
        else => true,
    };
}

/// Whether a device-wide fault on `origin` applies to a file on `candidate`.
/// A dead FUSE daemon kills every file under its mount; all other
/// device-wide faults follow the backing device (a mergerfs branch, or one
/// single-device filesystem).
pub fn matchesDevice(err: anyerror, origin: StorageDevice, candidate: StorageDevice) bool {
    return switch (err) {
        error.SocketNotConnected => candidate.mount == origin.mount,
        else => candidate.backing == origin.backing,
    };
}

/// A rejected timeout from one source on a multi-device pool. A second
/// distinct source within `timeout_confirm_window_ms` confirms that the
/// whole pool is wedged.
pub const timeout_confirm_window_ms: i64 = 120 * std.time.ms_per_s;
pub const timeout_confirm_slots: usize = 16;

pub const TimeoutConfirmation = struct {
    used: bool = false,
    backing: u64 = 0,
    origin_key: u64 = 0,
    timestamp_ms: i64 = 0,
};

/// Record a `DiskIoTimeout` on `backing` for `origin_key`. Returns true only
/// when another distinct source already timed out on the same backing within
/// the confirmation window. Duplicate timouts from the same source and
/// expired entries never confirm the pool. Bounded, allocation-free.
pub fn confirmMultiDeviceTimeout(
    table: *[timeout_confirm_slots]TimeoutConfirmation,
    next_slot: *usize,
    backing: u64,
    origin_key: u64,
    now_ms: i64,
) bool {
    var free: ?usize = null;
    for (table, 0..) |*entry, i| {
        if (!entry.used) {
            if (free == null) free = i;
            continue;
        }
        if (now_ms < entry.timestamp_ms or now_ms -| entry.timestamp_ms > timeout_confirm_window_ms) {
            entry.used = false;
            if (free == null) free = i;
            continue;
        }
        if (entry.backing != backing) continue;
        if (entry.origin_key == origin_key) {
            entry.timestamp_ms = now_ms;
            return false;
        }
        // Consume the confirmation so recovery starts a fresh pair.
        entry.used = false;
        return true;
    }
    const slot = free orelse blk: {
        const i = next_slot.* % timeout_confirm_slots;
        next_slot.* = (i + 1) % timeout_confirm_slots;
        break :blk i;
    };
    table[slot] = .{
        .used = true,
        .backing = backing,
        .origin_key = origin_key,
        .timestamp_ms = now_ms,
    };
    return false;
}

const retry_delays_ns = [_]u64{
    250 * std.time.ns_per_ms,
    1 * std.time.ns_per_s,
    4 * std.time.ns_per_s,
};
pub const max_retries: u8 = retry_delays_ns.len;

/// Delay before retrying a read or write that failed with `err` after
/// `retries` earlier retries, or null when it must not be retried. Never
/// call this for a sync: after a failed fsync the kernel may drop the dirty
/// pages, and the next fsync then succeeds without having written them.
pub fn retryDelayNs(err: anyerror, retries: u8) ?u64 {
    if (classify(err) != .transient or retries >= max_retries) return null;
    return retry_delays_ns[retries];
}

/// The error that stopped a torrent. That is one of the disk, or hashes that
/// contradict each other.
pub const Failure = struct {
    operation: Operation,
    err: anyerror,
    file_index: ?u32 = null,
    piece_index: ?u32 = null,
    retries: u8 = 0,

    /// Whether the files may no longer be the ones varuna wrote, so that the
    /// resume DB must not be trusted on resume.
    pub fn storageMayHaveChanged(self: Failure) bool {
        return classify(self.err) == .unavailable;
    }

    /// `path` is the file, or the save path when no single file is known.
    pub fn report(self: Failure, path: []const u8) Report {
        return .{ .failure = self, .path = path };
    }
};

pub const Report = struct {
    failure: Failure,
    path: []const u8,

    pub fn format(self: Report, w: *std.Io.Writer) std.Io.Writer.Error!void {
        const f = self.failure;
        if (f.err == error.ContradictoryHashes) {
            return w.print("the torrent contradicts itself: its v1 and v2 hashes of piece {d} are not of the same data", .{f.piece_index.?});
        }
        try w.print("{s}: could not {t} {s}", .{
            switch (classify(f.err)) {
                .disk_full => "disk full",
                .unavailable => "storage unavailable",
                .busy, .transient => "disk I/O error",
            },
            f.operation,
            self.path,
        });
        if (f.piece_index) |piece| try w.print(" (piece {d})", .{piece});
        try w.print(": {s}", .{@errorName(f.err)});
        if (f.retries > 0) try w.print(" after {d} retries", .{f.retries});
    }
};

/// Disk state of one torrent, owned by its `TorrentContext`.
pub const Health = struct {
    /// Set once. The torrent does no further disk work; the session sees
    /// this from the main loop, detaches the torrent and shows the reason.
    failure: ?Failure = null,
    /// Ops that failed and have not yet succeeded or given up.
    retrying: u32 = 0,

    /// No new pieces are requested while the disk is in doubt, which bounds
    /// both the retries and the memory held by unwritten pieces.
    pub fn acceptsDownloads(self: Health) bool {
        return self.failure == null and self.retrying == 0;
    }
};

test "a failure report names the operation, file, piece and cause" {
    var buf: [256]u8 = undefined;
    const failure = Failure{ .operation = .write, .err = error.InputOutput, .piece_index = 7, .retries = 3 };
    try std.testing.expectEqualStrings(
        "disk I/O error: could not write /data/a.bin (piece 7): InputOutput after 3 retries",
        try std.fmt.bufPrint(&buf, "{f}", .{failure.report("/data/a.bin")}),
    );
}

test "a torrent that contradicts itself is not a disk error" {
    var buf: [256]u8 = undefined;
    const failure = Failure{ .operation = .check, .err = error.ContradictoryHashes, .piece_index = 7 };
    try std.testing.expectEqualStrings(
        "the torrent contradicts itself: its v1 and v2 hashes of piece 7 are not of the same data",
        try std.fmt.bufPrint(&buf, "{f}", .{failure.report("/data")}),
    );
    try std.testing.expect(!failure.storageMayHaveChanged());
}

test "only whole-device errors propagate across files of one device" {
    for ([_]anyerror{
        error.NoSpaceLeft,
        error.DiskQuota,
        error.NoDevice,
        error.ReadOnlyFileSystem,
        error.SocketNotConnected,
        error.DiskIoTimeout,
    }) |err| {
        try std.testing.expect(isDeviceWide(err));
    }
    for ([_]anyerror{
        error.FileNotFound,
        error.NotDir,
        error.IsDir,
        error.AccessDenied,
        error.PermissionDenied,
        error.BadFileDescriptor,
        error.UnexpectedEndOfFile,
        error.FileTooBig,
        error.StaleFileHandle,
        error.InputOutput,
        error.ContradictoryHashes,
        error.SubmissionQueueFull,
        error.OperationCanceled,
    }) |err| {
        try std.testing.expect(!isDeviceWide(err));
    }
    try std.testing.expectEqual(Class.unavailable, classify(error.DiskIoTimeout));
}

test "only space errors let read-only users survive" {
    try std.testing.expect(!affectsReaders(error.NoSpaceLeft));
    try std.testing.expect(!affectsReaders(error.DiskQuota));
    for ([_]anyerror{
        error.NoDevice,
        error.ReadOnlyFileSystem,
        error.SocketNotConnected,
        error.DiskIoTimeout,
    }) |err| {
        try std.testing.expect(affectsReaders(err));
    }
}

test "mergerfs faults route by mount only for a dead FUSE daemon" {
    const branch_one = StorageDevice{ .backing = 1, .mount = 100 };
    const branch_two = StorageDevice{ .backing = 2, .mount = 100 };
    const other_mount = StorageDevice{ .backing = 1, .mount = 200 };
    try std.testing.expect(matchesDevice(error.SocketNotConnected, branch_one, branch_two));
    try std.testing.expect(!matchesDevice(error.SocketNotConnected, branch_one, other_mount));
    try std.testing.expect(matchesDevice(error.NoSpaceLeft, branch_one, branch_one));
    try std.testing.expect(!matchesDevice(error.NoSpaceLeft, branch_one, branch_two));
    try std.testing.expect(matchesDevice(error.DiskIoTimeout, branch_one, branch_one));
    try std.testing.expect(!matchesDevice(error.DiskIoTimeout, branch_one, branch_two));
}

test "a multi-device pool needs a second distinct timeout within the window" {
    var table: [timeout_confirm_slots]TimeoutConfirmation = @splat(.{});
    var next: usize = 0;
    const t0: i64 = 1_000;
    try std.testing.expect(!confirmMultiDeviceTimeout(&table, &next, 50, 1, t0));
    // Same source refreshes the sliding window but never confirms.
    try std.testing.expect(!confirmMultiDeviceTimeout(&table, &next, 50, 1, t0 + 100_000));
    // A distinct source 80 s after the refresh (180 s after the first) confirms.
    try std.testing.expect(confirmMultiDeviceTimeout(&table, &next, 50, 2, t0 + 180_000));
    // The confirmation was consumed; one later source must not cascade alone.
    try std.testing.expect(!confirmMultiDeviceTimeout(&table, &next, 50, 3, t0 + 190_000));
    try std.testing.expect(confirmMultiDeviceTimeout(&table, &next, 50, 4, t0 + 195_000));

    // Another backing device is independent.
    try std.testing.expect(!confirmMultiDeviceTimeout(&table, &next, 51, 5, t0 + 195_000));
    try std.testing.expect(confirmMultiDeviceTimeout(&table, &next, 51, 6, t0 + 195_001));

    // Expired entries never confirm.
    var expired_table: [timeout_confirm_slots]TimeoutConfirmation = @splat(.{});
    var expired_next: usize = 0;
    try std.testing.expect(!confirmMultiDeviceTimeout(&expired_table, &expired_next, 50, 1, t0));
    try std.testing.expect(!confirmMultiDeviceTimeout(&expired_table, &expired_next, 50, 2, t0 + timeout_confirm_window_ms + 1));

    // A backward clock expires the old entry instead of treating it as current.
    var backward_table: [timeout_confirm_slots]TimeoutConfirmation = @splat(.{});
    var backward_next: usize = 0;
    try std.testing.expect(!confirmMultiDeviceTimeout(&backward_table, &backward_next, 50, 1, t0));
    try std.testing.expect(!confirmMultiDeviceTimeout(&backward_table, &backward_next, 50, 2, t0 - 500));
    try std.testing.expect(confirmMultiDeviceTimeout(&backward_table, &backward_next, 50, 3, t0 - 400));

    // The bounded table never grows and wraps cleanly.
    var full_table: [timeout_confirm_slots]TimeoutConfirmation = @splat(.{});
    var full_next: usize = 0;
    for (0..timeout_confirm_slots * 2) |i| {
        try std.testing.expect(!confirmMultiDeviceTimeout(&full_table, &full_next, 100 + i, i, t0));
    }
}
