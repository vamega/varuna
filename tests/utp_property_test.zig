//! uTP is a reliable ordered byte stream. Whatever the network drops, reorders or
//! repeats, the receiver holds a prefix of what was sent, and all of it once the
//! loss stops or the stream closes.

const std = @import("std");
const varuna = @import("varuna");
const property = @import("property.zig");
const utp = varuna.net.utp;
const Header = utp.Header;

const Op = enum { send_a, send_b, deliver, drop, repeat, timeout, fin };
const Command = struct { op: Op, arg: u8 };
const Packet = struct { to: u1, len: u16, bytes: [utp.max_datagram]u8 };

test "uTP delivers every byte in order over a bad network" {
    try property.check(Command, 1_000, deliversInOrder);
}

const Network = struct {
    socks: [2]utp.UtpSocket = .{ .{}, .{} },
    /// By receiver: what the other side sent, and what arrived.
    sent: [2]std.ArrayList(u8) = .{ .empty, .empty },
    got: [2]std.ArrayList(u8) = .{ .empty, .empty },
    in_transit: std.ArrayList(Packet) = .empty,
    now: u32 = 1_000_000,
    next_byte: u8 = 0,

    const a = std.testing.allocator;

    fn post(self: *Network, to: u1, bytes: []const u8) !void {
        var p: Packet = .{ .to = to, .len = @intCast(bytes.len), .bytes = undefined };
        @memcpy(p.bytes[0..bytes.len], bytes);
        try self.in_transit.append(a, p);
    }

    fn send(self: *Network, from: u1, len: u16) !void {
        const sock = &self.socks[from];
        const header = sock.createDataPacket(len, self.now) orelse return;
        var datagram: [utp.max_datagram]u8 = undefined;
        @memcpy(datagram[0..Header.size], &header);
        const payload = datagram[Header.size..][0..len];
        for (payload) |*b| {
            b.* = self.next_byte;
            self.next_byte +%= 1;
        }
        try sock.bufferSentPacket(Header.decode(&header).?.seq_nr, datagram[0 .. Header.size + len], len, self.now);
        try self.sent[from ^ 1].appendSlice(a, payload);
        try self.post(from ^ 1, datagram[0 .. Header.size + len]);
    }

    fn finish(self: *Network, from: u1) !void {
        if (self.socks[from ^ 1].state != .connected) return;
        const header = try self.socks[from].createFinPacket(self.now) orelse return;
        try self.post(from ^ 1, &header);
    }

    fn deliver(self: *Network, index: usize, again: enum { once, repeat }) !void {
        const p = if (again == .repeat) self.in_transit.items[index] else self.in_transit.orderedRemove(index);
        self.now += 1000;
        const header = Header.decode(p.bytes[0..p.len]).?;
        var payload_start: usize = Header.size;
        var sack: ?utp.SelectiveAck = null;
        if (header.extension == .selective_ack) {
            sack = utp.SelectiveAck.decode(p.bytes[payload_start..p.len]);
            payload_start += 2 + @as(usize, sack.?.len);
        }
        const sock = &self.socks[p.to];
        const got = &self.got[p.to];
        const sent = self.sent[p.to].items;
        const r = sock.processPacketWithSack(header, p.bytes[payload_start..p.len], self.now, sack);
        if (r.data) |d| try got.appendSlice(a, d);
        for (r.reorder_data[0..r.reorder_delivered]) |d| try got.appendSlice(a, d.?);
        if (r.response) |response| try self.post(p.to ^ 1, response[0..r.response_len]);

        if (!std.mem.startsWith(u8, sent, got.items)) return error.StreamCorrupted;
        if (sock.state == .closed and got.items.len != sent.len) return error.ClosedBeforeAllDataArrived;
    }

    fn timeout(self: *Network) !void {
        for (&self.socks, 0..) |*sock, i| {
            self.now +%= sock.rto;
            if (sock.isTimedOut(self.now)) sock.handleTimeout(self.now);
            var out: [64]utp.RetransmitEntry = undefined;
            const n = sock.collectRetransmits(&out, self.now);
            for (out[0..n]) |entry| try self.post(@as(u1, @intCast(i)) ^ 1, entry.data);
        }
    }

    fn isDone(self: *const Network) bool {
        for (0..2) |to| {
            // A closed socket sends no more, and `deliver` checked what it got.
            if (self.socks[0].state == .closed or self.socks[1].state == .closed) return true;
            if (self.got[to].items.len != self.sent[to].items.len or self.socks[to].outBufCount() != 0) return false;
        }
        return true;
    }
};

fn deliversInOrder(commands: []const Command) !void {
    const a = std.testing.allocator;
    var pool = try utp.UtpPacketPool.init(a, .{
        .initial_bytes = 0,
        .growth_chunk_bytes = 0,
        .max_bytes = 2 * 1024 * 1024,
        .mtu_slot_bytes = utp.max_datagram,
    });
    defer pool.deinit();
    var net: Network = .{};
    defer {
        for (&net.socks) |*s| s.deinit();
        for (&net.sent) |*l| l.deinit(a);
        for (&net.got) |*l| l.deinit(a);
        net.in_transit.deinit(a);
    }
    for (&net.socks) |*s| {
        s.allocator = a;
        s.packet_pool = &pool;
        s.settings.data_resends = 255;
        s.settings.fin_resends = 255;
    }
    var random = varuna.runtime.Random.simRandom(1);
    const syn = try net.socks[0].connect(&random, net.now);
    const syn_ack = net.socks[1].acceptSyn(Header.decode(&syn).?, net.now);
    _ = net.socks[0].processPacket(Header.decode(&syn_ack).?, &.{}, net.now + 1000);
    // Sequence numbers wrap around soon.
    net.socks[0].seq_nr = 65530;
    net.socks[1].ack_nr = 65529;

    for (commands) |c| {
        const waiting = net.in_transit.items.len;
        switch (c.op) {
            .send_a => try net.send(0, @as(u16, c.arg) + 1),
            .send_b => try net.send(1, @as(u16, c.arg) + 1),
            .deliver => if (waiting > 0) try net.deliver(c.arg % waiting, .once),
            .repeat => if (waiting > 0) try net.deliver(c.arg % waiting, .repeat),
            .drop => if (waiting > 0) {
                _ = net.in_transit.orderedRemove(c.arg % waiting);
            },
            .timeout => try net.timeout(),
            // Rare, so that most streams grow before they end.
            .fin => if (c.arg < 32) try net.finish(@truncate(c.arg)),
        }
    }
    for (0..50) |_| {
        while (net.in_transit.items.len > 0) try net.deliver(0, .once);
        if (net.isDone()) return;
        try net.timeout();
    }
    return error.StreamDidNotFinish;
}
