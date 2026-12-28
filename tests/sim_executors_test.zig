//! Ordinary use of the HTTP and UDP tracker executors, DNS queries, metadata
//! fetches and the peers of an event loop on a hostile simulated kernel.
//!
//! Requests start, get answered, stall, time out and are abandoned in a
//! random order. Nothing here is written for a particular bug: `SimIO`
//! panics when the code breaks the IO contract, and at the end every slot,
//! descriptor and buffer must have been given back.

const std = @import("std");
const printReport = @import("logging").report;
const net = @import("net_compat");
const posix = @import("posix_compat");
const varuna = @import("varuna");
const options = @import("sim_options");

const testing = std.testing;
const ifc = varuna.io.io_interface;
const SimIO = varuna.io.sim_io.SimIO;
const Completion = ifc.Completion;
const LoanCheckingAllocator = varuna.io.kernel_loans.LoanCheckingAllocator;
const Random = varuna.runtime.random.Random;
const Clock = varuna.runtime.Clock;
const HttpExecutor = varuna.io.http_executor.HttpExecutorOf(SimIO);
const UdpExecutor = varuna.tracker.udp_executor.UdpTrackerExecutorOf(SimIO);
const MetadataFetch = varuna.io.metadata_handler.AsyncMetadataFetchOf(SimIO);
const dns = varuna.io.dns;
const Resolver = dns.cares_async.ResolverOf(SimIO);
const Query = Resolver.ResolveJob;
const EventLoop = varuna.io.event_loop.EventLoopOf(SimIO);
const TorrentSession = varuna.daemon.torrent_session.TorrentSessionOf(SimIO);

const loopback = net.Address.initIp4(.{ 127, 0, 0, 1 }, 0);

/// Runs one operation of the test itself to its end.
const Wait = struct {
    result: ?ifc.Result = null,

    fn callback(ud: ?*anyopaque, _: *Completion, result: ifc.Result) ifc.CallbackAction {
        const self: *Wait = @ptrCast(@alignCast(ud.?));
        self.result = result;
        return .disarm;
    }

    fn finish(self: *Wait, io: *SimIO) !ifc.Result {
        while (self.result == null) try io.tick(1);
        return self.result.?;
    }
};

fn boundSocket(io: *SimIO, sock_type: u32) !posix.fd_t {
    var c = Completion{};
    while (true) {
        var wait = Wait{};
        io.socket(.{ .domain = posix.AF.INET, .sock_type = sock_type, .protocol = 0 }, &c, &wait, Wait.callback) catch continue;
        const fd = (try wait.finish(io)).socket catch continue;
        while (true) {
            wait = .{};
            io.bind(.{ .fd = fd, .addr = loopback }, &c, &wait, Wait.callback) catch continue;
            (try wait.finish(io)).bind catch continue;
            return fd;
        }
    }
}

/// The other side of every connection. It answers well, badly, late or never.
const Servers = struct {
    io: *SimIO,
    allocator: std.mem.Allocator,
    rng: std.Random.DefaultPrng,
    tcp_fd: posix.fd_t = -1,
    udp_fd: posix.fd_t = -1,
    tcp_port: u16 = 0,
    udp_port: u16 = 0,
    stopping: bool = false,
    /// Answers well and at once, except about what `Counter.hangs` asks.
    reliable: bool = false,
    tracker: ?*PrivateTracker = null,
    udp_tracker: ?*UdpRejection = null,
    accept_c: Completion = .{},
    recv_c: Completion = .{},
    send_c: Completion = .{},
    sending: bool = false,
    in_buf: [512]u8 = undefined,
    in_iov: [1]posix.iovec = undefined,
    in_msg: posix.msghdr = undefined,
    in_from: net.Address = undefined,
    out_buf: [512]u8 = undefined,
    dns_count: usize = 0,
    dns_reply: varuna.sim.dns.Reply = .{ .address = .{ 127, 0, 0, 1 } },
    wrong_id: bool = false,
    out_iov: [1]posix.iovec_const = undefined,
    out_msg: posix.msghdr_const = undefined,
    out_to: net.Address = undefined,
    conns: std.ArrayList(*Conn) = .empty,

    fn start(self: *Servers) !void {
        self.tcp_fd = try boundSocket(self.io, posix.SOCK.STREAM);
        self.udp_fd = try boundSocket(self.io, posix.SOCK.DGRAM);
        self.tcp_port = self.io.localAddress(self.tcp_fd).?.getPort();
        self.udp_port = self.io.localAddress(self.udp_fd).?.getPort();
        var c = Completion{};
        while (true) {
            var wait = Wait{};
            self.io.listen(.{ .fd = self.tcp_fd }, &c, &wait, Wait.callback) catch continue;
            (try wait.finish(self.io)).listen catch continue;
            break;
        }
        while (true) break self.io.accept(.{ .fd = self.tcp_fd, .multishot = true }, &self.accept_c, self, onAccept) catch continue;
        self.receive();
    }

    fn stop(self: *Servers) void {
        self.stopping = true;
        self.io.closeSocket(self.tcp_fd);
        self.io.closeSocket(self.udp_fd);
        for (self.conns.items) |conn| conn.close();
    }

    fn deinit(self: *Servers) void {
        for (self.conns.items) |conn| self.allocator.destroy(conn);
        self.conns.deinit(self.allocator);
    }

    fn onAccept(ud: ?*anyopaque, _: *Completion, result: ifc.Result) ifc.CallbackAction {
        const self: *Servers = @ptrCast(@alignCast(ud.?));
        const accepted = result.accept catch |err| return if (err == error.OperationCanceled) .disarm else .rearm;
        const conn = self.allocator.create(Conn) catch @panic("out of memory");
        conn.* = .{ .servers = self, .fd = accepted.fd };
        self.conns.append(self.allocator, conn) catch @panic("out of memory");
        if (self.stopping) conn.close() else conn.receive();
        return .rearm;
    }

    // ── UDP: a tracker and a name server ──────────────────

    fn receive(self: *Servers) void {
        self.in_iov = .{.{ .base = &self.in_buf, .len = self.in_buf.len }};
        while (true) {
            self.in_msg = std.mem.zeroes(posix.msghdr);
            self.in_msg.name = @ptrCast(&self.in_from);
            self.in_msg.namelen = @sizeOf(net.Address);
            self.in_msg.iov = &self.in_iov;
            self.in_msg.iovlen = 1;
            break self.io.recvmsg(.{ .fd = self.udp_fd, .msg = &self.in_msg }, &self.recv_c, self, onDatagram) catch continue;
        }
    }

    fn onDatagram(ud: ?*anyopaque, _: *Completion, result: ifc.Result) ifc.CallbackAction {
        const self: *Servers = @ptrCast(@alignCast(ud.?));
        if (self.stopping) return .disarm;
        if (result.recvmsg) |n| self.answer(self.in_buf[0..n]) else |_| {}
        // A reliable one loses nothing: it reads on when it has answered.
        if (!self.reliable or !self.sending) self.receive();
        return .disarm;
    }

    fn answer(self: *Servers, request: []const u8) void {
        const r = self.rng.random();
        if (self.reliable and request.len == 98 and std.mem.eql(u8, request[16..36], &Counter.hanging_hash)) return;
        if (self.sending or (!self.reliable and r.uintLessThan(u32, 3) == 0)) return; // lost
        var reply: []const u8 = undefined;
        if (self.udp_tracker) |tracker| {
            reply = tracker.reply(request, &self.out_buf) orelse return;
        } else if (request.len >= 16 and (self.reliable or r.uintLessThan(u32, 8) != 0)) {
            @memset(&self.out_buf, 0);
            if (request.len > 16 and std.mem.eql(u8, request[4..6], &.{ 0, 1 }) and request[2] == 1) {
                self.dns_count += 1;
                const kind: varuna.sim.dns.Reply = if (self.reliable or r.boolean()) self.dns_reply else if (r.boolean()) .nx_domain else .failure;
                reply = varuna.sim.dns.answer(&self.out_buf, request, kind) catch return;
                if (self.wrong_id) self.out_buf[0] ^= 1;
            } else {
                const action = std.mem.readInt(u32, request[8..12], .big);
                std.mem.writeInt(u32, self.out_buf[0..4], if (!self.reliable and r.uintLessThan(u32, 8) == 0) 3 else action, .big);
                @memcpy(self.out_buf[4..8], request[12..16]);
                r.bytes(self.out_buf[8..16]);
                reply = self.out_buf[0..if (action == 0) 16 else 20];
            }
        } else {
            r.bytes(&self.out_buf);
            reply = self.out_buf[0..r.uintAtMost(usize, self.out_buf.len)];
        }
        self.out_to = self.in_from;
        self.out_iov = .{.{ .base = reply.ptr, .len = reply.len }};
        self.out_msg = std.mem.zeroes(posix.msghdr_const);
        self.out_msg.name = @ptrCast(&self.out_to);
        self.out_msg.namelen = self.out_to.getOsSockLen();
        self.out_msg.iov = &self.out_iov;
        self.out_msg.iovlen = 1;
        self.sending = true;
        self.io.sendmsg(.{ .fd = self.udp_fd, .msg = &self.out_msg }, &self.send_c, self, onSent) catch {
            self.sending = false;
        };
    }

    fn onSent(ud: ?*anyopaque, _: *Completion, _: ifc.Result) ifc.CallbackAction {
        const self: *Servers = @ptrCast(@alignCast(ud.?));
        self.sending = false;
        if (self.reliable and !self.stopping) self.receive();
        return .disarm;
    }
};

const UdpRejection = struct {
    attempts: usize = 0,
    connects: usize = 0,
    reject: bool = false,
    message: [32]u8 = undefined,
    message_len: usize = 0,
    result: ?anyerror = null,

    fn reply(self: *UdpRejection, request: []const u8, out: []u8) ?[]const u8 {
        if (request.len < 16) return null;
        const action = std.mem.readInt(u32, request[8..12], .big);
        @memset(out, 0);
        @memcpy(out[0..8], request[8..16]);
        switch (action) {
            0 => {
                self.connects += 1;
                return out[0..16];
            },
            1 => {
                self.attempts += 1;
                if (!self.reject) return out[0..20];
                std.mem.writeInt(u32, out[0..4], 3, .big);
                const reason = "Torrent not registered";
                @memcpy(out[8..][0..reason.len], reason);
                return out[0 .. 8 + reason.len];
            },
            else => unreachable,
        }
    }

    fn completed(context: *anyopaque, result: UdpExecutor.RequestResult) void {
        const self: *UdpRejection = @ptrCast(@alignCast(context));
        self.result = result.err;
        if (result.failure_message) |message| {
            self.message_len = message.len;
            @memcpy(self.message[0..message.len], message);
        }
    }
};

test "UDP tracker reports rejection text after one cached connection ID retry" {
    const allocator = testing.allocator;
    var io = try SimIO.init(allocator, .{ .seed = 1 });
    defer io.deinit();
    var tracker = UdpRejection{};
    var servers = Servers{ .io = &io, .allocator = allocator, .rng = .init(1), .reliable = true, .udp_tracker = &tracker };
    try servers.start();
    defer {
        servers.stop();
        for (0..10) |_| io.advance(10 * std.time.ns_per_ms) catch unreachable;
        servers.deinit();
    }
    var random = Random.simRandom(1);
    const executor = try UdpExecutor.create(allocator, &io, &random, .{});
    defer executor.destroy();
    executor.clock = Clock.simAtSecs(1_000_000);
    var job: UdpExecutor.Job = .{ .context = &tracker, .on_complete = UdpRejection.completed, .port = servers.udp_port };
    try job.setHost("127.0.0.1");
    _ = try executor.submit(job);
    try passSeconds(executor, &io, 1);
    try testing.expectEqual(1, tracker.connects);
    try testing.expectEqual(1, tracker.attempts);
    tracker.reject = true;
    _ = try executor.submit(job);
    try passSeconds(executor, &io, 1);
    try testing.expectEqual(2, tracker.connects);
    try testing.expectEqual(3, tracker.attempts);
    try testing.expectEqual(error.TrackerError, tracker.result.?);
    try testing.expectEqualStrings("Torrent not registered", tracker.message[0..tracker.message_len]);
}

/// A connection to an HTTP server, or to a peer that has metadata.
const Conn = struct {
    servers: *Servers,
    fd: posix.fd_t,
    closed: bool = false,
    recv_c: Completion = .{},
    send_c: Completion = .{},
    timer_c: Completion = .{},
    sending: bool = false,
    waiting: bool = false,
    in_buf: [4096]u8 = undefined,
    received: usize = 0,
    out_buf: [512]u8 = undefined,
    out: []const u8 = &.{},

    const metadata_handshake = "\x00\x00\x00\x2f\x14\x00d1:md11:ut_metadatai1ee13:metadata_sizei200ee";

    fn close(self: *Conn) void {
        if (self.closed) return;
        self.closed = true;
        self.servers.io.closeSocket(self.fd);
    }

    fn receive(self: *Conn) void {
        self.servers.io.recv(.{ .fd = self.fd, .buf = self.in_buf[self.received..] }, &self.recv_c, self, onRecv) catch self.close();
    }

    fn onRecv(ud: ?*anyopaque, _: *Completion, result: ifc.Result) ifc.CallbackAction {
        const self: *Conn = @ptrCast(@alignCast(ud.?));
        if (self.closed) return .disarm;
        const n = result.recv catch 0;
        if (n == 0) {
            self.close();
            return .disarm;
        }
        if (self.servers.reliable) {
            // One HTTP request can span many reads. Its tail must not
            // trigger a reply to a request we meant to leave unanswered.
            self.received += n;
            const request = self.in_buf[0..self.received];
            if (std.mem.find(u8, request, "\r\n\r\n") == null) {
                if (self.received < self.in_buf.len) self.receive() else self.close();
                return .disarm;
            }
            self.received = 0;
            if (self.servers.tracker) |tracker| {
                if (tracker.reply(request, &self.out_buf)) |out| {
                    self.out = out;
                    self.send();
                } else self.receive();
            } else if (std.mem.startsWith(u8, request, "GET /hangs")) {
                self.receive();
            } else {
                self.out = self.goodAnswer(request.len);
                self.send();
            }
            return .disarm;
        }
        const r = self.servers.rng.random();
        if (self.sending or self.waiting) {
            // It talks while we talk. Keep reading.
        } else switch (r.uintLessThan(u32, 8)) {
            0 => {}, // never answers
            1 => {
                self.close();
                return .disarm;
            },
            2 => {
                r.bytes(&self.out_buf);
                self.answer(self.out_buf[0..r.intRangeAtMost(usize, 1, self.out_buf.len)]);
            },
            else => self.answer(self.goodAnswer(n)),
        }
        if (!self.closed) self.receive();
        return .disarm;
    }

    fn goodAnswer(self: *Conn, n: usize) []const u8 {
        if (self.in_buf[0] != 19 or n < 48) {
            const body = self.servers.rng.random().uintAtMost(usize, 300);
            const head = std.fmt.bufPrint(&self.out_buf, "HTTP/1.1 200 OK\r\nContent-Length: {d}\r\n\r\n", .{body}) catch unreachable;
            @memset(self.out_buf[head.len..][0..body], 'b');
            return self.out_buf[0 .. head.len + body];
        }
        @memcpy(self.out_buf[0..68], "\x13BitTorrent protocol\x00\x00\x00\x00\x00\x10\x00\x00" ++ @as([40]u8, @splat(1)));
        @memcpy(self.out_buf[68..][0..metadata_handshake.len], metadata_handshake);
        return self.out_buf[0 .. 68 + metadata_handshake.len];
    }

    /// Now, or after a while.
    fn answer(self: *Conn, bytes: []const u8) void {
        self.out = bytes;
        if (self.servers.rng.random().boolean()) return self.send();
        self.waiting = true;
        const ns = self.servers.rng.random().uintLessThan(u64, std.time.ns_per_s);
        self.servers.io.timeout(.{ .ns = ns }, &self.timer_c, self, onTimer) catch {
            self.waiting = false;
        };
    }

    fn onTimer(ud: ?*anyopaque, _: *Completion, _: ifc.Result) ifc.CallbackAction {
        const self: *Conn = @ptrCast(@alignCast(ud.?));
        self.waiting = false;
        if (!self.closed) self.send();
        return .disarm;
    }

    fn send(self: *Conn) void {
        self.sending = true;
        self.servers.io.send(.{ .fd = self.fd, .buf = self.out }, &self.send_c, self, onSend) catch {
            self.sending = false;
        };
    }

    fn onSend(ud: ?*anyopaque, _: *Completion, result: ifc.Result) ifc.CallbackAction {
        const self: *Conn = @ptrCast(@alignCast(ud.?));
        self.sending = false;
        if (self.closed) return .disarm;
        self.out = self.out[result.send catch return .disarm ..];
        if (self.out.len > 0) self.send() else if (self.servers.reliable) self.receive();
        return .disarm;
    }
};

const PrivateTracker = struct {
    hash: [20]u8 = undefined,
    peer: [6]u8,
    reject: bool = false,
    hold_scrape: bool = false,
    seeds: u32 = 2,
    started: usize = 0,
    regular: usize = 0,
    announced_port: ?u16 = null,
    stopped_port: ?u16 = null,
    stopped: usize = 0,
    scrapes: usize = 0,

    fn reply(self: *PrivateTracker, request: []const u8, buffer: []u8) ?[]const u8 {
        var body_buffer: [160]u8 = undefined;
        const body = if (std.mem.startsWith(u8, request, "GET /scrape?")) blk: {
            self.scrapes += 1;
            if (self.hold_scrape) return null;
            break :blk std.fmt.bufPrint(&body_buffer, "d5:filesd20:{s}d8:completei{d}e10:downloadedi3e10:incompletei4eeee", .{ &self.hash, self.seeds }) catch unreachable;
        } else blk: {
            if (std.mem.indexOf(u8, request, "&port=")) |at| {
                const number = request[at + "&port=".len ..];
                if (std.mem.indexOfAny(u8, number, "& ")) |end| {
                    self.announced_port = std.fmt.parseInt(u16, number[0..end], 10) catch null;
                }
            }
            if (std.mem.find(u8, request, "event=started") != null) {
                self.started += 1;
            } else if (std.mem.find(u8, request, "event=stopped") != null) {
                self.stopped += 1;
                self.stopped_port = self.announced_port;
            } else {
                self.regular += 1;
            }
            if (self.reject) break :blk "d14:failure reason11:unavailablee";
            break :blk std.fmt.bufPrint(&body_buffer, "d8:intervali10e5:peers6:{s}e", .{&self.peer}) catch unreachable;
        };
        return std.fmt.bufPrint(buffer, "HTTP/1.1 200 OK\r\nContent-Length: {d}\r\n\r\n{s}", .{ body.len, body }) catch unreachable;
    }
};

fn pumpTracker(el: *EventLoop) !void {
    el.http_executor.?.tick();
    try el.io.advance(10 * std.time.ns_per_ms);
}

fn settleAnnounces(el: *EventLoop, session: *const TorrentSession) !void {
    for (0..100) |_| {
        if (!session.hasTrackerRequest(.announce) and el.goodbyes_in_flight == 0) return;
        try pumpTracker(el);
    }
    return error.TrackerDidNotAnswer;
}

test "private tracker failover drops old peers and keeps one tracker active" {
    const allocator = testing.allocator;
    var el = try EventLoop.initBareWithIO(allocator, try SimIO.init(allocator, .{ .seed = 1 }), 0);
    defer el.deinit();
    var primary_tracker = PrivateTracker{ .peer = .{ 127, 0, 0, 2, 0x23, 0x29 } };
    var backup_tracker = PrivateTracker{ .peer = .{ 127, 0, 0, 3, 0x23, 0x2a } };
    var primary = Servers{ .io = &el.io, .allocator = allocator, .rng = .init(1), .reliable = true, .tracker = &primary_tracker };
    var backup = Servers{ .io = &el.io, .allocator = allocator, .rng = .init(2), .reliable = true, .tracker = &backup_tracker };
    try primary.start();
    try backup.start();
    defer {
        primary.stop();
        backup.stop();
        for (0..10) |_| el.io.advance(10 * std.time.ns_per_ms) catch unreachable;
        primary.deinit();
        backup.deinit();
    }
    el.http_executor = try HttpExecutor.create(allocator, &el.io, .{});
    defer {
        el.http_executor.?.destroy();
        el.http_executor = null;
        for (0..10) |_| el.io.advance(10 * std.time.ns_per_ms) catch unreachable;
    }

    var primary_buf: [80]u8 = undefined;
    var backup_buf: [80]u8 = undefined;
    const primary_url = try std.fmt.bufPrint(&primary_buf, "http://127.0.0.1:{d}/announce", .{primary.tcp_port});
    const backup_url = try std.fmt.bufPrint(&backup_buf, "http://127.0.0.1:{d}/announce", .{backup.tcp_port});
    var metainfo_buf: [512]u8 = undefined;
    // The legacy URL deliberately points to the backup. BEP 12 uses the list.
    const metainfo = try std.fmt.bufPrint(&metainfo_buf, "d8:announce{d}:{s}13:announce-listll{d}:{s}el{d}:{s}ee" ++
        "4:infod6:lengthi4e4:name4:test12:piece lengthi4e6:pieces20:abcdefghijklmnopqrst7:privatei1eee", .{ backup_url.len, backup_url, primary_url.len, primary_url, backup_url.len, backup_url });
    var session = try TorrentSession.create(allocator, &el.random, metainfo, "/", null);
    defer session.deinit();
    try session.loadMetainfo();
    session.disable_trackers = true;
    session.shared_event_loop = &el;
    session.tracker_executor = el.http_executor;
    session.state = .downloading;
    const tid = try el.addTorrentContext(.{
        .shared_fds = &.{},
        .info_hash = session.info_hash,
        .peer_id = session.peer_id,
        .is_private = true,
    });
    session.torrent_id_in_shared = tid;
    primary_tracker.hash = session.info_hash;
    backup_tracker.hash = session.info_hash;

    try session.scheduleStartedAnnounce();
    try settleAnnounces(&el, &session);
    try testing.expectEqual(1, primary_tracker.started);
    try testing.expectEqual(0, backup_tracker.started);
    try testing.expectEqual(.working, session.trackerStatus(primary_url).announce.state());
    try testing.expectEqual(1, el.peerCandidateCount(tid));
    const tcp = try el.io.createSocketpair();
    defer el.io.closeSocket(tcp[1]);
    _ = try el.addConnectedPeerWithAddress(tcp[0], tid, net.Address.initIp4(.{ 127, 0, 0, 2 }, 9001));
    try testing.expectEqual(1, el.peerCountForTorrent(tid));

    try testing.expect(session.maybeScrape());
    for (0..100) |_| {
        if (!session.hasTrackerRequest(.scrape)) break;
        try pumpTracker(&el);
    }
    try testing.expectEqual(2, session.scrape_result.?.complete);
    try testing.expectEqual(1, primary_tracker.scrapes);
    try testing.expectEqual(0, backup_tracker.scrapes);

    primary_tracker.reject = true;
    try session.scheduleReannounce();
    try testing.expectEqual(.updating, session.trackerStatus(primary_url).announce.state());
    try settleAnnounces(&el, &session);
    try testing.expectEqual(1, primary_tracker.regular);
    try testing.expectEqual(.failed, session.trackerStatus(primary_url).announce.state());
    try testing.expectEqualStrings("unavailable", session.trackerStatus(primary_url).announce.message());
    try testing.expectEqual(0, backup_tracker.started);
    try testing.expect(session.maybeAnnounce());
    try testing.expectEqual(0, el.peerCountForTorrent(tid));
    try testing.expectEqual(0, el.peerCandidateCount(tid));
    try testing.expect(!session.hasTrackerRequest(.scrape));
    try testing.expectEqual(null, session.scrape_result);
    try settleAnnounces(&el, &session);
    try testing.expectEqual(1, primary_tracker.stopped);
    try testing.expectEqual(1, backup_tracker.started);
    try testing.expectEqual(.working, session.trackerStatus(backup_url).announce.state());
    try testing.expectEqual(1, el.peerCandidateCount(tid));
    const expected_peer = net.Address.initIp4(.{ 127, 0, 0, 3 }, 9002);
    try testing.expect(expected_peer.eql(el.getTorrentContext(tid).?.peer_candidates.entries.items[0].address));

    primary_tracker.reject = false;
    try session.announceToNewTrackers();
    try session.scheduleReannounce();
    try settleAnnounces(&el, &session);
    try testing.expectEqual(1, primary_tracker.started);
    try testing.expectEqual(1, backup_tracker.regular);

    // Leave the old endpoint and then join with the new port. Keep the same
    // tracker even though the primary recovered.
    const old_port = session.port;
    try session.scheduleReannounce();
    session.peerNetworkChanged(49152, false);
    try testing.expect(session.maybeAnnounce());
    try settleAnnounces(&el, &session);
    try testing.expectEqual(1, primary_tracker.started);
    try testing.expectEqual(1, backup_tracker.regular);
    try testing.expectEqual(1, backup_tracker.stopped);
    try testing.expectEqual(old_port, backup_tracker.stopped_port.?);
    try testing.expectEqual(2, backup_tracker.started);
    try testing.expectEqual(49152, backup_tracker.announced_port.?);

    // The backup has a scrape pending when the user removes its URL.
    backup_tracker.hold_scrape = true;
    try testing.expect(session.maybeScrape());
    for (0..100) |_| {
        if (backup_tracker.scrapes == 1) break;
        try pumpTracker(&el);
    }
    try testing.expectEqual(1, backup_tracker.scrapes);
    try testing.expect(session.hasTrackerRequest(.scrape));
    try session.removeTrackerUrls(&.{backup_url});
    try testing.expectEqual(0, el.peerCandidateCount(tid));
    try testing.expect(!session.hasTrackerRequest(.scrape));
    try session.announceToNewTrackers();
    try settleAnnounces(&el, &session);
    try testing.expectEqual(2, backup_tracker.stopped);
    try testing.expectEqual(2, primary_tracker.started);

    // A stop while the next started announce is connecting must not send
    // the tracker a goodbye without a matching join (whole-daemon seed 1077).
    session.leaveTrackers();
    try settleAnnounces(&el, &session);
    try session.scheduleStartedAnnounce();
    el.http_executor.?.tick();
    try testing.expectEqual(2, primary_tracker.started);
    session.leaveTrackers();
    try settleAnnounces(&el, &session);
    try testing.expectEqual(3, primary_tracker.started);
    try testing.expectEqual(3, primary_tracker.stopped);
}

test "torrents info sorts and filters by current transfer speeds" {
    const allocator = testing.allocator;
    var el = try EventLoop.initBareWithIO(allocator, try SimIO.init(allocator, .{}), 0);
    defer el.deinit();
    const Manager = varuna.daemon.session_manager.SessionManagerOf(SimIO);
    var manager = Manager.init(allocator);
    defer manager.deinit();
    manager.shared_event_loop = &el;

    for ([_]struct { magnet: []const u8, down: u64, up: u64 }{
        .{ .magnet = "magnet:?xt=urn:btih:0000000000000000000000000000000000000001&dn=one", .down = 10, .up = 50 },
        .{ .magnet = "magnet:?xt=urn:btih:0000000000000000000000000000000000000002&dn=two", .down = 60, .up = 20 },
    }) |fixture| {
        const torrent = try manager.addMagnet(fixture.magnet, "/data", .{ .stopped = true });
        torrent.state = .downloading;
        torrent.torrent_id_in_shared = try el.addTorrentContext(.{
            .shared_fds = &.{},
            .info_hash = torrent.info_hash,
            .peer_id = torrent.peer_id,
            .current_dl_speed = fixture.down,
            .current_ul_speed = fixture.up,
        });
    }

    var handler: varuna.rpc.handlers.ApiHandlerOf(SimIO) = .{
        .session_manager = &manager,
        .sync_state = .{ .allocator = allocator },
        .peer_sync_state = .{ .allocator = allocator },
    };
    const sid = handler.session_store.createSession(&el.random);
    const info = "/api/v2/torrents/info?";
    for ([_]struct { path: []const u8, names: []const []const u8 }{
        .{ .path = info ++ "sort=dlspeed&reverse=true", .names = &.{ "two", "one" } },
        .{ .path = info ++ "sort=upspeed&reverse=true", .names = &.{ "one", "two" } },
        .{ .path = info ++ "filter=active&sort=hash", .names = &.{ "one", "two" } },
        .{ .path = info ++ "filter=stalled", .names = &.{} },
        .{ .path = info ++ "private=false", .names = &.{} },
    }) |case| {
        const response = handler.handle(allocator, .{ .method = "GET", .path = case.path, .body = "", .cookie_sid = &sid });
        defer if (response.owned_body) |body| allocator.free(body);
        if (response.stream) |stream| {
            stream.deinit();
            return error.TestExpectedShortResponse;
        }
        try testing.expectEqual(200, response.status);
        const parsed = try std.json.parseFromSlice([]struct { name: []const u8 }, allocator, response.body, .{ .ignore_unknown_fields = true });
        defer parsed.deinit();
        try testing.expectEqual(case.names.len, parsed.value.len);
        for (case.names, parsed.value) |name, row| try testing.expectEqualStrings(name, row.name);
    }
}

test "public tracker rows attribute announces and scrapes to their own URLs" {
    const allocator = testing.allocator;
    var el = try EventLoop.initBareWithIO(allocator, try SimIO.init(allocator, .{ .seed = 1 }), 0);
    defer el.deinit();
    var rejected_tracker = PrivateTracker{ .peer = .{ 127, 0, 0, 2, 0x23, 0x29 }, .reject = true, .seeds = 17 };
    var working_tracker = PrivateTracker{ .peer = .{ 127, 0, 0, 3, 0x23, 0x2a }, .seeds = 29 };
    var first = Servers{ .io = &el.io, .allocator = allocator, .rng = .init(1), .reliable = true, .tracker = &rejected_tracker };
    var second = Servers{ .io = &el.io, .allocator = allocator, .rng = .init(2), .reliable = true, .tracker = &working_tracker };
    try first.start();
    try second.start();
    defer {
        first.stop();
        second.stop();
        for (0..10) |_| el.io.advance(10 * std.time.ns_per_ms) catch unreachable;
        first.deinit();
        second.deinit();
    }
    el.http_executor = try HttpExecutor.create(allocator, &el.io, .{});
    defer {
        el.http_executor.?.destroy();
        el.http_executor = null;
        for (0..10) |_| el.io.advance(10 * std.time.ns_per_ms) catch unreachable;
    }

    var urls: [2][80]u8 = undefined;
    const first_url = try std.fmt.bufPrint(&urls[0], "http://127.0.0.1:{d}/announce", .{first.tcp_port});
    const second_url = try std.fmt.bufPrint(&urls[1], "http://127.0.0.1:{d}/announce", .{second.tcp_port});
    var metainfo_buf: [512]u8 = undefined;
    const metainfo = try std.fmt.bufPrint(&metainfo_buf, "d8:announce{d}:{s}13:announce-listll{d}:{s}{d}:{s}ee" ++
        "4:infod6:lengthi4e4:name4:test12:piece lengthi4e6:pieces20:abcdefghijklmnopqrstee", .{
        first_url.len, first_url, first_url.len, first_url, second_url.len, second_url,
    });
    var session = try TorrentSession.create(allocator, &el.random, metainfo, "/", null);
    defer session.deinit();
    try session.loadMetainfo();
    session.shared_event_loop = &el;
    session.tracker_executor = el.http_executor;
    session.state = .downloading;
    rejected_tracker.hash = session.info_hash;
    working_tracker.hash = session.info_hash;

    const Manager = varuna.daemon.session_manager.SessionManagerOf(SimIO);
    var manager = Manager.init(allocator);
    defer manager.deinit();
    try manager.sessions.put(&session.info_hash_hex, &session);
    defer _ = manager.sessions.remove(&session.info_hash_hex);

    const before = try manager.getSessionTrackers(allocator, &session.info_hash_hex);
    defer Manager.freeTrackerInfos(allocator, before);
    try testing.expectEqual(2, before.len);
    try testing.expectEqual(1, before[0].status);
    try testing.expectEqual(1, before[1].status);
    try testing.expectEqual(null, before[0].last_attempt);

    try session.scheduleStartedAnnounce();
    try testing.expectEqual(.updating, session.trackerStatus(first_url).announce.state());
    try testing.expectEqual(.updating, session.trackerStatus(second_url).announce.state());
    try settleAnnounces(&el, &session);
    try testing.expect(session.maybeScrape());
    for (0..100) |_| {
        if (!session.hasTrackerRequest(.scrape)) break;
        try pumpTracker(&el);
    }
    const rows = try manager.getSessionTrackers(allocator, &session.info_hash_hex);
    defer Manager.freeTrackerInfos(allocator, rows);
    try testing.expectEqualStrings(first_url, rows[0].url);
    try testing.expectEqualStrings(second_url, rows[1].url);
    try testing.expectEqual(0, rows[1].tier);
    try testing.expectEqual(4, rows[0].status);
    try testing.expectEqualStrings("unavailable", rows[0].msg);
    try testing.expectEqual(17, rows[0].num_seeds);
    try testing.expectEqual(0, rows[0].num_peers);
    try testing.expectEqual(1, rows[0].consecutive_failures);
    try testing.expect(rows[0].last_attempt != null);
    try testing.expectEqual(null, rows[0].last_success);
    try testing.expect(rows[0].last_failure != null);
    try testing.expect(rows[0].next_announce != null);
    try testing.expectEqual(2, rows[1].status);
    try testing.expectEqual(29, rows[1].num_seeds);
    try testing.expectEqual(1, rows[1].num_peers);
    try testing.expect(rows[1].last_success != null);

    rejected_tracker.hold_scrape = true;
    session.last_scrape_time = 0;
    try testing.expect(session.maybeScrape());
    for (0..100) |_| {
        if (rejected_tracker.scrapes == 2) break;
        try pumpTracker(&el);
    }
    try testing.expectEqual(.updating, session.trackerStatus(first_url).scrape.state());
    try session.removeTrackerUrls(&.{first_url});
    for (0..100) |_| {
        if (!session.hasTrackerRequest(.scrape)) break;
        try pumpTracker(&el);
    }
    try testing.expect(!session.hasTrackerRequest(.scrape));
    try testing.expectEqual(.waiting, session.trackerStatus(first_url).announce.state());
    try testing.expectEqual(.working, session.trackerStatus(second_url).announce.state());
}

/// One request. Like any owner it frees its buffer when it gets the result.
const Request = struct {
    allocator: std.mem.Allocator,
    target: ?[]u8 = null,
    handle: u64 = 0,
    done: bool = false,

    fn finish(self: *Request) void {
        if (self.done) @panic("a request reported its result twice");
        self.done = true;
        if (self.target) |target| self.allocator.free(target);
        self.target = null;
    }

    fn onHttp(ctx: *anyopaque, _: HttpExecutor.RequestResult) void {
        const self: *Request = @ptrCast(@alignCast(ctx));
        self.finish();
    }

    fn onUdp(ctx: *anyopaque, _: UdpExecutor.RequestResult) void {
        const self: *Request = @ptrCast(@alignCast(ctx));
        self.finish();
    }
};

const Which = enum { http, udp, dns, metadata, peers };

const World = struct {
    allocator: std.mem.Allocator,
    io: *SimIO,
    rng: std.Random.DefaultPrng,
    servers: Servers,
    requests: std.ArrayList(*Request) = .empty,

    fn newRequest(self: *World, target_len: ?usize) !*Request {
        const request = try self.allocator.create(Request);
        request.* = .{ .allocator = self.allocator };
        if (target_len) |len| request.target = try self.allocator.alloc(u8, len);
        try self.requests.append(self.allocator, request);
        return request;
    }

    fn trackerHost(self: *World) []const u8 {
        return if (dns.uses_cares and self.rng.random().boolean()) "tracker.example" else "127.0.0.1";
    }

    fn submitHttp(self: *World, executor: *HttpExecutor) !void {
        const r = self.rng.random();
        const request = try self.newRequest(if (r.boolean()) 300 else null);
        const host = self.trackerHost();
        var job = HttpExecutor.Job{
            .context = request,
            .on_complete = Request.onHttp,
            .url_len = undefined,
            .host_len = @intCast(host.len),
            .target_buf = request.target,
        };
        @memcpy(job.host[0..job.host_len], host);
        const url = try std.fmt.bufPrint(&job.url, "http://{s}:{d}/x", .{ host, self.servers.tcp_port });
        job.url_len = @intCast(url.len);
        request.handle = @backingInt(try executor.submit(job));
    }

    fn submitUdp(self: *World, executor: *UdpExecutor) !void {
        const request = try self.newRequest(null);
        var job = UdpExecutor.Job{
            .context = request,
            .on_complete = Request.onUdp,
            .port = self.servers.udp_port,
            .info_hash = @splat(1),
            .peer_id = @splat(2),
            .kind = if (self.rng.random().boolean()) .announce else .scrape,
        };
        try job.setHost(self.trackerHost());
        request.handle = @backingInt(try executor.submit(job));
    }

    fn pass(self: *World, max_ms: u64) !void {
        try self.io.advance(self.rng.random().uintLessThan(u64, max_ms * std.time.ns_per_ms));
    }

    /// Requests come in while others are answered, stall or time out.
    fn runExecutor(self: *World, executor: anytype, comptime submit: anytype) !void {
        const r = self.rng.random();
        for (0..300) |_| {
            if (r.uintLessThan(u32, 4) == 0) try submit(self, executor);
            if (self.requests.items.len > 0 and r.uintLessThan(u32, 8) == 0) {
                // From now on its buffer is gone, and a result is one too many.
                const recent = self.requests.items[self.requests.items.len -| 8..];
                const request = recent[r.uintLessThan(usize, recent.len)];
                executor.cancel(@fromBackingInt(@intCast(request.handle)));
                if (!request.done) request.finish();
            }
            // The executors look at the real clock, so time out by hand.
            for (executor.slots) |*slot| {
                if (slot.state == .free) continue;
                if (r.uintLessThan(u32, 50) == 0) slot.deadline = 0;
                if (@hasField(@TypeOf(slot.*), "last_send_time") and r.uintLessThan(u32, 8) == 0) slot.last_send_time = 0;
            }
            executor.tick();
            try self.pass(20);
        }
        if (r.boolean()) return executor.destroy(); // in the middle of the work

        for (0..1000) |_| {
            for (self.requests.items) |request| {
                if (!request.done) break;
            } else break;
            for (executor.slots) |*slot| slot.deadline = 0;
            executor.tick();
            try self.pass(20);
        } else return error.RequestNeverEnded;
        for (0..50) |_| try self.pass(20);
        for (executor.slots) |*slot| if (slot.state != .free) return error.SlotLost;
        executor.destroy();
    }

    fn onQuery(ud: ?*anyopaque, query: *Query, _: dns.cares_async.ResolveResult) void {
        const slot: *?*Query = @ptrCast(@alignCast(ud.?));
        if (slot.* != query) @panic("a query reported its result twice");
        slot.* = null;
        query.destroy();
    }

    fn runQueries(self: *World) !void {
        const r = self.rng.random();
        var address = loopback;
        address.setPort(self.servers.udp_port);
        var resolver = try Resolver.init(self.allocator, self.io, .{ .servers = &.{address}, .total_timeout_ms = 90 });
        defer resolver.deinit(self.allocator);
        var queries: [4]?*Query = @splat(null);
        for (0..300) |_| {
            const slot = &queries[r.uintLessThan(usize, queries.len)];
            if (slot.*) |query| {
                if (r.uintLessThan(u32, 8) == 0) {
                    slot.* = null;
                    query.destroy();
                }
            } else {
                const result = try resolver.resolveAsync("tracker.example.", 80, @ptrCast(slot), onQuery);
                if (result == .pending) slot.* = result.pending;
            }
            resolver.tick();
            try self.pass(20);
        }
        for (&queries) |*slot| if (slot.*) |query| {
            slot.* = null;
            query.destroy();
        };
    }

    fn runMetadata(self: *World) !void {
        const r = self.rng.random();
        var good = loopback;
        good.setPort(self.servers.tcp_port);
        var dead = loopback;
        dead.setPort(1);
        const peers = [_]net.Address{ good, dead, good, good, dead, good, good, good };
        for (0..8) |_| {
            const fetch = try MetadataFetch.create(self.allocator, self.io, @splat(1), @splat(2), 6881, false, &peers, null, null);
            fetch.start();
            for (0..r.uintLessThan(usize, 60)) |i| {
                fetch.tick(@intCast(i));
                if (r.uintLessThan(u32, 16) == 0) try fetch.addPeers(&.{ good, dead });
                try self.pass(50);
            }
            fetch.destroy();
        }
    }

    fn run(self: *World, which: Which) !void {
        try self.servers.start();
        var random = Random.simRandom(self.rng.random().int(u64));
        const servers = [_]net.Address{self.io.localAddress(self.servers.udp_fd).?};
        switch (which) {
            .http => {
                // Without room in the queue, there is no executor yet.
                const executor = while (true) break HttpExecutor.create(self.allocator, self.io, .{ .max_concurrent = 3, .max_per_host = 3, .dns_servers = &servers }) catch continue;
                try self.runExecutor(executor, submitHttp);
            },
            .udp => {
                const executor = while (true) break UdpExecutor.create(self.allocator, self.io, &random, .{ .max_slots = 3, .dns_servers = &servers }) catch continue;
                try self.runExecutor(executor, submitUdp);
            },
            .dns => if (dns.uses_cares) try self.runQueries(),
            .metadata => try self.runMetadata(),
            .peers => unreachable, // the event loop has its own SimIO
        }
        // The owner is gone. What it left behind must end by itself.
        for (0..200) |_| try self.pass(50);
        self.servers.stop();
        for (0..200) |_| try self.pass(50);
    }

    fn deinit(self: *World) void {
        self.servers.deinit();
        for (self.requests.items) |request| {
            if (request.target) |target| self.allocator.free(target);
            self.allocator.destroy(request);
        }
        self.requests.deinit(self.allocator);
    }
};

fn passEventLoop(el: *EventLoop, ns: u64) !void {
    try el.tick();
    el.clock.advanceNs(@intCast(ns));
    try el.io.advance(ns);
}

/// Peers connect to the servers, to each other and to nobody, until the event
/// loop ends in the middle of it.
fn runEventLoop(allocator: std.mem.Allocator, io: SimIO, seed: u64) !void {
    var rng = std.Random.DefaultPrng.init(seed);
    const r = rng.random();
    var el = try EventLoop.initBareWithIO(allocator, io, 0);
    el.encryption_mode = .disabled;
    el.clock = varuna.runtime.Clock.simAtSecs(1_000_000);
    var servers = Servers{ .io = &el.io, .allocator = allocator, .rng = .init(seed +% 1) };
    defer servers.deinit();
    try servers.start();

    const no_fds = [_]posix.fd_t{};
    const torrent = try el.addTorrentContext(.{
        .shared_fds = no_fds[0..],
        .info_hash = @splat(1),
        .peer_id = @splat(2),
    });
    var good = loopback;
    good.setPort(servers.tcp_port);
    for (0..100) |_| {
        if (r.uintLessThan(u32, 3) == 0) {
            const address = if (r.boolean()) good else net.Address.initIp4(.{ 10, 0, 0, r.int(u8) }, 6881);
            _ = el.addPeerForTorrent(address, torrent) catch {};
        }
        if (r.uintLessThan(u32, 10) == 0) {
            const slot = r.uintLessThan(u16, 8);
            if (el.peers[slot].state != .free) el.removePeer(slot);
        }
        try passEventLoop(&el, r.uintLessThan(u64, 50 * std.time.ns_per_ms));
    }
    servers.stop();
    for (0..200) |_| try passEventLoop(&el, 50 * std.time.ns_per_ms);

    for (0..r.uintLessThan(u32, 5)) |i| {
        _ = el.addPeerForTorrent(net.Address.initIp4(.{ 10, 0, 1, @intCast(i) }, 6881), torrent) catch {};
        for (0..r.uintLessThan(u32, 4)) |_| try passEventLoop(&el, std.time.ns_per_ms);
    }
    el.deinit();
}

fn simulate(which: Which) !void {
    const log_level = testing.log_level;
    testing.log_level = .err; // the failures here are expected
    defer testing.log_level = log_level;
    for (options.first_seed..options.first_seed + options.seeds) |seed| {
        errdefer printReport("{t}: failed with seed {d}\n", .{ which, seed });
        if (options.verbose) printReport("{t}: seed {d}\n", .{ which, seed });

        var loans = LoanCheckingAllocator{ .child = testing.allocator };
        const allocator = loans.allocator();
        var io = try SimIO.init(testing.allocator, .{
            .seed = seed,
            .hostility = if (seed % 2 == 0) .standard else .severe,
            .recv_queue_capacity_bytes = 4096,
        });
        if (which == .peers) {
            try runEventLoop(allocator, io, seed);
            continue;
        }
        var world = World{
            .allocator = allocator,
            .io = &io,
            .rng = .init(seed),
            .servers = .{ .io = &io, .allocator = allocator, .rng = .init(seed +% 1) },
        };
        try world.run(which);
        io.checkAllReturned();
        io.deinit();
        world.deinit();
    }
}

test "HTTP requests on a hostile kernel" {
    try simulate(.http);
}

test "UDP tracker requests on a hostile kernel" {
    try simulate(.udp);
}

test "DNS queries on a hostile kernel" {
    if (!dns.uses_cares) return error.SkipZigTest;
    try simulate(.dns);
}

test "metadata fetches on a hostile kernel" {
    try simulate(.metadata);
}

test "peers of an event loop on a hostile kernel" {
    try simulate(.peers);
}

const Counter = struct {
    answered: u32 = 0,
    failed: u32 = 0,
    /// The tracker never answers these requests, whatever it does with others.
    hangs: bool = false,

    const hanging_hash: [20]u8 = @splat(3);

    fn onHttp(ctx: *anyopaque, result: HttpExecutor.RequestResult) void {
        const self: *Counter = @ptrCast(@alignCast(ctx));
        if (result.err == null) self.answered += 1 else self.failed += 1;
    }

    fn onUdp(ctx: *anyopaque, result: UdpExecutor.RequestResult) void {
        const self: *Counter = @ptrCast(@alignCast(ctx));
        if (result.err == null) self.answered += 1 else self.failed += 1;
    }
};

fn submitTo(executor: anytype, counter: *Counter, host: []const u8, port: u16) !void {
    if (@TypeOf(executor) == *UdpExecutor) {
        var job = UdpExecutor.Job{ .context = counter, .on_complete = Counter.onUdp, .port = port, .info_hash = if (counter.hangs) Counter.hanging_hash else @splat(1), .peer_id = @splat(2) };
        try job.setHost(host);
        _ = try executor.submit(job);
    } else {
        var job = HttpExecutor.Job{ .context = counter, .on_complete = Counter.onHttp };
        job.url_len = @intCast((try std.fmt.bufPrint(&job.url, "http://{s}:{d}/{s}", .{ host, port, if (counter.hangs) "hangs" else "x" })).len);
        _ = try executor.submit(job);
    }
}

test "tracker shutdown drains a stalled connect after DNS without another event loop tick" {
    const a = testing.allocator;
    inline for (.{ HttpExecutor, UdpExecutor }) |Executor| {
        var io = try SimIO.init(a, .{ .faults = .{ .connect_stall_probability = 1 } });
        defer io.deinit();
        var random = Random.simRandom(5);
        const executor = if (Executor == HttpExecutor) try Executor.create(a, &io, .{}) else try Executor.create(a, &io, &random, .{});
        var result: Counter = .{};
        try submitTo(executor, &result, "192.0.2.41", 80);
        executor.tick();
        try io.tick(0);
        try testing.expect(io.pending_len != 0);
        executor.destroyAndDrain();
        // The event loop can stop as soon as the executor returns.
        const remaining = io.pending_len;
        if (remaining != 0) try io.tick(1);
        try testing.expectEqual(0, remaining);
        try testing.expectEqual(0, result.answered + result.failed);
        io.checkAllReturned();
    }
}

test "c-ares SimIO resolves tracker names for both executors and drops pending callbacks on destruction" {
    if (!dns.uses_cares) return error.SkipZigTest;
    const a = testing.allocator;
    inline for (.{ HttpExecutor, UdpExecutor }) |Executor| {
        var io = try SimIO.init(a, .{ .seed = 7 });
        defer io.deinit();
        var servers = Servers{ .io = &io, .allocator = a, .rng = .init(7), .reliable = true };
        defer servers.deinit();
        try servers.start();
        var random = Random.simRandom(5);
        const nameservers = [_]net.Address{io.localAddress(servers.udp_fd).?};
        const http = Executor == HttpExecutor;
        const port = if (http) servers.tcp_port else servers.udp_port;
        const executor = if (http) try Executor.create(a, &io, .{ .dns_servers = &nameservers }) else try Executor.create(a, &io, &random, .{ .dns_servers = &nameservers });
        var ok: Counter = .{};
        try submitTo(executor, &ok, "tracker.test", port);
        for (0..100) |_| {
            executor.tick();
            try io.advance(std.time.ns_per_ms);
            if (ok.answered == 1) break;
        }
        try testing.expectEqual(1, ok.answered);
        try testing.expect(servers.dns_count > 0);
        const before = servers.dns_count;
        var pending: Counter = .{};
        servers.wrong_id = true;
        try submitTo(executor, &pending, "another.test", port);
        for (0..50) |_| {
            executor.tick();
            try io.advance(std.time.ns_per_ms);
        }
        try testing.expect(servers.dns_count > before);
        try testing.expectEqual(0, pending.answered + pending.failed);
        executor.destroyAndDrain();
        servers.stop();
        for (0..10) |_| try io.advance(std.time.ns_per_s);
        try testing.expectEqual(0, pending.answered + pending.failed);
        io.checkAllReturned();
    }
}

test "c-ares SimIO delivers NXDOMAIN and expires a silent lookup on virtual time" {
    if (!dns.uses_cares) return error.SkipZigTest;
    const a = testing.allocator;
    var io = try SimIO.init(a, .{ .seed = 4 });
    defer io.deinit();
    var servers = Servers{ .io = &io, .allocator = a, .rng = .init(4), .reliable = true, .dns_reply = .nx_domain };
    defer servers.deinit();
    try servers.start();
    var resolver = try Resolver.init(a, &io, .{ .servers = &.{io.localAddress(servers.udp_fd).?}, .total_timeout_ms = 100 });
    const Outcome = struct {
        result: ?dns.cares_async.ResolveResult = null,
        fn done(ctx: ?*anyopaque, job: *Query, result: dns.cares_async.ResolveResult) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            if (self.result != null) @panic("duplicate DNS callback");
            self.result = result;
            job.destroy();
        }
    };
    var first: Outcome = .{};
    _ = try resolver.resolveAsync("negative.test", 80, &first, Outcome.done);
    for (0..50) |_| {
        try io.advance(std.time.ns_per_ms);
        resolver.tick();
    }
    try testing.expect(first.result != null and first.result.? == .nx_domain);
    servers.wrong_id = true;
    var second: Outcome = .{};
    _ = try resolver.resolveAsync("timeout.test", 80, &second, Outcome.done);
    try io.advance(99 * std.time.ns_per_ms);
    resolver.tick();
    try testing.expect(second.result == null);
    try io.advance(std.time.ns_per_ms);
    resolver.tick();
    try testing.expectEqual(error.DnsTimeout, second.result.?.failed);
    resolver.deinit(a);
    servers.stop();
    for (0..10) |_| try io.advance(std.time.ns_per_s);
    io.checkAllReturned();
}

/// A thousand torrents have a tracker that says nothing, and a few have one that
/// works. `patience_s` is how long one request waits for an answer.
fn expectSilentTrackerHoldsUpNobody(executor: anytype, io: *SimIO, port: u16, patience_s: u32) !void {
    // Nobody reads what this one gets.
    const silent = try boundSocket(io, if (@TypeOf(executor) == *UdpExecutor) posix.SOCK.DGRAM else posix.SOCK.STREAM);
    defer io.closeSocket(silent);
    if (@TypeOf(executor) == *HttpExecutor) {
        var c = Completion{};
        var wait = Wait{};
        try io.listen(.{ .fd = silent }, &c, &wait, Wait.callback);
        try (try wait.finish(io)).listen;
    }
    const silent_port = io.localAddress(silent).?.getPort();

    executor.clock = Clock.simAtSecs(1_000_000);
    var unlucky = Counter{};
    var live = Counter{};
    for (0..1000) |_| try submitTo(executor, &unlucky, "127.0.0.1", silent_port);
    for (0..20) |_| try submitTo(executor, &live, "127.0.0.1", port);
    for (1..patience_s + 5) |second| {
        for (0..100) |_| {
            executor.tick();
            try io.advance(10 * std.time.ns_per_ms);
        }
        executor.clock.advanceSecs(1);
        if (second == 2) {
            try testing.expectEqual(20, live.answered);
            try testing.expectEqual(0, unlucky.failed);
        }
    }
    // The first ones have found out for all.
    try testing.expectEqual(1000, unlucky.failed);

    // It is not given up for good.
    try submitTo(executor, &unlucky, "127.0.0.1", silent_port);
    executor.tick();
    try testing.expectEqual(1000, unlucky.failed);
}

test "a silent tracker holds up nobody but itself" {
    const log_level = testing.log_level;
    testing.log_level = .err;
    defer testing.log_level = log_level;
    const allocator = testing.allocator;
    for ([_]bool{ true, false }) |http| {
        var io = try SimIO.init(allocator, .{ .seed = 1 });
        defer io.deinit();
        var servers = Servers{ .io = &io, .allocator = allocator, .rng = .init(1), .reliable = true };
        defer servers.deinit();
        try servers.start();
        if (http) {
            const executor = try HttpExecutor.create(allocator, &io, .{});
            try expectSilentTrackerHoldsUpNobody(executor, &io, servers.tcp_port, 60);
            executor.destroy();
        } else {
            var random = Random.simRandom(1);
            const executor = try UdpExecutor.create(allocator, &io, &random, .{});
            try expectSilentTrackerHoldsUpNobody(executor, &io, servers.udp_port, 120);
            executor.destroy();
        }
        servers.stop();
        for (0..100) |_| try io.advance(std.time.ns_per_s);
    }
}

/// A tracker says nothing about two torrents, but answers for the others. The
/// others may be saying goodbye, and nobody repeats that.
fn expectOthersAreAnswered(executor: anytype, io: *SimIO, port: u16, patience_s: u32) !void {
    executor.clock = Clock.simAtSecs(1_000_000);
    var others = Counter{};
    // UDP: so that it has a connection id, and its next request is an announce.
    try submitTo(executor, &others, "127.0.0.1", port);
    try passSeconds(executor, io, 2);
    try testing.expectEqual(1, others.answered);

    var unlucky = Counter{ .hangs = true };
    for (0..2) |_| try submitTo(executor, &unlucky, "127.0.0.1", port);
    for (0..20) |_| try submitTo(executor, &others, "127.0.0.1", port);
    try passSeconds(executor, io, 2 * patience_s + 5);
    try testing.expectEqual(2, unlucky.failed);
    try testing.expectEqual(0, others.failed);
    try testing.expectEqual(21, others.answered);
}

fn passSeconds(executor: anytype, io: *SimIO, seconds: u32) !void {
    for (0..seconds) |_| {
        for (0..100) |_| {
            executor.tick();
            try io.advance(10 * std.time.ns_per_ms);
        }
        executor.clock.advanceSecs(1);
    }
}

test "a request without an answer does not cost other torrents theirs" {
    const log_level = testing.log_level;
    testing.log_level = .err;
    defer testing.log_level = log_level;
    const allocator = testing.allocator;
    for ([_]bool{ true, false }) |http| {
        var io = try SimIO.init(allocator, .{ .seed = 1 });
        defer io.deinit();
        var servers = Servers{ .io = &io, .allocator = allocator, .rng = .init(1), .reliable = true };
        defer servers.deinit();
        try servers.start();
        if (http) {
            // Always split the request, even if the DNS backend changes
            // which simulated operations draw random numbers.
            io.config.hostility.short_stream = 1;
            const executor = try HttpExecutor.create(allocator, &io, .{});
            try expectOthersAreAnswered(executor, &io, servers.tcp_port, 30);
            executor.destroy();
        } else {
            var random = Random.simRandom(1);
            const executor = try UdpExecutor.create(allocator, &io, &random, .{});
            try expectOthersAreAnswered(executor, &io, servers.udp_port, 120);
            executor.destroy();
        }
        servers.stop();
        for (0..100) |_| try io.advance(std.time.ns_per_s);
    }
}

fn proxy_listener(io: *SimIO) !posix.fd_t {
    const listener = try boundSocket(io, posix.SOCK.STREAM);
    errdefer io.closeSocket(listener);
    var wait = Wait{};
    var completion = Completion{};
    try io.listen(.{ .fd = listener }, &completion, &wait, Wait.callback);
    try (try wait.finish(io)).listen;
    return listener;
}

fn await_proxy_op(io: *SimIO, completion: *Completion, wait: *Wait) !ifc.Result {
    for (0..100) |_| {
        try io.advance(std.time.ns_per_ms);
        if (wait.result) |result| return result;
    }
    var cancel = Completion{};
    var canceled = Wait{};
    try io.cancel(.{ .target = completion }, &cancel, &canceled, Wait.callback);
    _ = try canceled.finish(io);
    return wait.finish(io);
}

fn accept_proxy(io: *SimIO, listener: posix.fd_t) !posix.fd_t {
    var wait = Wait{};
    var completion = Completion{};
    try io.accept(.{ .fd = listener }, &completion, &wait, Wait.callback);
    return (try (try await_proxy_op(io, &completion, &wait)).accept).fd;
}

fn expect_proxy_bytes(io: *SimIO, fd: posix.fd_t, expected: []const u8) !void {
    var buf: [512]u8 = undefined;
    var read: usize = 0;
    while (read < expected.len) {
        var wait = Wait{};
        var completion = Completion{};
        try io.recv(.{ .fd = fd, .buf = buf[read..expected.len] }, &completion, &wait, Wait.callback);
        const n = try (try await_proxy_op(io, &completion, &wait)).recv;
        if (n == 0) return error.EndOfStream;
        read += n;
    }
    try testing.expectEqualSlices(u8, expected, buf[0..read]);
}

fn write_proxy_bytes(io: *SimIO, fd: posix.fd_t, data: []const u8) !void {
    var sent: usize = 0;
    while (sent < data.len) {
        var wait = Wait{};
        var completion = Completion{};
        try io.send(.{ .fd = fd, .buf = data[sent..] }, &completion, &wait, Wait.callback);
        const n = try (try await_proxy_op(io, &completion, &wait)).send;
        if (n == 0) return error.EndOfStream;
        sent += n;
    }
}

test "SOCKS5 sends HTTP destination names to an authenticated proxy" {
    const a = testing.allocator;
    var io = try SimIO.init(a, .{ .seed = 1 });
    defer io.deinit();
    const listener = try proxy_listener(&io);
    defer io.closeSocket(listener);
    const executor = try HttpExecutor.create(a, &io, .{ .proxy = .{
        .mode = .socks5,
        .endpoint = io.localAddress(listener).?,
        .username = "user",
        .password = "pass",
    } });
    defer executor.destroyAndDrain();
    var ok: Counter = .{};
    try submitTo(executor, &ok, "tracker.test", 80);
    executor.tick();

    const fd = try accept_proxy(&io, listener);
    defer io.closeSocket(fd);
    try expect_proxy_bytes(&io, fd, "\x05\x01\x02");
    try write_proxy_bytes(&io, fd, "\x05");
    try write_proxy_bytes(&io, fd, "\x02");
    try expect_proxy_bytes(&io, fd, "\x01\x04user\x04pass");
    try write_proxy_bytes(&io, fd, "\x01\x00");
    try expect_proxy_bytes(&io, fd, "\x05\x01\x00\x03\x0ctracker.test\x00\x50");
    try write_proxy_bytes(&io, fd, "\x05\x00\x00\x01\x00\x00\x00\x00\x00\x00");
    try expect_proxy_bytes(&io, fd, "GET /x HTTP/1.1\r\n");
    try write_proxy_bytes(&io, fd, "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok");
    for (0..100) |_| {
        try io.advance(std.time.ns_per_ms);
        if (ok.answered + ok.failed != 0) break;
    }
    try testing.expectEqual(1, ok.answered);
}

fn read_relay_packet(io: *SimIO, fd: posix.fd_t, sender: *net.Address, buf: []u8) ![]const u8 {
    var wait = Wait{};
    var completion = Completion{};
    var iov = [_]posix.iovec{.{ .base = buf.ptr, .len = buf.len }};
    var msg = std.mem.zeroes(posix.msghdr);
    msg.name = @ptrCast(sender);
    msg.namelen = @sizeOf(net.Address);
    msg.iov = &iov;
    msg.iovlen = 1;
    try io.recvmsg(.{ .fd = fd, .msg = &msg }, &completion, &wait, Wait.callback);
    return buf[0..try (try await_proxy_op(io, &completion, &wait)).recvmsg];
}

fn write_relay_packet(io: *SimIO, fd: posix.fd_t, client: *net.Address, bytes: []const u8) !void {
    var wait = Wait{};
    var completion = Completion{};
    var iov = [_]posix.iovec_const{.{ .base = bytes.ptr, .len = bytes.len }};
    var msg = std.mem.zeroes(posix.msghdr_const);
    msg.name = @ptrCast(client);
    msg.namelen = client.getOsSockLen();
    msg.iov = &iov;
    msg.iovlen = 1;
    try io.sendmsg(.{ .fd = fd, .msg = &msg }, &completion, &wait, Wait.callback);
    try testing.expectEqual(bytes.len, try (try await_proxy_op(io, &completion, &wait)).sendmsg);
}

test "SOCKS5 relays a named UDP tracker and fails closed when the control socket closes" {
    const a = testing.allocator;
    var io = try SimIO.init(a, .{ .seed = 1 });
    defer io.deinit();
    const listener = try proxy_listener(&io);
    defer io.closeSocket(listener);
    const udp = try boundSocket(&io, posix.SOCK.DGRAM);
    defer io.closeSocket(udp);
    var random = Random.simRandom(1);
    const executor = try UdpExecutor.create(a, &io, &random, .{ .proxy = .{
        .mode = .socks5,
        .endpoint = io.localAddress(listener).?,
    } });
    defer executor.destroy();
    const proxy = varuna.io.proxy;

    for ([_]bool{ false, true }) |close_early| {
        var counter: Counter = .{};
        try submitTo(executor, &counter, "tracker.test", 80);
        executor.tick();
        var control = try accept_proxy(&io, listener);
        defer if (control >= 0) io.closeSocket(control);
        try expect_proxy_bytes(&io, control, "\x05\x01\x00");
        try write_proxy_bytes(&io, control, "\x05\x00");
        try expect_proxy_bytes(&io, control, "\x05\x03\x00\x01\x00\x00\x00\x00\x00\x00");
        var reply = "\x05\x00\x00\x01\x00\x00\x00\x00\x00\x00".*;
        std.mem.writeInt(u16, reply[8..10], io.localAddress(udp).?.getPort(), .big);
        try write_proxy_bytes(&io, control, &reply);

        var sender: net.Address = undefined;
        var request: [512]u8 = undefined;
        const request_bytes = try read_relay_packet(&io, udp, &sender, &request);
        const connect = try proxy.unwrap_datagram(request_bytes);
        try testing.expectEqualStrings("tracker.test", connect.source.name.host);
        try testing.expectEqual(80, connect.source.name.port);
        try testing.expectEqual(16, connect.data.len);
        if (close_early) {
            io.closeSocket(control);
            control = -1;
        } else {
            var response: [64]u8 = undefined;
            const header = try proxy.udp_header(&response, .{ .ip = .initIp4(.{ 192, 0, 2, 1 }, 80) });
            const body = response[header..];
            body[0..4].* = @splat(0);
            body[4..8].* = connect.data[12..16].*;
            body[8..16].* = @splat(1);
            try write_relay_packet(&io, udp, &sender, response[0 .. header + 16]);

            const announce = try proxy.unwrap_datagram(try read_relay_packet(&io, udp, &sender, &request));
            try testing.expectEqual(98, announce.data.len);
            body[0..4].* = .{ 0, 0, 0, 1 };
            body[4..8].* = announce.data[12..16].*;
            body[8..20].* = @splat(0);
            try write_relay_packet(&io, udp, &sender, response[0 .. header + 20]);
        }
        for (0..100) |_| {
            try io.advance(std.time.ns_per_ms);
            if (counter.answered + counter.failed != 0) break;
        }
        try testing.expectEqual(@intFromBool(!close_early), counter.answered);
        try testing.expectEqual(@intFromBool(close_early), counter.failed);
    }
}

test "HTTP CONNECT carries the destination name and keeps credentials on the proxy hop" {
    const a = testing.allocator;
    var io = try SimIO.init(a, .{ .seed = 1 });
    defer io.deinit();
    const listener = try proxy_listener(&io);
    defer io.closeSocket(listener);
    const executor = try HttpExecutor.create(a, &io, .{ .proxy = .{
        .mode = .http,
        .endpoint = io.localAddress(listener).?,
        .username = "user",
        .password = "pass",
    } });
    defer executor.destroyAndDrain();
    var ok: Counter = .{};
    try submitTo(executor, &ok, "tracker.test", 80);
    executor.tick();

    const fd = try accept_proxy(&io, listener);
    defer io.closeSocket(fd);
    try expect_proxy_bytes(&io, fd, "CONNECT tracker.test:80 HTTP/1.1\r\nHost: tracker.test:80\r\n" ++
        "Proxy-Authorization: Basic dXNlcjpwYXNz\r\n\r\n");
    try write_proxy_bytes(&io, fd, "HTTP/1.1 200 Connection established\r\n\r\n");

    var request: [1024]u8 = undefined;
    var len: usize = 0;
    while (!std.mem.endsWith(u8, request[0..len], "\r\n\r\n")) {
        var wait = Wait{};
        var completion = Completion{};
        try io.recv(.{ .fd = fd, .buf = request[len..] }, &completion, &wait, Wait.callback);
        const n = try (try await_proxy_op(&io, &completion, &wait)).recv;
        if (n == 0) return error.EndOfStream;
        len += n;
    }
    try testing.expect(std.mem.startsWith(u8, request[0..len], "GET /x HTTP/1.1\r\n"));
    try testing.expect(std.mem.indexOf(u8, request[0..len], "Proxy-Authorization") == null);
    try write_proxy_bytes(&io, fd, "HTTP/1.1 200 OK\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");
    for (0..100) |_| {
        try io.advance(std.time.ns_per_ms);
        if (ok.answered + ok.failed != 0) break;
    }
    try testing.expectEqual(1, ok.answered);
}

test "SOCKS5 rejection never falls back to a reachable direct UDP tracker" {
    const a = testing.allocator;
    var io = try SimIO.init(a, .{ .seed = 1 });
    defer io.deinit();
    const listener = try proxy_listener(&io);
    defer io.closeSocket(listener);
    var tracker = UdpRejection{};
    var servers = Servers{
        .io = &io,
        .allocator = a,
        .rng = .init(1),
        .reliable = true,
        .udp_tracker = &tracker,
    };
    try servers.start();
    defer {
        servers.stop();
        for (0..10) |_| io.advance(std.time.ns_per_ms) catch unreachable;
        servers.deinit();
    }
    var random = Random.simRandom(1);
    const executor = try UdpExecutor.create(a, &io, &random, .{ .proxy = .{
        .mode = .socks5,
        .endpoint = io.localAddress(listener).?,
    } });
    defer executor.destroy();
    var failed: Counter = .{};
    try submitTo(executor, &failed, "127.0.0.1", servers.udp_port);
    executor.tick();

    const fd = try accept_proxy(&io, listener);
    defer io.closeSocket(fd);
    try expect_proxy_bytes(&io, fd, "\x05\x01\x00");
    try write_proxy_bytes(&io, fd, "\x05\x00");
    try expect_proxy_bytes(&io, fd, "\x05\x03\x00\x01\x00\x00\x00\x00\x00\x00");
    try write_proxy_bytes(&io, fd, "\x05\x07\x00\x01\x00\x00\x00\x00\x00\x00");
    for (0..100) |_| {
        try io.advance(std.time.ns_per_ms);
        if (failed.answered + failed.failed != 0) break;
    }
    try testing.expectEqual(1, failed.failed);
    try testing.expectEqual(0, tracker.connects);
    try testing.expectEqual(0, tracker.attempts);
}
