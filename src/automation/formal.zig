//! Formal verification (TLA+/TLC, Z3, Lean 4) and C FFI Valgrind checks.
//!
//! Run inside `nix develop .#formal`:
//!   - `zig build verify-tla`
//!   - `zig build verify-z3`
//!   - `zig build verify-lean`
//!   - `zig build test-valgrind`

const std = @import("std");
const printReport = @import("logging").report;
const fs = @import("fs_compat");
const sync = @import("sync_compat");
const Shell = @import("shell.zig");
const harness = @import("harness.zig");

const TlaExpect = union(enum) {
    /// Positive proof config: must exit 0 with zero violations.
    pass,
    /// Negative bug config: must exit 11 (TLC deadlock).
    deadlock,
    /// Negative bug config: must exit 12 and report the named invariant violated.
    invariant: []const u8,
    /// Negative bug config: must exit 13 (TLC temporal/liveness violation).
    liveness,
};

const TlaCase = struct {
    spec: []const u8,
    cfg: []const u8,
    expect: TlaExpect,
};

const tla_cases = [_]TlaCase{
    // Current-main proof configs: must succeed (exit 0).
    .{ .spec = "formal/tla/RpcClientSlot.tla", .cfg = "formal/tla/RpcClientSlot_fix_slab.cfg", .expect = .pass },
    .{ .spec = "formal/tla/RpcClientSlot.tla", .cfg = "formal/tla/RpcClientSlot_fix_slab_gen3.cfg", .expect = .pass },
    .{ .spec = "formal/tla/BlockingOpPool.tla", .cfg = "formal/tla/BlockingOpPool_fix.cfg", .expect = .pass },
    // Historical counterexample configs: must fail with the EXACT expected TLC
    // exit code and violation message (syntax/config errors exit 150 and fail!).
    .{ .spec = "formal/tla/RpcClientSlot.tla", .cfg = "formal/tla/RpcClientSlot_bug_safety.cfg", .expect = .{ .invariant = "NoUAF" } },
    .{ .spec = "formal/tla/RpcClientSlot.tla", .cfg = "formal/tla/RpcClientSlot_bug_reset.cfg", .expect = .{ .invariant = "NoResetInFlight" } },
    .{ .spec = "formal/tla/RpcClientSlot.tla", .cfg = "formal/tla/RpcClientSlot_bug_doubleclose.cfg", .expect = .{ .invariant = "NoDoubleClose" } },
    .{ .spec = "formal/tla/RpcClientSlot.tla", .cfg = "formal/tla/RpcClientSlot_bug_hang.cfg", .expect = .deadlock },
    .{ .spec = "formal/tla/RpcClientSlot.tla", .cfg = "formal/tla/RpcClientSlot_bug_uncancelled_pause.cfg", .expect = .deadlock },
    .{ .spec = "formal/tla/BlockingOpPool.tla", .cfg = "formal/tla/BlockingOpPool_bug_close_overtakes.cfg", .expect = .{ .invariant = "NoStaleFdAccess" } },
    .{ .spec = "formal/tla/BlockingOpPool.tla", .cfg = "formal/tla/BlockingOpPool_bug_cancel_unmaps_early.cfg", .expect = .{ .invariant = "NoUseAfterUnmap" } },
    .{ .spec = "formal/tla/BlockingOpPool.tla", .cfg = "formal/tla/BlockingOpPool_bug_deadlock.cfg", .expect = .deadlock },
};

const z3_scripts = [_][]const u8{
    "formal/z3/proof1_huge_page_cache.py",
    "formal/z3/proof2_download_pool_and_blocks.py",
    "formal/z3/proof3_arenas_and_pools.py",
    "formal/z3/proof4_bitfield_and_caps.py",
    "formal/z3/proof5_ledbat_and_layout.py",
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
    const cores = std.Thread.getCpuCount() catch 1;
    const parallel = @min(tla_cases.len, @max(1, @min(4, cores / 2)));
    const workers_per_tlc = @max(1, cores / parallel);
    var workers_buf: [16]u8 = undefined;
    const tlc_workers = try std.fmt.bufPrint(&workers_buf, "{d}", .{workers_per_tlc});

    const State = struct {
        shell: *Shell,
        tlc: []const u8,
        tmp_root: []const u8,
        tlc_workers: []const u8,
        next: std.atomic.Value(usize) = .init(0),
        passed: std.atomic.Value(usize) = .init(0),
        mutex: sync.Mutex = .{},
        first_err: ?anyerror = null,

        fn work(self: *@This()) void {
            var arena_state = std.heap.ArenaAllocator.init(std.heap.page_allocator);
            defer arena_state.deinit();
            const alloc = arena_state.allocator();
            while (true) {
                const idx = self.next.fetchAdd(1, .monotonic);
                if (idx >= tla_cases.len) return;
                const case = tla_cases[idx];
                const metadir = std.fmt.allocPrint(alloc, "{s}/case-{d}", .{ self.tmp_root, idx }) catch |err| {
                    self.recordErr(err);
                    return;
                };
                const argv = [_][]const u8{
                    self.tlc,
                    "-workers",
                    self.tlc_workers,
                    "-cleanup",
                    "-metadir",
                    metadir,
                    "-config",
                    case.cfg,
                    case.spec,
                };
                const result = std.process.run(alloc, self.shell.io, .{
                    .argv = &argv,
                    .environ_map = &self.shell.env,
                    .stdout_limit = .limited(8 * 1024 * 1024),
                    .stderr_limit = .limited(8 * 1024 * 1024),
                }) catch |err| {
                    self.recordErr(err);
                    return;
                };
                const exit_code: ?u8 = switch (result.term) {
                    .exited => |code| code,
                    else => null,
                };
                const verdict = checkTlaResult(case.expect, exit_code, result.stdout);
                if (!verdict.ok) {
                    self.mutex.lock();
                    printReport("FAIL [TLA+ {s}]: {s} ({s}) — {s}\n{s}\n{s}\n", .{
                        if (case.expect == .pass) "proof" else "bug check",
                        case.spec,
                        case.cfg,
                        verdict.reason,
                        result.stdout,
                        result.stderr,
                    });
                    if (self.first_err == null) {
                        self.first_err = if (case.expect == .pass) error.TlaProofFailed else error.TlaCounterexampleMismatch;
                    }
                    self.mutex.unlock();
                    return;
                }
                self.mutex.lock();
                printReport("  pass  {s} ({s})\n", .{ case.cfg, verdict.reason });
                self.mutex.unlock();
                _ = self.passed.fetchAdd(1, .monotonic);
            }
        }

        fn recordErr(self: *@This(), err: anyerror) void {
            self.mutex.lock();
            if (self.first_err == null) self.first_err = err;
            self.mutex.unlock();
        }
    };

    var state: State = .{
        .shell = shell,
        .tlc = tlc,
        .tmp_root = tmp_root,
        .tlc_workers = tlc_workers,
    };
    if (parallel == 1) {
        state.work();
    } else {
        var threads: [tla_cases.len]std.Thread = undefined;
        for (threads[0..parallel]) |*slot| {
            slot.* = try std.Thread.spawn(.{}, State.work, .{&state});
        }
        for (threads[0..parallel]) |slot| slot.join();
    }
    if (state.first_err) |err| return err;
    printReport("TLA+ verification passed: {d}/{d} cases ({d} concurrent TLC workers)\n", .{
        state.passed.load(.monotonic), tla_cases.len, parallel,
    });
}

const TlaVerdict = struct {
    ok: bool,
    reason: []const u8,
};

fn checkTlaResult(expect: TlaExpect, exit_code: ?u8, stdout: []const u8) TlaVerdict {
    const code = exit_code orelse return .{ .ok = false, .reason = "tlc terminated by signal" };
    return switch (expect) {
        .pass => if (code == 0)
            .{ .ok = true, .reason = "proved" }
        else
            .{ .ok = false, .reason = "expected exit 0" },
        .deadlock => if (code == 11 and std.mem.indexOf(u8, stdout, "Deadlock reached.") != null)
            .{ .ok = true, .reason = "deadlock counterexample confirmed" }
        else if (code == 0)
            .{ .ok = false, .reason = "bug check unexpectedly passed" }
        else
            .{ .ok = false, .reason = "expected TLC deadlock exit 11 (not syntax/config error)" },
        .invariant => |inv| blk: {
            var buf: [256]u8 = undefined;
            const needle = std.fmt.bufPrint(&buf, "Invariant {s} is violated.", .{inv}) catch
                break :blk .{ .ok = false, .reason = "invariant name too long" };
            if (code == 12 and std.mem.indexOf(u8, stdout, needle) != null)
                break :blk .{ .ok = true, .reason = "invariant counterexample confirmed" };
            if (code == 0)
                break :blk .{ .ok = false, .reason = "bug check unexpectedly passed" };
            break :blk .{ .ok = false, .reason = "expected TLC invariant exit 12 naming expected invariant" };
        },
        .liveness => if (code == 13 and std.mem.indexOf(u8, stdout, "Temporal properties were violated.") != null)
            .{ .ok = true, .reason = "liveness counterexample confirmed" }
        else if (code == 0)
            .{ .ok = false, .reason = "bug check unexpectedly passed" }
        else
            .{ .ok = false, .reason = "expected TLC liveness exit 13 (not syntax/config error)" },
    };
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

    const cores = std.Thread.getCpuCount() catch 1;
    const parallel = @min(z3_scripts.len, @max(1, cores));

    const State = struct {
        shell: *Shell,
        python: []const u8,
        next: std.atomic.Value(usize) = .init(0),
        passed: std.atomic.Value(usize) = .init(0),
        mutex: sync.Mutex = .{},
        first_err: ?anyerror = null,

        fn work(self: *@This()) void {
            var arena_state = std.heap.ArenaAllocator.init(std.heap.page_allocator);
            defer arena_state.deinit();
            const alloc = arena_state.allocator();
            while (true) {
                const idx = self.next.fetchAdd(1, .monotonic);
                if (idx >= z3_scripts.len) return;
                const script = z3_scripts[idx];
                const result = std.process.run(alloc, self.shell.io, .{
                    .argv = &.{ self.python, script },
                    .environ_map = &self.shell.env,
                    .stdout_limit = .limited(8 * 1024 * 1024),
                    .stderr_limit = .limited(8 * 1024 * 1024),
                }) catch |err| {
                    self.recordErr(err);
                    return;
                };
                const ok = switch (result.term) {
                    .exited => |code| code == 0,
                    else => false,
                };
                if (!ok) {
                    self.mutex.lock();
                    printReport("FAIL [Z3]: {s}\n{s}\n{s}\n", .{ script, result.stdout, result.stderr });
                    if (self.first_err == null) self.first_err = error.CommandFailed;
                    self.mutex.unlock();
                    return;
                }
                self.mutex.lock();
                printReport("  pass  {s}\n", .{script});
                self.mutex.unlock();
                _ = self.passed.fetchAdd(1, .monotonic);
            }
        }

        fn recordErr(self: *@This(), err: anyerror) void {
            self.mutex.lock();
            if (self.first_err == null) self.first_err = err;
            self.mutex.unlock();
        }
    };

    var state: State = .{ .shell = shell, .python = python };
    if (parallel == 1) {
        state.work();
    } else {
        var threads: [z3_scripts.len]std.Thread = undefined;
        for (threads[0..parallel]) |*slot| {
            slot.* = try std.Thread.spawn(.{}, State.work, .{&state});
        }
        for (threads[0..parallel]) |slot| slot.join();
    }
    if (state.first_err) |err| return err;
    printReport("Z3 verification passed: {d}/{d} scripts ({d} parallel)\n", .{
        state.passed.load(.monotonic), z3_scripts.len, parallel,
    });
}

pub fn runLean(shell: *Shell, args: []const []const u8) !void {
    if (args.len > 0) return error.InvalidArgument;
    const lake = (try harness.findExecutable(shell, "lake")) orelse {
        printReport("error: `lake` is not on PATH; run inside `nix develop .#formal`\n", .{});
        return error.MissingTool;
    };
    _ = (try harness.findExecutable(shell, "lean")) orelse {
        printReport("error: `lean` is not on PATH; run inside `nix develop .#formal`\n", .{});
        return error.MissingTool;
    };

    // 1. Validate provenance headers on all Lean modules under formal/lean/Varuna/.
    const prov_count = try validateLeanProvenance(shell);
    printReport("  pass  provenance headers ({d} Lean modules mapped to live Zig files & symbols)\n", .{prov_count});

    // 2. Build & kernel-check every module via Lake (pure stdlib, offline).
    const build_res = try shell.execCapture(&.{ lake, "-d", "formal/lean", "build" }, .{});
    defer build_res.deinit(shell.allocator);
    printReport("  pass  formal/lean (lake build)\n", .{});

    // 3. Enforce zero-`sorry` and standard-axioms-only across every top-level theorem.
    const axioms_res = try shell.execCapture(&.{ lake, "-d", "formal/lean", "env", "lean", "formal/lean/CheckAxioms.lean" }, .{});
    defer axioms_res.deinit(shell.allocator);
    const checked_theorems = verifyAxiomsOutput(axioms_res.stdout) catch |err| {
        printReport("FAIL [Lean axiom audit]: {s}\n{s}\n", .{ @errorName(err), axioms_res.stdout });
        return err;
    };
    printReport("  pass  formal/lean/CheckAxioms.lean ({d} theorems, 0 sorry, standard axioms only)\n", .{checked_theorems});
    printReport("Lean 4 verification passed\n", .{});
}

/// Walks `formal/lean/Varuna/` recursively and validates that every `.lean`
/// module begins with a `-- @provenance:` header referencing existing Zig files
/// and symbols present in those files.
fn validateLeanProvenance(shell: *Shell) !usize {
    const arena = shell.arena.allocator();
    var files: std.ArrayList([]const u8) = .empty;
    collectLeanFiles(arena, "formal/lean/Varuna", &files) catch |err| switch (err) {
        error.FileNotFound => return 0,
        else => return err,
    };
    for (files.items) |lean_path| {
        const text = try fs.cwd().readFileAlloc(arena, lean_path, 4 * 1024 * 1024);
        if (hasUserAxiomDecl(text)) {
            printReport("FAIL [Lean axioms]: {s} contains a user `axiom` declaration\n", .{lean_path});
            return error.LeanProofUsesCustomAxiom;
        }
        const prov = parseProvenance(text) orelse {
            printReport("FAIL [Lean provenance]: {s} is missing `-- @provenance: commit=... files=[...] symbols=[...]`\n", .{lean_path});
            return error.MissingProvenance;
        };
        var combined: std.ArrayList(u8) = .empty;
        var file_it = std.mem.tokenizeAny(u8, prov.files, ", ");
        var file_count: usize = 0;
        while (file_it.next()) |src_path| {
            file_count += 1;
            const src_text = fs.cwd().readFileAlloc(arena, src_path, 8 * 1024 * 1024) catch {
                printReport("FAIL [Lean provenance]: {s} cites missing Zig file `{s}`\n", .{ lean_path, src_path });
                return error.MissingProvenanceFile;
            };
            try combined.appendSlice(arena, src_text);
            try combined.append(arena, '\n');
        }
        if (file_count == 0) {
            printReport("FAIL [Lean provenance]: {s} has empty `files=[]`\n", .{lean_path});
            return error.MissingProvenanceFile;
        }
        var sym_it = std.mem.tokenizeAny(u8, prov.symbols, ", ");
        while (sym_it.next()) |raw_sym| {
            const sym = if (std.mem.lastIndexOfScalar(u8, raw_sym, '.')) |dot| raw_sym[dot + 1 ..] else raw_sym;
            if (sym.len == 0) continue;
            if (std.mem.indexOf(u8, combined.items, sym) == null) {
                printReport("FAIL [Lean provenance]: {s} cites symbol `{s}` not found in [{s}]\n", .{ lean_path, raw_sym, prov.files });
                return error.MissingProvenanceSymbol;
            }
        }
    }
    return files.items.len;
}

fn collectLeanFiles(arena: std.mem.Allocator, dir_path: []const u8, out: *std.ArrayList([]const u8)) !void {
    var dir = try fs.cwd().openDir(dir_path, .{ .iterate = true });
    defer dir.close();
    var it = dir.iterate();
    while (try it.next()) |entry| {
        const child = try fs.path.join(arena, &.{ dir_path, entry.name });
        if (entry.kind == .directory) {
            try collectLeanFiles(arena, child, out);
        } else if (entry.kind == .file and std.mem.endsWith(u8, entry.name, ".lean")) {
            try out.append(arena, child);
        }
    }
}

const Provenance = struct {
    commit: []const u8,
    files: []const u8,
    symbols: []const u8,
};

fn parseProvenance(text: []const u8) ?Provenance {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \t\r");
        const prefix = "-- @provenance:";
        if (!std.mem.startsWith(u8, line, prefix)) continue;
        const rest = std.mem.trim(u8, line[prefix.len..], " \t");
        const commit = extractField(rest, "commit=", " ") orelse return null;
        const files = extractBracketField(rest, "files=[") orelse return null;
        const symbols = extractBracketField(rest, "symbols=[") orelse return null;
        if (commit.len == 0) return null;
        return .{ .commit = commit, .files = files, .symbols = symbols };
    }
    return null;
}

fn extractField(haystack: []const u8, key: []const u8, delim: []const u8) ?[]const u8 {
    const start = (std.mem.indexOf(u8, haystack, key) orelse return null) + key.len;
    const tail = haystack[start..];
    const end = std.mem.indexOfAny(u8, tail, delim) orelse tail.len;
    return tail[0..end];
}

fn extractBracketField(haystack: []const u8, key: []const u8) ?[]const u8 {
    const start = (std.mem.indexOf(u8, haystack, key) orelse return null) + key.len;
    const tail = haystack[start..];
    const end = std.mem.indexOfScalar(u8, tail, ']') orelse return null;
    return tail[0..end];
}

fn hasUserAxiomDecl(text: []const u8) bool {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trimStart(u8, raw_line, " \t");
        if (std.mem.startsWith(u8, line, "axiom ") or
            std.mem.startsWith(u8, line, "private axiom ") or
            std.mem.startsWith(u8, line, "protected axiom "))
        {
            return true;
        }
    }
    return false;
}

/// Checks `#print axioms` output from `CheckAxioms.lean` (supporting multi-line
/// bracketed axiom lists emitted by Lean 4.29+).
/// Accepts only Lean's standard core axioms (`propext`, `Classical.choice`, `Quot.sound`)
/// plus built-in `bv_decide` LRAT reflection axioms (`._native.bv_decide.ax_`,
/// `Lean.ofReduceBool`, `Lean.trustCompiler`). Rejects `sorryAx` and custom axioms.
fn verifyAxiomsOutput(stdout: []const u8) !usize {
    var count: usize = 0;
    var pos: usize = 0;
    const no_ax = "does not depend on any axioms";
    const dep_ax = "depends on axioms: [";
    while (pos < stdout.len) {
        const next_no = std.mem.indexOfPos(u8, stdout, pos, no_ax);
        const next_dep = std.mem.indexOfPos(u8, stdout, pos, dep_ax);
        if (next_no == null and next_dep == null) break;
        const pick_no = if (next_no) |a| (if (next_dep) |b| a < b else true) else false;
        if (pick_no) {
            count += 1;
            pos = next_no.? + no_ax.len;
            continue;
        }
        const list_start = next_dep.? + dep_ax.len;
        const close = std.mem.indexOfScalarPos(u8, stdout, list_start, ']') orelse return error.MalformedAxiomOutput;
        const list = stdout[list_start..close];
        var it = std.mem.tokenizeAny(u8, list, ", \t\r\n");
        while (it.next()) |ax| {
            if (std.mem.eql(u8, ax, "sorryAx")) return error.LeanProofUsesSorry;
            const allowed = std.mem.eql(u8, ax, "propext") or
                std.mem.eql(u8, ax, "Classical.choice") or
                std.mem.eql(u8, ax, "Quot.sound") or
                std.mem.eql(u8, ax, "Lean.ofReduceBool") or
                std.mem.eql(u8, ax, "Lean.trustCompiler") or
                std.mem.indexOf(u8, ax, "._native.bv_decide.ax_") != null;
            if (!allowed) return error.LeanProofUsesCustomAxiom;
        }
        count += 1;
        pos = close + 1;
    }
    if (count == 0) return error.NoAxiomsChecked;
    return count;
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

test "checkTlaResult rejects syntax errors and wrong invariants on bug configs" {
    try std.testing.expect(checkTlaResult(.pass, 0, "").ok);
    try std.testing.expect(!checkTlaResult(.pass, 12, "Error: Invariant NoUAF is violated.").ok);
    try std.testing.expect(checkTlaResult(.{ .invariant = "NoUAF" }, 12, "Error: Invariant NoUAF is violated.").ok);
    // Syntax error (exit 150) must NEVER pass as a confirmed counterexample.
    try std.testing.expect(!checkTlaResult(.{ .invariant = "NoUAF" }, 150, "Parsing error").ok);
    try std.testing.expect(!checkTlaResult(.{ .invariant = "NoUAF" }, 12, "Error: Invariant TypeOK is violated.").ok);
    try std.testing.expect(checkTlaResult(.deadlock, 11, "Error: Deadlock reached.").ok);
    try std.testing.expect(!checkTlaResult(.deadlock, 150, "Config error").ok);
    try std.testing.expect(checkTlaResult(.liveness, 13, "Error: Temporal properties were violated.").ok);
}

test "parseProvenance extracts commit, files, and symbols" {
    const header =
        \\-- @provenance: commit=c932d447 files=[src/io/io_interface.zig, src/io/real_io.zig] symbols=[Completion, closeSocket]
        \\namespace Varuna
    ;
    const prov = parseProvenance(header).?;
    try std.testing.expectEqualStrings("c932d447", prov.commit);
    try std.testing.expectEqualStrings("src/io/io_interface.zig, src/io/real_io.zig", prov.files);
    try std.testing.expectEqualStrings("Completion, closeSocket", prov.symbols);
    try std.testing.expectEqual(@as(?Provenance, null), parseProvenance("namespace Varuna\n"));
}

test "verifyAxiomsOutput accepts standard axioms and rejects sorry or custom axioms" {
    const good =
        \\'Varuna.foo' does not depend on any axioms
        \\'Varuna.bar' depends on axioms: [propext, Classical.choice, Quot.sound]
        \\'Varuna.bv' depends on axioms: [propext,
        \\ Classical.choice,
        \\ Varuna.UtpSeq.seqLessThan_window_iff._native.bv_decide.ax_1_5]
    ;
    try std.testing.expectEqual(@as(usize, 3), try verifyAxiomsOutput(good));
    try std.testing.expectError(error.LeanProofUsesSorry, verifyAxiomsOutput("'Varuna.bad' depends on axioms: [propext, sorryAx]"));
    try std.testing.expectError(error.LeanProofUsesCustomAxiom, verifyAxiomsOutput("'Varuna.bad' depends on axioms: [propext, Varuna.cheat]"));
    try std.testing.expectError(error.NoAxiomsChecked, verifyAxiomsOutput(""));
    try std.testing.expect(hasUserAxiomDecl("  axiom bad : False\n"));
    try std.testing.expect(!hasUserAxiomDecl("-- axiom in comment\ntheorem ok : True := trivial\n"));
}
