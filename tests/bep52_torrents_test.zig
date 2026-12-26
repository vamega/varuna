//! The torrents that libtorrent tests its own parser with
//! (`testdata/torrents/bep52`). varuna takes and refuses the same ones, except
//! where a comment says why not.

const std = @import("std");
const printReport = @import("logging").report;
const varuna = @import("varuna");
const fs = @import("fs_compat");
const metainfo = varuna.torrent.metainfo;
const Session = varuna.torrent.session.Session;
const testing = std.testing;

const Case = struct { []const u8, ?anyerror };

const cases = [_]Case{
    .{ "empty-files-1", null },
    .{ "empty-files-2", null },
    .{ "empty-files-3", null },
    .{ "empty-files-4", null },
    .{ "empty-files-5", null },
    .{ "v2_empty_file", null },
    .{ "v2_hybrid", null },
    .{ "v2_hybrid-missing-tailpad", null },
    .{ "v2_incomplete_piece_layer", null },
    .{ "v2_multipiece_file", null },
    .{ "v2_no_piece_layers", null },
    .{ "v2_only", null },
    .{ "v2_symlinks", null },

    .{ "v2_bad_file_alignment", error.HybridFilesDiffer },
    .{ "v2_mismatching_metadata", error.HybridFilesDiffer },
    .{ "v2_empty_filename", error.InvalidFileTreeEntry },
    .{ "v2_invalid_file", error.InvalidFileTreeEntry },
    .{ "v2_deep_recursion", error.InvalidBencode },
    .{ "v2_unordered_files", error.UnsortedFileTree },
    .{ "v2_invalid_pad_file", error.PaddingInFileTree },
    .{ "v2_zero_root", error.MissingPiecesRoot },
    .{ "v2_zero_root_small", error.MissingPiecesRoot },
    .{ "v2_no_power2_piece", error.InvalidPieceLength },
    .{ "v2_piece_size", error.InvalidPieceLength },
    .{ "v2_non_multiple_piece_layer", error.InvalidPieceLayer },
    .{ "v2_invalid_piece_layer_root", error.InvalidPieceLayer },
    .{ "v2_invalid_piece_layer_size", error.InvalidPieceLayer },
    .{ "v2_large_file", error.InvalidPieceLayer },
    .{ "v2_large_offset", error.InvalidPieceLayer },
    .{ "v2_invalid_root_hash", error.InvalidPieceLayer },
    .{ "v2_invalid_piece_layer", error.UnexpectedBencodeType },
    // Its zeros before a number do no harm.
    .{ "v2_overlong_integer", null },

    // A layer for a file that is not there does no harm.
    .{ "v2_unknown_piece_layer_entry", null },
    .{ "v2_piece_layer_invalid_file_hash", null },
    // libtorrent changes such names. We never have, also not in v1 torrents.
    .{ "v2_invalid_filename", error.InvalidPathComponent },
    .{ "v2_invalid_filename2", error.InvalidPathComponent },
};

test "v2 and hybrid torrents load or fail as in libtorrent" {
    const allocator = testing.allocator;
    var wrong: usize = 0;
    for (cases) |case| {
        const name, const expected = case;
        const path = try std.fmt.allocPrint(allocator, "testdata/torrents/bep52/{s}.torrent", .{name});
        defer allocator.free(path);
        const bytes = try fs.cwd().readFileAlloc(allocator, path, 1 << 20);
        defer allocator.free(bytes);
        const result = Session.load(allocator, bytes, "/srv");
        const actual: ?anyerror = if (result) |session| blk: {
            session.deinit(allocator);
            break :blk null;
        } else |err| err;
        if (std.meta.eql(actual, expected)) continue;
        printReport("{s}: {?} instead of {?}\n", .{ name, actual, expected });
        wrong += 1;
    }
    try testing.expectEqual(0, wrong);
}
