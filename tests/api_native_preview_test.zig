//! Native runtime health and read-only preview endpoint tests.
const std = @import("std");
const varuna = @import("varuna");
const handlers_mod = varuna.rpc.handlers;
const server_mod = varuna.rpc.server;
const SessionManager = varuna.daemon.session_manager.SessionManagerOf(varuna.io.sim_io.SimIO);
const TorrentSession = varuna.daemon.torrent_session.TorrentSessionOf(varuna.io.sim_io.SimIO);
const EventLoop = varuna.io.event_loop.EventLoopOf(varuna.io.sim_io.SimIO);
const SimIO = varuna.io.sim_io.SimIO;

const TestCtx = struct {
    allocator: std.mem.Allocator,
    el: *EventLoop,
    sm: *SessionManager,
    handler: handlers_mod.ApiHandlerOf(SimIO),
    sid: [32]u8,

    fn init() !TestCtx {
        const a = std.testing.allocator;
        const el = try a.create(EventLoop);
        errdefer a.destroy(el);
        el.* = try EventLoop.initBareWithIO(a, try SimIO.init(a, .{}), 0);
        errdefer el.deinit();
        const sm = try a.create(SessionManager);
        errdefer a.destroy(sm);
        sm.* = SessionManager.init(a);
        errdefer sm.deinit();
        sm.shared_event_loop = el;
        sm.default_save_path = "/data";
        var handler: handlers_mod.ApiHandlerOf(SimIO) = .{
            .session_manager = sm,
            .sync_state = .{ .allocator = a },
            .peer_sync_state = .{ .allocator = a },
        };
        const sid = handler.session_store.createSession(&el.random);
        return .{ .allocator = a, .el = el, .sm = sm, .handler = handler, .sid = sid };
    }

    fn deinit(self: *TestCtx) void {
        self.handler.sync_state.deinit();
        self.handler.peer_sync_state.deinit();
        self.sm.deinit();
        self.allocator.destroy(self.sm);
        self.el.deinit();
        self.allocator.destroy(self.el);
    }

    fn handle(self: *TestCtx, method: []const u8, path: []const u8, body: []const u8) server_mod.Response {
        return self.handler.handle(self.allocator, .{
            .method = method,
            .path = path,
            .body = body,
            .cookie_sid = &self.sid,
        });
    }

    fn insertTorrent(self: *TestCtx, root_name: []const u8, files: []const TestFile, save_path: []const u8, pieces_byte: u8) ![40]u8 {
        const a = self.allocator;
        const bytes = try buildMetainfo(a, root_name, files, pieces_byte);
        defer a.free(bytes);
        const session = try a.create(TorrentSession);
        errdefer a.destroy(session);
        session.* = try TorrentSession.create(a, &self.el.random, bytes, save_path, null);
        errdefer session.deinit();
        try session.loadMetainfo();
        const hash = session.info_hash_hex;
        try self.sm.sessions.put(&session.info_hash_hex, session);
        return hash;
    }

    fn renameDisplay(self: *TestCtx, hash: [40]u8, name: []const u8) !void {
        const session = self.sm.sessions.get(&hash).?;
        const copy = try self.allocator.dupe(u8, name);
        self.allocator.free(session.name);
        session.name = copy;
    }
};

const TestFile = struct {
    path: []const u8,
    size: u64,
};

fn buildMetainfo(a: std.mem.Allocator, root_name: []const u8, files: []const TestFile, pieces_byte: u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    var total: u64 = 0;
    for (files) |file| total += file.size;
    const piece_length: u64 = 65536;
    const piece_count: usize = @intCast((total + piece_length - 1) / piece_length);
    try out.appendSlice(a, "d4:infod5:filesl");
    for (files) |file| {
        try out.print(a, "d6:lengthi{d}e4:pathl", .{file.size});
        var components = std.mem.splitScalar(u8, file.path, '/');
        while (components.next()) |component| {
            try out.print(a, "{d}:{s}", .{ component.len, component });
        }
        try out.appendSlice(a, "ee");
    }
    try out.appendSlice(a, "e");
    try out.print(a, "4:name{d}:{s}12:piece lengthi{d}e6:pieces{d}:", .{ root_name.len, root_name, piece_length, piece_count * 20 });
    for (0..piece_count) |_| try out.appendNTimes(a, pieces_byte, 20);
    try out.appendSlice(a, "ee");
    return out.toOwnedSlice(a);
}

fn freeBody(resp: server_mod.Response) void {
    if (resp.owned_body) |body| std.testing.allocator.free(body);
}

const Warning = struct {
    code: []const u8,
    severity: []const u8,
    message: []const u8,
    action: []const u8,
};
const WarningsBody = struct {
    dns: struct {
        backend: []const u8,
        binding_enforced: bool,
        bind_device: []const u8,
        bind_address: []const u8,
    },
    file_pool: struct {
        open: usize,
        limit: usize,
        waiting: usize,
    },
    warnings: []const Warning,
};

fn warningsOf(ctx: *TestCtx) !struct { parsed: std.json.Parsed(WarningsBody), body: []u8 } {
    const response = ctx.handle("GET", "/api/v2/varuna/warnings", "");
    if (response.status != 200) return error.UnexpectedStatus;
    const body = response.owned_body orelse try ctx.allocator.dupe(u8, response.body);
    errdefer ctx.allocator.free(body);
    const parsed = try std.json.parseFromSlice(WarningsBody, ctx.allocator, body, .{});
    return .{ .parsed = parsed, .body = body };
}

fn expectWarning(ctx: *TestCtx, code: []const u8) !void {
    const result = try warningsOf(ctx);
    defer {
        result.parsed.deinit();
        ctx.allocator.free(result.body);
    }
    for (result.parsed.value.warnings) |warning| {
        if (std.mem.eql(u8, warning.code, code)) return;
    }
    return error.WarningNotFound;
}

fn hasWarning(ctx: *TestCtx, code: []const u8) !bool {
    const result = try warningsOf(ctx);
    defer {
        result.parsed.deinit();
        ctx.allocator.free(result.body);
    }
    for (result.parsed.value.warnings) |warning| {
        if (std.mem.eql(u8, warning.code, code)) return true;
    }
    return false;
}

// ── Runtime warnings ─────────────────────────────────────────

test "AutoTMM freezes shared source and destination conflicts with a clearable warning" {
    for ([_][]const u8{ "/data", "/other" }) |occupied| {
        var ctx = try TestCtx.init();
        defer ctx.deinit();
        const files = &[_]TestFile{.{ .path = "episode", .size = 15 }};
        const hash = try ctx.insertTorrent("tv", files, "/data", 1);
        const peer = try ctx.insertTorrent("tv", files, occupied, 2);
        const session = ctx.sm.sessions.get(&hash).?;
        session.files_created = true;
        session.auto_tmm = true;
        try ctx.sm.category_store.create("Shows", .{ .save_path = "/other" });
        try ctx.sm.setTorrentCategory(&hash, "Shows");
        ctx.sm.tickMoveJobs();
        try std.testing.expect(!session.auto_tmm);
        try std.testing.expectEqualStrings("/data", session.save_path);
        try expectWarning(&ctx, "autotmm_placement_frozen");
        const query = try std.fmt.allocPrint(ctx.allocator, "/api/v2/torrents/info?hashes={s}", .{hash});
        defer ctx.allocator.free(query);
        const response = ctx.handle("GET", query, "");
        defer freeBody(response);
        try std.testing.expect(std.mem.indexOf(u8, response.body, "\"auto_tmm\":false") != null);
        try std.testing.expect(std.mem.indexOf(u8, response.body, "\"content_path\":\"/data/tv") != null);
        const body = try std.fmt.allocPrint(ctx.allocator, "hashes={s}&enable=true", .{hash});
        defer ctx.allocator.free(body);
        const denied = ctx.handle("POST", "/api/v2/torrents/setAutoManagement", body);
        defer freeBody(denied);
        try std.testing.expectEqual(409, denied.status);
        try ctx.sm.removeTorrent(&peer);
        try ctx.sm.setAutoManagement(&hash, true);
        try std.testing.expect(!try hasWarning(&ctx, "autotmm_placement_frozen"));
    }
}

test "AutoTMM bulk parent edits coalesce with at most two active moves" {
    var ctx = try TestCtx.init();
    defer ctx.deinit();
    try ctx.sm.category_store.create("TV", .{});
    try ctx.sm.category_store.create("TV/HD", .{});
    ctx.sm.category_changed_tmm_enabled = true;
    for (0..24) |i| {
        var buf: [16]u8 = undefined;
        const name = try std.fmt.bufPrint(&buf, "show{d}", .{i});
        const hash = try ctx.insertTorrent(name, &.{.{ .path = "episode", .size = 15 }}, "/data/TV/HD", 1);
        const session = ctx.sm.sessions.get(&hash).?;
        try ctx.sm.setTorrentCategory(&hash, "TV/HD");
        session.files_created = true;
        session.auto_tmm = true;
    }
    try ctx.sm.changeCategoryLocked("TV", .{ .save_path = "/one" }, .edit);
    try ctx.sm.changeCategoryLocked("TV", .{ .save_path = "/two" }, .edit);
    try std.testing.expectEqual(24, ctx.sm.placement_count);
    ctx.sm.tickMoveJobs();
    try std.testing.expectEqual(2, ctx.sm.torrent_move_jobs.count());
    try std.testing.expectEqual(22, ctx.sm.placement_count);
    var jobs = ctx.sm.move_jobs.valueIterator();
    while (jobs.next()) |job| try std.testing.expectEqualStrings("/two/HD", job.*.dst_root);
}

test "AutoTMM switches control reassignment, removal and changes to inherited defaults" {
    var ctx = try TestCtx.init();
    defer ctx.deinit();
    const hash = try ctx.insertTorrent("tv", &.{.{ .path = "episode", .size = 15 }}, "/data", 1);
    const session = ctx.sm.sessions.get(&hash).?;
    try ctx.sm.changeCategoryLocked("TV", .{ .save_path = "/series" }, .create);
    try ctx.sm.setAutoManagement(&hash, true);
    ctx.sm.torrent_changed_tmm_enabled = false;
    try ctx.sm.setTorrentCategory(&hash, "TV");
    ctx.sm.tickMoveJobs();
    try std.testing.expect(!session.auto_tmm);
    try std.testing.expectEqualStrings("/data", session.save_path);
    try ctx.sm.setAutoManagement(&hash, true);
    ctx.sm.tickMoveJobs();
    try std.testing.expectEqualStrings("/series", session.save_path);
    const changed = ctx.handle("POST", "/api/v2/app/setPreferences", "json={\"save_path\":\"/other\"}");
    defer freeBody(changed);
    try std.testing.expectEqual(200, changed.status);
    try std.testing.expect(session.auto_tmm);
    ctx.sm.category_changed_tmm_enabled = true;
    try ctx.sm.changeCategoryLocked("TV", .{}, .remove);
    ctx.sm.tickMoveJobs();
    try std.testing.expect(session.auto_tmm and session.category == null);
    try std.testing.expectEqualStrings("/other", session.save_path);
    const follow = ctx.handle("POST", "/api/v2/app/setPreferences", "json={\"save_path\":\"/new\",\"save_path_changed_tmm_enabled\":true}");
    defer freeBody(follow);
    try std.testing.expectEqual(200, follow.status);
    ctx.sm.tickMoveJobs();
    try std.testing.expect(session.auto_tmm);
    try std.testing.expectEqualStrings("/new", session.save_path);
    try ctx.sm.setLocation(&hash, "/new");
    try std.testing.expect(!session.auto_tmm);
}

test "AutoTMM add uses the category before storage and validates derived paths" {
    var ctx = try TestCtx.init();
    defer ctx.deinit();
    ctx.sm.auto_tmm_enabled = true;
    ctx.sm.roots = .{ .entries = &.{.{ .path = "/data", .fd = 1 }} };
    const outside = ctx.handle("POST", "/api/v2/torrents/createCategory", "category=TV&savePath=/outside");
    defer freeBody(outside);
    try std.testing.expectEqual(403, outside.status);
    try std.testing.expect(ctx.sm.category_store.get("TV") == null);
    const result = ctx.handle("POST", "/api/v2/torrents/add", "category=TV&stopped=true&useDownloadPath=false&urls=magnet:?xt=urn:btih:0123456789012345678901234567890123456789");
    defer freeBody(result);
    try std.testing.expectEqual(200, result.status);
    const session = ctx.sm.sessions.get("0123456789012345678901234567890123456789").?;
    try std.testing.expect(session.auto_tmm);
    try std.testing.expectEqualStrings("/data/TV", session.save_path);
    ctx.sm.roots = .{};
    const update = ctx.handle("POST", "/api/v2/app/setPreferences", "json={\"save_path\":\"/data/moved\"}");
    defer freeBody(update);
    try std.testing.expectEqual(200, update.status);
    try std.testing.expect(!session.auto_tmm);
    try std.testing.expectEqualStrings("/data/TV", session.save_path);
}

test "runtime warnings are healthy by default, authenticated and read-only" {
    var ctx = try TestCtx.init();
    defer ctx.deinit();
    ctx.handler.api_password = "private-passkey";

    const denied = ctx.handler.handle(ctx.allocator, .{ .method = "GET", .path = "/api/v2/varuna/warnings" });
    try std.testing.expectEqual(@as(u16, 403), denied.status);
    const wrong = ctx.handle("POST", "/api/v2/varuna/warnings", "");
    defer freeBody(wrong);
    try std.testing.expectEqual(@as(u16, 405), wrong.status);

    const result = try warningsOf(&ctx);
    defer {
        result.parsed.deinit();
        ctx.allocator.free(result.body);
    }
    const snapshot = result.parsed.value;
    try std.testing.expect(snapshot.warnings.len == 0);
    try std.testing.expect(snapshot.dns.backend.len > 0);
    try std.testing.expect(snapshot.dns.binding_enforced);
    try std.testing.expectEqualStrings("", snapshot.dns.bind_device);
    try std.testing.expectEqualStrings("", snapshot.dns.bind_address);
    try std.testing.expectEqual(@as(usize, 0), snapshot.file_pool.limit);
    try std.testing.expect(std.mem.indexOf(u8, result.body, "private-passkey") == null);
}

test "runtime warnings report a broken network binding and clear it at once" {
    var ctx = try TestCtx.init();
    defer ctx.deinit();
    ctx.el.source = try varuna.io.bound_socket.Source.init("wg0", null);
    ctx.el.source.trouble = error.BindDeviceUnavailable;

    const result = try warningsOf(&ctx);
    defer {
        result.parsed.deinit();
        ctx.allocator.free(result.body);
    }
    const snapshot = result.parsed.value;
    try std.testing.expectEqualStrings("wg0", snapshot.dns.bind_device);
    var found = false;
    for (snapshot.warnings) |warning| {
        if (!std.mem.eql(u8, warning.code, "network_binding_unavailable")) continue;
        found = true;
        try std.testing.expectEqualStrings("critical", warning.severity);
        try std.testing.expect(warning.message.len > 0);
        try std.testing.expect(warning.action.len > 0);
    }
    try std.testing.expect(found);

    ctx.el.source.trouble = null;
    try std.testing.expect(!try hasWarning(&ctx, "network_binding_unavailable"));
}

test "runtime warnings count error torrents without leaking their messages" {
    var ctx = try TestCtx.init();
    defer ctx.deinit();
    const a = ctx.allocator;
    const session = try a.create(TorrentSession);
    session.* = try TorrentSession.createFromMagnet(
        a,
        &ctx.el.random,
        "magnet:?xt=urn:btih:0123456789012345678901234567890123456789&tr=https%3A%2F%2Ftracker.example%2Fannounce%3Fpasskey%3Dsecret-pass",
        "/data",
        null,
    );
    try ctx.sm.sessions.put(&session.info_hash_hex, session);
    session.setError("failed https://tracker.example/announce?passkey=secret-pass", .{});
    ctx.handler.api_password = "secret-pass";

    const result = try warningsOf(&ctx);
    defer {
        result.parsed.deinit();
        ctx.allocator.free(result.body);
    }
    var found = false;
    for (result.parsed.value.warnings) |warning| {
        if (std.mem.eql(u8, warning.code, "torrents_in_error")) {
            found = true;
            try std.testing.expect(std.mem.indexOf(u8, warning.message, "1 torrent") != null);
        }
    }
    try std.testing.expect(found);
    try std.testing.expect(std.mem.indexOf(u8, result.body, "secret-pass") == null);
    try std.testing.expect(std.mem.indexOf(u8, result.body, "tracker.example") == null);

    session.clearError();
    try std.testing.expect(!try hasWarning(&ctx, "torrents_in_error"));
}

test "runtime warnings report failed log outputs" {
    const a = std.testing.allocator;
    var ctx = try TestCtx.init();
    defer ctx.deinit();
    var output = try varuna.io.LogOutput.init(a, .logfmt, true, false, .off);
    defer output.deinit(a);
    ctx.el.log_output = &output;
    defer ctx.el.log_output = null;
    try ctx.el.io.setFileBytes(2, "");
    try ctx.el.io.setFdFault(2, .{ .write = error.BrokenPipe });
    const sink = output.sink();
    sink.send(sink.context, .warn, .{ .line = "msg=private\n" });
    output.pump(&ctx.el.io, ctx.el.clock);
    try ctx.el.io.tick(1);
    output.pump(&ctx.el.io, ctx.el.clock);
    try std.testing.expect(output.failed);
    try expectWarning(&ctx, "log_outputs_failed");
}

// ── Delete preview ───────────────────────────────────────────

test "delete preview distinguishes shared cross-seed files from exclusive files" {
    var ctx = try TestCtx.init();
    defer ctx.deinit();
    const a = ctx.allocator;
    const shared = try ctx.insertTorrent("pack", &.{
        .{ .path = "shared.mkv", .size = 1000 },
        .{ .path = "sub.srt", .size = 10 },
    }, "/data", 'a');
    const other = try ctx.insertTorrent("pack", &.{.{ .path = "shared.mkv", .size = 1000 }}, "/data", 'b');
    try ctx.renameDisplay(other, "Other seed");

    var body_buf: [256]u8 = undefined;
    const body = try std.fmt.bufPrint(&body_buf, "hashes={s}", .{shared});
    const response = ctx.handle("POST", "/api/v2/varuna/torrents/delete/preview", body);
    defer freeBody(response);
    try std.testing.expectEqual(@as(u16, 200), response.status);

    const Preview = struct {
        selected_count: usize,
        blocked: []const struct { hash: []const u8, name: []const u8, reason: []const u8 },
        will_delete: []const struct { path: []const u8, size: u64, torrent_hash: []const u8, torrent_name: []const u8 },
        will_delete_count: usize,
        will_delete_bytes: u64,
        will_keep: []const struct {
            path: []const u8,
            size: u64,
            reason: []const u8,
            other_owners: []const struct { hash: []const u8, name: []const u8 },
        },
        will_keep_count: usize,
        will_keep_bytes: u64,
    };
    const parsed = try std.json.parseFromSlice(Preview, a, response.body, .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    const preview = parsed.value;
    try std.testing.expectEqual(@as(usize, 1), preview.selected_count);
    try std.testing.expectEqual(@as(usize, 0), preview.blocked.len);
    try std.testing.expectEqual(@as(usize, 1), preview.will_delete_count);
    try std.testing.expectEqual(@as(u64, 10), preview.will_delete_bytes);
    try std.testing.expectEqualStrings("/data/pack/sub.srt", preview.will_delete[0].path);
    try std.testing.expectEqualStrings(shared[0..], preview.will_delete[0].torrent_hash);
    try std.testing.expectEqual(@as(usize, 1), preview.will_keep_count);
    try std.testing.expectEqual(@as(u64, 1000), preview.will_keep_bytes);
    try std.testing.expectEqualStrings("/data/pack/shared.mkv", preview.will_keep[0].path);
    try std.testing.expectEqualStrings("shared", preview.will_keep[0].reason);
    try std.testing.expectEqual(@as(usize, 1), preview.will_keep[0].other_owners.len);
    try std.testing.expectEqualStrings(other[0..], preview.will_keep[0].other_owners[0].hash);
    try std.testing.expectEqualStrings("Other seed", preview.will_keep[0].other_owners[0].name);

    // Selecting both owners makes the formerly shared file exclusive.
    const both = try std.fmt.allocPrint(a, "hashes={s}|{s}", .{ shared, other });
    defer a.free(both);
    const both_response = ctx.handle("POST", "/api/v2/varuna/torrents/delete/preview", both);
    defer freeBody(both_response);
    try std.testing.expectEqual(@as(u16, 200), both_response.status);
    const both_parsed = try std.json.parseFromSlice(Preview, a, both_response.body, .{ .ignore_unknown_fields = true });
    defer both_parsed.deinit();
    try std.testing.expectEqual(@as(usize, 2), both_parsed.value.selected_count);
    try std.testing.expectEqual(@as(usize, 2), both_parsed.value.will_delete_count);
    try std.testing.expectEqual(@as(u64, 1010), both_parsed.value.will_delete_bytes);
    try std.testing.expectEqual(@as(usize, 0), both_parsed.value.will_keep_count);
    try std.testing.expectEqual(@as(usize, 0), both_parsed.value.will_keep.len);
}

test "delete preview blocks moving and unloadable torrents and changes nothing" {
    var ctx = try TestCtx.init();
    defer ctx.deinit();
    const moving = try ctx.insertTorrent("moving", &.{.{ .path = "data.bin", .size = 42 }}, "/data", 'c');
    const unloadable = try ctx.insertTorrent("broken", &.{.{ .path = "data.bin", .size = 42 }}, "/data", 'd');
    try ctx.sm.relocating_torrents.put(moving, {});
    ctx.sm.sessions.get(&unloadable).?.is_unloadable = true;

    const body = try std.fmt.allocPrint(ctx.allocator, "hashes={s}|{s}", .{ moving, unloadable });
    defer ctx.allocator.free(body);
    const response = ctx.handle("POST", "/api/v2/varuna/torrents/delete/preview", body);
    defer freeBody(response);
    try std.testing.expectEqual(@as(u16, 200), response.status);

    const Preview = struct {
        selected_count: usize,
        blocked: []const struct { hash: []const u8, name: []const u8, reason: []const u8 },
        will_delete: []const struct { path: []const u8, size: u64, torrent_hash: []const u8, torrent_name: []const u8 },
        will_delete_count: usize,
        will_keep_count: usize,
    };
    const parsed = try std.json.parseFromSlice(Preview, ctx.allocator, response.body, .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    try std.testing.expectEqual(@as(usize, 2), parsed.value.selected_count);
    try std.testing.expectEqual(@as(usize, 2), parsed.value.blocked.len);
    try std.testing.expectEqual(@as(usize, 0), parsed.value.will_delete_count);
    try std.testing.expectEqual(@as(usize, 0), parsed.value.will_keep_count);
    var saw_moving = false;
    var saw_unloadable = false;
    for (parsed.value.blocked) |item| {
        if (std.mem.eql(u8, item.hash, moving[0..])) {
            saw_moving = std.mem.eql(u8, item.reason, "moving");
        }
        if (std.mem.eql(u8, item.hash, unloadable[0..])) {
            saw_unloadable = std.mem.eql(u8, item.reason, "unloadable");
        }
    }
    try std.testing.expect(saw_moving);
    try std.testing.expect(saw_unloadable);
    try std.testing.expectEqual(@as(usize, 2), ctx.sm.sessions.count());
    try std.testing.expectEqual(@as(usize, 0), ctx.sm.delete_jobs.count());
}

test "delete preview requires a session and rejects other methods" {
    var ctx = try TestCtx.init();
    defer ctx.deinit();
    const denied = ctx.handler.handle(ctx.allocator, .{
        .method = "POST",
        .path = "/api/v2/varuna/torrents/delete/preview",
        .body = "hashes=all",
    });
    try std.testing.expectEqual(@as(u16, 403), denied.status);
    const wrong = ctx.handle("GET", "/api/v2/varuna/torrents/delete/preview", "");
    defer freeBody(wrong);
    try std.testing.expectEqual(@as(u16, 405), wrong.status);
    const missing = ctx.handle("POST", "/api/v2/varuna/torrents/delete/preview", "");
    defer freeBody(missing);
    try std.testing.expectEqual(@as(u16, 400), missing.status);
}

// ── Move preview ─────────────────────────────────────────────

test "move preview reports clean moves, same destination and source/destination conflicts" {
    var ctx = try TestCtx.init();
    defer ctx.deinit();
    const a = ctx.allocator;
    const torrent = try ctx.insertTorrent("pack", &.{.{ .path = "movie.mkv", .size = 1200 }}, "/old", 'a');
    const other = try ctx.insertTorrent("pack", &.{.{ .path = "movie.mkv", .size = 1200 }}, "/new", 'b');
    try ctx.renameDisplay(other, "Destination owner");

    const Move = struct {
        hash: []const u8,
        source: []const u8,
        destination: []const u8,
        same_destination: bool,
        file_count: usize,
        total_bytes: u64,
        can_move: bool,
        reason: []const u8,
        conflicts: []const struct { path: []const u8, size: u64, reason: []const u8, other_owners: []const struct { hash: []const u8, name: []const u8 } },
        shared_sources: []const struct { path: []const u8, size: u64, reason: []const u8, other_owners: []const struct { hash: []const u8, name: []const u8 } },
    };

    const clean_body = try std.fmt.allocPrint(a, "hashes={s}&location=/empty", .{torrent});
    defer a.free(clean_body);
    const clean = ctx.handle("POST", "/api/v2/varuna/torrents/move/preview", clean_body);
    defer freeBody(clean);
    try std.testing.expectEqual(@as(u16, 200), clean.status);
    const clean_parsed = try std.json.parseFromSlice(Move, a, clean.body, .{ .ignore_unknown_fields = true });
    defer clean_parsed.deinit();
    try std.testing.expect(clean_parsed.value.can_move);
    try std.testing.expect(!clean_parsed.value.same_destination);
    try std.testing.expectEqual(@as(usize, 1), clean_parsed.value.file_count);
    try std.testing.expectEqual(@as(u64, 1200), clean_parsed.value.total_bytes);
    try std.testing.expectEqual(@as(usize, 0), clean_parsed.value.conflicts.len);
    try std.testing.expectEqual(@as(usize, 0), clean_parsed.value.shared_sources.len);

    const same_body = try std.fmt.allocPrint(a, "hashes={s}&location=/old", .{torrent});
    defer a.free(same_body);
    const same = ctx.handle("POST", "/api/v2/varuna/torrents/move/preview", same_body);
    defer freeBody(same);
    try std.testing.expectEqual(@as(u16, 200), same.status);
    const same_parsed = try std.json.parseFromSlice(Move, a, same.body, .{ .ignore_unknown_fields = true });
    defer same_parsed.deinit();
    try std.testing.expect(same_parsed.value.same_destination);

    const conflict_body = try std.fmt.allocPrint(a, "hashes={s}&location=/new", .{torrent});
    defer a.free(conflict_body);
    const conflict = ctx.handle("POST", "/api/v2/varuna/torrents/move/preview", conflict_body);
    defer freeBody(conflict);
    try std.testing.expectEqual(@as(u16, 200), conflict.status);
    const conflict_parsed = try std.json.parseFromSlice(Move, a, conflict.body, .{ .ignore_unknown_fields = true });
    defer conflict_parsed.deinit();
    try std.testing.expect(!conflict_parsed.value.can_move);
    try std.testing.expectEqualStrings("destination_conflict", conflict_parsed.value.reason);
    try std.testing.expectEqual(@as(usize, 1), conflict_parsed.value.conflicts.len);
    try std.testing.expectEqualStrings("/new/pack/movie.mkv", conflict_parsed.value.conflicts[0].path);
    try std.testing.expectEqual(@as(usize, 1), conflict_parsed.value.conflicts[0].other_owners.len);
    try std.testing.expectEqualStrings(other[0..], conflict_parsed.value.conflicts[0].other_owners[0].hash);
    try std.testing.expectEqualStrings("Destination owner", conflict_parsed.value.conflicts[0].other_owners[0].name);

    // A destination owner is not a source conflict.
    try std.testing.expectEqual(@as(usize, 0), conflict_parsed.value.shared_sources.len);
    try std.testing.expectEqual(@as(usize, 0), ctx.sm.move_jobs.count());
    try std.testing.expectEqual(@as(usize, 0), ctx.sm.torrent_move_jobs.count());
}

test "move preview reports shared cross-seeded sources and blocked torrent states" {
    var ctx = try TestCtx.init();
    defer ctx.deinit();
    const a = ctx.allocator;
    const torrent = try ctx.insertTorrent("pack", &.{.{ .path = "movie.mkv", .size = 1200 }}, "/old", 'a');
    const other = try ctx.insertTorrent("pack", &.{.{ .path = "movie.mkv", .size = 1200 }}, "/old", 'b');
    try ctx.renameDisplay(other, "Source owner");

    const shared_body = try std.fmt.allocPrint(a, "hash={s}&location=/new", .{torrent});
    defer a.free(shared_body);
    const shared = ctx.handle("POST", "/api/v2/varuna/torrents/move/preview", shared_body);
    defer freeBody(shared);
    try std.testing.expectEqual(@as(u16, 200), shared.status);

    const Move = struct {
        can_move: bool,
        reason: []const u8,
        conflicts: []const struct { path: []const u8, size: u64, reason: []const u8, other_owners: []const struct { hash: []const u8, name: []const u8 } },
        shared_sources: []const struct { path: []const u8, size: u64, reason: []const u8, other_owners: []const struct { hash: []const u8, name: []const u8 } },
    };
    const shared_parsed = try std.json.parseFromSlice(Move, a, shared.body, .{ .ignore_unknown_fields = true });
    defer shared_parsed.deinit();
    try std.testing.expect(!shared_parsed.value.can_move);
    try std.testing.expectEqualStrings("shared_source", shared_parsed.value.reason);
    try std.testing.expectEqual(@as(usize, 1), shared_parsed.value.shared_sources.len);
    try std.testing.expectEqualStrings("/old/pack/movie.mkv", shared_parsed.value.shared_sources[0].path);
    try std.testing.expectEqual(@as(usize, 1), shared_parsed.value.shared_sources[0].other_owners.len);
    try std.testing.expectEqualStrings("Source owner", shared_parsed.value.shared_sources[0].other_owners[0].name);

    try ctx.sm.relocating_torrents.put(torrent, {});
    const moving_body = try std.fmt.allocPrint(a, "hashes={s}&location=/new", .{torrent});
    defer a.free(moving_body);
    const moving = ctx.handle("POST", "/api/v2/varuna/torrents/move/preview", moving_body);
    defer freeBody(moving);
    try std.testing.expectEqual(@as(u16, 200), moving.status);
    const moving_parsed = try std.json.parseFromSlice(Move, a, moving.body, .{ .ignore_unknown_fields = true });
    defer moving_parsed.deinit();
    try std.testing.expect(!moving_parsed.value.can_move);
    try std.testing.expectEqualStrings("already_moving", moving_parsed.value.reason);
    try std.testing.expectEqual(@as(usize, 0), moving_parsed.value.conflicts.len);

    _ = ctx.sm.relocating_torrents.remove(torrent);
    ctx.sm.sessions.get(&torrent).?.is_unloadable = true;
    const broken_body = try std.fmt.allocPrint(a, "hashes={s}&location=/new", .{torrent});
    defer a.free(broken_body);
    const broken = ctx.handle("POST", "/api/v2/varuna/torrents/move/preview", broken_body);
    defer freeBody(broken);
    try std.testing.expectEqual(@as(u16, 200), broken.status);
    const broken_parsed = try std.json.parseFromSlice(Move, a, broken.body, .{ .ignore_unknown_fields = true });
    defer broken_parsed.deinit();
    try std.testing.expect(!broken_parsed.value.can_move);
    try std.testing.expectEqualStrings("unloadable", broken_parsed.value.reason);
}

test "allowed roots reject out-of-policy API paths before changing settings or starting jobs" {
    const confinement = varuna.storage.path_confinement;
    var io = try SimIO.init(std.testing.allocator, .{});
    defer io.deinit();
    try confinement.run(.{}, &io, .{ .mkdirat = .{ .dir_fd = std.posix.AT.FDCWD, .path = "/data", .mode = 0o755 } });
    const roots = try confinement.Roots.init(std.testing.allocator, &io, &.{"/data"});
    defer roots.deinit(std.testing.allocator, &io);
    try io.setPathSymlink("/data/link");
    var ctx = try TestCtx.init();
    defer ctx.deinit();
    ctx.sm.roots = roots;
    ctx.sm.validation_io = &io;
    const torrent = try ctx.insertTorrent("pack", &.{.{ .path = "file", .size = 7 }}, "/data", 'a');
    const move = try std.fmt.allocPrint(ctx.allocator, "hashes={s}&location=/data_other", .{torrent});
    defer ctx.allocator.free(move);
    for ([_][]const u8{ "/api/v2/varuna/torrents/move/preview", "/api/v2/varuna/torrents/move", "/api/v2/torrents/setLocation" }) |path| {
        const response = ctx.handle("POST", path, move);
        defer freeBody(response);
        try std.testing.expectEqual(403, response.status);
    }
    for ([_][]const u8{ "savepath=/outside", "savepath=/data&downloadPath=/outside" }) |body| {
        const response = ctx.handle("POST", "/api/v2/torrents/add", body);
        defer freeBody(response);
        try std.testing.expectEqual(403, response.status);
    }
    for ([_][]const u8{ "json={\"save_path\":\"/data_other\"}", "json={\"temp_path\":\"/outside\"}", "json={\"save_path\":\"/data/link/missing/path\"}" }) |body| {
        const response = ctx.handle("POST", "/api/v2/app/setPreferences", body);
        defer freeBody(response);
        try std.testing.expectEqual(403, response.status);
    }
    const outside_space = ctx.handle("GET", "/api/v2/app/getFreeSpaceAtPath?path=/outside", "");
    defer freeBody(outside_space);
    try std.testing.expectEqual(@as(u16, 200), outside_space.status);
    try std.testing.expectEqualStrings("-1", outside_space.body);
    try std.testing.expectEqualStrings("/data", ctx.sm.default_save_path);
    try std.testing.expectEqualStrings("", ctx.sm.temp_path);
    try std.testing.expectEqual(0, ctx.sm.move_jobs.count());
    try std.testing.expectError(error.PathOutsideAllowedRoots, ctx.sm.addTorrent("", "/outside", .{}));
    try std.testing.expectError(error.PathOutsideAllowedRoots, ctx.sm.addMagnet("", "/data", .{ .download_path = "/outside" }));
    const valid = ctx.handle("POST", "/api/v2/app/setPreferences", "json={\"save_path\":\"/data/new\"}");
    defer freeBody(valid);
    try std.testing.expectEqual(200, valid.status);
    try std.testing.expectEqualStrings("/data/new", ctx.sm.default_save_path);
}

test "move preview rejects invalid requests, unknown torrents and reports ownership unknown" {
    var ctx = try TestCtx.init();
    defer ctx.deinit();
    const a = ctx.allocator;
    const torrent = try ctx.insertTorrent("pack", &.{.{ .path = "movie.mkv", .size = 1200 }}, "/old", 'a');

    const denied = ctx.handler.handle(a, .{
        .method = "POST",
        .path = "/api/v2/varuna/torrents/move/preview",
        .body = "hashes=all&location=/new",
    });
    try std.testing.expectEqual(@as(u16, 403), denied.status);
    const wrong = ctx.handle("GET", "/api/v2/varuna/torrents/move/preview", "");
    defer freeBody(wrong);
    try std.testing.expectEqual(@as(u16, 405), wrong.status);

    const relative = try std.fmt.allocPrint(a, "hashes={s}&location=relative", .{torrent});
    defer a.free(relative);
    const bad_path = ctx.handle("POST", "/api/v2/varuna/torrents/move/preview", relative);
    defer freeBody(bad_path);
    try std.testing.expectEqual(@as(u16, 400), bad_path.status);

    const unknown = try a.dupe(u8, "hashes=ffffffffffffffffffffffffffffffffffffffff&location=/new");
    defer a.free(unknown);
    const missing = ctx.handle("POST", "/api/v2/varuna/torrents/move/preview", unknown);
    defer freeBody(missing);
    try std.testing.expectEqual(@as(u16, 404), missing.status);

    const both = try std.fmt.allocPrint(a, "hashes={s}|{s}&location=/new", .{ torrent, torrent });
    defer a.free(both);
    const too_many = ctx.handle("POST", "/api/v2/varuna/torrents/move/preview", both);
    defer freeBody(too_many);
    try std.testing.expectEqual(@as(u16, 400), too_many.status);

    const other_restoring: [20]u8 = @splat(9);
    try ctx.sm.restoring.put(other_restoring, {});
    const pending = try std.fmt.allocPrint(a, "hashes={s}&location=/new", .{torrent});
    defer a.free(pending);
    const uncertain = ctx.handle("POST", "/api/v2/varuna/torrents/move/preview", pending);
    defer freeBody(uncertain);
    try std.testing.expectEqual(@as(u16, 200), uncertain.status);
    const parsed = try std.json.parseFromSlice(struct { can_move: bool, reason: []const u8, conflict_count: usize }, a, uncertain.body, .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    try std.testing.expect(!parsed.value.can_move);
    try std.testing.expectEqualStrings("destination_conflict", parsed.value.reason);
    try std.testing.expect(parsed.value.conflict_count > 0);
}
