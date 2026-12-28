//! Seeds known bugs one at a time into a scratch copy of the tree and reports
//! which ones `zig build test` misses. The bugs are in `tests/mutants.zon`.
//!
//! Most bugs are caught by a test that takes milliseconds, while the suite takes
//! minutes. So the tool runs the likely tests first and stops at the first that
//! catches the bug: the one that did last time, then those that caught another bug
//! of the same file and the unit tests of that file, then every test. A wrong guess
//! costs time and never changes a verdict, because
//! - a bug survives only if the whole of `zig build test` passes with it, and
//! - a test catches a bug only if it fails with it each time and passes without it
//!   each time, in turns, so that the load of the machine is the same for both.

const std = @import("std");
const printReport = @import("logging").report;
const Shell = @import("shell.zig");
const TestBinary = @import("test_binary.zig");
const fs = @import("fs_compat");
const sync = @import("sync_compat");

const Edit = struct { name: []const u8, file: []const u8, old: []const u8, new: []const u8 };

/// What a build of the daemon and its tests reads, apart from `vendor`.
const copied = [_][]const u8{ "build", "build.zig", "build.zig.zon", "src", "tests", "testdata", "test", "scripts" };
const max_file_bytes = 4 * 1024 * 1024;
/// A mutant may hang. The build and the unmodified suite take about 400 s on a
/// busy machine.
const suite_timeout = "900";
/// For one test. The longest takes about 45 s.
const test_timeout_ms = 300 * std.time.ms_per_s;
/// For a test while looking for one that fails. If it was only slow, it is found
/// to prove nothing, and the whole suite runs it again.
const search_timeout_ms = 120 * std.time.ms_per_s;
/// How often a test must fail with a bug and pass without it.
const rounds = 3;
/// Set for the tests of a mutant. Its own edit no longer applies there, and the
/// failure of `--check` would hide that the tests miss the bug.
const mutant_run_env = "VARUNA_MUTANT_RUN";
const property_binary = "tests.properties.all";
/// Which test caught each bug last time. The tool writes it. A stale line costs
/// time only.
const caught_by_file = "tests/mutants-caught-by.tsv";

/// `unsure`: a test failed, but not each time, or some tests could not run.
const Verdict = enum { caught, survived, unsure, stale, failed_to_run };

/// Worktree-local scratch root so parallel worktrees never collide on locks.
const scratch_root = "zig-out/.mutants";

/// Known binaries of `zig build test-binaries`, ordered smallest-first so lazy
/// builds and full scans try cheap binaries before `tests.all`.
const candidate_binaries = [_][]const u8{
    "src.io.kqueue_posix_io",
    "src.io.kqueue_mmap_io",
    "src.ctl.root",
    "src.automation.main",
    property_binary,
    "src.root",
    "tests.all",
};

/// The names of the tests in one binary of the unmodified copy.
const Tests = struct {
    binary: []const u8,
    names: []const []const u8 = &.{},
    size: u64 = 0,
    state: enum { unloaded, ready, absent } = .unloaded,
};
const Place = struct { binary: usize, index: u32 };
const Guess = struct { why: []const u8, binary: usize, tests: []const u32 };

const Queue = struct {
    shell: *Shell,
    /// For the copies with a bug. Each worker keeps its own warm `.zig-cache`
    /// inside its scratch directory so parallel builds never contend on locks.
    env: *const std.process.Environ.Map,
    zig_exe: []const u8,
    seed: u32,
    /// Optional `--hint <substr>` patterns prioritizing matching tests first.
    hints: []const []const u8,
    /// The unmodified copy.
    base: []const u8,
    /// Lazily populated test binaries (guarded by `base_mutex`).
    binaries: []Tests,
    all_base_built: bool = false,
    base_mutex: sync.Mutex = .{},
    /// Runs of edits with the same name.
    mutants: []const []const Edit,
    /// All of the list, also if only some are wanted.
    known: []const []const Edit,
    next: std.atomic.Value(usize) = .init(0),
    counts: [@typeInfo(Verdict).@"enum".field_names.len]std.atomic.Value(u32) = @splat(.init(0)),
    /// Guards `caught_by` and its file.
    mutex: sync.Mutex = .{},
    caught_by: *CaughtBy,

    fn work(self: *Queue, dir: []const u8) void {
        while (true) {
            const i = self.next.fetchAdd(1, .monotonic);
            if (i >= self.mutants.len) return;
            var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
            defer arena.deinit();
            const mutant = self.mutants[i];
            const verdict = self.run(arena.allocator(), dir, mutant) catch |err| blk: {
                printReport("{s}: {s}\n", .{ mutant[0].name, @errorName(err) });
                break :blk .failed_to_run;
            };
            _ = self.counts[@backingInt(verdict)].fetchAdd(1, .monotonic);
        }
    }

    /// Lazily compiles and indexes one unmodified test binary in `self.base`.
    fn ensureBaseBinary(self: *Queue, binary: usize) !bool {
        self.base_mutex.lock();
        defer self.base_mutex.unlock();
        if (self.binaries[binary].state == .ready) return true;
        if (self.binaries[binary].state == .absent) return false;

        const name = self.binaries[binary].binary;
        if (std.mem.eql(u8, name, property_binary) and self.shell.env.get("VARUNA_LIBHEGEL") == null) {
            self.binaries[binary].state = .absent;
            return false;
        }
        const arena = self.shell.arena.allocator();
        const option = try std.fmt.allocPrint(arena, "-Dtest-binary={s}", .{name});
        const built = try self.zigBuild(arena, self.base, &.{ "test-binaries", option });
        const bin_rel = try fs.path.join(arena, &.{ self.base, "zig-out/tests", name });
        const st = fs.cwd().statFile(bin_rel) catch {
            self.binaries[binary].state = .absent;
            return false;
        };
        if (!built.passed) {
            self.binaries[binary].state = .absent;
            return false;
        }
        const loaded = try (try openBinary(arena, self, self.base, name, self.base)).names(arena, self.shell.io);
        self.binaries[binary].names = loaded;
        self.binaries[binary].size = st.size;
        self.binaries[binary].state = .ready;
        return true;
    }

    /// Builds every unmodified test binary in `self.base` (fallback when lazy
    /// targeted guesses did not catch a mutant).
    fn ensureAllBaseBinaries(self: *Queue) !void {
        self.base_mutex.lock();
        defer self.base_mutex.unlock();
        if (self.all_base_built) return;
        const arena = self.shell.arena.allocator();
        const built = try self.zigBuild(arena, self.base, &.{"test-binaries"});
        if (!built.passed) return error.BaseBuildFailed;
        var dir = try fs.cwd().openDir(try fs.path.join(arena, &.{ self.base, "zig-out/tests" }), .{ .iterate = true });
        defer dir.close();
        var entries = dir.iterate();
        while (try entries.next()) |entry| {
            const idx = binaryIn(self.binaries, entry.name) orelse continue;
            if (self.binaries[idx].state == .ready) continue;
            self.binaries[idx].names = try (try openBinary(arena, self, self.base, self.binaries[idx].binary, self.base)).names(arena, self.shell.io);
            self.binaries[idx].size = (try dir.statFile(entry.name)).size;
            self.binaries[idx].state = .ready;
        }
        for (self.binaries) |*b| if (b.state == .unloaded) {
            b.state = .absent;
        };
        self.all_base_built = true;
    }

    fn run(self: *Queue, arena: std.mem.Allocator, dir: []const u8, mutant: []const Edit) !Verdict {
        const name = mutant[0].name;
        const started = std.Io.Timestamp.now(self.shell.io, .awake);
        defer for (mutant) |edit| self.restore(arena, dir, edit.file) catch {};
        // Start from the original, also after an interrupted run.
        for (mutant) |edit| try self.restore(arena, dir, edit.file);
        for (mutant) |edit| {
            const path = try fs.path.join(arena, &.{ dir, edit.file });
            const text = try fs.cwd().readFileAlloc(arena, path, max_file_bytes);
            try self.shell.writeFile(path, try apply(arena, text, edit) orelse {
                printReport("STALE     {s}: text not found in {s}\n", .{ name, edit.file });
                return .stale;
            });
        }

        var attempt: Attempt = .{
            .queue = self,
            .arena = arena,
            .dir = dir,
            .name = name,
            .builds = try arena.alloc(?bool, self.binaries.len),
            .mutated_names = try arena.alloc(?[]const []const u8, self.binaries.len),
        };
        @memset(attempt.builds, null);
        @memset(attempt.mutated_names, null);

        // Phase 1: explicit `--hint` patterns (builds only the hinted binary).
        if (self.hints.len > 0) {
            for (hintBinaryOrder(self.binaries, self.hints)) |binary_opt| {
                const binary = binary_opt orelse continue;
                if (!try self.ensureBaseBinary(binary)) continue;
                const matched = try matchingTests(arena, self.binaries[binary].names, self.hints);
                if (matched.len == 0) continue;
                if (try attempt.find(binary, matched)) |place| {
                    return self.caught(name, place, "hint", started);
                }
            }
        }

        // Phase 2: exact test that caught this mutant last time (1 binary only).
        const last_catch: ?CaughtBy.Test = blk: {
            self.mutex.lock();
            defer self.mutex.unlock();
            break :blk self.caught_by.map.get(name);
        };
        if (last_catch) |by| {
            if (binaryIn(self.binaries, by.binary)) |binary| {
                if (try self.ensureBaseBinary(binary)) {
                    if (indexOf(self.binaries[binary].names, by.name)) |idx| {
                        if (try attempt.find(binary, &.{idx})) |place| {
                            return self.caught(name, place, "as last time", started);
                        }
                    }
                }
            }
        }

        // Phase 3: same-file unit tests and tests that caught other mutants in
        // the same file (only builds the binaries relevant to `mutant`'s files).
        const near_bins = try relevantBinariesForFile(arena, self.binaries, self.known, &self.mutex, self.caught_by, mutant);
        for (near_bins) |binary| {
            if (!try self.ensureBaseBinary(binary)) continue;
            const tests = blk: {
                self.mutex.lock();
                defer self.mutex.unlock();
                break :blk try sameFileTests(arena, self.binaries, binary, self.known, self.caught_by, mutant);
            };
            if (tests.len == 0) continue;
            if (try attempt.find(binary, tests)) |place| {
                return self.caught(name, place, "same file", started);
            }
        }

        // Phase 4: file-stem heuristic in `tests.all` (e.g. `src/tools/importer.zig`
        // -> tests containing `importer` before scanning all 1,000+ tests).
        if (binaryIn(self.binaries, "tests.all")) |all_bin| {
            const stems = try fileStems(arena, mutant);
            if (stems.len > 0 and try self.ensureBaseBinary(all_bin)) {
                const matched = try matchingTests(arena, self.binaries[all_bin].names, stems);
                if (matched.len > 0) {
                    if (try attempt.find(all_bin, matched)) |place| {
                        return self.caught(name, place, "file stem", started);
                    }
                }
            }
        }

        // Phase 5: full fallback across all binaries (small first), then full suite.
        try self.ensureAllBaseBinaries();
        for (self.binaries, 0..) |tests, binary| {
            if (tests.state != .ready or tests.names.len == 0) continue;
            const all = try arena.alloc(u32, tests.names.len);
            for (all, 0..) |*index, i| index.* = @intCast(i);
            if (try attempt.find(binary, all)) |place| {
                return self.caught(name, place, "all tests", started);
            }
        }

        const suite = try self.runSuite(arena, dir);
        if (suite.passed) {
            if (self.binaryNamed(property_binary) == null or self.binaries[self.binaryNamed(property_binary).?].state != .ready) {
                printReport("UNSURE    {s}: the property tests did not run, and no other test caught it\n", .{name});
                return .unsure;
            }
            // A property test may catch a bug only with some seeds.
            self.mutex.lock();
            defer self.mutex.unlock();
            const last = if (self.caught_by.map.get(name)) |by| by.name else "no test";
            printReport("SURVIVED  {s} with seed 0x{x}; last time caught by: {s}\n", .{ name, self.seed, last });
            return .survived;
        }
        const failed = try failedTests(arena, suite.stderr);
        if (failed.len == 0) {
            // A compile error or a crash outside a test. Neither shows that a test works.
            printReport("NO TEST   {s}: {s} without a failing test\n{s}\n", .{
                name,
                if (suite.timed_out) "stopped after " ++ suite_timeout ++ " s" else "the build failed",
                tail(suite.stderr, 1500),
            });
            return .failed_to_run;
        }
        for (failed) |test_name| for (self.binaries, 0..) |tests, binary| {
            if (tests.state != .ready) continue;
            const index = indexOf(tests.names, test_name) orelse continue;
            // It may have failed before, and only then not each time.
            attempt.doubtful.clearRetainingCapacity();
            const place = try attempt.find(binary, &.{index}) orelse continue;
            return self.caught(name, place, "suite", started);
        };
        printReport("UNSURE    {s}: not each time, or also without the bug: {s}\n", .{ name, failed[0] });
        return .unsure;
    }

    fn caught(self: *Queue, name: []const u8, place: Place, why: []const u8, started: std.Io.Timestamp) !Verdict {
        const tests = self.binaries[place.binary];
        const seconds = started.durationTo(.now(self.shell.io, .awake)).toSeconds();
        printReport("caught    {s} by {s} ({s}, {s}, {d} s)\n", .{ name, tests.names[place.index], tests.binary, why, seconds });
        self.mutex.lock();
        defer self.mutex.unlock();
        if (try self.caught_by.put(name, .{ .binary = tests.binary, .name = tests.names[place.index] })) try self.caught_by.save(self.shell);
        return .caught;
    }

    fn restore(self: *Queue, arena: std.mem.Allocator, dir: []const u8, file: []const u8) !void {
        const original = try fs.cwd().readFileAlloc(arena, try fs.path.join(arena, &.{ self.base, file }), max_file_bytes);
        try self.shell.writeFile(try fs.path.join(arena, &.{ dir, file }), original);
    }

    fn binaryNamed(self: *const Queue, name: []const u8) ?usize {
        return binaryIn(self.binaries, name);
    }

    fn zigBuild(self: *Queue, arena: std.mem.Allocator, dir: []const u8, args: []const []const u8) !struct { passed: bool, timed_out: bool, stderr: []const u8 } {
        const argv = try std.mem.concat(arena, []const u8, &.{ &.{ "timeout", suite_timeout, self.zig_exe, "build" }, args });
        const result = try std.process.run(arena, self.shell.io, .{
            .argv = argv,
            .cwd = .{ .path = dir },
            .environ_map = self.env,
            .stdout_limit = .limited(64 * 1024 * 1024),
            .stderr_limit = .limited(64 * 1024 * 1024),
        });
        const code = if (result.term == .exited) result.term.exited else 255;
        return .{ .passed = code == 0, .timed_out = code == 124, .stderr = result.stderr };
    }

    fn runSuite(self: *Queue, arena: std.mem.Allocator, dir: []const u8) !@typeInfo(@typeInfo(@TypeOf(zigBuild)).@"fn".return_type.?).error_union.payload {
        const seed = try std.fmt.allocPrint(arena, "--seed=0x{x}", .{self.seed});
        return self.zigBuild(arena, dir, &.{ "test", "--summary", "failures", seed });
    }
};

/// The search for a test that catches one mutant.
const Attempt = struct {
    queue: *Queue,
    arena: std.mem.Allocator,
    dir: []const u8,
    name: []const u8,
    /// Whether each binary compiles, once that is known.
    builds: []?bool,
    /// Test names of each compiled mutated binary, so indices are mapped by
    /// name even when a mutant alters lazy comptime test registration order.
    mutated_names: []?[]const []const u8,
    /// Tests that failed, but do not prove anything.
    doubtful: std.ArrayList(Place) = .empty,

    /// Runs tests until one catches the mutant.
    fn find(self: *Attempt, binary: usize, tests: []const u32) !?Place {
        if (!try self.build(binary)) return null;
        const io = self.queue.shell.io;
        const mutated = try self.open(self.dir, binary);
        const mut_names = self.mutated_names[binary] orelse blk: {
            const loaded = try mutated.names(self.arena, io);
            self.mutated_names[binary] = loaded;
            break :blk loaded;
        };
        const orig_names = self.queue.binaries[binary].names;
        var mapped = try mapIndicesByName(self.arena, orig_names, mut_names, tests, self.doubtful.items, binary);
        while (mapped.items.len > 0) {
            const mut_indices = try self.arena.alloc(u32, mapped.items.len);
            for (mapped.items, mut_indices) |item, *dst| dst.* = item.mutated;
            const failure = (try mutated.run(io, mut_indices, search_timeout_ms)).failure orelse return null;
            const item = mapped.items[failure.position];
            const place: Place = .{ .binary = binary, .index = item.original };
            const evidence = try confirm(Pair{
                .io = io,
                .original = try self.open(self.queue.base, binary),
                .mutated = mutated,
                .original_index = item.original,
                .mutated_index = item.mutated,
            });
            if (evidence == .steady) return place;
            printReport("          {s}: {s} {s}, which proves nothing\n", .{ self.name, orig_names[item.original], switch (evidence) {
                .steady => unreachable,
                .fails_anyway => "fails without the bug too",
                .unsteady => "failed once and then passed",
            } });
            try self.doubtful.append(self.arena, place);
            try mapped.replaceRange(self.arena, 0, failure.position + 1, &.{});
        }
        return null;
    }

    fn build(self: *Attempt, binary: usize) !bool {
        if (self.builds[binary] == null) {
            const name = self.queue.binaries[binary].binary;
            // Never run the binary of the last mutant.
            fs.cwd().deleteFile(try fs.path.join(self.arena, &.{ self.dir, "zig-out/tests", name })) catch |err| if (err != error.FileNotFound) return err;
            const option = try std.fmt.allocPrint(self.arena, "-Dtest-binary={s}", .{name});
            // If it does not compile, the whole suite decides.
            self.builds[binary] = (try self.queue.zigBuild(self.arena, self.dir, &.{ "test-binaries", option })).passed;
        }
        return self.builds[binary].?;
    }

    fn open(self: *Attempt, dir: []const u8, binary: usize) !TestBinary {
        return openBinary(self.arena, self.queue, dir, self.queue.binaries[binary].binary, self.dir);
    }
};

const MappedIndex = struct { original: u32, mutated: u32 };

/// Maps unmodified test indices onto the mutated binary's indices by exact test
/// name, skipping doubtful places and tests absent from the mutated binary.
fn mapIndicesByName(
    arena: std.mem.Allocator,
    orig_names: []const []const u8,
    mut_names: []const []const u8,
    orig_indices: []const u32,
    doubtful: []const Place,
    binary: usize,
) !std.ArrayList(MappedIndex) {
    var by_name: std.StringHashMapUnmanaged(u32) = .empty;
    try by_name.ensureTotalCapacity(arena, @intCast(mut_names.len));
    for (mut_names, 0..) |name, i| by_name.putAssumeCapacity(name, @intCast(i));

    var mapped: std.ArrayList(MappedIndex) = .empty;
    for (orig_indices) |orig_index| {
        const place: Place = .{ .binary = binary, .index = orig_index };
        var skip = false;
        for (doubtful) |other| if (std.meta.eql(place, other)) {
            skip = true;
            break;
        };
        if (skip) continue;
        const mut_index = by_name.get(orig_names[orig_index]) orelse continue;
        try mapped.append(arena, .{ .original = orig_index, .mutated = mut_index });
    }
    return mapped;
}

/// `log_dir` is the directory of the worker, because all of them use the binaries
/// of the unmodified copy.
fn openBinary(arena: std.mem.Allocator, queue: *const Queue, dir: []const u8, name: []const u8, log_dir: []const u8) !TestBinary {
    return .{
        .path = try fs.path.join(arena, &.{ queue.shell.root, dir, "zig-out/tests", name }),
        .cwd = dir,
        .env = queue.env,
        .seed = queue.seed,
        .log = try fs.path.join(arena, &.{ log_dir, "last-test.log" }),
    };
}

/// One test with and without the bug.
const Pair = struct {
    io: std.Io,
    original: TestBinary,
    mutated: TestBinary,
    original_index: u32,
    mutated_index: u32,

    fn run(self: Pair, which: enum { original, mutated }, limit_ms: u64) !TestBinary.Run {
        return switch (which) {
            .original => self.original.run(self.io, &.{self.original_index}, limit_ms),
            .mutated => self.mutated.run(self.io, &.{self.mutated_index}, limit_ms),
        };
    }
};

/// Whether a test that failed once fails because of the bug. One that is broken
/// anyway, or that depends on timing, does not show that the bug would be noticed.
fn confirm(pair: anytype) !enum { steady, fails_anyway, unsteady } {
    // The first failure was the first round.
    for (1..rounds) |_| {
        const original = try pair.run(.original, test_timeout_ms);
        if (original.failure != null) return .fails_anyway;
        const mutated = try pair.run(.mutated, @min(test_timeout_ms, 60 * std.time.ms_per_s + 10 * original.ms));
        if (mutated.failure == null) return .unsteady;
    }
    if ((try pair.run(.original, test_timeout_ms)).failure != null) return .fails_anyway;
    return .steady;
}

/// Which test caught each mutant last time.
const CaughtBy = struct {
    arena: std.mem.Allocator,
    map: std.StringHashMapUnmanaged(Test) = .empty,

    const Test = struct { binary: []const u8, name: []const u8 };

    /// Lines that make no sense are left out, as after a merge.
    fn parse(arena: std.mem.Allocator, text: []const u8) !CaughtBy {
        var self: CaughtBy = .{ .arena = arena };
        var lines = std.mem.tokenizeScalar(u8, text, '\n');
        while (lines.next()) |line| {
            var fields = std.mem.splitScalar(u8, line, '\t');
            const mutant = fields.first();
            const binary = fields.next() orelse continue;
            try self.map.put(arena, mutant, .{ .binary = binary, .name = fields.next() orelse continue });
        }
        return self;
    }

    /// Forgets the mutants that are not in the list any more.
    fn keepOnly(self: *CaughtBy, known: []const []const Edit) !void {
        const old = self.map;
        self.map = .empty;
        for (known) |mutant| if (old.get(mutant[0].name)) |by| try self.map.put(self.arena, mutant[0].name, by);
    }

    /// Returns whether it is new.
    fn put(self: *CaughtBy, mutant: []const u8, by: Test) !bool {
        if (self.map.get(mutant)) |old| if (std.mem.eql(u8, old.binary, by.binary) and std.mem.eql(u8, old.name, by.name)) return false;
        try self.map.put(self.arena, try self.arena.dupe(u8, mutant), by);
        return true;
    }

    fn render(self: *const CaughtBy, arena: std.mem.Allocator) ![]const u8 {
        var lines: std.ArrayList([]const u8) = .empty;
        var entries = self.map.iterator();
        while (entries.next()) |entry| try lines.append(arena, try std.fmt.allocPrint(arena, "{s}\t{s}\t{s}\n", .{ entry.key_ptr.*, entry.value_ptr.binary, entry.value_ptr.name }));
        std.mem.sort([]const u8, lines.items, {}, lessThan);
        return std.mem.concat(arena, u8, lines.items);
    }

    fn lessThan(_: void, a: []const u8, b: []const u8) bool {
        return std.mem.lessThan(u8, a, b);
    }

    fn save(self: *const CaughtBy, shell: *Shell) !void {
        var scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer scratch.deinit();
        try shell.writeFile(caught_by_file, try self.render(scratch.allocator()));
    }
};

/// What to run for a mutant, in this order. It ends with every test there is.
fn guess(arena: std.mem.Allocator, binaries: []const Tests, known: []const []const Edit, caught_by: *const CaughtBy, mutant: []const Edit) ![]const Guess {
    var guesses: std.ArrayList(Guess) = .empty;
    if (find(binaries, caught_by, mutant[0].name)) |place| {
        try guesses.append(arena, .{ .why = "as last time", .binary = place.binary, .tests = try arena.dupe(u32, &.{place.index}) });
    }
    const near = try arena.alloc(std.ArrayList(u32), binaries.len);
    @memset(near, .empty);
    for (known) |other| {
        if (std.mem.eql(u8, other[0].name, mutant[0].name) or !shareFile(other, mutant)) continue;
        const place = find(binaries, caught_by, other[0].name) orelse continue;
        if (std.mem.indexOfScalar(u32, near[place.binary].items, place.index) == null) try near[place.binary].append(arena, place.index);
    }
    for (binaries, near) |tests, *list| for (tests.names, 0..) |name, i| {
        const index: u32 = @intCast(i);
        for (mutant) |edit| if (isInFile(tests.binary, name, edit.file)) {
            if (std.mem.indexOfScalar(u32, list.items, index) == null) try list.append(arena, index);
        };
    };
    for (near, 0..) |list, binary| if (list.items.len > 0) try guesses.append(arena, .{ .why = "same file", .binary = binary, .tests = list.items });
    for (binaries, 0..) |tests, binary| {
        const all = try arena.alloc(u32, tests.names.len);
        for (all, 0..) |*index, i| index.* = @intCast(i);
        try guesses.append(arena, .{ .why = "all tests", .binary = binary, .tests = all });
    }
    return guesses.items;
}

fn find(binaries: []const Tests, caught_by: *const CaughtBy, mutant: []const u8) ?Place {
    const by = caught_by.map.get(mutant) orelse return null;
    const binary = binaryIn(binaries, by.binary) orelse return null;
    return .{ .binary = binary, .index = indexOf(binaries[binary].names, by.name) orelse return null };
}

fn binaryIn(binaries: []const Tests, name: []const u8) ?usize {
    for (binaries, 0..) |tests, i| if (std.mem.eql(u8, tests.binary, name)) return i;
    return null;
}

fn indexOf(names: []const []const u8, wanted: []const u8) ?u32 {
    for (names, 0..) |name, i| if (std.mem.eql(u8, name, wanted)) return @intCast(i);
    return null;
}

fn shareFile(a: []const Edit, b: []const Edit) bool {
    for (a) |one| for (b) |other| if (std.mem.eql(u8, one.file, other.file)) return true;
    return false;
}

/// Whether a test stands in `file`. Zig names it after the path from the folder of
/// the root file, which `binary` names: `src.root` has the test `io.ring.test.x`.
fn isInFile(binary: []const u8, test_name: []const u8, file: []const u8) bool {
    const folder = if (std.mem.lastIndexOfScalar(u8, binary, '.')) |end| binary[0 .. end + 1] else "";
    const path = std.mem.cutSuffix(u8, file, ".zig") orelse return false;
    if (path.len < folder.len) return false;
    const module = path[folder.len..];
    if (test_name.len <= module.len or test_name[module.len] != '.') return false;
    return sameWithDots(path[0..folder.len], folder) and sameWithDots(module, test_name[0..module.len]);
}

fn sameWithDots(path: []const u8, dotted: []const u8) bool {
    for (path, dotted) |a, b| if (b != if (a == '/') '.' else a) return false;
    return true;
}

/// Orders candidate binaries for `--hint`: if any hint looks like an
/// integration test (`_test`), try `tests.all` before `src.root`.
fn hintBinaryOrder(binaries: []const Tests, hints: []const []const u8) [candidate_binaries.len]?usize {
    var order: [candidate_binaries.len]?usize = @splat(null);
    var prefers_integration = false;
    for (hints) |h| {
        if (std.mem.indexOf(u8, h, "_test") != null) {
            prefers_integration = true;
            break;
        }
    }
    var n: usize = 0;
    const preferred = if (prefers_integration) [_][]const u8{ "tests.all", "src.root", property_binary } else [_][]const u8{ "src.root", "tests.all", property_binary };
    for (preferred) |name| {
        if (binaryIn(binaries, name)) |idx| {
            if (n < order.len) {
                order[n] = idx;
                n += 1;
            }
        }
    }
    for (binaries, 0..) |_, idx| {
        var already = false;
        for (order[0..n]) |existing| if (existing == idx) {
            already = true;
            break;
        };
        if (!already and n < order.len) {
            order[n] = idx;
            n += 1;
        }
    }
    return order;
}

fn matchingTests(arena: std.mem.Allocator, names: []const []const u8, needles: []const []const u8) ![]const u32 {
    var list: std.ArrayList(u32) = .empty;
    for (names, 0..) |name, i| {
        for (needles) |needle| {
            if (needle.len > 0 and std.mem.indexOf(u8, name, needle) != null) {
                try list.append(arena, @intCast(i));
                break;
            }
        }
    }
    return list.items;
}

fn relevantBinariesForFile(
    arena: std.mem.Allocator,
    binaries: []const Tests,
    known: []const []const Edit,
    mutex: *sync.Mutex,
    caught_by: *const CaughtBy,
    mutant: []const Edit,
) ![]const usize {
    var result: std.ArrayList(usize) = .empty;
    {
        mutex.lock();
        defer mutex.unlock();
        for (known) |other| {
            if (std.mem.eql(u8, other[0].name, mutant[0].name) or !shareFile(other, mutant)) continue;
            const by = caught_by.map.get(other[0].name) orelse continue;
            const idx = binaryIn(binaries, by.binary) orelse continue;
            if (std.mem.indexOfScalar(usize, result.items, idx) == null) try result.append(arena, idx);
        }
    }
    for (mutant) |edit| {
        const target_bin: []const u8 = if (std.mem.startsWith(u8, edit.file, "src/ctl/"))
            "src.ctl.root"
        else if (std.mem.startsWith(u8, edit.file, "src/automation/"))
            "src.automation.main"
        else if (std.mem.eql(u8, edit.file, "src/io/kqueue_posix_io.zig"))
            "src.io.kqueue_posix_io"
        else if (std.mem.eql(u8, edit.file, "src/io/kqueue_mmap_io.zig"))
            "src.io.kqueue_mmap_io"
        else
            "src.root";
        if (binaryIn(binaries, target_bin)) |idx| {
            if (std.mem.indexOfScalar(usize, result.items, idx) == null) try result.append(arena, idx);
        }
    }
    return result.items;
}

fn sameFileTests(
    arena: std.mem.Allocator,
    binaries: []const Tests,
    binary: usize,
    known: []const []const Edit,
    caught_by: *const CaughtBy,
    mutant: []const Edit,
) ![]const u32 {
    var list: std.ArrayList(u32) = .empty;
    for (known) |other| {
        if (std.mem.eql(u8, other[0].name, mutant[0].name) or !shareFile(other, mutant)) continue;
        const place = find(binaries, caught_by, other[0].name) orelse continue;
        if (place.binary != binary) continue;
        if (std.mem.indexOfScalar(u32, list.items, place.index) == null) try list.append(arena, place.index);
    }
    const tests = binaries[binary];
    for (tests.names, 0..) |name, i| {
        const index: u32 = @intCast(i);
        for (mutant) |edit| if (isInFile(tests.binary, name, edit.file)) {
            if (std.mem.indexOfScalar(u32, list.items, index) == null) try list.append(arena, index);
        };
    }
    return list.items;
}

/// Extracts non-generic filename stems (e.g. `src/tools/importer.zig` -> `"importer"`).
fn fileStems(arena: std.mem.Allocator, mutant: []const Edit) ![]const []const u8 {
    var stems: std.ArrayList([]const u8) = .empty;
    for (mutant) |edit| {
        const base = fs.path.basename(edit.file);
        const stem = std.mem.cutSuffix(u8, base, ".zig") orelse continue;
        if (stem.len < 4 or std.mem.eql(u8, stem, "root") or std.mem.eql(u8, stem, "main") or std.mem.eql(u8, stem, "types")) continue;
        if (!contains(stems.items, stem)) try stems.append(arena, stem);
    }
    return stems.items;
}

test "the likely tests come first, and every test comes last" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const binaries = [_]Tests{
        .{ .binary = "src.root", .size = 0, .names = &.{ "io.a.test.one", "io.ab.test.two", "io.a.T(io.x).test.three", "net.a.test.four" } },
        .{ .binary = "tests.all", .size = 0, .names = &.{ "io.a.test.one", "x_test.test.five", "x_test.test.six" } },
        .{ .binary = "src.automation.main", .size = 0, .names = &.{"io.a.test.one"} },
    };
    const known = [_][]const Edit{
        &.{.{ .name = "m", .file = "src/io/a.zig", .old = "", .new = "" }},
        &.{.{ .name = "same file", .file = "src/io/a.zig", .old = "", .new = "" }},
        &.{.{ .name = "other file", .file = "src/io/b.zig", .old = "", .new = "" }},
    };
    // The test of the last line has a new name since.
    var caught_by = try CaughtBy.parse(arena, "m\ttests.all\tx_test.test.six\nsame file\ttests.all\tx_test.test.five\nother file\tsrc.root\tnet.a.test.four\nbroken\n");
    const guesses = try guess(arena, &binaries, &known, &caught_by, known[0]);
    const expected = [_]Guess{
        .{ .why = "as last time", .binary = 1, .tests = &.{2} },
        .{ .why = "same file", .binary = 0, .tests = &.{ 0, 2 } },
        .{ .why = "same file", .binary = 1, .tests = &.{1} },
        .{ .why = "all tests", .binary = 0, .tests = &.{ 0, 1, 2, 3 } },
        .{ .why = "all tests", .binary = 1, .tests = &.{ 0, 1, 2 } },
        .{ .why = "all tests", .binary = 2, .tests = &.{0} },
    };
    try std.testing.expectEqualDeep(@as([]const Guess, &expected), guesses);

    // A test that is gone and a mutant that is new leave the rest.
    caught_by = try CaughtBy.parse(arena, "m\ttests.all\tx_test.test.gone\n");
    try std.testing.expectEqualDeep(@as([]const Guess, &.{ expected[1], expected[3], expected[4], expected[5] }), try guess(arena, &binaries, &known, &caught_by, known[0]));
}

test "what caught a mutant is kept in order of the names, and only for mutants in the list" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var caught_by = try CaughtBy.parse(arena, "b\tx\tone\n");
    try std.testing.expect(!try caught_by.put("b", .{ .binary = "x", .name = "one" }));
    try std.testing.expect(try caught_by.put("b", .{ .binary = "x", .name = "two" }));
    try std.testing.expect(try caught_by.put("a", .{ .binary = "y", .name = "it's \"fine\"" }));
    try std.testing.expect(try caught_by.put("removed", .{ .binary = "y", .name = "z" }));
    try caught_by.keepOnly(&.{ &.{.{ .name = "a", .file = "", .old = "", .new = "" }}, &.{.{ .name = "b", .file = "", .old = "", .new = "" }} });
    const text = "a\ty\tit's \"fine\"\nb\tx\ttwo\n";
    try std.testing.expectEqualStrings(text, try caught_by.render(arena));
    try std.testing.expectEqualStrings(text, try (try CaughtBy.parse(arena, text)).render(arena));
}

test "a test catches a bug only if it fails each time with it and never without it" {
    const Fake = struct {
        original: [rounds]bool,
        mutated: [rounds - 1]bool,
        runs: *[2]usize,

        fn run(self: @This(), which: enum { original, mutated }, limit_ms: u64) !TestBinary.Run {
            const n = self.runs[@backingInt(which)];
            self.runs[@backingInt(which)] += 1;
            const passes = if (which == .original) self.original[n] else self.mutated[n];
            // A slow test gets more time before it counts as one that hangs.
            if (which == .mutated) try std.testing.expectEqual(80_000, limit_ms);
            return .{ .failure = if (passes) null else .{ .position = 0, .how = .failed }, .ms = 2_000 };
        }
    };
    var runs: [2]usize = @splat(0);
    try std.testing.expectEqual(.steady, try confirm(Fake{ .original = @splat(true), .mutated = @splat(false), .runs = &runs }));
    try std.testing.expectEqual([2]usize{ rounds, rounds - 1 }, runs);
    for (0..rounds) |n| {
        runs = @splat(0);
        var fake: Fake = .{ .original = @splat(true), .mutated = @splat(false), .runs = &runs };
        fake.original[n] = false;
        try std.testing.expectEqual(.fails_anyway, try confirm(fake));
        if (n == rounds - 1) break;
        runs = @splat(0);
        fake = .{ .original = @splat(true), .mutated = @splat(false), .runs = &runs };
        fake.mutated[n] = true;
        try std.testing.expectEqual(.unsteady, try confirm(fake));
    }
}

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
        if (err == error.ParseZon) printReport("{f}\nerror: tests/mutants.zon is not a list of `Edit`\n", .{diagnostics.fmt("tests/mutants.zon")});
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
                    printReport("error: tests/mutants.zon: {s}: cannot read {s}: {t}\n", .{ edit.name, edit.file, err });
                    stale += 1;
                    break;
                };
                try originals.put(arena, edit.file, read);
                break :blk read;
            };
            if (std.mem.indexOf(u8, text, edit.old) == null) {
                printReport("error: tests/mutants.zon: {s}: this text is not in {s} any more:\n{s}\n", .{ edit.name, edit.file, edit.old });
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

/// Usage: `mutants [--check] [--clean] [--zig-exe PATH] [--jobs N] [--seed N] [--hint SUBSTR]... [NAME...]`
pub fn run(shell: *Shell, args: []const []const u8) !void {
    const arena = shell.arena.allocator();
    var zig_exe: []const u8 = "zig";
    var jobs: usize = 3;
    var clean_after = false;
    // New random inputs in each run, as in `zig build test`.
    var seed: u32 = @truncate(@as(u96, @bitCast(std.Io.Timestamp.now(shell.io, .real).toNanoseconds())));
    var wanted: std.ArrayList([]const u8) = .empty;
    var hints: std.ArrayList([]const u8) = .empty;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--check")) {
            if (shell.env.get(mutant_run_env) != null) return;
            return try check(arena, fs.cwd(), try fs.cwd().readFileAlloc(arena, "tests/mutants.zon", max_file_bytes));
        } else if (std.mem.eql(u8, args[i], "--clean")) {
            clean_after = true;
        } else if (std.mem.eql(u8, args[i], "--zig-exe") and i + 1 < args.len) {
            i += 1;
            zig_exe = args[i];
        } else if (std.mem.eql(u8, args[i], "--jobs") and i + 1 < args.len) {
            i += 1;
            jobs = try std.fmt.parseInt(usize, args[i], 10);
        } else if (std.mem.eql(u8, args[i], "--seed") and i + 1 < args.len) {
            i += 1;
            seed = try std.fmt.parseInt(u32, args[i], 0);
        } else if (std.mem.eql(u8, args[i], "--hint") and i + 1 < args.len) {
            i += 1;
            if (args[i].len > 0) try hints.append(arena, args[i]);
        } else if (std.mem.startsWith(u8, args[i], "--")) {
            return error.InvalidArgument;
        } else try wanted.append(arena, args[i]);
    }

    if (clean_after and wanted.items.len == 0) {
        fs.cwd().deleteTree(scratch_root) catch {};
        printReport("cleaned {s}\n", .{scratch_root});
        return;
    }

    try shell.makePath(scratch_root);
    // The system drops the lock when this process ends.
    _ = fs.cwd().createFile(scratch_root ++ "/lock", .{ .lock = .exclusive, .lock_nonblocking = true }) catch |err| {
        if (err == error.WouldBlock) printReport("another run of the mutants uses this worktree\n", .{});
        return err;
    };

    const known = try parse(arena, try fs.cwd().readFileAlloc(arena, "tests/mutants.zon", max_file_bytes));
    var mutants: std.ArrayList([]const Edit) = .empty;
    for (known) |mutant| {
        if (wanted.items.len == 0 or contains(wanted.items, mutant[0].name)) try mutants.append(arena, mutant);
    }
    for (wanted.items) |name| {
        for (known) |mutant| {
            if (std.mem.eql(u8, mutant[0].name, name)) break;
        } else {
            printReport("there is no mutant {s}\n", .{name});
            return error.NoSuchMutant;
        }
    }
    var caught_by = try CaughtBy.parse(arena, fs.cwd().readFileAlloc(arena, caught_by_file, max_file_bytes) catch |err| switch (err) {
        error.FileNotFound => "",
        else => return err,
    });
    try caught_by.keepOnly(known);

    const base = scratch_root ++ "/base";
    try copyTree(shell, base);
    fs.cwd().deleteTree(base ++ "/zig-out") catch {};
    try shell.env.put(mutant_run_env, "1");
    printReport("running {d} mutant(s) with lazy base builds; the seed is 0x{x}\n", .{ mutants.items.len, seed });
    if (shell.env.get("VARUNA_LIBHEGEL") == null) {
        printReport("WARNING: the property tests cannot run here, because VARUNA_LIBHEGEL is not set. Use `nix develop`.\n", .{});
    }

    var env = try shell.env.clone(arena);
    _ = env.swapRemove("ZIG_LOCAL_CACHE_DIR");

    const binaries = try arena.alloc(Tests, candidate_binaries.len);
    for (binaries, candidate_binaries) |*dst, bin_name| {
        dst.* = .{ .binary = bin_name };
    }
    var queue = Queue{
        .shell = shell,
        .env = &env,
        .zig_exe = zig_exe,
        .seed = seed,
        .hints = hints.items,
        .base = base,
        .binaries = binaries,
        .mutants = mutants.items,
        .known = known,
        .caught_by = &caught_by,
    };

    const dirs = try arena.alloc([]const u8, @max(1, @min(jobs, mutants.items.len)));
    for (dirs, 0..) |*dir, n| {
        dir.* = try shell.fmt("{s}/{d}", .{ scratch_root, n });
        try copyTree(shell, dir.*);
    }
    // Keep worker caches warm for focused runs (`wanted.len > 0`); clean up on
    // full sweeps (where 895 mutants grow worker caches to ~25 GB) or `--clean`.
    const drop_workers = wanted.items.len == 0 or clean_after;
    defer if (drop_workers) for (dirs) |dir| fs.cwd().deleteTree(dir) catch {};
    var threads: std.ArrayList(std.Thread) = .empty;
    for (dirs) |dir| try threads.append(arena, try std.Thread.spawn(.{}, Queue.work, .{ &queue, dir }));
    for (threads.items) |thread| thread.join();

    inline for (@typeInfo(Verdict).@"enum".field_names, 0..) |name, n| {
        printReport("{s}: {d}\n", .{ name, queue.counts[n].load(.monotonic) });
    }
    if (queue.counts[@backingInt(Verdict.caught)].load(.monotonic) != mutants.items.len) return error.MutantsNotCaught;
}

fn copyTree(shell: *Shell, dir: []const u8) !void {
    for (copied) |entry| shell.removeTree(try shell.path(&.{ dir, entry }));
    try shell.makePath(dir);
    try shell.exec(&(.{ "cp", "-a" } ++ copied ++ .{dir}), .{});
    try shell.exec(&.{ "ln", "-sfn", try shell.absPath("vendor"), try shell.path(&.{ dir, "vendor" }) }, .{});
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

test "mapIndicesByName translates shifted test indices across binaries" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const orig = [_][]const u8{ "a.test.one", "b.test.two", "c.test.three" };
    // Simulate a mutant that shifts registration order and drops "b.test.two".
    const mut = [_][]const u8{ "c.test.three", "a.test.one" };
    const mapped = try mapIndicesByName(arena.allocator(), &orig, &mut, &.{ 0, 1, 2 }, &.{.{ .binary = 0, .index = 2 }}, 0);
    try std.testing.expectEqual(@as(usize, 1), mapped.items.len);
    try std.testing.expectEqual(MappedIndex{ .original = 0, .mutated = 1 }, mapped.items[0]);
}

test "hintBinaryOrder prioritizes tests.all for _test hints and fileStems skips generic names" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const binaries = [_]Tests{
        .{ .binary = "src.ctl.root" },
        .{ .binary = "src.root" },
        .{ .binary = "tests.all" },
    };
    const int_order = hintBinaryOrder(&binaries, &.{"importer_test"});
    try std.testing.expectEqual(@as(?usize, 2), int_order[0]);
    try std.testing.expectEqual(@as(?usize, 1), int_order[1]);

    const unit_order = hintBinaryOrder(&binaries, &.{"peer_store"});
    try std.testing.expectEqual(@as(?usize, 1), unit_order[0]);
    try std.testing.expectEqual(@as(?usize, 2), unit_order[1]);

    const stems = try fileStems(arena.allocator(), &.{
        .{ .name = "m", .file = "src/tools/importer.zig", .old = "", .new = "" },
        .{ .name = "m", .file = "src/root.zig", .old = "", .new = "" },
        .{ .name = "m", .file = "src/io/types.zig", .old = "", .new = "" },
    });
    try std.testing.expectEqual(@as(usize, 1), stems.len);
    try std.testing.expectEqualStrings("importer", stems[0]);
}
