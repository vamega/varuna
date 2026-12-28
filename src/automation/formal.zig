//! Formal verification (TLA+/TLC, Z3) and C FFI Valgrind checks.
//!
//! Run inside `nix develop .#formal`:
//!   - `zig build verify-tla`
//!   - `zig build verify-z3`
//!   - `zig build test-valgrind`

const std = @import("std");
const printReport = @import("logging").report;
const fs = @import("fs_compat");
const Shell = @import("shell.zig");
const harness = @import("harness.zig");

const TlaCase = struct {
    spec: []const u8,
    cfg: []const u8,
    /// True for current-`main` models (must pass with 0 violations).
    /// False for historical counterexample configs (must fail, proving invariants catch the bug).
    expect_pass: bool,
};

const tla_cases = [_]TlaCase{
    // Current-main proof configs: must succeed (exit 0).
    .{ .spec = "formal/tla/RpcClientSlot.tla", .cfg = "formal/tla/RpcClientSlot_fix_slab.cfg", .expect_pass = true },
    .{ .spec = "formal/tla/RpcClientSlot.tla", .cfg = "formal/tla/RpcClientSlot_fix_slab_gen3.cfg", .expect_pass = true },
    .{ .spec = "formal/tla/SeedCache.tla", .cfg = "formal/tla/SeedCache_refcounted.cfg", .expect_pass = true },
    .{ .spec = "formal/tla/SeedCache.tla", .cfg = "formal/tla/SeedCache_refcounted_3buf.cfg", .expect_pass = true },
    .{ .spec = "formal/tla/UtpSharedPacket.tla", .cfg = "formal/tla/UtpSharedPacket.cfg", .expect_pass = true },
    .{ .spec = "formal/tla/UtpSharedPacket.tla", .cfg = "formal/tla/UtpSharedPacket_3sends.cfg", .expect_pass = true },
    // Historical counterexample configs: must fail (non-zero exit), proving non-vacuous checks.
    .{ .spec = "formal/tla/RpcClientSlot.tla", .cfg = "formal/tla/RpcClientSlot_bug_safety.cfg", .expect_pass = false },
    .{ .spec = "formal/tla/RpcClientSlot.tla", .cfg = "formal/tla/RpcClientSlot_bug_reset.cfg", .expect_pass = false },
    .{ .spec = "formal/tla/RpcClientSlot.tla", .cfg = "formal/tla/RpcClientSlot_bug_doubleclose.cfg", .expect_pass = false },
    .{ .spec = "formal/tla/RpcClientSlot.tla", .cfg = "formal/tla/RpcClientSlot_bug_hang.cfg", .expect_pass = false },
    .{ .spec = "formal/tla/SeedCache.tla", .cfg = "formal/tla/SeedCache_bug.cfg", .expect_pass = false },
    .{ .spec = "formal/tla/SeedCache.tla", .cfg = "formal/tla/SeedCache_bug_deadlock.cfg", .expect_pass = false },
};

const z3_scripts = [_][]const u8{
    "formal/z3/proof1_huge_page_cache.py",
    "formal/z3/proof2_download_pool_and_blocks.py",
    "formal/z3/proof3_arenas_and_pools.py",
    "formal/z3/proof4_bitfield_and_caps.py",
};

/// C FFI unit tests covering BoringSSL, llhttp, c-ares async/Varlink/cache, and SQLite.
/// Excludes `io.dns_cares.TestLookup`, which intentionally inspects a custom
/// pthread stack after `pthread_join` (marked no-access by Valgrind).
const valgrind_src_filters = [_][]const u8{
    "-Dtest-filter=io.tls",
    "-Dtest-filter=io.http_parser",
    "-Dtest-filter=io.dns_cares_async_test",
    "-Dtest-filter=io.dns_varlink",
    "-Dtest-filter=io.dns_cache",
    "-Dtest-filter=io.dns_files",
    "-Dtest-filter=io.dns_resolv_conf",
    "-Dtest-filter=storage.sqlite",
    "-Dtest-filter=storage.state_db",
    "-Dtest-filter=storage.torrent_store",
};

const valgrind_integration_filters = [_][]const u8{
    "-Dtest-filter=torrent_store",
    "-Dtest-filter=sqlite",
    "-Dtest-filter=state_db",
};

pub fn runTla(shell: *Shell, args: []const []const u8) !void {
    if (args.len > 0) return error.InvalidArgument;
    const tlc = (try harness.findExecutable(shell, "tlc")) orelse {
        printReport("error: `tlc` is not on PATH; run inside `nix develop .#formal`\n", .{});
        return error.MissingTool;
    };

    const tmp_root = try shell.createTempDir("tla");
    var passed: usize = 0;
    for (tla_cases, 0..) |case, idx| {
        const metadir = try shell.path(&.{ tmp_root, try shell.fmt("case-{d}", .{idx}) });
        const argv = [_][]const u8{
            tlc,
            "-workers",
            "auto",
            "-cleanup",
            "-metadir",
            metadir,
            "-config",
            case.cfg,
            case.spec,
        };
        const result = try std.process.run(shell.allocator, shell.io, .{
            .argv = &argv,
            .environ_map = &shell.env,
            .stdout_limit = .limited(8 * 1024 * 1024),
            .stderr_limit = .limited(8 * 1024 * 1024),
        });
        defer {
            shell.allocator.free(result.stdout);
            shell.allocator.free(result.stderr);
        }

        const ok = switch (result.term) {
            .exited => |code| code == 0,
            else => false,
        };
        if (case.expect_pass and !ok) {
            printReport("FAIL [TLA+ proof]: {s} ({s})\n{s}\n{s}\n", .{ case.spec, case.cfg, result.stdout, result.stderr });
            return error.TlaProofFailed;
        }
        if (!case.expect_pass and ok) {
            printReport("FAIL [TLA+ bug check unexpectedly passed]: {s} ({s})\n", .{ case.spec, case.cfg });
            return error.TlaCounterexampleMissing;
        }
        const kind = if (case.expect_pass) "proved" else "counterexample confirmed";
        printReport("  pass  {s} ({s})\n", .{ case.cfg, kind });
        passed += 1;
    }
    printReport("TLA+ verification passed: {d}/{d} cases\n", .{ passed, tla_cases.len });
}

pub fn runZ3(shell: *Shell, args: []const []const u8) !void {
    if (args.len > 0) return error.InvalidArgument;
    const python = (try harness.findExecutable(shell, "python3")) orelse {
        printReport("error: `python3` is not on PATH; run inside `nix develop .#formal`\n", .{});
        return error.MissingTool;
    };

    // Quick check that z3 Python bindings are importable before running scripts.
    shell.exec(&.{ python, "-c", "import z3" }, .{ .quiet = true }) catch {
        printReport("error: Python `z3` module is unavailable; run inside `nix develop .#formal`\n", .{});
        return error.MissingTool;
    };

    for (z3_scripts) |script| {
        const res = try shell.execCapture(&.{ python, script }, .{});
        defer res.deinit(shell.allocator);
        printReport("  pass  {s}\n", .{script});
    }
    printReport("Z3 verification passed: {d}/{d} scripts\n", .{ z3_scripts.len, z3_scripts.len });
}

pub fn runValgrind(shell: *Shell, args: []const []const u8) !void {
    var zig_exe: []const u8 = "zig";
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--zig-exe") and i + 1 < args.len) {
            i += 1;
            zig_exe = args[i];
        } else {
            return error.InvalidArgument;
        }
    }

    const valgrind = (try harness.findExecutable(shell, "valgrind")) orelse {
        printReport("error: `valgrind` is not on PATH; run inside `nix develop .#formal`\n", .{});
        return error.MissingTool;
    };

    const arena = shell.arena.allocator();
    const out_dir = try shell.createTempDir("valgrind");

    // 1. Build & memcheck C FFI inline unit tests (`src.root`).
    var src_build: std.ArrayList([]const u8) = .empty;
    try src_build.appendSlice(arena, &.{
        zig_exe,
        "build",
        "test-binaries",
        "-p",
        out_dir,
        "-Dcpu=baseline",
        "-Dcrypto=stdlib",
        "-Dtest-binary=src.root",
    });
    try src_build.appendSlice(arena, &valgrind_src_filters);
    try shell.exec(src_build.items, .{});

    const src_bin = try shell.path(&.{ out_dir, "tests", "src.root" });
    try runMemcheck(shell, valgrind, src_bin, out_dir, "src.root");

    // 2. Build & memcheck C FFI integration tests (`tests.all`).
    var int_build: std.ArrayList([]const u8) = .empty;
    try int_build.appendSlice(arena, &.{
        zig_exe,
        "build",
        "test-binaries",
        "-p",
        out_dir,
        "-Dcpu=baseline",
        "-Dcrypto=stdlib",
        "-Dtest-binary=tests.all",
    });
    try int_build.appendSlice(arena, &valgrind_integration_filters);
    try shell.exec(int_build.items, .{});

    const int_bin = try shell.path(&.{ out_dir, "tests", "tests.all" });
    try runMemcheck(shell, valgrind, int_bin, out_dir, "tests.all");

    printReport("Valgrind C FFI memcheck passed: 0 errors, 0 bytes lost\n", .{});
}

fn runMemcheck(shell: *Shell, valgrind: []const u8, binary: []const u8, out_dir: []const u8, label: []const u8) !void {
    const log_path = try shell.path(&.{ out_dir, try shell.fmt("valgrind-{s}.log", .{label}) });
    const log_arg = try shell.fmt("--log-file={s}", .{log_path});
    const argv = [_][]const u8{
        valgrind,
        "--leak-check=full",
        "--show-leak-kinds=definite,possible",
        "--track-origins=yes",
        "--error-exitcode=99",
        log_arg,
        binary,
    };
    shell.exec(&argv, .{}) catch |err| {
        if (fs.cwd().readFileAlloc(shell.allocator, log_path, 64 * 1024 * 1024)) |text| {
            defer shell.allocator.free(text);
            const tail = if (text.len > 4000) text[text.len - 4000 ..] else text;
            printReport("  [{s}] Valgrind log tail:\n{s}\n", .{ label, tail });
        } else |_| {}
        return err;
    };
    const log_text = try fs.cwd().readFileAlloc(shell.allocator, log_path, 64 * 1024 * 1024);
    defer shell.allocator.free(log_text);
    // Print Valgrind's summary lines for visibility.
    var lines = std.mem.splitScalar(u8, log_text, '\n');
    while (lines.next()) |line| {
        if (std.mem.indexOf(u8, line, "ERROR SUMMARY:") != null or
            std.mem.indexOf(u8, line, "total heap usage:") != null or
            std.mem.indexOf(u8, line, "definitely lost:") != null)
        {
            printReport("  [{s} C FFI] {s}\n", .{ label, line });
        }
    }
}
