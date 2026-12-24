const std = @import("std");
const log = std.log.scoped(.web_seed);
const layout_mod = @import("../torrent/layout.zig");
const metainfo_mod = @import("../torrent/metainfo.zig");
const http_text = @import("http_text.zig");
const url_mod = @import("url.zig");
const Bitfield = @import("../bitfield.zig").Bitfield;
const PieceTracker = @import("../torrent/piece_tracker.zig").PieceTracker;

pub const max_parallel_requests_per_seed: u8 = 3;

/// State of a single web seed source.
pub const WebSeedState = enum {
    idle, // ready to request
    active, // currently downloading
    backoff, // temporarily failed, waiting before retry
    disabled, // permanently failed or removed
};

/// Per-web-seed tracking for BEP 19 (GetRight-style) sources.
pub const WebSeed = struct {
    url: []const u8, // base URL from url-list
    state: WebSeedState = .idle,
    /// Current piece being downloaded (valid when state == .active).
    current_piece: u32 = 0,
    /// Number of in-flight range requests assigned to this seed.
    active_requests: u8 = 0,
    /// Consecutive failure count for exponential backoff.
    consecutive_failures: u32 = 0,
    /// Timestamp (seconds) when backoff expires.
    backoff_until: i64 = 0,
    /// Total bytes downloaded from this web seed.
    bytes_downloaded: u64 = 0,
    /// Total successful piece downloads.
    pieces_downloaded: u32 = 0,
    /// Total failed requests.
    failed_requests: u32 = 0,
    /// The pieces that it can give. Null: all, as long as we know.
    has: ?Bitfield = null,
    /// Files that were missing since it gave a good piece.
    misses: u32 = 0,
    /// The file that it answered wrongly, for example with other bytes than
    /// those that we asked for.
    refused_file: ?u32 = null,
    /// Where it has sent us.
    moved: ?Moved = null,
    /// `Moved.file` must not be null again.
    each_file_moves: bool = false,

    /// One for each seed, so that a torrent of many files needs no more memory.
    const Moved = struct {
        /// Of `file`, or what to put before the name of any file.
        url: []u8,
        file: ?u32,
        /// See `HttpExecutor.Moved`.
        no_local: bool,
    };

    fn isAvailable(self: *const WebSeed, now: i64) bool {
        return switch (self.state) {
            .idle => true,
            .active => self.active_requests < max_parallel_requests_per_seed,
            .backoff => now >= self.backoff_until and self.active_requests < max_parallel_requests_per_seed,
            .disabled => false,
        };
    }
};

/// Pause after so many missing files in a row.
const misses_before_pause = 10;

/// Per-torrent web seed manager. Tracks all web seed sources and
/// coordinates piece requests across them.
pub const WebSeedManager = struct {
    allocator: std.mem.Allocator,
    seeds: []WebSeed,
    /// Torrent name for multi-file path construction.
    torrent_name: []const u8,
    /// Whether this is a multi-file torrent.
    is_multi_file: bool,
    /// File list from metainfo for multi-file path building.
    files: []const metainfo_mod.Metainfo.File,
    /// Layout for piece-to-byte mapping.
    piece_length: u32,
    total_size: u64,

    pub fn init(
        allocator: std.mem.Allocator,
        url_list: []const []const u8,
        torrent_name: []const u8,
        is_multi_file: bool,
        files: []const metainfo_mod.Metainfo.File,
        piece_length: u32,
        total_size: u64,
    ) !WebSeedManager {
        const seeds = try allocator.alloc(WebSeed, url_list.len);
        for (url_list, 0..) |url, i| {
            seeds[i] = .{ .url = url };
        }
        return .{
            .allocator = allocator,
            .seeds = seeds,
            .torrent_name = torrent_name,
            .is_multi_file = is_multi_file,
            .files = files,
            .piece_length = piece_length,
            .total_size = total_size,
        };
    }

    pub fn deinit(self: *WebSeedManager) void {
        for (self.seeds) |*seed| {
            if (seed.has) |*has| has.deinit(self.allocator);
            self.forgetMove(seed);
        }
        self.allocator.free(self.seeds);
    }

    /// Returns the number of web seed sources.
    pub fn seedCount(self: *const WebSeedManager) usize {
        return self.seeds.len;
    }

    /// Returns the number of idle (available) web seeds.
    pub fn availableCount(self: *const WebSeedManager, now: i64) usize {
        var count: usize = 0;
        for (self.seeds) |*seed| count += @intFromBool(seed.isAvailable(now));
        return count;
    }

    /// Whether `assignPiece` finds a seed.
    pub fn canGive(self: *const WebSeedManager, piece_index: u32, now: i64) bool {
        for (self.seeds, 0..) |*seed, i| {
            if (seed.isAvailable(now) and self.seedHas(i, piece_index)) return true;
        }
        return false;
    }

    pub fn seedHas(self: *const WebSeedManager, seed_index: usize, piece_index: u32) bool {
        const has = self.seeds[seed_index].has orelse return true;
        return has.has(piece_index);
    }

    /// Claim the best piece that an available seed can give.
    pub fn claimPiece(self: *const WebSeedManager, tracker: *PieceTracker, now: i64) ?u32 {
        for (self.seeds) |*seed| {
            if (!seed.isAvailable(now)) continue;
            const has = if (seed.has) |*has| has else return tracker.claimPiece(null);
            if (tracker.claimPiece(has)) |piece| return piece;
        }
        return null;
    }

    /// Find an idle web seed that has a piece, and assign the piece to it.
    /// Returns the seed index.
    pub fn assignPiece(self: *WebSeedManager, piece_index: u32, now: i64) ?usize {
        for (self.seeds, 0..) |*seed, i| {
            if (seed.isAvailable(now) and self.seedHas(i, piece_index)) {
                seed.state = .active;
                seed.current_piece = piece_index;
                seed.active_requests += 1;
                return i;
            }
        }
        return null;
    }

    /// All bytes of a request are here. Whether they are right is not known yet:
    /// see `markVerified` and `markWrong`.
    pub fn markSuccess(self: *WebSeedManager, seed_index: usize, bytes: u64) void {
        if (seed_index >= self.seeds.len) return;
        const seed = &self.seeds[seed_index];
        if (seed.active_requests > 0) seed.active_requests -= 1;
        if (seed.state == .active and seed.active_requests == 0) seed.state = .idle;
        seed.bytes_downloaded += bytes;
        seed.pieces_downloaded += 1;
    }

    /// A piece of this seed has the right hash.
    pub fn markVerified(self: *WebSeedManager, seed_index: usize) void {
        if (seed_index >= self.seeds.len) return;
        self.seeds[seed_index].consecutive_failures = 0;
        self.seeds[seed_index].misses = 0;
    }

    /// A piece of this seed has the wrong hash. Its request is over already.
    pub fn markWrong(self: *WebSeedManager, seed_index: usize, now: i64) void {
        if (seed_index < self.seeds.len) backOff(&self.seeds[seed_index], now);
    }

    /// A request did not bring its bytes.
    pub fn markFailure(self: *WebSeedManager, seed_index: usize, now: i64) void {
        if (seed_index >= self.seeds.len) return;
        const seed = &self.seeds[seed_index];
        if (seed.active_requests > 0) seed.active_requests -= 1;
        backOff(seed, now);
    }

    /// A request ended early because of a missing file. The seed works.
    pub fn markEnded(self: *WebSeedManager, seed_index: usize) void {
        if (seed_index >= self.seeds.len) return;
        const seed = &self.seeds[seed_index];
        if (seed.active_requests > 0) seed.active_requests -= 1;
        if (seed.state == .active and seed.active_requests == 0) seed.state = .idle;
    }

    /// The seed does not have a file, so it is not asked for these pieces again.
    /// When none are left, it is not asked for anything.
    pub fn markMissing(self: *WebSeedManager, seed_index: usize, pieces: PieceRange, now: i64) !void {
        const seed = &self.seeds[seed_index];
        if (seed.has == null) {
            var all = try Bitfield.init(self.allocator, pieces.piece_count);
            for (0..all.piece_count) |i| all.set(@intCast(i)) catch unreachable;
            seed.has = all;
        }
        const has = &seed.has.?;
        for (pieces.first..pieces.end) |i| has.clear(@intCast(i));
        if (has.count == 0 or seed.state == .disabled) {
            seed.state = .disabled;
            return;
        }
        seed.consecutive_failures = 0;
        // Perhaps they are all missing. That is no reason to ask for thousands
        // of them without a break, but also none to give up.
        seed.misses += 1;
        if (seed.misses % misses_before_pause == 0) pause(seed, seed.misses / misses_before_pause, now);
    }

    /// The seed gave other bytes of a file than those that we asked for. That
    /// may be a mistake of a server on the way, so the first time is only a
    /// failure. Returns whether the file counts as missing from now on.
    pub fn markRefused(self: *WebSeedManager, seed_index: usize, file_index: u32, now: i64) bool {
        const seed = &self.seeds[seed_index];
        if (seed.refused_file == file_index) return seed.state != .backoff or now >= seed.backoff_until;
        seed.refused_file = file_index;
        return false;
    }

    pub fn markAccepted(self: *WebSeedManager, seed_index: usize, file_index: u32) void {
        const seed = &self.seeds[seed_index];
        if (seed.refused_file == file_index) seed.refused_file = null;
    }

    /// Ask at `url` from now on, where a redirect has led and `file_index` was.
    /// If the name of the file is the end of it, the others should be there too.
    pub fn markMoved(self: *WebSeedManager, seed_index: usize, file_index: u32, url: []const u8, no_local: bool) !void {
        const seed = &self.seeds[seed_index];
        var name = std.Io.Writer.Allocating.init(self.allocator);
        defer name.deinit();
        var start = url;
        var file: ?u32 = file_index;
        if (self.is_multi_file and !seed.each_file_moves) {
            try name.writer.writeByte('/');
            try self.writeFilePath(&name.writer, file_index);
            if (std.mem.endsWith(u8, url, name.written()) and std.mem.findAny(u8, url, "?#") == null) {
                start = url[0 .. url.len - name.written().len + 1];
                file = null;
            }
        }
        const owned = try self.allocator.dupe(u8, start);
        self.forgetMove(seed);
        seed.moved = .{ .url = owned, .file = file, .no_local = no_local };
    }

    /// A request to the new place has failed. Ask the seed itself again.
    pub fn markMoveFailed(self: *WebSeedManager, seed_index: usize) void {
        const seed = &self.seeds[seed_index];
        const moved = seed.moved orelse return;
        // This was a guess, and wrong for one file at least.
        if (moved.file == null) seed.each_file_moves = true;
        self.forgetMove(seed);
    }

    fn forgetMove(self: *WebSeedManager, seed: *WebSeed) void {
        if (seed.moved) |moved| self.allocator.free(moved.url);
        seed.moved = null;
    }

    fn backOff(seed: *WebSeed, now: i64) void {
        seed.failed_requests += 1;
        if (seed.state == .disabled) return;
        // Requests run side by side. When the server fails, all of them do, and
        // that is one failure.
        if (seed.state == .backoff and now < seed.backoff_until) return;
        seed.consecutive_failures += 1;
        pause(seed, seed.consecutive_failures, now);

        // After 10 consecutive failures, disable the seed
        if (seed.consecutive_failures >= 10) seed.state = .disabled;
    }

    /// 5s, 10s, 20s, 40s, ..., max 300s
    fn pause(seed: *WebSeed, times: u32, now: i64) void {
        const base_delay: i64 = 5;
        const shift: u6 = @intCast(@min(times - 1, 6));
        const delay = @min(base_delay << shift, 300);
        seed.backoff_until = now + delay;
        seed.state = .backoff;
    }

    /// Disable a web seed permanently (e.g., 404 or other non-retryable error).
    pub fn disable(self: *WebSeedManager, seed_index: usize) void {
        if (seed_index < self.seeds.len) self.seeds[seed_index].state = .disabled;
    }

    pub const FileUrl = struct {
        /// Caller owns it.
        text: []u8,
        /// It is where the seed has sent us before.
        moved: bool = false,
        /// See `HttpExecutor.Moved`.
        no_local: bool = false,
    };

    /// Where to ask for a file now.
    pub fn currentUrl(self: *const WebSeedManager, allocator: std.mem.Allocator, seed_index: usize, file_index: u32) !FileUrl {
        if (seed_index >= self.seeds.len) return error.InvalidSeedIndex;
        if (self.seeds[seed_index].moved) |moved| {
            if (moved.file orelse file_index == file_index) {
                var url = std.Io.Writer.Allocating.init(allocator);
                defer url.deinit();
                try url.writer.writeAll(moved.url);
                if (moved.file == null) try self.writeFilePath(&url.writer, file_index);
                return .{ .text = try url.toOwnedSlice(), .moved = true, .no_local = moved.no_local };
            }
        }
        return .{ .text = try self.buildFileUrl(allocator, seed_index, file_index) };
    }

    /// Build the full URL for downloading a piece from a BEP 19 web seed.
    ///
    /// For single-file torrents: the base URL points directly to the file.
    /// For multi-file torrents: the base URL is a directory, and we append
    /// the file path from the torrent metadata.
    ///
    /// Returns the URL. Caller owns the memory.
    pub fn buildFileUrl(
        self: *const WebSeedManager,
        allocator: std.mem.Allocator,
        seed_index: usize,
        file_index: u32,
    ) ![]u8 {
        if (seed_index >= self.seeds.len) return error.InvalidSeedIndex;
        const base_url = self.seeds[seed_index].url;

        var url = std.Io.Writer.Allocating.init(allocator);
        defer url.deinit();
        const w = &url.writer;
        try url_mod.writeWithoutSpaces(w, base_url);

        // BEP 19: the URL of a multi-file torrent is the directory that holds
        // `name/`. That of a single file names the file, unless it ends in `/`.
        const is_directory = std.mem.endsWith(u8, base_url, "/");
        if (!self.is_multi_file) {
            if (is_directory) try http_text.percentEncode(w, self.torrent_name);
            return url.toOwnedSlice();
        }

        if (!is_directory) try w.writeByte('/');
        try self.writeFilePath(w, file_index);
        return url.toOwnedSlice();
    }

    /// Of a multi-file torrent, from its name on.
    fn writeFilePath(self: *const WebSeedManager, w: *std.Io.Writer, file_index: u32) !void {
        if (file_index >= self.files.len) return error.InvalidFileIndex;
        try http_text.percentEncode(w, self.torrent_name);
        for (self.files[file_index].path) |component| {
            try w.writeByte('/');
            try http_text.percentEncode(w, component);
        }
    }

    /// The ranges to ask for to get a run of pieces that begins at `start`, the
    /// `Layout.pieceOffset` of the first one.
    pub fn fileRanges(self: *const WebSeedManager, start: u64) FileRanges {
        return .{ .files = self.files, .start = start, .at = start };
    }
};

/// The pieces of a file.
pub const PieceRange = struct {
    first: u32,
    end: u32,
    /// Of the torrent.
    piece_count: u32,
};

/// One HTTP request: a part of one file.
pub const FileRange = struct {
    file_index: u32,
    range_start: u64,
    /// Inclusive, as in a `Range` header.
    range_end: u64,
    /// Where the bytes belong in the buffer of the run.
    buf_offset: u32,
    length: u32,
};

/// The files of a run of pieces, one after the other. A run may have thousands
/// of them, so they are never all in memory. What lies between the ranges is
/// padding (BEP 47), which is zero and which no server has.
pub const FileRanges = struct {
    files: []const metainfo_mod.Metainfo.File = &.{},
    /// Where the run begins in the torrent.
    start: u64 = 0,
    /// Everything before this has been returned.
    at: u64 = 0,
    next_file: usize = 0,
    /// Where the file before `next_file` ends.
    file_before_end: u64 = 0,

    /// The next range that begins before `end`, up to there. It must be less
    /// than 4 GiB after `start`.
    pub fn next(self: *FileRanges, end: u64) ?FileRange {
        while (self.next_file < self.files.len) {
            const file = self.files[self.next_file];
            const file_start = self.file_before_end + file.padding_before;
            const file_end = file_start + file.length;
            const from = @max(self.at, file_start);
            if (from >= end) return null;
            const to = @min(end, file_end);
            const index = self.next_file;
            if (to == file_end) {
                self.next_file += 1;
                self.file_before_end = file_end;
            }
            if (from >= to) continue; // empty, or before the run
            self.at = to;
            return .{
                .file_index = @intCast(index),
                .range_start = from - file_start,
                .range_end = to - file_start - 1,
                .buf_offset = @intCast(from - self.start),
                .length = @intCast(to - from),
            };
        }
        return null;
    }
};

// ── Tests ────────────────────────────────────────────────

test "web seed manager init and deinit" {
    const urls = [_][]const u8{
        "http://example.com/file.bin",
        "https://mirror.example.com/file.bin",
    };
    const path0 = [_][]const u8{"file.bin"};
    const files = [_]metainfo_mod.Metainfo.File{
        .{ .length = 1024, .path = &path0 },
    };

    var mgr = try WebSeedManager.init(
        std.testing.allocator,
        &urls,
        "file.bin",
        false,
        &files,
        256,
        1024,
    );
    defer mgr.deinit();

    try std.testing.expectEqual(@as(usize, 2), mgr.seedCount());
    try std.testing.expectEqual(@as(usize, 2), mgr.availableCount(0));
}

test "web seed assign and complete piece" {
    const urls = [_][]const u8{"http://example.com/file.bin"};
    const path0 = [_][]const u8{"file.bin"};
    const files = [_]metainfo_mod.Metainfo.File{
        .{ .length = 1024, .path = &path0 },
    };

    var mgr = try WebSeedManager.init(
        std.testing.allocator,
        &urls,
        "file.bin",
        false,
        &files,
        256,
        1024,
    );
    defer mgr.deinit();

    // Assign piece 0 to seed 0
    const idx = mgr.assignPiece(0, 0);
    try std.testing.expectEqual(@as(?usize, 0), idx);
    try std.testing.expectEqual(WebSeedState.active, mgr.seeds[0].state);
    try std.testing.expectEqual(@as(u8, 1), mgr.seeds[0].active_requests);

    // A single seed can carry a small number of parallel range requests.
    try std.testing.expectEqual(@as(?usize, 0), mgr.assignPiece(1, 0));
    try std.testing.expectEqual(@as(?usize, 0), mgr.assignPiece(2, 0));
    try std.testing.expectEqual(@as(u8, max_parallel_requests_per_seed), mgr.seeds[0].active_requests);
    try std.testing.expectEqual(@as(?usize, null), mgr.assignPiece(3, 0));

    // Mark success
    mgr.markSuccess(0, 256);
    try std.testing.expectEqual(WebSeedState.active, mgr.seeds[0].state);
    try std.testing.expectEqual(@as(u8, max_parallel_requests_per_seed - 1), mgr.seeds[0].active_requests);
    mgr.markSuccess(0, 256);
    mgr.markSuccess(0, 256);
    try std.testing.expectEqual(WebSeedState.idle, mgr.seeds[0].state);
    try std.testing.expectEqual(@as(u8, 0), mgr.seeds[0].active_requests);
    try std.testing.expectEqual(@as(u64, 768), mgr.seeds[0].bytes_downloaded);
    try std.testing.expectEqual(@as(u32, 3), mgr.seeds[0].pieces_downloaded);
}

test "web seed failure backoff" {
    const urls = [_][]const u8{"http://example.com/file.bin"};
    const path0 = [_][]const u8{"file.bin"};
    const files = [_]metainfo_mod.Metainfo.File{
        .{ .length = 1024, .path = &path0 },
    };

    var mgr = try WebSeedManager.init(
        std.testing.allocator,
        &urls,
        "file.bin",
        false,
        &files,
        256,
        1024,
    );
    defer mgr.deinit();

    const now: i64 = 100;

    // First failure: 5s backoff
    _ = mgr.assignPiece(0, now);
    mgr.markFailure(0, now);
    try std.testing.expectEqual(WebSeedState.backoff, mgr.seeds[0].state);
    try std.testing.expectEqual(@as(i64, 105), mgr.seeds[0].backoff_until);
    try std.testing.expectEqual(@as(usize, 0), mgr.availableCount(now));
    try std.testing.expectEqual(@as(usize, 1), mgr.availableCount(105));

    // Second failure: 10s backoff
    _ = mgr.assignPiece(0, 105);
    mgr.markFailure(0, 105);
    try std.testing.expectEqual(@as(i64, 115), mgr.seeds[0].backoff_until);
}

test "requests that fail side by side are one failure" {
    var mgr = try WebSeedManager.init(std.testing.allocator, &.{"http://a/"}, "x", false, &.{}, 4, 4);
    defer mgr.deinit();
    for (0..2) |round| {
        const now: i64 = @intCast(100 * round);
        for (0..3) |_| try std.testing.expectEqual(0, mgr.assignPiece(0, now));
        mgr.markFailure(0, now);
        mgr.markFailure(0, now + 1);
        // One that brings its bytes in the meantime changes nothing.
        mgr.markSuccess(0, 1);
        try std.testing.expectEqual(0, mgr.availableCount(now + 4));
        try std.testing.expectEqual(round + 1, mgr.seeds[0].consecutive_failures);
    }
    try std.testing.expectEqual(110, mgr.seeds[0].backoff_until);
}

test "web seed disabled after 10 failures" {
    const urls = [_][]const u8{"http://example.com/file.bin"};
    const path0 = [_][]const u8{"file.bin"};
    const files = [_]metainfo_mod.Metainfo.File{
        .{ .length = 1024, .path = &path0 },
    };

    var mgr = try WebSeedManager.init(
        std.testing.allocator,
        &urls,
        "file.bin",
        false,
        &files,
        256,
        1024,
    );
    defer mgr.deinit();

    // Simulate 10 consecutive failures
    var now: i64 = 0;
    var i: u32 = 0;
    while (i < 10) : (i += 1) {
        mgr.seeds[0].state = .idle; // force back to idle for testing
        _ = mgr.assignPiece(0, now);
        mgr.markFailure(0, now);
        now += 1000;
    }

    try std.testing.expectEqual(WebSeedState.disabled, mgr.seeds[0].state);
    try std.testing.expectEqual(@as(usize, 0), mgr.availableCount(now));
}

test "build file url for single-file torrent" {
    const urls = [_][]const u8{"http://example.com/file.bin"};
    const path0 = [_][]const u8{"file.bin"};
    const files = [_]metainfo_mod.Metainfo.File{
        .{ .length = 1024, .path = &path0 },
    };

    var mgr = try WebSeedManager.init(
        std.testing.allocator,
        &urls,
        "file.bin",
        false,
        &files,
        256,
        1024,
    );
    defer mgr.deinit();

    const url = try mgr.buildFileUrl(std.testing.allocator, 0, 0);
    defer std.testing.allocator.free(url);
    try std.testing.expectEqualStrings("http://example.com/file.bin", url);
}

test "build file url for a single file in a directory, with spaces" {
    const urls = [_][]const u8{ "http://example.com/a b/", "http://example.com/a b/c d.bin" };
    const path0 = [_][]const u8{"my file.bin"};
    const files = [_]metainfo_mod.Metainfo.File{.{ .length = 1024, .path = &path0 }};
    var mgr = try WebSeedManager.init(std.testing.allocator, &urls, "my file.bin", false, &files, 256, 1024);
    defer mgr.deinit();

    for ([_][]const u8{ "http://example.com/a%20b/my%20file.bin", "http://example.com/a%20b/c%20d.bin" }, 0..) |expected, i| {
        const url = try mgr.buildFileUrl(std.testing.allocator, i, 0);
        defer std.testing.allocator.free(url);
        try std.testing.expectEqualStrings(expected, url);
    }
}

test "build file url for multi-file torrent" {
    const urls = [_][]const u8{"http://example.com/torrent/"};
    const path0 = [_][]const u8{"alpha.bin"};
    const path1 = [_][]const u8{ "sub dir", "beta file.bin" };
    const files = [_]metainfo_mod.Metainfo.File{
        .{ .length = 100, .path = &path0 },
        .{ .length = 200, .path = &path1 },
    };

    var mgr = try WebSeedManager.init(
        std.testing.allocator,
        &urls,
        "mydir",
        true,
        &files,
        128,
        300,
    );
    defer mgr.deinit();

    // First file: simple path
    const url0 = try mgr.buildFileUrl(std.testing.allocator, 0, 0);
    defer std.testing.allocator.free(url0);
    try std.testing.expectEqualStrings("http://example.com/torrent/mydir/alpha.bin", url0);

    // Second file: path with spaces gets percent-encoded
    const url1 = try mgr.buildFileUrl(std.testing.allocator, 0, 1);
    defer std.testing.allocator.free(url1);
    try std.testing.expectEqualStrings("http://example.com/torrent/mydir/sub%20dir/beta%20file.bin", url1);
}

test "build file url appends slash to base" {
    const urls = [_][]const u8{"http://example.com/torrent"};
    const path0 = [_][]const u8{"file.bin"};
    const files = [_]metainfo_mod.Metainfo.File{
        .{ .length = 100, .path = &path0 },
    };

    var mgr = try WebSeedManager.init(
        std.testing.allocator,
        &urls,
        "mydir",
        true,
        &files,
        128,
        100,
    );
    defer mgr.deinit();

    const url = try mgr.buildFileUrl(std.testing.allocator, 0, 0);
    defer std.testing.allocator.free(url);
    try std.testing.expectEqualStrings("http://example.com/torrent/mydir/file.bin", url);
}

test "web seed success resets failure count" {
    const urls = [_][]const u8{"http://example.com/file.bin"};
    const path0 = [_][]const u8{"file.bin"};
    const files = [_]metainfo_mod.Metainfo.File{
        .{ .length = 1024, .path = &path0 },
    };

    var mgr = try WebSeedManager.init(
        std.testing.allocator,
        &urls,
        "file.bin",
        false,
        &files,
        256,
        1024,
    );
    defer mgr.deinit();

    // Fail a few times
    _ = mgr.assignPiece(0, 0);
    mgr.markFailure(0, 0);
    mgr.seeds[0].state = .idle;
    _ = mgr.assignPiece(0, 100);
    mgr.markFailure(0, 100);
    try std.testing.expectEqual(@as(u32, 2), mgr.seeds[0].consecutive_failures);

    // Bytes alone are no success. They may be wrong.
    mgr.seeds[0].state = .idle;
    _ = mgr.assignPiece(0, 200);
    mgr.markSuccess(0, 256);
    try std.testing.expectEqual(@as(u32, 2), mgr.seeds[0].consecutive_failures);
    mgr.markVerified(0);
    try std.testing.expectEqual(@as(u32, 0), mgr.seeds[0].consecutive_failures);
    try std.testing.expectEqual(@as(u32, 2), mgr.seeds[0].failed_requests); // total failures preserved
}

test "disable web seed permanently" {
    const urls = [_][]const u8{
        "http://example.com/file.bin",
        "http://mirror.com/file.bin",
    };
    const path0 = [_][]const u8{"file.bin"};
    const files = [_]metainfo_mod.Metainfo.File{
        .{ .length = 1024, .path = &path0 },
    };

    var mgr = try WebSeedManager.init(
        std.testing.allocator,
        &urls,
        "file.bin",
        false,
        &files,
        256,
        1024,
    );
    defer mgr.deinit();

    for (0..3) |_| try std.testing.expectEqual(0, mgr.assignPiece(0, 0));
    mgr.disable(0);
    // The requests that still run do not bring it back.
    mgr.markSuccess(0, 1);
    mgr.markFailure(0, 0);
    mgr.markSuccess(0, 1);
    try std.testing.expectEqual(0, mgr.seeds[0].active_requests);
    try std.testing.expectEqual(WebSeedState.disabled, mgr.seeds[0].state);
    try std.testing.expectEqual(@as(usize, 1), mgr.availableCount(0));
}

test "the ranges of a run of pieces, file by file" {
    const path = [_][]const u8{"x"};
    const files = [_]metainfo_mod.Metainfo.File{
        .{ .length = 0, .path = &path },
        .{ .length = 6, .path = &path },
        .{ .length = 0, .path = &path },
        .{ .length = 3, .path = &path, .padding_before = 6 },
        .{ .length = 1, .path = &path },
    };
    // There are 3 bytes of padding after the last file.
    const total = 19;
    var mgr = try WebSeedManager.init(std.testing.allocator, &.{"http://a/"}, "x", true, &files, 4, total);
    defer mgr.deinit();
    for (0..total) |start| for (start + 1..total + 1) |end| {
        // Mark what each range brings, once with the whole run in view and once
        // while it grows by one byte at a time.
        for ([_]usize{ end, start + 1 }) |first_end| {
            var buf: [total]u8 = @splat('.');
            var ranges = mgr.fileRanges(start);
            for (first_end..end + 1) |so_far| while (ranges.next(so_far)) |range| {
                try std.testing.expectEqual(range.length, range.range_end + 1 - range.range_start);
                for (range.range_start..range.range_end + 1, range.buf_offset..) |byte, i| buf[i] = @intCast('a' + range.file_index * 10 + byte);
            };
            const whole = "klmnop......" ++ [_]u8{ 'a' + 30, 'a' + 31, 'a' + 32, 'a' + 40 } ++ "...";
            try std.testing.expectEqualStrings(whole[start..end], buf[0 .. end - start]);
        }
    };
}

test "a move holds for the files that it is right for" {
    const a = std.testing.allocator;
    const files = [_]metainfo_mod.Metainfo.File{
        .{ .length = 1, .path = &.{ "d", "x y" } },
        .{ .length = 1, .path = &.{"z"} },
    };
    var mgr = try WebSeedManager.init(a, &.{"http://a/"}, "t", true, &files, 1, 2);
    defer mgr.deinit();
    const Step = struct { to: ?[]const u8, urls: [2][]const u8 };
    for ([_]Step{
        .{ .to = "http://b/c/t/d/x%20y", .urls = .{ "http://b/c/t/d/x%20y", "http://b/c/t/z" } },
        // Another name, or something else with the same end.
        .{ .to = "http://b/ct/d/x%20y", .urls = .{ "http://b/ct/d/x%20y", "http://a/t/z" } },
        .{ .to = "http://b/?f=/t/d/x%20y", .urls = .{ "http://b/?f=/t/d/x%20y", "http://a/t/z" } },
        .{ .to = null, .urls = .{ "http://a/t/d/x%20y", "http://a/t/z" } },
    }) |step| {
        if (step.to) |to| try mgr.markMoved(0, 0, to, true) else mgr.markMoveFailed(0);
        for (step.urls, 0..) |expected, i| {
            const url = try mgr.currentUrl(a, 0, @intCast(i));
            defer a.free(url.text);
            try std.testing.expectEqualStrings(expected, url.text);
            const moved = !std.mem.startsWith(u8, expected, "http://a/");
            try std.testing.expectEqual(moved, url.moved);
            try std.testing.expectEqual(moved, url.no_local);
        }
    }
    // After one wrong guess, each file is asked for at the seed itself.
    try mgr.markMoved(0, 0, "http://b/t/d/x%20y", false);
    mgr.markMoveFailed(0);
    try mgr.markMoved(0, 0, "http://b/t/d/x%20y", false);
    const url = try mgr.currentUrl(a, 0, 1);
    defer a.free(url.text);
    try std.testing.expectEqualStrings("http://a/t/z", url.text);
}
