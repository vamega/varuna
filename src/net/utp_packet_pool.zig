const std = @import("std");

pub const PoolConfig = struct {
    initial_bytes: u64,
    max_bytes: u64,
    mtu_slot_bytes: usize = 1400,
    growth_chunk_bytes: u64 = 8 * 1024 * 1024,
};

pub const PoolStats = struct {
    capacity_bytes: u64 = 0,
    used_bytes: u64 = 0,
    peak_bytes: u64 = 0,
    free_bytes: u64 = 0,
    small_capacity_bytes: u64 = 0,
    small_used_bytes: u64 = 0,
    mtu_capacity_bytes: u64 = 0,
    mtu_used_bytes: u64 = 0,
    growth_count: u64 = 0,
    growth_failures: u64 = 0,
    allocation_failures: u64 = 0,
};

pub const UtpPacketHandle = struct {
    slot_index: usize,
    /// Of the slot. A handle that was freed does not fit it any more.
    gen: u64,
    capacity: usize,
    len: usize,
    buf: []u8,

    pub fn bytes(self: UtpPacketHandle) []u8 {
        return self.buf[0..self.len];
    }
};

pub const UtpPacketPool = struct {
    allocator: std.mem.Allocator,
    config: PoolConfig,
    // Packet bytes never move. Only the index and the list of slab owners grow.
    slabs: std.ArrayList([]u8) = .empty,
    slots: std.ArrayList(Slot) = .empty,
    mtu_capacity: u64 = 0,
    mtu_used: u64 = 0,
    free_heads: [class_count]?usize = @as([class_count]?usize, @splat(null)),
    capacity_bytes: u64 = 0,
    used_bytes: u64 = 0,
    peak_bytes: u64 = 0,
    growth_count: u64 = 0,
    growth_failures: u64 = 0,
    allocation_failures: u64 = 0,

    const class_count = 5;
    const mtu_class = 4;
    const small_bins = [_]usize{ 64, 128, 256, 512 };

    const Slot = struct {
        ptr: [*]u8,
        next_free: usize,
        class: u8,
        refs: u8 = 0,
        gen: u64 = 0,
    };

    pub fn init(allocator: std.mem.Allocator, config: PoolConfig) !UtpPacketPool {
        var pool = initEmpty(allocator, config);
        errdefer pool.deinit();
        try pool.preallocate(config.initial_bytes);
        return pool;
    }

    pub fn initEmpty(allocator: std.mem.Allocator, config: PoolConfig) UtpPacketPool {
        return .{
            .allocator = allocator,
            .config = config,
        };
    }

    pub fn deinit(self: *UtpPacketPool) void {
        std.debug.assert(self.used_bytes == 0);
        for (self.slabs.items) |slab| self.allocator.free(slab);
        self.slabs.deinit(self.allocator);
        self.slots.deinit(self.allocator);
        self.* = initEmpty(self.allocator, self.config);
    }

    pub fn preallocate(self: *UtpPacketPool, budget: u64) !void {
        const capped_budget = @min(budget, self.config.max_bytes);
        if (capped_budget <= self.capacity_bytes) return;
        try self.growMixed(capped_budget - self.capacity_bytes, null);
    }

    pub fn alloc(self: *UtpPacketPool, len: usize) !UtpPacketHandle {
        const class = self.classForLen(len) orelse return error.DatagramTooLarge;
        if (self.free_heads[class] == null) {
            self.growForClass(class) catch |err| {
                self.allocation_failures += 1;
                return err;
            };
        }
        const slot_index = self.free_heads[class] orelse {
            self.allocation_failures += 1;
            return error.PacketPoolExhausted;
        };
        var slot = &self.slots.items[slot_index];
        self.free_heads[class] = if (slot.next_free == none) null else slot.next_free;
        const capacity = self.classCapacity(class);
        slot.refs = 1;
        self.used_bytes += capacity;
        self.peak_bytes = @max(self.used_bytes, self.peak_bytes);
        if (class == mtu_class) self.mtu_used += capacity;
        return .{
            .slot_index = slot_index,
            .gen = slot.gen,
            .capacity = capacity,
            .len = len,
            .buf = slot.ptr[0..capacity],
        };
    }

    /// The event loop owns both the send and the retransmission window.
    pub fn retainSend(self: *UtpPacketPool, handle: UtpPacketHandle) void {
        const slot = self.slotOf(handle);
        std.debug.assert(slot.refs == 1);
        slot.refs += 1;
    }

    pub fn isShared(self: *const UtpPacketPool, handle: UtpPacketHandle) bool {
        return self.slotOf(handle).refs > 1;
    }

    pub fn free(self: *UtpPacketPool, handle: UtpPacketHandle) void {
        const slot = self.slotOf(handle);
        slot.refs -= 1;
        if (slot.refs != 0) return;
        slot.gen +%= 1;
        slot.next_free = self.free_heads[slot.class] orelse none;
        self.free_heads[slot.class] = handle.slot_index;
        const capacity = self.classCapacity(slot.class);
        self.used_bytes -= capacity;
        if (slot.class == mtu_class) self.mtu_used -= capacity;
    }

    fn slotOf(self: *const UtpPacketPool, handle: UtpPacketHandle) *Slot {
        std.debug.assert(handle.slot_index < self.slots.items.len);
        const slot = &self.slots.items[handle.slot_index];
        std.debug.assert(slot.gen == handle.gen);
        std.debug.assert(slot.refs > 0);
        std.debug.assert(handle.buf.ptr == slot.ptr);
        return slot;
    }

    pub fn stats(self: *const UtpPacketPool) PoolStats {
        return .{
            .mtu_capacity_bytes = self.mtu_capacity,
            .mtu_used_bytes = self.mtu_used,
            .small_capacity_bytes = self.capacity_bytes - self.mtu_capacity,
            .small_used_bytes = self.used_bytes - self.mtu_used,
            .capacity_bytes = self.capacity_bytes,
            .used_bytes = self.used_bytes,
            .peak_bytes = self.peak_bytes,
            .free_bytes = self.capacity_bytes - self.used_bytes,
            .growth_count = self.growth_count,
            .growth_failures = self.growth_failures,
            .allocation_failures = self.allocation_failures,
        };
    }

    const none = std.math.maxInt(usize);
    const Counts = [class_count]usize;

    fn growForClass(self: *UtpPacketPool, class: usize) !void {
        errdefer self.growth_failures += 1;
        const required = self.classCapacity(class);
        const remaining = self.config.max_bytes - self.capacity_bytes;
        if (remaining < required) return error.PacketPoolExhausted;
        const budget = @min(remaining, @max(required, self.config.growth_chunk_bytes), std.math.maxInt(usize));
        if (self.capacity_bytes == 0) {
            // Lazy pools still need room for both data and control packets.
            try self.growMixed(budget, class);
        } else {
            // Refill only the depleted bin. Bound metadata work per refill.
            var counts: Counts = @splat(0);
            counts[class] = @intCast(@min(1024, budget / required));
            try self.addSlab(counts);
        }
        self.growth_count += 1;
    }

    fn growMixed(self: *UtpPacketPool, budget: u64, first: ?usize) !void {
        var counts: Counts = @splat(0);
        var remaining = std.math.cast(usize, budget) orelse return error.OutOfMemory;
        if (first) |class| {
            counts[class] = 1;
            remaining -= self.classCapacity(class);
        }
        const mtu = self.config.mtu_slot_bytes;
        if (mtu == 0) return error.InvalidMtu;
        if (remaining / mtu >= 8) remaining -= countSmall(&counts, remaining / 4);
        counts[mtu_class] += remaining / mtu;
        _ = countSmall(&counts, remaining % mtu);
        try self.addSlab(counts);
    }

    fn countSmall(counts: *Counts, budget: usize) usize {
        const cycle = comptime blk: {
            var sum: usize = 0;
            for (small_bins) |cap| sum += cap;
            break :blk sum;
        };
        for (0..small_bins.len) |i| counts[i] += budget / cycle;
        var left = budget % cycle;
        while (left >= small_bins[0]) {
            for (small_bins, 0..) |cap, i| {
                if (left < cap) break;
                left -= cap;
                counts[i] += 1;
            }
        }
        return budget - left;
    }

    fn addSlab(self: *UtpPacketPool, counts: Counts) !void {
        var bytes: usize = 0;
        var slots: usize = 0;
        for (counts, 0..) |count, class| {
            bytes += count * self.classCapacity(class);
            slots += count;
        }
        if (slots == 0) return;
        std.debug.assert(bytes <= self.config.max_bytes - self.capacity_bytes);
        // Complete every fallible operation before publishing a free slot.
        try self.slabs.ensureUnusedCapacity(self.allocator, 1);
        try self.slots.ensureUnusedCapacity(self.allocator, slots);
        const slab = try self.allocator.alloc(u8, bytes);
        self.slabs.appendAssumeCapacity(slab);
        var offset: usize = 0;
        for (counts, 0..) |count, class| {
            const cap = self.classCapacity(class);
            for (0..count) |_| {
                const index = self.slots.items.len;
                self.slots.appendAssumeCapacity(.{
                    .ptr = slab.ptr + offset,
                    .class = @intCast(class),
                    .next_free = self.free_heads[class] orelse none,
                });
                self.free_heads[class] = index;
                offset += cap;
            }
        }
        self.capacity_bytes += bytes;
        self.mtu_capacity += counts[mtu_class] * self.config.mtu_slot_bytes;
    }

    fn classForLen(self: *const UtpPacketPool, len: usize) ?usize {
        if (len == 0) return 0;
        for (small_bins, 0..) |cap, i| {
            if (len <= cap) return i;
        }
        if (len <= self.config.mtu_slot_bytes) return mtu_class;
        return null;
    }

    fn classCapacity(self: *const UtpPacketPool, class: usize) usize {
        return if (class == mtu_class) self.config.mtu_slot_bytes else small_bins[class];
    }
};

test "packet pool allocates small packets from the smallest fitting bin" {
    var pool = try UtpPacketPool.init(std.testing.allocator, .{
        .initial_bytes = 1024,
        .max_bytes = 1024,
    });
    defer pool.deinit();

    const handle = try pool.alloc(65);
    defer pool.free(handle);

    try std.testing.expectEqual(@as(usize, 128), handle.capacity);
    try std.testing.expectEqual(@as(usize, 65), handle.bytes().len);
}

test "packet pool allocates MTU slots for large datagrams" {
    const mtu_slot_bytes = 1400;
    var pool = try UtpPacketPool.init(std.testing.allocator, .{
        .initial_bytes = mtu_slot_bytes,
        .max_bytes = mtu_slot_bytes,
        .mtu_slot_bytes = mtu_slot_bytes,
    });
    defer pool.deinit();

    const handle = try pool.alloc(mtu_slot_bytes);
    defer pool.free(handle);

    try std.testing.expectEqual(@as(usize, mtu_slot_bytes), handle.capacity);
    try std.testing.expectEqual(@as(usize, mtu_slot_bytes), handle.bytes().len);
}

test "packet pool reuses freed slots" {
    var pool = try UtpPacketPool.init(std.testing.allocator, .{
        .initial_bytes = 512,
        .max_bytes = 512,
    });
    defer pool.deinit();

    const first = try pool.alloc(20);
    const first_ptr = first.bytes().ptr;
    pool.free(first);

    const second = try pool.alloc(20);
    defer pool.free(second);

    try std.testing.expectEqual(first_ptr, second.bytes().ptr);
}

test "packet pool grows in coarse chunks up to the max budget" {
    var pool = try UtpPacketPool.init(std.testing.allocator, .{
        .initial_bytes = 64,
        .max_bytes = 512,
        .growth_chunk_bytes = 128,
    });
    defer pool.deinit();

    const first = try pool.alloc(64);
    defer pool.free(first);
    const second = try pool.alloc(64);
    defer pool.free(second);
    const stats = pool.stats();

    try std.testing.expect(stats.growth_count >= 1);
    try std.testing.expect(stats.capacity_bytes <= 512);
}

test "packet pool reports exhaustion when max budget is consumed" {
    var pool = try UtpPacketPool.init(std.testing.allocator, .{
        .initial_bytes = 64,
        .max_bytes = 64,
    });
    defer pool.deinit();

    const handle = try pool.alloc(64);
    defer pool.free(handle);

    try std.testing.expectError(error.PacketPoolExhausted, pool.alloc(64));
}

test "packet slab growth keeps live handles stable and refills the depleted class" {
    var pool = try UtpPacketPool.init(std.testing.allocator, .{
        .initial_bytes = 1400,
        .max_bytes = 1400 * 6,
        .growth_chunk_bytes = 1400 * 5,
    });
    defer pool.deinit();
    const first = try pool.alloc(1300);
    @memset(first.bytes(), 0xa5);
    var packets: [5]UtpPacketHandle = undefined;
    for (&packets) |*packet| {
        packet.* = try pool.alloc(1400);
        @memset(packet.bytes(), 0);
    }
    try std.testing.expectEqual(2, pool.slabs.items.len);
    try std.testing.expectEqual(1400 * 6, pool.stats().mtu_used_bytes);
    try std.testing.expectError(error.PacketPoolExhausted, pool.alloc(1000));
    for (first.bytes()) |byte| try std.testing.expectEqual(0xa5, byte);
    pool.free(first);
    for (packets) |packet| pool.free(packet);
    try std.testing.expectEqual(0, pool.stats().used_bytes);
    try std.testing.expectEqual(0, pool.stats().mtu_used_bytes);
}

test "packet slab allocation failure publishes no slots" {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 2 });
    var pool = UtpPacketPool.initEmpty(failing.allocator(), .{
        .initial_bytes = 0,
        .max_bytes = 8192,
    });
    defer pool.deinit();
    try std.testing.expectError(error.OutOfMemory, pool.alloc(1000));
    try std.testing.expectEqual(0, pool.slots.items.len);
    try std.testing.expectEqual(0, pool.stats().capacity_bytes);
    try std.testing.expectEqual(1, pool.stats().growth_failures);
}

test "one preallocated packet slab covers all bins" {
    var pool = try UtpPacketPool.init(std.testing.allocator, .{
        .initial_bytes = 8 << 20,
        .max_bytes = 8 << 20,
    });
    defer pool.deinit();
    try std.testing.expectEqual(1, pool.slabs.items.len);
    for ([_]usize{ 64, 128, 256, 512, 1400 }) |size| {
        const packet = try pool.alloc(size);
        defer pool.free(packet);
        try std.testing.expectEqual(size, packet.capacity);
        try std.testing.expectEqual(size, pool.stats().used_bytes);
    }
    try std.testing.expectEqual(0, pool.stats().used_bytes);
    try std.testing.expectEqual(0, pool.stats().small_used_bytes);
}

test "a packet handle does not fit its slot after it was freed" {
    var pool = try UtpPacketPool.init(std.testing.allocator, .{ .initial_bytes = 64, .max_bytes = 64 });
    defer pool.deinit();
    const old = try pool.alloc(64);
    pool.free(old);
    try std.testing.expect(pool.slots.items[old.slot_index].gen != old.gen);
    const new = try pool.alloc(64);
    defer pool.free(new);
    try std.testing.expectEqual(old.slot_index, new.slot_index);
    try std.testing.expect(new.gen != old.gen);
}
