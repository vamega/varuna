//! Compatibility surface for the parts of Zig 0.15's `std.net` that Varuna
//! still uses internally while the project moves to Zig 0.16.
//!
//! This is intentionally narrow. Runtime networking in the daemon continues to
//! flow through Varuna's own `src/io/` interfaces; this module preserves the
//! old address value shape and a few blocking helper APIs used by tests,
//! automation, and the DNS worker path.

const builtin = @import("builtin");
const std = @import("std");
const mem = std.mem;
const posix = std.posix;
const linux = std.os.linux;

pub const has_unix_sockets = switch (builtin.os.tag) {
    .windows => builtin.os.version_range.windows.isAtLeast(.win10_rs4) orelse false,
    .wasi => false,
    else => true,
};

pub const IPParseError = error{
    Overflow,
    InvalidEnd,
    InvalidCharacter,
    Incomplete,
};

pub const IPv4ParseError = IPParseError || error{NonCanonical};
pub const IPv6ParseError = IPParseError || error{InvalidIpv4Mapping};
pub const IPv6ResolveError = IPv6ParseError || error{NameTooLong};

pub const Address = extern union {
    any: posix.sockaddr,
    in: Ip4Address,
    in6: Ip6Address,
    un: if (has_unix_sockets) posix.sockaddr.un else void,

    pub fn parseIpAndPort(str: []const u8) error{ InvalidAddress, InvalidPort }!Address {
        if (str.len == 0) return error.InvalidAddress;
        if (str[0] == '[') {
            const addr_end = mem.indexOfScalar(u8, str, ']') orelse return error.InvalidAddress;
            const addr_str = str[1..addr_end];
            const port: u16 = p: {
                if (addr_end == str.len - 1) break :p 0;
                if (str[addr_end + 1] != ':') return error.InvalidAddress;
                break :p parsePort(str[addr_end + 2 ..]) orelse return error.InvalidPort;
            };
            return parseIp6(addr_str, port) catch error.InvalidAddress;
        }

        if (mem.indexOfScalar(u8, str, ':')) |idx| {
            const port = parsePort(str[idx + 1 ..]);
            const addr = parseIp4(str[0..idx], port orelse 0) catch return error.InvalidAddress;
            if (port == null) return error.InvalidPort;
            return addr;
        }

        return parseIp4(str, 0) catch error.InvalidAddress;
    }

    fn parsePort(str: []const u8) ?u16 {
        if (str.len == 0) return null;
        var p: u16 = 0;
        for (str) |c| switch (c) {
            '0'...'9' => {
                const shifted = std.math.mul(u16, p, 10) catch return null;
                p = std.math.add(u16, shifted, c - '0') catch return null;
            },
            else => return null,
        };
        return if (p == 0) null else p;
    }

    pub fn parseIp(name: []const u8, port: u16) !Address {
        if (parseIp4(name, port)) |ip4| return ip4 else |err| switch (err) {
            error.Overflow,
            error.InvalidEnd,
            error.InvalidCharacter,
            error.Incomplete,
            error.NonCanonical,
            => {},
        }

        if (parseIp6(name, port)) |ip6| return ip6 else |err| switch (err) {
            error.Overflow,
            error.InvalidEnd,
            error.InvalidCharacter,
            error.Incomplete,
            error.InvalidIpv4Mapping,
            => {},
        }

        return error.InvalidIPAddressFormat;
    }

    pub fn resolveIp(name: []const u8, port: u16) !Address {
        return parseIp(name, port);
    }

    pub fn parseExpectingFamily(name: []const u8, family: posix.sa_family_t, port: u16) !Address {
        switch (family) {
            posix.AF.INET => return parseIp4(name, port),
            posix.AF.INET6 => return parseIp6(name, port),
            posix.AF.UNSPEC => return parseIp(name, port),
            else => unreachable,
        }
    }

    pub fn parseIp6(buf: []const u8, port: u16) IPv6ParseError!Address {
        return .{ .in6 = try Ip6Address.parse(buf, port) };
    }

    pub fn resolveIp6(buf: []const u8, port: u16) IPv6ResolveError!Address {
        return .{ .in6 = try Ip6Address.resolve(buf, port) };
    }

    pub fn parseIp4(buf: []const u8, port: u16) IPv4ParseError!Address {
        return .{ .in = try Ip4Address.parse(buf, port) };
    }

    pub fn initIp4(addr: [4]u8, port: u16) Address {
        return .{ .in = Ip4Address.init(addr, port) };
    }

    pub fn initIp6(addr: [16]u8, port: u16, flowinfo: u32, scope_id: u32) Address {
        return .{ .in6 = Ip6Address.init(addr, port, flowinfo, scope_id) };
    }

    pub fn initUnix(path: []const u8) !Address {
        var sock_addr = posix.sockaddr.un{
            .family = posix.AF.UNIX,
            .path = undefined,
        };
        if (path.len + 1 > sock_addr.path.len) return error.NameTooLong;

        @memset(&sock_addr.path, 0);
        @memcpy(sock_addr.path[0..path.len], path);
        return .{ .un = sock_addr };
    }

    pub fn getPort(self: Address) u16 {
        return switch (self.any.family) {
            posix.AF.INET => self.in.getPort(),
            posix.AF.INET6 => self.in6.getPort(),
            else => unreachable,
        };
    }

    pub fn setPort(self: *Address, port: u16) void {
        switch (self.any.family) {
            posix.AF.INET => self.in.setPort(port),
            posix.AF.INET6 => self.in6.setPort(port),
            else => unreachable,
        }
    }

    pub fn initPosix(addr: *align(4) const posix.sockaddr) Address {
        return switch (addr.family) {
            posix.AF.INET => .{ .in = .{ .sa = @as(*const posix.sockaddr.in, @ptrCast(addr)).* } },
            posix.AF.INET6 => .{ .in6 = .{ .sa = @as(*const posix.sockaddr.in6, @ptrCast(addr)).* } },
            else => unreachable,
        };
    }

    pub fn format(self: Address, w: *std.Io.Writer) std.Io.Writer.Error!void {
        switch (self.any.family) {
            posix.AF.INET => try self.in.format(w),
            posix.AF.INET6 => try self.in6.format(w),
            posix.AF.UNIX => {
                if (!has_unix_sockets) unreachable;
                try w.writeAll(mem.sliceTo(&self.un.path, 0));
            },
            else => unreachable,
        }
    }

    pub fn eql(a: Address, b: Address) bool {
        const a_bytes = @as([*]const u8, @ptrCast(&a.any))[0..a.getOsSockLen()];
        const b_bytes = @as([*]const u8, @ptrCast(&b.any))[0..b.getOsSockLen()];
        return mem.eql(u8, a_bytes, b_bytes);
    }

    pub fn getOsSockLen(self: Address) posix.socklen_t {
        return switch (self.any.family) {
            posix.AF.INET => self.in.getOsSockLen(),
            posix.AF.INET6 => self.in6.getOsSockLen(),
            posix.AF.UNIX => if (has_unix_sockets)
                @as(posix.socklen_t, @intCast(@sizeOf(posix.sockaddr.un)))
            else
                unreachable,
            else => unreachable,
        };
    }
};

pub const Ip4Address = extern struct {
    sa: posix.sockaddr.in,

    pub fn parse(buf: []const u8, port: u16) IPv4ParseError!Ip4Address {
        var result: Ip4Address = .{
            .sa = .{
                .port = mem.nativeToBig(u16, port),
                .addr = undefined,
            },
        };
        const out_ptr = mem.asBytes(&result.sa.addr);

        var x: u8 = 0;
        var index: u8 = 0;
        var saw_any_digits = false;
        var has_zero_prefix = false;
        for (buf) |c| {
            if (c == '.') {
                if (!saw_any_digits) return error.InvalidCharacter;
                if (index == 3) return error.InvalidEnd;
                out_ptr[index] = x;
                index += 1;
                x = 0;
                saw_any_digits = false;
                has_zero_prefix = false;
            } else if (c >= '0' and c <= '9') {
                if (c == '0' and !saw_any_digits) {
                    has_zero_prefix = true;
                } else if (has_zero_prefix) {
                    return error.NonCanonical;
                }
                saw_any_digits = true;
                x = try std.math.mul(u8, x, 10);
                x = try std.math.add(u8, x, c - '0');
            } else {
                return error.InvalidCharacter;
            }
        }
        if (index == 3 and saw_any_digits) {
            out_ptr[index] = x;
            return result;
        }

        return error.Incomplete;
    }

    pub fn init(addr: [4]u8, port: u16) Ip4Address {
        return .{
            .sa = .{
                .port = mem.nativeToBig(u16, port),
                .addr = @as(*align(1) const u32, @ptrCast(&addr)).*,
            },
        };
    }

    pub fn getPort(self: Ip4Address) u16 {
        return mem.bigToNative(u16, self.sa.port);
    }

    pub fn setPort(self: *Ip4Address, port: u16) void {
        self.sa.port = mem.nativeToBig(u16, port);
    }

    pub fn format(self: Ip4Address, w: *std.Io.Writer) std.Io.Writer.Error!void {
        const bytes: *const [4]u8 = @ptrCast(&self.sa.addr);
        try w.print("{d}.{d}.{d}.{d}:{d}", .{ bytes[0], bytes[1], bytes[2], bytes[3], self.getPort() });
    }

    pub fn getOsSockLen(self: Ip4Address) posix.socklen_t {
        _ = self;
        return @sizeOf(posix.sockaddr.in);
    }
};

pub const Ip6Address = extern struct {
    sa: posix.sockaddr.in6,

    pub fn parse(buf: []const u8, port: u16) IPv6ParseError!Ip6Address {
        const parsed = std.Io.net.Ip6Address.parse(buf, port) catch |err| switch (err) {
            error.ParseFailed => return error.InvalidCharacter,
            error.UnresolvedScope => return error.InvalidCharacter,
        };
        return fromStd(parsed);
    }

    pub fn resolve(buf: []const u8, port: u16) IPv6ResolveError!Ip6Address {
        return parse(buf, port);
    }

    pub fn init(addr: [16]u8, port: u16, flowinfo: u32, scope_id: u32) Ip6Address {
        return .{
            .sa = .{
                .addr = addr,
                .port = mem.nativeToBig(u16, port),
                .flowinfo = flowinfo,
                .scope_id = scope_id,
            },
        };
    }

    fn fromStd(addr: std.Io.net.Ip6Address) Ip6Address {
        return init(addr.bytes, addr.port, addr.flow, addr.interface.index);
    }

    pub fn getPort(self: Ip6Address) u16 {
        return mem.bigToNative(u16, self.sa.port);
    }

    pub fn setPort(self: *Ip6Address, port: u16) void {
        self.sa.port = mem.nativeToBig(u16, port);
    }

    pub fn format(self: Ip6Address, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try toStd(self).format(w);
    }

    pub fn toStd(self: Ip6Address) std.Io.net.Ip6Address {
        return .{
            .bytes = self.sa.addr,
            .port = self.getPort(),
            .flow = self.sa.flowinfo,
            .interface = .{ .index = self.sa.scope_id },
        };
    }

    pub fn getOsSockLen(self: Ip6Address) posix.socklen_t {
        _ = self;
        return @sizeOf(posix.sockaddr.in6);
    }
};

pub const AddressList = struct {
    arena: std.heap.ArenaAllocator,
    addrs: []Address,
    canon_name: ?[]u8,

    pub fn deinit(self: *AddressList) void {
        var arena = self.arena;
        arena.deinit();
    }
};

pub const GetAddressListError = error{
    TemporaryNameServerFailure,
    NameServerFailure,
    AddressFamilyNotSupported,
    UnknownHostName,
    ServiceUnavailable,
    HostLacksNetworkAddresses,
    InvalidCharacter,
    InvalidEnd,
    NonCanonical,
    Overflow,
    Incomplete,
    InvalidIpv4Mapping,
    InvalidIPAddressFormat,
    InterfaceNotFound,
    FileSystem,
    ResolveConfParseFailed,
    Unexpected,
} || std.mem.Allocator.Error;

pub fn getAddressList(gpa: std.mem.Allocator, name: []const u8, port: u16) GetAddressListError!*AddressList {
    if (Address.parseIp(name, port)) |addr| {
        var arena = std.heap.ArenaAllocator.init(gpa);
        errdefer arena.deinit();
        const allocator = arena.allocator();
        const result = try allocator.create(AddressList);
        const addrs = try allocator.alloc(Address, 1);
        addrs[0] = addr;
        result.* = .{ .arena = arena, .addrs = addrs, .canon_name = null };
        return result;
    } else |_| {}

    var arena = std.heap.ArenaAllocator.init(gpa);
    errdefer arena.deinit();
    const allocator = arena.allocator();

    var name_buf: [std.Io.net.HostName.max_len:0]u8 = undefined;
    if (name.len > name_buf.len - 1) return error.UnknownHostName;
    @memcpy(name_buf[0..name.len], name);
    name_buf[name.len] = 0;

    var port_buf: [8:0]u8 = undefined;
    const port_c = std.fmt.bufPrintSentinel(&port_buf, "{d}", .{port}, 0) catch unreachable;

    const hints: posix.addrinfo = .{
        .flags = .{ .NUMERICSERV = true },
        .family = posix.AF.UNSPEC,
        .socktype = posix.SOCK.STREAM,
        .protocol = posix.IPPROTO.TCP,
        .canonname = null,
        .addr = null,
        .addrlen = 0,
        .next = null,
    };

    var res: ?*posix.addrinfo = null;
    switch (posix.system.getaddrinfo(name_buf[0..name.len :0].ptr, port_c.ptr, &hints, &res)) {
        @as(posix.system.EAI, @fromBackingInt(@intCast(0))) => {},
        .ADDRFAMILY, .FAMILY => return error.AddressFamilyNotSupported,
        .AGAIN => return error.TemporaryNameServerFailure,
        .FAIL => return error.NameServerFailure,
        .MEMORY => return error.OutOfMemory,
        .NODATA, .NONAME => return error.UnknownHostName,
        else => return error.Unexpected,
    }
    defer if (res) |some| posix.system.freeaddrinfo(some);

    var addrs = std.ArrayList(Address).empty;
    var it = res;
    while (it) |info| : (it = info.next) {
        const ai_addr = info.addr orelse continue;
        switch (ai_addr.family) {
            posix.AF.INET, posix.AF.INET6 => try addrs.append(allocator, Address.initPosix(@alignCast(ai_addr))),
            else => {},
        }
    }
    if (addrs.items.len == 0) return error.HostLacksNetworkAddresses;

    const result = try allocator.create(AddressList);
    result.* = .{
        .arena = arena,
        .addrs = try addrs.toOwnedSlice(allocator),
        .canon_name = null,
    };
    return result;
}

pub const Stream = struct {
    handle: posix.fd_t,

    pub fn close(self: Stream) void {
        _ = linux.close(self.handle);
    }
};

pub const TcpConnectToHostError = GetAddressListError || error{
    AddressFamilyNotSupported,
    ConnectionRefused,
    HostUnreachable,
    NetworkUnreachable,
    AccessDenied,
    SystemResources,
    ProcessFdQuotaExceeded,
    SystemFdQuotaExceeded,
    Unexpected,
};

pub fn tcpConnectToHost(allocator: std.mem.Allocator, name: []const u8, port: u16) TcpConnectToHostError!Stream {
    const list = try getAddressList(allocator, name, port);
    defer list.deinit();

    var last_err: TcpConnectToHostError = error.ConnectionRefused;
    for (list.addrs) |addr| {
        return tcpConnectToAddress(addr) catch |err| {
            last_err = err;
            continue;
        };
    }
    return last_err;
}

pub fn tcpConnectToAddress(address: Address) TcpConnectToHostError!Stream {
    const rc = linux.socket(address.any.family, posix.SOCK.STREAM | posix.SOCK.CLOEXEC, posix.IPPROTO.TCP);
    switch (linux.errno(rc)) {
        .SUCCESS => {},
        .AFNOSUPPORT => return error.AddressFamilyNotSupported,
        .MFILE => return error.ProcessFdQuotaExceeded,
        .NFILE => return error.SystemFdQuotaExceeded,
        .NOBUFS, .NOMEM => return error.SystemResources,
        else => return error.Unexpected,
    }
    const fd: posix.fd_t = @intCast(rc);
    errdefer _ = linux.close(fd);

    const connect_rc = linux.connect(fd, &address.any, address.getOsSockLen());
    switch (linux.errno(connect_rc)) {
        .SUCCESS => return .{ .handle = fd },
        .ACCES, .PERM => return error.AccessDenied,
        .ADDRNOTAVAIL, .AFNOSUPPORT => return error.AddressFamilyNotSupported,
        .CONNREFUSED => return error.ConnectionRefused,
        .HOSTUNREACH => return error.HostUnreachable,
        .NETUNREACH => return error.NetworkUnreachable,
        .MFILE => return error.ProcessFdQuotaExceeded,
        .NFILE => return error.SystemFdQuotaExceeded,
        .NOBUFS, .NOMEM => return error.SystemResources,
        else => return error.Unexpected,
    }
}
