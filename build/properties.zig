//! Property tests (tests/properties), driven by Hegel. Nothing else uses it.
//!
//! Hegel's engine is a prebuilt library. The Nix dev shell provides it and names it
//! in VARUNA_LIBHEGEL, so that a build never downloads it. Without it the tests are
//! skipped, with a message.
const std = @import("std");

pub const Options = struct {
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
    varuna_import: []const std.Build.Module.Import,
    test_filters: []const []const u8,
    /// When non-null, wires property tests into the parent `test` step.
    test_step: ?*std.Build.Step,
    /// Automation runner for parallel `--listen=-` execution when unfiltered.
    automation_exe: *std.Build.Step.Compile,
    /// Worker count (`0` = auto, `1` = direct Zig test runner).
    test_jobs: usize,
};

pub fn add(b: *std.Build, options: Options) void {
    const library = b.option([]const u8, "libhegel", "Path of libhegel.a, for the property tests");
    const cases = b.option(u64, "property-cases", "Number of inputs for each property (default: 100)") orelse 100;
    const step = b.step("test-properties", "Run the property tests; needs libhegel, which `nix develop` provides");

    // The library in the dev shell is for this machine.
    if (library == null and !options.target.query.isNative()) return skip(b, options, step, "this is a cross build");
    // As for VARUNA_DEBUG_TLS: Zig does not track environment variables.
    b.graph.poisonCache();
    const path = library orelse b.graph.environ_map.get("VARUNA_LIBHEGEL") orelse
        return skip(b, options, step, "VARUNA_LIBHEGEL is not set. Run them in `nix develop`");
    const hegel = b.lazyDependency("hegel", .{
        .target = options.target,
        .optimize = options.optimize,
        .libhegel = path,
    }) orelse return;

    const tests = b.addTest(.{
        .name = "property-tests",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/properties/all.zig"),
            .target = options.target,
            .optimize = options.optimize,
            .imports = options.varuna_import,
        }),
        .filters = options.test_filters,
    });
    tests.root_module.addImport("hegel", hegel.module("hegel"));
    const settings = b.addOptions();
    settings.addOption(u64, "cases", cases);
    settings.addOption(bool, "cases_given", cases != 100);
    tests.root_module.addOptions("property_options", settings);
    const run_step: *std.Build.Step = if (options.test_filters.len == 0 and options.test_jobs != 1) blk: {
        const run = b.addRunArtifact(options.automation_exe);
        run.addArg("run-tests");
        if (options.test_jobs > 0) run.addArgs(&.{ "--jobs", b.fmt("{d}", .{options.test_jobs}) });
        run.addArgs(&.{ "--label", "property-tests", "--bin" });
        run.addArtifactArg2(tests, .{ .make_absolute = true });
        run.setCwd(b.path("."));
        run.stdio = .inherit;
        // New inputs in each run, not the result of the last one.
        run.has_side_effects = true;
        break :blk &run.step;
    } else blk: {
        const run = b.addRunArtifact(tests);
        // New inputs in each run, not the result of the last one.
        run.has_side_effects = true;
        break :blk &run.step;
    };
    step.dependOn(run_step);
    if (options.test_step) |ts| ts.dependOn(run_step);
}

fn skip(b: *std.Build, options: Options, step: *std.Build.Step, reason: []const u8) void {
    // `verify` takes a line that starts with SKIPPED for the whole step.
    const echo_step = b.addSystemCommand(&.{ "echo", b.fmt("SKIPPED the property tests: {s}.", .{reason}) });
    echo_step.stdio = .inherit;
    echo_step.has_side_effects = true;
    step.dependOn(&echo_step.step);
    if (options.test_step) |ts| {
        const echo_test = b.addSystemCommand(&.{ "echo", b.fmt("  SKIPPED the property tests: {s}.", .{reason}) });
        echo_test.stdio = .inherit;
        echo_test.has_side_effects = true;
        ts.dependOn(&echo_test.step);
    }
}
