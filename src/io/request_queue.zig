//! Requests that wait for their turn, by server. The tracker executors use it,
//! so that a server that is down holds up nobody but itself:
//!
//! - Each server has its own line, and the servers take turns.
//! - A server that has not answered yet gets one request at a time. Once it
//!   answers it gets up to `limit`.
//! - When a request ends without a sign of life from the server, and no other
//!   request got one meanwhile, all that wait for this server fail with it.
//!
//! Only the thread of the event loop uses this.

const std = @import("std");

/// `Job` has a `handle`, which is an enum of u64.
pub fn RequestQueueOf(comptime Job: type) type {
    return struct {
        const Self = @This();

        servers: std.ArrayList(*Server) = .empty,
        /// Whose turn it is.
        next: usize = 0,
        waiting: std.AutoHashMapUnmanaged(u64, *Entry) = .empty,
        /// Requests at a time for one server.
        limit: u16,

        pub const Server = struct {
            host: []u8,
            port: u16,
            line: std.DoublyLinkedList = .{},
            /// Requests that it has got. They keep it in the queue.
            active: u16 = 0,
            /// Signs of life since it came into the queue.
            answers: u32 = 0,
        };

        const Entry = struct {
            node: std.DoublyLinkedList.Node = .{},
            server: *Server,
            job: Job,
        };

        pub const Turn = struct {
            job: Job,
            /// Belongs to the caller until `finished`.
            server: *Server,
        };

        pub fn deinit(self: *Self, allocator: std.mem.Allocator) void {
            var entries = self.waiting.valueIterator();
            while (entries.next()) |entry| allocator.destroy(entry.*);
            self.waiting.deinit(allocator);
            for (self.servers.items) |server| destroyServer(allocator, server);
            self.servers.deinit(allocator);
        }

        fn destroyServer(allocator: std.mem.Allocator, server: *Server) void {
            allocator.free(server.host);
            allocator.destroy(server);
        }

        pub fn add(self: *Self, allocator: std.mem.Allocator, host: []const u8, port: u16, job: *const Job) !void {
            try self.waiting.ensureUnusedCapacity(allocator, 1);
            const entry = try allocator.create(Entry);
            errdefer allocator.destroy(entry);
            const server = for (self.servers.items) |server| {
                if (server.port == port and std.mem.eql(u8, server.host, host)) break server;
            } else try self.addServer(allocator, host, port);
            entry.* = .{ .server = server, .job = job.* };
            server.line.append(&entry.node);
            self.waiting.putAssumeCapacityNoClobber(key(job), entry);
        }

        fn addServer(self: *Self, allocator: std.mem.Allocator, host: []const u8, port: u16) !*Server {
            try self.servers.ensureUnusedCapacity(allocator, 1);
            const server = try allocator.create(Server);
            errdefer allocator.destroy(server);
            server.* = .{ .host = try allocator.dupe(u8, host), .port = port };
            self.servers.appendAssumeCapacity(server);
            return server;
        }

        /// The next request to start, if a server may have one.
        pub fn take(self: *Self, allocator: std.mem.Allocator) ?Turn {
            if (self.waiting.count() == 0) return null;
            for (0..self.servers.items.len) |i| {
                const at = (self.next + i) % self.servers.items.len;
                const server = self.servers.items[at];
                if (server.active >= if (server.answers > 0) self.limit else 1) continue;
                const job = self.takeFrom(allocator, server) orelse continue;
                server.active += 1;
                self.next = at + 1;
                return .{ .job = job, .server = server };
            }
            return null;
        }

        /// The first request that waits for this server. A server that is down
        /// gets rid of its line with this.
        pub fn takeFrom(self: *Self, allocator: std.mem.Allocator, server: *Server) ?Job {
            const node = server.line.popFirst() orelse return null;
            const entry: *Entry = @fieldParentPtr("node", node);
            const job = entry.job;
            _ = self.waiting.remove(key(&job));
            allocator.destroy(entry);
            return job;
        }

        /// The server has one request less. After this it may be gone.
        pub fn finished(self: *Self, allocator: std.mem.Allocator, server: *Server) void {
            server.active -= 1;
            self.dropIfUnused(allocator, server);
        }

        /// False if no request with this handle waits here.
        pub fn cancel(self: *Self, allocator: std.mem.Allocator, handle: @FieldType(Job, "handle")) bool {
            const removed = self.waiting.fetchRemove(@backingInt(handle)) orelse return false;
            const entry = removed.value;
            const server = entry.server;
            server.line.remove(&entry.node);
            allocator.destroy(entry);
            self.dropIfUnused(allocator, server);
            return true;
        }

        fn dropIfUnused(self: *Self, allocator: std.mem.Allocator, server: *Server) void {
            if (server.active > 0 or server.line.first != null) return;
            const at = std.mem.findScalar(*Server, self.servers.items, server).?;
            _ = self.servers.swapRemove(at);
            destroyServer(allocator, server);
        }

        fn key(job: *const Job) u64 {
            return @backingInt(job.handle);
        }
    };
}

const testing = std.testing;
const TestJob = struct { handle: enum(u64) { _ } };
const TestQueue = RequestQueueOf(TestJob);

fn addTestJob(queue: *TestQueue, host: []const u8, port: u16, handle: u64) !void {
    try queue.add(testing.allocator, host, port, &.{ .handle = @fromBackingInt(handle) });
}

fn takeHandle(queue: *TestQueue) ?u64 {
    return @backingInt((queue.take(testing.allocator) orelse return null).job.handle);
}

test "servers take turns, and a silent one gets one request" {
    var queue = TestQueue{ .limit = 2 };
    defer queue.deinit(testing.allocator);
    for (1..4) |i| try addTestJob(&queue, "a", 1, i);
    for (4..7) |i| try addTestJob(&queue, "b", 1, i);
    try addTestJob(&queue, "a", 2, 7);

    try testing.expectEqual(1, takeHandle(&queue));
    const b = queue.take(testing.allocator).?;
    try testing.expectEqual(4, @backingInt(b.job.handle));
    try testing.expectEqual(7, takeHandle(&queue));
    try testing.expectEqual(null, takeHandle(&queue));

    b.server.answers += 1;
    try testing.expectEqual(5, takeHandle(&queue));
    try testing.expectEqual(null, takeHandle(&queue));
    queue.finished(testing.allocator, b.server);
    try testing.expectEqual(6, takeHandle(&queue));
}

test "a server that answers does not go before the others" {
    var queue = TestQueue{ .limit = 3 };
    defer queue.deinit(testing.allocator);
    for (1..4) |i| try addTestJob(&queue, "a", 1, i);
    for (4..6) |i| try addTestJob(&queue, "b", 1, i);
    for ([_]u64{ 1, 4, 2, 5, 3 }) |expected| {
        const turn = queue.take(testing.allocator).?;
        turn.server.answers += 1;
        try testing.expectEqual(expected, @backingInt(turn.job.handle));
    }
}

test "a server leaves the queue with its last request" {
    var queue = TestQueue{ .limit = 2 };
    defer queue.deinit(testing.allocator);
    try addTestJob(&queue, "a", 1, 1);
    try addTestJob(&queue, "a", 1, 2);
    try testing.expect(queue.cancel(testing.allocator, @fromBackingInt(1)));
    try testing.expect(!queue.cancel(testing.allocator, @fromBackingInt(1)));
    const turn = queue.take(testing.allocator).?;
    try testing.expectEqual(2, @backingInt(turn.job.handle));
    try testing.expectEqual(1, queue.servers.items.len);
    queue.finished(testing.allocator, turn.server);
    try testing.expectEqual(0, queue.servers.items.len);
}
