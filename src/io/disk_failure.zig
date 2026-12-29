//! Policy for disk errors: how serious an error is, when to retry it, and
//! how it is reported. Pure data and functions; `disk_io.zig` and
//! `recheck.zig` run the I/O.

const std = @import("std");

pub const Operation = enum { open, allocate, read, write, sync, check };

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
