const std = @import("std");
const net = @import("net_compat");
const posix = @import("posix_compat");
const varuna = @import("varuna");
const socket_util = varuna.net.socket;

fn expectDevice(fd: posix.fd_t, expected: []const u8) !void {
    var buf: [16]u8 = undefined;
    var len: u32 = buf.len;
    const rc = std.os.linux.getsockopt(fd, posix.SOL.SOCKET, posix.bind_to_device, &buf, &len);
    if (posix.errno(rc) != .SUCCESS) return error.GetSockOptFailed;
    try std.testing.expectEqualStrings(expected, std.mem.sliceTo(buf[0..len], 0));
}

test "socket binds to loopback device" {
    const fd = try posix.socket(posix.AF.INET, posix.SOCK.STREAM | posix.SOCK.CLOEXEC, posix.IPPROTO.TCP);
    defer posix.close(fd);

    try expectDevice(fd, "");
    socket_util.applyBindDevice(fd, "lo") catch |err| {
        if (err == error.BindDevicePermissionDenied) return error.SkipZigTest;
        return err;
    };
    try expectDevice(fd, "lo");
}

test "the interface name must be nonempty and leave room for a terminator" {
    const fd = try posix.socket(posix.AF.INET, posix.SOCK.STREAM | posix.SOCK.CLOEXEC, posix.IPPROTO.TCP);
    defer posix.close(fd);

    for ([_][]const u8{ "", "0123456789abcdef", "this_name_is_way_too_long_for_ifnamsiz" }) |name| {
        try std.testing.expectError(error.InvalidInterfaceName, socket_util.applyBindDevice(fd, name));
    }
}

test "socket rejects non-existent device" {
    const fd = try posix.socket(posix.AF.INET, posix.SOCK.STREAM | posix.SOCK.CLOEXEC, posix.IPPROTO.TCP);
    defer posix.close(fd);

    const result = socket_util.applyBindDevice(fd, "noexist0");
    if (result) |_| {
        // Unexpected success — should not happen for a bogus interface.
        return error.UnexpectedSuccess;
    } else |err| {
        switch (err) {
            error.BindDevicePermissionDenied => return error.SkipZigTest,
            error.BindDeviceNotFound => {}, // expected
            else => return err,
        }
    }
}

fn socketPort(fd: posix.fd_t) !u16 {
    var address: net.Address = undefined;
    var len: posix.socklen_t = @sizeOf(net.Address);
    try posix.getsockname(fd, &address.any, &len);
    return address.getPort();
}

/// A kernel-assigned UDP port can already have a TCP listener. Reserve both
/// transports together, then leave only UDP occupied for the collision test.
fn reservePeerPort() !struct { port: u16, udp: posix.fd_t } {
    for (0..16) |_| {
        const tcp = try posix.socket(posix.AF.INET, posix.SOCK.STREAM | posix.SOCK.CLOEXEC, posix.IPPROTO.TCP);
        defer posix.close(tcp);
        const address = net.Address.initIp4(@splat(0), 0);
        try posix.bind(tcp, &address.any, address.getOsSockLen());
        const port = try socketPort(tcp);
        const udp = try posix.socket(posix.AF.INET6, posix.SOCK.DGRAM | posix.SOCK.CLOEXEC, posix.IPPROTO.UDP);
        const udp_address = net.Address.initIp6(@splat(0), port, 0, 0);
        posix.bind(udp, &udp_address.any, udp_address.getOsSockLen()) catch |err| {
            posix.close(udp);
            if (err == error.AddressInUse) continue;
            return err;
        };
        return .{ .port = port, .udp = udp };
    }
    return error.AddressInUse;
}

test "live peer rebind respects an occupied UDP port and swaps the kernel listeners" {
    var el = varuna.io.event_loop.EventLoop.initBare(std.testing.allocator, 0) catch |err| {
        if (err == error.SystemResources) return error.SkipZigTest;
        return err;
    };
    defer el.deinit();
    defer el.stopTcpListener();
    el.transport_disposition = .tcp_and_utp;
    const initial = try reservePeerPort();
    el.port = initial.port;
    posix.close(initial.udp);
    try el.startTcpListener();
    try el.startUtpListener();
    const old = el.port;
    const previous_tcp = el.listen_fd;
    const previous_udp = el.udp_fd;

    const reservation = try reservePeerPort();
    const competitor = reservation.udp;
    var competitor_open = true;
    defer if (competitor_open) posix.close(competitor);
    const reuse = std.mem.toBytes(@as(c_int, 1));
    try posix.setsockopt(competitor, posix.SOL.SOCKET, posix.SO.REUSEADDR, &reuse);
    const next = reservation.port;

    try std.testing.expectError(error.AddressInUse, el.rebindPeerNetwork(next, null, null, null));
    try std.testing.expectEqual(old, el.port);
    try std.testing.expectEqual(previous_tcp, el.listen_fd);
    try std.testing.expectEqual(previous_udp, el.udp_fd);
    posix.close(competitor);
    competitor_open = false;

    try std.testing.expectEqual(.port, try el.rebindPeerNetwork(next, null, null, null));
    try std.testing.expectEqual(next, try socketPort(el.listen_fd));
    try std.testing.expectEqual(next, try socketPort(el.udp_fd));

    const changed = el.rebindPeerNetwork(null, "lo", null, null) catch |err| {
        if (err == error.BindDevicePermissionDenied) return error.SkipZigTest;
        return err;
    };
    try std.testing.expectEqual(.interface, changed);
    try std.testing.expectEqual(next, try socketPort(el.listen_fd));
    try std.testing.expectEqual(next, try socketPort(el.udp_fd));
    for ([_]posix.fd_t{ el.listen_fd, el.udp_fd }) |fd| {
        var name: [16]u8 = undefined;
        var len: u32 = name.len;
        const rc = std.os.linux.getsockopt(fd, posix.SOL.SOCKET, posix.bind_to_device, &name, &len);
        try std.testing.expectEqual(.SUCCESS, posix.errno(rc));
        try std.testing.expectEqualStrings("lo", std.mem.sliceTo(name[0..len], 0));
    }
}
