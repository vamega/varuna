//! What the daemon does with the peers behind its uTP connections. The packets of
//! the other end are written here.

const std = @import("std");
const printReport = @import("logging").report;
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
        // The dials over TCP that wait for their time limit.
        for (0..10) |_| self.el.io.advance(std.time.ns_per_s) catch {};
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
        var packet_iter = self.el.utp_send_queue.iterator();
        while (packet_iter.nextPtr()) |packet| {
            const header = Header.decode(packet.data[0..packet.len]).?;
            buf[n] = .{ .header = header, .payload_len = packet.len - Header.size, .first_byte = if (packet.len > Header.size) packet.data[Header.size] else 0 };
            n += 1;
        }
        self.el.utp_send_queue.len = 0;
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

    /// Both transports for dials, no answer over TCP, and some peers to dial.
    fn withoutTcp(self: *Harness, peers: []const net.Address) !u32 {
        try self.init();
        self.el.clock = .simAtSecs(1000);
        self.el.io.config.faults.connect_latency_ns = 10 * std.time.ns_per_s;
        const torrent = try self.el.addTorrentContext(.{ .shared_fds = &.{}, .info_hash = @splat(1), .peer_id = @splat(2) });
        for (peers) |peer| try testing.expect(try self.el.enqueuePeerCandidate(peer, torrent, .tracker));
        return torrent;
    }

    /// Lets time pass until the next dial.
    fn nextDial(self: *Harness, max_seconds: u32) !?Dial {
        for (0..max_seconds) |_| {
            self.el.clock.advanceSecs(1);
            try self.el.io.advance(std.time.ns_per_s);
            varuna.io.utp_handler.utpTick(&self.el);
            const before = self.el.peer_count;
            self.el.processPeerCandidates();
            if (self.el.peer_count == before) continue;
            try testing.expectEqual(before + 1, self.el.peer_count);
            const slots = self.el.active_peer_slots.items;
            const peer = &self.el.peers[slots[slots.len - 1]];
            return .{ .at = self.el.clock.now() - 1000, .over = peer.transport, .to = peer.address.getPort() };
        }
        return null;
    }

    fn expectDial(self: *Harness, max_seconds: u32, over: Transport, to: net.Address) !void {
        const dial = try self.nextDial(max_seconds) orelse return error.NoDial;
        try testing.expectEqual(over, dial.over);
        try testing.expectEqual(to.getPort(), dial.to);
    }
};

const Transport = varuna.io.types.Transport;
const Dial = struct { at: i64, over: Transport, to: u16 };
const other = net.Address.initIp4(.{ 10, 0, 0, 2 }, 2000);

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
        for ([_]varuna.net.utp.PacketType{ .st_fin, .st_reset }) |goodbye| for ([_]bool{ false, true }) |is_draining| {
            var h: Harness = undefined;
            try h.init();
            defer h.deinit();
            h.el.encryption_mode = mode;
            const torrent = try h.el.addTorrentContext(.{ .shared_fds = &.{}, .info_hash = @splat(1), .peer_id = @splat(2) });
            _ = try h.el.addUtpPeerWithSwarmHash(remote, torrent, @splat(1));
            const encrypted = try h.accept();
            try testing.expect(encrypted.payload_len != 68);
            const id = encrypted.header.connection_id -% 1;
            h.el.draining = is_draining;
            h.receive(packetOf(goodbye, id, 1, encrypted.header.seq_nr));
            if (mode == .forced or is_draining) {
                try testing.expectEqual(0, h.el.peer_count);
                continue;
            }
            // Leave out the ACK of the FIN.
            const queue = &h.el.utp_send_queue;
            while (Header.decode(queue.front().?.data[0..queue.front().?.len]).?.packet_type != .st_syn) _ = queue.popFront().?;
            const plain = try h.accept();
            try testing.expectEqual(68, plain.payload_len);
            try testing.expectEqual(19, plain.first_byte);

            // It does not go on for ever.
            h.receive(packetOf(goodbye, plain.header.connection_id -% 1, 1, plain.header.seq_nr));
            try testing.expectEqual(0, h.el.peer_count);
        };
    }
}

test "a peer that does not answer is dialed over TCP and uTP in turns, and hardly more often" {
    var counts: [2]usize = undefined;
    for ([_]varuna.config.TransportDisposition{ .tcp_only, .tcp_and_utp }, &counts) |transports, *count| {
        var h: Harness = undefined;
        _ = try h.withoutTcp(&.{remote});
        defer h.deinit();
        h.el.transport_disposition = transports;
        var dials: [16]Dial = undefined;
        count.* = 0;
        while (try h.nextDial(400)) |dial| {
            h.el.utp_send_queue.len = 0;
            dials[count.*] = dial;
            count.* += 1;
            if (dial.at > 3000) break;
        }
        for (dials[0..count.*], 0..) |dial, i| {
            const over: Transport = if (transports.outgoing_utp and i % 2 == 1) .utp else .tcp;
            try testing.expectEqual(over, dial.over);
            // Only the first dial over uTP comes at once.
            if (i > 0) try testing.expectEqual(i == 1 and over == .utp, dial.at - dials[i - 1].at < 30);
        }
    }
    try testing.expect(counts[0] > 8);
    try testing.expect(counts[1] <= counts[0] + 1);
}

test "a peer that answers only over uTP gets the handshake, and is dialed there again" {
    for ([_]varuna.crypto.mse.EncryptionMode{ .disabled, .preferred, .forced }) |mode| {
        for ([_]bool{ true, false }) |is_refused| {
            var h: Harness = undefined;
            _ = try h.withoutTcp(&.{remote});
            defer h.deinit();
            h.el.encryption_mode = mode;
            if (is_refused) h.el.io.config.faults.connect_error_probability = 1;
            try h.expectDial(1, .tcp, remote);
            try h.expectDial(8, .utp, remote);
            const first = try h.accept();
            try testing.expectEqual(mode == .disabled, first.payload_len == 68);
            try testing.expectEqual(0, h.el.half_open_count);
            h.el.removePeer(h.el.active_peer_slots.items[0]);
            var buf: [8]Packet = undefined;
            _ = h.sent(&buf);
            try h.expectDial(61, .utp, remote);
        }
    }
}

test "a peer that refuses uTP too is not dialed again at once" {
    var h: Harness = undefined;
    _ = try h.withoutTcp(&.{remote});
    defer h.deinit();
    try h.expectDial(1, .tcp, remote);
    try h.expectDial(8, .utp, remote);
    var buf: [8]Packet = undefined;
    const syn = h.sent(&buf);
    h.receive(packetOf(.st_reset, syn[0].header.connection_id, 1, syn[0].header.seq_nr));
    try testing.expectEqual(0, h.el.peer_count);
    try testing.expectEqual(null, try h.nextDial(55));
    try h.expectDial(10, .tcp, remote);
}

test "a dial over uTP waits for peers that nobody dialed yet, and for the limits" {
    var h: Harness = undefined;
    _ = try h.withoutTcp(&.{ remote, other });
    defer h.deinit();
    h.el.max_half_open = 1;
    try h.expectDial(1, .tcp, remote);
    try h.expectDial(8, .tcp, other);
    try h.expectDial(8, .utp, remote);
    h.el.max_half_open = 0;
    try testing.expectEqual(null, try h.nextDial(20));
    h.el.max_half_open = 1;
    try h.expectDial(2, .utp, other);
}

test "no dial over uTP to a banned peer, or without the network that all must use" {
    var h: Harness = undefined;
    _ = try h.withoutTcp(&.{ remote, other });
    defer h.deinit();
    var bans: varuna.net.ban_list.BanList = .init(a);
    defer bans.deinit();
    h.el.ban_list = &bans;
    h.el.max_half_open = 1;
    try h.expectDial(1, .tcp, remote);
    try h.expectDial(8, .tcp, other);
    _ = try bans.banIp(remote, null, .manual);
    try h.expectDial(8, .utp, other);

    // The network goes away during a dial: that says nothing about the peer.
    h.el.source.trouble = error.BindAddressUnavailable;
    try testing.expectEqual(null, try h.nextDial(200));
    h.el.source.trouble = null;
    try h.expectDial(2, .utp, other);
}

test "a peer goes back to TCP if we have no connection over uTP left" {
    var h: Harness = undefined;
    _ = try h.withoutTcp(&.{remote});
    defer h.deinit();
    const manager = h.el.utp_manager.?;
    manager.settings.connect_timeout_ms = 1_000_000;
    manager.settings.syn_resends = 255;
    while (manager.connect(&h.el.random, other, h.el.clock.nowUs32())) |_| {} else |_| {}
    try h.expectDial(1, .tcp, remote);
    try testing.expectEqual(null, try h.nextDial(60));
    try h.expectDial(10, .tcp, remote);
}

test "a peer that is known to answer over uTP is dialed there first, unless the settings forbid it" {
    const Case = struct { transport: varuna.config.TransportDisposition, dials: [2]Transport };
    for ([_]Case{
        // Over TCP if uTP fails now.
        .{ .transport = .tcp_and_utp, .dials = .{ .utp, .tcp } },
        .{ .transport = .tcp_only, .dials = .{ .tcp, .tcp } },
        .{ .transport = .utp_only, .dials = .{ .utp, .utp } },
    }) |case| {
        errdefer printReport("with {any}\n", .{case});
        var h: Harness = undefined;
        const torrent = try h.withoutTcp(&.{remote});
        defer h.deinit();
        h.el.transport_disposition = case.transport;
        h.el.dialOverUtpFirst(remote, torrent);
        // Nobody knows this one.
        h.el.dialOverUtpFirst(other, torrent);
        for (case.dials) |over| {
            try h.expectDial(61, over, remote);
            h.el.utp_send_queue.len = 0;
        }
    }
}
