const std = @import("std");
const posix = @import("posix_compat");
const net = @import("net_compat");
const linux = std.os.linux;
const log = @import("logging").scoped(.peer_handler);
const pw = @import("../net/peer_wire.zig");
const mse = @import("../crypto/mse.zig");
const EventLoop = @import("event_loop.zig").EventLoop;
const Peer = @import("event_loop.zig").Peer;
const PeerState = @import("event_loop.zig").PeerState;
const SocketSetupAfter = @import("event_loop.zig").SocketSetupAfter;
const SocketSetupStage = @import("event_loop.zig").SocketSetupStage;
const io_interface = @import("io_interface.zig");
const bound_socket = @import("bound_socket.zig");
const proxy_tls = @import("proxy_tls.zig");
const proxy_mod = @import("proxy.zig");
const peer_policy = @import("peer_policy.zig");
const peer_steps = @import("peer_steps.zig");
const BanList = @import("../net/ban_list.zig").BanList;
const PendingSend = @import("buffer_pools.zig").PendingSend;

/// Default peer TCP connect timeout. Keep this short so stale half-open
/// connects don't delay useful peer attempts in DHT-heavy swarms.
pub const default_peer_connect_timeout_ns: u64 = 3 * std.time.ns_per_s;

// ── Generic callback shape ────────────────────────────────
//
// `EventLoop` is parameterised over a comptime `IO: type` (see
// `EventLoopOf` in event_loop.zig). Each callback below is exposed via a
// factory `xCompleteFor(comptime EL: type)` that returns a concrete
// `io_interface.Callback` baked against that EL instantiation. The
// factory's inner cast `*EL = @ptrCast(userdata)` varies per type;
// everything else stays shared. Helper functions take `self: anytype`
// so the compiler infers the EL at the callsite.

// ── CQE dispatch handlers ──────────────────────────────

/// Accept carries peer address storage, so each completion accepts one peer.
/// The next accept may be on a different listener.
pub fn peerAcceptCompleteFor(comptime EL: type) io_interface.Callback {
    return struct {
        fn cb(
            userdata: ?*anyopaque,
            completion: *io_interface.Completion,
            result: io_interface.Result,
        ) io_interface.CallbackAction {
            const self: *EL = @ptrCast(@alignCast(userdata.?));

            const fd = completion.op.accept.fd;
            self.accept_pending = false;
            if (result.accept) |accepted| {
                if (fd == self.listen_fd) {
                    handleAccepted(self, accepted.fd, accepted.addr);
                } else {
                    closeAcceptedFd(self, accepted.fd);
                }
            } else |err| {
                if (fd == self.listen_fd and err != error.OperationCanceled) log.warn("accept failed", .{ .reason = err });
            }
            self.submitAccept() catch |err| log.err("failed to submit peer accept", .{ .reason = err });
            return .disarm;
        }
    }.cb;
}

/// Apply the policy/ban/limit checks against a freshly accepted fd and,
/// if it's keepable, install it as an inbound peer slot.
fn handleAccepted(self: anytype, new_fd: posix.fd_t, peer_address: net.Address) void {
    // Reject inbound connections during shutdown. This comes first, because
    // the owner may have freed the ban list by then.
    if (self.draining) {
        log.debug("rejected inbound connection: shutting down", .{});
        closeAcceptedFd(self, new_fd);
        return;
    }

    // Check ban list using the resolved address.
    if (self.ban_list) |bl| {
        if (bl.isBanned(peer_address)) {
            log.debug("rejected banned inbound peer", .{});
            closeAcceptedFd(self, new_fd);
            return;
        }
    }

    // Reject inbound TCP if transport disposition disables it
    if (!self.transport_disposition.incoming_tcp) {
        log.debug("rejected inbound TCP connection: incoming_tcp disabled", .{});
        closeAcceptedFd(self, new_fd);
        return;
    }

    // Enforce global connection limit on inbound connections
    if (!self.hasRoomForConnection()) {
        log.warn("rejecting inbound connection at global limit", .{ .peers = self.peer_count, .limit = self.max_connections });
        closeAcceptedFd(self, new_fd);
        return;
    }

    // Allocate a peer slot for the inbound connection
    const slot = self.allocSlot() orelse {
        closeAcceptedFd(self, new_fd);
        return;
    };

    const peer = &self.peers[slot];
    peer.* = Peer{
        .fd = new_fd,
        .state = .inbound_handshake_recv,
        .mode = .inbound,
        .address = peer_address,
    };
    // Without it, a peer that says nothing keeps its slot for ever.
    self.peer_times[slot].last_activity = self.clock.now();
    peer.handshake_offset = 0;
    self.peer_count += 1;

    beginPeerSocketSetup(self, slot, .inbound_handshake_recv) catch {
        self.removePeer(slot);
    };
}

fn closeAcceptedFd(self: anytype, new_fd: posix.fd_t) void {
    self.io.closeSocket(new_fd);
}

fn beginPeerSocketSetup(self: anytype, slot: u16, after: SocketSetupAfter) !void {
    const peer = &self.peers[slot];
    peer.socket_setup_stage = .none;
    peer.socket_setup_after = after;
    try submitNextPeerSocketSetup(self, slot);
}

fn submitNextPeerSocketSetup(self: anytype, slot: u16) !void {
    const peer = &self.peers[slot];
    const next = nextSocketSetupStage(peer);
    if (next == null) {
        finishPeerSocketSetup(self, slot);
        return;
    }

    peer.socket_setup_stage = next.?;
    peer.connect_pending = true;
    errdefer peer.connect_pending = false;

    switch (next.?) {
        .tcp_nodelay => {
            const bytes = writeSetupInt(peer, 1);
            try self.io.setsockopt(.{
                .fd = peer.fd,
                .level = posix.IPPROTO.TCP,
                .optname = linux.TCP.NODELAY,
                .optval = bytes,
            }, &peer.connect_completion, self, peerSocketSetupCompleteFor(@TypeOf(self.*)));
        },
        .rcvbuf => {
            const bytes = writeSetupInt(peer, 2 * 1024 * 1024);
            try self.io.setsockopt(.{
                .fd = peer.fd,
                .level = posix.SOL.SOCKET,
                .optname = posix.SO.RCVBUF,
                .optval = bytes,
            }, &peer.connect_completion, self, peerSocketSetupCompleteFor(@TypeOf(self.*)));
        },
        .sndbuf => {
            const bytes = writeSetupInt(peer, 512 * 1024);
            try self.io.setsockopt(.{
                .fd = peer.fd,
                .level = posix.SOL.SOCKET,
                .optname = posix.SO.SNDBUF,
                .optval = bytes,
            }, &peer.connect_completion, self, peerSocketSetupCompleteFor(@TypeOf(self.*)));
        },
        .none => return error.InvalidSocketSetupStage,
    }
}

fn nextSocketSetupStage(peer: *const Peer) ?SocketSetupStage {
    return switch (peer.socket_setup_stage) {
        .none => .tcp_nodelay,
        .tcp_nodelay => .rcvbuf,
        .rcvbuf => .sndbuf,
        .sndbuf => null,
    };
}

fn peerSocketSetupCompleteFor(comptime EL: type) io_interface.Callback {
    return struct {
        fn cb(
            userdata: ?*anyopaque,
            completion: *io_interface.Completion,
            result: io_interface.Result,
        ) io_interface.CallbackAction {
            const self: *EL = @ptrCast(@alignCast(userdata.?));
            const peer: *Peer = @fieldParentPtr("connect_completion", completion);
            const offset = @intFromPtr(peer) - @intFromPtr(self.peers.ptr);
            const slot: u16 = @intCast(offset / @sizeOf(Peer));
            handlePeerSocketSetupResult(self, slot, result);
            return .disarm;
        }
    }.cb;
}

fn handlePeerSocketSetupResult(self: anytype, slot: u16, result: io_interface.Result) void {
    const peer = &self.peers[slot];
    if (peer.state == .disconnecting) {
        peer.connect_pending = false;
        self.completeDisconnectingPeerCompletion(slot);
        return;
    }
    if (peer.state == .free) {
        peer.connect_pending = false;
        return;
    }

    const stage = peer.socket_setup_stage;
    peer.connect_pending = false;

    var failed: ?anyerror = null;
    switch (result) {
        .setsockopt => |r| r catch |err| {
            failed = err;
        },
        else => failed = error.UnexpectedSocketSetupCompletion,
    }

    if (failed) |err| {
        switch (stage) {
            .tcp_nodelay, .rcvbuf, .sndbuf => log.debug("peer socket tuning failed", .{ .stage = @tagName(stage), .reason = err }),
            .none => {},
        }
    }

    submitNextPeerSocketSetup(self, slot) catch {
        self.removePeer(slot);
    };
}

fn finishPeerSocketSetup(self: anytype, slot: u16) void {
    const peer = &self.peers[slot];
    const after = peer.socket_setup_after;
    peer.socket_setup_stage = .none;
    peer.socket_setup_after = .none;

    switch (after) {
        .inbound_handshake_recv => {
            self.markActivePeer(slot);
            peer_steps.receiveMore(self, slot);
        },
        .outbound_connect => submitPeerConnect(self, slot),
        .none => {},
    }
}

fn submitPeerConnect(self: anytype, slot: u16) void {
    const peer = &self.peers[slot];
    peer.connect_pending = true;
    if (self.proxy != null) self.peer_times[slot].last_activity = self.clock.now();
    self.io.connect(
        .{ .fd = peer.fd, .addr = self.proxy_endpoint(peer.address), .deadline_ns = self.peer_connect_timeout_ns },
        &peer.connect_completion,
        self,
        peerConnectCompleteFor(@TypeOf(self.*)),
    ) catch {
        peer.connect_pending = false;
        self.removePeer(slot);
        return;
    };
}

fn writeSetupInt(peer: *Peer, value: c_int) []const u8 {
    const bytes = std.mem.toBytes(value);
    @memcpy(peer.socket_setup_optval[0..bytes.len], &bytes);
    return peer.socket_setup_optval[0..bytes.len];
}

test "a connection accepted during shutdown does not touch the ban list" {
    const SimIO = @import("sim_io.zig").SimIO;
    const allocator = std.testing.allocator;
    const EL = @import("event_loop.zig").EventLoopOf(SimIO);
    var el = try EL.initBareWithIO(allocator, try SimIO.init(allocator, .{ .socket_capacity = 2 }), 0);
    defer el.deinit();

    // The owner frees the ban list before the event loop ends its operations.
    var bans: BanList = .init(allocator);
    try bans.banned_ips.ensureTotalCapacity(8);
    el.ban_list = &bans;
    bans.deinit();

    el.draining = true;
    const pair = try el.io.createSocketpair();
    handleAccepted(&el, pair[0], net.Address.initIp4(.{ 127, 0, 0, 1 }, 6881));
    try std.testing.expectEqual(0, el.peer_count);
}

test "closeAcceptedFd closes SimIO fd through IO contract" {
    const sim_io_mod = @import("sim_io.zig");
    const allocator = std.testing.allocator;
    var io = try sim_io_mod.SimIO.init(allocator, .{ .socket_capacity = 4 });
    defer io.deinit();

    const fds = try io.createSocketpair();
    var fake = struct {
        io: *sim_io_mod.SimIO,
    }{ .io = &io };

    closeAcceptedFd(&fake, fds[0]);
    try std.testing.expectError(error.SocketClosed, io.pushSocketRecvBytes(fds[0], "x"));
}

/// Factory: callback bound to `Peer.connect_completion`. Invoked when
/// async socket creation lands. Configures the new fd and chains the
/// connect on the same completion.
pub fn peerSocketCompleteFor(comptime EL: type) io_interface.Callback {
    return struct {
        fn cb(
            userdata: ?*anyopaque,
            completion: *io_interface.Completion,
            result: io_interface.Result,
        ) io_interface.CallbackAction {
            const self: *EL = @ptrCast(@alignCast(userdata.?));
            const peer: *Peer = @fieldParentPtr("connect_completion", completion);
            const offset = @intFromPtr(peer) - @intFromPtr(self.peers.ptr);
            const slot: u16 = @intCast(offset / @sizeOf(Peer));
            handleSocketResult(self, slot, result.socket);
            return .disarm;
        }
    }.cb;
}

fn handleSocketResult(self: anytype, slot: u16, result: anyerror!posix.fd_t) void {
    const peer = &self.peers[slot];
    const res = result catch -1;
    if (peer.state == .disconnecting) {
        peer.connect_pending = false;
        if (res >= 0) self.io.closeSocket(res);
        self.completeDisconnectingPeerCompletion(slot);
        return;
    }
    if (peer.state == .free) {
        // Route through the IO contract (RealIO -> posix.close;
        // SimIO -> mark synthetic slot closed). Raw posix.close on
        // a SimIO synthetic fd panics with BADF.
        if (res >= 0) self.io.closeSocket(res);
        return;
    }

    if (peer.state != .connecting) {
        peer.connect_pending = false;
        log.debug("ignoring stale socket completion", .{ .slot = slot, .state = @tagName(peer.state) });
        if (res >= 0) self.io.closeSocket(res);
        return;
    }

    peer.connect_pending = false;
    if (res < 0) {
        // `bound_socket` has logged what is wrong with the settings.
        if (result) |_| unreachable else |err| if (!bound_socket.isOurSide(err)) log.warn("no peer socket", .{ .slot = slot, .reason = err });
        self.removePeer(slot);
        return;
    }
    peer.fd = res;

    beginPeerSocketSetup(self, slot, .outbound_connect) catch {
        self.removePeer(slot);
        return;
    };
}

/// Factory: callback bound to `Peer.connect_completion` (after socket
/// creation chains a connect on the same completion). Translates the
/// connect result and feeds `handleConnectResult`.
pub fn peerConnectCompleteFor(comptime EL: type) io_interface.Callback {
    return struct {
        fn cb(
            userdata: ?*anyopaque,
            completion: *io_interface.Completion,
            result: io_interface.Result,
        ) io_interface.CallbackAction {
            const self: *EL = @ptrCast(@alignCast(userdata.?));
            const peer: *Peer = @fieldParentPtr("connect_completion", completion);
            const offset = @intFromPtr(peer) - @intFromPtr(self.peers.ptr);
            const slot: u16 = @intCast(offset / @sizeOf(Peer));
            if (peer.state == .connecting and self.proxy != null) {
                advance_proxy(self, slot, result);
            } else {
                const ok = switch (result) {
                    .connect => |r| if (r) |_| true else |_| false,
                    else => false,
                };
                handleConnectResult(self, slot, if (ok) 0 else -1);
            }
            return .disarm;
        }
    }.cb;
}

fn advance_proxy(self: anytype, slot: u16, result: io_interface.Result) void {
    const peer = &self.peers[slot];
    const handshake = peer.proxy_handshake orelse handshake: {
        const new = self.allocator.create(proxy_mod.Handshake) catch {
            handleConnectResult(self, slot, -1);
            return;
        };
        new.* = .{};
        peer.proxy_handshake = new;
        break :handshake new;
    };
    const proxy = self.proxy.?;
    const callback = peerConnectCompleteFor(@TypeOf(self.*));
    if (proxy.mode == .https and peer.proxy_tls == null) {
        proxy_tls.start_tunnel(self.allocator, &self.io, &peer.proxy_tls, peer.fd, proxy, &peer.connect_completion, self, callback, result) catch |err| {
            log.debug("TLS to peer proxy failed", .{ .reason = err });
            handleConnectResult(self, slot, -1);
        };
        return;
    }
    const outcome = handshake.advance(
        proxy_tls.transport(&self.io, peer.proxy_tls),
        proxy,
        peer.fd,
        .connect,
        .{ .ip = peer.address },
        &peer.connect_completion,
        self,
        callback,
        result,
    ) catch |err| {
        log.debug("proxy connect to peer failed", .{ .peer = peer.address, .reason = err });
        handleConnectResult(self, slot, -1);
        return;
    };
    if (outcome == .pending) return;
    peer.proxy_handshake = null;
    self.allocator.destroy(handshake);
    handleConnectResult(self, slot, 0);
}

fn handleConnectResult(self: anytype, slot: u16, res: i32) void {
    const peer = &self.peers[slot];
    if (peer.state == .disconnecting) {
        peer.connect_pending = false;
        self.completeDisconnectingPeerCompletion(slot);
        return;
    }

    // Connection attempt completed (success or failure) -- no longer half-open
    peer.connect_pending = false;
    self.endHalfOpen(peer);

    // Guard: stale CQE for an already-freed slot
    if (peer.state == .free) return;

    if (res < 0) {
        self.connectFailed(slot);
        return;
    }
    self.peer_times[slot].last_activity = self.clock.now();

    // Guard: if the peer is not in connecting state, this is a stale connect CQE
    // from a slot that was reused while a previous connect was still in-flight.
    // On localhost, TCP connects complete near-instantly and the CQE may arrive
    // after the slot has been freed and reallocated for a new connection. Ignoring
    // the stale CQE prevents corrupting the new connection's MSE handshake state.
    if (peer.state != .connecting) {
        log.debug("ignoring stale connect completion", .{ .slot = slot, .state = @tagName(peer.state) });
        return;
    }

    // Determine if we should initiate MSE handshake
    const should_mse = shouldInitiateMse(self, peer);
    if (should_mse) {
        startMseInitiator(self, slot) catch {
            self.removePeer(slot);
        };
        return;
    }

    // No MSE -- go directly to BT handshake
    peer_steps.sendOutboundHandshake(self, slot);
}

/// Send bytes that the peer itself holds: a handshake or an MSE message. The
/// callback submits again until everything is sent.
pub fn submitUntrackedSend(self: anytype, slot: u16, bytes: []const u8) !void {
    const peer = &self.peers[slot];
    peer.untracked_unsent = bytes;
    peer.untracked_send_pending = true;
    peer.send_pending = true;
    proxy_tls.transport(&self.io, peer.proxy_tls).send(
        .{ .fd = peer.fd, .buf = bytes },
        &peer.send_completion,
        self,
        peerSendCompleteFor(@TypeOf(self.*)),
    ) catch |err| {
        peer.untracked_send_pending = false;
        peer.send_pending = self.hasPendingSendForSlot(slot);
        return err;
    };
}

pub fn submitPeerRecv(self: anytype, slot: u16, buf: []u8) !void {
    const peer = &self.peers[slot];
    peer.recv_pending = true;
    errdefer peer.recv_pending = false;
    try proxy_tls.transport(&self.io, peer.proxy_tls).recv(
        .{ .fd = peer.fd, .buf = buf },
        &peer.recv_completion,
        self,
        peerRecvCompleteFor(@TypeOf(self.*)),
    );
}

/// Start the async MSE initiator handshake for an outbound peer.
fn startMseInitiator(self: anytype, slot: u16) !void {
    const peer = &self.peers[slot];
    _ = self.getTorrentContext(peer.torrent_id) orelse return error.TorrentNotFound;
    const swarm_hash = self.selectedPeerSwarmHash(peer);

    // Allocate MSE initiator state
    const mi = try self.allocator.create(mse.MseInitiatorHandshake);
    mi.* = mse.MseInitiatorHandshake.init(&self.random, swarm_hash, self.encryption_mode);
    peer.mse_initiator = mi;

    // Get first action (send DH key)
    const action = mi.start();
    switch (action) {
        .send => |data| {
            peer.state = .mse_handshake_send;
            submitUntrackedSend(self, slot, data) catch {
                return error.SubmitFailed;
            };
        },
        else => return error.UnexpectedAction,
    }
}

/// Determine whether to initiate MSE on an outbound connection.
fn shouldInitiateMse(self: anytype, peer: *const Peer) bool {
    if (!self.encryption_mode.initiates()) return false;
    // Don't retry MSE if this peer previously rejected it
    if (peer.mse_rejected) return false;
    // Don't MSE if we're in fallback mode (reconnecting without MSE)
    return !peer.mse_fallback;
}

/// Factory: callback for an untracked peer send (handshake / MSE /
/// state-machine transition messages). Driven by `Peer.send_completion`.
/// Tracked sends (PendingSend) use `pendingSendCompleteFor` instead.
pub fn peerSendCompleteFor(comptime EL: type) io_interface.Callback {
    return struct {
        fn cb(
            userdata: ?*anyopaque,
            completion: *io_interface.Completion,
            result: io_interface.Result,
        ) io_interface.CallbackAction {
            const self: *EL = @ptrCast(@alignCast(userdata.?));
            const peer: *Peer = @fieldParentPtr("send_completion", completion);
            const offset = @intFromPtr(peer) - @intFromPtr(self.peers.ptr);
            const slot: u16 = @intCast(offset / @sizeOf(Peer));
            const res: i32 = switch (result) {
                .send => |r| if (r) |n|
                    std.math.cast(i32, n) orelse std.math.maxInt(i32)
                else |_|
                    -1,
                else => -1,
            };
            handleSendResult(self, slot, null, res);
            return .disarm;
        }
    }.cb;
}

/// Factory: callback for a tracked peer send (PendingSend with a
/// heap-owned or vectored buffer). Driven by `PendingSend.completion`.
/// Recovers the PendingSend pointer via `@fieldParentPtr` and passes it
/// straight to `handleSendResult` — no lookup needed.
pub fn pendingSendCompleteFor(comptime EL: type) io_interface.Callback {
    return struct {
        fn cb(
            userdata: ?*anyopaque,
            completion: *io_interface.Completion,
            result: io_interface.Result,
        ) io_interface.CallbackAction {
            const self: *EL = @ptrCast(@alignCast(userdata.?));
            const ps: *PendingSend = @fieldParentPtr("completion", completion);
            const res: i32 = switch (result) {
                .send => |r| if (r) |n|
                    std.math.cast(i32, n) orelse std.math.maxInt(i32)
                else |_|
                    -1,
                .sendmsg => |r| if (r) |n|
                    std.math.cast(i32, n) orelse std.math.maxInt(i32)
                else |_|
                    -1,
                else => -1,
            };
            handleSendResult(self, ps.slot, ps, res);
            return .disarm;
        }
    }.cb;
}

fn handleSendResult(self: anytype, slot: u16, pending_send: ?*PendingSend, send_res: i32) void {
    if (pending_send) |ps| {
        ps.in_flight = false;
        // The peer that this belonged to is gone. Its slot may belong to
        // another peer by now, so do not touch `self.peers[slot]`.
        if (ps.abandoned) {
            self.freePendingSend(ps);
            return;
        }
    }
    const peer = &self.peers[slot];
    if (pending_send) |ps| {
        if (peer.send_inflight == ps) peer.send_inflight = null;
    } else {
        peer.untracked_send_pending = false;
        if (peer.state == .disconnecting) return self.completeDisconnectingPeerCompletion(slot);
        // Stale CQE from a previously-closed fd.
        if (peer.state == .free) return;
    }

    if (send_res <= 0) {
        if (pending_send) |ps| self.freePendingSend(ps);
        // Guard: if the peer is reconnecting (connecting state), this is a stale
        // send CQE from the previous connection's fd. Ignore it.
        if (peer.state == .connecting) {
            peer.send_pending = peer.send_head != null or peer.untracked_send_pending;
            log.debug("ignoring stale send error during reconnect", .{ .slot = slot });
            return;
        }
        // MSE fallback: if send failed during MSE handshake and mode is "preferred",
        // try reconnecting without MSE
        if (peer.state == .mse_handshake_send and self.encryption_mode == .preferred and !peer.mse_fallback) {
            peer.send_pending = peer.send_head != null or peer.untracked_send_pending;
            log.debug("MSE send failed, attempting plaintext fallback", .{ .slot = slot, .result = send_res });
            attemptMseFallback(self, slot);
            return;
        }
        self.removePeer(slot);
        return;
    }

    // Finish a short send before anything else happens on the connection.
    const bytes_sent: usize = @intCast(send_res);
    if (pending_send) |ps| {
        const more = self.continuePendingSend(ps, bytes_sent) catch {
            self.removePeer(slot);
            return;
        };
        if (more) return;
        self.freePendingSend(ps);
    } else if (bytes_sent < peer.untracked_unsent.len) {
        submitUntrackedSend(self, slot, peer.untracked_unsent[bytes_sent..]) catch self.removePeer(slot);
        return;
    }
    self.submitNextPendingSend(slot) catch {
        self.removePeer(slot);
        return;
    };

    peer.send_pending = peer.send_head != null or peer.untracked_send_pending;

    switch (peer.state) {
        .mse_handshake_send => {
            if (peer.mse_initiator) |mi| {
                const action = mi.feedSend();
                executeMseAction(self, slot, action, true);
            } else {
                self.removePeer(slot);
            }
        },
        .mse_resp_send => {
            if (peer.mse_responder) |mr| {
                const action = mr.feedSend();
                executeMseAction(self, slot, action, false);
            } else {
                self.removePeer(slot);
            }
        },
        .active_recv_header, .active_recv_body => {
            // Piece request sent or other send completed
            // If we have more pipeline slots, send more requests
            const policy = @import("peer_policy.zig");
            policy.tryFillPipeline(self, slot) catch {
                self.removePeer(slot);
            };
        },
        else => peer_steps.sent(self, slot),
    }
}

pub fn handleRecv(self: anytype, slot: u16, cqe: linux.io_uring_cqe) void {
    handleRecvResult(self, slot, cqe.res);
}

/// Factory: callback bound to `Peer.recv_completion`. The completion's
/// address lets us recover the owning `Peer` (via @fieldParentPtr) and
/// from there the slot index in `EventLoop.peers`. `userdata` carries
/// the owning `*EL`.
pub fn peerRecvCompleteFor(comptime EL: type) io_interface.Callback {
    return struct {
        fn cb(
            userdata: ?*anyopaque,
            completion: *io_interface.Completion,
            result: io_interface.Result,
        ) io_interface.CallbackAction {
            const self: *EL = @ptrCast(@alignCast(userdata.?));
            const peer: *Peer = @fieldParentPtr("recv_completion", completion);
            const offset = @intFromPtr(peer) - @intFromPtr(self.peers.ptr);
            const slot: u16 = @intCast(offset / @sizeOf(Peer));

            const res: i32 = switch (result) {
                .recv => |r| if (r) |n|
                    std.math.cast(i32, n) orelse std.math.maxInt(i32)
                else |err|
                    errToCqeRes(err),
                else => unreachable,
            };
            handleRecvResult(self, slot, res);
            return .disarm;
        }
    }.cb;
}

/// Translate a recv error into a synthetic negative cqe.res value.
/// Matches the kernel's convention that errors are negative errnos. The
/// exact mapping is unimportant — `handleRecvResult` only checks `<= 0`.
inline fn errToCqeRes(_: anyerror) i32 {
    return -1;
}

fn handleRecvResult(self: anytype, slot: u16, recv_res: i32) void {
    const peer = &self.peers[slot];

    if (peer.state == .disconnecting) {
        peer.recv_pending = false;
        self.completeDisconnectingPeerCompletion(slot);
        return;
    }

    // Guard: if the peer slot was already freed (stale CQE from a
    // previously-closed fd), ignore the completion entirely.
    if (peer.state == .free) return;
    peer.recv_pending = false;

    if (recv_res <= 0) {
        // Guard: if the peer is reconnecting (connecting state), this is a stale
        // recv CQE from the previous connection's fd. Ignore it.
        if (peer.state == .connecting) {
            log.debug("ignoring stale receive error during reconnect", .{ .slot = slot });
            return;
        }
        // MSE fallback: if MSE handshake recv failed and mode is "preferred",
        // reconnect without MSE. Never dial a peer that dialed us: its port is
        // not the one it listens on, and we do not know its torrent yet.
        if (peer.mode == .outbound and peer.state == .mse_handshake_recv) {
            if (self.encryption_mode == .preferred and !peer.mse_fallback) {
                log.debug("MSE receive failed, attempting plaintext fallback", .{ .slot = slot, .state = @tagName(peer.state), .result = recv_res });
                attemptMseFallback(self, slot);
                return;
            }
        }
        self.removePeer(slot);
        return;
    }
    const n: usize = @intCast(recv_res);

    // The MSE state machine has its own buffers and encryption.
    switch (peer.state) {
        .mse_handshake_recv => {
            if (peer.mse_initiator) |mi| {
                const action = mi.feedRecv(n);
                if (peer_steps.redialForNewKey(self, slot)) return;
                executeMseAction(self, slot, action, true);
            } else {
                self.removePeer(slot);
            }
        },
        .mse_resp_recv => {
            if (peer.mse_responder) |mr| {
                const action = mr.feedRecv(n);
                executeMseAction(self, slot, action, false);
            } else {
                self.removePeer(slot);
            }
        },
        else => peer_steps.received(self, slot, n),
    }
}

// ── MSE async handshake helpers ──────────────────────────

/// Execute an MseAction returned by the async state machine.
/// `is_initiator` controls which state (mse_handshake_* vs mse_resp_*) to use.
fn executeMseAction(self: anytype, slot: u16, action: mse.MseAction, is_initiator: bool) void {
    const peer = &self.peers[slot];
    switch (action) {
        .send => |data| {
            const state: PeerState = if (is_initiator) .mse_handshake_send else .mse_resp_send;
            peer.state = state;
            submitUntrackedSend(self, slot, data) catch {
                handleMseFailure(self, slot, is_initiator);
                return;
            };
        },
        .recv => |buf| {
            const state: PeerState = if (is_initiator) .mse_handshake_recv else .mse_resp_recv;
            peer.state = state;
            submitPeerRecv(self, slot, buf) catch {
                handleMseFailure(self, slot, is_initiator);
                return;
            };
        },
        .complete => {
            // MSE handshake succeeded -- extract crypto state and proceed to BT handshake
            if (is_initiator) {
                if (peer.mse_initiator) |mi| {
                    const result = mi.result();
                    self.allocator.destroy(mi);
                    peer.mse_initiator = null;
                    peer.installCrypto(self.allocator, result) catch {
                        log.debug("MSE crypto allocation failed, disconnecting", .{ .slot = slot });
                        self.removePeer(slot);
                        return;
                    };
                    log.info("initiator MSE handshake complete", .{
                        .slot = slot,
                        .method = if (peer.isEncrypted()) "RC4" else "plaintext",
                    });
                    // Proceed to BT handshake
                    peer_steps.sendOutboundHandshake(self, slot);
                } else {
                    self.removePeer(slot);
                }
            } else {
                if (peer.mse_responder) |mr| {
                    peer.installCrypto(self.allocator, mr.result()) catch {
                        log.debug("MSE crypto allocation failed, disconnecting", .{ .slot = slot });
                        self.removePeer(slot);
                        return;
                    };
                    if (!peer_steps.rememberMseTorrent(self, slot)) return;
                    // The peer may have put its BT handshake inside the MSE handshake.
                    const payload = mr.initialPayload();
                    @memcpy(peer.handshake_buf[0..payload.len], payload);
                    peer.handshake_offset = payload.len;
                    self.allocator.destroy(mr);
                    peer.mse_responder = null;
                    log.info("responder MSE handshake complete", .{
                        .slot = slot,
                        .method = if (peer.isEncrypted()) "RC4" else "plaintext",
                    });
                    // Now receive the BT handshake (which follows MSE)
                    peer.state = .inbound_handshake_recv;
                    peer_steps.continueInboundHandshake(self, slot);
                } else {
                    self.removePeer(slot);
                }
            }
        },
        .failed => |err| {
            log.debug("MSE handshake failed", .{ .slot = slot, .reason = @tagName(err) });
            handleMseFailure(self, slot, is_initiator);
        },
    }
}

/// Handle MSE failure -- either fallback to plaintext or disconnect.
fn handleMseFailure(self: anytype, slot: u16, is_initiator: bool) void {
    const peer = &self.peers[slot];

    // Clean up MSE state
    if (is_initiator) {
        if (peer.mse_initiator) |mi| {
            self.allocator.destroy(mi);
            peer.mse_initiator = null;
        }
    } else {
        if (peer.mse_responder) |mr| {
            self.allocator.destroy(mr);
            peer.mse_responder = null;
        }
    }

    // If mode is "preferred" and we're the initiator, try reconnecting without MSE
    if (is_initiator and self.encryption_mode == .preferred and !peer.mse_fallback) {
        attemptMseFallback(self, slot);
        return;
    }

    // If mode is "enabled" and we're the responder, fall back to treating
    // the data as a plaintext BT handshake (handled in handleAccept)
    if (!is_initiator and self.encryption_mode != .forced) {
        // The connection is already established -- just switch to inbound BT handshake.
        // Note: we already consumed some bytes during MSE scanning so we can't easily
        // re-parse them. Disconnect and let the peer reconnect.
        self.removePeer(slot);
        return;
    }

    self.removePeer(slot);
}

/// Attempt to reconnect to a peer without MSE (plaintext fallback).
fn attemptMseFallback(self: anytype, slot: u16) void {
    const peer = &self.peers[slot];
    log.info("MSE failed, attempting plaintext fallback", .{ .slot = slot });

    // Mark that this peer rejected MSE so we don't retry
    // We need to remember this across the reconnect
    peer.mse_rejected = true;
    peer.mse_fallback = true;
    redial(self, slot);
}

/// Replaces the connection of an outbound peer during its MSE handshake.
pub fn redial(self: anytype, slot: u16) void {
    const peer = &self.peers[slot];
    std.debug.assert(peer.mode == .outbound);
    std.debug.assert(peer.transport == .tcp);
    if (self.draining) return self.removePeer(slot);
    const address = peer.address;
    const torrent_id = peer.torrent_id;

    // Close the current connection. Route through `self.io.closeSocket`
    // so SimIO's synthetic-fd path stays sound (raw `posix.close` panics
    // with BADF — `unreachable, // Always a race condition` — on a SimIO
    // synthetic fd) and the io_uring policy stays uniform across all
    // daemon paths.
    if (peer.fd >= 0) {
        self.io.closeSocket(peer.fd);
        peer.fd = -1;
    }
    // Clean up MSE state. Safe here because redial is only
    // entered from the recv/send completion path: the op's CQE just
    // fired, and the MSE state machine never has more than
    // one op in flight at a time (it alternates send / recv per
    // phase). So the kernel is no longer holding a pointer into
    // the about-to-be-freed `mi` buffer.
    if (peer.mse_initiator) |mi| {
        self.allocator.destroy(mi);
        peer.mse_initiator = null;
    }
    std.debug.assert(peer.mse_responder == null);

    if (peer.proxy_tls) |tunnel| {
        peer.proxy_tls = null;
        tunnel.release();
    }

    // Reset peer state for reconnect
    peer.state = .connecting;
    peer.clearCrypto(self.allocator);
    peer.handshake_offset = 0;
    peer.send_pending = peer.send_head != null or peer.untracked_send_pending;

    // Submit async socket creation — peerSocketComplete will configure
    // the fd and chain the connect.
    peer.connect_pending = true;
    self.startHalfOpen(peer);
    bound_socket.open(
        &self.io,
        &self.source,
        &peer.opening,
        .{ .connect_tcp = self.proxy_endpoint(address) },
        &peer.connect_completion,
        self,
        peerSocketCompleteFor(@TypeOf(self.*)),
    ) catch {
        peer.connect_pending = false;
        self.removePeer(slot);
        return;
    };
    peer.torrent_id = torrent_id;
}

/// Start an inbound MSE responder handshake for a peer that sent
/// non-BT-protocol bytes.
/// `bytes_received` is the number of bytes already in `peer.handshake_buf`
/// from the initial inbound recv (may be more than 1).
pub fn startMseResponder(self: anytype, slot: u16, bytes_received: usize) void {
    const peer = &self.peers[slot];

    if (self.mse_req2_to_hash.count() == 0) {
        self.removePeer(slot);
        return;
    }

    // Allocate responder state
    const mr = self.allocator.create(mse.MseResponderHandshake) catch {
        self.removePeer(slot);
        return;
    };
    mr.* = mse.MseResponderHandshake.initWithLookup(&self.random, &self.mse_req2_to_hash, self.encryption_mode);
    peer.mse_responder = mr;

    // Copy all bytes already received into the DH key buffer.
    // The initial inbound recv is for 68 bytes (BT handshake size), so we may
    // have received up to 68 bytes of the initiator's DH key (96 bytes total).
    const copy_len = @min(bytes_received, mse.dh_key_size);
    @memcpy(mr.peer_public_key[0..copy_len], peer.handshake_buf[0..copy_len]);
    mr.recv_offset = copy_len;

    if (mr.recv_offset < mse.dh_key_size) {
        peer.state = .mse_resp_recv;
        const recv_buf = mr.peer_public_key[mr.recv_offset..];
        submitPeerRecv(self, slot, recv_buf) catch {
            self.removePeer(slot);
            return;
        };
    } else {
        // Already have the full DH key -- feed it directly.
        const action = mr.feedRecv(mse.dh_key_size);
        executeMseAction(self, slot, action, false);
    }
}

test "handshake receive rejects invalid protocol prefix" {
    const event_loop_mod = @import("event_loop.zig");
    const SimIO = @import("sim_io.zig").SimIO;
    const EL = event_loop_mod.EventLoopOf(SimIO);

    const sim_io = try SimIO.init(std.testing.allocator, .{ .seed = 0x5150 });
    var el = try EL.initBareWithIO(std.testing.allocator, sim_io, 0);
    defer el.deinit();

    const info_hash = @as([20]u8, @splat(0xAA));
    const peer_id = @as([20]u8, @splat(0xBB));
    const empty_fds = [_]posix.fd_t{};
    const torrent_id = try el.addTorrentContext(.{
        .shared_fds = empty_fds[0..],
        .info_hash = info_hash,
        .peer_id = peer_id,
    });

    const slot: u16 = 0;
    const peer = &el.peers[slot];
    peer.* = Peer{
        .fd = -1,
        .state = .handshake_recv,
        .mode = .outbound,
        .torrent_id = torrent_id,
    };
    el.peer_count = 1;
    el.markActivePeer(slot);
    el.attachPeerToTorrent(torrent_id, slot);

    var handshake = pw.serializeHandshake(info_hash, peer_id);
    handshake[1] = 'X';
    @memcpy(peer.handshake_buf[0..68], &handshake);

    handleRecvResult(&el, slot, 68);

    try std.testing.expectEqual(PeerState.free, el.peers[slot].state);
}

test "an inbound handshake is told apart from a key however it is cut" {
    const SimIO = @import("sim_io.zig").SimIO;
    const EL = @import("event_loop.zig").EventLoopOf(SimIO);
    const torrent: [20]u8 = @splat(0xAA);
    var key: [68]u8 = @splat(0x55);
    @memcpy(key[0..8], "\x13BitTorr");
    const handshake = pw.serializeHandshake(torrent, @splat(0xBB));

    // Every cut is independent, and the 768-bit DH key that an MSE responder
    // generates dominates the run, so the cases share a small worker pool.
    const Shared = struct {
        const cuts = 67;
        const case_count = 2 * cuts * 2;

        key: *const [68]u8,
        handshake: *const [68]u8,
        torrent: [20]u8,
        next: std.atomic.Value(usize) = .init(0),
        failed: ?anyerror = null,
        mutex: std.atomic.Mutex = .unlocked,

        fn check(self: *@This(), index: usize) !void {
            const is_key = index < cuts * 2;
            const bytes: []const u8 = if (is_key) self.key else self.handshake;
            const rem = index % (cuts * 2);
            const cut = 1 + rem / 2;
            const mode: mse.EncryptionMode = if (rem % 2 == 0) .forced else .enabled;
            var el = try EL.initBareWithIOCapacity(std.testing.allocator, try SimIO.init(std.testing.allocator, .{
                .pending_capacity = 64,
                .socket_capacity = 2,
                .recv_queue_capacity_bytes = 256,
            }), 0, 4);
            defer el.deinit();
            el.encryption_mode = mode;
            const id = try el.addTorrentContext(.{ .shared_fds = &.{}, .info_hash = self.torrent, .peer_id = @splat(0xCC) });
            const fds = try el.io.createSocketpair();
            const slot = try el.addInboundPeer(id, fds[0], net.Address.initIp4(.{ 10, 0, 0, 1 }, 6881));
            const peer = &el.peers[slot];
            for ([_][]const u8{ bytes[0..cut], bytes[cut..] }) |part| {
                var completion: io_interface.Completion = .{};
                try el.io.send(.{ .fd = fds[1], .buf = part }, &completion, null, struct {
                    fn sent(_: ?*anyopaque, _: *io_interface.Completion, _: io_interface.Result) io_interface.CallbackAction {
                        return .disarm;
                    }
                }.sent);
                for (0..4) |_| try el.tick();
            }
            if (is_key) {
                try std.testing.expectEqual(.mse_resp_recv, peer.state);
                const have = peer.mse_responder.?.recv_offset;
                try std.testing.expectEqualSlices(u8, bytes[0..have], peer.mse_responder.?.peer_public_key[0..have]);
            } else {
                try std.testing.expectEqual(mode == .forced, peer.state == .free or peer.state == .disconnecting);
                try std.testing.expectEqual(null, peer.mse_responder);
            }
        }

        fn work(self: *@This()) void {
            while (true) {
                const index = self.next.fetchAdd(1, .monotonic);
                if (index >= case_count) return;
                self.check(index) catch |err| {
                    while (!self.mutex.tryLock()) std.atomic.spinLoopHint();
                    defer self.mutex.unlock();
                    if (self.failed == null) self.failed = err;
                };
            }
        }
    };
    var shared: Shared = .{ .key = &key, .handshake = &handshake, .torrent = torrent };
    const worker_count = @min(16, @max(1, std.Thread.getCpuCount() catch 1));
    var threads: [16]std.Thread = undefined;
    var started: usize = 0;
    // This thread works too, and does everything if no other can start.
    while (started + 1 < worker_count) : (started += 1) {
        threads[started] = std.Thread.spawn(.{}, Shared.work, .{&shared}) catch break;
    }
    shared.work();
    for (threads[0..started]) |worker| worker.join();
    if (shared.failed) |err| return err;
}

test "a peer whose torrent is removed during its encryption handshake is dropped" {
    const SimIO = @import("sim_io.zig").SimIO;
    const EL = @import("event_loop.zig").EventLoopOf(SimIO);
    var el = try EL.initBareWithIO(std.testing.allocator, try SimIO.init(std.testing.allocator, .{ .socket_capacity = 2 }), 0);
    defer el.deinit();
    const removed: [20]u8 = @splat(0xAA);
    const id = try el.addTorrentContext(.{ .shared_fds = &.{}, .info_hash = @splat(0xBB), .peer_id = @splat(0xCC) });
    const fds = try el.io.createSocketpair();
    const slot = try el.addInboundPeer(id, fds[0], .initIp4(.{ 10, 0, 0, 1 }, 6881));
    const responder = try std.testing.allocator.create(mse.MseResponderHandshake);
    responder.* = .initWithLookup(&el.random, &el.mse_req2_to_hash, .enabled);
    responder.matched_hash = removed;
    el.peers[slot].mse_responder = responder;
    try std.testing.expect(!peer_steps.rememberMseTorrent(&el, slot));
    try std.testing.expectEqual(0, el.peer_count);
    for (0..4) |_| try el.tick();
    try std.testing.expectEqual(.free, el.peers[slot].state);
}

test "a peer without encryption is dialed again without, except during shutdown" {
    const SimIO = @import("sim_io.zig").SimIO;
    const EL = @import("event_loop.zig").EventLoopOf(SimIO);
    for ([_]bool{ false, true }) |is_draining| {
        var el = try EL.initBareWithIO(std.testing.allocator, try SimIO.init(std.testing.allocator, .{ .socket_capacity = 2, .faults = .{ .connect_latency_ns = std.time.ns_per_s } }), 0);
        defer el.deinit();
        el.encryption_mode = .preferred;
        const id = try el.addTorrentContext(.{ .shared_fds = &.{}, .info_hash = @splat(0xAA), .peer_id = @splat(0xCC) });
        const fds = try el.io.createSocketpair();
        const peer = &el.peers[0];
        peer.* = .{ .fd = fds[0], .state = .connecting, .torrent_id = id, .address = .initIp4(.{ 10, 0, 0, 1 }, 6881) };
        el.peer_count = 1;
        el.markActivePeer(0);
        el.attachPeerToTorrent(id, 0);
        handleConnectResult(&el, 0, 0);
        for (0..4) |_| try el.tick();
        try std.testing.expectEqual(.mse_handshake_recv, peer.state);

        el.draining = is_draining;
        el.io.closeSocket(fds[1]);
        for (0..4) |_| try el.tick();
        try std.testing.expectEqual(!is_draining, peer.mse_fallback);
        try std.testing.expectEqual(@intFromBool(!is_draining), el.peer_count);
    }
}

test "body completion does not re-arm a slot removed by message processing" {
    const event_loop_mod = @import("event_loop.zig");
    const SimIO = @import("sim_io.zig").SimIO;
    const session_mod = @import("../torrent/session.zig");
    const layout_mod = @import("../torrent/layout.zig");
    const EL = event_loop_mod.EventLoopOf(SimIO);

    const sim_io = try SimIO.init(std.testing.allocator, .{ .seed = 0x5151 });
    var el = try EL.initBareWithIO(std.testing.allocator, sim_io, 0);
    defer el.deinit();

    var fake_session = session_mod.Session{
        .torrent_bytes = &.{},
        .metainfo = undefined,
        .layout = layout_mod.Layout{
            .piece_length = 16 * 1024,
            .piece_count = 9,
            .total_size = 9 * 16 * 1024,
            .files = &.{},
        },
        .manifest = undefined,
        .pieces_allocator = std.testing.allocator,
    };
    const empty_fds = [_]posix.fd_t{};
    const torrent_id = try el.addTorrentContext(.{
        .session = &fake_session,
        .shared_fds = empty_fds[0..],
        .info_hash = @as([20]u8, @splat(0)),
        .peer_id = @as([20]u8, @splat(0)),
    });

    const slot: u16 = 0;
    const peer = &el.peers[slot];
    peer.* = Peer{
        .fd = -1,
        .state = .active_recv_body,
        .mode = .outbound,
        .torrent_id = torrent_id,
    };
    el.peer_count = 1;
    el.markActivePeer(slot);
    el.attachPeerToTorrent(torrent_id, slot);

    peer.small_body_buf[0] = 5;
    peer.small_body_buf[1] = 0x80;
    peer.body_buf = peer.small_body_buf[0..2];
    peer.body_expected = 2;
    peer.body_offset = 0;

    handleRecvResult(&el, slot, 2);

    try std.testing.expectEqual(PeerState.free, el.peers[slot].state);
}

test "plaintext TCP handshake installs no PeerCrypto" {
    const SimIO = @import("sim_io.zig").SimIO;
    const EL = @import("event_loop.zig").EventLoopOf(SimIO);
    var el = try EL.initBareWithIO(std.testing.allocator, try SimIO.init(std.testing.allocator, .{
        .socket_capacity = 4,
        .recv_queue_capacity_bytes = 1024,
    }), 0);
    defer el.deinit();
    el.encryption_mode = .preferred;
    const info_hash: [20]u8 = @splat(0xAB);
    const tid = try el.addTorrentContext(.{ .shared_fds = &.{}, .info_hash = info_hash, .peer_id = @splat(0xCC) });
    const fds = try el.io.createSocketpair();
    const slot = try el.addInboundPeer(tid, fds[0], net.Address.initIp4(.{ 10, 0, 0, 4 }, 6881));
    const hs = pw.serializeHandshake(info_hash, @splat('q'));
    try el.io.pushSocketRecvBytes(fds[0], &hs);
    for (0..16) |_| try el.tick();
    const peer = &el.peers[slot];
    try std.testing.expect(peer.crypto == null);
    try std.testing.expect(!peer.isEncrypted());
    try std.testing.expectEqual(@as(u16, 1), el.peer_count);
    el.removePeer(slot);
    for (0..8) |_| try el.tick();
    try std.testing.expect(el.peers[slot].crypto == null);
}

test "MSE crypto OOM disconnects the TCP initiator instead of continuing plaintext" {
    const SimIO = @import("sim_io.zig").SimIO;
    const EL = @import("event_loop.zig").EventLoopOf(SimIO);
    const Rc4 = @import("../crypto/rc4.zig").Rc4;
    var fail = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    const allocator = fail.allocator();
    var el = try EL.initBareWithIO(allocator, try SimIO.init(std.testing.allocator, .{
        .socket_capacity = 4,
        .recv_queue_capacity_bytes = 1024,
    }), 0);
    defer {
        fail.fail_index = std.math.maxInt(usize);
        el.deinit();
    }
    const info_hash: [20]u8 = @splat(0xBC);
    const tid = try el.addTorrentContext(.{ .shared_fds = &.{}, .info_hash = info_hash, .peer_id = @splat(0xCC) });
    const fds = try el.io.createSocketpair();
    const peer = &el.peers[0];
    peer.* = .{
        .fd = fds[0],
        .state = .mse_handshake_recv,
        .mode = .outbound,
        .torrent_id = tid,
        .address = net.Address.initIp4(.{ 10, 0, 0, 5 }, 6881),
    };
    el.peer_count = 1;
    el.markActivePeer(0);
    el.attachPeerToTorrent(tid, 0);

    const mi = try allocator.create(mse.MseInitiatorHandshake);
    var rng = @import("../runtime/random.zig").Random.simRandom(7);
    mi.* = .init(&rng, info_hash, .forced);
    const key: [20]u8 = @splat(0x42);
    mi.enc_cipher = Rc4.initDiscardBep6(&key);
    mi.dec_cipher = Rc4.initDiscardBep6(&key);
    mi.crypto_method = mse.crypto_rc4;
    peer.mse_initiator = mi;

    fail.fail_index = fail.alloc_index;
    executeMseAction(&el, 0, .complete, true);

    try std.testing.expectEqual(@as(u16, 0), el.peer_count);
    try std.testing.expectEqual(PeerState.free, el.peers[0].state);
    try std.testing.expect(el.peers[0].crypto == null);
}

test "MSE crypto OOM disconnects the TCP responder instead of continuing plaintext" {
    const SimIO = @import("sim_io.zig").SimIO;
    const EL = @import("event_loop.zig").EventLoopOf(SimIO);
    const Rc4 = @import("../crypto/rc4.zig").Rc4;
    var fail = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    const allocator = fail.allocator();
    var el = try EL.initBareWithIO(allocator, try SimIO.init(std.testing.allocator, .{
        .socket_capacity = 4,
        .recv_queue_capacity_bytes = 1024,
    }), 0);
    defer {
        fail.fail_index = std.math.maxInt(usize);
        el.deinit();
    }
    const info_hash: [20]u8 = @splat(0xBD);
    _ = try el.addTorrentContext(.{ .shared_fds = &.{}, .info_hash = info_hash, .peer_id = @splat(0xCC) });
    const fds = try el.io.createSocketpair();
    const peer = &el.peers[0];
    peer.* = .{
        .fd = fds[0],
        .state = .mse_resp_recv,
        .mode = .inbound,
        .address = net.Address.initIp4(.{ 10, 0, 0, 6 }, 6881),
    };
    el.peer_count = 1;
    el.markActivePeer(0);

    const known_hashes = [_][20]u8{info_hash};
    const mr = try allocator.create(mse.MseResponderHandshake);
    var rng = @import("../runtime/random.zig").Random.simRandom(9);
    mr.* = .init(&rng, &known_hashes, .forced);
    mr.matched_hash = info_hash;
    const key: [20]u8 = @splat(0x43);
    mr.enc_cipher = Rc4.initDiscardBep6(&key);
    mr.dec_cipher = Rc4.initDiscardBep6(&key);
    mr.crypto_method = mse.crypto_rc4;
    peer.mse_responder = mr;

    fail.fail_index = fail.alloc_index;
    executeMseAction(&el, 0, .complete, false);

    try std.testing.expectEqual(@as(u16, 0), el.peer_count);
    try std.testing.expectEqual(PeerState.free, el.peers[0].state);
    try std.testing.expect(el.peers[0].crypto == null);
}

test "MSE fallback clears installed peer crypto state" {
    const SimIO = @import("sim_io.zig").SimIO;
    const EL = @import("event_loop.zig").EventLoopOf(SimIO);
    const Rc4 = @import("../crypto/rc4.zig").Rc4;
    var el = try EL.initBareWithIO(std.testing.allocator, try SimIO.init(std.testing.allocator, .{
        .socket_capacity = 4,
        .faults = .{ .connect_latency_ns = std.time.ns_per_s },
    }), 0);
    defer el.deinit();
    el.encryption_mode = .preferred;
    const info_hash: [20]u8 = @splat(0xAA);
    const tid = try el.addTorrentContext(.{ .shared_fds = &.{}, .info_hash = info_hash, .peer_id = @splat(0xCC) });
    const fds = try el.io.createSocketpair();
    const peer = &el.peers[0];
    peer.* = .{
        .fd = fds[0],
        .state = .connecting,
        .torrent_id = tid,
        .address = net.Address.initIp4(.{ 10, 0, 0, 1 }, 6881),
    };
    el.peer_count = 1;
    el.markActivePeer(0);
    el.attachPeerToTorrent(tid, 0);
    handleConnectResult(&el, 0, 0);
    for (0..4) |_| try el.tick();
    try std.testing.expectEqual(PeerState.mse_handshake_recv, peer.state);

    const key: [20]u8 = @splat(0x44);
    try peer.installCrypto(el.allocator, .{
        .encrypt = Rc4.initDiscardBep6(&key),
        .decrypt = Rc4.initDiscardBep6(&key),
        .crypto_method = mse.crypto_rc4,
    });
    try std.testing.expect(peer.crypto != null);

    el.io.closeSocket(fds[1]);
    for (0..4) |_| try el.tick();
    try std.testing.expect(peer.mse_fallback);
    try std.testing.expect(peer.crypto == null);
    try std.testing.expect(!peer.isEncrypted());
    try std.testing.expectEqual(@as(u16, 1), el.peer_count);
}
