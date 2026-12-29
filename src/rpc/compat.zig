/// qBittorrent API compatibility layer.
///
/// Maps Varuna internal types and values to the qBittorrent v2 API format
/// expected by WebUI clients such as qui (autobrr/qui) and Flood.
const std = @import("std");
const TorrentState = @import("../daemon/torrent_session.zig").State;
const TorrentStats = @import("../daemon/torrent_session.zig").Stats;
const json_body = @import("json_body.zig");
const http_text = @import("../net/http_text.zig");

pub const seconds_per_month: i64 = 2_629_746;

/// qBittorrent's value for an unknown time: 100 days in seconds.
pub const unknown_eta: u64 = 8_640_000;

/// The state name in qBittorrent 5. Clients choose the status, icon and label
/// from it. A torrent that is ready but moves no data is "stalled".
pub fn torrentStateString(stat: anytype) []const u8 {
    const complete = stat.progress >= 1.0;
    if (stat.moving) return "moving";
    return switch (stat.state) {
        .downloading, .seeding => if (complete or stat.state == .seeding)
            if (stat.force_start) "forcedUP" else if (stat.upload_speed > 0) "uploading" else "stalledUP"
        else if (stat.force_start) "forcedDL" else if (stat.download_speed > 0) "downloading" else "stalledDL",
        .paused, .stopped => if (complete) "stoppedUP" else "stoppedDL",
        .queued => if (complete) "queuedUP" else "queuedDL",
        .checking => if (complete) "checkingUP" else "checkingDL",
        .metadata_fetching => if (stat.force_start) "forcedMetaDL" else "metaDL",
        .@"error" => "error",
    };
}

pub fn averageSpeed(total_bytes: u64, duration_seconds: i64) i64 {
    if (duration_seconds <= 0) return -1;
    return @intCast(total_bytes / @as(u64, @intCast(duration_seconds)));
}

pub fn popularity(ratio: f64, active_seconds: i64) f64 {
    if (active_seconds <= 0) return 0;
    const active_months = @as(f64, @floatFromInt(active_seconds)) / @as(f64, @floatFromInt(seconds_per_month));
    if (active_months <= 0) return 0;
    return ratio / active_months;
}

/// Join the save path and the name of a file or folder. Empty without a name.
pub fn buildContentPath(allocator: std.mem.Allocator, save_path: []const u8, name: []const u8) ![]const u8 {
    if (name.len == 0) return allocator.dupe(u8, "");

    const needs_sep = save_path.len > 0 and save_path[save_path.len - 1] != '/';
    const sep: []const u8 = if (needs_sep) "/" else "";

    return std.fmt.allocPrint(allocator, "{s}{s}{s}", .{ save_path, sep, name });
}

/// Build a magnet URI. `size` is left out if it is null.
pub fn buildMagnetUri(
    allocator: std.mem.Allocator,
    info_hash_v1: []const u8,
    info_hash_v2: []const u8,
    name: []const u8,
    size: ?u64,
    trackers: []const []const u8,
) ![]const u8 {
    var uri: std.Io.Writer.Allocating = .init(allocator);
    errdefer uri.deinit();
    const w = &uri.writer;

    try w.writeAll("magnet:?");
    if (info_hash_v1.len > 0) try w.print("xt=urn:btih:{s}", .{info_hash_v1});
    if (info_hash_v1.len > 0 and info_hash_v2.len > 0) try w.writeByte('&');
    if (info_hash_v2.len > 0) try w.print("xt=urn:btmh:1220{s}", .{info_hash_v2});
    if (name.len > 0) {
        try w.writeAll("&dn=");
        try http_text.percentEncode(w, name);
    }
    if (size) |bytes| try w.print("&xl={d}", .{bytes});
    for (trackers) |tracker| {
        try w.writeAll("&tr=");
        try http_text.percentEncode(w, tracker);
    }

    return uri.toOwnedSlice();
}

/// Format a BEP 52 v2 info-hash (32-byte SHA-256) as a 64-character lowercase
/// hex string. Returns "" if the hash is null (pure v1 torrent).
pub fn formatInfoHashV2(v2: ?[32]u8) ?[64]u8 {
    if (v2) |hash| {
        return std.fmt.bytesToHex(hash, .lower);
    }
    return null;
}

/// Empty for a torrent that has only a v2 hash, which starts with its name.
/// `torrent` is a pointer to stats or properties.
pub fn infoHashV1(torrent: anytype, buffer: *[40]u8) []const u8 {
    const v2 = torrent.info_hash_v2 orelse return &torrent.info_hash_hex;
    buffer.* = std.fmt.bytesToHex(torrent.info_hash_v1 orelse v2[0..20].*, .lower);
    if (torrent.info_hash_v1 != null) return buffer;
    return if (std.mem.eql(u8, buffer, &torrent.info_hash_hex)) "" else &torrent.info_hash_hex;
}

fn writeField(writer: anytype, key: []const u8, value: anytype) !void {
    try writer.objectField(key);
    try writer.write(value);
}

const TorrentJsonBody = struct {
    stat: TorrentStats,
    include_partial_seed: bool,
    content_path: []const u8,
    root_path: []const u8,
    magnet_uri: []const u8,
    infohash_v1: []const u8,
    infohash_v2: []const u8,
    time_active: i64,
    wanted_size: u64,
    amount_left: u64,
    completion_on: i64,

    pub fn jsonStringify(self: TorrentJsonBody, writer: anytype) !void {
        const stat = self.stat;

        try writer.beginObject();
        try writeField(writer, "name", json_body.text(stat.name));
        try writeField(writer, "hash", stat.info_hash_hex[0..]);
        try writeField(writer, "infohash_v1", self.infohash_v1);
        try writeField(writer, "infohash_v2", self.infohash_v2);
        try writeField(writer, "state", torrentStateString(stat));
        // Varuna extension: why the torrent is in the "error" state.
        try writeField(writer, "error_msg", stat.error_msg orelse "");
        try writeField(writer, "size", self.wanted_size);
        try writeField(writer, "total_size", if (stat.has_metadata) @as(i64, @intCast(stat.total_size)) else -1);
        try writeField(writer, "progress", json_body.Fixed4{ .value = stat.progress });
        try writeField(writer, "dlspeed", stat.download_speed);
        try writeField(writer, "upspeed", stat.upload_speed);
        try writeField(writer, "num_seeds", stat.seeds_connected);
        try writeField(writer, "num_leechs", stat.leechers_connected);
        try writeField(writer, "num_complete", stat.scrape_complete);
        try writeField(writer, "num_incomplete", stat.scrape_incomplete);
        try writeField(writer, "added_on", stat.added_on);
        try writeField(writer, "completion_on", self.completion_on);
        try writeField(writer, "save_path", json_body.text(stat.save_path));
        try writeField(writer, "content_path", json_body.text(self.content_path));
        try writeField(writer, "root_path", json_body.text(self.root_path));
        try writeField(writer, "download_path", json_body.text(stat.download_path));
        try writeField(writer, "pieces_have", stat.pieces_have);
        try writeField(writer, "pieces_num", if (stat.has_metadata) @as(i64, stat.pieces_total) else -1);
        try writeField(writer, "dl_limit", stat.dl_limit);
        try writeField(writer, "up_limit", stat.ul_limit);
        try writeField(writer, "eta", stat.eta orelse unknown_eta);
        try writeField(writer, "ratio", json_body.Fixed4{ .value = stat.ratio });
        try writeField(writer, "seq_dl", stat.sequential_download);
        try writeField(writer, "private", if (stat.has_metadata) stat.is_private else null);
        try writeField(writer, "f_l_piece_prio", stat.first_last_piece_prio);
        try writeField(writer, "force_start", stat.force_start);
        try writeField(writer, "has_metadata", stat.has_metadata);
        try writeField(writer, "comment", json_body.text(stat.comment));
        try writeField(writer, "created_by", json_body.text(stat.created_by));
        try writeField(writer, "creation_date", stat.creation_date orelse -1);
        try writeField(writer, "piece_size", if (stat.has_metadata) @as(i64, stat.piece_size) else -1);
        try writeField(writer, "total_wasted", stat.total_wasted);
        try writeField(writer, "connections_count", stat.peers_connected);
        try writeField(writer, "connections_limit", stat.connections_limit);
        try writeField(writer, "super_seeding", stat.super_seeding);
        if (self.include_partial_seed) {
            try writeField(writer, "partial_seed", stat.partial_seed);
        }
        try writeField(writer, "auto_tmm", stat.auto_tmm);
        try writeField(writer, "category", json_body.text(stat.category));
        try writeField(writer, "tags", json_body.text(stat.tags));
        try writeField(writer, "tracker", json_body.text(if (stat.trackers.len > 0) stat.trackers[0] else ""));
        try writeField(writer, "trackers_count", stat.trackers.len);
        try writeField(writer, "amount_left", self.amount_left);
        try writeField(writer, "completed", stat.bytes_downloaded);
        try writeField(writer, "downloaded", stat.total_downloaded);
        try writeField(writer, "downloaded_session", stat.session_downloaded);
        try writeField(writer, "uploaded", stat.total_uploaded);
        try writeField(writer, "uploaded_session", stat.session_uploaded);
        try writeField(writer, "time_active", self.time_active);
        try writeField(writer, "seeding_time", stat.seeding_time);
        try writeField(writer, "last_activity", stat.last_activity);
        try writeField(writer, "seen_complete", -1);
        try writeField(writer, "priority", stat.queue_position);
        try writeField(writer, "availability", json_body.Fixed4{ .value = stat.availability });
        try writeField(writer, "max_ratio", json_body.Fixed4{ .value = stat.max_ratio });
        try writeField(writer, "max_seeding_time", stat.max_seeding_time);
        try writeField(writer, "max_inactive_seeding_time", stat.max_inactive_seeding_time);
        try writeField(writer, "ratio_limit", json_body.Fixed4{ .value = stat.ratio_limit });
        try writeField(writer, "seeding_time_limit", stat.seeding_time_limit);
        try writeField(writer, "inactive_seeding_time_limit", stat.inactive_seeding_time_limit);
        try writeField(writer, "share_limit_action", stat.share_limit_action.webapiName());
        try writeField(writer, "share_limits_mode", "Default");
        if (!self.include_partial_seed) {
            try writeField(writer, "has_tracker_error", stat.has_tracker_error);
            try writeField(writer, "has_tracker_warning", stat.has_tracker_warning);
            try writeField(writer, "has_other_announce_error", stat.has_other_announce_error);
        }
        try writeField(writer, "popularity", json_body.Fixed4{ .value = stat.popularity });
        try writeField(writer, "magnet_uri", self.magnet_uri);
        // /torrents/info has one name for this, /sync/maindata the other.
        try writeField(writer, "reannounce", stat.reannounce_in);
        try writeField(writer, "reannounce_in", stat.reannounce_in);
        try writer.endObject();
    }
};

pub fn wantedSize(stat: TorrentStats) u64 {
    return stat.wanted_size orelse stat.total_size;
}

/// Write a torrent stats object as a JSON object directly to `writer`.
///
/// When `include_partial_seed` is true, the "partial_seed" field is included
/// in the output (required by /torrents/info but not by /sync/maindata).
pub fn writeTorrentJson(allocator: std.mem.Allocator, writer: *std.json.Stringify, stat: TorrentStats, include_partial_seed: bool) !void {
    const time_active: i64 = stat.time_active;
    const size = wantedSize(stat);
    const amount_left: u64 = if (size > stat.bytes_downloaded) size - stat.bytes_downloaded else 0;
    const completion_on: i64 = if (stat.completion_on > 0) stat.completion_on else if (stat.progress >= 1.0) stat.added_on else -1;

    const storage_path = stat.storage_path orelse stat.save_path;
    const content_path = try buildContentPath(allocator, storage_path, stat.content_name);
    defer allocator.free(content_path);
    const root_path = try buildContentPath(allocator, storage_path, stat.root_name);
    defer allocator.free(root_path);

    const magnet_size = if (stat.has_metadata) stat.total_size else null;
    var v1_buffer: [40]u8 = undefined;
    const v1_str = infoHashV1(&stat, &v1_buffer);
    const v2_hex = formatInfoHashV2(stat.info_hash_v2);
    const v2_str: []const u8 = if (v2_hex) |*hex| hex else "";
    const magnet_uri = try buildMagnetUri(allocator, v1_str, v2_str, stat.name, magnet_size, stat.trackers);
    defer allocator.free(magnet_uri);

    try writer.write(TorrentJsonBody{
        .stat = stat,
        .include_partial_seed = include_partial_seed,
        .content_path = content_path,
        .root_path = root_path,
        .magnet_uri = magnet_uri,
        .infohash_v1 = v1_str,
        .infohash_v2 = v2_str,
        .time_active = time_active,
        .wanted_size = size,
        .amount_left = amount_left,
        .completion_on = completion_on,
    });
}

/// Serialize a torrent stats object as a JSON object. Used by both
/// the /torrents/info endpoint (handlers.zig) and /sync/maindata (sync.zig).
///
/// When `include_partial_seed` is true, the "partial_seed" field is included
/// in the output (required by /torrents/info but not by /sync/maindata).
pub fn serializeTorrentJson(allocator: std.mem.Allocator, json: *std.ArrayList(u8), stat: TorrentStats, include_partial_seed: bool) !void {
    var writer: std.Io.Writer.Allocating = .fromArrayList(allocator, json);
    defer json.* = writer.toArrayList();
    var stringify: std.json.Stringify = .{ .writer = &writer.writer, .options = .{} };
    try writeTorrentJson(allocator, &stringify, stat, include_partial_seed);
}

// ── Tests ─────────────────────────────────────────────────

test "serializeTorrentJson uses connected peers for seeds and leechers" {
    const allocator = std.testing.allocator;
    var json = std.ArrayList(u8).empty;
    defer json.deinit(allocator);

    const stat = TorrentStats{
        .state = .seeding,
        .progress = 1.0,
        .total_size = 16,
        .bytes_downloaded = 16,
        .name = "swarm",
        .info_hash_hex = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa".*,
        .save_path = "/tmp",
        .has_metadata = true,
        .seeds_connected = 2,
        .leechers_connected = 3,
        .scrape_complete = 40,
        .scrape_incomplete = 50,
    };

    try serializeTorrentJson(allocator, &json, stat, true);
    const body = json.items;
    // Connected peers, not the swarm scrape.
    try std.testing.expect(std.mem.indexOf(u8, body, "\"num_seeds\":2") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"num_leechs\":3") != null);
    // The swarm numbers stay the tracker's.
    try std.testing.expect(std.mem.indexOf(u8, body, "\"num_complete\":40") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"num_incomplete\":50") != null);
}

test "a torrent has the state name of qBittorrent 5" {
    const cases = [_]struct { TorrentStats, []const u8 }{
        .{ .{ .state = .downloading, .progress = 0.5, .download_speed = 1 }, "downloading" },
        .{ .{ .state = .downloading, .progress = 0.5 }, "stalledDL" },
        .{ .{ .state = .downloading, .progress = 1 }, "stalledUP" },
        .{ .{ .state = .downloading, .progress = 0.5, .force_start = true }, "forcedDL" },
        .{ .{ .state = .seeding, .progress = 1, .upload_speed = 1 }, "uploading" },
        .{ .{ .state = .seeding, .progress = 1 }, "stalledUP" },
        .{ .{ .state = .seeding, .progress = 1, .force_start = true }, "forcedUP" },
        .{ .{ .state = .paused, .progress = 0.5 }, "stoppedDL" },
        .{ .{ .state = .paused, .progress = 1 }, "stoppedUP" },
        .{ .{ .state = .paused, .progress = 1, .moving = true }, "moving" },
        .{ .{ .state = .checking, .progress = 0.3 }, "checkingDL" },
        .{ .{ .state = .checking, .progress = 1 }, "checkingUP" },
        .{ .{ .state = .queued, .progress = 0.3 }, "queuedDL" },
        .{ .{ .state = .queued, .progress = 1 }, "queuedUP" },
        .{ .{ .state = .metadata_fetching, .progress = 0 }, "metaDL" },
        .{ .{ .state = .@"error", .progress = 0 }, "error" },
    };
    for (cases) |case| try std.testing.expectEqualStrings(case[1], torrentStateString(case[0]));
}

test "averageSpeed matches qBittorrent duration semantics" {
    try std.testing.expectEqual(@as(i64, -1), averageSpeed(1000, 0));
    try std.testing.expectEqual(@as(i64, 250), averageSpeed(1000, 4));
}

test "popularity is ratio per active month" {
    try std.testing.expectEqual(@as(f64, 0), popularity(2.0, 0));
    try std.testing.expectApproxEqAbs(@as(f64, 2.0), popularity(2.0, seconds_per_month), 0.0001);
}

test "serializeTorrentJson uses wanted size and completion separately from total size" {
    const allocator = std.testing.allocator;
    var json = std.ArrayList(u8).empty;
    defer json.deinit(allocator);

    const stat = TorrentStats{
        .state = .seeding,
        .progress = 1.0,
        .total_size = 16,
        .wanted_size = 8,
        .bytes_downloaded = 8,
        .name = "partial",
        .info_hash_hex = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa".*,
        .save_path = "/tmp",
        .has_metadata = true,
        .partial_seed = true,
    };

    try serializeTorrentJson(allocator, &json, stat, true);
    const body = json.items;

    try std.testing.expect(std.mem.indexOf(u8, body, "\"size\":8") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"total_size\":16") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"progress\":1.0000") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"amount_left\":0") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"completed\":8") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"partial_seed\":true") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"share_limit_action\":\"Default\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"share_limits_mode\":\"Default\"") != null);
}

test "buildContentPath joins save_path and name" {
    const allocator = std.testing.allocator;
    const path = try buildContentPath(allocator, "/downloads", "my_torrent");
    defer allocator.free(path);
    try std.testing.expectEqualStrings("/downloads/my_torrent", path);
}

test "buildContentPath handles trailing slash" {
    const allocator = std.testing.allocator;
    const path = try buildContentPath(allocator, "/downloads/", "my_torrent");
    defer allocator.free(path);
    try std.testing.expectEqualStrings("/downloads/my_torrent", path);
}

test "buildContentPath is empty without a name" {
    const allocator = std.testing.allocator;
    const path = try buildContentPath(allocator, "/downloads", "");
    defer allocator.free(path);
    try std.testing.expectEqualStrings("", path);
}

test "buildMagnetUri generates valid magnet link" {
    const allocator = std.testing.allocator;
    const hash_hex = "da39a3ee5e6b4b0d3255bfef95601890afd80709";
    const uri = try buildMagnetUri(allocator, hash_hex, "", "Test File", 5, &.{ "http://tracker.example.com/announce", "udp://b" });
    defer allocator.free(uri);

    try std.testing.expect(std.mem.startsWith(u8, uri, "magnet:?xt=urn:btih:da39a3ee5e6b4b0d3255bfef95601890afd80709"));
    try std.testing.expect(std.mem.indexOf(u8, uri, "&dn=Test%20File") != null);
    try std.testing.expect(std.mem.endsWith(u8, uri, "&xl=5&tr=http%3A%2F%2Ftracker.example.com%2Fannounce&tr=udp%3A%2F%2Fb"));
}

test "buildMagnetUri without tracker" {
    const allocator = std.testing.allocator;
    const hash_hex = "da39a3ee5e6b4b0d3255bfef95601890afd80709";
    const uri = try buildMagnetUri(allocator, hash_hex, "", "Test", null, &.{});
    defer allocator.free(uri);

    try std.testing.expectEqualStrings("magnet:?xt=urn:btih:da39a3ee5e6b4b0d3255bfef95601890afd80709&dn=Test", uri);
}

test "formatInfoHashV2 returns 64-char hex for non-null hash" {
    var hash: [32]u8 = undefined;
    for (&hash, 0..) |*b, i| {
        b.* = @intCast(i);
    }
    const hex = formatInfoHashV2(hash).?;
    try std.testing.expectEqualStrings("000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f", &hex);
}

test "formatInfoHashV2 returns null for null hash" {
    const hex = formatInfoHashV2(null);
    try std.testing.expect(hex == null);
}

test "writeTorrentJson matches serializeTorrentJson output" {
    const allocator = std.testing.allocator;
    const stat = TorrentStats{
        .state = .downloading,
        .progress = 0.375,
        .total_size = 4096,
        .bytes_downloaded = 1024,
        .name = "weird \"name\"\\ \n\x01 \xc3\xa9 \xff",
        .info_hash_hex = "abcdef0123456789abcdef0123456789abcdef01".*,
        .save_path = "/downloads/a \"b\"",
        .download_path = "/downloads",
        .content_name = "file \"x\".bin",
        .root_name = "root\\dir",
        .has_metadata = true,
        .comment = "line1\nline2\x00",
        .created_by = "creator \"me\"",
        .category = "cat\\1",
        .tags = "tag1, \"tag2\"",
        .trackers = &.{ "http://tracker.example/announce?x=\"y\"", "udp://b:80" },
        .partial_seed = true,
        .error_msg = "boom\n",
    };

    for ([_]bool{ true, false }) |include_partial_seed| {
        var expected: std.ArrayList(u8) = .empty;
        defer expected.deinit(allocator);
        try serializeTorrentJson(allocator, &expected, stat, include_partial_seed);

        var out: std.Io.Writer.Allocating = .init(allocator);
        defer out.deinit();
        var writer: std.json.Stringify = .{ .writer = &out.writer, .options = .{} };
        try writeTorrentJson(allocator, &writer, stat, include_partial_seed);

        try std.testing.expectEqualStrings(expected.items, out.written());
    }
}

test "writeTorrentJson slots into a parent object as an object field" {
    const allocator = std.testing.allocator;
    const stat = TorrentStats{
        .state = .seeding,
        .progress = 1.0,
        .total_size = 16,
        .bytes_downloaded = 16,
        .name = "swarm",
        .info_hash_hex = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa".*,
        .save_path = "/tmp",
        .has_metadata = true,
        .partial_seed = true,
    };

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    var writer: std.json.Stringify = .{ .writer = &out.writer, .options = .{} };
    try writer.beginObject();
    try writer.objectField(&stat.info_hash_hex);
    try writeTorrentJson(allocator, &writer, stat, false);
    try writer.endObject();

    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, out.written(), .{});
    defer parsed.deinit();
    const torrent = parsed.value.object.get(&stat.info_hash_hex).?.object;
    try std.testing.expectEqualStrings("swarm", torrent.get("name").?.string);
    try std.testing.expect(torrent.get("partial_seed") == null);
    try std.testing.expect(torrent.get("has_tracker_error") != null);
}
