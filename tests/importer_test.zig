//! Collection importer Phase 1: offline, read-only dry-run inspection of
//! synthetic qBittorrent and rTorrent fixtures. No real client directories
//! are touched, and no network or daemon paths are exercised.

const std = @import("std");
const varuna = @import("varuna");
const fs = @import("fs_compat");
const importer = varuna.importer;
const testing = std.testing;

const Builder = struct {
    list: std.ArrayList(u8) = .empty,
    a: std.mem.Allocator,

    fn raw(self: *Builder, text: []const u8) !void {
        try self.list.appendSlice(self.a, text);
    }

    fn bytes(self: *Builder, value: []const u8) !void {
        try self.list.print(self.a, "{d}:", .{value.len});
        try self.list.appendSlice(self.a, value);
    }

    fn int(self: *Builder, value: i64) !void {
        try self.list.print(self.a, "i{d}e", .{value});
    }

    fn key(self: *Builder, name: []const u8) !void {
        try self.bytes(name);
    }

    fn kvBytes(self: *Builder, name: []const u8, value: []const u8) !void {
        try self.key(name);
        try self.bytes(value);
    }

    fn kvInt(self: *Builder, name: []const u8, value: i64) !void {
        try self.key(name);
        try self.int(value);
    }

    fn kvIntList(self: *Builder, name: []const u8, values: []const i64) !void {
        try self.key(name);
        try self.raw("l");
        for (values) |value| try self.int(value);
        try self.raw("e");
    }

    fn kvStringList(self: *Builder, name: []const u8, values: []const []const u8) !void {
        try self.key(name);
        try self.raw("l");
        for (values) |value| try self.bytes(value);
        try self.raw("e");
    }

    fn kvTrackersOneTier(self: *Builder, urls: []const []const u8) !void {
        try self.key("trackers");
        try self.raw("ll");
        for (urls) |url| try self.bytes(url);
        try self.raw("ee");
    }

    fn finish(self: *Builder) ![]u8 {
        return self.list.toOwnedSlice(self.a);
    }
};

const FileSpec = struct {
    path: []const []const u8,
    length: u64,
};

fn pieceCount(total: u64, piece_length: u64) u64 {
    return (total + piece_length - 1) / piece_length;
}

fn appendPieces(b: *Builder, total: u64) !void {
    const count = pieceCount(total, 16384);
    try b.bytes("pieces");
    try b.list.print(b.a, "{d}:", .{count * 20});
    for (0..count * 20) |_| try b.list.append(b.a, 'a');
}

fn torrentV1Single(a: std.mem.Allocator, name: []const u8, length: u64, announce: ?[]const u8) ![]u8 {
    var b: Builder = .{ .a = a };
    try b.raw("d");
    if (announce) |url| try b.kvBytes("announce", url);
    try b.key("info");
    try b.raw("d");
    try b.kvInt("length", @intCast(length));
    try b.kvBytes("name", name);
    try b.kvInt("piece length", 16384);
    try appendPieces(&b, length);
    try b.raw("e");
    try b.raw("e");
    return b.finish();
}

fn torrentV1Multi(a: std.mem.Allocator, name: []const u8, files: []const FileSpec, announce: ?[]const u8) ![]u8 {
    var total: u64 = 0;
    for (files) |file| total += file.length;
    var b: Builder = .{ .a = a };
    try b.raw("d");
    if (announce) |url| try b.kvBytes("announce", url);
    try b.key("info");
    try b.raw("d");
    try b.key("files");
    try b.raw("l");
    for (files) |file| {
        try b.raw("d");
        try b.kvInt("length", @intCast(file.length));
        try b.key("path");
        try b.raw("l");
        for (file.path) |component| try b.bytes(component);
        try b.raw("e");
        try b.raw("e");
    }
    try b.raw("e");
    try b.kvBytes("name", name);
    try b.kvInt("piece length", 16384);
    try appendPieces(&b, total);
    try b.raw("e");
    try b.raw("e");
    return b.finish();
}

fn torrentHybridSingle(a: std.mem.Allocator, name: []const u8, length: u64) ![]u8 {
    const root: [32]u8 = @splat('r');
    const v1_piece: [20]u8 = @splat('h');
    var b: Builder = .{ .a = a };
    try b.raw("d4:infod9:file treed");
    try b.bytes(name);
    try b.raw("d0:d6:lengthi");
    try b.list.print(a, "{d}", .{length});
    try b.raw("e11:pieces root32:");
    try b.raw(&root);
    try b.raw("eee");
    try b.kvInt("length", @intCast(length));
    try b.kvInt("meta version", 2);
    try b.kvBytes("name", name);
    try b.kvInt("piece length", 16384);
    try b.key("pieces");
    try b.raw("20:");
    try b.raw(&v1_piece);
    try b.raw("ee");
    return b.finish();
}

const Fixture = struct {
    arena: std.heap.ArenaAllocator,
    tmp: fs.TmpDir,
    root: []const u8,

    fn init() !Fixture {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        errdefer arena.deinit();
        const tmp = fs.tmpDir(.{});
        const root = try tmp.dir.realpathAlloc(arena.allocator(), ".");
        return .{ .arena = arena, .tmp = tmp, .root = root };
    }

    fn deinit(self: *Fixture) void {
        self.tmp.cleanup();
        self.arena.deinit();
    }

    fn a(self: *Fixture) std.mem.Allocator {
        return self.arena.allocator();
    }

    fn path(self: *Fixture, sub_path: []const u8) ![]const u8 {
        return std.fs.path.join(self.a(), &.{ self.root, sub_path });
    }

    fn write(self: *Fixture, sub_path: []const u8, data: []const u8) !void {
        if (std.fs.path.dirname(sub_path)) |parent| {
            if (parent.len > 0 and !std.mem.eql(u8, parent, ".")) try self.tmp.dir.makePath(parent);
        }
        try self.tmp.dir.writeFile(.{ .sub_path = sub_path, .data = data });
    }

    fn mkdir(self: *Fixture, sub_path: []const u8) !void {
        try self.tmp.dir.makePath(sub_path);
    }
};

fn parseMetainfoHash(a: std.mem.Allocator, torrent_bytes: []const u8) !varuna.torrent.metainfo.Metainfo {
    return try varuna.torrent.metainfo.parse(a, torrent_bytes);
}

fn hexLower(a: std.mem.Allocator, bytes: []const u8) ![]const u8 {
    const out = try a.alloc(u8, bytes.len * 2);
    const alphabet = "0123456789abcdef";
    for (bytes, 0..) |byte, i| {
        out[i * 2] = alphabet[byte >> 4];
        out[i * 2 + 1] = alphabet[byte & 0x0f];
    }
    return out;
}

fn expectWarning(entry: importer.Entry, code: []const u8) !void {
    for (entry.warnings) |warning| {
        if (std.mem.eql(u8, warning.code, code)) return;
    }
    std.debug.print("missing warning {s} in {any}\n", .{ code, entry.warnings });
    return error.TestExpectedWarning;
}

fn jsonReport(a: std.mem.Allocator, report: importer.Report) !struct {
    owned: []u8,
    parsed: std.json.Parsed(std.json.Value),
} {
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    try importer.writeJson(report, &out.writer);
    const owned = try out.toOwnedSlice();
    errdefer a.free(owned);
    const parsed = try std.json.parseFromSlice(std.json.Value, a, owned, .{});
    return .{ .owned = owned, .parsed = parsed };
}

fn runCli(a: std.mem.Allocator, args: []const []const u8) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    try varuna.app.run(a, args, &out.writer);
    return out.toOwnedSlice();
}

test "qbittorrent single file ready torrent carries fields and redacts trackers" {
    var fx = try Fixture.init();
    defer fx.deinit();
    const a = fx.a();

    try fx.write("data/movie.mkv", "hello");
    const tracker_raw = "https://tracker.example/announce?passkey=SECRET123";
    const torrent_bytes = try torrentV1Single(a, "movie.mkv", 5, tracker_raw);
    const meta = try parseMetainfoHash(a, torrent_bytes);
    const qdir = try fx.path("qbit");
    try fx.mkdir("qbit");
    try fx.write("qbit/movie.torrent", torrent_bytes);

    var fr: Builder = .{ .a = a };
    try fr.raw("d");
    try fr.kvBytes("info-hash", &meta.info_hash);
    try fr.kvBytes("qBt-name", "Display Name");
    try fr.kvBytes("qBt-savePath", try fx.path("data"));
    try fr.kvBytes("qBt-downloadPath", try fx.path("incomplete"));
    try fr.kvBytes("qBt-category", "movies");
    try fr.kvStringList("qBt-tags", &.{ "tag1", "tag2" });
    try fr.kvInt("paused", 1);
    try fr.kvIntList("file_priority", &.{1});
    try fr.kvInt("max_download", 1000);
    try fr.kvInt("max_upload", 0);
    try fr.kvInt("qBt-ratioLimit", 1500);
    try fr.kvInt("qBt-seedingTimeLimit", 60);
    try fr.kvInt("qBt-inactiveSeedingTimeLimit", 30);
    try fr.kvBytes("qBt-shareLimitAction", "RemoveWithContent");
    try fr.kvInt("sequential_download", 1);
    try fr.kvInt("super_seeding", 0);
    try fr.kvBytes("qBt-contentLayout", "Original");
    try fr.kvInt("total_uploaded", 123);
    try fr.kvInt("total_downloaded", 456);
    try fr.kvInt("added_time", 1000);
    try fr.kvInt("completed_time", 2000);
    try fr.kvInt("active_time", 300);
    try fr.kvInt("seeding_time", 400);
    try fr.kvTrackersOneTier(&.{tracker_raw});
    try fr.raw("e");
    try fx.write("qbit/movie.fastresume", try fr.finish());

    const report = try importer.inspect(a, .{ .source_dir = qdir });
    try testing.expectEqual(@as(usize, 1), report.entries.len);
    const entry = report.entries[0];
    try testing.expectEqual(importer.SourceClient.qbittorrent, entry.source_client);
    try testing.expectEqualStrings("Display Name", entry.name);
    try testing.expectEqualStrings("qbittorrent", report.summary.source_client.name());
    try testing.expectEqualStrings("v1", entry.version);
    try testing.expectEqual(@as(u64, 5), entry.total_size);
    try testing.expectEqual(@as(usize, 1), entry.file_count);
    try testing.expectEqualStrings(try fx.path("data"), entry.save_path);
    try testing.expectEqualStrings(try fx.path("data"), entry.original_save_path);
    try testing.expectEqualStrings(try fx.path("incomplete"), entry.download_path);
    try testing.expectEqualStrings("movies", entry.category);
    try testing.expectEqual(@as(usize, 2), entry.tags.len);
    try testing.expectEqualStrings("tag1", entry.tags[0]);
    try testing.expectEqualStrings("tag2", entry.tags[1]);
    try testing.expect(entry.paused);
    try testing.expect(entry.sequential_download);
    try testing.expect(!entry.super_seeding);
    try testing.expectEqualStrings("original", entry.content_layout);
    try testing.expectEqual(@as(usize, 1), entry.file_priorities.len);
    try testing.expectEqual(@as(u8, 1), entry.file_priorities[0]);
    try testing.expectEqual(@as(usize, 0), entry.skipped_files);
    try testing.expectEqual(@as(u64, 1000), entry.dl_limit);
    try testing.expectEqual(@as(u64, 0), entry.ul_limit);
    try testing.expectEqual(@as(f64, 1.5), entry.ratio_limit);
    try testing.expectEqual(@as(i64, 60), entry.seeding_time_limit);
    try testing.expectEqual(@as(i64, 30), entry.inactive_seeding_time_limit);
    try testing.expectEqual(varuna.share_limit_action.ShareLimitAction.remove_with_content, entry.share_limit_action);
    try testing.expectEqual(@as(u64, 123), entry.total_uploaded);
    try testing.expectEqual(@as(u64, 456), entry.total_downloaded);
    try testing.expectEqual(@as(i64, 1000), entry.added_time);
    try testing.expectEqual(@as(i64, 2000), entry.completed_time);
    try testing.expectEqual(@as(i64, 300), entry.active_time);
    try testing.expectEqual(@as(i64, 400), entry.seeding_time);
    try testing.expectEqual(@as(usize, 1), entry.files_present);
    try testing.expectEqual(@as(usize, 0), entry.files_missing);
    try testing.expectEqual(@as(usize, 0), entry.files_wrong_size);
    try testing.expectEqual(@as(u64, 5), entry.bytes_present);
    try testing.expectEqual(@as(u64, 0), entry.bytes_missing);
    try testing.expectEqual(importer.DataStatus.ready, entry.data_status);
    try testing.expect(entry.eligible_for_skip_checking);
    try testing.expect(!entry.already_imported);
    try testing.expectEqual(@as(usize, 0), entry.warnings.len);
    try testing.expectEqual(@as(usize, 1), entry.trackers.len);
    try testing.expectEqualStrings("https://tracker.example", entry.trackers[0]);
    try testing.expect(std.mem.indexOf(u8, entry.trackers[0], "SECRET") == null);

    const json = try jsonReport(testing.allocator, report);
    defer {
        json.parsed.deinit();
        testing.allocator.free(json.owned);
    }
    try testing.expect(std.mem.indexOf(u8, json.owned, "SECRET123") == null);
    const arr = json.parsed.value.object.get("torrents").?.array.items;
    try testing.expectEqual(@as(usize, 1), arr.len);
    const obj = arr[0].object;
    try testing.expectEqualStrings("Display Name", obj.get("name").?.string);
    try testing.expectEqualStrings("ready", obj.get("data_status").?.string);
    try testing.expect(obj.get("eligible_for_skip_checking").?.bool);
    try testing.expectEqualStrings("https://tracker.example", obj.get("trackers").?.array.items[0].string);

    var human: std.Io.Writer.Allocating = .init(testing.allocator);
    defer human.deinit();
    try importer.writeHuman(report, &human.writer);
    try testing.expect(std.mem.indexOf(u8, human.writer.buffered(), "source: qbittorrent") != null);
    try testing.expect(std.mem.indexOf(u8, human.writer.buffered(), "SECRET123") == null);
}

test "qbittorrent multi file priorities path map and skipped files" {
    var fx = try Fixture.init();
    defer fx.deinit();
    const a = fx.a();

    const files = [_]FileSpec{
        .{ .path = &.{"alpha"}, .length = 3 },
        .{ .path = &.{ "beta", "gamma" }, .length = 7 },
    };
    const torrent_bytes = try torrentV1Multi(a, "root", &files, null);
    const meta = try parseMetainfoHash(a, torrent_bytes);
    const mapped_base = try fx.path("mapped");
    try fx.write("mapped/downloads/root/beta/gamma", "1234567");
    try fx.write("qbit/multi.torrent", torrent_bytes);

    var fr: Builder = .{ .a = a };
    try fr.raw("d");
    try fr.kvBytes("info-hash", &meta.info_hash);
    try fr.kvBytes("qBt-savePath", "/old/downloads");
    try fr.kvStringList("qBt-tags", &.{"multi"});
    try fr.kvInt("paused", 0);
    try fr.kvIntList("file_priority", &.{ 0, 1 });
    try fr.kvInt("max_download", -1);
    try fr.kvInt("max_upload", 500);
    try fr.kvBytes("qBt-contentLayout", "Subfolder");
    try fr.raw("e");
    try fx.write("qbit/multi.fastresume", try fr.finish());

    const maps = [_]importer.PathMap{.{ .from = "/old", .to = mapped_base }};
    const report = try importer.inspect(a, .{ .source_dir = try fx.path("qbit"), .path_maps = &maps });
    const entry = report.entries[0];
    try testing.expectEqualStrings(try fx.path("mapped/downloads"), entry.save_path);
    try testing.expectEqualStrings("/old/downloads", entry.original_save_path);
    try testing.expectEqual(@as(usize, 2), entry.file_priorities.len);
    try testing.expectEqual(@as(u8, 0), entry.file_priorities[0]);
    try testing.expectEqual(@as(u8, 1), entry.file_priorities[1]);
    try testing.expectEqual(@as(usize, 1), entry.skipped_files);
    try testing.expectEqual(@as(usize, 1), entry.files_present);
    try testing.expectEqual(@as(usize, 0), entry.files_missing);
    try testing.expectEqual(@as(u64, 7), entry.bytes_present);
    try testing.expectEqual(@as(u64, 0), entry.bytes_missing);
    try testing.expectEqual(@as(u64, 0), entry.dl_limit);
    try testing.expectEqual(@as(u64, 500), entry.ul_limit);
    try testing.expectEqual(importer.DataStatus.ready, entry.data_status);
    try testing.expect(entry.eligible_for_skip_checking);
    try testing.expectEqual(@as(usize, 0), entry.warnings.len);
}

test "shared file paths across distinct torrents are reported for cross-seeding" {
    var fx = try Fixture.init();
    defer fx.deinit();
    const a = fx.a();
    const qdir = try fx.path("qbit");
    try fx.mkdir("qbit");
    try fx.write("data/shared.bin", "hello");

    const t1 = try torrentV1Single(a, "shared.bin", 5, null);
    const t2 = try torrentV1Single(a, "shared.bin", 5, null);
    t2[t2.len - 3] = 'b'; // Different piece hash, same file name and length.
    const m1 = try parseMetainfoHash(a, t1);
    const m2 = try parseMetainfoHash(a, t2);
    try testing.expect(!std.mem.eql(u8, &m1.info_hash, &m2.info_hash));

    try fx.write("qbit/one.torrent", t1);
    try fx.write("qbit/two.torrent", t2);
    inline for (.{ .{ "one", &m1 }, .{ "two", &m2 } }) |pair| {
        var fr: Builder = .{ .a = a };
        try fr.raw("d");
        try fr.kvBytes("info-hash", &pair[1].info_hash);
        try fr.kvBytes("qBt-savePath", try fx.path("data"));
        try fr.raw("e");
        try fx.write(try std.fmt.allocPrint(a, "qbit/{s}.fastresume", .{pair[0]}), try fr.finish());
    }

    const report = try importer.inspect(a, .{ .source_dir = qdir });
    try testing.expectEqual(@as(usize, 2), report.entries.len);
    try testing.expectEqual(@as(usize, 2), report.summary.ready_for_skip_checking);
    try testing.expectEqual(@as(usize, 0), report.summary.duplicate_info_hashes);
    try testing.expectEqual(@as(usize, 1), report.summary.shared_file_paths);
    for (report.entries) |entry| {
        try testing.expectEqual(@as(usize, 1), entry.shared_paths);
        try testing.expectEqual(importer.DataStatus.ready, entry.data_status);
    }
}

test "qbittorrent flags renames missing files size mismatch corruption duplicates and orphans" {
    var fx = try Fixture.init();
    defer fx.deinit();
    const a = fx.a();
    const qdir = try fx.path("qbit");
    try fx.mkdir("qbit");

    // mapped_files rename conflict.
    const multi_files = [_]FileSpec{
        .{ .path = &.{"alpha"}, .length = 3 },
        .{ .path = &.{"beta"}, .length = 7 },
    };
    const mapped_torrent = try torrentV1Multi(a, "mappedroot", &multi_files, null);
    const mapped_meta = try parseMetainfoHash(a, mapped_torrent);
    try fx.write("mapped/mappedroot/alpha", "abc");
    try fx.write("mapped/mappedroot/beta", "1234567");
    try fx.write("qbit/mapped.torrent", mapped_torrent);
    var fr: Builder = .{ .a = a };
    try fr.raw("d");
    try fr.kvBytes("info-hash", &mapped_meta.info_hash);
    try fr.kvBytes("qBt-savePath", try fx.path("mapped"));
    try fr.kvStringList("mapped_files", &.{"renamed/alpha"});
    try fr.raw("e");
    try fx.write("qbit/mapped.fastresume", try fr.finish());

    // Wrong file size.
    const wrong_torrent = try torrentV1Single(a, "wrong.bin", 5, null);
    const wrong_meta = try parseMetainfoHash(a, wrong_torrent);
    try fx.write("wrong/wrong.bin", "1234567");
    try fx.write("qbit/wrong.torrent", wrong_torrent);
    var wrong_fr: Builder = .{ .a = a };
    try wrong_fr.raw("d");
    try wrong_fr.kvBytes("info-hash", &wrong_meta.info_hash);
    try wrong_fr.kvBytes("qBt-savePath", try fx.path("wrong"));
    try wrong_fr.raw("e");
    try fx.write("qbit/wrong.fastresume", try wrong_fr.finish());

    // Missing file.
    const missing_torrent = try torrentV1Single(a, "missing.bin", 5, null);
    const missing_meta = try parseMetainfoHash(a, missing_torrent);
    try fx.write("qbit/missing.torrent", missing_torrent);
    var missing_fr: Builder = .{ .a = a };
    try missing_fr.raw("d");
    try missing_fr.kvBytes("info-hash", &missing_meta.info_hash);
    try missing_fr.kvBytes("qBt-savePath", try fx.path("empty"));
    try missing_fr.raw("e");
    try fx.write("qbit/missing.fastresume", try missing_fr.finish());

    // Corrupt fastresume, valid torrent.
    const corrupt_torrent = try torrentV1Single(a, "corrupt.bin", 5, null);
    try fx.write("qbit/corrupt.torrent", corrupt_torrent);
    try fx.write("qbit/corrupt.fastresume", "this is not bencode");

    // Duplicate info hashes in two different save roots.
    const dup_torrent = try torrentV1Single(a, "dup.bin", 5, null);
    const dup_meta = try parseMetainfoHash(a, dup_torrent);
    try fx.write("dup1/dup.bin", "12345");
    try fx.write("dup2/dup.bin", "12345");
    try fx.write("qbit/dup1.torrent", dup_torrent);
    try fx.write("qbit/dup2.torrent", dup_torrent);
    inline for (.{ "dup1", "dup2" }) |stem| {
        var dup_fr: Builder = .{ .a = a };
        try dup_fr.raw("d");
        try dup_fr.kvBytes("info-hash", &dup_meta.info_hash);
        try dup_fr.kvBytes("qBt-savePath", try fx.path(stem));
        try dup_fr.raw("e");
        try fx.write(try std.fmt.allocPrint(a, "qbit/{s}.fastresume", .{stem}), try dup_fr.finish());
    }

    // Orphan .torrent without a .fastresume.
    try fx.write("qbit/orphan.torrent", try torrentV1Single(a, "orphan.bin", 5, null));

    // Non-Original content layout that changes the root layout.
    const layout_torrent = try torrentV1Multi(a, "layoutroot", &multi_files, null);
    const layout_meta = try parseMetainfoHash(a, layout_torrent);
    try fx.write("qbit/layout.torrent", layout_torrent);
    var layout_fr: Builder = .{ .a = a };
    try layout_fr.raw("d");
    try layout_fr.kvBytes("info-hash", &layout_meta.info_hash);
    try layout_fr.kvBytes("qBt-savePath", try fx.path("empty"));
    try layout_fr.kvBytes("qBt-contentLayout", "NoSubfolder");
    try layout_fr.raw("e");
    try fx.write("qbit/layout.fastresume", try layout_fr.finish());

    // Tracker override differing from metainfo, with a secret passkey.
    const tracker_torrent = try torrentV1Single(a, "tracker.bin", 5, "https://tracker.example/announce");
    const tracker_meta = try parseMetainfoHash(a, tracker_torrent);
    try fx.write("qbit/tracker.torrent", tracker_torrent);
    var tracker_fr: Builder = .{ .a = a };
    try tracker_fr.raw("d");
    try tracker_fr.kvBytes("info-hash", &tracker_meta.info_hash);
    try tracker_fr.kvBytes("qBt-savePath", try fx.path("empty"));
    try tracker_fr.kvTrackersOneTier(&.{"https://tracker.example/announce?passkey=LEAKME"});
    try tracker_fr.raw("e");
    try fx.write("qbit/tracker.fastresume", try tracker_fr.finish());

    const report = try importer.inspect(a, .{ .source_dir = qdir });
    try testing.expectEqual(@as(usize, 8), report.summary.discovered);
    try testing.expectEqual(@as(usize, 8), report.entries.len);
    try testing.expectEqual(@as(usize, 1), report.summary.orphan_torrents);
    try testing.expectEqual(@as(usize, 1), report.summary.duplicate_info_hashes);
    try testing.expectEqual(@as(usize, 1), report.summary.renamed_conflict);
    try testing.expectEqual(@as(usize, 3), report.summary.missing_files);
    try testing.expectEqual(@as(usize, 1), report.summary.size_mismatch);
    try testing.expectEqual(@as(usize, 1), report.summary.unparseable);
    try testing.expectEqual(@as(usize, 2), report.summary.ready_for_skip_checking); // dup1 + dup2
    try testing.expectEqual(@as(usize, 0), report.summary.already_imported);
    try testing.expect(report.warnings.len >= 1);
    try testing.expectEqualStrings("orphan_torrent", report.warnings[0].code);

    var seen_mapped = false;
    var seen_wrong = false;
    var seen_missing = false;
    var seen_corrupt = false;
    var seen_dup = false;
    var seen_layout = false;
    var seen_tracker = false;
    for (report.entries) |entry| {
        if (std.mem.eql(u8, entry.source_file, "mapped.fastresume")) {
            seen_mapped = true;
            try expectWarning(entry, "renamed_files");
            try testing.expectEqual(importer.DataStatus.renamed_conflict, entry.data_status);
            try testing.expect(!entry.eligible_for_skip_checking);
        } else if (std.mem.eql(u8, entry.source_file, "wrong.fastresume")) {
            seen_wrong = true;
            try testing.expectEqual(importer.DataStatus.size_mismatch, entry.data_status);
            try testing.expectEqual(@as(usize, 1), entry.files_wrong_size);
            try testing.expectEqual(@as(u64, 5), entry.bytes_missing);
            try testing.expect(!entry.eligible_for_skip_checking);
        } else if (std.mem.eql(u8, entry.source_file, "missing.fastresume")) {
            seen_missing = true;
            try testing.expectEqual(importer.DataStatus.missing_files, entry.data_status);
            try testing.expectEqual(@as(usize, 1), entry.files_missing);
            try testing.expectEqual(@as(u64, 5), entry.bytes_missing);
        } else if (std.mem.eql(u8, entry.source_file, "corrupt.fastresume")) {
            seen_corrupt = true;
            try expectWarning(entry, "corrupt_state_file");
            try testing.expectEqual(importer.DataStatus.unparseable, entry.data_status);
            try testing.expect(entry.info_hash.len == 40);
        } else if (std.mem.startsWith(u8, entry.source_file, "dup")) {
            seen_dup = true;
            try expectWarning(entry, "duplicate_info_hash");
            try testing.expectEqual(importer.DataStatus.ready, entry.data_status);
        } else if (std.mem.eql(u8, entry.source_file, "layout.fastresume")) {
            seen_layout = true;
            try expectWarning(entry, "content_layout");
        } else if (std.mem.eql(u8, entry.source_file, "tracker.fastresume")) {
            seen_tracker = true;
            try expectWarning(entry, "trackers_differ");
            try testing.expectEqual(@as(usize, 1), entry.trackers.len);
            try testing.expectEqualStrings("https://tracker.example", entry.trackers[0]);
            try testing.expect(std.mem.indexOf(u8, entry.trackers[0], "LEAKME") == null);
        }
    }
    try testing.expect(seen_mapped and seen_wrong and seen_missing and seen_corrupt);
    try testing.expect(seen_dup and seen_layout and seen_tracker);

    const json = try jsonReport(testing.allocator, report);
    defer {
        json.parsed.deinit();
        testing.allocator.free(json.owned);
    }
    try testing.expect(std.mem.indexOf(u8, json.owned, "LEAKME") == null);
    try testing.expectEqual(@as(i64, 1), json.parsed.value.object.get("summary").?.object.get("orphan_torrents").?.integer);
    try testing.expectEqual(@as(i64, 1), json.parsed.value.object.get("summary").?.object.get("duplicate_info_hashes").?.integer);
}

test "qbittorrent hybrid torrent verifies v1 and v2 info hashes" {
    var fx = try Fixture.init();
    defer fx.deinit();
    const a = fx.a();
    const qdir = try fx.path("qbit");
    try fx.mkdir("qbit");
    try fx.write("data/hybrid.bin", "hello");

    const good_torrent = try torrentHybridSingle(a, "hybrid.bin", 5);
    const good_meta = try parseMetainfoHash(a, good_torrent);
    try testing.expectEqual(varuna.torrent.metainfo.TorrentVersion.hybrid, good_meta.version);
    const good_v2 = good_meta.info_hash_v2 orelse return error.MissingV2Hash;
    try fx.write("qbit/good.torrent", good_torrent);
    var good_fr: Builder = .{ .a = a };
    try good_fr.raw("d");
    try good_fr.kvBytes("info-hash", &good_meta.info_hash);
    try good_fr.kvBytes("info-hash2", &good_v2);
    try good_fr.kvBytes("qBt-savePath", try fx.path("data"));
    try good_fr.raw("e");
    try fx.write("qbit/good.fastresume", try good_fr.finish());

    const bad_torrent = try torrentHybridSingle(a, "bad.bin", 5);
    try fx.write("qbit/bad.torrent", bad_torrent);
    const wrong_v1: [20]u8 = @splat(0x11);
    const wrong_v2: [32]u8 = @splat(0x22);
    var bad_fr: Builder = .{ .a = a };
    try bad_fr.raw("d");
    try bad_fr.kvBytes("info-hash", &wrong_v1);
    try bad_fr.kvBytes("info-hash2", &wrong_v2);
    try bad_fr.kvBytes("qBt-savePath", try fx.path("empty"));
    try bad_fr.raw("e");
    try fx.write("qbit/bad.fastresume", try bad_fr.finish());

    const report = try importer.inspect(a, .{ .source_dir = qdir });
    try testing.expectEqual(@as(usize, 2), report.entries.len);
    for (report.entries) |entry| {
        if (std.mem.eql(u8, entry.source_file, "good.fastresume")) {
            try testing.expectEqualStrings("hybrid", entry.version);
            try testing.expectEqualStrings(try hexLower(a, &good_v2), entry.info_hash_v2);
            try testing.expectEqual(importer.DataStatus.ready, entry.data_status);
            try testing.expectEqual(@as(usize, 0), entry.warnings.len);
        } else {
            try testing.expectEqualStrings("hybrid", entry.version);
            try expectWarning(entry, "info_hash_mismatch");
            try expectWarning(entry, "info_hash_v2_mismatch");
        }
    }
}

test "rtorrent single file state, labels, and missing resume warning" {
    var fx = try Fixture.init();
    defer fx.deinit();
    const a = fx.a();
    const rdir = try fx.path("session");
    try fx.mkdir("session");
    try fx.write("downloads/movie.mkv", "hello");
    try fx.write("downloads/mismatch.mkv", "hello");
    const downloads = try fx.path("downloads");

    const torrent_bytes = try torrentV1Single(a, "movie.mkv", 5, null);
    const meta = try parseMetainfoHash(a, torrent_bytes);
    const stem = try hexLower(a, &meta.info_hash);
    try fx.write(try std.fmt.allocPrint(a, "session/{s}.torrent", .{stem}), torrent_bytes);

    var state: Builder = .{ .a = a };
    try state.raw("d");
    try state.kvBytes("directory", downloads);
    try state.kvBytes("directory_base", downloads);
    try state.kvInt("state", 0);
    try state.kvBytes("custom1", "movies");
    try state.kvBytes("custom2", "tag%20one");
    try state.kvBytes("custom3", "tag2");
    try state.kvBytes("custom4", "");
    try state.kvInt("total_uploaded", 10);
    try state.kvInt("total_downloaded", 20);
    try state.kvInt("timestamp.started", 100);
    try state.kvInt("timestamp.finished", 200);
    try state.kvInt("custom_addtime", 50);
    try state.kvInt("chunks_done", 1);
    try state.kvBytes("throttle_name", "old-throttle");
    try state.kvBytes("tied_to_file", "/tmp/tied");
    try state.raw("e");
    try fx.write(try std.fmt.allocPrint(a, "session/{s}.torrent.rtorrent", .{stem}), try state.finish());

    // Filename stem is a valid 40-character hex hash that does not match.
    const mismatch_torrent = try torrentV1Single(a, "mismatch.mkv", 5, null);
    const mismatch_meta = try parseMetainfoHash(a, mismatch_torrent);
    const fake_stem = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
    try testing.expect(!std.mem.eql(u8, fake_stem, &std.fmt.bytesToHex(mismatch_meta.info_hash, .lower)));
    try fx.write(try std.fmt.allocPrint(a, "session/{s}.torrent", .{fake_stem}), mismatch_torrent);
    var mismatch_state: Builder = .{ .a = a };
    try mismatch_state.raw("d");
    try mismatch_state.kvBytes("directory", downloads);
    try mismatch_state.kvInt("state", 1);
    try mismatch_state.raw("e");
    try fx.write(try std.fmt.allocPrint(a, "session/{s}.torrent.rtorrent", .{fake_stem}), try mismatch_state.finish());

    const report = try importer.inspect(a, .{ .source_dir = rdir, .from = .rtorrent });
    try testing.expectEqual(@as(usize, 2), report.entries.len);
    for (report.entries) |entry| {
        if (std.mem.eql(u8, entry.source_file, try std.fmt.allocPrint(a, "{s}.torrent.rtorrent", .{stem}))) {
            try testing.expectEqualStrings(downloads, entry.save_path);
            try testing.expect(entry.paused);
            try testing.expectEqualStrings("movies", entry.category);
            try testing.expectEqual(@as(usize, 2), entry.tags.len);
            try testing.expectEqualStrings("tag one", entry.tags[0]);
            try testing.expectEqualStrings("tag2", entry.tags[1]);
            try testing.expectEqual(@as(u64, 10), entry.total_uploaded);
            try testing.expectEqual(@as(u64, 20), entry.total_downloaded);
            try testing.expectEqual(@as(i64, 100), entry.started_time);
            try testing.expectEqual(@as(i64, 200), entry.completed_time);
            try testing.expectEqual(@as(i64, 50), entry.added_time);
            try testing.expectEqual(@as(u32, 1), entry.pieces_done);
            try testing.expectEqual(@as(u32, 1), entry.piece_count);
            try expectWarning(entry, "missing_resume_file");
            try expectWarning(entry, "throttle_name");
            try expectWarning(entry, "tied_to_file");
            try testing.expectEqual(importer.DataStatus.ready, entry.data_status);
            try testing.expect(entry.eligible_for_skip_checking);
        } else {
            try expectWarning(entry, "info_hash_filename_mismatch");
            try testing.expect(!entry.paused);
            try testing.expectEqual(importer.DataStatus.ready, entry.data_status);
        }
    }
}

test "rtorrent multi file directory resolution, priorities, rename and corrupt resumes" {
    var fx = try Fixture.init();
    defer fx.deinit();
    const a = fx.a();
    const rdir = try fx.path("session");
    try fx.mkdir("session");
    const downloads = try fx.path("downloads");

    // Standard multi-file layout: rTorrent directory is <parent>/<name>.
    const files = [_]FileSpec{
        .{ .path = &.{"alpha"}, .length = 3 },
        .{ .path = &.{"beta"}, .length = 7 },
    };
    const show_torrent = try torrentV1Multi(a, "My Show", &files, null);
    const show_meta = try parseMetainfoHash(a, show_torrent);
    try fx.write("downloads/My Show/beta", "1234567");
    try fx.write("session/show.torrent", show_torrent);
    var show_state: Builder = .{ .a = a };
    try show_state.raw("d");
    try show_state.kvBytes("directory", try fx.path("downloads/My Show"));
    try show_state.kvBytes("directory_base", downloads);
    try show_state.kvInt("state", 1);
    try show_state.kvBytes("custom1", "shows");
    try show_state.kvInt("chunks_done", 1);
    try show_state.raw("e");
    try fx.write("session/show.torrent.rtorrent", try show_state.finish());
    var show_resume: Builder = .{ .a = a };
    try show_resume.raw("d");
    try show_resume.key("files");
    try show_resume.raw("ld");
    try show_resume.kvInt("priority", 0);
    try show_resume.kvInt("completed", 0);
    try show_resume.kvInt("mtime", 0);
    try show_resume.raw("ed");
    try show_resume.kvInt("priority", 2);
    try show_resume.kvInt("completed", 7);
    try show_resume.kvInt("mtime", 123);
    try show_resume.raw("ee");
    try show_resume.kvBytes("bitfield", &.{0x80});
    try show_resume.raw("e");
    try fx.write("session/show.torrent.libtorrent_resume", try show_resume.finish());

    // Renamed root folder: flag renamed_root_directory conflict.
    const renamed_torrent = try torrentV1Multi(a, "Original", &files, null);
    try fx.write("downloads/Renamed/alpha", "abc");
    try fx.write("downloads/Renamed/beta", "1234567");
    try fx.write("session/renamed.torrent", renamed_torrent);
    var renamed_state: Builder = .{ .a = a };
    try renamed_state.raw("d");
    try renamed_state.kvBytes("directory", try fx.path("downloads/Renamed"));
    try renamed_state.kvBytes("directory_base", downloads);
    try renamed_state.kvInt("state", 1);
    try renamed_state.raw("e");
    try fx.write("session/renamed.torrent.rtorrent", try renamed_state.finish());
    var renamed_resume: Builder = .{ .a = a };
    try renamed_resume.raw("d");
    try renamed_resume.key("files");
    try renamed_resume.raw("ld");
    try renamed_resume.kvInt("priority", 1);
    try renamed_resume.raw("ed");
    try renamed_resume.kvInt("priority", 1);
    try renamed_resume.raw("ee");
    try renamed_resume.raw("e");
    try fx.write("session/renamed.torrent.libtorrent_resume", try renamed_resume.finish());

    // Corrupt state file.
    const corrupt_torrent = try torrentV1Single(a, "corrupt.bin", 5, null);
    try fx.write("session/corrupt.torrent", corrupt_torrent);
    try fx.write("session/corrupt.torrent.rtorrent", "not bencode");

    // Corrupt optional resume file: state still parses and data is ready.
    const corrupt_resume_torrent = try torrentV1Single(a, "resume.bin", 5, null);
    try fx.write("downloads/resume.bin", "hello");
    try fx.write("session/corrupt_resume.torrent", corrupt_resume_torrent);
    var corrupt_resume_state: Builder = .{ .a = a };
    try corrupt_resume_state.raw("d");
    try corrupt_resume_state.kvBytes("directory", downloads);
    try corrupt_resume_state.kvInt("state", 1);
    try corrupt_resume_state.raw("e");
    try fx.write("session/corrupt_resume.torrent.rtorrent", try corrupt_resume_state.finish());
    try fx.write("session/corrupt_resume.torrent.libtorrent_resume", "not bencode");

    const report = try importer.inspect(a, .{ .source_dir = rdir, .from = .rtorrent });
    try testing.expectEqual(@as(usize, 4), report.entries.len);
    var seen_show = false;
    var seen_renamed = false;
    var seen_corrupt = false;
    var seen_corrupt_resume = false;
    for (report.entries) |entry| {
        if (std.mem.eql(u8, entry.source_file, "show.torrent.rtorrent")) {
            seen_show = true;
            try testing.expectEqualStrings(downloads, entry.save_path);
            try testing.expectEqualStrings("shows", entry.category);
            try testing.expectEqual(@as(usize, 2), entry.file_priorities.len);
            try testing.expectEqual(@as(u8, 0), entry.file_priorities[0]);
            try testing.expectEqual(@as(u8, 6), entry.file_priorities[1]);
            try testing.expectEqual(@as(usize, 1), entry.skipped_files);
            try testing.expectEqual(@as(usize, 1), entry.files_present);
            try testing.expectEqual(@as(usize, 0), entry.files_missing);
            try testing.expectEqual(@as(u32, 1), entry.pieces_done);
            try testing.expectEqual(@as(u64, 7), entry.resume_completed_bytes);
            try testing.expectEqual(@as(i64, 123), entry.resume_latest_mtime);
            try testing.expectEqual(importer.DataStatus.ready, entry.data_status);
            try testing.expect(entry.eligible_for_skip_checking);
            try testing.expectEqual(@as(usize, 0), entry.warnings.len);
        } else if (std.mem.eql(u8, entry.source_file, "renamed.torrent.rtorrent")) {
            seen_renamed = true;
            try testing.expectEqualStrings(downloads, entry.save_path);
            try expectWarning(entry, "renamed_root_directory");
            try testing.expectEqual(importer.DataStatus.renamed_conflict, entry.data_status);
            try testing.expect(!entry.eligible_for_skip_checking);
        } else if (std.mem.eql(u8, entry.source_file, "corrupt.torrent.rtorrent")) {
            seen_corrupt = true;
            try expectWarning(entry, "corrupt_state_file");
            try testing.expectEqual(importer.DataStatus.unparseable, entry.data_status);
        } else if (std.mem.eql(u8, entry.source_file, "corrupt_resume.torrent.rtorrent")) {
            seen_corrupt_resume = true;
            try expectWarning(entry, "corrupt_resume_file");
            try testing.expectEqual(importer.DataStatus.ready, entry.data_status);
            try testing.expectEqual(@as(usize, 1), entry.file_priorities.len);
            try testing.expectEqual(@as(u8, 1), entry.file_priorities[0]);
        }
    }
    try testing.expect(seen_show and seen_renamed and seen_corrupt and seen_corrupt_resume);
    _ = show_meta;
}

test "path traversal torrent is a per-item error and does not abort the scan" {
    var fx = try Fixture.init();
    defer fx.deinit();
    const a = fx.a();
    const qdir = try fx.path("qbit");
    try fx.mkdir("qbit");

    const bad_files = [_]FileSpec{.{ .path = &.{ "..", "escape" }, .length = 5 }};
    const bad_torrent = try torrentV1Multi(a, "badroot", &bad_files, null);
    const bad_meta = try parseMetainfoHash(a, bad_torrent);
    try fx.write("qbit/badpath.torrent", bad_torrent);
    var bad_fr: Builder = .{ .a = a };
    try bad_fr.raw("d");
    try bad_fr.kvBytes("info-hash", &bad_meta.info_hash);
    try bad_fr.kvBytes("qBt-savePath", try fx.path("data"));
    try bad_fr.raw("e");
    try fx.write("qbit/badpath.fastresume", try bad_fr.finish());

    try fx.write("data/ok.bin", "hello");
    const good_torrent = try torrentV1Single(a, "ok.bin", 5, null);
    const good_meta = try parseMetainfoHash(a, good_torrent);
    try fx.write("qbit/good.torrent", good_torrent);
    var good_fr: Builder = .{ .a = a };
    try good_fr.raw("d");
    try good_fr.kvBytes("info-hash", &good_meta.info_hash);
    try good_fr.kvBytes("qBt-savePath", try fx.path("data"));
    try good_fr.raw("e");
    try fx.write("qbit/good.fastresume", try good_fr.finish());

    const report = try importer.inspect(a, .{ .source_dir = qdir });
    try testing.expectEqual(@as(usize, 2), report.entries.len);
    try testing.expectEqual(@as(usize, 1), report.summary.unparseable);
    try testing.expectEqual(@as(usize, 1), report.summary.ready_for_skip_checking);
    for (report.entries) |entry| {
        if (std.mem.eql(u8, entry.source_file, "badpath.fastresume")) {
            try expectWarning(entry, "invalid_path");
            try testing.expectEqual(importer.DataStatus.unparseable, entry.data_status);
            try testing.expect(!entry.eligible_for_skip_checking);
        } else {
            try testing.expectEqual(importer.DataStatus.ready, entry.data_status);
        }
    }
}

test "offline apply imports safe qBittorrent rows idempotently and restores them" {
    var fx = try Fixture.init();
    defer fx.deinit();
    const a = fx.a();
    const qdir = try fx.path("qbit-apply");
    const ready_meta_bytes = try torrentV1Single(a, "ready.bin", 5, "https://tracker.example/announce");
    const ready_meta = try parseMetainfoHash(a, ready_meta_bytes);
    try fx.write("qbit-apply/ready.torrent", ready_meta_bytes);
    try fx.write("data/ready.bin", "hello");
    const hybrid_bytes = try torrentHybridSingle(a, "hybrid.bin", 5);
    const hybrid_meta = try parseMetainfoHash(a, hybrid_bytes);
    const hybrid_v2 = hybrid_meta.info_hash_v2.?;
    try fx.write("qbit-apply/hybrid.torrent", hybrid_bytes);
    try fx.write("data/hybrid.bin", "hello");
    var hybrid_fr: Builder = .{ .a = a };
    try hybrid_fr.raw("d");
    try hybrid_fr.kvBytes("info-hash", &hybrid_meta.info_hash);
    try hybrid_fr.kvBytes("info-hash2", &hybrid_v2);
    try hybrid_fr.kvBytes("qBt-savePath", try fx.path("data"));
    try hybrid_fr.raw("e");
    try fx.write("qbit-apply/hybrid.fastresume", try hybrid_fr.finish());

    var ready_fr: Builder = .{ .a = a };
    try ready_fr.raw("d");
    try ready_fr.kvBytes("info-hash", &ready_meta.info_hash);
    try ready_fr.kvBytes("qBt-name", "Ready display");
    try ready_fr.kvBytes("qBt-savePath", try fx.path("data"));
    try ready_fr.kvBytes("qBt-downloadPath", try fx.path("incomplete"));
    try ready_fr.kvBytes("qBt-category", "library/movies");
    try ready_fr.kvStringList("qBt-tags", &.{ "imported", "private" });
    try ready_fr.kvInt("paused", 0);
    try ready_fr.kvIntList("file_priority", &.{6});
    try ready_fr.kvInt("max_download", 111);
    try ready_fr.kvInt("max_upload", 222);
    try ready_fr.kvInt("qBt-ratioLimit", 1750);
    try ready_fr.kvInt("qBt-seedingTimeLimit", 60);
    try ready_fr.kvInt("qBt-inactiveSeedingTimeLimit", 45);
    try ready_fr.kvBytes("qBt-shareLimitAction", "EnableSuperSeeding");
    try ready_fr.kvInt("sequential_download", 1);
    try ready_fr.kvInt("super_seeding", 1);
    try ready_fr.kvInt("total_uploaded", 1234);
    try ready_fr.kvInt("total_downloaded", 5678);
    try ready_fr.kvInt("added_time", 1000);
    try ready_fr.kvInt("completed_time", 2000);
    try ready_fr.kvInt("active_time", 300);
    try ready_fr.kvInt("seeding_time", 400);
    try ready_fr.kvTrackersOneTier(&.{"https://tracker.example/announce/REALPASSKEY"});
    try ready_fr.raw("e");
    const ready_state_bytes = try ready_fr.finish();
    try fx.write("qbit-apply/ready.fastresume", ready_state_bytes);

    const missing_bytes = try torrentV1Single(a, "missing.bin", 7, null);
    const missing_meta = try parseMetainfoHash(a, missing_bytes);
    try fx.write("qbit-apply/missing.torrent", missing_bytes);
    var missing_fr: Builder = .{ .a = a };
    try missing_fr.raw("d");
    try missing_fr.kvBytes("info-hash", &missing_meta.info_hash);
    try missing_fr.kvBytes("qBt-savePath", try fx.path("absent"));
    try missing_fr.kvInt("paused", 0);
    try missing_fr.raw("e");
    try fx.write("qbit-apply/missing.fastresume", try missing_fr.finish());

    const conflict_bytes = try torrentV1Single(a, "renamed.bin", 5, null);
    const conflict_meta = try parseMetainfoHash(a, conflict_bytes);
    try fx.write("data/renamed.bin", "hello");
    try fx.write("qbit-apply/renamed.torrent", conflict_bytes);
    var conflict_fr: Builder = .{ .a = a };
    try conflict_fr.raw("d");
    try conflict_fr.kvBytes("info-hash", &conflict_meta.info_hash);
    try conflict_fr.kvBytes("qBt-savePath", try fx.path("data"));
    try conflict_fr.kvStringList("mapped_files", &.{"renamed.bin"});
    try conflict_fr.raw("e");
    try fx.write("qbit-apply/renamed.fastresume", try conflict_fr.finish());

    const db_path = try fx.path("resume.db");
    const args = [_][]const u8{ "varuna-tools", "import", "--apply", "--resume-db", db_path, "--format", "json", qdir };
    const output = try runCli(testing.allocator, &args);
    defer testing.allocator.free(output);
    try testing.expect(std.mem.indexOf(u8, output, "REALPASSKEY") == null);
    const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, output, .{});
    defer parsed.deinit();
    const summary = parsed.value.object.get("apply_summary").?.object;
    try testing.expectEqual(@as(i64, 2), summary.get("imported").?.integer);
    try testing.expectEqual(@as(i64, 1), summary.get("skipped_incomplete").?.integer);
    try testing.expectEqual(@as(i64, 1), summary.get("skipped_conflict").?.integer);

    const db_z = try std.fmt.allocPrintSentinel(a, "{s}", .{db_path}, 0);
    var store = try varuna.storage.torrent_store.TorrentStore.open(db_z);
    const saved = try store.load(a, ready_meta.info_hash);
    try testing.expectEqualStrings("Ready display", saved.name);
    try testing.expectEqualStrings(try fx.path("data"), saved.save_path);
    try testing.expectEqualStrings(try fx.path("incomplete"), saved.download_path);
    try testing.expectEqualStrings("library/movies", saved.category);
    try testing.expectEqual(@as(usize, 2), saved.tags.len);
    try testing.expectEqual(varuna.storage.torrent_store.RunState.stopped, saved.run_state);
    try testing.expect(saved.sequential_download and saved.super_seeding);
    try testing.expectEqual(@as(u64, 111), saved.dl_limit);
    try testing.expectEqual(@as(u64, 222), saved.ul_limit);
    try testing.expectEqual(@as(f64, 1.75), saved.ratio_limit);
    try testing.expectEqual(@as(i64, 60), saved.seeding_time_limit);
    try testing.expectEqual(@as(i64, 45), saved.inactive_seeding_time_limit);
    try testing.expectEqual(varuna.share_limit_action.ShareLimitAction.enable_super_seeding, saved.share_limit_action);
    try testing.expectEqual(@as(i64, 400), saved.seeding_time);
    try testing.expectEqual(@as(i64, 400), saved.active_time);
    try testing.expectEqual(@as(i64, 0), saved.inactive_seeding_time);
    try testing.expectEqual(@as(i64, 1000), saved.added_on);
    try testing.expectEqual(@as(i64, 2000), saved.completed_on);
    try testing.expectEqualSlices(u8, &.{6}, saved.file_priorities);
    try testing.expect(!saved.files_created);
    try testing.expect(!saved.needs_recheck);
    try testing.expectEqualSlices(u8, &.{0x80}, saved.unchecked_pieces);
    try testing.expect(try store.hasTorrentIdentity(@as([20]u8, @splat(0xee)), hybrid_v2));
    const stats = try store.loadTransferStats(ready_meta.info_hash);
    try testing.expectEqual(@as(u64, 1234), stats.total_uploaded);
    try testing.expectEqual(@as(u64, 5678), stats.total_downloaded);
    try testing.expectEqual(@as(u64, 0), stats.total_wasted);
    try testing.expectEqual(@as(usize, 2), saved.trackers.len);
    var real_tracker_found = false;
    for (saved.trackers) |tracker| {
        if (std.mem.indexOf(u8, tracker.url, "REALPASSKEY") != null) real_tracker_found = true;
    }
    try testing.expect(real_tracker_found);

    // Second application is a no-op, including for the v1 primary key.
    const again = try runCli(testing.allocator, &args);
    defer testing.allocator.free(again);
    const again_parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, again, .{});
    defer again_parsed.deinit();
    try testing.expectEqual(@as(i64, 0), again_parsed.value.object.get("apply_summary").?.object.get("imported").?.integer);
    try testing.expectEqual(@as(i64, 2), again_parsed.value.object.get("apply_summary").?.object.get("skipped_existing").?.integer);
    store.close();

    // The real restorer must accept this resume row; restoring does not start
    // the session or perform tracker, DHT, peer, or payload I/O.
    var list_store = try varuna.storage.torrent_store.TorrentStore.open(db_z);
    const hashes = try list_store.list(a);
    list_store.close();
    const rng = varuna.runtime.Random.simRandom(0x1234);
    const Restorer = varuna.daemon.torrent_restorer.TorrentRestorerOf(varuna.io.backend.RealIO);
    var restorer = try Restorer.create(a, .{
        .db_path = db_z,
        .hashes = hashes,
        .deletions = &.{},
        .random = rng,
        .masquerade_as = null,
    });
    defer restorer.destroy();
    var restored_count: usize = 0;
    while (true) {
        if (restorer.take()) |restored| {
            switch (restored) {
                .torrent => |item| {
                    defer {
                        item.session.deinit();
                        a.destroy(item.session);
                        a.free(item.move_target);
                    }
                    try testing.expect(!item.session.is_unloadable);
                    try testing.expect(item.session.error_message == null);
                    try testing.expectEqual(varuna.storage.torrent_store.RunState.stopped, item.run_state);
                    restored_count += 1;
                },
                else => return error.RestorerDidNotRestoreTorrent,
            }
        } else if (restorer.isFinished()) {
            break;
        } else {
            std.Thread.yield() catch {};
        }
    }
    try testing.expectEqual(@as(usize, 2), restored_count);

    // Missing files stay out by default, then are imported stopped and marked
    // for a recheck when the operator opts in.
    const incomplete_args = [_][]const u8{ "varuna-tools", "import", "--apply", "--include-incomplete", "--resume-db", db_path, "--format", "json", qdir };
    const incomplete_output = try runCli(testing.allocator, &incomplete_args);
    defer testing.allocator.free(incomplete_output);
    const incomplete_parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, incomplete_output, .{});
    defer incomplete_parsed.deinit();
    try testing.expectEqual(@as(i64, 1), incomplete_parsed.value.object.get("apply_summary").?.object.get("imported").?.integer);

    var verify_store = try varuna.storage.torrent_store.TorrentStore.open(db_z);
    const incomplete_saved = try verify_store.load(a, missing_meta.info_hash);
    try testing.expectEqual(varuna.storage.torrent_store.RunState.stopped, incomplete_saved.run_state);
    try testing.expect(incomplete_saved.needs_recheck);
    try testing.expectEqual(@as(usize, 0), incomplete_saved.unchecked_pieces.len);
    verify_store.close();

    // No implicit destination is ever chosen.
    var error_out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer error_out.deinit();
    try testing.expectError(error.ResumeDbRequired, varuna.app.run(testing.allocator, &.{ "varuna-tools", "import", "--apply", qdir }, &error_out.writer));
    try testing.expect(std.mem.indexOf(u8, error_out.writer.buffered(), "--resume-db") != null);
    try testing.expectEqual(@as(u64, 5), (try fs.cwd().statFile(try fx.path("data/ready.bin"))).size);
    try testing.expectEqualSlices(u8, ready_state_bytes, try fs.cwd().readFileAlloc(a, try fx.path("qbit-apply/ready.fastresume"), 1 << 20));
}

test "offline rTorrent apply preserves active state and skips renamed roots" {
    var fx = try Fixture.init();
    defer fx.deinit();
    const a = fx.a();
    const rdir = try fx.path("rt-session");
    try fx.mkdir("rt-session");

    const single = try torrentV1Single(a, "one.bin", 5, null);
    const single_meta = try parseMetainfoHash(a, single);
    try fx.write("rt-session/one.torrent", single);
    try fx.write("rt-data/one.bin", "hello");
    var active: Builder = .{ .a = a };
    try active.raw("d");
    try active.kvBytes("directory", try fx.path("rt-data"));
    try active.kvInt("state", 1);
    try active.kvBytes("custom1", "films");
    try active.kvBytes("custom2", "tag%20one");
    try active.kvInt("custom_addtime", 50);
    try active.kvInt("timestamp.finished", 100);
    try active.kvInt("total_uploaded", 17);
    try active.kvInt("total_downloaded", 29);
    try active.raw("e");
    try fx.write("rt-session/one.torrent.rtorrent", try active.finish());
    var resume_builder: Builder = .{ .a = a };
    try resume_builder.raw("d");
    try resume_builder.key("files");
    try resume_builder.raw("ld");
    try resume_builder.kvInt("priority", 2);
    try resume_builder.raw("eee");
    try fx.write("rt-session/one.torrent.libtorrent_resume", try resume_builder.finish());

    const multi_files = [_]FileSpec{
        .{ .path = &.{"a"}, .length = 1 },
        .{ .path = &.{"b"}, .length = 1 },
    };
    const renamed = try torrentV1Multi(a, "RightRoot", &multi_files, null);
    try fx.write("rt-session/renamed.torrent", renamed);
    var renamed_state: Builder = .{ .a = a };
    try renamed_state.raw("d");
    try renamed_state.kvBytes("directory", try fx.path("wrong-root"));
    try renamed_state.kvBytes("directory_base", try fx.path("rt-data"));
    try renamed_state.kvInt("state", 1);
    try renamed_state.raw("e");
    try fx.write("rt-session/renamed.torrent.rtorrent", try renamed_state.finish());

    const db_path = try fx.path("rt-resume.db");
    const output = try runCli(testing.allocator, &.{
        "varuna-tools",  "import",   "--apply",  "--resume-db", db_path,
        "--start-state", "preserve", "--format", "json",        rdir,
    });
    defer testing.allocator.free(output);
    const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, output, .{});
    defer parsed.deinit();
    const summary = parsed.value.object.get("apply_summary").?.object;
    try testing.expectEqual(@as(i64, 1), summary.get("imported").?.integer);
    try testing.expectEqual(@as(i64, 1), summary.get("skipped_conflict").?.integer);

    const db_z = try std.fmt.allocPrintSentinel(a, "{s}", .{db_path}, 0);
    var store = try varuna.storage.torrent_store.TorrentStore.open(db_z);
    defer store.close();
    const saved = try store.load(a, single_meta.info_hash);
    try testing.expectEqual(varuna.storage.torrent_store.RunState.running, saved.run_state);
    try testing.expectEqualStrings("films", saved.category);
    try testing.expectEqual(@as(usize, 1), saved.tags.len);
    try testing.expectEqualStrings("tag one", saved.tags[0]);
    try testing.expectEqual(@as(i64, 100), saved.completed_on);
    try testing.expectEqualSlices(u8, &.{6}, saved.file_priorities);
    const stats = try store.loadTransferStats(single_meta.info_hash);
    try testing.expectEqual(@as(u64, 17), stats.total_uploaded);
    try testing.expectEqual(@as(u64, 29), stats.total_downloaded);
}

test "offline atomic apply rolls back all rows after a database write failure" {
    var fx = try Fixture.init();
    defer fx.deinit();
    const a = fx.a();
    const qdir = try fx.path("atomic-source");
    try fx.mkdir("atomic-source");
    try fx.write("atomic-data/one.bin", "hello");
    const torrent = try torrentV1Single(a, "one.bin", 5, null);
    const meta = try parseMetainfoHash(a, torrent);
    try fx.write("atomic-source/one.torrent", torrent);
    var state: Builder = .{ .a = a };
    try state.raw("d");
    try state.kvBytes("info-hash", &meta.info_hash);
    try state.kvBytes("qBt-savePath", try fx.path("atomic-data"));
    try state.kvBytes("qBt-category", "atomic");
    try state.raw("e");
    try fx.write("atomic-source/one.fastresume", try state.finish());

    const db_path = try fx.path("atomic.db");
    const db_z = try std.fmt.allocPrintSentinel(a, "{s}", .{db_path}, 0);
    {
        var initial = try varuna.storage.torrent_store.TorrentStore.open(db_z);
        initial.close();
    }
    const sqlite = varuna.storage.sqlite3;
    var raw_db: ?*sqlite.Db = null;
    try testing.expectEqual(sqlite.SQLITE_OK, sqlite.sqlite3_open_v2(db_z, &raw_db, sqlite.SQLITE_OPEN_READWRITE, null));
    defer _ = sqlite.sqlite3_close(raw_db.?);
    try sqlite.exec(raw_db.?, "CREATE TRIGGER fail_import_stats BEFORE INSERT ON transfer_stats BEGIN SELECT RAISE(ABORT, 'synthetic failure'); END");

    const output = try runCli(testing.allocator, &.{
        "varuna-tools", "import", "--apply", "--atomic", "--resume-db", db_path,
        "--format",     "json",   qdir,
    });
    defer testing.allocator.free(output);
    const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, output, .{});
    defer parsed.deinit();
    const summary = parsed.value.object.get("apply_summary").?.object;
    try testing.expectEqual(@as(i64, 1), summary.get("failed").?.integer);
    var store = try varuna.storage.torrent_store.TorrentStore.open(db_z);
    defer store.close();
    try testing.expectEqual(@as(usize, 0), (try store.list(a)).len);
}

test "CLI auto detection limit JSON help errors and read-only resume DB" {
    var fx = try Fixture.init();
    defer fx.deinit();
    const a = fx.a();

    // qBittorrent collection with two torrents and one orphan.
    const qdir = try fx.path("qbit");
    try fx.mkdir("qbit");
    try fx.write("data/a.bin", "hello");
    const a_torrent = try torrentV1Single(a, "a.bin", 5, null);
    const a_meta = try parseMetainfoHash(a, a_torrent);
    try fx.write("qbit/a.torrent", a_torrent);
    var a_fr: Builder = .{ .a = a };
    try a_fr.raw("d");
    try a_fr.kvBytes("info-hash", &a_meta.info_hash);
    try a_fr.kvBytes("qBt-savePath", try fx.path("data"));
    try a_fr.raw("e");
    try fx.write("qbit/a.fastresume", try a_fr.finish());

    const b_torrent = try torrentV1Single(a, "b.bin", 5, null);
    const b_meta = try parseMetainfoHash(a, b_torrent);
    try fx.write("qbit/b.torrent", b_torrent);
    var b_fr: Builder = .{ .a = a };
    try b_fr.raw("d");
    try b_fr.kvBytes("info-hash", &b_meta.info_hash);
    try b_fr.kvBytes("qBt-savePath", try fx.path("empty"));
    try b_fr.raw("e");
    try fx.write("qbit/b.fastresume", try b_fr.finish());
    try fx.write("qbit/orphan.torrent", try torrentV1Single(a, "orphan.bin", 5, null));

    const json_out = try runCli(testing.allocator, &.{ "varuna-tools", "import", "--format", "json", qdir });
    defer testing.allocator.free(json_out);
    const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, json_out, .{});
    defer parsed.deinit();
    const summary = parsed.value.object.get("summary").?.object;
    try testing.expectEqualStrings("qbittorrent", summary.get("source_client").?.string);
    try testing.expectEqual(@as(i64, 2), summary.get("discovered").?.integer);
    try testing.expectEqual(@as(i64, 2), summary.get("inspected").?.integer);
    try testing.expectEqual(@as(i64, 1), summary.get("ready_for_skip_checking").?.integer);
    try testing.expectEqual(@as(i64, 1), summary.get("missing_files").?.integer);
    try testing.expectEqual(@as(i64, 1), summary.get("orphan_torrents").?.integer);
    try testing.expectEqual(@as(usize, 2), parsed.value.object.get("torrents").?.array.items.len);

    const human_out = try runCli(testing.allocator, &.{ "varuna-tools", "import", qdir });
    defer testing.allocator.free(human_out);
    try testing.expect(std.mem.indexOf(u8, human_out, "source: qbittorrent") != null);
    try testing.expect(std.mem.indexOf(u8, human_out, "ready for skip_checking: 1") != null);

    const limited_out = try runCli(testing.allocator, &.{ "varuna-tools", "import", "--limit", "1", "--format", "json", qdir });
    defer testing.allocator.free(limited_out);
    const limited = try std.json.parseFromSlice(std.json.Value, testing.allocator, limited_out, .{});
    defer limited.deinit();
    try testing.expectEqual(@as(i64, 2), limited.value.object.get("summary").?.object.get("discovered").?.integer);
    try testing.expectEqual(@as(i64, 1), limited.value.object.get("summary").?.object.get("inspected").?.integer);
    try testing.expectEqual(@as(usize, 1), limited.value.object.get("torrents").?.array.items.len);

    // Auto-detect rTorrent in its own directory.
    const rdir = try fx.path("rtorrent");
    try fx.mkdir("rtorrent");
    try fx.write("rdata/r.bin", "hello");
    const r_torrent = try torrentV1Single(a, "r.bin", 5, null);
    try fx.write("rtorrent/r.torrent", r_torrent);
    var r_state: Builder = .{ .a = a };
    try r_state.raw("d");
    try r_state.kvBytes("directory", try fx.path("rdata"));
    try r_state.kvInt("state", 1);
    try r_state.raw("e");
    try fx.write("rtorrent/r.torrent.rtorrent", try r_state.finish());
    const r_out = try runCli(testing.allocator, &.{ "varuna-tools", "import", "--format", "json", rdir });
    defer testing.allocator.free(r_out);
    const r_parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, r_out, .{});
    defer r_parsed.deinit();
    try testing.expectEqualStrings("rtorrent", r_parsed.value.object.get("summary").?.object.get("source_client").?.string);
    try testing.expectEqual(@as(i64, 1), r_parsed.value.object.get("summary").?.object.get("ready_for_skip_checking").?.integer);

    // Ambiguous and empty directories fail clearly.
    const mixed = try fx.path("mixed");
    try fx.mkdir("mixed");
    try fx.write("mixed/x.fastresume", "de");
    try fx.write("mixed/y.torrent.rtorrent", "de");
    {
        var out: std.Io.Writer.Allocating = .init(testing.allocator);
        defer out.deinit();
        try testing.expectError(error.AmbiguousSourceClient, varuna.app.run(testing.allocator, &.{ "varuna-tools", "import", mixed }, &out.writer));
    }
    const empty = try fx.path("empty-dir");
    try fx.mkdir("empty-dir");
    {
        var out: std.Io.Writer.Allocating = .init(testing.allocator);
        defer out.deinit();
        try testing.expectError(error.NoTorrentsFound, varuna.app.run(testing.allocator, &.{ "varuna-tools", "import", empty }, &out.writer));
    }
    {
        var out: std.Io.Writer.Allocating = .init(testing.allocator);
        defer out.deinit();
        try testing.expectError(error.InvalidArguments, varuna.app.run(testing.allocator, &.{ "varuna-tools", "import" }, &out.writer));
        try testing.expectError(error.InvalidArguments, varuna.app.run(testing.allocator, &.{ "varuna-tools", "import", "--from", "bogus", qdir }, &out.writer));
        try testing.expectError(error.InvalidArguments, varuna.app.run(testing.allocator, &.{ "varuna-tools", "import", "--limit", "x", qdir }, &out.writer));
        try testing.expectError(error.InvalidArguments, varuna.app.run(testing.allocator, &.{ "varuna-tools", "import", "--path-map", "noequals", qdir }, &out.writer));
    }

    const data_path = try fx.path("data");
    const map_arg = try std.fmt.allocPrint(a, "{s}={s}", .{ data_path, data_path });
    const mapped_out = try runCli(testing.allocator, &.{ "varuna-tools", "import", "--path-map", map_arg, "--format", "json", qdir });
    defer testing.allocator.free(mapped_out);
    const mapped_parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, mapped_out, .{});
    defer mapped_parsed.deinit();
    try testing.expectEqual(@as(usize, 2), mapped_parsed.value.object.get("torrents").?.array.items.len);

    const help = try runCli(testing.allocator, &.{ "varuna-tools", "import", "--help" });
    defer testing.allocator.free(help);
    try testing.expect(std.mem.indexOf(u8, help, "varuna-tools import") != null);
    try testing.expect(std.mem.indexOf(u8, help, "--path-map") != null);
    try testing.expect(std.mem.indexOf(u8, help, "--resume-db") != null);

    // --resume-db: create a real Varuna resume DB, then check it read-only.
    const db_path = try fx.path("resume.db");
    const db_z = try std.fmt.allocPrintSentinel(a, "{s}", .{db_path}, 0);
    {
        var store = try varuna.storage.torrent_store.TorrentStore.open(db_z);
        defer store.close();
        try store.apply(&.{.{ .add = .{ .torrent = .{
            .info_hash = a_meta.info_hash,
            .source = .{ .metainfo = a_torrent },
            .name = "a.bin",
            .save_path = try fx.path("data"),
            .added_on = 1,
        } } }});
    }
    const before = try fs.cwd().readFileAlloc(a, db_path, 4 << 20);
    const db_out = try runCli(testing.allocator, &.{ "varuna-tools", "import", "--resume-db", db_path, "--format", "json", qdir });
    defer testing.allocator.free(db_out);
    const db_parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, db_out, .{});
    defer db_parsed.deinit();
    try testing.expectEqual(@as(i64, 1), db_parsed.value.object.get("summary").?.object.get("already_imported").?.integer);
    var imported_found = false;
    for (db_parsed.value.object.get("torrents").?.array.items) |item| {
        if (std.mem.eql(u8, item.object.get("source_file").?.string, "a.fastresume")) {
            try testing.expect(item.object.get("already_imported").?.bool);
            imported_found = true;
        } else {
            try testing.expect(!item.object.get("already_imported").?.bool);
        }
    }
    try testing.expect(imported_found);
    const after = try fs.cwd().readFileAlloc(a, db_path, 4 << 20);
    try testing.expectEqualSlices(u8, before, after);

    // A missing resume DB is an error and is never created.
    const missing_db = try fx.path("missing.db");
    {
        var out: std.Io.Writer.Allocating = .init(testing.allocator);
        defer out.deinit();
        try testing.expectError(error.ResumeDbNotFound, varuna.app.run(testing.allocator, &.{ "varuna-tools", "import", "--resume-db", missing_db, qdir }, &out.writer));
    }
    try testing.expectError(error.FileNotFound, fs.cwd().statFile(missing_db));
}
