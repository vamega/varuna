const std = @import("std");
const posix = @import("posix_compat");
const log = @import("logging").scoped(.seed_handler);
const storage = @import("../storage/root.zig");
const EventLoop = @import("event_loop.zig").EventLoop;
const buffer_pools = @import("buffer_pools.zig");
const disk_io = @import("disk_io.zig");
const disk_scheduler = @import("disk_scheduler.zig");
const PieceBuffer = buffer_pools.PieceBuffer;
const VectoredSendState = buffer_pools.VectoredSendState;
const BlockRequest = @import("types.zig").BlockRequest;
const DownloadingPieceKey = @import("downloading_piece.zig").DownloadingPieceKey;
const Layout = @import("../torrent/layout.zig").Layout;
const LayoutSpan = Layout.Span;
const utp_handler = @import("utp_handler.zig");
const peer_policy = @import("peer_policy.zig");
const Hasher = @import("hasher.zig").Hasher;
const TorrentContext = @import("types.zig").TorrentContext;
const TorrentId = @import("types.zig").TorrentId;

// ── Piece upload (seed mode) ─────────────────────────

const window_threshold: u32 = 2 * 1024 * 1024;
const window_size: u32 = 256 * 1024;

const SeedWindow = struct {
    base: u32,
    len: u32,
};

/// Compact fixed-capacity associative LRU cache of uploaded piece buffers.
/// Zero heap allocations: all entries live inline. Holds exactly one caller
/// reference per cached buffer; evicting simply releases that reference, so a
/// buffer still referenced by queued responses or in-flight sends stays alive.
pub const SeedPieceCache = struct {
    pub const max_entries: usize = 16;

    pub const Entry = struct {
        key: DownloadingPieceKey = undefined,
        buffer: ?*PieceBuffer = null,
        stamp: u64 = 0,
    };

    entries: [max_entries]Entry = @splat(.{}),
    count: u8 = 0,
    cached_bytes: usize = 0,
    next_stamp: u64 = 1,
    hits: u64 = 0,
    misses: u64 = 0,

    pub fn maxCacheBytes(live_limit: usize) usize {
        return @min(32 * 1024 * 1024, live_limit / 2);
    }

    fn slotCount(self: *const SeedPieceCache) usize {
        return @intCast(self.count);
    }

    fn keyMatches(entry: *const Entry, key: DownloadingPieceKey) bool {
        return entry.key.torrent_id == key.torrent_id and entry.key.piece_index == key.piece_index;
    }

    /// Whether any cached window belongs to `key`'s piece, regardless of range.
    pub fn hasAnyWindow(self: *const SeedPieceCache, key: DownloadingPieceKey) bool {
        for (self.entries[0..self.slotCount()]) |*entry| {
            if (keyMatches(entry, key)) return true;
        }
        return false;
    }

    /// Non-touching probe: whether a cached window covers the absolute block.
    pub fn hasCovering(self: *const SeedPieceCache, key: DownloadingPieceKey, block_offset: u32, block_length: u32) bool {
        for (self.entries[0..self.slotCount()]) |*entry| {
            if (!keyMatches(entry, key)) continue;
            if (entry.buffer.?.sliceFor(block_offset, block_length) != null) return true;
        }
        return false;
    }

    /// Return a cached window covering the absolute block and mark it most
    /// recently used.
    pub fn getCovering(self: *SeedPieceCache, key: DownloadingPieceKey, block_offset: u32, block_length: u32) ?*PieceBuffer {
        for (self.entries[0..self.slotCount()]) |*entry| {
            if (!keyMatches(entry, key)) continue;
            if (entry.buffer.?.sliceFor(block_offset, block_length) == null) continue;
            entry.stamp = self.next_stamp;
            self.next_stamp +%= 1;
            self.hits += 1;
            return entry.buffer.?;
        }
        self.misses += 1;
        return null;
    }

    fn lruIndex(self: *const SeedPieceCache) ?usize {
        const n = self.slotCount();
        if (n == 0) return null;
        var best: usize = 0;
        for (self.entries[1..n], 1..) |entry, i| {
            if (entry.stamp < self.entries[best].stamp) best = i;
        }
        return best;
    }

    fn evictIndex(self: *SeedPieceCache, el: anytype, idx: usize) void {
        const n = self.slotCount();
        std.debug.assert(idx < n);
        const entry = self.entries[idx];
        const buf = entry.buffer.?;
        self.cached_bytes -= buf.storage.len;
        self.entries[idx] = self.entries[n - 1];
        self.entries[n - 1] = .{};
        self.count -= 1;
        el.releasePieceBuffer(buf);
    }

    /// Install `piece_buffer` under `key`, taking the caller's reference.
    /// Replaces an existing entry with the same key and exact logical range,
    /// and evicts LRU entries to stay within both the slot and byte budgets.
    /// Returns false without touching the cache when the buffer alone exceeds
    /// the byte budget; the caller keeps its reference and releases it later.
    pub fn tryPut(self: *SeedPieceCache, el: anytype, key: DownloadingPieceKey, piece_buffer: *PieceBuffer) bool {
        const new_len = piece_buffer.storage.len;
        const cap = maxCacheBytes(el.piece_buffer_pool.live_limit);
        if (new_len > cap) return false;

        // Replace an entry with the same exact logical range.
        for (self.entries[0..self.slotCount()], 0..) |*entry, i| {
            if (!keyMatches(entry, key)) continue;
            const buf = entry.buffer.?;
            if (buf.piece_base == piece_buffer.piece_base and buf.buf.len == piece_buffer.buf.len) {
                self.evictIndex(el, i);
                break;
            }
        }

        while (self.count == max_entries or (self.count > 0 and self.cached_bytes + new_len > cap)) {
            const idx = self.lruIndex() orelse break;
            self.evictIndex(el, idx);
        }

        self.entries[self.slotCount()] = .{
            .key = key,
            .buffer = piece_buffer,
            .stamp = self.next_stamp,
        };
        self.count += 1;
        self.cached_bytes += new_len;
        self.next_stamp +%= 1;
        return true;
    }

    /// Evict and release every entry belonging to `torrent_id`.
    pub fn dropForTorrent(self: *SeedPieceCache, el: anytype, torrent_id: TorrentId) void {
        var i: usize = 0;
        while (i < self.slotCount()) {
            if (self.entries[i].key.torrent_id == torrent_id) {
                self.evictIndex(el, i);
            } else {
                i += 1;
            }
        }
    }

    /// Evict and release every cached window for `key`'s piece, if present.
    pub fn dropPiece(self: *SeedPieceCache, el: anytype, key: DownloadingPieceKey) void {
        var i: usize = 0;
        while (i < self.slotCount()) {
            if (self.entries[i].key.torrent_id == key.torrent_id and self.entries[i].key.piece_index == key.piece_index) {
                self.evictIndex(el, i);
            } else {
                i += 1;
            }
        }
    }

    /// Evict and release every entry.
    pub fn dropAll(self: *SeedPieceCache, el: anytype) void {
        const n = self.slotCount();
        for (self.entries[0..n]) |entry| {
            el.releasePieceBuffer(entry.buffer.?);
        }
        self.count = 0;
        self.cached_bytes = 0;
        self.entries = @splat(.{});
    }

    /// Evict the least recently used entry whose buffer is held only by the
    /// cache (`ref_count == 1`). Returns whether an entry was evicted.
    pub fn evictOneUnreferenced(self: *SeedPieceCache, el: anytype) bool {
        var best: ?usize = null;
        var best_stamp: u64 = 0;
        for (self.entries[0..self.slotCount()], 0..) |entry, i| {
            const buf = entry.buffer.?;
            if (buf.ref_count != 1) continue;
            if (best == null or entry.stamp < best_stamp) {
                best_stamp = entry.stamp;
                best = i;
            }
        }
        const idx = best orelse return false;
        self.evictIndex(el, idx);
        return true;
    }
};

fn nextSeedReadId(self: anytype) u32 {
    var attempts: usize = 0;
    while (attempts < std.math.maxInt(u32)) : (attempts += 1) {
        const read_id = self.next_seed_read_id;
        self.next_seed_read_id +%= 1;
        if (self.next_seed_read_id == 0) self.next_seed_read_id = 1;
        if (findPendingSeedReadIndex(self.pending_reads.items, read_id) == null) return read_id;
    }
    unreachable;
}

fn findPendingSeedReadIndex(items: anytype, read_id: u32) ?usize {
    for (items, 0..) |pr, i| {
        if (pr.read_id == read_id) return i;
    }
    return null;
}

pub fn queuePieceBlockResponse(
    self: anytype,
    slot: u16,
    piece_index: u32,
    block_offset: u32,
    block_length: u32,
    piece_buffer: *PieceBuffer,
) !void {
    if (piece_buffer.sliceFor(block_offset, block_length) == null) return error.InvalidBlockRange;

    try self.queued_responses.append(self.allocator, .{
        .slot = slot,
        .piece_index = piece_index,
        .block_offset = block_offset,
        .block_length = block_length,
        .piece_buffer = piece_buffer,
        .slot_generation = self.slot_generations[slot],
    });
    self.retainPieceBuffer(piece_buffer);
}

pub fn dropQueuedResponses(self: anytype) void {
    for (self.queued_responses.items) |resp| self.releasePieceBuffer(resp.piece_buffer);
    self.queued_responses.clearRetainingCapacity();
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
        const block_data = resp.piece_buffer.sliceFor(resp.block_offset, resp.block_length) orelse return error.InvalidBlockRange;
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

    const buffer = self.message_buffers.acquire(self.allocator, total_len) catch return false;
    const send_buf = buffer.buf;

    var offset: usize = 0;
    for (batch) |resp| {
        const msg_len: u32 = 1 + 8 + resp.block_length;
        std.mem.writeInt(u32, send_buf[offset..][0..4], msg_len, .big);
        send_buf[offset + 4] = 7;
        std.mem.writeInt(u32, send_buf[offset + 5 ..][0..4], resp.piece_index, .big);
        std.mem.writeInt(u32, send_buf[offset + 9 ..][0..4], resp.block_offset, .big);
        const len: usize = @intCast(resp.block_length);
        const source = resp.piece_buffer.sliceFor(resp.block_offset, resp.block_length) orelse {
            self.message_buffers.release(self.allocator, buffer);
            return false;
        };
        @memcpy(send_buf[offset + 13 ..][0..len], source);
        offset += 13 + len;
    }

    const send_id = self.nextSendId();
    const ps = self.trackPendingSendPooled(slot, send_id, buffer) catch {
        self.message_buffers.release(self.allocator, buffer);
        return false;
    };

    self.submitPendingSend(ps);
    return true;
}

/// Send piece block responses over uTP. Serializes each block as a framed
/// PIECE message and routes it through the uTP byte stream. Returns how many
/// are in the stream. None of the block that failed is.
fn submitUtpPieceBatch(self: anytype, slot: u16, batch: anytype) usize {
    for (batch, 0..) |resp, sent| {
        const block_data = resp.piece_buffer.sliceFor(resp.block_offset, resp.block_length) orelse return sent;

        utp_handler.utpSendPiece(self, slot, resp.piece_index, resp.block_offset, block_data) catch return sent;
    }
    return batch.len;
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

fn seedWindowFor(tc: *TorrentContext, piece_index: u32, piece_size: u32, served_size: u32, block_offset: u32, block_length: u32) SeedWindow {
    if (tc.unchecked) |unchecked| {
        if (unchecked.pieces.has(piece_index)) return .{ .base = 0, .len = served_size };
    }
    if (piece_size < window_threshold) return .{ .base = 0, .len = served_size };
    var base: u32 = block_offset & ~(window_size - 1);
    if (@as(u64, block_offset) + block_length > @as(u64, base) + window_size) {
        base += 128 * 1024;
    }
    const len: u32 = @intCast(@min(@as(u64, window_size), @as(u64, served_size) - @as(u64, base)));
    return .{ .base = base, .len = len };
}

fn pendingReadMatches(
    tc: *const TorrentContext,
    pending: anytype,
    torrent_id: TorrentId,
    piece_index: u32,
    piece_size: u32,
    block_offset: u32,
    block_length: u32,
) bool {
    if (pending.torrent_id != torrent_id or pending.piece_index != piece_index) return false;
    if (pending.stale or pending.cache_generation != tc.seed_cache_generation) return false;
    if (pending.piece_buffer.sliceFor(block_offset, block_length) == null) return false;
    if (tc.unchecked) |unchecked| {
        if (unchecked.pieces.has(piece_index)) {
            if (pending.piece_buffer.piece_base != 0 or pending.piece_buffer.buf.len < piece_size) return false;
        }
    }
    return true;
}

fn seedSchedulerNowMs(self: anytype) i64 {
    if (comptime @hasField(@TypeOf(self.*), "clock")) {
        if (comptime @hasDecl(@TypeOf(self.clock), "monotonicMs")) return self.clock.monotonicMs();
    }
    return 0;
}

fn releasePendingReadCharges(self: anytype, pending: anytype) void {
    if (comptime @hasField(@TypeOf(self.*), "disk_scheduler")) {
        pending.sched_charges.releaseAll(&self.disk_scheduler, pending.sched_lane, self.allocator);
    } else {
        var copy = pending;
        copy.sched_charges = .{};
    }
}

const ClippedWindowInfo = struct {
    counts: [disk_scheduler.domain_slots]u32 = @splat(0),
    lane: disk_scheduler.Lane = .fast_read,
};

/// Count clipped disk spans per resolved scheduler domain and classify the
/// window lane for `piece_index`, without allocating.
fn clippedWindowInfo(
    self: anytype,
    tc: *const TorrentContext,
    piece_index: u32,
    window: SeedWindow,
    now_ms: i64,
    info: *ClippedWindowInfo,
) void {
    if (comptime !@hasField(@TypeOf(self.*), "disk_scheduler")) return;
    const sess = tc.session orelse return;
    const layout = &sess.layout;
    const window_end: u64 = @as(u64, window.base) + window.len;

    const addFile = struct {
        fn call(
            ctx_self: @TypeOf(self),
            ctx_tc: *const TorrentContext,
            ctx_now: i64,
            ctx_info: *ClippedWindowInfo,
            file_index: u32,
        ) void {
            const id = ctx_self.disk_scheduler.resolve(
                disk_io.deviceForFile(ctx_self, ctx_tc, file_index),
                ctx_now,
            );
            if (id != 0 and id < disk_scheduler.domain_slots) ctx_info.counts[id] +|= 1;
            if (ctx_self.disk_scheduler.classifyRead(id, ctx_tc.id, file_index, ctx_now) == .slow_read) {
                ctx_info.lane = .slow_read;
            }
        }
    }.call;

    if (layout.version == .v2) {
        const file_index = layout.v2FileOf(piece_index) catch return;
        const piece_size: u64 = layout.pieceSize(piece_index) catch return;
        const lo = @max(@as(u64, 0), @as(u64, window.base));
        const hi = @min(piece_size, window_end);
        if (lo < hi) addFile(self, tc, now_ms, info, @intCast(file_index));
        return;
    }

    const piece_size: u64 = layout.pieceSize(piece_index) catch return;
    const piece_start = @as(u64, piece_index) * layout.piece_length;
    const piece_end = piece_start + piece_size;
    var idx = layout.firstFile(piece_index);
    while (idx < layout.files.len) : (idx += 1) {
        const file = layout.files[idx];
        if (file.torrent_offset >= piece_end) break;
        if (file.length == 0) continue;
        const lo_abs = @max(piece_start, file.torrent_offset);
        const hi_abs = @min(piece_end, file.torrent_offset + file.length);
        if (lo_abs >= hi_abs) continue;
        const span_start = lo_abs - piece_start;
        const span_end = hi_abs - piece_start;
        const lo = @max(span_start, @as(u64, window.base));
        const hi = @min(span_end, window_end);
        if (lo >= hi) continue;
        addFile(self, tc, now_ms, info, @intCast(idx));
    }
}

fn probeWindowCounts(
    self: anytype,
    info: *const ClippedWindowInfo,
    lane: disk_scheduler.Lane,
    now_ms: i64,
) bool {
    if (comptime !@hasField(@TypeOf(self.*), "disk_scheduler")) return true;
    const scheduler = &self.disk_scheduler;
    if (!scheduler.enabled) return true;
    var ok = true;
    for (1..disk_scheduler.domain_slots) |i| {
        if (info.counts[i] == 0) continue;
        if (!scheduler.probeAdmit(@intCast(i), lane, info.counts[i], now_ms)) ok = false;
    }
    return ok;
}

fn sevenEighths(value: usize) usize {
    return (value / 8) * 7 + ((value % 8) * 7) / 8;
}

/// Keep 12.5% of the global piece-buffer pool immediately available for fast
/// reads; classified slow reads may only use the remaining seven eighths.
fn slowReadReserveExceeded(pool: anytype, window_len: u32) bool {
    const window_storage = buffer_pools.PieceBufferPool.preferredStorageSize(window_len);
    const threshold = sevenEighths(pool.live_limit);
    return pool.live_bytes >= threshold or window_storage >= threshold - pool.live_bytes;
}

/// Defer new reads under pressure. A cached or pending piece costs no
/// extra buffer. Unreferenced cached buffers are evicted to make room, so the
/// cache alone can never deadlock uploads.
fn hasUploadRoom(self: anytype, slot: u16, request: BlockRequest) bool {
    const peer = &self.peers[slot];
    if (peer.utp_slot) |id| {
        if (self.utp_manager) |mgr| {
            if (mgr.getSocket(id)) |sock| {
                if (sock.pendingSendSlice().len >= 4 * 1024 * 1024) return false;
            }
        }
    }
    const key: DownloadingPieceKey = .{
        .torrent_id = peer.torrent_id,
        .piece_index = request.piece_index,
    };
    if (self.getTorrentContext(peer.torrent_id)) |tc| {
        const needs_check = if (tc.unchecked) |unchecked| unchecked.pieces.has(request.piece_index) else false;
        if (!needs_check and self.seed_cache.hasCovering(key, request.block_offset, request.block_length)) return true;
        const piece_size: u32 = if (needs_check) blk: {
            const sess = tc.session orelse break :blk std.math.maxInt(u32);
            break :blk sess.layout.pieceSize(request.piece_index) catch std.math.maxInt(u32);
        } else 0;
        for (self.pending_reads.items) |pending| {
            if (pendingReadMatches(tc, pending, peer.torrent_id, request.piece_index, piece_size, request.block_offset, request.block_length)) return true;
        }
        if (comptime @hasField(@TypeOf(self.*), "disk_scheduler")) {
            if (tc.disk.failure == null) {
                if (tc.session) |sess| {
                    if (sess.layout.pieceSize(request.piece_index)) |ps| {
                        if (request.block_length != 0 and request.block_length <= 128 * 1024) {
                            const served_size: u32 = if (sess.layout.version == .v2)
                                @min(std.mem.alignForward(u32, ps, 16 * 1024), sess.layout.piece_length)
                            else
                                ps;
                            if (@as(u64, request.block_offset) + @as(u64, request.block_length) <= served_size) {
                                const window = seedWindowFor(tc, request.piece_index, ps, served_size, request.block_offset, request.block_length);
                                const now_ms = seedSchedulerNowMs(self);
                                var info: ClippedWindowInfo = .{};
                                clippedWindowInfo(self, tc, request.piece_index, window, now_ms, &info);
                                const lane = if (self.disk_scheduler.enabled) info.lane else .fast_read;
                                if (!probeWindowCounts(self, &info, lane, now_ms)) return false;
                                if (lane == .slow_read and slowReadReserveExceeded(&self.piece_buffer_pool, window.len)) {
                                    while (slowReadReserveExceeded(&self.piece_buffer_pool, window.len)) {
                                        if (!self.seed_cache.evictOneUnreferenced(self)) break;
                                    }
                                    if (self.piece_buffer_pool.live_bytes > 0 and
                                        slowReadReserveExceeded(&self.piece_buffer_pool, window.len))
                                    {
                                        self.piece_buffer_pool.deferrals +|= 1;
                                        return false;
                                    }
                                }
                            }
                        }
                    } else |_| {}
                }
            }
        }
    } else if (self.seed_cache.hasCovering(key, request.block_offset, request.block_length)) return true;
    const pool = &self.piece_buffer_pool;
    if (self.verificationRoom() == 0) return false;
    if (pool.live_bytes < pool.live_limit) return true;
    while (pool.live_bytes >= pool.live_limit) {
        if (!self.seed_cache.evictOneUnreferenced(self)) break;
    }
    if (pool.live_bytes < pool.live_limit) return true;
    pool.deferrals +|= 1;
    return false;
}

/// Answer an already-parsed REQUEST now, or when the upload limit permits it.
fn serveParsedRequest(self: anytype, slot: u16, request: BlockRequest) void {
    const peer = &self.peers[slot];
    if (peer.waiting_requests.items.len == 0 and self.allowance(peer.torrent_id, .upload) > 0 and hasUploadRoom(self, slot, request)) return serveBlock(self, slot, request);
    if (peer.waiting_requests.items.len >= max_waiting_requests) return;
    peer.waiting_requests.append(self.allocator, request) catch return;
    self.requests_wait = true;
}

/// Answer a REQUEST now, or when the upload limit permits it.
pub fn servePieceRequest(self: anytype, slot: u16, payload: []const u8) void {
    serveParsedRequest(self, slot, parseRequest(payload));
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
    serveBlockWithCharge(self, slot, request, true);
}

fn serveBlockWithCharge(self: anytype, slot: u16, request: BlockRequest, charge_upload: bool) void {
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
    if (block_length == 0) return;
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
    if (charge_upload) self.spend(peer.torrent_id, .upload, block_length);

    const needs_check = if (tc.unchecked) |unchecked| unchecked.pieces.has(piece_index) else false;
    const window = seedWindowFor(tc, piece_index, piece_size, served_size, block_offset, block_length);
    const key: DownloadingPieceKey = .{ .torrent_id = peer.torrent_id, .piece_index = piece_index };

    // If piece is cached, queue for batched send (flushed after CQE dispatch)
    if (!needs_check) {
        if (self.seed_cache.getCovering(key, block_offset, block_length)) |cached_piece| {
            queuePieceBlockResponse(self, slot, piece_index, block_offset, block_length, cached_piece) catch |err| {
                log.warn("queue cached piece response", .{ .reason = err });
            };
            return;
        }
    }

    // A peer asks for all blocks of a piece at once, and one read has them all.
    for (self.pending_reads.items) |pending| {
        if (!pendingReadMatches(tc, pending, peer.torrent_id, piece_index, piece_size, block_offset, block_length)) continue;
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

    var clipped_stack: [64]LayoutSpan = undefined;
    var clipped_heap: ?[]LayoutSpan = null;
    defer if (clipped_heap) |buf| self.allocator.free(buf);
    const clipped_storage: []LayoutSpan = if (plan.spans.len <= clipped_stack.len)
        clipped_stack[0..plan.spans.len]
    else blk: {
        clipped_heap = self.allocator.alloc(LayoutSpan, plan.spans.len) catch |err| {
            log.warn("cannot allocate window spans", .{ .piece = piece_index, .reason = err });
            return;
        };
        break :blk clipped_heap.?;
    };
    var clipped_len: usize = 0;
    const window_end: u64 = @as(u64, window.base) + window.len;
    for (plan.spans) |span| {
        const span_start: u64 = span.piece_offset;
        const span_end: u64 = span_start + span.length;
        const lo: u64 = @max(span_start, @as(u64, window.base));
        const hi: u64 = @min(span_end, window_end);
        if (lo >= hi) continue;
        var clipped = span;
        clipped.file_offset += lo - span_start;
        clipped.piece_offset = @intCast(lo - window.base);
        clipped.length = @intCast(hi - lo);
        clipped_storage[clipped_len] = clipped;
        clipped_len += 1;
    }
    const clipped_spans = clipped_storage[0..clipped_len];

    var charges: disk_scheduler.ChargeSet = .{};
    var lane: disk_scheduler.Lane = .fast_read;
    if (comptime @hasField(@TypeOf(self.*), "disk_scheduler")) {
        const now_ms = seedSchedulerNowMs(self);
        if (self.disk_scheduler.enabled) {
            for (clipped_spans) |span| {
                const id = self.disk_scheduler.resolve(
                    disk_io.deviceForFile(self, tc, span.file_index),
                    now_ms,
                );
                if (self.disk_scheduler.classifyRead(id, tc.id, span.file_index, now_ms) == .slow_read) {
                    lane = .slow_read;
                }
            }
        }
        disk_io.addSpanCharges(self, tc, clipped_spans, now_ms, &charges) catch {
            charges.discard(self.allocator);
            log.warn("cannot charge seed read", .{ .piece = piece_index });
            return;
        };
        if (!charges.tryAdmitAll(&self.disk_scheduler, lane, now_ms)) {
            charges.discard(self.allocator);
            if (charge_upload) self.giveBack(peer.torrent_id, .upload, block_length);
            if (peer.waiting_requests.items.len < max_waiting_requests) {
                peer.waiting_requests.append(self.allocator, request) catch {};
                self.requests_wait = true;
            }
            return;
        }
    }

    const piece_buffer = self.createPieceBuffer(window.len) catch |err| {
        // Buffer pool exhausted / OOM: log so this isn't invisible during
        // a seed-side stall investigation. Still recoverable (peer will
        // re-REQUEST); don't drop the connection for a transient pool miss.
        if (comptime @hasField(@TypeOf(self.*), "disk_scheduler")) {
            charges.releaseAll(&self.disk_scheduler, lane, self.allocator);
        } else {
            charges.discard(self.allocator);
        }
        log.warn("cannot create piece buffer", .{ .piece = piece_index, .bytes = window.len, .reason = err });
        return;
    };
    piece_buffer.piece_base = window.base;
    Layout.zeroPadding(clipped_spans, piece_buffer.buf);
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
        .cache_generation = tc.seed_cache_generation,
        .sched_charges = charges,
        .sched_lane = lane,
    }) catch |err| {
        if (comptime @hasField(@TypeOf(self.*), "disk_scheduler")) {
            charges.releaseAll(&self.disk_scheduler, lane, self.allocator);
        } else {
            charges.discard(self.allocator);
        }
        log.warn("cannot queue pending read, releasing buffer", .{ .reason = err });
        self.releasePieceBuffer(piece_buffer);
        return;
    };
    charges = .{};

    var ok = true;
    for (clipped_spans) |span| {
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
            .device = disk_io.deviceForFile(self, tc, span.file_index),
            .fd = fd,
            .offset = span.file_offset,
            .data = .{ .read = piece_buffer.buf[span.piece_offset..][0..span.length] },
            .owner_id = read_id,
            .on_done = ReadSpanDone(@TypeOf(self.*)).call,
            .sched_lane = lane,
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
    const maybe_tc = self.getTorrentContext(entry.torrent_id);
    if (!ok or maybe_tc == null or maybe_tc.?.disk.failure != null) entry.read_failed = true;
    entry.spans_remaining -= 1;
    if (entry.spans_remaining > 0) return;
    releasePendingReadCharges(self, entry);

    const tc = maybe_tc orelse return dropRead(self, read_id);
    if (entry.read_failed) return dropRead(self, read_id);
    if (!entry.stale and tc.seed_cache_generation == entry.cache_generation) {
        if (tc.unchecked) |unchecked| {
            if (unchecked.pieces.has(entry.piece_index)) {
                const piece_size = tc.session.?.layout.pieceSize(entry.piece_index) catch unreachable;
                if (entry.piece_buffer.piece_base != 0 or entry.piece_buffer.buf.len < piece_size) {
                    // A partial window read cannot verify an unchecked piece;
                    // retry as a full-piece read instead of hashing partial data.
                    entry.stale = true;
                } else return startCheck(self, tc, entry);
            }
        }
    }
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
    std.debug.assert(read.piece_buffer.piece_base == 0);
    std.debug.assert(read.piece_buffer.buf.len >= size);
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
    if (read.stale or tc.seed_cache_generation != read.cache_generation) {
        return answerRead(self, read_id);
    }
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

fn removeReadFollowers(self: anytype, read_id: u32) void {
    var i: usize = 0;
    while (i < self.read_followers.items.len) {
        if (self.read_followers.items[i].read_id == read_id) _ = self.read_followers.swapRemove(i) else i += 1;
    }
}

fn dropRead(self: anytype, read_id: u32) void {
    const idx = findPendingSeedReadIndex(self.pending_reads.items, read_id) orelse return;
    var pending = self.pending_reads.swapRemove(idx);
    releasePendingReadCharges(self, &pending);
    self.releasePieceBuffer(pending.piece_buffer);
    removeReadFollowers(self, read_id);
}

fn retryStaleReadRequest(self: anytype, slot: u16, slot_generation: u16, torrent_id: TorrentId, request: BlockRequest) void {
    if (self.slot_generations[slot] != slot_generation) return;
    const peer = &self.peers[slot];
    if (peer.state == .free or peer.state == .disconnecting) return;
    if (peer.torrent_id != torrent_id) return;
    // Upload rate-limit tokens were already charged when the original request
    // entered `serveBlock`; avoid double-charging when retrying immediately.
    if (peer.waiting_requests.items.len == 0 and hasUploadRoom(self, slot, request)) {
        serveBlockWithCharge(self, slot, request, false);
        return;
    }
    if (peer.waiting_requests.items.len >= max_waiting_requests) return;
    peer.waiting_requests.append(self.allocator, request) catch return;
    self.requests_wait = true;
}

fn answerRead(self: anytype, read_id: u32) void {
    const idx = findPendingSeedReadIndex(self.pending_reads.items, read_id) orelse return;
    var pending = self.pending_reads.swapRemove(idx);
    releasePendingReadCharges(self, &pending);

    const tc = self.getTorrentContext(pending.torrent_id);
    const disk_ok = if (tc) |ctx| ctx.disk.failure == null else false;
    if (!disk_ok) {
        // The torrent is gone or its disk failed while the read was in flight.
        self.releasePieceBuffer(pending.piece_buffer);
        removeReadFollowers(self, read_id);
        return;
    }
    if (pending.stale or tc.?.seed_cache_generation != pending.cache_generation) {
        // The cache was invalidated while this read was in flight. Never cache
        // or send its stale bytes; drain its followers and retry every waiter
        // against current storage instead.
        self.releasePieceBuffer(pending.piece_buffer);
        const Follower = @TypeOf(self.read_followers.items[0]);
        var retry_followers: std.ArrayList(Follower) = .empty;
        defer retry_followers.deinit(self.allocator);
        var kept: usize = 0;
        for (self.read_followers.items) |f| {
            if (f.read_id == read_id) {
                retry_followers.append(self.allocator, f) catch {};
            } else {
                self.read_followers.items[kept] = f;
                kept += 1;
            }
        }
        self.read_followers.items.len = kept;

        retryStaleReadRequest(self, pending.slot, pending.slot_generation, pending.torrent_id, .{
            .piece_index = pending.piece_index,
            .block_offset = pending.block_offset,
            .block_length = pending.block_length,
        });
        for (retry_followers.items) |f| {
            retryStaleReadRequest(self, f.slot, f.slot_generation, pending.torrent_id, .{
                .piece_index = pending.piece_index,
                .block_offset = f.block_offset,
                .block_length = f.block_length,
            });
        }
        return;
    }

    // Queue for batched send (flushed after CQE dispatch) while the read's
    // reference is still live, then let the cache take (or drop) that reference.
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

    if (!self.seed_cache.tryPut(self, .{ .torrent_id = pending.torrent_id, .piece_index = pending.piece_index }, pending.piece_buffer)) {
        self.releasePieceBuffer(pending.piece_buffer);
    }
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
        if (r.slot == slot and r.slot_generation == self.slot_generations[slot] and
            r.piece_index == request.piece_index and
            r.block_offset == request.block_offset and r.block_length == request.block_length)
        {
            self.releasePieceBuffer(self.queued_responses.swapRemove(i).piece_buffer);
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

    if (self.queued_responses.items.len == 0) return;

    // Process all queued responses, grouping by slot.
    // Since most responses in a tick are for the same peer, we use a simple
    // approach: sort by slot, then batch consecutive entries.
    // Responses to a peer that is gone are not for the next one in its slot.
    var kept: usize = 0;
    for (self.queued_responses.items) |resp| {
        if (resp.slot_generation != self.slot_generations[resp.slot]) {
            self.releasePieceBuffer(resp.piece_buffer);
            continue;
        }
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
        while (j < items.len and items[j].slot == current_slot and j - i < buffer_pools.max_send_blocks) j += 1;
        const batch = items[i..j];
        const peer = &self.peers[current_slot];

        // Skip if peer disconnected between queueing and flushing
        if (peer.state == .free or peer.state == .disconnecting) {
            i = j;
            continue;
        }

        // uTP peers: route through the uTP byte stream instead of io_uring send.
        const sent = if (peer.transport == .utp)
            submitUtpPieceBatch(self, current_slot, batch)
        else if ((!peer.isEncrypted() and submitPlaintextPieceBatch(self, current_slot, batch)) or
            submitCopiedPieceBatch(self, current_slot, batch))
            batch.len
        else
            0;

        var total_uploaded: u64 = 0;
        for (batch[0..sent]) |resp| total_uploaded += resp.block_length;
        peer.bytes_uploaded_to += total_uploaded;
        self.accountTorrentBytes(peer.torrent_id, 0, total_uploaded);

        for (batch[sent..]) |resp| {
            sendPieceBlock(self, resp.slot, resp.piece_index, resp.block_offset, resp.block_length, resp.piece_buffer);
        }

        i = j;
    }

    dropQueuedResponses(self);
}

pub fn sendPieceBlock(self: anytype, slot: u16, piece_index: u32, block_offset: u32, block_length: u32, piece_buffer: *PieceBuffer) void {
    if (piece_buffer.sliceFor(block_offset, block_length) == null) return;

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
        submitted = submitUtpPieceBatch(self, slot, batch[0..]) == 1;
    } else {
        if (!peer.isEncrypted()) {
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
    try std.testing.expectEqual(2, source.ref_count);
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
        try std.testing.expectEqual(is_right, el.seed_cache.hasAnyWindow(.{ .torrent_id = torrent_id, .piece_index = 0 }));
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
        const cached = el.seed_cache.getCovering(.{ .torrent_id = torrent_id, .piece_index = 0 }, 0, 1);
        try std.testing.expectEqual(is_served, cached != null);
    }
    const block = el.seed_cache.getCovering(.{ .torrent_id = torrent_id, .piece_index = 0 }, 0, 1).?.buf[0 .. 16 * 1024];
    try std.testing.expectEqualStrings("hello", block[0..5]);
    try std.testing.expect(std.mem.allEqual(u8, block[5..], 0));
}

const TestSimIO = @import("sim_io.zig").SimIO;

/// Emulates a blocking `io.tick(1)` in SimIO: when nothing is due now, the
/// wait lasts until the earliest pending completion is due. Only the first
/// tick of an EventLoop pass is such a wait.
const BlockingWait = struct {
    armed: bool = true,

    fn beforeTick(io: *TestSimIO, context: ?*anyopaque) void {
        const self: *BlockingWait = @ptrCast(@alignCast(context.?));
        if (!self.armed) return;
        self.armed = false;
        var earliest: ?u64 = null;
        for (io.pending[0..io.pending_len]) |entry| {
            if (earliest == null or entry.deadline_ns < earliest.?) earliest = entry.deadline_ns;
        }
        const deadline = earliest orelse return;
        if (deadline > io.now_ns) io.now_ns = deadline;
    }
};

/// Takes what the far side of a socketpair has received without advancing
/// simulated time.
fn readSocketBytes(el: anytype, fd: posix.fd_t, out: []u8) !usize {
    const io_interface = @import("io_interface.zig");
    const Reader = struct {
        completion: io_interface.Completion = .{},
        got: usize = 0,

        fn done(context: ?*anyopaque, _: *io_interface.Completion, result: io_interface.Result) io_interface.CallbackAction {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            self.got = result.recv catch 0;
            return .disarm;
        }
    };
    var reader: Reader = .{};
    try el.io.recv(.{ .fd = fd, .buf = out }, &reader.completion, &reader, Reader.done);
    try el.io.tick(0);
    return reader.got;
}

test "a completed skip_checking check sends its block before the loop waits" {
    const SimEventLoop = @import("event_loop.zig").EventLoopOf(TestSimIO);
    const net = @import("net_compat");
    const Session = @import("../torrent/session.zig").Session;
    const Bitfield = @import("../bitfield.zig").Bitfield;
    const UncheckedPieces = @import("unchecked_pieces.zig").UncheckedPieces;
    const allocator = std.testing.allocator;
    const root = @import("../torrent/merkle.zig").pieceHash("hello", 1);

    const metainfo = try std.mem.concat(allocator, u8, &.{
        "d4:infod9:file treed1:ad0:d6:lengthi5e11:pieces root32:", &root,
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

    var el = SimEventLoop.initBareWithIO(allocator, try TestSimIO.init(allocator, .{
        .socket_capacity = 4,
        .hostility = .none,
    }), 0) catch |err|
        return if (err == error.SystemResources) error.SkipZigTest else err;
    defer el.deinit();
    el.clock = @import("event_loop.zig").Clock.simAtSecs(1000);
    el.encryption_mode = .disabled;
    el.hasher = try Hasher.simInit(allocator, 0);
    try el.io.setFileBytes(50, "hello");
    const torrent_id = try el.addTorrentContext(.{
        .session = &session,
        .shared_fds = &.{50},
        .complete_pieces = &complete,
        .unchecked = &unchecked,
        .info_hash = session.metainfo.info_hash,
        .peer_id = @splat('p'),
    });
    const pair = try el.io.createSocketpair();
    defer el.io.closeSocket(pair[1]);
    el.peers[0] = .{
        .fd = pair[0],
        .state = .active_recv_header,
        .torrent_id = torrent_id,
        .address = net.Address.initIp4(.{ 127, 0, 0, 1 }, 6881),
    };
    el.peer_count = 1;
    el.markActivePeer(0);
    el.attachPeerToTorrent(torrent_id, 0);
    el.peer_times[0].last_activity = el.clock.now();

    // The request reads the piece, and the check of the unchecked piece is
    // submitted to the hasher. Its result waits for processHashResults.
    var request: [12]u8 = @splat(0);
    std.mem.writeInt(u32, request[8..12], 5, .big);
    servePieceRequest(&el, 0, &request);
    for (0..4) |_| {
        if (el.hasher.?.hasPendingWork()) break;
        try el.io.tick(1);
    }
    try std.testing.expect(el.hasher.?.hasPendingWork());
    try std.testing.expectEqual(@as(usize, 0), el.queued_responses.items.len);

    try el.submitTimeout(100 * std.time.ns_per_ms);
    var wait: BlockingWait = .{};
    el.io.pre_tick_hook = BlockingWait.beforeTick;
    el.io.pre_tick_ctx = &wait;
    try el.tick();
    el.io.pre_tick_hook = null;
    el.io.pre_tick_ctx = null;

    // The timeout was not what answered the peer.
    try std.testing.expectEqual(@as(u64, 0), el.io.now());
    try std.testing.expectEqual(@as(usize, 0), el.queued_responses.items.len);
    try std.testing.expect(unchecked.pieces.has(0) == false);
    var received: [64]u8 = undefined;
    const got = try readSocketBytes(&el, pair[1], &received);
    try std.testing.expectEqual(@as(usize, 18), got);
    try std.testing.expectEqual(@as(u8, 7), received[4]);
    try std.testing.expectEqualStrings("hello", received[13..18]);
}

test "a waiting request released by tokens sends its block before the loop waits" {
    const SimEventLoop = @import("event_loop.zig").EventLoopOf(TestSimIO);
    const net = @import("net_compat");
    const Session = @import("../torrent/session.zig").Session;
    const Bitfield = @import("../bitfield.zig").Bitfield;
    const allocator = std.testing.allocator;
    const block_len: u32 = 16 * 1024;

    const metainfo = "d4:infod6:lengthi16384e4:name1:a12:piece lengthi16384e6:pieces20:" ++
        @as([20]u8, @splat('h')) ++ "ee";
    const session = try Session.load(allocator, metainfo, "/tmp");
    defer session.deinit(allocator);
    var complete = try Bitfield.init(allocator, 1);
    defer complete.deinit(allocator);
    try complete.set(0);

    var el = SimEventLoop.initBareWithIO(allocator, try TestSimIO.init(allocator, .{
        .socket_capacity = 4,
        .hostility = .none,
    }), 0) catch |err|
        return if (err == error.SystemResources) error.SkipZigTest else err;
    defer el.deinit();
    el.clock = @import("event_loop.zig").Clock.simAtSecs(1000);
    el.encryption_mode = .disabled;
    const file_bytes = try allocator.alloc(u8, block_len);
    defer allocator.free(file_bytes);
    @memset(file_bytes, 'a');
    try el.io.setFileBytes(50, file_bytes);
    const torrent_id = try el.addTorrentContext(.{
        .session = &session,
        .shared_fds = &.{50},
        .complete_pieces = &complete,
        .info_hash = session.metainfo.info_hash,
        .peer_id = @splat('p'),
    });
    const pair = try el.io.createSocketpair();
    defer el.io.closeSocket(pair[1]);
    el.peers[0] = .{
        .fd = pair[0],
        .state = .active_recv_header,
        .torrent_id = torrent_id,
        .address = net.Address.initIp4(.{ 127, 0, 0, 1 }, 6881),
    };
    el.peer_count = 1;
    el.markActivePeer(0);
    el.attachPeerToTorrent(torrent_id, 0);
    el.peer_times[0].last_activity = el.clock.now();

    const cached = try el.createPieceBuffer(block_len);
    @memset(cached.buf, 'a');
    try std.testing.expect(el.seed_cache.tryPut(&el, .{ .torrent_id = torrent_id, .piece_index = 0 }, cached));

    // No upload tokens now; the request waits for them.
    el.setTorrentUlLimit(torrent_id, block_len);
    el.spend(torrent_id, .upload, block_len);
    try std.testing.expectEqual(@as(u64, 0), el.allowance(torrent_id, .upload));
    var request: [12]u8 = @splat(0);
    std.mem.writeInt(u32, request[8..12], block_len, .big);
    servePieceRequest(&el, 0, &request);
    try std.testing.expectEqual(@as(usize, 1), el.peers[0].waiting_requests.items.len);
    try std.testing.expectEqual(@as(usize, 0), el.queued_responses.items.len);

    // One second earns the tokens of the 16 KiB block.
    el.clock.advanceSecs(1);
    try el.submitTimeout(100 * std.time.ns_per_ms);
    var wait: BlockingWait = .{};
    el.io.pre_tick_hook = BlockingWait.beforeTick;
    el.io.pre_tick_ctx = &wait;
    try el.tick();
    el.io.pre_tick_hook = null;
    el.io.pre_tick_ctx = null;

    try std.testing.expectEqual(@as(u64, 0), el.io.now());
    try std.testing.expectEqual(@as(usize, 0), el.peers[0].waiting_requests.items.len);
    try std.testing.expectEqual(@as(usize, 0), el.queued_responses.items.len);
    const received = try allocator.alloc(u8, 13 + block_len);
    defer allocator.free(received);
    const got = try readSocketBytes(&el, pair[1], received);
    try std.testing.expectEqual(@as(usize, 13 + block_len), got);
    try std.testing.expectEqual(@as(u8, 7), received[4]);
    try std.testing.expect(std.mem.allEqual(u8, received[13..], 'a'));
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
    try std.testing.expectEqual(16384, el.piece_buffer_pool.peak_bytes);
    try std.testing.expectEqual(1, el.piece_buffer_pool.deferrals);
}

/// A seeder of torrents of one block each. Slot 0 asks for them, but no peer is
/// there to get the answers.
const TestSeeds = struct {
    const SimIO = @import("sim_io.zig").SimIO;
    const EL = @import("event_loop.zig").EventLoopOf(SimIO);
    const Session = @import("../torrent/session.zig").Session;
    const Bitfield = @import("../bitfield.zig").Bitfield;
    const block_len = 16 * 1024;

    el: EL,
    sessions: [3]Session,
    complete: Bitfield,
    ids: [3]u32,

    fn create() !*TestSeeds {
        const allocator = std.testing.allocator;
        const self = try allocator.create(TestSeeds);
        self.el = try EL.initBareWithIO(allocator, try SimIO.init(allocator, .{}), 0);
        self.complete = try Bitfield.init(allocator, 1);
        try self.complete.set(0);
        inline for (&self.sessions, &self.ids, .{ "a", "b", "c" }, 50..) |*session, *id, name, fd| {
            session.* = try Session.load(allocator, "d4:infod6:lengthi16384e4:name1:" ++ name ++ "12:piece lengthi16384e6:pieces20:" ++ @as([20]u8, @splat('h')) ++ "ee", "/tmp");
            try self.el.io.setFileBytes(fd, &@as([block_len]u8, @splat(name[0])));
            id.* = try self.el.addTorrentContext(.{
                .session = session,
                .shared_fds = &.{fd},
                .complete_pieces = &self.complete,
                .info_hash = session.metainfo.info_hash,
                .peer_id = @splat('p'),
            });
        }
        return self;
    }

    fn destroy(self: *TestSeeds) void {
        self.el.deinit();
        for (&self.sessions) |*session| session.deinit(std.testing.allocator);
        self.complete.deinit(std.testing.allocator);
        std.testing.allocator.destroy(self);
    }

    /// Reads the piece of a torrent. The answer waits for the next flush.
    fn read(self: *TestSeeds, torrent: usize) !void {
        self.el.peers[0].torrent_id = self.ids[torrent];
        var request: [12]u8 = @splat(0);
        std.mem.writeInt(u32, request[8..12], block_len, .big);
        servePieceRequest(&self.el, 0, &request);
        try std.testing.expectEqual(1, self.el.pending_reads.items.len);
        while (self.el.pending_reads.items.len > 0) try self.el.io.tick(1);
        try std.testing.expect(self.el.seed_cache.hasAnyWindow(.{ .torrent_id = self.ids[torrent], .piece_index = 0 }));
    }
};

test "a removed torrent gives back its cached piece, and others can still upload" {
    const seeds = try TestSeeds.create();
    defer seeds.destroy();
    const el = &seeds.el;
    const pool = &el.piece_buffer_pool;
    pool.live_limit = 2 * TestSeeds.block_len;
    try seeds.read(0);
    flushQueuedResponses(el);
    try std.testing.expectEqual(@as(usize, TestSeeds.block_len), pool.live_bytes);

    el.removeTorrent(seeds.ids[0]);
    el.peers[0].torrent_id = seeds.ids[1];
    try std.testing.expect(hasUploadRoom(el, 0, .{ .piece_index = 0, .block_offset = 0, .block_length = TestSeeds.block_len }));
    try std.testing.expectEqual(0, pool.live_bytes);
    try seeds.read(1);
    flushQueuedResponses(el);
    el.removeTorrent(seeds.ids[1]);
    try std.testing.expectEqual(0, pool.live_bytes);
}

test "displaced cached pieces live until their answers are sent, also if the torrent goes" {
    for ([_]bool{ false, true }) |has_other_peer| {
        const seeds = try TestSeeds.create();
        defer seeds.destroy();
        const el = &seeds.el;
        const pool = &el.piece_buffer_pool;
        // Allow three live buffers, but only one cache entry (cap = limit/2),
        // so each read displaces the previous cached piece.
        pool.live_limit = 3 * TestSeeds.block_len;
        for (0..3) |i| try seeds.read(i);
        el.removeTorrent(seeds.ids[2]);
        try std.testing.expectEqual(3 * TestSeeds.block_len, pool.live_bytes);
        for (el.queued_responses.items, "abc") |response, byte| {
            try std.testing.expect(std.mem.allEqual(u8, response.piece_buffer.buf, byte));
        }
        if (has_other_peer) el.slot_generations[0] +%= 1;
        flushQueuedResponses(el);
        try std.testing.expectEqual(0, pool.live_bytes);
    }
}

test "one send has no more parts than the kernel takes" {
    const SimIO = @import("sim_io.zig").SimIO;
    var el = try @import("event_loop.zig").EventLoopOf(SimIO).initBareWithIO(std.testing.allocator, try SimIO.init(std.testing.allocator, .{}), 0);
    defer el.deinit();
    const torrent_id = try el.addTorrentContext(.{ .shared_fds = &.{}, .info_hash = @splat(1), .peer_id = @splat(2) });
    el.peers[0] = .{ .state = .active_recv_header, .torrent_id = torrent_id };
    // Only what is queued behind this is looked at.
    el.peers[0].send_stalled = true;
    const piece = try el.createPieceBuffer(1300);
    defer el.releasePieceBuffer(piece);
    for (0..1300) |i| try queuePieceBlockResponse(&el, 0, 0, @intCast(i), 1, piece);
    flushQueuedResponses(&el);
    var parts: usize = 0;
    for (el.pending_sends.items) |ps| {
        try std.testing.expect(ps.storage.vectored.msg.iovlen <= std.posix.IOV_MAX);
        parts += ps.storage.vectored.msg.iovlen;
    }
    try std.testing.expectEqual(2 * 1300, parts);
    el.removePeer(0);
}

test "a cancel leaves the answers for an earlier peer of the slot alone" {
    const seeds = try TestSeeds.create();
    defer seeds.destroy();
    const el = &seeds.el;
    el.clock = .simAtSecs(1000);
    try seeds.read(0);
    try std.testing.expectEqual(1, el.queued_responses.items.len);

    // The next peer is of another torrent, with a limit.
    el.slot_generations[0] +%= 1;
    el.peers[0].torrent_id = seeds.ids[1];
    el.setTorrentUlLimit(seeds.ids[1], 100_000);
    el.spend(seeds.ids[1], .upload, 50_000);
    var cancel: [12]u8 = @splat(0);
    std.mem.writeInt(u32, cancel[8..12], TestSeeds.block_len, .big);
    cancelQueuedResponse(el, 0, &cancel);
    try std.testing.expectEqual(50_000, el.allowance(seeds.ids[1], .upload));
    try std.testing.expectEqual(1, el.queued_responses.items.len);
    flushQueuedResponses(el);
    try std.testing.expectEqual(0, el.queued_responses.items.len);
}

test "interleaved multi-peer requests hit the cache without extra disk reads" {
    const allocator = std.testing.allocator;
    const SimIO = @import("sim_io.zig").SimIO;
    const SimEventLoop = @import("event_loop.zig").EventLoopOf(SimIO);
    const Session = @import("../torrent/session.zig").Session;
    const Bitfield = @import("../bitfield.zig").Bitfield;

    const piece_len: u32 = 16 * 1024;
    const piece_count = 8;
    const total_len = piece_len * piece_count;
    const hashes: [20 * piece_count]u8 = @splat('h');
    const metainfo = try std.mem.concat(allocator, u8, &.{
        "d4:infod6:lengthi131072e4:name1:p12:piece lengthi16384e6:pieces160:", &hashes, "ee",
    });
    defer allocator.free(metainfo);
    const session = try Session.load(allocator, metainfo, "/tmp");
    defer session.deinit(allocator);
    var complete = try Bitfield.init(allocator, piece_count);
    defer complete.deinit(allocator);
    for (0..piece_count) |i| try complete.set(@intCast(i));

    var el = SimEventLoop.initBareWithIO(allocator, try SimIO.init(allocator, .{}), 0) catch |err|
        return if (err == error.SystemResources) error.SkipZigTest else err;
    defer el.deinit();
    const file_bytes = try allocator.alloc(u8, total_len);
    defer allocator.free(file_bytes);
    for (file_bytes, 0..) |*byte, i| byte.* = @intCast(i % 251);
    try el.io.setFileBytes(50, file_bytes);
    const torrent_id = try el.addTorrentContext(.{
        .session = &session,
        .shared_fds = &.{50},
        .complete_pieces = &complete,
        .info_hash = session.metainfo.info_hash,
        .peer_id = @splat('p'),
    });
    for (0..piece_count) |slot| el.peers[slot].torrent_id = torrent_id;

    // Every peer asks for its own piece: all 8 are distinct misses.
    for (0..piece_count) |slot| {
        var request: [12]u8 = @splat(0);
        std.mem.writeInt(u32, request[0..4], @intCast(slot), .big);
        std.mem.writeInt(u32, request[8..12], piece_len, .big);
        servePieceRequest(&el, @intCast(slot), &request);
    }
    try std.testing.expectEqual(@as(usize, piece_count), el.pending_reads.items.len);
    while (el.pending_reads.items.len > 0) try el.io.tick(1);
    flushQueuedResponses(&el);
    try std.testing.expectEqual(@as(u8, piece_count), el.seed_cache.count);
    try std.testing.expectEqual(@as(u64, piece_count), el.seed_cache.misses);
    try std.testing.expectEqual(@as(u64, 0), el.seed_cache.hits);
    try std.testing.expectEqual(@as(usize, 0), el.queued_responses.items.len);

    // Interleaved sub-block requests hit all 8 cached pieces with no reads.
    const half = piece_len / 2;
    for (0..3) |round| {
        for (0..piece_count) |slot| {
            var request: [12]u8 = @splat(0);
            std.mem.writeInt(u32, request[0..4], @intCast(slot), .big);
            std.mem.writeInt(u32, request[4..8], if (round % 2 == 0) 0 else half, .big);
            std.mem.writeInt(u32, request[8..12], half, .big);
            servePieceRequest(&el, @intCast(slot), &request);
        }
        try std.testing.expectEqual(@as(usize, 0), el.pending_reads.items.len);
    }
    try std.testing.expectEqual(@as(u64, piece_count), el.seed_cache.misses);
    try std.testing.expectEqual(@as(u64, 3 * piece_count), el.seed_cache.hits);
    flushQueuedResponses(&el);
    try std.testing.expectEqual(@as(u8, piece_count), el.seed_cache.count);
    try std.testing.expectEqual(@as(usize, piece_count * 16 * 1024), el.piece_buffer_pool.live_bytes);
}

test "put replaces an existing key without leaking refcounts or duplicating entries" {
    var el = try EventLoop.initBare(std.testing.allocator, 0);
    defer el.deinit();
    const key: DownloadingPieceKey = .{ .torrent_id = 7, .piece_index = 3 };

    const first = try el.createPieceBuffer(1024);
    const first_storage = first.storage.len;
    first.buf[0] = 'a';
    try std.testing.expect(el.seed_cache.tryPut(&el, key, first));
    try std.testing.expectEqual(@as(u8, 1), el.seed_cache.count);
    try std.testing.expectEqual(first_storage, el.seed_cache.cached_bytes);
    try std.testing.expectEqual(@as(u32, 1), first.ref_count);

    const second = try el.createPieceBuffer(1024);
    const second_storage = second.storage.len;
    second.buf[0] = 'b';
    try std.testing.expect(el.seed_cache.tryPut(&el, key, second));
    try std.testing.expectEqual(@as(u8, 1), el.seed_cache.count);
    try std.testing.expectEqual(second_storage, el.seed_cache.cached_bytes);
    try std.testing.expectEqual(@as(u32, 0), first.ref_count);
    try std.testing.expectEqual(@as(u32, 1), second.ref_count);
    try std.testing.expectEqual(second_storage, el.piece_buffer_pool.live_bytes);
    try std.testing.expect(el.seed_cache.getCovering(key, 0, 1) == second);
    try std.testing.expectEqual(@as(u64, 1), el.seed_cache.hits);

    el.seed_cache.dropAll(&el);
    try std.testing.expectEqual(@as(usize, 0), el.piece_buffer_pool.live_bytes);
    try std.testing.expectEqual(@as(usize, 0), el.seed_cache.cached_bytes);
}

test "cache evicts least recently used entries by budget and keeps referenced buffers alive" {
    var el = try EventLoop.initBare(std.testing.allocator, 0);
    defer el.deinit();
    const class_len = 16 * 1024;
    el.piece_buffer_pool.live_limit = 4 * class_len;

    const a = try el.createPieceBuffer(1024);
    const b = try el.createPieceBuffer(1024);
    try std.testing.expectEqual(class_len, a.storage.len);
    try std.testing.expect(el.seed_cache.tryPut(&el, .{ .torrent_id = 1, .piece_index = 0 }, a));
    try std.testing.expect(el.seed_cache.tryPut(&el, .{ .torrent_id = 1, .piece_index = 1 }, b));
    try std.testing.expectEqual(@as(u8, 2), el.seed_cache.count);
    // Touch a so b becomes the least recently used entry.
    try std.testing.expect(el.seed_cache.getCovering(.{ .torrent_id = 1, .piece_index = 0 }, 0, 1) == a);
    // Keep b alive through another holder (like a queued response).
    el.retainPieceBuffer(b);

    const c = try el.createPieceBuffer(1024);
    try std.testing.expect(el.seed_cache.tryPut(&el, .{ .torrent_id = 1, .piece_index = 2 }, c));
    try std.testing.expectEqual(@as(u8, 2), el.seed_cache.count);
    try std.testing.expect(el.seed_cache.hasAnyWindow(.{ .torrent_id = 1, .piece_index = 0 }));
    try std.testing.expect(!el.seed_cache.hasAnyWindow(.{ .torrent_id = 1, .piece_index = 1 }));
    try std.testing.expect(el.seed_cache.hasAnyWindow(.{ .torrent_id = 1, .piece_index = 2 }));
    try std.testing.expectEqual(@as(u32, 1), b.ref_count);
    try std.testing.expectEqual(@as(usize, 3 * class_len), el.piece_buffer_pool.live_bytes);
    el.releasePieceBuffer(b);
    try std.testing.expectEqual(@as(usize, 2 * class_len), el.piece_buffer_pool.live_bytes);

    // A buffer alone over the byte budget is refused without touching the cache.
    el.seed_cache.dropAll(&el);
    el.piece_buffer_pool.live_limit = 2 * class_len - 1;
    const d = try el.createPieceBuffer(1024);
    try std.testing.expect(!el.seed_cache.tryPut(&el, .{ .torrent_id = 2, .piece_index = 0 }, d));
    try std.testing.expectEqual(@as(u8, 0), el.seed_cache.count);
    try std.testing.expectEqual(@as(usize, 0), el.seed_cache.cached_bytes);
    try std.testing.expectEqual(@as(usize, class_len), el.piece_buffer_pool.live_bytes);
    el.releasePieceBuffer(d);
    try std.testing.expectEqual(@as(usize, 0), el.piece_buffer_pool.live_bytes);

    // One entry at the cap fills it; the next evicts the LRU entry.
    el.piece_buffer_pool.live_limit = 2 * class_len;
    const e = try el.createPieceBuffer(1024);
    try std.testing.expect(el.seed_cache.tryPut(&el, .{ .torrent_id = 2, .piece_index = 0 }, e));
    const f = try el.createPieceBuffer(1024);
    try std.testing.expect(el.seed_cache.tryPut(&el, .{ .torrent_id = 2, .piece_index = 1 }, f));
    try std.testing.expectEqual(@as(u8, 1), el.seed_cache.count);
    try std.testing.expect(!el.seed_cache.hasAnyWindow(.{ .torrent_id = 2, .piece_index = 0 }));
    try std.testing.expect(el.seed_cache.hasAnyWindow(.{ .torrent_id = 2, .piece_index = 1 }));
    try std.testing.expectEqual(@as(usize, class_len), el.seed_cache.cached_bytes);
    try std.testing.expectEqual(@as(usize, class_len), el.piece_buffer_pool.live_bytes);
    el.seed_cache.dropAll(&el);
    try std.testing.expectEqual(@as(usize, 0), el.piece_buffer_pool.live_bytes);
}

test "removeTorrent drops all and only that torrent's cached pieces" {
    const seeds = try TestSeeds.create();
    defer seeds.destroy();
    const el = &seeds.el;
    const a0 = try el.createPieceBuffer(1024);
    const a1 = try el.createPieceBuffer(1024);
    const b0 = try el.createPieceBuffer(1024);
    try std.testing.expect(el.seed_cache.tryPut(el, .{ .torrent_id = seeds.ids[0], .piece_index = 0 }, a0));
    try std.testing.expect(el.seed_cache.tryPut(el, .{ .torrent_id = seeds.ids[0], .piece_index = 1 }, a1));
    try std.testing.expect(el.seed_cache.tryPut(el, .{ .torrent_id = seeds.ids[1], .piece_index = 0 }, b0));
    try std.testing.expectEqual(@as(u8, 3), el.seed_cache.count);

    el.removeTorrent(seeds.ids[0]);
    try std.testing.expectEqual(@as(u8, 1), el.seed_cache.count);
    try std.testing.expect(!el.seed_cache.hasAnyWindow(.{ .torrent_id = seeds.ids[0], .piece_index = 0 }));
    try std.testing.expect(!el.seed_cache.hasAnyWindow(.{ .torrent_id = seeds.ids[0], .piece_index = 1 }));
    try std.testing.expect(el.seed_cache.hasAnyWindow(.{ .torrent_id = seeds.ids[1], .piece_index = 0 }));
    try std.testing.expect(el.seed_cache.getCovering(.{ .torrent_id = seeds.ids[1], .piece_index = 0 }, 0, 1) == b0);
    try std.testing.expectEqual(@as(usize, 16 * 1024), el.piece_buffer_pool.live_bytes);

    el.removeTorrent(seeds.ids[1]);
    try std.testing.expectEqual(@as(u8, 0), el.seed_cache.count);
    try std.testing.expectEqual(@as(usize, 0), el.piece_buffer_pool.live_bytes);
}

test "cache-only budget pressure is evicted by hasUploadRoom without deadlock" {
    var el = try EventLoop.initBare(std.testing.allocator, 0);
    defer el.deinit();
    const class_len = 16 * 1024;
    el.piece_buffer_pool.live_limit = 128 << 20;

    const a = try el.createPieceBuffer(1024);
    const b = try el.createPieceBuffer(1024);
    try std.testing.expect(el.seed_cache.tryPut(&el, .{ .torrent_id = 1, .piece_index = 0 }, a));
    try std.testing.expect(el.seed_cache.tryPut(&el, .{ .torrent_id = 1, .piece_index = 1 }, b));
    try std.testing.expectEqual(@as(usize, 2 * class_len), el.piece_buffer_pool.live_bytes);

    // Lower the limit so that the cache alone fills the pool budget.
    el.piece_buffer_pool.live_limit = class_len;
    el.peers[0].torrent_id = 1;
    const request: BlockRequest = .{ .piece_index = 3, .block_offset = 0, .block_length = 1024 };
    try std.testing.expect(hasUploadRoom(&el, 0, request));
    try std.testing.expectEqual(@as(u8, 0), el.seed_cache.count);
    try std.testing.expectEqual(@as(usize, 0), el.piece_buffer_pool.live_bytes);
    try std.testing.expectEqual(@as(u64, 0), el.piece_buffer_pool.deferrals);

    // A still-referenced cache entry keeps pressure until it is released.
    el.piece_buffer_pool.live_limit = 128 << 20;
    const x = try el.createPieceBuffer(1024);
    const y = try el.createPieceBuffer(1024);
    try std.testing.expect(el.seed_cache.tryPut(&el, .{ .torrent_id = 1, .piece_index = 4 }, x));
    try std.testing.expect(el.seed_cache.tryPut(&el, .{ .torrent_id = 1, .piece_index = 5 }, y));
    el.retainPieceBuffer(x);
    el.piece_buffer_pool.live_limit = class_len;
    try std.testing.expect(!hasUploadRoom(&el, 0, request));
    try std.testing.expectEqual(@as(u64, 1), el.piece_buffer_pool.deferrals);
    try std.testing.expectEqual(@as(u8, 1), el.seed_cache.count);
    try std.testing.expectEqual(@as(usize, class_len), el.piece_buffer_pool.live_bytes);
    el.releasePieceBuffer(x);
    try std.testing.expect(hasUploadRoom(&el, 0, request));
    try std.testing.expectEqual(@as(u8, 0), el.seed_cache.count);
    try std.testing.expectEqual(@as(usize, 0), el.piece_buffer_pool.live_bytes);
}

test "a live recheck invalidates cached bytes and the repaired piece is re-read" {
    const seeds = try TestSeeds.create();
    defer seeds.destroy();
    const el = &seeds.el;
    const key: DownloadingPieceKey = .{ .torrent_id = seeds.ids[0], .piece_index = 0 };

    try seeds.read(0);
    flushQueuedResponses(el);
    try std.testing.expect(el.seed_cache.getCovering(key, 0, 1) != null);
    try std.testing.expectEqual(@as(u8, 'a'), el.seed_cache.getCovering(key, 0, 1).?.buf[0]);

    const repaired: [TestSeeds.block_len]u8 = @splat('z');
    try el.io.setFileBytes(50, &repaired);
    const have = @import("have.zig");
    have.noteRecheck(el, seeds.ids[0], &seeds.complete, &seeds.complete);
    try std.testing.expect(!el.seed_cache.hasAnyWindow(key));
    try std.testing.expectEqual(@as(u8, 0), el.seed_cache.count);
    try std.testing.expectEqual(@as(usize, 0), el.piece_buffer_pool.live_bytes);

    // Serving again reads the repaired bytes instead of returning stale ones.
    try seeds.read(0);
    flushQueuedResponses(el);
    try std.testing.expect(el.seed_cache.getCovering(key, 0, 1) != null);
    try std.testing.expectEqual(@as(u8, 'z'), el.seed_cache.getCovering(key, 0, 1).?.buf[0]);
}

test "a late read completion after invalidation does not repopulate the cache" {
    const seeds = try TestSeeds.create();
    defer seeds.destroy();
    const el = &seeds.el;
    const key: DownloadingPieceKey = .{ .torrent_id = seeds.ids[0], .piece_index = 0 };
    const tc = el.getTorrentContext(seeds.ids[0]).?;
    const class_len = 16 * 1024;

    const buf = try el.createPieceBuffer(1024);
    try el.pending_reads.append(std.testing.allocator, .{
        .read_id = 1,
        .torrent_id = seeds.ids[0],
        .slot = 0,
        .piece_index = 0,
        .block_offset = 0,
        .block_length = 1024,
        .piece_buffer = buf,
        .spans_remaining = 0,
        .slot_generation = el.slot_generations[0],
        .cache_generation = tc.seed_cache_generation,
    });
    el.invalidateSeedCacheForTorrent(seeds.ids[0]);
    try std.testing.expectEqual(@as(u32, 1), tc.seed_cache_generation);
    answerRead(el, 1);
    try std.testing.expect(!el.seed_cache.hasAnyWindow(key));
    try std.testing.expectEqual(@as(u8, 0), el.seed_cache.count);
    flushQueuedResponses(el);
    try std.testing.expectEqual(@as(usize, 0), el.piece_buffer_pool.live_bytes);

    // A read completing after a disk failure is dropped without serving.
    tc.disk.failure = .{ .operation = .read, .err = error.InputOutput, .piece_index = 0 };
    const failed_buf = try el.createPieceBuffer(1024);
    try el.pending_reads.append(std.testing.allocator, .{
        .read_id = 2,
        .torrent_id = seeds.ids[0],
        .slot = 0,
        .piece_index = 0,
        .block_offset = 0,
        .block_length = 1024,
        .piece_buffer = failed_buf,
        .spans_remaining = 0,
        .slot_generation = el.slot_generations[0],
        .cache_generation = tc.seed_cache_generation,
    });
    try std.testing.expectEqual(@as(usize, class_len), el.piece_buffer_pool.live_bytes);
    answerRead(el, 2);
    try std.testing.expectEqual(@as(usize, 0), el.queued_responses.items.len);
    try std.testing.expectEqual(@as(usize, 0), el.piece_buffer_pool.live_bytes);
}

test "replacing a key with a larger buffer enforces the cache byte budget" {
    var el = try EventLoop.initBare(std.testing.allocator, 0);
    defer el.deinit();
    const class_len = 16 * 1024;
    el.piece_buffer_pool.live_limit = 10 * class_len; // cap = 5 * class_len
    const cap = SeedPieceCache.maxCacheBytes(el.piece_buffer_pool.live_limit);
    try std.testing.expectEqual(@as(usize, 5 * class_len), cap);

    const a = try el.createPieceBuffer(1024);
    const b = try el.createPieceBuffer(1024);
    const c = try el.createPieceBuffer(1024);
    try std.testing.expect(el.seed_cache.tryPut(&el, .{ .torrent_id = 1, .piece_index = 0 }, a));
    try std.testing.expect(el.seed_cache.tryPut(&el, .{ .torrent_id = 1, .piece_index = 1 }, b));
    try std.testing.expect(el.seed_cache.tryPut(&el, .{ .torrent_id = 1, .piece_index = 2 }, c));
    try std.testing.expectEqual(@as(u8, 3), el.seed_cache.count);

    // 50_000 bytes gets a 64 KiB storage class. Replacing key 0 evicts its old
    // 16 KiB entry, then one of the remaining LRU entries to fit 80 KiB <= cap.
    const big = try el.createPieceBuffer(50_000);
    try std.testing.expectEqual(@as(usize, 4 * class_len), big.storage.len);
    try std.testing.expect(el.seed_cache.tryPut(&el, .{ .torrent_id = 1, .piece_index = 0 }, big));
    try std.testing.expectEqual(@as(u8, 2), el.seed_cache.count);
    try std.testing.expectEqual(cap, el.seed_cache.cached_bytes);
    try std.testing.expect(el.seed_cache.cached_bytes <= cap);
    try std.testing.expect(el.seed_cache.hasAnyWindow(.{ .torrent_id = 1, .piece_index = 0 }));
    try std.testing.expect(!el.seed_cache.hasAnyWindow(.{ .torrent_id = 1, .piece_index = 1 }));
    try std.testing.expect(el.seed_cache.hasAnyWindow(.{ .torrent_id = 1, .piece_index = 2 }));
    try std.testing.expect(el.seed_cache.getCovering(.{ .torrent_id = 1, .piece_index = 0 }, 0, 1) == big);
    try std.testing.expectEqual(cap, el.piece_buffer_pool.live_bytes);

    el.seed_cache.dropAll(&el);
    try std.testing.expectEqual(@as(usize, 0), el.piece_buffer_pool.live_bytes);
}

test "the cache enforces its 16-entry slot cap" {
    var el = try EventLoop.initBare(std.testing.allocator, 0);
    defer el.deinit();
    const class_len = 16 * 1024;
    for (0..SeedPieceCache.max_entries + 1) |i| {
        const buf = try el.createPieceBuffer(1024);
        try std.testing.expect(el.seed_cache.tryPut(&el, .{ .torrent_id = 1, .piece_index = @intCast(i) }, buf));
    }
    try std.testing.expectEqual(@as(u8, SeedPieceCache.max_entries), el.seed_cache.count);
    try std.testing.expect(!el.seed_cache.hasAnyWindow(.{ .torrent_id = 1, .piece_index = 0 }));
    for (1..SeedPieceCache.max_entries + 1) |i| {
        try std.testing.expect(el.seed_cache.hasAnyWindow(.{ .torrent_id = 1, .piece_index = @intCast(i) }));
    }
    try std.testing.expectEqual(@as(usize, SeedPieceCache.max_entries * class_len), el.seed_cache.cached_bytes);
    try std.testing.expectEqual(@as(usize, SeedPieceCache.max_entries * class_len), el.piece_buffer_pool.live_bytes);
    el.seed_cache.dropAll(&el);
    try std.testing.expectEqual(@as(usize, 0), el.piece_buffer_pool.live_bytes);
}

test "Phase 3 shutdown releases cached, queued and pending-read buffers" {
    var el = try EventLoop.initBare(std.testing.allocator, 0);
    defer el.deinit();
    const class_len = 16 * 1024;

    const c1 = try el.createPieceBuffer(1024);
    const c2 = try el.createPieceBuffer(1024);
    try std.testing.expect(el.seed_cache.tryPut(&el, .{ .torrent_id = 1, .piece_index = 0 }, c1));
    try std.testing.expect(el.seed_cache.tryPut(&el, .{ .torrent_id = 1, .piece_index = 1 }, c2));

    const q1 = try el.createPieceBuffer(1024);
    try queuePieceBlockResponse(&el, 0, 0, 0, 1024, q1);
    el.releasePieceBuffer(q1);
    try queuePieceBlockResponse(&el, 1, 0, 0, 1024, c1);

    const r1 = try el.createPieceBuffer(1024);
    try el.pending_reads.append(std.testing.allocator, .{
        .read_id = 1,
        .torrent_id = 1,
        .slot = 0,
        .piece_index = 0,
        .block_offset = 0,
        .block_length = 1024,
        .piece_buffer = r1,
        .spans_remaining = 1,
        .slot_generation = el.slot_generations[0],
    });
    try std.testing.expectEqual(@as(usize, 4 * class_len), el.piece_buffer_pool.live_bytes);

    // Phase 3 order in EventLoop.deinit.
    el.seed_cache.dropAll(&el);
    dropQueuedResponses(&el);
    for (el.pending_reads.items) |pr| el.releasePieceBuffer(pr.piece_buffer);
    el.pending_reads.clearRetainingCapacity();

    try std.testing.expectEqual(@as(usize, 0), el.piece_buffer_pool.live_bytes);
    try std.testing.expectEqual(@as(usize, 0), el.queued_responses.items.len);
    try std.testing.expectEqual(@as(usize, 0), el.pending_reads.items.len);
    try std.testing.expectEqual(@as(usize, 0), el.seed_cache.cached_bytes);
}

test "a stale in-flight read is not delivered or coalesced after invalidation" {
    const seeds = try TestSeeds.create();
    defer seeds.destroy();
    const el = &seeds.el;
    const torrent_id = seeds.ids[0];
    const piece_len = TestSeeds.block_len;
    const class_len = 16 * 1024;

    // Peer 0 has a read of piece 0 already in flight with the old bytes.
    el.peers[0] = .{ .state = .active_recv_header, .torrent_id = torrent_id };
    const old_buf = try el.createPieceBuffer(piece_len);
    @memset(old_buf.buf, 'a');
    try el.pending_reads.append(std.testing.allocator, .{
        .read_id = 100,
        .torrent_id = torrent_id,
        .slot = 0,
        .piece_index = 0,
        .block_offset = 0,
        .block_length = piece_len,
        .piece_buffer = old_buf,
        .spans_remaining = 1,
        .slot_generation = el.slot_generations[0],
        .cache_generation = el.getTorrentContext(torrent_id).?.seed_cache_generation,
    });

    // The disk is repaired and the cache invalidated before that read ends.
    const repaired: [piece_len]u8 = @splat('n');
    try el.io.setFileBytes(50, &repaired);
    el.invalidateSeedCacheForTorrent(torrent_id);
    try std.testing.expectEqual(@as(u32, 1), el.getTorrentContext(torrent_id).?.seed_cache_generation);

    // Peer 1 asks after invalidation: it must not coalesce onto the stale read.
    el.peers[1] = .{ .state = .active_recv_header, .torrent_id = torrent_id };
    var request: [12]u8 = @splat(0);
    std.mem.writeInt(u32, request[8..12], piece_len, .big);
    servePieceRequest(el, 1, &request);
    try std.testing.expectEqual(@as(usize, 2), el.pending_reads.items.len);
    try std.testing.expectEqual(@as(usize, 0), el.read_followers.items.len);
    var fresh_id: u32 = 0;
    for (el.pending_reads.items) |pending| {
        if (pending.read_id != 100) {
            fresh_id = pending.read_id;
            try std.testing.expectEqual(@as(u32, 1), pending.cache_generation);
        } else {
            try std.testing.expectEqual(@as(u32, 0), pending.cache_generation);
        }
    }
    try std.testing.expect(fresh_id != 0);
    try std.testing.expectEqual(@as(usize, 2 * class_len), el.piece_buffer_pool.live_bytes);

    // Complete the stale read first: its buffer is released, its requester is
    // retried, and it attaches to the fresh generation-1 read instead.
    finishReadSpan(el, 100, true);
    try std.testing.expectEqual(@as(usize, 1), el.pending_reads.items.len);
    try std.testing.expectEqual(fresh_id, el.pending_reads.items[0].read_id);
    try std.testing.expectEqual(@as(usize, 1), el.read_followers.items.len);
    try std.testing.expectEqual(fresh_id, el.read_followers.items[0].read_id);
    try std.testing.expectEqual(@as(usize, class_len), el.piece_buffer_pool.live_bytes);
    try std.testing.expectEqual(@as(u8, 0), el.seed_cache.count);

    // Finish the fresh read from the repaired disk bytes.
    while (el.pending_reads.items.len > 0) try el.io.tick(1);
    try std.testing.expectEqual(@as(usize, 2), el.queued_responses.items.len);
    var seen_slot0 = false;
    var seen_slot1 = false;
    for (el.queued_responses.items) |resp| {
        try std.testing.expectEqual(@as(u32, 0), resp.piece_index);
        try std.testing.expectEqual(@as(u32, 0), resp.block_offset);
        try std.testing.expectEqual(@as(u32, piece_len), resp.block_length);
        for (resp.piece_buffer.buf[0..piece_len]) |byte| {
            try std.testing.expectEqual(@as(u8, 'n'), byte);
        }
        if (resp.slot == 0) seen_slot0 = true;
        if (resp.slot == 1) seen_slot1 = true;
    }
    try std.testing.expect(seen_slot0);
    try std.testing.expect(seen_slot1);

    const cached = el.seed_cache.getCovering(.{ .torrent_id = torrent_id, .piece_index = 0 }, 0, 1).?;
    for (cached.buf[0..piece_len]) |byte| {
        try std.testing.expectEqual(@as(u8, 'n'), byte);
    }
    try std.testing.expectEqual(@as(u32, 3), cached.ref_count);
    try std.testing.expectEqual(@as(usize, class_len), el.piece_buffer_pool.live_bytes);

    dropQueuedResponses(el);
    try std.testing.expectEqual(@as(u32, 1), cached.ref_count);
    try std.testing.expectEqual(@as(usize, class_len), el.piece_buffer_pool.live_bytes);
    el.seed_cache.dropAll(el);
    try std.testing.expectEqual(@as(usize, 0), el.piece_buffer_pool.live_bytes);
    try std.testing.expectEqual(@as(usize, 0), el.seed_cache.cached_bytes);
}

fn patternByte(index: usize, offset: usize) u8 {
    var x: u64 = @as(u64, @intCast(index)) +% (@as(u64, @intCast(offset)) *% 0x9E3779B97F4A7C15);
    x ^= x >> 33;
    x *%= 0xFF51AFD7ED558CCD;
    x ^= x >> 33;
    return @truncate(x);
}

fn makePattern(allocator: std.mem.Allocator, len: usize, offset: usize) ![]u8 {
    const bytes = try allocator.alloc(u8, len);
    for (bytes, 0..) |*byte, i| byte.* = patternByte(i, offset);
    return bytes;
}

fn buildV1Metainfo(allocator: std.mem.Allocator, total_len: u64, piece_length: u32, hashes: []const u8) ![]u8 {
    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(allocator);
    try buf.print(allocator, "d4:infod6:lengthi{d}e4:name1:p12:piece lengthi{d}e6:pieces{d}:", .{ total_len, piece_length, hashes.len });
    try buf.appendSlice(allocator, hashes);
    try buf.appendSlice(allocator, "ee");
    return buf.toOwnedSlice(allocator);
}

fn requestBlock(el: anytype, slot: u16, piece_index: u32, block_offset: u32, block_length: u32) void {
    var request: [12]u8 = @splat(0);
    std.mem.writeInt(u32, request[0..4], piece_index, .big);
    std.mem.writeInt(u32, request[4..8], block_offset, .big);
    std.mem.writeInt(u32, request[8..12], block_length, .big);
    servePieceRequest(el, slot, &request);
}

const LargeSeed = struct {
    const SimIO = @import("sim_io.zig").SimIO;
    const EL = @import("event_loop.zig").EventLoopOf(SimIO);
    const Session = @import("../torrent/session.zig").Session;
    const Bitfield = @import("../bitfield.zig").Bitfield;

    allocator: std.mem.Allocator,
    el: EL,
    session: Session,
    complete: Bitfield,
    fds: [1]posix.fd_t,
    torrent_id: TorrentId,

    fn create(allocator: std.mem.Allocator, piece_length: u32, piece_count: u32, hashes: []const u8, file_bytes: []const u8, fd: posix.fd_t) !*LargeSeed {
        const self = try allocator.create(LargeSeed);
        errdefer allocator.destroy(self);
        self.allocator = allocator;
        self.el = try EL.initBareWithIO(allocator, try SimIO.init(allocator, .{ .hostility = .none }), 0);
        errdefer self.el.deinit();
        const total_len: u64 = @as(u64, piece_length) * piece_count;
        const metainfo = try buildV1Metainfo(allocator, total_len, piece_length, hashes);
        defer allocator.free(metainfo);
        self.session = try Session.load(allocator, metainfo, "/tmp");
        errdefer self.session.deinit(allocator);
        self.complete = try Bitfield.init(allocator, piece_count);
        errdefer self.complete.deinit(allocator);
        for (0..piece_count) |i| try self.complete.set(@intCast(i));
        try self.el.io.setFileBytes(fd, file_bytes);
        self.fds = .{fd};
        self.torrent_id = try self.el.addTorrentContext(.{
            .session = &self.session,
            .shared_fds = self.fds[0..],
            .complete_pieces = &self.complete,
            .info_hash = self.session.metainfo.info_hash,
            .peer_id = @splat('p'),
        });
        return self;
    }

    fn destroy(self: *LargeSeed) void {
        self.el.deinit();
        self.session.deinit(self.allocator);
        self.complete.deinit(self.allocator);
        self.allocator.destroy(self);
    }
};

test "checked large pieces serve only a 256 KiB window for a small block" {
    const allocator = std.testing.allocator;
    const dummy_hash = @as([20]u8, @splat('h'));
    for ([_]u32{ 4 * 1024 * 1024, 16 * 1024 * 1024 }) |piece_len| {
        const file_bytes = try makePattern(allocator, piece_len, 11);
        defer allocator.free(file_bytes);
        const seed = try LargeSeed.create(allocator, piece_len, 1, &dummy_hash, file_bytes, 50);
        defer seed.destroy();
        const el = &seed.el;
        el.peers[0].torrent_id = seed.torrent_id;

        const offset = piece_len / 3 + 12345;
        const expected_base = offset & ~(window_size - 1);
        const before_bytes = el.io.disk_read_bytes;
        const before_ops = el.io.disk_read_ops;
        requestBlock(el, 0, 0, offset, 16 * 1024);
        try std.testing.expectEqual(@as(usize, 1), el.pending_reads.items.len);
        const pending_buffer = el.pending_reads.items[0].piece_buffer;
        try std.testing.expectEqual(@as(u32, window_size), pending_buffer.buf.len);
        try std.testing.expectEqual(expected_base, pending_buffer.piece_base);
        try std.testing.expectEqual(@as(u64, window_size), el.io.disk_read_bytes - before_bytes);
        try std.testing.expectEqual(@as(u64, 1), el.io.disk_read_ops - before_ops);

        while (el.pending_reads.items.len > 0) try el.io.tick(1);
        try std.testing.expectEqual(@as(usize, 1), el.queued_responses.items.len);
        const resp = el.queued_responses.items[0];
        try std.testing.expectEqual(offset, resp.block_offset);
        const served = resp.piece_buffer.sliceFor(resp.block_offset, resp.block_length).?;
        try std.testing.expectEqualSlices(u8, file_bytes[offset..][0 .. 16 * 1024], served);
        dropQueuedResponses(el);
    }
}

test "same-window followers share one read and another window starts a second" {
    const allocator = std.testing.allocator;
    const piece_len: u32 = 4 * 1024 * 1024;
    const dummy_hash = @as([20]u8, @splat('h'));
    const file_bytes = try makePattern(allocator, piece_len, 23);
    defer allocator.free(file_bytes);
    const seed = try LargeSeed.create(allocator, piece_len, 1, &dummy_hash, file_bytes, 50);
    defer seed.destroy();
    const el = &seed.el;
    for (0..3) |slot| el.peers[slot].torrent_id = seed.torrent_id;

    const before_bytes = el.io.disk_read_bytes;
    requestBlock(el, 0, 0, 0, 16 * 1024);
    try std.testing.expectEqual(@as(usize, 1), el.pending_reads.items.len);
    try std.testing.expectEqual(@as(usize, 0), el.read_followers.items.len);
    requestBlock(el, 1, 0, 32 * 1024, 16 * 1024);
    try std.testing.expectEqual(@as(usize, 1), el.pending_reads.items.len);
    try std.testing.expectEqual(@as(usize, 1), el.read_followers.items.len);
    try std.testing.expectEqual(@as(u64, window_size), el.io.disk_read_bytes - before_bytes);

    requestBlock(el, 2, 0, 512 * 1024, 16 * 1024);
    try std.testing.expectEqual(@as(usize, 2), el.pending_reads.items.len);
    try std.testing.expectEqual(@as(usize, 1), el.read_followers.items.len);
    try std.testing.expectEqual(@as(u64, 2 * window_size), el.io.disk_read_bytes - before_bytes);
    try std.testing.expectEqual(@as(u64, 2), el.io.disk_read_ops);

    while (el.pending_reads.items.len > 0) try el.io.tick(1);
    try std.testing.expectEqual(@as(usize, 3), el.queued_responses.items.len);
    for (el.queued_responses.items) |resp| {
        const served = resp.piece_buffer.sliceFor(resp.block_offset, resp.block_length).?;
        try std.testing.expectEqualSlices(u8, file_bytes[resp.block_offset..][0..resp.block_length], served);
    }
    try std.testing.expectEqual(@as(u8, 2), el.seed_cache.count);
    const key: DownloadingPieceKey = .{ .torrent_id = seed.torrent_id, .piece_index = 0 };
    try std.testing.expect(el.seed_cache.hasCovering(key, 0, 16 * 1024));
    try std.testing.expect(!el.seed_cache.hasCovering(key, 256 * 1024, 16 * 1024));
    try std.testing.expect(el.seed_cache.hasCovering(key, 512 * 1024, 16 * 1024));
    dropQueuedResponses(el);
}

test "an unaligned 128 KiB request crossing a window boundary serves exact bytes" {
    const allocator = std.testing.allocator;
    const piece_len: u32 = 4 * 1024 * 1024;
    const dummy_hash = @as([20]u8, @splat('h'));
    const file_bytes = try makePattern(allocator, piece_len, 31);
    defer allocator.free(file_bytes);
    const seed = try LargeSeed.create(allocator, piece_len, 1, &dummy_hash, file_bytes, 50);
    defer seed.destroy();
    const el = &seed.el;
    el.peers[0].torrent_id = seed.torrent_id;

    const offset: u32 = 256 * 1024 - 64 * 1024;
    const length: u32 = 128 * 1024;
    const before_bytes = el.io.disk_read_bytes;
    requestBlock(el, 0, 0, offset, length);
    try std.testing.expectEqual(@as(usize, 1), el.pending_reads.items.len);
    const pending_buffer = el.pending_reads.items[0].piece_buffer;
    try std.testing.expectEqual(@as(u32, 128 * 1024), pending_buffer.piece_base);
    try std.testing.expectEqual(@as(u32, window_size), pending_buffer.buf.len);
    try std.testing.expectEqual(@as(u64, window_size), el.io.disk_read_bytes - before_bytes);

    while (el.pending_reads.items.len > 0) try el.io.tick(1);
    const resp = el.queued_responses.items[0];
    try std.testing.expectEqual(offset, resp.block_offset);
    try std.testing.expectEqual(length, resp.block_length);
    const served = resp.piece_buffer.sliceFor(resp.block_offset, resp.block_length).?;
    try std.testing.expectEqualSlices(u8, file_bytes[offset..][0..length], served);
    dropQueuedResponses(el);
}

test "multi-file spans and padding are clipped to the served window" {
    const allocator = std.testing.allocator;
    const file_len: u32 = 1024 * 1024;
    const pad_len: u32 = 128 * 1024;
    const dummy_hash = @as([20]u8, @splat('h'));

    var metainfo: std.ArrayList(u8) = .empty;
    defer metainfo.deinit(allocator);
    try metainfo.appendSlice(allocator, "d4:infod5:filesl");
    try metainfo.print(allocator, "d6:lengthi{d}e4:pathl1:aee", .{file_len});
    try metainfo.print(allocator, "d4:attr1:p6:lengthi{d}e4:pathl4:.padee", .{pad_len});
    try metainfo.print(allocator, "d6:lengthi{d}e4:pathl1:bee", .{file_len});
    try metainfo.print(allocator, "d6:lengthi{d}e4:pathl1:cee", .{file_len});
    try metainfo.print(allocator, "e4:name1:t12:piece lengthi4194304e6:pieces20:", .{});
    try metainfo.appendSlice(allocator, &dummy_hash);
    try metainfo.appendSlice(allocator, "ee");

    const session = try @import("../torrent/session.zig").Session.load(allocator, metainfo.items, "/tmp");
    defer session.deinit(allocator);
    var complete = try @import("../bitfield.zig").Bitfield.init(allocator, 1);
    defer complete.deinit(allocator);
    try complete.set(0);

    const SimIO = @import("sim_io.zig").SimIO;
    const SimEventLoop = @import("event_loop.zig").EventLoopOf(SimIO);
    var el = try SimEventLoop.initBareWithIO(allocator, try SimIO.init(allocator, .{ .hostility = .none }), 0);
    defer el.deinit();

    const bytes_a = try allocator.alloc(u8, file_len);
    defer allocator.free(bytes_a);
    @memset(bytes_a, 'a');
    const bytes_b = try makePattern(allocator, file_len, 37);
    defer allocator.free(bytes_b);
    const bytes_c = try makePattern(allocator, file_len, 91);
    defer allocator.free(bytes_c);
    try el.io.setFileBytes(50, bytes_a);
    try el.io.setFileBytes(51, bytes_b);
    try el.io.setFileBytes(52, bytes_c);
    const torrent_id = try el.addTorrentContext(.{
        .session = &session,
        .shared_fds = &.{ 50, 51, 52 },
        .complete_pieces = &complete,
        .info_hash = session.metainfo.info_hash,
        .peer_id = @splat('p'),
    });
    el.peers[0].torrent_id = torrent_id;

    // Window [1 MiB, 1.25 MiB): padding [1 MiB, 1.125 MiB) + first 128 KiB of `b`.
    const before_first = el.io.disk_read_bytes;
    requestBlock(&el, 0, 0, 1024 * 1024, 16 * 1024);
    try std.testing.expectEqual(@as(usize, 1), el.pending_reads.items.len);
    try std.testing.expectEqual(@as(u64, 128 * 1024), el.io.disk_read_bytes - before_first);
    while (el.pending_reads.items.len > 0) try el.io.tick(1);
    {
        const resp = el.queued_responses.items[0];
        const served = resp.piece_buffer.sliceFor(resp.block_offset, resp.block_length).?;
        try std.testing.expect(std.mem.allEqual(u8, served, 0));
        try std.testing.expectEqual(@as(u32, 1024 * 1024), resp.piece_buffer.piece_base);
        try std.testing.expectEqual(@as(u32, window_size), resp.piece_buffer.buf.len);
    }
    dropQueuedResponses(&el);

    // The same window answers a block of `b` from cache without another read.
    const before_cached = el.io.disk_read_bytes;
    requestBlock(&el, 0, 0, 1024 * 1024 + pad_len, 16 * 1024);
    try std.testing.expectEqual(@as(usize, 0), el.pending_reads.items.len);
    try std.testing.expectEqual(before_cached, el.io.disk_read_bytes);
    {
        const resp = el.queued_responses.items[0];
        const served = resp.piece_buffer.sliceFor(resp.block_offset, resp.block_length).?;
        try std.testing.expectEqualSlices(u8, bytes_b[0 .. 16 * 1024], served);
    }
    dropQueuedResponses(&el);

    // Window [2 MiB, 2.25 MiB): tail of `b` + first 128 KiB of `c`.
    const before_second = el.io.disk_read_bytes;
    requestBlock(&el, 0, 0, 2 * 1024 * 1024 + pad_len, 16 * 1024);
    try std.testing.expectEqual(@as(usize, 1), el.pending_reads.items.len);
    try std.testing.expectEqual(@as(u64, 256 * 1024), el.io.disk_read_bytes - before_second);
    try std.testing.expectEqual(@as(u32, 2 * 1024 * 1024), el.pending_reads.items[0].piece_buffer.piece_base);
    while (el.pending_reads.items.len > 0) try el.io.tick(1);
    {
        const resp = el.queued_responses.items[0];
        const served = resp.piece_buffer.sliceFor(resp.block_offset, resp.block_length).?;
        try std.testing.expectEqualSlices(u8, bytes_c[0 .. 16 * 1024], served);
    }
    dropQueuedResponses(&el);
    try std.testing.expectEqual(@as(u8, 2), el.seed_cache.count);
}

test "plaintext and copied sends keep absolute offsets while slicing from piece_base" {
    const allocator = std.testing.allocator;
    const SimIO = @import("sim_io.zig").SimIO;
    const EL = @import("event_loop.zig").EventLoopOf(SimIO);
    var el = try EL.initBareWithIO(allocator, try SimIO.init(allocator, .{ .hostility = .none }), 0);
    defer el.deinit();
    const torrent_id = try el.addTorrentContext(.{ .shared_fds = &.{}, .info_hash = @splat(1), .peer_id = @splat(2) });

    const piece_base: u32 = 128 * 1024;
    const block_offset: u32 = piece_base + 4096;
    const block_length: u32 = 256;
    const piece = try el.createPieceBuffer(256 * 1024);
    defer el.releasePieceBuffer(piece);
    piece.piece_base = piece_base;
    for (piece.buf, 0..) |*byte, i| byte.* = patternByte(i, piece_base);

    // Plaintext vectored send.
    el.peers[0] = .{ .state = .active_recv_header, .torrent_id = torrent_id, .send_stalled = true };
    try queuePieceBlockResponse(&el, 0, 3, block_offset, block_length, piece);
    flushQueuedResponses(&el);
    try std.testing.expectEqual(@as(usize, 1), el.pending_sends.items.len);
    {
        const state = switch (el.pending_sends.items[0].storage) {
            .vectored => |state| state,
            else => return error.TestUnexpectedResult,
        };
        const header = state.headers[0];
        try std.testing.expectEqual(@as(u32, 9 + block_length), std.mem.readInt(u32, header[0..4], .big));
        try std.testing.expectEqual(@as(u8, 7), header[4]);
        try std.testing.expectEqual(@as(u32, 3), std.mem.readInt(u32, header[5..9], .big));
        try std.testing.expectEqual(block_offset, std.mem.readInt(u32, header[9..13], .big));
        const iov = state.iovecs[1];
        try std.testing.expectEqual(@as(usize, block_length), iov.len);
        const data = @as([*]const u8, @ptrCast(iov.base))[0..iov.len];
        try std.testing.expectEqualSlices(u8, piece.buf[4096..][0..block_length], data);
    }
    el.removePeer(0);
    try std.testing.expectEqual(@as(u32, 1), piece.ref_count);

    // Copied/encrypted send.
    const mse = @import("../crypto/mse.zig");
    el.peers[0] = .{
        .state = .active_recv_header,
        .torrent_id = torrent_id,
        .send_stalled = true,
    };
    try el.peers[0].installCrypto(allocator, .{ .encrypt = null, .decrypt = null, .crypto_method = mse.crypto_rc4 });
    try queuePieceBlockResponse(&el, 0, 3, block_offset, block_length, piece);
    flushQueuedResponses(&el);
    try std.testing.expectEqual(@as(usize, 1), el.pending_sends.items.len);
    {
        const buf = switch (el.pending_sends.items[0].storage) {
            .owned => |owned| owned.buf,
            else => return error.TestUnexpectedResult,
        };
        try std.testing.expectEqual(@as(usize, 13 + block_length), buf.len);
        try std.testing.expectEqual(@as(u32, 9 + block_length), std.mem.readInt(u32, buf[0..4], .big));
        try std.testing.expectEqual(@as(u8, 7), buf[4]);
        try std.testing.expectEqual(@as(u32, 3), std.mem.readInt(u32, buf[5..9], .big));
        try std.testing.expectEqual(block_offset, std.mem.readInt(u32, buf[9..13], .big));
        try std.testing.expectEqualSlices(u8, piece.buf[4096..][0..block_length], buf[13..][0..block_length]);
    }
    el.removePeer(0);
    try std.testing.expectEqual(@as(u32, 1), piece.ref_count);
}

test "uTP send keeps absolute offsets while slicing from piece_base" {
    const allocator = std.testing.allocator;
    const SimIO = @import("sim_io.zig").SimIO;
    const EL = @import("event_loop.zig").EventLoopOf(SimIO);
    const net = @import("net_compat");
    const utp_mgr = @import("../net/utp_manager.zig");
    var el = try EL.initBareWithIO(allocator, try SimIO.init(allocator, .{ .hostility = .none }), 0);
    defer el.deinit();
    const manager = try allocator.create(utp_mgr.UtpManager);
    manager.* = .init(allocator);
    el.utp_manager = manager;
    const remote = net.Address.initIp4(.{ 10, 0, 0, 1 }, 1000);
    const connection = try manager.connect(&el.random, remote, 0);
    const sock = manager.getSocket(connection.slot).?;
    sock.peer_wnd_size = 0;
    el.peers[0] = .{ .state = .active_recv_header, .transport = .utp, .utp_slot = connection.slot };

    const piece_base: u32 = 128 * 1024;
    const block_offset: u32 = piece_base + 2048;
    const block_length: u32 = 300;
    const piece = try el.createPieceBuffer(256 * 1024);
    defer el.releasePieceBuffer(piece);
    piece.piece_base = piece_base;
    for (piece.buf, 0..) |*byte, i| byte.* = patternByte(i, piece_base);

    const QueuedBlockResponse = @TypeOf(el).QueuedBlockResponse;
    const batch = [_]QueuedBlockResponse{.{
        .slot = 0,
        .piece_index = 3,
        .block_offset = block_offset,
        .block_length = block_length,
        .piece_buffer = piece,
    }};
    try std.testing.expectEqual(@as(usize, 1), submitUtpPieceBatch(&el, 0, batch[0..]));
    const wire = sock.pendingSendSlice();
    try std.testing.expectEqual(@as(usize, 13 + block_length), wire.len);
    try std.testing.expectEqual(@as(u32, 9 + block_length), std.mem.readInt(u32, wire[0..4], .big));
    try std.testing.expectEqual(@as(u8, 7), wire[4]);
    try std.testing.expectEqual(@as(u32, 3), std.mem.readInt(u32, wire[5..9], .big));
    try std.testing.expectEqual(block_offset, std.mem.readInt(u32, wire[9..13], .big));
    try std.testing.expectEqualSlices(u8, piece.buf[2048..][0..block_length], wire[13..]);
}

test "an unchecked piece reads the whole piece, fails on corruption outside the window, and sends nothing" {
    const allocator = std.testing.allocator;
    const Sha1 = @import("../crypto/root.zig").Sha1;
    const piece_len: u32 = 4 * 1024 * 1024;
    const correct = try makePattern(allocator, piece_len, 5);
    defer allocator.free(correct);
    var expected_hash: [20]u8 = undefined;
    Sha1.hash(correct, &expected_hash, .{});

    for ([_]bool{ false, true }) |has_hasher| {
        const corrupt = try allocator.dupe(u8, correct);
        defer allocator.free(corrupt);
        corrupt[3 * 1024 * 1024 + 17] ^= 0xff;
        const seed = try LargeSeed.create(allocator, piece_len, 1, &expected_hash, corrupt, 50);
        defer seed.destroy();
        const el = &seed.el;
        if (has_hasher) el.hasher = try Hasher.simInit(allocator, 0);
        el.peers[0].torrent_id = seed.torrent_id;

        var unchecked: @import("unchecked_pieces.zig").UncheckedPieces = .{
            .pieces = try @import("../bitfield.zig").Bitfield.init(allocator, 1),
        };
        defer unchecked.pieces.deinit(allocator);
        try unchecked.pieces.set(0);
        el.setUncheckedPieces(seed.torrent_id, &unchecked);

        const before_bytes = el.io.disk_read_bytes;
        requestBlock(el, 0, 0, 0, 16 * 1024);
        try std.testing.expectEqual(@as(usize, 1), el.pending_reads.items.len);
        try std.testing.expectEqual(@as(u32, piece_len), el.pending_reads.items[0].piece_buffer.buf.len);
        try std.testing.expectEqual(@as(u32, 0), el.pending_reads.items[0].piece_buffer.piece_base);
        try std.testing.expectEqual(@as(u64, piece_len), el.io.disk_read_bytes - before_bytes);

        for (0..16) |_| {
            if (el.pending_reads.items.len == 0) break;
            try el.io.tick(1);
            @import("peer_policy.zig").processHashResults(el);
        }
        try std.testing.expectEqual(@as(usize, 0), el.pending_reads.items.len);
        try std.testing.expectEqual(@as(usize, 0), el.queued_responses.items.len);
        try std.testing.expect(unchecked.pieces.has(0));
        try std.testing.expectEqual(@as(?u32, 0), unchecked.wrong_piece);
        try std.testing.expectEqual(@as(u8, 0), el.seed_cache.count);
        try std.testing.expectEqual(@as(usize, 0), el.piece_buffer_pool.live_bytes);
        try std.testing.expectEqual(@as(u64, 0), el.peers[0].bytes_uploaded_to);
    }
}

test "dropPiece evicts every cached window of a piece and keeps unrelated pieces" {
    var el = try EventLoop.initBare(std.testing.allocator, 0);
    defer el.deinit();
    const class_len = 16 * 1024;
    const key: DownloadingPieceKey = .{ .torrent_id = 1, .piece_index = 0 };

    const w0 = try el.createPieceBuffer(1024);
    w0.piece_base = 0;
    const w1 = try el.createPieceBuffer(1024);
    w1.piece_base = 256 * 1024;
    const other = try el.createPieceBuffer(1024);
    try std.testing.expect(el.seed_cache.tryPut(&el, key, w0));
    try std.testing.expect(el.seed_cache.tryPut(&el, key, w1));
    try std.testing.expect(el.seed_cache.tryPut(&el, .{ .torrent_id = 1, .piece_index = 1 }, other));
    try std.testing.expectEqual(@as(u8, 3), el.seed_cache.count);

    el.seed_cache.dropPiece(&el, key);
    try std.testing.expectEqual(@as(u8, 1), el.seed_cache.count);
    try std.testing.expect(!el.seed_cache.hasAnyWindow(key));
    try std.testing.expect(el.seed_cache.getCovering(.{ .torrent_id = 1, .piece_index = 1 }, 0, 1) == other);
    try std.testing.expectEqual(@as(usize, class_len), el.seed_cache.cached_bytes);
    try std.testing.expectEqual(@as(usize, class_len), el.piece_buffer_pool.live_bytes);

    el.seed_cache.dropAll(&el);
    try std.testing.expectEqual(@as(usize, 0), el.piece_buffer_pool.live_bytes);
}

test "a stale read or hash never marks repaired data right or wrong" {
    const allocator = std.testing.allocator;
    const Sha1 = @import("../crypto/root.zig").Sha1;
    const piece_len: u32 = 16 * 1024;
    const correct = try makePattern(allocator, piece_len, 7);
    defer allocator.free(correct);
    var expected_hash: [20]u8 = undefined;
    Sha1.hash(correct, &expected_hash, .{});
    const corrupt = try allocator.dupe(u8, correct);
    defer allocator.free(corrupt);
    corrupt[123] ^= 0xff;

    for ([_]bool{ true, false }) |old_was_valid| {
        const initial = if (old_was_valid) correct else corrupt;
        const repaired = if (old_was_valid) corrupt else correct;
        const seed = try LargeSeed.create(allocator, piece_len, 1, &expected_hash, initial, 50);
        defer seed.destroy();
        const el = &seed.el;
        el.hasher = try Hasher.simInit(allocator, 0);
        el.peers[0].torrent_id = seed.torrent_id;

        var unchecked: @import("unchecked_pieces.zig").UncheckedPieces = .{
            .pieces = try @import("../bitfield.zig").Bitfield.init(allocator, 1),
        };
        defer unchecked.pieces.deinit(allocator);
        try unchecked.pieces.set(0);
        el.setUncheckedPieces(seed.torrent_id, &unchecked);

        requestBlock(el, 0, 0, 0, 16 * 1024);
        for (0..8) |_| {
            if (el.pending_reads.items.len > 0 and el.pending_reads.items[0].is_checking) break;
            try el.io.tick(1);
        }
        try std.testing.expectEqual(@as(usize, 1), el.pending_reads.items.len);
        try std.testing.expect(el.pending_reads.items[0].is_checking);

        try el.io.setFileBytes(50, repaired);
        el.invalidateSeedCacheForPiece(seed.torrent_id, 0);
        el.slot_generations[0] +%= 1;
        try std.testing.expect(el.pending_reads.items[0].stale);

        @import("peer_policy.zig").processHashResults(el);
        try std.testing.expectEqual(@as(usize, 0), el.pending_reads.items.len);
        try std.testing.expectEqual(@as(usize, 0), el.queued_responses.items.len);
        try std.testing.expect(unchecked.pieces.has(0));
        try std.testing.expectEqual(@as(?u32, null), unchecked.wrong_piece);
        try std.testing.expect(!unchecked.changed);
        try std.testing.expectEqual(@as(u8, 0), el.seed_cache.count);
        try std.testing.expectEqual(@as(usize, 0), el.piece_buffer_pool.live_bytes);
    }
}

test "a stale in-flight read skips startCheck and retries against repaired data" {
    const allocator = std.testing.allocator;
    const Sha1 = @import("../crypto/root.zig").Sha1;
    const piece_len: u32 = 16 * 1024;
    const repaired_bytes = try makePattern(allocator, piece_len, 13);
    defer allocator.free(repaired_bytes);
    const corrupt_bytes = try allocator.dupe(u8, repaired_bytes);
    defer allocator.free(corrupt_bytes);
    corrupt_bytes[77] ^= 0xff;
    var expected_hash: [20]u8 = undefined;
    Sha1.hash(repaired_bytes, &expected_hash, .{});

    const seed = try LargeSeed.create(allocator, piece_len, 1, &expected_hash, corrupt_bytes, 50);
    defer seed.destroy();
    const el = &seed.el;
    el.io.config.max_ops_per_tick = 1;
    el.hasher = try Hasher.simInit(allocator, 0);
    el.peers[0] = .{ .state = .active_recv_header, .torrent_id = seed.torrent_id };

    var unchecked: @import("unchecked_pieces.zig").UncheckedPieces = .{
        .pieces = try @import("../bitfield.zig").Bitfield.init(allocator, 1),
    };
    defer unchecked.pieces.deinit(allocator);
    try unchecked.pieces.set(0);
    el.setUncheckedPieces(seed.torrent_id, &unchecked);

    requestBlock(el, 0, 0, 0, 16 * 1024);
    try std.testing.expectEqual(@as(usize, 1), el.pending_reads.items.len);
    const old_read_id = el.pending_reads.items[0].read_id;
    try std.testing.expect(!el.hasher.?.simInner().?.hasPendingWork());

    try el.io.setFileBytes(50, repaired_bytes);
    el.invalidateSeedCacheForPiece(seed.torrent_id, 0);
    try std.testing.expect(el.pending_reads.items[0].stale);

    try el.io.tick(1);
    // The stale read was dropped and its request retried; no stale hash job ran.
    try std.testing.expectEqual(@as(usize, 1), el.pending_reads.items.len);
    try std.testing.expect(el.pending_reads.items[0].read_id != old_read_id);
    try std.testing.expect(!el.pending_reads.items[0].stale);
    try std.testing.expect(!el.pending_reads.items[0].is_checking);
    try std.testing.expect(!el.hasher.?.simInner().?.hasPendingWork());

    for (0..8) |_| {
        if (el.pending_reads.items.len == 1 and el.pending_reads.items[0].is_checking) break;
        try el.io.tick(1);
    }
    try std.testing.expectEqual(@as(usize, 1), el.pending_reads.items.len);
    try std.testing.expect(el.pending_reads.items[0].is_checking);
    const sim = el.hasher.?.simInner().?;
    try std.testing.expectEqual(@as(usize, 1), sim.completed_results.items.len);
    try std.testing.expectEqual(el.pending_reads.items[0].read_id, sim.completed_results.items[0].read_id);

    @import("peer_policy.zig").processHashResults(el);
    try std.testing.expectEqual(@as(usize, 0), el.pending_reads.items.len);
    try std.testing.expectEqual(@as(usize, 1), el.queued_responses.items.len);
    try std.testing.expect(!unchecked.pieces.has(0));
    try std.testing.expectEqual(@as(?u32, null), unchecked.wrong_piece);
    const resp = el.queued_responses.items[0];
    const served = resp.piece_buffer.sliceFor(resp.block_offset, resp.block_length).?;
    try std.testing.expectEqualSlices(u8, repaired_bytes[0 .. 16 * 1024], served);
    dropQueuedResponses(el);
}

test "a partial window read that becomes unchecked retries as a full piece" {
    const allocator = std.testing.allocator;
    const Sha1 = @import("../crypto/root.zig").Sha1;
    const piece_len: u32 = 4 * 1024 * 1024;
    const file_bytes = try makePattern(allocator, piece_len, 29);
    defer allocator.free(file_bytes);
    var expected_hash: [20]u8 = undefined;
    Sha1.hash(file_bytes, &expected_hash, .{});

    const seed = try LargeSeed.create(allocator, piece_len, 1, &expected_hash, file_bytes, 50);
    defer seed.destroy();
    const el = &seed.el;
    el.io.config.max_ops_per_tick = 1;
    el.peers[0] = .{ .state = .active_recv_header, .torrent_id = seed.torrent_id };

    const before_bytes = el.io.disk_read_bytes;
    requestBlock(el, 0, 0, 0, 16 * 1024);
    try std.testing.expectEqual(@as(usize, 1), el.pending_reads.items.len);
    try std.testing.expectEqual(@as(u32, 256 * 1024), el.pending_reads.items[0].piece_buffer.buf.len);
    const old_read_id = el.pending_reads.items[0].read_id;

    var unchecked: @import("unchecked_pieces.zig").UncheckedPieces = .{
        .pieces = try @import("../bitfield.zig").Bitfield.init(allocator, 1),
    };
    defer unchecked.pieces.deinit(allocator);
    try unchecked.pieces.set(0);
    el.setUncheckedPieces(seed.torrent_id, &unchecked);

    try el.io.tick(1);
    try std.testing.expectEqual(@as(usize, 1), el.pending_reads.items.len);
    const retry = el.pending_reads.items[0];
    try std.testing.expect(retry.read_id != old_read_id);
    try std.testing.expect(!retry.stale);
    try std.testing.expectEqual(@as(u32, 0), retry.piece_buffer.piece_base);
    try std.testing.expectEqual(@as(u32, piece_len), retry.piece_buffer.buf.len);
    try std.testing.expectEqual(@as(u64, 256 * 1024 + piece_len), el.io.disk_read_bytes - before_bytes);

    try el.io.tick(1);
    try std.testing.expectEqual(@as(usize, 0), el.pending_reads.items.len);
    try std.testing.expectEqual(@as(usize, 1), el.queued_responses.items.len);
    try std.testing.expect(!unchecked.pieces.has(0));
    const resp = el.queued_responses.items[0];
    const served = resp.piece_buffer.sliceFor(resp.block_offset, resp.block_length).?;
    try std.testing.expectEqualSlices(u8, file_bytes[0 .. 16 * 1024], served);
    dropQueuedResponses(el);
}

test "an oversized checked buffer serves leader and followers without evicting unrelated cache entries" {
    const allocator = std.testing.allocator;
    const piece_len: u32 = 4 * 1024 * 1024;
    const dummy_hash = @as([20]u8, @splat('h'));
    const file_bytes = try makePattern(allocator, piece_len, 51);
    defer allocator.free(file_bytes);
    const seed = try LargeSeed.create(allocator, piece_len, 1, &dummy_hash, file_bytes, 50);
    defer seed.destroy();
    const el = &seed.el;
    for (0..2) |slot| {
        el.peers[slot] = .{ .state = .active_recv_header, .torrent_id = seed.torrent_id, .send_stalled = true };
    }

    const unrelated_key: DownloadingPieceKey = .{ .torrent_id = seed.torrent_id, .piece_index = 1 };
    const unrelated = try el.createPieceBuffer(1024);
    try std.testing.expect(el.seed_cache.tryPut(el, unrelated_key, unrelated));
    el.piece_buffer_pool.live_limit = 300 * 1024;
    const cap = SeedPieceCache.maxCacheBytes(el.piece_buffer_pool.live_limit);
    try std.testing.expect(cap < 256 * 1024);

    requestBlock(el, 0, 0, 0, 16 * 1024);
    requestBlock(el, 1, 0, 32 * 1024, 16 * 1024);
    try std.testing.expectEqual(@as(usize, 1), el.pending_reads.items.len);
    try std.testing.expectEqual(@as(usize, 1), el.read_followers.items.len);
    while (el.pending_reads.items.len > 0) try el.io.tick(1);

    try std.testing.expectEqual(@as(usize, 2), el.queued_responses.items.len);
    const window_buffer = el.queued_responses.items[0].piece_buffer;
    try std.testing.expectEqual(@as(u32, 256 * 1024), window_buffer.buf.len);
    try std.testing.expectEqual(@as(u32, 2), window_buffer.ref_count);
    try std.testing.expectEqual(@as(u8, 1), el.seed_cache.count);
    try std.testing.expectEqual(@as(usize, 16 * 1024), el.seed_cache.cached_bytes);
    try std.testing.expect(el.seed_cache.getCovering(unrelated_key, 0, 1) == unrelated);
    try std.testing.expectEqual(@as(usize, 16 * 1024 + 256 * 1024), el.piece_buffer_pool.live_bytes);

    flushQueuedResponses(el);
    try std.testing.expectEqual(@as(usize, 2), el.pending_sends.items.len);
    try std.testing.expectEqual(@as(u32, 2), window_buffer.ref_count);
    try std.testing.expectEqual(@as(usize, 16 * 1024 + 256 * 1024), el.piece_buffer_pool.live_bytes);

    el.removePeer(0);
    el.removePeer(1);
    try std.testing.expectEqual(@as(usize, 16 * 1024), el.piece_buffer_pool.live_bytes);
    try std.testing.expectEqual(@as(u8, 1), el.seed_cache.count);
    el.seed_cache.dropAll(el);
    try std.testing.expectEqual(@as(usize, 0), el.piece_buffer_pool.live_bytes);
}
