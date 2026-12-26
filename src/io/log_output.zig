//! The daemon's only log consumer. Each destination owns a queue and lends
//! at most one batch to the backend, even if the other destination stalls.
const std = @import("std");
const posix = @import("posix_compat");
const logging = @import("logging");
const ifc = @import("io_interface.zig");
const Output = @This();

const stderr = 2;
const capacity = 128;
const Atomic = std.atomic.Value;
const Slot = struct {
    ready: Atomic(bool) = .init(false),
    len: usize = 0,
    data: [logging.line_size]u8 = undefined,
};

/// Producers reserve a slot, copy the record, then publish it. The loop
/// never waits on a preempted producer or holds a lock across an IO call.
const Queue = struct {
    slots: [capacity]Slot = @splat(.{}),
    head: Atomic(usize) = .init(0),
    tail: Atomic(usize) = .init(0),
    lost: Atomic(u64) = .init(0),

    fn push(q: *Queue, line: []const u8) void {
        var t = q.tail.load(.monotonic);
        while (true) {
            if (t -% q.head.load(.acquire) >= capacity) {
                // Another producer may have published and the consumer
                // advanced past our old tail while we were descheduled.
                const latest = q.tail.load(.monotonic);
                if (latest != t) {
                    t = latest;
                    continue;
                }
                _ = q.lost.fetchAdd(1, .monotonic);
                return;
            }
            t = q.tail.cmpxchgWeak(t, t +% 1, .monotonic, .monotonic) orelse break;
        }
        const slot = &q.slots[t % capacity];
        @memcpy(slot.data[0..line.len], line);
        slot.len = line.len;
        slot.ready.store(true, .release);
    }

    fn take(q: *Queue, buf: []u8) usize {
        var h = q.head.load(.monotonic);
        var n: usize = 0;
        while (n + logging.line_size <= buf.len) {
            const slot = &q.slots[h % capacity];
            if (!slot.ready.load(.acquire)) break;
            @memcpy(buf[n..][0..slot.len], slot.data[0..slot.len]);
            n += slot.len;
            slot.ready.store(false, .monotonic);
            h +%= 1;
        }
        if (n != 0) q.head.store(h, .release);
        return n;
    }
};

const Notice = struct { file: bool, reason: anyerror, unwritten: usize, queued: usize, dropped: u64 };

const Stream = struct {
    queue: Queue = .{},
    batch: [32 * 1024]u8 = undefined,
    pos: usize = 0,
    end: usize = 0,
    fd: posix.fd_t = -1,
    completion: ifc.Completion = .{},
    pending: bool = false,
    failure: ?anyerror = null,
    disabled: Atomic(bool) = .init(false),
    // Keep a sink failure visible even if its surviving peer has a full
    // queue. Only the consumer touches this field.
    notice: ?Notice = null,

    fn fill(s: *Stream, format: logging.Format) void {
        if (s.pos != s.end) return;
        s.pos = 0;
        s.end = 0;
        if (s.notice) |notice| {
            s.end = logging.encode(s.batch[0..logging.line_size], format, logging.nowMs(), .@"error", "logging", "log write failed", .{
                .destination = if (notice.file) "file" else "console",
                .reason = notice.reason,
                .unwritten_bytes = notice.unwritten,
                .queued = notice.queued,
                .dropped = notice.dropped,
            }).len;
            s.notice = null;
        }
        const lost = s.queue.lost.swap(0, .monotonic);
        if (lost != 0) {
            // Bypass both level filtering and the full producer queue.
            s.end += logging.encode(s.batch[s.end..][0..logging.line_size], format, logging.nowMs(), .warn, "logging", "log queue full", .{
                .destination = if (s.fd == stderr) "console" else "file",
                .dropped = lost,
            }).len;
        }
        s.end += s.queue.take(s.batch[s.end..]);
    }

    fn submit(s: *Stream, io: anytype, format: logging.Format) !void {
        if (s.pending or s.disabled.load(.monotonic)) return;
        s.fill(format);
        if (s.end == 0) return;
        try io.write(.{
            .fd = s.fd,
            .buf = s.batch[s.pos..s.end],
            .offset = ifc.WriteOp.stream,
            .stream_timeout_ms = if (s.fd == stderr) 1000 else 0,
        }, &s.completion, s, written);
        s.pending = true;
    }

    fn written(ud: ?*anyopaque, _: *ifc.Completion, result: ifc.Result) ifc.CallbackAction {
        const s: *Stream = @ptrCast(@alignCast(ud.?));
        s.pending = false;
        const n = result.write catch |err| {
            s.failure = err;
            return .disarm;
        };
        if (n == 0) s.failure = error.NoProgress;
        s.pos += n;
        return .disarm;
    }
};

streams: [2]?*Stream = .{ null, null },
format: logging.Format,
file_fd: ?posix.fd_t = null,
finished: bool = false,
failed: bool = false,
control: ifc.Completion = .{},
result: ?ifc.Result = null,

pub fn init(allocator: std.mem.Allocator, format: logging.Format, console: bool, file: bool) !Output {
    var out: Output = .{ .format = format };
    errdefer out.deinit(allocator);
    for ([_]bool{ console, file }, &out.streams, 0..) |enabled, *stream, i| {
        if (!enabled) continue;
        const s = try allocator.create(Stream);
        s.* = .{ .fd = if (i == 0) stderr else -1 };
        stream.* = s;
    }
    return out;
}

pub fn deinit(out: *Output, allocator: std.mem.Allocator) void {
    // If startup failed before the backend came up, surface the buffered
    // diagnostics once on stderr, even if the user requested only a file.
    if (!out.finished) {
        if (out.streams[0] orelse out.streams[1]) |s| {
            while (true) {
                s.fill(out.format);
                if (s.end == 0) break;
                logging.console(s.batch[s.pos..s.end]);
                s.pos = s.end;
            }
        }
    }
    for (out.streams) |stream| if (stream) |s| allocator.destroy(s);
}

pub fn sink(out: *Output) logging.Sink {
    return .{ .context = out, .send = send };
}

fn send(context: *anyopaque, line: []const u8) void {
    const out: *Output = @ptrCast(@alignCast(context));
    for (out.streams) |stream| if (stream) |s| {
        if (!s.disabled.load(.monotonic)) s.queue.push(line);
    };
}

fn done(ud: ?*anyopaque, _: *ifc.Completion, result: ifc.Result) ifc.CallbackAction {
    const out: *Output = @ptrCast(@alignCast(ud.?));
    out.result = result;
    return .disarm;
}

fn wait(out: *Output, io: anytype) !ifc.Result {
    while (out.result == null) try io.tick(1);
    defer out.result = null;
    return out.result.?;
}

/// Once at startup, before accepting requests.
pub fn open(out: *Output, io: anytype, path: [:0]const u8) !void {
    try io.openat(.{
        .dir_fd = posix.AT.FDCWD,
        .path = path,
        .flags = .{ .ACCMODE = .WRONLY, .CREAT = true, .APPEND = true, .CLOEXEC = true, .NOFOLLOW = true, .NONBLOCK = true },
        .mode = 0o600,
    }, &out.control, out, done);
    const fd = try (try out.wait(io)).openat;
    out.file_fd = fd;
    out.streams[1].?.fd = fd;
}

/// Called once per turn, after the transfer submissions. Completions only
/// advance a cursor so a burst of logs cannot monopolise dispatch.
pub fn pump(out: *Output, io: anytype) void {
    for (out.streams, 0..) |stream, i| {
        const s = stream orelse continue;
        if (s.failure == null) s.submit(io, out.format) catch |err| {
            s.failure = err;
        };
        if (s.failure) |err| {
            s.failure = null;
            const notice: Notice = .{
                .file = s.fd != stderr,
                .reason = err,
                .unwritten = s.end - s.pos,
                .queued = s.queue.tail.load(.monotonic) -% s.queue.head.load(.monotonic),
                .dropped = s.queue.lost.swap(0, .monotonic),
            };
            if (out.streams[1 - i] == null and s.fd != stderr) {
                // File-only configuration. Replay the unfinished record
                // from its start and keep delivering to the emergency sink.
                s.fd = stderr;
                s.pos = if (std.mem.lastIndexOfScalar(u8, s.batch[0..s.pos], '\n')) |last| last + 1 else 0;
                s.notice = notice;
                continue;
            }
            s.disabled.store(true, .release);
            if (out.streams[1 - i]) |other| {
                if (!other.disabled.load(.acquire)) {
                    other.notice = notice;
                    continue;
                }
            }
            out.failed = true;
        }
    }
}

/// Workers are joined and transfer callbacks retired. Retain ownership of
/// all batches through their final completions, then close only our file.
pub fn finish(out: *Output, io: anytype) !void {
    out.finished = true;
    while (true) {
        out.pump(io);
        var pending = false;
        var more = false;
        for (out.streams) |stream| if (stream) |s| {
            if (s.disabled.load(.acquire)) continue;
            pending = pending or s.pending;
            more = more or s.notice != null or s.pos != s.end or s.queue.head.load(.monotonic) != s.queue.tail.load(.monotonic);
        };
        if (pending) try io.tick(1) else if (!more) break;
    }
    if (out.file_fd) |fd| {
        try io.close(.{ .fd = fd }, &out.control, out, done);
        try (try out.wait(io)).close;
        out.file_fd = null;
    }
}

const SimIO = @import("sim_io.zig").SimIO;
const testing = std.testing;

test "structured logging appends short writes and drains both destinations before close" {
    var io = try SimIO.init(testing.allocator, .{});
    defer io.deinit();
    try io.setFileBytes(stderr, "");
    for (0..2) |_| {
        var out = try init(testing.allocator, .logfmt, true, true);
        defer out.deinit(testing.allocator);
        try out.open(&io, "/events");
        try io.setFdFault(out.file_fd.?, .{ .max_write = 3 });
        var line = "msg=first\n".*;
        send(&out, &line);
        @memset(&line, '!');
        out.pump(&io);
        send(&out, "msg=second\n");
        try out.finish(&io);
        try testing.expect(!out.failed);
        try testing.expectEqual(0, io.open_fds.count());
    }
    const expected = "msg=first\nmsg=second\nmsg=first\nmsg=second\n";
    var bytes: [100]u8 = undefined;
    const file = io.path_file_state.getPtr("/events").?;
    try testing.expectEqualStrings(expected, bytes[0..file.readUnion(0, &bytes)]);
    const terminal = io.file_state.getPtr(stderr).?;
    try testing.expectEqualStrings(expected, bytes[0..terminal.readUnion(0, &bytes)]);
}

test "structured logging reports every overflow even without another producer" {
    var io = try SimIO.init(testing.allocator, .{});
    defer io.deinit();
    try io.setFileBytes(stderr, "");
    var out = try init(testing.allocator, .json, true, false);
    defer out.deinit(testing.allocator);
    for (0..capacity + 7) |_| send(&out, "{}\n");
    try out.finish(&io);
    const terminal = io.file_state.getPtr(stderr).?;
    var buf: [2048]u8 = undefined;
    const bytes = buf[0..terminal.readUnion(0, &buf)];
    try testing.expectEqual(capacity, std.mem.count(u8, bytes, "{}\n"));
    try testing.expectEqual(1, std.mem.count(u8, bytes, "\"dropped\":7"));
}

test "structured logging falls back to stderr when a file stops accepting writes" {
    for ([_]bool{ true, false }) |dual| {
        var io = try SimIO.init(testing.allocator, .{});
        defer io.deinit();
        try io.setFileBytes(stderr, "");
        var out = try init(testing.allocator, .logfmt, dual, true);
        defer out.deinit(testing.allocator);
        try out.open(&io, "/events");
        try io.setFdFault(out.file_fd.?, .{ .write = error.NoSpaceLeft });
        send(&out, "msg=important\n");
        try out.finish(&io);
        try testing.expect(!out.failed);
        const terminal = io.file_state.getPtr(stderr).?;
        var buf: [1024]u8 = undefined;
        const bytes = buf[0..terminal.readUnion(0, &buf)];
        try testing.expectEqual(1, std.mem.count(u8, bytes, "msg=important\n"));
        try testing.expectEqual(1, std.mem.count(u8, bytes, "destination=file reason=NoSpaceLeft"));
    }
}

test "structured logging preserves types, escapes wire text and marks oversized fields" {
    var buf: [logging.line_size]u8 = undefined;
    const fields = .{ .torrent_id = 12, .good = true, .reason = error.NoSpaceLeft, .name = "a =\"b\\c\n\x1b", .bad = "\xff", .big = @as([logging.line_size]u8, @splat(120)) };
    const json = logging.encode(&buf, .json, 123, .warn, "test", "piece failed", fields);
    try std.testing.expectEqual(1, std.mem.countScalar(u8, json, '\n'));
    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, json, .{});
    defer parsed.deinit();
    const obj = parsed.value.object;
    try std.testing.expectEqual(12, obj.get("torrent_id").?.integer);
    try std.testing.expect(obj.get("good").?.bool and obj.get("truncated").?.bool);
    try std.testing.expect(!obj.contains("big"));
    try std.testing.expectEqualStrings(fields.name, obj.get("name").?.string);
    try std.testing.expectEqualStrings("NoSpaceLeft", obj.get("reason").?.string);
    try std.testing.expectEqualStrings(
        "ts_ms=123 level=warn scope=test msg=\"piece failed\" torrent_id=12 good=true reason=NoSpaceLeft name=\"a =\\\"b\\\\c\\n\\u001b\" bad=\"\\u00ff\" truncated=true\n",
        logging.encode(&buf, .logfmt, 123, .warn, "test", "piece failed", fields),
    );
}

test "structured logging filters before delivery and reports a zero write to a full surviving queue" {
    var io = try SimIO.init(testing.allocator, .{});
    defer io.deinit();
    try io.setFileBytes(stderr, "");
    var out = try init(testing.allocator, .logfmt, true, true);
    defer out.deinit(testing.allocator);
    try out.open(&io, "/events");
    try io.setFdFault(out.file_fd.?, .{ .max_write = 0 });
    logging.configure(.{ .level = .warn }, out.sink());
    defer logging.configure(.{}, null);
    const log = logging.scoped(.test_sink);
    log.debug("hidden", .{});
    log.info("hidden", .{});
    log.err("visible", .{ .code = 42 });
    out.pump(&io);
    for (0..capacity) |_| log.warn("warning", .{});
    try out.finish(&io);
    const terminal = io.file_state.getPtr(stderr).?;
    var buf: [16384]u8 = undefined;
    const bytes = buf[0..terminal.readUnion(0, &buf)];
    try testing.expectEqual(0, std.mem.count(u8, bytes, "hidden"));
    try testing.expectEqual(1, std.mem.count(u8, bytes, "msg=visible code=42"));
    try testing.expectEqual(capacity, std.mem.count(u8, bytes, "msg=warning"));
    try testing.expectEqual(1, std.mem.count(u8, bytes, "destination=file reason=NoProgress"));
}
