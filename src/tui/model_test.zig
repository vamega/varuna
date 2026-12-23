//! What the client does with keys and answers. Screens are in snapshot_test.zig.
const std = @import("std");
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
    std.debug.print("not on the screen: {s}\n{s}", .{ text, out.written() });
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
                            std.debug.print("U+{x:0>4} at {d}x{d} after \"{s}\"\n", .{ cp, cols, rows, script });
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
        std.debug.print("one refresh and frame took {d} ms\n", .{each});
        return error.TooSlow;
    }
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
