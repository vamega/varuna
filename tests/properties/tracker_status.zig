const std = @import("std");
const hegel = @import("hegel");
const TrackerStatus = @import("varuna").daemon.torrent_session.TorrentSession.TrackerStatus;
const harness = @import("harness.zig");

const Round = enum { both_answer, first_answers, second_answers, neither_answers, cancelled };

test "tracker history settles independently of hybrid reply order" {
    try harness.check(@src(), struct {
        fn property(tc: *hegel.TestCase) !void {
            const rounds = try tc.draw(hegel.gen.lists(hegel.gen.sampledFrom(Round, std.enums.values(Round)), .{
                .min_size = 1,
                .max_size = 12,
            }));
            try harness.call(tc, 2048, check, .{rounds});
        }

        fn check(a: std.mem.Allocator, rounds: []const Round) !void {
            var tracker: TrackerStatus = .{};
            defer tracker.deinit(a);
            const announce = &tracker.announce;
            var last_success: ?i64 = null;
            var last_failure: ?i64 = null;
            var failures: u32 = 0;
            for (rounds, 1..) |round, index| {
                const sent: i64 = @as(i64, @intCast(index)) * 10;
                announce.start(sent);
                announce.start(sent + 1);
                try std.testing.expectEqual(.updating, announce.state());
                switch (round) {
                    .cancelled => {
                        announce.cancel();
                        announce.cancel();
                    },
                    else => {
                        const first = round == .both_answer or round == .first_answers;
                        const second = round == .both_answer or round == .second_answers;
                        complete(announce, a, sent + 2, first);
                        try std.testing.expectEqual(.updating, announce.state());
                        complete(announce, a, sent + 3, second);
                        if (first or second) {
                            last_success = if (second) sent + 3 else sent + 2;
                            failures = 0;
                        } else failures += 1;
                        if (!first or !second) last_failure = if (!second) sent + 3 else sent + 2;
                    },
                }
                try std.testing.expectEqual(0, announce.pending);
                try std.testing.expectEqual(sent + 1, announce.last_attempt.?);
                try std.testing.expectEqual(last_success, announce.last_success);
                try std.testing.expectEqual(last_failure, announce.last_failure);
                try std.testing.expectEqual(failures, announce.consecutive_failures);
                const expected: @TypeOf(announce.state()) = if (failures > 0) .failed else if (last_success != null) .working else .waiting;
                try std.testing.expectEqual(expected, announce.state());
            }
        }

        fn complete(announce: anytype, a: std.mem.Allocator, now: i64, success: bool) void {
            if (success) announce.succeed(a, now, "") else announce.fail(a, now, "unavailable");
        }
    }.property);
}
