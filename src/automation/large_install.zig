//! `zig build perf-large-install`: adds many small torrents to a running daemon
//! and asks for the lists that a client shows. A prober asks for the version all
//! the time, so its slowest answer is the longest pause of the event loop.

const std = @import("std");
const Shell = @import("shell.zig");
const Node = @import("Node.zig");
const Fixture = @import("fixture.zig");
const perf_history = @import("perf_history.zig");
const thread = @import("thread_compat");
const sync = @import("sync_compat");
const fs = @import("fs_compat");

const usage_text =
    \\usage: zig build perf-large-install -Doptimize=ReleaseFast [-- options]
    \\  --torrents N   torrents to add (default 10000)
    \\  --batch N      torrents in one request (default 1)
    \\  --stopped      add them stopped, so that no file is created
    \\  --queueing     let the queue hold back all but a few
    \\  --pieces N     pieces of each torrent (default 1); its data is not created
    \\  --existing     create the data first, and measure until all torrents seed
    \\  --skip-checking  with --existing: add them without a check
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
        } else if (has_value and std.mem.eql(u8, args[i], "--torrents")) {
            i += 1;
            options.torrents = try std.fmt.parseInt(usize, args[i], 10);
        } else if (has_value and std.mem.eql(u8, args[i], "--batch")) {
            i += 1;
            options.batch = try std.fmt.parseInt(usize, args[i], 10);
        } else if (has_value and std.mem.eql(u8, args[i], "--pieces")) {
            i += 1;
            options.pieces = try std.fmt.parseInt(usize, args[i], 10);
        } else {
            std.debug.print("unknown argument: {s}\n{s}", .{ args[i], usage_text });
            return error.InvalidArgument;
        }
    }
    if (options.batch == 0 or options.pieces == 0) return error.InvalidArgument;
    // A torrent of many pieces would fill the disk.
    if (options.pieces > 1 and !options.stopped and !options.existing) return error.InvalidArgument;
    if (options.skip_checking and !options.existing) return error.InvalidArgument;
    if (options.existing and (options.stopped or options.queueing or dataSize(options) > 1 << 30)) return error.InvalidArgument;

    const dir = try shell.createTempDir("varuna-large-install");
    errdefer std.debug.print("logs: {s}\n", .{dir});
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
    if (options.queueing) try node.post("/api/v2/app/setPreferences", "json={\"queueing_enabled\":true}");
    const cookie = try shell.fmt("SID={s}", .{node.sid});

    var prober: Prober = .{ .client = .{ .port = node.config.ports.api, .cookie = cookie } };
    const probing = try std.Thread.spawn(.{}, Prober.run, .{&prober});
    defer {
        prober.stop.store(true, .release);
        probing.join();
    }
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
        if (!std.mem.eql(u8, client.body.items, "Ok.")) return error.TorrentNotAdded;
        added += count;
    }
    phase.end("add", 0);
    if (options.existing) {
        phase = .begin(&prober);
        while (true) : (thread.sleep(100 * std.time.ns_per_ms)) {
            try client.send("GET", "/api/v2/torrents/info", "", "");
            const reply = client.body.items;
            if (std.mem.indexOf(u8, reply, "\"error\"") != null) return error.TorrentFailed;
            if (std.mem.count(u8, reply, "\"state\":\"stalledUP\"") == options.torrents) break;
        }
        phase.end("until all seed", client.body.items.len);
    }
    std.debug.print("  slowest request: {d:.1} ms\n", .{slowest_add * 1000});

    if (!options.stopped and !options.queueing and !options.existing) {
        phase = .begin(&prober);
        const last = try shell.fmt("/api/v2/torrents/info?hashes={x}", .{&try infoHash(shell.allocator, options.torrents - 1, options)});
        while (true) : (thread.sleep(50 * std.time.ns_per_ms)) {
            try client.send("GET", last, "", "");
            const reply = client.body.items;
            if (std.mem.indexOf(u8, reply, "\"state\"") == null) return error.TorrentNotAdded;
            if (std.mem.indexOf(u8, reply, "\"queued") == null and std.mem.indexOf(u8, reply, "\"checking") == null) break;
        }
        phase.end("until the last one runs", 0);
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
        client.send("GET", path, "", "") catch |err| std.debug.print("  {s}: {t}\n", .{ path, err });
        phase.end(path, client.body.items.len);
    }

    const cpu_before = try perf_history.cpuSeconds(shell, &node);
    phase = .begin(&prober);
    // Long enough for everything that the daemon does from time to time.
    thread.sleep(35 * std.time.ns_per_s);
    phase.end("35 s without a request", 0);
    std.debug.print("  CPU: {d:.1} % of a core\n", .{(try perf_history.cpuSeconds(shell, &node) - cpu_before) / 35 * 100});
    std.debug.print("memory: {d:.0} MiB, at most {d:.0} MiB\n", .{ try perf_history.statusMib(shell, &node, "VmRSS:"), try perf_history.statusMib(shell, &node, "VmHWM:") });

    const begin = Shell.nowSeconds();
    node.stop();
    std.debug.print("exit: {d:.2} s\n", .{Shell.nowSeconds() - begin});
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
        std.debug.print("{s}: {d:.3} s, {d:.1} MiB, longest pause {d:.1} ms, average {d:.2} ms, {d} of {d} above {d} ms\n", .{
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
                if (!self.stop.load(.acquire)) std.debug.print("  the prober got no answer: {t}\n", .{err});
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
const Client = struct {
    const net = @import("net_compat");
    const posix = @import("posix_compat");
    const allocator = std.heap.smp_allocator;

    port: u16,
    cookie: []const u8,
    fd: posix.fd_t = -1,
    /// Body of the last reply.
    body: std.ArrayList(u8) = .empty,
    in: std.ArrayList(u8) = .empty,

    fn deinit(self: *Client) void {
        self.close();
        self.body.deinit(allocator);
        self.in.deinit(allocator);
    }

    fn close(self: *Client) void {
        if (self.fd >= 0) posix.close(self.fd);
        self.fd = -1;
        self.in.clearRetainingCapacity();
    }

    fn send(self: *Client, method: []const u8, path: []const u8, content_type: []const u8, body: []const u8) !void {
        self.body.clearRetainingCapacity();
        errdefer self.close();
        if (self.fd < 0) {
            const address = net.Address.initIp4(.{ 127, 0, 0, 1 }, self.port);
            self.fd = try posix.socket(posix.AF.INET, posix.SOCK.STREAM | posix.SOCK.CLOEXEC, 0);
            try posix.connect(self.fd, &address.any, address.getOsSockLen());
        }
        // In one piece, or the kernel holds back the body for 40 ms.
        const request = try std.fmt.allocPrint(allocator, "{s} {s} HTTP/1.1\r\nHost: varuna\r\nCookie: {s}\r\nContent-Type: {s}\r\nContent-Length: {d}\r\n\r\n{s}", .{
            method, path, self.cookie, content_type, body.len, body,
        });
        defer allocator.free(request);
        try self.sendAll(request);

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
            std.debug.print("  {s}: {s} {s}\n", .{ path, headers[0..@min(headers.len, 30)], self.body.items[0..@min(self.body.items.len, 200)] });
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

const name_format = "Some.Linux.Distribution.2026.12.x86_64.{d:0>9}";

/// The request that adds the torrents `first` to `first + count`.
fn addBody(allocator: std.mem.Allocator, first: usize, count: usize, options: Options) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    const w = &out.writer;
    try w.print("--{s}\r\nContent-Disposition: form-data; name=\"stopped\"\r\n\r\n{}\r\n", .{ boundary, options.stopped });
    if (options.skip_checking) try w.print("--{s}\r\nContent-Disposition: form-data; name=\"skip_checking\"\r\n\r\ntrue\r\n", .{boundary});
    var whole: [20]u8 = undefined;
    var last: [20]u8 = undefined;
    const data: [piece_length]u8 = @splat('d');
    std.crypto.hash.Sha1.hash(&data, &whole, .{});
    std.crypto.hash.Sha1.hash(data[0..100], &last, .{});
    for (first..first + count) |i| {
        try w.print("--{s}\r\nContent-Disposition: form-data; name=\"torrents\"; filename=\"{d}.torrent\"\r\nContent-Type: application/x-bittorrent\r\n\r\n", .{ boundary, i });
        const tracker = "https://tracker.example.org/0123456789abcdef0123456789abcdef/announce";
        try w.print("d8:announce{d}:{s}4:infod6:lengthi{d}e4:name48:" ++ name_format ++ "12:piece lengthi{d}e6:pieces{d}:", .{
            tracker.len, tracker, dataSize(options), i, piece_length, options.pieces * 20,
        });
        for (1..options.pieces) |_| try w.writeAll(&whole);
        try w.writeAll(&last);
        try w.writeAll("ee\r\n");
    }
    try w.writeAll("--" ++ boundary ++ "--\r\n");
    return out.toOwnedSlice();
}

/// Of one torrent that `addBody` makes.
fn infoHash(allocator: std.mem.Allocator, index: usize, options: Options) ![20]u8 {
    const body = try addBody(allocator, index, 1, options);
    defer allocator.free(body);
    const start = std.mem.indexOf(u8, body, "4:infod").? + "4:info".len;
    var hash: [20]u8 = undefined;
    std.crypto.hash.Sha1.hash(body[start .. std.mem.lastIndexOf(u8, body, "ee\r\n").? + 1], &hash, .{});
    return hash;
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
