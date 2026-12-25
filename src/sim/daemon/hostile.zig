//! Requests as a careless or hostile API client sends them: words with a
//! meaning in some format, and numbers at the edges of their types, in every
//! parameter. The daemon may refuse them. It may not crash, answer with status
//! 500, or do more than the request says.
//!
//! Every such value that changes something must be undone (`undo`), or the model
//! in `scenario.zig` has to know it, or it goes to a torrent that does not exist.

const std = @import("std");
const World = @import("world.zig");
const content = @import("content.zig");
const client_mod = @import("api_client.zig");
const daemon_mod = @import("daemon.zig");
const tracker_mod = @import("tracker.zig");
const Client = client_mod.Client;
const gpa = World.gpa;

fn times(comptime text: []const u8, comptime n: usize) []const u8 {
    const all: [n][text.len]u8 = @splat(text[0..text.len].*);
    const flat: [n * text.len]u8 = @bitCast(all);
    return &flat;
}

/// A header with this name anywhere means that text became part of a request
/// or of an answer.
pub const injected = "X-Injected";

/// Valid UTF-8, because JSON has to give it back unchanged.
pub const words = [_][]const u8{
    "a&savepath=/evil",
    "a&hashes=all",
    "a\r\n" ++ injected ++ ": 1",
    "a\r\n\r\nHTTP/1.1 200 OK",
    "a\nb",
    "%0d%0a" ++ injected ++ ":1",
    "%2e%2e%2f",
    "%",
    "%zz",
    "%00",
    "a\x00b",
    "..",
    "../../evil",
    "/evil",
    "~",
    "\"}],\"a\":[{\"",
    "\\",
    "\\u0000",
    "'; DROP TABLE torrents; --",
    "a|b",
    "a,b",
    "a;b=c",
    "a+b",
    " a ",
    "=",
    "[]",
    "{}",
    "null",
    "\x01\x1b[31m\x7f",
    "é日本\u{202e}",
    "\u{feff}",
    "<script>",
    "$(reboot)",
    "d4:infod4:name1:aee",
    times("x", 300),
    times("é", 3000),
};

/// Not text at all. JSON cannot hold it, so it goes only where nothing keeps it.
const bytes = [_][]const u8{ "\xff\xfe", "a\xc3", times("\x80", 40), "\xed\xa0\x80" };

const numbers = [_][]const u8{
    "0",                    "1",                    "-1",                   "255",                                     "256",               "65535", "65536",
    "2147483647",           "2147483648",           "-2147483648",          "4294967295",                              "4294967296",        "-2",    "0x10",
    "9223372036854775807",  "9223372036854775808",  "-9223372036854775808", "-9223372036854775809",                    "00000000000000001", "1_000", "+1",
    "18446744073709551615", "18446744073709551616", "1e999",                "340282366920938463463374607431768211456", "-0",                "nan",   "inf",
    "1.5",                  "-1e308",               "1e-320",               "",                                        " 1",                "1 ",    "0.0000000001",
};

const addresses = [_][]const u8{
    "0.0.0.0:0",      "10.9.9.9:0", "10.9.9.9:65536", "[::1]:99999", "[::]", ":1",              "10.9.9.9:-1", "999.1.1.1:1",
    "10.9.9.9:1:2:3", "[fe80::1%",  "10.9.9.9",       "10.9.9.9:9",  "::::", "10.9.9.9:9|:|||", "[",           "]:1",
};

const paths = [_][]const u8{ "", "..", "../../evil", "relative", "/dev/null", "/data/../evil", "/evil", "/" ++ times("x", 300), "/" ++ times("x/", 2100), "/\x00", "/a\nb" };

/// `host` is that of a tracker which looks for an injected header.
fn url(r: std.Random, host: [4]u8, buf: []u8) []const u8 {
    // The tracker listens there.
    const port = comptime std.fmt.comptimePrint(":{d}", .{tracker_mod.http_port});
    const endings = [_][]const u8{
        port ++ "/announce\r\n" ++ injected ++ ": 1",
        port ++ "/announce HTTP/1.1\r\n" ++ injected ++ ": 1\r\n\r\n",
        port ++ "/a%0d%0a" ++ injected ++ ":%201",
        port ++ "\r\n" ++ injected ++ ": 1/announce",
        port ++ "/a b",
        port ++ "/\x00",
        port,
        port ++ "?",
        ":99999/a",
        ":-1/a",
        ":/a",
        ":0/a",
        port ++ "/" ++ comptime times("x", 9000),
        port ++ "/a?info_hash=x&port=0#frag",
        "@evil:80/a",
        "",
    };
    const starts = [_][]const u8{ "http://", "http://", "http://", "udp://", "https://", "HTTP://", "ftp://", "http://user:pa\r\nss@", "http:", "" };
    // Half of them would add a header if nothing refused them.
    const adds_header = r.boolean();
    return std.fmt.bufPrint(buf, "{s}{d}.{d}.{d}.{d}{s}", .{
        if (adds_header) starts[0] else of(r, &starts),                          host[0], host[1], host[2], host[3],
        if (adds_header) endings[r.uintLessThan(usize, 2)] else of(r, &endings),
    }) catch unreachable;
}

const Kind = enum { hash, text, number, flag, path, address, url, list };
const Param = struct { []const u8, Kind };

const Endpoint = struct {
    path: []const u8,
    params: []const Param = &.{},
    post: bool = false,
    /// It may be sent for a torrent that exists, or acts on none.
    harmless: bool = false,
};

const by_hash: Param = .{ "hash", .hash };
const by_hashes: Param = .{ "hashes", .hash };

fn get(comptime path: []const u8, comptime params: []const Param) Endpoint {
    return .{ .path = path, .params = params, .harmless = true };
}

fn post(comptime path: []const u8, comptime params: []const Param) Endpoint {
    return .{ .path = path, .params = params, .post = true };
}

fn harmless(comptime path: []const u8, comptime params: []const Param) Endpoint {
    return .{ .path = path, .params = params, .post = true, .harmless = true };
}

/// Everything in `src/rpc/handlers.zig` but the shutdown and what turns
/// transports on, which would change what the run is about.
const endpoints = [_]Endpoint{
    get("app/version", &.{.{ "x", .text }}),
    get("app/buildInfo", &.{}),
    get("app/preferences", &.{}),
    get("app/defaultSavePath", &.{}),
    get("log/main", &.{.{ "last_known_id", .number }}),
    get("transfer/info", &.{}),
    get("transfer/bannedPeers", &.{}),
    get("transfer/downloadLimit", &.{}),
    get("transfer/uploadLimit", &.{}),
    get("transfer/speedLimitsMode", &.{}),
    get("sync/maindata", &.{.{ "rid", .number }}),
    get("sync/torrentPeers", &.{ by_hash, .{ "rid", .number } }),
    get("torrents/categories", &.{}),
    get("torrents/tags", &.{}),
    get("torrents/count", &.{}),
    get("torrents/info", &.{
        .{ "filter", .text },  .{ "category", .text }, .{ "tag", .text }, .{ "sort", .text },    .{ "reverse", .flag },
        .{ "limit", .number }, .{ "offset", .number }, by_hashes,         .{ "private", .flag }, .{ "includeTrackers", .flag },
    }),
    get("torrents/properties", &.{by_hash}),
    get("torrents/trackers", &.{by_hash}),
    get("torrents/webseeds", &.{by_hash}),
    get("torrents/files", &.{ by_hash, .{ "indexes", .list } }),
    get("torrents/pieceStates", &.{by_hash}),
    get("torrents/pieceHashes", &.{by_hash}),
    get("torrents/pieceAvailability", &.{by_hash}),
    get("torrents/connDiagnostics", &.{by_hash}),
    get("torrents/export", &.{by_hash}),
    get("torrents/downloadLimit", &.{by_hashes}),
    get("torrents/uploadLimit", &.{by_hashes}),
    get("torrents/{s}", &.{by_hash}),
    get("varuna/torrents/move/{s}", &.{}),
    get("{s}", &.{}),

    harmless("torrents/addPeers", &.{ by_hashes, .{ "peers", .address } }),
    harmless("torrents/addTrackers", &.{ by_hash, .{ "urls", .url } }),
    harmless("torrents/setSequentialDownload", &.{ by_hashes, .{ "value", .flag } }),
    harmless("torrents/toggleSequentialDownload", &.{by_hashes}),
    harmless("torrents/toggleFirstLastPiecePrio", &.{by_hashes}),
    harmless("torrents/renameFile", &.{ by_hash, .{ "oldPath", .path }, .{ "newPath", .path } }),
    harmless("torrents/renameFolder", &.{ by_hash, .{ "oldPath", .path }, .{ "newPath", .path } }),
    harmless("torrents/createTags", &.{.{ "tags", .text }}),
    harmless("transfer/banPeers", &.{.{ "peers", .address }}),
    harmless("transfer/unbanPeers", &.{.{ "ips", .address }}),
    harmless("transfer/importBanList", &.{ .{ "file", .text }, .{ "format", .text } }),
    // Undone.
    harmless("torrents/setDownloadLimit", &.{ by_hashes, .{ "limit", .number } }),
    harmless("torrents/setShareLimits", &.{ by_hashes, .{ "ratioLimit", .number }, .{ "seedingTimeLimit", .number }, .{ "inactiveSeedingTimeLimit", .number } }),
    harmless("torrents/filePrio", &.{ by_hash, .{ "id", .list }, .{ "priority", .number } }),
    harmless("transfer/setDownloadLimit", &.{.{ "limit", .number }}),
    harmless("transfer/setUploadLimit", &.{.{ "limit", .number }}),

    post("torrents/add", &.{ .{ "urls", .text }, .{ "category", .text }, .{ "tags", .text }, .{ "rename", .text }, .{ "savepath", .path }, .{ "ratioLimit", .number }, .{ "dlLimit", .number } }),
    post("torrents/delete", &.{ by_hashes, .{ "deleteFiles", .flag } }),
    post("torrents/pause", &.{by_hashes}),
    post("torrents/resume", &.{by_hashes}),
    post("torrents/recheck", &.{by_hashes}),
    post("torrents/reannounce", &.{by_hashes}),
    post("torrents/setUploadLimit", &.{ by_hashes, .{ "limit", .number } }),
    post("torrents/setForceStart", &.{ by_hashes, .{ "value", .flag } }),
    post("torrents/setSuperSeeding", &.{ by_hashes, .{ "value", .flag } }),
    post("torrents/setAutoManagement", &.{ by_hashes, .{ "enable", .flag } }),
    post("torrents/setLocation", &.{ by_hashes, .{ "location", .path } }),
    post("torrents/removeTrackers", &.{ by_hash, .{ "urls", .url } }),
    post("torrents/editTracker", &.{ by_hash, .{ "origUrl", .url }, .{ "newUrl", .url } }),
    post("torrents/rename", &.{ by_hash, .{ "name", .text } }),
    post("torrents/setCategory", &.{ by_hashes, .{ "category", .text } }),
    post("torrents/editCategory", &.{ .{ "category", .path }, .{ "savePath", .path } }),
    post("torrents/setTags", &.{ by_hashes, .{ "tags", .text } }),
    post("torrents/addTags", &.{ by_hashes, .{ "tags", .text } }),
    post("torrents/removeTags", &.{ by_hashes, .{ "tags", .text } }),
    post("torrents/topPrio", &.{by_hashes}),
    post("torrents/bottomPrio", &.{by_hashes}),
    post("torrents/increasePrio", &.{by_hashes}),
    post("torrents/decreasePrio", &.{by_hashes}),
    post("varuna/torrents/move", &.{ by_hash, .{ "location", .path } }),
    post("varuna/torrents/move/{s}/cancel", &.{}),
    post("varuna/torrents/move/{s}/commit", &.{}),
};

const no_hash = [_][]const u8{
    "", "0", "0000000000000000000000000000000000000000", "ffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff", "alle", "|", "a|b|", "zzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzz", times("all", 200),
};

fn of(r: std.Random, list: []const []const u8) []const u8 {
    return list[r.uintLessThan(usize, list.len)];
}

fn value(r: std.Random, kind: Kind, hash: ?[]const u8, tracker: [4]u8, buf: []u8) []const u8 {
    const plausible = r.uintLessThan(u8, 4) != 0;
    if (kind == .hash) return if (hash) |h| if (plausible) h else of(r, &no_hash) else of(r, &no_hash);
    if (!plausible) return switch (r.uintLessThan(u8, 3)) {
        0 => of(r, &words),
        1 => of(r, &numbers),
        else => of(r, &bytes),
    };
    return switch (kind) {
        .hash => unreachable,
        .text => of(r, &words),
        .number => of(r, &numbers),
        .flag => of(r, &.{ "true", "false", "TRUE", "2", "-1", "", "yes" }),
        .path => of(r, &paths),
        .address => of(r, &addresses),
        .url => url(r, tracker, buf),
        .list => std.fmt.bufPrint(buf, "{s}|{s}", .{ of(r, &numbers), of(r, &numbers) }) catch unreachable,
    };
}

/// What the request was, for the list of operations.
pub fn send(client: *Client, r: std.Random, hash: ?[]const u8, tracker: [4]u8) []const u8 {
    const e = endpoints[r.uintLessThan(usize, endpoints.len)];
    var names: [12][]const u8 = undefined;
    var values: [12][]const u8 = undefined;
    var n: usize = 0;
    for (e.params) |p| {
        if (r.uintLessThan(u8, 12) == 0) continue;
        const copies: usize = if (r.uintLessThan(u8, 12) == 0) 2 else 1;
        for (0..copies) |_| if (n < names.len) {
            names[n] = p[0];
            const buf = gpa.alloc(u8, 10_000) catch @panic("OOM");
            values[n] = value(r, p[1], if (e.harmless) hash else null, tracker, buf);
            n += 1;
        };
    }
    var path: std.ArrayList(u8) = .empty;
    path.appendSlice(gpa, "/api/v2/") catch @panic("OOM");
    if (std.mem.indexOf(u8, e.path, "{s}")) |at| {
        path.appendSlice(gpa, e.path[0..at]) catch @panic("OOM");
        // The numbers of moves that exist are small.
        content.percent(&path, if (r.boolean()) of(r, numbers[7..]) else of(r, &words));
        path.appendSlice(gpa, e.path[at + 3 ..]) catch @panic("OOM");
    } else path.appendSlice(gpa, e.path) catch @panic("OOM");

    var call: client_mod.Call = .{ .method = if (e.post) "POST" else "GET", .path = undefined };
    const how = if (e.post) r.uintLessThan(u8, 4) else 0;
    var body: std.ArrayList(u8) = .empty;
    if (how == 3) {
        const line = "--simulatedboundary";
        call.content_type = "multipart/form-data; boundary=simulatedboundary";
        for (names[0..n], values[0..n]) |name, v| {
            body.print(gpa, line ++ "\r\nContent-Disposition: form-data; name=\"{s}\"\r\n\r\n{s}\r\n", .{ name, v }) catch @panic("OOM");
        }
        body.appendSlice(gpa, line ++ "--\r\n") catch @panic("OOM");
    } else {
        for (names[0..n], values[0..n], 0..) |name, v, i| {
            if (i > 0) body.append(gpa, '&') catch @panic("OOM");
            body.print(gpa, "{s}=", .{name}) catch @panic("OOM");
            content.percent(&body, v);
        }
    }
    // A POST may have its parameters in the query too.
    if (how == 0 and n > 0) {
        path.append(gpa, '?') catch @panic("OOM");
        path.appendSlice(gpa, body.items) catch @panic("OOM");
    } else call.body = body.items;
    call.path = path.items;
    client.call(call);
    client.world.count(.hostile_calls);
    return std.fmt.allocPrint(gpa, "{s} {s} {s}", .{ call.method, call.path[0..@min(300, call.path.len)], if (how == 0) "" else short(body.items) }) catch @panic("OOM");
}

fn short(text: []const u8) []const u8 {
    const out = gpa.dupe(u8, text[0..@min(300, text.len)]) catch @panic("OOM");
    for (out) |*c| if (!std.ascii.isPrint(c.*)) {
        c.* = '.';
    };
    return out;
}

/// Preferences that a run can bear for a moment.
const preferences = [_]struct { []const u8, Kind }{
    .{ "dl_limit", .number },         .{ "up_limit", .number },             .{ "max_ratio", .number },           .{ "max_ratio_act", .number },
    .{ "max_seeding_time", .number }, .{ "max_active_downloads", .number }, .{ "max_active_uploads", .number },  .{ "max_active_torrents", .number },
    .{ "banned_IPs", .address },      .{ "listen_port", .number },          .{ "save_path", .path },             .{ "web_seed_max_request_bytes", .number },
    .{ "max_ratio_enabled", .text },  .{ "queueing_enabled", .text },       .{ "transport_disposition", .text }, .{ "dht", .text },
};

/// Set one preference to nonsense and read all of them. `undo` has to follow.
pub fn setPreference(client: *Client, r: std.Random) []const u8 {
    const name, const kind = preferences[r.uintLessThan(usize, preferences.len)];
    const v = switch (kind) {
        .number => of(r, &numbers),
        .address => of(r, &addresses),
        .path => of(r, &paths),
        else => of(r, &words),
    };
    var body: std.ArrayList(u8) = .empty;
    var json: std.ArrayList(u8) = .empty;
    const how = r.uintLessThan(u8, 3);
    if (how == 0) {
        body.print(gpa, "{s}=", .{name}) catch @panic("OOM");
        content.percent(&body, v);
    } else {
        // As a JSON string, or as it is, which may be a number or no JSON at all.
        if (how == 1) json.print(gpa, "{{\"{s}\":{f}}}", .{ name, std.json.fmt(v, .{}) }) catch @panic("OOM") else json.print(gpa, "{{\"{s}\":{s}}}", .{ name, v }) catch @panic("OOM");
        body.appendSlice(gpa, "json=") catch @panic("OOM");
        content.percent(&body, json.items);
    }
    client.call(.{ .method = "POST", .path = "/api/v2/app/setPreferences", .body = body.items });
    client.call(.{ .method = "GET", .path = "/api/v2/app/preferences" });
    client.world.count(.hostile_calls);
    return std.fmt.allocPrint(gpa, "setPreferences {s}", .{short(body.items)}) catch @panic("OOM");
}

/// Back to what the model expects.
pub fn undo(client: *Client, queueing: bool) void {
    client.post("/api/v2/app/setPreferences", "json={{\"save_path\":{f},\"listen_port\":{d},\"dl_limit\":0,\"up_limit\":0,\"max_ratio\":-1,\"max_ratio_act\":0,\"max_seeding_time\":-1,\"max_active_downloads\":2,\"max_active_uploads\":2,\"max_active_torrents\":-1,\"banned_IPs\":\"\",\"max_ratio_enabled\":false,\"queueing_enabled\":{}}}", .{ std.json.fmt(daemon_mod.save_root, .{}), daemon_mod.peer_port, queueing });
    client.post("/api/v2/torrents/setDownloadLimit", "hashes=all&limit=0", .{});
    client.post("/api/v2/torrents/setShareLimits", "hashes=all&ratioLimit=-1&seedingTimeLimit=-1&inactiveSeedingTimeLimit=-1", .{});
}

pub fn undoFiles(client: *Client, t: *const content.Torrent) void {
    var body: std.ArrayList(u8) = .empty;
    body.print(gpa, "hash={s}&priority=1&id=", .{&t.hex}) catch @panic("OOM");
    for (0..t.files.len) |i| body.print(gpa, "{s}{d}", .{ if (i == 0) "" else "%7C", i }) catch @panic("OOM");
    client.call(.{ .method = "POST", .path = "/api/v2/torrents/filePrio", .body = body.items });
}

// ── Torrent files ───────────────────────────────────────────

/// All of these torrents belong below this folder.
pub const crafted_root = "/data/crafted";

fn string(out: *std.ArrayList(u8), s: []const u8) void {
    out.print(gpa, "{d}:{s}", .{ s.len, s }) catch @panic("OOM");
}

/// Upload a .torrent file with one or two strange fields. Returns the hash
/// that it has if the daemon takes it.
pub fn upload(client: *Client, r: std.Random, tracker: [4]u8, foreign: []const u8) [40]u8 {
    const names = [_][]const u8{ "..", ".", "", "/evil", "../keep", "a/../../../evil", "a/b", "\x00", "a\x00b", "con\r\nb", comptime times("x", 256), "\xff\xfe", "~", "a\\..\\b", "..\x00" };
    const ints = [_][]const u8{ "0", "-1", "1", "16384", "9223372036854775807", "9223372036854775808", "18446744073709551615", "-9223372036854775808", "-0", "", "007", "4611686018427387904", "99999999999" };
    const keys = [_][]const u8{ "", "comment", "created by", "encoding", "url-list", "nodes" };
    const odd_name = r.boolean();
    const odd_length = r.uintLessThan(u8, 3) == 0;
    const odd_piece = r.uintLessThan(u8, 4) == 0;
    const strange = if (r.uintLessThan(u8, 4) == 0) foreign else of(r, &names);
    const length = if (odd_length) of(r, &ints) else "20000";
    const piece_length = if (odd_piece) of(r, &ints) else "16384";
    var info: std.ArrayList(u8) = .empty;
    info.append(gpa, 'd') catch @panic("OOM");
    const multi = r.boolean();
    if (multi) {
        info.print(gpa, "5:filesld6:lengthi{s}e4:pathl", .{length}) catch @panic("OOM");
        if (r.boolean()) string(&info, "folder");
        if (odd_name) string(&info, strange);
        if (r.uintLessThan(u8, 8) != 0) string(&info, "file");
        info.appendSlice(gpa, "eee") catch @panic("OOM");
    } else info.print(gpa, "6:lengthi{s}e", .{length}) catch @panic("OOM");
    string(&info, "name");
    if (odd_name and (!multi or r.boolean())) string(&info, strange) else string(&info, "crafted");
    info.print(gpa, "12:piece lengthi{s}e", .{piece_length}) catch @panic("OOM");
    const hashes = if (r.uintLessThan(u8, 6) == 0) r.uintLessThan(usize, 50) else 40;
    info.print(gpa, "6:pieces{d}:", .{hashes}) catch @panic("OOM");
    info.appendNTimes(gpa, 'h', hashes) catch @panic("OOM");
    if (r.uintLessThan(u8, 4) == 0) info.print(gpa, "7:privatei{s}e", .{of(r, &ints)}) catch @panic("OOM");
    info.append(gpa, 'e') catch @panic("OOM");
    var hash: [20]u8 = undefined;
    std.crypto.hash.Sha1.hash(info.items, &hash, .{});

    var file: std.ArrayList(u8) = .empty;
    file.append(gpa, 'd') catch @panic("OOM");
    var buf: [10_000]u8 = undefined;
    string(&file, "announce");
    string(&file, url(r, tracker, &buf));
    for (keys[1..]) |key| if (r.uintLessThan(u8, 3) == 0) {
        string(&file, key);
        if (r.uintLessThan(u8, 6) == 0) file.print(gpa, "i{s}e", .{of(r, &ints)}) catch @panic("OOM") else string(&file, of(r, &words));
    };
    string(&file, "info");
    file.appendSlice(gpa, info.items) catch @panic("OOM");
    file.append(gpa, 'e') catch @panic("OOM");
    if (r.uintLessThan(u8, 6) == 0) file.shrinkRetainingCapacity(r.uintLessThan(usize, file.items.len));

    const line = "--simulatedboundary";
    var body: std.ArrayList(u8) = .empty;
    body.appendSlice(gpa, line ++ "\r\nContent-Disposition: form-data; name=\"savepath\"\r\n\r\n" ++ crafted_root ++ "\r\n") catch @panic("OOM");
    body.appendSlice(gpa, line ++ "\r\nContent-Disposition: form-data; name=\"torrents\"; filename=\"t.torrent\"\r\n\r\n") catch @panic("OOM");
    body.appendSlice(gpa, file.items) catch @panic("OOM");
    body.appendSlice(gpa, "\r\n" ++ line ++ "--\r\n") catch @panic("OOM");
    client.call(.{ .method = "POST", .path = "/api/v2/torrents/add", .content_type = "multipart/form-data; boundary=simulatedboundary", .body = body.items });
    client.world.count(.crafted_torrents);
    return std.fmt.bytesToHex(hash, .lower);
}
