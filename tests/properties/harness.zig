//! Runs properties, and makes a panic, an endless loop, a leak or a too large
//! allocation an ordinary failure, so that Hegel can look for a shorter input.
//!
//! All cases of a property run in one child process, which costs nothing. Only if
//! it fails do they run again here, and if it crashed each case gets a child.

const std = @import("std");
const printReport = @import("logging").report;
const hegel = @import("hegel");
const options = @import("property_options");
const TestCase = hegel.TestCase;

extern "c" fn alarm(c_uint) c_uint;

var isolate = false;

const Outcome = enum { passed, failed, panicked, hung };

/// Checks `property`, a `fn (*TestCase) !void`. Pass `@src()` for the message that
/// says how to repeat a failure.
pub fn check(src: std.builtin.SourceLocation, comptime property: anytype) !void {
    return checkCases(src, options.cases, property);
}

/// For a property that takes more than a millisecond for each input. It runs
/// every input up to 100, or a fiftieth of the inputs if that is more, so a
/// long run does not take hours.
pub fn checkSlow(src: std.builtin.SourceLocation, comptime property: anytype) !void {
    return checkCases(src, @max(@min(options.cases, 100), options.cases / 50), property);
}

/// For a property that takes far longer than a millisecond for each input. It
/// runs 20 inputs at 100 cases, 40 at 2000, and 100 at 5000.
pub fn checkVerySlow(src: std.builtin.SourceLocation, comptime property: anytype) !void {
    return checkCases(src, @min(options.cases, @max(20, options.cases / 50)), property);
}

fn checkCases(src: std.builtin.SourceLocation, cases: u64, comptime property: anytype) !void {
    const settings: hegel.Settings = .{
        .test_cases = cases,
        .seed = std.testing.random_seed,
        .database = "",
        .stop_on_first_failure = true,
        .suppress_health_check = .all,
    };
    // Only the second run, which reports it, looks for a shorter input.
    var quick = settings;
    quick.phases = .{ .shrink = false };
    const first = try inChild(.quiet, 0, hegel.check, .{ quick, property });
    if (first == .passed) return;
    isolate = first != .failed;
    defer isolate = false;
    const again = hegel.check(settings, property);
    printReport("Repeat with: zig build test-properties \"-Dtest-filter={s}\" --seed=0x{x}", .{
        if (std.mem.startsWith(u8, src.fn_name, "test.")) src.fn_name["test.".len..] else src.fn_name,
        std.testing.random_seed,
    });
    if (options.cases_given) printReport(" -Dproperty-cases={d}", .{options.cases});
    printReport("\n", .{});
    try again;
    printReport("All cases together {t}, but each alone passed.\n", .{first});
    return error.FailureNotRepeated;
}

/// Calls the code under test as `f(allocator, args...)`, after all draws. It may
/// hold `max_bytes` at once, and must free everything.
pub fn call(tc: *TestCase, max_bytes: usize, comptime f: anytype, args: anytype) !void {
    if (isolate) switch (try inChild(.quiet, 1, limited, .{ max_bytes, f, args })) {
        // An error is better reported from this process.
        .passed, .failed => {},
        .panicked, .hung => |outcome| {
            if (tc.capture) _ = try inChild(.loud, 1, limited, .{ max_bytes, f, args });
            return if (outcome == .hung) error.Hangs else error.Panics;
        },
    };
    // An endless loop here ends the child process of `check`.
    _ = alarm(10);
    defer _ = alarm(0);
    return limited(max_bytes, f, args);
}

fn limited(max_bytes: usize, comptime f: anytype, args: anytype) !void {
    var limit: Limit = .{ .child = std.heap.smp_allocator, .left = max_bytes };
    try @call(.auto, f, .{limit.allocator()} ++ args);
    if (limit.left != max_bytes) return error.MemoryLeaked;
}

/// `error.OutOfMemory` past the limit, which a property that passes it on reports.
const Limit = struct {
    child: std.mem.Allocator,
    left: usize,

    fn allocator(self: *Limit) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }
    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret: usize) ?[*]u8 {
        const self: *Limit = @ptrCast(@alignCast(ctx));
        if (len > self.left) return null;
        const result = self.child.rawAlloc(len, alignment, ret) orelse return null;
        self.left -= len;
        return result;
    }
    fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, len: usize, ret: usize) bool {
        const self: *Limit = @ptrCast(@alignCast(ctx));
        if (len > memory.len and len - memory.len > self.left) return false;
        if (!self.child.rawResize(memory, alignment, len, ret)) return false;
        self.left = self.left + memory.len - len;
        return true;
    }
    fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, len: usize, ret: usize) ?[*]u8 {
        const self: *Limit = @ptrCast(@alignCast(ctx));
        if (len > memory.len and len - memory.len > self.left) return null;
        const result = self.child.rawRemap(memory, alignment, len, ret) orelse return null;
        self.left = self.left + memory.len - len;
        return result;
    }
    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret: usize) void {
        const self: *Limit = @ptrCast(@alignCast(ctx));
        self.child.rawFree(memory, alignment, ret);
        self.left += memory.len;
    }
};

/// The child gets no more than `seconds`, if that is not 0.
fn inChild(output: enum { quiet, loud }, seconds: c_uint, comptime f: anytype, args: anytype) !Outcome {
    const pid = std.c.fork();
    if (pid < 0) return error.CannotFork;
    if (pid == 0) {
        for ([_]std.c.SIG{ .ABRT, .ALRM, .SEGV, .ILL, .BUS, .FPE }) |signal| {
            const default: std.c.Sigaction = .{ .handler = .{ .handler = std.c.SIG.DFL }, .mask = std.mem.zeroes(std.c.sigset_t), .flags = 0 };
            _ = std.c.sigaction(signal, &default, null);
        }
        if (output == .quiet) {
            // The first byte of a panic message then ends the child, and saves the
            // slow search for the names in its stack trace.
            var ends: [2]c_int = undefined;
            if (std.c.pipe(&ends) == 0) {
                _ = std.c.close(ends[0]);
                _ = std.c.dup2(ends[1], 2);
            }
        }
        _ = alarm(seconds);
        @call(.auto, f, args) catch std.c._exit(1);
        std.c._exit(0);
    }
    var status: c_int = 0;
    while (std.c.waitpid(pid, &status, 0) < 0) {}
    if (status == 0) return .passed;
    if (status & 0x7f == 0) return .failed;
    return if (status & 0x7f == @backingInt(std.c.SIG.ALRM)) .hung else .panicked;
}

fn outcomeOf(comptime f: anytype) !Outcome {
    return inChild(.quiet, 1, limited, .{ 100, f, .{} });
}

test "crashes, endless loops, leaks and large allocations are failures" {
    const cases = struct {
        fn good(a: std.mem.Allocator) !void {
            a.free(try a.alloc(u8, 100));
        }
        fn leaks(a: std.mem.Allocator) !void {
            _ = try a.alloc(u8, 1);
        }
        fn large(a: std.mem.Allocator) !void {
            a.free(try a.alloc(u8, 101));
        }
        fn panics(_: std.mem.Allocator) !void {
            @panic("on purpose");
        }
        fn hangs(_: std.mem.Allocator) !void {
            while (true) std.atomic.spinLoopHint();
        }
    };
    try std.testing.expectEqual(.passed, try outcomeOf(cases.good));
    try std.testing.expectEqual(.failed, try outcomeOf(cases.leaks));
    try std.testing.expectEqual(.failed, try outcomeOf(cases.large));
    try std.testing.expectEqual(.panicked, try outcomeOf(cases.panics));
    try std.testing.expectEqual(.hung, try outcomeOf(cases.hangs));
}
