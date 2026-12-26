//! Cut the native reply at arbitrary byte boundaries and drive the real
//! resolver. A partial reply must never send the name to a DNS server.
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
    const pair = try io.createSocketpair();
    try io.enqueueSocketResult(pair[0]);
    var outcome = Outcome{};
    const lookup = try resolver.resolveAsync("private.test", 443, &outcome, Outcome.done);
    var sent = false;
    const initial = resolver.state.next_socket_id;
    for (0..500) |_| {
        const job = lookup.pending;
        if (!sent and job.varlink != null and job.varlink.?.phase == .recv) {
            try io.pushSocketRecvBytes(pair[0], reply[0..cut]);
            io.closeSocket(pair[1]);
            sent = true;
        }
        try io.advance(std.time.ns_per_ms);
        resolver.tick();
        if (outcome.result != null or resolver.state.next_socket_id != initial) break;
    }
    try std.testing.expect(sent);
    const fallback = resolver.state.next_socket_id != initial;
    try std.testing.expectEqual(!forced and cut == 0, fallback);
    if (fallback) return;
    const answer = outcome.result orelse return error.MissingAnswer;
    if (cut == reply.len) {
        try std.testing.expect(answer == .resolved and answer.resolved.eql(.initIp4(.{ 192, 0, 2, 7 }, 443)));
    } else {
        try std.testing.expectEqual(if (cut == 0) error.VarlinkUnavailable else error.InvalidVarlinkReply, answer.failed);
    }
}
