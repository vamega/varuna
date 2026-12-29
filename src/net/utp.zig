const std = @import("std");
const net = @import("net_compat");
const Ledbat = @import("ledbat.zig").Ledbat;
pub const UtpSettings = @import("utp_settings.zig").UtpSettings;
const packet_pool_mod = @import("utp_packet_pool.zig");
pub const UtpPacketHandle = packet_pool_mod.UtpPacketHandle;
pub const UtpPacketPool = packet_pool_mod.UtpPacketPool;
const Random = @import("../runtime/random.zig").Random;

/// uTP (Micro Transport Protocol, BEP 29) packet types.
pub const PacketType = enum(u4) {
    st_data = 0,
    st_fin = 1,
    st_state = 2,
    st_reset = 3,
    st_syn = 4,
};

/// uTP protocol version.
pub const version: u4 = 1;

/// uTP extension types.
pub const Extension = enum(u8) {
    none = 0,
    selective_ack = 1,
    _,
};

/// uTP packet header (20 bytes, network byte order).
pub const Header = struct {
    packet_type: PacketType,
    extension: Extension,
    connection_id: u16,
    timestamp_us: u32,
    timestamp_diff_us: u32,
    wnd_size: u32,
    seq_nr: u16,
    ack_nr: u16,

    pub const size: usize = 20;

    /// Encode a header into a 20-byte buffer (big-endian / network order).
    pub fn encode(self: Header) [size]u8 {
        var buf: [size]u8 = undefined;
        // type_ver: high nibble = type, low nibble = version
        buf[0] = (@as(u8, @backingInt(self.packet_type)) << 4) | version;
        buf[1] = @backingInt(self.extension);
        std.mem.writeInt(u16, buf[2..4], self.connection_id, .big);
        std.mem.writeInt(u32, buf[4..8], self.timestamp_us, .big);
        std.mem.writeInt(u32, buf[8..12], self.timestamp_diff_us, .big);
        std.mem.writeInt(u32, buf[12..16], self.wnd_size, .big);
        std.mem.writeInt(u16, buf[16..18], self.seq_nr, .big);
        std.mem.writeInt(u16, buf[18..20], self.ack_nr, .big);
        return buf;
    }

    /// Decode a header from a 20-byte buffer. Returns null if the
    /// version nibble is not 1 or the buffer is too short.
    pub fn decode(buf: []const u8) ?Header {
        if (buf.len < size) return null;

        const type_ver = buf[0];
        const pkt_type_val = type_ver >> 4;
        const ver = type_ver & 0x0F;

        if (ver != version) return null;

        // Validate packet type range.
        const pkt_type: PacketType = std.enums.fromInt(PacketType, @as(u4, @intCast(pkt_type_val))) orelse return null;

        return .{
            .packet_type = pkt_type,
            .extension = @fromBackingInt(@intCast(buf[1])),
            .connection_id = std.mem.readInt(u16, buf[2..4], .big),
            .timestamp_us = std.mem.readInt(u32, buf[4..8], .big),
            .timestamp_diff_us = std.mem.readInt(u32, buf[8..12], .big),
            .wnd_size = std.mem.readInt(u32, buf[12..16], .big),
            .seq_nr = std.mem.readInt(u16, buf[16..18], .big),
            .ack_nr = std.mem.readInt(u16, buf[18..20], .big),
        };
    }
};

/// How much of a received SACK bitmask is kept: enough for all packets that can
/// be outstanding (`max_outbuf`). A longer one is valid, its rest is ignored.
/// libtorrent writes as many bytes as its reorder buffer spans, not a multiple of
/// four, and more than 32 when it misses an old packet.
pub const sack_bitmask_max: u8 = 64;

pub const SelectiveAck = struct {
    /// Next extension type.
    next_extension: Extension,
    /// Bitmask length in bytes. BEP 29 asks for a multiple of 4, and we send that.
    len: u8,
    bitmask: [sack_bitmask_max]u8 = @as([sack_bitmask_max]u8, @splat(0)),

    /// Minimum overhead: 2 bytes header + 4 bytes bitmask.
    pub const min_size: usize = 6;

    pub fn encode(self: SelectiveAck, buf: []u8) usize {
        if (buf.len < 2 + self.len) return 0;
        buf[0] = @backingInt(self.next_extension);
        buf[1] = self.len;
        @memcpy(buf[2 .. 2 + self.len], self.bitmask[0..self.len]);
        return 2 + @as(usize, self.len);
    }

    pub fn decode(buf: []const u8) ?SelectiveAck {
        if (buf.len < 2) return null;
        const len = buf[1];
        if (len == 0) return null;
        if (buf.len < 2 + @as(usize, len)) return null;
        var sack = SelectiveAck{
            .next_extension = @fromBackingInt(@intCast(buf[0])),
            .len = @min(len, sack_bitmask_max),
        };
        @memcpy(sack.bitmask[0..sack.len], buf[2..][0..sack.len]);
        return sack;
    }

    /// Check whether the bit for sequence number (ack_nr + 2 + bit_index)
    /// is set in the bitmask.
    pub fn isAcked(self: *const SelectiveAck, bit_index: u16) bool {
        const byte_idx = bit_index / 8;
        const bit_idx: u3 = @intCast(bit_index % 8);
        if (byte_idx >= self.len) return false;
        // BEP 29: bit 0 of byte 0 = ack_nr+2, bit 1 = ack_nr+3, ...
        return (self.bitmask[byte_idx] & (@as(u8, 1) << bit_idx)) != 0;
    }

    /// Set the bit for a given index.
    pub fn setBit(self: *SelectiveAck, bit_index: u16) void {
        const byte_idx = bit_index / 8;
        const bit_idx: u3 = @intCast(bit_index % 8);
        if (byte_idx >= self.len) return;
        self.bitmask[byte_idx] |= (@as(u8, 1) << bit_idx);
    }
};

/// SACK bitmask bytes carried by ACK packets we generate. Thirty-two bytes
/// cover the full local reorder window (`ack_nr + 2` through `ack_nr + 257`).
pub const ack_sack_bytes: u8 = 32;
pub const max_ack_size: usize = Header.size + 2 + ack_sack_bytes;

/// Circular sequence number comparison (16-bit wrapping).
/// Returns true if `a` is less than `b` in the circular sequence space.
pub fn seqLessThan(a: u16, b: u16) bool {
    // a < b if the signed difference (a - b) is negative,
    // i.e., the subtraction wraps past the halfway point.
    const diff: i16 = @bitCast(a -% b);
    return diff < 0;
}

/// Circular sequence number difference: a - b (signed, wrapping).
pub fn seqDiff(a: u16, b: u16) i16 {
    return @bitCast(a -% b);
}

/// uTP connection states.
pub const State = enum {
    idle,
    syn_sent,
    syn_recv,
    connected,
    fin_sent,
    closed,
    reset,
};

/// Maximum number of out-of-order packets we buffer.
pub const max_reorder_buf = 256;

/// Maximum number of unacknowledged outbound packets retained for
/// retransmission. This is a per-socket bound on dynamic storage, not inline
/// socket footprint.
pub const max_outbuf: usize = 512;

/// Default receive window size advertised (1 MiB, matching libtorrent's default).
pub const default_recv_window: u32 = 1024 * 1024;

/// RTO bounds.
const default_min_rto_us: u32 = 500_000; // 500 ms
const max_rto_us: u32 = 60_000_000; // 60 s
const initial_rto_us: u32 = 1_000_000; // 1 s
/// How long a closed window stays without a probe. Nobody else may tell that it
/// is open again: libtorrent sends no window update when its reader catches up.
const max_probe_interval_us: u32 = 5_000_000;
/// So many later packets arrived, or duplicate ACKs, that a packet counts as lost.
const loss_threshold = 3;
/// A window from a packet that seems older counts after all when the one we have
/// is as old as this. The timestamps wrap around after 71 minutes.
const window_lifetime_us: u32 = 10_000_000;
pub const default_connect_timeout_us: u32 = 3_000_000; // 3 s, matching libtorrent's default

/// Maximum payload size per uTP packet (MTU - IP - UDP - uTP header).
pub const max_payload: u16 = 1400 - Header.size;
pub const max_datagram: usize = Header.size + max_payload;

/// An outbound packet waiting for acknowledgement.
/// Stores a packet-pool handle to the full datagram for retransmission.
/// `UtpSocket.out_buf` owns the handle until ACK/SACK cleanup or teardown.
pub const OutPacket = struct {
    seq_nr: u16 = 0,
    handle: ?UtpPacketHandle = null,
    packet_len: u16 = 0,
    /// Length of the payload portion (excluding header).
    payload_len: u16 = 0,
    send_time_us: u32 = 0,
    retransmit_count: u8 = 0,
    acked: bool = false,
    /// Whether this packet counts as lost and waits to be sent again. It is not in
    /// flight then.
    needs_resend: bool = false,

    pub fn datagram(self: *OutPacket) ?[]u8 {
        if (self.packet_len == 0) return null;
        const handle = self.handle orelse return null;
        return handle.buf[0..self.packet_len];
    }

    /// Return retained packet storage after ACK/SACK cleanup or socket teardown.
    pub fn deinit(self: *OutPacket, pool: ?*UtpPacketPool) void {
        if (self.handle) |handle| {
            if (pool) |p| p.free(handle);
        }
        self.handle = null;
        self.packet_len = 0;
    }
};

/// An entry in the receive reorder buffer.
///
/// `data` is an owned heap-allocated copy of the payload — the source
/// buffer (`event_loop.utp_recv_buf`) is reused on every datagram, so a
/// borrowed slice would be a use-after-free by the time the gap is
/// filled and the deliverer reads it back. `bufferReorder` allocates,
/// `deliverReordered` transfers ownership to `ReorderState.delivered_payloads`,
/// and `deinit` cleans up any leftover slots.
pub const ReorderEntry = struct {
    seq_nr: u16,
    data: ?[]u8 = null,
    present: bool = false,
};

/// Cold receive-side state for sockets that actually saw out-of-order data.
///
/// Kept behind a pointer on `UtpSocket` so an ordinary in-order socket stays
/// small (well under 1 KiB) and its ACK path (`buildSelectiveAck`) does no
/// reorder scan at all.
pub const ReorderState = struct {
    reorder_buf: [max_reorder_buf]ReorderEntry = @as([max_reorder_buf]ReorderEntry, @splat(.{ .seq_nr = 0, .data = null, .present = false })),
    /// Number of entries in `reorder_buf` with `present == true`.
    reorder_count: u16 = 0,

    /// Owned copies of the most recent batch of reorder-buffered payloads
    /// flushed by `deliverReordered`. The slices in `ProcessResult.reorder_data`
    /// reference these. Freed at the start of the next `deliverReordered`
    /// call (so the caller can read them during result handling) and on
    /// `UtpSocket.deinit`.
    delivered_payloads: [max_reorder_buf]?[]u8 = @as([max_reorder_buf]?[]u8, @splat(null)),
    delivered_count: u16 = 0,
};

/// uTP socket: represents one logical connection, identified by
/// connection_id on a shared UDP socket.
pub const UtpSocket = struct {
    state: State = .idle,

    /// Our connection_id for receiving (initiator: random R, recv_id = R,
    /// send_id = R+1). For the peer these are swapped.
    recv_id: u16 = 0,
    send_id: u16 = 0,

    /// Sequence numbers.
    seq_nr: u16 = 1,
    ack_nr: u16 = 0,

    /// Remote peer's advertised receive window in bytes.
    peer_wnd_size: u32 = default_recv_window,
    /// When the peer sent that, by its clock, and when it arrived, by ours.
    peer_wnd_sent_us: u32 = 0,
    peer_wnd_time_us: ?u32 = null,

    /// Our advertised receive window.
    recv_wnd_size: u32 = default_recv_window,

    /// Bytes currently buffered for delivery (used to calculate our window).
    recv_buf_bytes: u32 = 0,

    /// LEDBAT congestion control state.
    ledbat: Ledbat = Ledbat.init(),
    settings: UtpSettings = .{},

    /// Timestamp of the last packet we received (microseconds).
    last_recv_timestamp: u32 = 0,
    /// Our timestamp when we received it.
    last_recv_time: u32 = 0,

    /// RTT estimator (Karn's algorithm).
    srtt: u32 = 0,
    rttvar: u32 = 0,
    rto: u32 = initial_rto_us,
    rtt_initialized: bool = false,

    /// Outbound packet buffer, ordered by uTP sequence number from
    /// `out_seq_start`. It is bounded by `max_outbuf` but allocated on demand
    /// so idle sockets do not reserve retransmit storage.
    out_buf: std.ArrayList(OutPacket) = .empty,
    out_buf_head: usize = 0,
    /// Sequence number of the oldest unacknowledged packet.
    out_seq_start: u16 = 1,
    /// Sum of `packetWireSize` over packets in `out_buf[out_buf_head..]` that
    /// are neither acknowledged nor waiting to be sent again. Kept
    /// incrementally so `outstanding()` is O(1) on the send path.
    bytes_in_flight: u32 = 0,
    /// Count of packets in `out_buf[out_buf_head..]` waiting to be sent again.
    resend_pending_count: u16 = 0,

    /// Cold receive reorder state, allocated on the first out-of-order packet.
    /// `null` on sockets that only ever received in-order data.
    reorder: ?*ReorderState = null,

    /// Ordered application byte-stream data waiting for congestion/window
    /// space. `utp_handler` drains this into DATA packets as ACKs open
    /// capacity; keeping it here preserves uTP stream ordering across
    /// multiple peer-wire messages.
    pending_send: std.ArrayList(u8) = std.ArrayList(u8).empty,
    pending_send_offset: usize = 0,

    /// Duplicate ACK counter for fast retransmit.
    dup_ack_count: u8 = 0,
    /// The next sequence number when the congestion window was last cut for a loss.
    /// Losses before it belong to the same event.
    window_cut_at: ?u16 = null,

    /// Since when we wait for an ACK of the first packet that is outstanding, or for
    /// the peer to open its window. A timeout starts it again.
    timer_start_us: u32 = 0,
    /// Timeouts in a row without an ACK of something new.
    timeouts: u8 = 0,
    /// Those of them that count against the resend limit. While its window is
    /// closed, a peer that answers is alive although it accepts nothing.
    unanswered_timeouts: u8 = 0,
    /// The window is closed, and one byte may go out to ask if it still is.
    may_probe: bool = false,

    /// Timestamp of the last packet we sent.
    last_send_time_us: u32 = 0,
    /// Timestamp of the original outbound SYN. Retransmits update
    /// `last_send_time_us`, but the connect deadline is measured from
    /// the first SYN just like libtorrent's unconfirmed uTP timeout.
    connect_started_us: ?u32 = null,
    /// Set when retransmission timeout handling decided the configured
    /// resend limit has been exceeded and the manager should reset/close.
    timeout_close_pending: bool = false,

    /// Remote address (set on connect/accept).
    remote_addr: net.Address = undefined,

    /// Allocator for owned packet buffers in the retransmission buffer.
    allocator: ?std.mem.Allocator = null,
    packet_pool: ?*UtpPacketPool = null,

    // ── Public API ───────────────────────────────────────

    /// Free all owned outbound packet buffers and any in-flight reorder
    /// buffer storage. Call on socket teardown.
    pub fn deinit(self: *UtpSocket) void {
        self.bytes_in_flight = 0;
        self.resend_pending_count = 0;
        const alloc = self.allocator orelse return;
        for (self.out_buf.items) |*pkt| pkt.deinit(self.packet_pool);
        self.out_buf.deinit(alloc);
        if (self.reorder) |r| {
            for (&r.reorder_buf) |*entry| {
                if (entry.data) |buf| {
                    alloc.free(buf);
                    entry.data = null;
                }
                entry.present = false;
            }
            for (r.delivered_payloads[0..r.delivered_count]) |maybe| {
                if (maybe) |buf| alloc.free(buf);
            }
            r.delivered_count = 0;
            r.reorder_count = 0;
            alloc.destroy(r);
            self.reorder = null;
        }
        self.pending_send.deinit(alloc);
        self.pending_send_offset = 0;
    }

    pub fn applySettings(self: *UtpSocket, settings: UtpSettings) void {
        self.settings = settings;
        self.ledbat = Ledbat.initWithTargetDelay(settings.targetDelayUs());
        self.rto = @max(initial_rto_us, settings.minTimeoutUs());
    }

    /// Begin an outbound connection. Generates a SYN packet and stores
    /// it in the outbound buffer for retransmission on timeout.
    /// Returns the encoded SYN packet to send.
    ///
    /// `random` is the daemon-wide CSPRNG (`runtime.Random`). The uTP
    /// connection-id is a 16-bit collision-avoidance token, not a
    /// security primitive — the protocol tolerates collisions — but
    /// it goes through the same daemon-wide source for sim
    /// determinism.
    pub fn connect(self: *UtpSocket, random: *Random, now_us: u32) ![Header.size]u8 {
        // Generate random connection_id.
        var rng_buf: [2]u8 = undefined;
        random.bytes(&rng_buf);
        const conn_id = std.mem.readInt(u16, &rng_buf, .little);

        self.recv_id = conn_id;
        self.send_id = conn_id +% 1;
        self.seq_nr = 1;
        self.state = .syn_sent;
        self.connect_started_us = now_us;

        const hdr = Header{
            .packet_type = .st_syn,
            .extension = .none,
            .connection_id = self.recv_id,
            .timestamp_us = now_us,
            .timestamp_diff_us = 0,
            .wnd_size = self.recv_wnd_size,
            .seq_nr = self.seq_nr,
            .ack_nr = 0,
        };

        const encoded = hdr.encode();

        // Store SYN in outbound buffer for retransmission.
        _ = try self.storePacket(self.seq_nr, &encoded, &.{}, 0, now_us);

        self.seq_nr +%= 1;
        self.last_send_time_us = now_us;
        return encoded;
    }

    /// Process a received SYN (called by the manager for inbound connections).
    /// Returns the SYN-ACK (ST_STATE) packet to send back.
    pub fn acceptSyn(self: *UtpSocket, syn: Header, now_us: u32) [Header.size]u8 {
        // For inbound connections: recv_id = syn.connection_id + 1,
        // send_id = syn.connection_id.
        self.recv_id = syn.connection_id +% 1;
        self.send_id = syn.connection_id;
        self.ack_nr = syn.seq_nr;
        self.seq_nr = 1;
        self.state = .connected;
        self.last_recv_timestamp = syn.timestamp_us;
        self.last_recv_time = now_us;

        const hdr = Header{
            .packet_type = .st_state,
            .extension = .none,
            .connection_id = self.send_id,
            .timestamp_us = now_us,
            .timestamp_diff_us = now_us -% syn.timestamp_us,
            .wnd_size = self.recv_wnd_size,
            .seq_nr = self.seq_nr,
            .ack_nr = self.ack_nr,
        };

        self.last_send_time_us = now_us;
        return hdr.encode();
    }

    /// Process a received packet. Returns an optional response packet
    /// to send (ACK, etc.) and any payload data delivered in order.
    pub fn processPacket(self: *UtpSocket, hdr: Header, payload: []const u8, now_us: u32) ProcessResult {
        return self.processPacketWithSack(hdr, payload, now_us, null);
    }

    pub fn processPacketWithSack(self: *UtpSocket, hdr: Header, payload: []const u8, now_us: u32, sack: ?SelectiveAck) ProcessResult {
        var result = ProcessResult{};

        // Update timestamps for delay measurement.
        self.last_recv_timestamp = hdr.timestamp_us;
        self.last_recv_time = now_us;
        self.updatePeerWindow(hdr, now_us);

        switch (hdr.packet_type) {
            .st_reset => {
                self.state = .reset;
                return result;
            },
            .st_syn => {
                // Duplicate SYN -- resend SYN-ACK.
                if (self.state == .connected or self.state == .syn_recv) {
                    result.setResponse(self.makeAckPacket(now_us));
                }
                return result;
            },
            .st_state => {
                // ACK-only packet.
                if (self.state == .syn_sent) {
                    // SYN-ACK received: complete handshake. ST_STATE does
                    // not consume receive sequence space, so expect the
                    // peer's first DATA at hdr.seq_nr.
                    self.ack_nr = hdr.seq_nr -% 1;
                    self.state = .connected;
                    self.connect_started_us = null;
                }
                self.processAck(hdr, sack, now_us);
                return result;
            },
            .st_data => {
                if (self.state != .connected and self.state != .fin_sent) return result;

                // Process ACK piggy-backed on data.
                self.processAck(hdr, sack, now_us);

                // Check if this is the next expected sequence number.
                if (hdr.seq_nr == self.ack_nr +% 1) {
                    self.ack_nr = hdr.seq_nr;
                    result.data = payload;
                    result.data_len = @intCast(payload.len);

                    // Deliver any buffered out-of-order packets.
                    result.reorder_delivered = self.deliverReordered(&result);
                } else if (seqLessThan(self.ack_nr +% 1, hdr.seq_nr)) {
                    // Future packet -- buffer for reordering.
                    self.bufferReorder(hdr.seq_nr, payload);
                }
                // else: old duplicate, ignore.

                result.setResponse(self.makeAckPacket(now_us));
                return result;
            },
            .st_fin => {
                if (self.state != .connected) return result;

                self.processAck(hdr, sack, now_us);
                // Data sent before the FIN may still be missing. Then only ACK what
                // we have: the peer sends the lost data and the FIN again.
                if (hdr.seq_nr == self.ack_nr +% 1) {
                    self.ack_nr = hdr.seq_nr;
                    self.state = .closed;
                }
                result.setResponse(self.makeAckPacket(now_us));
                return result;
            },
        }
    }

    pub fn outBufCount(self: *const UtpSocket) u16 {
        return @intCast(self.out_buf.items.len - self.out_buf_head);
    }

    pub fn outPacketForSeq(self: *UtpSocket, seq_nr: u16) ?*OutPacket {
        const offset = seqDiff(seq_nr, self.out_seq_start);
        if (offset < 0) return null;
        const idx: usize = self.out_buf_head + @as(usize, @intCast(offset));
        if (idx >= self.out_buf.items.len) return null;
        return &self.out_buf.items[idx];
    }

    /// Create a data packet header. The caller must pass the full datagram to
    /// `bufferSentPacket`; sequence state advances only after that retain step
    /// succeeds, so packet-pool pressure cannot create sequence gaps.
    /// Returns null if the send window is exhausted or the outbound buffer is full.
    pub fn createDataPacket(self: *UtpSocket, payload_len: u16, now_us: u32) ?[Header.size]u8 {
        const packet = self.prepareDataPacket(payload_len, now_us) orelse return null;
        if (packet.payload_len != payload_len) return null;
        return packet.header;
    }

    /// Pick the next stream fragment and encode its header against the same
    /// window. Sequence numbers advance only when bufferSentPacket succeeds.
    pub fn prepareDataPacket(self: *const UtpSocket, pending: usize, now_us: u32) ?struct {
        header: [Header.size]u8,
        payload_len: u16,
    } {
        const payload_len: u16 = @intCast(@min(pending, self.availablePayloadWindow()));
        if (payload_len == 0) return null;

        const hdr = Header{
            .packet_type = .st_data,
            .extension = .none,
            .connection_id = self.send_id,
            .timestamp_us = now_us,
            .timestamp_diff_us = self.timestampDiff(now_us),
            .wnd_size = self.advertisedWindow(),
            .seq_nr = self.seq_nr,
            .ack_nr = self.ack_nr,
        };

        return .{ .header = hdr.encode(), .payload_len = payload_len };
    }

    /// Buffer a sent data packet for retransmission. Must be called after
    /// createDataPacket with the full datagram (header + payload).
    /// This stores an owned copy so the original buffer can be reused.
    pub fn bufferSentPacket(self: *UtpSocket, seq_nr: u16, datagram: []const u8, payload_len: u16, now_us: u32) !void {
        _ = try self.bufferData(seq_nr, datagram, &.{}, payload_len, now_us);
    }

    /// Build the datagram once in the retransmit window, then lend it
    /// to the UDP send. Allocation failure must leave the stream intact.
    pub fn bufferData(self: *UtpSocket, seq_nr: u16, header: []const u8, body: []const u8, payload_len: u16, now_us: u32) !UtpPacketHandle {
        const handle = try self.storePacket(seq_nr, header, body, payload_len, now_us);
        if (seq_nr == self.seq_nr) {
            self.seq_nr +%= 1;
        }
        self.last_send_time_us = now_us;
        return handle;
    }

    /// Append bytes to the ordered application send queue. Returns the copy in
    /// the queue, which the caller may change before it sends anything.
    pub fn queueSendBytes(self: *UtpSocket, data: []const u8) ![]u8 {
        return self.queueSendParts(&.{data});
    }

    /// Reserve the whole frame before appending so a failed allocation
    /// cannot leave a header without its payload in the ordered stream.
    /// No part may alias pending_send, which can move when it grows.
    pub fn queueSendParts(self: *UtpSocket, parts: []const []const u8) ![]u8 {
        var total: usize = 0;
        for (parts) |part| total = try std.math.add(usize, total, part.len);
        if (total == 0) return &.{};
        const alloc = self.allocator orelse return error.NoAllocator;
        self.compactPendingSend();
        try self.reservePendingSend(alloc, total);
        const start = self.pending_send.items.len;
        for (parts) |part| self.pending_send.appendSliceAssumeCapacity(part);
        return self.pending_send.items[start..];
    }

    /// Return the not-yet-packetized application bytes.
    pub fn pendingSendSlice(self: *const UtpSocket) []const u8 {
        return self.pending_send.items[self.pending_send_offset..];
    }

    /// Mark bytes as packetized into uTP DATA packets.
    pub fn consumePendingSend(self: *UtpSocket, amount: usize) void {
        self.pending_send_offset += @min(amount, self.pendingSendSlice().len);
        // A drain only advances the cursor. Reclaim a partial prefix on
        // the next append, when the space could actually be used.
        if (self.pending_send_offset == self.pending_send.items.len) {
            self.pending_send.clearRetainingCapacity();
            self.pending_send_offset = 0;
        }
    }

    pub fn hasPendingSend(self: *const UtpSocket) bool {
        return self.pending_send_offset < self.pending_send.items.len;
    }

    /// Create a FIN packet to initiate graceful shutdown.
    pub fn createFinPacket(self: *UtpSocket, now_us: u32) !?[Header.size]u8 {
        if (self.state != .connected) return null;

        const hdr = Header{
            .packet_type = .st_fin,
            .extension = .none,
            .connection_id = self.send_id,
            .timestamp_us = now_us,
            .timestamp_diff_us = self.timestampDiff(now_us),
            .wnd_size = self.advertisedWindow(),
            .seq_nr = self.seq_nr,
            .ack_nr = self.ack_nr,
        };

        const encoded = hdr.encode();
        _ = try self.storePacket(self.seq_nr, &encoded, &.{}, 0, now_us);

        self.state = .fin_sent;
        self.seq_nr +%= 1;
        self.last_send_time_us = now_us;
        return encoded;
    }

    /// Create a RESET packet.
    pub fn createResetPacket(self: *UtpSocket, now_us: u32) [Header.size]u8 {
        self.state = .reset;

        const hdr = Header{
            .packet_type = .st_reset,
            .extension = .none,
            .connection_id = self.send_id,
            .timestamp_us = now_us,
            .timestamp_diff_us = self.timestampDiff(now_us),
            .wnd_size = 0,
            .seq_nr = self.seq_nr,
            .ack_nr = self.ack_nr,
        };

        return hdr.encode();
    }

    const Outstanding = struct { in_flight: u32 = 0, waits_for_resend: bool = false };

    fn packetWireSize(pkt: *const OutPacket) u32 {
        return @as(u32, pkt.payload_len) + @as(u32, Header.size);
    }

    fn markPacketAcked(self: *UtpSocket, pkt: *OutPacket) void {
        if (pkt.acked) return;
        if (pkt.needs_resend) {
            self.resend_pending_count -= 1;
            pkt.needs_resend = false;
        } else {
            self.bytes_in_flight -= packetWireSize(pkt);
        }
        pkt.acked = true;
    }

    fn markPacketNeedsResend(self: *UtpSocket, pkt: *OutPacket) void {
        if (pkt.acked or pkt.needs_resend) return;
        self.bytes_in_flight -= packetWireSize(pkt);
        self.resend_pending_count += 1;
        pkt.needs_resend = true;
    }

    fn markPacketResent(self: *UtpSocket, pkt: *OutPacket) void {
        std.debug.assert(!pkt.acked and pkt.needs_resend);
        self.resend_pending_count -= 1;
        self.bytes_in_flight += packetWireSize(pkt);
        pkt.needs_resend = false;
    }

    fn outstandingScan(self: *const UtpSocket) Outstanding {
        var result: Outstanding = .{};
        for (self.out_buf.items[self.out_buf_head..]) |*pkt| {
            if (pkt.acked) continue;
            if (pkt.needs_resend) {
                result.waits_for_resend = true;
            } else {
                result.in_flight += packetWireSize(pkt);
            }
        }
        return result;
    }

    fn assertOutstandingCounters(self: *const UtpSocket) void {
        if (comptime @import("builtin").mode == .debug or @import("builtin").mode == .safe) {
            const expected = self.outstandingScan();
            std.debug.assert(self.bytes_in_flight == expected.in_flight);
            std.debug.assert((self.resend_pending_count > 0) == expected.waits_for_resend);
        }
    }

    fn outstanding(self: *const UtpSocket) Outstanding {
        self.assertOutstandingCounters();
        return .{
            .in_flight = self.bytes_in_flight,
            .waits_for_resend = self.resend_pending_count > 0,
        };
    }

    /// Returns estimated bytes currently in flight (neither acknowledged nor lost).
    pub fn bytesInFlight(self: *const UtpSocket) u32 {
        return self.outstanding().in_flight;
    }

    /// What to look at when a connection moves nothing.
    pub const Snapshot = struct {
        state: State,
        /// The next packet that we send, and the first that the peer has not taken.
        next_seq: u16,
        first_unacked: u16,
        /// The last packet that we took from the peer.
        taken_seq: u16,
        peer_window: u32,
        /// Timeouts in a row, and since when the timer runs.
        timeouts: u8,
        timer_age_ms: u32,
        /// Since the peer sent anything.
        silence_ms: u32,
    };

    pub fn snapshot(self: *const UtpSocket, now_us: u32) Snapshot {
        return .{
            .state = self.state,
            .next_seq = self.seq_nr,
            .first_unacked = self.out_seq_start,
            .taken_seq = self.ack_nr,
            .peer_window = self.peer_wnd_size,
            .timeouts = self.timeouts,
            .timer_age_ms = (now_us -% self.timer_start_us) / 1000,
            .silence_ms = (now_us -% self.last_recv_time) / 1000,
        };
    }

    /// Maximum DATA payload that can be packetized right now without
    /// exceeding the peer receive window or local congestion window.
    pub fn availablePayloadWindow(self: *const UtpSocket) u16 {
        if (self.state != .connected) return 0;
        if (@as(usize, self.outBufCount()) >= max_outbuf) return 0;

        const now_outstanding = self.outstanding();
        // The peer needs those first, and they take the window too.
        if (now_outstanding.waits_for_resend) return 0;
        if (self.isWindowClosed()) return @intFromBool(self.may_probe and self.outBufCount() == 0);
        const effective_wnd = @min(self.ledbat.window(), self.peer_wnd_size);
        if (now_outstanding.in_flight >= effective_wnd) return 0;

        const available = effective_wnd - now_outstanding.in_flight;
        return @intCast(@min(@as(u32, max_payload), available));
    }

    /// The peer has no space for the next packet that it needs.
    fn isWindowClosed(self: *const UtpSocket) bool {
        const needed = if (self.outBufCount() > 0) self.out_buf.items[self.out_buf_head].payload_len else 1;
        return self.peer_wnd_size < needed;
    }

    /// Check if a retransmission timeout has elapsed. An idle connection has none.
    pub fn isTimedOut(self: *const UtpSocket, now_us: u32) bool {
        if (self.state == .idle or self.state == .closed or self.state == .reset) return false;
        const waits = self.outBufCount() > 0 or (self.hasPendingSend() and self.isWindowClosed());
        return waits and (now_us -% self.timer_start_us) >= self.rto;
    }

    /// True when an outbound SYN has not been confirmed inside the
    /// connection-establishment deadline. This intentionally ignores
    /// retransmit timestamps so a silent peer fails after the connect
    /// window instead of after exponential RTO backoff reaches the
    /// general connection teardown threshold.
    pub fn unconfirmedConnectTimedOut(self: *const UtpSocket, now_us: u32) bool {
        if (self.state != .syn_sent) return false;
        const started = self.connect_started_us orelse return false;
        return (now_us -% started) >= self.settings.connectTimeoutUs();
    }

    /// True when the next retransmission timeout should tear down the socket
    /// instead of scheduling another resend.
    pub fn shouldCloseAfterTimeout(self: *UtpSocket) bool {
        for (self.out_buf.items[self.out_buf_head..]) |*pkt| {
            if (pkt.acked) continue;
            return self.unanswered_timeouts >= self.resendLimitForPacket(pkt);
        }
        // Only a probe is due.
        return self.unanswered_timeouts >= self.settings.data_resends;
    }

    /// Handle a retransmission timeout event. Marks outstanding unacked
    /// packets for retransmission and applies exponential backoff.
    pub fn handleTimeout(self: *UtpSocket, now_us: u32) void {
        if (self.shouldCloseAfterTimeout()) {
            self.timeout_close_pending = true;
            self.state = .reset;
            self.assertOutstandingCounters();
            return;
        }

        const is_window_closed = self.isWindowClosed();
        // A closed window is not congestion.
        if (self.timeouts == 0 and !is_window_closed) self.ledbat.onTimeout();
        self.timeouts +|= 1;
        self.unanswered_timeouts +|= 1;
        self.rto = @min(self.rto *| 2, if (is_window_closed) max_probe_interval_us else max_rto_us);
        self.timer_start_us = now_us;
        self.may_probe = is_window_closed;
        self.dup_ack_count = 0;
        self.window_cut_at = self.seq_nr;
        self.markAllLost();
        self.assertOutstandingCounters();
    }

    /// Nothing of what we sent is in flight any more. `collectRetransmits` sends it
    /// again as fast as the window allows.
    fn markAllLost(self: *UtpSocket) void {
        for (self.out_buf.items[self.out_buf_head..]) |*pkt| {
            self.markPacketNeedsResend(pkt);
            // Keep the direct assignment that tests/mutants.zon seeds; it is
            // redundant after markPacketNeedsResend.
            if (!pkt.acked) {
                pkt.needs_resend = true;
            }
        }
        self.assertOutstandingCounters();
    }

    /// Collect packets that need retransmission. Returns the number of
    /// packets written to `out`. Each entry is the packet buffer slice
    /// that should be re-sent over UDP.
    pub fn collectRetransmits(self: *UtpSocket, out: []RetransmitEntry, now_us: u32) u16 {
        const window = @min(self.ledbat.window(), self.peer_wnd_size);
        const now_outstanding = self.outstanding();
        if (!now_outstanding.waits_for_resend) return 0;
        var in_flight = now_outstanding.in_flight;
        var count: u16 = 0;
        for (self.out_buf.items[self.out_buf_head..]) |*pkt| {
            if (count >= out.len) break;
            if (pkt.needs_resend and !pkt.acked) {
                const size = packetWireSize(pkt);
                // The first may always go: everything waits for it.
                const is_first = pkt.seq_nr == self.out_seq_start;
                if (!is_first and in_flight > 0 and in_flight + size > window) break;
                if (pkt.datagram()) |buf| {
                    // A late completion may still be reading this header.
                    // Keep the resend pending until the next timer tick.
                    if (self.packet_pool.?.isShared(pkt.handle.?)) continue;
                    // Refresh mutable header fields before retransmitting so
                    // resent DATA carries current ACK/window state.
                    std.mem.writeInt(u32, buf[4..8], now_us, .big);
                    std.mem.writeInt(u32, buf[8..12], self.timestampDiff(now_us), .big);
                    std.mem.writeInt(u32, buf[12..16], self.advertisedWindow(), .big);
                    std.mem.writeInt(u16, buf[18..20], self.ack_nr, .big);
                    out[count] = .{ .data = buf, .seq_nr = pkt.seq_nr, .handle = pkt.handle.? };
                    self.markPacketResent(pkt);
                    pkt.retransmit_count +|= 1;
                    pkt.send_time_us = now_us;
                    if (is_first) self.timer_start_us = now_us;
                    in_flight += size;
                    count += 1;
                }
            }
        }
        if (count > 0) {
            self.last_send_time_us = now_us;
        }
        self.assertOutstandingCounters();
        return count;
    }

    // ── Internal ─────────────────────────────────────────

    /// Late packets must not bring back an old window: when it was closed, nothing
    /// might open it again.
    fn updatePeerWindow(self: *UtpSocket, hdr: Header, now_us: u32) void {
        if (hdr.packet_type == .st_reset) return;
        if (self.peer_wnd_time_us) |time| {
            const is_older = @as(i32, @bitCast(hdr.timestamp_us -% self.peer_wnd_sent_us)) < 0;
            if (is_older and now_us -% time < window_lifetime_us) return;
        }
        const was_closed = self.isWindowClosed();
        self.peer_wnd_size = hdr.wnd_size;
        self.peer_wnd_sent_us = hdr.timestamp_us;
        self.peer_wnd_time_us = now_us;
        if (self.isWindowClosed()) {
            self.unanswered_timeouts = 0;
        } else if (was_closed and self.timeouts > 0) {
            // It dropped what we sent meanwhile, so do not wait for the timeout.
            self.endBackoff();
            self.timer_start_us = now_us;
            self.markAllLost();
        }
        self.assertOutstandingCounters();
    }

    fn endBackoff(self: *UtpSocket) void {
        self.timeouts = 0;
        self.unanswered_timeouts = 0;
        self.may_probe = false;
        self.rto = self.estimatedRto();
    }

    fn processAck(self: *UtpSocket, hdr: Header, sack: ?SelectiveAck, now_us: u32) void {
        const ack_nr = hdr.ack_nr;
        // It cannot have what we have not sent.
        if (seqLessThan(self.seq_nr -% 1, ack_nr)) return;

        // Walk through outbuf and mark acked packets.
        var newly_acked_bytes: u32 = 0;
        var newest_send_time_us: u32 = 0;
        var has_rtt = true;
        for (self.out_buf.items[self.out_buf_head..]) |*pkt| {
            const is_acked = if (!seqLessThan(ack_nr, pkt.seq_nr))
                true
            else if (sack) |*s| is_acked: {
                const bit_index = seqDiff(pkt.seq_nr, ack_nr +% 2);
                break :is_acked bit_index >= 0 and s.isAcked(@intCast(bit_index));
            } else break;
            if (!is_acked or pkt.acked) continue;

            // Karn: the answer to a packet that was sent twice tells nothing. The
            // others in the same ACK may have waited for that one.
            if (pkt.retransmit_count > 0 or pkt.needs_resend) has_rtt = false;
            newest_send_time_us = pkt.send_time_us;
            self.markPacketAcked(pkt);
            newly_acked_bytes += packetWireSize(pkt);
            // Free the owned packet buffer now that it is acked.
            pkt.deinit(self.packet_pool);
        }
        const first_unacked = self.out_seq_start;
        self.dropAcked();
        // An ACK of later packets does not start it again: when the first one is
        // lost twice, only the timeout finds that.
        if (self.out_seq_start != first_unacked) self.timer_start_us = now_us;

        if (newly_acked_bytes > 0) {
            if (has_rtt) self.updateRtt(now_us -% newest_send_time_us);
            self.ledbat.onAck(newly_acked_bytes, hdr.timestamp_diff_us, now_us);
            self.dup_ack_count = 0;
            self.endBackoff();
        } else if (hdr.packet_type == .st_state and self.outBufCount() > 0 and ack_nr +% 1 == self.out_seq_start) {
            // DATA does not count: a peer that sends us a lot repeats its ACK in
            // each packet, whatever happens to ours.
            self.dup_ack_count +|= 1;
        }
        if (sack != null or self.dup_ack_count >= loss_threshold) self.detectLosses();
        self.assertOutstandingCounters();
    }

    fn dropAcked(self: *UtpSocket) void {
        while (self.outBufCount() > 0 and self.out_buf.items[self.out_buf_head].acked) {
            self.out_seq_start +%= 1;
            self.out_buf_head += 1;
        }
        self.compactOutBuf();
        if (self.window_cut_at) |cut_at| {
            if (!seqLessThan(self.out_seq_start, cut_at)) self.window_cut_at = null;
        }
        self.assertOutstandingCounters();
    }

    /// Find packets that later ones have overtaken. Each is sent again only once
    /// for that; if it is lost once more, the timeout finds it.
    fn detectLosses(self: *UtpSocket) void {
        const packets = self.out_buf.items[self.out_buf_head..];
        var arrived_later: u32 = 0;
        var i = packets.len;
        while (i > 0) {
            i -= 1;
            const pkt = &packets[i];
            if (pkt.acked) {
                arrived_later += 1;
                continue;
            }
            const is_lost = arrived_later >= loss_threshold or (i == 0 and self.dup_ack_count >= loss_threshold);
            if (!is_lost or pkt.needs_resend or pkt.retransmit_count > 0) continue;
            self.markPacketNeedsResend(pkt);
            const is_same_event = if (self.window_cut_at) |cut_at| seqLessThan(pkt.seq_nr, cut_at) else false;
            if (!is_same_event) {
                self.ledbat.onLoss();
                self.window_cut_at = self.seq_nr;
            }
        }
        if (self.dup_ack_count >= loss_threshold) self.dup_ack_count = 0;
        self.assertOutstandingCounters();
    }

    fn updateRtt(self: *UtpSocket, rtt_us: u32) void {
        if (!self.rtt_initialized) {
            self.srtt = rtt_us;
            self.rttvar = rtt_us / 2;
            self.rtt_initialized = true;
        } else {
            // RFC 6298 smoothed RTT.
            const diff = if (rtt_us > self.srtt) rtt_us - self.srtt else self.srtt - rtt_us;
            self.rttvar = @intCast((3 * @as(u64, self.rttvar) + diff) / 4);
            self.srtt = @intCast((7 * @as(u64, self.srtt) + rtt_us) / 8);
        }

        self.rto = self.estimatedRto();
    }

    /// RTO = SRTT + 4 * RTTVAR, clamped.
    fn estimatedRto(self: *const UtpSocket) u32 {
        if (!self.rtt_initialized) return @max(initial_rto_us, self.settings.minTimeoutUs());
        return @min(@max(self.srtt +| 4 *| self.rttvar, self.settings.minTimeoutUs()), max_rto_us);
    }

    pub fn makeAck(self: *UtpSocket, now_us: u32) [Header.size]u8 {
        const packet = self.makeAckPacket(now_us);
        var header: [Header.size]u8 = undefined;
        @memcpy(&header, packet.bytes[0..Header.size]);
        return header;
    }

    pub fn makeAckPacket(self: *UtpSocket, now_us: u32) AckPacket {
        var packet = AckPacket{};
        const sack = self.buildSelectiveAck();
        const hdr = Header{
            .packet_type = .st_state,
            .extension = if (sack != null) .selective_ack else .none,
            .connection_id = self.send_id,
            .timestamp_us = now_us,
            .timestamp_diff_us = self.timestampDiff(now_us),
            .wnd_size = self.advertisedWindow(),
            .seq_nr = self.seq_nr,
            .ack_nr = self.ack_nr,
        };
        const encoded = hdr.encode();
        @memcpy(packet.bytes[0..Header.size], &encoded);
        packet.len = Header.size;
        if (sack) |s| {
            packet.len += @intCast(s.encode(packet.bytes[Header.size..]));
        }
        return packet;
    }

    fn buildSelectiveAck(self: *const UtpSocket) ?SelectiveAck {
        const r = self.reorder orelse return null;
        if (r.reorder_count == 0) return null;
        var sack = SelectiveAck{
            .next_extension = .none,
            .len = ack_sack_bytes,
        };
        var any = false;
        for (r.reorder_buf) |entry| {
            if (!entry.present) continue;
            const bit_index = seqDiff(entry.seq_nr, self.ack_nr +% 2);
            if (bit_index < 0) continue;
            const bit_u16: u16 = @intCast(bit_index);
            if (bit_u16 >= @as(u16, sack.len) * 8) continue;
            sack.setBit(bit_u16);
            any = true;
        }
        return if (any) sack else null;
    }

    fn timestampDiff(self: *const UtpSocket, now_us: u32) u32 {
        _ = now_us;
        if (self.last_recv_time == 0) return 0;
        return self.last_recv_time -% self.last_recv_timestamp;
    }

    fn resendLimitForPacket(self: *UtpSocket, pkt: *OutPacket) u8 {
        const data = pkt.datagram() orelse return self.settings.data_resends;
        if (data.len < Header.size) return self.settings.data_resends;
        const hdr = Header.decode(data[0..Header.size]) orelse return self.settings.data_resends;
        return switch (hdr.packet_type) {
            .st_syn => self.settings.syn_resends,
            .st_fin => self.settings.fin_resends,
            else => self.settings.data_resends,
        };
    }

    fn advertisedWindow(self: *const UtpSocket) u32 {
        if (self.recv_buf_bytes >= self.recv_wnd_size) return 0;
        return self.recv_wnd_size - self.recv_buf_bytes;
    }

    /// Store a packet in the outbound buffer for retransmission.
    /// `header_data` is the encoded header (or full datagram for control packets).
    /// `payload_len` is the length of payload following the header (0 for control).
    fn storePacket(self: *UtpSocket, seq_nr: u16, header_data: []const u8, body: []const u8, payload_len: u16, now_us: u32) !UtpPacketHandle {
        if (@as(usize, self.outBufCount()) >= max_outbuf) return error.OutboundBufferFull;
        if (header_data.len > max_datagram or body.len > max_datagram - header_data.len) return error.DatagramTooLarge;
        const alloc = self.allocator orelse return error.NoAllocator;
        const pool = self.packet_pool orelse return error.PacketPoolUnavailable;
        if (self.outBufCount() == 0) {
            self.out_buf.clearRetainingCapacity();
            self.out_buf_head = 0;
            self.out_seq_start = seq_nr;
            self.timer_start_us = now_us;
        }

        const handle = try pool.alloc(header_data.len + body.len);
        errdefer pool.free(handle);
        @memcpy(handle.bytes()[0..header_data.len], header_data);
        @memcpy(handle.bytes()[header_data.len..], body);

        const packet = OutPacket{
            .seq_nr = seq_nr,
            .handle = handle,
            .packet_len = @intCast(handle.len),
            .payload_len = payload_len,
            .send_time_us = now_us,
        };
        try self.out_buf.append(alloc, packet);
        self.bytes_in_flight += packetWireSize(&packet);
        self.may_probe = false;
        self.assertOutstandingCounters();
        return handle;
    }

    fn compactOutBuf(self: *UtpSocket) void {
        if (self.out_buf_head == 0) return;
        if (self.out_buf_head >= self.out_buf.items.len) {
            self.out_buf.clearRetainingCapacity();
            self.out_buf_head = 0;
            return;
        }
        if (self.out_buf_head < 64 and self.out_buf_head * 2 < self.out_buf.items.len) return;
        const remaining = self.out_buf.items[self.out_buf_head..];
        std.mem.copyForwards(OutPacket, self.out_buf.items[0..remaining.len], remaining);
        self.out_buf.shrinkRetainingCapacity(remaining.len);
        self.out_buf_head = 0;
    }

    const compact_threshold = 64 * 1024;

    fn reservePendingSend(self: *UtpSocket, alloc: std.mem.Allocator, total: usize) !void {
        if (total <= self.pending_send.capacity - self.pending_send.items.len) return;
        const needed = try std.math.add(usize, self.pending_send.items.len, total);
        if (needed <= compact_threshold) return self.pending_send.ensureUnusedCapacity(alloc, total);

        // Piece bursts tend to be powers of two. Allow room for framing
        // and the consumed prefix that the cursor has yet to reclaim.
        const burst = try std.math.ceilPowerOfTwo(usize, @max(compact_threshold, needed - compact_threshold));
        try self.pending_send.ensureTotalCapacityPrecise(alloc, burst + compact_threshold);
    }

    fn compactPendingSend(self: *UtpSocket) void {
        if (self.pending_send_offset == 0) return;
        if (self.pending_send_offset < compact_threshold and self.pending_send_offset * 2 < self.pending_send.items.len) {
            return;
        }
        const remaining = self.pending_send.items[self.pending_send_offset..];
        std.mem.copyForwards(u8, self.pending_send.items[0..remaining.len], remaining);
        self.pending_send.shrinkRetainingCapacity(remaining.len);
        self.pending_send_offset = 0;
    }

    fn bufferReorder(self: *UtpSocket, seq: u16, data: []const u8) void {
        // Reject too-far-future packets (outside the reorder window).
        const offset = seqDiff(seq, self.ack_nr +% 1);
        if (offset <= 0 or offset >= max_reorder_buf) return;
        // Must index by absolute `seq % max_reorder_buf` so `deliverReordered`
        // can find the slot when the gap is filled. Indexing by `offset`
        // (the prior bug) hides entries from the deliverer because
        // `next_seq % max_reorder_buf` does not equal
        // `(next_seq - ack_nr - 1) % max_reorder_buf` in the general case.
        const idx: usize = seq % max_reorder_buf;

        const alloc = self.allocator orelse return;

        const r = self.reorder orelse blk: {
            const created = alloc.create(ReorderState) catch return;
            created.* = .{};
            self.reorder = created;
            break :blk created;
        };

        // A duplicate of the sequence we already hold is a no-op. Do not
        // free or reallocate it: it is already SACKed, and an allocation
        // failure here would otherwise drop valid data and stall the stream.
        if (r.reorder_buf[idx].present and r.reorder_buf[idx].seq_nr == seq) return;

        // Copy the payload into per-slot owned storage before touching any
        // prior occupant. The source slice points into
        // `event_loop.utp_recv_buf`, which is reused on every datagram — a
        // borrowed slice would be a use-after-free by the time the gap is
        // filled and the deliverer reads it. Allocating first also means OOM
        // leaves the existing slot and `reorder_count` intact.
        const owned = alloc.alloc(u8, data.len) catch return;
        @memcpy(owned, data);

        // Free any stale occupant of this slot (a different sequence number).
        if (r.reorder_buf[idx].data) |old| {
            alloc.free(old);
            r.reorder_buf[idx].data = null;
        }
        if (r.reorder_buf[idx].present) {
            r.reorder_buf[idx].present = false;
            r.reorder_count -= 1;
        }

        r.reorder_buf[idx] = .{
            .seq_nr = seq,
            .data = owned,
            .present = true,
        };
        r.reorder_count += 1;
    }

    fn deliverReordered(self: *UtpSocket, result: *ProcessResult) u16 {
        const r = self.reorder orelse return 0;
        // Free the previous batch's delivered payloads even when nothing is
        // currently buffered. Slices the caller received via
        // `ProcessResult.reorder_data` are valid up to (but not including)
        // the next `deliverReordered` call on the same socket — that's the
        // contract documented on `ProcessResult`.
        if (self.allocator) |alloc| {
            for (r.delivered_payloads[0..r.delivered_count]) |maybe| {
                if (maybe) |buf| alloc.free(buf);
            }
        }
        @memset(r.delivered_payloads[0..r.delivered_count], null);
        r.delivered_count = 0;
        if (r.reorder_count == 0) return 0;

        var count: u16 = 0;
        while (count < max_reorder_buf and r.reorder_count > 0) {
            const next_seq = self.ack_nr +% 1;
            const idx: usize = next_seq % max_reorder_buf;
            if (!r.reorder_buf[idx].present or r.reorder_buf[idx].seq_nr != next_seq) break;
            self.ack_nr = next_seq;
            // Transfer ownership: the slice stays alive in
            // `delivered_payloads` so the caller can read it through
            // `result.reorder_data` for the duration of result handling.
            const owned = r.reorder_buf[idx].data;
            r.delivered_payloads[count] = owned;
            r.reorder_buf[idx].data = null;
            r.reorder_buf[idx].present = false;
            r.reorder_count -= 1;
            count += 1;
        }
        r.delivered_count = count;
        if (count > 0) result.reorder_data = r.delivered_payloads[0..count];
        return count;
    }
};

/// Result of processing an incoming packet.
pub const ProcessResult = struct {
    /// Optional response packet (ACK) to send back.
    response: ?[max_ack_size]u8 = null,
    response_len: u8 = 0,
    /// Delivered in-order payload data (slice into the input buffer).
    data: ?[]const u8 = null,
    /// Length of delivered data.
    data_len: u16 = 0,
    /// Number of additional packets delivered from the reorder buffer.
    reorder_delivered: u16 = 0,
    /// Slices to the payloads delivered from the reorder buffer.
    /// Indexed `[0, reorder_delivered)`, in ascending sequence order.
    /// Each slice references socket-owned storage
    /// (`ReorderState.delivered_payloads`) and remains valid until the next
    /// call to `processPacket` on the same socket, after which the storage
    /// may be freed and reused. Empty when nothing was delivered.
    /// The caller must consume (or copy) these payloads before the next
    /// processPacket invocation, or before the socket is destroyed.
    reorder_data: []const ?[]u8 = &.{},

    pub fn setResponse(self: *ProcessResult, packet: AckPacket) void {
        self.response = packet.bytes;
        self.response_len = packet.len;
    }
};

pub const AckPacket = struct {
    bytes: [max_ack_size]u8 = @as([max_ack_size]u8, @splat(0)),
    len: u8 = Header.size,

    pub fn fromHeader(header: [Header.size]u8) AckPacket {
        var packet = AckPacket{};
        @memcpy(packet.bytes[0..Header.size], &header);
        return packet;
    }
};

/// An entry returned by collectRetransmits -- a packet that needs resending.
pub const RetransmitEntry = struct {
    handle: UtpPacketHandle,
    /// Full datagram (header + payload) to re-send over UDP.
    data: []u8,
    seq_nr: u16,
};

// ── Tests ─────────────────────────────────────────────────

fn initTestPacketPool() !UtpPacketPool {
    return UtpPacketPool.init(std.testing.allocator, .{
        .initial_bytes = 512 * 1024,
        .max_bytes = 2 * 1024 * 1024,
        .mtu_slot_bytes = max_datagram,
    });
}

test "header encode/decode roundtrip" {
    const original = Header{
        .packet_type = .st_data,
        .extension = .none,
        .connection_id = 0x1234,
        .timestamp_us = 1_000_000,
        .timestamp_diff_us = 50_000,
        .wnd_size = 65536,
        .seq_nr = 100,
        .ack_nr = 99,
    };

    const encoded = original.encode();
    const decoded = Header.decode(&encoded) orelse return error.DecodeFailed;

    try std.testing.expectEqual(original.packet_type, decoded.packet_type);
    try std.testing.expectEqual(original.extension, decoded.extension);
    try std.testing.expectEqual(original.connection_id, decoded.connection_id);
    try std.testing.expectEqual(original.timestamp_us, decoded.timestamp_us);
    try std.testing.expectEqual(original.timestamp_diff_us, decoded.timestamp_diff_us);
    try std.testing.expectEqual(original.wnd_size, decoded.wnd_size);
    try std.testing.expectEqual(original.seq_nr, decoded.seq_nr);
    try std.testing.expectEqual(original.ack_nr, decoded.ack_nr);
}

test "header decode rejects wrong version" {
    var buf = (Header{
        .packet_type = .st_data,
        .extension = .none,
        .connection_id = 0,
        .timestamp_us = 0,
        .timestamp_diff_us = 0,
        .wnd_size = 0,
        .seq_nr = 0,
        .ack_nr = 0,
    }).encode();

    // Corrupt version to 2.
    buf[0] = (buf[0] & 0xF0) | 2;
    try std.testing.expect(Header.decode(&buf) == null);
}

test "header decode rejects short buffer" {
    const buf = @as([10]u8, @splat(0));
    try std.testing.expect(Header.decode(&buf) == null);
}

test "header encodes all packet types" {
    inline for (@typeInfo(PacketType).@"enum".field_values) |field_value| {
        const pt: PacketType = @fromBackingInt(@intCast(field_value));
        const hdr = Header{
            .packet_type = pt,
            .extension = .none,
            .connection_id = 42,
            .timestamp_us = 0,
            .timestamp_diff_us = 0,
            .wnd_size = 0,
            .seq_nr = 0,
            .ack_nr = 0,
        };
        const encoded = hdr.encode();
        const decoded = Header.decode(&encoded) orelse return error.DecodeFailed;
        try std.testing.expectEqual(pt, decoded.packet_type);
    }
}

test "header type_ver byte layout" {
    const hdr = Header{
        .packet_type = .st_syn,
        .extension = .none,
        .connection_id = 0,
        .timestamp_us = 0,
        .timestamp_diff_us = 0,
        .wnd_size = 0,
        .seq_nr = 0,
        .ack_nr = 0,
    };
    const encoded = hdr.encode();
    // SYN = 4, version = 1, so type_ver = 0x41.
    try std.testing.expectEqual(@as(u8, 0x41), encoded[0]);
}

test "header connection_id big-endian" {
    const hdr = Header{
        .packet_type = .st_data,
        .extension = .none,
        .connection_id = 0xABCD,
        .timestamp_us = 0,
        .timestamp_diff_us = 0,
        .wnd_size = 0,
        .seq_nr = 0,
        .ack_nr = 0,
    };
    const encoded = hdr.encode();
    try std.testing.expectEqual(@as(u8, 0xAB), encoded[2]);
    try std.testing.expectEqual(@as(u8, 0xCD), encoded[3]);
}

test "selective ack encode/decode roundtrip" {
    var sack = SelectiveAck{
        .next_extension = .none,
        .len = 4,
    };
    sack.setBit(0);
    sack.setBit(2);
    sack.setBit(7);

    var buf: [6]u8 = undefined;
    const written = sack.encode(&buf);
    try std.testing.expectEqual(@as(usize, 6), written);

    const decoded = SelectiveAck.decode(&buf) orelse return error.DecodeFailed;
    try std.testing.expect(decoded.isAcked(0));
    try std.testing.expect(!decoded.isAcked(1));
    try std.testing.expect(decoded.isAcked(2));
    try std.testing.expect(decoded.isAcked(7));
}

test "seqLessThan handles wraparound" {
    try std.testing.expect(seqLessThan(0xFFFE, 0x0001));
    try std.testing.expect(!seqLessThan(0x0001, 0xFFFE));
    try std.testing.expect(seqLessThan(100, 200));
    try std.testing.expect(!seqLessThan(200, 100));
    try std.testing.expect(!seqLessThan(100, 100));
}

test "seqDiff wrapping arithmetic" {
    try std.testing.expectEqual(@as(i16, 1), seqDiff(101, 100));
    try std.testing.expectEqual(@as(i16, -1), seqDiff(100, 101));
    // Wraparound: 0x0001 - 0xFFFF = 2.
    try std.testing.expectEqual(@as(i16, 2), seqDiff(0x0001, 0xFFFF));
}

test "connect produces SYN packet" {
    const allocator = std.testing.allocator;
    var sock = UtpSocket{};
    sock.allocator = allocator;
    var pool = try initTestPacketPool();
    defer pool.deinit();
    sock.packet_pool = &pool;
    defer sock.deinit();
    var rng = Random.simRandom(0x900);
    const pkt = try sock.connect(&rng, 1_000_000);

    const hdr = Header.decode(&pkt) orelse return error.DecodeFailed;
    try std.testing.expectEqual(PacketType.st_syn, hdr.packet_type);
    try std.testing.expectEqual(@as(u32, 1_000_000), hdr.timestamp_us);
    try std.testing.expectEqual(State.syn_sent, sock.state);
    try std.testing.expectEqual(sock.recv_id, hdr.connection_id);
}

test "acceptSyn transitions to connected" {
    var sock = UtpSocket{};
    const syn_hdr = Header{
        .packet_type = .st_syn,
        .extension = .none,
        .connection_id = 100,
        .timestamp_us = 500_000,
        .timestamp_diff_us = 0,
        .wnd_size = 65536,
        .seq_nr = 1,
        .ack_nr = 0,
    };

    const response = sock.acceptSyn(syn_hdr, 600_000);
    const ack_hdr = Header.decode(&response) orelse return error.DecodeFailed;

    try std.testing.expectEqual(State.connected, sock.state);
    try std.testing.expectEqual(PacketType.st_state, ack_hdr.packet_type);
    try std.testing.expectEqual(@as(u16, 100), ack_hdr.connection_id);
    try std.testing.expectEqual(@as(u16, 1), ack_hdr.ack_nr);
    try std.testing.expectEqual(@as(u16, 101), sock.recv_id);
    try std.testing.expectEqual(@as(u16, 100), sock.send_id);
}

test "three-way handshake" {
    // Initiator (client).
    const allocator = std.testing.allocator;
    var client = UtpSocket{};
    client.allocator = allocator;
    var pool = try initTestPacketPool();
    defer pool.deinit();
    client.packet_pool = &pool;
    defer client.deinit();
    var rng = Random.simRandom(0x901);
    const syn_pkt = try client.connect(&rng, 1_000_000);
    const syn_hdr = Header.decode(&syn_pkt).?;

    // Responder (server) receives SYN.
    var server = UtpSocket{};
    const syn_ack_pkt = server.acceptSyn(syn_hdr, 1_001_000);
    const syn_ack_hdr = Header.decode(&syn_ack_pkt).?;

    try std.testing.expectEqual(State.connected, server.state);

    // Client receives SYN-ACK (ST_STATE).
    const result = client.processPacket(syn_ack_hdr, &.{}, 1_002_000);
    _ = result;

    try std.testing.expectEqual(State.connected, client.state);

    // Connection IDs should be complementary.
    try std.testing.expectEqual(client.recv_id, server.send_id);
    try std.testing.expectEqual(client.send_id, server.recv_id);
}

test "data delivery in order" {
    var sock = UtpSocket{};
    sock.state = .connected;
    sock.send_id = 10;
    sock.ack_nr = 5;

    const payload = "hello";
    const hdr = Header{
        .packet_type = .st_data,
        .extension = .none,
        .connection_id = 10,
        .timestamp_us = 100,
        .timestamp_diff_us = 0,
        .wnd_size = 65536,
        .seq_nr = 6, // ack_nr + 1 = next expected
        .ack_nr = 0,
    };

    const result = sock.processPacket(hdr, payload, 200);
    try std.testing.expect(result.data != null);
    try std.testing.expectEqualStrings("hello", result.data.?);
    try std.testing.expectEqual(@as(u16, 6), sock.ack_nr);
    try std.testing.expect(result.response != null);
}

test "out-of-order packet is buffered" {
    var sock = UtpSocket{};
    sock.state = .connected;
    sock.send_id = 10;
    sock.ack_nr = 5;

    // Receive seq 8 (skip 6, 7).
    const hdr = Header{
        .packet_type = .st_data,
        .extension = .none,
        .connection_id = 10,
        .timestamp_us = 100,
        .timestamp_diff_us = 0,
        .wnd_size = 65536,
        .seq_nr = 8,
        .ack_nr = 0,
    };

    const result = sock.processPacket(hdr, "future", 200);
    // Should not deliver data (out of order).
    try std.testing.expect(result.data == null);
    // ack_nr should not advance.
    try std.testing.expectEqual(@as(u16, 5), sock.ack_nr);
}

test "ACK for out-of-order data carries selective ACK bits" {
    const allocator = std.testing.allocator;
    var sock = UtpSocket{};
    sock.allocator = allocator;
    sock.state = .connected;
    sock.send_id = 10;
    sock.ack_nr = 5;
    defer sock.deinit();

    const result = sock.processPacket(makeReorderHdr(8), "future", 200);
    try std.testing.expect(result.response != null);
    try std.testing.expect(result.response_len > Header.size);

    const resp = result.response.?;
    const hdr = Header.decode(resp[0..Header.size]).?;
    try std.testing.expectEqual(Extension.selective_ack, hdr.extension);
    try std.testing.expectEqual(@as(u16, 5), hdr.ack_nr);

    const sack = SelectiveAck.decode(resp[Header.size..result.response_len]).?;
    try std.testing.expect(!sack.isAcked(0));
    try std.testing.expect(sack.isAcked(1));
}

// ── Reorder buffer regression tests ────────────────────────
//
// The reorder buffer historically had two bugs (filed in
// `progress-reports/2026-04-26-audit-hunt-round3.md` and fixed
// alongside this test surface):
//
//   1. Indexing mismatch — `bufferReorder` indexed by offset from
//      `ack_nr+1` but `deliverReordered` indexed by absolute
//      `seq_nr % max_reorder_buf`. Stored entries were unreachable, so
//      out-of-order packets were silently dropped.
//   2. Slice ownership — `data` was a borrowed slice into the shared
//      `event_loop.utp_recv_buf`. After the next datagram arrived the
//      deliverer would have read whatever happened to be there last —
//      a use-after-free that the indexing bug masked.

fn makeReorderHdr(seq: u16) Header {
    return .{
        .packet_type = .st_data,
        .extension = .none,
        .connection_id = 10,
        .timestamp_us = 100,
        .timestamp_diff_us = 0,
        .wnd_size = 65536,
        .seq_nr = seq,
        .ack_nr = 0,
    };
}

test "reorder buffer delivers buffered packets when gap is filled" {
    const allocator = std.testing.allocator;
    var sock = UtpSocket{};
    sock.allocator = allocator;
    sock.state = .connected;
    sock.send_id = 10;
    sock.ack_nr = 5;
    defer sock.deinit();

    // Buffer seq 8 and seq 7 out of order (gap at seq 6).
    _ = sock.processPacket(makeReorderHdr(8), "eight", 200);
    _ = sock.processPacket(makeReorderHdr(7), "seven", 200);
    try std.testing.expectEqual(@as(u16, 5), sock.ack_nr);

    // Seq 6 fills the gap. Reorder delivery should drain seq 7 and 8.
    const result = sock.processPacket(makeReorderHdr(6), "six", 200);
    try std.testing.expectEqualStrings("six", result.data.?);
    try std.testing.expectEqual(@as(u16, 2), result.reorder_delivered);
    try std.testing.expectEqual(@as(u16, 8), sock.ack_nr);
    try std.testing.expectEqualStrings("seven", result.reorder_data[0].?);
    try std.testing.expectEqualStrings("eight", result.reorder_data[1].?);
}

test "reorder buffer delivers reverse-ordered burst with correct content" {
    const allocator = std.testing.allocator;
    var sock = UtpSocket{};
    sock.allocator = allocator;
    sock.state = .connected;
    sock.send_id = 10;
    sock.ack_nr = 0;
    defer sock.deinit();

    // Receive seq 5, 4, 3, 2 (out of order); then seq 1 fills the gap.
    _ = sock.processPacket(makeReorderHdr(5), "PKT5", 200);
    _ = sock.processPacket(makeReorderHdr(4), "PKT4", 200);
    _ = sock.processPacket(makeReorderHdr(3), "PKT3", 200);
    _ = sock.processPacket(makeReorderHdr(2), "PKT2", 200);
    try std.testing.expectEqual(@as(u16, 0), sock.ack_nr);

    const result = sock.processPacket(makeReorderHdr(1), "PKT1", 200);
    try std.testing.expectEqualStrings("PKT1", result.data.?);
    try std.testing.expectEqual(@as(u16, 4), result.reorder_delivered);
    try std.testing.expectEqual(@as(u16, 5), sock.ack_nr);

    // Verify the buffered payloads were delivered in correct order with
    // correct content.
    try std.testing.expectEqualStrings("PKT2", result.reorder_data[0].?);
    try std.testing.expectEqualStrings("PKT3", result.reorder_data[1].?);
    try std.testing.expectEqualStrings("PKT4", result.reorder_data[2].?);
    try std.testing.expectEqualStrings("PKT5", result.reorder_data[3].?);
}

test "reorder buffer survives utp_recv_buf reuse (UAF regression)" {
    // The exact UAF scenario the round-3 audit flagged: bufferReorder
    // historically stored a borrowed slice into a shared recv buffer.
    // After the next datagram arrived and overwrote the buffer, the
    // deliverer would have read whatever happened to be there last,
    // not the original payload. This test reproduces the scenario by
    // mutating the source buffer between buffering and delivery and
    // asserting the delivered content matches what was originally
    // received.
    const allocator = std.testing.allocator;
    var sock = UtpSocket{};
    sock.allocator = allocator;
    sock.state = .connected;
    sock.send_id = 10;
    sock.ack_nr = 0;
    defer sock.deinit();

    var shared_recv_buf: [16]u8 = undefined;

    // First datagram: seq 2 (out of order). Payload "ORIGINAL".
    @memcpy(shared_recv_buf[0..8], "ORIGINAL");
    _ = sock.processPacket(makeReorderHdr(2), shared_recv_buf[0..8], 200);

    // Reuse the recv buffer with garbage — this is what would happen
    // when the next UDP datagram arrives. A borrowed-slice implementation
    // would now have its reorder entry pointing at "GARBAGE!".
    @memcpy(shared_recv_buf[0..8], "GARBAGE!");

    // Now seq 1 arrives in-order, also reusing the same buffer. The
    // reorder delivery must surface the ORIGINAL bytes, not GARBAGE.
    @memcpy(shared_recv_buf[0..6], "FIRST!");
    const result = sock.processPacket(makeReorderHdr(1), shared_recv_buf[0..6], 300);
    try std.testing.expectEqualStrings("FIRST!", result.data.?);
    try std.testing.expectEqual(@as(u16, 1), result.reorder_delivered);
    try std.testing.expectEqualStrings("ORIGINAL", result.reorder_data[0].?);
}

test "reorder buffer delivers across multiple bursts without slot collision" {
    // Sequence numbers reuse the reorder index space. After delivering
    // one batch, buffer the next one and assert no collision with
    // leftover state and no leak (testing.allocator catches leaks).
    const allocator = std.testing.allocator;
    var sock = UtpSocket{};
    sock.allocator = allocator;
    sock.state = .connected;
    sock.send_id = 10;
    sock.ack_nr = 0;
    defer sock.deinit();

    // Burst 1: buffer seq 3, 2 with ack_nr=0; deliver via seq 1.
    _ = sock.processPacket(makeReorderHdr(3), "AAA", 200);
    _ = sock.processPacket(makeReorderHdr(2), "BBB", 200);
    const r1 = sock.processPacket(makeReorderHdr(1), "CCC", 200);
    try std.testing.expectEqual(@as(u16, 2), r1.reorder_delivered);
    try std.testing.expectEqual(@as(u16, 3), sock.ack_nr);

    // Burst 2: buffer seq 6, 5 with ack_nr=3; deliver via seq 4.
    _ = sock.processPacket(makeReorderHdr(6), "DDD", 300);
    _ = sock.processPacket(makeReorderHdr(5), "EEE", 300);
    const r2 = sock.processPacket(makeReorderHdr(4), "FFF", 300);
    try std.testing.expectEqualStrings("FFF", r2.data.?);
    try std.testing.expectEqual(@as(u16, 2), r2.reorder_delivered);
    try std.testing.expectEqualStrings("EEE", r2.reorder_data[0].?);
    try std.testing.expectEqualStrings("DDD", r2.reorder_data[1].?);
    try std.testing.expectEqual(@as(u16, 6), sock.ack_nr);
}

test "reorder buffer keeps the first payload of a duplicate packet" {
    // A duplicate of a buffered sequence is already SACKed; it must not
    // evict or reallocate the existing payload. testing.allocator catches
    // any leak from the ignored copy.
    const allocator = std.testing.allocator;
    var sock = UtpSocket{};
    sock.allocator = allocator;
    sock.state = .connected;
    sock.send_id = 10;
    sock.ack_nr = 0;
    defer sock.deinit();

    // Buffer seq 3 once; then again with different content.
    _ = sock.processPacket(makeReorderHdr(3), "FIRST", 200);
    _ = sock.processPacket(makeReorderHdr(3), "SECOND", 200);
    try std.testing.expectEqual(@as(u16, 1), sock.reorder.?.reorder_count);
    try std.testing.expectEqualStrings("FIRST", sock.reorder.?.reorder_buf[3].data.?);

    // Buffer seq 2 and deliver via seq 1.
    _ = sock.processPacket(makeReorderHdr(2), "TWO", 200);
    const r = sock.processPacket(makeReorderHdr(1), "ONE", 200);
    try std.testing.expectEqual(@as(u16, 2), r.reorder_delivered);
    // The original copy of seq 3 stays; FIRST, not SECOND.
    try std.testing.expectEqualStrings("TWO", r.reorder_data[0].?);
    try std.testing.expectEqualStrings("FIRST", r.reorder_data[1].?);
}

test "reorder buffer replaces a stale slot occupant after allocating" {
    const allocator = std.testing.allocator;
    var sock = UtpSocket{};
    sock.allocator = allocator;
    sock.state = .connected;
    sock.send_id = 10;
    sock.ack_nr = 0;
    defer sock.deinit();

    _ = sock.processPacket(makeReorderHdr(3), "OLD", 200);
    const r = sock.reorder.?;
    // Simulate a stale occupant with a different sequence at the same slot.
    r.reorder_buf[3].seq_nr = 3 + max_reorder_buf;
    _ = sock.processPacket(makeReorderHdr(3), "NEW", 200);
    try std.testing.expectEqual(@as(u16, 1), r.reorder_count);
    try std.testing.expect(r.reorder_buf[3].present);
    try std.testing.expectEqual(@as(u16, 3), r.reorder_buf[3].seq_nr);
    try std.testing.expectEqualStrings("NEW", r.reorder_buf[3].data.?);
}

test "reorder buffer fills window slots and delivers cleanly" {
    // The window allows offsets in (0, max_reorder_buf). Fill all
    // reorder slots ahead of the gap, then deliver via
    // the gap-filler. testing.allocator catches leaks across the
    // full-buffer path.
    const allocator = std.testing.allocator;
    var sock = UtpSocket{};
    sock.allocator = allocator;
    sock.state = .connected;
    sock.send_id = 10;
    sock.ack_nr = 0;
    defer sock.deinit();

    // Buffer seq max_reorder_buf..2, all out of order. The gap is at 1.
    var seq: u16 = max_reorder_buf;
    while (seq >= 2) : (seq -= 1) {
        var payload_buf: [4]u8 = undefined;
        std.mem.writeInt(u16, payload_buf[0..2], seq, .big);
        payload_buf[2] = 0xCC;
        payload_buf[3] = 0xDD;
        _ = sock.processPacket(makeReorderHdr(seq), &payload_buf, 200);
    }
    try std.testing.expectEqual(@as(u16, 0), sock.ack_nr);

    // Fill the gap with seq 1. All buffered packets should drain.
    const r = sock.processPacket(makeReorderHdr(1), "GAP!", 200);
    try std.testing.expectEqual(@as(u16, max_reorder_buf - 1), r.reorder_delivered);
    try std.testing.expectEqual(@as(u16, max_reorder_buf), sock.ack_nr);
    // Spot-check the first and last payloads in delivery order.
    var expected_first: [4]u8 = undefined;
    std.mem.writeInt(u16, expected_first[0..2], 2, .big);
    expected_first[2] = 0xCC;
    expected_first[3] = 0xDD;
    try std.testing.expectEqualSlices(u8, &expected_first, r.reorder_data[0].?);
    var expected_last: [4]u8 = undefined;
    std.mem.writeInt(u16, expected_last[0..2], max_reorder_buf, .big);
    expected_last[2] = 0xCC;
    expected_last[3] = 0xDD;
    try std.testing.expectEqualSlices(u8, &expected_last, r.reorder_data[max_reorder_buf - 2].?);
}

test "reorder buffer deinit frees pending slots without leak" {
    // If a socket is destroyed with reorder slots still occupied
    // (e.g. peer aborted before the gap filled), deinit must free
    // every owned payload. testing.allocator catches leaks.
    const allocator = std.testing.allocator;
    var sock = UtpSocket{};
    sock.allocator = allocator;
    sock.state = .connected;
    sock.send_id = 10;
    sock.ack_nr = 0;

    // Buffer several out-of-order packets and never deliver them.
    _ = sock.processPacket(makeReorderHdr(5), "x", 200);
    _ = sock.processPacket(makeReorderHdr(7), "yy", 200);
    _ = sock.processPacket(makeReorderHdr(9), "zzz", 200);

    sock.deinit();
    // No leak = pass.
}

test "reorder buffer rejects out-of-window seq numbers" {
    // The reorder window only accepts offsets in (0, max_reorder_buf). A peer
    // sending seq=ack_nr+>=max_reorder_buf must be silently dropped, not buffered
    // (otherwise it could overwrite an in-window slot because of the
    // modular indexing).
    const allocator = std.testing.allocator;
    var sock = UtpSocket{};
    sock.allocator = allocator;
    sock.state = .connected;
    sock.send_id = 10;
    sock.ack_nr = 0;
    defer sock.deinit();

    // Buffer a legitimate seq 5.
    _ = sock.processPacket(makeReorderHdr(5), "legit", 200);
    try std.testing.expect(sock.reorder.?.reorder_buf[5].present);
    try std.testing.expectEqualStrings("legit", sock.reorder.?.reorder_buf[5].data.?);

    // Send a seq beyond the reorder window with the same slot index. This
    // must not displace the legitimate seq 5 entry.
    _ = sock.processPacket(makeReorderHdr(5 + max_reorder_buf), "evilevil", 200);
    try std.testing.expect(sock.reorder.?.reorder_buf[5].present);
    try std.testing.expectEqualStrings("legit", sock.reorder.?.reorder_buf[5].data.?);
    try std.testing.expectEqual(@as(u16, 5), sock.reorder.?.reorder_buf[5].seq_nr);
}

test "FIN transitions to closed" {
    var sock = UtpSocket{};
    sock.state = .connected;
    sock.send_id = 10;
    sock.ack_nr = 5;

    const hdr = Header{
        .packet_type = .st_fin,
        .extension = .none,
        .connection_id = 10,
        .timestamp_us = 100,
        .timestamp_diff_us = 0,
        .wnd_size = 0,
        .seq_nr = 6,
        .ack_nr = 0,
    };

    const result = sock.processPacket(hdr, &.{}, 200);
    try std.testing.expectEqual(State.closed, sock.state);
    try std.testing.expect(result.response != null);
}

test "RESET transitions to reset state" {
    var sock = UtpSocket{};
    sock.state = .connected;
    sock.send_id = 10;

    const hdr = Header{
        .packet_type = .st_reset,
        .extension = .none,
        .connection_id = 10,
        .timestamp_us = 100,
        .timestamp_diff_us = 0,
        .wnd_size = 0,
        .seq_nr = 0,
        .ack_nr = 0,
    };

    _ = sock.processPacket(hdr, &.{}, 200);
    try std.testing.expectEqual(State.reset, sock.state);
}

test "createDataPacket respects congestion window" {
    var sock = UtpSocket{};
    sock.state = .connected;
    sock.send_id = 10;
    sock.ack_nr = 5;
    sock.seq_nr = 1;
    sock.out_seq_start = 1;

    // With default LEDBAT init window (~2800), we should be able
    // to create at least one packet.
    const hdr_bytes = sock.createDataPacket(100, 1_000_000);
    try std.testing.expect(hdr_bytes != null);

    const hdr = Header.decode(&hdr_bytes.?).?;
    try std.testing.expectEqual(PacketType.st_data, hdr.packet_type);
    try std.testing.expectEqual(@as(u16, 10), hdr.connection_id);
}

test "createFinPacket transitions state" {
    var sock = UtpSocket{};
    sock.allocator = std.testing.allocator;
    var pool = try initTestPacketPool();
    defer pool.deinit();
    sock.packet_pool = &pool;
    defer sock.deinit();
    sock.state = .connected;
    sock.send_id = 10;

    const fin_bytes = try sock.createFinPacket(1_000_000);
    try std.testing.expect(fin_bytes != null);

    const hdr = Header.decode(&fin_bytes.?).?;
    try std.testing.expectEqual(PacketType.st_fin, hdr.packet_type);
    try std.testing.expectEqual(State.fin_sent, sock.state);
    try std.testing.expectEqual(@as(u16, 1), sock.outBufCount());
}

test "createResetPacket" {
    var sock = UtpSocket{};
    sock.state = .connected;
    sock.send_id = 10;

    const rst_bytes = sock.createResetPacket(1_000_000);
    const hdr = Header.decode(&rst_bytes).?;

    try std.testing.expectEqual(PacketType.st_reset, hdr.packet_type);
    try std.testing.expectEqual(State.reset, sock.state);
}

test "RTT estimation updates RTO" {
    var sock = UtpSocket{};
    sock.state = .connected;

    // First sample initializes.
    sock.updateRtt(100_000);
    try std.testing.expect(sock.rtt_initialized);
    try std.testing.expectEqual(@as(u32, 100_000), sock.srtt);

    // Second sample smooths.
    sock.updateRtt(120_000);
    try std.testing.expect(sock.srtt > 100_000);
    try std.testing.expect(sock.rto >= default_min_rto_us);
}

test "an ACK that is an hour late does not overflow the RTT estimate" {
    // For example, the daemon was stopped with SIGSTOP and then continued.
    const hour: u32 = 3600 * 1_000_000;
    var sock = UtpSocket{};
    for (0..3) |_| sock.updateRtt(hour);
    try std.testing.expectEqual(hour, sock.srtt);
    try std.testing.expectEqual(max_rto_us, sock.rto);
}

test "timeout detection" {
    var sock = UtpSocket{};
    // isTimedOut explicitly returns false for `.idle`, `.closed`, and
    // `.reset` so torn-down sockets don't keep tripping the manager's
    // timeout sweep. The test must put the socket in an "alive" state
    // for the timing comparison to actually run.
    sock.state = .connected;
    sock.allocator = std.testing.allocator;
    var pool = try initTestPacketPool();
    defer pool.deinit();
    sock.packet_pool = &pool;
    defer sock.deinit();
    sock.rto = 500_000;
    // It waits for nothing.
    try std.testing.expect(!sock.isTimedOut(1_600_000));
    try sock.bufferSentPacket(1, &@as([Header.size]u8, @splat(0)), 0, 1_000_000);

    // Not timed out yet.
    try std.testing.expect(!sock.isTimedOut(1_400_000));
    // Timed out.
    try std.testing.expect(sock.isTimedOut(1_600_000));
}

// ── Edge case tests ─────────────────────────────

test "uTP header decode edge cases: single byte inputs" {
    var buf: [1]u8 = undefined;
    var byte: u16 = 0;
    while (byte <= 0xFF) : (byte += 1) {
        buf[0] = @intCast(byte);
        // Must return null for any single byte (too short)
        try std.testing.expect(Header.decode(&buf) == null);
    }
}

test "uTP header decode rejects all invalid versions" {
    var buf = @as([20]u8, @splat(0));
    // Version nibble is low nibble of byte 0
    // Only version 1 is valid
    for (0..16) |v| {
        buf[0] = @as(u8, @intCast(v)); // type=0 (st_data), version=v
        const result = Header.decode(&buf);
        if (v == 1) {
            try std.testing.expect(result != null);
        } else {
            try std.testing.expect(result == null);
        }
    }
}

test "uTP selective ack decode edge cases" {
    // Empty buffer
    try std.testing.expect(SelectiveAck.decode("") == null);
    // Single byte
    try std.testing.expect(SelectiveAck.decode(&[_]u8{0}) == null);
    // len=0 (invalid)
    try std.testing.expect(SelectiveAck.decode(&[_]u8{ 0, 0 }) == null);
    // libtorrent sends any length.
    try std.testing.expectEqual(3, SelectiveAck.decode(&[_]u8{ 0, 3, 0, 0, 0 }).?.len);
    // len=4 but buffer too short
    try std.testing.expect(SelectiveAck.decode(&[_]u8{ 0, 4, 0 }) == null);
    // Valid: len=4 with enough data
    const valid = SelectiveAck.decode(&[_]u8{ 0, 4, 0xFF, 0, 0, 0 });
    try std.testing.expect(valid != null);
}

// ── Outbound connection tests ────────────────────────────

test "connect stores SYN in outbound buffer for retransmission" {
    const allocator = std.testing.allocator;
    var sock = UtpSocket{};
    sock.allocator = allocator;
    var pool = try initTestPacketPool();
    defer pool.deinit();
    sock.packet_pool = &pool;
    defer sock.deinit();

    var rng = Random.simRandom(0x902);
    _ = try sock.connect(&rng, 1_000_000);

    // SYN should be stored in the outbound buffer.
    try std.testing.expectEqual(@as(u16, 1), sock.outBufCount());
    const pkt = sock.outPacketForSeq(sock.out_seq_start).?;
    try std.testing.expect(pkt.datagram() != null);
    try std.testing.expectEqual(@as(u16, 0), pkt.payload_len);

    // Verify the stored packet is a valid SYN.
    const stored_hdr = Header.decode(pkt.datagram().?) orelse return error.DecodeFailed;
    try std.testing.expectEqual(PacketType.st_syn, stored_hdr.packet_type);
}

test "outbound data packet is buffered for retransmission" {
    const allocator = std.testing.allocator;
    var sock = UtpSocket{};
    sock.allocator = allocator;
    var pool = try initTestPacketPool();
    defer pool.deinit();
    sock.packet_pool = &pool;
    sock.state = .connected;
    sock.send_id = 42;
    sock.seq_nr = 10;
    sock.out_seq_start = 10;
    defer sock.deinit();

    const hdr_bytes = sock.createDataPacket(100, 2_000_000) orelse
        return error.WindowBlocked;
    try std.testing.expect(Header.decode(&hdr_bytes) != null);

    // Now buffer the full datagram.
    var datagram: [Header.size + 100]u8 = undefined;
    @memcpy(datagram[0..Header.size], &hdr_bytes);
    @memset(datagram[Header.size..], 0xAB);
    try sock.bufferSentPacket(10, &datagram, 100, 2_000_000);

    try std.testing.expectEqual(@as(u16, 1), sock.outBufCount());
    const pkt = sock.outPacketForSeq(10).?;
    try std.testing.expect(pkt.datagram() != null);
    try std.testing.expectEqual(@as(u16, 100), pkt.payload_len);
}

test "outbound retransmit buffer grows beyond former inline cap" {
    const allocator = std.testing.allocator;
    var sock = UtpSocket{};
    sock.allocator = allocator;
    var pool = try initTestPacketPool();
    defer pool.deinit();
    sock.packet_pool = &pool;
    sock.state = .connected;
    sock.send_id = 42;
    sock.seq_nr = 10;
    sock.out_seq_start = 10;
    sock.ledbat.cwnd = Ledbat.max_cwnd;
    sock.peer_wnd_size = default_recv_window;
    defer sock.deinit();

    const packets = 256;
    var i: usize = 0;
    while (i < packets) : (i += 1) {
        const seq: u16 = @intCast(10 + i);
        const hdr = sock.createDataPacket(100, 1_000_000 + @as(u32, @intCast(i))) orelse
            return error.WindowBlocked;
        var datagram: [Header.size + 100]u8 = undefined;
        @memcpy(datagram[0..Header.size], &hdr);
        @memset(datagram[Header.size..], 0xaa);
        try sock.bufferSentPacket(seq, &datagram, 100, 1_000_000 + @as(u32, @intCast(i)));
    }

    try std.testing.expectEqual(@as(u16, packets), sock.outBufCount());
    try std.testing.expect(sock.out_buf.capacity >= packets);
    try std.testing.expect(sock.outPacketForSeq(10) != null);
    try std.testing.expect(sock.outPacketForSeq(10 + packets - 1) != null);
}

test "timeout marks oldest unacked packet for retransmission" {
    const allocator = std.testing.allocator;
    var sock = UtpSocket{};
    sock.allocator = allocator;
    var pool = try initTestPacketPool();
    defer pool.deinit();
    sock.packet_pool = &pool;
    sock.state = .connected;
    sock.send_id = 42;
    sock.seq_nr = 10;
    sock.out_seq_start = 10;
    defer sock.deinit();

    // Create and buffer a data packet.
    const hdr_bytes = sock.createDataPacket(50, 1_000_000) orelse
        return error.WindowBlocked;
    var datagram: [Header.size + 50]u8 = undefined;
    @memcpy(datagram[0..Header.size], &hdr_bytes);
    @memset(datagram[Header.size..], 0xCD);
    try sock.bufferSentPacket(10, &datagram, 50, 1_000_000);

    // Trigger timeout.
    sock.handleTimeout(1_500_000);

    try std.testing.expect(sock.outPacketForSeq(10).?.needs_resend);

    // Collect retransmits.
    var entries: [8]RetransmitEntry = undefined;
    const count = sock.collectRetransmits(&entries, 2_000_000);
    try std.testing.expectEqual(@as(u16, 1), count);
    try std.testing.expectEqual(@as(u16, 10), entries[0].seq_nr);
}

test "packet pool exhaustion fails outbound buffering without leaking handle" {
    const allocator = std.testing.allocator;
    var pool = try UtpPacketPool.init(allocator, .{
        .initial_bytes = 64,
        .max_bytes = 64,
        .mtu_slot_bytes = max_datagram,
        .growth_chunk_bytes = 64,
    });
    defer pool.deinit();

    var sock = UtpSocket{};
    sock.allocator = allocator;
    sock.packet_pool = &pool;
    sock.state = .connected;
    sock.send_id = 42;
    sock.seq_nr = 10;
    sock.out_seq_start = 10;

    const hdr = (Header{
        .packet_type = .st_data,
        .extension = .none,
        .connection_id = 42,
        .timestamp_us = 1_000_000,
        .timestamp_diff_us = 0,
        .wnd_size = default_recv_window,
        .seq_nr = 10,
        .ack_nr = 0,
    }).encode();

    try sock.bufferSentPacket(10, &hdr, 0, 1_000_000);
    try std.testing.expectEqual(@as(u64, 64), pool.stats().used_bytes);

    try std.testing.expectError(error.PacketPoolExhausted, sock.bufferSentPacket(11, &hdr, 0, 1_001_000));
    try std.testing.expectEqual(@as(u16, 1), sock.outBufCount());
    try std.testing.expectEqual(@as(u64, 64), pool.stats().used_bytes);

    sock.deinit();
    try std.testing.expectEqual(@as(u64, 0), pool.stats().used_bytes);
}

test "packet pool exhaustion after DATA header creation does not consume sequence" {
    const allocator = std.testing.allocator;
    var pool = try UtpPacketPool.init(allocator, .{
        .initial_bytes = 64,
        .max_bytes = 64,
        .mtu_slot_bytes = max_datagram,
        .growth_chunk_bytes = 64,
    });
    defer pool.deinit();

    const filler = try pool.alloc(20);
    defer pool.free(filler);

    var sock = UtpSocket{};
    sock.allocator = allocator;
    sock.packet_pool = &pool;
    sock.state = .connected;
    sock.send_id = 42;
    sock.seq_nr = 10;
    sock.out_seq_start = 10;
    defer sock.deinit();

    const hdr = sock.createDataPacket(1, 1_000_000) orelse return error.WindowBlocked;
    var datagram: [Header.size + 1]u8 = undefined;
    @memcpy(datagram[0..Header.size], &hdr);
    datagram[Header.size] = 0xaa;

    try std.testing.expectError(error.PacketPoolExhausted, sock.bufferSentPacket(10, &datagram, 1, 1_000_000));
    try std.testing.expectEqual(@as(u16, 10), sock.seq_nr);
    try std.testing.expectEqual(@as(u16, 0), sock.outBufCount());
    try std.testing.expectEqual(@as(u64, 64), pool.stats().used_bytes);
}

test "SYN resend limit resets socket after configured retries" {
    var sock = UtpSocket{};
    sock.allocator = std.testing.allocator;
    var pool = try initTestPacketPool();
    defer pool.deinit();
    sock.packet_pool = &pool;
    sock.applySettings(.{
        .syn_resends = 1,
        .connect_timeout_ms = 60_000,
    });
    defer sock.deinit();

    var rng = Random.simRandom(0x510);
    _ = try sock.connect(&rng, 1_000_000);

    sock.handleTimeout(1_500_000);
    try std.testing.expect(!sock.timeout_close_pending);

    var entries: [1]RetransmitEntry = undefined;
    try std.testing.expectEqual(@as(u16, 1), sock.collectRetransmits(&entries, 2_000_000));
    try std.testing.expectEqual(@as(u8, 1), sock.outPacketForSeq(sock.out_seq_start).?.retransmit_count);

    sock.handleTimeout(1_500_000);
    try std.testing.expect(sock.timeout_close_pending);
    try std.testing.expectEqual(State.reset, sock.state);
}

test "FIN resend limit resets socket after configured retries" {
    var sock = UtpSocket{};
    sock.allocator = std.testing.allocator;
    var pool = try initTestPacketPool();
    defer pool.deinit();
    sock.packet_pool = &pool;
    sock.applySettings(.{ .fin_resends = 1 });
    sock.state = .connected;
    sock.send_id = 42;
    sock.seq_nr = 10;
    sock.out_seq_start = 10;
    defer sock.deinit();

    _ = try sock.createFinPacket(1_000_000);

    sock.handleTimeout(1_500_000);
    try std.testing.expect(!sock.timeout_close_pending);

    var entries: [1]RetransmitEntry = undefined;
    try std.testing.expectEqual(@as(u16, 1), sock.collectRetransmits(&entries, 2_000_000));
    try std.testing.expectEqual(@as(u8, 1), sock.outPacketForSeq(10).?.retransmit_count);

    sock.handleTimeout(1_500_000);
    try std.testing.expect(sock.timeout_close_pending);
    try std.testing.expectEqual(State.reset, sock.state);
}

test "DATA resend limit resets socket after configured retries" {
    var sock = UtpSocket{};
    sock.allocator = std.testing.allocator;
    var pool = try initTestPacketPool();
    defer pool.deinit();
    sock.packet_pool = &pool;
    sock.applySettings(.{ .data_resends = 1 });
    sock.state = .connected;
    sock.send_id = 42;
    sock.seq_nr = 10;
    sock.out_seq_start = 10;
    defer sock.deinit();

    const hdr = sock.createDataPacket(100, 1_000_000) orelse return error.WindowBlocked;
    var datagram: [Header.size + 100]u8 = undefined;
    @memcpy(datagram[0..Header.size], &hdr);
    @memset(datagram[Header.size..], 0xaa);
    try sock.bufferSentPacket(10, &datagram, 100, 1_000_000);

    sock.handleTimeout(1_500_000);
    try std.testing.expect(!sock.timeout_close_pending);

    var entries: [1]RetransmitEntry = undefined;
    try std.testing.expectEqual(@as(u16, 1), sock.collectRetransmits(&entries, 2_000_000));
    try std.testing.expectEqual(@as(u8, 1), sock.outPacketForSeq(10).?.retransmit_count);

    sock.handleTimeout(1_500_000);
    try std.testing.expect(sock.timeout_close_pending);
    try std.testing.expectEqual(State.reset, sock.state);
}

test "unconfirmed connect timeout uses original SYN timestamp" {
    var sock = UtpSocket{};
    sock.allocator = std.testing.allocator;
    var pool = try initTestPacketPool();
    defer pool.deinit();
    sock.packet_pool = &pool;
    defer sock.deinit();

    var rng = Random.simRandom(0xc017);
    _ = try sock.connect(&rng, 1_000_000);
    try std.testing.expect(!sock.unconfirmedConnectTimedOut(3_999_999));

    sock.handleTimeout(1_500_000);
    var entries: [1]RetransmitEntry = undefined;
    const count = sock.collectRetransmits(&entries, 2_000_000);
    try std.testing.expectEqual(@as(u16, 1), count);
    try std.testing.expectEqual(@as(u32, 2_000_000), sock.last_send_time_us);

    try std.testing.expect(sock.unconfirmedConnectTimedOut(4_000_000));
}

test "acked packets are freed from outbound buffer" {
    const allocator = std.testing.allocator;
    var sock = UtpSocket{};
    sock.allocator = allocator;
    var pool = try initTestPacketPool();
    defer pool.deinit();
    sock.packet_pool = &pool;
    sock.state = .connected;
    sock.send_id = 42;
    sock.seq_nr = 10;
    sock.out_seq_start = 10;
    defer sock.deinit();

    // Buffer two data packets.
    const hdr1 = sock.createDataPacket(50, 1_000_000) orelse return error.WindowBlocked;
    var d1: [Header.size + 50]u8 = undefined;
    @memcpy(d1[0..Header.size], &hdr1);
    @memset(d1[Header.size..], 0x01);
    try sock.bufferSentPacket(10, &d1, 50, 1_000_000);

    const hdr2 = sock.createDataPacket(60, 1_001_000) orelse return error.WindowBlocked;
    var d2: [Header.size + 60]u8 = undefined;
    @memcpy(d2[0..Header.size], &hdr2);
    @memset(d2[Header.size..], 0x02);
    try sock.bufferSentPacket(11, &d2, 60, 1_001_000);

    try std.testing.expectEqual(@as(u16, 2), sock.outBufCount());

    // ACK the first packet (ack_nr = 10 means seq 10 is acked).
    const ack_hdr = Header{
        .packet_type = .st_state,
        .extension = .none,
        .connection_id = sock.recv_id,
        .timestamp_us = 1_100_000,
        .timestamp_diff_us = 100_000,
        .wnd_size = 65536,
        .seq_nr = 1,
        .ack_nr = 10,
    };
    _ = sock.processPacket(ack_hdr, &.{}, 1_200_000);

    // First packet should be freed.
    try std.testing.expectEqual(@as(u16, 1), sock.outBufCount());
    try std.testing.expectEqual(@as(u16, 11), sock.out_seq_start);
}

test "cumulative ACK returns packet pool handle" {
    const allocator = std.testing.allocator;
    var sock = UtpSocket{};
    sock.allocator = allocator;
    var pool = try initTestPacketPool();
    defer pool.deinit();
    sock.packet_pool = &pool;
    sock.state = .connected;
    sock.send_id = 42;
    sock.recv_id = 41;
    sock.seq_nr = 10;
    sock.out_seq_start = 10;
    defer sock.deinit();

    const hdr = sock.createDataPacket(50, 1_000_000) orelse return error.WindowBlocked;
    var datagram: [Header.size + 50]u8 = undefined;
    @memcpy(datagram[0..Header.size], &hdr);
    @memset(datagram[Header.size..], 0x01);
    try sock.bufferSentPacket(10, &datagram, 50, 1_000_000);
    try std.testing.expect(pool.stats().used_bytes > 0);

    const ack_hdr = Header{
        .packet_type = .st_state,
        .extension = .none,
        .connection_id = sock.recv_id,
        .timestamp_us = 1_100_000,
        .timestamp_diff_us = 100_000,
        .wnd_size = 65536,
        .seq_nr = 1,
        .ack_nr = 10,
    };
    _ = sock.processPacket(ack_hdr, &.{}, 1_200_000);

    try std.testing.expectEqual(@as(u16, 0), sock.outBufCount());
    try std.testing.expectEqual(@as(u64, 0), pool.stats().used_bytes);
}

test "ACK delay sample uses peer-reported timestamp diff" {
    const allocator = std.testing.allocator;
    var sock = UtpSocket{};
    sock.allocator = allocator;
    var pool = try initTestPacketPool();
    defer pool.deinit();
    sock.packet_pool = &pool;
    sock.state = .connected;
    sock.send_id = 42;
    sock.recv_id = 41;
    sock.seq_nr = 10;
    sock.out_seq_start = 10;
    defer sock.deinit();

    const hdr = sock.createDataPacket(100, 1_000_000) orelse return error.WindowBlocked;
    var datagram: [Header.size + 100]u8 = undefined;
    @memcpy(datagram[0..Header.size], &hdr);
    @memset(datagram[Header.size..], 0xaa);
    try sock.bufferSentPacket(10, &datagram, 100, 1_000_000);

    const ack_hdr = Header{
        .packet_type = .st_state,
        .extension = .none,
        .connection_id = sock.recv_id,
        // Remote clocks are not synchronized with ours. This timestamp
        // must not be subtracted from our local clock for LEDBAT.
        .timestamp_us = 3_000_000_000,
        .timestamp_diff_us = 5_000,
        .wnd_size = 65536,
        .seq_nr = 1,
        .ack_nr = 10,
    };
    _ = sock.processPacket(ack_hdr, &.{}, 1_100_000);

    try std.testing.expectEqual(@as(u32, 5_000), sock.ledbat.base_delay);
}

test "outgoing timestamp diff uses receive-time sample" {
    var sock = UtpSocket{};
    sock.state = .connected;
    sock.send_id = 42;
    sock.ack_nr = 9;
    sock.last_recv_timestamp = 900_000;
    sock.last_recv_time = 1_000_000;

    const ack = Header.decode(&sock.makeAck(1_001_500)).?;
    try std.testing.expectEqual(@as(u32, 100_000), ack.timestamp_diff_us);
}

test "triple duplicate ACK triggers fast retransmit" {
    const allocator = std.testing.allocator;
    var sock = UtpSocket{};
    sock.allocator = allocator;
    var pool = try initTestPacketPool();
    defer pool.deinit();
    sock.packet_pool = &pool;
    sock.state = .connected;
    sock.send_id = 42;
    sock.recv_id = 41;
    sock.seq_nr = 12;
    sock.out_seq_start = 10;
    defer sock.deinit();

    // Buffer two data packets.
    var d1: [Header.size + 50]u8 = undefined;
    @memset(&d1, 0x01);
    try sock.bufferSentPacket(10, &d1, 50, 1_000_000);
    var d2: [Header.size + 50]u8 = undefined;
    @memset(&d2, 0x02);
    try sock.bufferSentPacket(11, &d2, 50, 1_001_000);

    // Send 3 duplicate ACKs for seq 9 (meaning seq 10 is not acked).
    const make_dup_ack = struct {
        fn f(recv_id: u16) Header {
            return Header{
                .packet_type = .st_state,
                .extension = .none,
                .connection_id = recv_id,
                .timestamp_us = 1_100_000,
                .timestamp_diff_us = 100_000,
                .wnd_size = 65536,
                .seq_nr = 1,
                .ack_nr = 9,
            };
        }
    }.f;

    _ = sock.processPacket(make_dup_ack(sock.recv_id), &.{}, 1_200_000);
    _ = sock.processPacket(make_dup_ack(sock.recv_id), &.{}, 1_300_000);
    _ = sock.processPacket(make_dup_ack(sock.recv_id), &.{}, 1_400_000);

    // After 3 dup acks, the oldest packet should be marked for resend.
    try std.testing.expect(sock.outPacketForSeq(10).?.needs_resend);
}

test "incoming selective ACK frees non-contiguous outbound packets" {
    const allocator = std.testing.allocator;
    var sock = UtpSocket{};
    sock.allocator = allocator;
    var pool = try initTestPacketPool();
    defer pool.deinit();
    sock.packet_pool = &pool;
    sock.state = .connected;
    sock.send_id = 42;
    sock.recv_id = 41;
    sock.seq_nr = 13;
    sock.out_seq_start = 10;
    defer sock.deinit();

    inline for (.{ 10, 11, 12 }) |seq| {
        var datagram: [Header.size + 100]u8 = undefined;
        @memset(&datagram, @as(u8, seq));
        try sock.bufferSentPacket(seq, &datagram, 100, 1_000_000 + seq);
    }
    const used_before_sack = pool.stats().used_bytes;
    try std.testing.expect(used_before_sack > 0);

    var sack = SelectiveAck{ .next_extension = .none, .len = 4 };
    sack.setBit(0); // ack_nr 9 => seq 11
    sack.setBit(1); // ack_nr 9 => seq 12

    const ack_hdr = Header{
        .packet_type = .st_state,
        .extension = .selective_ack,
        .connection_id = sock.recv_id,
        .timestamp_us = 1_100_000,
        .timestamp_diff_us = 10_000,
        .wnd_size = 65536,
        .seq_nr = 1,
        .ack_nr = 9,
    };
    _ = sock.processPacketWithSack(ack_hdr, &.{}, 1_200_000, sack);

    try std.testing.expect(!sock.outPacketForSeq(10).?.acked);
    try std.testing.expect(sock.outPacketForSeq(11).?.acked);
    try std.testing.expect(sock.outPacketForSeq(12).?.acked);
    try std.testing.expectEqual(@as(u16, 3), sock.outBufCount());
    try std.testing.expectEqual(@as(u32, Header.size + 100), sock.bytesInFlight());
    const retained = sock.outPacketForSeq(10).?.handle.?.capacity;
    try std.testing.expectEqual(@as(u64, retained), pool.stats().used_bytes);
    try std.testing.expect(pool.stats().used_bytes < used_before_sack);
}

test "retransmit refreshes timestamp ack and window header fields" {
    const allocator = std.testing.allocator;
    var sock = UtpSocket{};
    sock.allocator = allocator;
    var pool = try initTestPacketPool();
    defer pool.deinit();
    sock.packet_pool = &pool;
    sock.state = .connected;
    sock.send_id = 42;
    sock.recv_id = 41;
    sock.seq_nr = 10;
    sock.out_seq_start = 10;
    sock.ack_nr = 7;
    sock.last_recv_timestamp = 900_000;
    sock.last_recv_time = 1_000_000;
    sock.recv_wnd_size = 32 * 1024;
    defer sock.deinit();

    const hdr = sock.createDataPacket(100, 1_000_000) orelse return error.WindowBlocked;
    var datagram: [Header.size + 100]u8 = undefined;
    @memcpy(datagram[0..Header.size], &hdr);
    @memset(datagram[Header.size..], 0xaa);
    try sock.bufferSentPacket(10, &datagram, 100, 1_000_000);
    sock.ack_nr = 9;
    sock.recv_buf_bytes = 1024;
    sock.markPacketNeedsResend(sock.outPacketForSeq(10).?);

    var entries: [1]RetransmitEntry = undefined;
    const n = sock.collectRetransmits(&entries, 1_200_000);
    try std.testing.expectEqual(@as(u16, 1), n);

    const refreshed = Header.decode(entries[0].data[0..Header.size]).?;
    try std.testing.expectEqual(@as(u32, 1_200_000), refreshed.timestamp_us);
    try std.testing.expectEqual(@as(u32, 100_000), refreshed.timestamp_diff_us);
    try std.testing.expectEqual(@as(u32, 32 * 1024 - 1024), refreshed.wnd_size);
    try std.testing.expectEqual(@as(u16, 9), refreshed.ack_nr);
}

test "three-way handshake with retransmission buffer" {
    const allocator = std.testing.allocator;

    // Client initiates outbound connection.
    var client = UtpSocket{};
    client.allocator = allocator;
    var client_pool = try initTestPacketPool();
    defer client_pool.deinit();
    client.packet_pool = &client_pool;
    defer client.deinit();
    var rng = Random.simRandom(0x903);
    const syn_pkt = try client.connect(&rng, 1_000_000);
    const syn_hdr = Header.decode(&syn_pkt).?;

    try std.testing.expectEqual(State.syn_sent, client.state);
    try std.testing.expectEqual(@as(u16, 1), client.outBufCount());

    // Server receives SYN and responds with SYN-ACK.
    var server = UtpSocket{};
    server.allocator = allocator;
    defer server.deinit();
    const syn_ack_pkt = server.acceptSyn(syn_hdr, 1_001_000);
    const syn_ack_hdr = Header.decode(&syn_ack_pkt).?;

    try std.testing.expectEqual(State.connected, server.state);

    // Client receives SYN-ACK -- transitions to connected.
    // The SYN-ACK acks the client's SYN (ack_nr should match client's SYN seq_nr).
    _ = client.processPacket(syn_ack_hdr, &.{}, 1_002_000);

    try std.testing.expectEqual(State.connected, client.state);
    // SYN should be acked and freed from outbound buffer.
    try std.testing.expectEqual(@as(u16, 0), client.outBufCount());

    // Connection IDs complementary.
    try std.testing.expectEqual(client.recv_id, server.send_id);
    try std.testing.expectEqual(client.send_id, server.recv_id);
}

test "bytesInFlight tracks actual payload sizes" {
    const allocator = std.testing.allocator;
    var sock = UtpSocket{};
    sock.allocator = allocator;
    var pool = try initTestPacketPool();
    defer pool.deinit();
    sock.packet_pool = &pool;
    sock.state = .connected;
    sock.send_id = 42;
    sock.seq_nr = 10;
    sock.out_seq_start = 10;
    defer sock.deinit();

    try std.testing.expectEqual(@as(u32, 0), sock.bytesInFlight());

    // Buffer a 100-byte payload packet.
    const hdr = sock.createDataPacket(100, 1_000_000) orelse return error.WindowBlocked;
    var d: [Header.size + 100]u8 = undefined;
    @memcpy(d[0..Header.size], &hdr);
    try sock.bufferSentPacket(10, &d, 100, 1_000_000);

    try std.testing.expectEqual(@as(u32, 100 + Header.size), sock.bytesInFlight());
}

// ── Loss and timeouts ─────────────────────────────────

/// A connection that has sent `count` packets of 100 bytes, from 10 on, at 1 s.
const TestSender = struct {
    pool: UtpPacketPool,
    sock: UtpSocket,

    fn create(count: u16) !*TestSender {
        const self = try std.testing.allocator.create(TestSender);
        self.* = .{ .pool = try initTestPacketPool(), .sock = .{ .allocator = std.testing.allocator, .state = .connected, .recv_id = 41, .send_id = 42, .seq_nr = 10, .out_seq_start = 10, .ack_nr = 0 } };
        self.sock.packet_pool = &self.pool;
        self.sock.ledbat.cwnd = 100_000;
        for (0..count) |_| try self.sock.bufferSentPacket(self.sock.seq_nr, &@as([Header.size + 100]u8, @splat(1)), 100, 1_000_000);
        return self;
    }

    fn destroy(self: *TestSender) void {
        self.sock.deinit();
        self.pool.deinit();
        std.testing.allocator.destroy(self);
    }

    const Ack = struct { ack_nr: u16, sacked: []const u16 = &.{}, at: u32, sent_at: ?u32 = null, window: u32 = 1 << 20, packet_type: PacketType = .st_state };

    fn receive(self: *TestSender, ack: Ack) void {
        var sack: SelectiveAck = .{ .next_extension = .none, .len = 4 };
        for (ack.sacked) |seq_nr| sack.setBit(seq_nr -% ack.ack_nr -% 2);
        _ = self.sock.processPacketWithSack(.{
            .packet_type = ack.packet_type,
            .extension = .none,
            .connection_id = 41,
            .timestamp_us = ack.sent_at orelse ack.at,
            .timestamp_diff_us = 1000,
            .wnd_size = ack.window,
            .seq_nr = 1,
            .ack_nr = ack.ack_nr,
        }, if (ack.packet_type == .st_data) "x" else "", ack.at, if (ack.sacked.len > 0) sack else null);
    }

    /// What goes out again.
    fn expectResent(self: *TestSender, now_us: u32, expected: []const u16) !void {
        var entries: [16]RetransmitEntry = undefined;
        var seq_nrs: [16]u16 = undefined;
        const count = self.sock.collectRetransmits(&entries, now_us);
        for (entries[0..count], seq_nrs[0..count]) |entry, *seq_nr| seq_nr.* = entry.seq_nr;
        try std.testing.expectEqualSlices(u16, expected, seq_nrs[0..count]);
    }
};

test "packets that later ones overtake are sent again once, and cut the window once" {
    const sender = try TestSender.create(10);
    defer sender.destroy();
    const sock = &sender.sock;
    sender.receive(.{ .ack_nr = 9, .sacked = &.{ 11, 13 }, .at = 1_100_000 });
    try sender.expectResent(1_100_000, &.{});
    sender.receive(.{ .ack_nr = 9, .sacked = &.{ 11, 13, 14, 15 }, .at = 1_100_000 });
    const window = sock.ledbat.window();
    try std.testing.expect(window < 60_000);
    try sender.expectResent(1_100_000, &.{ 10, 12 });
    for (0..20) |_| sender.receive(.{ .ack_nr = 9, .sacked = &.{ 11, 13, 14, 15, 16 }, .at = 1_200_000 });
    try sender.expectResent(1_200_000, &.{});
    try std.testing.expect(sock.ledbat.window() >= window);
}

test "a packet that is lost twice waits for the timeout, though later ones arrive" {
    const sender = try TestSender.create(10);
    defer sender.destroy();
    sender.receive(.{ .ack_nr = 9, .sacked = &.{ 11, 12, 13 }, .at = 1_100_000 });
    try sender.expectResent(1_100_000, &.{10});
    var now_us: u32 = 1_100_000;
    for (14..19) |last| {
        now_us += 90_000;
        sender.receive(.{ .ack_nr = 9, .sacked = &.{ 11, 12, 13, @intCast(last) }, .at = now_us });
        try std.testing.expect(!sender.sock.isTimedOut(now_us));
    }
    try std.testing.expect(sender.sock.isTimedOut(1_100_000 + sender.sock.rto));
}

test "duplicate ACKs do not use up the resends that a connection has" {
    const sender = try TestSender.create(2);
    defer sender.destroy();
    const sock = &sender.sock;
    for (0..30) |i| {
        sender.receive(.{ .ack_nr = 9, .at = 1_100_000 });
        try sender.expectResent(1_100_000, if (i == loss_threshold - 1) &.{10} else &.{});
    }
    for (0..sock.settings.data_resends) |_| {
        sock.handleTimeout(2_000_000);
        try std.testing.expect(!sock.timeout_close_pending);
        try sender.expectResent(2_000_000, &.{ 10, 11 });
    }
    sock.handleTimeout(2_000_000);
    try std.testing.expect(sock.timeout_close_pending);
}

test "DATA from the peer is no duplicate ACK" {
    const sender = try TestSender.create(2);
    defer sender.destroy();
    for (0..10) |_| sender.receive(.{ .ack_nr = 9, .at = 1_100_000, .packet_type = .st_data });
    try sender.expectResent(1_100_000, &.{});
}

test "after a timeout, the window limits what is sent again" {
    const sender = try TestSender.create(40);
    defer sender.destroy();
    const sock = &sender.sock;
    sock.handleTimeout(2_000_000);
    try std.testing.expectEqual(0, sock.bytesInFlight());
    try std.testing.expectEqual(0, sock.availablePayloadWindow());
    try sender.expectResent(2_000_000, &.{ 10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20 });
    // The others follow when those are acknowledged.
    try sender.expectResent(2_000_000, &.{});
    sender.receive(.{ .ack_nr = 12, .at = 2_100_000 });
    try sender.expectResent(2_100_000, &.{ 21, 22, 23, 24, 25, 26 });
}

test "an ACK ends the backoff" {
    const sender = try TestSender.create(2);
    defer sender.destroy();
    const sock = &sender.sock;
    for (0..3) |_| sock.handleTimeout(2_000_000);
    try std.testing.expectEqual(8 * initial_rto_us, sock.rto);
    sender.receive(.{ .ack_nr = 10, .at = 2_100_000 });
    try std.testing.expectEqual(initial_rto_us, sock.rto);
    for (0..sock.settings.data_resends) |_| sock.handleTimeout(3_000_000);
    try std.testing.expect(!sock.timeout_close_pending);
}

test "a snapshot shows what a stalled connection waits for" {
    const sender = try TestSender.create(2);
    defer sender.destroy();
    const sock = &sender.sock;
    sender.receive(.{ .ack_nr = 9, .at = 1_000_000, .window = 1234 });
    sock.ack_nr = 3;
    sock.handleTimeout(5_000_000);
    try std.testing.expectEqual(UtpSocket.Snapshot{
        .state = .connected,
        .next_seq = 12,
        .first_unacked = 10,
        .taken_seq = 3,
        .peer_window = 1234,
        .timeouts = 1,
        .timer_age_ms = 500,
        .silence_ms = 4500,
    }, sock.snapshot(5_500_000));
}

test "an idle connection keeps its window" {
    const sender = try TestSender.create(1);
    defer sender.destroy();
    sender.receive(.{ .ack_nr = 10, .at = 1_100_000 });
    try std.testing.expect(!sender.sock.isTimedOut(500_000_000));
}

test "a packet that waited for another one gives no round-trip time" {
    const sender = try TestSender.create(5);
    defer sender.destroy();
    const sock = &sender.sock;
    sock.updateRtt(100_000);
    sender.receive(.{ .ack_nr = 9, .sacked = &.{ 11, 12, 13 }, .at = 1_100_000 });
    try sender.expectResent(1_100_000, &.{10});
    // The SACK for 14 was lost.
    sender.receive(.{ .ack_nr = 14, .at = 9_000_000 });
    try std.testing.expect(sock.srtt < 200_000);
}

test "an ACK for what we have not sent is ignored" {
    const sender = try TestSender.create(2);
    defer sender.destroy();
    sender.receive(.{ .ack_nr = 12, .at = 1_100_000 });
    try std.testing.expectEqual(2, sender.sock.outBufCount());
    sender.receive(.{ .ack_nr = 11, .at = 1_100_000 });
    try std.testing.expectEqual(0, sender.sock.outBufCount());
}

test "a late packet does not bring back an old window" {
    const sender = try TestSender.create(1);
    defer sender.destroy();
    const sock = &sender.sock;
    sender.receive(.{ .ack_nr = 10, .at = 1_200_000, .window = 50_000 });
    sender.receive(.{ .ack_nr = 9, .at = 1_210_000, .sent_at = 1_100_000, .window = 0 });
    try std.testing.expectEqual(50_000, sock.peer_wnd_size);
    // The clock of the peer may jump.
    sender.receive(.{ .ack_nr = 10, .at = 1_200_000 + window_lifetime_us, .sent_at = 5, .window = 60_000 });
    try std.testing.expectEqual(60_000, sock.peer_wnd_size);
}

test "a closed window is probed with one byte until it opens" {
    const sender = try TestSender.create(1);
    defer sender.destroy();
    const sock = &sender.sock;
    sender.receive(.{ .ack_nr = 10, .at = 1_100_000, .window = 0 });
    const window = sock.ledbat.window();
    _ = try sock.queueSendBytes("something");
    try std.testing.expectEqual(0, sock.availablePayloadWindow());
    var now_us: u32 = 1_100_000;
    for (0..10) |i| {
        now_us += sock.rto;
        try std.testing.expect(sock.isTimedOut(now_us));
        sock.handleTimeout(now_us);
        try std.testing.expect(sock.rto <= max_probe_interval_us);
        if (i == 0) {
            try std.testing.expectEqual(1, sock.availablePayloadWindow());
            try sock.bufferSentPacket(11, &@as([Header.size + 1]u8, @splat(1)), 1, now_us);
            sock.consumePendingSend(1);
            try std.testing.expectEqual(0, sock.availablePayloadWindow());
        } else try sender.expectResent(now_us, &.{11});
        // The peer is alive, so this may go on.
        sender.receive(.{ .ack_nr = 10, .at = now_us, .window = 0 });
    }
    try std.testing.expect(!sock.timeout_close_pending);
    try std.testing.expectEqual(window, sock.ledbat.window());
    // The byte that it dropped goes at once.
    sender.receive(.{ .ack_nr = 10, .at = now_us + 1000, .window = 50_000 });
    try sender.expectResent(now_us + 1000, &.{11});
}

test "uTP send queue fits a framed MiB without excessive spare capacity" {
    var sock: UtpSocket = .{ .allocator = std.testing.allocator };
    defer sock.deinit();
    const header: [13]u8 = @splat(1);
    const block: [16 * 1024]u8 = @splat(2);
    for (0..64) |_| _ = try sock.queueSendParts(&.{ &header, &block });
    const frame_len = header.len + block.len;
    try std.testing.expectEqual(64 * frame_len, sock.pendingSendSlice().len);
    try std.testing.expect(sock.pending_send.capacity <= 1024 * 1024 + 64 * 1024);
    for (0..64) |i| {
        const frame = sock.pendingSendSlice()[i * frame_len ..][0..frame_len];
        try std.testing.expectEqualSlices(u8, &header, frame[0..header.len]);
        try std.testing.expectEqualSlices(u8, &block, frame[header.len..]);
    }
}

test "uTP queue appends a complete frame or leaves the unsent tail alone" {
    var bytes: [4096]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&bytes);
    var sock: UtpSocket = .{ .allocator = fixed.allocator() };
    defer sock.deinit();
    _ = try sock.queueSendBytes("ab");
    sock.consumePendingSend(1);
    const frame = try sock.queueSendParts(&.{ "head", "", "body" });
    try std.testing.expectEqualStrings("headbody", frame);
    frame[0] = 'H';
    const large: [8192]u8 = @splat(42);
    try std.testing.expectError(error.OutOfMemory, sock.queueSendParts(&.{ "bad", &large }));
    try std.testing.expectEqualStrings("bHeadbody", sock.pendingSendSlice());
}

test "uTP stream packet respects both pending bytes and the current window" {
    var sock: UtpSocket = .{ .state = .connected, .peer_wnd_size = 23 };
    try std.testing.expect(sock.prepareDataPacket(0, 7) == null);
    try std.testing.expectEqual(9, sock.prepareDataPacket(9, 7).?.payload_len);
    const fragment = sock.prepareDataPacket(90000, 7).?;
    try std.testing.expectEqual(23, fragment.payload_len);
    try std.testing.expectEqualSlices(u8, &sock.createDataPacket(23, 7).?, &fragment.header);
    try std.testing.expect(sock.createDataPacket(24, 7) == null);
    sock.peer_wnd_size = 0;
    try std.testing.expect(sock.prepareDataPacket(9, 7) == null);
    sock.may_probe = true;
    try std.testing.expectEqual(1, sock.prepareDataPacket(9, 7).?.payload_len);
    try std.testing.expectEqual(1, sock.seq_nr);
}

test "uTP drains by cursor and reclaims space on the next append" {
    var sock: UtpSocket = .{ .allocator = std.testing.allocator };
    defer sock.deinit();
    _ = try sock.queueSendBytes("abcde");
    sock.consumePendingSend(3);
    try std.testing.expectEqual(3, sock.pending_send_offset);
    try std.testing.expectEqualStrings("de", sock.pendingSendSlice());
    _ = try sock.queueSendBytes("fg");
    try std.testing.expectEqual(0, sock.pending_send_offset);
    try std.testing.expectEqualStrings("defg", sock.pendingSendSlice());
    sock.consumePendingSend(100);
    try std.testing.expectEqual(0, sock.pending_send.items.len);
    try std.testing.expect(!sock.hasPendingSend());
}

test "an active UDP send keeps the datagram immutable through timeout and ACK" {
    var pool = try initTestPacketPool();
    defer pool.deinit();
    var sock: UtpSocket = .{
        .allocator = std.testing.allocator,
        .packet_pool = &pool,
        .state = .connected,
        .send_id = 42,
        .recv_id = 41,
        .seq_nr = 10,
        .out_seq_start = 10,
    };
    defer sock.deinit();
    const header = sock.createDataPacket(5, 1_000_000) orelse return error.WindowBlocked;
    const handle = try sock.bufferData(10, &header, "hello", 5, 1_000_000);
    pool.retainSend(handle);
    sock.handleTimeout(1_500_000);
    var entries: [1]RetransmitEntry = undefined;
    try std.testing.expectEqual(0, sock.collectRetransmits(&entries, 2_000_000));
    try std.testing.expectEqualSlices(u8, &header, handle.bytes()[0..Header.size]);
    try std.testing.expectEqualStrings("hello", handle.bytes()[Header.size..]);

    pool.free(handle);
    try std.testing.expectEqual(1, sock.collectRetransmits(&entries, 2_000_100));
    try std.testing.expectEqual(handle.buf.ptr, entries[0].data.ptr);
    pool.retainSend(entries[0].handle);
    _ = sock.processPacket(.{
        .packet_type = .st_state,
        .extension = .none,
        .connection_id = 41,
        .timestamp_us = 2_000_200,
        .timestamp_diff_us = 100,
        .wnd_size = 65536,
        .seq_nr = 1,
        .ack_nr = 10,
    }, &.{}, 2_000_300);
    try std.testing.expectEqual(0, sock.outBufCount());
    try std.testing.expectEqual(handle.capacity, pool.stats().used_bytes);
    pool.free(entries[0].handle);
    try std.testing.expectEqual(0, pool.stats().used_bytes);
}

test "uTP socket and process result stay compact" {
    try std.testing.expect(@sizeOf(UtpSocket) < 1024);
    try std.testing.expect(@sizeOf(ProcessResult) < 256);
}

test "in-order data never allocates reorder state or selective ACK" {
    const allocator = std.testing.allocator;
    var sock = UtpSocket{};
    sock.allocator = allocator;
    sock.state = .connected;
    sock.send_id = 10;
    sock.ack_nr = 0;
    defer sock.deinit();

    for (1..10) |i| {
        const result = sock.processPacket(makeReorderHdr(@intCast(i)), "data", 200);
        try std.testing.expect(result.data != null);
        try std.testing.expectEqual(@as(u16, 0), result.reorder_delivered);
        try std.testing.expectEqual(@as(usize, 0), result.reorder_data.len);
        try std.testing.expectEqual(@as(u8, Header.size), result.response_len);
        try std.testing.expectEqual(Extension.none, Header.decode(result.response.?[0..Header.size]).?.extension);
        try std.testing.expect(sock.reorder == null);
    }
    try std.testing.expect(sock.buildSelectiveAck() == null);
}

test "reorder count stays exact on duplicate and OOM" {
    const allocator = std.testing.allocator;
    var sock = UtpSocket{};
    sock.allocator = allocator;
    sock.state = .connected;
    sock.send_id = 10;
    sock.ack_nr = 0;
    defer sock.deinit();

    _ = sock.processPacket(makeReorderHdr(3), "three", 200);
    try std.testing.expectEqual(@as(u16, 1), sock.reorder.?.reorder_count);
    _ = sock.processPacket(makeReorderHdr(3), "dup", 200);
    try std.testing.expectEqual(@as(u16, 1), sock.reorder.?.reorder_count);
    try std.testing.expectEqualStrings("three", sock.reorder.?.reorder_buf[3].data.?);
    _ = sock.processPacket(makeReorderHdr(2), "two", 200);
    try std.testing.expectEqual(@as(u16, 2), sock.reorder.?.reorder_count);

    var failing: std.testing.FailingAllocator = .init(allocator, .{});
    sock.allocator = failing.allocator();
    failing.fail_index = failing.alloc_index;

    // A duplicate of buffered seq 3 under OOM must preserve seq 3 without
    // even attempting an allocation.
    _ = sock.processPacket(makeReorderHdr(3), "oom-dup", 200);
    try std.testing.expectEqual(@as(u16, 2), sock.reorder.?.reorder_count);
    try std.testing.expect(sock.reorder.?.reorder_buf[3].present);
    try std.testing.expectEqualStrings("three", sock.reorder.?.reorder_buf[3].data.?);
    try std.testing.expect(!failing.has_induced_failure);

    // OOM on a brand-new out-of-order sequence leaves existing entries and
    // their count intact too.
    _ = sock.processPacket(makeReorderHdr(4), "oom-new", 200);
    try std.testing.expect(failing.has_induced_failure);
    try std.testing.expectEqual(@as(u16, 2), sock.reorder.?.reorder_count);
    try std.testing.expect(sock.reorder.?.reorder_buf[2].present);
    try std.testing.expect(sock.reorder.?.reorder_buf[3].present);
    try std.testing.expectEqualStrings("three", sock.reorder.?.reorder_buf[3].data.?);
    try std.testing.expect(!sock.reorder.?.reorder_buf[4].present);
    sock.allocator = allocator;

    // Filling the gap delivers both seq 2 and the preserved seq 3.
    const result = sock.processPacket(makeReorderHdr(1), "one", 200);
    try std.testing.expectEqual(@as(u16, 2), result.reorder_delivered);
    try std.testing.expectEqual(@as(usize, 2), result.reorder_data.len);
    try std.testing.expectEqualStrings("two", result.reorder_data[0].?);
    try std.testing.expectEqualStrings("three", result.reorder_data[1].?);
    try std.testing.expectEqual(@as(u16, 0), sock.reorder.?.reorder_count);
    try std.testing.expectEqual(@as(u16, 3), sock.ack_nr);
}

test "reorder delivered batch is freed on next in-order packet" {
    const allocator = std.testing.allocator;
    var sock = UtpSocket{};
    sock.allocator = allocator;
    sock.state = .connected;
    sock.send_id = 10;
    sock.ack_nr = 0;
    defer sock.deinit();

    _ = sock.processPacket(makeReorderHdr(2), "buffered", 200);
    const first = sock.processPacket(makeReorderHdr(1), "gap", 200);
    try std.testing.expectEqual(@as(u16, 1), first.reorder_delivered);
    try std.testing.expectEqualStrings("buffered", first.reorder_data[0].?);
    const r = sock.reorder.?;
    try std.testing.expectEqual(@as(u16, 0), r.reorder_count);
    try std.testing.expectEqual(@as(u16, 1), r.delivered_count);
    try std.testing.expect(r.delivered_payloads[0] != null);

    // The next in-order packet sees reorder_count == 0, but must still free
    // the previous batch's delivered payloads.
    const second = sock.processPacket(makeReorderHdr(3), "next", 300);
    try std.testing.expectEqual(@as(u16, 0), second.reorder_delivered);
    try std.testing.expectEqual(@as(usize, 0), second.reorder_data.len);
    try std.testing.expectEqual(@as(u16, 0), r.delivered_count);
    try std.testing.expectEqual(@as(?[]u8, null), r.delivered_payloads[0]);
}

test "reorder handles sequence wrap 65534, 65535, 0, 1" {
    const allocator = std.testing.allocator;
    var sock = UtpSocket{};
    sock.allocator = allocator;
    sock.state = .connected;
    sock.send_id = 10;
    sock.ack_nr = 65533;
    defer sock.deinit();

    _ = sock.processPacket(makeReorderHdr(65535), "a", 200);
    const r0 = sock.processPacket(makeReorderHdr(0), "b", 200);
    const resp = r0.response.?;
    try std.testing.expectEqual(Extension.selective_ack, Header.decode(resp[0..Header.size]).?.extension);
    const sack = SelectiveAck.decode(resp[Header.size..r0.response_len]).?;
    try std.testing.expect(sack.isAcked(0));
    try std.testing.expect(sack.isAcked(1));
    try std.testing.expect(!sack.isAcked(2));
    _ = sock.processPacket(makeReorderHdr(1), "c", 200);

    const result = sock.processPacket(makeReorderHdr(65534), "gap", 200);
    try std.testing.expectEqualStrings("gap", result.data.?);
    try std.testing.expectEqual(@as(u16, 3), result.reorder_delivered);
    try std.testing.expectEqualStrings("a", result.reorder_data[0].?);
    try std.testing.expectEqualStrings("b", result.reorder_data[1].?);
    try std.testing.expectEqualStrings("c", result.reorder_data[2].?);
    try std.testing.expectEqual(@as(u16, 1), sock.ack_nr);
    try std.testing.expectEqual(@as(u16, 0), sock.reorder.?.reorder_count);
    try std.testing.expect(sock.buildSelectiveAck() == null);
    const final_hdr = Header.decode(result.response.?[0..Header.size]).?;
    try std.testing.expectEqual(Extension.none, final_hdr.extension);
    try std.testing.expectEqual(@as(u16, 1), final_hdr.ack_nr);
}

test "FIN and RESET with buffered reorder entries return empty reorder data" {
    const allocator = std.testing.allocator;
    for ([_]PacketType{ .st_fin, .st_reset }) |kind| {
        var sock = UtpSocket{};
        sock.allocator = allocator;
        sock.state = .connected;
        sock.send_id = 10;
        sock.ack_nr = 0;
        _ = sock.processPacket(makeReorderHdr(5), "xxx", 200);
        _ = sock.processPacket(makeReorderHdr(7), "yyy", 200);
        try std.testing.expectEqual(@as(u16, 2), sock.reorder.?.reorder_count);

        const hdr = Header{
            .packet_type = kind,
            .extension = .none,
            .connection_id = 10,
            .timestamp_us = 300,
            .timestamp_diff_us = 0,
            .wnd_size = 0,
            .seq_nr = 1,
            .ack_nr = 0,
        };
        const result = sock.processPacket(hdr, &.{}, 300);
        try std.testing.expectEqual(@as(u16, 0), result.reorder_delivered);
        try std.testing.expectEqual(@as(usize, 0), result.reorder_data.len);
        try std.testing.expect(sock.state == .closed or sock.state == .reset);
        try std.testing.expect(sock.reorder != null);
        sock.deinit();
        try std.testing.expect(sock.reorder == null);
    }
}

const CounterDifferentialHarness = struct {
    pool: UtpPacketPool,
    failing: std.testing.FailingAllocator,
    sock: UtpSocket = .{},
    retained: std.ArrayList(UtpPacketHandle) = .empty,
    rng: std.Random.DefaultPrng,
    now_us: u32 = 1_000_000,

    fn create(seed: u64, base_seq: u16) !*CounterDifferentialHarness {
        const self = try std.testing.allocator.create(CounterDifferentialHarness);
        errdefer std.testing.allocator.destroy(self);
        self.* = .{
            .pool = try initTestPacketPool(),
            .failing = std.testing.FailingAllocator.init(std.testing.allocator, .{}),
            .rng = std.Random.DefaultPrng.init(seed),
            .sock = .{},
        };
        self.sock.allocator = self.failing.allocator();
        self.sock.packet_pool = &self.pool;
        self.sock.state = .connected;
        self.sock.send_id = 42;
        self.sock.recv_id = 41;
        self.sock.seq_nr = base_seq;
        self.sock.out_seq_start = base_seq;
        self.sock.ledbat.cwnd = Ledbat.max_cwnd;
        self.sock.peer_wnd_size = default_recv_window;
        return self;
    }

    fn destroy(self: *CounterDifferentialHarness) void {
        for (self.retained.items) |handle| self.pool.free(handle);
        self.retained.deinit(std.testing.allocator);
        self.sock.deinit();
        std.debug.assert(self.sock.bytes_in_flight == 0);
        std.debug.assert(self.sock.resend_pending_count == 0);
        std.debug.assert(self.pool.stats().used_bytes == 0);
        self.pool.deinit();
        std.testing.allocator.destroy(self);
    }

    fn next(self: *CounterDifferentialHarness, comptime T: type, max: T) T {
        return self.rng.random().uintLessThan(T, max);
    }

    fn setOom(self: *CounterDifferentialHarness, enabled: bool) void {
        if (enabled) {
            self.failing.fail_index = self.failing.alloc_index;
            self.failing.resize_fail_index = self.failing.resize_index;
        } else {
            self.failing.fail_index = std.math.maxInt(usize);
            self.failing.resize_fail_index = std.math.maxInt(usize);
        }
    }

    fn assertCounters(self: *CounterDifferentialHarness) !void {
        const expected = self.sock.outstandingScan();
        try std.testing.expectEqual(expected.in_flight, self.sock.bytes_in_flight);
        try std.testing.expectEqual(expected.waits_for_resend, self.sock.resend_pending_count > 0);
        var pending: u16 = 0;
        for (self.sock.out_buf.items[self.sock.out_buf_head..]) |*pkt| {
            if (!pkt.acked and pkt.needs_resend) pending += 1;
        }
        try std.testing.expectEqual(pending, self.sock.resend_pending_count);
        self.sock.assertOutstandingCounters();
    }

    fn sendPacket(self: *CounterDifferentialHarness) void {
        if (self.sock.state != .connected) return;
        const want: usize = 1 + self.next(u16, max_payload);
        const prepared = self.sock.prepareDataPacket(want, self.now_us) orelse return;
        var body: [max_payload]u8 = @splat(0xab);
        _ = self.sock.bufferData(
            self.sock.seq_nr,
            &prepared.header,
            body[0..prepared.payload_len],
            prepared.payload_len,
            self.now_us,
        ) catch return;
    }

    fn randomWindow(self: *CounterDifferentialHarness) u32 {
        return switch (self.next(u32, 8)) {
            0 => 0,
            1 => self.next(u32, 3) * 700,
            2 => default_recv_window,
            else => @max(@as(u32, 1400), self.next(u32, 64 * 1024)),
        };
    }

    fn makeAckHeader(self: *CounterDifferentialHarness, ack_nr: u16, selective_ack: bool, window: u32) Header {
        return .{
            .packet_type = .st_state,
            .extension = if (selective_ack) .selective_ack else .none,
            .connection_id = self.sock.recv_id,
            .timestamp_us = self.now_us,
            .timestamp_diff_us = self.next(u32, 100_000),
            .wnd_size = window,
            .seq_nr = 1,
            .ack_nr = ack_nr,
        };
    }

    fn ackAction(self: *CounterDifferentialHarness) void {
        const count = self.sock.outBufCount();
        const ahead: u16 = if (count == 0) 0 else self.next(u16, count + 1);
        const ack_nr: u16 = if (ahead == 0)
            self.sock.out_seq_start -% 1
        else
            self.sock.out_seq_start +% (ahead - 1);

        var maybe_sack: ?SelectiveAck = null;
        if (self.next(u32, 4) != 0) {
            const len: u8 = 1 + self.next(u8, sack_bitmask_max);
            var sack = SelectiveAck{ .next_extension = .none, .len = len };
            self.rng.random().bytes(sack.bitmask[0..sack.len]);
            if (count > 0 and self.next(u32, 2) == 0) {
                const idx = self.next(usize, count);
                const pkt = &self.sock.out_buf.items[self.sock.out_buf_head + idx];
                const bit_index = seqDiff(pkt.seq_nr, ack_nr +% 2);
                if (bit_index >= 0) {
                    const bit: u16 = @intCast(bit_index);
                    if (bit < @as(u16, sack.len) * 8) sack.setBit(bit);
                }
            }
            maybe_sack = sack;
        }
        const hdr = self.makeAckHeader(ack_nr, maybe_sack != null, self.randomWindow());
        _ = self.sock.processPacketWithSack(hdr, &.{}, self.now_us, maybe_sack);
    }

    fn ackLostAction(self: *CounterDifferentialHarness) void {
        const packets = self.sock.out_buf.items[self.sock.out_buf_head..];
        var candidates: usize = 0;
        for (packets) |*pkt| {
            if (!pkt.acked and pkt.needs_resend) candidates += 1;
        }
        if (candidates == 0) return;

        var pick = self.next(usize, candidates);
        var target: ?*OutPacket = null;
        for (packets) |*pkt| {
            if (!pkt.acked and pkt.needs_resend) {
                if (pick == 0) {
                    target = pkt;
                    break;
                }
                pick -= 1;
            }
        }
        const pkt = target orelse return;
        if (self.next(u32, 2) == 0) {
            const hdr = self.makeAckHeader(pkt.seq_nr, false, self.randomWindow());
            _ = self.sock.processPacket(hdr, &.{}, self.now_us);
            return;
        }
        const ack_nr = self.sock.out_seq_start -% 1;
        const bit_index = seqDiff(pkt.seq_nr, ack_nr +% 2);
        if (bit_index < 0 or @as(u16, @intCast(bit_index)) >= @as(u16, sack_bitmask_max) * 8) {
            const hdr = self.makeAckHeader(pkt.seq_nr, false, self.randomWindow());
            _ = self.sock.processPacket(hdr, &.{}, self.now_us);
            return;
        }
        var sack = SelectiveAck{ .next_extension = .none, .len = sack_bitmask_max };
        sack.setBit(@intCast(bit_index));
        const hdr = self.makeAckHeader(ack_nr, true, self.randomWindow());
        _ = self.sock.processPacketWithSack(hdr, &.{}, self.now_us, sack);
    }

    fn tripleDupAckAction(self: *CounterDifferentialHarness) !void {
        if (self.sock.outBufCount() == 0) return;
        const ack_nr = self.sock.out_seq_start -% 1;
        for (0..3) |_| {
            const hdr = self.makeAckHeader(ack_nr, false, default_recv_window);
            _ = self.sock.processPacket(hdr, &.{}, self.now_us);
            try self.assertCounters();
        }
    }

    fn timeoutAction(self: *CounterDifferentialHarness) void {
        self.sock.handleTimeout(self.now_us);
        if (self.sock.state == .reset) {
            self.sock.state = .connected;
            self.sock.timeout_close_pending = false;
            self.sock.unanswered_timeouts = 0;
        }
    }

    fn collectAction(self: *CounterDifferentialHarness) void {
        var entries: [max_outbuf]RetransmitEntry = undefined;
        const out_len: usize = if (self.next(u32, 8) == 0)
            entries.len
        else
            1 + self.next(usize, 63);
        _ = self.sock.collectRetransmits(entries[0..out_len], self.now_us);
    }

    fn retainAction(self: *CounterDifferentialHarness) !void {
        if (self.retained.items.len >= max_outbuf) return;
        const packets = self.sock.out_buf.items[self.sock.out_buf_head..];
        var candidates: usize = 0;
        for (packets) |*pkt| {
            if (pkt.acked) continue;
            const handle = pkt.handle orelse continue;
            if (self.pool.isShared(handle)) continue;
            candidates += 1;
        }
        if (candidates == 0) return;

        var pick = self.next(usize, candidates);
        for (packets) |*pkt| {
            if (pkt.acked) continue;
            const handle = pkt.handle orelse continue;
            if (self.pool.isShared(handle)) continue;
            if (pick == 0) {
                self.pool.retainSend(handle);
                self.retained.append(std.testing.allocator, handle) catch |err| {
                    self.pool.free(handle);
                    return err;
                };
                return;
            }
            pick -= 1;
        }
    }

    fn releaseAction(self: *CounterDifferentialHarness) void {
        if (self.retained.items.len == 0) return;
        const idx = self.next(usize, self.retained.items.len);
        const last_index = self.retained.items.len - 1;
        const handle = self.retained.items[idx];
        self.retained.items[idx] = self.retained.items[last_index];
        self.retained.items.len = last_index;
        self.pool.free(handle);
    }
};

test "outstanding counters match scan across randomized uTP state changes" {
    const bases = [_]u16{ 65530, 1, 12345, 60000, 0 };
    var total_steps: usize = 0;
    for (bases, 0..) |base, round| {
        const h = try CounterDifferentialHarness.create(
            0x9e3779b97f4a7c15 ^ (@as(u64, round) *% 0x100000001b3),
            base,
        );
        defer h.destroy();

        var reached_full = false;
        for (0..1000) |step| {
            h.now_us +%= 1 + h.next(u32, 200_000);
            h.setOom(h.next(u32, 8) == 0);
            if (step < 580) {
                h.sendPacket();
            } else {
                switch (h.next(u32, 100)) {
                    0...24 => h.sendPacket(),
                    25...39 => h.ackAction(),
                    40...47 => h.ackLostAction(),
                    48...54 => try h.tripleDupAckAction(),
                    55...64 => h.timeoutAction(),
                    65...79 => h.collectAction(),
                    80...89 => try h.retainAction(),
                    90...99 => h.releaseAction(),
                    else => unreachable,
                }
            }
            try h.assertCounters();
            if (h.sock.outBufCount() == max_outbuf) reached_full = true;
            total_steps += 1;
        }
        try std.testing.expect(reached_full);
        h.setOom(false);
    }
    try std.testing.expectEqual(@as(usize, 5000), total_steps);
}
