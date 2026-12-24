//! `zig build perf-history`: measures one fixed loopback transfer and an idle
//! daemon with many torrents, adds the results to a history outside of git, and
//! compares them with earlier results of the same machine.
//!
//! Every number is measured several times. A change counts as a regression only
//! if every new value is worse than every earlier one and the medians differ by
//! more than `threshold`: a single slow run proves nothing.

const std = @import("std");
const Shell = @import("shell.zig");
const harness = @import("harness.zig");
const Fixture = @import("fixture.zig");
const Node = @import("Node.zig");
const fs = @import("fs_compat");
const thread = @import("thread_compat");

/// Change this when the workload changes. Results of other workloads are kept,
/// but not compared.
const workload = "256 MiB in 1 MiB pieces, TCP, plain, in memory, v1";
const payload_bytes = 256 * mib;
const payload_gb = @as(f64, payload_bytes) / 1e9;
const piece_length = 1 * mib;
const mib = 1024 * 1024;
const idle_torrents = 500;

/// The least change of the median that is worth a warning.
const threshold = 0.05;
/// How many earlier measurements the new one is compared with. Several, because
/// a machine is a little faster on one day than on the next.
const baseline_count = 3;

const Metric = struct {
    id: []const u8,
    title: []const u8,
    unit: []const u8,
    higher_is_better: bool = false,
};

const metrics = [_]Metric{
    .{ .id = "throughput", .title = "Throughput of one transfer", .unit = "MiB/s", .higher_is_better = true },
    .{ .id = "cpu_seed", .title = "CPU time of the seeder", .unit = "s/GB" },
    .{ .id = "cpu_leech", .title = "CPU time of the leecher", .unit = "s/GB" },
    .{ .id = "memory_seed", .title = "Peak memory of the seeder", .unit = "MiB" },
    .{ .id = "memory_leech", .title = "Peak memory of the leecher", .unit = "MiB" },
    // Kept apart from the counts of perf: strace also sees the start of the daemon,
    // and slows it. On one build the two differed by 0 to 3 %.
    .{ .id = "syscalls_seed", .title = "System calls of the seeder, under strace", .unit = "calls/MB" },
    .{ .id = "syscalls_leech", .title = "System calls of the leecher, under strace", .unit = "calls/MB" },
    .{ .id = "perf_syscalls_seed", .title = "System calls of the seeder", .unit = "calls/MB" },
    .{ .id = "perf_syscalls_leech", .title = "System calls of the leecher", .unit = "calls/MB" },
    .{ .id = "idle_cpu", .title = std.fmt.comptimePrint("CPU of an idle daemon with {d} torrents", .{idle_torrents}), .unit = "% of a core" },
    .{ .id = "idle_memory", .title = std.fmt.comptimePrint("Memory of an idle daemon with {d} torrents", .{idle_torrents}), .unit = "MiB" },
    .{ .id = "binary_size", .title = "Size of the daemon", .unit = "MiB" },
};

const usage_text =
    \\usage: zig build perf-history [-- options]
    \\  --runs N     transfers to measure (default 7)
    \\  --report     only write the page and compare the last measurement
    \\  --discard    measure and compare, but do not add to the history
    \\  --strace     count system calls with strace too, not only if perf may not
    \\
;

pub fn run(shell: *Shell, args: []const []const u8) !void {
    var runs: usize = 7;
    var only_report = false;
    var discard = false;
    var with_strace = false;
    var zig_exe: []const u8 = "zig";
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const has_value = i + 1 < args.len;
        if (std.mem.eql(u8, args[i], "--runs") and has_value) {
            i += 1;
            runs = try std.fmt.parseInt(usize, args[i], 10);
        } else if (std.mem.eql(u8, args[i], "--zig-exe") and has_value) {
            i += 1;
            zig_exe = args[i];
        } else if (std.mem.eql(u8, args[i], "--report")) {
            only_report = true;
        } else if (std.mem.eql(u8, args[i], "--discard")) {
            discard = true;
        } else if (std.mem.eql(u8, args[i], "--strace")) {
            with_strace = true;
        } else {
            std.debug.print("unknown argument: {s}\n{s}", .{ args[i], usage_text });
            return error.InvalidArgument;
        }
    }
    // Two values are the least that show a spread.
    if (runs < 2) return error.InvalidArgument;

    const dir = try historyDir(shell);
    try shell.makePath(dir);
    const file = try shell.path(&.{ dir, "history.tsv" });
    const arena = shell.arena.allocator();
    var history: std.ArrayList(Row) = .empty;
    const text = fs.cwd().readFileAlloc(arena, file, 64 * mib) catch |err| switch (err) {
        error.FileNotFound => "",
        else => return err,
    };
    try parseHistory(arena, text, &history);
    if (!only_report) {
        const old = history.items.len;
        try measure(shell, zig_exe, runs, with_strace, &history);
        if (!discard) {
            var lines: std.ArrayList(u8) = .empty;
            for (history.items[old..]) |row| try lines.appendSlice(arena, try formatRow(arena, row));
            if (!shell.fileExists(file)) try shell.writeFile(file, "");
            try shell.appendFile(file, lines.items);
        }
    }
    if (history.items.len == 0) {
        std.debug.print("no measurements in {s}\n", .{file});
        return;
    }
    const regressions = try compareLast(arena, history.items);
    const page = try shell.path(&.{ dir, "history.html" });
    if (!discard) try shell.writeFile(page, try renderPage(arena, history.items));
    std.debug.print("history: {s}\npage: {s}\n", .{ file, page });
    if (regressions > 0) return error.PerformanceRegression;
}

/// Outside the repository, so that every checkout adds to the same history and
/// no `git clean` deletes it.
fn historyDir(shell: *Shell) ![]const u8 {
    if (shell.envOpt("VARUNA_PERF_DIR")) |dir| return try shell.absPath(dir);
    if (shell.envOpt("XDG_DATA_HOME")) |data| if (data.len > 0) return try shell.path(&.{ data, "varuna-perf" });
    return try shell.path(&.{ shell.envOpt("HOME") orelse return error.NoHome, ".local/share/varuna-perf" });
}

// ── The history ───────────────────────────────────────────

/// One metric of one measurement, and one line of the file.
const Row = struct {
    /// Seconds since 1970. The rows of one measurement share it.
    time: i64,
    machine: []const u8,
    workload: []const u8,
    commit: []const u8,
    subject: []const u8,
    /// Processes that wanted a core per core, before the start.
    load: f64,
    metric: []const u8,
    values: []const f64,
};

fn formatRow(arena: std.mem.Allocator, row: Row) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.print(arena, "{d}\t{s}\t{s}\t{s}\t{s}\t{d:.2}\t{s}\t", .{ row.time, row.machine, row.workload, row.commit, row.subject, row.load, row.metric });
    for (row.values, 0..) |value, i| try out.print(arena, "{s}{d:.4}", .{ if (i == 0) "" else " ", value });
    try out.append(arena, '\n');
    return out.items;
}

fn parseHistory(arena: std.mem.Allocator, text: []const u8, rows: *std.ArrayList(Row)) !void {
    var lines = std.mem.tokenizeScalar(u8, text, '\n');
    while (lines.next()) |line| {
        var fields: [8][]const u8 = undefined;
        var it = std.mem.splitScalar(u8, line, '\t');
        for (&fields) |*field| field.* = it.next() orelse return error.BadHistoryLine;
        var values: std.ArrayList(f64) = .empty;
        var numbers = std.mem.tokenizeScalar(u8, fields[7], ' ');
        while (numbers.next()) |number| try values.append(arena, try std.fmt.parseFloat(f64, number));
        if (values.items.len == 0) return error.BadHistoryLine;
        try rows.append(arena, .{
            .time = try std.fmt.parseInt(i64, fields[0], 10),
            .machine = fields[1],
            .workload = fields[2],
            .commit = fields[3],
            .subject = fields[4],
            .load = try std.fmt.parseFloat(f64, fields[5]),
            .metric = fields[6],
            .values = values.items,
        });
    }
}

const Verdict = enum { first, same, better, worse };

/// `before` holds the values of earlier measurements, at least one if any.
fn judge(metric: Metric, before: []const f64, now: []const f64) Verdict {
    if (before.len == 0) return .first;
    const old = Spread.of(before);
    const new = Spread.of(now);
    if (@abs(new.median - old.median) <= threshold * @abs(old.median)) return .same;
    if (new.min > old.max) return if (metric.higher_is_better) .better else .worse;
    if (new.max < old.min) return if (metric.higher_is_better) .worse else .better;
    return .same;
}

const Spread = struct {
    min: f64,
    median: f64,
    max: f64,

    fn of(values: []const f64) Spread {
        var buf: [1024]f64 = undefined;
        const sorted = buf[0..@min(values.len, buf.len)];
        @memcpy(sorted, values[0..sorted.len]);
        std.mem.sort(f64, sorted, {}, std.sort.asc(f64));
        const half = sorted.len / 2;
        return .{
            .min = sorted[0],
            .median = if (sorted.len % 2 == 1) sorted[half] else (sorted[half - 1] + sorted[half]) / 2,
            .max = sorted[sorted.len - 1],
        };
    }
};

/// Values of the last few measurements before `row`, on the same machine and
/// with the same workload.
fn baselineOf(arena: std.mem.Allocator, rows: []const Row, row: Row) ![]const f64 {
    var values: std.ArrayList(f64) = .empty;
    var found: usize = 0;
    var i = rows.len;
    while (i > 0 and found < baseline_count) {
        i -= 1;
        const other = rows[i];
        if (other.time >= row.time or !std.mem.eql(u8, other.metric, row.metric)) continue;
        if (!std.mem.eql(u8, other.machine, row.machine) or !std.mem.eql(u8, other.workload, row.workload)) continue;
        try values.appendSlice(arena, other.values);
        found += 1;
    }
    return values.items;
}

fn metricNamed(id: []const u8) ?Metric {
    for (metrics) |metric| if (std.mem.eql(u8, metric.id, id)) return metric;
    return null;
}

/// Prints the last measurement and returns how many metrics became worse.
fn compareLast(arena: std.mem.Allocator, rows: []const Row) !usize {
    const last = rows[rows.len - 1];
    std.debug.print("\n{s} on {s}, load {d:.2}\n", .{ last.commit, last.machine, last.load });
    std.debug.print("  {s:<46} {s:>10} {s:>21}  {s:>10}\n", .{ "", "median", "lowest to highest", "before" });
    var worse: usize = 0;
    for (rows) |row| {
        if (row.time != last.time) continue;
        const metric = metricNamed(row.metric) orelse continue;
        const before = try baselineOf(arena, rows, row);
        const now: Spread = .of(row.values);
        const verdict = judge(metric, before, row.values);
        if (verdict == .worse) worse += 1;
        std.debug.print("  {s:<46} {d:>10.2} {d:>10.2} {d:>10.2}  ", .{ metric.title, now.median, now.min, now.max });
        if (before.len > 0) std.debug.print("{d:>10.2}", .{Spread.of(before).median}) else std.debug.print("{s:>10}", .{"-"});
        std.debug.print("  {s}{s}\n", .{ metric.unit, switch (verdict) {
            .first, .same => "",
            .better => "  better",
            .worse => "  WORSE",
        } });
    }
    if (last.load > 0.25) std.debug.print("  The machine was busy, so take throughput with care.\n", .{});
    return worse;
}

/// The page holds its data and its script, so that it opens from a file.
fn renderPage(arena: std.mem.Allocator, rows: []const Row) ![]const u8 {
    const Point = struct {
        time: i64,
        machine: []const u8,
        commit: []const u8,
        subject: []const u8,
        load: f64,
        metric: []const u8,
        min: f64,
        median: f64,
        max: f64,
        count: usize,
        verdict: []const u8,
    };
    var points: std.ArrayList(Point) = .empty;
    for (rows) |row| {
        const metric = metricNamed(row.metric) orelse continue;
        const spread: Spread = .of(row.values);
        try points.append(arena, .{
            .time = row.time,
            .machine = try std.fmt.allocPrint(arena, "{s}, {s}", .{ row.machine, row.workload }),
            .commit = row.commit,
            .subject = row.subject,
            .load = row.load,
            .metric = row.metric,
            .min = spread.min,
            .median = spread.median,
            .max = spread.max,
            .count = row.values.len,
            .verdict = @tagName(judge(metric, try baselineOf(arena, rows, row), row.values)),
        });
    }
    const json = try std.fmt.allocPrint(arena, "{f}", .{std.json.fmt(.{ .metrics = &metrics, .points = points.items }, .{})});
    // A commit subject must not end the script element.
    const safe = try std.mem.replaceOwned(u8, arena, json, "<", "\\u003c");
    const template = @embedFile("perf_history.html");
    const mark = "/*DATA*/null";
    const at = std.mem.indexOf(u8, template, mark).?;
    return try std.mem.concat(arena, u8, &.{ template[0..at], safe, template[at + mark.len ..] });
}

test "only a change beyond the noise is a regression" {
    const throughput = metricNamed("throughput").?;
    const memory = metricNamed("memory_seed").?;
    const before = [_]f64{ 100, 104, 96, 102, 98 };
    try std.testing.expectEqual(.first, judge(throughput, &.{}, &before));
    try std.testing.expectEqual(.same, judge(throughput, &before, &.{ 99, 101, 95 }));
    // Slower on average, but one run was as fast as before.
    try std.testing.expectEqual(.same, judge(throughput, &before, &.{ 80, 85, 97 }));
    try std.testing.expectEqual(.worse, judge(throughput, &before, &.{ 80, 85, 90 }));
    try std.testing.expectEqual(.better, judge(throughput, &before, &.{ 120, 125, 130 }));
    try std.testing.expectEqual(.worse, judge(memory, &before, &.{ 120, 125, 130 }));
    // Without any noise, a tiny change is still not worth a warning.
    try std.testing.expectEqual(.same, judge(memory, &.{ 100, 100 }, &.{ 101, 101 }));
}

test "the history survives a round trip and compares like with like" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var text: std.ArrayList(u8) = .empty;
    for ([_]struct { i64, []const u8, []const u8, f64 }{
        .{ 1, "a", "w", 10 }, .{ 2, "a", "w", 20 }, .{ 3, "b", "w", 30 }, .{ 4, "a", "old", 40 },
        .{ 5, "a", "w", 50 }, .{ 6, "a", "w", 60 }, .{ 7, "a", "w", 70 },
    }) |r| try text.appendSlice(arena, try formatRow(arena, .{
        .time = r[0],
        .machine = r[1],
        .workload = r[2],
        .commit = "abc",
        .subject = "a </script> subject",
        .load = 0,
        .metric = "throughput",
        .values = &.{ r[3], r[3] + 1 },
    }));
    var rows: std.ArrayList(Row) = .empty;
    try parseHistory(arena, text.items, &rows);
    try std.testing.expectEqual(7, rows.items.len);
    try std.testing.expectEqualSlices(f64, &.{ 60, 61, 50, 51, 20, 21 }, try baselineOf(arena, rows.items, rows.items[6]));
    const page = try renderPage(arena, rows.items);
    try std.testing.expectEqual(1, std.mem.count(u8, page, "</script>"));
    try std.testing.expectError(error.BadHistoryLine, parseHistory(arena, "1\ta\n", &rows));
}

// ── The measurement ───────────────────────────────────────

const Samples = std.EnumArray(MetricId, std.ArrayList(f64));
const MetricId = blk: {
    var names: [metrics.len][]const u8 = undefined;
    for (metrics, &names) |metric, *name| name.* = metric.id;
    break :blk @Enum(u8, .exhaustive, &names, &std.simd.iota(u8, metrics.len));
};

fn measure(shell: *Shell, zig_exe: []const u8, runs: usize, with_strace: bool, history: *std.ArrayList(Row)) !void {
    const arena = shell.arena.allocator();
    const prefix = try shell.path(&.{ shell.root, "perf/output/release" });
    std.debug.print("building the release version\n", .{});
    try shell.exec(&.{ zig_exe, "build", "install", "-Doptimize=ReleaseFast", "--prefix", prefix }, .{});
    const program = try shell.path(&.{ prefix, "bin/varuna" });
    try shell.env.put("VARUNA_PROGRAM", program);
    const load = try loadPerCore(shell);

    var samples: Samples = .initFill(.empty);
    const dir = try memoryDir(shell);
    defer shell.removeTree(dir);
    const payload = try shell.path(&.{ dir, "source" });
    try shell.makePath(payload);
    try harness.writeRandomFile(try shell.path(&.{ payload, "payload.bin" }), payload_bytes, 1);
    const torrent = try shell.path(&.{ dir, "payload.torrent" });
    try harness.createTorrent(shell, try shell.path(&.{ payload, "payload.bin" }), torrent, "http://127.0.0.1:1/announce", null, piece_length);
    const fixture: Fixture = .{ .root = payload, .torrent = torrent, .info_hash = try harness.torrentInfoHash(shell, torrent) };

    // The first run fills the caches of the kernel and is not counted.
    for (0..runs + 1) |i| {
        const result = try transfer(shell, dir, fixture, .none);
        std.debug.print("run {d}: {d:.0} MiB/s\n", .{ i, result.throughput });
        if (i == 0) continue;
        try samples.getPtr(.throughput).append(arena, result.throughput);
        try samples.getPtr(.cpu_seed).append(arena, result.seeder.cpu_seconds / payload_gb);
        try samples.getPtr(.cpu_leech).append(arena, result.leecher.cpu_seconds / payload_gb);
        try samples.getPtr(.memory_seed).append(arena, result.seeder.peak_mib);
        try samples.getPtr(.memory_leech).append(arena, result.leecher.peak_mib);
    }
    // Runs of their own, since strace makes every call slower.
    const with_perf = try perfCanCount(shell);
    if (!with_perf) std.debug.print("perf may not count system calls here, see perf/README.md\n", .{});
    const blocks = payload_bytes / (16 * 1024);
    if (with_perf) for (0..3) |_| {
        const result = try transfer(shell, dir, fixture, .perf);
        for ([_][]const u8{ "seeder", "leecher" }, [_]Usage{ result.seeder, result.leecher }) |name, usage| {
            std.debug.print("the {s}, for each block of 16 KiB: {d:.2} calls, {d:.2} of them io_uring_enter; {d:.2} receives\n", .{
                name, usage.syscalls / blocks, usage.enters / blocks, usage.receives / blocks,
            });
        }
        try samples.getPtr(.perf_syscalls_seed).append(arena, result.seeder.syscalls / (1000 * payload_gb));
        try samples.getPtr(.perf_syscalls_leech).append(arena, result.leecher.syscalls / (1000 * payload_gb));
    };
    if (!with_perf or with_strace) {
        if (try harness.findExecutable(shell, "strace") == null) {
            std.debug.print("strace is missing, so it does not count system calls\n", .{});
        } else for (0..3) |i| {
            const result = try transfer(shell, dir, fixture, .strace);
            if (i == 0) for ([_][]const u8{ "seeder", "leecher" }, [_]Usage{ result.seeder, result.leecher }) |name, usage| {
                std.debug.print("system calls of the {s} for each block of 16 KiB:", .{name});
                for (try callsByName(arena, usage.calls_table)) |call| {
                    const per_block = call.count / blocks;
                    if (per_block >= 0.01) std.debug.print(" {s} {d:.2}", .{ call.name, per_block });
                }
                std.debug.print("\n", .{});
            };
            try samples.getPtr(.syscalls_seed).append(arena, result.seeder.syscalls / (1000 * payload_gb));
            try samples.getPtr(.syscalls_leech).append(arena, result.leecher.syscalls / (1000 * payload_gb));
        }
    }
    try measureIdle(shell, dir, &samples);
    const size = try fs.cwd().statFile(program);
    try samples.getPtr(.binary_size).append(arena, @as(f64, @floatFromInt(size.size)) / mib);
    try shell.checkFaults();

    const time = std.Io.Timestamp.now(shell.io, .real).toSeconds();
    const machine = try machineName(shell);
    const commit = try describeCommit(shell);
    for (metrics) |metric| {
        const values = samples.get(std.meta.stringToEnum(MetricId, metric.id).?).items;
        if (values.len == 0) continue;
        try history.append(arena, .{
            .time = time,
            .machine = machine,
            .workload = workload,
            .commit = commit.name,
            .subject = commit.subject,
            .load = load,
            .metric = metric.id,
            .values = values,
        });
    }
}

/// A directory in memory. The speed of a disk that other programs use changes far
/// more from run to run than the code of the daemon.
fn memoryDir(shell: *Shell) ![]const u8 {
    const dir = try shell.fmt("/dev/shm/varuna-perf-{d}", .{std.os.linux.getpid()});
    try shell.makePath(dir);
    return dir;
}

const Usage = struct { cpu_seconds: f64 = 0, peak_mib: f64 = 0, syscalls: f64 = 0, enters: f64 = 0, receives: f64 = 0, calls_table: []const u8 = "" };
const Transfer = struct { throughput: f64, seeder: Usage, leecher: Usage };

/// What counts the system calls of both daemons, until they have stopped: strace
/// from their first call on, perf from when their API answers.
const Counter = enum { none, strace, perf };

/// Moves the payload from one fresh daemon to another.
fn transfer(shell: *Shell, parent: []const u8, fixture: Fixture, counter: Counter) !Transfer {
    const dir = try shell.path(&.{ parent, "run" });
    defer shell.removeTree(dir);
    const quiet: Node.Options = .{ .transport = "tcp_only", .encryption = "disabled", .disable_trackers = true };
    var nodes: [2]Node = undefined;
    for (&nodes, [_][]const u8{ "seeder", "leecher" }, [_][]const u8{ "127.0.0.51", "127.0.0.52" }) |*node, name, address| {
        var options = quiet;
        options.bind_address = address;
        node.* = try .create(shell, dir, name, fixture, options);
        if (counter == .strace) node.prefix = try shell.arena.allocator().dupe([]const u8, &.{
            "strace", "-D", "-f", "-c", "-o", try countPath(shell, node),
        });
    }
    defer for (&nodes) |*node| node.stop();
    const seeder = &nodes[0];
    const leecher = &nodes[1];
    // The seeder uses the payload in place.
    seeder.data_dir = fixture.root;
    seeder.config.data_dir = fixture.root;
    var perfs: [2]Shell.ManagedProcess = undefined;
    var attached: usize = 0;
    defer for (perfs[0..attached]) |*perf| perf.stop();
    try seeder.start();
    if (counter == .perf) {
        perfs[0] = try attachPerf(shell, seeder);
        attached = 1;
    }
    try seeder.addAndCheck(fixture, 1);
    try leecher.start();
    if (counter == .perf) {
        perfs[1] = try attachPerf(shell, leecher);
        attached = 2;
    }
    try leecher.add(fixture);
    try leecher.waitUntilActive();

    const before = [2]f64{ try cpuSeconds(shell, seeder), try cpuSeconds(shell, leecher) };
    const begin = Shell.nowSeconds();
    try leecher.connectTo(seeder);
    while (try leecher.progress() < 1) {
        if (Shell.nowSeconds() - begin > 300) return error.Timeout;
        thread.sleep(5 * std.time.ns_per_ms);
    }
    const seconds = Shell.nowSeconds() - begin;
    var usage: [2]Usage = undefined;
    for (&usage, &nodes, before) |*u, *node, cpu| u.* = .{
        .cpu_seconds = try cpuSeconds(shell, node) - cpu,
        .peak_mib = try statusMib(shell, node, "VmHWM:"),
    };
    try shell.exec(&.{ "cmp", try shell.path(&.{ fixture.root, "payload.bin" }), try shell.path(&.{ leecher.data_dir, "payload.bin" }) }, .{});
    for (&nodes, &usage, &perfs) |*node, *u, *perf| {
        node.stop();
        switch (counter) {
            .none => {},
            .strace => {
                u.calls_table = try callsTable(shell, node);
                for (try callsByName(shell.arena.allocator(), u.calls_table)) |call| u.syscalls += call.count;
            },
            .perf => {
                // perf ends with the daemon, and then writes its count.
                const term = try perf.wait();
                if (term != .exited or term.exited != 0) return error.PerfFailed;
                const text = try fs.cwd().readFileAlloc(shell.arena.allocator(), try countPath(shell, node), mib);
                u.syscalls = try parsePerfCount(text, all_calls);
                u.enters = try parsePerfCount(text, ring_enters);
                u.receives = try parsePerfCount(text, ring_submits);
            },
        }
    }
    return .{ .throughput = @as(f64, payload_bytes / mib) / seconds, .seeder = usage[0], .leecher = usage[1] };
}

fn countPath(shell: *Shell, node: *const Node) ![]const u8 {
    return try shell.path(&.{ node.dir, "calls.txt" });
}

const all_calls = "raw_syscalls:sys_enter";
const ring_enters = "syscalls:sys_enter_io_uring_enter";
const ring_submits = "io_uring:io_uring_submit_req";
const receives_only = std.fmt.comptimePrint("opcode=={d}", .{@backingInt(std.os.linux.IORING_OP.RECV)});
const perf_events = [_][]const u8{ "-e", all_calls, "-e", ring_enters, "-e", ring_submits, "--filter", receives_only };
const perf_event_count = 3;

/// Whether this user may read the trace events of the kernel. Most may not.
fn perfCanCount(shell: *Shell) !bool {
    if (try harness.findExecutable(shell, "perf") == null) return false;
    const result = shell.execCapture(&(.{ "perf", "stat", "-x," } ++ perf_events ++ .{"true"}), .{ .quiet = true }) catch |err| switch (err) {
        error.CommandFailed => return false,
        else => return err,
    };
    result.deinit(shell.allocator);
    return true;
}

/// Counts the calls of a running daemon until it ends. perf cannot start the
/// daemon itself: SIGTERM would then end perf before it writes the count.
fn attachPerf(shell: *Shell, node: *const Node) !Shell.ManagedProcess {
    const pid = node.process.?.child.id.?;
    var perf = try shell.spawnLogged(&(.{ "perf", "stat", "-x," } ++ perf_events ++ .{ "-o", try countPath(shell, node), "-p", try shell.fmt("{d}", .{pid}) }), .{
        .stdout_log = try shell.path(&.{ node.dir, "perf.stdout.log" }),
        .stderr_log = try shell.path(&.{ node.dir, "perf.stderr.log" }),
    });
    errdefer perf.stop();
    // It opens each event for each thread, and the threads of a daemon that has
    // started stay the same.
    const deadline = Shell.nowSeconds() + 20;
    while (Shell.nowSeconds() < deadline) : (thread.sleep(10 * std.time.ns_per_ms)) {
        if (perf.hasExited()) break;
        const threads = try countEntries(try shell.fmt("/proc/{d}/task", .{pid}), null);
        if (try countEntries(try shell.fmt("/proc/{d}/fd", .{perf.child.id.?}), "perf_event") >= threads * perf_event_count) return perf;
    }
    perf.printLogs();
    return error.PerfDidNotAttach;
}

/// Counts the entries of a directory, or only the links to a target with `target`
/// in its name.
fn countEntries(path: []const u8, target: ?[]const u8) !usize {
    var dir = try fs.cwd().openDir(path, .{ .iterate = true });
    defer dir.close();
    var entries = dir.iterate();
    var count: usize = 0;
    while (try entries.next()) |entry| {
        if (target) |wanted| {
            var buffer: [std.fs.max_path_bytes]u8 = undefined;
            // The file may have been closed since.
            const link = dir.readLink(entry.name, &buffer) catch continue;
            if (std.mem.indexOf(u8, link, wanted) == null) continue;
        }
        count += 1;
    }
    return count;
}

/// Reads the output of `perf stat -x,`: `29258,,raw_syscalls:sys_enter,3012345,100.00,,`.
fn parsePerfCount(text: []const u8, event: []const u8) !f64 {
    var lines = std.mem.tokenizeScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (std.mem.indexOf(u8, line, event) == null) continue;
        var fields = std.mem.splitScalar(u8, line, ',');
        // `<not counted>` is not a number.
        return std.fmt.parseFloat(f64, fields.first()) catch error.BadPerfCount;
    }
    return error.BadPerfCount;
}

test "a count of perf is read, and a missing one is an error" {
    try std.testing.expectEqual(29258, try parsePerfCount("# started on Wed\n\n29258,,raw_syscalls:sys_enter,3,100.00,,\n", all_calls));
    try std.testing.expectError(error.BadPerfCount, parsePerfCount("<not counted>,,raw_syscalls:sys_enter,0,100.00,,\n", all_calls));
    try std.testing.expectError(error.BadPerfCount, parsePerfCount("# started on Wed\n", all_calls));
}

/// What `strace -c` writes after the daemon has ended.
fn callsTable(shell: *Shell, node: *const Node) ![]const u8 {
    const deadline = Shell.nowSeconds() + 10;
    while (Shell.nowSeconds() < deadline) : (thread.sleep(50 * std.time.ns_per_ms)) {
        const text = try fs.cwd().readFileAlloc(shell.arena.allocator(), try countPath(shell, node), mib);
        if (std.mem.endsWith(u8, text, " total\n")) return text;
    }
    return error.NoStraceTable;
}

const CallCount = struct { name: []const u8, count: f64 };

/// Reads lines such as `99.10 1.234567 12 98765 123 read`, where the number of
/// errors is left out if there were none. The most frequent call is the first.
fn callsByName(arena: std.mem.Allocator, table: []const u8) ![]CallCount {
    var calls: std.ArrayList(CallCount) = .empty;
    var lines = std.mem.splitScalar(u8, table, '\n');
    while (lines.next()) |line| {
        var words = std.mem.tokenizeScalar(u8, line, ' ');
        _ = std.fmt.parseFloat(f64, words.next() orelse continue) catch continue;
        for (0..2) |_| _ = words.next();
        const count = try std.fmt.parseFloat(f64, words.next() orelse return error.BadStraceTable);
        var name: []const u8 = "";
        while (words.next()) |word| name = word;
        if (std.mem.eql(u8, name, "total")) break;
        try calls.append(arena, .{ .name = name, .count = count });
    }
    std.mem.sort(CallCount, calls.items, {}, struct {
        fn more(_: void, a: CallCount, b: CallCount) bool {
            return a.count > b.count;
        }
    }.more);
    return calls.items;
}

test "reads the table of strace" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const calls = try callsByName(arena.allocator(),
        \\% time     seconds  usecs/call     calls    errors syscall
        \\------ ----------- ----------- --------- --------- ----------------
        \\ 90.00    1.234567          12         7           munmap
        \\ 10.00    0.100000           1        98        90 read
        \\------ ----------- ----------- --------- --------- ----------------
        \\100.00    1.334567          12       105        90 total
        \\
    );
    try std.testing.expectEqual(2, calls.len);
    try std.testing.expectEqualStrings("read", calls[0].name);
    try std.testing.expectEqual(98, calls[0].count);
    try std.testing.expectEqualStrings("munmap", calls[1].name);
}

/// A daemon that seeds many torrents to nobody should do next to nothing.
fn measureIdle(shell: *Shell, parent: []const u8, samples: *Samples) !void {
    const arena = shell.arena.allocator();
    const dir = try shell.path(&.{ parent, "idle" });
    const source = try shell.path(&.{ dir, "source" });
    try shell.makePath(source);
    const unused: Fixture = .{ .root = source, .torrent = "", .info_hash = "" };
    var node: Node = try .create(shell, dir, "node", unused, .{ .transport = "tcp_only", .bind_address = "127.0.0.53", .disable_trackers = true });
    defer node.stop();
    try node.start();
    for (0..idle_torrents) |i| {
        // One process less for each torrent than with varuna-tools.
        var data: [16 * 1024]u8 = undefined;
        var random: std.Random.DefaultPrng = .init(i);
        random.fill(&data);
        var digest: [20]u8 = undefined;
        std.crypto.hash.Sha1.hash(&data, &digest, .{});
        const name = try shell.fmt("file{d}.bin", .{i});
        try shell.writeFile(try shell.path(&.{ node.data_dir, name }), &data);
        const torrent = try shell.path(&.{ source, try shell.fmt("{d}.torrent", .{i}) });
        try shell.writeFile(torrent, try shell.fmt("d8:announce27:http://127.0.0.1:1/announce4:infod6:lengthi{d}e4:name{d}:{s}12:piece lengthi{d}e6:pieces20:{s}ee", .{
            data.len, name.len, name, data.len, &digest,
        }));
        try node.add(.{ .root = source, .torrent = torrent, .info_hash = "" });
    }
    try node.post("/api/v2/torrents/recheck", "hashes=all");
    const deadline = Shell.nowSeconds() + 120;
    while (true) : (thread.sleep(200 * std.time.ns_per_ms)) {
        const list = try harness.apiTorrentSnapshots(shell, node.config.ports.api, node.sid);
        defer harness.freeSnapshots(shell.allocator, list);
        var done: usize = 0;
        for (list) |torrent| if (torrent.progress >= 1) {
            done += 1;
        };
        if (done == idle_torrents) break;
        if (Shell.nowSeconds() > deadline) {
            std.debug.print("only {d} of {d} torrents seed\n", .{ done, idle_torrents });
            return error.Timeout;
        }
    }
    // Let the work of the start end.
    thread.sleep(10 * std.time.ns_per_s);
    for (0..5) |_| {
        // The daemon saves its state every five seconds.
        const window = 10;
        const before = try cpuSeconds(shell, &node);
        const begin = Shell.nowSeconds();
        thread.sleep(window * std.time.ns_per_s);
        const used = try cpuSeconds(shell, &node) - before;
        try samples.getPtr(.idle_cpu).append(arena, 100 * used / (Shell.nowSeconds() - begin));
        try samples.getPtr(.idle_memory).append(arena, try statusMib(shell, &node, "VmRSS:"));
    }
}

fn procFile(shell: *Shell, node: *const Node, name: []const u8) ![]const u8 {
    const path = try shell.fmt("/proc/{d}/{s}", .{ node.process.?.child.id.?, name });
    var file = try fs.cwd().openFile(path, .{});
    defer file.close();
    const buf = try shell.arena.allocator().alloc(u8, 16 * 1024);
    return buf[0..try file.readAll(buf)];
}

/// User and system time of all threads.
pub fn cpuSeconds(shell: *Shell, node: *const Node) !f64 {
    const text = try procFile(shell, node, "stat");
    // The name of the program may hold spaces, so count from its end.
    var words = std.mem.tokenizeScalar(u8, text[(std.mem.lastIndexOfScalar(u8, text, ')') orelse return error.BadProcStat) + 1 ..], ' ');
    for (0..11) |_| _ = words.next();
    const user = try std.fmt.parseInt(u64, words.next() orelse return error.BadProcStat, 10);
    const system = try std.fmt.parseInt(u64, words.next() orelse return error.BadProcStat, 10);
    // Linux reports in hundredths of a second on every architecture.
    return @as(f64, @floatFromInt(user + system)) / 100;
}

pub fn statusMib(shell: *Shell, node: *const Node, key: []const u8) !f64 {
    const text = try procFile(shell, node, "status");
    const begin = (std.mem.indexOf(u8, text, key) orelse return error.BadProcStatus) + key.len;
    var words = std.mem.tokenizeAny(u8, text[begin..], " \t");
    return try std.fmt.parseFloat(f64, words.next() orelse return error.BadProcStatus) / 1024;
}

fn loadPerCore(shell: *Shell) !f64 {
    var file = try fs.cwd().openFile("/proc/loadavg", .{});
    defer file.close();
    const buf = try shell.arena.allocator().alloc(u8, 256);
    var words = std.mem.tokenizeScalar(u8, buf[0..try file.readAll(buf)], ' ');
    return try std.fmt.parseFloat(f64, words.next().?) / @as(f64, @floatFromInt(try std.Thread.getCpuCount()));
}

/// The processor and the kernel, without the name of the host.
fn machineName(shell: *Shell) ![]const u8 {
    var file = try fs.cwd().openFile("/proc/cpuinfo", .{});
    defer file.close();
    const buf = try shell.arena.allocator().alloc(u8, 64 * 1024);
    const text = buf[0..try file.readAll(buf)];
    const model = for ([_][]const u8{ "model name\t: ", "CPU part\t: " }) |key| {
        const begin = (std.mem.indexOf(u8, text, key) orelse continue) + key.len;
        break text[begin..std.mem.indexOfScalarPos(u8, text, begin, '\n').?];
    } else "unknown processor";
    return try shell.fmt("{t} {s}, {d} cores", .{ @import("builtin").cpu.arch, std.mem.trim(u8, model, " "), try std.Thread.getCpuCount() });
}

fn describeCommit(shell: *Shell) !struct { name: []const u8, subject: []const u8 } {
    const log = try shell.execCapture(&.{ "git", "log", "-1", "--format=%h\t%s" }, .{});
    defer log.deinit(shell.allocator);
    var fields = std.mem.splitScalar(u8, std.mem.trim(u8, log.stdout, "\n"), '\t');
    const hash = fields.next().?;
    const subject = try shell.fmt("{s}", .{fields.next() orelse ""});
    const status = try shell.execCapture(&.{ "git", "status", "--porcelain", "--untracked-files=no" }, .{});
    defer status.deinit(shell.allocator);
    return .{ .name = try shell.fmt("{s}{s}", .{ hash, if (status.stdout.len > 0) "+edits" else "" }), .subject = subject };
}
