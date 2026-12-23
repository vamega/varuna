const std = @import("std");
const posix = @import("posix_compat");
const log = std.log.scoped(.event_loop);
const storage = @import("../storage/root.zig");
const EventLoop = @import("event_loop.zig").EventLoop;
const buffer_pools = @import("buffer_pools.zig");
const PieceBuffer = buffer_pools.PieceBuffer;
const VectoredSendState = buffer_pools.VectoredSendState;
const LayoutSpan = @import("../torrent/layout.zig").Layout.Span;
const utp_handler = @import("utp_handler.zig");
const io_interface = @import("io_interface.zig");

// ── Piece upload (seed mode) ─────────────────────────

fn nextSeedReadId(self: anytype) u32 {
    const read_id = self.next_seed_read_id;
    self.next_seed_read_id +%= 1;
    if (self.next_seed_read_id == 0) self.next_seed_read_id = 1;
    return read_id;
}

fn findPendingSeedReadIndex(items: anytype, read_id: u32) ?usize {
    for (items, 0..) |pr, i| {
        if (pr.read_id == read_id) return i;
    }
    return null;
}

/// Per-span read tracking for seed disk reads on the io_interface
/// backend. Heap-allocated; one per submitted span, freed by
/// `seedReadComplete`. Carries the (read_id, span_index) that the legacy
/// path packed into `user_data.context` so the callback can find the
/// owning PendingPieceRead.
fn SeedReadOpOf(comptime EL: type) type {
    return struct {
        completion: io_interface.Completion = .{},
        el: *EL,
        read_id: u32,
        span_index: usize,
    };
}

fn seedReadCompleteFor(comptime EL: type) io_interface.Callback {
    return struct {
        fn cb(
            userdata: ?*anyopaque,
            _: *io_interface.Completion,
            result: io_interface.Result,
        ) io_interface.CallbackAction {
            const SeedReadOp = SeedReadOpOf(EL);
            const op: *SeedReadOp = @ptrCast(@alignCast(userdata.?));
            const res: i32 = switch (result) {
                .read => |r| if (r) |n|
                    std.math.cast(i32, n) orelse std.math.maxInt(i32)
                else |_|
                    -1,
                else => -1,
            };
            const el = op.el;
            const read_id = op.read_id;
            const span_index = op.span_index;
            el.allocator.destroy(op);
            handleSeedReadResult(el, read_id, span_index, res);
            return .disarm;
        }
    }.cb;
}

fn queuePieceBlockResponse(
    self: anytype,
    slot: u16,
    piece_index: u32,
    block_offset: u32,
    block_length: u32,
    piece_buffer: *PieceBuffer,
) !void {
    const start: usize = @intCast(block_offset);
    const len: usize = @intCast(block_length);
    if (start + len > piece_buffer.buf.len) return error.InvalidBlockRange;

    try self.queued_responses.append(self.allocator, .{
        .slot = slot,
        .piece_index = piece_index,
        .block_offset = block_offset,
        .block_length = block_length,
        .piece_buffer = piece_buffer,
    });
}

fn deferCachedPieceBuffer(self: anytype, piece_buffer: *PieceBuffer) void {
    self.deferred_piece_buffers.append(self.allocator, .{
        .piece_buffer = piece_buffer,
    }) catch {
        // Keep the old buffer alive if we can't queue it for deferred release.
        // This avoids invalidating queued response slices before the next flush.
    };
}

fn releaseDeferredPieceBuffers(self: anytype) void {
    for (self.deferred_piece_buffers.items) |piece_buf| {
        self.releasePieceBuffer(piece_buf.piece_buffer);
    }
    self.deferred_piece_buffers.clearRetainingCapacity();
}

fn createPlaintextBatchSendState(
    self: anytype,
    batch: anytype,
) !*VectoredSendState {
    const state = try self.acquireVectoredSendState(batch.len);
    const headers = state.headers;
    const iovecs = state.iovecs;
    const piece_buffers = state.piece_buffers;
    var retained: usize = 0;
    errdefer {
        for (piece_buffers[0..retained]) |piece_buffer| {
            self.releasePieceBuffer(piece_buffer);
        }
        self.vectored_send_pool.release(self.allocator, state);
    }

    for (batch, 0..) |resp, idx| {
        const header = &headers[idx];
        const block_len: usize = @intCast(resp.block_length);
        const start: usize = @intCast(resp.block_offset);
        const block_data = resp.piece_buffer.buf[start .. start + block_len];
        const msg_len: u32 = 1 + 8 + resp.block_length;

        std.mem.writeInt(u32, header[0..4], msg_len, .big);
        header[4] = 7;
        std.mem.writeInt(u32, header[5..9], resp.piece_index, .big);
        std.mem.writeInt(u32, header[9..13], resp.block_offset, .big);

        iovecs[idx * 2] = .{
            .base = @ptrCast(header),
            .len = header.len,
        };
        iovecs[idx * 2 + 1] = .{
            .base = block_data.ptr,
            .len = block_data.len,
        };

        self.retainPieceBuffer(resp.piece_buffer);
        piece_buffers[idx] = resp.piece_buffer;
        retained += 1;
    }

    state.* = .{
        .backing = state.backing,
        .backing_capacity = state.backing_capacity,
        .pool_class = state.pool_class,
        .headers = headers,
        .iovecs = iovecs,
        .msg = .{
            .name = null,
            .namelen = 0,
            .iov = iovecs.ptr,
            .iovlen = @intCast(iovecs.len),
            .control = null,
            .controllen = 0,
            .flags = 0,
        },
        .piece_buffers = piece_buffers,
        .iov_index = 0,
    };
    return state;
}

fn submitPlaintextPieceBatch(self: anytype, slot: u16, batch: anytype) bool {
    _ = &self.peers[slot]; // ensure slot is valid
    const state = createPlaintextBatchSendState(self, batch) catch return false;

    const send_id = self.nextSendId();
    const ps = self.trackPendingSendVectored(slot, send_id, state) catch return false;

    self.submitPendingSend(ps) catch {
        self.freeOnePendingSend(slot, send_id);
        return false;
    };
    return true;
}

fn submitCopiedPieceBatch(self: anytype, slot: u16, batch: anytype) bool {
    const peer = &self.peers[slot];

    var total_len: usize = 0;
    for (batch) |resp| {
        total_len += 4 + 1 + 8 + @as(usize, resp.block_length);
    }

    const send_buf = self.allocator.alloc(u8, total_len) catch return false;

    var offset: usize = 0;
    for (batch) |resp| {
        const msg_len: u32 = 1 + 8 + resp.block_length;
        std.mem.writeInt(u32, send_buf[offset..][0..4], msg_len, .big);
        send_buf[offset + 4] = 7;
        std.mem.writeInt(u32, send_buf[offset + 5 ..][0..4], resp.piece_index, .big);
        std.mem.writeInt(u32, send_buf[offset + 9 ..][0..4], resp.block_offset, .big);
        const start: usize = @intCast(resp.block_offset);
        const len: usize = @intCast(resp.block_length);
        @memcpy(send_buf[offset + 13 ..][0..len], resp.piece_buffer.buf[start .. start + len]);
        offset += 13 + len;
    }

    peer.crypto.encryptBuf(send_buf);

    const send_id = self.nextSendId();
    const ps = self.trackPendingSendOwned(slot, send_id, send_buf) catch {
        self.allocator.free(send_buf);
        return false;
    };

    self.submitPendingSend(ps) catch {
        self.freeOnePendingSend(slot, send_id);
        return false;
    };
    return true;
}

/// Send piece block responses over uTP. Serializes each block as a framed
/// PIECE message and routes it through the uTP byte stream.
fn submitUtpPieceBatch(self: anytype, slot: u16, batch: anytype) bool {
    for (batch) |resp| {
        const block_len: usize = @intCast(resp.block_length);
        const start: usize = @intCast(resp.block_offset);
        const block_data = resp.piece_buffer.buf[start .. start + block_len];

        // Build PIECE message payload: index(4) + begin(4) + block data
        const payload_len = 8 + block_len;
        const send_buf = self.allocator.alloc(u8, payload_len) catch return false;
        defer self.allocator.free(send_buf);

        std.mem.writeInt(u32, send_buf[0..4], resp.piece_index, .big);
        std.mem.writeInt(u32, send_buf[4..8], resp.block_offset, .big);
        @memcpy(send_buf[8..][0..block_len], block_data);

        // Message ID 7 = piece
        utp_handler.utpSendMessage(self, slot, 7, send_buf) catch return false;
    }
    return true;
}

pub fn servePieceRequest(self: anytype, slot: u16, payload: []const u8) void {
    const piece_index = std.mem.readInt(u32, payload[0..4], .big);
    const block_offset = std.mem.readInt(u32, payload[4..8], .big);
    const block_length = std.mem.readInt(u32, payload[8..12], .big);

    const peer = &self.peers[slot];

    // Check upload rate limit -- drop request if throttled
    if (self.isUploadThrottled(peer.torrent_id)) return;

    const tc = self.getTorrentContext(peer.torrent_id) orelse return;
    const sess = tc.session orelse return;

    // Validate
    // Use per-torrent complete_pieces, falling back to global
    const cp = tc.complete_pieces orelse self.complete_pieces orelse return;
    if (!cp.has(piece_index)) return;
    const piece_size = sess.layout.pieceSize(piece_index) catch return;
    // Reject unreasonably large blocks (standard is 16 KiB, cap at 128 KiB)
    if (block_length > 128 * 1024) return;
    // Use u64 arithmetic to prevent u32 overflow in offset+length check
    if (@as(u64, block_offset) + @as(u64, block_length) > piece_size) return;

    // If piece is cached, queue for batched send (flushed after CQE dispatch)
    if (self.cached_piece_index != null and self.cached_piece_index.? == piece_index) {
        if (self.cached_piece_buffer) |cached_piece| {
            queuePieceBlockResponse(self, slot, piece_index, block_offset, block_length, cached_piece) catch |err| {
                log.warn("queue cached piece response: {s}", .{@errorName(err)});
            };
            return;
        }
    }

    // Submit async backend reads for all spans (no blocking).
    //
    // Use planPieceSpans rather than planPieceVerificationWithScratch:
    // serving a piece doesn't need the expected hash, and seed-mode sessions
    // have called Session.freePieces() to drop the v1 hash table. Reading
    // pieceHash here would fail with error.PiecesNotLoaded for every REQUEST.
    //
    // The piece_index has already been validated against complete_pieces and
    // pieceSize above, so planPieceSpans can really only fail here on OOM
    // (heap path) — InvalidPieceIndex would mean state corruption. Both are
    // unexpected; surface them via log + drop the peer connection rather
    // than silently no-op'ing the REQUEST (which would leave the peer
    // waiting for a PIECE that never arrives, the original freePieces bug).
    var span_scratch: [8]LayoutSpan = undefined;
    const plan = storage.verify.planPieceSpansWithScratch(self.allocator, sess, piece_index, span_scratch[0..]) catch |err| {
        log.warn("seed: planPieceSpans piece={d} torrent={d} slot={d} err={s}; dropping peer", .{
            piece_index, peer.torrent_id, slot, @errorName(err),
        });
        self.removePeer(slot);
        return;
    };
    defer plan.deinit(self.allocator);

    if (plan.spans.len == 0) {
        // pieceSpanCount returning 0 for an in-bounds piece is a layout
        // invariant violation — every piece must touch at least one file.
        // Surface this and drop the peer.
        log.warn("seed: planPieceSpans yielded 0 spans piece={d} torrent={d} slot={d}; dropping peer", .{
            piece_index, peer.torrent_id, slot,
        });
        self.removePeer(slot);
        return;
    }

    const piece_buffer = self.createPieceBuffer(piece_size) catch |err| {
        // Buffer pool exhausted / OOM: log so this isn't invisible during
        // a seed-side stall investigation. Still recoverable (peer will
        // re-REQUEST); don't drop the connection for a transient pool miss.
        log.warn("seed: createPieceBuffer piece={d} size={d} err={s}", .{
            piece_index, piece_size, @errorName(err),
        });
        return;
    };
    const expected_read_lengths = self.allocator.alloc(u32, plan.spans.len) catch |err| {
        log.warn("seed: expected read lengths alloc piece={d} spans={d} err={s}", .{
            piece_index, plan.spans.len, @errorName(err),
        });
        self.releasePieceBuffer(piece_buffer);
        return;
    };
    const read_id = nextSeedReadId(self);

    self.pending_reads.append(self.allocator, .{
        .read_id = read_id,
        .slot = slot,
        .piece_index = piece_index,
        .block_offset = block_offset,
        .block_length = block_length,
        .piece_buffer = piece_buffer,
        .reads_remaining = 0,
        .submitted_span_count = 0,
        .expected_read_lengths = expected_read_lengths,
    }) catch |err| {
        log.warn("seed: pending_reads.append err={s}; releasing buffer", .{@errorName(err)});
        self.allocator.free(expected_read_lengths);
        self.releasePieceBuffer(piece_buffer);
        return;
    };

    const pending_index = self.pending_reads.items.len - 1;
    var submitted_reads: usize = 0;
    const EL = @TypeOf(self.*);
    const SeedReadOp = SeedReadOpOf(EL);

    // Submit one backend read per span (all non-blocking) via the
    // io_interface backend. Each span's SeedReadOp lives on the heap and
    // carries (read_id, span_index) so the callback can locate the
    // owning PendingPieceRead.
    for (plan.spans) |span| {
        const target = piece_buffer.buf[span.piece_offset .. span.piece_offset + span.length];
        const op = self.allocator.create(SeedReadOp) catch |err| {
            log.warn("seed read op alloc for piece {d}: {s}", .{ piece_index, @errorName(err) });
            continue;
        };
        const submitted_index = submitted_reads;
        op.* = .{ .el = self, .read_id = read_id, .span_index = submitted_index };
        self.io.read(
            .{ .fd = tc.shared_fds[span.file_index], .buf = target, .offset = span.file_offset },
            &op.completion,
            op,
            seedReadCompleteFor(EL),
        ) catch |err| {
            log.warn("disk read submit for piece {d}: {s}", .{ piece_index, @errorName(err) });
            self.allocator.destroy(op);
            continue;
        };
        self.pending_reads.items[pending_index].expected_read_lengths[submitted_index] = @intCast(span.length);
        submitted_reads += 1;
    }

    if (submitted_reads == 0) {
        _ = self.pending_reads.pop();
        self.allocator.free(expected_read_lengths);
        self.releasePieceBuffer(piece_buffer);
        return;
    }

    self.pending_reads.items[pending_index].reads_remaining = submitted_reads;
    self.pending_reads.items[pending_index].submitted_span_count = submitted_reads;
}

fn destroyFailedPendingSeedRead(self: anytype, idx: usize, pending: anytype) void {
    self.allocator.free(pending.expected_read_lengths);
    self.releasePieceBuffer(pending.piece_buffer);
    _ = self.pending_reads.swapRemove(idx);
}

fn markPendingSeedReadFailed(self: anytype, idx: usize, pending_in: anytype) void {
    var pending = pending_in;
    pending.read_failed = true;
    if (pending.reads_remaining > 0) {
        pending.reads_remaining -= 1;
    }
    if (pending.reads_remaining > 0) {
        self.pending_reads.items[idx] = pending;
        return;
    }
    destroyFailedPendingSeedRead(self, idx, pending);
}

fn handleSeedReadResult(self: anytype, read_id: u32, span_index: usize, res: i32) void {
    const idx = findPendingSeedReadIndex(self.pending_reads.items, read_id) orelse return;
    var pending = self.pending_reads.items[idx];
    if (span_index >= pending.submitted_span_count) {
        markPendingSeedReadFailed(self, idx, pending);
        return;
    }

    if (res <= 0) {
        markPendingSeedReadFailed(self, idx, pending);
        return;
    }

    const expected_len = pending.expected_read_lengths[span_index];
    const actual_len: u32 = @intCast(res);
    if (actual_len != expected_len) {
        markPendingSeedReadFailed(self, idx, pending);
        return;
    }

    pending.reads_remaining -= 1;
    if (pending.read_failed) {
        if (pending.reads_remaining > 0) {
            self.pending_reads.items[idx] = pending;
            return;
        }
        destroyFailedPendingSeedRead(self, idx, pending);
        return;
    }
    if (pending.reads_remaining > 0) {
        self.pending_reads.items[idx] = pending;
        return;
    }

    // All spans read -- remove from pending list before queueing/sending.
    _ = self.pending_reads.swapRemove(idx);
    self.allocator.free(pending.expected_read_lengths);

    // Update cache
    if (self.cached_piece_buffer) |old| {
        deferCachedPieceBuffer(self, old);
    }
    self.cached_piece_buffer = pending.piece_buffer;
    self.cached_piece_index = pending.piece_index;

    // Queue for batched send (flushed after CQE dispatch)
    queuePieceBlockResponse(
        self,
        pending.slot,
        pending.piece_index,
        pending.block_offset,
        pending.block_length,
        pending.piece_buffer,
    ) catch {
        // Fallback: send individually
        sendPieceBlock(self, pending.slot, pending.piece_index, pending.block_offset, pending.block_length, pending.piece_buffer);
    };
}

/// Handle a CANCEL message: remove matching queued response so we don't
/// waste bandwidth sending a block the peer no longer wants.
pub fn cancelQueuedResponse(self: anytype, slot: u16, payload: []const u8) void {
    const piece_index = std.mem.readInt(u32, payload[0..4], .big);
    const block_offset = std.mem.readInt(u32, payload[4..8], .big);
    const block_length = std.mem.readInt(u32, payload[8..12], .big);

    var i: usize = 0;
    while (i < self.queued_responses.items.len) {
        const r = self.queued_responses.items[i];
        if (r.slot == slot and r.piece_index == piece_index and
            r.block_offset == block_offset and r.block_length == block_length)
        {
            _ = self.queued_responses.swapRemove(i);
            // Don't increment i -- swapRemove moved the last element here
        } else {
            i += 1;
        }
    }
}

/// Flush all queued piece block responses, batching by peer slot.
/// All blocks for a given peer are concatenated into one send buffer.
pub fn flushQueuedResponses(self: anytype) void {
    const QueuedBlockResponse = @TypeOf(self.*).QueuedBlockResponse;

    if (self.queued_responses.items.len == 0) {
        releaseDeferredPieceBuffers(self);
        return;
    }

    // Process all queued responses, grouping by slot.
    // Since most responses in a tick are for the same peer, we use a simple
    // approach: sort by slot, then batch consecutive entries.
    const items = self.queued_responses.items;

    // Sort by slot for grouping
    std.mem.sort(QueuedBlockResponse, items, {}, struct {
        fn lessThan(_: void, a: QueuedBlockResponse, b: QueuedBlockResponse) bool {
            return a.slot < b.slot;
        }
    }.lessThan);

    var i: usize = 0;
    while (i < items.len) {
        const current_slot = items[i].slot;

        // Find end of this peer's batch
        var j = i + 1;
        while (j < items.len and items[j].slot == current_slot) j += 1;
        const batch = items[i..j];
        const peer = &self.peers[current_slot];

        // Skip if peer disconnected between queueing and flushing
        if (peer.state == .free or peer.state == .disconnecting) {
            i = j;
            continue;
        }

        var total_len: usize = 0;
        var total_uploaded: u64 = 0;
        for (batch) |resp| {
            total_len += 4 + 1 + 8 + @as(usize, resp.block_length);
            total_uploaded += resp.block_length;
        }

        var submitted = false;

        // uTP peers: route through the uTP byte stream instead of io_uring send.
        if (peer.transport == .utp) {
            submitted = submitUtpPieceBatch(self, current_slot, batch);
        } else {
            if (!peer.crypto.isEncrypted()) {
                submitted = submitPlaintextPieceBatch(self, current_slot, batch);
            }
            if (!submitted) {
                submitted = submitCopiedPieceBatch(self, current_slot, batch);
            }
        }

        if (submitted) {
            _ = self.consumeUploadTokens(peer.torrent_id, total_uploaded);
            peer.bytes_uploaded_to += total_uploaded;
            self.accountTorrentBytes(peer.torrent_id, 0, total_uploaded);
            i = j;
            continue;
        }

        for (batch) |resp| {
            sendPieceBlock(self, resp.slot, resp.piece_index, resp.block_offset, resp.block_length, resp.piece_buffer);
        }

        i = j;
    }

    self.queued_responses.items.len = 0;
    releaseDeferredPieceBuffers(self);
}

pub fn sendPieceBlock(self: anytype, slot: u16, piece_index: u32, block_offset: u32, block_length: u32, piece_buffer: *PieceBuffer) void {
    const start: usize = @intCast(block_offset);
    const len: usize = @intCast(block_length);
    if (start + len > piece_buffer.buf.len) return;

    const peer = &self.peers[slot];

    // Check upload rate limit
    if (self.isUploadThrottled(peer.torrent_id)) return;

    const QueuedBlockResponse = @TypeOf(self.*).QueuedBlockResponse;
    const batch = [_]QueuedBlockResponse{.{
        .slot = slot,
        .piece_index = piece_index,
        .block_offset = block_offset,
        .block_length = block_length,
        .piece_buffer = piece_buffer,
    }};

    var submitted = false;

    // uTP peers: route through the uTP byte stream instead of io_uring send.
    if (peer.transport == .utp) {
        submitted = submitUtpPieceBatch(self, slot, batch[0..]);
    } else {
        if (!peer.crypto.isEncrypted()) {
            submitted = submitPlaintextPieceBatch(self, slot, batch[0..]);
        }
        if (!submitted) {
            submitted = submitCopiedPieceBatch(self, slot, batch[0..]);
        }
    }
    if (!submitted) return;

    _ = self.consumeUploadTokens(peer.torrent_id, block_length);
    peer.bytes_uploaded_to += block_length;
    self.accountTorrentBytes(peer.torrent_id, 0, block_length);
}

test "queuePieceBlockResponse stores block metadata without copying" {
    var el: EventLoop = undefined;
    el.allocator = std.testing.allocator;
    el.queued_responses = std.ArrayList(EventLoop.QueuedBlockResponse).empty;
    defer el.queued_responses.deinit(std.testing.allocator);

    var source = EventLoop.PieceBuffer{
        .buf = @constCast("abcdef"),
    };
    try queuePieceBlockResponse(&el, 3, 7, 2, 3, &source);

    try std.testing.expectEqual(@as(usize, 1), el.queued_responses.items.len);
    const queued = el.queued_responses.items[0];
    try std.testing.expectEqual(@as(u16, 3), queued.slot);
    try std.testing.expectEqual(@as(u32, 7), queued.piece_index);
    try std.testing.expectEqualStrings(source.buf, queued.piece_buffer.buf);
}

test "findPendingSeedReadIndex matches by unique read id" {
    var dummy: [1]u8 = .{0};
    var piece_a = EventLoop.PieceBuffer{ .buf = dummy[0..0] };
    var piece_b = EventLoop.PieceBuffer{ .buf = dummy[0..0] };
    const reads = [_]EventLoop.PendingPieceRead{
        .{
            .read_id = 11,
            .slot = 3,
            .piece_index = 7,
            .block_offset = 0,
            .block_length = 16,
            .piece_buffer = &piece_a,
            .reads_remaining = 1,
        },
        .{
            .read_id = 12,
            .slot = 3,
            .piece_index = 7,
            .block_offset = 16,
            .block_length = 16,
            .piece_buffer = &piece_b,
            .reads_remaining = 1,
        },
    };

    try std.testing.expectEqual(@as(?usize, 0), findPendingSeedReadIndex(reads[0..], 11));
    try std.testing.expectEqual(@as(?usize, 1), findPendingSeedReadIndex(reads[0..], 12));
    try std.testing.expectEqual(@as(?usize, null), findPendingSeedReadIndex(reads[0..], 99));
}
