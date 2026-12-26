const std = @import("std");
const posix = @import("posix_compat");
const log = @import("logging").scoped(.seed_handler);
const storage = @import("../storage/root.zig");
const EventLoop = @import("event_loop.zig").EventLoop;
const buffer_pools = @import("buffer_pools.zig");
const PieceBuffer = buffer_pools.PieceBuffer;
const VectoredSendState = buffer_pools.VectoredSendState;
const BlockRequest = @import("types.zig").BlockRequest;
const Layout = @import("../torrent/layout.zig").Layout;
const LayoutSpan = Layout.Span;
const utp_handler = @import("utp_handler.zig");
const peer_policy = @import("peer_policy.zig");
const Hasher = @import("hasher.zig").Hasher;
const TorrentContext = @import("types.zig").TorrentContext;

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
        .slot_generation = self.slot_generations[slot],
    });
}

fn deferCachedPieceBuffer(self: anytype, piece_buffer: *PieceBuffer) void {
    // Queued responses can borrow the cache until the next flush. Link the
    // old owner in place so memory pressure cannot lose the release.
    piece_buffer.next_free = self.deferred_piece_buffers;
    self.deferred_piece_buffers = piece_buffer;
}

fn releaseDeferredPieceBuffers(self: anytype) void {
    while (self.deferred_piece_buffers) |piece_buf| {
        self.deferred_piece_buffers = piece_buf.next_free;
        piece_buf.next_free = null;
        self.releasePieceBuffer(piece_buf);
    }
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

    self.submitPendingSend(ps);
    return true;
}

fn submitCopiedPieceBatch(self: anytype, slot: u16, batch: anytype) bool {
    var total_len: usize = 0;
    for (batch) |resp| {
        total_len += 4 + 1 + 8 + @as(usize, resp.block_length);
    }

    const send_buf = self.message_buffers.acquire(self.allocator, total_len) catch return false;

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

    const send_id = self.nextSendId();
    const ps = self.trackPendingSendPooled(slot, send_id, send_buf) catch {
        self.message_buffers.release(self.allocator, send_buf);
        return false;
    };

    self.submitPendingSend(ps);
    return true;
}

/// Send piece block responses over uTP. Serializes each block as a framed
/// PIECE message and routes it through the uTP byte stream.
fn submitUtpPieceBatch(self: anytype, slot: u16, batch: anytype) bool {
    for (batch) |resp| {
        const block_len: usize = @intCast(resp.block_length);
        const start: usize = @intCast(resp.block_offset);
        const block_data = resp.piece_buffer.buf[start .. start + block_len];

        utp_handler.utpSendPiece(self, slot, resp.piece_index, resp.block_offset, block_data) catch return false;
    }
    return true;
}

/// qBittorrent has at most 500 requests on their way to one peer.
const max_waiting_requests = 512;

fn parseRequest(payload: []const u8) BlockRequest {
    return .{
        .piece_index = std.mem.readInt(u32, payload[0..4], .big),
        .block_offset = std.mem.readInt(u32, payload[4..8], .big),
        .block_length = std.mem.readInt(u32, payload[8..12], .big),
    };
}

/// Defer new reads under pressure. A cached or pending piece costs no
/// extra buffer. The last cached piece alone must never block its successor.
fn hasUploadRoom(self: anytype, slot: u16, request: BlockRequest) bool {
    const peer = &self.peers[slot];
    if (peer.utp_slot) |id| {
        if (self.utp_manager) |mgr| {
            if (mgr.getSocket(id)) |sock| {
                if (sock.pendingSendSlice().len >= 4 * 1024 * 1024) return false;
            }
        }
    }
    const pool = &self.piece_buffer_pool;
    const can_read = self.verificationRoom() != 0;
    if (can_read and pool.live_bytes < pool.live_limit) return true;
    if (self.cached_piece) |cached| {
        if (cached.torrent_id == peer.torrent_id and cached.piece_index == request.piece_index) return true;
        const buf = self.cached_piece_buffer.?;
        if (can_read and buf.ref_count == 1 and buf.storage.len == pool.live_bytes) return true;
    }
    for (self.pending_reads.items) |pending| {
        if (pending.torrent_id == peer.torrent_id and pending.piece_index == request.piece_index) return true;
    }
    return false;
}

/// Answer a REQUEST now, or when the upload limit permits it.
pub fn servePieceRequest(self: anytype, slot: u16, payload: []const u8) void {
    const peer = &self.peers[slot];
    const request = parseRequest(payload);
    if (peer.waiting_requests.items.len == 0 and self.allowance(peer.torrent_id, .upload) > 0 and hasUploadRoom(self, slot, request)) return serveBlock(self, slot, request);
    if (peer.waiting_requests.items.len >= max_waiting_requests) return;
    peer.waiting_requests.append(self.allocator, request) catch return;
    self.requests_wait = true;
}

/// Answer what the upload limit held back: one block of each peer in turn.
pub fn serveWaitingRequests(self: anytype) void {
    // An exit does not wait for uploads.
    if (!self.requests_wait or self.draining) return;
    self.requests_wait = false;
    var idle: usize = 0;
    // Serving can remove a peer.
    while (idle < self.active_peer_slots.items.len) {
        const slot = self.active_peer_slots.items[self.upload_turn % self.active_peer_slots.items.len];
        const peer = &self.peers[slot];
        self.upload_turn +%= 1;
        idle += 1;
        if (peer.waiting_requests.items.len == 0) continue;
        self.requests_wait = true;
        if (self.allowance(peer.torrent_id, .upload) == 0 or !hasUploadRoom(self, slot, peer.waiting_requests.items[0])) continue;
        idle = 0;
        serveBlock(self, slot, peer.waiting_requests.orderedRemove(0));
    }
}

fn serveBlock(self: anytype, slot: u16, request: BlockRequest) void {
    const piece_index = request.piece_index;
    const block_offset = request.block_offset;
    const block_length = request.block_length;
    const peer = &self.peers[slot];

    const tc = self.getTorrentContext(peer.torrent_id) orelse return;
    const sess = tc.session orelse return;
    if (tc.disk.failure != null) return;

    // Validate
    // Use per-torrent complete_pieces, falling back to global
    const cp = tc.complete_pieces orelse self.complete_pieces orelse return;
    if (!cp.has(piece_index)) return;
    const piece_size = sess.layout.pieceSize(piece_index) catch return;
    // Reject unreasonably large blocks (standard is 16 KiB, cap at 128 KiB)
    if (block_length > 128 * 1024) return;
    // The files of a v2 torrent start at a piece. libtorrent takes what is
    // between them for padding, and asks for whole blocks also at their ends.
    const served_size = if (sess.layout.version == .v2)
        @min(std.mem.alignForward(u32, piece_size, 16 * 1024), sess.layout.piece_length)
    else
        piece_size;
    // Use u64 arithmetic to prevent u32 overflow in offset+length check
    if (@as(u64, block_offset) + @as(u64, block_length) > served_size) return;
    self.spend(peer.torrent_id, .upload, block_length);

    // If piece is cached, queue for batched send (flushed after CQE dispatch)
    if (self.cached_piece) |cached| {
        if (cached.torrent_id == peer.torrent_id and cached.piece_index == piece_index) {
            const cached_piece = self.cached_piece_buffer.?;
            queuePieceBlockResponse(self, slot, piece_index, block_offset, block_length, cached_piece) catch |err| {
                log.warn("queue cached piece response", .{ .reason = err });
            };
            return;
        }
    }

    // A peer asks for all blocks of a piece at once, and one read has them all.
    for (self.pending_reads.items) |pending| {
        if (pending.torrent_id != peer.torrent_id or pending.piece_index != piece_index) continue;
        self.read_followers.append(self.allocator, .{
            .read_id = pending.read_id,
            .slot = slot,
            .slot_generation = self.slot_generations[slot],
            .block_offset = block_offset,
            .block_length = block_length,
        }) catch {};
        return;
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
        log.warn("cannot plan piece spans, dropping peer", .{
            .piece = piece_index,
            .torrent_id = peer.torrent_id,
            .slot = slot,
            .reason = err,
        });
        self.removePeer(slot);
        return;
    };
    defer plan.deinit(self.allocator);

    const piece_buffer = self.createPieceBuffer(served_size) catch |err| {
        // Buffer pool exhausted / OOM: log so this isn't invisible during
        // a seed-side stall investigation. Still recoverable (peer will
        // re-REQUEST); don't drop the connection for a transient pool miss.
        log.warn("cannot create piece buffer", .{ .piece = piece_index, .bytes = served_size, .reason = err });
        return;
    };
    Layout.zeroPadding(plan.spans, piece_buffer.buf[0..served_size]);
    const read_id = nextSeedReadId(self);

    // The extra span held here keeps the entry alive until every span has
    // been submitted, even if some fail at once.
    self.pending_reads.append(self.allocator, .{
        .read_id = read_id,
        .torrent_id = peer.torrent_id,
        .slot = slot,
        .piece_index = piece_index,
        .block_offset = block_offset,
        .block_length = block_length,
        .piece_buffer = piece_buffer,
        .spans_remaining = 1,
        .slot_generation = self.slot_generations[slot],
    }) catch |err| {
        log.warn("cannot queue pending read, releasing buffer", .{ .reason = err });
        self.releasePieceBuffer(piece_buffer);
        return;
    };

    var ok = true;
    for (plan.spans) |span| {
        const fd = tc.shared_fds[span.file_index];
        if (fd == -1) {
            // The piece reaches into a do_not_download file.
            ok = false;
            break;
        }
        const op = self.disk_ops.acquire(self.allocator) catch |err| {
            log.warn("cannot allocate seed read", .{ .piece = piece_index, .reason = err });
            ok = false;
            break;
        };
        op.* = .{
            .el = self,
            .torrent_id = peer.torrent_id,
            .piece_index = piece_index,
            .file_index = span.file_index,
            .fd = fd,
            .offset = span.file_offset,
            .data = .{ .read = piece_buffer.buf[span.piece_offset..][0..span.length] },
            .owner_id = read_id,
            .on_done = ReadSpanDone(@TypeOf(self.*)).call,
        };
        const idx = findPendingSeedReadIndex(self.pending_reads.items, read_id).?;
        self.pending_reads.items[idx].spans_remaining += 1;
        op.submit();
    }
    finishReadSpan(self, read_id, ok);
}

fn ReadSpanDone(comptime EL: type) type {
    return struct {
        fn call(self: *EL, read_id: u32, ok: bool) void {
            finishReadSpan(self, read_id, ok);
        }
    };
}

/// Called once per span. When the last span is done the block
/// is sent or checked, or dropped if any span could not be read.
fn finishReadSpan(self: anytype, read_id: u32, ok: bool) void {
    const idx = findPendingSeedReadIndex(self.pending_reads.items, read_id) orelse return;
    const entry = &self.pending_reads.items[idx];
    if (!ok) entry.read_failed = true;
    entry.spans_remaining -= 1;
    if (entry.spans_remaining > 0) return;

    const tc = self.getTorrentContext(entry.torrent_id) orelse return dropRead(self, read_id);
    if (entry.read_failed) return dropRead(self, read_id);
    if (tc.unchecked) |unchecked| if (unchecked.pieces.has(entry.piece_index)) return startCheck(self, tc, entry);
    answerRead(self, read_id);
}

/// Compare the piece with its hash before a peer gets any of it. Its requests
/// wait with the read.
fn startCheck(self: anytype, tc: *TorrentContext, read: anytype) void {
    const read_id = read.read_id;
    // `deinit` takes the hasher down, while reads still end.
    if (self.is_deiniting) return dropRead(self, read_id);
    const hash, var options = peer_policy.expectedHash(tc, read.piece_index) orelse {
        tc.unchecked.?.markWrong(read.piece_index);
        return dropRead(self, read_id);
    };
    options.read_id = read_id;
    const size = tc.session.?.layout.pieceSize(read.piece_index) catch unreachable; // it was read
    const piece = read.piece_buffer.buf[0..size];
    const hasher = self.hasher orelse return takeCheck(self, read_id, Hasher.check(piece, hash, options));
    read.is_checking = true;
    // The result can be there before this returns, but nobody takes it yet.
    hasher.submitVerifyEx(0, read.piece_index, piece, hash, read.torrent_id, options) catch dropRead(self, read_id);
}

/// The hasher is done with the piece of this read.
pub fn takeCheck(self: anytype, read_id: u32, check: storage.verify.Check) void {
    const idx = findPendingSeedReadIndex(self.pending_reads.items, read_id) orelse return;
    const read = &self.pending_reads.items[idx];
    const tc = self.getTorrentContext(read.torrent_id) orelse return dropRead(self, read_id);
    if (check.is_contradiction) {
        peer_policy.stopContradictoryTorrent(self, read.torrent_id, read.piece_index);
        return dropRead(self, read_id);
    }
    // A check of the whole torrent may have ended this meanwhile.
    if (tc.unchecked) |unchecked| {
        if (check.valid) unchecked.markRight(read.piece_index) else unchecked.markWrong(read.piece_index);
    }
    if (check.valid) answerRead(self, read_id) else dropRead(self, read_id);
}

/// Forget the checks that the hasher took with it.
pub fn dropChecks(self: anytype) void {
    var i = self.pending_reads.items.len;
    while (i > 0) {
        i -= 1;
        // Dropping a read moves the last one to its place.
        if (self.pending_reads.items[i].is_checking) dropRead(self, self.pending_reads.items[i].read_id);
    }
}

fn dropRead(self: anytype, read_id: u32) void {
    const idx = findPendingSeedReadIndex(self.pending_reads.items, read_id) orelse return;
    self.releasePieceBuffer(self.pending_reads.swapRemove(idx).piece_buffer);
    var i: usize = 0;
    while (i < self.read_followers.items.len) {
        if (self.read_followers.items[i].read_id == read_id) _ = self.read_followers.swapRemove(i) else i += 1;
    }
}

fn answerRead(self: anytype, read_id: u32) void {
    const pending = self.pending_reads.swapRemove(findPendingSeedReadIndex(self.pending_reads.items, read_id).?);

    // Update cache
    if (self.cached_piece_buffer) |old| {
        deferCachedPieceBuffer(self, old);
    }
    self.cached_piece_buffer = pending.piece_buffer;
    self.cached_piece = .{ .torrent_id = pending.torrent_id, .piece_index = pending.piece_index };

    // Queue for batched send (flushed after CQE dispatch)
    answerFromRead(self, pending, pending.slot, pending.slot_generation, pending.block_offset, pending.block_length);
    var kept: usize = 0;
    for (self.read_followers.items) |f| {
        if (f.read_id == read_id) {
            answerFromRead(self, pending, f.slot, f.slot_generation, f.block_offset, f.block_length);
        } else {
            self.read_followers.items[kept] = f;
            kept += 1;
        }
    }
    self.read_followers.items.len = kept;
}

fn answerFromRead(self: anytype, read: anytype, slot: u16, slot_generation: u16, block_offset: u32, block_length: u32) void {
    // The peer may be gone, and another one may have its slot.
    if (self.slot_generations[slot] != slot_generation) return;
    queuePieceBlockResponse(self, slot, read.piece_index, block_offset, block_length, read.piece_buffer) catch {
        // Fallback: send individually
        sendPieceBlock(self, slot, read.piece_index, block_offset, block_length, read.piece_buffer);
    };
}

/// Handle a CANCEL message: remove what waits for the block, so we don't
/// waste bandwidth sending a block the peer no longer wants.
pub fn cancelQueuedResponse(self: anytype, slot: u16, payload: []const u8) void {
    const request = parseRequest(payload);
    const peer = &self.peers[slot];
    for (peer.waiting_requests.items, 0..) |waiting, i| {
        if (!std.meta.eql(waiting, request)) continue;
        _ = peer.waiting_requests.orderedRemove(i);
        break;
    }

    var i: usize = 0;
    while (i < self.queued_responses.items.len) {
        const r = self.queued_responses.items[i];
        if (r.slot == slot and r.piece_index == request.piece_index and
            r.block_offset == request.block_offset and r.block_length == request.block_length)
        {
            _ = self.queued_responses.swapRemove(i);
            self.giveBack(peer.torrent_id, .upload, request.block_length);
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
    // Responses to a peer that is gone are not for the next one in its slot.
    var kept: usize = 0;
    for (self.queued_responses.items) |resp| {
        if (resp.slot_generation != self.slot_generations[resp.slot]) continue;
        self.queued_responses.items[kept] = resp;
        kept += 1;
    }
    self.queued_responses.items.len = kept;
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
            .torrent_id = 0,
            .slot = 3,
            .slot_generation = 0,
            .piece_index = 7,
            .block_offset = 0,
            .block_length = 16,
            .piece_buffer = &piece_a,
            .spans_remaining = 1,
        },
        .{
            .read_id = 12,
            .torrent_id = 0,
            .slot = 3,
            .slot_generation = 0,
            .piece_index = 7,
            .block_offset = 16,
            .block_length = 16,
            .piece_buffer = &piece_b,
            .spans_remaining = 1,
        },
    };

    try std.testing.expectEqual(@as(?usize, 0), findPendingSeedReadIndex(reads[0..], 11));
    try std.testing.expectEqual(@as(?usize, 1), findPendingSeedReadIndex(reads[0..], 12));
    try std.testing.expectEqual(@as(?usize, null), findPendingSeedReadIndex(reads[0..], 99));
}

test "a v2 piece that nobody checked is sent only if its hash is right" {
    const SimIO = @import("sim_io.zig").SimIO;
    const SimEventLoop = @import("event_loop.zig").EventLoopOf(SimIO);
    const Session = @import("../torrent/session.zig").Session;
    const Bitfield = @import("../bitfield.zig").Bitfield;
    const UncheckedPieces = @import("unchecked_pieces.zig").UncheckedPieces;
    const allocator = std.testing.allocator;
    const root = @import("../torrent/merkle.zig").pieceHash("hello", 1);
    const wrong_root: [32]u8 = @splat('r');

    for ([_]bool{ true, false }) |is_right| for ([_]bool{ true, false }) |has_hasher| {
        const metainfo = try std.mem.concat(allocator, u8, &.{
            "d4:infod9:file treed1:ad0:d6:lengthi5e11:pieces root32:", if (is_right) &root else &wrong_root,
            "eee12:meta versioni2e4:name1:a12:piece lengthi32768eee",
        });
        defer allocator.free(metainfo);
        const session = try Session.load(allocator, metainfo, "/tmp");
        defer session.deinit(allocator);
        var complete = try Bitfield.init(allocator, 1);
        defer complete.deinit(allocator);
        try complete.set(0);
        var unchecked: UncheckedPieces = .{ .pieces = try Bitfield.init(allocator, 1) };
        defer unchecked.pieces.deinit(allocator);
        try unchecked.pieces.set(0);

        var el = SimEventLoop.initBareWithIO(allocator, try SimIO.init(allocator, .{}), 0) catch |err|
            return if (err == error.SystemResources) error.SkipZigTest else err;
        defer el.deinit();
        if (has_hasher) el.hasher = try Hasher.simInit(allocator, 0);
        try el.io.setFileBytes(50, "hello");
        const torrent_id = try el.addTorrentContext(.{
            .session = &session,
            .shared_fds = &.{50},
            .complete_pieces = &complete,
            .unchecked = &unchecked,
            .info_hash = session.metainfo.info_hash,
            .peer_id = @splat('p'),
        });
        el.peers[0].torrent_id = torrent_id;

        // The second request waits with the first one.
        var request: [12]u8 = @splat(0);
        std.mem.writeInt(u32, request[8..12], 5, .big);
        servePieceRequest(&el, 0, &request);
        servePieceRequest(&el, 0, &request);
        for (0..8) |_| try el.tick();
        try std.testing.expectEqual(is_right, el.cached_piece != null);
        try std.testing.expectEqual(@as(?u32, if (is_right) null else 0), unchecked.wrong_piece);
        try std.testing.expectEqual(@as(u32, @intFromBool(!is_right)), unchecked.pieces.count);
        try std.testing.expectEqual(0, el.pending_reads.items.len + el.read_followers.items.len);
    };
}

test "the end of the event loop does not wait for a check that ended with the hasher" {
    const SimIO = @import("sim_io.zig").SimIO;
    const SimEventLoop = @import("event_loop.zig").EventLoopOf(SimIO);
    const allocator = std.testing.allocator;
    var el = SimEventLoop.initBareWithIO(allocator, try SimIO.init(allocator, .{}), 0) catch |err|
        return if (err == error.SystemResources) error.SkipZigTest else err;
    el.hasher = try Hasher.simInit(allocator, 0);
    el.hasher.?.simInner().?.setFaults(.{ .verify_result_delay_ticks_min = 1000, .verify_result_delay_ticks_max = 1000 });
    const buffer = try el.createPieceBuffer(4);
    try el.pending_reads.append(allocator, .{
        .read_id = 1,
        .torrent_id = 0,
        .slot = 0,
        .slot_generation = 0,
        .piece_index = 0,
        .block_offset = 0,
        .block_length = 4,
        .piece_buffer = buffer,
        .spans_remaining = 0,
        .is_checking = true,
    });
    try el.hasher.?.submitVerifyEx(0, 0, buffer.buf, @splat(0), 0, .{ .read_id = 1 });
    // A real ring would block for ever.
    var ticks: u32 = 0;
    el.io.pre_tick_ctx = &ticks;
    el.io.pre_tick_hook = struct {
        fn count(_: *SimIO, ctx: ?*anyopaque) void {
            @as(*u32, @ptrCast(@alignCast(ctx.?))).* += 1;
        }
    }.count;
    el.deinit();
    try std.testing.expect(ticks < 1000);
}

test "the last block of a v2 file is served with its padding" {
    const allocator = std.testing.allocator;
    const SimIO = @import("sim_io.zig").SimIO;
    const SimEventLoop = @import("event_loop.zig").EventLoopOf(SimIO);
    const Session = @import("../torrent/session.zig").Session;
    const Bitfield = @import("../bitfield.zig").Bitfield;

    const session = try Session.load(allocator, "d4:infod9:file treed1:ad0:d6:lengthi5e11:pieces root32:" ++
        @as([32]u8, @splat('r')) ++ "eee12:meta versioni2e4:name1:a12:piece lengthi32768eee", "/tmp");
    defer session.deinit(allocator);
    var complete = try Bitfield.init(allocator, 1);
    defer complete.deinit(allocator);
    try complete.set(0);

    var el = SimEventLoop.initBareWithIO(allocator, try SimIO.init(allocator, .{}), 0) catch |err|
        return if (err == error.SystemResources) error.SkipZigTest else err;
    defer el.deinit();
    try el.io.setFileBytes(50, "hello");
    const torrent_id = try el.addTorrentContext(.{
        .session = &session,
        .shared_fds = &.{50},
        .complete_pieces = &complete,
        .info_hash = session.metainfo.info_hash,
        .peer_id = @splat('p'),
    });
    el.peers[0].torrent_id = torrent_id;

    var request: [12]u8 = @splat(0);
    for ([_]struct { u32, bool }{ .{ 16 * 1024 + 1, false }, .{ 16 * 1024, true } }) |case| {
        const length, const is_served = case;
        std.mem.writeInt(u32, request[8..12], length, .big);
        servePieceRequest(&el, 0, &request);
        for (0..5) |_| try el.tick();
        try std.testing.expectEqual(is_served, el.cached_piece_buffer != null);
    }
    const block = el.cached_piece_buffer.?.buf[0 .. 16 * 1024];
    try std.testing.expectEqualStrings("hello", block[0..5]);
    try std.testing.expect(std.mem.allEqual(u8, block[5..], 0));
}

test "upload waits for the last send reference to release its buffer" {
    var el = try EventLoop.initBare(std.testing.allocator, 0);
    defer el.deinit();
    el.piece_buffer_pool.live_limit = 16384;
    const buf = try el.createPieceBuffer(1024);
    el.retainPieceBuffer(buf);
    el.releasePieceBuffer(buf);
    const request: BlockRequest = .{ .piece_index = 0, .block_offset = 0, .block_length = 1024 };
    try std.testing.expect(!hasUploadRoom(&el, 0, request));
    el.releasePieceBuffer(buf);
    try std.testing.expect(hasUploadRoom(&el, 0, request));
    try std.testing.expectEqual(0, el.piece_buffer_pool.live_bytes);
}

test "deferred cache release visits every displaced piece" {
    const SimIO = @import("sim_io.zig").SimIO;
    const EL = @import("event_loop.zig").EventLoopOf(SimIO);
    var el = try EL.initBareWithIO(std.testing.allocator, try SimIO.init(std.testing.allocator, .{}), 0);
    defer el.deinit();
    const first = try el.createPieceBuffer(1024);
    const second = try el.createPieceBuffer(1024);
    deferCachedPieceBuffer(&el, first);
    deferCachedPieceBuffer(&el, second);
    try std.testing.expectEqual(first, second.next_free.?);
    releaseDeferredPieceBuffers(&el);
    try std.testing.expectEqual(@as(?*PieceBuffer, null), el.deferred_piece_buffers);
    try std.testing.expectEqual(@as(usize, 0), el.piece_buffer_pool.live_bytes);
}
