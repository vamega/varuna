//! Shared epoll network checks and tests specific to the blocking file pool.

const std = @import("std");
const fs = @import("fs_compat");
const testing = std.testing;
const posix = @import("posix_compat");

const varuna = @import("varuna");
const ifc = varuna.io.io_interface;
const epoll_posix_io = varuna.io.epoll_posix_io;
const EpollPosixIO = epoll_posix_io.EpollPosixIO;

const Completion = ifc.Completion;
const Result = ifc.Result;
const CallbackAction = ifc.CallbackAction;

const network = @import("epoll_network.zig").Checks(EpollPosixIO);

fn skipIfUnavailable() !EpollPosixIO {
    return EpollPosixIO.init(testing.allocator, .{}) catch return error.SkipZigTest;
}

test "EpollPosixIO multi-tick send/recv round-trip on real socketpair" {
    try network.roundTrip();
}

test "EpollPosixIO closeSocket cancels parked send callback" {
    try network.closeParkedSend();
}

test "EpollPosixIO queues multiple same-fd sends submitted before readiness" {
    try network.sendInOrder();
}

test "EpollPosixIO recv rearm after peer close delivers EOF" {
    try network.rearmAfterClose();
}

test "EpollPosixIO HttpExecutor completes close-delimited response" {
    try network.closeDelimitedResponse();
}

test "EpollPosixIO multiple timers fire in deadline order" {
    try network.timerOrder();
}

test "EpollPosixIO cancel on registered recv before data delivers OperationCanceled" {
    try network.cancelRecv();
}

test "EpollPosixIO accepts a completion again after a submission without memory" {
    try network.resubmitAfterNoMemory();
}

test "EpollPosixIO socket op produces a non-blocking fd" {
    try network.nonblockingSocket();
}

test "EpollPosixIO panics when a callback calls tick" {
    try network.reentrantTickPanics();
}

test "EpollPosixIO file ops complete asynchronously via BlockingOpPool" {
    // The five file-op methods (fsync, truncate, fallocate, read, write)
    // route through the pool. Workers run the syscall, push the result,
    // and signal `wakeup_fd`; `tick` drains the queue and fires
    // callbacks. Asserts each op delivers a successful result against a
    // real tmpfile.
    var io = try skipIfUnavailable();
    defer io.deinit();
    io.bindWakeup();

    var tmp = fs.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(
        "epoll_file_ops_test",
        .{ .read = true, .truncate = true },
    );
    defer file.close();
    try file.writeAll("varuna_initial");

    const Box = struct {
        fsync_calls: u32 = 0,
        fsync_err: ?anyerror = null,
        truncate_calls: u32 = 0,
        truncate_err: ?anyerror = null,
        fallocate_calls: u32 = 0,
        fallocate_err: ?anyerror = null,
    };
    var box = Box{};

    const fsync_cb = struct {
        fn cb(ud: ?*anyopaque, _: *Completion, result: Result) CallbackAction {
            const b: *Box = @ptrCast(@alignCast(ud.?));
            b.fsync_calls += 1;
            switch (result) {
                .fsync => |r| if (r) |_| {} else |err| {
                    b.fsync_err = err;
                },
                else => {},
            }
            return .disarm;
        }
    }.cb;
    const truncate_cb = struct {
        fn cb(ud: ?*anyopaque, _: *Completion, result: Result) CallbackAction {
            const b: *Box = @ptrCast(@alignCast(ud.?));
            b.truncate_calls += 1;
            switch (result) {
                .truncate => |r| if (r) |_| {} else |err| {
                    b.truncate_err = err;
                },
                else => {},
            }
            return .disarm;
        }
    }.cb;
    const fallocate_cb = struct {
        fn cb(ud: ?*anyopaque, _: *Completion, result: Result) CallbackAction {
            const b: *Box = @ptrCast(@alignCast(ud.?));
            b.fallocate_calls += 1;
            switch (result) {
                .fallocate => |r| if (r) |_| {} else |err| {
                    b.fallocate_err = err;
                },
                else => {},
            }
            return .disarm;
        }
    }.cb;

    var fsync_c = Completion{};
    var truncate_c = Completion{};
    var fallocate_c = Completion{};
    try io.fsync(.{ .fd = file.handle, .datasync = true }, &fsync_c, &box, fsync_cb);
    try io.truncate(.{ .fd = file.handle, .length = 4096 }, &truncate_c, &box, truncate_cb);
    try io.fallocate(.{ .fd = file.handle, .offset = 0, .len = 4096 }, &fallocate_c, &box, fallocate_cb);

    var attempts: u32 = 0;
    while ((box.fsync_calls < 1 or
        box.truncate_calls < 1 or
        box.fallocate_calls < 1) and attempts < 200) : (attempts += 1)
    {
        try io.tick(1);
    }

    try testing.expectEqual(@as(u32, 1), box.fsync_calls);
    try testing.expectEqual(@as(u32, 1), box.truncate_calls);
    try testing.expectEqual(@as(u32, 1), box.fallocate_calls);
    try testing.expectEqual(@as(?anyerror, null), box.fsync_err);
    try testing.expectEqual(@as(?anyerror, null), box.truncate_err);
    // tmpfs may reject fallocate with OperationNotSupported on
    // pre-5.10 kernels; that's the daemon's documented fallback path
    // and counts as a clean delivery.
    try testing.expect(box.fallocate_err == null or box.fallocate_err.? == error.OperationNotSupported);
}

test "EpollPosixIO write-then-read round-trips through the pool" {
    var io = try skipIfUnavailable();
    defer io.deinit();
    io.bindWakeup();

    var tmp = fs.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(
        "epoll_rw_round_trip",
        .{ .read = true, .truncate = true },
    );
    defer file.close();

    const Box = struct {
        write_n: ?usize = null,
        read_n: ?usize = null,
        read_buf: [16]u8 = undefined,
        done: u32 = 0,
    };
    var box = Box{};

    const write_cb = struct {
        fn cb(ud: ?*anyopaque, _: *Completion, result: Result) CallbackAction {
            const b: *Box = @ptrCast(@alignCast(ud.?));
            switch (result) {
                .write => |r| b.write_n = r catch null,
                else => {},
            }
            b.done += 1;
            return .disarm;
        }
    }.cb;
    const read_cb = struct {
        fn cb(ud: ?*anyopaque, _: *Completion, result: Result) CallbackAction {
            const b: *Box = @ptrCast(@alignCast(ud.?));
            switch (result) {
                .read => |r| b.read_n = r catch null,
                else => {},
            }
            b.done += 1;
            return .disarm;
        }
    }.cb;

    var write_c = Completion{};
    try io.write(.{ .fd = file.handle, .buf = "varuna", .offset = 0 }, &write_c, &box, write_cb);

    var attempts: u32 = 0;
    while (box.done < 1 and attempts < 200) : (attempts += 1) try io.tick(1);
    try testing.expectEqual(@as(usize, 6), box.write_n.?);

    var read_c = Completion{};
    try io.read(.{ .fd = file.handle, .buf = &box.read_buf, .offset = 0 }, &read_c, &box, read_cb);

    attempts = 0;
    while (box.done < 2 and attempts < 200) : (attempts += 1) try io.tick(1);
    try testing.expectEqual(@as(usize, 6), box.read_n.?);
    try testing.expectEqualStrings("varuna", box.read_buf[0..6]);
}

test "EpollPosixIO concurrent file ops all complete" {
    var io = try skipIfUnavailable();
    defer io.deinit();
    io.bindWakeup();

    var tmp = fs.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(
        "epoll_concurrent_writes",
        .{ .read = true, .truncate = true },
    );
    defer file.close();
    try posix.ftruncate(file.handle, 64 * 16);

    const op_count: u32 = 64;
    const Box = struct {
        completed: u32 = 0,
        errs: u32 = 0,
    };
    var box = Box{};

    const write_cb = struct {
        fn cb(ud: ?*anyopaque, _: *Completion, result: Result) CallbackAction {
            const b: *Box = @ptrCast(@alignCast(ud.?));
            b.completed += 1;
            switch (result) {
                .write => |r| if (r) |_| {} else |_| {
                    b.errs += 1;
                },
                else => b.errs += 1,
            }
            return .disarm;
        }
    }.cb;

    const completions = try testing.allocator.alloc(Completion, op_count);
    defer testing.allocator.free(completions);
    @memset(completions, Completion{});

    for (0..op_count) |i| {
        try io.write(.{
            .fd = file.handle,
            .buf = "varuna_test_op_!",
            .offset = i * 16,
        }, &completions[i], &box, write_cb);
    }

    var attempts: u32 = 0;
    while (box.completed < op_count and attempts < 1000) : (attempts += 1) {
        try io.tick(1);
    }
    try testing.expectEqual(op_count, box.completed);
    try testing.expectEqual(@as(u32, 0), box.errs);
}

test "EpollPosixIO file op against a closed fd surfaces an error" {
    var io = try skipIfUnavailable();
    defer io.deinit();
    io.bindWakeup();

    const Box = struct {
        called: u32 = 0,
        err: ?anyerror = null,
    };
    var box = Box{};

    const write_cb = struct {
        fn cb(ud: ?*anyopaque, _: *Completion, result: Result) CallbackAction {
            const b: *Box = @ptrCast(@alignCast(ud.?));
            b.called += 1;
            switch (result) {
                .write => |r| if (r) |_| {} else |err| {
                    b.err = err;
                },
                else => {},
            }
            return .disarm;
        }
    }.cb;

    var c = Completion{};
    try io.write(.{ .fd = -1, .buf = "boom", .offset = 0 }, &c, &box, write_cb);

    var attempts: u32 = 0;
    while (box.called == 0 and attempts < 200) : (attempts += 1) try io.tick(1);
    try testing.expectEqual(@as(u32, 1), box.called);
    try testing.expect(box.err != null);
}
