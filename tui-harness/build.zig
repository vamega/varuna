//! Isolated build package for the Linux PTY test and screenshot harness of
//! `varuna-tui`.
//!
//! Kept in its own `build.zig.zon` so Ghostty (and its 25+ nested sub-package
//! build scripts) are never compiled into the root repository's `configurer`
//! binary during ordinary `varuna` or `varuna-tui` builds.
const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const test_filters = b.option(
        []const []const u8,
        "test-filter",
        "Run only tests whose name contains this text (repeatable)",
    ) orelse &.{};

    const client_path = b.option([]const u8, "client-bin", "Path to compiled varuna-tui binary");
    const daemon_path = b.option([]const u8, "daemon-bin", "Path to compiled varuna daemon binary");
    const tools_path = b.option([]const u8, "tools-bin", "Path to compiled varuna-tools binary");
    const repo_root = b.option([]const u8, "repo-root", "Repository root working directory") orelse "..";

    const tls = b.option([]const u8, "tls", "Forwarded -Dtls backend") orelse "boringssl";
    const crypto = b.option([]const u8, "crypto", "Forwarded -Dcrypto backend") orelse "varuna";
    const io = b.option([]const u8, "io", "Forwarded -Dio backend") orelse "io_uring";
    const sqlite = b.option([]const u8, "sqlite", "Forwarded -Dsqlite mode") orelse "system";
    const cares = b.option([]const u8, "cares", "Forwarded -Dcares mode") orelse "bundled";
    const llhttp = b.option([]const u8, "llhttp", "Forwarded -Dllhttp mode") orelse "bundled";
    const dns = b.option([]const u8, "dns", "Forwarded -Ddns backend") orelse "linux";

    const varuna_dep = b.dependency("varuna", .{
        .target = target,
        .optimize = optimize,
        .tls = parseEnum(enum { boringssl, system_boringssl, none }, tls),
        .crypto = parseEnum(enum { varuna, stdlib, boringssl }, crypto),
        .io = parseEnum(enum { io_uring, epoll_posix, epoll_mmap, kqueue_posix, kqueue_mmap, sim }, io),
        .sqlite = parseEnum(enum { system, bundled, amalgamation }, sqlite),
        .cares = parseEnum(enum { system, bundled }, cares),
        .llhttp = parseEnum(enum { system, bundled }, llhttp),
        .dns = parseEnum(enum { linux, varlink, c_ares, threadpool }, dns),
    });

    const ghostty = b.dependency("ghostty", .{
        .target = target,
        .optimize = optimize,
        .simd = false,
        .@"emit-lib-vt" = true,
    });
    const uucode = ghostty.module("uucode");
    const vaxis = b.dependency("vaxis", .{
        .target = target,
        .optimize = optimize,
        .external_uucode = true,
    }).module("vaxis");
    vaxis.addImport("uucode", uucode);
    const vt = ghostty.module("ghostty-vt");

    const logging_mod = varuna_dep.module("logging");
    const varuna_import = [_]std.Build.Module.Import{
        .{ .name = "logging", .module = logging_mod },
        .{ .name = "varuna", .module = varuna_dep.module("varuna") },
        .{ .name = "net_compat", .module = varuna_dep.module("net_compat") },
        .{ .name = "sync_compat", .module = varuna_dep.module("sync_compat") },
        .{ .name = "fs_compat", .module = varuna_dep.module("fs_compat") },
        .{ .name = "posix_compat", .module = varuna_dep.module("posix_compat") },
        .{ .name = "thread_compat", .module = varuna_dep.module("thread_compat") },
    };

    const tui_mod = b.createModule(.{
        .root_source_file = varuna_dep.path("src/tui/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &varuna_import,
    });
    tui_mod.addImport("vaxis", vaxis);

    const harness_imports = [_]std.Build.Module.Import{
        .{ .name = "logging", .module = logging_mod },
        .{ .name = "tui", .module = tui_mod },
        .{ .name = "vaxis", .module = vaxis },
        .{ .name = "ghostty-vt", .module = vt },
    };

    const shell_mod = b.createModule(.{
        .root_source_file = varuna_dep.path("src/automation/shell.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &varuna_import,
    });

    const real_test = b.addExecutable(.{
        .name = "tui-pty-test",
        .root_module = b.createModule(.{
            .root_source_file = varuna_dep.path("src/tui/harness/real_test.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &harness_imports,
        }),
    });
    real_test.root_module.addImport("shell", shell_mod);

    const pty_tests = b.addTest(.{
        .name = "tui-pty-unit",
        .root_module = b.createModule(.{
            .root_source_file = varuna_dep.path("src/tui/harness/pty.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &harness_imports,
        }),
        .filters = test_filters,
    });

    const load = b.addExecutable(.{
        .name = "tui-load",
        .root_module = b.createModule(.{
            .root_source_file = varuna_dep.path("src/tui/harness/load.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &varuna_import,
        }),
    });
    for (harness_imports) |imp| load.root_module.addImport(imp.name, imp.module);

    const screen = b.addExecutable(.{
        .name = "tui-screen",
        .root_module = b.createModule(.{
            .root_source_file = varuna_dep.path("src/tui/harness/screen.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &harness_imports,
        }),
    });

    const compile_step = b.step("compile", "Compile all TUI PTY harness programs and tests");
    const check_step = b.step("check", "Type-check all TUI PTY harness programs and tests");
    for ([_]*std.Build.Step.Compile{ real_test, pty_tests, load, screen }) |prog| {
        compile_step.dependOn(&prog.step);
        const copy = if (prog.kind == .@"test")
            b.addTest(.{ .name = prog.name, .root_module = prog.root_module })
        else
            b.addExecutable(.{ .name = prog.name, .root_module = prog.root_module });
        check_step.dependOn(&copy.step);
    }

    const install_screen_step = b.step("install-tui-screen", "Install tui-screen into prefix/bin");
    install_screen_step.dependOn(&b.addInstallArtifact(screen, .{}).step);

    const pty_step = b.step("test-tui-pty", "Run varuna-tui in a pseudo-terminal and check it with Ghostty");
    pty_step.dependOn(&b.addRunArtifact(pty_tests).step);
    if (client_path != null and daemon_path != null and tools_path != null) {
        const run_real = b.addRunArtifact(real_test);
        run_real.setCwd(.{ .cwd_relative = repo_root });
        run_real.has_side_effects = true;
        run_real.stdio = .inherit;
        run_real.addArgs(&.{ client_path.?, daemon_path.?, tools_path.? });
        run_real.addPassthruArgs();
        pty_step.dependOn(&run_real.step);

        const long_list = b.addRunArtifact(load);
        long_list.setCwd(.{ .cwd_relative = repo_root });
        long_list.has_side_effects = true;
        long_list.stdio = .inherit;
        long_list.addArgs(&.{ client_path.?, "10000", "2" });
        pty_step.dependOn(&long_list.step);
    }

    const measure_step = b.step("measure-tui", "Measure time and memory of varuna-tui with a long list");
    if (client_path) |cp| {
        const measure = b.addRunArtifact(load);
        measure.setCwd(.{ .cwd_relative = repo_root });
        measure.has_side_effects = true;
        measure.stdio = .inherit;
        measure.addArg(cp);
        measure.addPassthruArgs();
        measure_step.dependOn(&measure.step);
    }

    const screen_step = b.step("tui-screen", "Print or save the client's screen after a list of keys");
    if (client_path) |cp| {
        const run_screen = b.addRunArtifact(screen);
        run_screen.setCwd(.{ .cwd_relative = repo_root });
        run_screen.has_side_effects = true;
        run_screen.stdio = .inherit;
        run_screen.addArgs(&.{ "--program", cp });
        run_screen.addPassthruArgs();
        screen_step.dependOn(&run_screen.step);
    }
}

fn parseEnum(comptime T: type, value: []const u8) T {
    return std.meta.stringToEnum(T, value) orelse std.debug.panic("invalid option value '{s}' for {s}", .{ value, @typeName(T) });
}
