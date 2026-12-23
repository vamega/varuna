//! `zig build verify`: one command that says whether a change is good.
//!
//! To add a check, add a line to `checksFor`. A step of build.zig that is neither
//! run here nor in `left_out` fails the check `steps`, so that a new step cannot
//! be forgotten.

const std = @import("std");
const builtin = @import("builtin");
const fs = @import("fs_compat");
const Shell = @import("shell.zig");
const checks = @import("checks.zig");
const swarm_scenarios = @import("swarm_scenarios.zig");
const harness = @import("harness.zig");

const Mode = enum { quick, full };

/// Steps that `verify` runs under another name.
const run_otherwise = [_][]const u8{ "install", "test-scenarios", "test-automation", "test-ctl", "check-all", "compile-all", "build-tui", "install-tui-screen" };

const LeftOut = struct {
    reason: []const u8,
    steps: []const []const u8,
    /// Whether build.zig has the steps on this machine.
    exist_here: bool = true,
};

/// Their programs are compiled by the check `programs` all the same.
const left_out = [_]LeftOut{
    .{ .reason = "a part of `zig build test`, for focused runs", .steps = &.{
        "test-api",
        "test-backends",
        "test-bencode-scanner-buggify",
        "test-bind-device",
        "test-delete-job",
        "test-dht",
        "test-dht-krpc-buggify",
        "test-dns-custom",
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
        "test-metadata-fetch",
        "test-metadata-fetch-live-buggify",
        "test-metadata-fetch-shared",
        "test-move-job",
        "test-peer-mode-regression",
        "test-peer-policy",
        "test-peer-unchoke",
        "test-piece-hash-lifecycle",
        "test-piece-tracker-cache-buggify",
        "test-recheck",
        "test-recheck-buggify",
        "test-recheck-live-buggify",
        "test-resume-durability-buggify",
        "test-rpc-arena",
        "test-rpc-arena-buggify",
        "test-rpc-parser",
        "test-rpc-server-stress",
        "test-safety",
        "test-seed-serve-after-free",
        "test-sim",
        "test-sim-io",
        "test-sim-io-durability",
        "test-sim-minimal",
        "test-sim-mse-handshake",
        "test-sim-multi-source-eventloop",
        "test-sim-multi-source-protocol",
        "test-sim-peer",
        "test-sim-resume-backend",
        "test-sim-simulator",
        "test-sim-smart-ban",
        "test-sim-smart-ban-eventloop",
        "test-sim-smart-ban-phase12",
        "test-storage-writer",
        "test-storage-writer-live-buggify",
        "test-torrent-session",
        "test-torrent-sync",
        "test-transfer",
        "test-transport",
        "test-ut-metadata-buggify",
        "test-utp",
        "test-web-seed",
        "test-web-seed-buggify",
    } },
    .{ .reason = "needs macOS; `macos types` checks that it compiles", .steps = &.{
        "test-kqueue-posix-io", "test-kqueue-posix-io-bridge", "test-kqueue-mmap-io", "test-kqueue-mmap-io-bridge",
    }, .exist_here = builtin.os.tag == .macos },
    .{ .reason = "exists only on aarch64", .steps = &.{"test-sha1-aarch64"}, .exist_here = builtin.cpu.arch == .aarch64 },
    .{ .reason = "uses public swarms, so its result depends on others", .steps = &.{ "perf-real-torrents", "perf-real-torrent-parity", "test-e2e-downloads" } },
    .{ .reason = "needs Docker; the qBittorrent cells cover more", .steps = &.{"test-docker-conformance"} },
    .{ .reason = "a measurement without a pass mark", .steps = &.{ "bench", "perf-workload", "perf-swarm-backends", "perf-stat", "perf-record", "trace-syscalls" } },
    .{ .reason = "a tool, not a check", .steps = &.{ "uninstall", "run", "run-tui", "tui-screen", "tracker", "setup-worktree", "validate-strace", "verify" } },
};

pub fn run(shell: *Shell, args: []const []const u8) !void {
    var mode: Mode = .quick;
    var zig_exe: []const u8 = "zig";
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--full")) {
            mode = .full;
        } else if (std.mem.eql(u8, args[i], "--zig-exe") and i + 1 < args.len) {
            i += 1;
            zig_exe = args[i];
        } else if (std.mem.eql(u8, args[i], "--check-steps")) {
            return try checkSteps(shell, zig_exe);
        } else {
            std.debug.print("unknown argument: {s}\nusage: zig build verify [-- --full]\n", .{args[i]});
            return error.InvalidArgument;
        }
    }
    const title = if (mode == .full) "verify, full" else "verify, quick (-- --full runs every check)";
    try checks.run(shell, title, try checksFor(shell, zig_exe, mode), .{
        .log_dir = try checks.newLogDir(shell, "verify"),
        .jobs = try shell.envInt(usize, "JOBS", 6),
    });
}

const List = struct {
    shell: *Shell,
    zig_exe: []const u8,
    items: std.ArrayList(checks.Check) = .empty,

    fn command(self: *List, name: []const u8, argv: []const []const u8) !void {
        const arena = self.shell.arena.allocator();
        try self.items.append(arena, .{ .name = name, .argv = try arena.dupe([]const u8, argv) });
    }

    fn zigBuild(self: *List, name: []const u8, args: []const []const u8) !void {
        const arena = self.shell.arena.allocator();
        try self.command(name, try std.mem.concat(arena, []const u8, &.{ &.{ self.zig_exe, "build" }, args }));
    }

    fn step(self: *List, name: []const u8) !void {
        try self.zigBuild(name, &.{name});
    }
};

fn checksFor(shell: *Shell, zig_exe: []const u8, mode: Mode) ![]const checks.Check {
    var list: List = .{ .shell = shell, .zig_exe = zig_exe };

    // Without these programs, no other check means anything.
    try list.zigBuild("programs", &.{ "install", "compile-all", "-Dtui=harness" });
    list.items.items[0].needed = true;

    try list.command("format", &.{ zig_exe, "fmt", "--check", "build.zig", "build", "src", "tests" });
    try list.command("steps", &.{ try checks.selfPath(shell), "verify", "--zig-exe", zig_exe, "--check-steps" });

    // Code that the default options leave out of the build.
    try list.zigBuild("macos-types", &.{ "check-all", "-Dtarget=aarch64-macos", "-Dtls=none" });
    try list.zigBuild("epoll-posix-types", &.{ "check-all", "-Dio=epoll_posix" });
    try list.zigBuild("epoll-mmap-types", &.{ "check-all", "-Dio=epoll_mmap" });
    try list.zigBuild("options-types", &.{ "check-all", "-Ddns=custom", "-Dcrypto=stdlib", "-Dtls=none" });

    try list.step("test");
    try list.zigBuild("test-dns-cares", &.{ "test-dns-cares", "-Ddns=c_ares", "-Dcares=system" });
    try list.step("test-tui");
    try list.step("test-tui-pty");
    try list.step("test-ctl-e2e");

    // Each ends with a failure if a daemon leaks, panics or exits with an error.
    try list.step("test-swarm");
    try list.step("test-daemon-swarm");
    try list.step("test-daemon-seed");
    try list.step("test-selective-download");
    try list.step("test-web-seed-e2e");
    try list.items.appendSlice(shell.arena.allocator(), try swarm_scenarios.checkList(shell));
    // Add `test-api-compat` here.

    if (mode == .full) {
        try list.step("test-swarm-backends");
        try list.step("test-large-transfer");
        try list.step("soak-test");
        try list.step("test-qbittorrent");
    }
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
        std.debug.print("error: `zig build {s}` is neither run by verify nor left out with a reason (src/automation/verify.zig)\n", .{name});
    }
    for (left_out) |group| for (group.steps) |name| {
        if (!group.exist_here or harness.argsContain(steps.items, name)) continue;
        mistakes += 1;
        std.debug.print("error: verify leaves out `zig build {s}`, which does not exist\n", .{name});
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
        std.debug.print("error: tests/{s} is not in tests/all.zig, so `zig build test` does not run it\n", .{file.name});
    }
    if (mistakes > 0) return error.StepsForgotten;
}

fn isDecided(name: []const u8, full: []const checks.Check) bool {
    if (harness.argsContain(&run_otherwise, name)) return true;
    for (left_out) |group| if (harness.argsContain(group.steps, name)) return true;
    for (full) |check| if (harness.argsContain(check.argv, name)) return true;
    return false;
}
