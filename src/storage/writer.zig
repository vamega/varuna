const std = @import("std");
const posix = @import("posix_compat");
const fs = @import("fs_compat");
const linux = std.os.linux;
const torrent = @import("../torrent/root.zig");
const confinement = @import("path_confinement.zig");
const FilePriority = torrent.file_priority.FilePriority;
const backend = @import("../io/backend.zig");
const RealIO = backend.RealIO;
const io_interface = @import("../io/io_interface.zig");
const Identity = @import("../io/data_files.zig").Identity;
const disk_failure = @import("../io/disk_failure.zig");
const StorageDevice = disk_failure.StorageDevice;
const disk_space = @import("disk_space.zig");
const Manifest = @import("manifest.zig").Manifest;

/// Piece storage state machine, parameterised over the IO backend.
///
/// Daemon callers continue to write `PieceStore` (the
/// `PieceStoreOf(RealIO)` alias declared below). Sim tests instantiate
/// `PieceStoreOf(SimIO)` directly so the same init / sync paths drive
/// against `EventLoopOf(SimIO)` for fault-injection harnesses.
///
/// All disk syscalls route through an `IO` passed in per call:
///   * `init` takes `io`, reserves the space of each wanted file with
///     `fallocate`, and gives a skipped one only its length. It ticks `io`
///     until all that has ended.
///   * `sync` takes `io` and submits one `fsync(datasync=true)` per
///     open file, same drain pattern. Replaces the previous
///     `posix.fdatasync` loop. Daemon flushes go through the
///     EL-level sync sweep on `EventLoop.submitTorrentSync` instead;
///     this method is reached only from tests today.
///   * `writePiece` takes `io` and submits one `io.write` per span
///     (one span per file the piece touches) and drains until every
///     completion lands. The callback handles short writes by re-
///     submitting the remainder.
///   * `readPiece` takes `io` and submits one `io.read` per span with
///     the same drain pattern; short reads are looped, and a 0-byte
///     completion before the span is satisfied surfaces as
///     `error.UnexpectedEndOfFile`.
///
/// `PieceStore` does not retain an `IO` pointer between calls. The
/// previous `io: *IO` field was a footgun: the daemon constructs the
/// store in a background worker against a one-shot `init_io` that
/// went out of scope when the worker function returned, leaving any
/// later `store.io.*` access dangling. The hot path (peer_policy
/// submits its own `self.io.write` calls per span using the shared
/// fds from `PieceStore.fileHandles(...)`) was never affected, but
/// the field was a UAF waiting to happen for `sync` / `writePiece` /
/// `readPiece`. Removing the field eliminates the latent bug; every
/// caller that needs an op already owns the `IO` they constructed
/// the store with (CLI verify, tests, recheck), so passing it back
/// in is uniformly local.
///
/// Note: the daemon's hot piece-write path (peer wire → disk) does
/// NOT go through `PieceStore.writePiece` — `peer_policy` submits
/// its own `self.io.write` calls per span using the shared fds from
/// `PieceStore.fileHandles(...)`. `writePiece`/`readPiece` are
/// reached only from the `varuna verify` CLI command
/// (`recheckExistingData`) and tests that drive the store directly.
/// Both contexts spin up their own io ring and block on `io.tick`
/// until our completions land, so the "submit + drain" shape is the
/// correct semantic.
pub fn PieceStoreOf(comptime IO: type) type {
    return struct {
        const Self = @This();

        allocator: std.mem.Allocator,
        session: *const torrent.session.Session,
        /// By file index. A skipped file is open too, because it may share a piece
        /// with a wanted one, which is stored whole.
        files: []fs.File,
        /// In pooled mode the store records the identity of each data file.
        /// The event loop uses the keys to look up its open handles.
        identities: []Identity = &.{},
        /// Storage topology of each file, captured once at startup while the
        /// files are open. Null where the backend cannot tell.
        file_devices: []?StorageDevice = &.{},
        pool_keys: []posix.fd_t = &.{},
        /// Torrent id that last owned this store, used to retire it only
        /// after that torrent's own disk work has drained.
        owner_torrent_id: ?u32 = null,
        /// Shared descriptor owner created lazily when an async `sync` is
        /// abandoned on a failing backend, so descriptors close once both the
        /// store and all in-flight operations have finished with them.
        shared_files: ?*FileHandles = null,

        pub fn init(
            allocator: std.mem.Allocator,
            session: *const torrent.session.Session,
            io: *IO,
        ) !Self {
            return initWithPriorities(allocator, session, io, null);
        }

        /// Open all files, and make the missing ones. The file system reserves
        /// space for the wanted ones. A skipped file gets its length and no space:
        /// it reads as zeros until something is written to it.
        ///
        /// `io` is only used during the call.
        pub fn initWithPriorities(
            allocator: std.mem.Allocator,
            session: *const torrent.session.Session,
            io: *IO,
            file_priorities: ?[]const FilePriority,
        ) !Self {
            const entries = session.manifest.files;
            if (file_priorities) |fp| std.debug.assert(fp.len == entries.len);
            const files = try allocator.alloc(fs.File, entries.len);
            errdefer allocator.free(files);
            const file_devices = try allocator.alloc(?StorageDevice, entries.len);
            errdefer allocator.free(file_devices);
            const created = try allocator.alloc(bool, files.len);
            defer allocator.free(created);

            var opened: usize = 0;
            var in_flight = false;
            // Closing and deleting a file gives back all the space it took.
            errdefer for (files[0..opened], created[0..opened], entries[0..opened]) |file, ours, entry| {
                if (!in_flight) file.close();
                if (ours) rollbackFile(session.roots, io, entry.full_path);
            };
            for (files, file_devices, created, entries) |*file, *device, *ours, entry| {
                ours.* = false;
                file.* = try openOrCreate(session.roots, io, entry.full_path, ours);
                device.* = deviceOfIo(io, file.handle, session.roots.entries.len != 0);
                opened += 1;
            }

            // The kernel takes all that is free before it reports that a
            // file does not fit, so check first.
            try requireSpace(io, files, entries, file_priorities, session.roots.entries.len != 0);
            try sizeFiles(allocator, io, files, entries, file_priorities, &in_flight);

            return .{
                .allocator = allocator,
                .session = session,
                .files = files,
                .file_devices = file_devices,
            };
        }

        /// Prepare data files for reopening by the descriptor pool. Only one
        /// batch is open at a time, even when a torrent contains many files.
        /// A failed start still cleans up every file it created.
        pub fn initPooled(
            allocator: std.mem.Allocator,
            session: *const torrent.session.Session,
            io: *IO,
            file_priorities: ?[]const FilePriority,
            drop_page_cache: bool,
            batch_size: usize,
        ) !Self {
            if (comptime @import("builtin").os.tag != .linux) return error.OperationNotSupported;
            if (batch_size == 0) return error.InvalidArgument;
            const entries = session.manifest.files;
            if (file_priorities) |fp| std.debug.assert(fp.len == entries.len);
            const identities = try allocator.alloc(Identity, entries.len);
            errdefer allocator.free(identities);
            const file_devices = try allocator.alloc(?StorageDevice, entries.len);
            errdefer allocator.free(file_devices);
            const files = try allocator.alloc(fs.File, @min(entries.len, batch_size));
            defer allocator.free(files);
            const created = try allocator.alloc(bool, entries.len);
            defer allocator.free(created);
            @memset(created, false);

            errdefer for (entries, created) |entry, ours| {
                if (!ours) continue;
                rollbackFile(session.roots, io, entry.full_path);
            };
            var start: usize = 0;
            while (start < entries.len) {
                const len = @min(entries.len - start, files.len);
                const batch = files[0..len];
                const batch_entries = entries[start..][0..len];
                const batch_identities = identities[start..][0..len];
                const priorities = if (file_priorities) |fp| fp[start..][0..len] else null;
                var opened: usize = 0;
                var in_flight = false;
                defer if (!in_flight) for (batch[0..opened]) |file| file.close();
                for (batch, batch_entries, batch_identities, created[start..][0..len], file_devices[start..][0..len]) |*file, entry, *identity, *ours, *device| {
                    file.* = try openOrCreate(session.roots, io, entry.full_path, ours);
                    opened += 1;
                    device.* = deviceOfIo(io, file.handle, session.roots.entries.len != 0);
                    if (session.roots.entries.len != 0) {
                        if (!@hasDecl(IO, "statx")) return error.OperationNotSupported;
                        var info: linux.Statx = undefined;
                        try confinement.run(.{}, io, .{ .statx = .{ .dir_fd = file.handle, .path = "", .flags = linux.AT.EMPTY_PATH, .buf = &info } });
                        identity.* = try identityFromStat(info);
                    } else if (comptime @hasDecl(IO, "fileStatx")) {
                        if (io.fileStatx(file.handle)) |info|
                            identity.* = try identityFromStat(info)
                        else if (comptime posix.sim != null)
                            identity.* = try fileIdentityViaIo(io, file.handle)
                        else
                            identity.* = try fileIdentity(file.handle);
                    } else if (comptime posix.sim != null) {
                        identity.* = try fileIdentityViaIo(io, file.handle);
                    } else {
                        identity.* = try fileIdentity(file.handle);
                    }
                }
                try requireSpace(io, batch, batch_entries, priorities, session.roots.entries.len != 0);
                try sizeFiles(allocator, io, batch, batch_entries, priorities, &in_flight);
                if (drop_page_cache) {
                    try syncFiles(allocator, io, batch, null, &in_flight);
                    for (batch) |file| posix.dropCleanPages(file.handle);
                }
                for (batch, batch_entries, batch_identities, 0..) |file, entry, *identity, index| {
                    if (isSkipped(priorities, index)) {
                        identity.missing = if (missingOfIo(io, file.handle, entry.length)) |m| m.bytes else entry.length;
                    }
                }
                start += len;
            }
            return .{
                .allocator = allocator,
                .session = session,
                .files = &.{},
                .identities = identities,
                .file_devices = file_devices,
            };
        }

        pub fn deinit(self: *Self) void {
            if (self.shared_files) |shared| {
                shared.release();
            } else {
                for (self.files) |file| file.close();
            }
            self.allocator.free(self.files);
            self.allocator.free(self.identities);
            self.allocator.free(self.file_devices);
            self.allocator.free(self.pool_keys);
            self.* = undefined;
        }

        /// Tracking state shared across the spans of a single
        /// `writePiece` / `readPiece` call. Updated by each span's
        /// completion callback; the caller polls `pending` and surfaces
        /// `first_error` once all completions have landed.
        const PieceIoCtx = struct {
            pending: usize,
            first_error: ?anyerror = null,
        };

        /// Per-span tracking for an in-flight `writePiece`. Heap-located
        /// inside the caller's `states` slice so each span carries its
        /// own `Completion` and the (possibly shrinking) `remaining` /
        /// `offset` pair the short-write loop advances. Carries `io`
        /// directly so the short-write re-submit path doesn't need to
        /// reach back through the store (which no longer keeps an `IO`
        /// pointer).
        const WriteSpanState = struct {
            io: *IO,
            ctx: *PieceIoCtx,
            fd: posix.fd_t,
            /// Buffer remaining to write; advances on short writes.
            remaining: []const u8,
            /// File offset for the next chunk; advances on short writes.
            offset: u64,
            completion: io_interface.Completion = .{},
        };

        /// Per-span tracking for an in-flight `readPiece`. Same shape
        /// as `WriteSpanState` but with a mutable destination slice.
        const ReadSpanState = struct {
            io: *IO,
            ctx: *PieceIoCtx,
            fd: posix.fd_t,
            /// Destination remaining to fill; shrinks on short reads.
            remaining: []u8,
            /// File offset for the next chunk; advances on short reads.
            offset: u64,
            completion: io_interface.Completion = .{},
        };

        fn writeSpanCallback(
            userdata: ?*anyopaque,
            _: *io_interface.Completion,
            result: io_interface.Result,
        ) io_interface.CallbackAction {
            const state: *WriteSpanState = @ptrCast(@alignCast(userdata.?));
            const ctx = state.ctx;
            switch (result) {
                .write => |r| {
                    if (r) |n| {
                        if (n == 0) {
                            // No progress and no error — treat as
                            // unexpected end-of-file, matching the
                            // pre-refactor `pwriteAll` semantics.
                            if (ctx.first_error == null) ctx.first_error = error.UnexpectedEndOfFile;
                            ctx.pending -= 1;
                            return .disarm;
                        }
                        if (n >= state.remaining.len) {
                            // Span fully written.
                            ctx.pending -= 1;
                            return .disarm;
                        }
                        // Short write — re-submit the remainder. The
                        // backend has already cleared `in_flight` on
                        // the completion before invoking the callback,
                        // so `armCompletion` re-arms cleanly.
                        state.remaining = state.remaining[n..];
                        state.offset += n;
                        state.io.write(
                            .{ .fd = state.fd, .buf = state.remaining, .offset = state.offset },
                            &state.completion,
                            state,
                            writeSpanCallback,
                        ) catch |err| {
                            if (ctx.first_error == null) ctx.first_error = err;
                            ctx.pending -= 1;
                            return .disarm;
                        };
                        // We re-submitted: must NOT return .rearm (would
                        // double-arm the completion). Backend now owns
                        // it again until the next CQE.
                        return .disarm;
                    } else |err| {
                        if (ctx.first_error == null) ctx.first_error = err;
                        ctx.pending -= 1;
                        return .disarm;
                    }
                },
                else => unreachable,
            }
        }

        fn readSpanCallback(
            userdata: ?*anyopaque,
            _: *io_interface.Completion,
            result: io_interface.Result,
        ) io_interface.CallbackAction {
            const state: *ReadSpanState = @ptrCast(@alignCast(userdata.?));
            const ctx = state.ctx;
            switch (result) {
                .read => |r| {
                    if (r) |n| {
                        if (n == 0) {
                            // Premature EOF — file shorter than the span
                            // requested. Matches the pre-refactor
                            // `preadAll`-loop + length-check behaviour
                            // that returned `error.UnexpectedEndOfFile`.
                            if (ctx.first_error == null) ctx.first_error = error.UnexpectedEndOfFile;
                            ctx.pending -= 1;
                            return .disarm;
                        }
                        if (n >= state.remaining.len) {
                            ctx.pending -= 1;
                            return .disarm;
                        }
                        // Short read — re-submit for the remainder.
                        state.remaining = state.remaining[n..];
                        state.offset += n;
                        state.io.read(
                            .{ .fd = state.fd, .buf = state.remaining, .offset = state.offset },
                            &state.completion,
                            state,
                            readSpanCallback,
                        ) catch |err| {
                            if (ctx.first_error == null) ctx.first_error = err;
                            ctx.pending -= 1;
                            return .disarm;
                        };
                        return .disarm;
                    } else |err| {
                        if (ctx.first_error == null) ctx.first_error = err;
                        ctx.pending -= 1;
                        return .disarm;
                    }
                },
                else => unreachable,
            }
        }

        /// Write a piece to disk via async `io.write`. Submits one write
        /// per span (one per file the piece touches) and blocks the
        /// calling thread on `io.tick` until every completion lands.
        /// Replaces the pre-2026-04-28 synchronous `pwriteAll` loop.
        ///
        /// Daemon hot path: peer wire → disk does NOT call this — see
        /// `peer_policy.zig`'s direct `self.io.write` calls. Used by
        /// the `varuna verify` CLI seed-file fixture, the recheck
        /// integration tests, and the inline RealIO round-trip tests
        /// below.
        pub fn writePiece(
            self: *Self,
            io: *IO,
            spans: []const torrent.layout.Layout.Span,
            piece_data: []const u8,
        ) !void {
            if (spans.len == 0) return;

            // Allocate per-span tracking state. Heap-allocated
            // because each `WriteSpanState` carries its own `Completion`
            // and the backend may write `_backend_state` until the
            // callback fires.
            const states = try self.allocator.alloc(WriteSpanState, spans.len);
            defer self.allocator.free(states);
            var ctx = PieceIoCtx{ .pending = spans.len };
            for (spans, 0..) |span, i| {
                const file = self.files[span.file_index];
                const block = piece_data[span.piece_offset .. span.piece_offset + span.length];
                states[i] = .{
                    .io = io,
                    .ctx = &ctx,
                    .fd = file.handle,
                    .remaining = block,
                    .offset = span.file_offset,
                    .completion = .{},
                };
            }

            // Submit, then drain. Submission failures bubble
            // up directly; if any submit succeeded earlier we'd leak
            // pending counters — but `io.write` only fails before
            // arming the completion, so `pending` doesn't include the
            // failing submit. We need to fix `ctx.pending` in that
            // case before returning.
            var submitted: usize = 0;
            for (states) |*state| {
                io.write(
                    .{ .fd = state.fd, .buf = state.remaining, .offset = state.offset },
                    &state.completion,
                    state,
                    writeSpanCallback,
                ) catch |err| {
                    // Adjust pending to match what we actually submitted
                    // so the drain loop terminates cleanly.
                    ctx.pending -= (spans.len - submitted);
                    drainPiece(io, &ctx.pending);
                    if (ctx.first_error) |first| return first;
                    return err;
                };
                submitted += 1;
            }

            drainPiece(io, &ctx.pending);
            if (ctx.first_error) |err| return err;
        }

        /// Read a piece from disk via async `io.read`. Submits one read
        /// per span and blocks on `io.tick` until every completion
        /// lands. Short reads are looped just like `preadAll` did; a
        /// 0-byte completion before the span is satisfied surfaces as
        /// `error.UnexpectedEndOfFile`.
        ///
        /// Used by the `varuna verify` CLI command via
        /// `recheckExistingData` / `recheckV2`, and by tests that drive
        /// the store directly. Not on the daemon hot path.
        pub fn readPiece(
            self: *Self,
            io: *IO,
            spans: []const torrent.layout.Layout.Span,
            piece_data: []u8,
        ) !void {
            torrent.layout.Layout.zeroPadding(spans, piece_data);
            if (spans.len == 0) return;

            const states = try self.allocator.alloc(ReadSpanState, spans.len);
            defer self.allocator.free(states);
            var ctx = PieceIoCtx{ .pending = spans.len };
            for (spans, 0..) |span, i| {
                const file = self.files[span.file_index];
                const block = piece_data[span.piece_offset .. span.piece_offset + span.length];
                states[i] = .{
                    .io = io,
                    .ctx = &ctx,
                    .fd = file.handle,
                    .remaining = block,
                    .offset = span.file_offset,
                    .completion = .{},
                };
            }

            var submitted: usize = 0;
            for (states) |*state| {
                io.read(
                    .{ .fd = state.fd, .buf = state.remaining, .offset = state.offset },
                    &state.completion,
                    state,
                    readSpanCallback,
                ) catch |err| {
                    ctx.pending -= (spans.len - submitted);
                    drainPiece(io, &ctx.pending);
                    if (ctx.first_error) |first| return first;
                    return err;
                };
                submitted += 1;
            }

            drainPiece(io, &ctx.pending);
            if (ctx.first_error) |err| return err;
        }

        /// Flush all open files via async `io.fsync` (datasync). Submits
        /// one fsync op per open file through the supplied `io` and
        /// blocks the calling thread on `io.tick` until every fsync
        /// completes.
        ///
        /// Replaces the previous synchronous `posix.fdatasync` loop. The
        /// async path lets the event loop interleave other CQEs (e.g. a
        /// peer recv) while the kernel walks the file's metadata.
        ///
        /// Daemon flushes go through the EL-level sync sweep on
        /// `EventLoop.submitTorrentSync` instead, which keeps the fsync
        /// fan-out on the long-lived loop's `IO`. This method is reached
        /// from CLI verify and tests today.
        pub fn sync(self: *Self, io: *IO) !void {
            if (self.files.len == 0) return;
            const shared = self.shared_files orelse blk: {
                const created = try FileHandles.create(self.allocator, self.files);
                self.shared_files = created;
                break :blk created;
            };
            var abandoned = false;
            return syncFiles(self.allocator, io, self.files, shared, &abandoned);
        }

        /// Return the raw fd_t values for sharing with other threads.
        /// The PieceStore retains ownership; callers must not close these.
        pub fn fileHandles(self: *const Self, allocator: std.mem.Allocator) ![]posix.fd_t {
            const fds = try allocator.alloc(posix.fd_t, self.files.len);
            for (self.files, fds) |file, *fd| fd.* = file.handle;
            return fds;
        }
    };
}

/// Daemon-side concrete instantiation. Daemon callers continue to write
/// `PieceStore` and `PieceStore.method(...)`; tests that instantiate
/// against SimIO write `PieceStoreOf(SimIO)` directly.
pub const PieceStore = PieceStoreOf(RealIO);

fn fileIdentity(fd: posix.fd_t) !Identity {
    var info: linux.Statx = undefined;
    const errno = linux.errno(linux.statx(fd, "", linux.AT.EMPTY_PATH, .{ .TYPE = true, .INO = true }, &info));
    if (errno != .SUCCESS) return io_interface.linuxErrnoToError(errno);
    return identityFromStat(info);
}

/// Storage topology from the backend's own view where it has one (SimIO),
/// so a synthetic descriptor never reaches a host stat call.
fn deviceOfIo(io: anytype, fd: posix.fd_t, confined: bool) ?StorageDevice {
    if (comptime @hasDecl(@TypeOf(io.*), "fileStorageDevice")) return io.fileStorageDevice(fd);
    if (comptime @hasDecl(@TypeOf(io.*), "fileDevice")) {
        if (io.fileDevice(fd)) |device| return StorageDevice.single(device);
        return null;
    }
    return disk_space.storageDeviceOf(fd, confined);
}

/// Disk space still missing for `fd`, using the backend's own metadata when it
/// tracks synthetically opened descriptors.
fn missingOfIo(io: anytype, fd: posix.fd_t, length: u64) ?disk_space.Missing {
    if (comptime @hasDecl(@TypeOf(io.*), "fileStatx")) {
        if (io.fileStatx(fd)) |info| {
            const present = @min(info.size, info.blocks *| 512);
            return .{
                .device = @as(u64, info.dev_major) << 32 | info.dev_minor,
                .bytes = length -| present,
            };
        }
    }
    if (comptime posix.sim != null) return null;
    return disk_space.missing(fd, length);
}

/// Identify a descriptor through the IO backend when no host syscall may be
/// made on it (the whole-daemon simulator). `confinement.run` drains the
/// operation before either borrowed stack buffer leaves this frame.
fn fileIdentityViaIo(io: anytype, fd: posix.fd_t) !Identity {
    if (comptime !@hasDecl(@TypeOf(io.*), "statx")) return error.OperationNotSupported;
    var info: linux.Statx = undefined;
    try confinement.run(.{}, io, .{ .statx = .{ .dir_fd = fd, .path = "", .flags = linux.AT.EMPTY_PATH, .buf = &info } });
    return identityFromStat(info);
}

fn identityFromStat(info: linux.Statx) !Identity {
    if (!info.mask.TYPE or !info.mask.INO) return error.OperationNotSupported;
    if (info.mode & linux.S.IFMT != linux.S.IFREG) return error.SourceNotRegularFile;
    return .{ .device = @as(u64, info.dev_major) << 32 | info.dev_minor, .inode = info.ino };
}

/// `created` tells whether the file was not there before, so that a failure may
/// delete it again.
fn openOrCreate(roots: confinement.Roots, io: anytype, path: []const u8, created: *bool) !fs.File {
    if (roots.entries.len != 0) {
        if (!@hasDecl(@TypeOf(io.*), "openat")) return error.OperationNotSupported;
        return .{ .handle = try confinement.createFile(roots, io, path, created) };
    }
    if (fs.path.dirname(path)) |dirname| try fs.cwd().makePath(dirname);
    if (fs.cwd().createFile(path, .{ .read = true, .exclusive = true })) |file| {
        created.* = true;
        return file;
    } else |err| switch (err) {
        error.PathAlreadyExists => return fs.cwd().createFile(path, .{ .read = true, .truncate = false }),
        else => return err,
    }
}

fn rollbackFile(roots: confinement.Roots, io: anytype, path: []const u8) void {
    if (roots.entries.len == 0) return fs.cwd().deleteFile(path) catch {};
    if (@hasDecl(@TypeOf(io.*), "openat")) confinement.unlink(roots, io, path) catch {};
}

fn isSkipped(priorities: ?[]const FilePriority, index: usize) bool {
    const fp = priorities orelse return false;
    return fp[index] == .do_not_download;
}

/// Fails when the wanted files need more than is free. Where the free space is
/// not known, only the allocation itself can tell.
fn requireSpace(io: anytype, files: []const fs.File, entries: []const Manifest.File, priorities: ?[]const FilePriority, confined: bool) error{NoSpaceLeft}!void {
    var device: ?u64 = null;
    var needed: u64 = 0;
    for (files, entries, 0..) |file, entry, index| {
        if (isSkipped(priorities, index)) continue;
        const missing = missingOfIo(io, file.handle, entry.length) orelse continue;
        // Links can put the files of one torrent on several file systems.
        if (device != missing.device) needed = 0;
        device = missing.device;
        needed +|= missing.bytes;
        if (needed == 0) continue;
        if (confined and @hasDecl(@TypeOf(io.*), "fileStatx")) continue;
        const free = (if (confined) disk_space.availableFd(file.handle) else disk_space.available(entry.full_path)) orelse continue;
        if (needed > free) return error.NoSpaceLeft;
    }
}

/// Failures of `tick` in a row after which a wait gives the backend up. A
/// single one may be over with the next call.
const drain_attempts = 3;

/// Tick `io` until `pending` is 0. A signal that ends the wait is no failure.
/// Returns the error of the backend if operations are still in flight then:
/// their memory and their descriptors remain in use.
fn drain(io: anytype, pending: *const usize) ?anyerror {
    var failures: usize = 0;
    while (pending.* > 0) {
        if (io.tick(1)) |_| {
            failures = 0;
        } else |err| {
            const failure: anyerror = err;
            if (failure == error.SignalInterrupt) continue;
            failures += 1;
            if (failures == drain_attempts and pending.* > 0) return failure;
        }
    }
    return null;
}

/// The caller of `writePiece` or `readPiece` owns the buffer that the
/// operations use, and frees it once the call returns. So there is no return
/// while the backend can still run them.
fn drainPiece(io: anytype, pending: *const usize) void {
    if (drain(io, pending)) |err| std.debug.panic("backend failed with piece operations in flight: {t}", .{err});
}

/// Reference-counted file descriptor set shared between a `PieceStore` and any
/// abandoned async `sync` waits so descriptors close as soon as both the store
/// and the last in-flight operation finish with them.
const FileHandles = struct {
    allocator: std.mem.Allocator,
    files: []fs.File,
    owners: usize = 1,

    fn create(allocator: std.mem.Allocator, files: []const fs.File) !*FileHandles {
        const copy = try allocator.dupe(fs.File, files);
        errdefer allocator.free(copy);
        const self = try allocator.create(FileHandles);
        self.* = .{ .allocator = allocator, .files = copy };
        return self;
    }

    fn retain(self: *FileHandles) void {
        std.debug.assert(self.owners > 0);
        self.owners += 1;
    }

    fn release(self: *FileHandles) void {
        std.debug.assert(self.owners > 0);
        self.owners -= 1;
        if (self.owners != 0) return;
        for (self.files) |file| file.close();
        const allocator = self.allocator;
        allocator.free(self.files);
        allocator.destroy(self);
    }
};

/// What gives one file its length.
const Sizing = struct {
    batch: *Batch,
    completion: io_interface.Completion = .{},
    fd: posix.fd_t,
    length: u64,
    /// Without space, or because the file system reserves none.
    truncate: bool,

    /// On the heap, with `all`: if the backend fails, the operations outlive
    /// the call that waits for them.
    const Batch = struct {
        allocator: std.mem.Allocator,
        all: []Sizing = &.{},
        /// Open descriptors transferred on abandonment so the final callback
        /// closes them instead of leaking them permanently.
        owned_files: []fs.File = &.{},
        pending: usize = 0,
        first_error: ?anyerror = null,
        /// Nobody waits any more. The last operation closes `owned_files` and frees everything.
        abandoned: bool = false,

        fn destroy(self: *Batch) void {
            const allocator = self.allocator;
            if (self.abandoned) {
                for (self.owned_files) |file| file.close();
            }
            allocator.free(self.owned_files);
            allocator.free(self.all);
            allocator.destroy(self);
        }
    };

    fn done(userdata: ?*anyopaque, _: *io_interface.Completion, result: io_interface.Result) io_interface.CallbackAction {
        const self: *Sizing = @ptrCast(@alignCast(userdata.?));
        const batch = self.batch;
        batch.pending -= 1;
        const outcome = switch (result) {
            .fallocate, .truncate => |r| r,
            else => unreachable,
        };
        outcome catch |err| {
            if (err == error.OperationNotSupported and !self.truncate) {
                self.truncate = true;
            } else if (batch.first_error == null) batch.first_error = err;
        };
        if (batch.abandoned and batch.pending == 0) batch.destroy();
        return .disarm;
    }
};

/// Give each file its length, and a wanted one its space. Where the file system
/// reserves no space (`error.OperationNotSupported`: FAT32, some FUSE file
/// systems), all files get only their length. No file becomes shorter.
///
/// Sets `in_flight` if the backend failed and may still run operations on
/// `files`. The caller must then leave them open; the batch closes them once
/// the last operation completes.
fn sizeFiles(
    allocator: std.mem.Allocator,
    io: anytype,
    files: []const fs.File,
    entries: []const Manifest.File,
    priorities: ?[]const FilePriority,
    in_flight: *bool,
) !void {
    const batch = try allocator.create(Sizing.Batch);
    batch.* = .{ .allocator = allocator };
    defer if (!batch.abandoned) batch.destroy();
    batch.all = try allocator.alloc(Sizing, files.len);
    batch.owned_files = try allocator.dupe(fs.File, files);
    const all = batch.all;
    var count: usize = 0;
    for (files, entries, 0..) |file, entry, index| {
        // The kernel refuses to allocate 0 bytes.
        if (entry.length == 0) continue;
        const skipped = isSkipped(priorities, index);
        if (skipped and (try file.stat()).size >= entry.length) continue;
        all[count] = .{ .batch = batch, .fd = file.handle, .length = entry.length, .truncate = skipped };
        count += 1;
    }
    for ([_]bool{ false, true }) |truncate| {
        for (all[0..count]) |*one| {
            if (one.truncate != truncate) continue;
            one.completion = .{};
            const submitted = if (truncate)
                io.truncate(.{ .fd = one.fd, .length = one.length }, &one.completion, one, Sizing.done)
            else
                io.fallocate(.{ .fd = one.fd, .mode = 0, .offset = 0, .len = one.length }, &one.completion, one, Sizing.done);
            submitted catch |err| {
                if (batch.first_error == null) batch.first_error = err;
                break;
            };
            batch.pending += 1;
        }
        // Also after an error: the kernel still holds the completions.
        if (drain(io, &batch.pending)) |err| {
            batch.abandoned = true;
            in_flight.* = true;
            return err;
        }
        if (batch.first_error) |err| return err;
    }
}

/// Tracking state for a multi-file `PieceStore.sync` that's blocking on
/// async fsync completions. Updated from the io_interface callback fired
/// by every fsync CQE; the caller polls `pending` and surfaces
/// `first_error` once all completions have landed.
///
/// On the heap, with `completions`: if the backend fails, the operations
/// outlive the call that waits for them.
const SyncContext = struct {
    allocator: std.mem.Allocator,
    completions: []io_interface.Completion = &.{},
    /// For live `PieceStore.sync`, retains the shared handle set until the
    /// last abandoned completion finishes.
    shared_files: ?*FileHandles = null,
    /// For transient `initPooled` batches, closes descriptors on abandonment.
    owned_files: []fs.File = &.{},
    pending: usize = 0,
    first_error: ?anyerror = null,
    /// Nobody waits any more. The last operation releases descriptors and frees everything.
    abandoned: bool = false,

    fn destroy(self: *SyncContext) void {
        const allocator = self.allocator;
        if (self.shared_files) |shared| {
            shared.release();
        } else if (self.abandoned) {
            for (self.owned_files) |file| file.close();
        }
        allocator.free(self.owned_files);
        allocator.free(self.completions);
        allocator.destroy(self);
    }
};

/// Sets `in_flight` if the backend failed and may still run operations on
/// `files`. The caller must then leave them open; the context releases or
/// closes them once the last operation completes.
fn syncFiles(
    allocator: std.mem.Allocator,
    io: anytype,
    files: []const fs.File,
    shared_files: ?*FileHandles,
    in_flight: *bool,
) !void {
    if (files.len == 0) return;
    const ctx = try allocator.create(SyncContext);
    ctx.* = .{ .allocator = allocator };
    defer if (!ctx.abandoned) ctx.destroy();
    ctx.completions = try allocator.alloc(io_interface.Completion, files.len);
    @memset(ctx.completions, .{});
    if (shared_files == null) {
        ctx.owned_files = try allocator.dupe(fs.File, files);
    }

    var submit_error: ?anyerror = null;
    for (files, ctx.completions) |file, *completion| {
        io.fsync(
            .{ .fd = file.handle, .datasync = true },
            completion,
            ctx,
            syncCompleteCallback,
        ) catch |err| {
            submit_error = err;
            break;
        };
        ctx.pending += 1;
    }

    if (drain(io, &ctx.pending)) |err| {
        if (shared_files) |shared| {
            shared.retain();
            ctx.shared_files = shared;
        }
        ctx.abandoned = true;
        in_flight.* = true;
        return err;
    }
    if (ctx.first_error) |err| return err;
    if (submit_error) |err| return err;
}

fn syncCompleteCallback(
    userdata: ?*anyopaque,
    _: *io_interface.Completion,
    result: io_interface.Result,
) io_interface.CallbackAction {
    const ctx: *SyncContext = @ptrCast(@alignCast(userdata.?));
    std.debug.assert(ctx.pending > 0);
    ctx.pending -= 1;
    switch (result) {
        .fsync => |r| _ = r catch |err| {
            if (ctx.first_error == null) ctx.first_error = err;
        },
        else => unreachable,
    }
    if (ctx.abandoned and ctx.pending == 0) ctx.destroy();
    return .disarm;
}

test "write piece data across multiple files" {
    const input =
        "d4:infod5:filesl" ++ "d6:lengthi3e4:pathl5:alphaee" ++ "d6:lengthi7e4:pathl4:beta5:gammaeee" ++ "4:name4:root" ++ "12:piece lengthi4e" ++ "6:pieces60:abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ12345678ee";

    var tmp = fs.tmpDir(.{});
    defer tmp.cleanup();

    const target_root = try fs.path.join(std.testing.allocator, &.{
        ".zig-cache",
        "tmp",
        &tmp.sub_path,
        "download",
    });
    defer std.testing.allocator.free(target_root);

    const session = try torrent.session.Session.load(std.testing.allocator, input, target_root);
    defer session.deinit(std.testing.allocator);

    var io = backend.initOneshot(std.testing.allocator) catch return error.SkipZigTest;
    defer io.deinit();

    var store = try PieceStore.init(std.testing.allocator, &session, &io);
    defer store.deinit();

    const plan = try @import("verify.zig").planPieceVerification(std.testing.allocator, &session, 0);
    defer plan.deinit(std.testing.allocator);

    try store.writePiece(&io, plan.spans, "spam");
    try store.sync(&io);

    const first = try tmp.dir.readFileAlloc(std.testing.allocator, "download/root/alpha", 16);
    defer std.testing.allocator.free(first);
    const second = try tmp.dir.readFileAlloc(std.testing.allocator, "download/root/beta/gamma", 16);
    defer std.testing.allocator.free(second);

    try std.testing.expectEqualStrings("spa", first);
    try std.testing.expectEqualStrings("m", second[0..1]);
}

test "read piece data across multiple files" {
    const input =
        "d4:infod5:filesl" ++ "d6:lengthi3e4:pathl5:alphaee" ++ "d6:lengthi7e4:pathl4:beta5:gammaeee" ++ "4:name4:root" ++ "12:piece lengthi4e" ++ "6:pieces60:abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ12345678ee";

    var tmp = fs.tmpDir(.{});
    defer tmp.cleanup();

    const target_root = try fs.path.join(std.testing.allocator, &.{
        ".zig-cache",
        "tmp",
        &tmp.sub_path,
        "download",
    });
    defer std.testing.allocator.free(target_root);

    const session = try torrent.session.Session.load(std.testing.allocator, input, target_root);
    defer session.deinit(std.testing.allocator);

    var io = backend.initOneshot(std.testing.allocator) catch return error.SkipZigTest;
    defer io.deinit();

    var store = try PieceStore.init(std.testing.allocator, &session, &io);
    defer store.deinit();

    const plan = try @import("verify.zig").planPieceVerification(std.testing.allocator, &session, 0);
    defer plan.deinit(std.testing.allocator);

    try store.writePiece(&io, plan.spans, "spam");

    var piece_buffer: [4]u8 = undefined;
    try store.readPiece(&io, plan.spans, piece_buffer[0..]);

    try std.testing.expectEqualStrings("spam", &piece_buffer);
}

test "a skipped file is made, too" {
    const input =
        "d4:infod5:filesl" ++ "d6:lengthi3e4:pathl5:alphaee" ++ "d6:lengthi7e4:pathl4:beta5:gammaeee" ++ "4:name4:root" ++ "12:piece lengthi4e" ++ "6:pieces60:abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ12345678ee";

    var tmp = fs.tmpDir(.{});
    defer tmp.cleanup();

    const target_root = try fs.path.join(std.testing.allocator, &.{
        ".zig-cache",
        "tmp",
        &tmp.sub_path,
        "download",
    });
    defer std.testing.allocator.free(target_root);

    const session = try torrent.session.Session.load(std.testing.allocator, input, target_root);
    defer session.deinit(std.testing.allocator);

    var io = backend.initOneshot(std.testing.allocator) catch return error.SkipZigTest;
    defer io.deinit();

    // Skip the first file (alpha)
    const priorities = [_]FilePriority{ .do_not_download, .normal };
    var store = try PieceStore.initWithPriorities(std.testing.allocator, &session, &io, priorities[0..]);
    defer store.deinit();

    try std.testing.expectEqual(@as(u64, 3), (try store.files[0].stat()).size);
    try std.testing.expectEqual(@as(u64, 7), (try store.files[1].stat()).size);
}

/// Keeps no data. Nothing here may take real space.
const FakeDisk = struct {
    results: []const ?anyerror = &.{},
    calls: usize = 0,
    synced: usize = 0,
    truncated: usize = 0,
    truncate_error: ?anyerror = null,
    queue: [4]struct { *io_interface.Completion, ?*anyopaque, io_interface.Callback, io_interface.Result } = undefined,
    queued: usize = 0,
    peak_queued: usize = 0,
    last_fd: posix.fd_t = -1,
    /// Waits that end early, as `RealIO.tick` did on a signal.
    signals: usize = 0,

    pub fn fallocate(self: *FakeDisk, op: io_interface.FallocateOp, c: *io_interface.Completion, ud: ?*anyopaque, cb: io_interface.Callback) !void {
        const err = if (self.calls < self.results.len) self.results[self.calls] else null;
        self.last_fd = op.fd;
        self.calls += 1;
        self.queue[self.queued] = .{ c, ud, cb, .{ .fallocate = if (err) |e| e else {} } };
        self.queued += 1;
        self.peak_queued = @max(self.peak_queued, self.queued);
    }
    pub fn truncate(self: *FakeDisk, _: io_interface.TruncateOp, c: *io_interface.Completion, ud: ?*anyopaque, cb: io_interface.Callback) !void {
        self.truncated += 1;
        self.queue[self.queued] = .{ c, ud, cb, .{ .truncate = if (self.truncate_error) |e| e else {} } };
        self.queued += 1;
    }
    pub fn fsync(self: *FakeDisk, _: io_interface.FsyncOp, c: *io_interface.Completion, ud: ?*anyopaque, cb: io_interface.Callback) !void {
        self.synced += 1;
        self.queue[self.queued] = .{ c, ud, cb, .{ .fsync = {} } };
        self.queued += 1;
    }
    pub fn tick(self: *FakeDisk, _: u32) !void {
        if (self.signals > 0) {
            self.signals -= 1;
            return error.SignalInterrupt;
        }
        self.queued -= 1;
        const c, const ud, const cb, const result = self.queue[self.queued];
        _ = cb(ud, c, result);
    }
};

/// A torrent of two files, of which `root/alpha` was there before.
const DiskTest = struct {
    tmp: fs.TmpDir,
    session: torrent.session.Session,

    fn init(comptime beta_length: []const u8, comptime piece_length: []const u8) !DiskTest {
        const input = "d4:infod5:filesl" ++ "d6:lengthi3e4:pathl5:alphaee" ++ "d6:lengthi" ++ beta_length ++ "e4:pathl4:betaeee" ++
            "4:name4:root" ++ "12:piece lengthi" ++ piece_length ++ "e" ++ "6:pieces20:abcdefghijklmnopqrstee";
        var tmp = fs.tmpDir(.{});
        errdefer tmp.cleanup();
        try tmp.dir.makePath("root");
        try tmp.dir.writeFile(.{ .sub_path = "root/alpha", .data = "old" });
        const root = try fs.path.join(std.testing.allocator, &.{ ".zig-cache", "tmp", &tmp.sub_path });
        defer std.testing.allocator.free(root);
        // This takes the piece count from the lengths, not from `pieces`.
        return .{ .tmp = tmp, .session = try .loadForSeeding(std.testing.allocator, input, root) };
    }
    fn deinit(self: *DiskTest) void {
        self.session.deinit(std.testing.allocator);
        self.tmp.cleanup();
    }
    fn expectAsBefore(self: *DiskTest) !void {
        const alpha = try self.tmp.dir.readFileAlloc(std.testing.allocator, "root/alpha", 16);
        defer std.testing.allocator.free(alpha);
        try std.testing.expectEqualStrings("old", alpha);
        try std.testing.expectError(error.FileNotFound, self.tmp.dir.access("root/beta", .{}));
    }
};

test "a torrent that does not fit is refused before it takes space" {
    // The largest piece. A file of twice this length has more of them than a u32 counts.
    var t: DiskTest = try .init("2305843009213693952", "1073725440");
    defer t.deinit();
    var disk: FakeDisk = .{};
    const Store = PieceStoreOf(FakeDisk);

    try std.testing.expectError(error.NoSpaceLeft, Store.init(std.testing.allocator, &t.session, &disk));
    try std.testing.expectEqual(@as(usize, 0), disk.calls);
    try t.expectAsBefore();

    // The huge file is not wanted at first.
    var store: Store = try .initWithPriorities(std.testing.allocator, &t.session, &disk, &.{ .normal, .do_not_download });
    defer store.deinit();
    try std.testing.expectEqual(@as(usize, 1), disk.calls);
    try std.testing.expectEqual(@as(usize, 1), disk.truncated);
}

test "a failed allocation deletes only the files it created" {
    var t: DiskTest = try .init("5", "16384");
    defer t.deinit();
    const Store = PieceStoreOf(FakeDisk);

    for ([_][2]?anyerror{ .{ null, error.NoSpaceLeft }, .{ error.NoSpaceLeft, null } }) |results| {
        var disk: FakeDisk = .{ .results = &results };
        try std.testing.expectError(error.NoSpaceLeft, Store.init(std.testing.allocator, &t.session, &disk));
        try t.expectAsBefore();
    }

    var disk: FakeDisk = .{ .truncate_error = error.FileTooBig };
    try std.testing.expectError(error.FileTooBig, Store.initWithPriorities(std.testing.allocator, &t.session, &disk, &.{ .normal, .do_not_download }));
    try t.expectAsBefore();
}

test "signals during the wait for the files do not end it" {
    var t: DiskTest = try .init("5", "16384");
    defer t.deinit();
    var disk: FakeDisk = .{ .signals = 2 * drain_attempts };
    var store: PieceStoreOf(FakeDisk) = try .init(std.testing.allocator, &t.session, &disk);
    defer store.deinit();
    try std.testing.expectEqual(0, disk.signals);

    disk.signals = 2 * drain_attempts;
    try store.sync(&disk);
    try std.testing.expectEqual(0, disk.signals);
    try std.testing.expectEqual(2, disk.synced);
}

test "pooled storage prepares one batch at a time and leaves no descriptors open" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var t: DiskTest = try .init("5", "16384");
    defer t.deinit();
    var disk: FakeDisk = .{};
    const Store = PieceStoreOf(FakeDisk);

    var store = try Store.initPooled(std.testing.allocator, &t.session, &disk, null, true, 1);
    defer store.deinit();
    try std.testing.expectEqual(@as(usize, 0), store.files.len);
    try std.testing.expectEqual(@as(usize, 2), disk.calls);
    try std.testing.expectEqual(@as(usize, 2), disk.synced);
    try std.testing.expectEqual(@as(usize, 1), disk.peak_queued);
    try std.testing.expectError(error.BadFileDescriptor, posix.fstat(disk.last_fd));
    try std.testing.expect(posix.takePageDrop(disk.last_fd));
    for (store.identities, t.session.manifest.files) |identity, entry| {
        const file = try fs.cwd().openFile(entry.full_path, .{});
        defer file.close();
        try std.testing.expectEqual(try fileIdentity(file.handle), identity);
    }
    try std.testing.expectEqual(@as(usize, 2), store.identities.len);
    try std.testing.expect(store.identities[0].inode != store.identities[1].inode);
}

test "pooled storage removes files from earlier batches after a failed start" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var t: DiskTest = try .init("5", "16384");
    defer t.deinit();
    const Store = PieceStoreOf(FakeDisk);

    const failure = &[_]?anyerror{ null, error.NoSpaceLeft };
    var disk: FakeDisk = .{ .results = failure };
    try std.testing.expectError(error.NoSpaceLeft, Store.initPooled(std.testing.allocator, &t.session, &disk, null, false, 1));
    try std.testing.expectError(error.BadFileDescriptor, posix.fstat(disk.last_fd));
    try t.expectAsBefore();

    try t.tmp.dir.deleteFile("root/alpha");
    disk = .{ .results = failure };
    try std.testing.expectError(error.NoSpaceLeft, Store.initPooled(std.testing.allocator, &t.session, &disk, null, false, 1));
    try std.testing.expectError(error.FileNotFound, t.tmp.dir.access("root/alpha", .{}));
    try std.testing.expectError(error.FileNotFound, t.tmp.dir.access("root/beta", .{}));
}

test "a torrent with an empty file can be stored" {
    var t: DiskTest = try .init("0", "16384");
    defer t.deinit();
    var io = backend.initOneshot(std.testing.allocator) catch return error.SkipZigTest;
    defer io.deinit();

    var store: PieceStore = try .init(std.testing.allocator, &t.session, &io);
    store.deinit();
    store = try .initWithPriorities(std.testing.allocator, &t.session, &io, &.{ .normal, .do_not_download });
    defer store.deinit();
}

test "a skipped file has its length, takes no space, and keeps what it has" {
    var t: DiskTest = try .init("8388608", "16384");
    defer t.deinit();
    var io = backend.initOneshot(std.testing.allocator) catch return error.SkipZigTest;
    defer io.deinit();
    const space_of = struct {
        fn call(store: *const PieceStore) u64 {
            return disk_space.missing(store.files[1].handle, 8388608).?.bytes;
        }
    }.call;
    const skipped = [_]FilePriority{ .normal, .do_not_download };

    var store: PieceStore = try .initWithPriorities(std.testing.allocator, &t.session, &io, &skipped);
    try std.testing.expectEqual(@as(u64, 8388608), (try store.files[1].stat()).size);
    if (space_of(&store) == 0) {
        store.deinit();
        return error.SkipZigTest; // No sparse files here.
    }
    try std.testing.expect(space_of(&store) >= 8388608 - 65536);
    const span = [_]torrent.layout.Layout.Span{.{ .file_index = 1, .file_offset = 4096, .piece_offset = 0, .torrent_offset = 0, .length = 4 }};
    try store.writePiece(&io, &span, "spam");
    store.deinit();

    // Wanted at the next start: the space is taken and the data stays.
    store = try .init(std.testing.allocator, &t.session, &io);
    try std.testing.expectEqual(@as(u64, 0), space_of(&store));
    store.deinit();

    // Skipped again: a longer file does not become shorter, and nothing is lost.
    try t.tmp.dir.writeFile(.{ .sub_path = "root/alpha", .data = "longer" });
    store = try .initWithPriorities(std.testing.allocator, &t.session, &io, &.{ .do_not_download, .do_not_download });
    defer store.deinit();
    try std.testing.expectEqual(@as(u64, 6), (try store.files[0].stat()).size);
    var back: [4]u8 = undefined;
    try store.readPiece(&io, &span, &back);
    try std.testing.expectEqualStrings("spam", &back);
}
