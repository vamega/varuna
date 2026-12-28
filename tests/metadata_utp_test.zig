//! The metadata of a magnet link from peers that have only uTP. The peers are event
//! loops too, and the packets between them are carried by hand.

const std = @import("std");
const printReport = @import("logging").report;
const varuna = @import("varuna");
const net = @import("net_compat");

const SimIO = varuna.io.sim_io.SimIO;
const EventLoop = varuna.io.event_loop.EventLoopOf(SimIO);
const Fetch = EventLoop.AsyncMetadataFetch;
const UtpManager = varuna.net.utp_manager.UtpManager;
const Header = varuna.net.utp.Header;
const Session = varuna.torrent.session.Session;
const BanList = varuna.net.ban_list.BanList;
const TransportDisposition = varuna.config.TransportDisposition;
const EncryptionMode = varuna.crypto.mse.EncryptionMode;
const testing = std.testing;
const a = testing.allocator;

/// It takes several requests, and each answer several packets.
const info = "d6:lengthi8000e4:name1:f12:piece lengthi4e6:pieces40000:" ++ @as([40000]u8, @splat('h')) ++ "e";

/// The same for a torrent with only a v2 hash: 600 files of one piece.
const info_v2 = "d9:file treed" ++ files: {
    const entry_len = "3:000d0:d6:lengthi5e11:pieces root32:".len + 32 + "ee".len;
    @setEvalBranchQuota(100_000);
    var buf: [600 * entry_len]u8 = undefined;
    for (100..700, 0..) |i, idx| {
        const entry = "3:" ++ [3]u8{ '0' + i / 100, '0' + i / 10 % 10, '0' + i % 10 } ++ "d0:d6:lengthi5e11:pieces root32:" ++ @as([32]u8, @splat('r')) ++ "ee";
        buf[idx * entry_len ..][0..entry_len].* = entry.*;
    }
    break :files buf;
} ++ "e12:meta versioni2e4:name1:f12:piece lengthi16384ee";

const home = net.Address.initIp4(.{ 10, 0, 0, 1 }, 1000);

fn seedAddress(i: usize) net.Address {
    return .initIp4(.{ 10, 0, 1, @intCast(i + 1) }, 2000);
}

const World = struct {
    /// Has the magnet link.
    el: EventLoop,
    seeds: std.ArrayList(*EventLoop) = .empty,
    /// The silent ones come last and have no entry in `seeds`.
    peers: []net.Address,
    session: Session,
    info: []const u8,
    hash: [20]u8 = undefined,
    hash_v2: ?[32]u8 = null,
    result: ?[]u8 = null,
    ended: u32 = 0,
    tcp_dials: u32 = 0,
    most_connections: u32 = 0,
    /// Whether a fetch had more than one connection in a full daemon.
    too_many: bool = false,

    const Options = struct {
        seeds: usize = 1,
        silent: usize = 0,
        transport: TransportDisposition = .tcp_and_utp,
        encryption: EncryptionMode = .disabled,
        seed_encryption: ?EncryptionMode = null,
        v2: bool = false,
    };

    fn init(self: *World, options: Options) !void {
        self.* = .{
            .el = try .initBareWithIO(a, try SimIO.init(a, .{ .seed = 1, .faults = .{ .connect_error_probability = 1 } }), 0),
            .peers = try a.alloc(net.Address, options.seeds + options.silent),
            .session = undefined,
            .info = if (options.v2) info_v2 else info,
        };
        const torrent = try std.fmt.allocPrint(a, "d8:announce8:http://t4:info{s}e", .{self.info});
        defer a.free(torrent);
        self.session = try .load(a, torrent, "unused");
        if (options.v2) {
            var hash: [32]u8 = undefined;
            std.crypto.hash.sha2.Sha256.hash(self.info, &hash, .{});
            self.hash_v2 = hash;
            self.hash = hash[0..20].*;
        } else self.hash = self.session.metainfo.info_hash;
        prepare(&self.el);
        self.el.transport_disposition = options.transport;
        self.el.encryption_mode = options.encryption;
        for (0..options.seeds) |_| {
            const seed = try a.create(EventLoop);
            seed.* = try .initBareWithIO(a, try SimIO.init(a, .{ .seed = 1 }), 0);
            try self.seeds.append(a, seed);
            prepare(seed);
            seed.encryption_mode = options.seed_encryption orelse options.encryption;
            _ = try seed.addTorrentContext(.{
                .session = &self.session,
                .shared_fds = &.{},
                .info_hash = self.hash,
                .peer_id = @splat('s'),
            });
        }
        for (self.peers, 0..) |*peer, i| peer.* = seedAddress(i);
    }

    fn prepare(el: *EventLoop) void {
        el.clock = .simAtSecs(1000);
        el.utp_manager = a.create(UtpManager) catch @panic("out of memory"); // owned by the event loop
        el.utp_manager.?.* = .init(a);
        el.udp_fd = 1;
        keepPackets(el);
    }

    /// All that it sends stays in the queue.
    fn keepPackets(el: *EventLoop) void {
        for (&el.utp_send_slots) |*slot| slot.active = true;
    }

    fn deinit(self: *World) void {
        end(&self.el);
        for (self.seeds.items) |seed| {
            end(seed);
            a.destroy(seed);
        }
        self.seeds.deinit(a);
        self.session.deinit(a);
        a.free(self.peers);
        if (self.result) |bytes| a.free(bytes);
    }

    fn end(el: *EventLoop) void {
        for (&el.utp_send_slots) |*slot| slot.active = false;
        if (el.udp_fd == 1) el.udp_fd = -1;
        el.deinit();
    }

    fn start(self: *World) !void {
        try self.el.startMetadataFetch(self.hash, self.hash_v2, @splat('m'), 1, false, self.peers, fetchEnded, self);
    }

    fn fetchEnded(f: *Fetch) void {
        const self: *World = @ptrCast(@alignCast(f.caller_ctx.?));
        self.ended += 1;
        if (f.result_bytes) |bytes| self.result = a.dupe(u8, bytes) catch @panic("out of memory");
        self.el.endMetadataFetch(f);
    }

    fn fetch(self: *World) *Fetch {
        return self.el.metadata_fetches.items[0];
    }

    /// Let 10 ms pass, and carry the packets.
    fn step(self: *World) !void {
        try advance(&self.el);
        self.look();
        for (self.seeds.items) |seed| try advance(seed);
        try self.carry();
    }

    fn advance(el: *EventLoop) !void {
        el.clock.advanceMs(10);
        try el.io.advance(10 * std.time.ns_per_ms);
        try el.tick();
    }

    fn look(self: *World) void {
        var connections: u32 = 0;
        for (self.el.metadata_fetches.items) |f| for (&f.slots) |*slot| {
            if (slot.state == .free) continue;
            connections += 1;
            if (slot.transport == .tcp) self.tcp_dials += 1;
        };
        self.most_connections = @max(self.most_connections, connections);
        if (connections > 1 and connections + self.el.peer_count > self.el.max_connections) self.too_many = true;
    }

    fn carry(self: *World) !void {
        while (self.el.utp_send_queue.len > 0) {
            const packet = self.el.utp_send_queue.popFront().?;
            for (self.seeds.items, 0..) |seed, i| {
                if (packet.remote.eql(seedAddress(i))) varuna.io.utp_handler.handleDatagram(seed, packet.data[0..packet.len], home);
            }
            self.look();
        }
        for (self.seeds.items, 0..) |seed, i| while (seed.utp_send_queue.len > 0) {
            const packet = seed.utp_send_queue.popFront().?;
            varuna.io.utp_handler.handleDatagram(&self.el, packet.data[0..packet.len], seedAddress(i));
            self.look();
        };
    }

    fn finish(self: *World, max_seconds: u32) !void {
        for (0..max_seconds * 100) |_| {
            if (self.ended > 0) return;
            try self.step();
        }
        return error.StillFetching;
    }

    fn expectMetadata(self: *World, max_seconds: u32) !void {
        try self.finish(max_seconds);
        try testing.expectEqualStrings(self.info, self.result orelse return error.NoMetadata);
        try testing.expectEqual(1, self.ended);
        try testing.expectEqual(self.el.peer_count, self.el.utp_manager.?.connectionCount());
    }

    /// The other side heard of the end.
    fn expectNoPeers(self: *World) !void {
        try self.carry();
        for (self.seeds.items) |seed| try testing.expectEqual(0, seed.peer_count);
    }

    fn removeUdp(self: *World) void {
        self.el.utp_manager.?.deinit();
        a.destroy(self.el.utp_manager.?);
        self.el.utp_manager = null;
        self.el.udp_fd = -1;
        for (&self.el.utp_send_slots) |*slot| slot.active = false;
    }

    /// The event loop makes its UDP socket. What it sends at once is lost.
    fn startUdp(self: *World) !void {
        try self.el.tick();
        try testing.expect(self.el.udp_fd >= 0);
        for (0..20) |_| try self.el.io.advance(std.time.ns_per_ms);
        keepPackets(&self.el);
    }

    /// The daemon connects to this many peers.
    fn addPeers(self: *World, count: usize) !void {
        const id = try self.el.addTorrentContext(.{ .shared_fds = &.{}, .info_hash = @splat(1), .peer_id = @splat(2) });
        for (0..count) |i| {
            const slot = try self.el.addUtpPeer(.initIp4(.{ 10, 0, 2, @intCast(i + 1) }, 3000), id);
            // They answer, and are silent for less than their time limit.
            const syn = self.el.utp_send_queue.popBack().?;
            const header = Header.decode(syn.data[0..syn.len]).?;
            varuna.io.utp_handler.handleDatagram(&self.el, &(Header{
                .packet_type = .st_state,
                .extension = .none,
                .connection_id = header.connection_id,
                .timestamp_us = 0,
                .timestamp_diff_us = 0,
                .wnd_size = 1 << 20,
                .seq_nr = 1,
                .ack_nr = header.seq_nr,
            }).encode(), self.el.peers[slot].address);
            self.el.utp_send_queue.len = 0;
        }
        try testing.expectEqual(count, self.el.peer_count);
    }
};

test "a magnet link gets its metadata over uTP when TCP fails" {
    for ([_]World.Options{
        .{},
        .{ .encryption = .preferred },
        .{ .encryption = .forced },
        // This one hangs up when it sees MSE.
        .{ .encryption = .preferred, .seed_encryption = .disabled },
        .{ .transport = .utp_only },
        .{ .v2 = true, .encryption = .preferred },
        .{ .transport = .utp_only, .encryption = .preferred, .seed_encryption = .disabled },
    }) |options| {
        errdefer printReport("with {any}\n", .{options});
        var w: World = undefined;
        try w.init(options);
        defer w.deinit();
        try w.start();
        w.look();
        try w.expectMetadata(20);
        try w.expectNoPeers();
        try testing.expectEqual(options.transport.outgoing_tcp, w.tcp_dials > 0);
    }
}

test "a magnet link uses no uTP when the user forbids it" {
    var w: World = undefined;
    try w.init(.{ .transport = .tcp_only });
    defer w.deinit();
    try w.start();
    try w.finish(20);
    try testing.expectEqual(null, w.result);
    try testing.expectEqual(0, w.seeds.items[0].peer_count);
}

test "a magnet link gives up when nobody answers over TCP or uTP" {
    var w: World = undefined;
    try w.init(.{ .seeds = 0, .silent = 5 });
    defer w.deinit();
    try w.start();
    // Two rounds of three connections. The patience of the fetch would take longer.
    try w.finish(15);
    try testing.expectEqual(null, w.result);
    try testing.expectEqual(0, w.el.utp_manager.?.connectionCount());
}

test "in a full daemon a magnet link has one connection, and gets its metadata" {
    const Case = struct { connections: u32 = 500, half_open: u32 = 50, peers: usize, expected: u32 };
    for ([_]Case{
        .{ .connections = 2, .peers = 2, .expected = 1 },
        // The user lowered the limit.
        .{ .connections = 1, .peers = 2, .expected = 1 },
        .{ .connections = 4, .peers = 2, .expected = 2 },
        .{ .connections = 9, .peers = 2, .expected = 3 },
        .{ .half_open = 0, .peers = 0, .expected = 1 },
        .{ .half_open = 2, .peers = 0, .expected = 2 },
    }) |case| {
        errdefer printReport("with {any}\n", .{case});
        var w: World = undefined;
        // The seed comes last, after peers that take their time.
        try w.init(.{ .seeds = 1, .silent = 3, .transport = .utp_only });
        defer w.deinit();
        std.mem.reverse(net.Address, w.peers);
        try w.addPeers(case.peers);
        w.el.max_connections = case.connections;
        w.el.max_half_open = case.half_open;
        try w.start();
        w.look();
        try testing.expectEqual(case.expected, w.fetch().active_slots);
        try w.expectMetadata(60);
        try testing.expect(!w.too_many);
    }
}

test "the connections of magnet links leave less room for peers" {
    var w: World = undefined;
    try w.init(.{ .seeds = 0, .silent = 2, .transport = .utp_only });
    defer w.deinit();
    const id = try w.el.addTorrentContext(.{ .shared_fds = &.{}, .info_hash = @splat(1), .peer_id = @splat(2) });
    try w.start();
    const peer = net.Address.initIp4(.{ 10, 0, 2, 1 }, 3000);
    w.el.max_connections = 2;
    try testing.expectError(error.ConnectionLimitReached, w.el.addUtpPeer(peer, id));
    try testing.expectError(error.ConnectionLimitReached, w.el.addPeerForTorrent(peer, id));
    w.el.max_connections = 3;
    w.el.max_half_open = 2;
    try testing.expectError(error.HalfOpenLimitReached, w.el.addUtpPeer(peer, id));
    w.el.max_half_open = 3;
    _ = try w.el.addUtpPeer(peer, id);
}

test "a banned peer is not asked for metadata" {
    var bans: BanList = .init(a);
    defer bans.deinit();
    var w: World = undefined;
    try w.init(.{ .seeds = 2 });
    defer w.deinit();
    w.el.ban_list = &bans;
    _ = try bans.banIp(seedAddress(0), null, .manual);
    try w.start();
    for (0..100) |_| {
        try w.step();
        try testing.expectEqual(0, w.seeds.items[0].peer_count);
        if (w.seeds.items[1].peer_count > 0) break;
    } else return error.NotAsked;

    // The other one is banned while it answers.
    _ = try bans.banIp(seedAddress(1), null, .manual);
    w.el.enforceBans();
    try testing.expectEqual(0, w.el.utp_manager.?.connectionCount());
    try w.finish(5);
    try testing.expectEqual(null, w.result);
}

test "a magnet link waits while the VPN is down, and then asks the same peers" {
    for ([_]TransportDisposition{ .tcp_and_utp, .utp_only }) |transport| {
        var w: World = undefined;
        try w.init(.{ .transport = transport });
        defer w.deinit();
        w.el.source.trouble = error.BindDeviceUnavailable;
        try w.start();
        for (0..3000) |_| try w.step();
        try testing.expectEqual(0, w.ended);
        try testing.expectEqual(0, w.most_connections);
        w.el.source.trouble = null;
        // It goes down again before the peer has answered.
        try w.el.tick();
        try testing.expectEqual(1, w.fetch().active_slots);
        w.el.source.trouble = error.BindDeviceUnavailable;
        for (0..3000) |_| try w.step();
        try testing.expectEqual(0, w.ended);
        w.el.source.trouble = null;
        try w.expectMetadata(20);
    }
}

test "a magnet link starts the UDP socket that it needs, and survives its end" {
    var w: World = undefined;
    try w.init(.{ .transport = .{ .incoming_tcp = false, .incoming_utp = false, .outgoing_tcp = false, .outgoing_utp = true } });
    defer w.deinit();
    w.removeUdp();
    try w.start();
    try testing.expectEqual(0, w.fetch().active_slots);
    try w.startUdp();
    for (0..500) |_| {
        if (w.seeds.items[0].peer_count > 0) break;
        try w.step();
    } else return error.NotAsked;

    w.el.stopUtpListener();
    try testing.expectEqual(0, w.fetch().active_slots);
    try testing.expectEqual(0, w.ended);
    try w.startUdp();
    try w.expectMetadata(20);
}

test "a magnet link gives up when there can be no UDP socket" {
    var w: World = undefined;
    try w.init(.{});
    defer w.deinit();
    w.removeUdp();
    // Another program has the port.
    w.el.port = 6000;
    const other = try varuna.io.bound_socket.openAndWait(&w.el.io, &w.el.source, .{ .listen_udp = 6000 });
    defer w.el.io.closeSocket(other);
    try w.start();
    try w.finish(20);
    try testing.expectEqual(null, w.result);
    try testing.expect(w.el.udp_fd < 0);
}

/// Two magnet links wait for peers that do not answer. The end of the first removes
/// the second, and starts a third.
const Chain = struct {
    w: *World,
    third_ended: bool = false,

    fn firstEnded(f: *Fetch) void {
        const self: *Chain = @ptrCast(@alignCast(f.caller_ctx.?));
        const el = &self.w.el;
        el.endMetadataFetch(f);
        el.endMetadataFetch(self.w.fetch());
        el.startMetadataFetch(@splat(3), null, @splat('m'), 1, false, &.{ seedAddress(3), seedAddress(4) }, thirdEnded, self) catch @panic("no fetch");
    }

    fn thirdEnded(f: *Fetch) void {
        const self: *Chain = @ptrCast(@alignCast(f.caller_ctx.?));
        self.third_ended = true;
        self.w.el.endMetadataFetch(f);
    }
};

test "a uTP connection that takes the slot of one that timed out keeps its own time" {
    var w: World = undefined;
    try w.init(.{ .seeds = 0, .transport = .utp_only });
    defer w.deinit();
    var chain: Chain = .{ .w = &w };
    try w.el.startMetadataFetch(@splat(1), null, @splat('m'), 1, false, &.{seedAddress(1)}, Chain.firstEnded, &chain);
    try w.el.startMetadataFetch(@splat(2), null, @splat('m'), 1, false, &.{seedAddress(2)}, null, null);
    for (0..1000) |_| {
        try World.advance(&w.el);
        if (w.el.metadata_fetches.items.len == 1) break;
    } else return error.NoTimeout;
    try testing.expectEqual(2, w.fetch().active_slots);
    try testing.expect(!chain.third_ended);
}

/// How the connections of a magnet link can end.
const End = enum { success, refused, reset, timeout, banned, no_udp, removed, shutdown };

test "each connection of a magnet link counts as half open until it exists or ends" {
    for (std.enums.values(End)) |how| for ([_]bool{ false, true }) |over_tcp| {
        // Only TCP can be refused by the socket, and only uTP needs UDP.
        if (over_tcp and (how == .reset or how == .no_udp or how == .success)) continue;
        if (!over_tcp and how == .refused) continue;
        errdefer printReport("{t}, over TCP: {}\n", .{ how, over_tcp });
        var bans: BanList = .init(a);
        defer bans.deinit();
        var w: World = undefined;
        const answers = how == .success;
        try w.init(.{ .seeds = @intFromBool(answers), .silent = if (answers) 2 else 3, .transport = if (over_tcp) .tcp_only else .utp_only });
        defer w.deinit();
        w.el.ban_list = &bans;
        if (how != .refused) w.el.io.config.faults = .{ .connect_latency_ns = 60 * std.time.ns_per_s };
        // The peers of torrents count too.
        const id = try w.el.addTorrentContext(.{ .shared_fds = &.{}, .info_hash = @splat(1), .peer_id = @splat(2) });
        const peer = try w.el.addUtpPeer(.initIp4(.{ 10, 0, 2, 1 }, 3000), id);
        try testing.expectEqual(1, w.el.halfOpenCount());
        try w.start();
        try testing.expectEqual(4, w.el.halfOpenCount());
        w.el.removePeer(peer);
        try testing.expectEqual(3, w.el.halfOpenCount());

        switch (how) {
            .success => {
                for (0..100) |_| {
                    if (w.el.halfOpenCount() < 3) break;
                    try w.step();
                } else return error.NotConnected;
                // This one has a connection, and the others wait.
                try testing.expectEqual(2, w.el.halfOpenCount());
                try testing.expectEqual(3, w.fetch().active_slots);
                try w.expectMetadata(20);
            },
            .refused => try w.finish(5),
            .timeout => try w.finish(60),
            .reset => {
                const queue = &w.el.utp_send_queue;
                var syns: [3]@TypeOf(queue.front().?) = undefined;
                var n: usize = 0;
                var packet_iter = queue.iterator();
                while (packet_iter.next()) |packet| {
                    if (packet.remote.eql(.initIp4(.{ 10, 0, 2, 1 }, 3000))) continue;
                    syns[n] = packet;
                    n += 1;
                }
                try testing.expectEqual(3, n);
                for (&syns, 0..) |*syn, i| {
                    const header = Header.decode(syn.data[0..syn.len]).?;
                    varuna.io.utp_handler.handleDatagram(&w.el, &(Header{
                        .packet_type = .st_reset,
                        .extension = .none,
                        .connection_id = header.connection_id,
                        .timestamp_us = 0,
                        .timestamp_diff_us = 0,
                        .wnd_size = 0,
                        .seq_nr = 1,
                        .ack_nr = header.seq_nr,
                    }).encode(), syn.remote);
                    try testing.expectEqual(2 - i, w.el.halfOpenCount());
                }
            },
            .banned => {
                for (w.peers) |address| _ = try bans.banIp(address, null, .manual);
                w.el.enforceBans();
                // A connect ends when the kernel says so.
                for (0..100) |_| try w.step();
            },
            .no_udp => w.el.stopUtpListener(),
            .removed => w.el.endMetadataFetch(w.fetch()),
            .shutdown => w.el.cancelAllMetadataFetches(),
        }
        try testing.expectEqual(0, w.el.halfOpenCount());
        // All room is there again.
        w.el.max_half_open = 1;
        try testing.expect(w.el.hasRoomForHalfOpen());
    };
}
