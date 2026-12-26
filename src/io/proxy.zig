const std = @import("std");
const net = @import("net_compat");
const posix = @import("posix_compat");
const io = @import("io_interface.zig");

pub const Mode = enum { socks5, http, https };

pub const Proxy = struct {
    mode: Mode,
    endpoint: net.Address,
    username: ?[]const u8 = null,
    password: ?[]const u8 = null,
    tls_identity: ?[]const u8 = null,
    trust: ?@import("tls.zig").TrustStore = null,

    pub fn init(url: []const u8, username: ?[]const u8, password: ?[]const u8) !Proxy {
        const separator = std.mem.indexOf(u8, url, "://") orelse return error.InvalidProxyUrl;
        const scheme = url[0..separator];
        const mode: Mode = if (std.mem.eql(u8, scheme, "socks5") or std.mem.eql(u8, scheme, "socks5h"))
            .socks5
        else if (std.mem.eql(u8, scheme, "http"))
            .http
        else if (std.mem.eql(u8, scheme, "https"))
            .https
        else
            return error.UnsupportedProxyScheme;
        const authority = url[separator + 3 ..];
        const endpoint = net.Address.parseIpAndPort(authority) catch return error.InvalidProxyEndpoint;
        if (endpoint.getPort() == 0 or is_unspecified(endpoint)) return error.InvalidProxyEndpoint;
        if (username) |user| {
            const pass = password orelse return error.InvalidProxyCredentials;
            if (user.len == 0 or user.len > 255 or pass.len == 0 or pass.len > 255) return error.InvalidProxyCredentials;
            if (mode != .socks5 and std.mem.indexOfScalar(u8, user, ':') != null) return error.InvalidProxyCredentials;
        } else if (password != null) return error.InvalidProxyCredentials;
        const tls_identity = if (mode != .https)
            null
        else if (authority[0] == '[')
            authority[1..std.mem.indexOfScalar(u8, authority, ']').?]
        else
            authority[0..std.mem.indexOfScalar(u8, authority, ':').?];
        return .{ .mode = mode, .endpoint = endpoint, .username = username, .password = password, .tls_identity = tls_identity };
    }
};

pub fn is_unspecified(address: net.Address) bool {
    return switch (address.any.family) {
        posix.AF.INET => address.in.sa.addr == 0,
        posix.AF.INET6 => std.mem.allEqual(u8, &address.in6.sa.addr, 0),
        else => false,
    };
}

pub const Destination = union(enum) {
    ip: net.Address,
    name: struct { host: []const u8, port: u16 },

    pub fn from_host(host: []const u8, port: u16) !Destination {
        if (net.Address.parseIp(host, port)) |address| return .{ .ip = address } else |_| {}
        if (host.len == 0 or host.len > 255) return error.InvalidProxyDestination;
        for (host) |char| {
            if (!std.ascii.isAlphanumeric(char) and char != '-' and char != '_' and char != '.') return error.InvalidProxyDestination;
        }
        return .{ .name = .{ .host = host, .port = port } };
    }

    pub fn get_port(self: Destination) u16 {
        return switch (self) {
            .ip => |ip| ip.getPort(),
            .name => |name| name.port,
        };
    }
};

pub const max_udp_header = 3 + 1 + 1 + 255 + 2;
pub const max_ip_udp_header = 3 + 1 + 16 + 2;

pub fn udp_header(buf: []u8, destination: Destination) !usize {
    buf[0..3].* = .{ 0, 0, 0 };
    return 3 + try write_address(buf[3..], destination);
}

pub const Datagram = struct {
    source: Destination,
    data: []const u8,
};

pub fn unwrap_datagram(packet: []const u8) !Datagram {
    if (packet.len < 4 or !std.mem.allEqual(u8, packet[0..3], 0)) return error.InvalidProxyDatagram;
    const address, const len = try read_address(packet[3..]);
    return .{ .source = address, .data = packet[3 + len ..] };
}

fn write_address(buf: []u8, destination: Destination) !usize {
    const end: usize = switch (destination) {
        .ip => |address| switch (address.any.family) {
            posix.AF.INET => blk: {
                buf[0] = 1;
                buf[1..5].* = @bitCast(address.in.sa.addr);
                break :blk 5;
            },
            posix.AF.INET6 => blk: {
                buf[0] = 4;
                buf[1..17].* = address.in6.sa.addr;
                break :blk 17;
            },
            else => return error.InvalidProxyDestination,
        },
        .name => |name| blk: {
            if (name.host.len == 0 or name.host.len > 255) return error.InvalidProxyDestination;
            buf[0] = 3;
            buf[1] = @intCast(name.host.len);
            @memcpy(buf[2..][0..name.host.len], name.host);
            break :blk 2 + name.host.len;
        },
    };
    std.mem.writeInt(u16, buf[end..][0..2], destination.get_port(), .big);
    return end + 2;
}

fn read_address(buf: []const u8) !struct { Destination, usize } {
    if (buf.len < 2) return error.InvalidProxyAddress;
    const end: usize = switch (buf[0]) {
        1 => 5,
        4 => 17,
        3 => 2 + @as(usize, buf[1]),
        else => return error.InvalidProxyAddress,
    };
    if (buf.len < end + 2) return error.InvalidProxyAddress;
    const port = std.mem.readInt(u16, buf[end..][0..2], .big);
    return .{ switch (buf[0]) {
        1 => .{ .ip = net.Address.initIp4(buf[1..5].*, port) },
        4 => .{ .ip = net.Address.initIp6(buf[1..17].*, port, 0, 0) },
        3 => if (buf[1] != 0) .{ .name = .{ .host = buf[2..end], .port = port } } else return error.InvalidProxyAddress,
        else => unreachable,
    }, end + 2 };
}

pub const Command = enum(u8) { connect = 1, udp_associate = 3 };

/// The owner supplies the same completion it uses to connect. All reads are
/// bounded by the current reply, so application bytes stay on the socket.
pub const Handshake = struct {
    stage: enum {
        connecting,
        send_methods,
        read_method,
        send_auth,
        read_auth,
        send_command,
        read_reply,
        read_domain_length,
        read_address,
        send_http,
        read_http,
    } = .connecting,
    offset: usize = 0,
    end: usize = 0,
    buf: [1536]u8 = undefined,

    pub const Outcome = union(enum) { pending, connected, relay: net.Address };

    pub fn advance(
        self: *Handshake,
        backend: anytype,
        proxy: Proxy,
        fd: posix.fd_t,
        command: Command,
        destination: Destination,
        completion: *io.Completion,
        userdata: ?*anyopaque,
        callback: io.Callback,
        result: io.Result,
    ) !Outcome {
        if (self.stage == .connecting) {
            try result.connect;
            if (proxy.mode != .socks5) {
                if (command != .connect) return error.ProxyUdpUnsupported;
                try self.start_http(destination, proxy);
            } else {
                self.buf[0..3].* = .{ 5, 1, if (proxy.username != null) 2 else 0 };
                self.prepare(.send_methods, 3);
            }
        } else {
            const count = switch (result) {
                .send => |sent| try sent,
                .recv => |received| try received,
                else => return error.InvalidProxyCompletion,
            };
            if (count == 0 or count > self.end - self.offset) return error.ProxyConnectionClosed;
            self.offset += count;
            if (self.offset == self.end) switch (self.stage) {
                .connecting => unreachable,
                .send_methods => self.prepare(.read_method, 2),
                .read_method => {
                    if (self.buf[0] != 5) return error.InvalidProxyReply;
                    if (proxy.username) |user| {
                        if (self.buf[1] != 2) return error.ProxyAuthenticationRejected;
                        const pass = proxy.password.?;
                        self.buf[0..2].* = .{ 1, @intCast(user.len) };
                        @memcpy(self.buf[2..][0..user.len], user);
                        self.buf[2 + user.len] = @intCast(pass.len);
                        @memcpy(self.buf[3 + user.len ..][0..pass.len], pass);
                        self.prepare(.send_auth, 3 + user.len + pass.len);
                    } else {
                        if (self.buf[1] != 0) return error.ProxyAuthenticationRejected;
                        try self.start_command(command, destination);
                    }
                },
                .send_auth => self.prepare(.read_auth, 2),
                .read_auth => {
                    if (self.buf[0] != 1 or self.buf[1] != 0) return error.ProxyAuthenticationRejected;
                    try self.start_command(command, destination);
                },
                .send_command => self.prepare(.read_reply, 4),
                .read_reply => {
                    if (self.buf[0] != 5 or self.buf[2] != 0) return error.InvalidProxyReply;
                    switch (self.buf[1]) {
                        0 => {},
                        7 => return error.ProxyCommandUnsupported,
                        else => return error.ProxyRequestRejected,
                    }
                    switch (self.buf[3]) {
                        1 => self.extend(.read_address, 6),
                        4 => self.extend(.read_address, 18),
                        3 => self.extend(.read_domain_length, 1),
                        else => return error.InvalidProxyReply,
                    }
                },
                .read_domain_length => self.extend(.read_address, @as(usize, self.buf[4]) + 2),
                .read_address => {
                    const address, _ = try read_address(self.buf[3..self.end]);
                    if (command == .connect) return .connected;
                    if (address != .ip or address.ip.getPort() == 0) return error.InvalidProxyRelay;
                    var relay = address.ip;
                    if (is_unspecified(relay)) {
                        relay = proxy.endpoint;
                        relay.setPort(address.ip.getPort());
                    }
                    return .{ .relay = relay };
                },
                .send_http => self.prepare(.read_http, 1),
                .read_http => {
                    if (std.mem.endsWith(u8, self.buf[0..self.offset], "\r\n\r\n")) {
                        const line_end = std.mem.indexOf(u8, self.buf[0..self.offset], "\r\n").?;
                        var fields = std.mem.splitScalar(u8, self.buf[0..line_end], ' ');
                        const version = fields.next().?;
                        if (!std.mem.eql(u8, version, "HTTP/1.0") and !std.mem.eql(u8, version, "HTTP/1.1")) return error.InvalidProxyReply;
                        const code = fields.next() orelse return error.InvalidProxyReply;
                        if (code.len != 3 or !std.ascii.isDigit(code[1]) or !std.ascii.isDigit(code[2])) return error.InvalidProxyReply;
                        if (std.mem.eql(u8, code, "407")) return error.ProxyAuthenticationRejected;
                        if (code[0] != '2') return error.ProxyRequestRejected;
                        return .connected;
                    }
                    if (self.end == self.buf.len) return error.ProxyReplyTooLong;
                    self.end += 1;
                },
            };
        }
        const pending = self.buf[self.offset..self.end];
        switch (self.stage) {
            .send_methods, .send_auth, .send_command, .send_http => try backend.send(.{ .fd = fd, .buf = pending }, completion, userdata, callback),
            else => try backend.recv(.{ .fd = fd, .buf = pending }, completion, userdata, callback),
        }
        return .pending;
    }

    fn prepare(self: *Handshake, stage: @FieldType(Handshake, "stage"), end: usize) void {
        self.offset = 0;
        self.stage = stage;
        self.end = end;
    }

    fn extend(self: *Handshake, stage: @FieldType(Handshake, "stage"), extra: usize) void {
        self.stage = stage;
        self.end += extra;
    }

    fn start_command(self: *Handshake, command: Command, destination: Destination) !void {
        self.buf[0..3].* = .{ 5, @backingInt(command), 0 };
        const address_len = try write_address(self.buf[3..], destination);
        self.prepare(.send_command, 3 + address_len);
    }

    fn start_http(self: *Handshake, destination: Destination, proxy: Proxy) !void {
        var authority_buf: [262]u8 = undefined;
        const authority = switch (destination) {
            .ip => |ip| try std.fmt.bufPrint(&authority_buf, "{f}", .{ip}),
            .name => |name| try std.fmt.bufPrint(&authority_buf, "{s}:{d}", .{ name.host, name.port }),
        };
        var writer = std.Io.Writer.fixed(&self.buf);
        try writer.print("CONNECT {s} HTTP/1.1\r\nHost: {s}\r\n", .{ authority, authority });
        if (proxy.username) |user| {
            var credentials: [511]u8 = undefined;
            const plain = try std.fmt.bufPrint(&credentials, "{s}:{s}", .{ user, proxy.password.? });
            var encoded: [684]u8 = undefined;
            const token = std.base64.standard.Encoder.encode(&encoded, plain);
            try writer.print("Proxy-Authorization: Basic {s}\r\n", .{token});
        }
        try writer.writeAll("\r\n");
        self.prepare(.send_http, writer.end);
    }
};
