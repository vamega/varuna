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
const Level = logging.Level;
const Counters = std.EnumArray(Level, Atomic(u64));
const Counts = std.EnumArray(Level, u64);

pub const ByLevel = struct {
    debug: u64,
    info: u64,
    warn: u64,
    @"error": u64,

    fn read(counters: *const Counters) ByLevel {
        var result: ByLevel = undefined;
        inline for (comptime std.enums.values(Level)) |level| {
            @field(result, @tagName(level)) = counters.getPtrConst(level).load(.monotonic);
        }
        return result;
    }

    fn from(values: Counts) ByLevel {
        var result: ByLevel = undefined;
        inline for (comptime std.enums.values(Level)) |level| {
            @field(result, @tagName(level)) = values.get(level);
        }
        return result;
    }

    fn total(self: ByLevel) u64 {
        return self.debug +% self.info +% self.warn +% self.@"error";
    }

    fn minus(self: ByLevel, previous: Counts) ByLevel {
        var result: ByLevel = undefined;
        inline for (comptime std.enums.values(Level)) |level| {
            @field(result, @tagName(level)) = @field(self, @tagName(level)) -% previous.get(level);
        }
        return result;
    }
};

/// Reserve space at admission, without displacing published records or
/// changing their order. The final eight slots are exclusively for errors.
const limits = Counts.init(.{ .debug = 96, .info = 112, .warn = 120, .@"error" = capacity });

const Slot = struct {
    ready: Atomic(bool) = .init(false),
    level: Level = undefined,
    len: usize = 0,
    data: [logging.line_size]u8 = undefined,
};

/// Producers reserve a slot, copy the record, then publish it. The loop
/// never waits on a preempted producer or holds a lock across an IO call.
const Queue = struct {
    slots: [capacity]Slot = @splat(.{}),
    head: Atomic(usize) = .init(0),
    tail: Atomic(usize) = .init(0),
    high_water: Atomic(usize) = .init(0),
    lost: Counters = .initFill(.init(0)),
    reported: Counts = .initFill(0),

    fn push(q: *Queue, level: Level, line: []const u8) void {
        var t = q.tail.load(.monotonic);
        while (true) {
            const depth = t -% q.head.load(.acquire);
            if (depth >= limits.get(level)) {
                // Another producer may have published and the consumer
                // advanced past our old tail while we were descheduled.
                const latest = q.tail.load(.monotonic);
                if (latest != t) {
                    t = latest;
                    continue;
                }
                _ = q.lost.getPtr(level).fetchAdd(1, .monotonic);
                return;
            }
            if (q.tail.cmpxchgWeak(t, t +% 1, .monotonic, .monotonic)) |latest| {
                t = latest;
                continue;
            }
            if (depth >= q.high_water.load(.monotonic)) _ = q.high_water.fetchMax(depth + 1, .monotonic);
            break;
        }
        const slot = &q.slots[t % capacity];
        @memcpy(slot.data[0..line.len], line);
        slot.level = level;
        slot.len = line.len;
        slot.ready.store(true, .release);
    }

    fn depthNow(q: *const Queue) usize {
        return q.tail.load(.monotonic) -% q.head.load(.monotonic);
    }

    // Only the consumer advances this cursor. Reading stats never changes it.
    fn unreported(q: *Queue) ByLevel {
        const now = ByLevel.read(&q.lost);
        const delta = now.minus(q.reported);
        inline for (comptime std.enums.values(Level)) |level| {
            q.reported.set(level, @field(now, @tagName(level)));
        }
        return delta;
    }

    fn take(q: *Queue, s: *Stream) void {
        var h = q.head.load(.monotonic);
        s.first = 0;
        s.count = 0;
        while (s.end + logging.line_size <= s.batch.len) {
            const slot = &q.slots[h % capacity];
            if (!slot.ready.load(.acquire)) break;
            @memcpy(s.batch[s.end..][0..slot.len], slot.data[0..slot.len]);
            s.end += slot.len;
            s.records[s.count] = .{ .level = slot.level, .end = @intCast(s.end) };
            s.count += 1;
            slot.ready.store(false, .monotonic);
            h +%= 1;
        }
        if (s.count != 0) q.head.store(h, .release);
    }
};

const Notice = struct { file: bool, reason: anyerror, unwritten: usize, queued: usize, dropped: ByLevel };

const Stream = struct {
    queue: Queue = .{},
    batch: [32 * 1024]u8 = undefined,
    // Keep boundaries until completion. Short writes may end in the middle
    // of a record, and stderr fallback may need to replay that record.
    records: [capacity]struct { level: Level, end: u16 } = undefined,
    first: usize = 0,
    count: usize = 0,
    delivered: Counts = .initFill(0),
    bytes_written: u64 = 0,
    write_failures: u64 = 0,
    last_error: ?anyerror = null,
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
                .dropped = notice.dropped.total(),
                .dropped_debug = notice.dropped.debug,
                .dropped_info = notice.dropped.info,
                .dropped_warn = notice.dropped.warn,
                .dropped_error = notice.dropped.@"error",
            }).len;
            s.notice = null;
        }
        const lost = s.queue.unreported();
        if (lost.total() != 0) {
            // Bypass both level filtering and the full producer queue.
            s.end += logging.encode(s.batch[s.end..][0..logging.line_size], format, logging.nowMs(), if (lost.@"error" != 0) .@"error" else .warn, "logging", "log queue full", .{
                .destination = if (s.fd == stderr) "console" else "file",
                .dropped = lost.total(),
                .dropped_debug = lost.debug,
                .dropped_info = lost.info,
                .dropped_warn = lost.warn,
                .dropped_error = lost.@"error",
            }).len;
        }
        s.queue.take(s);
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
        s.bytes_written +%= n;
        while (s.first < s.count and s.records[s.first].end <= s.pos) : (s.first += 1) {
            s.delivered.getPtr(s.records[s.first].level).* +%= 1;
        }
        return .disarm;
    }
};

offered: Counters = .initFill(.init(0)),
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

pub const Stats = struct {
    queue_capacity: usize = capacity,
    admission_limits: ByLevel = ByLevel.from(limits),
    offered_by_level: ByLevel,
    console: ?DestinationStats,
    file: ?DestinationStats,
};

pub const DestinationStats = struct {
    state: enum { healthy, fallback_stderr, failed },
    last_error: ?[]const u8,
    write_failures: u64,
    queue_depth: usize,
    queue_high_water: usize,
    pending_bytes: usize,
    write_in_flight: bool,
    bytes_written: u64,
    records_written: u64,
    overflow: u64,
    dropped: u64,
    dropped_by_level: ByLevel,

    fn snapshot(stream: ?*const Stream, offered: ByLevel) ?DestinationStats {
        const s = stream orelse return null;
        const disabled = s.disabled.load(.acquire);
        const overflow = ByLevel.read(&s.queue.lost);
        // After permanent failure nothing else can be delivered. Include
        // abandoned records and later attempts, without counting a replay
        // from a file to stderr as a loss.
        const lost = if (disabled) offered.minus(s.delivered) else overflow;
        const depth = if (disabled) 0 else s.queue.depthNow();
        return .{
            .state = if (disabled) .failed else if (s.last_error != null) .fallback_stderr else .healthy,
            .last_error = if (s.last_error) |err| @errorName(err) else null,
            .write_failures = s.write_failures,
            .queue_depth = depth,
            .queue_high_water = @max(depth, s.queue.high_water.load(.monotonic)),
            .pending_bytes = if (disabled) 0 else s.end - s.pos,
            .write_in_flight = s.pending,
            .bytes_written = s.bytes_written,
            .records_written = ByLevel.from(s.delivered).total(),
            .overflow = overflow.total(),
            .dropped = lost.total(),
            .dropped_by_level = lost,
        };
    }
};

/// Read on the event-loop thread. Producers can reserve slots during the
/// snapshot. No record bytes, log paths or mutable counters escape.
pub fn stats(out: *const Output) Stats {
    const offered = ByLevel.read(&out.offered);
    return .{
        .offered_by_level = offered,
        .console = DestinationStats.snapshot(out.streams[0], offered),
        .file = DestinationStats.snapshot(out.streams[1], offered),
    };
}

pub fn sink(out: *Output) logging.Sink {
    return .{ .context = out, .send = send };
}

fn send(context: *anyopaque, level: Level, line: []const u8) void {
    const out: *Output = @ptrCast(@alignCast(context));
    _ = out.offered.getPtr(level).fetchAdd(1, .monotonic);
    for (out.streams) |stream| if (stream) |s| {
        if (!s.disabled.load(.monotonic)) s.queue.push(level, line);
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
            s.write_failures += 1;
            s.last_error = err;
            const notice: Notice = .{
                .file = s.fd != stderr,
                .reason = err,
                .unwritten = s.end - s.pos,
                .queued = s.queue.depthNow(),
                .dropped = s.queue.unreported(),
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
            more = more or s.notice != null or s.pos != s.end or s.queue.depthNow() != 0;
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
        send(&out, .info, &line);
        @memset(&line, '!');
        out.pump(&io);
        send(&out, .info, "msg=second\n");
        try out.finish(&io);
        try testing.expect(!out.failed);
        const stats_after = out.stats();
        try testing.expectEqual(2, stats_after.file.?.records_written);
        try testing.expectEqual(2, stats_after.console.?.records_written);
        try testing.expectEqual("msg=first\nmsg=second\n".len, stats_after.file.?.bytes_written);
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
    for (0..capacity + 7) |_| send(&out, .@"error", "{}\n");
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
        send(&out, .info, "msg=important\n");
        try out.finish(&io);
        try testing.expect(!out.failed);
        const file = out.stats().file.?;
        try testing.expectEqualStrings("NoSpaceLeft", file.last_error.?);
        try testing.expectEqual(1, file.write_failures);
        if (dual) {
            try testing.expectEqual(.failed, file.state);
            try testing.expectEqual(1, file.dropped_by_level.info);
            try testing.expectEqual(1, out.stats().console.?.records_written);
        } else {
            try testing.expectEqual(.fallback_stderr, file.state);
            try testing.expectEqual(0, file.dropped);
            try testing.expectEqual(1, file.records_written);
            try testing.expect(out.stats().console == null);
        }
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
    for (0..capacity) |_| log.err("queued", .{});
    try out.finish(&io);
    const terminal = io.file_state.getPtr(stderr).?;
    var buf: [16384]u8 = undefined;
    const bytes = buf[0..terminal.readUnion(0, &buf)];
    const after = out.stats();
    try testing.expectEqual(0, after.offered_by_level.info);
    try testing.expectEqual(0, after.offered_by_level.debug);
    try testing.expectEqual(capacity + 1, after.file.?.dropped_by_level.@"error");
    try testing.expectEqual(0, after.file.?.overflow);
    try testing.expectEqual(0, after.console.?.dropped);
    try testing.expectEqual(0, std.mem.count(u8, bytes, "hidden"));
    try testing.expectEqual(1, std.mem.count(u8, bytes, "msg=visible code=42"));
    try testing.expectEqual(capacity, std.mem.count(u8, bytes, "msg=queued"));
    try testing.expectEqual(1, std.mem.count(u8, bytes, "destination=file reason=NoProgress"));
}

test "structured logging reserves slots for higher levels and reports only new losses" {
    var io = try SimIO.init(testing.allocator, .{ .pending_capacity = 4, .socket_capacity = 1 });
    defer io.deinit();
    try io.setFileBytes(stderr, "");
    var out = try init(testing.allocator, .json, true, false);
    defer out.deinit(testing.allocator);
    logging.configure(.{ .level = .debug, .format = .json }, out.sink());
    defer logging.configure(.{}, null);
    const log = logging.scoped(.priority);

    for (0..97) |_| log.debug("debug message", .{});
    try testing.expectEqual(96, out.stats().console.?.queue_depth);
    for (0..18) |_| log.info("info message", .{});
    try testing.expectEqual(112, out.stats().console.?.queue_depth);
    for (0..11) |_| log.warn("warning message", .{});
    try testing.expectEqual(120, out.stats().console.?.queue_depth);
    for (0..12) |_| log.err("error message", .{});
    const full = out.stats().console.?;
    try testing.expectEqual(128, full.queue_depth);
    try testing.expectEqual(10, full.dropped);
    try testing.expectEqualDeep(ByLevel{ .debug = 1, .info = 2, .warn = 3, .@"error" = 4 }, full.dropped_by_level);
    try testing.expectEqualDeep(full, out.stats().console.?);

    out.pump(&io);
    const writing = out.stats().console.?;
    try testing.expect(writing.write_in_flight and writing.pending_bytes != 0);
    try testing.expectEqual(0, writing.records_written);
    try testing.expectEqual(0, writing.queue_depth);
    for (0..97) |_| log.debug("second burst", .{});
    try out.finish(&io);
    const drained = out.stats().console.?;
    try testing.expectEqual(128, drained.queue_high_water);
    try testing.expectEqual(224, drained.records_written);
    try testing.expectEqual(11, drained.overflow);
    try testing.expectEqual(11, drained.dropped);
    try testing.expect(!drained.write_in_flight);
    try testing.expectEqual(0, drained.pending_bytes);

    const terminal = io.file_state.getPtr(stderr).?;
    var buf: [32768]u8 = undefined;
    const bytes = buf[0..terminal.readUnion(0, &buf)];
    try testing.expectEqual(2, std.mem.count(u8, bytes, "log queue full"));
    try testing.expectEqual(1, std.mem.count(u8, bytes, "\"dropped\":10,"));
    try testing.expectEqual(1, std.mem.count(u8, bytes, "\"dropped\":1,"));
    try testing.expectEqual(1, std.mem.count(u8, bytes, "\"dropped_error\":4"));
    try testing.expectEqual(96, std.mem.count(u8, bytes, "debug message"));
    try testing.expectEqual(16, std.mem.count(u8, bytes, "info message"));
    try testing.expectEqual(8, std.mem.count(u8, bytes, "warning message"));
    try testing.expectEqual(8, std.mem.count(u8, bytes, "error message"));
    try testing.expectEqual(96, std.mem.count(u8, bytes, "second burst"));
}

test "structured logging distinguishes a short write from a lost record after failure" {
    var io = try SimIO.init(testing.allocator, .{ .pending_capacity = 4, .socket_capacity = 1 });
    defer io.deinit();
    try io.setFileBytes(stderr, "");
    var out = try init(testing.allocator, .logfmt, true, false);
    defer out.deinit(testing.allocator);
    try io.setFdFault(stderr, .{ .max_write = 6 });
    send(&out, .warn, "sent\n");
    send(&out, .@"error", "partial\n");
    out.pump(&io);
    try io.tick(1);
    try testing.expectEqual(1, out.stats().console.?.records_written);
    try io.setFdFault(stderr, .{ .write = error.BrokenPipe });
    out.pump(&io);
    try io.tick(1);
    send(&out, .debug, "queued\n");
    out.pump(&io);
    try testing.expect(out.failed);
    send(&out, .info, "after failure\n");
    try out.finish(&io);
    const dest = out.stats().console.?;
    try testing.expectEqual(.failed, dest.state);
    try testing.expectEqualStrings("BrokenPipe", dest.last_error.?);
    try testing.expectEqual(6, dest.bytes_written);
    try testing.expectEqual(1, dest.records_written);
    try testing.expectEqual(0, dest.overflow);
    try testing.expectEqual(3, dest.dropped);
    try testing.expectEqualDeep(ByLevel{ .debug = 1, .info = 1, .warn = 0, .@"error" = 1 }, dest.dropped_by_level);
}
