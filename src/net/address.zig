const std = @import("std");
const posix = @import("posix_compat");

const net = @import("net_compat");
/// Compare two network addresses for equality (IPv4 and IPv6).
/// Checks both address and port. IPv4-mapped IPv6 addresses compare equal
/// to their native IPv4 form.
/// Takes pointers to avoid 128-byte copies in loops (net.Address is a large union).
pub fn addressEql(a: *const net.Address, b: *const net.Address) bool {
    const a_port = addressPort(a) orelse return false;
    const b_port = addressPort(b) orelse return false;
    if (a_port != b_port) return false;

    if (ipv4Bytes(a)) |a4| {
        if (ipv4Bytes(b)) |b4| return std.mem.eql(u8, &a4, &b4);
    }

    if (a.any.family != b.any.family) return false;
    return switch (a.any.family) {
        posix.AF.INET6 => std.mem.eql(u8, &a.in6.sa.addr, &b.in6.sa.addr),
        else => false,
    };
}

/// Return true when a tracker peer endpoint is the daemon's own announced
/// listen endpoint. A wildcard bind means "any local interface"; for that
/// case we only suppress loopback/unspecified endpoints with our exact port
/// so a remote peer that happens to use the same port is still accepted.
pub fn isSelfAnnounceEndpoint(bind_address: ?net.Address, listen_port: u16, candidate: *const net.Address) bool {
    const candidate_port = addressPort(candidate) orelse return false;
    if (candidate_port != listen_port) return false;

    var bind = bind_address orelse return isLoopback(candidate) or isUnspecified(candidate);
    bind.setPort(listen_port);

    if (isUnspecified(&bind)) {
        return isLoopback(candidate) or isUnspecified(candidate);
    }

    return addressEql(&bind, candidate);
}

pub fn isLoopback(addr: *const net.Address) bool {
    if (ipv4Bytes(addr)) |ip| return ip[0] == 127;
    if (addr.any.family != posix.AF.INET6) return false;

    const loopback = [_]u8{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1 };
    return std.mem.eql(u8, &addr.in6.sa.addr, &loopback);
}

pub fn isUnspecified(addr: *const net.Address) bool {
    if (ipv4Bytes(addr)) |ip| return std.mem.eql(u8, &ip, &[_]u8{ 0, 0, 0, 0 });
    if (addr.any.family != posix.AF.INET6) return false;

    const unspecified = @as([16]u8, @splat(0));
    return std.mem.eql(u8, &addr.in6.sa.addr, &unspecified);
}

/// Whether an address is for this machine or the network around it, so that no
/// public server has a reason to send us there. The ranges are those of
/// libtorrent's `ssrf_mitigation`, and all of 0.0.0.0/8.
pub fn isLocal(addr: *const net.Address) bool {
    if (ipv4Bytes(addr)) |ip| return switch (ip[0]) {
        0, 10, 127 => true,
        100 => ip[1] & 0xc0 == 64, // carrier-grade NAT
        169 => ip[1] == 254,
        172 => ip[1] & 0xf0 == 16,
        192 => ip[1] == 168,
        else => false,
    };
    if (addr.any.family != posix.AF.INET6) return false;
    if (isLoopback(addr) or isUnspecified(addr)) return true;
    const ip = &addr.in6.sa.addr;
    return switch (ip[0]) {
        0xfc, 0xfd => true,
        0xfe => ip[1] & 0x80 != 0, // link-local and site-local
        0xff => ip[1] & 0xf == 2 or ip[1] & 0xf == 5,
        else => false,
    };
}

fn addressPort(addr: *const net.Address) ?u16 {
    return switch (addr.any.family) {
        posix.AF.INET, posix.AF.INET6 => addr.getPort(),
        else => null,
    };
}

/// Also for an IPv4-mapped IPv6 address.
pub fn ipv4Bytes(addr: *const net.Address) ?[4]u8 {
    return switch (addr.any.family) {
        posix.AF.INET => @bitCast(addr.in.sa.addr),
        posix.AF.INET6 => ipv4MappedBytes(addr),
        else => null,
    };
}

fn ipv4MappedBytes(addr: *const net.Address) ?[4]u8 {
    if (addr.any.family != posix.AF.INET6) return null;
    const bytes = &addr.in6.sa.addr;
    const mapped_prefix = [_]u8{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xff, 0xff };
    if (!std.mem.eql(u8, bytes[0..12], &mapped_prefix)) return null;
    return bytes[12..16].*;
}

test "addressEql treats IPv4-mapped IPv6 as native IPv4" {
    const v4 = try net.Address.parseIp4("127.0.0.1", 6881);
    const mapped = try net.Address.parseIp6("::ffff:127.0.0.1", 6881);
    const mapped_other_port = try net.Address.parseIp6("::ffff:127.0.0.1", 6882);

    try std.testing.expect(addressEql(&v4, &mapped));
    try std.testing.expect(!addressEql(&v4, &mapped_other_port));
}

test "local addresses are known in every form" {
    for ([_][]const u8{ "0.0.0.0", "10.1.2.3", "127.0.0.2", "100.64.0.1", "100.127.0.1", "169.254.169.254", "172.16.0.1", "172.31.0.1", "192.168.0.1" }) |text| {
        const v4 = try net.Address.parseIp4(text, 1);
        try std.testing.expect(isLocal(&v4));
        var buf: [64]u8 = undefined;
        const mapped = try net.Address.parseIp6(try std.fmt.bufPrint(&buf, "::ffff:{s}", .{text}), 1);
        try std.testing.expect(isLocal(&mapped));
    }
    for ([_][]const u8{ "::", "::1", "fe80::1", "fec0::1", "fc00::1", "fd12::1", "ff02::1", "ff05::1" }) |text| {
        const v6 = try net.Address.parseIp6(text, 1);
        try std.testing.expect(isLocal(&v6));
    }
    for ([_][]const u8{ "1.1.1.1", "100.63.0.1", "100.128.0.1", "169.253.0.1", "172.15.0.1", "172.32.0.1", "192.167.0.1" }) |text| {
        const v4 = try net.Address.parseIp4(text, 1);
        try std.testing.expect(!isLocal(&v4));
    }
    for ([_][]const u8{ "2001:4860::1", "::ffff:8.8.8.8" }) |text| {
        const v6 = try net.Address.parseIp6(text, 1);
        try std.testing.expect(!isLocal(&v6));
    }
}

test "isSelfAnnounceEndpoint skips wildcard-bound loopback on own port only" {
    const own = try net.Address.parseIp4("127.0.0.1", 6881);
    const other_port = try net.Address.parseIp4("127.0.0.1", 6882);
    const remote_same_port = try net.Address.parseIp4("10.0.0.1", 6881);

    try std.testing.expect(isSelfAnnounceEndpoint(null, 6881, &own));
    try std.testing.expect(!isSelfAnnounceEndpoint(null, 6881, &other_port));
    try std.testing.expect(!isSelfAnnounceEndpoint(null, 6881, &remote_same_port));
}

test "isSelfAnnounceEndpoint compares configured bind address with IPv4-mapped peers" {
    const mapped = try net.Address.parseIp6("::ffff:127.0.0.1", 6881);
    const remote = try net.Address.parseIp4("127.0.0.2", 6881);
    const own = try net.Address.parseIp4("127.0.0.1", 0);

    try std.testing.expect(isSelfAnnounceEndpoint(own, 6881, &mapped));
    try std.testing.expect(!isSelfAnnounceEndpoint(own, 6881, &remote));
}
