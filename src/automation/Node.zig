//! A varuna daemon with one torrent, in a transfer scenario.

const std = @import("std");
const printReport = @import("logging").report;
const Shell = @import("shell.zig");
const harness = @import("harness.zig");
const Fixture = @import("fixture.zig");
const thread = @import("thread_compat");

const Node = @This();

shell: *Shell,
name: []const u8,
dir: []const u8,
data_dir: []const u8,
config: harness.DaemonConfig,
info_hash: []const u8,
sid: []const u8 = "",
process: ?Shell.ManagedProcess = null,
starts: usize = 0,
/// A program that runs the daemon, such as strace.
prefix: []const []const u8 = &.{},

pub const Options = struct {
    /// What the node has before it adds the torrent.
    has: enum { nothing, everything } = .nothing,
    transport: []const u8 = "tcp_and_utp",
    encryption: []const u8 = "preferred",
    bind_address: ?[]const u8 = null,
    upload_limit: u64 = 0,
    download_limit: u64 = 0,
    disable_trackers: bool = false,
};

/// Prepares the node's directory. Call `start` and `add` next.
pub fn create(shell: *Shell, work_dir: []const u8, name: []const u8, fixture: Fixture, options: Options) !Node {
    const dir = try shell.path(&.{ work_dir, name });
    const data_dir = try shell.path(&.{ dir, "data" });
    try shell.makePath(data_dir);
    if (options.has == .everything) try fixture.copyTo(shell, data_dir);
    return .{
        .shell = shell,
        .name = try shell.fmt("{s}", .{name}),
        .dir = dir,
        .data_dir = data_dir,
        .info_hash = fixture.info_hash,
        .config = .{
            .ports = .{ .peer = try shell.portOrFree(null), .api = try shell.portOrFree(null) },
            .data_dir = data_dir,
            .transport = options.transport,
            .encryption = options.encryption,
            .bind_address = options.bind_address,
            .upload_limit = options.upload_limit,
            .download_limit = options.download_limit,
            .disable_trackers = options.disable_trackers,
        },
    };
}

/// Starts the daemon. Works again after `stop`, with the same state on disk.
pub fn start(self: *Node) !void {
    self.starts += 1;
    try harness.writeDaemonConfig(self.shell, self.dir, self.config);
    const label = try self.shell.fmt("{s}-{d}", .{ self.name, self.starts });
    self.process = try harness.startDaemon(self.shell, self.dir, label, self.prefix);
    try self.shell.waitForService(&self.process.?, self.config.ports.api, 20_000);
    self.sid = try harness.apiLogin(self.shell, self.config.ports.api);
}

pub fn add(self: *Node, fixture: Fixture) !void {
    const save_path = try harness.urlEncode(self.shell, self.data_dir);
    try harness.apiPostTorrent(self.shell, self.config.ports.api, self.sid, fixture.torrent, save_path);
}

/// Adds the torrent as complete, without a check of the data on disk.
pub fn addUnchecked(self: *Node, fixture: Fixture) !void {
    const shell = self.shell;
    try shell.exec(&.{
        "curl",                                                                              "-sf",
        "-b",                                                                                try harness.cookieHeader(shell, self.sid),
        "-F",                                                                                try shell.fmt("torrents=@{s}", .{fixture.torrent}),
        "-F",                                                                                try shell.fmt("savepath={s}", .{self.data_dir}),
        "-F",                                                                                "skip_checking=true",
        try shell.fmt("http://127.0.0.1:{d}/api/v2/torrents/add", .{self.config.ports.api}),
    }, .{});
}

/// Adds the torrent and checks the data that is already on disk.
pub fn addAndCheck(self: *Node, fixture: Fixture, expected_progress: f64) !void {
    try self.add(fixture);
    try self.post("/api/v2/torrents/recheck", try self.shell.fmt("hashes={s}", .{self.info_hash}));
    try self.waitForProgress(expected_progress, 30);
}

pub fn stop(self: *Node) void {
    if (self.process) |*process| process.stop();
}

/// Starts the daemon again and waits until it lists its torrent: it takes the
/// torrents of the last run back a moment after its API answers.
pub fn startAgain(self: *Node) !void {
    try self.start();
    const deadline = Shell.nowSeconds() + 20;
    while (Shell.nowSeconds() < deadline) {
        if (self.progress()) |_| return else |err| if (err != error.UnexpectedTorrentCount) return err;
        thread.sleep(20 * std.time.ns_per_ms);
    }
    return error.UnexpectedTorrentCount;
}

/// Ends the daemon with SIGKILL.
pub fn crash(self: *Node) void {
    if (self.process) |*process| process.crash();
}

pub fn post(self: *Node, path: []const u8, body: []const u8) !void {
    try harness.apiPostForm(self.shell, self.config.ports.api, self.sid, path, body);
}

/// Tells this node to connect to another one. Needs a bind address on the other.
pub fn connectTo(self: *Node, other: *const Node) !void {
    try self.post("/api/v2/torrents/addPeers", try self.shell.fmt("hashes={s}&peers={s}:{d}", .{
        self.info_hash, other.config.bind_address.?, other.config.ports.peer,
    }));
}

pub fn progress(self: *Node) !f64 {
    const snapshots = try harness.apiTorrentSnapshots(self.shell, self.config.ports.api, self.sid);
    defer harness.freeSnapshots(self.shell.allocator, snapshots);
    if (snapshots.len != 1) return error.UnexpectedTorrentCount;
    return snapshots[0].progress;
}

pub fn waitForProgress(self: *Node, wanted: f64, timeout_seconds: u64) !void {
    const begin = Shell.nowSeconds();
    const deadline = begin + @as(f64, @floatFromInt(timeout_seconds));
    var last: f64 = 0;
    while (Shell.nowSeconds() < deadline) {
        last = try self.progress();
        if (last >= wanted) {
            printReport("{s} is at {d:.3} after {d:.1} s\n", .{ self.name, last, Shell.nowSeconds() - begin });
            return;
        }
        if (self.process.?.hasExited()) return error.DaemonExited;
        thread.sleep(50 * std.time.ns_per_ms);
    }
    printReport("{s} is at {d:.4} instead of {d:.4} after {d} s\n", .{ self.name, last, wanted, timeout_seconds });
    self.process.?.printLogs();
    return error.Timeout;
}

/// Peers can only be added once the event loop knows the torrent.
pub fn waitUntilActive(self: *Node) !void {
    const deadline = Shell.nowSeconds() + 20;
    while (Shell.nowSeconds() < deadline) {
        const snapshots = try harness.apiTorrentSnapshots(self.shell, self.config.ports.api, self.sid);
        defer harness.freeSnapshots(self.shell.allocator, snapshots);
        if (snapshots.len == 1) {
            const state = snapshots[0].state;
            if (std.mem.eql(u8, state, "downloading") or std.mem.eql(u8, state, "stalledDL")) return;
            if (std.mem.eql(u8, state, "error")) return error.TorrentFailed;
        }
        thread.sleep(50 * std.time.ns_per_ms);
    }
    return error.Timeout;
}

/// A number from the torrent's properties, such as `nb_connections`.
pub fn property(self: *Node, key: []const u8) !u64 {
    const response = try harness.apiGet(self.shell, self.config.ports.api, self.sid, try self.shell.fmt(
        "/api/v2/torrents/properties?hash={s}",
        .{self.info_hash},
    ));
    defer self.shell.allocator.free(response);
    var parsed = try std.json.parseFromSlice(std.json.Value, self.shell.allocator, response, .{});
    defer parsed.deinit();
    if (parsed.value != .object) return error.UnexpectedJson;
    return harness.jsonU64(parsed.value.object.get(key) orelse return error.MissingProperty);
}

pub fn waitForProperty(self: *Node, key: []const u8, minimum: u64, timeout_seconds: u64) !void {
    const deadline = Shell.nowSeconds() + @as(f64, @floatFromInt(timeout_seconds));
    while (Shell.nowSeconds() < deadline) {
        if (try self.property(key) >= minimum) return;
        thread.sleep(50 * std.time.ns_per_ms);
    }
    printReport("{s}: {s} did not reach {d} in {d} s\n", .{ self.name, key, minimum, timeout_seconds });
    self.process.?.printLogs();
    return error.Timeout;
}
