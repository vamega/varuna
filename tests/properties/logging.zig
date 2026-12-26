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
            var out = try Output.init(a, .logfmt, true, false);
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
                    for (0..count) |_| sink.send(sink.context, kind, "msg=entry\n");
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
