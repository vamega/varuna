//! Runs chosen tests of a compiled test binary, and stops at the first one that
//! fails. It speaks the protocol between the build system and the test runner of
//! Zig, and calls a test failed in the same cases as `zig build` does.

const std = @import("std");
const fs = @import("fs_compat");
const posix = @import("posix_compat");
const Client = std.zig.Client.Message;
const Server = std.zig.Server.Message;

const TestBinary = @This();

/// Absolute, because the binary runs in `cwd`.
path: []const u8,
cwd: []const u8,
env: *const std.process.Environ.Map,
seed: u32,
/// Holds what the tests of the last run printed.
log: []const u8,

pub const Failure = struct {
    /// Position in the list of tests that `run` got.
    position: usize,
    how: enum { failed, crashed, hung },
};

pub const Run = struct {
    failure: ?Failure,
    /// Of all tests together.
    ms: u64,
};

pub const StepOutcome = union(enum) {
    pass,
    skip,
    failed: struct {
        leak_count: u31,
        log_err_count: u30,
    },
    crashed,
    hung,
};

/// A persistent child process speaking Zig's `--listen=-` test protocol,
/// allowing callers to run arbitrary test indices dynamically and restart only
/// on crash or timeout.
pub const Session = struct {
    process: Process,

    pub fn start(binary: TestBinary, io: std.Io) !Session {
        return .{ .process = try Process.start(binary, io) };
    }

    pub fn deinit(self: *Session) void {
        self.process.stop();
    }

    pub fn runOne(self: *Session, index: u32, limit_ms: u64) !StepOutcome {
        self.process.send(.run_test, index) catch return .crashed;
        const deadline = now(self.process.io) + @as(i64, @intCast(limit_ms));
        var buffer: [4096]u8 = undefined;
        while (true) {
            var fixed = std.heap.FixedBufferAllocator.init(&buffer);
            const message = self.process.receive(fixed.allocator(), deadline) catch |err| switch (err) {
                error.EndOfStream => return .crashed,
                error.Timeout => return .hung,
                else => return err,
            };
            if (message.tag != .test_results) continue;
            var reader: std.Io.Reader = .fixed(message.body);
            const flags = (try reader.takeStruct(Server.TestResults, .little)).flags;
            if (flags.status == .fail or flags.leak_count > 0 or flags.log_err_count > 0) {
                return .{ .failed = .{
                    .leak_count = flags.leak_count,
                    .log_err_count = flags.log_err_count,
                } };
            }
            return if (flags.status == .skip) .skip else .pass;
        }
    }
};

/// The names of all tests, in the order of their indices.
pub fn names(self: TestBinary, arena: std.mem.Allocator, io: std.Io) ![]const []const u8 {
    var process = try Process.start(self, io);
    defer process.stop();
    try process.send(.query_test_metadata, null);
    const deadline = now(io) + 60 * std.time.ms_per_s;
    while (true) {
        const message = try process.receive(arena, deadline);
        if (message.tag != .test_metadata) continue;
        var reader: std.Io.Reader = .fixed(message.body);
        const header = try reader.takeStruct(Server.TestMetadata, .little);
        const result = try arena.alloc([]const u8, header.tests_len);
        const offsets = try arena.alloc(u32, header.tests_len);
        for (offsets) |*offset| offset.* = try reader.takeInt(u32, .little);
        try reader.discardAll(@as(usize, header.tests_len) * @sizeOf(u32)); // expected panics
        const strings = try reader.take(header.string_bytes_len);
        for (result, offsets) |*name, offset| name.* = std.mem.sliceTo(strings[offset..], 0);
        return result;
    }
}

/// Runs `tests`, which are indices, in this order in one process. A test that
/// takes longer than `limit_ms` hangs.
pub fn run(self: TestBinary, io: std.Io, tests: []const u32, limit_ms: u64) !Run {
    const started = now(io);
    var process = try Process.start(self, io);
    defer process.stop();
    var buffer: [4096]u8 = undefined;
    for (tests, 0..) |index, position| {
        const how: @FieldType(Failure, "how") = failed: {
            process.send(.run_test, index) catch break :failed .crashed;
            const deadline = now(io) + @as(i64, @intCast(limit_ms));
            while (true) {
                var fixed = std.heap.FixedBufferAllocator.init(&buffer);
                const message = process.receive(fixed.allocator(), deadline) catch |err| switch (err) {
                    error.EndOfStream => break :failed .crashed,
                    error.Timeout => break :failed .hung,
                    else => return err,
                };
                if (message.tag != .test_results) continue;
                var reader: std.Io.Reader = .fixed(message.body);
                const flags = (try reader.takeStruct(Server.TestResults, .little)).flags;
                if (flags.status == .fail or flags.leak_count > 0 or flags.log_err_count > 0) break :failed .failed;
                break;
            }
            continue;
        };
        return .{ .failure = .{ .position = position, .how = how }, .ms = @intCast(now(io) - started) };
    }
    return .{ .failure = null, .ms = @intCast(now(io) - started) };
}

fn now(io: std.Io) i64 {
    return std.Io.Timestamp.now(io, .awake).toMilliseconds();
}

const Process = struct {
    io: std.Io,
    child: std.process.Child,

    fn start(binary: TestBinary, io: std.Io) !Process {
        const log = try fs.cwd().createFile(binary.log, .{ .truncate = true });
        defer log.close();
        var seed: [32]u8 = undefined;
        return .{
            .io = io,
            .child = try std.process.spawn(io, .{
                // If this program is killed, the outer limit ends a test that hangs.
                .argv = &.{
                    "timeout",                                                   "3600",       binary.path,
                    try std.fmt.bufPrint(&seed, "--seed=0x{x}", .{binary.seed}), "--listen=-",
                },
                .cwd = .{ .path = binary.cwd },
                .environ_map = binary.env,
                .stdin = .pipe,
                .stdout = .pipe,
                .stderr = .{ .file = .{ .handle = log.handle, .flags = .{ .nonblocking = false } } },
                // For `stop`: a test may start processes too.
                .pgid = 0,
            }),
        };
    }

    fn stop(self: *Process) void {
        std.posix.kill(-self.child.id.?, .KILL) catch {};
        self.child.kill(self.io);
    }

    fn send(self: *Process, tag: Client.Tag, body: ?u32) !void {
        var buffer: [64]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&buffer);
        try writer.writeStruct(Client.Header{ .tag = tag, .bytes_len = if (body == null) 0 else @sizeOf(u32) }, .little);
        if (body) |value| try writer.writeInt(u32, value, .little);
        try (fs.File{ .handle = self.child.stdin.?.handle }).writeAll(writer.buffered());
    }

    fn receive(self: *Process, allocator: std.mem.Allocator, deadline: i64) !struct { tag: Server.Tag, body: []const u8 } {
        var bytes: [@sizeOf(Server.Header)]u8 = undefined;
        try self.readAll(&bytes, deadline);
        var reader: std.Io.Reader = .fixed(&bytes);
        const header = try reader.takeStruct(Server.Header, .little);
        const body = try allocator.alloc(u8, header.bytes_len);
        try self.readAll(body, deadline);
        return .{ .tag = header.tag, .body = body };
    }

    fn readAll(self: *Process, buffer: []u8, deadline: i64) !void {
        const stdout: fs.File = .{ .handle = self.child.stdout.?.handle };
        var done: usize = 0;
        while (done < buffer.len) {
            const left = std.math.clamp(deadline - now(self.io), 0, std.math.maxInt(i32));
            var fds = [_]std.posix.pollfd{.{ .fd = stdout.handle, .events = posix.POLL.IN, .revents = 0 }};
            if (try std.posix.poll(&fds, @intCast(left)) == 0) return error.Timeout;
            const count = try stdout.read(buffer[done..]);
            if (count == 0) return error.EndOfStream;
            done += count;
        }
    }
};

const example_env = "VARUNA_EXAMPLE_TEST";

// The binary of these tests is also the one that they run.
test "an example that the other tests run in a child process" {
    var env = try std.testing.environ.createMap(std.testing.allocator);
    defer env.deinit();
    const how = env.get(example_env) orelse return;
    if (std.mem.eql(u8, how, "fail")) return error.Example;
    if (std.mem.eql(u8, how, "leak")) _ = try std.testing.allocator.create(u8);
    if (std.mem.eql(u8, how, "log")) @import("logging").scoped(.test_binary).err("an example", .{});
    if (std.mem.eql(u8, how, "crash")) std.process.exit(3);
    if (std.mem.eql(u8, how, "hang")) while (true) try std.testing.io.sleep(.fromSeconds(1), .awake);
}

/// Runs the example twice in one process.
fn runExample(how: []const u8) !Run {
    const io = std.testing.io;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var env = try std.testing.environ.createMap(arena);
    try env.put(example_env, how);
    const binary: TestBinary = .{
        .path = try std.process.executablePathAlloc(io, arena),
        .cwd = ".",
        .env = &env,
        .seed = 1,
        .log = try fs.path.join(arena, &.{ ".zig-cache/tmp", &tmp.sub_path, "log" }),
    };
    for (try binary.names(arena, io), 0..) |name, i| {
        if (!std.mem.endsWith(u8, name, "test.an example that the other tests run in a child process")) continue;
        const index: u32 = @intCast(i);
        return binary.run(io, &.{ index, index }, if (std.mem.eql(u8, how, "hang")) 200 else 60_000);
    }
    return error.NoSuchTest;
}

test "every way in which a test can fail is seen, and says which test" {
    // The process would start itself again and again.
    var env = try std.testing.environ.createMap(std.testing.allocator);
    defer env.deinit();
    if (env.get(example_env) != null) return;

    try std.testing.expectEqual(null, (try runExample("pass")).failure);
    for ([_][]const u8{ "fail", "leak", "log" }) |how|
        try std.testing.expectEqual(Failure{ .position = 0, .how = .failed }, (try runExample(how)).failure);
    try std.testing.expectEqual(Failure{ .position = 0, .how = .crashed }, (try runExample("crash")).failure);
    try std.testing.expectEqual(Failure{ .position = 0, .how = .hung }, (try runExample("hang")).failure);
}
