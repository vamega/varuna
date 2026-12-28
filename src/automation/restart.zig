//! Real daemons are ended in the middle of a download, and started again.
//!
//! `seeder` has a finished torrent, `leech` downloads it, and also has a
//! stopped torrent, a magnet link, and one that was removed. Both daemons end
//! during the transfer, once with SIGTERM and once with SIGKILL. After the
//! restart, both must have the same torrents, and the download must go on from
//! where it was.
//! Nobody adds or checks a torrent again, so a download that ends proves that
//! the seeder came back as a seeder. On Linux each epoll backend has a turn too.

const std = @import("std");
const printReport = @import("logging").report;
const Shell = @import("shell.zig");
const harness = @import("harness.zig");
const thread = @import("thread_compat");
const posix = std.posix;

const payload_bytes = 128 << 20;
const piece_bytes = 256 << 10;
/// The daemon saves its progress every 5 s.
const save_wait_ms = 7_000;

const magnet_hash = "0102030405060708091011121314151617181920";
/// What a restart must not change, from `torrents/info`.
const kept_fields = [_][]const u8{ "name", "save_path", "category", "tags", "dl_limit", "up_limit", "added_on", "seq_dl", "force_start" };

const Daemon = struct {
    shell: *Shell,
    name: []const u8,
    dir: []const u8,
    data_dir: []const u8,
    api_port: u16,
    process: Shell.ManagedProcess,
    sid: []const u8,

    fn start(shell: *Shell, work_dir: []const u8, name: []const u8, backend: []const u8) !Daemon {
        const dir = try shell.path(&.{ work_dir, name });
        const data_dir = try shell.path(&.{ dir, "data" });
        try shell.makePath(data_dir);
        const ports: harness.DaemonPorts = .{ .peer = try shell.ports.take(), .api = try shell.ports.take() };
        try harness.writeDaemonConfig(shell, dir, .{ .data_dir = data_dir, .ports = ports, .transport = "tcp_only", .backend = backend });
        var self: Daemon = .{ .shell = shell, .name = name, .dir = dir, .data_dir = data_dir, .api_port = ports.api, .process = undefined, .sid = undefined };
        try self.launch();
        return self;
    }

    fn launch(self: *Daemon) !void {
        self.process = try harness.startDaemon(self.shell, self.dir, self.name, &.{});
        errdefer self.process.stop();
        try self.shell.waitForService(&self.process, self.api_port, 20_000);
        self.sid = try harness.apiLogin(self.shell, self.api_port);
    }

    /// A bad exit or a leak counts as a fault, which fails the run.
    fn end(self: *Daemon, signal: posix.SIG) void {
        if (signal == .KILL) self.process.crash() else self.process.stop();
    }

    fn post(self: *Daemon, path: []const u8, comptime body: []const u8, args: anytype) !void {
        try harness.apiPostForm(self.shell, self.api_port, self.sid, path, try self.shell.fmt(body, args));
    }

    fn add(self: *Daemon, torrent: []const u8) !void {
        try harness.apiPostTorrent(self.shell, self.api_port, self.sid, torrent, try harness.urlEncode(self.shell, self.data_dir));
    }

    fn list(self: *Daemon) ![]const std.json.Value {
        const url = try self.shell.fmt("http://127.0.0.1:{d}/api/v2/torrents/info", .{self.api_port});
        const result = try self.shell.execCapture(&.{ "curl", "-s", "-b", try self.shell.fmt("SID={s}", .{self.sid}), url }, .{});
        defer result.deinit(self.shell.allocator);
        const arena = self.shell.arena.allocator();
        // The values point into the text.
        const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, try arena.dupe(u8, result.stdout), .{});
        return parsed.array.items;
    }

    fn find(self: *Daemon, hash: []const u8) !?std.json.ObjectMap {
        for (try self.list()) |item| {
            if (std.mem.eql(u8, item.object.get("hash").?.string, hash)) return item.object;
        }
        return null;
    }

    const Goal = union(enum) { progress: f64, state: []const u8 };

    fn waitFor(self: *Daemon, hash: []const u8, goal: Goal) !void {
        const started = Shell.nowSeconds();
        const deadline = started + 60;
        // Failures are about how it got there, so print each change.
        var last_state: []const u8 = "";
        while (Shell.nowSeconds() < deadline) {
            if (try self.find(hash)) |info| {
                const reached = switch (goal) {
                    .progress => |progress| harness.jsonFloat(info.get("progress")) >= progress,
                    .state => |state| std.mem.eql(u8, info.get("state").?.string, state),
                };
                const state = info.get("state").?.string;
                if (reached or !std.mem.eql(u8, state, last_state)) {
                    printReport("{s} {s}: {d:.1} s, {s}, {d:.3} done, {d} B/s\n", .{
                        self.name, hash[0..6], Shell.nowSeconds() - started, state, harness.jsonFloat(info.get("progress")), harness.jsonFloat(info.get("dlspeed")),
                    });
                }
                last_state = state;
                if (reached) return;
            }
            thread.sleep(200 * std.time.ns_per_ms);
        }
        switch (goal) {
            .progress => |progress| printReport("{s}: torrent {s} did not reach {d}\n", .{ self.name, hash, progress }),
            .state => |state| printReport("{s}: torrent {s} did not reach {s}\n", .{ self.name, hash, state }),
        }
        self.process.printLogs();
        return error.Timeout;
    }
};

pub fn run(shell: *Shell) !void {
    try checkPreferences(shell);
    const both = [_]posix.SIG{ .TERM, .KILL };
    for (both) |signal| try runOne(shell, signal, harness.default_backend);
    if (harness.alternate_backends.len == both.len) {
        // Keep one signal per Linux alternate backend, as before.
        for (harness.alternate_backends, both) |backend, signal| try runOne(shell, signal, backend);
    } else {
        // On macOS, exercise both shutdown paths for the one alternate backend.
        for (harness.alternate_backends) |backend| {
            for (both) |signal| try runOne(shell, signal, backend);
        }
    }
    printReport("restart scenarios PASSED\n", .{});
}

fn checkPreferences(shell: *Shell) !void {
    const work_dir = try shell.createTempDir("varuna-preferences");
    var daemon = try Daemon.start(shell, work_dir, "prefs", harness.default_backend);
    defer daemon.process.stop();
    const target = try shell.path(&.{ daemon.dir, "downloads" });
    try shell.makePath(target);
    const scratch = try shell.path(&.{ daemon.dir, "incomplete" });
    try shell.makePath(scratch);
    try postSavedPreference(&daemon, "/api/v2/app/setPreferences", try shell.fmt(
        "dl_limit=12345678&max_connec=37&encryption=2&save_path={s}&temp_path_enabled=true&temp_path={s}",
        .{ try harness.urlEncode(shell, target), try harness.urlEncode(shell, scratch) },
    ));
    try postSavedPreference(&daemon, "/api/v2/transfer/setUploadLimit", "limit=87654321");
    daemon.end(.KILL);
    try daemon.launch();

    const body = try harness.apiGet(shell, daemon.api_port, daemon.sid, "/api/v2/app/preferences");
    defer shell.allocator.free(body);
    const schema = struct {
        dl_limit: u64,
        up_limit: u64,
        max_connec: i64,
        encryption: u8,
        save_path: []const u8,
        temp_path: []const u8,
        temp_path_enabled: bool,
    };
    const observed = try std.json.parseFromSlice(schema, shell.allocator, body, .{ .ignore_unknown_fields = true });
    defer observed.deinit();
    const value = observed.value;
    if (value.dl_limit != 12345678 or value.up_limit != 87654321 or value.max_connec != 37 or value.encryption != 2 or
        !std.mem.eql(u8, value.save_path, target) or !std.mem.eql(u8, value.temp_path, scratch) or !value.temp_path_enabled)
    {
        printReport("preferences after SIGKILL differ from those saved before it: {s}\n", .{body});
        return error.PreferencesLost;
    }
}

fn postSavedPreference(daemon: *const Daemon, path: []const u8, body: []const u8) !void {
    const url = try daemon.shell.fmt("http://127.0.0.1:{d}{s}", .{ daemon.api_port, path });
    const cookie = try daemon.shell.fmt("SID={s}", .{daemon.sid});
    try daemon.shell.exec(&.{ "curl", "--fail-with-body", "--silent", "--show-error", "-b", cookie, url, "-d", body }, .{});
}

fn runOne(shell: *Shell, signal: posix.SIG, backend: []const u8) !void {
    const work_dir = try shell.createTempDir("varuna-restart");
    printReport("ending {s} daemons with SIG{t} in {s}\n", .{ backend, signal, work_dir });

    const tracker_port = try shell.ports.take();
    const tracker_url = try shell.fmt("http://127.0.0.1:{d}/announce", .{tracker_port});
    var seeder = try Daemon.start(shell, work_dir, "seeder", backend);
    defer seeder.process.stop();
    var leech = try Daemon.start(shell, work_dir, "leech", backend);
    defer leech.process.stop();

    const big = try makeTorrent(shell, work_dir, seeder.data_dir, "big.bin", payload_bytes, tracker_url);
    const small = try makeTorrent(shell, work_dir, leech.data_dir, "small.bin", 100_000, "http://127.0.0.1:1/announce");
    const gone = try makeTorrent(shell, work_dir, leech.data_dir, "gone.bin", 100_000, "http://127.0.0.1:1/announce");
    const tracker_dir = try shell.path(&.{ work_dir, "tracker" });
    try shell.makePath(tracker_dir);
    var tracker = try harness.startTracker(shell, tracker_dir, tracker_port, big.hash);
    defer tracker.stop();

    try seeder.add(big.torrent);
    try seeder.post("/api/v2/torrents/recheck", "hashes={s}", .{big.hash});
    try seeder.waitFor(big.hash, .{ .progress = 1 });
    for ([_]Made{ small, gone }) |made| {
        try leech.add(made.torrent);
        try leech.post("/api/v2/torrents/recheck", "hashes={s}", .{made.hash});
        try leech.waitFor(made.hash, .{ .progress = 1 });
    }
    try leech.post("/api/v2/torrents/stop", "hashes={s}", .{small.hash});
    try leech.post("/api/v2/torrents/rename", "hash={s}&name=another+name", .{small.hash});
    try leech.post("/api/v2/torrents/createCategory", "category=films&savePath=", .{});
    try leech.post("/api/v2/torrents/setCategory", "hashes={s}&category=films", .{small.hash});
    try leech.post("/api/v2/torrents/addTags", "hashes={s}&tags=one,two", .{small.hash});
    try leech.post("/api/v2/torrents/add", "urls=magnet%3A%3Fxt%3Durn%3Abtih%3A{s}%26dn%3Dlink", .{magnet_hash});
    try leech.add(big.torrent);
    // A fast machine would finish before the daemons end.
    try leech.post("/api/v2/torrents/setDownloadLimit", "hashes={s}&limit={d}", .{ big.hash, 32 << 20 });
    try leech.post("/api/v2/torrents/setDownloadLimit", "hashes={s}&limit=123000", .{small.hash});
    try leech.waitFor(big.hash, .{ .progress = 0.2 });
    seeder.end(signal);
    try leech.post("/api/v2/torrents/delete", "hashes={s}&deleteFiles=true", .{gone.hash});
    // The daemon answers before the removal is on disk.
    const gone_path = try shell.path(&.{ leech.data_dir, "gone.bin" });
    for (0..100) |_| {
        if (!shell.fileExists(gone_path)) break;
        thread.sleep(50 * std.time.ns_per_ms);
    } else return error.FilesNotDeleted;

    // What the leech has now is in its database soon, so not even a kill may
    // lose it. What comes after that may be lost.
    const settled = doneBytes(try leech.list(), big.hash);
    thread.sleep(save_wait_ms * std.time.ns_per_ms);
    try seeder.launch();
    try leech.waitFor(big.hash, .{ .progress = @as(f64, @floatFromInt(settled)) / payload_bytes + 0.1 });

    const before = try leech.list();
    leech.end(signal);
    seeder.end(signal);
    const had = doneBytes(before, big.hash);
    if (had == payload_bytes) return error.DownloadEndedTooEarly;

    // Without the seeder, the leech shows what it has by itself.
    try leech.launch();
    try leech.waitFor(small.hash, .{ .state = "stoppedUP" });
    try leech.waitFor(big.hash, .{ .state = "stalledDL" });
    try expectSame(&leech, before);
    const has = doneBytes(try leech.list(), big.hash);
    printReport("the download had {d} bytes when saved, {d} at the end, and {d} after\n", .{ settled, had, has });
    if (has < if (signal == .KILL) settled else had) return error.DownloadLostPieces;

    try leech.post("/api/v2/torrents/setDownloadLimit", "hashes={s}&limit=0", .{big.hash});
    try seeder.launch();
    try leech.waitFor(big.hash, .{ .progress = 1 });
    try shell.exec(&.{ "cmp", big.payload, try shell.path(&.{ leech.data_dir, "big.bin" }) }, .{});
    if (shell.fileExists(gone_path)) return error.RemovedTorrentCameBack;
}

const Made = struct { torrent: []const u8, payload: []const u8, hash: []const u8 };

fn makeTorrent(shell: *Shell, work_dir: []const u8, data_dir: []const u8, name: []const u8, size: u64, tracker_url: []const u8) !Made {
    const payload = try shell.path(&.{ data_dir, name });
    try harness.createPatternFile(payload, size);
    const torrent = try shell.fmt("{s}/{s}.torrent", .{ work_dir, name });
    try harness.createTorrent(shell, payload, torrent, tracker_url, null, piece_bytes);
    return .{ .torrent = torrent, .payload = payload, .hash = try harness.torrentInfoHash(shell, torrent) };
}

fn expectSame(daemon: *Daemon, before: []const std.json.Value) !void {
    const after = try daemon.list();
    if (after.len != before.len) {
        printReport("{d} torrents before the restart and {d} after\n", .{ before.len, after.len });
        return error.TorrentsDiffer;
    }
    for (before) |old| {
        const hash = old.object.get("hash").?.string;
        const new = (try daemon.find(hash)) orelse return error.TorrentLost;
        for (kept_fields) |field| {
            const arena = daemon.shell.arena.allocator();
            const a = try std.json.Stringify.valueAlloc(arena, old.object.get(field), .{});
            const b = try std.json.Stringify.valueAlloc(arena, new.get(field), .{});
            if (std.mem.eql(u8, a, b)) continue;
            printReport("{s} of {s} was {s} and is {s}\n", .{ field, hash, a, b });
            return error.TorrentsDiffer;
        }
    }
}

fn doneBytes(torrents: []const std.json.Value, hash: []const u8) u64 {
    for (torrents) |item| {
        if (!std.mem.eql(u8, item.object.get("hash").?.string, hash)) continue;
        return @intFromFloat(harness.jsonFloat(item.object.get("progress")) * payload_bytes);
    }
    return 0;
}
