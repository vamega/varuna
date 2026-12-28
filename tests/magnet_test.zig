//! Magnet links, from the link to the download, in a daemon without a
//! process: its main loop, session manager and event loop are the real ones.
//! The tracker and the peers are sockets on loopback that the test answers.

const std = @import("std");
const printReport = @import("logging").report;
const fs = @import("fs_compat");
const net = @import("net_compat");
const posix = @import("posix_compat");
const varuna = @import("varuna");
const fake_swarm = @import("fake_swarm.zig");
const side_by_side = @import("side_by_side.zig");
const Tracker = fake_swarm.Tracker;
const Peer = fake_swarm.Peer;

const mse = varuna.crypto.mse;
const EventLoop = varuna.io.event_loop.EventLoop;
const MetadataFetch = varuna.io.metadata_handler.AsyncMetadataFetch;
const MainLoop = varuna.daemon.main_loop.MainLoopOf(varuna.io.backend.RealIO);
const SessionManager = varuna.daemon.session_manager.SessionManager;
const Clock = varuna.runtime.Clock;
const State = varuna.daemon.torrent_session.State;
const Stats = varuna.daemon.torrent_session.Stats;

const testing = std.testing;
/// Passes of the main loop to wait for something that must happen. One takes
/// at most 5 ms in this test harness.
const patience = 1000;

/// A daemon, a tracker and peers.
const World = struct {
    el: EventLoop,
    manager: SessionManager,
    loop: MainLoop,
    dir: fs.TmpDir,
    path: []const u8,
    tracker: Tracker,
    peers: [4]Peer,
    ports: [4]u16,
    info: []const u8,
    hash: [40]u8,

    const Metadata = struct { private: bool = false, pieces: u32 = 1000, name: []const u8 = "real" };

    fn create(metadata: Metadata) !*World {
        const allocator = testing.allocator;
        const self = try allocator.create(World);
        errdefer allocator.destroy(self);
        self.el = EventLoop.initBare(allocator, 1) catch |err| return if (err == error.SystemResources) error.SkipZigTest else err;
        // Else one key in 256 makes a peer that needs encryption be dialed twice.
        self.el.random = .simRandom(1);
        self.el.port = 1;
        self.el.encryption_mode = .disabled;
        self.el.transport_disposition = .tcp_only;
        // Keeps the main loop going, as in the daemon.
        self.el.startPeriodicSync();
        self.manager = .init(allocator);
        self.manager.shared_event_loop = &self.el;
        self.loop = .{ .event_loop = &self.el, .session_manager = &self.manager, .idle_timeout_ms = 5 };
        self.dir = fs.tmpDir(.{});
        self.path = try self.dir.dir.realpathAlloc(allocator, ".");

        const hashes = try allocator.alloc(u8, metadata.pieces * 20);
        defer allocator.free(hashes);
        @memset(hashes, 'x');
        self.info = try std.fmt.allocPrint(allocator, "d5:filesld6:lengthi{d}e4:pathl5:a.binee" ++
            "d6:lengthi{d}e4:pathl5:b.bineee4:name{d}:{s}12:piece lengthi4e6:pieces{d}:{s}{s}e", .{
            metadata.pieces * 4 - 1, 1, metadata.name.len, metadata.name, hashes.len, hashes, if (metadata.private) "7:privatei1e" else "",
        });
        var digest: [20]u8 = undefined;
        std.crypto.hash.Sha1.hash(self.info, &digest, .{});
        self.hash = std.fmt.bytesToHex(digest, .lower);

        self.tracker = .{ .server = .{ .listener = try .init() } };
        for (&self.peers, &self.ports) |*peer, *port| {
            peer.* = .{ .server = .{ .listener = try .init() }, .info = self.info, .hashes = .{digest} };
            port.* = peer.server.listener.port;
        }
        return self;
    }

    fn destroy(self: *World) void {
        self.manager.deinit();
        self.el.deinit();
        self.tracker.server.deinit();
        for (&self.peers) |*peer| peer.server.deinit();
        testing.allocator.free(self.info);
        testing.allocator.free(self.path);
        self.dir.cleanup();
        testing.allocator.destroy(self);
    }

    fn tick(self: *World) !void {
        self.loop.tick();
        try self.tracker.poll();
        for (&self.peers) |*peer| try peer.poll();
    }

    fn link(self: *const World, buf: []u8) ![]const u8 {
        return std.fmt.bufPrint(buf, "magnet:?xt=urn:btih:{s}&tr=http%3A%2F%2F127.0.0.1%3A{d}%2Fannounce", .{ &self.hash, self.tracker.server.listener.port });
    }

    fn add(self: *World) !void {
        var buf: [256]u8 = undefined;
        _ = try self.manager.addMagnet(try self.link(&buf), self.path, .{});
    }

    /// Add a torrent that has these metadata, and return its hash.
    fn addTorrentWith(self: *World, info: []const u8) ![40]u8 {
        var url_buf: [64]u8 = undefined;
        const url = try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/announce", .{self.tracker.server.listener.port});
        const bytes = try std.fmt.allocPrint(testing.allocator, "d8:announce{d}:{s}4:info{s}e", .{ url.len, url, info });
        defer testing.allocator.free(bytes);
        return (try self.manager.addTorrent(bytes, self.path, .{})).info_hash_hex;
    }

    /// The last announce has this event.
    fn expectEvent(self: *const World, comptime event: []const u8) !void {
        const request = self.tracker.request();
        errdefer printReport("the last of {d} announces: {s}\n", .{ self.tracker.announces, request });
        try testing.expect(std.mem.indexOf(u8, request, "event=" ++ event) != null);
    }

    fn session(self: *World) *varuna.daemon.torrent_session.TorrentSession {
        return self.manager.sessions.get(&self.hash).?;
    }

    fn pauseAndExpectSilence(self: *World) !void {
        try self.manager.pauseTorrent(&self.hash);
        try testing.expectEqual(State.paused, (try self.stats()).state);
        self.tracker.status = 200;
        for (0..patience) |_| {
            if (std.mem.indexOf(u8, self.tracker.request(), "event=stopped") != null and self.tracker.server.open() == 0) break;
            try self.tick();
        } else return error.TestTimedOut;
        const announces = self.tracker.announces;
        const connections = self.peers[0].server.accepted;
        for (0..5) |_| try self.tick();
        try testing.expectEqual(announces, self.tracker.announces);
        try testing.expectEqual(connections, self.peers[0].server.accepted);
        try testing.expectEqual(0, self.tracker.server.open() + self.peers[0].server.open());
    }

    /// Let time pass for the metadata fetches.
    fn skipSeconds(self: *World, seconds: i64) !void {
        for (self.el.metadata_fetches.items) |fetch| {
            for (&fetch.slots) |*slot| {
                if (slot.waiting_since) |*since| since.* -= seconds;
            }
        }
        try self.tick();
    }

    fn stats(self: *World) !Stats {
        return self.manager.getStats(&self.hash);
    }

    fn waitForState(self: *World, state: State) !void {
        for (0..patience) |_| {
            const now = try self.stats();
            if (now.state == state) return;
            if (now.state == .@"error") {
                printReport("torrent stopped: {s}\n", .{now.error_msg orelse "?"});
                return error.TorrentFailed;
            }
            try self.tick();
        }
        return error.TestTimedOut;
    }

    fn waitFor(self: *World, counter: *const u32, value: u32) !void {
        for (0..patience) |_| {
            if (counter.* >= value) return;
            try self.tick();
        }
        return error.TestTimedOut;
    }

    fn expectMetadata(self: *World) !void {
        const now = try self.stats();
        try testing.expect(now.has_metadata);
        try testing.expectEqualStrings("real", now.name);
        try testing.expectEqual(4000, now.total_size);
        const files = try self.manager.getSessionFiles(testing.allocator, &self.hash);
        defer SessionManager.freeFileInfos(testing.allocator, files);
        try testing.expectEqual(2, files.len);
        try testing.expectEqualStrings("real/a.bin", files[0].name);
    }
};

test "removing a torrent whose tracker does not answer returns at once" {
    const Request = enum { announce, scrape };
    const Check = struct {
        fn one(waiting_for: Request) !void {
            const w = try World.create(.{});
            defer w.destroy();
            if (waiting_for == .announce) w.tracker.status = null;
            _ = try w.addTorrentWith(w.info);
            try w.waitFor(switch (waiting_for) {
                .announce => &w.tracker.announces,
                .scrape => &w.tracker.scrapes,
            }, 1);
            try testing.expect(w.tracker.server.open() > 0);
            try w.manager.removeTorrent(&w.hash);
            if (waiting_for == .announce) {
                // The tracker may have seen the announce, so that goes on. Nothing
                // of the torrent is left when the answer comes.
                for (0..5) |_| try w.tick();
                try testing.expectEqual(1, w.tracker.announces);
                w.tracker.status = 200;
            }
            try w.waitFor(&w.tracker.announces, 2);
            try w.expectEvent("stopped");
            // The slot of the request is free again, and the tracker sees the end.
            for (0..patience) |_| {
                if (w.tracker.server.open() == 0) break;
                try w.tick();
            } else return error.TestTimedOut;
        }
    };
    try side_by_side.run(Request, std.enums.values(Request), .waits, Check.one);
}

test "a tracker hears that a torrent was paused, before it hears that it runs again" {
    const w = try World.create(.{});
    defer w.destroy();
    const hash = try w.addTorrentWith(w.info);
    try w.waitFor(&w.tracker.announces, 1);
    for (0..5) |_| try w.tick();
    w.tracker.status = null;

    try w.manager.pauseTorrent(&hash);
    try testing.expectEqual(State.paused, (try w.stats()).state);
    try w.waitFor(&w.tracker.announces, 2);
    try w.expectEvent("stopped");

    // The tracker has not answered yet, so it might still have to read this.
    try w.manager.resumeTorrent(&hash);
    try w.waitForState(.downloading);
    for (0..10) |_| try w.tick();
    try testing.expectEqual(2, w.tracker.announces);
    w.tracker.status = 200;
    try w.waitFor(&w.tracker.announces, 3);
    try w.expectEvent("started");

    // A torrent that is paused already has left.
    try w.manager.pauseTorrent(&hash);
    try w.waitFor(&w.tracker.announces, 4);
    try w.expectEvent("stopped");
    try w.manager.removeTorrent(&hash);
    for (0..10) |_| try w.tick();
    try testing.expectEqual(4, w.tracker.announces);
}

test "a tracker does not hear of a torrent that goes before it was announced" {
    const w = try World.create(.{});
    defer w.destroy();
    // A tracker that has not answered yet gets one request at a time.
    w.tracker.status = null;
    _ = try w.addTorrentWith(w.info);
    try w.waitFor(&w.tracker.announces, 1);
    const other = try w.addTorrentWith("d6:lengthi4e4:name5:other12:piece lengthi4e6:pieces20:xxxxxxxxxxxxxxxxxxxxe");
    for (0..patience) |_| {
        if (w.manager.sessions.get(&other).?.hasTrackerRequest(.announce)) break;
        try w.tick();
    } else return error.TestTimedOut;

    try w.manager.removeTorrent(&other);
    w.tracker.status = 200;
    for (0..20) |_| try w.tick();
    try testing.expectEqual(1, w.tracker.announces);
}

/// A torrent with a tracker of its own, and a second one that the user added.
const TwoTrackers = struct {
    w: *World,
    second: Tracker,
    hash: [40]u8,
    url_buf: [2][64]u8 = undefined,
    first_url: []const u8 = undefined,
    second_url: []const u8 = undefined,

    fn init(self: *TwoTrackers) !void {
        const w = try World.create(.{});
        errdefer w.destroy();
        self.* = .{ .w = w, .second = .{ .server = .{ .listener = try .init() } }, .hash = undefined };
        self.first_url = try std.fmt.bufPrint(&self.url_buf[0], "http://127.0.0.1:{d}/announce", .{w.tracker.server.listener.port});
        self.second_url = try std.fmt.bufPrint(&self.url_buf[1], "http://127.0.0.1:{d}/announce", .{self.second.server.listener.port});
    }

    fn deinit(self: *TwoTrackers) void {
        self.w.destroy();
        self.second.server.deinit();
    }

    fn tick(self: *TwoTrackers, count: u32) !void {
        for (0..count) |_| {
            try self.w.tick();
            try self.second.poll();
        }
    }

    fn addBoth(self: *TwoTrackers) !void {
        self.hash = try self.w.addTorrentWith(self.w.info);
        try self.waitForAnnounces(1, 0);
        try self.w.manager.addTrackers(&self.hash, &.{self.second_url});
        try self.waitForAnnounces(1, 1);
        try expectLast(&self.second, "started");
    }

    /// Wait for exactly this many, and see that there are no more.
    fn waitForAnnounces(self: *TwoTrackers, first: u32, second: u32) !void {
        errdefer printReport("announces: {d} and {d}, expected {d} and {d}\n", .{ self.w.tracker.announces, self.second.announces, first, second });
        for (0..patience) |_| {
            if (self.w.tracker.announces >= first and self.second.announces >= second) break;
            try self.tick(1);
        } else return error.TestTimedOut;
        try self.tick(10);
        try testing.expectEqual(first, self.w.tracker.announces);
        try testing.expectEqual(second, self.second.announces);
    }

    fn expectLast(tracker: *const Tracker, comptime event: []const u8) !void {
        errdefer printReport("the last of {d} announces: {s}\n", .{ tracker.announces, tracker.request() });
        try testing.expect(std.mem.indexOf(u8, tracker.request(), "event=" ++ event) != null);
    }
};

test "a tracker that is removed hears that the torrent leaves, and the others hear nothing" {
    var t: TwoTrackers = undefined;
    try t.init();
    defer t.deinit();
    try t.addBoth();

    try t.w.manager.removeTrackers(&t.hash, &.{t.second_url});
    try t.waitForAnnounces(1, 2);
    try TwoTrackers.expectLast(&t.second, "stopped");
    // It is no longer one of them.
    try t.w.manager.pauseTorrent(&t.hash);
    try t.waitForAnnounces(2, 2);
    try TwoTrackers.expectLast(&t.w.tracker, "stopped");
}

test "a tracker from the metainfo that is removed hears that the torrent leaves" {
    var t: TwoTrackers = undefined;
    try t.init();
    defer t.deinit();
    try t.addBoth();

    try t.w.manager.removeTrackers(&t.hash, &.{t.first_url});
    try t.waitForAnnounces(2, 1);
    try TwoTrackers.expectLast(&t.w.tracker, "stopped");
}

test "an edited tracker hears stopped, the new one started, and the others nothing" {
    var t: TwoTrackers = undefined;
    try t.init();
    defer t.deinit();
    try t.addBoth();
    var third: Tracker = .{ .server = .{ .listener = try .init() } };
    defer third.server.deinit();
    var buf: [64]u8 = undefined;
    const third_url = try std.fmt.bufPrint(&buf, "http://127.0.0.1:{d}/announce", .{third.server.listener.port});

    try t.w.manager.editTracker(&t.hash, t.second_url, third_url);
    for (0..patience) |_| {
        if (third.announces > 0) break;
        try t.tick(1);
        try third.poll();
    } else return error.TestTimedOut;
    try TwoTrackers.expectLast(&third, "started");
    try t.waitForAnnounces(1, 2);
    try TwoTrackers.expectLast(&t.second, "stopped");
}

test "a removed tracker with an announce on its way hears stopped after it" {
    var t: TwoTrackers = undefined;
    try t.init();
    defer t.deinit();
    t.second.status = null;
    try t.addBoth();

    try t.w.manager.removeTrackers(&t.hash, &.{t.second_url});
    try t.waitForAnnounces(1, 1);
    t.second.status = 200;
    try t.waitForAnnounces(1, 2);
    try TwoTrackers.expectLast(&t.second, "stopped");
}

test "removing a tracker leaves the announce to another one alone" {
    var t: TwoTrackers = undefined;
    try t.init();
    defer t.deinit();
    try t.addBoth();
    t.w.tracker.status = null;
    try t.w.manager.forceReannounce(&t.hash);
    try t.waitForAnnounces(2, 2);
    const session = t.w.manager.sessions.get(&t.hash).?;

    try t.w.manager.removeTrackers(&t.hash, &.{t.second_url});
    session.announce_answered = false;
    t.w.tracker.status = 200;
    try t.waitForAnnounces(2, 3);
    try testing.expect(session.announce_answered);
}

test "a tracker that never got an announce does not hear that it is removed" {
    var t: TwoTrackers = undefined;
    try t.init();
    defer t.deinit();
    try t.addBoth();
    try t.w.manager.pauseTorrent(&t.hash);
    try t.waitForAnnounces(2, 2);

    // A torrent that is paused has left all of them.
    try t.w.manager.removeTrackers(&t.hash, &.{t.second_url});
    try t.waitForAnnounces(2, 2);
}

test "when the last tracker to answer is removed, the others are asked again soon" {
    var t: TwoTrackers = undefined;
    try t.init();
    defer t.deinit();
    try t.addBoth();
    t.w.tracker.status = 503;
    t.second.status = null;
    try t.w.manager.forceReannounce(&t.hash);
    try t.waitForAnnounces(2, 2);
    const session = t.w.manager.sessions.get(&t.hash).?;
    const now = Clock.realClock().now();
    try testing.expect(session.next_announce_time.load(.acquire) > now + 1000);

    try t.w.manager.removeTrackers(&t.hash, &.{t.second_url});
    try testing.expect(session.next_announce_time.load(.acquire) <= now + 60);
}

test "a new tracker that fails does not change when the others are asked" {
    var t: TwoTrackers = undefined;
    try t.init();
    defer t.deinit();
    t.second.status = 503;
    t.hash = try t.w.addTorrentWith(t.w.info);
    try t.waitForAnnounces(1, 0);
    const session = t.w.manager.sessions.get(&t.hash).?;
    const next = session.next_announce_time.load(.acquire) - 100;
    session.next_announce_time.store(next, .release);
    for ([_]u16{ 503, 200 }) |status| {
        t.second.status = status;
        const before = t.second.announces;
        try t.w.manager.addTrackers(&t.hash, &.{t.second_url});
        try t.waitForAnnounces(1, before + 1);
        try testing.expectEqual(next, session.next_announce_time.load(.acquire));
        try t.w.manager.removeTrackers(&t.hash, &.{t.second_url});
        try t.waitForAnnounces(1, before + 2);
    }
}

test "an idle daemon that stops says goodbye to its tracker, but not for long" {
    const signal = varuna.io.signal;
    for ([_]bool{ true, false }) |tracker_answers| {
        errdefer printReport("tracker answers: {}\n", .{tracker_answers});
        const w = try World.create(.{});
        defer w.destroy();
        try w.add();
        try w.waitFor(&w.tracker.announces, 1);
        for (0..5) |_| try w.tick();
        if (!tracker_answers) w.tracker.status = null;

        try w.el.installSignalFd();
        defer signal.uninstallForTest();
        try posix.raise(posix.SIG.TERM);
        for (0..patience) |_| {
            if (signal.isShutdownRequested()) break;
            _ = w.loop.beginDrain();
            try w.tick();
            if (tracker_answers or w.tracker.announces < 2 or w.el.goodbye_deadline == 0) continue;
            // It waits for the answer.
            for (0..5) |_| try w.tick();
            try testing.expect(w.el.running);
            try testing.expect(w.el.goodbye_deadline < w.el.drain_deadline);
            w.el.goodbye_deadline = 0;
            // Now it stops at once, not when the request or the drain times out.
            for (0..10) |_| if (!signal.isShutdownRequested()) try w.tick();
            try testing.expect(signal.isShutdownRequested());
        } else return error.TestTimedOut;
        try testing.expectEqual(2, w.tracker.announces);
        try testing.expect(std.mem.indexOf(u8, w.tracker.request(), "event=stopped") != null);
    }
}

test "the DHT knows the active public torrents, and which of them want peers" {
    const w = try World.create(.{});
    defer w.destroy();
    const engine = try varuna.dht.DhtEngine.create(testing.allocator, &w.el.random, @splat(0xbb));
    defer {
        w.el.dht_engine = null;
        engine.deinit();
        testing.allocator.destroy(engine);
    }
    w.el.dht_engine = engine;
    const private = try w.addTorrentWith("d6:lengthi4e4:name5:other12:piece lengthi4e6:pieces20:xxxxxxxxxxxxxxxxxxxx7:privatei1ee");
    const public = try w.addTorrentWith(w.info);
    try w.waitForState(.downloading);
    for (0..patience) |_| {
        if (w.manager.sessions.get(&private).?.state == .downloading) break;
        try w.tick();
    } else return error.TestTimedOut;
    for (0..5) |_| try w.tick();
    try testing.expectEqual(1, engine.registeredSearchCount());
    const search = engine.searches.get(w.session().info_hash).?;
    for (0..patience) |_| {
        if (search.wants_peers) break;
        try w.tick();
    } else return error.TestTimedOut;

    w.session().state = .seeding;
    w.session().tellDhtOfPeers();
    try testing.expect(!search.wants_peers);
    w.session().state = .downloading;
    // A requery registers a torrent too.
    w.session().dht_registered = false;
    try w.manager.pauseTorrent(&public);
    for (0..5) |_| try w.tick();
    try testing.expectEqual(0, engine.registeredSearchCount());
}

test "a magnet link becomes a download" {
    const w = try World.create(.{});
    defer w.destroy();
    w.tracker.peers = w.ports[0..1];
    try w.add();
    try testing.expectEqual(State.metadata_fetching, (try w.stats()).state);
    try testing.expectEqualStrings(&w.hash, (try w.stats()).name);
    try w.waitForState(.downloading);
    try w.expectMetadata();
    // The peers are known already: the download does not wait for the tracker.
    try w.waitFor(&w.peers[0].server.accepted, 2);
}

test "metadata is asked for with the encryption that is set" {
    const Case = struct { mode: mse.EncryptionMode, peer_needs_encryption: bool, connections: u32, gets_metadata: bool = true };
    const cases = [_]Case{
        .{ .mode = .forced, .peer_needs_encryption = true, .connections = 1 },
        .{ .mode = .preferred, .peer_needs_encryption = true, .connections = 1 },
        .{ .mode = .preferred, .peer_needs_encryption = false, .connections = 2 },
        .{ .mode = .forced, .peer_needs_encryption = false, .connections = 1, .gets_metadata = false },
    };
    const Check = struct {
        fn one(case: Case) !void {
            const w = try World.create(.{});
            defer w.destroy();
            w.el.encryption_mode = case.mode;
            w.peers[0].needs_encryption = case.peer_needs_encryption;
            w.tracker.peers = w.ports[0..1];
            try w.add();
            if (case.gets_metadata) {
                try w.waitFor(&w.peers[0].pieces_sent, 1);
                try testing.expectEqual(case.connections, w.peers[0].server.accepted);
                try w.waitForState(.downloading);
                try w.expectMetadata();
            } else {
                try w.waitFor(&w.peers[0].server.accepted, 1);
                for (0..10) |_| try w.tick();
                try testing.expectEqual(case.connections, w.peers[0].server.accepted);
                try testing.expectEqual(0, w.peers[0].pieces_sent);
            }
        }
    };
    try side_by_side.run(Case, &cases, .waits, Check.one);
}

test "a peer that hangs up because of the key is dialed again with another one" {
    // libtorrent does that for one key in 256. The next regular try is
    // 5 s later for the metadata, and 30 s later for the download.
    const w = try World.create(.{});
    defer w.destroy();
    w.el.encryption_mode = .forced;
    const peer = &w.peers[0];
    peer.needs_encryption = true;
    // The first connection is for the metadata, the third for the download.
    peer.short_secrets = 0b101;
    w.tracker.peers = w.ports[0..1];
    try w.add();
    try w.waitFor(&peer.server.accepted, 2);
    // At once, not as the regular try after a failure.
    try testing.expectEqual(0, w.session().magnet_peers.items[0].failures);
    try w.waitForState(.downloading);
    try w.expectMetadata();
    try w.waitFor(&peer.encrypted, 2);
    try testing.expectEqual(4, peer.server.accepted);
}

test "a peer that spoils every key is not dialed for ever" {
    const w = try World.create(.{});
    defer w.destroy();
    w.el.encryption_mode = .forced;
    const peer = &w.peers[0];
    peer.needs_encryption = true;
    peer.short_secrets = std.math.maxInt(u16);
    w.tracker.peers = w.ports[0..1];
    try w.add();
    // Twice for the metadata, which the peer does not give.
    try w.waitFor(&peer.server.accepted, 2);
    for (0..20) |_| try w.tick();
    try testing.expectEqual(2, peer.server.accepted);
}

test "a magnet link whose tracker knows no peers waits before it asks again" {
    const w = try World.create(.{});
    defer w.destroy();
    try w.add();
    try w.waitFor(&w.tracker.announces, 1);
    for (0..20) |_| try w.tick();
    try testing.expectEqual(1, w.tracker.announces);
    try testing.expectEqual(State.metadata_fetching, (try w.stats()).state);
}

test "removing a magnet link in any phase leaves nothing behind that uses it" {
    const Phase = enum { added, announcing, connecting, handshake, waiting_for_a_piece, waiting_to_retry };
    const Check = struct {
        fn one(phase: Phase) !void {
            const w = try World.create(.{});
            defer w.destroy();
            w.tracker.peers = w.ports[0..1];
            switch (phase) {
                .added, .connecting, .waiting_to_retry => {},
                .announcing => w.tracker.status = null,
                .handshake => w.peers[0].stops_at = .handshake,
                .waiting_for_a_piece => w.peers[0].stops_at = .piece,
            }
            if (phase == .waiting_to_retry) w.tracker.peers = &.{};
            try w.add();
            if (phase != .added) try w.waitFor(&w.tracker.announces, 1);
            switch (phase) {
                .added, .announcing => {},
                .connecting => for (0..patience) |_| {
                    if (w.el.metadata_fetches.items.len > 0) break;
                    try w.tick();
                } else return error.TestTimedOut,
                .handshake, .waiting_for_a_piece => {
                    try w.waitFor(&w.peers[0].server.accepted, 1);
                    for (0..5) |_| try w.tick();
                },
                .waiting_to_retry => for (0..5) |_| try w.tick(),
            }
            try w.manager.removeTorrent(&w.hash);
            w.tracker.status = 200;
            try testing.expectEqual(0, w.el.metadata_fetches.items.len);
            if (phase == .added) {
                for (0..5) |_| try w.tick();
                try testing.expectEqual(0, w.tracker.announces);
            } else {
                try w.waitFor(&w.tracker.announces, 2);
                try w.expectEvent("stopped");
                for (0..5) |_| try w.tick();
            }
            try testing.expectEqual(0, w.tracker.server.open() + w.peers[0].server.open());
        }
    };
    try side_by_side.run(Phase, std.enums.values(Phase), .waits, Check.one);
}

test "a magnet link pauses and resumes in any phase" {
    const w = try World.create(.{});
    defer w.destroy();
    w.tracker.peers = w.ports[0..1];
    w.tracker.status = null;
    try w.add();
    try w.waitFor(&w.tracker.announces, 1);
    try w.pauseAndExpectSilence();

    w.peers[0].stops_at = .piece;
    try w.manager.resumeTorrent(&w.hash);
    try w.waitFor(&w.peers[0].server.accepted, 1);
    for (0..5) |_| try w.tick();
    try testing.expect(std.mem.indexOf(u8, w.tracker.request(), "event=started") != null);
    try testing.expect(std.mem.indexOf(u8, w.tracker.request(), "left=0") == null);
    try w.pauseAndExpectSilence();

    w.peers[0].stops_at = .never;
    try w.manager.resumeTorrent(&w.hash);
    try w.waitForState(.downloading);
    try w.expectMetadata();
    try w.pauseAndExpectSilence();
    try w.manager.resumeTorrent(&w.hash);
    try w.waitForState(.downloading);
}

test "a pause while a magnet link becomes a torrent holds" {
    const w = try World.create(.{});
    defer w.destroy();
    w.tracker.peers = w.ports[0..1];
    try w.add();
    try w.waitForState(.checking);
    try w.manager.pauseTorrent(&w.hash);
    try w.waitForState(.paused);
    try w.expectMetadata();
}

test "peers that lie about the metadata, or say nothing, do not hide the honest one" {
    const w = try World.create(.{});
    defer w.destroy();
    w.tracker.peers = &w.ports;
    w.peers[0].wrong = true;
    w.peers[1].claimed_size = 100;
    w.peers[2].claimed_size = @intCast(w.info.len + 1);
    try w.add();
    try w.waitForState(.downloading);
    try w.expectMetadata();
    try testing.expect(w.peers[0].pieces_sent > 0);
}

test "a silent peer makes room for the next one" {
    const w = try World.create(.{});
    defer w.destroy();
    w.tracker.peers = &w.ports;
    w.peers[0].stops_at = .handshake;
    w.peers[1].stops_at = .extension_handshake;
    w.peers[2].stops_at = .piece;
    try w.add();
    for (0..3) |i| try w.waitFor(&w.peers[i].server.accepted, 1);
    for (0..5) |_| try w.tick();
    try testing.expectEqual(0, w.peers[3].server.accepted);
    try w.skipSeconds(MetadataFetch.patience_s + 1);
    try w.waitForState(.downloading);
}

test "a magnet link asks again when all peers have failed" {
    const w = try World.create(.{});
    defer w.destroy();
    w.tracker.peers = w.ports[0..1];
    w.peers[0].wrong = true;
    try w.add();
    try w.waitFor(&w.peers[0].pieces_sent, 1);
    for (0..10) |_| try w.tick();
    try testing.expectEqual(State.metadata_fetching, (try w.stats()).state);
    try testing.expectEqual(1, w.peers[0].server.accepted);

    // It is asked again later, not at once, and less often each time.
    const known = &w.session().magnet_peers.items[0];
    for ([_]i64{ 5, 10, 20 }, 1..) |delay, tries| {
        for (0..patience) |_| {
            if (!known.asked) break;
            try w.tick();
        } else return error.TestTimedOut;
        try testing.expectEqual(tries, w.peers[0].server.accepted);
        const wait = known.retry_time - Clock.realClock().now();
        try testing.expect(wait <= delay and wait > @divTrunc(delay, 2));
        known.retry_time = 0;
        try w.waitFor(&w.peers[0].server.accepted, @intCast(tries + 1));
    }

    // A peer that is new does not have to wait for the next round.
    const late = try net.Address.parseIp4("127.0.0.1", w.ports[1]);
    try testing.expectEqual(1, try w.manager.addManualPeers(&w.hash, &.{late}));
    try testing.expectEqual(0, try w.manager.addManualPeers(&w.hash, &.{late}));
    try w.waitForState(.downloading);
}

test "a magnet link without trackers waits for peers from the user or the DHT" {
    const Source = enum { user, dht };
    const Check = struct {
        fn one(source: Source) !void {
            const w = try World.create(.{});
            defer w.destroy();
            var buf: [128]u8 = undefined;
            _ = try w.manager.addMagnet(try std.fmt.bufPrint(&buf, "magnet:?xt=urn:btih:{s}", .{&w.hash}), w.path, .{});
            for (0..10) |_| try w.tick();
            try testing.expectEqual(State.metadata_fetching, (try w.stats()).state);

            const peer = try net.Address.parseIp4("127.0.0.1", w.ports[0]);
            switch (source) {
                .user => _ = try w.manager.addManualPeers(&w.hash, &.{peer}),
                .dht => {
                    const finder = w.el.magnet_peers.?;
                    finder.found(finder.context, @splat(9), &.{peer}); // nobody's
                    var hash: [20]u8 = undefined;
                    _ = try std.fmt.hexToBytes(&hash, &w.hash);
                    finder.found(finder.context, hash, &.{peer});
                },
            }
            try w.waitForState(.downloading);
            try w.expectMetadata();
        }
    };
    try side_by_side.run(Source, std.enums.values(Source), .waits, Check.one);
}

test "a tracker that the user adds to a magnet link is asked at once" {
    const w = try World.create(.{});
    defer w.destroy();
    w.tracker.peers = w.ports[0..1];
    var buf: [128]u8 = undefined;
    _ = try w.manager.addMagnet(try std.fmt.bufPrint(&buf, "magnet:?xt=urn:btih:{s}", .{&w.hash}), w.path, .{});
    for (0..5) |_| try w.tick();
    var url_buf: [64]u8 = undefined;
    const url = try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/announce", .{w.tracker.server.listener.port});
    try w.manager.addTrackers(&w.hash, &.{url});
    try w.waitForState(.downloading);
}

test "a private magnet link uses only the peers of its tracker for the download" {
    const w = try World.create(.{ .private = true });
    defer w.destroy();
    w.tracker.peers = w.ports[1..2];
    w.peers[1].stops_at = .handshake;
    try w.add();
    // Nobody knows that it is private before the metadata is here.
    _ = try w.manager.addManualPeers(&w.hash, &.{try net.Address.parseIp4("127.0.0.1", w.ports[0])});
    try w.waitFor(&w.peers[1].server.accepted, 1);
    try w.waitForState(.downloading);
    try testing.expect((try w.stats()).is_private);
    const before = w.peers[0].server.accepted;
    // The first connection is for the metadata, or already for the download if
    // the metadata came sooner.
    for (0..patience) |_| {
        if ((try w.stats()).peers_connected > 0 and w.peers[1].server.open() > 0) break;
        try w.tick();
    } else return error.TestTimedOut;
    for (0..10) |_| try w.tick();
    try testing.expectEqual(before, w.peers[0].server.accepted);
}

test "a failed announce is repeated soon, with its event" {
    const w = try World.create(.{});
    defer w.destroy();
    w.tracker.status = 503;
    try w.add();
    try w.waitFor(&w.tracker.announces, 1);
    for (0..10) |_| try w.tick();
    try testing.expectEqual(1, w.tracker.announces);
    const wait = (try w.stats()).reannounce_in;
    try testing.expect(wait > 20 and wait <= 30);

    w.tracker.status = 200;
    w.session().next_announce_time.store(1, .release);
    try w.waitFor(&w.tracker.announces, 2);
    try testing.expect(std.mem.indexOf(u8, w.tracker.request(), "event=started") != null);
    for (0..10) |_| try w.tick();
    try testing.expect((try w.stats()).reannounce_in > 1000);
}

test "a magnet link that exists already is refused and stays as it is" {
    const w = try World.create(.{});
    defer w.destroy();
    w.tracker.peers = w.ports[0..1];
    try w.add();
    try testing.expectError(error.TorrentAlreadyExists, w.add());
    try w.waitForState(.downloading);
    try testing.expectError(error.TorrentAlreadyExists, w.add());
    try w.expectMetadata();
}

test "a name from the user or the link survives the metadata" {
    for ([_]?[]const u8{ "mine", null }) |from_user| {
        const w = try World.create(.{});
        defer w.destroy();
        w.tracker.peers = w.ports[0..1];
        var link_buf: [256]u8 = undefined;
        var buf: [300]u8 = undefined;
        const link = try std.fmt.bufPrint(&buf, "{s}&dn=from+the+link", .{try w.link(&link_buf)});
        _ = try w.manager.addMagnet(link, w.path, if (from_user) |name| .{ .name = name } else .{});
        try w.waitForState(.downloading);
        try testing.expectEqualStrings(from_user orelse "from the link", (try w.stats()).name);
    }
}

test "metadata that cannot be used stops the magnet link with a reason" {
    const w = try World.create(.{ .name = "../../evil" });
    defer w.destroy();
    w.tracker.peers = w.ports[0..1];
    try w.add();
    for (0..patience) |_| {
        if ((try w.stats()).state == .@"error") break;
        try w.tick();
    } else return error.TestTimedOut;
    try testing.expect(std.mem.indexOf(u8, (try w.stats()).error_msg.?, "cannot be used") != null);
}

test "crafted metadata stops only its own magnet link" {
    const w = try World.create(.{});
    defer w.destroy();
    const levels = 200_000;
    const nested = try testing.allocator.alloc(u8, 2 * levels);
    defer testing.allocator.free(nested);
    @memset(nested[0..levels], 'l');
    @memset(nested[levels..], 'e');
    const deep = try std.fmt.allocPrint(testing.allocator, "d1:a{s}e", .{nested});
    defer testing.allocator.free(deep);

    const huge_file = "d6:lengthi9223372036854775807e4:pathl1:aee";
    const crafted = [_][]const u8{
        deep,
        "d6:lengthi4e4:name18446744073709551610:real12:piece lengthi4e6:pieces20:xxxxxxxxxxxxxxxxxxxxe",
        // The sum is 2^64 + 4: it fits the one piece if it wraps.
        "d5:filesl" ++ huge_file ++ huge_file ++ "d6:lengthi6e4:pathl1:bee" ++
            "e4:name4:real12:piece lengthi4e6:pieces20:xxxxxxxxxxxxxxxxxxxxe",
    };
    for (crafted, 0..) |info, i| {
        errdefer printReport("crafted metadata {d}\n", .{i});
        w.peers[1].info = info;
        var digest: [20]u8 = undefined;
        std.crypto.hash.Sha1.hash(info, &digest, .{});
        const hash = std.fmt.bytesToHex(digest, .lower);
        var buf: [64]u8 = undefined;
        _ = try w.manager.addMagnet(try std.fmt.bufPrint(&buf, "magnet:?xt=urn:btih:{s}", .{&hash}), w.path, .{});
        const peer = try net.Address.parseIp4("127.0.0.1", w.ports[1]);
        try testing.expectEqual(1, try w.manager.addManualPeers(&hash, &.{peer}));
        for (0..patience) |_| {
            if ((try w.manager.getStats(&hash)).state != .metadata_fetching) break;
            try w.tick();
        } else return error.TestTimedOut;
        const stats = try w.manager.getStats(&hash);
        try testing.expectEqual(State.@"error", stats.state);
        try testing.expect(std.mem.indexOf(u8, stats.error_msg.?, "cannot be used") != null);
    }

    // The daemon goes on with the others.
    w.tracker.peers = w.ports[0..1];
    try w.add();
    try w.waitForState(.downloading);
    try w.expectMetadata();
}

fn udpPortOf(el: *const EventLoop) !u16 {
    var address = try net.Address.parseIp4("0.0.0.0", 0);
    var len = address.getOsSockLen();
    try posix.getsockname(el.udp_fd, &address.any, &len);
    return address.getPort();
}

test "a peer that gave the metadata over uTP is dialed over uTP first for the download" {
    const allocator = testing.allocator;
    const w = try World.create(.{});
    defer w.destroy();
    w.el.port = 0;
    w.el.transport_disposition = .tcp_and_utp;
    try w.el.startUtpListener();

    // It has no TCP port.
    var seed = try EventLoop.initBare(allocator, 1);
    defer seed.deinit();
    seed.port = 0;
    seed.encryption_mode = .disabled;
    seed.startPeriodicSync();
    try seed.startUtpListener();
    const torrent = try std.fmt.allocPrint(allocator, "d8:announce8:http://t4:info{s}e", .{w.info});
    defer allocator.free(torrent);
    var content = try varuna.torrent.session.Session.load(allocator, torrent, "unused");
    defer content.deinit(allocator);
    _ = try seed.addTorrentContext(.{ .session = &content, .shared_fds = &.{}, .info_hash = content.metainfo.info_hash, .peer_id = @splat('s') });

    try w.add();
    const address = try net.Address.parseIp4("127.0.0.1", try udpPortOf(&seed));
    // This one answers over TCP, but not enough to give the metadata.
    const tcp_only = try net.Address.parseIp4("127.0.0.1", w.ports[0]);
    w.peers[0].stops_at = .handshake;
    _ = try w.manager.addManualPeers(&w.hash, &.{ address, tcp_only });
    // The secondary loop uses the harness's 5 ms interval, so give it more
    // iterations to keep the same elapsed-time budget.
    const utp_patience = patience * 10;
    for (0..utp_patience) |_| {
        if (w.session().torrent_id_in_shared != null) break;
        try w.tick();
        try seed.submitTimeout(5 * std.time.ns_per_ms);
        try seed.tick();
    } else return error.TestTimedOut;

    const candidates = w.el.getTorrentContext(w.session().torrent_id_in_shared.?).?.peer_candidates;
    try testing.expectEqual(2, candidates.count());
    for (candidates.entries.items) |entry| {
        const over: varuna.io.types.Transport = if (entry.address.eql(address)) .utp else .tcp;
        try testing.expectEqual(over, entry.transport);
        try testing.expectEqual(1, entry.attempts);
        for (w.el.peers) |*peer| {
            if (peer.state != .free and peer.address.eql(entry.address)) try testing.expectEqual(over, peer.transport);
        }
    }
    for (0..utp_patience) |_| {
        if ((try w.stats()).peers_connected > 0) break;
        try w.tick();
        try seed.submitTimeout(5 * std.time.ns_per_ms);
        try seed.tick();
    } else return error.TestTimedOut;
}

test "the diagnostics of a magnet link count the connections that do not exist yet" {
    const w = try World.create(.{});
    defer w.destroy();
    w.el.port = 0;
    w.el.transport_disposition = .utp_only;
    try w.el.startUtpListener();
    // It has a UDP socket, and never answers.
    var silent = try EventLoop.initBare(testing.allocator, 1);
    defer silent.deinit();
    silent.port = 0;
    try silent.startUtpListener();
    try w.add();
    try testing.expectEqual(0, (try w.manager.getConnDiagnostics(&w.hash)).peers_half_open);
    _ = try w.manager.addManualPeers(&w.hash, &.{try net.Address.parseIp4("127.0.0.1", try udpPortOf(&silent))});
    for (0..patience) |_| {
        if ((try w.manager.getConnDiagnostics(&w.hash)).peers_half_open > 0) break;
        try w.tick();
    } else return error.TestTimedOut;
    try testing.expectEqual(1, (try w.manager.getConnDiagnostics(&w.hash)).peers_half_open);
    try w.manager.pauseTorrent(&w.hash);
    try testing.expectEqual(0, (try w.manager.getConnDiagnostics(&w.hash)).peers_half_open);
}
