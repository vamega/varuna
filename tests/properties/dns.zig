//! Drive the Linux resolver through disconnects, partial replies, service
//! recovery and VPN replacement. No test contacts the host resolver.
const std = @import("std");
const net = @import("net_compat");
const posix = @import("posix_compat");
const varuna = @import("varuna");
const hegel = @import("hegel");
const gen = hegel.gen;
const harness = @import("harness.zig");
const dns = varuna.io.dns;
const ifc = varuna.io.io_interface;
const SimIO = varuna.io.sim_io.SimIO;
const Resolver = dns.cares_async.ResolverOf(SimIO);
const Files = dns.files.FilesOf(SimIO);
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

test "DNS reload rejects old replies when systemd-resolved returns" {
    if (!dns.uses_cares) return error.SkipZigTest;
    try harness.checkSlow(@src(), struct {
        fn property(tc: *hegel.TestCase) !void {
            const seed = try tc.draw(gen.integers(u32, .{}));
            const reverse = try tc.draw(gen.booleans());
            const immediate = try tc.draw(gen.booleans());
            const delay = try tc.draw(gen.integers(u32, .{ .min = 1, .max = 99 }));
            // Neither, one or both of the A and AAAA replies have made
            // it into c-ares when the new configuration is published.
            for (0..3) |early| {
                try harness.call(tc, 1024 * 1024, reload, .{ seed, reverse, immediate, delay, early });
            }
        }
    }.property);
}

fn reload(a: std.mem.Allocator, seed: u32, reverse: bool, immediate: bool, delay: u32, early: usize) !void {
    var io = try SimIO.init(a, .{
        .seed = seed,
        .pending_capacity = 32,
        .socket_capacity = 8,
        .recv_queue_capacity_bytes = 4096,
        .hostility = .{ .inline_callback = if (immediate) 1 else 0 },
    });
    defer io.deinit();
    defer io.checkAllReturned();
    var files = try Files.init(a, &io);
    defer files.deinit();
    try publish(&io, &files, "nameserver 192.0.2.53\n");
    const fd = try serverOp(&io, "socket", .{ .domain = posix.AF.INET, .sock_type = posix.SOCK.DGRAM, .protocol = 0 });
    defer io.closeSocket(fd);
    try serverOp(&io, "bind", .{ .fd = fd, .addr = .initIp4(.{ 192, 0, 2, 53 }, 0) });
    // resolv.conf gives the IP. Only the test server's port is ephemeral.
    files.snapshot.settings.servers.servers[0].setPort(io.localAddress(fd).?.getPort());
    try io.setPathBytes("/sys/class/net/vpn0/ifindex", "3\n");
    try io.setPathBytes("/sys/class/net/vpn0/operstate", "up\n");
    var source = try varuna.io.bound_socket.Source.init("vpn0", null);
    var resolver = try Resolver.init(a, &io, .{ .source = &source });
    const drain = resolver.holdForDrain();
    defer {
        resolver.deinit(a);
        drain.wait();
    }
    resolver.configure(&files.snapshot, .auto, dns.varlink.endpoint);

    // With Varlink down, prove the old server's answers work and leave a
    // live entry to invalidate. The file watcher polls once a second.
    var warm: Outcome = .{};
    _ = try resolver.resolveAsync("cached.test", 443, &warm, Outcome.done);
    for (0..2) |_| {
        const response = try Response.receive(&io, fd);
        try response.send(&io, fd);
    }
    resolver.tick();
    try expectOld(warm.result);
    try std.testing.expectEqual(1, resolver.state.cache.count());
    try io.advance(std.time.ns_per_s);

    var outcome: Outcome = .{};
    const lookup = try resolver.resolveAsync("private.test", 443, &outcome, Outcome.done);
    const job = lookup.pending;
    var responses = [2]Response{ try .receive(&io, fd), try .receive(&io, fd) };
    if (reverse) std.mem.swap(Response, &responses[0], &responses[1]);
    try std.testing.expectEqual(.vpn, io.open_fds.get(resolver.state.sockets.?.fd).?.device);
    for (responses[0..early]) |*response| try response.send(&io, fd);
    // Hold a successful receive completion across cancellation. With both
    // replies delivered, the old result is queued for the next resolver tick.
    if (early < responses.len) {
        io.config.faults.recv_latency_ns = delay * std.time.ns_per_ms;
        try responses[early].send(&io, fd);
        io.config.faults.recv_latency_ns = 0;
        try std.testing.expect(job.cares_pending and job.result == null);
    } else try expectOld(job.result);

    const initial = resolver.state.next_socket_id;
    const pair = try io.createSocketpair();
    defer io.closeSocket(pair[1]);
    try io.enqueueSocketResult(pair[0]);
    try publish(&io, &files, "nameserver 198.51.100.53\n");
    // Vary whether the old receive or the next resolver tick sees the
    // published change first. Neither may publish an old answer.
    try io.advance(50 * std.time.ns_per_ms);
    resolver.tick();
    if (outcome.result != null) return error.AnswerBeforeVarlink;
    try std.testing.expectEqual(0, resolver.state.cache.count());
    // The last datagram may arrive during the retry or after delivery.
    if (early == 0 and delay <= 50) try responses[1].send(&io, fd);
    try io.advance(50 * std.time.ns_per_ms);
    for (0..100) |_| {
        resolver.tick();
        if (outcome.result != null) return error.AnswerBeforeVarlink;
        if (job.varlink) |req| if (req.phase == .recv) {
            try std.testing.expectEqual(3, req.index);
            try io.pushSocketRecvBytes(pair[0], reply);
            break;
        };
        try io.advance(std.time.ns_per_ms);
    } else return error.NoVarlinkRetry;
    try io.advance(std.time.ns_per_ms);
    resolver.tick();
    const answer = outcome.result orelse return error.MissingAnswer;
    try std.testing.expect(answer == .resolved and answer.resolved.eql(.initIp4(.{ 192, 0, 2, 7 }, 443)));
    if (early == 0 and delay > 50) {
        try responses[1].send(&io, fd);
        resolver.tick();
    }
    try std.testing.expectEqual(initial, resolver.state.next_socket_id);
    try std.testing.expectEqual(0, resolver.state.cache.count());
}

fn publish(io: *SimIO, files: *Files, contents: []const u8) !void {
    try io.setPathBytes("/etc/resolv.conf", contents);
    const generation = files.snapshot.generation;
    for (0..32) |_| {
        files.tick(@intCast(io.now_ns / std.time.ns_per_ms));
        if (files.snapshot.ready and files.snapshot.generation != generation) return;
        try io.tick(1);
    }
    return error.NoConfigurationChange;
}

const old_ip = [4]u8{ 192, 0, 2, 99 };

fn expectOld(result: ?dns.cares_async.ResolveResult) !void {
    const answer = result orelse return error.MissingOldAnswer;
    try std.testing.expect(answer == .resolved and answer.resolved.eql(.initIp4(old_ip, 443)));
}

/// Retain each question's transaction ID and return address until the
/// chosen delivery point, even after the client's UDP socket has closed.
const Response = struct {
    to: net.Address,
    buf: [512]u8,
    len: usize,

    fn receive(io: *SimIO, fd: posix.fd_t) !Response {
        var self: Response = undefined;
        var buf: [512]u8 = undefined;
        var iov = [_]posix.iovec{.{ .base = &buf, .len = buf.len }};
        var msg = std.mem.zeroes(posix.msghdr);
        msg.name = @ptrCast(&self.to);
        msg.namelen = @sizeOf(net.Address);
        msg.iov = &iov;
        msg.iovlen = 1;
        const n = try serverOp(io, "recvmsg", .{ .fd = fd, .msg = &msg });
        self.len = (try varuna.sim.dns.answer(&self.buf, buf[0..n], .{ .address = old_ip })).len;
        return self;
    }

    fn send(self: *const Response, io: *SimIO, fd: posix.fd_t) !void {
        const iov = [_]posix.iovec_const{.{ .base = &self.buf, .len = self.len }};
        var msg = std.mem.zeroes(posix.msghdr_const);
        msg.name = @ptrCast(&self.to);
        msg.namelen = self.to.getOsSockLen();
        msg.iov = &iov;
        msg.iovlen = 1;
        const n = try serverOp(io, "sendmsg", .{ .fd = fd, .msg = &msg });
        try std.testing.expectEqual(self.len, n);
    }
};

/// Pump IO without publishing the resolver's completed jobs to callers.
fn serverOp(io: *SimIO, comptime op: []const u8, args: @FieldType(ifc.Operation, op)) @FieldType(ifc.Result, op) {
    const Wait = struct {
        result: ?ifc.Result = null,
        fn done(ctx: ?*anyopaque, _: *ifc.Completion, result: ifc.Result) ifc.CallbackAction {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.result = result;
            return .disarm;
        }
    };
    var wait = Wait{};
    var c: ifc.Completion = .{};
    try @field(SimIO, op)(io, args, &c, &wait, Wait.done);
    for (0..32) |_| {
        try io.tick(1);
        if (wait.result) |result| return @field(result, op);
    }
    @panic("simulated DNS server did not complete its operation");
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
