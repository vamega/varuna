//! A step that installs the test binaries of `test`, for `test-mutants`, which
//! runs them itself. It takes them from the step, so that none can be left out.
//! Call `add` after the last binary was added to `test_step`.
const std = @import("std");
const Step = std.Build.Step;

pub fn add(b: *std.Build, test_step: *Step) void {
    const only = b.option([]const []const u8, "test-binary", "Install only this binary with `test-binaries` (repeatable)") orelse &.{};
    const step = b.step("test-binaries", "Build the test binaries of `test` into zig-out/tests without running them");
    var seen: std.array_hash_map.Auto(*Step, void) = .empty;
    visit(b, &seen, test_step);
    for (seen.keys()) |found| {
        const program = found.cast(Step.Compile) orelse continue;
        if (program.kind != .@"test") continue;
        const name = nameOf(b, program);
        for (only) |wanted| {
            if (std.mem.eql(u8, wanted, name)) break;
        } else if (only.len > 0) continue;
        step.dependOn(&b.addInstallArtifact(program, .{
            .dest_dir = .{ .override = .{ .custom = "tests" } },
            .dest_sub_path = name,
        }).step);
    }
}

/// `src/io/a.zig` becomes `src.io.a`. Most of the binaries are all named `test`.
fn nameOf(b: *std.Build, program: *Step.Compile) []const u8 {
    const path = program.root_module.root_source_file.?.src_path.sub_path;
    const name = b.allocator.dupe(u8, path[0 .. path.len - ".zig".len]) catch @panic("OOM");
    std.mem.replaceScalar(u8, name, '/', '.');
    return name;
}

fn visit(b: *std.Build, seen: *std.array_hash_map.Auto(*Step, void), step: *Step) void {
    const entry = seen.getOrPut(b.allocator, step) catch @panic("OOM");
    if (entry.found_existing) return;
    for (step.dependencies.items) |next| visit(b, seen, next);
}
