//! Makes the sockets of the daemon, bound to `network.bind_device` and
//! `network.bind_address`.
//!
//! People set these to a VPN and trust that nothing goes out another way. So
//! every socket of the daemon is made here. What cannot be bound fails; there is
//! no way back to the default address. A test (`tests/bound_socket_test.zig`)
//! finds code that makes its sockets itself.
//!
//! The WebAPI has settings of its own (`src/rpc/listen_places.zig`), and a
//! `Source` for each place where it listens.

const std = @import("std");
const builtin = @import("builtin");
const posix = @import("posix_compat");
const net = @import("net_compat");
const ifc = @import("io_interface.zig");
const applyBindDevice = @import("../net/socket.zig").applyBindDevice;
const log = @import("logging").scoped(.bind);

/// Room for the name of an interface and a zero.
const max_device_len = 16;

/// Where the traffic of the daemon may come from. The thread of the event loop
/// uses it, also from the callbacks of c-ares, which run inside our calls to it.
pub const Source = struct {
    /// Borrowed.
    device: ?[]const u8 = null,
    /// Its port is 0.
    address: ?net.Address = null,
    /// Why `device` or `address` cannot be used now. The VPN is down, for
    /// example. Whoever wants to connect should wait until this is null.
    trouble: ?anyerror = null,
    /// Its owner tells the user about `trouble`.
    is_quiet: bool = false,
    /// Incremented when the event loop switches source. An outstanding open
    /// must not change the health of the replacement source.
    generation: u64 = 0,
    /// The thread that uses it. Checked in debug builds.
    thread: if (is_debug) ?std.Thread.Id else void = if (is_debug) null else {},

    const is_debug = builtin.mode == .debug;

    pub fn init(device: ?[]const u8, address: ?[]const u8) error{ InvalidBindDevice, InvalidBindAddress }!Source {
        if (device) |name| {
            // SO_BINDTODEVICE treats a leading NUL as an instruction to unbind.
            if (name.len == 0 or name.len >= max_device_len or std.mem.indexOfScalar(u8, name, 0) != null)
                return error.InvalidBindDevice;
        }
        const text = address orelse return .{ .device = device };
        const parsed = net.Address.parseIp4(text, 0) catch net.Address.parseIp6(text, 0) catch return error.InvalidBindAddress;
        if (isMapped(parsed)) return error.InvalidBindAddress;
        return .{ .device = device, .address = parsed };
    }

    pub fn isSet(self: *const Source) bool {
        return self.device != null or self.address != null;
    }

    /// An IPv4 address cannot send to an IPv6 address, or the other way round.
    pub fn mayReach(self: *const Source, remote: net.Address) bool {
        const address = self.address orelse return true;
        return address.any.family == remote.any.family and !isMapped(remote);
    }

    /// The address that the system would choose for `listen_tcp` is the first.
    fn listenAddress(self: *const Source, default: net.Address, port: u16) net.Address {
        var local = self.address orelse default;
        local.setPort(port);
        return local;
    }

    /// Tell whether the device and the address work. Only changes are logged.
    fn report(self: *Source, trouble: ?anyerror) void {
        if (is_debug) {
            const current = std.Thread.getCurrentId();
            if (self.thread == null) self.thread = current;
            std.debug.assert(self.thread.? == current);
        }
        if (trouble == null and self.trouble == null) return;
        if (trouble != null and self.trouble != null and trouble.? == self.trouble.?) return;
        self.trouble = trouble;
        if (self.is_quiet) return;
        if (trouble) |err| {
            log.warn("network binding unavailable. No peers, trackers, web seeds or DHT until it works again", .{ .source = self.*, .reason = err });
        } else {
            log.info("network binding works again", .{ .source = self.* });
        }
    }

    pub fn format(self: Source, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        if (self.device) |device| try writer.print("network.bind_device \"{s}\"", .{device});
        if (self.device != null and self.address != null) try writer.writeAll(" with ");
        if (self.address) |address| try writer.print("network.bind_address {f}", .{address});
    }

    /// Bind a socket that a library has made and not yet connected.
    pub fn bindNow(self: *Source, fd: posix.fd_t) !void {
        self.tryBindNow(fd) catch |err| {
            if (err != error.BindAddressFamily) self.report(err);
            return err;
        };
        self.report(null);
    }

    fn tryBindNow(self: *const Source, fd: posix.fd_t) !void {
        if (self.address) |address| {
            if (try familyOf(fd) != address.any.family) return error.BindAddressFamily;
        }
        if (self.device) |device| applyBindDevice(fd, device) catch |err| return deviceError(err);
        if (self.address) |address| posix.bind(fd, &address.any, address.getOsSockLen()) catch |err| return addressError(err);
    }

    /// Whether the device of a bound socket was removed. It does not work
    /// again, even when a device with the same name appears.
    pub fn hasLostDevice(self: *const Source, io: anytype, fd: posix.fd_t) bool {
        if (self.device == null) return false;
        // A backend with its own descriptors must look these up itself.
        if (@hasDecl(@TypeOf(io.*), "hasLostDevice")) return io.hasLostDevice(fd);
        if (builtin.os.tag != .linux) return false;
        var name: [max_device_len]u8 = undefined;
        var len: u32 = name.len;
        const linux = std.os.linux;
        return linux.errno(linux.getsockopt(fd, posix.SOL.SOCKET, posix.bind_to_device, &name, &len)) == .NODEV;
    }
};

/// Whether the settings of the user or this machine are the cause, and not
/// the other side.
pub fn isOurSide(err: anyerror) bool {
    return switch (err) {
        error.BindAddressFamily,
        error.BindAddressUnavailable,
        error.BindDeviceUnavailable,
        error.BindDevicePermissionDenied,
        => true,
        else => false,
    };
}

fn deviceError(err: anyerror) anyerror {
    return if (err == error.PermissionDenied or err == error.AccessDenied or err == error.BindDevicePermissionDenied) error.BindDevicePermissionDenied else error.BindDeviceUnavailable;
}

fn addressError(err: anyerror) anyerror {
    return switch (err) {
        // These say something about the port.
        error.AddressInUse => err,
        error.PermissionDenied, error.AccessDenied => error.BindPortPermissionDenied,
        else => error.BindAddressUnavailable,
    };
}

fn isMapped(address: net.Address) bool {
    return address.any.family == posix.AF.INET6 and
        std.mem.eql(u8, address.in6.sa.addr[0..12], &(@as([10]u8, @splat(0)) ++ .{ 0xff, 0xff }));
}

fn familyOf(fd: posix.fd_t) !posix.sa_family_t {
    var address: net.Address = undefined;
    var len: posix.socklen_t = @sizeOf(net.Address);
    try posix.getsockname(fd, &address.any, &len);
    return address.any.family;
}

pub const Use = union(enum) {
    connect_tcp: net.Address,
    connect_udp: net.Address,
    /// The port. Without `bind_address`, on all IPv4 addresses.
    listen_tcp: u16,
    /// The port. Without `bind_address`, on all addresses of both families.
    listen_udp: u16,
    /// Only to see whether `Source` works.
    probe,
};

/// What `open` needs until it calls back. It belongs next to the completion.
pub const Opening = struct {
    io: *anyopaque = undefined,
    abandoned: bool = false,
    source: ?*Source = null,
    source_generation: u64 = 0,
    userdata: ?*anyopaque = null,
    callback: ifc.Callback = undefined,
    fd: posix.fd_t = -1,
    step: Step = .socket,
    listens: bool = false,
    reuse_address: bool = false,
    local: ?net.Address = null,
    optval: [max_device_len]u8 = undefined,

    const Step = enum { socket, reuse_address, only_ipv6, device, address, done };

    fn isNeeded(self: *const Opening, step: Step) bool {
        return switch (step) {
            .socket, .done => true,
            .reuse_address => self.reuse_address,
            .only_ipv6 => self.listens and self.local.?.any.family == posix.AF.INET6,
            .device => self.source != null and self.source.?.device != null,
            .address => self.local != null,
        };
    }

    fn setInt(self: *Opening, value: c_int) []const u8 {
        const bytes = std.mem.toBytes(value);
        self.optval[0..bytes.len].* = bytes;
        return self.optval[0..bytes.len];
    }
};

/// A local Unix socket has no IP source. A resolver using this socket
/// must send the selected interface index in its request to the service.
pub fn openUnix(io: anytype, comptime kind: enum { stream, datagram }, c: *ifc.Completion, userdata: ?*anyopaque, callback: ifc.Callback) !void {
    const sock_type = if (kind == .stream) posix.SOCK.STREAM else posix.SOCK.DGRAM;
    try io.socket(.{
        .domain = posix.AF.UNIX,
        .sock_type = sock_type | posix.SOCK.CLOEXEC | posix.SOCK.NONBLOCK,
        .protocol = 0,
    }, c, userdata, callback);
}

/// Make a socket and bind it. `callback` gets the result of a `socket`
/// operation, as from `io.socket`: a socket that is ready to connect or to
/// listen, or the reason why there is none.
pub fn open(
    io: anytype,
    source: ?*Source,
    opening: *Opening,
    use: Use,
    completion: *ifc.Completion,
    userdata: ?*anyopaque,
    callback: ifc.Callback,
) !void {
    const no_source: Source = .{};
    const from = source orelse &no_source;
    const local: ?net.Address = switch (use) {
        .connect_tcp, .connect_udp, .probe => from.address,
        .listen_tcp => |port| from.listenAddress(.initIp4(@splat(0), 0), port),
        .listen_udp => |port| from.listenAddress(.initIp6(@splat(0), 0, 0, 0), port),
    };
    const family = switch (use) {
        .connect_tcp, .connect_udp => |remote| family: {
            if (!from.mayReach(remote)) {
                log.debug("remote address family does not match binding", .{ .address = remote, .source = from.* });
                return error.BindAddressFamily;
            }
            break :family remote.any.family;
        },
        else => if (local) |address| address.any.family else posix.AF.INET,
    };
    const stream = use == .connect_tcp or use == .listen_tcp;
    const listens = use == .listen_tcp or use == .listen_udp;
    const op: ifc.SocketOp = .{
        .domain = family,
        .sock_type = @as(u32, if (stream) posix.SOCK.STREAM else posix.SOCK.DGRAM) | posix.SOCK.CLOEXEC | posix.SOCK.NONBLOCK,
        .protocol = if (stream) posix.IPPROTO.TCP else posix.IPPROTO.UDP,
    };
    if (!listens and !from.isSet()) return io.socket(op, completion, userdata, callback);

    opening.* = .{
        .io = io,
        .source = source,
        .source_generation = from.generation,
        .userdata = userdata,
        .callback = callback,
        .listens = listens,
        // UDP has no TIME_WAIT state. A collision with another UDP listener
        // must fail, even if that socket allowed address reuse.
        .reuse_address = use == .listen_tcp,
        .local = local,
    };
    try io.socket(op, completion, opening, stepEnded(@TypeOf(io)));
}

fn stepEnded(comptime IoPtr: type) ifc.Callback {
    return struct {
        fn cb(userdata: ?*anyopaque, completion: *ifc.Completion, result: ifc.Result) ifc.CallbackAction {
            const self: *Opening = @ptrCast(@alignCast(userdata.?));
            const io: IoPtr = @ptrCast(@alignCast(self.io));
            if (self.abandoned) {
                if (result == .socket) self.fd = result.socket catch -1;
                if (self.fd >= 0) io.closeSocket(self.fd);
                return self.callback(self.userdata, completion, .{ .socket = error.Canceled });
            }
            switch (result) {
                .socket => |r| self.fd = r catch |err| return finish(self, io, completion, err),
                .setsockopt => |r| r catch |err| switch (self.step) {
                    // Only of use after a restart.
                    .reuse_address => {},
                    .device => return finish(self, io, completion, deviceError(err)),
                    else => return finish(self, io, completion, err),
                },
                .bind => |r| r catch |err| return finish(self, io, completion, addressError(err)),
                else => return finish(self, io, completion, error.UnexpectedResult),
            }
            if (self.source) |source| {
                if (source.generation != self.source_generation) return finish(self, io, completion, error.NetworkInterfaceChanged);
            }
            while (true) {
                self.step = @fromBackingInt(@backingInt(self.step) + 1);
                if (self.isNeeded(self.step)) break;
            }
            submit(self, io, completion) catch |err| return finish(self, io, completion, err);
            if (self.step == .done) return finish(self, io, completion, null);
            return .disarm;
        }

        fn submit(self: *Opening, io: IoPtr, completion: *ifc.Completion) !void {
            const option: struct { u32, u32, []const u8 } = switch (self.step) {
                .socket => unreachable,
                .done => return,
                .address => return io.bind(.{ .fd = self.fd, .addr = self.local.? }, completion, self, cb),
                .reuse_address => .{ posix.SOL.SOCKET, posix.SO.REUSEADDR, self.setInt(1) },
                // Without an address of the user, this one also serves IPv4.
                .only_ipv6 => .{ posix.IPPROTO.IPV6, posix.ipv6_v6only, self.setInt(@intFromBool(self.source != null and self.source.?.address != null)) },
                .device => device: {
                    const name = self.source.?.device.?;
                    if (name.len >= self.optval.len) return error.BindDeviceUnavailable;
                    @memcpy(self.optval[0..name.len], name);
                    self.optval[name.len] = 0;
                    break :device .{ posix.SOL.SOCKET, posix.bind_to_device, self.optval[0 .. name.len + 1] };
                },
            };
            try io.setsockopt(.{ .fd = self.fd, .level = option[0], .optname = option[1], .optval = option[2] }, completion, self, cb);
        }

        fn finish(self: *Opening, io: IoPtr, completion: *ifc.Completion, failure: ?anyerror) ifc.CallbackAction {
            const fd = self.fd;
            if (self.source) |source| if (source.generation == self.source_generation and source.isSet()) {
                if (failure == null) source.report(null) else if (isOurSide(failure.?)) source.report(failure);
            };
            if (failure != null and fd >= 0) io.closeSocket(fd);
            const action = self.callback(self.userdata, completion, .{ .socket = if (failure) |err| err else fd });
            std.debug.assert(action == .disarm);
            return .disarm;
        }
    }.cb;
}

/// As `open`, for callers that can wait. It ticks `io`.
pub fn openAndWait(io: anytype, source: ?*Source, use: Use) !posix.fd_t {
    const Wait = struct {
        io: @TypeOf(io),
        opening: Opening = .{},
        completion: ifc.Completion = .{},
        result: ?(anyerror!posix.fd_t) = null,
        abandoned: bool = false,

        fn cb(userdata: ?*anyopaque, _: *ifc.Completion, result: ifc.Result) ifc.CallbackAction {
            const self: *@This() = @ptrCast(@alignCast(userdata.?));
            if (self.abandoned) {
                if (result.socket) |fd| self.io.closeSocket(fd) else |_| {}
                std.heap.page_allocator.destroy(self);
                return .disarm;
            }
            self.result = result.socket;
            return .disarm;
        }
    };
    const wait = try std.heap.page_allocator.create(Wait);
    wait.* = .{ .io = io };
    open(io, source, &wait.opening, use, &wait.completion, wait, Wait.cb) catch |err| {
        std.heap.page_allocator.destroy(wait);
        return err;
    };
    while (wait.result == null) io.tick(1) catch |err| {
        if (wait.result == null) {
            wait.abandoned = true;
            wait.opening.abandoned = true;
            return err;
        }
    };
    const result = wait.result.?;
    std.heap.page_allocator.destroy(wait);
    return result;
}

test "a socket opening survives a tick error until its completion" {
    const SimIO = @import("sim_io.zig").SimIO;
    var io = try SimIO.init(std.testing.allocator, .{ .seed = 1, .hostility = .none });
    defer io.deinit();
    io.config.max_ops_per_tick = 1;
    io.fail_next_tick = true;
    try std.testing.expectError(error.InjectedTickFailure, openAndWait(&io, null, .{ .listen_tcp = 0 }));
    try io.tick(0);
    try std.testing.expectEqual(@as(usize, 0), io.loans.items.len);
    try std.testing.expectEqual(@as(usize, 0), io.open_fds.count());
}
