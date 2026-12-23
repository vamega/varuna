//! Picks free local ports for the processes a harness run starts.
//!
//! The harness has to know ports before starting anything: they go into config
//! files, tracker URLs and command lines, and opentracker cannot report a port
//! chosen by the kernel. So candidates are probed instead:
//!
//! - They come from outside the kernel's ephemeral range, where any outgoing
//!   connection could take a port between the probe and the daemon's bind.
//! - The search starts at a random offset, so concurrent runs rarely meet.
//! - A run claims its ports until it ends, so concurrent runs never share one,
//!   even before the daemon has bound it.
//! - A port must be free for TCP and UDP on every address, because the peer
//!   port listens on both.
//!
//! An unrelated process can still take a port after the probe. Callers must therefore
//! wait with `Shell.waitForService`, which reports a child that failed to bind.

const std = @import("std");
const builtin = @import("builtin");
const net = @import("net_compat");
const posix = @import("posix_compat");
const fs = @import("fs_compat");

const PortAllocator = @This();

/// Leaves out the low range, where well-known services tend to live.
const min_port: u16 = 10_000;
/// Below this, a gap next to the ephemeral range is too crowded to search.
const min_range_len: u32 = 1_000;

range: Range,
/// Offset into `range` of the next candidate.
next: u32,
/// Ports handed out or claimed by the caller in this run.
used: std.StaticBitSet(65_536) = .empty,

pub const Range = struct {
    first: u16,
    last: u16,

    fn len(self: Range) u32 {
        return @as(u32, self.last) - self.first + 1;
    }
};

pub fn init(range: Range, seed: u64) PortAllocator {
    var prng = std.Random.DefaultPrng.init(seed);
    return .{ .range = range, .next = prng.random().uintLessThan(u32, range.len()) };
}

/// Marks a port the user chose, so `take` never returns it, here or in another run.
pub fn reserve(self: *PortAllocator, port: u16) void {
    if (!self.used.isSet(port)) _ = claim(port);
    self.used.set(port);
}

/// Returns a port that is free now and was not returned before.
pub fn take(self: *PortAllocator) error{NoFreePort}!u16 {
    for (0..self.range.len()) |_| {
        const port: u16 = @intCast(self.range.first + self.next);
        self.next = (self.next + 1) % self.range.len();
        if (self.used.isSet(port)) continue;
        // The claim comes first: a run that ends gives up its claim last.
        if (!claim(port)) continue;
        self.used.set(port);
        if (!isFree(port)) continue;
        return port;
    }
    return error.NoFreePort;
}

/// Returns the ports to search on this machine.
pub fn systemRange() Range {
    const path = "/proc/sys/net/ipv4/ip_local_port_range";
    var buf: [64]u8 = undefined;
    const file = fs.cwd().openFile(path, .{}) catch return rangeOutside(null);
    defer file.close();
    const n = file.read(&buf) catch return rangeOutside(null);
    return rangeOutside(parseRange(buf[0..n]));
}

fn parseRange(text: []const u8) ?Range {
    var fields = std.mem.tokenizeAny(u8, text, " \t\r\n");
    const first = std.fmt.parseInt(u16, fields.next() orelse return null, 10) catch return null;
    const last = std.fmt.parseInt(u16, fields.next() orelse return null, 10) catch return null;
    if (first > last) return null;
    return .{ .first = first, .last = last };
}

/// Prefers the ports below the ephemeral range, then those above it. If neither
/// side has room, or the range is unknown, every port from `min_port` is used.
fn rangeOutside(ephemeral: ?Range) Range {
    const max_port = std.math.maxInt(u16);
    const all: Range = .{ .first = min_port, .last = max_port };
    const taken = ephemeral orelse return all;
    if (taken.first >= min_port + min_range_len) return .{ .first = min_port, .last = taken.first - 1 };
    if (max_port - taken.last >= min_range_len) return .{ .first = @max(min_port, taken.last + 1), .last = max_port };
    return all;
}

/// Returns false if a run on this machine has the port. The claim is an abstract
/// Unix socket, which the kernel removes when this process ends in any way, so
/// it stays open on purpose. Other systems than Linux have no such sockets, and
/// there every claim succeeds.
fn claim(port: u16) bool {
    if (comptime builtin.os.tag != .linux) return true;
    const fd = posix.socket(posix.AF.UNIX, posix.SOCK.DGRAM | posix.SOCK.CLOEXEC, 0) catch return true;
    var addr: std.posix.sockaddr.un = .{ .path = @splat(0) };
    // The zero byte at the start makes the name abstract.
    const name = std.fmt.bufPrint(addr.path[1..], "varuna-automation-port-{d}", .{port}) catch unreachable;
    const len: posix.socklen_t = @intCast(@offsetOf(std.posix.sockaddr.un, "path") + 1 + name.len);
    posix.bind(fd, @ptrCast(&addr), len) catch {
        posix.close(fd);
        return false;
    };
    return true;
}

pub fn isFree(port: u16) bool {
    return canBind(posix.SOCK.STREAM, port) and canBind(posix.SOCK.DGRAM, port);
}

/// Also tries loopback, because with SO_REUSEADDR BSD systems allow the wildcard
/// address next to a socket on a specific one.
fn canBind(socket_type: u32, port: u16) bool {
    return canBindTo(.{ 0, 0, 0, 0 }, socket_type, port) and canBindTo(.{ 127, 0, 0, 1 }, socket_type, port);
}

/// Sets SO_REUSEADDR for TCP only. There it accepts a port whose old connections
/// are in TIME_WAIT, as the daemon does. For UDP it would share a port in use.
fn canBindTo(ip: [4]u8, socket_type: u32, port: u16) bool {
    const fd = posix.socket(posix.AF.INET, socket_type | posix.SOCK.CLOEXEC, 0) catch return false;
    defer posix.close(fd);
    if (socket_type == posix.SOCK.STREAM) {
        const one: c_int = 1;
        posix.setsockopt(fd, posix.SOL.SOCKET, posix.SO.REUSEADDR, std.mem.asBytes(&one)) catch return false;
    }
    const addr = net.Address.initIp4(ip, port);
    posix.bind(fd, &addr.any, addr.getOsSockLen()) catch return false;
    return true;
}

const testing = std.testing;

/// For tests: holds a kernel-chosen loopback port, as an unrelated program would.
pub const HeldPort = struct {
    fd: posix.fd_t,
    port: u16,

    pub fn init(socket_type: u32) !HeldPort {
        const fd = try posix.socket(posix.AF.INET, socket_type | posix.SOCK.CLOEXEC, 0);
        errdefer posix.close(fd);
        var addr = net.Address.initIp4(.{ 127, 0, 0, 1 }, 0);
        try posix.bind(fd, &addr.any, addr.getOsSockLen());
        var len = addr.getOsSockLen();
        try posix.getsockname(fd, &addr.any, &len);
        return .{ .fd = fd, .port = addr.getPort() };
    }

    pub fn deinit(self: HeldPort) void {
        posix.close(self.fd);
    }
};

test "take skips ports held by another socket" {
    for ([_]u32{ posix.SOCK.STREAM, posix.SOCK.DGRAM }) |socket_type| {
        const held = try HeldPort.init(socket_type);
        defer held.deinit();
        var ports = PortAllocator.init(.{ .first = held.port, .last = held.port }, 0);
        try testing.expectError(error.NoFreePort, ports.take());
    }
}

test "two runs never get the same port" {
    if (comptime builtin.os.tag != .linux) return error.SkipZigTest;
    // The same seed, so that both start at the same port.
    var first = PortAllocator.init(systemRange(), 2);
    var second = PortAllocator.init(systemRange(), 2);
    var seen: std.StaticBitSet(65_536) = .empty;
    for (0..8) |_| {
        for ([_]*PortAllocator{ &first, &second }) |ports| {
            const port = try ports.take();
            try testing.expect(!seen.isSet(port));
            seen.set(port);
        }
    }
    // Nobody listens on the port yet, but it is spoken for.
    const port = try first.take();
    try testing.expect(isFree(port) and !claim(port));
}

test "take never repeats a port or returns a reserved one" {
    const range = systemRange();
    var ports = PortAllocator.init(range, 1);
    const reserved: u16 = @intCast(range.first + ports.next);
    ports.reserve(reserved);

    var seen: std.StaticBitSet(65_536) = .empty;
    for (0..64) |_| {
        const port = try ports.take();
        try testing.expect(port != reserved);
        try testing.expect(port >= range.first and port <= range.last);
        try testing.expect(!seen.isSet(port));
        seen.set(port);
    }
}

test "search range avoids the ephemeral range when there is room" {
    try testing.expectEqual(Range{ .first = 10_000, .last = 32_767 }, rangeOutside(parseRange("32768\t60999\n")));
    try testing.expectEqual(Range{ .first = 61_000, .last = 65_535 }, rangeOutside(parseRange("1024 60999")));
    try testing.expectEqual(Range{ .first = 10_000, .last = 65_535 }, rangeOutside(parseRange("1024 65535")));
    try testing.expectEqual(Range{ .first = 10_000, .last = 65_535 }, rangeOutside(parseRange("garbage")));
}
