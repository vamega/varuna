//! Measures varuna-tui with a long list. A server on the loopback interface
//! answers with the daemon's own code for `sync/maindata`, and the real program
//! runs in a pseudo-terminal.
//!
//!     zig build measure-tui -Doptimize=safe -- [torrents]
//!
//! Arguments: varuna-tui [torrents] [deltas of each kind]
const std = @import("std");
const printReport = @import("logging").report;
const net = @import("net_compat");
const posix = @import("posix_compat");
const varuna = @import("varuna");
const pty = @import("pty.zig");

pub const std_options: std.Options = .{ .log_level = .err };

const Program = pty.Program;
const Stats = varuna.daemon.torrent_session.Stats;
const patience_ms = 60_000;

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const count = if (args.len > 2) try std.fmt.parseInt(usize, args[2], 10) else 10_000;
    const deltas = if (args.len > 3) try std.fmt.parseInt(usize, args[3], 10) else 20;
    // The server thread runs until the end of the process.
    var server: Server = try .init(std.heap.smp_allocator, init.io, count);
    (try std.Thread.spawn(.{}, Server.run, .{&server})).detach();

    const address = try std.fmt.allocPrint(init.arena.allocator(), "127.0.0.1:{d}", .{server.port});
    const begin = server.now();
    const p = try Program.start(init.gpa, init.io, .{ .argv = &.{ args[1], address }, .env = &.{ "TERM=xterm-256color", "COLORTERM=truecolor", "HOME=/nonexistent" } });
    defer p.deinit();

    var text: [40]u8 = undefined;
    try p.waitFor(try std.fmt.bufPrint(&text, "Torrents · {d}", .{count}), true, patience_ms);
    const shown = server.now();
    printReport("torrents: {d}\nfirst list: {d:.1} MiB, on the screen {d} ms after the start and {d} ms after the request\n", .{
        count, mib(server.answer.bytes), shown - begin, shown - server.answer.asked,
    });
    try memory(p, "after the first list");

    // The program must get past the default limit for a reply.
    const limit = (varuna.io.http_executor.HttpExecutor.Config{}).max_response_size;
    if (count >= 10_000 and server.answer.bytes <= limit) return error.ListIsTooSmallForThisTest;

    for ([_]usize{ count / 100, count }) |changed| {
        server.change.store(changed, .release);
        // The first answer after this may have been on its way.
        try next(p, &server);
        var sum: i64 = 0;
        var worst: i64 = 0;
        const cpu = try cpuMs(p);
        for (0..deltas) |_| {
            try next(p, &server);
            const took = server.now() - server.answer.asked;
            sum += took;
            worst = @max(worst, took);
        }
        const n: i64 = @intCast(deltas);
        printReport("delta with {d} changed torrents: {d:.2} MiB, on the screen {d} ms after the request, at worst {d} ms; {d} ms of processor time in the client\n", .{
            changed, mib(server.answer.bytes), @divTrunc(sum, n), worst, @divTrunc(try cpuMs(p) - cpu, n),
        });
    }
    try memory(p, "after the deltas");
    var keys: [80]u8 = undefined;
    try p.run(try std.fmt.bufPrint(&keys, "G / \"number {d}\" enter wait:\"number {d}\" q", .{ count - 1, count - 1 }));
    _ = try p.waitEnd(patience_ms);
    std.process.exit(0);
}

/// Asks for the next delta and waits until it is on the screen. The number of
/// DHT nodes in the header counts the answers.
fn next(p: *Program, server: *Server) !void {
    const expected = server.nodes.load(.acquire) + 1;
    try p.send("\x12"); // ctrl-r
    var text: [40]u8 = undefined;
    var n = expected;
    // The client also asks on its own, so a later number is as good.
    while (true) : (n = server.nodes.load(.acquire)) {
        p.waitFor(try std.fmt.bufPrint(&text, "DHT {d} ", .{n}), true, patience_ms) catch |err| {
            if (server.nodes.load(.acquire) > n) continue;
            return err;
        };
        return;
    }
}

fn mib(bytes: usize) f64 {
    return @as(f64, @floatFromInt(bytes)) / (1 << 20);
}

fn proc(p: *Program, file: []const u8, buf: []u8) ![]const u8 {
    var path: [64]u8 = undefined;
    return std.Io.Dir.cwd().readFile(p.io, try std.fmt.bufPrint(&path, "/proc/{d}/{s}", .{ p.pid, file }), buf);
}

fn memory(p: *Program, when: []const u8) !void {
    var buf: [4096]u8 = undefined;
    const status = try proc(p, "status", &buf);
    printReport("memory {s}: {d} MiB now, {d} MiB at the peak\n", .{ when, try kib(status, "VmRSS:") / 1024, try kib(status, "VmHWM:") / 1024 });
}

fn kib(status: []const u8, name: []const u8) !usize {
    const at = std.mem.indexOf(u8, status, name) orelse return error.NoSuchField;
    var it = std.mem.tokenizeAny(u8, status[at + name.len ..], " \t");
    return std.fmt.parseInt(usize, it.next() orelse return error.NoSuchField, 10);
}

/// User and system time. The kernel counts it in steps of 10 ms.
fn cpuMs(p: *Program) !i64 {
    var buf: [1024]u8 = undefined;
    const stat = try proc(p, "stat", &buf);
    var it = std.mem.tokenizeScalar(u8, stat[(std.mem.lastIndexOfScalar(u8, stat, ')') orelse return error.NoSuchField) + 1 ..], ' ');
    for (0..11) |_| _ = it.next();
    var ticks: i64 = 0;
    for (0..2) |_| ticks += try std.fmt.parseInt(i64, it.next() orelse return error.NoSuchField, 10);
    return ticks * 10;
}

const Server = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    fd: posix.fd_t,
    port: u16,
    manager: Manager,
    sync: varuna.rpc.sync.SyncState,
    /// Torrents that differ in each delta.
    change: std.atomic.Value(usize) = .init(0),
    nodes: std.atomic.Value(usize) = .init(1000),
    /// The last answer with torrents. The client shows it only after it is
    /// complete, so the test reads it without a lock.
    answer: struct { bytes: usize = 0, asked: i64 = 0 } = .{},

    fn init(gpa: std.mem.Allocator, io: std.Io, count: usize) !Server {
        const fd = try posix.socket(posix.AF.INET, posix.SOCK.STREAM | posix.SOCK.CLOEXEC, 0);
        var addr = net.Address.initIp4(.{ 127, 0, 0, 1 }, 0);
        var len = addr.getOsSockLen();
        try posix.bind(fd, &addr.any, len);
        try posix.listen(fd, 16);
        try posix.getsockname(fd, &addr.any, &len);
        return .{ .gpa = gpa, .io = io, .fd = fd, .port = addr.getPort(), .manager = try .init(gpa, count), .sync = .init(gpa) };
    }

    fn now(self: *const Server) i64 {
        return std.Io.Timestamp.now(self.io, .awake).toMilliseconds();
    }

    /// One request after the other, as the daemon does it.
    fn run(self: *Server) void {
        while (true) {
            const fd = posix.accept(self.fd, null, null, posix.SOCK.CLOEXEC) catch return;
            defer posix.close(fd);
            self.serve(fd) catch |err| printReport("load server: {t}\n", .{err});
        }
    }

    fn serve(self: *Server, fd: posix.fd_t) !void {
        var buf: [4096]u8 = undefined;
        var used: usize = 0;
        while (std.mem.indexOf(u8, buf[0..used], "\r\n\r\n") == null) {
            const n = try posix.recv(fd, buf[used..], 0);
            if (n == 0) return;
            used += n;
        }
        const prefix = "GET /api/v2/sync/maindata?rid=";
        if (!std.mem.startsWith(u8, buf[0..used], prefix)) return self.reply(fd, "{}");
        const asked = self.now();
        const rid = try std.fmt.parseInt(u64, std.mem.sliceTo(buf[prefix.len..used], ' '), 10);
        self.manager.touch(self.change.load(.acquire));
        self.manager.nodes = self.nodes.load(.monotonic) + 1;
        const body = try self.sync.computeDelta(&self.manager, self.gpa, rid);
        defer self.gpa.free(body);
        self.answer = .{ .bytes = body.len, .asked = asked };
        self.nodes.store(self.manager.nodes, .release);
        try self.reply(fd, body);
    }

    fn reply(_: *Server, fd: posix.fd_t, body: []const u8) !void {
        var head: [160]u8 = undefined;
        try sendAll(fd, try std.fmt.bufPrint(&head, "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n", .{body.len}));
        try sendAll(fd, body);
    }

    fn sendAll(fd: posix.fd_t, bytes: []const u8) !void {
        var rest = bytes;
        while (rest.len > 0) rest = rest[try posix.send(fd, rest, posix.MSG.NOSIGNAL)..];
    }
};

/// Stands in for the daemon's SessionManager.
const Manager = struct {
    stats: []Stats,
    round: u64 = 0,
    nodes: usize = 0,
    mutex: NoMutex = .{},
    category_store: categories.CategoryStore,
    tag_store: categories.TagStore,
    queue_manager: struct { config: struct { enabled: bool = false } = .{} } = .{},
    default_save_path: []const u8 = "/",
    roots: varuna.storage.path_confinement.Roots = .{},

    const categories = varuna.daemon.categories;
    const NoMutex = struct {
        pub fn lock(_: *NoMutex) void {}
        pub fn unlock(_: *NoMutex) void {}
    };
    pub const TransferInfo = struct {
        dl_speed: u64 = 0,
        ul_speed: u64 = 0,
        dl_data: u64 = 0,
        ul_data: u64 = 0,
        dl_session: u64 = 0,
        ul_session: u64 = 0,
        dl_limit: u64 = 0,
        ul_limit: u64 = 0,
        dht_nodes: usize = 0,
        total_peer_connections: u16 = 0,
        connection_status: varuna.io.event_loop.ConnectionStatus = .disconnected,

        /// The load is about the lists, so the sums stay 0.
        pub fn addTorrent(_: *TransferInfo, _: Stats) void {}
    };

    fn init(gpa: std.mem.Allocator, count: usize) !Manager {
        const stats = try gpa.alloc(Stats, count);
        for (stats, 0..) |*s, i| {
            s.* = .{
                .state = switch (i % 4) {
                    0 => .downloading,
                    3 => .paused,
                    else => .seeding,
                },
                .progress = if (i % 4 == 0) 0.4 else 1,
                .pieces_have = 4000,
                .pieces_total = 6000,
                .total_size = 3 << 30,
                .bytes_downloaded = 2 << 30,
                .total_downloaded = 2 << 30,
                .total_uploaded = 5 << 30,
                .ratio = 2.5,
                .added_on = 1796000000 + @as(i64, @intCast(i)),
                .name = try std.fmt.allocPrint(gpa, "Some Linux distribution 2026.12 torrent {d} (x86_64) [netinst] number {d}", .{ i, i }),
                .save_path = "/srv/torrents/linux",
                .category = if (i % 3 == 0) "linux" else "",
                .tags = if (i % 5 == 0) "iso,archive" else "",
                .trackers = &.{"https://tracker.example.org/0123456789abcdef0123456789abcdef/announce"},
            };
            _ = std.fmt.bufPrint(&s.info_hash_hex, "{x:0>40}", .{i + 1}) catch unreachable;
        }
        var self: Manager = .{ .stats = stats, .category_store = .init(gpa), .tag_store = .init(gpa) };
        try self.category_store.create("linux", .{});
        for ([_][]const u8{ "iso", "archive" }) |tag| try self.tag_store.create(tag);
        return self;
    }

    fn touch(self: *Manager, changed: usize) void {
        self.round += 1;
        for (0..changed) |i| self.stats[i * (self.stats.len / changed)].upload_speed = self.round * 1000 + i;
    }

    pub fn listTorrents(self: *Manager, gpa: std.mem.Allocator) ![][40]u8 {
        const hashes = try gpa.alloc([40]u8, self.stats.len);
        for (hashes, self.stats) |*hash, stat| hash.* = stat.info_hash_hex;
        return hashes;
    }

    /// `init` makes the hash from the index.
    pub fn getStats(self: *Manager, hash: []const u8) !Stats {
        return self.stats[(try std.fmt.parseInt(usize, hash[24..], 16)) - 1];
    }

    pub fn hasTorrent(_: *Manager, _: []const u8) bool {
        return true;
    }

    pub fn withLoopInfo(self: *Manager, sum: TransferInfo) TransferInfo {
        var info = sum;
        info.dht_nodes = self.nodes;
        return info;
    }
};
