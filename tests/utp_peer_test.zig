//! What the daemon does with the peers behind its uTP connections. The packets of
//! the other end are written here.

const std = @import("std");
const varuna = @import("varuna");
const net = @import("net_compat");

const SimIO = varuna.io.sim_io.SimIO;
const EventLoop = varuna.io.event_loop.EventLoopOf(SimIO);
const UtpManager = varuna.net.utp_manager.UtpManager;
const Header = varuna.net.utp.Header;
const testing = std.testing;
const a = testing.allocator;

const remote = net.Address.initIp4(.{ 10, 0, 0, 1 }, 1000);

const Harness = struct {
    el: EventLoop,

    fn init(self: *Harness) !void {
        self.el = try .initBareWithIO(a, try SimIO.init(a, .{ .seed = 1 }), 0);
        const manager = try a.create(UtpManager); // owned by the event loop
        manager.* = .init(a);
        self.el.utp_manager = manager;
        // All that it sends stays in the queue.
        self.el.udp_fd = 1;
        for (&self.el.utp_send_slots) |*slot| slot.active = true;
    }

    fn deinit(self: *Harness) void {
        self.el.udp_fd = -1;
        for (&self.el.utp_send_slots) |*slot| slot.active = false;
        self.el.deinit();
    }

    fn receive(self: *Harness, header: Header) void {
        varuna.io.utp_handler.handleDatagram(&self.el, &header.encode(), remote);
    }

    /// The packets that it sent since the last call, with their payloads.
    fn sent(self: *Harness, buf: []Packet) []Packet {
        var n: usize = 0;
        for (self.el.utp_send_queue.items) |*packet| {
            const header = Header.decode(packet.data[0..packet.len]).?;
            buf[n] = .{ .header = header, .payload_len = packet.len - Header.size, .first_byte = if (packet.len > Header.size) packet.data[Header.size] else 0 };
            n += 1;
        }
        self.el.utp_send_queue.clearRetainingCapacity();
        return buf[0..n];
    }

    /// The other end takes the connection. Returns the first data that comes.
    fn accept(self: *Harness) !Packet {
        var buf: [8]Packet = undefined;
        const syn = self.sent(&buf);
        try testing.expectEqual(1, syn.len);
        try testing.expectEqual(.st_syn, syn[0].header.packet_type);
        self.receive(packetOf(.st_state, syn[0].header.connection_id, 1, syn[0].header.seq_nr));
        const answer = self.sent(&buf);
        try testing.expect(answer.len > 0);
        try testing.expectEqual(.st_data, answer[0].header.packet_type);
        return answer[0];
    }
};

const Packet = struct { header: Header, payload_len: usize, first_byte: u8 };

fn packetOf(kind: varuna.net.utp.PacketType, id: u16, seq_nr: u16, ack_nr: u16) Header {
    return .{
        .packet_type = kind,
        .extension = .none,
        .connection_id = id,
        .timestamp_us = 0,
        .timestamp_diff_us = 0,
        .wnd_size = 1 << 20,
        .seq_nr = seq_nr,
        .ack_nr = ack_nr,
    };
}

test "a banned peer cannot connect over uTP" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    var bans: varuna.net.ban_list.BanList = .init(a);
    defer bans.deinit();
    h.el.ban_list = &bans;
    h.receive(packetOf(.st_syn, 100, 1, 0));
    try testing.expectEqual(1, h.el.peer_count);
    h.el.removePeer(0);

    _ = try bans.banIp(remote, null, .manual);
    var buf: [8]Packet = undefined;
    _ = h.sent(&buf);
    h.receive(packetOf(.st_syn, 200, 1, 0));
    try testing.expectEqual(0, h.el.peer_count);
    try testing.expectEqual(0, h.el.utp_manager.?.connectionCount());
    const answer = h.sent(&buf);
    try testing.expectEqual(.st_reset, answer[answer.len - 1].header.packet_type);
}

test "a uTP peer without encryption is tried again without, unless encryption is a must" {
    for ([_]varuna.crypto.mse.EncryptionMode{ .preferred, .forced }) |mode| {
        for ([_]varuna.net.utp.PacketType{ .st_fin, .st_reset }) |goodbye| {
            var h: Harness = undefined;
            try h.init();
            defer h.deinit();
            h.el.encryption_mode = mode;
            const torrent = try h.el.addTorrentContext(.{ .shared_fds = &.{}, .info_hash = @splat(1), .peer_id = @splat(2) });
            _ = try h.el.addUtpPeerWithSwarmHash(remote, torrent, @splat(1));
            const encrypted = try h.accept();
            try testing.expect(encrypted.payload_len != 68);
            const id = encrypted.header.connection_id -% 1;
            h.receive(packetOf(goodbye, id, 1, encrypted.header.seq_nr));
            if (mode == .forced) {
                try testing.expectEqual(0, h.el.peer_count);
                continue;
            }
            // Leave out the ACK of the FIN.
            const queue = &h.el.utp_send_queue;
            while (Header.decode(queue.items[0].data[0..queue.items[0].len]).?.packet_type != .st_syn) _ = queue.orderedRemove(0);
            const plain = try h.accept();
            try testing.expectEqual(68, plain.payload_len);
            try testing.expectEqual(19, plain.first_byte);

            // It does not go on for ever.
            h.receive(packetOf(goodbye, plain.header.connection_id -% 1, 1, plain.header.seq_nr));
            try testing.expectEqual(0, h.el.peer_count);
        }
    }
}
