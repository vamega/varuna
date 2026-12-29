//! Two event loops talk uTP over a simulated link that loses, repeats, delays and
//! reorders packets, on a simulated clock. A seed gives the link, the readers and
//! what is sent when. Whatever the seed, every byte arrives, and it never takes
//! longer than `max_silence` until the next one does.

const std = @import("std");
const printReport = @import("logging").report;
const varuna = @import("varuna");
const net = @import("net_compat");
const utp = varuna.net.utp;
const utp_handler = varuna.io.utp_handler;
const UtpManager = varuna.net.utp_manager.UtpManager;
const SimIO = varuna.io.sim_io.SimIO;
const event_loop = varuna.io.event_loop;
const EventLoop = event_loop.EventLoopOf(SimIO);
const Rc4 = varuna.crypto.rc4.Rc4;
const Header = utp.Header;

const ms = std.time.ns_per_ms;
const s = std.time.ns_per_s;

/// Six timeouts in a row without backoff to a longer one: 0.5 + 1 + 2 + 4 + 8 s.
const max_silence = 20 * s;
/// The daemon wakes up at least this often.
const tick_interval = 100 * ms;

const Link = struct {
    latency: u64 = 10 * ms,
    loss: f32 = 0,
    repeat: f32 = 0,
    /// How many packets get up to four times the latency.
    late: f32 = 0,
    /// Everything is lost from here on, for some seconds.
    outage: [2]u64 = .{ 0, 0 },
    /// Bytes for each second. The queue in front holds 128 KiB, like the default
    /// receive buffer of a Linux socket.
    bandwidth: ?u64 = null,

    const queue_bytes = 128 * 1024;
};

/// How an end takes the bytes that arrived. One that is slow behaves like
/// libtorrent: it drops what exceeds its window, answers with an ACK, and does
/// not tell when it has space again.
const Reader = struct {
    window: u32 = utp.default_recv_window,
    /// It takes all that it has this often.
    pause: u64 = 0,
};

const Send = struct { at: u64, from: u1, len: u32 };

const Scenario = struct {
    link: Link = .{},
    readers: [2]Reader = .{ .{}, .{} },
    encrypted: bool = false,
    /// How often in a row a packet may be lost before the connection ends.
    data_resends: u8 = (utp.UtpSettings{}).data_resends,
    start: u64 = 1000 * s,
    first_seq_nr: u16 = 1,
    sends: []const Send,
    seed: u64 = 1,
};

const End = struct {
    el: EventLoop,
    slot: u16 = undefined,
    /// Where the event loop puts the stream that arrives.
    inbox: []u8,
    sent: std.ArrayList(u8) = .empty,
    reader: Reader,
    unread: u32 = 0,
    next_read: u64 = 0,
    /// When the last byte arrived or, if none was missing, was sent.
    last_progress: u64 = 0,

    fn socket(self: *End) !*utp.UtpSocket {
        return self.el.utp_manager.?.getSocket(self.slot) orelse error.ConnectionLost;
    }

    fn arrived(self: *End) usize {
        return self.el.peers[0].body_offset;
    }

    fn setUnread(self: *End, unread: u32) !void {
        self.unread = unread;
        (try self.socket()).recv_buf_bytes = unread;
    }
};

const Packet = struct { at: u64, to: u1, len: u16, bytes: [1500]u8 };

const World = struct {
    scenario: Scenario,
    ends: [2]*End,
    in_transit: std.ArrayList(Packet) = .empty,
    busy_until: [2]u64 = .{ 0, 0 },
    now: u64,
    prng: std.Random.DefaultPrng,
    packets_sent: usize = 0,

    /// The testing allocator would record a stack trace for each packet.
    const gpa = std.heap.smp_allocator;
    const addresses = [2]net.Address{ .initIp4(.{ 10, 0, 0, 1 }, 1000), .initIp4(.{ 10, 0, 0, 2 }, 2000) };

    fn create(scenario: Scenario) !World {
        var total: usize = 1;
        for (scenario.sends) |send| total += send.len;
        var world: World = .{ .scenario = scenario, .ends = undefined, .now = scenario.start, .prng = .init(scenario.seed) };
        for (&world.ends, scenario.readers) |*end, reader| {
            end.* = try gpa.create(End);
            end.*.* = .{
                .el = try .initBareWithIO(gpa, try SimIO.init(gpa, .{ .seed = 1 }), 0),
                .inbox = try gpa.alloc(u8, total),
                .reader = reader,
            };
            const el = &end.*.el;
            el.clock = .{ .sim = world.now };
            const manager = try gpa.create(UtpManager); // owned by the event loop
            manager.* = .initWithSettingsNoPrealloc(gpa, .{ .data_resends = scenario.data_resends });
            el.utp_manager = manager;
            // All that it sends stays in the queue, from where the link takes it.
            el.udp_fd = 1;
            for (&el.utp_send_slots) |*slot| slot.active = true;
        }
        return world;
    }

    fn destroy(self: *World) void {
        for (self.ends) |end| {
            end.el.udp_fd = -1;
            for (&end.el.utp_send_slots) |*slot| slot.active = false;
            end.el.deinit();
            end.sent.deinit(gpa);
            gpa.free(end.inbox);
            gpa.destroy(end);
        }
        self.in_transit.deinit(gpa);
    }

    /// The first end connects to the second. Nothing is lost yet.
    fn connect(self: *World) !void {
        const a, const b = self.ends;
        var random = event_loop.Random.simRandom(self.scenario.seed);
        const now_us = a.el.clock.nowUs32();
        const manager = a.el.utp_manager.?;
        const connection = try manager.connect(&random, addresses[1], now_us);
        utp_handler.handleDatagram(&b.el, &connection.syn_packet, addresses[0]);
        const answer = b.el.utp_send_queue.popBack().?;
        _ = manager.processPacket(answer.data[0..answer.len], addresses[1], now_us);
        a.slot = connection.slot;
        b.slot = b.el.peers[0].utp_slot.?;

        // Sequence numbers wrap around at 65536.
        const first = self.scenario.first_seq_nr;
        for ([_]*End{ a, b }, 0..) |end, i| {
            const sock = try end.socket();
            sock.seq_nr = first;
            sock.out_seq_start = first;
            sock.ack_nr = first -% 1;
            sock.recv_wnd_size = end.reader.window;
            const peer = &end.el.peers[0];
            peer.* = .{
                .fd = -1,
                // It takes any bytes until the body is complete, which never happens.
                .state = .active_recv_body,
                .mode = if (i == 0) .outbound else .inbound,
                .transport = .utp,
                .utp_slot = end.slot,
                .address = addresses[i ^ 1],
                .body_buf = end.inbox,
                .body_expected = end.inbox.len,
            };
            end.el.attachUtpPeerOwner(end.slot, 0);
            if (self.scenario.encrypted) try peer.installCrypto(end.el.allocator, .{
                .encrypt = .init(if (i == 0) "from a to b" else "from b to a"),
                .decrypt = .init(if (i == 0) "from b to a" else "from a to b"),
                .crypto_method = varuna.crypto.mse.crypto_rc4,
            });
            end.last_progress = self.now;
            end.next_read = self.now;
        }
        for ([_]*End{ a, b }) |end| (try end.socket()).peer_wnd_size = self.ends[if (end == a) 1 else 0].reader.window;
        a.el.peer_count = 1;
        a.el.markActivePeer(0);
    }

    fn chance(self: *World, probability: f32) bool {
        return self.prng.random().float(f32) < probability;
    }

    fn post(self: *World, to: u1, bytes: []const u8) !void {
        self.packets_sent += 1;
        const link = self.scenario.link;
        if (self.now >= link.outage[0] and self.now < link.outage[1]) return;
        var starts = self.now;
        if (link.bandwidth) |bandwidth| {
            starts = @max(self.now, self.busy_until[to]);
            if ((starts - self.now) * bandwidth / s > Link.queue_bytes) return;
            self.busy_until[to] = starts + bytes.len * s / bandwidth;
        }
        if (self.chance(link.loss)) return;
        for (0..if (self.chance(link.repeat)) 2 else 1) |_| {
            const extra = if (self.chance(link.late)) self.prng.random().uintAtMost(u64, 3 * link.latency) else 0;
            var packet: Packet = .{ .at = starts + link.latency + extra, .to = to, .len = @intCast(bytes.len), .bytes = undefined };
            @memcpy(packet.bytes[0..bytes.len], bytes);
            // In the order of arrival, and of sending for the same time.
            var i = self.in_transit.items.len;
            while (i > 0 and self.in_transit.items[i - 1].at > packet.at) i -= 1;
            try self.in_transit.insert(gpa, i, packet);
        }
    }

    fn deliver(self: *World, packet: *const Packet) !void {
        const end = self.ends[packet.to];
        const sock = try end.socket();
        const bytes = packet.bytes[0..packet.len];
        const from = addresses[packet.to ^ 1];
        const is_data = Header.decode(bytes).?.packet_type == .st_data;
        const payload_len: u32 = if (is_data) @intCast(bytes.len - Header.size) else 0;
        if (is_data and end.unread + payload_len > end.reader.window) {
            const ack = sock.makeAckPacket(end.el.clock.nowUs32());
            return self.post(packet.to ^ 1, ack.bytes[0..ack.len]);
        }
        const before = end.arrived();
        sock.recv_buf_bytes = end.unread + payload_len; // for the ACK
        utp_handler.handleDatagram(&end.el, bytes, from);
        _ = try end.socket();
        const new: u32 = @intCast(end.arrived() - before);
        try end.setUnread(end.unread + if (end.reader.pause > 0) new else 0);
        if (new > 0) end.last_progress = self.now;
        const expected = self.ends[packet.to ^ 1].sent.items;
        if (end.arrived() > expected.len) return error.TooManyBytes;
        if (!std.mem.eql(u8, expected[before..][0..new], end.inbox[before..][0..new])) return error.StreamCorrupted;
    }

    fn write(self: *World, from: u1, len: u32) !void {
        const end = self.ends[from];
        const receiver = self.ends[from ^ 1];
        if (receiver.arrived() == end.sent.items.len) receiver.last_progress = self.now;
        const start = end.sent.items.len;
        self.prng.random().bytes(try end.sent.addManyAsSlice(gpa, len));
        try utp_handler.utpSendData(&end.el, 0, end.sent.items[start..]);
    }

    fn takeQueues(self: *World) !void {
        for (self.ends, 0..) |end, i| {
            var packet_iter = end.el.utp_send_queue.iterator();
            while (packet_iter.nextPtr()) |packet| try self.post(@intCast(i ^ 1), packet.data[0..packet.len]);
            end.el.utp_send_queue.len = 0;
        }
    }

    fn isDone(self: *World) bool {
        for (self.ends, 0..) |end, i| {
            if (end.arrived() != self.ends[i ^ 1].sent.items.len) return false;
        }
        return true;
    }

    fn run(self: *World) !void {
        try self.connect();
        var sends = self.scenario.sends;
        while (sends.len > 0 or !self.isDone()) {
            var next = self.now + tick_interval;
            if (sends.len > 0) next = @min(next, self.scenario.start + sends[0].at);
            if (self.in_transit.items.len > 0) next = @min(next, self.in_transit.items[0].at);
            self.now = @max(self.now, next);
            for (self.ends) |end| end.el.clock = .{ .sim = self.now };

            for (self.ends) |end| if (self.now >= end.next_read) {
                try end.setUnread(0);
                end.next_read = self.now + end.reader.pause;
            };
            while (sends.len > 0 and self.scenario.start + sends[0].at <= self.now) : (sends = sends[1..]) {
                try self.write(sends[0].from, sends[0].len);
            }
            while (self.in_transit.items.len > 0 and self.in_transit.items[0].at <= self.now) {
                const packet = self.in_transit.orderedRemove(0);
                try self.deliver(&packet);
            }
            for (self.ends) |end| {
                utp_handler.utpTick(&end.el);
                _ = try end.socket();
            }
            try self.takeQueues();

            for (self.ends, 0..) |end, i| {
                const missing = self.ends[i ^ 1].sent.items.len - end.arrived();
                const since = @max(end.last_progress, self.scenario.link.outage[1]);
                if (missing > 0 and self.now > since + max_silence) return error.Stalled;
            }
        }
    }
};

/// How long the last byte took, and what it cost.
fn transfer(scenario: Scenario) !struct { time: u64, packets: usize } {
    var world = try World.create(scenario);
    defer world.destroy();
    world.run() catch |err| {
        printReport("{t} after {d} ms: {any}\n", .{ err, (world.now - scenario.start) / ms, scenario });
        return err;
    };
    return .{ .time = world.now - scenario.start, .packets = world.packets_sent };
}

fn randomScenario(seed: u64, sends: *[8]Send) Scenario {
    var prng = std.Random.DefaultPrng.init(seed);
    const random = prng.random();
    const start: u64 = if (random.boolean()) 1000 * s else @as(u64, std.math.maxInt(u32)) * 1000 - 1 * s;
    var scenario: Scenario = .{
        .link = .{
            .latency = ([_]u64{ 1, 20, 150 })[random.uintLessThan(usize, 3)] * ms,
            .loss = ([_]f32{ 0, 0.01, 0.05 })[random.uintLessThan(usize, 3)],
            .repeat = if (random.boolean()) 0.05 else 0,
            .late = if (random.boolean()) 0.1 else 0,
            .bandwidth = if (random.uintLessThan(u8, 3) == 0) 1024 * 1024 else null,
        },
        .encrypted = random.boolean(),
        // The clock and the sequence numbers wrap around.
        .start = start,
        .first_seq_nr = if (random.boolean()) 1 else 65500,
        .sends = &.{},
        .seed = seed,
    };
    for (&scenario.readers) |*reader| if (random.uintLessThan(u8, 3) == 0) {
        reader.* = .{ .window = random.intRangeAtMost(u32, 4, 64) * 1024, .pause = random.intRangeAtMost(u64, 10, 1500) * ms };
    };
    var at: u64 = 0;
    const count = random.intRangeAtMost(usize, 1, sends.len);
    for (sends[0..count]) |*send| {
        at += switch (random.uintLessThan(u8, 4)) {
            0 => 0,
            1 => random.uintLessThan(u64, 50) * ms,
            2 => random.uintLessThan(u64, 5000) * ms,
            else => random.intRangeAtMost(u64, 10, 100) * s,
        };
        send.* = .{ .at = at, .from = random.int(u1), .len = if (random.boolean()) random.intRangeAtMost(u32, 1, 3000) else random.intRangeAtMost(u32, 1, 200_000) };
    }
    if (random.uintLessThan(u8, 4) == 0) {
        const begin = start + sends[random.uintLessThan(usize, count)].at + random.uintLessThan(u64, 200) * ms;
        scenario.link.outage = .{ begin, begin + random.intRangeAtMost(u64, 500, 4000) * ms };
    }
    // By chance, or in a long outage, a packet is lost more often than the default
    // allows. That covers 0.5 + 1 + 2 s.
    if (scenario.link.loss > 0 or scenario.link.outage[1] - scenario.link.outage[0] > 3 * s) scenario.data_resends = 255;
    scenario.sends = sends[0..count];
    return scenario;
}

test "every byte arrives over a bad link, and never late" {
    const seeds = 100;
    var failed: usize = 0;
    for (0..seeds) |seed| {
        var sends: [8]Send = undefined;
        _ = transfer(randomScenario(seed, &sends)) catch {
            failed += 1;
        };
    }
    if (failed > 0) {
        printReport("{d} of {d} seeds failed\n", .{ failed, seeds });
        return error.SeedsFailed;
    }
}

test "a loss costs a round trip, not a timeout" {
    // At one in a hundred, there are 38 losses. A timeout takes 25 round trips.
    const len = 5 * 1024 * 1024;
    const sends = [_]Send{.{ .at = 0, .from = 0, .len = len }};
    const clean = try transfer(.{ .sends = &sends });
    const lossy = try transfer(.{ .sends = &sends, .link = .{ .loss = 0.01 }, .data_resends = 255 });
    errdefer printReport("{d} ms and {d} packets, with losses {d} ms and {d}\n", .{ clean.time / ms, clean.packets, lossy.time / ms, lossy.packets });
    try std.testing.expect(clean.time < 1 * s);
    try std.testing.expect(lossy.time < 8 * s);
    try std.testing.expect(lossy.packets < clean.packets * 5 / 4);
}

test "each of many silent peers loses its connection" {
    const gpa = std.testing.allocator;
    var el: EventLoop = try .initBareWithIO(gpa, try SimIO.init(gpa, .{ .seed = 1 }), 0);
    defer el.deinit();
    const manager = try gpa.create(UtpManager); // owned by the event loop
    manager.* = .init(gpa);
    el.utp_manager = manager;
    el.udp_fd = 1;
    for (&el.utp_send_slots) |*slot| slot.active = true;
    defer {
        el.udp_fd = -1;
        for (&el.utp_send_slots) |*slot| slot.active = false;
    }
    el.clock = .{ .sim = 1000 * s };
    var random = event_loop.Random.simRandom(1);
    for (0..200) |i| {
        const slot = (try manager.connect(&random, .initIp4(.{ 10, 0, 0, 1 }, @intCast(1000 + i)), el.clock.nowUs32())).slot;
        manager.getSocket(slot).?.state = .connected;
    }
    for (0..100) |_| {
        el.clock.sim += s;
        utp_handler.utpTick(&el);
    }
    try std.testing.expectEqual(0, manager.connectionCount());
}
