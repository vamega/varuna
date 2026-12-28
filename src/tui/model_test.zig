//! What the client does with keys and answers. Screens are in snapshot_test.zig.
const std = @import("std");
const printReport = @import("logging").report;
const api = @import("api.zig");
const fixture = @import("fixture.zig");
const model = @import("model.zig");
const session = @import("session.zig");
const Session = session.Session;

const testing = std.testing;

fn start(options: session.Options) !Session {
    var s: Session = try .init(testing.allocator, options);
    errdefer s.deinit();
    try s.advance(1);
    return s;
}

/// Runs `keys` and compares the actions that reach the daemon.
fn expectActions(keys: []const u8, expected: []const u8) !void {
    var s = try start(.{});
    defer s.deinit();
    try s.run(keys);
    try testing.expectEqualStrings(expected, s.daemon.log.items);
}

const first = "0000000000000000000000000000000000000003";
const second = "0000000000000000000000000000000000000006";

test "space pauses a running torrent and resumes a paused one" {
    try expectActions("space", "torrents/stop hashes=" ++ first ++ "\n");
    try expectActions("/ \"fedora\" enter space", "torrents/start hashes=0000000000000000000000000000000000000004\n");
}

test "space resumes a torrent after an error" {
    const failed = "000000000000000000000000000000000000000b";
    try expectActions("/ \"blender\" enter space", "torrents/start hashes=" ++ failed ++ "\n");
}

test "the details show why a torrent failed, and only then" {
    var s = try start(.{ .cols = 80, .rows = 24, .daemon = .{ .failure = fixture.disk_gone } });
    defer s.deinit();
    try s.run("/ \"blender\" enter");
    try expectText(&s, "storage unavailable: could not write");
    try expectText(&s, "StaleFileHandle after 3 retries");
    // The daemon may keep the reason for a while after a resume.
    s.state.current().?.state = .downloading;
    try testing.expect(!try (try s.frame()).contains(s.arena.allocator(), "storage unavailable"));
}

test "an action applies to all marked torrents" {
    try expectActions("m m space", "torrents/stop hashes=" ++ first ++ "%7C" ++ second ++ "\n");
}

test "remove says whether files are deleted, and does that" {
    try expectActions("d enter", "torrents/delete hashes=" ++ first ++ "&deleteFiles=false\n");
    try expectActions("d j enter", "torrents/delete hashes=" ++ first ++ "&deleteFiles=true\n");
    try expectActions("d j esc", "");
    var s = try start(.{});
    defer s.deinit();
    try s.run("d");
    try expectText(&s, "No data will be deleted.");
    try s.run("j");
    try expectText(&s, "WILL BE DELETED");
}

fn expectText(s: *Session, text: []const u8) !void {
    const g = try s.frame();
    if (try g.contains(s.arena.allocator(), text)) return;
    var out: std.Io.Writer.Allocating = .init(s.arena.allocator());
    try g.writeText(s.arena.allocator(), &out.writer);
    printReport("not on the screen: {s}\n{s}", .{ text, out.written() });
    return error.TextNotFound;
}

test "a dialog keeps its torrent when the list changes underneath" {
    var s = try start(.{});
    defer s.deinit();
    try s.run("d j");
    // The selected torrent disappears while the dialog is open.
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    const result = try api.decode(arena.allocator(), .sync, 200, "{\"rid\":2,\"torrents_removed\":[\"" ++ first ++ "\"]}");
    try s.state.receive(.{ .request = .{ .kind = .sync, .path = "" }, .arena = arena.state, .result = result });
    try testing.expect(!std.mem.eql(u8, &s.state.selected.?, first));
    try s.run("enter");
    try testing.expectEqualStrings("torrents/delete hashes=" ++ first ++ "&deleteFiles=true\n", s.daemon.log.items);
}

test "recheck, reannounce, category, tags and limits" {
    try expectActions("r enter", "torrents/recheck hashes=" ++ first ++ "\n");
    try expectActions("R", "torrents/reannounce hashes=" ++ first ++ "\n");
    try expectActions("c g k k k k k k enter", "torrents/setCategory hashes=" ++ first ++ "&category=\n");
    try expectActions("c n \"a b\" enter", "torrents/createCategory category=a%20b&savePath=\n" ++
        "torrents/setCategory hashes=" ++ first ++ "&category=a%20b\n");
    // The torrent has the first tag already, so that one is removed.
    try expectActions("t space j space esc", "torrents/removeTags hashes=" ++ first ++ "&tags=iso\n" ++
        "torrents/addTags hashes=" ++ first ++ "&tags=lts\n");
    try expectActions("b ctrl-u \"100\" tab ctrl-u \"5\" enter", "torrents/setDownloadLimit hashes=" ++ first ++ "&limit=102400\n" ++
        "torrents/setUploadLimit hashes=" ++ first ++ "&limit=5120\n");
    try expectActions("B ctrl-u tab ctrl-u \"1\" enter", "transfer/setDownloadLimit limit=0\ntransfer/setUploadLimit limit=1024\n");
}

test "tracker management posts the selected torrent hash and exact URLs" {
    const before = "https%3A%2F%2Ftorrent.ubuntu.com%2Fannounce";
    const after = "https%3A%2F%2Fexample.org%2Fannounce%3Fpass%3Da%257Cb%26key%3Dc%2Bd";
    const url = "https://example.org/announce?pass=a%7Cb&key=c+d";
    try expectActions("m home ] ] 3 a paste:\"" ++ url ++ "\" enter", "torrents/addTrackers hash=" ++ first ++ "&urls=" ++ after ++ "\n");
    try expectActions("] ] 3 j e ctrl-u paste:\"" ++ url ++ "\" enter", "torrents/editTracker hash=" ++ first ++ "&origUrl=" ++ before ++ "&newUrl=" ++ after ++ "\n");
    try expectActions("] ] 3 j delete esc j delete enter", "torrents/removeTrackers hash=" ++ first ++ "&urls=udp%3A%2F%2Ftracker.example.org%3A1337%2Fannounce\n");
}

test "tracker dialogs protect peer sources and accept one complete URL" {
    var s = try start(.{});
    defer s.deinit();
    try s.run("] ] 3 e delete");
    try testing.expect(s.state.modal == .none);
    try expectText(&s, "Select a tracker URL to edit or remove");
    try s.run("a \"tracker.example/announce\" enter");
    try expectText(&s, "Enter a tracker URL with a scheme and host");
    try s.state.paste("https://one.example/announce\nhttps://two.example/announce");
    try expectText(&s, "Paste one tracker URL");
    try s.run("esc 2 a");
    try testing.expect(s.state.modal == .add);
    try testing.expectEqualStrings("", s.daemon.log.items);
}

test "tracker selection and open dialogs survive a refreshed list" {
    var s = try start(.{});
    defer s.deinit();
    try s.run("] ] 3 j enter");
    try testing.expectEqualStrings("https://torrent.ubuntu.com/announce", s.state.modal.tracker.field.text());
    const trackers = "[{\"url\":\"https://torrent.ubuntu.com/announce\"},{\"url\":\"udp://tracker.example.org:1337/announce\"}]";
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    const result = try api.decode(arena.allocator(), .trackers, 200, trackers);
    try s.state.receive(.{ .request = .{ .kind = .trackers, .path = "", .hash = first[0..40].* }, .arena = arena.state, .result = result });
    try testing.expectEqual(@as(usize, 0), s.state.detail_cursor);
    s.state.select(s.state.cursor + 1);
    try s.run("ctrl-u paste:\"http://new.example/announce\" enter");
    try testing.expectEqualStrings(
        "torrents/editTracker hash=" ++ first ++ "&origUrl=https%3A%2F%2Ftorrent.ubuntu.com%2Fannounce&newUrl=http%3A%2F%2Fnew.example%2Fannounce\n",
        s.daemon.log.items,
    );
}

test "queue moves send every marked hash in the order that preserves their positions" {
    try expectActions("m m Q u Q d Q t Q b", "torrents/increasePrio hashes=" ++ first ++ "%7C" ++ second ++ "\n" ++
        "torrents/decreasePrio hashes=" ++ second ++ "%7C" ++ first ++ "\n" ++
        "torrents/topPrio hashes=" ++ second ++ "%7C" ++ first ++ "\n" ++
        "torrents/bottomPrio hashes=" ++ first ++ "%7C" ++ second ++ "\n");
}

test "marked queue moves keep a selected block pinned at the edge" {
    var s = try start(.{});
    defer s.deinit();
    try s.run("m m Q");
    const first_torrent = s.state.store.get(first[0..40].*).?;
    first_torrent.priority = 1;
    s.state.store.get(second[0..40].*).?.priority = 2;
    try s.run("u");
    try testing.expectEqualStrings("", s.daemon.log.items);
    try expectText(&s, "No selected torrent can move in that direction.");
}

test "queue order is available while queueing is enabled" {
    var s = try start(.{ .daemon = .{ .queueing = false } });
    defer s.deinit();
    try s.run("Q t");
    try expectText(&s, "Enable queueing in server preferences");
    try testing.expectEqualStrings("", s.daemon.log.items);
    try s.run("f");
    try testing.expectEqualStrings("torrents/setForceStart hashes=" ++ first ++ "&value=true\n", s.daemon.log.items);
}

test "force start and super-seeding use explicit enables and disables" {
    try expectActions("Q f Q n Q s j Q s", "torrents/setForceStart hashes=" ++ first ++ "&value=true\n" ++
        "torrents/setForceStart hashes=" ++ first ++ "&value=false\n" ++
        "torrents/setSuperSeeding hashes=" ++ first ++ "&value=true\n" ++
        "torrents/setSuperSeeding hashes=" ++ second ++ "&value=false\n");
}

test "share limits prefill current values and accept global and unlimited sentinels" {
    var s = try start(.{});
    defer s.deinit();
    try s.run("Q l");
    try expectText(&s, "2.5");
    try expectText(&s, "90");
    try expectText(&s, "30");
    try expectText(&s, "RemoveWithContent");
    try s.run("ctrl-u \"-2\" tab ctrl-u \"-1\" enter");
    try testing.expectEqualStrings(
        "torrents/setShareLimits hashes=" ++ first ++ "&ratioLimit=-2&seedingTimeLimit=-1&inactiveSeedingTimeLimit=30&shareLimitAction=RemoveWithContent\n",
        s.daemon.log.items,
    );
}

test "share limits selector cycles qBittorrent actions and submits the choice" {
    var s = try start(.{});
    defer s.deinit();
    try s.run("Q l tab tab tab right right right enter");
    try testing.expectEqualStrings(
        "torrents/setShareLimits hashes=" ++ first ++ "&ratioLimit=2.5&seedingTimeLimit=90&inactiveSeedingTimeLimit=30&shareLimitAction=Stop\n",
        s.daemon.log.items,
    );
}

test "mixed share limits require explicit values and reject invalid limits" {
    var s = try start(.{});
    defer s.deinit();
    try s.run("m m Q l tab tab tab right enter");
    try expectText(&s, "Ratio must be");
    try s.run("\"nan\" enter");
    try expectText(&s, "Ratio must be");
    try s.run("ctrl-u \"3.75\" tab \"-3\" enter");
    try expectText(&s, "Seeding time must be");
    try testing.expectEqualStrings("", s.daemon.log.items);
    try s.run("ctrl-u \"60\" tab \"-4\" enter");
    try expectText(&s, "Inactive seeding time must be");
    try testing.expectEqualStrings("", s.daemon.log.items);
    try s.run("ctrl-u \"-1\" enter");
    try testing.expectEqualStrings(
        "torrents/setShareLimits hashes=" ++ first ++ "%7C" ++ second ++ "&ratioLimit=3.75&seedingTimeLimit=60&inactiveSeedingTimeLimit=-1&shareLimitAction=Stop\n",
        s.daemon.log.items,
    );
}

test "rename targets the selected torrent even when another is marked" {
    try expectActions("m x enter ctrl-u \"new & name\" enter", "torrents/rename hash=" ++ second ++ "&name=new%20%26%20name\n");
}

test "move data requires a server path and can be canceled" {
    var s = try start(.{});
    defer s.deinit();
    try s.run("x down enter ctrl-u \"downloads\" enter");
    try expectText(&s, "Enter an absolute directory on the server.");
    try testing.expectEqualStrings("", s.daemon.log.items);
    try s.run("esc esc");
    try testing.expectEqualStrings("", s.daemon.log.items);
    try s.run("x m ctrl-u \"/srv/new location\" enter");
    try testing.expectEqualStrings(
        "torrents/setLocation hashes=" ++ first ++ "&location=%2Fsrv%2Fnew%20location\n",
        s.daemon.log.items,
    );
    try expectText(&s, "Move requested.");
}

test "export requests metainfo for the selected torrent and keeps the local destination" {
    var s = try start(.{});
    defer s.deinit();
    try s.run("x e");
    try expectText(&s, first ++ ".torrent");
    try s.run("ctrl-u \"~/exports/example & more.torrent\" enter");
    try testing.expectEqualStrings(
        "torrents/export?hash=" ++ first ++ " file=~/exports/example & more.torrent\n",
        s.daemon.log.items,
    );
}

test "copy magnet uses the daemon link for the selected torrent" {
    var s = try start(.{});
    defer s.deinit();
    try s.run("x y");
    try testing.expectEqualStrings("torrents/info?hashes=" ++ first ++ "\n", s.daemon.log.items);
    try testing.expectEqualStrings(
        "magnet:?xt=urn:btih:" ++ first ++ "&dn=Example&tr=https%3A%2F%2Ftracker.example%2Fannounce",
        s.state.clipboard.?,
    );
    s.state.clipboard_finished(true);
    try testing.expect(s.state.clipboard == null);
    try expectText(&s, "Magnet link sent to clipboard.");
}

test "failed exports and unexpected torrent replies report errors" {
    var s = try start(.{});
    defer s.deinit();
    try s.run("x e");
    try s.state.key(.enter);
    const export_request = s.state.outbox.orderedRemove(0);
    try s.state.receive(.{ .request = export_request, .result = .{ .refused = "HTTP 409: no torrent file available" } });
    try expectText(&s, "no torrent file available");

    try s.state.key(.{ .char = 'x' });
    try s.state.key(.{ .char = 'y' });
    const magnet_request = s.state.outbox.orderedRemove(0);
    try s.state.receive(.{ .request = magnet_request, .result = .{ .magnet = .{
        .hash = second,
        .magnet_uri = "magnet:?xt=urn:btih:" ++ second,
    } } });
    try testing.expect(s.state.clipboard == null);
    try expectText(&s, "the daemon did not return the selected torrent");
}

test "server preferences show effective values and submit only staged fields" {
    var s = try start(.{});
    defer s.deinit();
    try s.run("P");
    try expectText(&s, "/srv/torrents");
    try expectText(&s, "Piece cache");
    try s.run("enter ctrl-u \"/srv/my torrents & seeds\" enter j j enter ] ] enter");
    try expectText(&s, "3 unsaved changes");
    try testing.expectEqualStrings("", s.daemon.log.items);
    try s.run("w");
    try testing.expectEqualStrings(
        "app/setPreferences json=%7B%22queueing_enabled%22%3Afalse%2C%22save_path%22%3A%22%2Fsrv%2Fmy%20torrents%20%26%20seeds%22%2C%22temp_path_enabled%22%3Afalse%7D\n",
        s.daemon.log.items,
    );
    try expectText(&s, "Preferences applied.");
    const values = s.state.modal.settings.values.?.writable;
    try testing.expectEqualStrings("/srv/my torrents & seeds", values.save_path.?);
    try testing.expectEqual(false, values.temp_path_enabled.?);
    try testing.expectEqual(false, values.queueing_enabled.?);
    try testing.expectEqual(@as(u64, 20971520), values.dl_limit.?);
}

test "server preferences validate input and let the user discard a draft" {
    var s = try start(.{});
    defer s.deinit();
    try s.run("P enter ctrl-u \"relative\" enter");
    try expectText(&s, "Invalid value");
    try s.run("esc j j enter esc");
    try expectText(&s, "Press Esc again to discard unsaved changes.");
    try s.run("esc P");
    try testing.expectEqual(@as(usize, 0), s.state.modal.settings.count());
    try testing.expectEqualStrings("", s.daemon.log.items);
}

test "server transport presets compose with directional edits" {
    var s = try start(.{});
    defer s.deinit();
    // Turn outgoing TCP off, choose the TCP-only preset, then turn incoming uTP on.
    try s.run("P [ j enter j j j j enter k enter");
    const screen = s.state.modal.settings;
    try testing.expectEqual(@as(?bool, true), screen.value(.outgoing_tcp));
    try testing.expectEqual(@as(?bool, false), screen.value(.outgoing_utp));
    try testing.expectEqual(@as(?bool, true), screen.value(.incoming_utp));
    try testing.expectEqual(@as(?u8, 13), screen.value(.transport_disposition));
    try s.run("w");
    try testing.expectEqualStrings("app/setPreferences json=%7B%22transport_disposition%22%3A13%7D\n", s.daemon.log.items);
}

test "manual IP bans accept multiline paste and reject a mistyped replacement" {
    var s = try start(.{});
    defer s.deinit();
    try s.run("P [ [ G enter ctrl-u");
    try s.state.paste("192.0.2.20\r\n2001:db8::/48\r\ninvalid");
    try s.run("enter");
    try expectText(&s, "Invalid value");
    try s.run("ctrl-u");
    try s.state.paste("192.0.2.20\r\n2001:db8::/48");
    try s.run("enter w");
    const values = s.state.modal.settings.values.?.writable;
    try testing.expectEqualStrings("192.0.2.20\n2001:db8::/48", values.banned_IPs.?);
}

test "preference save errors read back effective changes and keep unapplied edits" {
    var s = try start(.{});
    defer s.deinit();
    try s.run("P j j enter");
    try s.state.key(.{ .char = 'w' });
    const first_save = s.state.outbox.orderedRemove(0);
    try s.state.receive(.{ .request = first_save, .result = .{ .refused = "HTTP 409: rejected" } });
    try s.advance(1);
    try expectText(&s, "HTTP 409: rejected");
    try testing.expectEqual(@as(?bool, false), s.state.modal.settings.draft.temp_path_enabled);

    try s.state.key(.{ .char = 'w' });
    const second_save = s.state.outbox.orderedRemove(0);
    var response = (try s.daemon.answer(testing.allocator, second_save)).?;
    response.result = .{ .refused = "HTTP 503: Preferences took effect but could not be saved" };
    try s.state.receive(response);
    try s.advance(1);
    try expectText(&s, "Preferences took effect but could not be saved");
    try testing.expectEqual(@as(?bool, false), s.state.modal.settings.values.?.writable.temp_path_enabled);
    try testing.expectEqual(@as(usize, 0), s.state.modal.settings.count());
}

test "file priority" {
    try expectActions("] 3 space", "torrents/filePrio hash=" ++ first ++ "&id=0&priority=0\n");
    try expectActions("] 3 +", "torrents/filePrio hash=" ++ first ++ "&id=0&priority=6\n");
}

test "add by magnet, by info hash, by file and by paste" {
    try expectActions("a \"magnet:?xt=urn:btih:AB&tr=x\" enter", "torrents/add urls=magnet%3A%3Fxt%3Durn%3Abtih%3AAB%26tr%3Dx&paused=false&stopped=false\n");
    try expectActions("a \"" ++ first ++ "\" enter", "torrents/add urls=magnet%3A%3Fxt%3Durn%3Abtih%3A" ++ first ++ "&paused=false&stopped=false\n");
    try expectActions("a \"~/x y.torrent\" tab \"/data\" tab \"tv\" tab \"a,b\" tab space enter", "torrents/add file=~/x y.torrent savepath=/data category=tv tags=a,b paused=true stopped=true\n");
    try expectActions("paste:\"magnet:?xt=urn:btih:CD\" enter", "torrents/add urls=magnet%3A%3Fxt%3Durn%3Abtih%3ACD&paused=false&stopped=false\n");
    // Pasted text must not work as keys.
    try expectActions("paste:\"dj q\" ", "");
}

test "an old daemon gets the old names" {
    var s = try start(.{});
    defer s.deinit();
    try s.state.key(.{ .char = ' ' });
    const r = s.state.outbox.items[0];
    try testing.expectEqualStrings("/api/v2/torrents/stop", r.path);
    try testing.expectEqualStrings("/api/v2/torrents/pause", r.old_path.?);
}

test "a wrong password asks again, the right one opens the list" {
    var s = try start(.{ .daemon = .{ .password = "secret" } });
    defer s.deinit();
    try testing.expectEqual(model.Connection.needs_login, s.state.connection);
    try s.run("\"wrong\" enter");
    try expectText(&s, "Wrong user name or password.");
    try s.run("ctrl-u \"secret\" enter");
    try testing.expectEqual(model.Connection.online, s.state.connection);
    try expectText(&s, "debian");
}

test "an expired session is renewed without questions" {
    var s = try start(.{ .daemon = .{ .password = "secret" } });
    defer s.deinit();
    try s.run("\"secret\" enter");
    s.daemon.signed_in = false;
    try s.advance(1100);
    try testing.expectEqual(model.Connection.online, s.state.connection);
    try testing.expect(s.state.modal == .none);
}

test "a daemon that accepts the login but not the session does not cause a loop" {
    var s: Session = try .init(testing.allocator, .{ .daemon = .{ .password = "secret", .forgetful = true } });
    defer s.deinit();
    s.state.setLogin("admin", "secret");
    try s.advance(1);
    for (0..5) |_| try s.advance(1000);
    try testing.expectEqual(model.Connection.needs_login, s.state.connection);
    try expectText(&s, "not the session");
}

test "the list stays while the daemon restarts, and it comes back" {
    var s = try start(.{});
    defer s.deinit();
    s.daemon.mode = .down;
    try s.advance(1100);
    try expectText(&s, "offline: connection refused");
    try expectText(&s, "debian");
    s.daemon.mode = .normal;
    for (0..12) |_| try s.advance(1000);
    try testing.expectEqual(model.Connection.online, s.state.connection);
}

test "keys work while the daemon does not answer" {
    var s = try start(.{});
    defer s.deinit();
    s.daemon.mode = .silent;
    try s.advance(1100);
    try s.advance(4000);
    try expectText(&s, "waiting for an answer, 4s");
    const before = s.state.cursor;
    try s.run("j / \"debian\"");
    try testing.expect(before != s.state.cursor or s.state.visible.len == 1);
    try testing.expectEqual(@as(usize, 1), s.state.visible.len);
    // No second poll before the first is answered.
    var polls: usize = 0;
    for (s.state.outbox.items) |r| polls += @intFromBool(r.kind == .sync);
    try testing.expectEqual(@as(usize, 1), polls);
}

test "sorting, search and filters work together" {
    var s = try start(.{});
    defer s.deinit();
    try s.run("s s s");
    try testing.expectEqual(model.Sort.size, s.state.sort);
    try testing.expectEqualStrings("wikipedia_en_all_maxi_2026-11.zim", s.state.at(0).name);
    try s.run("/ \"LINUX iso\" enter");
    for (0..s.state.visible.len) |i| try testing.expectEqualStrings("linux", s.state.at(i).category);
    try testing.expect(s.state.visible.len > 1);
    try s.run("esc");
    try testing.expectEqual(s.state.store.torrents.items.len, s.state.visible.len);
}

/// Lets the daemon send `body` as its list.
fn receiveList(s: *Session, body: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    const result = api.decode(arena.allocator(), .sync, 200, body) catch |err| {
        arena.deinit();
        return err;
    };
    try testing.expect(result == .sync);
    try s.state.receive(.{ .request = .{ .kind = .sync, .path = "" }, .arena = arena.state, .result = result });
}

test "shift-tab goes back through the panes" {
    var s = try start(.{});
    defer s.deinit();
    try testing.expectEqual(model.Pane.torrents, s.state.pane);
    for ([_]model.Pane{ .sidebar, .details, .torrents, .sidebar }) |pane| {
        try s.run("backtab");
        try testing.expectEqual(pane, s.state.pane);
    }
    try s.run("tab tab backtab");
    try testing.expectEqual(model.Pane.torrents, s.state.pane);
}

test "a daemon that sends numbers that are none does not stop the list" {
    var s = try start(.{});
    defer s.deinit();
    const before = s.state.store.get(first[0..40].*).?.*;
    try receiveList(&s, "{\"rid\":2,\"torrents\":{\"" ++ first ++ "\":{\"progress\":\"nan\",\"ratio\":\"nan\",\"ratio_limit\":\"nan\"},\"" ++
        second ++ "\":{\"progress\":\"inf\",\"ratio\":\"-inf\",\"ratio_limit\":\"inf\"}}}");
    for ([_]model.Sort{ .progress, .ratio }) |sort| {
        s.state.sort = sort;
        try s.state.refresh();
        _ = try s.frame();
    }
    // What is not a number is not a value: the old one stays.
    const after = s.state.store.get(first[0..40].*).?;
    try testing.expectEqual(before.progress, after.progress);
    try testing.expectEqual(before.ratio, after.ratio);
    try testing.expectEqual(before.ratio_limit, after.ratio_limit);
    try testing.expect(std.math.isFinite(s.state.store.get(second[0..40].*).?.progress));
    try testing.expect(std.math.isFinite(s.state.store.get(second[0..40].*).?.ratio));
}

test "sorting puts what is not a number before every number" {
    var s = try start(.{});
    defer s.deinit();
    for (s.state.store.torrents.items[2..5]) |*t| {
        t.progress = std.math.nan(f64);
        t.ratio = std.math.nan(f64);
    }
    for ([_]model.Sort{ .progress, .ratio }) |sort| {
        s.state.sort = sort;
        s.state.descending = false;
        try s.state.refresh();
        for (0..s.state.visible.len) |i| {
            const value = if (sort == .progress) s.state.at(i).progress else s.state.at(i).ratio;
            try testing.expectEqual(i < 3, std.math.isNan(value));
            if (i > 3) try testing.expect(value >= if (sort == .progress) s.state.at(i - 1).progress else s.state.at(i - 1).ratio);
        }
        s.state.descending = true;
        try s.state.refresh();
        try testing.expect(std.math.isNan(s.state.at(s.state.visible.len - 1).progress));
        _ = try s.frame();
    }
}

test "sizes at the limits of the daemon's numbers are drawn" {
    var s = try start(.{});
    defer s.deinit();
    const hash = s.state.selected.?;
    for ([_][2]i64{
        .{ std.math.maxInt(i64), -1 },
        .{ std.math.maxInt(i64), std.math.minInt(i64) },
        .{ std.math.minInt(i64), std.math.maxInt(i64) },
        .{ -2, std.math.maxInt(i64) },
    }) |numbers| {
        const body = try std.fmt.allocPrint(testing.allocator, "{{\"rid\":2,\"torrents\":{{\"{s}\":{{\"size\":{d},\"amount_left\":{d}}}}}}}", .{ &hash, numbers[0], numbers[1] });
        defer testing.allocator.free(body);
        try receiveList(&s, body);
        try testing.expectEqual(numbers[0], s.state.store.get(hash).?.size);
        _ = try s.frame();
    }
    try expectText(&s, "0 B of 0 B");
}

// Every size, every dialog: no crash, and no control
// character in any cell. Torrent, file, peer and tracker names in the fixture
// contain escape sequences.
test "no screen contains control characters" {
    const scripts = [_][]const u8{
        "",  "1 j j",     "] 3 j", "] ] 3",            "[ 3",   "?",                    "a \"\x01\"", "/ \"evil\" enter d j",
        "c", "t n \"x\"", "b",     "/ \"evil\" enter", "m m d", "/ \"evil\" enter ] ]", "r",          "/ \"blender\" enter",
    };
    for (scripts) |script| {
        var s = try start(.{ .daemon = .{ .failure = fixture.disk_gone } });
        defer s.deinit();
        try s.run(script);
        var cols: u16 = 1;
        while (cols < 140) : (cols += if (cols < 30) 1 else 13) {
            for ([_]u16{ 1, 2, 3, 4, 5, 6, 8, 10, 13, 14, 15, 20, 24, 28, 40 }) |rows| {
                try s.do(.{ .resize = .{ .cols = cols, .rows = rows } });
                const g = try s.frame();
                for (g.cells) |c| {
                    const view = try std.unicode.Utf8View.init(c.text);
                    var it = view.iterator();
                    while (it.nextCodepoint()) |cp| {
                        const control = cp < 0x20 or (cp >= 0x7f and cp < 0xa0) or (cp >= 0x202a and cp <= 0x202e) or (cp >= 0x2066 and cp <= 0x2069);
                        if (control) {
                            printReport("U+{x:0>4} at {d}x{d} after \"{s}\"\n", .{ cp, cols, rows, script });
                            return error.ControlCharacter;
                        }
                    }
                }
            }
        }
    }
}

test "ten thousand torrents" {
    var s = try start(.{ .daemon = .{ .extra = 10_000 } });
    defer s.deinit();
    try testing.expectEqual(@as(usize, 10_012), s.state.visible.len);
    try s.run("G / \"debian\" enter s");
    const io = testing.io;
    const begin = std.Io.Timestamp.now(io, .awake);
    for (0..20) |_| {
        try s.state.refresh();
        _ = try s.frame();
    }
    const each = @divTrunc(begin.untilNow(io, .awake).toMilliseconds(), 20);
    // Generous, for debug builds on a busy machine. This finds quadratic code.
    if (each > 500) {
        printReport("one refresh and frame took {d} ms\n", .{each});
        return error.TooSlow;
    }
}

fn expectAbsent(s: *Session, text: []const u8) !void {
    const g = try s.frame();
    if (!try g.contains(s.arena.allocator(), text)) return;
    return error.TextUnexpectedlyFound;
}

test "active warnings show a badge and overlay, and clear when the condition heals" {
    var s = try start(.{ .daemon = .{ .warnings_body = fixture.sample_warnings } });
    defer s.deinit();
    try expectText(&s, "2 warns");
    try s.run("W");
    try expectText(&s, "Warnings and runtime health");
    try expectText(&s, "network_binding_unavailable");
    try expectText(&s, "critical");
    try expectText(&s, "File pool: 512 open of 512");
    try expectText(&s, "wg0");
    try expectText(&s, "Action: Increase storage.file_pool_size");
    try s.run("esc");
    try expectAbsent(&s, "Warnings and runtime health");

    s.daemon.warnings_body = fixture.healthy_warnings;
    try s.advance(1100);
    try testing.expectEqual(@as(usize, 0), s.state.warningCount());
    try expectAbsent(&s, "2 warns");
    try s.run("W");
    try expectText(&s, "No active warnings.");
    try expectText(&s, "DNS: c_ares");
}

test "a daemon without runtime warnings still works and the overlay says so" {
    var s = try start(.{ .daemon = .{ .unsupported_extensions = true } });
    defer s.deinit();
    for (0..3) |_| try s.advance(2000);
    try testing.expect(s.state.warnings_unsupported);
    try testing.expectEqual(@as(usize, 0), s.state.warningCount());
    var requests: usize = 0;
    for (s.state.outbox.items) |r| requests += @intFromBool(r.kind == .warnings);
    try testing.expectEqual(@as(usize, 0), requests);
    try s.run("W");
    try expectText(&s, "does not provide runtime health");
    try expectText(&s, "No active warnings.");
}

test "delete preview shows exclusive and shared files and keeps the action unchanged" {
    var s = try start(.{ .daemon = .{ .delete_preview_body = fixture.preview_shared } });
    defer s.deinit();
    try s.run("d j");
    try expectText(&s, "Will delete 1 exclusive file");
    try expectText(&s, "will keep 1 shared");
    try expectText(&s, "Kept: /srv/torrents/main/shared.mkv");
    try expectText(&s, "used by: debian-13.2.0-amd64-netinst.iso");
    try testing.expectEqualStrings("", s.daemon.log.items);
    try s.run("enter");
    try testing.expectEqualStrings("torrents/delete hashes=" ++ first ++ "&deleteFiles=true\n", s.daemon.log.items);
}

test "delete preview falls back to the ordinary confirmation on a 404" {
    var s = try start(.{ .daemon = .{ .unsupported_extensions = true } });
    defer s.deinit();
    try s.run("d j");
    try expectText(&s, "WILL BE DELETED");
    try expectAbsent(&s, "Will delete");
    try s.run("enter");
    try testing.expectEqualStrings("torrents/delete hashes=" ++ first ++ "&deleteFiles=true\n", s.daemon.log.items);
}

test "move preview blocks a conflicting destination and falls back when unsupported" {
    var s = try start(.{ .daemon = .{ .move_preview_body = fixture.preview_move_conflict } });
    defer s.deinit();
    try s.run("x m ctrl-u \"/srv/movies\" enter");
    try testing.expectEqualStrings("", s.daemon.log.items);
    try expectText(&s, "Cannot move: destination is used by another torrent");
    try expectText(&s, "Conflict: /srv/movies/empty/ubuntu.iso");
    try expectText(&s, "used by: debian-13.2.0-amd64-netinst.iso");
    try s.run("esc esc");
    try testing.expect(s.state.modal == .none);

    var fallback = try start(.{ .daemon = .{ .unsupported_extensions = true } });
    defer fallback.deinit();
    try fallback.run("x m ctrl-u \"/srv/new location\" enter");
    try testing.expectEqualStrings(
        "torrents/setLocation hashes=" ++ first ++ "&location=%2Fsrv%2Fnew%20location\n",
        fallback.daemon.log.items,
    );
}

test "move preview stops at the current location without sending an action" {
    var s = try start(.{});
    defer s.deinit();
    try s.run("x m ctrl-u \"/srv/torrents\" enter");
    try expectText(&s, "already at that location");
    try testing.expectEqualStrings("", s.daemon.log.items);
}

test "text fields handle multi-byte characters" {
    var f: model.Field = .{};
    f.set("日本");
    _ = f.key(.left);
    _ = f.key(.{ .char = 'é' });
    try testing.expectEqualStrings("日é本", f.text());
    _ = f.key(.backspace);
    _ = f.key(.delete);
    try testing.expectEqualStrings("日", f.text());
    f.set("one two  ");
    _ = f.key(.{ .ctrl = 'w' });
    try testing.expectEqualStrings("one ", f.text());
}
