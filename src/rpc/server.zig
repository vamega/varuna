const std = @import("std");
const posix = @import("posix_compat");
const Parser = @import("../io/http_parser.zig");
const auth = @import("auth.zig");
const http_text = @import("../net/http_text.zig");
const io_interface = @import("../io/io_interface.zig");
const bound_socket = @import("../io/bound_socket.zig");
const Place = @import("listen_places.zig").Place;
const backend = @import("../io/backend.zig");
const net = @import("net_compat");
const thread = @import("thread_compat");
const RealIO = backend.RealIO;
const scratch = @import("scratch.zig");
const BodyStream = @import("body_stream.zig").BodyStream;

const log = @import("logging").scoped(.rpc_server);

const max_api_clients = 64;
const recv_buf_size = 8192;
const header_buf_size = 512;
const retained_recv_buf_limit = 256 * 1024;
const max_request_size = 4 * 1024 * 1024; // 4 MiB max for torrent uploads
/// See `Response.again`.
const again_delay_ns = 20 * std.time.ns_per_ms;
pub const response_header_inline_size = header_buf_size;

/// Per-slot bump-arena slab size (Stage 2 zero-alloc plan, see
/// `docs/zero-alloc-plan.md`). The slab is the **fast-path** size:
/// handler allocations served from the slab cost zero parent-allocator
/// calls. Pre-allocated at server init for all 64 slots
/// (`64 × 256 KiB = 16 MiB`), so steady-state requests that fit in the
/// slab make zero allocator calls.
///
/// Allocations that exceed the slab transparently spill to the parent
/// allocator via `scratch.TieredArena`, up to `request_arena_capacity`.
/// Spilled allocations are freed in a single sweep on `arena.reset()`
/// (called between requests).
pub const request_arena_slab = 256 * 1024;

/// Per-slot bump-arena hard cap (slab + spill). The plan calls for an
/// 8 MiB upper bound; `/sync/maindata` for 10K torrents has a transient
/// peak of ~21 MiB (HashMaps, stats arrays, JSON growth on top of the
/// response itself). 64 MiB gives ~3× margin for that case while
/// remaining bounded; oversize allocations surface `error.OutOfMemory`
/// and the handler returns 500.
///
/// All active slots also share a 256 MiB spill limit including headers.
pub const request_arena_capacity = 64 * 1024 * 1024;
pub const spill_limit = 256 * 1024 * 1024;

const ClientOp = struct {
    completion: io_interface.Completion = .{},
    server: *anyopaque = undefined,
    slot: u8 = 0,
    gen: u32 = 0,
    /// From the submit until the callback, the slot must stay as it is.
    in_flight: bool = false,
};

/// HTTP API server running on the shared io_interface backend.
/// Accept, recv, parse, route, send -- all via `io.*` ops with caller-
/// owned Completions. Each in-flight per-client op carries a generation
/// counter in an embedded ClientOp tracker so stale CQEs after slot reuse
/// are filtered cheaply.
pub fn ApiServerOf(comptime IO: type) type {
    return struct {
        const Self = @This();

        io: *IO,
        allocator: std.mem.Allocator,
        listeners: []Listener = &.{},
        spill_available: usize = spill_limit,
        clients: [max_api_clients]ApiClient = @as([max_api_clients]ApiClient, @splat(.{})),
        client_generations: [max_api_clients]u32 = @as([max_api_clients]u32, @splat(0)),
        handler: *const fn (std.mem.Allocator, Request) Response = defaultHandler,
        running: bool = true,
        /// Operations whose last callback has not run yet. They use the memory
        /// of the server and its clients.
        ops_in_flight: u32 = 0,

        /// Listen at one address.
        pub fn init(allocator: std.mem.Allocator, io: *IO, bind_addr: []const u8, port: u16) !Self {
            return initAt(allocator, io, &.{.{ .address = try net.Address.parseIp(bind_addr, port) }});
        }

        /// Listen at these places. One whose address or interface does not
        /// exist is tried again later. Any other failure is returned.
        pub fn initAt(allocator: std.mem.Allocator, io: *IO, places: []const Place) !Self {
            const listeners = try allocator.alloc(Listener, places.len);
            for (listeners, places) |*listener, place| listener.* = .{
                .place = place,
                .source = .{ .device = place.device, .address = place.address, .is_quiet = true },
            };
            var server: Self = .{ .io = io, .allocator = allocator, .listeners = listeners };
            errdefer {
                for (listeners) |listener| if (listener.fd >= 0) io.closeSocket(listener.fd);
                allocator.free(listeners);
            }
            for (listeners) |*listener| server.openListener(listener) catch |err| {
                if (!isMissing(err)) {
                    log.warn("WebAPI cannot listen", .{ .address = listener.place, .reason = err });
                    return err;
                }
                listener.noteFailure(err);
            };
            preallocateRequestArenas(&server);
            return server;
        }

        /// Use sockets that listen already, from systemd. The server closes them.
        pub fn initWithFds(allocator: std.mem.Allocator, io: *IO, fds: []const posix.fd_t) !Self {
            const listeners = try allocator.alloc(Listener, fds.len);
            for (listeners, fds) |*listener, fd| {
                listener.* = .{ .fd = fd };
                var len: posix.socklen_t = @sizeOf(net.Address);
                posix.getsockname(fd, &listener.place.address.any, &len) catch {};
            }
            var server: Self = .{ .io = io, .allocator = allocator, .listeners = listeners };
            preallocateRequestArenas(&server);
            return server;
        }

        /// A socket that listens, or should.
        const Listener = struct {
            server: *Self = undefined,
            place: Place = .{ .address = net.Address.initIp4(@splat(0), 0) },
            source: bound_socket.Source = .{},
            fd: posix.fd_t = -1,
            completion: io_interface.Completion = .{},
            /// The accept uses `completion`, maybe for a while after the socket
            /// is closed.
            is_accepting: bool = false,
            /// What the user was told last.
            failure: ?anyerror = null,

            fn noteFailure(self: *Listener, err: anyerror) void {
                if (self.failure) |last| if (last == err) return;
                self.failure = err;
                if (self.place.is_implied and err == error.AddressFamilyNotSupported) return;
                log.warn("WebAPI cannot listen yet, will retry", .{ .address = self.place, .reason = err });
            }
        };

        /// Whether the address or the interface does not exist now.
        fn isMissing(err: anyerror) bool {
            return switch (err) {
                error.BindAddressUnavailable, error.BindDeviceUnavailable, error.AddressFamilyNotSupported => true,
                else => false,
            };
        }

        /// This ticks the backend.
        fn openListener(self: *Self, listener: *Listener) !void {
            const fd = try bound_socket.openAndWait(self.io, &listener.source, .{ .listen_tcp = listener.place.address.getPort() });
            errdefer self.io.closeSocket(fd);

            const Wait = struct {
                allocator: std.mem.Allocator,
                completion: io_interface.Completion = .{},
                result: ?anyerror!void = null,
                /// Nobody waits any more, so the callback frees it.
                abandoned: bool = false,

                fn cb(userdata: ?*anyopaque, _: *io_interface.Completion, result: io_interface.Result) io_interface.CallbackAction {
                    const wait: *@This() = @ptrCast(@alignCast(userdata.?));
                    wait.result = result.listen;
                    if (wait.abandoned) wait.allocator.destroy(wait);
                    return .disarm;
                }
            };
            const wait = try self.allocator.create(Wait);
            wait.* = .{ .allocator = self.allocator };
            self.io.listen(.{ .fd = fd, .backlog = 128 }, &wait.completion, wait, Wait.cb) catch |err| {
                self.allocator.destroy(wait);
                return err;
            };
            while (wait.result == null) self.io.tick(1) catch |err| {
                if (wait.result == null) {
                    // Closing the socket ends the listen, maybe at once.
                    wait.abandoned = true;
                    return err;
                }
            };
            const result = wait.result.?;
            self.allocator.destroy(wait);
            try result;
            listener.fd = fd;
        }

        /// Notice interfaces that were removed, and listen where it was not
        /// possible before. The event loop calls this every few seconds.
        pub fn checkListeners(self: *Self) void {
            for (self.listeners) |*listener| {
                if (listener.fd >= 0 and listener.source.hasLostDevice(self.io, listener.fd)) {
                    self.closeListener(listener);
                    listener.noteFailure(error.BindDeviceUnavailable);
                }
                if (listener.fd >= 0 or listener.is_accepting) continue;
                self.openListener(listener) catch |err| {
                    listener.noteFailure(err);
                    continue;
                };
                self.accept(listener) catch |err| {
                    self.closeListener(listener);
                    listener.noteFailure(err);
                    continue;
                };
                listener.failure = null;
                log.info("WebAPI listening", .{ .address = listener.place });
            }
        }

        fn closeListener(self: *Self, listener: *Listener) void {
            // First, because callbacks may run in `closeFd`.
            const fd = listener.fd;
            listener.fd = -1;
            if (fd >= 0) self.closeFd(fd);
            // Their interface is gone too, so they would wait for ever.
            for (&self.clients, 0..) |*client, slot| {
                if (client.listener == @as(*const anyopaque, listener)) self.closeClient(@intCast(slot));
            }
        }

        /// Whether other machines may connect.
        pub fn isRemote(self: *const Self) bool {
            for (self.listeners) |*listener| if (!listener.place.isLocal()) return true;
            return false;
        }

        /// The first socket that listens, or -1.
        pub fn listenFd(self: *const Self) posix.fd_t {
            for (self.listeners) |listener| if (listener.fd >= 0) return listener.fd;
            return -1;
        }

        /// How many configured places cannot listen now. An implied IPv6
        /// companion is not missed on a host without IPv6.
        pub fn unavailableListenerCount(self: *const Self) usize {
            var count: usize = 0;
            for (self.listeners) |listener| {
                if (listener.fd >= 0) continue;
                const failure = listener.failure orelse continue;
                if (listener.place.is_implied and failure == error.AddressFamilyNotSupported) continue;
                count += 1;
            }
            return count;
        }

        /// All places where it listens now, for the user.
        pub fn writeListening(self: *const Self, writer: *std.Io.Writer) !void {
            var count: usize = 0;
            for (self.listeners) |listener| if (listener.fd >= 0) {
                try writer.print("{s}{f}", .{ if (count > 0) ", " else "", listener.place });
                count += 1;
            };
            if (count == 0) try writer.writeAll("nowhere yet");
        }

        /// Close all connections, and tick the backend until it no longer uses
        /// the memory of the server.
        pub fn deinit(self: *Self) void {
            for (0..self.clients.len) |slot| self.closeClient(@intCast(slot));
            for (self.listeners) |*listener| self.closeListener(listener);

            while (self.ops_in_flight > 0) {
                // Again, because the backend may have had no room for a cancel.
                for (0..self.clients.len) |slot| self.cancelPause(@intCast(slot));
                self.io.tick(1) catch |err| {
                    // A leak is better than memory that the kernel writes to.
                    log.err("retained memory for outstanding WebAPI operations", .{ .operations = self.ops_in_flight, .reason = err });
                    return;
                };
            }

            for (&self.clients) |*client| {
                if (client.recv_buf) |buf| {
                    self.allocator.free(buf);
                    client.recv_buf = null;
                }
                releaseClientResponse(self, client);
                if (client.request_arena) |*arena| {
                    arena.deinit();
                    client.request_arena = null;
                }
            }
            self.allocator.free(self.listeners);
            self.listeners = &.{};
            // io is shared, not owned — don't deinit it
        }

        pub fn setHandler(self: *Self, handler: *const fn (std.mem.Allocator, Request) Response) void {
            self.handler = handler;
        }

        /// Per-op tracking struct. Now **embedded in `ApiClient`** (one
        /// `recv_op` + one `send_op` per slot), so submit/complete cycles
        /// don't allocate. Each slot has at most one in-flight recv + one
        /// in-flight send at a time, which is a Pattern #1 ("Single
        /// Completion per long-lived slot for serial state machines")
        /// configuration in `STYLE.md`. Stale completion filtering uses the
        /// `gen` snapshot taken at submission time vs `client_generations`
        /// at completion.
        pub fn stop(self: *Self) void {
            self.running = false;
        }

        // ── Run helpers (tests / benchmarks) ──────────────────

        /// Run a standalone event loop. For tests and benchmarks only.
        pub fn run(self: *Self) !void {
            try self.submitAccept();
            while (self.running) {
                self.dispatchDeferredRequests();
                try self.io.tick(1);
            }
        }

        /// Process one batch of completions. Non-blocking. For tests and
        /// benchmarks only.
        pub fn poll(self: *Self) !bool {
            self.dispatchDeferredRequests();
            try self.io.tick(0);
            return true;
        }

        // ── Accept ────────────────────────────────────────────

        /// Accept clients. From here on, the server must stay where it is.
        pub fn submitAccept(self: *Self) !void {
            for (self.listeners) |*listener| {
                listener.server = self;
                if (listener.fd >= 0) try self.accept(listener);
            }
        }

        fn accept(self: *Self, listener: *Listener) !void {
            listener.is_accepting = true;
            errdefer listener.is_accepting = false;
            self.ops_in_flight += 1;
            errdefer self.ops_in_flight -= 1;
            try self.io.accept(
                .{ .fd = listener.fd, .multishot = true },
                &listener.completion,
                listener,
                apiAcceptComplete,
            );
        }

        fn apiAcceptComplete(
            userdata: ?*anyopaque,
            _: *io_interface.Completion,
            result: io_interface.Result,
        ) io_interface.CallbackAction {
            const listener: *Listener = @ptrCast(@alignCast(userdata.?));
            const self = listener.server;
            const new_fd = switch (result) {
                .accept => |r| r catch |err| {
                    // On a closed socket, a new accept would fail again, for ever.
                    if (err != error.OperationCanceled and listener.fd >= 0) return .rearm;
                    self.ops_in_flight -= 1;
                    listener.is_accepting = false;
                    return .disarm;
                },
                else => unreachable,
            };
            const accepted_fd = new_fd.fd;
            // This one came before the end of the accept.
            if (listener.fd < 0) {
                self.closeFd(accepted_fd);
                return .rearm;
            }

            const slot = self.allocClientSlot() orelse {
                self.closeFd(accepted_fd);
                return .rearm;
            };

            const client = &self.clients[slot];
            client.state = .open;
            client.fd = accepted_fd;
            client.listener = listener;
            client.recv_offset = 0;
            client.request_len = 0;

            // A streamed reply can end in a short JSON suffix. Avoid waiting
            // for a delayed ACK of the preceding chunk before sending it.
            // Reuse the receive completion before the first read. The option
            // value has static storage for the lifetime of the operation.
            const op = &client.recv_op;
            self.beginOp(op, slot);
            self.io.setsockopt(.{
                .fd = accepted_fd,
                .level = posix.IPPROTO.TCP,
                .optname = std.os.linux.TCP.NODELAY,
                .optval = std.mem.asBytes(&no_delay),
            }, &op.completion, op, apiNoDelayComplete) catch {
                self.endOp(op);
                self.submitRecv(slot) catch self.closeClient(slot);
            };
            return .rearm;
        }

        const no_delay: c_int = 1;

        fn apiNoDelayComplete(userdata: ?*anyopaque, _: *io_interface.Completion, result: io_interface.Result) io_interface.CallbackAction {
            const op: *ClientOp = @ptrCast(@alignCast(userdata.?));
            const self: *Self = @ptrCast(@alignCast(op.server));
            if (!self.opCompleted(op)) return .disarm;
            // Socket tuning is optional on backends that do not support it.
            result.setsockopt catch |err| log.debug("WebAPI TCP_NODELAY unavailable", .{ .reason = err });
            self.submitRecv(op.slot) catch self.closeClient(op.slot);
            return .disarm;
        }

        // ── Recv ──────────────────────────────────────────────

        fn submitRecv(self: *Self, slot: u8) !void {
            const client = &self.clients[slot];
            if (client.fd < 0) return error.InvalidClientSlot;
            const op = &client.recv_op;
            const storage = recvStorage(client);
            self.beginOp(op, slot);
            errdefer self.endOp(op);
            try self.io.recv(
                .{ .fd = client.fd, .buf = storage[client.recv_offset..] },
                &op.completion,
                op,
                apiRecvComplete,
            );
        }

        fn apiRecvComplete(
            userdata: ?*anyopaque,
            _: *io_interface.Completion,
            result: io_interface.Result,
        ) io_interface.CallbackAction {
            const op: *ClientOp = @ptrCast(@alignCast(userdata.?));
            const self: *Self = @ptrCast(@alignCast(op.server));
            const slot = op.slot;
            if (!self.opCompleted(op)) return .disarm;

            const n = switch (result) {
                .recv => |r| r catch {
                    self.closeClient(slot);
                    return .disarm;
                },
                else => return .disarm,
            };
            if (n == 0) {
                self.closeClient(slot);
                return .disarm;
            }
            const client = &self.clients[slot];
            client.recv_offset += n;
            self.processBufferedRequest(slot, true);
            return .disarm;
        }

        // ── Send ──────────────────────────────────────────────

        fn submitSend(self: *Self, slot: u8) !void {
            const client = &self.clients[slot];
            const header = client.header_buf orelse return error.NoSendBuffer;
            var iov_len: usize = 0;
            if (client.header_offset < header.len) {
                const remaining = header[client.header_offset..];
                client.send_iov[iov_len] = .{
                    .base = remaining.ptr,
                    .len = remaining.len,
                };
                iov_len += 1;
            }
            if (client.body_offset < client.body.len) {
                const remaining = client.body[client.body_offset..];
                client.send_iov[iov_len] = .{
                    .base = remaining.ptr,
                    .len = remaining.len,
                };
                iov_len += 1;
            }
            if (iov_len == 0) return error.NoSendBuffer;
            client.send_msg = .{
                .name = null,
                .namelen = 0,
                .iov = @ptrCast(&client.send_iov),
                .iovlen = @intCast(iov_len),
                .control = null,
                .controllen = 0,
                .flags = 0,
            };
            const op = &client.send_op;
            self.beginOp(op, slot);
            errdefer self.endOp(op);
            try self.io.sendmsg(
                .{ .fd = client.fd, .msg = &client.send_msg },
                &op.completion,
                op,
                apiSendComplete,
            );
        }

        fn apiSendComplete(
            userdata: ?*anyopaque,
            _: *io_interface.Completion,
            result: io_interface.Result,
        ) io_interface.CallbackAction {
            const op: *ClientOp = @ptrCast(@alignCast(userdata.?));
            const self: *Self = @ptrCast(@alignCast(op.server));
            const slot = op.slot;
            if (!self.opCompleted(op)) return .disarm;
            const sent = switch (result) {
                .sendmsg => |r| r catch {
                    self.closeClient(slot);
                    return .disarm;
                },
                else => return .disarm,
            };
            if (sent == 0) {
                self.closeClient(slot);
                return .disarm;
            }

            const client = &self.clients[slot];
            const complete = advanceSendProgress(client, sent) catch {
                self.closeClient(slot);
                return .disarm;
            };
            if (complete) {
                if (client.stream) |stream| if (!stream.done) {
                    stream.out.clearRetainingCapacity();
                    self.stepStream(slot, false);
                    return .disarm;
                };
                if (!client.keep_alive) {
                    self.closeClient(slot);
                    return .disarm;
                }
                finishClientResponse(self, client);
                dropRequest(client);
                if (client.recv_offset > 0) {
                    self.processBufferedRequest(slot, true);
                } else {
                    self.submitRecv(slot) catch {
                        self.closeClient(slot);
                    };
                }
                return .disarm;
            }
            self.submitSend(slot) catch {
                self.closeClient(slot);
            };
            return .disarm;
        }

        // ── Replies in parts ──────────────────────────────────

        /// Make one part of the reply unless the handler already made it.
        /// Keep small chunks from being sent as separate TCP writes.
        fn stepStream(self: *Self, slot: u8, first_part: bool) void {
            const client = &self.clients[slot];
            const stream = client.stream.?;
            const coalesce = stream.min_chunk_bytes > 1;
            var make_part = !first_part or (!coalesce and stream.out.written().len == 0);
            while (true) : (make_part = true) {
                if (make_part) {
                    stream.next() catch |err| {
                        // Without its end, the client sees that the reply is not complete.
                        const planned = client.stream_response orelse return self.closeClient(slot);
                        var failure = stream.failureOf(err);
                        if (failure.extra_headers == null) failure.extra_headers = planned.extra_headers;
                        self.sendResponse(slot, failure);
                        return;
                    };
                }
                if (stream.done or stream.out.written().len >= stream.min_chunk_bytes) break;
                if (coalesce) {
                    // Even a zero-delay timer can run again in the current I/O
                    // dispatch. Keep the scan budget per pass of the event loop.
                    client.outside_io = true;
                    self.io.waker().wake();
                    return;
                }
                // The walk may be changing something, and must then get to its end,
                // so without a pause it goes on at once.
                return self.submitPause(slot, stream.delay_ns) catch {
                    if (stream.delay_ns == 0) continue;
                    self.closeClient(slot);
                };
            }
            if (stream.finish_in_one) {
                std.debug.assert(stream.done);
                var response = client.stream_response.?;
                response.stream = null;
                response.owned_body = self.allocator.dupe(u8, stream.out.written()) catch return self.closeClient(slot);
                response.body = response.owned_body.?;
                self.sendResponse(slot, response);
            } else self.sendPart(slot) catch self.closeClient(slot);
        }

        fn sendPart(self: *Self, slot: u8) !void {
            const client = &self.clients[slot];
            const stream = client.stream.?;
            const size = stream.out.written().len;
            var head: std.Io.Writer = .fixed(&client.header_inline);
            if (client.stream_response) |response| {
                std.debug.assert(size > 0);
                try writeStreamHeader(&head, response, client.chunked, client.keep_alive);
                client.stream_response = null;
            } else if (client.chunked and size > 0) try head.writeAll("\r\n");
            if (client.chunked) {
                if (size > 0) try head.print("{x}\r\n", .{size});
                if (stream.done) try stream.out.writer.writeAll("\r\n0\r\n\r\n");
            }
            client.header_buf = head.buffered();
            client.header_offset = 0;
            client.body = stream.out.written();
            client.body_offset = 0;
            // Only without chunks, where the end of the connection ends the reply.
            if (head.end == 0 and client.body.len == 0) return error.EndOfStream;
            try self.submitSend(slot);
        }

        fn submitPause(self: *Self, slot: u8, delay_ns: u64) !void {
            const op = &self.clients[slot].pause_op;
            self.beginOp(op, slot);
            errdefer self.endOp(op);
            try self.io.timeout(.{ .ns = delay_ns }, &op.completion, op, apiPauseComplete);
        }

        fn apiPauseComplete(
            userdata: ?*anyopaque,
            _: *io_interface.Completion,
            _: io_interface.Result,
        ) io_interface.CallbackAction {
            const op: *ClientOp = @ptrCast(@alignCast(userdata.?));
            const self: *Self = @ptrCast(@alignCast(op.server));
            if (self.opCompleted(op)) {
                if (self.clients[op.slot].stream != null) self.stepStream(op.slot, false) else self.processBufferedRequest(op.slot, true);
            }
            return .disarm;
        }

        /// End the pause of a closing client early. If the backend has no room
        /// for the cancel, the slot is free after the pause.
        fn cancelPause(self: *Self, slot: u8) void {
            const client = &self.clients[slot];
            if (client.state != .closing or !client.pause_op.in_flight or client.cancel_op.in_flight) return;
            const op = &client.cancel_op;
            self.beginOp(op, slot);
            self.io.cancel(.{ .target = &client.pause_op.completion }, &op.completion, op, apiCancelComplete) catch self.endOp(op);
        }

        fn apiCancelComplete(userdata: ?*anyopaque, _: *io_interface.Completion, _: io_interface.Result) io_interface.CallbackAction {
            const op: *ClientOp = @ptrCast(@alignCast(userdata.?));
            const self: *Self = @ptrCast(@alignCast(op.server));
            _ = self.opCompleted(op);
            return .disarm;
        }

        fn sendResponse(self: *Self, slot: u8, response: Response) void {
            const client = &self.clients[slot];
            if (response.stream) |stream| {
                releaseClientResponse(self, client);
                client.stream = stream;
                client.stream_response = response;
                if (!client.chunked and !stream.finish_in_one) client.keep_alive = false;
                self.stepStream(slot, true);
                return;
            }
            // An error reply would most likely fail the same way.
            self.startResponse(slot, response) catch self.closeClient(slot);
        }

        fn startResponse(self: *Self, slot: u8, response: Response) !void {
            const client = &self.clients[slot];
            var owned_body = response.owned_body;
            errdefer if (owned_body) |owned| {
                if (!ownedBodyManagedByArena(client, owned)) self.allocator.free(owned);
            };
            defer if (response.owned_extra_headers) |owned| {
                if (!ownedBodyManagedByArena(client, owned)) self.allocator.free(owned);
            };

            releaseClientResponse(self, client);

            const header_len = responseHeaderLength(response, client.keep_alive);
            if (header_len <= client.header_inline.len) {
                client.header_buf = try writeResponseHeader(client.header_inline[0..header_len], response, client.keep_alive);
                client.header_is_heap = false;
            } else {
                const header_buf = try self.allocator.alloc(u8, header_len);
                errdefer self.allocator.free(header_buf);
                const written = try writeResponseHeader(header_buf, response, client.keep_alive);
                client.header_buf = written;
                client.header_is_heap = true;
            }

            client.header_offset = 0;
            client.body = response.body;
            client.body_offset = 0;
            client.owned_body = owned_body;
            owned_body = null;

            try self.submitSend(slot);
        }

        /// Run handlers that must wait for ring work and continue streams that
        /// yielded with a small chunk. Each stream gets one step per pass.
        pub fn dispatchDeferredRequests(self: *Self) void {
            for (&self.clients, 0..) |*client, slot| {
                if (client.state != .open or !client.outside_io) continue;
                client.outside_io = false;
                if (client.stream != null) self.stepStream(@intCast(slot), false) else self.processBufferedRequest(@intCast(slot), false);
            }
        }

        fn processBufferedRequest(self: *Self, slot: u8, in_io_callback: bool) void {
            const client = &self.clients[slot];
            var parsed = readRequest(client) catch |err| {
                switch (err) {
                    error.RequestTooLarge => self.sendErrorResponse(slot, 413, "Request Too Large"),
                    else => self.sendErrorResponse(slot, 400, "Bad Request"),
                }
                return;
            } orelse {
                if (client.recv_offset >= max_request_size) {
                    self.sendErrorResponse(slot, 413, "Request Too Large");
                    return;
                }
                const capacity = recvStorage(client).len;
                if (client.recv_offset == capacity) {
                    ensureRecvCapacity(self, client, @min(max_request_size, capacity * 2)) catch {
                        self.sendErrorResponse(slot, 500, "Internal Server Error");
                        return;
                    };
                }
                self.submitRecv(slot) catch self.closeClient(slot);
                return;
            };

            // HTTP/1.0 has no chunks. There a reply in parts ends with the connection.
            client.chunked = !parsed.request.is_http_1_0;
            client.keep_alive = parsed.request.keep_alive;

            parsed.request.retry = client.request_len != 0;
            client.request_len = parsed.consumed_len;

            // Stage 2 zero-alloc: route handler allocations through the per-slot
            // bump arena. Reset before each call — guaranteed safe at this entry
            // point because `handleSend` calls `releaseClientResponse` on
            // send-complete *before* we re-enter `processBufferedRequest`. If
            // the slot's arena failed to pre-allocate (rare), fall back to the
            // parent allocator so we still respond rather than 500.
            const handler_allocator = ensureRequestArena(self, client) catch self.allocator;

            parsed.request.in_io_callback = in_io_callback;
            const response = self.handler(handler_allocator, parsed.request);
            if (response.outside_io) {
                std.debug.assert(in_io_callback);
                client.outside_io = true;
                return;
            }
            if (response.again) {
                self.submitPause(slot, again_delay_ns) catch self.closeClient(slot);
                return;
            }
            self.sendResponse(slot, response);
        }

        /// Also closes the connection, because the end of a bad request is not
        /// known. Kept open, the same bytes would be read as the next request.
        fn sendErrorResponse(self: *Self, slot: u8, status: u16, message: []const u8) void {
            self.clients[slot].keep_alive = false;
            self.sendResponse(slot, .{
                .status = status,
                .content_type = "text/plain",
                .body = message,
            });
        }

        /// The slot and its buffers stay lent to the backend until the last
        /// callback, which then calls `releaseClient`.
        fn closeClient(self: *Self, slot: u8) void {
            const client = &self.clients[slot];
            if (client.state != .open) return;
            // First, because callbacks may run in `closeFd` and `cancelPause`.
            client.state = .closing;
            const fd = client.fd;
            client.fd = -1;
            self.closeFd(fd);
            self.cancelPause(slot);
            self.releaseClient(slot);
        }

        /// Free a closing slot unless something still uses it.
        fn releaseClient(self: *Self, slot: u8) void {
            const client = &self.clients[slot];
            if (client.state != .closing) return;
            for ([_]*const ClientOp{ &client.recv_op, &client.send_op, &client.pause_op, &client.cancel_op }) |op| {
                if (op.in_flight) return;
            }
            var retained_recv_buf = client.recv_buf;
            if (client.recv_buf) |buf| if (buf.len > retained_recv_buf_limit) {
                self.allocator.free(buf);
                retained_recv_buf = null;
            };
            finishClientResponse(self, client);
            const retained_arena = client.request_arena;
            client.* = .{};
            client.recv_buf = retained_recv_buf;
            client.request_arena = retained_arena;
        }

        fn allocClientSlot(self: *Self) ?u8 {
            for (&self.clients, 0..) |*client, i| {
                if (client.state == .free) {
                    self.client_generations[i] +%= 1;
                    if (self.client_generations[i] == 0) self.client_generations[i] = 1;
                    return @intCast(i);
                }
            }
            return null;
        }

        fn beginOp(self: *Self, op: *ClientOp, slot: u8) void {
            std.debug.assert(!op.in_flight);
            op.server = self;
            op.slot = slot;
            op.gen = self.client_generations[slot];
            op.in_flight = true;
            self.ops_in_flight += 1;
        }

        fn endOp(self: *Self, op: *ClientOp) void {
            op.in_flight = false;
            self.ops_in_flight -= 1;
        }

        /// Returns whether the client is still there. If not, the slot may be
        /// free now, and the callback must not touch it any more.
        fn opCompleted(self: *Self, op: *ClientOp) bool {
            self.endOp(op);
            if (self.isLiveClient(op.slot, op.gen)) return true;
            self.releaseClient(op.slot);
            return false;
        }

        fn isLiveClient(self: *const Self, slot: u8, generation: u32) bool {
            return self.client_generations[slot] == generation and self.clients[slot].state == .open;
        }

        fn closeFd(self: *Self, fd: posix.fd_t) void {
            self.io.closeSocket(fd);
        }

        pub fn testCloseClientClosesSimSocketThroughContract() !void {
            const allocator = std.testing.allocator;
            var io = try IO.init(allocator, .{ .socket_capacity = 4 });
            defer io.deinit();

            const fds = try io.createSocketpair();
            var server = Self{
                .io = &io,
                .allocator = allocator,
            };
            server.clients[0].state = .open;
            server.clients[0].fd = fds[0];

            server.closeClient(0);
            try std.testing.expectError(error.SocketClosed, io.pushSocketRecvBytes(fds[0], "x"));
        }
    };
}

pub const ApiServer = ApiServerOf(RealIO);

test "closeClient closes SimIO socket through IO contract" {
    try ApiServerOf(@import("../io/sim_io.zig").SimIO).testCloseClientClosesSimSocketThroughContract();
}

// ── HTTP types ────────────────────────────────────────────

pub const Request = struct {
    method: []const u8,
    path: []const u8,
    body: []const u8 = "",
    cookie_sid: ?[]const u8 = null,
    authorization: ?[]const u8 = null,
    content_type: ?[]const u8 = null,
    keep_alive: bool = false,
    is_http_1_0: bool = false,
    in_io_callback: bool = false,
    retry: bool = false,
};

pub const Response = struct {
    status: u16 = 200,
    content_type: []const u8 = "application/json",
    body: []const u8 = "",
    owned_body: ?[]u8 = null, // if set, freed after send
    extra_headers: ?[]const u8 = null, // optional extra headers (e.g. Set-Cookie)
    owned_extra_headers: ?[]u8 = null, // if set, freed after send
    /// The request must wait for something. The server sends nothing, and gives
    /// it to the handler again in a moment. The other fields are not used.
    again: bool = false,
    /// Retry at the top of the event loop, outside completion dispatch.
    outside_io: bool = false,
    /// If set, it makes the body, and the server frees it.
    stream: ?*BodyStream = null,
};

pub const ApiClient = struct {
    state: State = .free,
    /// Only while `open`.
    fd: posix.fd_t = -1,
    /// Run the handler or continue its stream after the current I/O dispatch.
    outside_io: bool = false,
    /// The socket that it came from.
    listener: ?*const anyopaque = null,
    recv_buf: ?[]u8 = null,
    recv_inline: [recv_buf_size]u8 = undefined,
    recv_offset: usize = 0,
    parser: Parser = .{},
    body_len: usize = 0,
    /// The request that is being answered, at the start of the buffer. It stays
    /// there until the answer is sent, because the handler and the answer use
    /// its bytes.
    request_len: usize = 0,
    header_buf: ?[]u8 = null,
    header_inline: [header_buf_size]u8 = undefined,
    header_is_heap: bool = false,
    header_offset: usize = 0,
    body: []const u8 = "",
    owned_body: ?[]u8 = null,
    body_offset: usize = 0,
    keep_alive: bool = false,
    /// Makes the body in parts.
    stream: ?*BodyStream = null,
    /// The reply of `stream`, until its header is sent.
    stream_response: ?Response = null,
    chunked: bool = true,
    send_iov: [2]posix.iovec_const = undefined,
    send_msg: posix.msghdr_const = std.mem.zeroes(posix.msghdr_const),
    /// Per-slot tiered bump arena for response building (Stage 2 zero-alloc
    /// plan). The 256 KiB slab is pre-allocated at server init via
    /// `preallocateRequestArenas`; allocations beyond the slab spill to
    /// the parent allocator up to `request_arena_capacity`. Reset between
    /// requests; retained across slot reuse like `recv_buf`. See
    /// `STYLE.md` Memory section + `src/rpc/scratch.zig`.
    request_arena: ?scratch.TieredArena = null,
    /// Embedded per-slot recv/send tracker structs (Pattern #1 in
    /// `STYLE.md`: single Completion per long-lived slot for serial
    /// state machines). Replaces the prior `allocator.create(ClientOp)`
    /// per recv/send — this slot has at most one in-flight recv and at
    /// most one in-flight send at any time, so static storage suffices.
    recv_op: ClientOp = .{},
    send_op: ClientOp = .{},
    /// For the wait until the next pass of the event loop, never during a send.
    pause_op: ClientOp = .{},
    /// Ends `pause_op` when the client is closed.
    cancel_op: ClientOp = .{},

    /// A `closing` slot has no socket any more, but the backend still uses its
    /// operations and buffers, so it takes no new client.
    const State = enum { free, open, closing };

    pub fn occupied(self: *const ApiClient) bool {
        return self.state != .free;
    }
};

const ParsedRequest = struct {
    request: Request,
    consumed_len: usize,
};

fn recvStorage(client: *ApiClient) []u8 {
    return if (client.recv_buf) |buf| buf else client.recv_inline[0..];
}

fn recvData(client: *ApiClient) []u8 {
    return recvStorage(client)[0..client.recv_offset];
}

/// Moves what came after the answered request to the start of the buffer.
fn dropRequest(client: *ApiClient) void {
    const rest = recvData(client)[client.request_len..];
    std.mem.copyForwards(u8, recvStorage(client)[0..rest.len], rest);
    client.recv_offset = rest.len;
    client.parser = .{};
    client.body_len = 0;
    client.request_len = 0;
}

fn ensureRecvCapacity(self: anytype, client: *ApiClient, min_capacity: usize) !void {
    if (min_capacity > max_request_size) return error.RequestTooLarge;
    if (min_capacity <= recvStorage(client).len) return;

    if (client.recv_buf) |buf| {
        client.recv_buf = try self.allocator.realloc(buf, min_capacity);
        return;
    }

    const new_capacity = @max(min_capacity, recv_buf_size * 2);
    const new_buf = try self.allocator.alloc(u8, new_capacity);
    @memcpy(new_buf[0..client.recv_offset], client.recv_inline[0..client.recv_offset]);
    client.recv_buf = new_buf;
}

/// Decode in place. Chunk framing is always before the bytes it describes,
/// so the destination can only move backwards. Keep the wire length for
/// dropRequest, including any trailers, separate from the decoded length.
fn requestBody(context: *anyopaque, bytes: []const u8) !void {
    const client: *ApiClient = @ptrCast(@alignCast(context));
    const start = client.parser.head_len + client.body_len;
    const dest = recvStorage(client)[start..][0..bytes.len];
    if (dest.ptr != bytes.ptr) std.mem.copyForwards(u8, dest, bytes);
    client.body_len += bytes.len;
}

fn readRequest(client: *ApiClient) !?ParsedRequest {
    const parser = &client.parser;
    const data = recvData(client);
    if (parser.head_len == 0) {
        _ = try parser.readHead(.request, data[parser.consumed..]);
        if (parser.head_len == 0) return null;
        try http_text.validateTransferEncoding(data[0..parser.head_len]);
        if ((parser.remainingLength() orelse 0) > max_request_size - parser.head_len)
            return error.RequestTooLarge;
    }
    // A handler can ask to be called again for the same request.
    if (!parser.done) _ = try parser.readBody(data[parser.consumed..], client, requestBody);
    if (!parser.done) return null;
    const headers = data[0..parser.head_len];
    const path = parser.target(headers);
    return .{
        .request = .{
            .method = parser.method(),
            .path = path,
            .authorization = if (std.mem.eql(u8, path, "/metrics")) http_text.findHeader(headers, "authorization") else null,
            .body = data[parser.head_len..][0..client.body_len],
            .cookie_sid = auth.extractSidFromHeaders(headers),
            .content_type = http_text.findHeader(headers, "content-type"),
            .keep_alive = parser.keepAlive(),
            .is_http_1_0 = parser.isHttp10(),
        },
        .consumed_len = parser.consumed,
    };
}

fn defaultHandler(_: std.mem.Allocator, request: Request) Response {
    _ = request;
    return .{ .status = 404, .body = "{\"error\":\"not found\"}" };
}

pub fn responseHeaderLength(response: Response, keep_alive: bool) usize {
    return std.fmt.count("HTTP/1.1 {} {s}\r\nContent-Type: {s}\r\nContent-Length: {}\r\nConnection: {s}\r\n", .{
        response.status,
        statusText(response.status),
        response.content_type,
        response.body.len,
        if (keep_alive) "keep-alive" else "close",
    }) + if (response.extra_headers) |hdrs| hdrs.len + 2 else 2;
}

pub fn writeResponseHeader(dest: []u8, response: Response, keep_alive: bool) ![]u8 {
    var writer = std.Io.Writer.fixed(dest);
    try writer.print("HTTP/1.1 {} {s}\r\nContent-Type: {s}\r\nContent-Length: {}\r\nConnection: {s}\r\n", .{
        response.status,
        statusText(response.status),
        response.content_type,
        response.body.len,
        if (keep_alive) "keep-alive" else "close",
    });
    if (response.extra_headers) |hdrs| {
        try writer.writeAll(hdrs);
    }
    try writer.writeAll("\r\n");
    return dest[0..writer.end];
}

fn writeStreamHeader(writer: *std.Io.Writer, response: Response, chunked: bool, keep_alive: bool) !void {
    try writer.print("HTTP/1.1 {} {s}\r\nContent-Type: {s}\r\n{s}Connection: {s}\r\n{s}\r\n", .{
        response.status,
        statusText(response.status),
        response.content_type,
        if (chunked) "Transfer-Encoding: chunked\r\n" else "",
        if (keep_alive) "keep-alive" else "close",
        response.extra_headers orelse "",
    });
}

/// Pre-allocate per-slot request arenas (Stage 2 zero-alloc plan).  Called
/// once during `initAt`/`initWithFds`.  Slots whose
/// pre-allocation fails (rare; only on parent-allocator OOM at startup)
/// are left null; `ensureRequestArena` lazy-inits them on first request.
fn preallocateRequestArenas(server: anytype) void {
    for (&server.clients) |*client| {
        client.request_arena = scratch.TieredArena.init(
            server.allocator,
            request_arena_slab,
            request_arena_capacity,
        ) catch null;
    }
}

/// Lazy-initialize the per-client request arena (idempotent across slot
/// reuse — server init pre-allocates the slab when possible, so this
/// path runs only when a slot's slab failed to pre-alloc). Reset on each
/// call; the caller must ensure the previous response's send has fully
/// drained — which is guaranteed at the `processBufferedRequest` entry
/// point because `handleSend` calls `releaseClientResponse` on
/// send-complete *before* re-entering `processBufferedRequest`.
fn ensureRequestArena(self: anytype, client: *ApiClient) !std.mem.Allocator {
    if (client.request_arena) |*arena| {
        arena.reset();
        arena.spill_available = &self.spill_available;
        return arena.allocator();
    }
    client.request_arena = try scratch.TieredArena.init(
        self.allocator,
        request_arena_slab,
        request_arena_capacity,
    );
    client.request_arena.?.spill_available = &self.spill_available;
    return client.request_arena.?.allocator();
}

/// True if `slice` is owned by the slot arena (slab or live spill chain).
/// Arena-owned slices are reclaimed by `arena.reset()`; non-arena owned
/// response memory is assumed to belong to the server parent allocator.
fn ownedBodyManagedByArena(client: *const ApiClient, slice: []const u8) bool {
    if (client.request_arena) |arena| {
        return arena.ownsSlice(slice);
    }
    return false;
}

fn releaseOwnedResponseBody(allocator: std.mem.Allocator, client: *ApiClient) void {
    if (client.owned_body) |owned| {
        // Arena-backed bodies (slab or spill) are released by the next
        // arena.reset() — never free them through the parent allocator.
        if (!ownedBodyManagedByArena(client, owned)) allocator.free(owned);
    }
    client.owned_body = null;
}

fn advanceSendProgress(client: *ApiClient, sent: usize) !bool {
    if (sent == 0) return error.InvalidSendLength;
    const header = client.header_buf orelse return error.NoSendBuffer;
    if (client.header_offset > header.len or client.body_offset > client.body.len) {
        return error.InvalidSendLength;
    }

    const header_remaining = header.len - client.header_offset;
    if (sent < header_remaining) {
        client.header_offset += sent;
        return false;
    }

    client.header_offset = header.len;
    const body_sent = sent - header_remaining;
    const body_remaining = client.body.len - client.body_offset;
    if (body_sent > body_remaining) return error.InvalidSendLength;
    client.body_offset += body_sent;
    return client.header_offset == header.len and client.body_offset == client.body.len;
}

/// Only after the final send or close. sendResponse also clears old
/// response fields while the new response already owns arena bytes.
fn finishClientResponse(self: anytype, client: *ApiClient) void {
    releaseClientResponse(self, client);
    if (client.request_arena) |*arena| arena.reset();
}

fn releaseClientResponse(self: anytype, client: *ApiClient) void {
    if (client.header_is_heap) {
        if (client.header_buf) |buf| self.allocator.free(buf);
    }
    client.header_buf = null;
    client.header_is_heap = false;
    client.header_offset = 0;
    client.body = "";
    client.body_offset = 0;
    if (client.stream) |stream| stream.deinit();
    client.stream = null;
    client.stream_response = null;
    releaseOwnedResponseBody(self.allocator, client);
}

fn statusText(status: u16) []const u8 {
    return switch (status) {
        200 => "OK",
        202 => "Accepted",
        400 => "Bad Request",
        403 => "Forbidden",
        404 => "Not Found",
        405 => "Method Not Allowed",
        409 => "Conflict",
        410 => "Gone",
        413 => "Request Too Large",
        415 => "Unsupported Media Type",
        500 => "Internal Server Error",
        501 => "Not Implemented",
        503 => "Service Unavailable",
        else => "Unknown",
    };
}

// ── Tests ─────────────────────────────────────────────────

test "every status that the API sends has a reason" {
    for ([_]u16{ 200, 202, 400, 403, 404, 405, 409, 410, 413, 415, 500, 501, 503 }) |status| {
        try std.testing.expect(!std.mem.eql(u8, "Unknown", statusText(status)));
    }
}

test "RPC parser keeps HTTP request fields intact at every split" {
    const head = "POST /api/v2/torrents/add?x=y HTTP/1.1\r\n" ++
        "Cookie: other=42; SID=abc\r\nContent-Type: multipart/form-data; boundary=abc\r\n" ++
        "Connection: keep-alive, close\r\nContent-Length: 5\r\n\r\n";
    const data = head ++ "hello";
    for (0..data.len) |split| {
        var client = ApiClient{ .recv_offset = split };
        @memcpy(client.recv_inline[0..split], data[0..split]);
        try std.testing.expect(try readRequest(&client) == null);
        @memcpy(client.recv_inline[split..data.len], data[split..]);
        client.recv_offset = data.len;
        const req = (try readRequest(&client)).?.request;
        try std.testing.expectEqualStrings("POST", req.method);
        try std.testing.expectEqualStrings("/api/v2/torrents/add?x=y", req.path);
        try std.testing.expectEqualStrings("abc", req.cookie_sid.?);
        try std.testing.expectEqualStrings("multipart/form-data; boundary=abc", req.content_type.?);
        try std.testing.expectEqualStrings("hello", req.body);
        try std.testing.expect(!req.keep_alive);
    }
}

test "parse HTTP request without fields" {
    const data = "GET / HTTP/1.1\r\n\r\n";
    var client = ApiClient{ .recv_offset = data.len };
    @memcpy(client.recv_inline[0..data.len], data);
    const req = (try readRequest(&client)).?.request;
    try std.testing.expectEqualStrings("GET", req.method);
    try std.testing.expectEqualStrings("/", req.path);
    try std.testing.expect(req.content_type == null);
    try std.testing.expect(req.keep_alive);
}

test "api server init and deinit" {
    var test_io = backend.initOneshot(std.testing.allocator) catch return error.SkipZigTest;
    defer test_io.deinit();
    var server = ApiServer.init(std.testing.allocator, &test_io, "127.0.0.1", 0) catch return error.SkipZigTest;
    defer server.deinit();
}

test "api server handles request via io_uring" {
    var test_io = backend.initOneshot(std.testing.allocator) catch return error.SkipZigTest;
    defer test_io.deinit();
    var server = ApiServer.init(std.testing.allocator, &test_io, "127.0.0.1", 0) catch return error.SkipZigTest;
    defer server.deinit();

    // Get the actual port
    var addr: posix.sockaddr = undefined;
    var addr_len: posix.socklen_t = @sizeOf(posix.sockaddr);
    try posix.getsockname(server.listenFd(), &addr, &addr_len);
    const listen_addr = net.Address{ .any = addr };
    const port = listen_addr.getPort();

    server.setHandler(struct {
        fn handle(_: std.mem.Allocator, request: Request) Response {
            if (std.mem.eql(u8, request.path, "/api/v2/app/webapiVersion")) {
                return .{ .body = "\"2.9.3\"" };
            }
            return .{ .status = 404, .body = "{\"error\":\"not found\"}" };
        }
    }.handle);

    // Submit accept
    server.submitAccept() catch return;

    // Connect a test client (using net since this is the test side)
    const client_fd = try posix.socket(posix.AF.INET, posix.SOCK.STREAM | posix.SOCK.CLOEXEC, posix.IPPROTO.TCP);
    defer posix.close(client_fd);

    const connect_addr = try net.Address.parseIp4("127.0.0.1", port);
    try posix.connect(client_fd, &connect_addr.any, connect_addr.getOsSockLen());

    // Send HTTP request
    const request_bytes = "GET /api/v2/app/webapiVersion HTTP/1.1\r\nHost: localhost\r\n\r\n";
    _ = try posix.write(client_fd, request_bytes);

    // Poll the server until the response arrives on `client_fd`.
    pollServerUntilReadable(&server, client_fd);

    // Read response
    var response_buf: [4096]u8 = undefined;
    const n = try posix.read(client_fd, &response_buf);
    const response = response_buf[0..n];

    try std.testing.expect(std.mem.startsWith(u8, response, "HTTP/1.1 200 OK"));
    try std.testing.expect(std.mem.indexOf(u8, response, "\"2.9.3\"") != null);
}

fn pollServerUntilReadable(server: *ApiServer, client_fd: posix.fd_t) void {
    var iterations: u32 = 0;
    while (iterations < 500) : (iterations += 1) {
        _ = server.poll() catch break;
        var pfd = [_]std.posix.pollfd{.{ .fd = client_fd, .events = posix.POLL.IN, .revents = 0 }};
        const ready = std.posix.poll(&pfd, 0) catch 0;
        if (ready > 0 and (pfd[0].revents & posix.POLL.IN) != 0) break;
        thread.sleep(1 * std.time.ns_per_ms);
    }
}

test "api server keeps HTTP/1.1 connection alive for sequential requests" {
    var test_io = backend.initOneshot(std.testing.allocator) catch return error.SkipZigTest;
    defer test_io.deinit();
    var server = ApiServer.init(std.testing.allocator, &test_io, "127.0.0.1", 0) catch return error.SkipZigTest;
    defer server.deinit();

    var addr: posix.sockaddr = undefined;
    var addr_len: posix.socklen_t = @sizeOf(posix.sockaddr);
    try posix.getsockname(server.listenFd(), &addr, &addr_len);
    const listen_addr = net.Address{ .any = addr };
    const port = listen_addr.getPort();

    server.setHandler(struct {
        fn handle(_: std.mem.Allocator, request: Request) Response {
            _ = request;
            return .{ .body = "\"2.9.3\"" };
        }
    }.handle);

    server.submitAccept() catch return;

    const client_fd = try posix.socket(posix.AF.INET, posix.SOCK.STREAM | posix.SOCK.CLOEXEC, posix.IPPROTO.TCP);
    defer posix.close(client_fd);

    const connect_addr = try net.Address.parseIp4("127.0.0.1", port);
    try posix.connect(client_fd, &connect_addr.any, connect_addr.getOsSockLen());

    const request_bytes = "GET /api/v2/app/webapiVersion HTTP/1.1\r\nHost: localhost\r\n\r\n";
    _ = try posix.write(client_fd, request_bytes);

    pollServerUntilReadable(&server, client_fd);

    var response_buf: [4096]u8 = undefined;
    const n1 = try posix.read(client_fd, &response_buf);
    const response1 = response_buf[0..n1];
    try std.testing.expect(std.mem.indexOf(u8, response1, "Connection: keep-alive") != null);

    _ = try posix.write(client_fd, request_bytes);
    pollServerUntilReadable(&server, client_fd);

    const n2 = try posix.read(client_fd, &response_buf);
    const response2 = response_buf[0..n2];
    try std.testing.expect(std.mem.startsWith(u8, response2, "HTTP/1.1 200 OK"));
    try std.testing.expect(std.mem.indexOf(u8, response2, "\"2.9.3\"") != null);
}

test "a bad content length gets one 400 and closes the connection" {
    for ([_][]const u8{ "x", "-1", "", "1\r\nContent-Length: 2" }) |length| {
        var test_io = backend.initOneshot(std.testing.allocator) catch return error.SkipZigTest;
        defer test_io.deinit();
        var server = ApiServer.init(std.testing.allocator, &test_io, "127.0.0.1", 0) catch return error.SkipZigTest;
        defer server.deinit();

        var addr: posix.sockaddr = undefined;
        var addr_len: posix.socklen_t = @sizeOf(posix.sockaddr);
        try posix.getsockname(server.listenFd(), &addr, &addr_len);
        try server.submitAccept();

        const client_fd = try posix.socket(posix.AF.INET, posix.SOCK.STREAM | posix.SOCK.CLOEXEC, posix.IPPROTO.TCP);
        defer posix.close(client_fd);
        try posix.connect(client_fd, &addr, addr_len);

        // The first request is good, so the connection is kept alive. It has
        // no headers, which once crashed the daemon.
        var request_buf: [256]u8 = undefined;
        const requests = try std.fmt.bufPrint(
            &request_buf,
            "GET / HTTP/1.1\r\n\r\nPOST / HTTP/1.1\r\nContent-Length: {s}\r\n\r\n",
            .{length},
        );
        _ = try posix.write(client_fd, requests);
        for (0..40) |_| {
            _ = try server.poll();
            thread.sleep(std.time.ns_per_ms);
        }

        var response_buf: [4096]u8 = undefined;
        const responses = response_buf[0..try posix.read(client_fd, &response_buf)];
        try std.testing.expectEqual(2, std.mem.count(u8, responses, "HTTP/1.1 "));
        try std.testing.expectEqual(1, std.mem.count(u8, responses, "HTTP/1.1 400 Bad Request"));
        try std.testing.expect(server.clients[0].fd < 0);
    }
}

test "advanceSendProgress tracks partial sends" {
    var header = [_]u8{ 'h', 'e' };
    var client = ApiClient{
        .header_buf = header[0..],
        .body = "llo",
    };

    try std.testing.expect(!(try advanceSendProgress(&client, 2)));
    try std.testing.expectEqual(@as(usize, 2), client.header_offset);
    try std.testing.expectEqual(@as(usize, 0), client.body_offset);
    try std.testing.expect(try advanceSendProgress(&client, 3));
    try std.testing.expectEqual(@as(usize, 2), client.header_offset);
    try std.testing.expectEqual(@as(usize, 3), client.body_offset);
}

test "advanceSendProgress rejects invalid completions" {
    var header = [_]u8{ 'a', 'b' };
    var client = ApiClient{
        .header_buf = header[0..],
        .body = "c",
    };

    try std.testing.expectError(error.InvalidSendLength, advanceSendProgress(&client, 0));
    try std.testing.expectError(error.InvalidSendLength, advanceSendProgress(&client, 4));
    client.header_buf = null;
    try std.testing.expectError(error.NoSendBuffer, advanceSendProgress(&client, 1));
}

test "a failed accept is repeated only while the server listens" {
    var server: ApiServer = undefined;
    var completion: io_interface.Completion = .{};
    server.ops_in_flight = 1;
    var listener: ApiServer.Listener = .{ .server = &server, .fd = 0 };
    const failed: io_interface.Result = .{ .accept = error.InvalidArgument };
    try std.testing.expectEqual(.rearm, ApiServer.apiAcceptComplete(&listener, &completion, failed));
    listener.fd = -1;
    try std.testing.expectEqual(.disarm, ApiServer.apiAcceptComplete(&listener, &completion, failed));
    try std.testing.expectEqual(0, server.ops_in_flight);
}

test "finishing a response releases its spill before slot reuse" {
    const server = .{ .allocator = std.testing.allocator };
    var client: ApiClient = .{ .request_arena = try scratch.TieredArena.init(std.testing.allocator, 32, 256) };
    defer client.request_arena.?.deinit();
    client.owned_body = try client.request_arena.?.allocator().alloc(u8, 128);
    finishClientResponse(&server, &client);
    try std.testing.expect(client.owned_body == null);
    try std.testing.expectEqual(0, client.request_arena.?.used_bytes);
    try std.testing.expect(client.request_arena.?.spill_head == null);
}

test "runtime metrics receive the authorization header only for the scrape path" {
    for ([_][]const u8{ "/metrics", "/api/v2/app/version" }, 0..) |path, i| {
        var client = ApiClient{};
        const data = try std.fmt.bufPrint(&client.recv_inline, "GET {s} HTTP/1.1\r\nAuthorization: Bearer test\r\n\r\n", .{path});
        client.recv_offset = data.len;
        const req = (try readRequest(&client)).?.request;
        if (i == 0) try std.testing.expectEqualStrings("Bearer test", req.authorization.?) else try std.testing.expectEqual(null, req.authorization);
    }
}
