const std = @import("std");
const hegel = @import("hegel");
const varuna = @import("varuna");
const harness = @import("harness.zig");
const Level = varuna.logging.Level;
const Output = varuna.io.LogOutput;

test "structured logging accounts for every record across mixed bursts and drains" {
    try harness.check(@src(), struct {
        fn property(tc: *hegel.TestCase) !void {
            const levels = try tc.draw(hegel.gen.lists(hegel.gen.sampledFrom(Level, std.enums.values(Level)), .{
                .min_size = 1,
                .max_size = 16,
            }));
            try harness.call(tc, 2 << 20, check, .{levels});
        }

        fn check(a: std.mem.Allocator, levels: []const Level) !void {
            var io = try varuna.io.sim_io.SimIO.init(a, .{ .socket_capacity = 1, .pending_capacity = 4 });
            defer io.deinit();
            try io.setFileBytes(2, "");
            var out = try Output.init(a, .logfmt, true, false, .off);
            defer out.deinit(a);
            defer out.finish(&io) catch unreachable;
            const sink = out.sink();
            var offered: u64 = 0;
            var dropped: std.EnumArray(Level, u64) = .initFill(0);
            for (levels) |level| {
                // Begin with a debug burst and then vary the next level.
                // Drain between bursts so the queue wraps many times.
                for ([_]Level{ .debug, level }, [_]usize{ 97, 33 }) |kind, count| {
                    const limit: usize = switch (kind) {
                        .debug => 96,
                        .info => 112,
                        .warn => 120,
                        .@"error" => 128,
                    };
                    const before = out.stats().console.?.queue_depth;
                    for (0..count) |_| sink.send(sink.context, kind, .{ .line = "msg=entry\n" });
                    offered += count;
                    dropped.getPtr(kind).* += (before + count) -| limit;
                }
                // SimIO may accept only a prefix of any one write.
                while (true) {
                    out.pump(&io);
                    try std.testing.expect(out.stats().console.?.write_in_flight);
                    try io.tick(1);
                    if (out.stats().console.?.pending_bytes == 0) break;
                }
                const dest = out.stats().console.?;
                try std.testing.expectEqual(0, dest.queue_depth);
                try std.testing.expectEqual(offered, dest.dropped + dest.records_written);
                inline for (comptime std.enums.values(Level)) |kind| {
                    try std.testing.expectEqual(dropped.get(kind), @field(dest.dropped_by_level, @tagName(kind)));
                }
            }
        }
    }.property);
}

test "structured logging frames arbitrary journal values without injecting fields" {
    try harness.check(@src(), struct {
        fn property(tc: *hegel.TestCase) !void {
            const arbitrary = try tc.draw(hegel.gen.bytes(.{ .max_size = 256 }));
            try harness.call(tc, 0, check, .{arbitrary});
        }

        fn check(_: std.mem.Allocator, arbitrary: []const u8) !void {
            var buf: [varuna.logging.line_size]u8 = undefined;
            const packet = varuna.logging.encodeJournal(&buf, .native, 5, .warn, "test", "a\nPRIORITY=0", .{ .data = arbitrary, .ok = true });
            const head = "SYSLOG_IDENTIFIER=varuna\nPRIORITY=4\nVARUNA_TS_MS=5\nVARUNA_LEVEL=warn\nVARUNA_SCOPE=test\nMESSAGE";
            try std.testing.expect(std.mem.startsWith(u8, packet, head));
            var rest = try takeValue(packet[head.len..], "a\nPRIORITY=0");
            try std.testing.expect(std.mem.startsWith(u8, rest, "VARUNA_DATA"));
            rest = try takeValue(rest["VARUNA_DATA".len..], arbitrary);
            try std.testing.expectEqualStrings("VARUNA_OK=true\n", rest);
        }

        fn takeValue(bytes: []const u8, value: []const u8) ![]const u8 {
            const binary = std.mem.indexOfAny(u8, value, "\n\x00") != null;
            const start: usize = if (binary) 9 else 1;
            try std.testing.expect(bytes.len >= start + value.len + 1);
            try std.testing.expectEqual(@as(u8, if (binary) '\n' else '='), bytes[0]);
            if (binary) try std.testing.expectEqual(value.len, std.mem.readInt(u64, bytes[1..9], .little));
            const end = start + value.len;
            try std.testing.expectEqualSlices(u8, value, bytes[start..end]);
            try std.testing.expectEqual(@as(u8, '\n'), bytes[end]);
            return bytes[end + 1 ..];
        }
    }.property);
}
