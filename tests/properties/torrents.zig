//! .torrent files: what is written is what is read, and which bytes of which
//! file are in which piece.

const std = @import("std");
const fs = @import("fs_compat");
const varuna = @import("varuna");
const hegel = @import("hegel");
const harness = @import("harness.zig");
const inputs = @import("inputs.zig");
const Allocator = std.mem.Allocator;
const TestCase = hegel.TestCase;
const gen = hegel.gen;
const bencode = varuna.torrent.bencode;
const metainfo = varuna.torrent.metainfo;
const merkle = varuna.torrent.merkle;
const layouts = varuna.torrent.layout;
const manifests = varuna.storage.manifest;
const Metainfo = metainfo.Metainfo;
const Value = bencode.Value;
const Entry = Value.Entry;

/// A torrent file, and what its parser must say about it.
const Torrent = struct {
    text: []const u8,
    info: []const u8,
    expected: Metainfo,
};

const Torrents = struct {
    pub const Value = Torrent;

    pub fn generate(_: Torrents, tc: *TestCase) hegel.DrawError!Torrent {
        const a = tc.allocator();
        const version = try tc.draw(gen.sampledFrom(metainfo.TorrentVersion, &.{ .v1, .v2, .hybrid }));
        const piece_length = try tc.draw(gen.sampledFrom(u32, if (version == .v1) &.{ 1, 2, 3, 16, 16 * 1024 } else &.{ 16 * 1024, 32 * 1024 }));
        const name = try tc.draw(inputs.Text{ .max = 20 });
        const in_folder = try tc.draw(gen.booleans());

        const lengths = try tc.draw(gen.lists(gen.integers(u64, .{ .max = 3 * piece_length + 1 }), .{
            .min_size = 1,
            .max_size = if (in_folder) 6 else 1,
        }));
        const files = inputs.oom(a.alloc(Metainfo.File, lengths.len));
        var total: u64 = 0;
        for (files, lengths, 0..) |*file, length, i| {
            // The files of a hybrid torrent begin with a piece, as in its v2 part.
            const padding = if (version == .hybrid) std.mem.alignForward(u64, total, piece_length) - total else 0;
            total += padding + length;
            if (!in_folder) {
                file.* = .{ .length = length, .path = inputs.oom(a.dupe([]const u8, &.{name})) };
                continue;
            }
            const names = try tc.draw(gen.lists(inputs.Text{ .max = 10 }, .{ .max_size = 2 }));
            // Different paths in the order of a file tree, and never an empty name.
            const path = inputs.oom(a.alloc([]const u8, names.len + 1));
            path[0] = inputs.oom(std.fmt.allocPrint(a, "{d}", .{i}));
            for (path[1..], names) |*part, text| part.* = inputs.concat(tc, &.{ "_", text });
            file.* = .{ .length = length, .path = path, .padding_before = padding };
        }
        const padding_at_end = if (version == .hybrid and in_folder and try tc.draw(gen.booleans()))
            std.mem.alignForward(u64, total, piece_length) - total
        else
            0;
        total += padding_at_end;
        // A v2 file tree cannot say that a lone file at its top is in a folder.
        const lone_file_has_folder = files.len == 1 and in_folder and (version != .v2 or files[0].path.len > 1);
        const v2_files = inputs.oom(a.alloc(metainfo.V2File, files.len));
        for (v2_files, files) |*v2, file| v2.* = .{
            .path = file.path,
            .length = file.length,
            // Zeros mean that there is none.
            .pieces_root = if (file.length == 0) @splat(0) else ("r".* ++ (try tc.draw(gen.bytes(.{ .min_size = 31, .max_size = 31 })))[0..31].*),
        };
        // An empty name means something else in a file tree, and a v1 torrent
        // without data has no pieces.
        try tc.assume(name.len > 0 or version == .v1 or in_folder);
        try tc.assume(total > 0 or version == .v2);

        const pieces = inputs.oom(a.alloc(u8, if (version == .v2) 0 else 20 * @as(usize, @intCast((total + piece_length - 1) / piece_length))));
        for (pieces, 0..) |*byte, i| byte.* = @truncate(i / 20);

        var expected: Metainfo = .{
            .info_hash = undefined,
            .announce = try maybe(tc),
            .announce_list = try tc.draw(gen.lists(inputs.Text{ .max = 30 }, .{ .max_size = 3 })),
            .url_list = try tc.draw(gen.lists(inputs.Text{ .max = 30 }, .{ .max_size = 3 })),
            .http_seeds = try tc.draw(gen.lists(inputs.Text{ .max = 30 }, .{ .max_size = 3 })),
            .comment = try maybe(tc),
            .created_by = try maybe(tc),
            .creation_date = if (try tc.draw(gen.booleans())) try tc.draw(gen.integers(i64, .{ .min = 0 })) else null,
            .name = name,
            .piece_length = piece_length,
            .pieces = pieces,
            .private = try tc.draw(gen.booleans()),
            .files = files,
            .padding_at_end = padding_at_end,
            .version = version,
            .file_tree_v2 = if (version == .v1) null else v2_files,
            .lone_file_has_folder = lone_file_has_folder,
        };
        const info = try inputs.encode(tc, infoOf(a, expected, in_folder));
        std.crypto.hash.Sha1.hash(info, &expected.info_hash, .{});
        if (version != .v1) {
            expected.info_hash_v2 = @splat(0);
            std.crypto.hash.sha2.Sha256.hash(info, &expected.info_hash_v2.?, .{});
            if (version == .v2) expected.info_hash = expected.info_hash_v2.?[0..20].*;
        }

        var root: std.ArrayList(Entry) = .empty;
        if (expected.announce) |url| put(a, &root, "announce", .{ .bytes = url });
        // One tier for each URL.
        const tiers = inputs.oom(a.alloc(bencode.Value, expected.announce_list.len));
        for (tiers, expected.announce_list) |*tier, url| tier.* = strings(a, &.{url});
        put(a, &root, "announce-list", .{ .list = tiers });
        if (expected.comment) |text| put(a, &root, "comment", .{ .bytes = text });
        if (expected.created_by) |text| put(a, &root, "created by", .{ .bytes = text });
        if (expected.creation_date) |date| put(a, &root, "creation date", .{ .integer = date });
        put(a, &root, "httpseeds", strings(a, expected.http_seeds));
        put(a, &root, "url-list", strings(a, expected.url_list));
        // `info` is written already, so it goes in as text.
        const rest = try inputs.encode(tc, .{ .dict = root.items });
        return .{
            .text = inputs.concat(tc, &.{ rest[0 .. rest.len - 1], "4:info", info, "e" }),
            .info = info,
            .expected = expected,
        };
    }

    fn maybe(tc: *TestCase) hegel.DrawError!?[]const u8 {
        return if (try tc.draw(gen.booleans())) try tc.draw(inputs.Text{ .max = 30 }) else null;
    }

    fn infoOf(a: Allocator, torrent: Metainfo, in_folder: bool) bencode.Value {
        var info: std.ArrayList(Entry) = .empty;
        if (torrent.file_tree_v2) |v2_files| {
            const tree = inputs.oom(a.alloc(Entry, v2_files.len));
            for (tree, v2_files) |*top, file| {
                var leaf: std.ArrayList(Entry) = .empty;
                put(a, &leaf, "length", .{ .integer = @intCast(file.length) });
                if (file.length > 0) put(a, &leaf, "pieces root", .{ .bytes = inputs.oom(a.dupe(u8, &file.pieces_root)) });
                var node: bencode.Value = dict(a, "", .{ .dict = leaf.items });
                var i = file.path.len;
                while (i > 1) : (i -= 1) node = dict(a, file.path[i - 1], node);
                top.* = .{ .key = file.path[0], .value = node };
            }
            put(a, &info, "file tree", .{ .dict = tree });
            put(a, &info, "meta version", .{ .integer = 2 });
        }
        if (torrent.version != .v2) {
            if (in_folder) {
                var list: std.ArrayList(bencode.Value) = .empty;
                for (torrent.files) |file| {
                    if (file.padding_before > 0) inputs.oom(list.append(a, paddingFile(a, file.padding_before)));
                    var entry: std.ArrayList(Entry) = .empty;
                    put(a, &entry, "length", .{ .integer = @intCast(file.length) });
                    put(a, &entry, "path", strings(a, file.path));
                    inputs.oom(list.append(a, .{ .dict = entry.items }));
                }
                if (torrent.padding_at_end > 0) inputs.oom(list.append(a, paddingFile(a, torrent.padding_at_end)));
                put(a, &info, "files", .{ .list = list.items });
            } else put(a, &info, "length", .{ .integer = @intCast(torrent.files[0].length) });
        }
        put(a, &info, "name", .{ .bytes = torrent.name });
        put(a, &info, "piece length", .{ .integer = torrent.piece_length });
        if (torrent.version != .v2) put(a, &info, "pieces", .{ .bytes = torrent.pieces });
        if (torrent.private) put(a, &info, "private", .{ .integer = 1 });
        return .{ .dict = info.items };
    }

    fn paddingFile(a: Allocator, length: u64) bencode.Value {
        var entry: std.ArrayList(Entry) = .empty;
        put(a, &entry, "attr", .{ .bytes = "p" });
        put(a, &entry, "length", .{ .integer = @intCast(length) });
        put(a, &entry, "path", strings(a, &.{ ".pad", "0" }));
        return .{ .dict = entry.items };
    }

    fn put(a: Allocator, entries: *std.ArrayList(Entry), key: []const u8, value: bencode.Value) void {
        inputs.oom(entries.append(a, .{ .key = key, .value = value }));
    }

    fn dict(a: Allocator, key: []const u8, value: bencode.Value) bencode.Value {
        return .{ .dict = inputs.oom(a.dupe(Entry, &.{.{ .key = key, .value = value }})) };
    }

    fn strings(a: Allocator, texts: []const []const u8) bencode.Value {
        const list = inputs.oom(a.alloc(bencode.Value, texts.len));
        for (list, texts) |*item, text| item.* = .{ .bytes = text };
        return .{ .list = list };
    }
};

/// A torrent file with one part replaced.
const RudeTorrent = struct {
    pub const Value = []const u8;
    pub fn generate(_: RudeTorrent, tc: *TestCase) hegel.DrawError![]const u8 {
        const valid = (try tc.draw(Torrents{})).text;
        // The first folder of a file is often called 0.
        if (try tc.draw(gen.booleans())) if (std.mem.find(u8, valid, "1:0")) |at| {
            const name = try tc.draw(gen.sampledFrom([]const u8, &.{ "2:..", "1:.", "0:", "4:../a", "2:a\x00" }));
            return inputs.concat(tc, &.{ valid[0..at], name, valid[at + 3 ..] });
        };
        const at = try tc.draw(gen.integers(usize, .{ .max = valid.len }));
        const until = @min(valid.len, at + try tc.draw(gen.integers(usize, .{ .max = 3 })));
        return inputs.concat(tc, &.{ valid[0..at], try tc.draw(inputs.BencodeText{}), valid[until..] });
    }
};

test "a torrent file parses to what was written in it" {
    try harness.check(@src(), struct {
        fn property(tc: *TestCase) !void {
            try harness.call(tc, 1 << 20, same, .{try tc.draw(Torrents{})});
        }
        fn same(a: Allocator, torrent: Torrent) !void {
            const parsed = try metainfo.parse(a, torrent.text);
            defer metainfo.freeMetainfo(a, parsed);
            try std.testing.expectEqualDeep(torrent.expected, parsed);

            // The same without the hashes, for a torrent that only seeds.
            const seeding = try metainfo.parseSeedingOnly(a, torrent.text);
            defer metainfo.freeMetainfo(a, seeding);
            var expected = torrent.expected;
            expected.pieces = "";
            try std.testing.expectEqualDeep(expected, seeding);
            try std.testing.expectEqual(try parsed.pieceCount(), try seeding.pieceCount());
        }
    }.property);
}

test "the info-hash is of the dictionary that was parsed" {
    try harness.check(@src(), struct {
        fn property(tc: *TestCase) !void {
            // The word comes again as a key, or somewhere inside.
            const torrent = try tc.draw(Torrents{});
            const other = (try tc.draw(Torrents{})).info;
            const extra = try tc.draw(gen.sampledFrom([2][]const u8, &.{ .{ "4:info", "" }, .{ "1:ad4:info", "e" }, .{ "4:Info", "" }, .{ "1:al4:info", "e" } }));
            const more = inputs.concat(tc, &.{ extra[0], other, extra[1] });
            const before = try tc.draw(gen.booleans());
            const text = inputs.concat(tc, &.{ "d", if (before) more else "", "4:info", torrent.info, if (before) "" else more, "e" });
            try harness.call(tc, 1 << 20, same, .{ tc, text });
        }
        fn same(a: Allocator, tc: *TestCase, text: []const u8) !void {
            const parsed = try metainfo.parse(a, text);
            defer metainfo.freeMetainfo(a, parsed);
            const info = try bencode.parse(a, try varuna.torrent.info_hash.findInfoBytes(text));
            defer bencode.freeValue(a, info);
            const name = bencode.dictGet(info.dict, "name") orelse return tc.fail("no name in the info that was hashed", .{});
            try tc.expectEqualSlices(u8, parsed.name, name.bytes);
            const length = bencode.dictGet(info.dict, "piece length") orelse return tc.fail("no piece length in the info that was hashed", .{});
            try std.testing.expectEqual(parsed.piece_length, length.integer);
        }
    }.property);
}

test "the v2 hashes of a torrent that we make are those of its pieces" {
    try harness.checkSlow(@src(), struct {
        fn property(tc: *TestCase) !void {
            const piece_length = try tc.draw(gen.sampledFrom(u32, &.{ 16 * 1024, 32 * 1024, 64 * 1024 }));
            // Around the end of a block, where the last piece has fewer of them.
            const blocks = try tc.draw(gen.integers(usize, .{ .max = 14 }));
            const more = try tc.draw(gen.sampledFrom(usize, &.{ 1, 16 * 1024 - 1, 16 * 1024 }));
            const data = inputs.oom(tc.allocator().alloc(u8, blocks * 16 * 1024 + more));
            // Different in each block.
            for (data, 0..) |*byte, i| byte.* = @truncate(i ^ (i >> 14));
            try harness.call(tc, 1 << 20, same, .{ tc, data, piece_length });
        }
        fn same(a: Allocator, tc: *TestCase, data: []const u8, piece_length: u32) !void {
            var tmp = fs.tmpDir(.{});
            defer tmp.cleanup();
            try tmp.dir.writeFile(.{ .sub_path = "file", .data = data });
            var buffer: [100]u8 = undefined;
            const path = try std.fmt.bufPrint(&buffer, ".zig-cache/tmp/{s}/file", .{tmp.sub_path});
            const text = try varuna.torrent.create.createSingleFile(a, path, .{
                .announce_url = "http://t.example",
                .piece_length = piece_length,
                .hybrid = true,
                .threads = 1,
            }, null);
            defer a.free(text);
            const parsed = try metainfo.parse(a, text);
            defer metainfo.freeMetainfo(a, parsed);
            const file = parsed.file_tree_v2.?[0];
            const leaves = merkle.leavesPerPiece(piece_length, data.len);
            if (data.len <= piece_length) {
                try std.testing.expectEqual(null, file.piece_layer);
                return tc.expectEqual(merkle.pieceHash(data, leaves), file.pieces_root);
            }
            var pieces = std.mem.window(u8, data, piece_length, piece_length);
            for (file.piece_layer.?) |hash| try tc.expectEqual(merkle.pieceHash(pieces.next().?, leaves), hash);
            try std.testing.expectEqual(null, pieces.next());
        }
    }.property);
}

test "every byte of every file is in one piece, at one place" {
    try harness.check(@src(), struct {
        fn property(tc: *TestCase) !void {
            try harness.call(tc, 1 << 20, covered, .{ tc, (try tc.draw(Torrents{})).expected });
        }
        fn covered(a: Allocator, tc: *TestCase, info: Metainfo) !void {
            const layout = layouts.build(a, &info) catch |err| {
                if (err == error.EmptyTorrentData and info.totalSize() == 0) return;
                return err;
            };
            defer layouts.freeLayout(a, layout);

            // The next byte that no piece has had: of the files in order.
            var file: usize = 0;
            var offset: u64 = 0;
            var sum: u64 = 0;
            for (0..layout.piece_count) |index| {
                const piece: u32 = @intCast(index);
                const size = try layout.pieceSize(piece);
                if (size == 0 or size > layout.piece_length) return tc.fail("piece {d} has {d} bytes", .{ piece, size });
                try std.testing.expectEqual(sum, try layout.pieceOffset(piece));

                const buffer = try a.alloc(layouts.Layout.Span, layout.files.len);
                defer a.free(buffer);
                const spans = try layout.mapPiece(piece, buffer);
                try std.testing.expectEqual(try layout.pieceSpanCount(piece), spans.len);
                var in_piece: u32 = 0;
                for (spans) |span| {
                    while (offset == layout.files[file].length) : (file += 1) offset = 0;
                    try std.testing.expectEqual(layouts.Layout.Span{
                        .file_index = @intCast(file),
                        .file_offset = offset,
                        .piece_offset = in_piece,
                        .torrent_offset = sum,
                        .length = span.length,
                    }, span);
                    if (span.length == 0) return tc.fail("piece {d} has an empty span", .{piece});
                    offset += span.length;
                    in_piece += span.length;
                    sum += span.length;
                }
                // Padding has no span. Here it only fills the last piece of a file.
                if (info.version == .hybrid and offset == layout.files[file].length) {
                    sum += size - in_piece;
                    in_piece = size;
                }
                try std.testing.expectEqual(size, in_piece);
                // Only a v2 file starts a new piece.
                if (info.version == .v2 and offset % layout.piece_length != 0) try std.testing.expectEqual(layout.files[file].length, offset);
            }
            try std.testing.expectEqual(info.totalSize(), sum);
        }
    }.property);
}

test "any torrent file is refused, or has its files in its folder" {
    try harness.check(@src(), struct {
        fn property(tc: *TestCase) !void {
            const text = if (try tc.draw(gen.booleans())) (try tc.draw(Torrents{})).text else try tc.draw(RudeTorrent{});
            try harness.call(tc, 1 << 20, inside, .{ tc, text });
        }
        fn inside(a: Allocator, tc: *TestCase, text: []const u8) !void {
            load(a, tc, text) catch |err| if (err == error.OutOfMemory or err == error.HegelPropertyFailed) return err;
        }
        fn load(a: Allocator, tc: *TestCase, text: []const u8) !void {
            const root = "/downloads";
            const info = try metainfo.parse(a, text);
            defer metainfo.freeMetainfo(a, info);
            const layout = try layouts.build(a, &info);
            defer layouts.freeLayout(a, layout);
            const manifest = try manifests.build(a, root, info, layout);
            defer manifests.freeManifest(a, manifest);
            for (manifest.files) |file| {
                const resolved = try std.fs.path.resolve(a, &.{file.full_path});
                defer a.free(resolved);
                const ok = std.mem.startsWith(u8, resolved, root ++ "/") and
                    std.mem.eql(u8, resolved[root.len + 1 ..], file.relative_path) and
                    std.mem.findScalar(u8, resolved, 0) == null;
                if (!ok) return tc.fail("a file is at {f}", .{std.zig.fmtString(file.full_path)});
            }
        }
    }.property);
}
