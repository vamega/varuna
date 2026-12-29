//! BEP 3 `have`: tells the peers of a torrent about the pieces that it got
//! after they were told the bitfield. All this runs on the event loop.

const std = @import("std");
const types = @import("types.zig");
const protocol = @import("protocol.zig");
const pw = @import("../net/peer_wire.zig");
const Bitfield = @import("../bitfield.zig").Bitfield;

const log = @import("logging").scoped(.have);

/// Pieces that one peer is told about in one pass.
const max_per_pass = 1024;
const message_size = @sizeOf(@typeInfo(@TypeOf(pw.serializeHave)).@"fn".return_type.?);

/// The torrent has a new piece. The next `tellPeers` spreads it.
pub fn note(el: anytype, tc: *types.TorrentContext, piece_index: u32) void {
    if (tc.peer_slots.items.len == 0) return;
    // Without memory the peers learn it when they connect again.
    tc.new_pieces.append(el.allocator, piece_index) catch return;
    el.has_new_pieces = true;
}

/// A recheck found `now`, where the torrent had `before`.
pub fn noteRecheck(el: anytype, torrent_id: types.TorrentId, before: *const Bitfield, now: *const Bitfield) void {
    // Recheck may have repaired or removed pieces on disk.
    el.invalidateSeedCacheForTorrent(torrent_id);
    const tc = el.getTorrentContext(torrent_id) orelse return;
    for (0..now.piece_count) |i| {
        const piece: u32 = @intCast(i);
        if (before.has(piece) and !now.has(piece)) return reconnectPeers(el, tc, torrent_id);
    }
    for (0..now.piece_count) |i| {
        const piece: u32 = @intCast(i);
        if (now.has(piece) and !before.has(piece)) note(el, tc, piece);
    }
}

/// Nothing in the protocol takes a piece back, so begin anew with everyone.
fn reconnectPeers(el: anytype, tc: *types.TorrentContext, torrent_id: types.TorrentId) void {
    log.info("lost pieces, reconnecting peers", .{ .torrent_id = torrent_id, .peers = tc.peer_slots.items.len });
    var i = tc.peer_slots.items.len;
    while (i > 0) {
        i -= 1;
        const slot = tc.peer_slots.items[i];
        const address = el.peers[slot].address;
        // The others come back by themselves. We do not know their ports.
        const ours = el.peers[slot].mode == .outbound;
        el.removePeer(slot);
        if (ours) _ = el.enqueuePeerCandidate(address, torrent_id, .manual) catch {};
    }
}

pub fn tellPeers(el: anytype) void {
    if (!el.has_new_pieces) return;
    el.has_new_pieces = false;
    // Backwards: a peer that cannot be told is removed.
    var i = el.torrents_with_peers.items.len;
    while (i > 0) {
        i -= 1;
        const tc = el.getTorrentContext(el.torrents_with_peers.items[i]) orelse continue;
        if (tc.new_pieces.items.len == 0) continue;
        var all_told = true;
        var p = tc.peer_slots.items.len;
        while (p > 0) {
            p -= 1;
            if (!tellPeer(el, tc, tc.peer_slots.items[p])) all_told = false;
        }
        if (all_told) {
            tc.new_pieces.clearRetainingCapacity();
            for (tc.peer_slots.items) |slot| el.peers[slot].new_pieces_told = 0;
        } else el.has_new_pieces = true;
    }
}

/// Whether the peer has got everything now.
fn tellPeer(el: anytype, tc: *types.TorrentContext, slot: u16) bool {
    const peer = &el.peers[slot];
    switch (peer.state) {
        .active_recv_header, .active_recv_body => {},
        .free, .disconnecting => return true,
        // The bitfield comes first.
        else => return false,
    }
    const pieces = tc.new_pieces.items[peer.new_pieces_told..];
    const batch = pieces[0..@min(pieces.len, max_per_pass)];
    peer.new_pieces_told += @intCast(batch.len);
    // Super-seeding shows each peer only what it should fetch.
    const chosen = if (tc.super_seed) |ss| ss.hasPeer(slot) else false;
    if (!chosen) sendHaves(el, slot, batch) catch {
        el.removePeer(slot);
        return true;
    };
    return batch.len == pieces.len;
}

fn sendHaves(el: anytype, slot: u16, pieces: []const u32) !void {
    // It needs nothing. One that super-seeds hides that it is complete, and waits for
    // our HAVE of a piece that it has itself before it shows another one.
    if (el.peers[slot].availability) |theirs| if (theirs.count == theirs.piece_count) return;
    var buf: [max_per_pass * message_size]u8 = undefined;
    var len: usize = 0;
    for (pieces) |piece| {
        buf[len..][0..message_size].* = pw.serializeHave(piece);
        len += message_size;
    }
    if (len > 0) try protocol.submitFramesCopy(el, slot, buf[0..len]);
}

/// BEP 16: whether this peer, which knows nothing about our pieces yet, is to see
/// them one by one instead of the bitfield.
pub fn startSuperSeeding(el: anytype, slot: u16) bool {
    const tc = el.getTorrentContext(el.peers[slot].torrent_id) orelse return false;
    const ss = tc.super_seed orelse return false;
    const pieces = tc.complete_pieces orelse return false;
    if (pieces.count < pieces.piece_count) return false;
    ss.addPeer(slot) catch return false;
    return true;
}

/// Shows the peer its next pieces, if we super-seed to it and it has too few open.
/// Returns whether anything was sent.
pub fn showNextPieces(el: anytype, slot: u16) !bool {
    const peer = &el.peers[slot];
    const tc = el.getTorrentContext(peer.torrent_id) orelse return false;
    const ss = tc.super_seed orelse return false;
    var pieces: [8]u32 = undefined;
    var n: usize = 0;
    while (n < pieces.len) : (n += 1) pieces[n] = ss.nextPieceFor(slot, peer.availability) orelse break;
    try sendHaves(el, slot, pieces[0..n]);
    return n > 0;
}

/// Super-seeding of the torrent ends: the peer learns what it was not shown.
pub fn tellTheRest(el: anytype, slot: u16, pieces: *const Bitfield, shown: *const Bitfield) !void {
    var batch: [max_per_pass]u32 = undefined;
    var n: usize = 0;
    for (0..pieces.piece_count) |i| {
        const piece: u32 = @intCast(i);
        if (!pieces.has(piece) or shown.has(piece)) continue;
        batch[n] = piece;
        n += 1;
        if (n < batch.len) continue;
        try sendHaves(el, slot, &batch);
        n = 0;
    }
    try sendHaves(el, slot, batch[0..n]);
}

test "HAVE batches over TCP need no heap allocation up to 28 pieces" {
    const testing = std.testing;
    const SimIO = @import("sim_io.zig").SimIO;
    const EL = @import("event_loop.zig").EventLoopOf(SimIO);

    var fail = testing.FailingAllocator.init(testing.allocator, .{});
    const a = fail.allocator();
    var el = try EL.initBareWithIOCapacity(a, try SimIO.init(a, .{}), 0, 1);
    defer {
        fail.fail_index = std.math.maxInt(usize);
        fail.resize_fail_index = std.math.maxInt(usize);
        el.deinit();
    }

    const slot: u16 = 0;
    const peer = &el.peers[slot];
    peer.state = .active_recv_header;
    peer.transport = .tcp;
    peer.fd = -1;
    peer.send_stalled = true;
    el.markActivePeer(slot);
    defer el.removePeer(slot);
    try el.pending_sends.ensureTotalCapacity(a, 4);

    fail.fail_index = fail.alloc_index;
    fail.resize_fail_index = fail.resize_index;
    const allocations_before = fail.alloc_index;

    const one = [_]u32{42};
    try sendHaves(&el, slot, &one);
    try testing.expect(!fail.has_induced_failure);
    try testing.expectEqual(allocations_before, fail.alloc_index);

    var pieces28: [28]u32 = undefined;
    for (&pieces28, 0..) |*piece, i| piece.* = @intCast(i);
    try sendHaves(&el, slot, &pieces28);
    try testing.expect(!fail.has_induced_failure);
    try testing.expectEqual(allocations_before, fail.alloc_index);

    try testing.expectEqual(@as(usize, 2), el.pending_sends.items.len);
    const first = el.pending_sends.items[0].storage.owned;
    try testing.expect(first.small_slot != null);
    try testing.expectEqualSlices(u8, &pw.serializeHave(42), first.buf);

    var expected28: [28 * message_size]u8 = undefined;
    for (0..28) |i| expected28[i * message_size ..][0..message_size].* = pw.serializeHave(@intCast(i));
    const second = el.pending_sends.items[1].storage.owned;
    try testing.expect(second.small_slot != null);
    try testing.expectEqualSlices(u8, &expected28, second.buf);

    // More than 252 bytes no longer fits the small-send pool; the tracked
    // copy falls back to a heap buffer and still sends the same wire bytes.
    fail.fail_index = std.math.maxInt(usize);
    fail.resize_fail_index = std.math.maxInt(usize);
    var pieces29: [29]u32 = undefined;
    for (&pieces29, 0..) |*piece, i| piece.* = @intCast(i);
    try sendHaves(&el, slot, &pieces29);
    var expected29: [29 * message_size]u8 = undefined;
    for (0..29) |i| expected29[i * message_size ..][0..message_size].* = pw.serializeHave(@intCast(i));
    const third = el.pending_sends.items[2].storage.owned;
    try testing.expectEqual(@as(?u16, null), third.small_slot);
    try testing.expectEqualSlices(u8, &expected29, third.buf);
}

test "HAVE batches over uTP need no heap allocation and queue exact frames" {
    const testing = std.testing;
    const SimIO = @import("sim_io.zig").SimIO;
    const EL = @import("event_loop.zig").EventLoopOf(SimIO);
    const utp_mgr = @import("../net/utp_manager.zig");
    const utp_mod = @import("../net/utp.zig");
    const net = @import("net_compat");

    var fail = testing.FailingAllocator.init(testing.allocator, .{});
    const a = fail.allocator();
    var el = try EL.initBareWithIOCapacity(a, try SimIO.init(a, .{}), 0, 1);
    defer {
        el.udp_fd = -1;
        for (&el.utp_send_slots) |*send_slot| send_slot.active = false;
        fail.fail_index = std.math.maxInt(usize);
        fail.resize_fail_index = std.math.maxInt(usize);
        el.deinit();
    }
    el.udp_fd = 1;
    for (&el.utp_send_slots) |*send_slot| send_slot.active = true;

    const manager = try a.create(utp_mgr.UtpManager);
    manager.* = .initWithSettingsNoPrealloc(a, .{
        .packet_pool_initial_bytes = 8192,
        .packet_pool_max_bytes = 8192,
    });
    el.utp_manager = manager;

    const remote = net.Address.initIp4(.{ 10, 0, 0, 1 }, 1000);
    const utp_slot = (try manager.connect(&el.random, remote, 0)).slot;
    const sock = manager.getSocket(utp_slot).?;
    sock.state = .connected;

    const slot: u16 = 0;
    const peer = &el.peers[slot];
    peer.* = .{
        .fd = -1,
        .state = .active_recv_header,
        .mode = .outbound,
        .transport = .utp,
        .utp_slot = utp_slot,
    };
    el.peer_count = 1;
    el.attachUtpPeerOwner(utp_slot, slot);
    el.markActivePeer(slot);

    var pieces28: [28]u32 = undefined;
    for (&pieces28, 0..) |*piece, i| piece.* = @intCast(i);

    // Prewarm the socket's send queue, retransmit buffer, packet pool and
    // event-loop send deque, then keep their capacity for the measured calls.
    for (sock.out_buf.items) |*pkt| pkt.deinit(sock.packet_pool);
    sock.out_buf.clearRetainingCapacity();
    sock.out_buf_head = 0;
    sock.bytes_in_flight = 0;
    sock.resend_pending_count = 0;
    sock.seq_nr = 1;
    try sendHaves(&el, slot, &pieces28);
    for (sock.out_buf.items) |*pkt| pkt.deinit(sock.packet_pool);
    sock.out_buf.clearRetainingCapacity();
    sock.out_buf_head = 0;
    sock.bytes_in_flight = 0;
    sock.resend_pending_count = 0;
    sock.seq_nr = 1;
    sock.pending_send.clearRetainingCapacity();
    sock.pending_send_offset = 0;
    el.utp_send_queue.len = 0;
    el.utp_send_queue.head = 0;

    fail.fail_index = fail.alloc_index;
    fail.resize_fail_index = fail.resize_index;
    const allocations_before = fail.alloc_index;

    const one = [_]u32{42};
    try sendHaves(&el, slot, &one);
    try testing.expect(!fail.has_induced_failure);
    try testing.expectEqual(allocations_before, fail.alloc_index);
    try testing.expectEqual(@as(usize, 1), el.utp_send_queue.len);
    const packet1 = el.utp_send_queue.front().?;
    const header1 = utp_mod.Header.decode(packet1.data[0..packet1.len]).?;
    try testing.expectEqual(utp_mod.PacketType.st_data, header1.packet_type);
    try testing.expectEqualSlices(u8, &pw.serializeHave(42), packet1.data[utp_mod.Header.size..packet1.len]);

    for (sock.out_buf.items) |*pkt| pkt.deinit(sock.packet_pool);
    sock.out_buf.clearRetainingCapacity();
    sock.out_buf_head = 0;
    sock.bytes_in_flight = 0;
    sock.resend_pending_count = 0;
    sock.seq_nr = 1;
    sock.pending_send.clearRetainingCapacity();
    sock.pending_send_offset = 0;
    el.utp_send_queue.len = 0;
    el.utp_send_queue.head = 0;

    try sendHaves(&el, slot, &pieces28);
    try testing.expect(!fail.has_induced_failure);
    try testing.expectEqual(allocations_before, fail.alloc_index);
    try testing.expectEqual(@as(usize, 1), el.utp_send_queue.len);
    var expected28: [28 * message_size]u8 = undefined;
    for (0..28) |i| expected28[i * message_size ..][0..message_size].* = pw.serializeHave(@intCast(i));
    const packet28 = el.utp_send_queue.front().?;
    try testing.expectEqualSlices(u8, &expected28, packet28.data[utp_mod.Header.size..packet28.len]);
}
