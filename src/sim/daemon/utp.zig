//! uTP (BEP 29) for the simulated peers. It shares no code with the daemon, so
//! that a mistake does not cancel itself out. Some of its habits differ from
//! ours, as those of libtorrent do: when it sends an ACK, how long its
//! selective ACKs are, extensions that nobody knows, and small windows.

const std = @import("std");
const net = @import("net_compat");
const World = @import("world.zig");
const gpa = World.gpa;
const sec = World.sec;
const ms = World.ms;

const Kind = enum(u8) { data, fin, state, reset, syn, _ };
const header_len = 20;
const max_payload = 1380;
/// Bytes and packets that may be on the way.
const max_flight = 64 * 1024;
const first_timeout = sec;
/// So often in a row nobody answers before the connection ends.
const max_timeouts = 4;

fn before(a: u16, b: u16) bool {
    return @as(i16, @bitCast(a -% b)) < 0;
}

/// The uTP side of a peer: one UDP port with many connections.
pub const Port = struct {
    world: *World.World,
    host: *World.Host,
    number: u16,
    handler: World.Handler,
    streams: std.ArrayList(*Stream) = .empty,

    pub fn open(w: *World.World, host: *World.Host, number: u16, handler: World.Handler) *Port {
        const self = gpa.create(Port) catch @panic("OOM");
        self.* = .{ .world = w, .host = host, .number = number, .handler = handler };
        _ = w.bindUdp(host, number, .{ .ctx = self, .onDatagram = onDatagram });
        return self;
    }

    pub fn dial(self: *Port, ip: [4]u8, port: u16) *World.Tcp {
        const s = self.add(ip, port, self.world.rng().int(u16));
        s.send_id = s.recv_id +% 1;
        s.tcp.state = .connecting;
        s.send(.syn, &.{});
        return &s.tcp;
    }

    fn add(self: *Port, ip: [4]u8, port: u16, recv_id: u16) *Stream {
        const r = self.world.rng();
        const s = gpa.create(Stream) catch @panic("OOM");
        s.* = .{
            .port = self,
            .to = .initIp4(ip, port),
            .recv_id = recv_id,
            .send_id = recv_id -% 1,
            // Often near the end of the numbers.
            .next_seq = if (r.boolean()) r.int(u16) else 65535 - r.uintLessThan(u16, 200),
            .window = ([_]u32{ 16 * 1024, 64 * 1024, 1024 * 1024 })[r.uintLessThan(usize, 3)],
            .ack_delay = if (r.boolean()) 0 else r.uintLessThan(u64, 100 * ms),
            .sack = r.enumValue(@FieldType(Stream, "sack")),
            .odd_extension = r.uintLessThan(u8, 4) == 0,
            .tcp = .{ .host = self.host, .port = self.number, .remote_ip = ip, .remote_port = port, .handler = self.handler, .stream = s },
        };
        self.streams.append(gpa, s) catch @panic("OOM");
        return s;
    }

    fn onDatagram(ctx: *anyopaque, from: net.Address, data: []const u8) void {
        const self: *Port = @ptrCast(@alignCast(ctx));
        const w = self.world;
        const ip: [4]u8 = @bitCast(from.in.sa.addr);
        if (data.len < header_len or data[0] & 15 != 1 or data[0] >> 4 > 4)
            w.fail("bad-utp-packet", "{s} got {x}", .{ self.host.name, data[0..@min(data.len, 64)] });
        const kind: Kind = @fromBackingInt(data[0] >> 4);
        const id = std.mem.readInt(u16, data[2..4], .big);
        if (kind == .syn) {
            for (self.streams.items) |s| if (s.recv_id == id +% 1 and s.isFrom(ip, from.getPort())) return s.acknowledge();
            const s = self.add(ip, from.getPort(), id +% 1);
            s.got = std.mem.readInt(u16, data[16..18], .big);
            s.tcp.state = .open;
            s.last_time = std.mem.readInt(u32, data[4..8], .big);
            s.peer_window = std.mem.readInt(u32, data[12..16], .big);
            s.acknowledge();
            w.count(.utp_connections);
            return s.tcp.handler.?.onOpen(s.tcp.handler.?.ctx, &s.tcp);
        }
        for (self.streams.items) |s| {
            // A RESET for a connection that they forgot has the number that we sent.
            if (s.isFrom(ip, from.getPort()) and (s.recv_id == id or (kind == .reset and s.send_id == id)))
                return s.receive(kind, data);
        }
        if (kind == .reset) return;
        var bytes: [header_len]u8 = @splat(0);
        bytes[0] = @as(u8, @backingInt(Kind.reset)) << 4 | 1;
        std.mem.writeInt(u16, bytes[2..4], id, .big);
        w.sendDatagram(self.host, self.number, from, &bytes);
    }
};

pub const Stream = struct {
    port: *Port,
    to: net.Address,
    /// What the user of the stream sees.
    tcp: World.Tcp,
    recv_id: u16,
    send_id: u16,
    next_seq: u16,
    /// The last packet that came in order.
    got: u16 = 0,
    /// What came before an older one.
    early: std.ArrayList(Early) = .empty,
    flight: std.ArrayList(Packet) = .empty,
    waiting: std.ArrayList(u8) = .empty,
    peer_window: u32 = 0,
    /// The time in the last packet of the other end.
    last_time: u32 = 0,
    same_acks: u32 = 0,
    timeouts: u5 = 0,
    timer_runs: bool = false,
    /// When the last answer to a packet came, or the first of them was sent.
    waits_since: u64 = 0,
    ack_waits: bool = false,
    closing: bool = false,

    window: u32,
    ack_delay: u64,
    /// `long` is more than our own reorder buffer needs, and no multiple of 4.
    sack: enum { none, short, long },
    odd_extension: bool,

    const Early = struct { seq: u16, kind: Kind, data: []u8 };
    const Packet = struct { seq: u16, kind: Kind, data: []u8, arrived: bool = false, sent_again: bool = false };

    fn isFrom(self: *const Stream, ip: [4]u8, port: u16) bool {
        return std.mem.eql(u8, &self.tcp.remote_ip, &ip) and self.tcp.remote_port == port;
    }

    fn world(self: *const Stream) *World.World {
        return self.port.world;
    }

    // ── For the user ────────────────────────────────────────

    pub fn write(self: *Stream, bytes: []const u8) void {
        self.waiting.appendSlice(gpa, bytes) catch @panic("OOM");
        self.pump();
    }

    /// Send what waits, then a FIN. The user hears nothing more.
    pub fn finish(self: *Stream) void {
        self.closing = true;
        self.pump();
    }

    pub fn reset(self: *Stream) void {
        self.transmit(.reset, self.next_seq, &.{});
        self.forget();
    }

    // ── Sending ─────────────────────────────────────────────

    fn pump(self: *Stream) void {
        if (self.tcp.state == .connecting) return;
        const r = self.world().rng();
        while (self.waiting.items.len > 0) {
            var on_the_way: usize = 0;
            for (self.flight.items) |p| on_the_way += p.data.len;
            const allowed = @min(self.peer_window, max_flight);
            // With nothing on the way one packet finds out if there is room again.
            const room = if (self.flight.items.len == 0) @max(allowed, 1) else allowed -| on_the_way;
            var n: usize = @min(max_payload, self.waiting.items.len);
            if (room < n and self.flight.items.len > 0) return;
            n = @min(n, room);
            if (r.uintLessThan(u8, 10) == 0) n = r.intRangeAtMost(usize, 1, n);
            self.send(.data, self.waiting.items[0..n]);
            self.waiting.replaceRangeAssumeCapacity(0, n, &.{});
        }
        if (self.closing) {
            for (self.flight.items) |p| if (p.kind == .fin) return;
            self.send(.fin, &.{});
        }
    }

    /// A packet with its own number, which is sent until it has arrived.
    fn send(self: *Stream, kind: Kind, data: []const u8) void {
        const w = self.world();
        if (self.flight.items.len == 0) self.waits_since = w.now;
        self.flight.append(gpa, .{ .seq = self.next_seq, .kind = kind, .data = gpa.dupe(u8, data) catch @panic("OOM") }) catch @panic("OOM");
        self.transmit(kind, self.next_seq, data);
        self.next_seq +%= 1;
        if (!self.timer_runs) {
            self.timer_runs = true;
            w.after(first_timeout, self, onTimer);
        }
    }

    fn transmit(self: *Stream, kind: Kind, seq: u16, data: []const u8) void {
        const w = self.world();
        var bytes: [header_len + 2 + 6 + 2 + 255 + max_payload]u8 = undefined;
        const now: u32 = @truncate(w.now / 1000);
        bytes[0] = @as(u8, @backingInt(kind)) << 4 | 1;
        std.mem.writeInt(u16, bytes[2..4], if (kind == .syn) self.recv_id else self.send_id, .big);
        std.mem.writeInt(u32, bytes[4..8], now, .big);
        std.mem.writeInt(u32, bytes[8..12], if (self.last_time == 0) 0 else now -% self.last_time, .big);
        std.mem.writeInt(u32, bytes[12..16], self.window -| @as(u32, @intCast(self.tcp.received().len)), .big);
        std.mem.writeInt(u16, bytes[16..18], seq, .big);
        std.mem.writeInt(u16, bytes[18..20], self.got, .big);
        var len: usize = header_len;
        // Each extension begins with the kind of the next one.
        var next: *u8 = &bytes[1];
        if (self.odd_extension and kind != .syn) {
            next.* = 7;
            next = &bytes[len];
            bytes[len + 1] = 6;
            @memset(bytes[len + 2 ..][0..6], 0xaa);
            len += 8;
        }
        if (self.sack != .none and self.early.items.len > 0) {
            var bits: [120]u8 = @splat(0);
            var n: usize = 0;
            for (self.early.items) |e| {
                const bit = e.seq -% self.got -% 2;
                if (bit >= bits.len * 8) continue;
                bits[bit / 8] |= @as(u8, 1) << @intCast(bit % 8);
                n = @max(n, bit / 8 + 1);
            }
            n = if (self.sack == .short) std.mem.alignForward(usize, @max(n, 1), 4) else @max(n, 41);
            next.* = 1;
            next = &bytes[len];
            bytes[len + 1] = @intCast(n);
            @memcpy(bytes[len + 2 ..][0..n], bits[0..n]);
            len += 2 + n;
        }
        next.* = 0;
        @memcpy(bytes[len..][0..data.len], data);
        w.sendDatagram(self.port.host, self.port.number, self.to, bytes[0 .. len + data.len]);
    }

    fn acknowledge(self: *Stream) void {
        self.transmit(.state, self.next_seq, &.{});
    }

    fn acknowledgeSoon(self: *Stream) void {
        if (self.ack_delay == 0 or self.early.items.len > 0) return self.acknowledge();
        if (self.ack_waits) return;
        self.ack_waits = true;
        self.world().after(self.ack_delay, self, struct {
            fn late(s: *Stream) void {
                s.ack_waits = false;
                if (!s.isForgotten()) s.acknowledge();
            }
        }.late);
    }

    fn onTimer(self: *Stream) void {
        const w = self.world();
        self.timer_runs = false;
        if (self.isForgotten()) return;
        if (self.flight.items.len == 0) return;
        const deadline = self.waits_since + (@as(u64, first_timeout) << self.timeouts);
        self.timer_runs = true;
        if (w.now < deadline) return w.after(deadline - w.now, self, onTimer);
        self.timeouts += 1;
        if (self.timeouts > max_timeouts) {
            // libtorrent says nothing then, and the other end has to notice.
            if (w.rng().boolean()) self.transmit(.reset, self.next_seq, &.{});
            return self.ended();
        }
        self.waits_since = w.now;
        for (self.flight.items) |*p| p.sent_again = false;
        self.sendAgain(self.firstMissing());
        w.after(@as(u64, first_timeout) << self.timeouts, self, onTimer);
    }

    fn firstMissing(self: *Stream) ?*Packet {
        for (self.flight.items) |*p| if (!p.arrived) return p;
        return null;
    }

    fn sendAgain(self: *Stream, packet: ?*Packet) void {
        const p = packet orelse return;
        p.sent_again = true;
        self.transmit(p.kind, p.seq, p.data);
    }

    // ── Receiving ───────────────────────────────────────────

    fn receive(self: *Stream, kind: Kind, bytes: []const u8) void {
        const w = self.world();
        if (kind == .reset) return self.ended();
        const seq = std.mem.readInt(u16, bytes[16..18], .big);
        const ack = std.mem.readInt(u16, bytes[18..20], .big);
        self.last_time = std.mem.readInt(u32, bytes[4..8], .big);
        self.peer_window = std.mem.readInt(u32, bytes[12..16], .big);
        const opened = self.tcp.state == .connecting;
        if (opened) {
            // The answer to a SYN has the number of the first packet to come.
            if (kind != .state) return;
            self.got = seq -% 1;
            self.tcp.state = .open;
        }

        var rest = bytes[header_len..];
        var extension = bytes[1];
        var bits: []const u8 = &.{};
        while (extension != 0) {
            if (rest.len < 2 or rest.len < 2 + @as(usize, rest[1])) w.fail("bad-utp-packet", "{s} got {x}", .{ self.port.host.name, bytes[0..@min(bytes.len, 64)] });
            if (extension == 1) bits = rest[2..][0..rest[1]];
            extension = rest[0];
            rest = rest[2 + @as(usize, rest[1]) ..];
        }
        if (before(self.next_seq -% 1, ack)) w.fail("bad-utp-packet", "{s} got an ACK for packet {d}, but has sent only {d}", .{ self.port.host.name, ack, self.next_seq -% 1 });
        self.takeAck(ack, bits, kind == .state);
        if (self.isForgotten()) return;
        if (opened) {
            w.count(.utp_connections);
            self.tcp.handler.?.onOpen(self.tcp.handler.?.ctx, &self.tcp);
        }
        self.pump();

        if (kind != .data and kind != .fin) return;
        if (kind == .data and rest.len == 0) w.fail("bad-utp-packet", "{s} got a data packet without data", .{self.port.host.name});
        const known = for (self.early.items) |e| {
            if (e.seq == seq) break true;
        } else !before(self.got, seq);
        // It may keep nothing that is too far ahead.
        if (!known and seq -% self.got < 1000) self.early.append(gpa, .{ .seq = seq, .kind = kind, .data = gpa.dupe(u8, rest) catch @panic("OOM") }) catch @panic("OOM");
        while (self.takeNext()) |e| {
            defer gpa.free(e.data);
            self.got = e.seq;
            if (e.kind == .fin) {
                self.acknowledge();
                return self.ended();
            }
            if (!self.tcp.isOpen()) continue;
            self.tcp.rx.appendSlice(gpa, e.data) catch @panic("OOM");
            self.tcp.handler.?.onData(self.tcp.handler.?.ctx, &self.tcp);
            if (self.isForgotten()) return;
        }
        self.acknowledgeSoon();
    }

    fn takeNext(self: *Stream) ?Early {
        for (self.early.items, 0..) |e, i| if (e.seq == self.got +% 1) return self.early.swapRemove(i);
        return null;
    }

    fn takeAck(self: *Stream, ack: u16, bits: []const u8, bare: bool) void {
        const w = self.world();
        var news = false;
        while (self.flight.items.len > 0 and !before(ack, self.flight.items[0].seq)) {
            const p = self.flight.orderedRemove(0);
            gpa.free(p.data);
            news = true;
            if (p.kind == .fin) return self.forget();
        }
        for (self.flight.items) |*p| {
            const bit = p.seq -% ack -% 2;
            if (bit / 8 >= bits.len or bits[bit / 8] >> @intCast(bit % 8) & 1 == 0) continue;
            news = news or !p.arrived;
            p.arrived = true;
        }
        if (news) {
            self.waits_since = w.now;
            self.timeouts = 0;
            self.same_acks = 0;
        } else if (bare and self.flight.items.len > 0) self.same_acks += 1;
        // Lost, if three later ones have arrived.
        var later: usize = 0;
        var i = self.flight.items.len;
        while (i > 0) {
            i -= 1;
            const p = &self.flight.items[i];
            if (p.arrived) later += 1 else if (later >= 3 and !p.sent_again) self.sendAgain(p);
        }
        if (self.same_acks == 3) self.sendAgain(self.firstMissing());
    }

    // ── The end ─────────────────────────────────────────────

    fn ended(self: *Stream) void {
        const told = self.tcp.state == .closed;
        self.forget();
        if (!told) self.tcp.handler.?.onClose(self.tcp.handler.?.ctx, &self.tcp);
    }

    fn isForgotten(self: *const Stream) bool {
        return std.mem.findScalar(*Stream, self.port.streams.items, @constCast(self)) == null;
    }

    /// The memory stays until the run ends, because timers may refer to it.
    fn forget(self: *Stream) void {
        const i = std.mem.findScalar(*Stream, self.port.streams.items, self) orelse return;
        _ = self.port.streams.orderedRemove(i);
        self.tcp.state = .closed;
    }
};
