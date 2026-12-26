//! `network.bind_address` and `network.bind_device`, and those of the WebAPI,
//! with real sockets: a daemon talks to a program that plays every kind of server and peer, and remembers
//! from which address each one was contacted.
//!
//! This runs in a network of its own, where the ports are free and nothing leaves
//! the machine, and with a hosts file of its own, which leads the well-known DHT
//! nodes to that program. The kernel lets any user make both.

const std = @import("std");
const builtin = @import("builtin");
const Shell = @import("shell.zig");
const harness = @import("harness.zig");
const checks = @import("checks.zig");
const fs = @import("fs_compat");
const net = @import("net_compat");
const posix = @import("posix_compat");
const sync = @import("sync_compat");
const thread = @import("thread_compat");
const dns_backend = @import("build_options").dns_backend;
const system_dns = dns_backend == .threadpool;
const resolved_socket = "/run/systemd/resolve/io.systemd.Resolve";

const Kind = enum { http_tracker, udp_tracker, web_seed, torrent_url, tcp_peer, utp_peer, metadata, dht };

/// All servers and peers. The port of the DHT nodes is a part of varuna.
const port = 7000;
const dht_port = 6881;
const daemon_port = 7001;
const api_port = 7002;
const ip4 = net.Address.initIp4(.{ 127, 0, 0, 1 }, 0);
const ip6 = net.Address.initIp6(.{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1 }, 0, 0, 0);

const hosts =
    \\127.0.0.1 localhost server.test router.bittorrent.com dht.transmissionbt.com router.utorrent.com dht.libtorrent.org
    \\::1 localhost server.test router.bittorrent.com dht.transmissionbt.com router.utorrent.com dht.libtorrent.org
    \\
;

const Transport = enum { tcp_and_utp, utp_only };

/// What a daemon does. One that has both transports prefers TCP.
fn allKinds(transport: Transport) std.EnumSet(Kind) {
    var set: std.EnumSet(Kind) = .full;
    switch (transport) {
        .tcp_and_utp => set.remove(.utp_peer),
        // Nobody answers over uTP, so nobody sees for what the connection was.
        .utp_only => for ([_]Kind{ .tcp_peer, .metadata }) |kind| set.remove(kind),
    }
    return set;
}

const Witness = struct {
    mutex: sync.Mutex = .{},
    contacts: std.ArrayList(Contact) = .empty,
    fds: [6]std.posix.pollfd,

    const Contact = struct {
        kind: Kind,
        from: net.Address,
        udp_hash: ?[20]u8 = null,

        // Check the source of every datagram, including connects and retries.
        // Only an announce for this batch proves that new work got through.
        fn forBatch(self: Contact, hashes: []const [20]u8) bool {
            if (self.kind != .udp_tracker) return true;
            const hash = self.udp_hash orelse return false;
            for (hashes) |expected| if (std.mem.eql(u8, &hash, &expected)) return true;
            return false;
        }
    };
    const gpa = std.heap.page_allocator;

    fn start() !*Witness {
        const self = try gpa.create(Witness);
        self.* = .{ .fds = undefined };
        for ([_]net.Address{ ip4, ip6 }, 0..) |address, i| {
            self.fds[i] = .{ .fd = try bound(address, port, posix.SOCK.STREAM), .events = std.posix.POLL.IN, .revents = 0 };
            try posix.listen(self.fds[i].fd, 64);
            for ([_]u16{ port, dht_port }, 1..) |udp_port, j| {
                self.fds[i + 2 * j] = .{ .fd = try bound(address, udp_port, posix.SOCK.DGRAM), .events = std.posix.POLL.IN, .revents = 0 };
            }
        }
        // It lives as long as this process.
        (try std.Thread.spawn(.{}, serve, .{self})).detach();
        return self;
    }

    fn bound(where: net.Address, at: u16, kind: u32) !posix.fd_t {
        const fd = try posix.socket(where.any.family, kind | posix.SOCK.CLOEXEC, 0);
        var address = where;
        address.setPort(at);
        try posix.bind(fd, &address.any, address.getOsSockLen());
        return fd;
    }

    fn serve(self: *Witness) void {
        while (true) {
            _ = std.posix.poll(&self.fds, -1) catch |err| std.debug.panic("poll: {t}", .{err});
            for (&self.fds, 0..) |*entry, i| {
                if (entry.revents == 0) continue;
                (if (i < 2) self.acceptOne(entry.fd) else self.takeDatagram(entry.fd)) catch |err|
                    std.debug.print("witness: {t}\n", .{err});
            }
        }
    }

    fn note(self: *Witness, contact: Contact) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        var entry = contact;
        entry.from.setPort(0);
        self.contacts.append(gpa, entry) catch @panic("out of memory");
    }

    const TrackerReply = struct {
        bytes: []const u8,
        hash: ?[20]u8 = null,
    };

    /// Varuna allows a new tracker one outstanding request until it answers.
    /// Complete the BEP 15 exchange so later torrents can use the cached ID.
    fn trackerReply(data: []const u8, buf: *[20]u8) ?TrackerReply {
        const magic = "\x00\x00\x04\x17\x27\x10\x19\x80";
        const id = "varuna15";
        if (data.len < 16) return null;
        @memcpy(buf[0..8], data[8..16]); // action and transaction ID
        switch (std.mem.readInt(u32, data[8..12], .big)) {
            0 => {
                if (!std.mem.eql(u8, data[0..8], magic)) return null;
                @memcpy(buf[8..16], id);
                return .{ .bytes = buf[0..16] };
            },
            1 => {
                if (data.len < 98 or !std.mem.eql(u8, data[0..8], id)) return null;
                std.mem.writeInt(u32, buf[8..12], 1800, .big);
                @memset(buf[12..20], 0); // no peers
                return .{ .bytes = buf, .hash = data[16..36].* };
            },
            else => return null,
        }
    }

    fn takeDatagram(self: *Witness, fd: posix.fd_t) !void {
        var buf: [2048]u8 = undefined;
        var from: net.Address = undefined;
        var len: posix.socklen_t = @sizeOf(net.Address);
        const rc = std.os.linux.recvfrom(fd, &buf, buf.len, 0, @ptrCast(&from), &len);
        if (std.os.linux.errno(rc) != .SUCCESS) return error.ReceiveFailed;
        const data = buf[0..rc];
        var out: [20]u8 = undefined;
        if (trackerReply(data, &out)) |reply| {
            self.note(.{ .kind = .udp_tracker, .from = from, .udp_hash = reply.hash });
            const bytes = reply.bytes;
            const sent = std.os.linux.sendto(fd, bytes.ptr, bytes.len, 0, @ptrCast(&from), len);
            if (sent != bytes.len) return error.SendFailed;
            return;
        }
        if (std.mem.startsWith(u8, data, "d1:")) return self.note(.{ .kind = .dht, .from = from });
        if (data.len >= 20 and data[0] & 0xf == 1) return self.note(.{ .kind = .utp_peer, .from = from });
        std.debug.print("witness: unknown datagram {x}\n", .{data[0..@min(data.len, 32)]});
        return error.UnknownTraffic;
    }

    fn acceptOne(self: *Witness, listener: posix.fd_t) !void {
        var from: net.Address = undefined;
        var len: posix.socklen_t = @sizeOf(net.Address);
        const fd = try posix.accept(listener, &from.any, &len, posix.SOCK.CLOEXEC);
        defer posix.close(fd);
        const timeout: posix.timeval = .{ .sec = 2, .usec = 0 };
        try posix.setsockopt(fd, posix.SOL.SOCKET, posix.SO.RCVTIMEO, std.mem.asBytes(&timeout));
        var buf: [4096]u8 = undefined;
        var n: usize = 0;
        while (std.mem.indexOf(u8, buf[0..n], "\r\n\r\n") == null) {
            const more = try posix.recv(fd, buf[n..], 0);
            if (more == 0) return;
            n += more;
            if (n >= 48 and std.mem.startsWith(u8, &buf, "\x13BitTorrent protocol")) {
                // See `Batch.magnet`.
                return self.note(.{ .kind = if (std.mem.allEqual(u8, buf[29..48], 'M')) .metadata else .tcp_peer, .from = from });
            }
        }
        const target = buf["GET ".len..n];
        if (std.mem.startsWith(u8, target, "/announce")) {
            self.note(.{ .kind = .http_tracker, .from = from });
            const peer = std.mem.toBytes(std.mem.nativeToBig(u16, port));
            return answer(fd, "200 OK", "d8:intervali1800e5:peers6:" ++ .{ 127, 0, 0, 1 } ++ peer ++
                "6:peers618:" ++ std.mem.toBytes(ip6.in6.sa.addr) ++ peer ++ "e");
        }
        self.note(.{ .kind = if (std.mem.startsWith(u8, target, "/torrent")) .torrent_url else .web_seed, .from = from });
        return answer(fd, "404 Not Found", "");
    }

    fn answer(fd: posix.fd_t, status: []const u8, body: []const u8) !void {
        var buf: [512]u8 = undefined;
        _ = try posix.send(fd, try std.fmt.bufPrint(&buf, "HTTP/1.1 {s}\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}", .{ status, body.len, body }), posix.MSG.NOSIGNAL);
    }

    fn forget(self: *Witness) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        self.contacts.clearRetainingCapacity();
    }

    /// Waits until the daemon has used every kind of connection that is
    /// `wanted`. All must come from `source`; null allows any.
    fn expect(self: *Witness, wanted: std.EnumSet(Kind), source: ?net.Address, udp_hashes: []const [20]u8) !void {
        const begin = Shell.nowSeconds();
        var missing = wanted;
        while (Shell.nowSeconds() < begin + 60) : (thread.sleep(50 * std.time.ns_per_ms)) {
            self.mutex.lock();
            defer self.mutex.unlock();
            for (self.contacts.items) |contact| {
                if (contact.forBatch(udp_hashes)) missing.remove(contact.kind);
            }
            if (missing.count() == 0) break;
        } else {
            var it = missing.iterator();
            while (it.next()) |kind| std.debug.print("missing from this batch: {t}\n", .{kind});
            std.debug.print("all contacts, including earlier retries:\n", .{});
            _ = self.printContacts(null);
            return error.Timeout;
        }
        std.debug.print("everything was contacted after {d:.1} s\n", .{Shell.nowSeconds() - begin});
        if (source) |own| if (self.printContacts(own) > 0) return error.WrongSourceAddress;
    }

    fn saw(self: *Witness, kind: Kind) bool {
        self.mutex.lock();
        defer self.mutex.unlock();
        for (self.contacts.items) |contact| if (contact.kind == kind) return true;
        return false;
    }

    /// Print each contact that did not come from `source`.
    fn printContacts(self: *Witness, source: ?net.Address) usize {
        self.mutex.lock();
        defer self.mutex.unlock();
        var printed: usize = 0;
        for (self.contacts.items, 0..) |contact, i| {
            if (source) |own| if (contact.from.eql(own)) continue;
            for (self.contacts.items[0..i]) |other| {
                if (other.kind == contact.kind and other.from.eql(contact.from)) break;
            } else {
                std.debug.print("CONTACT: {t} from {f}\n", .{ contact.kind, contact.from });
                printed += 1;
            }
        }
        return printed;
    }

    fn expectNothing(self: *Witness, seconds: u64) !void {
        thread.sleep(seconds * std.time.ns_per_s);
        if (self.printContacts(null) > 0) return error.TrafficLeaked;
    }
};

const Daemon = struct {
    shell: *Shell,
    dir: []const u8,
    config: harness.DaemonConfig,
    sid: []const u8 = "",
    process: Shell.ManagedProcess = undefined,
    batches: u8 = 0,
    udp_hashes: std.ArrayList([20]u8) = .empty,

    fn create(shell: *Shell, dir: []const u8, name: []const u8, config: struct { address: ?[]const u8 = null, device: ?[]const u8 = null, transport: Transport = .tcp_and_utp, api_bind: ?[]const []const u8 = &.{"127.0.0.1"}, api_device: ?[]const []const u8 = null }) !Daemon {
        const own_dir = try shell.path(&.{ dir, name });
        const data_dir = try shell.path(&.{ own_dir, "data" });
        try shell.makePath(data_dir);
        std.debug.print("-- {s}: bind_address {?s}, bind_device {?s}, {t}\n", .{ name, config.address, config.device, config.transport });
        return .{
            .shell = shell,
            .dir = own_dir,
            .config = .{
                .ports = .{ .peer = daemon_port, .api = api_port },
                .data_dir = data_dir,
                .bind_address = config.address,
                .bind_device = config.device,
                .api_bind = config.api_bind,
                .api_device = config.api_device,
                .transport = @tagName(config.transport),
                .log_level = "debug",
                // The witness reads the hash of each handshake.
                .encryption = "disabled",
                .public = true,
            },
        };
    }

    fn spawn(self: *Daemon) !void {
        try harness.writeDaemonConfig(self.shell, self.dir, self.config);
        self.process = try harness.startDaemon(self.shell, self.dir, "daemon", &.{});
    }

    fn start(self: *Daemon) !void {
        try self.spawn();
        try self.logIn();
    }

    fn logIn(self: *Daemon) !void {
        errdefer self.process.stop();
        try self.shell.waitForService(&self.process, api_port, 20_000);
        self.sid = try harness.apiLogin(self.shell, api_port);
    }

    /// New torrents that together lead to every kind of connection.
    fn addBatch(self: *Daemon) !void {
        try self.addBatchAt("server.test", "127.0.0.1", "[::1]");
    }

    fn fetch(self: *Daemon, name: []const u8) !void {
        const url = try self.shell.fmt("http://{s}:{d}/outage.torrent", .{ name, port });
        const form = try self.shell.fmt("urls={s}&savepath={s}", .{
            try harness.urlEncode(self.shell, url), try harness.urlEncode(self.shell, self.config.data_dir),
        });
        try harness.apiPostForm(self.shell, api_port, self.sid, "/api/v2/torrents/add", form);
    }

    fn addBatchAt(self: *Daemon, host: []const u8, v4: []const u8, v6: []const u8) !void {
        self.batches += 1;
        self.udp_hashes.clearRetainingCapacity();
        const server = try self.shell.fmt("//{s}:{d}", .{ host, port });
        const trackers = [_][]const u8{
            try self.shell.fmt("http:{s}/announce", .{server}),
            try self.shell.fmt("udp:{s}/announce", .{server}),
            // With a bind address, one of each pair is out of reach.
            try self.shell.fmt("http://{s}:{d}/announce", .{ v4, port }),
            try self.shell.fmt("http://{s}:{d}/announce", .{ v6, port }),
            try self.shell.fmt("udp://{s}:{d}/announce", .{ v4, port }),
            try self.shell.fmt("udp://{s}:{d}/announce", .{ v6, port }),
        };
        const save_path = try harness.urlEncode(self.shell, self.config.data_dir);
        const web_seed = try self.shell.fmt("http:{s}/files/", .{server});
        for (trackers, 0..) |tracker, i| {
            const info = try self.shell.fmt("d6:lengthi16384e4:name3:{d}{d:0>2}12:piece lengthi16384e6:pieces20:xxxxxxxxxxxxxxxxxxxxe", .{ i, self.batches });
            if (std.mem.startsWith(u8, tracker, "udp:")) {
                const hash = try self.udp_hashes.addOne(self.shell.arena.allocator());
                std.crypto.hash.Sha1.hash(info, hash, .{});
            }
            const torrent = try self.shell.fmt("d8:announce{d}:{s}4:info{s}8:url-list{d}:{s}e", .{
                tracker.len, tracker, info, web_seed.len, web_seed,
            });
            const path = try self.shell.path(&.{ self.dir, "add.torrent" });
            try self.shell.writeFile(path, torrent);
            try harness.apiPostTorrent(self.shell, api_port, self.sid, path, save_path);
        }
        const magnet = try self.shell.fmt("magnet:?xt=urn:btih:{x:0>2}{s}&tr={s}", .{ self.batches, "4d4d4d4d4d4d4d4d4d4d4d4d4d4d4d4d4d4d4d", trackers[0] });
        const torrent_url = try self.shell.fmt("http:{s}/torrent/{d}", .{ server, self.batches });
        for ([_][]const u8{ magnet, torrent_url }) |url| {
            try harness.apiPostForm(self.shell, api_port, self.sid, "/api/v2/torrents/add", try self.shell.fmt("urls={s}&savepath={s}", .{ try harness.urlEncode(self.shell, url), save_path }));
        }
    }

    /// How often the log says `text`.
    fn logged(self: *Daemon, text: []const u8) !usize {
        const log = try fs.cwd().readFileAlloc(self.shell.arena.allocator(), self.process.stderr_log, 64 << 20);
        return std.mem.count(u8, log, text);
    }

    fn waitForLog(self: *Daemon, text: []const u8, count: usize) !void {
        const deadline = Shell.nowSeconds() + 30;
        while (try self.logged(text) < count) {
            if (Shell.nowSeconds() > deadline) {
                std.debug.print("the log does not say \"{s}\" {d} time(s)\n", .{ text, count });
                return error.Timeout;
            }
            thread.sleep(200 * std.time.ns_per_ms);
        }
    }
};

const trouble = "No peers, trackers, web seeds or DHT until it works again";
const recovery = "network binding works again";

/// Each group gets its own network, hosts file and daemon directories.
pub const Group = enum { address, webapi, peers, dns };

pub fn run(shell: *Shell, dir: []const u8, group: Group) !void {
    if (builtin.os.tag != .linux) {
        std.debug.print(checks.skipped_mark ++ " only Linux has network namespaces\n", .{});
        return;
    }
    if (shell.envOpt("VARUNA_OWN_NETWORK") != null) return try runInside(shell, dir, group);
    const inside = [_][]const u8{ "unshare", "--user", "--map-root-user", "--net", "--mount" };
    shell.exec(&(inside ++ .{"true"}), .{}) catch |err| {
        std.debug.print(checks.skipped_mark ++ " this system does not let us make a network ({t})\n", .{err});
        return;
    };
    const result = try shell.execCapture(&(inside ++ .{
        "env",                                                    "VARUNA_OWN_NETWORK=1",
        try shell.fmt("WORK_DIR={s}", .{fs.path.dirname(dir).?}), try checks.selfPath(shell),
        "scenarios",                                              fs.path.basename(dir),
    }), .{});
    defer result.deinit(shell.allocator);
    std.debug.print("{s}", .{result.stderr});
}

fn runInside(shell: *Shell, dir: []const u8, group: Group) !void {
    try shell.exec(&.{ "ip", "link", "set", "lo", "up" }, .{});
    const hosts_file = try shell.path(&.{ dir, "hosts" });
    try shell.writeFile(hosts_file, hosts);
    try mountOver(hosts_file, "/etc/hosts");
    const nsswitch = try shell.path(&.{ dir, "nsswitch.conf" });
    try shell.writeFile(nsswitch, if (group == .dns) "hosts: files dns\n" else "hosts: files\n");
    try mountOver(nsswitch, "/etc/nsswitch.conf");
    // This service has the hosts file of the machine.
    if (shell.fileExists("/run/nscd/socket")) {
        const empty = try shell.path(&.{ dir, "empty" });
        try shell.makePath(empty);
        try mountOver(empty, "/run/nscd");
    }
    // A pathname socket survives unshare(CLONE_NEWNET). Never ask the host's
    // resolver to handle names or interface indices from the test network.
    if (shell.fileExists(resolved_socket)) try mountOver(hosts_file, resolved_socket);
    switch (group) {
        .dns => try runDnsOutage(shell, dir),
        .address => try runMissingAddress(shell, dir, try Witness.start()),
        .webapi => {
            // Torrent traffic is bound to a different interface from the WebAPI.
            try shell.exec(&.{ "ip", "link", "add", "vpn0", "type", "dummy" }, .{});
            try runApiPlaces(shell, dir);
        },
        .peers => {
            const witness = try Witness.start();
            const start = Shell.nowSeconds();
            try runTransports(shell, dir, witness);
            const device_start = Shell.nowSeconds();
            try runMissingDevice(shell, dir, witness);
            const systemd_start = Shell.nowSeconds();
            try runSystemdSockets(shell, dir);
            std.debug.print("transports {d:.1} s, missing device {d:.1} s, systemd {d:.1} s\n", .{
                device_start - start,
                systemd_start - device_start,
                Shell.nowSeconds() - systemd_start,
            });
        },
    }
}

fn runTransports(shell: *Shell, dir: []const u8, witness: *Witness) !void {
    for (std.enums.values(Transport)) |transport| for ([_]struct { []const u8, ?[]const u8, ?[]const u8, ?net.Address }{
        .{ "ip4", "127.0.0.2", null, net.Address.initIp4(.{ 127, 0, 0, 2 }, 0) },
        .{ "ip6", "::1", null, ip6 },
        .{ "device", null, "lo", null },
    }) |case| {
        const name, const address, const device, const source = case;
        witness.forget();
        var daemon: Daemon = try .create(shell, dir, try shell.fmt("{s}-{t}", .{ name, transport }), .{ .address = address, .device = device, .transport = transport });
        try daemon.start();
        defer daemon.process.stop();
        errdefer daemon.process.printLogs();
        var wanted = allKinds(transport);
        if (system_dns and device != null) {
            // getaddrinfo cannot bind. Only numeric destinations work in this
            // configuration, and all built-in DHT bootstrap nodes are names.
            try daemon.waitForLog("disabled system DNS", 1);
            try daemon.addBatchAt("127.0.0.1", "127.0.0.1", "[::1]");
            wanted.remove(.dht);
        } else try daemon.addBatch();
        try witness.expect(wanted, source, daemon.udp_hashes.items);
        if (source != null) try daemon.waitForLog("reason=BindAddressFamily", 2);
        if (try daemon.logged(trouble) > 0) return error.UnexpectedTrouble;
        if (transport == .utp_only) {
            try daemon.waitForLog("metadata uTP connection ended", 1);
            if (witness.saw(.tcp_peer) or witness.saw(.metadata)) return error.PeerDialedOverTcp;
            continue;
        }
        if (address != null and accepts(ip4)) {
            std.debug.print("LEAK: peers can connect to another address than {s}\n", .{address.?});
            return error.WrongListenAddress;
        }
        if (source) |own| if (!accepts(own)) return error.DoesNotListen;
    };
}

fn accepts(where: net.Address) bool {
    return acceptsAt(where, daemon_port);
}

fn acceptsAt(where: net.Address, at: u16) bool {
    var address = where;
    address.setPort(at);
    const fd = posix.socket(address.any.family, posix.SOCK.STREAM | posix.SOCK.CLOEXEC, 0) catch unreachable;
    defer posix.close(fd);
    posix.connect(fd, &address.any, address.getOsSockLen()) catch return false;
    return true;
}

/// systemd makes the sockets of the WebAPI and of the peers, and the daemon gets
/// them as descriptors 3 and 4.
fn runSystemdSockets(shell: *Shell, dir: []const u8) !void {
    const peer_port = 7011;
    const inherited = [_]posix.fd_t{ 40, 41 };
    for ([_]u16{ api_port, peer_port }, inherited) |at, fd| {
        const listener = try Witness.bound(ip4, at, posix.SOCK.STREAM);
        defer posix.close(listener);
        try posix.listen(listener, 16);
        // The copy stays open in a child.
        if (std.os.linux.errno(std.os.linux.dup2(listener, fd)) != .SUCCESS) return error.DuplicateFailed;
    }
    defer for (inherited) |fd| posix.close(fd);
    const as_systemd = [_][]const u8{ "bash", "-c", "exec 3<&40 4<&41 40<&- 41<&-; LISTEN_PID=$$ LISTEN_FDS=2 exec \"$@\"", "systemd" };

    for ([_]?[]const u8{ null, "127.0.0.2" }) |address| {
        var daemon: Daemon = try .create(shell, dir, if (address == null) "systemd" else "systemd-bound", .{ .address = address });
        try harness.writeDaemonConfig(shell, daemon.dir, daemon.config);
        daemon.process = try harness.startDaemon(shell, daemon.dir, "daemon", &as_systemd);
        defer daemon.process.stop();
        errdefer daemon.process.printLogs();
        try daemon.logIn();
        const info = "d6:lengthi16384e4:name7:systemd12:piece lengthi16384e6:pieces20:xxxxxxxxxxxxxxxxxxxxe";
        const file = try shell.path(&.{ daemon.dir, "add.torrent" });
        try shell.writeFile(file, "d4:info" ++ info ++ "e");
        try harness.apiPostTorrent(shell, api_port, daemon.sid, file, try harness.urlEncode(shell, daemon.config.data_dir));
        // The kernel takes connections that the daemon never looks at, so ask
        // for an answer.
        try daemon.waitForLog("daemon.api_bind and daemon.api_device are ignored", 1);
        if (address == null) {
            const deadline = Shell.nowSeconds() + 30;
            while (!try greets(peer_port, info)) {
                if (Shell.nowSeconds() > deadline) return error.PeerSocketUnused;
            }
            if (accepts(ip4)) return error.ListensTwice;
        } else {
            try daemon.waitForLog("the peer socket of systemd is not used", 1);
            if (!accepts(net.Address.initIp4(.{ 127, 0, 0, 2 }, 0))) return error.DoesNotListen;
            if (try greets(peer_port, info)) return error.UnboundSocketUsed;
        }
        std.debug.print("the peer socket of systemd is {s}\n", .{if (address == null) "used" else "not used, as it should be"});
    }
}

/// Whether a daemon with the torrent of `info` answers a handshake in a second.
fn greets(at: u16, info: []const u8) !bool {
    var address = ip4;
    address.setPort(at);
    const fd = try posix.socket(address.any.family, posix.SOCK.STREAM | posix.SOCK.CLOEXEC, 0);
    defer posix.close(fd);
    try posix.connect(fd, &address.any, address.getOsSockLen());
    const timeout: posix.timeval = .{ .sec = 1, .usec = 0 };
    try posix.setsockopt(fd, posix.SOL.SOCKET, posix.SO.RCVTIMEO, std.mem.asBytes(&timeout));
    var hash: [20]u8 = undefined;
    std.crypto.hash.Sha1.hash(info, &hash, .{});
    const greeting = "\x13BitTorrent protocol".* ++ @as([8]u8, @splat(0)) ++ hash ++ @as([20]u8, @splat('p'));
    _ = try posix.send(fd, &greeting, posix.MSG.NOSIGNAL);
    var answer: [68]u8 = undefined;
    const n = posix.recv(fd, &answer, 0) catch 0;
    if (n == 0) thread.sleep(100 * std.time.ns_per_ms);
    return n >= 20 and std.mem.eql(u8, answer[0..20], greeting[0..20]);
}

/// Another machine, which is a network namespace, with a cable to `lan0` and one
/// to `wifi0`.
const Neighbour = struct {
    shell: *Shell,
    home: posix.fd_t,
    there: posix.fd_t,

    fn create(shell: *Shell) !Neighbour {
        const linux = std.os.linux;
        const home = try openNetwork();
        // Only for this thread, and only until `visit` ends.
        if (linux.errno(linux.unshare(linux.CLONE.NEWNET)) != .SUCCESS) return error.UnshareFailed;
        defer enter(home);
        return .{ .shell = shell, .home = home, .there = try openNetwork() };
    }

    fn openNetwork() !posix.fd_t {
        return std.posix.openat(std.posix.AT.FDCWD, "/proc/thread-self/ns/net", .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
    }

    fn enter(network: posix.fd_t) void {
        const linux = std.os.linux;
        const errno = linux.errno(linux.setns(network, linux.CLONE.NEWNET));
        if (errno != .SUCCESS) std.debug.panic("setns: {t}", .{errno});
    }

    /// Networks 10.77.`number`.0/24 and fd77:`number`::/64. This machine is 1,
    /// the other one 2.
    fn connect(self: *const Neighbour, name: []const u8, number: u8) !void {
        const shell = self.shell;
        const there = try shell.fmt("/proc/{d}/fd/{d}", .{ std.os.linux.getpid(), self.there });
        try shell.exec(&.{ "ip", "link", "add", name, "type", "veth", "peer", "name", name, "netns", there }, .{});
        try self.setUp(name, number, 1);
        enter(self.there);
        defer enter(self.home);
        try self.setUp(name, number, 2);
    }

    fn setUp(self: *const Neighbour, name: []const u8, number: u8, host: u8) !void {
        const shell = self.shell;
        try shell.exec(&.{ "ip", "address", "add", try shell.fmt("10.77.{d}.{d}/24", .{ number, host }), "dev", name }, .{});
        try shell.exec(&.{ "ip", "address", "add", try shell.fmt("fd77:{d}::{d}/64", .{ number, host }), "dev", name, "nodad" }, .{});
        try shell.exec(&.{ "ip", "link", "set", name, "up" }, .{});
    }

    /// Whether the WebAPI answers the other machine.
    fn isAnswered(self: *const Neighbour, address: []const u8) !bool {
        enter(self.there);
        defer enter(self.home);
        return webApiAnswers(address);
    }
};

fn webApiAnswers(address: []const u8) !bool {
    const to = try net.Address.parseIp(address, api_port);
    const fd = try posix.socket(to.any.family, posix.SOCK.STREAM | posix.SOCK.CLOEXEC, 0);
    defer posix.close(fd);
    const timeout: posix.timeval = .{ .sec = 5, .usec = 0 };
    for ([_]u32{ posix.SO.RCVTIMEO, posix.SO.SNDTIMEO }) |option| try posix.setsockopt(fd, posix.SOL.SOCKET, option, std.mem.asBytes(&timeout));
    posix.connect(fd, &to.any, to.getOsSockLen()) catch return false;
    _ = try posix.send(fd, "GET /api/v2/app/version HTTP/1.1\r\nHost: x\r\n\r\n", posix.MSG.NOSIGNAL);
    var answer: [64]u8 = undefined;
    const n = posix.recv(fd, &answer, 0) catch 0;
    if (!std.mem.startsWith(u8, answer[0..n], "HTTP/1.1 ")) return error.ConnectedWithoutAnswer;
    return true;
}

const no_password = "its password is the default one";
const wider = "restrict it to the torrent interface\" device=vpn0";

/// Torrents on `vpn0`, and the WebAPI elsewhere.
fn runApiPlaces(shell: *Shell, dir: []const u8) !void {
    const neighbour: Neighbour = try .create(shell);
    try neighbour.connect("wifi0", 2);
    {
        var daemon: Daemon = try .create(shell, dir, "api-interfaces", .{ .device = "vpn0", .api_bind = null, .api_device = &.{ "lo", "lan0" } });
        try daemon.start();
        defer daemon.process.stop();
        errdefer daemon.process.printLogs();
        const output = try fs.cwd().readFileAlloc(shell.arena.allocator(), daemon.process.stderr_log, 1 << 20);
        const line = try shell.fmt("addresses=\"http://0.0.0.0:{0d} on lo, http://[::]:{0d} on lo\"", .{api_port});
        if (std.mem.indexOf(u8, output, line) == null) return error.WrongStartupLine;
        try daemon.waitForLog("address=\"http://0.0.0.0:7002 on lan0\" reason=BindDeviceUnavailable", 1);
        for ([_][]const u8{ "10.77.2.1", "fd77:2::1" }) |address| {
            // For Linux, what this machine sends to itself comes in over the
            // interface that has the address, and not over `lo`.
            if (try neighbour.isAnswered(address) or try webApiAnswers(address)) return error.WebApiTooWide;
        }

        for (1..3) |round| {
            try neighbour.connect("lan0", 1);
            for ([_][]const u8{ "0.0.0.0", "[::]" }) |address|
                try daemon.waitForLog(try shell.fmt("msg=\"WebAPI listening\" address=\"http://{s}:{d} on lan0\"", .{ address, api_port }), round);
            for ([_][]const u8{ "10.77.1.1", "fd77:1::1" }) |address| {
                if (!try neighbour.isAnswered(address) or !try webApiAnswers(address)) return error.NoWebApi;
            }
            for ([_][]const u8{ "10.77.2.1", "fd77:2::1" }) |address| if (try neighbour.isAnswered(address)) return error.WebApiTooWide;
            // It has another number the next time.
            try shell.exec(&.{ "ip", "link", "del", "lan0" }, .{});
            try daemon.waitForLog("address=\"http://0.0.0.0:7002 on lan0\" reason=BindDeviceUnavailable", round + 1);
            if (!try webApiAnswers("127.0.0.1")) return error.NoWebApi;
        }
        if (try daemon.logged(no_password) != 1 or try daemon.logged(wider) != 0) return error.WrongWarnings;
    }

    try neighbour.connect("lan0", 1);
    // The answers from here to `::1`, and from there to an address of `lan0` and
    // to one of `wifi0`, for IPv4 and for IPv6.
    const Case = struct { name: []const u8, api_bind: []const []const u8, api_device: ?[]const []const u8 = null, here6: bool = false, lan4: bool = false, wifi4: bool = false, lan6: bool = false, wifi6: bool = false, wider: bool = false };
    for ([_]Case{
        .{ .name = "api-loopback", .api_bind = &.{ "127.0.0.1", "::1" }, .here6 = true },
        .{ .name = "api-addresses", .api_bind = &.{ "127.0.0.1", "10.77.1.1", "fd77:2::1" }, .lan4 = true, .wifi6 = true },
        .{ .name = "api-both", .api_bind = &.{"0.0.0.0"}, .api_device = &.{ "lo", "wifi0" }, .wifi4 = true },
        .{ .name = "api-all-ip4", .api_bind = &.{"0.0.0.0"}, .lan4 = true, .wifi4 = true, .wider = true },
        .{ .name = "api-all-ip6", .api_bind = &.{ "::", "127.0.0.1" }, .here6 = true, .lan6 = true, .wifi6 = true, .wider = true },
    }) |case| {
        var daemon: Daemon = try .create(shell, dir, case.name, .{ .device = "vpn0", .api_bind = case.api_bind, .api_device = case.api_device });
        try daemon.start();
        defer daemon.process.stop();
        errdefer daemon.process.printLogs();
        if (try webApiAnswers("::1") != case.here6) return error.WrongPlaces;
        for ([_][]const u8{ "10.77.1.1", "10.77.2.1", "fd77:1::1", "fd77:2::1" }, [_]bool{ case.lan4, case.wifi4, case.lan6, case.wifi6 }) |address, wanted| {
            if (try neighbour.isAnswered(address) == wanted) continue;
            std.debug.print("the WebAPI {s} at {s}\n", .{ if (wanted) "does not answer" else "answers", address });
            return error.WrongPlaces;
        }
        const remote = case.lan4 or case.wifi4 or case.lan6 or case.wifi6;
        if (try daemon.logged(no_password) != @intFromBool(remote) or try daemon.logged(wider) != @intFromBool(case.wider)) return error.WrongWarnings;
    }

    // The daemon ends by itself, with a message.
    const refused: Daemon = try .create(shell, dir, "api-refused", .{ .api_bind = &.{"127.0.0.1"}, .api_device = &.{"lan0"} });
    try harness.writeDaemonConfig(shell, refused.dir, refused.config);
    const program = shell.envOpt("VARUNA_PROGRAM") orelse try shell.path(&.{ shell.root, "zig-out/bin/varuna" });
    const result = try shell.execCapture(&.{ "bash", "-c", "timeout 20 \"$0\" 2>&1; [ $? = 1 ]", program }, .{ .cwd = refused.dir });
    defer result.deinit(shell.allocator);
    if (std.mem.indexOf(u8, result.stdout, "daemon.api_bind: 127.0.0.1 is only reached over the loopback interface") == null) return error.NoReason;
}

/// The same torrents, but on an interface that leads to nobody.
fn runMissingDevice(shell: *Shell, dir: []const u8, witness: *Witness) !void {
    try shell.exec(&.{ "ip", "link", "add", "vpn0", "type", "dummy" }, .{});
    try shell.exec(&.{ "ip", "link", "set", "vpn0", "up" }, .{});
    var daemon: Daemon = try .create(shell, dir, "device-tcp_and_utp", .{ .device = "vpn0" });
    witness.forget();
    // The WebAPI is on another interface.
    try daemon.start();
    defer daemon.process.stop();
    errdefer daemon.process.printLogs();
    try daemon.addBatch();
    try witness.expectNothing(8);
    try shell.exec(&.{ "ip", "link", "del", "vpn0" }, .{});
    try daemon.waitForLog(trouble, 1);
    try daemon.addBatch();
    try witness.expectNothing(3);
    try shell.exec(&.{ "ip", "link", "add", "vpn0", "type", "dummy" }, .{});
    try daemon.waitForLog(recovery, 1);
    // The old sockets do not know the new interface of the same name.
    try daemon.waitForLog("TCP listener started", 2);
    try daemon.waitForLog("uTP listener started", 2);
    try witness.expectNothing(3);
}

/// Both interfaces can reach the same DNS server and trackers. The kernel
/// prefers home0. Capture outgoing packets so a failed connection and even a
/// single datagram count, whether or not anything receives them.
fn runDnsOutage(shell: *Shell, dir: []const u8) !void {
    const linux = std.os.linux;
    const neighbour = try Neighbour.create(shell);
    try neighbour.connect("home0", 1);
    try neighbour.connect("vpn0", 2);
    // The mount inherited from the host describes its network namespace.
    if (linux.errno(linux.mount("sysfs", "/sys", "sysfs", linux.MS.RDONLY, 0)) != .SUCCESS) return error.MountFailed;
    const resolv_file = try shell.path(&.{ dir, "resolv.conf" });
    try shell.writeFile(resolv_file, "nameserver 192.0.2.53\n");
    try mountOver(resolv_file, "/etc/resolv.conf");
    try routes(shell, "home0", 1);
    try routes(shell, "vpn0", 2);

    const eth_p_all = std.mem.nativeToBig(u16, 3);
    const fd = try posix.socket(linux.AF.PACKET, posix.SOCK.DGRAM | posix.SOCK.CLOEXEC | posix.SOCK.NONBLOCK, eth_p_all);
    defer posix.close(fd);
    const home = try linkNumber(shell, "home0");
    const vpn = try linkNumber(shell, "vpn0");
    var daemon: Daemon = try .create(shell, dir, "outage", .{ .device = "vpn0" });
    // Where the system service exists, replace its masked endpoint with a
    // private listener and drop it mid-request. Other hosts start with the
    // service absent. Both paths must send real, device-bound DNS packets.
    var listener: ?posix.fd_t = null;
    defer if (listener) |server| posix.close(server);
    const can_mount = !system_dns and shell.fileExists(resolved_socket);
    if (can_mount) listener = try listenResolved(shell, dir, "resolved");
    if (!system_dns) {
        // This very same binary must skip even a listening native service.
        var direct: Daemon = try .create(shell, dir, "direct", .{ .device = "vpn0" });
        direct.config.dns = "c_ares";
        try direct.start();
        defer direct.process.stop();
        try direct.addBatchAt("direct.test", "192.0.2.9", "[2001:db8::9]");
        try expectVpnPackets(fd, home, vpn, true);
        direct.process.stop();
        if (listener) |server| {
            var poll = [_]std.posix.pollfd{.{ .fd = server, .events = std.posix.POLL.IN, .revents = 0 }};
            if (try std.posix.poll(&poll, 0) != 0) return error.UnexpectedVarlinkRequest;
        }
        daemon.config.dns = "auto";
    }
    try daemon.start();
    defer daemon.process.stop();
    errdefer daemon.process.printLogs();

    try daemon.addBatchAt("before.test", "192.0.2.10", "[2001:db8::10]");
    if (listener) |server| {
        try expectNativeLookup(server, vpn, "before.test", null);
        posix.close(server);
        listener = null;
    }
    try expectVpnPackets(fd, home, vpn, !system_dns);
    // Leave unanswered DNS and tracker requests in flight across both kinds
    // of failure. Submit fresh names too, before the periodic device check.
    try shell.exec(&.{ "ip", "link", "set", "vpn0", "down" }, .{});
    try daemon.addBatchAt("down.test", "192.0.2.11", "[2001:db8::11]");
    try shell.exec(&.{ "ip", "link", "del", "vpn0" }, .{});
    try daemon.addBatchAt("gone.test", "192.0.2.12", "[2001:db8::12]");
    try daemon.waitForLog(trouble, 1);
    try daemon.addBatchAt("waiting.test", "192.0.2.13", "[2001:db8::13]");
    try daemon.waitForLog("waiting.test", 1);
    try expectVpnPackets(fd, home, null, !system_dns);

    try neighbour.connect("vpn0", 2);
    try routes(shell, "vpn0", 2);
    const replacement = try linkNumber(shell, "vpn0");
    if (replacement == vpn) return error.InterfaceIndexReused;
    try daemon.waitForLog(recovery, 1);
    try daemon.addBatchAt("after.test", "192.0.2.14", "[2001:db8::14]");
    try expectVpnPackets(fd, home, replacement, !system_dns);
    daemon.process.stop();
    try expectVpnPackets(fd, home, null, !system_dns);

    if (!system_dns) {
        // With the native service gone, numeric trackers still work but
        // even a DNS packet on the selected interface would be a downgrade.
        var strict: Daemon = try .create(shell, dir, "strict", .{ .device = "vpn0" });
        strict.config.dns = "varlink";
        try strict.start();
        defer strict.process.stop();
        errdefer strict.process.printLogs();
        if (can_mount) {
            // Keep the same process, VPN and packet capture across a live
            // connection, a mid-request disconnect, refusal and restart.
            listener = try listenResolved(shell, dir, "first");
            try strict.fetch("healthy.test");
            try expectNativeLookup(listener.?, replacement, "healthy.test", 41);
            try captureVpnPackets(fd, home, replacement, false, 41);
            try strict.fetch("interrupted.test");
            try expectNativeLookup(listener.?, replacement, "interrupted.test", null);
            posix.close(listener.?);
            listener = null;
            try strict.waitForLog("fetch failed for http://interrupted.test:", 1);
            try strict.fetch("offline.test");
            try strict.waitForLog("fetch failed for http://offline.test:", 1);
            try expectVpnPackets(fd, home, null, false);
            listener = try listenResolved(shell, dir, "second");
            try strict.fetch("recovered.test");
            try expectNativeLookup(listener.?, replacement, "recovered.test", 42);
            try captureVpnPackets(fd, home, replacement, false, 42);
            posix.close(listener.?);
            listener = null;
        } else std.debug.print("no Varlink socket to mask, testing service absence only\n", .{});
        try strict.addBatchAt("private.test", "192.0.2.15", "[2001:db8::15]");
        try expectVpnPackets(fd, home, replacement, false);
        strict.process.stop();
        try expectVpnPackets(fd, home, null, false);
    }
}

fn listenResolved(shell: *Shell, dir: []const u8, name: []const u8) !posix.fd_t {
    const path = try shell.path(&.{ dir, name });
    const addr = try net.Address.initUnix(path);
    const server = try posix.socket(posix.AF.UNIX, posix.SOCK.STREAM | posix.SOCK.CLOEXEC, 0);
    errdefer posix.close(server);
    try posix.bind(server, &addr.any, addr.getOsSockLen());
    try posix.listen(server, 16);
    try mountOver(path, resolved_socket);
    return server;
}

fn expectNativeLookup(server: posix.fd_t, vpn: i32, name: []const u8, answer: ?u8) !void {
    var poll = [_]std.posix.pollfd{.{ .fd = server, .events = std.posix.POLL.IN, .revents = 0 }};
    if (try std.posix.poll(&poll, 5000) == 0) return error.NoVarlinkRequest;
    const client = try posix.accept(server, null, null, posix.SOCK.CLOEXEC);
    defer posix.close(client);
    const timeout: posix.timeval = .{ .sec = 2, .usec = 0 };
    try posix.setsockopt(client, posix.SOL.SOCKET, posix.SO.RCVTIMEO, std.mem.asBytes(&timeout));
    var buf: [512]u8 = undefined;
    var n: usize = 0;
    while (n == 0 or buf[n - 1] != 0) {
        const count = try posix.recv(client, buf[n..], 0);
        if (count == 0) return error.IncompleteVarlinkRequest;
        n += count;
    }
    const Request = struct { method: []const u8, parameters: struct { name: []const u8, ifindex: ?i32 = null } };
    const parsed = try std.json.parseFromSlice(Request, std.heap.page_allocator, buf[0 .. n - 1], .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    const params = parsed.value.parameters;
    if (!std.mem.eql(u8, parsed.value.method, "io.systemd.Resolve.ResolveHostname") or
        params.ifindex != vpn or !std.mem.eql(u8, params.name, name)) return error.WrongVarlinkScope;
    std.debug.print("Varlink {s} scoped to vpn0 (index {d})\n", .{ name, vpn });
    const last = answer orelse return;
    var response: [192]u8 = undefined;
    const frame = try std.fmt.bufPrint(&response, "{{\"parameters\":{{\"addresses\":[{{\"family\":2,\"address\":[192,0,2,{d}],\"ifindex\":{d}}}]}}}}\x00", .{ last, vpn });
    if (try posix.send(client, frame, posix.MSG.NOSIGNAL) != frame.len) return error.ShortReply;
}

fn routes(shell: *Shell, name: []const u8, number: u8) !void {
    const metric = try shell.fmt("{d}", .{number});
    for ([_][]const u8{ try shell.fmt("10.77.{d}.2", .{number}), try shell.fmt("fd77:{d}::2", .{number}) }) |via| {
        try shell.exec(&.{ "ip", "route", "add", "default", "via", via, "dev", name, "metric", metric }, .{});
    }
}

fn linkNumber(shell: *Shell, name: []const u8) !i32 {
    const path = try shell.fmt("/sys/class/net/{s}/ifindex", .{name});
    const text = try fs.cwd().readFileAlloc(shell.arena.allocator(), path, 8192);
    return std.fmt.parseInt(i32, std.mem.trim(u8, text, "\n"), 10);
}

/// Drain the capture on every transition. With a selected index, also wait
/// for positive evidence that the daemon is making real requests on it.
fn expectVpnPackets(fd: posix.fd_t, home: i32, vpn: ?i32, allow_dns: bool) !void {
    try captureVpnPackets(fd, home, vpn, allow_dns, null);
}

fn captureVpnPackets(fd: posix.fd_t, home: i32, vpn: ?i32, allow_dns: bool, resolved: ?u8) !void {
    const linux = std.os.linux;
    const deadline = Shell.nowSeconds() + 15;
    const Packet = enum { dns, tcp4, udp4, tcp6, udp6 };
    var missing: std.EnumSet(Packet) = .full;
    if (!allow_dns) missing.remove(.dns);
    if (resolved != null) missing = .initOne(.tcp4);
    while (true) {
        var buf: [128]u8 = undefined;
        var from: linux.sockaddr.ll = undefined;
        var len: posix.socklen_t = @sizeOf(linux.sockaddr.ll);
        const n = linux.recvfrom(fd, &buf, buf.len, 0, @ptrCast(&from), &len);
        switch (linux.errno(n)) {
            .SUCCESS => {},
            .AGAIN => {
                if (vpn == null) return;
                if (missing.count() == 0) {
                    if (resolved) |last| return std.debug.print("saw TCP to Varlink answer 192.0.2.{d} on vpn0\n", .{last});
                    std.debug.print("saw IPv4 and IPv6 TCP and UDP on vpn0 (index {d}), DNS {s}\n", .{ vpn.?, if (allow_dns) "on vpn0" else "disabled" });
                    return;
                }
                if (Shell.nowSeconds() >= deadline) {
                    var it = missing.iterator();
                    while (it.next()) |kind| std.debug.print("missing on vpn0: {t}\n", .{kind});
                    return error.Timeout;
                }
                var poll = [_]std.posix.pollfd{.{ .fd = fd, .events = std.posix.POLL.IN, .revents = 0 }};
                _ = try std.posix.poll(&poll, 100);
                continue;
            },
            else => return error.ReceiveFailed,
        }
        if (from.pkttype != 4 or n < 24) continue; // PACKET_OUTGOING
        const v6 = switch (std.mem.bigToNative(u16, from.protocol)) {
            0x0800 => false,
            0x86dd => true,
            else => continue,
        };
        const proto = if (v6) buf[6] else buf[9];
        if (proto != posix.IPPROTO.TCP and proto != posix.IPPROTO.UDP) continue;
        const header: usize = if (v6) 40 else @as(usize, buf[0] & 15) * 4;
        if (n < header + 4) return error.ShortPacket;
        const dest = std.mem.readInt(u16, buf[header + 2 ..][0..2], .big);
        if (from.ifindex == home or (dest == 53 and (!allow_dns or from.ifindex == 1))) {
            std.debug.print("traffic escaped on interface {d}: protocol {d}, port {d}\n", .{ from.ifindex, proto, dest });
            return error.TrafficLeaked;
        }
        if (from.ifindex != vpn) continue;
        if (resolved) |last| {
            if (v6 or !std.mem.eql(u8, buf[16..20], &.{ 192, 0, 2, last })) continue;
        }
        if (dest == 53) missing.remove(.dns);
        if (dest == port) switch (proto) {
            posix.IPPROTO.TCP => missing.remove(if (v6) .tcp6 else .tcp4),
            else => missing.remove(if (v6) .udp6 else .udp4),
        };
    }
}

fn runMissingAddress(shell: *Shell, dir: []const u8, witness: *Witness) !void {
    const address = "10.77.0.2";
    const source = net.Address.initIp4(.{ 10, 77, 0, 2 }, 0);
    var daemon: Daemon = try .create(shell, dir, "missing", .{ .address = address });
    witness.forget();
    try daemon.start();
    defer daemon.process.stop();
    errdefer daemon.process.printLogs();
    try daemon.waitForLog(trouble, 1);
    try daemon.addBatch();
    try witness.expectNothing(12);

    try shell.exec(&.{ "ip", "address", "add", address, "dev", "lo" }, .{});
    try witness.expect(allKinds(.tcp_and_utp), source, daemon.udp_hashes.items);
    if (!accepts(source) or accepts(ip4)) return error.WrongListenAddress;

    try shell.exec(&.{ "ip", "address", "del", address, "dev", "lo" }, .{});
    try daemon.waitForLog(trouble, 2);
    witness.forget();
    try daemon.addBatch();
    try witness.expectNothing(12);

    try shell.exec(&.{ "ip", "address", "add", address, "dev", "lo" }, .{});
    try witness.expect(allKinds(.tcp_and_utp), source, daemon.udp_hashes.items);
    witness.forget();
    try daemon.addBatch();
    // The DHT nodes have just been asked, and new torrents do not change that.
    var kinds = allKinds(.tcp_and_utp);
    kinds.remove(.dht);
    try witness.expect(kinds, source, daemon.udp_hashes.items);
}

fn mountOver(what: []const u8, where: [:0]const u8) !void {
    const linux = std.os.linux;
    const source = try std.posix.toPosixPath(what);
    const errno = linux.errno(linux.mount(&source, where, null, linux.MS.BIND, 0));
    if (errno == .SUCCESS) return;
    std.debug.print("cannot mount {s} over {s}: {t}\n", .{ what, where, errno });
    return error.MountFailed;
}

test "binding witness answers UDP connects and requires a current batch announce" {
    const testing = std.testing;
    const first: [20]u8 = @splat(1);
    const second: [20]u8 = @splat(2);
    var buf: [20]u8 = undefined;
    const request = "\x00\x00\x04\x17\x27\x10\x19\x80\x00\x00\x00\x00abcd";
    const connect = Witness.trackerReply(request, &buf) orelse return error.ConnectIgnored;
    try testing.expectEqual(16, connect.bytes.len);
    try testing.expectEqualSlices(u8, request[8..16], connect.bytes[0..8]);
    var contact = Witness.Contact{ .kind = .udp_tracker, .from = ip4, .udp_hash = connect.hash };
    try testing.expect(!contact.forBatch(&.{first}));

    // The client reuses the connection ID for the second torrent.
    var announce: [98]u8 = @splat(0);
    @memcpy(announce[0..8], connect.bytes[8..16]);
    std.mem.writeInt(u32, announce[8..12], 1, .big);
    for ([_][20]u8{ first, second }, 1..) |hash, transaction| {
        std.mem.writeInt(u32, announce[12..16], @intCast(transaction), .big);
        @memcpy(announce[16..36], &hash);
        const reply = Witness.trackerReply(&announce, &buf) orelse return error.AnnounceIgnored;
        try testing.expectEqual(20, reply.bytes.len);
        try testing.expectEqualSlices(u8, announce[8..16], reply.bytes[0..8]);
        contact.udp_hash = reply.hash;
        try testing.expect(contact.forBatch(&.{hash}));
        try testing.expectEqual(transaction == 2, contact.forBatch(&.{second}));
    }
    try testing.expect(Witness.trackerReply(announce[0..97], &buf) == null);
    announce[0] ^= 1;
    try testing.expect(Witness.trackerReply(&announce, &buf) == null);
}
