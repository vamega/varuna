const std = @import("std");
const posix = @import("posix_compat");
const varuna = @import("varuna");
const socket_util = varuna.net.socket;

fn expectDevice(fd: posix.fd_t, expected: []const u8) !void {
    var buf: [16]u8 = undefined;
    var len: u32 = buf.len;
    const rc = std.os.linux.getsockopt(fd, posix.SOL.SOCKET, posix.bind_to_device, &buf, &len);
    if (posix.errno(rc) != .SUCCESS) return error.GetSockOptFailed;
    try std.testing.expectEqualStrings(expected, std.mem.sliceTo(buf[0..len], 0));
}

test "socket binds to loopback device" {
    const fd = try posix.socket(posix.AF.INET, posix.SOCK.STREAM | posix.SOCK.CLOEXEC, posix.IPPROTO.TCP);
    defer posix.close(fd);

    try expectDevice(fd, "");
    socket_util.applyBindDevice(fd, "lo") catch |err| {
        if (err == error.BindDevicePermissionDenied) return error.SkipZigTest;
        return err;
    };
    try expectDevice(fd, "lo");
}

test "the interface name must be nonempty and leave room for a terminator" {
    const fd = try posix.socket(posix.AF.INET, posix.SOCK.STREAM | posix.SOCK.CLOEXEC, posix.IPPROTO.TCP);
    defer posix.close(fd);

    for ([_][]const u8{ "", "0123456789abcdef", "this_name_is_way_too_long_for_ifnamsiz" }) |name| {
        try std.testing.expectError(error.InvalidInterfaceName, socket_util.applyBindDevice(fd, name));
    }
}

test "socket rejects non-existent device" {
    const fd = try posix.socket(posix.AF.INET, posix.SOCK.STREAM | posix.SOCK.CLOEXEC, posix.IPPROTO.TCP);
    defer posix.close(fd);

    const result = socket_util.applyBindDevice(fd, "noexist0");
    if (result) |_| {
        // Unexpected success — should not happen for a bogus interface.
        return error.UnexpectedSuccess;
    } else |err| {
        switch (err) {
            error.BindDevicePermissionDenied => return error.SkipZigTest,
            error.BindDeviceNotFound => {}, // expected
            else => return err,
        }
    }
}
