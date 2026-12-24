//! How other threads wake a Linux backend that waits in `tick`.

const std = @import("std");
const posix = @import("posix_compat");
const Waker = @import("io_interface.zig").Waker;

/// Lives on the heap, because a backend moves after `init` while other threads
/// hold a pointer to this.
pub const Wakeup = struct {
    /// An eventfd.
    fd: posix.fd_t,
    /// A `Waker` was used, and no waiting `tick` has returned for it yet.
    woken: std.atomic.Value(bool) = .init(false),
    /// `RealIO` lets the ring read the eventfd into this.
    count: u64 = 0,

    /// For the pool of the backend, whose results `tick` finds by itself.
    pub fn notify(ctx: ?*anyopaque) void {
        const self: *const Wakeup = @ptrCast(@alignCast(ctx.?));
        const one: u64 = 1;
        _ = posix.write(self.fd, std.mem.asBytes(&one)) catch {};
    }

    pub fn waker(self: *Wakeup) Waker {
        return .{ .ctx = self, .wake_fn = wake };
    }

    fn wake(ctx: ?*anyopaque) void {
        const self: *Wakeup = @ptrCast(@alignCast(ctx.?));
        if (!self.woken.swap(true, .acq_rel)) notify(ctx);
    }

    /// Whether a waiting `tick` should return. The eventfd may still be readable
    /// after this, and then it ends a wait without a reason, which is harmless.
    pub fn take(self: *Wakeup) bool {
        return self.woken.load(.monotonic) and self.woken.swap(false, .acq_rel);
    }
};
