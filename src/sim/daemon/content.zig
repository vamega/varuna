//! Torrents with random shapes and names, and the bytes in their files.

const std = @import("std");
const World = @import("world.zig");
const hostile = @import("hostile.zig");
const gpa = World.gpa;
const Sha256 = std.crypto.hash.sha2.Sha256;

/// BEP 3, BEP 52, or both in one.
pub const Version = enum { v1, v2, hybrid };

pub const Torrent = struct {
    index: usize,
    /// The .torrent file.
    bytes: []u8,
    /// The same without the hashes of the pieces (BEP 52). Peers have them.
    bytes_without_hashes: []u8,
    /// The `info` dictionary inside it.
    info: []u8,
    version: Version,
    /// The name of the torrent, and of its swarm. A hybrid torrent also has
    /// the swarm `hash2`, the start of its v2 hash.
    hash: [20]u8,
    hash2: ?[20]u8,
    both: [2][20]u8,
    private: bool,
    hex: [40]u8,
    name: []u8,
    magnet: []u8,
    piece_length: u32,
    data: []u8,
    files: []File,
    /// Indices of its trackers.
    trackers: []usize = &.{},

    pub const File = struct { path: []u8, offset: usize, length: usize, root: [32]u8 = @splat(0) };

    pub fn pieceCount(self: *const Torrent) u32 {
        return @intCast((self.data.len + self.piece_length - 1) / self.piece_length);
    }

    pub fn piece(self: *const Torrent, index: u32) []const u8 {
        const from = @as(usize, index) * self.piece_length;
        var end = @min(from + self.piece_length, self.data.len);
        // In a v2 torrent a piece has bytes of one file only.
        if (self.version == .v2) for (self.files) |f| if (f.offset <= from and from < f.offset + f.length) {
            end = @min(end, f.offset + f.length);
        };
        return self.data[from..end];
    }

    /// Whether a daemon gets this torrent without the hashes of its pieces. The
    /// answer is always the same, so that it uses no random number.
    pub fn comesWithoutHashes(self: *const Torrent) bool {
        return self.version == .v2 and self.hash[0] % 2 == 0;
    }

    /// The payload of the answer to a hash request, or null for a request that
    /// no client may send. This does not use the code of the daemon.
    pub fn answerHashes(self: *const Torrent, request: *const [48]u8) ?[]u8 {
        var numbers: [4]u32 = undefined;
        for (&numbers, 0..) |*n, i| n.* = std.mem.readInt(u32, request[32 + 4 * i ..][0..4], .big);
        const base, const index, const length, const proofs = numbers;
        const file = for (self.files) |f| {
            if (f.length > 0 and std.mem.eql(u8, &f.root, request[0..32])) break f;
        } else return null;
        const block = 16 * 1024;
        const bytes = self.data[file.offset..][0..file.length];
        const level = gpa.alloc([32]u8, std.math.ceilPowerOfTwoAssert(usize, (bytes.len + block - 1) / block)) catch @panic("OOM");
        defer gpa.free(level);
        for (level, 0..) |*leaf, i| {
            if (i * block < bytes.len) Sha256.hash(bytes[i * block .. @min((i + 1) * block, bytes.len)], leaf, .{}) else leaf.* = @splat(0);
        }
        if (length < 2 or length > 512 or length & (length - 1) != 0 or index % length != 0) return null;
        var out: std.ArrayList(u8) = .empty;
        out.appendSlice(gpa, request) catch @panic("OOM");
        var width = level.len;
        var height: u32 = 0;
        while (width > 1) : (height += 1) {
            if (height == base) {
                if (@as(usize, index) + length > width) return null;
                out.appendSlice(gpa, std.mem.sliceAsBytes(level[index..][0..length])) catch @panic("OOM");
            }
            // One proof layer is one above the hashes. Those up to the children
            // of the parent of all hashes are left out.
            if (height > base and height <= base + proofs) {
                const node = index >> @intCast(height - base);
                if (length >> @intCast(height - base) <= 1) out.appendSlice(gpa, &level[node ^ 1]) catch @panic("OOM");
            }
            width /= 2;
            for (0..width) |i| Sha256.hash(std.mem.sliceAsBytes(level[2 * i ..][0..2]), &level[i], .{});
        }
        if (base >= height or proofs >= height - base) return null;
        return out.items;
    }

    pub fn swarms(self: *const Torrent) []const [20]u8 {
        return self.both[0..if (self.hash2 == null) 1 else 2];
    }

    pub fn has(self: *const Torrent, hash: []const u8) bool {
        if (std.mem.eql(u8, &self.hash, hash)) return true;
        return if (self.hash2) |*other| std.mem.eql(u8, other, hash) else false;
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

/// The root of the tree over `leaves`, filled up to `size` leaves.
fn merkleRoot(leaves: []const [32]u8, size: usize, filler: [32]u8) [32]u8 {
    const level = gpa.alloc([32]u8, size) catch @panic("OOM");
    defer gpa.free(level);
    @memset(level, filler);
    @memcpy(level[0..leaves.len], leaves);
    var n = size;
    while (n > 1) : (n /= 2) for (0..n / 2) |i| {
        Sha256.hash(std.mem.sliceAsBytes(level[2 * i ..][0..2]), &level[i], .{});
    };
    return level[0];
}

const FileHashes = struct { root: [32]u8, layer: [][32]u8 };

fn hashFile(bytes: []const u8, piece_length: usize) FileHashes {
    const block = 16 * 1024;
    const leaves = gpa.alloc([32]u8, (bytes.len + block - 1) / block) catch @panic("OOM");
    defer gpa.free(leaves);
    for (leaves, 0..) |*leaf, i| Sha256.hash(bytes[i * block .. @min((i + 1) * block, bytes.len)], leaf, .{});
    const zero: [32]u8 = @splat(0);
    if (bytes.len <= piece_length) return .{ .root = merkleRoot(leaves, std.math.ceilPowerOfTwoAssert(usize, leaves.len), zero), .layer = &.{} };
    const per_piece = piece_length / block;
    const layer = gpa.alloc([32]u8, (leaves.len + per_piece - 1) / per_piece) catch @panic("OOM");
    for (layer, 0..) |*h, i| h.* = merkleRoot(leaves[i * per_piece .. @min((i + 1) * per_piece, leaves.len)], per_piece, zero);
    return .{ .root = merkleRoot(layer, std.math.ceilPowerOfTwoAssert(usize, layer.len), merkleRoot(&.{}, per_piece, zero)), .layer = layer };
}

const Planned = struct {
    dir: ?[]u8,
    name: []u8,
    length: usize,
    fn first(self: Planned) []const u8 {
        return self.dir orelse self.name;
    }
    fn before(_: void, a: Planned, b: Planned) bool {
        return std.mem.lessThan(u8, a.first(), b.first());
    }
};

pub fn generate(w: *World.World, index: usize, trackers: []const []const u8, names: Names) *Torrent {
    const r = w.rng();
    const t = gpa.create(Torrent) catch @panic("OOM");
    const piece_length = @as(u32, 16 * 1024) << r.uintLessThan(u5, 3);
    const pieces = r.intRangeAtMost(usize, 1, 24);
    const tail = if (r.boolean()) 0 else r.uintLessThan(usize, piece_length);
    const total = @max(1, pieces * piece_length - tail);
    const version: Version = switch (r.uintLessThan(u8, 4)) {
        0, 1 => .v1,
        2 => .v2,
        else => .hybrid,
    };
    const name = randomName(w, names, index);
    const multi = r.boolean();
    var planned: std.ArrayList(Planned) = .empty;
    if (multi) {
        // It may be a folder with one file. A v2 torrent cannot say that.
        const count = r.intRangeAtMost(usize, if (version == .v1) 1 else 2, 5);
        var left = total;
        for (0..count) |i| {
            const length = if (i == count - 1) left else if (r.uintLessThan(u8, 5) == 0) 0 else r.uintAtMost(usize, left);
            left -= length;
            planned.append(gpa, .{
                .name = randomName(w, names, 10 + i),
                .dir = if (r.uintLessThan(u8, 3) == 0) randomName(w, names, 100 + i) else null,
                .length = length,
            }) catch @panic("OOM");
        }
        // Its file tree is sorted.
        if (version != .v1) std.mem.sort(Planned, planned.items, {}, Planned.before);
    } else planned.append(gpa, .{ .name = name, .dir = null, .length = total }) catch @panic("OOM");

    // Where each file begins. In v2 that is always the start of a piece, and
    // a hybrid torrent fills the gaps with padding files (BEP 47).
    const files = gpa.alloc(Torrent.File, planned.items.len) catch @panic("OOM");
    var size: usize = 0;
    for (planned.items, files) |p, *f| {
        if (version != .v1 and p.length > 0) size = std.mem.alignForward(usize, size, piece_length);
        f.* = .{ .offset = size, .length = p.length, .path = if (!multi)
            name
        else if (p.dir) |dir|
            std.mem.concat(gpa, u8, &.{ name, "/", dir, "/", p.name }) catch @panic("OOM")
        else
            std.mem.concat(gpa, u8, &.{ name, "/", p.name }) catch @panic("OOM") };
        size += p.length;
    }
    const data = gpa.alloc(u8, size) catch @panic("OOM");
    @memset(data, 0);
    for (files) |f| r.bytes(data[f.offset..][0..f.length]);

    var info: std.ArrayList(u8) = .empty;
    info.append(gpa, 'd') catch @panic("OOM");
    const hashes = gpa.alloc(FileHashes, files.len) catch @panic("OOM");
    if (version != .v1) {
        string(&info, "file tree");
        info.append(gpa, 'd') catch @panic("OOM");
        for (planned.items, files, hashes) |p, *f, *h| {
            h.* = .{ .root = undefined, .layer = &.{} };
            if (p.dir) |dir| {
                string(&info, dir);
                info.append(gpa, 'd') catch @panic("OOM");
            }
            string(&info, p.name);
            info.print(gpa, "d0:d6:lengthi{d}e", .{p.length}) catch @panic("OOM");
            if (p.length > 0) {
                h.* = hashFile(data[f.offset..][0..f.length], piece_length);
                f.root = h.root;
                string(&info, "pieces root");
                string(&info, &h.root);
            }
            info.appendSlice(gpa, if (p.dir != null) "eee" else "ee") catch @panic("OOM");
        }
        info.append(gpa, 'e') catch @panic("OOM");
    }
    if (version != .v2) {
        if (multi) {
            string(&info, "files");
            info.append(gpa, 'l') catch @panic("OOM");
            var at: usize = 0;
            for (planned.items, files) |p, f| {
                const gap = f.offset - at;
                if (gap > 0) info.print(gpa, "d4:attr1:p6:lengthi{d}e4:pathl4:.pad{d}:{d}ee", .{ gap, std.fmt.count("{d}", .{gap}), gap }) catch @panic("OOM");
                at = f.offset + f.length;
                info.print(gpa, "d6:lengthi{d}e4:pathl", .{p.length}) catch @panic("OOM");
                if (p.dir) |dir| string(&info, dir);
                string(&info, p.name);
                info.appendSlice(gpa, "ee") catch @panic("OOM");
            }
            info.append(gpa, 'e') catch @panic("OOM");
        } else info.print(gpa, "6:lengthi{d}e", .{data.len}) catch @panic("OOM");
    }
    if (version != .v1) info.appendSlice(gpa, "12:meta versioni2e") catch @panic("OOM");
    string(&info, "name");
    string(&info, name);
    info.print(gpa, "12:piece lengthi{d}e", .{piece_length}) catch @panic("OOM");
    if (version != .v2) {
        const count = (data.len + piece_length - 1) / piece_length;
        info.print(gpa, "6:pieces{d}:", .{count * 20}) catch @panic("OOM");
        for (0..count) |i| {
            var digest: [20]u8 = undefined;
            std.crypto.hash.Sha1.hash(data[i * piece_length .. @min((i + 1) * piece_length, data.len)], &digest, .{});
            info.appendSlice(gpa, &digest) catch @panic("OOM");
        }
    }
    const private = r.uintLessThan(u8, 3) == 0;
    if (private) info.appendSlice(gpa, "7:privatei1e") catch @panic("OOM");
    info.append(gpa, 'e') catch @panic("OOM");

    var sha1: [20]u8 = undefined;
    std.crypto.hash.Sha1.hash(info.items, &sha1, .{});
    var sha256: [32]u8 = undefined;
    Sha256.hash(info.items, &sha256, .{});
    const hash = if (version == .v2) sha256[0..20].* else sha1;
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
    const without_hashes = std.mem.concat(gpa, u8, &.{ out.items, "e" }) catch @panic("OOM");
    if (version != .v1) {
        string(&out, "piece layers");
        out.append(gpa, 'd') catch @panic("OOM");
        std.mem.sort(FileHashes, hashes, {}, struct {
            fn before(_: void, a: FileHashes, b: FileHashes) bool {
                return a.layer.len > 0 and (b.layer.len == 0 or std.mem.lessThan(u8, &a.root, &b.root));
            }
        }.before);
        for (hashes) |h| if (h.layer.len > 0) {
            string(&out, &h.root);
            string(&out, std.mem.sliceAsBytes(h.layer));
        };
        out.append(gpa, 'e') catch @panic("OOM");
    }
    out.append(gpa, 'e') catch @panic("OOM");

    var magnet: std.ArrayList(u8) = .empty;
    // A multihash of SHA-256 is the only hash in the link of a v2 torrent (BEP 52).
    if (version == .v2)
        magnet.print(gpa, "magnet:?xt=urn:btmh:1220{x}", .{&sha256}) catch @panic("OOM")
    else
        magnet.print(gpa, "magnet:?xt=urn:btih:{s}", .{hex}) catch @panic("OOM");
    if (version == .hybrid and r.boolean()) magnet.print(gpa, "&xt=urn:btmh:1220{x}", .{&sha256}) catch @panic("OOM");
    magnet.appendSlice(gpa, "&dn=") catch @panic("OOM");
    percent(&magnet, name);
    for (trackers) |url| {
        magnet.appendSlice(gpa, "&tr=") catch @panic("OOM");
        percent(&magnet, url);
    }
    t.* = .{
        .index = index,
        .bytes = out.items,
        .bytes_without_hashes = without_hashes,
        .info = info.items,
        .version = version,
        .hash = hash,
        .hash2 = if (version == .hybrid) sha256[0..20].* else null,
        .both = .{ hash, sha256[0..20].* },
        .private = private,
        .hex = hex,
        .name = name,
        .magnet = magnet.items,
        .piece_length = piece_length,
        .data = data,
        .files = files,
    };
    return t;
}
