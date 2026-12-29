const std = @import("std");
const builtin = @import("builtin");
const boringssl = @import("build/boringssl.zig");
const cares = @import("build/cares.zig");
const prebuilt_deps = @import("build/prebuilt_deps.zig");
const tui = @import("build/tui.zig");
const dist = @import("build/dist.zig");
const compile_all = @import("build/compile_all.zig");
const properties = @import("build/properties.zig");
const test_binaries = @import("build/test_binaries.zig");

const package_version = @import("build.zig.zon").version;

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    if (target.result.os.tag == .macos and target.result.cpu.arch == .x86_64) {
        std.log.err("Intel macOS (x86_64-macos) is not a supported Varuna target. Use aarch64-macos on Apple silicon.", .{});
        std.process.exit(1);
    }
    const optimize = b.standardOptimizeOption(.{});
    const dist_build = b.option(bool, "dist-build", "Install only distribution programs (set by the dist step)") orelse false;
    if (!dist_build) dist.add(b);
    const linkage: ?std.builtin.LinkMode = if (dist_build and target.result.os.tag == .linux) .static else null;

    const sqlite_mode: SqliteMode = b.option(
        SqliteMode,
        "sqlite",
        "SQLite linking strategy: 'system' uses the host/dev shell, 'bundled' uses vendor/sqlite/sqlite3.c, 'amalgamation' uses a pinned upstream release",
    ) orelse if (dist_build) .amalgamation else .system;

    // Preserve old build flags as defaults for the same runtime resolver.
    const selection = b.option(
        enum { linux, varlink, c_ares, threadpool },
        "dns",
        "DNS: 'linux' (default on Linux, set network.dns at startup) or 'threadpool' (default elsewhere). Legacy 'varlink' and 'c_ares' select Linux with auto or c_ares as the default.",
    );
    const dns_backend: DnsBackend = if (selection) |choice| switch (choice) {
        .threadpool => .threadpool,
        else => .linux,
    } else if (target.result.os.tag == .linux) .linux else .threadpool;

    // ── IO backend selection ──────────────────────────────────
    //
    // Picks the kernel IO primitive (readiness layer) AND the file-I/O
    // strategy for the daemon's event loop. The two are independent axes:
    // for each readiness backend we have a POSIX (`pread`/`pwrite` on a
    // thread pool) and an mmap (memcpy + msync) variant, plus the in-process
    // SimIO simulator promoted to a top-level option for test builds.
    //
    // - `io_uring` (default on Linux ≥5.10): production proactor via
    //   `src/io/real_io.zig`.
    // - `epoll_posix`: Linux epoll readiness + POSIX file ops via
    //   `src/io/epoll_posix_io.zig`. Sockets + timers + cancel implemented;
    //   file ops require the worker thread pool follow-up.
    // - `epoll_mmap`: Linux epoll readiness + mmap-backed file I/O via
    //   `src/io/epoll_mmap_io.zig`. Scaffold today (see commit 2 of the
    //   bifurcation work for the full implementation).
    // - kqueue_posix / kqueue_mmap: macOS and BSD implementations using
    //   kqueue readiness with POSIX or mmap file operations.
    // - `sim`: in-process SimIO simulator. Resolves `RealIO` to `SimIO` for
    //   tests that exercise the comptime selector itself.
    //
    // Daemon callers reach the chosen backend through `src/io/backend.zig`.
    // After the daemon-rewire on 2026-04-28, the daemon binary now compiles
    // under all five production backends — the previous gating that produced
    // only the IO module + tests under non-io_uring flags is gone. Only
    // `-Dio=sim` still skips the daemon install, since the simulator is for
    // tests and isn't a meaningful production target.
    const io_backend = b.option(
        IoBackend,
        "io",
        "IO backend: 'io_uring' (default, except on macOS; full daemon), 'epoll_posix' (Linux readiness + POSIX file ops thread pool), 'epoll_mmap' (Linux readiness + mmap file I/O; a disk error can kill the whole daemon with SIGBUS), 'kqueue_posix' (default on macOS) / 'kqueue_mmap' (macOS/BSD; the mmap one has the same SIGBUS risk), 'sim' (in-process SimIO for test builds — daemon install skipped). All non-sim backends produce a working daemon binary backed by the chosen IO implementation.",
    ) orelse if (target.result.os.tag == .macos) IoBackend.kqueue_posix else IoBackend.io_uring;

    const cares_mode = b.option(
        CaresMode,
        "cares",
        "c-ares linking strategy for the Linux resolver: 'system' links the system libcares, 'bundled' compiles from vendor/c-ares/. Default: 'bundled', except native debug builds use $VARUNA_DEBUG_CARES when set",
    ) orelse defaultCaresMode(b, target, optimize, dist_build);

    const llhttp_mode = b.option(
        LlhttpMode,
        "llhttp",
        "llhttp linking strategy: 'system' links the system libllhttp, 'bundled' compiles the pinned llhttp package. Default: 'bundled', except native debug builds use $VARUNA_DEBUG_LLHTTP when set",
    ) orelse defaultLlhttpMode(b, target, optimize, dist_build);

    const tls_backend = b.option(
        TlsBackend,
        "tls",
        "TLS backend: 'boringssl' compiles vendored BoringSSL, 'system_boringssl' links libssl/libcrypto from the host/dev shell, 'none' disables TLS. Default: 'boringssl', except that native debug builds use $VARUNA_DEBUG_TLS when it is set (the Nix dev shells set it to 'system_boringssl')",
    ) orelse defaultTlsBackend(b, target, optimize, dist_build);

    const prebuilt = prebuilt_deps.resolve(b, target, optimize, dist_build);
    const sim_cares_prefix = prebuilt_deps.resolveSimCaresPrefix(b, target, optimize, dist_build);

    const crypto_backend = b.option(
        CryptoBackend,
        "crypto",
        "Cryptographic algorithm backend: 'varuna' uses our SHA-1 with hardware acceleration (default), 'stdlib' uses Zig std.crypto, 'boringssl' uses vendored BoringSSL",
    ) orelse .varuna;

    // Validate: -Dcrypto=boringssl requires a BoringSSL-backed TLS mode so
    // the BoringSSL headers/libraries are available to src/crypto/boringssl.zig.
    if (crypto_backend == .boringssl and !tls_backend.hasBoringSsl()) {
        @panic("-Dcrypto=boringssl requires -Dtls=boringssl or -Dtls=system_boringssl");
    }

    // ── Build options module (dns backend + tls backend + crypto backend + io backend) ─
    const build_options = b.addOptions();
    build_options.addOption(DnsBackend, "dns_backend", dns_backend);
    build_options.addOption(bool, "default_cares", selection == .c_ares);
    build_options.addOption(TlsBackend, "tls_backend", tls_backend);
    build_options.addOption(CryptoBackend, "crypto_backend", crypto_backend);
    build_options.addOption(IoBackend, "io_backend", io_backend);
    build_options.addOption([]const u8, "version", package_version);

    const toml_dep = b.dependency("toml", .{
        .target = target,
        .optimize = optimize,
    });
    const toml_mod = toml_dep.module("toml");
    const posix_compat_mod = b.addModule("posix_compat", .{
        .root_source_file = b.path("src/runtime/posix_compat.zig"),
        .target = target,
        .link_libc = true,
    });
    const posix_compat_import = [_]std.Build.Module.Import{
        .{ .name = "posix_compat", .module = posix_compat_mod },
    };
    const net_compat_mod = b.addModule("net_compat", .{
        .root_source_file = b.path("src/net/std_net_compat.zig"),
        .target = target,
        .imports = &posix_compat_import,
        .link_libc = true,
    });
    const sync_compat_mod = b.addModule("sync_compat", .{
        .root_source_file = b.path("src/runtime/sync_compat.zig"),
        .target = target,
        .imports = &posix_compat_import,
    });
    const fs_compat_mod = b.addModule("fs_compat", .{
        .root_source_file = b.path("src/runtime/fs_compat.zig"),
        .target = target,
        .imports = &posix_compat_import,
    });
    const thread_compat_mod = b.addModule("thread_compat", .{
        .root_source_file = b.path("src/runtime/thread_compat.zig"),
        .target = target,
        .imports = &posix_compat_import,
    });

    // The C compiler's view of structs that we share with C code, so that no
    // layout is written down in Zig.
    const system_c_mod = translateHeader(b, "system", target, optimize).createModule();

    // Also used by the command-line harnesses and the isolated TUI PTY harness package.
    const logging_mod = b.addModule("logging", .{
        .root_source_file = b.path("src/logging.zig"),
        .target = target,
        .optimize = optimize,
    });
    const compat_import = [_]std.Build.Module.Import{
        .{ .name = "logging", .module = logging_mod },
        .{ .name = "system_c", .module = system_c_mod },
        .{ .name = "net_compat", .module = net_compat_mod },
        .{ .name = "sync_compat", .module = sync_compat_mod },
        .{ .name = "fs_compat", .module = fs_compat_mod },
        .{ .name = "posix_compat", .module = posix_compat_mod },
        .{ .name = "thread_compat", .module = thread_compat_mod },
    };

    // ── Shared library module ─────────────────────────────
    const varuna_mod = b.addModule("varuna", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .link_libc = true,
        .link_libcpp = tls_backend == .system_boringssl,
        .imports = &.{
            .{ .name = "logging", .module = logging_mod },
            .{ .name = "toml", .module = toml_mod },
            .{ .name = "system_c", .module = system_c_mod },
            .{ .name = "net_compat", .module = net_compat_mod },
            .{ .name = "sync_compat", .module = sync_compat_mod },
            .{ .name = "fs_compat", .module = fs_compat_mod },
            .{ .name = "posix_compat", .module = posix_compat_mod },
            .{ .name = "thread_compat", .module = thread_compat_mod },
            .{ .name = "build_options", .module = build_options.createModule() },
        },
    });

    addSqlite(b, varuna_mod, sqlite_mode);
    const llhttp_dep = b.dependency("llhttp", .{});
    const llhttp_target: LlhttpTarget = switch (llhttp_mode) {
        .system => .system,
        .bundled => if (prebuilt.llhttp) |arch|
            .{ .prebuilt = arch }
        else
            .{ .library = .{
                .lib = prebuilt_deps.createLlhttpLibrary(b, llhttp_dep, target, optimize),
                .include_path = llhttp_dep.path("include"),
            } },
    };
    const llhttp_c = translateHeader(b, "llhttp", target, optimize);
    switch (llhttp_target) {
        .system => llhttp_c.linkSystemLibrary("llhttp", .{}),
        .prebuilt => |arch| for (arch.include_paths) |inc| llhttp_c.addIncludePath(.{ .cwd_relative = inc }),
        .library => |lib| llhttp_c.addIncludePath(lib.include_path),
    }
    const http_bindings = llhttp_c.createModule();
    addLlhttp(varuna_mod, llhttp_target, http_bindings);

    if (dns_backend == .linux) {
        const cares_target: CaresTarget = switch (cares_mode) {
            .system => .system,
            .bundled => if (prebuilt.cares) |arch|
                .{ .prebuilt = arch }
            else
                .{ .bundled = cares.create(b, target, optimize, .os) },
        };
        addCares(b, varuna_mod, cares_target, target, optimize);
    }

    // ── BoringSSL linking ───────────────────────────────────
    const use_prebuilt_boringssl = tls_backend == .boringssl and prebuilt.boringssl != null;
    if (crypto_backend == .boringssl) {
        const boringssl_c = translateHeader(b, "boringssl", target, optimize);
        // A system BoringSSL is found the same way as its libraries.
        if (use_prebuilt_boringssl) {
            for (prebuilt.boringssl.?.include_paths) |inc| boringssl_c.addIncludePath(.{ .cwd_relative = inc });
        } else if (tls_backend == .boringssl) {
            boringssl_c.addIncludePath(b.path("vendor/boringssl/include"));
        }
        varuna_mod.addImport("boringssl_c", boringssl_c.createModule());
    }
    switch (tls_backend) {
        .boringssl => {
            if (prebuilt.boringssl) |arch| {
                arch.link(varuna_mod);
            } else {
                const boringssl_libs = boringssl.create(
                    b,
                    b.path("vendor/boringssl"),
                    target,
                    optimize,
                );
                // Link all three BoringSSL libraries into the varuna module.
                varuna_mod.linkLibrary(boringssl_libs.bcm);
                varuna_mod.linkLibrary(boringssl_libs.crypto);
                varuna_mod.linkLibrary(boringssl_libs.ssl);
                varuna_mod.addIncludePath(boringssl_libs.include_path);
            }
        },
        .system_boringssl => {
            // OpenSSL owns the libssl/libcrypto pkg-config names, so pkg-config
            // would link OpenSSL. Search library paths instead.
            varuna_mod.linkSystemLibrary("ssl", .{ .use_pkg_config = .no });
            varuna_mod.linkSystemLibrary("crypto", .{ .use_pkg_config = .no });
        },
        .none => {},
    }

    const varuna_import = [_]std.Build.Module.Import{
        .{ .name = "logging", .module = logging_mod },
        .{ .name = "varuna", .module = varuna_mod },
        .{ .name = "net_compat", .module = net_compat_mod },
        .{ .name = "sync_compat", .module = sync_compat_mod },
        .{ .name = "fs_compat", .module = fs_compat_mod },
        .{ .name = "posix_compat", .module = posix_compat_mod },
        .{ .name = "thread_compat", .module = thread_compat_mod },
    };

    // The daemon (varuna), its client (varuna-ctl) and varuna-tools run on any
    // backend that the target system has. The simulator is only for tests.
    const build_programs = switch (io_backend) {
        .io_uring, .epoll_posix, .epoll_mmap => target.result.os.tag == .linux,
        .kqueue_posix, .kqueue_mmap => target.result.os.tag == .macos,
        .sim => false,
    };

    // varuna-perf measures io_uring itself (`src/perf/workloads.zig`), so it
    // builds only with that backend.
    const build_perf_workload = io_backend == .io_uring;

    // ── varuna (daemon) ───────────────────────────────────
    const daemon_exe = b.addExecutable(.{
        .name = "varuna",
        .linkage = linkage,
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &varuna_import,
        }),
    });
    // DhtEngine + EventLoop on main()'s stack together exceed the default 8 MB stack.
    // DHT routing table (160 buckets × 8 nodes × ~144 bytes = ~182 KB), 16 concurrent
    // Lookup tables (each with 256-peer buffer = ~42 KB, total ~672 KB), and 256
    // pending queries (~42 KB) = ~896 KB for DhtEngine alone.  Combined with other
    // stack frames (getaddrinfo in glibc can use 1-4 MB), 8 MB is insufficient.
    daemon_exe.stack_size = 32 * 1024 * 1024; // 32 MB
    if (build_programs) b.installArtifact(daemon_exe);

    // ── varuna-ctl (CLI client) ───────────────────────────
    const ctl_exe = b.addExecutable(.{
        .name = "varuna-ctl",
        .linkage = linkage,
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/ctl/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &varuna_import,
        }),
    });
    if (build_programs) b.installArtifact(ctl_exe);

    // ── varuna-tools (standalone utilities) ────────────────
    const tools_exe = b.addExecutable(.{
        .name = "varuna-tools",
        .linkage = linkage,
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/tools/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &varuna_import,
        }),
    });
    if (build_programs) b.installArtifact(tools_exe);

    const test_filters = b.option(
        []const []const u8,
        "test-filter",
        "Run only tests whose name contains this text (repeatable)",
    ) orelse &.{};

    // ── varuna-tui (terminal client) ──────────────────────
    // The nested `-Dtui=...` build must use the same backends, especially TLS.
    const tui_forward_args = [_][]const u8{
        b.fmt("-Dtls={t}", .{tls_backend}),
        b.fmt("-Dcrypto={t}", .{crypto_backend}),
        b.fmt("-Dio={t}", .{io_backend}),
        b.fmt("-Dsqlite={t}", .{sqlite_mode}),
        b.fmt("-Dcares={t}", .{cares_mode}),
        b.fmt("-Dllhttp={t}", .{llhttp_mode}),
        b.fmt("-Ddns={s}", .{if (selection) |s| @tagName(s) else if (target.result.os.tag == .linux) "linux" else "threadpool"}),
    };
    const tui_checks = tui.add(b, .{
        .target = target,
        .optimize = optimize,
        .linkage = linkage,
        .varuna_import = &varuna_import,
        .daemon = daemon_exe,
        .tools = tools_exe,
        .test_filters = test_filters,
        .forward_args = &tui_forward_args,
    });

    if (dist_build) return;

    // ── varuna-automation (Zig replacement for repo shell scripts) ──
    //
    // This binary is intentionally isolated from the varuna module and the
    // daemon IO abstraction. It is repository automation code: process
    // orchestration, fixture generation, local swarm runs, and real-torrent
    // perf harnesses. Blocking stdlib I/O is acceptable here.
    const automation_exe = b.addExecutable(.{
        .name = "varuna-automation",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/automation/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &compat_import,
        }),
    });
    automation_exe.root_module.addOptions("build_options", build_options);
    b.installArtifact(automation_exe);

    // ── Run targets ───────────────────────────────────────
    // The `run` step is only meaningful when the daemon is built.
    if (build_programs) {
        const run_step = b.step("run", "Run the varuna daemon");
        const run_cmd = b.addRunArtifact(daemon_exe);
        run_cmd.step.dependOn(b.getInstallStep());
        run_cmd.addPassthruArgs();
        run_step.dependOn(&run_cmd.step);
    }

    // ── Tests ─────────────────────────────────────────────
    const skip_properties = b.option(
        bool,
        "skip-properties",
        "Skip property tests inside `zig build test` (used by `verify`, which runs `test-properties` separately with more cases)",
    ) orelse false;
    const test_jobs = b.option(
        usize,
        "test-jobs",
        "Parallel worker processes for unfiltered test binaries (0 = auto up to 8, 1 = serial direct runner)",
    ) orelse 0;
    const is_filtered = test_filters.len > 0;

    const mod_tests = b.addTest(.{ .root_module = varuna_mod, .filters = test_filters });
    const run_mod_step: *std.Build.Step = if (!is_filtered and test_jobs != 1)
        addParallelTestRun(b, automation_exe, "src.root", mod_tests, test_jobs)
    else
        &b.addRunArtifact(mod_tests).step;

    const test_unit_step = b.step("test-unit", "Run inline unit tests in src/ only (parallel when unfiltered; supports -Dtest-filter)");
    test_unit_step.dependOn(run_mod_step);

    const test_step = b.step("test", "Run the full test suite (or filtered src/ + tests/ when -Dtest-filter is set)");
    const test_extra_step = b.step(
        "test-extra",
        "Run secondary checks of zig build test not in test-fast: automation, ctl, kqueue, mutants --check, properties, and sim-daemon",
    );

    // Every file in `tests/`, in one program. The per-file steps below exist for
    // focused runs and are not part of the full suite.
    const combined_tests = b.addTest(.{
        .name = "integration-tests",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/all.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &varuna_import,
        }),
        .filters = test_filters,
    });
    // A few seeds in the full suite, and many in the step of their own.
    const sim_first_seed = b.option(u64, "sim-first-seed", "First seed of the executor simulations") orelse 0;
    const sim_seeds = b.option(u64, "sim-seeds", "Number of seeds of the executor simulations");
    const sim_verbose = b.option(bool, "sim-verbose", "Print each seed of the executor simulations") orelse false;
    const few_seeds = b.addOptions();
    const many_seeds = b.addOptions();
    for ([_]*std.Build.Step.Options{ few_seeds, many_seeds }, [_]u64{ 10, 500 }) |sim_options, seeds| {
        sim_options.addOption(u64, "first_seed", sim_first_seed);
        sim_options.addOption(u64, "seeds", sim_seeds orelse seeds);
        sim_options.addOption(bool, "verbose", sim_verbose);
    }
    combined_tests.root_module.addOptions("sim_options", few_seeds);
    const sim_executor_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/sim_executors_test.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &varuna_import,
        }),
        .filters = test_filters,
    });
    sim_executor_tests.root_module.addOptions("sim_options", many_seeds);
    const test_sim_executors_step = b.step("test-sim-executors", "Simulate HTTP, UDP, DNS and metadata requests with many seeds");
    test_sim_executors_step.dependOn(&b.addRunArtifact(sim_executor_tests).step);

    const run_combined_step: *std.Build.Step = if (!is_filtered and test_jobs != 1)
        addParallelTestRun(b, automation_exe, "tests.all", combined_tests, test_jobs)
    else blk: {
        const run_combined = b.addRunArtifact(combined_tests);
        run_combined.setCwd(b.path("."));
        break :blk &run_combined.step;
    };
    const test_int_step = b.step("test-int", "Run combined integration tests in tests/all.zig only (parallel when unfiltered; supports -Dtest-filter)");
    test_int_step.dependOn(run_combined_step);
    const test_fast_step = b.step("test-fast", "Run src/ unit tests and tests/all.zig without property tests or whole-daemon simulation");
    test_fast_step.dependOn(run_mod_step);
    test_fast_step.dependOn(run_combined_step);
    // Unfiltered `test` is the exact shared-step union `test-fast` + `test-extra`.
    // Filtered `-Dtest-filter=...` runs only filtered `src/` + `tests/all.zig`.
    test_step.dependOn(test_fast_step);
    if (!is_filtered) test_step.dependOn(test_extra_step);

    // Zero-recompile runtime-filtered test steps (`zig build test-rt -- <substr>...`).
    // Reuse the unfiltered `mod_tests` and `combined_tests` binaries when
    // `-Dtest-filter` is not set so changing runtime filters adds 0 MB to `.zig-cache`.
    const rt_mod_tests = if (!is_filtered) mod_tests else b.addTest(.{ .root_module = varuna_mod });
    const rt_combined_tests = if (!is_filtered) combined_tests else blk: {
        const t = b.addTest(.{
            .name = "integration-tests",
            .root_module = combined_tests.root_module,
        });
        break :blk t;
    };
    b.step("test-unit-rt", "Run src/ unit tests with zero-recompile runtime filters (`-- <substr>...`)")
        .dependOn(addRuntimeFilterTestRun(b, automation_exe, &.{.{ .label = "src.root", .artifact = rt_mod_tests }}, test_jobs));
    b.step("test-int-rt", "Run tests/all.zig with zero-recompile runtime filters (`-- <substr>...`)")
        .dependOn(addRuntimeFilterTestRun(b, automation_exe, &.{.{ .label = "tests.all", .artifact = rt_combined_tests }}, test_jobs));
    b.step("test-rt", "Run src/ + tests/all.zig with zero-recompile runtime filters (`-- <substr>...`)")
        .dependOn(addRuntimeFilterTestRun(b, automation_exe, &.{
        .{ .label = "src.root", .artifact = rt_mod_tests },
        .{ .label = "tests.all", .artifact = rt_combined_tests },
    }, test_jobs));

    // Phase 2 importer tests use synthetic files and SQLite only. Keeping a
    // focused target lets safety-sensitive importer changes run without
    // starting the broader suite's local daemon/network fixtures.
    const importer_tests = b.addTest(.{
        .name = "importer-tests",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/all.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &varuna_import,
        }),
        .filters = &.{ "offline ", "qbittorrent single file ready torrent" },
    });
    importer_tests.root_module.addOptions("sim_options", few_seeds);
    const test_importer_step = b.step("test-importer", "Run synthetic offline collection importer tests only");
    test_importer_step.dependOn(&b.addRunArtifact(importer_tests).step);
    properties.add(b, .{
        .target = target,
        .optimize = optimize,
        .varuna_import = &varuna_import,
        .test_filters = test_filters,
        .test_step = if (skip_properties) null else test_extra_step,
        .automation_exe = automation_exe,
        .test_jobs = test_jobs,
    });

    // The SHA-1 assembly and its CPU detection depend on the optimize mode, on
    // whether libc is linked, and on the CPU features the compiler may assume.
    // Twelve builds, so not part of `test`, which covers the default combination.
    if (target.result.cpu.arch == .aarch64) {
        const test_sha1_step = b.step("test-sha1-aarch64", "Run SHA-1 tests across optimize modes, libc linkage and CPU baselines");
        var baseline_query = target.query;
        baseline_query.cpu_model = .baseline;
        baseline_query.cpu_features_add = .empty;
        const sha1_targets = [_]std.Build.ResolvedTarget{ target, b.resolveTargetQuery(baseline_query) };
        for (sha1_targets) |sha1_target| {
            for ([_]std.builtin.OptimizeMode{ .Debug, .ReleaseSafe, .ReleaseFast }) |mode| {
                for ([_]bool{ true, false }) |link_libc| {
                    const sha1_tests = b.addTest(.{
                        .root_module = b.createModule(.{
                            .root_source_file = b.path("src/crypto/sha1.zig"),
                            .target = sha1_target,
                            .optimize = mode,
                            .link_libc = link_libc,
                        }),
                    });
                    test_sha1_step.dependOn(&b.addRunArtifact(sha1_tests).step);
                }
            }
        }
    }

    const move_job_tests = b.addTest(.{
        .root_module = varuna_mod,
        .filters = &.{"MoveJob:"},
    });
    const run_move_job_tests = b.addRunArtifact(move_job_tests);
    const test_move_job_step = b.step("test-move-job", "Run focused MoveJob relocation tests");
    test_move_job_step.dependOn(&run_move_job_tests.step);

    const delete_job_tests = b.addTest(.{
        .root_module = varuna_mod,
        .filters = &.{"DeleteJob:"},
    });
    const run_delete_job_tests = b.addRunArtifact(delete_job_tests);
    const test_delete_job_step = b.step("test-delete-job", "Run focused DeleteJob data-removal tests");
    test_delete_job_step.dependOn(&run_delete_job_tests.step);

    const automation_tests = b.addTest(.{ .root_module = automation_exe.root_module, .filters = test_filters });
    const run_automation_tests = b.addRunArtifact(automation_tests);
    const test_automation_step = b.step("test-automation", "Run automation harness unit tests");
    test_automation_step.dependOn(&run_automation_tests.step);
    test_extra_step.dependOn(&run_automation_tests.step);

    // Runs every time. As a unit test it would come from the cache after a change
    // to one of the files that the mutants edit.
    const check_mutants = b.addRunArtifact(automation_exe);
    check_mutants.addArgs(&.{ "mutants", "--check" });
    check_mutants.setCwd(b.path("."));
    check_mutants.has_side_effects = true;
    test_extra_step.dependOn(&check_mutants.step);

    const ctl_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/ctl/root.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &varuna_import,
        }),
        .filters = test_filters,
    });
    const run_ctl_tests = b.addRunArtifact(ctl_tests);
    const test_ctl_step = b.step("test-ctl", "Run varuna-ctl focused tests");
    test_ctl_step.dependOn(&run_ctl_tests.step);
    test_extra_step.dependOn(&run_ctl_tests.step);

    const dht_source_tests = b.addTest(.{
        .root_module = varuna_mod,
        .filters = &.{"DHT"},
    });
    const run_dht_source_tests = b.addRunArtifact(dht_source_tests);
    const test_dht_step = b.step("test-dht", "Run focused DHT source tests");
    test_dht_step.dependOn(&run_dht_source_tests.step);

    const rpc_parser_tests = b.addTest(.{
        .root_module = varuna_mod,
        .filters = &.{"RPC parser"},
    });
    const run_rpc_parser_tests = b.addRunArtifact(rpc_parser_tests);
    const test_rpc_parser_step = b.step("test-rpc-parser", "Run focused RPC parser compatibility tests");
    test_rpc_parser_step.dependOn(&run_rpc_parser_tests.step);

    const web_seed_source_tests = b.addTest(.{
        .root_module = varuna_mod,
        .filters = &.{"web seed"},
    });
    const run_web_seed_source_tests = b.addRunArtifact(web_seed_source_tests);
    const test_web_seed_source_step = b.step("test-web-seed", "Run focused web seed source tests");
    test_web_seed_source_step.dependOn(&run_web_seed_source_tests.step);

    // Regression tests for commit 3af560a (large-20m-64k stall): protocol
    // handlers misusing peer.mode as the swarm role. Deterministic — drives
    // processMessage directly with constructed bodies, no network.
    const peer_mode_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/peer_mode_regression_test.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &varuna_import,
        }),
    });
    const run_peer_mode_tests = b.addRunArtifact(peer_mode_tests);
    const test_peer_mode_step = b.step("test-peer-mode-regression", "Run peer mode protocol regression tests");
    test_peer_mode_step.dependOn(&run_peer_mode_tests.step);

    const peer_policy_tests = b.addTest(.{
        .root_module = varuna_mod,
        .filters = &.{ "detachAllPeersExcept", "checkReannounce" },
    });
    const run_peer_policy_tests = b.addRunArtifact(peer_policy_tests);
    const test_peer_policy_step = b.step("test-peer-policy", "Run peer policy ownership and scheduling tests");
    test_peer_policy_step.dependOn(&run_peer_policy_tests.step);

    const peer_unchoke_tests = b.addTest(.{
        .root_module = varuna_mod,
        .filters = &.{"recalculateUnchokes"},
    });
    const run_peer_unchoke_tests = b.addRunArtifact(peer_unchoke_tests);
    const test_peer_unchoke_step = b.step("test-peer-unchoke", "Run peer unchoke scheduling tests");
    test_peer_unchoke_step.dependOn(&run_peer_unchoke_tests.step);

    const sim_mse_handshake_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/sim_mse_handshake_test.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &varuna_import,
        }),
    });
    const run_sim_mse_handshake_tests = b.addRunArtifact(sim_mse_handshake_tests);
    const test_sim_mse_handshake_step = b.step("test-sim-mse-handshake", "Run SimIO MSE handshake race/regression tests");
    test_sim_mse_handshake_step.dependOn(&run_sim_mse_handshake_tests.step);

    const torrent_session_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/torrent_session_test.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &varuna_import,
        }),
    });
    const run_torrent_session_tests = b.addRunArtifact(torrent_session_tests);

    const test_torrent_session_step = b.step("test-torrent-session", "Run the focused TorrentSession test binary");
    test_torrent_session_step.dependOn(&run_torrent_session_tests.step);
    // Intentionally NOT wired into the main `test` step: known-issue
    // intermittent Zig cache/toolchain failure (`manifest_create
    // Unexpected`) — see STATUS.md "Known Issues". Run via
    // `zig build test-torrent-session` for focused iteration. Re-evaluate
    // wiring once the cache issue resolves upstream.

    // ── Piece hash lifecycle tests (Track A — docs/piece-hash-lifecycle.md) ──
    const piece_hash_lifecycle_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/piece_hash_lifecycle_test.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &varuna_import,
        }),
    });
    const run_piece_hash_lifecycle_tests = b.addRunArtifact(piece_hash_lifecycle_tests);
    const test_piece_hash_step = b.step(
        "test-piece-hash-lifecycle",
        "Run piece hash lifecycle tests (loadForSeeding/freePieces/loadPiecesForRecheck)",
    );
    test_piece_hash_step.dependOn(&run_piece_hash_lifecycle_tests.step);

    // ── c-ares DNS backend tests ─────────────────────────────
    // Also part of `test`, which runs every test of the active backend.
    if (dns_backend == .linux) {
        const dns_cares_tests = b.addTest(.{
            .root_module = varuna_mod,
            .filters = &.{"c-ares"},
        });
        const run_dns_cares_tests = b.addRunArtifact(dns_cares_tests);
        const test_dns_cares_step = b.step("test-dns-cares", "Run focused c-ares DNS backend tests (Linux resolver)");
        test_dns_cares_step.dependOn(&run_dns_cares_tests.step);
    }

    // Exercise the binding state machines on virtual time and the kernel
    // socket options together, without starting daemons in namespaces.
    const bind_device_tests = b.addTest(.{
        .root_module = combined_tests.root_module,
        .filters = &.{ "bind_device_test.", "bound_socket_test." },
    });
    const run_bind_device_tests = b.addRunArtifact(bind_device_tests);
    const test_bind_device_step = b.step("test-bind-device", "Run simulated network binding and socket option tests");
    test_bind_device_step.dependOn(&run_bind_device_tests.step);

    // ── Safety tests (compile-time + runtime regression guards) ─
    const safety_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/safety_test.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &varuna_import,
        }),
    });
    const run_safety_tests = b.addRunArtifact(safety_tests);
    const test_safety_step = b.step("test-safety", "Run compile-time and runtime safety regression tests");
    test_safety_step.dependOn(&run_safety_tests.step);

    // ── Memory-safety regressions ───────────────────────────
    //
    // Focused regressions for the 2026-05-05 memory-safety audit. The
    // individual steps keep each historical failure easy to rerun, while the
    // aggregate step is part of the main `zig build test` suite.
    const memory_safety_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/memory_safety_validation_test.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &varuna_import,
        }),
    });
    const run_memory_safety_tests = b.addRunArtifact(memory_safety_tests);
    const test_memory_safety_step = b.step(
        "test-memory-safety",
        "Run memory-safety regression tests",
    );
    test_memory_safety_step.dependOn(&run_memory_safety_tests.step);

    const memory_seed_span_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/memory_safety_validation_test.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &varuna_import,
        }),
        .filters = &.{"memory safety validation: seed span"},
    });
    const run_memory_seed_span_tests = b.addRunArtifact(memory_seed_span_tests);
    const test_memory_seed_span_step = b.step(
        "test-memory-seed-spans",
        "Validate seed-mode multi-span read ownership regressions",
    );
    test_memory_seed_span_step.dependOn(&run_memory_seed_span_tests.step);

    const memory_bencode_trailing_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/memory_safety_validation_test.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &varuna_import,
        }),
        .filters = &.{"memory safety validation: bencode trailing"},
    });
    const run_memory_bencode_trailing_tests = b.addRunArtifact(memory_bencode_trailing_tests);
    const test_memory_bencode_trailing_step = b.step(
        "test-memory-bencode-trailing",
        "Validate bencode root cleanup on trailing data",
    );
    test_memory_bencode_trailing_step.dependOn(&run_memory_bencode_trailing_tests.step);

    const memory_bencode_nested_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/memory_safety_validation_test.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &varuna_import,
        }),
        .filters = &.{"memory safety validation: bencode nested"},
    });
    const run_memory_bencode_nested_tests = b.addRunArtifact(memory_bencode_nested_tests);
    const test_memory_bencode_nested_step = b.step(
        "test-memory-bencode-nested",
        "Validate bencode child cleanup on nested parse errors",
    );
    test_memory_bencode_nested_step.dependOn(&run_memory_bencode_nested_tests.step);

    const memory_metainfo_oom_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/memory_safety_validation_test.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &varuna_import,
        }),
        .filters = &.{"memory safety validation: metainfo allocation"},
    });
    const run_memory_metainfo_oom_tests = b.addRunArtifact(memory_metainfo_oom_tests);
    const test_memory_metainfo_oom_step = b.step(
        "test-memory-metainfo-oom",
        "Probe metainfo partial-initialization cleanup under allocation failure",
    );
    test_memory_metainfo_oom_step.dependOn(&run_memory_metainfo_oom_tests.step);

    const memory_udp_host_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/memory_safety_validation_test.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &varuna_import,
        }),
        .filters = &.{"memory safety validation: UDP tracker"},
    });
    const run_memory_udp_host_tests = b.addRunArtifact(memory_udp_host_tests);
    const test_memory_udp_host_step = b.step(
        "test-memory-udp-host-overflow",
        "Validate UDP tracker host length is bounded before fixed-buffer copy",
    );
    test_memory_udp_host_step.dependOn(&run_memory_udp_host_tests.step);

    const memory_rpc_cl_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/memory_safety_validation_test.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &varuna_import,
        }),
        .filters = &.{"memory safety validation: RPC Content-Length"},
    });
    const run_memory_rpc_cl_tests = b.addRunArtifact(memory_rpc_cl_tests);
    const test_memory_rpc_cl_step = b.step(
        "test-memory-rpc-content-length",
        "Validate RPC Content-Length overflow is rejected",
    );
    test_memory_rpc_cl_step.dependOn(&run_memory_rpc_cl_tests.step);

    const memory_http_cl_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/memory_safety_validation_test.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &varuna_import,
        }),
        .filters = &.{"memory safety validation: HTTP executor"},
    });
    const run_memory_http_cl_tests = b.addRunArtifact(memory_http_cl_tests);
    const test_memory_http_cl_step = b.step(
        "test-memory-http-content-length",
        "Validate HTTP executor Content-Length overflow is rejected",
    );
    test_memory_http_cl_step.dependOn(&run_memory_http_cl_tests.step);

    const memory_storage_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/memory_safety_validation_test.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &varuna_import,
        }),
        .filters = &.{"memory safety validation: storage"},
    });
    const run_memory_storage_tests = b.addRunArtifact(memory_storage_tests);
    const test_memory_storage_step = b.step(
        "test-memory-storage-partial-submit",
        "Validate storage batch partial-submit drains live completions",
    );
    test_memory_storage_step.dependOn(&run_memory_storage_tests.step);

    const memory_move_job_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/memory_safety_validation_test.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &varuna_import,
        }),
        .filters = &.{"memory safety validation: session manager"},
    });
    const run_memory_move_job_tests = b.addRunArtifact(memory_move_job_tests);
    const test_memory_move_job_step = b.step(
        "test-memory-move-job-deinit",
        "Validate move-job teardown drains pending event-loop completions",
    );
    test_memory_move_job_step.dependOn(&run_memory_move_job_tests.step);

    // ── IO backend parity tests (RealIO vs SimIO) ─────────
    const io_parity_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/io_backend_parity_test.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &varuna_import,
        }),
    });
    const run_io_parity = b.addRunArtifact(io_parity_tests);
    const test_io_parity_step = b.step("test-io-parity", "Run IO backend parity tests (RealIO vs SimIO)");
    test_io_parity_step.dependOn(&run_io_parity.step);

    const io_random_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/io_random_test.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &varuna_import,
        }),
    });
    const sim_hostility_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/sim_hostility_test.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &varuna_import,
        }),
    });
    const test_sim_hostility_step = b.step("test-sim-hostility", "Check that SimIO stops code that breaks the IO contract");
    test_sim_hostility_step.dependOn(&b.addRunArtifact(sim_hostility_tests).step);

    const test_io_random_step = b.step("test-io-random", "Run the same random operations against every IO backend");
    test_io_random_step.dependOn(&b.addRunArtifact(io_random_tests).step);

    const io_contract_tests = b.addTest(.{
        .root_module = varuna_mod,
        .filters = &.{
            "completeSlot closes SimIO",
            "closeClient closes SimIO",
            "closeAcceptedFd closes SimIO",
            "stopTcpListener closes SimIO",
            "stopUtpListener closes SimIO",
            "io_interface exposes only async startup operations",
        },
    });
    const run_io_contract_tests = b.addRunArtifact(io_contract_tests);
    const test_io_contract_step = b.step("test-io-contract", "Run focused IO-contract lifecycle tests");
    test_io_contract_step.dependOn(&run_io_contract_tests.step);

    // ── EpollPosixIO smoke tests (real socketpair, real epoll fd) ───
    //
    // Backend-specific coverage for `src/io/epoll_posix_io.zig`. Only
    // meaningful on Linux (skipped at runtime on other platforms via the
    // test's `skipIfUnavailable`). The bulk of the EpollPosixIO inline
    // tests are pulled in via `src/io/root.zig` → `_ = epoll_posix_io;`;
    // this addTest target exists so engineers can iterate on a focused
    // build step (`zig build test-epoll-posix-io`) instead of running the
    // full suite.
    const epoll_posix_io_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/epoll_posix_io_test.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &varuna_import,
        }),
    });
    const run_epoll_posix_io_tests = b.addRunArtifact(epoll_posix_io_tests);
    const test_epoll_posix_io_step = b.step("test-epoll-posix-io", "Run EpollPosixIO smoke tests (real socketpair + real epoll)");
    test_epoll_posix_io_step.dependOn(&run_epoll_posix_io_tests.step);

    // ── EpollMmapIO smoke tests (mmap-backed file ops) ──────────────
    //
    // Backend-specific coverage for `src/io/epoll_mmap_io.zig`. Linux-only
    // (skipped at runtime on other platforms via `skipIfUnavailable`). The
    // inline tests in `epoll_mmap_io.zig` are pulled in via
    // `src/io/root.zig` -> `_ = epoll_mmap_io;`; this addTest target adds
    // integration coverage focused on the mmap remap / truncate /
    // msync paths.
    const epoll_mmap_io_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/epoll_mmap_io_test.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &varuna_import,
        }),
    });
    const run_epoll_mmap_io_tests = b.addRunArtifact(epoll_mmap_io_tests);
    const test_epoll_mmap_io_step = b.step("test-epoll-mmap-io", "Run EpollMmapIO smoke tests (mmap remap + msync coverage)");
    test_epoll_mmap_io_step.dependOn(&run_epoll_mmap_io_tests.step);

    // ── KqueuePosixIO MVP tests ────────────────────────────
    // Standalone target: compiles `src/io/kqueue_posix_io.zig` directly,
    // with its `@import("io_interface.zig")` sibling resolving naturally.
    // No dependency on `varuna_mod`, so this target cross-compiles cleanly
    // for macOS even though the daemon does not.
    //
    // Inline tests in `src/io/kqueue_posix_io.zig` cover both platform-
    // portable (timer heap, errno mapping) and macOS-only (real kqueue
    // syscalls) paths. The latter `return error.SkipZigTest` on non-darwin
    // targets; the bodies are still semantically analysed which catches
    // Zig API drift on cross-compilation.
    const kqueue_posix_io_inline_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/io/kqueue_posix_io.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .imports = &compat_import,
        }),
    });
    const test_kqueue_posix_io_step = b.step(
        "test-kqueue-posix-io",
        "Run KqueuePosixIO MVP tests (cross-compile-clean; mock-driven on Linux, full on macOS)",
    );
    // Cross-compiled binaries can't run on the host — depend only on
    // the compile step in that case so `zig build test-kqueue-posix-io
    // -Dtarget=aarch64-macos` validates compilation without trying to
    // exec a macOS test binary on Linux.
    const can_exec_kqueue_posix_io_tests =
        target.result.os.tag == builtin.os.tag and
        target.result.cpu.arch == builtin.cpu.arch;
    if (can_exec_kqueue_posix_io_tests) {
        const run_kqueue_posix_io_inline_tests = b.addRunArtifact(kqueue_posix_io_inline_tests);
        test_kqueue_posix_io_step.dependOn(&run_kqueue_posix_io_inline_tests.step);
        test_extra_step.dependOn(&run_kqueue_posix_io_inline_tests.step);
    } else {
        test_kqueue_posix_io_step.dependOn(&kqueue_posix_io_inline_tests.step);
    }

    // Bridge tests via varuna_mod exercise the backend through the shared daemon library.
    // macOS uses the native kqueue backend by default.
    const kqueue_posix_io_bridge_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/kqueue_posix_io_test.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &varuna_import,
        }),
    });
    const run_kqueue_posix_io_bridge_tests = b.addRunArtifact(kqueue_posix_io_bridge_tests);
    const test_kqueue_posix_io_bridge_step = b.step(
        "test-kqueue-posix-io-bridge",
        "Run KqueuePosixIO bridge tests through the daemon library",
    );
    test_kqueue_posix_io_bridge_step.dependOn(&run_kqueue_posix_io_bridge_tests.step);

    // ── KqueueMmapIO MVP tests ─────────────────────────────
    // Standalone target: compiles `src/io/kqueue_mmap_io.zig` directly.
    // Same model as the POSIX variant — the readiness layer (sockets,
    // timers, cancel) is identical; the file-op submission methods
    // diverge to use mmap + msync + F_PREALLOCATE on macOS.
    //
    // Inline tests in `src/io/kqueue_mmap_io.zig` cover both platform-
    // portable (timer heap, errno mapping) and macOS-
    // only (init, real timeout-via-kevent, mmap round-trip) paths. The
    // latter `return error.SkipZigTest` on non-darwin targets; the
    // bodies are still semantically analysed under cross-compile.
    const kqueue_mmap_io_inline_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/io/kqueue_mmap_io.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .imports = &compat_import,
        }),
    });
    const test_kqueue_mmap_io_step = b.step(
        "test-kqueue-mmap-io",
        "Run KqueueMmapIO MVP tests (cross-compile-clean; mock-driven on Linux, full on macOS)",
    );
    const can_exec_kqueue_mmap_io_tests =
        target.result.os.tag == builtin.os.tag and
        target.result.cpu.arch == builtin.cpu.arch;
    if (can_exec_kqueue_mmap_io_tests) {
        const run_kqueue_mmap_io_inline_tests = b.addRunArtifact(kqueue_mmap_io_inline_tests);
        test_kqueue_mmap_io_step.dependOn(&run_kqueue_mmap_io_inline_tests.step);
        test_extra_step.dependOn(&run_kqueue_mmap_io_inline_tests.step);
    } else {
        test_kqueue_mmap_io_step.dependOn(&kqueue_mmap_io_inline_tests.step);
    }

    // Bridge tests via varuna_mod exercise the mmap backend through the shared library.
    // macOS uses the native kqueue readiness backend by default.
    const kqueue_mmap_io_bridge_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/kqueue_mmap_io_test.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &varuna_import,
        }),
    });
    const run_kqueue_mmap_io_bridge_tests = b.addRunArtifact(kqueue_mmap_io_bridge_tests);
    const test_kqueue_mmap_io_bridge_step = b.step(
        "test-kqueue-mmap-io-bridge",
        "Run KqueueMmapIO bridge tests through the daemon library",
    );
    test_kqueue_mmap_io_bridge_step.dependOn(&run_kqueue_mmap_io_bridge_tests.step);

    // ── SimIO socketpair / parking / fault-injection tests ────────
    //
    // `tests/sim_socketpair_test.zig` is itself a top-level test file
    // — its tests are defined inline in that file, NOT pulled in from
    // `src/io/sim_io.zig` despite the `const sim_io = varuna.io.sim_io`
    // import. Cross-package namespace import in Zig 0.15.2 doesn't
    // propagate test discovery; only the explicitly-named symbols the
    // test body references get pulled in. The inline `test "..."`
    // blocks in `src/io/sim_io.zig` are now wired via mod_tests:
    // `src/root.zig` opts in `_ = io;` and `src/io/root.zig` has
    // `test { _ = sim_io; }` (Track 2 #7).
    const sim_io_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/sim_socketpair_test.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &varuna_import,
        }),
    });
    const run_sim_io_tests = b.addRunArtifact(sim_io_tests);
    const test_sim_io_step = b.step("test-sim-io", "Run SimIO socketpair / parking / fault-injection wrapper tests");
    test_sim_io_step.dependOn(&run_sim_io_tests.step);

    // ── SimIO durability (write/fsync/crash) tests ────────
    //
    // Algorithm-level tests for the per-fd dirty/durable byte model
    // added to SimIO so simulator tests can faithfully reproduce a
    // crash between a write CQE and the matching fsync CQE. Sits
    // alongside the broader sim-io tests but is wired separately so
    // the durability surface can be iterated without rerunning the
    // whole socketpair / parking suite.
    const sim_io_durability_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/sim_io_durability_test.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &varuna_import,
        }),
    });
    const run_sim_io_durability_tests = b.addRunArtifact(sim_io_durability_tests);
    const test_sim_io_durability_step = b.step(
        "test-sim-io-durability",
        "Run SimIO durability model tests (write/fsync/crash byte-layer semantics)",
    );
    test_sim_io_durability_step.dependOn(&run_sim_io_durability_tests.step);

    // ── SimPeer protocol tests ─────────────────────────────
    const sim_peer_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/sim_peer_test.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &varuna_import,
        }),
    });
    const run_sim_peer_tests = b.addRunArtifact(sim_peer_tests);
    const test_sim_peer_step = b.step("test-sim-peer", "Run SimPeer behavior / protocol tests");
    test_sim_peer_step.dependOn(&run_sim_peer_tests.step);

    // ── Smart-ban EventLoop integration test ────────────────────
    const sim_smart_ban_eventloop_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/sim_smart_ban_eventloop_test.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &varuna_import,
        }),
    });
    const run_sim_smart_ban_eventloop_tests = b.addRunArtifact(sim_smart_ban_eventloop_tests);
    const test_sim_smart_ban_eventloop_step = b.step("test-sim-smart-ban-eventloop", "Run smart-ban EventLoop integration tests");
    test_sim_smart_ban_eventloop_step.dependOn(&run_sim_smart_ban_eventloop_tests.step);

    // ── Phase 2A multi-source piece assembly: protocol-only test ─
    const sim_multi_source_protocol_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/sim_multi_source_protocol_test.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &varuna_import,
        }),
    });
    const run_sim_multi_source_protocol_tests = b.addRunArtifact(sim_multi_source_protocol_tests);
    const test_sim_multi_source_protocol_step = b.step("test-sim-multi-source-protocol", "Run multi-source piece assembly algorithm test (bare DownloadingPiece)");
    test_sim_multi_source_protocol_step.dependOn(&run_sim_multi_source_protocol_tests.step);

    // ── Phase 2A multi-source EventLoop integration ──────────────
    const sim_multi_source_eventloop_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/sim_multi_source_eventloop_test.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &varuna_import,
        }),
    });
    const run_sim_multi_source_eventloop_tests = b.addRunArtifact(sim_multi_source_eventloop_tests);
    const test_sim_multi_source_eventloop_step = b.step("test-sim-multi-source-eventloop", "Run multi-source piece assembly EventLoop integration");
    test_sim_multi_source_eventloop_step.dependOn(&run_sim_multi_source_eventloop_tests.step);

    // ── Event loop health tests ────────────────────────────
    const el_health_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/event_loop_health_test.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &varuna_import,
        }),
    });
    const run_el_health = b.addRunArtifact(el_health_tests);
    const test_el_health_step = b.step("test-event-loop", "Run event loop health tests (fd leaks, thread counts)");
    test_el_health_step.dependOn(&run_el_health.step);

    // ── Cross-backend smoke: validates the daemon's selected `-Dio=` ─
    // backend can construct an EventLoop, drain a timeout CQE, and tear
    // down without leaking fds. Re-runs the focused subset of test
    // targets that exercise the backend through the comptime selector.
    // Intended invocation pattern:
    //   zig build test-backends -Dio=epoll_posix
    //   zig build test-backends -Dio=epoll_mmap
    //   zig build test-backends                     # default io_uring
    //
    // Sim builds skip the daemon install entirely (`build_programs == false`
    // when -Dio=sim), so this step is meaningful only for the three
    // production Linux backends.
    const test_backends_step = b.step(
        "test-backends",
        "Run cross-backend boot/tick smoke (selected via -Dio=...)",
    );
    test_backends_step.dependOn(&run_el_health.step);
    if (build_programs) {
        // The IO-parity test compiles only against `varuna.io.real_io.RealIO`
        // (always io_uring) and `SimIO`, so re-running it under -Dio=epoll_*
        // doesn't add coverage; the contract surface check is comptime
        // anyway. We still include it under the default io_uring build so
        // `zig build test-backends` (no -Dio=) covers the parity check.
        test_backends_step.dependOn(&run_io_parity.step);
    }

    // ── Transfer integration test (single-process piece transfer) ──
    const transfer_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/transfer_integration_test.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &varuna_import,
        }),
    });
    const run_transfer_tests = b.addRunArtifact(transfer_tests);
    const test_transfer_step = b.step("test-transfer", "Run single-process piece transfer integration test");
    test_transfer_step.dependOn(&run_transfer_tests.step);

    const padding_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/padding_files_test.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &varuna_import,
        }),
    });
    const run_padding_tests = b.addRunArtifact(padding_tests);
    b.step("test-padding", "Transfer and check torrents with padding files (BEP 47)").dependOn(&run_padding_tests.step);

    // ── Seed-serve-after-freePieces regression test ─────────
    // Reproduces the freePieces() bug from commit a4579e9: a seeder that
    // has called Session.freePieces() must still serve REQUESTs. Without
    // the planPieceSpans helper (Defense 1), this test times out because
    // every REQUEST gets silently dropped.
    const seed_serve_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/seed_serve_after_free_pieces_test.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &varuna_import,
        }),
    });
    const run_seed_serve_tests = b.addRunArtifact(seed_serve_tests);
    const test_seed_serve_step = b.step(
        "test-seed-serve-after-free",
        "Regression: seeder serves REQUEST after Session.freePieces()",
    );
    test_seed_serve_step.dependOn(&run_seed_serve_tests.step);

    // ── Sim swarm tests (VirtualPeer, clock injection) ──────
    const sim_swarm_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/sim_swarm_test.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &varuna_import,
        }),
    });
    const run_sim_swarm_tests = b.addRunArtifact(sim_swarm_tests);
    const test_sim_swarm_step = b.step("test-sim", "Run virtual-peer swarm simulation tests");
    test_sim_swarm_step.dependOn(&run_sim_swarm_tests.step);

    // ── uTP byte stream tests ─────────────────────────────
    const utp_bs_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/utp_bytestream_test.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &varuna_import,
        }),
    });
    const run_utp_bs = b.addRunArtifact(utp_bs_tests);
    const test_utp_bs_step = b.step("test-utp", "Run uTP byte stream tests (handshake, messages, fragmentation)");
    test_utp_bs_step.dependOn(&run_utp_bs.step);

    // ── Recheck tests (parallel recheck, fast resume) ─────
    const recheck_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/recheck_test.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &varuna_import,
        }),
    });
    const run_recheck_tests = b.addRunArtifact(recheck_tests);
    const test_recheck_step = b.step("test-recheck", "Run recheck tests (parallel, fast resume)");
    test_recheck_step.dependOn(&run_recheck_tests.step);

    // ── Recheck BUGGIFY safety harness (Task A3) ──────────
    const recheck_buggify_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/recheck_buggify_test.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &varuna_import,
        }),
    });
    const run_recheck_buggify_tests = b.addRunArtifact(recheck_buggify_tests);
    const test_recheck_buggify_step = b.step(
        "test-recheck-buggify",
        "Run recheck-surface safety-under-randomized-inputs harness (32 seeds)",
    );
    test_recheck_buggify_step.dependOn(&run_recheck_buggify_tests.step);

    // ── SimResumeBackend tests ────────────────────────────
    //
    // Algorithm-level tests for the in-memory `SimResumeBackend` resume DB
    // (Path A from `docs/sqlite-simulation-and-replacement.md`). Pins the
    // public API surface against the `SqliteBackend` baseline and verifies
    // the BUGGIFY-shaped fault knobs (`commit_failure_probability`,
    // `read_failure_probability`, `read_corruption_probability`,
    // `silent_drop_probability`) fire correctly under deterministic seeds.
    const sim_resume_backend_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/sim_resume_backend_test.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &varuna_import,
        }),
    });
    const run_sim_resume_backend_tests = b.addRunArtifact(sim_resume_backend_tests);
    const test_sim_resume_backend_step = b.step(
        "test-sim-resume-backend",
        "Run SimResumeBackend algorithm + fault-injection tests",
    );
    test_sim_resume_backend_step.dependOn(&run_sim_resume_backend_tests.step);

    // ── Torrent store: torrents that survive a restart ────
    const test_torrent_store_step = b.step(
        "test-torrent-store",
        "Test that torrents survive a restart, with a crash at every database write",
    );
    for ([_][]const u8{ "tests/torrent_store_test.zig", "tests/torrent_store_crash_test.zig", "tests/restore_test.zig" }) |path| {
        const tests = b.addTest(.{
            .root_module = b.createModule(.{
                .root_source_file = b.path(path),
                .target = target,
                .optimize = optimize,
                .imports = &varuna_import,
            }),
        });
        test_torrent_store_step.dependOn(&b.addRunArtifact(tests).step);
    }

    // ── API endpoint tests ─────────────────────────────────
    const api_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/api_endpoints_test.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &varuna_import,
        }),
    });
    const run_api_tests = b.addRunArtifact(api_tests);
    const test_api_step = b.step("test-api", "Run API endpoint tests");
    test_api_step.dependOn(&run_api_tests.step);

    // ── API happy-path tests by endpoint family (T4) ───────
    const api_happy_path_tests = [_][]const u8{
        "tests/api_categories_test.zig",
        "tests/api_share_limits_test.zig",
        "tests/api_tracker_edits_test.zig",
        "tests/api_sync_export_test.zig",
    };
    for (api_happy_path_tests) |src| {
        const t = b.addTest(.{
            .root_module = b.createModule(.{
                .root_source_file = b.path(src),
                .target = target,
                .optimize = optimize,
                .imports = &varuna_import,
            }),
        });
        const run_t = b.addRunArtifact(t);
        test_api_step.dependOn(&run_t.step);
    }

    // ── Transport disposition tests ──────────────────────────
    const transport_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/transport_disposition_test.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &varuna_import,
        }),
    });
    const run_transport_tests = b.addRunArtifact(transport_tests);
    const test_transport_step = b.step("test-transport", "Run transport disposition integration tests");
    test_transport_step.dependOn(&run_transport_tests.step);

    // ── RPC arena tests (Stage 2 zero-alloc bump allocator) ──
    const rpc_arena_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/rpc_arena_test.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &varuna_import,
        }),
    });
    const run_rpc_arena_tests = b.addRunArtifact(rpc_arena_tests);
    const test_rpc_arena_step = b.step("test-rpc-arena", "Run Stage 2 RPC bump arena tests");
    test_rpc_arena_step.dependOn(&run_rpc_arena_tests.step);

    // ── RPC arena BUGGIFY tests (Track C: fault-injection coverage) ──
    const rpc_arena_buggify_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/rpc_arena_buggify_test.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &varuna_import,
        }),
    });
    const run_rpc_arena_buggify_tests = b.addRunArtifact(rpc_arena_buggify_tests);
    const test_rpc_arena_buggify_step = b.step("test-rpc-arena-buggify", "Run BUGGIFY-style fault-injection coverage for the RPC bump arenas");
    test_rpc_arena_buggify_step.dependOn(&run_rpc_arena_buggify_tests.step);

    // ── DHT KRPC + RoutingTable BUGGIFY tests ─────────────
    const dht_krpc_buggify_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/dht_krpc_buggify_test.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &varuna_import,
        }),
    });
    const run_dht_krpc_buggify_tests = b.addRunArtifact(dht_krpc_buggify_tests);
    const test_dht_krpc_buggify_step = b.step(
        "test-dht-krpc-buggify",
        "Run BUGGIFY-style fuzz coverage for the DHT KRPC parser and routing table",
    );
    test_dht_krpc_buggify_step.dependOn(&run_dht_krpc_buggify_tests.step);

    // ── Shared bencode scanner BUGGIFY / fuzz tests ────────
    const bencode_scanner_buggify_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/bencode_scanner_buggify_test.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &varuna_import,
        }),
    });
    const run_bencode_scanner_buggify_tests = b.addRunArtifact(bencode_scanner_buggify_tests);
    const test_bencode_scanner_buggify_step = b.step(
        "test-bencode-scanner-buggify",
        "Run BUGGIFY-style fuzz coverage for the shared bencode scanner",
    );
    test_bencode_scanner_buggify_step.dependOn(&run_bencode_scanner_buggify_tests.step);

    // ── BEP 19 web seed BUGGIFY / fuzz tests ───────────────
    const web_seed_buggify_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/web_seed_buggify_test.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &varuna_import,
        }),
    });
    const run_web_seed_buggify_tests = b.addRunArtifact(web_seed_buggify_tests);
    const test_web_seed_buggify_step = b.step(
        "test-web-seed-buggify",
        "Run BUGGIFY-style fuzz coverage for the BEP 19 web seed manager",
    );
    test_web_seed_buggify_step.dependOn(&run_web_seed_buggify_tests.step);

    // ── BEP 9 ut_metadata + uTP SACK BUGGIFY / fuzz tests ──
    const ut_metadata_buggify_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/ut_metadata_buggify_test.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &varuna_import,
        }),
    });
    const run_ut_metadata_buggify_tests = b.addRunArtifact(ut_metadata_buggify_tests);
    const test_ut_metadata_buggify_step = b.step(
        "test-ut-metadata-buggify",
        "Run BUGGIFY-style fuzz coverage for the BEP 9 ut_metadata parser and uTP SACK decoder",
    );
    test_ut_metadata_buggify_step.dependOn(&run_ut_metadata_buggify_tests.step);

    // ── AsyncMetadataFetchOf(SimIO) integration tests ──────
    //
    // Foundation tests that drive the parameterised metadata-fetch
    // state machine through `EventLoopOf(SimIO)`. Forces the second
    // instantiation through the typechecker and exercises the connect
    // / send / recv error-handling paths inside the state machine.
    const metadata_fetch_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/metadata_fetch_test.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &varuna_import,
        }),
    });
    const run_metadata_fetch_tests = b.addRunArtifact(metadata_fetch_tests);
    const test_metadata_fetch_step = b.step(
        "test-metadata-fetch",
        "Run AsyncMetadataFetchOf(SimIO) integration tests through EventLoopOf(SimIO)",
    );
    test_metadata_fetch_step.dependOn(&run_metadata_fetch_tests.step);

    // ── AsyncMetadataFetchOf(SimIO) live BUGGIFY harness ────
    //
    // 32-seed BUGGIFY harness: per-tick `injectRandomFault` plus per-op
    // FaultConfig (recv/send error probabilities) wraps the happy-path
    // metadata-fetch scenario. Catches handshake-recovery races, partial-
    // send retries, slot cleanup under recv-error injection, and
    // assembler-reset paths the foundation tests can't see.
    const metadata_fetch_buggify_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/metadata_fetch_live_buggify_test.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &varuna_import,
        }),
    });
    const run_metadata_fetch_buggify_tests = b.addRunArtifact(metadata_fetch_buggify_tests);
    const test_metadata_fetch_buggify_step = b.step(
        "test-metadata-fetch-live-buggify",
        "Run AsyncMetadataFetchOf(SimIO) live-pipeline BUGGIFY harness (32 seeds)",
    );
    test_metadata_fetch_buggify_step.dependOn(&run_metadata_fetch_buggify_tests.step);

    // ── PieceStoreOf(SimIO) integration tests ──────────────
    //
    // Exercises the new fallocate + fsync ops on the IO contract via
    // PieceStoreOf(SimIO) — happy path, fault-injected fallocate
    // returning NoSpaceLeft, fault-injected fsync returning IoError,
    // and the skip-when-do_not_download path. Forces the SimIO
    // instantiation through the typechecker (pattern #10).
    const storage_writer_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/storage_writer_test.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &varuna_import,
        }),
    });
    const run_storage_writer_tests = b.addRunArtifact(storage_writer_tests);
    const test_storage_writer_step = b.step(
        "test-storage-writer",
        "Run PieceStoreOf(SimIO) integration tests for the new fallocate / fsync contract surface",
    );
    test_storage_writer_step.dependOn(&run_storage_writer_tests.step);

    // ── PieceStoreOf(SimIO) LIVE BUGGIFY harness ──
    // Wraps the foundation scenarios from `tests/storage_writer_test.zig`
    // with per-tick `injectRandomFault` (via SimIO.pre_tick_hook) plus
    // per-op `FaultConfig` over 32 deterministic seeds. Catches
    // errdefer-cleanup issues, sync's pending-counter under fsync error
    // storms, per-span resubmit racing with cancellation, and
    // mmap-fallback-to-truncate edge cases under composed fault
    // injection.
    const storage_writer_live_buggify_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/storage_writer_live_buggify_test.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &varuna_import,
        }),
    });
    const run_storage_writer_live_buggify_tests = b.addRunArtifact(storage_writer_live_buggify_tests);
    const test_storage_writer_live_buggify_step = b.step(
        "test-storage-writer-live-buggify",
        "Run PieceStoreOf(SimIO) live-pipeline BUGGIFY harness (32 seeds × 4 scenarios)",
    );
    test_storage_writer_live_buggify_step.dependOn(&run_storage_writer_live_buggify_tests.step);

    // ── Per-torrent durability sync tests (R6 fix) ──
    // Drives `EventLoopOf(SimIO).submitTorrentSync` and the periodic
    // sync timer. See `progress-reports/2026-04-28-correctness-fixes.md`
    // for the audit-finding chain.
    const torrent_sync_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/torrent_sync_test.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &varuna_import,
        }),
    });
    const run_torrent_sync_tests = b.addRunArtifact(torrent_sync_tests);
    const test_torrent_sync_step = b.step(
        "test-torrent-sync",
        "Run per-torrent durability sync wiring tests (submitTorrentSync, periodic timer, shutdown drain)",
    );
    test_torrent_sync_step.dependOn(&run_torrent_sync_tests.step);

    // ── RPC server stress test (Track C: connect/disconnect churn) ──
    const rpc_server_stress_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/rpc_server_stress_test.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &varuna_import,
        }),
    });
    const run_rpc_server_stress_tests = b.addRunArtifact(rpc_server_stress_tests);
    const test_rpc_server_stress_step = b.step("test-rpc-server-stress", "Stress-test ApiServer lifecycle under random close-mid-flight strategies");
    test_rpc_server_stress_step.dependOn(&run_rpc_server_stress_tests.step);

    // ── Whole-daemon simulation ───────────────────────────
    // Several daemons in one process on virtual time. It has its own varuna
    // module to exercise the Linux resolver with a virtual nameserver.
    if (target.result.os.tag == .linux) {
        const sim_options = b.addOptions();
        sim_options.addOption(DnsBackend, "dns_backend", .linux);
        sim_options.addOption(bool, "default_cares", true);
        sim_options.addOption(TlsBackend, "tls_backend", .none);
        sim_options.addOption(CryptoBackend, "crypto_backend", .varuna);
        sim_options.addOption(IoBackend, "io_backend", .io_uring);
        sim_options.addOption([]const u8, "version", package_version);
        const sim_varuna_mod = b.createModule(.{
            .root_source_file = b.path("src/root.zig"),
            .target = target,
            .link_libc = true,
            .imports = &(compat_import ++ [_]std.Build.Module.Import{
                .{ .name = "toml", .module = toml_mod },
                .{ .name = "build_options", .module = sim_options.createModule() },
            }),
        });
        addSqlite(b, sim_varuna_mod, sqlite_mode);
        // Only this separate library sees virtual time and seeded randomness.
        // Its symbols are supplied exclusively by the whole-daemon simulator.
        const sim_cares_target: CaresTarget = if (sim_cares_prefix) |arch|
            .{ .prebuilt = arch }
        else if (prebuilt.sim_cares) |arch|
            .{ .prebuilt = arch }
        else blk: {
            const sim_cares = cares.create(b, target, optimize, .simulated);
            sim_cares.lib.root_module.addCMacro("clock_gettime", "varuna_sim_dns_clock");
            break :blk .{ .bundled = sim_cares };
        };
        addCares(b, sim_varuna_mod, sim_cares_target, target, optimize);
        addLlhttp(sim_varuna_mod, llhttp_target, http_bindings);
        const sim_daemon_exe = b.addExecutable(.{
            .name = "varuna-sim-daemon",
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/sim/daemon/main.zig"),
                .target = target,
                .optimize = optimize,
                .link_libc = true,
                .imports = &(compat_import ++ [_]std.Build.Module.Import{
                    .{ .name = "varuna", .module = sim_varuna_mod },
                }),
            }),
        });
        const sim_daemon_step = b.step("sim-daemon", "Simulate whole daemons with faults, for example: -- --seeds 1..1000 --minutes 10");
        const sim_daemon_cmd = b.addRunArtifact(sim_daemon_exe);
        sim_daemon_cmd.addPassthruArgs();
        sim_daemon_step.dependOn(&sim_daemon_cmd.step);

        // Short seeds in which every kind of event happens (`--pick` names them),
        // each run twice: the same seed must give the same run.
        const sim_short_cmd = b.addRunArtifact(sim_daemon_exe);
        sim_short_cmd.addArgs(&.{ "--seeds", "462,634,376,110,132,16,823,892,713,957,102,3,960,38,177,9,10,66,57,2,5,19,78,100,663,1142,1938,1342,2024,299", "--jobs", "4", "--twice", "--require" });
        b.step("test-sim-daemon", "Simulate whole daemons with a few fixed seeds").dependOn(&sim_short_cmd.step);
        test_extra_step.dependOn(&sim_short_cmd.step);

        const sim_long_cmd = b.addRunArtifact(sim_daemon_exe);
        sim_long_cmd.addArgs(&.{ "--seeds", "1..1000000", "--minutes", "10", "--require", "--keep-going" });
        sim_long_cmd.has_side_effects = true;
        sim_long_cmd.addPassthruArgs();
        b.step("sim-daemon-long", "Simulate whole daemons for 10 minutes; -- --minutes N changes that").dependOn(&sim_long_cmd.step);
        b.step("sim-daemon-build", "Build the whole-daemon simulator").dependOn(&b.addInstallArtifact(sim_daemon_exe, .{}).step);
    }

    const rpc_server_sim_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/rpc_server_sim_test.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &varuna_import,
        }),
    });
    const test_rpc_server_sim_step = b.step("test-rpc-server-sim", "Check on SimIO that ApiServer keeps to the IO contract");
    test_rpc_server_sim_step.dependOn(&b.addRunArtifact(rpc_server_sim_tests).step);

    // ── Soak test (long-running resource leak detection) ──
    const soak_exe = b.addExecutable(.{
        .name = "varuna-soak-test",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/soak_test.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &varuna_import,
        }),
    });
    const soak_step = b.step("soak-test", "Run long-running soak test for resource leak detection");
    soak_step.dependOn(&b.addRunArtifact(soak_exe).step);

    // ── Swarm integration test ─────────────────────────────
    // Starts a tracker, seeder, and downloader, transfers a file, and verifies
    // data integrity through the Zig automation harness.
    const swarm_step = b.step("test-swarm", "Run end-to-end swarm transfer test (requires opentracker)");
    const swarm_cmd = b.addRunArtifact(automation_exe);
    swarm_cmd.addArg("swarm");
    swarm_cmd.addArg("--skip-build");
    swarm_cmd.step.dependOn(b.getInstallStep());
    swarm_step.dependOn(&swarm_cmd.step);

    const scenarios_step = b.step("test-scenarios", "Run harder daemon transfers: churn, halves, chain, poison (requires opentracker)");
    const scenarios_cmd = b.addRunArtifact(automation_exe);
    scenarios_cmd.addArg("scenarios");
    scenarios_cmd.step.dependOn(b.getInstallStep());
    scenarios_cmd.addPassthruArgs();
    scenarios_step.dependOn(&scenarios_cmd.step);

    const syscalls_step = b.step("test-syscalls", "Trace daemons in a transfer and fail on file or network calls outside io_uring (requires strace and opentracker)");
    const syscalls_cmd = b.addRunArtifact(automation_exe);
    syscalls_cmd.step.dependOn(b.getInstallStep());
    syscalls_cmd.addArg("syscalls");
    syscalls_cmd.addPassthruArgs();
    syscalls_step.dependOn(&syscalls_cmd.step);

    const qbittorrent_step = b.step("test-qbittorrent", "Run transfers between the daemon and a real qBittorrent (requires opentracker and qbittorrent-nox)");
    const qbittorrent_cmd = b.addRunArtifact(automation_exe);
    qbittorrent_cmd.addArg("qbittorrent");
    qbittorrent_cmd.step.dependOn(b.getInstallStep());
    qbittorrent_cmd.addPassthruArgs();
    qbittorrent_step.dependOn(&qbittorrent_cmd.step);

    const swarm_backends_step = b.step("test-swarm-backends", "Run end-to-end swarm transfer test across native IO backends");
    const swarm_backends_cmd = b.addRunArtifact(automation_exe);
    swarm_backends_cmd.addArgs(&.{ "backend-swarm", "--mode", "test", "--zig-exe", b.graph.zig_exe });
    swarm_backends_cmd.step.dependOn(b.getInstallStep());
    swarm_backends_step.dependOn(&swarm_backends_cmd.step);

    const perf_swarm_backends_step = b.step("perf-swarm-backends", "Measure live swarm transfer throughput across native IO backends");
    const perf_swarm_backends_cmd = b.addRunArtifact(automation_exe);
    perf_swarm_backends_cmd.addArgs(&.{ "backend-swarm", "--mode", "perf", "--zig-exe", b.graph.zig_exe });
    perf_swarm_backends_cmd.step.dependOn(b.getInstallStep());
    perf_swarm_backends_step.dependOn(&perf_swarm_backends_cmd.step);

    const perf_history_step = b.step("perf-history", "Measure a fixed transfer in a release build, and compare with earlier measurements (counts system calls with perf or strace)");
    const perf_history_cmd = b.addRunArtifact(automation_exe);
    perf_history_cmd.addArgs(&.{ "perf-history", "--zig-exe", b.graph.zig_exe });
    perf_history_cmd.step.dependOn(b.getInstallStep());
    perf_history_cmd.addPassthruArgs();
    perf_history_step.dependOn(&perf_history_cmd.step);

    const perf_large_install_step = b.step("perf-large-install", "Add many small torrents to a daemon, and measure how long its event loop pauses");
    const perf_large_install_cmd = b.addRunArtifact(automation_exe);
    perf_large_install_cmd.addArg("large-install");
    perf_large_install_cmd.step.dependOn(b.getInstallStep());
    perf_large_install_cmd.addPassthruArgs();
    perf_large_install_step.dependOn(&perf_large_install_cmd.step);

    const perf_real_torrents_step = b.step("perf-real-torrents", "Measure real public torrent downloads through the Zig automation harness");
    const perf_real_torrents_cmd = b.addRunArtifact(automation_exe);
    perf_real_torrents_cmd.addArgs(&.{ "real-torrents", "--skip-build", "--zig-exe", b.graph.zig_exe });
    perf_real_torrents_cmd.step.dependOn(b.getInstallStep());
    perf_real_torrents_cmd.addPassthruArgs();
    perf_real_torrents_step.dependOn(&perf_real_torrents_cmd.step);

    const perf_real_torrent_parity_step = b.step("perf-real-torrent-parity", "Compare Varuna and qBittorrent public torrent downloads");
    const perf_real_torrent_parity_cmd = b.addRunArtifact(automation_exe);
    perf_real_torrent_parity_cmd.addArgs(&.{ "real-torrent-parity", "--skip-build", "--zig-exe", b.graph.zig_exe });
    perf_real_torrent_parity_cmd.step.dependOn(b.getInstallStep());
    perf_real_torrent_parity_cmd.addPassthruArgs();
    perf_real_torrent_parity_step.dependOn(&perf_real_torrent_parity_cmd.step);

    const tracker_step = b.step("tracker", "Run opentracker through varuna-automation");
    const tracker_cmd = b.addRunArtifact(automation_exe);
    tracker_cmd.addArg("tracker");
    tracker_cmd.addPassthruArgs();
    tracker_step.dependOn(&tracker_cmd.step);

    const setup_worktree_step = b.step("setup-worktree", "Prepare a git worktree for Varuna development");
    const setup_worktree_cmd = b.addRunArtifact(automation_exe);
    setup_worktree_cmd.addArg("setup-worktree");
    setup_worktree_cmd.addPassthruArgs();
    setup_worktree_step.dependOn(&setup_worktree_cmd.step);

    const validate_strace_step = b.step("validate-strace", "Validate strace -c output against the daemon IO policy");
    const validate_strace_cmd = b.addRunArtifact(automation_exe);
    validate_strace_cmd.addArg("validate-strace");
    validate_strace_cmd.addPassthruArgs();
    validate_strace_step.dependOn(&validate_strace_cmd.step);

    const large_transfer_step = b.step("test-large-transfer", "Run daemon transfer stress cases");
    const large_transfer_cmd = b.addRunArtifact(automation_exe);
    large_transfer_cmd.addArgs(&.{ "large-transfer", "--skip-build" });
    large_transfer_cmd.step.dependOn(b.getInstallStep());
    large_transfer_cmd.addPassthruArgs();
    large_transfer_step.dependOn(&large_transfer_cmd.step);

    const daemon_swarm_step = b.step("test-daemon-swarm", "Run tools-seeder to daemon-downloader smoke test");
    const daemon_swarm_cmd = b.addRunArtifact(automation_exe);
    daemon_swarm_cmd.addArgs(&.{ "daemon-swarm", "--skip-build" });
    daemon_swarm_cmd.step.dependOn(b.getInstallStep());
    daemon_swarm_cmd.addPassthruArgs();
    daemon_swarm_step.dependOn(&daemon_swarm_cmd.step);

    const daemon_seed_step = b.step("test-daemon-seed", "Verify daemon can serve after completing a download");
    const daemon_seed_cmd = b.addRunArtifact(automation_exe);
    daemon_seed_cmd.addArgs(&.{ "daemon-seed", "--skip-build" });
    daemon_seed_cmd.step.dependOn(b.getInstallStep());
    daemon_seed_cmd.addPassthruArgs();
    daemon_seed_step.dependOn(&daemon_seed_cmd.step);

    const web_seed_e2e_step = b.step("test-web-seed-e2e", "Run BEP 19 web seed integration scenarios");
    const web_seed_e2e_cmd = b.addRunArtifact(automation_exe);
    web_seed_e2e_cmd.addArgs(&.{ "web-seed", "--skip-build" });
    web_seed_e2e_cmd.step.dependOn(b.getInstallStep());
    web_seed_e2e_cmd.addPassthruArgs();
    web_seed_e2e_step.dependOn(&web_seed_e2e_cmd.step);

    const ctl_e2e_step = b.step("test-ctl-e2e", "Run varuna-ctl against a real daemon");
    const ctl_e2e_cmd = b.addRunArtifact(automation_exe);
    ctl_e2e_cmd.addArg("ctl");
    ctl_e2e_cmd.step.dependOn(b.getInstallStep());
    ctl_e2e_step.dependOn(&ctl_e2e_cmd.step);

    const restart_e2e_step = b.step("test-restart-e2e", "Stop and kill real daemons, and check that their torrents come back");
    const restart_e2e_cmd = b.addRunArtifact(automation_exe);
    restart_e2e_cmd.addArg("restart");
    restart_e2e_cmd.step.dependOn(b.getInstallStep());
    restart_e2e_step.dependOn(&restart_e2e_cmd.step);

    const selective_download_step = b.step("test-selective-download", "Run selective file priority integration scenario");
    const selective_download_cmd = b.addRunArtifact(automation_exe);
    selective_download_cmd.addArgs(&.{ "selective-download", "--skip-build" });
    selective_download_cmd.step.dependOn(b.getInstallStep());
    selective_download_cmd.addPassthruArgs();
    selective_download_step.dependOn(&selective_download_cmd.step);

    const e2e_downloads_step = b.step("test-e2e-downloads", "Run public-torrent daemon e2e checks");
    const e2e_downloads_cmd = b.addRunArtifact(automation_exe);
    e2e_downloads_cmd.addArgs(&.{ "e2e-downloads", "--skip-build" });
    e2e_downloads_cmd.step.dependOn(b.getInstallStep());
    e2e_downloads_cmd.addPassthruArgs();
    e2e_downloads_step.dependOn(&e2e_downloads_cmd.step);

    const docker_conformance_step = b.step("test-docker-conformance", "Run Docker qBittorrent cross-client conformance tests");
    const docker_conformance_cmd = b.addRunArtifact(automation_exe);
    docker_conformance_cmd.addArgs(&.{ "docker-conformance", "--skip-build" });
    docker_conformance_cmd.step.dependOn(b.getInstallStep());
    docker_conformance_cmd.addPassthruArgs();
    docker_conformance_step.dependOn(&docker_conformance_cmd.step);

    // Skips itself, with a message, when qBittorrent or its client library is
    // missing. The Nix shell `performance-tools` has both.
    const api_compat_step = b.step("test-api-compat", "Compare the WebAPI with qBittorrent's, using a real client library");
    const api_compat_cmd = b.addRunArtifact(automation_exe);
    api_compat_cmd.addArg("api-compat");
    api_compat_cmd.step.dependOn(b.getInstallStep());
    api_compat_cmd.addPassthruArgs();
    api_compat_step.dependOn(&api_compat_cmd.step);

    // The cases with qBittorrent skip themselves, with a message, when it is
    // missing. The Nix shell `performance-tools` has it.
    const magnets_step = b.step("test-magnets", "Download from a magnet link, from varuna and from and to qBittorrent");
    const magnets_cmd = b.addRunArtifact(automation_exe);
    magnets_cmd.addArg("magnets");
    magnets_cmd.step.dependOn(b.getInstallStep());
    magnets_step.dependOn(&magnets_cmd.step);

    // Slow: one full test run for each seeded bug. Not part of `zig build test`.
    const mutants_step = b.step("test-mutants", "Seed known bugs into a scratch copy and report the ones the tests miss");
    const mutants_cmd = b.addRunArtifact(automation_exe);
    mutants_cmd.addArgs(&.{ "mutants", "--zig-exe", b.graph.zig_exe });
    mutants_cmd.addPassthruArgs();
    mutants_step.dependOn(&mutants_cmd.step);

    // Formal verification and C FFI Valgrind checks. Run in `nix develop .#formal`.
    const verify_tla_step = b.step("verify-tla", "Model-check TLA+ lifetime specifications under formal/tla/ with TLC");
    const verify_tla_cmd = b.addRunArtifact(automation_exe);
    verify_tla_cmd.addArg("verify-tla");
    verify_tla_cmd.addPassthruArgs();
    verify_tla_step.dependOn(&verify_tla_cmd.step);

    const verify_z3_step = b.step("verify-z3", "Run Z3 SMT proofs for custom allocators and bounds under formal/z3/");
    const verify_z3_cmd = b.addRunArtifact(automation_exe);
    verify_z3_cmd.addArg("verify-z3");
    verify_z3_cmd.addPassthruArgs();
    verify_z3_step.dependOn(&verify_z3_cmd.step);

    const verify_lean_step = b.step("verify-lean", "Verify Lean 4 abstract lifetime, allocator, and protocol proofs under formal/lean/");
    const verify_lean_cmd = b.addRunArtifact(automation_exe);
    verify_lean_cmd.addArg("verify-lean");
    verify_lean_cmd.addPassthruArgs();
    verify_lean_step.dependOn(&verify_lean_cmd.step);

    const valgrind_step = b.step("test-valgrind", "Run Valgrind memcheck over C FFI unit and SQLite integration tests");
    const valgrind_cmd = b.addRunArtifact(automation_exe);
    valgrind_cmd.addArgs(&.{ "test-valgrind", "--zig-exe", b.graph.zig_exe });
    valgrind_cmd.addPassthruArgs();
    valgrind_step.dependOn(&valgrind_cmd.step);

    // ── Benchmarks ────────────────────────────────────────
    const bench_exe = b.addExecutable(.{
        .name = "varuna-bench",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/bench/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &varuna_import,
        }),
    });
    const bench_step = b.step("bench", "Run bootstrap microbenchmarks");
    bench_step.dependOn(&b.addRunArtifact(bench_exe).step);

    const perf_workload_exe = b.addExecutable(.{
        .name = "varuna-perf",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/perf/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &varuna_import,
        }),
    });
    if (build_perf_workload) b.installArtifact(perf_workload_exe);

    const perf_workload_step = b.step("perf-workload", "Run synthetic allocation and cache workload scenarios");
    const perf_workload_run = b.addRunArtifact(perf_workload_exe);
    perf_workload_run.step.dependOn(b.getInstallStep());
    perf_workload_run.addPassthruArgs();
    perf_workload_step.dependOn(&perf_workload_run.step);

    // ── Profiling helpers ─────────────────────────────────
    const perf_exe_path = resolvePerfExecutable(b);

    const trace_step = b.step("trace-syscalls", "Run varuna under strace and write perf/output/strace.log");
    const trace_cmd = b.addSystemCommand(&.{
        "strace", "-f", "-yy", "-s", "256", "-o", "perf/output/strace.log",
    });
    trace_cmd.addArtifactArg(daemon_exe);
    trace_cmd.step.dependOn(b.getInstallStep());
    trace_cmd.addPassthruArgs();
    trace_step.dependOn(&trace_cmd.step);

    const perf_stat_step = b.step("perf-stat", "Run varuna under perf stat and write perf/output/perf-stat.txt");
    const perf_stat_cmd = b.addSystemCommand(&.{
        perf_exe_path, "stat", "-d", "--output", "perf/output/perf-stat.txt",
    });
    perf_stat_cmd.addArtifactArg(daemon_exe);
    perf_stat_cmd.step.dependOn(b.getInstallStep());
    perf_stat_cmd.addPassthruArgs();
    perf_stat_step.dependOn(&perf_stat_cmd.step);

    const perf_record_step = b.step("perf-record", "Run varuna under perf record and write perf/output/perf.data");
    const perf_record_cmd = b.addSystemCommand(&.{
        perf_exe_path, "record", "-o", "perf/output/perf.data", "--call-graph", "dwarf",
    });
    perf_record_cmd.addArtifactArg(daemon_exe);
    perf_record_cmd.step.dependOn(b.getInstallStep());
    perf_record_cmd.addPassthruArgs();
    perf_record_step.dependOn(&perf_record_cmd.step);

    const verify_step = b.step("verify", "Run the checks for a change and print a summary (-- --full for all of them)");
    const verify_cmd = b.addRunArtifact(automation_exe);
    verify_cmd.addArgs(&.{ "verify", "--zig-exe", b.graph.zig_exe });
    verify_cmd.step.dependOn(b.getInstallStep());
    verify_cmd.addPassthruArgs();
    verify_step.dependOn(&verify_cmd.step);

    prebuilt_deps.addPrebuildStep(b, prebuilt, llhttp_dep, target, optimize);

    test_binaries.add(b, test_step);
    const extra_compile: []const *std.Build.Step = if (tui_checks.compile) |s| &.{s} else &.{};
    const extra_check: []const *std.Build.Step = if (tui_checks.check) |s| &.{s} else &.{};
    compile_all.add(b, if (target.result.os.tag != .linux)
        &.{ perf_workload_exe, epoll_posix_io_tests, epoll_mmap_io_tests }
    else if (!build_perf_workload)
        &.{perf_workload_exe}
    else
        &.{}, extra_compile, extra_check);
}

fn resolvePerfExecutable(b: *std.Build) []const u8 {
    const path = findKernelPerf(b) orelse return "perf";
    // The match depends on the running kernel and on host directories that the
    // configure cache cannot track, so do not reuse this configuration.
    b.graph.poisonCache();
    return path;
}

fn findKernelPerf(b: *std.Build) ?[]const u8 {
    const uts = std.posix.uname();
    const release = std.mem.sliceTo(&uts.release, 0);

    const exact_candidates = [_][]const u8{
        b.pathJoin(&.{ "/usr/lib/linux-tools", release, "perf" }),
        b.fmt("/usr/lib/linux-tools-{s}/perf", .{release}),
    };
    for (exact_candidates) |candidate| {
        if (pathExists(b.graph.io, candidate)) return candidate;
    }

    if (findNewestPerfInDir(b, "/usr/lib/linux-tools")) |candidate| return candidate;
    if (findNewestPrefixedPerfInDir(b, "/usr/lib", "linux-tools-")) |candidate| return candidate;

    return null;
}

fn findNewestPerfInDir(b: *std.Build, base_dir_path: []const u8) ?[]const u8 {
    var dir = std.Io.Dir.openDirAbsolute(b.graph.io, base_dir_path, .{ .iterate = true }) catch return null;
    defer dir.close(b.graph.io);

    var best_key: ?[]const u8 = null;
    var best_path: ?[]const u8 = null;
    var iter = dir.iterate();
    while (iter.next(b.graph.io) catch return best_path) |entry| {
        switch (entry.kind) {
            .directory, .sym_link => {},
            else => continue,
        }

        const candidate = b.pathJoin(&.{ base_dir_path, entry.name, "perf" });
        if (!pathExists(b.graph.io, candidate)) continue;

        if (best_key == null or compareVersionStrings(entry.name, best_key.?) == .gt) {
            best_key = b.dupe(entry.name);
            best_path = candidate;
        }
    }

    return best_path;
}

fn findNewestPrefixedPerfInDir(b: *std.Build, base_dir_path: []const u8, prefix: []const u8) ?[]const u8 {
    var dir = std.Io.Dir.openDirAbsolute(b.graph.io, base_dir_path, .{ .iterate = true }) catch return null;
    defer dir.close(b.graph.io);

    var best_key: ?[]const u8 = null;
    var best_path: ?[]const u8 = null;
    var iter = dir.iterate();
    while (iter.next(b.graph.io) catch return best_path) |entry| {
        switch (entry.kind) {
            .directory, .sym_link => {},
            else => continue,
        }
        if (!std.mem.startsWith(u8, entry.name, prefix)) continue;

        const version_key = entry.name[prefix.len..];
        const candidate = b.pathJoin(&.{ base_dir_path, entry.name, "perf" });
        if (!pathExists(b.graph.io, candidate)) continue;

        if (best_key == null or compareVersionStrings(version_key, best_key.?) == .gt) {
            best_key = b.dupe(version_key);
            best_path = candidate;
        }
    }

    return best_path;
}

fn pathExists(io: std.Io, path: []const u8) bool {
    std.Io.Dir.accessAbsolute(io, path, .{}) catch return false;
    return true;
}

fn compareVersionStrings(a: []const u8, b: []const u8) std.math.Order {
    var a_index: usize = 0;
    var b_index: usize = 0;

    while (true) {
        while (a_index < a.len and isVersionSeparator(a[a_index])) : (a_index += 1) {}
        while (b_index < b.len and isVersionSeparator(b[b_index])) : (b_index += 1) {}

        if (a_index >= a.len and b_index >= b.len) return .eq;
        if (a_index >= a.len) return .lt;
        if (b_index >= b.len) return .gt;

        const a_is_digit = std.ascii.isDigit(a[a_index]);
        const b_is_digit = std.ascii.isDigit(b[b_index]);

        if (a_is_digit and b_is_digit) {
            const a_start = a_index;
            while (a_index < a.len and std.ascii.isDigit(a[a_index])) : (a_index += 1) {}
            const b_start = b_index;
            while (b_index < b.len and std.ascii.isDigit(b[b_index])) : (b_index += 1) {}

            const order = compareNumericChunks(a[a_start..a_index], b[b_start..b_index]);
            if (order != .eq) return order;
            continue;
        }

        if (a_is_digit != b_is_digit) return if (a_is_digit) .gt else .lt;

        const a_start = a_index;
        while (a_index < a.len and !isVersionSeparator(a[a_index]) and !std.ascii.isDigit(a[a_index])) : (a_index += 1) {}
        const b_start = b_index;
        while (b_index < b.len and !isVersionSeparator(b[b_index]) and !std.ascii.isDigit(b[b_index])) : (b_index += 1) {}

        const order = std.ascii.orderIgnoreCase(a[a_start..a_index], b[b_start..b_index]);
        if (order != .eq) return order;
    }
}

fn compareNumericChunks(a: []const u8, b: []const u8) std.math.Order {
    var a_index: usize = 0;
    var b_index: usize = 0;
    while (a_index < a.len and a[a_index] == '0') : (a_index += 1) {}
    while (b_index < b.len and b[b_index] == '0') : (b_index += 1) {}

    const a_trimmed = a[a_index..];
    const b_trimmed = b[b_index..];
    if (a_trimmed.len < b_trimmed.len) return .lt;
    if (a_trimmed.len > b_trimmed.len) return .gt;

    if (a_trimmed.len == 0) return .eq;
    return std.mem.order(u8, a_trimmed, b_trimmed);
}

fn isVersionSeparator(byte: u8) bool {
    return !std.ascii.isAlphanumeric(byte);
}

const SqliteMode = enum { system, bundled, amalgamation };

fn addSqlite(b: *std.Build, module: *std.Build.Module, mode: SqliteMode) void {
    const source = switch (mode) {
        .system => {
            module.linkSystemLibrary("sqlite3", .{});
            return;
        },
        .bundled => local: {
            const amalgamation = b.path("vendor/sqlite/sqlite3.c");
            b.dependOnFileMetadata(amalgamation);
            b.root.access(b.graph.io, "vendor/sqlite/sqlite3.c", .{}) catch {
                @panic("-Dsqlite=bundled requires vendor/sqlite/sqlite3.c; use -Dsqlite=amalgamation to fetch the pinned upstream release");
            };
            break :local amalgamation;
        },
        .amalgamation => (b.lazyDependency("sqlite", .{}) orelse return).path("sqlite3.c"),
    };
    module.addCSourceFile(.{
        .file = source,
        .flags = &.{
            "-DSQLITE_DEFAULT_WAL_SYNCHRONOUS=1",
            "-DSQLITE_DQS=0",
            "-DSQLITE_THREADSAFE=1",
            "-DSQLITE_DEFAULT_MEMSTATUS=0",
            "-DSQLITE_LIKE_DOESNT_MATCH_BLOBS",
            "-DSQLITE_OMIT_DEPRECATED",
            "-DSQLITE_OMIT_LOAD_EXTENSION",
        },
    });
}

/// DNS resolver backend selection.
const DnsBackend = enum {
    /// System getaddrinfo on background threads. Default outside Linux.
    threadpool,
    /// systemd-resolved over Varlink and c-ares on the same IO backend.
    linux,
};

const LabeledTestBin = struct {
    label: []const u8,
    artifact: *std.Build.Step.Compile,
};

fn addParallelTestRun(
    b: *std.Build,
    automation_exe: *std.Build.Step.Compile,
    label: []const u8,
    test_artifact: *std.Build.Step.Compile,
    test_jobs: usize,
) *std.Build.Step {
    const run = b.addRunArtifact(automation_exe);
    run.addArg("run-tests");
    if (test_jobs > 0) run.addArgs(&.{ "--jobs", b.fmt("{d}", .{test_jobs}) });
    run.addArgs(&.{ "--label", label, "--bin" });
    run.addArtifactArg2(test_artifact, .{ .make_absolute = true });
    run.setCwd(b.path("."));
    run.stdio = .inherit;
    return &run.step;
}

fn addRuntimeFilterTestRun(
    b: *std.Build,
    automation_exe: *std.Build.Step.Compile,
    bins: []const LabeledTestBin,
    test_jobs: usize,
) *std.Build.Step {
    const run = b.addRunArtifact(automation_exe);
    run.addArg("run-tests");
    if (test_jobs > 0) run.addArgs(&.{ "--jobs", b.fmt("{d}", .{test_jobs}) });
    for (bins) |entry| {
        run.addArgs(&.{ "--label", entry.label, "--bin" });
        run.addArtifactArg2(entry.artifact, .{ .make_absolute = true });
    }
    run.addArg("--");
    run.addPassthruArgs();
    run.setCwd(b.path("."));
    run.stdio = .inherit;
    run.has_side_effects = true;
    return &run.step;
}

const CaresMode = enum { system, bundled };
const LlhttpMode = enum { system, bundled };

const CaresTarget = union(enum) {
    system,
    prebuilt: prebuilt_deps.Archive,
    bundled: cares.Library,
};

const LlhttpTarget = union(enum) {
    system,
    prebuilt: prebuilt_deps.Archive,
    library: struct {
        lib: *std.Build.Step.Compile,
        include_path: std.Build.LazyPath,
    },
};

fn addCares(b: *std.Build, mod: *std.Build.Module, cares_target: CaresTarget, target: std.Build.ResolvedTarget, optimize: std.lang.Optimize) void {
    const header = translateHeader(b, "cares", target, optimize);
    switch (cares_target) {
        .bundled => |bundled| {
            header.addIncludePath(bundled.include_path);
            header.addIncludePath(bundled.generated_include_path);
            bundled.link(mod);
        },
        .prebuilt => |arch| {
            for (arch.include_paths) |inc| header.addIncludePath(.{ .cwd_relative = inc });
            arch.link(mod);
        },
        .system => {
            header.linkSystemLibrary("cares", .{});
            mod.linkSystemLibrary("cares", .{});
        },
    }
    mod.addImport("cares_c", header.createModule());
}

fn addLlhttp(mod: *std.Build.Module, llhttp_target: LlhttpTarget, bindings: *std.Build.Module) void {
    mod.addImport("llhttp_c", bindings);
    switch (llhttp_target) {
        .system => mod.linkSystemLibrary("llhttp", .{}),
        .prebuilt => |arch| arch.link(mod),
        .library => |lib| {
            mod.addIncludePath(lib.include_path);
            mod.linkLibrary(lib.lib);
        },
    }
}

/// Zig declarations for `src/c_headers/<name>.h`, made from the headers of the target.
///
/// The wrapper is embedded into a generated file with a distinct name
/// (`varuna-<name>.h`), so that no include search path can make it include
/// itself. Wrappers in `src/c_headers/` must only use angle-bracket `<...>`
/// includes, never quoted sibling `"..."` includes.
fn translateHeader(
    b: *std.Build,
    comptime name: []const u8,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
) *std.Build.Step.TranslateC {
    const header = b.addWriteFiles().add(
        "varuna-" ++ name ++ ".h",
        @embedFile("src/c_headers/" ++ name ++ ".h"),
    );
    return b.addTranslateC(.{
        .root_source_file = header,
        .target = target,
        .optimize = optimize,
    });
}

/// Compiling BoringSSL takes most of a clean debug build, and each new worktree
/// repeats it. `VARUNA_DEBUG_TLS` lets a dev shell that ships a prebuilt copy
/// use it instead. Release, cross, and distribution builds ignore the variable,
/// so what gets distributed always contains the vendored, pinned version.
fn defaultTlsBackend(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
    dist_build: bool,
) TlsBackend {
    if (dist_build or optimize != .debug or !target.query.isNative()) return .boringssl;
    // Zig does not track environment variables, so build.zig must run every time
    // for a change to take effect. `-Dtls` avoids that.
    b.graph.poisonCache();
    const name = b.graph.environ_map.get("VARUNA_DEBUG_TLS") orelse return .boringssl;
    return std.meta.stringToEnum(TlsBackend, name) orelse
        std.debug.panic("VARUNA_DEBUG_TLS is '{s}'; expected boringssl, system_boringssl or none", .{name});
}

fn defaultCaresMode(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
    dist_build: bool,
) CaresMode {
    if (dist_build or optimize != .debug or !target.query.isNative()) return .bundled;
    b.graph.poisonCache();
    const name = b.graph.environ_map.get("VARUNA_DEBUG_CARES") orelse return .bundled;
    return std.meta.stringToEnum(CaresMode, name) orelse
        std.debug.panic("VARUNA_DEBUG_CARES is '{s}'; expected system or bundled", .{name});
}

fn defaultLlhttpMode(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
    dist_build: bool,
) LlhttpMode {
    if (dist_build or optimize != .debug or !target.query.isNative()) return .bundled;
    b.graph.poisonCache();
    const name = b.graph.environ_map.get("VARUNA_DEBUG_LLHTTP") orelse return .bundled;
    return std.meta.stringToEnum(LlhttpMode, name) orelse
        std.debug.panic("VARUNA_DEBUG_LLHTTP is '{s}'; expected system or bundled", .{name});
}

/// TLS backend selection.
pub const TlsBackend = enum {
    /// Vendored BoringSSL — enables HTTPS tracker support.
    boringssl,
    /// Host/dev-shell BoringSSL — enables HTTPS without compiling vendored C/C++.
    system_boringssl,
    /// No TLS — HTTPS tracker URLs will return error.HttpsNotSupported.
    none,

    pub fn hasBoringSsl(self: TlsBackend) bool {
        return switch (self) {
            .boringssl, .system_boringssl => true,
            .none => false,
        };
    }
};

/// IO backend selection.
///
/// The daemon today is hard-wired to `io_uring` (Linux). The other backends
/// exist as MVPs that compile their respective IO modules (and tests)
/// cleanly, so cross-compilation can be validated even though the daemon
/// itself does not yet run on those backends.
///
/// File-I/O strategy is a separate axis from the readiness layer. POSIX
/// (`pread`/`pwrite` on a thread pool) and mmap (memcpy + msync) trade off
/// against each other; each readiness backend has both variants so that
/// neither tradeoff is hidden inside the other.
pub const IoBackend = enum {
    /// Default: Linux io_uring via `src/io/real_io.zig`. Production
    /// backend. The only flag under which the full daemon is installed.
    io_uring,
    /// Linux epoll readiness + POSIX file-op thread pool via
    /// `src/io/epoll_posix_io.zig`. Used in sandboxes or seccomp policies
    /// that block io_uring.
    epoll_posix,
    /// Linux epoll readiness + mmap-backed file I/O via
    /// `src/io/epoll_mmap_io.zig`. Same readiness layer as `epoll_posix`;
    /// file ops are `memcpy` against a per-fd `mmap` mapping with
    /// `msync(MS_SYNC)` durability.
    epoll_mmap,
    /// macOS / BSD kqueue readiness + POSIX file-op thread pool via
    /// `src/io/kqueue_posix_io.zig`.
    kqueue_posix,
    /// macOS / BSD kqueue readiness + mmap-backed file I/O via
    /// `src/io/kqueue_mmap_io.zig` (memcpy + msync, F_PREALLOCATE for
    /// fallocate emulation).
    kqueue_mmap,
    /// In-process SimIO simulator promoted to a top-level option so test
    /// builds can drop the simulator into code currently hard-wired to
    /// io_uring's `RealIO`. Resolves `backend.RealIO` to `sim_io.SimIO`.
    /// Daemon install is skipped; only the IO module + tests are built.
    sim,
};

/// Cryptographic algorithm backend selection.
pub const CryptoBackend = enum {
    /// Default: our SHA-1 with runtime SHA-NI/AArch64 hardware detection,
    /// our RC4, and std SHA-256.
    varuna,
    /// Zig standard library: std.crypto.hash.Sha1, std.crypto.hash.sha2.Sha256.
    /// RC4 falls back to our implementation (no stdlib RC4).
    stdlib,
    /// BoringSSL: SHA1_Init/SHA256_Init/RC4_set_key.
    /// Requires a BoringSSL-backed TLS mode so BoringSSL is linked.
    boringssl,
};
