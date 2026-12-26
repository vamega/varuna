//! The daemon's only log consumer. Each destination owns a queue and lends
//! at most one batch to the backend, even if another destination stalls.
const std = @import("std");
const Clock = @import("clock.zig").Clock;
const posix = @import("posix_compat");
const net = @import("net_compat");
const bound_socket = @import("bound_socket.zig");
const logging = @import("logging");
const ifc = @import("io_interface.zig");
const Output = @This();

const stderr = 2;
const Destination = enum { console, file, journal };
const destinations = std.enums.values(Destination);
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
        while (s.end + logging.line_size <= s.batch.len) {
            const slot = &q.slots[h % capacity];
            if (!slot.ready.load(.acquire)) break;
            @memcpy(s.batch[s.end..][0..slot.len], slot.data[0..slot.len]);
            s.end += slot.len;
            s.records[s.count] = .{ .level = slot.level, .end = @intCast(s.end) };
            s.count += 1;
            slot.ready.store(false, .monotonic);
            h +%= 1;
            if (s.journal != .off) break;
        }
        if (s.count != 0) q.head.store(h, .release);
    }
};

const Notice = struct { destination: Destination, reason: anyerror, unwritten: usize, queued: usize, dropped: ByLevel, retrying: bool };

const Stream = struct {
    destination: Destination,
    journal: logging.Journal = .off,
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
    notices: [destinations.len]?Notice = @splat(null),
    sent_loss_notice: bool = false,

    fn hasNotices(s: *const Stream) bool {
        for (s.notices) |notice| if (notice != null) return true;
        return false;
    }

    fn appendNotice(s: *Stream, format: logging.Format, level: Level, msg: []const u8, fields: anytype) void {
        const buf = s.batch[s.end..][0..logging.line_size];
        const ms = logging.nowMs();
        const encoded = if (s.journal != .off)
            logging.encodeJournal(buf, s.journal, ms, level, "logging", msg, fields)
        else
            logging.encode(buf, format, ms, level, "logging", msg, fields);
        s.end += encoded.len;
    }

    fn fill(s: *Stream, format: logging.Format) void {
        if (s.pos != s.end) return;
        s.pos = 0;
        s.end = 0;
        s.first = 0;
        s.count = 0;
        for (&s.notices) |*pending_notice| {
            const notice = pending_notice.* orelse continue;
            s.appendNotice(format, .@"error", "log write failed", .{
                .destination = notice.destination,
                .reason = notice.reason,
                .retrying = notice.retrying,
                .unwritten_bytes = notice.unwritten,
                .queued = notice.queued,
                .dropped = notice.dropped.total(),
                .dropped_debug = notice.dropped.debug,
                .dropped_info = notice.dropped.info,
                .dropped_warn = notice.dropped.warn,
                .dropped_error = notice.dropped.@"error",
            });
            pending_notice.* = null;
            if (s.journal != .off) return;
        }
        // A continuously overflowing journal still has to drain real records.
        if (s.sent_loss_notice) {
            s.sent_loss_notice = false;
            s.queue.take(s);
            if (s.count != 0) return;
        }
        const lost = s.queue.unreported();
        if (lost.total() != 0) {
            // Bypass both level filtering and the full producer queue.
            s.appendNotice(format, if (lost.@"error" != 0) .@"error" else .warn, "log queue full", .{
                .destination = s.destination,
                .dropped = lost.total(),
                .dropped_debug = lost.debug,
                .dropped_info = lost.info,
                .dropped_warn = lost.warn,
                .dropped_error = lost.@"error",
            });
            if (s.journal != .off) {
                s.sent_loss_notice = true;
                return;
            }
        }
        s.queue.take(s);
    }

    fn submit(s: *Stream, io: anytype, format: logging.Format) !void {
        if (s.pending or s.disabled.load(.monotonic)) return;
        s.fill(format);
        if (s.end == 0) return;
        // A connected SOCK_DGRAM write is one atomic datagram. Use the
        // same bounded wait as stderr. Keep its buffer alive through the CQE.
        s.pending = true;
        errdefer s.pending = false;
        try io.write(.{
            .fd = s.fd,
            .buf = s.batch[s.pos..s.end],
            .offset = ifc.WriteOp.stream,
            .stream_timeout_ms = if (s.fd == stderr or s.journal != .off) 1000 else 0,
        }, &s.completion, s, written);
    }

    fn written(ud: ?*anyopaque, _: *ifc.Completion, result: ifc.Result) ifc.CallbackAction {
        const s: *Stream = @ptrCast(@alignCast(ud.?));
        s.pending = false;
        const n = result.write catch |err| {
            s.failure = err;
            return .disarm;
        };
        if (n == 0) {
            s.failure = error.NoProgress;
            return .disarm;
        }
        if (s.journal != .off and n != s.end) {
            // Sending a suffix would turn it into a separate journal entry.
            s.failure = error.ShortDatagram;
            return .disarm;
        }
        s.pos += n;
        s.bytes_written +%= n;
        while (s.first < s.count and s.records[s.first].end <= s.pos) : (s.first += 1) {
            s.delivered.getPtr(s.records[s.first].level).* +%= 1;
        }
        return .disarm;
    }
};

offered: Counters = .initFill(.init(0)),
streams: [destinations.len]?*Stream = @splat(null),
format: logging.Format,
journal: logging.Journal,
journal_fd: ?posix.fd_t = null,
journal_address: net.Address = undefined,
retry: Retry = .{},
file_fd: ?posix.fd_t = null,
finished: bool = false,
failed: bool = false,
control: ifc.Completion = .{},
control_pending: bool = false,
result: ?ifc.Result = null,

pub fn hasPendingOperations(out: *const Output) bool {
    if (out.control_pending) return true;
    for (out.streams) |stream| if (stream) |s| {
        if (s.pending) return true;
    };
    return false;
}

// Only the loop touches this state. Producers continue using the same
// bounded queue. The failed datagram stays in Stream.batch until accepted.
const Retry = struct {
    phase: enum { idle, waiting, closing, opening, connecting, replaying } = .idle,
    deadline_ms: i64 = 0,
    delay_ms: u32 = 0,
    attempts: u64 = 0,
    recoveries: u64 = 0,

    fn schedule(r: *Retry, now_ms: i64) void {
        r.delay_ms = if (r.delay_ms == 0) 1000 else @min(60_000, r.delay_ms * 2);
        r.deadline_ms = now_ms +| r.delay_ms;
        r.phase = .waiting;
    }

    fn controlPending(r: Retry) bool {
        return switch (r.phase) {
            .closing, .opening, .connecting => true,
            else => false,
        };
    }
};

pub fn journalRetrying(out: *const Output) bool {
    return out.retry.phase != .idle;
}

pub fn init(allocator: std.mem.Allocator, format: logging.Format, console: bool, file: bool, journal: logging.Journal) !Output {
    var out: Output = .{ .format = format, .journal = journal };
    errdefer out.deinit(allocator);
    for ([_]bool{ console, file, journal != .off }, &out.streams, destinations) |enabled, *stream, dest| {
        if (!enabled) continue;
        const s = try allocator.create(Stream);
        s.* = .{
            .destination = dest,
            .fd = if (dest == .console) stderr else -1,
            .journal = if (dest == .journal) journal else .off,
        };
        stream.* = s;
    }
    return out;
}

pub fn deinit(out: *Output, allocator: std.mem.Allocator) void {
    if (out.hasPendingOperations()) @panic("logging output still has I/O in flight");
    // If startup failed before the backend came up, surface the buffered
    // diagnostics once on stderr, even if the user requested only a file.
    if (!out.finished) {
        if (out.streams[0] orelse out.streams[1] orelse out.streams[2]) |s| {
            while (true) {
                s.fill(out.format);
                if (s.end == 0) break;
                const bytes = s.batch[s.pos..s.end];
                if (s.journal == .off) {
                    logging.console(bytes);
                } else {
                    // Never dump a binary frame onto the terminal.
                    var buf: [logging.line_size]u8 = undefined;
                    logging.console(logging.encode(&buf, out.format, logging.nowMs(), .@"error", "logging", "undelivered journal entry", .{ .entry = bytes }));
                }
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
    journal: ?DestinationStats,
};

pub const DestinationStats = struct {
    state: enum { healthy, fallback_stderr, retrying, failed },
    last_error: ?[]const u8,
    write_failures: u64,
    retry_attempts: u64 = 0,
    retry_delay_ms: u32 = 0,
    recoveries: u64 = 0,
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
            .state = if (disabled) .failed else if (s.last_error != null and s.destination == .console) .fallback_stderr else .healthy,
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
    var journal = DestinationStats.snapshot(out.streams[2], offered);
    if (journal) |*j| {
        if (out.journalRetrying()) j.state = .retrying;
        j.retry_attempts = out.retry.attempts;
        j.retry_delay_ms = if (out.retry.phase == .waiting) out.retry.delay_ms else 0;
        j.recoveries = out.retry.recoveries;
    }
    return .{
        .offered_by_level = offered,
        .console = DestinationStats.snapshot(out.streams[0], offered),
        .file = DestinationStats.snapshot(out.streams[1], offered),
        .journal = journal,
    };
}

pub fn sink(out: *Output) logging.Sink {
    return .{
        .context = out,
        .send = send,
        .lines = out.streams[0] != null or out.streams[1] != null,
        .journal = out.journal,
    };
}

fn send(context: *anyopaque, level: Level, encoded: logging.Encoded) void {
    const out: *Output = @ptrCast(@alignCast(context));
    _ = out.offered.getPtr(level).fetchAdd(1, .monotonic);
    for (out.streams) |stream| if (stream) |s| {
        if (!s.disabled.load(.monotonic)) s.queue.push(level, if (s.journal == .off) encoded.line else encoded.datagram);
    };
}

fn done(ud: ?*anyopaque, _: *ifc.Completion, result: ifc.Result) ifc.CallbackAction {
    const out: *Output = @ptrCast(@alignCast(ud.?));
    out.control_pending = false;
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
    out.control_pending = true;
    io.openat(.{
        .dir_fd = posix.AT.FDCWD,
        .path = path,
        .flags = .{ .ACCMODE = .WRONLY, .CREAT = true, .APPEND = true, .CLOEXEC = true, .NOFOLLOW = true, .NONBLOCK = true },
        .mode = 0o600,
    }, &out.control, out, done) catch |err| {
        out.control_pending = false;
        return err;
    };
    const fd = try (try out.wait(io)).openat;
    out.file_fd = fd;
    out.streams[1].?.fd = fd;
}

/// Open both owned descriptors before publishing the consumer to the loop.
/// A failed connection must also release a log file opened earlier.
pub fn openJournal(out: *Output, io: anytype, path: []const u8) !void {
    // A failed backend tick can leave the control completion in flight.
    // Do not reuse it for cleanup until its callback has run.
    errdefer if (!out.control_pending) out.closeOwned(io) catch {};
    out.journal_address = try net.Address.initUnix(path);
    out.control_pending = true;
    bound_socket.openUnix(io, .datagram, &out.control, out, done) catch |err| {
        out.control_pending = false;
        return err;
    };
    const fd = try (try out.wait(io)).socket;
    out.journal_fd = fd;
    try out.connectJournal(io, fd);
    try (try out.wait(io)).connect;
    out.streams[2].?.fd = fd;
}

fn connectJournal(out: *Output, io: anytype, fd: posix.fd_t) !void {
    out.control_pending = true;
    io.connect(.{ .fd = fd, .addr = out.journal_address, .deadline_ns = std.time.ns_per_s }, &out.control, out, done) catch |err| {
        out.control_pending = false;
        return err;
    };
}

/// Re-resolve the socket path after a restart. Never wait or tick the
/// backend recursively here. Connect can complete inside its submission.
fn retryJournal(out: *Output, io: anytype, clock: Clock, s: *Stream) !bool {
    const r = &out.retry;
    if (r.phase == .replaying) {
        if (s.pending) return false;
        // A successful connect can still lead to another stalled write.
        std.debug.assert(s.pos == s.end);
        r.recoveries += 1;
        r.delay_ms = 0;
        r.phase = .idle;
        out.failed = false;
        return true;
    }
    if (r.phase == .waiting) {
        // At shutdown make one last attempt without sleeping through backoff.
        if (!out.finished and clock.monotonicMs() < r.deadline_ms) return false;
        r.attempts += 1;
        if (out.journal_fd) |fd| {
            out.control_pending = true;
            io.close(.{ .fd = fd }, &out.control, out, done) catch |err| {
                out.control_pending = false;
                return err;
            };
            out.journal_fd = null;
            r.phase = .closing;
            return false;
        }
        out.control_pending = true;
        bound_socket.openUnix(io, .datagram, &out.control, out, done) catch |err| {
            out.control_pending = false;
            return err;
        };
        r.phase = .opening;
        return false;
    }
    const result = out.result orelse return false;
    out.result = null;
    switch (r.phase) {
        .closing => {
            try result.close;
            out.control_pending = true;
            bound_socket.openUnix(io, .datagram, &out.control, out, done) catch |err| {
                out.control_pending = false;
                return err;
            };
            r.phase = .opening;
        },
        .opening => {
            const fd = try result.socket;
            out.journal_fd = fd;
            r.phase = .connecting;
            try out.connectJournal(io, fd);
        },
        .connecting => {
            try result.connect;
            s.fd = out.journal_fd.?;
            r.phase = .replaying;
            return true;
        },
        else => unreachable,
    }
    return false;
}

/// Called once per turn after the transfer submissions. The daemon's
/// periodic wakeup also drives retries on an otherwise idle ring.
pub fn pump(out: *Output, io: anytype, clock: Clock) void {
    for (out.streams, 0..) |stream, i| {
        const s = stream orelse continue;
        const retrying = s.destination == .journal and out.journalRetrying();
        if (retrying and s.failure == null) {
            const ready = out.retryJournal(io, clock, s) catch |err| {
                out.handleFailure(s, i, err, clock);
                continue;
            };
            if (!ready) continue;
        }
        if (s.failure == null) s.submit(io, out.format) catch |err| {
            s.failure = err;
        };
        if (s.failure) |err| {
            s.failure = null;
            s.write_failures += 1;
            out.handleFailure(s, i, err, clock);
        }
    }
}

fn handleFailure(out: *Output, s: *Stream, i: usize, err: anyerror, clock: Clock) void {
    s.last_error = err;
    const retrying = s.destination == .journal and !out.finished and err != error.ShortDatagram;
    if (retrying) {
        const first = !out.journalRetrying();
        out.retry.schedule(clock.monotonicMs());
        if (!first) return; // Report the outage once, not once per attempt.
    } else if (s.destination == .journal) {
        out.retry.phase = .idle;
    }
    const notice: Notice = .{
        .destination = s.destination,
        .reason = err,
        .retrying = retrying,
        .unwritten = s.end - s.pos,
        .queued = s.queue.depthNow(),
        // Preserve the journal's overflow report for the eventual drain.
        .dropped = if (retrying) ByLevel.read(&s.queue.lost).minus(s.queue.reported) else s.queue.unreported(),
    };
    if (s.destination == .file and out.streams[0] == null and out.streams[2] == null) {
        // File-only configuration. Replay the unfinished record
        // from its start and keep delivering to the emergency sink.
        s.fd = stderr;
        s.destination = .console;
        s.pos = if (std.mem.lastIndexOfScalar(u8, s.batch[0..s.pos], '\n')) |last| last + 1 else 0;
        s.notices[i] = notice;
        return;
    }
    if (!retrying) s.disabled.store(true, .release);
    var reported = false;
    for (out.streams) |peer| {
        const other = peer orelse continue;
        if (other == s or other.disabled.load(.acquire)) continue;
        other.notices[i] = notice;
        if (other.destination != .journal or !out.journalRetrying()) reported = true;
    }
    if (!reported) out.failed = true;
}

/// Workers are joined and transfer callbacks retired. Retain ownership of
/// all batches through their final completions, then close the file and socket.
pub fn finish(out: *Output, io: anytype) !void {
    out.finished = true;
    while (true) {
        out.pump(io, .real);
        var pending = out.retry.controlPending() and out.result == null;
        var more = false;
        for (out.streams) |stream| if (stream) |s| {
            if (s.disabled.load(.acquire)) continue;
            pending = pending or s.pending;
            more = more or s.hasNotices() or s.pos != s.end or s.queue.depthNow() != 0;
        };
        if (pending) try io.tick(1) else if (!more) break;
    }
    try out.closeOwned(io);
}

fn closeOwned(out: *Output, io: anytype) !void {
    var failure: ?anyerror = null;
    for ([_]*?posix.fd_t{ &out.file_fd, &out.journal_fd }) |owned| {
        const fd = owned.* orelse continue;
        out.control_pending = true;
        io.close(.{ .fd = fd }, &out.control, out, done) catch |err| {
            out.control_pending = false;
            return err;
        };
        owned.* = null;
        (try out.wait(io)).close catch |err| {
            failure = err;
        };
    }
    if (failure) |err| return err;
}

const SimIO = @import("sim_io.zig").SimIO;
const testing = std.testing;

test "logging retains its pending write after a tick error" {
    var io = try SimIO.init(testing.allocator, .{ .hostility = .none });
    defer io.deinit();
    try io.setFileBytes(stderr, "");
    var out = try init(testing.allocator, .logfmt, true, false, .off);
    defer out.deinit(testing.allocator);
    send(&out, .info, .{ .line = "pending\n" });
    io.fail_next_tick = true;
    try testing.expectError(error.InjectedTickFailure, out.finish(&io));
    try testing.expect(out.hasPendingOperations());
    try io.tick(0);
    try out.finish(&io);
    try testing.expect(!out.hasPendingOperations());
}

test "structured logging appends short writes and drains both destinations before close" {
    var io = try SimIO.init(testing.allocator, .{});
    defer io.deinit();
    try io.setFileBytes(stderr, "");
    for (0..2) |_| {
        var out = try init(testing.allocator, .logfmt, true, true, .off);
        defer out.deinit(testing.allocator);
        try out.open(&io, "/events");
        try io.setFdFault(out.file_fd.?, .{ .max_write = 3 });
        var line = "msg=first\n".*;
        send(&out, .info, .{ .line = &line });
        @memset(&line, '!');
        out.pump(&io, .real);
        send(&out, .info, .{ .line = "msg=second\n" });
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
    var out = try init(testing.allocator, .json, true, false, .off);
    defer out.deinit(testing.allocator);
    for (0..capacity + 7) |_| send(&out, .@"error", .{ .line = "{}\n" });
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
        var out = try init(testing.allocator, .logfmt, dual, true, .off);
        defer out.deinit(testing.allocator);
        try out.open(&io, "/events");
        try io.setFdFault(out.file_fd.?, .{ .write = error.NoSpaceLeft });
        send(&out, .info, .{ .line = "msg=important\n" });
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
    var out = try init(testing.allocator, .logfmt, true, true, .off);
    defer out.deinit(testing.allocator);
    try out.open(&io, "/events");
    try io.setFdFault(out.file_fd.?, .{ .max_write = 0 });
    logging.configure(.{ .level = .warn }, out.sink());
    defer logging.configure(.{}, null);
    const log = logging.scoped(.test_sink);
    log.debug("hidden", .{});
    log.info("hidden", .{});
    log.err("visible", .{ .code = 42 });
    out.pump(&io, .real);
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
    var out = try init(testing.allocator, .json, true, false, .off);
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

    out.pump(&io, .real);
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
    var out = try init(testing.allocator, .logfmt, true, false, .off);
    defer out.deinit(testing.allocator);
    try io.setFdFault(stderr, .{ .max_write = 6 });
    send(&out, .warn, .{ .line = "sent\n" });
    send(&out, .@"error", .{ .line = "partial\n" });
    out.pump(&io, .real);
    try io.tick(1);
    try testing.expectEqual(1, out.stats().console.?.records_written);
    try io.setFdFault(stderr, .{ .write = error.BrokenPipe });
    out.pump(&io, .real);
    try io.tick(1);
    send(&out, .debug, .{ .line = "queued\n" });
    out.pump(&io, .real);
    try testing.expect(out.failed);
    send(&out, .info, .{ .line = "after failure\n" });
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

test "structured logging sends a separate journal datagram for each record and priority on Linux" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    const backend = @import("backend.zig");
    inline for (.{ backend.EpollPosixBackend, backend.EpollMmapBackend, backend.IoUringBackend }) |IO| {
        var io = if (IO == backend.IoUringBackend)
            IO.init(.{ .entries = 16 }) catch return error.SkipZigTest
        else
            try IO.init(testing.allocator, .{});
        defer io.deinit();
        var tmp = @import("fs_compat").tmpDir(.{});
        defer tmp.cleanup();
        var path_buf: [100]u8 = undefined;
        const path = try std.fmt.bufPrint(&path_buf, ".zig-cache/tmp/{s}/journal", .{tmp.sub_path});
        const address = try net.Address.initUnix(path);
        const receiver = try posix.socket(posix.AF.UNIX, posix.SOCK.DGRAM | posix.SOCK.NONBLOCK | posix.SOCK.CLOEXEC, 0);
        defer posix.close(receiver);
        try posix.bind(receiver, &address.any, address.getOsSockLen());
        for ([_]logging.Journal{ .native, .json, .logfmt }) |mode| {
            var out = try init(testing.allocator, .json, false, false, mode);
            defer out.deinit(testing.allocator);
            logging.configure(.{ .level = .debug }, out.sink());
            defer logging.configure(.{}, null);
            const log = logging.scoped(.tracker);
            log.debug("first", .{});
            try out.openJournal(&io, path);
            log.info("second", .{});
            log.warn("announce failed", .{ .torrent_id = 42, .reason = error.Timeout });
            log.err("last", .{});
            try out.finish(&io);
            try testing.expect(!out.failed);
            try testing.expectEqual(4, out.stats().journal.?.records_written);
            var buf: [logging.line_size + 1]u8 = undefined;
            for ([_]u8{ '7', '6', '4', '3' }, [_][]const u8{ "first", "second", "announce failed", "last" }) |priority, msg| {
                const data = buf[0..try posix.recv(receiver, &buf, 0)];
                const prefix = "SYSLOG_IDENTIFIER=varuna\nPRIORITY=";
                try testing.expect(std.mem.startsWith(u8, data, prefix));
                try testing.expectEqual(priority, data[prefix.len]);
                try testing.expectEqual(1, std.mem.count(u8, data, "PRIORITY="));
                try testing.expectEqual(1, std.mem.count(u8, data, "\nMESSAGE="));
                try testing.expect(std.mem.indexOf(u8, data, msg) != null);
                if (priority != '4') continue;
                switch (mode) {
                    .native => try testing.expect(std.mem.endsWith(u8, data, "\nVARUNA_LEVEL=warn\nVARUNA_SCOPE=tracker\nMESSAGE=announce failed\nVARUNA_TORRENT_ID=42\nVARUNA_REASON=Timeout\n")),
                    .json => try testing.expect(std.mem.endsWith(u8, data, ",\"level\":\"warn\",\"scope\":\"tracker\",\"msg\":\"announce failed\",\"torrent_id\":42,\"reason\":\"Timeout\"}\n")),
                    .logfmt => try testing.expect(std.mem.endsWith(u8, data, " level=warn scope=tracker msg=\"announce failed\" torrent_id=42 reason=Timeout\n")),
                    .off => unreachable,
                }
            }
            try testing.expectError(error.WouldBlock, posix.recv(receiver, &buf, 0));
        }
    }
}

test "structured logging bounds journal packet sizes and keeps MESSAGE parseable" {
    var buf: [logging.line_size]u8 = undefined;
    const huge: [logging.line_size - 105]u8 = @splat('x');
    for ([_]logging.Journal{ .native, .json, .logfmt }) |mode| {
        const packet = logging.encodeJournal(&buf, mode, 123, .info, "tracker", "started", .{ .data = &huge });
        try testing.expect(std.mem.indexOf(u8, packet, "xxxx") == null);
        switch (mode) {
            .native => try testing.expect(std.mem.endsWith(u8, packet, "\nVARUNA_TRUNCATED=true\n")),
            .json => try testing.expect(std.mem.endsWith(u8, packet, "\nMESSAGE={\"ts_ms\":123,\"level\":\"info\",\"scope\":\"tracker\",\"msg\":\"started\",\"truncated\":true}\n")),
            .logfmt => try testing.expect(std.mem.endsWith(u8, packet, "\nMESSAGE=ts_ms=123 level=info scope=tracker msg=started truncated=true\n")),
            .off => unreachable,
        }
    }
}

test "structured logging reports journal overflow without starving records or merging notices" {
    var io = try SimIO.init(testing.allocator, .{});
    defer io.deinit();
    var out = try init(testing.allocator, .json, false, true, .native);
    defer out.deinit(testing.allocator);
    try out.open(&io, "/events");
    try out.openJournal(&io, "/journal");
    try io.setFdFault(out.file_fd.?, .{ .write = error.NoSpaceLeft });
    io.config.hostility.short_file = 1;
    logging.configure(.{ .format = .json }, out.sink());
    defer logging.configure(.{}, null);
    const log = logging.scoped(.tracker);
    for (0..capacity + 1) |_| log.err("test", .{});
    const journal = out.streams[2].?;
    out.pump(&io, .real);
    try testing.expect(std.mem.startsWith(u8, journal.batch[0..journal.end], "SYSLOG_IDENTIFIER=varuna\nPRIORITY=3\n"));
    try testing.expect(std.mem.indexOf(u8, journal.batch[0..journal.end], "VARUNA_DROPPED_ERROR=1\n") != null);
    try testing.expectEqual(1, std.mem.count(u8, journal.batch[0..journal.end], "MESSAGE="));
    while (journal.pending or out.streams[1].?.pending) try io.tick(1);
    log.err("more", .{});
    out.pump(&io, .real);
    try testing.expect(std.mem.indexOf(u8, journal.batch[0..journal.end], "VARUNA_DESTINATION=file\n") != null);
    try testing.expectEqual(1, std.mem.count(u8, journal.batch[0..journal.end], "MESSAGE="));
    try io.tick(1);
    out.pump(&io, .real);
    try testing.expect(std.mem.indexOf(u8, journal.batch[0..journal.end], "MESSAGE=test\n") != null);
    try out.finish(&io);
    const stats_after = out.stats();
    try testing.expectEqual(2, stats_after.journal.?.dropped_by_level.@"error");
    try testing.expectEqual(capacity, stats_after.journal.?.records_written);
    try testing.expectEqual(.failed, stats_after.file.?.state);
    try testing.expectEqual(0, io.open_fds.count());
}

test "structured logging never retries a journal suffix and reports both failed destinations to the file" {
    var io = try SimIO.init(testing.allocator, .{});
    defer io.deinit();
    try io.setFileBytes(stderr, "");
    var out = try init(testing.allocator, .json, true, true, .logfmt);
    defer out.deinit(testing.allocator);
    try out.open(&io, "/events");
    try out.openJournal(&io, "/journal");
    try io.setFdFault(out.journal_fd.?, .{ .max_write = 3 });
    try io.setFdFault(stderr, .{ .write = error.BrokenPipe });
    logging.configure(.{ .format = .json }, out.sink());
    defer logging.configure(.{}, null);
    logging.scoped(.tracker).warn("test", .{ .value = 42 });
    out.pump(&io, .real);
    for (out.streams) |stream| while (stream.?.pending) try io.tick(1);
    try out.finish(&io);
    const stats_after = out.stats();
    try testing.expectEqual(.failed, stats_after.journal.?.state);
    try testing.expectEqual(1, stats_after.journal.?.dropped_by_level.warn);
    try testing.expectEqual(0, stats_after.journal.?.records_written);
    try testing.expectEqual(1, stats_after.file.?.records_written);
    try testing.expectEqual(1, stats_after.offered_by_level.warn);
    const file = io.path_file_state.getPtr("/events").?;
    var buf: [2048]u8 = undefined;
    const bytes = buf[0..file.readUnion(0, &buf)];
    try testing.expectEqual(1, std.mem.count(u8, bytes, "\"destination\":\"journal\",\"reason\":\"ShortDatagram\""));
    try testing.expectEqual(1, std.mem.count(u8, bytes, "\"destination\":\"console\",\"reason\":\"BrokenPipe\""));
    try testing.expectEqual(1, std.mem.count(u8, bytes, "\"value\":42"));
}

test "structured logging closes both descriptors after journal connection failure" {
    var io = try SimIO.init(testing.allocator, .{ .faults = .{ .connect_error_probability = 1 } });
    defer io.deinit();
    var out = try init(testing.allocator, .json, false, true, .native);
    defer out.deinit(testing.allocator);
    try out.open(&io, "/events");
    try testing.expectError(error.ConnectionRefused, out.openJournal(&io, "/journal"));
    try testing.expectEqual(0, io.open_fds.count());
}

test "logging defers journal cleanup while a failed wait still owns its completion" {
    var io = try SimIO.init(testing.allocator, .{ .hostility = .none });
    defer io.deinit();
    var out = try init(testing.allocator, .logfmt, false, true, .native);
    defer out.deinit(testing.allocator);
    try out.open(&io, "/events");
    io.fail_next_tick = true;
    try testing.expectError(error.InjectedTickFailure, out.openJournal(&io, "/journal"));
    try testing.expect(out.hasPendingOperations());
    try testing.expect(out.file_fd != null);
    try io.tick(1);
    try testing.expect(!out.hasPendingOperations());
    out.journal_fd = try out.result.?.socket;
    out.result = null;
    try out.closeOwned(&io);
    try testing.expectEqual(0, io.open_fds.count());
}

test "structured logging reconnects to a replaced journal socket and replays in order on Linux" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    const backend = @import("backend.zig");
    inline for (.{ backend.EpollPosixBackend, backend.EpollMmapBackend, backend.IoUringBackend }) |IO| {
        var io = if (IO == backend.IoUringBackend)
            IO.init(.{ .entries = 16 }) catch return error.SkipZigTest
        else
            try IO.init(testing.allocator, .{});
        defer io.deinit();
        var tmp = @import("fs_compat").tmpDir(.{});
        defer tmp.cleanup();
        var path_buf: [100]u8 = undefined;
        const path = try std.fmt.bufPrint(&path_buf, ".zig-cache/tmp/{s}/journal", .{tmp.sub_path});
        const address = try net.Address.initUnix(path);
        const flags = posix.SOCK.DGRAM | posix.SOCK.NONBLOCK | posix.SOCK.CLOEXEC;
        var out = try init(testing.allocator, .logfmt, false, false, .native);
        defer out.deinit(testing.allocator);
        var clock = Clock.simAtMs(10);
        {
            const receiver = try posix.socket(posix.AF.UNIX, flags, 0);
            defer posix.close(receiver);
            try posix.bind(receiver, &address.any, address.getOsSockLen());
            try out.openJournal(&io, path);
        }
        try tmp.dir.deleteFile("journal");
        const first = "PRIORITY=4\nMESSAGE=first\n";
        const second = "PRIORITY=3\nMESSAGE=second\n";
        send(&out, .warn, .{ .datagram = first });
        out.pump(&io, clock);
        try io.tick(1);
        out.pump(&io, clock);
        try testing.expect(out.failed);
        try testing.expectEqual(.retrying, out.stats().journal.?.state);
        send(&out, .@"error", .{ .datagram = second });
        const receiver = try posix.socket(posix.AF.UNIX, flags, 0);
        defer posix.close(receiver);
        try posix.bind(receiver, &address.any, address.getOsSockLen());
        clock.advanceSecs(1);
        for (0..8) |_| {
            out.pump(&io, clock);
            if (out.retry.controlPending() and out.result != null) continue;
            if (!out.retry.controlPending() and !out.streams[2].?.pending) break;
            try io.tick(1);
        }
        try testing.expect(!out.failed);
        const after = out.stats().journal.?;
        try testing.expectEqual(.healthy, after.state);
        try testing.expectEqual(1, after.retry_attempts);
        try testing.expectEqual(1, after.recoveries);
        try testing.expectEqual(2, after.records_written);
        try testing.expectEqual(0, after.dropped);
        try out.finish(&io);
        var buf: [128]u8 = undefined;
        try testing.expectEqualStrings(first, buf[0..try posix.recv(receiver, &buf, 0)]);
        try testing.expectEqualStrings(second, buf[0..try posix.recv(receiver, &buf, 0)]);
        try testing.expectError(error.WouldBlock, posix.recv(receiver, &buf, 0));
    }
}

test "structured logging keeps the journal backlog bounded and reports overflow after recovery" {
    var io = try SimIO.init(testing.allocator, .{});
    defer io.deinit();
    var out = try init(testing.allocator, .logfmt, false, true, .native);
    defer out.deinit(testing.allocator);
    try out.open(&io, "/events");
    try out.openJournal(&io, "/journal");
    try io.setFdFault(out.journal_fd.?, .{ .write = error.Timeout });
    var clock = Clock.simAtMs(500);
    send(&out, .warn, .{ .line = "first\n", .datagram = "MESSAGE=first\n" });
    out.pump(&io, clock);
    try io.tick(1);
    out.pump(&io, clock);
    try testing.expect(!out.failed);
    for (0..113) |_| {
        send(&out, .info, .{ .line = "later\n", .datagram = "MESSAGE=later\n" });
        out.pump(&io, clock);
        try io.tick(1);
    }
    send(&out, .@"error", .{ .line = "last\n", .datagram = "MESSAGE=last\n" });
    // The file keeps draining. No repeat of the outage notice on a failed connect.
    io.config.faults.connect_error_probability = 1;
    clock.advanceSecs(1);
    for (0..8) |_| {
        out.pump(&io, clock);
        try io.tick(1);
    }
    const during = out.stats();
    try testing.expectEqual(115, during.file.?.records_written);
    try testing.expectEqual(1, during.journal.?.dropped_by_level.info);
    try testing.expectEqual(113, during.journal.?.queue_depth);
    try testing.expectEqual(2000, during.journal.?.retry_delay_ms);
    try testing.expectEqual(1, during.journal.?.write_failures);
    io.config.faults.connect_error_probability = 0;
    clock.advanceSecs(2);
    for (0..8) |_| {
        out.pump(&io, clock);
        try io.tick(1);
    }
    const fd = out.journal_fd.?;
    try out.finish(&io);
    const after = out.stats().journal.?;
    try testing.expectEqual(114, after.records_written);
    try testing.expectEqual(1, after.dropped);
    try testing.expectEqual(1, after.recoveries);
    var buf: [4096]u8 = undefined;
    const file = io.path_file_state.getPtr("/events").?;
    const lines = buf[0..file.readUnion(0, &buf)];
    try testing.expectEqual(1, std.mem.count(u8, lines, "destination=journal reason=Timeout retrying=true"));
    const packets = io.file_state.getPtr(fd).?;
    const entries = buf[0..packets.readUnion(0, &buf)];
    try testing.expect(std.mem.startsWith(u8, entries, "MESSAGE=first\n"));
    try testing.expect(std.mem.endsWith(u8, entries, "MESSAGE=last\n"));
    try testing.expectEqual(1, std.mem.count(u8, entries, "VARUNA_DROPPED_INFO=1\n"));
}

test "structured logging retires journal retries at every shutdown phase" {
    var saw_retry_control = false;
    for (0..5) |steps| {
        var io = try SimIO.init(testing.allocator, .{});
        defer io.deinit();
        var out = try init(testing.allocator, .logfmt, false, false, .native);
        defer out.deinit(testing.allocator);
        try out.openJournal(&io, "/journal");
        try io.setFdFault(out.journal_fd.?, .{ .write = error.Timeout });
        var clock = Clock.simAtSecs(0);
        send(&out, .warn, .{ .datagram = "MESSAGE=keep\n" });
        out.pump(&io, clock);
        try io.tick(1);
        out.pump(&io, clock);
        if (steps == 0) io.config.faults.connect_error_probability = 1;
        clock.advanceSecs(1);
        for (0..steps) |i| {
            if (i != 0) try io.tick(1);
            out.pump(&io, clock);
            if (out.retry.controlPending() and out.result == null) {
                saw_retry_control = true;
                try testing.expect(out.hasPendingOperations());
            }
        }
        if (steps == 1) {
            io.fail_next_tick = true;
            try testing.expectError(error.InjectedTickFailure, io.tick(1));
            try testing.expect(out.hasPendingOperations());
        }
        try out.finish(&io);
        try testing.expect(!out.hasPendingOperations());
        const state = out.stats().journal.?;
        try testing.expectEqual(1, state.retry_attempts);
        try testing.expectEqual(steps == 0, out.failed);
        try testing.expectEqual(@as(u64, @intFromBool(steps == 0)), state.dropped);
        try testing.expectEqual(@as(u64, @intFromBool(steps != 0)), state.records_written);
        try testing.expectEqual(0, io.open_fds.count());
    }
    try testing.expect(saw_retry_control);
}
