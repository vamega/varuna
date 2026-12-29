//! `torrents/add`, which may bring thousands of torrents. Reading and saving one
//! takes a part of a millisecond, so a few are added in each pass of the event
//! loop (see `body_stream.zig`). The reply comes when all are added.
//!
//! qBittorrent 5.3.2 (WebAPI 2.16.2) answers with a JSON summary:
//! `{"added_torrent_ids":[...],"failure_count":N,"pending_count":N,"success_count":N}`.
//! A request that adds nothing is `409 Conflict`, and one that only starts
//! HTTP(S) fetches is `202 Accepted`. All torrents must be processed before the
//! status is known, so this walk builds the whole body in one piece.

const std = @import("std");
const AddOptions = @import("../daemon/session_manager.zig").AddOptions;
const BodyStream = @import("body_stream.zig").BodyStream;
const json_body = @import("json_body.zig");
const preferences = @import("../daemon/preferences.zig");
const server = @import("server.zig");
const HttpExecutor = @import("../io/http_executor.zig").HttpExecutor;

/// A Cookie header value that cannot end its line early or overflow a job.
pub fn validCookie(cookie: []const u8) bool {
    if (cookie.len > HttpExecutor.max_cookie_len) return false;
    for (cookie) |c| if ((c < ' ' and c != '\t') or c == 0x7f) return false;
    return true;
}

/// Capture the effective incomplete path at the time of the request. An
/// explicit false wins over the default and even an explicit path.
pub fn downloadPath(
    allocator: std.mem.Allocator,
    requested: []const u8,
    use_path: ?bool,
    temp_path: []const u8,
    temp_enabled: bool,
    default_save_path: []const u8,
) ![]const u8 {
    if (!(use_path orelse (requested.len > 0 or temp_enabled))) return "";
    if (std.mem.indexOfScalar(u8, requested, 0) != null) return error.InvalidDownloadPath;
    const path = if (std.fs.path.isAbsolute(requested))
        try std.fs.path.resolve(allocator, &.{requested})
    else if (temp_path.len > 0)
        try std.fs.path.resolve(allocator, &.{ temp_path, requested })
    else
        try std.fs.path.resolve(allocator, &.{ default_save_path, "temp", requested });
    errdefer allocator.free(path);
    if (!preferences.validPath(path)) return error.InvalidDownloadPath;
    return path;
}

/// A pass adds this many torrents, or so many bytes of them.
const part_torrents = 16;
const part_bytes = 64 * 1024;

/// Counts of one `torrents/add` request, filled in when the walk finishes.
/// `success` and `pending` decide the status, and `added_ids` holds the hashes
/// of the torrents that exist now, in request order.
pub const AddResult = struct {
    /// Set when every torrent of the request was handled. A rejection leaves it
    /// false and its own status.
    finished: bool = false,
    success: usize = 0,
    pending: usize = 0,
    failures: usize = 0,
};

pub fn AddWalk(comptime Manager: type) type {
    return struct {
        const Self = @This();

        gpa: std.mem.Allocator,
        manager: *Manager,
        /// For the reply after an error.
        request_allocator: std.mem.Allocator,
        /// Holds what follows, up to `options`.
        arena: std.heap.ArenaAllocator,
        /// Added before the files.
        urls: []const Manager.TorrentAddUrl,
        /// Contents of .torrent files.
        files: []const []const u8,
        save_path: []const u8,
        options: AddOptions,
        /// Written when the last torrent is handled. It lives on the request.
        result: *AddResult,
        next_index: usize = 0,
        added_ids: std.ArrayList([40]u8) = .empty,
        pending: usize = 0,
        failures: usize = 0,
        rejected: ?server.Response = null,

        /// Copies its arguments, which belong to the request. `urls` has one URL
        /// in each line, and none is used if one of them is not supported.
        pub fn create(
            gpa: std.mem.Allocator,
            request_allocator: std.mem.Allocator,
            manager: *Manager,
            urls: []const u8,
            files: []const []const u8,
            save_path: []const u8,
            options: AddOptions,
            result: *AddResult,
        ) !*Self {
            const self = try gpa.create(Self);
            errdefer gpa.destroy(self);
            var arena: std.heap.ArenaAllocator = .init(gpa);
            errdefer arena.deinit();
            const a = arena.allocator();
            const copies = try a.alloc([]const u8, files.len);
            for (copies, files) |*copy, file| copy.* = try a.dupe(u8, file);
            self.* = .{
                .gpa = gpa,
                .manager = manager,
                .request_allocator = request_allocator,
                .urls = try Manager.collectTorrentAddUrls(a, urls),
                .files = copies,
                .save_path = try a.dupe(u8, save_path),
                .options = try options.clone(a),
                .arena = arena,
                .result = result,
            };
            return self;
        }

        pub fn deinit(self: *Self) void {
            self.added_ids.deinit(self.gpa);
            self.arena.deinit();
            self.gpa.destroy(self);
        }

        /// The status depends on every torrent, so the whole body is made before
        /// it is sent. Add requests are bounded and their ids are only 40 bytes
        /// each.
        pub fn isShort(self: *const Self) bool {
            _ = self;
            return true;
        }

        pub fn next(self: *Self, out: *std.Io.Writer) BodyStream.Error!bool {
            var bytes: usize = 0;
            for (0..part_torrents) |_| {
                const index = self.next_index;
                self.next_index += 1;
                if (index < self.urls.len) {
                    const outcome = self.manager.addTorrentUrl(self.urls[index], self.save_path, self.options) catch |err|
                        return self.reject(if (err == error.OutOfMemory) 500 else 409, err);
                    switch (outcome.outcome) {
                        .added => if (outcome.info_hash_hex) |hash| {
                            self.added_ids.append(self.gpa, hash) catch return error.OutOfMemory;
                        },
                        .pending => self.pending += 1,
                        .duplicate => self.failures += 1,
                    }
                } else if (index - self.urls.len < self.files.len) {
                    const file = self.files[index - self.urls.len];
                    bytes += file.len;
                    if (self.manager.addTorrent(file, self.save_path, self.options)) |session| {
                        self.added_ids.append(self.gpa, session.info_hash_hex) catch return error.OutOfMemory;
                    } else |err| switch (err) {
                        error.TorrentAlreadyExists => self.failures += 1,
                        error.OutOfMemory, error.StoreBacklogFull, error.SharedEventLoopNotConfigured => return self.reject(500, err),
                        else => return self.reject(415, err),
                    }
                    if (bytes >= part_bytes) break;
                } else {
                    return self.finish(out);
                }
            }
            return true;
        }

        fn finish(self: *Self, out: *std.Io.Writer) BodyStream.Error!bool {
            const success = self.added_ids.items.len;
            self.result.finished = true;
            self.result.success = success;
            self.result.pending = self.pending;
            self.result.failures = self.failures;

            out.writeAll("{\"added_torrent_ids\":[") catch return error.WriteFailed;
            for (self.added_ids.items, 0..) |hash, i| {
                if (i > 0) out.writeByte(',') catch return error.WriteFailed;
                out.print("\"{s}\"", .{hash}) catch return error.WriteFailed;
            }
            out.print(
                "],\"failure_count\":{d},\"pending_count\":{d},\"success_count\":{d}}}",
                .{ self.failures, self.pending, success },
            ) catch return error.WriteFailed;
            return false;
        }

        fn reject(self: *Self, status: u16, err: anyerror) error{Rejected} {
            self.rejected = json_body.errorMessage(self.request_allocator, status, @errorName(err));
            return error.Rejected;
        }

        pub fn rejection(self: *Self) server.Response {
            return self.rejected.?;
        }
    };
}

test "cookie values reject header breaks and overlong text" {
    try std.testing.expect(validCookie(""));
    try std.testing.expect(validCookie("uid=42; pass=secret"));
    try std.testing.expect(validCookie("a=\tb"));
    try std.testing.expect(!validCookie("a\r\nX-Injected: yes"));
    try std.testing.expect(!validCookie("a\nb"));
    try std.testing.expect(!validCookie("a\x00b"));
    try std.testing.expect(!validCookie("a\x7fb"));
    const too_long = @as([HttpExecutor.max_cookie_len + 1]u8, @splat('x'));
    try std.testing.expect(!validCookie(&too_long));
    const longest = @as([HttpExecutor.max_cookie_len]u8, @splat('x'));
    try std.testing.expect(validCookie(&longest));
}
