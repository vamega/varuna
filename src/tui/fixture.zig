//! An imitation of the daemon that lives in memory: a fixed set of torrents for
//! snapshots and demonstrations, and a record of the actions that it was asked
//! to do.
const std = @import("std");
const api = @import("api.zig");

const Allocator = std.mem.Allocator;
const ShareLimitAction = @import("varuna").share_limit_action.ShareLimitAction;

const T = struct {
    name: []const u8,
    state: []const u8,
    size: i64,
    progress: f64 = 1,
    down: i64 = 0,
    up: i64 = 0,
    seeds: i64 = 0,
    peers: i64 = 0,
    eta: i64 = 8640000,
    ratio: f64 = 0,
    category: []const u8 = "",
    tags: []const u8 = "",
    tracker: []const u8 = "https://torrent.ubuntu.com/announce",
    dl_limit: i64 = 0,
    super_seeding: bool = false,
    ratio_limit: f64 = -2,
    seeding_time_limit: i64 = -2,
    inactive_seeding_time_limit: i64 = -2,
    share_limit_action: ShareLimitAction = .default,
};

const mib = 1 << 20;
const gib = 1 << 30;

const torrents = [_]T{
    .{ .name = "ubuntu-26.10-desktop-amd64.iso", .state = "downloading", .size = 6 * gib, .progress = 0.423, .down = 12 * mib + 300000, .up = 400 * 1024, .seeds = 81, .peers = 12, .eta = 312, .ratio = 0.05, .category = "linux", .tags = "iso, lts" },
    .{ .name = "debian-13.2.0-amd64-netinst.iso", .state = "uploading", .size = 780 * mib, .up = 2 * mib, .seeds = 402, .peers = 7, .ratio = 3.41, .category = "linux", .tags = "iso", .tracker = "http://bttracker.debian.org:6969/announce" },
    .{ .name = "archlinux-2026.12.01-x86_64.iso", .state = "stalledUP", .size = 1200 * mib, .seeds = 230, .ratio = 12.8, .category = "linux", .tags = "iso", .ratio_limit = 2.5, .seeding_time_limit = 90, .inactive_seeding_time_limit = 30, .share_limit_action = .remove_with_content },
    .{ .name = "fedora-workstation-43-x86_64", .state = "pausedDL", .size = 2300 * mib, .progress = 0.12, .seeds = 40, .peers = 3, .category = "linux" },
    .{ .name = "日本語のとても長い名前のファイル第一巻から第十二巻まで完全収録版.mkv", .state = "stalledDL", .size = 4 * gib + 300 * mib, .progress = 0.07, .seeds = 1, .eta = 8640000, .category = "video", .tracker = "udp://tracker.example.jp:1337/announce" },
    .{ .name = "Big Buck Bunny (2008) [1080p] 🐰 Director's cut", .state = "uploading", .size = 928 * mib, .up = 31 * 1024, .seeds = 65, .peers = 4, .ratio = 1.02, .category = "video", .tags = "cc", .super_seeding = true },
    // A stranger chose this name.
    .{ .name = "evil\x1b[2J\x1b]0;owned\x07\u{9b}31m name \u{202e}gpj.exe", .state = "metaDL", .size = 0, .progress = 0, .tracker = "http://bad.example\x1b[31m/announce" },
    .{ .name = "librivox-war-and-peace-complete-audiobook-64kbps-mp3-all-chapters-with-cover-and-notes", .state = "pausedUP", .size = 1700 * mib, .ratio = 0.98, .seeds = 12, .category = "audio", .tags = "books" },
    .{ .name = "wikipedia_en_all_maxi_2026-11.zim", .state = "checkingDL", .size = 118 * gib, .progress = 0.66, .category = "archive" },
    .{ .name = "openstreetmap-planet-261201.osm.pbf", .state = "downloading", .size = 84 * gib, .progress = 0.913, .down = 3 * mib, .up = 1 * mib, .seeds = 22, .peers = 31, .eta = 2 * 3600 + 420, .ratio = 0.44, .category = "archive", .dl_limit = 4 * mib, .tracker = "https://planet.openstreetmap.org/announce" },
    .{ .name = "blender-open-movies-collection", .state = "missingFiles", .size = 32 * gib, .progress = 0.4, .category = "video", .tags = "cc" },
    .{ .name = "nixos-26.11-x86_64-linux.iso", .state = "queuedDL", .size = 3 * gib, .progress = 0, .category = "linux", .tags = "iso" },
};

pub const properties =
    \\{"save_path":"/srv/torrents/linux","creation_date":1790000000,"piece_size":1048576,"comment":"Ubuntu CD releases.ubuntu.com","created_by":"mktorrent 1.1","pieces_have":2598,"pieces_num":6144,"nb_connections":12,"peers_total":93,"seeds_total":81,"addition_date":1796000000,"completion_date":-1,"total_wasted":65536,"share_ratio":0.05}
;
pub const files =
    \\[{"index":0,"name":"collection/Elephants Dream.mkv","size":815000000,"progress":1,"priority":1},
    \\{"index":1,"name":"collection/Sintel 4K.mkv","size":5130000000,"progress":0.52,"priority":7},
    \\{"index":2,"name":"collection/extras/日本語字幕.srt","size":91000,"progress":0,"priority":1},
    \\{"index":3,"name":"collection/extras/\u001b[31mtrailer.mov","size":64000000,"progress":0,"priority":0},
    \\{"index":4,"name":"collection/README.txt","size":2100,"progress":1,"priority":6}]
;
pub const trackers =
    \\[{"url":"** [DHT] **","tier":-1,"status":2,"num_seeds":4,"num_peers":9,"msg":""},
    \\{"url":"https://torrent.ubuntu.com/announce","status":2,"num_seeds":81,"num_peers":12,"msg":""},
    \\{"url":"udp://tracker.example.org:1337/announce","status":4,"num_seeds":-1,"num_peers":-1,"msg":"Connection timed out"}]
;
pub const peers =
    \\{"rid":1,"full_update":true,"peers":{
    \\"203.0.113.9:51413":{"ip":"203.0.113.9","port":51413,"client":"qBittorrent/5.1.2","flags":"D E","progress":1,"dl_speed":4300000,"up_speed":0},
    \\"198.51.100.23:6881":{"ip":"198.51.100.23","port":6881,"client":"Transmission 4.0.6","flags":"D U X","progress":0.83,"dl_speed":910000,"up_speed":120000},
    \\"[2001:db8::7]:6881":{"ip":"2001:db8::7","port":6881,"client":"bad\u001b[5mclient","flags":"u","progress":0.02,"dl_speed":0,"up_speed":31000}}}
;

const server_preferences =
    \\{"save_path":"/srv/torrents","temp_path":"/srv/incomplete","temp_path_enabled":true,"piece_cache_enabled":1,
    \\"auto_tmm_enabled":false,"torrent_changed_tmm_enabled":true,"category_changed_tmm_enabled":false,"save_path_changed_tmm_enabled":false,
    \\"dl_limit":20971520,"up_limit":0,"web_seed_max_request_bytes":16777216,
    \\"queueing_enabled":true,"max_active_downloads":5,"max_active_uploads":-1,"max_active_torrents":-1,
    \\"max_ratio_enabled":false,"max_ratio":2.5,"max_ratio_act":0,"max_seeding_time_enabled":true,"max_seeding_time":720,
    \\"max_inactive_seeding_time_enabled":true,"max_inactive_seeding_time":180,
    \\"listen_port":51413,"current_network_interface":"","current_interface_address":"","max_connec":500,"max_connec_per_torrent":100,
    \\"dht":true,"pex":true,"banned_IPs":"192.0.2.10\n2001:db8::/48","upnp":true,"encryption":0,
    \\"outgoing_tcp":true,"outgoing_utp":true,"incoming_tcp":true,"incoming_utp":true,
    \\"enable_utp":true,"transport_disposition":15,"bittorrent_protocol":0}
;

/// As `src/io/disk_failure.zig` writes them.
pub const disk_full = "disk full: could not write /srv/torrents/blender-open-movies-collection/Sintel 4K.mkv (piece 384): NoSpaceLeft";
/// Too long for a small window, and the path holds an escape sequence.
pub const disk_gone = "storage unavailable: could not write /srv/torrents/blender-open-movies-collection/extras/\x1b[2J" ++
    "日本語の長い名前のフォルダ/second folder with a long name/third folder with an even longer name/scenes/making-of/Elephants Dream - Interviews with the Team (Director's Cut).mkv (piece 12345): StaleFileHandle after 3 retries";

pub const healthy_warnings =
    \\{"dns":{"backend":"c_ares","binding_enforced":true,"bind_device":"","bind_address":""},"file_pool":{"open":12,"limit":512,"waiting":0},"warnings":[]}
;
pub const sample_warnings =
    \\{"dns":{"backend":"c_ares","binding_enforced":true,"bind_device":"wg0","bind_address":""},"file_pool":{"open":512,"limit":512,"waiting":3},"warnings":[{"code":"network_binding_unavailable","severity":"critical","message":"Torrent network binding is unavailable (BindDeviceUnavailable); peers, trackers, web seeds and DHT cannot connect until it works again.","action":"Check network.bind_device and network.bind_address, and whether that interface or address is available."},{"code":"file_pool_pressure","severity":"warning","message":"The data file handle pool is full; 3 file request(s) are waiting for capacity.","action":"Increase storage.file_pool_size or reduce concurrent transfers."}]}
;
pub const preview_shared =
    \\{"selected_count":1,"blocked":[],"will_delete":[{"path":"/srv/torrents/main/unique.srt","size":1048576,"torrent_hash":"0000000000000000000000000000000000000001","torrent_name":"ubuntu-26.10-desktop-amd64.iso"}],"will_delete_count":1,"will_delete_bytes":1048576,"will_keep":[{"path":"/srv/torrents/main/shared.mkv","size":4194304,"reason":"shared","other_owners":[{"hash":"0000000000000000000000000000000000000002","name":"debian-13.2.0-amd64-netinst.iso"}]}],"will_keep_count":1,"will_keep_bytes":4194304}
;
pub const preview_move_conflict =
    \\{"hash":"0000000000000000000000000000000000000001","name":"ubuntu-26.10-desktop-amd64.iso","source":"/srv/torrents","destination":"/srv/movies","same_destination":false,"file_count":2,"total_bytes":2097152,"can_move":false,"reason":"destination_conflict","conflicts":[{"path":"/srv/movies/empty/ubuntu.iso","size":1048576,"reason":"owned_by_torrent","other_owners":[{"hash":"0000000000000000000000000000000000000002","name":"debian-13.2.0-amd64-netinst.iso"}]}],"conflict_count":1,"shared_sources":[],"shared_source_count":0}
;

pub const Daemon = struct {
    mode: Mode = .normal,
    password: []const u8 = "",
    signed_in: bool = false,
    /// Accepts the login and then refuses every request.
    forgetful: bool = false,
    /// More torrents than the fixed ones, for tests with long lists.
    extra: usize = 0,
    empty: bool = false,
    queueing: bool = true,
    /// The reason that the failed torrent gives. Null leaves the field out, as
    /// qBittorrent does.
    failure: ?[]const u8 = null,
    /// "path body" of every action, one per line.
    log: std.ArrayList(u8) = .empty,
    preference_overrides: std.json.ObjectMap = .{},
    preferences_arena: std.heap.ArenaAllocator.State = .{},
    warnings_body: ?[]const u8 = null,
    delete_preview_body: ?[]const u8 = null,
    move_preview_body: ?[]const u8 = null,
    /// Answer Varuna's extension endpoints with 404, like qBittorrent.
    unsupported_extensions: bool = false,

    pub fn deinit(self: *Daemon, gpa: Allocator) void {
        self.log.deinit(gpa);
        self.preferences_arena.promote(gpa).deinit();
    }

    pub const Mode = enum {
        normal,
        /// Nothing listens.
        down,
        /// Requests stay without an answer.
        silent,
    };

    /// Returns null when there is no answer yet.
    pub fn answer(self: *Daemon, gpa: Allocator, request: api.Request) Allocator.Error!?api.Response {
        if (self.mode == .silent) return null;
        var arena: std.heap.ArenaAllocator = .init(gpa);
        errdefer arena.deinit();
        const a = arena.allocator();
        const result: api.Result = blk: {
            if (self.mode == .down) break :blk .{ .offline = "connection refused" };
            if (request.kind == .login) {
                const wanted = try api.form(a, &.{.{ .name = "password", .value = self.password }});
                self.signed_in = std.mem.endsWith(u8, request.body, wanted);
                break :blk try api.decode(a, .login, 200, if (self.signed_in) "Ok." else "Fails.");
            }
            if (self.password.len > 0 and (!self.signed_in or self.forgetful)) break :blk try api.decode(a, request.kind, 403, "Forbidden");
            if (self.unsupported_extensions and request.kind.is_varuna_extension())
                break :blk try api.decode(a, request.kind, 404, "{\"error\":\"not found\"}");
            const body: []const u8 = switch (request.kind) {
                .login => unreachable,
                .warnings => self.warnings_body orelse healthy_warnings,
                .delete_preview => self.delete_preview_body orelse try self.defaultDeletePreview(a, request.body),
                .move_preview => self.move_preview_body orelse try self.defaultMovePreview(a, request.body),
                .sync => try self.maindata(a),
                .general => properties,
                .files => files,
                .trackers => trackers,
                .peers => peers,
                .magnet => magnet: {
                    try self.log.print(gpa, "{s}\n", .{request.path["/api/v2/".len..]});
                    break :magnet try std.fmt.allocPrint(
                        a,
                        "[{{\"hash\":\"{s}\",\"magnet_uri\":\"magnet:?xt=urn:btih:{s}&dn=Example&tr=https%3A%2F%2Ftracker.example%2Fannounce\"}}]",
                        .{ request.hash, request.hash },
                    );
                },
                .export_torrent => export_torrent: {
                    try self.log.print(gpa, "{s} file={s}\n", .{ request.path["/api/v2/".len..], request.export_path.? });
                    break :export_torrent "d4:infodee";
                },
                .preferences => preferences: {
                    if (self.preference_overrides.count() == 0) break :preferences server_preferences;
                    var body = std.json.parseFromSliceLeaky(std.json.Value, a, server_preferences, .{}) catch |err| switch (err) {
                        error.OutOfMemory => return error.OutOfMemory,
                        else => unreachable,
                    };
                    var it = self.preference_overrides.iterator();
                    while (it.next()) |entry| try body.object.put(a, entry.key_ptr.*, entry.value_ptr.*);
                    break :preferences try std.json.Stringify.valueAlloc(a, body, .{});
                },
                .set_preferences => save: {
                    try self.applyPreferences(gpa, request.body);
                    try self.log.print(gpa, "app/setPreferences {s}\n", .{request.body});
                    break :save "Ok.";
                },
                .action => action: {
                    try self.log.print(gpa, "{s} {s}", .{ request.path["/api/v2/".len..], request.body });
                    if (request.file) |f| {
                        try self.log.print(gpa, "file={s}", .{f});
                        for (request.fields) |x| try self.log.print(gpa, " {s}={s}", .{ x.name, x.value });
                    }
                    try self.log.append(gpa, '\n');
                    break :action "Ok.";
                },
            };
            break :blk try api.decode(a, request.kind, 200, body);
        };
        return .{ .request = request, .arena = arena.state, .result = result };
    }

    fn formValue(a: Allocator, body: []const u8, key: []const u8) Allocator.Error!?[]const u8 {
        var parts = std.mem.splitScalar(u8, body, '&');
        while (parts.next()) |part| {
            const eq = std.mem.indexOfScalar(u8, part, '=') orelse continue;
            if (!std.mem.eql(u8, part[0..eq], key)) continue;
            const raw = try a.dupe(u8, part[eq + 1 ..]);
            return std.Uri.percentDecodeInPlace(raw);
        }
        return null;
    }

    fn torrentByHash(hash: []const u8) ?struct { t: T, hash: []const u8 } {
        const number = std.fmt.parseInt(u64, hash, 16) catch return null;
        if (number == 0) return null;
        const index: usize = @intCast(number - 1);
        return .{ .t = torrents[index % torrents.len], .hash = hash };
    }

    fn defaultDeletePreview(self: *const Daemon, a: Allocator, body: []const u8) Allocator.Error![]const u8 {
        _ = self;
        const hashes = (try formValue(a, body, "hashes")) orelse "all";
        var entries: std.ArrayList(api.DeletePreviewFile) = .empty;
        var total: i64 = 0;
        var count: usize = 0;
        if (std.mem.eql(u8, hashes, "all")) {
            for (torrents, 0..) |t, i| {
                count += 1;
                total +|= @intCast(@max(0, t.size));
                if (entries.items.len < 200) try entries.append(a, .{
                    .path = try std.fmt.allocPrint(a, "/srv/torrents/{s}", .{t.name}),
                    .size = t.size,
                    .torrent_hash = try std.fmt.allocPrint(a, "{x:0>40}", .{i + 1}),
                    .torrent_name = t.name,
                });
            }
        } else {
            var parts = std.mem.splitScalar(u8, hashes, '|');
            while (parts.next()) |hash| {
                if (hash.len != 40) continue;
                const found = torrentByHash(hash) orelse continue;
                count += 1;
                total +|= @intCast(@max(0, found.t.size));
                if (entries.items.len < 200) try entries.append(a, .{
                    .path = try std.fmt.allocPrint(a, "/srv/torrents/{s}", .{found.t.name}),
                    .size = found.t.size,
                    .torrent_hash = found.hash,
                    .torrent_name = found.t.name,
                });
            }
        }
        const preview: api.DeletePreview = .{
            .selected_count = count,
            .will_delete = entries.items,
            .will_delete_count = count,
            .will_delete_bytes = total,
        };
        return std.json.Stringify.valueAlloc(a, preview, .{});
    }

    fn defaultMovePreview(self: *const Daemon, a: Allocator, body: []const u8) Allocator.Error![]const u8 {
        _ = self;
        const hash = (try formValue(a, body, "hashes")) orelse "";
        const location = (try formValue(a, body, "location")) orelse "";
        const found = torrentByHash(hash);
        const t: T = if (found) |f| f.t else torrents[0];
        const preview: api.MovePreview = .{
            .hash = hash,
            .name = t.name,
            .source = "/srv/torrents",
            .destination = location,
            .same_destination = std.mem.eql(u8, location, "/srv/torrents"),
            .file_count = 1,
            .total_bytes = t.size,
            .can_move = true,
        };
        return std.json.Stringify.valueAlloc(a, preview, .{});
    }

    fn applyPreferences(self: *Daemon, gpa: Allocator, body: []const u8) Allocator.Error!void {
        const prefix = "json=";
        std.debug.assert(std.mem.startsWith(u8, body, prefix));
        var arena = self.preferences_arena.promote(gpa);
        defer self.preferences_arena = arena.state;
        const a = arena.allocator();
        const json = std.Uri.percentDecodeInPlace(try a.dupe(u8, body[prefix.len..]));
        const patch = std.json.parseFromSliceLeaky(std.json.Value, a, json, .{}) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => unreachable,
        };
        var it = patch.object.iterator();
        while (it.next()) |entry| try self.preference_overrides.put(a, entry.key_ptr.*, entry.value_ptr.*);
    }

    fn maindata(self: *const Daemon, a: Allocator) Allocator.Error![]const u8 {
        var out: std.Io.Writer.Allocating = .init(a);
        self.writeMaindata(&out.writer) catch return error.OutOfMemory;
        return out.written();
    }

    fn writeMaindata(self: *const Daemon, w: *std.Io.Writer) !void {
        var j: std.json.Stringify = .{ .writer = w, .options = .{ .emit_null_optional_fields = false } };
        try j.beginObject();
        try j.objectField("rid");
        try j.write(1);
        try j.objectField("full_update");
        try j.write(true);
        try j.objectField("torrents");
        try j.beginObject();
        if (!self.empty) for (0..torrents.len + self.extra) |i| {
            const t = torrents[i % torrents.len];
            var hash: [40]u8 = undefined;
            _ = std.fmt.bufPrint(&hash, "{x:0>40}", .{i + 1}) catch unreachable;
            try j.objectField(&hash);
            var name_buf: [300]u8 = undefined;
            const name = if (i < torrents.len) t.name else std.fmt.bufPrint(&name_buf, "{s} #{d}", .{ t.name, i }) catch t.name;
            const failed = std.mem.eql(u8, t.state, "missingFiles");
            try j.write(.{
                .name = name,
                .state = t.state,
                .error_msg = if (failed) self.failure else @as(?[]const u8, null),
                .size = t.size,
                .progress = t.progress,
                .dlspeed = t.down,
                .upspeed = t.up,
                .num_seeds = t.seeds,
                .num_leechs = t.peers,
                .eta = t.eta,
                .ratio = t.ratio,
                .priority = @as(i64, if (self.queueing) @intCast(i + 1) else 0),
                .force_start = false,
                .super_seeding = t.super_seeding,
                .ratio_limit = t.ratio_limit,
                .seeding_time_limit = t.seeding_time_limit,
                .inactive_seeding_time_limit = t.inactive_seeding_time_limit,
                .share_limit_action = t.share_limit_action.webapiName(),
                .added_on = 1796000000 + @as(i64, @intCast(i)) * 3600,
                .amount_left = @as(i64, @trunc(@as(f64, @floatFromInt(t.size)) * (1 - t.progress))),
                .downloaded = @as(i64, @trunc(@as(f64, @floatFromInt(t.size)) * t.progress)),
                .uploaded = @as(i64, @trunc(@as(f64, @floatFromInt(t.size)) * t.ratio)),
                .dl_limit = t.dl_limit,
                .up_limit = 0,
                .category = t.category,
                .tags = t.tags,
                .tracker = t.tracker,
                .save_path = "/srv/torrents",
            });
        };
        try j.endObject();
        try j.objectField("categories");
        try j.write(.{ .linux = .{ .name = "linux" }, .video = .{ .name = "video" }, .audio = .{ .name = "audio" }, .archive = .{ .name = "archive" } });
        try j.objectField("tags");
        try j.write([_][]const u8{ "iso", "lts", "cc", "books" });
        try j.objectField("server_state");
        try j.write(.{
            .dl_info_speed = 15 * mib + 300000,
            .up_info_speed = 3 * mib + 440000,
            .dl_rate_limit = 20 * mib,
            .up_rate_limit = 0,
            .dht_nodes = 384,
            .free_space_on_disk = 812 * gib,
            .queueing = self.queueing,
        });
        try j.endObject();
    }
};
