const std = @import("std");
const posix = @import("posix_compat");
const HugePageCache = @import("../storage/huge_page_cache.zig").HugePageCache;

pub const PieceBuffer = struct {
    buf: []u8,
    /// Absolute piece offset of `buf[0]` (0 for a whole-piece buffer).
    piece_base: u32 = 0,
    storage: []u8 = &.{},
    from_pool: bool = false,
    ref_count: u32 = 1,
    next_free: ?*PieceBuffer = null,

    /// Return the bytes starting at absolute piece offset `offset` for `len`
    /// bytes, or null when this buffer does not cover that range.
    pub fn sliceFor(self: *const PieceBuffer, offset: u32, len: u32) ?[]const u8 {
        if (offset < self.piece_base) return null;
        const rel: usize = @intCast(offset - self.piece_base);
        const end = std.math.add(usize, rel, @intCast(len)) catch return null;
        if (end > self.buf.len) return null;
        return self.buf[rel..end];
    }
};

pub const PieceBufferPool = struct {
    pub const retained_heap_limit: usize = 64 * 1024 * 1024;
    const max_buffers_per_class: u16 = 8;
    const class_sizes = [_]usize{
        16 * 1024,
        64 * 1024,
        256 * 1024,
        512 * 1024,
        1024 * 1024,
        2 * 1024 * 1024,
        4 * 1024 * 1024,
        8 * 1024 * 1024,
    };

    const RetainedClass = struct {
        head: ?*PieceBuffer = null,
        count: u16 = 0,
    };

    // A vectored send may keep a buffer live after the disk read finishes.
    live_bytes: usize = 0,
    peak_bytes: usize = 0,
    mapped_bytes: usize = 0,
    map_misses: u64 = 0,
    heap_allocations: u64 = 0,
    deferrals: u64 = 0,
    live_limit: usize = 128 << 20,
    retained_heap_bytes: usize = 0,
    retained_heap: std.AutoHashMapUnmanaged(usize, RetainedClass) = .empty,
    free_wrappers: ?*PieceBuffer = null,

    pub fn acquire(
        self: *PieceBufferPool,
        allocator: std.mem.Allocator,
        huge_page_cache: ?*HugePageCache,
        size: usize,
    ) !*PieceBuffer {
        const storage_size = preferredStorageSize(size);
        // Count only successful acquisitions, including reused buffers.
        const buffer = try self.take(allocator, huge_page_cache, size, storage_size);
        self.live_bytes += storage_size;
        self.peak_bytes = @max(self.peak_bytes, self.live_bytes);
        if (buffer.from_pool) self.mapped_bytes += storage_size;
        return buffer;
    }

    fn take(self: *PieceBufferPool, allocator: std.mem.Allocator, huge_page_cache: ?*HugePageCache, size: usize, storage_size: usize) !*PieceBuffer {
        if (huge_page_cache) |hpc| {
            if (hpc.alloc(storage_size)) |storage| {
                errdefer hpc.free(storage);
                const piece_buffer = try self.acquireWrapper(allocator);
                piece_buffer.* = .{
                    .buf = storage[0..size],
                    .storage = storage,
                    .from_pool = true,
                };
                return piece_buffer;
            }
            self.map_misses +|= 1;
        }

        if (self.acquireRetained(storage_size)) |piece_buffer| {
            piece_buffer.* = .{
                .buf = piece_buffer.storage[0..size],
                .storage = piece_buffer.storage,
                .from_pool = false,
            };
            return piece_buffer;
        }

        const storage = try allocator.alloc(u8, storage_size);
        self.heap_allocations +|= 1;
        errdefer allocator.free(storage);

        const piece_buffer = try self.acquireWrapper(allocator);
        piece_buffer.* = .{
            .buf = storage[0..size],
            .storage = storage,
            .from_pool = false,
        };
        return piece_buffer;
    }

    pub fn release(
        self: *PieceBufferPool,
        allocator: std.mem.Allocator,
        huge_page_cache: ?*HugePageCache,
        piece_buffer: *PieceBuffer,
    ) void {
        self.live_bytes -= piece_buffer.storage.len;
        if (piece_buffer.from_pool) {
            self.mapped_bytes -= piece_buffer.storage.len;
            if (huge_page_cache) |hpc| hpc.free(piece_buffer.storage);
            self.recycleWrapper(piece_buffer);
            return;
        }

        if (self.retainHeapBuffer(allocator, piece_buffer)) return;

        allocator.free(piece_buffer.storage);
        self.recycleWrapper(piece_buffer);
    }

    pub fn deinit(self: *PieceBufferPool, allocator: std.mem.Allocator) void {
        var retained_it = self.retained_heap.iterator();
        while (retained_it.next()) |entry| {
            var head = entry.value_ptr.head;
            while (head) |piece_buffer| {
                const next = piece_buffer.next_free;
                allocator.free(piece_buffer.storage);
                allocator.destroy(piece_buffer);
                head = next;
            }
        }
        self.retained_heap.deinit(allocator);

        var wrappers = self.free_wrappers;
        while (wrappers) |piece_buffer| {
            wrappers = piece_buffer.next_free;
            allocator.destroy(piece_buffer);
        }
        self.* = .{};
    }

    fn acquireWrapper(self: *PieceBufferPool, allocator: std.mem.Allocator) !*PieceBuffer {
        if (self.free_wrappers) |piece_buffer| {
            self.free_wrappers = piece_buffer.next_free;
            piece_buffer.next_free = null;
            return piece_buffer;
        }
        return allocator.create(PieceBuffer);
    }

    fn recycleWrapper(self: *PieceBufferPool, piece_buffer: *PieceBuffer) void {
        piece_buffer.next_free = self.free_wrappers;
        self.free_wrappers = piece_buffer;
    }

    fn acquireRetained(self: *PieceBufferPool, storage_size: usize) ?*PieceBuffer {
        const retained = self.retained_heap.getPtr(storage_size) orelse return null;
        const piece_buffer = retained.head orelse return null;
        retained.head = piece_buffer.next_free;
        piece_buffer.next_free = null;
        retained.count -= 1;
        self.retained_heap_bytes -= piece_buffer.storage.len;
        return piece_buffer;
    }

    fn retainHeapBuffer(self: *PieceBufferPool, allocator: std.mem.Allocator, piece_buffer: *PieceBuffer) bool {
        const storage = piece_buffer.storage;
        if (self.retained_heap_bytes + storage.len > retained_heap_limit) return false;

        const gop = self.retained_heap.getOrPut(allocator, storage.len) catch return false;
        if (!gop.found_existing) {
            gop.value_ptr.* = .{};
        }
        if (gop.value_ptr.count >= max_buffers_per_class) return false;

        piece_buffer.buf = storage;
        piece_buffer.next_free = gop.value_ptr.head;
        gop.value_ptr.head = piece_buffer;
        gop.value_ptr.count += 1;
        self.retained_heap_bytes += storage.len;
        return true;
    }

    pub fn preferredStorageSize(size: usize) usize {
        for (class_sizes) |class_size| {
            if (size <= class_size) return class_size;
        }
        return size;
    }
};

/// A seeder receives handshakes and bitfields without necessarily ever
/// receiving a PIECE. Keep those messages separate from block buffers.
pub const MessageBufferPool = struct {
    const Pool = @import("completion_pool.zig").Pool;
    const BatchPool = @import("completion_pool.zig").SizedPool;
    const control_capacity = 512;
    pub const capacity = 4 + 1 + 8 + 16 * 1024;

    controls: Pool([control_capacity]u8) = .{},
    blocks: Pool([capacity]u8) = .{},

    // Encrypted TCP batches need writable storage until the final send.
    // Four spares per class retain at most 320 KiB plus framing per loop.
    pairs: BatchPool([capacity * 2]u8, 4) = .{},
    triples: BatchPool([capacity * 3]u8, 4) = .{},

    /// Where a buffer goes back to. `exact` has memory of its own.
    pub const Class = enum { control, block, pair, triple, exact };

    /// `buf` may lose bytes at its end, unless its class is `exact`.
    pub const Buffer = struct { buf: []u8, class: Class };

    pub fn acquire(self: *MessageBufferPool, allocator: std.mem.Allocator, len: usize) !Buffer {
        const class = classOf(len);
        return .{ .class = class, .buf = switch (class) {
            .control => (try self.controls.acquire(allocator))[0..len],
            .block => (try self.blocks.acquire(allocator))[0..len],
            .pair => try self.pairs.acquire(allocator),
            .triple => try self.triples.acquire(allocator),
            .exact => try allocator.alloc(u8, len),
        } };
    }

    pub fn release(self: *MessageBufferPool, allocator: std.mem.Allocator, buffer: Buffer) void {
        const ptr = buffer.buf.ptr;
        switch (buffer.class) {
            .control => self.controls.release(allocator, ptr[0..control_capacity]),
            .block => self.blocks.release(allocator, ptr[0..capacity]),
            .pair => self.pairs.release(allocator, ptr[0 .. capacity * 2]),
            .triple => self.triples.release(allocator, ptr[0 .. capacity * 3]),
            .exact => allocator.free(buffer.buf),
        }
    }

    fn classOf(len: usize) Class {
        if (len <= control_capacity) return .control;
        if (len <= capacity) return .block;
        if (len == capacity * 2) return .pair;
        if (len == capacity * 3) return .triple;
        return .exact;
    }

    pub fn deinit(self: *MessageBufferPool, allocator: std.mem.Allocator) void {
        self.controls.deinit(allocator);
        self.blocks.deinit(allocator);
        self.pairs.deinit(allocator);
        self.triples.deinit(allocator);
    }
};

test "encrypted batches reuse exact sizes only after release" {
    var counter = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    const a = counter.allocator();
    var pool: MessageBufferPool = .{};
    defer pool.deinit(a);
    for ([_]usize{ 2, 3 }) |blocks| {
        const len = MessageBufferPool.capacity * blocks;
        const first = try pool.acquire(a, len);
        defer pool.release(a, first);
        const second = try pool.acquire(a, len);
        try std.testing.expect(first.buf.ptr != second.buf.ptr);
        pool.release(a, second);
        const before = counter.allocated_bytes;
        const reused = try pool.acquire(a, len);
        defer pool.release(a, reused);
        try std.testing.expectEqual(before, counter.allocated_bytes);
        try std.testing.expectEqual(len, reused.buf.len);
        try std.testing.expectEqual(second.buf.ptr, reused.buf.ptr);
    }
}

test "message buffers reuse within each class and allocate oversized messages exactly" {
    var counter = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    const a = counter.allocator();
    var pool: MessageBufferPool = .{};
    defer pool.deinit(a);
    const small = MessageBufferPool.control_capacity;
    const large = MessageBufferPool.capacity;
    const first = try pool.acquire(a, 100);
    pool.release(a, first);
    try std.testing.expectEqual(small, counter.allocated_bytes);
    const block = try pool.acquire(a, small + 1);
    pool.release(a, block);
    try std.testing.expectEqual(small + large, counter.allocated_bytes);

    const second = try pool.acquire(a, small);
    defer pool.release(a, second);
    const piece = try pool.acquire(a, large);
    defer pool.release(a, piece);
    try std.testing.expectEqual(first.buf.ptr, second.buf.ptr);
    try std.testing.expectEqual(block.buf.ptr, piece.buf.ptr);
    try std.testing.expectEqual(large, piece.buf.len);
    const long = try pool.acquire(a, large + 1);
    pool.release(a, long);
    try std.testing.expectEqual(large + 1, counter.freed_bytes);
}

test "a shortened message buffer goes back to its own class" {
    const a = std.testing.allocator;
    var pool: MessageBufferPool = .{};
    defer pool.deinit(a);
    for ([_]usize{ MessageBufferPool.capacity, MessageBufferPool.capacity * 2 }) |len| {
        var buffer = try pool.acquire(a, len);
        const ptr = buffer.buf.ptr;
        buffer.buf = buffer.buf[0..100];
        pool.release(a, buffer);
        const reused = try pool.acquire(a, len);
        defer pool.release(a, reused);
        try std.testing.expectEqual(ptr, reused.buf.ptr);
    }
    try std.testing.expectEqual(0, pool.controls.count);
}

pub const VectoredSendState = struct {
    backing: []align(vectored_send_backing_align) u8,
    backing_capacity: usize = 0,
    pool_class: u8 = std.math.maxInt(u8),
    next_free: ?*VectoredSendState = null,
    headers: [][13]u8,
    iovecs: []posix.iovec_const,
    msg: posix.msghdr_const,
    piece_buffers: []*PieceBuffer,
    iov_index: usize = 0,

    pub fn advance(self: *VectoredSendState, bytes_sent: usize) bool {
        var remaining = bytes_sent;
        // Goes past empty parts at the end too. A send of only those returns 0,
        // which counts as a closed connection.
        while (self.iov_index < self.iovecs.len and (remaining > 0 or self.iovecs[self.iov_index].len == 0)) {
            const iov = &self.iovecs[self.iov_index];
            if (remaining < iov.len) {
                iov.base += remaining;
                iov.len -= remaining;
                remaining = 0;
                break;
            }
            remaining -= iov.len;
            self.iov_index += 1;
        }

        self.msg.iov = self.iovecs.ptr + self.iov_index;
        self.msg.iovlen = @intCast(self.iovecs.len - self.iov_index);
        return self.iov_index < self.iovecs.len;
    }
};

pub const vectored_send_backing_align = @max(
    @alignOf(usize),
    @max(@alignOf(posix.msghdr_const), @max(@alignOf(posix.iovec_const), @alignOf(*PieceBuffer))),
);
comptime {
    std.debug.assert(vectored_send_backing_align >= @alignOf(VectoredSendState));
}

/// The kernel refuses more parts in one send, and each block has two.
pub const max_send_blocks = std.posix.IOV_MAX / 2;

pub const VectoredSendLayout = struct {
    total_bytes: usize,
    headers_offset: usize,
    iovecs_offset: usize,
    refs_offset: usize,
};

pub const VectoredSendPool = struct {
    const retained_limit: usize = 256 * 1024;
    const max_blocks_per_class: u16 = 16;
    const invalid_class: u8 = std.math.maxInt(u8);
    const class_capacities = [_]usize{ 1, 2, 4, 8, 16, 32, 64 };

    const RetainedClass = struct {
        head: ?*VectoredSendState = null,
        count: u16 = 0,
    };

    retained_bytes: usize = 0,
    classes: [class_capacities.len]RetainedClass = @as([class_capacities.len]RetainedClass, @splat(.{})),

    pub fn acquire(self: *VectoredSendPool, allocator: std.mem.Allocator, batch_len: usize) !*VectoredSendState {
        const selection = selectClass(batch_len);
        const layout = vectoredSendLayout(selection.capacity);

        if (selection.class_index) |class_index| {
            const retained = &self.classes[class_index];
            if (retained.head) |state| {
                retained.head = state.next_free;
                retained.count -= 1;
                self.retained_bytes -= state.backing.len;
                state.backing_capacity = selection.capacity;
                state.pool_class = @intCast(class_index);
                state.next_free = null;
                return state;
            }
        }

        const backing = try allocator.alignedAlloc(u8, std.mem.Alignment.fromByteUnits(vectored_send_backing_align), layout.total_bytes);
        const state: *VectoredSendState = @ptrCast(@alignCast(backing.ptr));
        state.backing = backing;
        state.backing_capacity = selection.capacity;
        state.pool_class = if (selection.class_index) |class_index| @intCast(class_index) else invalid_class;
        state.next_free = null;
        return state;
    }

    pub fn release(self: *VectoredSendPool, allocator: std.mem.Allocator, state: *VectoredSendState) void {
        if (state.pool_class == invalid_class) {
            allocator.free(state.backing);
            return;
        }

        const class_index: usize = state.pool_class;
        const retained = &self.classes[class_index];
        if (retained.count >= max_blocks_per_class or self.retained_bytes + state.backing.len > retained_limit) {
            allocator.free(state.backing);
            return;
        }

        state.next_free = retained.head;
        retained.head = state;
        retained.count += 1;
        self.retained_bytes += state.backing.len;
    }

    pub fn deinit(self: *VectoredSendPool, allocator: std.mem.Allocator) void {
        for (&self.classes) |*retained| {
            var head = retained.head;
            while (head) |state| {
                const next = state.next_free;
                allocator.free(state.backing);
                head = next;
            }
            retained.* = .{};
        }
        self.* = .{};
    }

    fn selectClass(batch_len: usize) struct { capacity: usize, class_index: ?usize } {
        for (class_capacities, 0..) |capacity, idx| {
            if (batch_len <= capacity) return .{ .capacity = capacity, .class_index = idx };
        }
        return .{ .capacity = batch_len, .class_index = null };
    }
};

pub fn vectoredSendLayout(block_capacity: usize) VectoredSendLayout {
    std.debug.assert(block_capacity <= max_send_blocks);
    const state_bytes = @sizeOf(VectoredSendState);
    const headers_bytes = @sizeOf([13]u8) * block_capacity;
    const iovecs_bytes = @sizeOf(posix.iovec_const) * block_capacity * 2;
    const refs_bytes = @sizeOf(*PieceBuffer) * block_capacity;

    var total_bytes: usize = 0;
    const state_offset = std.mem.alignForward(usize, total_bytes, @alignOf(VectoredSendState));
    total_bytes = state_offset + state_bytes;
    const headers_offset = std.mem.alignForward(usize, total_bytes, @alignOf([13]u8));
    total_bytes = headers_offset + headers_bytes;
    const iovecs_offset = std.mem.alignForward(usize, total_bytes, @alignOf(posix.iovec_const));
    total_bytes = iovecs_offset + iovecs_bytes;
    const refs_offset = std.mem.alignForward(usize, total_bytes, @alignOf(*PieceBuffer));
    total_bytes = refs_offset + refs_bytes;

    return .{
        .total_bytes = total_bytes,
        .headers_offset = headers_offset,
        .iovecs_offset = iovecs_offset,
        .refs_offset = refs_offset,
    };
}

pub const PendingSend = struct {
    pub const invalid_active_index: u32 = std.math.maxInt(u32);

    sent: usize = 0,
    slot: u16 = 0,
    /// Unique ID for matching CQEs to the correct PendingSend when
    /// multiple sends are in-flight for the same slot. Also used to
    /// disambiguate after slot reuse — a stale CQE for an old PendingSend
    /// whose slot has been re-allocated will not find a matching
    /// (slot, send_id) pair in the active list.
    /// `send_id == 0` is a sentinel meaning "this pool slot is free".
    send_id: u32 = 0,
    /// Intrusive per-peer FIFO links. Pool slots never move, so these
    /// pointers stay valid for the lifetime of a send. `abandoned` sends
    /// are detached from the peer FIFO but remain in `EventLoop.pending_sends`.
    next_for_peer: ?*PendingSend = null,
    prev_for_peer: ?*PendingSend = null,
    /// Index in `EventLoop.pending_sends` for O(1) swap-remove, or
    /// `invalid_active_index` when not in the list.
    active_index: u32 = invalid_active_index,
    storage: union(enum) {
        /// Pool-free sentinel. Active PendingSends have either `owned`
        /// or `vectored`; `free` is only set by `PendingSendPool.release`.
        /// The `next_free` u32 forms the free-list (`PendingSendPool.free_head`
        /// chases this through inactive slots).
        free: u32,
        owned: struct {
            buf: []u8,
            small_slot: ?u16 = null,
            /// Of a buffer from `message_buffers`.
            message_class: ?MessageBufferPool.Class = null,
        },
        vectored: *VectoredSendState,
    } = .{ .free = 0 },
    /// The kernel has `completion` and reads the buffer. Otherwise this send
    /// waits for an earlier one on the same connection.
    in_flight: bool = false,
    /// The peer was removed while this was in flight. `slot` may belong to
    /// another peer by now. The callback frees the send, because the kernel
    /// may read the buffer until then.
    abandoned: bool = false,
    /// Caller-owned completion driving the in-flight send for this
    /// PendingSend. The PendingSend's address is the kernel's user_data,
    /// so it must be stable for the lifetime of the send. Achieved via
    /// `PendingSendPool` allocating a fixed-size backing array at init
    /// — pool slot addresses never move.
    completion: @import("io_interface.zig").Completion = .{},
};

/// Fixed-size pool of `PendingSend` slots with a free-list head.
/// Pre-allocated once at EventLoop init; per-send claim/release is
/// O(1) and zero-alloc on the hot path. The kernel sees stable
/// `Completion*` addresses because pool slots never move.
///
/// Sized to `max_connections * max_in_flight_per_peer` at init —
/// generous enough to absorb the worst-case pipeline-refill +
/// keepalive + piece-response burst across all peers without
/// exhausting the pool. If the pool *does* exhaust, callers fall
/// back to `error.OutOfMemory` and the daemon drops the send (peer
/// will be retried on the next refill cycle).
pub const PendingSendPool = struct {
    storage: []PendingSend,
    free_head: ?u32, // index into storage; null if none released yet
    /// First slot that has never been claimed. Slots are initialized only when
    /// claimed, so an idle daemon does not touch this whole pool.
    fresh: usize = 0,
    in_use: u32 = 0,
    peak: u32 = 0,
    exhausted: u64 = 0,

    /// Sentinel for "no next free" (used at the tail of the free list).
    const free_tail: u32 = std.math.maxInt(u32);

    pub fn init(allocator: std.mem.Allocator, capacity: u32) !PendingSendPool {
        const slots = try allocator.alloc(PendingSend, capacity);
        return .{
            .storage = slots,
            .free_head = null,
        };
    }

    pub fn deinit(self: *PendingSendPool, allocator: std.mem.Allocator) void {
        allocator.free(self.storage);
        self.* = undefined;
    }

    pub fn claim(self: *PendingSendPool) ?*PendingSend {
        const head: u32 = if (self.free_head) |h| blk: {
            const released = &self.storage[h];
            const next = switch (released.storage) {
                .free => |n| n,
                else => unreachable, // slot in free-list head must be free
            };
            self.free_head = if (next == free_tail) null else next;
            break :blk h;
        } else if (self.fresh < self.storage.len) blk: {
            const index: u32 = @intCast(self.fresh);
            self.fresh += 1;
            break :blk index;
        } else {
            self.exhausted +|= 1;
            return null;
        };
        self.in_use += 1;
        self.peak = @max(self.peak, self.in_use);
        // Caller will overwrite `storage` to its active variant and reset
        // `sent` / `slot` / `send_id` / `completion`.
        return &self.storage[head];
    }

    pub fn release(self: *PendingSendPool, ps: *PendingSend) void {
        const base = @intFromPtr(self.storage.ptr);
        const offset = @intFromPtr(ps) - base;
        std.debug.assert(offset % @sizeOf(PendingSend) == 0);
        const idx: u32 = @intCast(offset / @sizeOf(PendingSend));
        std.debug.assert(idx < self.fresh);
        std.debug.assert(ps.storage != .free);
        std.debug.assert(!ps.in_flight);
        const next: u32 = if (self.free_head) |h| h else free_tail;
        ps.* = .{ .storage = .{ .free = next } };
        self.free_head = idx;
        std.debug.assert(self.in_use > 0);
        self.in_use -= 1;
    }
};

fn claimForTest(pool: *PendingSendPool) !*PendingSend {
    const ps = pool.claim() orelse return error.PoolExhausted;
    ps.* = .{ .storage = .{ .owned = .{ .buf = &.{} } } };
    return ps;
}

test "PendingSendPool claims and releases slots in LIFO order" {
    var pool = try PendingSendPool.init(std.testing.allocator, 4);
    defer pool.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(u32, 0), pool.in_use);
    const a = try claimForTest(&pool);
    const b = try claimForTest(&pool);
    const c = try claimForTest(&pool);
    try std.testing.expectEqual(@as(u32, 3), pool.in_use);

    // LIFO: release c then claim should return c again.
    pool.release(c);
    try std.testing.expectEqual(@as(u32, 2), pool.in_use);
    const c2 = try claimForTest(&pool);
    try std.testing.expectEqual(c, c2);

    pool.release(a);
    pool.release(b);
    pool.release(c2);
    try std.testing.expectEqual(@as(u32, 0), pool.in_use);
}

test "PendingSendPool returns null when exhausted" {
    var pool = try PendingSendPool.init(std.testing.allocator, 2);
    defer pool.deinit(std.testing.allocator);

    const a = try claimForTest(&pool);
    const b = try claimForTest(&pool);
    try std.testing.expectEqual(@as(?*PendingSend, null), pool.claim());
    pool.release(a);
    pool.release(b);
    try std.testing.expectEqual(2, pool.peak);
    try std.testing.expectEqual(1, pool.exhausted);
}

test "PendingSendPool fresh cursor advances and release reuses slots LIFO" {
    var pool = try PendingSendPool.init(std.testing.allocator, 3);
    defer pool.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 0), pool.fresh);
    const a = try claimForTest(&pool);
    try std.testing.expectEqual(@as(usize, 1), pool.fresh);
    const b = try claimForTest(&pool);
    try std.testing.expectEqual(@as(usize, 2), pool.fresh);
    const c = try claimForTest(&pool);
    try std.testing.expectEqual(@as(usize, 3), pool.fresh);
    try std.testing.expect(a != b and b != c and a != c);
    try std.testing.expectEqual(@as(?*PendingSend, null), pool.claim());

    // Released slots come back before the cursor would run out.
    pool.release(b);
    try std.testing.expectEqual(b, try claimForTest(&pool));
    pool.release(c);
    try std.testing.expectEqual(c, try claimForTest(&pool));
    try std.testing.expectEqual(@as(?*PendingSend, null), pool.claim());
    try std.testing.expectEqual(@as(usize, 3), pool.fresh);

    pool.release(a);
    pool.release(b);
    pool.release(c);
    try std.testing.expectEqual(@as(u32, 0), pool.in_use);
}

pub const SmallSendPool = struct {
    storage: []u8,
    free: []u64,
    slot_count: usize,
    in_use: u32 = 0,
    peak: u32 = 0,
    exhausted: u64 = 0,
    /// A release may reopen a word before the current one.
    first: usize = 0,

    pub fn init(allocator: std.mem.Allocator, slot_count: usize, slot_capacity: usize) !SmallSendPool {
        std.debug.assert(slot_count <= 1 << 16);
        const total = try allocator.alloc(u8, slot_count * slot_capacity);
        errdefer allocator.free(total);

        const free = try allocator.alloc(u64, (slot_count + 63) / 64);
        @memset(free, std.math.maxInt(u64));
        const tail: u6 = @truncate(slot_count);
        if (tail != 0) free[free.len - 1] = (@as(u64, 1) << tail) - 1;
        return .{ .storage = total, .free = free, .slot_count = slot_count };
    }

    pub fn deinit(self: *SmallSendPool, allocator: std.mem.Allocator) void {
        allocator.free(self.storage);
        allocator.free(self.free);
        self.* = undefined;
    }

    pub fn alloc(self: *SmallSendPool, bytes: []const u8, slot_capacity: usize) ?struct { slot: u16, buf: []u8 } {
        if (bytes.len > slot_capacity) return null;
        while (self.first < self.free.len) : (self.first += 1) {
            const word = self.free[self.first];
            if (word == 0) continue;
            const idx = self.first * 64 + @ctz(word);
            self.free[self.first] = word & (word - 1);
            self.in_use += 1;
            self.peak = @max(self.peak, self.in_use);
            const start = idx * slot_capacity;
            const slot_buf = self.storage[start .. start + bytes.len];
            @memcpy(slot_buf, bytes);
            return .{ .slot = @intCast(idx), .buf = slot_buf };
        }
        self.exhausted +|= 1;
        return null;
    }

    pub fn release(self: *SmallSendPool, slot: u16) void {
        std.debug.assert(slot < self.slot_count);
        const index = slot / 64;
        const bit = @as(u64, 1) << @as(u6, @truncate(slot));
        std.debug.assert(self.free[index] & bit == 0);
        self.in_use -= 1;
        self.free[index] |= bit;
        self.first = @min(self.first, index);
    }
};

test "small send slots handle tail bits, exhaustion and early holes" {
    const a = std.testing.allocator;
    for ([_]usize{ 0, 1, 63, 64, 65, 128, 129 }) |n| {
        var pool = try SmallSendPool.init(a, n, 3);
        defer pool.deinit(a);
        try std.testing.expect(pool.alloc("long", 3) == null);
        for (0..n) |i| try std.testing.expectEqual(i, pool.alloc("abc", 3).?.slot);
        try std.testing.expect(pool.alloc("x", 3) == null);
        try std.testing.expectEqual(1, pool.exhausted); // Oversize messages bypass the pool.
        try std.testing.expectEqual(n, pool.peak);
        if (n == 0) continue;
        pool.release(0);
        try std.testing.expectEqual(n - 1, pool.in_use);
        const reused = pool.alloc("xyz", 3).?;
        try std.testing.expectEqual(0, reused.slot);
        try std.testing.expectEqualStrings("xyz", reused.buf);
        try std.testing.expect(pool.alloc("x", 3) == null);
    }
}

test "an empty part at the end is not left to send alone" {
    var iovecs = [_]posix.iovec_const{ .{ .base = "header", .len = 6 }, .{ .base = "", .len = 0 } };
    var state: VectoredSendState = .{
        .backing = &.{},
        .headers = &.{},
        .iovecs = &iovecs,
        .msg = std.mem.zeroes(posix.msghdr_const),
        .piece_buffers = &.{},
    };
    try std.testing.expect(state.advance(2));
    try std.testing.expect(!state.advance(4));
}

test "piece buffer rollback returns the cache range if its wrapper fails" {
    var pool: PieceBufferPool = .{};
    var cache = HugePageCache.init(std.testing.allocator, 65536);
    defer cache.deinit();
    var fail = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    try std.testing.expectError(error.OutOfMemory, pool.acquire(fail.allocator(), &cache, 16384));
    try std.testing.expectEqual(0, cache.used);
    try std.testing.expectEqual(0, pool.live_bytes);
}
