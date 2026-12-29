const std = @import("std");
const posix = @import("posix_compat");
const net = @import("net_compat");
const log = @import("logging").scoped(.peer_policy);
const Bitfield = @import("../bitfield.zig").Bitfield;
const pex_mod = @import("../net/pex.zig");
const EventLoop = @import("event_loop.zig").EventLoop;
const Peer = @import("event_loop.zig").Peer;
const PeerState = @import("event_loop.zig").PeerState;
const TorrentContext = @import("event_loop.zig").TorrentContext;
const max_peers = @import("event_loop.zig").max_peers;
const protocol = @import("protocol.zig");
const Hasher = @import("hasher.zig").Hasher;
const utp_handler = @import("utp_handler.zig");
const web_seed_handler = @import("web_seed_handler.zig");
const seed_handler = @import("seed_handler.zig");
const have = @import("have.zig");
const BanList = @import("../net/ban_list.zig").BanList;
const disk_io = @import("disk_io.zig");
const disk_scheduler = @import("disk_scheduler.zig");
const SmartBan = @import("../net/smart_ban.zig").SmartBan;
const dp_mod = @import("downloading_piece.zig");
const DownloadingPiece = dp_mod.DownloadingPiece;
const DownloadingPieceKey = dp_mod.DownloadingPieceKey;
const PieceTracker = @import("../torrent/piece_tracker.zig").PieceTracker;
const session_mod = @import("../torrent/session.zig");
const io_types = @import("types.zig");

const pipeline_depth: u32 = 64;
const prefetch_piece_count: usize = 1 + io_types.extra_prefetch_piece_count;

/// Maximum number of peers that can work on the same piece simultaneously.
const max_peers_per_piece: u8 = 3;

/// Threshold at which a peer is banned for sending too many corrupt pieces.
const trust_ban_threshold: i8 = -7;
const peer_handshake_timeout_secs: i64 = 60;
const peer_timeout_secs: i64 = 180;
const request_queue_target_secs: u64 = 3;
const request_timeout_secs: i64 = 60;
const request_block_size: u64 = 16 * 1024;
const unchoke_interval_secs: i64 = 10; // BEP 3: recalculate every 10 seconds
const optimistic_unchoke_interval_secs: i64 = 30; // rotate optimistic unchoke every 30s
const max_unchoked: u32 = 4;
const optimistic_unchoke_slots: u32 = 1;

// ── Piece download coordination ───────────────────────

pub fn tryAssignPieces(self: anytype) void {
    // During graceful shutdown drain, don't claim new pieces
    if (self.draining) return;

    refillWaitingPeers(self);

    var i: usize = 0;
    while (i < self.idle_peers.items.len) {
        const slot = self.idle_peers.items[i];
        const peer = &self.peers[slot];

        // Re-check eligibility (state may have changed since enqueue).
        if (!@TypeOf(self.*).isIdleCandidate(peer)) {
            self.unmarkIdle(slot);
            continue;
        }

        // Skip piece assignment when download is throttled
        if (self.isDownloadThrottled(peer.torrent_id)) {
            i += 1;
            continue;
        }

        const tc = self.getTorrentContext(peer.torrent_id) orelse {
            self.unmarkIdle(slot);
            continue;
        };

        // BEP 21: when we are a partial seed (upload_only), don't request pieces
        if (tc.upload_only or !tc.disk.acceptsDownloads()) {
            i += 1;
            continue;
        }

        const pt = tc.piece_tracker orelse {
            self.unmarkIdle(slot);
            continue;
        };

        if (resumeAbandonedPiece(self, slot, pt)) {
            self.unmarkIdle(slot);
            continue;
        }

        const peer_bf: ?*const Bitfield = if (peer.availability) |*bf| bf else null;
        const piece_index = pt.claimPiece(peer_bf) orelse {
            // No fresh piece is available for this peer. Fall back to joining
            // an in-flight DownloadingPiece so scarce/last pieces still get
            // multi-source assembly instead of serializing on one peer.
            if (tryJoinExistingPiece(self, slot, peer)) {
                self.unmarkIdle(slot);
                continue;
            }
            i += 1;
            continue;
        };

        startPieceDownload(self, slot, piece_index) catch {
            pt.releasePiece(piece_index);
            i += 1;
            continue;
        };

        // Successfully assigned -- remove from idle list.
        self.unmarkIdle(slot);
    }
}

/// A peer that has asked for its share of a piece waits. When another peer
/// leaves the piece, its blocks and its share are free again, and nothing else
/// would tell the peers that wait. The same goes for a speed limit that ends.
fn refillWaitingPeers(self: anytype) void {
    if (!self.refill_needed) return;
    self.refill_needed = false;
    // Under a speed limit the first one may take all there is.
    const first = self.refill_turn;
    for (0..self.active_peer_slots.items.len) |n| {
        const count = self.active_peer_slots.items.len;
        if (n >= count) break;
        const slot = self.active_peer_slots.items[(first + n) % count];
        const peer = &self.peers[slot];
        if (peer.state != .active_recv_header and peer.state != .active_recv_body) continue;
        if (peer.current_piece == null or peer.peer_choking or peer.inflight_requests > 0) continue;
        tryFillPipeline(self, slot) catch |err| {
            log.debug("pipeline refill failed", .{ .slot = slot, .reason = err });
        };
        if (peer.inflight_requests > 0) self.refill_turn = (first + n + 1) % count;
    }
}

/// Continue a piece that all its peers have left, before starting a new one.
/// Otherwise peers that choke us now and then leave many of them behind, each
/// with a buffer.
pub fn resumeAbandonedPiece(self: anytype, slot: u16, pt: *PieceTracker) bool {
    const peer = &self.peers[slot];
    const peer_bf = if (peer.availability) |*bf| bf else return false;
    const dp = blk: {
        var it = self.downloading_pieces.valueIterator();
        while (it.next()) |dp_ptr| {
            const dp = dp_ptr.*;
            if (dp.peer_count == 0 and dp.torrent_id == peer.torrent_id and
                peer_bf.has(dp.piece_index) and pt.needsPiece(dp.piece_index)) break :blk dp;
        }
        return false;
    };
    joinPieceDownload(self, slot, dp) catch return false;
    return true;
}

/// Seconds that a source may be busy with a piece in the endgame before the
/// other kind of source, peers or web seeds, also downloads it.
pub const endgame_patience = 10;

/// Join a DownloadingPiece that the peer can help with. If there is none, help
/// a web seed that is slow. For a peer without a piece, when it has no piece
/// that nobody works on.
pub fn tryJoinExistingPiece(self: anytype, slot: u16, peer: *Peer) bool {
    if (joinablePiece(self, slot, peer, true)) |dp| {
        joinPieceDownload(self, slot, dp) catch return false;
        return true;
    }
    const piece_index = slowWebSeedPiece(self, peer) orelse return false;
    startPieceDownload(self, slot, piece_index) catch return false;
    return true;
}

/// The best DownloadingPiece for a peer that does not help with it yet: one with
/// free blocks, or else, with `owed_too`, one with a block that the peer may be
/// asked for although another peer owes it. Pieces with fewer than
/// `max_peers_per_piece` peers come first. The others count as well: with slow
/// peers only, they would hold up the end of the download.
///
/// The bitfield check is needed for smart ban. An honest peer must not take part
/// in a piece that it does not have, or its good blocks could be mixed with the
/// bad ones of another peer, and it could get the blame.
fn joinablePiece(self: anytype, slot: u16, peer: *const Peer, owed_too: bool) ?*DownloadingPiece {
    const peer_bf = if (peer.availability) |*bf| bf else return null;
    var best_dp: ?*DownloadingPiece = null;
    var best_score: u32 = 0;
    var it = self.downloading_pieces.valueIterator();
    while (it.next()) |dp_ptr| {
        const dp = dp_ptr.*;
        if (dp.torrent_id != peer.torrent_id or !peer_bf.has(dp.piece_index)) continue;
        if (peer.downloading_piece == dp or prefetchSlotForPiece(peer, dp.piece_index) != null) continue;
        if (dp.one_peer_only and dp.peer_count > 0) continue;
        const free: u32 = dp.unrequestedCount();
        if (free == 0 and (!owed_too or dp.nextStealableBlock(slot) == null)) continue;
        const has_room = dp.peer_count < max_peers_per_piece;
        const score = (@as(u32, @intFromBool(free > 0)) << 18) + (@as(u32, @intFromBool(has_room)) << 17) + free + 1;
        if (score > best_score) {
            best_score = score;
            best_dp = dp;
        }
    }
    return best_dp;
}

/// A piece that a web seed takes long for, and that no peer downloads yet.
fn slowWebSeedPiece(self: anytype, peer: *const Peer) ?u32 {
    const peer_bf = if (peer.availability) |*bf| bf else return null;
    const tc = self.getTorrentContext(peer.torrent_id) orelse return null;
    const pt = tc.piece_tracker orelse return null;
    for (&self.web_seed_slots) |*seed| {
        if (seed.state != .downloading or seed.torrent_id != peer.torrent_id) continue;
        if (self.clock.now() - seed.started_at < endgame_patience) continue;
        for (seed.first_piece..seed.first_piece + seed.piece_count) |i| {
            const piece_index: u32 = @intCast(i);
            if (!peer_bf.has(piece_index) or !pt.needsPiece(piece_index) or pt.hasArrived(piece_index)) continue;
            if (self.downloading_pieces.contains(.{ .torrent_id = peer.torrent_id, .piece_index = piece_index })) continue;
            return piece_index;
        }
    }
    return null;
}

/// A peer or a web seed gives up a piece that it was downloading. The piece can
/// be claimed again, unless it has arrived or somebody else still downloads it.
pub fn releaseDownload(self: anytype, torrent_id: u32, piece_index: u32) void {
    const tc = self.getTorrentContext(torrent_id) orelse return;
    const pt = tc.piece_tracker orelse return;
    if (pt.hasArrived(piece_index)) return;
    if (self.downloading_pieces.contains(.{ .torrent_id = torrent_id, .piece_index = piece_index })) return;
    for (&self.web_seed_slots) |*seed| {
        if (seed.state == .downloading and seed.torrent_id == torrent_id and
            piece_index >= seed.first_piece and piece_index - seed.first_piece < seed.piece_count) return;
    }
    pt.releasePiece(piece_index);
    self.refill_needed = true;
}

/// The bytes of a piece that had arrived were wrong or could not be written.
pub fn releaseArrived(self: anytype, torrent_id: u32, piece_index: u32) void {
    const tc = self.getTorrentContext(torrent_id) orelse return;
    if (tc.piece_tracker) |pt| pt.forgetArrived(piece_index);
    releaseDownload(self, torrent_id, piece_index);
}

/// A piece came from elsewhere. Its peers need not send the rest.
pub fn dropDownloadingPiece(self: anytype, torrent_id: u32, piece_index: u32) void {
    const entry = self.downloading_pieces.fetchRemove(.{ .torrent_id = torrent_id, .piece_index = piece_index }) orelse return;
    const dp = entry.value;
    const nobody = std.math.maxInt(u16);
    for (0..dp.blocks_total) |i| {
        const block: u16 = @intCast(i);
        settleRequests(self, dp, dp.askedPeers(block), block, nobody);
    }
    if (self.getTorrentContext(torrent_id)) |tc| {
        tc.wasted_bytes += @min(@as(u64, dp.blocks_received) * @import("../torrent/blocks.zig").default_block_size, dp.buf.len);
    }
    detachAllPeersExcept(self, dp, nobody);
    dp_mod.destroyDownloadingPieceFull(self.allocator, dp);
}

fn downloadDomainForPiece(self: anytype, torrent_id: u32, piece_index: u32) disk_scheduler.DomainId {
    if (comptime @hasField(@TypeOf(self.*), "disk_scheduler") and @hasField(@TypeOf(self.*), "clock")) {
        const tc = self.getTorrentContext(torrent_id) orelse return 0;
        if (comptime @hasField(@TypeOf(tc.*), "shared_fds")) {
            const sess = tc.session orelse return 0;
            if (comptime @hasDecl(@TypeOf(sess.layout), "firstFile")) {
                const file_index = sess.layout.firstFile(piece_index);
                const device = disk_io.deviceForFile(self, tc, @intCast(file_index));
                const now_ms = disk_io.schedulerNowMs(self);
                return self.disk_scheduler.resolve(device, now_ms);
            }
        }
    }
    return 0;
}

fn getOrCreateDownloadingPiece(self: anytype, torrent_id: u32, piece_index: u32, piece_size: u32, block_count: u32) !*DownloadingPiece {
    const key = DownloadingPieceKey{ .torrent_id = torrent_id, .piece_index = piece_index };
    if (self.downloading_pieces.get(key)) |existing| return existing;
    // A stalled disk must stop new claims, but never block joining an
    // existing piece. Partials alone cannot block a fresh primary claim.
    if (self.download_budget.downstream() >= self.download_budget.limit) {
        self.download_budget.downstream_deferrals +|= 1;
        return error.DownloadBackpressure;
    }
    if (comptime @hasField(@TypeOf(self.*), "disk_scheduler") and @hasField(@TypeOf(self.*), "clock")) {
        const domain = downloadDomainForPiece(self, torrent_id, piece_index);
        if (!self.disk_scheduler.canAcceptDownload(domain, piece_size, self.download_budget.limit)) {
            self.download_budget.downstream_deferrals +|= 1;
            return error.DownloadBackpressure;
        }
    }
    // Leave space for seed reads and rechecks even with many partial pieces.
    if (self.verificationRoom() <= 64) {
        self.download_budget.verify_deferrals +|= 1;
        return error.DownloadBackpressure;
    }
    const blocks = std.math.cast(u16, block_count) orelse return error.InvalidPieceLength;
    const dp = try dp_mod.createPiece(self.allocator, &self.download_pool, piece_index, torrent_id, piece_size, blocks);
    errdefer dp_mod.destroyDownloadingPieceFull(self.allocator, dp);
    dp.started_at = self.clock.now();
    if (self.smart_ban) |sb| dp.one_peer_only = sb.hasFailed(torrent_id, piece_index, block_count);
    try self.downloading_pieces.put(self.allocator, key, dp);
    dp.assembly_bytes = &self.download_budget.assembling;
    self.download_budget.assembling += dp.buf.len;
    return dp;
}

pub fn startPieceDownload(self: anytype, slot: u16, piece_index: u32) !void {
    const peer = &self.peers[slot];
    const tc = self.getTorrentContext(peer.torrent_id) orelse return error.TorrentNotFound;
    const sess = tc.session orelse return error.TorrentNotFound;
    const piece_size = try sess.layout.pieceSize(piece_index);
    const geometry = sess.geometry();
    const block_count = try geometry.blockCount(piece_index);
    const dp = try getOrCreateDownloadingPiece(self, peer.torrent_id, piece_index, piece_size, block_count);

    peer.current_piece = piece_index;
    peer.piece_buf = dp.buf;
    peer.downloading_piece = dp;
    addPeerToPiece(self, dp, peer);

    peer.blocks_received = 0;
    peer.blocks_expected = block_count;
    peer.pipeline_sent = 0;
    peer.inflight_requests = 0;
    peer.request_target_depth = 0;
    self.peer_times[slot].request_started_at = 0;
    peer.last_piece_received_at = 0;

    tryFillPipeline(self, slot) catch {
        // On failure, detach this peer from the DownloadingPiece
        detachPeerFromDownloadingPiece(self, peer);
        peer.current_piece = null;
        peer.piece_buf = null;
        return error.PipelineFillFailed;
    };
}

/// Join an existing DownloadingPiece that other peers are already working on.
pub fn joinPieceDownload(self: anytype, slot: u16, dp: *DownloadingPiece) !void {
    const peer = &self.peers[slot];

    peer.current_piece = dp.piece_index;
    peer.piece_buf = dp.buf;
    peer.downloading_piece = dp;
    addPeerToPiece(self, dp, peer);

    peer.blocks_received = 0;
    peer.blocks_expected = dp.blocks_total;
    peer.pipeline_sent = 0;
    peer.inflight_requests = 0;
    peer.request_target_depth = 0;
    self.peer_times[slot].request_started_at = 0;
    peer.last_piece_received_at = 0;

    tryFillPipeline(self, slot) catch {
        detachPeerFromDownloadingPiece(self, peer);
        peer.current_piece = null;
        peer.piece_buf = null;
        return error.PipelineFillFailed;
    };
}

/// Detach a peer from its current DownloadingPiece.  Releases requested blocks
/// and decrements peer_count.  If no peers remain and the piece is incomplete,
/// the DownloadingPiece is kept in the registry for future peers to resume.
pub fn detachPeerFromDownloadingPiece(self: anytype, peer: *Peer) void {
    const dp = peer.downloading_piece orelse return;
    const slot = peerSlot(self, peer);
    releaseOwedBlocks(self, dp, slot);
    if (dp.peer_count > 0) dp.peer_count -= 1;
    self.refill_needed = true;
    peer.downloading_piece = null;
    peer.piece_buf = null;

    // If no peers remain and no blocks received, remove from registry and free
    if (dp.peer_count == 0 and dp.blocks_received == 0) {
        const dp_key = DownloadingPieceKey{ .torrent_id = dp.torrent_id, .piece_index = dp.piece_index };
        _ = self.downloading_pieces.remove(dp_key);
        releaseDownload(self, dp.torrent_id, dp.piece_index);
        dp_mod.destroyDownloadingPieceFull(self.allocator, dp);
    }
}

/// Detach a peer that stays connected from its current piece.
pub fn leaveCurrentPiece(self: anytype, peer: *Peer) void {
    if (peer.downloading_piece == null) return;
    detachPeerFromDownloadingPiece(self, peer);
    peer.current_piece = null;
    peer.blocks_received = 0;
    peer.blocks_expected = 0;
    peer.pipeline_sent = 0;
}

/// Detach a peer from its next_downloading_piece.
pub fn detachPeerFromNextDownloadingPiece(self: anytype, peer: *Peer) void {
    detachPeerFromPrefetchSlot(self, peer, 0);
}

/// Detach a peer from every queued prefetch DownloadingPiece.
pub fn detachPeerFromPrefetchPieces(self: anytype, peer: *Peer) void {
    var idx: usize = 0;
    while (idx < prefetch_piece_count) : (idx += 1) {
        detachPeerFromPrefetchSlot(self, peer, idx);
    }
}

fn detachPeerFromPrefetchSlot(self: anytype, peer: *Peer, idx: usize) void {
    const dp = prefetchDownloadingPiece(peer, idx) orelse {
        if (prefetchPiece(peer, idx)) |piece_index| {
            if (self.getTorrentContext(peer.torrent_id)) |tc| {
                if (tc.piece_tracker) |pt| pt.releasePiece(piece_index);
            }
            if (prefetchBuffer(peer, idx)) |buf| self.allocator.free(buf);
            clearPrefetchSlot(peer, idx);
        }
        return;
    };
    const slot = peerSlot(self, peer);
    releaseOwedBlocks(self, dp, slot);
    if (dp.peer_count > 0) dp.peer_count -= 1;
    self.refill_needed = true;
    clearPrefetchSlot(peer, idx);

    if (dp.peer_count == 0 and dp.blocks_received == 0) {
        const dp_key = DownloadingPieceKey{ .torrent_id = dp.torrent_id, .piece_index = dp.piece_index };
        _ = self.downloading_pieces.remove(dp_key);
        releaseDownload(self, dp.torrent_id, dp.piece_index);
        dp_mod.destroyDownloadingPieceFull(self.allocator, dp);
    }
}

pub fn prefetchSlotForPiece(peer: *const Peer, piece_index: u32) ?usize {
    var idx: usize = 0;
    while (idx < prefetch_piece_count) : (idx += 1) {
        if (prefetchPiece(peer, idx)) |queued_piece| {
            if (queued_piece == piece_index) return idx;
        }
    }
    return null;
}

pub fn prefetchDownloadingPiece(peer: *const Peer, idx: usize) ?*DownloadingPiece {
    if (idx == 0) return peer.next_downloading_piece;
    return peer.extra_prefetch_pieces[idx - 1].downloading_piece;
}

pub fn prefetchBuffer(peer: *const Peer, idx: usize) ?[]u8 {
    if (idx == 0) return peer.next_piece_buf;
    return peer.extra_prefetch_pieces[idx - 1].buf;
}

pub fn incrementPrefetchBlocksReceived(peer: *Peer, idx: usize) void {
    if (idx == 0) {
        peer.next_blocks_received += 1;
    } else {
        peer.extra_prefetch_pieces[idx - 1].blocks_received += 1;
    }
}

fn prefetchPiece(peer: *const Peer, idx: usize) ?u32 {
    if (idx == 0) return peer.next_piece;
    return peer.extra_prefetch_pieces[idx - 1].piece;
}

fn prefetchBlocksExpected(peer: *const Peer, idx: usize) u32 {
    if (idx == 0) return peer.next_blocks_expected;
    return peer.extra_prefetch_pieces[idx - 1].blocks_expected;
}

fn prefetchPipelineSent(peer: *const Peer, idx: usize) u32 {
    if (idx == 0) return peer.next_pipeline_sent;
    return peer.extra_prefetch_pieces[idx - 1].pipeline_sent;
}

fn setPrefetchSlot(peer: *Peer, idx: usize, piece_index: u32, dp: *DownloadingPiece, block_count: u32) void {
    if (idx == 0) {
        peer.next_piece = piece_index;
        peer.next_piece_buf = dp.buf;
        peer.next_downloading_piece = dp;
        peer.next_blocks_expected = block_count;
        peer.next_blocks_received = 0;
        peer.next_pipeline_sent = 0;
    } else {
        peer.extra_prefetch_pieces[idx - 1] = .{
            .piece = piece_index,
            .buf = dp.buf,
            .downloading_piece = dp,
            .blocks_expected = block_count,
            .blocks_received = 0,
            .pipeline_sent = 0,
        };
    }
}

fn setPrefetchSlotFrom(peer: *Peer, idx: usize, value: io_types.PrefetchPiece) void {
    if (idx == 0) {
        peer.next_piece = value.piece;
        peer.next_piece_buf = value.buf;
        peer.next_downloading_piece = value.downloading_piece;
        peer.next_blocks_expected = value.blocks_expected;
        peer.next_blocks_received = value.blocks_received;
        peer.next_pipeline_sent = value.pipeline_sent;
    } else {
        peer.extra_prefetch_pieces[idx - 1] = value;
    }
}

fn getPrefetchSlot(peer: *const Peer, idx: usize) io_types.PrefetchPiece {
    if (idx == 0) {
        return .{
            .piece = peer.next_piece,
            .buf = peer.next_piece_buf,
            .downloading_piece = peer.next_downloading_piece,
            .blocks_expected = peer.next_blocks_expected,
            .blocks_received = peer.next_blocks_received,
            .pipeline_sent = peer.next_pipeline_sent,
        };
    }
    return peer.extra_prefetch_pieces[idx - 1];
}

fn clearPrefetchSlot(peer: *Peer, idx: usize) void {
    if (idx == 0) {
        peer.next_piece = null;
        peer.next_piece_buf = null;
        peer.next_downloading_piece = null;
        peer.next_blocks_expected = 0;
        peer.next_blocks_received = 0;
        peer.next_pipeline_sent = 0;
    } else {
        peer.extra_prefetch_pieces[idx - 1] = .{};
    }
}

fn addPrefetchPipelineSent(peer: *Peer, idx: usize, count: u32) void {
    if (idx == 0) {
        peer.next_pipeline_sent += count;
    } else {
        peer.extra_prefetch_pieces[idx - 1].pipeline_sent += count;
    }
}

pub fn totalPrefetchPipelineSent(peer: *const Peer) u32 {
    var total = peer.next_pipeline_sent;
    for (peer.extra_prefetch_pieces) |slot| total += slot.pipeline_sent;
    return total;
}

fn compactPrefetchSlots(peer: *Peer) void {
    var write_idx: usize = 0;
    var read_idx: usize = 0;
    while (read_idx < prefetch_piece_count) : (read_idx += 1) {
        const value = getPrefetchSlot(peer, read_idx);
        if (value.piece == null) continue;
        if (write_idx != read_idx) {
            setPrefetchSlotFrom(peer, write_idx, value);
            clearPrefetchSlot(peer, read_idx);
        }
        write_idx += 1;
    }
}

fn requestPipelineDepth(peer: *const Peer) u32 {
    if (peer.transport != .utp) return pipeline_depth;

    // Mirror libtorrent's queue-time approach for uTP: newly connected or
    // silent peers get a small queue until they prove throughput, while fast
    // peers still ramp up to the normal cap.
    const min_depth: u32 = if (peer.bytes_downloaded_from == 0 and peer.current_dl_speed == 0) 32 else pipeline_depth;
    if (peer.current_dl_speed == 0) return min_depth;

    const wanted = (peer.current_dl_speed * request_queue_target_secs + request_block_size - 1) / request_block_size;
    return @min(pipeline_depth, @max(min_depth, @as(u32, @intCast(@min(wanted, pipeline_depth)))));
}

fn requestPrefetchPieceCount(peer: *const Peer) usize {
    _ = peer;
    return prefetch_piece_count;
}

fn markRequestQueueStarted(self: anytype, slot: u16) void {
    const peer = &self.peers[slot];
    if (peer.inflight_requests != 0) return;
    if (comptime @hasField(@TypeOf(self.*), "clock")) {
        self.peer_times[slot].request_started_at = self.clock.now();
    } else {
        self.peer_times[slot].request_started_at = 1;
    }
}

/// Get the slot index of a peer within the peers array.
fn peerSlot(self: anytype, peer: *const Peer) u16 {
    const base = @intFromPtr(self.peers.ptr);
    const addr = @intFromPtr(peer);
    return @intCast((addr - base) / @sizeOf(Peer));
}

/// 17 bytes per REQUEST: 4-byte len + 1-byte id + 12-byte payload
const request_size: usize = 17;

pub fn tryFillPipeline(self: anytype, slot: u16) !void {
    const peer = &self.peers[slot];
    if (peer.current_piece == null) return;
    if (peer.peer_choking) return;
    // Note: we no longer gate on send_pending here. The tracked-send system
    // (PendingSend with unique send_ids) supports multiple in-flight sends
    // per slot. Gating on send_pending was serializing pipeline refills,
    // adding up to 40ms latency per CQE batch when combined with Nagle.

    // The speed limits count what we ask for. Each request pays when it is sent.
    const allowed_bytes = self.allowance(peer.torrent_id, .download);
    if (allowed_bytes < pipeline_depth * request_block_size) self.refill_needed = true;
    if (allowed_bytes == 0) return;
    const allowed_requests: u32 = @intCast(@min(pipeline_depth, (allowed_bytes - 1) / request_block_size + 1));

    const tc = self.getTorrentContext(peer.torrent_id) orelse return;
    const sess = tc.session orelse return;
    const geometry = sess.geometry();

    var send_buf: [request_size * pipeline_depth]u8 = undefined;
    peer.request_target_depth = requestPipelineDepth(peer);
    const target_depth = @min(peer.request_target_depth, peer.inflight_requests + allowed_requests);

    // --- Phase 1: fill requests for current piece using DownloadingPiece ---
    var p1: u32 = 0; // requests to send for current piece this call
    if (peer.current_piece) |piece_index| {
        if (peer.downloading_piece) |dp| {
            // Multi-source fair-share cap: when multiple peers reference
            // the same DP, each peer's claim is bounded so it doesn't
            // monopolise. Computed every call so the cap shrinks as
            // additional peers join via tryJoinExistingPiece.
            // Multi-source claim caps:
            //
            // Two-part bound to balance single-source throughput against
            // multi-source distribution:
            //
            // 1. **Per-call cap** (`per_call_cap`): how many blocks any
            //    single tryFillPipeline invocation may claim. Pegged at
            //    `pipeline_depth / max_peers_per_piece` so a peer can't
            //    sweep an entire piece before peers still-handshaking
            //    have a chance to join via tryJoinExistingPiece.
            // 2. **Fair-share cap** (`remaining_share`): once peers HAVE
            //    joined, each is bounded to `blocks_total / peer_count`
            //    of the piece. Ceiling division so stranded blocks
            //    don't accrue when blocks_total % peer_count != 0.
            //
            // The per-call cap matters even when peer_count == 1: it
            // gives slow-handshake peers a window to land before the
            // first responder claims everything. Without it, the
            // multi-source picker degenerates to single-source whenever
            // one peer's handshake finishes first (always, modulo seed).
            const peer_count = @max(1, dp.peer_count);
            const fair_share: u16 = @intCast(@max(
                @as(u32, 1),
                (@as(u32, dp.blocks_total) + peer_count - 1) / peer_count,
            ));
            const already_attributed = dp.attributedCountForPeer(slot);
            const remaining_share: u16 = if (fair_share > already_attributed)
                fair_share - already_attributed
            else
                0;
            const per_call_cap: u16 = @max(1, pipeline_depth / max_peers_per_piece);
            const claim_cap: u16 = @min(per_call_cap, remaining_share);
            var claimed_this_call: u16 = 0;
            while (peer.inflight_requests + p1 < target_depth and
                claimed_this_call < claim_cap)
            {
                const block_idx = dp.nextUnrequestedBlock() orelse break;
                const req = geometry.requestForBlock(piece_index, block_idx) catch break;
                if (!dp.markBlockRequested(block_idx, slot)) break;
                writeRequestMsg(send_buf[p1 * request_size ..], req);
                p1 += 1;
                claimed_this_call += 1;
            }
        } else {
            // Legacy path (no DownloadingPiece -- should not happen after migration)
            while (peer.inflight_requests + p1 < target_depth and
                peer.pipeline_sent + p1 < peer.blocks_expected)
            {
                const req = geometry.requestForBlock(piece_index, peer.pipeline_sent + p1) catch break;
                writeRequestMsg(send_buf[p1 * request_size ..], req);
                p1 += 1;
            }
        }
    }

    // --- Phase 2: prefetch queued pieces if current is fully requested and pipeline has headroom ---
    var prefetch_counts = @as([prefetch_piece_count]u32, @splat(0));
    var prefetch_total: u32 = 0;
    const cur_fully_requested = if (peer.downloading_piece) |dp|
        dp.nextUnrequestedBlock() == null
    else if (peer.current_piece) |_|
        (peer.pipeline_sent + p1 >= peer.blocks_expected)
    else
        false;

    if (cur_fully_requested and peer.inflight_requests + p1 < target_depth and tc.disk.acceptsDownloads()) {
        compactPrefetchSlots(peer);
        const max_prefetch = requestPrefetchPieceCount(peer);
        var prefetch_idx: usize = 0;
        while (prefetch_idx < max_prefetch and
            peer.inflight_requests + p1 + prefetch_total < target_depth) : (prefetch_idx += 1)
        {
            if (prefetchPiece(peer, prefetch_idx) == null) {
                // The exit waits only for what is on its way.
                if (self.draining) break;
                const pt = tc.piece_tracker orelse break;
                const peer_bf: ?*const Bitfield = if (peer.availability) |*bf| bf else null;
                if (pt.claimPiece(peer_bf)) |next_idx| {
                    const next_dp = blk: {
                        const size = sess.layout.pieceSize(next_idx) catch |err| break :blk err;
                        if (!self.download_budget.canPrefetch(size)) {
                            self.download_budget.prefetch_deferrals +|= 1;
                            break :blk error.DownloadBackpressure;
                        }
                        const count = geometry.blockCount(next_idx) catch |err| break :blk err;
                        break :blk getOrCreateDownloadingPiece(self, peer.torrent_id, next_idx, size, count);
                    } catch {
                        pt.releasePiece(next_idx);
                        break;
                    };
                    addPrefetchPiece(self, peer, prefetch_idx, next_dp);
                } else addPrefetchPiece(self, peer, prefetch_idx, joinablePiece(self, slot, peer, false) orelse break);
            }

            if (prefetchPiece(peer, prefetch_idx)) |next_idx| {
                if (prefetchDownloadingPiece(peer, prefetch_idx)) |next_dp| {
                    const next_peer_count = @max(1, next_dp.peer_count);
                    const next_fair_share: u16 = @intCast(@max(
                        @as(u32, 1),
                        (@as(u32, next_dp.blocks_total) + next_peer_count - 1) / next_peer_count,
                    ));
                    const next_already = next_dp.attributedCountForPeer(slot);
                    const next_remaining: u16 = if (next_fair_share > next_already)
                        next_fair_share - next_already
                    else
                        0;
                    var next_claimed: u16 = 0;
                    while (peer.inflight_requests + p1 + prefetch_total < target_depth and
                        next_claimed < next_remaining)
                    {
                        const block_idx = next_dp.nextUnrequestedBlock() orelse break;
                        const req = geometry.requestForBlock(next_idx, block_idx) catch break;
                        if (!next_dp.markBlockRequested(block_idx, slot)) break;
                        writeRequestMsg(send_buf[(p1 + prefetch_total) * request_size ..], req);
                        prefetch_counts[prefetch_idx] += 1;
                        prefetch_total += 1;
                        next_claimed += 1;
                    }
                } else {
                    while (peer.inflight_requests + p1 + prefetch_total < target_depth and
                        prefetchPipelineSent(peer, prefetch_idx) + prefetch_counts[prefetch_idx] < prefetchBlocksExpected(peer, prefetch_idx))
                    {
                        const req = geometry.requestForBlock(next_idx, prefetchPipelineSent(peer, prefetch_idx) + prefetch_counts[prefetch_idx]) catch break;
                        writeRequestMsg(send_buf[(p1 + prefetch_total) * request_size ..], req);
                        prefetch_counts[prefetch_idx] += 1;
                        prefetch_total += 1;
                    }
                }
            }
        }
    }

    // --- Phase 3: a peer that owes us nothing and has nothing to do ---
    //
    // First it gets free blocks of the pieces that it helps with, also beyond
    // its fair share: the peers they were meant for are slower.
    //
    // Without free blocks the endgame begins for this peer. It gets one block
    // of such a piece that another peer was asked for before. libtorrent does
    // the same (`request_blocks.cpp`): one such block at a time, and only for a
    // peer without outstanding requests. Here a block is also asked of two
    // peers at most. `DownloadingPiece` remembers both, so that no peer is
    // asked again for a block that it still owes us; a choke or a disconnect
    // makes it forget. The block that arrives first is used, and the other peer
    // gets a CANCEL (`settleRequests`). So the last blocks are not stuck behind
    // a slow peer, and little is downloaded twice.
    //
    // The peer has the piece: both `claimPiece` and `tryJoinExistingPiece`
    // look at its bitfield. An honest peer must never be asked for a piece it
    // did not announce, or smart ban could blame it.
    if (peer.inflight_requests == 0) {
        // If the peer cannot help with its pieces any more, give it another one.
        if (p1 + prefetch_total == 0 and !self.draining and tc.disk.acceptsDownloads() and !canHelp(peer, slot)) {
            for (0..prefetch_piece_count) |i| {
                if (prefetchPiece(peer, i) != null) continue;
                if (joinablePiece(self, slot, peer, true)) |dp| addPrefetchPiece(self, peer, i, dp);
                break;
            }
        }
        for ([_]bool{ false, true }) |endgame| for (0..prefetch_piece_count + 1) |i| {
            if (p1 + prefetch_total > 0) break;
            const dp = (if (i == 0) peer.downloading_piece else prefetchDownloadingPiece(peer, i - 1)) orelse continue;
            var count: u32 = 0;
            while (count < if (endgame) 1 else @min(target_depth, pipeline_depth / max_peers_per_piece)) : (count += 1) {
                const block = (if (endgame) dp.nextStealableBlock(slot) else dp.nextUnrequestedBlock()) orelse break;
                const req = geometry.requestForBlock(dp.piece_index, block) catch break;
                if (endgame) dp.markBlockStolen(block, slot) else if (!dp.markBlockRequested(block, slot)) break;
                writeRequestMsg(send_buf[count * request_size ..], req);
            }
            if (i == 0) p1 = count else {
                prefetch_counts[i - 1] = count;
                prefetch_total = count;
            }
        };
    }

    return try submitPipelineRequests(self, slot, send_buf[0 .. (p1 + prefetch_total) * request_size], p1, prefetch_counts);
}

/// Whether the pieces of this peer have a block that it can be asked for.
fn canHelp(peer: *const Peer, slot: u16) bool {
    for (0..prefetch_piece_count + 1) |i| {
        const dp = (if (i == 0) peer.downloading_piece else prefetchDownloadingPiece(peer, i - 1)) orelse continue;
        if (dp.nextUnrequestedBlock() != null or dp.nextStealableBlock(slot) != null) return true;
    }
    return false;
}

fn addPrefetchPiece(self: anytype, peer: *Peer, idx: usize, dp: *DownloadingPiece) void {
    setPrefetchSlot(peer, idx, dp.piece_index, dp, dp.blocks_total);
    addPeerToPiece(self, dp, peer);
}

fn addPeerToPiece(self: anytype, dp: *DownloadingPiece, peer: *const Peer) void {
    dp.noteHolder(peerSlot(self, peer));
    const forgotten = dp.addPeer(peer.address);
    if (forgotten == 0) return;
    if (self.getTorrentContext(dp.torrent_id)) |tc| tc.wasted_bytes += @min(@as(u64, forgotten) * request_block_size, dp.buf.len);
}

fn writeRequestMsg(buf: []u8, req: anytype) void {
    std.mem.writeInt(u32, buf[0..4], 13, .big); // length prefix: 1 + 12
    buf[4] = 6; // REQUEST message id
    std.mem.writeInt(u32, buf[5..9], req.piece_index, .big);
    std.mem.writeInt(u32, buf[9..13], req.piece_offset, .big);
    std.mem.writeInt(u32, buf[13..17], req.length, .big);
}

/// Give back the blocks of requests that could not be sent, and try again soon.
fn releaseUnsentRequests(self: anytype, slot: u16, requests: []const u8) void {
    self.refill_needed = true;
    var i: usize = 0;
    while (i < requests.len) : (i += request_size) {
        const key = DownloadingPieceKey{
            .torrent_id = self.peers[slot].torrent_id,
            .piece_index = std.mem.readInt(u32, requests[i + 5 ..][0..4], .big),
        };
        const dp = self.downloading_pieces.get(key) orelse continue;
        _ = dp.releaseBlock(std.mem.readInt(u32, requests[i + 9 ..][0..4], .big) / @import("../torrent/blocks.zig").default_block_size, slot);
    }
}

/// `slot` has delivered a block. The peers in `asked` owed it to us, and no
/// longer do. The other one need not send it. If it does all the same, the
/// block is not counted against its requests again.
pub fn settleRequests(self: anytype, dp: *const DownloadingPiece, asked: [2]?u16, block_index: u16, slot: u16) void {
    for (asked) |maybe| {
        const debtor = maybe orelse continue;
        const peer = &self.peers[debtor];
        peer.inflight_requests -|= 1;
        if (peer.inflight_requests == 0) {
            self.peer_times[debtor].request_started_at = 0;
        } else if (debtor == slot) {
            self.peer_times[debtor].request_started_at = self.clock.now();
        }
        if (debtor == slot) continue;
        // Nothing else may tell it to go on.
        self.refill_needed = true;
        const tc = self.getTorrentContext(dp.torrent_id) orelse continue;
        const sess = tc.session orelse continue;
        const req = sess.geometry().requestForBlock(dp.piece_index, block_index) catch continue;
        self.giveBack(dp.torrent_id, .download, req.length);
        var message: [request_size]u8 = undefined;
        writeRequestMsg(&message, req);
        protocol.submitMessage(self, debtor, 8, message[5..]) catch |err| {
            log.debug("cancel failed", .{ .slot = debtor, .reason = err });
        };
    }
}

/// Submit the request batch via io_uring and update peer pipeline state.
fn submitPipelineRequests(
    self: anytype,
    slot: u16,
    buf: []u8,
    p1: u32, // requests for current piece
    prefetch_counts: [prefetch_piece_count]u32,
) !void {
    const peer = &self.peers[slot];
    var prefetch_total: u32 = 0;
    for (prefetch_counts) |count| prefetch_total += count;
    const total = p1 + prefetch_total;
    if (total == 0) return;

    // uTP peers: route through the uTP byte stream instead of io_uring send.
    if (peer.transport == .utp) {
        if (comptime !@hasField(@TypeOf(self.*), "utp_manager")) return error.NoUtpManager;
        utp_handler.utpSendData(self, slot, buf) catch return releaseUnsentRequests(self, slot, buf);
        markRequestQueueStarted(self, slot);
        peer.pipeline_sent += p1;
        for (prefetch_counts, 0..) |count, idx| {
            addPrefetchPipelineSent(peer, idx, count);
        }
        peer.inflight_requests += total;
        payForRequests(self, peer.torrent_id, buf);
        return;
    }

    const send_id = self.nextSendId();
    const ps = self.trackPendingSendCopy(slot, send_id, buf) catch return releaseUnsentRequests(self, slot, buf);

    self.submitPendingSend(ps);
    markRequestQueueStarted(self, slot);
    peer.pipeline_sent += p1;
    for (prefetch_counts, 0..) |count, idx| {
        addPrefetchPipelineSent(peer, idx, count);
    }
    peer.inflight_requests += total;
    payForRequests(self, peer.torrent_id, buf);
}

fn payForRequests(self: anytype, torrent_id: u32, requests: []const u8) void {
    var bytes: u64 = 0;
    var i: usize = 0;
    while (i < requests.len) : (i += request_size) bytes += std.mem.readInt(u32, requests[i + 13 ..][0..4], .big);
    self.spend(torrent_id, .download, bytes);
}

/// The peer will not send what it owes us of this piece.
fn releaseOwedBlocks(self: anytype, dp: *DownloadingPiece, slot: u16) void {
    const bytes = @as(u64, dp.releaseBlocksForPeer(slot)) * request_block_size;
    self.giveBack(dp.torrent_id, .download, @min(bytes, dp.buf.len));
}

pub fn hasPrefetchedPiece(peer: *const Peer) bool {
    for (0..prefetch_piece_count) |idx| {
        if (prefetchPiece(peer, idx) != null) return true;
    }
    return false;
}

/// The peer has delivered the last block of a piece that it only prefetches.
/// No other peer has a block to wait for then, so this one has to finish the
/// piece now. Its current piece goes to the head of the prefetch queue, and
/// comes back when the finished one is out of the way.
pub fn completePrefetchedPiece(self: anytype, slot: u16, prefetch_idx: usize) void {
    const peer = &self.peers[slot];
    const complete = getPrefetchSlot(peer, prefetch_idx);
    var idx = prefetch_idx;
    while (idx > 0) : (idx -= 1) setPrefetchSlotFrom(peer, idx, getPrefetchSlot(peer, idx - 1));
    setPrefetchSlotFrom(peer, 0, .{
        .piece = peer.current_piece,
        .buf = peer.piece_buf,
        .downloading_piece = peer.downloading_piece,
        .blocks_expected = peer.blocks_expected,
        .blocks_received = peer.blocks_received,
        .pipeline_sent = peer.pipeline_sent,
    });
    peer.current_piece = complete.piece;
    peer.piece_buf = complete.buf;
    peer.downloading_piece = complete.downloading_piece;
    peer.blocks_expected = complete.blocks_expected;
    peer.blocks_received = complete.blocks_received;
    peer.pipeline_sent = complete.pipeline_sent;
    completePieceDownload(self, slot);
}

/// After current piece completes: promote the head prefetch piece to current,
/// or fall back to markIdle if no prefetch piece is queued.
pub fn promoteNextPieceOrMarkIdle(self: anytype, slot: u16) void {
    const peer = &self.peers[slot];
    compactPrefetchSlots(peer);
    if (prefetchPiece(peer, 0) != null) {
        const promoted = getPrefetchSlot(peer, 0);
        peer.current_piece = promoted.piece;
        peer.piece_buf = promoted.buf;
        peer.downloading_piece = promoted.downloading_piece;
        peer.blocks_expected = promoted.blocks_expected;
        peer.blocks_received = promoted.blocks_received;
        peer.pipeline_sent = promoted.pipeline_sent;
        // inflight_requests covers pending requests for the promoted piece -- do not reset.
        var idx: usize = 0;
        while (idx + 1 < prefetch_piece_count) : (idx += 1) {
            setPrefetchSlotFrom(peer, idx, getPrefetchSlot(peer, idx + 1));
        }
        clearPrefetchSlot(peer, prefetch_piece_count - 1);

        // Check if the promoted piece is already complete (all blocks received)
        if (peer.downloading_piece) |dp| {
            if (dp.isComplete()) {
                completePieceDownload(self, slot);
            } else {
                tryFillPipeline(self, slot) catch {};
            }
        } else if (peer.blocks_received >= peer.blocks_expected) {
            completePieceDownload(self, slot);
        } else {
            // Refill pipeline: claim another next_piece and send remaining requests
            tryFillPipeline(self, slot) catch {};
        }
    } else {
        self.markIdle(slot);
    }
}

/// What the hasher needs to check a piece.
pub fn expectedHash(tc: *const TorrentContext, piece_index: u32) ?struct { [20]u8, Hasher.VerifyOptions } {
    const session = tc.session orelse return null;
    const layout = &session.layout;
    if (layout.version != .v2) {
        const v1_hash = session.pieceHash(piece_index) catch return null;
        const v2_hash = (if (layout.version == .hybrid) layout.v2PieceHash(piece_index) catch null else null) orelse
            return .{ v1_hash, .{} };
        return .{
            v1_hash,
            .{
                .hash_type = .both,
                .expected_hash_v2 = v2_hash,
                .v2_leaf_count = layout.v2LeafCount(piece_index) catch unreachable, // it has a hash
                .v2_length = layout.v2Length(piece_index) catch unreachable,
            },
        };
    }
    // A torrent from a magnet link has the hashes from the peers, if at all.
    const known = (layout.v2PieceHash(piece_index) catch null) orelse
        if (tc.missing_hashes) |missing| missing.get(piece_index) else null;
    return .{
        @splat(0),
        .{
            .hash_type = .sha256,
            .expected_hash_v2 = known orelse return null,
            .v2_leaf_count = layout.v2LeafCount(piece_index) catch unreachable, // it has a hash
        },
    };
}

/// Nobody can send a right piece, so nobody is to blame for this one.
pub fn stopContradictoryTorrent(self: anytype, torrent_id: u32, piece_index: u32) void {
    disk_io.failTorrent(self, torrent_id, .{ .operation = .check, .err = error.ContradictoryHashes, .piece_index = piece_index });
}

pub fn completePieceDownload(self: anytype, slot: u16) void {
    const peer = &self.peers[slot];
    const piece_index = peer.current_piece orelse return;
    const piece_buf = peer.piece_buf orelse return;
    const dp = peer.downloading_piece;

    const tc = self.getTorrentContext(peer.torrent_id) orelse return;
    if (tc.session == null) return;
    const pt = tc.piece_tracker orelse return;

    // `deinit` takes the hasher down, while completions of the ring still bring
    // blocks. Pieces that arrive during a graceful shutdown are still saved.
    // A missing hasher says nothing: without hasher threads, the fallback below
    // hashes here.
    if (self.is_deiniting) {
        cleanupCompletionFailure(self, peer, dp, piece_index);
        return;
    }

    // From here on nobody asks for the piece, unless its hash is wrong or the
    // write fails. If another copy came first, this one is dropped: the hashes
    // may be gone when that one is complete.
    if (!pt.markArrived(piece_index)) {
        tc.wasted_bytes += piece_buf.len;
        cleanupDuplicateCompletion(self, peer, dp, piece_index);
        return;
    }

    const hash, var options = expectedHash(tc, piece_index) orelse {
        log.debug("piece hash unknown", .{ .torrent_id = peer.torrent_id, .piece = piece_index });
        cleanupCompletionFailure(self, peer, dp, piece_index);
        return;
    };
    options.slot_generation = self.slot_generations[slot];

    if (self.hasher) |h| {
        // Submit to background hasher thread (non-blocking)
        h.submitVerifyEx(slot, piece_index, piece_buf, hash, peer.torrent_id, options) catch {
            cleanupCompletionFailure(self, peer, dp, piece_index);
            return;
        };
        self.download_budget.hashing += piece_buf.len;
        // Don't free piece_buf -- the hasher owns it now.
        // Clean up the DownloadingPiece metadata (block_infos) but keep the buffer.
        if (dp) |d| {
            // Results are consumed on this loop. Publish attribution only
            // for accepted jobs, while the delivery column is still alive.
            snapshotAttributionForSmartBan(self, d);
            // Remove from registry
            const dp_key = DownloadingPieceKey{ .torrent_id = d.torrent_id, .piece_index = d.piece_index };
            _ = self.downloading_pieces.remove(dp_key);
            // Detach all peers still referencing this DP (they will get markIdle)
            detachAllPeersExcept(self, d, slot);
            // Free metadata only (not the buffer -- hasher owns it)
            self.download_pool.releaseMetadata(self.allocator, d);
        }
        // The peer can start downloading another piece immediately.
        peer.piece_buf = null;
        peer.downloading_piece = null;
        peer.current_piece = null;
        peer.blocks_received = 0;
        peer.blocks_expected = 0;
        peer.pipeline_sent = 0;
        promoteNextPieceOrMarkIdle(self, slot);
    } else {
        // Fallback: inline verification and write (blocks event loop).
        // This path is only reached if the hasher thread pool failed to create.
        const check = Hasher.check(piece_buf, hash, options);
        if (check.is_contradiction) stopContradictoryTorrent(self, peer.torrent_id, piece_index);
        if (check.valid) {
            // The write may fail at once, and gives the piece up then. That does
            // nothing while somebody seems to download the piece.
            if (dp) |d| {
                const dp_key = DownloadingPieceKey{ .torrent_id = d.torrent_id, .piece_index = d.piece_index };
                _ = self.downloading_pieces.remove(dp_key);
                detachAllPeersExcept(self, d, slot);
                self.download_pool.releaseMetadata(self.allocator, d);
            }
            peer.piece_buf = null;
            peer.downloading_piece = null;
            // Takes ownership of the buffer.
            disk_io.startPieceWrite(self, peer.torrent_id, piece_index, slot, piece_buf);
        } else {
            // Hash mismatch -- release piece and free buffer
            if (dp) |d| {
                const dp_key = DownloadingPieceKey{ .torrent_id = d.torrent_id, .piece_index = d.piece_index };
                _ = self.downloading_pieces.remove(dp_key);
                detachAllPeersExcept(self, d, slot);
                dp_mod.destroyDownloadingPieceFull(self.allocator, d);
            } else {
                self.allocator.free(piece_buf);
            }
            releaseArrived(self, peer.torrent_id, piece_index);
            peer.piece_buf = null;
            peer.downloading_piece = null;
        }
        peer.current_piece = null;
        self.markIdle(slot);
    }
}

/// Clean up after a duplicate completion: another peer's contribution
/// already verified-and-persisted this piece. Free our piece buffer and
/// detach without re-verifying or releasing the (already-complete) piece.
/// See the comment at the call site in `completePieceDownload`.
fn cleanupDuplicateCompletion(
    self: anytype,
    peer: *Peer,
    dp: ?*DownloadingPiece,
    piece_index: u32,
) void {
    _ = piece_index;
    if (dp) |d| {
        const dp_key = DownloadingPieceKey{ .torrent_id = d.torrent_id, .piece_index = d.piece_index };
        // Only the slot that *first* completed registered the DP; subsequent
        // completers may have detached already. fetchRemove is idempotent.
        _ = self.downloading_pieces.remove(dp_key);
        const slot = peerSlot(self, peer);
        detachAllPeersExcept(self, d, slot);
        dp_mod.destroyDownloadingPieceFull(self.allocator, d);
    } else {
        if (peer.piece_buf) |buf| self.allocator.free(buf);
    }
    peer.piece_buf = null;
    peer.downloading_piece = null;
    peer.current_piece = null;
    promoteNextPieceOrMarkIdle(self, peerSlot(self, peer));
}

/// Clean up after a failed piece completion (hash lookup failure, hasher submit failure, etc.).
/// Releases the piece back to the tracker and marks the peer idle.
fn cleanupCompletionFailure(
    self: anytype,
    peer: *Peer,
    dp: ?*DownloadingPiece,
    piece_index: u32,
) void {
    if (dp) |d| {
        const dp_key = DownloadingPieceKey{ .torrent_id = d.torrent_id, .piece_index = d.piece_index };
        _ = self.downloading_pieces.remove(dp_key);
        const slot = peerSlot(self, peer);
        detachAllPeersExcept(self, d, slot);
        dp_mod.destroyDownloadingPieceFull(self.allocator, d);
    } else {
        if (peer.piece_buf) |buf| self.allocator.free(buf);
    }
    releaseArrived(self, peer.torrent_id, piece_index);
    peer.piece_buf = null;
    peer.downloading_piece = null;
    peer.current_piece = null;
    self.markIdle(peerSlot(self, peer));
}

/// Detach all peers from a DownloadingPiece except the specified slot.
/// Used when a piece completes -- the completing peer handles its own cleanup,
/// but other peers referencing the same DP need to be detached and re-queued.
fn detachAllPeersExcept(self: anytype, dp: *DownloadingPiece, except_slot: u16) void {
    // This list belongs to the piece, so a failed append to a torrent's
    // peer index or a swap removal in markIdle cannot hide a reference.
    if (dp.holder_count != 0 and dp.holder_count <= dp.holders.len and dp.peer_count <= dp.holder_count) {
        for (dp.holders[0..dp.holder_count]) |slot| detachPieceSlot(self, dp, slot, except_slot);
    } else {
        for (0..self.peerSlots().len) |i| detachPieceSlot(self, dp, @intCast(i), except_slot);
    }
}

fn detachPieceSlot(self: anytype, dp: *DownloadingPiece, slot: u16, except_slot: u16) void {
    const p = &self.peers[slot];
    var removed = false;
    for (0..prefetch_piece_count) |idx| {
        if (prefetchDownloadingPiece(p, idx) == dp) {
            clearPrefetchSlot(p, idx);
            removed = true;
        }
    }
    if (removed) compactPrefetchSlots(p);
    if (slot != except_slot and p.downloading_piece == dp) {
        p.downloading_piece = null;
        p.piece_buf = null;
        p.current_piece = null;
        p.blocks_received = 0;
        p.blocks_expected = 0;
        p.pipeline_sent = 0;
        self.markIdle(slot);
    }
}

/// Process completed hash results from the background hasher.
/// Called each tick from the event loop.
pub fn processHashResults(self: anytype) void {
    const h = self.hasher orelse return;
    const results = h.drainResultsInto(&self.hash_result_swap);
    for (results) |result| {
        if (result.read_id != 0) {
            seed_handler.takeCheck(self, result.read_id, .{ .valid = result.valid, .is_contradiction = result.is_contradiction });
            continue;
        }
        // Route recheck results to the correct async recheck state machine
        if (result.is_recheck) {
            var found = false;
            for (self.rechecks.items) |rc| {
                if (rc.id == result.torrent_id) {
                    rc.handleHashResult(result);
                    found = true;
                    break;
                }
            }
            if (!found) {
                self.allocator.free(result.piece_buf);
            }
            continue;
        }

        self.download_budget.hashing -= result.piece_buf.len;
        // Use torrent_id stored in the hash result (not from the slot,
        // which may have been freed and reassigned since submission).
        const torrent_id = result.torrent_id;
        const tc = self.getTorrentContext(torrent_id) orelse {
            if (self.smart_ban) |sb| sb.discardAttribution(torrent_id, result.piece_index, result.piece_buf);
            self.allocator.free(result.piece_buf);
            continue;
        };

        if (result.is_contradiction) {
            if (self.smart_ban) |sb| sb.discardAttribution(torrent_id, result.piece_index, result.piece_buf);
            stopContradictoryTorrent(self, torrent_id, result.piece_index);
            tc.wasted_bytes +%= result.piece_buf.len;
            releaseArrived(self, torrent_id, result.piece_index);
            self.allocator.free(result.piece_buf);
        } else if (result.valid) {
            // Smart Ban Phase 0: reward peer on successful hash verification.
            if (isWebSeedSentinelSlot(result.slot)) {
                if (tc.web_seed_manager) |wsm| wsm.markVerified(0xFFFF - result.slot);
            } else {
                const contributor = &self.peers[result.slot];
                if (contributor.state != .free and result.slot_generation == self.slot_generations[result.slot]) {
                    rewardPeerTrust(contributor);
                }
            }

            // Smart Ban Phase 2: if this piece previously failed, compare
            // per-block digests from the now-verified buffer against stored
            // records.  Peers whose blocks changed between the failed and
            // passing downloads get banned.
            if (self.smart_ban) |sb| {
                const block_size: u32 = 16 * 1024;
                if (sb.onPiecePassed(torrent_id, result.piece_index, result.piece_buf, block_size)) |bad| {
                    defer self.allocator.free(bad);
                    smartBanCorruptPeers(self, bad);
                } else |_| {}
            }

            disk_io.startPieceWrite(self, torrent_id, result.piece_index, result.slot, result.piece_buf);
        } else {
            tc.wasted_bytes +%= @as(u64, @intCast(result.piece_buf.len));

            // The peer that sent the last block is to blame only if it sent
            // all the others too. In a shared piece, smart ban finds the bad
            // block when the piece is right the next time.
            const contributor: ?*Peer = if (isWebSeedSentinelSlot(result.slot)) null else peer: {
                // It may have left by now, and another peer may have its slot.
                const p = &self.peers[result.slot];
                const stayed = p.state != .free and result.slot_generation == self.slot_generations[result.slot];
                break :peer if (stayed) p else null;
            };
            const alone = if (contributor) |p|
                (if (self.smart_ban) |sb| sb.sentAlone(torrent_id, result.piece_index, result.piece_buf, p.address) else true)
            else
                false;

            // Smart Ban Phase 1: record per-block hashes + peer attribution
            // from the failed piece BEFORE freeing the buffer.  When the
            // piece is re-downloaded and passes, we'll compare block hashes
            // to identify which peer(s) sent corrupt data.
            if (self.smart_ban) |sb| {
                const block_size: u32 = 16 * 1024;
                sb.onPieceFailed(torrent_id, result.piece_index, result.piece_buf, block_size) catch {};
            }

            // Without this a web seed would send the same again, as fast as it can.
            if (isWebSeedSentinelSlot(result.slot)) {
                if (tc.web_seed_manager) |wsm| wsm.markWrong(0xFFFF - result.slot, self.clock.now());
            }

            // Hash mismatch -- release piece back to pool
            releaseArrived(self, torrent_id, result.piece_index);
            self.allocator.free(result.piece_buf);

            // Smart Ban Phase 0: penalize peer on hash failure.
            if (alone) {
                const peer = contributor.?;
                const should_ban = penalizePeerTrust(peer);
                if (should_ban) {
                    log.warn("banning peer", .{
                        .address = peer.address,
                        .slot = result.slot,
                        .trust_points = peer.trust_points,
                        .hashfails = peer.hashfails,
                    });
                    self.banBadPeer(peer.address, "smart ban: too many hash failures");
                    self.removePeer(result.slot);
                }
            }
        }
    }
    // Results are already swapped out of the hasher -- no clearResults needed.
    self.hash_result_swap.clearRetainingCapacity();
}

// ── Peer timeout ───────────────────────────────────────

pub fn checkPeerTimeouts(self: anytype) void {
    const now = self.clock.now();
    if (self.peer_timeouts_at == now) return;
    self.peer_timeouts_at = now;
    var to_remove = std.ArrayList(u16).empty;
    defer to_remove.deinit(self.allocator);

    for (self.active_peer_slots.items) |slot| {
        const times = self.peer_times[slot];
        if (times.last_activity == 0) continue;
        if (now - times.last_activity <= @min(peer_handshake_timeout_secs, peer_timeout_secs) and
            (times.request_started_at == 0 or now - times.request_started_at <= request_timeout_secs)) continue;
        const peer = &self.peers[slot];
        if (peer.state == .free or peer.state == .disconnecting) continue;

        if ((peer.state == .active_recv_header or peer.state == .active_recv_body) and
            peer.inflight_requests > 0 and
            times.request_started_at > 0 and
            now - times.request_started_at > request_timeout_secs)
        {
            to_remove.append(self.allocator, slot) catch break;
            continue;
        }

        const timeout_secs = switch (peer.state) {
            // One that dialed us may be quiet, but not owe us blocks.
            .active_recv_header, .active_recv_body => if (peer.mode == .inbound) continue else peer_timeout_secs,
            else => peer_handshake_timeout_secs,
        };

        if (now - times.last_activity > timeout_secs) {
            to_remove.append(self.allocator, slot) catch break;
        }
    }

    for (to_remove.items) |slot| self.removePeer(slot);
}

const keepalive_interval_secs: i64 = 90; // send keep-alive if we've been quiet for this long
const utp_keepalive_interval_secs: i64 = 15;
const utp_keepalive_interval_us: u32 = @intCast(utp_keepalive_interval_secs * std.time.us_per_s);

/// Send keep-alive messages to peers we haven't sent anything to recently.
/// Prevents remote peers from disconnecting us for inactivity.
pub fn sendKeepAlives(self: anytype) void {
    const now = self.clock.now();
    if (self.peer_keepalives_at == now) return;
    var deferred = false;
    for (self.active_peer_slots.items) |slot| {
        const times = &self.peer_times[slot];
        const peer = &self.peers[slot];
        if (peer.transport == .utp) {
            if (times.last_activity == 0 or now - times.last_activity < utp_keepalive_interval_secs) continue;
        } else {
            if (times.last_activity == 0 or now - times.last_activity <= keepalive_interval_secs) continue;
        }
        if (peer.state != .active_recv_header and peer.state != .active_recv_body) continue;
        if (peer.send_pending) {
            // Retry at once if the queue clears in this same second.
            deferred = true;
            continue;
        }

        // BEP 3 keep-alive: 4 zero bytes (length-prefix only, no message ID)
        if (peer.transport == .utp) {
            const utp_slot = peer.utp_slot orelse continue;
            const mgr = self.utp_manager orelse continue;
            const sock = mgr.getSocket(utp_slot) orelse continue;
            if (sock.state != .connected) continue;
            if (sock.outBufCount() != 0) continue;
            if (sock.hasPendingSend()) continue;
            if (self.clock.nowUs32() -% sock.last_recv_time < utp_keepalive_interval_us) continue;
            var keepalive = [_]u8{ 0, 0, 0, 0 };
            utp_handler.utpSendData(self, slot, &keepalive) catch continue;
        } else {
            var keepalive = [_]u8{ 0, 0, 0, 0 };
            const send_id = self.nextSendId();
            const ps = self.trackPendingSendCopy(slot, send_id, &keepalive) catch continue;
            self.submitPendingSend(ps);
        }
        times.last_activity = now;
    }
    self.peer_keepalives_at = if (deferred) null else now;
}

// ── Choking algorithm (tit-for-tat) ─────────────────

pub fn recalculateUnchokes(self: anytype) void {
    const now = self.clock.now();
    if (now - self.last_unchoke_recalc < unchoke_interval_secs) return;
    self.last_unchoke_recalc = now;

    // Collect all active peers that are interested in our data
    var interested_peers: [max_peers]u16 = undefined;
    var interested_count: u32 = 0;
    var is_seeding = true; // true if we are seed-only (no download-mode peers)

    for (self.active_peer_slots.items) |slot| {
        const peer = &self.peers[slot];
        if (peer.state == .free or peer.state == .disconnecting) continue;
        if (!peer.peer_interested) continue;
        if (peer.mode == .outbound) is_seeding = false;
        if (interested_count < max_peers) {
            interested_peers[interested_count] = slot;
            interested_count += 1;
        }
    }

    if (interested_count == 0) return;

    // Sort by download speed (tit-for-tat: unchoke peers that send us the most).
    // When seeding, sort by upload speed instead (prefer fast downloaders).
    const peers_slice = interested_peers[0..interested_count];
    const Ctx = @TypeOf(self);
    if (is_seeding) {
        std.mem.sort(u16, peers_slice, self, struct {
            fn lessThan(ctx: Ctx, a: u16, b: u16) bool {
                return ctx.peers[a].current_ul_speed > ctx.peers[b].current_ul_speed;
            }
        }.lessThan);
    } else {
        std.mem.sort(u16, peers_slice, self, struct {
            fn lessThan(ctx: Ctx, a: u16, b: u16) bool {
                return ctx.peers[a].current_dl_speed > ctx.peers[b].current_dl_speed;
            }
        }.lessThan);
    }

    // Unchoke top max_unchoked by performance
    var unchoked: u32 = 0;
    var optimistic_slot: ?u16 = null;
    for (peers_slice) |slot| {
        if (unchoked < max_unchoked) {
            const peer = &self.peers[slot];
            if (peer.am_choking) {
                peer.am_choking = false;
                protocol.submitMessage(self, slot, 1, &.{}) catch {};
            }
            unchoked += 1;
        } else {
            // First peer past the performance cut-off is the optimistic candidate
            if (optimistic_slot == null) optimistic_slot = slot;
        }
    }

    // Optimistic unchoke: rotate one random interested peer every 30 seconds
    if (interested_count > max_unchoked and now - self.last_optimistic_unchoke >= optimistic_unchoke_interval_secs) {
        self.last_optimistic_unchoke = now;
        // Pick a random peer from beyond the performance-unchoked set
        const remaining = interested_count - @min(max_unchoked, interested_count);
        if (remaining > 0) {
            const rand_idx = @as(u32, @truncate(@as(u64, @bitCast(now)))) % remaining;
            optimistic_slot = peers_slice[max_unchoked + rand_idx];
        }
    }

    // Unchoke optimistic slot, choke everyone else beyond max_unchoked
    for (peers_slice[unchoked..]) |slot| {
        const peer = &self.peers[slot];
        if (optimistic_slot != null and slot == optimistic_slot.?) {
            if (peer.am_choking) {
                peer.am_choking = false;
                protocol.submitMessage(self, slot, 1, &.{}) catch {};
            }
        } else {
            if (!peer.am_choking) {
                peer.am_choking = true;
                peer.waiting_requests.clearRetainingCapacity();
                protocol.submitMessage(self, slot, 0, &.{}) catch {};
            }
        }
    }
}

// ── Re-announce ─────────────────────────────────────────

/// Pick up peers discovered by daemon tracker sessions.
/// The standalone announce thread was removed — all announces go through HttpExecutor.
pub fn checkReannounce(self: anytype) void {
    const results = blk: {
        self.announce_mutex.lock();
        defer self.announce_mutex.unlock();
        if (self.announce_results.items.len == 0) break :blk null;
        const drained = self.announce_results;
        self.announce_results = std.ArrayList(@TypeOf(self.*).AnnounceResult).empty;
        break :blk drained;
    };
    if (results) |owned_results| {
        defer {
            for (owned_results.items) |result| self.allocator.free(result.peers);
            var drained = owned_results;
            drained.deinit(self.allocator);
        }
        for (owned_results.items) |result| {
            for (result.peers) |addr| {
                _ = self.enqueuePeerCandidateWithSwarmHash(addr, result.torrent_id, result.swarm_hash, .tracker) catch continue;
            }
        }
    }
}

// ── BEP 11: Peer Exchange ─────────────────────────────

/// Send PEX messages to all eligible peers at the BEP 11 interval.
/// Also ensures torrent PEX state is initialized for non-private torrents.
pub fn checkPex(self: anytype) void {
    if (!self.pex_enabled) return;
    if (self.active_peer_slots.items.len == 0) return;

    const now = self.clock.now();

    for (self.torrents_with_peers.items) |tid| {
        const tc = self.getTorrentContext(tid) orelse continue;

        // PEX is disabled for private torrents (BEP 27)
        if (tc.is_private) continue;

        var has_connected_peers = false;

        // Update the torrent's connected peers set
        for (tc.peer_slots.items) |peer_slot| {
            const peer = &self.peers[peer_slot];
            if (peer.state == .free or peer.state == .connecting or peer.state == .disconnecting) continue;
            // Only include peers that have completed the handshake
            if (peer.state != .active_recv_header and peer.state != .active_recv_body) continue;

            has_connected_peers = true;
            if (tc.pex_state == null) {
                const tps = self.allocator.create(pex_mod.TorrentPexState) catch break;
                tps.* = pex_mod.TorrentPexState{};
                tc.pex_state = tps;
            }
            const torrent_pex = tc.pex_state orelse break;

            const flags = pex_mod.PeerFlags{
                .seed = peer.mode == .inbound or peer.upload_only,
                .utp = peer.transport == .utp,
            };
            torrent_pex.addPeer(self.allocator, peer.address, flags);
        }

        if (!has_connected_peers or tc.pex_state == null) continue;

        // Send PEX messages to each eligible peer for this torrent
        for (tc.peer_slots.items) |pi| {
            const peer = &self.peers[pi];
            if (peer.state == .free or peer.state == .disconnecting) continue;
            if (peer.state != .active_recv_header and peer.state != .active_recv_body) continue;
            if (peer.send_pending) continue;

            // Check if peer supports ut_pex
            const peer_pex_id = if (peer.extension_ids) |ids| ids.ut_pex else 0;
            if (peer_pex_id == 0) continue;

            // Rate-limit PEX messages per peer
            if (peer.pex_state) |ps| {
                if (now - ps.last_pex_time < pex_mod.pex_interval_secs) continue;
            }

            protocol.submitPexMessage(self, pi) catch |err| {
                log.debug("PEX send failed", .{ .slot = pi, .reason = err });
            };
        }
    }
}

/// Update speed counters for all active torrents and individual peers (called from tick).
pub fn updateSpeedCounters(self: anytype) void {
    const now = self.clock.now();

    // Update per-peer speed counters. The time is in whole seconds.
    if (self.peer_speeds_at != now) {
        self.peer_speeds_at = now;
        for (self.active_peer_slots.items) |slot| {
            const peer = &self.peers[slot];
            if (peer.state == .free) continue;

            if (peer.last_speed_check == 0) {
                // First check: initialize baselines, no speed yet
                peer.last_speed_check = now;
                peer.last_dl_bytes = peer.bytes_downloaded_from;
                peer.last_ul_bytes = peer.bytes_uploaded_to;
                continue;
            }

            const peer_elapsed = now - peer.last_speed_check;
            if (peer_elapsed < 2) continue;

            const peer_elapsed_u: u64 = @intCast(peer_elapsed);
            const peer_dl_delta = peer.bytes_downloaded_from -| peer.last_dl_bytes;
            const peer_ul_delta = peer.bytes_uploaded_to -| peer.last_ul_bytes;

            peer.current_dl_speed = peer_dl_delta / peer_elapsed_u;
            peer.current_ul_speed = peer_ul_delta / peer_elapsed_u;
            peer.last_speed_check = now;
            peer.last_dl_bytes = peer.bytes_downloaded_from;
            peer.last_ul_bytes = peer.bytes_uploaded_to;
        }
    }

    // Update per-torrent speed counters. The time is in whole seconds.
    if (self.torrent_speeds_at == now) return;
    self.torrent_speeds_at = now;
    for (self.active_torrent_ids.items) |tid| {
        const tc = self.getTorrentContext(tid) orelse continue;
        const dl_total = tc.downloaded_bytes;
        const ul_total = tc.uploaded_bytes;

        if (tc.last_speed_check == 0) {
            // First check: initialize baselines, no speed yet
            tc.last_speed_check = now;
            tc.last_dl_bytes = dl_total;
            tc.last_ul_bytes = ul_total;
            continue;
        }

        const elapsed = now - tc.last_speed_check;
        if (elapsed < 2) continue;

        const elapsed_u: u64 = @intCast(elapsed);
        const dl_delta = dl_total -| tc.last_dl_bytes;
        const ul_delta = ul_total -| tc.last_ul_bytes;

        tc.current_dl_speed = dl_delta / elapsed_u;
        tc.current_ul_speed = ul_delta / elapsed_u;
        tc.last_speed_check = now;
        tc.last_dl_bytes = dl_total;
        tc.last_ul_bytes = ul_total;
    }
}

// ── BEP 21: Partial Seed Detection ──────────────────────

/// Check if any torrent has transitioned to partial seed state (all wanted
/// pieces complete but not all pieces in the torrent). When detected, set
/// the torrent's `upload_only` flag and re-send extension handshakes to
/// all connected peers so they know we are upload_only.
pub fn checkPartialSeed(self: anytype) void {
    for (self.torrents_with_peers.items) |tid| {
        const tc = self.getTorrentContext(tid) orelse continue;
        const pt = tc.piece_tracker orelse continue;

        const should_be_upload_only = pt.isPartialSeed();

        // Only act on transitions (false -> true or true -> false)
        if (tc.upload_only == should_be_upload_only) continue;

        tc.upload_only = should_be_upload_only;

        if (should_be_upload_only) {
            log.info("became partial seed", .{ .torrent_id = tid });
        } else {
            log.info("no longer partial seed", .{ .torrent_id = tid });
        }

        // Re-send extension handshake to all connected peers for this torrent
        // so they learn about our upload_only state change.
        for (tc.peer_slots.items) |pi| {
            const peer = &self.peers[pi];
            if (peer.state == .free or peer.state == .disconnecting) continue;
            if (peer.state != .active_recv_header and peer.state != .active_recv_body) continue;
            if (!peer.extensions_supported) continue;
            if (peer.send_pending) continue;

            protocol.submitExtensionHandshake(self, pi) catch |err| {
                log.debug("BEP 21 handshake resend failed", .{ .slot = pi, .reason = err });
            };
        }
    }
}

// ── Smart Ban Phase 0: trust point helpers ────────────────

/// Penalize a peer for a hash failure. Returns true if the peer should be banned.
/// Increments hashfails (saturating), decrements trust_points by 2 (saturating).
fn penalizePeerTrust(peer: *Peer) bool {
    peer.hashfails +|= 1;
    peer.trust_points -|= 2;
    return peer.trust_points <= trust_ban_threshold;
}

/// Reward a peer for a successful hash verification (slow recovery).
/// Only increments trust_points if currently negative.
fn rewardPeerTrust(peer: *Peer) void {
    if (peer.trust_points < 0) {
        peer.trust_points += 1;
    }
}

/// Returns true if the given slot is a web seed sentinel (not a real peer slot).
/// Web seed sentinel slots are >= max_peers and handled separately by WebSeedManager.
pub fn isWebSeedSentinelSlot(slot: u16) bool {
    return slot >= max_peers;
}

/// The sentinel slot of a web seed of the torrent. The seeds that are too many
/// for that share the last one.
pub fn slotOfWebSeed(seed_index: usize) u16 {
    return @intCast(0xFFFF - @min(seed_index, 0xFFFF - max_peers));
}

/// A reconnect can reuse a slot before the piece completes. Use the
/// endpoint captured at delivery and mask non-peer blocks before copying.
fn snapshotAttributionForSmartBan(self: anytype, d: *DownloadingPiece) void {
    const sb = self.smart_ban orelse return;
    for (d.block_infos, d.deliveries) |bi, *source| {
        if (bi.state != .received or isWebSeedSentinelSlot(bi.peer_slot)) source.* = .unknown;
    }
    sb.snapshotDeliveries(d.torrent_id, d.piece_index, d.buf, d.deliveries) catch {};
}

/// Free what only the download needed: called once for every piece, after it
/// was verified and written to disk. See `docs/piece-hash-lifecycle.md`.
///
/// `TorrentSession` owns the session; `tc.session` is a read-only view of it,
/// and this is the one place in the event loop that changes it.
pub fn onPieceVerifiedAndPersisted(
    self: anytype,
    torrent_id: u32,
    piece_index: u32,
) void {
    const tc = self.getTorrentContext(torrent_id) orelse return;
    const sess_const = tc.session orelse return;
    const sess: *session_mod.Session = @constCast(sess_const);
    const pt = tc.piece_tracker orelse return;

    have.note(self, tc, piece_index);
    for (self.rechecks.items) |rc| {
        if (rc.session == sess_const) rc.notePieceWritten(piece_index);
    }

    // v2/hybrid: drop any cached Merkle tree for the file containing
    // this piece if all of that file's pieces are now complete. Per-file
    // `pieces_root` (32 bytes) stays in metainfo; only the derived
    // per-piece SHA-256 tree is evicted.
    if (tc.merkle_cache) |mc| {
        if (sess.layout.version != .v1) {
            const file_idx = fileIndexForPiece(&sess.layout, piece_index);
            if (file_idx) |fi| mc.evictCompletedFile(fi, &pt.complete);
        }
    }

    // Skipped files may be wanted later, so the hashes go only when every
    // piece is there. A running recheck still reads them, and may yet find
    // pieces missing; it frees them itself.
    const full_complete = pt.isFullComplete();
    if (full_complete and !self.isRechecking(sess)) sess.freePieces();

    // The wanted files are done: put them on disk now, not at the next
    // periodic sync, and step the session without waiting for a scan of a
    // large collection.
    const wanted_complete = pt.isComplete();
    if (wanted_complete or full_complete) {
        if (@hasDecl(@TypeOf(self.*), "noteSessionAttention")) self.noteSessionAttention(torrent_id);
    }
    if (wanted_complete) {
        // Don't leave a cache of large pieces on a seeder.
        if (self.download_budget.assembling == 0 and self.download_budget.downstream() == 0)
            self.download_pool.clearPayloads(self.allocator);
        self.submitTorrentSync(torrent_id, true);
    }
}

/// Helper: locate the file containing `piece_index` for v2/hybrid layouts.
/// v2 layouts are file-aligned so a piece belongs to exactly one file;
/// hybrid uses v1 spans (multi-file pieces possible) so we return the
/// first file in range as the canonical owner.
fn fileIndexForPiece(lyt: *const @import("../torrent/layout.zig").Layout, piece_index: u32) ?u32 {
    for (lyt.files, 0..) |file, idx| {
        if (file.length == 0) continue;
        if (piece_index >= file.first_piece and piece_index < file.end_piece_exclusive) {
            return @intCast(idx);
        }
    }
    return null;
}

/// Smart Ban Phase 2: given the peer addresses identified as having sent
/// corrupt blocks, ban them via the BanList and disconnect matching peer
/// slots.  Called from the hash-pass path in processHashResults.
pub fn smartBanCorruptPeers(self: anytype, bad_peers: []const net.Address) void {
    if (bad_peers.len == 0) return;
    if (self.ban_list == null) return;

    for (bad_peers) |addr| {
        self.banBadPeer(addr, "smart ban: sent corrupt block in failed piece");
        log.warn("smart ban for sending corrupt blocks", .{ .address = addr });

        // Disconnect any currently-connected peer with this address.
        for (self.peerSlots(), 0..) |*p, i| {
            if (p.state == .free) continue;
            if (p.address.eql(addr)) {
                self.removePeer(@intCast(i));
            }
        }
    }
}

// ── Tests ─────────────────────────────────────────────────

test "writeRequestMsg formats 17-byte request message correctly" {
    var buf: [17]u8 = undefined;
    const req = .{
        .piece_index = @as(u32, 42),
        .piece_offset = @as(u32, 16384),
        .length = @as(u32, 16384),
    };
    writeRequestMsg(&buf, req);

    // 4-byte big-endian length = 13 (1 byte id + 12 byte payload)
    try std.testing.expectEqual(@as(u32, 13), std.mem.readInt(u32, buf[0..4], .big));
    // 1-byte message id = 6 (REQUEST)
    try std.testing.expectEqual(@as(u8, 6), buf[4]);
    // piece_index = 42
    try std.testing.expectEqual(@as(u32, 42), std.mem.readInt(u32, buf[5..9], .big));
    // piece_offset = 16384
    try std.testing.expectEqual(@as(u32, 16384), std.mem.readInt(u32, buf[9..13], .big));
    // length = 16384
    try std.testing.expectEqual(@as(u32, 16384), std.mem.readInt(u32, buf[13..17], .big));
}

test "writeRequestMsg encodes zero values" {
    var buf: [17]u8 = undefined;
    const req = .{
        .piece_index = @as(u32, 0),
        .piece_offset = @as(u32, 0),
        .length = @as(u32, 0),
    };
    writeRequestMsg(&buf, req);

    try std.testing.expectEqual(@as(u32, 13), std.mem.readInt(u32, buf[0..4], .big));
    try std.testing.expectEqual(@as(u8, 6), buf[4]);
    try std.testing.expectEqual(@as(u32, 0), std.mem.readInt(u32, buf[5..9], .big));
    try std.testing.expectEqual(@as(u32, 0), std.mem.readInt(u32, buf[9..13], .big));
    try std.testing.expectEqual(@as(u32, 0), std.mem.readInt(u32, buf[13..17], .big));
}

test "writeRequestMsg encodes max u32 values" {
    var buf: [17]u8 = undefined;
    const max = std.math.maxInt(u32);
    const req = .{
        .piece_index = @as(u32, max),
        .piece_offset = @as(u32, max),
        .length = @as(u32, max),
    };
    writeRequestMsg(&buf, req);

    try std.testing.expectEqual(@as(u32, 13), std.mem.readInt(u32, buf[0..4], .big));
    try std.testing.expectEqual(@as(u8, 6), buf[4]);
    try std.testing.expectEqual(max, std.mem.readInt(u32, buf[5..9], .big));
    try std.testing.expectEqual(max, std.mem.readInt(u32, buf[9..13], .big));
    try std.testing.expectEqual(max, std.mem.readInt(u32, buf[13..17], .big));
}

test "uTP request pipeline starts shallow and grows with measured speed" {
    var peer = Peer{ .transport = .utp };
    try std.testing.expectEqual(@as(u32, 32), requestPipelineDepth(&peer));

    peer.bytes_downloaded_from = 16 * 1024;
    try std.testing.expectEqual(@as(u32, 64), requestPipelineDepth(&peer));

    peer.current_dl_speed = 256 * 1024;
    try std.testing.expectEqual(@as(u32, 64), requestPipelineDepth(&peer));

    peer.current_dl_speed = 8 * 1024 * 1024;
    try std.testing.expectEqual(@as(u32, 64), requestPipelineDepth(&peer));
}

test "TCP request pipeline keeps full depth" {
    var peer = Peer{ .transport = .tcp };
    try std.testing.expectEqual(@as(u32, 64), requestPipelineDepth(&peer));
}

test "tryFillPipeline prefetches enough small pieces to fill request depth" {
    const FakeLayout = struct {
        piece_length: u32,
        piece_count: u32,
        total_size: u64,

        fn pieceSize(self: @This(), piece_index: u32) !u32 {
            if (piece_index >= self.piece_count) return error.InvalidPieceIndex;
            if (piece_index + 1 < self.piece_count) return self.piece_length;
            const consumed = @as(u64, piece_index) * self.piece_length;
            return @intCast(self.total_size - consumed);
        }
    };
    const FakeGeometry = struct {
        layout: *const FakeLayout,
        block_size: u32 = 16 * 1024,

        fn blockCount(self: @This(), piece_index: u32) !u32 {
            const piece_size = try self.layout.pieceSize(piece_index);
            return @intCast((piece_size + self.block_size - 1) / self.block_size);
        }

        fn requestForBlock(self: @This(), piece_index: u32, block_index: u32) !struct {
            piece_index: u32,
            piece_offset: u32,
            length: u32,
        } {
            const block_count = try self.blockCount(piece_index);
            if (block_index >= block_count) return error.InvalidBlockIndex;
            const piece_size = try self.layout.pieceSize(piece_index);
            const offset = block_index * self.block_size;
            const length = @min(self.block_size, piece_size - offset);
            return .{ .piece_index = piece_index, .piece_offset = offset, .length = length };
        }
    };
    const FakeSession = struct {
        layout: FakeLayout,

        fn geometry(self: *const @This()) FakeGeometry {
            return .{ .layout = &self.layout };
        }
    };
    const FakeTorrentContext = struct {
        wasted_bytes: u64 = 0,
        session: ?*FakeSession,
        piece_tracker: ?*PieceTracker,
        disk: @import("disk_failure.zig").Health = .{},
    };
    const FakeLoop = struct {
        smart_ban: ?*SmartBan = null,
        allocator: std.mem.Allocator,
        peers: []Peer,
        peer_times: [1]@import("types.zig").PeerTimes = .{.{}},
        downloading_pieces: dp_mod.DownloadingPieceMap = .{},
        download_pool: dp_mod.DownloadPool = .{},
        download_budget: @import("transfer_memory.zig").DownloadBudget = .{},
        torrent_context: FakeTorrentContext,
        web_seed_slots: [0]@import("web_seed_handler.zig").WebSeedSlot = .{},
        clock: @import("../runtime/clock.zig").Clock = .simAtSecs(1),
        sent_bytes: usize = 0,
        refill_needed: bool = false,
        draining: bool = false,

        fn verificationRoom(_: *const @This()) usize {
            return std.math.maxInt(usize);
        }

        fn allowance(_: *@This(), _: u32, comptime _: anytype) u64 {
            return std.math.maxInt(u64);
        }

        fn spend(_: *@This(), _: u32, comptime _: anytype, _: u64) void {}
        const giveBack = spend;

        fn getTorrentContext(self: *@This(), _: u32) ?*FakeTorrentContext {
            return &self.torrent_context;
        }

        fn peerSlots(self: *@This()) []Peer {
            return self.peers;
        }

        fn nextSendId(_: *@This()) u64 {
            return 1;
        }

        fn trackPendingSendCopy(self: *@This(), _: u16, _: u64, buf: []const u8) !usize {
            self.sent_bytes += buf.len;
            return 0;
        }

        fn submitPendingSend(_: *@This(), _: usize) void {}
    };

    var peer_storage = @as([1]Peer, @splat(.{}));
    var session = FakeSession{ .layout = .{
        .piece_length = 256 * 1024,
        .piece_count = 8,
        .total_size = 8 * 256 * 1024,
    } };
    var initial_complete = try Bitfield.init(std.testing.allocator, session.layout.piece_count);
    defer initial_complete.deinit(std.testing.allocator);
    var tracker = try PieceTracker.init(
        std.testing.allocator,
        session.layout.piece_count,
        session.layout.piece_length,
        session.layout.total_size,
        &initial_complete,
        0,
    );
    defer tracker.deinit(std.testing.allocator);

    var fake = FakeLoop{
        .allocator = std.testing.allocator,
        .peers = peer_storage[0..],
        .torrent_context = .{ .session = &session, .piece_tracker = &tracker },
    };
    defer {
        var it = fake.downloading_pieces.valueIterator();
        while (it.next()) |dp_ptr| {
            dp_mod.destroyDownloadingPieceFull(std.testing.allocator, dp_ptr.*);
        }
        fake.downloading_pieces.deinit(std.testing.allocator);
        fake.download_pool.deinit(std.testing.allocator);
    }

    const slot: u16 = 0;
    const peer = &fake.peers[slot];
    peer.peer_choking = false;
    peer.transport = .tcp;
    peer.torrent_id = 0;
    peer.availability = try Bitfield.init(std.testing.allocator, session.layout.piece_count);
    defer peer.availability.?.deinit(std.testing.allocator);
    var piece_index: u32 = 0;
    while (piece_index < session.layout.piece_count) : (piece_index += 1) {
        try peer.availability.?.set(piece_index);
    }

    const first_piece = if (peer.availability) |*bf| tracker.claimPiece(bf) else null;
    try std.testing.expectEqual(@as(?u32, 0), first_piece);
    try startPieceDownload(&fake, slot, first_piece.?);

    try std.testing.expectEqual(@as(u32, 64), peer.inflight_requests);
    try std.testing.expectEqual(@as(u32, 16), peer.pipeline_sent);
    try std.testing.expectEqual(@as(u32, 48), totalPrefetchPipelineSent(peer));
    try std.testing.expect(peer.next_piece != null);
    try std.testing.expect(peer.extra_prefetch_pieces[0].piece != null);
    try std.testing.expect(peer.extra_prefetch_pieces[1].piece != null);
    try std.testing.expectEqual(@as(usize, 64 * 17), fake.sent_bytes);
}

test "checkReannounce skips loopback self peer when bound to wildcard" {
    var el = try EventLoop.initBare(std.testing.allocator, 0);
    defer el.deinit();

    const empty_fds = [_]posix.fd_t{};
    const tid = try el.addTorrentContext(.{
        .shared_fds = empty_fds[0..],
        .info_hash = @as([20]u8, @splat(0xAA)),
        .peer_id = @as([20]u8, @splat(0xBB)),
    });

    el.port = 6881;

    const peers = try std.testing.allocator.alloc(net.Address, 1);
    peers[0] = try net.Address.parseIp4("127.0.0.1", 6881);
    try el.enqueueAnnounceResult(tid, @splat(0xAA), peers);

    checkReannounce(&el);

    try std.testing.expectEqual(@as(usize, 0), el.peer_count);
    try std.testing.expectEqual(@as(usize, 0), el.getTorrentContext(tid).?.peer_slots.items.len);
}

test "checkReannounce keeps loopback peer on a different port" {
    var el = try EventLoop.initBare(std.testing.allocator, 0);
    defer el.deinit();

    const empty_fds = [_]posix.fd_t{};
    const tid = try el.addTorrentContext(.{
        .shared_fds = empty_fds[0..],
        .info_hash = @as([20]u8, @splat(0xCC)),
        .peer_id = @as([20]u8, @splat(0xDD)),
    });

    el.port = 6881;

    const peers = try std.testing.allocator.alloc(net.Address, 1);
    peers[0] = try net.Address.parseIp4("127.0.0.1", 6882);
    try el.enqueueAnnounceResult(tid, @splat(0xCC), peers);

    checkReannounce(&el);
    el.processPeerCandidates();

    try std.testing.expectEqual(@as(usize, 1), el.peer_count);
    try std.testing.expectEqual(@as(usize, 1), el.getTorrentContext(tid).?.peer_slots.items.len);
}

test "promoteNextPieceOrMarkIdle promotes next piece to current" {
    var el = try EventLoop.initBare(std.testing.allocator, 0);
    defer el.deinit();

    const slot: u16 = 0;
    const peer = &el.peers[slot];
    peer.state = .active_recv_header;
    peer.mode = .outbound;
    peer.availability_known = true;
    peer.peer_choking = false;

    // Set up next_piece state to promote
    peer.next_piece = 7;
    peer.next_piece_buf = try std.testing.allocator.alloc(u8, 64);
    peer.next_blocks_expected = 4;
    peer.next_blocks_received = 4; // all received so completePieceDownload will fire
    peer.next_pipeline_sent = 4;

    // current_piece should be null before promotion
    peer.current_piece = null;
    peer.piece_buf = null;

    // promoteNextPieceOrMarkIdle will promote, then see blocks_received >= blocks_expected
    // and call completePieceDownload, which needs a torrent context. Without one it
    // returns early and calls markIdle. The key thing to verify is that promotion happened.
    promoteNextPieceOrMarkIdle(&el, slot);

    // After promotion + completePieceDownload (which returns early without torrent context),
    // current_piece should be null (cleared by completePieceDownload's early return path)
    // and next_piece fields should be cleared.
    try std.testing.expectEqual(@as(?u32, null), peer.next_piece);
    try std.testing.expectEqual(@as(?[]u8, null), peer.next_piece_buf);
    try std.testing.expectEqual(@as(u32, 0), peer.next_blocks_expected);
    try std.testing.expectEqual(@as(u32, 0), peer.next_blocks_received);
    try std.testing.expectEqual(@as(u32, 0), peer.next_pipeline_sent);
}

test "promoteNextPieceOrMarkIdle marks idle when no next piece" {
    var el = try EventLoop.initBare(std.testing.allocator, 0);
    defer el.deinit();

    const slot: u16 = 0;
    const peer = &el.peers[slot];
    peer.state = .active_recv_header;
    peer.mode = .outbound;
    peer.availability_known = true;
    peer.peer_choking = false;
    peer.current_piece = null;
    peer.next_piece = null;

    el.markActivePeer(slot);

    promoteNextPieceOrMarkIdle(&el, slot);

    // Should be in idle list since there is no next piece
    try std.testing.expect(peer.idle_peer_index != null);
}

test "detachAllPeersExcept clears next alias on completing slot" {
    var el = try EventLoop.initBare(std.testing.allocator, 0);
    defer el.deinit();

    const dp = try dp_mod.createDownloadingPiece(std.testing.allocator, 3, 0, 64, 4);
    const slot: u16 = 0;
    const peer = &el.peers[slot];
    defer {
        peer.downloading_piece = null;
        peer.piece_buf = null;
        peer.current_piece = null;
        peer.next_downloading_piece = null;
        peer.next_piece_buf = null;
        peer.next_piece = null;
        dp_mod.destroyDownloadingPieceFull(std.testing.allocator, dp);
    }

    peer.downloading_piece = dp;
    peer.piece_buf = dp.buf;
    peer.current_piece = dp.piece_index;
    peer.next_downloading_piece = dp;
    peer.next_piece_buf = dp.buf;
    peer.next_piece = dp.piece_index;
    peer.next_blocks_expected = dp.blocks_total;
    peer.next_blocks_received = dp.blocks_total;
    peer.next_pipeline_sent = dp.blocks_total;

    dp.noteHolder(slot);
    detachAllPeersExcept(&el, dp, slot);

    try std.testing.expect(peer.downloading_piece == dp);
    try std.testing.expectEqual(@as(?*DownloadingPiece, null), peer.next_downloading_piece);
    try std.testing.expectEqual(@as(?[]u8, null), peer.next_piece_buf);
    try std.testing.expectEqual(@as(?u32, null), peer.next_piece);
    try std.testing.expectEqual(@as(u32, 0), peer.next_blocks_expected);
    try std.testing.expectEqual(@as(u32, 0), peer.next_blocks_received);
    try std.testing.expectEqual(@as(u32, 0), peer.next_pipeline_sent);
}

test "recalculateUnchokes unchokes top peers by download speed" {
    var el = try EventLoop.initBare(std.testing.allocator, 0);
    defer el.deinit();

    // Force recalculation by setting last_unchoke_recalc far in the past
    el.last_unchoke_recalc = 0;

    // Set up 6 peers: all interested, various download speeds.
    // max_unchoked = 4, so top 4 by speed should be unchoked.
    const slots = [_]u16{ 0, 1, 2, 3, 4, 5 };
    const speeds = [_]u64{ 100, 500, 200, 700, 50, 300 };

    for (slots, speeds) |slot, speed| {
        const peer = &el.peers[slot];
        peer.state = .active_recv_header;
        peer.mode = .outbound; // download mode: sort by dl speed
        peer.peer_interested = true;
        peer.am_choking = true;
        peer.current_dl_speed = speed;
        el.peer_times[slot].last_activity = el.clock.now();
        el.markActivePeer(slot);
    }

    recalculateUnchokes(&el);

    // Top 4 by dl speed: slot 3 (700), slot 1 (500), slot 5 (300), slot 2 (200)
    // Choked: slot 0 (100), slot 4 (50)
    try std.testing.expectEqual(false, el.peers[3].am_choking); // 700
    try std.testing.expectEqual(false, el.peers[1].am_choking); // 500
    try std.testing.expectEqual(false, el.peers[5].am_choking); // 300
    try std.testing.expectEqual(false, el.peers[2].am_choking); // 200
    // Slot 0 and 4 should remain choked (or one might be optimistic-unchoked,
    // but they start am_choking=true and the optimistic path only unchokes
    // when last_optimistic_unchoke is old enough).
}

test "recalculateUnchokes uses upload speed in seed mode" {
    var el = try EventLoop.initBare(std.testing.allocator, 0);
    defer el.deinit();

    el.last_unchoke_recalc = 0;

    // All peers are in seed mode (inbound), so is_seeding = true
    // and sorting is by upload speed.
    const slots = [_]u16{ 0, 1, 2, 3, 4 };
    const ul_speeds = [_]u64{ 10, 50, 30, 80, 20 };

    for (slots, ul_speeds) |slot, speed| {
        const peer = &el.peers[slot];
        peer.state = .active_recv_header;
        peer.mode = .inbound; // all seed mode -> is_seeding = true
        peer.peer_interested = true;
        peer.am_choking = true;
        peer.current_ul_speed = speed;
        el.peer_times[slot].last_activity = el.clock.now();
        el.markActivePeer(slot);
    }

    recalculateUnchokes(&el);

    // Top 4 by upload speed: slot 3 (80), slot 1 (50), slot 2 (30), slot 4 (20)
    try std.testing.expectEqual(false, el.peers[3].am_choking); // 80
    try std.testing.expectEqual(false, el.peers[1].am_choking); // 50
    try std.testing.expectEqual(false, el.peers[2].am_choking); // 30
    try std.testing.expectEqual(false, el.peers[4].am_choking); // 20
    // slot 0 (10) is the lowest -- should remain choked (or optimistic)
}

test "recalculateUnchokes skips uninterested peers" {
    var el = try EventLoop.initBare(std.testing.allocator, 0);
    defer el.deinit();

    el.last_unchoke_recalc = 0;

    // Peer 0: interested, speed 100
    el.peers[0].state = .active_recv_header;
    el.peers[0].mode = .outbound;
    el.peers[0].peer_interested = true;
    el.peers[0].am_choking = true;
    el.peers[0].current_dl_speed = 100;
    el.markActivePeer(0);

    // Peer 1: NOT interested, speed 999
    el.peers[1].state = .active_recv_header;
    el.peers[1].mode = .outbound;
    el.peers[1].peer_interested = false;
    el.peers[1].am_choking = true;
    el.peers[1].current_dl_speed = 999;
    el.markActivePeer(1);

    recalculateUnchokes(&el);

    // Peer 0 should be unchoked (interested)
    try std.testing.expectEqual(false, el.peers[0].am_choking);
    // Peer 1 should remain choked (not interested, never considered)
    try std.testing.expectEqual(true, el.peers[1].am_choking);
}

test "recalculateUnchokes respects interval gating" {
    var el = try EventLoop.initBare(std.testing.allocator, 0);
    defer el.deinit();

    // Set last recalc to now so the interval check fails
    el.last_unchoke_recalc = el.clock.now();

    el.peers[0].state = .active_recv_header;
    el.peers[0].mode = .outbound;
    el.peers[0].peer_interested = true;
    el.peers[0].am_choking = true;
    el.peers[0].current_dl_speed = 100;
    el.markActivePeer(0);

    recalculateUnchokes(&el);

    // Should NOT unchoke because interval has not elapsed
    try std.testing.expectEqual(true, el.peers[0].am_choking);
}

test "checkPeerTimeouts removes inactive download peers" {
    var el = try EventLoop.initBare(std.testing.allocator, 0);
    defer el.deinit();

    // Peer 0: download mode, last activity is old (should be timed out)
    el.peers[0].state = .active_recv_header;
    el.peers[0].mode = .outbound;
    el.peer_times[0].last_activity = el.clock.now() - (peer_timeout_secs + 10);
    el.peer_count = 1;
    el.markActivePeer(0);

    checkPeerTimeouts(&el);

    // Peer should have been removed (state reset to .free)
    try std.testing.expectEqual(PeerState.free, el.peers[0].state);
    try std.testing.expectEqual(@as(u16, 0), el.peer_count);
}

test "checkPeerTimeouts removes download peers with stalled requests" {
    var el = try EventLoop.initBare(std.testing.allocator, 0);
    defer el.deinit();

    el.peers[0].state = .active_recv_header;
    el.peers[0].mode = .outbound;
    el.peer_times[0].last_activity = el.clock.now();
    el.peers[0].inflight_requests = 8;
    el.peer_times[0].request_started_at = el.clock.now() - (request_timeout_secs + 1);
    el.peer_count = 1;
    el.markActivePeer(0);

    checkPeerTimeouts(&el);

    try std.testing.expectEqual(PeerState.free, el.peers[0].state);
    try std.testing.expectEqual(@as(u16, 0), el.peer_count);
}

test "checkPeerTimeouts removes a peer that dialed us and owes us blocks" {
    var el = try EventLoop.initBare(std.testing.allocator, 0);
    defer el.deinit();

    el.peers[0].state = .active_recv_header;
    el.peers[0].mode = .inbound;
    el.peer_times[0].last_activity = el.clock.now();
    el.peers[0].inflight_requests = 1;
    el.peer_times[0].request_started_at = el.clock.now() - (request_timeout_secs + 1);
    el.peer_count = 1;
    el.markActivePeer(0);

    checkPeerTimeouts(&el);

    try std.testing.expectEqual(PeerState.free, el.peers[0].state);
}

test "checkPeerTimeouts removes a peer that dialed us and says nothing" {
    var el = try EventLoop.initBare(std.testing.allocator, 0);
    defer el.deinit();

    el.peers[0].state = .inbound_handshake_recv;
    el.peers[0].mode = .inbound;
    el.peer_times[0].last_activity = el.clock.now() - (peer_handshake_timeout_secs + 1);
    el.peer_count = 1;
    el.markActivePeer(0);

    checkPeerTimeouts(&el);

    try std.testing.expectEqual(PeerState.free, el.peers[0].state);
}

test "a piece that was wrong is not shared the next time" {
    var el = try EventLoop.initBare(std.testing.allocator, 0);
    defer el.deinit();
    const allocator = std.testing.allocator;
    var sb = SmartBan.init(allocator);
    defer sb.deinit();
    el.smart_ban = &sb;
    defer el.smart_ban = null;

    for ([_]u16{ 0, 1 }) |slot| {
        const peer = &el.peers[slot];
        peer.address = try @import("net_compat").Address.parseIp4("10.0.0.1", 1000 + slot);
        peer.availability = try Bitfield.init(allocator, 1);
        try peer.availability.?.set(0);
    }
    defer for ([_]u16{ 0, 1 }) |slot| {
        el.peers[slot].availability.?.deinit(allocator);
        el.peers[slot].availability = null;
    };

    for ([_]bool{ false, true }) |failed| {
        if (failed) {
            const senders = try allocator.alloc(?@import("net_compat").Address, 2);
            for (senders, 0..) |*sender, i| sender.* = el.peers[i].address;
            const bytes: [2 * request_block_size]u8 = @splat(0);
            try sb.snapshotAttribution(0, 0, &bytes, senders);
            try sb.onPieceFailed(0, 0, &bytes, request_block_size);
        }
        const dp = try getOrCreateDownloadingPiece(&el, 0, 0, 2 * request_block_size, 2);
        defer {
            _ = el.downloading_pieces.remove(.{ .torrent_id = 0, .piece_index = 0 });
            dp_mod.destroyDownloadingPieceFull(allocator, dp);
        }
        addPeerToPiece(&el, dp, &el.peers[0]);
        try std.testing.expectEqual(if (failed) null else dp, joinablePiece(&el, 1, &el.peers[1], true));

        // The first one leaves. The other one may take over.
        dp.peer_count = 0;
        try std.testing.expectEqual(dp, joinablePiece(&el, 1, &el.peers[1], true));
    }
}

test "checkPeerTimeouts keeps peers with recent request progress" {
    var el = try EventLoop.initBare(std.testing.allocator, 0);
    defer el.deinit();

    el.peers[0].state = .active_recv_header;
    el.peers[0].mode = .outbound;
    el.peer_times[0].last_activity = el.clock.now();
    el.peers[0].inflight_requests = 8;
    el.peer_times[0].request_started_at = el.clock.now() - 5;
    el.peer_count = 1;
    el.markActivePeer(0);

    checkPeerTimeouts(&el);

    try std.testing.expect(el.peers[0].state != .free);
    try std.testing.expectEqual(@as(u16, 1), el.peer_count);
}

test "checkPeerTimeouts does not remove seed mode peers" {
    var el = try EventLoop.initBare(std.testing.allocator, 0);
    defer el.deinit();

    // Peer 0: seed mode, last activity is old -- should NOT be timed out
    el.peers[0].state = .active_recv_header;
    el.peers[0].mode = .inbound;
    el.peer_times[0].last_activity = el.clock.now() - (peer_timeout_secs + 100);
    el.peer_count = 1;
    el.markActivePeer(0);

    checkPeerTimeouts(&el);

    // Peer should still be active
    try std.testing.expect(el.peers[0].state != .free);
    try std.testing.expectEqual(@as(u16, 1), el.peer_count);
}

test "checkPeerTimeouts does not remove recently active peers" {
    var el = try EventLoop.initBare(std.testing.allocator, 0);
    defer el.deinit();

    // Peer 0: download mode, recently active -- should NOT be timed out
    el.peers[0].state = .active_recv_header;
    el.peers[0].mode = .outbound;
    el.peer_times[0].last_activity = el.clock.now() - 5; // 5 seconds ago
    el.peer_count = 1;
    el.markActivePeer(0);

    checkPeerTimeouts(&el);

    try std.testing.expect(el.peers[0].state != .free);
    try std.testing.expectEqual(@as(u16, 1), el.peer_count);
}

test "checkPeerTimeouts skips free and disconnecting peers" {
    var el = try EventLoop.initBare(std.testing.allocator, 0);
    defer el.deinit();

    // Peer 0: free state with old timestamp -- should be skipped
    el.peers[0].state = .free;
    el.peers[0].mode = .outbound;
    el.peer_times[0].last_activity = el.clock.now() - (peer_timeout_secs + 100);

    // Peer 1: disconnecting state with old timestamp -- should be skipped
    el.peers[1].state = .disconnecting;
    el.peers[1].mode = .outbound;
    el.peer_times[1].last_activity = el.clock.now() - (peer_timeout_secs + 100);
    el.markActivePeer(1);

    // These should not crash or remove anything
    checkPeerTimeouts(&el);

    // Peer 1 stays in disconnecting (not re-removed), peer 0 stays free
    try std.testing.expectEqual(PeerState.free, el.peers[0].state);
    try std.testing.expectEqual(PeerState.disconnecting, el.peers[1].state);
}

test "sendKeepAlives queues send for quiet peer" {
    var el = try EventLoop.initBare(std.testing.allocator, 0);
    defer el.deinit();

    const slot: u16 = 0;
    const peer = &el.peers[slot];
    peer.state = .active_recv_header;
    peer.mode = .outbound;
    peer.send_pending = false;
    // Set last_activity well beyond the keepalive interval
    el.peer_times[slot].last_activity = el.clock.now() - (keepalive_interval_secs + 10);
    const fds = posix.socketpair(posix.AF.UNIX, posix.SOCK.STREAM, 0) catch return error.SkipZigTest;
    peer.fd = fds[0];
    defer posix.close(fds[1]);
    el.markActivePeer(slot);

    sendKeepAlives(&el);

    // After sendKeepAlives, the peer's send_pending should be true
    // because a keep-alive was queued via ring.send.
    // If the ring.send fails (possible in test), send_pending stays false,
    // but last_activity is only updated if the send succeeded.
    if (peer.send_pending) {
        // Verify last_activity was updated to approximately now
        const now = el.clock.now();
        try std.testing.expect(now - el.peer_times[slot].last_activity < 5);
    }
}

test "sendKeepAlives skips peer with recent activity" {
    var el = try EventLoop.initBare(std.testing.allocator, 0);
    defer el.deinit();

    const slot: u16 = 0;
    const peer = &el.peers[slot];
    peer.state = .active_recv_header;
    peer.mode = .outbound;
    peer.send_pending = false;
    el.peer_times[slot].last_activity = el.clock.now() - 10; // only 10 seconds ago, well within interval
    peer.fd = -1;
    el.markActivePeer(slot);

    const original_activity = el.peer_times[slot].last_activity;
    sendKeepAlives(&el);

    // Should not have touched this peer -- activity timestamp unchanged
    try std.testing.expectEqual(original_activity, el.peer_times[slot].last_activity);
    try std.testing.expectEqual(false, peer.send_pending);
}

test "sendKeepAlives skips peer with send already pending" {
    var el = try EventLoop.initBare(std.testing.allocator, 0);
    defer el.deinit();

    const slot: u16 = 0;
    const peer = &el.peers[slot];
    peer.state = .active_recv_header;
    peer.mode = .outbound;
    peer.send_pending = true; // already has a send in flight
    el.peer_times[slot].last_activity = el.clock.now() - (keepalive_interval_secs + 10);
    peer.fd = -1;
    el.markActivePeer(slot);

    const original_activity = el.peer_times[slot].last_activity;
    sendKeepAlives(&el);

    // Should not modify anything since send_pending is already true
    try std.testing.expectEqual(original_activity, el.peer_times[slot].last_activity);
}

test "TCP keepalive still waits 90 seconds" {
    var el = try EventLoop.initBare(std.testing.allocator, 0);
    defer el.deinit();
    el.clock = .simAtSecs(1000);

    const slot: u16 = 0;
    const peer = &el.peers[slot];
    peer.state = .active_recv_header;
    peer.mode = .outbound;
    peer.send_pending = false;
    const fds = posix.socketpair(posix.AF.UNIX, posix.SOCK.STREAM, 0) catch return error.SkipZigTest;
    peer.fd = fds[0];
    defer posix.close(fds[1]);
    el.markActivePeer(slot);
    el.peer_times[slot].last_activity = 1000;

    el.clock.setSecs(1015);
    sendKeepAlives(&el);
    try std.testing.expect(!peer.send_pending);
    try std.testing.expectEqual(@as(i64, 1000), el.peer_times[slot].last_activity);

    el.clock.setSecs(1090);
    sendKeepAlives(&el);
    try std.testing.expect(!peer.send_pending);
    try std.testing.expectEqual(@as(i64, 1000), el.peer_times[slot].last_activity);

    el.clock.setSecs(1091);
    sendKeepAlives(&el);
    try std.testing.expect(peer.send_pending);
    try std.testing.expectEqual(@as(i64, 1091), el.peer_times[slot].last_activity);
}

test "sendKeepAlives skips non-active peers" {
    var el = try EventLoop.initBare(std.testing.allocator, 0);
    defer el.deinit();

    // A peer in handshake state should be skipped
    const slot: u16 = 0;
    const peer = &el.peers[slot];
    peer.state = .handshake_send;
    peer.mode = .outbound;
    peer.send_pending = false;
    el.peer_times[slot].last_activity = el.clock.now() - (keepalive_interval_secs + 10);
    peer.fd = -1;
    el.markActivePeer(slot);

    const original_activity = el.peer_times[slot].last_activity;
    sendKeepAlives(&el);

    try std.testing.expectEqual(original_activity, el.peer_times[slot].last_activity);
    try std.testing.expectEqual(false, peer.send_pending);
}

test "peer timeouts run once per whole second" {
    var el = try EventLoop.initBare(std.testing.allocator, 0);
    defer el.deinit();
    el.clock = .simAtSecs(100);

    const slot: u16 = 0;
    el.peers[slot].state = .active_recv_header;
    el.peers[slot].mode = .outbound;
    el.peer_times[slot].last_activity = el.clock.now();
    el.peer_count = 1;
    el.markActivePeer(slot);

    checkPeerTimeouts(&el);
    try std.testing.expectEqual(@as(?i64, 100), el.peer_timeouts_at);

    // The clock stays in this second, so even a peer that now looks timed
    // out is not scanned again.
    el.peer_times[slot].last_activity = el.clock.now() - (peer_timeout_secs + 10);
    checkPeerTimeouts(&el);
    try std.testing.expectEqual(PeerState.active_recv_header, el.peers[slot].state);
    try std.testing.expectEqual(@as(u16, 1), el.peer_count);

    // One whole second later the pass runs and removes it.
    el.clock.advance(1);
    checkPeerTimeouts(&el);
    try std.testing.expectEqual(PeerState.free, el.peers[slot].state);
    try std.testing.expectEqual(@as(u16, 0), el.peer_count);
    try std.testing.expectEqual(@as(?i64, 101), el.peer_timeouts_at);

    // A backward jump to a different second runs again.
    el.peers[0].state = .active_recv_header;
    el.peers[0].mode = .outbound;
    el.peer_times[0].last_activity = el.clock.now() - (peer_timeout_secs + 20);
    el.peer_count = 1;
    el.markActivePeer(0);
    el.clock.setSecs(100);
    checkPeerTimeouts(&el);
    try std.testing.expectEqual(PeerState.free, el.peers[0].state);
    try std.testing.expectEqual(@as(?i64, 100), el.peer_timeouts_at);
}

test "peer timeouts work at a zero-second simulated clock" {
    var el = try EventLoop.initBare(std.testing.allocator, 0);
    defer el.deinit();
    el.clock = .simAtSecs(0);

    checkPeerTimeouts(&el);
    try std.testing.expectEqual(@as(?i64, 0), el.peer_timeouts_at);

    const slot: u16 = 0;
    el.peers[slot].state = .active_recv_header;
    el.peers[slot].mode = .outbound;
    el.peer_times[slot].last_activity = -200;
    el.peer_count = 1;
    el.markActivePeer(slot);

    // Still the zero second: the pass does not run again.
    checkPeerTimeouts(&el);
    try std.testing.expectEqual(PeerState.active_recv_header, el.peers[slot].state);

    el.clock.advance(1);
    checkPeerTimeouts(&el);
    try std.testing.expectEqual(PeerState.free, el.peers[slot].state);
    try std.testing.expectEqual(@as(?i64, 1), el.peer_timeouts_at);
}

test "sendKeepAlives runs once per second and retries a deferred peer" {
    var el = try EventLoop.initBare(std.testing.allocator, 0);
    defer el.deinit();
    el.clock = .simAtSecs(300);

    const slot: u16 = 0;
    const peer = &el.peers[slot];
    peer.state = .active_recv_header;
    peer.mode = .outbound;
    peer.fd = -1;
    peer.send_stalled = true;
    peer.send_pending = true;
    el.peer_times[slot].last_activity = el.clock.now() - (keepalive_interval_secs + 10);
    el.markActivePeer(slot);
    defer el.removePeer(slot);

    sendKeepAlives(&el);
    // A deferred peer leaves the gate open so this same second can retry.
    try std.testing.expectEqual(@as(?i64, null), el.peer_keepalives_at);
    try std.testing.expect(el.peer_times[slot].last_activity < el.clock.now() - keepalive_interval_secs);

    peer.send_pending = false;
    sendKeepAlives(&el);
    try std.testing.expectEqual(@as(?i64, 300), el.peer_keepalives_at);
    try std.testing.expect(peer.send_pending);
    try std.testing.expectEqual(@as(i64, 300), el.peer_times[slot].last_activity);

    // Same second: a quiet peer is not scanned again.
    peer.send_pending = false;
    el.peer_times[slot].last_activity = el.clock.now() - (keepalive_interval_secs + 10);
    sendKeepAlives(&el);
    try std.testing.expect(!peer.send_pending);
    try std.testing.expectEqual(@as(i64, 300 - (keepalive_interval_secs + 10)), el.peer_times[slot].last_activity);

    // Next second it runs again.
    el.clock.advance(1);
    sendKeepAlives(&el);
    try std.testing.expectEqual(@as(?i64, 301), el.peer_keepalives_at);
    try std.testing.expect(peer.send_pending);
    try std.testing.expectEqual(@as(i64, 301), el.peer_times[slot].last_activity);

    // A backward jump to a different second runs too.
    peer.send_pending = false;
    el.peer_times[slot].last_activity = el.clock.now() - (keepalive_interval_secs + 10);
    el.clock.setSecs(300);
    sendKeepAlives(&el);
    try std.testing.expectEqual(@as(?i64, 300), el.peer_keepalives_at);
    try std.testing.expectEqual(@as(i64, 300), el.peer_times[slot].last_activity);
}

test "peer speed counters run once per second and include a new peer" {
    var el = try EventLoop.initBare(std.testing.allocator, 0);
    defer el.deinit();
    el.clock = .simAtSecs(400);

    el.peers[0].state = .active_recv_header;
    el.peers[0].mode = .outbound;
    el.peers[0].bytes_downloaded_from = 1000;
    el.markActivePeer(0);

    updateSpeedCounters(&el);
    try std.testing.expectEqual(@as(?i64, 400), el.peer_speeds_at);
    try std.testing.expectEqual(@as(i64, 400), el.peers[0].last_speed_check);
    try std.testing.expectEqual(@as(u64, 1000), el.peers[0].last_dl_bytes);

    el.peers[0].bytes_downloaded_from = 3000;
    updateSpeedCounters(&el);
    try std.testing.expectEqual(@as(u64, 0), el.peers[0].current_dl_speed);
    try std.testing.expectEqual(@as(u64, 1000), el.peers[0].last_dl_bytes);

    el.clock.advance(2);
    updateSpeedCounters(&el);
    try std.testing.expectEqual(@as(?i64, 402), el.peer_speeds_at);
    try std.testing.expectEqual(@as(u64, 1000), el.peers[0].current_dl_speed);
    try std.testing.expectEqual(@as(i64, 402), el.peers[0].last_speed_check);
    try std.testing.expectEqual(@as(u64, 3000), el.peers[0].last_dl_bytes);

    // Same second: skipped.
    el.peers[0].bytes_downloaded_from = 9000;
    updateSpeedCounters(&el);
    try std.testing.expectEqual(@as(u64, 1000), el.peers[0].current_dl_speed);
    try std.testing.expectEqual(@as(u64, 3000), el.peers[0].last_dl_bytes);

    // A peer that becomes active after the speed pass ran this second
    // still gets its baseline on the next call.
    el.peers[1].state = .active_recv_header;
    el.peers[1].mode = .outbound;
    el.peers[1].bytes_downloaded_from = 500;
    el.markActivePeer(1);
    try std.testing.expectEqual(@as(?i64, null), el.peer_speeds_at);
    updateSpeedCounters(&el);
    try std.testing.expectEqual(@as(i64, 402), el.peers[1].last_speed_check);
    try std.testing.expectEqual(@as(u64, 500), el.peers[1].last_dl_bytes);
    // Peer 0 was not re-run in that same second.
    try std.testing.expectEqual(@as(u64, 3000), el.peers[0].last_dl_bytes);

    // A backward jump to a different second runs again.
    el.clock.setSecs(401);
    updateSpeedCounters(&el);
    try std.testing.expectEqual(@as(?i64, 401), el.peer_speeds_at);
}

// ── Smart Ban Phase 0 tests ──────────────────────────────

test "penalizePeerTrust decrements trust_points by 2 and increments hashfails" {
    var peer = Peer{};
    try std.testing.expectEqual(@as(i8, 0), peer.trust_points);
    try std.testing.expectEqual(@as(u8, 0), peer.hashfails);

    const should_ban = penalizePeerTrust(&peer);
    try std.testing.expectEqual(false, should_ban);
    try std.testing.expectEqual(@as(i8, -2), peer.trust_points);
    try std.testing.expectEqual(@as(u8, 1), peer.hashfails);
}

test "four consecutive hash failures result in ban" {
    var peer = Peer{};

    // 4 failures: trust_points goes 0 -> -2 -> -4 -> -6 -> -8
    var ban = penalizePeerTrust(&peer);
    try std.testing.expectEqual(false, ban);
    try std.testing.expectEqual(@as(i8, -2), peer.trust_points);

    ban = penalizePeerTrust(&peer);
    try std.testing.expectEqual(false, ban);
    try std.testing.expectEqual(@as(i8, -4), peer.trust_points);

    ban = penalizePeerTrust(&peer);
    try std.testing.expectEqual(false, ban);
    try std.testing.expectEqual(@as(i8, -6), peer.trust_points);

    ban = penalizePeerTrust(&peer);
    try std.testing.expectEqual(true, ban); // -8 <= -7, should ban
    try std.testing.expectEqual(@as(i8, -8), peer.trust_points);
    try std.testing.expectEqual(@as(u8, 4), peer.hashfails);
}

test "successful pieces increment trust_points with slow recovery" {
    var peer = Peer{};
    peer.trust_points = -4; // simulating 2 prior hash failures

    // Each success recovers 1 point
    rewardPeerTrust(&peer);
    try std.testing.expectEqual(@as(i8, -3), peer.trust_points);

    rewardPeerTrust(&peer);
    try std.testing.expectEqual(@as(i8, -2), peer.trust_points);

    rewardPeerTrust(&peer);
    try std.testing.expectEqual(@as(i8, -1), peer.trust_points);

    rewardPeerTrust(&peer);
    try std.testing.expectEqual(@as(i8, 0), peer.trust_points);

    // Once at 0, trust_points should not increase further
    rewardPeerTrust(&peer);
    try std.testing.expectEqual(@as(i8, 0), peer.trust_points);
}

test "web seed sentinel slots are correctly identified" {
    // Web seed sentinels: 0xFFFF - seed_index
    try std.testing.expectEqual(true, isWebSeedSentinelSlot(0xFFFF));
    try std.testing.expectEqual(true, isWebSeedSentinelSlot(0xFFFF - 15));
    try std.testing.expectEqual(true, isWebSeedSentinelSlot(max_peers)); // boundary

    // Regular peer slots
    try std.testing.expectEqual(false, isWebSeedSentinelSlot(0));
    try std.testing.expectEqual(false, isWebSeedSentinelSlot(1));
    try std.testing.expectEqual(false, isWebSeedSentinelSlot(max_peers - 1));
}

test "trust_points saturate and do not wrap around" {
    var peer = Peer{};
    peer.trust_points = -126; // near minimum for i8 (-128)

    const ban = penalizePeerTrust(&peer);
    try std.testing.expectEqual(true, ban);
    // Should saturate at -128, not wrap to positive
    try std.testing.expectEqual(@as(i8, -128), peer.trust_points);
}

test "hashfails saturate at 255" {
    var peer = Peer{};
    peer.hashfails = 254;

    _ = penalizePeerTrust(&peer);
    try std.testing.expectEqual(@as(u8, 255), peer.hashfails);

    // Should stay at 255 (saturating)
    _ = penalizePeerTrust(&peer);
    try std.testing.expectEqual(@as(u8, 255), peer.hashfails);
}

test "hash failure penalization with ban uses ban_list" {
    var el = try EventLoop.initBare(std.testing.allocator, 0);
    defer el.deinit();

    // Set up a ban list
    var bl = BanList.init(std.testing.allocator);
    defer bl.deinit();
    el.ban_list = &bl;

    const slot: u16 = 0;
    const peer = &el.peers[slot];
    peer.state = .active_recv_header;
    peer.mode = .outbound;
    peer.torrent_id = 0;
    peer.address = net.Address.initIp4(.{ 192, 168, 1, 100 }, 6881);
    peer.fd = -1;
    el.markActivePeer(slot);

    // Penalize until ban threshold
    peer.trust_points = -6; // one more failure should trigger ban at -8
    const should_ban = penalizePeerTrust(peer);
    try std.testing.expectEqual(true, should_ban);

    // Simulate what processHashResults does on ban
    if (should_ban) {
        if (el.ban_list) |ban_list| {
            _ = try ban_list.banIp(peer.address, "smart ban: too many hash failures", .manual);
        }
    }

    // Verify the IP was banned
    try std.testing.expectEqual(true, bl.isBanned(net.Address.initIp4(.{ 192, 168, 1, 100 }, 6881)));
}

// ── BEP 52 v2 piece completion ──────────────────────────

/// Helper for the v2 completion tests: spin up a minimal EL + v2 session +
/// piece tracker + torrent context with shared_fds = [-1] (no real files),
/// so a piece that is accepted cannot be stored and stops the torrent.
const V2Fixture = struct {
    el: *EventLoop,
    sess: *@import("../torrent/session.zig").Session,
    pt: *PieceTracker,
    fds: []posix.fd_t,
    bf: *Bitfield,

    fn init(allocator: std.mem.Allocator, torrent: []const u8) !V2Fixture {
        const Session = @import("../torrent/session.zig").Session;
        const sess = try allocator.create(Session);
        errdefer allocator.destroy(sess);
        sess.* = try Session.loadForDownload(allocator, torrent, "/srv/torrents");
        errdefer sess.deinit(allocator);
        std.debug.assert(sess.layout.version != .v1);

        const bf = try allocator.create(Bitfield);
        errdefer allocator.destroy(bf);
        bf.* = try Bitfield.init(allocator, sess.pieceCount());
        errdefer bf.deinit(allocator);

        const pt = try allocator.create(PieceTracker);
        errdefer allocator.destroy(pt);
        pt.* = try PieceTracker.init(
            allocator,
            sess.pieceCount(),
            @intCast(sess.layout.piece_length),
            sess.totalSize(),
            bf,
            0,
        );
        errdefer pt.deinit(allocator);

        const fds = try allocator.alloc(posix.fd_t, sess.manifest.files.len);
        errdefer allocator.free(fds);
        for (fds) |*f| f.* = -1; // every file marked unwriteable

        const el = try allocator.create(EventLoop);
        errdefer allocator.destroy(el);
        el.* = try EventLoop.initBare(allocator, 0);
        errdefer el.deinit();

        _ = try el.addTorrent(sess, pt, fds, @as([20]u8, @splat(0)));

        return .{ .el = el, .sess = sess, .pt = pt, .fds = fds, .bf = bf };
    }

    fn deinit(self: *V2Fixture, allocator: std.mem.Allocator) void {
        self.el.removeTorrent(0);
        self.el.deinit();
        allocator.destroy(self.el);
        self.pt.deinit(allocator);
        allocator.destroy(self.pt);
        self.bf.deinit(allocator);
        allocator.destroy(self.bf);
        allocator.free(self.fds);
        self.sess.deinit(allocator);
        allocator.destroy(self.sess);
    }
};

test "a v2 piece is accepted only with its hash" {
    const allocator = std.testing.allocator;
    const merkle = @import("../torrent/merkle.zig");
    const start = "d4:infod9:file treed1:ad0:d6:length";
    const end = "eee12:meta versioni2e4:name1:a12:piece lengthi16384ee";
    const good = merkle.pieceHash("hello", 1);
    const other = merkle.pieceHash("other", 1);
    const root = merkle.hashPair(other, good);

    const one_piece = start ++ "i5e11:pieces root32:" ++ good ++ end ++ "e";
    const other_piece = start ++ "i5e11:pieces root32:" ++ other ++ end ++ "e";
    const two_pieces = start ++ "i16389e11:pieces root32:" ++ root ++ end;
    const layer = "12:piece layersd32:" ++ root ++ "64:" ++ other ++ good ++ "ee";

    for ([_]struct { torrent: []const u8, piece: u32 = 0, from_peer: ?[32]u8 = null, accepted: bool }{
        .{ .torrent = one_piece, .accepted = true },
        .{ .torrent = other_piece, .accepted = false },
        .{ .torrent = two_pieces ++ layer, .piece = 1, .accepted = true },
        // As after a magnet link: a peer has to give the hash.
        .{ .torrent = two_pieces ++ "e", .piece = 1, .accepted = false },
        .{ .torrent = two_pieces ++ "e", .piece = 1, .from_peer = other, .accepted = false },
        .{ .torrent = two_pieces ++ "e", .piece = 1, .from_peer = good, .accepted = true },
    }) |case| {
        var fx = try V2Fixture.init(allocator, case.torrent);
        defer fx.deinit(allocator);
        const tc = fx.el.getTorrentContext(0).?;
        if (case.from_peer) |hash| {
            const missing = tc.missing_hashes.?;
            missing.hashes[case.piece] = hash;
            try missing.known.set(case.piece);
        }

        const peer = &fx.el.peers[0];
        peer.state = .active_recv_header;
        peer.mode = .outbound;
        peer.torrent_id = 0;
        peer.current_piece = case.piece;
        peer.piece_buf = try allocator.dupe(u8, "hello");
        fx.el.markActivePeer(0);
        try fx.pt.in_progress.set(case.piece);
        completePieceDownload(fx.el, 0);

        // It goes to the disk, where the fixture has no file for it.
        const err: ?anyerror = if (tc.disk.failure) |failure| failure.err else null;
        try std.testing.expectEqual(@as(?anyerror, if (case.accepted) error.FileNotOpen else null), err);
        try std.testing.expectEqual(null, peer.current_piece);
        try std.testing.expectEqual(null, peer.piece_buf);
        try std.testing.expect(!fx.pt.in_progress.has(case.piece));
    }
}

/// Two files, so that the first piece has padding after its 5 bytes.
fn hybridTorrent(allocator: std.mem.Allocator, v1_piece: *const [16384]u8, v2_file: *const [5]u8) ![]u8 {
    const merkle = @import("../torrent/merkle.zig");
    const root = merkle.pieceHash(v2_file, 1);
    var v1_hash: [20]u8 = undefined;
    std.crypto.hash.Sha1.hash(v1_piece, &v1_hash, .{});
    return std.fmt.allocPrint(allocator, "d4:infod9:file treed1:ad0:d6:lengthi5e11:pieces root32:{0s}ee1:bd0:d6:lengthi5e11:pieces root32:{0s}eee" ++
        "5:filesld6:lengthi5e4:pathl1:aeed4:attr1:p6:lengthi16379e4:pathl4:.pad5:16379eed6:lengthi5e4:pathl1:beee" ++
        "12:meta versioni2e4:name1:t12:piece lengthi16384e6:pieces40:{1s}{1s}ee", .{ &root, &v1_hash });
}

test "a hybrid piece needs both hashes, and nobody is blamed if they contradict each other" {
    const allocator = std.testing.allocator;
    const zeros: [16379]u8 = @splat(0);
    const hello = "hello".* ++ zeros;
    const other = "other".* ++ zeros;
    const spoiled = "hello".* ++ @as([16379]u8, @splat(1));

    const Outcome = enum { accepted, wrong, contradiction };
    for ([_]struct { v1: *const [16384]u8, v2: *const [5]u8, sent: *const [16384]u8, outcome: Outcome }{
        .{ .v1 = &hello, .v2 = "hello", .sent = &hello, .outcome = .accepted },
        .{ .v1 = &hello, .v2 = "hello", .sent = &other, .outcome = .wrong },
        .{ .v1 = &hello, .v2 = "other", .sent = &hello, .outcome = .contradiction },
        .{ .v1 = &other, .v2 = "hello", .sent = &hello, .outcome = .contradiction },
        // The v2 hash is right all the same, but a peer must not stop a torrent.
        .{ .v1 = &hello, .v2 = "hello", .sent = &spoiled, .outcome = .wrong },
    }) |case| for ([_]bool{ true, false }) |with_hasher| {
        const torrent = try hybridTorrent(allocator, case.v1, case.v2);
        defer allocator.free(torrent);
        var fx = try V2Fixture.init(allocator, torrent);
        defer fx.deinit(allocator);
        var sb = SmartBan.init(allocator);
        defer sb.deinit();
        fx.el.smart_ban = &sb;
        defer fx.el.smart_ban = null;

        const peer = &fx.el.peers[0];
        peer.state = .active_recv_header;
        peer.mode = .outbound;
        peer.torrent_id = 0;
        peer.current_piece = 0;
        if (with_hasher) {
            fx.el.hasher = try Hasher.realInit(allocator, 0);
            peer.address = net.Address.initIp4(.{ 10, 0, 0, 1 }, 7000);
            const dp = try getOrCreateDownloadingPiece(fx.el, 0, 0, case.sent.len, 1);
            peer.downloading_piece = dp;
            peer.piece_buf = dp.buf;
            addPeerToPiece(fx.el, dp, peer);
            try std.testing.expect(dp.markBlockReceived(0, 0, peer.address, 0, case.sent));
        } else {
            peer.piece_buf = try allocator.dupe(u8, case.sent);
        }
        fx.el.markActivePeer(0);
        try fx.pt.in_progress.set(0);
        completePieceDownload(fx.el, 0);
        try std.testing.expectEqual(@intFromBool(with_hasher), sb.pendingAttributionCount());
        processHashResults(fx.el);
        try std.testing.expectEqual(0, sb.pendingAttributionCount());

        const err: ?anyerror = if (fx.el.getTorrentContext(0).?.disk.failure) |failure| failure.err else null;
        try std.testing.expectEqual(@as(?anyerror, switch (case.outcome) {
            .accepted => error.FileNotOpen, // the fixture has none
            .wrong => null,
            .contradiction => error.ContradictoryHashes,
        }), err);
        if (with_hasher) try std.testing.expectEqual(@intFromBool(case.outcome == .wrong), peer.hashfails);
        try std.testing.expect(!fx.pt.in_progress.has(0));
        try std.testing.expect(!fx.pt.isPieceComplete(0));
    };
}

test "a piece that cannot be stored is free again, also without hasher threads" {
    const allocator = std.testing.allocator;
    const zeros: [16379]u8 = @splat(0);
    const hello = "hello".* ++ zeros;
    const torrent = try hybridTorrent(allocator, &hello, "hello");
    defer allocator.free(torrent);
    var fx = try V2Fixture.init(allocator, torrent);
    defer fx.deinit(allocator);

    const peer = &fx.el.peers[0];
    peer.state = .active_recv_header;
    peer.address = net.Address.initIp4(.{ 10, 0, 0, 1 }, 7000);
    fx.el.markActivePeer(0);
    try std.testing.expect(fx.pt.claimSpecificPiece(0));
    const dp = try getOrCreateDownloadingPiece(fx.el, 0, 0, hello.len, 1);
    peer.current_piece = 0;
    peer.downloading_piece = dp;
    peer.piece_buf = dp.buf;
    addPeerToPiece(fx.el, dp, peer);
    try std.testing.expect(dp.markBlockReceived(0, 0, peer.address, 0, &hello));

    completePieceDownload(fx.el, 0);
    try std.testing.expectEqual(error.FileNotOpen, fx.el.getTorrentContext(0).?.disk.failure.?.err);
    try std.testing.expectEqual(0, fx.el.downloading_pieces.count());
    try std.testing.expectEqual(0, fx.el.download_budget.assembling);
    try std.testing.expectEqual(null, peer.downloading_piece);
    try std.testing.expect(fx.pt.claimSpecificPiece(0));
}

test "a piece with more blocks than a block index can tell is refused" {
    var el = try EventLoop.initBare(std.testing.allocator, 0);
    defer el.deinit();
    try std.testing.expectError(error.InvalidPieceLength, getOrCreateDownloadingPiece(&el, 0, 0, 16, 1 << 16));
    try std.testing.expectEqual(0, el.downloading_pieces.count());
}

test "piece holders overflow safely and ignore a reused slot" {
    var el = try EventLoop.initBare(std.testing.allocator, 0);
    defer el.deinit();
    const dp = try dp_mod.createDownloadingPiece(std.testing.allocator, 3, 0, 64, 4);
    defer dp_mod.destroyDownloadingPieceFull(std.testing.allocator, dp);
    const other = try dp_mod.createDownloadingPiece(std.testing.allocator, 4, 0, 64, 4);
    defer dp_mod.destroyDownloadingPieceFull(std.testing.allocator, other);
    el.peers[0].downloading_piece = other;
    defer el.peers[0].downloading_piece = null;
    dp.noteHolder(0);
    dp.noteHolder(0);
    try std.testing.expectEqual(1, dp.holder_count);
    detachAllPeersExcept(&el, dp, 1);
    try std.testing.expect(el.peers[0].downloading_piece == other);
    for (1..7) |i| dp.noteHolder(@intCast(i));
    el.peers[6].downloading_piece = dp;
    defer el.peers[6].downloading_piece = null;
    detachAllPeersExcept(&el, dp, 1);
    try std.testing.expect(el.peers[6].downloading_piece == null);
}

test "reusing a peer slot clears both timer deadlines" {
    var el = try EventLoop.initBare(std.testing.allocator, 0);
    defer el.deinit();
    el.peer_times[0] = .{ .last_activity = 42, .request_started_at = 15 };
    const slot = el.allocSlot().?;
    try std.testing.expectEqual(0, slot);
    try std.testing.expectEqual(0, el.peer_times[slot].last_activity);
    try std.testing.expectEqual(0, el.peer_times[slot].request_started_at);
}
