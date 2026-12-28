const std = @import("std");
const posix = @import("posix_compat");
const linux = std.os.linux;

/// A piece cache buffer pool backed by anonymous mmap. When requested, the
/// mapping is hinted with MADV_HUGEPAGE so the kernel can promote it to
/// transparent huge pages without requiring explicit MAP_HUGETLB setup.
pub const HugePageCache = struct {
    const Range = struct {
        offset: usize,
        len: usize,
    };

    const MmapAllocation = struct {
        buffer: []align(std.heap.page_size_min) u8,
        huge_page_hint_enabled: bool,
    };

    allocator: std.mem.Allocator,
    buffer: []align(std.heap.page_size_min) u8,
    capacity: usize,
    used: usize = 0,
    outstanding: usize = 0,
    in_use: usize = 0,
    huge_page_hint_enabled: bool,
    free_ranges: std.ArrayListUnmanaged(Range) = .empty,

    /// Initialize a piece cache buffer pool.
    ///
    /// `capacity` is the desired size in bytes.
    /// The allocator always tries MADV_HUGEPAGE on the mmap-backed region.
    ///
    /// If capacity is 0, no allocation is performed and the cache is a no-op.
    pub fn init(allocator: std.mem.Allocator, capacity: usize) HugePageCache {
        // Also if no whole pages can hold it.
        if (capacity == 0 or capacity > std.math.maxInt(usize) - (std.heap.page_size_min - 1)) {
            return .{
                .allocator = allocator,
                .buffer = &.{},
                .capacity = 0,
                .huge_page_hint_enabled = false,
            };
        }

        const alloc_size = std.mem.alignForward(usize, capacity, std.heap.page_size_min);

        if (mmapWithHugePageHint(alloc_size)) |mapping| {
            return .{
                .allocator = allocator,
                .buffer = mapping.buffer,
                .capacity = alloc_size,
                .huge_page_hint_enabled = mapping.huge_page_hint_enabled,
            };
        }

        if (mmapRegular(alloc_size)) |buf| {
            return .{
                .allocator = allocator,
                .buffer = buf,
                .capacity = alloc_size,
                .huge_page_hint_enabled = false,
            };
        }

        return .{
            .allocator = allocator,
            .buffer = &.{},
            .capacity = 0,
            .huge_page_hint_enabled = false,
        };
    }

    pub fn deinit(self: *HugePageCache) void {
        std.debug.assert(self.outstanding == 0);
        std.debug.assert(self.in_use == 0);
        self.free_ranges.deinit(self.allocator);
        if (self.buffer.len > 0) {
            posix.munmap(self.buffer);
        }
        self.* = undefined;
    }

    /// Allocate a slice from the cache for a piece buffer.
    /// Returns null if the cache is exhausted.
    pub fn alloc(self: *HugePageCache, size: usize) ?[]u8 {
        if (size == 0) return self.buffer[0..0];

        // Returning an isolated range must never need a fallible allocation.
        // Reserve for every outstanding allocation plus the current holes.
        if (size > self.capacity) return null;
        self.free_ranges.ensureUnusedCapacity(self.allocator, self.outstanding + 1) catch return null;
        if (self.allocFromFreeRange(size)) |offset| {
            self.outstanding += 1;
            self.in_use += size;
            return self.buffer[offset..][0..size];
        }

        if (size > self.capacity - self.used) return null;
        self.outstanding += 1;
        self.in_use += size;
        const start = self.used;
        self.used += size;
        return self.buffer[start..][0..size];
    }

    /// Return a previously allocated slice to the cache.
    pub fn free(self: *HugePageCache, buf: []u8) void {
        if (buf.len == 0) return;

        const base = @intFromPtr(self.buffer.ptr);
        const start = @intFromPtr(buf.ptr);
        const end = start + buf.len;
        std.debug.assert(start >= base);
        std.debug.assert(end <= base + self.used);
        std.debug.assert(self.outstanding > 0);

        self.outstanding -= 1;
        self.in_use -= buf.len;
        const offset = start - base;
        const range_end = offset + buf.len;
        const holes = self.free_ranges.items;

        if (range_end == self.used) {
            std.debug.assert(holes.len == 0 or holes[holes.len - 1].offset + holes[holes.len - 1].len <= offset);
            self.used = offset;
            self.collapseTail();
            return;
        }

        var insert_index: usize = 0;
        while (insert_index < self.free_ranges.items.len and self.free_ranges.items[insert_index].offset < offset) {
            insert_index += 1;
        }
        std.debug.assert(insert_index == 0 or holes[insert_index - 1].offset + holes[insert_index - 1].len <= offset);
        std.debug.assert(insert_index == holes.len or range_end <= holes[insert_index].offset);

        const merge_prev = insert_index > 0 and self.free_ranges.items[insert_index - 1].offset + self.free_ranges.items[insert_index - 1].len == offset;
        const merge_next = insert_index < self.free_ranges.items.len and range_end == self.free_ranges.items[insert_index].offset;

        if (merge_prev and merge_next) {
            self.free_ranges.items[insert_index - 1].len += buf.len + self.free_ranges.items[insert_index].len;
            _ = self.free_ranges.orderedRemove(insert_index);
        } else if (merge_prev) {
            self.free_ranges.items[insert_index - 1].len += buf.len;
        } else if (merge_next) {
            self.free_ranges.items[insert_index].offset = offset;
            self.free_ranges.items[insert_index].len += buf.len;
        } else {
            self.free_ranges.insertAssumeCapacity(insert_index, .{
                .offset = offset,
                .len = buf.len,
            });
        }

        self.collapseTail();
    }

    /// Reset the cache, allowing all space to be reused.
    /// Does not actually free memory -- just resets the bump pointer.
    /// Every slice must be back.
    pub fn reset(self: *HugePageCache) void {
        std.debug.assert(self.outstanding == 0);
        std.debug.assert(self.in_use == 0);
        self.used = 0;
        self.free_ranges.clearRetainingCapacity();
    }

    /// Return the amount of free space, with the holes between slices.
    pub fn available(self: *const HugePageCache) usize {
        return self.capacity - self.in_use;
    }

    /// Check if the cache was successfully allocated.
    pub fn isAllocated(self: *const HugePageCache) bool {
        return self.capacity > 0;
    }

    // ── Internal ─────────────────────────────────────────────

    fn allocFromFreeRange(self: *HugePageCache, size: usize) ?usize {
        for (self.free_ranges.items, 0..) |*range, idx| {
            if (range.len < size) continue;

            const offset = range.offset;
            if (range.len == size) {
                _ = self.free_ranges.orderedRemove(idx);
            } else {
                range.offset += size;
                range.len -= size;
            }
            return offset;
        }
        return null;
    }

    fn collapseTail(self: *HugePageCache) void {
        while (self.free_ranges.items.len > 0) {
            const last_index = self.free_ranges.items.len - 1;
            const last = self.free_ranges.items[last_index];
            if (last.offset + last.len != self.used) break;
            self.used = last.offset;
            self.free_ranges.items.len = last_index;
        }
    }

    fn mmapWithHugePageHint(size: usize) ?MmapAllocation {
        const buf = mmapRegular(size) orelse return null;
        const hint_enabled = if (posix.madvise(buf.ptr, buf.len, linux.MADV.HUGEPAGE)) |_| true else |_| false;
        return .{
            .buffer = buf,
            .huge_page_hint_enabled = hint_enabled,
        };
    }

    fn mmapRegular(size: usize) ?[]align(std.heap.page_size_min) u8 {
        const flags: posix.MAP = .{
            .TYPE = .PRIVATE,
            .ANONYMOUS = true,
        };
        return doMmap(size, flags);
    }

    fn doMmap(size: usize, flags: posix.MAP) ?[]align(std.heap.page_size_min) u8 {
        const result = posix.mmap(
            null,
            size,
            .{ .READ = true, .WRITE = true },
            flags,
            -1,
            0,
        );
        if (result) |buf| {
            return buf;
        } else |_| {
            return null;
        }
    }
};

// ── Tests ────────────────────────────────────────────────

test "huge page cache init with zero capacity is no-op" {
    var cache = HugePageCache.init(std.testing.allocator, 0);
    try std.testing.expect(!cache.isAllocated());
    try std.testing.expectEqual(@as(usize, 0), cache.capacity);
    // deinit on zero-capacity is safe
    cache.deinit();
}

test "huge page cache of more bytes than there are addresses is empty" {
    var cache = HugePageCache.init(std.testing.allocator, std.math.maxInt(usize));
    defer cache.deinit();
    try std.testing.expect(!cache.isAllocated());
    try std.testing.expect(cache.alloc(1) == null);
}

test "huge page cache fallback to regular mmap" {
    var cache = HugePageCache.init(std.testing.allocator, 64 * 1024);
    if (!cache.isAllocated()) return; // mmap failed (shouldn't happen)
    defer cache.deinit();

    try std.testing.expect(cache.capacity >= 64 * 1024);
}

test "huge page cache alloc and reset" {
    var cache = HugePageCache.init(std.testing.allocator, 4096);
    if (!cache.isAllocated()) return;
    defer cache.deinit();

    const buf1 = cache.alloc(1024);
    try std.testing.expect(buf1 != null);
    try std.testing.expectEqual(@as(usize, 1024), buf1.?.len);

    const buf2 = cache.alloc(1024);
    try std.testing.expect(buf2 != null);

    // Verify disjoint
    try std.testing.expect(buf1.?.ptr != buf2.?.ptr);

    cache.free(buf1.?);
    // The hole counts too, although the next slice may not fit in it.
    try std.testing.expectEqual(cache.capacity - 1024, cache.available());
    cache.free(buf2.?);
    cache.reset();
    try std.testing.expectEqual(cache.capacity, cache.available());
}

test "huge page cache exhaustion returns null" {
    var cache = HugePageCache.init(std.testing.allocator, 4096);
    if (!cache.isAllocated()) return;
    defer cache.deinit();

    const whole = cache.alloc(cache.capacity).?;
    defer cache.free(whole);
    const buf = cache.alloc(1);
    try std.testing.expect(buf == null);
}

test "huge page cache with huge page hint flag" {
    var cache = HugePageCache.init(std.testing.allocator, 4 * 1024 * 1024);
    if (!cache.isAllocated()) return;
    defer cache.deinit();

    try std.testing.expect(cache.capacity >= 4 * 1024 * 1024);

    const buf = cache.alloc(16384);
    try std.testing.expect(buf != null);
    cache.free(buf.?);
}

test "huge page cache reuses freed ranges" {
    var cache = HugePageCache.init(std.testing.allocator, 4096);
    if (!cache.isAllocated()) return;
    defer cache.deinit();

    const first = cache.alloc(1024).?;
    const second = cache.alloc(1024).?;
    cache.free(first);
    const reused = cache.alloc(1024).?;

    try std.testing.expectEqual(@intFromPtr(first.ptr), @intFromPtr(reused.ptr));
    try std.testing.expectEqual(@as(usize, 2048), cache.used);

    cache.free(second);
    cache.free(reused);
    try std.testing.expectEqual(@as(usize, 0), cache.used);
}

test "huge page cache merges adjacent freed ranges" {
    var cache = HugePageCache.init(std.testing.allocator, 4096);
    if (!cache.isAllocated()) return;
    defer cache.deinit();

    const first = cache.alloc(1024).?;
    const second = cache.alloc(1024).?;
    const third = cache.alloc(1024).?;

    cache.free(second);
    cache.free(first);

    const merged = cache.alloc(2048).?;
    try std.testing.expectEqual(@intFromPtr(first.ptr), @intFromPtr(merged.ptr));

    cache.free(third);
    cache.free(merged);
    try std.testing.expectEqual(@as(usize, 0), cache.used);
}

test "huge page cache returns fragmented space without allocating" {
    var fail = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var cache = HugePageCache.init(fail.allocator(), 64 * 1024);
    defer cache.deinit();
    var buffers: [32][]u8 = undefined;
    for (&buffers) |*buf| buf.* = cache.alloc(1024).?;
    fail.fail_index = fail.alloc_index;
    fail.resize_fail_index = fail.resize_index;
    for (0..16) |i| cache.free(buffers[2 * i]);
    for (0..16) |i| cache.free(buffers[2 * i + 1]);
    try std.testing.expectEqual(0, cache.used);
    try std.testing.expectEqual(0, cache.outstanding);
    try std.testing.expect(!fail.has_induced_failure);
}
