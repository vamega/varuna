//! Disk space for files that were skipped and are wanted now.
//!
//! A skipped file has its full length and no space (`PieceStore`). A piece that
//! it shares with a wanted file is still stored whole. Once the file is wanted,
//! its space is taken here with `fallocate`, so that a full disk is noticed
//! before the download and not in the middle. The download does not wait for it.
//!
//! One file at a time: the kernel takes all that is free before it reports that
//! a file does not fit, so there is a check first, and a second allocation at
//! that moment would make it wrong.

const std = @import("std");
const log = @import("logging").scoped(.file_space);
const posix = @import("posix_compat");
const disk_space = @import("../storage/disk_space.zig");
const disk_failure = @import("disk_failure.zig");
const disk_io = @import("disk_io.zig");
const io_interface = @import("io_interface.zig");
const TorrentId = @import("types.zig").TorrentId;

/// One file of a torrent. The session owns it, as it owns the open files.
pub const FileSpace = struct {
    state: enum {
        allocated,
        /// A write may find the disk full.
        sparse,
        /// As `sparse`, and in the queue.
        allocating,
    } = .allocated,
    wanted: bool = true,
    /// At most this much is missing, as seen when the file was opened.
    missing: u64 = 0,
};

pub const Queue = struct {
    waiting: std.ArrayList(File) = .empty,
    /// The kernel has this one.
    current: ?File = null,
    completion: io_interface.Completion = .{},

    const File = struct { torrent_id: TorrentId, file_index: u32 };

    pub fn deinit(self: *Queue, allocator: std.mem.Allocator) void {
        self.waiting.deinit(allocator);
        self.* = .{};
    }

    pub fn isIdle(self: *const Queue) bool {
        return self.current == null and self.waiting.items.len == 0;
    }
};

/// Take the space of all files of `space` that are wanted and have none yet.
/// `space` must live until the torrent is removed.
pub fn allocateWanted(el: anytype, torrent_id: TorrentId, space: []FileSpace) void {
    const tc = el.getTorrentContext(torrent_id) orelse return;
    tc.file_space = space;
    for (space, 0..) |*file, index| {
        if (!file.wanted or file.state != .sparse) continue;
        el.file_space.waiting.append(el.allocator, .{ .torrent_id = torrent_id, .file_index = @intCast(index) }) catch {
            log.warn("no memory to reserve file space", .{ .torrent_id = torrent_id, .file_index = index });
            return;
        };
        file.state = .allocating;
    }
}

/// Whether a write to the file may find the disk full.
pub fn mayLackSpace(space: []const FileSpace, file_index: usize) bool {
    return file_index < space.len and space[file_index].state != .allocated;
}

/// The event loop calls this in each pass.
pub fn step(el: anytype) void {
    const queue = &el.file_space;
    while (queue.current == null and queue.waiting.items.len > 0 and !el.draining) {
        const next = queue.waiting.orderedRemove(0);
        const tc = el.getTorrentContext(next.torrent_id) orelse continue;
        const file = &tc.file_space[next.file_index];
        std.debug.assert(file.state == .allocating);
        if (!file.wanted or tc.disk.failure != null) {
            file.state = .sparse;
            continue;
        }
        const entry = tc.session.?.manifest.files[next.file_index];
        if (disk_space.availableWithin(tc.session.?.roots, entry.full_path)) |free| if (file.missing > free) {
            failed(el, next, error.NoSpaceLeft);
            continue;
        };
        queue.current = next;
        queue.completion = .{};
        el.data_files.submit(
            &el.io,
            .{ .fallocate = .{ .fd = tc.shared_fds[next.file_index], .offset = 0, .len = entry.length } },
            &queue.completion,
            el,
            Done(@TypeOf(el)).call,
        ) catch |err| {
            queue.current = null;
            failed(el, next, err);
            // The queue of the kernel may be full.
            return;
        };
    }
}

fn Done(comptime EventLoop: type) type {
    return struct {
        fn call(userdata: ?*anyopaque, _: *io_interface.Completion, result: io_interface.Result) io_interface.CallbackAction {
            const el: EventLoop = @ptrCast(@alignCast(userdata.?));
            const done = el.file_space.current.?;
            el.file_space.current = null;
            if (result.fallocate) |_| {
                const tc = el.getTorrentContext(done.torrent_id) orelse return .disarm;
                tc.file_space[done.file_index].state = .allocated;
            } else |err| failed(el, done, err);
            return .disarm;
        }
    };
}

fn failed(el: anytype, done: Queue.File, err: anyerror) void {
    const tc = el.getTorrentContext(done.torrent_id) orelse return;
    const file = &tc.file_space[done.file_index];
    file.state = .sparse;
    // Such a file system reserves nothing for any file.
    if (!file.wanted or err == error.OperationNotSupported) return;
    if (disk_failure.classify(err) == .busy) {
        el.file_space.waiting.append(el.allocator, done) catch return;
        file.state = .allocating;
        return;
    }
    disk_io.failTorrent(el, done.torrent_id, .{ .operation = .allocate, .err = err, .file_index = done.file_index });
}
