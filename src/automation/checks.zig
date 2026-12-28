//! Runs independent checks as child processes, several at a time, and prints one
//! short summary. Each check writes to its own log.

const std = @import("std");
const printReport = @import("logging").report;
const builtin = @import("builtin");
const Shell = @import("shell.zig");
const fs = @import("fs_compat");
const sync = @import("sync_compat");

pub const Check = struct {
    name: []const u8,
    argv: []const []const u8,
    /// Runs before the others. They are skipped if it fails.
    needed: bool = false,
    /// Runs after the others, by itself, because its result depends on timing.
    alone: bool = false,
    /// Uses many CPU cores by itself (compiles, parallel test runners, formal provers).
    /// Bounded separately by `Options.max_cpu_heavy` so lightweight timer-waiting checks
    /// can fill remaining `jobs` slots without thrashing CPU or suffering HOL blocking.
    cpu_heavy: bool = false,
    /// Programs that must be on PATH. Without them the check is not run.
    programs: []const []const u8 = &.{},
    /// Nix devShell name suggested when a required program is absent.
    shell_hint: []const u8 = "performance-tools",
    /// Top-level `build.zig` step names explicitly covered by this check
    /// (checked by `verify -- --check-steps` instead of scanning arbitrary argv tokens).
    covers: []const []const u8 = &.{},
    /// Optional logical group tag (e.g. `core`, `types`, `e2e`, `formal`) for positive filtering.
    group: []const u8 = "",
};

/// A check that cannot do its work prints this at the start of a line.
pub const skipped_mark = "SKIPPED";

pub const Options = struct {
    log_dir: []const u8,
    jobs: usize,
    /// Maximum number of `cpu_heavy` checks allowed to run concurrently (`0` = equal to `jobs`).
    max_cpu_heavy: usize = 0,
    timeout_seconds: u32 = 600,
};

/// A check prints this at the start of a line for a bug that it expects.
pub const known_bug_mark = "KNOWN BUG";

/// A bug that makes a transfer fail today, and how it fails.
pub const KnownBug = struct {
    err: anyerror,
    reason: []const u8,
    /// The bug needs an unlucky moment, so that a pass says nothing. Use it only
    /// with a cause that is certain: nothing tells you when to remove the mark.
    sometimes: bool = false,
};

/// Decides about a transfer with a known bug. It must fail with the error of that
/// bug: another error is a new problem, and a pass means that the mark must go.
pub fn expectKnownBug(name: []const u8, bug: KnownBug, result: anyerror!void) !void {
    if (result) |_| {
        if (bug.sometimes) return printReport("{s} passed, although it has a bug that shows sometimes: {s}\n", .{ name, bug.reason });
        printReport("{s} passes now; remove its known_bug mark\n", .{name});
        return error.KnownBugIsFixed;
    } else |err| {
        if (err != bug.err) {
            printReport("{s} FAILED: {t}, but its known bug gives {t}\n", .{ name, err, bug.err });
            return err;
        }
        // `verify` would take the mark for a bug of the unit tests.
        if (!builtin.is_test) printReport("{s} in {s} ({t}): {s}\n", .{ known_bug_mark, name, err, bug.reason });
    }
}

test "a known bug must fail in its own way" {
    const bug: KnownBug = .{ .err = error.Stalled, .reason = "an example" };
    try expectKnownBug("example", bug, error.Stalled);
    try std.testing.expectError(error.Other, expectKnownBug("example", bug, error.Other));
    try std.testing.expectError(error.KnownBugIsFixed, expectKnownBug("example", bug, {}));
    try expectKnownBug("example", .{ .err = error.Stalled, .reason = "an example", .sometimes = true }, {});
}

const Outcome = struct {
    status: enum { passed, known_bug, failed, timed_out, skipped } = .failed,
    seconds: f64 = 0,
    missing: ?[]const u8 = null,
};

/// Fails if any check fails. A known bug does not count as a failure.
pub fn run(shell: *Shell, title: []const u8, checks: []const Check, options: Options) !void {
    try shell.makePath(options.log_dir);
    const outcomes = try shell.arena.allocator().alloc(Outcome, checks.len);
    @memset(outcomes, .{});
    const logs = try shell.arena.allocator().alloc([]const u8, checks.len);
    for (checks, logs) |check, *log| log.* = try shell.fmt("{s}/{s}.log", .{ options.log_dir, check.name });

    const begin = Shell.nowSeconds();
    // A build uses every core by itself.
    var may_go_on = true;
    for (checks, logs, outcomes) |check, log, *outcome| {
        if (!check.needed) continue;
        outcome.* = tryOne(shell, check, log, options.timeout_seconds);
        if (outcome.status != .passed) may_go_on = false;
    }
    var threads: [64]std.Thread = undefined;
    const jobs = @min(options.jobs, checks.len, threads.len);
    const max_cpu_heavy = if (options.max_cpu_heavy == 0)
        @max(1, jobs)
    else
        @max(1, @min(options.max_cpu_heavy, @max(1, jobs)));
    if (may_go_on) {
        if (jobs > 0) {
            var scheduler = try Scheduler.init(shell.arena.allocator(), checks, max_cpu_heavy);
            for (threads[0..jobs]) |*slot| {
                slot.* = try std.Thread.spawn(.{}, work, .{ shell, checks, logs, outcomes, &scheduler, options.timeout_seconds });
            }
            for (threads[0..jobs]) |slot| slot.join();
        }
        for (checks, logs, outcomes) |check, log, *outcome| {
            if (check.alone) outcome.* = tryOne(shell, check, log, options.timeout_seconds);
        }
    } else for (checks, outcomes) |check, *outcome| {
        if (!check.needed) outcome.status = .skipped;
    }

    var failed: usize = 0;
    var known: usize = 0;
    var skipped: usize = 0;
    printReport("\n{s}\n", .{title});
    for (checks, outcomes, logs) |check, outcome, log| {
        switch (outcome.status) {
            .passed => {},
            .known_bug => known += 1,
            .failed, .timed_out => failed += 1,
            .skipped => skipped += 1,
        }
        printReport("  {s:<9} {s:<34} {d:>6.1} s  {s}\n", .{ statusName(outcome.status), check.name, outcome.seconds, log });
        if (nestedKnownBugs(shell, log)) |counts| {
            printReport("            {s}\n", .{counts});
        } else printReasons(log, outcome.status);
        if (outcome.missing) |program| printReport("            needs {s}, which is not on PATH; use `nix develop .#{s}`\n", .{ program, check.shell_hint });
    }
    printReport("{s}: {d} passed, {d} failed, {d} with a known bug, {d} not run, in {d:.0} s\n", .{
        if (failed == 0) "OK" else "FAILED", checks.len - failed - known - skipped, failed, known, skipped, Shell.nowSeconds() - begin,
    });
    if (failed > 0) return error.ChecksFailed;
}

fn statusName(status: @FieldType(Outcome, "status")) []const u8 {
    return switch (status) {
        .passed => "pass",
        .known_bug => "known bug",
        .failed => "FAIL",
        .timed_out => "TIMEOUT",
        .skipped => "not run",
    };
}

/// Two-class concurrency scheduler: caps simultaneous `cpu_heavy` checks at
/// `max_cpu_heavy` while scanning past ineligible heavy checks so lightweight
/// checks never suffer head-of-line blocking.
const Scheduler = struct {
    checks: []const Check,
    claimed: []bool,
    max_cpu_heavy: usize,
    active_cpu_heavy: usize = 0,
    remaining: usize,
    mutex: sync.Mutex = .{},
    cond: sync.Condition = .{},

    fn init(arena: std.mem.Allocator, list: []const Check, max_cpu_heavy: usize) !Scheduler {
        const claimed = try arena.alloc(bool, list.len);
        var remaining: usize = 0;
        for (list, claimed) |check, *slot| {
            const parallel = !check.needed and !check.alone;
            slot.* = !parallel;
            if (parallel) remaining += 1;
        }
        return .{
            .checks = list,
            .claimed = claimed,
            .max_cpu_heavy = @max(1, max_cpu_heavy),
            .remaining = remaining,
        };
    }

    fn claimNext(self: *Scheduler) ?usize {
        self.mutex.lock();
        defer self.mutex.unlock();

        while (true) {
            if (self.remaining == 0) return null;
            for (self.checks, self.claimed, 0..) |check, *slot, idx| {
                if (slot.*) continue;
                if (check.cpu_heavy and self.active_cpu_heavy >= self.max_cpu_heavy) continue;
                slot.* = true;
                self.remaining -= 1;
                if (check.cpu_heavy) self.active_cpu_heavy += 1;
                return idx;
            }
            // Only `cpu_heavy` checks remain and the cap is saturated.
            std.debug.assert(self.active_cpu_heavy > 0);
            self.cond.wait(&self.mutex);
        }
    }

    fn finish(self: *Scheduler, idx: usize) void {
        if (!self.checks[idx].cpu_heavy) return;
        self.mutex.lock();
        self.active_cpu_heavy -= 1;
        self.cond.broadcast();
        self.mutex.unlock();
    }
};

fn work(
    shell: *Shell,
    checks: []const Check,
    logs: []const []const u8,
    outcomes: []Outcome,
    scheduler: *Scheduler,
    timeout_seconds: u32,
) void {
    while (scheduler.claimNext()) |i| {
        defer scheduler.finish(i);
        outcomes[i] = tryOne(shell, checks[i], logs[i], timeout_seconds);
    }
}

fn tryOne(shell: *Shell, check: Check, log: []const u8, timeout_seconds: u32) Outcome {
    for (check.programs) |program| {
        if (!isOnPath(shell, program)) return .{ .status = .skipped, .missing = program };
    }
    return runOne(shell, check, log, timeout_seconds) catch |err| {
        printReport("{s} could not run: {t}\n", .{ check.name, err });
        return .{};
    };
}

fn runOne(shell: *Shell, check: Check, log_path: []const u8, timeout_seconds: u32) !Outcome {
    var log = try fs.cwd().createFile(log_path, .{});
    defer log.close();
    const output: std.Io.File = .{ .handle = log.handle, .flags = .{ .nonblocking = false } };

    // `timeout` also ends the processes that the check started.
    var argv_buf: [64][]const u8 = undefined;
    var limit_buf: [16]u8 = undefined;
    var argv = std.ArrayList([]const u8).initBuffer(&argv_buf);
    argv.appendSliceAssumeCapacity(&.{ "timeout", "-k", "10", try std.fmt.bufPrint(&limit_buf, "{d}", .{timeout_seconds}) });
    argv.appendSliceAssumeCapacity(check.argv);

    const begin = Shell.nowSeconds();
    var child = try std.process.spawn(shell.io, .{
        .argv = argv.items,
        .environ_map = &shell.env,
        .stdin = .ignore,
        .stdout = .{ .file = output },
        .stderr = .{ .file = output },
    });
    const term = try child.wait(shell.io);
    const seconds = Shell.nowSeconds() - begin;
    if (term != .exited) return .{ .status = .failed, .seconds = seconds };
    return .{
        .seconds = seconds,
        .status = switch (term.exited) {
            0 => if (hasLine(log_path, isKnownBug) or nestedKnownBugs(shell, log_path) != null) .known_bug else if (hasLine(log_path, isSkipped)) .skipped else .passed,
            // The exit codes of `timeout` for TERM and for KILL.
            124, 137 => .timed_out,
            else => .failed,
        },
    };
}

fn isOnPath(shell: *Shell, program: []const u8) bool {
    var dirs = std.mem.tokenizeScalar(u8, shell.env.get("PATH") orelse "", ':');
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    while (dirs.next()) |dir| {
        const path = std.fmt.bufPrint(&buf, "{s}/{s}", .{ dir, program }) catch continue;
        fs.cwd().access(path, .{}) catch continue;
        return true;
    }
    return false;
}

fn isSkipped(line: []const u8) bool {
    return std.mem.startsWith(u8, line, skipped_mark);
}

fn isKnownBug(line: []const u8) bool {
    return std.mem.startsWith(u8, line, known_bug_mark);
}

/// The last line of a check that ran checks itself, if some have a known bug.
/// Only the last line counts: the unit tests of `run` print such lines too.
fn nestedKnownBugs(shell: *Shell, path: []const u8) ?[]const u8 {
    const text = fs.cwd().readFileAlloc(std.heap.page_allocator, path, 256 * 1024 * 1024) catch return null;
    defer std.heap.page_allocator.free(text);
    const end = std.mem.trimEnd(u8, text, "\n");
    const line = end[if (std.mem.lastIndexOfScalar(u8, end, '\n')) |i| i + 1 else 0..];
    if (!std.mem.startsWith(u8, line, "OK: ")) return null;
    if (std.mem.find(u8, line, " with a known bug") == null or std.mem.find(u8, line, " 0 with a known bug") != null) return null;
    return shell.fmt("{s}", .{line}) catch null;
}

/// Lines that say why a check failed, rather than what followed from it.
fn isReason(line: []const u8) bool {
    if (std.mem.startsWith(u8, line, "FAULT: ") or std.mem.indexOf(u8, line, " FAILED: ") != null) return true;
    if (std.mem.startsWith(u8, line, "error: ")) return std.mem.indexOf(u8, line, "process exited with") == null and
        std.mem.indexOf(u8, line, "the following") == null;
    return std.mem.indexOf(u8, line, ": error: ") != null;
}

fn hasLine(path: []const u8, matches: *const fn ([]const u8) bool) bool {
    const text = fs.cwd().readFileAlloc(std.heap.page_allocator, path, 256 * 1024 * 1024) catch return false;
    defer std.heap.page_allocator.free(text);
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| if (matches(line)) return true;
    return false;
}

fn printReasons(path: []const u8, status: @FieldType(Outcome, "status")) void {
    const matches: *const fn ([]const u8) bool = switch (status) {
        .passed, .timed_out => return,
        .skipped => isSkipped,
        .known_bug => isKnownBug,
        // Some programs only print what is wrong, such as `zig fmt --check`.
        .failed => if (hasLine(path, isReason)) isReason else isText,
    };
    const text = fs.cwd().readFileAlloc(std.heap.page_allocator, path, 256 * 1024 * 1024) catch return;
    defer std.heap.page_allocator.free(text);
    var lines = std.mem.splitScalar(u8, text, '\n');
    var left: usize = 3;
    while (lines.next()) |line| {
        if (!matches(line)) continue;
        printReport("            {s}\n", .{line[0..@min(line.len, 220)]});
        left -= 1;
        if (left == 0) return;
    }
}

fn isText(line: []const u8) bool {
    return line.len > 0;
}

/// The program itself, for checks that are other commands of it.
pub fn selfPath(shell: *Shell) ![]const u8 {
    return try shell.path(&.{ shell.root, "zig-out/bin/varuna-automation" });
}

/// Where a run puts the logs of its checks.
pub fn newLogDir(shell: *Shell, name: []const u8) ![]const u8 {
    if (shell.envOpt("OUT_DIR")) |dir| return dir;
    return try shell.fmt("perf/output/{s}-{d}", .{ name, @as(u64, @intFromFloat(Shell.nowSeconds())) });
}

const testing = std.testing;

test "a failing check fails the run, a known bug does not" {
    var shell = try Shell.initForTest(testing.allocator, testing.io);
    defer shell.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const options: Options = .{ .log_dir = try shell.fmt(".zig-cache/tmp/{s}", .{tmp.sub_path}), .jobs = 2 };
    const pass: Check = .{ .name = "pass", .argv = &.{ "/bin/sh", "-c", "exit 0" } };
    const known: Check = .{ .name = "known", .argv = &.{ "/bin/sh", "-c", "echo KNOWN BUG: x" } };
    const fail: Check = .{ .name = "fail", .argv = &.{ "/bin/sh", "-c", "echo 'KNOWN BUG: x'; echo 'error: y'; exit 1" } };
    try run(&shell, "test", &.{ pass, known }, options);
    try testing.expectError(error.ChecksFailed, run(&shell, "test", &.{ pass, known, fail }, options));
    var brief = options;
    brief.timeout_seconds = 1;
    const slow: Check = .{ .name = "slow", .argv = &.{ "/bin/sh", "-c", "while :; do :; done" } };
    try testing.expectError(error.ChecksFailed, run(&shell, "test", &.{slow}, brief));
}

test "the known bugs of a nested run count" {
    var shell = try Shell.initForTest(testing.allocator, testing.io);
    defer shell.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const log = try shell.fmt(".zig-cache/tmp/{s}/log", .{tmp.sub_path});
    const summary = "OK: 3 passed, 0 failed, 10 with a known bug, 0 not run, in 0 s";
    for ([_]struct { []const u8, @FieldType(Outcome, "status") }{
        .{ "echo '            KNOWN BUG: x'; echo '" ++ summary ++ "'", .known_bug },
        .{ "echo 'OK: 3 passed, 0 failed, 0 with a known bug, 0 not run, in 0 s'", .passed },
        // What the unit tests print, and then go on.
        .{ "echo '" ++ summary ++ "'; echo more", .passed },
    }) |case| {
        const outcome = tryOne(&shell, .{ .name = "x", .argv = &.{ "/bin/sh", "-c", case[0] } }, log, 5);
        try testing.expectEqual(case[1], outcome.status);
        if (outcome.status == .known_bug) try testing.expectEqualStrings(summary, nestedKnownBugs(&shell, log).?);
    }
}

test "a needed check that fails stops the others" {
    var shell = try Shell.initForTest(testing.allocator, testing.io);
    defer shell.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try shell.fmt(".zig-cache/tmp/{s}", .{tmp.sub_path});
    const marker = try shell.fmt("{s}/marker", .{dir});
    try testing.expectError(error.ChecksFailed, run(&shell, "test", &.{
        .{ .name = "after", .argv = &.{ "touch", marker } },
        .{ .name = "build", .argv = &.{ "/bin/sh", "-c", "exit 1" }, .needed = true },
    }, .{ .log_dir = dir, .jobs = 2 }));
    try testing.expectError(error.FileNotFound, fs.cwd().access(marker, .{}));
}

test "a check that cannot run does not count as passed" {
    var shell = try Shell.initForTest(testing.allocator, testing.io);
    defer shell.deinit();
    try shell.env.put("PATH", "/nonexistent");
    var log: [128]u8 = undefined;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try std.fmt.bufPrint(&log, ".zig-cache/tmp/{s}/log", .{tmp.sub_path});
    const outcome = tryOne(&shell, .{ .name = "x", .argv = &.{"/bin/true"}, .programs = &.{"qbittorrent-nox"} }, path, 5);
    try testing.expectEqual(.skipped, outcome.status);
    try testing.expectEqualStrings("qbittorrent-nox", outcome.missing.?);
}

test "scheduler enforces max_cpu_heavy without head-of-line blocking lightweight checks" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();

    const list = [_]Check{
        .{ .name = "heavy-1", .argv = &.{"/bin/true"}, .cpu_heavy = true },
        .{ .name = "heavy-2", .argv = &.{"/bin/true"}, .cpu_heavy = true },
        .{ .name = "light-1", .argv = &.{"/bin/true"}, .cpu_heavy = false },
        .{ .name = "light-2", .argv = &.{"/bin/true"}, .cpu_heavy = false },
    };

    const State = struct {
        scheduler: Scheduler,
        active_heavy: std.atomic.Value(usize) = .init(0),
        max_heavy_seen: std.atomic.Value(usize) = .init(0),
        light_while_heavy: std.atomic.Value(usize) = .init(0),
        completed: std.atomic.Value(usize) = .init(0),
        heavy1_started: sync.ResetEvent = .{},
        lights_done: sync.ResetEvent = .{},
        lights_finished: std.atomic.Value(usize) = .init(0),
        hol_blocked: std.atomic.Value(bool) = .init(false),

        fn runWorker(self: *@This()) void {
            while (self.scheduler.claimNext()) |idx| {
                defer self.scheduler.finish(idx);
                if (self.scheduler.checks[idx].cpu_heavy) {
                    const active = self.active_heavy.fetchAdd(1, .seq_cst) + 1;
                    var prev_max = self.max_heavy_seen.load(.seq_cst);
                    while (active > prev_max) {
                        prev_max = self.max_heavy_seen.cmpxchgWeak(prev_max, active, .seq_cst, .seq_cst) orelse break;
                    }
                    if (idx == 0) {
                        self.heavy1_started.set();
                        // Hold heavy slot until BOTH lightweight checks finish while
                        // `heavy-2` is waiting ahead of them in the list.
                        self.lights_done.timedWait(5 * std.time.ns_per_s) catch {
                            self.hol_blocked.store(true, .seq_cst);
                        };
                    }
                    _ = self.active_heavy.fetchSub(1, .seq_cst);
                } else {
                    // Wait until heavy-1 is active so we prove concurrent execution.
                    self.heavy1_started.timedWait(5 * std.time.ns_per_s) catch {};
                    if (self.active_heavy.load(.seq_cst) > 0) {
                        _ = self.light_while_heavy.fetchAdd(1, .seq_cst);
                    }
                    if (self.lights_finished.fetchAdd(1, .seq_cst) + 1 == 2) {
                        self.lights_done.set();
                    }
                }
                _ = self.completed.fetchAdd(1, .seq_cst);
            }
        }
    };

    var state: State = .{
        .scheduler = try Scheduler.init(arena.allocator(), &list, 1),
    };
    var workers: [3]std.Thread = undefined;
    for (&workers) |*slot| {
        slot.* = try std.Thread.spawn(.{}, State.runWorker, .{&state});
    }
    for (workers) |slot| slot.join();

    try testing.expect(!state.hol_blocked.load(.seq_cst));
    try testing.expectEqual(@as(usize, 4), state.completed.load(.seq_cst));
    try testing.expectEqual(@as(usize, 1), state.max_heavy_seen.load(.seq_cst));
    try testing.expectEqual(@as(usize, 2), state.light_while_heavy.load(.seq_cst));
}

test "checks.run enforces max_cpu_heavy=1 with jobs=3 and runs lightweight checks concurrently" {
    var shell = try Shell.initForTest(testing.allocator, testing.io);
    defer shell.deinit();
    if (std.c.getenv("PATH")) |p| try shell.env.put("PATH", std.mem.span(p));
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try shell.fmt(".zig-cache/tmp/{s}", .{tmp.sub_path});

    const heavy1_cmd = try shell.fmt(
        "mkdir '{s}/heavy.lock' && touch '{s}/heavy1.running' && i=0; while [ ! -f '{s}/light1.done' ] || [ ! -f '{s}/light2.done' ]; do sleep 0.02; i=$((i+1)); [ $i -lt 250 ] || {{ rmdir '{s}/heavy.lock'; exit 1; }}; done; rmdir '{s}/heavy.lock'",
        .{ dir, dir, dir, dir, dir, dir },
    );
    const heavy2_cmd = try shell.fmt(
        "mkdir '{s}/heavy.lock' && rmdir '{s}/heavy.lock'",
        .{ dir, dir },
    );
    const light1_cmd = try shell.fmt(
        "i=0; while [ ! -f '{s}/heavy1.running' ]; do sleep 0.02; i=$((i+1)); [ $i -lt 250 ] || exit 1; done; touch '{s}/light1.done'",
        .{ dir, dir },
    );
    const light2_cmd = try shell.fmt(
        "i=0; while [ ! -f '{s}/heavy1.running' ]; do sleep 0.02; i=$((i+1)); [ $i -lt 250 ] || exit 1; done; touch '{s}/light2.done'",
        .{ dir, dir },
    );

    try run(&shell, "two-class", &.{
        .{ .name = "heavy-1", .argv = &.{ "/bin/sh", "-c", heavy1_cmd }, .cpu_heavy = true },
        .{ .name = "heavy-2", .argv = &.{ "/bin/sh", "-c", heavy2_cmd }, .cpu_heavy = true },
        .{ .name = "light-1", .argv = &.{ "/bin/sh", "-c", light1_cmd }, .cpu_heavy = false },
        .{ .name = "light-2", .argv = &.{ "/bin/sh", "-c", light2_cmd }, .cpu_heavy = false },
    }, .{
        .log_dir = dir,
        .jobs = 3,
        .max_cpu_heavy = 1,
        .timeout_seconds = 10,
    });
}
