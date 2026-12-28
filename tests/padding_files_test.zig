//! Torrents with padding files (BEP 47): the pieces have the zeros, the disk
//! does not.

const std = @import("std");
const printReport = @import("logging").report;
const fs = @import("fs_compat");
const net = @import("net_compat");
const posix = @import("posix_compat");
const varuna = @import("varuna");
const EventLoop = varuna.io.event_loop.EventLoop;
const Bitfield = varuna.bitfield.Bitfield;
const PieceTracker = varuna.torrent.piece_tracker.PieceTracker;
const Session = varuna.torrent.session.Session;
const PieceStore = varuna.storage.writer.PieceStore;
const Sha1 = varuna.crypto.Sha1;
const WebSeedManager = varuna.net.web_seed.WebSeedManager;
const Listener = @import("fake_swarm.zig").Listener;

const testing = std.testing;
const piece_length = 1024;
const a_length = 1500;
const b_length = 700;
/// Piece 0 is all of `a`, piece 1 its end and padding, piece 2 only padding,
/// and piece 3 is `b` and padding.
const piece_count = 4;
const files =
    std.fmt.comptimePrint("d6:lengthi{d}e4:pathl1:aee", .{a_length}) ++
    "d4:attr1:p6:lengthi548e4:pathl4:.pad3:548ee" ++
    "d4:attr1:p6:lengthi1024e4:pathl4:.pad4:1024ee" ++
    std.fmt.comptimePrint("d6:lengthi{d}e4:pathl1:bee", .{b_length}) ++
    "d4:attr1:p6:lengthi324e4:pathl4:.pad3:324ee";

const World = struct {
    dir: fs.TmpDir,
    data: [piece_count * piece_length]u8 = @splat(0),
    session: Session,
    store_io: varuna.io.backend.RealIO,
    store: PieceStore,
    fds: []posix.fd_t,
    none: Bitfield,
    all: Bitfield,
    pieces: PieceTracker,
    el: EventLoop,

    fn create() !*World {
        const allocator = testing.allocator;
        const self = try allocator.create(World);
        errdefer allocator.destroy(self);
        self.dir = fs.tmpDir(.{});
        errdefer self.dir.cleanup();
        self.data = @splat(0);
        for (self.data[0..a_length], 0..) |*byte, i| byte.* = @truncate(i * 7 + 1);
        for (self.data[3 * piece_length ..][0..b_length], 0..) |*byte, i| byte.* = @truncate(i * 13 + 5);
        var hashes: [piece_count][20]u8 = undefined;
        for (&hashes, 0..) |*hash, i| Sha1.hash(self.data[i * piece_length ..][0..piece_length], hash, .{});
        const bytes = try std.fmt.allocPrint(allocator, "d4:infod5:filesl{s}e4:name1:t12:piece lengthi{d}e6:pieces80:{s}ee", .{ files, piece_length, std.mem.asBytes(&hashes) });
        defer allocator.free(bytes);
        const root = try self.dir.dir.realpathAlloc(allocator, ".");
        defer allocator.free(root);
        self.session = try .load(allocator, bytes, root);
        self.store_io = varuna.io.backend.initWithCapacity(allocator, 16) catch return error.SkipZigTest;
        self.store = try .init(allocator, &self.session, &self.store_io);
        self.fds = try self.store.fileHandles(allocator);
        self.none = try .init(allocator, piece_count);
        self.all = try .init(allocator, piece_count);
        for (0..piece_count) |i| try self.all.set(@intCast(i));
        self.pieces = try .init(allocator, piece_count, piece_length, self.data.len, &self.none, 0);
        self.el = EventLoop.initBare(allocator, 1) catch return error.SkipZigTest;
        self.el.encryption_mode = .disabled;
        return self;
    }

    fn destroy(self: *World) void {
        const allocator = testing.allocator;
        self.el.deinit();
        self.pieces.deinit(allocator);
        self.none.deinit(allocator);
        self.all.deinit(allocator);
        allocator.free(self.fds);
        self.store.deinit();
        self.store_io.deinit();
        self.session.deinit(allocator);
        self.dir.cleanup();
        allocator.destroy(self);
    }

    fn writeFiles(self: *World) !void {
        try self.dir.dir.writeFile(.{ .sub_path = "t/a", .data = self.data[0..a_length] });
        try self.dir.dir.writeFile(.{ .sub_path = "t/b", .data = self.data[3 * piece_length ..][0..b_length] });
    }

    fn expectOnlyTheFiles(self: *World) !void {
        try testing.expectError(error.FileNotFound, self.dir.dir.access("t/.pad", .{}));
        for ([_][]const u8{ "t/a", "t/b" }, [_][]const u8{ self.data[0..a_length], self.data[3 * piece_length ..][0..b_length] }) |path, expected| {
            const content = try self.dir.dir.readFileAlloc(testing.allocator, path, 1 << 20);
            defer testing.allocator.free(content);
            try testing.expectEqualSlices(u8, expected, content);
        }
    }

    fn tick(self: *World) !void {
        try self.el.submitTimeout(std.time.ns_per_ms);
        try self.el.tick();
    }

    fn waitForPieces(self: *World) !void {
        for (0..5000) |_| {
            if (self.pieces.completedCount() == piece_count) return;
            try self.tick();
        }
        printReport("{d} of {d} pieces\n", .{ self.pieces.completedCount(), piece_count });
        return error.TestTimedOut;
    }
};

test "a peer gets pieces with padding, and does not write the padding" {
    const world = try World.create();
    defer world.destroy();
    // The torrent is its own peer: the seeding side reads the files that the
    // other side writes.
    try world.writeFiles();
    const id = try world.el.addTorrent(&world.session, &world.pieces, world.fds, "-VR0100-test00000001".*);
    world.el.setTorrentCompletePieces(id, &world.all);
    const listener = try Listener.init();
    defer posix.close(listener.fd);
    try world.el.ensureAccepting(listener.fd);
    _ = try world.el.addPeerForTorrent(try net.Address.parseIp4("127.0.0.1", listener.port), id);
    try world.waitForPieces();
    try world.expectOnlyTheFiles();
}

test "a check finds the pieces of a torrent with padding" {
    const world = try World.create();
    defer world.destroy();
    for ([_]u32{ 1, piece_count }) |expected| {
        // At first there are only holes, but a piece of padding is right.
        if (expected == piece_count) try world.writeFiles();
        var state = try varuna.storage.verify.recheckExistingData(testing.allocator, &world.session, &world.store, &world.store_io, null);
        defer state.deinit(testing.allocator);
        try testing.expectEqual(expected, state.complete_pieces.count);

        const id = try world.el.addTorrent(&world.session, &world.pieces, world.fds, "-VR0100-test00000001".*);
        defer world.el.removeTorrent(id);
        const Check = struct {
            var found: ?u32 = null;
            fn done(recheck: *varuna.io.recheck.AsyncRecheck) void {
                found = recheck.complete_pieces.count;
            }
        };
        Check.found = null;
        try world.el.startRecheck(&world.session, world.fds, id, null, Check.done, null);
        for (0..5000) |_| {
            if (Check.found != null) break;
            try world.tick();
        }
        try testing.expectEqual(expected, Check.found);
        world.el.cancelRecheckForTorrent(id);
    }
}

test "a web seed is asked for the files, not for the padding" {
    // One piece at a time, so that the piece of padding is alone once, and then
    // all of them at once.
    for ([_]u32{ piece_length, piece_count * piece_length }) |run_length| try downloadFromWebSeed(run_length);
}

fn downloadFromWebSeed(run_length: u32) !void {
    const world = try World.create();
    defer world.destroy();
    var server = @import("fake_swarm.zig").Connections{ .listener = try .init() };
    defer server.deinit();
    var url_buf: [64]u8 = undefined;
    const url = try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/", .{server.listener.port});

    const executor = try EventLoop.HttpExecutor.create(testing.allocator, &world.el.io, .{});
    defer executor.destroy();
    world.el.http_executor = executor;
    defer world.el.http_executor = null;
    world.el.web_seed_max_request_bytes = run_length;
    const id = try world.el.addTorrent(&world.session, &world.pieces, world.fds, "-VR0100-test00000001".*);
    const seeds = try testing.allocator.create(WebSeedManager); // owned by the event loop
    const meta = &world.session.metainfo;
    seeds.* = try .init(testing.allocator, &.{url}, meta.name, meta.isMultiFile(), meta.files, piece_length, world.data.len);
    try world.el.setWebSeeds(id, seeds);

    for (0..5000) |_| {
        if (world.pieces.completedCount() == piece_count) break;
        try world.tick();
        server.poll();
        for (&server.all) |*conn| {
            if (conn.fd < 0 or std.mem.find(u8, conn.buf[0..conn.len], "\r\n\r\n") == null) continue;
            const request = conn.buf[0..conn.len];
            const file, const size = if (std.mem.startsWith(u8, request, "GET /t/a "))
                .{ world.data[0..a_length].ptr, @as(usize, a_length) }
            else if (std.mem.startsWith(u8, request, "GET /t/b "))
                .{ world.data[3 * piece_length ..].ptr, @as(usize, b_length) }
            else
                return error.UnknownFile;
            const range = request[std.mem.find(u8, request, "bytes=").? + "bytes=".len ..];
            var ends = std.mem.splitScalar(u8, range[0..std.mem.find(u8, range, "\r\n").?], '-');
            const first = try std.fmt.parseInt(usize, ends.next().?, 10);
            const last = try std.fmt.parseInt(usize, ends.next().?, 10);
            var reply: [2048]u8 = undefined;
            const head = try std.fmt.bufPrint(&reply, "HTTP/1.1 206 P\r\nContent-Range: bytes {d}-{d}/{d}\r\nContent-Length: {d}\r\n\r\n", .{ first, last, size, last + 1 - first });
            @memcpy(reply[head.len..][0 .. last + 1 - first], file[first .. last + 1]);
            _ = try posix.send(conn.fd, reply[0 .. head.len + last + 1 - first], posix.MSG.NOSIGNAL);
            conn.len = 0;
        }
    } else return error.TestTimedOut;
    try world.expectOnlyTheFiles();
}
