//! One optional, on-demand Linux process memory sample shared by all scrapers.
//! The daemon owns the storage until the WebAPI has stopped and the last
//! completion has drained. A missing procfs never prevents serving metrics.
const std = @import("std");
const posix = @import("posix_compat");
const ifc = @import("io_interface.zig");

const path = "/proc/self/status";
const interval_ms = 1000;

pub const Sample = struct {
    resident: u64,
    anonymous: u64,
    file: u64,
    shared: u64,
    age_ms: u64 = 0,

    /// Only complete lines count. A short read, unknown unit or missing
    /// breakdown leaves the sample unavailable instead of reporting zeros.
    pub fn parse(bytes: []const u8) ?Sample {
        const end = std.mem.lastIndexOfScalar(u8, bytes, '\n') orelse return null;
        var fields: [4]?u64 = @splat(null);
        var lines = std.mem.splitScalar(u8, bytes[0..end], '\n');
        while (lines.next()) |line| {
            inline for (.{ "VmRSS:", "RssAnon:", "RssFile:", "RssShmem:" }, 0..) |name, i| {
                if (std.mem.startsWith(u8, line, name)) {
                    var words = std.mem.tokenizeAny(u8, line[name.len..], " \t");
                    const n = std.fmt.parseUnsigned(u64, words.next() orelse return null, 10) catch return null;
                    if (!std.mem.eql(u8, words.next() orelse return null, "kB") or words.next() != null) return null;
                    fields[i] = std.math.mul(u64, n, 1024) catch return null;
                }
            }
        }
        return .{
            .resident = fields[0] orelse return null,
            .anonymous = fields[1] orelse return null,
            .file = fields[2] orelse return null,
            .shared = fields[3] orelse return null,
        };
    }
};

pub fn Sampler(comptime IO: type) type {
    return struct {
        const Self = @This();

        io: *IO,
        fd: ?posix.fd_t = null,
        completion: ifc.Completion = .{},
        pending: bool = false,
        requested_ms: ?i64 = null,
        latest: ?Sample = null,
        buffer: [2048]u8 = undefined,

        /// True if the HTTP handler should yield for one retry. Both
        /// successful and failed probes are limited to one start per second.
        pub fn refresh(self: *Self, now: i64) bool {
            if (self.pending) return true;
            if (self.requested_ms) |last| if (now - last < interval_ms) return false;
            self.requested_ms = now;
            self.latest = null;
            self.pending = true;
            if (self.fd == null) {
                self.completion = .{};
                self.io.openat(.{ .dir_fd = posix.AT.FDCWD, .path = path, .flags = .{ .CLOEXEC = true, .NONBLOCK = true } }, &self.completion, self, done) catch {
                    self.pending = false;
                };
            } else self.read();
            return self.pending;
        }

        pub fn sample(self: *const Self, now: i64) ?Sample {
            var value = self.latest orelse return null;
            const age = now - self.requested_ms.?;
            if (age < 0 or age >= interval_ms) return null;
            value.age_ms = @intCast(age);
            return value;
        }

        fn read(self: *Self) void {
            self.completion = .{};
            self.io.read(.{ .fd = self.fd.?, .buf = &self.buffer, .offset = 0 }, &self.completion, self, done) catch {
                self.pending = false;
            };
        }

        fn done(ud: ?*anyopaque, _: *ifc.Completion, result: ifc.Result) ifc.CallbackAction {
            const self: *Self = @ptrCast(@alignCast(ud.?));
            switch (result) {
                .openat => |opened| if (opened) |fd| {
                    self.fd = fd;
                    self.read();
                    return .disarm;
                } else |_| {},
                .read => |bytes| if (bytes) |n| {
                    self.latest = Sample.parse(self.buffer[0..n]);
                } else |_| {},
                .close => self.fd = null,
                else => unreachable,
            }
            self.pending = false;
            return .disarm;
        }

        pub fn deinit(self: *Self) void {
            while (self.pending) self.io.tick(1) catch continue;
            const fd = self.fd orelse return;
            // The ring may be full. Keep the descriptor until close is queued.
            while (true) {
                self.completion = .{};
                self.io.close(.{ .fd = fd }, &self.completion, self, done) catch {
                    self.io.tick(0) catch {};
                    continue;
                };
                self.pending = true;
                break;
            }
            while (self.pending) self.io.tick(1) catch continue;
        }
    };
}

test "runtime metrics share a fresh memory sample and drain a read at shutdown" {
    const SimIO = @import("sim_io.zig").SimIO;
    var io = try SimIO.init(std.testing.allocator, .{});
    defer io.deinit();
    var memory = Sampler(SimIO){ .io = &io };
    try std.testing.expect(memory.refresh(0));
    while (memory.pending) try io.tick(1);
    try std.testing.expect(memory.sample(0) == null);
    try io.setPathBytes(path, "Name:\tprivate\nVmRSS:\t10 kB\nRssAnon: 6 kB\nRssFile: 3 kB\nRssShmem: 1 kB\n");
    try std.testing.expect(!memory.refresh(999));
    try std.testing.expect(memory.refresh(1000));
    try std.testing.expect(memory.refresh(1001));
    while (memory.pending) try io.tick(1);
    try std.testing.expectEqual(1, io.open_fds.count());
    try std.testing.expectEqualDeep(Sample{ .resident = 10240, .anonymous = 6144, .file = 3072, .shared = 1024, .age_ms = 40 }, memory.sample(1040).?);
    try std.testing.expect(memory.sample(2000) == null);
    try io.setFdFault(memory.fd.?, .{ .read = error.InputOutput });
    try std.testing.expect(memory.refresh(2000));
    while (memory.pending) try io.tick(1);
    try std.testing.expect(memory.sample(2020) == null);
    try std.testing.expect(memory.refresh(3000));
    memory.deinit();
    try std.testing.expectEqual(0, io.open_fds.count());
}
