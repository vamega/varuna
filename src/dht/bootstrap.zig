const std = @import("std");

/// Well-known bootstrap nodes for the public DHT network. The event loop
/// resolves and pings them when `DhtEngine.needsBootstrapNodes` says so.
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

test "bootstrap_nodes has expected entries" {
    try std.testing.expectEqual(@as(usize, 4), bootstrap_nodes.len);
    try std.testing.expectEqualStrings("router.bittorrent.com", bootstrap_nodes[0].host);
}
