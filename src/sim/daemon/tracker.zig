//! A BitTorrent tracker on HTTP and UDP. Its answers are always correct, but
//! their framing varies, and while the run has faults it may be slow, silent
//! or down.

const std = @import("std");
const net = @import("net_compat");
const World = @import("world.zig");
const gpa = World.gpa;
const sec = World.sec;
const ms = World.ms;

pub const http_port: u16 = 6969;
pub const udp_port: u16 = 6970;

pub const Member = struct { ip: [4]u8, port: u16, seen: u64, left: u64 };

pub const Announce = struct {
    from: [4]u8,
    hash: [20]u8,
    port: u16,
    left: u64,
    event: enum { none, started, stopped, completed },
    /// Whether the tracker had this peer in the swarm.
    was_member: bool = false,
};

pub const Behaviour = struct {
    /// Percent of requests that get no answer at all.
    ignore: u8 = 0,
    /// Percent of requests that get an error.
    refuse: u8 = 0,
    interval: u32 = 60,
    /// Close kept connections after this time without a request.
    idle_timeout: u64 = 30 * sec,
};

pub const Tracker = struct {
    world: *World.World,
    host: *World.Host,
    behaviour: Behaviour,
    swarms: std.AutoArrayHashMapUnmanaged([20]u8, std.ArrayList(Member)) = .empty,
    onAnnounce: ?*const fn (Announce) void = null,
    udp: *World.Udp = undefined,
    connection_ids: std.AutoArrayHashMapUnmanaged(u64, void) = .empty,

    pub fn create(w: *World.World, index: usize, behaviour: Behaviour) *Tracker {
        const self = gpa.create(Tracker) catch @panic("OOM");
        const name = std.fmt.allocPrint(gpa, "tracker{d}", .{index}) catch @panic("OOM");
        const host = w.addHost(name, .{ 10, 0, 1, @intCast(index + 1) });
        self.* = .{ .world = w, .host = host, .behaviour = behaviour };
        _ = w.listen(host, http_port, .{ .ctx = self, .onOpen = onOpen, .onData = onData, .onClose = onClose });
        self.udp = w.bindUdp(host, udp_port, .{ .ctx = self, .onDatagram = onDatagram });
        return self;
    }

    pub fn join(self: *Tracker, hash: [20]u8, member: Member) void {
        const gop = self.swarms.getOrPut(gpa, hash) catch @panic("OOM");
        if (!gop.found_existing) gop.value_ptr.* = .empty;
        for (gop.value_ptr.items) |*m| {
            if (std.mem.eql(u8, &m.ip, &member.ip) and m.port == member.port) {
                m.* = member;
                return;
            }
        }
        gop.value_ptr.append(gpa, member) catch @panic("OOM");
    }

    pub fn memberAt(self: *const Tracker, hash: [20]u8, ip: [4]u8) ?Member {
        const list = self.swarms.get(hash) orelse return null;
        for (list.items) |m| if (std.mem.eql(u8, &m.ip, &ip)) return m;
        return null;
    }

    fn leave(self: *Tracker, a: Announce) void {
        const list = self.swarms.getPtr(a.hash) orelse return;
        var i: usize = 0;
        while (i < list.items.len) {
            if (std.mem.eql(u8, &list.items[i].ip, &a.from) and list.items[i].port == a.port) _ = list.orderedRemove(i) else i += 1;
        }
    }

    /// Returns the compact peer list.
    fn announce(self: *Tracker, received: Announce, out: *std.ArrayList(u8)) void {
        var a = received;
        a.was_member = self.memberAt(a.hash, a.from) != null;
        if (self.onAnnounce) |f| f(a);
        self.world.log("{s}: {d}.{d}.{d}.{d} announces {x}: {s}, {d} left", .{ self.host.name, a.from[0], a.from[1], a.from[2], a.from[3], a.hash[0..4], @tagName(a.event), a.left });
        self.world.count(.announces);
        if (a.event == .stopped) return self.leave(a);
        self.join(a.hash, .{ .ip = a.from, .port = a.port, .seen = self.world.now, .left = a.left });
        for (self.swarms.get(a.hash).?.items) |m| {
            if (std.mem.eql(u8, &m.ip, &a.from) and m.port == a.port) continue;
            out.appendSlice(gpa, &m.ip) catch @panic("OOM");
            out.appendSlice(gpa, &.{ @intCast(m.port >> 8), @intCast(m.port & 0xff) }) catch @panic("OOM");
        }
    }

    fn seedsOf(self: *Tracker, hash: [20]u8) [2]u32 {
        var n: [2]u32 = .{ 0, 0 };
        if (self.swarms.get(hash)) |list| for (list.items) |m| {
            n[@intFromBool(m.left > 0)] += 1;
        };
        return n;
    }

    const Fate = enum { answer, ignore, refuse };

    fn fate(self: *Tracker) Fate {
        const w = self.world;
        if (!w.faults) return .answer;
        const roll = w.rng().uintLessThan(u8, 100);
        if (roll < self.behaviour.ignore) return .ignore;
        if (roll < self.behaviour.ignore + self.behaviour.refuse) return .refuse;
        return .answer;
    }

    // ── HTTP ────────────────────────────────────────────────

    fn onOpen(ctx: *anyopaque, tcp: *World.Tcp) void {
        const self: *Tracker = @ptrCast(@alignCast(ctx));
        self.armIdle(tcp);
    }

    fn onClose(_: *anyopaque, _: *World.Tcp) void {}

    const Idle = struct { tracker: *Tracker, tcp: *World.Tcp, tag: u64 };

    fn armIdle(self: *Tracker, tcp: *World.Tcp) void {
        tcp.tag += 1;
        const idle = gpa.create(Idle) catch @panic("OOM");
        idle.* = .{ .tracker = self, .tcp = tcp, .tag = tcp.tag };
        self.world.after(self.behaviour.idle_timeout, idle, closeIdle);
    }

    fn closeIdle(idle: *Idle) void {
        defer gpa.destroy(idle);
        if (idle.tcp.tag != idle.tag or !idle.tcp.isOpen()) return;
        World.world.count(.idle_closes);
        idle.tcp.close();
    }

    const Reply = struct { tcp: *World.Tcp, bytes: []u8, close: bool };

    fn sendReply(r: *Reply) void {
        defer gpa.destroy(r);
        r.tcp.write(r.bytes);
        gpa.free(r.bytes);
        if (r.close) r.tcp.close();
    }

    fn onData(ctx: *anyopaque, tcp: *World.Tcp) void {
        const self: *Tracker = @ptrCast(@alignCast(ctx));
        const w = self.world;
        const text = tcp.received();
        const end = std.mem.indexOf(u8, text, "\r\n\r\n") orelse return;
        const request = gpa.dupe(u8, text[0..end]) catch @panic("OOM");
        defer gpa.free(request);
        tcp.consume(end + 4);
        self.armIdle(tcp);

        var words = std.mem.splitScalar(u8, request[0 .. std.mem.indexOf(u8, request, "\r\n") orelse request.len], ' ');
        const method = words.first();
        const target = words.next() orelse "";
        if (!std.mem.eql(u8, method, "GET") or std.mem.indexOf(u8, request, "Host: ") == null)
            w.fail("bad-http-request", "{s} got: {s}", .{ self.host.name, request });

        var lines = std.mem.splitAny(u8, request, "\r\n");
        while (lines.next()) |header| if (std.mem.startsWith(u8, header, @import("hostile.zig").injected))
            w.fail("injected-header", "{s} got: {s}", .{ self.host.name, request });

        const fate_now = self.fate();
        w.log("{s}: {s} from {d}.{d}.{d}.{d}: {s}", .{
            self.host.name,   target[0 .. std.mem.indexOfScalar(u8, target, '?') orelse target.len],
            tcp.remote_ip[0], tcp.remote_ip[1],
            tcp.remote_ip[2], tcp.remote_ip[3],
            switch (fate_now) {
                .ignore => "no answer",
                .refuse => "an error",
                .answer => "answered",
            },
        });
        switch (fate_now) {
            .ignore => {
                w.count(.announces_ignored);
                tcp.tag += 1; // Never closes either.
                return;
            },
            .refuse => {
                w.count(.announces_failed);
                if (w.rng().boolean()) return tcp.reset();
                return self.reply(tcp, "503 Service Unavailable", "busy");
            },
            .answer => {},
        }
        var body: std.ArrayList(u8) = .empty;
        defer body.deinit(gpa);
        if (std.mem.startsWith(u8, target, "/announce?")) {
            const query = target["/announce?".len..];
            const hash = param(query, "info_hash") orelse w.fail("bad-announce", "no info_hash: {s}", .{target});
            defer gpa.free(hash);
            if (hash.len != 20) w.fail("bad-announce", "info_hash has {d} bytes: {s}", .{ hash.len, target });
            const event = param(query, "event") orelse gpa.dupe(u8, "") catch @panic("OOM");
            defer gpa.free(event);
            var peers: std.ArrayList(u8) = .empty;
            defer peers.deinit(gpa);
            self.announce(.{
                .from = tcp.remote_ip,
                .hash = hash[0..20].*,
                .port = @intCast(number(query, "port")),
                .left = number(query, "left"),
                .event = std.meta.stringToEnum(@FieldType(Announce, "event"), if (event.len == 0) "none" else event) orelse
                    w.fail("bad-announce", "event={s}", .{event}),
            }, &peers);
            const n = self.seedsOf(hash[0..20].*);
            body.print(gpa, "d8:completei{d}e10:incompletei{d}e8:intervali{d}e5:peers{d}:", .{ n[0], n[1], self.behaviour.interval, peers.items.len }) catch @panic("OOM");
            body.appendSlice(gpa, peers.items) catch @panic("OOM");
            body.append(gpa, 'e') catch @panic("OOM");
        } else if (std.mem.startsWith(u8, target, "/scrape?")) {
            const hash = param(target["/scrape?".len..], "info_hash") orelse w.fail("bad-scrape", "{s}", .{target});
            defer gpa.free(hash);
            if (hash.len != 20) w.fail("bad-scrape", "{s}", .{target});
            const n = self.seedsOf(hash[0..20].*);
            body.appendSlice(gpa, "d5:filesd20:") catch @panic("OOM");
            body.appendSlice(gpa, hash) catch @panic("OOM");
            body.print(gpa, "d8:completei{d}e10:downloadedi0e10:incompletei{d}eeee", .{ n[0], n[1] }) catch @panic("OOM");
        } else return self.reply(tcp, "404 Not Found", "no such page");
        self.reply(tcp, "200 OK", body.items);
    }

    /// Any framing that HTTP/1.1 allows.
    fn reply(self: *Tracker, tcp: *World.Tcp, status: []const u8, body: []const u8) void {
        const w = self.world;
        var out: std.ArrayList(u8) = .empty;
        out.print(gpa, "HTTP/1.1 {s}\r\nContent-Type: text/plain\r\n", .{status}) catch @panic("OOM");
        var closing = false;
        const framing = w.rng().uintLessThan(u8, 4);
        switch (framing) {
            0, 1 => {
                closing = w.chance(20);
                if (closing) out.appendSlice(gpa, "Connection: close\r\n") catch @panic("OOM");
                out.print(gpa, "Content-Length: {d}\r\n\r\n", .{body.len}) catch @panic("OOM");
                out.appendSlice(gpa, body) catch @panic("OOM");
            },
            2 => {
                out.appendSlice(gpa, "Transfer-Encoding: chunked\r\n\r\n") catch @panic("OOM");
                var rest = body;
                while (rest.len > 0) {
                    const n = w.between(1, rest.len);
                    out.print(gpa, "{x}\r\n", .{n}) catch @panic("OOM");
                    out.appendSlice(gpa, rest[0..n]) catch @panic("OOM");
                    out.appendSlice(gpa, "\r\n") catch @panic("OOM");
                    rest = rest[n..];
                }
                out.appendSlice(gpa, "0\r\n\r\n") catch @panic("OOM");
            },
            else => {
                closing = true;
                out.appendSlice(gpa, "Connection: close\r\n\r\n") catch @panic("OOM");
                out.appendSlice(gpa, body) catch @panic("OOM");
            },
        }
        const r = gpa.create(Reply) catch @panic("OOM");
        r.* = .{ .tcp = tcp, .bytes = out.items, .close = closing };
        const slow = w.faults and w.chance(10);
        w.after(if (slow) w.between(sec, 20 * sec) else w.between(ms, 100 * ms), r, sendReply);
    }

    // ── UDP (BEP 15) ────────────────────────────────────────

    fn onDatagram(ctx: *anyopaque, from: net.Address, data: []const u8) void {
        const self: *Tracker = @ptrCast(@alignCast(ctx));
        const w = self.world;
        if (data.len < 16) return;
        if (self.fate() != .answer) return w.count(.udp_announces_ignored);
        const action = std.mem.readInt(u32, data[8..12], .big);
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(gpa);
        const connection = std.mem.readInt(u64, data[0..8], .big);
        if (action == 0) {
            if (connection != 0x41727101980) return;
            const id = w.rng().int(u64);
            self.connection_ids.put(gpa, id, {}) catch @panic("OOM");
            put(&out, u32, 0);
            out.appendSlice(gpa, data[12..16]) catch @panic("OOM");
            put(&out, u64, id);
        } else if (!self.connection_ids.contains(connection)) {
            put(&out, u32, 3);
            out.appendSlice(gpa, data[12..16]) catch @panic("OOM");
            out.appendSlice(gpa, "bad connection id") catch @panic("OOM");
        } else if (action == 1 and data.len >= 98) {
            w.count(.udp_announces);
            const hash = data[16..36].*;
            var peers: std.ArrayList(u8) = .empty;
            defer peers.deinit(gpa);
            self.announce(.{
                .from = World.ip4Of(from).?,
                .hash = hash,
                .port = std.mem.readInt(u16, data[96..98], .big),
                .left = std.mem.readInt(u64, data[64..72], .big),
                .event = switch (std.mem.readInt(u32, data[80..84], .big)) {
                    0 => .none,
                    1 => .completed,
                    2 => .started,
                    3 => .stopped,
                    else => |e| w.fail("bad-announce", "UDP event {d}", .{e}),
                },
            }, &peers);
            const n = self.seedsOf(hash);
            put(&out, u32, 1);
            out.appendSlice(gpa, data[12..16]) catch @panic("OOM");
            put(&out, u32, self.behaviour.interval);
            put(&out, u32, n[1]);
            put(&out, u32, n[0]);
            out.appendSlice(gpa, peers.items) catch @panic("OOM");
        } else if (action == 2) {
            put(&out, u32, 2);
            out.appendSlice(gpa, data[12..16]) catch @panic("OOM");
            var at: usize = 16;
            while (at + 20 <= data.len) : (at += 20) {
                const n = self.seedsOf(data[at..][0..20].*);
                put(&out, u32, n[0]);
                put(&out, u32, 0);
                put(&out, u32, n[1]);
            }
        } else return;
        w.sendDatagram(self.host, udp_port, from, out.items);
    }

    fn put(out: *std.ArrayList(u8), comptime T: type, value: T) void {
        var buf: [@sizeOf(T)]u8 = undefined;
        std.mem.writeInt(T, &buf, value, .big);
        out.appendSlice(gpa, &buf) catch @panic("OOM");
    }
};

/// The decoded value of a query parameter. Caller frees.
fn param(query: []const u8, name: []const u8) ?[]u8 {
    var it = std.mem.splitScalar(u8, query, '&');
    while (it.next()) |pair| {
        const eq = std.mem.indexOfScalar(u8, pair, '=') orelse continue;
        if (!std.mem.eql(u8, pair[0..eq], name)) continue;
        var out: std.ArrayList(u8) = .empty;
        var i = eq + 1;
        while (i < pair.len) : (i += 1) {
            if (pair[i] == '%' and i + 2 < pair.len) {
                out.append(gpa, std.fmt.parseInt(u8, pair[i + 1 .. i + 3], 16) catch return null) catch @panic("OOM");
                i += 2;
            } else out.append(gpa, pair[i]) catch @panic("OOM");
        }
        return out.toOwnedSlice(gpa) catch @panic("OOM");
    }
    return null;
}

fn number(query: []const u8, name: []const u8) u64 {
    const value = param(query, name) orelse World.world.fail("bad-announce", "no {s}: {s}", .{ name, query });
    defer gpa.free(value);
    return std.fmt.parseInt(u64, value, 10) catch World.world.fail("bad-announce", "{s}={s}", .{ name, value });
}
