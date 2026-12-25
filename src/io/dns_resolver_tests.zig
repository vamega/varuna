//! The threadpool and c-ares resolvers expose the same numeric and cache paths.
//! The cache itself tests eviction and TTL clamping in dns_custom/cache.zig.
const std = @import("std");
const testing = std.testing;
const net = @import("net_compat");
const Cache = @import("dns_custom/cache.zig").Cache;
const Clock = @import("../runtime/clock.zig").Clock;

pub fn numeric(comptime backend: type) !void {
    const a = testing.allocator;
    var resolver = try backend.DnsResolver.init(a, .{});
    defer resolver.deinit(a);

    for ([_][]const u8{ "127.0.0.1", "10.0.0.1", "::1" }) |host| {
        const expected = try net.Address.parseIp(host, 8080);
        try testing.expect(expected.eql(try resolver.resolve(a, host, 8080)));
        try testing.expect(expected.eql(try backend.resolveOnce(a, host, 8080)));
        try testing.expectEqual(0, resolver.cache.count());
    }
}

pub fn cache(comptime Resolver: type) !void {
    const a = testing.allocator;
    var resolver = try Resolver.init(a, .{});
    defer resolver.deinit(a);
    try testing.expectEqual(Cache.default_capacity, resolver.cache.capacity);

    const host = "cached.test";
    const first = net.Address.initIp4(.{ 1, 2, 3, 4 }, 80);
    const latest = net.Address.initIp4(.{ 5, 6, 7, 8 }, 80);
    resolver.cacheResult(a, host, first);
    resolver.cacheResult(a, host, latest);
    try testing.expectEqual(1, resolver.cache.count());
    const now = Clock.realClock().now();
    const entry = resolver.cache.get(host, now) orelse return error.MissingEntry;
    try testing.expect(entry.positive.address.eql(latest));
    try testing.expect(resolver.cache.get(host, entry.expiresAt()) == null);

    var expected = latest;
    expected.setPort(9999);
    try testing.expect(expected.eql(try resolver.resolve(a, host, 9999)));
    expected.setPort(443);
    switch (try resolver.resolveAsync(host, 443, -1)) {
        .resolved => |addr| try testing.expect(expected.eql(addr)),
        .pending => |job| {
            job.release();
            return error.ExpectedCacheHit;
        },
    }

    resolver.cacheResult(a, "other.test", first);
    resolver.invalidate(a, host);
    resolver.invalidate(a, host);
    try testing.expectEqual(1, resolver.cache.count());
    try testing.expect(resolver.cache.get(host, now) == null);
    resolver.clearAll(a);
    try testing.expectEqual(0, resolver.cache.count());
}
