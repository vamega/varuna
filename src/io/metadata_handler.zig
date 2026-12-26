const proxy_tls = @import("proxy_tls.zig");
const proxy_mod = @import("proxy.zig");
const std = @import("std");
const posix = @import("posix_compat");
const net = @import("net_compat");
const linux = std.os.linux;
const log = @import("logging").scoped(.metadata_handler);

const types = @import("types.zig");

const ut_metadata = @import("../net/ut_metadata.zig");
const metadata_progress = @import("../net/metadata_progress.zig");
const ext = @import("../net/extensions.zig");
const pw = @import("../net/peer_wire.zig");
const mse = @import("../crypto/mse.zig");
const Random = @import("../runtime/random.zig").Random;

const io_interface = @import("io_interface.zig");
const bound_socket = @import("bound_socket.zig");
const backend = @import("backend.zig");
const RealIO = backend.RealIO;
const SocketSetupStage = types.SocketSetupStage;
const Transport = types.Transport;
const utp_handler = @import("utp_handler.zig");

/// Async BEP 9 metadata fetch state machine, parameterised over the IO
/// backend.
///
/// Downloads the info dictionary from peers using the ut_metadata extension
/// (BEP 9). Manages up to `max_slots` concurrent peer connections, each
/// running through a handshake -> extension handshake -> piece request/recv
/// state machine. Every connection collects its own copy, because only the
/// hash of a whole copy tells whether a peer lied: with a shared one, a single
/// liar would spoil the pieces of the honest peers. A peer that makes no
/// progress for `patience_s` makes room for the next one.
///
/// A peer is asked over TCP first, and over uTP if it cannot be reached that way.
/// `transport_disposition` can forbid either. uTP needs an event loop, which also
/// has the limits and the ban list; without one there is only TCP.
///
/// Daemon callers continue to write `AsyncMetadataFetch` (the
/// `AsyncMetadataFetchOf(RealIO)` alias declared below). Sim tests
/// instantiate `AsyncMetadataFetchOf(SimIO)` directly so the same state
/// machine drives against `EventLoopOf(SimIO)` for fault-injection
/// harnesses.
///
/// Lifecycle:
///   1. `create()` -- heap-allocates the state machine.
///   2. `start()` -- begins connecting to the first batch of peers.
///   3. Event loop calls `tick()` on every pass. Callers may `addPeers()`.
///   4. `on_complete` fires once: with the raw bytes when a copy is verified,
///      or without when no peer is left.
///   5. Caller calls `destroy()` to free resources, also from `on_complete`.
pub fn AsyncMetadataFetchOf(comptime IO: type) type {
    return struct {
        const Self = @This();
        const EventLoop = @import("event_loop.zig").EventLoopOf(IO);

        allocator: std.mem.Allocator,
        io: *IO,
        info_hash: [20]u8,
        /// If the metadata must have this hash, of which `info_hash` is the start.
        info_hash_v2: ?[32]u8 = null,
        peer_id: [20]u8,
        port: u16,
        is_private: bool,

        /// Borrowed.
        event_loop: ?*EventLoop = null,
        /// Borrowed, as for all other peer connections.
        source: ?*bound_socket.Source = null,
        proxy: ?proxy_mod.Proxy = null,
        /// As for all other peer connections. A mode that starts with an MSE
        /// handshake needs `random`, which is borrowed.
        encryption_mode: mse.EncryptionMode = .disabled,
        random: ?*Random = null,

        peers: std.ArrayList(net.Address),
        /// Peers to try once more, in another way.
        retries: std.ArrayList(Dial) = .empty,
        /// Those that took a connection over uTP, each once.
        utp_peers: std.ArrayList(net.Address) = .empty,
        /// While dials over uTP must fail, instead of waiting for the UDP socket.
        udp_failed: bool = false,
        next_peer_idx: u32 = 0,
        peers_attempted: u32 = 0,
        peers_with_metadata: u32 = 0,

        slots: [max_slots]Slot = @as([max_slots]Slot, @splat(.{})),
        active_slots: u8 = 0,

        done: bool = false,
        destroy_requested: bool = false,
        /// Decremented once this is gone, which can be long after `destroy`.
        ending_count: ?*usize = null,
        lifecycle_depth: u32 = 0,
        result_bytes: ?[]const u8 = null,
        on_complete: ?*const fn (*Self) void = null,
        caller_ctx: ?*anyopaque = null,

        pub const max_slots: u8 = 3;
        /// Seconds that a peer may take to connect, for each handshake, and for
        /// each metadata piece.
        pub const patience_s: i64 = 10;

        // recv_buf must be large enough for the BT handshake (68 bytes),
        // extension handshake messages (typically < 1 KiB), and ut_metadata
        // data messages (up to 16 KiB piece + bencoded header + BT framing).
        // 32 KiB covers all cases with room for partial reads.
        const recv_buf_size: usize = 32768;

        // send_buf must hold the largest message we send: a BT handshake (68 bytes),
        // or an extension handshake / ut_metadata request (typically < 256 bytes).
        const send_buf_size: usize = 512;

        const Dial = struct { peer_idx: u32, transport: Transport, is_plaintext: bool };

        pub const SlotState = enum {
            free,
            socket_creating,
            connecting,
            mse_handshake,
            handshake_send,
            handshake_recv,
            ext_handshake_send,
            ext_handshake_recv,
            piece_request_send,
            piece_recv,
        };

        pub const Slot = struct {
            state: SlotState = .free,
            transport: Transport = .tcp,
            fd: posix.fd_t = -1,
            /// The connection over uTP, which has no `fd` and no operations.
            utp_slot: ?u16 = null,
            /// Where the next bytes from uTP go.
            wants: []u8 = &.{},
            peer_idx: u32 = 0,
            ut_metadata_id: u8 = 0,
            current_piece: ?u32 = null,
            /// When `tick` first saw the slot without progress.
            waiting_since: ?i64 = null,
            /// What this peer has sent of the info dictionary.
            assembler: ?ut_metadata.MetadataAssembler = null,
            is_plaintext: bool = false,
            /// Whether this is the second connection, because of `needsNewKey`.
            has_new_key: bool = false,
            /// Until the MSE handshake is over.
            mse_handshake: ?*mse.MseInitiatorHandshake = null,
            crypto: mse.PeerCrypto = .plaintext,

            // Buffers are heap-allocated to avoid bloating the struct.
            // Allocated on slot activation, freed on slot release.
            send_buf: ?[]u8 = null,
            unsent: []const u8 = &.{},
            recv_buf: ?[]u8 = null,
            recv_len: u32 = 0,

            // For handshake recv, we need exactly 68 bytes.
            // For message recv, we first read the 4-byte length header,
            // then the message body.
            recv_expected: u32 = 0,
            // When true, we are reading a 4-byte BT message length prefix.
            reading_msg_header: bool = false,
            // Count of non-extension messages skipped while waiting for
            // the extension handshake reply.
            msgs_skipped: u32 = 0,

            /// Caller-owned completion for the slot's in-flight io op.
            /// Only one op is in flight per slot at a time (the state
            /// machine is fully serial), so a single completion suffices.
            completion: io_interface.Completion = .{},
            opening: bound_socket.Opening = .{},
            proxy_tls: ?*proxy_tls.Tunnel = null,
            proxy_handshake: proxy_mod.Handshake = .{},
            cancel_completion: io_interface.Completion = .{},
            op_in_flight: bool = false,
            cancel_in_flight: bool = false,
            closing: bool = false,
            socket_setup_stage: SocketSetupStage = .none,
            socket_setup_optval: [16]u8 = undefined,

            fn isConnecting(self: *const Slot) bool {
                return self.state == .socket_creating or self.state == .connecting;
            }
        };

        /// Create a heap-allocated AsyncMetadataFetch.
        pub fn create(
            allocator: std.mem.Allocator,
            io: *IO,
            info_hash: [20]u8,
            peer_id: [20]u8,
            port: u16,
            is_private: bool,
            peers: []const net.Address,
            on_complete: ?*const fn (*Self) void,
            caller_ctx: ?*anyopaque,
        ) !*Self {
            var owned_peers: std.ArrayList(net.Address) = .empty;
            errdefer owned_peers.deinit(allocator);
            try owned_peers.appendSlice(allocator, peers);

            const self = try allocator.create(Self);
            self.* = .{
                .allocator = allocator,
                .io = io,
                .info_hash = info_hash,
                .peer_id = peer_id,
                .port = port,
                .is_private = is_private,
                .peers = owned_peers,
                .on_complete = on_complete,
                .caller_ctx = caller_ctx,
            };
            return self;
        }

        /// Begin connecting to the first batch of peers.
        pub fn start(self: *Self) void {
            self.enterLifecycle();
            self.leaveLifecycle();
        }

        /// Try these peers too. The caller must not add a peer twice.
        pub fn addPeers(self: *Self, peers: []const net.Address) !void {
            if (self.done) return;
            try self.peers.appendSlice(self.allocator, peers);
            self.start();
        }

        /// Give up on peers that keep us waiting. `now` is in seconds.
        pub fn tick(self: *Self, now: i64) void {
            if (self.done) return;
            self.enterLifecycle();
            defer self.leaveLifecycle();
            for (&self.slots, 0..) |*slot, i| {
                if (slot.state == .free or slot.closing) continue;
                const since = slot.waiting_since orelse {
                    slot.waiting_since = now;
                    continue;
                };
                if (now - since < patience_s) continue;
                log.debug("metadata peer timed out", .{ .address = self.peers.items[slot.peer_idx], .state = @tagName(slot.state) });
                self.releaseSlot(@intCast(i));
            }
        }

        // ── What the event loop tells ─────────────────────────

        /// The slot that has this uTP connection.
        pub fn slotOfUtp(self: *const Self, utp_slot: u16) ?u8 {
            for (&self.slots, 0..) |*slot, i| {
                if (slot.utp_slot == utp_slot) return @intCast(i);
            }
            return null;
        }

        pub fn utpConnected(self: *Self, slot_idx: u8) void {
            self.enterLifecycle();
            defer self.leaveLifecycle();
            self.noteUtpPeer(self.peers.items[self.slots[slot_idx].peer_idx]);
            self.onConnectComplete(&self.slots[slot_idx], slot_idx, 0);
        }

        fn noteUtpPeer(self: *Self, address: net.Address) void {
            for (self.utp_peers.items) |known| if (known.eql(address)) return;
            self.utp_peers.append(self.allocator, address) catch {};
        }

        /// Returns how many bytes it took.
        pub fn utpReceived(self: *Self, slot_idx: u8, data: []const u8) usize {
            self.enterLifecycle();
            defer self.leaveLifecycle();
            const slot = &self.slots[slot_idx];
            const n = @min(slot.wants.len, data.len);
            if (n == 0) return 0;
            @memcpy(slot.wants[0..n], data[0..n]);
            slot.wants = &.{};
            self.onRecvComplete(slot, slot_idx, @intCast(n));
            return n;
        }

        /// The peer ended the connection, or did not answer.
        pub fn utpEnded(self: *Self, slot_idx: u8) void {
            self.enterLifecycle();
            defer self.leaveLifecycle();
            log.debug("metadata uTP connection ended", .{
                .address = self.peers.items[self.slots[slot_idx].peer_idx],
                .state = self.slots[slot_idx].state,
            });
            self.releaseSlot(slot_idx);
        }

        /// The UDP socket is gone, and its connections with it. That says nothing
        /// about the peers.
        pub fn utpStopped(self: *Self) void {
            self.retryTransport(.utp);
        }

        /// Existing TCP attempts used the old interface. Retry them with the
        /// same peers once their old socket operations have completed.
        /// The event loop retires uTP connections when it shuts its UDP socket.
        pub fn sourceChanged(self: *Self, port: u16) void {
            self.port = port;
            self.retryTransport(.tcp);
        }

        fn retryTransport(self: *Self, transport: Transport) void {
            self.enterLifecycle();
            defer self.leaveLifecycle();
            for (&self.slots, 0..) |*slot, i| {
                if (slot.state == .free or slot.closing or slot.transport != transport) continue;
                self.retries.append(self.allocator, .{ .peer_idx = slot.peer_idx, .transport = transport, .is_plaintext = slot.is_plaintext }) catch {};
                // So `releaseSlot` finds no other way to go on.
                slot.closing = true;
                self.releaseSlot(@intCast(i));
            }
        }

        /// Whether a dial waits for a UDP socket.
        pub fn wantsUdp(self: *const Self) bool {
            if (!self.waitsForUdp() or !self.mayDialNow()) return false;
            if (self.next_peer_idx < self.peers.items.len and self.firstTransport() == .utp) return true;
            for (self.retries.items) |dial| {
                if (dial.transport == .utp) return true;
            }
            return false;
        }

        /// There will be no UDP socket now.
        pub fn giveUpUdp(self: *Self) void {
            self.enterLifecycle();
            defer self.leaveLifecycle();
            self.udp_failed = true;
            defer self.udp_failed = false;
            if (!self.done) self.fillSlots();
        }

        pub fn dropBannedPeers(self: *Self) void {
            self.enterLifecycle();
            defer self.leaveLifecycle();
            for (&self.slots, 0..) |*slot, i| {
                if (slot.state != .free and self.isBanned(slot.peer_idx)) self.releaseSlot(@intCast(i));
            }
        }

        /// The connections that do not exist yet.
        pub fn halfOpenCount(self: *const Self) u32 {
            var n: u32 = 0;
            for (&self.slots) |*slot| n += @intFromBool(slot.isConnecting());
            return n;
        }

        /// The copy that is most complete, for display.
        pub fn progress(self: *const Self) metadata_progress.FetchProgress {
            var best: metadata_progress.FetchProgress = .{
                .state = .connecting,
                .peers_attempted = self.peers_attempted,
                .peers_with_metadata = self.peers_with_metadata,
                .peers_active = self.active_slots,
            };
            for (&self.slots) |*slot| {
                const assembler = &(slot.assembler orelse continue);
                if (assembler.piece_count == 0 or assembler.pieces_received < best.pieces_received) continue;
                best.state = .downloading;
                best.metadata_size = assembler.total_size;
                best.pieces_received = assembler.pieces_received;
                best.pieces_total = assembler.piece_count;
            }
            return best;
        }

        /// Recover the slot index for a callback firing on `slot.completion`.
        fn slotIdxFor(self: *const Self, slot: *const Slot) u8 {
            const offset = @intFromPtr(slot) - @intFromPtr(&self.slots[0]);
            return @intCast(offset / @sizeOf(Slot));
        }

        fn metadataSocketComplete(
            userdata: ?*anyopaque,
            completion: *io_interface.Completion,
            result: io_interface.Result,
        ) io_interface.CallbackAction {
            const self: *Self = @ptrCast(@alignCast(userdata.?));
            self.enterLifecycle();
            defer self.leaveLifecycle();

            const slot: *Slot = @fieldParentPtr("completion", completion);
            slot.op_in_flight = false;
            if (slot.state == .free) return .disarm;
            const slot_idx = self.slotIdxFor(slot);
            if (self.done or self.destroy_requested or slot.closing) {
                // Nobody else knows this socket.
                switch (result) {
                    .socket => |r| if (r) |fd| self.io.closeSocket(fd) else |_| {},
                    else => {},
                }
                self.releaseSlot(slot_idx);
                return .disarm;
            }
            const fd = switch (result) {
                .socket => |r| r catch {
                    log.debug("failed to create metadata socket", .{ .peer_index = slot.peer_idx });
                    self.releaseSlot(slot_idx);
                    return .disarm;
                },
                else => {
                    self.releaseSlot(slot_idx);
                    return .disarm;
                },
            };
            slot.fd = fd;

            self.submitNextSocketSetup(slot) catch {
                self.releaseSlot(slot_idx);
            };
            return .disarm;
        }

        fn metadataSocketSetupComplete(
            userdata: ?*anyopaque,
            completion: *io_interface.Completion,
            result: io_interface.Result,
        ) io_interface.CallbackAction {
            const self: *Self = @ptrCast(@alignCast(userdata.?));
            self.enterLifecycle();
            defer self.leaveLifecycle();

            const slot: *Slot = @fieldParentPtr("completion", completion);
            slot.op_in_flight = false;
            if (slot.state == .free) return .disarm;
            const slot_idx = self.slotIdxFor(slot);
            if (self.done or self.destroy_requested or slot.closing) {
                self.releaseSlot(slot_idx);
                return .disarm;
            }

            var failed: ?anyerror = null;
            switch (result) {
                .setsockopt => |r| r catch |err| {
                    failed = err;
                },
                else => failed = error.UnexpectedSocketSetupCompletion,
            }
            if (failed) |err| {
                log.debug("metadata socket tuning failed", .{ .stage = @tagName(slot.socket_setup_stage), .reason = err });
            }

            self.submitNextSocketSetup(slot) catch {
                self.releaseSlot(slot_idx);
            };
            return .disarm;
        }

        fn metadataConnectComplete(
            userdata: ?*anyopaque,
            completion: *io_interface.Completion,
            result: io_interface.Result,
        ) io_interface.CallbackAction {
            const self: *Self = @ptrCast(@alignCast(userdata.?));
            self.enterLifecycle();
            defer self.leaveLifecycle();

            const slot: *Slot = @fieldParentPtr("completion", completion);
            slot.op_in_flight = false;
            if (slot.state == .free) return .disarm;
            const slot_idx = self.slotIdxFor(slot);
            if (self.done or self.destroy_requested or slot.closing) {
                self.releaseSlot(slot_idx);
                return .disarm;
            }
            if (self.proxy) |proxy| {
                if (proxy.mode == .https and slot.proxy_tls == null) {
                    proxy_tls.start_tunnel(self.allocator, self.io, &slot.proxy_tls, slot.fd, proxy, &slot.completion, self, metadataConnectComplete, result) catch |err| {
                        log.debug("TLS to metadata peer proxy failed", .{ .reason = err });
                        self.onConnectComplete(slot, slot_idx, -1);
                        return .disarm;
                    };
                    slot.op_in_flight = true;
                    return .disarm;
                }
                const outcome = slot.proxy_handshake.advance(
                    proxy_tls.transport(self.io, slot.proxy_tls),
                    proxy,
                    slot.fd,
                    .connect,
                    .{ .ip = self.peers.items[slot.peer_idx] },
                    &slot.completion,
                    self,
                    metadataConnectComplete,
                    result,
                ) catch |err| {
                    log.debug("metadata peer proxy connection failed", .{ .reason = err });
                    self.onConnectComplete(slot, slot_idx, -1);
                    return .disarm;
                };
                if (outcome == .pending) {
                    slot.op_in_flight = true;
                } else {
                    self.onConnectComplete(slot, slot_idx, 0);
                }
                return .disarm;
            }
            const ok = switch (result) {
                .connect => |r| if (r) |_| true else |_| false,
                else => false,
            };
            self.onConnectComplete(slot, slot_idx, if (ok) 0 else -1);
            return .disarm;
        }

        fn metadataSendComplete(
            userdata: ?*anyopaque,
            completion: *io_interface.Completion,
            result: io_interface.Result,
        ) io_interface.CallbackAction {
            const self: *Self = @ptrCast(@alignCast(userdata.?));
            self.enterLifecycle();
            defer self.leaveLifecycle();

            const slot: *Slot = @fieldParentPtr("completion", completion);
            slot.op_in_flight = false;
            if (slot.state == .free) return .disarm;
            const slot_idx = self.slotIdxFor(slot);
            if (self.done or self.destroy_requested or slot.closing) {
                self.releaseSlot(slot_idx);
                return .disarm;
            }
            const res: i32 = switch (result) {
                .send => |r| if (r) |n|
                    std.math.cast(i32, n) orelse std.math.maxInt(i32)
                else |_|
                    -1,
                else => -1,
            };
            self.onSendComplete(slot, slot_idx, res);
            return .disarm;
        }

        fn metadataRecvComplete(
            userdata: ?*anyopaque,
            completion: *io_interface.Completion,
            result: io_interface.Result,
        ) io_interface.CallbackAction {
            const self: *Self = @ptrCast(@alignCast(userdata.?));
            self.enterLifecycle();
            defer self.leaveLifecycle();

            const slot: *Slot = @fieldParentPtr("completion", completion);
            slot.op_in_flight = false;
            if (slot.state == .free) return .disarm;
            const slot_idx = self.slotIdxFor(slot);
            if (self.done or self.destroy_requested or slot.closing) {
                self.releaseSlot(slot_idx);
                return .disarm;
            }
            const res: i32 = switch (result) {
                .recv => |r| if (r) |n|
                    std.math.cast(i32, n) orelse std.math.maxInt(i32)
                else |_|
                    -1,
                else => -1,
            };
            self.onRecvComplete(slot, slot_idx, res);
            return .disarm;
        }

        fn metadataCancelComplete(
            userdata: ?*anyopaque,
            completion: *io_interface.Completion,
            _: io_interface.Result,
        ) io_interface.CallbackAction {
            const self: *Self = @ptrCast(@alignCast(userdata.?));
            self.enterLifecycle();
            defer self.leaveLifecycle();

            const slot: *Slot = @fieldParentPtr("cancel_completion", completion);
            slot.cancel_in_flight = false;
            if (slot.state == .free) return .disarm;
            const slot_idx = self.slotIdxFor(slot);
            if (slot.closing or self.destroy_requested or self.done) {
                self.completeSlotRelease(slot_idx);
            }
            return .disarm;
        }

        fn submitNextSocketSetup(self: *Self, slot: *Slot) !void {
            const next: ?SocketSetupStage = switch (slot.socket_setup_stage) {
                .none => .tcp_nodelay,
                .tcp_nodelay => .rcvbuf,
                .rcvbuf => .sndbuf,
                .sndbuf => null,
            };
            if (next == null) {
                try self.submitMetadataConnect(slot);
                return;
            }

            slot.socket_setup_stage = next.?;
            slot.op_in_flight = true;
            errdefer slot.op_in_flight = false;
            switch (next.?) {
                .tcp_nodelay => {
                    const bytes = writeSetupInt(slot, 1);
                    try self.io.setsockopt(.{
                        .fd = slot.fd,
                        .level = posix.IPPROTO.TCP,
                        .optname = linux.TCP.NODELAY,
                        .optval = bytes,
                    }, &slot.completion, self, metadataSocketSetupComplete);
                },
                .rcvbuf => {
                    const bytes = writeSetupInt(slot, 2 * 1024 * 1024);
                    try self.io.setsockopt(.{
                        .fd = slot.fd,
                        .level = posix.SOL.SOCKET,
                        .optname = posix.SO.RCVBUF,
                        .optval = bytes,
                    }, &slot.completion, self, metadataSocketSetupComplete);
                },
                .sndbuf => {
                    const bytes = writeSetupInt(slot, 512 * 1024);
                    try self.io.setsockopt(.{
                        .fd = slot.fd,
                        .level = posix.SOL.SOCKET,
                        .optname = posix.SO.SNDBUF,
                        .optval = bytes,
                    }, &slot.completion, self, metadataSocketSetupComplete);
                },
                .none => return error.InvalidSocketSetupStage,
            }
        }

        fn proxy_endpoint(self: *const Self, address: net.Address) net.Address {
            return if (self.proxy) |proxy| proxy.endpoint else address;
        }

        fn submitMetadataConnect(self: *Self, slot: *Slot) !void {
            slot.socket_setup_stage = .none;
            slot.state = .connecting;
            slot.op_in_flight = true;
            errdefer slot.op_in_flight = false;
            try self.io.connect(
                .{ .fd = slot.fd, .addr = self.proxy_endpoint(self.peers.items[slot.peer_idx]) },
                &slot.completion,
                self,
                metadataConnectComplete,
            );
        }

        fn writeSetupInt(slot: *Slot, value: c_int) []const u8 {
            const bytes = std.mem.toBytes(value);
            @memcpy(slot.socket_setup_optval[0..bytes.len], &bytes);
            return slot.socket_setup_optval[0..bytes.len];
        }

        // ── Connection ─────────────────────────────────────────

        fn connectPeer(self: *Self, slot_idx: u8, dial: Dial) void {
            const addr = self.peers.items[dial.peer_idx];

            const slot = &self.slots[slot_idx];
            slot.* = Slot{
                .state = .socket_creating,
                .transport = dial.transport,
                .fd = -1,
                .peer_idx = dial.peer_idx,
                .is_plaintext = dial.is_plaintext,
                .assembler = .init(self.allocator, self.info_hash),
            };
            slot.assembler.?.expected_hash_v2 = self.info_hash_v2;
            self.active_slots += 1;

            // Allocate buffers up front so they're guaranteed available
            // when the protocol state machine starts running.
            slot.send_buf = self.allocator.alloc(u8, send_buf_size) catch {
                self.releaseSlot(slot_idx);
                return;
            };
            slot.recv_buf = self.allocator.alloc(u8, recv_buf_size) catch {
                self.releaseSlot(slot_idx);
                return;
            };

            if (dial.transport == .utp) {
                slot.utp_slot = utp_handler.dial(self.event_loop.?, addr) catch |err| {
                    log.debug("no metadata uTP connection", .{ .address = addr, .reason = err });
                    self.releaseSlot(slot_idx);
                    return;
                };
                slot.state = .connecting;
                return;
            }

            // Async socket creation through the IO contract — no direct
            // posix.socket() so SimIO can drive the fetch end-to-end.
            // metadataSocketComplete chains the connect once the fd is
            // available.
            slot.op_in_flight = true;
            bound_socket.open(
                self.io,
                self.source,
                &slot.opening,
                .{ .connect_tcp = self.proxy_endpoint(addr) },
                &slot.completion,
                self,
                metadataSocketComplete,
            ) catch {
                slot.op_in_flight = false;
                self.releaseSlot(slot_idx);
                return;
            };
        }

        // ── CQE handlers ──────────────────────────────────────

        fn onConnectComplete(self: *Self, slot: *Slot, slot_idx: u8, res: i32) void {
            if (res < 0) {
                log.debug("metadata connect failed", .{ .peer_index = slot.peer_idx, .errno = -res });
                self.releaseSlot(slot_idx);
                return;
            }

            if (slot.is_plaintext) return self.sendHandshake(slot, slot_idx);

            const handshake = self.allocator.create(mse.MseInitiatorHandshake) catch {
                self.releaseSlot(slot_idx);
                return;
            };
            handshake.* = .init(self.random.?, self.info_hash, self.encryption_mode);
            slot.mse_handshake = handshake;
            slot.state = .mse_handshake;
            self.continueMseHandshake(slot, slot_idx, handshake.start());
        }

        fn continueMseHandshake(self: *Self, slot: *Slot, slot_idx: u8, action: mse.MseAction) void {
            switch (action) {
                .send => |bytes| {
                    slot.unsent = bytes;
                    self.submitSend(slot, slot_idx);
                },
                .recv => |buf| self.submitRecv(slot, slot_idx, buf),
                .complete => {
                    slot.crypto = slot.mse_handshake.?.result();
                    self.allocator.destroy(slot.mse_handshake.?);
                    slot.mse_handshake = null;
                    slot.waiting_since = null;
                    self.sendHandshake(slot, slot_idx);
                },
                .failed => |err| {
                    log.debug("metadata encryption failed", .{ .address = self.peers.items[slot.peer_idx], .reason = err });
                    self.releaseSlot(slot_idx);
                },
            }
        }

        fn redialWithNewKey(self: *Self, slot: *Slot, slot_idx: u8) void {
            const dial: Dial = .{ .peer_idx = slot.peer_idx, .transport = slot.transport, .is_plaintext = false };
            log.debug("redialing for another MSE key", .{ .address = self.peers.items[dial.peer_idx] });
            // Without a handshake, `releaseSlot` does not blame the encryption.
            self.allocator.destroy(slot.mse_handshake.?);
            slot.mse_handshake = null;
            self.releaseSlot(slot_idx);
            if (slot.state != .free) return;
            self.connectPeer(slot_idx, dial);
            slot.has_new_key = true;
        }

        fn sendHandshake(self: *Self, slot: *Slot, slot_idx: u8) void {
            const send_buf = slot.send_buf orelse {
                self.releaseSlot(slot_idx);
                return;
            };

            send_buf[0] = pw.protocol_length;
            @memcpy(send_buf[1 .. 1 + pw.protocol_string.len], pw.protocol_string);
            @memset(send_buf[20..28], 0);
            // BEP 10: set extension protocol bit in reserved bytes
            send_buf[20 + ext.reserved_byte] |= ext.reserved_mask;
            @memcpy(send_buf[28..48], &self.info_hash);
            @memcpy(send_buf[48..68], &self.peer_id);
            slot.state = .handshake_send;

            self.sendMessage(slot, slot_idx, 68);
        }

        fn onSendComplete(self: *Self, slot: *Slot, slot_idx: u8, res: i32) void {
            if (res <= 0) {
                log.debug("metadata send failed", .{ .peer_index = slot.peer_idx, .result = res });
                self.releaseSlot(slot_idx);
                return;
            }

            slot.unsent = slot.unsent[@intCast(res)..];
            if (slot.unsent.len > 0) {
                self.submitSend(slot, slot_idx);
                return;
            }

            // Send complete -- advance state
            switch (slot.state) {
                .mse_handshake => self.continueMseHandshake(slot, slot_idx, slot.mse_handshake.?.feedSend()),
                .handshake_send => {
                    // Start receiving peer's handshake (68 bytes)
                    slot.state = .handshake_recv;
                    slot.recv_len = 0;
                    slot.recv_expected = 68;
                    slot.reading_msg_header = false;
                    self.recvMessage(slot, slot_idx);
                },
                .ext_handshake_send => {
                    // Start receiving extension handshake reply
                    slot.state = .ext_handshake_recv;
                    slot.recv_len = 0;
                    slot.recv_expected = 4; // BT message length header
                    slot.reading_msg_header = true;
                    slot.msgs_skipped = 0;
                    self.recvMessage(slot, slot_idx);
                },
                .piece_request_send => {
                    // Wait for piece data response
                    slot.state = .piece_recv;
                    slot.recv_len = 0;
                    slot.recv_expected = 4; // BT message length header
                    slot.reading_msg_header = true;
                    slot.msgs_skipped = 0;
                    self.recvMessage(slot, slot_idx);
                },
                else => {
                    self.releaseSlot(slot_idx);
                },
            }
        }

        fn onRecvComplete(self: *Self, slot: *Slot, slot_idx: u8, res: i32) void {
            if (res <= 0) {
                log.debug("metadata peer closed connection", .{ .address = self.peers.items[slot.peer_idx], .state = slot.state, .result = res });
                self.releaseSlot(slot_idx);
                return;
            }

            const bytes_received: u32 = @intCast(res);
            if (slot.mse_handshake) |handshake| {
                const action = handshake.feedRecv(bytes_received);
                if (handshake.needsNewKey() and !slot.has_new_key) return self.redialWithNewKey(slot, slot_idx);
                self.continueMseHandshake(slot, slot_idx, action);
                return;
            }
            slot.crypto.decryptBuf(slot.recv_buf.?[slot.recv_len..][0..bytes_received]);
            slot.recv_len += bytes_received;

            // Check if we have received enough data
            if (slot.recv_len < slot.recv_expected) {
                // Need more data
                self.recvMessage(slot, slot_idx);
                return;
            }

            // We have enough data -- process based on state
            switch (slot.state) {
                .handshake_recv => self.processHandshake(slot, slot_idx),
                .ext_handshake_recv => self.processExtMessage(slot, slot_idx, true),
                .piece_recv => self.processExtMessage(slot, slot_idx, false),
                else => {
                    self.releaseSlot(slot_idx);
                },
            }
        }

        // ── Protocol processing ───────────────────────────────

        fn processHandshake(self: *Self, slot: *Slot, slot_idx: u8) void {
            const recv_buf = slot.recv_buf orelse {
                self.releaseSlot(slot_idx);
                return;
            };

            // Validate BT handshake
            if (recv_buf[0] != pw.protocol_length or
                !std.mem.eql(u8, recv_buf[1..20], pw.protocol_string))
            {
                log.debug("invalid metadata handshake", .{ .peer_index = slot.peer_idx });
                self.releaseSlot(slot_idx);
                return;
            }

            slot.waiting_since = null;

            if (!std.mem.eql(u8, recv_buf[28..48], &self.info_hash) or std.mem.eql(u8, recv_buf[48..68], &self.peer_id)) {
                log.debug("metadata peer has another torrent or is this client", .{ .peer_index = slot.peer_idx });
                self.releaseSlot(slot_idx);
                return;
            }

            // Check BEP 10 support
            var reserved: [8]u8 = undefined;
            @memcpy(&reserved, recv_buf[20..28]);
            if (!ext.supportsExtensions(reserved)) {
                log.debug("metadata peer does not support BEP 10", .{ .peer_index = slot.peer_idx });
                self.releaseSlot(slot_idx);
                return;
            }

            // Send extension handshake
            const ext_payload = ext.encodeExtensionHandshake(self.allocator, self.port, self.is_private) catch {
                self.releaseSlot(slot_idx);
                return;
            };
            defer self.allocator.free(ext_payload);

            // Frame it: 4-byte length + msg_id(20) + sub_id(0) + payload
            const send_buf = slot.send_buf orelse {
                self.releaseSlot(slot_idx);
                return;
            };

            const msg_len: u32 = @intCast(2 + ext_payload.len); // msg_id + sub_id + payload
            const frame_len: u32 = 4 + msg_len;
            if (frame_len > send_buf_size) {
                self.releaseSlot(slot_idx);
                return;
            }

            std.mem.writeInt(u32, send_buf[0..4], msg_len, .big);
            send_buf[4] = ext.msg_id;
            send_buf[5] = ext.handshake_sub_id;
            @memcpy(send_buf[6 .. 6 + ext_payload.len], ext_payload);

            slot.state = .ext_handshake_send;
            self.sendMessage(slot, slot_idx, frame_len);
        }

        /// Process a BT message received during ext_handshake_recv or piece_recv.
        /// Handles the length-prefix framing: first reads 4-byte header, then body.
        fn processExtMessage(self: *Self, slot: *Slot, slot_idx: u8, want_ext_hs: bool) void {
            const recv_buf = slot.recv_buf orelse {
                self.releaseSlot(slot_idx);
                return;
            };

            if (slot.reading_msg_header) {
                // We have 4 bytes: parse message length
                const msg_len = std.mem.readInt(u32, recv_buf[0..4], .big);

                if (msg_len == 0) {
                    // Keep-alive -- read next message header
                    slot.recv_len = 0;
                    slot.recv_expected = 4;
                    slot.msgs_skipped += 1;
                    if (slot.msgs_skipped > 50) {
                        log.debug("too many non-matching messages", .{ .peer_index = slot.peer_idx });
                        self.releaseSlot(slot_idx);
                        return;
                    }
                    self.recvMessage(slot, slot_idx);
                    return;
                }

                if (msg_len > pw.max_message_length) {
                    log.debug("metadata message too large", .{ .peer_index = slot.peer_idx, .bytes = msg_len });
                    self.releaseSlot(slot_idx);
                    return;
                }

                // Check that message body fits in our recv buffer (after the 4-byte header)
                if (msg_len > recv_buf_size - 4) {
                    log.debug("metadata message too large for buffer", .{ .peer_index = slot.peer_idx, .bytes = msg_len });
                    self.releaseSlot(slot_idx);
                    return;
                }

                // Now read the message body (starting after the 4-byte header we already have)
                slot.reading_msg_header = false;
                slot.recv_len = 4; // keep the header bytes
                slot.recv_expected = 4 + msg_len;
                self.recvMessage(slot, slot_idx);
                return;
            }

            // We have the full message body at recv_buf[4..recv_expected]
            const msg_body = recv_buf[4..slot.recv_expected];

            if (msg_body.len == 0) {
                // Empty message after length -- skip
                self.resetForNextMessage(slot, slot_idx);
                return;
            }

            const msg_id = msg_body[0];

            if (msg_id != ext.msg_id or msg_body.len < 2) {
                // Not an extension message -- skip and read next
                slot.msgs_skipped += 1;
                if (slot.msgs_skipped > 50) {
                    log.debug("too many non-extension messages", .{ .peer_index = slot.peer_idx });
                    self.releaseSlot(slot_idx);
                    return;
                }
                self.resetForNextMessage(slot, slot_idx);
                return;
            }

            const sub_id = msg_body[1];
            const ext_payload = msg_body[2..];

            if (want_ext_hs) {
                // Looking for extension handshake (sub_id = 0)
                if (sub_id != ext.handshake_sub_id) {
                    slot.msgs_skipped += 1;
                    if (slot.msgs_skipped > 50) {
                        self.releaseSlot(slot_idx);
                        return;
                    }
                    self.resetForNextMessage(slot, slot_idx);
                    return;
                }
                self.processExtHandshake(slot, slot_idx, ext_payload);
            } else {
                // Looking for ut_metadata response (sub_id = our local ut_metadata id)
                if (sub_id != ext.local_ut_metadata_id) {
                    slot.msgs_skipped += 1;
                    if (slot.msgs_skipped > 50) {
                        self.releaseSlot(slot_idx);
                        return;
                    }
                    self.resetForNextMessage(slot, slot_idx);
                    return;
                }
                self.processPieceResponse(slot, slot_idx, ext_payload);
            }
        }

        fn processExtHandshake(self: *Self, slot: *Slot, slot_idx: u8, payload: []const u8) void {
            const result = ext.decodeExtensionHandshake(payload) catch {
                log.debug("invalid extension handshake", .{ .peer_index = slot.peer_idx });
                self.releaseSlot(slot_idx);
                return;
            };

            slot.ut_metadata_id = result.extensions.ut_metadata;
            if (slot.ut_metadata_id == 0) {
                log.debug("peer does not support ut_metadata", .{ .peer_index = slot.peer_idx });
                self.releaseSlot(slot_idx);
                return;
            }

            if (result.metadata_size == 0) {
                log.debug("peer did not report metadata_size", .{ .peer_index = slot.peer_idx });
                self.releaseSlot(slot_idx);
                return;
            }

            slot.waiting_since = null;
            self.peers_with_metadata += 1;

            slot.assembler.?.setSize(result.metadata_size) catch {
                log.debug("invalid metadata size", .{ .peer_index = slot.peer_idx, .bytes = result.metadata_size });
                self.releaseSlot(slot_idx);
                return;
            };

            log.debug("peer reported metadata", .{
                .peer_index = slot.peer_idx,
                .ut_metadata = slot.ut_metadata_id,
                .bytes = result.metadata_size,
            });

            // Request first needed piece
            self.requestNextPiece(slot, slot_idx);
        }

        fn processPieceResponse(self: *Self, slot: *Slot, slot_idx: u8, payload: []const u8) void {
            const meta_msg = ut_metadata.decode(self.allocator, payload) catch {
                log.debug("invalid ut_metadata message", .{ .peer_index = slot.peer_idx });
                self.releaseSlot(slot_idx);
                return;
            };

            switch (meta_msg.msg_type) {
                .data => {
                    const expected_piece = slot.current_piece orelse {
                        self.releaseSlot(slot_idx);
                        return;
                    };

                    if (meta_msg.piece != expected_piece) {
                        // Wrong piece -- skip and keep waiting
                        slot.msgs_skipped += 1;
                        if (slot.msgs_skipped > 50) {
                            self.releaseSlot(slot_idx);
                            return;
                        }
                        self.resetForNextMessage(slot, slot_idx);
                        return;
                    }

                    const piece_data = payload[meta_msg.data_offset..];
                    const assembler = &slot.assembler.?;
                    _ = assembler.addPiece(meta_msg.piece, piece_data) catch |err| {
                        log.debug("failed to add metadata piece", .{ .piece = meta_msg.piece, .peer_index = slot.peer_idx, .reason = err });
                        self.releaseSlot(slot_idx);
                        return;
                    };

                    slot.waiting_since = null;
                    log.debug("received metadata piece", .{
                        .pieces_received = assembler.pieces_received,
                        .pieces = assembler.piece_count,
                        .peer_index = slot.peer_idx,
                    });

                    // Request next piece from this peer
                    self.requestNextPiece(slot, slot_idx);
                },
                .reject => {
                    log.debug("peer rejected metadata piece", .{ .peer_index = slot.peer_idx, .piece = meta_msg.piece });
                    self.releaseSlot(slot_idx);
                },
                .request => {
                    // Peer requesting from us -- reject and continue waiting
                    self.sendReject(slot, slot_idx, meta_msg.piece);
                    self.resetForNextMessage(slot, slot_idx);
                },
            }
        }

        // ── Piece requesting ──────────────────────────────────

        fn requestNextPiece(self: *Self, slot: *Slot, slot_idx: u8) void {
            const piece_idx = slot.assembler.?.nextNeeded() orelse {
                self.verifyAndComplete(slot, slot_idx);
                return;
            };

            slot.current_piece = piece_idx;

            // Encode the ut_metadata request
            const req_payload = ut_metadata.encodeRequest(self.allocator, piece_idx) catch {
                self.releaseSlot(slot_idx);
                return;
            };
            defer self.allocator.free(req_payload);

            // Frame it: 4-byte length + msg_id(20) + sub_id + payload
            const send_buf = slot.send_buf orelse {
                self.releaseSlot(slot_idx);
                return;
            };

            const msg_len: u32 = @intCast(2 + req_payload.len);
            const frame_len: u32 = 4 + msg_len;
            if (frame_len > send_buf_size) {
                self.releaseSlot(slot_idx);
                return;
            }

            std.mem.writeInt(u32, send_buf[0..4], msg_len, .big);
            send_buf[4] = ext.msg_id;
            send_buf[5] = slot.ut_metadata_id;
            @memcpy(send_buf[6 .. 6 + req_payload.len], req_payload);

            slot.state = .piece_request_send;
            self.sendMessage(slot, slot_idx, frame_len);
        }

        fn sendReject(_: *Self, _: *Slot, _: u8, _: u32) void {
            // We cannot send a reject without interrupting the current recv flow.
            // Silently ignore; the peer will time out eventually.
        }

        // ── Verification and completion ───────────────────────

        fn verifyAndComplete(self: *Self, slot: *Slot, slot_idx: u8) void {
            const assembler = &slot.assembler.?;
            const verified = assembler.verify() catch {
                log.warn("metadata has the wrong hash", .{ .address = self.peers.items[slot.peer_idx] });
                self.releaseSlot(slot_idx);
                return;
            };
            const info_bytes = self.allocator.dupe(u8, verified) catch {
                self.releaseSlot(slot_idx);
                return;
            };

            log.info("metadata downloaded", .{
                .bytes = assembler.total_size,
                .pieces = assembler.piece_count,
                .peers_tried = self.peers_attempted,
            });

            self.result_bytes = info_bytes;
            self.releaseAllSlots();
            self.finish();
        }

        fn finish(self: *Self) void {
            if (self.done) return;
            self.done = true;
            if (self.on_complete) |cb| cb(self);
        }

        // ── Slot management ───────────────────────────────────

        fn releaseSlot(self: *Self, slot_idx: u8) void {
            const slot = &self.slots[slot_idx];
            if (slot.state == .free) return;

            if (!slot.closing and !self.done) {
                if (self.retryAfter(slot)) |dial| self.retries.append(self.allocator, dial) catch {};
            }
            slot.closing = true;
            slot.wants = &.{};
            if (slot.utp_slot) |utp_slot| {
                slot.utp_slot = null;
                utp_handler.resetUtpConnection(self.event_loop.?, utp_slot);
            }
            if (slot.op_in_flight and !slot.cancel_in_flight) {
                slot.cancel_in_flight = true;
                self.io.cancel(
                    .{ .target = &slot.completion },
                    &slot.cancel_completion,
                    self,
                    metadataCancelComplete,
                ) catch {
                    slot.cancel_in_flight = false;
                };
                if (slot.state == .free) return;
            }

            if (slot.fd >= 0) {
                const fd = slot.fd;
                slot.fd = -1;
                self.io.closeSocket(fd);
                if (slot.state == .free) return;
            }

            self.completeSlotRelease(slot_idx);
        }

        /// What is left to try with a peer whose connection ends now.
        fn retryAfter(self: *const Self, slot: *const Slot) ?Dial {
            var dial: Dial = .{ .peer_idx = slot.peer_idx, .transport = slot.transport, .is_plaintext = slot.is_plaintext };
            // Without our network it says nothing about the peer.
            if (self.isInTrouble()) return dial;
            if (slot.isConnecting()) {
                if (slot.transport == .utp or !self.mayUse(.utp)) return null;
                dial.transport = .utp;
                return dial;
            }
            // A peer that does not know MSE hangs up, or waits for a handshake.
            if (slot.mse_handshake == null or self.encryption_mode != .preferred) return null;
            dial.is_plaintext = true;
            return dial;
        }

        fn completeSlotRelease(self: *Self, slot_idx: u8) void {
            const slot = &self.slots[slot_idx];
            if (slot.state == .free) return;
            if (slot.op_in_flight or slot.cancel_in_flight) return;

            if (slot.proxy_tls) |tunnel| tunnel.release();
            if (slot.send_buf) |buf| self.allocator.free(buf);
            if (slot.recv_buf) |buf| self.allocator.free(buf);
            if (slot.assembler) |*assembler| assembler.deinit();
            if (slot.mse_handshake) |handshake| self.allocator.destroy(handshake);

            slot.* = Slot{};

            self.active_slots -= 1;
        }

        fn releaseAllSlots(self: *Self) void {
            for (&self.slots, 0..) |*slot, i| {
                if (slot.state != .free) self.releaseSlot(@intCast(i));
            }
        }

        /// Give free slots to the peers that have not been tried yet. Without
        /// such peers and without connections, the fetch is over. What must wait
        /// is tried again by the next `tick`.
        fn fillSlots(self: *Self) void {
            for (&self.slots, 0..) |*slot, i| {
                while (slot.state == .free) {
                    if (!self.mayDialNow()) return;
                    self.connectPeer(@intCast(i), self.nextDial() orelse break);
                }
            }
            if (self.active_slots > 0 or self.next_peer_idx < self.peers.items.len or self.retries.items.len > 0) return;
            log.info("no metadata peer left to ask", .{ .peers_tried = self.peers_attempted });
            self.finish();
        }

        fn mayDialNow(self: *const Self) bool {
            // All dials would fail.
            if (self.isInTrouble()) return false;
            const el = self.event_loop orelse return true;
            if (el.draining) return false;
            // Else a magnet link would wait without end while the daemon is full.
            if (self.active_slots == 0) return true;
            return el.hasRoomForConnection() and el.hasRoomForHalfOpen();
        }

        fn isInTrouble(self: *const Self) bool {
            return if (self.source) |source| source.trouble != null else false;
        }

        /// Fresh peers go first.
        fn nextDial(self: *Self) ?Dial {
            while (self.next_peer_idx < self.peers.items.len) {
                const transport = self.firstTransport();
                if (transport == .utp and self.waitsForUdp()) break;
                const peer_idx = self.next_peer_idx;
                self.next_peer_idx += 1;
                if (transport == null or !self.mayAsk(peer_idx)) continue;
                self.peers_attempted += 1;
                return .{ .peer_idx = peer_idx, .transport = transport.?, .is_plaintext = !self.encryption_mode.initiates() };
            }
            var i: usize = 0;
            while (i < self.retries.items.len) {
                const transport = self.retries.items[i].transport;
                if (transport == .utp and self.waitsForUdp()) {
                    i += 1;
                    continue;
                }
                const dial = self.retries.orderedRemove(i);
                // The user may have changed the settings since.
                if (self.mayUse(transport) and self.mayAsk(dial.peer_idx)) return dial;
            }
            return null;
        }

        fn firstTransport(self: *const Self) ?Transport {
            return if (self.mayUse(.tcp)) .tcp else if (self.mayUse(.utp)) .utp else null;
        }

        fn mayUse(self: *const Self, transport: Transport) bool {
            const el = self.event_loop orelse return transport == .tcp;
            return switch (transport) {
                .tcp => el.transport_disposition.outgoing_tcp,
                .utp => el.transport_disposition.outgoing_utp,
            };
        }

        fn mayAsk(self: *const Self, peer_idx: u32) bool {
            if (self.source) |source| if (!source.mayReach(self.proxy_endpoint(self.peers.items[peer_idx]))) return false;
            return !self.isBanned(peer_idx);
        }

        fn isBanned(self: *const Self, peer_idx: u32) bool {
            const el = self.event_loop orelse return false;
            const bans = el.ban_list orelse return false;
            return bans.isBanned(self.peers.items[peer_idx]);
        }

        fn waitsForUdp(self: *const Self) bool {
            const el = self.event_loop orelse return false;
            return el.udp_fd < 0 and !self.udp_failed;
        }

        fn resetForNextMessage(self: *Self, slot: *Slot, slot_idx: u8) void {
            slot.recv_len = 0;
            slot.recv_expected = 4;
            slot.reading_msg_header = true;
            self.recvMessage(slot, slot_idx);
        }

        // ── io_uring SQE submission ───────────────────────────

        /// Send the first `len` bytes of the send buffer.
        fn sendMessage(self: *Self, slot: *Slot, slot_idx: u8, len: usize) void {
            const message = slot.send_buf.?[0..len];
            slot.crypto.encryptBuf(message);
            slot.unsent = message;
            self.submitSend(slot, slot_idx);
        }

        fn submitSend(self: *Self, slot: *Slot, slot_idx: u8) void {
            if (slot.utp_slot) |utp_slot| {
                const len = slot.unsent.len;
                utp_handler.sendBytes(self.event_loop.?, utp_slot, slot.unsent) catch return self.releaseSlot(slot_idx);
                return self.onSendComplete(slot, slot_idx, @intCast(len));
            }
            slot.op_in_flight = true;
            proxy_tls.transport(self.io, slot.proxy_tls).send(
                .{ .fd = slot.fd, .buf = slot.unsent },
                &slot.completion,
                self,
                metadataSendComplete,
            ) catch {
                slot.op_in_flight = false;
                self.releaseSlot(slot_idx);
                return;
            };
        }

        /// Receive what is missing of `recv_expected`.
        fn recvMessage(self: *Self, slot: *Slot, slot_idx: u8) void {
            self.submitRecv(slot, slot_idx, slot.recv_buf.?[slot.recv_len..slot.recv_expected]);
        }

        fn submitRecv(self: *Self, slot: *Slot, slot_idx: u8, buf: []u8) void {
            if (slot.utp_slot != null) {
                slot.wants = buf;
                return;
            }
            slot.op_in_flight = true;
            proxy_tls.transport(self.io, slot.proxy_tls).recv(
                .{ .fd = slot.fd, .buf = buf },
                &slot.completion,
                self,
                metadataRecvComplete,
            ) catch {
                slot.op_in_flight = false;
                self.releaseSlot(slot_idx);
                return;
            };
        }

        // ── Cleanup ───────────────────────────────────────────

        fn enterLifecycle(self: *Self) void {
            self.lifecycle_depth += 1;
        }

        fn leaveLifecycle(self: *Self) void {
            std.debug.assert(self.lifecycle_depth > 0);
            if (self.lifecycle_depth == 1 and !self.done) self.fillSlots();
            self.lifecycle_depth -= 1;
            if (self.lifecycle_depth == 0) {
                self.maybeFinalizeDestroy();
            }
        }

        fn maybeFinalizeDestroy(self: *Self) void {
            if (!self.destroy_requested) return;
            if (self.lifecycle_depth != 0) return;
            if (self.active_slots != 0) return;

            if (self.result_bytes) |bytes| self.allocator.free(bytes);
            self.peers.deinit(self.allocator);
            self.retries.deinit(self.allocator);
            self.utp_peers.deinit(self.allocator);
            if (self.ending_count) |count| count.* -= 1;
            self.allocator.destroy(self);
        }

        pub fn destroy(self: *Self) void {
            self.enterLifecycle();
            defer self.leaveLifecycle();

            if (self.destroy_requested) return;
            self.destroy_requested = true;
            self.done = true;
            self.on_complete = null;

            self.releaseAllSlots();
        }
    };
}

/// Daemon-side alias: the `RealIO` instantiation of the metadata fetch
/// state machine. Sim tests can instantiate `AsyncMetadataFetchOf(SimIO)`
/// directly; production code references this alias unchanged.
pub const AsyncMetadataFetch = AsyncMetadataFetchOf(RealIO);

// ── Tests ─────────────────────────────────────────────

test "AsyncMetadataFetch SlotState defaults" {
    const slot = AsyncMetadataFetch.Slot{};
    try std.testing.expectEqual(AsyncMetadataFetch.SlotState.free, slot.state);
    try std.testing.expectEqual(@as(posix.fd_t, -1), slot.fd);
    try std.testing.expectEqual(@as(u8, 0), slot.ut_metadata_id);
    try std.testing.expect(slot.send_buf == null);
    try std.testing.expect(slot.recv_buf == null);
}

test "AsyncMetadataFetch create and destroy with no peers" {
    // Use the selected backend for the create call; this test does not submit IO.
    var io = try backend.initWithCapacity(std.testing.allocator, 4);
    defer io.deinit();

    const peers = [_]net.Address{};
    const mf = try AsyncMetadataFetch.create(
        std.testing.allocator,
        &io,
        @as([20]u8, @splat(0xAA)),
        @as([20]u8, @splat(0xBB)),
        6881,
        false,
        &peers,
        null,
        null,
    );
    mf.destroy();
}

test "AsyncMetadataFetch create and destroy with peers" {
    var io = try backend.initWithCapacity(std.testing.allocator, 4);
    defer io.deinit();

    const peers = [_]net.Address{
        net.Address.initIp4(.{ 127, 0, 0, 1 }, 6881),
        net.Address.initIp4(.{ 127, 0, 0, 2 }, 6882),
    };
    const mf = try AsyncMetadataFetch.create(
        std.testing.allocator,
        &io,
        @as([20]u8, @splat(0xAA)),
        @as([20]u8, @splat(0xBB)),
        6881,
        false,
        &peers,
        null,
        null,
    );
    // Verify peer count
    try std.testing.expectEqual(@as(u32, 2), @as(u32, @intCast(mf.peers.items.len)));
    mf.destroy();
}

test "AsyncMetadataFetch start with no peers calls finish" {
    var io = try backend.initWithCapacity(std.testing.allocator, 4);
    defer io.deinit();

    const TestCtx = struct {
        var completed: bool = false;
        fn onComplete(_: *AsyncMetadataFetch) void {
            completed = true;
        }
    };
    TestCtx.completed = false;

    const peers = [_]net.Address{};
    const mf = try AsyncMetadataFetch.create(
        std.testing.allocator,
        &io,
        @as([20]u8, @splat(0xAA)),
        @as([20]u8, @splat(0xBB)),
        6881,
        false,
        &peers,
        &TestCtx.onComplete,
        null,
    );
    defer mf.destroy();

    mf.start();

    try std.testing.expect(TestCtx.completed);
    try std.testing.expect(mf.done);
    try std.testing.expect(mf.result_bytes == null);
}

test "AsyncMetadataFetch max_slots is 3" {
    try std.testing.expectEqual(@as(u8, 3), AsyncMetadataFetch.max_slots);
}
