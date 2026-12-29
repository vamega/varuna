//! The parts of qBittorrent's WebAPI that the client uses, without any I/O:
//! building request bodies and decoding answers.
const std = @import("std");

const settings = @import("settings.zig");

const Allocator = std.mem.Allocator;

pub const Hash = [40]u8;

/// Changed fields of one torrent. qBittorrent leaves out unchanged fields.
pub const TorrentPatch = struct {
    name: ?[]const u8 = null,
    state: ?[]const u8 = null,
    /// varuna only: why the state is "error".
    error_msg: ?[]const u8 = null,
    size: ?i64 = null,
    total_size: ?i64 = null,
    progress: ?f64 = null,
    dlspeed: ?i64 = null,
    upspeed: ?i64 = null,
    num_seeds: ?i64 = null,
    num_leechs: ?i64 = null,
    eta: ?i64 = null,
    ratio: ?f64 = null,
    priority: ?i64 = null,
    force_start: ?bool = null,
    super_seeding: ?bool = null,
    ratio_limit: ?f64 = null,
    seeding_time_limit: ?i64 = null,
    inactive_seeding_time_limit: ?i64 = null,
    share_limit_action: ?[]const u8 = null,
    added_on: ?i64 = null,
    amount_left: ?i64 = null,
    downloaded: ?i64 = null,
    uploaded: ?i64 = null,
    dl_limit: ?i64 = null,
    up_limit: ?i64 = null,
    category: ?[]const u8 = null,
    tags: ?[]const u8 = null,
    tracker: ?[]const u8 = null,
    save_path: ?[]const u8 = null,
};

pub const Maindata = struct {
    rid: i64 = 0,
    full_update: bool = false,
    torrents: std.json.ArrayHashMap(TorrentPatch) = .{},
    torrents_removed: []const []const u8 = &.{},
    categories: std.json.ArrayHashMap(std.json.Value) = .{},
    categories_removed: []const []const u8 = &.{},
    tags: []const []const u8 = &.{},
    tags_removed: []const []const u8 = &.{},
    server_state: ServerState = .{},
};

pub const ServerState = struct {
    dl_info_speed: ?i64 = null,
    up_info_speed: ?i64 = null,
    dl_rate_limit: ?i64 = null,
    up_rate_limit: ?i64 = null,
    dht_nodes: ?i64 = null,
    free_space_on_disk: ?i64 = null,
    queueing: ?bool = null,
    connection_status: ?[]const u8 = null,
};

pub const Properties = struct {
    save_path: []const u8 = "",
    creation_date: i64 = -1,
    piece_size: i64 = -1,
    comment: []const u8 = "",
    created_by: []const u8 = "",
    total_size: i64 = -1,
    pieces_have: i64 = -1,
    pieces_num: i64 = -1,
    dl_speed_avg: i64 = -1,
    up_speed_avg: i64 = -1,
    time_elapsed: i64 = -1,
    seeding_time: i64 = -1,
    nb_connections: i64 = 0,
    peers_total: i64 = 0,
    seeds_total: i64 = 0,
    addition_date: i64 = -1,
    completion_date: i64 = -1,
    total_wasted: i64 = 0,
    share_ratio: f64 = 0,
    share_limit_action: []const u8 = "Default",
};

pub const File = struct {
    index: u32 = 0,
    name: []const u8 = "",
    size: i64 = 0,
    progress: f64 = 0,
    priority: i64 = 1,
};

pub const Tracker = struct {
    url: []const u8 = "",
    tier: i64 = 0,
    status: i64 = 0,
    num_peers: i64 = -1,
    num_seeds: i64 = -1,
    num_leeches: i64 = -1,
    msg: []const u8 = "",
};

pub const Peer = struct {
    ip: []const u8 = "",
    port: i64 = 0,
    client: []const u8 = "",
    flags: []const u8 = "",
    progress: f64 = 0,
    dl_speed: i64 = 0,
    up_speed: i64 = 0,
    downloaded: i64 = 0,
    uploaded: i64 = 0,
};

pub const Kind = enum {
    login,
    sync,
    general,
    files,
    trackers,
    peers,
    action,
    preferences,
    set_preferences,
    export_torrent,
    magnet,
    warnings,
    delete_preview,
    move_preview,

    pub fn is_user_action(self: Kind) bool {
        return self == .action or self == .export_torrent or self == .magnet;
    }

    pub fn is_varuna_extension(self: Kind) bool {
        return self == .warnings or self == .delete_preview or self == .move_preview;
    }
};

pub const Warning = struct {
    code: []const u8 = "",
    severity: []const u8 = "warning",
    message: []const u8 = "",
    action: []const u8 = "",
};

pub const WarningDns = struct {
    backend: []const u8 = "",
    binding_enforced: bool = true,
    bind_device: []const u8 = "",
    bind_address: []const u8 = "",
};

pub const WarningFilePool = struct {
    open: u64 = 0,
    limit: u64 = 0,
    waiting: u64 = 0,
};

pub const Warnings = struct {
    dns: WarningDns = .{},
    file_pool: WarningFilePool = .{},
    warnings: []const Warning = &.{},
};

pub const NamedOwner = struct {
    hash: []const u8 = "",
    name: []const u8 = "",
};

pub const BlockedTorrent = struct {
    hash: []const u8 = "",
    name: []const u8 = "",
    reason: []const u8 = "",
};

pub const DeletePreviewFile = struct {
    path: []const u8 = "",
    size: i64 = 0,
    torrent_hash: []const u8 = "",
    torrent_name: []const u8 = "",
};

pub const DeletePreviewKeep = struct {
    path: []const u8 = "",
    size: i64 = 0,
    reason: []const u8 = "",
    other_owners: []const NamedOwner = &.{},
};

pub const DeletePreview = struct {
    selected_count: usize = 0,
    blocked: []const BlockedTorrent = &.{},
    will_delete: []const DeletePreviewFile = &.{},
    will_delete_count: usize = 0,
    will_delete_bytes: i64 = 0,
    will_keep: []const DeletePreviewKeep = &.{},
    will_keep_count: usize = 0,
    will_keep_bytes: i64 = 0,
};

pub const MoveIssue = struct {
    path: []const u8 = "",
    size: i64 = 0,
    reason: []const u8 = "",
    other_owners: []const NamedOwner = &.{},
};

pub const MovePreview = struct {
    hash: []const u8 = "",
    name: []const u8 = "",
    source: []const u8 = "",
    destination: []const u8 = "",
    same_destination: bool = false,
    file_count: usize = 0,
    total_bytes: i64 = 0,
    can_move: bool = true,
    reason: []const u8 = "",
    conflicts: []const MoveIssue = &.{},
    conflict_count: usize = 0,
    shared_sources: []const MoveIssue = &.{},
    shared_source_count: usize = 0,
};

pub const Magnet = struct {
    hash: []const u8,
    magnet_uri: []const u8 = "",
};

pub const Request = struct {
    kind: Kind,
    /// Owns every string below.
    arena: std.heap.ArenaAllocator.State = .{},
    method: enum { GET, POST } = .GET,
    path: []const u8,
    /// Tried when `path` answers 404. varuna and older qBittorrent versions
    /// use other names for some actions.
    old_path: ?[]const u8 = null,
    body: []const u8 = "",
    /// A torrent file to send. Its form fields are in `fields`, not in `body`.
    file: ?[]const u8 = null,
    export_path: ?[]const u8 = null,
    fields: []const Field = &.{},
    hash: Hash = @splat('0'),
    settings_id: u64 = 0,
    tag: u64 = 0,
    /// Shown when an action succeeds.
    note: []const u8 = "",

    pub fn deinit(self: Request, gpa: Allocator) void {
        self.arena.promote(gpa).deinit();
    }
};

pub const Field = struct { name: []const u8, value: []const u8 };

pub const Result = union(enum) {
    login_ok,
    login_failed: []const u8,
    warnings: Warnings,
    delete_preview: DeletePreview,
    move_preview: MovePreview,
    sync: Maindata,
    general: Properties,
    files: []const File,
    trackers: []const Tracker,
    peers: []const Peer,
    preferences: settings.Values,
    magnet: Magnet,
    done,
    /// The daemon wants a login.
    denied,
    /// The daemon answered, but not with success.
    refused: []const u8,
    /// No answer.
    offline: []const u8,
    /// A Varuna extension that this daemon does not provide.
    unsupported,
};

pub const Response = struct {
    request: Request,
    /// Owns the data in `result`.
    arena: std.heap.ArenaAllocator.State = .{},
    result: Result,

    pub fn deinit(self: Response, gpa: Allocator) void {
        self.request.deinit(gpa);
        self.arena.promote(gpa).deinit();
    }
};

/// Turns an HTTP answer into a result. Memory comes from `arena`.
pub fn decode(arena: Allocator, kind: Kind, status: u16, body: []const u8) Allocator.Error!Result {
    const ok = status >= 200 and status < 300;
    if (kind == .login) {
        if (ok and !std.mem.startsWith(u8, body, "Fail")) return .login_ok;
        if (ok or status == 401) return .{ .login_failed = "Wrong user name or password." };
        return .{ .login_failed = try message(arena, status, body) };
    }
    if (status == 401 or status == 403) return .denied;
    if (!ok) {
        if (status == 404 and kind.is_varuna_extension()) return .unsupported;
        return .{ .refused = try message(arena, status, body) };
    }
    // Older replies say Fails. with 200; 5.3.2 uses HTTP 409.
    if (kind == .action and std.mem.eql(u8, body, "Fails.")) return .{ .refused = "nothing was added; the daemon may have the torrent already" };
    return parse(arena, kind, body) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => .{ .refused = try std.fmt.allocPrint(arena, "the {t} answer is not valid ({t})", .{ kind, err }) },
    };
}

fn parse(arena: Allocator, kind: Kind, body: []const u8) !Result {
    const options: std.json.ParseOptions = .{ .ignore_unknown_fields = true, .allocate = .alloc_always };
    return switch (kind) {
        .login, .action, .set_preferences => .done,
        .warnings => .{ .warnings = try std.json.parseFromSliceLeaky(Warnings, arena, body, options) },
        .delete_preview => .{ .delete_preview = try std.json.parseFromSliceLeaky(DeletePreview, arena, body, options) },
        .move_preview => .{ .move_preview = try std.json.parseFromSliceLeaky(MovePreview, arena, body, options) },
        .export_torrent => if (body.len > 0 and body[0] == 'd') .done else .{ .refused = "The daemon did not return a .torrent file." },
        .magnet => blk: {
            const rows = try std.json.parseFromSliceLeaky([]const Magnet, arena, body, options);
            if (rows.len != 1) break :blk .{ .refused = "The daemon did not return the selected torrent." };
            const uri = rows[0].magnet_uri;
            if (!std.mem.startsWith(u8, uri, "magnet:?xt=")) break :blk .{ .refused = "The daemon did not return a magnet link." };
            for (uri) |c| if (std.ascii.isControl(c)) break :blk .{ .refused = "The magnet link contains a control character." };
            break :blk .{ .magnet = rows[0] };
        },
        .preferences => .{ .preferences = try settings.Values.parse(arena, body) },
        .sync => .{ .sync = try std.json.parseFromSliceLeaky(Maindata, arena, body, options) },
        .general => .{ .general = try std.json.parseFromSliceLeaky(Properties, arena, body, options) },
        .files => .{ .files = try std.json.parseFromSliceLeaky([]const File, arena, body, options) },
        .trackers => .{ .trackers = try std.json.parseFromSliceLeaky([]const Tracker, arena, body, options) },
        .peers => blk: {
            const Peers = struct { peers: std.json.ArrayHashMap(Peer) = .{} };
            const p = try std.json.parseFromSliceLeaky(Peers, arena, body, options);
            break :blk .{ .peers = p.peers.map.values() };
        },
    };
}

fn message(arena: Allocator, status: u16, body: []const u8) Allocator.Error![]const u8 {
    const E = struct { @"error": []const u8 };
    const text = if (std.json.parseFromSliceLeaky(E, arena, body, .{ .ignore_unknown_fields = true, .allocate = .alloc_always })) |e|
        e.@"error"
    else |_|
        std.mem.trim(u8, body[0..@min(body.len, 160)], " \r\n");
    if (text.len == 0) return std.fmt.allocPrint(arena, "HTTP {d}", .{status});
    return std.fmt.allocPrint(arena, "HTTP {d}: {s}", .{ status, text });
}

/// application/x-www-form-urlencoded
pub fn form(arena: Allocator, fields: []const Field) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (fields, 0..) |f, i| {
        if (i > 0) try out.append(arena, '&');
        try out.appendSlice(arena, f.name);
        try out.append(arena, '=');
        for (f.value) |c| switch (c) {
            'a'...'z', 'A'...'Z', '0'...'9', '-', '_', '.', '~' => try out.append(arena, c),
            else => try out.print(arena, "%{X:0>2}", .{c}),
        };
    }
    return out.items;
}

pub const Multipart = struct { content_type: []const u8, body: []const u8 };

/// multipart/form-data with one torrent file.
pub fn multipart(arena: Allocator, fields: []const Field, file_name: []const u8, data: []const u8) Allocator.Error!Multipart {
    var boundary: []const u8 = "varuna-tui-0";
    var n: usize = 0;
    while (contains(boundary, fields, data)) : (n += 1)
        boundary = try std.fmt.allocPrint(arena, "varuna-tui-{d}", .{n});

    var out: std.ArrayList(u8) = .empty;
    for (fields) |f| {
        try out.print(arena, "--{s}\r\nContent-Disposition: form-data; name=\"{s}\"\r\n\r\n{s}\r\n", .{ boundary, f.name, f.value });
    }
    try out.print(arena, "--{s}\r\nContent-Disposition: form-data; name=\"torrents\"; filename=\"", .{boundary});
    for (file_name) |c| try out.append(arena, if (c < 0x20 or c == '"' or c == '\\') '_' else c);
    try out.appendSlice(arena, "\"\r\nContent-Type: application/x-bittorrent\r\n\r\n");
    try out.appendSlice(arena, data);
    try out.print(arena, "\r\n--{s}--\r\n", .{boundary});
    return .{
        .content_type = try std.fmt.allocPrint(arena, "multipart/form-data; boundary={s}", .{boundary}),
        .body = out.items,
    };
}

fn contains(boundary: []const u8, fields: []const Field, data: []const u8) bool {
    if (std.mem.indexOf(u8, data, boundary) != null) return true;
    for (fields) |f| if (std.mem.indexOf(u8, f.value, boundary) != null) return true;
    return false;
}

const testing = std.testing;

test "decode: login" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expect(try decode(a, .login, 200, "Ok.") == .login_ok);
    try testing.expect(try decode(a, .login, 204, "") == .login_ok);
    try testing.expect(try decode(a, .login, 200, "Fails.") == .login_failed);
    try testing.expect(try decode(a, .action, 200, "Fails.") == .refused);
    try testing.expect(try decode(a, .action, 409, "Conflict") == .refused);
    try testing.expect(try decode(a, .login, 401, "") == .login_failed);
    const banned = try decode(a, .login, 403, "Your IP is banned");
    try testing.expectEqualStrings("HTTP 403: Your IP is banned", banned.login_failed);
}

test "decode: an add action accepts legacy and 5.3.2 replies" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expect(try decode(a, .action, 200, "Ok.") == .done);
    try testing.expect(try decode(a, .action, 200,
        \\{"added_torrent_ids":["aa"],"failure_count":0,"pending_count":0,"success_count":1}
    ) == .done);
    try testing.expect(try decode(a, .action, 202,
        \\{"added_torrent_ids":[],"failure_count":0,"pending_count":1,"success_count":0}
    ) == .done);
    try testing.expect(try decode(a, .action, 204, "") == .done);
    try testing.expect(try decode(a, .action, 409, "Conflict") == .refused);
}

test "decode: a bad answer is an error, not a crash" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expect(try decode(a, .sync, 200, "<html>") == .refused);
    try testing.expect(try decode(a, .sync, 403, "Forbidden") == .denied);
    const r = try decode(a, .action, 404, "{\"error\":\"TorrentNotFound\"}");
    try testing.expectEqualStrings("HTTP 404: TorrentNotFound", r.refused);
}

test "decode: partial torrents and unknown fields" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const r = try decode(arena.allocator(), .sync, 200,
        \\{"rid":7,"torrents":{"aa":{"progress":1,"new_field":[1]}},"trackers":{"x":["y"]},
        \\ "server_state":{"dl_info_speed":5,"free_space_on_disk":10,"zzz":null}}
    );
    const t = r.sync.torrents.map.get("aa").?;
    try testing.expectEqual(@as(?f64, 1), t.progress);
    try testing.expectEqual(null, t.name);
    try testing.expectEqual(@as(i64, 7), r.sync.rid);
}

test "form encodes everything that is not unreserved" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    try testing.expectEqualStrings("a=x%26y%20%C3%A9&b=1", try form(arena.allocator(), &.{
        .{ .name = "a", .value = "x&y é" },
        .{ .name = "b", .value = "1" },
    }));
}

test "multipart picks a boundary that the data does not contain" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const m = try multipart(arena.allocator(), &.{.{ .name = "category", .value = "tv" }}, "a\"b.torrent", "x varuna-tui-0 y");
    try testing.expectEqualStrings("multipart/form-data; boundary=varuna-tui-1", m.content_type);
    try testing.expect(std.mem.indexOf(u8, m.body, "filename=\"a_b.torrent\"") != null);
}
