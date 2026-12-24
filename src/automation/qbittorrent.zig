//! Transfers between a varuna daemon and a real qBittorrent, which uses
//! libtorrent-rasterbar. Each cell moves the payload one way, over the transport
//! and encryption that the cell names, and asks qBittorrent whether the peers
//! really used them. All peers are on loopback, with DHT, PEX and LSD off.

const std = @import("std");
const Shell = @import("shell.zig");
const harness = @import("harness.zig");
const checks = @import("checks.zig");
const Fixture = @import("fixture.zig");
const Node = @import("Node.zig");
const thread = @import("thread_compat");
const fs = @import("fs_compat");

const Cell = struct {
    name: []const u8,
    varuna: enum { seeds, leeches },
    encryption: enum { required, off } = .required,
    transport: enum { tcp, utp } = .tcp,
    version: enum { v1, v2, hybrid } = .v1,
    /// Who makes the torrent. One from varuna has padding files.
    maker: enum { qbittorrent, varuna } = .qbittorrent,
    /// How the leecher gets the torrent. The last way is a file without the
    /// hashes of the pieces, which a v2 leecher then has to ask its peer for.
    source: enum { file, magnet, file_without_hashes } = .file,
    /// The magnet link has only the v2 hash, although the torrent is hybrid.
    v2_link: bool = false,
    piece_length: u32 = Fixture.piece_length,
    /// Restarts varuna when the leecher has part of the payload.
    restart: bool = false,
    /// varuna shows its pieces one by one.
    super_seeding: bool = false,
    /// varuna gets its torrent with skip_checking=true. With one damaged piece,
    /// the leecher must get all others, and that one after a repair.
    unchecked: enum { no, right, damaged } = .no,
    /// Why the cell fails today.
    known_bug: ?checks.KnownBug = null,
};

const cells = [_]Cell{
    // Every combination of direction, encryption and transport.
    .{ .name = "leech-tcp-encrypted", .varuna = .leeches },
    .{ .name = "leech-tcp-plain", .varuna = .leeches, .encryption = .off },
    .{ .name = "leech-utp-encrypted", .varuna = .leeches, .transport = .utp },
    .{ .name = "leech-utp-plain", .varuna = .leeches, .transport = .utp, .encryption = .off },
    .{ .name = "seed-tcp-encrypted", .varuna = .seeds },
    .{ .name = "seed-tcp-plain", .varuna = .seeds, .encryption = .off },
    .{ .name = "seed-utp-encrypted", .varuna = .seeds, .transport = .utp },
    .{ .name = "seed-utp-plain", .varuna = .seeds, .transport = .utp, .encryption = .off },
    // The other properties one at a time, in both directions.
    .{ .name = "leech-hybrid", .varuna = .leeches, .version = .hybrid },
    .{ .name = "leech-our-hybrid", .varuna = .leeches, .version = .hybrid, .maker = .varuna },
    .{ .name = "leech-our-padded-v1", .varuna = .leeches, .maker = .varuna },
    .{ .name = "leech-v2", .varuna = .leeches, .version = .v2 },
    // A v2 magnet has no hashes of pieces either. The largest file has more
    // pieces than one message may have hashes.
    .{ .name = "leech-v2-hashes-from-peer", .varuna = .leeches, .version = .v2, .source = .file_without_hashes, .piece_length = 32 * 1024 },
    .{ .name = "leech-v2-hashes-restart", .varuna = .leeches, .version = .v2, .source = .file_without_hashes, .piece_length = 32 * 1024, .restart = true },
    .{ .name = "leech-magnet", .varuna = .leeches, .source = .magnet },
    .{ .name = "leech-magnet-plain", .varuna = .leeches, .source = .magnet, .encryption = .off },
    .{ .name = "leech-v2-magnet", .varuna = .leeches, .version = .v2, .source = .magnet, .piece_length = 32 * 1024 },
    .{ .name = "leech-hybrid-v2-magnet", .varuna = .leeches, .version = .hybrid, .source = .magnet, .v2_link = true, .restart = true },
    .{ .name = "leech-restart", .varuna = .leeches, .restart = true },
    .{ .name = "leech-restart-utp-plain", .varuna = .leeches, .restart = true, .transport = .utp, .encryption = .off },
    .{ .name = "seed-hybrid", .varuna = .seeds, .version = .hybrid },
    .{ .name = "seed-v2", .varuna = .seeds, .version = .v2 },
    .{ .name = "seed-v2-magnet", .varuna = .seeds, .version = .v2, .source = .magnet, .piece_length = 32 * 1024 },
    .{ .name = "seed-hybrid-magnet", .varuna = .seeds, .version = .hybrid, .source = .magnet, .piece_length = 32 * 1024 },
    .{ .name = "seed-magnet", .varuna = .seeds, .source = .magnet },
    .{ .name = "seed-restart", .varuna = .seeds, .restart = true },
    .{ .name = "seed-restart-utp-plain", .varuna = .seeds, .restart = true, .transport = .utp, .encryption = .off },
    .{ .name = "seed-super", .varuna = .seeds, .super_seeding = true, .restart = true },
    .{ .name = "seed-super-utp", .varuna = .seeds, .super_seeding = true, .restart = true, .transport = .utp },
    .{ .name = "seed-unchecked", .varuna = .seeds, .unchecked = .right, .restart = true },
    .{ .name = "seed-unchecked-v2", .varuna = .seeds, .unchecked = .right, .version = .v2 },
    .{ .name = "seed-unchecked-hybrid", .varuna = .seeds, .unchecked = .right, .version = .hybrid },
    .{ .name = "seed-unchecked-damaged", .varuna = .seeds, .unchecked = .damaged },
};

/// A transfer without a problem takes about 4 s at qBittorrent's speed limit. The
/// first number is the longest wait for any progress, the second for all of it.
const stall_seconds = 25;
/// After a check that found a wrong piece varuna drops its peers, because it
/// cannot take back that it has the piece. Both sides wait up to 60 s before
/// they connect again.
const stall_seconds_after_check = 90;
const transfer_timeout_seconds = 180;
/// When to print what both sides know while nothing moves. A stalled connection may
/// close itself long before the test gives up. The first one is left out until
/// something moved, because to connect takes about that long.
const quiet_reports = [_]f64{ 1.5, 4, 10 };
/// Slow enough to see the peers while they transfer, and to restart midway.
const speed_limit_kib = 8 * 1024;

/// Runs one named cell in this process, or all cells as parallel checks.
pub fn run(shell: *Shell, args: []const []const u8) !void {
    if (args.len == 0) {
        var list: [cells.len]checks.Check = undefined;
        for (&list, cells) |*check, cell| check.* = try cellCheck(shell, cell.name);
        return try checks.run(shell, "varuna with qBittorrent", &list, .{
            .log_dir = try checks.newLogDir(shell, "qbittorrent"),
            .jobs = try shell.envInt(usize, "JOBS", 6),
        });
    }
    for (args) |arg| {
        for (cells) |cell| {
            if (!std.mem.eql(u8, arg, cell.name)) continue;
            try runCell(shell, cell);
            break;
        } else {
            std.debug.print("unknown qBittorrent cell: {s}\n", .{arg});
            return error.InvalidArgument;
        }
    }
}

fn cellCheck(shell: *Shell, name: []const u8) !checks.Check {
    const argv = try shell.arena.allocator().dupe([]const u8, &.{ try checks.selfPath(shell), "qbittorrent", name });
    return .{ .name = name, .argv = argv };
}

fn runCell(shell: *Shell, cell: Cell) !void {
    const dir = try shell.createTempDir("varuna-qbittorrent");
    if (cell.known_bug) |bug| {
        try checks.expectKnownBug(cell.name, bug, transfer(shell, dir, cell));
        shell.removeTree(dir);
        return;
    }
    transfer(shell, dir, cell) catch |err| {
        std.debug.print("cell {s} FAILED: {t}; work dir: {s}\n", .{ cell.name, err, dir });
        return err;
    };
    try shell.checkFaults();
    shell.removeTree(dir);
}

/// Prints both answers to each of these questions, and the UDP sockets: how much
/// waits there to be read, and how many datagrams the kernel dropped.
fn printState(shell: *Shell, qbt: *Client, node: *Node, questions: []const []const u8) void {
    const qbt_hash = if (qbt.torrent()) |torrent| torrent.hash else |_| "";
    const sides = [_]struct { name: []const u8, port: u16, sid: []const u8, hash: []const u8 }{
        .{ .name = "varuna", .port = node.config.ports.api, .sid = node.sid, .hash = node.info_hash },
        .{ .name = "qBittorrent", .port = qbt.port, .sid = "", .hash = qbt_hash },
    };
    for (sides) |side| {
        for (questions) |what| {
            const path = shell.fmt("/api/v2/{s}hash={s}", .{ what, side.hash }) catch return;
            const answer = harness.apiGet(shell, side.port, side.sid, path) catch |err| {
                std.debug.print("{s} {s}: {t}\n", .{ side.name, path, err });
                continue;
            };
            defer shell.allocator.free(answer);
            std.debug.print("{s} {s}: {s}\n", .{ side.name, path, answer });
        }
    }
    printUdpSocket(shell, "varuna", node.config.ports.peer);
    printUdpSocket(shell, "qBittorrent", qbt.peer_port);
}

const peers_question = "sync/torrentPeers?rid=0&";

fn printUdpSocket(shell: *Shell, name: []const u8, port: u16) void {
    for ([_][]const u8{ "/proc/net/udp", "/proc/net/udp6" }) |path| {
        // Such a file has no size, so it cannot be read as others are.
        var file = fs.cwd().openFile(path, .{}) catch continue;
        defer file.close();
        const table = shell.allocator.alloc(u8, 1024 * 1024) catch return;
        defer shell.allocator.free(table);
        const socket = udpSocket(table[0 .. file.readAll(table) catch continue], port) orelse continue;
        std.debug.print("{s} UDP socket: {d} bytes wait to be read, {d} datagrams dropped\n", .{ name, socket.unread, socket.dropped });
    }
}

const UdpSocket = struct { unread: u64, dropped: u64 };

/// Finds a socket in the format of /proc/net/udp.
fn udpSocket(table: []const u8, port: u16) ?UdpSocket {
    var lines = std.mem.tokenizeScalar(u8, table, '\n');
    _ = lines.next();
    while (lines.next()) |line| {
        var fields = std.mem.tokenizeScalar(u8, line, ' ');
        _ = fields.next();
        const local = fields.next() orelse continue;
        const colon = std.mem.indexOfScalar(u8, local, ':') orelse continue;
        if (port != std.fmt.parseInt(u16, local[colon + 1 ..], 16) catch continue) continue;
        // The other end, the state, then the two queues.
        _ = fields.next();
        _ = fields.next();
        const queues = fields.next() orelse continue;
        const middle = std.mem.indexOfScalar(u8, queues, ':') orelse continue;
        var last: []const u8 = "";
        while (fields.next()) |field| last = field;
        return .{
            .unread = std.fmt.parseInt(u64, queues[middle + 1 ..], 16) catch continue,
            .dropped = std.fmt.parseInt(u64, last, 10) catch continue,
        };
    }
    return null;
}

test "udpSocket reads the queue and the drops of the right port" {
    const table =
        \\   sl  local_address rem_address   st tx_queue rx_queue tr tm->when retrnsmt   uid  timeout inode ref pointer drops
        \\  214: 0100007F:2C5B 00000000:0000 07 00000000:00000000 00:00000000 00000000  1000        0 1111 2 0000000000000000 0
        \\  215: 0100007F:2C5A 00000000:0000 07 00000000:00000A00 00:00000000 00000000  1000        0 2222 2 0000000000000000 17
        \\
    ;
    try std.testing.expectEqual(UdpSocket{ .unread = 0xA00, .dropped = 17 }, udpSocket(table, 0x2C5A).?);
    try std.testing.expectEqual(null, udpSocket(table, 0x2C5C));
}

fn transfer(shell: *Shell, dir: []const u8, cell: Cell) !void {
    var qbt = try Client.start(shell, dir, cell);
    defer qbt.process.stop();
    const tracker_port = try shell.portOrFree(null);
    const tracker_url = try shell.fmt("http://127.0.0.1:{d}/announce", .{tracker_port});
    const payload = try Fixture.writePayload(shell, dir, 11);
    const theirs = try qbt.createTorrent(payload, tracker_url, cell);
    const torrent = if (cell.maker == .varuna) try createOurs(shell, dir, payload, tracker_url, cell) else theirs;
    var hashes = try torrentHashes(shell, torrent);
    if (cell.v2_link) hashes.magnet_topic = try shell.fmt("urn:btmh:1220{s}", .{hashes.v2});
    var tracker = try harness.startTrackerFor(shell, dir, tracker_port, hashes.announced);
    defer tracker.stop();
    const fixture: Fixture = .{ .root = payload, .torrent = torrent, .info_hash = hashes.announced[@intFromBool(cell.v2_link)] };

    var node: Node = try .create(shell, dir, "varuna", fixture, .{
        .has = if (cell.varuna == .seeds) .everything else .nothing,
        .encryption = if (cell.encryption == .required) "forced" else "disabled",
        .transport = if (cell.transport == .tcp) "tcp_only" else "utp_only",
    });
    defer node.stop();
    try node.start();
    const magnet = try shell.fmt("magnet:?xt={s}&dn={s}&tr={s}", .{ hashes.magnet_topic, try harness.urlEncode(shell, Fixture.name), try harness.urlEncode(shell, tracker_url) });

    // The seeder first, so that its announce is there for the leecher.
    switch (cell.varuna) {
        .seeds => {
            if (cell.unchecked == .damaged) try Fixture.damage(shell, node.data_dir, isDamaged);
            if (cell.unchecked == .no) try node.addAndCheck(fixture, 1) else {
                try node.addUnchecked(fixture);
                try node.waitForProgress(1, 30);
            }
            if (cell.super_seeding) try node.post("/api/v2/torrents/setSuperSeeding", try shell.fmt("hashes={s}&value=true", .{node.info_hash}));
            if (cell.source == .magnet) try qbt.addMagnet(magnet) else try qbt.addTorrent(torrent);
        },
        .leeches => {
            try fixture.copyTo(shell, qbt.data_dir);
            try qbt.addTorrent(torrent);
            try qbt.waitUntilSeeding();
            try qbt.waitUntilAnnounced();
            if (cell.source == .magnet) {
                try node.post("/api/v2/torrents/add", try shell.fmt("urls={s}&savepath={s}", .{
                    try harness.urlEncode(shell, magnet), try harness.urlEncode(shell, node.data_dir),
                }));
            } else if (cell.source == .file_without_hashes) {
                var stripped = fixture;
                stripped.torrent = try withoutHashes(shell, dir, torrent);
                try node.add(stripped);
            } else try node.add(fixture);
        },
    }

    const longest_stall: f64 = if (cell.unchecked == .damaged) stall_seconds_after_check else stall_seconds;
    const begin = Shell.nowSeconds();
    var restarted = false;
    var repaired = false;
    var next_report: f64 = 0;
    var best_progress: f64 = 0;
    var last_change = begin;
    var reports: usize = 1;
    while (true) {
        const progress = switch (cell.varuna) {
            .seeds => (try qbt.torrent()).progress,
            .leeches => try node.progress(),
        };
        const elapsed = Shell.nowSeconds() - begin;
        if (elapsed >= next_report) {
            std.debug.print("{d:>3.0} s: {d:.3}\n", .{ elapsed, progress });
            next_report = @max(elapsed * 1.5, elapsed + 0.5);
        }
        try qbt.observePeers(cell);
        if (progress >= 1) break;
        if (cell.restart and !restarted and progress > 0.3) {
            std.debug.print("restarting varuna with the leecher at {d:.2}\n", .{progress});
            node.stop();
            // libtorrent refuses a new connection from an address and port that it
            // still has one with (`peer_list::update_peer_port`). It reads at its
            // speed limit, so it sees the end of the old one late. varuna would
            // connect again only after 30 s.
            try qbt.waitUntilAlone();
            try node.startAgain();
            if (cell.varuna == .seeds) try node.waitForProgress(1, 30);
            restarted = true;
            last_change = Shell.nowSeconds();
            best_progress = 0;
            reports = 1;
        }
        if (cell.unchecked == .damaged and !repaired and progress > 0.9) {
            const ours = try node.progress();
            const snapshots = try harness.apiTorrentSnapshots(shell, node.config.ports.api, node.sid);
            defer harness.freeSnapshots(shell.allocator, snapshots);
            const state = snapshots[0].state;
            if (ours < 1 and @abs(ours - progress) < 1e-4 and !std.mem.startsWith(u8, state, "checking")) {
                std.debug.print("both have {d:.4}; repairing the damaged piece\n", .{ours});
                // It counts a piece with a wrong hash as wasted.
                const wasted = harness.jsonU64((try qbt.get(try shell.fmt("/api/v2/torrents/properties?hash={s}", .{(try qbt.torrent()).hash}))).object.get("total_wasted"));
                if (wasted >= Fixture.piece_length) return error.GotDamagedPiece;
                try fixture.repair(shell, node.data_dir);
                try node.post("/api/v2/torrents/recheck", try shell.fmt("hashes={s}", .{node.info_hash}));
                try node.waitForProgress(1, 30);
                repaired = true;
            }
        }
        const now = Shell.nowSeconds();
        if (progress > best_progress) {
            best_progress = progress;
            last_change = now;
            reports = 0;
        } else if (reports < quiet_reports.len and now - last_change > quiet_reports[reports]) {
            std.debug.print("nothing moved for {d:.1} s, the leecher is at {d:.3}\n", .{ quiet_reports[reports], progress });
            printState(shell, &qbt, &node, &.{peers_question});
            reports += 1;
        }
        if (now - last_change > longest_stall or now - begin > transfer_timeout_seconds) {
            std.debug.print("the leecher is at {d:.3} after {d:.0} s\n", .{ progress, now - begin });
            node.process.?.printLogs();
            qbt.process.printLogs();
            printState(shell, &qbt, &node, &.{ "torrents/trackers?", peers_question });
            return if (now - last_change > longest_stall) error.Stalled else error.Timeout;
        }
        thread.sleep(20 * std.time.ns_per_ms);
    }
    std.debug.print("transferred in {d:.1} s\n", .{Shell.nowSeconds() - begin});

    try qbt.expectHashes(hashes);
    // qBittorrent makes no v1 torrent with padding.
    if (cell.maker == .varuna and cell.version == .hybrid) {
        const other = try torrentHashes(shell, theirs);
        std.debug.print("hashes of the torrent from varuna {s} {s}, from qBittorrent {s} {s}\n", .{ hashes.v1, hashes.v2, other.v1, other.v2 });
        if (!std.mem.eql(u8, hashes.v1, other.v1) or !std.mem.eql(u8, hashes.v2, other.v2)) return error.TorrentsDiffer;
    }
    try fixture.expectIn(shell, if (cell.varuna == .seeds) qbt.data_dir else node.data_dir);
    if (!qbt.saw_expected_peer) return error.ProtocolNotObserved;
    if (cell.unchecked == .damaged and !repaired) return error.DamageNotFound;
    if (cell.restart and !restarted) return error.FinishedBeforeRestart;
    try expectCounts(&qbt, &node, cell);
}

/// Each side's count of the bytes must be the payload, with some room for blocks
/// that were sent twice. A leecher that forgot its pieces in a restart downloads
/// a third again.
fn expectCounts(qbt: *Client, node: *Node, cell: Cell) !void {
    const size = Fixture.total_size;
    // What was on its way when varuna ended the connection is sent again.
    const loses_blocks = cell.restart or cell.unchecked == .damaged;
    // Both clients publish their counts a moment after the last block. A count
    // that still rises passes through the right value, so wait until it stands.
    const deadline = Shell.nowSeconds() + 30;
    var before: [2]u64 = .{ 0, 0 };
    while (true) {
        const theirs = try qbt.torrent();
        const theirs_moved = if (cell.varuna == .seeds) theirs.downloaded else theirs.uploaded;
        const ours_moved = try node.property(if (cell.varuna == .seeds) "total_uploaded" else "total_downloaded");
        const now: [2]u64 = .{ theirs_moved, ours_moved };
        const stands = std.mem.eql(u64, &now, &before);
        before = now;
        const good = stands and isAbout(theirs_moved, size) and (isAbout(ours_moved, size) or loses_blocks);
        const is_late = Shell.nowSeconds() > deadline;
        if (good or is_late or (stands and theirs_moved > size)) {
            std.debug.print("bytes moved: payload {d}, qBittorrent counted {d}, varuna counted {d}\n", .{ size, theirs_moved, ours_moved });
            if (good) return;
            return error.WrongByteCount;
        }
        thread.sleep(2 * std.time.ns_per_s);
    }
}

fn isDamaged(piece: u64) bool {
    return piece == 200;
}

fn isAbout(count: u64, size: u64) bool {
    return count >= size and count <= size + size / 10;
}

const Hashes = struct {
    /// What peers and trackers see: 20 bytes each, in hex.
    announced: []const []const u8,
    magnet_topic: []const u8,
    /// Each is empty if the torrent does not have it.
    v1: []const u8 = "",
    v2: []const u8 = "",
};

fn createOurs(shell: *Shell, dir: []const u8, payload: []const u8, tracker_url: []const u8, cell: Cell) ![]const u8 {
    const path = try shell.path(&.{ dir, "ours.torrent" });
    try shell.exec(&.{
        try shell.path(&.{ shell.root, "zig-out/bin/varuna-tools" }), "create",
        "-a",                                                         tracker_url,
        "-l",                                                         try shell.fmt("{d}", .{cell.piece_length}),
        "-o",                                                         path,
        if (cell.version == .hybrid) "--hybrid" else "--pad-files",   try shell.path(&.{ payload, Fixture.name }),
    }, .{});
    return path;
}

/// Writes a copy of a torrent without its "piece layers", which are not part of
/// the info dictionary.
fn withoutHashes(shell: *Shell, dir: []const u8, torrent: []const u8) ![]const u8 {
    const bytes = try fs.cwd().readFileAlloc(shell.arena.allocator(), torrent, 16 * 1024 * 1024);
    const start = std.mem.lastIndexOf(u8, bytes, "12:piece layersd") orelse return error.NoPieceLayers;
    var end = start + "12:piece layersd".len;
    // Strings: a root, its hashes, the next root.
    while (bytes[end] != 'e') {
        const colon = std.mem.indexOfScalarPos(u8, bytes, end, ':') orelse return error.InvalidTorrent;
        end = colon + 1 + try std.fmt.parseInt(usize, bytes[end..colon], 10);
    }
    const path = try shell.path(&.{ dir, "without-hashes.torrent" });
    try shell.writeFile(path, try std.mem.concat(shell.arena.allocator(), u8, &.{ bytes[0..start], bytes[end + 1 ..] }));
    return path;
}

fn torrentHashes(shell: *Shell, torrent: []const u8) !Hashes {
    const inspect = try shell.execCapture(&.{ try shell.path(&.{ shell.root, "zig-out/bin/varuna-tools" }), "inspect", torrent }, .{});
    defer inspect.deinit(shell.allocator);
    const v1 = try harness.parseField(shell, inspect.stdout, "info_hash") orelse return error.MissingInfoHash;
    const v2 = try harness.parseField(shell, inspect.stdout, "info_hash_v2");
    const version = try harness.parseField(shell, inspect.stdout, "version") orelse return error.MissingVersion;
    const arena = shell.arena.allocator();
    if (std.mem.eql(u8, version, "v1")) return .{
        .announced = try arena.dupe([]const u8, &.{v1}),
        .magnet_topic = try shell.fmt("urn:btih:{s}", .{v1}),
        .v1 = v1,
    };
    const v2_hash = v2 orelse return error.MissingInfoHash;
    if (std.mem.eql(u8, version, "v2")) return .{
        .announced = try arena.dupe([]const u8, &.{v2_hash[0..40]}),
        .magnet_topic = try shell.fmt("urn:btmh:1220{s}", .{v2_hash}),
        .v2 = v2_hash,
    };
    return .{
        .announced = try arena.dupe([]const u8, &.{ v1, v2_hash[0..40] }),
        .magnet_topic = try shell.fmt("urn:btih:{s}", .{v1}),
        .v1 = v1,
        .v2 = v2_hash,
    };
}

/// A qBittorrent with one torrent.
const Client = struct {
    shell: *Shell,
    dir: []const u8,
    data_dir: []const u8,
    port: u16,
    peer_port: u16,
    process: Shell.ManagedProcess,
    saw_expected_peer: bool = false,

    fn start(shell: *Shell, parent: []const u8, cell: Cell) !Client {
        const dir = try shell.path(&.{ parent, "qbittorrent" });
        const data_dir = try shell.path(&.{ dir, "data" });
        const config_dir = try shell.path(&.{ dir, "profile/qBittorrent/config" });
        try shell.makePath(data_dir);
        try shell.makePath(config_dir);
        const port = try shell.portOrFree(null);
        const peer_port = try shell.portOrFree(null);
        // Written before the start, because it would use the network at once.
        try shell.writeFile(try shell.path(&.{ config_dir, "qBittorrent.conf" }), try shell.fmt(
            \\[LegalNotice]
            \\Accepted=true
            \\[Network]
            \\PortForwardingEnabled=false
            \\[Preferences]
            \\Connection\ResolvePeerCountries=false
            \\WebUI\Address=127.0.0.1
            \\WebUI\Port={d}
            \\WebUI\LocalHostAuth=false
            \\WebUI\UseUPnP=false
            \\[BitTorrent]
            \\Session\DHTEnabled=false
            \\Session\PeXEnabled=false
            \\Session\LSDEnabled=false
            \\Session\QueueingSystemEnabled=false
            \\Session\Interface=lo
            \\Session\InterfaceName=lo
            \\Session\InterfaceAddress=127.0.0.1
            \\Session\MultiConnectionsPerIp=true
            \\Session\Port={d}
            \\Session\DefaultSavePath={s}
            \\Session\Encryption={d}
            \\Session\BTProtocol={s}
            \\Session\GlobalDLSpeedLimit={d}
            \\Session\GlobalUPSpeedLimit={d}
            \\
        , .{
            port,
            peer_port,
            data_dir,
            @as(u8, if (cell.encryption == .required) 1 else 2),
            if (cell.transport == .tcp) "TCP" else "UTP",
            speed_limit_kib,
            speed_limit_kib,
        }));
        const bin = try harness.findExecutable(shell, "qbittorrent-nox") orelse {
            std.debug.print("qbittorrent-nox not found; use nix develop .#performance-tools\n", .{});
            return error.MissingQbittorrent;
        };
        var process = try shell.spawnLogged(&.{ bin, try shell.fmt("--profile={s}/profile", .{dir}) }, .{
            .cwd = dir,
            .home = dir,
            .stdout_log = try shell.path(&.{ dir, "stdout.log" }),
            .stderr_log = try shell.path(&.{ dir, "stderr.log" }),
        });
        errdefer process.stop();
        try shell.waitForService(&process, port, 30_000);
        return .{ .shell = shell, .dir = dir, .data_dir = data_dir, .port = port, .peer_port = peer_port, .process = process };
    }

    fn get(self: *Client, path: []const u8) !std.json.Value {
        const body = try harness.apiGet(self.shell, self.port, "", path);
        defer self.shell.allocator.free(body);
        // Kept until the end of the run, like other small strings here.
        return std.json.parseFromSliceLeaky(std.json.Value, self.shell.arena.allocator(), body, .{ .allocate = .alloc_always }) catch |err| {
            std.debug.print("qBittorrent answered {s} with: {s}\n", .{ path, body });
            return err;
        };
    }

    /// Lets qBittorrent make the torrent, so that varuna does not read only its own.
    fn createTorrent(self: *Client, payload: []const u8, tracker_url: []const u8, cell: Cell) ![]const u8 {
        const shell = self.shell;
        const torrent_path = try shell.path(&.{ self.dir, "payload.torrent" });
        try harness.apiPostForm(shell, self.port, "", "/api/v2/torrentcreator/addTask", try shell.fmt(
            "sourcePath={s}&torrentFilePath={s}&trackers={s}&format={s}&pieceSize={d}&startSeeding=false&private=false",
            .{
                try harness.urlEncode(shell, try shell.path(&.{ payload, Fixture.name })),
                try harness.urlEncode(shell, torrent_path),
                try harness.urlEncode(shell, tracker_url),
                @tagName(cell.version),
                cell.piece_length,
            },
        ));
        const deadline = Shell.nowSeconds() + 20;
        while (Shell.nowSeconds() < deadline) {
            const tasks = try self.get("/api/v2/torrentcreator/status");
            if (tasks == .array and tasks.array.items.len == 1) {
                const status = tasks.array.items[0].object.get("status").?.string;
                if (std.mem.eql(u8, status, "Finished")) return torrent_path;
                if (std.mem.eql(u8, status, "Failed")) return error.TorrentCreationFailed;
            }
            thread.sleep(50 * std.time.ns_per_ms);
        }
        return error.Timeout;
    }

    fn addTorrent(self: *Client, torrent_path: []const u8) !void {
        try harness.apiPostTorrentMultipart(self.shell, "127.0.0.1", self.port, "", torrent_path, self.data_dir);
    }

    fn addMagnet(self: *Client, magnet: []const u8) !void {
        const body = try self.shell.fmt("urls={s}", .{try harness.urlEncode(self.shell, magnet)});
        try harness.apiPostForm(self.shell, self.port, "", "/api/v2/torrents/add", body);
    }

    const Torrent = struct { hash: []const u8 = "", state: []const u8 = "", progress: f64 = 0, downloaded: u64 = 0, uploaded: u64 = 0 };

    /// Empty until the torrent is in the list.
    fn torrent(self: *Client) !Torrent {
        const list = try self.get("/api/v2/torrents/info");
        if (list != .array or list.array.items.len == 0) return .{};
        const object = list.array.items[0].object;
        return .{
            .hash = object.get("hash").?.string,
            .state = object.get("state").?.string,
            .progress = harness.jsonFloat(object.get("progress")),
            .downloaded = harness.jsonU64(object.get("downloaded")),
            .uploaded = harness.jsonU64(object.get("uploaded")),
        };
    }

    /// qBittorrent shows the hashes that the torrent file has.
    fn expectHashes(self: *Client, hashes: Hashes) !void {
        const object = (try self.get("/api/v2/torrents/info")).array.items[0].object;
        const v1 = object.get("infohash_v1").?.string;
        const v2 = object.get("infohash_v2").?.string;
        if (std.mem.eql(u8, v1, hashes.v1) and std.mem.eql(u8, v2, hashes.v2)) return;
        std.debug.print("qBittorrent shows the hashes {s} {s}, expected {s} {s}\n", .{ v1, v2, hashes.v1, hashes.v2 });
        return error.WrongHashes;
    }

    fn waitUntilSeeding(self: *Client) !void {
        const deadline = Shell.nowSeconds() + 30;
        while (Shell.nowSeconds() < deadline) {
            const state = (try self.torrent()).state;
            if (std.mem.eql(u8, state, "stalledUP") or std.mem.eql(u8, state, "uploading")) return;
            thread.sleep(50 * std.time.ns_per_ms);
        }
        return error.Timeout;
    }

    /// Waits until the tracker knows this client, so that the next announce by
    /// another peer returns it.
    fn waitUntilAnnounced(self: *Client) !void {
        const deadline = Shell.nowSeconds() + 30;
        var last: []const u8 = "";
        while (Shell.nowSeconds() < deadline) {
            const list = try self.get(try self.shell.fmt("/api/v2/torrents/trackers?hash={s}", .{(try self.torrent()).hash}));
            if (list == .array) for (list.array.items) |tracker| {
                const url = tracker.object.get("url").?.string;
                if (!std.mem.startsWith(u8, url, "http")) continue;
                // The status 2 is "working". A next announce may already be on
                // its way, and then only the number of peers tells of the first.
                const peers = tracker.object.get("num_peers").?.integer;
                if (harness.jsonU64(tracker.object.get("status")) == 2 or peers > 0) return;
                last = try self.shell.fmt("{f}", .{std.json.fmt(tracker, .{})});
            };
            thread.sleep(50 * std.time.ns_per_ms);
        }
        std.debug.print("qBittorrent has not announced in 30 s: {s}\n", .{last});
        return error.Timeout;
    }

    /// Waits until qBittorrent has closed the connections to a peer that ended.
    fn waitUntilAlone(self: *Client) !void {
        const deadline = Shell.nowSeconds() + 30;
        while (Shell.nowSeconds() < deadline) {
            if ((try self.connectedPeers()).len == 0) return;
            thread.sleep(50 * std.time.ns_per_ms);
        }
        return error.Timeout;
    }

    fn connectedPeers(self: *Client) ![]const std.json.Value {
        const hash = (try self.torrent()).hash;
        if (hash.len == 0) return &.{};
        const response = self.get(try self.shell.fmt("/api/v2/sync/torrentPeers?rid=0&hash={s}", .{hash})) catch |err| switch (err) {
            // "Not Found": the ID of a magnet link can change when its metadata
            // arrives.
            error.SyntaxError => return &.{},
            else => return err,
        };
        if (response != .object) return &.{};
        const list = response.object.get("peers") orelse return &.{};
        return list.object.values();
    }

    /// Checks how the peers that moved data are connected.
    fn observePeers(self: *Client, cell: Cell) !void {
        for (try self.connectedPeers()) |peer| {
            const object = peer.object;
            if (harness.jsonU64(object.get("downloaded")) + harness.jsonU64(object.get("uploaded")) == 0) continue;
            const connection = object.get("connection").?.string;
            const flags = object.get("flags").?.string;
            // It connects again. The counts are still those of the last connection.
            if (cell.unchecked == .damaged and flags.len == 0) continue;
            // Not at the end: then it has seen everything.
            if (cell.super_seeding and (try self.torrent()).progress < 0.9 and harness.jsonFloat(object.get("progress")) > 0.95) return error.PeerLooksComplete;
            const is_utp = std.mem.indexOf(u8, flags, "P") != null;
            // E is an encrypted stream, e only an encrypted handshake.
            const is_encrypted = std.mem.indexOfScalar(u8, flags, 'E') != null;
            const has_handshake_only = std.mem.indexOfScalar(u8, flags, 'e') != null;
            if (is_utp != (cell.transport == .utp) or is_encrypted != (cell.encryption == .required) or has_handshake_only) {
                std.debug.print("a peer moved data over {s} with flags {s}\n", .{ connection, flags });
                return error.WrongProtocolUsed;
            }
            if (!self.saw_expected_peer) std.debug.print("peer: {s}, flags {s}\n", .{ connection, flags });
            self.saw_expected_peer = true;
        }
    }
};
