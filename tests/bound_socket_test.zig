//! `network.bind_address` and `network.bind_device` hold for every socket of
//! the daemon except those of the WebAPI, which has its own settings. The kernel is `SimIO`;
//! `zig build test-scenarios -- bind-settings` does the same with a real one.

const std = @import("std");
const printReport = @import("logging").report;
const fs = @import("fs_compat");
const net = @import("net_compat");
const posix = @import("posix_compat");
const varuna = @import("varuna");

const bound_socket = varuna.io.bound_socket;
const ifc = varuna.io.io_interface;
const Clock = varuna.runtime.Clock;
const SimIO = varuna.io.sim_io.SimIO;
const Source = bound_socket.Source;
const EventLoop = varuna.io.event_loop.EventLoopOf(SimIO);
const HttpExecutor = EventLoop.HttpExecutor;
const UdpExecutor = EventLoop.UdpTrackerExecutor;
const dns = varuna.io.dns;
const Resolver = if (dns.uses_cares) dns.cares_async.ResolverOf(SimIO) else void;
const peer_handler = varuna.io.peer_handler;
const testing = std.testing;
const a = testing.allocator;

const vpn = "10.8.0.2";
/// Where all servers and peers are.
const far = net.Address.initIp4(.{ 127, 0, 0, 5 }, 7000);
const far6 = net.Address.initIp6(.{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1 }, 7000, 0, 0);
/// `far` as an IPv6 socket would write it.
const mapped = net.Address.initIp6(.{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xff, 0xff, 127, 0, 0, 5 }, 7000, 0, 0);

const World = struct {
    el: EventLoop,
    torrent: varuna.io.event_loop.TorrentId,
    http: *HttpExecutor,
    udp: *UdpExecutor,
    resolver: ?Resolver = null,
    now: i64 = 1_000_000,
    results: std.ArrayList(anyerror) = .empty,
    listening: ifc.Completion = .{},

    fn init(self: *World, source: Source) !void {
        self.* = .{
            .el = try .initBareWithIO(a, try SimIO.init(a, .{ .seed = 1 }), 0),
            .torrent = undefined,
            .http = undefined,
            .udp = undefined,
        };
        self.el.source = source;
        self.el.encryption_mode = .disabled;
        self.el.transport_disposition = .tcp_only;
        self.torrent = try self.el.addTorrentContext(.{ .shared_fds = &.{}, .info_hash = @splat('h'), .peer_id = @splat('p') });
        self.http = try .create(a, &self.el.io, .{ .source = &self.el.source });
        self.el.http_executor = self.http;
        self.udp = try .create(a, &self.el.io, &self.el.random, .{ .source = &self.el.source });
        self.el.udp_tracker_executor = self.udp;
        self.setClock();
        // Something listens, so that connections have two ends.
        _ = try bound_socket.openAndWait(&self.el.io, null, .{ .listen_udp = far.getPort() });
        const listener = try bound_socket.openAndWait(&self.el.io, null, .{ .listen_tcp = far.getPort() });
        try self.el.io.listen(.{ .fd = listener, .backlog = 9 }, &self.listening, null, struct {
            fn cb(_: ?*anyopaque, _: *ifc.Completion, _: ifc.Result) ifc.CallbackAction {
                return .disarm;
            }
        }.cb);
        try self.el.io.advance(1);
    }

    fn deinit(self: *World) void {
        if (dns.uses_cares) if (self.resolver) |*resolver| {
            const drain = resolver.holdForDrain();
            resolver.deinit(a);
            drain.wait();
        };
        self.el.stopTcpListener();
        self.el.stopUtpListener();
        self.el.http_executor = null;
        self.el.udp_tracker_executor = null;
        self.http.destroy();
        self.udp.destroy();
        self.el.deinit();
        self.results.deinit(a);
    }

    fn setClock(self: *World) void {
        self.el.clock = .simAtSecs(self.now);
        self.http.clock = self.el.clock;
        self.udp.clock = self.el.clock;
    }

    fn run(self: *World, seconds: i64) !void {
        for (0..@intCast(seconds)) |_| {
            self.now += 1;
            self.setClock();
            for (0..20) |_| {
                try self.el.io.advance(std.time.ns_per_ms);
                try self.el.tick();
                if (dns.uses_cares) if (self.resolver) |*resolver| resolver.tick();
            }
        }
    }

    const Kind = enum { peer, redialed_peer, metadata, http, udp_tracker, dns };

    fn use(self: *World, kind: Kind, remote: net.Address) !void {
        switch (kind) {
            .peer => _ = try self.el.addPeerForTorrent(remote, self.torrent),
            .redialed_peer => {
                const slot = try self.el.addPeerForTorrent(far, self.torrent);
                for (0..20) |_| try self.el.io.advance(std.time.ns_per_ms);
                self.el.peers[slot].address = remote;
                peer_handler.redial(&self.el, slot);
            },
            .metadata => try self.el.startMetadataFetch(@splat('m'), null, @splat('p'), 1, false, &.{remote}, null, null),
            .http => {
                var url: [64]u8 = undefined;
                _ = try self.http.submit(try .init(self, httpEnded, try .parse(try std.fmt.bufPrint(&url, "http://{f}/x", .{remote}))));
            },
            .udp_tracker => {
                var job: UdpExecutor.Job = .{ .context = self, .on_complete = udpEnded, .port = remote.getPort(), .info_hash = @splat('h'), .peer_id = @splat('p') };
                try job.setHost(if (remote.any.family == posix.AF.INET6) "::1" else "127.0.0.5");
                _ = try self.udp.submit(job);
            },
            .dns => {
                if (comptime !dns.uses_cares) return;
                self.resolver = try Resolver.init(a, &self.el.io, .{ .servers = &.{remote}, .source = &self.el.source });
                const result = try self.resolver.?.resolveAsync("name.test.", 80, self, queryEnded);
                if (result == .failed) ended(self, result.failed);
            },
        }
    }

    fn httpEnded(context: *anyopaque, result: HttpExecutor.RequestResult) void {
        ended(context, result.err);
    }

    fn udpEnded(context: *anyopaque, result: UdpExecutor.RequestResult) void {
        ended(context, result.err);
    }

    fn queryEnded(context: ?*anyopaque, query: *Resolver.ResolveJob, result: dns.cares_async.ResolveResult) void {
        query.destroy();
        ended(context.?, if (result == .failed) result.failed else null);
    }

    fn ended(context: *anyopaque, err: ?anyerror) void {
        const self: *World = @ptrCast(@alignCast(context));
        self.results.append(a, err orelse return) catch @panic("out of memory");
    }

    /// The sockets that lead to `port`, and whether each is bound as `source`
    /// says.
    fn connections(self: *World, port: u16) !usize {
        var n: usize = 0;
        for (self.el.io.sockets) |*sock| {
            const remote = sock.remote orelse continue;
            if (!sock.in_use or sock.closed or remote.getPort() != port) continue;
            n += 1;
            try self.expectBound(sock.fd);
        }
        return n;
    }

    fn expectBound(self: *World, fd: posix.fd_t) !void {
        if (self.el.source.address) |wanted| {
            var local = self.el.io.localAddress(fd) orelse return error.NotBound;
            local.setPort(0);
            errdefer printReport("bound to {f}\n", .{local});
            try testing.expect(local.eql(wanted));
        }
        const info = self.el.io.open_fds.get(fd) orelse return error.SocketClosed;
        try testing.expect(if (self.el.source.device == null) info.device == .none else info.device == .vpn);
    }
};

test "every kind of connection leaves from the address and the interface of the user" {
    for ([_]Source{ .{}, try .init(null, vpn), try .init("wg0", null), try .init("wg0", vpn) }) |source| {
        for (std.enums.values(World.Kind)) |kind| {
            if (kind == .dns and !dns.uses_cares) continue;
            errdefer printReport("{t} with {f}\n", .{ kind, source });
            var w: World = undefined;
            try w.init(source);
            defer w.deinit();
            try w.use(kind, far);
            try w.run(1);
            // `redial` closes the first one.
            try testing.expectEqual(1, try w.connections(far.getPort()));
        }
    }
}

test "outbound connections from the former interface are retired" {
    var w: World = undefined;
    try w.init(.{});
    defer w.deinit();

    for ([_]World.Kind{ .http, .udp_tracker, .metadata }) |kind| try w.use(kind, far);
    try w.run(1);
    try testing.expectEqual(3, try w.connections(far.getPort()));

    // The HTTP connection pool can also hold idle sockets. UDP connection
    // IDs acquired on the old route must not be used from the new one.
    const pooled_fd = try bound_socket.openAndWait(&w.el.io, null, .probe);
    w.http.pool.entries[0].fd = pooled_fd;
    w.udp.conn_cache.put("127.0.0.5", far.getPort(), 123);

    // Requests that are still queued have not acquired a socket.
    try w.use(.http, far);
    try w.use(.udp_tracker, far);
    w.el.source = try .init("wg0", vpn);
    w.el.source.generation = 1;
    w.http.sourceChanged();
    w.udp.sourceChanged();
    w.el.metadata_fetches.items[0].sourceChanged(w.el.port);
    try testing.expectEqualSlices(anyerror, &.{ error.NetworkInterfaceChanged, error.NetworkInterfaceChanged }, w.results.items);
    try testing.expectEqual(0, try w.connections(far.getPort()));
    try testing.expect(!w.el.io.open_fds.contains(pooled_fd));
    try testing.expectEqual(null, w.udp.conn_cache.get("127.0.0.5", far.getPort()));

    // The queued jobs dial with the new binding. The magnet retries its peer.
    try w.run(1);
    try testing.expectEqual(3, try w.connections(far.getPort()));
}

test "socket creation from a retired source cannot change the next source" {
    var io = try SimIO.init(a, .{ .seed = 1 });
    defer io.deinit();
    var source: Source = try .init("wg0", null);
    var opening: bound_socket.Opening = .{};
    var completion: ifc.Completion = .{};
    var result: ?(anyerror!posix.fd_t) = null;
    try bound_socket.open(&io, &source, &opening, .{ .connect_tcp = far }, &completion, &result, struct {
        fn cb(context: ?*anyopaque, _: *ifc.Completion, outcome: ifc.Result) ifc.CallbackAction {
            const out: *?(anyerror!posix.fd_t) = @ptrCast(@alignCast(context.?));
            out.* = outcome.socket;
            return .disarm;
        }
    }.cb);

    source.generation += 1;
    source.trouble = error.BindDeviceUnavailable;
    while (result == null) try io.tick(1);
    try testing.expectError(error.NetworkInterfaceChanged, result.?);
    try testing.expectEqual(error.BindDeviceUnavailable, source.trouble.?);
    try testing.expectEqual(0, io.open_fds.count());
}

test "adding by URL retries after a network interface switch" {
    const Manager = varuna.daemon.session_manager.SessionManagerOf(SimIO);
    var w: World = undefined;
    try w.init(.{});
    defer w.deinit();
    var sm = Manager.init(a);
    defer sm.deinit();
    sm.shared_event_loop = &w.el;
    sm.tracker_executor = w.http;
    defer sm.tracker_executor = null;

    var buf: [64]u8 = undefined;
    const url = try std.fmt.bufPrint(&buf, "http://{f}/a.torrent", .{far});
    try testing.expectEqual(.pending, (try sm.addTorrentUrl(.{ .kind = .remote_torrent, .value = url }, "/", .{})).outcome);
    try w.run(1);
    try testing.expectEqual(1, try w.connections(far.getPort()));

    w.el.source = try .init("wg0", vpn);
    w.el.source.generation = 1;
    w.http.sourceChanged();
    try testing.expectEqual(0, try w.connections(far.getPort()));
    sm.tickTorrentUrlFetches();
    try w.run(1);
    try testing.expectEqual(1, try w.connections(far.getPort()));
}

test "the listeners use the address and the interface of the user" {
    for ([_]Source{ .{}, try .init(null, vpn), try .init("wg0", vpn), try .init(null, "::1") }) |source| {
        var w: World = undefined;
        try w.init(source);
        defer w.deinit();
        w.el.port = 6000;
        try w.el.startTcpListener();
        try w.el.startUtpListener();
        try w.expectBound(w.el.listen_fd);
        try w.expectBound(w.el.udp_fd);
        // Again, after the user has changed the transport or the DHT.
        w.el.stopTcpListener();
        w.el.stopUtpListener();
        w.el.transport_disposition = .tcp_and_utp;
        w.el.reconcileListeners();
        try w.expectBound(w.el.listen_fd);
        try w.expectBound(w.el.udp_fd);
        try testing.expectEqual(6000, w.el.io.localAddress(w.el.udp_fd).?.getPort());
    }
}

fn unusedPeerPort(el: *EventLoop) !u16 {
    const probe = try bound_socket.openAndWait(&el.io, null, .{ .listen_tcp = 0 });
    defer el.io.closeSocket(probe);
    return el.io.localAddress(probe).?.getPort();
}

test "live peer port moves both listeners and preserves them if a new bind fails" {
    const Manager = varuna.daemon.session_manager.SessionManagerOf(SimIO);
    var w: World = undefined;
    try w.init(.{});
    defer w.deinit();
    var sm = Manager.init(a);
    defer sm.deinit();
    sm.shared_event_loop = &w.el;
    w.el.transport_disposition = .tcp_and_utp;
    w.el.port = try unusedPeerPort(&w.el);
    sm.port = w.el.port;
    try w.el.startTcpListener();
    try w.el.startUtpListener();
    const old_tcp = w.el.listen_fd;
    const old_udp = w.el.udp_fd;
    const old_port = w.el.port;

    const reserved = try bound_socket.openAndWait(&w.el.io, null, .{ .listen_udp = 0 });
    errdefer if (w.el.io.open_fds.contains(reserved)) w.el.io.closeSocket(reserved);
    const port = w.el.io.localAddress(reserved).?.getPort();
    const open_before = w.el.io.open_fds.count();
    try testing.expectError(error.AddressInUse, sm.setPeerNetwork(port, null, null, null));
    try testing.expectEqual(old_port, sm.port);
    try testing.expectEqual(old_port, w.el.port);
    try testing.expectEqual(old_tcp, w.el.listen_fd);
    try testing.expectEqual(old_udp, w.el.udp_fd);
    try testing.expectEqual(open_before, w.el.io.open_fds.count());
    w.el.io.closeSocket(reserved);

    try sm.setPeerNetwork(port, null, null, null);
    try testing.expectEqual(port, sm.port);
    try testing.expectEqual(port, w.el.io.localAddress(w.el.listen_fd).?.getPort());
    try testing.expectEqual(port, w.el.io.localAddress(w.el.udp_fd).?.getPort());
    try testing.expect(!w.el.io.open_fds.contains(old_tcp));
    try testing.expect(!w.el.io.open_fds.contains(old_udp));
    try testing.expect(w.el.accept_pending);
    try testing.expectEqual(w.el.utp_recv_slots.len, w.el.utp_recv_active);
}

test "live network interface changes replace both binds and keep the WebAPI socket" {
    const Manager = varuna.daemon.session_manager.SessionManagerOf(SimIO);
    const Server = varuna.rpc.server.ApiServerOf(SimIO);
    var w: World = undefined;
    try w.init(.{});
    defer w.deinit();
    var sm = Manager.init(a);
    defer sm.deinit();
    sm.shared_event_loop = &w.el;
    var server = try Server.init(a, &w.el.io, "127.0.0.1", 0);
    defer server.deinit();
    const web_fd = server.listenFd();
    w.el.api_server = &server;
    defer w.el.api_server = null;

    const port = try unusedPeerPort(&w.el);
    w.el.transport_disposition = .tcp_and_utp;
    w.el.port = port;
    sm.port = port;
    try w.el.startTcpListener();
    try w.el.startUtpListener();
    const slot = try w.el.addPeerForTorrent(far, w.torrent);
    try w.el.io.advance(std.time.ns_per_ms);
    const old_peer = w.el.peers[slot].fd;
    const old_tcp = w.el.listen_fd;
    const old_udp = w.el.udp_fd;

    w.el.io.setVpnDown(true);
    try testing.expectError(error.BindDeviceUnavailable, sm.setPeerNetwork(null, "wg0", null, null));
    try testing.expectEqual(0, w.el.status_log.next_id);
    try testing.expectEqual(old_tcp, w.el.listen_fd);
    try testing.expectEqual(old_udp, w.el.udp_fd);
    try testing.expectEqual(null, w.el.source.device);
    w.el.io.setVpnDown(false);

    var name = "wg0".*;
    try sm.setPeerNetwork(null, &name, null, null);
    @memset(&name, 'x');
    try testing.expectEqualStrings("wg0", w.el.source.device.?);
    try testing.expect(old_peer >= 0);
    try testing.expect(!w.el.io.open_fds.contains(old_peer));
    try testing.expect(w.el.io.open_fds.contains(web_fd));
    try testing.expectEqual(port, w.el.io.localAddress(w.el.listen_fd).?.getPort());
    try testing.expectEqual(port, w.el.io.localAddress(w.el.udp_fd).?.getPort());
    try w.expectBound(w.el.listen_fd);
    try w.expectBound(w.el.udp_fd);

    const changed_at = w.now;
    w.now += 5;
    w.setClock();
    try sm.setPeerNetwork(null, "wg0", null, null);
    try sm.setPeerNetwork(null, "", null, null);
    try testing.expectEqual(null, w.el.source.device);
    try w.expectBound(w.el.listen_fd);
    try w.expectBound(w.el.udp_fd);
    const history = &w.el.status_log;
    if (varuna.io.dns.backend_tag == .threadpool) {
        try testing.expectEqual(2, history.next_id);
        const warning = history.get(0);
        try testing.expectEqual(.warning, warning.level);
        try testing.expectEqual(changed_at, warning.timestamp);
        try testing.expect(std.mem.indexOf(u8, warning.message(), "wg0") != null);
        try testing.expect(std.mem.indexOf(u8, warning.message(), "system DNS") != null);
        try testing.expectEqual(.info, history.get(1).level);
        try testing.expectEqual(w.now, history.get(1).timestamp);
    } else {
        try testing.expectEqual(0, history.next_id);
    }
}

test "nothing is sent to the family that the address does not have" {
    for ([_]struct { []const u8, net.Address }{
        .{ vpn, far6 },
        // An IPv6 socket would send to this IPv4 address from another one.
        .{ vpn, mapped },
        .{ "::1", mapped },
    }) |case| {
        for (std.enums.values(World.Kind)) |kind| {
            if (kind == .dns and !dns.uses_cares) continue;
            errdefer printReport("{t} from {s} to {f}\n", .{ kind, case[0], case[1] });
            // The executors take a name, and `redial` starts with a good peer.
            if (!case[1].eql(far6) and kind != .peer and kind != .metadata) continue;
            var w: World = undefined;
            try w.init(try .init(null, case[0]));
            defer w.deinit();
            const refused: ?anyerror = if (w.use(kind, case[1])) |_| null else |err| err;
            try w.run(1);
            for (w.el.io.sockets) |*sock| {
                if (sock.in_use and !sock.closed) if (sock.remote) |remote| try testing.expect(!remote.eql(case[1]));
            }
            switch (kind) {
                .redialed_peer, .metadata => {},
                .peer => try testing.expectEqual(error.BindAddressFamily, refused.?),
                .dns => try testing.expectEqualSlices(anyerror, &.{error.DnsResolutionFailed}, w.results.items),
                .http, .udp_tracker => try testing.expectEqualSlices(anyerror, &.{error.BindAddressFamily}, w.results.items),
            }
            // Nothing is wrong with the address.
            try testing.expectEqual(null, w.el.source.trouble);
        }
    }
}

test "uTP and the DHT leave out the other family" {
    var w: World = undefined;
    try w.init(try .init(null, vpn));
    defer w.deinit();
    try w.el.startUtpListener();
    try testing.expectError(error.BindAddressFamily, w.el.addUtpPeer(far6, w.torrent));
    varuna.io.utp_handler.utpSendPacket(&w.el, "d1:qe", far6);
    try testing.expectEqual(0, w.el.utp_send_inflight);
    varuna.io.utp_handler.utpSendPacket(&w.el, "d1:qe", far);
    try testing.expectEqual(1, w.el.utp_send_inflight);
    // The socket is one for IPv4, which knows no other addresses.
    try testing.expectEqual(posix.AF.INET, w.el.utp_send_slots[0].addr.any.family);
    // Such a peer does not take a place in the list either.
    try testing.expectError(error.BindAddressFamily, w.el.enqueuePeerCandidate(far6, w.torrent, .tracker));
}

test "without the VPN nothing leaves the daemon, and afterwards everything works again" {
    for ([_]Source{ try .init(null, vpn), try .init("wg0", null) }) |source| {
        errdefer printReport("with {f}\n", .{source});
        var w: World = undefined;
        try w.init(source);
        defer w.deinit();
        w.el.transport_disposition = .tcp_and_utp;
        w.el.port = 6000;
        w.el.io.setVpnDown(true);
        // As the daemon does when it starts.
        const reason: anyerror = if (source.address != null) error.BindAddressUnavailable else error.BindDeviceUnavailable;
        try testing.expectError(reason, w.el.startTcpListener());
        try testing.expectError(reason, w.el.startUtpListener());

        for ([_]World.Kind{ .http, .udp_tracker, .metadata, .dns }) |kind| try w.use(kind, far);
        try testing.expect(try w.el.enqueuePeerCandidate(far, w.torrent, .tracker));
        try w.run(120);
        try testing.expectEqual(0, try w.connections(far.getPort()));
        try testing.expectEqualSlices(anyerror, if (dns.uses_cares) &.{ reason, reason, reason } else &.{ reason, reason }, w.results.items);
        try testing.expectEqual(reason, w.el.source.trouble.?);
        try testing.expect(w.el.listen_fd < 0 and w.el.udp_fd < 0);
        // The peer must not wait for its turn after failures that were ours.
        const candidate = &w.el.getTorrentContext(w.torrent).?.peer_candidates.entries.items[0];
        try testing.expect(candidate.attempts <= 1);

        w.el.io.setVpnDown(false);
        try w.run(40);
        try testing.expectEqual(null, w.el.source.trouble);
        try w.expectBound(w.el.listen_fd);
        try w.expectBound(w.el.udp_fd);
        try testing.expect(w.el.transport_disposition.incoming_tcp and w.el.transport_disposition.outgoing_utp);
        // Nobody answers over uTP, so this is TCP.
        try testing.expect(try w.connections(far.getPort()) > 0);

        // A second outage must also stop datagrams on existing sockets.
        w.el.io.setVpnDown(true);
        try w.run(11);
        try testing.expectEqual(reason, w.el.source.trouble.?);
        const inflight = w.el.utp_send_inflight;
        varuna.io.utp_handler.utpSendPacket(&w.el, "d1:qe", far);
        try testing.expectEqual(inflight, w.el.utp_send_inflight);
    }
}

test "the WebAPI listens at its own places, each as soon as it exists" {
    const Server = varuna.rpc.server.ApiServerOf(SimIO);
    var w: World = undefined;
    // Torrents have an address that never works, which is not its business.
    try w.init(try .init(null, "10.9.0.1"));
    defer w.deinit();
    const loopback = net.Address.initIp4(.{ 127, 0, 0, 1 }, 8080);
    const remote = try net.Address.parseIp4(vpn, 8080);
    const places = [_]varuna.rpc.listen_places.Place{
        .{ .address = loopback },
        .{ .address = remote },
        .{ .address = net.Address.initIp4(@splat(0), 8080), .device = "eth1" },
    };
    w.el.io.setVpnDown(true);
    var server: Server = try .initAt(a, &w.el.io, &places);
    defer server.deinit();
    defer w.el.api_server = null;
    w.el.api_server = &server;
    try server.submitAccept();

    const Case = struct { down: bool, count: usize };
    for ([_]Case{ .{ .down = true, .count = 1 }, .{ .down = false, .count = 3 } }) |case| {
        w.el.io.setVpnDown(case.down);
        try w.run(11);
        var count: usize = 0;
        for (w.el.io.sockets) |*sock| {
            if (!sock.in_use or sock.closed or !sock.listening) continue;
            if (sock.local.?.getPort() == 8080) count += 1;
        }
        try testing.expectEqual(case.count, count);
        for (server.listeners[0..case.count], places[0..case.count]) |*listener, place| {
            try testing.expect(w.el.io.localAddress(listener.fd).?.eql(place.address));
            const device = w.el.io.open_fds.get(listener.fd).?.device;
            try testing.expect(if (place.device == null) device == .none else device == .vpn);
            try testing.expect(listener.is_accepting);
        }
    }
    // Another program has the port. That is no reason to wait.
    try testing.expectError(error.AddressInUse, Server.initAt(a, &w.el.io, places[0..1]));
}

test "removing and recreating the VPN replaces peer and WebAPI listeners but keeps loopback" {
    const Server = varuna.rpc.server.ApiServerOf(SimIO);
    var w: World = undefined;
    try w.init(try .init("wg0", null));
    defer w.deinit();
    w.el.transport_disposition = .tcp_and_utp;
    w.el.port = 6000;
    try w.el.startTcpListener();
    try w.el.startUtpListener();
    var server: Server = try .initAt(a, &w.el.io, &.{
        .{ .address = net.Address.initIp4(.{ 127, 0, 0, 1 }, 8080), .device = "lo" },
        .{ .address = net.Address.initIp4(@splat(0), 8080), .device = "wg0" },
        .{ .address = net.Address.initIp6(@splat(0), 8080, 0, 0), .device = "wg0" },
    });
    defer server.deinit();
    defer w.el.api_server = null;
    w.el.api_server = &server;
    try server.submitAccept();
    try w.run(1); // first check
    const local = server.listeners[0].fd;
    try testing.expectEqual(.loopback, w.el.io.open_fds.get(local).?.device);
    // First the daemon sees a full outage. Then a device with the same
    // name comes back between probes. Both invalidate the old sockets.
    for ([_]bool{ false, true }) |back_before_probe| {
        const old = [_]posix.fd_t{ w.el.listen_fd, w.el.udp_fd, server.listeners[1].fd, server.listeners[2].fd };
        w.el.io.setVpnDown(true);
        try w.run(9);
        if (back_before_probe) w.el.io.setVpnDown(false);
        for (old) |fd| try testing.expect(w.el.io.open_fds.contains(fd));
        try w.run(1);
        for (old) |fd| try testing.expect(!w.el.io.open_fds.contains(fd));
        try testing.expectEqual(local, server.listeners[0].fd);
        try testing.expect(server.listeners[0].is_accepting);
        if (!back_before_probe) {
            try testing.expect(w.el.listen_fd < 0 and w.el.udp_fd < 0);
            for (server.listeners[1..]) |listener| try testing.expect(listener.fd < 0);
            w.el.io.setVpnDown(false);
        }
        // The old accept may still be completing on the first probe.
        try w.run(10);
        try w.expectBound(w.el.listen_fd);
        try w.expectBound(w.el.udp_fd);
        try testing.expect(w.el.accept_pending);
        for (server.listeners[1..]) |listener| {
            try w.expectBound(listener.fd);
            try testing.expect(listener.is_accepting);
        }
        try testing.expectEqual(local, server.listeners[0].fd);
    }
}

test "the executors of the daemon get the settings" {
    const Manager = varuna.daemon.session_manager.SessionManagerOf(SimIO);
    var w: World = undefined;
    try w.init(try .init("wg0", vpn));
    defer w.deinit();
    var sm = Manager.init(a);
    defer sm.deinit();
    sm.shared_event_loop = &w.el;
    try testing.expectEqual(&w.el.source, (try sm.ensureTrackerExecutor()).source.?);
    try testing.expectEqual(&w.el.source, (try sm.ensureUdpTrackerExecutor()).source.?);
}

test "a torrent that is added by its URL waits for the VPN, but not for ever" {
    const Manager = varuna.daemon.session_manager.SessionManagerOf(SimIO);
    const url: Manager.TorrentAddUrl = .{ .kind = .remote_torrent, .value = "http://127.0.0.5:7000/a.torrent" };
    for ([_]enum { down_before, goes_down, stays_down }{ .down_before, .goes_down, .stays_down }) |case| {
        errdefer printReport("{t}\n", .{case});
        var w: World = undefined;
        try w.init(try .init(null, vpn));
        defer w.deinit();
        var sm = Manager.init(a);
        defer sm.deinit();
        sm.shared_event_loop = &w.el;
        sm.tracker_executor = w.http;
        defer sm.tracker_executor = null;

        w.el.io.setVpnDown(true);
        if (case != .goes_down) {
            try testing.expectError(error.BindAddressUnavailable, w.el.startUtpListener());
            try testing.expectError(error.InvalidUrl, sm.addTorrentUrl(.{ .kind = .remote_torrent, .value = "http://" }, "/", .{}));
        }
        // Nobody knows yet that it is down when it `goes_down`.
        try testing.expectEqual(.pending, (try sm.addTorrentUrl(url, "/", .{})).outcome);
        // The executor would first look up the name.
        try testing.expectEqual(@intFromBool(case == .goes_down), w.http.last_handle);
        for (0..60) |_| {
            try w.run(1);
            sm.tickTorrentUrlFetches();
        }
        try testing.expect(w.el.source.trouble != null);
        try testing.expectEqual(1, sm.remote_torrent_fetches.count());
        try testing.expectEqual(0, try w.connections(far.getPort()));

        if (case == .stays_down) {
            w.now += 24 * 60 * 60;
            w.setClock();
            sm.tickTorrentUrlFetches();
            try testing.expectEqual(0, sm.remote_torrent_fetches.count());
            continue;
        }
        w.el.io.setVpnDown(false);
        for (0..12) |_| {
            try w.run(1);
            sm.tickTorrentUrlFetches();
        }
        try testing.expectEqual(1, try w.connections(far.getPort()));
    }
}

test "the DHT waits for the VPN, and then asks at once" {
    var w: World = undefined;
    try w.init(try .init(null, vpn));
    defer w.deinit();
    const engine: *varuna.dht.DhtEngine = try .create(a, &w.el.random, @splat(1));
    defer {
        w.el.dht_engine = null;
        engine.deinit();
        a.destroy(engine);
    }
    engine.clock = w.el.clock;
    w.el.dht_engine = engine;
    w.el.dht_bootstrap_nodes = &.{.{ .host = "127.0.0.5", .port = 7000 }};
    // It has asked several times, so the next time is far away.
    engine.ask_bootstrap_at = w.now + 600;
    engine.bootstrap_retry_secs = 600;
    w.el.io.setVpnDown(true);
    try testing.expectError(error.BindAddressUnavailable, w.el.startUtpListener());
    try w.run(30);
    try testing.expectEqual(0, engine.ask_bootstrap_at);
    w.el.io.setVpnDown(false);
    try w.run(11);
    try testing.expect(engine.ask_bootstrap_at > w.now);
}

test "peers over uTP do not outlive the socket" {
    var w: World = undefined;
    try w.init(.{});
    defer w.deinit();
    try w.el.startUtpListener();
    const slot = try w.el.addUtpPeer(far, w.torrent);
    w.el.stopUtpListener();
    try testing.expect(w.el.peers[slot].state == .free);
}

test "an address or an interface that cannot exist is refused" {
    try testing.expectError(error.InvalidBindAddress, Source.init(null, "wg0"));
    try testing.expectError(error.InvalidBindAddress, Source.init(null, ""));
    try testing.expectError(error.InvalidBindAddress, Source.init(null, "10.0.0.256"));
    try testing.expectError(error.InvalidBindAddress, Source.init(null, "::ffff:10.0.0.1"));
    try testing.expectError(error.InvalidBindDevice, Source.init("", null));
    try testing.expectError(error.InvalidBindDevice, Source.init("\x00vpn0", null));
    try testing.expectError(error.InvalidBindDevice, Source.init("sixteen-letters-", null));
}

test "a real socket is bound, or the real error is understood" {
    var io = varuna.io.backend.initOneshot(a) catch return error.SkipZigTest;
    defer io.deinit();
    // Only Linux has more than one address for loopback. An unbound socket has
    // none of them.
    const own = if (@import("builtin").os.tag == .linux) "127.0.0.9" else "127.0.0.1";
    var bound: Source = try .init(null, own);
    for ([_]bound_socket.Use{ .{ .connect_tcp = far }, .{ .connect_udp = far }, .{ .listen_tcp = 0 }, .{ .listen_udp = 0 }, .probe }) |use| {
        const fd = try bound_socket.openAndWait(&io, &bound, use);
        defer io.closeSocket(fd);
        var local: net.Address = undefined;
        var len: posix.socklen_t = @sizeOf(net.Address);
        try posix.getsockname(fd, &local.any, &len);
        local.setPort(0);
        try testing.expect(local.eql(bound.address.?));
    }
    // This network is for documentation, so no machine has the address.
    var missing: Source = try .init(null, "192.0.2.77");
    try testing.expectError(error.BindAddressUnavailable, bound_socket.openAndWait(&io, &missing, .{ .connect_tcp = far }));
    try testing.expectEqual(error.BindAddressUnavailable, missing.trouble.?);

    // Without any setting, one socket serves IPv4 and IPv6. `::` is all of
    // IPv6, and not a way to say the same.
    try testing.expect(try takesIp4(&io, null));
    var all_ip6: Source = try .init(null, "::");
    try testing.expect(!try takesIp4(&io, &all_ip6));
}

fn takesIp4(io: *varuna.io.backend.RealIO, source: ?*Source) !bool {
    const fd = try bound_socket.openAndWait(io, source, .{ .listen_udp = 0 });
    defer io.closeSocket(fd);
    var local: net.Address = undefined;
    var len: posix.socklen_t = @sizeOf(net.Address);
    try posix.getsockname(fd, &local.any, &len);
    const to = net.Address.initIp4(.{ 127, 0, 0, 1 }, local.getPort());
    const sender = try bound_socket.openAndWait(io, null, .{ .connect_udp = to });
    defer io.closeSocket(sender);
    try posix.connect(sender, &to.any, to.getOsSockLen());
    _ = try posix.send(sender, "x", 0);
    // Linux has delivered it by now, but macOS takes a moment.
    const wait_ms: i32 = if (@import("builtin").os.tag == .linux) 0 else 200;
    var fds = [_]std.posix.pollfd{.{ .fd = fd, .events = std.posix.POLL.IN, .revents = 0 }};
    return try std.posix.poll(&fds, wait_ms) > 0;
}

/// Those who may make sockets themselves.
const others = [_][]const u8{
    "src/io/bound_socket.zig",
    "src/daemon/systemd.zig", // a Unix socket
    "src/io/posix_file_pool.zig", // does the work of `io.socket`
    "src/net/std_net_compat.zig", // for the folders below
    "src/automation",
    "src/ctl",
    "src/perf",
    "src/sim",
    "src/runtime",
    "src/tools",
    "src/tui",
};

fn checkFolder(path: []const u8) !usize {
    var dir = try fs.cwd().openDir(path, .{ .iterate = true });
    defer dir.close();
    var it = dir.iterate();
    var files: usize = 0;
    next: while (try it.next()) |entry| {
        var buf: [256]u8 = undefined;
        const name = try std.fmt.bufPrint(&buf, "{s}/{s}", .{ path, entry.name });
        for (others) |other| if (std.mem.eql(u8, name, other)) continue :next;
        if (entry.kind == .directory) {
            files += try checkFolder(name);
            continue;
        }
        if (!std.mem.endsWith(u8, name, ".zig")) continue;
        files += 1;
        const text = try dir.readFileAlloc(a, entry.name, 4 << 20);
        defer a.free(text);
        const code = text[0 .. std.mem.indexOf(u8, text, "\ntest \"") orelse text.len];
        var lines = std.mem.splitScalar(u8, code, '\n');
        while (lines.next()) |line| {
            const text_only = line[0 .. std.mem.indexOf(u8, line, "//") orelse line.len];
            for ([_][]const u8{ "io.socket(", "posix.socket(", "linux.socket(", "tcpConnectTo" }) |call| {
                if (std.mem.indexOf(u8, text_only, call) == null) continue;
                printReport("{s} must use `bound_socket.open`: {s}\n", .{ name, line });
                return error.SocketMadeElsewhere;
            }
        }
    }
    return files;
}

test "no other code of the daemon makes a socket" {
    try testing.expect(try checkFolder("src") > 50);
}
