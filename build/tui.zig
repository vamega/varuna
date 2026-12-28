//! The terminal client and its test harness.
//!
//! They need packages that the daemon does not: libvaxis draws, and Ghostty's
//! terminal emulator checks what was drawn. Zig fetches a lazy package as soon
//! as build.zig asks for it, whatever step runs. So build.zig asks only with
//! -Dtui=..., and without it each step here runs `zig build -Dtui=... <step>`.
//! The client needs libvaxis, the harness also needs Ghostty.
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
    /// Build flags that the nested `-Dtui=...` invocation must inherit.
    forward_args: []const []const u8 = &.{},
};

pub fn add(b: *std.Build, options: Options) void {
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
        return;
    }
    const target = options.target;
    const optimize = options.optimize;

    // libvaxis and Ghostty must share one Unicode module, and Ghostty offers its
    // own for that.
    const ghostty = if (part == .harness) b.lazyDependency("ghostty", .{
        .target = target,
        .optimize = optimize,
        .simd = false,
        .@"emit-lib-vt" = true,
    }) orelse return else null;
    const uucode = if (ghostty) |g| g.module("uucode") else (b.lazyDependency("uucode", .{
        .target = target,
        .optimize = optimize,
        .fields = @as([]const []const u8, &.{ "east_asian_width", "grapheme_break", "general_category", "is_emoji_presentation" }),
    }) orelse return).module("uucode");
    // With its own uucode, libvaxis also fetches a linter and test tools.
    const vaxis = (b.lazyDependency("vaxis", .{
        .target = target,
        .optimize = optimize,
        .external_uucode = true,
    }) orelse return).module("vaxis");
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

    // The harness uses Linux pseudo-terminals.
    const vt = (ghostty orelse return).module("ghostty-vt");
    if (target.result.os.tag != .linux) return;
    const harness = struct {
        fn module(b_: *std.Build, o: Options, path: []const u8, imports: []const std.Build.Module.Import) *std.Build.Module {
            return b_.createModule(.{ .root_source_file = b_.path(path), .target = o.target, .optimize = o.optimize, .imports = imports });
        }
    };
    const harness_imports = [_]std.Build.Module.Import{
        .{ .name = "logging", .module = tui.import_table.get("logging").? },
        .{ .name = "tui", .module = tui },
        .{ .name = "vaxis", .module = vaxis },
        .{ .name = "ghostty-vt", .module = vt },
    };
    const real_test = b.addExecutable(.{ .name = "tui-pty-test", .root_module = harness.module(b, options, "src/tui/harness/real_test.zig", &harness_imports) });
    const shell = b.createModule(.{
        .root_source_file = b.path("src/automation/shell.zig"),
        .target = target,
        .optimize = optimize,
        .imports = options.varuna_import,
    });
    real_test.root_module.addImport("shell", shell);
    const run_real = b.addRunArtifact(real_test);
    run_real.setCwd(b.path("."));
    run_real.has_side_effects = true;
    run_real.stdio = .inherit;
    for ([_]*std.Build.Step.Compile{ client, options.daemon, options.tools }) |program| run_real.addArtifactArg(program);
    run_real.addPassthruArgs();
    const pty_tests = b.addTest(.{ .name = "tui-pty-unit", .root_module = harness.module(b, options, "src/tui/harness/pty.zig", &harness_imports), .filters = options.test_filters });
    const pty_step = b.step("test-tui-pty", steps[3].description);
    pty_step.dependOn(&b.addRunArtifact(pty_tests).step);
    pty_step.dependOn(&run_real.step);

    const load = b.addExecutable(.{ .name = "tui-load", .root_module = harness.module(b, options, "src/tui/harness/load.zig", options.varuna_import) });
    for (harness_imports) |i| load.root_module.addImport(i.name, i.module);
    const measure = b.addRunArtifact(load);
    measure.has_side_effects = true;
    measure.stdio = .inherit;
    measure.addArtifactArg(client);
    measure.addPassthruArgs();
    b.step("measure-tui", steps[4].description).dependOn(&measure.step);
    // The same program as a test: a list that is larger than the default limit
    // for a reply, and a few deltas.
    const long_list = b.addRunArtifact(load);
    long_list.has_side_effects = true;
    long_list.stdio = .inherit;
    long_list.addArtifactArg(client);
    long_list.addArgs(&.{ "10000", "2" });
    pty_step.dependOn(&long_list.step);

    const screen = b.addExecutable(.{ .name = "tui-screen", .root_module = harness.module(b, options, "src/tui/harness/screen.zig", &harness_imports) });
    b.step("install-tui-screen", "Build varuna-tui and tui-screen into zig-out/bin").dependOn(&b.addInstallArtifact(screen, .{}).step);
    const run_screen = b.addRunArtifact(screen);
    run_screen.setCwd(b.path("."));
    run_screen.stdio = .inherit;
    run_screen.addArg("--program");
    run_screen.addArtifactArg(client);
    run_screen.addPassthruArgs();
    b.step("tui-screen", steps[5].description).dependOn(&run_screen.step);
}
