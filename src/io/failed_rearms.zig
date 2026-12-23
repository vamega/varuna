//! Operations whose callback returned `.rearm`, but that the backend could not
//! submit again, for example because a queue was full. Their owner still waits
//! for them, so each one ends with that error at the next `tick`.

const std = @import("std");
const posix = @import("posix_compat");
const ifc = @import("io_interface.zig");
const kernel_loans = @import("kernel_loans.zig");
const Completion = ifc.Completion;

/// `State` is what the backend keeps in a completion. It needs the fields
/// `in_flight` and `rearm_error`.
pub fn FailedRearms(comptime State: type) type {
    return struct {
        const Self = @This();

        /// Linked by `Completion.next`, so that adding one cannot fail.
        head: ?*Completion = null,
        tail: ?*Completion = null,
        len: usize = 0,

        pub fn add(self: *Self, c: *Completion, err: anyerror) void {
            // The callback has submitted it again itself.
            if (err == error.AlreadyInFlight) return;
            c.backendStateAs(State).* = .{ .in_flight = true, .rearm_error = err };
            c.next = null;
            if (self.tail) |tail| tail.next = c else self.head = c;
            self.tail = c;
            self.len += 1;
        }

        /// The operation is no longer in flight then.
        pub fn pop(self: *Self) ?struct { *Completion, ifc.Result } {
            const c = self.head orelse return null;
            self.head = c.next;
            if (self.head == null) self.tail = null;
            self.len -= 1;
            c.next = null;
            const state = c.backendStateAs(State);
            state.in_flight = false;
            return .{ c, ifc.failedResult(c.op, state.rearm_error) };
        }

        /// `fd` is closed now, so its operations must not be tried again.
        pub fn cancelOn(self: *Self, fd: posix.fd_t) void {
            var next = self.head;
            while (next) |c| : (next = c.next) {
                for (kernel_loans.fdsOf(c.op)) |used| {
                    if (used == fd) c.backendStateAs(State).rearm_error = error.OperationCanceled;
                }
            }
        }
    };
}
