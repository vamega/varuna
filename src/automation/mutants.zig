//! Seeds known bugs one at a time into a scratch copy of the tree and reports
//! which ones `zig build test` misses. The bugs are in `tests/mutants.zon`.

const std = @import("std");
const Shell = @import("shell.zig");
const fs = @import("fs_compat");

const Edit = struct { name: []const u8, file: []const u8, old: []const u8, new: []const u8 };

/// What a build of the daemon and its tests reads, apart from `vendor`.
const copied = [_][]const u8{ "build", "build.zig", "build.zig.zon", "src", "tests", "testdata", "test", "scripts" };
const max_file_bytes = 4 * 1024 * 1024;
/// A mutant may hang. The build and the unmodified suite take about 400 s on a
/// busy machine.
const test_timeout = "900";
/// Set for the tests of a mutant. Its own edit no longer applies there, and the
/// failure of `--check` would hide that the tests miss the bug.
const mutant_run_env = "VARUNA_MUTANT_RUN";

const Verdict = enum { caught, survived, stale, failed_to_run };

const Queue = struct {
    shell: *Shell,
    zig_exe: []const u8,
    /// Runs of edits with the same name.
    mutants: []const []const Edit,
    next: std.atomic.Value(usize) = .init(0),
    counts: [4]std.atomic.Value(u32) = @splat(.init(0)),

    fn work(self: *Queue, dir: []const u8) void {
        while (true) {
            const i = self.next.fetchAdd(1, .monotonic);
            if (i >= self.mutants.len) return;
            var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
            defer arena.deinit();
            const mutant = self.mutants[i];
            const verdict = self.run(arena.allocator(), dir, mutant) catch |err| blk: {
                std.debug.print("{s}: {s}\n", .{ mutant[0].name, @errorName(err) });
                break :blk .failed_to_run;
            };
            _ = self.counts[@backingInt(verdict)].fetchAdd(1, .monotonic);
        }
    }

    fn run(self: *Queue, arena: std.mem.Allocator, dir: []const u8, mutant: []const Edit) !Verdict {
        const name = mutant[0].name;
        for (mutant) |edit| {
            // Start from the original, also after an interrupted run.
            try self.shell.writeFile(
                try fs.path.join(arena, &.{ dir, edit.file }),
                try fs.cwd().readFileAlloc(arena, edit.file, max_file_bytes),
            );
        }
        defer for (mutant) |edit| {
            const original = fs.cwd().readFileAlloc(arena, edit.file, max_file_bytes) catch continue;
            self.shell.writeFile(fs.path.join(arena, &.{ dir, edit.file }) catch continue, original) catch {};
        };
        for (mutant) |edit| {
            const path = try fs.path.join(arena, &.{ dir, edit.file });
            const text = try fs.cwd().readFileAlloc(arena, path, max_file_bytes);
            try self.shell.writeFile(path, try apply(arena, text, edit) orelse {
                std.debug.print("STALE     {s}: text not found in {s}\n", .{ name, edit.file });
                return .stale;
            });
        }

        const out = try self.runTests(arena, dir);
        if (out.passed) {
            std.debug.print("SURVIVED  {s}\n", .{name});
            return .survived;
        }
        const failed = try failedTests(arena, out.stderr);
        if (failed.len == 0) {
            // A compile error or a crash outside a test. Neither shows that a test works.
            std.debug.print("NO TEST   {s}: the build failed without a failing test\n{s}\n", .{ name, tail(out.stderr, 1500) });
            return .failed_to_run;
        }
        std.debug.print("caught    {s} by {d}: {s}\n", .{ name, failed.len, failed[0] });
        return .caught;
    }

    fn runTests(self: *Queue, arena: std.mem.Allocator, dir: []const u8) !struct { passed: bool, stderr: []const u8 } {
        const result = try std.process.run(arena, self.shell.io, .{
            .argv = &.{ "timeout", test_timeout, self.zig_exe, "build", "test", "--summary", "failures" },
            .cwd = .{ .path = dir },
            .environ_map = &self.shell.env,
            .stdout_limit = .limited(64 * 1024 * 1024),
            .stderr_limit = .limited(64 * 1024 * 1024),
        });
        return .{ .passed = result.term == .exited and result.term.exited == 0, .stderr = result.stderr };
    }
};

/// Reads the list and groups it into mutants: runs of edits with the same name.
fn parse(arena: std.mem.Allocator, source: []const u8) ![]const []const Edit {
    // Fields that occur twice, as after a bad merge, are an error too.
    var diagnostics: std.zon.parse.Diagnostics = undefined;
    const edits = std.zon.parse.fromSlice([]const Edit, .{
        .gpa = arena,
        .arena = arena,
        .source = try arena.dupeSentinel(u8, source, 0),
        .diagnostics = &diagnostics,
    }) catch |err| {
        if (err == error.ParseZon) std.debug.print("{f}\nerror: tests/mutants.zon is not a list of `Edit`\n", .{diagnostics.fmt("tests/mutants.zon")});
        return err;
    };
    var mutants: std.ArrayList([]const Edit) = .empty;
    var start: usize = 0;
    while (start < edits.len) {
        var end = start + 1;
        while (end < edits.len and std.mem.eql(u8, edits[end].name, edits[start].name)) end += 1;
        try mutants.append(arena, edits[start..end]);
        start = end;
    }
    return mutants.items;
}

/// The text of a file after an edit, or null if the edit is stale.
fn apply(arena: std.mem.Allocator, text: []const u8, edit: Edit) !?[]const u8 {
    if (std.mem.indexOf(u8, text, edit.old) == null) return null;
    return try std.mem.replaceOwned(u8, arena, text, edit.old, edit.new);
}

/// Fails if an edit cannot be applied. This takes no build, so that a stale entry
/// shows in `zig build test` and not only in the slow run of the mutants.
fn check(arena: std.mem.Allocator, dir: fs.Dir, source: []const u8) !void {
    const mutants = try parse(arena, source);
    if (mutants.len == 0) return error.NoMutants;
    var originals: std.StringHashMapUnmanaged([]const u8) = .empty;
    var stale: usize = 0;
    for (mutants) |mutant| {
        // An edit may need the text of an earlier one of the same mutant.
        var edited: std.StringHashMapUnmanaged([]const u8) = .empty;
        for (mutant, 1..) |edit, next| {
            const text = edited.get(edit.file) orelse originals.get(edit.file) orelse blk: {
                const read = dir.readFileAlloc(arena, edit.file, max_file_bytes) catch |err| {
                    std.debug.print("error: tests/mutants.zon: {s}: cannot read {s}: {t}\n", .{ edit.name, edit.file, err });
                    stale += 1;
                    break;
                };
                try originals.put(arena, edit.file, read);
                break :blk read;
            };
            if (std.mem.indexOf(u8, text, edit.old) == null) {
                std.debug.print("error: tests/mutants.zon: {s}: this text is not in {s} any more:\n{s}\n", .{ edit.name, edit.file, edit.old });
                stale += 1;
                break;
            }
            // Only a later edit needs the result, and a debug build takes long for it.
            if (next < mutant.len) try edited.put(arena, edit.file, (try apply(arena, text, edit)).?);
        }
    }
    if (stale > 0) return error.StaleMutants;
}

test "a broken or stale list of mutants is an error" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "a.zig", .data = "one two" });
    var dir = try fs.cwd().openDir(try fs.path.join(arena, &.{ ".zig-cache/tmp", &tmp.sub_path }), .{});
    defer dir.close();

    const first = ".{.name=\"m\",.file=\"a.zig\",.old=\"one\",.new=\"three\"}";
    const second = ".{.name=\"m\",.file=\"a.zig\",.old=\"three\",.new=\"four\"}";
    const other = ".{.name=\"n\",.file=\"a.zig\",.old=\"three\",.new=\"four\"}";
    try check(arena, dir, ".{" ++ first ++ "}");
    try check(arena, dir, ".{" ++ first ++ "," ++ second ++ "}");
    // Another mutant starts from the original file.
    try std.testing.expectError(error.StaleMutants, check(arena, dir, ".{" ++ first ++ "," ++ other ++ "}"));
    try std.testing.expectError(error.StaleMutants, check(arena, dir, ".{" ++ second ++ "," ++ first ++ "}"));
    try std.testing.expectError(error.StaleMutants, check(arena, dir, ".{.{.name=\"m\",.file=\"b.zig\",.old=\"one\",.new=\"\"}}"));
    // Two entries that a merge has joined.
    try std.testing.expectError(error.ParseZon, check(arena, dir, ".{" ++ first[0 .. first.len - 1] ++ "," ++ other[2..] ++ "}"));
}

/// Usage: `mutants [--check] [--zig-exe PATH] [--jobs N] [NAME...]`
pub fn run(shell: *Shell, args: []const []const u8) !void {
    const arena = shell.arena.allocator();
    var zig_exe: []const u8 = "zig";
    var jobs: usize = 3;
    var wanted: std.ArrayList([]const u8) = .empty;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--check")) {
            if (shell.env.get(mutant_run_env) != null) return;
            return try check(arena, fs.cwd(), try fs.cwd().readFileAlloc(arena, "tests/mutants.zon", max_file_bytes));
        } else if (std.mem.eql(u8, args[i], "--zig-exe") and i + 1 < args.len) {
            i += 1;
            zig_exe = args[i];
        } else if (std.mem.eql(u8, args[i], "--jobs") and i + 1 < args.len) {
            i += 1;
            jobs = try std.fmt.parseInt(usize, args[i], 10);
        } else if (std.mem.startsWith(u8, args[i], "--")) {
            return error.InvalidArgument;
        } else try wanted.append(arena, args[i]);
    }

    const text = try fs.cwd().readFileAlloc(arena, "tests/mutants.zon", max_file_bytes);
    var mutants: std.ArrayList([]const Edit) = .empty;
    for (try parse(arena, text)) |mutant| {
        if (wanted.items.len == 0 or contains(wanted.items, mutant[0].name)) try mutants.append(arena, mutant);
    }
    if (mutants.items.len == 0) return error.NoSuchMutant;

    var queue = Queue{ .shell = shell, .zig_exe = zig_exe, .mutants = mutants.items };
    var threads: std.ArrayList(std.Thread) = .empty;
    const dirs = try arena.alloc([]const u8, @max(1, @min(jobs, mutants.items.len)));
    for (dirs, 0..) |*dir, n| {
        dir.* = try shell.fmt(".zig-cache/mutants/{d}", .{n});
        // The cache of the copy stays, so later runs compile less.
        for (copied) |entry| shell.removeTree(try shell.path(&.{ dir.*, entry }));
        try shell.makePath(dir.*);
        for (copied) |entry| try shell.exec(&.{ "cp", "-a", entry, dir.* }, .{});
        try shell.exec(&.{ "ln", "-sfn", try shell.absPath("vendor"), try shell.path(&.{ dir.*, "vendor" }) }, .{});
    }

    try shell.env.put(mutant_run_env, "1");
    const control = try queue.runTests(arena, dirs[0]);
    if (!control.passed) {
        std.debug.print("{s}\nthe unmodified tests fail; fix them first\n", .{tail(control.stderr, 4000)});
        return error.ControlRunFailed;
    }
    for (dirs) |dir| try threads.append(arena, try std.Thread.spawn(.{}, Queue.work, .{ &queue, dir }));
    for (threads.items) |thread| thread.join();

    inline for (@typeInfo(Verdict).@"enum".field_names, 0..) |name, n| {
        std.debug.print("{s}: {d}\n", .{ name, queue.counts[n].load(.monotonic) });
    }
    if (queue.counts[@backingInt(Verdict.caught)].load(.monotonic) != mutants.items.len) return error.MutantsNotCaught;
}

fn contains(haystack: []const []const u8, needle: []const u8) bool {
    for (haystack) |item| if (std.mem.eql(u8, item, needle)) return true;
    return false;
}

fn tail(text: []const u8, max: usize) []const u8 {
    return text[text.len -| max..];
}

/// Names from the test runner's `error: 'NAME' failed`, `leaked` or `crashed` lines.
fn failedTests(arena: std.mem.Allocator, stderr: []const u8) ![]const []const u8 {
    var names: std.ArrayList([]const u8) = .empty;
    var lines = std.mem.splitScalar(u8, stderr, '\n');
    while (lines.next()) |line| {
        const prefix = "error: '";
        if (!std.mem.startsWith(u8, line, prefix)) continue;
        const end = std.mem.lastIndexOfScalar(u8, line, '\'') orelse continue;
        if (end <= prefix.len) continue;
        const name = line[prefix.len..end];
        if (!contains(names.items, name)) try names.append(arena, name);
    }
    return names.items;
}

test "failedTests reads names once and ignores other errors" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const names = try failedTests(arena.allocator(),
        \\error: 'io.a.test.first' failed: expected 1
        \\error: 'io.a.test.first' leaked 1 allocations
        \\src/a.zig:3:4: error: expected ';'
        \\error: 'it's fine' terminated with signal ABRT
    );
    try std.testing.expectEqual(@as(usize, 2), names.len);
    try std.testing.expectEqualStrings("io.a.test.first", names[0]);
    try std.testing.expectEqualStrings("it's fine", names[1]);
}
