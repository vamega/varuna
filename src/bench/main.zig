const std = @import("std");
const varuna = @import("varuna");

const fs = @import("fs_compat");
var stdout_buffer: [4096]u8 = undefined;

const BenchTimer = struct {
    started: std.Io.Timestamp,

    fn start() error{Unsupported}!BenchTimer {
        return .{ .started = std.Io.Timestamp.now(processIo(), .awake) };
    }

    fn read(self: *BenchTimer) u64 {
        const current = std.Io.Timestamp.now(processIo(), .awake);
        const elapsed = self.started.durationTo(current).nanoseconds;
        if (elapsed <= 0) return 0;
        return @intCast(elapsed);
    }
};

fn processIo() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

fn printResult(
    stdout: *std.Io.Writer,
    name: []const u8,
    iterations: usize,
    elapsed_ns: u64,
    bytes_processed: ?u64,
    checksum: u64,
) !void {
    const per_iteration_ns = @divTrunc(elapsed_ns, iterations);
    try stdout.print("{s}: iterations={}, ns_per_iteration={}", .{ name, iterations, per_iteration_ns });
    if (bytes_processed) |total_bytes| {
        const elapsed_secs_x1000 = elapsed_ns / 1_000_000;
        if (elapsed_secs_x1000 > 0) {
            const mb_per_sec = (total_bytes * 1000) / elapsed_secs_x1000 / (1024 * 1024);
            try stdout.print(", throughput={} MB/s", .{mb_per_sec});
        }
    }
    try stdout.print(", checksum={}\n", .{checksum});
    try stdout.flush();
}

fn benchLogEncoding(stdout: *std.Io.Writer, comptime format: enum { logfmt, json, journal_native }) !void {
    const iterations = 100_000;
    var buffer: [varuna.logging.line_size]u8 = undefined;
    var timer = try BenchTimer.start();
    var bytes: u64 = 0;
    for (0..iterations) |i| {
        const fields = .{
            .host = "tracker.example.org",
            .torrent_id = i,
            .reason = error.Timeout,
        };
        const line = if (format == .journal_native)
            varuna.logging.encodeJournal(&buffer, .native, 1_798_000_000_000, .warn, "tracker", "announce failed", fields)
        else
            varuna.logging.encode(&buffer, if (format == .json) .json else .logfmt, 1_798_000_000_000, .warn, "tracker", "announce failed", fields);
        std.mem.doNotOptimizeAway(line);
        bytes += line.len;
    }
    try printResult(stdout, "log_" ++ @tagName(format), iterations, timer.read(), bytes, bytes);
}

fn benchKernelParser(stdout: *std.Io.Writer) !void {
    var timer = try BenchTimer.start();
    const iterations: usize = 100_000;

    var checksum: u64 = 0;
    for (0..iterations) |_| {
        const parsed = try varuna.runtime.kernel.parseRelease("6.6.87.2-microsoft-standard-WSL2");
        checksum +%= parsed.patch;
    }

    try printResult(stdout, "kernel_parser", iterations, timer.read(), null, checksum);
}

fn benchBencodeParse(stdout: *std.Io.Writer) !void {
    var gpa = std.heap.DebugAllocator(.{}){};
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    // Build a pure bencode dictionary for parsing throughput (not valid torrent metadata)
    var input_buf = std.ArrayList(u8).empty;
    defer input_buf.deinit(allocator);

    try input_buf.appendSlice(allocator, "d");
    for (0..200) |i| {
        const key = try std.fmt.allocPrint(allocator, "{:0>4}", .{i});
        defer allocator.free(key);
        try input_buf.print(allocator, "{}:{s}i{}e", .{ key.len, key, i * 1024 });
    }
    try input_buf.appendSlice(allocator, "e");

    const input = input_buf.items;
    const iterations: usize = 10_000;

    var timer = try BenchTimer.start();
    var checksum: u64 = 0;
    for (0..iterations) |_| {
        const value = try varuna.torrent.bencode.parse(allocator, input);
        checksum +%= @intCast(value.dict.len);
        varuna.torrent.bencode.freeValue(allocator, value);
    }

    const total_bytes: u64 = @as(u64, iterations) * input.len;
    try printResult(stdout, "bencode_parse", iterations, timer.read(), total_bytes, checksum);
}

fn benchSha1Generic(
    stdout: *std.Io.Writer,
    comptime HashFn: type,
    comptime name: []const u8,
    buffer: []const u8,
    iterations: usize,
) !void {
    var timer = try BenchTimer.start();
    var checksum: u64 = 0;
    for (0..iterations) |_| {
        var digest: [20]u8 = undefined;
        HashFn.hash(buffer, &digest, .{});
        checksum +%= digest[0];
    }

    const total_bytes: u64 = @as(u64, iterations) * buffer.len;
    try printResult(stdout, name, iterations, timer.read(), total_bytes, checksum);
}

fn benchSha1DirectShaNi(
    stdout: *std.Io.Writer,
    comptime name: []const u8,
    buffer: []const u8,
    iterations: usize,
) !void {
    const Sha1 = varuna.crypto.varuna_sha1;
    var timer = try BenchTimer.start();
    var checksum: u64 = 0;
    for (0..iterations) |_| {
        // Use the direct SHA-NI round function — no detection, no switch
        var d = Sha1.init(.{});
        var off: usize = 0;
        while (off + 64 <= buffer.len) : (off += 64) {
            d.roundDirectShaNi(@ptrCast(buffer[off..][0..64]));
        }
        // Handle remaining bytes via full update for correctness
        if (off < buffer.len) d.update(buffer[off..]);
        var digest: [20]u8 = undefined;
        d.final(&digest);
        checksum +%= digest[0];
    }
    const total_bytes: u64 = @as(u64, iterations) * buffer.len;
    try printResult(stdout, name, iterations, timer.read(), total_bytes, checksum);
}

fn benchSha1Noop(
    stdout: *std.Io.Writer,
    comptime name: []const u8,
    buffer: []const u8,
    iterations: usize,
) !void {
    // Measures memory bandwidth — read the buffer, return a fixed hash
    var timer = try BenchTimer.start();
    var checksum: u64 = 0;
    for (0..iterations) |_| {
        // Touch every byte to measure read bandwidth
        var sum: u8 = 0;
        for (buffer) |b| sum +%= b;
        checksum +%= sum;
    }
    const total_bytes: u64 = @as(u64, iterations) * buffer.len;
    try printResult(stdout, name, iterations, timer.read(), total_bytes, checksum);
}

fn benchSha1(stdout: *std.Io.Writer) !void {
    const VarunaSha1 = varuna.crypto.varuna_sha1;
    const ActiveSha1 = varuna.crypto.Sha1;
    const StdSha1 = std.crypto.hash.Sha1;

    const piece_256k: usize = 256 * 1024;
    const piece_1m: usize = 1024 * 1024;
    var buffer_256k: [piece_256k]u8 = undefined;
    var buffer_1m: [piece_1m]u8 = undefined;
    for (&buffer_256k, 0..) |*byte, i| byte.* = @truncate(i *% 7 +% 13);
    for (&buffer_1m, 0..) |*byte, i| byte.* = @truncate(i *% 7 +% 13);

    const iterations_256k: usize = 2000;
    const iterations_1m: usize = 500;

    // Report active crypto backend and runtime-detected acceleration
    try stdout.print("crypto_backend={s}, sha1_accel={s}, hw_enabled={}\n", .{
        @tagName(varuna.crypto.crypto_backend),
        @tagName(VarunaSha1.accel()),
        VarunaSha1.hasHwAccel(),
    });
    try stdout.flush();

    // --- 256KB ---
    try benchSha1Noop(stdout, "sha1_noop_256kb", &buffer_256k, iterations_256k);
    try benchSha1Generic(stdout, StdSha1, "sha1_std_256kb", &buffer_256k, iterations_256k);
    try benchSha1Generic(stdout, VarunaSha1, "sha1_varuna_256kb", &buffer_256k, iterations_256k);
    try benchSha1Generic(stdout, ActiveSha1, "sha1_active_256kb", &buffer_256k, iterations_256k);
    try benchSha1DirectShaNi(stdout, "sha1_direct_shani_256kb", &buffer_256k, iterations_256k);

    // --- 1MB ---
    try benchSha1Noop(stdout, "sha1_noop_1mb", &buffer_1m, iterations_1m);
    try benchSha1Generic(stdout, StdSha1, "sha1_std_1mb", &buffer_1m, iterations_1m);
    try benchSha1Generic(stdout, VarunaSha1, "sha1_varuna_1mb", &buffer_1m, iterations_1m);
    try benchSha1Generic(stdout, ActiveSha1, "sha1_active_1mb", &buffer_1m, iterations_1m);
    try benchSha1DirectShaNi(stdout, "sha1_direct_shani_1mb", &buffer_1m, iterations_1m);
}

/// What a piece costs in a v1, a v2 and a hybrid torrent.
fn benchPieceCheck(stdout: *std.Io.Writer) !void {
    const verify = varuna.storage.verify;
    var piece: [4 * 1024 * 1024]u8 = undefined;
    for (&piece, 0..) |*byte, i| byte.* = @truncate(i *% 7 +% 13);
    const iterations = 100;
    inline for (.{ .{ "piece_v1_4mb", .sha1 }, .{ "piece_v2_4mb", .sha256 }, .{ "piece_hybrid_4mb", .both } }) |case| {
        const plan: verify.PiecePlan = .{
            .piece_index = 0,
            .piece_length = piece.len,
            .expected_hash = @splat(0),
            .hash_type = case[1],
            .spans = &.{},
            .v2_leaf_count = piece.len / varuna.torrent.merkle.block_size,
            .v2_length = piece.len,
        };
        var timer = try BenchTimer.start();
        var checksum: u64 = 0;
        for (0..iterations) |_| {
            const check = verify.checkPiece(&piece, plan);
            checksum +%= @as(u64, check.actual_hash_v2[0]) + @intFromBool(check.valid);
        }
        try printResult(stdout, case[0], iterations, timer.read(), iterations * piece.len, checksum);
    }
}

fn benchMetainfoParse(stdout: *std.Io.Writer) !void {
    var gpa = std.heap.DebugAllocator(.{}){};
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    // Use same structure as the working tests
    const input =
        "d8:announce14:http://tracker" ++
        "4:infod6:lengthi1048576e4:name8:test.bin12:piece lengthi16384e" ++
        "6:pieces1280:" ++ @as([1280]u8, @splat('A')) ++ "ee";

    const iterations: usize = 1_000;

    var timer = try BenchTimer.start();
    var checksum: u64 = 0;
    for (0..iterations) |_| {
        const info = try varuna.torrent.metainfo.parse(allocator, input);
        checksum +%= info.piece_length;
        varuna.torrent.metainfo.freeMetainfo(allocator, info);
    }

    const total_bytes: u64 = @as(u64, iterations) * input.len;
    try printResult(stdout, "metainfo_parse", iterations, timer.read(), total_bytes, checksum);
}

fn benchBitfieldOps(stdout: *std.Io.Writer) !void {
    var gpa = std.heap.DebugAllocator(.{}){};
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    const piece_count: u32 = 10_000;
    var bf = try varuna.bitfield.Bitfield.init(allocator, piece_count);
    defer bf.deinit(allocator);

    const iterations: usize = 1_000;

    var timer = try BenchTimer.start();
    var checksum: u64 = 0;
    for (0..iterations) |iter| {
        // Simulate scanning for a claimable piece (rarest-first inner loop)
        var i: u32 = 0;
        while (i < piece_count) : (i += 1) {
            if (!bf.has(i)) {
                checksum +%= i;
                break;
            }
        }
        // Set a piece to simulate progress
        bf.set(@intCast(iter % piece_count)) catch {};
    }

    // Stops on the first hole. The number of positions visited varies.
    try printResult(stdout, "bitfield_scan_10k", iterations, timer.read(), null, checksum);
}

fn benchInventory(stdout: *std.Io.Writer) !void {
    const a = std.heap.page_allocator;
    const count = 20_000;
    var initial = try varuna.bitfield.Bitfield.init(a, count);
    defer initial.deinit(a);
    var tracker = try varuna.torrent.piece_tracker.PieceTracker.init(a, count, 1, count, &initial, 0);
    defer tracker.deinit(a);
    var peer = try varuna.bitfield.Bitfield.init(a, count);
    defer peer.deinit(a);
    var rng = std.Random.DefaultPrng.init(4);
    for (0..count) |i| if (rng.random().boolean()) {
        try peer.set(@intCast(i));
    };

    const iterations = 2_000;
    var checksum: u64 = 0;
    var timer = try BenchTimer.start();
    for (0..iterations) |i| {
        tracker.addBitfieldAvailability(&peer);
        checksum += tracker.availability[i];
        tracker.removeBitfieldAvailability(&peer);
    }
    const elapsed = timer.read();
    for (tracker.availability) |n| if (n != 0) return error.WrongAvailability;
    try printResult(stdout, "inventory_join_leave_20k", iterations, elapsed, null, checksum);
}

/// Downloads a whole torrent from 50 peers and reports the time per claimed piece.
/// `share` is the part of the pieces, in percent, that each peer starts with.
fn benchPiecePicker(stdout: *std.Io.Writer, name: []const u8, share: u8) !void {
    const Bitfield = varuna.bitfield.Bitfield;
    const allocator = std.heap.page_allocator;
    const piece_count: u32 = 20_000;

    var prng = std.Random.DefaultPrng.init(1);
    const random = prng.random();
    var none = try Bitfield.init(allocator, piece_count);
    defer none.deinit(allocator);
    var tracker = try varuna.torrent.piece_tracker.PieceTracker.init(allocator, piece_count, 1, piece_count, &none, 0);
    defer tracker.deinit(allocator);

    var peers: [50]Bitfield = undefined;
    for (&peers) |*peer| {
        peer.* = try Bitfield.init(allocator, piece_count);
        for (0..piece_count) |i| {
            if (random.uintLessThan(u8, 100) < share) try peer.set(@intCast(i));
        }
        tracker.addBitfieldAvailability(peer);
    }
    defer for (&peers) |*peer| peer.deinit(allocator);

    var claimed: usize = 0;
    var checksum: u64 = 0;
    var timer = try BenchTimer.start();
    for (0..piece_count * 2) |_| {
        const peer = &peers[random.uintLessThan(usize, peers.len)];
        // Leechers gain pieces while we download.
        const news = random.uintLessThan(u32, piece_count);
        if (!peer.has(news)) {
            try peer.set(news);
            tracker.addAvailability(news);
        }
        const piece = tracker.claimPiece(peer) orelse continue;
        if (tracker.completePiece(piece, 1)) claimed += 1;
        checksum +%= piece * claimed;
    }
    try printResult(stdout, name, claimed, timer.read(), null, checksum);
}

/// A UI polls the same selective download between inventory changes.
/// Measure these separately so that one remaining scan cannot hide another.
fn benchPieceStats(stdout: *std.Io.Writer) !void {
    const allocator = std.heap.page_allocator;
    const count = 10_000;
    const iterations = 10_000;
    var complete = try varuna.bitfield.Bitfield.init(allocator, count);
    defer complete.deinit(allocator);
    for (0..count / 2) |i| try complete.set(@intCast(i));
    var tracker = try varuna.torrent.piece_tracker.PieceTracker.init(allocator, count, 16, count * 16 - 5, &complete, count * 8);
    defer tracker.deinit(allocator);
    var wanted = try varuna.bitfield.Bitfield.init(allocator, count);
    for (0..count / 2) |i| try wanted.set(@intCast(i * 2 + 1));
    tracker.setWanted(wanted);
    tracker.addBitfieldAvailability(&complete);

    var timer = try BenchTimer.start();
    var checksum: u64 = 0;
    for (0..iterations) |_| {
        checksum +%= tracker.wantedSize();
        checksum +%= tracker.wantedBytesComplete();
    }
    try printResult(stdout, "selected_bytes_10k", iterations, timer.read(), null, checksum);

    timer = try BenchTimer.start();
    checksum = 0;
    for (0..iterations) |_| checksum +%= @intFromFloat(tracker.distributedCopies() * count);
    try printResult(stdout, "availability_10k", iterations, timer.read(), null, checksum);
}

/// A nonsequential piece lookup in a torrent of small files.
fn benchFileLookup(stdout: *std.Io.Writer) !void {
    const Layout = varuna.torrent.layout.Layout;
    const a = std.heap.page_allocator;
    const count = 10000;
    const files = try a.alloc(Layout.File, count);
    defer a.free(files);
    for (files, 0..) |*file, i| file.* = .{
        .length = 16384,
        .torrent_offset = i * 16384,
        .first_piece = @intCast(i),
        .end_piece_exclusive = @intCast(i + 1),
        .path = &.{},
    };
    var session: varuna.torrent.session.Session = undefined;
    session.layout = .{ .piece_length = 16384, .piece_count = count, .total_size = count * 16384, .files = files };
    var scratch: [8]Layout.Span = undefined;
    const iterations = 20000;
    var checksum: u64 = 0;
    var timer = try BenchTimer.start();
    for (0..iterations) |i| {
        const index: u32 = @intCast(i * 7919 % count);
        const plan = try varuna.storage.verify.planPieceSpansWithScratch(a, &session, index, &scratch);
        defer plan.deinit(a);
        if (plan.spans.len != 1 or plan.spans[0].file_index != index) return error.WrongSpan;
        checksum += plan.spans[0].file_index + plan.spans[0].length;
    }
    try printResult(stdout, "plan_piece_10k_files", iterations, timer.read(), null, checksum);
}

pub fn main() !void {
    var writer = fs.File.stdout().writer(&stdout_buffer);
    const stdout = &writer.interface;

    try benchKernelParser(stdout);
    try benchLogEncoding(stdout, .logfmt);
    try benchLogEncoding(stdout, .json);
    try benchLogEncoding(stdout, .journal_native);
    try benchBencodeParse(stdout);
    try benchSha1(stdout);
    try benchPieceCheck(stdout);
    try benchMetainfoParse(stdout);
    try benchBitfieldOps(stdout);
    try benchFileLookup(stdout);
    try benchInventory(stdout);
    try benchPieceStats(stdout);
    try benchPiecePicker(stdout, "piece_picker_20k_seeds", 100);
    try benchPiecePicker(stdout, "piece_picker_20k_leechers", 50);
    try benchDhtFindClosest(stdout);
    try benchJsonEscape(stdout);
    try benchPieceSetsAlt(stdout);
    try benchUtpInOrder(stdout);
    try benchTcpPendingSends(stdout);
    try benchSeedInterleaved(stdout);
    try benchUtpOwnerLookup(stdout);
    try benchPeerMaintSameSecond(stdout);
    try benchUtpWindow256(stdout);
    try benchBitfieldWords20k(stdout);
    try benchRc416k(stdout);
    try benchSaveDoubtUnchanged(stdout);
    try benchStoreWriterBatch64(stdout);
    try benchPeerSync200(stdout);
    try benchCandidateList3k(stdout);
    try benchDiskSchedLookupAdmit(stdout);
}

fn benchDiskSchedLookupAdmit(stdout: *std.Io.Writer) !void {
    const ds = varuna.io.disk_scheduler;
    var sched: ds.Scheduler = .{};
    const device = varuna.io.disk_failure.StorageDevice{ .backing = 42, .mount = 42 };
    const id = sched.resolve(device, 1_000);
    if (id == 0) return error.DiskSchedulerUnavailable;
    const iterations: usize = 2_000_000;
    var checksum: u64 = 0;
    var timer = try BenchTimer.start();
    for (0..iterations) |i| {
        const now_ms: i64 = @intCast(1_000 + (i & 0xff));
        const domain = sched.resolve(device, now_ms);
        if (sched.tryAdmit(domain, .fast_read, 1, now_ms)) {
            checksum +%= domain;
            sched.releaseAdmitted(domain, .fast_read, 1);
        }
    }
    try printResult(stdout, "disk_sched_lookup_admit", iterations, timer.read(), null, checksum);
}

fn benchUtpOwnerLookup(stdout: *std.Io.Writer) !void {
    const SimIO = varuna.io.sim_io.SimIO;
    const EL = varuna.io.event_loop.EventLoopOf(SimIO);
    const utp_handler = varuna.io.utp_handler;
    const utp_mgr = varuna.net.utp_manager;
    const net = @import("net_compat");
    const allocator = std.heap.page_allocator;

    var el = try EL.initBareWithIOCapacity(allocator, try SimIO.init(allocator, .{}), 0, 3001);
    defer el.deinit();
    const mgr = try allocator.create(utp_mgr.UtpManager);
    mgr.* = .initWithSettingsNoPrealloc(allocator, .{ .packet_pool_initial_bytes = 8192, .packet_pool_max_bytes = 8192 });
    el.utp_manager = mgr;
    const remote = net.Address.initIp4(.{ 10, 0, 0, 1 }, 6881);
    const utp_slot = (try mgr.connect(&el.random, remote, 0)).slot;

    const peer_slot: u16 = 3000;
    el.peers[peer_slot] = .{
        .fd = -1,
        .state = .active_recv_header,
        .mode = .outbound,
        .transport = .utp,
        .utp_slot = utp_slot,
        .address = remote,
    };
    el.peer_count = 1;
    if (@hasDecl(EL, "attachUtpPeerOwner")) el.attachUtpPeerOwner(utp_slot, peer_slot);

    const iterations: usize = 200_000;
    var checksum: u64 = 0;
    var timer = try BenchTimer.start();
    for (0..iterations) |_| {
        const found = utp_handler.findPeerByUtpSlot(&el, utp_slot) orelse return error.MissingPeer;
        std.mem.doNotOptimizeAway(found);
        checksum +%= found;
    }
    try printResult(stdout, "utp_owner_lookup_3k", iterations, timer.read(), null, checksum);
}

fn benchPeerMaintSameSecond(stdout: *std.Io.Writer) !void {
    const SimIO = varuna.io.sim_io.SimIO;
    const EL = varuna.io.event_loop.EventLoopOf(SimIO);
    const peer_policy = varuna.io.peer_policy;
    const allocator = std.heap.page_allocator;

    const n_peers: u16 = 1000;
    var el = try EL.initBareWithIOCapacity(allocator, try SimIO.init(allocator, .{}), 0, n_peers);
    defer el.deinit();
    el.clock = .simAtSecs(500);

    for (0..n_peers) |i| {
        const slot: u16 = @intCast(i);
        el.peers[slot].state = .active_recv_header;
        el.peers[slot].mode = .outbound;
        el.peers[slot].last_speed_check = 500;
        el.peer_times[slot].last_activity = 499;
        el.peer_count += 1;
        el.markActivePeer(slot);
    }
    defer for (0..n_peers) |i| {
        el.peers[i].state = .free;
    };

    const iterations: usize = 5_000;
    var checksum: u64 = 0;
    var timer = try BenchTimer.start();
    for (0..iterations) |_| {
        peer_policy.checkPeerTimeouts(&el);
        peer_policy.sendKeepAlives(&el);
        peer_policy.updateSpeedCounters(&el);
        checksum +%= el.peer_count;
    }
    try printResult(stdout, "peer_maint_same_sec_1k", iterations, timer.read(), null, checksum);
}

fn benchUtpWindow256(stdout: *std.Io.Writer) !void {
    const utp = varuna.net.utp;
    const allocator = std.heap.page_allocator;
    var pool = try utp.UtpPacketPool.init(allocator, .{
        .initial_bytes = 2 * 1024 * 1024,
        .max_bytes = 4 * 1024 * 1024,
        .mtu_slot_bytes = utp.max_datagram,
    });
    defer pool.deinit();
    var sock = utp.UtpSocket{};
    sock.allocator = allocator;
    sock.packet_pool = &pool;
    sock.state = .connected;
    sock.send_id = 10;
    sock.peer_wnd_size = 4 * 1024 * 1024;
    sock.ledbat.cwnd = 4 * 1024 * 1024;
    defer sock.deinit();

    var hdr_buf: [utp.Header.size]u8 = @splat(0);
    var body: [utp.max_payload]u8 = @splat(0xab);
    for (0..256) |i| {
        _ = try sock.bufferData(@intCast(i + 1), &hdr_buf, &body, utp.max_payload, 1000);
    }

    const iterations: usize = 200_000;
    var checksum: u64 = 0;
    var timer = try BenchTimer.start();
    for (0..iterations) |i| {
        const pkt = sock.prepareDataPacket(utp.max_payload, @truncate(2000 + i)).?;
        std.mem.doNotOptimizeAway(pkt);
        checksum +%= pkt.payload_len;
    }
    try printResult(stdout, "utp_window_256", iterations, timer.read(), null, checksum);
}

fn benchBitfieldWords20k(stdout: *std.Io.Writer) !void {
    const Bitfield = varuna.bitfield.Bitfield;
    const PieceTracker = varuna.torrent.piece_tracker.PieceTracker;
    const allocator = std.heap.page_allocator;
    const piece_count: u32 = 20_000;

    var initial = try Bitfield.init(allocator, piece_count);
    defer initial.deinit(allocator);
    var wanted = try Bitfield.init(allocator, piece_count);
    var peer = try Bitfield.init(allocator, piece_count);
    defer peer.deinit(allocator);
    var rng = std.Random.DefaultPrng.init(77);
    for (0..piece_count) |i| {
        if (rng.random().uintLessThan(u8, 100) < 50) try initial.set(@intCast(i));
        if (rng.random().uintLessThan(u8, 100) < 50) try wanted.set(@intCast(i));
        if (rng.random().uintLessThan(u8, 100) < 80) try peer.set(@intCast(i));
    }

    var tracker = try PieceTracker.init(allocator, piece_count, 16384, piece_count * 16384, &initial, @as(u64, initial.count) * 16384);
    defer tracker.deinit(allocator);
    tracker.setWanted(wanted);
    tracker.setSequential(true);

    const iterations: usize = 5_000;
    var checksum: u64 = 0;
    var timer = try BenchTimer.start();
    for (0..iterations) |i| {
        const start: u32 = @intCast((i * 13) % 5000);
        checksum +%= tracker.countCompleteInRange(start, start + 15000);
    }
    try printResult(stdout, "bitfield_range_20k", iterations, timer.read(), null, checksum);

    const claim_iters: usize = 2_000;
    checksum = 0;
    timer = try BenchTimer.start();
    for (0..claim_iters) |_| {
        if (tracker.claimPiece(&peer)) |p| {
            checksum +%= p;
            tracker.releasePiece(p);
        }
    }
    try printResult(stdout, "piece_picker_seq_20k", claim_iters, timer.read(), null, checksum);
}

fn benchRc416k(stdout: *std.Io.Writer) !void {
    const Rc4 = varuna.crypto.rc4.Rc4;
    var enc = Rc4.initDiscardBep6("0123456789abcdef0123");
    var buf: [16 * 1024]u8 = @splat(0x42);
    const iterations: usize = 20_000;
    var checksum: u64 = 0;
    var timer = try BenchTimer.start();
    for (0..iterations) |_| {
        enc.process(&buf, &buf);
        checksum +%= buf[0] +% buf[buf.len - 1];
    }
    try printResult(stdout, "rc4_16k_inplace", iterations, timer.read(), iterations * buf.len, checksum);
}

fn benchDhtFindClosest(stdout: *std.Io.Writer) !void {
    const allocator = std.heap.page_allocator;
    const rt = varuna.dht.routing_table;
    const node_id = varuna.dht.node_id;
    const net = @import("net_compat");
    var rng = varuna.runtime.random.Random.simRandom(0x501);
    const table = try allocator.create(rt.RoutingTable);
    defer allocator.destroy(table);
    const own_id = node_id.generateRandom(&rng);
    table.* = rt.RoutingTable.init(own_id);

    var added: usize = 0;
    var bucket: usize = 160;
    while (bucket > 0 and added < 1000) {
        bucket -= 1;
        const cap: usize = if (bucket < rt.K) @min(rt.K, @as(usize, 1) << @intCast(bucket)) else rt.K;
        var in_b: usize = 0;
        while (in_b < cap and added < 1000) {
            const id = node_id.randomIdInBucket(&rng, own_id, @intCast(bucket));
            const res = table.addNode(.{
                .id = id,
                .address = net.Address.initIp4(.{ 10, 0, 0, @intCast((added % 250) + 1) }, 6881),
                .last_seen = 1_000_000,
                .ever_responded = (added % 5 != 0),
                .failed_queries = if (added % 5 == 0) 2 else 0,
            }, 1_000_000);
            if (res == .added) {
                added += 1;
                in_b += 1;
            }
        }
    }

    var targets: [64]node_id.NodeId = undefined;
    for (&targets) |*t| t.* = node_id.generateRandom(&rng);

    const iterations: usize = 50_000;
    var buf: [rt.K]node_id.NodeInfo = undefined;
    var checksum: u64 = 0;
    var timer = try BenchTimer.start();
    for (0..iterations) |i| {
        const n = table.findClosest(targets[i & 63], rt.K, &buf);
        checksum +%= buf[0].id[0] +% buf[n - 1].id[19];
    }
    try printResult(stdout, "dht_find_closest_1k", iterations, timer.read(), null, checksum);
}

fn benchJsonEscape(stdout: *std.Io.Writer) !void {
    const json_body = varuna.rpc.json_body;
    const samples = [_][]const u8{
        "/srv/seedbox/downloads/linux-iso/ubuntu-26.04.1-desktop-amd64-release-2026.iso",
        "Debian.13.Trixie.amd64.DVD.1.Official.Release.Collection.2026-GROUP/debian.iso",
        "Show.Name.S01E01.1080p.WEB-DL.DDP5.1.H.265-RELEASE [Part \"1\" \\ Special]",
        "Archival-Dataset-2026-Alpha-Beta-Gamma-Delta-Epsilon-Zeta-Eta-Theta-Iota-00042",
    };
    const iterations: usize = 200_000;
    var out_buf: [512]u8 = undefined;
    var checksum: u64 = 0;
    var total_bytes: u64 = 0;
    var timer = try BenchTimer.start();
    for (0..iterations) |i| {
        const s = samples[i & 3];
        var w: std.Io.Writer = .fixed(&out_buf);
        var j: std.json.Stringify = .{ .writer = &w };
        try j.write(json_body.text(s));
        const written = w.buffered();
        checksum +%= written.len +% written[written.len - 2];
        total_bytes += s.len;
    }
    try printResult(stdout, "json_escape_text", iterations, timer.read(), total_bytes, checksum);
}

fn benchPieceSetsAlt(stdout: *std.Io.Writer) !void {
    const sqlite = varuna.storage.sqlite3;
    const ps_mod = varuna.storage.piece_sets;
    var handle: ?*sqlite.Db = null;
    if (sqlite.sqlite3_open_v2(":memory:", &handle, sqlite.SQLITE_OPEN_READWRITE, null) != sqlite.SQLITE_OK) return error.OpenFailed;
    const db = handle.?;
    defer _ = sqlite.sqlite3_close(db);
    try sqlite.exec(db, ps_mod.table);
    var sets = try ps_mod.PieceSets.init(db);
    defer sets.deinit();

    var pieces: [400]u32 = undefined;
    for (&pieces, 0..) |*p, i| p.* = @intCast((i % 4) * 4096 + i / 4);
    const hash: [20]u8 = @splat(0x42);

    const iterations: usize = 200;
    var checksum: u64 = 0;
    var timer = try BenchTimer.start();
    for (0..iterations) |_| {
        try sqlite.exec(db, "BEGIN IMMEDIATE");
        try sets.clear(&hash);
        try sets.add(&hash, &pieces);
        try sqlite.exec(db, "COMMIT");
        checksum +%= pieces[0] + 1;
    }
    try printResult(stdout, "piece_sets_alt_400", iterations, timer.read(), null, checksum);
}

fn benchUtpInOrder(stdout: *std.Io.Writer) !void {
    const utp = varuna.net.utp;
    const utp_mgr = varuna.net.utp_manager;
    try stdout.print("utp_sizes: UtpSocket={}, ProcessResult={}, PacketResult={}\n", .{
        @sizeOf(utp.UtpSocket),
        @sizeOf(utp.ProcessResult),
        @sizeOf(utp_mgr.PacketResult),
    });

    const allocator = std.heap.page_allocator;
    var sock = utp.UtpSocket{};
    sock.allocator = allocator;
    sock.state = .connected;
    sock.send_id = 10;
    sock.ack_nr = 0;
    defer sock.deinit();

    var payload: [1380]u8 = @splat(0x5a);
    const iterations: usize = 200_000;
    var seq: u16 = 1;
    var checksum: u64 = 0;
    var timer = try BenchTimer.start();
    for (0..iterations) |i| {
        const hdr = utp.Header{
            .packet_type = .st_data,
            .extension = .none,
            .connection_id = 10,
            .timestamp_us = @truncate(i * 10),
            .timestamp_diff_us = 0,
            .wnd_size = 1024 * 1024,
            .seq_nr = seq,
            .ack_nr = 0,
        };
        const res = sock.processPacket(hdr, &payload, @truncate(i * 10 + 5));
        std.mem.doNotOptimizeAway(res);
        checksum +%= res.data_len +% res.response_len +% res.response.?[19];
        seq +%= 1;
    }
    try printResult(stdout, "utp_inorder_data", iterations, timer.read(), iterations * payload.len, checksum);

    // Also measure UtpManager.processPacket end-to-end on real encoded datagrams
    // (exposes PacketResult struct copies + header decode + socket dispatch).
    const net = @import("net_compat");
    var mgr = utp_mgr.UtpManager.init(allocator);
    defer mgr.deinit();
    const remote = net.Address.initIp4(.{ 10, 0, 0, 1 }, 6881);
    const syn_buf = (utp.Header{
        .packet_type = .st_syn,
        .extension = .none,
        .connection_id = 500,
        .timestamp_us = 1000,
        .timestamp_diff_us = 0,
        .wnd_size = 1024 * 1024,
        .seq_nr = 1,
        .ack_nr = 0,
    }).encode();
    _ = mgr.processPacket(&syn_buf, remote, 1000).?;
    const slot = mgr.accept().?;
    const conn_id = mgr.getSocket(slot).?.recv_id;

    var pkt: [utp.Header.size + 1380]u8 = @splat(0x5a);
    var mseq: u16 = 2;
    var mchecksum: u64 = 0;
    timer = try BenchTimer.start();
    for (0..iterations) |i| {
        const hdr = utp.Header{
            .packet_type = .st_data,
            .extension = .none,
            .connection_id = conn_id,
            .timestamp_us = @truncate(2000 + i * 10),
            .timestamp_diff_us = 0,
            .wnd_size = 1024 * 1024,
            .seq_nr = mseq,
            .ack_nr = 0,
        };
        @memcpy(pkt[0..utp.Header.size], &hdr.encode());
        const res = mgr.processPacket(&pkt, remote, @truncate(2000 + i * 10 + 5)).?;
        std.mem.doNotOptimizeAway(res);
        mchecksum +%= res.data_len +% res.response_len +% res.response.?[19];
        mseq +%= 1;
    }
    try printResult(stdout, "utp_mgr_inorder_data", iterations, timer.read(), iterations * 1380, mchecksum);
}

fn benchTcpPendingSends(stdout: *std.Io.Writer) !void {
    const SimIO = varuna.io.sim_io.SimIO;
    const EL = varuna.io.event_loop.EventLoopOf(SimIO);
    const protocol = varuna.io.protocol;
    const net = @import("net_compat");
    const allocator = std.heap.page_allocator;

    const num_peers: u16 = 256;
    var el = try EL.initBareWithIOCapacity(allocator, try SimIO.init(allocator, .{
        .socket_capacity = num_peers * 2 + 8,
        .recv_queue_capacity_bytes = 64 * 1024,
        .hostility = .none,
    }), 0, num_peers);
    defer el.deinit();
    const tid = try el.addTorrentContext(.{ .shared_fds = &.{}, .info_hash = @splat(0x11), .peer_id = @splat(0x22) });

    var remotes: [num_peers]@import("posix_compat").fd_t = undefined;
    for (0..num_peers) |i| {
        const slot: u16 = @intCast(i);
        const fds = try el.io.createSocketpair();
        remotes[i] = fds[1];
        el.peers[slot] = .{
            .fd = fds[0],
            .state = .connecting,
            .mode = .outbound,
            .torrent_id = tid,
            .address = net.Address.initIp4(.{ 127, 0, 0, 1 }, 6881),
        };
        el.peer_count += 1;
        el.markActivePeer(slot);
        el.attachPeerToTorrent(tid, slot);
    }
    defer {
        for (0..num_peers) |i| el.removePeer(@intCast(i));
        for (remotes) |fd| el.io.closeSocket(fd);
    }

    const msg = "0123456789abcdef0123456789abcdef";
    const rounds: usize = 20;
    const total_sends = rounds * num_peers * 4;
    var checksum: u64 = 0;

    var timer = try BenchTimer.start();
    for (0..rounds) |_| {
        for (0..num_peers) |i| {
            const slot: u16 = @intCast(i);
            for (0..4) |_| {
                const ps = try el.trackPendingSendCopy(slot, el.nextSendId(), msg);
                el.submitPendingSend(ps);
            }
            checksum +%= @intFromBool(protocol.hasTooMuchUnsent(&el, slot));
        }
        while (el.pending_sends.items.len > 0) {
            try el.io.tick(1);
        }
    }
    try printResult(stdout, "tcp_send_fifo_256p", total_sends, timer.read(), total_sends * msg.len, checksum);
}

fn benchSeedInterleaved(stdout: *std.Io.Writer) !void {
    const SimIO = varuna.io.sim_io.SimIO;
    const EL = varuna.io.event_loop.EventLoopOf(SimIO);
    const seed_handler = varuna.io.seed_handler;
    const Session = varuna.torrent.session.Session;
    const Bitfield = varuna.bitfield.Bitfield;
    const allocator = std.heap.page_allocator;

    const piece_len: u32 = 256 * 1024;
    const piece_count: u32 = 8;
    const block_len: u32 = 16 * 1024;
    const blocks_per_piece: u32 = piece_len / block_len;
    const total_len: usize = @as(usize, piece_len) * piece_count;
    const hashes: [20 * piece_count]u8 = @splat('h');
    const metainfo = try std.mem.concat(allocator, u8, &.{
        "d4:infod6:lengthi2097152e4:name1:p12:piece lengthi262144e6:pieces160:", &hashes, "ee",
    });
    defer allocator.free(metainfo);
    const session = try Session.load(allocator, metainfo, "/tmp");
    defer session.deinit(allocator);
    var complete = try Bitfield.init(allocator, piece_count);
    defer complete.deinit(allocator);
    for (0..piece_count) |i| try complete.set(@intCast(i));

    var el = try EL.initBareWithIOCapacity(allocator, try SimIO.init(allocator, .{ .hostility = .none }), 0, 16);
    defer el.deinit();
    const file_bytes = try allocator.alloc(u8, total_len);
    defer allocator.free(file_bytes);
    for (file_bytes, 0..) |*b, i| b.* = @intCast(i % 251);
    try el.io.setFileBytes(50, file_bytes);
    const tid = try el.addTorrentContext(.{
        .session = &session,
        .shared_fds = &.{50},
        .complete_pieces = &complete,
        .info_hash = session.metainfo.info_hash,
        .peer_id = @splat('p'),
    });
    for (0..piece_count) |slot| el.peers[slot].torrent_id = tid;

    const repeats: usize = 50;
    const total_blocks: usize = repeats * piece_count * blocks_per_piece;
    var disk_reads: u64 = 0;
    var checksum: u64 = 0;
    var timer = try BenchTimer.start();
    for (0..repeats) |_| {
        for (0..blocks_per_piece) |blk_i| {
            for (0..piece_count) |p_i| {
                var req: [12]u8 = @splat(0);
                std.mem.writeInt(u32, req[0..4], @intCast(p_i), .big);
                std.mem.writeInt(u32, req[4..8], @intCast(blk_i * block_len), .big);
                std.mem.writeInt(u32, req[8..12], block_len, .big);
                const before = el.pending_reads.items.len;
                seed_handler.servePieceRequest(&el, @intCast(p_i), &req);
                if (el.pending_reads.items.len > before) disk_reads += 1;
                while (el.pending_reads.items.len > 0) try el.io.tick(1);
                checksum +%= el.queued_responses.items.len;
                seed_handler.dropQueuedResponses(&el);
            }
        }
    }
    const elapsed = timer.read();
    const read_bytes = disk_reads * piece_len;
    const uploaded_bytes = total_blocks * block_len;
    const amp_x100 = (read_bytes * 100) / uploaded_bytes;
    try stdout.print("seed_interleaved_8p: blocks={}, disk_reads={}, read_amp={}.{d:0>2}x, ", .{
        total_blocks,
        disk_reads,
        amp_x100 / 100,
        amp_x100 % 100,
    });
    try printResult(stdout, "seed_interleaved_8p_time", total_blocks, elapsed, uploaded_bytes, checksum);
}

fn benchSaveDoubtUnchanged(stdout: *std.Io.Writer) !void {
    const SimIO = varuna.io.sim_io.SimIO;
    const SimLoop = varuna.io.event_loop.EventLoopOf(SimIO);
    const TorrentSession = varuna.daemon.torrent_session.TorrentSessionOf(SimIO);
    const torrent_store = varuna.storage.torrent_store;
    const TorrentStoreWriter = varuna.storage.torrent_store_writer.TorrentStoreWriter;
    const allocator = std.heap.c_allocator;

    const info_hash: [20]u8 = @splat(0x33);
    var store = try torrent_store.TorrentStore.open(":memory:");
    errdefer store.close();
    try store.apply(&.{.{ .add = .{ .torrent = .{
        .info_hash = info_hash,
        .source = .{ .magnet = "magnet:?xt=urn:btih:3333333333333333333333333333333333333333" },
        .name = "doubt-bench",
        .save_path = "/tmp",
        .added_on = 0,
    } } }});
    const writer = try TorrentStoreWriter.create(allocator, store, .{});
    defer _ = writer.destroy();

    var loop = try SimLoop.initBareWithIO(allocator, try SimIO.init(allocator, .{}), 0);
    defer loop.deinit();
    const tid = try loop.addTorrentContext(.{
        .shared_fds = &.{},
        .info_hash = info_hash,
        .peer_id = @splat(2),
    });
    for (0..16) |i| try loop.markPieceAwaitingDurability(tid, @intCast(i * 1000));

    var session: TorrentSession = .{
        .allocator = allocator,
        .torrent_bytes = "",
        .save_path = try allocator.dupe(u8, "/tmp"),
        .info_hash = info_hash,
        .info_hash_hex = std.fmt.bytesToHex(info_hash, .lower),
        .name = try allocator.dupe(u8, "doubt-bench"),
        .total_size = 0,
        .piece_count = 20_000,
        .added_on = 0,
        .peer_id = @splat(2),
        .tracker_key = @splat(0),
        .shared_event_loop = &loop,
        .torrent_id_in_shared = tid,
        .store_writer = writer,
        .stored = true,
    };
    defer session.deinit();

    // First save populates initial doubt state.
    session.saveDoubt();
    writer.flush();
    const before_submits = writer.submitted;

    const iterations: usize = 500;
    var timer = try BenchTimer.start();
    for (0..iterations) |_| {
        session.saveDoubt();
    }
    writer.flush();
    const elapsed = timer.read();
    const extra_submits = writer.submitted - before_submits;
    try stdout.print("save_doubt_20k_unchanged: iterations={}, extra_submits={}, ns_per_iteration={}\n", .{
        iterations,
        extra_submits,
        @divTrunc(elapsed, iterations),
    });
    try stdout.flush();
}

fn benchStoreWriterBatch64(stdout: *std.Io.Writer) !void {
    const torrent_store = varuna.storage.torrent_store;
    const TorrentStoreWriter = varuna.storage.torrent_store_writer.TorrentStoreWriter;
    const allocator = std.heap.c_allocator;

    var store = try torrent_store.TorrentStore.open(":memory:");
    errdefer store.close();
    var hashes: [64][20]u8 = undefined;
    for (&hashes, 0..) |*h, i| {
        h.* = @splat(@intCast(i + 1));
        var mag: [60]u8 = undefined;
        const hex = std.fmt.bytesToHex(h.*, .lower);
        const link = try std.fmt.bufPrint(&mag, "magnet:?xt=urn:btih:{s}", .{hex});
        try store.apply(&.{.{ .add = .{ .torrent = .{
            .info_hash = h.*,
            .source = .{ .magnet = link },
            .name = "batch",
            .save_path = "/tmp",
            .added_on = 0,
        } } }});
    }
    const writer = try TorrentStoreWriter.create(allocator, store, .{});
    defer _ = writer.destroy();

    const rounds: usize = 20;
    var timer = try BenchTimer.start();
    for (0..rounds) |r| {
        if (@hasDecl(TorrentStoreWriter, "beginBatch")) writer.beginBatch();
        for (&hashes, 0..) |h, i| {
            _ = try writer.submit(.{ .transfer_stats = .{
                .info_hash = h,
                .totals = .{
                    .total_uploaded = @as(u64, r + 1) * 1024 + i,
                    .total_downloaded = @as(u64, r + 1) * 2048 + i,
                    .total_wasted = 0,
                },
            } });
        }
        if (@hasDecl(TorrentStoreWriter, "endBatch")) writer.endBatch();
        writer.flush();
    }
    const elapsed = timer.read();
    const commits: u64 = if (@hasDecl(TorrentStoreWriter, "commitCount")) writer.commitCount() else 0;
    try stdout.print("store_writer_batch_64: rounds={}, commits={}, ns_per_round={}\n", .{
        rounds,
        commits,
        @divTrunc(elapsed, rounds),
    });
    try stdout.flush();
}

fn benchPeerSync200(stdout: *std.Io.Writer) !void {
    const sync_mod = varuna.rpc.sync;
    const PeerInfo = varuna.daemon.session_manager.SessionManager.PeerInfo;

    const CountingAllocator = struct {
        parent: std.mem.Allocator,
        allocs: usize = 0,

        fn allocator(self: *@This()) std.mem.Allocator {
            return .{ .ptr = self, .vtable = &.{
                .alloc = allocFn,
                .resize = resizeFn,
                .remap = remapFn,
                .free = freeFn,
            } };
        }
        fn allocFn(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.allocs += 1;
            return self.parent.rawAlloc(len, alignment, ret_addr);
        }
        fn resizeFn(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return self.parent.rawResize(memory, alignment, new_len, ret_addr);
        }
        fn remapFn(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return self.parent.rawRemap(memory, alignment, new_len, ret_addr);
        }
        fn freeFn(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.parent.rawFree(memory, alignment, ret_addr);
        }
    };

    const FakePeers = struct {
        rows: []const PeerInfo,
        pub fn getTorrentPeers(self: *@This(), _: std.mem.Allocator, _: []const u8) ![]const PeerInfo {
            return self.rows;
        }
        pub fn freePeerInfos(_: std.mem.Allocator, _: []const PeerInfo) void {}
    };

    var ip_bufs: [200][40]u8 = undefined;
    var rows: [200]PeerInfo = undefined;
    for (0..200) |i| {
        const ip = if (i % 2 == 0)
            try std.fmt.bufPrint(&ip_bufs[i], "198.51.{d}.{d}", .{ (i / 250) + 1, (i % 250) + 1 })
        else
            try std.fmt.bufPrint(&ip_bufs[i], "2001:db8::{x}:{x}", .{ i / 16 + 1, i % 16 + 1 });
        rows[i] = .{
            .ip = ip,
            .port = @intCast(10000 + i),
            .client = "varuna 0.5.0",
            .flags = "D uE",
            .dl_speed = @intCast(i * 1024),
            .ul_speed = @intCast(i * 512),
            .downloaded = @intCast(i * 65536),
            .uploaded = @intCast(i * 32768),
            .progress = 0.5,
        };
    }

    var state_alloc = CountingAllocator{ .parent = std.heap.c_allocator };
    var state = sync_mod.PeerSyncState.init(state_alloc.allocator());
    defer state.deinit();
    var mgr = FakePeers{ .rows = &rows };
    const hash = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";

    // Prime snapshot 1.
    const first = try state.computeDelta(&mgr, std.heap.c_allocator, hash, 0);
    std.heap.c_allocator.free(first);
    const allocs_before = state_alloc.allocs;

    const iterations: usize = 500;
    var checksum: u64 = 0;
    var timer = try BenchTimer.start();
    for (0..iterations) |it| {
        // Mutate 10 peers (5% churn) each poll.
        for (0..10) |j| {
            const idx = (it * 10 + j) % rows.len;
            rows[idx].downloaded += 16384;
        }
        const body = try state.computeDelta(&mgr, std.heap.c_allocator, hash, state.current_rid);
        checksum +%= body.len;
        std.heap.c_allocator.free(body);
    }
    const elapsed = timer.read();
    const state_allocs = state_alloc.allocs - allocs_before;
    try stdout.print("peer_sync_delta_200p: iterations={}, state_allocs={}, ns_per_iteration={}, checksum={}\n", .{
        iterations,
        state_allocs,
        @divTrunc(elapsed, iterations),
        checksum,
    });
    try stdout.flush();
}

fn benchCandidateList3k(stdout: *std.Io.Writer) !void {
    const pc = varuna.io.peer_candidates;
    const net = @import("net_compat");
    const allocator = std.heap.c_allocator;

    var list: pc.PeerCandidateList = .{};
    defer list.deinit(allocator);
    const hash: [20]u8 = @splat(0x7a);

    var addrs: [pc.max_candidates_per_torrent]net.Address = undefined;
    for (0..pc.max_candidates_per_torrent) |i| {
        addrs[i] = net.Address.initIp4(.{ 10, @intCast((i >> 8) & 0xff), @intCast(i & 0xff), 1 }, @intCast(6881 + (i % 1000)));
        _ = try list.add(allocator, addrs[i], hash, .tracker, 1000);
    }

    // 1. Duplicate ingestion / find lookup at full capacity (3,000 entries).
    const lookup_iters: usize = 50_000;
    var checksum: u64 = 0;
    var timer = try BenchTimer.start();
    for (0..lookup_iters) |i| {
        const target = addrs[(i * 73) % pc.max_candidates_per_torrent];
        if (list.find(target, hash)) |idx| checksum +%= idx;
    }
    try printResult(stdout, "candidate_find_3k", lookup_iters, timer.read(), null, checksum);

    // 2. Mark all 3,000 attempted (in retry backoff) and poll nextConnectableIndex.
    for (0..pc.max_candidates_per_torrent) |i| list.markAttempt(i, 1000);
    const poll_iters: usize = 100_000;
    var poll_sum: u64 = 0;
    timer = try BenchTimer.start();
    for (0..poll_iters) |_| {
        const next = list.nextConnectableIndex(1010);
        std.mem.doNotOptimizeAway(next);
        if (next) |idx| poll_sum +%= idx;
    }
    try printResult(stdout, "candidate_backoff_poll_3k", poll_iters, timer.read(), null, poll_sum);
}
