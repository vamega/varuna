//! Whole-daemon simulation: `zig build sim-daemon -- --help`.
//! See `docs/whole-daemon-simulation.md`.

const std = @import("std");
const varuna = @import("varuna");
const World = @import("world.zig");
const scenario = @import("scenario.zig");
const Known = @import("known.zig").Known;
const gpa = World.gpa;
const c = std.c;

/// Read by `posix_compat.sim`.
pub const varuna_sim = @import("hooks.zig").Hooks;

// The simulator's private build of c-ares uses these two hooks. Retries,
// transaction IDs and EDNS cookies must replay along with the rest of the IO.
export fn varuna_sim_dns_clock(_: c.clockid_t, ts: *c.timespec) c_int {
    const ns = World.world.now;
    ts.* = .{ .sec = @intCast(ns / std.time.ns_per_s), .nsec = @intCast(ns % std.time.ns_per_s) };
    return 0;
}

export fn varuna_sim_dns_random(buf: [*]u8, len: usize) void {
    World.world.dns_prng.random().bytes(buf[0..len]);
}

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
    \\  --seeds FROM..TO      run many seeds, each in its own process; also a list: 3,5,8
    \\  --minutes N           with --seeds: start no new runs after this time
    \\  --jobs N              with --seeds: how many at the same time (default 4)
    \\  --require             with --seeds: fail if a kind of event never happened
    \\  --keep-going          with --seeds: do not stop at the first failure
    \\  --shrink N            find a short list of operations that still fails
    \\  --only 3,5,7          do only these operations (`none`: no operation)
    \\  --with a,b            include what is known to fail; the names are in
    \\                        src/sim/daemon/known.zig
    \\  --all                 include everything that is known to fail
    \\  --pick                with --seeds: name few and short seeds in which every
    \\                        kind of event happens at least twice
    \\  --twice               run each seed twice and compare the runs
    \\  --hashes              with --seeds: print the trace hash of each seed
    \\  --against FILE        run the seeds of FILE, which holds what `--hashes` printed
    \\                        on another machine or for another build, and name those
    \\                        that run differently here
    \\  --verbose             print everything as it happens
    \\  --events              print each event that the hash is made of: time, kind and
    \\                        two numbers. The first line that differs between two
    \\                        machines shows where they part.
    \\
;

/// Real time after which a run counts as hanging.
const wall_clock_limit = 120;

const Args = struct {
    seed: ?u64 = null,
    from: u64 = 1,
    to: u64 = 0,
    list: ?[]const u64 = null,
    pick: bool = false,
    minutes: ?u64 = null,
    jobs: usize = 4,
    require: bool = false,
    keep_going: bool = false,
    shrink: ?u64 = null,
    only: ?[]const u32 = null,
    known: Known = .{},
    twice: bool = false,
    hashes: bool = false,
    /// Hash and result of each seed elsewhere.
    against: ?std.AutoArrayHashMapUnmanaged(u64, []const u8) = null,
    verbose: bool = false,
    events: bool = false,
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
        if (std.mem.eql(u8, arg, "--seed")) out.seed = value.int(&it, arg) else if (std.mem.eql(u8, arg, "--shrink")) out.shrink = value.int(&it, arg) else if (std.mem.eql(u8, arg, "--minutes")) out.minutes = value.int(&it, arg) else if (std.mem.eql(u8, arg, "--jobs")) out.jobs = @max(1, value.int(&it, arg)) else if (std.mem.eql(u8, arg, "--require")) out.require = true else if (std.mem.eql(u8, arg, "--keep-going")) out.keep_going = true else if (std.mem.eql(u8, arg, "--pick")) out.pick = true else if (std.mem.eql(u8, arg, "--twice")) out.twice = true else if (std.mem.eql(u8, arg, "--hashes")) out.hashes = true else if (std.mem.eql(u8, arg, "--verbose")) out.verbose = true else if (std.mem.eql(u8, arg, "--events")) out.events = true else if (std.mem.eql(u8, arg, "--seeds")) {
            const text = value.get(&it, arg);
            const dots = std.mem.indexOf(u8, text, "..") orelse {
                var list: std.ArrayList(u64) = .empty;
                var parts = std.mem.splitScalar(u8, text, ',');
                while (parts.next()) |p| list.append(gpa, std.fmt.parseInt(u64, p, 10) catch bad("--seeds {s}", .{text})) catch @panic("OOM");
                out.list = list.items;
                out.from = 0;
                out.to = list.items.len - 1;
                continue;
            };
            out.from = std.fmt.parseInt(u64, text[0..dots], 10) catch bad("--seeds {s}", .{text});
            out.to = std.fmt.parseInt(u64, text[dots + 2 ..], 10) catch bad("--seeds {s}", .{text});
        } else if (std.mem.eql(u8, arg, "--only")) {
            var list: std.ArrayList(u32) = .empty;
            const text = value.get(&it, arg);
            var parts = std.mem.splitScalar(u8, text, ',');
            if (!std.mem.eql(u8, text, "none")) while (parts.next()) |p|
                list.append(gpa, std.fmt.parseInt(u32, p, 10) catch bad("--only {s}", .{p})) catch @panic("OOM");
            out.only = list.items;
        } else if (std.mem.eql(u8, arg, "--with")) {
            var parts = std.mem.splitScalar(u8, value.get(&it, arg), ',');
            next: while (parts.next()) |p| {
                inline for (comptime std.meta.fieldNames(Known)) |name| {
                    if (std.mem.eql(u8, name, p)) {
                        @field(out.known, name) = true;
                        continue :next;
                    }
                }
                bad("--with {s}", .{p});
            }
        } else if (std.mem.eql(u8, arg, "--all")) {
            inline for (comptime std.meta.fieldNames(Known)) |name| @field(out.known, name) = true;
        } else if (std.mem.eql(u8, arg, "--against")) {
            out.against = readHashes(value.get(&it, arg));
            out.list = out.against.?.keys();
            out.from = 0;
            out.to = out.list.?.len - 1;
            out.keep_going = true;
        } else if (std.mem.eql(u8, arg, "--help")) {
            std.debug.print(usage, .{});
            std.process.exit(0);
        } else bad("unknown argument {s}", .{arg});
    }
    return out;
}

fn readHashes(path: []const u8) std.AutoArrayHashMapUnmanaged(u64, []const u8) {
    const io = std.Io.Threaded.global_single_threaded.io();
    const text = std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(64 << 20)) catch |err| bad("--against {s}: {t}", .{ path, err });
    var out: std.AutoArrayHashMapUnmanaged(u64, []const u8) = .empty;
    var lines = std.mem.tokenizeAny(u8, text, "\r\n");
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, "HASH ")) continue;
        const space = std.mem.indexOfScalarPos(u8, line, 5, ' ') orelse bad("--against {s}: {s}", .{ path, line });
        const seed = std.fmt.parseInt(u64, line[5..space], 10) catch bad("--against {s}: {s}", .{ path, line });
        out.put(gpa, seed, line[space + 1 ..]) catch @panic("OOM");
    }
    if (out.count() == 0) bad("--against {s}: no line of `--hashes`", .{path});
    return out;
}

/// In the process of one run: simulate, and print what it covered.
fn runOne(args: Args, seed: u64, only: ?[]const u32, db_dir: []const u8) void {
    scenario.Run.execute(.{ .seed = seed, .only = only, .verbose = args.verbose, .events = args.events, .db_dir = db_dir, .known = args.known });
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

    fn start(args: Args, seed: u64, only: ?[]const u32, again: bool, parent: []const u8) Child {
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
            runOne(args, seed, only, dir);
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
            const signal = @backingInt(std.posix.W.TERMSIG(s));
            if (signal == @backingInt(std.posix.SIG.ALRM)) return .{ .signature = "hang", .output = text };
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

    /// The hash of everything that happened, also for a run that failed.
    fn hash(self: Outcome) []const u8 {
        for ([_][]const u8{ "RUN ", "HISTORY " }) |word| {
            const at = std.mem.lastIndexOf(u8, self.output, word) orelse continue;
            const rest = self.output[at + word.len ..];
            return rest[0 .. std.mem.indexOfAny(u8, rest, " \n") orelse rest.len];
        }
        return "none";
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

/// What one run was good for. The cost is its number of events.
const Covered = struct { seed: u64, cost: u64, happened: [counters.len]bool = undefined };

/// Take the seed with the most missing kinds of events for its cost, until
/// each kind happens in two seeds. Rare kinds break the list most easily.
fn pick(runs: []Covered) void {
    for (counters, 0..) |name, i| {
        var seeds: usize = 0;
        for (runs) |run| seeds += @intFromBool(run.happened[i]);
        if (seeds * 50 < runs.len) std.debug.print("rare: {s} in {d} of {d} seeds\n", .{ name, seeds, runs.len });
    }
    var missing: [counters.len]u8 = @splat(2);
    std.debug.print("--seeds ", .{});
    var first = true;
    while (true) {
        var best: ?*Covered = null;
        var best_worth: f64 = 0;
        for (runs) |*run| {
            var new: f64 = 0;
            for (missing, run.happened) |m, h| new += @floatFromInt(@intFromBool(m > 0 and h));
            const worth = new / @as(f64, @floatFromInt(run.cost + 1000));
            if (worth > best_worth) {
                best = run;
                best_worth = worth;
            }
        }
        const run = best orelse break;
        for (&missing, run.happened) |*m, h| m.* -|= @intFromBool(h);
        run.happened = @splat(false);
        std.debug.print("{s}{d}", .{ if (first) "" else ",", run.seed });
        first = false;
    }
    std.debug.print("\n", .{});
}

/// The command that repeats one run.
fn printCommand(args: Args, seed: u64, only: ?[]const u32) void {
    std.debug.print("  zig build sim-daemon -- --seed {d}", .{seed});
    var separator: []const u8 = " --with ";
    inline for (comptime std.meta.fieldNames(Known)) |name| if (@field(args.known, name)) {
        std.debug.print("{s}{s}", .{ separator, name });
        separator = ",";
    };
    if (only) |list| {
        std.debug.print(" --only {s}", .{if (list.len == 0) "none" else ""});
        for (list, 0..) |op, i| std.debug.print("{s}{d}", .{ if (i == 0) "" else ",", op });
    }
    std.debug.print("\n", .{});
}

fn runMany(args: Args, dir: []const u8) u8 {
    const started = seconds();
    var children: std.ArrayList(Child) = .empty;
    var next = args.from;
    var passed: u64 = 0;
    var failures: u64 = 0;
    var differ: u64 = 0;
    var virtual: u64 = 0;
    var covered: std.ArrayList(Covered) = .empty;
    var total: [counters.len]u64 = @splat(0);
    var signatures: std.StringArrayHashMapUnmanaged(std.ArrayList(u64)) = .empty;
    var histories: std.AutoArrayHashMapUnmanaged(u64, []const u8) = .empty;
    while (true) {
        const late = if (args.minutes) |m| seconds() - started >= m * 60 else false;
        const enough = late or (failures > 0 and !args.keep_going);
        while (!enough and children.items.len < args.jobs and next <= args.to) : (next += 1) {
            const seed = if (args.list) |list| list[next] else next;
            children.append(gpa, .start(args, seed, args.only, false, dir)) catch @panic("OOM");
            if (args.twice) children.append(gpa, .start(args, seed, args.only, true, dir)) catch @panic("OOM");
        }
        if (children.items.len == 0) break;
        const pid, const status = wait(-1);
        const at = for (children.items, 0..) |child, i| {
            if (child.pid == pid) break i;
        } else continue;
        const child = children.swapRemove(at);
        const outcome: Outcome = .of(child, status);
        removeTree(child.dir);
        const result = std.fmt.allocPrint(gpa, "{s} {s}", .{ outcome.hash(), if (outcome.signature.len > 0) outcome.signature else "passed" }) catch @panic("OOM");
        if (args.hashes) std.debug.print("HASH {d} {s}\n", .{ child.seed, result });
        if (args.against) |others| if (!std.mem.eql(u8, others.get(child.seed).?, result)) {
            differ += 1;
            std.debug.print("DIFFERS: seed {d}: there {s}, here {s}\n", .{ child.seed, others.get(child.seed).?, result });
        };
        if (args.twice) {
            // Runs that fail must be the same too, or a seed is no use.
            const gop = histories.getOrPut(gpa, child.seed) catch @panic("OOM");
            if (gop.found_existing) {
                if (!std.mem.eql(u8, gop.value_ptr.*, result)) {
                    std.debug.print("FAIL: seed {d} ran differently the second time:\n{s}\n{s}\n", .{ child.seed, gop.value_ptr.*, result });
                    failures += 1;
                }
                continue;
            }
            gop.value_ptr.* = result;
        }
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
        const line = outcome.output[std.mem.lastIndexOf(u8, outcome.output, "RUN ") orelse @panic("no result") ..];
        passed += 1;
        var words = std.mem.tokenizeAny(u8, line, " \n");
        _ = words.next();
        _ = words.next();
        var run: Covered = .{ .seed = child.seed, .cost = std.fmt.parseInt(u64, words.next().?, 10) catch unreachable };
        virtual += std.fmt.parseInt(u64, words.next().?, 10) catch unreachable;
        for (&total, &run.happened) |*n, *happened| {
            const count = std.fmt.parseInt(u64, words.next().?, 10) catch unreachable;
            n.* += count;
            happened.* = count > 0;
        }
        covered.append(gpa, run) catch @panic("OOM");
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
    if (signatures.count() > 0) {
        std.debug.print("To repeat them, or with --shrink instead of --seed to make them shorter:\n", .{});
        for (signatures.values()) |list| printCommand(args, list.items[0], args.only);
    }
    if (args.pick) pick(covered.items);
    if (args.against != null) {
        std.debug.print("{d} of {d} seeds run differently here.\n", .{ differ, args.list.?.len });
        if (differ > 0) {
            std.debug.print("Run one of them on both with `--seed N --verbose --events`. The first line that differs shows where they part.\n", .{});
            return 1;
        }
    }
    if (args.require and missing) {
        std.debug.print("FAIL: these never happened, so the run proves nothing about them:", .{});
        for (counters, total) |name, n| if (n == 0) std.debug.print(" {s}", .{name});
        std.debug.print("\nIf only the timing of the daemon changed, other seeds will do. `--seeds 1..400 --pick` names some.\n", .{});
        return 1;
    }
    return @intFromBool(failures > 0 or passed == 0);
}

/// Leave out operations, half of them first, as long as the same check fails.
fn shrink(args: Args, seed: u64, dir: []const u8) u8 {
    const attempt = struct {
        fn run(a: Args, n: u64, only: []const u32, d: []const u8) Outcome {
            const child: Child = .start(a, n, only, false, d);
            _, const status = wait(child.pid);
            defer removeTree(child.dir);
            return .of(child, status);
        }
    }.run;
    var kept: std.ArrayList(u32) = .empty;
    if (args.only) |only| kept.appendSlice(gpa, only) catch @panic("OOM") else for (0..scenario.max_operations) |i| kept.append(gpa, @intCast(i)) catch @panic("OOM");
    var best = attempt(args, seed, kept.items, dir);
    if (best.signature.len == 0) {
        std.debug.print("seed {d} passes\n", .{seed});
        return 1;
    }
    const signature = best.signature;
    var size = kept.items.len;
    while (size > 0) : (size /= 2) {
        var at: usize = 0;
        while (at < kept.items.len) {
            const end = @min(at + size, kept.items.len);
            const only = std.mem.concat(gpa, u32, &.{ kept.items[0..at], kept.items[end..] }) catch @panic("OOM");
            defer gpa.free(only);
            const outcome = attempt(args, seed, only, dir);
            if (std.mem.eql(u8, outcome.signature, signature)) {
                best = outcome;
                kept.replaceRange(gpa, at, end - at, &.{}) catch @panic("OOM");
            } else at = end;
        }
    }
    std.debug.print("{s}\n\nThe shortest run found:\n", .{best.tail()});
    printCommand(args, seed, kept.items);
    return 1;
}

pub fn main(init: std.process.Init.Minimal) u8 {
    const args = parse(init);
    var template = "/dev/shm/varuna-sim-XXXXXX".*;
    const dir = std.mem.span(mkdtemp(&template) orelse @panic("cannot make a directory in /dev/shm"));
    defer removeTree(dir);
    if (args.seed) |seed| {
        const child: Child = .start(args, seed, args.only, false, dir);
        _, const status = wait(child.pid);
        return @intFromBool(status != 0);
    }
    if (args.shrink) |seed| return shrink(args, seed, dir);
    if (args.to < args.from) bad("give --seed or --seeds", .{});
    return runMany(args, dir);
}
