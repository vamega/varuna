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

/// Positive filter groups selectable via `--group <name>` (orthogonal to `Mode`).
pub const Group = enum {
    core,
    types,
    e2e,
    formal,
};

const GroupSet = std.EnumSet(Group);

const RunOtherwise = struct {
    name: []const u8,
    exist_here: bool = true,
};

/// Steps that `verify` runs under another step's umbrella (not directly named
/// in a `Check.covers` slice).
const run_otherwise = [_]RunOtherwise{
    .{ .name = "test-scenarios" },
    .{ .name = "test-automation" },
    .{ .name = "test-ctl" },
    .{ .name = "build-tui" },
    .{ .name = "install-tui-screen", .exist_here = builtin.os.tag == .linux },
    .{ .name = "test-kqueue-posix-io" },
    .{ .name = "test-kqueue-mmap-io" },
};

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
    .{ .reason = "a part of zig build test (test = test-fast + test-extra), for non-overlapping tier escalation", .steps = &.{"test-extra"} },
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
    var groups_specified = false;
    var selected_groups: GroupSet = .empty;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--full")) {
            mode = .full;
        } else if (std.mem.eql(u8, args[i], "--quick")) {
            mode = .quick;
        } else if (std.mem.eql(u8, args[i], "--small")) {
            mode = .small;
        } else if (std.mem.eql(u8, args[i], "--group") and i + 1 < args.len) {
            i += 1;
            groups_specified = true;
            try parseGroups(args[i], &selected_groups);
        } else if (std.mem.startsWith(u8, args[i], "--group=")) {
            groups_specified = true;
            try parseGroups(args[i]["--group=".len..], &selected_groups);
        } else if (std.mem.eql(u8, args[i], "--zig-exe") and i + 1 < args.len) {
            i += 1;
            zig_exe = args[i];
        } else if (std.mem.eql(u8, args[i], "--check-steps")) {
            return try checkSteps(shell, zig_exe);
        } else {
            printReport("unknown argument: {s}\nusage: zig build verify [-- --small | --quick | --full] [--group core|types|e2e|formal]\n", .{args[i]});
            return error.InvalidArgument;
        }
    }
    if (!groups_specified) selected_groups = GroupSet.full;

    const selected_checks = try checksFor(shell, zig_exe, mode, selected_groups);
    if (selected_checks.len == 0) {
        printReport("no checks match mode '{s}' and selected groups (try --quick or --full)\n", .{@tagName(mode)});
        return error.InvalidArgument;
    }

    const title = try titleFor(shell.arena.allocator(), mode, selected_groups);
    const default_jobs: usize = if (mode == .small) 1 else @min(6, @max(2, cores / 2));
    const jobs = @max(1, try shell.envInt(usize, "JOBS", default_jobs));
    const default_cpu_heavy: usize = if (mode == .small) 1 else @min(3, @max(1, cores / 4));
    const max_cpu_heavy = @max(1, @min(jobs, try shell.envInt(usize, "CPU_JOBS", default_cpu_heavy)));
    try checks.run(shell, title, selected_checks, .{
        .log_dir = try checks.newLogDir(shell, "verify"),
        .jobs = jobs,
        .max_cpu_heavy = max_cpu_heavy,
        .timeout_seconds = if (mode == .small) 3600 else 900,
    });
}

fn parseGroups(spec: []const u8, out: *GroupSet) !void {
    if (spec.len == 0) {
        printReport("empty --group value (expected: core, types, e2e, formal)\n", .{});
        return error.InvalidArgument;
    }
    var parts = std.mem.splitScalar(u8, spec, ',');
    while (parts.next()) |raw| {
        const token = std.mem.trim(u8, raw, " \t");
        const group = std.meta.stringToEnum(Group, token) orelse {
            printReport("unknown verify group: '{s}' (expected: core, types, e2e, formal)\n", .{token});
            return error.InvalidArgument;
        };
        out.insert(group);
    }
}

fn titleFor(arena: std.mem.Allocator, mode: Mode, selected: GroupSet) ![]const u8 {
    if (selected.eql(GroupSet.full)) {
        return switch (mode) {
            .small => "verify, small, the default below 4 cores (-- --quick and -- --full run more)",
            .quick => "verify, quick (-- --full runs every check)",
            .full => "verify, full",
        };
    }
    var out: std.ArrayList(u8) = .empty;
    try out.print(arena, "verify, {s}, groups=", .{@tagName(mode)});
    var first = true;
    for (std.enums.values(Group)) |g| {
        if (!selected.contains(g)) continue;
        if (!first) try out.append(arena, ',');
        try out.appendSlice(arena, @tagName(g));
        first = false;
    }
    try out.appendSlice(arena, " (excluded: ");
    first = true;
    for (std.enums.values(Group)) |g| {
        if (selected.contains(g)) continue;
        if (!first) try out.appendSlice(arena, ", ");
        try out.appendSlice(arena, @tagName(g));
        first = false;
    }
    try out.append(arena, ')');
    return out.items;
}

const List = struct {
    shell: *Shell,
    zig_exe: []const u8,
    /// Compile one program at a time, for the memory that it takes.
    one_job: bool,
    selected: GroupSet,
    items: std.ArrayList(checks.Check) = .empty,

    fn command(self: *List, group: Group, name: []const u8, argv: []const []const u8) !?*checks.Check {
        if (!self.selected.contains(group)) return null;
        return try self.appendCheck(@tagName(group), name, argv, &.{});
    }

    fn prerequisite(self: *List, name: []const u8, covers: []const []const u8, args: []const []const u8) !*checks.Check {
        const arena = self.shell.arena.allocator();
        const argv = try std.mem.concat(arena, []const u8, &.{ &.{ self.zig_exe, "build" }, if (self.one_job) &.{"-j1"} else &.{}, args });
        const check = try self.appendCheck("", name, argv, covers);
        check.needed = true;
        return check;
    }

    fn zigBuild(self: *List, group: Group, name: []const u8, covers: []const []const u8, args: []const []const u8) !?*checks.Check {
        if (!self.selected.contains(group)) return null;
        const arena = self.shell.arena.allocator();
        const argv = try std.mem.concat(arena, []const u8, &.{ &.{ self.zig_exe, "build" }, if (self.one_job) &.{"-j1"} else &.{}, args });
        return try self.appendCheck(@tagName(group), name, argv, covers);
    }

    fn step(self: *List, group: Group, name: []const u8) !?*checks.Check {
        return try self.zigBuild(group, name, &.{name}, &.{name});
    }

    fn appendCheck(self: *List, group_name: []const u8, name: []const u8, argv: []const []const u8, covers: []const []const u8) !*checks.Check {
        const arena = self.shell.arena.allocator();
        try self.items.append(arena, .{
            .name = name,
            .argv = try arena.dupe([]const u8, argv),
            .covers = try arena.dupe([]const u8, covers),
            .group = group_name,
        });
        return &self.items.items[self.items.items.len - 1];
    }
};

fn checksFor(shell: *Shell, zig_exe: []const u8, mode: Mode, selected: GroupSet) ![]const checks.Check {
    var list: List = .{
        .shell = shell,
        .zig_exe = zig_exe,
        .one_job = mode == .small,
        .selected = selected,
    };

    // Prerequisite build step:
    // - Unfiltered runs validate every program (`install` in small, `install compile-all -Dtui=harness` in quick/full).
    // - Filtered runs that include `core` or `e2e` always rebuild `install` so daemon/CLI/automation binaries are fresh.
    // - Pure `types` and/or `formal` runs invoke `zig build check-all` / `verify-*` directly and skip `install`.
    if (selected.eql(GroupSet.full)) {
        if (mode == .small) {
            _ = try list.prerequisite("programs", &.{"install"}, &.{"install"});
        } else {
            // Without these programs, no other check means anything.
            _ = try list.prerequisite("programs", &.{ "install", "compile-all" }, &.{ "install", "compile-all", "-Dtui=harness" });
        }
    } else if (selected.contains(.core) or selected.contains(.e2e)) {
        _ = try list.prerequisite("programs", &.{"install"}, &.{"install"});
    }

    if (mode == .small) {
        if (try list.zigBuild(.types, "types", &.{"check-all"}, &.{ "check-all", "-Dtui=harness" })) |c| c.cpu_heavy = true;
    }

    _ = try list.command(.core, "format", &.{ zig_exe, "fmt", "--check", "build.zig", "build", "src", "tests", "tui-harness/build.zig", "tui-harness/build.zig.zon" });
    _ = try list.command(.core, "steps", &.{ try checks.selfPath(shell), "verify", "--zig-exe", zig_exe, "--check-steps" });

    // LPT scheduling order: start the longest CPU-heavy checks (`test`,
    // `test-properties`, `test-tui-pty`) and the longest timer-waiting
    // scenarios (`bind-address`, `bind-webapi`, `bind-peers`, `bind-dns`, ...)
    // right at t = 0. The two-class scheduler caps simultaneous `cpu_heavy`
    // checks at `max_cpu_heavy` so timer-bound scenarios run concurrently
    // without CPU thrashing or head-of-line blocking.
    // `test-properties` runs right below with many more cases, so skip the
    // smaller duplicate property run inside `test`.
    if (try list.zigBuild(.core, "test", &.{"test"}, &.{ "test", "-Dskip-properties=true" })) |c| c.cpu_heavy = true;
    if (try list.zigBuild(.core, "test-properties", &.{"test-properties"}, &.{ "test-properties", if (mode == .full) "-Dproperty-cases=5000" else "-Dproperty-cases=2000" })) |c| c.cpu_heavy = true;
    if (mode != .small and builtin.os.tag == .linux) {
        if (try list.step(.e2e, "test-tui-pty")) |c| c.cpu_heavy = true;
    }
    if (mode != .small and selected.contains(.e2e)) {
        const scenarios = try swarm_scenarios.checkList(shell);
        for (scenarios) |*scenario| scenario.group = @tagName(Group.e2e);
        try list.items.appendSlice(shell.arena.allocator(), scenarios);
    }

    if (try list.step(.core, "test-tui")) |c| c.cpu_heavy = true;
    _ = try list.step(.e2e, "test-ctl-e2e");
    // Each of these fails if a daemon leaks, panics or exits with an error.
    _ = try list.step(.e2e, "test-swarm");
    _ = try list.step(.e2e, "test-daemon-seed");
    _ = try list.step(.e2e, "test-web-seed-e2e");
    if (try list.step(.e2e, "test-api-compat")) |c| {
        c.programs = &.{"qbittorrent-nox"};
        c.alone = true;
    }
    if (mode == .small) return list.items.items;

    // Code that the default options leave out of the build.
    // Cross-compile Apple silicon from Linux. Native macOS runs cover the
    // host architecture in the program and kqueue checks above and below.
    if (builtin.os.tag == .linux) {
        if (try list.zigBuild(.types, "macos-types", &.{"check-all"}, &.{ "check-all", "-Dtarget=aarch64-macos", "-Dtls=none" })) |c| c.cpu_heavy = true;
    }
    if (builtin.os.tag == .linux) {
        if (try list.zigBuild(.types, "epoll-posix-types", &.{"check-all"}, &.{ "check-all", "-Dio=epoll_posix" })) |c| c.cpu_heavy = true;
        if (try list.zigBuild(.types, "epoll-mmap-types", &.{"check-all"}, &.{ "check-all", "-Dio=epoll_mmap" })) |c| c.cpu_heavy = true;
    } else if (builtin.os.tag == .macos) {
        if (try list.zigBuild(.types, "kqueue-mmap-types", &.{"check-all"}, &.{ "check-all", "-Dio=kqueue_mmap" })) |c| c.cpu_heavy = true;
    }
    if (try list.zigBuild(.types, "options-types", &.{"check-all"}, &.{ "check-all", if (builtin.os.tag == .macos) "-Ddns=threadpool" else "-Ddns=linux", "-Dcrypto=stdlib", "-Dtls=none" })) |c| c.cpu_heavy = true;
    if (builtin.os.tag == .linux) _ = try list.zigBuild(.core, "test-dns-cares", &.{"test-dns-cares"}, &.{ "test-dns-cares", "-Ddns=c_ares", "-Dcares=system" });
    if (try list.zigBuild(.types, "threadpool-types", &.{"check-all"}, &.{ "check-all", "-Ddns=threadpool" })) |c| c.cpu_heavy = true;
    if (try list.zigBuild(.types, "boringssl-hashes", &.{}, &.{ "test", "-Dcrypto=boringssl", if (builtin.os.tag == .macos) "-Dtls=boringssl" else "-Dtls=system_boringssl", "-Dtest-filter=SHA" })) |c| c.cpu_heavy = true;
    if (builtin.os.tag == .macos) {
        _ = try list.step(.core, "test-kqueue-posix-io-bridge");
        _ = try list.step(.core, "test-kqueue-mmap-io-bridge");
    }
    _ = try list.step(.e2e, "test-daemon-swarm");
    _ = try list.step(.e2e, "test-selective-download");
    if (builtin.os.tag == .linux) {
        if (try list.step(.e2e, "test-syscalls")) |c| c.programs = &.{"strace"};
    }
    if (try list.step(.formal, "verify-tla")) |c| {
        c.cpu_heavy = true;
        c.programs = &.{"tlc"};
        c.shell_hint = "formal";
    }
    if (try list.step(.formal, "verify-z3")) |c| {
        c.cpu_heavy = true;
        c.programs = &.{"z3"};
        c.shell_hint = "formal";
    }
    if (try list.step(.formal, "verify-lean")) |c| {
        c.cpu_heavy = true;
        c.programs = &.{"lean"};
        c.shell_hint = "formal";
    }
    if (try list.step(.formal, "test-valgrind")) |c| {
        c.cpu_heavy = true;
        c.programs = &.{"valgrind"};
        c.shell_hint = "formal";
    }
    if (mode == .quick) return list.items.items;

    // Some things happen in one seed only, so all must run. That takes a minute,
    // and longer on a busy machine. The fixed seeds in `test` prove that every kind
    // of event happens. Here the rarest, in 1 of 150 seeds, would be there by luck.
    if (builtin.os.tag == .linux) {
        if (try list.zigBuild(.core, "sim-daemon", &.{"sim-daemon"}, &.{ "sim-daemon", "--", "--seeds", "1..150", "--minutes", "6", "--keep-going" })) |c| c.cpu_heavy = true;
    }
    if (builtin.os.tag == .linux) _ = try list.zigBuild(.e2e, "tui-load", &.{"measure-tui"}, &.{ "measure-tui", "--", "10000", "2" });
    if (try list.step(.core, "dist")) |c| {
        c.cpu_heavy = true;
        c.programs = &.{"zip"};
    }
    if (try list.step(.e2e, "test-swarm-backends")) |c| c.cpu_heavy = true;
    if (try list.step(.e2e, "test-large-transfer")) |c| c.cpu_heavy = true;
    if (try list.step(.core, "soak-test")) |c| c.cpu_heavy = true;
    _ = try list.step(.e2e, "test-restart-e2e");
    if (try list.step(.e2e, "test-magnets")) |c| c.programs = &.{"qbittorrent-nox"};
    if (try list.step(.e2e, "test-qbittorrent")) |c| c.programs = &.{"qbittorrent-nox"};
    return list.items.items;
}

/// Fails if build.zig has a step that nobody decided about, if `left_out` or
/// `run_otherwise` names a step that is gone, if any step is classified twice,
/// if `build.zig.zon` pulls in `.ghostty`, or if `zig build test` does not run
/// a file of `tests/`.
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

    const full = try checksFor(shell, zig_exe, .full, GroupSet.full);
    const zon_text = try fs.cwd().readFileAlloc(arena, "build.zig.zon", 1024 * 1024);
    var mistakes = try validateStepCoverage(arena, steps.items, full, &run_otherwise, &left_out, zon_text, true);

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

fn validateStepCoverage(
    arena: std.mem.Allocator,
    steps: []const []const u8,
    full: []const checks.Check,
    otherwise_list: []const RunOtherwise,
    left_out_list: []const LeftOut,
    zon_text: []const u8,
    report_errors: bool,
) !usize {
    var mistakes: usize = 0;
    var covered_by_full = std.StringHashMap(void).init(arena);
    for (full) |check| {
        for (check.covers) |name| {
            try covered_by_full.put(name, {});
            if (!harness.argsContain(steps, name)) {
                mistakes += 1;
                if (report_errors) printReport("error: verify check `{s}` covers `zig build {s}`, which does not exist\n", .{ check.name, name });
            }
        }
    }

    var seen_otherwise = std.StringHashMap(void).init(arena);
    for (otherwise_list) |entry| {
        if ((try seen_otherwise.fetchPut(entry.name, {})) != null) {
            mistakes += 1;
            if (report_errors) printReport("error: verify lists `zig build {s}` more than once in `run_otherwise`\n", .{entry.name});
        }
        if (covered_by_full.contains(entry.name)) {
            mistakes += 1;
            if (report_errors) printReport("error: verify classifies `zig build {s}` in both `run_otherwise` and `full`\n", .{entry.name});
        }
        if (entry.exist_here and !harness.argsContain(steps, entry.name)) {
            mistakes += 1;
            if (report_errors) printReport("error: verify lists `zig build {s}` in `run_otherwise`, which does not exist\n", .{entry.name});
        }
    }

    var seen_left_out = std.StringHashMap(void).init(arena);
    for (left_out_list) |group| {
        for (group.steps) |name| {
            if ((try seen_left_out.fetchPut(name, {})) != null) {
                mistakes += 1;
                if (report_errors) printReport("error: verify lists `zig build {s}` more than once in `left_out`\n", .{name});
            }
            if (covered_by_full.contains(name)) {
                mistakes += 1;
                if (report_errors) printReport("error: verify classifies `zig build {s}` in both `left_out` and `full`\n", .{name});
            }
            if (seen_otherwise.contains(name)) {
                mistakes += 1;
                if (report_errors) printReport("error: verify classifies `zig build {s}` in both `left_out` and `run_otherwise`\n", .{name});
            }
            if (group.exist_here and !harness.argsContain(steps, name)) {
                mistakes += 1;
                if (report_errors) printReport("error: verify leaves out `zig build {s}`, which does not exist\n", .{name});
            }
        }
    }

    for (steps) |name| {
        if (covered_by_full.contains(name) or seen_otherwise.contains(name) or seen_left_out.contains(name)) continue;
        mistakes += 1;
        if (report_errors) printReport("error: `zig build {s}` is neither run by verify nor left out with a reason (src/automation/verify.zig)\n", .{name});
    }

    if (std.mem.indexOf(u8, zon_text, ".ghostty") != null) {
        mistakes += 1;
        if (report_errors) printReport("error: build.zig.zon must not depend on .ghostty (keep the PTY harness isolated in tui-harness/)\n", .{});
    }

    return mistakes;
}

const testing = std.testing;

fn findCheck(list: []const checks.Check, name: []const u8) ?usize {
    for (list, 0..) |c, idx| {
        if (std.mem.eql(u8, c.name, name)) return idx;
    }
    return null;
}

test "parseGroups accepts single, comma-separated, and rejects unknown names" {
    var groups: GroupSet = .empty;
    try parseGroups("types", &groups);
    try testing.expect(groups.contains(.types));
    try testing.expect(!groups.contains(.core));

    try parseGroups("core, formal", &groups);
    try testing.expect(groups.contains(.core));
    try testing.expect(groups.contains(.types));
    try testing.expect(groups.contains(.formal));
    try testing.expect(!groups.contains(.e2e));

    var bad: GroupSet = .empty;
    try testing.expectError(error.InvalidArgument, parseGroups("nope", &bad));
    try testing.expectError(error.InvalidArgument, parseGroups("", &bad));
}

test "checksFor group filtering and mode membership behave as documented" {
    var shell = try Shell.initForTest(testing.allocator, testing.io);
    defer shell.deinit();

    // Small mode excludes multi-daemon scenarios and full-only checks.
    const small = try checksFor(&shell, "zig", .small, GroupSet.full);
    try testing.expect(findCheck(small, "programs") != null);
    try testing.expect(findCheck(small, "types") != null);
    try testing.expect(findCheck(small, "test") != null);
    try testing.expect(findCheck(small, "bind-address") == null);
    try testing.expect(findCheck(small, "sim-daemon") == null);

    // Quick mode includes LPT-ordered bind-address ahead of test-swarm and excludes full-only checks.
    const quick = try checksFor(&shell, "zig", .quick, GroupSet.full);
    const bind_idx = findCheck(quick, "bind-address") orelse return error.TestExpectedEqual;
    const swarm_idx = findCheck(quick, "test-swarm") orelse return error.TestExpectedEqual;
    try testing.expect(bind_idx < swarm_idx);
    try testing.expect(findCheck(quick, "verify-lean") != null);
    try testing.expect(findCheck(quick, "sim-daemon") == null);

    // Full mode includes soak-test and dist (and sim-daemon on Linux).
    const full = try checksFor(&shell, "zig", .full, GroupSet.full);
    try testing.expect(findCheck(full, "soak-test") != null);
    try testing.expect(findCheck(full, "dist") != null);
    if (builtin.os.tag == .linux) try testing.expect(findCheck(full, "sim-daemon") != null);

    // `--group types` skips `programs` and selects only type/compile checks.
    var types_only: GroupSet = .empty;
    types_only.insert(.types);
    const types_checks = try checksFor(&shell, "zig", .quick, types_only);
    try testing.expect(findCheck(types_checks, "programs") == null);
    try testing.expect(findCheck(types_checks, "options-types") != null);
    try testing.expect(findCheck(types_checks, "boringssl-hashes") != null);
    try testing.expect(findCheck(types_checks, "test") == null);
    try testing.expect(findCheck(types_checks, "bind-address") == null);
    for (types_checks) |c| try testing.expectEqualStrings("types", c.group);

    // `--group formal` skips `programs` and selects only formal checks.
    var formal_only: GroupSet = .empty;
    formal_only.insert(.formal);
    const formal_checks = try checksFor(&shell, "zig", .quick, formal_only);
    try testing.expect(findCheck(formal_checks, "programs") == null);
    try testing.expect(findCheck(formal_checks, "verify-tla") != null);
    try testing.expect(findCheck(formal_checks, "verify-z3") != null);
    try testing.expect(findCheck(formal_checks, "verify-lean") != null);
    try testing.expect(findCheck(formal_checks, "test-valgrind") != null);
    for (formal_checks) |c| try testing.expectEqualStrings("formal", c.group);

    // `--group e2e` retains `programs` (`install`, `needed = true`) and excludes non-e2e checks.
    var e2e_only: GroupSet = .empty;
    e2e_only.insert(.e2e);
    const e2e_checks = try checksFor(&shell, "zig", .quick, e2e_only);
    const prog_idx = findCheck(e2e_checks, "programs") orelse return error.TestExpectedEqual;
    try testing.expect(e2e_checks[prog_idx].needed);
    try testing.expect(findCheck(e2e_checks, "bind-address") != null);
    try testing.expect(findCheck(e2e_checks, "test-swarm") != null);
    try testing.expect(findCheck(e2e_checks, "test") == null);
    try testing.expect(findCheck(e2e_checks, "options-types") == null);

    // Summary title names both selected and excluded groups.
    const title = try titleFor(shell.arena.allocator(), .quick, types_only);
    try testing.expectEqualStrings("verify, quick, groups=types (excluded: core, e2e, formal)", title);
}

test "validateStepCoverage rejects undecided, duplicate, stale, and .ghostty entries" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const steps = [_][]const u8{ "install", "test", "test-extra", "test-scenarios" };
    const clean_full = [_]checks.Check{
        .{ .name = "programs", .argv = &.{ "zig", "build", "install" }, .covers = &.{"install"} },
        .{ .name = "test", .argv = &.{ "zig", "build", "test" }, .covers = &.{"test"} },
    };
    const clean_otherwise = [_]RunOtherwise{.{ .name = "test-scenarios" }};
    const clean_left_out = [_]LeftOut{.{ .reason = "subset", .steps = &.{"test-extra"} }};
    const clean_zon = ".{ .name = .varuna, .dependencies = .{ .vaxis = .{} } }";

    // Clean configuration has zero mistakes.
    try testing.expectEqual(@as(usize, 0), try validateStepCoverage(alloc, &steps, &clean_full, &clean_otherwise, &clean_left_out, clean_zon, false));

    // Undecided step fails even if its name appears as an unrelated argv token (proves `covers` is used).
    const arg_leak_full = [_]checks.Check{
        .{ .name = "programs", .argv = &.{ "zig", "build", "install", "orphan-step" }, .covers = &.{"install"} },
        .{ .name = "test", .argv = &.{ "zig", "build", "test" }, .covers = &.{"test"} },
    };
    const steps_with_orphan = [_][]const u8{ "install", "test", "test-extra", "test-scenarios", "orphan-step" };
    try testing.expect(try validateStepCoverage(alloc, &steps_with_orphan, &arg_leak_full, &clean_otherwise, &clean_left_out, clean_zon, false) > 0);

    // Duplicate in `left_out` fails.
    const dup_left_out = [_]LeftOut{
        .{ .reason = "a", .steps = &.{"test-extra"} },
        .{ .reason = "b", .steps = &.{"test-extra"} },
    };
    try testing.expect(try validateStepCoverage(alloc, &steps, &clean_full, &clean_otherwise, &dup_left_out, clean_zon, false) > 0);

    // Step in BOTH `left_out` and `full` fails.
    const overlap_left_out = [_]LeftOut{.{ .reason = "dup", .steps = &.{ "test-extra", "test" } }};
    try testing.expect(try validateStepCoverage(alloc, &steps, &clean_full, &clean_otherwise, &overlap_left_out, clean_zon, false) > 0);

    // Step in BOTH `run_otherwise` and `full` fails.
    const overlap_otherwise = [_]RunOtherwise{ .{ .name = "test-scenarios" }, .{ .name = "install" } };
    try testing.expect(try validateStepCoverage(alloc, &steps, &clean_full, &overlap_otherwise, &clean_left_out, clean_zon, false) > 0);

    // Stale `run_otherwise` entry fails.
    const stale_otherwise = [_]RunOtherwise{ .{ .name = "test-scenarios" }, .{ .name = "gone-step" } };
    try testing.expect(try validateStepCoverage(alloc, &steps, &clean_full, &stale_otherwise, &clean_left_out, clean_zon, false) > 0);

    // Stale `left_out` entry fails.
    const stale_left_out = [_]LeftOut{.{ .reason = "stale", .steps = &.{ "test-extra", "vanished-step" } }};
    try testing.expect(try validateStepCoverage(alloc, &steps, &clean_full, &clean_otherwise, &stale_left_out, clean_zon, false) > 0);

    // `.ghostty` in root `build.zig.zon` fails.
    const bad_zon = ".{ .name = .varuna, .dependencies = .{ .ghostty = .{} } }";
    try testing.expect(try validateStepCoverage(alloc, &steps, &clean_full, &clean_otherwise, &clean_left_out, bad_zon, false) > 0);
}
