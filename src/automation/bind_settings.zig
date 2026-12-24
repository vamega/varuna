//! `network.bind_address` and `network.bind_device` with real sockets: a daemon
//! talks to a program that plays every kind of server and peer, and remembers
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

    const Contact = struct { kind: Kind, from: net.Address };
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

    fn note(self: *Witness, kind: Kind, from: net.Address) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        var address = from;
        address.setPort(0);
        self.contacts.append(gpa, .{ .kind = kind, .from = address }) catch @panic("out of memory");
    }

    fn takeDatagram(self: *Witness, fd: posix.fd_t) !void {
        var buf: [2048]u8 = undefined;
        var from: net.Address = undefined;
        var len: posix.socklen_t = @sizeOf(net.Address);
        const rc = std.os.linux.recvfrom(fd, &buf, buf.len, 0, @ptrCast(&from), &len);
        if (std.os.linux.errno(rc) != .SUCCESS) return error.ReceiveFailed;
        const data = buf[0..rc];
        const connect_magic = [_]u8{ 0, 0, 4, 0x17, 0x27, 0x10, 0x19, 0x80 };
        if (std.mem.startsWith(u8, data, &connect_magic)) return self.note(.udp_tracker, from);
        if (std.mem.startsWith(u8, data, "d1:")) return self.note(.dht, from);
        if (data.len >= 20 and data[0] & 0xf == 1) return self.note(.utp_peer, from);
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
                return self.note(if (std.mem.allEqual(u8, buf[29..48], 'M')) .metadata else .tcp_peer, from);
            }
        }
        const target = buf["GET ".len..n];
        if (std.mem.startsWith(u8, target, "/announce")) {
            self.note(.http_tracker, from);
            const peer = std.mem.toBytes(std.mem.nativeToBig(u16, port));
            return answer(fd, "200 OK", "d8:intervali1800e5:peers6:" ++ .{ 127, 0, 0, 1 } ++ peer ++
                "6:peers618:" ++ std.mem.toBytes(ip6.in6.sa.addr) ++ peer ++ "e");
        }
        self.note(if (std.mem.startsWith(u8, target, "/torrent")) .torrent_url else .web_seed, from);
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
    fn expect(self: *Witness, wanted: std.EnumSet(Kind), source: ?net.Address) !void {
        const begin = Shell.nowSeconds();
        while (Shell.nowSeconds() < begin + 60) : (thread.sleep(50 * std.time.ns_per_ms)) {
            self.mutex.lock();
            defer self.mutex.unlock();
            var missing = wanted;
            for (self.contacts.items) |contact| missing.remove(contact.kind);
            if (missing.count() == 0) break;
        } else {
            std.debug.print("only these were contacted:\n", .{});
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

    fn create(shell: *Shell, dir: []const u8, name: []const u8, config: struct { address: ?[]const u8 = null, device: ?[]const u8 = null, transport: Transport = .tcp_and_utp }) !Daemon {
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
                .transport = @tagName(config.transport),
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
        self.batches += 1;
        const server = try self.shell.fmt("//server.test:{d}", .{port});
        const trackers = [_][]const u8{
            try self.shell.fmt("http:{s}/announce", .{server}),
            try self.shell.fmt("udp:{s}/announce", .{server}),
            // With a bind address, one of each pair is out of reach.
            try self.shell.fmt("http://127.0.0.1:{d}/announce", .{port}),
            try self.shell.fmt("http://[::1]:{d}/announce", .{port}),
            try self.shell.fmt("udp://127.0.0.1:{d}/announce", .{port}),
            try self.shell.fmt("udp://[::1]:{d}/announce", .{port}),
        };
        const save_path = try harness.urlEncode(self.shell, self.config.data_dir);
        for (trackers, 0..) |tracker, i| {
            const web_seed = try self.shell.fmt("http:{s}/files/", .{server});
            const torrent = try self.shell.fmt("d8:announce{d}:{s}4:infod6:lengthi16384e4:name3:{d}{d:0>2}12:piece lengthi16384e6:pieces20:{s}e8:url-list{d}:{s}e", .{
                tracker.len, tracker, i, self.batches, "xxxxxxxxxxxxxxxxxxxx", web_seed.len, web_seed,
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
const recovery = "works again\n";

/// Runs `runInside` in namespaces of its own.
pub fn run(shell: *Shell, dir: []const u8) !void {
    if (builtin.os.tag != .linux) {
        std.debug.print("skipped: only Linux has network namespaces\n", .{});
        return;
    }
    if (shell.envOpt("VARUNA_OWN_NETWORK") != null) return try runInside(shell, dir);
    const inside = [_][]const u8{ "unshare", "--user", "--map-root-user", "--net", "--mount" };
    shell.exec(&(inside ++ .{"true"}), .{}) catch |err| {
        std.debug.print("skipped: this system does not let us make a network ({t})\n", .{err});
        return;
    };
    const result = try shell.execCapture(&(inside ++ .{
        "env",                                                    "VARUNA_OWN_NETWORK=1",
        try shell.fmt("WORK_DIR={s}", .{fs.path.dirname(dir).?}), try checks.selfPath(shell),
        "scenarios",                                              "bind-settings",
    }), .{});
    defer result.deinit(shell.allocator);
    std.debug.print("{s}", .{result.stderr});
}

fn runInside(shell: *Shell, dir: []const u8) !void {
    try shell.exec(&.{ "ip", "link", "set", "lo", "up" }, .{});
    const hosts_file = try shell.path(&.{ dir, "hosts" });
    try shell.writeFile(hosts_file, hosts);
    try mountOver(hosts_file, "/etc/hosts");
    const nsswitch = try shell.path(&.{ dir, "nsswitch.conf" });
    try shell.writeFile(nsswitch, "hosts: files\n");
    try mountOver(nsswitch, "/etc/nsswitch.conf");
    // This service has the hosts file of the machine.
    if (shell.fileExists("/run/nscd/socket")) {
        const empty = try shell.path(&.{ dir, "empty" });
        try shell.makePath(empty);
        try mountOver(empty, "/run/nscd");
    }
    const witness = try Witness.start();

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
        try daemon.addBatch();
        try witness.expect(allKinds(transport), source);
        if (source != null) try daemon.waitForLog("is not contacted: BindAddressFamily", 2);
        if (try daemon.logged(trouble) > 0) return error.UnexpectedTrouble;
        if (transport == .utp_only) {
            try daemon.waitForLog("metadata: uTP connection to", 1);
            if (witness.saw(.tcp_peer) or witness.saw(.metadata)) return error.PeerDialedOverTcp;
            continue;
        }
        if (address != null and accepts(ip4)) {
            std.debug.print("LEAK: peers can connect to another address than {s}\n", .{address.?});
            return error.WrongListenAddress;
        }
        if (source) |own| if (!accepts(own)) return error.DoesNotListen;
    };
    try runMissingDevice(shell, dir, witness);
    try runMissingAddress(shell, dir, witness);
    try runSystemdSockets(shell, dir);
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

/// The same torrents, but on an interface that leads to nobody. The WebAPI is on
/// it as well, so only the log tells what happens.
fn runMissingDevice(shell: *Shell, dir: []const u8, witness: *Witness) !void {
    try shell.exec(&.{ "ip", "link", "add", "vpn0", "type", "dummy" }, .{});
    try shell.exec(&.{ "ip", "link", "set", "vpn0", "up" }, .{});
    var daemon: Daemon = try .create(shell, dir, "device-tcp_and_utp", .{ .device = "vpn0" });
    witness.forget();
    try daemon.spawn();
    defer daemon.process.stop();
    errdefer daemon.process.printLogs();
    try witness.expectNothing(8);
    if (daemon.process.hasExited()) return error.DaemonExited;
    try shell.exec(&.{ "ip", "link", "del", "vpn0" }, .{});
    try daemon.waitForLog(trouble, 1);
    try witness.expectNothing(3);
    try shell.exec(&.{ "ip", "link", "add", "vpn0", "type", "dummy" }, .{});
    try daemon.waitForLog(recovery, 1);
    // The old sockets do not know the new interface of the same name.
    try daemon.waitForLog("TCP listener started", 2);
    try daemon.waitForLog("uTP listener started", 2);
    try witness.expectNothing(3);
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
    try witness.expect(allKinds(.tcp_and_utp), source);
    if (!accepts(source) or accepts(ip4)) return error.WrongListenAddress;

    try shell.exec(&.{ "ip", "address", "del", address, "dev", "lo" }, .{});
    try daemon.waitForLog(trouble, 2);
    witness.forget();
    try daemon.addBatch();
    try witness.expectNothing(12);

    try shell.exec(&.{ "ip", "address", "add", address, "dev", "lo" }, .{});
    try witness.expect(allKinds(.tcp_and_utp), source);
    witness.forget();
    try daemon.addBatch();
    // The DHT nodes have just been asked, and new torrents do not change that.
    var kinds = allKinds(.tcp_and_utp);
    kinds.remove(.dht);
    try witness.expect(kinds, source);
}

fn mountOver(what: []const u8, where: [:0]const u8) !void {
    const linux = std.os.linux;
    const source = try std.posix.toPosixPath(what);
    const errno = linux.errno(linux.mount(&source, where, null, linux.MS.BIND, 0));
    if (errno == .SUCCESS) return;
    std.debug.print("cannot mount {s} over {s}: {t}\n", .{ what, where, errno });
    return error.MountFailed;
}
