//! DNS resolution for the Varuna daemon.
//!
//! On Linux the daemon prefers systemd-resolved over Varlink, falling back
//! to c-ares on the shared event loop. Other targets default to getaddrinfo
//! on background threads. Both executors use the same startup policy.
//!
//! Standalone callers also have a thread-safe DnsResolver and resolveOnce.

const std = @import("std");
const build_options = @import("build_options");
const net = @import("net_compat");
const bound_socket = @import("bound_socket.zig");
const StatusLog = @import("../runtime/status_log.zig");

/// Active DNS backend selected by `-Ddns=...`. Exposed so focused tests can
/// compile-time skip backend-specific assertions without importing the private
/// build-options module directly.
pub const backend_tag = build_options.dns_backend;
pub const uses_cares = backend_tag == .linux;
pub const Mode = enum { auto, c_ares, varlink };
pub const default_mode: Mode = if (build_options.default_cares) .c_ares else .auto;
pub const varlink = @import("dns_varlink.zig");

/// The resolver that is actually answering hostname lookups.
pub const Backend = enum { varlink, c_ares, threadpool };

/// Which resolver is in use. In automatic mode the Linux build probes Varlink
/// unless a source address requires c-ares, and falls back to c-ares while
/// systemd-resolved is unavailable.
pub fn backendFor(mode: Mode, source: ?*const bound_socket.Source, varlink_failed: bool) Backend {
    return switch (backend_tag) {
        .threadpool => .threadpool,
        .linux => switch (mode) {
            .varlink => .varlink,
            .c_ares => .c_ares,
            .auto => blk: {
                if (varlink_failed) break :blk .c_ares;
                if (source) |from| if (from.address != null) break :blk .c_ares;
                break :blk .varlink;
            },
        },
    };
}

/// Whether lookups of this resolver obey network.bind_device and
/// network.bind_address. Nothing needs binding when no source is configured.
pub fn bindingEnforced(resolver: Backend, source: ?*const bound_socket.Source) bool {
    const from = source orelse return true;
    return switch (resolver) {
        .threadpool => !from.isSet(),
        .varlink => from.address == null,
        .c_ares => true,
    };
}

/// Linux getaddrinfo owns its sockets. Never submit a bound device's
/// hostname to it, even before the next periodic interface health check.
pub fn blocksSystemLookup(source: ?*const bound_socket.Source) bool {
    return @import("builtin").os.tag == .linux and source != null and source.?.device != null;
}

fn needsBindingWarning(resolver: @TypeOf(backend_tag), source: *const bound_socket.Source) bool {
    return resolver == .threadpool and source.isSet();
}

/// Called on bound startup and after a successful interface change.
pub fn reportBinding(source: *const bound_socket.Source, history: *StatusLog, now: i64) void {
    const log = @import("logging").scoped(.dns);
    if (needsBindingWarning(backend_tag, source)) {
        const message = if (blocksSystemLookup(source))
            history.add(now, .warning, "Varuna disabled system DNS for {f}. This build cannot bind getaddrinfo. Use the Linux default (-Ddns=linux) for hostname lookups.", .{source.*})
        else
            history.add(now, .warning, "Varuna cannot apply {f} to system DNS. Hostname lookups may go outside your VPN. " ++
                "To bind DNS, build with -Ddns=linux and use a DNS server reachable through the selected network.", .{source.*});
        log.warn(message, .{});
    } else if (backend_tag == .threadpool) {
        const message = history.add(now, .info, "Torrent network binding removed. The system DNS binding warning no longer applies.", .{});
        log.info(message, .{});
    }
}

pub const ResolveResult = union(enum) {
    resolved: net.Address,
    nx_domain,
    failed: anyerror,
};

pub const files = @import("dns_files.zig");
pub const cares_async = if (uses_cares) @import("dns_cares_async.zig") else struct {};

/// Both daemon executors use the same resolver and job types.
pub fn ExecutorResolverOf(comptime IO: type) type {
    return switch (backend_tag) {
        .threadpool => DnsResolver,
        .linux => cares_async.ResolverOf(IO),
    };
}

pub fn initExecutorResolver(comptime IO: type, allocator: std.mem.Allocator, io: *IO, config: anytype) !ExecutorResolverOf(IO) {
    const Resolver = ExecutorResolverOf(IO);
    return switch (backend_tag) {
        .threadpool => Resolver.init(allocator, .{ .source = config.source }),
        .linux => Resolver.init(allocator, io, .{ .servers = config.dns_servers, .source = config.source }),
    };
}

/// Simulations seed answers without making requests to the host's resolver.
pub fn executorCacheForTest(resolver: anytype) *@import("dns_cache.zig").Cache {
    if (uses_cares) return &resolver.state.cache;
    return &resolver.cache;
}

const backend = switch (build_options.dns_backend) {
    .linux => @import("dns_cares.zig"),
    .threadpool => @import("dns_threadpool.zig"),
};

/// Thread-safe DNS resolver with TTL-based caching.
///
/// The underlying implementation is selected at build time:
/// - threadpool: `getaddrinfo` on a background thread
/// - linux: standalone c-ares with an epoll wait, separate from the daemon adapter
///
/// Both backends have identical semantics:
/// - Numeric IPs (IPv4/IPv6) are parsed inline with no syscall
/// - Hostnames are cached with bounded TTLs, up to 64 entries
/// - Cache misses trigger resolution with a 5-second timeout
/// - Thread-safe via mutex-protected cache
pub const DnsResolver = backend.DnsResolver;

/// Resolve a hostname without caching. Numeric IPs are parsed inline;
/// hostnames go through the configured backend with a 5-second timeout.
///
/// Use this for one-off callers that don't need caching (e.g., UDP
/// tracker connections that happen infrequently). For repeated lookups,
/// prefer DnsResolver.resolve().
pub const resolveOnce = backend.resolveOnce;

/// Per-resolver init configuration. Plumbed explicitly through every
/// caller that constructs a `DnsResolver` (HttpExecutor
/// / UdpTrackerExecutor → SessionManager → main).
///
/// **`source`**: `network.bind_device` and `network.bind_address`. The Linux
/// resolver binds its DNS sockets to it. The threadpool backend
/// cannot apply the binding because `getaddrinfo` makes its own sockets. All of them
/// prefer addresses of the family that `source` can reach. Borrowed.
///
/// **`ttl_bounds`**: floor/cap applied to authoritative DNS TTLs (c-ares
/// only — the threadpool backend uses `cap_s` as a fixed lifetime since
/// `getaddrinfo` doesn't expose TTL).
pub const Config = struct {
    source: ?*bound_socket.Source = null,
    ttl_bounds: TtlBounds = TtlBounds.default,
};

/// Which of the addresses of a name to use.
pub fn choose(source: ?*const bound_socket.Source, addresses: []const net.Address) ?net.Address {
    if (addresses.len == 0) return null;
    if (source) |from| for (addresses) |address| {
        if (from.mayReach(address)) return address;
    };
    // If this one cannot be reached, the attempt says why.
    return addresses[0];
}

/// Cache TTL bounds applied to every backend.
///
/// Backends that can extract the authoritative DNS TTL from the response
/// (currently c-ares via `ai_ttl`) clamp the answer's TTL into
/// `[cache_min_ttl_s, cache_max_ttl_s]`. Backends that cannot
/// (`getaddrinfo` via the threadpool) use `cache_max_ttl_s` as a fixed
/// cache lifetime.
pub const TtlBounds = struct {
    /// Floor (seconds). Bounds the case where an authoritative server
    /// returns TTL=0 or a very low TTL during e.g. an infrastructure
    /// migration; without this floor the cache would be defeated.
    floor_s: u32 = 30,
    /// Cap (seconds). Bounds the worst-case stale-IP window. Matches
    /// the upper end of typical tracker announce intervals (30-60 min)
    /// so a steady-state announce can hit the cache once per cycle and
    /// re-resolve once the tracker's authoritative TTL allows.
    cap_s: u32 = 60 * 60,

    /// Default bounds: floor 30 s, cap 1 h. Tuned for tracker hostnames.
    pub const default: TtlBounds = .{};

    /// Clamp an authoritative TTL into the [floor, cap] window.
    pub fn clamp(self: TtlBounds, answer_ttl_s: u32) u32 {
        return std.math.clamp(answer_ttl_s, self.floor_s, self.cap_s);
    }
};

/// Classify a connect-failure error to decide whether the cached DNS
/// answer for the destination host should be invalidated.
///
/// Rationale: the goal is to invalidate only on errors that suggest the
/// resolved IP itself is wrong (host has migrated, infrastructure moved,
/// the DNS answer is stale). Errors that mean "the IP is fine but
/// something else went wrong" (HTTP parse error, TLS handshake failure,
/// 4xx tracker response, our own submit-side bug) must NOT invalidate
/// the cache, or a single misbehaving tracker would cause us to thrash
/// DNS on every announce.
///
/// Invalidate on:
///   - error.ConnectionRefused      — peer rejected SYN; nothing live
///                                    listens at that address
///   - error.ConnectionTimedOut     — no SYN-ACK within deadline; covers
///                                    both kernel ETIMEDOUT and the
///                                    io_uring `link_timeout` case
///   - error.NetworkUnreachable     — no route to that address family /
///                                    network
///   - error.HostUnreachable        — ICMP host unreachable
///
/// Do NOT invalidate on:
///   - error.ConnectionResetByPeer  — connection was established, then
///                                    reset by the peer mid-stream; the
///                                    IP is reachable
///   - error.BrokenPipe             — same: established connection
///   - error.ConnectionAborted      — local-side abort, not a routing
///                                    or address problem
///   - error.OperationCanceled      — varuna initiated the cancel; tells
///                                    us nothing about the IP
///   - error.SubmitFailed/SocketCreateFailed — local-side resource
///                                    failure, not an IP problem
///   - error.RequestTimedOut        — overall request budget hit;
///                                    distinct from connect-level
///                                    ConnectionTimedOut and could fire
///                                    after a successful connect
///   - error.HttpProtocolError, parse errors, 4xx/5xx tracker responses
///     — by definition the IP was reachable enough to talk back
pub fn shouldInvalidateOnConnectError(err: anyerror) bool {
    return switch (err) {
        error.ConnectionRefused,
        error.ConnectionTimedOut,
        error.NetworkUnreachable,
        error.HostUnreachable,
        => true,
        else => false,
    };
}

// Re-export tests from the active backend so `zig build test` picks them up.
comptime {
    _ = backend;
}

// ── Cross-backend interface tests ────────────────────────
// These tests verify the public API contract regardless of backend.

test "runtime DNS backend helpers describe binding enforcement" {
    const Source = bound_socket.Source;
    const both = try Source.init("wg0", "10.8.0.2");
    const device_only = try Source.init("wg0", null);
    try std.testing.expect(bindingEnforced(.threadpool, null));
    try std.testing.expect(bindingEnforced(.c_ares, null));
    try std.testing.expect(!bindingEnforced(.threadpool, &both));
    try std.testing.expect(!bindingEnforced(.threadpool, &device_only));
    try std.testing.expect(bindingEnforced(.c_ares, &both));
    try std.testing.expect(!bindingEnforced(.varlink, &both));
    try std.testing.expect(bindingEnforced(.varlink, &device_only));
    try std.testing.expectEqual(Backend.varlink, backendFor(.varlink, &both, true));
    try std.testing.expectEqual(Backend.c_ares, backendFor(.c_ares, &device_only, false));
    if (comptime backend_tag == .linux) {
        try std.testing.expectEqual(Backend.c_ares, backendFor(.auto, &both, false));
        try std.testing.expectEqual(Backend.c_ares, backendFor(.auto, &device_only, true));
        try std.testing.expectEqual(Backend.varlink, backendFor(.auto, &device_only, false));
    }
}

test "system DNS warns only for a torrent interface or source address" {
    const Source = bound_socket.Source;
    try std.testing.expect(!needsBindingWarning(.threadpool, &.{}));
    for ([_]Source{
        try Source.init("lo", null),
        try Source.init(null, "127.0.0.1"),
        try Source.init("lo", "::1"),
    }) |source| {
        try std.testing.expect(needsBindingWarning(.threadpool, &source));
        try std.testing.expect(!needsBindingWarning(.linux, &source));
    }
}

test "DnsResolver resolves numeric ipv4 without caching" {
    var resolver = try DnsResolver.init(std.testing.allocator, .{});
    defer resolver.deinit(std.testing.allocator);

    const addr = try resolver.resolve(std.testing.allocator, "127.0.0.1", 8080);
    try std.testing.expectEqual(@as(u16, 8080), addr.getPort());
}

test "DnsResolver resolves numeric ipv6 without caching" {
    var resolver = try DnsResolver.init(std.testing.allocator, .{});
    defer resolver.deinit(std.testing.allocator);

    const addr = try resolver.resolve(std.testing.allocator, "::1", 9090);
    try std.testing.expectEqual(@as(u16, 9090), addr.getPort());
}

test "choose prefers an address that the bind address can reach" {
    const v4 = try net.Address.parseIp4("192.0.2.1", 80);
    const v6 = try net.Address.parseIp6("2001:db8::1", 80);
    const from_v4: bound_socket.Source = try .init(null, "127.0.0.2");
    const from_v6: bound_socket.Source = try .init(null, "::1");
    try std.testing.expect(choose(&from_v4, &.{ v6, v4 }).?.eql(v4));
    try std.testing.expect(choose(&from_v6, &.{ v4, v6 }).?.eql(v6));
    try std.testing.expect(choose(&from_v4, &.{v6}).?.eql(v6));
    try std.testing.expect(choose(null, &.{ v6, v4 }).?.eql(v6));
    try std.testing.expect(choose(null, &.{}) == null);
}

test "resolveOnce parses numeric addresses" {
    const addr4 = try resolveOnce(std.testing.allocator, "10.0.0.1", 6881);
    try std.testing.expectEqual(@as(u16, 6881), addr4.getPort());

    const addr6 = try resolveOnce(std.testing.allocator, "::1", 6881);
    try std.testing.expectEqual(@as(u16, 6881), addr6.getPort());
}

test "shouldInvalidateOnConnectError invalidates on routing/refusal errors" {
    try std.testing.expect(shouldInvalidateOnConnectError(error.ConnectionRefused));
    try std.testing.expect(shouldInvalidateOnConnectError(error.ConnectionTimedOut));
    try std.testing.expect(shouldInvalidateOnConnectError(error.NetworkUnreachable));
    try std.testing.expect(shouldInvalidateOnConnectError(error.HostUnreachable));
}

test "shouldInvalidateOnConnectError preserves cache on non-routing errors" {
    try std.testing.expect(!shouldInvalidateOnConnectError(error.ConnectionResetByPeer));
    try std.testing.expect(!shouldInvalidateOnConnectError(error.BrokenPipe));
    try std.testing.expect(!shouldInvalidateOnConnectError(error.ConnectionAborted));
    try std.testing.expect(!shouldInvalidateOnConnectError(error.OperationCanceled));
    try std.testing.expect(!shouldInvalidateOnConnectError(error.SubmitFailed));
    try std.testing.expect(!shouldInvalidateOnConnectError(error.SocketCreateFailed));
    try std.testing.expect(!shouldInvalidateOnConnectError(error.RequestTimedOut));
    try std.testing.expect(!shouldInvalidateOnConnectError(error.OutOfMemory));
}

test "TtlBounds.clamp floors low TTLs and caps high TTLs" {
    const bounds = TtlBounds.default;

    // TTL=0 (e.g. authoritative migration in progress) clamps to floor
    try std.testing.expectEqual(@as(u32, 30), bounds.clamp(0));
    try std.testing.expectEqual(@as(u32, 30), bounds.clamp(15));
    // Boundary
    try std.testing.expectEqual(@as(u32, 30), bounds.clamp(30));
    try std.testing.expectEqual(@as(u32, 60), bounds.clamp(60));
    // Within range passes through
    try std.testing.expectEqual(@as(u32, 600), bounds.clamp(600));
    try std.testing.expectEqual(@as(u32, 1800), bounds.clamp(1800));
    // Boundary at cap
    try std.testing.expectEqual(@as(u32, 3600), bounds.clamp(3600));
    // Above cap clamps down
    try std.testing.expectEqual(@as(u32, 3600), bounds.clamp(86400));
    try std.testing.expectEqual(@as(u32, 3600), bounds.clamp(std.math.maxInt(u32)));
}

test "TtlBounds.clamp honors custom floor/cap" {
    const tight: TtlBounds = .{ .floor_s = 60, .cap_s = 120 };
    try std.testing.expectEqual(@as(u32, 60), tight.clamp(0));
    try std.testing.expectEqual(@as(u32, 60), tight.clamp(30));
    try std.testing.expectEqual(@as(u32, 90), tight.clamp(90));
    try std.testing.expectEqual(@as(u32, 120), tight.clamp(120));
    try std.testing.expectEqual(@as(u32, 120), tight.clamp(3600));
}
