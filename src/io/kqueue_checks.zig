//! Checks that also run on hosts without kqueue.
const std = @import("std");
const testing = std.testing;
const posix = @import("posix_compat");
const Operation = @import("io_interface.zig").Operation;

pub fn timerOrder(comptime Entry: type, comptime less: anytype) !void {
    // Ordered by deadline, then sequence. Include ties and both integer limits.
    const ordered = [_]Entry{
        .{ .deadline_ns = 0, .seq = std.math.maxInt(u32), .completion = undefined },
        .{ .deadline_ns = 20, .seq = 0, .completion = undefined },
        .{ .deadline_ns = 20, .seq = 1, .completion = undefined },
        .{ .deadline_ns = 20, .seq = std.math.maxInt(u32), .completion = undefined },
        .{ .deadline_ns = std.math.maxInt(u64), .seq = 0, .completion = undefined },
    };
    for (ordered, 0..) |a, i| {
        for (ordered, 0..) |b, j| try testing.expectEqual(i < j, less(a, b));
    }
}

pub fn cancellation(comptime cancelled: anytype) !void {
    inline for (@typeInfo(Operation).@"union".field_names) |name| {
        if (comptime std.mem.eql(u8, name, "none")) continue;
        // Cancellation inspects only the tag, never the operation payload.
        const result = cancelled(@unionInit(Operation, name, undefined));
        try testing.expectEqualStrings(name, @tagName(result));
        try testing.expectError(error.OperationCanceled, @field(result, name));
    }
}

pub fn errnos(comptime translate: anytype) !void {
    try testing.expectEqual(error.ConnectionRefused, translate(@backingInt(posix.E.CONNREFUSED)));
    try testing.expectEqual(error.SocketNotConnected, translate(@backingInt(posix.E.NOTCONN)));
    try testing.expectEqual(error.DestinationAddressRequired, translate(@backingInt(posix.E.DESTADDRREQ)));
    try testing.expectEqual(error.WouldBlock, translate(@backingInt(posix.E.AGAIN)));
    try testing.expectEqual(error.Unexpected, translate(99999));
}
