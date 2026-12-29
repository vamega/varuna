const std = @import("std");
const server = @import("server.zig");
const BodyStream = @import("body_stream.zig").BodyStream;
const preferences = @import("../daemon/preferences.zig");
const store = @import("../storage/torrent_store_writer.zig");
const Clock = @import("../runtime/clock.zig").Clock;

const log = @import("logging").scoped(.preferences);

const not_saved: server.Response = .{ .status = 503, .body = "{\"error\":\"Preferences took effect but could not be saved\"}" };

pub fn respond(manager: anytype, allocator: std.mem.Allocator, update: preferences.Update, body: []const u8, content_type: []const u8) server.Response {
    return respondPolicy(manager, allocator, update, &.{}, body, content_type);
}

pub fn respondPolicy(manager: anytype, allocator: std.mem.Allocator, update: preferences.Update, freeze: []const [20]u8, body: []const u8, content_type: []const u8) server.Response {
    const ticket = manager.savePreferencePolicy(update, freeze) catch |err| {
        log.warn("preferences took effect but could not be saved", .{ .reason = err });
        return not_saved;
    } orelse return .{ .body = body, .content_type = content_type };
    const writer = manager.store_writer.?;
    const walk = manager.allocator.create(SaveReply) catch return BodyStream.failure(error.OutOfMemory);
    walk.* = .{
        .allocator = manager.allocator,
        .writer = writer,
        .ticket = ticket,
        .deadline_ms = Clock.realClock().monotonicMs() + 6000,
        .body = body,
    };
    var response = BodyStream.respond(manager.allocator, allocator, walk);
    if (response.status == 200) response.content_type = content_type;
    if (response.stream) |stream| {
        stream.delay_ns = 10 * std.time.ns_per_ms;
        stream.finish_in_one = true;
    }
    return response;
}

/// Wait to promise persistence until the writer commits the settings.
/// The update still completes if the client disconnects.
const SaveReply = struct {
    allocator: std.mem.Allocator,
    writer: *store.TorrentStoreWriter,
    ticket: store.Ticket,
    deadline_ms: i64,
    body: []const u8,
    timed_out: bool = false,

    pub fn isShort(_: *const SaveReply) bool {
        return false;
    }

    pub fn next(self: *SaveReply, out: *std.Io.Writer) BodyStream.Error!bool {
        switch (self.writer.status(self.ticket)) {
            .waiting => {
                if (Clock.realClock().monotonicMs() < self.deadline_ms and !self.writer.isDiskFull()) return true;
                self.timed_out = true;
                return error.Rejected;
            },
            .rejected => return error.Rejected,
            .saved => {
                try out.writeAll(self.body);
                return false;
            },
        }
    }

    pub fn rejection(self: *SaveReply) server.Response {
        if (self.timed_out) return .{
            .status = 503,
            .body = "{\"error\":\"Preferences took effect and saving is still pending\"}",
        };
        return not_saved;
    }

    pub fn deinit(self: *SaveReply) void {
        self.allocator.destroy(self);
    }
};
