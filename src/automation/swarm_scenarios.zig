//! End-to-end transfers between varuna daemons that go beyond one seeder and one
//! leecher. Every scenario compares the received files byte for byte. Everything
//! runs on loopback, with DHT and PEX off.

const std = @import("std");
const printReport = @import("logging").report;
const Shell = @import("shell.zig");
const harness = @import("harness.zig");
const checks = @import("checks.zig");
const Fixture = @import("fixture.zig");
const Node = @import("Node.zig");
const bind_settings = @import("bind_settings.zig");
const wire_probe = @import("wire_probe.zig");
const thread = @import("thread_compat");
const net = @import("net_compat");
const posix = @import("posix_compat");
const fs = @import("fs_compat");

const Scenario = struct {
    name: []const u8,
    run: *const fn (shell: *Shell, dir: []const u8) anyerror!void,
    /// Why the scenario fails today, and with which error. The run then goes on,
    /// but fails if the scenario passes, so that nobody forgets to remove this,
    /// or if it fails in another way.
    known_bug: ?checks.KnownBug = null,
};

// The binding checks spend most of their time waiting for the daemon's
// timers. Schedule them independently within the same JOBS limit as the
// transfers, with the longest first.
const bindings = blk: {
    const groups = std.enums.values(bind_settings.Group);
    var list: [groups.len]Scenario = undefined;
    for (groups, &list) |group, *entry| {
        entry.* = .{
            .name = "bind-" ++ @tagName(group),
            .run = struct {
                fn runGroup(shell: *Shell, dir: []const u8) !void {
                    try bind_settings.run(shell, dir, group);
                }
            }.runGroup,
        };
    }
    break :blk list;
};

// The upload and download speed-limit checks are independent, so `verify`
// schedules them as separate checks. `limits` remains an alias for both.
const limits = [_]Scenario{
    .{ .name = "limits-upload", .run = runLimitsUpload },
    .{ .name = "limits-download", .run = runLimitsDownload },
};

const scenarios = bindings ++ limits ++ [_]Scenario{
    .{ .name = "churn", .run = runChurn },
    .{
        .name = "goodbye",
        .run = runGoodbye,
    },
    .{ .name = "halves", .run = runHalves },
    .{
        .name = "chain",
        .run = runChain,
    },
    .{ .name = "poison", .run = runPoison },
    .{
        .name = "reused-slot",
        .run = runReusedSlot,
    },
    .{
        .name = "slow-reader",
        .run = runSlowReader,
    },
    .{
        .name = "torrent-list",
        .run = runTorrentList,
    },
    .{
        .name = "empty-file",
        .run = runEmptyFile,
    },
    .{ .name = "super-seed", .run = runSuperSeed },
};

const mib = 1024 * 1024;

/// One check for each scenario.
pub fn checkList(shell: *Shell) ![]checks.Check {
    const list = try shell.arena.allocator().alloc(checks.Check, scenarios.len);
    for (list, scenarios) |*check, scenario| {
        const argv = try shell.arena.allocator().dupe([]const u8, &.{ try checks.selfPath(shell), "scenarios", scenario.name });
        check.* = .{ .name = scenario.name, .argv = argv };
    }
    return list;
}

/// Runs the named scenarios in this process, or all of them as parallel checks.
pub fn run(shell: *Shell, args: []const []const u8) !void {
    const all_bindings = harness.argsContain(args, "bind-settings");
    const all_limits = harness.argsContain(args, "limits");
    if (args.len == 0 or (args.len == 1 and (all_bindings or all_limits))) {
        const list = try checkList(shell);
        const selected = if (all_bindings)
            list[0..bindings.len]
        else if (all_limits)
            list[bindings.len .. bindings.len + limits.len]
        else
            list;
        return try checks.run(
            shell,
            if (all_bindings) "network binding" else if (all_limits) "speed limits" else "transfers between daemons",
            selected,
            .{
                .log_dir = try checks.newLogDir(shell, if (all_bindings) "bind-settings" else if (all_limits) "limits" else "scenarios"),
                .jobs = try shell.envInt(usize, "JOBS", 6),
            },
        );
    }
    const chosen_dir = shell.envOpt("WORK_DIR");
    const work_dir = chosen_dir orelse try shell.createTempDir("varuna-scenarios");
    for (args) |arg| {
        if (std.mem.eql(u8, arg, "bind-settings") or std.mem.eql(u8, arg, "limits")) continue;
        for (scenarios) |scenario| {
            if (std.mem.eql(u8, arg, scenario.name)) break;
        } else {
            printReport("unknown scenario: {s}\n", .{arg});
            return error.InvalidArgument;
        }
    }
    for (scenarios, 0..) |scenario, i| {
        const in_bindings = all_bindings and i < bindings.len;
        const in_limits = all_limits and i >= bindings.len and i < bindings.len + limits.len;
        if (!in_bindings and !in_limits and !harness.argsContain(args, scenario.name)) continue;
        printReport("--- scenario {s} ---\n", .{scenario.name});
        const start = Shell.nowSeconds();
        const dir = try shell.path(&.{ work_dir, scenario.name });
        try shell.makePath(dir);
        if (scenario.known_bug) |bug| {
            try checks.expectKnownBug(scenario.name, bug, scenario.run(shell, dir));
            continue;
        }
        scenario.run(shell, dir) catch |err| {
            printReport("scenario {s} FAILED: {t}; work dir: {s}\n", .{ scenario.name, err, dir });
            return err;
        };
        // Fails here, so that the message is next to the scenario at fault.
        try shell.checkFaults();
        printReport("scenario {s} passed in {d:.1} s\n", .{ scenario.name, Shell.nowSeconds() - start });
    }
    if (chosen_dir == null) shell.removeTree(work_dir);
}

/// Two seeders and three leechers find each other through a tracker. Halfway, one
/// seeder crashes and one leecher restarts.
fn runChurn(shell: *Shell, dir: []const u8) !void {
    const tracker_port = try shell.portOrFree(null);
    const fixture = try Fixture.create(shell, dir, try shell.fmt("http://127.0.0.1:{d}/announce", .{tracker_port}), 1);
    var tracker = try harness.startTracker(shell, dir, tracker_port, fixture.info_hash);
    defer tracker.stop();

    var seeders: [2]Node = undefined;
    for (&seeders, 0..) |*node, i| node.* = try .create(shell, dir, try shell.fmt("seeder{d}", .{i}), fixture, .{ .has = .everything });
    defer for (&seeders) |*node| node.stop();
    var leechers: [3]Node = undefined;
    for (&leechers, 0..) |*node, i| node.* = try .create(shell, dir, try shell.fmt("leecher{d}", .{i}), fixture, .{});
    defer for (&leechers) |*node| node.stop();

    for (&seeders) |*node| {
        try node.start();
        try node.addAndCheck(fixture, 1);
    }
    for (&leechers) |*node| try node.start();
    try expectSessionChecked(shell, leechers[0].config.ports.api);

    // The whole transfer takes a fraction of a second. Let the seeders run only
    // for moments at a time, so that there is a middle to disturb.
    for (&seeders) |*node| try node.process.?.freeze();
    for (&leechers) |*node| try node.add(fixture);
    const deadline = Shell.nowSeconds() + 60;
    while (try leechers[0].progress() < 0.2) {
        if (Shell.nowSeconds() > deadline) return error.Timeout;
        for (&seeders) |*node| try node.process.?.thaw();
        thread.sleep(10 * std.time.ns_per_ms);
        for (&seeders) |*node| try node.process.?.freeze();
    }
    printReport("disturbed with the leechers at {d:.2}, {d:.2} and {d:.2}\n", .{
        try leechers[0].progress(), try leechers[1].progress(), try leechers[2].progress(),
    });
    const before = try leechers[0].progress();
    if (before > 0.95) return error.TooLateToDisturb;
    seeders[1].crash();
    leechers[0].stop();
    try leechers[0].startAgain();
    // The seeder stands still, so this is what the leecher kept. It may have
    // lost pieces that were not on disk yet.
    try leechers[0].waitForProgress(before * 0.9, 20);
    try seeders[0].process.?.thaw();

    for (&leechers) |*node| try node.waitForProgress(1, 120);
    for (&leechers) |*node| try fixture.expectIn(shell, node.data_dir);
}

/// A daemon that gets SIGTERM drains, and tells its tracker that it leaves.
fn runGoodbye(shell: *Shell, dir: []const u8) !void {
    const tracker_port = try shell.portOrFree(null);
    const fixture = try Fixture.create(shell, dir, try shell.fmt("http://127.0.0.1:{d}/announce", .{tracker_port}), 8);
    var tracker = try harness.startTracker(shell, dir, tracker_port, fixture.info_hash);
    defer tracker.stop();
    var node: Node = try .create(shell, dir, "node", fixture, .{ .has = .everything });
    defer node.stop();
    // Several times, because the signal may go to any thread.
    for (0..5) |_| {
        try node.start();
        node.stop();
        const log = try fs.cwd().readFileAlloc(shell.arena.allocator(), node.process.?.stderr_log, 1024 * 1024);
        if (std.mem.indexOf(u8, log, "shutting down gracefully") == null) return error.StoppedWithoutDrain;
    }
    try node.start();
    try node.addAndCheck(fixture, 1);
    if (try peersAtTracker(shell, tracker_port, fixture, 1) != 1) return error.NotAnnounced;
    node.stop();
    if (try peersAtTracker(shell, tracker_port, fixture, 0) != 0) return error.StillListed;
}

/// Waits a while for the tracker to know so many peers, and returns how many it
/// knows.
fn peersAtTracker(shell: *Shell, tracker_port: u16, fixture: Fixture, wanted: u64) !u64 {
    var query: std.ArrayList(u8) = .empty;
    const arena = shell.arena.allocator();
    var i: usize = 0;
    while (i < fixture.info_hash.len) : (i += 2) try query.appendSlice(arena, try shell.fmt("%{s}", .{fixture.info_hash[i..][0..2]}));
    const url = try shell.fmt("http://127.0.0.1:{d}/scrape?info_hash={s}", .{ tracker_port, query.items });
    const deadline = Shell.nowSeconds() + 10;
    while (true) {
        const answer = try shell.execCapture(&.{ "curl", "-s", url }, .{});
        defer answer.deinit(shell.allocator);
        // A torrent without peers may be missing in the answer.
        const count = numberAfter(answer.stdout, "8:completei") + numberAfter(answer.stdout, "10:incompletei");
        if (count == wanted or Shell.nowSeconds() > deadline) return count;
        thread.sleep(100 * std.time.ns_per_ms);
    }
}

fn numberAfter(text: []const u8, mark: []const u8) u64 {
    const begin = (std.mem.indexOf(u8, text, mark) orelse return 0) + mark.len;
    const end = std.mem.indexOfScalarPos(u8, text, begin, 'e') orelse return 0;
    return std.fmt.parseInt(u64, text[begin..end], 10) catch 0;
}

/// Two leechers hold every second piece each and a third has nothing. There is
/// no seeder, so each must download from peers that download from it.
fn runHalves(shell: *Shell, dir: []const u8) !void {
    const fixture = try Fixture.create(shell, dir, unused_tracker, 2);
    var even: Node = try .create(shell, dir, "even", fixture, .{ .has = .everything, .bind_address = "127.0.0.1", .disable_trackers = true });
    defer even.stop();
    var odd: Node = try .create(shell, dir, "odd", fixture, .{ .has = .everything, .bind_address = "127.0.0.1", .disable_trackers = true });
    defer odd.stop();
    var empty: Node = try .create(shell, dir, "empty", fixture, .{ .bind_address = "127.0.0.1", .disable_trackers = true });
    defer empty.stop();
    try Fixture.damage(shell, even.data_dir, isOdd);
    try Fixture.damage(shell, odd.data_dir, isEven);

    try even.start();
    try even.addAndCheck(fixture, 0.45);
    try odd.start();
    try odd.addAndCheck(fixture, 0.45);
    try empty.start();
    try empty.add(fixture);
    // addPeers returns zero accepted peers until the file setup has finished.
    try empty.waitUntilActive();
    if (try even.progress() > 0.55) return error.DamageNotFound;

    try wire_probe.expectOnlyValidBlocks(shell, even.config.bind_address.?, even.config.ports.peer, fixture.info_hash, 100, 101);

    try even.connectTo(&odd);
    try empty.connectTo(&even);
    try empty.connectTo(&odd);
    for ([_]*Node{ &even, &odd, &empty }) |node| {
        try node.waitForProgress(1, 60);
        try fixture.expectIn(shell, node.data_dir);
    }
}

/// The last leecher knows only the relay, which starts empty. It learns of the
/// relay's pieces from HAVE messages alone.
fn runChain(shell: *Shell, dir: []const u8) !void {
    const fixture = try Fixture.create(shell, dir, unused_tracker, 3);
    var seeder: Node = try .create(shell, dir, "seeder", fixture, .{ .has = .everything, .bind_address = "127.0.0.1", .disable_trackers = true });
    defer seeder.stop();
    var relay: Node = try .create(shell, dir, "relay", fixture, .{ .bind_address = "127.0.0.1", .disable_trackers = true });
    defer relay.stop();
    var last: Node = try .create(shell, dir, "last", fixture, .{ .bind_address = "127.0.0.1", .disable_trackers = true });
    defer last.stop();

    try seeder.start();
    try seeder.addAndCheck(fixture, 1);
    for ([_]*Node{ &relay, &last }) |node| {
        try node.start();
        try node.add(fixture);
    }
    try relay.waitUntilActive();
    try last.waitUntilActive();
    try last.connectTo(&relay);
    try last.waitForProperty("nb_connections", 1, 20);
    try relay.connectTo(&seeder);
    for ([_]*Node{ &relay, &last }) |node| {
        try node.waitForProgress(1, 20);
        try fixture.expectIn(shell, node.data_dir);
    }
}

/// The seeder shows each leecher only what it should fetch next. It goes on only
/// when a leecher says that it has a piece.
fn runSuperSeed(shell: *Shell, dir: []const u8) !void {
    const fixture = try Fixture.create(shell, dir, unused_tracker, 4);
    for ([_][]const u8{ "tcp_only", "utp_only" }, 0..) |transport, i| {
        const run_dir = try shell.path(&.{ dir, transport });
        try shell.makePath(run_dir);
        var seeder: Node = try .create(shell, run_dir, "seeder", fixture, .{ .has = .everything, .bind_address = "127.0.0.1", .disable_trackers = true, .transport = transport });
        defer seeder.stop();
        var a: Node = try .create(shell, run_dir, "a", fixture, .{ .bind_address = "127.0.0.1", .disable_trackers = true, .transport = transport });
        defer a.stop();
        var b: Node = try .create(shell, run_dir, "b", fixture, .{ .bind_address = "127.0.0.1", .disable_trackers = true, .transport = transport });
        defer b.stop();
        try seeder.start();
        try seeder.addAndCheck(fixture, 1);
        try seeder.post("/api/v2/torrents/setSuperSeeding", try shell.fmt("hashes={s}&value=true", .{seeder.info_hash}));
        for ([_]*Node{ &a, &b }) |node| {
            try node.start();
            try node.add(fixture);
            try node.waitUntilActive();
        }
        // One that it dials and one that dials it.
        try seeder.connectTo(&a);
        try b.connectTo(&seeder);
        if (i == 0) try a.connectTo(&b);
        for ([_]*Node{ &a, &b }) |node| {
            try node.waitForProgress(1, 40);
            try fixture.expectIn(shell, node.data_dir);
        }
    }
}

/// A seeder sends some bad pieces. The leecher must reject them and get them from
/// an honest seeder that arrives later.
fn runPoison(shell: *Shell, dir: []const u8) !void {
    const source_addresses = [_][]const u8{ "127.0.0.31", "127.0.0.32", "127.0.0.33" };
    for (source_addresses) |address| {
        if (try loopbackAddressIsBindable(address)) continue;
        printReport(checks.skipped_mark ++ " poison scenario requires distinct source IPs; {s} is not bindable on this host\n", .{address});
        return;
    }
    const fixture = try Fixture.create(shell, dir, unused_tracker, 4);
    var liar: Node = try .create(shell, dir, "liar", fixture, .{ .has = .everything, .bind_address = "127.0.0.31", .disable_trackers = true });
    defer liar.stop();
    var honest: Node = try .create(shell, dir, "honest", fixture, .{ .has = .everything, .bind_address = "127.0.0.32", .disable_trackers = true });
    defer honest.stop();
    var leecher: Node = try .create(shell, dir, "leecher", fixture, .{ .bind_address = "127.0.0.33", .disable_trackers = true });
    defer leecher.stop();

    for ([_]*Node{ &liar, &honest }) |node| {
        try node.start();
        try node.addAndCheck(fixture, 1);
    }
    // The liar has passed its check, so it offers every piece.
    try Fixture.damage(shell, liar.data_dir, isPoisoned);
    try leecher.start();
    try leecher.add(fixture);
    try leecher.waitUntilActive();
    try leecher.connectTo(&liar);
    // Give it time to take all the good pieces and to try the bad ones.
    thread.sleep(3 * std.time.ns_per_s);
    const from_liar = try leecher.progress();
    printReport("the leecher got {d:.3} from the liar\n", .{from_liar});
    if (from_liar == 0 or from_liar >= 1) return error.UnexpectedProgress;
    if (try leecher.property("total_wasted") == 0) return error.NoBadPieceReceived;
    try leecher.connectTo(&honest);
    try leecher.waitForProgress(1, 60);
    try fixture.expectIn(shell, leecher.data_dir);
}

/// A restarted daemon still has its torrents.
fn runTorrentList(shell: *Shell, dir: []const u8) !void {
    const fixture = try Fixture.create(shell, dir, unused_tracker, 7);
    var node: Node = try .create(shell, dir, "node", fixture, .{ .has = .everything, .disable_trackers = true });
    defer node.stop();
    try node.start();
    try node.addAndCheck(fixture, 1);
    node.stop();
    try node.startAgain();
    try node.waitForProgress(1, 20);
}

/// Speed limits slow a transfer down to about the limit, for either side.
fn runLimitsUpload(shell: *Shell, dir: []const u8) !void {
    try runLimitSide(shell, dir, true);
}

fn runLimitsDownload(shell: *Shell, dir: []const u8) !void {
    try runLimitSide(shell, dir, false);
}

fn runLimitSide(shell: *Shell, dir: []const u8, upload: bool) !void {
    const fixture = try Fixture.create(shell, dir, unused_tracker, 6);
    // So low that a busy machine without a limiter is still far faster.
    const limit = 2 * mib;
    // A limiter may send one second's worth at once.
    const fastest = @as(f64, @floatFromInt(Fixture.total_size - limit)) / limit;
    const side = if (upload) "upload" else "download";
    var seeder: Node = try .create(shell, dir, try shell.fmt("{s}-seeder", .{side}), fixture, .{ .has = .everything, .bind_address = "127.0.0.1", .disable_trackers = true, .upload_limit = if (upload) limit else 0 });
    defer seeder.stop();
    var leecher: Node = try .create(shell, dir, try shell.fmt("{s}-leecher", .{side}), fixture, .{ .bind_address = "127.0.0.1", .disable_trackers = true, .download_limit = if (upload) 0 else limit });
    defer leecher.stop();
    try seeder.start();
    try seeder.addAndCheck(fixture, 1);
    try leecher.start();
    try leecher.add(fixture);
    try leecher.waitUntilActive();
    const start = Shell.nowSeconds();
    try leecher.connectTo(&seeder);
    try leecher.waitForProgress(1, 60);
    const seconds = Shell.nowSeconds() - start;
    try fixture.expectIn(shell, leecher.data_dir);
    printReport("{s} limit: took {d:.2} s, expected at least {d:.2} s\n", .{ side, seconds, fastest });
    if (seconds < fastest * 0.8) return error.SpeedLimitIgnored;
}

/// A torrent may contain empty files.
fn runEmptyFile(shell: *Shell, dir: []const u8) !void {
    const fixture = try Fixture.createWithEmptyFile(shell, dir, unused_tracker, 5);
    var node: Node = try .create(shell, dir, "node", fixture, .{ .disable_trackers = true });
    defer node.stop();
    try node.start();
    try node.add(fixture);
    try node.waitUntilActive();
}

fn runReusedSlot(shell: *Shell, dir: []const u8) !void {
    const fixture = try Fixture.create(shell, dir, unused_tracker, 6);
    var node: Node = try .create(shell, dir, "node", fixture, .{ .has = .everything, .bind_address = "127.0.0.1", .disable_trackers = true });
    defer node.stop();
    try node.start();
    try node.addAndCheck(fixture, 1);
    try wire_probe.expectNoLeftoverBlocks(shell, node.config.bind_address.?, node.config.ports.peer, fixture.info_hash);
}

fn runSlowReader(shell: *Shell, dir: []const u8) !void {
    const fixture = try Fixture.create(shell, dir, unused_tracker, 7);
    var node: Node = try .create(shell, dir, "node", fixture, .{ .has = .everything, .bind_address = "127.0.0.1", .disable_trackers = true });
    defer node.stop();
    try node.start();
    try node.addAndCheck(fixture, 1);
    try wire_probe.expectBlocksForSlowReader(shell, node.config.bind_address.?, node.config.ports.peer, fixture);
}

fn loopbackAddressIsBindable(address_text: []const u8) !bool {
    const address = try net.Address.parseIp(address_text, 0);
    const fd = try posix.socket(posix.AF.INET, posix.SOCK.STREAM | posix.SOCK.CLOEXEC, 0);
    defer posix.close(fd);
    posix.bind(fd, &address.any, address.getOsSockLen()) catch |err| {
        if (err == error.AddressNotAvailable) return false;
        return err;
    };
    return true;
}

/// Goes into torrents of scenarios that connect their peers by hand.
const unused_tracker = "http://127.0.0.1:9/announce";

fn isOdd(piece: u64) bool {
    return piece % 2 == 1;
}

fn isEven(piece: u64) bool {
    return piece % 2 == 0;
}

fn isPoisoned(piece: u64) bool {
    return piece == 10 or piece == 150 or piece == 300;
}

/// The API must refuse a session that it did not create.
fn expectSessionChecked(shell: *Shell, port: u16) !void {
    const response = try harness.apiGet(shell, port, "00000000000000000000000000000000", "/api/v2/torrents/info");
    defer shell.allocator.free(response);
    if (std.mem.indexOf(u8, response, "infohash_v1") != null) return error.UnknownSessionAccepted;
}

test "damage marks only the chosen pieces" {
    var piece_total: u64 = 0;
    for (0..Fixture.piece_count) |piece| piece_total += @intFromBool(isPoisoned(piece));
    try std.testing.expectEqual(3, piece_total);
    try std.testing.expect(Fixture.piece_count > 300);
}
