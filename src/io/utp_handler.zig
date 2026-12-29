const proxy_mod = @import("proxy.zig");
const std = @import("std");
const printReport = @import("logging").report;
const posix = @import("posix_compat");
const net = @import("net_compat");
const log = @import("logging").scoped(.utp_handler);
const pw = @import("../net/peer_wire.zig");
const utp_mod = @import("../net/utp.zig");
const utp_mgr = @import("../net/utp_manager.zig");
const mse = @import("../crypto/mse.zig");
const Peer = @import("event_loop.zig").Peer;
const peer_steps = @import("peer_steps.zig");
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
            log.warn("could not submit all UDP receive slots", .{ .submitted = submitted, .slots = self.utp_recv_slots.len, .reason = err });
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
        .len = if (self.proxy == null) 1500 else slot.data.len,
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
    const Slot = @TypeOf(self.utp_recv_slots[0]);
    const slot: *Slot = @fieldParentPtr("completion", completion);
    const base_addr = @intFromPtr(&self.utp_recv_slots[0]);
    const slot_addr = @intFromPtr(slot);
    if (slot_addr < base_addr) return null;
    const offset = slot_addr - base_addr;
    if (offset % @sizeOf(Slot) != 0) return null;
    const idx = offset / @sizeOf(Slot);
    if (idx >= self.utp_recv_slots.len) return null;
    return @intCast(idx);
}

/// Submit a SENDMSG SQE to send a uTP packet over UDP.
pub fn submitUtpSend(self: anytype, data: []const u8, remote: net.Address) !void {
    return submit_datagram(self, data, .{ .ip = remote });
}

pub fn submit_datagram(self: anytype, data: []const u8, destination: proxy_mod.Destination) !void {
    return submitPacket(self, data, destination, null);
}

fn submitPacket(self: anytype, data: []const u8, destination: proxy_mod.Destination, packet: ?utp_mod.UtpPacketHandle) !void {
    if (self.udp_fd < 0) return;
    const relay = if (self.proxy != null) self.proxy_udp.relay orelse return error.ProxyUdpNotReady else null;
    const remote = relay orelse destination.ip;
    const slot_idx = acquireUtpSendSlot(self) orelse return error.UtpSendSlotsFull;
    const slot = &self.utp_send_slots[slot_idx];
    slot.active = true;
    errdefer slot.active = false;

    slot.remote = remote;
    const share = packet != null and relay == null;
    if (share) {
        slot.len = data.len;
        slot.iov[0] = .{ .base = data.ptr, .len = data.len };
    } else {
        const len = @min(data.len, 1500);
        const header_len = if (relay != null) try proxy_mod.udp_header(&slot.data, destination) else 0;
        slot.len = header_len + len;
        @memcpy(slot.data[header_len..][0..len], data[0..len]);
        slot.iov[0] = .{ .base = &slot.data, .len = slot.len };
    }

    slot.original_family = remote.any.family;

    // A socket without `bind_address` is one for IPv6 that also serves IPv4.
    slot.addr = if (self.source.address == null) toSendAddr(remote) else remote;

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
    // A failed submission never borrows the packet. ACK and completion
    // may arrive in either order, even after a listener replacement.
    if (share) {
        slot.manager = self.utp_manager.?;
        slot.packet = packet.?;
        slot.manager.?.retainSend(slot.packet);
    }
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
    const Slot = @TypeOf(self.utp_send_slots[0]);
    const slot: *Slot = @fieldParentPtr("completion", completion);
    const base_addr = @intFromPtr(&self.utp_send_slots[0]);
    const slot_addr = @intFromPtr(slot);
    if (slot_addr < base_addr) return null;
    const offset = slot_addr - base_addr;
    if (offset % @sizeOf(Slot) != 0) return null;
    const idx = offset / @sizeOf(Slot);
    if (idx >= self.utp_send_slots.len) return null;
    return @intCast(idx);
}

fn releaseUtpSendSlot(self: anytype, maybe_slot_idx: ?u16) void {
    const slot_idx = maybe_slot_idx orelse return;
    if (slot_idx >= self.utp_send_slots.len) return;
    const slot = &self.utp_send_slots[slot_idx];
    if (!slot.active) return;
    if (slot.manager) |manager| {
        manager.packet_pool.free(slot.packet);
        manager.release();
        slot.manager = null;
    }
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
        var packet_iter = self.utp_send_queue.iterator();
        while (packet_iter.nextPtr()) |queued| {
            if (!queued.remote.eql(remote)) continue;
            // Another connection to the same address has its own packets.
            if (!std.mem.eql(u8, queued.data[2..4], data[2..4])) continue;
            if (!isPriorityUtpPacket(queued.data[0..queued.len])) continue;
            queued.* = pkt;
            return;
        }
    }
    const queue = &self.utp_send_queue;
    const result = if (priority) queue.pushFront(self.allocator, pkt) else queue.pushBack(self.allocator, pkt);
    result catch {
        log.warn("uTP send queue full, dropping packet", .{});
    };
}

/// Queue a uTP packet for sending. Submits immediately while send slots are available.
pub fn utpSendPacket(self: anytype, data: []const u8, remote: net.Address) void {
    sendPacket(self, data, remote, null);
}

fn sendPacket(self: anytype, data: []const u8, remote: net.Address, packet: ?utp_mod.UtpPacketHandle) void {
    if (shouldDropUdpPacket(self, remote)) return;

    submitPacket(self, data, .{ .ip = remote }, packet) catch |err| switch (err) {
        error.UtpSendSlotsFull => queueUtpPacket(self, data, remote),
        else => {
            rememberUdpSendError(self, err, remote.any.family);
            log.warn("uTP send failed", .{ .reason = err });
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
    // The submitted bytes are copied into a stable send slot. Leave the
    // head in place while all slots are busy, including on a retry.
    const queue = &self.utp_send_queue;
    while (queue.frontPtr()) |pkt| {
        if (!shouldDropUdpPacket(self, pkt.remote)) {
            submitUtpSend(self, pkt.data[0..pkt.len], pkt.remote) catch |err| {
                if (err == error.UtpSendSlotsFull) return;
                rememberUdpSendError(self, err, pkt.remote.any.family);
                log.warn("uTP queued send failed", .{ .reason = err });
            };
        }
        _ = queue.popFront();
    }
}

fn handleUtpRecvResult(self: anytype, slot_idx: u16, recv_res: i32) void {
    const slot = &self.utp_recv_slots[slot_idx];
    if (slot.active) {
        slot.active = false;
        if (self.utp_recv_active > 0) self.utp_recv_active -= 1;
    }
    if (self.udp_fd < 0) return;

    // Always re-submit recv for the next datagram
    defer submitUtpRecv(self) catch |err| {
        if (self.udp_fd >= 0) {
            log.err("failed to re-submit uTP recv", .{ .reason = err });
        }
    };

    if (recv_res < 0) {
        // ECANCELED is expected when stopUtpListener cancels the pending recvmsg.
        // Closing the UDP fd during shutdown also completes posted recv slots
        // with errors; udp_fd is already -1 in that path.
        if (recv_res != -125 and self.udp_fd >= 0) {
            log.warn("uTP recvmsg failed", .{ .result = recv_res });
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

    if (self.proxy != null) {
        const relay = self.proxy_udp.relay orelse return;
        if (!remote.eql(normalizeMappedAddr(relay))) return;
        if (slot.msg.flags & posix.MSG.TRUNC != 0) return;
        const datagram = proxy_mod.unwrap_datagram(data) catch return;
        if (datagram.source != .ip or datagram.data.len == 0 or datagram.data.len > 1500) return;
        handleDatagram(self, datagram.data, normalizeMappedAddr(datagram.source.ip));
    } else {
        handleDatagram(self, data, remote);
    }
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
    const generation = if (result.slot) |slot| mgr.generations[slot] else 0;

    // Send response packet if any
    if (result.response) |resp| {
        utpSendPacket(self, resp[0..result.response_len], result.remote);
    }
    const slot = result.slot orelse return;

    if (result.closed) {
        // Else the next connection in this slot would be taken for this peer.
        if (findPeerByUtpSlot(self, slot)) |peer_slot| peerClosedUtp(self, peer_slot);
        if (findFetchByUtpSlot(self, slot)) |at| at.fetch.utpEnded(at.slot);
        return;
    }

    // Handle new inbound connections
    if (result.new_connection) {
        acceptUtpConnection(self, mgr);
    }

    // Check if an outbound connection just completed the handshake
    // (SYN-ACK received, socket transitioned to connected).
    if (!result.new_connection) {
        checkOutboundUtpConnect(self, slot, mgr);
    }

    flushUtpPendingData(self, slot) catch |err| {
        log.debug("uTP pending send drain failed", .{ .slot = slot, .reason = err });
    };

    // Handle delivered data for existing connections.
    if (result.data) |utp_data| {
        deliverUtpData(self, slot, generation, utp_data);
    }
    // Drain any payloads that the reorder buffer flushed in this call
    // (out-of-order packets whose gap was just filled). `reorder_data`
    // views the socket's ReorderState, so check the slot generation before
    // reading each entry: delivering one chunk may close/reset and free
    // the socket before the next chunk is read.
    for (0..result.reorder_delivered) |i| {
        if (mgr.generations[slot] != generation) break;
        if (result.reorder_data[i]) |buf| {
            deliverUtpData(self, slot, generation, buf);
        }
    }
}

fn handleUtpSendResult(self: anytype, slot_idx: u16, send_res: i32) void {
    releaseUtpSendSlot(self, slot_idx);

    if (send_res < 0) {
        if (send_res == -enetunreach_errno) {
            rememberUdpSendError(self, error.NetworkUnreachable, self.utp_send_slots[slot_idx].original_family);
        }
        log.warn("uTP sendmsg failed", .{ .result = send_res });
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
    log.warn("uTP sendmsg failed", .{ .reason = err });
    utpDrainSendQueue(self);
}

fn shouldDropUdpPacket(self: anytype, remote: net.Address) bool {
    if (self.source.trouble != null) return true;
    if (self.proxy != null) return self.proxy_udp.relay == null;
    return (self.udp_ipv6_unreachable and remote.any.family == posix.AF.INET6) or !self.source.mayReach(remote);
}

fn rememberUdpSendError(self: anytype, err: anyerror, original_family: posix.sa_family_t) void {
    if (self.proxy != null or err != error.NetworkUnreachable) return;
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
    const sock = mgr.getSocket(utp_slot) orelse return;
    if (sock.state != .connected) return;

    const peer_slot = findPeerByUtpSlot(self, utp_slot) orelse {
        const at = findFetchByUtpSlot(self, utp_slot) orelse return;
        if (at.fetch.slots[at.slot].state == .connecting) at.fetch.utpConnected(at.slot);
        return;
    };
    const peer = &self.peers[peer_slot];
    if (peer.state != .connecting) return;

    // uTP handshake complete -- connection is established.
    self.endHalfOpen(peer);
    peer.state = .handshake_send;
    self.peer_times[peer_slot].last_activity = self.clock.now();

    log.info("outbound uTP connection established", .{ .address = peer.address });

    if (shouldInitiateUtpMse(self, peer)) {
        startUtpMseInitiator(self, peer_slot) catch {
            self.removePeer(peer_slot);
        };
        return;
    }

    peer_steps.sendOutboundHandshake(self, peer_slot);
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

/// The first `received` bytes of the key are in `handshake_buf`.
pub fn startMseResponder(self: anytype, peer_slot: u16, received: usize) void {
    const peer = &self.peers[peer_slot];
    const mr = self.allocator.create(mse.MseResponderHandshake) catch {
        self.removePeer(peer_slot);
        return;
    };
    mr.* = .initWithLookup(&self.random, &self.mse_req2_to_hash, self.encryption_mode);
    peer.mse_responder = mr;
    executeUtpMseAction(self, peer_slot, mr.start(), false);
    // The key alone is longer than this buffer.
    _ = receiveMseData(self, peer_slot, peer.handshake_buf[0..received]);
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
                const result = mi.result();
                self.allocator.destroy(mi);
                peer.mse_initiator = null;
                peer.installCrypto(self.allocator, result) catch {
                    log.debug("uTP MSE crypto allocation failed, disconnecting", .{ .slot = peer_slot });
                    self.removePeer(peer_slot);
                    return;
                };
                log.info("initiator uTP MSE handshake complete", .{
                    .slot = peer_slot,
                    .method = if (peer.isEncrypted()) "RC4" else "plaintext",
                });
                peer_steps.sendOutboundHandshake(self, peer_slot);
            } else {
                const mr = peer.mse_responder orelse {
                    self.removePeer(peer_slot);
                    return;
                };
                peer.installCrypto(self.allocator, mr.result()) catch {
                    log.debug("uTP MSE crypto allocation failed, disconnecting", .{ .slot = peer_slot });
                    self.removePeer(peer_slot);
                    return;
                };
                if (!peer_steps.rememberMseTorrent(self, peer_slot)) return;
                // The peer may have put its BT handshake inside the MSE handshake.
                const payload = mr.initialPayload();
                @memcpy(peer.handshake_buf[0..payload.len], payload);
                peer.handshake_offset = payload.len;
                self.allocator.destroy(mr);
                peer.mse_responder = null;
                log.info("responder uTP MSE handshake complete", .{
                    .slot = peer_slot,
                    .method = if (peer.isEncrypted()) "RC4" else "plaintext",
                });
                peer.state = .inbound_handshake_recv;
                peer_steps.continueInboundHandshake(self, peer_slot);
            }
        },
        .failed => |err| {
            log.debug("uTP MSE handshake failed", .{ .slot = peer_slot, .reason = @tagName(err) });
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

/// A peer without encryption closes when our MSE handshake comes. Then try again
/// without, as over TCP.
fn peerClosedUtp(self: anytype, peer_slot: u16) void {
    const peer = &self.peers[peer_slot];
    if (peer.state == .connecting) return self.connectFailed(peer_slot);
    const has_no_mse = peer.mode == .outbound and peer.state == .mse_handshake_recv and
        self.encryption_mode == .preferred and !peer.mse_fallback;
    if (!has_no_mse) return self.removePeer(peer_slot);
    peer.mse_rejected = true;
    peer.mse_fallback = true;
    redial(self, peer_slot);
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

        const remote_addr = mgr.getRemoteAddress(utp_slot) orelse continue;
        if (self.ban_list) |bl| if (bl.isBanned(remote_addr)) {
            log.debug("rejected banned inbound uTP peer", .{});
            resetUtpConnection(self, utp_slot);
            continue;
        };

        // Enforce global connection limit
        if (!self.hasRoomForConnection()) {
            log.warn("rejecting inbound uTP connection: global limit reached", .{});
            resetUtpConnection(self, utp_slot);
            continue;
        }

        const peer_slot = self.allocSlot() orelse {
            log.warn("rejecting inbound uTP connection: no peer slots", .{});
            resetUtpConnection(self, utp_slot);
            continue;
        };

        const peer = &self.peers[peer_slot];
        peer.* = Peer{
            .fd = -1, // uTP peers don't have a direct fd
            .state = .inbound_handshake_recv,
            .mode = .inbound,
            .transport = .utp,
            .utp_slot = utp_slot,
            .address = remote_addr,
        };
        self.attachUtpPeerOwner(utp_slot, peer_slot);
        // Without it, a peer that says nothing keeps its slot for ever.
        self.peer_times[peer_slot].last_activity = self.clock.now();
        self.peer_count += 1;
        self.markActivePeer(peer_slot);

        log.info("accepted inbound uTP connection", .{ .address = remote_addr });

        // For uTP peers, data arrives via the UtpSocket ordered byte stream.
        // We don't submit io_uring recv -- data is delivered via deliverUtpData.
        // The peer will receive handshake data through the uTP data channel.
        // For now we just mark the peer as waiting for the handshake.
        peer.handshake_offset = 0;
    }
}

/// Hands the bytes that a uTP socket got in order to the steps that TCP takes, too.
/// When their connection has ended, they are nobody's, and perhaps freed.
fn deliverUtpData(self: anytype, utp_slot: u16, utp_generation: u32, data: []const u8) void {
    const mgr = self.utp_manager orelse return;
    const peer_slot = findPeerByUtpSlot(self, utp_slot) orelse {
        var rest = data;
        while (rest.len > 0 and mgr.generations[utp_slot] == utp_generation) {
            // It may have ended, or moved the connection to another slot.
            const at = findFetchByUtpSlot(self, utp_slot) orelse return;
            const n = at.fetch.utpReceived(at.slot, rest);
            if (n == 0) return;
            rest = rest[n..];
        }
        return;
    };
    const peer = &self.peers[peer_slot];
    const generation = self.slot_generations[peer_slot];
    self.peer_times[peer_slot].last_activity = self.clock.now();

    var rest = data;
    // A message may end the connection, or replace it by a new one.
    while (rest.len > 0 and self.slot_generations[peer_slot] == generation and mgr.generations[utp_slot] == utp_generation) {
        if (peer.state == .mse_handshake_recv or peer.state == .mse_resp_recv) {
            rest = rest[receiveMseData(self, peer_slot, rest)..];
            continue;
        }
        const room = peer_steps.receiveRoom(peer);
        if (room.len == 0) return;
        const n = @min(room.len, rest.len);
        @memcpy(room[0..n], rest[0..n]);
        rest = rest[n..];
        peer_steps.received(self, peer_slot, n);
    }
}

/// Returns how many bytes it took.
fn receiveMseData(self: anytype, peer_slot: u16, data: []const u8) usize {
    const peer = &self.peers[peer_slot];
    const n = @min(data.len, peer.mse_recv_remaining.len);
    if (n == 0) {
        self.removePeer(peer_slot);
        return 0;
    }
    @memcpy(peer.mse_recv_remaining[0..n], data[0..n]);
    peer.mse_recv_remaining = peer.mse_recv_remaining[n..];

    const is_initiator = peer.state == .mse_handshake_recv;
    const action = if (is_initiator) peer.mse_initiator.?.feedRecv(n) else peer.mse_responder.?.feedRecv(n);
    if (is_initiator and peer_steps.redialForNewKey(self, peer_slot)) return n;
    executeUtpMseAction(self, peer_slot, action, is_initiator);
    return n;
}

/// Replaces the connection of an outbound peer during its MSE handshake.
pub fn redial(self: anytype, peer_slot: u16) void {
    const peer = &self.peers[peer_slot];
    std.debug.assert(peer.mode == .outbound);
    std.debug.assert(peer.transport == .utp);
    if (self.draining) return self.removePeer(peer_slot);
    self.allocator.destroy(peer.mse_initiator.?);
    peer.mse_initiator = null;
    peer.clearCrypto(self.allocator);
    peer.mse_recv_remaining = &.{};
    const old_utp_slot = peer.utp_slot.?;
    self.detachUtpPeerOwner(old_utp_slot, peer_slot);
    resetUtpConnection(self, old_utp_slot);
    // Its number may go to another peer.
    peer.utp_slot = null;
    const new_utp_slot = dial(self, peer.address) catch {
        self.removePeer(peer_slot);
        return;
    };
    peer.utp_slot = new_utp_slot;
    self.attachUtpPeerOwner(new_utp_slot, peer_slot);
    peer.state = .connecting;
    self.startHalfOpen(peer);
}

/// Start a connection. Returns its slot.
pub fn dial(self: anytype, address: net.Address) !u16 {
    if (self.proxy != null and self.proxy_udp.relay == null) return error.ProxyUdpNotReady;
    const mgr = self.utp_manager orelse return error.NoUtpManager;
    const connection = try mgr.connect(&self.random, address, self.clock.nowUs32());
    utpSendPacket(self, &connection.syn_packet, address);
    return connection.slot;
}

/// Send bytes of a connection that has no peer.
pub fn sendBytes(self: anytype, utp_slot: u16, data: []const u8) !void {
    const mgr = self.utp_manager orelse return error.NoUtpManager;
    const sock = mgr.getSocket(utp_slot) orelse return error.NoSocket;
    _ = try sock.queueSendBytes(data);
    // The data is in the stream now. What cannot be sent yet follows later.
    flushUtpPendingData(self, utp_slot) catch |err| {
        log.debug("uTP flush failed", .{ .utp_slot = utp_slot, .reason = err });
    };
}

/// Send data over a uTP connection (wraps it in uTP DATA packets).
/// Stores the packet in the outbound buffer for retransmission.
pub fn utpSendData(self: anytype, peer_slot: u16, data: []const u8) !void {
    return utpSendParts(self, peer_slot, &.{data});
}

fn utpSendParts(self: anytype, peer_slot: u16, parts: []const []const u8) !void {
    const peer = &self.peers[peer_slot];
    const utp_slot = peer.utp_slot orelse return error.NotUtpPeer;
    const mgr = self.utp_manager orelse return error.NoUtpManager;
    const sock = mgr.getSocket(utp_slot) orelse return error.NoSocket;

    // Encrypted last, because a message that is encrypted must also be sent.
    const queued = try sock.queueSendParts(parts);
    peer.encryptBuf(queued);
    // The data is in the stream now. What cannot be sent yet follows later.
    flushUtpPendingData(self, utp_slot) catch |err| {
        log.debug("uTP flush failed", .{ .slot = peer_slot, .reason = err });
    };
}

fn flushUtpPendingData(self: anytype, utp_slot: u16) !void {
    const mgr = self.utp_manager orelse return error.NoUtpManager;
    const remote = mgr.getRemoteAddress(utp_slot) orelse return error.NoRemoteAddress;
    const sock = mgr.getSocket(utp_slot) orelse return error.NoSocket;

    while (sock.hasPendingSend()) {
        const now_us = self.clock.nowUs32();
        const pending = sock.pendingSendSlice();
        // A closed window leaves the tail in the queue until the next ACK.
        const packet = sock.prepareDataPacket(pending.len, now_us) orelse return;
        const hdr_bytes = packet.header;
        const chunk_len = packet.payload_len;
        const pkt_seq_nr = std.mem.readInt(u16, hdr_bytes[16..18], .big);

        const handle = try sock.bufferData(pkt_seq_nr, &hdr_bytes, pending[0..chunk_len], chunk_len, now_us);
        sendPacket(self, handle.bytes(), remote, handle);
        sock.consumePendingSend(chunk_len);
    }
}

/// Send a framed peer wire message over uTP.
pub fn utpSendMessage(self: anytype, peer_slot: u16, id: u8, payload: []const u8) !void {
    const msg_len = @as(u32, @intCast(1 + payload.len));
    var header: [5]u8 = undefined;
    std.mem.writeInt(u32, header[0..4], msg_len, .big);
    header[4] = id;

    try utpSendParts(self, peer_slot, &.{ &header, payload });
}

/// Copy a PIECE directly from the shared read buffer to the socket queue.
pub fn utpSendPiece(self: anytype, peer_slot: u16, piece: u32, offset: u32, block: []const u8) !void {
    var header: [13]u8 = undefined;
    std.mem.writeInt(u32, header[0..4], @intCast(9 + block.len), .big);
    header[4] = 7;
    std.mem.writeInt(u32, header[5..9], piece, .big);
    std.mem.writeInt(u32, header[9..13], offset, .big);
    try utpSendParts(self, peer_slot, &.{ &header, block });
}

/// Find the peer slot associated with a uTP connection slot.
///
/// The owner index maps each connection slot to its peer in O(1). Both
/// generations are checked so an entry from a reused peer slot or uTP slot is
/// never followed. A connection that just closed has already moved its uTP
/// generation to the next value; it is matched only while the slot is inactive
/// (`freeSlot` increments the generation before `handleDatagram` sees
/// `result.closed`).
pub fn findPeerByUtpSlot(self: anytype, utp_slot: u16) ?u16 {
    const owners = &self.utp_peer_owners;
    if (utp_slot >= owners.len) return null;
    const owner = owners[utp_slot];
    if (!owner.occupied) return null;
    if (owner.peer_slot >= self.peer_initialized) return null;
    if (self.slot_generations[owner.peer_slot] != owner.peer_generation) return null;
    if (self.utp_manager) |mgr| {
        const generation = mgr.generations[utp_slot];
        if (generation != owner.utp_generation) {
            const just_closed = generation == owner.utp_generation +% 1 and !mgr.slot_active[utp_slot];
            if (!just_closed) return null;
        }
    }
    const peer = &self.peers[owner.peer_slot];
    if (peer.state == .free or peer.state == .disconnecting) return null;
    if (peer.transport != .utp or peer.utp_slot == null or peer.utp_slot.? != utp_slot) return null;
    return owner.peer_slot;
}

/// The metadata fetch that has a uTP connection. No peer has it then.
pub fn findFetchByUtpSlot(self: anytype, utp_slot: u16) ?struct { fetch: *@TypeOf(self.*).AsyncMetadataFetch, slot: u8 } {
    for (self.metadata_fetches.items) |fetch| {
        if (fetch.slotOfUtp(utp_slot)) |slot| return .{ .fetch = fetch, .slot = slot };
    }
    return null;
}

fn failUnconfirmedUtpConnect(self: anytype, utp_slot: u16) void {
    const peer_slot = findPeerByUtpSlot(self, utp_slot) orelse {
        if (findFetchByUtpSlot(self, utp_slot)) |at| return at.fetch.utpEnded(at.slot);
        resetUtpConnection(self, utp_slot);
        return;
    };

    log.debug("uTP connect timed out", .{ .address = self.peers[peer_slot].address });
    self.connectFailed(peer_slot);
}

/// Process uTP timeouts for all active connections. Retransmits packets
/// that have timed out and closes connections that have backed off too much.
pub fn utpTick(self: anytype) void {
    const mgr = self.utp_manager orelse return;
    const now_us = self.clock.nowUs32();

    var connect_timeout_buf: [utp_mgr.max_connections]u16 = undefined;
    const connect_timeout_count = mgr.checkUnconfirmedConnectTimeouts(now_us, &connect_timeout_buf);
    for (connect_timeout_buf[0..connect_timeout_count]) |utp_slot| {
        // The end of one may have ended another, and a new one may have its slot.
        const sock = mgr.getSocket(utp_slot) orelse continue;
        if (!sock.unconfirmedConnectTimedOut(now_us)) continue;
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

        log.debug("uTP connection ended after unanswered packet", .{ .address = sock.remote_addr, .packet = sock.out_seq_start });
        if (findFetchByUtpSlot(self, utp_slot)) |at| {
            at.fetch.utpEnded(at.slot);
            continue;
        }
        // Find the peer before resetting: reset frees the socket and advances
        // its generation.
        const peer_slot = findPeerByUtpSlot(self, utp_slot);
        resetUtpConnection(self, utp_slot);
        // Remove the associated peer.
        if (peer_slot) |slot| {
            if (self.peers[slot].state == .connecting) self.connectFailed(slot) else self.removePeer(slot);
        }
    }

    // Collect and retransmit packets marked for resend.
    var retransmit_buf: [32]utp_mgr.RetransmitResult = undefined;
    while (true) {
        const retransmit_count = mgr.collectRetransmits(now_us, &retransmit_buf);
        if (retransmit_count == 0) break;
        for (retransmit_buf[0..retransmit_count]) |entry| {
            sendPacket(self, entry.data, entry.remote, entry.handle);
        }
    }

    // Mostly an ACK makes space and sends what waits. But a closed window needs a
    // probe, and the packet pool may have been empty.
    for (&mgr.connections, 0..) |maybe_sock, i| {
        const sock = maybe_sock orelse continue;
        if (!sock.hasPendingSend()) continue;
        flushUtpPendingData(self, @intCast(i)) catch |err| {
            log.debug("uTP flush failed", .{ .utp_slot = i, .reason = err });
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

    const utp_slot = try connectTestUtp(&el);
    const slot: u16 = 0;
    const peer = &el.peers[slot];
    peer.* = Peer{
        .fd = -1,
        .state = .handshake_recv,
        .mode = .outbound,
        .transport = .utp,
        .torrent_id = torrent_id,
        .utp_slot = utp_slot,
    };
    el.attachUtpPeerOwner(utp_slot, slot);
    el.peer_count = 1;
    el.markActivePeer(slot);
    el.attachPeerToTorrent(torrent_id, slot);

    var handshake = pw.serializeHandshake(info_hash, peer_id);
    handshake[1] = 'X';
    deliverUtpData(&el, utp_slot, 0, &handshake);

    try std.testing.expectEqual(event_loop_mod.PeerState.free, el.peers[slot].state);
}

/// A connection of which no packet leaves, in a slot that no other had.
fn connectTestUtp(el: anytype) !u16 {
    const manager = try el.allocator.create(utp_mgr.UtpManager); // owned by the event loop
    manager.* = .init(el.allocator);
    el.utp_manager = manager;
    return (try manager.connect(&el.random, .initIp4(.{ 10, 0, 0, 1 }, 1000), 0)).slot;
}

test "bytes of a uTP connection that has ended do not reach the next one in its slot" {
    const seeder = try TestSeeder.create();
    defer seeder.destroy();
    const el = &seeder.el;
    receiveTestPacket(el, TestClient.remote, .st_syn, 100, 1, 0, "");
    const utp_slot = el.peers[0].utp_slot.?;
    const generation = el.utp_manager.?.generations[utp_slot];
    el.removePeer(0);
    receiveTestPacket(el, TestClient.remote, .st_syn, 200, 1, 0, "");
    try std.testing.expectEqual(utp_slot, el.peers[0].utp_slot.?);

    const hello = pw.serializeHandshake(seeder.session.metainfo.info_hash, @splat('q'));
    deliverUtpData(el, utp_slot, generation, &hello);
    try std.testing.expectEqual(0, el.peers[0].handshake_offset);
    try std.testing.expectEqual(0, el.peerCountForTorrent(seeder.torrent_id));
    deliverUtpData(el, utp_slot, generation + 1, &hello);
    try std.testing.expectEqual(1, el.peerCountForTorrent(seeder.torrent_id));
}

test "uTP reorder delivery stops via generation guard after socket close" {
    const seeder = try TestSeeder.create();
    defer seeder.destroy();
    const el = &seeder.el;
    // Let the invalid plaintext prefix reach the handshake validator.
    el.encryption_mode = .disabled;
    receiveTestPacket(el, TestClient.remote, .st_syn, 100, 1, 0, "");
    try std.testing.expectEqual(1, el.peer_count);
    const utp_slot = el.peers[0].utp_slot.?;
    const mgr = el.utp_manager.?;
    const generation = mgr.generations[utp_slot];

    var hello = pw.serializeHandshake(seeder.session.metainfo.info_hash, @splat('q'));
    hello[1] = 'X';

    // Buffer seq 4 and seq 3 behind the gap at seq 2. Delivering seq 3 will
    // complete the invalid 68-byte handshake and remove the peer + socket.
    receiveTestPacket(el, TestClient.remote, .st_data, 101, 4, 0, "never-deliver");
    receiveTestPacket(el, TestClient.remote, .st_data, 101, 3, 0, hello[10..]);
    try std.testing.expectEqual(generation, mgr.generations[utp_slot]);
    try std.testing.expectEqual(@as(u16, 2), mgr.getSocket(utp_slot).?.reorder.?.reorder_count);
    try std.testing.expect(mgr.getSocket(utp_slot) != null);

    // seq 2 fills the gap: the handler delivers hello[0..10], then hello[10..]
    // removes the peer and frees the socket's ReorderState. The generation
    // guard must stop the loop before reading seq 4's freed slice.
    receiveTestPacket(el, TestClient.remote, .st_data, 101, 2, 0, hello[0..10]);

    try std.testing.expectEqual(0, el.peer_count);
    try std.testing.expect(mgr.getSocket(utp_slot) == null);
    try std.testing.expect(mgr.generations[utp_slot] != generation);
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
        el.utp_send_queue.len = 0;
        receiveTestPacket(el, remote, .st_syn, id, 1, 0, "");
        receiveTestPacket(el, remote, .st_data, id + 1, 2, 0, &pw.serializeHandshake(seeder.session.metainfo.info_hash, @splat('q')));
        try std.testing.expectEqual(1, el.peer_count);
        try std.testing.expectEqual(1, el.peerCountForTorrent(seeder.torrent_id));
        var sent: std.ArrayList(u8) = .empty;
        defer sent.deinit(allocator);
        var data_iter = el.utp_send_queue.iterator();
        while (data_iter.nextPtr()) |packet| try sent.appendSlice(allocator, packet.data[utp_mod.Header.size..packet.len]);
        try std.testing.expect(std.mem.find(u8, sent.items, "13:metadata_sizei71e") != null);
        try std.testing.expect(std.mem.find(u8, sent.items, "\x00\x00\x00\x02\x05\x80") != null);
        const end: utp_mod.PacketType = if (i == 0) .st_fin else .st_reset;
        receiveTestPacket(el, remote, end, id + 1, 3, 0, "");
        try std.testing.expectEqual(0, el.peer_count);
    }
}

test "a uTP peer is shown one piece after the other while we super-seed" {
    const seeder = try TestSeeder.create();
    defer seeder.destroy();
    const el = &seeder.el;
    try el.enableSuperSeed(seeder.torrent_id);
    receiveTestPacket(el, TestClient.remote, .st_syn, 100, 1, 0, "");
    receiveTestPacket(el, TestClient.remote, .st_data, 101, 2, 0, &pw.serializeHandshake(seeder.session.metainfo.info_hash, @splat('q')));
    var sent: std.ArrayList(u8) = .empty;
    defer sent.deinit(std.testing.allocator);
    var packet_iter = el.utp_send_queue.iterator();
    while (packet_iter.nextPtr()) |packet| try sent.appendSlice(std.testing.allocator, packet.data[utp_mod.Header.size..packet.len]);
    // The only piece, then the unchoke.
    try std.testing.expect(std.mem.endsWith(u8, sent.items, "\x00\x00\x00\x05\x04\x00\x00\x00\x00" ++ "\x00\x00\x00\x01\x01"));
    try std.testing.expectEqual(null, std.mem.find(u8, sent.items, "\x00\x00\x00\x02\x05\x80"));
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
        errdefer printReport("case: {any}\n", .{case});
        const seeder = try TestSeeder.create();
        defer seeder.destroy();
        seeder.el.encryption_mode = case.mode;
        var client: TestClient = .{ .el = &seeder.el };
        receiveTestPacket(client.el, TestClient.remote, .st_syn, 100, 1, 0, "");
        const info_hash = seeder.session.metainfo.info_hash;

        var crypto: mse.PeerCrypto = .plaintext;
        if (case.encrypted) {
            // Seed 90 is pinned so the very first DH public key starts with
            // 0x13 (pw.protocol_length), which looks like a plaintext
            // BitTorrent handshake and exercises the full 20-byte check.
            var random: Random = .simRandom(if (case.like_plaintext) 90 else 1);
            var handshake: mse.MseInitiatorHandshake = .init(&random, info_hash, .forced);
            if (case.like_plaintext) try std.testing.expectEqual(pw.protocol_length, handshake.public_key[0]);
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

test "a uTP peer that encrypts for one torrent cannot join another" {
    const Random = @import("../runtime/random.zig").Random;
    const v1: [20]u8 = @splat(0xb1);
    const v2: [20]u8 = @splat(0xb2);
    for ([_]struct { key: ?[20]u8, named: ?[20]u8, joins: bool }{
        .{ .key = null, .named = v1, .joins = false },
        .{ .key = v2, .named = null, .joins = false },
        .{ .key = v1, .named = v2, .joins = true },
        .{ .key = v2, .named = v1, .joins = true },
    }) |case| {
        errdefer printReport("case: {any}\n", .{case});
        const seeder = try TestSeeder.create();
        defer seeder.destroy();
        const el = &seeder.el;
        el.encryption_mode = .forced;
        const own = seeder.session.metainfo.info_hash;
        const hybrid = try el.addTorrentContext(.{ .shared_fds = &.{}, .info_hash = v1, .info_hash_v2 = v2, .peer_id = @splat('p') });
        var client: TestClient = .{ .el = el };
        receiveTestPacket(el, TestClient.remote, .st_syn, 100, 1, 0, "");

        var random: Random = .simRandom(1);
        var handshake: mse.MseInitiatorHandshake = .init(&random, case.key orelse own, .forced);
        var crypto = next: switch (handshake.start()) {
            .send => |bytes| {
                client.send(bytes);
                continue :next handshake.feedSend();
            },
            .recv => |buf| {
                try client.receive(buf);
                continue :next handshake.feedRecv(buf.len);
            },
            .complete => handshake.result(),
            .failed => return error.MseFailed,
        };
        var hello = pw.serializeHandshake(case.named orelse own, @splat('q'));
        crypto.encryptBuf(&hello);
        client.send(&hello);
        try std.testing.expectEqual(@intFromBool(case.joins), el.peer_count);
        try std.testing.expectEqual(@intFromBool(case.joins), el.peerCountForTorrent(hybrid));
        try std.testing.expectEqual(0, el.peerCountForTorrent(seeder.torrent_id));
        if (case.joins) el.removePeer(0);
        try std.testing.expectEqual(0, el.peerCountForTorrent(hybrid));
    }
}

test "a uTP peer that asks for metadata and reads no answer is dropped" {
    const seeder = try TestSeeder.create();
    defer seeder.destroy();
    const el = &seeder.el;
    var client: TestClient = .{ .el = el };
    receiveTestPacket(el, TestClient.remote, .st_syn, 100, 1, 0, "");
    client.send(&pw.serializeHandshake(seeder.session.metainfo.info_hash, @splat('q')));
    el.peers[0].extension_ids = .{ .ut_metadata = 3 };
    const socket = el.utp_manager.?.getSocket(el.peers[0].utp_slot.?).?;
    const ask = "\x00\x00\x00\x1b\x14\x01d8:msg_typei0e5:piecei0ee";

    // The window of the peer takes only a small part of these.
    const unread = try std.testing.allocator.alloc(u8, 10 * 1024 * 1024);
    defer std.testing.allocator.free(unread);
    @memset(unread, 0);
    for ([_]bool{ true, false }) |is_answered| {
        _ = try socket.queueSendBytes(unread);
        client.send(ask);
        try std.testing.expectEqual(@intFromBool(is_answered), el.peer_count);
        // The end of the info dictionary.
        if (is_answered) try std.testing.expect(std.mem.endsWith(u8, socket.pendingSendSlice(), "hhhe"));
    }
}

test "a uTP peer that would hang up because of the key is dialed again, once" {
    const seeder = try TestSeeder.create();
    defer seeder.destroy();
    const el = &seeder.el;
    el.encryption_mode = .forced;
    const slot = try el.addUtpPeer(TestClient.remote, seeder.torrent_id);
    var dials: usize = 0;
    var last: u16 = 0;
    for (0..3) |_| {
        var packet_iter = el.utp_send_queue.iterator();
        while (packet_iter.nextPtr()) |packet| {
            const syn = utp_mod.Header.decode(packet.data[0..packet.len]).?;
            if (syn.packet_type != .st_syn) continue;
            dials += 1;
            last = syn.connection_id;
            el.utp_send_queue.len = 0;
            receiveTestPacket(el, TestClient.remote, .st_state, last, 7, syn.seq_nr, "");
            const key = el.peers[slot].mse_initiator.?.public_key;
            receiveTestPacket(el, TestClient.remote, .st_data, last, 7, syn.seq_nr, &keyForShortSecret(key));
            break;
        }
    }
    try std.testing.expectEqual(2, dials);
    try std.testing.expectEqual(1, el.peer_count);
    try std.testing.expectEqual(1, el.utp_manager.?.connectionCount());
    // It goes on with the second connection.
    try std.testing.expectEqual(.mse_handshake_recv, el.peers[slot].state);
}

test "a uTP peer that would hang up because of the key is asked again for metadata" {
    const seeder = try TestSeeder.create();
    defer seeder.destroy();
    const el = &seeder.el;
    el.encryption_mode = .forced;
    el.transport_disposition = .utp_only;
    try el.startMetadataFetch(@splat('i'), null, @splat('p'), 1, false, &.{TestClient.remote}, null, null);
    const slot = &el.metadata_fetches.items[0].slots[0];
    var dials: usize = 0;
    while (el.utp_send_queue.len > 0 and dials < 5) : (dials += 1) {
        const syn = utp_mod.Header.decode(el.utp_send_queue.back().?.data[0..utp_mod.Header.size]).?;
        try std.testing.expectEqual(.st_syn, syn.packet_type);
        el.utp_send_queue.len = 0;
        receiveTestPacket(el, TestClient.remote, .st_state, syn.connection_id, 7, syn.seq_nr, "");
        const key = keyForShortSecret(slot.mse_handshake.?.public_key);
        el.utp_send_queue.len = 0;
        // The rest of the key came first, so it waits when the key ends the connection.
        receiveTestPacket(el, TestClient.remote, .st_data, syn.connection_id, 8, syn.seq_nr, key[50..]);
        receiveTestPacket(el, TestClient.remote, .st_data, syn.connection_id, 9, syn.seq_nr, "more");
        el.utp_send_queue.len = 0;
        receiveTestPacket(el, TestClient.remote, .st_data, syn.connection_id, 7, syn.seq_nr, key[0..50]);
        if (slot.state != .connecting) break;
    }
    // It goes on with the second connection.
    try std.testing.expectEqual(1, dials);
    try std.testing.expectEqual(.utp, slot.transport);
    try std.testing.expectEqual(.mse_handshake, slot.state);
    try std.testing.expectEqual(1, el.utp_manager.?.connectionCount());
}

/// A public key for a shared secret with a zero byte in front.
fn keyForShortSecret(other_public: [mse.dh_key_size]u8) [mse.dh_key_size]u8 {
    const prime: mse.U768 = .fromBytes(mse.dh_prime_bytes);
    const other: mse.U768 = .fromBytes(other_public);
    // The private key is 1, 2, 3 and so on.
    var public: mse.U768 = .fromU64(2);
    var secret = other;
    while (secret.toBytes()[0] != 0) {
        public = mse.U768.mulMod(public, .fromU64(2), prime);
        secret = mse.U768.mulMod(secret, other, prime);
    }
    return public.toBytes();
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
        var packet_iter = self.el.utp_send_queue.iterator();
        while (packet_iter.nextPtr()) |packet| {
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
    el.utp_send_queue.len = 0;
    el.draining = true;
    receiveTestPacket(&el, remote, .st_syn, 300, 1, 0, "");
    try std.testing.expectEqual(0, el.peer_count);
    try expectQueuedResets(&el, &.{300});
}

fn expectQueuedResets(el: anytype, ids: []const u16) !void {
    var count: usize = 0;
    var packet_iter = el.utp_send_queue.iterator();
    while (packet_iter.nextPtr()) |packet| {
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

    const utp_slot = try connectTestUtp(&el);
    const slot: u16 = 0;
    const peer = &el.peers[slot];
    peer.* = Peer{
        .fd = -1,
        .state = .active_recv_header,
        .mode = .outbound,
        .transport = .utp,
        .torrent_id = torrent_id,
        .utp_slot = utp_slot,
    };
    el.attachUtpPeerOwner(utp_slot, slot);
    el.peer_count = 1;
    el.markActivePeer(slot);
    el.attachPeerToTorrent(torrent_id, slot);

    const invalid_bitfield_frame = [_]u8{ 0, 0, 0, 2, 5, 0x80 };
    deliverUtpData(&el, utp_slot, 0, &invalid_bitfield_frame);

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

test "uTP packet queue keeps the head on backpressure and replaces state per connection" {
    const seeder = try TestSeeder.create();
    defer seeder.destroy();
    const el = &seeder.el;
    const remote = TestClient.remote;
    var packet: [utp_mod.Header.size]u8 = @splat(0);
    packet[0] = utp_mod.version; // DATA
    for (0..16) |i| {
        packet[3] = @intCast(i);
        queueUtpPacket(el, &packet, remote);
    }
    const queue = &el.utp_send_queue;
    for (0..8) |_| _ = queue.popFront();
    packet[0] |= @as(u8, @backingInt(utp_mod.PacketType.st_state)) << 4;
    for ([_]u8{ 1, 2, 1 }, 0..) |id, i| {
        packet[3] = id;
        packet[4] = @intCast(i);
        queueUtpPacket(el, &packet, remote);
    }
    utpDrainSendQueue(el);
    try std.testing.expectEqual(10, queue.len);
    try std.testing.expectEqual(2, queue.popFront().?.data[3]);
    const state = queue.popFront().?;
    try std.testing.expectEqual(1, state.data[3]);
    try std.testing.expectEqual(2, state.data[4]);
    for (8..16) |i| try std.testing.expectEqual(i, queue.popFront().?.data[3]);
}

test "uTP retains a detached listener until its last packet completion" {
    const seeder = try TestSeeder.create();
    defer seeder.destroy();
    const el = &seeder.el;
    const manager = el.utp_manager.?;
    for (&el.utp_send_slots) |*slot| slot.active = false;
    const packet = try manager.packet_pool.alloc(48);
    @memset(packet.bytes(), 42);
    try submitPacket(el, packet.bytes(), .{ .ip = TestClient.remote }, packet);
    const slot = &el.utp_send_slots[0];
    try std.testing.expect(slot.active);
    try std.testing.expectEqual(@intFromPtr(packet.buf.ptr), @intFromPtr(slot.iov[0].base));
    try std.testing.expectEqual(2, manager.owners);
    manager.packet_pool.free(packet);
    el.stopUtpListener();
    try std.testing.expectEqual(null, el.utp_manager);
    try std.testing.expectEqual(1, manager.owners);
    try std.testing.expectEqual(packet.capacity, manager.packet_pool.stats().used_bytes);
    while (el.utp_send_inflight != 0) try el.io.tick(1);
    try std.testing.expectEqual(null, slot.manager);
    try std.testing.expect(!slot.active);
}

test "uTP send slot exhaustion queues a copy independent of the retransmit window" {
    const seeder = try TestSeeder.create();
    defer seeder.destroy();
    const el = &seeder.el;
    const manager = el.utp_manager.?;
    // TestSeeder starts with every UDP send slot occupied.
    const packet = try manager.packet_pool.alloc(48);
    @memset(packet.bytes(), 42);
    sendPacket(el, packet.bytes(), TestClient.remote, packet);
    try std.testing.expectEqual(1, manager.owners);
    try std.testing.expect(!manager.packet_pool.isShared(packet));
    manager.packet_pool.free(packet);
    try std.testing.expectEqual(0, manager.packet_pool.stats().used_bytes);

    const replacement = try manager.packet_pool.alloc(48);
    defer manager.packet_pool.free(replacement);
    @memset(replacement.bytes(), 0);
    try std.testing.expectEqual(1, el.utp_send_queue.len);
    const queued = el.utp_send_queue.frontPtr().?;
    try std.testing.expectEqual(48, queued.len);
    try std.testing.expect(std.mem.allEqual(u8, queued.data[0..queued.len], 42));
}

test "canceling an old uTP send releases only the original listener" {
    const seeder = try TestSeeder.create();
    defer seeder.destroy();
    const el = &seeder.el;
    el.io.config.hostility = .none;
    for (&el.utp_send_slots) |*slot| slot.active = false;
    const old = el.utp_manager.?;
    const packet = try old.packet_pool.alloc(48);
    @memset(packet.bytes(), 42);
    try submitPacket(el, packet.bytes(), .{ .ip = TestClient.remote }, packet);
    old.packet_pool.free(packet);

    // Replace the manager before the old descriptor's cancellation completes.
    const new = try std.testing.allocator.create(utp_mgr.UtpManager);
    new.* = .init(std.testing.allocator);
    el.utp_manager = new;
    old.release();
    const replacement = try new.packet_pool.alloc(48);
    defer new.packet_pool.free(replacement);
    const slot = &el.utp_send_slots[0];
    var cancel: io_interface.Completion = .{};
    var canceled = false;
    try el.io.cancel(.{ .target = &slot.completion }, &cancel, &canceled, struct {
        fn done(ud: ?*anyopaque, _: *io_interface.Completion, result: io_interface.Result) io_interface.CallbackAction {
            const ok: *bool = @ptrCast(@alignCast(ud.?));
            if (result.cancel) |_| {
                ok.* = true;
            } else |_| {}
            return .disarm;
        }
    }.done);
    try el.io.tick(0);
    try std.testing.expect(canceled);
    try std.testing.expectEqual(0, el.utp_send_inflight);
    try std.testing.expectEqual(null, slot.manager);
    try std.testing.expectEqual(1, new.owners);
    try std.testing.expectEqual(replacement.capacity, new.packet_pool.stats().used_bytes);
}

test "a uTP block that is in the stream is not sent again when the next one fails" {
    const seed_handler = @import("seed_handler.zig");
    const allocator = std.testing.allocator;
    const seeder = try TestSeeder.create();
    defer seeder.destroy();
    const el = &seeder.el;
    receiveTestPacket(el, TestClient.remote, .st_syn, 100, 1, 0, "");
    const sock = el.utp_manager.?.getSocket(el.peers[0].utp_slot.?).?;
    sock.peer_wnd_size = 0;

    // The stream has room for the small block twice, but never for the other.
    const small = 100;
    const large = 16 * 1024;
    try sock.pending_send.ensureTotalCapacityPrecise(allocator, 2 * (13 + small));
    const piece = try el.createPieceBuffer(small + large);
    defer el.releasePieceBuffer(piece);
    @memset(piece.buf, 'x');
    try seed_handler.queuePieceBlockResponse(el, 0, 0, 0, small, piece);
    try seed_handler.queuePieceBlockResponse(el, 0, 0, small, large, piece);
    var no_memory = std.testing.FailingAllocator.init(allocator, .{ .fail_index = 0, .resize_fail_index = 0 });
    sock.allocator = no_memory.allocator();
    defer sock.allocator = allocator;
    seed_handler.flushQueuedResponses(el);
    try std.testing.expect(no_memory.has_induced_failure);
    try std.testing.expectEqual(13 + small, sock.pendingSendSlice().len);
    try std.testing.expectEqual(small, el.peers[0].bytes_uploaded_to);
}

test "uTP owner index finds a peer in a high peer slot" {
    const event_loop_mod = @import("event_loop.zig");
    const SimIO = @import("sim_io.zig").SimIO;
    const EL = event_loop_mod.EventLoopOf(SimIO);
    const sim_io = try SimIO.init(std.testing.allocator, .{ .seed = 0x5255 });
    var el = try EL.initBareWithIOCapacity(std.testing.allocator, sim_io, 0, 3001);
    defer el.deinit();

    const utp_slot = try connectTestUtp(&el);
    const peer_slot: u16 = 3000;
    el.peers[peer_slot] = Peer{
        .fd = -1,
        .state = .handshake_recv,
        .mode = .outbound,
        .transport = .utp,
        .utp_slot = utp_slot,
    };
    el.peer_count = 1;
    el.attachUtpPeerOwner(utp_slot, peer_slot);
    try std.testing.expectEqual(@as(?u16, peer_slot), findPeerByUtpSlot(&el, utp_slot));
    try std.testing.expectEqual(@as(u16, peer_slot), el.utp_peer_owners[utp_slot].peer_slot);

    // The index, not the peer's fields, is the lookup path.
    el.detachUtpPeerOwner(utp_slot, peer_slot);
    try std.testing.expectEqual(@as(?u16, null), findPeerByUtpSlot(&el, utp_slot));
}

test "a remote uTP FIN or RESET finds its peer after the socket generation advances" {
    const event_loop_mod = @import("event_loop.zig");
    for ([_]utp_mod.PacketType{ .st_fin, .st_reset }) |ending| {
        const seeder = try TestSeeder.create();
        defer seeder.destroy();
        const el = &seeder.el;
        const remote_b = net.Address.initIp4(.{ 10, 0, 0, 2 }, 2000);
        receiveTestPacket(el, TestClient.remote, .st_syn, 100, 1, 0, "");
        receiveTestPacket(el, remote_b, .st_syn, 200, 1, 0, "");
        try std.testing.expectEqual(2, el.peer_count);
        const slot0 = el.peers[0].utp_slot.?;
        const slot1 = el.peers[1].utp_slot.?;
        try std.testing.expect(slot0 != slot1);
        const mgr = el.utp_manager.?;
        const generation = mgr.generations[slot1];

        // Closing the second connection advances its generation before the
        // handler sees the closed result, yet the owner must still be found.
        receiveTestPacket(el, remote_b, ending, 201, 2, 0, "");
        try std.testing.expectEqual(generation +% 1, mgr.generations[slot1]);
        try std.testing.expect(mgr.getSocket(slot1) == null);
        try std.testing.expectEqual(@as(u16, 1), el.peer_count);
        try std.testing.expectEqual(event_loop_mod.PeerState.free, el.peers[1].state);
        try std.testing.expectEqual(event_loop_mod.PeerState.inbound_handshake_recv, el.peers[0].state);
        try std.testing.expect(!el.utp_peer_owners[slot1].occupied);
        try std.testing.expectEqual(@as(?u16, 0), findPeerByUtpSlot(el, slot0));
    }
}

test "detaching an old uTP peer owner keeps the new owner of a reused slot" {
    const event_loop_mod = @import("event_loop.zig");
    const SimIO = @import("sim_io.zig").SimIO;
    const EL = event_loop_mod.EventLoopOf(SimIO);
    const sim_io = try SimIO.init(std.testing.allocator, .{ .seed = 0x5253 });
    var el = try EL.initBareWithIOCapacity(std.testing.allocator, sim_io, 0, 4);
    defer el.deinit();

    const utp_slot = try connectTestUtp(&el);
    el.peers[1] = Peer{
        .fd = -1,
        .state = .inbound_handshake_recv,
        .mode = .inbound,
        .transport = .utp,
        .utp_slot = utp_slot,
    };
    el.attachUtpPeerOwner(utp_slot, 0);
    el.attachUtpPeerOwner(utp_slot, 1);
    // The old peer finishes tearing down after peer slot 1 took the uTP slot.
    el.detachUtpPeerOwner(utp_slot, 0);
    try std.testing.expect(el.utp_peer_owners[utp_slot].occupied);
    try std.testing.expectEqual(@as(u16, 1), el.utp_peer_owners[utp_slot].peer_slot);
    try std.testing.expectEqual(@as(?u16, 1), findPeerByUtpSlot(&el, utp_slot));
}

test "uTP redial moves the owner entry to the new connection generation" {
    const event_loop_mod = @import("event_loop.zig");
    const SimIO = @import("sim_io.zig").SimIO;
    const EL = event_loop_mod.EventLoopOf(SimIO);
    const Random = @import("../runtime/random.zig").Random;
    const allocator = std.testing.allocator;
    const sim_io = try SimIO.init(allocator, .{ .seed = 0x5254 });
    var el = try EL.initBareWithIOCapacity(allocator, sim_io, 0, 4);
    defer el.deinit();

    const manager = try allocator.create(utp_mgr.UtpManager); // owned by the event loop
    manager.* = .init(allocator);
    el.utp_manager = manager;
    el.random = .simRandom(3);
    const remote = net.Address.initIp4(.{ 10, 0, 0, 1 }, 1000);
    const old_slot = (try manager.connect(&el.random, remote, 0)).slot;
    const old_generation = manager.generations[old_slot];
    const peer_slot: u16 = 0;
    el.peers[peer_slot] = Peer{
        .fd = -1,
        .state = .mse_handshake_recv,
        .mode = .outbound,
        .transport = .utp,
        .utp_slot = old_slot,
        .address = remote,
    };
    el.peer_count = 1;
    el.attachUtpPeerOwner(old_slot, peer_slot);
    var random: Random = .simRandom(7);
    const mi = try allocator.create(mse.MseInitiatorHandshake);
    mi.* = .init(&random, @splat(1), .forced);
    el.peers[peer_slot].mse_initiator = mi;

    redial(&el, peer_slot);

    const new_slot = el.peers[peer_slot].utp_slot.?;
    const new_generation = manager.generations[new_slot];
    try std.testing.expect(new_generation != old_generation);
    try std.testing.expectEqual(@as(?u16, peer_slot), findPeerByUtpSlot(&el, new_slot));
    const owner = el.utp_peer_owners[new_slot];
    try std.testing.expect(owner.occupied);
    try std.testing.expectEqual(peer_slot, owner.peer_slot);
    try std.testing.expectEqual(new_generation, owner.utp_generation);
    try std.testing.expectEqual(el.slot_generations[peer_slot], owner.peer_generation);
}

test "a uTP encrypted stream keeps independent tx and rx ciphers across fragments" {
    const Random = @import("../runtime/random.zig").Random;
    const allocator = std.testing.allocator;
    const seeder = try TestSeeder.create();
    defer seeder.destroy();
    const el = &seeder.el;
    el.encryption_mode = .forced;
    var client: TestClient = .{ .el = el };
    receiveTestPacket(el, TestClient.remote, .st_syn, 100, 1, 0, "");
    const info_hash = seeder.session.metainfo.info_hash;

    var random = Random.simRandom(5);
    var handshake = mse.MseInitiatorHandshake.init(&random, info_hash, .forced);
    var crypto: mse.PeerCrypto = undefined;
    next: switch (handshake.start()) {
        .send => |bytes| {
            var rest = bytes;
            while (rest.len > 0) {
                const n = @min(rest.len, 3);
                client.send(rest[0..n]);
                rest = rest[n..];
            }
            continue :next handshake.feedSend();
        },
        .recv => |buf| {
            try client.receive(buf);
            continue :next handshake.feedRecv(buf.len);
        },
        .complete => crypto = handshake.result(),
        .failed => return error.MseFailed,
    }

    var hello = pw.serializeHandshake(info_hash, @splat('q'));
    crypto.encryptBuf(&hello);
    client.send(hello[0..17]);
    client.send(hello[17..]);
    try std.testing.expectEqual(1, seeder.el.peerCountForTorrent(seeder.torrent_id));

    var reply: [68]u8 = undefined;
    try client.receive(&reply);
    crypto.decryptBuf(&reply);
    try std.testing.expectEqualSlices(u8, &pw.serializeHandshake(info_hash, @splat('p')), &reply);

    const interested = [_]u8{ 0, 0, 0, 1, 2 };
    var wire = interested;
    crypto.encryptBuf(&wire);
    for (wire) |byte| client.send(&.{byte});
    try std.testing.expect(el.peers[0].peer_interested);

    var stream: std.ArrayList(u8) = .empty;
    defer stream.deinit(allocator);
    var packet_iter = el.utp_send_queue.iterator();
    while (packet_iter.nextPtr()) |packet| {
        const header = utp_mod.Header.decode(packet.data[0..packet.len]).?;
        if (header.packet_type == .st_data) try stream.appendSlice(allocator, packet.data[utp_mod.Header.size..packet.len]);
    }
    const rest = stream.items[client.received..];
    crypto.decryptBuf(rest);
    try std.testing.expect(std.mem.find(u8, rest, "\x00\x00\x00\x01\x01") != null);
}

test "uTP MSE crypto OOM disconnects instead of continuing plaintext" {
    const Random = @import("../runtime/random.zig").Random;
    const Rc4 = @import("../crypto/rc4.zig").Rc4;
    for ([_]bool{ true, false }) |is_initiator| {
        const seeder = try TestSeeder.create();
        defer seeder.destroy();
        const el = &seeder.el;
        el.encryption_mode = .forced;
        receiveTestPacket(el, TestClient.remote, .st_syn, 100, 1, 0, "");
        const peer = &el.peers[0];
        const info_hash = seeder.session.metainfo.info_hash;
        peer.torrent_id = seeder.torrent_id;
        peer.mode = if (is_initiator) .outbound else .inbound;
        const original_allocator = el.allocator;
        const known_hashes = [_][20]u8{info_hash};
        var rng = Random.simRandom(13);
        if (is_initiator) {
            const mi = try original_allocator.create(mse.MseInitiatorHandshake);
            mi.* = .init(&rng, info_hash, .forced);
            const key: [20]u8 = @splat(0x51);
            mi.enc_cipher = Rc4.initDiscardBep6(&key);
            mi.dec_cipher = Rc4.initDiscardBep6(&key);
            mi.crypto_method = mse.crypto_rc4;
            peer.mse_initiator = mi;
            peer.state = .mse_handshake_recv;
        } else {
            const mr = try original_allocator.create(mse.MseResponderHandshake);
            mr.* = .init(&rng, &known_hashes, .forced);
            mr.matched_hash = info_hash;
            const key: [20]u8 = @splat(0x52);
            mr.enc_cipher = Rc4.initDiscardBep6(&key);
            mr.dec_cipher = Rc4.initDiscardBep6(&key);
            mr.crypto_method = mse.crypto_rc4;
            peer.mse_responder = mr;
            peer.state = .mse_resp_recv;
        }

        var fail = std.testing.FailingAllocator.init(std.testing.allocator, .{});
        el.allocator = fail.allocator();
        fail.fail_index = fail.alloc_index;
        executeUtpMseAction(el, 0, .complete, is_initiator);
        el.allocator = original_allocator;

        try std.testing.expectEqual(@as(u16, 0), el.peer_count);
        try std.testing.expectEqual(@import("event_loop.zig").PeerState.free, el.peers[0].state);
        try std.testing.expect(el.peers[0].crypto == null);
    }
}
