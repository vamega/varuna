//! `SimIO` must stop a program that breaks the IO contract. Each case runs in
//! a child process, because the panic cannot be caught.

const std = @import("std");
const printReport = @import("logging").report;
const builtin = @import("builtin");
const fs = @import("fs_compat");
const posix = @import("posix_compat");
const varuna = @import("varuna");

const testing = std.testing;
const ifc = varuna.io.io_interface;
const kernel_loans = varuna.io.kernel_loans;
const SimIO = varuna.io.sim_io.SimIO;
const Completion = ifc.Completion;

const Log = struct {
    fires: u32 = 0,
    result: ?ifc.Result = null,
    action: ifc.CallbackAction = .disarm,

    fn callback(ud: ?*anyopaque, _: *Completion, result: ifc.Result) ifc.CallbackAction {
        const self: *Log = @ptrCast(@alignCast(ud.?));
        self.fires += 1;
        self.result = result;
        return self.action;
    }
};

/// A socket pair with a recv in flight on the first one.
const Scene = struct {
    io: SimIO,
    loans: kernel_loans.LoanCheckingAllocator = .{ .child = testing.allocator },
    fds: [2]posix.fd_t = undefined,
    buf: []u8 = undefined,
    c: Completion = .{},
    other: Completion = .{},
    log: Log = .{},

    fn init(self: *Scene) !void {
        self.* = .{ .io = try SimIO.init(testing.allocator, .{ .hostility = .none }) };
        self.fds = try self.io.createSocketpair();
        self.buf = try self.loans.allocator().alloc(u8, 64);
        try self.io.recv(.{ .fd = self.fds[0], .buf = self.buf }, &self.c, &self.log, Log.callback);
    }

    fn openFile(self: *Scene) !posix.fd_t {
        try self.io.openat(.{
            .dir_fd = posix.AT.FDCWD,
            .path = "file",
            .flags = .{ .ACCMODE = .RDWR, .CREAT = true },
            .mode = 0o600,
        }, &self.other, &self.log, Log.callback);
        try self.io.tick(1);
        return self.log.result.?.openat;
    }
};

const violations = struct {
    fn @"was freed while"(s: *Scene) !void {
        s.loans.allocator().free(s.buf);
    }
    fn @"incoming buffer"(s: *Scene) !void {
        s.buf[3] = 1;
        try s.io.tick(0);
    }
    // What peer setup did when the event loop freed its peers too early.
    fn @"was freed while setsockopt"(s: *Scene) !void {
        const option = try s.loans.allocator().create(c_int);
        option.* = 1;
        try s.io.setsockopt(.{
            .fd = s.fds[0],
            .level = posix.SOL.SOCKET,
            .optname = posix.SO.REUSEADDR,
            .optval = std.mem.asBytes(option),
        }, &s.other, &s.log, Log.callback);
        s.loans.allocator().destroy(option);
    }
    fn @"outgoing buffer"(s: *Scene) !void {
        var bytes: [100]u8 = @splat(1);
        const full: [70_000]u8 = @splat(0);
        for (0..2) |_| {
            var c = Completion{};
            var log = Log{};
            try s.io.send(.{ .fd = s.fds[0], .buf = &full }, &c, &log, Log.callback);
            if (log.fires == 0) try s.io.tick(0);
            if (log.fires == 0) break; // the queue is full
        }
        try s.io.send(.{ .fd = s.fds[0], .buf = &bytes }, &s.other, &s.log, Log.callback);
        bytes[5] = 2;
        try s.io.tick(0);
    }
    fn @"was reset, reused or freed"(s: *Scene) !void {
        s.c = .{};
        try s.io.tick(0);
    }
    fn @"was submitted on the same completion"(s: *Scene) !void {
        try s.io.timeout(.{ .ns = 1 }, &s.c, &s.log, Log.callback);
    }
    fn @"second receive"(s: *Scene) !void {
        var buf: [4]u8 = undefined;
        try s.io.recv(.{ .fd = s.fds[0], .buf = &buf }, &s.other, &s.log, Log.callback);
    }
    fn @"was closed before"(s: *Scene) !void {
        s.io.closeSocket(s.fds[1]);
        try s.io.send(.{ .fd = s.fds[1], .buf = "x" }, &s.other, &s.log, Log.callback);
    }
    fn @"was closed twice"(s: *Scene) !void {
        s.io.closeSocket(s.fds[1]);
        s.io.closeSocket(s.fds[1]);
    }
    fn @"was closed"(s: *Scene) !void {
        try s.io.close(.{ .fd = s.fds[0] }, &s.other, &s.log, Log.callback);
    }
    // Not through the backend, as the storage code does it.
    fn @"when fd"(s: *Scene) !void {
        const fd = try s.openFile();
        try s.io.write(.{ .fd = fd, .buf = "data", .offset = 0 }, &s.other, &s.log, Log.callback);
        (fs.File{ .handle = fd }).close();
    }
    fn @"returned .rearm"(s: *Scene) !void {
        s.log.action = .rearm;
        try s.io.cancel(.{ .target = &s.c }, &s.other, &s.log, Log.callback);
        s.log.action = .rearm;
        while (true) try s.io.tick(1);
    }
    fn @"still in flight at the end"(s: *Scene) !void {
        s.io.deinit();
    }
    fn @"were never closed"(s: *Scene) !void {
        _ = try s.openFile();
        s.io.closeSocket(s.fds[0]);
        try s.io.tick(1);
        s.io.checkAllReturned();
    }
};

/// What a process prints before it aborts, or an error if it does not.
fn expectPanic(comptime violate: fn (*Scene) anyerror!void, message: []const u8) !void {
    const pipe = try posix.pipe();
    const pid = std.c.fork();
    if (pid < 0) return error.SkipZigTest;
    if (pid == 0) {
        _ = std.c.dup2(pipe[1], 2);
        posix.close(pipe[0]);
        posix.close(pipe[1]);
        var scene: Scene = undefined;
        scene.init() catch std.c._exit(3);
        violate(&scene) catch std.c._exit(4);
        std.c._exit(0);
    }
    posix.close(pipe[1]);
    defer posix.close(pipe[0]);
    var output: std.ArrayList(u8) = .empty;
    defer output.deinit(testing.allocator);
    while (true) {
        var chunk: [4096]u8 = undefined;
        const n = try posix.read(pipe[0], &chunk);
        if (n == 0) break;
        try output.appendSlice(testing.allocator, chunk[0..n]);
    }
    var status: c_int = 0;
    _ = std.c.waitpid(pid, &status, 0);
    if (std.mem.indexOf(u8, output.items, message) == null) {
        printReport("expected a panic with \"{s}\", got status {d} and:\n{s}\n", .{ message, status, output.items[0..@min(output.items.len, 2000)] });
        return error.ViolationNotFound;
    }
    try testing.expect(status & 0x7f != 0); // ended by a signal
}

test "breaking the IO contract is a panic" {
    inline for (@typeInfo(violations).@"struct".decl_names) |name| {
        try expectPanic(@field(violations, name), name);
    }
}

test "a receive buffer holds junk until its callback, and lent memory comes back" {
    var scene: Scene = undefined;
    try scene.init();
    try testing.expectEqual(kernel_loans.junk, scene.buf[0]);
    try scene.io.send(.{ .fd = scene.fds[1], .buf = "hello" }, &scene.other, &scene.log, Log.callback);
    while (scene.log.fires < 2) try scene.io.tick(1);
    try testing.expectEqualStrings("hello", scene.buf[0..5]);
    scene.loans.allocator().free(scene.buf);
    for (scene.fds) |fd| scene.io.closeSocket(fd);
    scene.io.checkAllReturned();
    scene.io.deinit();
}

test "a new descriptor can get the number of a closed one" {
    var io = try SimIO.init(testing.allocator, .{ .hostility = .severe });
    defer io.deinit();
    const old = try io.createSocketpair();
    for (old) |fd| io.closeSocket(fd);
    try testing.expectEqual(old, try io.createSocketpair());
}
