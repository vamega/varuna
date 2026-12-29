//! `zig build perf-large-install`: adds many small torrents to a running daemon
//! and asks for the lists that a client shows. A version probe measures
//! responsiveness during setup and stops before the timed polling cases.

const std = @import("std");
const printReport = @import("logging").report;
const Shell = @import("shell.zig");
const Node = @import("Node.zig");
const Fixture = @import("fixture.zig");
const harness = @import("harness.zig");
const perf_history = @import("perf_history.zig");
const thread = @import("thread_compat");
const sync = @import("sync_compat");
const fs = @import("fs_compat");

const usage_text =
    \\usage: zig build perf-large-install -Doptimize=fast [-- options]
    \\  --torrents N   torrents to add (default 10000)
    \\  --batch N      torrents in one request (default 1)
    \\  --stopped      add them stopped, so that no file is created
    \\  --queueing     let the queue hold back all but a few
    \\  --pieces N     pieces of each torrent (default 1)
    \\  --existing     create the data first, and measure until all torrents seed
    \\  --skip-checking  with --existing: add them without a check
    \\  --poll N       measure N polls per case on sparse idle seeds instead
    \\  --trackers N   shared tracker URLs per torrent (0 to 32, default 1)
    \\  --wait-seconds N  time to wait for every torrent after add (default 120)
    \\
;

const Options = struct {
    torrents: usize = 10_000,
    batch: usize = 1,
    pieces: usize = 1,
    stopped: bool = false,
    queueing: bool = false,
    existing: bool = false,
    skip_checking: bool = false,
    wait_seconds: u32 = 120,
    polls: u16 = 0,
    trackers: u8 = 1,
};

pub fn run(shell: *Shell, args: []const []const u8) !void {
    var options: Options = .{};
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const has_value = i + 1 < args.len;
        if (std.mem.eql(u8, args[i], "--stopped")) {
            options.stopped = true;
        } else if (std.mem.eql(u8, args[i], "--existing")) {
            options.existing = true;
        } else if (std.mem.eql(u8, args[i], "--skip-checking")) {
            options.skip_checking = true;
        } else if (std.mem.eql(u8, args[i], "--queueing")) {
            options.queueing = true;
        } else if (has_value and std.mem.eql(u8, args[i], "--poll")) {
            i += 1;
            options.polls = try std.fmt.parseInt(u16, args[i], 10);
            if (options.polls == 0) return error.InvalidArgument;
            options.existing = true;
            options.skip_checking = true;
        } else if (has_value and std.mem.eql(u8, args[i], "--trackers")) {
            i += 1;
            options.trackers = try std.fmt.parseInt(u8, args[i], 10);
            if (options.trackers > 32) return error.InvalidArgument;
        } else if (has_value and std.mem.eql(u8, args[i], "--torrents")) {
            i += 1;
            options.torrents = try std.fmt.parseInt(usize, args[i], 10);
        } else if (has_value and std.mem.eql(u8, args[i], "--batch")) {
            i += 1;
            options.batch = try std.fmt.parseInt(usize, args[i], 10);
        } else if (has_value and std.mem.eql(u8, args[i], "--pieces")) {
            i += 1;
            options.pieces = try std.fmt.parseInt(usize, args[i], 10);
        } else if (has_value and std.mem.eql(u8, args[i], "--wait-seconds")) {
            i += 1;
            options.wait_seconds = try std.fmt.parseInt(u32, args[i], 10);
        } else {
            printReport("unknown argument: {s}\n{s}", .{ args[i], usage_text });
            return error.InvalidArgument;
        }
    }
    if (options.batch == 0 or options.pieces == 0 or options.wait_seconds == 0) return error.InvalidArgument;
    if (options.polls > 0 and options.torrents == 0) return error.InvalidArgument;
    // A torrent of many pieces would fill the disk.
    if (options.pieces > 1 and !options.stopped and !options.existing) return error.InvalidArgument;
    if (options.skip_checking and !options.existing) return error.InvalidArgument;
    if (options.existing and (options.stopped or options.queueing or dataSize(options) > 1 << 30)) return error.InvalidArgument;

    const dir = try shell.createTempDir("varuna-large-install");
    errdefer printReport("logs: {s}\n", .{dir});
    try measure(shell, dir, options);
    try shell.checkFaults();
    shell.removeTree(dir);
}

fn measure(shell: *Shell, dir: []const u8, options: Options) !void {
    const no_fixture: Fixture = .{ .root = "", .torrent = "", .info_hash = "" };
    var node: Node = try .create(shell, dir, "varuna", no_fixture, .{ .disable_trackers = true });
    defer node.stop();
    if (options.existing) try writeFiles(shell, node.data_dir, options);
    try node.start();
    printFdUsage(&node, "before adding torrents");
    errdefer printFdUsage(&node, "on failure");
    if (options.queueing) try node.post("/api/v2/app/setPreferences", "json={\"queueing_enabled\":true}");
    const cookie = try harness.cookieHeader(shell, node.sid);

    var prober: Prober = .{ .client = .{ .port = node.config.ports.api, .cookie = cookie } };
    const probing = try std.Thread.spawn(.{}, Prober.run, .{&prober});
    defer if (!prober.stop.swap(true, .acq_rel)) probing.join();
    var client: Client = .{ .port = node.config.ports.api, .cookie = cookie };
    defer client.deinit();

    var phase: Phase = .begin(&prober);
    phase.end("nothing to do", 0);

    phase = .begin(&prober);
    var added: usize = 0;
    var slowest_add: f64 = 0;
    while (added < options.torrents) {
        const count = @min(options.batch, options.torrents - added);
        const body = try addBody(shell.allocator, added, count, options);
        defer shell.allocator.free(body);
        const begin = Shell.nowSeconds();
        try client.send("POST", "/api/v2/torrents/add", "multipart/form-data; boundary=" ++ boundary, body);
        slowest_add = @max(slowest_add, Shell.nowSeconds() - begin);
        const Summary = struct { success_count: usize = 0 };
        const summary = std.json.parseFromSliceLeaky(Summary, shell.allocator, client.body.items, .{ .ignore_unknown_fields = true }) catch blk: {
            if (!std.mem.eql(u8, client.body.items, "Ok.")) return error.TorrentNotAdded;
            break :blk Summary{ .success_count = count };
        };
        if (summary.success_count != count) return error.TorrentNotAdded;
        added += count;
    }
    phase.end("add", 0);
    printReport("  slowest request: {d:.1} ms\n", .{slowest_add * 1000});

    phase = .begin(&prober);
    try waitForTorrents(shell.allocator, &client, options, true);
    phase.end(if (options.existing) "until all seed" else "until all reach the expected state", client.body.items.len);
    printFdUsage(&node, "after settling");

    if (options.polls != 0) {
        // A competing client would be charged to the CPU time of the poll.
        prober.stop.store(true, .release);
        probing.join();
        try @import("polling.zig").measure(shell, &node, &client, options.polls, options.torrents, options.trackers);
        return waitForTorrents(shell.allocator, &client, options, false);
    }

    phase = .begin(&prober);
    thread.sleep(5 * std.time.ns_per_s);
    phase.end("5 s after that", 0);

    for ([_][]const u8{
        "/api/v2/torrents/info",
        "/api/v2/torrents/info?sort=name&limit=50",
        "/api/v2/sync/maindata",
        "/api/v2/sync/maindata?rid=1",
        "/api/v2/transfer/info",
    }) |path| {
        phase = .begin(&prober);
        client.send("GET", path, "", "") catch |err| printReport("  {s}: {t}\n", .{ path, err });
        phase.end(path, client.body.items.len);
    }

    const cpu_before = try perf_history.cpuSeconds(shell, &node);
    phase = .begin(&prober);
    // Long enough for everything that the daemon does from time to time.
    thread.sleep(35 * std.time.ns_per_s);
    phase.end("35 s without a request", 0);
    printReport("  CPU: {d:.1} % of a core\n", .{(try perf_history.cpuSeconds(shell, &node) - cpu_before) / 35 * 100});
    printReport("memory: {d:.0} MiB, at most {d:.0} MiB\n", .{ try perf_history.statusMib(shell, &node, "VmRSS:"), try perf_history.statusMib(shell, &node, "VmHWM:") });
    try waitForTorrents(shell.allocator, &client, options, false);
    printFdUsage(&node, "after the idle measurement");

    const begin = Shell.nowSeconds();
    node.stop();
    printReport("exit: {d:.2} s\n", .{Shell.nowSeconds() - begin});
}

const TorrentState = enum {
    downloading,
    stalledDL,
    forcedDL,
    uploading,
    stalledUP,
    forcedUP,
    queuedDL,
    queuedUP,
    stoppedDL,
    stoppedUP,
    checkingDL,
    checkingUP,
    metaDL,
    forcedMetaDL,
    moving,
    @"error",
    missingFiles,
    unknown,

    fn ready(self: TorrentState, options: Options) bool {
        return switch (self) {
            .uploading, .stalledUP, .forcedUP => !options.stopped,
            .downloading, .stalledDL, .forcedDL => !options.stopped and !options.existing,
            .stoppedDL, .stoppedUP => options.stopped,
            .queuedDL, .queuedUP => options.queueing and !options.stopped,
            else => false,
        };
    }
};

const Torrent = struct {
    name: []const u8,
    state: TorrentState,
    error_msg: []const u8 = "",
};

const TorrentCounts = struct {
    states: std.EnumArray(TorrentState, usize) = .initFill(0),
    total: usize = 0,
    ready: usize = 0,
    failures: usize = 0,
    first_failure: ?Torrent = null,

    fn read(allocator: std.mem.Allocator, rows: []const Torrent, options: Options) !TorrentCounts {
        var seen = try std.DynamicBitSetUnmanaged.initEmpty(allocator, options.torrents);
        defer seen.deinit(allocator);
        var counts: TorrentCounts = .{};
        for (rows) |torrent| {
            if (!std.mem.startsWith(u8, torrent.name, name_prefix)) return error.UnexpectedTorrent;
            const suffix = torrent.name[name_prefix.len..];
            if (suffix.len != 9) return error.UnexpectedTorrent;
            for (suffix) |digit| if (!std.ascii.isDigit(digit)) return error.UnexpectedTorrent;
            const index = try std.fmt.parseInt(usize, suffix, 10);
            if (index >= options.torrents) return error.UnexpectedTorrent;
            if (seen.isSet(index)) return error.DuplicateTorrent;
            seen.set(index);
            counts.total += 1;
            counts.states.getPtr(torrent.state).* += 1;
            counts.ready += @intFromBool(torrent.state.ready(options));
            switch (torrent.state) {
                .@"error", .missingFiles, .unknown => {
                    counts.failures += 1;
                    if (counts.first_failure == null) counts.first_failure = torrent;
                },
                else => {},
            }
        }
        return counts;
    }

    fn print(counts: TorrentCounts, options: Options) void {
        printReport("torrents: {d}/{d} listed, {d} ready, {d} failed", .{
            counts.total, options.torrents, counts.ready, counts.failures,
        });
        var states = counts.states;
        var state_iterator = states.iterator();
        while (state_iterator.next()) |entry| {
            if (entry.value.* != 0) printReport(", {s}={d}", .{ @tagName(entry.key), entry.value.* });
        }
        printReport("\n", .{});
        if (counts.first_failure) |failure| {
            printReport("  first failure: {s}, {s}: {s}\n", .{ failure.name, @tagName(failure.state), failure.error_msg });
        }
    }
};

fn waitForTorrents(allocator: std.mem.Allocator, client: *Client, options: Options, wait: bool) !void {
    const deadline = Shell.nowSeconds() + @as(f64, @floatFromInt(options.wait_seconds));
    while (true) : (thread.sleep(100 * std.time.ns_per_ms)) {
        try client.send("GET", "/api/v2/torrents/info", "", "");
        const parsed = try std.json.parseFromSlice([]const Torrent, allocator, client.body.items, .{ .ignore_unknown_fields = true });
        defer parsed.deinit();
        const counts = try TorrentCounts.read(allocator, parsed.value, options);
        if (counts.failures != 0) {
            counts.print(options);
            return error.TorrentFailed;
        }
        if (counts.total == options.torrents and counts.ready == options.torrents) {
            counts.print(options);
            return;
        }
        if (!wait or Shell.nowSeconds() >= deadline) {
            counts.print(options);
            return if (counts.total != options.torrents) error.TorrentNotAdded else error.TorrentNotReady;
        }
    }
}

const FdLimits = struct {
    soft: []const u8,
    hard: []const u8,

    fn parse(contents: []const u8) ?FdLimits {
        var lines = std.mem.splitScalar(u8, contents, '\n');
        const label = "Max open files";
        while (lines.next()) |line| {
            if (!std.mem.startsWith(u8, line, label)) continue;
            var fields = std.mem.tokenizeAny(u8, line[label.len..], " \t");
            return .{ .soft = fields.next() orelse return null, .hard = fields.next() orelse return null };
        }
        return null;
    }
};

fn printFdUsage(node: *const Node, when: []const u8) void {
    if (@import("builtin").os.tag != .linux) return;
    const pid = node.process.?.child.id orelse return;
    const count = fdCount(pid) catch |err| {
        printReport("file descriptors ({s}): unavailable ({t})\n", .{ when, err });
        return;
    };
    var buf: [4096]u8 = undefined;
    if (fdLimits(pid, &buf)) |limits| {
        printReport("file descriptors ({s}): {d} open, limits {s} soft / {s} hard\n", .{ when, count, limits.soft, limits.hard });
    } else |err| {
        printReport("file descriptors ({s}): {d} open, limits unavailable ({t})\n", .{ when, count, err });
    }
}

fn fdCount(pid: std.os.linux.pid_t) !usize {
    var path: [64]u8 = undefined;
    var dir = try fs.cwd().openDir(try std.fmt.bufPrint(&path, "/proc/{d}/fd", .{pid}), .{ .iterate = true });
    defer dir.close();
    var entries = dir.iterate();
    var count: usize = 0;
    while (try entries.next()) |_| count += 1;
    return count;
}

fn fdLimits(pid: std.os.linux.pid_t, buf: []u8) !FdLimits {
    var path: [64]u8 = undefined;
    var file = try fs.cwd().openFile(try std.fmt.bufPrint(&path, "/proc/{d}/limits", .{pid}), .{});
    defer file.close();
    return FdLimits.parse(buf[0..try file.readAll(buf)]) orelse error.OpenFileLimitUnavailable;
}

/// In seconds. A person does not notice less.
const long_pause = 0.005;

const Phase = struct {
    prober: *Prober,
    began: f64,

    fn begin(prober: *Prober) Phase {
        // The request that is on its way belongs to the phase before.
        _ = prober.reset();
        return .{ .prober = prober, .began = Shell.nowSeconds() };
    }

    fn end(self: Phase, name: []const u8, bytes: usize) void {
        const seconds = Shell.nowSeconds() - self.began;
        // The longest pause may still be going on.
        thread.sleep(20 * std.time.ns_per_ms);
        const result = self.prober.reset();
        printReport("{s}: {d:.3} s, {d:.1} MiB, longest pause {d:.1} ms, average {d:.2} ms, {d} of {d} above {d} ms\n", .{
            name,        seconds,      @as(f64, @floatFromInt(bytes)) / (1024 * 1024), result.slowest * 1000, result.sum / @as(f64, @floatFromInt(@max(result.count, 1))) * 1000,
            result.long, result.count, long_pause * 1000,
        });
    }
};

/// Asks for something that costs nothing, and measures how long it takes.
const Prober = struct {
    client: Client,
    mutex: sync.Mutex = .{},
    result: Result = .{},
    stop: std.atomic.Value(bool) = .init(false),

    const Result = struct { slowest: f64 = 0, sum: f64 = 0, count: usize = 0, long: usize = 0 };

    fn run(self: *Prober) void {
        defer self.client.deinit();
        while (!self.stop.load(.acquire)) {
            const begin = Shell.nowSeconds();
            self.client.send("GET", "/api/v2/app/version", "", "") catch |err| {
                if (!self.stop.load(.acquire)) printReport("  the prober got no answer: {t}\n", .{err});
                thread.sleep(100 * std.time.ns_per_ms);
                continue;
            };
            const seconds = Shell.nowSeconds() - begin;
            self.mutex.lock();
            self.result.slowest = @max(self.result.slowest, seconds);
            self.result.sum += seconds;
            self.result.count += 1;
            self.result.long += @intFromBool(seconds > long_pause);
            self.mutex.unlock();
            thread.sleep(std.time.ns_per_ms);
        }
    }

    fn reset(self: *Prober) Result {
        self.mutex.lock();
        defer self.mutex.unlock();
        defer self.result = .{};
        return self.result;
    }
};

/// Keeps one connection open, as browsers do.
pub const Client = struct {
    const net = @import("net_compat");
    const posix = @import("posix_compat");
    const allocator = std.heap.smp_allocator;

    port: u16,
    cookie: []const u8,
    fd: posix.fd_t = -1,
    /// Body of the last reply.
    body: std.ArrayList(u8) = .empty,
    in: std.ArrayList(u8) = .empty,

    pub fn deinit(self: *Client) void {
        self.close();
        self.body.deinit(allocator);
        self.in.deinit(allocator);
    }

    fn close(self: *Client) void {
        if (self.fd >= 0) posix.close(self.fd);
        self.fd = -1;
        self.in.clearRetainingCapacity();
    }

    pub fn send(self: *Client, method: []const u8, path: []const u8, content_type: []const u8, body: []const u8) !void {
        try self.request(method, path, content_type, body);
        try self.receive();
    }

    pub fn request(self: *Client, method: []const u8, path: []const u8, content_type: []const u8, body: []const u8) !void {
        self.body.clearRetainingCapacity();
        errdefer self.close();
        if (self.fd < 0) {
            const address = net.Address.initIp4(.{ 127, 0, 0, 1 }, self.port);
            self.fd = try posix.socket(posix.AF.INET, posix.SOCK.STREAM | posix.SOCK.CLOEXEC, 0);
            try posix.connect(self.fd, &address.any, address.getOsSockLen());
        }
        // In one piece, or the kernel holds back the body for 40 ms.
        const message = try std.fmt.allocPrint(allocator, "{s} {s} HTTP/1.1\r\nHost: varuna\r\nCookie: {s}\r\nContent-Type: {s}\r\nContent-Length: {d}\r\n\r\n{s}", .{
            method, path, self.cookie, content_type, body.len, body,
        });
        defer allocator.free(message);
        try self.sendAll(message);
    }

    pub fn receive(self: *Client) !void {
        errdefer self.close();
        const end = while (true) {
            if (std.mem.indexOf(u8, self.in.items, "\r\n\r\n")) |end| break end + 4;
            try self.read();
        };
        const headers = try allocator.dupe(u8, self.in.items[0..end]);
        defer allocator.free(headers);
        self.take(end);
        if (std.mem.indexOf(u8, headers, "Transfer-Encoding: chunked") != null) {
            while (try self.chunk()) {}
        } else {
            const field = "Content-Length: ";
            const start = (std.mem.indexOf(u8, headers, field) orelse return error.NoContentLength) + field.len;
            try self.takeBody(try std.fmt.parseInt(usize, std.mem.sliceTo(headers[start..], '\r'), 10));
        }
        if (!std.mem.startsWith(u8, headers, "HTTP/1.1 200")) {
            printReport("  {s} {s}\n", .{ headers[0..@min(headers.len, 30)], self.body.items[0..@min(self.body.items.len, 200)] });
            return error.RequestFailed;
        }
    }

    fn chunk(self: *Client) !bool {
        const end = while (true) {
            if (std.mem.indexOf(u8, self.in.items, "\r\n")) |end| break end;
            try self.read();
        };
        const size = try std.fmt.parseInt(usize, self.in.items[0..end], 16);
        self.take(end + 2);
        try self.takeBody(size);
        while (self.in.items.len < 2) try self.read();
        self.take(2);
        return size > 0;
    }

    fn takeBody(self: *Client, size: usize) !void {
        while (self.in.items.len < size) try self.read();
        try self.body.appendSlice(allocator, self.in.items[0..size]);
        self.take(size);
    }

    fn take(self: *Client, count: usize) void {
        self.in.replaceRangeAssumeCapacity(0, count, "");
    }

    fn read(self: *Client) !void {
        try self.in.ensureUnusedCapacity(allocator, 1 << 20);
        const n = try posix.recv(self.fd, self.in.unusedCapacitySlice(), 0);
        if (n == 0) return error.ConnectionClosed;
        self.in.items.len += n;
    }

    fn sendAll(self: *Client, bytes: []const u8) !void {
        var rest = bytes;
        while (rest.len > 0) rest = rest[try posix.send(self.fd, rest, 0)..];
    }
};

const boundary = "varuna-large-install";

const piece_length = 16 * 1024;

fn dataSize(options: Options) usize {
    return (options.pieces - 1) * piece_length + 100;
}

/// The files of all torrents have the same bytes under other names.
fn writeFiles(shell: *Shell, dir: []const u8, options: Options) !void {
    if (options.polls > 0) {
        for (0..options.torrents) |i| {
            var file = try fs.cwd().createFile(try shell.fmt("{s}/" ++ name_format, .{ dir, i }), .{});
            defer file.close();
            try file.setEndPos(dataSize(options));
        }
        return;
    }
    const bytes = try shell.allocator.alloc(u8, dataSize(options));
    defer shell.allocator.free(bytes);
    @memset(bytes, 'd');
    for (0..options.torrents) |i| try shell.writeFile(try shell.fmt("{s}/" ++ name_format, .{ dir, i }), bytes);
    // As after a start of the machine, when nothing of them is in memory.
    try shell.exec(&.{ "sync", "-f", dir }, .{});
    for (0..options.torrents) |i| {
        var file = try fs.cwd().openFile(try shell.fmt("{s}/" ++ name_format, .{ dir, i }), .{});
        defer file.close();
        _ = std.os.linux.fadvise(file.handle, 0, 0, std.os.linux.POSIX_FADV.DONTNEED);
    }
}

const name_prefix = "Some.Linux.Distribution.2026.12.x86_64.";
const name_format = name_prefix ++ "{d:0>9}";

/// The request that adds the torrents `first` to `first + count`.
fn addBody(allocator: std.mem.Allocator, first: usize, count: usize, options: Options) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    const w = &out.writer;
    try w.print("--{s}\r\nContent-Disposition: form-data; name=\"stopped\"\r\n\r\n{}\r\n", .{ boundary, options.stopped });
    if (options.skip_checking) try w.print("--{s}\r\nContent-Disposition: form-data; name=\"skip_checking\"\r\n\r\ntrue\r\n", .{boundary});
    var whole: [20]u8 = undefined;
    var last: [20]u8 = undefined;
    const data: [piece_length]u8 = @splat(if (options.polls > 0) 0 else 'd');
    std.crypto.hash.Sha1.hash(&data, &whole, .{});
    std.crypto.hash.Sha1.hash(data[0..100], &last, .{});
    for (first..first + count) |i| {
        try w.print("--{s}\r\nContent-Disposition: form-data; name=\"torrents\"; filename=\"{d}.torrent\"\r\nContent-Type: application/x-bittorrent\r\n\r\n", .{ boundary, i });
        const tracker = "https://tracker.example.org/0123456789abcdef0123456789abcdef/announce";
        try w.writeByte('d');
        if (options.trackers > 0) try w.print("8:announce{d}:{s}", .{ tracker.len, tracker });
        if (options.trackers > 1) {
            try w.writeAll("13:announce-listll");
            for (1..options.trackers) |index| {
                try w.print("{d}:{s}{d:0>2}", .{ tracker.len + 2, tracker, index });
            }
            try w.writeAll("ee");
        }
        try w.print("4:infod6:lengthi{d}e4:name48:" ++ name_format ++ "12:piece lengthi{d}e6:pieces{d}:", .{
            dataSize(options), i, piece_length, options.pieces * 20,
        });
        for (1..options.pieces) |_| try w.writeAll(&whole);
        try w.writeAll(&last);
        try w.writeAll("ee\r\n");
    }
    try w.writeAll("--" ++ boundary ++ "--\r\n");
    return out.toOwnedSlice();
}

test {
    _ = @import("polling.zig");
}

test "polling fixture uses the chosen tracker count and hashes sparse data" {
    const a = std.testing.allocator;
    const zeros: [piece_length]u8 = @splat(0);
    var hashes: [40]u8 = undefined;
    std.crypto.hash.Sha1.hash(&zeros, hashes[0..20], .{});
    std.crypto.hash.Sha1.hash(zeros[0..100], hashes[20..40], .{});
    for ([_]u8{ 0, 1, 8, 32 }) |n| {
        const body = try addBody(a, 0, 1, .{ .pieces = 2, .polls = 1, .trackers = n, .skip_checking = true });
        defer a.free(body);
        try std.testing.expectEqual(n, std.mem.count(u8, body, "https://tracker.example.org/"));
        const pieces = "6:pieces40:";
        const start = (std.mem.indexOf(u8, body, pieces) orelse return error.MissingPieces) + pieces.len;
        try std.testing.expectEqualSlices(u8, &hashes, body[start..][0..40]);
    }
}

test "a request holds torrents that a daemon can read" {
    const allocator = std.testing.allocator;
    const body = try addBody(allocator, 7, 2, .{ .pieces = 3 });
    defer allocator.free(body);
    const begin = std.mem.indexOf(u8, body, "d8:announce").?;
    const torrent = body[begin..std.mem.indexOfPos(u8, body, begin, "\r\n--").?];
    try std.testing.expectEqual(torrent.len, std.mem.lastIndexOf(u8, torrent, "ee").? + 2);
    try std.testing.expect(std.mem.indexOf(u8, torrent, "4:name48:Some.Linux.Distribution.2026.12.x86_64.000000007") != null);
    try std.testing.expectEqual(48, "Some.Linux.Distribution.2026.12.x86_64.000000007".len);
}

test "a large install catches failure when the final torrent is ready" {
    const allocator = std.testing.allocator;
    const rows = [_]Torrent{
        .{ .name = name_prefix ++ "000000000", .state = .@"error", .error_msg = "ProcessFdQuotaExceeded" },
        .{ .name = name_prefix ++ "000000001", .state = .stalledDL },
    };
    const counts = try TorrentCounts.read(allocator, &rows, .{ .torrents = 2 });
    try std.testing.expectEqual(2, counts.total);
    try std.testing.expectEqual(1, counts.ready);
    try std.testing.expectEqual(1, counts.failures);
    try std.testing.expectEqualStrings("ProcessFdQuotaExceeded", counts.first_failure.?.error_msg);
}

test "a large install rejects repeated or unrelated rows" {
    const allocator = std.testing.allocator;
    const first: Torrent = .{ .name = name_prefix ++ "000000000", .state = .stalledDL };
    try std.testing.expectError(error.DuplicateTorrent, TorrentCounts.read(allocator, &.{ first, first }, .{ .torrents = 2 }));
    const unrelated: Torrent = .{ .name = name_prefix ++ "000000002", .state = .stalledDL };
    try std.testing.expectError(error.UnexpectedTorrent, TorrentCounts.read(allocator, &.{ first, unrelated }, .{ .torrents = 2 }));
}

test "large install modes expect distinct states" {
    try std.testing.expect(TorrentState.stalledDL.ready(.{}));
    try std.testing.expect(!TorrentState.queuedDL.ready(.{}));
    try std.testing.expect(TorrentState.queuedDL.ready(.{ .queueing = true }));
    try std.testing.expect(!TorrentState.checkingDL.ready(.{ .queueing = true }));
    try std.testing.expect(TorrentState.stoppedDL.ready(.{ .stopped = true }));
    try std.testing.expect(!TorrentState.stalledUP.ready(.{ .stopped = true }));
    try std.testing.expect(!TorrentState.stalledDL.ready(.{ .existing = true }));
    try std.testing.expect(TorrentState.stalledUP.ready(.{ .existing = true }));
}

test "descriptor limits retain an unlimited hard limit" {
    const limits = FdLimits.parse(
        "Limit                    Soft Limit           Hard Limit           Units\n" ++
            "Max core file size       0                    unlimited            bytes\n" ++
            "Max open files           1024                 unlimited            files\n",
    ).?;
    try std.testing.expectEqualStrings("1024", limits.soft);
    try std.testing.expectEqualStrings("unlimited", limits.hard);
    try std.testing.expectEqual(null, FdLimits.parse("Max open files"));
}
