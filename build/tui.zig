//! The terminal client and its test harness.
//!
//! `varuna-tui` itself needs only `libvaxis` + `uucode` (`-Dtui=client`).
//! The Linux PTY test / screenshot harness needs Ghostty (`ghostty-vt`), which
//! lives in its own package (`tui-harness/build.zig.zon`) so Ghostty's 25+
//! nested sub-package build scripts are never compiled into the root
//! repository's `configurer` binary and `zig-pkg/` stays outside `src/`.
const std = @import("std");

const Part = enum { none, client, harness };
const Step = struct { name: []const u8, part: Part, description: []const u8 };

const steps = [_]Step{
    .{ .name = "build-tui", .part = .client, .description = "Build varuna-tui, the terminal client" },
    .{ .name = "run-tui", .part = .client, .description = "Run varuna-tui (pass options after --)" },
    .{ .name = "test-tui", .part = .client, .description = "Run the terminal client's in-memory tests (TUI_ACCEPT=1 accepts new screens)" },
    .{ .name = "test-tui-pty", .part = .harness, .description = "Run varuna-tui in a pseudo-terminal and check it with a terminal emulator" },
    .{ .name = "measure-tui", .part = .harness, .description = "Measure time and memory of varuna-tui with a long list (-- [torrents] [deltas])" },
    .{ .name = "tui-screen", .part = .harness, .description = "Print or save the client's screen after a list of keys (see AGENTS.md)" },
};

pub const Options = struct {
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    linkage: ?std.builtin.LinkMode,
    varuna_import: []const std.Build.Module.Import,
    /// The programs that the pseudo-terminal test runs.
    daemon: *std.Build.Step.Compile,
    tools: *std.Build.Step.Compile,
    test_filters: []const []const u8,
    /// Build flags that the nested `-Dtui=...` or harness invocation must inherit.
    forward_args: []const []const u8 = &.{},
};

pub const ExtraChecks = struct {
    compile: ?*std.Build.Step = null,
    check: ?*std.Build.Step = null,
};

pub fn add(b: *std.Build, options: Options) ExtraChecks {
    const part = b.option(Part, "tui", "Configure the terminal client. The tui steps set this themselves") orelse .none;
    if (part == .none) {
        for (steps) |s| {
            const again = b.addSystemCommand(&.{ b.graph.zig_exe, "build", b.fmt("-Dtui={t}", .{s.part}), s.name });
            again.addArg(b.fmt("-Doptimize={t}", .{options.optimize}));
            if (!options.target.query.isNative())
                again.addArg(b.fmt("-Dtarget={s}", .{options.target.query.zigTriple(b.allocator) catch @panic("OOM")}));
            for (options.test_filters) |f| again.addArg(b.fmt("-Dtest-filter={s}", .{f}));
            for (options.forward_args) |arg| again.addArg(arg);
            again.setCwd(b.path("."));
            again.stdio = .inherit;
            again.addArg("--");
            again.addPassthruArgs();
            b.step(s.name, s.description).dependOn(&again.step);
        }
        return .{};
    }
    const target = options.target;
    const optimize = options.optimize;

    const uucode = (b.lazyDependency("uucode", .{
        .target = target,
        .optimize = optimize,
        .fields = @as([]const []const u8, &.{ "east_asian_width", "grapheme_break", "general_category", "is_emoji_presentation" }),
    }) orelse return .{}).module("uucode");
    const vaxis = (b.lazyDependency("vaxis", .{
        .target = target,
        .optimize = optimize,
        .external_uucode = true,
    }) orelse return .{}).module("vaxis");
    vaxis.addImport("uucode", uucode);

    const tui = b.createModule(.{
        .root_source_file = b.path("src/tui/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = options.varuna_import,
    });
    tui.addImport("vaxis", vaxis);
    const tests = b.addTest(.{ .name = "tui-tests", .root_module = tui, .filters = options.test_filters });
    const run_tests = b.addRunArtifact(tests);
    run_tests.setCwd(b.path("."));
    // Snapshots are read at run time, so a cached result proves nothing.
    run_tests.has_side_effects = true;
    b.step("test-tui", steps[2].description).dependOn(&run_tests.step);

    const ctl_api = b.createModule(.{
        .root_source_file = b.path("src/ctl/api_client.zig"),
        .target = target,
        .optimize = optimize,
        .imports = options.varuna_import,
    });
    const client = b.addExecutable(.{
        .name = "varuna-tui",
        .linkage = options.linkage,
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/tui/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = options.varuna_import,
        }),
    });
    client.root_module.addImport("tui", tui);
    client.root_module.addImport("vaxis", vaxis);
    client.root_module.addImport("ctl_api", ctl_api);
    b.step("build-tui", steps[0].description).dependOn(&b.addInstallArtifact(client, .{}).step);
    const run_client = b.addRunArtifact(client);
    run_client.stdio = .inherit;
    run_client.addPassthruArgs();
    b.step("run-tui", steps[1].description).dependOn(&run_client.step);

    // The PTY harness is Linux-only and isolated in `tui-harness/` so
    // Ghostty stays out of the root `build.zig.zon` and `zig-pkg/` stays out of `src/`.
    if (part != .harness or target.result.os.tag != .linux) return .{};

    const pty_cmd = addHarnessCommand(b, options, "test-tui-pty", client, true, true);
    b.step("test-tui-pty", steps[3].description).dependOn(&pty_cmd.step);

    const measure_cmd = addHarnessCommand(b, options, "measure-tui", client, false, true);
    b.step("measure-tui", steps[4].description).dependOn(&measure_cmd.step);

    const screen_cmd = addHarnessCommand(b, options, "tui-screen", client, false, true);
    b.step("tui-screen", steps[5].description).dependOn(&screen_cmd.step);

    const install_screen_cmd = addHarnessCommand(b, options, "install-tui-screen", null, false, false);
    install_screen_cmd.addArg("--prefix");
    const screen_out = install_screen_cmd.addOutputDirectoryArg2("tui-screen-out", .{ .make_absolute = true });
    b.step("install-tui-screen", "Build varuna-tui and tui-screen into zig-out/bin")
        .dependOn(&b.addInstallFileWithDir(screen_out.path(b, "bin/tui-screen"), .bin, "tui-screen").step);

    const compile_cmd = addHarnessCommand(b, options, "compile", null, false, false);
    const check_cmd = addHarnessCommand(b, options, "check", null, false, false);
    return .{
        .compile = &compile_cmd.step,
        .check = &check_cmd.step,
    };
}

fn addHarnessCommand(
    b: *std.Build,
    options: Options,
    sub_step: []const u8,
    client: ?*std.Build.Step.Compile,
    with_daemon_tools: bool,
    passthru: bool,
) *std.Build.Step.Run {
    const cmd = b.addSystemCommand(&.{ b.graph.zig_exe, "build", sub_step });
    cmd.setCwd(b.path("tui-harness"));
    cmd.addArg(b.fmt("-Doptimize={t}", .{options.optimize}));
    if (!options.target.query.isNative()) {
        cmd.addArg(b.fmt("-Dtarget={s}", .{options.target.query.zigTriple(b.allocator) catch @panic("OOM")}));
    }
    for (options.test_filters) |f| cmd.addArg(b.fmt("-Dtest-filter={s}", .{f}));
    for (options.forward_args) |arg| cmd.addArg(arg);
    cmd.addDirectoryArg2(b.path("."), .{ .prefix = "-Drepo-root=", .make_absolute = true });
    if (client) |c| {
        cmd.addArtifactArg2(c, .{ .prefix = "-Dclient-bin=", .make_absolute = true });
    }
    if (with_daemon_tools) {
        cmd.addArtifactArg2(options.daemon, .{ .prefix = "-Ddaemon-bin=", .make_absolute = true });
        cmd.addArtifactArg2(options.tools, .{ .prefix = "-Dtools-bin=", .make_absolute = true });
    }
    cmd.has_side_effects = true;
    cmd.stdio = .inherit;
    if (passthru) {
        cmd.addArg("--");
        cmd.addPassthruArgs();
    }
    return cmd;
}
