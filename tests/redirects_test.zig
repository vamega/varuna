//! The HTTP executor follows redirects, for trackers, web seeds and torrents
//! that are added by URL. The servers here have addresses of their own on a
//! simulated network.

const std = @import("std");
const net = @import("net_compat");
const posix = @import("posix_compat");
const testing = std.testing;
const varuna = @import("varuna");
const ifc = varuna.io.io_interface;
const SimIO = varuna.io.sim_io.SimIO;
const HttpExecutor = varuna.io.http_executor.HttpExecutorOf(SimIO);

const pass_ns = std.time.ns_per_ms;

/// Two public servers, one in the home network and one on this machine.
const near = "http://1.1.1.1:80";
const far = "http://8.8.8.8:80";
const home = "http://192.168.1.1:80";
const self_url = "http://127.0.0.1:80";
const urls = [_][]const u8{ near, far, home, self_url };

const Page = struct {
    path: []const u8,
    /// Without the empty line and the length.
    head: []const u8,
    body: []const u8 = "",
    /// Promised, but the server sends only `body`.
    length: ?u64 = null,
};

const World = struct {
    arena: std.heap.ArenaAllocator,
    io: SimIO,
    executor: *HttpExecutor,
    servers: [urls.len]Server = undefined,

    fn init(self: *World, pages: [urls.len][]const Page) !void {
        self.* = .{ .arena = .init(testing.allocator), .io = undefined, .executor = undefined };
        self.io = try .init(testing.allocator, .{ .socket_capacity = 128 });
        for (&self.servers, urls, pages) |*server, url, server_pages| {
            server.* = .{ .world = self, .pages = server_pages };
            try server.start(url);
        }
        self.executor = try .create(testing.allocator, &self.io, .{});
    }

    fn deinit(self: *World) void {
        self.executor.destroy();
        for (&self.servers) |*server| server.stop();
        for (0..10) |_| self.io.advance(pass_ns) catch {};
        self.io.deinit();
        self.arena.deinit();
    }

    fn pass(self: *World) !void {
        self.executor.tick();
        try self.io.advance(pass_ns);
    }

    fn fetch(self: *World, url: []const u8) !Answer {
        return self.run(try .init(self, Answer.onComplete, try .parse(url)));
    }

    /// `job` gets its context here.
    fn run(self: *World, job: HttpExecutor.Job) !Answer {
        var answer: Answer = .{ .world = self };
        var with_context = job;
        with_context.context = &answer;
        const handle = try self.executor.submit(with_context);
        for (0..1_000) |_| {
            if (answer.calls > 0) break;
            try self.pass();
        } else return error.NoAnswer;
        try testing.expectEqual(1, answer.calls);
        try testing.expectEqual(handle, answer.handle);
        return answer;
    }

    fn requests(self: *const World) usize {
        var count: usize = 0;
        for (&self.servers) |*server| count += server.requests.items.len;
        return count;
    }
};

const Answer = struct {
    world: *World,
    calls: u32 = 0,
    handle: HttpExecutor.Handle = undefined,
    status: u16 = 0,
    body: []const u8 = "",
    err: ?anyerror = null,
    written: u32 = 0,

    fn onComplete(context: *anyopaque, result: HttpExecutor.RequestResult) void {
        const self: *Answer = @ptrCast(@alignCast(context));
        self.* = .{
            .world = self.world,
            .calls = self.calls + 1,
            .handle = result.handle,
            .status = result.status,
            .body = self.world.arena.allocator().dupe(u8, result.body orelse "") catch @panic("out of memory"),
            .err = result.err,
            .written = result.target_bytes_written,
        };
    }
};

const Server = struct {
    world: *World,
    pages: []const Page,
    /// Read, but not answered.
    silent: bool = false,
    requests: std.ArrayList([]const u8) = .empty,
    conns: std.ArrayList(*Conn) = .empty,
    fd: posix.fd_t = -1,
    completion: ifc.Completion = .{},
    result: ?ifc.Result = null,

    fn onDone(ud: ?*anyopaque, _: *ifc.Completion, result: ifc.Result) ifc.CallbackAction {
        const self: *Server = @ptrCast(@alignCast(ud.?));
        self.result = result;
        return .disarm;
    }

    fn wait(self: *Server) !ifc.Result {
        while (self.result == null) try self.world.io.advance(pass_ns);
        defer self.result = null;
        return self.result.?;
    }

    fn start(self: *Server, url: []const u8) !void {
        const io = &self.world.io;
        const parsed = try varuna.net.Url.parse(url);
        try io.socket(.{ .domain = posix.AF.INET, .sock_type = posix.SOCK.STREAM, .protocol = 0 }, &self.completion, self, onDone);
        self.fd = try (try self.wait()).socket;
        try io.bind(.{ .fd = self.fd, .addr = try net.Address.parseIp4(parsed.host, parsed.port) }, &self.completion, self, onDone);
        try (try self.wait()).bind;
        try io.listen(.{ .fd = self.fd }, &self.completion, self, onDone);
        try (try self.wait()).listen;
        try io.accept(.{ .fd = self.fd, .multishot = true }, &self.completion, self, onAccept);
    }

    fn stop(self: *Server) void {
        self.world.io.closeSocket(self.fd);
        for (self.conns.items) |conn| {
            const fd = conn.fd;
            conn.fd = -1;
            self.world.io.closeSocket(fd);
        }
    }

    fn onAccept(ud: ?*anyopaque, _: *ifc.Completion, result: ifc.Result) ifc.CallbackAction {
        const self: *Server = @ptrCast(@alignCast(ud.?));
        const accepted = result.accept catch return .disarm;
        const arena = self.world.arena.allocator();
        const conn = arena.create(Conn) catch @panic("out of memory");
        conn.* = .{ .server = self, .fd = accepted.fd };
        self.conns.append(arena, conn) catch @panic("out of memory");
        conn.receive();
        return .rearm;
    }

    fn last(self: *const Server) []const u8 {
        return self.requests.items[self.requests.items.len - 1];
    }
};

const Conn = struct {
    server: *Server,
    fd: posix.fd_t,
    recv_c: ifc.Completion = .{},
    send_c: ifc.Completion = .{},
    buf: [8192]u8 = undefined,
    len: usize = 0,
    answer: []const u8 = &.{},

    fn receive(self: *Conn) void {
        self.server.world.io.recv(.{ .fd = self.fd, .buf = self.buf[self.len..] }, &self.recv_c, self, onRecv) catch @panic("recv");
    }

    fn onRecv(ud: ?*anyopaque, _: *ifc.Completion, result: ifc.Result) ifc.CallbackAction {
        const self: *Conn = @ptrCast(@alignCast(ud.?));
        const n = result.recv catch return .disarm;
        if (n == 0 or self.fd < 0) return .disarm;
        self.len += n;
        const text = self.buf[0..self.len];
        // A body comes together with its head here.
        if (std.mem.find(u8, text, "\r\n\r\n") == null) {
            self.receive();
            return .disarm;
        }
        const arena = self.server.world.arena.allocator();
        self.server.requests.append(arena, arena.dupe(u8, text) catch @panic("out of memory")) catch @panic("out of memory");
        self.len = 0;
        if (self.server.silent) return .disarm;
        var words = std.mem.splitScalar(u8, self.server.last(), ' ');
        _ = words.next();
        const path = words.next().?;
        const page: Page = for (self.server.pages) |page| {
            if (std.mem.eql(u8, page.path, path)) break page;
        } else .{ .path = path, .head = "404 Not Found" };
        self.answer = std.fmt.allocPrint(arena, "HTTP/1.1 {s}\r\nContent-Length: {d}\r\n\r\n{s}", .{
            page.head, page.length orelse page.body.len, page.body,
        }) catch @panic("out of memory");
        self.send();
        return .disarm;
    }

    fn send(self: *Conn) void {
        self.server.world.io.send(.{ .fd = self.fd, .buf = self.answer }, &self.send_c, self, onSent) catch @panic("send");
    }

    fn onSent(ud: ?*anyopaque, _: *ifc.Completion, result: ifc.Result) ifc.CallbackAction {
        const self: *Conn = @ptrCast(@alignCast(ud.?));
        if (self.fd < 0) return .disarm;
        self.answer = self.answer[result.send catch return .disarm ..];
        if (self.answer.len > 0) self.send() else self.receive();
        return .disarm;
    }
};

test "a redirect leads to the answer" {
    var world: World = undefined;
    try world.init(.{
        &.{
            .{ .path = "/301", .head = "301 Moved\r\nLocation: " ++ far ++ "/page?a=b#part", .body = "<html>moved</html>" },
            .{ .path = "/302", .head = "302 Found\r\nLocation: /dir/303" },
            .{ .path = "/dir/303", .head = "303 See Other\r\nlocation: 307" },
            .{ .path = "/dir/307", .head = "307 Temporary\r\nLocation: //8.8.8.8/308" },
            .{ .path = "/nowhere", .head = "302 Found", .body = "no" },
            .{ .path = "/broken", .head = "302 Found\r\nLocation: udp://8.8.8.8:1/" },
        },
        &.{
            .{ .path = "/308", .head = "308 Permanent\r\nLocation: page?a=b" },
            .{ .path = "/page?a=b", .head = "200 OK", .body = "here" },
        },
        &.{},
        &.{},
    });
    defer world.deinit();
    for ([_][]const u8{ "/301", "/302" }) |path| {
        const url = try std.mem.concat(world.arena.allocator(), u8, &.{ near, path });
        const answer = try world.fetch(url);
        try testing.expectEqual(null, answer.err);
        try testing.expectEqual(200, answer.status);
        // Nothing of the pages on the way.
        try testing.expectEqualStrings("here", answer.body);
    }
    // The connections stayed open.
    try testing.expectEqual(1, world.servers[0].conns.items.len);
    try testing.expectEqual(1, world.servers[1].conns.items.len);
    try testing.expect(std.mem.find(u8, world.servers[1].last(), "Host: 8.8.8.8\r\n") != null);

    const nowhere = try world.fetch(near ++ "/nowhere");
    try testing.expectEqual(302, nowhere.status);
    try testing.expectEqualStrings("no", nowhere.body);
    try testing.expectEqual(@as(?anyerror, error.InvalidRedirect), (try world.fetch(near ++ "/broken")).err);
}

test "redirects that go on and on end" {
    var world: World = undefined;
    try world.init(.{
        &.{ .{ .path = "/loop", .head = "302 Found\r\nLocation: /loop" }, .{ .path = "/a", .head = "302 Found\r\nLocation: " ++ far ++ "/b" } },
        &.{.{ .path = "/b", .head = "302 Found\r\nLocation: " ++ near ++ "/a" }},
        &.{},
        &.{},
    });
    defer world.deinit();
    for ([_][]const u8{ near ++ "/loop", near ++ "/a" }, 1..) |url, i| {
        const answer = try world.fetch(url);
        try testing.expectEqual(@as(?anyerror, error.TooManyRedirects), answer.err);
        try testing.expectEqual(6 * i, world.requests());
    }
}

test "a redirected request keeps its headers, but not its cookie on another server" {
    var world: World = undefined;
    try world.init(.{
        &.{ .{ .path = "/away", .head = "302 Found\r\nLocation: " ++ far ++ "/" }, .{ .path = "/on", .head = "302 Found\r\nLocation: /here" } },
        &.{},
        &.{},
        &.{},
    });
    defer world.deinit();
    var job: HttpExecutor.Job = try .init(undefined, Answer.onComplete, try .parse(near ++ "/on"));
    try job.setCookie("secret=1");
    job.extra_headers[0] = try .set("Range: bytes=5-9");
    _ = try world.run(job);
    try testing.expect(std.mem.startsWith(u8, world.servers[0].last(), "GET /here "));
    try testing.expect(std.mem.find(u8, world.servers[0].last(), "secret") != null);
    try testing.expect(std.mem.find(u8, world.servers[0].last(), "\r\nRange: bytes=5-9\r\n") != null);

    // A login in the first URL is not sent anywhere.
    job = try .init(undefined, Answer.onComplete, try .parse("http://user:secret@1.1.1.1/away"));
    try job.setCookie("secret=1");
    job.extra_headers[0] = try .set("Range: bytes=5-9");
    _ = try world.run(job);
    try testing.expectEqual(1, world.servers[1].requests.items.len);
    try testing.expect(std.mem.find(u8, world.servers[1].last(), "secret") == null);
    try testing.expect(std.mem.find(u8, world.servers[1].last(), "\r\nRange: bytes=5-9\r\n") != null);
}

test "a redirected POST is sent again only where that is meant" {
    var world: World = undefined;
    try world.init(.{
        &.{
            .{ .path = "/301", .head = "301 Moved\r\nLocation: /get" },
            .{ .path = "/302", .head = "302 Found\r\nLocation: /get" },
            .{ .path = "/303", .head = "303 See Other\r\nLocation: /get" },
            .{ .path = "/307", .head = "307 Temporary\r\nLocation: /post" },
            .{ .path = "/308", .head = "308 Permanent\r\nLocation: /post" },
        },
        &.{},
        &.{},
        &.{},
    });
    defer world.deinit();
    for ([_][]const u8{ "/301", "/302", "/303", "/307", "/308" }) |path| {
        const url = try std.mem.concat(world.arena.allocator(), u8, &.{ near, path });
        var job: HttpExecutor.Job = try .init(undefined, Answer.onComplete, try .parse(url));
        try job.setMethodOn("POST");
        try job.setContentType("text/plain");
        job.body = "hello";
        _ = try world.run(job);
        const request = world.servers[0].last();
        const again = path[3] > '3';
        try testing.expect(std.mem.startsWith(u8, request, if (again) "POST /post " else "GET /get "));
        try testing.expectEqual(again, std.mem.endsWith(u8, request, "\r\n\r\nhello"));
        try testing.expectEqual(again, std.mem.find(u8, request, "Content-Type") != null);
    }
}

test "a public server cannot send us to the home network" {
    var world: World = undefined;
    const ok: Page = .{ .path = "/ok", .head = "200 OK", .body = "home" };
    try world.init(.{
        &.{
            .{ .path = "/home", .head = "302 Found\r\nLocation: " ++ home ++ "/ok" },
            .{ .path = "/self", .head = "302 Found\r\nLocation: " ++ self_url ++ "/ok" },
            .{ .path = "/ok", .head = "200 OK", .body = "public" },
        },
        &.{.{ .path = "/chain", .head = "302 Found\r\nLocation: " ++ near ++ "/home" }},
        &.{ ok, .{ .path = "/self", .head = "302 Found\r\nLocation: " ++ self_url ++ "/ok" }, .{ .path = "/out", .head = "302 Found\r\nLocation: " ++ near ++ "/ok" } },
        &.{ ok, .{ .path = "/home", .head = "302 Found\r\nLocation: " ++ home ++ "/ok" } },
    });
    defer world.deinit();
    // Twice: first over new connections, then over those that are open, also
    // to the servers at home.
    for (0..2) |_| {
        for ([_][]const u8{ near ++ "/home", near ++ "/self", far ++ "/chain" }) |url| {
            const requests = world.servers[2].requests.items.len + world.servers[3].requests.items.len;
            try testing.expectEqual(@as(?anyerror, error.RedirectToLocalNetwork), (try world.fetch(url)).err);
            try testing.expectEqual(requests, world.servers[2].requests.items.len + world.servers[3].requests.items.len);
        }
        // Whoever is at home already may go on, or leave.
        try testing.expectEqualStrings("home", (try world.fetch(home ++ "/self")).body);
        try testing.expectEqualStrings("home", (try world.fetch(self_url ++ "/home")).body);
        try testing.expectEqualStrings("public", (try world.fetch(home ++ "/out")).body);
    }
}

test "redirected requests wait for their turn, and can be cancelled there" {
    var world: World = undefined;
    try world.init(.{
        &.{.{ .path = "/away", .head = "302 Found\r\nLocation: " ++ far ++ "/" }},
        &.{.{ .path = "/", .head = "200 OK" }},
        &.{},
        &.{},
    });
    defer world.deinit();
    // It has shown life, so it may have three at a time.
    _ = try world.fetch(far ++ "/");
    world.servers[1].silent = true;
    var answers: [6]Answer = @splat(.{ .world = &world });
    var handles: [6]HttpExecutor.Handle = undefined;
    for (&answers, &handles) |*answer, *handle| {
        handle.* = try world.executor.submit(try .init(answer, Answer.onComplete, try .parse(near ++ "/away")));
    }
    for (0..200) |_| try world.pass();
    // The first request to it is over, so it is new again.
    const at_once = world.servers[1].requests.items.len - 1;
    try testing.expect(at_once >= 1 and at_once <= 3);
    try testing.expectEqual(6, world.servers[0].requests.items.len);
    for (&answers) |*answer| try testing.expectEqual(0, answer.calls);

    for (handles[0..5]) |handle| world.executor.cancel(handle);
    // The last one of them waits, or has started.
    _ = world.executor.letGo(handles[5]);
    world.servers[1].silent = false;
    for (0..200) |_| try world.pass();
    for (&answers) |*answer| try testing.expectEqual(0, answer.calls);
    for (world.executor.slots) |*slot| try testing.expect(slot.state == .free or slot.job.handle == handles[5]);
}

test "a redirected request that waits ends with the executor" {
    var world: World = undefined;
    try world.init(.{ &.{.{ .path = "/away", .head = "302 Found\r\nLocation: " ++ far ++ "/" }}, &.{}, &.{}, &.{} });
    defer world.deinit();
    world.servers[1].silent = true;
    var answer: Answer = .{ .world = &world };
    for (0..6) |_| _ = try world.executor.submit(try .init(&answer, Answer.onComplete, try .parse(near ++ "/away")));
    for (0..200) |_| try world.pass();
    try testing.expectEqual(0, answer.calls);
}

test "a large page around a redirect or an error is not read" {
    var world: World = undefined;
    const huge = 1 << 40;
    try world.init(.{
        &.{
            .{ .path = "/away", .head = "302 Found\r\nLocation: " ++ far ++ "/", .length = huge },
            .{ .path = "/error", .head = "503 Busy", .length = huge },
        },
        &.{.{ .path = "/", .head = "200 OK", .body = "here" }},
        &.{},
        &.{},
    });
    defer world.deinit();
    var target: [6]u8 = "......".*;
    for ([_][]const u8{ near ++ "/away", near ++ "/error" }) |url| {
        var job: HttpExecutor.Job = try .init(undefined, Answer.onComplete, try .parse(url));
        job.target_buf = &target;
        job.target_offset = 2;
        const answer = try world.run(job);
        try testing.expectEqual(null, answer.err);
        const found = answer.status == 200;
        try testing.expectEqual(@as(u16, if (found) 200 else 503), answer.status);
        try testing.expectEqual(@as(u32, if (found) 4 else 0), answer.written);
        try testing.expectEqualStrings("..here", &target);
    }
}
