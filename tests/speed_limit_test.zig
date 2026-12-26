//! Speed limits hold, for the daemon and for one torrent, in both directions and
//! over both transports. One event loop is both ends: it dials itself, and the
//! torrent has all pieces for the side that uploads and none for the other.

const std = @import("std");
const printReport = @import("logging").report;
const net = @import("net_compat");
const posix = @import("posix_compat");
const testing = std.testing;
const varuna = @import("varuna");
const side_by_side = @import("side_by_side.zig");
const SimIO = varuna.io.sim_io.SimIO;
const EventLoop = varuna.io.event_loop.EventLoopOf(SimIO);
const Hasher = varuna.io.hasher.Hasher;
const Session = varuna.torrent.session.Session;
const PieceTracker = varuna.torrent.piece_tracker.PieceTracker;
const Bitfield = varuna.bitfield.Bitfield;
const Sha1 = varuna.crypto.Sha1;

const block_size = 16 * 1024;
const piece_size = 4 * block_size;
const pieces = 16;
const total = pieces * piece_size;
const pass_ns = std.time.ns_per_ms;

const Transport = enum { tcp, utp };
const Direction = enum { download, upload };
const Scope = enum { daemon, torrent };
const Case = struct { Transport, Direction, Scope };

const all_cases = blk: {
    var list: []const Case = &.{};
    for (std.enums.values(Transport)) |t| for (std.enums.values(Direction)) |d| for (std.enums.values(Scope)) |s| {
        list = list ++ .{Case{ t, d, s }};
    };
    break :blk list;
};

const Transfer = struct {
    case: Case,
    data: []u8,
    session: Session,
    tracker: PieceTracker,
    complete: Bitfield,
    el: EventLoop,
    fds: [1]posix.fd_t = .{50},
    tid: varuna.io.event_loop.TorrentId,

    fn init(self: *Transfer, case: Case, limit: u64) !void {
        const a = testing.allocator;
        self.* = .{ .case = case, .data = try a.alloc(u8, total), .session = undefined, .tracker = undefined, .complete = try .init(a, pieces), .el = undefined, .tid = undefined };
        for (self.data, 0..) |*b, i| b.* = @truncate(i *% 31 +% i / 256);
        var torrent: std.ArrayList(u8) = .empty;
        defer torrent.deinit(a);
        try torrent.print(a, "d8:announce8:http://t4:infod6:lengthi{d}e4:name1:f12:piece lengthi{d}e6:pieces{d}:", .{ total, piece_size, pieces * 20 });
        for (0..pieces) |i| {
            var hash: [20]u8 = undefined;
            Sha1.hash(self.data[i * piece_size ..][0..piece_size], &hash, .{});
            try torrent.appendSlice(a, &hash);
        }
        try torrent.appendSlice(a, "ee");
        self.session = try Session.load(a, torrent.items, "/unused");
        self.tracker = try .init(a, pieces, piece_size, total, &self.complete, 0);
        for (0..pieces) |i| try self.complete.set(@intCast(i));

        self.el = try EventLoop.initBareWithIO(a, try SimIO.init(a, .{ .socket_capacity = 16, .recv_queue_capacity_bytes = 4 * total, .pending_capacity = 4096 }), 0);
        self.el.hasher = try Hasher.simInit(a, 0);
        self.el.encryption_mode = .disabled;
        self.el.clock = varuna.runtime.Clock.simAtSecs(1_000_000);
        self.el.port = 6881; // in the simulated network
        try self.el.io.setFileBytes(self.fds[0], self.data);
        self.tid = try self.el.addTorrent(&self.session, &self.tracker, &self.fds, @splat('v'));
        self.el.setTorrentCompletePieces(self.tid, &self.complete);
        self.setLimit(limit);

        const address = net.Address.initIp4(.{ 127, 0, 0, 1 }, self.el.port);
        switch (case[0]) {
            .tcp => {
                try self.el.startTcpListener();
                _ = try self.el.addPeerForTorrent(address, self.tid);
            },
            .utp => {
                // The simulated socket has one receiver at a time.
                for (self.el.utp_recv_slots[1..]) |*slot| slot.active = true;
                try self.el.startUtpListener();
                // The simulated network would call the sender `[::]`. This is
                // 127.0.0.1 for a socket that also speaks IPv6.
                const mapped = @as([10]u8, @splat(0)) ++ [_]u8{ 0xff, 0xff, 127, 0, 0, 1 };
                self.el.io.sockets[self.el.io.fd_slots.get(self.el.udp_fd).?].local = .initIp6(mapped, self.el.port, 0, 0);
                _ = try self.el.addUtpPeer(address, self.tid);
            },
        }
    }

    fn deinit(self: *Transfer) void {
        const a = testing.allocator;
        if (self.case[0] == .utp) for (self.el.utp_recv_slots[1..]) |*slot| {
            slot.active = false;
        };
        self.el.deinit();
        self.tracker.deinit(a);
        self.complete.deinit(a);
        self.session.deinit(a);
        a.free(self.data);
    }

    fn setLimit(self: *Transfer, limit: u64) void {
        const el = &self.el;
        switch (self.case[1]) {
            .download => if (self.case[2] == .daemon) el.setGlobalDlLimit(limit) else el.setTorrentDlLimit(self.tid, limit),
            .upload => if (self.case[2] == .daemon) el.setGlobalUlLimit(limit) else el.setTorrentUlLimit(self.tid, limit),
        }
    }

    fn received(self: *Transfer) u64 {
        return self.el.getTorrentContext(self.tid).?.downloaded_bytes;
    }

    fn pass(self: *Transfer) !void {
        try self.el.tick();
        self.el.clock.advanceNs(pass_ns);
        try self.el.io.advance(pass_ns);
    }

    /// Lets `ms` pass, in which the transfer keeps to `limit`: at most what a
    /// second allows at the start and what each moment adds, and no less than
    /// most of it. A block may be on its way too early.
    fn runLimited(self: *Transfer, ms: u64, limit: u64) !void {
        const start = self.received();
        for (1..ms + 1) |now| {
            try self.pass();
            const allowed = limit + limit * now / 1000 + block_size;
            if (self.received() - start > allowed) {
                printReport("{d} bytes after {d} ms, at most {d} expected\n", .{ self.received() - start, now, allowed });
                return error.TooFast;
            }
        }
        const least = @min(total - start, limit + limit * ms / 1000) * 8 / 10;
        if (self.received() - start < least) {
            printReport("{d} bytes after {d} ms, at least {d} expected\n", .{ self.received() - start, ms, least });
            return error.TooSlow;
        }
    }

    fn finish(self: *Transfer, ms: u64) !void {
        for (0..ms) |_| {
            if (self.tracker.isComplete()) break;
            try self.pass();
        } else return error.TooSlow;
        // Each block was asked for and sent once.
        try testing.expectEqual(total, self.received());
        try testing.expectEqual(total, self.el.getTorrentContext(self.tid).?.uploaded_bytes);
    }
};

test "a speed limit holds from the first to the last byte" {
    const Check = struct {
        fn one(case: Case) !void {
            var t: Transfer = undefined;
            const limit = total / 4;
            try t.init(case, limit);
            defer t.deinit();
            try t.runLimited(2_500, limit);
            try testing.expect(!t.tracker.isComplete());
            try t.runLimited(500, limit);
            try t.finish(600);
        }
    };
    try side_by_side.run(Case, all_cases, .computes, Check.one);
}

test "a speed limit can be changed, repeated and removed while the transfer runs" {
    const Check = struct {
        fn one(case: Case) !void {
            var t: Transfer = undefined;
            try t.init(case, total / 16);
            defer t.deinit();
            try t.runLimited(1_000, total / 16);
            // The same limit again does not allow another burst.
            const before = t.received();
            for (0..4) |_| {
                t.setLimit(total / 16);
                for (0..250) |_| try t.pass();
            }
            try testing.expect(t.received() - before <= total / 16 + block_size);
            t.setLimit(total / 8);
            try t.runLimited(1_000, total / 8);
            t.setLimit(total / 32);
            try t.runLimited(2_000, total / 32);
            try testing.expect(!t.tracker.isComplete());
            t.setLimit(0);
            try t.finish(1_500);
        }
    };
    try side_by_side.run(Case, all_cases, .computes, Check.one);
}
