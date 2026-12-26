//! Cache idle operations, not outstanding work. Each instance belongs to
//! one event loop. Operations keep their addresses across short I/O and
//! retries. A burst beyond the cache size uses the same allocator as before.
const std = @import("std");
const Allocator = std.mem.Allocator;

pub fn Pool(comptime T: type) type {
    return struct {
        const Self = @This();

        // 32 spans and 32 file requests retain about 13 KiB per busy loop
        // on x86-64. Empty loops pay only for the pointer stacks.
        idle: [32]*T = undefined,
        count: usize = 0,

        /// The caller must initialize the entire object before submission.
        pub fn acquire(self: *Self, allocator: Allocator) !*T {
            if (self.count == 0) return allocator.create(T);
            self.count -= 1;
            return self.idle[self.count];
        }

        /// Call only after the final completion or a rejected submission.
        pub fn release(self: *Self, allocator: Allocator, item: *T) void {
            if (self.count == self.idle.len) return allocator.destroy(item);
            item.* = undefined;
            self.idle[self.count] = item;
            self.count += 1;
        }

        pub fn deinit(self: *Self, allocator: Allocator) void {
            for (self.idle[0..self.count]) |item| allocator.destroy(item);
            self.count = 0;
        }
    };
}

test "completion pool bounds idle storage and reuses it without allocating" {
    var pool: Pool(usize) = .{};
    var counting = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    const a = counting.allocator();
    var items: [pool.idle.len + 1]*usize = undefined;
    for (&items, 0..) |*slot, i| {
        slot.* = try pool.acquire(a);
        slot.*.* = i;
    }
    for (items, 0..) |item, i| {
        try std.testing.expectEqual(i, item.*);
        pool.release(a, item);
    }
    defer pool.deinit(a);
    try std.testing.expectEqual(1, counting.deallocations);
    counting.fail_index = counting.alloc_index;
    for (items[0..pool.idle.len], 0..) |*slot, i| {
        slot.* = try pool.acquire(a);
        slot.*.* = i;
    }
    try std.testing.expectError(error.OutOfMemory, pool.acquire(a));
    for (items[0..pool.idle.len], 0..) |item, i| {
        try std.testing.expectEqual(i, item.*);
        pool.release(a, item);
    }
}
