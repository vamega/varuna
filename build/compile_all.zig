//! Steps that take every unique program and test root of the repository from
//! the steps that exist, so that a new one cannot be left out. Call `add` after
//! the last step.
//!
//! Focused single-file test binaries (`tests/*_test.zig`) that are already
//! imported into `tests/all.zig`, as well as filtered copies of `src/root.zig`
//! or `tests/all.zig`, are deduplicated so `compile-all` and `check-all` do not
//! re-analyze and re-link `varuna` 70+ times per edit.
//!
//! With -Dtui=harness they include the terminal client, whose packages the other
//! steps do not fetch.
const std = @import("std");
const Step = std.Build.Step;
const StepSet = std.array_hash_map.Auto(*Step, void);

/// `left_out` holds programs that the chosen target or backend cannot have.
pub fn add(
    b: *std.Build,
    left_out: []const *Step.Compile,
    extra_compile: []const *Step,
    extra_check: []const *Step,
) void {
    var seen: StepSet = .empty;
    for (b.top_level_steps.values()) |top| visit(b, &seen, &top.step);

    // Determine whether the combined `tests/all.zig` test target is present.
    // `tests/all.zig` verifies via its own test that every `tests/*_test.zig`
    // (except `soak_test.zig`, which is an `.exe`) is imported by it.
    var has_combined_tests = false;
    for (seen.keys()) |step| {
        if (step.owner != b) continue;
        const program = step.cast(Step.Compile) orelse continue;
        if (program.kind != .@"test") continue;
        if (rootSubPath(program)) |path| {
            if (std.mem.eql(u8, path, "tests/all.zig")) {
                has_combined_tests = true;
                break;
            }
        }
    }

    const compile = b.step("compile-all", "Compile every unique program and test without running them (add -Dtui=harness for the terminal client)");
    // Without a use for its output, a program is analyzed but neither generated
    // nor linked. This works for a target whose libraries are not here.
    const check = b.step("check-all", "Type-check every unique program and test, also for a target that cannot be linked here");

    var dedup: std.StringHashMapUnmanaged(void) = .empty;
    for (seen.keys()) |step| {
        if (step.owner != b) continue;
        const program = step.cast(Step.Compile) orelse continue;
        if (program.kind == .lib or std.mem.indexOfScalar(*Step.Compile, left_out, program) != null) continue;

        if (rootSubPath(program)) |path| {
            if (has_combined_tests and program.kind == .@"test" and isDirectCombinedTestFile(path)) {
                continue;
            }
            const key = dedupKey(b, program, path);
            const gop = dedup.getOrPut(b.allocator, key) catch @panic("OOM");
            if (gop.found_existing) continue;
        }

        compile.dependOn(step);
        const copy = if (program.kind == .@"test")
            b.addTest(.{ .name = program.name, .root_module = program.root_module })
        else
            b.addExecutable(.{ .name = program.name, .root_module = program.root_module });
        check.dependOn(&copy.step);
    }
    for (extra_compile) |extra| compile.dependOn(extra);
    for (extra_check) |extra| check.dependOn(extra);
}

fn rootSubPath(program: *const Step.Compile) ?[]const u8 {
    const rsf = program.root_module.root_source_file orelse return null;
    return switch (rsf) {
        .src_path => |sp| sp.sub_path,
        else => null,
    };
}

/// True for direct `tests/<name>_test.zig` files (no subdirectory), which are
/// guaranteed to be compiled inside `tests/all.zig`.
fn isDirectCombinedTestFile(path: []const u8) bool {
    if (!std.mem.startsWith(u8, path, "tests/")) return false;
    if (!std.mem.endsWith(u8, path, "_test.zig")) return false;
    const rest = path["tests/".len..];
    return std.mem.indexOfScalar(u8, rest, '/') == null;
}

fn dedupKey(b: *std.Build, program: *const Step.Compile, path: []const u8) []const u8 {
    const mod = program.root_module;
    const cpu_name = if (mod.resolved_target) |rt| rt.result.cpu.model.name else "default";
    return b.fmt("{t}:{s}:{?t}:{?}:{s}", .{
        program.kind,
        path,
        mod.optimize,
        mod.link_libc,
        cpu_name,
    });
}

fn visit(b: *std.Build, seen: *StepSet, step: *Step) void {
    const entry = seen.getOrPut(b.allocator, step) catch @panic("OOM");
    if (entry.found_existing) return;
    for (step.dependencies.items) |next| visit(b, seen, next);
}
