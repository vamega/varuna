//! A download fetches each block once. Peers, a web seed and both together
//! serve torrents with small and large pieces, while hashes and disk writes
//! are slow. Every block that a source sends is counted.

const std = @import("std");
const printReport = @import("logging").report;
const net = @import("net_compat");
const posix = @import("posix_compat");
const testing = std.testing;
const varuna = @import("varuna");
const side_by_side = @import("side_by_side.zig");
const ifc = varuna.io.io_interface;
const SimIO = varuna.io.sim_io.SimIO;
const EventLoop = varuna.io.event_loop.EventLoopOf(SimIO);
const HttpExecutor = EventLoop.HttpExecutor;
const Hasher = varuna.io.hasher.Hasher;
const SimPeer = varuna.sim.SimPeer;
const Session = varuna.torrent.session.Session;
const PieceTracker = varuna.torrent.piece_tracker.PieceTracker;
const WebSeedManager = varuna.net.web_seed.WebSeedManager;
const Bitfield = varuna.bitfield.Bitfield;
const Sha1 = varuna.crypto.Sha1;
const merkle = varuna.torrent.merkle;

const block_size = 16 * 1024;
const file: posix.fd_t = 50;
const pass_ns = std.time.ns_per_ms;

const Options = struct {
    pieces: u32,
    piece_size: u32,
    peers: u8 = 0,
    web_seed: bool = false,
    seed: u64 = 1,
};

/// Of a torrent with several, which are named by their number.
pub const File = struct {
    size: u32,
    /// BEP 47: zeros that no server has.
    padding: bool = false,
};

pub const Download = struct {
    arena: std.heap.ArenaAllocator,
    opts: Options,
    data: []u8,
    /// Empty for a torrent of one file.
    files: []const File = &.{},
    /// How often each block was sent to us. A web seed counts them only for a
    /// torrent of one file.
    sent: []u32,
    rng: std.Random.DefaultPrng,
    session: Session,
    tracker: PieceTracker,
    el: EventLoop,
    tid: varuna.io.event_loop.TorrentId,
    server: WebServer,
    executor: ?*HttpExecutor = null,
    peers: std.ArrayList(*SimPeer) = .empty,
    /// Of the peers, in the event loop.
    slots: std.ArrayList(u16) = .empty,
    /// Of a peer with every piece.
    bitfield: []const u8 = &.{},

    pub fn init(self: *Download, opts: Options) !void {
        const total = opts.pieces * opts.piece_size;
        const arena = try self.prepare(opts, total);
        var torrent: std.ArrayList(u8) = .empty;
        try torrent.print(arena, "d8:announce8:http://t4:infod6:lengthi{d}e4:name1:f12:piece lengthi{d}e6:pieces{d}:", .{ total, opts.piece_size, opts.pieces * 20 });
        for (0..opts.pieces) |i| {
            var hash: [20]u8 = undefined;
            Sha1.hash(self.data[i * opts.piece_size ..][0..opts.piece_size], &hash, .{});
            try torrent.appendSlice(arena, &hash);
        }
        try torrent.appendSlice(arena, "ee");
        try self.start(torrent.items);
    }

    /// A v1 torrent with several files, each in `folder`, from a web seed.
    pub fn initFiles(self: *Download, piece_size: u32, files: []const File, folder: []const []const u8) !void {
        var total: u32 = 0;
        for (files) |f| total += f.size;
        const pieces = try std.math.divCeil(u32, total, piece_size);
        const arena = try self.prepare(.{ .pieces = pieces, .piece_size = piece_size, .web_seed = true }, total);
        self.files = files;
        var torrent: std.ArrayList(u8) = .empty;
        try torrent.appendSlice(arena, "d8:announce8:http://t4:infod5:filesl");
        var at: u32 = 0;
        for (files, 0..) |f, i| {
            if (f.padding) @memset(self.data[at..][0..f.size], 0);
            at += f.size;
            try torrent.print(arena, "d{s}6:lengthi{d}e4:pathl", .{ if (f.padding) "4:attr1:p" else "", f.size });
            for (folder) |name| try torrent.print(arena, "{d}:{s}", .{ name.len, name });
            try torrent.print(arena, "4:{d:0>4}ee", .{i});
        }
        try torrent.print(arena, "e4:name1:t12:piece lengthi{d}e6:pieces{d}:", .{ piece_size, pieces * 20 });
        var rest: []const u8 = self.data;
        while (rest.len > 0) {
            const n = @min(rest.len, piece_size);
            var hash: [20]u8 = undefined;
            Sha1.hash(rest[0..n], &hash, .{});
            try torrent.appendSlice(arena, &hash);
            rest = rest[n..];
        }
        try torrent.appendSlice(arena, "ee");
        try self.start(torrent.items);
    }

    /// A v2 torrent with several files, from a web seed.
    pub fn initV2(self: *Download, piece_size: u32, sizes: []const u32) !void {
        var total: u32 = 0;
        var pieces: u32 = 0;
        for (sizes) |size| {
            total += size;
            pieces += try std.math.divCeil(u32, size, piece_size);
        }
        const arena = try self.prepare(.{ .pieces = pieces, .piece_size = piece_size, .web_seed = true }, total);
        const files = try arena.alloc(File, sizes.len);
        for (files, sizes) |*f, size| f.* = .{ .size = size };
        self.files = files;
        var torrent: std.ArrayList(u8) = .empty;
        var layers: std.ArrayList([2][]const u8) = .empty;
        try torrent.appendSlice(arena, "d4:infod9:file treed");
        var rest: []const u8 = self.data;
        for (sizes, 0..) |size, i| {
            var hashes: std.ArrayList([32]u8) = .empty;
            var left = rest[0..size];
            rest = rest[size..];
            while (left.len > 0) {
                const n = @min(left.len, piece_size);
                try hashes.append(arena, merkle.pieceHash(left[0..n], merkle.leavesPerPiece(piece_size, size)));
                left = left[n..];
            }
            const tree = try merkle.MerkleTree.fromPieceHashesPadded(arena, hashes.items, merkle.emptyPieceHash(piece_size));
            const root = try arena.dupe(u8, &tree.root());
            try torrent.print(arena, "4:{d:0>4}d0:d6:lengthi{d}e11:pieces root32:{s}ee", .{ i, size, root });
            if (hashes.items.len > 1) try layers.append(arena, .{ root, std.mem.sliceAsBytes(hashes.items) });
        }
        try torrent.print(arena, "e12:meta versioni2e4:name1:t12:piece lengthi{d}ee12:piece layersd", .{piece_size});
        std.mem.sort([2][]const u8, layers.items, {}, struct {
            fn less(_: void, x: [2][]const u8, y: [2][]const u8) bool {
                return std.mem.order(u8, x[0], y[0]) == .lt;
            }
        }.less);
        for (layers.items) |layer| try torrent.print(arena, "32:{s}{d}:{s}", .{ layer[0], layer[1].len, layer[1] });
        try torrent.appendSlice(arena, "ee");
        try self.start(torrent.items);
    }

    fn prepare(self: *Download, opts: Options, total: u32) !std.mem.Allocator {
        self.* = .{
            .arena = .init(testing.allocator),
            .opts = opts,
            .data = undefined,
            .sent = undefined,
            .rng = .init(opts.seed),
            .session = undefined,
            .tracker = undefined,
            .el = undefined,
            .tid = undefined,
            .server = .{ .download = self },
        };
        const arena = self.arena.allocator();
        self.data = try arena.alloc(u8, total);
        self.rng.random().bytes(self.data);
        self.sent = try arena.alloc(u32, try std.math.divCeil(u32, opts.piece_size, block_size) * opts.pieces);
        @memset(self.sent, 0);
        return arena;
    }

    fn start(self: *Download, torrent: []const u8) !void {
        const a = testing.allocator;
        const arena = self.arena.allocator();
        const opts = self.opts;
        self.session = try Session.load(a, torrent, "/unused");
        var none = try Bitfield.init(a, opts.pieces);
        defer none.deinit(a);
        self.tracker = try PieceTracker.init(a, opts.pieces, opts.piece_size, self.data.len, &none, 0);

        self.el = try EventLoop.initBareWithIO(a, try SimIO.init(a, .{
            .socket_capacity = 64,
            .seed = opts.seed,
            .recv_queue_capacity_bytes = 8 * 1024 * 1024,
            .pending_capacity = 16384,
            .faults = .{ .recv_latency_ns = pass_ns, .write_latency_ns = 10 * pass_ns },
        }), 0);
        self.el.hasher = try Hasher.simInit(a, opts.seed);
        self.el.hasher.?.sim.faults = .{ .verify_result_delay_ticks_min = 5, .verify_result_delay_ticks_max = 5 };
        self.el.encryption_mode = .disabled;
        self.el.clock = varuna.runtime.Clock.simAtSecs(1_000_000);
        const fds = try arena.alloc(posix.fd_t, self.session.metainfo.files.len);
        for (fds, file..) |*fd, n| fd.* = @intCast(n);
        self.tid = try self.el.addTorrent(&self.session, &self.tracker, fds, @splat('v'));

        const every_piece = try arena.alloc(u8, (opts.pieces + 7) / 8);
        @memset(every_piece, 0xff);
        if (opts.pieces % 8 != 0) every_piece[every_piece.len - 1] <<= @intCast(8 - opts.pieces % 8);
        self.bitfield = every_piece;
        for (0..opts.peers) |_| try self.addPeer(.honest);
        if (opts.web_seed) {
            const port = try self.server.start(&self.el.io);
            self.executor = try HttpExecutor.create(a, &self.el.io, .{});
            self.executor.?.clock = self.el.clock;
            self.el.http_executor = self.executor;
            const url = try std.fmt.allocPrint(arena, "http://127.0.0.1:{d}/{s}", .{ port, if (self.files.len > 0) "" else "f" });
            const seeds = try a.create(WebSeedManager); // owned by the event loop
            const info = self.session.metainfo;
            seeds.* = try WebSeedManager.init(a, &.{url}, info.name, info.isMultiFile(), info.files, opts.piece_size, self.data.len);
            try self.el.setWebSeeds(self.tid, seeds);
        }
    }

    pub fn addPeer(self: *Download, behavior: varuna.sim.sim_peer.Behavior) !void {
        const arena = self.arena.allocator();
        const i = self.peers.items.len;
        const pair = try self.el.io.createSocketpair();
        const peer = try arena.create(SimPeer);
        try self.peers.append(arena, peer);
        try peer.init(.{
            .io = &self.el.io,
            .fd = pair[0],
            .role = .seeder,
            .behavior = behavior,
            .info_hash = self.session.metainfo.info_hash,
            .peer_id = @splat(@intCast(i)),
            .piece_count = self.opts.pieces,
            .piece_size = self.opts.piece_size,
            .bitfield = self.bitfield,
            .piece_data = self.data,
            .rng = &self.rng,
            .sent = self.sent,
        });
        const slot = try self.el.addConnectedPeerWithAddress(pair[1], self.tid, .initIp4(.{ 10, 0, 0, @intCast(i + 1) }, 6881));
        try self.slots.append(arena, slot);
    }

    pub fn deinit(self: *Download) void {
        const a = testing.allocator;
        if (self.executor) |executor| {
            executor.destroy();
            self.el.http_executor = null;
            self.server.stop(&self.el.io);
        }
        for (self.peers.items) |peer| peer.disconnect();
        for (0..10) |_| self.el.io.advance(pass_ns) catch {};
        self.el.deinit();
        self.tracker.deinit(a);
        self.session.deinit(a);
        self.arena.deinit();
    }

    pub fn passes(self: *Download, count: usize) !void {
        for (0..count) |_| try self.pass();
    }

    pub fn pass(self: *Download) !void {
        // Its own clock is the real one, and a slow machine needs longer than
        // the timeout of a request.
        if (self.executor) |executor| executor.clock = self.el.clock;
        try self.el.tick();
        self.el.clock.advanceNs(pass_ns);
        try self.el.io.advance(pass_ns);
    }

    /// Download everything, and wait for what is still on its way.
    pub fn finish(self: *Download) !void {
        for (0..20_000) |_| {
            if (self.tracker.isComplete()) break;
            try self.pass();
        } else return error.DownloadStalled;
        try self.passes(100);
        if (self.files.len == 0) return self.expectOnDisk(file, self.data);
        var fd = file;
        var rest: []const u8 = self.data;
        for (self.files) |f| {
            defer rest = rest[f.size..];
            if (f.padding) continue; // is no file
            if (f.size > 0) try self.expectOnDisk(fd, rest[0..f.size]);
            fd += 1;
        }
    }

    pub fn expectOnDisk(self: *Download, fd: posix.fd_t, expected: []const u8) !void {
        const disk = try self.arena.allocator().alloc(u8, expected.len);
        _ = self.el.io.file_state.getPtr(fd).?.readUnion(0, disk);
        try testing.expectEqualSlices(u8, expected, disk);
    }

    pub fn webSeed(self: *Download) *varuna.net.web_seed.WebSeed {
        return &self.el.getTorrentContext(self.tid).?.web_seed_manager.?.seeds[0];
    }

    /// How many blocks were sent for nothing.
    fn repeated(self: *const Download) u32 {
        var count: u32 = 0;
        for (self.sent) |n| count += n - 1;
        return count;
    }
};

/// Answers range requests, one after the other, on every connection.
const WebServer = struct {
    download: *Download,
    /// Never answer.
    stalls: bool = false,
    /// Send wrong bytes.
    corrupts: bool = false,
    /// Close the connection in the middle of an answer. Ends that by itself.
    cuts: bool = false,
    refuses: bool = false,
    failures: u32 = 0,
    /// Files that are not there.
    lacks: []const usize = &.{},
    /// Send each file whole, whatever was asked for.
    ignores_range: bool = false,
    /// Have the files on a mirror, and send everybody there.
    mirror: enum { none, same_names, other_names } = .none,
    /// From this file on, those with an odd number are on another mirror, under
    /// other names.
    mirror_lacks: ?usize = null,
    /// Answers with an error too.
    requests: u32 = 0,
    redirects: u32 = 0,
    fd: posix.fd_t = -1,
    completion: ifc.Completion = .{},
    result: ?ifc.Result = null,
    conns: std.ArrayList(*Conn) = .empty,

    fn onDone(ud: ?*anyopaque, _: *ifc.Completion, result: ifc.Result) ifc.CallbackAction {
        const self: *WebServer = @ptrCast(@alignCast(ud.?));
        self.result = result;
        return .disarm;
    }

    fn wait(self: *WebServer, io: *SimIO) !ifc.Result {
        while (self.result == null) try io.advance(pass_ns);
        defer self.result = null;
        return self.result.?;
    }

    fn start(self: *WebServer, io: *SimIO) !u16 {
        try io.socket(.{ .domain = posix.AF.INET, .sock_type = posix.SOCK.STREAM, .protocol = 0 }, &self.completion, self, onDone);
        self.fd = try (try self.wait(io)).socket;
        try io.bind(.{ .fd = self.fd, .addr = .initIp4(.{ 127, 0, 0, 1 }, 0) }, &self.completion, self, onDone);
        try (try self.wait(io)).bind;
        try io.listen(.{ .fd = self.fd }, &self.completion, self, onDone);
        try (try self.wait(io)).listen;
        try io.accept(.{ .fd = self.fd, .multishot = true }, &self.completion, self, onAccept);
        return io.localAddress(self.fd).?.getPort();
    }

    fn stop(self: *WebServer, io: *SimIO) void {
        io.closeSocket(self.fd);
        for (self.conns.items) |conn| if (conn.fd >= 0) {
            io.closeSocket(conn.fd);
            conn.fd = -1;
        };
    }

    fn onAccept(ud: ?*anyopaque, _: *ifc.Completion, result: ifc.Result) ifc.CallbackAction {
        const self: *WebServer = @ptrCast(@alignCast(ud.?));
        const accepted = result.accept catch return .disarm;
        const arena = self.download.arena.allocator();
        const conn = arena.create(Conn) catch @panic("out of memory");
        self.conns.append(arena, conn) catch @panic("out of memory");
        conn.* = .{ .download = self.download, .fd = accepted.fd };
        conn.receive();
        return .rearm;
    }

    const Conn = struct {
        download: *Download,
        fd: posix.fd_t,
        recv_c: ifc.Completion = .{},
        send_c: ifc.Completion = .{},
        request: [32 * 1024]u8 = undefined,
        len: usize = 0,
        answer: []const u8 = &.{},

        fn receive(self: *Conn) void {
            self.download.el.io.recv(.{ .fd = self.fd, .buf = self.request[self.len..] }, &self.recv_c, self, onRecv) catch @panic("recv");
        }

        fn onRecv(ud: ?*anyopaque, _: *ifc.Completion, result: ifc.Result) ifc.CallbackAction {
            const self: *Conn = @ptrCast(@alignCast(ud.?));
            const n = result.recv catch return .disarm;
            if (n == 0) return .disarm;
            self.len += n;
            if (std.mem.find(u8, self.request[0..self.len], "\r\n\r\n") == null) {
                self.receive();
                return .disarm;
            }
            self.respond() catch @panic("bad request");
            return .disarm;
        }

        fn respond(self: *Conn) !void {
            const d = self.download;
            if (d.server.stalls or self.fd < 0) return;
            const text = self.request[0..self.len];
            const range = (std.mem.find(u8, text, "bytes=") orelse return error.NoRange) + "bytes=".len;
            var numbers = std.mem.splitScalar(u8, std.mem.sliceTo(text[range..], '\r'), '-');
            const first = try std.fmt.parseInt(usize, numbers.first(), 10);
            const last = try std.fmt.parseInt(usize, numbers.next().?, 10);
            d.server.requests += 1;
            var file_start: usize = 0;
            var file_size = d.data.len;
            var lacks = std.mem.findScalar(usize, d.server.lacks, 0) != null and d.files.len == 0;
            const path = text["GET ".len..std.mem.find(u8, text, " HTTP/").?];
            const on_mirror = std.mem.startsWith(u8, path, "/mirror/");
            var elsewhere = d.server.mirror == .other_names;
            if (d.files.len > 0) {
                // The name of the file is its number.
                const i = try std.fmt.parseInt(usize, path[path.len - 4 ..], 10);
                for (d.files[0..i]) |f| file_start += f.size;
                file_size = d.files[i].size;
                if (d.files[i].padding) return error.PaddingAsked;
                if (last >= file_size) return error.PastTheEnd;
                if (d.server.mirror_lacks) |from| if (i >= from and i % 2 == 1) {
                    if (on_mirror and std.mem.find(u8, path, "?") == null) lacks = true;
                    elsewhere = true;
                };
                if (std.mem.findScalar(usize, d.server.lacks, i) != null) lacks = true;
            }
            if (d.server.mirror != .none and !on_mirror) {
                d.server.redirects += 1;
                self.len = 0;
                self.answer = try std.fmt.allocPrint(
                    d.arena.allocator(),
                    "HTTP/1.1 302 Found\r\nContent-Length: 0\r\nLocation: /mirror{s}{s}\r\n\r\n",
                    if (elsewhere) .{ "/get?file=", path[path.len -| 4..] } else .{ "/deep", path },
                );
                return self.send();
            }
            var at = first;
            while (d.files.len == 0 and at <= last) : (at += @min(block_size, d.opts.piece_size)) d.sent[at / @min(block_size, d.opts.piece_size)] += 1;
            self.len = 0;
            self.answer = try std.fmt.allocPrint(
                d.arena.allocator(),
                "HTTP/1.1 206 Partial Content\r\nContent-Length: {d}\r\nContent-Range: bytes {d}-{d}/{d}\r\n\r\n{s}",
                .{ last - first + 1, first, last, file_size, d.data[file_start + first ..][0 .. last - first + 1] },
            );
            if (d.server.corrupts) for (@constCast(self.answer[self.answer.len - (last - first + 1) ..])) |*b| {
                b.* ^= 1;
            };
            if (d.server.ignores_range) self.answer = try std.fmt.allocPrint(
                d.arena.allocator(),
                "HTTP/1.1 200 OK\r\nContent-Length: {d}\r\n\r\n{s}",
                .{ file_size, d.data[file_start..][0..file_size] },
            );
            if (d.server.refuses) self.answer = "HTTP/1.1 503 Busy\r\nContent-Length: 0\r\n\r\n";
            if (lacks) self.answer = "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\n\r\n";
            if (d.server.cuts) self.answer = self.answer[0 .. self.answer.len - (last - first + 1) / 2];
            d.server.failures += @intFromBool(d.server.refuses or d.server.cuts);
            self.send();
        }

        fn send(self: *Conn) void {
            // `SimIO` looks through the whole buffer each time that a part of
            // it is sent, so do not offer megabytes.
            const part = self.answer[0..@min(self.answer.len, 256 * 1024)];
            self.download.el.io.send(.{ .fd = self.fd, .buf = part }, &self.send_c, self, onSent) catch @panic("send");
        }

        fn onSent(ud: ?*anyopaque, _: *ifc.Completion, result: ifc.Result) ifc.CallbackAction {
            const self: *Conn = @ptrCast(@alignCast(ud.?));
            const n = result.send catch return .disarm;
            self.answer = self.answer[n..];
            if (self.answer.len > 0) {
                self.send();
            } else if (self.download.server.cuts) {
                self.download.el.io.closeSocket(self.fd);
                self.fd = -1;
            } else self.receive();
            return .disarm;
        }
    };
};

test "a clean download gets each block once, and in the endgame twice at most" {
    const sizes = [_]struct { u32, u32 }{ .{ 1, block_size }, .{ 8, 32 }, .{ 64, block_size }, .{ 16, 4 * block_size }, .{ 5, 1024 * 1024 }, .{ 3, 4 * 1024 * 1024 } };
    const sources = [_]struct { u8, bool }{ .{ 1, false }, .{ 3, false }, .{ 8, false }, .{ 0, true }, .{ 1, true }, .{ 3, true } };
    const Case = struct { size: @TypeOf(sizes[0]), from: @TypeOf(sources[0]) };
    var cases: [sizes.len * sources.len]Case = undefined;
    for (&cases, 0..) |*case, i| case.* = .{ .size = sizes[i / sources.len], .from = sources[i % sources.len] };
    const Check = struct {
        fn one(case: Case) !void {
            const pieces, const size = case.size;
            const peers, const web_seed = case.from;
            var d: Download = undefined;
            try d.init(.{ .pieces = pieces, .piece_size = size, .peers = peers, .web_seed = web_seed });
            defer d.deinit();
            try d.finish();
            // Only peers help each other before they are slow.
            const allowed: u32 = if (peers > 1) 2 else 1;
            for (d.sent) |n| try testing.expect(n >= 1 and n <= allowed);
            // With three peers, the endgame is a small part of a large torrent.
            if (peers <= 3 and d.sent.len >= 64) try testing.expect(d.repeated() <= d.sent.len / 10);
        }
    };
    try side_by_side.run(Case, &cases, .computes, Check.one);
}

/// Passes everything on, and counts.
const CountingAllocator = struct {
    child: std.mem.Allocator = testing.allocator,
    count: u32 = 0,

    fn allocator(self: *CountingAllocator) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }
    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret: usize) ?[*]u8 {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        self.count += 1;
        return self.child.rawAlloc(len, alignment, ret);
    }
    fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, len: usize, ret: usize) bool {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        return self.child.rawResize(memory, alignment, len, ret);
    }
    fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, len: usize, ret: usize) ?[*]u8 {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        return self.child.rawRemap(memory, alignment, len, ret);
    }
    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret: usize) void {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        self.child.rawFree(memory, alignment, ret);
    }
};

test "a block that arrives needs no new memory" {
    var d: Download = undefined;
    const blocks_per_piece = 16;
    const pieces = 32;
    try d.init(.{ .pieces = pieces, .piece_size = blocks_per_piece * block_size, .peers = 1 });
    defer d.deinit();
    var counting: CountingAllocator = .{};
    d.el.allocator = counting.allocator();
    try d.finish();
    // Each piece needs a few.
    try testing.expect(counting.count < pieces * blocks_per_piece / 2);
}

test "a peer helps when a web seed is slow" {
    var d: Download = undefined;
    try d.init(.{ .pieces = 4, .piece_size = 2 * block_size, .web_seed = true });
    defer d.deinit();
    d.server.stalls = true;
    try d.passes(100);
    try testing.expectEqual(4, d.tracker.in_progress.count);
    try d.addPeer(.honest);
    try d.passes(8_000);
    try testing.expectEqual(0, d.tracker.completedCount());
    try d.passes(3_000);
    try testing.expect(d.tracker.isComplete());
}

test "a web seed takes the pieces that peers are slow with or have left" {
    for ([_]varuna.sim.sim_peer.Behavior{ .greedy, .{ .disconnect_after = .{ .blocks = 1 } } }) |behavior| {
        var d: Download = undefined;
        try d.init(.{ .pieces = 2, .piece_size = 4 * block_size, .web_seed = true });
        defer d.deinit();
        d.el.http_executor = null;
        try d.addPeer(behavior);
        try d.passes(100);
        d.el.http_executor = d.executor;
        if (behavior == .greedy) {
            try testing.expectEqual(8, d.el.peers[d.slots.items[0]].inflight_requests);
            try d.passes(8_000);
            try testing.expectEqual(0, d.tracker.completedCount());
            try d.passes(3_000);
            try testing.expectEqual(0, d.el.peers[d.slots.items[0]].inflight_requests);
        } else try d.passes(1_000);
        try testing.expect(d.tracker.isComplete());
        // The block that the other one sent before it left came for nothing.
        try testing.expectEqual(@intFromBool(behavior != .greedy), d.repeated());
    }
}

test "a web seed gives the files of a v2 torrent, each from its first piece on" {
    // The last pieces of the files are short, so later pieces do not start at a
    // multiple of the piece size.
    const piece_size = 2 * block_size;
    const sizes = [_]u32{ 2 * piece_size + 100, 1000, piece_size + block_size + 1 };
    for ([_]u32{ 1, 16 * piece_size }) |max_request| {
        var d: Download = undefined;
        try d.initV2(piece_size, &sizes);
        defer d.deinit();
        d.el.web_seed_max_request_bytes = max_request;
        // A piece with a wrong hash is not accepted.
        d.server.corrupts = true;
        try d.passes(200);
        try testing.expectEqual(0, d.tracker.completedCount());
        d.server.corrupts = false;
        d.el.clock.advance(10);
        try d.finish();
    }
}

test "a web seed keeps to the download limit" {
    var d: Download = undefined;
    try d.init(.{ .pieces = 16, .piece_size = 4 * block_size, .web_seed = true });
    defer d.deinit();
    // Four pieces a second, and as many at the start. One more may begin with
    // the first bytes that the limit allows.
    d.el.setGlobalDlLimit(4 * 4 * block_size);
    try d.passes(100);
    try testing.expectEqual(5, d.tracker.completedCount());
    try d.passes(1_900);
    const count = d.tracker.completedCount();
    try testing.expect(count >= 11 and count <= 13);
    try d.finish();
}

test "what a web seed fails to send does not count against the download limit" {
    for ([_]bool{ false, true }) |cuts| {
        errdefer printReport("cuts: {}\n", .{cuts});
        var d: Download = undefined;
        try d.init(.{ .pieces = 16, .piece_size = 4 * block_size, .web_seed = true });
        defer d.deinit();
        d.server.cuts = cuts;
        d.server.refuses = !cuts;
        const second = 16 * 4 * block_size;
        d.el.setGlobalDlLimit(second);
        const seed = d.webSeed();
        const start = d.el.clock.nowNs();
        for (0..1_000) |_| {
            if (seed.failed_requests > 0) break;
            try d.pass();
        } else return error.NothingFailed;
        try testing.expectEqual(1, d.server.failures);
        // Of the whole torrent, nothing arrived or one half.
        const arrived: u64 = if (cuts) second / 2 else 0;
        const left = d.el.allowance(d.tid, .download);
        // Time brings new tokens too.
        const refilled = second * (d.el.clock.nowNs() - start) / std.time.ns_per_s;
        try testing.expect(left >= second - arrived);
        try testing.expect(left <= @min(second, second - arrived + refilled));
    }
}
