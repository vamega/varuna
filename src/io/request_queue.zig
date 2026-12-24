//! Requests that wait for their turn, by server. The tracker executors use it,
//! so that a server that is down holds up nobody but itself:
//!
//! - Each server has its own line, and the servers take turns.
//! - A server that has not answered yet gets one request first. Once it
//!   answers it gets up to `limit`.
//! - When a server cannot be reached, all that wait for it fail at once.
//! - When it can be reached but does not answer, that may be about this one
//!   torrent. So a few others are tried, and then the rest fail too.
//! - Requests with the same `order` go to a server one after the other, as they
//!   came: the next one starts when the one before has ended. Over two
//!   connections a server could see them the other way round.
//!
//! Only the thread of the event loop uses this.

const std = @import("std");

/// `Job` has a `handle`, which is an enum of u64, and an `order`, which is a u64.
/// 0 is no order.
pub fn RequestQueueOf(comptime Job: type) type {
    return struct {
        const Self = @This();

        servers: std.ArrayList(*Server) = .empty,
        /// Whose turn it is.
        next: usize = 0,
        waiting: std.AutoHashMapUnmanaged(u64, *Entry) = .empty,
        /// Requests at a time for one server.
        limit: u16,
        /// The requests with an order that servers have got.
        running: std.ArrayList(Running) = .empty,

        const Running = struct { server: *Server, order: u64 };

        pub const Server = struct {
            host: []u8,
            port: u16,
            line: std.DoublyLinkedList = .{},
            /// Requests that it has got. They keep it in the queue.
            active: u16 = 0,
            /// Signs of life since it came into the queue.
            answers: u32 = 0,
            /// Requests without an answer since the last sign of life.
            unanswered: u16 = 0,

            pub fn answered(self: *Server) void {
                self.answers +%= 1;
                self.unanswered = 0;
            }

            /// A request got no answer. True if those that wait for the server
            /// need not try.
            pub fn notAnswered(self: *Server) bool {
                self.unanswered += 1;
                return self.unanswered >= max_unanswered;
            }

            /// One that has shown no life gets few at a time, because each of
            /// them holds a slot until it times out.
            fn room(self: *const Server, limit: u16) u16 {
                if (self.answers > 0) return limit;
                return if (self.unanswered > 0) @min(limit, max_unanswered - 1) else 1;
            }
        };

        const max_unanswered = 3;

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
            self.running.deinit(allocator);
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
                if (server.active >= server.room(self.limit)) continue;
                const entry = self.firstReady(server) orelse continue;
                if (entry.job.order != 0) self.running.append(allocator, .{ .server = server, .order = entry.job.order }) catch return null;
                const job = self.remove(allocator, entry);
                server.active += 1;
                self.next = at + 1;
                return .{ .job = job, .server = server };
            }
            return null;
        }

        fn firstReady(self: *const Self, server: *Server) ?*Entry {
            var next = server.line.first;
            while (next) |node| : (next = node.next) {
                const entry: *Entry = @fieldParentPtr("node", node);
                if (entry.job.order == 0) return entry;
                for (self.running.items) |other| {
                    if (other.server == server and other.order == entry.job.order) break;
                } else return entry;
            }
            return null;
        }

        fn remove(self: *Self, allocator: std.mem.Allocator, entry: *Entry) Job {
            const job = entry.job;
            entry.server.line.remove(&entry.node);
            _ = self.waiting.remove(key(&job));
            allocator.destroy(entry);
            return job;
        }

        /// The first request that waits for this server. A server that is down
        /// gets rid of its line with this.
        pub fn takeFrom(self: *Self, allocator: std.mem.Allocator, server: *Server) ?Job {
            return self.remove(allocator, @fieldParentPtr("node", server.line.first orelse return null));
        }

        /// The server has one request less. After this it may be gone.
        pub fn finished(self: *Self, allocator: std.mem.Allocator, server: *Server, order: u64) void {
            if (order != 0) for (self.running.items, 0..) |other, i| {
                if (other.server != server or other.order != order) continue;
                _ = self.running.swapRemove(i);
                break;
            };
            server.active -= 1;
            self.dropIfUnused(allocator, server);
        }

        /// The request with this handle, if it waits here. Now it does not.
        pub fn cancel(self: *Self, allocator: std.mem.Allocator, handle: @FieldType(Job, "handle")) ?Job {
            const entry = self.waiting.get(@backingInt(handle)) orelse return null;
            const server = entry.server;
            const job = self.remove(allocator, entry);
            self.dropIfUnused(allocator, server);
            return job;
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
const TestJob = struct { handle: enum(u64) { _ }, order: u64 = 0 };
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

    b.server.answered();
    try testing.expectEqual(5, takeHandle(&queue));
    try testing.expectEqual(null, takeHandle(&queue));
    queue.finished(testing.allocator, b.server, 0);
    try testing.expectEqual(6, takeHandle(&queue));
}

test "a server that answers does not go before the others" {
    var queue = TestQueue{ .limit = 3 };
    defer queue.deinit(testing.allocator);
    for (1..4) |i| try addTestJob(&queue, "a", 1, i);
    for (4..6) |i| try addTestJob(&queue, "b", 1, i);
    for ([_]u64{ 1, 4, 2, 5, 3 }) |expected| {
        const turn = queue.take(testing.allocator).?;
        turn.server.answered();
        try testing.expectEqual(expected, @backingInt(turn.job.handle));
    }
}

test "a server leaves the queue with its last request" {
    var queue = TestQueue{ .limit = 2 };
    defer queue.deinit(testing.allocator);
    try addTestJob(&queue, "a", 1, 1);
    try addTestJob(&queue, "a", 1, 2);
    try testing.expect(queue.cancel(testing.allocator, @fromBackingInt(1)) != null);
    try testing.expect(queue.cancel(testing.allocator, @fromBackingInt(1)) == null);
    const turn = queue.take(testing.allocator).?;
    try testing.expectEqual(2, @backingInt(turn.job.handle));
    try testing.expectEqual(1, queue.servers.items.len);
    queue.finished(testing.allocator, turn.server, 0);
    try testing.expectEqual(0, queue.servers.items.len);
}

test "requests with the same order go to a server one after the other" {
    var queue = TestQueue{ .limit = 3 };
    defer queue.deinit(testing.allocator);
    for ([_]struct { []const u8, u64, u64 }{
        .{ "a", 1, 7 }, .{ "a", 2, 7 }, .{ "b", 3, 7 }, .{ "a", 4, 7 }, .{ "a", 5, 8 },
    }) |job| try queue.add(testing.allocator, job[0], 1, &.{ .handle = @fromBackingInt(job[1]), .order = job[2] });

    const first = queue.take(testing.allocator).?;
    first.server.answered();
    try testing.expectEqual(1, @backingInt(first.job.handle));
    // Another server does not wait for this one, nor does another order.
    try testing.expectEqual(3, takeHandle(&queue));
    try testing.expectEqual(5, takeHandle(&queue));
    try testing.expectEqual(null, takeHandle(&queue));
    for ([_]u64{ 2, 4 }) |expected| {
        queue.finished(testing.allocator, first.server, 7);
        try testing.expectEqual(expected, takeHandle(&queue));
        try testing.expectEqual(null, takeHandle(&queue));
    }
}
