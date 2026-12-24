//! The payload of the harder transfer scenarios: a directory whose files have
//! awkward sizes, so that pieces span files and files span pieces, and awkward
//! names, which must survive URLs, forms and JSON.

const std = @import("std");
const Shell = @import("shell.zig");
const harness = @import("harness.zig");
const fs = @import("fs_compat");

const Fixture = @This();

pub const piece_length = 64 * 1024;

/// Name of the torrent and of its directory.
pub const name = "pay load & co+#1 50%41 \u{e9}\u{4e2d}";

const File = struct { path: []const u8, size: u64 };

/// In the order of the torrent, which sorts by path.
const files = [_]File{
    .{ .path = "02 one byte.bin", .size = 1 },
    .{ .path = "03+one+piece.bin", .size = piece_length },
    .{ .path = "04 under & a=piece.bin", .size = piece_length - 1 },
    .{ .path = "05 tiny #5/a.bin", .size = 100 },
    .{ .path = "05 tiny #5/b%20b.bin", .size = 101 },
    .{ .path = "05 tiny #5/c?c.bin", .size = 16 * 1024 + 1 },
    .{ .path = "05 tiny #5/d;d.bin", .size = 7 },
    .{ .path = "06-deep/\u{fc}ber/big \u{65e5}\u{672c}.bin", .size = 20 * 1024 * 1024 + 123 },
    .{ .path = "07-over-100%.bin", .size = piece_length + 1 },
    .{ .path = "08-medium.bin", .size = 8 * 1024 * 1024 + 7 },
    .{ .path = "09-tail.bin", .size = 1024 * 1024 - 5 },
};

pub const total_size = blk: {
    var sum: u64 = 0;
    for (files) |file| sum += file.size;
    break :blk sum;
};

pub const piece_count = std.math.divCeil(u64, total_size, piece_length) catch unreachable;

/// Directory that holds the complete payload directory.
root: []const u8,
torrent: []const u8,
info_hash: []const u8,

/// Writes the payload and its torrent below `dir`. The seed keeps payloads of
/// one run apart.
pub fn create(shell: *Shell, dir: []const u8, tracker_url: []const u8, seed: u64) !Fixture {
    const root = try writePayload(shell, dir, seed);
    return try fromPayload(shell, dir, root, tracker_url);
}

/// Like `create`, with an empty file in the payload.
pub fn createWithEmptyFile(shell: *Shell, dir: []const u8, tracker_url: []const u8, seed: u64) !Fixture {
    const root = try writePayload(shell, dir, seed);
    try shell.writeFile(try shell.path(&.{ root, name, "01-empty.bin" }), "");
    return try fromPayload(shell, dir, root, tracker_url);
}

fn fromPayload(shell: *Shell, dir: []const u8, root: []const u8, tracker_url: []const u8) !Fixture {
    const torrent = try shell.path(&.{ dir, "payload.torrent" });
    try harness.createTorrent(shell, try shell.path(&.{ root, name }), torrent, tracker_url, null, piece_length);
    return .{ .root = root, .torrent = torrent, .info_hash = try harness.torrentInfoHash(shell, torrent) };
}

/// Writes the payload directory below `dir` and returns its parent.
pub fn writePayload(shell: *Shell, dir: []const u8, seed: u64) ![]const u8 {
    const root = try shell.path(&.{ dir, "source" });
    for (files, 0..) |file, i| {
        const path = try shell.path(&.{ root, name, file.path });
        try shell.makePath(fs.path.dirname(path).?);
        try harness.writeRandomFile(path, file.size, seed * files.len + i);
    }
    return root;
}

/// The payload as one stream, in the order of the torrent.
pub fn readAll(self: Fixture, shell: *Shell) ![]const u8 {
    const arena = shell.arena.allocator();
    const all = try arena.alloc(u8, total_size);
    var start: usize = 0;
    for (files) |file| {
        var in = try fs.cwd().openFile(try shell.path(&.{ self.root, name, file.path }), .{});
        defer in.close();
        const size: usize = @intCast(file.size);
        if (try in.readAll(all[start..][0..size]) != size) return error.EndOfStream;
        start += size;
    }
    return all;
}

/// Copies the complete payload into a data directory.
pub fn copyTo(self: Fixture, shell: *Shell, data_dir: []const u8) !void {
    try shell.exec(&.{ "cp", "-r", try shell.path(&.{ self.root, name }), data_dir }, .{});
}

/// Fails unless the data directory holds exactly the payload.
pub fn expectIn(self: Fixture, shell: *Shell, data_dir: []const u8) !void {
    try shell.exec(&.{ "diff", "-r", try shell.path(&.{ self.root, name }), try shell.path(&.{ data_dir, name }) }, .{});
}

/// Puts the right bytes back after `damage`, into the same files.
pub fn repair(self: Fixture, shell: *Shell, data_dir: []const u8) !void {
    const all = try self.readAll(shell);
    var start: usize = 0;
    for (files) |file| {
        var out = try fs.cwd().openFile(try shell.path(&.{ data_dir, name, file.path }), .{ .mode = .write_only });
        defer out.close();
        const size: usize = @intCast(file.size);
        try out.pwriteAll(all[start..][0..size], 0);
        start += size;
    }
}

/// Overwrites the pieces for which `damaged` is true, in a copy of the payload.
pub fn damage(shell: *Shell, data_dir: []const u8, damaged: *const fn (piece: u64) bool) !void {
    const junk: [piece_length]u8 = @splat(0xA5);
    var file_start: u64 = 0;
    for (files) |file| {
        defer file_start += file.size;
        var out = try fs.cwd().openFile(try shell.path(&.{ data_dir, name, file.path }), .{ .mode = .write_only });
        defer out.close();
        var piece = file_start / piece_length;
        while (piece * piece_length < file_start + file.size) : (piece += 1) {
            if (!damaged(piece)) continue;
            const start = @max(file_start, piece * piece_length);
            const end = @min(file_start + file.size, (piece + 1) * piece_length);
            try out.pwriteAll(junk[0..@intCast(end - start)], start - file_start);
        }
    }
}
