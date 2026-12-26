//! Check independent cases of one test at the same time.

const std = @import("std");
const printReport = @import("logging").report;

/// What the cases spend their time on. Those that mostly wait can all run at
/// once, others share the processors.
pub const Load = enum { waits, computes };

const threads_max = 16;

/// Call `check` for each case, on several threads. All cases run, also after a
/// failure, and the error is that of the first case that failed. A case must
/// not use state of the process, such as signals or `crash_vfs`.
pub fn run(comptime Case: type, cases: []const Case, load: Load, comptime check: fn (Case) anyerror!void) !void {
    const nothing: [*]void = @ptrCast(@constCast(&{}));
    return collect(Case, void, cases, nothing[0..cases.len], load, check);
}

/// The same for a `check` with a result. `results[i]` is that of `cases[i]`.
pub fn collect(comptime Case: type, comptime Result: type, cases: []const Case, results: []Result, load: Load, comptime check: fn (Case) anyerror!Result) !void {
    const Shared = struct {
        cases: []const Case,
        results: []Result,
        next: std.atomic.Value(usize) = .init(0),
        /// The lowest index of a failed case, with its error.
        failed: ?struct { usize, anyerror } = null,
        mutex: std.atomic.Mutex = .unlocked,

        fn work(self: *@This()) void {
            while (true) {
                const i = self.next.fetchAdd(1, .monotonic);
                if (i >= self.cases.len) return;
                self.results[i] = check(self.cases[i]) catch |err| {
                    if (err != error.SkipZigTest) {
                        printReport("{t} in case {d}: {any}\n", .{ err, i, self.cases[i] });
                        if (@errorReturnTrace()) |trace| std.debug.dumpErrorReturnTrace(trace);
                    }
                    while (!self.mutex.tryLock()) std.atomic.spinLoopHint();
                    defer self.mutex.unlock();
                    if (self.failed == null or i < self.failed.?[0]) self.failed = .{ i, err };
                    continue;
                };
            }
        }
    };
    std.debug.assert(results.len == cases.len);
    var shared: Shared = .{ .cases = cases, .results = results };
    const wanted = switch (load) {
        .waits => cases.len,
        .computes => @min(cases.len, std.Thread.getCpuCount() catch 1),
    };
    var threads: [threads_max]std.Thread = undefined;
    var started: usize = 0;
    // This thread works too, and does everything if no other can start.
    while (started + 1 < @min(wanted, threads_max)) : (started += 1) {
        threads[started] = std.Thread.spawn(.{}, Shared.work, .{&shared}) catch break;
    }
    shared.work();
    for (threads[0..started]) |thread| thread.join();
    if (shared.failed) |failed| return failed[1];
}

test "every case is checked once, and the first failure counts" {
    const Counter = struct {
        var counts: [40]std.atomic.Value(u32) = @splat(.init(0));

        fn check(i: usize) !void {
            _ = counts[i].fetchAdd(1, .monotonic);
        }

        fn double(i: usize) !usize {
            return 2 * i;
        }

        fn checkSome(i: usize) !void {
            if (i >= 3) return if (i == 3) error.SkipZigTest else error.TooLarge;
        }
    };
    var cases: [40]usize = undefined;
    for (&cases, 0..) |*case, i| case.* = i;
    for (std.enums.values(Load)) |load| try run(usize, &cases, load, Counter.check);
    for (&Counter.counts) |*count| try std.testing.expectEqual(2, count.load(.monotonic));
    var doubled: [40]usize = undefined;
    try collect(usize, usize, &cases, &doubled, .computes, Counter.double);
    for (doubled, 0..) |n, i| try std.testing.expectEqual(2 * i, n);
    try std.testing.expectError(error.SkipZigTest, run(usize, &cases, .waits, Counter.checkSome));
}
