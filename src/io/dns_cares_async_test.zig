//! Drive the c-ares adapter on a real io_uring with a loopback nameserver.
const std = @import("std");
const printReport = @import("logging").report;
const builtin = @import("builtin");
const posix = @import("posix_compat");
const net = @import("net_compat");
const testing = std.testing;
const linux = std.os.linux;
const clock = @import("../runtime/clock.zig").Clock.realClock();
const Source = @import("bound_socket.zig").Source;
const RealIO = @import("real_io.zig").RealIO;
const cares = @import("dns_cares_async.zig");
const Resolver = cares.ResolverOf(RealIO);
const answer_ip = [4]u8{ 192, 0, 2, 7 };

test "c-ares io_uring completes another lookup while one is silent and ignores a late reply" {
    var h: Harness = undefined;
    try h.init(null, 3000);
    defer h.deinit();
    var silent: Outcome = .{};
    const cancel = try h.lookup("silent.test.", &silent);
    var late: ?Packet = null;
    const deadline = clock.monotonicMs() + 1000;
    while (late == null and clock.monotonicMs() < deadline) {
        try h.tick();
        late = try h.pop();
    }
    try testing.expect(late != null);

    var fast: Outcome = .{};
    _ = try h.lookup("fast.test.", &fast);
    try testing.expectEqual(0, fast.calls);
    try h.answerFor(&fast, "fast", .{ 127, 0, 0, 1 });
    try testing.expectEqual(0, silent.calls);

    var another: Outcome = .{};
    _ = try h.lookup("another.test.", &another);
    cancel.destroy();
    try h.reply(late.?);
    try h.answerFor(&another, "another", .{ 127, 0, 0, 1 });
    try testing.expectEqual(0, silent.calls);
    const cached = try h.resolver.resolveAsync("fast.test.", 4321, &fast, Outcome.done);
    try testing.expectEqual(.resolved, std.meta.activeTag(cached));
    try testing.expect(cached.resolved.eql(.initIp4(answer_ip, 4321)));
}

test "c-ares io_uring invalidates old DNS sockets and answers across sources and binds before send" {
    var source = try Source.init(null, "127.0.0.9");
    source.is_quiet = true;
    var h: Harness = undefined;
    try h.init(&source, 1200);
    defer h.deinit();
    var first: Outcome = .{};
    _ = try h.lookup("first.test.", &first);
    try h.answerFor(&first, "first", .{ 127, 0, 0, 9 });

    var retired: Outcome = .{};
    _ = try h.lookup("retired.test.", &retired);
    var late: ?Packet = null;
    const deadline = clock.monotonicMs() + 1000;
    while (late == null and clock.monotonicMs() < deadline) {
        try h.tick();
        late = try h.pop();
    }
    try testing.expect(late != null);
    source.address = .initIp4(.{ 127, 0, 0, 10 }, 0);
    source.generation += 1;
    h.resolver.sourceChanged();
    try h.reply(late.?);
    h.resolver.tick();
    try testing.expectEqual(1, retired.calls);
    try testing.expectEqual(.failed, std.meta.activeTag(retired.result));
    try testing.expectEqual(error.NetworkInterfaceChanged, retired.result.failed);

    var second: Outcome = .{};
    _ = try h.lookup("first.test.", &second);
    try h.answerFor(&second, "first", .{ 127, 0, 0, 10 });

    source.address = .initIp4(.{ 192, 0, 2, 77 }, 0);
    source.generation += 1;
    h.resolver.sourceChanged();
    var invalid: Outcome = .{};
    _ = try h.lookup("first.test.", &invalid);
    const broken_deadline = clock.monotonicMs() + 1600;
    while (invalid.calls == 0 and clock.monotonicMs() < broken_deadline) {
        try h.tick();
        try testing.expect((try h.pop()) == null);
    }
    try testing.expectEqual(1, invalid.calls);
    try testing.expectEqual(.failed, std.meta.activeTag(invalid.result));
    try testing.expectEqual(error.BindAddressUnavailable, source.trouble.?);
}

test "c-ares io_uring honors the Varuna timeout while the nameserver stays silent" {
    var h: Harness = undefined;
    try h.init(null, 25);
    defer h.deinit();
    var timed_out: Outcome = .{};
    _ = try h.lookup("timeout.test.", &timed_out);
    const deadline = clock.monotonicMs() + 500;
    while (timed_out.calls == 0 and clock.monotonicMs() < deadline) try h.tick();
    try testing.expectEqual(1, timed_out.calls);
    try testing.expectEqual(.failed, std.meta.activeTag(timed_out.result));
    try testing.expectEqual(error.DnsTimeout, timed_out.result.failed);
}

test "c-ares io_uring falls back to TCP when the UDP answer is truncated" {
    // UDP port 0 does not reserve the same TCP port; retry if a parallel test
    // already holds that TCP port on loopback.
    var h: Harness = undefined;
    var address: net.Address = .initIp4(.{ 127, 0, 0, 1 }, 0);
    const listener: posix.fd_t = bind_pair: for (0..16) |_| {
        try h.init(null, 3000);
        address = .initIp4(.{ 127, 0, 0, 1 }, 0);
        var address_len = address.getOsSockLen();
        try posix.getsockname(h.server, &address.any, &address_len);
        const fd = try posix.socket(posix.AF.INET, posix.SOCK.STREAM | posix.SOCK.CLOEXEC | posix.SOCK.NONBLOCK, 0);
        posix.bind(fd, &address.any, address_len) catch |err| {
            posix.close(fd);
            h.deinit();
            if (err == error.AddressInUse) continue;
            return err;
        };
        break :bind_pair fd;
    } else return error.AddressInUse;
    defer h.deinit();
    defer posix.close(listener);
    try posix.listen(listener, 8);
    var stream: ?posix.fd_t = null;
    defer if (stream) |fd| posix.close(fd);

    var outcome: Outcome = .{};
    _ = try h.lookup("truncated.test.", &outcome);
    var buffer: [1024]u8 = undefined;
    var received: usize = 0;
    var tcp_answers: usize = 0;
    const deadline = clock.monotonicMs() + 2600;
    while (outcome.calls == 0 and clock.monotonicMs() < deadline) {
        try h.tick();
        while (try h.pop()) |packet| {
            const response = try packet.answer(true);
            const n = linux.sendto(h.server, &response.bytes, response.len, 0, &response.from.any, response.from.getOsSockLen());
            try testing.expectEqual(linux.E.SUCCESS, linux.errno(n));
        }
        if (stream == null) {
            stream = posix.accept(listener, null, null, posix.SOCK.CLOEXEC | posix.SOCK.NONBLOCK) catch |err| switch (err) {
                error.WouldBlock => null,
                else => return err,
            };
        }
        if (stream) |fd| {
            received += posix.recv(fd, buffer[received..], 0) catch |err| switch (err) {
                error.WouldBlock => 0,
                else => return err,
            };
            while (received >= 2) {
                const len: usize = std.mem.readInt(u16, buffer[0..2], .big);
                if (received < len + 2) break;
                var packet: Packet = .{ .from = address, .bytes = undefined, .len = len };
                try testing.expect(len <= packet.bytes.len);
                @memcpy(packet.bytes[0..len], buffer[2..][0..len]);
                const reply = try packet.answer(false);
                var framed: [514]u8 = undefined;
                std.mem.writeInt(u16, framed[0..2], @intCast(reply.len), .big);
                @memcpy(framed[2..][0..reply.len], reply.bytes[0..reply.len]);
                try testing.expectEqual(reply.len + 2, try posix.send(fd, framed[0 .. reply.len + 2], posix.MSG.NOSIGNAL));
                tcp_answers += 1;
                received -= len + 2;
                std.mem.copyForwards(u8, buffer[0..received], buffer[len + 2 ..][0..received]);
            }
        }
    }
    try outcome.expectIp();
    try testing.expect(tcp_answers > 0);
}

test "c-ares SimIO leaves no pending lookup when the timer cannot be submitted" {
    const SimIO = @import("sim_io.zig").SimIO;
    const SimResolver = cares.ResolverOf(SimIO);
    // The socket takes the only slot. There is no room for its deadline.
    var io = try SimIO.init(testing.allocator, .{ .pending_capacity = 1 });
    defer io.deinit();
    var resolver = try SimResolver.init(testing.allocator, &io, .{});
    const drain = resolver.holdForDrain();
    defer {
        resolver.deinit(testing.allocator);
        drain.wait();
        io.checkAllReturned();
    }
    const result = try resolver.resolveAsync("no-timer.test.", 80, null, struct {
        fn unexpected(_: ?*anyopaque, _: *SimResolver.ResolveJob, _: cares.ResolveResult) void {
            @panic("callback after synchronous DNS failure");
        }
    }.unexpected);
    try testing.expect(result == .failed and result.failed == error.DnsTimerSubmitFailed);
    try io.advance(std.time.ns_per_s);
    resolver.tick();
    try testing.expectEqual(0, resolver.state.jobs_count);
}

test "c-ares closes resolver IO across simulated cancellation schedules" {
    const SimIO = @import("sim_io.zig").SimIO;
    const SimResolver = cares.ResolverOf(SimIO);
    const SimResult = struct {
        fn unexpected(_: ?*anyopaque, _: *SimResolver.ResolveJob, _: cares.ResolveResult) void {
            @panic("a canceled lookup delivered its result");
        }
    };

    for (0..12) |seed| {
        errdefer printReport("c-ares cancellation schedule seed {d}\n", .{seed});
        var io = try SimIO.init(testing.allocator, .{
            .seed = seed,
            .hostility = .{ .inline_callback = 1 },
            .max_ops_per_tick = 1,
        });
        defer io.deinit();
        var resolver = try SimResolver.init(testing.allocator, &io, .{
            .servers = &.{.initIp4(.{ 192, 0, 2, 8 }, 53)},
            .clock = .simAtSecs(100),
        });
        const drain = resolver.holdForDrain();
        defer {
            resolver.deinit(testing.allocator);
            drain.wait();
            testing.expectEqual(0, io.open_fds.count()) catch @panic("DNS socket escaped cancellation");
        }
        const result = try resolver.resolveAsync("cancel-schedule.test.", 6881, null, SimResult.unexpected);
        try testing.expectEqual(.pending, std.meta.activeTag(result));
        for (0..seed) |_| try io.tick(0);
        result.pending.destroy();
        resolver.tick();
    }
}

test "c-ares answers localhost through its preferred address family" {
    var source = try Source.init(null, "::1");
    var h: Harness = undefined;
    try h.init(&source, 1000);
    defer h.deinit();
    var unused: Outcome = .{};
    const ip6 = try net.Address.parseIp6("::1", 6881);
    const ip4 = net.Address.initIp4(.{ 127, 0, 0, 1 }, 6881);
    for ([_][]const u8{ "localhost", "LOCALHOST.", "local.tracker.localhost", "node.LOCALHOST.", ".localhost." }) |host| {
        source.address = (try Source.init(null, "::1")).address;
        const v6 = try h.resolver.resolveAsync(host, 6881, &unused, Outcome.done);
        try testing.expectEqual(.resolved, std.meta.activeTag(v6));
        try testing.expect(v6.resolved.eql(ip6));
        source.address = (try Source.init(null, "127.0.0.1")).address;
        const v4 = try h.resolver.resolveAsync(host, 6881, &unused, Outcome.done);
        try testing.expectEqual(.resolved, std.meta.activeTag(v4));
        try testing.expect(v4.resolved.eql(ip4));
    }
    try testing.expectEqual(0, unused.calls);
    try testing.expect((try h.pop()) == null);
}

test "c-ares waits for the hosts snapshot and retires cached and pending answers on reload" {
    const files = @import("dns_files.zig");
    var snapshot: files.Snapshot = .{};
    defer snapshot.hosts.deinit(testing.allocator);
    var h: Harness = undefined;
    try h.init(null, 2000);
    defer h.deinit();
    h.resolver.configure(&snapshot, .c_ares, @import("dns_varlink.zig").endpoint);
    var local: Outcome = .{};
    _ = try h.lookup("Hidden.Example.", &local);
    h.resolver.tick();
    try testing.expectEqual(0, local.calls);
    try testing.expect((try h.pop()) == null);

    var hosts = "127.0.0.5 printer Hidden.Example # alias\n".*;
    try snapshot.hosts.addLines(testing.allocator, &hosts);
    snapshot.ready = true;
    h.resolver.tick();
    try testing.expect(local.result.resolved.eql(.initIp4(.{ 127, 0, 0, 5 }, 2431)));
    try testing.expectEqual(1, local.calls);
    try testing.expect((try h.pop()) == null);

    snapshot.settings = files.Settings.parse("search local.test\noptions ndots:3\n");
    const special = try h.resolver.resolveAsync("private.Onion", 80, null, Outcome.done);
    try testing.expect(special == .nx_domain);
    try testing.expect((try h.pop()) == null);
    snapshot.settings = .{};
    var cached: Outcome = .{};
    _ = try h.lookup("cached.test", &cached);
    try h.answerFor(&cached, "cached", .{ 127, 0, 0, 1 });
    var outstanding: Outcome = .{};
    _ = try h.lookup("outstanding.test", &outstanding);
    const until = clock.monotonicMs() + 1000;
    var old: ?Packet = null;
    while (old == null and clock.monotonicMs() < until) {
        try h.tick();
        if (try h.pop()) |packet| {
            if (packet.nameStartsWith("outstanding")) old = packet;
        }
    }
    try testing.expect(old != null);
    var additions = "127.0.0.6 outstanding.test cached.test".*;
    try snapshot.hosts.addLines(testing.allocator, &additions);
    snapshot.generation += 1;
    h.resolver.tick();
    try h.reply(old.?);
    try h.io.tick(0);
    h.resolver.tick();
    try testing.expectEqual(1, outstanding.calls);
    try testing.expect(outstanding.result.resolved.eql(.initIp4(.{ 127, 0, 0, 6 }, 2431)));
    const override = try h.resolver.resolveAsync("cached.test", 55, null, Outcome.done);
    try testing.expect(override.resolved.eql(.initIp4(.{ 127, 0, 0, 6 }, 55)));

    snapshot.hosts.deinit(testing.allocator);
    snapshot.hosts = .{};
    snapshot.generation += 1;
    var fresh: Outcome = .{};
    _ = try h.lookup("cached.test", &fresh);
    try h.answerFor(&fresh, "cached", .{ 127, 0, 0, 1 });
}

test "c-ares reload redirects a pending query and UDP retry to the replacement nameserver" {
    const files = @import("dns_files.zig");
    var snapshot: files.Snapshot = .{ .ready = true };
    var first: Harness = undefined;
    try first.init(null, 2000);
    defer first.deinit();
    var second: Harness = undefined;
    try second.init(null, 2000);
    defer second.deinit();
    const address = struct {
        fn get(server: posix.fd_t) !net.Address {
            var addr: net.Address = undefined;
            var len: posix.socklen_t = @sizeOf(net.Address);
            try posix.getsockname(server, &addr.any, &len);
            return addr;
        }
    }.get;
    snapshot.settings.servers.servers[0] = try address(first.server);
    snapshot.settings.servers.servers_len = 1;
    // Replace the harness's explicitly pinned resolver with the daemon setup.
    const replacement = try Resolver.init(testing.allocator, &first.io, .{ .total_timeout_ms = 2500 });
    first.resolver.deinit(testing.allocator);
    first.resolver = replacement;
    first.resolver.configure(&snapshot, .c_ares, @import("dns_varlink.zig").endpoint);
    var result: Outcome = .{};
    _ = try first.lookup("redirect.test.", &result);
    const until = clock.monotonicMs() + 1000;
    var old: ?Packet = null;
    while (old == null and clock.monotonicMs() < until) {
        try first.tick();
        old = try first.pop();
    }
    try testing.expect(old != null);
    snapshot.settings.servers.servers[0] = try address(second.server);
    snapshot.generation += 1;
    first.resolver.tick();
    try first.reply(old.?);
    var answered = false;
    const end = clock.monotonicMs() + 2000;
    while (result.calls == 0 and clock.monotonicMs() < end) {
        try first.tick();
        while (try second.pop()) |packet| {
            try testing.expect(packet.nameStartsWith("redirect"));
            answered = true;
            try second.reply(packet);
        }
    }
    try testing.expect(answered);
    try result.expectIp();
}

const Outcome = struct {
    calls: usize = 0,
    result: cares.ResolveResult = undefined,

    fn done(userdata: ?*anyopaque, job: *Resolver.ResolveJob, result: cares.ResolveResult) void {
        const self: *Outcome = @ptrCast(@alignCast(userdata.?));
        self.calls += 1;
        self.result = result;
        job.destroy();
    }

    fn expectIp(self: Outcome) !void {
        try testing.expectEqual(1, self.calls);
        try testing.expectEqual(.resolved, std.meta.activeTag(self.result));
        try testing.expect(self.result.resolved.eql(.initIp4(answer_ip, 2431)));
    }
};

const Packet = struct {
    from: net.Address,
    bytes: [512]u8,
    len: usize,

    fn nameStartsWith(self: Packet, label: []const u8) bool {
        return self.len > 12 + label.len and self.bytes[12] == label.len and
            std.mem.eql(u8, self.bytes[13..][0..label.len], label);
    }

    fn answer(self: Packet, truncated: bool) !Packet {
        var response = self;
        const fixture = @import("../sim/dns.zig");
        const reply = try fixture.answer(&response.bytes, self.bytes[0..self.len], if (truncated) .truncated else .{ .address = answer_ip });
        response.len = reply.len;
        return response;
    }
};

const Harness = struct {
    io: RealIO,
    server: posix.fd_t,
    resolver: Resolver,

    fn init(self: *Harness, source: ?*Source, total_timeout_ms: u32) !void {
        if (builtin.os.tag != .linux) return error.SkipZigTest;
        self.io = RealIO.init(.{ .entries = 32 }) catch return error.SkipZigTest;
        errdefer self.io.deinit();
        if (!self.io.feature_support.supports_socket) return error.SkipZigTest;
        self.server = try posix.socket(posix.AF.INET, posix.SOCK.DGRAM | posix.SOCK.CLOEXEC | posix.SOCK.NONBLOCK, 0);
        errdefer posix.close(self.server);
        var address: net.Address = .initIp4(.{ 127, 0, 0, 1 }, 0);
        try posix.bind(self.server, &address.any, address.getOsSockLen());
        var len = address.getOsSockLen();
        try posix.getsockname(self.server, &address.any, &len);
        self.resolver = try .init(testing.allocator, &self.io, .{
            .source = source,
            .servers = &.{address},
            .attempt_timeout_ms = 250,
            .total_timeout_ms = total_timeout_ms,
        });
    }

    fn deinit(self: *Harness) void {
        const drain = self.resolver.holdForDrain();
        self.resolver.deinit(testing.allocator);
        drain.wait();
        posix.close(self.server);
        self.io.deinit();
    }

    fn pop(self: *Harness) !?Packet {
        var packet: Packet = undefined;
        var len: posix.socklen_t = @sizeOf(net.Address);
        const n = linux.recvfrom(self.server, &packet.bytes, packet.bytes.len, 0, &packet.from.any, &len);
        switch (linux.errno(n)) {
            .SUCCESS => packet.len = n,
            .AGAIN => return null,
            else => return error.CannotReadQuestion,
        }
        return packet;
    }

    fn reply(self: *Harness, packet: Packet) !void {
        const response = try packet.answer(false);
        const n = linux.sendto(self.server, &response.bytes, response.len, 0, &response.from.any, response.from.getOsSockLen());
        try testing.expectEqual(linux.E.SUCCESS, linux.errno(n));
    }

    fn lookup(self: *Harness, host: []const u8, outcome: *Outcome) !*Resolver.ResolveJob {
        const result = try self.resolver.resolveAsync(host, 2431, outcome, Outcome.done);
        return switch (result) {
            .pending => |job| job,
            else => error.ExpectedPending,
        };
    }

    fn tick(self: *Harness) !void {
        try self.io.tick(1);
        self.resolver.tick();
    }

    fn answerFor(self: *Harness, outcome: *Outcome, label: []const u8, source: [4]u8) !void {
        const deadline = clock.monotonicMs() + 1500;
        while (outcome.calls == 0 and clock.monotonicMs() < deadline) {
            try self.tick();
            while (try self.pop()) |packet| {
                if (!packet.nameStartsWith(label)) continue;
                try testing.expectEqual(source, @as([4]u8, @bitCast(packet.from.in.sa.addr)));
                try self.reply(packet);
            }
        }
        try outcome.expectIp();
    }
};

const files_mod = @import("dns_files.zig");
const fs = @import("fs_compat");

fn endpointFor(sub_path: []const u8) !net.Address {
    var path: [100]u8 = undefined;
    return net.Address.initUnix(try std.fmt.bufPrint(&path, ".zig-cache/tmp/{s}/resolved", .{sub_path}));
}

fn listenVarlink(endpoint: net.Address) !posix.fd_t {
    const fd = try posix.socket(posix.AF.UNIX, posix.SOCK.STREAM | posix.SOCK.NONBLOCK | posix.SOCK.CLOEXEC, 0);
    errdefer posix.close(fd);
    try posix.bind(fd, &endpoint.any, endpoint.getOsSockLen());
    try posix.listen(fd, 8);
    return fd;
}

/// Wait for one complete request without blocking either side of the test.
fn readVarlink(h: *Harness, listener: posix.fd_t, name: []const u8, index: ?u32) !posix.fd_t {
    var client: ?posix.fd_t = null;
    errdefer if (client) |fd| posix.close(fd);
    var buf: [1024]u8 = undefined;
    var used: usize = 0;
    const deadline = clock.monotonicMs() + 1250;
    while (clock.monotonicMs() < deadline) {
        try h.tick();
        try testing.expect((try h.pop()) == null);
        if (client == null) client = posix.accept(listener, null, null, posix.SOCK.NONBLOCK | posix.SOCK.CLOEXEC) catch |err| switch (err) {
            error.WouldBlock => continue,
            else => return err,
        };
        const fd = client.?;
        const n = posix.recv(fd, buf[used..], 0) catch |err| switch (err) {
            error.WouldBlock => continue,
            else => return err,
        };
        if (n == 0) return error.IncompleteRequest;
        used += n;
        if (buf[used - 1] != 0) continue;
        const Request = struct { method: []const u8, parameters: struct { name: []const u8, ifindex: ?u32 = null } };
        const parsed = try std.json.parseFromSlice(Request, testing.allocator, buf[0 .. used - 1], .{});
        defer parsed.deinit();
        try testing.expectEqualStrings("io.systemd.Resolve.ResolveHostname", parsed.value.method);
        try testing.expectEqualStrings(name, parsed.value.parameters.name);
        try testing.expectEqual(index, parsed.value.parameters.ifindex);
        return fd;
    }
    return error.NoVarlinkRequest;
}

fn respondVarlink(h: *Harness, fd: posix.fd_t, response: []const u8, result: *Outcome) !void {
    try testing.expectEqual(response.len, try posix.send(fd, response, posix.MSG.NOSIGNAL));
    const deadline = clock.monotonicMs() + 1250;
    while (result.calls == 0 and clock.monotonicMs() < deadline) {
        try h.tick();
        try testing.expect((try h.pop()) == null);
    }
    try testing.expectEqual(1, result.calls);
}

const native_reply = "{\"parameters\":{\"addresses\":[{\"family\":2,\"address\":[192,0,2,7]}]}}\x00";

test "c-ares forced Varlink fails closed on service loss and retries the service on the next lookup" {
    var tmp = fs.tmpDir(.{});
    defer tmp.cleanup();
    const endpoint = try endpointFor(&tmp.sub_path);
    const files: files_mod.Snapshot = .{ .ready = true };
    var h: Harness = undefined;
    try h.init(null, 1500);
    defer h.deinit();
    h.resolver.configure(&files, .varlink, endpoint);
    var missing: Outcome = .{};
    _ = try h.lookup("private.test", &missing);
    const deadline = clock.monotonicMs() + 1000;
    while (missing.calls == 0 and clock.monotonicMs() < deadline) {
        try h.tick();
        try testing.expect((try h.pop()) == null);
    }
    try testing.expectEqual(1, missing.calls);
    try testing.expectEqual(error.VarlinkUnavailable, missing.result.failed);

    const listener = try listenVarlink(endpoint);
    defer posix.close(listener);
    var recovered: Outcome = .{};
    _ = try h.lookup("private.test", &recovered);
    const client = try readVarlink(&h, listener, "private.test", null);
    defer posix.close(client);
    try respondVarlink(&h, client, native_reply, &recovered);
    try recovered.expectIp();
}

test "c-ares forced direct skips a listening Varlink service" {
    var tmp = fs.tmpDir(.{});
    defer tmp.cleanup();
    const endpoint = try endpointFor(&tmp.sub_path);
    const listener = try listenVarlink(endpoint);
    defer posix.close(listener);
    const files: files_mod.Snapshot = .{ .ready = true };
    var h: Harness = undefined;
    try h.init(null, 1500);
    defer h.deinit();
    h.resolver.configure(&files, .c_ares, endpoint);
    var direct: Outcome = .{};
    _ = try h.lookup("direct.test", &direct);
    try h.answerFor(&direct, "direct", .{ 127, 0, 0, 1 });
    try testing.expectError(error.WouldBlock, posix.accept(listener, null, null, posix.SOCK.NONBLOCK | posix.SOCK.CLOEXEC));
}

test "c-ares fallback probes Varlink again after an outage even for a cached name" {
    var tmp = fs.tmpDir(.{});
    defer tmp.cleanup();
    const endpoint = try endpointFor(&tmp.sub_path);
    const files: files_mod.Snapshot = .{ .ready = true };
    var h: Harness = undefined;
    try h.init(null, 2500);
    defer h.deinit();
    h.resolver.state.config.clock = .simAtSecs(100);
    h.resolver.configure(&files, .auto, endpoint);
    var first: Outcome = .{};
    _ = try h.lookup("outage.test", &first);
    try h.answerFor(&first, "outage", .{ 127, 0, 0, 1 });
    const cached = try h.resolver.resolveAsync("outage.test", 80, null, Outcome.done);
    try testing.expect(cached == .resolved);
    const listener = try listenVarlink(endpoint);
    defer posix.close(listener);
    h.resolver.state.config.clock.advanceSecs(5);
    var second: Outcome = .{};
    _ = try h.lookup("outage.test", &second);
    const client = try readVarlink(&h, listener, "outage.test", null);
    defer posix.close(client);
    try respondVarlink(&h, client, native_reply, &second);
    try second.expectIp();
}

test "c-ares Varlink scopes the original name and keeps negative and refused lookups private" {
    var tmp = fs.tmpDir(.{});
    defer tmp.cleanup();
    const endpoint = try endpointFor(&tmp.sub_path);
    const listener = try listenVarlink(endpoint);
    defer posix.close(listener);
    const files: files_mod.Snapshot = .{ .ready = true, .settings = files_mod.Settings.parse("search external.test\n") };
    var source = try Source.init("lo", null);
    var h: Harness = undefined;
    try h.init(&source, 2000);
    defer h.deinit();
    h.resolver.configure(&files, .auto, endpoint);
    for ([_][]const u8{
        "{\"error\":\"io.systemd.Resolve.DNSError\",\"parameters\":{\"rcode\":3}}\x00",
        "{\"error\":\"io.systemd.Resolve.DNSSECValidationFailed\"}\x00",
        "{bad frame}\x00",
        native_reply,
    }, 0..) |reply, i| {
        var out: Outcome = .{};
        _ = try h.lookup("private", &out);
        const client = try readVarlink(&h, listener, "private", 1);
        defer posix.close(client);
        try respondVarlink(&h, client, reply, &out);
        switch (i) {
            0 => try testing.expect(out.result == .nx_domain),
            1, 2 => try testing.expect(out.result == .failed),
            3 => try out.expectIp(),
            else => unreachable,
        }
    }
}

test "c-ares Varlink drops pending work on hosts reload, timeout, source switch and shutdown" {
    var tmp = fs.tmpDir(.{});
    defer tmp.cleanup();
    const endpoint = try endpointFor(&tmp.sub_path);
    const listener = try listenVarlink(endpoint);
    defer posix.close(listener);
    var files: files_mod.Snapshot = .{ .ready = true };
    defer files.hosts.deinit(testing.allocator);
    var source = try Source.init(null, null);
    var h: Harness = undefined;
    try h.init(&source, 2000);
    defer h.deinit();
    h.resolver.state.config.clock = .simAtSecs(100);
    h.resolver.configure(&files, .auto, endpoint);
    var out: [5]Outcome = @splat(.{});
    var hosts = "192.0.2.7 first.test\n".*;
    for ([_][]const u8{ "first.test", "expired.test", "old.test", "cancel.test", "shutdown.test" }, 0..) |name, i| {
        const job = try h.lookup(name, &out[i]);
        const client = try readVarlink(&h, listener, name, null);
        defer posix.close(client);
        switch (i) {
            0 => {
                try files.hosts.addLines(testing.allocator, &hosts);
                files.generation += 1;
                h.resolver.tick();
                try h.io.tick(1);
                h.resolver.tick();
                try out[i].expectIp();
            },
            1 => {
                h.resolver.state.config.clock.advanceSecs(2);
                h.resolver.tick();
                try testing.expectEqual(error.DnsTimeout, out[i].result.failed);
            },
            2 => {
                source.generation += 1;
                h.resolver.sourceChanged();
                h.resolver.tick();
                try testing.expectEqual(error.NetworkInterfaceChanged, out[i].result.failed);
            },
            3 => {
                job.destroy();
                try h.io.tick(0);
                h.resolver.tick();
                try testing.expectEqual(0, out[i].calls);
            },
            // Shutdown will drain the pending receive.
            4 => {},
            else => unreachable,
        }
        try testing.expect((try h.pop()) == null);
    }
}

test "c-ares stops pending Varlink requests and cannot retry through a missing device" {
    var tmp = fs.tmpDir(.{});
    defer tmp.cleanup();
    const endpoint = try endpointFor(&tmp.sub_path);
    const listener = try listenVarlink(endpoint);
    defer posix.close(listener);
    const files: files_mod.Snapshot = .{ .ready = true };
    var source = try Source.init("lo", null);
    source.is_quiet = true;
    var h: Harness = undefined;
    try h.init(&source, 2000);
    defer h.deinit();
    h.resolver.configure(&files, .auto, endpoint);

    var first: Outcome = .{};
    _ = try h.lookup("pending.test", &first);
    const client = try readVarlink(&h, listener, "pending.test", 1);
    source.trouble = error.BindDeviceUnavailable;
    posix.close(client);
    h.resolver.tick();
    try testing.expectEqual(1, first.calls);
    try testing.expectEqual(error.BindDeviceUnavailable, first.result.failed);

    // Now lose the interface before the event loop has detected the loss.
    // Neither the local service nor the reachable UDP server may see a name.
    source.trouble = null;
    source.device = "varuna-missing";
    var second: Outcome = .{};
    _ = try h.lookup("missing.test", &second);
    const deadline = clock.monotonicMs() + 2500;
    while (second.calls == 0 and clock.monotonicMs() < deadline) {
        try h.tick();
        try testing.expect((try h.pop()) == null);
    }
    try testing.expectEqual(1, second.calls);
    try testing.expectEqual(error.BindDeviceUnavailable, second.result.failed);
    try testing.expectError(error.WouldBlock, posix.accept(listener, null, null, posix.SOCK.NONBLOCK | posix.SOCK.CLOEXEC));
}

test "c-ares fallback keeps an explicit source IP even when Varlink is listening" {
    var tmp = fs.tmpDir(.{});
    defer tmp.cleanup();
    const endpoint = try endpointFor(&tmp.sub_path);
    const listener = try listenVarlink(endpoint);
    defer posix.close(listener);
    const files: files_mod.Snapshot = .{ .ready = true };
    var source = try Source.init(null, "127.0.0.2");
    var h: Harness = undefined;
    try h.init(&source, 2000);
    defer h.deinit();
    h.resolver.configure(&files, .auto, endpoint);
    var out: Outcome = .{};
    _ = try h.lookup("bound.test.", &out);
    try h.answerFor(&out, "bound", .{ 127, 0, 0, 2 });
    try testing.expectError(error.WouldBlock, posix.accept(listener, null, null, posix.SOCK.NONBLOCK | posix.SOCK.CLOEXEC));
}

test "c-ares Varlink cancellation drains even when a socket callback runs inline" {
    const SimIO = @import("sim_io.zig").SimIO;
    const SimResolver = cares.ResolverOf(SimIO);
    const Sink = struct {
        fn unexpected(_: ?*anyopaque, _: *SimResolver.ResolveJob, _: cares.ResolveResult) void {
            @panic("a canceled Varlink lookup returned an answer");
        }
    };
    const files: files_mod.Snapshot = .{ .ready = true };
    for (0..12) |seed| {
        var io = try SimIO.init(testing.allocator, .{
            .seed = seed,
            .hostility = .{ .inline_callback = 1 },
            .max_ops_per_tick = 1,
        });
        defer io.deinit();
        const pair = try io.createSocketpair();
        defer io.closeSocket(pair[1]);
        try io.enqueueSocketResult(pair[0]);
        var resolver = try SimResolver.init(testing.allocator, &io, .{ .clock = .simAtSecs(100) });
        const drain = resolver.holdForDrain();
        defer {
            resolver.deinit(testing.allocator);
            drain.wait();
            testing.expectEqual(0, io.open_fds.count()) catch @panic("Varlink socket escaped cancellation");
        }
        resolver.configure(&files, .auto, @import("dns_varlink.zig").endpoint);
        const result = try resolver.resolveAsync("private.test", 443, null, Sink.unexpected);
        try testing.expect(result == .pending);
        for (0..seed) |_| try io.tick(0);
        result.pending.destroy();
        resolver.tick();
    }
}
