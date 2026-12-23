//! Steps that take every program and test of the repository from the steps that
//! exist, so that a new one cannot be left out. Call `add` after the last step.
//!
//! With -Dtui=harness they include the terminal client, whose packages the other
//! steps do not fetch.
const std = @import("std");
const Step = std.Build.Step;
const StepSet = std.array_hash_map.Auto(*Step, void);

/// `left_out` holds programs that the chosen target or backend cannot have.
pub fn add(b: *std.Build, left_out: []const *Step.Compile) void {
    var seen: StepSet = .empty;
    for (b.top_level_steps.values()) |top| visit(b, &seen, &top.step);
    const compile = b.step("compile-all", "Compile every program and test without running them (add -Dtui=harness for the terminal client)");
    // Without a use for its output, a program is analyzed but neither generated
    // nor linked. This works for a target whose libraries are not here.
    const check = b.step("check-all", "Type-check every program and test, also for a target that cannot be linked here");
    for (seen.keys()) |step| {
        if (step.owner != b) continue;
        const program = step.cast(Step.Compile) orelse continue;
        if (program.kind == .lib or std.mem.indexOfScalar(*Step.Compile, left_out, program) != null) continue;
        compile.dependOn(step);
        const copy = if (program.kind == .@"test")
            b.addTest(.{ .name = program.name, .root_module = program.root_module })
        else
            b.addExecutable(.{ .name = program.name, .root_module = program.root_module });
        check.dependOn(&copy.step);
    }
}

fn visit(b: *std.Build, seen: *StepSet, step: *Step) void {
    const entry = seen.getOrPut(b.allocator, step) catch @panic("OOM");
    if (entry.found_existing) return;
    for (step.dependencies.items) |next| visit(b, seen, next);
}
