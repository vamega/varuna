//! The steps of a connection from the BitTorrent handshake on: who sends what next,
//! and how the bytes that arrive become messages. They are the same over TCP and uTP.
//!
//! The two differ only here:
//! - TCP needs a receive for the bytes that come next (`receiveMore`), and tells
//!   later that a message was sent. Then `peer_handler` calls `sent`.
//! - Over uTP, bytes arrive unasked, and a message counts as sent once it is in the
//!   stream (`sentAtOnce`).

const std = @import("std");
const log = @import("logging").scoped(.peer_steps);
const pw = @import("../net/peer_wire.zig");
const ext = @import("../net/extensions.zig");
const mse = @import("../crypto/mse.zig");
const types = @import("types.zig");
const Peer = types.Peer;
const PeerState = types.PeerState;
const have = @import("have.zig");
const protocol = @import("protocol.zig");
const peer_handler = @import("peer_handler.zig");
const utp_handler = @import("utp_handler.zig");

// ── What arrives ──────────────────────────────────────────

/// Where the next bytes from the peer go. Empty in a state in which none are expected.
pub fn receiveRoom(peer: *Peer) []u8 {
    return switch (peer.state) {
        .handshake_recv, .inbound_handshake_recv => peer.handshake_buf[peer.handshake_offset..68],
        .active_recv_header => peer.header_buf[peer.header_offset..4],
        // With the length of the message that follows.
        .active_recv_body => peer.body_buf.?.ptr[peer.body_offset .. peer.body_expected + types.next_header_len],
        else => &.{},
    };
}

pub fn receiveMore(self: anytype, slot: u16) void {
    const peer = &self.peers[slot];
    if (peer.transport == .utp) return;
    peer_handler.submitPeerRecv(self, slot, receiveRoom(peer)) catch self.removePeer(slot);
}

/// The first `n` bytes of `receiveRoom` came from the peer.
pub fn received(self: anytype, slot: u16, n: usize) void {
    const peer = &self.peers[slot];
    const bytes = receiveRoom(peer)[0..n];
    if (peer.state == .inbound_handshake_recv and !peer.crypto.isEncrypted() and self.encryption_mode != .disabled) {
        const total = peer.handshake_offset + n;
        switch (mse.classifyFirstBytes(peer.handshake_buf[0..total])) {
            // The responder takes over the bytes that are here.
            .encrypted => return switch (peer.transport) {
                .tcp => peer_handler.startMseResponder(self, slot, total),
                .utp => utp_handler.startMseResponder(self, slot, total),
            },
            .undecided => {},
            .plaintext => if (self.encryption_mode == .forced) {
                log.debug("rejecting plaintext inbound connection with forced encryption", .{ .slot = slot });
                self.removePeer(slot);
                return;
            },
        }
    }
    peer.crypto.decryptBuf(bytes);

    switch (peer.state) {
        .handshake_recv => {
            peer.handshake_offset += n;
            continueOutboundHandshake(self, slot);
        },
        .inbound_handshake_recv => {
            peer.handshake_offset += n;
            continueInboundHandshake(self, slot);
        },
        .active_recv_header => {
            peer.header_offset += n;
            continueHeader(self, slot);
        },
        .active_recv_body => {
            peer.body_offset += n;
            if (peer.body_offset < peer.body_expected) return receiveMore(self, slot);
            const next = peer.body_buf.?.ptr[peer.body_expected..peer.body_offset];
            @memcpy(peer.header_buf[0..next.len], next);
            peer.header_offset = next.len;
            protocol.processMessage(self, slot);
            // It may have removed the peer.
            if (peer.state != .active_recv_body) return;
            self.releaseBody(peer);
            peer.state = .active_recv_header;
            continueHeader(self, slot);
        },
        else => {},
    }
}

/// Receives the rest of the length of a message, or the message if that is known.
fn continueHeader(self: anytype, slot: u16) void {
    const peer = &self.peers[slot];
    if (peer.header_offset < 4) return receiveMore(self, slot);
    const msg_len = std.mem.readInt(u32, &peer.header_buf, .big);
    if (msg_len == 0) {
        // Keep-alive -- peer is alive
        self.peer_times[slot].last_activity = self.clock.now();
        peer.header_offset = 0;
        return receiveMore(self, slot);
    }
    if (msg_len > pw.max_message_length) {
        self.removePeer(slot);
        return;
    }
    self.acquireBody(peer, msg_len) catch {
        self.removePeer(slot);
        return;
    };
    peer.state = .active_recv_body;
    receiveMore(self, slot);
}

/// Checks the answer of a peer that we connected to, once all of it is here.
fn continueOutboundHandshake(self: anytype, slot: u16) void {
    const peer = &self.peers[slot];
    if (peer.handshake_offset < 68) return receiveMore(self, slot);
    const tc = self.getTorrentContext(peer.torrent_id) orelse {
        self.removePeer(slot);
        return;
    };
    pw.validateHandshakePrefix(&peer.handshake_buf) catch {
        self.removePeer(slot);
        return;
    };
    // Accept v1 or v2 (BEP 52) info-hash
    const recv_hash = peer.handshake_buf[28..48];
    const v1_match = std.mem.eql(u8, recv_hash, tc.info_hash[0..]);
    const v2_match = if (tc.info_hash_v2) |v2| std.mem.eql(u8, recv_hash, v2[0..]) else false;
    if (!v1_match and !v2_match) {
        self.removePeer(slot);
        return;
    }
    rememberHandshake(peer);
    if (peer.extensions_supported) {
        peer.state = .extension_handshake_send;
        if (protocol.submitExtensionHandshake(self, slot)) return sentAtOnce(self, slot) else |_| {}
    }
    sendOutboundBitfieldThenInterested(self, slot);
}

/// The MSE handshake of an inbound peer is complete. Removes the peer and returns
/// false if the torrent of its key is gone by now.
pub fn rememberMseTorrent(self: anytype, slot: u16) bool {
    const peer = &self.peers[slot];
    std.debug.assert(peer.mode == .inbound);
    std.debug.assert(peer.torrent_peer_index == null);
    // No handshake completes without one.
    const hash = peer.mse_responder.?.matchedInfoHash().?;
    peer.mse_torrent_id = self.findTorrentIdByInfoHash(&hash) orelse {
        self.removePeer(slot);
        return false;
    };
    return true;
}

/// Answers the BitTorrent handshake of an inbound peer once all of it is in
/// `handshake_buf`, decrypted.
pub fn continueInboundHandshake(self: anytype, slot: u16) void {
    const peer = &self.peers[slot];
    if (peer.handshake_offset < 68) return receiveMore(self, slot);
    pw.validateHandshakePrefix(&peer.handshake_buf) catch {
        self.removePeer(slot);
        return;
    };
    // BEP 52: a hybrid torrent has two, and the answer repeats the one of the peer.
    const hash = peer.handshake_buf[28..48].*;
    const torrent_id = self.findTorrentIdByInfoHash(&hash) orelse {
        self.removePeer(slot);
        return;
    };
    if (self.getTorrentContext(torrent_id) == null) {
        self.removePeer(slot);
        return;
    }
    // Compare the torrents and not the hashes, because a hybrid torrent has two.
    if (peer.mse_torrent_id) |expected| if (torrent_id != expected) {
        log.debug("handshake is for another torrent than the encryption", .{ .slot = slot });
        self.removePeer(slot);
        return;
    };
    peer.torrent_id = torrent_id;
    self.attachPeerToTorrent(torrent_id, slot);
    self.noteInboundHandshake(&peer.address);
    rememberHandshake(peer);
    sendHandshake(self, slot, hash, .inbound_handshake_send);
}

fn rememberHandshake(peer: *Peer) void {
    peer.remote_peer_id = peer.handshake_buf[48..68].*;
    peer.has_peer_id = true;
    peer.extensions_supported = ext.supportsExtensions(peer.handshake_buf[20..28].*);
}

/// Ends the connection and dials again if libtorrent would hang up on our MSE key.
/// Only once, because the peer can cause it with its own key.
pub fn redialForNewKey(self: anytype, slot: u16) bool {
    const peer = &self.peers[slot];
    if (peer.mse_has_new_key or !peer.mse_initiator.?.needsNewKey()) return false;
    log.debug("redialing for another MSE key", .{ .slot = slot });
    peer.mse_has_new_key = true;
    switch (peer.transport) {
        .tcp => peer_handler.redial(self, slot),
        .utp => utp_handler.redial(self, slot),
    }
    return true;
}

// ── What we send ──────────────────────────────────────────

/// Our handshake for a peer that we connected to.
pub fn sendOutboundHandshake(self: anytype, slot: u16) void {
    sendHandshake(self, slot, self.selectedPeerSwarmHash(&self.peers[slot]), .handshake_send);
}

fn sendHandshake(self: anytype, slot: u16, hash: [20]u8, state: PeerState) void {
    const peer = &self.peers[slot];
    const tc = self.getTorrentContext(peer.torrent_id) orelse {
        self.removePeer(slot);
        return;
    };
    const buf = &peer.handshake_buf;
    // BEP 52: a hybrid torrent tells that it speaks v2, too.
    buf.* = pw.serializeHandshakeV2(hash, tc.peer_id, tc.info_hash_v2 != null);
    peer.state = state;
    const result = switch (peer.transport) {
        .tcp => peer_handler.submitUntrackedSend(self, slot, blk: {
            peer.crypto.encryptBuf(buf);
            break :blk buf;
        }),
        .utp => utp_handler.utpSendData(self, slot, buf), // encrypts it
    };
    result catch {
        self.removePeer(slot);
        return;
    };
    sentAtOnce(self, slot);
}

fn sentAtOnce(self: anytype, slot: u16) void {
    if (self.peers[slot].transport == .utp) sent(self, slot);
}

/// Goes on after all that a peer was sent has left.
pub fn sent(self: anytype, slot: u16) void {
    const peer = &self.peers[slot];
    switch (peer.state) {
        .handshake_send => {
            peer.state = .handshake_recv;
            peer.handshake_offset = 0;
            receiveMore(self, slot);
        },
        .extension_handshake_send => sendOutboundBitfieldThenInterested(self, slot),
        .outbound_bitfield_send => sendInterestedAndGoActive(self, slot),
        .inbound_handshake_send => {
            if (peer.extensions_supported) {
                peer.state = .inbound_extension_handshake_send;
                if (protocol.submitExtensionHandshake(self, slot)) return sentAtOnce(self, slot) else |_| {}
            }
            sendInboundBitfieldOrUnchoke(self, slot);
        },
        .inbound_extension_handshake_send => sendInboundBitfieldOrUnchoke(self, slot),
        .inbound_bitfield_send => sendFirstUnchoke(self, slot),
        .inbound_unchoke_send => goActive(self, slot),
        else => {},
    }
}

fn goActive(self: anytype, slot: u16) void {
    const peer = &self.peers[slot];
    peer.state = .active_recv_header;
    peer.header_offset = 0;
    receiveMore(self, slot);
}

/// To a peer that we connected to. A seeder may have opened the connection, and the
/// other side becomes interested only if it learns what we have. It gets no unchoke:
/// the choker decides about that.
fn sendOutboundBitfieldThenInterested(self: anytype, slot: u16) void {
    if (have.startSuperSeeding(self, slot)) return showFirstPieces(self, slot, .outbound_bitfield_send);
    if (completePieces(self, slot)) |pieces| if (pieces.count > 0) {
        return sendInState(self, slot, .outbound_bitfield_send, 5, pieces.bits);
    };
    sendInterestedAndGoActive(self, slot);
}

fn sendInterestedAndGoActive(self: anytype, slot: u16) void {
    protocol.submitMessage(self, slot, 2, &.{}) catch {
        self.removePeer(slot);
        return;
    };
    self.peers[slot].am_interested = true;
    goActive(self, slot);
}

/// To an inbound peer.
fn sendInboundBitfieldOrUnchoke(self: anytype, slot: u16) void {
    if (have.startSuperSeeding(self, slot)) return showFirstPieces(self, slot, .inbound_bitfield_send);
    if (completePieces(self, slot)) |pieces| return sendInState(self, slot, .inbound_bitfield_send, 5, pieces.bits);
    sendFirstUnchoke(self, slot);
}

/// BEP 16: a few HAVEs take the place of the bitfield, so that we control which
/// pieces each peer sees.
fn showFirstPieces(self: anytype, slot: u16, state: PeerState) void {
    self.peers[slot].state = state;
    // A peer that knows nothing is always shown a piece.
    const any = have.showNextPieces(self, slot) catch false;
    if (!any) return self.removePeer(slot);
    sentAtOnce(self, slot);
}

fn sendFirstUnchoke(self: anytype, slot: u16) void {
    self.peers[slot].am_choking = false;
    sendInState(self, slot, .inbound_unchoke_send, 1, &.{});
}

fn sendInState(self: anytype, slot: u16, state: PeerState, id: u8, payload: []const u8) void {
    self.peers[slot].state = state;
    protocol.submitMessage(self, slot, id, payload) catch {
        self.removePeer(slot);
        return;
    };
    sentAtOnce(self, slot);
}

fn completePieces(self: anytype, slot: u16) @TypeOf(self.complete_pieces) {
    if (self.getTorrentContext(self.peers[slot].torrent_id)) |tc| if (tc.complete_pieces) |pieces| return pieces;
    return self.complete_pieces;
}
