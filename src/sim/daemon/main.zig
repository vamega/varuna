//! Whole-daemon simulation: `zig build sim-daemon -- --help`.
//! See `docs/whole-daemon-simulation.md`.

const std = @import("std");
const varuna = @import("varuna");
const World = @import("world.zig");
const scenario = @import("scenario.zig");
const gpa = World.gpa;
const c = std.c;

/// Read by `posix_compat.sim`.
pub const varuna_sim = @import("hooks.zig").Hooks;

pub const std_options: std.Options = .{ .logFn = logFn, .log_level = .debug };

fn logFn(comptime level: std.log.Level, comptime scope: @TypeOf(.enum_literal), comptime fmt: []const u8, args: anytype) void {
    const w = World.world;
    if (level == .debug and !w.verbose) return;
    const name = if (w.task) |t| t.host.name else "";
    const text = std.fmt.allocPrint(gpa, fmt, args) catch return;
    defer gpa.free(text);
    w.log("{s}: {s}: {s}", .{ name, @tagName(scope), text });
}

const usage =
    \\Run whole varuna daemons in a simulated world.
    \\
    \\  --seed N              run one seed
    \\  --seeds FROM..TO      run many seeds, each in its own process
    \\  --minutes N           with --seeds: start no new runs after this time
    \\  --jobs N              with --seeds: how many at the same time (default 4)
    \\  --require             with --seeds: fail if a kind of event never happened
    \\  --keep-going          with --seeds: do not stop at the first failure
    \\  --shrink N            find a short list of operations that still fails
    \\  --skip 3,5,7          leave out these operations
    \\  --without a,b         leave out what is known to fail: odd_names,
    \\                        magnets, recheck, move, faults, restarts, pause,
    \\                        udp, idle_close
    \\  --twice               run each seed twice and compare the runs
    \\  --verbose             print everything as it happens
    \\
;

/// Real time after which a run counts as hanging.
const wall_clock_limit = 120;

const Args = struct {
    seed: ?u64 = null,
    from: u64 = 1,
    to: u64 = 0,
    minutes: ?u64 = null,
    jobs: usize = 4,
    require: bool = false,
    keep_going: bool = false,
    shrink: ?u64 = null,
    skip: []u32 = &.{},
    without: scenario.Without = .{},
    twice: bool = false,
    verbose: bool = false,
};

fn bad(comptime fmt: []const u8, args: anytype) noreturn {
    std.debug.print(fmt ++ "\n\n" ++ usage, args);
    std.process.exit(2);
}

fn parse(init: std.process.Init.Minimal) Args {
    var out: Args = .{};
    var it = std.process.Args.Iterator.initAllocator(init.args, gpa) catch @panic("OOM");
    _ = it.next();
    while (it.next()) |arg| {
        const value = struct {
            fn get(i: anytype, name: []const u8) []const u8 {
                return i.next() orelse bad("{s} needs a value", .{name});
            }
            fn int(i: anytype, name: []const u8) u64 {
                const text = get(i, name);
                return std.fmt.parseInt(u64, text, 0) catch bad("{s}: not a number: {s}", .{ name, text });
            }
        };
        if (std.mem.eql(u8, arg, "--seed")) out.seed = value.int(&it, arg) else if (std.mem.eql(u8, arg, "--shrink")) out.shrink = value.int(&it, arg) else if (std.mem.eql(u8, arg, "--minutes")) out.minutes = value.int(&it, arg) else if (std.mem.eql(u8, arg, "--jobs")) out.jobs = @max(1, value.int(&it, arg)) else if (std.mem.eql(u8, arg, "--require")) out.require = true else if (std.mem.eql(u8, arg, "--keep-going")) out.keep_going = true else if (std.mem.eql(u8, arg, "--twice")) out.twice = true else if (std.mem.eql(u8, arg, "--verbose")) out.verbose = true else if (std.mem.eql(u8, arg, "--seeds")) {
            const text = value.get(&it, arg);
            const dots = std.mem.indexOf(u8, text, "..") orelse bad("--seeds wants FROM..TO", .{});
            out.from = std.fmt.parseInt(u64, text[0..dots], 10) catch bad("--seeds {s}", .{text});
            out.to = std.fmt.parseInt(u64, text[dots + 2 ..], 10) catch bad("--seeds {s}", .{text});
        } else if (std.mem.eql(u8, arg, "--skip")) {
            var list: std.ArrayList(u32) = .empty;
            var parts = std.mem.splitScalar(u8, value.get(&it, arg), ',');
            while (parts.next()) |p| list.append(gpa, std.fmt.parseInt(u32, p, 10) catch bad("--skip {s}", .{p})) catch @panic("OOM");
            out.skip = list.items;
        } else if (std.mem.eql(u8, arg, "--without")) {
            var parts = std.mem.splitScalar(u8, value.get(&it, arg), ',');
            next: while (parts.next()) |p| {
                inline for (comptime std.meta.fieldNames(scenario.Without)) |name| {
                    if (std.mem.eql(u8, name, p)) {
                        @field(out.without, name) = true;
                        continue :next;
                    }
                }
                bad("--without {s}", .{p});
            }
        } else if (std.mem.eql(u8, arg, "--help")) {
            std.debug.print(usage, .{});
            std.process.exit(0);
        } else bad("unknown argument {s}", .{arg});
    }
    return out;
}

/// In the process of one run: simulate, and print what it covered.
fn runOne(args: Args, seed: u64, skip: []const u32, db_dir: []const u8) void {
    scenario.Run.execute(.{ .seed = seed, .skip = skip, .verbose = args.verbose, .db_dir = db_dir, .without = args.without });
    const w = World.world;
    std.debug.print("RUN {x:0>16} {d} {d}", .{ w.history.final(), w.history_events, (w.now - World.epoch_ns) / World.sec });
    for (w.counters.values) |n| std.debug.print(" {d}", .{n});
    std.debug.print("\n", .{});
}

extern "c" fn mkdtemp(template: [*:0]u8) ?[*:0]u8;
extern "c" fn alarm(seconds: c_uint) c_uint;

fn removeTree(path: []const u8) void {
    const io = std.Io.Threaded.global_single_threaded.io();
    std.Io.Dir.cwd().deleteTree(io, path) catch {};
}

const Child = struct {
    pid: c.pid_t,
    seed: u64,
    /// Holds the databases of the daemons and the output.
    dir: [:0]u8,
    log: [:0]u8,

    fn start(args: Args, seed: u64, skip: []const u32, again: bool, parent: []const u8) Child {
        const dir = std.fmt.allocPrintSentinel(gpa, "{s}/{d}{s}", .{ parent, seed, if (again) "b" else "" }, 0) catch @panic("OOM");
        const log = std.fmt.allocPrintSentinel(gpa, "{s}/log", .{dir}, 0) catch @panic("OOM");
        if (c.mkdir(dir.ptr, 0o700) != 0) @panic("mkdir");
        const pid = c.fork();
        if (pid < 0) @panic("fork");
        if (pid == 0) {
            if (args.seed == null) {
                const fd = c.open(log.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, @as(c_uint, 0o600));
                if (fd < 0) std.process.exit(3);
                _ = c.dup2(fd, 2);
            }
            _ = alarm(wall_clock_limit);
            runOne(args, seed, skip, dir);
            std.process.exit(0);
        }
        return .{ .pid = pid, .seed = seed, .dir = dir, .log = log };
    }

    fn output(self: Child) []u8 {
        const io = std.Io.Threaded.global_single_threaded.io();
        return std.Io.Dir.cwd().readFileAlloc(io, self.log, gpa, .limited(64 << 20)) catch @panic("read log");
    }
};

const Outcome = struct {
    /// Empty if the run passed.
    signature: []const u8,
    output: []u8,

    fn of(child: Child, status: c_int) Outcome {
        const text = child.output();
        const s: u32 = @bitCast(status);
        if (std.posix.W.IFEXITED(s) and std.posix.W.EXITSTATUS(s) == 0) return .{ .signature = "", .output = text };
        if (std.mem.lastIndexOf(u8, text, "FAIL: ")) |at| {
            const rest = text[at + 6 ..];
            return .{ .signature = withPlace(rest[0 .. std.mem.indexOfScalar(u8, rest, '\n') orelse rest.len], text), .output = text };
        }
        if (std.posix.W.IFSIGNALED(s)) {
            const signal = @intFromEnum(std.posix.W.TERMSIG(s));
            if (signal == @intFromEnum(std.posix.SIG.ALRM)) return .{ .signature = "hang", .output = text };
            return .{ .signature = withPlace(if (std.mem.indexOf(u8, text, "Segmentation fault") != null) "segfault" else "crash", text), .output = text };
        }
        return .{ .signature = withPlace("crash", text), .output = text };
    }

    /// Tell failures of the same check apart by the innermost function of the
    /// daemon in the stack trace, if there is one.
    fn withPlace(name: []const u8, text: []const u8) []const u8 {
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |line| {
            const at = std.mem.indexOf(u8, line, "/src/") orelse continue;
            const path = line[at + 5 ..];
            if (line[0] != '/' or std.mem.indexOf(u8, path, ": 0x") == null) continue;
            if (std.mem.startsWith(u8, path, "sim/") or std.mem.startsWith(u8, path, "runtime/")) continue;
            const in = std.mem.indexOf(u8, path, " in ") orelse continue;
            const file = path[0 .. std.mem.indexOfScalar(u8, path, ':') orelse continue];
            const rest = path[in + 4 ..];
            const function = rest[0 .. std.mem.indexOfScalar(u8, rest, ' ') orelse rest.len];
            return std.fmt.allocPrint(gpa, "{s} in {s} ({s})", .{ name, function, file }) catch @panic("OOM");
        }
        return name;
    }

    fn tail(self: Outcome) []const u8 {
        // A crash prints a long trace; the start of it matters.
        return self.output[0..@min(self.output.len, 40_000)];
    }
};

fn wait(pid: c.pid_t) struct { c.pid_t, c_int } {
    var status: c_int = 0;
    const got = c.waitpid(pid, &status, 0);
    if (got < 0) @panic("waitpid");
    return .{ got, status };
}

fn seconds() u64 {
    var tp: std.os.linux.timespec = undefined;
    _ = std.os.linux.clock_gettime(.MONOTONIC, &tp);
    return @intCast(tp.sec);
}

const counters = std.meta.fieldNames(World.Counter);

fn runMany(args: Args, dir: []const u8) u8 {
    const started = seconds();
    var children: std.ArrayList(Child) = .empty;
    var next = args.from;
    var passed: u64 = 0;
    var failures: u64 = 0;
    var virtual: u64 = 0;
    var total: [counters.len]u64 = @splat(0);
    var signatures: std.StringArrayHashMapUnmanaged(std.ArrayList(u64)) = .empty;
    var histories: std.AutoArrayHashMapUnmanaged(u64, []const u8) = .empty;
    while (true) {
        const late = if (args.minutes) |m| seconds() - started >= m * 60 else false;
        const enough = late or (failures > 0 and !args.keep_going);
        while (!enough and children.items.len < args.jobs and next <= args.to) : (next += 1) {
            children.append(gpa, .start(args, next, args.skip, false, dir)) catch @panic("OOM");
            if (args.twice) children.append(gpa, .start(args, next, args.skip, true, dir)) catch @panic("OOM");
        }
        if (children.items.len == 0) break;
        const pid, const status = wait(-1);
        const at = for (children.items, 0..) |child, i| {
            if (child.pid == pid) break i;
        } else continue;
        const child = children.swapRemove(at);
        const outcome: Outcome = .of(child, status);
        removeTree(child.dir);
        if (outcome.signature.len > 0) {
            const gop = signatures.getOrPut(gpa, outcome.signature) catch @panic("OOM");
            if (!gop.found_existing) {
                gop.value_ptr.* = .empty;
                std.debug.print("\n==== seed {d} ====\n{s}\n", .{ child.seed, outcome.tail() });
            }
            gop.value_ptr.append(gpa, child.seed) catch @panic("OOM");
            failures += 1;
            continue;
        }
        const line = outcome.output[std.mem.lastIndexOf(u8, outcome.output, "RUN ") orelse @panic("no result")..];
        if (args.twice) {
            const gop = histories.getOrPut(gpa, child.seed) catch @panic("OOM");
            if (gop.found_existing) {
                if (!std.mem.eql(u8, gop.value_ptr.*, line)) {
                    std.debug.print("FAIL: seed {d} ran differently the second time:\n{s}{s}", .{ child.seed, gop.value_ptr.*, line });
                    failures += 1;
                }
                continue;
            }
            gop.value_ptr.* = line;
        }
        passed += 1;
        var words = std.mem.tokenizeAny(u8, line, " \n");
        _ = words.next();
        _ = words.next();
        _ = words.next();
        virtual += std.fmt.parseInt(u64, words.next().?, 10) catch unreachable;
        for (&total) |*n| n.* += std.fmt.parseInt(u64, words.next().?, 10) catch unreachable;
    }
    const elapsed = seconds() - started;
    std.debug.print("\n{d} seeds passed, {d} failed; {d} h of virtual time in {d} s\n", .{ passed, failures, virtual / 3600, elapsed });
    var missing = false;
    for (counters, total) |name, n| {
        std.debug.print("{s}={d} ", .{ name, n });
        if (n == 0) missing = true;
    }
    std.debug.print("\n", .{});
    for (signatures.keys(), signatures.values()) |name, list| {
        std.debug.print("{s}: {d} seeds:", .{ name, list.items.len });
        for (list.items[0..@min(12, list.items.len)]) |s| std.debug.print(" {d}", .{s});
        std.debug.print("\n", .{});
    }
    if (failures > 0) std.debug.print("Repeat one with --seed N, or make it shorter with --shrink N.\n", .{});
    if (args.require and missing) {
        std.debug.print("FAIL: these never happened, so the run proves nothing about them:", .{});
        for (counters, total) |name, n| if (n == 0) std.debug.print(" {s}", .{name});
        std.debug.print("\n", .{});
        return 1;
    }
    return @intFromBool(failures > 0 or passed == 0);
}

/// Leave out operations, half of them first, as long as the same check fails.
fn shrink(args: Args, seed: u64, dir: []const u8) u8 {
    const attempt = struct {
        fn run(a: Args, s: u64, skip: []const u32, d: []const u8) Outcome {
            const child: Child = .start(a, s, skip, false, d);
            _, const status = wait(child.pid);
            defer removeTree(child.dir);
            return .of(child, status);
        }
    }.run;
    var best = attempt(args, seed, args.skip, dir);
    if (best.signature.len == 0) {
        std.debug.print("seed {d} passes\n", .{seed});
        return 1;
    }
    const signature = best.signature;
    var kept: std.ArrayList(u32) = .empty;
    for (0..64) |i| if (std.mem.indexOfScalar(u32, args.skip, @intCast(i)) == null) kept.append(gpa, @intCast(i)) catch @panic("OOM");
    var size = kept.items.len / 2;
    while (size > 0) : (size /= 2) {
        var at: usize = 0;
        while (at < kept.items.len) {
            var skip: std.ArrayList(u32) = .empty;
            const end = @min(at + size, kept.items.len);
            for (0..64) |i| {
                const where = std.mem.indexOfScalar(u32, kept.items, @intCast(i));
                if (where == null or (where.? >= at and where.? < end)) skip.append(gpa, @intCast(i)) catch @panic("OOM");
            }
            const outcome = attempt(args, seed, skip.items, dir);
            if (std.mem.eql(u8, outcome.signature, signature)) {
                best = outcome;
                kept.replaceRange(gpa, at, end - at, &.{}) catch @panic("OOM");
            } else at = end;
        }
    }
    std.debug.print("{s}\n\nThe shortest run found:\n  zig build sim-daemon -- --seed {d} --skip ", .{ best.tail(), seed });
    var first = true;
    for (0..64) |i| if (std.mem.indexOfScalar(u32, kept.items, @intCast(i)) == null) {
        std.debug.print("{s}{d}", .{ if (first) "" else ",", i });
        first = false;
    };
    std.debug.print("\n", .{});
    return 1;
}

pub fn main(init: std.process.Init.Minimal) u8 {
    const args = parse(init);
    var template = "/dev/shm/varuna-sim-XXXXXX".*;
    const dir = std.mem.span(mkdtemp(&template) orelse @panic("cannot make a directory in /dev/shm"));
    defer removeTree(dir);
    if (args.seed) |seed| {
        const child: Child = .start(args, seed, args.skip, false, dir);
        _, const status = wait(child.pid);
        return @intFromBool(status != 0);
    }
    if (args.shrink) |seed| return shrink(args, seed, dir);
    if (args.to < args.from) bad("give --seed or --seeds", .{});
    return runMany(args, dir);
}
