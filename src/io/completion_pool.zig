//! Cache idle operations, not outstanding work. Each instance belongs to
//! one event loop. Operations keep their addresses across short I/O and
//! retries. A burst beyond the cache size uses the same allocator as before.
const std = @import("std");
const Allocator = std.mem.Allocator;

pub fn Pool(comptime T: type) type {
    return SizedPool(T, 32);
}

/// A write span and its file request often finish in the same burst.
/// On x86-64, 256 idle pairs cost 106 KiB plus two 2 KiB pointer stacks.
pub fn DiskPool(comptime T: type) type {
    return SizedPool(T, 256);
}

pub fn SizedPool(comptime T: type, comptime limit: usize) type {
    return struct {
        const Self = @This();

        idle: [limit]*T = undefined,
        count: usize = 0,
        allocations: u64 = 0,
        discards: u64 = 0,

        pub fn retainedBytes(self: *const Self) usize {
            return self.count * @sizeOf(T);
        }

        /// The caller must initialize the entire object before submission.
        pub fn acquire(self: *Self, allocator: Allocator) !*T {
            if (self.count == 0) {
                const item = try allocator.create(T);
                self.allocations +|= 1;
                return item;
            }
            self.count -= 1;
            return self.idle[self.count];
        }

        /// Call only after the final completion or a rejected submission.
        pub fn release(self: *Self, allocator: Allocator, item: *T) void {
            if (self.count == self.idle.len) {
                self.discards +|= 1;
                return allocator.destroy(item);
            }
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

test "a repeated burst of disk operations needs no new allocations" {
    var counter = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    const a = counter.allocator();
    var pool: DiskPool(u64) = .{};
    defer pool.deinit(a);
    var items: [256]*u64 = undefined;
    for (0..2) |_| {
        for (&items) |*item| item.* = try pool.acquire(a);
        for (items) |item| pool.release(a, item);
    }
    try std.testing.expectEqual(items.len, counter.allocations);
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
    try std.testing.expectEqual(1, pool.discards);
    try std.testing.expectEqual(items.len, pool.allocations);
    try std.testing.expectEqual(pool.idle.len * @sizeOf(usize), pool.retainedBytes());
    counting.fail_index = counting.alloc_index;
    for (items[0..pool.idle.len], 0..) |*slot, i| {
        slot.* = try pool.acquire(a);
        slot.*.* = i;
    }
    try std.testing.expectError(error.OutOfMemory, pool.acquire(a));
    try std.testing.expectEqual(items.len, pool.allocations);
    for (items[0..pool.idle.len], 0..) |item, i| {
        try std.testing.expectEqual(i, item.*);
        pool.release(a, item);
    }
}
