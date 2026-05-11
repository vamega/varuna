const std = @import("std");
const node_id = @import("node_id.zig");
const NodeId = node_id.NodeId;
const NodeInfo = node_id.NodeInfo;

/// Well-known bootstrap nodes for the public DHT network.
pub const bootstrap_nodes = [_]BootstrapEntry{
    .{ .host = "router.bittorrent.com", .port = 6881 },
    .{ .host = "dht.transmissionbt.com", .port = 6881 },
    .{ .host = "router.utorrent.com", .port = 6881 },
    .{ .host = "dht.libtorrent.org", .port = 25401 },
};

pub const BootstrapEntry = struct {
    host: []const u8,
    port: u16,
};

/// Resolve bootstrap node hostnames to addresses.
/// DNS resolution is blocking, so this should be called before the
/// event loop starts or on a background thread.
/// Collects both IPv4 and IPv6 addresses (BEP 32 dual-stack DHT).
pub fn resolveBootstrapNodes(allocator: std.mem.Allocator) ![]@import("net_compat").Address {
    var addrs = std.ArrayList(@import("net_compat").Address).empty;
    errdefer addrs.deinit(allocator);

    for (bootstrap_nodes) |entry| {
        // Resolve hostname via DNS (blocking).
        const list = @import("net_compat").getAddressList(allocator, entry.host, entry.port) catch continue;
        defer list.deinit();

        // Collect the first IPv4 address and first IPv6 address found.
        var got_ipv4 = false;
        var got_ipv6 = false;
        for (list.addrs) |addr| {
            if (addr.any.family == @import("posix_compat").AF.INET and !got_ipv4) {
                addrs.append(allocator, addr) catch continue;
                got_ipv4 = true;
            } else if (addr.any.family == @import("posix_compat").AF.INET6 and !got_ipv6) {
                addrs.append(allocator, addr) catch continue;
                got_ipv6 = true;
            }
            if (got_ipv4 and got_ipv6) break;
        }
    }

    return addrs.toOwnedSlice(allocator);
}

/// Convert resolved addresses into NodeInfo structs with random IDs.
/// Bootstrap nodes have unknown IDs until they respond to our ping.
pub fn toNodeInfos(allocator: std.mem.Allocator, addrs: []const @import("net_compat").Address) ![]NodeInfo {
    const infos = try allocator.alloc(NodeInfo, addrs.len);
    for (addrs, 0..) |addr, i| {
        // Use zero ID -- we don't know their ID yet.
        // It will be learned from their ping response.
        infos[i] = .{
            .id = @as([20]u8, @splat(0)),
            .address = addr,
        };
    }
    return infos;
}

test "bootstrap_nodes has expected entries" {
    try std.testing.expectEqual(@as(usize, 4), bootstrap_nodes.len);
    try std.testing.expectEqualStrings("router.bittorrent.com", bootstrap_nodes[0].host);
}
