//! `torrents/add` options that reach beyond the request: the cookie sent to
//! fetch a remote `.torrent`, and stop conditions after metadata or a check.

const std = @import("std");
const testing = std.testing;
const varuna = @import("varuna");
const net = @import("net_compat");
const posix = @import("posix_compat");
const fs = @import("fs_compat");

const EventLoop = varuna.io.event_loop.EventLoop;
const SessionManager = varuna.daemon.session_manager.SessionManager;

const TorrentBytes = struct {
    hash: [40]u8,
    bytes: []u8,
};

fn makeTorrent(allocator: std.mem.Allocator, name: []const u8, data: []const u8) !TorrentBytes {
    var info: std.ArrayList(u8) = .empty;
    defer info.deinit(allocator);
    try info.append(allocator, 'd');
    try info.print(allocator, "6:lengthi{d}e", .{data.len});
    try info.print(allocator, "4:name{d}:{s}", .{ name.len, name });
    try info.appendSlice(allocator, "12:piece lengthi16384e6:pieces20:");
    var digest: [20]u8 = undefined;
    std.crypto.hash.Sha1.hash(data, &digest, .{});
    try info.appendSlice(allocator, &digest);
    try info.append(allocator, 'e');

    const announce = "http://127.0.0.1:1/announce";
    var bytes: std.ArrayList(u8) = .empty;
    errdefer bytes.deinit(allocator);
    try bytes.print(allocator, "d8:announce{d}:{s}4:info", .{ announce.len, announce });
    try bytes.appendSlice(allocator, info.items);
    try bytes.append(allocator, 'e');
    var digest_info: [20]u8 = undefined;
    std.crypto.hash.Sha1.hash(info.items, &digest_info, .{});
    return .{
        .hash = std.fmt.bytesToHex(digest_info, .lower),
        .bytes = try bytes.toOwnedSlice(allocator),
    };
}

const Request = struct {
    path: []u8,
    cookie: ?[]u8,
};

/// A tiny nonblocking loopback HTTP server driven by the test loop.
const TinyServer = struct {
    allocator: std.mem.Allocator,
    fd: posix.fd_t,
    port: u16,
    torrent_body: []const u8 = &.{},
    expected_cookie: ?[]const u8 = null,
    require_cookie: bool = false,
    redirect_to: ?[]const u8 = null,
    requests: std.ArrayList(Request) = .empty,
    conn: ?Conn = null,

    const Conn = struct {
        fd: posix.fd_t,
        buf: [4096]u8 = undefined,
        len: usize = 0,
    };

    fn init(allocator: std.mem.Allocator, config: struct {
        torrent_body: []const u8 = &.{},
        expected_cookie: ?[]const u8 = null,
        require_cookie: bool = false,
        redirect_to: ?[]const u8 = null,
    }) !TinyServer {
        const fd = try posix.socket(posix.AF.INET, posix.SOCK.STREAM | posix.SOCK.CLOEXEC | posix.SOCK.NONBLOCK, 0);
        errdefer posix.close(fd);
        const any = net.Address.initIp4(.{ 127, 0, 0, 1 }, 0);
        try posix.bind(fd, &any.any, any.getOsSockLen());
        try posix.listen(fd, 8);
        var bound = any;
        var len: posix.socklen_t = @sizeOf(net.Address);
        try posix.getsockname(fd, &bound.any, &len);
        return .{
            .allocator = allocator,
            .fd = fd,
            .port = bound.getPort(),
            .torrent_body = config.torrent_body,
            .expected_cookie = config.expected_cookie,
            .require_cookie = config.require_cookie,
            .redirect_to = config.redirect_to,
        };
    }

    fn deinit(self: *TinyServer) void {
        if (self.conn) |conn| posix.close(conn.fd);
        posix.close(self.fd);
        for (self.requests.items) |request| {
            self.allocator.free(request.path);
            if (request.cookie) |cookie| self.allocator.free(cookie);
        }
        self.requests.deinit(self.allocator);
    }

    fn url(self: *const TinyServer, allocator: std.mem.Allocator, path: []const u8) ![]u8 {
        return std.fmt.allocPrint(allocator, "http://127.0.0.1:{d}{s}", .{ self.port, path });
    }

    fn poll(self: *TinyServer) !void {
        if (self.conn == null) {
            const fd = posix.accept(self.fd, null, null, posix.SOCK.NONBLOCK) catch |err| switch (err) {
                error.WouldBlock => return,
                else => return err,
            };
            self.conn = .{ .fd = fd };
        }
        const conn = &self.conn.?;
        while (std.mem.indexOf(u8, conn.buf[0..conn.len], "\r\n\r\n") == null) {
            if (conn.len == conn.buf.len) return error.RequestTooLarge;
            const n = posix.recv(conn.fd, conn.buf[conn.len..], 0) catch |err| switch (err) {
                error.WouldBlock => return,
                else => {
                    posix.close(conn.fd);
                    self.conn = null;
                    return;
                },
            };
            if (n == 0) {
                posix.close(conn.fd);
                self.conn = null;
                return;
            }
            conn.len += n;
        }

        const request = conn.buf[0..conn.len];
        const first_end = std.mem.indexOf(u8, request, "\r\n") orelse return error.BadRequest;
        const line = request[0..first_end];
        const first_space = std.mem.indexOfScalar(u8, line, ' ') orelse return error.BadRequest;
        const rest = line[first_space + 1 ..];
        const second_space = std.mem.indexOfScalar(u8, rest, ' ') orelse return error.BadRequest;
        const path = try self.allocator.dupe(u8, rest[0..second_space]);

        var cookie: ?[]u8 = null;
        var lines = std.mem.splitSequence(u8, request[first_end + 2 ..], "\r\n");
        while (lines.next()) |header| {
            if (header.len == 0) break;
            const colon = std.mem.indexOfScalar(u8, header, ':') orelse continue;
            if (!std.ascii.eqlIgnoreCase(header[0..colon], "cookie")) continue;
            const value = std.mem.trim(u8, header[colon + 1 ..], " \t");
            cookie = self.allocator.dupe(u8, value) catch |err| {
                self.allocator.free(path);
                if (cookie) |old| self.allocator.free(old);
                return err;
            };
        }
        self.requests.append(self.allocator, .{ .path = path, .cookie = cookie }) catch |err| {
            self.allocator.free(path);
            if (cookie) |value| self.allocator.free(value);
            return err;
        };

        var response_buf: [4096]u8 = undefined;
        const response: []const u8 = if (self.redirect_to) |target|
            try std.fmt.bufPrint(&response_buf, "HTTP/1.1 302 Found\r\nLocation: {s}\r\nContent-Length: 0\r\nConnection: close\r\n\r\n", .{target})
        else if (self.require_cookie and (cookie == null or !std.mem.eql(u8, cookie.?, self.expected_cookie orelse "")))
            "HTTP/1.1 403 Forbidden\r\nContent-Length: 9\r\nConnection: close\r\n\r\nforbidden"
        else
            try std.fmt.bufPrint(&response_buf, "HTTP/1.1 200 OK\r\nContent-Type: application/x-bittorrent\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}", .{ self.torrent_body.len, self.torrent_body });

        var offset: usize = 0;
        while (offset < response.len) {
            const n = posix.send(conn.fd, response[offset..], posix.MSG.NOSIGNAL) catch |err| switch (err) {
                error.WouldBlock => continue,
                else => break,
            };
            if (n == 0) break;
            offset += n;
        }
        posix.close(conn.fd);
        self.conn = null;
    }
};

const World = struct {
    allocator: std.mem.Allocator,
    el: EventLoop,
    sm: SessionManager,
    dir: fs.TmpDir,
    path: []const u8,

    fn init(allocator: std.mem.Allocator) !*World {
        const self = try allocator.create(World);
        errdefer allocator.destroy(self);
        self.allocator = allocator;
        self.el = EventLoop.initBare(allocator, 1) catch |err| {
            if (err == error.SystemResources) return error.SkipZigTest;
            return err;
        };
        errdefer self.el.deinit();
        self.sm = SessionManager.init(allocator);
        errdefer self.sm.deinit();
        self.dir = fs.tmpDir(.{});
        errdefer self.dir.cleanup();
        self.path = try self.dir.dir.realpathAlloc(allocator, ".");
        errdefer allocator.free(self.path);
        self.sm.shared_event_loop = &self.el;
        self.sm.default_save_path = self.path;
        return self;
    }

    fn deinit(self: *World) void {
        self.sm.deinit();
        self.el.deinit();
        self.allocator.free(self.path);
        self.dir.cleanup();
        self.allocator.destroy(self);
    }

    fn pump(self: *World, servers: []const *TinyServer) !void {
        for (servers) |server| try server.poll();
        self.sm.tickStarts();
        _ = self.sm.tickSessions();
        self.sm.tickTorrentUrlFetches();
        if (self.el.http_executor) |executor| executor.tick();
        try self.el.submitTimeout(std.time.ns_per_ms);
        try self.el.tick();
        for (servers) |server| try server.poll();
    }

    fn hasSession(self: *World, hash: *const [40]u8) bool {
        return self.sm.sessions.contains(hash);
    }
};

fn runUntil(world: *World, servers: []const *TinyServer, comptime condition: anytype) !void {
    for (0..1000) |_| {
        try world.pump(servers);
        if (condition(world)) return;
    }
    return error.TestTimedOut;
}

test "a remote torrent URL sends its cookie, and a wrong cookie gets no torrent" {
    const world = try World.init(testing.allocator);
    defer world.deinit();
    const allocator = testing.allocator;
    const cookie_data: [1000]u8 = @splat('c');
    const torrent = try makeTorrent(allocator, "cookie.bin", &cookie_data);
    defer allocator.free(torrent.bytes);

    var with_cookie = try TinyServer.init(allocator, .{
        .torrent_body = torrent.bytes,
        .expected_cookie = "uid=42; pass=secret",
        .require_cookie = true,
    });
    defer with_cookie.deinit();
    const good_url = try with_cookie.url(allocator, "/cookie.torrent");
    defer allocator.free(good_url);
    _ = try world.sm.addTorrentUrl(.{ .kind = .remote_torrent, .value = good_url }, world.path, .{
        .stopped = true,
        .cookie = "uid=42; pass=secret",
    });
    try runUntil(world, &.{&with_cookie}, struct {
        fn ready(w: *World) bool {
            return w.sm.remote_torrent_fetches.count() == 0;
        }
    }.ready);
    try testing.expect(world.hasSession(&torrent.hash));
    try testing.expectEqual(@as(usize, 1), with_cookie.requests.items.len);
    try testing.expectEqualStrings("uid=42; pass=secret", with_cookie.requests.items[0].cookie.?);

    var without_cookie = try TinyServer.init(allocator, .{
        .torrent_body = torrent.bytes,
        .expected_cookie = "uid=42; pass=secret",
        .require_cookie = true,
    });
    defer without_cookie.deinit();
    const bad_url = try without_cookie.url(allocator, "/cookie.torrent");
    defer allocator.free(bad_url);
    const other_data: [1000]u8 = @splat('o');
    const other = try makeTorrent(allocator, "other.bin", &other_data);
    defer allocator.free(other.bytes);
    without_cookie.torrent_body = other.bytes;
    _ = try world.sm.addTorrentUrl(.{ .kind = .remote_torrent, .value = bad_url }, world.path, .{ .stopped = true });
    try runUntil(world, &.{&without_cookie}, struct {
        fn ready(w: *World) bool {
            return w.sm.remote_torrent_fetches.count() == 0;
        }
    }.ready);
    try testing.expect(!world.hasSession(&other.hash));
    try testing.expectEqual(@as(usize, 1), without_cookie.requests.items.len);
    try testing.expect(without_cookie.requests.items[0].cookie == null);
}

test "a cross-server redirect does not leak the add cookie" {
    const world = try World.init(testing.allocator);
    defer world.deinit();
    const allocator = testing.allocator;
    const redirect_data: [1000]u8 = @splat('r');
    const torrent = try makeTorrent(allocator, "redirected.bin", &redirect_data);
    defer allocator.free(torrent.bytes);

    var destination = try TinyServer.init(allocator, .{ .torrent_body = torrent.bytes });
    defer destination.deinit();
    const target = try destination.url(allocator, "/cookie.torrent");
    defer allocator.free(target);
    var origin = try TinyServer.init(allocator, .{ .redirect_to = target });
    defer origin.deinit();
    const start = try origin.url(allocator, "/redirect.torrent");
    defer allocator.free(start);

    _ = try world.sm.addTorrentUrl(.{ .kind = .remote_torrent, .value = start }, world.path, .{
        .stopped = true,
        .cookie = "uid=42; pass=secret",
    });
    try runUntil(world, &.{ &origin, &destination }, struct {
        fn ready(w: *World) bool {
            return w.sm.remote_torrent_fetches.count() == 0;
        }
    }.ready);
    try testing.expect(world.hasSession(&torrent.hash));
    try testing.expectEqualStrings("uid=42; pass=secret", origin.requests.items[0].cookie.?);
    try testing.expectEqual(@as(usize, 1), destination.requests.items.len);
    try testing.expect(destination.requests.items[0].cookie == null);
}
