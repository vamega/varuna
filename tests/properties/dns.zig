//! Drive the Linux resolver through disconnects, partial replies, service
//! recovery and VPN replacement. No test contacts the host resolver.
const std = @import("std");
const varuna = @import("varuna");
const hegel = @import("hegel");
const gen = hegel.gen;
const harness = @import("harness.zig");
const dns = varuna.io.dns;
const SimIO = varuna.io.sim_io.SimIO;
const Resolver = dns.cares_async.ResolverOf(SimIO);
const reply = "{\"parameters\":{\"addresses\":[{\"family\":2,\"address\":[192,0,2,7]}]}}\x00";

test "DNS fallback requires auto mode and a disconnect before the first reply byte" {
    if (!dns.uses_cares) return error.SkipZigTest;
    try harness.checkSlow(@src(), struct {
        fn property(tc: *hegel.TestCase) !void {
            const seed = try tc.draw(gen.integers(u32, .{}));
            const cut = try tc.draw(gen.integers(usize, .{ .min = 1, .max = reply.len - 1 }));
            const forced = try tc.draw(gen.booleans());
            const immediate = try tc.draw(gen.booleans());
            // Check the same schedule with no reply, a prefix, and a full
            // answer. A random sample alone can miss the two boundaries.
            for ([_]usize{ 0, cut, reply.len }) |n| {
                try harness.call(tc, 1024 * 1024, run, .{ seed, n, forced, immediate });
            }
        }
    }.property);
}

const Outcome = struct {
    result: ?dns.cares_async.ResolveResult = null,

    fn done(ctx: ?*anyopaque, job: *Resolver.ResolveJob, result: dns.cares_async.ResolveResult) void {
        const self: *Outcome = @ptrCast(@alignCast(ctx.?));
        if (self.result != null) @panic("duplicate callback");
        self.result = result;
        job.destroy();
    }
};

test "DNS recovery retries Varlink at five seconds or immediately on a new VPN" {
    if (!dns.uses_cares) return error.SkipZigTest;
    try harness.checkSlow(@src(), struct {
        fn property(tc: *hegel.TestCase) !void {
            const seed = try tc.draw(gen.integers(u32, .{}));
            const delay = try tc.draw(gen.integers(u32, .{ .max = 4999 }));
            const immediate = try tc.draw(gen.booleans());
            for ([_]bool{ false, true }) |replace| {
                try harness.call(tc, 1024 * 1024, recovery, .{ seed, delay, immediate, replace });
            }
        }
    }.property);
}

fn recovery(a: std.mem.Allocator, seed: u32, delay: u32, immediate: bool, replace: bool) !void {
    var io = try SimIO.init(a, .{
        .seed = seed,
        .pending_capacity = 32,
        .socket_capacity = 8,
        .recv_queue_capacity_bytes = 4096,
        .hostility = .{ .short_stream = 1, .datagram_loss = 1, .inline_callback = if (immediate) 1 else 0 },
    });
    defer io.deinit();
    try io.setPathBytes("/sys/class/net/vpn0/ifindex", "3\n");
    try io.setPathBytes("/sys/class/net/vpn0/operstate", "up\n");
    var source = try varuna.io.bound_socket.Source.init("vpn0", null);
    const files: dns.files.Snapshot = .{ .ready = true, .settings = dns.files.Settings.parse("nameserver 192.0.2.53\n") };
    var resolver = try Resolver.init(a, &io, .{ .source = &source, .total_timeout_ms = 10000 });
    const drain = resolver.holdForDrain();
    defer {
        resolver.deinit(a);
        drain.wait();
        io.checkAllReturned();
    }
    resolver.configure(&files, .auto, dns.varlink.endpoint);

    // No Unix listener. Hold the fallback open with packet loss so the
    // next lookup races an outstanding DNS request on the same resolver.
    var first: Outcome = .{};
    const start = resolver.state.next_socket_id;
    const missing = try resolver.resolveAsync("lost.test", 443, &first, Outcome.done);
    for (0..100) |_| {
        try io.advance(std.time.ns_per_ms);
        resolver.tick();
        if (resolver.state.next_socket_id != start) break;
    } else return error.NoFallback;
    const outage = io.now_ns;
    const socket = for (0..100) |_| {
        try io.advance(std.time.ns_per_ms);
        resolver.tick();
        if (first.result != null) return error.EarlyAnswer;
        const active = resolver.state.sockets orelse return error.NoSocket;
        if (active.phase == .ready) break active;
    } else return error.NoBoundFallback;
    try std.testing.expectEqual(.vpn, io.open_fds.get(socket.fd).?.device);
    try std.testing.expect(socket.remote.?.eql(.initIp4(.{ 192, 0, 2, 53 }, 53)));

    if (replace) {
        try io.advance((outage + @as(u64, delay) * std.time.ns_per_ms) -| io.now_ns);
        io.setVpnDown(true);
        source.generation += 1;
        resolver.sourceChanged();
        resolver.tick();
        try std.testing.expectEqual(error.NetworkInterfaceChanged, first.result.?.failed);
        try io.setPathBytes("/sys/class/net/vpn0/ifindex", "4\n");
        io.setVpnDown(false);
    } else {
        try io.advance(outage + 5000 * std.time.ns_per_ms - io.now_ns);
        resolver.tick();
    }
    try serve(&io, &resolver, reply.len, if (replace) 4 else 3, false);
    if (!replace) {
        try std.testing.expect(first.result == null);
        missing.pending.destroy();
    }
}

fn run(a: std.mem.Allocator, seed: u32, cut: usize, forced: bool, immediate: bool) !void {
    var io = try SimIO.init(a, .{
        .seed = seed,
        .pending_capacity = 32,
        .socket_capacity = 6,
        .recv_queue_capacity_bytes = 4096,
        .hostility = .{ .short_stream = 1, .orderly_close = 1, .inline_callback = if (immediate) 1 else 0 },
    });
    defer io.deinit();
    const files: dns.files.Snapshot = .{ .ready = true };
    var resolver = try Resolver.init(a, &io, .{});
    const drain = resolver.holdForDrain();
    defer {
        resolver.deinit(a);
        drain.wait();
        io.checkAllReturned();
    }
    resolver.configure(&files, if (forced) .varlink else .auto, dns.varlink.endpoint);
    try serve(&io, &resolver, cut, null, !forced and cut == 0);
}

/// Feed a reply only once the full request has left. A disconnect
/// before the first byte is the only one that may lead to fallback.
fn serve(io: *SimIO, resolver: *Resolver, cut: usize, index: ?u32, expect_fallback: bool) !void {
    const initial = resolver.state.next_socket_id;
    const pair = try io.createSocketpair();
    try io.enqueueSocketResult(pair[0]);
    var outcome = Outcome{};
    const lookup = try resolver.resolveAsync("private.test", 443, &outcome, Outcome.done);
    var sent = false;
    for (0..500) |_| {
        if (outcome.result != null or resolver.state.next_socket_id != initial) break;
        const job = lookup.pending;
        if (!sent and job.varlink != null and job.varlink.?.phase == .recv) {
            try std.testing.expectEqual(index, job.varlink.?.index);
            try io.pushSocketRecvBytes(pair[0], reply[0..cut]);
            io.closeSocket(pair[1]);
            sent = true;
        }
        try io.advance(std.time.ns_per_ms);
        resolver.tick();
    }
    try std.testing.expect(sent);
    const fallback = resolver.state.next_socket_id != initial;
    try std.testing.expectEqual(expect_fallback, fallback);
    if (fallback) {
        if (outcome.result == null) lookup.pending.destroy();
        return;
    }
    const answer = outcome.result orelse return error.MissingAnswer;
    if (cut == reply.len) {
        try std.testing.expect(answer == .resolved and answer.resolved.eql(.initIp4(.{ 192, 0, 2, 7 }, 443)));
    } else {
        try std.testing.expectEqual(if (cut == 0) error.VarlinkUnavailable else error.InvalidVarlinkReply, answer.failed);
    }
}
