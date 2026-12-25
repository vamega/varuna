//! A reply that is made in parts, so that a list of all torrents neither has to
//! fit into the memory of a request nor holds up the event loop. The server
//! asks for the next part when the last one is sent, or on the next pass of the
//! event loop if it is still collecting a chunk to send.

const std = @import("std");
const server = @import("server.zig");

pub const BodyStream = struct {
    allocator: std.mem.Allocator,
    /// The part that is made or sent.
    out: std.Io.Writer.Allocating,
    walk: *anyopaque,
    vtable: *const VTable,
    /// Whether `out` holds the last part.
    done: bool = false,
    /// Pause before asking again when the producer yielded an empty part.
    delay_ns: u64 = 0,
    /// This producer writes the entire body at once after a wait.
    finish_in_one: bool = false,
    /// Producers that need no timed wait may keep small parts in `out` across
    /// yields. A completed body or a chunk at least this large is ready to send.
    min_chunk_bytes: usize = 1,

    pub const Error = error{ OutOfMemory, WriteFailed, InvalidSortKey, Rejected };

    const VTable = struct {
        next: *const fn (*anyopaque, *std.Io.Writer) Error!bool,
        deinit: *const fn (*anyopaque) void,
        rejection: *const fn (*anyopaque) server.Response,
    };

    /// How much a part may hold and how many torrents it may look at before it
    /// must end. Both take about a millisecond.
    pub const part_bytes = 128 * 1024;
    pub const part_torrents = 512;

    /// Takes over `walk`, which has these functions:
    ///   - `next(*Walk, *std.Io.Writer) Error!bool` adds a part, which may be
    ///     empty, and returns whether there is more
    ///   - `deinit(*Walk) void` also frees the walk itself
    ///   - `isShort(*const Walk) bool`: whether all parts together are short
    ///   - `min_chunk_bytes`, optional: flush threshold for an unfinished body
    ///   - `rejection(*Walk) Response`, if `next` returns `error.Rejected`: the
    ///     reply, which must not use memory of the walk
    /// A reply that one part holds becomes an ordinary one. A walk may end a part
    /// between two stages, but those of a short one are made together.
    pub fn respond(allocator: std.mem.Allocator, request_allocator: std.mem.Allocator, walk: anytype) server.Response {
        const self = allocator.create(BodyStream) catch {
            walk.deinit();
            return failure(error.OutOfMemory);
        };
        const Walk = @TypeOf(walk.*);
        self.* = .{
            .allocator = allocator,
            .out = .init(allocator),
            .walk = walk,
            .vtable = vtableOf(Walk),
            .min_chunk_bytes = if (@hasDecl(Walk, "min_chunk_bytes")) Walk.min_chunk_bytes else 1,
        };
        const is_short = walk.isShort();
        while (true) {
            self.next() catch |err| {
                const response = self.failureOf(err);
                self.deinit();
                return response;
            };
            if (self.done or !is_short or self.out.written().len >= part_bytes) break;
        }
        if (!self.done) return .{ .stream = self };
        defer self.deinit();
        const body = request_allocator.dupe(u8, self.out.written()) catch return failure(error.OutOfMemory);
        return .{ .body = body, .owned_body = body };
    }

    pub fn failure(err: Error) server.Response {
        return switch (err) {
            error.InvalidSortKey => .{ .status = 400, .body = "{\"error\":\"invalid sort\"}" },
            error.OutOfMemory, error.WriteFailed, error.Rejected => .{ .status = 500, .body = "{\"error\":\"internal\"}" },
        };
    }

    /// The reply when `next` has failed before anything was sent.
    pub fn failureOf(self: *BodyStream, err: Error) server.Response {
        return if (err == error.Rejected) self.vtable.rejection(self.walk) else failure(err);
    }

    pub fn deinit(self: *BodyStream) void {
        self.vtable.deinit(self.walk);
        self.out.deinit();
        self.allocator.destroy(self);
    }

    pub fn next(self: *BodyStream) Error!void {
        self.done = !try self.vtable.next(self.walk, &self.out.writer);
    }

    /// The rest of the body at once, for a caller that has no event loop.
    pub fn readAll(self: *BodyStream, allocator: std.mem.Allocator) Error![]u8 {
        while (!self.done) try self.next();
        return allocator.dupe(u8, self.out.written());
    }

    fn vtableOf(comptime Walk: type) *const VTable {
        const functions = struct {
            fn makePart(walk: *anyopaque, out: *std.Io.Writer) Error!bool {
                return Walk.next(@ptrCast(@alignCast(walk)), out);
            }
            fn free(walk: *anyopaque) void {
                Walk.deinit(@ptrCast(@alignCast(walk)));
            }
            fn rejection(walk: *anyopaque) server.Response {
                if (!@hasDecl(Walk, "rejection")) unreachable;
                return Walk.rejection(@ptrCast(@alignCast(walk)));
            }
            const table: VTable = .{ .next = makePart, .deinit = free, .rejection = rejection };
        };
        return &functions.table;
    }
};
