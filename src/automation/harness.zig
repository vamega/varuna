//! Building blocks for the integration harnesses: the tracker, varuna daemons
//! and the qBittorrent-compatible API. The scenarios are in the files that import
//! this one.

const std = @import("std");
const printReport = @import("logging").report;
const builtin = @import("builtin");
const Shell = @import("shell.zig");

const fs = @import("fs_compat");
const thread = @import("thread_compat");

pub const DaemonPorts = struct {
    peer: u16,
    api: u16,
};

/// The IO backend that users of this system get.
pub const default_backend = if (builtin.os.tag == .macos) "kqueue_posix" else "io_uring";
pub const RestartCase = struct {
    backend: []const u8,
    signal: std.posix.SIG,
};

/// Alternate backend restarts are explicit so a new backend cannot silently
/// change which termination paths the harness covers.
pub const alternate_restart_cases: []const RestartCase = if (builtin.os.tag == .linux)
    &.{
        .{ .backend = "epoll_mmap", .signal = .TERM },
        .{ .backend = "epoll_posix", .signal = .KILL },
    }
else if (builtin.os.tag == .macos)
    &.{
        .{ .backend = "kqueue_mmap", .signal = .TERM },
        .{ .backend = "kqueue_mmap", .signal = .KILL },
    }
else
    &.{};
pub const matrix_backends = if (builtin.os.tag == .macos)
    "kqueue_posix kqueue_mmap"
else
    "io_uring epoll_posix epoll_mmap";

pub const TorrentSnapshot = struct {
    hash: []const u8 = "",
    name: []const u8 = "",
    progress: f64 = 0,
    downloaded: u64 = 0,
    wasted: u64 = 0,
    total_size: u64 = 0,
    dl_speed: u64 = 0,
    state: []const u8 = "",
};

pub fn createTorrent(
    shell: *Shell,
    input_path: []const u8,
    output_path: []const u8,
    tracker_url: []const u8,
    web_seed_url: ?[]const u8,
    piece_length: ?u64,
) !void {
    var argv = std.ArrayList([]const u8).empty;
    defer argv.deinit(shell.allocator);
    try argv.appendSlice(shell.allocator, &.{
        try shell.path(&.{ shell.root, "zig-out/bin/varuna-tools" }),
        "create",
        "-a",
        tracker_url,
    });
    if (web_seed_url) |url| {
        try argv.appendSlice(shell.allocator, &.{ "-w", url });
    }
    if (piece_length) |len| {
        try argv.appendSlice(shell.allocator, &.{ "-l", try shell.fmt("{d}", .{len}) });
    }
    try argv.appendSlice(shell.allocator, &.{ "-o", output_path, input_path });
    try shell.exec(argv.items, .{});
}

pub fn writeTrackerConfig(
    shell: *Shell,
    tracker_dir: []const u8,
    host: []const u8,
    port: u16,
    info_hashes: []const []const u8,
) ![]const u8 {
    const whitelist_path = try shell.path(&.{ tracker_dir, "whitelist.txt" });
    const config_path = try shell.path(&.{ tracker_dir, "opentracker.conf" });
    var whitelist = std.ArrayList(u8).empty;
    defer whitelist.deinit(shell.allocator);
    for (info_hashes) |info_hash| {
        try whitelist.print(shell.allocator, "{s}\n", .{info_hash});
    }
    try shell.writeFile(whitelist_path, whitelist.items);
    const whitelist_line = if (info_hashes.len > 0)
        try shell.fmt("access.whitelist {s}\n", .{whitelist_path})
    else
        "";
    try shell.writeFile(config_path, try shell.fmt(
        \\listen.tcp {s}:{d}
        \\tracker.rootdir {s}
        \\{s}
        \\
    , .{ host, port, tracker_dir, whitelist_line }));
    return config_path;
}

pub fn opentrackerArgv(shell: *Shell, config_path: []const u8) ![]const []const u8 {
    const vendored_bin = try shell.path(&.{ shell.root, ".tools/opentracker/usr/bin/opentracker" });
    if (shell.fileExists(vendored_bin)) {
        const lib_path = try shell.path(&.{ shell.root, ".tools/opentracker/usr/lib" });
        const ld = if (shell.envOpt("LD_LIBRARY_PATH")) |existing|
            try shell.fmt("LD_LIBRARY_PATH={s}:{s}", .{ lib_path, existing })
        else
            try shell.fmt("LD_LIBRARY_PATH={s}", .{lib_path});
        return try shell.arena.allocator().dupe([]const u8, &.{ "env", ld, vendored_bin, "-f", config_path });
    }

    if (try findExecutable(shell, "opentracker")) |bin| {
        return try shell.arena.allocator().dupe([]const u8, &.{ bin, "-f", config_path });
    }

    try maybeStageDebianPackage(shell, "libowfat0t64");
    try maybeStageDebianPackage(shell, "opentracker");
    if (shell.fileExists(vendored_bin)) {
        const lib_path = try shell.path(&.{ shell.root, ".tools/opentracker/usr/lib" });
        const ld = if (shell.envOpt("LD_LIBRARY_PATH")) |existing|
            try shell.fmt("LD_LIBRARY_PATH={s}:{s}", .{ lib_path, existing })
        else
            try shell.fmt("LD_LIBRARY_PATH={s}", .{lib_path});
        return try shell.arena.allocator().dupe([]const u8, &.{ "env", ld, vendored_bin, "-f", config_path });
    }

    printReport("opentracker not found; install via nix shell nixpkgs#opentracker or apt\n", .{});
    return error.MissingOpentracker;
}

pub fn maybeStageDebianPackage(shell: *Shell, package: []const u8) !void {
    if ((try findExecutable(shell, "apt-get")) == null or (try findExecutable(shell, "dpkg-deb")) == null) return;

    const tools_dir = try shell.path(&.{ shell.root, ".tools/opentracker" });
    const marker = try shell.path(&.{ tools_dir, try shell.fmt(".{s}.ready", .{package}) });
    if (shell.fileExists(marker)) return;

    try shell.makePath(tools_dir);
    const tmp = try shell.createTempDir("varuna-opentracker-deb");
    defer shell.removeTree(tmp);

    shell.exec(&.{ "apt-get", "download", package }, .{ .cwd = tmp }) catch return;

    var dir = try fs.cwd().openDir(tmp, .{ .iterate = true });
    defer dir.close();
    var it = dir.iterate();
    while (try it.next()) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".deb")) continue;
        try shell.exec(&.{ "dpkg-deb", "-x", try shell.path(&.{ tmp, entry.name }), tools_dir }, .{});
    }
    try shell.writeFile(marker, "ready\n");
}

pub fn findExecutable(shell: *Shell, name: []const u8) !?[]const u8 {
    const path_env = shell.envOpt("PATH") orelse return null;
    var it = std.mem.tokenizeScalar(u8, path_env, ':');
    while (it.next()) |dir| {
        const candidate = try shell.path(&.{ dir, name });
        fs.cwd().access(candidate, .{}) catch continue;
        return candidate;
    }
    return null;
}

pub const DaemonConfig = struct {
    log_level: []const u8 = "info",
    ports: DaemonPorts,
    /// Where torrents without a save path go.
    data_dir: []const u8,
    allowed_roots: ?[]const []const u8 = null,
    backend: []const u8 = default_backend,
    transport: []const u8 = "tcp_and_utp",
    encryption: []const u8 = "preferred",
    /// Local address of the daemon's peer connections. Loopback peers need one
    /// each, because the daemon and qBittorrent tell and ban peers by address.
    bind_address: ?[]const u8 = null,
    bind_device: ?[]const u8 = null,
    dns: ?[]const u8 = null,
    api_bind: ?[]const []const u8 = &.{"127.0.0.1"},
    api_device: ?[]const []const u8 = null,
    /// Bytes per second; zero is unlimited.
    upload_limit: u64 = 0,
    download_limit: u64 = 0,
    disable_trackers: bool = false,
    /// Turns on DHT and PEX. Without them a daemon on a loopback tracker cannot
    /// reach anything outside this machine.
    public: bool = false,
};

pub fn writeDaemonConfig(shell: *Shell, daemon_dir: []const u8, config: DaemonConfig) !void {
    const bind_line = if (config.bind_address) |address|
        try shell.fmt("bind_address = \"{s}\"\n", .{address})
    else
        "";
    const device_line = if (config.bind_device) |device|
        try shell.fmt("bind_device = \"{s}\"\n", .{device})
    else
        "";
    try shell.writeFile(try shell.path(&.{ daemon_dir, "varuna.toml" }), try shell.fmt(
        \\[daemon]
        \\io_backend = "{s}"
        \\api_port = {d}
        \\api_username = "admin"
        \\api_password = "adminadmin"
        \\{s}{s}
        \\[logging]
        \\level = "{s}"
        \\[storage]
        \\data_dir = "{s}"
        \\{s}
        \\resume_db = "{s}/resume.db"
        \\
        \\[network]
        \\port_min = {d}
        \\port_max = {d}
        \\dht = {}
        \\pex = {}
        \\disable_trackers = {}
        \\encryption = "{s}"
        \\transport = "{s}"
        \\ul_limit = {d}
        \\dl_limit = {d}
        \\{s}{s}{s}
    , .{
        config.backend,
        config.ports.api,
        try listLine(shell, "api_bind", config.api_bind),
        try listLine(shell, "api_device", config.api_device),
        config.log_level,
        config.data_dir,
        try listLine(shell, "allowed_roots", config.allowed_roots),
        daemon_dir,
        config.ports.peer,
        config.ports.peer,
        config.public,
        config.public,
        config.disable_trackers,
        config.encryption,
        config.transport,
        config.upload_limit,
        config.download_limit,
        bind_line,
        device_line,
        if (config.dns) |mode| try shell.fmt("dns = \"{s}\"\n", .{mode}) else "",
    }));
}

/// One value is written without brackets, as people did when only that worked.
fn listLine(shell: *Shell, name: []const u8, values: ?[]const []const u8) ![]const u8 {
    const all = values orelse return "";
    if (all.len == 1 and !std.mem.eql(u8, name, "allowed_roots")) return shell.fmt("{s} = \"{s}\"\n", .{ name, all[0] });
    var line: std.Io.Writer.Allocating = .init(shell.arena.allocator());
    try line.writer.print("{s} = [", .{name});
    for (all) |value| try line.writer.print("\"{s}\", ", .{value});
    try line.writer.writeAll("]\n");
    return line.written();
}

/// Starts the daemon that `zig build` installed, or the one in `VARUNA_PROGRAM`,
/// which must be an absolute path. A `prefix` runs it under another
/// program, such as strace.
pub fn startDaemon(shell: *Shell, daemon_dir: []const u8, label: []const u8, prefix: []const []const u8) !Shell.ManagedProcess {
    const argv = try std.mem.concat(shell.arena.allocator(), []const u8, &.{ prefix, &.{shell.envOpt("VARUNA_PROGRAM") orelse try shell.path(&.{ shell.root, "zig-out/bin/varuna" })} });
    return try shell.spawnLogged(argv, .{
        .cwd = daemon_dir,
        // The daemon keeps its DHT table under HOME. Do not touch the user's.
        .home = daemon_dir,
        .stdout_log = try shell.path(&.{ daemon_dir, try shell.fmt("{s}.stdout.log", .{label}) }),
        .stderr_log = try shell.path(&.{ daemon_dir, try shell.fmt("{s}.stderr.log", .{label}) }),
        .must_stop_cleanly = true,
        // strace writes a stack for each call, which takes minutes on a busy machine.
        .stop_timeout_seconds = if (prefix.len > 0) 180 else 30,
    });
}

/// Starts a tracker for one torrent and waits until it accepts connections.
pub fn startTracker(shell: *Shell, tracker_dir: []const u8, port: u16, info_hash: []const u8) !Shell.ManagedProcess {
    return try startTrackerFor(shell, tracker_dir, port, &.{info_hash});
}

/// Like `startTracker`, for every hash of one or more torrents.
pub fn startTrackerFor(shell: *Shell, tracker_dir: []const u8, port: u16, info_hashes: []const []const u8) !Shell.ManagedProcess {
    // opentracker does not support macOS.
    const argv: []const []const u8 = if (builtin.os.tag == .macos)
        &.{ try shell.path(&.{ shell.root, "zig-out/bin/varuna-automation" }), "tiny-tracker", try shell.fmt("{d}", .{port}) }
    else
        try opentrackerArgv(shell, try writeTrackerConfig(shell, tracker_dir, "127.0.0.1", port, info_hashes));
    var tracker = try shell.spawnLogged(argv, .{
        .cwd = tracker_dir,
        .stdout_log = try shell.path(&.{ tracker_dir, "stdout.log" }),
        .stderr_log = try shell.path(&.{ tracker_dir, "stderr.log" }),
    });
    errdefer tracker.stop();
    try shell.waitForService(&tracker, port, 10_000);
    return tracker;
}

pub fn parseInfoHash(shell: *Shell, inspect_output: []const u8) ![]const u8 {
    return try parseField(shell, inspect_output, "info_hash") orelse error.MissingInfoHash;
}

/// Reads a line `name=value` from the output of `varuna-tools inspect`.
pub fn parseField(shell: *Shell, inspect_output: []const u8, name: []const u8) !?[]const u8 {
    var it = std.mem.splitScalar(u8, inspect_output, '\n');
    while (it.next()) |line| {
        if (line.len > name.len and line[name.len] == '=' and std.mem.startsWith(u8, line, name)) {
            return try shell.fmt("{s}", .{line[name.len + 1 ..]});
        }
    }
    return null;
}

pub fn apiLogin(shell: *Shell, port: u16) ![]const u8 {
    return try apiLoginHostRequired(shell, "127.0.0.1", port, "admin", "adminadmin");
}

pub fn apiLoginHostRequired(shell: *Shell, host: []const u8, port: u16, username: []const u8, password: []const u8) ![]const u8 {
    return (try apiLoginHost(shell, host, port, username, password)) orelse error.LoginFailed;
}

pub fn parseSessionCookie(cookie_jar: []const u8) ?struct { name: []const u8, value: []const u8 } {
    var it = std.mem.splitScalar(u8, cookie_jar, '\n');
    while (it.next()) |line| {
        if (line.len == 0) continue;
        // Netscape cookie-jar lines start with `#HttpOnly_` for HttpOnly cookies,
        // while ordinary comments begin with `# ` or `#`.
        if (line[0] == '#' and !std.mem.startsWith(u8, line, "#HttpOnly_")) continue;
        var fields = std.mem.tokenizeAny(u8, line, " \t\r\n");
        var prev: ?[]const u8 = null;
        var last: ?[]const u8 = null;
        while (fields.next()) |field| {
            prev = last;
            last = field;
        }
        const name = prev orelse continue;
        const value = last orelse continue;
        if (std.mem.eql(u8, name, "SID") or std.mem.startsWith(u8, name, "QBT_SID_")) {
            return .{ .name = name, .value = value };
        }
    }
    return null;
}

/// Formats a `Cookie` argument for `curl -b` or an HTTP `Cookie:` header.
/// Preserves `name=value` cookies returned by `apiLoginHost` (such as
/// `SID=...` or qBittorrent 5.3.2's `QBT_SID_<port>=...`), and prefixes bare
/// tokens with `SID=`.
pub fn cookieHeader(shell: *Shell, sid: []const u8) ![]const u8 {
    if (std.mem.indexOfScalar(u8, sid, '=') != null) return sid;
    return try shell.fmt("SID={s}", .{sid});
}

pub fn apiLoginHost(shell: *Shell, host: []const u8, port: u16, username: []const u8, password: []const u8) !?[]const u8 {
    const url = try shell.fmt("http://{s}:{d}/api/v2/auth/login", .{ host, port });
    const username_arg = try shell.fmt("username={s}", .{username});
    const password_arg = try shell.fmt("password={s}", .{password});
    const result = try shell.execCapture(&.{ "curl", "-s", "-c", "-", url, "--data-urlencode", username_arg, "--data-urlencode", password_arg }, .{});
    defer result.deinit(shell.allocator);
    const cookie = parseSessionCookie(result.stdout) orelse return null;
    return try shell.fmt("{s}={s}", .{ cookie.name, cookie.value });
}

pub fn apiPostTorrent(shell: *Shell, port: u16, sid: []const u8, torrent_path: []const u8, encoded_save_path: []const u8) !void {
    const url = try shell.fmt("http://127.0.0.1:{d}/api/v2/torrents/add?savepath={s}", .{ port, encoded_save_path });
    const cookie = try cookieHeader(shell, sid);
    const data_arg = try shell.fmt("@{s}", .{torrent_path});
    try shell.exec(&.{ "curl", "-s", "-b", cookie, url, "--data-binary", data_arg }, .{});
}

pub fn apiPostForm(shell: *Shell, port: u16, sid: []const u8, path: []const u8, body: []const u8) !void {
    const url = try shell.fmt("http://127.0.0.1:{d}{s}", .{ port, path });
    const cookie = try cookieHeader(shell, sid);
    try shell.exec(&.{ "curl", "-s", "-b", cookie, url, "-d", body }, .{});
}

/// Returns the body of the response, whatever its status. The caller frees it.
pub fn apiGet(shell: *Shell, port: u16, sid: []const u8, path: []const u8) ![]u8 {
    const url = try shell.fmt("http://127.0.0.1:{d}{s}", .{ port, path });
    const cookie = try cookieHeader(shell, sid);
    const result = try shell.execCapture(&.{ "curl", "-s", "-b", cookie, url }, .{ .quiet = true });
    shell.allocator.free(result.stderr);
    return result.stdout;
}

pub fn apiTorrentSnapshots(shell: *Shell, port: u16, sid: []const u8) ![]TorrentSnapshot {
    const response = try apiGet(shell, port, sid, "/api/v2/torrents/info");
    defer shell.allocator.free(response);

    var parsed = try std.json.parseFromSlice(std.json.Value, shell.allocator, response, .{});
    defer parsed.deinit();
    if (parsed.value != .array) return error.UnexpectedJson;

    const items = parsed.value.array.items;
    const snapshots = try shell.allocator.alloc(TorrentSnapshot, items.len);
    errdefer shell.allocator.free(snapshots);

    for (items, 0..) |item, idx| {
        var snapshot = TorrentSnapshot{};
        if (item == .object) {
            const object = item.object;
            snapshot.hash = try dupeJsonString(shell.allocator, object.get("hash"));
            snapshot.name = try dupeJsonString(shell.allocator, object.get("name"));
            snapshot.progress = jsonFloat(object.get("progress"));
            snapshot.downloaded = jsonU64(object.get("downloaded"));
            snapshot.wasted = jsonU64(object.get("total_wasted"));
            snapshot.total_size = jsonU64(object.get("size"));
            snapshot.dl_speed = jsonU64(object.get("dlspeed"));
            snapshot.state = try dupeJsonString(shell.allocator, object.get("state"));
        }
        snapshots[idx] = snapshot;
    }
    return snapshots;
}

pub fn dupeJsonString(allocator: std.mem.Allocator, value: ?std.json.Value) ![]const u8 {
    if (value) |v| {
        if (v == .string) return try allocator.dupe(u8, v.string);
    }
    return "";
}

pub fn jsonFloat(value: ?std.json.Value) f64 {
    const v = value orelse return 0;
    return switch (v) {
        .float => |f| f,
        .integer => |i| @floatFromInt(i),
        .number_string => |s| std.fmt.parseFloat(f64, s) catch 0,
        else => 0,
    };
}

pub fn jsonU64(value: ?std.json.Value) u64 {
    const v = value orelse return 0;
    return switch (v) {
        .integer => |i| if (i > 0) @intCast(i) else 0,
        .float => |f| if (f > 0) @intFromFloat(f) else 0,
        .number_string => |s| std.fmt.parseInt(u64, s, 10) catch 0,
        else => 0,
    };
}

pub fn freeSnapshots(allocator: std.mem.Allocator, snapshots: []TorrentSnapshot) void {
    if (snapshots.len == 0) return;
    for (snapshots) |snapshot| {
        if (snapshot.hash.len > 0) allocator.free(snapshot.hash);
        if (snapshot.name.len > 0) allocator.free(snapshot.name);
        if (snapshot.state.len > 0) allocator.free(snapshot.state);
    }
    allocator.free(snapshots);
}

pub fn apiPostTorrentMultipart(shell: *Shell, host: []const u8, port: u16, sid: []const u8, torrent_path: []const u8, save_path: []const u8) !void {
    const url = try shell.fmt("http://{s}:{d}/api/v2/torrents/add", .{ host, port });
    const cookie = try cookieHeader(shell, sid);
    const torrent_form = try shell.fmt("torrents=@{s}", .{torrent_path});
    const save_form = try shell.fmt("savepath={s}", .{save_path});
    try shell.exec(&.{ "curl", "-s", "-b", cookie, url, "-F", torrent_form, "-F", save_form }, .{});
}

pub fn waitForFirstTorrentComplete(shell: *Shell, port: u16, sid: []const u8, timeout_seconds: u64) !void {
    const deadline_ms = wallMilliTimestamp() + @as(i64, @intCast(timeout_seconds)) * std.time.ms_per_s;
    var poll_ms: u64 = 50;
    var progress: f64 = 0;
    while (true) {
        const snapshots = try apiTorrentSnapshots(shell, port, sid);
        defer freeSnapshots(shell.allocator, snapshots);
        if (snapshots.len > 0) {
            progress = snapshots[0].progress;
            if (progress >= 1.0) return;
        }
        const now_ms = wallMilliTimestamp();
        if (now_ms >= deadline_ms) break;
        const remaining_ms: u64 = @intCast(deadline_ms - now_ms);
        thread.sleep(@min(poll_ms, remaining_ms) * std.time.ns_per_ms);
        poll_ms = @min(poll_ms * 2, 250);
    }
    printReport("timed out waiting for seeder to become complete (progress={d:.4})\n", .{progress});
    return error.Timeout;
}

pub fn torrentInfoHash(shell: *Shell, torrent_path: []const u8) ![]const u8 {
    const inspect = try shell.execCapture(&.{ try shell.path(&.{ shell.root, "zig-out/bin/varuna-tools" }), "inspect", torrent_path }, .{});
    defer inspect.deinit(shell.allocator);
    return try parseInfoHash(shell, inspect.stdout);
}

pub fn torrentName(shell: *Shell, torrent_path: []const u8) ![]const u8 {
    const inspect = try shell.execCapture(&.{ try shell.path(&.{ shell.root, "zig-out/bin/varuna-tools" }), "inspect", torrent_path }, .{});
    defer inspect.deinit(shell.allocator);
    var it = std.mem.splitScalar(u8, inspect.stdout, '\n');
    while (it.next()) |line| {
        if (std.mem.startsWith(u8, line, "name=")) return try shell.fmt("{s}", .{line["name=".len..]});
    }
    return error.MissingTorrentName;
}

/// Writes data in which no two pieces are equal, so that a piece in the wrong
/// place or file shows in a comparison. The same name gives the same data.
pub fn createPatternFile(path: []const u8, bytes: u64) !void {
    try writeRandomFile(path, bytes, std.hash.Wyhash.hash(0, fs.path.basename(path)));
}

pub fn writeRandomFile(path: []const u8, bytes: u64, seed: u64) !void {
    var file = try fs.cwd().createFile(path, .{ .truncate = true });
    defer file.close();
    var prng = std.Random.DefaultPrng.init(seed);
    var buf: [64 * 1024]u8 = undefined;
    var left = bytes;
    while (left > 0) {
        const n: usize = @intCast(@min(left, buf.len));
        prng.random().bytes(buf[0..n]);
        try file.writeAll(buf[0..n]);
        left -= n;
    }
}

test "pattern files differ in every block and between names" {
    const block = 16 * 1024;
    var shell = try Shell.initForTest(std.testing.allocator, std.testing.io);
    defer shell.deinit();
    const dir = try shell.createTempDir("varuna-pattern");
    defer shell.removeTree(dir);
    var seen = std.AutoHashMap(u64, void).init(std.testing.allocator);
    defer seen.deinit();
    for ([_][]const u8{ "a.bin", "b.bin" }) |name| {
        const path = try shell.path(&.{ dir, name });
        try createPatternFile(path, 20 * block + 5);
        const data = try fs.cwd().readFileAlloc(std.testing.allocator, path, 1024 * 1024);
        defer std.testing.allocator.free(data);
        try std.testing.expectEqual(20 * block + 5, data.len);
        for (0..20) |i| {
            const entry = try seen.getOrPut(std.hash.Wyhash.hash(0, data[i * block ..][0..block]));
            try std.testing.expect(!entry.found_existing);
        }
    }
}

pub fn urlEncode(shell: *Shell, input: []const u8) ![]const u8 {
    var out = std.ArrayList(u8).empty;
    defer out.deinit(shell.arena.allocator());
    for (input) |c| {
        if (std.ascii.isAlphanumeric(c) or c == '-' or c == '_' or c == '.' or c == '~' or c == '/') {
            try out.append(shell.arena.allocator(), c);
        } else {
            try out.print(shell.arena.allocator(), "%{X:0>2}", .{c});
        }
    }
    return try out.toOwnedSlice(shell.arena.allocator());
}

pub fn splitWords(allocator: std.mem.Allocator, raw: []const u8) ![]const []const u8 {
    var list = std.ArrayList([]const u8).empty;
    errdefer list.deinit(allocator);
    var it = std.mem.tokenizeAny(u8, raw, " \t\r\n");
    while (it.next()) |word| try list.append(allocator, word);
    return try list.toOwnedSlice(allocator);
}

pub fn argsContain(args: []const []const u8, needle: []const u8) bool {
    for (args) |arg| {
        if (std.mem.eql(u8, arg, needle)) return true;
    }
    return false;
}

pub fn qbtLoginFromLogs(shell: *Shell, port: u16, stdout_log: []const u8, stderr_log: []const u8) ![]const u8 {
    if (try apiLoginHost(shell, "127.0.0.1", port, "admin", "adminadmin")) |sid| return sid;

    const deadline = wallMilliTimestamp() + 10_000;
    while (wallMilliTimestamp() < deadline) {
        if (try qbtTemporaryPasswordFromLog(shell, stdout_log)) |password| {
            if (try apiLoginHost(shell, "127.0.0.1", port, "admin", password)) |sid| return sid;
        }
        if (try qbtTemporaryPasswordFromLog(shell, stderr_log)) |password| {
            if (try apiLoginHost(shell, "127.0.0.1", port, "admin", password)) |sid| return sid;
        }
        thread.sleep(200 * std.time.ns_per_ms);
    }
    return error.LoginFailed;
}

pub fn qbtTemporaryPasswordFromLog(shell: *Shell, path: []const u8) !?[]const u8 {
    const bytes = fs.cwd().readFileAlloc(shell.allocator, path, 1024 * 1024) catch return null;
    defer shell.allocator.free(bytes);
    return parseQbtTemporaryPassword(shell, bytes);
}

pub fn parseQbtTemporaryPassword(shell: *Shell, logs: []const u8) ?[]const u8 {
    var found: ?[]const u8 = null;
    var lines = std.mem.splitScalar(u8, logs, '\n');
    while (lines.next()) |line| {
        const password_pos = std.mem.indexOf(u8, line, "temporary password") orelse continue;
        const after_phrase = line[password_pos..];
        const colon_pos = std.mem.indexOfScalar(u8, after_phrase, ':') orelse continue;
        const tail = std.mem.trim(u8, after_phrase[colon_pos + 1 ..], " \t\r\n");
        var fields = std.mem.tokenizeAny(u8, tail, " \t\r\n");
        if (fields.next()) |password| found = password;
    }
    if (found) |password| return shell.fmt("{s}", .{password}) catch null;
    return null;
}

pub fn processIo() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

pub fn wallNow() std.Io.Timestamp {
    return std.Io.Timestamp.now(processIo(), .real);
}

pub fn wallTimestamp() i64 {
    return wallNow().toSeconds();
}

pub fn wallMilliTimestamp() i64 {
    return wallNow().toMilliseconds();
}

pub fn deleteAllTorrents(shell: *Shell, port: u16, sid: []const u8) !void {
    const snapshots = try apiTorrentSnapshots(shell, port, sid);
    defer freeSnapshots(shell.allocator, snapshots);
    for (snapshots) |snapshot| {
        try apiPostForm(shell, port, sid, "/api/v2/torrents/delete", try shell.fmt("hashes={s}&deleteFiles=true", .{snapshot.hash}));
    }
    if (snapshots.len == 0) return;
    const deadline_ms = wallMilliTimestamp() + 20 * std.time.ms_per_s;
    var poll_ms: u64 = 25;
    while (true) {
        const remaining = try apiTorrentSnapshots(shell, port, sid);
        defer freeSnapshots(shell.allocator, remaining);
        if (remaining.len == 0) return;
        const now_ms = wallMilliTimestamp();
        if (now_ms >= deadline_ms) {
            printReport("timed out waiting for {d} deleted torrent(s) to clear\n", .{remaining.len});
            return error.Timeout;
        }
        const left_ms: u64 = @intCast(deadline_ms - now_ms);
        thread.sleep(@min(poll_ms, left_ms) * std.time.ns_per_ms);
        poll_ms = @min(poll_ms * 2, 200);
    }
}

pub fn clearDir(path: []const u8) !void {
    var dir = fs.cwd().openDir(path, .{ .iterate = true }) catch return;
    defer dir.close();
    var it = dir.iterate();
    while (try it.next()) |entry| {
        try dir.deleteTree(entry.name);
    }
}

test "parseSessionCookie handles both SID and qBittorrent 5.3.2 QBT_SID_<port>" {
    const legacy = "# Netscape HTTP Cookie File\n#HttpOnly_127.0.0.1\tFALSE\t/\tFALSE\t0\tSID\tabc123\n";
    const c1 = parseSessionCookie(legacy).?;
    try std.testing.expectEqualStrings("SID", c1.name);
    try std.testing.expectEqualStrings("abc123", c1.value);

    const qbt53 =
        "# Netscape HTTP Cookie File\n" ++
        "# This comment mentions SID but is ignored\n" ++
        "#HttpOnly_127.0.0.1\tFALSE\t/\tFALSE\t1798511682\tQBT_SID_16224\t1SP+YnRVNUlcJyzY1YkLQVPnx/BGwCx+\n";
    const c2 = parseSessionCookie(qbt53).?;
    try std.testing.expectEqualStrings("QBT_SID_16224", c2.name);
    try std.testing.expectEqualStrings("1SP+YnRVNUlcJyzY1YkLQVPnx/BGwCx+", c2.value);

    var shell = try Shell.initForTest(std.testing.allocator, std.testing.io);
    defer shell.deinit();
    try std.testing.expectEqualStrings("QBT_SID_16224=tok", try cookieHeader(&shell, "QBT_SID_16224=tok"));
    try std.testing.expectEqualStrings("SID=rawhex", try cookieHeader(&shell, "rawhex"));
}
