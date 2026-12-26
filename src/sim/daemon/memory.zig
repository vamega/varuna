//! The memory of one simulated daemon.
//!
//! Memory is never given out twice, so a use after free cannot hide behind a
//! new allocation: the freed bytes hold 0xaa, and large blocks are unmapped.
//! Freeing memory that an operation in flight refers to is a failure, because
//! a kernel would write into it later.
//!
//! Addresses are fixed, so that a run with the same seed also has the same
//! pointers, whatever the system's address randomisation does.

const std = @import("std");
const printReport = @import("logging").report;
const World = @import("world.zig");
const linux = std.os.linux;

pub const Memory = struct {
    host: *World.Host,
    base: usize,
    end: usize,
    next: usize,
    mapped: usize,
    live: std.AutoArrayHashMapUnmanaged(usize, Block) = .empty,
    live_bytes: usize = 0,

    const Block = struct { len: usize, return_address: usize };
    const region = 1 << 36;
    const first_base = 0x2000_0000_0000;
    const large = 64 * 1024;
    const page = 4096;
    const chunk = 4 << 20;

    pub fn init(host: *World.Host, index: usize) *Memory {
        const self = World.gpa.create(Memory) catch @panic("OOM");
        const base = first_base + index * region;
        self.* = .{ .host = host, .base = base, .end = base + region, .next = base, .mapped = base };
        return self;
    }

    pub fn allocator(self: *Memory) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }

    /// Forget all blocks, as when the process is killed.
    pub fn abandon(self: *Memory) void {
        self.live.clearRetainingCapacity();
        self.live_bytes = 0;
    }

    /// The block around this address does not count as a leak.
    pub fn forgetOwner(self: *Memory, address: usize) void {
        for (self.live.keys(), self.live.values()) |start, block| if (address >= start and address < start + block.len) {
            self.live_bytes -= block.len;
            _ = self.live.swapRemove(start);
            return;
        };
    }

    fn map(self: *Memory, until: usize) bool {
        if (until <= self.mapped) return true;
        const target = @min(std.mem.alignForward(usize, until, chunk), self.end);
        if (target < until) return false;
        const rc = linux.mmap(
            @ptrFromInt(self.mapped),
            target - self.mapped,
            .{ .READ = true, .WRITE = true },
            .{ .TYPE = .PRIVATE, .ANONYMOUS = true, .FIXED_NOREPLACE = true, .NORESERVE = true },
            -1,
            0,
        );
        if (linux.errno(rc) != .SUCCESS) return false;
        self.mapped = target;
        return true;
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *Memory = @ptrCast(@alignCast(ctx));
        const align_to = if (len >= large) @max(page, alignment.toByteUnits()) else alignment.toByteUnits();
        const start = std.mem.alignForward(usize, self.next, align_to);
        // One spare byte keeps neighbours apart.
        const stop = if (len >= large) std.mem.alignForward(usize, start + len, page) else start + len + 1;
        if (!self.map(stop)) return null;
        self.next = stop;
        self.live.put(World.gpa, start, .{ .len = len, .return_address = ret_addr }) catch return null;
        self.live_bytes += len;
        return @ptrFromInt(start);
    }

    fn resize(ctx: *anyopaque, memory: []u8, _: std.mem.Alignment, new_len: usize, _: usize) bool {
        const self: *Memory = @ptrCast(@alignCast(ctx));
        if (new_len > memory.len) return false;
        const block = self.live.getPtr(@intFromPtr(memory.ptr)) orelse self.unknown(memory);
        self.checkBorrowed(@intFromPtr(memory.ptr) + new_len, memory.len - new_len);
        self.live_bytes -= block.len - new_len;
        block.len = new_len;
        return true;
    }

    fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        return if (resize(ctx, memory, alignment, new_len, ret_addr)) memory.ptr else null;
    }

    fn free(ctx: *anyopaque, memory: []u8, _: std.mem.Alignment, _: usize) void {
        const self: *Memory = @ptrCast(@alignCast(ctx));
        const start = @intFromPtr(memory.ptr);
        const block = self.live.get(start) orelse self.unknown(memory);
        self.checkBorrowed(start, block.len);
        self.live_bytes -= block.len;
        _ = self.live.swapRemove(start);
        if (block.len >= large) {
            const len = std.mem.alignForward(usize, block.len, page);
            _ = linux.mmap(@ptrFromInt(start), len, .{}, .{ .TYPE = .PRIVATE, .ANONYMOUS = true, .FIXED = true, .NORESERVE = true }, -1, 0);
        }
    }

    fn unknown(self: *Memory, memory: []u8) noreturn {
        std.debug.dumpCurrentStackTrace(.{});
        World.world.fail("freed-twice", "{s}: {d} bytes are freed that are not allocated", .{ self.host.name, memory.len });
    }

    fn checkBorrowed(self: *Memory, start: usize, len: usize) void {
        if (len == 0) return;
        const rec = World.world.borrower(self.host, start, len) orelse return;
        std.debug.dumpCurrentStackTrace(.{});
        World.world.fail("freed-in-flight", "{s}: memory is freed while a {s} still refers to it", .{ self.host.name, @tagName(rec.op) });
    }

    /// Print where the blocks that are left were allocated. Returns how many.
    pub fn reportLeaks(self: *Memory) usize {
        for (self.live.keys(), self.live.values(), 0..) |_, block, i| {
            if (i >= 3) break;
            printReport("leaked {d} bytes, allocated at 0x{x}\n", .{ block.len, block.return_address });
            var addresses = [_]usize{block.return_address};
            const trace: std.debug.StackTrace = .{ .return_addresses = &addresses, .skipped = .none };
            std.debug.dumpStackTrace(&trace);
        }
        return self.live.count();
    }
};
