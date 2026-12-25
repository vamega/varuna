//! Recent operator messages for authenticated clients. Owned by the event loop.
//! Only add messages intended for clients. Raw logs can contain tracker secrets.
const std = @import("std");
const StatusLog = @This();

pub const capacity = 32;
pub const Level = enum { normal, info, warning, critical };

const Entry = struct {
    timestamp: i64,
    level: Level,
    storage: [384]u8,
    len: usize,

    pub fn message(self: *const Entry) []const u8 {
        return self.storage[0..self.len];
    }
};

entries: [capacity]Entry = undefined,
next_id: usize = 0,

/// Copy the text before a live settings update can release its strings.
pub fn add(self: *StatusLog, timestamp: i64, level: Level, comptime fmt: []const u8, args: anytype) []const u8 {
    const entry = &self.entries[self.next_id % capacity];
    entry.timestamp = timestamp;
    entry.level = level;
    var writer = std.Io.Writer.fixed(&entry.storage);
    writer.print(fmt, args) catch {};
    entry.len = writer.end;
    self.next_id += 1;
    return entry.message();
}

pub fn firstId(self: *const StatusLog) usize {
    return self.next_id -| capacity;
}

pub fn get(self: *const StatusLog, id: usize) *const Entry {
    std.debug.assert(id >= self.firstId() and id < self.next_id);
    return &self.entries[id % capacity];
}

test "status log keeps the newest messages in order across wraparound" {
    var history: StatusLog = .{};
    for (0..2 * capacity + 3) |i| _ = history.add(@intCast(i), .warning, "event {d}", .{i});
    try std.testing.expectEqual(capacity + 3, history.firstId());
    for (history.firstId()..history.next_id) |id| {
        const entry = history.get(id);
        try std.testing.expectEqual(@as(i64, @intCast(id)), entry.timestamp);
        var buf: [64]u8 = undefined;
        try std.testing.expectEqualStrings(try std.fmt.bufPrint(&buf, "event {d}", .{id}), entry.message());
    }
}
