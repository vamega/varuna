//! Passive inbound reachability behind qBittorrent's `connection_status`.

const std = @import("std");
const testing = std.testing;
const varuna = @import("varuna");
const net = @import("net_compat");
const SimIO = varuna.io.sim_io.SimIO;
const EL = varuna.io.event_loop.EventLoopOf(SimIO);
const ConnectionStatus = varuna.io.event_loop.ConnectionStatus;
const Transport = varuna.io.types.Transport;
const pw = varuna.net.peer_wire;

fn completeInboundHandshake(el: *EL, peer_addr: net.Address, transport: Transport) !void {
    const torrent: [20]u8 = @splat(0xA1);
    const id = try el.addTorrentContext(.{
        .shared_fds = &.{},
        .info_hash = torrent,
        .peer_id = @splat(0xB2),
    });
    const pair = try el.io.createSocketpair();
    const slot = try el.addInboundPeer(id, pair[0], peer_addr);
    el.peers[slot].transport = transport;
    const handshake = pw.serializeHandshake(torrent, @splat(0xC3));
    var completion: varuna.io.io_interface.Completion = .{};
    try el.io.send(.{ .fd = pair[1], .buf = &handshake }, &completion, null, struct {
        fn sent(_: ?*anyopaque, _: *varuna.io.io_interface.Completion, _: varuna.io.io_interface.Result) varuna.io.io_interface.CallbackAction {
            return .disarm;
        }
    }.sent);
    for (0..12) |_| try el.tick();
}

test "connection status is passive: idle, firewalled, and connected" {
    var el = try EL.initBareWithIO(testing.allocator, try SimIO.init(testing.allocator, .{ .socket_capacity = 8 }), 0);
    defer el.deinit();
    el.encryption_mode = .disabled;
    el.transport_disposition = .tcp_only;

    try testing.expectEqual(ConnectionStatus.disconnected, el.connectionStatus());
    try testing.expectEqualStrings("disconnected", el.connectionStatus().text());

    // A peer that has not completed a handshake cannot prove reachability.
    const torrent: [20]u8 = @splat(0xA1);
    const id = try el.addTorrentContext(.{ .shared_fds = &.{}, .info_hash = torrent, .peer_id = @splat(0xB2) });
    const pair = try el.io.createSocketpair();
    _ = try el.addInboundPeer(id, pair[0], try net.Address.parseIp4("1.1.1.1", 6881));
    try testing.expectEqual(@as(u16, 1), el.peer_count);
    try testing.expectEqual(ConnectionStatus.firewalled, el.connectionStatus());
    try testing.expectEqualStrings("firewalled", el.connectionStatus().text());
}

test "local and loopback inbound handshakes do not prove remote reachability" {
    const locals = [_][]const u8{ "127.0.0.1", "192.168.1.5", "::1", "::ffff:127.0.0.1" };
    for (locals) |text| {
        var el = try EL.initBareWithIO(testing.allocator, try SimIO.init(testing.allocator, .{ .socket_capacity = 8 }), 0);
        defer el.deinit();
        el.encryption_mode = .disabled;
        el.transport_disposition = .tcp_only;

        const addr = if (std.mem.indexOfScalar(u8, text, ':') != null)
            try net.Address.parseIp6(text, 6881)
        else
            try net.Address.parseIp4(text, 6881);
        try completeInboundHandshake(&el, addr, .tcp);
        try testing.expect(!el.has_external_inbound_peer);
        try testing.expectEqual(ConnectionStatus.firewalled, el.connectionStatus());
    }
}

test "public inbound TCP and uTP handshakes flip connection status to connected" {
    const publics = [_][]const u8{ "1.1.1.1", "2001:4860::1" };
    for (publics, [_]Transport{ .tcp, .utp }) |text, transport| {
        var el = try EL.initBareWithIO(testing.allocator, try SimIO.init(testing.allocator, .{ .socket_capacity = 8 }), 0);
        defer el.deinit();
        el.encryption_mode = .disabled;
        el.transport_disposition = .tcp_only;

        const addr = if (std.mem.indexOfScalar(u8, text, ':') != null)
            try net.Address.parseIp6(text, 6881)
        else
            try net.Address.parseIp4(text, 6881);
        try completeInboundHandshake(&el, addr, transport);
        try testing.expect(el.has_external_inbound_peer);
        try testing.expectEqual(ConnectionStatus.connected, el.connectionStatus());
        try testing.expectEqualStrings("connected", el.connectionStatus().text());
    }
}

test "listener changes and binding trouble forget inbound reachability" {
    var el = try EL.initBareWithIO(testing.allocator, try SimIO.init(testing.allocator, .{ .socket_capacity = 8 }), 0);
    defer el.deinit();
    const public = try net.Address.parseIp4("1.1.1.1", 6881);

    el.noteInboundHandshake(&public);
    try testing.expectEqual(ConnectionStatus.connected, el.connectionStatus());

    // A dead network source cannot be reachable, and forgets the old proof.
    el.source.trouble = error.BindAddressUnavailable;
    try testing.expectEqual(ConnectionStatus.disconnected, el.connectionStatus());
    try testing.expect(!el.has_external_inbound_peer);
    el.source.trouble = null;
    try testing.expectEqual(ConnectionStatus.disconnected, el.connectionStatus());

    el.peer_count = 1;
    el.noteInboundHandshake(&public);
    try testing.expectEqual(ConnectionStatus.connected, el.connectionStatus());
    el.stopTcpListener();
    try testing.expect(!el.has_external_inbound_peer);
    try testing.expectEqual(ConnectionStatus.firewalled, el.connectionStatus());

    el.noteInboundHandshake(&public);
    try testing.expectEqual(ConnectionStatus.connected, el.connectionStatus());
    _ = try el.rebindPeerNetwork(6882, null, null, null);
    try testing.expect(!el.has_external_inbound_peer);
    try testing.expectEqual(ConnectionStatus.firewalled, el.connectionStatus());
    _ = try el.rebindPeerNetwork(6883, "lo", null, null);
    try testing.expect(!el.has_external_inbound_peer);
}
