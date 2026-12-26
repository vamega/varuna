//! Where the WebAPI listens: `daemon.api_bind` and `daemon.api_device`.
//! See docs/bind-settings.md.

const std = @import("std");
const printReport = @import("logging").report;
const builtin = @import("builtin");
const net = @import("net_compat");
const posix = @import("posix_compat");
const address_mod = @import("../net/address.zig");
const Source = @import("../io/bound_socket.zig").Source;

/// One listening socket.
pub const Place = struct {
    address: net.Address,
    /// Only connections that come in here. Borrowed.
    device: ?[]const u8 = null,
    /// The user named only the interface. Without IPv6 on this machine, the
    /// place for IPv6 is not missed.
    is_implied: bool = false,

    /// Whether only this machine can connect.
    pub fn isLocal(self: *const Place) bool {
        return self.address.any.family == posix.AF.UNIX or address_mod.isLoopback(&self.address) or (self.device != null and isLoopbackDevice(self.device.?));
    }

    pub fn format(self: Place, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        try writer.print("http://{f}", .{self.address});
        if (self.device) |device| try writer.print(" on {s}", .{device});
    }
};

const default_address = "127.0.0.1";

/// The places that fulfil both settings. If there can be none for a part of a
/// setting, `problem` says why, for the user.
pub fn resolve(
    arena: std.mem.Allocator,
    addresses: ?[]const []const u8,
    devices: ?[]const []const u8,
    port: u16,
    problem: *[]const u8,
) error{ InvalidApiPlace, OutOfMemory }![]Place {
    const Refusal = struct {
        fn refuse(a: std.mem.Allocator, out: *[]const u8, comptime fmt: []const u8, args: anytype) error{ InvalidApiPlace, OutOfMemory } {
            out.* = try std.fmt.allocPrint(a, fmt, args);
            return error.InvalidApiPlace;
        }
    };
    const refuse = Refusal.refuse;

    if (addresses != null and addresses.?.len == 0) return refuse(arena, problem, "daemon.api_bind is an empty list", .{});
    if (devices != null and devices.?.len == 0) return refuse(arena, problem, "daemon.api_device is an empty list", .{});
    if (devices) |names| for (names) |name| {
        if (!isDeviceName(name)) return refuse(arena, problem, "daemon.api_device: \"{s}\" is not the name of an interface", .{name});
    };

    var places: std.ArrayList(Place) = .empty;
    const texts = addresses orelse {
        const names = devices orelse {
            try add(arena, &places, .{ .address = net.Address.parseIp4(default_address, port) catch unreachable });
            return places.items;
        };
        for (names) |name| {
            try add(arena, &places, .{ .address = .initIp4(@splat(0), port), .device = name });
            try add(arena, &places, .{ .address = .initIp6(@splat(0), port, 0, 0), .device = name, .is_implied = true });
        }
        return places.items;
    };

    for (texts) |text| {
        if (std.mem.indexOfScalar(u8, text, '%') != null)
            return refuse(arena, problem, "daemon.api_bind: write \"{s}\" without the interface, and the interface in daemon.api_device", .{text});
        const source = Source.init(null, text) catch return refuse(arena, problem, "daemon.api_bind: \"{s}\" is not an IP address", .{text});
        var address = source.address.?;
        address.setPort(port);
        const names = devices orelse {
            if (isLinkLocal(address)) return refuse(arena, problem, "daemon.api_bind: {s} also needs daemon.api_device", .{text});
            try add(arena, &places, .{ .address = address });
            continue;
        };
        const before = places.items.len;
        for (names) |name| {
            // Packets for these addresses never come from another interface.
            if (address_mod.isLoopback(&address) and !isLoopbackDevice(name)) continue;
            try places.append(arena, .{ .address = address, .device = name });
        }
        if (places.items.len == before)
            return refuse(arena, problem, "daemon.api_bind: {s} is only reached over the loopback interface, which is not in daemon.api_device", .{text});
    }
    if (devices) |names| for (names) |name| {
        for (places.items) |place| {
            if (std.mem.eql(u8, place.device.?, name)) break;
        } else return refuse(arena, problem, "daemon.api_device: no address of daemon.api_bind can be reached over {s}", .{name});
    };

    var distinct: std.ArrayList(Place) = .empty;
    // Two sockets cannot share an address, and `0.0.0.0` has all of IPv4.
    for ([_]bool{ true, false }) |all| for (places.items) |place| {
        if (address_mod.isUnspecified(&place.address) == all) try add(arena, &distinct, place);
    };
    return distinct.items;
}

/// Unless another place has these connections already.
fn add(arena: std.mem.Allocator, places: *std.ArrayList(Place), place: Place) !void {
    for (places.items) |other| {
        if (other.address.any.family != place.address.any.family) continue;
        if (!std.mem.eql(u8, other.device orelse "", place.device orelse "")) continue;
        if (address_mod.isUnspecified(&other.address) or other.address.eql(place.address)) return;
    }
    try places.append(arena, place);
}

/// The rules of the Linux kernel.
fn isDeviceName(name: []const u8) bool {
    if (name.len == 0 or name.len >= 16) return false;
    if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return false;
    for (name) |c| if (c == '/' or c == ':' or std.ascii.isWhitespace(c) or c == 0) return false;
    return true;
}

fn isLoopbackDevice(name: []const u8) bool {
    if (builtin.os.tag == .linux) return std.mem.eql(u8, name, "lo");
    return std.mem.startsWith(u8, name, "lo");
}

fn isLinkLocal(address: net.Address) bool {
    if (address.any.family != posix.AF.INET6) return false;
    const bytes = address.in6.sa.addr;
    return bytes[0] == 0xfe and bytes[1] & 0xc0 == 0x80;
}

/// Before `daemon.api_device`, `network.bind_device` also held for the WebAPI.
/// Whether somebody who relied on that now offers it to all networks.
pub fn isWiderThanBefore(places: []const Place, torrent_device: ?[]const u8) bool {
    if (torrent_device == null) return false;
    for (places) |*place| if (place.device == null and address_mod.isUnspecified(&place.address)) return true;
    return false;
}

const testing = std.testing;

fn expectPlaces(wanted: []const []const u8, addresses: ?[]const []const u8, devices: ?[]const []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var problem: []const u8 = "";
    errdefer printReport("{s}\n", .{problem});
    const places = try resolve(arena.allocator(), addresses, devices, 80, &problem);
    errdefer for (places) |place| printReport("{f}\n", .{place});
    try testing.expectEqual(wanted.len, places.len);
    for (wanted, places) |text, place| try testing.expectEqualStrings(text, try std.fmt.allocPrint(arena.allocator(), "{f}", .{place}));
}

test "the WebAPI listens where both settings allow it" {
    try expectPlaces(&.{"http://127.0.0.1:80"}, null, null);
    try expectPlaces(&.{ "http://127.0.0.1:80", "http://[::1]:80" }, &.{ "127.0.0.1", "::1" }, null);
    // The default address does not hold for an interface.
    try expectPlaces(&.{ "http://0.0.0.0:80 on wg0", "http://[::]:80 on wg0" }, null, &.{"wg0"});
    try expectPlaces(
        &.{ "http://0.0.0.0:80 on lo", "http://[::]:80 on lo", "http://0.0.0.0:80 on eth1", "http://[::]:80 on eth1" },
        null,
        &.{ "lo", "eth1", "lo" },
    );
    // Not 127.0.0.1 on eth1. The other one may belong to either interface.
    try expectPlaces(
        &.{ "http://127.0.0.1:80 on lo", "http://10.0.0.1:80 on lo", "http://10.0.0.1:80 on eth1" },
        &.{ "127.0.0.1", "10.0.0.1" },
        &.{ "lo", "eth1" },
    );
    try expectPlaces(&.{"http://[fe80::1]:80 on eth1"}, &.{"fe80::1"}, &.{"eth1"});
    // `::` is not a way to say 0.0.0.0.
    try expectPlaces(&.{"http://[::]:80"}, &.{"::"}, null);
    try expectPlaces(&.{ "http://0.0.0.0:80", "http://[::1]:80" }, &.{ "127.0.0.1", "::1", "0.0.0.0", "::1" }, null);
}

test "settings that can never work are refused, and the reason says which" {
    const Case = struct { ?[]const []const u8, ?[]const []const u8, []const u8 };
    for ([_]Case{
        .{ &.{}, null, "api_bind is an empty list" },
        .{ null, &.{}, "api_device is an empty list" },
        .{ &.{ "127.0.0.1", "localhost" }, null, "\"localhost\" is not an IP address" },
        .{ &.{""}, null, "\"\" is not an IP address" },
        .{ &.{"::ffff:127.0.0.1"}, null, "is not an IP address" },
        .{ &.{"fe80::1%eth1"}, null, "in daemon.api_device" },
        .{ &.{"fe80::1"}, null, "also needs daemon.api_device" },
        .{ null, &.{""}, "not the name of an interface" },
        .{ null, &.{ "lo", "a/b" }, "\"a/b\" is not the name" },
        .{ null, &.{"sixteen-letters-"}, "not the name of an interface" },
        .{ &.{"127.0.0.1"}, &.{"wg0"}, "127.0.0.1 is only reached over the loopback" },
        .{ &.{ "10.0.0.1", "::1" }, &.{"eth1"}, "::1 is only reached over the loopback" },
        .{ &.{"127.0.0.1"}, &.{ "lo", "eth1" }, "can be reached over eth1" },
    }) |case| {
        const addresses, const devices, const reason = case;
        errdefer printReport("expected: {s}\n", .{reason});
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        var problem: []const u8 = "";
        try testing.expectError(error.InvalidApiPlace, resolve(arena.allocator(), addresses, devices, 80, &problem));
        errdefer printReport("got: {s}\n", .{problem});
        try testing.expect(std.mem.indexOf(u8, problem, reason) != null);
    }
}

test "the warnings are for the right settings" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const Case = struct { bind: ?[]const []const u8, device: ?[]const []const u8, remote: bool, wider: bool };
    for ([_]Case{
        .{ .bind = null, .device = null, .remote = false, .wider = false },
        .{ .bind = &.{ "127.0.0.2", "::1" }, .device = null, .remote = false, .wider = false },
        .{ .bind = null, .device = &.{"lo"}, .remote = false, .wider = false },
        .{ .bind = null, .device = &.{ "lo", "wg0" }, .remote = true, .wider = false },
        .{ .bind = &.{ "127.0.0.1", "10.0.0.1" }, .device = null, .remote = true, .wider = false },
        .{ .bind = &.{"0.0.0.0"}, .device = null, .remote = true, .wider = true },
        .{ .bind = &.{"::"}, .device = null, .remote = true, .wider = true },
        .{ .bind = &.{"0.0.0.0"}, .device = &.{"wg0"}, .remote = true, .wider = false },
    }) |case| {
        var problem: []const u8 = "";
        const places = try resolve(arena.allocator(), case.bind, case.device, 80, &problem);
        errdefer for (places) |place| printReport("{f}\n", .{place});
        var remote = false;
        for (places) |*place| remote = remote or !place.isLocal();
        try testing.expectEqual(case.remote, remote);
        try testing.expectEqual(case.wider, isWiderThanBefore(places, "wg0"));
        try testing.expect(!isWiderThanBefore(places, null));
    }
}
