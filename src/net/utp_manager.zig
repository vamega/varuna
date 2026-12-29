const std = @import("std");
const utp = @import("utp.zig");
const net = @import("net_compat");
const UtpPacketPool = @import("utp_packet_pool.zig").UtpPacketPool;
const Header = utp.Header;
const UtpSocket = utp.UtpSocket;
const State = utp.State;
const Random = @import("../runtime/random.zig").Random;

/// Maximum number of concurrent uTP connections.
pub const max_connections: u16 = 512;

/// UtpManager multiplexes many uTP connections over a single UDP socket.
/// It routes incoming packets by connection_id to the correct UtpSocket,
/// handles SYN packets for new inbound connections, and provides a
/// connect/accept API.
pub const UtpManager = struct {
    /// Connection table indexed by slot. Sockets are heap-allocated on
    /// demand so that zero-connection baseline is near zero (512 pointers
    /// = 4 KiB instead of 24 MiB for 4096 inline UtpSocket structs).
    connections: [max_connections]?*UtpSocket = @as([max_connections]?*UtpSocket, @splat(null)),

    /// Whether each slot is in use.
    slot_active: [max_connections]bool = @as([max_connections]bool, @splat(false)),

    /// Changes when the connection of a slot ends. The next one may get the same slot
    /// at once, so whoever keeps a slot across a callback must compare this.
    generations: [max_connections]u32 = @splat(0),

    /// Number of active connections.
    active_count: u16 = 0,

    /// Pending inbound connections (accept queue).
    accept_queue: [accept_queue_size]u16 = undefined,
    accept_head: u16 = 0,
    accept_tail: u16 = 0,

    /// Allocator for any dynamic allocations (reorder buffers, etc.).
    allocator: std.mem.Allocator,

    settings: utp.UtpSettings = .{},
    packet_pool: UtpPacketPool,

    // A detached listener can still have datagrams in the kernel. Only
    // heap managers owned by the event loop use this reference count.
    owners: usize = 1,

    pub fn retainSend(self: *UtpManager, handle: utp.UtpPacketHandle) void {
        self.packet_pool.retainSend(handle);
        self.owners += 1;
    }

    pub fn release(self: *UtpManager) void {
        self.owners -= 1;
        if (self.owners != 0) return;
        const allocator = self.allocator;
        self.deinit();
        allocator.destroy(self);
    }

    const accept_queue_size: u16 = 128;

    pub fn init(allocator: std.mem.Allocator) UtpManager {
        return initWithSettingsNoPrealloc(allocator, .{});
    }

    pub fn initWithSettingsNoPrealloc(allocator: std.mem.Allocator, settings: utp.UtpSettings) UtpManager {
        return .{
            .allocator = allocator,
            .settings = settings,
            .packet_pool = UtpPacketPool.initEmpty(allocator, .{
                .initial_bytes = settings.packet_pool_initial_bytes,
                .max_bytes = settings.packet_pool_max_bytes,
                .mtu_slot_bytes = utp.max_datagram,
            }),
        };
    }

    pub fn initWithSettings(allocator: std.mem.Allocator, settings: utp.UtpSettings, preallocate_pool: bool) !UtpManager {
        var mgr = initWithSettingsNoPrealloc(allocator, settings);
        errdefer mgr.deinit();
        if (preallocate_pool) {
            try mgr.packet_pool.preallocate(settings.packet_pool_initial_bytes);
        }
        return mgr;
    }

    pub fn ensurePacketPoolPreallocated(self: *UtpManager) !void {
        try self.packet_pool.preallocate(self.settings.packet_pool_initial_bytes);
    }

    /// Free all heap-allocated sockets. Call before destroying the manager.
    pub fn deinit(self: *UtpManager) void {
        for (0..max_connections) |i| {
            if (self.connections[i]) |sock| {
                sock.deinit();
                self.allocator.destroy(sock);
                self.connections[i] = null;
            }
        }
        self.packet_pool.deinit();
        self.active_count = 0;
    }

    /// Initiate an outbound uTP connection. Returns the slot index and
    /// the SYN packet to send.
    pub fn connect(self: *UtpManager, random: *Random, remote: net.Address, now_us: u32) !ConnectResult {
        const slot = self.allocSlot() orelse return error.TooManyConnections;
        const sock = self.connections[slot].?;
        sock.remote_addr = remote;
        sock.allocator = self.allocator;

        const syn_pkt = sock.connect(random, now_us) catch |err| {
            self.freeSlot(slot);
            return err;
        };

        return .{
            .slot = slot,
            .syn_packet = syn_pkt,
            .remote = remote,
        };
    }

    /// Accept a pending inbound connection. Returns null if the accept
    /// queue is empty.
    pub fn accept(self: *UtpManager) ?u16 {
        if (self.accept_head == self.accept_tail) return null;
        const slot = self.accept_queue[self.accept_head % accept_queue_size];
        self.accept_head +%= 1;
        return slot;
    }

    /// Process a received UDP datagram. Routes to the correct connection
    /// or creates a new inbound connection for SYN packets.
    /// Returns an optional response packet and the associated slot.
    pub fn processPacket(self: *UtpManager, data: []const u8, remote: net.Address, now_us: u32) ?PacketResult {
        const hdr = Header.decode(data) orelse return null;
        const raw_payload = if (data.len > Header.size) data[Header.size..] else &[_]u8{};

        // Walk and strip any uTP extension headers. BEP 29's extension
        // chain is `(next_ext: u8, len: u8, ext_data: [len]u8)*` placed
        // immediately after the main header; the BT framing layer must
        // see only what follows the last extension. Skipping the chain
        // also means a peer that sets `hdr.extension = selective_ack`
        // with a chunk of BT keepalive bytes after the SACK bitmask gets
        // its BT bytes interpreted correctly instead of fed through with
        // SACK header bytes mixed in.
        //
        // Truncated chains (ext_len > remaining bytes) are rejected by
        // returning null — the daemon drops the malformed datagram.
        const payload = stripExtensions(hdr.extension, raw_payload) orelse return null;
        const sack = findSelectiveAck(hdr.extension, raw_payload);

        // Route by connection_id.
        if (hdr.packet_type == .st_syn) {
            return self.handleSyn(hdr, remote, now_us);
        }

        // For non-SYN packets, look up by connection_id matching recv_id.
        const slot = self.findByRecvIdRemote(hdr.connection_id, remote) orelse find: {
            // Unknown connection -- send RESET, but not for a RESET: the other
            // end may not know the connection either, and would answer again.
            if (hdr.packet_type == .st_reset) {
                // It has the number that we sent, if they forgot the connection.
                break :find self.findBySendIdRemote(hdr.connection_id, remote) orelse return null;
            }
            return self.makeResetResponse(hdr, remote, now_us);
        };

        const sock = self.connections[slot].?;
        const result = sock.processPacketWithSack(hdr, payload, now_us, sack);

        var packet_result = PacketResult{
            .slot = slot,
            .response = result.response,
            .response_len = result.response_len,
            .data = result.data,
            .data_len = result.data_len,
            .reorder_delivered = result.reorder_delivered,
            .reorder_data = result.reorder_data,
            .remote = remote,
            .new_connection = false,
        };

        // Check for connection close. Note: freeSlot destroys the
        // socket and frees its ReorderState including `delivered_payloads`,
        // which `result.reorder_data` views. The protocol guarantees no
        // data is delivered for a closed/reset socket — `processPacket`
        // short-circuits in `.st_fin` and `.st_reset` before reaching the
        // data path — so an empty `reorder_data` is the only safe outcome
        // here. Clear it before freeSlot so it never dangles.
        if (sock.state == .closed or sock.state == .reset) {
            packet_result.closed = true;
            packet_result.reorder_delivered = 0;
            packet_result.reorder_data = &.{};
            self.freeSlot(slot);
        }

        return packet_result;
    }

    /// Close a connection gracefully by sending FIN.
    pub fn close(self: *UtpManager, slot: u16, now_us: u32) !?[Header.size]u8 {
        if (slot >= max_connections or !self.slot_active[slot]) return null;
        const sock = self.connections[slot].?;
        const fin = try sock.createFinPacket(now_us);
        return fin;
    }

    /// Force-close a connection with RESET.
    pub fn reset(self: *UtpManager, slot: u16, now_us: u32) ?[Header.size]u8 {
        if (slot >= max_connections or !self.slot_active[slot]) return null;
        const sock = self.connections[slot].?;
        const rst = sock.createResetPacket(now_us);
        self.freeSlot(slot);
        return rst;
    }

    /// Create a data packet for a connection. Returns header bytes or
    /// null if the window is full.
    pub fn createDataPacket(self: *UtpManager, slot: u16, payload_len: u16, now_us: u32) ?[Header.size]u8 {
        if (slot >= max_connections or !self.slot_active[slot]) return null;
        return self.connections[slot].?.createDataPacket(payload_len, now_us);
    }

    /// Get a reference to a socket by slot.
    pub fn getSocket(self: *UtpManager, slot: u16) ?*UtpSocket {
        if (slot >= max_connections or !self.slot_active[slot]) return null;
        return self.connections[slot];
    }

    /// Get the remote address for a connection.
    pub fn getRemoteAddress(self: *const UtpManager, slot: u16) ?net.Address {
        if (slot >= max_connections or !self.slot_active[slot]) return null;
        return self.connections[slot].?.remote_addr;
    }

    /// Check all connections for timeouts. Returns a list of slots that
    /// timed out (caller should retransmit or close them).
    pub fn checkTimeouts(self: *UtpManager, now_us: u32, out_buf: []u16) u16 {
        var count: u16 = 0;
        for (0..max_connections) |i| {
            if (!self.slot_active[i]) continue;
            const slot: u16 = @intCast(i);
            const sock = self.connections[slot].?;
            if (sock.isTimedOut(now_us)) {
                sock.handleTimeout(now_us);
                if (count < out_buf.len) {
                    out_buf[count] = slot;
                    count += 1;
                }
            }
        }
        return count;
    }

    /// Collect outbound uTP connections whose SYN has not been confirmed
    /// before the connect deadline. This is intentionally separate from
    /// retransmission timeout handling so a large batch of timed-out sockets
    /// cannot strand half-open peers behind a small retransmit buffer.
    pub fn checkUnconfirmedConnectTimeouts(self: *UtpManager, now_us: u32, out_buf: []u16) u16 {
        var count: u16 = 0;
        for (0..max_connections) |i| {
            if (!self.slot_active[i]) continue;
            const slot: u16 = @intCast(i);
            const sock = self.connections[slot].?;
            if (!sock.unconfirmedConnectTimedOut(now_us)) continue;
            if (count >= out_buf.len) return count;
            out_buf[count] = slot;
            count += 1;
        }
        return count;
    }

    /// Collect retransmission packets from all connections that timed out.
    /// Returns entries with the data to resend and the remote address.
    pub fn collectRetransmits(self: *UtpManager, now_us: u32, out: []RetransmitResult) u16 {
        var count: u16 = 0;
        for (0..max_connections) |i| {
            if (!self.slot_active[i]) continue;
            const slot: u16 = @intCast(i);
            const sock = self.connections[slot].?;

            var entries: [8]utp.RetransmitEntry = undefined;
            // What a socket gives out must be sent: it counts as in flight then.
            const n = sock.collectRetransmits(entries[0..@min(entries.len, out.len - count)], now_us);
            for (entries[0..n]) |entry| {
                out[count] = .{
                    .slot = slot,
                    .data = entry.data,
                    .handle = entry.handle,
                    .remote = sock.remote_addr,
                };
                count += 1;
            }
        }
        return count;
    }

    /// Returns the number of active connections.
    pub fn connectionCount(self: *const UtpManager) u16 {
        return self.active_count;
    }

    // ── Internal ─────────────────────────────────────────

    fn handleSyn(self: *UtpManager, hdr: Header, remote: net.Address, now_us: u32) ?PacketResult {
        // Check for duplicate SYN (existing connection with matching recv_id).
        const existing = self.findByRecvIdRemote(hdr.connection_id +% 1, remote);
        if (existing) |slot| {
            // Resend SYN-ACK.
            const response = self.connections[slot].?.makeAckPacket(now_us);
            return .{
                .slot = slot,
                .response = response.bytes,
                .response_len = response.len,
                .data = null,
                .data_len = 0,
                .remote = remote,
                .new_connection = false,
            };
        }

        const slot = self.allocSlot() orelse return null;
        const sock = self.connections[slot].?;
        sock.remote_addr = remote;
        sock.allocator = self.allocator;

        const syn_ack = sock.acceptSyn(hdr, now_us);

        // Enqueue for accept().
        const queue_idx = self.accept_tail % accept_queue_size;
        self.accept_queue[queue_idx] = slot;
        self.accept_tail +%= 1;

        return .{
            .slot = slot,
            .response = utp.AckPacket.fromHeader(syn_ack).bytes,
            .response_len = Header.size,
            .data = null,
            .data_len = 0,
            .remote = remote,
            .new_connection = true,
        };
    }

    fn findByRecvIdRemote(self: *const UtpManager, conn_id: u16, remote: net.Address) ?u16 {
        for (self.slot_active, self.connections, 0..) |active, maybe_conn, i| {
            if (!active) continue;
            const conn = maybe_conn orelse continue;
            if (conn.recv_id != conn_id) continue;
            if (@import("address.zig").addressEql(&conn.remote_addr, &remote)) {
                return @intCast(i);
            }
        }
        return null;
    }

    fn findBySendIdRemote(self: *const UtpManager, conn_id: u16, remote: net.Address) ?u16 {
        for (self.slot_active, self.connections, 0..) |active, maybe_conn, i| {
            if (!active) continue;
            const conn = maybe_conn orelse continue;
            if (conn.send_id == conn_id and @import("address.zig").addressEql(&conn.remote_addr, &remote)) return @intCast(i);
        }
        return null;
    }

    fn makeResetResponse(self: *UtpManager, hdr: Header, remote: net.Address, now_us: u32) ?PacketResult {
        _ = self;
        const rst = Header{
            .packet_type = .st_reset,
            .extension = .none,
            .connection_id = hdr.connection_id,
            .timestamp_us = now_us,
            .timestamp_diff_us = 0,
            .wnd_size = 0,
            .seq_nr = 0,
            .ack_nr = hdr.seq_nr,
        };
        return .{
            .slot = null,
            .response = utp.AckPacket.fromHeader(rst.encode()).bytes,
            .response_len = Header.size,
            .data = null,
            .data_len = 0,
            .remote = remote,
            .new_connection = false,
        };
    }

    /// Walk a uTP extension chain starting from `initial_ext`, consuming
    /// each `(next_ext: u8, len: u8, [len]u8)` header in turn. Returns
    /// the trailing slice (the BT framing layer's payload) once a
    /// `next_ext == .none` terminator is reached, or null if the chain
    /// is truncated relative to the datagram length.
    ///
    /// Each iteration consumes at least 2 bytes (the per-extension
    /// header), so the loop is bounded by `payload.len / 2` — no
    /// explicit iteration cap is needed.
    fn stripExtensions(initial_ext: utp.Extension, payload: []const u8) ?[]const u8 {
        var current_ext = initial_ext;
        var remaining = payload;
        while (current_ext != .none) {
            if (remaining.len < 2) return null;
            const next_ext: utp.Extension = @fromBackingInt(@intCast(remaining[0]));
            const ext_len: usize = remaining[1];
            if (remaining.len < 2 + ext_len) return null;
            remaining = remaining[2 + ext_len ..];
            current_ext = next_ext;
        }
        return remaining;
    }

    fn findSelectiveAck(initial_ext: utp.Extension, payload: []const u8) ?utp.SelectiveAck {
        var current_ext = initial_ext;
        var remaining = payload;
        while (current_ext != .none) {
            if (remaining.len < 2) return null;
            const next_ext: utp.Extension = @fromBackingInt(@intCast(remaining[0]));
            const ext_len: usize = remaining[1];
            if (remaining.len < 2 + ext_len) return null;
            if (current_ext == .selective_ack) {
                return utp.SelectiveAck.decode(remaining[0 .. 2 + ext_len]);
            }
            remaining = remaining[2 + ext_len ..];
            current_ext = next_ext;
        }
        return null;
    }

    fn allocSlot(self: *UtpManager) ?u16 {
        if (self.active_count >= max_connections) return null;
        for (0..max_connections) |i| {
            if (!self.slot_active[i]) {
                const sock = self.allocator.create(UtpSocket) catch return null;
                sock.* = .{};
                sock.applySettings(self.settings);
                sock.packet_pool = &self.packet_pool;
                self.connections[i] = sock;
                self.slot_active[i] = true;
                self.active_count += 1;
                return @intCast(i);
            }
        }
        return null;
    }

    fn freeSlot(self: *UtpManager, slot: u16) void {
        if (slot >= max_connections or !self.slot_active[slot]) return;
        if (self.connections[slot]) |sock| {
            sock.deinit();
            self.allocator.destroy(sock);
            self.connections[slot] = null;
        }
        self.slot_active[slot] = false;
        self.generations[slot] +%= 1;
        self.active_count -= 1;
    }
};

/// Result of collectRetransmits: a packet that needs re-sending.
pub const RetransmitResult = struct {
    handle: utp.UtpPacketHandle,
    slot: u16,
    data: []u8,
    remote: net.Address,
};

/// Result of a connect() call.
pub const ConnectResult = struct {
    slot: u16,
    syn_packet: [Header.size]u8,
    remote: net.Address,
};

/// Result of processing a received packet.
pub const PacketResult = struct {
    /// None if the answer is a RESET for a connection that does not exist.
    slot: ?u16,
    response: ?[utp.max_ack_size]u8,
    response_len: u8 = 0,
    data: ?[]const u8,
    data_len: u16,
    /// Number of additional payloads drained from the reorder buffer.
    /// The slices are in `reorder_data[0..reorder_delivered]`.
    reorder_delivered: u16 = 0,
    /// Slices to payloads delivered from the reorder buffer (in
    /// ascending sequence order). Each slice points into per-socket
    /// owned storage and is only valid while the slot generation is
    /// unchanged and until the next call to `UtpManager.processPacket`
    /// on the same connection. Empty when nothing was delivered.
    reorder_data: []const ?[]u8 = &.{},
    remote: net.Address,
    new_connection: bool,
    /// The other side ended the connection. `slot` is free for another one.
    closed: bool = false,
};

// ── Tests ─────────────────────────────────────────────────

/// File-scoped sim-seeded CSPRNG for the UtpManager test fixtures.
/// The connection-id is a 16-bit collision-avoidance value, not a
/// security primitive — these tests treat it as opaque.
var utp_test_rng: Random = Random.simRandom(0xa70);

test "manager connect allocates slot and produces SYN" {
    var mgr = UtpManager.init(std.testing.allocator);
    defer mgr.deinit();
    const remote = net.Address.initIp4(.{ 127, 0, 0, 1 }, 6881);

    const result = try mgr.connect(&utp_test_rng, remote, 1_000_000);
    try std.testing.expect(result.slot < max_connections);
    try std.testing.expectEqual(@as(u16, 1), mgr.connectionCount());

    const hdr = Header.decode(&result.syn_packet).?;
    try std.testing.expectEqual(utp.PacketType.st_syn, hdr.packet_type);
}

test "manager processes SYN and queues for accept" {
    var mgr = UtpManager.init(std.testing.allocator);
    defer mgr.deinit();
    const remote = net.Address.initIp4(.{ 10, 0, 0, 1 }, 6881);

    // Build a SYN packet.
    const syn_hdr = Header{
        .packet_type = .st_syn,
        .extension = .none,
        .connection_id = 500,
        .timestamp_us = 1_000_000,
        .timestamp_diff_us = 0,
        .wnd_size = 65536,
        .seq_nr = 1,
        .ack_nr = 0,
    };
    const syn_buf = syn_hdr.encode();

    const result = mgr.processPacket(&syn_buf, remote, 1_001_000);
    try std.testing.expect(result != null);
    try std.testing.expect(result.?.new_connection);
    try std.testing.expect(result.?.response != null);

    // Accept should return the slot.
    const slot = mgr.accept();
    try std.testing.expect(slot != null);
    try std.testing.expectEqual(result.?.slot, slot.?);

    // Connection should be in connected state.
    const sock = mgr.getSocket(slot.?).?;
    try std.testing.expectEqual(State.connected, sock.state);
}

test "manager resets unknown connection_id" {
    var mgr = UtpManager.init(std.testing.allocator);
    defer mgr.deinit();
    const remote = net.Address.initIp4(.{ 10, 0, 0, 1 }, 6881);

    // Send a DATA packet to an unknown connection.
    const data_hdr = Header{
        .packet_type = .st_data,
        .extension = .none,
        .connection_id = 9999,
        .timestamp_us = 1_000_000,
        .timestamp_diff_us = 0,
        .wnd_size = 65536,
        .seq_nr = 5,
        .ack_nr = 0,
    };
    const buf = data_hdr.encode();

    const result = mgr.processPacket(&buf, remote, 1_001_000);
    try std.testing.expect(result != null);
    // Should get a RESET response.
    const resp = Header.decode(&result.?.response.?).?;
    try std.testing.expectEqual(utp.PacketType.st_reset, resp.packet_type);
    // It must not pass for the connection in the first slot.
    try std.testing.expectEqual(null, result.?.slot);
}

test "manager does not answer a reset of an unknown connection" {
    var mgr = UtpManager.init(std.testing.allocator);
    defer mgr.deinit();
    const remote = net.Address.initIp4(.{ 10, 0, 0, 1 }, 6881);
    const unknown: Header = .{
        .packet_type = .st_data,
        .extension = .none,
        .connection_id = 9999,
        .timestamp_us = 0,
        .timestamp_diff_us = 0,
        .wnd_size = 0,
        .seq_nr = 1,
        .ack_nr = 0,
    };
    const first = mgr.processPacket(&unknown.encode(), remote, 1_000_000).?;
    // The other end has forgotten the connection too. If each reset gets a reset,
    // the two never stop.
    const reset_packet = first.response.?[0..first.response_len];
    try std.testing.expect(mgr.processPacket(reset_packet, remote, 1_000_000) == null);
}

test "a connection ends when the other side has forgotten it" {
    var ours = UtpManager.init(std.testing.allocator);
    defer ours.deinit();
    var theirs = UtpManager.init(std.testing.allocator);
    defer theirs.deinit();
    const remote = net.Address.initIp4(.{ 10, 0, 0, 1 }, 6881);
    var random = Random.simRandom(1);
    const conn = try ours.connect(&random, remote, 1_000_000);
    const syn_ack = theirs.processPacket(&conn.syn_packet, remote, 1_000_000).?;
    _ = ours.processPacket(syn_ack.response.?[0..syn_ack.response_len], remote, 1_000_000).?;
    _ = theirs.reset(syn_ack.slot.?, 1_000_000);

    var data: [Header.size + 1]u8 = @splat(0);
    data[0..Header.size].* = ours.createDataPacket(conn.slot, 1, 1_000_000).?;
    const answer = theirs.processPacket(&data, remote, 1_000_000).?;
    const end = ours.processPacket(answer.response.?[0..answer.response_len], remote, 1_000_000).?;
    try std.testing.expect(end.closed);
    try std.testing.expectEqual(null, ours.getSocket(conn.slot));
}

test "manager full handshake between two managers" {
    var client_mgr = UtpManager.init(std.testing.allocator);
    defer client_mgr.deinit();
    var server_mgr = UtpManager.init(std.testing.allocator);
    defer server_mgr.deinit();
    const client_addr = net.Address.initIp4(.{ 127, 0, 0, 1 }, 5000);
    const server_addr = net.Address.initIp4(.{ 127, 0, 0, 1 }, 6000);

    // Client sends SYN.
    const conn = try client_mgr.connect(&utp_test_rng, server_addr, 1_000_000);

    // Server receives SYN.
    const srv_result = server_mgr.processPacket(&conn.syn_packet, client_addr, 1_001_000);
    try std.testing.expect(srv_result != null);
    try std.testing.expect(srv_result.?.new_connection);

    // Server accept.
    const srv_slot = server_mgr.accept().?;
    try std.testing.expectEqual(State.connected, server_mgr.getSocket(srv_slot).?.state);

    // Client receives SYN-ACK.
    const cli_result = client_mgr.processPacket(&srv_result.?.response.?, server_addr, 1_002_000);
    try std.testing.expect(cli_result != null);
    try std.testing.expectEqual(State.connected, client_mgr.getSocket(conn.slot).?.state);
}

test "manager close sends FIN" {
    var mgr = UtpManager.init(std.testing.allocator);
    defer mgr.deinit();
    const remote = net.Address.initIp4(.{ 127, 0, 0, 1 }, 6881);

    const conn = try mgr.connect(&utp_test_rng, remote, 1_000_000);
    // Manually transition to connected for testing.
    mgr.connections[conn.slot].?.state = .connected;

    const fin = try mgr.close(conn.slot, 2_000_000);
    try std.testing.expect(fin != null);

    const hdr = Header.decode(&fin.?).?;
    try std.testing.expectEqual(utp.PacketType.st_fin, hdr.packet_type);
}

test "manager connection count tracks correctly" {
    var mgr = UtpManager.init(std.testing.allocator);
    defer mgr.deinit();
    const remote = net.Address.initIp4(.{ 127, 0, 0, 1 }, 6881);

    try std.testing.expectEqual(@as(u16, 0), mgr.connectionCount());

    const c1 = try mgr.connect(&utp_test_rng, remote, 1_000_000);
    try std.testing.expectEqual(@as(u16, 1), mgr.connectionCount());

    const c2 = try mgr.connect(&utp_test_rng, remote, 1_000_000);
    try std.testing.expectEqual(@as(u16, 2), mgr.connectionCount());

    // Reset one connection -- should free the slot.
    _ = mgr.reset(c1.slot, 2_000_000);
    try std.testing.expectEqual(@as(u16, 1), mgr.connectionCount());

    _ = mgr.reset(c2.slot, 2_000_000);
    try std.testing.expectEqual(@as(u16, 0), mgr.connectionCount());
}

test "manager connect sets allocator on socket" {
    var mgr = UtpManager.init(std.testing.allocator);
    defer mgr.deinit();
    const remote = net.Address.initIp4(.{ 127, 0, 0, 1 }, 6881);

    const conn = try mgr.connect(&utp_test_rng, remote, 1_000_000);
    const sock = mgr.getSocket(conn.slot).?;
    try std.testing.expect(sock.allocator != null);

    // Clean up.
    _ = mgr.reset(conn.slot, 2_000_000);
}

test "manager handshake with retransmission and data exchange" {
    var client_mgr = UtpManager.init(std.testing.allocator);
    defer client_mgr.deinit();
    var server_mgr = UtpManager.init(std.testing.allocator);
    defer server_mgr.deinit();
    const client_addr = net.Address.initIp4(.{ 127, 0, 0, 1 }, 5000);
    const server_addr = net.Address.initIp4(.{ 127, 0, 0, 1 }, 6000);

    // Client connects.
    const conn = try client_mgr.connect(&utp_test_rng, server_addr, 1_000_000);
    const client_sock = client_mgr.getSocket(conn.slot).?;
    try std.testing.expectEqual(@as(u16, 1), client_sock.outBufCount());

    // Server receives SYN.
    const srv_result = server_mgr.processPacket(&conn.syn_packet, client_addr, 1_001_000).?;
    try std.testing.expect(srv_result.new_connection);
    _ = server_mgr.accept().?;

    // Client receives SYN-ACK -- SYN should be acked.
    _ = client_mgr.processPacket(&srv_result.response.?, server_addr, 1_002_000);
    try std.testing.expectEqual(utp.State.connected, client_sock.state);
    try std.testing.expectEqual(@as(u16, 0), client_sock.outBufCount());

    // Client sends data.
    const payload = "hello";
    const hdr_bytes = client_mgr.createDataPacket(conn.slot, @intCast(payload.len), 1_003_000);
    try std.testing.expect(hdr_bytes != null);

    // Buffer the data packet for retransmission.
    const pkt_seq = std.mem.readInt(u16, hdr_bytes.?[16..18], .big);
    var datagram: [utp.Header.size + payload.len]u8 = undefined;
    @memcpy(datagram[0..utp.Header.size], &hdr_bytes.?);
    @memcpy(datagram[utp.Header.size..], payload);
    try client_sock.bufferSentPacket(pkt_seq, &datagram, @intCast(payload.len), 1_003_000);

    try std.testing.expectEqual(@as(u16, 1), client_sock.outBufCount());

    // Clean up.
    _ = client_mgr.reset(conn.slot, 3_000_000);
}

test "manager collectRetransmits returns timed-out packets" {
    var mgr = UtpManager.init(std.testing.allocator);
    defer mgr.deinit();
    const remote = net.Address.initIp4(.{ 127, 0, 0, 1 }, 6881);

    // `connect` already buffers the SYN as the first outbound packet at
    // out_seq_start=0. The previous version of this test manually
    // overrode `seq_nr=10; out_seq_start=10;` which left the SYN
    // orphaned at idx 0; handleTimeout then marked an empty slot at
    // idx 10 as needs_resend, and collectRetransmits returned zero.
    // Use the natural buffered SYN as the timeout target instead.
    const conn = try mgr.connect(&utp_test_rng, remote, 1_000_000);

    // Simulate timeout: advance past the initial RTO (1s).
    var timeout_buf: [64]u16 = undefined;
    const timeout_count = mgr.checkTimeouts(3_500_000, &timeout_buf);
    try std.testing.expect(timeout_count > 0);

    // Collect retransmits — the SYN should come back since it is the
    // oldest unacked packet.
    var retransmits: [16]RetransmitResult = undefined;
    const retx_count = mgr.collectRetransmits(3_500_000, &retransmits);
    try std.testing.expect(retx_count > 0);
    try std.testing.expectEqual(conn.slot, retransmits[0].slot);

    // Clean up.
    _ = mgr.reset(conn.slot, 4_000_000);
}

test "manager collects unconfirmed connect timeouts beyond retransmit batch size" {
    var mgr = UtpManager.init(std.testing.allocator);
    defer mgr.deinit();

    const attempts = 96;
    var i: u16 = 0;
    while (i < attempts) : (i += 1) {
        const remote = net.Address.initIp4(.{ 127, 0, 0, 1 }, 20_000 + i);
        _ = try mgr.connect(&utp_test_rng, remote, 1_000_000);
    }

    var timeout_buf: [64]u16 = undefined;
    const retransmit_timeout_count = mgr.checkTimeouts(4_000_000, &timeout_buf);
    try std.testing.expectEqual(@as(u16, 64), retransmit_timeout_count);

    var connect_timeout_buf: [attempts]u16 = undefined;
    const connect_timeout_count = mgr.checkUnconfirmedConnectTimeouts(4_000_000, &connect_timeout_buf);
    try std.testing.expectEqual(@as(u16, attempts), connect_timeout_count);
}

test "manager freeSlot cleans up outbound buffers" {
    var mgr = UtpManager.init(std.testing.allocator);
    defer mgr.deinit();
    const remote = net.Address.initIp4(.{ 127, 0, 0, 1 }, 6881);

    const conn = try mgr.connect(&utp_test_rng, remote, 1_000_000);

    // SYN is buffered in the manager-owned packet pool for retransmission.
    const sock = mgr.getSocket(conn.slot).?;
    try std.testing.expect(sock.outPacketForSeq(sock.out_seq_start).?.packet_len != 0);
    try std.testing.expect(mgr.packet_pool.stats().used_bytes > 0);

    // Reset frees the slot and the outbound buffers.
    _ = mgr.reset(conn.slot, 2_000_000);
    try std.testing.expectEqual(@as(u16, 0), mgr.connectionCount());
    try std.testing.expectEqual(@as(u64, 0), mgr.packet_pool.stats().used_bytes);
}

test "manager can preallocate packet pool after UDP listener already exists" {
    var mgr = UtpManager.initWithSettingsNoPrealloc(std.testing.allocator, .{
        .packet_pool_initial_bytes = 1024,
        .packet_pool_max_bytes = 1024,
    });
    defer mgr.deinit();

    try std.testing.expectEqual(@as(u64, 0), mgr.packet_pool.stats().capacity_bytes);
    try mgr.ensurePacketPoolPreallocated();
    try std.testing.expectEqual(@as(u64, 1024), mgr.packet_pool.stats().capacity_bytes);
}

// ── Extension chain regression tests ──────────────────────
//
// Background: src/net/utp_manager.zig:processPacket previously treated
// `data[Header.size..]` as the entire BT payload regardless of
// `hdr.extension`. When a peer set extension == selective_ack the
// SACK header bytes were fed into the BT framing layer as if they
// were BT message bytes — protocol-correctness, not memory-safety
// (filed in progress-reports/2026-04-26-audit-hunt-round3.md).
//
// `stripExtensions` walks the chain. These tests pin its behavior on
// the wire shapes the brief called out: single SACK extension before
// BT bytes, multi-hop chain, and truncated chain.

test "stripExtensions: no extension passes payload through" {
    const payload = [_]u8{ 0xDE, 0xAD, 0xBE, 0xEF };
    const out = UtpManager.stripExtensions(.none, &payload).?;
    try std.testing.expectEqualSlices(u8, &payload, out);
}

test "stripExtensions: SACK extension is consumed before BT bytes" {
    // Layout: ext_chain = (next_ext=none, len=4, [4]u8 SACK bitmask)
    // followed by 4 zero bytes (a BT keepalive: u32 length prefix = 0).
    const datagram = [_]u8{
        0, // next_ext = .none (terminates chain)
        4, // len = 4 bytes of SACK bitmask
        0xAA, 0xBB, 0xCC, 0xDD, // SACK bitmask
        0, 0, 0, 0, // BT keepalive (length prefix = 0)
    };
    const out = UtpManager.stripExtensions(.selective_ack, &datagram).?;
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0, 0, 0, 0 }, out);
}

test "stripExtensions: multi-hop chain consumes every extension" {
    // Two chained extensions: first selective_ack, then an unknown
    // type (value 7), then terminator. BT bytes follow.
    const datagram = [_]u8{
        7, // next_ext = unknown type 7
        4, // len = 4 (SACK bitmask)
        0x11, 0x22, 0x33, 0x44, // SACK bitmask
        0, // next_ext = .none
        2, // len = 2
        0x55, 0x66, // unknown extension data
        0xAB, 0xCD, // BT bytes
    };
    const out = UtpManager.stripExtensions(.selective_ack, &datagram).?;
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0xAB, 0xCD }, out);
}

test "stripExtensions: truncated extension is rejected" {
    // ext_len claims 16 bytes but only 4 are present after the
    // 2-byte extension header.
    const datagram = [_]u8{
        0, // next_ext = .none
        16, // len = 16 (lie)
        0x01, 0x02, 0x03, 0x04, // only 4 bytes of "data"
    };
    try std.testing.expect(UtpManager.stripExtensions(.selective_ack, &datagram) == null);
}

test "stripExtensions: missing per-extension header is rejected" {
    // hdr says there's a SACK extension but the datagram has zero
    // bytes after the main header.
    const datagram = [_]u8{};
    try std.testing.expect(UtpManager.stripExtensions(.selective_ack, &datagram) == null);
    // Single byte (less than 2-byte ext header) is also rejected.
    const one_byte = [_]u8{0xAA};
    try std.testing.expect(UtpManager.stripExtensions(.selective_ack, &one_byte) == null);
}

test "manager takes a selective ACK of any length" {
    // libtorrent sends as many bytes as its reorder buffer spans.
    for ([_]u8{ 1, 5, 32, 33, 34, 64, 120, 255 }) |len| {
        var mgr = UtpManager.init(std.testing.allocator);
        defer mgr.deinit();
        const remote = net.Address.initIp4(.{ 10, 0, 0, 1 }, 6881);
        const slot = (try mgr.connect(&utp_test_rng, remote, 1_000_000)).slot;
        const sock = mgr.getSocket(slot).?;
        sock.state = .connected;
        const first = sock.out_seq_start;
        for (0..3) |_| try sock.bufferSentPacket(sock.seq_nr, &@as([Header.size + 10]u8, @splat(1)), 10, 1_000_000);

        // The first of the four is missing, the third has arrived.
        var packet: [Header.size + 2 + 255]u8 = @splat(0);
        packet[0..Header.size].* = (Header{
            .packet_type = .st_state,
            .extension = .selective_ack,
            .connection_id = sock.recv_id,
            .timestamp_us = 1,
            .timestamp_diff_us = 1,
            .wnd_size = 4321,
            .seq_nr = 1,
            .ack_nr = first -% 1,
        }).encode();
        packet[Header.size + 1] = len;
        packet[Header.size + 2] = 0b10;
        try std.testing.expect(mgr.processPacket(packet[0 .. Header.size + 2 + @as(usize, len)], remote, 1_100_000) != null);
        try std.testing.expectEqual(4321, sock.peer_wnd_size);
        try std.testing.expect(!sock.outPacketForSeq(first +% 1).?.acked);
        try std.testing.expect(sock.outPacketForSeq(first +% 2).?.acked);
        try std.testing.expect(!sock.outPacketForSeq(first +% 3).?.acked);
    }
}

test "manager gives out every packet that is to be sent again" {
    var mgr = UtpManager.init(std.testing.allocator);
    defer mgr.deinit();
    for (0..10) |i| {
        const slot = (try mgr.connect(&utp_test_rng, .initIp4(.{ 10, 0, 0, 1 }, @intCast(1000 + i)), 1_000_000)).slot;
        const sock = mgr.getSocket(slot).?;
        sock.state = .connected;
        for (0..4) |_| try sock.bufferSentPacket(sock.seq_nr, &@as([Header.size + 10]u8, @splat(1)), 10, 1_000_000);
    }
    var timeouts: [max_connections]u16 = undefined;
    try std.testing.expectEqual(10, mgr.checkTimeouts(3_000_000, &timeouts));
    var out: [7]RetransmitResult = undefined;
    var total: usize = 0;
    while (true) {
        const count = mgr.collectRetransmits(3_000_000, &out);
        if (count == 0) break;
        total += count;
    }
    try std.testing.expectEqual(50, total);
}

test "stripExtensions: an extension of any kind and length leaves the payload" {
    var datagram: [2 + 255 + 3]u8 = @splat(0xAA);
    datagram[0] = 0;
    for (0..256) |len| {
        datagram[1] = @intCast(len);
        for (1..256) |kind| {
            const payload = UtpManager.stripExtensions(@fromBackingInt(@as(u8, @intCast(kind))), datagram[0 .. 2 + len + 3]).?;
            try std.testing.expectEqual(3, payload.len);
        }
    }
}

test "stripExtensions: chain bounded by datagram length" {
    // A chain that never terminates within the datagram is
    // rejected. Each hop here advertises another hop forever.
    const datagram = [_]u8{ 1, 0, 1, 0, 1, 0, 1, 0, 1, 0, 1, 0, 1, 0, 1, 0 }; // 8 chained empty extensions, never terminating
    try std.testing.expect(UtpManager.stripExtensions(.selective_ack, &datagram) == null);
}

test "manager processes SACK + BT keepalive correctly through full pipeline" {
    // End-to-end: build a uTP DATA packet with a SACK extension and
    // 4 zero BT keepalive bytes after it. The manager's processPacket
    // must surface a 4-byte payload (the keepalive) — not 6 bytes
    // (SACK header + keepalive intermixed).
    var mgr = UtpManager.init(std.testing.allocator);
    defer mgr.deinit();
    const remote = net.Address.initIp4(.{ 10, 0, 0, 1 }, 6881);

    // Establish a connection: SYN + SYN-ACK.
    const syn_hdr = Header{
        .packet_type = .st_syn,
        .extension = .none,
        .connection_id = 500,
        .timestamp_us = 1_000_000,
        .timestamp_diff_us = 0,
        .wnd_size = 65536,
        .seq_nr = 1,
        .ack_nr = 0,
    };
    const syn_buf = syn_hdr.encode();
    const syn_result = mgr.processPacket(&syn_buf, remote, 1_000_000).?;
    const slot = mgr.accept().?;
    _ = syn_result;

    // Build a DATA packet (seq 2) with hdr.extension = selective_ack
    // followed by a SACK chain (ext header + 4 bytes) + 4 BT keepalive.
    const data_hdr = Header{
        .packet_type = .st_data,
        .extension = .selective_ack,
        .connection_id = mgr.getSocket(slot).?.recv_id, // recv on responder side
        .timestamp_us = 2_000_000,
        .timestamp_diff_us = 0,
        .wnd_size = 65536,
        .seq_nr = 2, // ack_nr was set to 1 by acceptSyn, so next is 2
        .ack_nr = 0,
    };
    var pkt: [Header.size + 2 + 4 + 4]u8 = undefined;
    @memcpy(pkt[0..Header.size], &data_hdr.encode());
    // Ext chain: next_ext=none, len=4, 4 SACK bytes
    pkt[Header.size + 0] = 0;
    pkt[Header.size + 1] = 4;
    pkt[Header.size + 2] = 0xAA;
    pkt[Header.size + 3] = 0xBB;
    pkt[Header.size + 4] = 0xCC;
    pkt[Header.size + 5] = 0xDD;
    // BT keepalive: 4 zero bytes
    pkt[Header.size + 6] = 0;
    pkt[Header.size + 7] = 0;
    pkt[Header.size + 8] = 0;
    pkt[Header.size + 9] = 0;

    const result = mgr.processPacket(&pkt, remote, 2_000_000).?;
    try std.testing.expect(result.data != null);
    // The BT layer should see only the 4 keepalive bytes.
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0, 0, 0, 0 }, result.data.?);
}

test "manager rejects datagram with truncated extension chain" {
    var mgr = UtpManager.init(std.testing.allocator);
    defer mgr.deinit();
    const remote = net.Address.initIp4(.{ 10, 0, 0, 1 }, 6881);

    // Establish a connection.
    const syn_hdr = Header{
        .packet_type = .st_syn,
        .extension = .none,
        .connection_id = 600,
        .timestamp_us = 1_000_000,
        .timestamp_diff_us = 0,
        .wnd_size = 65536,
        .seq_nr = 1,
        .ack_nr = 0,
    };
    const syn_buf = syn_hdr.encode();
    _ = mgr.processPacket(&syn_buf, remote, 1_000_000).?;
    const slot = mgr.accept().?;

    // DATA packet with a SACK extension claiming 16 bytes but only
    // 4 trailing bytes are present.
    const data_hdr = Header{
        .packet_type = .st_data,
        .extension = .selective_ack,
        .connection_id = mgr.getSocket(slot).?.recv_id,
        .timestamp_us = 2_000_000,
        .timestamp_diff_us = 0,
        .wnd_size = 65536,
        .seq_nr = 2,
        .ack_nr = 0,
    };
    var pkt: [Header.size + 2 + 4]u8 = undefined;
    @memcpy(pkt[0..Header.size], &data_hdr.encode());
    pkt[Header.size + 0] = 0;
    pkt[Header.size + 1] = 16; // lie — 16 bytes claimed, 4 present
    pkt[Header.size + 2] = 0x01;
    pkt[Header.size + 3] = 0x02;
    pkt[Header.size + 4] = 0x03;
    pkt[Header.size + 5] = 0x04;

    // Manager should drop the malformed datagram cleanly (no crash).
    const result = mgr.processPacket(&pkt, remote, 2_000_000);
    try std.testing.expect(result == null);
}

test "uTP packet result stays compact" {
    try std.testing.expect(@sizeOf(PacketResult) < 384);
}

test "manager reorder result views delivered payloads and clears on close" {
    var mgr = UtpManager.init(std.testing.allocator);
    defer mgr.deinit();
    const remote = net.Address.initIp4(.{ 10, 0, 0, 1 }, 6881);

    const syn_hdr = Header{
        .packet_type = .st_syn,
        .extension = .none,
        .connection_id = 500,
        .timestamp_us = 1_000_000,
        .timestamp_diff_us = 0,
        .wnd_size = 65536,
        .seq_nr = 1,
        .ack_nr = 0,
    };
    const syn_buf = syn_hdr.encode();
    _ = mgr.processPacket(&syn_buf, remote, 1_000_000).?;
    const slot = mgr.accept().?;
    const conn_id = mgr.getSocket(slot).?.recv_id;

    var pkt_buf: [Header.size + 16]u8 = undefined;
    for ([_]struct { seq: u16, text: []const u8 }{
        .{ .seq = 4, .text = "four" },
        .{ .seq = 3, .text = "three" },
        .{ .seq = 2, .text = "two" },
    }, 0..) |item, i| {
        const now: u32 = 1_001_000 + @as(u32, @intCast(i)) * 100;
        const hdr = Header{
            .packet_type = .st_data,
            .extension = .none,
            .connection_id = conn_id,
            .timestamp_us = now,
            .timestamp_diff_us = 0,
            .wnd_size = 65536,
            .seq_nr = item.seq,
            .ack_nr = 0,
        };
        @memcpy(pkt_buf[0..Header.size], &hdr.encode());
        @memcpy(pkt_buf[Header.size..][0..item.text.len], item.text);
        const res = mgr.processPacket(pkt_buf[0 .. Header.size + item.text.len], remote, now).?;
        if (item.seq == 2) {
            try std.testing.expectEqualStrings("two", res.data.?);
            try std.testing.expectEqual(@as(u16, 2), res.reorder_delivered);
            try std.testing.expectEqual(@as(usize, 2), res.reorder_data.len);
            try std.testing.expectEqualStrings("three", res.reorder_data[0].?);
            try std.testing.expectEqualStrings("four", res.reorder_data[1].?);
        }
    }

    // FIN closes the socket; the manager must drop the reorder view before
    // freeing the socket's ReorderState.
    const fin_hdr = Header{
        .packet_type = .st_fin,
        .extension = .none,
        .connection_id = conn_id,
        .timestamp_us = 1_002_000,
        .timestamp_diff_us = 0,
        .wnd_size = 0,
        .seq_nr = 5,
        .ack_nr = 0,
    };
    const fin_buf = fin_hdr.encode();
    const fin_res = mgr.processPacket(&fin_buf, remote, 1_002_000).?;
    try std.testing.expect(fin_res.closed);
    try std.testing.expectEqual(@as(u16, 0), fin_res.reorder_delivered);
    try std.testing.expectEqual(@as(usize, 0), fin_res.reorder_data.len);
    try std.testing.expect(mgr.getSocket(slot) == null);
}
