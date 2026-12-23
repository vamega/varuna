//! The operations that wait for a descriptor in the kqueue backends.
//!
//! kqueue keeps one event per descriptor and filter, however many operations
//! wait for it. The kernel therefore gets no pointer to an operation: an event
//! names the descriptor and filter, and this table lists who waits for them.
//! An operation that is no longer listed cannot be reached by any event.

const std = @import("std");
const posix = @import("posix_compat");
const assert = std.debug.assert;

const ifc = @import("io_interface.zig");
const Completion = ifc.Completion;

pub const Key = struct {
    fd: posix.fd_t,
    /// `EVFILT_READ` or `EVFILT_WRITE`.
    filter: i16,

    /// What `op` waits for, or null if it never waits for a descriptor.
    pub fn of(op: ifc.Operation) ?Key {
        const read = std.c.EVFILT.READ;
        const write = std.c.EVFILT.WRITE;
        return switch (op) {
            inline .recv, .recvmsg, .accept => |o| .{ .fd = o.fd, .filter = read },
            inline .send, .sendmsg, .connect => |o| .{ .fd = o.fd, .filter = write },
            // Only one filter, so a poll for both waits for input.
            .poll => |o| .{ .fd = o.fd, .filter = if (o.events & posix.POLL.IN != 0) read else write },
            else => null,
        };
    }

    fn change(self: Key, flags: u16) posix.Kevent {
        return .{
            .ident = @intCast(self.fd),
            .filter = self.filter,
            .flags = flags,
            .fflags = 0,
            .data = 0,
            .udata = 0,
        };
    }
};

pub const Waiters = struct {
    /// The operations of each key in submission order, linked by `next`.
    lists: std.AutoArrayHashMapUnmanaged(Key, *Completion) = .empty,
    /// Keys in `lists` that the kernel does not know yet. The kernel has a
    /// one-shot event for each of the others.
    staged: std.ArrayListUnmanaged(Key) = .empty,
    count: usize = 0,
    capacity: usize,

    pub fn init(allocator: std.mem.Allocator, capacity: usize) !Waiters {
        var self = Waiters{ .capacity = capacity };
        errdefer self.deinit(allocator);
        try self.lists.ensureTotalCapacity(allocator, capacity);
        try self.staged.ensureTotalCapacity(allocator, capacity);
        return self;
    }

    pub fn deinit(self: *Waiters, allocator: std.mem.Allocator) void {
        self.lists.deinit(allocator);
        self.staged.deinit(allocator);
    }

    pub fn add(self: *Waiters, c: *Completion) error{PendingQueueFull}!void {
        if (self.count == self.capacity) return error.PendingQueueFull;
        self.count += 1;
        c.next = null;
        const key = Key.of(c.op).?;
        const entry = self.lists.getOrPutAssumeCapacity(key);
        if (!entry.found_existing) {
            entry.value_ptr.* = c;
            self.staged.appendAssumeCapacity(key);
            return;
        }
        var tail = entry.value_ptr.*;
        while (tail.next) |next| tail = next;
        tail.next = c;
    }

    /// Remove every operation that waits for `key`, and return them as a list.
    pub fn take(self: *Waiters, key: Key) ?*Completion {
        const entry = self.lists.fetchSwapRemove(key) orelse return null;
        _ = self.unstage(key);
        var next: ?*Completion = entry.value;
        while (next) |c| : (next = c.next) self.count -= 1;
        return entry.value;
    }

    /// Remove one operation. Returns false if it was not waiting.
    pub fn remove(self: *Waiters, kq: posix.fd_t, c: *Completion) bool {
        const key = Key.of(c.op) orelse return false;
        const head = self.lists.getPtr(key) orelse return false;
        if (head.* == c) {
            if (c.next) |next| {
                head.* = next;
            } else {
                assert(self.lists.swapRemove(key));
                if (!self.unstage(key)) {
                    const change = [_]posix.Kevent{key.change(std.c.EV.DELETE)};
                    // A failure leaves an event that nothing waits for.
                    _ = posix.kevent(kq, &change, &.{}, null) catch {};
                }
            }
        } else {
            var prev = head.*;
            while (prev.next != c) prev = prev.next orelse return false;
            prev.next = c.next;
        }
        c.next = null;
        self.count -= 1;
        return true;
    }

    /// Describe the first staged keys to the kernel. `flushed` drops them.
    pub fn changes(self: *const Waiters, buf: []posix.Kevent) []posix.Kevent {
        const n = @min(buf.len, self.staged.items.len);
        for (buf[0..n], self.staged.items[0..n]) |*change, key| {
            change.* = key.change(std.c.EV.ADD | std.c.EV.ENABLE | std.c.EV.ONESHOT);
        }
        return buf[0..n];
    }

    pub fn flushed(self: *Waiters, n: usize) void {
        self.staged.replaceRangeAssumeCapacity(0, n, &.{});
    }

    fn unstage(self: *Waiters, key: Key) bool {
        for (self.staged.items, 0..) |staged, i| {
            if (!std.meta.eql(staged, key)) continue;
            _ = self.staged.orderedRemove(i);
            return true;
        }
        return false;
    }
};
