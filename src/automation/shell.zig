//! Small Zig automation helpers for repository-local scripts.
//!
//! Inspired by TigerBeetle's `src/shell.zig` scripting helper
//! (https://github.com/tigerbeetle/tigerbeetle, Apache-2.0). This is not a
//! copy: Varuna keeps a narrower surface focused on process execution,
//! temporary working directories, and local HTTP-style harnesses.
//!
//! Keep this file independent from Varuna's daemon modules. Automation code is
//! allowed to use blocking stdlib I/O; daemon code is not.

const std = @import("std");
const printReport = @import("logging").report;

const fs = @import("fs_compat");
const net = @import("net_compat");
const thread = @import("thread_compat");
const PortAllocator = @import("PortAllocator.zig");
const Shell = @This();

allocator: std.mem.Allocator,
arena: std.heap.ArenaAllocator,
io: std.Io,
root: []const u8,
env: std.process.Environ.Map,
ports: PortAllocator,
/// Faults found when stopping processes spawned with `must_stop_cleanly`.
faults: usize = 0,
/// What `createTempDir` made. `finish` removes them.
temp_dirs: std.ArrayList([]const u8) = .empty,

pub const RunResult = struct {
    stdout: []u8,
    stderr: []u8,

    pub fn deinit(self: RunResult, allocator: std.mem.Allocator) void {
        allocator.free(self.stdout);
        allocator.free(self.stderr);
    }
};

pub const RunOptions = struct {
    cwd: ?[]const u8 = null,
    max_output_bytes: usize = 16 * 1024 * 1024,
    /// Leaves the command out of the log. For polling.
    quiet: bool = false,
};

pub fn init(allocator: std.mem.Allocator, process_init: std.process.Init.Minimal, io: std.Io) !Shell {
    var arena = std.heap.ArenaAllocator.init(allocator);
    errdefer arena.deinit();

    const root = try fs.cwd().realpathAlloc(arena.allocator(), ".");
    var env = try process_init.environ.createMap(allocator);
    errdefer env.deinit();

    return .{
        .allocator = allocator,
        .arena = arena,
        .io = io,
        .root = root,
        .env = env,
        .ports = .init(PortAllocator.systemRange(), randomInt(io)),
    };
}

pub fn deinit(self: *Shell) void {
    self.env.deinit();
    self.arena.deinit();
    self.* = undefined;
}

pub fn fmt(self: *Shell, comptime format: []const u8, args: anytype) ![]const u8 {
    return try std.fmt.allocPrint(self.arena.allocator(), format, args);
}

pub fn path(self: *Shell, parts: []const []const u8) ![]const u8 {
    return try fs.path.join(self.arena.allocator(), parts);
}

pub fn absPath(self: *Shell, path_name: []const u8) ![]const u8 {
    if (fs.path.isAbsolute(path_name)) return path_name;
    return try self.path(&.{ self.root, path_name });
}

pub fn envOpt(self: *Shell, name: []const u8) ?[]const u8 {
    return self.env.get(name);
}

pub fn envInt(self: *Shell, comptime T: type, name: []const u8, default: T) !T {
    const raw = self.envOpt(name) orelse return default;
    return try std.fmt.parseInt(T, raw, 10);
}

/// Reads a port the user set in the environment, or returns null.
pub fn envPort(self: *Shell, name: []const u8) !?u16 {
    const raw = self.envOpt(name) orelse return null;
    return try std.fmt.parseInt(u16, raw, 10);
}

/// Returns the port the user set in the environment, or a free one.
pub fn envPortOrFree(self: *Shell, name: []const u8) !u16 {
    return self.portOrFree(try self.envPort(name));
}

/// Fails if the chosen port is taken. Otherwise the harness could go on to talk
/// to the program that holds it.
pub fn portOrFree(self: *Shell, chosen: ?u16) !u16 {
    const port = chosen orelse return try self.ports.take();
    if (!PortAllocator.isFree(port)) {
        printReport("port {d} is already in use; choose another or leave it unset\n", .{port});
        return error.AddressInUse;
    }
    self.ports.reserve(port);
    return port;
}

pub fn envString(self: *Shell, name: []const u8, default: []const u8) []const u8 {
    return self.envOpt(name) orelse default;
}

pub fn makePath(_: *Shell, path_name: []const u8) !void {
    try fs.cwd().makePath(path_name);
}

pub fn removeTree(_: *Shell, path_name: []const u8) void {
    fs.cwd().deleteTree(path_name) catch {};
}

/// The directory goes when the command passes, see `finish`.
pub fn createTempDir(self: *Shell, prefix: []const u8) ![]const u8 {
    while (true) {
        const path_name = try self.fmt("/tmp/{s}-{x}", .{ prefix, randomInt(self.io) });
        // Create only: runs that share a directory overwrite each other's files.
        fs.cwd().makeDir(path_name) catch |err| switch (err) {
            error.PathAlreadyExists => continue,
            else => return err,
        };
        try self.temp_dirs.append(self.arena.allocator(), path_name);
        return path_name;
    }
}

pub fn writeFile(_: *Shell, path_name: []const u8, bytes: []const u8) !void {
    var file = try fs.cwd().createFile(path_name, .{ .truncate = true });
    defer file.close();
    try file.writeAll(bytes);
}

pub fn appendFile(_: *Shell, path_name: []const u8, bytes: []const u8) !void {
    var file = try fs.cwd().openFile(path_name, .{ .mode = .write_only });
    defer file.close();
    try file.seekFromEnd(0);
    try file.writeAll(bytes);
}

pub fn fileExists(_: *Shell, path_name: []const u8) bool {
    fs.cwd().access(path_name, .{}) catch return false;
    return true;
}

pub fn exec(self: *Shell, argv: []const []const u8, options: RunOptions) !void {
    const result = try self.execCapture(argv, options);
    defer result.deinit(self.allocator);
}

pub fn execCapture(self: *Shell, argv: []const []const u8, options: RunOptions) !RunResult {
    if (!options.quiet) printCommand(argv);
    const result = try std.process.run(self.allocator, self.io, .{
        .argv = argv,
        .cwd = if (options.cwd) |cwd| .{ .path = cwd } else .inherit,
        .environ_map = &self.env,
        .stdout_limit = .limited(options.max_output_bytes),
        .stderr_limit = .limited(options.max_output_bytes),
    });
    errdefer {
        self.allocator.free(result.stdout);
        self.allocator.free(result.stderr);
    }

    try checkTerm(argv, result.term, result.stderr);
    return .{
        .stdout = result.stdout,
        .stderr = result.stderr,
    };
}

pub const SpawnOptions = struct {
    cwd: ?[]const u8 = null,
    /// Replaces HOME, to keep the child away from the user's own files.
    home: ?[]const u8 = null,
    stdout_log: []const u8,
    stderr_log: []const u8,
    /// Counts a fault in `faults` if the process ends by itself, exits with an
    /// error, does not stop when told to, panics, or leaks memory.
    must_stop_cleanly: bool = false,
    /// The daemon itself needs up to 10 s to finish transfers in flight.
    stop_timeout_seconds: u32 = 30,
};

/// Fails if a process that had to stop cleanly did not. Call it when every
/// process has been stopped.
pub fn checkFaults(self: *const Shell) !void {
    if (self.faults == 0) return;
    printReport("{d} fault(s) in the processes of this run, see FAULT above\n", .{self.faults});
    return error.ProcessFault;
}

/// Ends a command that passed: checks for faults and removes its temporary
/// directories. After a failure they stay, for a closer look.
pub fn finish(self: *Shell) !void {
    try self.checkFaults();
    for (self.temp_dirs.items) |dir| self.removeTree(dir);
    self.temp_dirs.clearRetainingCapacity();
}

/// Tells which temporary directories are still there.
pub fn printKeptDirs(self: *const Shell) void {
    for (self.temp_dirs.items) |dir| {
        fs.cwd().access(dir, .{}) catch continue;
        printReport("kept: {s}\n", .{dir});
    }
}

pub fn spawnLogged(self: *Shell, argv: []const []const u8, options: SpawnOptions) !ManagedProcess {
    printCommand(argv);
    const arena = self.arena.allocator();
    const argv_owned = try arena.dupe([]const u8, argv);
    const stdout_path = try arena.dupe(u8, options.stdout_log);
    const stderr_path = try arena.dupe(u8, options.stderr_log);
    const open_outputs = try arena.create(std.atomic.Value(u8));
    open_outputs.* = .init(2);

    var env = try self.env.clone(self.allocator);
    defer env.deinit();
    if (options.home) |home| try env.put("HOME", home);

    var child = try std.process.spawn(self.io, .{
        .argv = argv_owned,
        .cwd = if (options.cwd) |cwd_path| .{ .path = cwd_path } else .inherit,
        .environ_map = &env,
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .pipe,
    });
    errdefer child.kill(self.io);

    const stdout_file: fs.File = .{ .handle = child.stdout.?.handle };
    const stderr_file: fs.File = .{ .handle = child.stderr.?.handle };
    child.stdout = null;
    child.stderr = null;

    const stdout_thread = try std.Thread.spawn(.{}, drainToFile, .{ stdout_file, stdout_path, open_outputs });
    errdefer stdout_thread.join();
    const stderr_thread = try std.Thread.spawn(.{}, drainToFile, .{ stderr_file, stderr_path, open_outputs });
    errdefer stderr_thread.join();

    return .{
        .child = child,
        .io = self.io,
        .name = argv_owned[0],
        .stdout_log = stdout_path,
        .stderr_log = stderr_path,
        .open_outputs = open_outputs,
        .stdout_thread = stdout_thread,
        .stderr_thread = stderr_thread,
        .faults = if (options.must_stop_cleanly) &self.faults else null,
        .stop_timeout_seconds = options.stop_timeout_seconds,
        .alive = true,
        .joined = false,
    };
}

/// Waits until `process` accepts TCP connections on a local port.
///
/// Fails as soon as the process exits, and prints the end of its logs. A plain
/// connect loop would instead wait for the full timeout, or connect to an
/// unrelated program that holds the port our process failed to bind.
pub fn waitForService(self: *Shell, process: *ManagedProcess, port: u16, timeout_ms: u64) !void {
    const deadline = wallMilliTimestampFor(self.io) + @as(i64, @intCast(timeout_ms));
    while (wallMilliTimestampFor(self.io) < deadline) {
        const connected = if (net.tcpConnectToHost(self.allocator, "127.0.0.1", port)) |stream| blk: {
            stream.close();
            break :blk true;
        } else |_| false;
        if (process.hasExited()) {
            process.stop();
            printReport("{s} exited before serving port {d}\n", .{ process.name, port });
            process.printLogs();
            return error.ServiceExited;
        }
        if (connected) return;
        thread.sleep(50 * std.time.ns_per_ms);
    }
    printReport("{s} did not serve port {d} within {d} ms\n", .{ process.name, port, timeout_ms });
    process.printLogs();
    return error.Timeout;
}

pub fn printTail(path_name: []const u8, line_count: usize) void {
    const bytes = fs.cwd().readFileAlloc(std.heap.page_allocator, path_name, 1024 * 1024) catch return;
    defer std.heap.page_allocator.free(bytes);

    var start: usize = bytes.len;
    var lines: usize = 0;
    while (start > 0 and lines < line_count) {
        start -= 1;
        if (bytes[start] == '\n') lines += 1;
    }
    if (start < bytes.len and bytes[start] == '\n') start += 1;
    printReport("--- tail {s} ---\n{s}\n", .{ path_name, bytes[start..] });
}

pub fn nowSeconds() f64 {
    return @as(f64, @floatFromInt(wallNanoTimestamp())) / @as(f64, @floatFromInt(std.time.ns_per_s));
}

pub const ManagedProcess = struct {
    child: std.process.Child,
    io: std.Io,
    name: []const u8,
    stdout_log: []const u8,
    stderr_log: []const u8,
    /// How many of stdout and stderr the process still holds open.
    open_outputs: *const std.atomic.Value(u8),
    stdout_thread: std.Thread,
    stderr_thread: std.Thread,
    /// Where to count faults, or null if the process may end in any way.
    faults: ?*usize,
    stop_timeout_seconds: u32,
    /// Set when the process was told to end, so that `stop` sends no signal and
    /// waits for it.
    asked_to_end: bool = false,
    alive: bool,
    joined: bool,

    /// Reports whether the process has closed both outputs. Does not reap it.
    pub fn hasExited(self: *const ManagedProcess) bool {
        return self.open_outputs.load(.acquire) == 0;
    }

    pub fn printLogs(self: *const ManagedProcess) void {
        printTail(self.stdout_log, 20);
        printTail(self.stderr_log, 20);
    }

    /// Sends SIGTERM and waits for the process to end.
    pub fn stop(self: *ManagedProcess) void {
        if (self.alive) {
            if (self.faults) |faults| return self.stopChecked(faults);
            self.child.kill(self.io);
            self.alive = false;
        }
        self.joinOutputs();
    }

    /// Kills the process without warning, like a crash or a power cut. A leak
    /// report cannot be expected, but an earlier panic still counts.
    pub fn crash(self: *ManagedProcess) void {
        if (!self.alive) return;
        const died_before = self.hasExited();
        std.posix.kill(self.child.id.?, .KILL) catch {};
        _ = self.wait() catch {};
        const faults = self.faults orelse return;
        if (died_before) self.reportFault(faults, "ended by itself", .{});
        self.reportLogFaults(faults);
    }

    /// Stops the process from running until `thaw`. Its sockets stay open.
    pub fn freeze(self: *ManagedProcess) !void {
        try std.posix.kill(self.child.id.?, .STOP);
    }

    pub fn thaw(self: *ManagedProcess) !void {
        try std.posix.kill(self.child.id.?, .CONT);
    }

    fn stopChecked(self: *ManagedProcess, faults: *usize) void {
        const begin = nowSeconds();
        defer {
            const seconds = nowSeconds() - begin;
            if (seconds > 3) printReport("{s} took {d:.1} s to stop\n  log: {s}\n", .{ self.name, seconds, self.stderr_log });
        }
        if (self.hasExited() and !self.asked_to_end) {
            self.reportFault(faults, "ended by itself", .{});
        } else {
            if (!self.asked_to_end) {
                self.thaw() catch {};
                std.posix.kill(self.child.id.?, .TERM) catch {};
            }
            const deadline = wallMilliTimestampFor(self.io) + @as(i64, self.stop_timeout_seconds) * std.time.ms_per_s;
            while (!self.hasExited()) {
                if (wallMilliTimestampFor(self.io) > deadline) {
                    self.reportFault(faults, "still running {d} s after it was told to end", .{self.stop_timeout_seconds});
                    std.posix.kill(self.child.id.?, .KILL) catch {};
                    break;
                }
                thread.sleep(10 * std.time.ns_per_ms);
            }
        }
        if (self.wait()) |term| {
            if (term != .exited or term.exited != 0) self.reportFault(faults, "ended with {any}", .{term});
        } else |err| self.reportFault(faults, "could not be waited for: {t}", .{err});
        self.reportLogFaults(faults);
    }

    fn reportFault(self: *ManagedProcess, faults: *usize, comptime format: []const u8, args: anytype) void {
        faults.* += 1;
        printReport("FAULT: {s} " ++ format ++ "\n  log: {s}\n", .{self.name} ++ args ++ .{self.stderr_log});
    }

    fn reportLogFaults(self: *ManagedProcess, faults: *usize) void {
        const log = fs.cwd().readFileAlloc(std.heap.page_allocator, self.stderr_log, 256 * 1024 * 1024) catch |err| {
            return self.reportFault(faults, "left a log that cannot be read: {t}", .{err});
        };
        defer std.heap.page_allocator.free(log);
        const found = findLogFaults(log);
        const first = found.first orelse return;
        self.reportFault(faults, "logged {d} fault(s), the first being:\n{s}", .{ found.count, first });
    }

    fn joinOutputs(self: *ManagedProcess) void {
        if (!self.joined) {
            self.stdout_thread.join();
            self.stderr_thread.join();
            self.joined = true;
        }
    }

    pub fn wait(self: *ManagedProcess) !std.process.Child.Term {
        const term = try self.child.wait(self.io);
        self.alive = false;
        self.joinOutputs();
        return term;
    }
};

const LogFaults = struct {
    count: usize = 0,
    /// The first report, with the start of its stack trace.
    first: ?[]const u8 = null,
};

/// Finds panics, crashes and the reports of the debug allocator in a log.
fn findLogFaults(log: []const u8) LogFaults {
    // The allocator reports leaks, double frees and invalid frees as errors.
    const marks = [_][]const u8{ "error(DebugAllocator)", "level=error scope=DebugAllocator ", "\"level\":\"error\",\"scope\":\"DebugAllocator\"", "panic: ", "Segmentation fault", "General protection", "Bus error", "Illegal instruction" };
    var result: LogFaults = .{};
    var lines = std.mem.splitScalar(u8, log, '\n');
    while (lines.next()) |line| {
        for (marks) |mark| {
            if (std.mem.indexOf(u8, line, mark) == null) continue;
            result.count += 1;
            if (result.first == null) {
                const start = @intFromPtr(line.ptr) - @intFromPtr(log.ptr);
                var end = start;
                for (0..14) |_| end = std.mem.indexOfScalarPos(u8, log, @min(end + 1, log.len), '\n') orelse log.len;
                result.first = log[start..end];
            }
            break;
        }
    }
    return result;
}

fn randomInt(io: std.Io) u64 {
    var bytes: [8]u8 = undefined;
    io.random(&bytes);
    return @bitCast(bytes);
}

fn wallNowFor(io: std.Io) std.Io.Timestamp {
    return std.Io.Timestamp.now(io, .real);
}

fn wallMilliTimestampFor(io: std.Io) i64 {
    return wallNowFor(io).toMilliseconds();
}

fn wallNow() std.Io.Timestamp {
    return std.Io.Timestamp.now(std.Io.Threaded.global_single_threaded.io(), .real);
}

fn wallMilliTimestamp() i64 {
    return wallNow().toMilliseconds();
}

fn wallNanoTimestamp() u64 {
    return @intCast(wallNow().toNanoseconds());
}

fn drainToFile(input_file: fs.File, output_path: []const u8, open_outputs: *std.atomic.Value(u8)) void {
    defer _ = open_outputs.fetchSub(1, .release);
    var input = input_file;
    defer input.close();

    var output = fs.cwd().createFile(output_path, .{ .truncate = true }) catch return;
    defer output.close();

    var buf: [8192]u8 = undefined;
    while (true) {
        const n = input.read(&buf) catch return;
        if (n == 0) return;
        output.writeAll(buf[0..n]) catch return;
    }
}

fn printCommand(argv: []const []const u8) void {
    printReport("$", .{});
    for (argv) |arg| {
        printReport(" {s}", .{arg});
    }
    printReport("\n", .{});
}

fn checkTerm(argv: []const []const u8, term: std.process.Child.Term, stderr: []const u8) !void {
    switch (term) {
        .exited => |code| {
            if (code == 0) return;
            printReport("command exited with code {d}: {s}\n{s}\n", .{ code, argv[0], stderr });
            return error.CommandFailed;
        },
        .signal => |signal| {
            printReport("command killed by signal {d}: {s}\n{s}\n", .{ signal, argv[0], stderr });
            return error.CommandFailed;
        },
        .stopped => |signal| {
            printReport("command stopped by signal {d}: {s}\n{s}\n", .{ signal, argv[0], stderr });
            return error.CommandFailed;
        },
        .unknown => |status| {
            printReport("command ended with unknown status {d}: {s}\n{s}\n", .{ status, argv[0], stderr });
            return error.CommandFailed;
        },
    }
}

const testing = std.testing;
const posix = @import("posix_compat");

fn testShell() !Shell {
    return initForTest(testing.allocator, testing.io);
}

/// A shell without the user's environment.
pub fn initForTest(allocator: std.mem.Allocator, io: std.Io) !Shell {
    return .{
        .allocator = allocator,
        .arena = .init(allocator),
        .io = io,
        .root = ".",
        .env = .init(allocator),
        .ports = .init(PortAllocator.systemRange(), randomInt(io)),
    };
}

test "waitForService fails at once when the process exits, even if the port answers" {
    var shell = try testShell();
    defer shell.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try shell.fmt(".zig-cache/tmp/{s}", .{tmp.sub_path});

    // An unrelated listener on the port the process was meant to serve.
    const held = try PortAllocator.HeldPort.init(posix.SOCK.STREAM);
    defer held.deinit();
    try posix.listen(held.fd, 16);

    var process = try shell.spawnLogged(&.{ "/bin/sh", "-c", "exit 1" }, .{
        .stdout_log = try shell.path(&.{ dir, "stdout.log" }),
        .stderr_log = try shell.path(&.{ dir, "stderr.log" }),
    });
    defer process.stop();
    while (!process.hasExited()) thread.sleep(std.time.ns_per_ms);
    try testing.expectError(error.ServiceExited, shell.waitForService(&process, held.port, 10_000));
}

test "a port set by the user is used as given, unless it is taken" {
    var shell = try testShell();
    defer shell.deinit();
    const port = try shell.envPortOrFree("API_PORT");
    try shell.env.put("API_PORT", try shell.fmt("{d}", .{port}));
    try testing.expectEqual(port, try shell.envPortOrFree("API_PORT"));

    const held = try PortAllocator.HeldPort.init(posix.SOCK.STREAM);
    defer held.deinit();
    try testing.expectError(error.AddressInUse, shell.portOrFree(held.port));
}

test "createTempDir never returns a directory twice" {
    var shell = try testShell();
    defer shell.deinit();
    const first = try shell.createTempDir("varuna-test");
    defer shell.removeTree(first);
    const second = try shell.createTempDir("varuna-test");
    defer shell.removeTree(second);
    try testing.expect(!std.mem.eql(u8, first, second));
}

test "a run that passes leaves no directory, one with a fault does" {
    var shell = try testShell();
    defer shell.deinit();
    const dir = try shell.createTempDir("varuna-test");
    defer shell.removeTree(dir);
    try shell.writeFile(try shell.path(&.{ dir, "log" }), "text");
    shell.faults = 1;
    try testing.expectError(error.ProcessFault, shell.finish());
    try fs.cwd().access(dir, .{});
    shell.faults = 0;
    try shell.finish();
    try testing.expectError(error.FileNotFound, fs.cwd().access(dir, .{}));
}

/// Runs a shell script as a process that must stop cleanly, and counts faults.
fn testFaults(script: []const u8, end: enum { stop, crash }) !usize {
    var shell = try testShell();
    defer shell.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try shell.fmt(".zig-cache/tmp/{s}", .{tmp.sub_path});
    var process = try shell.spawnLogged(&.{ "/bin/sh", "-c", script }, .{
        .stdout_log = try shell.path(&.{ dir, "stdout.log" }),
        .stderr_log = try shell.path(&.{ dir, "stderr.log" }),
        .must_stop_cleanly = true,
    });
    // The script says when it has set its signal handler.
    while (!process.hasExited()) {
        const stdout = fs.cwd().readFileAlloc(testing.allocator, process.stdout_log, 1024) catch "";
        defer testing.allocator.free(stdout);
        if (stdout.len > 0) break;
        thread.sleep(std.time.ns_per_ms);
    }
    switch (end) {
        .stop => process.stop(),
        .crash => process.crash(),
    }
    if (shell.faults > 0) try testing.expectError(error.ProcessFault, shell.checkFaults());
    return shell.faults;
}

const test_loop = " echo ready; while :; do :; done";

test "a process that leaks, panics, fails or ends by itself is a fault" {
    try testing.expectEqual(0, try testFaults("trap 'exit 0' TERM;" ++ test_loop, .stop));
    try testing.expectEqual(1, try testFaults("trap 'echo \"error(DebugAllocator): memory address 0x1 leaked:\" >&2; exit 0' TERM;" ++ test_loop, .stop));
    try testing.expectEqual(1, try testFaults("trap 'exit 3' TERM;" ++ test_loop, .stop));
    // Without a handler, SIGTERM itself ends it.
    try testing.expectEqual(1, try testFaults(test_loop, .stop));
    try testing.expectEqual(1, try testFaults("exit 0", .stop));
}

test "crashing a process on purpose is not a fault, but an earlier panic is" {
    try testing.expectEqual(0, try testFaults(test_loop, .crash));
    try testing.expectEqual(1, try testFaults("echo 'thread 1 panic: oops' >&2;" ++ test_loop, .crash));
}
