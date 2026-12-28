//! `zig build verify`: one command that says whether a change is good.
//!
//! To add a check, add a line to `checksFor`. A step of build.zig that is neither
//! run here nor in `left_out` fails the check `steps`, so that a new step cannot
//! be forgotten.

const std = @import("std");
const printReport = @import("logging").report;
const builtin = @import("builtin");
const fs = @import("fs_compat");
const Shell = @import("shell.zig");
const checks = @import("checks.zig");
const swarm_scenarios = @import("swarm_scenarios.zig");
const harness = @import("harness.zig");

/// `small` is for a machine with few cores. It takes no swarms with many daemons
/// and only type-checks the programs that it does not run.
const Mode = enum { small, quick, full };

/// Steps that `verify` runs under another name.
const run_otherwise = [_][]const u8{ "install", "test-scenarios", "test-automation", "test-ctl", "check-all", "compile-all", "build-tui", "install-tui-screen", "test-kqueue-posix-io", "test-kqueue-mmap-io" };

const LeftOut = struct {
    reason: []const u8,
    steps: []const []const u8,
    /// Whether build.zig has the steps on this machine.
    exist_here: bool = true,
};

/// Their programs are compiled by the check `programs` all the same.
const left_out = [_]LeftOut{
    .{ .reason = "a part of `zig build test`, for focused runs", .steps = &.{
        "test-unit",
        "test-int",
        "test-fast",
        "test-rt",
        "test-unit-rt",
        "test-int-rt",
        "test-importer",
        "test-api",
        "test-backends",
        "test-bencode-scanner-buggify",
        "test-bind-device",
        "test-delete-job",
        "test-dht",
        "test-dht-krpc-buggify",
        "test-epoll-mmap-io",
        "test-epoll-posix-io",
        "test-event-loop",
        "test-io-contract",
        "test-io-parity",
        "test-memory-bencode-nested",
        "test-memory-bencode-trailing",
        "test-memory-http-content-length",
        "test-memory-metainfo-oom",
        "test-memory-move-job-deinit",
        "test-memory-rpc-content-length",
        "test-memory-safety",
        "test-memory-seed-spans",
        "test-memory-storage-partial-submit",
        "test-memory-udp-host-overflow",
        "test-io-random",
        "test-metadata-fetch",
        "test-metadata-fetch-live-buggify",
        "test-move-job",
        "test-peer-mode-regression",
        "test-peer-policy",
        "test-peer-unchoke",
        "test-piece-hash-lifecycle",
        "test-recheck",
        "test-recheck-buggify",
        "test-rpc-arena",
        "test-rpc-arena-buggify",
        "test-rpc-parser",
        "test-rpc-server-sim",
        "test-rpc-server-stress",
        "test-safety",
        "test-seed-serve-after-free",
        "test-sim",
        "test-sim-executors",
        "test-sim-hostility",
        "test-sim-io",
        "test-sim-io-durability",
        "test-sim-mse-handshake",
        "test-sim-multi-source-eventloop",
        "test-sim-multi-source-protocol",
        "test-sim-peer",
        "test-sim-resume-backend",
        "test-sim-smart-ban-eventloop",
        "test-storage-writer",
        "test-storage-writer-live-buggify",
        "test-torrent-session",
        "test-torrent-store",
        "test-torrent-sync",
        "test-transfer",
        "test-padding",
        "test-transport",
        "test-ut-metadata-buggify",
        "test-utp",
        "test-web-seed",
        "test-web-seed-buggify",
    } },
    .{ .reason = "Kqueue bridge operations run only on native kqueue; macOS runs these directly", .steps = if (builtin.os.tag == .linux) &.{ "test-kqueue-posix-io-bridge", "test-kqueue-mmap-io-bridge" } else &.{}, .exist_here = builtin.os.tag == .linux },
    .{ .reason = "syscall tracing needs Linux strace", .steps = if (builtin.os.tag == .macos) &.{"test-syscalls"} else &.{}, .exist_here = builtin.os.tag == .macos },
    .{ .reason = "exists only on aarch64", .steps = &.{"test-sha1-aarch64"}, .exist_here = builtin.cpu.arch == .aarch64 },
    .{ .reason = "a part of `zig build test`; `sim-daemon` runs more seeds", .steps = &.{"test-sim-daemon"}, .exist_here = builtin.os.tag == .linux },
    .{ .reason = "looks for new bugs as long as it may; `sim-daemon` runs fixed seeds", .steps = &.{ "sim-daemon-long", "sim-daemon-build" }, .exist_here = builtin.os.tag == .linux },
    .{ .reason = "uses public swarms, so its result depends on others", .steps = &.{ "perf-real-torrents", "perf-real-torrent-parity", "test-e2e-downloads" } },
    .{ .reason = "needs Docker; the qBittorrent cells cover more", .steps = &.{"test-docker-conformance"} },
    .{ .reason = "a measurement, which other checks would disturb", .steps = &.{ "bench", "perf-workload", "perf-swarm-backends", "perf-stat", "perf-record", "trace-syscalls", "perf-history", "perf-large-install" } },
    .{ .reason = "judges the tests, not a change", .steps = &.{"test-mutants"} },
    .{ .reason = "builds what `test` runs, for `test-mutants`", .steps = &.{"test-binaries"} },
    .{ .reason = "a tool, not a check", .steps = &.{ "uninstall", "run", "run-tui", "tracker", "setup-worktree", "validate-strace", "verify", "prebuild-deps" } },
    .{ .reason = "Linux-only TUI screen harness", .steps = &.{"tui-screen"}, .exist_here = builtin.os.tag == .linux },
};

pub fn run(shell: *Shell, args: []const []const u8) !void {
    const cores = std.Thread.getCpuCount() catch 1;
    var mode: Mode = if (cores < 4) .small else .quick;
    var zig_exe: []const u8 = "zig";
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--full")) {
            mode = .full;
        } else if (std.mem.eql(u8, args[i], "--quick")) {
            mode = .quick;
        } else if (std.mem.eql(u8, args[i], "--small")) {
            mode = .small;
        } else if (std.mem.eql(u8, args[i], "--zig-exe") and i + 1 < args.len) {
            i += 1;
            zig_exe = args[i];
        } else if (std.mem.eql(u8, args[i], "--check-steps")) {
            return try checkSteps(shell, zig_exe);
        } else {
            printReport("unknown argument: {s}\nusage: zig build verify [-- --small | --quick | --full]\n", .{args[i]});
            return error.InvalidArgument;
        }
    }
    const title = switch (mode) {
        .small => "verify, small, the default below 4 cores (-- --quick and -- --full run more)",
        .quick => "verify, quick (-- --full runs every check)",
        .full => "verify, full",
    };
    const default_jobs: usize = if (mode == .small) 1 else @min(6, @max(2, cores / 2));
    const jobs = @max(1, try shell.envInt(usize, "JOBS", default_jobs));
    const default_cpu_heavy: usize = if (mode == .small) 1 else @min(3, @max(1, cores / 4));
    const max_cpu_heavy = @max(1, @min(jobs, try shell.envInt(usize, "CPU_JOBS", default_cpu_heavy)));
    try checks.run(shell, title, try checksFor(shell, zig_exe, mode), .{
        .log_dir = try checks.newLogDir(shell, "verify"),
        .jobs = jobs,
        .max_cpu_heavy = max_cpu_heavy,
        .timeout_seconds = if (mode == .small) 3600 else 900,
    });
}

const List = struct {
    shell: *Shell,
    zig_exe: []const u8,
    /// Compile one program at a time, for the memory that it takes.
    one_job: bool,
    items: std.ArrayList(checks.Check) = .empty,

    fn command(self: *List, name: []const u8, argv: []const []const u8) !void {
        const arena = self.shell.arena.allocator();
        try self.items.append(arena, .{ .name = name, .argv = try arena.dupe([]const u8, argv) });
    }

    fn zigBuild(self: *List, name: []const u8, args: []const []const u8) !void {
        const arena = self.shell.arena.allocator();
        try self.command(name, try std.mem.concat(arena, []const u8, &.{ &.{ self.zig_exe, "build" }, if (self.one_job) &.{"-j1"} else &.{}, args }));
    }

    fn last(self: *List) *checks.Check {
        return &self.items.items[self.items.items.len - 1];
    }

    fn step(self: *List, name: []const u8) !void {
        try self.zigBuild(name, &.{name});
    }
};

fn checksFor(shell: *Shell, zig_exe: []const u8, mode: Mode) ![]const checks.Check {
    var list: List = .{ .shell = shell, .zig_exe = zig_exe, .one_job = mode == .small };
    if (mode == .small) {
        try list.zigBuild("programs", &.{"install"});
        list.items.items[0].needed = true;
        try list.zigBuild("types", &.{ "check-all", "-Dtui=harness" });
        list.last().cpu_heavy = true;
    } else {
        // Without these programs, no other check means anything.
        try list.zigBuild("programs", &.{ "install", "compile-all", "-Dtui=harness" });
        list.items.items[0].needed = true;
    }

    try list.command("format", &.{ zig_exe, "fmt", "--check", "build.zig", "build", "src", "tests", "tui-harness/build.zig", "tui-harness/build.zig.zon" });
    try list.command("steps", &.{ try checks.selfPath(shell), "verify", "--zig-exe", zig_exe, "--check-steps" });

    // LPT scheduling order: start the longest CPU-heavy checks (`test`,
    // `test-properties`, `test-tui-pty`) and the longest timer-waiting
    // scenarios (`bind-address`, `bind-webapi`, `bind-peers`, `bind-dns`, ...)
    // right at t = 0. The two-class scheduler caps simultaneous `cpu_heavy`
    // checks at `max_cpu_heavy` so timer-bound scenarios run concurrently
    // without CPU thrashing or head-of-line blocking.
    // `test-properties` runs right below with many more cases, so skip the
    // smaller duplicate property run inside `test`.
    try list.zigBuild("test", &.{ "test", "-Dskip-properties=true" });
    list.last().cpu_heavy = true;
    try list.zigBuild("test-properties", &.{ "test-properties", if (mode == .full) "-Dproperty-cases=5000" else "-Dproperty-cases=2000" });
    list.last().cpu_heavy = true;
    if (mode != .small and builtin.os.tag == .linux) {
        try list.step("test-tui-pty");
        list.last().cpu_heavy = true;
    }
    if (mode != .small) {
        try list.items.appendSlice(shell.arena.allocator(), try swarm_scenarios.checkList(shell));
    }

    try list.step("test-tui");
    list.last().cpu_heavy = true;
    try list.step("test-ctl-e2e");
    // Each of these fails if a daemon leaks, panics or exits with an error.
    try list.step("test-swarm");
    try list.step("test-daemon-seed");
    try list.step("test-web-seed-e2e");
    try list.step("test-api-compat");
    list.last().programs = &.{"qbittorrent-nox"};
    list.last().alone = true;
    if (mode == .small) return list.items.items;

    // Code that the default options leave out of the build.
    // Cross-compile Apple silicon from Linux. Native macOS runs cover the
    // host architecture in the program and kqueue checks above and below.
    if (builtin.os.tag == .linux) {
        try list.zigBuild("macos-types", &.{ "check-all", "-Dtarget=aarch64-macos", "-Dtls=none" });
        list.last().cpu_heavy = true;
    }
    if (builtin.os.tag == .linux) {
        try list.zigBuild("epoll-posix-types", &.{ "check-all", "-Dio=epoll_posix" });
        list.last().cpu_heavy = true;
        try list.zigBuild("epoll-mmap-types", &.{ "check-all", "-Dio=epoll_mmap" });
        list.last().cpu_heavy = true;
    } else if (builtin.os.tag == .macos) {
        try list.zigBuild("kqueue-mmap-types", &.{ "check-all", "-Dio=kqueue_mmap" });
        list.last().cpu_heavy = true;
    }
    try list.zigBuild("options-types", &.{ "check-all", if (builtin.os.tag == .macos) "-Ddns=threadpool" else "-Ddns=linux", "-Dcrypto=stdlib", "-Dtls=none" });
    list.last().cpu_heavy = true;
    if (builtin.os.tag == .linux) try list.zigBuild("test-dns-cares", &.{ "test-dns-cares", "-Ddns=c_ares", "-Dcares=system" });
    try list.zigBuild("threadpool-types", &.{ "check-all", "-Ddns=threadpool" });
    list.last().cpu_heavy = true;
    try list.zigBuild("boringssl-hashes", &.{ "test", "-Dcrypto=boringssl", if (builtin.os.tag == .macos) "-Dtls=boringssl" else "-Dtls=system_boringssl", "-Dtest-filter=SHA" });
    list.last().cpu_heavy = true;
    if (builtin.os.tag == .macos) {
        try list.step("test-kqueue-posix-io-bridge");
        try list.step("test-kqueue-mmap-io-bridge");
    }
    try list.step("test-daemon-swarm");
    try list.step("test-selective-download");
    if (builtin.os.tag == .linux) {
        try list.step("test-syscalls");
        list.last().programs = &.{"strace"};
    }
    try list.step("verify-tla");
    list.last().cpu_heavy = true;
    list.last().programs = &.{"tlc"};
    list.last().shell_hint = "formal";
    try list.step("verify-z3");
    list.last().cpu_heavy = true;
    list.last().programs = &.{"z3"};
    list.last().shell_hint = "formal";
    try list.step("verify-lean");
    list.last().cpu_heavy = true;
    list.last().programs = &.{"lean"};
    list.last().shell_hint = "formal";
    try list.step("test-valgrind");
    list.last().cpu_heavy = true;
    list.last().programs = &.{"valgrind"};
    list.last().shell_hint = "formal";
    if (mode == .quick) return list.items.items;

    // Some things happen in one seed only, so all must run. That takes a minute,
    // and longer on a busy machine. The fixed seeds in `test` prove that every kind
    // of event happens. Here the rarest, in 1 of 150 seeds, would be there by luck.
    if (builtin.os.tag == .linux) {
        try list.zigBuild("sim-daemon", &.{ "sim-daemon", "--", "--seeds", "1..150", "--minutes", "6", "--keep-going" });
        list.last().cpu_heavy = true;
    }
    if (builtin.os.tag == .linux) try list.zigBuild("tui-load", &.{ "measure-tui", "--", "10000", "2" });
    try list.step("dist");
    list.last().cpu_heavy = true;
    list.last().programs = &.{"zip"};
    try list.step("test-swarm-backends");
    list.last().cpu_heavy = true;
    try list.step("test-large-transfer");
    list.last().cpu_heavy = true;
    try list.step("soak-test");
    list.last().cpu_heavy = true;
    try list.step("test-restart-e2e");
    try list.step("test-magnets");
    list.last().programs = &.{"qbittorrent-nox"};
    try list.step("test-qbittorrent");
    list.last().programs = &.{"qbittorrent-nox"};
    return list.items.items;
}

/// Fails if build.zig has a step that nobody decided about, if `left_out` names
/// a step that is gone, or if `zig build test` does not run a file of `tests/`.
fn checkSteps(shell: *Shell, zig_exe: []const u8) !void {
    const result = try shell.execCapture(&.{ zig_exe, "build", "--list-steps", "-Dtui=harness" }, .{});
    defer result.deinit(shell.allocator);
    const arena = shell.arena.allocator();
    var steps: std.ArrayList([]const u8) = .empty;
    var lines = std.mem.splitScalar(u8, result.stdout, '\n');
    while (lines.next()) |line| {
        var words = std.mem.tokenizeScalar(u8, line, ' ');
        if (words.next()) |name| try steps.append(arena, name);
    }
    if (steps.items.len < 20) return error.StepListNotUnderstood;

    var mistakes: usize = 0;
    const full = try checksFor(shell, zig_exe, .full);
    for (steps.items) |name| {
        if (isDecided(name, full)) continue;
        mistakes += 1;
        printReport("error: `zig build {s}` is neither run by verify nor left out with a reason (src/automation/verify.zig)\n", .{name});
    }
    for (left_out) |group| for (group.steps) |name| {
        if (!group.exist_here or harness.argsContain(steps.items, name)) continue;
        mistakes += 1;
        printReport("error: verify leaves out `zig build {s}`, which does not exist\n", .{name});
    };

    const all = try fs.cwd().readFileAlloc(arena, "tests/all.zig", 1024 * 1024);
    var dir = try fs.cwd().openDir("tests", .{ .iterate = true });
    defer dir.close();
    var files = dir.iterate();
    while (try files.next()) |file| {
        if (file.kind != .file or !std.mem.endsWith(u8, file.name, ".zig")) continue;
        const text = try dir.readFileAlloc(arena, file.name, 4 * 1024 * 1024);
        const has_tests = std.mem.startsWith(u8, text, "test ") or std.mem.indexOf(u8, text, "\ntest ") != null;
        if (!has_tests or std.mem.eql(u8, file.name, "all.zig")) continue;
        if (std.mem.indexOf(u8, all, try shell.fmt("\"{s}\"", .{file.name})) != null) continue;
        mistakes += 1;
        printReport("error: tests/{s} is not in tests/all.zig, so `zig build test` does not run it\n", .{file.name});
    }
    if (mistakes > 0) return error.StepsForgotten;
}

fn isDecided(name: []const u8, full: []const checks.Check) bool {
    if (harness.argsContain(&run_otherwise, name)) return true;
    for (left_out) |group| if (harness.argsContain(group.steps, name)) return true;
    for (full) |check| if (harness.argsContain(check.argv, name)) return true;
    return false;
}
