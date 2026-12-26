//! Piece reads and writes for torrents attached to the event loop. All of
//! them go through `DiskOpOf`, which finishes short transfers, retries
//! errors that may pass, and stops the one torrent whose disk is broken.

const std = @import("std");
const posix = @import("posix_compat");
const log = @import("../logging.zig").scoped(.disk_io);
const storage = @import("../storage/root.zig");
const LayoutSpan = @import("../torrent/layout.zig").Layout.Span;
const io_interface = @import("io_interface.zig");
const disk_failure = @import("disk_failure.zig");
const Failure = disk_failure.Failure;
const file_space = @import("file_space.zig");
const types = @import("types.zig");
const TorrentId = types.TorrentId;
const peer_policy = @import("peer_policy.zig");

/// One span of a piece. Heap-allocated because the completion must stay in
/// place until the kernel is done; frees itself when the span is finished.
pub fn DiskOpOf(comptime EL: type) type {
    return struct {
        const Self = @This();

        pub const Data = union(enum) { read: []u8, write: []const u8 };

        completion: io_interface.Completion = .{},
        el: *EL,
        torrent_id: TorrentId,
        piece_index: u32,
        file_index: u32,
        fd: posix.fd_t,
        /// See `WriteOp`.
        may_lack_space: bool = false,
        /// `offset` and `data` advance as the span is transferred.
        offset: u64,
        data: Data,
        /// The `PendingWrite.write_id` or `PendingPieceRead.read_id` that
        /// owns the buffer.
        owner_id: u32,
        /// Called once, after the op has freed itself.
        on_done: *const fn (el: *EL, owner_id: u32, ok: bool) void,
        retries: u8 = 0,

        pub fn submit(self: *Self) void {
            // A failed submission can leave the completion marked in flight.
            self.completion = .{};
            const result = switch (self.data) {
                .read => |buf| self.el.data_files.submit(
                    &self.el.io,
                    .{ .read = .{ .fd = self.fd, .buf = buf, .offset = self.offset } },
                    &self.completion,
                    self,
                    onCompletion,
                ),
                .write => |buf| self.el.data_files.submit(
                    &self.el.io,
                    .{ .write = .{ .fd = self.fd, .buf = buf, .offset = self.offset, .may_lack_space = self.may_lack_space } },
                    &self.completion,
                    self,
                    onCompletion,
                ),
            };
            result catch |err| self.onError(err);
        }

        fn onCompletion(
            userdata: ?*anyopaque,
            _: *io_interface.Completion,
            result: io_interface.Result,
        ) io_interface.CallbackAction {
            const self: *Self = @ptrCast(@alignCast(userdata.?));
            switch (result) {
                .timeout => if (self.mayRetry()) self.submit() else self.finish(false),
                .read, .write => |r| if (r) |n| self.onTransferred(n) else |err| self.onError(err),
                else => unreachable,
            }
            return .disarm;
        }

        fn onTransferred(self: *Self, n: usize) void {
            if (n == 0) return self.onError(switch (self.data) {
                .read => error.UnexpectedEndOfFile,
                .write => error.InputOutput,
            });
            self.offset += n;
            const remaining = switch (self.data) {
                inline else => |*buf| blk: {
                    buf.* = buf.*[n..];
                    break :blk buf.len;
                },
            };
            if (remaining == 0) return self.finish(true);
            // Unlike a retry, this goes on while the daemon shuts down.
            if (self.isWanted()) self.submit() else self.finish(false);
        }

        /// False once the torrent was removed or has failed.
        fn isWanted(self: *Self) bool {
            const tc = self.el.getTorrentContext(self.torrent_id) orelse return false;
            return tc.disk.failure == null;
        }

        fn mayRetry(self: *Self) bool {
            return self.isWanted() and !self.el.draining;
        }

        fn onError(self: *Self, err: anyerror) void {
            if (!self.mayRetry()) return self.finish(false);
            if (disk_failure.classify(err) == .busy) {
                log.warn("giving up on piece I/O", .{
                    .torrent_id = self.torrent_id,
                    .operation = self.data,
                    .piece = self.piece_index,
                    .reason = err,
                });
                return self.finish(false);
            }

            if (disk_failure.retryDelayNs(err, self.retries)) |delay_ns| {
                const tc = self.el.getTorrentContext(self.torrent_id).?;
                if (self.retries == 0) {
                    if (tc.disk.retrying == 0) log.warn("piece I/O failed, retrying", .{
                        .torrent_id = self.torrent_id,
                        .operation = self.data,
                        .piece = self.piece_index,
                        .reason = err,
                    });
                    tc.disk.retrying += 1;
                }
                self.retries += 1;
                self.completion = .{};
                self.el.io.timeout(.{ .ns = delay_ns }, &self.completion, self, onCompletion) catch |timer_err| {
                    log.warn("cannot schedule disk retry", .{ .torrent_id = self.torrent_id, .reason = timer_err });
                    self.finish(false);
                };
                return;
            }

            if (err == error.UnexpectedEndOfFile and self.data == .read) {
                const tc = self.el.getTorrentContext(self.torrent_id).?;
                if (tc.unchecked) |unchecked| if (unchecked.pieces.has(self.piece_index)) {
                    unchecked.markWrong(self.piece_index);
                    return self.finish(false);
                };
            }

            failTorrent(self.el, self.torrent_id, .{
                .operation = switch (self.data) {
                    .read => .read,
                    .write => .write,
                },
                .err = err,
                .file_index = self.file_index,
                .piece_index = self.piece_index,
                .retries = self.retries,
            });
            self.finish(false);
        }

        fn finish(self: *Self, ok: bool) void {
            const el = self.el;
            const owner_id = self.owner_id;
            const on_done = self.on_done;
            if (self.retries > 0) {
                if (el.getTorrentContext(self.torrent_id)) |tc| tc.disk.retrying -= 1;
            }
            el.allocator.destroy(self);
            on_done(el, owner_id, ok);
        }
    };
}

/// Record the error that stops `torrent_id`. Safe from any event-loop
/// callback: it only sets a flag. The torrent takes on no more disk work,
/// and the owning session disconnects its peers on the next main-loop pass
/// (`TorrentSession.checkDiskFailure`).
pub fn failTorrent(el: anytype, torrent_id: TorrentId, failure: Failure) void {
    const tc = el.getTorrentContext(torrent_id) orelse return;
    if (tc.disk.failure != null) return;
    tc.disk.failure = failure;
}

/// Write a verified piece to disk, then mark it complete or, if that fails,
/// release it. Takes ownership of `buf`, which must come from `el.allocator`.
pub fn startPieceWrite(
    el: anytype,
    torrent_id: TorrentId,
    piece_index: u32,
    slot: u16,
    buf: []u8,
) void {
    const EL = @TypeOf(el.*);
    const tc = el.getTorrentContext(torrent_id) orelse return el.allocator.free(buf);
    const sess = tc.session orelse return el.allocator.free(buf);

    // A recheck may forget that a piece has arrived. The first write counts.
    const key = EL.PendingWriteKey{ .piece_index = piece_index, .torrent_id = torrent_id };
    if (el.getPendingWrite(key) != null) return el.allocator.free(buf);

    if (tc.disk.failure != null) return abandonPiece(el, torrent_id, piece_index, buf);

    var span_scratch: [8]LayoutSpan = undefined;
    const plan = storage.verify.planPieceSpansWithScratch(el.allocator, sess, piece_index, &span_scratch) catch
        return abandonPiece(el, torrent_id, piece_index, buf);
    defer plan.deinit(el.allocator);

    // Every file is open, also a skipped one, because it may share a piece
    // with a wanted one. A piece that cannot be stored in full must not count
    // as ours, and would only be downloaded over and over.
    for (plan.spans) |span| {
        if (tc.shared_fds[span.file_index] != -1) continue;
        failTorrent(el, torrent_id, .{
            .operation = .write,
            .err = error.FileNotOpen,
            .file_index = span.file_index,
            .piece_index = piece_index,
        });
        return abandonPiece(el, torrent_id, piece_index, buf);
    }

    // The extra span held here keeps the entry alive until every span has
    // been submitted, even if some fail at once.
    const write_id = el.createPendingWrite(key, .{
        .write_id = 0,
        .piece_index = piece_index,
        .torrent_id = torrent_id,
        .slot = slot,
        .buf = buf,
        .spans_remaining = 1,
    }) catch return abandonPiece(el, torrent_id, piece_index, buf);

    var ok = true;
    for (plan.spans) |span| {
        const op = el.allocator.create(DiskOpOf(EL)) catch {
            log.warn("out of memory writing piece", .{ .torrent_id = torrent_id, .piece = piece_index });
            ok = false;
            break;
        };
        op.* = .{
            .el = el,
            .torrent_id = torrent_id,
            .piece_index = piece_index,
            .file_index = span.file_index,
            .fd = tc.shared_fds[span.file_index],
            .may_lack_space = file_space.mayLackSpace(tc.file_space, span.file_index),
            .offset = span.file_offset,
            .data = .{ .write = buf[span.piece_offset..][0..span.length] },
            .owner_id = write_id,
            .on_done = WriteSpanDone(EL).call,
        };
        el.getPendingWriteById(write_id).?.spans_remaining += 1;
        op.submit();
    }
    finishWriteSpan(el, write_id, ok);
}

fn abandonPiece(el: anytype, torrent_id: TorrentId, piece_index: u32, buf: []u8) void {
    peer_policy.releaseArrived(el, torrent_id, piece_index);
    el.allocator.free(buf);
}

fn WriteSpanDone(comptime EL: type) type {
    return struct {
        fn call(el: *EL, write_id: u32, ok: bool) void {
            finishWriteSpan(el, write_id, ok);
        }
    };
}

fn finishWriteSpan(el: anytype, write_id: u32, ok: bool) void {
    const pending = el.getPendingWriteById(write_id) orelse return;
    // Other spans may still read from the buffer, so a failure is only
    // acted on when the last one is done.
    if (!ok) pending.write_failed = true;
    pending.spans_remaining -= 1;
    if (pending.spans_remaining > 0) return;

    const done = el.removePendingWriteById(write_id).?;
    defer el.allocator.free(done.buf);
    // The torrent may have been removed while the write was in flight.
    const tc = el.getTorrentContext(done.torrent_id) orelse return;
    const pt = tc.piece_tracker orelse return;
    if (done.write_failed) return peer_policy.releaseArrived(el, done.torrent_id, done.piece_index);

    const sess = tc.session orelse return;
    if (done.piece_index >= sess.pieceCount()) return;
    const piece_length = sess.layout.pieceSize(done.piece_index) catch 0;
    // A recheck may have found the piece in the meantime.
    if (!pt.completePiece(done.piece_index, piece_length)) return;

    // The page cache holds the piece until the next `submitTorrentSync`;
    // only then may the resume DB say that we have it.
    el.markPieceAwaitingDurability(done.torrent_id, done.piece_index) catch |err| log.warn("durability tracking failed", .{ .piece = done.piece_index, .torrent_id = done.torrent_id, .reason = err });
    peer_policy.onPieceVerifiedAndPersisted(el, done.torrent_id, done.piece_index);
}
