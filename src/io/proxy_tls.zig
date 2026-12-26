const std = @import("std");
const posix = @import("posix_compat");
const ifc = @import("io_interface.zig");
const tls = @import("tls.zig");
const TlsStream = tls.TlsStream;

/// TLS to an HTTPS proxy. The original caller still owns its completion,
/// including cancellation. Only the ciphertext buffers are submitted to IO.
pub const Tunnel = struct {
    allocator: std.mem.Allocator,
    stream: TlsStream,
    fd: posix.fd_t,
    references: usize = 1,
    broken: bool = false,
    established: bool = false,
    reader: Read = .{},
    writer: Write = .{},
    handshake: Operation = .{},

    const Operation = struct {
        backend: *anyopaque = undefined,
        context: ?*anyopaque = null,
        callback: ifc.Callback = undefined,

        fn init(backend: anytype, context: ?*anyopaque, callback: ifc.Callback) Operation {
            return .{ .backend = backend, .context = context, .callback = callback };
        }
    };

    const Read = struct {
        operation: Operation = .{},
        buf: []u8 = &.{},
        ciphertext: [17 * 1024]u8 = undefined,
        ready: usize = 0,
    };

    const Write = struct {
        operation: Operation = .{},
        ciphertext: [17 * 1024]u8 = undefined,
        start: usize = 0,
        end: usize = 0,
        consumed: usize = 0,
        vectored: bool = false,
    };

    pub fn create(allocator: std.mem.Allocator, fd: posix.fd_t, trust: tls.TrustStore, identity: []const u8) !*Tunnel {
        const tunnel = try allocator.create(Tunnel);
        errdefer allocator.destroy(tunnel);
        tunnel.* = .{ .allocator = allocator, .stream = try trust.verified_stream(identity), .fd = fd };
        return tunnel;
    }

    pub fn release(self: *Tunnel) void {
        self.references -= 1;
        if (self.references != 0) return;
        self.stream.deinit();
        self.allocator.destroy(self);
    }

    pub fn start(self: *Tunnel, backend: anytype, c: *ifc.Completion, ud: ?*anyopaque, cb: ifc.Callback) !void {
        self.handshake = .init(backend, ud, cb);
        self.references += 1;
        errdefer self.release();
        try self.handshake_step(backend, c);
    }

    fn handshake_step(self: *Tunnel, backend: anytype, c: *ifc.Completion) !void {
        const readiness = try self.stream.doHandshake();
        self.writer.start = 0;
        self.writer.end = try self.stream.pendingSend(&self.writer.ciphertext);
        const callback = handshake_complete(@TypeOf(backend));
        if (self.writer.end > 0) {
            try backend.send(.{ .fd = self.fd, .buf = self.writer.ciphertext[0..self.writer.end] }, c, self, callback);
        } else if (readiness == .complete) {
            try backend.timeout(.{ .ns = 0 }, c, self, callback);
        } else if (readiness == .want_read) {
            try backend.recv(.{ .fd = self.fd, .buf = &self.reader.ciphertext }, c, self, callback);
        } else {
            return error.TlsHandshakeFailed;
        }
    }

    fn handshake_complete(comptime Backend: type) ifc.Callback {
        return struct {
            fn callback(ud: ?*anyopaque, c: *ifc.Completion, result: ifc.Result) ifc.CallbackAction {
                const self: *Tunnel = @ptrCast(@alignCast(ud.?));
                const backend: Backend = @ptrCast(@alignCast(self.handshake.backend));
                if (result == .timeout) {
                    const ready = result.timeout;
                    self.established = if (ready) |_| true else |_| false;
                    return self.finish(self.handshake, c, .{ .connect = ready });
                }
                self.handshake_progress(backend, c, result) catch |err|
                    return self.finish(self.handshake, c, .{ .connect = err });
                return .disarm;
            }
        }.callback;
    }

    fn handshake_progress(self: *Tunnel, backend: anytype, c: *ifc.Completion, result: ifc.Result) !void {
        switch (result) {
            .send => |sent| {
                const n = try sent;
                if (n == 0) return error.ProxyConnectionClosed;
                self.writer.start += n;
                if (self.writer.start < self.writer.end) {
                    const bytes = self.writer.ciphertext[self.writer.start..self.writer.end];
                    return backend.send(.{ .fd = self.fd, .buf = bytes }, c, self, handshake_complete(@TypeOf(backend)));
                }
            },
            .recv => |received| {
                const n = try received;
                if (n == 0) return error.ProxyConnectionClosed;
                try self.stream.feedRecv(self.reader.ciphertext[0..n]);
            },
            else => unreachable,
        }
        try self.handshake_step(backend, c);
    }

    fn finish(self: *Tunnel, operation: Operation, c: *ifc.Completion, result: ifc.Result) ifc.CallbackAction {
        defer self.release();
        const action = operation.callback(operation.context, c, result);
        std.debug.assert(action == .disarm);
        return .disarm;
    }

    fn queue_read(self: *Tunnel, backend: anytype, c: *ifc.Completion) !void {
        const callback = read_complete(@TypeOf(backend));
        if (try self.stream.read_plaintext_or_eof(self.reader.buf)) |n| {
            if (n == 0) return backend.recv(.{ .fd = self.fd, .buf = &self.reader.ciphertext }, c, self, callback);
            self.reader.ready = n;
        } else {
            self.reader.ready = 0;
        }
        try backend.timeout(.{ .ns = 0 }, c, self, callback);
    }

    fn read_complete(comptime Backend: type) ifc.Callback {
        return struct {
            fn callback(ud: ?*anyopaque, c: *ifc.Completion, result: ifc.Result) ifc.CallbackAction {
                const self: *Tunnel = @ptrCast(@alignCast(ud.?));
                const operation = self.reader.operation;
                const backend: Backend = @ptrCast(@alignCast(operation.backend));
                if (result == .timeout) {
                    result.timeout catch |err| return self.finish(operation, c, .{ .recv = err });
                    return self.finish(operation, c, .{ .recv = self.reader.ready });
                }

                const n = result.recv catch |err| return self.finish(operation, c, .{ .recv = err });
                if (n == 0) return self.finish(operation, c, .{ .recv = 0 });
                self.stream.feedRecv(self.reader.ciphertext[0..n]) catch |err|
                    return self.finish(operation, c, .{ .recv = err });
                self.queue_read(backend, c) catch |err| return self.finish(operation, c, .{ .recv = err });
                return .disarm;
            }
        }.callback;
    }

    fn start_write(self: *Tunnel, backend: anytype, data: []const u8, vectored: bool, c: *ifc.Completion, ud: ?*anyopaque, cb: ifc.Callback) !void {
        if (self.broken) return error.ProxyConnectionClosed;
        std.debug.assert(self.established);
        self.writer.operation = .init(backend, ud, cb);
        self.writer.vectored = vectored;
        self.references += 1;
        errdefer {
            // SSL_write has already committed the bytes to the TLS stream.
            self.broken = true;
            self.release();
        }
        self.writer.consumed = try self.stream.writePlaintext(data[0..@min(8192, data.len)]);
        if (self.writer.consumed == 0) return error.TlsWriteFailed;
        try self.queue_write(backend, c);
    }

    fn queue_write(self: *Tunnel, backend: anytype, c: *ifc.Completion) !void {
        if (self.writer.start == self.writer.end) {
            self.writer.start = 0;
            self.writer.end = try self.stream.pendingSend(&self.writer.ciphertext);
        }
        const callback = write_complete(@TypeOf(backend));
        if (self.writer.end == 0) return backend.timeout(.{ .ns = 0 }, c, self, callback);
        const bytes = self.writer.ciphertext[self.writer.start..self.writer.end];
        try backend.send(.{ .fd = self.fd, .buf = bytes }, c, self, callback);
    }

    fn write_complete(comptime Backend: type) ifc.Callback {
        return struct {
            fn callback(ud: ?*anyopaque, c: *ifc.Completion, result: ifc.Result) ifc.CallbackAction {
                const self: *Tunnel = @ptrCast(@alignCast(ud.?));
                const backend: Backend = @ptrCast(@alignCast(self.writer.operation.backend));
                if (result == .timeout) {
                    const consumed = if (result.timeout) |_| self.writer.consumed else |err| err;
                    return self.finish_write(c, consumed);
                }
                const n = result.send catch |err| return self.finish_write(c, err);
                if (n == 0) return self.finish_write(c, error.ProxyConnectionClosed);
                self.writer.start += n;
                self.queue_write(backend, c) catch |err| return self.finish_write(c, err);
                return .disarm;
            }
        }.callback;
    }

    fn finish_write(self: *Tunnel, c: *ifc.Completion, consumed: anyerror!usize) ifc.CallbackAction {
        if (consumed) |_| {} else |_| self.broken = true;
        return self.finish(self.writer.operation, c, if (self.writer.vectored) .{ .sendmsg = consumed } else .{ .send = consumed });
    }
};

/// Allows the same caller to use the socket directly or via its TLS tunnel.
pub fn transport(backend: anytype, tunnel: ?*Tunnel) Transport(@TypeOf(backend)) {
    return .{ .backend = backend, .tunnel = tunnel };
}

fn Transport(comptime Backend: type) type {
    return struct {
        backend: Backend,
        tunnel: ?*Tunnel,

        const Self = @This();

        pub fn recv(self: Self, op: ifc.RecvOp, c: *ifc.Completion, ud: ?*anyopaque, cb: ifc.Callback) !void {
            const tunnel = self.tunnel orelse return self.backend.recv(op, c, ud, cb);
            if (tunnel.broken) return error.ProxyConnectionClosed;
            std.debug.assert(tunnel.established);
            tunnel.reader.operation = .init(self.backend, ud, cb);
            tunnel.reader.buf = op.buf;
            tunnel.references += 1;
            errdefer {
                tunnel.broken = true;
                tunnel.release();
            }
            try tunnel.queue_read(self.backend, c);
        }

        pub fn send(self: Self, op: ifc.SendOp, c: *ifc.Completion, ud: ?*anyopaque, cb: ifc.Callback) !void {
            const tunnel = self.tunnel orelse return self.backend.send(op, c, ud, cb);
            return tunnel.start_write(self.backend, op.buf, false, c, ud, cb);
        }

        pub fn sendmsg(self: Self, op: ifc.SendmsgOp, c: *ifc.Completion, ud: ?*anyopaque, cb: ifc.Callback) !void {
            const tunnel = self.tunnel orelse return self.backend.sendmsg(op, c, ud, cb);
            var buf: [8192]u8 = undefined;
            var len: usize = 0;
            for (op.msg.iov[0..@intCast(op.msg.iovlen)]) |iov| {
                const n = @min(iov.len, buf.len - len);
                @memcpy(buf[len..][0..n], iov.base[0..n]);
                len += n;
                if (len == buf.len) break;
            }
            return tunnel.start_write(self.backend, buf[0..len], true, c, ud, cb);
        }
    };
}

pub fn start_tunnel(allocator: std.mem.Allocator, backend: anytype, target: *?*Tunnel, fd: posix.fd_t, proxy: @import("proxy.zig").Proxy, c: *ifc.Completion, ud: ?*anyopaque, cb: ifc.Callback, result: ifc.Result) !void {
    try result.connect;
    const tunnel = try Tunnel.create(allocator, fd, proxy.trust orelse return error.ProxyTlsTrustUnavailable, proxy.tls_identity.?);
    errdefer tunnel.release();
    try tunnel.start(backend, c, ud, cb);
    target.* = tunnel;
}
