const std = @import("std");
const posix = @import("posix_compat");
const net = @import("net_compat");
const log = std.log.scoped(.event_loop);
const pw = @import("../net/peer_wire.zig");
const ext = @import("../net/extensions.zig");
const utp_mod = @import("../net/utp.zig");
const utp_mgr = @import("../net/utp_manager.zig");
const mse = @import("../crypto/mse.zig");
const Peer = @import("event_loop.zig").Peer;
const protocol = @import("protocol.zig");
const io_interface = @import("io_interface.zig");
const enetunreach_errno: i32 = 101;

// ── uTP transport ──────────────────────────────────────

/// Submit a RECVMSG SQE for the UDP socket to receive the next datagram.
pub fn submitUtpRecv(self: anytype) !void {
    if (self.udp_fd < 0) return;
    const slot_idx = acquireUtpRecvSlot(self) orelse return error.UtpRecvSlotsFull;
    try submitUtpRecvSlot(self, slot_idx);
}

pub fn submitInitialUtpRecvs(self: anytype) !void {
    var submitted: usize = 0;
    while (submitted < self.utp_recv_slots.len) : (submitted += 1) {
        submitUtpRecv(self) catch |err| {
            if (submitted == 0) return err;
            log.warn("submitted only {d}/{d} UDP recv slots: {s}", .{
                submitted,
                self.utp_recv_slots.len,
                @errorName(err),
            });
            return;
        };
    }
}

fn submitUtpRecvSlot(self: anytype, slot_idx: u16) !void {
    if (self.udp_fd < 0) return;
    const slot = &self.utp_recv_slots[slot_idx];
    slot.active = true;
    errdefer slot.active = false;

    // Set up iovec pointing to the recv buffer
    slot.iov[0] = .{
        .base = &slot.data,
        .len = slot.data.len,
    };

    // Initialize the source address storage (large enough for IPv4 and IPv6).
    slot.addr = std.mem.zeroes(net.Address);

    // Set up msghdr. namelen is set to the full storage size so the kernel
    // can write an IPv6 sockaddr_in6 if needed; it updates namelen on return.
    slot.msg = .{
        .name = @ptrCast(&slot.addr),
        .namelen = @sizeOf(net.Address),
        .iov = &slot.iov,
        .iovlen = 1,
        .control = null,
        .controllen = 0,
        .flags = 0,
    };

    try self.io.recvmsg(
        .{ .fd = self.udp_fd, .msg = &slot.msg },
        &slot.completion,
        self,
        utpRecvCompleteFor(@TypeOf(self.*)),
    );
    self.utp_recv_active += 1;
}

fn utpRecvCompleteFor(comptime EL: type) io_interface.Callback {
    return struct {
        fn cb(
            userdata: ?*anyopaque,
            completion: *io_interface.Completion,
            result: io_interface.Result,
        ) io_interface.CallbackAction {
            const self: *EL = @ptrCast(@alignCast(userdata.?));
            const slot_idx = findUtpRecvSlotByCompletion(self, completion) orelse return .disarm;
            const res: i32 = switch (result) {
                .recvmsg => |r| if (r) |n|
                    std.math.cast(i32, n) orelse std.math.maxInt(i32)
                else |err| if (err == error.OperationCanceled) -125 else -1, // -ECANCELED
                else => -1,
            };
            handleUtpRecvResult(self, slot_idx, res);
            return .disarm; // re-armed by handleUtpRecvResult via submitUtpRecv
        }
    }.cb;
}

fn acquireUtpRecvSlot(self: anytype) ?u16 {
    const len = self.utp_recv_slots.len;
    var i: usize = 0;
    while (i < len) : (i += 1) {
        const idx: u16 = @intCast((@as(usize, self.utp_recv_next_slot) + i) % len);
        if (self.utp_recv_slots[idx].active) continue;
        self.utp_recv_next_slot = @intCast((@as(usize, idx) + 1) % len);
        return idx;
    }
    return null;
}

fn findUtpRecvSlotByCompletion(self: anytype, completion: *io_interface.Completion) ?u16 {
    for (&self.utp_recv_slots, 0..) |*slot, i| {
        if (&slot.completion == completion) return @intCast(i);
    }
    return null;
}

/// Submit a SENDMSG SQE to send a uTP packet over UDP.
pub fn submitUtpSend(self: anytype, data: []const u8, remote: net.Address) !void {
    if (self.udp_fd < 0) return;
    const slot_idx = acquireUtpSendSlot(self) orelse return error.UtpSendSlotsFull;
    const slot = &self.utp_send_slots[slot_idx];
    slot.active = true;
    errdefer slot.active = false;

    // Copy data into send buffer
    const len = @min(data.len, slot.data.len);
    slot.len = len;
    slot.remote = remote;
    @memcpy(slot.data[0..len], data[0..len]);

    // Set up iovec
    // Need to cast the const buffer pointer to iovec_const
    slot.iov[0] = .{
        .base = @ptrCast(&slot.data),
        .len = len,
    };

    slot.original_family = remote.any.family;

    // Set up destination address. If the UDP socket is AF.INET6 (dual-stack)
    // and the remote is an IPv4 address, convert to IPv4-mapped IPv6 so the
    // kernel can route it correctly.
    slot.addr = toSendAddr(remote);

    // Set up msghdr_const
    slot.msg = .{
        .name = @ptrCast(&slot.addr),
        .namelen = slot.addr.getOsSockLen(),
        .iov = @ptrCast(&slot.iov),
        .iovlen = 1,
        .control = null,
        .controllen = 0,
        .flags = 0,
    };

    try self.io.sendmsg(
        .{ .fd = self.udp_fd, .msg = &slot.msg },
        &slot.completion,
        self,
        utpSendCompleteFor(@TypeOf(self.*)),
    );
    self.utp_send_inflight += 1;
    self.utp_send_pending = true;
}

fn utpSendCompleteFor(comptime EL: type) io_interface.Callback {
    return struct {
        fn cb(
            userdata: ?*anyopaque,
            completion: *io_interface.Completion,
            result: io_interface.Result,
        ) io_interface.CallbackAction {
            const self: *EL = @ptrCast(@alignCast(userdata.?));
            const slot_idx = findUtpSendSlotByCompletion(self, completion) orelse {
                handleUtpSendError(self, null, error.UnexpectedCompletion);
                return .disarm;
            };
            switch (result) {
                .sendmsg => |r| {
                    if (r) |n| {
                        const res = std.math.cast(i32, n) orelse std.math.maxInt(i32);
                        handleUtpSendResult(self, slot_idx, res);
                    } else |err| {
                        handleUtpSendError(self, slot_idx, err);
                    }
                },
                else => {
                    handleUtpSendError(self, slot_idx, error.UnexpectedCompletion);
                },
            }
            return .disarm;
        }
    }.cb;
}

fn acquireUtpSendSlot(self: anytype) ?u16 {
    const len = self.utp_send_slots.len;
    var i: usize = 0;
    while (i < len) : (i += 1) {
        const idx: u16 = @intCast((@as(usize, self.utp_send_next_slot) + i) % len);
        if (self.utp_send_slots[idx].active) continue;
        self.utp_send_next_slot = @intCast((@as(usize, idx) + 1) % len);
        return idx;
    }
    return null;
}

fn findUtpSendSlotByCompletion(self: anytype, completion: *io_interface.Completion) ?u16 {
    for (&self.utp_send_slots, 0..) |*slot, i| {
        if (&slot.completion == completion) return @intCast(i);
    }
    return null;
}

fn releaseUtpSendSlot(self: anytype, maybe_slot_idx: ?u16) void {
    const slot_idx = maybe_slot_idx orelse return;
    if (slot_idx >= self.utp_send_slots.len) return;
    const slot = &self.utp_send_slots[slot_idx];
    if (!slot.active) return;
    slot.active = false;
    slot.len = 0;
    if (self.utp_send_inflight > 0) self.utp_send_inflight -= 1;
    self.utp_send_pending = self.utp_send_inflight > 0;
}

fn queueUtpPacket(self: anytype, data: []const u8, remote: net.Address) void {
    const UtpQueuedPacket = @TypeOf(self.*).UtpQueuedPacket;
    var pkt = UtpQueuedPacket{
        .len = @min(data.len, 1500),
        .remote = remote,
    };
    @memcpy(pkt.data[0..pkt.len], data[0..pkt.len]);
    const priority = isPriorityUtpPacket(data);
    if (priority) {
        for (self.utp_send_queue.items) |*queued| {
            if (!queued.remote.eql(remote)) continue;
            // Another connection to the same address has its own packets.
            if (!std.mem.eql(u8, queued.data[2..4], data[2..4])) continue;
            if (!isPriorityUtpPacket(queued.data[0..queued.len])) continue;
            queued.* = pkt;
            return;
        }
    }
    const insert_idx: usize = if (priority) 0 else self.utp_send_queue.items.len;
    self.utp_send_queue.insert(self.allocator, insert_idx, pkt) catch {
        log.warn("uTP send queue full, dropping packet", .{});
    };
}

/// Queue a uTP packet for sending. Submits immediately while send slots are available.
pub fn utpSendPacket(self: anytype, data: []const u8, remote: net.Address) void {
    if (shouldDropUdpPacket(self, remote)) return;

    submitUtpSend(self, data, remote) catch |err| switch (err) {
        error.UtpSendSlotsFull => queueUtpPacket(self, data, remote),
        else => {
            rememberUdpSendError(self, err, remote.any.family);
            log.warn("uTP send failed: {s}", .{@errorName(err)});
        },
    };
}

/// End a connection, and tell the other side. Otherwise it keeps the connection
/// until its own timeout, and until then does not connect to us again.
pub fn resetUtpConnection(self: anytype, utp_slot: u16) void {
    const mgr = self.utp_manager orelse return;
    const remote = mgr.getRemoteAddress(utp_slot) orelse return;
    const packet = mgr.reset(utp_slot, self.clock.nowUs32()) orelse return;
    utpSendPacket(self, &packet, remote);
}

fn isPriorityUtpPacket(data: []const u8) bool {
    if (data.len < utp_mod.Header.size) return false;
    if ((data[0] & 0x0f) != utp_mod.version) return false;
    const packet_type = data[0] >> 4;
    return packet_type == @backingInt(utp_mod.PacketType.st_state) or
        packet_type == @backingInt(utp_mod.PacketType.st_reset) or
        packet_type == @backingInt(utp_mod.PacketType.st_fin);
}

/// Drain the uTP send queue: submit the next queued packet.
pub fn utpDrainSendQueue(self: anytype) void {
    while (self.utp_send_queue.items.len > 0) {
        const pkt = self.utp_send_queue.orderedRemove(0);
        if (shouldDropUdpPacket(self, pkt.remote)) continue;
        submitUtpSend(self, pkt.data[0..pkt.len], pkt.remote) catch |err| {
            if (err == error.UtpSendSlotsFull) {
                self.utp_send_queue.insert(self.allocator, 0, pkt) catch {
                    log.warn("uTP send queue full, dropping packet", .{});
                };
                return;
            }
            rememberUdpSendError(self, err, pkt.remote.any.family);
            log.warn("uTP queued send failed: {s}", .{@errorName(err)});
            continue;
        };
    }
}

fn handleUtpRecvResult(self: anytype, slot_idx: u16, recv_res: i32) void {
    const slot = &self.utp_recv_slots[slot_idx];
    if (slot.active) {
        slot.active = false;
        if (self.utp_recv_active > 0) self.utp_recv_active -= 1;
    }

    // Always re-submit recv for the next datagram
    defer submitUtpRecv(self) catch |err| {
        if (self.udp_fd >= 0) {
            log.err("failed to re-submit uTP recv: {s}", .{@errorName(err)});
        }
    };

    if (recv_res < 0) {
        // ECANCELED is expected when stopUtpListener cancels the pending recvmsg.
        // Closing the UDP fd during shutdown also completes posted recv slots
        // with errors; udp_fd is already -1 in that path.
        if (recv_res != -125 and self.udp_fd >= 0) {
            log.warn("uTP recvmsg failed: res={d}", .{recv_res});
        }
        return;
    }

    const datagram_len: usize = @intCast(recv_res);
    if (datagram_len == 0) return;

    const data = slot.data[0..datagram_len];

    // The remote address was written into utp_recv_addr by the kernel.
    // On a dual-stack IPv6 socket, IPv4 peers arrive as IPv4-mapped IPv6
    // addresses (::ffff:x.x.x.x, AF.INET6). Normalize these back to AF.INET
    // so DHT and uTP code can treat them uniformly.
    const remote = normalizeMappedAddr(slot.addr);

    handleDatagram(self, data, remote);
}

pub fn handleDatagram(self: anytype, data: []const u8, remote: net.Address) void {
    // Demux DHT vs uTP: bencode dicts start with 'd' (0x64), uTP starts with version nibble 0x01
    if (data[0] == 'd') {
        const dht_handler = @import("dht_handler.zig");
        dht_handler.handleDhtRecv(self, data, remote);
        return;
    }

    const mgr = self.utp_manager orelse return;
    if (data.len < utp_mod.Header.size) return; // too short for a uTP header

    // Get microsecond timestamp for uTP
    const now_us = self.clock.nowUs32();

    // Process the packet through the UtpManager
    const result = mgr.processPacket(data, remote, now_us) orelse return;

    // Send response packet if any
    if (result.response) |resp| {
        utpSendPacket(self, resp[0..result.response_len], result.remote);
    }

    if (result.closed) {
        // Else the next connection in this slot would be taken for this peer.
        if (findPeerByUtpSlot(self, result.slot)) |peer_slot| self.removePeer(peer_slot);
        return;
    }

    // Handle new inbound connections
    if (result.new_connection) {
        acceptUtpConnection(self, mgr);
    }

    // Check if an outbound connection just completed the handshake
    // (SYN-ACK received, socket transitioned to connected).
    if (!result.new_connection) {
        checkOutboundUtpConnect(self, result.slot, mgr);
    }

    flushUtpPendingData(self, result.slot) catch |err| {
        log.debug("uTP pending send drain failed for slot {d}: {s}", .{ result.slot, @errorName(err) });
    };

    // Handle delivered data for existing connections.
    if (result.data) |utp_data| {
        deliverUtpData(self, result.slot, utp_data);
    }
    // Drain any payloads that the reorder buffer flushed in this call
    // (out-of-order packets whose gap was just filled). Slices reference
    // socket-owned storage that's freed on the next processPacket call;
    // deliverUtpData copies into the peer's body buffer immediately.
    for (0..result.reorder_delivered) |i| {
        if (result.reorder_data[i]) |buf| {
            deliverUtpData(self, result.slot, buf);
        }
    }
}

fn handleUtpSendResult(self: anytype, slot_idx: u16, send_res: i32) void {
    releaseUtpSendSlot(self, slot_idx);

    if (send_res < 0) {
        if (send_res == -enetunreach_errno) {
            rememberUdpSendError(self, error.NetworkUnreachable, self.utp_send_slots[slot_idx].original_family);
        }
        log.warn("uTP sendmsg failed: res={d}", .{send_res});
    }

    // Drain the send queue
    utpDrainSendQueue(self);
}

fn handleUtpSendError(self: anytype, maybe_slot_idx: ?u16, err: anyerror) void {
    const original_family = if (maybe_slot_idx) |slot_idx|
        self.utp_send_slots[slot_idx].original_family
    else
        @as(posix.sa_family_t, 0);
    releaseUtpSendSlot(self, maybe_slot_idx);
    rememberUdpSendError(self, err, original_family);
    log.warn("uTP sendmsg failed: {s}", .{@errorName(err)});
    utpDrainSendQueue(self);
}

fn shouldDropUdpPacket(self: anytype, remote: net.Address) bool {
    return self.udp_ipv6_unreachable and remote.any.family == posix.AF.INET6;
}

fn rememberUdpSendError(self: anytype, err: anyerror, original_family: posix.sa_family_t) void {
    if (err != error.NetworkUnreachable) return;
    if (original_family != posix.AF.INET6) return;
    if (!self.udp_ipv6_unreachable) {
        log.warn("IPv6 UDP route unreachable; suppressing further IPv6 DHT/uTP sends", .{});
    }
    self.udp_ipv6_unreachable = true;
}

/// Check if an outbound uTP connection just completed the three-way
/// handshake (peer was in .connecting state, socket is now .connected).
/// If so, begin the peer wire protocol handshake over uTP.
fn checkOutboundUtpConnect(self: anytype, utp_slot: u16, mgr: *utp_mgr.UtpManager) void {
    const peer_slot = findPeerByUtpSlot(self, utp_slot) orelse return;
    const peer = &self.peers[peer_slot];

    if (peer.state != .connecting) return;

    const sock = mgr.getSocket(utp_slot) orelse return;
    if (sock.state != .connected) return;

    // uTP handshake complete -- connection is established.
    self.endHalfOpen(peer);
    peer.state = .handshake_send;
    peer.last_activity = self.clock.now();

    log.info("outbound uTP connection established to {f}", .{peer.address});

    if (shouldInitiateUtpMse(self, peer)) {
        startUtpMseInitiator(self, peer_slot) catch {
            self.removePeer(peer_slot);
        };
        return;
    }

    sendUtpBtHandshake(self, peer_slot) catch {
        self.removePeer(peer_slot);
        return;
    };
}

fn shouldInitiateUtpMse(self: anytype, peer: *const Peer) bool {
    return self.encryption_mode.initiates() and !peer.mse_rejected and !peer.mse_fallback;
}

fn startUtpMseInitiator(self: anytype, peer_slot: u16) !void {
    const peer = &self.peers[peer_slot];
    const swarm_hash = self.selectedPeerSwarmHash(peer);
    const mi = try self.allocator.create(mse.MseInitiatorHandshake);
    mi.* = mse.MseInitiatorHandshake.init(&self.random, swarm_hash, self.encryption_mode);
    peer.mse_initiator = mi;
    executeUtpMseAction(self, peer_slot, mi.start(), true);
}

fn startUtpMseResponder(self: anytype, peer_slot: u16) !void {
    const mr = try self.allocator.create(mse.MseResponderHandshake);
    mr.* = .initWithLookup(&self.random, &self.mse_req2_to_hash, self.encryption_mode);
    self.peers[peer_slot].mse_responder = mr;
    executeUtpMseAction(self, peer_slot, mr.start(), false);
}

fn sendUtpBtHandshake(self: anytype, peer_slot: u16) !void {
    const peer = &self.peers[peer_slot];
    const tc = self.getTorrentContext(peer.torrent_id) orelse return error.TorrentNotFound;
    const swarm_hash = self.selectedPeerSwarmHash(peer);
    var buf: [68]u8 = undefined;
    buf[0] = pw.protocol_length;
    @memcpy(buf[1 .. 1 + pw.protocol_string.len], pw.protocol_string);
    @memset(buf[20..28], 0);
    buf[20 + ext.reserved_byte] |= ext.reserved_mask;
    // BEP 52: advertise v2 protocol support for v2/hybrid torrents
    if (tc.info_hash_v2 != null) {
        buf[20 + pw.v2_reserved_byte] |= pw.v2_reserved_mask;
    }
    @memcpy(buf[28..48], &swarm_hash);
    @memcpy(buf[48..68], &tc.peer_id);

    try utpSendData(self, peer_slot, &buf);
    peer.state = .handshake_recv;
    peer.handshake_offset = 0;
}

fn executeUtpMseAction(self: anytype, peer_slot: u16, action: mse.MseAction, is_initiator: bool) void {
    const peer = &self.peers[peer_slot];
    switch (action) {
        .send => |data| {
            peer.state = if (is_initiator) .mse_handshake_send else .mse_resp_send;
            peer.untracked_unsent = data;
            utpSendData(self, peer_slot, data) catch {
                handleUtpMseFailure(self, peer_slot, is_initiator);
                return;
            };
            peer.untracked_unsent = &.{};
            const next = if (is_initiator)
                (peer.mse_initiator orelse {
                    self.removePeer(peer_slot);
                    return;
                }).feedSend()
            else
                (peer.mse_responder orelse {
                    self.removePeer(peer_slot);
                    return;
                }).feedSend();
            executeUtpMseAction(self, peer_slot, next, is_initiator);
        },
        .recv => |buf| {
            peer.state = if (is_initiator) .mse_handshake_recv else .mse_resp_recv;
            peer.mse_recv_remaining = buf;
        },
        .complete => {
            if (is_initiator) {
                const mi = peer.mse_initiator orelse {
                    self.removePeer(peer_slot);
                    return;
                };
                peer.crypto = mi.result();
                self.allocator.destroy(mi);
                peer.mse_initiator = null;
                log.info("slot {d}: uTP MSE handshake complete (initiator, method={s})", .{
                    peer_slot,
                    if (peer.crypto.crypto_method == mse.crypto_rc4) "RC4" else "plaintext",
                });
                sendUtpBtHandshake(self, peer_slot) catch {
                    self.removePeer(peer_slot);
                };
            } else {
                const mr = peer.mse_responder.?;
                peer.crypto = mr.result();
                // The peer may have put its BT handshake inside the MSE handshake.
                const payload = mr.initialPayload();
                @memcpy(peer.handshake_buf[0..payload.len], payload);
                peer.handshake_offset = payload.len;
                self.allocator.destroy(mr);
                peer.mse_responder = null;
                log.info("slot {d}: uTP MSE handshake complete (responder, method={s})", .{
                    peer_slot,
                    if (peer.crypto.isEncrypted()) "RC4" else "plaintext",
                });
                peer.state = .inbound_handshake_recv;
                if (peer.handshake_offset >= 68) processUtpInboundHandshake(self, peer_slot);
            }
        },
        .failed => |err| {
            log.debug("slot {d}: uTP MSE handshake failed: {s}", .{ peer_slot, @tagName(err) });
            handleUtpMseFailure(self, peer_slot, is_initiator);
        },
    }
}

fn handleUtpMseFailure(self: anytype, peer_slot: u16, is_initiator: bool) void {
    const peer = &self.peers[peer_slot];
    if (is_initiator) {
        if (peer.mse_initiator) |mi| {
            self.allocator.destroy(mi);
            peer.mse_initiator = null;
        }
    } else {
        if (peer.mse_responder) |mr| {
            self.allocator.destroy(mr);
            peer.mse_responder = null;
        }
    }
    peer.mse_recv_remaining = &.{};
    peer.untracked_unsent = &.{};
    self.removePeer(peer_slot);
}

/// Accept pending inbound uTP connections and create Peer entries.
fn acceptUtpConnection(self: anytype, mgr: *utp_mgr.UtpManager) void {
    while (mgr.accept()) |utp_slot| {
        // Reject inbound uTP connections during graceful shutdown drain
        if (self.draining) {
            log.debug("rejected inbound uTP connection: shutting down", .{});
            resetUtpConnection(self, utp_slot);
            continue;
        }

        // Reject inbound uTP if transport disposition disables it
        if (!self.transport_disposition.incoming_utp) {
            log.debug("rejected inbound uTP connection: incoming_utp disabled", .{});
            resetUtpConnection(self, utp_slot);
            continue;
        }

        // Enforce global connection limit
        if (self.peer_count >= self.max_connections) {
            log.warn("rejecting inbound uTP connection: global limit reached", .{});
            resetUtpConnection(self, utp_slot);
            continue;
        }

        const peer_slot = self.allocSlot() orelse {
            log.warn("rejecting inbound uTP connection: no peer slots", .{});
            resetUtpConnection(self, utp_slot);
            continue;
        };

        const remote_addr = mgr.getRemoteAddress(utp_slot) orelse continue;
        const peer = &self.peers[peer_slot];
        peer.* = Peer{
            .fd = -1, // uTP peers don't have a direct fd
            .state = .inbound_handshake_recv,
            .mode = .inbound,
            .transport = .utp,
            .utp_slot = utp_slot,
            .address = remote_addr,
            // Without it, a peer that says nothing keeps its slot for ever.
            .last_activity = self.clock.now(),
        };
        self.peer_count += 1;
        self.markActivePeer(peer_slot);

        log.info("accepted inbound uTP connection from {f}", .{remote_addr});

        // For uTP peers, data arrives via the UtpSocket ordered byte stream.
        // We don't submit io_uring recv -- data is delivered via deliverUtpData.
        // The peer will receive handshake data through the uTP data channel.
        // For now we just mark the peer as waiting for the handshake.
        peer.handshake_offset = 0;
    }
}

/// Deliver ordered byte-stream data from a uTP socket to the peer wire layer.
/// This maps uTP slot -> peer slot and feeds data as if it came from a TCP recv.
fn deliverUtpData(self: anytype, utp_slot: u16, data: []const u8) void {
    // Find the peer associated with this uTP slot
    const peer_slot = findPeerByUtpSlot(self, utp_slot) orelse return;
    const peer = &self.peers[peer_slot];

    if (peer.state == .free) return;
    peer.last_activity = self.clock.now();

    switch (peer.state) {
        .mse_handshake_recv, .mse_resp_recv => {
            deliverUtpMseData(self, utp_slot, data);
        },
        .handshake_recv => {
            // Outbound uTP peer: receiving the peer's handshake response.
            const remaining = 68 - peer.handshake_offset;
            const to_copy = @min(data.len, remaining);
            @memcpy(peer.handshake_buf[peer.handshake_offset .. peer.handshake_offset + to_copy], data[0..to_copy]);
            peer.crypto.decryptBuf(peer.handshake_buf[peer.handshake_offset .. peer.handshake_offset + to_copy]);
            peer.handshake_offset += to_copy;

            if (peer.handshake_offset >= 68) {
                processUtpOutboundHandshake(self, peer_slot);
                if (peer.state == .free) return;
                // Feed any remaining data.
                if (to_copy < data.len) {
                    deliverUtpData(self, utp_slot, data[to_copy..]);
                }
            }
        },
        .inbound_handshake_recv => {
            // Feed data into handshake buffer
            const remaining = 68 - peer.handshake_offset;
            const to_copy = @min(data.len, remaining);
            @memcpy(peer.handshake_buf[peer.handshake_offset .. peer.handshake_offset + to_copy], data[0..to_copy]);
            if (!peer.crypto.isEncrypted() and self.encryption_mode != .disabled) {
                switch (mse.classifyFirstBytes(peer.handshake_buf[0 .. peer.handshake_offset + to_copy])) {
                    .encrypted => {
                        startUtpMseResponder(self, peer_slot) catch {
                            self.removePeer(peer_slot);
                            return;
                        };
                        if (peer.handshake_offset > 0) deliverUtpMseData(self, utp_slot, peer.handshake_buf[0..peer.handshake_offset]);
                        deliverUtpMseData(self, utp_slot, data);
                        return;
                    },
                    .undecided => {},
                    .plaintext => if (self.encryption_mode == .forced) {
                        log.debug("slot {d}: rejecting plaintext inbound uTP (encryption=forced)", .{peer_slot});
                        self.removePeer(peer_slot);
                        return;
                    },
                }
            }
            peer.crypto.decryptBuf(peer.handshake_buf[peer.handshake_offset .. peer.handshake_offset + to_copy]);
            peer.handshake_offset += to_copy;

            if (peer.handshake_offset >= 68) {
                // Process the completed handshake
                processUtpInboundHandshake(self, peer_slot);
                if (peer.state == .free) return;
                // Feed any remaining data.
                if (to_copy < data.len) {
                    deliverUtpData(self, utp_slot, data[to_copy..]);
                }
            }
        },
        .active_recv_header => {
            // Feed data into header buffer
            const remaining = 4 - peer.header_offset;
            const to_copy = @min(data.len, remaining);
            @memcpy(peer.header_buf[peer.header_offset .. peer.header_offset + to_copy], data[0..to_copy]);
            peer.crypto.decryptBuf(peer.header_buf[peer.header_offset .. peer.header_offset + to_copy]);
            peer.header_offset += to_copy;

            if (peer.header_offset >= 4) {
                const msg_len = std.mem.readInt(u32, &peer.header_buf, .big);
                if (msg_len == 0) {
                    // Keep-alive
                    peer.last_activity = self.clock.now();
                    peer.header_offset = 0;
                    if (to_copy < data.len) deliverUtpData(self, utp_slot, data[to_copy..]);
                    return;
                }
                if (msg_len > pw.max_message_length) {
                    self.removePeer(peer_slot);
                    return;
                }
                self.acquireBody(peer, msg_len) catch {
                    self.removePeer(peer_slot);
                    return;
                };
                peer.state = .active_recv_body;

                // Feed any remaining data into the body
                if (to_copy < data.len) {
                    deliverUtpData(self, utp_slot, data[to_copy..]);
                }
            }
        },
        .active_recv_body => {
            const remaining = peer.body_expected - peer.body_offset;
            const to_copy = @min(data.len, remaining);
            if (peer.body_buf) |buf| {
                @memcpy(buf[peer.body_offset .. peer.body_offset + to_copy], data[0..to_copy]);
                peer.crypto.decryptBuf(buf[peer.body_offset .. peer.body_offset + to_copy]);
            }
            peer.body_offset += to_copy;

            if (peer.body_offset >= peer.body_expected) {
                // Full message received
                protocol.processMessage(self, peer_slot);
                if (peer.state != .active_recv_body) return;
                self.releaseBody(peer);
                peer.state = .active_recv_header;
                peer.header_offset = 0;

                // Feed remaining data
                if (to_copy < data.len) {
                    deliverUtpData(self, utp_slot, data[to_copy..]);
                }
            }
        },
        else => {},
    }
}

fn deliverUtpMseData(self: anytype, utp_slot: u16, data: []const u8) void {
    const peer_slot = findPeerByUtpSlot(self, utp_slot) orelse return;
    const peer = &self.peers[peer_slot];
    if (peer.mse_recv_remaining.len == 0) {
        self.removePeer(peer_slot);
        return;
    }

    const to_copy = @min(data.len, peer.mse_recv_remaining.len);
    @memcpy(peer.mse_recv_remaining[0..to_copy], data[0..to_copy]);
    peer.mse_recv_remaining = peer.mse_recv_remaining[to_copy..];

    const is_initiator = peer.state == .mse_handshake_recv;
    const action = if (is_initiator)
        (peer.mse_initiator orelse {
            self.removePeer(peer_slot);
            return;
        }).feedRecv(to_copy)
    else
        (peer.mse_responder orelse {
            self.removePeer(peer_slot);
            return;
        }).feedRecv(to_copy);
    executeUtpMseAction(self, peer_slot, action, is_initiator);

    if (self.peers[peer_slot].state == .free) return;
    if (to_copy < data.len) {
        deliverUtpData(self, utp_slot, data[to_copy..]);
    }
}

/// Process a completed outbound handshake response from a uTP peer.
/// This is the uTP equivalent of the TCP handshake_recv path.
fn processUtpOutboundHandshake(self: anytype, peer_slot: u16) void {
    const peer = &self.peers[peer_slot];
    const tc = self.getTorrentContext(peer.torrent_id) orelse {
        self.removePeer(peer_slot);
        return;
    };

    pw.validateHandshakePrefix(peer.handshake_buf[0..68]) catch {
        self.removePeer(peer_slot);
        return;
    };

    // Validate info_hash matches what we expected (v1 or v2 for BEP 52).
    const recv_hash = peer.handshake_buf[28..48];
    const v1_match = std.mem.eql(u8, recv_hash, tc.info_hash[0..]);
    const v2_match = if (tc.info_hash_v2) |v2| std.mem.eql(u8, recv_hash, v2[0..]) else false;
    if (!v1_match and !v2_match) {
        self.removePeer(peer_slot);
        return;
    }
    // Store remote peer ID for client identification
    @memcpy(&peer.remote_peer_id, peer.handshake_buf[48..68]);
    peer.has_peer_id = true;

    // BEP 10: check if peer supports extensions.
    const recv_reserved = peer.handshake_buf[20..28];
    peer.extensions_supported = ext.supportsExtensions(recv_reserved[0..8].*);

    if (peer.extensions_supported) {
        // Send extension handshake over uTP.
        peer.state = .extension_handshake_send;
        protocol.submitExtensionHandshake(self, peer_slot) catch {
            // Extension handshake failed; fall through to interested.
            sendUtpInterestedAndGoActive(self, peer_slot);
            return;
        };
        handleUtpSendComplete(self, peer_slot);
    } else {
        sendUtpInterestedAndGoActive(self, peer_slot);
    }
}

/// Process a completed inbound handshake from a uTP peer.
fn processUtpInboundHandshake(self: anytype, peer_slot: u16) void {
    const peer = &self.peers[peer_slot];

    pw.validateHandshakePrefix(peer.handshake_buf[0..68]) catch {
        self.removePeer(peer_slot);
        return;
    };

    const inbound_hash = peer.handshake_buf[28..48];
    var response_hash: [20]u8 = undefined;
    @memcpy(&response_hash, inbound_hash);

    // Match info_hash against all registered torrents.
    // BEP 52: also match on the truncated v2 info-hash for hybrid torrents.
    const resp_tid = self.findTorrentIdByInfoHash(inbound_hash) orelse {
        self.removePeer(peer_slot);
        return;
    };
    peer.torrent_id = resp_tid;
    self.attachPeerToTorrent(resp_tid, peer_slot);
    // Store remote peer ID for client identification
    @memcpy(&peer.remote_peer_id, peer.handshake_buf[48..68]);
    peer.has_peer_id = true;

    // BEP 10: check if inbound peer supports extensions
    const inbound_reserved = peer.handshake_buf[20..28];
    peer.extensions_supported = ext.supportsExtensions(inbound_reserved[0..8].*);

    // Send our handshake back via uTP
    const tc = self.getTorrentContext(resp_tid) orelse {
        self.removePeer(peer_slot);
        return;
    };
    var buf: [68]u8 = undefined;
    buf[0] = pw.protocol_length;
    @memcpy(buf[1 .. 1 + pw.protocol_string.len], pw.protocol_string);
    @memset(buf[20..28], 0);
    buf[20 + ext.reserved_byte] |= ext.reserved_mask;
    // BEP 52: advertise v2 protocol support for v2/hybrid torrents
    if (tc.info_hash_v2 != null) {
        buf[20 + pw.v2_reserved_byte] |= pw.v2_reserved_mask;
    }
    @memcpy(buf[28..48], &response_hash);
    @memcpy(buf[48..68], &tc.peer_id);

    utpSendData(self, peer_slot, &buf) catch {
        self.removePeer(peer_slot);
        return;
    };
    peer.state = .inbound_handshake_send;
    // For uTP, the send completion is immediate from our perspective --
    // transition to the next state directly since there's no send CQE to wait for.
    handleUtpSendComplete(self, peer_slot);
}

/// Send data over a uTP connection (wraps it in uTP DATA packets).
/// Stores the packet in the outbound buffer for retransmission.
pub fn utpSendData(self: anytype, peer_slot: u16, data: []const u8) !void {
    const peer = &self.peers[peer_slot];
    const utp_slot = peer.utp_slot orelse return error.NotUtpPeer;
    const mgr = self.utp_manager orelse return error.NoUtpManager;
    const sock = mgr.getSocket(utp_slot) orelse return error.NoSocket;

    // Encrypted last, because a message that is encrypted must also be sent.
    const queued = try sock.queueSendBytes(data);
    peer.crypto.encryptBuf(queued);
    // The data is in the stream now. What cannot be sent yet follows later.
    flushUtpPendingData(self, utp_slot) catch |err| {
        log.debug("uTP flush failed for slot {d}: {s}", .{ peer_slot, @errorName(err) });
    };
}

fn flushUtpPendingData(self: anytype, utp_slot: u16) !void {
    const mgr = self.utp_manager orelse return error.NoUtpManager;
    const remote = mgr.getRemoteAddress(utp_slot) orelse return error.NoRemoteAddress;
    const sock = mgr.getSocket(utp_slot) orelse return error.NoSocket;

    // Fragment data into MTU-sized uTP DATA packets.
    // Each packet carries at most (MTU - uTP header) bytes of payload.
    const max_payload = 1400 - utp_mod.Header.size; // conservative MTU
    while (sock.hasPendingSend()) {
        const now_us = self.clock.nowUs32();
        const pending = sock.pendingSendSlice();
        const available_window: usize = sock.availablePayloadWindow();
        if (available_window == 0) return;
        const chunk_len = @min(pending.len, @min(max_payload, available_window));

        const hdr_bytes = mgr.createDataPacket(utp_slot, @intCast(chunk_len), now_us) orelse {
            // Congestion/receive window full. The unsent tail stays in
            // `UtpSocket.pending_send` and will be retried on the next ACK.
            return;
        };

        const pkt_seq_nr = std.mem.readInt(u16, hdr_bytes[16..18], .big);

        var send_buf: [1400]u8 = undefined;
        const total = utp_mod.Header.size + chunk_len;
        @memcpy(send_buf[0..utp_mod.Header.size], &hdr_bytes);
        @memcpy(send_buf[utp_mod.Header.size..][0..chunk_len], pending[0..chunk_len]);

        try sock.bufferSentPacket(pkt_seq_nr, send_buf[0..total], @intCast(chunk_len), now_us);

        utpSendPacket(self, send_buf[0..total], remote);
        sock.consumePendingSend(chunk_len);
    }
}

/// Handle the completion of a uTP send for a peer. Since uTP sends don't
/// have per-peer CQEs, this drives the peer state machine forward.
fn handleUtpSendComplete(self: anytype, peer_slot: u16) void {
    const peer = &self.peers[peer_slot];

    switch (peer.state) {
        // ── Outbound connection flow ──
        .extension_handshake_send => {
            // BEP 10: extension handshake sent. Now the bitfield and interested.
            sendUtpInterestedAndGoActive(self, peer_slot);
        },
        // ── Inbound connection flow ──
        .inbound_handshake_send => {
            if (peer.extensions_supported) {
                peer.state = .inbound_extension_handshake_send;
                protocol.submitExtensionHandshake(self, peer_slot) catch {
                    sendUtpInboundBitfieldOrUnchoke(self, peer_slot);
                    return;
                };
                // Drive the state machine forward — without this, the peer
                // stays in .inbound_extension_handshake_send and deliverUtpData
                // drops all incoming data in the `else => {}` branch.
                handleUtpSendComplete(self, peer_slot);
            } else {
                sendUtpInboundBitfieldOrUnchoke(self, peer_slot);
            }
        },
        .inbound_extension_handshake_send => {
            sendUtpInboundBitfieldOrUnchoke(self, peer_slot);
        },
        .inbound_bitfield_send => {
            peer.state = .inbound_unchoke_send;
            peer.am_choking = false;
            utpSendMessage(self, peer_slot, 1, &.{}) catch {
                self.removePeer(peer_slot);
                return;
            };
            handleUtpSendComplete(self, peer_slot);
        },
        .inbound_unchoke_send => {
            peer.state = .active_recv_header;
            peer.header_offset = 0;
            // uTP peers don't need a recv SQE -- data arrives via deliverUtpData
        },
        .active_recv_header, .active_recv_body => {
            // Outbound data (piece request, etc.) sent. Nothing to do here
            // for uTP -- pipeline filling is handled by the policy layer.
        },
        else => {},
    }
}

/// Send our bitfield and interested, and transition an outbound uTP peer to active
/// download mode. This is the uTP equivalent of protocol.sendInterestedAndGoActive.
fn sendUtpInterestedAndGoActive(self: anytype, peer_slot: u16) void {
    const peer = &self.peers[peer_slot];
    // The other side may want something from us, too.
    const pieces = if (self.getTorrentContext(peer.torrent_id)) |tc| tc.complete_pieces else null;
    if (pieces orelse self.complete_pieces) |ours| if (ours.count > 0) {
        utpSendMessage(self, peer_slot, 5, ours.bits) catch {
            self.removePeer(peer_slot);
            return;
        };
    };
    peer.am_interested = true;
    // Message ID 2 = interested
    utpSendMessage(self, peer_slot, 2, &.{}) catch {
        self.removePeer(peer_slot);
        return;
    };
    peer.state = .active_recv_header;
    peer.header_offset = 0;
    // uTP peers don't need a recv SQE -- data arrives via deliverUtpData
}

/// Send bitfield or unchoke for an inbound uTP peer.
fn sendUtpInboundBitfieldOrUnchoke(self: anytype, peer_slot: u16) void {
    const peer = &self.peers[peer_slot];
    const tc_bp = self.getTorrentContext(peer.torrent_id);
    if ((if (tc_bp) |t| t.complete_pieces else null) orelse self.complete_pieces) |cp| {
        peer.state = .inbound_bitfield_send;
        utpSendMessage(self, peer_slot, 5, cp.bits) catch {
            self.removePeer(peer_slot);
            return;
        };
        handleUtpSendComplete(self, peer_slot);
    } else {
        peer.state = .inbound_unchoke_send;
        peer.am_choking = false;
        utpSendMessage(self, peer_slot, 1, &.{}) catch {
            self.removePeer(peer_slot);
            return;
        };
        handleUtpSendComplete(self, peer_slot);
    }
}

/// Send a framed peer wire message over uTP.
pub fn utpSendMessage(self: anytype, peer_slot: u16, id: u8, payload: []const u8) !void {
    const msg_len = @as(u32, @intCast(1 + payload.len));
    var header: [5]u8 = undefined;
    std.mem.writeInt(u32, header[0..4], msg_len, .big);
    header[4] = id;

    if (payload.len <= 12) {
        var combined: [17]u8 = undefined;
        @memcpy(combined[0..5], &header);
        @memcpy(combined[5 .. 5 + payload.len], payload);
        try utpSendData(self, peer_slot, combined[0 .. 5 + payload.len]);
    } else {
        const total_len = 5 + payload.len;
        const send_buf = try self.allocator.alloc(u8, total_len);
        defer self.allocator.free(send_buf);
        @memcpy(send_buf[0..5], &header);
        @memcpy(send_buf[5..total_len], payload);
        try utpSendData(self, peer_slot, send_buf);
    }
}

/// Find the peer slot associated with a uTP connection slot.
pub fn findPeerByUtpSlot(self: anytype, utp_slot: u16) ?u16 {
    for (self.peers, 0..) |*peer, i| {
        if (peer.state != .free and peer.transport == .utp and peer.utp_slot != null and peer.utp_slot.? == utp_slot) {
            return @intCast(i);
        }
    }
    return null;
}

fn failUnconfirmedUtpConnect(self: anytype, utp_slot: u16) void {
    const peer_slot = findPeerByUtpSlot(self, utp_slot) orelse {
        resetUtpConnection(self, utp_slot);
        return;
    };

    const peer = &self.peers[peer_slot];
    const address = peer.address;
    const torrent_id = peer.torrent_id;
    const swarm_hash = self.selectedPeerSwarmHash(peer);
    const retry_tcp = peer.mode == .outbound and
        peer.state == .connecting and
        self.transport_disposition.outgoing_tcp and
        !self.draining;

    log.debug("uTP connect to {f} timed out; retry_tcp={}", .{ address, retry_tcp });
    self.removePeer(peer_slot);

    if (retry_tcp) {
        _ = self.addPeerForTorrentWithSwarmHash(address, torrent_id, swarm_hash) catch |err| {
            log.debug("TCP fallback after uTP connect timeout failed for {f}: {s}", .{ address, @errorName(err) });
        };
    }
}

/// Process uTP timeouts for all active connections. Retransmits packets
/// that have timed out and closes connections that have backed off too much.
pub fn utpTick(self: anytype) void {
    const mgr = self.utp_manager orelse return;
    const now_us = self.clock.nowUs32();

    var connect_timeout_buf: [utp_mgr.max_connections]u16 = undefined;
    const connect_timeout_count = mgr.checkUnconfirmedConnectTimeouts(now_us, &connect_timeout_buf);
    for (connect_timeout_buf[0..connect_timeout_count]) |utp_slot| {
        failUnconfirmedUtpConnect(self, utp_slot);
    }

    // One that is left out here would stay for ever.
    var timeout_buf: [utp_mgr.max_connections]u16 = undefined;
    const timeout_count = mgr.checkTimeouts(now_us, &timeout_buf);

    // Close connections whose configured SYN/FIN/DATA resend limit was
    // exceeded by timeout handling.
    for (timeout_buf[0..timeout_count]) |utp_slot| {
        const sock = mgr.getSocket(utp_slot) orelse continue;
        if (!sock.timeout_close_pending) continue;

        log.debug("uTP connection to {f} ended: no answer to packet {d}", .{ sock.remote_addr, sock.out_seq_start });
        resetUtpConnection(self, utp_slot);
        // Remove the associated peer.
        if (findPeerByUtpSlot(self, utp_slot)) |peer_slot| {
            self.removePeer(peer_slot);
        }
    }

    // Collect and retransmit packets marked for resend.
    var retransmit_buf: [32]utp_mgr.RetransmitResult = undefined;
    while (true) {
        const retransmit_count = mgr.collectRetransmits(now_us, &retransmit_buf);
        if (retransmit_count == 0) break;
        for (retransmit_buf[0..retransmit_count]) |entry| {
            utpSendPacket(self, entry.data, entry.remote);
        }
    }

    // Mostly an ACK makes space and sends what waits. But a closed window needs a
    // probe, and the packet pool may have been empty.
    for (&mgr.connections, 0..) |maybe_sock, i| {
        const sock = maybe_sock orelse continue;
        if (!sock.hasPendingSend()) continue;
        flushUtpPendingData(self, @intCast(i)) catch |err| {
            log.debug("uTP flush failed for uTP slot {d}: {s}", .{ i, @errorName(err) });
        };
    }
}

test "uTP handshake delivery rejects invalid protocol prefix" {
    const event_loop_mod = @import("event_loop.zig");
    const SimIO = @import("sim_io.zig").SimIO;
    const EL = event_loop_mod.EventLoopOf(SimIO);

    const sim_io = try SimIO.init(std.testing.allocator, .{ .seed = 0x5251 });
    var el = try EL.initBareWithIO(std.testing.allocator, sim_io, 0);
    defer el.deinit();

    const info_hash = @as([20]u8, @splat(0xAA));
    const peer_id = @as([20]u8, @splat(0xBB));
    const empty_fds = [_]posix.fd_t{};
    const torrent_id = try el.addTorrentContext(.{
        .shared_fds = empty_fds[0..],
        .info_hash = info_hash,
        .peer_id = peer_id,
    });

    const slot: u16 = 0;
    const peer = &el.peers[slot];
    peer.* = Peer{
        .fd = -1,
        .state = .handshake_recv,
        .mode = .outbound,
        .transport = .utp,
        .torrent_id = torrent_id,
        .utp_slot = 7,
    };
    el.peer_count = 1;
    el.markActivePeer(slot);
    el.attachPeerToTorrent(torrent_id, slot);

    var handshake = pw.serializeHandshake(info_hash, peer_id);
    handshake[1] = 'X';
    deliverUtpData(&el, 7, &handshake);

    try std.testing.expectEqual(event_loop_mod.PeerState.free, el.peers[slot].state);
}

/// A seeder of one piece. All that it sends stays in the queue.
const TestSeeder = struct {
    const SimIO = @import("sim_io.zig").SimIO;
    const Session = @import("../torrent/session.zig").Session;
    const Bitfield = @import("../bitfield.zig").Bitfield;

    el: @import("event_loop.zig").EventLoopOf(SimIO),
    session: Session,
    pieces: Bitfield,
    torrent_id: u32,

    fn create() !*TestSeeder {
        const allocator = std.testing.allocator;
        const self = try allocator.create(TestSeeder);
        self.el = try .initBareWithIO(allocator, try SimIO.init(allocator, .{ .seed = 1 }), 0);
        const manager = try allocator.create(utp_mgr.UtpManager); // owned by the event loop
        manager.* = .init(allocator);
        self.el.utp_manager = manager;
        self.el.udp_fd = 1;
        for (&self.el.utp_send_slots) |*slot| slot.active = true;
        const torrent = "d8:announce8:http://t4:infod6:lengthi9e4:name1:f12:piece lengthi9e6:pieces20:" ++ @as([20]u8, @splat('h')) ++ "ee";
        self.session = try Session.load(allocator, torrent, "unused");
        self.pieces = try Bitfield.init(allocator, 1);
        try self.pieces.set(0);
        self.torrent_id = try self.el.addTorrentContext(.{
            .session = &self.session,
            .shared_fds = &.{},
            .info_hash = self.session.metainfo.info_hash,
            .peer_id = @splat('p'),
            .complete_pieces = &self.pieces,
        });
        return self;
    }

    fn destroy(self: *TestSeeder) void {
        self.el.udp_fd = -1;
        for (&self.el.utp_send_slots) |*slot| slot.active = false;
        self.el.deinit();
        self.pieces.deinit(std.testing.allocator);
        self.session.deinit(std.testing.allocator);
        std.testing.allocator.destroy(self);
    }
};

test "one uTP peer after the other gets our metadata size and bitfield" {
    const allocator = std.testing.allocator;
    const seeder = try TestSeeder.create();
    defer seeder.destroy();
    const el = &seeder.el;

    const remote = net.Address.initIp4(.{ 10, 0, 0, 1 }, 1000);
    for (0..3) |i| {
        // A new connection gets the number of the one before.
        const id: u16 = @intCast(100 * (i + 1));
        el.utp_send_queue.clearRetainingCapacity();
        receiveTestPacket(el, remote, .st_syn, id, 1, 0, "");
        receiveTestPacket(el, remote, .st_data, id + 1, 2, 0, &pw.serializeHandshake(seeder.session.metainfo.info_hash, @splat('q')));
        try std.testing.expectEqual(1, el.peer_count);
        try std.testing.expectEqual(1, el.peerCountForTorrent(seeder.torrent_id));
        var sent: std.ArrayList(u8) = .empty;
        defer sent.deinit(allocator);
        for (el.utp_send_queue.items) |*packet| try sent.appendSlice(allocator, packet.data[utp_mod.Header.size..packet.len]);
        try std.testing.expect(std.mem.find(u8, sent.items, "13:metadata_sizei71e") != null);
        try std.testing.expect(std.mem.find(u8, sent.items, "\x00\x00\x00\x02\x05\x80") != null);
        const end: utp_mod.PacketType = if (i == 0) .st_fin else .st_reset;
        receiveTestPacket(el, remote, end, id + 1, 3, 0, "");
        try std.testing.expectEqual(0, el.peer_count);
    }
}

test "a uTP peer may send a keep-alive and a message in one packet" {
    const seeder = try TestSeeder.create();
    defer seeder.destroy();
    var client: TestClient = .{ .el = &seeder.el };
    receiveTestPacket(client.el, TestClient.remote, .st_syn, 100, 1, 0, "");
    client.send(&pw.serializeHandshake(seeder.session.metainfo.info_hash, @splat('q')));
    client.send("\x00\x00\x00\x00" ++ "\x00\x00\x00\x01\x02");
    try std.testing.expect(seeder.el.peers[0].peer_interested);
}

test "a uTP peer that connects and says nothing loses its slot" {
    const seeder = try TestSeeder.create();
    defer seeder.destroy();
    const el = &seeder.el;
    const start: u64 = 1_000_000 * std.time.ns_per_s;
    el.clock = .{ .sim = start };
    receiveTestPacket(el, TestClient.remote, .st_syn, 100, 1, 0, "");
    try std.testing.expectEqual(1, el.peer_count);
    el.clock = .{ .sim = start + 600 * std.time.ns_per_s };
    @import("peer_policy.zig").checkPeerTimeouts(el);
    try std.testing.expectEqual(0, el.peer_count);
}

test "a uTP peer that starts with an MSE handshake gets an encrypted answer" {
    const Random = @import("../runtime/random.zig").Random;
    const Case = struct { mode: mse.EncryptionMode, encrypted: bool, like_plaintext: bool = false, answered: bool };
    for ([_]Case{
        .{ .mode = .forced, .encrypted = true, .answered = true },
        .{ .mode = .enabled, .encrypted = true, .answered = true },
        .{ .mode = .forced, .encrypted = true, .like_plaintext = true, .answered = true },
        .{ .mode = .forced, .encrypted = false, .answered = false },
    }) |case| {
        errdefer std.debug.print("case: {any}\n", .{case});
        const seeder = try TestSeeder.create();
        defer seeder.destroy();
        seeder.el.encryption_mode = case.mode;
        var client: TestClient = .{ .el = &seeder.el };
        receiveTestPacket(client.el, TestClient.remote, .st_syn, 100, 1, 0, "");
        const info_hash = seeder.session.metainfo.info_hash;

        var crypto: mse.PeerCrypto = .plaintext;
        if (case.encrypted) {
            var random: Random = .simRandom(1);
            var handshake: mse.MseInitiatorHandshake = .init(&random, info_hash, .forced);
            while (case.like_plaintext and handshake.public_key[0] != pw.protocol_length) handshake = .init(&random, info_hash, .forced);
            next: switch (handshake.start()) {
                .send => |bytes| {
                    // The first byte of such a key does not tell yet what it is.
                    client.send(bytes[0..1]);
                    client.send(bytes[1..]);
                    continue :next handshake.feedSend();
                },
                .recv => |buf| {
                    try client.receive(buf);
                    continue :next handshake.feedRecv(buf.len);
                },
                .complete => crypto = handshake.result(),
                .failed => return error.MseFailed,
            }
        }
        var hello = pw.serializeHandshake(info_hash, @splat('q'));
        crypto.encryptBuf(&hello);
        client.send(&hello);
        try std.testing.expectEqual(@intFromBool(case.answered), seeder.el.peer_count);
        if (!case.answered) continue;
        try client.receive(&hello);
        crypto.decryptBuf(&hello);
        try std.testing.expectEqualSlices(u8, &pw.serializeHandshake(info_hash, @splat('p')), &hello);
        try std.testing.expectEqual(1, seeder.el.peerCountForTorrent(seeder.torrent_id));
    }
}

/// The other end of a uTP connection to a `TestSeeder`.
const TestClient = struct {
    const remote = net.Address.initIp4(.{ 10, 0, 0, 1 }, 1000);

    el: *@FieldType(TestSeeder, "el"),
    seq_nr: u16 = 1,
    /// How much of the stream from the seeder has been read.
    received: usize = 0,

    fn send(self: *TestClient, bytes: []const u8) void {
        var rest = bytes;
        while (rest.len > 0) {
            const n = @min(rest.len, 180);
            self.seq_nr += 1;
            receiveTestPacket(self.el, remote, .st_data, 101, self.seq_nr, 0, rest[0..n]);
            rest = rest[n..];
        }
    }

    fn receive(self: *TestClient, buf: []u8) !void {
        var stream: std.ArrayList(u8) = .empty;
        defer stream.deinit(std.testing.allocator);
        for (self.el.utp_send_queue.items) |*packet| {
            const header = utp_mod.Header.decode(packet.data[0..packet.len]).?;
            if (header.packet_type == .st_data) try stream.appendSlice(std.testing.allocator, packet.data[utp_mod.Header.size..packet.len]);
        }
        if (stream.items.len < self.received + buf.len) return error.NoAnswer;
        @memcpy(buf, stream.items[self.received..][0..buf.len]);
        self.received += buf.len;
    }
};

test "the other side of a uTP connection learns that we end it" {
    const allocator = std.testing.allocator;
    const SimIO = @import("sim_io.zig").SimIO;
    const EL = @import("event_loop.zig").EventLoopOf(SimIO);
    var el = try EL.initBareWithIO(allocator, try SimIO.init(allocator, .{ .seed = 1 }), 0);
    defer el.deinit();
    const manager = try allocator.create(utp_mgr.UtpManager); // owned by the event loop
    manager.* = .init(allocator);
    el.utp_manager = manager;
    // All that we send stays in the queue.
    el.udp_fd = 1;
    for (&el.utp_send_slots) |*slot| slot.active = true;
    defer {
        el.udp_fd = -1;
        for (&el.utp_send_slots) |*slot| slot.active = false;
    }

    const remote = net.Address.initIp4(.{ 10, 0, 0, 1 }, 1000);
    receiveTestPacket(&el, remote, .st_syn, 100, 1, 0, "");
    receiveTestPacket(&el, remote, .st_syn, 200, 1, 0, "");
    try std.testing.expectEqual(2, el.peer_count);
    el.removePeer(0);
    el.removePeer(1);
    try expectQueuedResets(&el, &.{ 100, 200 });

    // One that is refused at once.
    el.utp_send_queue.clearRetainingCapacity();
    el.draining = true;
    receiveTestPacket(&el, remote, .st_syn, 300, 1, 0, "");
    try std.testing.expectEqual(0, el.peer_count);
    try expectQueuedResets(&el, &.{300});
}

fn expectQueuedResets(el: anytype, ids: []const u16) !void {
    var count: usize = 0;
    for (el.utp_send_queue.items) |*packet| {
        const header = utp_mod.Header.decode(packet.data[0..packet.len]).?;
        if (header.packet_type != .st_reset) continue;
        try std.testing.expect(std.mem.findScalar(u16, ids, header.connection_id) != null);
        count += 1;
    }
    try std.testing.expectEqual(ids.len, count);
}

fn receiveTestPacket(el: anytype, remote: net.Address, packet_type: utp_mod.PacketType, id: u16, seq_nr: u16, ack_nr: u16, payload: []const u8) void {
    var packet: [200]u8 = undefined;
    packet[0..utp_mod.Header.size].* = (utp_mod.Header{
        .packet_type = packet_type,
        .extension = .none,
        .connection_id = id,
        .timestamp_us = 0,
        .timestamp_diff_us = 0,
        .wnd_size = 1 << 20,
        .seq_nr = seq_nr,
        .ack_nr = ack_nr,
    }).encode();
    @memcpy(packet[utp_mod.Header.size..][0..payload.len], payload);
    handleDatagram(el, packet[0 .. utp_mod.Header.size + payload.len], remote);
}

test "uTP send queue prioritizes ACK/control packets" {
    const ack_header = utp_mod.Header{
        .packet_type = .st_state,
        .extension = .none,
        .connection_id = 1,
        .timestamp_us = 2,
        .timestamp_diff_us = 3,
        .wnd_size = 4,
        .seq_nr = 5,
        .ack_nr = 6,
    };
    var ack = ack_header.encode();
    var data = ack;
    data[0] = (@as(u8, @backingInt(utp_mod.PacketType.st_data)) << 4) | utp_mod.version;

    try std.testing.expect(isPriorityUtpPacket(&ack));
    try std.testing.expect(!isPriorityUtpPacket(&data));
    try std.testing.expect(!isPriorityUtpPacket("d1:ad2:id20:abcdefghijklmnopqrstee"));
}

test "uTP body delivery does not re-arm a slot removed by message processing" {
    const event_loop_mod = @import("event_loop.zig");
    const SimIO = @import("sim_io.zig").SimIO;
    const session_mod = @import("../torrent/session.zig");
    const layout_mod = @import("../torrent/layout.zig");
    const EL = event_loop_mod.EventLoopOf(SimIO);

    const sim_io = try SimIO.init(std.testing.allocator, .{ .seed = 0x5252 });
    var el = try EL.initBareWithIO(std.testing.allocator, sim_io, 0);
    defer el.deinit();

    var fake_session = session_mod.Session{
        .torrent_bytes = &.{},
        .metainfo = undefined,
        .layout = layout_mod.Layout{
            .piece_length = 16 * 1024,
            .piece_count = 9,
            .total_size = 9 * 16 * 1024,
            .files = &.{},
        },
        .manifest = undefined,
        .pieces_allocator = std.testing.allocator,
    };
    const empty_fds = [_]posix.fd_t{};
    const torrent_id = try el.addTorrentContext(.{
        .session = &fake_session,
        .shared_fds = empty_fds[0..],
        .info_hash = @as([20]u8, @splat(0)),
        .peer_id = @as([20]u8, @splat(0)),
    });

    const slot: u16 = 0;
    const peer = &el.peers[slot];
    peer.* = Peer{
        .fd = -1,
        .state = .active_recv_header,
        .mode = .outbound,
        .transport = .utp,
        .torrent_id = torrent_id,
        .utp_slot = 7,
    };
    el.peer_count = 1;
    el.markActivePeer(slot);
    el.attachPeerToTorrent(torrent_id, slot);

    const invalid_bitfield_frame = [_]u8{ 0, 0, 0, 2, 5, 0x80 };
    deliverUtpData(&el, 7, &invalid_bitfield_frame);

    try std.testing.expectEqual(event_loop_mod.PeerState.free, el.peers[slot].state);
}

/// Normalize an IPv4-mapped IPv6 address (::ffff:x.x.x.x) to a plain IPv4
/// address. On a dual-stack IPv6 socket, incoming IPv4 datagrams have family
/// AF.INET6 with the first 10 bytes zero and bytes 10-11 = 0xffff. Return the
/// address unchanged for native IPv6 or native IPv4 addresses.
fn normalizeMappedAddr(addr: net.Address) net.Address {
    if (addr.any.family != posix.AF.INET6) return addr;
    const bytes = &addr.in6.sa.addr;
    // IPv4-mapped prefix: 10 zero bytes + 0xff 0xff
    const mapped_prefix = [_]u8{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xff, 0xff };
    if (!std.mem.eql(u8, bytes[0..12], &mapped_prefix)) return addr;
    // Bytes 12-15 are the IPv4 address (network byte order)
    const ipv4: [4]u8 = bytes[12..16].*;
    const port = addr.in6.getPort();
    return net.Address.initIp4(ipv4, port);
}

/// Convert an address for sending on a dual-stack IPv6 socket.
/// If the destination is an IPv4 address, convert it to an IPv4-mapped
/// IPv6 address (::ffff:x.x.x.x) so sendmsg works on the AF.INET6 socket.
fn toSendAddr(addr: net.Address) net.Address {
    if (addr.any.family != posix.AF.INET) return addr;
    // Build ::ffff:x.x.x.x from the IPv4 address bytes.
    const ip4: [4]u8 = @bitCast(addr.in.sa.addr);
    var ip6: [16]u8 = std.mem.zeroes([16]u8);
    ip6[10] = 0xff;
    ip6[11] = 0xff;
    ip6[12] = ip4[0];
    ip6[13] = ip4[1];
    ip6[14] = ip4[2];
    ip6[15] = ip4[3];
    return net.Address.initIp6(ip6, addr.getPort(), 0, 0);
}
