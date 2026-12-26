//! One contract for every IO backend.
//!
//! The same random sequence of operations runs against SimIO, io_uring and
//! the readiness-based backends of this system. The backends may answer
//! differently, but each answer must be one that `io_interface.zig` allows.
//! Every kind of answer is also recorded: what a real backend did, SimIO
//! must be able to do too, or simulations are kinder than the kernel.

const std = @import("std");
const printReport = @import("logging").report;
const builtin = @import("builtin");
const testing = std.testing;
const is_macos = builtin.os.tag == .macos;
const varuna = @import("varuna");
const posix = @import("posix_compat");
const net = @import("net_compat");
const thread = @import("thread_compat");

const ifc = varuna.io.io_interface;
const SimIO = varuna.io.sim_io.SimIO;
const Completion = ifc.Completion;
const Result = ifc.Result;
const CallbackAction = ifc.CallbackAction;

const is_linux = builtin.os.tag == .linux;
const RealIO = if (is_linux) varuna.io.real_io.RealIO else void;
const real_backends = if (is_linux)
    .{ RealIO, varuna.io.epoll_posix_io.EpollPosixIO, varuna.io.epoll_mmap_io.EpollMmapIO }
else
    .{ varuna.io.kqueue_posix_io.KqueuePosixIO, varuna.io.kqueue_mmap_io.KqueueMmapIO };

/// Something that a caller can observe.
const Seen = enum {
    recv_full,
    recv_part,
    recv_end,
    recv_reset,
    recv_canceled_by_close,
    recv_done_despite_close,
    send_full,
    send_part,
    send_to_closed_peer,
    send_canceled_by_close,
    send_done_despite_close,
    poll_ready,
    poll_canceled_by_close,
    connect_ok,
    connect_refused,
    connect_timed_out,
    accept_ok,
    accept_again,
    accept_canceled_by_close,
    timeout_ok,
    file_ok,
    file_out_of_order,
    cancel_wins,
    cancel_finds_nothing,
    cancel_too_late,
    cancel_answers_first,
    cancel_answers_last,
    callback_in_close,
    callback_in_cancel,
    callback_in_connect,
    callback_in_tick,
};
const Coverage = std.EnumSet(Seen);

const Where = enum { tick, submit, close, cancel, connect };
const Kind = enum { recv, send, poll, connect, accept, timeout, read, write, fsync, cancel };

const buffer_size = 16 * 1024;
const block_size = 4096;

const Side = struct {
    fd: posix.fd_t,
    closed: bool = false,
    receiving: bool = false,
    sending: bool = false,
    polling: bool = false,
    sent: u64 = 0,
    received: u64 = 0,
};

const Block = struct { busy: bool = false, valid: usize = 0, version: u64 = 0 };

fn Runner(comptime IO: type) type {
    return struct {
        const Self = @This();
        const is_sim = IO == SimIO;

        const Slot = struct {
            c: Completion = .{},
            run: *Self = undefined,
            busy: bool = false,
            kind: Kind = .timeout,
            /// Index into `sides` or `blocks`.
            index: usize = 0,
            fd: posix.fd_t = -1,
            len: usize = 0,
            sequence: u64 = 0,
            started_ns: u64 = 0,
            wait_ns: ?u64 = null,
            refuses: bool = false,
            multishot: bool = false,
            fd_closed: bool = false,
            /// The cancel that is after this operation, or the operation
            /// that this cancel is after.
            other: ?*Slot = null,
            canceled: ?bool = null, // how it ended, while `other` is waiting
            buf: [buffer_size]u8 = undefined,
        };

        io: *IO,
        rng: std.Random.DefaultPrng,
        sides: [6]Side = undefined,
        slots: []Slot,
        blocks: [8]Block = @splat(.{}),
        file: posix.fd_t = -1,
        dir: posix.fd_t,
        listener: posix.fd_t = -1,
        accepting: bool = false,
        listener_closed: bool = false,
        address: net.Address = undefined,
        dead_address: net.Address = undefined,
        where: Where = .tick,
        depth: u32 = 0,
        ending: bool = false,
        sequence: u64 = 0,
        last_file_sequence: u64 = 0,
        coverage: Coverage = .empty,
        failure: ?[]const u8 = null,
        /// Every callback, in order, with its result.
        trace: std.hash.Wyhash = .init(0),

        fn random(self: *Self) std.Random {
            return self.rng.random();
        }

        fn broken(self: *Self, message: []const u8) void {
            if (self.failure == null) self.failure = message;
        }

        fn see(self: *Self, seen: Seen) void {
            self.coverage.insert(seen);
        }

        fn now(self: *Self) u64 {
            if (is_sim) return self.io.now();
            // The clock of the backends. On macOS it is not `CLOCK_MONOTONIC`.
            return @intCast(std.Io.Timestamp.now(testing.io, .awake).toNanoseconds());
        }

        /// The byte at `offset` of what side `index` sends.
        fn streamByte(index: usize, offset: u64) u8 {
            return @truncate((offset *% 31) +% (offset >> 8) +% index);
        }

        // ── Setup, with the operations under test ─────────────

        const Wait = struct {
            result: ?Result = null,
            fn callback(ud: ?*anyopaque, _: *Completion, result: Result) CallbackAction {
                const self: *Wait = @ptrCast(@alignCast(ud.?));
                self.result = result;
                return .disarm;
            }
        };

        fn finish(self: *Self, wait: *Wait) !Result {
            var patience = Patience{ .started_ns = self.now() };
            while (true) {
                if (wait.result) |result| return result;
                try self.passPatiently(&patience);
            }
        }

        const Patience = struct { started_ns: u64, passes: u32 = 0 };

        /// Real time counts for a real backend, because an fsync on a busy
        /// machine can take seconds.
        fn passPatiently(self: *Self, patience: *Patience) !void {
            patience.passes += 1;
            if (patience.passes > 20_000) {
                if (is_sim or self.now() - patience.started_ns > 60 * std.time.ns_per_s) return error.OperationNeverEnded;
                thread.sleep(std.time.ns_per_ms);
            }
            try self.pass();
        }

        fn newSocket(self: *Self) !posix.fd_t {
            var c = Completion{};
            var wait = Wait{};
            try self.io.socket(.{ .domain = posix.AF.INET, .sock_type = posix.SOCK.STREAM, .protocol = 0 }, &c, &wait, Wait.callback);
            return (try self.finish(&wait)).socket;
        }

        fn newAddress(self: *Self, listens: bool, fd_out: *posix.fd_t) !net.Address {
            const fd = try self.newSocket();
            fd_out.* = fd;
            var c = Completion{};
            var wait = Wait{};
            try self.io.bind(.{ .fd = fd, .addr = net.Address.initIp4(.{ 127, 0, 0, 1 }, 0) }, &c, &wait, Wait.callback);
            try (try self.finish(&wait)).bind;
            if (listens) {
                wait = .{};
                try self.io.listen(.{ .fd = fd, .backlog = 1 }, &c, &wait, Wait.callback);
                try (try self.finish(&wait)).listen;
            }
            if (is_sim) return self.io.localAddress(fd).?;
            var address: net.Address = undefined;
            var len: posix.socklen_t = @sizeOf(net.Address);
            try posix.getsockname(fd, &address.any, &len);
            return address;
        }

        fn openPair(self: *Self, first: usize) !void {
            const fds = if (is_sim) try self.io.createSocketpair() else blk: {
                const fds = try posix.socketpair(posix.AF.UNIX, posix.SOCK.STREAM, 0);
                for (fds) |fd| {
                    try posix.setNonblocking(fd);
                    try posix.setsockopt(fd, posix.SOL.SOCKET, posix.SO.SNDBUF, std.mem.asBytes(&@as(c_int, 4096)));
                }
                break :blk fds;
            };
            for (fds, first..) |fd, i| self.sides[i] = .{ .fd = fd };
        }

        // ── Submits ───────────────────────────────────────────

        fn freeSlot(self: *Self, kind: Kind) ?*Slot {
            for (self.slots) |*slot| {
                if (slot.busy or slot.other != null) continue;
                self.sequence += 1;
                slot.* = .{
                    .run = self,
                    .busy = true,
                    .kind = kind,
                    .sequence = self.sequence,
                    .started_ns = self.now(),
                };
                return slot;
            }
            return null;
        }

        /// Run `submit` and remember where callbacks come from meanwhile.
        fn from(self: *Self, where: Where) Where {
            defer self.where = where;
            return self.where;
        }

        fn submit(self: *Self, slot: *Slot, comptime op: []const u8, args: @FieldType(ifc.Operation, op)) !void {
            const before = self.from(if (comptime std.mem.eql(u8, op, "connect")) .connect else .submit);
            defer self.where = before;
            try @field(IO, op)(self.io, args, &slot.c, slot, callback);
        }

        fn startRecv(self: *Self, index: usize) !void {
            const side = &self.sides[index];
            if (side.closed or side.receiving) return;
            const slot = self.freeSlot(.recv) orelse return;
            side.receiving = true;
            slot.index = index;
            slot.len = self.random().intRangeAtMost(usize, 1, buffer_size);
            try self.submit(slot, "recv", .{ .fd = side.fd, .buf = slot.buf[0..slot.len] });
        }

        fn startSend(self: *Self, index: usize) !void {
            const side = &self.sides[index];
            if (side.closed or side.sending) return;
            const slot = self.freeSlot(.send) orelse return;
            side.sending = true;
            slot.index = index;
            slot.len = self.random().intRangeAtMost(usize, 1, buffer_size);
            for (slot.buf[0..slot.len], side.sent..) |*byte, offset| byte.* = streamByte(index, offset);
            try self.submit(slot, "send", .{ .fd = side.fd, .buf = slot.buf[0..slot.len], .flags = posix.MSG.NOSIGNAL });
        }

        fn startPoll(self: *Self, index: usize) !void {
            const side = &self.sides[index];
            if (side.closed or side.polling) return;
            const slot = self.freeSlot(.poll) orelse return;
            side.polling = true;
            slot.index = index;
            try self.submit(slot, "poll", .{ .fd = side.fd, .events = posix.POLL.IN });
        }

        fn startTimeout(self: *Self) !void {
            const slot = self.freeSlot(.timeout) orelse return;
            slot.wait_ns = self.random().uintLessThan(u64, 3 * std.time.ns_per_ms);
            try self.submit(slot, "timeout", .{ .ns = slot.wait_ns.? });
        }

        fn startConnect(self: *Self) !void {
            const fd = try self.newSocket();
            const slot = self.freeSlot(.connect) orelse return self.closeSocket(fd);
            slot.fd = fd;
            slot.refuses = self.random().uintLessThan(u32, 4) == 0;
            slot.wait_ns = self.random().uintLessThan(u64, 3 * std.time.ns_per_ms);
            const address = if (slot.refuses) self.dead_address else self.address;
            try self.submit(slot, "connect", .{ .fd = fd, .addr = address, .deadline_ns = slot.wait_ns });
        }

        fn startAccept(self: *Self) !void {
            if (self.accepting or self.listener_closed) return;
            const slot = self.freeSlot(.accept) orelse return;
            self.accepting = true;
            slot.fd = self.listener;
            slot.multishot = self.random().boolean();
            try self.submit(slot, "accept", .{ .fd = self.listener, .multishot = slot.multishot });
        }

        fn startFileOp(self: *Self) !void {
            const index = self.random().uintLessThan(usize, self.blocks.len);
            const block = &self.blocks[index];
            if (block.busy) return;
            const kind: Kind = if (block.valid == 0) .write else switch (self.random().uintLessThan(u32, 3)) {
                0 => .read,
                1 => .write,
                else => .fsync,
            };
            const slot = self.freeSlot(kind) orelse return;
            block.busy = true;
            slot.index = index;
            const offset = index * block_size;
            switch (kind) {
                .read => {
                    slot.len = block.valid;
                    try self.submit(slot, "read", .{ .fd = self.file, .buf = slot.buf[0..slot.len], .offset = offset });
                },
                .write => {
                    slot.len = block_size;
                    block.version = slot.sequence;
                    for (slot.buf[0..slot.len], 0..) |*byte, i| byte.* = streamByte(@truncate(block.version), i);
                    try self.submit(slot, "write", .{ .fd = self.file, .buf = slot.buf[0..slot.len], .offset = offset });
                },
                .fsync => try self.submit(slot, "fsync", .{ .fd = self.file }),
                else => unreachable,
            }
        }

        fn startCancel(self: *Self, target: *Slot) !void {
            if (!target.busy or target.other != null or target.kind == .cancel) return;
            const slot = self.freeSlot(.cancel) orelse return;
            slot.other = target;
            target.other = slot;
            const before = self.from(.cancel);
            defer self.where = before;
            try self.io.cancel(.{ .target = &target.c }, &slot.c, slot, callback);
        }

        fn closeSocket(self: *Self, fd: posix.fd_t) void {
            for (self.slots) |*slot| {
                if (!slot.busy) continue;
                switch (slot.kind) {
                    .recv, .send, .poll => slot.fd_closed = slot.fd_closed or self.sides[slot.index].fd == fd,
                    .connect, .accept => slot.fd_closed = slot.fd_closed or slot.fd == fd,
                    else => {},
                }
            }
            const before = self.from(.close);
            defer self.where = before;
            self.io.closeSocket(fd);
        }

        fn closeSide(self: *Self, index: usize) void {
            const side = &self.sides[index];
            if (side.closed) return;
            side.closed = true;
            self.closeSocket(side.fd);
        }

        // ── Results ───────────────────────────────────────────

        fn callback(ud: ?*anyopaque, c: *Completion, result: Result) CallbackAction {
            const slot: *Slot = @ptrCast(@alignCast(ud.?));
            const self = slot.run;
            if (!slot.busy) self.broken("an operation completed twice");
            if (c != &slot.c) self.broken("the callback got another completion");
            slot.busy = false;
            self.trace.update(std.mem.asBytes(&[_]u64{ slot.sequence, @backingInt(result), self.now() }));
            switch (result) {
                inline .recv, .send, .read, .write => |r| self.trace.update(std.mem.asBytes(&@as(u64, r catch 0))),
                else => {},
            }
            self.see(switch (self.where) {
                .tick => .callback_in_tick,
                .submit => return self.stop("a callback ran inside a submit other than connect"),
                .close => .callback_in_close,
                .cancel => .callback_in_cancel,
                .connect => .callback_in_connect,
            });

            const err: anyerror = switch (result) {
                inline else => |r| if (r) |_| error.NoError else |e| e,
            };
            const may_be_canceled = slot.fd_closed or (slot.kind != .cancel and slot.other != null);
            if (slot.multishot and err == error.NoError) {
                slot.busy = true;
                self.see(.accept_again);
                self.io.closeSocket((result.accept catch unreachable).fd);
                return .rearm;
            }
            if (err == error.OperationCanceled and !may_be_canceled) {
                return self.stop("an operation was canceled that nobody canceled");
            }
            switch (slot.kind) {
                .recv => self.recvEnded(slot, result.recv),
                .send => self.sendEnded(slot, result.send),
                .poll => self.pollEnded(slot, result.poll),
                .connect => self.connectEnded(slot, result.connect),
                .accept => self.acceptEnded(slot, result.accept),
                .timeout => self.timeoutEnded(slot, result.timeout),
                .read, .write, .fsync => self.fileEnded(slot, result),
                .cancel => return self.cancelEnded(slot, result.cancel),
            }
            if (slot.other) |cancel| {
                slot.canceled = err == error.OperationCanceled or err == error.ConnectionTimedOut;
                if (!cancel.busy) self.settleCancel(cancel, slot);
            }

            // A callback may submit and close, like the daemon does.
            if (!self.ending and self.depth < 2 and self.random().uintLessThan(u32, 4) == 0) {
                self.depth += 1;
                defer self.depth -= 1;
                switch (self.random().uintLessThan(u32, 8)) {
                    0 => self.closeSide(self.random().uintLessThan(usize, self.sides.len)),
                    1 => self.startTimeout() catch self.broken("a timeout could not be submitted"),
                    2...4 => self.startRecv(self.random().uintLessThan(usize, self.sides.len)) catch self.broken("a recv could not be submitted"),
                    else => self.startSend(self.random().uintLessThan(usize, self.sides.len)) catch self.broken("a send could not be submitted"),
                }
            }
            return .disarm;
        }

        fn stop(self: *Self, message: []const u8) CallbackAction {
            self.broken(message);
            return .disarm;
        }

        fn recvEnded(self: *Self, slot: *Slot, result: anyerror!usize) void {
            const side = &self.sides[slot.index];
            const peer = &self.sides[slot.index ^ 1];
            side.receiving = false;
            if (result) |n| {
                if (slot.fd_closed) self.see(.recv_done_despite_close);
                if (n > slot.len) return self.broken("a recv returned more than its buffer holds");
                if (n == 0) {
                    if (!peer.closed) self.broken("a recv reported the end of an open stream");
                    return self.see(.recv_end);
                }
                self.see(if (n == slot.len) .recv_full else .recv_part);
                for (slot.buf[0..n], side.received..) |byte, offset| {
                    if (byte != streamByte(slot.index ^ 1, offset)) return self.broken("a stream lost or changed data");
                }
                side.received += n;
            } else |err| switch (err) {
                error.OperationCanceled => if (slot.fd_closed) self.see(.recv_canceled_by_close),
                error.ConnectionResetByPeer => {
                    if (!peer.closed) self.broken("a recv failed on an open stream");
                    self.see(.recv_reset);
                },
                else => self.unexpected("recv", err),
            }
        }

        fn sendEnded(self: *Self, slot: *Slot, result: anyerror!usize) void {
            const side = &self.sides[slot.index];
            side.sending = false;
            if (result) |n| {
                if (slot.fd_closed) self.see(.send_done_despite_close);
                if (n == 0 or n > slot.len) return self.broken("a send returned an impossible count");
                self.see(if (n == slot.len) .send_full else .send_part);
                side.sent += n;
            } else |err| switch (err) {
                error.OperationCanceled => if (slot.fd_closed) self.see(.send_canceled_by_close),
                error.BrokenPipe, error.ConnectionResetByPeer => {
                    if (!self.sides[slot.index ^ 1].closed) self.broken("a send failed on an open stream");
                    self.see(.send_to_closed_peer);
                },
                else => self.unexpected("send", err),
            }
        }

        fn pollEnded(self: *Self, slot: *Slot, result: anyerror!u32) void {
            const side = &self.sides[slot.index];
            const peer = &self.sides[slot.index ^ 1];
            side.polling = false;
            if (result) |events| {
                if (events == 0) self.broken("a poll ended without an event");
                // `sent` is not up to date before the callback of the send.
                if (peer.sent == 0 and !peer.sending and !peer.closed) self.broken("a poll saw data that nobody sent");
                self.see(.poll_ready);
            } else |err| switch (err) {
                error.OperationCanceled => if (slot.fd_closed) self.see(.poll_canceled_by_close),
                else => self.unexpected("poll", err),
            }
        }

        fn connectEnded(self: *Self, slot: *Slot, result: anyerror!void) void {
            if (result) |_| {
                if (slot.refuses) self.broken("a connect reached a port that nobody listens on");
                self.see(.connect_ok);
            } else |err| switch (err) {
                error.OperationCanceled => {},
                error.ConnectionRefused => {
                    // When its backlog is full, macOS refuses or resets, and Linux waits.
                    if (!slot.refuses and !self.listener_closed and !is_macos) self.broken("a listener refused a connection");
                    self.see(.connect_refused);
                },
                error.ConnectionTimedOut => {
                    if (self.now() - slot.started_ns < slot.wait_ns.?) self.broken("a connect timed out too early");
                    self.see(.connect_timed_out);
                },
                error.ConnectionResetByPeer => if (!self.listener_closed and !is_macos) self.broken("a listener reset a connection"),
                else => self.unexpected("connect", err),
            }
            if (!slot.fd_closed) self.closeSocket(slot.fd);
        }

        fn acceptEnded(self: *Self, slot: *Slot, result: anyerror!ifc.Accepted) void {
            self.accepting = false;
            if (result) |accepted| {
                self.see(.accept_ok);
                self.closeSocket(accepted.fd);
            } else |err| switch (err) {
                error.OperationCanceled => if (slot.fd_closed) self.see(.accept_canceled_by_close),
                else => self.unexpected("accept", err),
            }
        }

        fn timeoutEnded(self: *Self, slot: *Slot, result: anyerror!void) void {
            if (result) |_| {
                if (self.now() - slot.started_ns < slot.wait_ns.?) self.broken("a timeout ended too early");
                self.see(.timeout_ok);
            } else |err| if (err != error.OperationCanceled) self.unexpected("timeout", err);
        }

        fn fileEnded(self: *Self, slot: *Slot, result: Result) void {
            const block = &self.blocks[slot.index];
            block.busy = false;
            if (slot.sequence < self.last_file_sequence) self.see(.file_out_of_order);
            self.last_file_sequence = @max(self.last_file_sequence, slot.sequence);
            const done: anyerror!usize = switch (result) {
                .read, .write => |r| r,
                .fsync => |r| if (r) |_| 0 else |err| err,
                else => unreachable,
            };
            const n = done catch |err| {
                if (slot.kind == .write) block.valid = 0;
                if (err != error.OperationCanceled) self.unexpected("file operation", err);
                return;
            };
            self.see(.file_ok);
            if (slot.kind == .fsync) return;
            if (n == 0 or n > slot.len) return self.broken("a file operation returned an impossible count");
            if (slot.kind == .write) block.valid = n;
            if (slot.kind == .read) for (slot.buf[0..n], 0..) |byte, i| {
                if (byte != streamByte(@truncate(block.version), i)) return self.broken("a file lost or changed data");
            };
        }

        fn cancelEnded(self: *Self, slot: *Slot, result: anyerror!void) CallbackAction {
            slot.canceled = if (result) |_| true else |err| switch (err) {
                error.OperationNotFound => blk: {
                    self.see(.cancel_finds_nothing);
                    break :blk false;
                },
                error.AlreadyCompleted => blk: {
                    self.see(.cancel_too_late);
                    break :blk false;
                },
                else => return self.stop("a cancel ended with an unexpected error"),
            };
            const target = slot.other.?;
            if (target.busy) {
                self.see(.cancel_answers_first);
            } else {
                self.see(.cancel_answers_last);
                self.settleCancel(slot, target);
            }
            return .disarm;
        }

        /// Both have ended, so what they reported must fit together.
        fn settleCancel(self: *Self, cancel: *Slot, target: *Slot) void {
            if (cancel.canceled.?) {
                if (!target.canceled.?) self.broken("a cancel succeeded, but its target completed");
                self.see(.cancel_wins);
            }
            cancel.other = null;
            target.other = null;
        }

        fn unexpected(self: *Self, what: []const u8, err: anyerror) void {
            printReport("{s} failed with {s}\n", .{ what, @errorName(err) });
            self.broken("an operation failed with an unexpected error");
        }

        // ── The run ───────────────────────────────────────────

        fn pass(self: *Self) !void {
            const before = self.from(.tick);
            defer self.where = before;
            if (is_sim) {
                try self.io.advance(self.random().uintLessThan(u64, 200 * std.time.ns_per_us));
            } else {
                if (self.random().uintLessThan(u32, 4) == 0) thread.sleep(50 * std.time.ns_per_us);
            }
            try self.io.tick(0);
        }

        fn step(self: *Self) !void {
            const side = self.random().uintLessThan(usize, self.sides.len);
            switch (self.random().uintLessThan(u32, 32)) {
                0...6 => try self.startRecv(side),
                7...13 => try self.startSend(side),
                14 => try self.startTimeout(),
                15 => try self.startPoll(side),
                16, 17 => try self.startFileOp(),
                18 => try self.startConnect(),
                19 => try self.startAccept(),
                20...22 => try self.startCancel(&self.slots[self.random().uintLessThan(usize, self.slots.len)]),
                23 => {
                    if (self.sides[side].closed and self.sides[side ^ 1].closed) {
                        const pair = side & ~@as(usize, 1);
                        // The records of the old pair must not be mixed up
                        // with the new one.
                        if (!self.pairBusy(pair)) try self.openPair(pair);
                    } else self.closeSide(side);
                },
                else => try self.pass(),
            }
        }

        fn pairBusy(self: *Self, pair: usize) bool {
            for (self.sides[pair..][0..2]) |side| if (side.receiving or side.sending or side.polling) return true;
            return false;
        }

        fn busy(self: *const Self) bool {
            for (self.slots) |*slot| if (slot.busy) return true;
            return false;
        }

        fn runAll(self: *Self) !void {
            var c = Completion{};
            var wait = Wait{};
            try self.io.openat(.{
                .dir_fd = self.dir,
                .path = "contract",
                .flags = .{ .ACCMODE = .RDWR, .CREAT = true, .TRUNC = true },
                .mode = 0o600,
            }, &c, &wait, Wait.callback);
            self.file = try (try self.finish(&wait)).openat;
            // The mmap backends cannot write past the end of a file.
            wait = .{};
            try self.io.truncate(.{ .fd = self.file, .length = self.blocks.len * block_size }, &c, &wait, Wait.callback);
            try (try self.finish(&wait)).truncate;
            self.address = try self.newAddress(true, &self.listener);
            var dead_fd: posix.fd_t = undefined;
            self.dead_address = try self.newAddress(false, &dead_fd);
            for ([_]usize{ 0, 2, 4 }) |pair| try self.openPair(pair);

            for (0..400) |_| {
                try self.step();
                if (self.failure != null) return error.ContractBroken;
            }

            // Everything ends once it is canceled or its socket is closed.
            self.ending = true;
            for (0..self.sides.len) |i| self.closeSide(i);
            self.listener_closed = true;
            self.closeSocket(self.listener);
            self.closeSocket(dead_fd);
            var patience = Patience{ .started_ns = self.now() };
            while (self.busy()) {
                try self.passPatiently(&patience);
                if (self.failure != null) return error.ContractBroken;
            }
            wait = .{};
            try self.io.close(.{ .fd = self.file }, &c, &wait, Wait.callback);
            try (try self.finish(&wait)).close;
            for (0..20) |_| try self.pass(); // a late callback would show here
            if (self.failure != null) return error.ContractBroken;
        }
    };
}

const Outcome = struct { coverage: Coverage, trace: u64 };

fn run(comptime IO: type, io: *IO, dir: posix.fd_t, seed: u64) !Outcome {
    const R = Runner(IO);
    const slots = try testing.allocator.alloc(R.Slot, 24);
    defer testing.allocator.free(slots);
    @memset(slots, .{});
    var runner = R{ .io = io, .rng = .init(seed), .slots = slots, .dir = dir };
    runner.runAll() catch |err| {
        printReport("{s}, seed {d}: {s}\n", .{ @typeName(IO), seed, runner.failure orelse @errorName(err) });
        // The kernel may still use the slots, so there is no safe way on.
        std.process.abort();
    };
    return .{ .coverage = runner.coverage, .trace = runner.trace.final() };
}

fn runSim(seed: u64) !Outcome {
    var io = try SimIO.init(testing.allocator, .{
        .seed = seed,
        .recv_queue_capacity_bytes = 8 * 1024,
        .faults = .{ .connect_stall_probability = 0.1 },
    });
    defer io.deinit();
    const outcome = try run(SimIO, &io, posix.AT.FDCWD, seed);
    io.checkAllReturned();
    return outcome;
}

test "every backend keeps the contract, and SimIO can do what the others do" {
    var simulated = Coverage.empty;
    for (0..200) |seed| simulated.setUnion((try runSim(seed)).coverage);

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    inline for (real_backends) |IO| {
        var seen = Coverage.empty;
        for (0..25) |seed| {
            var io = if (IO == RealIO)
                IO.init(.{ .entries = 16 }) catch break
            else
                try IO.init(testing.allocator, .{});
            defer io.deinit();
            seen.setUnion((try run(IO, &io, tmp.dir.handle, seed)).coverage);
        }
        var missing = seen.differenceWith(simulated).iterator();
        var kinder = false;
        while (missing.next()) |what| {
            kinder = true;
            printReport("{s} did what SimIO never does: {s}\n", .{ @typeName(IO), @tagName(what) });
        }
        try testing.expect(!kinder);
    }
}

test "the same seed gives the same run" {
    for (0..20) |seed| try testing.expectEqual((try runSim(seed)).trace, (try runSim(seed)).trace);
    try testing.expect((try runSim(1)).trace != (try runSim(2)).trace);
}
