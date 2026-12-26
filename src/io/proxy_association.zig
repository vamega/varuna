const std = @import("std");
const net = @import("net_compat");
const posix = @import("posix_compat");
const io = @import("io_interface.zig");
const bound_socket = @import("bound_socket.zig");
const proxy_mod = @import("proxy.zig");

pub const Association = struct {
    completion: io.Completion = .{},
    opening: bound_socket.Opening = .{},
    handshake: proxy_mod.Handshake = .{},
    fd: posix.fd_t = -1,
    relay: ?net.Address = null,
    stage: enum { idle, opening, negotiating, watching, closing } = .idle,
    backend: *anyopaque = undefined,
    owner: *anyopaque = undefined,
    notify: Notify = undefined,
    proxy: proxy_mod.Proxy = undefined,
    watch_byte: [1]u8 = undefined,

    pub const Event = union(enum) { ready: net.Address, failed: anyerror, closed };
    pub const Notify = *const fn (*anyopaque, *Association, Event) void;

    pub fn busy(self: *const Association) bool {
        return self.stage != .idle;
    }

    pub fn negotiating(self: *const Association) bool {
        return self.stage == .opening or self.stage == .negotiating;
    }

    pub fn start(
        self: *Association,
        backend: anytype,
        source: ?*bound_socket.Source,
        proxy: proxy_mod.Proxy,
        owner: *anyopaque,
        notify: Notify,
    ) !void {
        std.debug.assert(!self.busy());
        if (proxy.mode != .socks5) return error.ProxyUdpUnsupported;
        self.backend = backend;
        self.proxy = proxy;
        self.owner = owner;
        self.notify = notify;
        self.handshake = .{};
        self.stage = .opening;
        errdefer self.stage = .idle;
        try bound_socket.open(
            backend,
            source,
            &self.opening,
            .{ .connect_tcp = proxy.endpoint },
            &self.completion,
            self,
            completed(@TypeOf(backend)),
        );
    }

    pub fn stop(self: *Association, backend: anytype) void {
        if (self.stage == .idle or self.stage == .closing) return;
        self.stage = .closing;
        self.relay = null;
        self.close_control(backend);
    }

    fn close_control(self: *Association, backend: anytype) void {
        if (self.fd < 0) return;
        const fd = self.fd;
        self.fd = -1;
        backend.closeSocket(fd);
    }

    fn completed(comptime Backend: type) io.Callback {
        return struct {
            fn callback(userdata: ?*anyopaque, _: *io.Completion, result: io.Result) io.CallbackAction {
                const self: *Association = @ptrCast(@alignCast(userdata.?));
                const backend: Backend = @ptrCast(@alignCast(self.backend));
                self.advance(backend, result) catch |err| {
                    self.relay = null;
                    self.stage = .idle;
                    self.close_control(backend);
                    self.notify(self.owner, self, .{ .failed = err });
                };
                return .disarm;
            }
        }.callback;
    }

    fn advance(self: *Association, backend: anytype, result: io.Result) !void {
        const callback = completed(@TypeOf(backend));
        switch (self.stage) {
            .idle => unreachable,
            .closing => {
                if (result == .socket) {
                    if (result.socket) |fd| backend.closeSocket(fd) else |_| {}
                }
                self.stage = .idle;
                self.notify(self.owner, self, .closed);
            },
            .opening => {
                self.fd = try result.socket;
                self.stage = .negotiating;
                try backend.connect(.{
                    .fd = self.fd,
                    .addr = self.proxy.endpoint,
                    .deadline_ns = 5 * std.time.ns_per_s,
                }, &self.completion, self, callback);
            },
            .negotiating => {
                // RFC 1928 allows a zero endpoint if the client does not know
                // which source endpoint it will use for the datagrams.
                const outcome = try self.handshake.advance(
                    backend,
                    self.proxy,
                    self.fd,
                    .udp_associate,
                    .{ .ip = net.Address.initIp4(@splat(0), 0) },
                    &self.completion,
                    self,
                    callback,
                    result,
                );
                if (outcome == .pending) return;
                const relay = outcome.relay;
                try backend.recv(.{ .fd = self.fd, .buf = &self.watch_byte }, &self.completion, self, callback);
                self.stage = .watching;
                self.relay = relay;
                self.notify(self.owner, self, .{ .ready = relay });
            },
            .watching => return error.ProxyAssociationClosed,
        }
    }
};
