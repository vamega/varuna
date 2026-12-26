//! Memory that a simulated kernel has borrowed.
//!
//! Between a submit and the callback for the final result, the completion
//! and every buffer of an operation belong to the kernel (contract item 7 in
//! `io_interface.zig`). A real kernel does not complain when the caller
//! breaks that rule: it writes through the stale pointer. `SimIO` keeps a
//! `Loan` for each operation in flight and complains at once.
//!
//! There are two layers:
//!
//!   * `Loan` remembers what the borrowed memory looked like. `verify`
//!     panics when a completion was reset or reused, when an outgoing buffer
//!     changed, or when somebody wrote into an incoming buffer. This needs no
//!     help from the test, and it also finds freed memory, because
//!     `std.testing.allocator` overwrites what it frees.
//!   * `LoanCheckingAllocator` refuses to free or move lent memory, so the
//!     panic shows the stack of the free instead of the next tick.
//!
//! None of this can be switched off.

const std = @import("std");
const printReport = @import("logging").report;
const builtin = @import("builtin");
const posix = @import("posix_compat");
const sync = @import("sync_compat");
const linux = std.os.linux;
const assert = std.debug.assert;

const ifc = @import("io_interface.zig");
const Completion = ifc.Completion;
const Operation = ifc.Operation;
const Callback = ifc.Callback;

/// What an incoming buffer holds until the data arrives. Code that reads the
/// buffer too early sees this instead of plausible old bytes.
pub const junk: u8 = 0xd5;

const max_regions = 8;

const Region = struct {
    ptr: [*]u8,
    len: usize,
    kind: Kind,
    quick: u64 = 0,
    full: u64 = 0,

    const Kind = enum {
        /// The kernel reads it. It must not change.
        outgoing,
        /// The kernel writes it. It holds junk until the data arrives.
        incoming,
        /// The backend may update it at any time, so only its address is
        /// known to be lent.
        shared,
    };

    fn bytes(self: Region) []u8 {
        return self.ptr[0..self.len];
    }
};

pub const Loan = struct {
    completion: *Completion,
    /// Unique for each submission. `SimIO` also stamps it into the
    /// completion, which shows a completion that was reset and reused.
    serial: u64,
    op: Operation,
    userdata: ?*anyopaque,
    callback: Callback,
    /// `SimIO.delivery_tick` at the time of the submit.
    tick: u64,
    /// The real data is in the incoming buffers already, although the caller
    /// does not know yet.
    filled: bool = false,
    /// Position in the heap of `SimIO`. Null while the operation waits on a
    /// socket and has no result in sight.
    heap_index: ?u32 = null,
    /// One of the descriptors was closed after the submit.
    fd_closed: bool = false,
    /// A multishot accept that was canceled, but still has a connection to
    /// deliver before it ends.
    ending: bool = false,
    /// The work is done, and only the callback is still to come.
    performed: bool = false,

    regions: [max_regions]Region = undefined,
    region_count: u8 = 0,
    range_ids: [max_regions + 1]u32 = undefined,
    overflow_regions: std.ArrayListUnmanaged(Region) = .empty,
    overflow_range_ids: std.ArrayListUnmanaged(u32) = .empty,

    /// Borrow the memory of the operation stored in `c`.
    pub fn init(c: *Completion, serial: u64, tick: u64) Loan {
        var self = Loan{
            .completion = c,
            .serial = serial,
            .op = c.op,
            .userdata = c.userdata,
            .callback = c.callback.?,
            .tick = tick,
        };
        self.collectRegions();
        for (self.regions[0..self.region_count]) |*r| {
            if (r.kind == .incoming) @memset(r.bytes(), junk);
        }
        for (self.overflow_regions.items) |*r| {
            if (r.kind == .incoming) @memset(r.bytes(), junk);
        }
        self.remember(.outgoing);
        self.range_ids[0] = ranges.add(&self, std.mem.asBytes(c));
        for (self.regions[0..self.region_count], self.range_ids[1..][0..self.region_count]) |r, *id| {
            id.* = ranges.add(&self, r.bytes());
        }
        for (self.overflow_regions.items) |r| {
            self.overflow_range_ids.append(std.heap.page_allocator, ranges.add(&self, r.bytes())) catch @panic("out of memory");
        }
        return self;
    }

    /// The operation has ended and the memory belongs to the caller again.
    pub fn release(self: *Loan) void {
        for (self.range_ids[0 .. self.region_count + 1]) |id| ranges.remove(id);
        for (self.overflow_range_ids.items) |id| ranges.remove(id);
        self.overflow_regions.deinit(std.heap.page_allocator);
        self.overflow_range_ids.deinit(std.heap.page_allocator);
        self.region_count = 0;
    }

    /// The work is done, so nothing may change until the callback.
    pub fn seal(self: *Loan) void {
        self.filled = true;
        self.remember(.incoming);
        // The kernel sets the lengths in a msghdr.
        if (self.op == .recvmsg) self.remember(.outgoing);
    }

    fn remember(self: *Loan, kind: Region.Kind) void {
        for (self.regions[0..self.region_count]) |*r| {
            if (r.kind != kind) continue;
            r.quick = quickSum(r.bytes());
            r.full = std.hash.Wyhash.hash(0, r.bytes());
        }
        for (self.overflow_regions.items) |*r| {
            if (r.kind != kind) continue;
            r.quick = quickSum(r.bytes());
            r.full = std.hash.Wyhash.hash(0, r.bytes());
        }
    }

    fn add(self: *Loan, kind: Region.Kind, memory: []const u8) void {
        if (memory.len == 0) return;
        if (self.region_count == max_regions) {
            self.overflow_regions.append(std.heap.page_allocator, .{ .ptr = @constCast(memory.ptr), .len = memory.len, .kind = kind }) catch @panic("out of memory");
            return;
        }
        self.regions[self.region_count] = .{ .ptr = @constCast(memory.ptr), .len = memory.len, .kind = kind };
        self.region_count += 1;
    }

    fn collectRegions(self: *Loan) void {
        switch (self.op) {
            .none, .fsync, .close, .fallocate, .truncate, .fchown, .fchmod => {},
            .socket, .connect, .bind, .listen, .timeout, .poll => {},
            // The target is lent by its own operation.
            .cancel => {},
            .recv => |op| self.add(.incoming, op.buf),
            .send => |op| self.add(.outgoing, op.buf),
            .recvmsg => |op| {
                self.add(.outgoing, std.mem.asBytes(op.msg));
                const iovs = op.msg.iov[0..@intCast(op.msg.iovlen)];
                self.add(.outgoing, std.mem.sliceAsBytes(iovs));
                if (op.msg.name) |name| {
                    self.add(.incoming, @as([*]u8, @ptrCast(name))[0..op.msg.namelen]);
                }
                for (iovs) |iov| self.add(.incoming, iov.base[0..iov.len]);
            },
            .sendmsg => |op| {
                self.add(.outgoing, std.mem.asBytes(op.msg));
                const iovs = op.msg.iov[0..@intCast(op.msg.iovlen)];
                self.add(.outgoing, std.mem.sliceAsBytes(iovs));
                if (op.msg.name) |name| {
                    self.add(.outgoing, @as([*]const u8, @ptrCast(name))[0..op.msg.namelen]);
                }
                for (iovs) |iov| self.add(.outgoing, iov.base[0..iov.len]);
            },
            .read => |op| self.add(.incoming, op.buf),
            .write => |op| self.add(.outgoing, op.buf),
            .openat => |op| self.add(.outgoing, op.path[0 .. op.path.len + 1]),
            .mkdirat => |op| self.add(.outgoing, op.path[0 .. op.path.len + 1]),
            .renameat => |op| {
                self.add(.outgoing, op.old_path[0 .. op.old_path.len + 1]);
                self.add(.outgoing, op.new_path[0 .. op.new_path.len + 1]);
            },
            .unlinkat => |op| self.add(.outgoing, op.path[0 .. op.path.len + 1]),
            .statx => |op| {
                self.add(.outgoing, op.path[0 .. op.path.len + 1]);
                self.add(.incoming, std.mem.asBytes(op.buf));
            },
            .getdents => |op| self.add(.incoming, op.buf),
            .open_copy_file_session => |op| self.add(.shared, std.mem.asBytes(op.session)),
            .copy_file_chunk => |op| self.add(.shared, std.mem.asBytes(op.session)),
            .close_copy_file_session => |op| self.add(.shared, std.mem.asBytes(op.session)),
            .accept => |op| if (op.addr) |addr| self.add(.shared, std.mem.asBytes(addr)),
            .setsockopt => |op| self.add(.outgoing, op.optval),
        }
    }

    /// Panic if the caller touched borrowed memory. `stamp` is the serial
    /// found in the completion, or null if it no longer says "in flight".
    pub fn verify(self: *const Loan, stamp: ?u64, thorough: bool) void {
        const c = self.completion;
        if (stamp != self.serial or
            std.meta.activeTag(c.op) != std.meta.activeTag(self.op) or
            c.userdata != self.userdata or c.callback != self.callback)
        {
            self.fail("its completion was reset, reused or freed", .{});
        }
        for (self.regions[0..self.region_count]) |r| {
            self.verifyRegion(r, thorough);
        }
        for (self.overflow_regions.items) |r| {
            self.verifyRegion(r, thorough);
        }
    }

    fn verifyRegion(self: *const Loan, r: Region, thorough: bool) void {
        if (!isMapped(r.bytes())) self.fail("its {t} buffer 0x{x} was unmapped", .{ r.kind, @intFromPtr(r.ptr) });
        const intact = if (r.kind == .shared)
            true
        else if (r.kind == .incoming and !self.filled)
            isJunk(r.bytes(), thorough)
        else if (thorough)
            std.hash.Wyhash.hash(0, r.bytes()) == r.full
        else
            quickSum(r.bytes()) == r.quick;
        if (!intact) self.fail(
            "its {t} buffer (0x{x}, {d} bytes) was changed or freed",
            .{ r.kind, @intFromPtr(r.ptr), r.len },
        );
    }

    /// Whether the completion itself can still be read.
    pub fn completionIsMapped(self: *const Loan) bool {
        return isMapped(std.mem.asBytes(self.completion));
    }

    pub fn fail(self: *const Loan, comptime what: []const u8, args: anytype) noreturn {
        self.printCallback();
        std.debug.panic("IO contract broken: {f} was still in flight when " ++ what, .{self} ++ args);
    }

    /// Name the callback, which tells who submitted the operation.
    pub fn printCallback(self: *const Loan) void {
        var addresses = [_]usize{@intFromPtr(self.callback) + 1};
        printReport("callback of the {t} operation:\n", .{self.op});
        std.debug.dumpStackTrace(&.{ .return_addresses = &addresses, .skipped = .none });
    }

    pub fn format(self: *const Loan, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        try writer.print("{t}", .{self.op});
        if (fdsOf(self.op)[0]) |fd| try writer.print(" on fd {d}", .{fd});
        try writer.print(" (submission {d}, tick {d}, completion 0x{x})", .{
            self.serial, self.tick, @intFromPtr(self.completion),
        });
    }
};

test "a simulated send lends every iovec beyond its inline region storage" {
    var data: [12][4]u8 = undefined;
    var iovs: [data.len]posix.iovec_const = undefined;
    for (&data, &iovs, 0..) |*bytes, *iov, i| {
        @memset(bytes, @intCast(i + 1));
        iov.* = .{ .base = bytes, .len = bytes.len };
    }
    var msg = posix.msghdr_const{
        .name = null,
        .namelen = 0,
        .iov = &iovs,
        .iovlen = iovs.len,
        .control = null,
        .controllen = 0,
        .flags = 0,
    };
    const callback = struct {
        fn done(_: ?*anyopaque, _: *Completion, _: ifc.Result) ifc.CallbackAction {
            return .disarm;
        }
    }.done;
    var completion = Completion{ .op = .{ .sendmsg = .{ .fd = 12, .msg = &msg } }, .callback = callback };
    var loan = Loan.init(&completion, 42, 0);
    try std.testing.expectEqual(@as(usize, 6), loan.overflow_regions.items.len);
    for (&data) |*bytes| try std.testing.expect(isLent(bytes));
    loan.verify(42, true);
    loan.release();
    for (&data) |*bytes| try std.testing.expect(!isLent(bytes));
}

/// The descriptors an operation works on.
pub fn fdsOf(op: Operation) [2]?posix.fd_t {
    return switch (op) {
        .none, .socket, .timeout, .cancel, .open_copy_file_session, .close_copy_file_session => .{ null, null },
        .copy_file_chunk => |o| .{ o.src_fd, o.dst_fd },
        .renameat => |o| .{ dirFd(o.old_dir_fd), dirFd(o.new_dir_fd) },
        inline .openat, .mkdirat, .unlinkat, .statx => |o| .{ dirFd(o.dir_fd), null },
        inline else => |o| .{ o.fd, null },
    };
}

fn dirFd(fd: posix.fd_t) ?posix.fd_t {
    return if (fd == posix.AT.FDCWD) null else fd;
}

/// A checksum of a few bytes, cheap enough to run on every tick.
fn quickSum(memory: []const u8) u64 {
    if (memory.len <= 128) return std.hash.Wyhash.hash(1, memory);
    return std.hash.Wyhash.hash(1, memory[0..64]) ^ std.hash.Wyhash.hash(2, memory[memory.len - 64 ..]);
}

fn isJunk(memory: []const u8, thorough: bool) bool {
    if (thorough or memory.len <= 128) return std.mem.allEqual(u8, memory, junk);
    return std.mem.allEqual(u8, memory[0..64], junk) and std.mem.allEqual(u8, memory[memory.len - 64 ..], junk);
}

/// Large allocations are unmapped when they are freed. Reading them would
/// crash without saying whose buffer it was.
fn isMapped(memory: []const u8) bool {
    if (builtin.os.tag != .linux) return true;
    const page = std.heap.page_size_min;
    const ends = [_]usize{ @intFromPtr(memory.ptr), @intFromPtr(memory.ptr) + memory.len - 1 };
    for (ends) |address| {
        var residency: [1]u8 = undefined;
        const start: [*]u8 = @ptrFromInt(std.mem.alignBackward(usize, address, page));
        if (linux.errno(linux.mincore(start, page, &residency)) == .NOMEM) return false;
    }
    return true;
}

// ── Lent address ranges ───────────────────────────────────

/// All memory that is lent to any `SimIO` in the process. It is global
/// because an allocator cannot know which `SimIO` uses its memory, and it is
/// locked because worker threads free memory as well.
var ranges: Ranges = .{};

const Ranges = struct {
    mutex: sync.Mutex = .{},
    items: std.ArrayListUnmanaged(Range) = .empty,
    free_ids: std.ArrayListUnmanaged(u32) = .empty,

    const Range = struct {
        start: usize,
        len: usize,
        serial: u64,
        tag: std.meta.Tag(Operation),
        callback: Callback,
    };

    // The allocator of a test would report the list as a leak.
    const allocator = std.heap.page_allocator;

    fn add(self: *Ranges, loan: *const Loan, memory: []const u8) u32 {
        self.mutex.lock();
        defer self.mutex.unlock();
        const range = Range{
            .start = @intFromPtr(memory.ptr),
            .len = memory.len,
            .serial = loan.serial,
            .tag = loan.op,
            .callback = loan.callback,
        };
        if (self.free_ids.pop()) |id| {
            self.items.items[id] = range;
            return id;
        }
        self.items.append(allocator, range) catch @panic("out of memory");
        self.free_ids.ensureTotalCapacity(allocator, self.items.items.len) catch @panic("out of memory");
        return @intCast(self.items.items.len - 1);
    }

    fn remove(self: *Ranges, id: u32) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        assert(self.items.items[id].len > 0);
        self.items.items[id].len = 0;
        self.free_ids.appendAssumeCapacity(id);
    }

    fn find(self: *Ranges, memory: []const u8) ?Range {
        self.mutex.lock();
        defer self.mutex.unlock();
        const start = @intFromPtr(memory.ptr);
        for (self.items.items) |range| {
            if (range.start < start + memory.len and start < range.start + range.len and range.len > 0) return range;
        }
        return null;
    }
};

/// Whether any byte of `memory` is lent to a simulated kernel.
pub fn isLent(memory: []const u8) bool {
    return ranges.find(memory) != null;
}

/// Wraps an allocator and panics when lent memory is freed or moved.
///
/// Simulations should hand this to the code under test, normally around
/// `std.testing.allocator`.
pub const LoanCheckingAllocator = struct {
    child: std.mem.Allocator,

    pub fn allocator(self: *LoanCheckingAllocator) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }

    fn check(memory: []const u8, what: []const u8) void {
        const range = ranges.find(memory) orelse return;
        var addresses = [_]usize{@intFromPtr(range.callback) + 1};
        printReport("callback of the {t} operation:\n", .{range.tag});
        std.debug.dumpStackTrace(&.{ .return_addresses = &addresses, .skipped = .none });
        std.debug.panic("IO contract broken: memory at 0x{x} ({d} bytes) was {s} while {t} (submission {d}) borrows 0x{x} ({d} bytes)", .{
            @intFromPtr(memory.ptr), memory.len, what, range.tag, range.serial, range.start, range.len,
        });
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *LoanCheckingAllocator = @ptrCast(@alignCast(ctx));
        return self.child.rawAlloc(len, alignment, ret_addr);
    }

    fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *LoanCheckingAllocator = @ptrCast(@alignCast(ctx));
        if (new_len < memory.len) check(memory[new_len..], "shrunk");
        return self.child.rawResize(memory, alignment, new_len, ret_addr);
    }

    fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const self: *LoanCheckingAllocator = @ptrCast(@alignCast(ctx));
        check(memory, "moved");
        return self.child.rawRemap(memory, alignment, new_len, ret_addr);
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *LoanCheckingAllocator = @ptrCast(@alignCast(ctx));
        check(memory, "freed");
        self.child.rawFree(memory, alignment, ret_addr);
    }
};
