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
}
