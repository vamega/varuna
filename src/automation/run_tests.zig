//! Parallel work-stealing and runtime-filtered runner for compiled Zig test
//! binaries speaking the `--listen=-` protocol (`TestBinary`).
//!
//! Two problems solved without compiling extra binaries:
//! 1. Parallelism: `zig build test` normally executes all tests in `tests/all.zig`
//!    and `src/root.zig` serially on one core. Spawning N persistent worker
//!    processes over the same compiled binary cuts full-suite wall time ~4x with
//!    LPT (longest-first) scheduling.
//! 2. Zero-recompile runtime filtering (`test-rt`): changing `-Dtest-filter`
//!    normally forces Zig to recompile and relink a new 50-215 MB test binary.
//!    Filtering names at runtime via `query_test_metadata` takes ~0.2-0.5 s and
//!    adds 0 MB to `.zig-cache`.

const std = @import("std");
const builtin = @import("builtin");
const printReport = @import("logging").report;
const Shell = @import("shell.zig");
const TestBinary = @import("test_binary.zig");
const fs = @import("fs_compat");
const sync = @import("sync_compat");

const default_test_timeout_ms: u64 = 300 * std.time.ms_per_s;

const BinaryJob = struct {
    path: []const u8,
    label: []const u8,
};

const WorkItem = struct {
    index: u32,
    name: []const u8,
    priority: u8,
};

const SlowEntry = struct {
    index: u32,
    name: []const u8,
    elapsed_ms: u64,
};

/// Usage:
///   varuna-automation run-tests [--jobs N] [--seed HEX] [--timeout-ms N]
///     [--slowest N] [--warn-slow-ms N]
///     [--label NAME] --bin PATH [--bin PATH]... [--filter SUBSTR]... [SUBSTR...]
pub fn run(shell: *Shell, args: []const []const u8) !void {
    const arena = shell.arena.allocator();
    const cpu_count = std.Thread.getCpuCount() catch 1;
    var jobs: usize = try shell.envInt(usize, "VARUNA_TEST_JOBS", @min(8, @max(1, cpu_count)));
    var seed: u32 = @truncate(@as(u96, @bitCast(std.Io.Timestamp.now(shell.io, .real).toNanoseconds())));
    var timeout_ms: u64 = default_test_timeout_ms;
    var slowest_override: ?usize = null;
    var warn_slow_ms: u64 = try shell.envInt(u64, "VARUNA_WARN_SLOW_MS", 0);
    var bins: std.ArrayList(BinaryJob) = .empty;
    var filters: std.ArrayList([]const u8) = .empty;
    var next_label: ?[]const u8 = null;

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--jobs") and i + 1 < args.len) {
            i += 1;
            const parsed = try std.fmt.parseInt(usize, args[i], 10);
            if (parsed > 0) jobs = parsed;
        } else if (std.mem.eql(u8, arg, "--seed") and i + 1 < args.len) {
            i += 1;
            seed = try std.fmt.parseInt(u32, args[i], 0);
        } else if (std.mem.eql(u8, arg, "--timeout-ms") and i + 1 < args.len) {
            i += 1;
            timeout_ms = try std.fmt.parseInt(u64, args[i], 10);
        } else if (std.mem.eql(u8, arg, "--slowest") and i + 1 < args.len) {
            i += 1;
            slowest_override = try std.fmt.parseInt(usize, args[i], 10);
        } else if (std.mem.eql(u8, arg, "--warn-slow-ms") and i + 1 < args.len) {
            i += 1;
            warn_slow_ms = try std.fmt.parseInt(u64, args[i], 10);
        } else if (std.mem.eql(u8, arg, "--label") and i + 1 < args.len) {
            i += 1;
            next_label = args[i];
        } else if (std.mem.eql(u8, arg, "--bin") and i + 1 < args.len) {
            i += 1;
            const bin_path = args[i];
            const label = next_label orelse fs.path.basename(bin_path);
            next_label = null;
            try bins.append(arena, .{ .path = bin_path, .label = label });
        } else if (std.mem.eql(u8, arg, "--filter") and i + 1 < args.len) {
            i += 1;
            if (args[i].len > 0) try filters.append(arena, args[i]);
        } else if (std.mem.eql(u8, arg, "--")) {
            i += 1;
            while (i < args.len) : (i += 1) {
                if (args[i].len > 0) try filters.append(arena, args[i]);
            }
            break;
        } else if (std.mem.startsWith(u8, arg, "--")) {
            printReport("unknown run-tests argument: {s}\n", .{arg});
            return error.InvalidArgument;
        } else {
            if (arg.len > 0) try filters.append(arena, arg);
        }
    }

    if (bins.items.len == 0) {
        printReport("usage: varuna-automation run-tests [--jobs N] [--slowest N] [--warn-slow-ms N] --bin PATH... [--filter SUBSTR...]\n", .{});
        return error.InvalidArgument;
    }

    const log_dir = try shell.createTempDir("run-tests");
    var total_passed: usize = 0;
    var total_skipped: usize = 0;
    var total_failed: usize = 0;
    const overall_start = std.Io.Timestamp.now(shell.io, .awake);

    for (bins.items, 0..) |bin, bin_idx| {
        const stats = try runBinary(shell, arena, bin, bin_idx, log_dir, jobs, seed, timeout_ms, slowest_override, warn_slow_ms, filters.items);
        total_passed += stats.passed;
        total_skipped += stats.skipped;
        total_failed += stats.failed;
    }

    const elapsed = elapsedSeconds(overall_start, std.Io.Timestamp.now(shell.io, .awake));
    if (total_failed > 0) {
        printReport("run-tests FAILED: {d} passed, {d} skipped, {d} failed in {d:.1} s (arch={s}, jobs={d}, seed=0x{x})\n", .{
            total_passed, total_skipped, total_failed, elapsed, @tagName(builtin.cpu.arch), jobs, seed,
        });
        return error.TestsFailed;
    }
    printReport("run-tests OK: {d} passed, {d} skipped in {d:.1} s (arch={s}, jobs={d}, seed=0x{x})\n", .{
        total_passed, total_skipped, elapsed, @tagName(builtin.cpu.arch), jobs, seed,
    });
}

const BinaryStats = struct {
    passed: usize = 0,
    skipped: usize = 0,
    failed: usize = 0,
};

const SharedQueue = struct {
    shell: *Shell,
    bin_path: []const u8,
    log_dir: []const u8,
    bin_idx: usize,
    seed: u32,
    timeout_ms: u64,
    items: []const WorkItem,
    /// Per-item monotonic elapsed milliseconds indexed by `pos` in `items`
    /// (one unique writer per index, so zero mutex contention between workers).
    durations_ms: []u64,
    next: std.atomic.Value(usize) = .init(0),
    passed: std.atomic.Value(usize) = .init(0),
    skipped: std.atomic.Value(usize) = .init(0),
    failed: std.atomic.Value(usize) = .init(0),
    report_mutex: sync.Mutex = .{},

    fn worker(self: *SharedQueue, worker_id: usize) void {
        var scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer scratch.deinit();
        const alloc = scratch.allocator();

        const log_path = std.fmt.allocPrint(alloc, "{s}/b{d}-w{d}.log", .{ self.log_dir, self.bin_idx, worker_id }) catch {
            _ = self.failed.fetchAdd(1, .monotonic);
            return;
        };
        const tb: TestBinary = .{
            .path = self.bin_path,
            .cwd = ".",
            .env = &self.shell.env,
            .seed = self.seed,
            .log = log_path,
        };

        var session: ?TestBinary.Session = null;
        defer if (session) |*s| s.deinit();

        while (true) {
            const pos = self.next.fetchAdd(1, .monotonic);
            if (pos >= self.items.len) return;
            const item = self.items[pos];

            if (session == null) {
                session = TestBinary.Session.start(tb, self.shell.io) catch |err| {
                    self.recordFailure(item.name, "failed to start worker", @errorName(err), log_path, 0);
                    return;
                };
            }

            const log_offset = fileSize(log_path);
            const started = std.Io.Timestamp.now(self.shell.io, .awake);
            const outcome = session.?.runOne(item.index, self.timeout_ms) catch |err| {
                self.durations_ms[pos] = elapsedMs(started, std.Io.Timestamp.now(self.shell.io, .awake));
                self.recordFailure(item.name, "protocol error", @errorName(err), log_path, log_offset);
                session.?.deinit();
                session = null;
                continue;
            };
            self.durations_ms[pos] = elapsedMs(started, std.Io.Timestamp.now(self.shell.io, .awake));

            switch (outcome) {
                .pass => _ = self.passed.fetchAdd(1, .monotonic),
                .skip => _ = self.skipped.fetchAdd(1, .monotonic),
                .failed => |f| {
                    // Format matches Zig's test runner (`error: 'NAME' ...`) so
                    // `mutants.zig:failedTests` parses failing test names verbatim.
                    var detail_buf: [128]u8 = undefined;
                    const detail = if (f.leak_count > 0)
                        std.fmt.bufPrint(&detail_buf, "leaked {d} allocations", .{f.leak_count}) catch "leaked"
                    else if (f.log_err_count > 0)
                        std.fmt.bufPrint(&detail_buf, "logged {d} errors", .{f.log_err_count}) catch "logged errors"
                    else
                        "failed";
                    self.recordFailure(item.name, detail, "", log_path, log_offset);
                },
                .crashed => {
                    self.recordFailure(item.name, "terminated unexpectedly", "", log_path, log_offset);
                    session.?.deinit();
                    session = null;
                },
                .hung => {
                    self.recordFailure(item.name, "timed out", "", log_path, log_offset);
                    session.?.deinit();
                    session = null;
                },
            }
        }
    }

    fn recordFailure(self: *SharedQueue, test_name: []const u8, reason: []const u8, extra: []const u8, log_path: []const u8, log_offset: u64) void {
        _ = self.failed.fetchAdd(1, .monotonic);
        self.report_mutex.lock();
        defer self.report_mutex.unlock();
        if (extra.len > 0) {
            printReport("error: '{s}' {s}: {s}\n", .{ test_name, reason, extra });
        } else {
            printReport("error: '{s}' {s}\n", .{ test_name, reason });
        }
        var excerpt_buf: [4096]u8 = undefined;
        if (readLogTail(log_path, log_offset, &excerpt_buf)) |excerpt| {
            if (excerpt.len > 0) printReport("{s}\n", .{excerpt});
        }
    }
};

fn runBinary(
    shell: *Shell,
    arena: std.mem.Allocator,
    bin: BinaryJob,
    bin_idx: usize,
    log_dir: []const u8,
    jobs: usize,
    seed: u32,
    timeout_ms: u64,
    slowest_override: ?usize,
    warn_slow_ms: u64,
    filters: []const []const u8,
) !BinaryStats {
    const abs_path = if (fs.path.isAbsolute(bin.path))
        bin.path
    else
        try fs.cwd().realpathAlloc(arena, bin.path);
    const meta_log = try std.fmt.allocPrint(arena, "{s}/b{d}-meta.log", .{ log_dir, bin_idx });
    const meta_bin: TestBinary = .{
        .path = abs_path,
        .cwd = ".",
        .env = &shell.env,
        .seed = seed,
        .log = meta_log,
    };
    const all_names = try meta_bin.names(arena, shell.io);

    const items = try selectAndSort(arena, all_names, filters);
    if (items.len == 0) return .{};

    const durations_ms = try arena.alloc(u64, items.len);
    @memset(durations_ms, 0);

    const worker_count = @min(@max(1, jobs), items.len);
    var queue: SharedQueue = .{
        .shell = shell,
        .bin_path = abs_path,
        .log_dir = log_dir,
        .bin_idx = bin_idx,
        .seed = seed,
        .timeout_ms = timeout_ms,
        .items = items,
        .durations_ms = durations_ms,
    };

    const bin_start = std.Io.Timestamp.now(shell.io, .awake);
    if (worker_count == 1) {
        queue.worker(0);
    } else {
        const threads = try arena.alloc(std.Thread, worker_count);
        for (threads, 0..) |*slot, w| {
            slot.* = try std.Thread.spawn(.{}, SharedQueue.worker, .{ &queue, w });
        }
        for (threads) |slot| slot.join();
    }

    const stats: BinaryStats = .{
        .passed = queue.passed.load(.monotonic),
        .skipped = queue.skipped.load(.monotonic),
        .failed = queue.failed.load(.monotonic),
    };
    const bin_elapsed = elapsedSeconds(bin_start, std.Io.Timestamp.now(shell.io, .awake));
    if (filters.len > 0 or stats.failed > 0 or items.len >= 50) {
        printReport("  [{s}] {d} passed, {d} skipped, {d} failed in {d:.2} s\n", .{
            bin.label, stats.passed, stats.skipped, stats.failed, bin_elapsed,
        });
    }

    const slowest_n = slowest_override orelse if (filters.len == 0 and items.len >= 50) @as(usize, 5) else 0;
    if (slowest_n > 0) {
        const slowest = try selectSlowest(arena, items, durations_ms, slowest_n);
        if (slowest.len > 0) {
            var line: std.ArrayList(u8) = .empty;
            try line.appendSlice(arena, "  slowest: ");
            for (slowest, 0..) |entry, idx| {
                if (idx > 0) try line.appendSlice(arena, ", ");
                try line.print(arena, "{d}ms {s}", .{ entry.elapsed_ms, entry.name });
            }
            printReport("{s}\n", .{line.items});
        }
    }

    if (warn_slow_ms > 0) {
        const all_sorted = try selectSlowest(arena, items, durations_ms, items.len);
        for (all_sorted) |entry| {
            if (entry.elapsed_ms < warn_slow_ms) break;
            printReport("  warning: slow test ({d}ms >= {d}ms): {s}\n", .{ entry.elapsed_ms, warn_slow_ms, entry.name });
        }
    }
    return stats;
}

fn elapsedMs(started: std.Io.Timestamp, finished: std.Io.Timestamp) u64 {
    const ns = started.durationTo(finished).nanoseconds;
    if (ns <= 0) return 0;
    return @intCast(@divTrunc(ns, std.time.ns_per_ms));
}

fn elapsedSeconds(started: std.Io.Timestamp, finished: std.Io.Timestamp) f64 {
    const ns = started.durationTo(finished).nanoseconds;
    if (ns <= 0) return 0;
    return @as(f64, @floatFromInt(ns)) / @as(f64, @floatFromInt(std.time.ns_per_s));
}

/// Select the top `limit` slowest tests sorted descending by monotonic elapsed time
/// (ties broken deterministically by test index, then name).
fn selectSlowest(
    arena: std.mem.Allocator,
    items: []const WorkItem,
    durations_ms: []const u64,
    limit: usize,
) ![]SlowEntry {
    std.debug.assert(items.len == durations_ms.len);
    if (limit == 0 or items.len == 0) return &.{};
    const entries = try arena.alloc(SlowEntry, items.len);
    for (items, durations_ms, entries) |item, elapsed_ms, *entry| {
        entry.* = .{
            .index = item.index,
            .name = item.name,
            .elapsed_ms = elapsed_ms,
        };
    }
    std.mem.sort(SlowEntry, entries, {}, struct {
        fn lessThan(_: void, a: SlowEntry, b: SlowEntry) bool {
            if (a.elapsed_ms != b.elapsed_ms) return a.elapsed_ms > b.elapsed_ms;
            if (a.index != b.index) return a.index < b.index;
            return std.mem.lessThan(u8, a.name, b.name);
        }
    }.lessThan);
    return entries[0..@min(limit, entries.len)];
}

/// Filter test names by substring match (OR across `filters`; empty matches all)
/// and order heaviest known test modules first (LPT) to avoid parallel tail stalls.
fn selectAndSort(
    arena: std.mem.Allocator,
    all_names: []const []const u8,
    filters: []const []const u8,
) ![]WorkItem {
    var items: std.ArrayList(WorkItem) = .empty;
    for (all_names, 0..) |name, idx| {
        if (!matchesAny(name, filters)) continue;
        try items.append(arena, .{
            .index = @intCast(idx),
            .name = name,
            .priority = priorityOf(name),
        });
    }
    std.mem.sort(WorkItem, items.items, {}, struct {
        fn lessThan(_: void, a: WorkItem, b: WorkItem) bool {
            if (a.priority != b.priority) return a.priority < b.priority;
            return a.index < b.index;
        }
    }.lessThan);
    return items.items;
}

fn matchesAny(name: []const u8, filters: []const []const u8) bool {
    if (filters.len == 0) return true;
    for (filters) |f| {
        if (std.mem.indexOf(u8, name, f) != null) return true;
    }
    return false;
}

/// Lower priority number launches earlier (LPT heuristic from profiled durations).
fn priorityOf(name: []const u8) u8 {
    const tier0 = [_][]const u8{
        "dht_many_torrents_test.",
        "fragments.test.an encryption handshake",
        "peer_rules_test.",
        "torrent_store_crash_test.",
    };
    for (tier0) |prefix| if (std.mem.indexOf(u8, name, prefix) != null) return 0;

    const tier1 = [_][]const u8{
        "magnet_test.",
        "restore_test.",
        "sim_mse_handshake_test.",
        "storage.move_job.",
        "io.utp_handler.",
        "io.peer_handler.",
        "received_once_test.",
        "sim_multi_source_eventloop_test.",
        "torrents.test.the v2 hashes",
        "fragments.test.",
    };
    for (tier1) |prefix| if (std.mem.indexOf(u8, name, prefix) != null) return 1;

    const tier2 = [_][]const u8{
        "buggify",
        "stress",
        "io_backend_parity_test.",
        "io_random_test.",
        "sim_executors_test.",
    };
    for (tier2) |prefix| if (std.mem.indexOf(u8, name, prefix) != null) return 2;

    return 3;
}

fn fileSize(path: []const u8) u64 {
    const st = fs.cwd().statFile(path) catch return 0;
    return st.size;
}

fn readLogTail(path: []const u8, offset: u64, buf: []u8) ?[]const u8 {
    var file = fs.cwd().openFile(path, .{}) catch return null;
    defer file.close();
    const size = (file.stat() catch return null).size;
    if (size <= offset) return null;
    const avail = size - offset;
    const read_from = if (avail > buf.len) size - buf.len else offset;
    const to_read: usize = @intCast(size - read_from);
    const n = file.preadAll(buf[0..to_read], read_from) catch return null;
    return std.mem.trimEnd(u8, buf[0..n], "\r\n");
}

test "selectAndSort filters substrings and places slow tests first (LPT)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const names = [_][]const u8{
        "bitfield.test.fast",
        "magnet_test.test.medium",
        "dht_many_torrents_test.test.slow",
        "rpc_arena_buggify_test.test.buggify",
    };

    const all = try selectAndSort(arena.allocator(), &names, &.{});
    try std.testing.expectEqual(@as(usize, 4), all.len);
    try std.testing.expectEqual(@as(u32, 2), all[0].index); // tier 0
    try std.testing.expectEqual(@as(u32, 1), all[1].index); // tier 1
    try std.testing.expectEqual(@as(u32, 3), all[2].index); // tier 2
    try std.testing.expectEqual(@as(u32, 0), all[3].index); // tier 3

    const filtered = try selectAndSort(arena.allocator(), &names, &.{ "bitfield", "magnet" });
    try std.testing.expectEqual(@as(usize, 2), filtered.len);
    try std.testing.expectEqual(@as(u32, 1), filtered[0].index);
    try std.testing.expectEqual(@as(u32, 0), filtered[1].index);
}

test "selectSlowest ranks top-N tests descending with deterministic tie-breaking" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const items = [_]WorkItem{
        .{ .index = 5, .name = "fast", .priority = 3 },
        .{ .index = 2, .name = "tied_early_index", .priority = 1 },
        .{ .index = 9, .name = "slowest", .priority = 0 },
        .{ .index = 7, .name = "tied_late_index", .priority = 2 },
        .{ .index = 1, .name = "zero", .priority = 3 },
    };
    const durations = [_]u64{ 12, 400, 1240, 400, 0 };

    const none = try selectSlowest(alloc, &items, &durations, 0);
    try std.testing.expectEqual(@as(usize, 0), none.len);

    const top3 = try selectSlowest(alloc, &items, &durations, 3);
    try std.testing.expectEqual(@as(usize, 3), top3.len);
    try std.testing.expectEqual(@as(u64, 1240), top3[0].elapsed_ms);
    try std.testing.expectEqualStrings("slowest", top3[0].name);
    try std.testing.expectEqual(@as(u64, 400), top3[1].elapsed_ms);
    try std.testing.expectEqual(@as(u32, 2), top3[1].index);
    try std.testing.expectEqualStrings("tied_early_index", top3[1].name);
    try std.testing.expectEqual(@as(u64, 400), top3[2].elapsed_ms);
    try std.testing.expectEqual(@as(u32, 7), top3[2].index);
    try std.testing.expectEqualStrings("tied_late_index", top3[2].name);

    const all = try selectSlowest(alloc, &items, &durations, 50);
    try std.testing.expectEqual(@as(usize, items.len), all.len);
    try std.testing.expectEqual(@as(u64, 12), all[3].elapsed_ms);
    try std.testing.expectEqual(@as(u64, 0), all[4].elapsed_ms);

    const empty = try selectSlowest(alloc, &.{}, &.{}, 5);
    try std.testing.expectEqual(@as(usize, 0), empty.len);
}
