//! Replays WebAPI deltas as independent clients with different polling schedules.

const std = @import("std");
const printReport = @import("logging").report;
const varuna = @import("varuna");
const testing = std.testing;
const gpa = testing.allocator;
const SimIO = varuna.io.sim_io.SimIO;
const SessionManager = varuna.daemon.session_manager.SessionManagerOf(SimIO);
const EventLoop = varuna.io.event_loop.EventLoopOf(SimIO);
const ApiHandler = varuna.rpc.handlers.ApiHandlerOf(SimIO);
const Response = varuna.rpc.server.Response;
const BodyStream = varuna.rpc.body_stream.BodyStream;
const SyncState = varuna.rpc.sync.SyncState;
const Object = std.json.ObjectMap;
const Value = std.json.Value;
const Hash = [40]u8;

const shared = "https://tracker.invalid/shared";
const before_edit = "https://tracker.invalid/before";
const after_edit = "https://tracker.invalid/after";

const Delta = struct {
    const Map = std.json.ArrayHashMap(Value);

    rid: u64,
    full_update: bool,
    torrents: Map = .{},
    torrents_removed: []const []const u8 = &.{},
    trackers: Map = .{},
    trackers_removed: []const []const u8 = &.{},
    categories: Map = .{},
    categories_removed: []const []const u8 = &.{},
    tags: []const []const u8 = &.{},
    tags_removed: []const []const u8 = &.{},
    server_state: Map,

    fn parse(a: std.mem.Allocator, body: []const u8) !Delta {
        return std.json.parseFromSliceLeaky(Delta, a, body, .{ .ignore_unknown_fields = true });
    }
};

const Client = struct {
    rid: u64 = 0,
    torrents: Object = .empty,
    trackers: Object = .empty,
    categories: Object = .empty,
    tags: Object = .empty,
    server_state: Object = .empty,

    fn apply(self: *Client, a: std.mem.Allocator, delta: Delta) !void {
        if (delta.full_update) self.* = .{};
        for (delta.torrents.map.keys(), delta.torrents.map.values()) |hash, row| {
            const existing = try self.torrents.getOrPut(a, hash);
            if (!existing.found_existing) existing.value_ptr.* = .{ .object = .empty };
            try merge(a, &existing.value_ptr.object, row.object);
        }
        for (delta.torrents_removed) |hash| _ = self.torrents.swapRemove(hash);
        try merge(a, &self.trackers, delta.trackers.map);
        for (delta.trackers_removed) |url| _ = self.trackers.swapRemove(url);
        try merge(a, &self.categories, delta.categories.map);
        for (delta.categories_removed) |name| _ = self.categories.swapRemove(name);
        for (delta.tags) |tag| try self.tags.put(a, tag, .null);
        for (delta.tags_removed) |tag| _ = self.tags.swapRemove(tag);
        try merge(a, &self.server_state, delta.server_state.map);
        self.rid = delta.rid;
    }

    fn merge(a: std.mem.Allocator, dest: *Object, source: Object) !void {
        for (source.keys(), source.values()) |key, value| try dest.put(a, key, value);
    }

    fn expect_same(self: *const Client, other: *const Client) !void {
        inline for (.{ "torrents", "trackers", "categories", "tags", "server_state" }) |section| {
            errdefer printReport("section {s}, client rid {d}\n", .{ section, self.rid });
            try expect_object(@field(other, section), @field(self, section));
        }
    }

    fn field(self: *const Client, hash: *const Hash, key: []const u8) !Value {
        const torrent = self.torrents.get(hash) orelse return error.MissingTorrent;
        return torrent.object.get(key) orelse error.MissingField;
    }

    fn expect_tracker(self: *const Client, url: []const u8, hashes: []const Hash) !void {
        const users = self.trackers.get(url) orelse return error.MissingTracker;
        try testing.expectEqual(hashes.len, users.array.items.len);
        for (hashes) |*hash| try expect_member(users.array.items, hash);
    }
};

fn expect_member(values: []const Value, member: []const u8) !void {
    for (values) |value| {
        if (std.mem.eql(u8, member, value.string)) return;
    }
    printReport("missing member {s}\n", .{member});
    return error.MissingMember;
}

fn expect_object(expected: Object, actual: Object) !void {
    try testing.expectEqual(expected.count(), actual.count());
    for (expected.keys(), expected.values()) |key, value| {
        errdefer printReport("key {s}\n", .{key});
        const observed = actual.get(key) orelse return error.MissingKey;
        // These counters can advance with the wall clock or free disk space.
        const volatile_fields = .{
            "time_active", "seeding_time", "reannounce", "reannounce_in", "popularity", "free_space_on_disk",
        };
        var ignore = false;
        inline for (volatile_fields) |name| ignore = ignore or std.mem.eql(u8, key, name);
        if (ignore) continue;
        try testing.expectEqual(std.meta.activeTag(value), std.meta.activeTag(observed));
        switch (value) {
            .object => |obj| try expect_object(obj, observed.object),
            .array => |arr| {
                try testing.expectEqual(arr.items.len, observed.array.items.len);
                for (arr.items) |item| try expect_member(observed.array.items, item.string);
            },
            else => try testing.expectEqualDeep(value, observed),
        }
    }
}

const Pending = struct {
    response: Response,

    fn deinit(self: *Pending) void {
        if (self.response.stream) |stream| stream.deinit();
        if (self.response.owned_body) |body| gpa.free(body);
        self.response = .{};
    }

    fn read(self: *Pending, a: std.mem.Allocator) !Delta {
        defer self.deinit();
        const body = if (self.response.stream) |stream| try stream.readAll(a) else try a.dupe(u8, self.response.body);
        return Delta.parse(a, body);
    }
};

const World = struct {
    el: EventLoop,
    manager: SessionManager,
    api: ApiHandler,
    sid: [32]u8,

    fn init(self: *World) !void {
        self.el = try EventLoop.initBareWithIO(gpa, try SimIO.init(gpa, .{ .socket_capacity = 8 }), 0);
        self.el.random = .simRandom(114);
        self.el.clock = .simAtSecs(10_000);
        self.manager = SessionManager.init(gpa);
        self.manager.shared_event_loop = &self.el;
        self.manager.default_save_path = "/";
        self.manager.disable_trackers = true;
        self.api = .{
            .session_manager = &self.manager,
            .sync_state = SyncState.init(gpa),
            .peer_sync_state = .{ .allocator = gpa },
        };
        self.sid = self.api.session_store.createSession(&self.el.random);
    }

    fn deinit(self: *World) void {
        self.api.sync_state.deinit();
        self.api.peer_sync_state.deinit();
        self.manager.deinit();
        self.el.deinit();
    }

    fn request(self: *World, method: []const u8, path: []const u8, body: []const u8) !Pending {
        var pending: Pending = .{ .response = self.api.handle(gpa, .{
            .method = method,
            .path = path,
            .body = body,
            .cookie_sid = &self.sid,
        }) };
        errdefer pending.deinit();
        try testing.expectEqual(200, pending.response.status);
        return pending;
    }

    fn post(self: *World, path: []const u8, body: []const u8) !void {
        var pending = try self.request("POST", path, body);
        defer pending.deinit();
    }

    fn start(self: *World, rid: u64) !Pending {
        var buf: [96]u8 = undefined;
        const path = try std.fmt.bufPrint(&buf, "/api/v2/sync/maindata?rid={d}", .{rid});
        return self.request("GET", path, "");
    }

    fn poll(self: *World, a: std.mem.Allocator, client: *Client) !Delta {
        var pending = try self.start(client.rid);
        const delta = try pending.read(a);
        try client.apply(a, delta);
        return delta;
    }

    fn expect_current(self: *World, a: std.mem.Allocator, clients: []const *const Client) !void {
        var sync = SyncState.init(gpa);
        defer sync.deinit();
        const delta = try Delta.parse(a, try sync.computeDelta(&self.manager, a, 0));
        try testing.expect(delta.full_update);
        var fresh: Client = .{};
        try fresh.apply(a, delta);
        for (clients) |client| try client.expect_same(&fresh);
    }

    fn magnet(self: *World, id: usize) !Hash {
        var buf: [160]u8 = undefined;
        const link = try std.fmt.bufPrint(&buf, "magnet:?xt=urn:btih:{x:0>40}&dn=magnet-{d}", .{ id, id });
        const session = try self.manager.addMagnet(link, "/source", .{ .stopped = true });
        return session.info_hash_hex;
    }

    fn torrent(self: *World, id: usize) !Hash {
        var name_buf: [24]u8 = undefined;
        const name = try std.fmt.bufPrint(&name_buf, "file-{d}", .{id});
        var buf: [144]u8 = undefined;
        const meta = try std.fmt.bufPrint(
            &buf,
            "d4:infod6:lengthi1024e4:name{d}:{s}12:piece lengthi1024e6:pieces20:abcdefghijklmnopqrstee",
            .{ name.len, name },
        );
        const session = try self.manager.addTorrent(meta, "/source", .{ .stopped = true });
        return session.info_hash_hex;
    }
};

test "maindata clients replay tracker memberships and torrent changes after lost replies" {
    var a_state = std.heap.ArenaAllocator.init(gpa);
    defer a_state.deinit();
    const a = a_state.allocator();
    var w: World = undefined;
    try w.init();
    defer w.deinit();

    const meta = "d4:infod5:filesld6:lengthi1024e4:pathl1:aeed6:lengthi1024e4:pathl1:beee" ++
        "4:name5:files12:piece lengthi1024e6:pieces40:abcdefghijklmnopqrstuvwxyzabcdefghijklmn" ++ "ee";
    const session = try w.manager.addTorrent(meta, "/source", .{ .stopped = true });
    const files = session.info_hash_hex;
    var pieces = try varuna.bitfield.Bitfield.init(gpa, 2);
    try pieces.set(0);
    try session.setFinishedPieces(pieces);
    const magnet = try w.magnet(1);
    try w.manager.addTrackers(&files, &.{ shared, before_edit });
    try w.manager.addTrackers(&magnet, &.{shared});

    var fast: Client = .{};
    var slow: Client = .{};
    var late: Client = .{};
    try testing.expect((try w.poll(a, &fast)).full_update);
    try testing.expect((try w.poll(a, &slow)).full_update);
    try fast.expect_tracker(shared, &.{ files, magnet });
    try fast.expect_tracker(before_edit, &.{files});
    try testing.expectEqual(2048, (try fast.field(&files, "size")).integer);

    // The primary tracker and tracker count stay the same during this edit.
    try w.manager.editTracker(&files, before_edit, after_edit);
    _ = try w.poll(a, &fast);
    try fast.expect_tracker(after_edit, &.{files});
    try testing.expect(!fast.trackers.contains(before_edit));
    try w.expect_current(a, &.{&fast});

    try w.manager.removeTrackers(&magnet, &.{shared});
    try w.manager.applyTorrentAddCategory(&files, "files");
    try w.manager.addTorrentTags(&files, "keep,discard");
    try w.manager.setFilePriority(&files, &.{1}, 0);
    // The server finishes the update, but the client never receives it.
    var lost = try w.start(fast.rid);
    _ = try lost.read(a);

    try w.manager.setLocation(&magnet, "/moved");
    try w.manager.removeTorrent(&magnet);
    _ = try w.poll(a, &fast);
    try testing.expect(!fast.torrents.contains(&magnet));
    try fast.expect_tracker(shared, &.{files});
    try testing.expectEqual(1024, (try fast.field(&files, "size")).integer);
    // Pieces found on disk are not bytes transferred in this daemon run.
    try testing.expectEqual(0, fast.server_state.get("dl_info_data").?.integer);
    try testing.expectEqual(0, fast.server_state.get("alltime_dl").?.integer);
    try w.expect_current(a, &.{&fast});

    try testing.expectEqual(magnet, try w.magnet(1));
    try w.manager.setLocation(&magnet, "/moved");
    try w.manager.resumeTorrent(&magnet);
    try w.manager.addTrackers(&magnet, &.{shared});
    try w.post("/api/v2/torrents/editCategory", "category=files&savePath=%2Fdownloads");
    try w.post("/api/v2/torrents/deleteTags", "tags=discard");
    const old = try w.poll(a, &slow);
    try testing.expect(!old.full_update);
    try testing.expect((try w.poll(a, &late)).full_update);
    _ = try w.poll(a, &fast);
    try fast.expect_tracker(shared, &.{ files, magnet });
    try testing.expectEqualStrings("/moved", (try fast.field(&magnet, "save_path")).string);
    try testing.expectEqualStrings("metaDL", (try fast.field(&magnet, "state")).string);
    try testing.expectEqualStrings("keep", (try fast.field(&files, "tags")).string);
    try testing.expectEqualStrings("/downloads", fast.categories.get("files").?.object.get("savePath").?.string);
    try w.expect_current(a, &.{ &fast, &slow, &late });

    try w.manager.pauseTorrent(&magnet);
    try w.manager.removeTrackers(&magnet, &.{shared});
    try w.manager.removeTrackers(&files, &.{shared});
    try w.manager.setFilePriority(&files, &.{1}, 1);
    try w.post("/api/v2/torrents/removeCategories", "categories=files");
    try w.post("/api/v2/torrents/deleteTags", "tags=keep");
    for ([_]*Client{ &fast, &slow, &late }) |client| {
        _ = try w.poll(a, client);
        try testing.expect(!client.trackers.contains(shared));
        try testing.expectEqual(0, client.categories.count());
        try testing.expectEqual(0, client.tags.count());
    }
    try w.expect_current(a, &.{ &fast, &slow, &late });

    // A piece completion changes the cached row without inventing transferred bytes.
    try testing.expect(session.piece_tracker.?.completePiece(1, 1024));
    _ = try w.poll(a, &fast);
    try testing.expectEqual(2, (try fast.field(&files, "pieces_have")).integer);
    try testing.expectEqual(0, fast.server_state.get("dl_info_data").?.integer);
    try testing.expectEqual(0, fast.server_state.get("alltime_dl").?.integer);
    try w.expect_current(a, &.{&fast});

    const idle = try w.poll(a, &fast);
    try testing.expect(!idle.full_update);
    try testing.expectEqual(0, idle.torrents.map.count());
    try testing.expectEqual(0, idle.torrents_removed.len);
    try testing.expectEqual(0, idle.trackers.map.count());
    try testing.expectEqual(0, idle.trackers_removed.len);
    slow.rid = 1 << 60;
    try testing.expect((try w.poll(a, &slow)).full_update);
    try slow.expect_same(&fast);

    // A client that still has these tags needs a full update once their
    // removal records have been dropped.
    var labels: [16 * 1024]u8 = undefined;
    var form = std.Io.Writer.fixed(&labels);
    try form.writeAll("tags=");
    for (0..1001) |i| try form.print("retired-{d},", .{i});
    try w.post("/api/v2/torrents/createTags", form.buffered());
    _ = try w.poll(a, &slow);
    try testing.expectEqual(1001, slow.tags.count());
    try w.post("/api/v2/torrents/deleteTags", form.buffered());
    _ = try w.poll(a, &fast);
    try testing.expect((try w.poll(a, &slow)).full_update);
    try slow.expect_same(&fast);
}

test "maindata clients catch up after overlapping multipart replies and a disconnect" {
    var a_state = std.heap.ArenaAllocator.init(gpa);
    defer a_state.deinit();
    const a = a_state.allocator();
    var w: World = undefined;
    try w.init();
    defer w.deinit();

    var hashes: [BodyStream.part_torrents + 8]Hash = undefined;
    for (&hashes, 100..) |*hash, i| hash.* = try w.torrent(i);
    var earlier: Client = .{};
    var later: Client = .{};
    var disconnected: Client = .{};
    _ = try w.poll(a, &earlier);
    _ = try w.poll(a, &later);
    _ = try w.poll(a, &disconnected);

    for (&hashes) |*hash| try w.manager.renameTorrent(hash, "first edit");
    var first = try w.start(earlier.rid);
    defer first.deinit();
    const stream = first.response.stream orelse return error.ExpectedMultipartReply;
    const begun = scan: while (!stream.done) {
        const sent = stream.out.written();
        for (&hashes, 100..) |*hash, id| {
            if (std.mem.indexOf(u8, sent, hash) != null) break :scan id;
        }
        try stream.next();
    } else return error.MissingTorrentInFirstPart;
    const changed = hashes[begun - 100];

    // Replace a torrent whose old row has already been generated, and add
    // another that did not exist when the reply began.
    try w.manager.removeTorrent(&changed);
    try testing.expectEqual(changed, try w.torrent(begun));
    try w.manager.renameTorrent(&changed, "replacement");
    const added = try w.magnet(10_000);
    try w.manager.addTrackers(&changed, &.{shared});
    try w.manager.addTrackers(&added, &.{shared});

    var aborted = try w.start(disconnected.rid);
    defer aborted.deinit();
    if (aborted.response.stream == null) return error.ExpectedMultipartReply;
    aborted.deinit();

    var second = try w.start(later.rid);
    defer second.deinit();
    const second_stream = second.response.stream orelse return error.ExpectedMultipartReply;
    const first_rows = stream.out.written();
    const passed = scan: while (!second_stream.done) {
        const second_rows = second_stream.out.written();
        for (&hashes) |*hash| {
            if (std.mem.indexOf(u8, second_rows, hash) != null and
                std.mem.indexOf(u8, first_rows, hash) == null) break :scan hash;
        }
        try second_stream.next();
    } else return error.MissingTorrentInSecondReply;

    // The first reply will record this edit while the second reply is still
    // open. The second client already has the old row in its response.
    try w.manager.renameTorrent(passed, "changed between parts");
    try w.manager.editTracker(&changed, shared, after_edit);
    try w.manager.setLocation(&added, "/after-serialization");
    try earlier.apply(a, try first.read(a));
    try later.apply(a, try second.read(a));

    for ([_]*Client{ &earlier, &later, &disconnected }) |client| {
        try testing.expect(!(try w.poll(a, client)).full_update);
    }
    try w.expect_current(a, &.{ &earlier, &later, &disconnected });
    try earlier.expect_tracker(shared, &.{added});
    try earlier.expect_tracker(after_edit, &.{changed});
    try testing.expectEqualStrings("replacement", (try earlier.field(&changed, "name")).string);
    try testing.expectEqualStrings("/after-serialization", (try earlier.field(&added, "save_path")).string);
}
