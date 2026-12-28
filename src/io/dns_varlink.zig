//! One bounded, NUL-terminated ResolveHostname call per Unix connection.
//! The parent resolver owns the deadline, cancellation and c-ares fallback.
const std = @import("std");
const net = @import("net_compat");
const posix = @import("posix_compat");
const ifc = @import("io_interface.zig");
const bound_socket = @import("bound_socket.zig");

pub const endpoint = net.Address.initUnix("/run/systemd/resolve/io.systemd.Resolve") catch unreachable;
pub const method = "io.systemd.Resolve.ResolveHostname";
pub const Answer = union(enum) {
    resolved: net.Address,
    nx_domain,
    failed: anyerror,
    unavailable,
};

pub fn writeRequest(buf: []u8, host: []const u8, index: ?u32) ![]const u8 {
    if (!std.unicode.utf8ValidateSlice(host)) return error.InvalidDnsHostname;
    var writer = std.Io.Writer.fixed(buf);
    try std.json.Stringify.value(.{
        .method = method,
        .parameters = .{ .name = host, .ifindex = index },
    }, .{ .emit_null_optional_fields = false }, &writer);
    try writer.writeByte(0);
    return writer.buffered();
}

const Reply = struct {
    @"error": ?[]const u8 = null,
    continues: bool = false,
    parameters: ?struct {
        rcode: ?u16 = null,
        addresses: []const struct {
            ifindex: ?u31 = null,
            family: u16,
            // u8 slices also accept JSON strings. Require an array of numbers.
            address: []const u16,
        } = &.{},
    } = null,
};

/// A reply from resolved is authoritative for this lookup. Never turn
/// NXDOMAIN, policy refusals, or invalid responses into a second DNS query.
pub fn parseReply(a: std.mem.Allocator, bytes: []const u8, port: u16, requested: ?u32) !Answer {
    const parsed = try std.json.parseFromSlice(Reply, a, bytes, .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    const reply = parsed.value;
    if (reply.continues) return error.InvalidVarlinkReply;
    if (reply.@"error") |name| {
        if (std.mem.eql(u8, name, "org.varlink.service.InterfaceNotFound") or
            std.mem.eql(u8, name, "org.varlink.service.MethodNotFound") or
            std.mem.eql(u8, name, "org.varlink.service.MethodNotImplemented")) return .unavailable;
        if (std.mem.eql(u8, name, "io.systemd.Resolve.NoSuchResourceRecord")) return .nx_domain;
        if (std.mem.eql(u8, name, "io.systemd.Resolve.DNSError") and
            reply.parameters != null and reply.parameters.?.rcode == 3) return .nx_domain;
        return .{ .failed = error.DnsResolutionFailed };
    }
    const params = reply.parameters orelse return error.InvalidVarlinkReply;
    for (params.addresses) |entry| {
        const index = entry.ifindex orelse 0;
        if (requested) |want| if (index != 0 and index != want) continue;
        // systemd runs on Linux, so its Varlink family values are Linux AF constants.
        // Keep that wire representation independent of the host sockaddr ABI.
        const len: usize = switch (entry.family) {
            2 => 4,
            10 => 16,
            else => continue,
        };
        if (entry.address.len != len) return error.InvalidVarlinkReply;
        var ip: [16]u8 = undefined;
        for (entry.address, 0..) |byte, i| ip[i] = std.math.cast(u8, byte) orelse return error.InvalidVarlinkReply;
        if (len == 4) return .{ .resolved = .initIp4(ip[0..4].*, port) };
        const link_local = ip[0] == 0xfe and ip[1] & 0xc0 == 0x80;
        const scope = if (index != 0) index else requested orelse 0;
        if (link_local and scope == 0) continue;
        return .{ .resolved = .initIp6(ip, port, 0, if (link_local) scope else 0) };
    }
    return .{ .failed = error.DnsResolutionFailed };
}

pub const Request = struct {
    const Phase = enum { open_link, read_link, close_link, socket, connect, send, recv };

    phase: Phase,
    fd: posix.fd_t = -1,
    index: ?u32 = null,
    link_value: [32]u8 = undefined,
    link_value_len: usize = 0,
    buf: [16 * 1024]u8 = undefined,
    offset: usize = 0,
    len: usize = 0,
    completion: ifc.Completion = .{},
    pending: bool = false,
    result: ?ifc.Result = null,
    context: *anyopaque,
    wake: *const fn (*anyopaque) void,

    pub fn init(self: *Request, device: ?[]const u8, context: *anyopaque, wake: *const fn (*anyopaque) void) !void {
        self.* = .{ .phase = .socket, .context = context, .wake = wake };
        if (device) |name| {
            // Never convert an unknown device into an unscoped lookup.
            if (name.len == 0 or name.len >= 16 or std.mem.indexOfAny(u8, name, "/\x00") != null or
                std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return error.InvalidBindDevice;
            const path = try std.fmt.bufPrint(&self.buf, "/sys/class/net/{s}/", .{name});
            self.len = path.len;
            self.phase = .open_link;
        }
    }

    fn done(ud: ?*anyopaque, _: *ifc.Completion, result: ifc.Result) ifc.CallbackAction {
        const self: *Request = @ptrCast(@alignCast(ud.?));
        self.pending = false;
        self.result = result;
        self.wake(self.context);
        return .disarm;
    }

    fn close(self: *Request, io: anytype) void {
        if (self.fd < 0) return;
        const fd = self.fd;
        self.fd = -1;
        io.closeSocket(fd);
    }

    /// Only a completed operation can release this object. A close can
    /// complete a pending socket operation inline on a readiness backend.
    pub fn poll(self: *Request, io: anytype, a: std.mem.Allocator, addr: net.Address, host: []const u8, port: u16, cancel: bool) ?Answer {
        if (cancel and self.pending and (self.phase == .connect or self.phase == .send or self.phase == .recv))
            self.close(io);
        while (!self.pending) {
            if (self.result) |res| {
                self.result = null;
                const answer = self.consume(a, host, port, res) catch |err| self.failure(err);
                if (answer) |value| {
                    self.close(io);
                    return value;
                }
            }
            if (cancel and self.phase == .read_link) self.phase = .close_link;
            if (cancel and self.phase != .close_link) {
                self.close(io);
                return .{ .failed = error.OperationCanceled };
            }
            self.pending = true;
            self.submit(io, addr) catch |err| {
                self.pending = false;
                self.close(io);
                return .{ .failed = err };
            };
        }
        return null;
    }

    fn submit(self: *Request, io: anytype, addr: net.Address) !void {
        const c = &self.completion;
        switch (self.phase) {
            .open_link => {
                const field: [:0]const u8 = if (self.index == null) "ifindex" else "operstate";
                @memcpy(self.buf[self.len..][0 .. field.len + 1], field[0 .. field.len + 1]);
                try io.openat(.{ .dir_fd = posix.AT.FDCWD, .path = self.buf[0 .. self.len + field.len :0], .flags = .{ .CLOEXEC = true, .NONBLOCK = true } }, c, self, done);
            },
            .read_link => try io.read(.{ .fd = self.fd, .buf = &self.link_value, .offset = 0 }, c, self, done),
            .close_link => try io.close(.{ .fd = self.fd }, c, self, done),
            .socket => try bound_socket.openUnix(io, .stream, c, self, done),
            .connect => try io.connect(.{ .fd = self.fd, .addr = addr }, c, self, done),
            .send => try io.send(.{ .fd = self.fd, .buf = self.buf[self.offset..self.len], .flags = posix.MSG.NOSIGNAL }, c, self, done),
            .recv => try io.recv(.{ .fd = self.fd, .buf = self.buf[self.offset..] }, c, self, done),
        }
    }

    fn consume(self: *Request, a: std.mem.Allocator, host: []const u8, port: u16, result: ifc.Result) !?Answer {
        switch (self.phase) {
            .open_link => {
                self.fd = try result.openat;
                self.phase = .read_link;
            },
            .read_link => {
                self.link_value_len = result.read catch 0;
                self.phase = .close_link;
            },
            .close_link => {
                self.fd = -1;
                try result.close;
                const text = std.mem.cutSuffix(u8, self.link_value[0..self.link_value_len], "\n") orelse return .unavailable;
                if (self.index == null) {
                    const index = std.fmt.parseInt(u31, text, 10) catch return .unavailable;
                    if (index == 0) return .unavailable;
                    self.index = index;
                    self.phase = .open_link;
                    return null;
                }
                // An administratively down link still has an index. Do not
                // delegate its names to a local proxy. TUN and lo may report
                // "unknown" even when usable. Keep the index on every request
                // in case the link goes away after this check.
                if (!std.mem.eql(u8, text, "up") and !std.mem.eql(u8, text, "unknown"))
                    return .{ .failed = error.BindDeviceUnavailable };
                self.phase = .socket;
            },
            .socket => {
                self.fd = try result.socket;
                self.len = (try writeRequest(&self.buf, host, self.index)).len;
                self.phase = .connect;
            },
            .connect => {
                try result.connect;
                self.phase = .send;
            },
            .send => {
                const sent = try result.send;
                if (sent == 0) return .unavailable;
                self.offset += sent;
                if (self.offset == self.len) {
                    self.offset = 0;
                    self.phase = .recv;
                }
            },
            .recv => {
                const n = try result.recv;
                if (n == 0) return if (self.offset == 0) .unavailable else error.InvalidVarlinkReply;
                const chunk = self.buf[self.offset..][0..n];
                self.offset += n;
                if (std.mem.indexOfScalar(u8, chunk, 0)) |end| {
                    if (end != n - 1) return error.InvalidVarlinkReply;
                    return try parseReply(a, self.buf[0 .. self.offset - 1], port, self.index);
                }
                if (self.offset == self.buf.len) return error.VarlinkReplyTooLong;
            },
        }
        return null;
    }

    fn failure(self: *Request, err: anyerror) Answer {
        if (self.phase == .open_link or (self.phase == .socket and err == error.AddressFamilyNotSupported)) return .unavailable;
        if (self.phase == .connect or self.phase == .send or (self.phase == .recv and self.offset == 0)) {
            switch (err) {
                error.FileNotFound,
                error.NotDir,
                error.ConnectionRefused,
                error.ConnectionResetByPeer,
                error.BrokenPipe,
                error.SocketNotConnected,
                error.ConnectionAborted,
                error.AddressFamilyNotSupported,
                => return .unavailable,
                else => {},
            }
        }
        return .{ .failed = err };
    }
};

test "c-ares Varlink checks link state even when a down device still has an index" {
    const Sink = struct {
        fn wake(_: *anyopaque) void {}
    };
    for ([_][]const u8{ "up\n", "unknown\n", "down\n", "lowerlayerdown\n", "dormant\n" }, 0..) |value, i| {
        var request: Request = undefined;
        try request.init("vpn0", &request, Sink.wake);
        for ([_][]const u8{ "42\n", value }, 0..) |contents, n| {
            request.phase = .read_link;
            @memcpy(request.link_value[0..contents.len], contents);
            try std.testing.expect(try request.consume(std.testing.allocator, "host", 80, .{ .read = contents.len }) == null);
            const result = try request.consume(std.testing.allocator, "host", 80, .{ .close = {} });
            try std.testing.expectEqual(42, request.index.?);
            if (n == 0) {
                try std.testing.expectEqual(.open_link, request.phase);
            } else if (i < 2) {
                try std.testing.expect(result == null and request.phase == .socket);
            } else {
                try std.testing.expect(result != null and result.? == .failed);
            }
        }
    }
}

test "c-ares fallback distinguishes an absent Varlink method from a resolver refusal" {
    const a = std.testing.allocator;
    const missing = try parseReply(a,
        \\{"error":"org.varlink.service.MethodNotFound","parameters":{"method":"ResolveHostname"}}
    , 80, null);
    try std.testing.expect(missing == .unavailable);
    const unknown = try parseReply(a,
        \\{"error":"io.systemd.Resolve.DNSError","parameters":{"rcode":3}}
    , 80, null);
    try std.testing.expect(unknown == .nx_domain);
    for ([_][]const u8{
        \\{"error":"io.systemd.Resolve.DNSError","parameters":{"rcode":2}}
        ,
        \\{"error":"io.systemd.Resolve.NoNameServers"}
        ,
        \\{"error":"io.systemd.Resolve.DNSSECValidationFailed"}
        ,
        \\{"error":"io.systemd.Resolve.QueryTimedOut"}
        ,
    }) |bytes| {
        const reply = try parseReply(a, bytes, 80, null);
        try std.testing.expect(reply == .failed);
    }
}

test "c-ares Varlink rejects malformed frames and picks the requested interface" {
    const a = std.testing.allocator;
    const packet =
        \\{"parameters":{"addresses":[{"ifindex":5,"family":2,"address":[192,0,2,4]},
        \\{"ifindex":7,"family":10,"address":[254,128,0,0,0,0,0,0,0,0,0,0,0,0,0,2]}],"flags":1}}
    ;
    const reply = try parseReply(a, packet, 443, 7);
    const scoped = net.Address.initIp6([_]u8{ 254, 128 } ++ @as([13]u8, @splat(0)) ++ [_]u8{2}, 443, 0, 7);
    try std.testing.expect(reply == .resolved and reply.resolved.eql(scoped));
    try std.testing.expect((try parseReply(a, packet, 80, 4)) == .failed);
    try std.testing.expectError(error.InvalidVarlinkReply, parseReply(a,
        \\{"parameters":{"addresses":[{"family":2,"address":[1,2,3,256]}]}}
    , 53, null));
    try std.testing.expectError(error.InvalidVarlinkReply, parseReply(a,
        \\{"parameters":{"addresses":[{"family":10,"address":[1,2,3,4]}]}}
    , 53, null));
    try std.testing.expectError(error.InvalidVarlinkReply, parseReply(a,
        \\{"continues":true,"parameters":{}}
    , 53, null));
}

test "c-ares Varlink handles short stream completions and never downgrades partial replies" {
    const SimIO = @import("sim_io.zig").SimIO;
    const Sink = struct {
        fn wake(_: *anyopaque) void {}
    };
    for ([_][]const u8{
        "{\"parameters\":{\"addresses\":[{\"family\":2,\"address\":[192,0,2,7]}]}}\x00",
        "{\"parameters\":",
        "",
    }, 0..) |bytes, i| {
        var io = try SimIO.init(std.testing.allocator, .{
            .seed = i,
            .hostility = .{ .inline_callback = 1, .short_stream = 1, .orderly_close = 1 },
        });
        defer io.deinit();
        const pair = try io.createSocketpair();
        try io.enqueueSocketResult(pair[0]);
        var request: Request = undefined;
        try request.init(null, &io, Sink.wake);
        var sent = false;
        const response = for (0..256) |_| {
            if (request.poll(&io, std.testing.allocator, endpoint, "lookup.test", 443, false)) |result| break result;
            if (!sent and request.phase == .recv) {
                try io.pushSocketRecvBytes(pair[0], bytes);
                io.closeSocket(pair[1]);
                sent = true;
            }
            try io.tick(0);
        } else return error.IncompleteLookup;
        try std.testing.expect(sent);
        switch (i) {
            0 => try std.testing.expect(response == .resolved and response.resolved.eql(.initIp4(.{ 192, 0, 2, 7 }, 443))),
            1 => try std.testing.expect(response == .failed),
            2 => try std.testing.expect(response == .unavailable),
            else => unreachable,
        }
    }
}
