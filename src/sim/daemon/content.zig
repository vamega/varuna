//! Torrents with random shapes and names, and the bytes in their files.

const std = @import("std");
const World = @import("world.zig");
const hostile = @import("hostile.zig");
const gpa = World.gpa;

pub const Torrent = struct {
    index: usize,
    /// The .torrent file.
    bytes: []u8,
    /// The `info` dictionary inside it.
    info: []u8,
    hash: [20]u8,
    private: bool,
    hex: [40]u8,
    name: []u8,
    magnet: []u8,
    piece_length: u32,
    data: []u8,
    files: []File,

    pub const File = struct { path: []u8, offset: usize, length: usize };

    pub fn pieceCount(self: *const Torrent) u32 {
        return @intCast((self.data.len + self.piece_length - 1) / self.piece_length);
    }

    pub fn piece(self: *const Torrent, index: u32) []const u8 {
        const from = @as(usize, index) * self.piece_length;
        return self.data[from..@min(from + self.piece_length, self.data.len)];
    }
};

pub const Names = enum {
    plain,
    /// Punctuation and other scripts, but always valid UTF-8.
    text,
    /// Any bytes that a file name on Linux can have.
    bytes,
};

fn randomName(w: *World.World, names: Names, number: usize) []u8 {
    const r = w.rng();
    var out: std.ArrayList(u8) = .empty;
    const len = r.intRangeAtMost(usize, 1, 12);
    const words = [_][]const u8{ "a", "Q", "7", " ", "&", "\"", "\\", "'", "%41", "+", "=", "<b>", "é", "日本", "\t", "[x]", "#", ";", "?" };
    for (0..len) |_| {
        const word: []const u8 = switch (names) {
            .plain => &.{r.intRangeAtMost(u8, 'a', 'z')},
            .text => words[r.uintLessThan(usize, words.len)],
            .bytes => if (r.boolean()) words[r.uintLessThan(usize, words.len)] else &.{r.intRangeAtMost(u8, 0x80, 0xff)},
        };
        out.appendSlice(gpa, word) catch @panic("OOM");
    }
    // Different names, and none that a path parser would take apart.
    out.print(gpa, "x{d}", .{number}) catch @panic("OOM");
    return out.items;
}

fn string(out: *std.ArrayList(u8), s: []const u8) void {
    out.print(gpa, "{d}:", .{s.len}) catch @panic("OOM");
    out.appendSlice(gpa, s) catch @panic("OOM");
}

pub fn percent(out: *std.ArrayList(u8), s: []const u8) void {
    for (s) |c| {
        if (std.ascii.isAlphanumeric(c)) out.append(gpa, c) catch @panic("OOM") else out.print(gpa, "%{X:0>2}", .{c}) catch @panic("OOM");
    }
}

pub fn generate(w: *World.World, index: usize, trackers: []const []const u8, names: Names) *Torrent {
    const r = w.rng();
    const t = gpa.create(Torrent) catch @panic("OOM");
    const piece_length = @as(u32, 16 * 1024) << r.uintLessThan(u5, 3);
    const pieces = r.intRangeAtMost(usize, 1, 24);
    const tail = if (r.boolean()) 0 else r.uintLessThan(usize, piece_length);
    const data = gpa.alloc(u8, @max(1, pieces * piece_length - tail)) catch @panic("OOM");
    r.bytes(data);

    var info: std.ArrayList(u8) = .empty;
    const name = randomName(w, names, index);
    var files: std.ArrayList(Torrent.File) = .empty;
    var lengths: std.ArrayList(usize) = .empty;
    if (r.boolean()) {
        const count = r.intRangeAtMost(usize, 1, 5);
        var left = data.len;
        for (1..count) |_| {
            const length = if (r.uintLessThan(u8, 5) == 0) 0 else r.uintAtMost(usize, left);
            lengths.append(gpa, length) catch @panic("OOM");
            left -= length;
        }
        lengths.append(gpa, left) catch @panic("OOM");
        // A folder with one file.
    }
    const multi = lengths.items.len > 0;
    info.append(gpa, 'd') catch @panic("OOM");
    if (multi) {
        string(&info, "files");
        info.append(gpa, 'l') catch @panic("OOM");
        var at: usize = 0;
        for (lengths.items, 0..) |length, i| {
            const file = randomName(w, names, i);
            info.print(gpa, "d6:lengthi{d}e4:pathl", .{length}) catch @panic("OOM");
            var path: std.ArrayList(u8) = .empty;
            path.appendSlice(gpa, name) catch @panic("OOM");
            if (r.uintLessThan(u8, 3) == 0) {
                const dir = randomName(w, names, 100 + i);
                string(&info, dir);
                path.print(gpa, "/{s}", .{dir}) catch @panic("OOM");
            }
            string(&info, file);
            path.print(gpa, "/{s}", .{file}) catch @panic("OOM");
            info.appendSlice(gpa, "ee") catch @panic("OOM");
            files.append(gpa, .{ .path = path.items, .offset = at, .length = length }) catch @panic("OOM");
            at += length;
        }
        info.append(gpa, 'e') catch @panic("OOM");
    } else {
        info.print(gpa, "6:lengthi{d}e", .{data.len}) catch @panic("OOM");
        files.append(gpa, .{ .path = name, .offset = 0, .length = data.len }) catch @panic("OOM");
    }
    string(&info, "name");
    string(&info, name);
    info.print(gpa, "12:piece lengthi{d}e", .{piece_length}) catch @panic("OOM");
    const count = (data.len + piece_length - 1) / piece_length;
    info.print(gpa, "6:pieces{d}:", .{count * 20}) catch @panic("OOM");
    for (0..count) |i| {
        var digest: [20]u8 = undefined;
        std.crypto.hash.Sha1.hash(data[i * piece_length .. @min((i + 1) * piece_length, data.len)], &digest, .{});
        info.appendSlice(gpa, &digest) catch @panic("OOM");
    }
    const private = r.uintLessThan(u8, 3) == 0;
    if (private) info.appendSlice(gpa, "7:privatei1e") catch @panic("OOM");
    info.append(gpa, 'e') catch @panic("OOM");

    var hash: [20]u8 = undefined;
    std.crypto.hash.Sha1.hash(info.items, &hash, .{});
    const hex = std.fmt.bytesToHex(hash, .lower);

    var out: std.ArrayList(u8) = .empty;
    out.append(gpa, 'd') catch @panic("OOM");
    string(&out, "announce");
    string(&out, trackers[0]);
    if (trackers.len > 1) {
        string(&out, "announce-list");
        out.append(gpa, 'l') catch @panic("OOM");
        for (trackers) |url| {
            out.append(gpa, 'l') catch @panic("OOM");
            string(&out, url);
            out.append(gpa, 'e') catch @panic("OOM");
        }
        out.append(gpa, 'e') catch @panic("OOM");
    }
    if (r.uintLessThan(u8, 3) == 0) {
        string(&out, "comment");
        string(&out, hostile.words[r.uintLessThan(usize, hostile.words.len)]);
    }
    string(&out, "info");
    out.appendSlice(gpa, info.items) catch @panic("OOM");
    out.append(gpa, 'e') catch @panic("OOM");

    var magnet: std.ArrayList(u8) = .empty;
    magnet.print(gpa, "magnet:?xt=urn:btih:{s}&dn=", .{hex}) catch @panic("OOM");
    percent(&magnet, name);
    for (trackers) |url| {
        magnet.appendSlice(gpa, "&tr=") catch @panic("OOM");
        percent(&magnet, url);
    }
    t.* = .{
        .index = index,
        .bytes = out.items,
        .info = info.items,
        .hash = hash,
        .private = private,
        .hex = hex,
        .name = name,
        .magnet = magnet.items,
        .piece_length = piece_length,
        .data = data,
        .files = files.items,
    };
    return t;
}
