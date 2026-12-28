const std = @import("std");
const builtin = @import("builtin");
const varuna = @import("varuna");

const http_text = varuna.net.http_text;
const CtlIO = if (builtin.os.tag == .linux)
    varuna.io.backend.EpollPosixBackend
else
    varuna.io.backend.KqueuePosixBackend;
const HttpExecutor = varuna.io.http_executor.HttpExecutorOf(CtlIO);

pub const form_type = "application/x-www-form-urlencoded";

pub const Request = struct {
    method: Method = .GET,
    /// Path and query, already escaped.
    path: []const u8,
    body: []const u8 = "",
    content_type: ?[]const u8 = null,

    pub const Method = enum { GET, POST };
};

pub const Response = struct {
    status: u16,
    headers: []const u8,
    body: []const u8,
};

/// A refused request is a separate case, so it cannot pass for a success.
pub const Reply = union(enum) {
    ok: Response,
    failed: Response,
};

pub const Field = struct { []const u8, []const u8 };

/// `name=value&...` with all names and values escaped.
pub fn formBody(arena: std.mem.Allocator, fields: []const Field) ![]u8 {
    var out = std.Io.Writer.Allocating.init(arena);
    var form = http_text.FormWriter{ .w = &out.writer };
    for (fields) |field| try form.field(field[0], field[1]);
    return out.toOwnedSlice();
}

pub const target = @import("target.zig");
pub const Scheme = target.Scheme;

pub const Client = struct {
    /// Replies stay valid until the arena is freed.
    arena: std.mem.Allocator,
    host: []const u8,
    port: u16,
    /// Defaults to plain HTTP, as used by the local daemon.
    scheme: Scheme = .http,
    /// Prefix of a reverse proxy, for example `/varuna`. Trailing and leading
    /// slashes are normalized when the request URL is built.
    base_path: []const u8 = "",
    /// Optional CA bundle for HTTPS, loaded in addition to the default roots.
    ca_file: ?[]const u8 = null,
    sid: ?[]const u8 = null,
    /// Null for the executor's default.
    max_response_size: ?usize = null,

    pub fn login(self: *Client, username: []const u8, password: []const u8) !void {
        const reply = try self.send(.{
            .method = .POST,
            .path = "/api/v2/auth/login",
            .body = try formBody(self.arena, &.{ .{ "username", username }, .{ "password", password } }),
            .content_type = form_type,
        });
        const response = switch (reply) {
            .ok => |response| response,
            .failed => return error.AuthenticationFailed,
        };
        // Both legacy 200/"Fails." replies and modern 401 replies have no cookie.
        self.sid = sidFromSetCookie(response.headers) orelse return error.AuthenticationFailed;
    }

    fn requestUrl(self: *Client, path: []const u8) ![]const u8 {
        const is_ip6 = std.mem.indexOfScalar(u8, self.host, ':') != null;
        const base_raw = std.mem.trim(u8, self.base_path, "/");
        const base = if (base_raw.len == 0) "" else try std.fmt.allocPrint(self.arena, "/{s}", .{base_raw});
        const slash = if (path.len == 0 or path[0] != '/') "/" else "";
        return std.fmt.allocPrint(self.arena, "{s}://{s}{s}{s}:{d}{s}{s}{s}", .{
            @tagName(self.scheme),
            if (is_ip6) "[" else "",
            self.host,
            if (is_ip6) "]" else "",
            self.port,
            base,
            slash,
            path,
        });
    }

    pub fn send(self: *Client, request: Request) !Reply {
        const url = try self.requestUrl(request.path);

        var exchange = Exchange{ .arena = self.arena };
        var job = try HttpExecutor.Job.init(&exchange, Exchange.onComplete, try varuna.net.Url.parse(url));
        // A POST must not turn into a GET that succeeds.
        job.max_redirects = 0;
        job.body = request.body;
        try job.setMethodOn(@tagName(request.method));
        if (request.content_type) |content_type| try job.setContentType(content_type);
        if (self.sid) |sid| try job.setCookie(try std.fmt.allocPrint(self.arena, "SID={s}", .{sid}));

        // The backend creates and closes sockets on this worker.
        var io = try CtlIO.init(self.arena, .{ .file_pool_workers = 1 });
        defer io.deinit();
        var config = HttpExecutor.Config{ .max_concurrent = 1, .max_per_host = 1 };
        if (self.max_response_size) |max| config.max_response_size = max;
        if (self.scheme == .https) config.ca_file = self.ca_file;
        const executor = try HttpExecutor.create(self.arena, &io, config);
        defer {
            executor.destroy();
            // Its last operation ends in here on kqueue, and then frees it.
            io.tick(0) catch {};
        }

        _ = try executor.submit(job);
        while (true) {
            executor.tick();
            if (exchange.result != null) break;
            try io.tick(1);
        }

        const response = try exchange.result.?;
        return if (response.status >= 200 and response.status < 300)
            .{ .ok = response }
        else
            .{ .failed = response };
    }
};

const Exchange = struct {
    arena: std.mem.Allocator,
    result: ?anyerror!Response = null,

    fn onComplete(context: *anyopaque, result: HttpExecutor.RequestResult) void {
        const self: *Exchange = @ptrCast(@alignCast(context));
        self.result = self.copy(result);
    }

    fn copy(self: *Exchange, result: HttpExecutor.RequestResult) !Response {
        if (result.err) |err| return err;
        // Something answered, but not with HTTP.
        if (result.status == 0) return error.NoResponse;
        return .{
            .status = result.status,
            .headers = try self.arena.dupe(u8, result.headers orelse ""),
            .body = try self.arena.dupe(u8, result.body orelse ""),
        };
    }
};

pub fn sidFromSetCookie(headers: []const u8) ?[]const u8 {
    var it = http_text.HeaderIterator.init(headers);
    while (it.next()) |header| {
        if (!std.ascii.eqlIgnoreCase(header.name, "set-cookie")) continue;
        if (!std.mem.startsWith(u8, header.value, "SID=")) continue;
        return std.mem.sliceTo(header.value["SID=".len..], ';');
    }
    return null;
}

const testing = std.testing;
const net = @import("net_compat");
const posix = @import("posix_compat");

/// Answers one request on each accepted connection.
const TestServer = struct {
    listen_fd: posix.fd_t,
    port: u16,
    /// The last bytes of the request.
    expect: []const u8,
    reply: []const u8,

    fn init(expect: []const u8, reply: []const u8) !TestServer {
        const fd = try posix.socket(posix.AF.INET, posix.SOCK.STREAM | posix.SOCK.CLOEXEC, 0);
        errdefer posix.close(fd);
        var addr = net.Address.initIp4(.{ 127, 0, 0, 1 }, 0);
        var len = addr.getOsSockLen();
        try posix.bind(fd, &addr.any, len);
        try posix.listen(fd, 1);
        try posix.getsockname(fd, &addr.any, &len);
        return .{ .listen_fd = fd, .port = addr.getPort(), .expect = expect, .reply = reply };
    }

    fn serveOne(self: *const TestServer) void {
        const fd = posix.accept(self.listen_fd, null, null, posix.SOCK.CLOEXEC) catch return;
        defer posix.close(fd);
        var buf: [1024]u8 = undefined;
        var used: usize = 0;
        while (!std.mem.endsWith(u8, buf[0..used], self.expect)) {
            const n = posix.recv(fd, buf[used..], 0) catch return;
            if (n == 0) return;
            used += n;
        }
        _ = posix.send(fd, self.reply, 0) catch {};
    }

    fn loginResult(self: *const TestServer, client: *Client, password: []const u8) !void {
        defer posix.close(self.listen_fd);
        const thread = try std.Thread.spawn(.{}, serveOne, .{self});
        defer thread.join();
        client.port = self.port;
        return client.login("u", password);
    }
};

test "request URLs carry the scheme, port, base path and IPv6 brackets" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var secure = Client{
        .arena = allocator,
        .host = "box.example",
        .port = 8443,
        .scheme = .https,
        .base_path = "/varuna/",
    };
    try testing.expectEqualStrings(
        "https://box.example:8443/varuna/api/v2/sync/maindata?rid=7",
        try secure.requestUrl("/api/v2/sync/maindata?rid=7"),
    );

    var plain = Client{ .arena = allocator, .host = "127.0.0.1", .port = 8080 };
    try testing.expectEqualStrings(
        "http://127.0.0.1:8080/api/v2/auth/login",
        try plain.requestUrl("/api/v2/auth/login"),
    );

    var ipv6 = Client{
        .arena = allocator,
        .host = "::1",
        .port = 443,
        .scheme = .https,
        .base_path = "varuna",
    };
    try testing.expectEqualStrings("https://[::1]:443/varuna/api", try ipv6.requestUrl("/api"));

    var root_path = Client{
        .arena = allocator,
        .host = "box.example",
        .port = 443,
        .scheme = .https,
        .base_path = "/",
    };
    try testing.expectEqualStrings("https://box.example:443/api", try root_path.requestUrl("/api"));
}

test "login escapes the password and stores the session id" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var client = Client{ .arena = arena.allocator(), .host = "127.0.0.1", .port = 0 };

    const good = try TestServer.init(
        "\r\n\r\nusername=u&password=a%2Bb%26c%3D%25",
        "HTTP/1.1 200 OK\r\nSet-Cookie: SID=abc; HttpOnly\r\nContent-Length: 3\r\n\r\nOk.",
    );
    try good.loginResult(&client, "a+b&c=%");
    try testing.expectEqualStrings("abc", client.sid.?);
}

test "login accepts qBittorrent 5.3.2 204 with an empty body" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var client = Client{ .arena = arena.allocator(), .host = "127.0.0.1", .port = 0 };
    const good = try TestServer.init(
        "\r\n\r\nusername=u&password=p",
        "HTTP/1.1 204 No Content\r\nSet-Cookie: SID=modern; HttpOnly\r\nContent-Length: 0\r\n\r\n",
    );
    try good.loginResult(&client, "p");
    try testing.expectEqualStrings("modern", client.sid.?);
}

test "login reports refused credentials" {
    for ([_][]const u8{
        "HTTP/1.1 200 OK\r\nContent-Length: 6\r\n\r\nFails.",
        "HTTP/1.1 401 Unauthorized\r\nContent-Length: 12\r\n\r\nUnauthorized",
        "HTTP/1.1 403 Forbidden\r\nSet-Cookie: SID=abc\r\nContent-Length: 0\r\n\r\n",
    }) |reply| {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        var client = Client{ .arena = arena.allocator(), .host = "127.0.0.1", .port = 0 };
        const server = try TestServer.init("password=p", reply);
        try testing.expectError(error.AuthenticationFailed, server.loginResult(&client, "p"));
        try testing.expectEqual(null, client.sid);
    }
}

test "a client can set its own limit for the size of a reply" {
    for ([_]?usize{ null, 1000 }) |limit| {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        var client = Client{ .arena = arena.allocator(), .host = "127.0.0.1", .port = 0, .max_response_size = limit };
        const reply = "HTTP/1.1 200 OK\r\nSet-Cookie: SID=abc\r\nContent-Length: 2000\r\n\r\n" ++ @as([2000]u8, @splat('x'));
        const server = try TestServer.init("password=p", reply);
        const result = server.loginResult(&client, "p");
        if (limit == null) try result else try testing.expectError(error.ResponseTooLarge, result);
    }
}
