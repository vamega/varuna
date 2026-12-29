//! Visits all sessions from time to time, spread over passes of the main loop.
//! With tens of thousands of torrents one visit to all of them takes long enough
//! to hold up the peers.

const std = @import("std");

pub const SessionScan = struct {
    /// Time from one begin to the next. Also the time that one scan may take on
    /// an idle daemon, whose passes are few.
    period_ms: i64,
    begun_ms: ?i64 = null,
    /// When the last part was visited. Null between two scans.
    visited_ms: ?i64 = null,
    /// Where the map iterator goes on. Changes to the map may make a scan miss
    /// or repeat a session, and the next scan makes up for it.
    position: u32 = 0,

    /// This many sessions are visited in one pass, or more if passes are few.
    pub const part_size = 512;
    /// A small collection can be visited on every pass; beyond this a
    /// collection is visited once per `period_ms` so the idle work does not
    /// grow tenfold with every added torrent.
    pub const per_pass_max = 64;

    /// How many sessions this pass visits. The first scan begins one period
    /// after the first call.
    pub fn begin(self: *SessionScan, count: usize, now_ms: i64) usize {
        const visited = self.visited_ms orelse blk: {
            const begun = self.begun_ms orelse now_ms;
            // The clock can go back.
            if (self.begun_ms != null and now_ms >= begun and now_ms - begun < self.period_ms) return 0;
            const is_first = self.begun_ms == null;
            self.begun_ms = now_ms;
            if (is_first and self.period_ms > 0) return 0;
            self.position = 0;
            break :blk now_ms;
        };
        self.visited_ms = now_ms;
        const elapsed: u64 = @intCast(std.math.clamp(now_ms - visited, 0, self.period_ms));
        const share = count * elapsed / @max(1, @as(u64, @intCast(self.period_ms)));
        return @max(part_size, share);
    }

    /// The next session of this pass, or null when the scan is at its end.
    pub fn next(self: *SessionScan, sessions: anytype) @TypeOf(sessions.get("")) {
        var iter = sessions.iterator();
        iter.index = @min(self.position, sessions.capacity());
        const entry = iter.next() orelse {
            self.visited_ms = null;
            return null;
        };
        self.position = iter.index;
        return entry.value_ptr.*;
    }
};

test "a scan visits every session once in a period, a part in each pass" {
    const gpa = std.testing.allocator;
    var sessions: std.StringHashMap(*u32) = .init(gpa);
    defer sessions.deinit();
    const count = 3 * SessionScan.part_size;
    var names: [count][4]u8 = undefined;
    var visits: [count]u32 = @splat(0);
    for (&names, &visits, 0..) |*name, *visit, i| {
        _ = std.fmt.bufPrint(name, "{x:0>4}", .{i}) catch unreachable;
        try sessions.put(name, visit);
    }

    var scan: SessionScan = .{ .period_ms = 1000 };
    var now: i64 = 50;
    var most: u32 = 0;
    // A busy daemon passes every millisecond. Three scans fit in this time.
    for (0..3500) |_| {
        var budget = scan.begin(count, now);
        var visited: u32 = 0;
        while (budget > 0) : (budget -= 1) {
            (scan.next(&sessions) orelse break).* += 1;
            visited += 1;
        }
        most = @max(most, visited);
        now += 1;
    }
    try std.testing.expectEqual(SessionScan.part_size, most);
    try std.testing.expectEqualSlices(u32, &@as([count]u32, @splat(3)), &visits);

    // With few passes, a part is as large as the time asks for.
    scan = .{ .period_ms = 1000, .begun_ms = 0 };
    now = 1000;
    var passes: u32 = 0;
    while (true) : (now += 500) {
        passes += 1;
        var budget = scan.begin(count, now);
        while (budget > 0) : (budget -= 1) _ = scan.next(&sessions) orelse break;
        if (scan.visited_ms == null) break;
    }
    try std.testing.expect(passes <= 4);
}
