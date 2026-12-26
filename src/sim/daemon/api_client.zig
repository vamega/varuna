//! A client of the daemon's HTTP API. It sends one request at a time and
//! checks what is true of every answer: it comes, in time, and it parses.

const std = @import("std");
const printReport = @import("logging").report;
const World = @import("world.zig");
const Daemon = @import("daemon.zig").Daemon;
const api_port = @import("daemon.zig").api_port;
const gpa = World.gpa;
const sec = World.sec;

/// No call does work that a person would wait longer for.
const answer_limit = 10 * sec;

pub const Call = struct {
    method: []const u8,
    path: []const u8,
    content_type: []const u8 = "application/x-www-form-urlencoded",
    body: []const u8 = "",
    ctx: ?*anyopaque = null,
    done: ?*const fn (*Client, Call, u16, []const u8) void = null,
    /// When the user made it.
    at: u64 = 0,
};

pub const Client = struct {
    world: *World.World,
    host: *World.Host,
    daemon: *Daemon,
    queue: std.ArrayList(Call) = .empty,
    tcp: ?*World.Tcp = null,
    sid: ?[]u8 = null,
    inbox: std.ArrayList(u8) = .empty,
    busy: bool = false,
    number: u64 = 0,
    /// Logins that got no cookie would otherwise repeat for ever.
    logins: u32 = 0,

    pub fn create(w: *World.World, daemon: *Daemon) *Client {
        const self = gpa.create(Client) catch @panic("OOM");
        const name = std.fmt.allocPrint(gpa, "client{d}", .{daemon.index}) catch @panic("OOM");
        self.* = .{ .world = w, .daemon = daemon, .host = w.addHost(name, .{ 10, 0, 3, @intCast(daemon.index + 1) }) };
        return self;
    }

    /// The daemon went away. Calls that wait for an answer are forgotten.
    /// Returns when the first of them that changes anything was made.
    pub fn forget(self: *Client) ?u64 {
        const unanswered = for (self.queue.items) |c| {
            if (std.mem.eql(u8, c.method, "POST")) break c.at;
        } else null;
        self.queue.clearRetainingCapacity();
        self.busy = false;
        self.number += 1;
        self.sid = null;
        if (self.tcp) |t| t.close();
        self.tcp = null;
        return unanswered;
    }

    pub fn call(self: *Client, c: Call) void {
        self.queue.append(gpa, c) catch @panic("OOM");
        self.queue.items[self.queue.items.len - 1].at = self.world.now;
        self.next();
    }

    pub fn post(self: *Client, path: []const u8, comptime fmt: []const u8, args: anytype) void {
        self.call(.{ .method = "POST", .path = path, .body = std.fmt.allocPrint(gpa, fmt, args) catch @panic("OOM") });
    }

    fn next(self: *Client) void {
        if (self.busy or self.queue.items.len == 0) return;
        self.busy = true;
        self.number += 1;
        const w = self.world;
        const watch = gpa.create(Watch) catch @panic("OOM");
        watch.* = .{ .client = self, .number = self.number };
        w.after(answer_limit, watch, tooLate);
        if (self.tcp) |t| if (t.isOpen()) return self.send();
        self.tcp = w.dial(self.host, self.daemon.host.ip, api_port, .{ .ctx = self, .onOpen = onOpen, .onData = onData, .onClose = onClose });
    }

    const Watch = struct { client: *Client, number: u64 };

    fn tooLate(watch: *Watch) void {
        defer gpa.destroy(watch);
        const self = watch.client;
        if (self.number != watch.number or !self.busy) return;
        if (self.daemon.program == null) return;
        const c = self.current();
        if (self.tcp) |t| printReport("  the client is {s}, has {d} bytes of the answer, and the daemon {s} the connection\n", .{
            @tagName(t.state), self.inbox.items.len, if (t.peer == null) "never took" else "took",
        });
        self.daemon.describeApi();
        self.world.fail("api-no-answer", "{s}: {s} {s} got no answer in {d} s", .{ self.daemon.host.name, c.method, c.path, answer_limit / sec });
    }

    const login: Call = .{ .method = "POST", .path = "/api/v2/auth/login", .body = "username=admin&password=adminadmin" };

    fn current(self: *Client) Call {
        return if (self.sid == null) login else self.queue.items[0];
    }

    fn send(self: *Client) void {
        self.inbox.clearRetainingCapacity();
        const c = self.current();
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(gpa);
        out.print(gpa, "{s} {s} HTTP/1.1\r\nHost: daemon\r\n", .{ c.method, c.path }) catch @panic("OOM");
        if (self.sid) |sid| out.print(gpa, "Cookie: SID={s}\r\n", .{sid}) catch @panic("OOM");
        if (c.body.len > 0) out.print(gpa, "Content-Type: {s}\r\n", .{c.content_type}) catch @panic("OOM");
        out.print(gpa, "Content-Length: {d}\r\n\r\n", .{c.body.len}) catch @panic("OOM");
        out.appendSlice(gpa, c.body) catch @panic("OOM");
        self.world.count(.api_calls);
        self.tcp.?.write(out.items);
    }

    fn onOpen(ctx: *anyopaque, tcp: *World.Tcp) void {
        const self: *Client = @ptrCast(@alignCast(ctx));
        if (self.tcp == tcp and self.busy) self.send();
    }

    fn onClose(ctx: *anyopaque, tcp: *World.Tcp) void {
        const self: *Client = @ptrCast(@alignCast(ctx));
        if (self.tcp != tcp) return;
        self.tcp = null;
        if (!self.busy) return;
        if (self.daemon.program == null or self.daemon.stopping) return;
        const c = self.current();
        self.world.fail("api-no-answer", "{s}: the connection closed before the answer to {s} {s}", .{ self.daemon.host.name, c.method, c.path });
    }

    fn header(head: []const u8, name: []const u8) ?[]const u8 {
        var it = std.mem.splitSequence(u8, head, "\r\n");
        while (it.next()) |line| {
            const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
            if (std.ascii.eqlIgnoreCase(line[0..colon], name)) return std.mem.trim(u8, line[colon + 1 ..], " ");
        }
        return null;
    }

    fn onData(ctx: *anyopaque, tcp: *World.Tcp) void {
        const self: *Client = @ptrCast(@alignCast(ctx));
        const w = self.world;
        if (self.tcp != tcp or !self.busy) return;
        // Read at once, as a real client does, so that the sender can go on.
        self.inbox.appendSlice(gpa, tcp.received()) catch @panic("OOM");
        tcp.consume(tcp.received().len);
        const text = self.inbox.items;
        const end = std.mem.indexOf(u8, text, "\r\n\r\n") orelse return;
        const head = text[0..end];
        const c = self.current();
        if (!std.mem.startsWith(u8, head, "HTTP/1.1 ")) w.fail("api-bad-http", "{s} {s}: {s}", .{ c.method, c.path, head });
        const status = std.fmt.parseInt(u16, head[9..12], 10) catch w.fail("api-bad-http", "{s}", .{head});
        const length = std.fmt.parseInt(usize, header(head, "Content-Length") orelse
            w.fail("api-bad-http", "{s} {s}: no Content-Length: {s}", .{ c.method, c.path, head }), 10) catch w.fail("api-bad-http", "{s}", .{head});
        if (header(head, @import("hostile.zig").injected) != null) w.fail("injected-header", "{s} {s}: {s}", .{ c.method, c.path, head });
        if (text.len < end + 4 + length) return;
        const body = gpa.dupe(u8, text[end + 4 ..][0..length]) catch @panic("OOM");
        defer gpa.free(body);
        const content_type = header(head, "Content-Type") orelse "";
        const json = std.mem.startsWith(u8, content_type, "application/json");
        const closing = if (header(head, "Connection")) |v| std.ascii.eqlIgnoreCase(v, "close") else false;
        if (c.path.ptr == login.path.ptr) {
            const cookie = header(head, "Set-Cookie") orelse w.fail("api-login-failed", "{s}: {s}", .{ head, body });
            const from = "SID=".len;
            const until = std.mem.indexOfScalar(u8, cookie, ';') orelse cookie.len;
            self.sid = gpa.dupe(u8, cookie[from..until]) catch @panic("OOM");
            self.inbox.clearRetainingCapacity();
            if (closing) self.hangUp();
            self.busy = false;
            return self.next();
        }
        self.inbox.clearRetainingCapacity();
        if (closing or w.chance(10)) self.hangUp();
        if (json) {
            const parsed = std.json.parseFromSlice(std.json.Value, gpa, body, .{}) catch |err|
                w.fail("api-bad-json", "{s} {s}: {s}: {s}", .{ c.method, c.path, @errorName(err), body });
            defer parsed.deinit();
            self.checkNames(c, parsed.value);
        }
        if (status == 500) w.fail("api-internal-error", "{s} {s}: {s}", .{ c.method, c.path, body });
        w.count(if (status < 300) .api_ok else .api_rejected);
        if (status >= 300) w.log("{s}: {s} {s} -> {d} {s}", .{ self.daemon.host.name, c.method, c.path, status, body });
        _ = self.queue.orderedRemove(0);
        self.busy = false;
        if (c.done) |done| done(self, c, status, body);
        self.next();
    }

    fn hangUp(self: *Client) void {
        self.tcp.?.close();
        self.tcp = null;
    }

    /// A client shows names and paths as text.
    fn checkNames(self: *Client, c: Call, value: std.json.Value) void {
        switch (value) {
            .array => |a| for (a.items) |v| self.checkNames(c, v),
            .object => |o| {
                var it = o.iterator();
                while (it.next()) |e| {
                    const k = e.key_ptr.*;
                    for ([_][]const u8{ "name", "save_path", "content_path", "state", "tracker" }) |text| {
                        if (std.mem.eql(u8, k, text) and e.value_ptr.* != .string)
                            self.world.fail("api-name-not-text", "{s} {s}: \"{s}\" is a JSON {s}", .{ c.method, c.path, k, @tagName(e.value_ptr.*) });
                    }
                    self.checkNames(c, e.value_ptr.*);
                }
            },
            else => {},
        }
    }
};
