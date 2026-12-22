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
        std.debug.print("port {d} is already in use; choose another or leave it unset\n", .{port});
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

pub fn createTempDir(self: *Shell, prefix: []const u8) ![]const u8 {
    while (true) {
        const path_name = try self.fmt("/tmp/{s}-{x}", .{ prefix, randomInt(self.io) });
        // Create only: runs that share a directory overwrite each other's files.
        fs.cwd().makeDir(path_name) catch |err| switch (err) {
            error.PathAlreadyExists => continue,
            else => return err,
        };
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
    printCommand(argv);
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
};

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
            std.debug.print("{s} exited before serving port {d}\n", .{ process.name, port });
            process.printLogs();
            return error.ServiceExited;
        }
        if (connected) return;
        thread.sleep(50 * std.time.ns_per_ms);
    }
    std.debug.print("{s} did not serve port {d} within {d} ms\n", .{ process.name, port, timeout_ms });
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
    std.debug.print("--- tail {s} ---\n{s}\n", .{ path_name, bytes[start..] });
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

    pub fn stop(self: *ManagedProcess) void {
        if (self.alive) {
            self.child.kill(self.io);
            self.alive = false;
        }
        if (!self.joined) {
            self.stdout_thread.join();
            self.stderr_thread.join();
            self.joined = true;
        }
    }

    pub fn wait(self: *ManagedProcess) !std.process.Child.Term {
        const term = try self.child.wait(self.io);
        self.alive = false;
        if (!self.joined) {
            self.stdout_thread.join();
            self.stderr_thread.join();
            self.joined = true;
        }
        return term;
    }
};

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
    std.debug.print("$", .{});
    for (argv) |arg| {
        std.debug.print(" {s}", .{arg});
    }
    std.debug.print("\n", .{});
}

fn checkTerm(argv: []const []const u8, term: std.process.Child.Term, stderr: []const u8) !void {
    switch (term) {
        .exited => |code| {
            if (code == 0) return;
            std.debug.print("command exited with code {d}: {s}\n{s}\n", .{ code, argv[0], stderr });
            return error.CommandFailed;
        },
        .signal => |signal| {
            std.debug.print("command killed by signal {d}: {s}\n{s}\n", .{ signal, argv[0], stderr });
            return error.CommandFailed;
        },
        .stopped => |signal| {
            std.debug.print("command stopped by signal {d}: {s}\n{s}\n", .{ signal, argv[0], stderr });
            return error.CommandFailed;
        },
        .unknown => |status| {
            std.debug.print("command ended with unknown status {d}: {s}\n{s}\n", .{ status, argv[0], stderr });
            return error.CommandFailed;
        },
    }
}

const testing = std.testing;
const posix = @import("posix_compat");

fn testShell() !Shell {
    return .{
        .allocator = testing.allocator,
        .arena = .init(testing.allocator),
        .io = testing.io,
        .root = ".",
        .env = .init(testing.allocator),
        .ports = .init(PortAllocator.systemRange(), randomInt(testing.io)),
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
