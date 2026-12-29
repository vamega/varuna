const std = @import("std");
const posix = @import("posix_compat");
const log = @import("logging").scoped(.web_seed);

const TorrentContext = @import("types.zig").TorrentContext;
const TorrentId = @import("types.zig").TorrentId;
const web_seed = @import("../net/web_seed.zig");
const WebSeedManager = web_seed.WebSeedManager;
const FileRange = web_seed.FileRange;
const Hasher = @import("hasher.zig").Hasher;
const http_text = @import("../net/http_text.zig");
const Url = @import("../net/url.zig").Url;
const disk_io = @import("disk_io.zig");
const peer_policy = @import("peer_policy.zig");
const Bitfield = @import("../bitfield.zig").Bitfield;
const PieceTracker = @import("../torrent/piece_tracker.zig").PieceTracker;

pub const max_web_seed_slots: usize = 16;
/// Files that a run asks for at the same time. The HTTP executor opens no more
/// connections than this to one server, so more would only wait.
const max_requests = web_seed.max_parallel_requests_per_seed;
/// A run of pieces ends when it has this many files. If one of them fails, all
/// are asked for again. A single piece may have more.
const enough_files = 64;
/// The offsets in a run have 32 bits.
const max_run_bytes = 1 << 30;

/// Tracks one in-flight web seed download that may span multiple pieces.
/// Each file of the run takes one HTTP range request, and a few run at a time.
/// They share one buffer. When all are done, it is split at piece boundaries
/// and each piece goes to the hasher individually.
pub const WebSeedSlot = struct {
    state: State = .free,
    seed_index: usize = 0,
    torrent_id: TorrentId = 0,
    /// First piece index in the contiguous run.
    first_piece: u32 = 0,
    /// Number of pieces in this request (>= 1).
    piece_count: u32 = 0,
    /// Total bytes across all pieces in this request.
    total_bytes: u32 = 0,
    reserved_bytes: usize = 0,
    /// Large buffer covering the entire byte range.
    buf: ?[]u8 = null,
    /// What still has to be asked for.
    files: web_seed.FileRanges = .{},
    /// The bytes of `files`.
    bytes_to_ask: u32 = 0,
    /// Of `requests`.
    running: u8 = 0,
    /// A request failed. Those that still run are the last ones.
    failed: bool = false,
    /// Every one that failed did so because its file is missing.
    only_missing: bool = true,
    requests: [max_requests]Request = @splat(.{}),
    /// Second at which the download began.
    started_at: i64 = 0,

    pub const State = enum { free, downloading, hashing };

    /// One HTTP request, and the context of its callback.
    const Request = struct {
        event_loop: *anyopaque = undefined,
        slot_index: u8 = 0,
        file_index: u32 = 0,
        start: u64 = 0,
        end: u64 = 0,
        /// The range is the whole file.
        whole_file: bool = false,
        /// The URL is where the seed has sent us before.
        moved: bool = false,
        /// Set while the HTTP executor may still report.
        running: bool = false,
        /// Of the HTTP executor.
        handle: u64 = 0,
        /// Belongs to us. The HTTP executor reads it while the request runs.
        url: []u8 = &.{},

        fn expected(self: *const Request) ExpectedRange {
            return .{ .range_start = self.start, .range_end = self.end, .whole_file = self.whole_file };
        }
    };

    fn reset(self: *WebSeedSlot) void {
        self.* = .{};
    }
};

/// End the downloads of a torrent that goes away.
pub fn cancelTorrent(el: anytype, torrent_id: TorrentId) void {
    for (&el.web_seed_slots) |*slot| {
        if (slot.state != .downloading or slot.torrent_id != torrent_id) continue;
        // Without an executor its requests are gone too.
        if (el.http_executor) |he| for (&slot.requests) |*request| {
            if (request.running) he.cancel(@fromBackingInt(request.handle));
        };
        freeSlot(el, slot);
    }
}

/// Free the memory of all downloads when the event loop ends. Their requests
/// have ended before.
pub fn deinit(el: anytype) void {
    for (&el.web_seed_slots) |*slot| {
        freeMemory(el, slot);
        slot.reset();
    }
}

fn webSeedCanDownload(el: anytype, tc: *const TorrentContext, piece_index: u32, piece_bytes: usize) bool {
    if (comptime @hasField(@TypeOf(el.*), "disk_scheduler") and @hasField(@TypeOf(el.*), "clock")) {
        const sess = tc.session orelse return true;
        if (comptime @hasDecl(@TypeOf(sess.layout), "firstFile") and @hasField(@TypeOf(sess.layout), "files")) {
            const file_index = sess.layout.firstFile(piece_index);
            if (file_index >= sess.layout.files.len) return true;
            const device = disk_io.deviceForFile(el, tc, @intCast(file_index));
            const now_ms = disk_io.schedulerNowMs(el);
            const domain = el.disk_scheduler.resolve(device, now_ms);
            return el.disk_scheduler.canAcceptDownload(domain, piece_bytes, el.download_budget.limit);
        }
    }
    return true;
}

/// Called each tick from the event loop. Scans torrents for available
/// web seeds and unclaimed pieces, then submits batched HTTP range requests
/// covering contiguous runs of pieces (up to web_seed_max_request_bytes).
pub fn tryAssignWebSeedPieces(el: anytype) void {
    // During graceful shutdown drain, don't start new web seed requests
    if (el.draining) return;
    // They would all fail, and then wait longer than the VPN is down.
    if (el.source.trouble != null) return;

    if (el.http_executor == null) return;

    for (el.web_seed_torrents.keys()) |torrent_id| {
        const tc = el.getTorrentContext(torrent_id) orelse continue;

        // Skip torrents without web seeds
        const wsm = tc.web_seed_manager orelse continue;

        // Skip torrents that are upload-only (complete or partial seed)
        if (tc.upload_only or !tc.disk.acceptsDownloads()) continue;

        const pt = tc.piece_tracker orelse continue;
        const sess = tc.session orelse continue;

        const now = el.clock.now();
        if (wsm.availableCount(now) == 0) continue;

        // Try to fill free web seed slots
        for (&el.web_seed_slots) |*slot| {
            if (slot.state != .free) continue;
            const jobs = el.verificationRoom();
            if (jobs == 0) return;
            const room = el.download_budget.webRoom();
            const max_bytes = @min(room, el.web_seed_max_request_bytes, max_run_bytes, el.allowance(torrent_id, .download));
            if (max_bytes == 0) break;

            // Claim a contiguous run of pieces up to max_bytes
            const claimed = wsm.claimPiece(pt, now);
            const first_piece = claimed orelse slowPeerPiece(el, torrent_id, pt, wsm, now) orelse break;
            const first_size = sess.layout.pieceSize(first_piece) catch {
                releaseRun(el, torrent_id, first_piece, 1);
                continue;
            };
            if (!webSeedCanDownload(el, tc, first_piece, first_size)) {
                el.download_budget.downstream_deferrals +|= 1;
                releaseRun(el, torrent_id, first_piece, 1);
                break;
            }

            const run_start = sess.layout.pieceOffset(first_piece) catch {
                releaseRun(el, torrent_id, first_piece, 1);
                continue;
            };

            if (first_size > room and
                (el.download_budget.web_reserved != 0 or el.download_budget.downstream() != 0))
            {
                releaseRun(el, torrent_id, first_piece, 1);
                break;
            }
            const seed_index = wsm.assignPiece(first_piece, now) orelse {
                releaseRun(el, torrent_id, first_piece, 1);
                break; // no more available seeds
            };

            // Extend the run: claim adjacent pieces
            var run_count: u32 = 0;
            var run_bytes: u32 = 0;
            var file_bytes: u32 = 0;
            var file_count: u32 = 0;
            var files = wsm.fileRanges(run_start);
            while (sess.layout.pieceSize(first_piece + run_count)) |size| {
                if (run_count > 0) {
                    if (run_count >= jobs) break;
                    if (run_bytes >= max_bytes or size > room -| run_bytes or size > max_run_bytes or file_count >= enough_files) break;
                    if (!webSeedCanDownload(el, tc, first_piece + run_count, size)) {
                        el.download_budget.downstream_deferrals +|= 1;
                        break;
                    }
                    if (claimed == null or !wsm.seedHas(seed_index, first_piece + run_count) or !pt.claimSpecificPiece(first_piece + run_count)) break;
                }
                run_count += 1;
                run_bytes += size;
                while (files.next(run_start + run_bytes)) |range| {
                    file_count += 1;
                    file_bytes += range.length;
                }
            } else |_| {} // the end of the torrent

            const run_buf = el.allocator.alloc(u8, run_bytes) catch {
                releaseRun(el, torrent_id, first_piece, run_count);
                wsm.markFailure(seed_index, now);
                continue;
            };

            if (file_bytes < run_bytes) @memset(run_buf, 0); // the rest is padding

            // Populate the slot
            slot.state = .downloading;
            slot.seed_index = seed_index;
            slot.torrent_id = torrent_id;
            slot.first_piece = first_piece;
            slot.piece_count = run_count;
            slot.total_bytes = run_bytes;
            slot.buf = run_buf;
            slot.reserved_bytes = @as(usize, run_bytes) * (if (run_count == 1) @as(usize, 1) else 2);
            el.download_budget.web_reserved += slot.reserved_bytes;
            slot.files = wsm.fileRanges(run_start);
            slot.bytes_to_ask = file_bytes;
            slot.started_at = now;

            log.debug("assigned web seed pieces", .{
                .first_piece = first_piece,
                .last_piece = first_piece + run_count - 1,
                .pieces = run_count,
                .bytes = run_bytes,
                .seed_index = seed_index,
                .files = file_count,
            });
            // A failure gives back what does not come.
            el.spend(torrent_id, .download, file_bytes);
            continueRun(el, slot);
        }
    }
}

/// Ask for the next files of a run, or end it.
fn continueRun(el: anytype, slot: *WebSeedSlot) void {
    while (!slot.failed and slot.running < max_requests) {
        const range = slot.files.next(slot.files.start + slot.total_bytes) orelse break;
        slot.bytes_to_ask -= range.length;
        requestFile(el, slot, range) catch |err| {
            log.warn("cannot request web seed file", .{ .file_index = range.file_index, .reason = err });
            slot.bytes_to_ask += range.length;
            slot.failed = true;
            slot.only_missing = false;
        };
    }
    if (slot.running > 0) return;
    if (slot.failed) failSlot(el, slot) else submitPieces(el, slot);
}

fn slotIndex(el: anytype, slot: *WebSeedSlot) u8 {
    const base = @intFromPtr(&el.web_seed_slots[0]);
    const ptr = @intFromPtr(slot);
    return @intCast((ptr - base) / @sizeOf(WebSeedSlot));
}

fn requestFile(el: anytype, slot: *WebSeedSlot, range: FileRange) !void {
    const EventLoop = @TypeOf(el.*);
    const he = el.http_executor orelse return error.NoHttpExecutor;
    const HttpExecutor = @TypeOf(he.*);
    const tc = el.getTorrentContext(slot.torrent_id) orelse return error.TorrentNotFound;
    const wsm = tc.web_seed_manager orelse return error.NoWebSeeds;

    const request = for (&slot.requests) |*request| {
        if (!request.running) break request;
    } else unreachable;
    const url = try wsm.currentUrl(el.allocator, slot.seed_index, range.file_index);
    request.* = .{
        .event_loop = el,
        .slot_index = slotIndex(el, slot),
        .file_index = range.file_index,
        .start = range.range_start,
        .end = range.range_end,
        .whole_file = range.range_start == 0 and range.length == wsm.files[range.file_index].length,
        .moved = url.moved,
        .running = true,
        .url = url.text,
    };
    slot.running += 1;
    errdefer {
        slot.running -= 1;
        request.* = .{};
        el.allocator.free(url.text);
    }

    var job = HttpExecutor.Job.initKeepingUrl(
        @ptrCast(request),
        webSeedRangeCompleteFor(EventLoop, HttpExecutor),
        try Url.parse(url.text),
    );

    var range_hdr_buf: [HttpExecutor.max_header_len]u8 = undefined;
    const range_hdr = try std.fmt.bufPrint(&range_hdr_buf, "Range: bytes={d}-{d}", .{
        range.range_start,
        range.range_end,
    });
    job.extra_headers[0] = try HttpExecutor.ExtraHeader.set(range_hdr);

    // The body is written directly into the run buffer.
    job.target_buf = slot.buf.?[range.buf_offset..][0..range.length];
    job.accepts = acceptsAnswer;
    job.no_local = url.no_local;

    request.handle = @backingInt(try he.submit(job));
}

/// Whether the body of an answer is what a request asked for. If not, it may be
/// much larger than that.
fn acceptsAnswer(context: *anyopaque, status: u16, headers: []const u8) bool {
    const request: *const WebSeedSlot.Request = @ptrCast(@alignCast(context));
    validateHead(status, headers, request.expected()) catch return false;
    return true;
}

const RangeResponse = struct {
    status: u16,
    headers: ?[]const u8,
    target_bytes_written: u32,
};

const ExpectedRange = struct {
    range_start: u64,
    range_end: u64,
    whole_file: bool = false,
};

fn validateRangeResponse(response: RangeResponse, expected: ExpectedRange) error{InvalidRangeResponse}!void {
    if (expected.range_end < expected.range_start) return error.InvalidRangeResponse;
    const expected_len_u64 = expected.range_end - expected.range_start + 1;
    if (expected_len_u64 > std.math.maxInt(u32)) return error.InvalidRangeResponse;
    const expected_len: u32 = @intCast(expected_len_u64);

    if (response.target_bytes_written != expected_len) return error.InvalidRangeResponse;
    return validateHead(response.status, response.headers orelse return error.InvalidRangeResponse, expected);
}

fn validateHead(status: u16, headers: []const u8, expected: ExpectedRange) error{InvalidRangeResponse}!void {
    const expected_len = expected.range_end - expected.range_start + 1;
    const content_length = http_text.contentLength(headers) catch return error.InvalidRangeResponse;
    if (content_length) |content_len| {
        if (content_len != expected_len) return error.InvalidRangeResponse;
    }

    switch (status) {
        206 => {
            if (!contentRangeMatches(headers, expected)) return error.InvalidRangeResponse;
        },
        200 => {
            // The server ignores `Range` and sends the file from its start. That
            // is fine only for somebody who wants all of it.
            if (!expected.whole_file) return error.InvalidRangeResponse;
        },
        else => return error.InvalidRangeResponse,
    }
}

fn contentRangeMatches(headers: []const u8, expected: ExpectedRange) bool {
    const value = http_text.findHeader(headers, "content-range") orelse return false;
    if (!std.ascii.startsWithIgnoreCase(value, "bytes")) return false;
    if (value.len == "bytes".len) return false;
    if (value["bytes".len] != ' ' and value["bytes".len] != '\t') return false;

    const range_part = std.mem.trim(u8, value["bytes".len..], " \t");
    const slash = std.mem.indexOfScalar(u8, range_part, '/') orelse return false;
    const byte_range = range_part[0..slash];
    const dash = std.mem.indexOfScalar(u8, byte_range, '-') orelse return false;

    const start = std.fmt.parseInt(u64, std.mem.trim(u8, byte_range[0..dash], " \t"), 10) catch return false;
    const end = std.fmt.parseInt(u64, std.mem.trim(u8, byte_range[dash + 1 ..], " \t"), 10) catch return false;
    return start == expected.range_start and end == expected.range_end;
}

/// HttpExecutor completion callback for a single range request.
fn webSeedRangeCompleteFor(
    comptime EventLoop: type,
    comptime HttpExecutor: type,
) *const fn (*anyopaque, HttpExecutor.RequestResult) void {
    return struct {
        fn callback(context: *anyopaque, result: HttpExecutor.RequestResult) void {
            const range: *WebSeedSlot.Request = @ptrCast(@alignCast(context));
            const el: *EventLoop = @ptrCast(@alignCast(range.event_loop));
            el.allocator.free(range.url);
            range.url = &.{};
            range.running = false;
            const expected_range = range.expected();
            const slot = &el.web_seed_slots[range.slot_index];
            std.debug.assert(slot.state == .downloading);
            slot.running -= 1;

            const range_valid = if (result.err == null) blk: {
                validateRangeResponse(.{
                    .status = result.status,
                    .headers = result.headers,
                    .target_bytes_written = result.target_bytes_written,
                }, expected_range) catch break :blk false;
                break :blk true;
            } else false;

            // Check HTTP status and range contract.
            if (result.err != null or !range_valid) {
                slot.failed = true;
                const asked = range.end - range.start + 1;
                el.giveBack(slot.torrent_id, .download, asked -| result.target_bytes_written);

                // A change on this side says nothing about the web seed.
                if (result.err == null or result.err.? != error.NetworkInterfaceChanged) {
                    log.warn("web seed range failed", .{
                        .first_piece = slot.first_piece,
                        .last_piece = slot.first_piece + slot.piece_count - 1,
                        .status = result.status,
                        .reason = result.err,
                        .bytes = result.target_bytes_written,
                        .expected_start = expected_range.range_start,
                        .expected_end = expected_range.range_end,
                    });
                    if (!blameFile(el, slot, range, result.err == null, result.status)) slot.only_missing = false;
                }
            } else {
                noteGoodAnswer(el, slot, range, result);
                el.accountTorrentBytes(slot.torrent_id, result.target_bytes_written, 0);
            }

            continueRun(el, slot);
        }
    }.callback;
}

/// A request failed. Whether only this file is the reason, and the seed is
/// not asked for it again.
fn blameFile(el: anytype, slot: *const WebSeedSlot, request: *const WebSeedSlot.Request, answered: bool, status: u16) bool {
    const tc = el.getTorrentContext(slot.torrent_id) orelse return false;
    const wsm = tc.web_seed_manager orelse return false;
    if (request.moved) {
        // Perhaps it is only missing there.
        wsm.markMoveFailed(slot.seed_index);
        return false;
    }
    if (!answered) return false;
    const now = el.clock.now();
    const missing = switch (status) {
        // The file is not there, or it is shorter than ours.
        404, 410, 416 => true,
        200, 206 => wsm.markRefused(slot.seed_index, request.file_index, now),
        else => false,
    };
    if (!missing) return false;
    const sess = tc.session orelse return false;
    const file = sess.layout.files[request.file_index];
    log.info("web seed does not have file", .{ .seed_index = slot.seed_index, .file_index = request.file_index });
    wsm.markMissing(slot.seed_index, .{
        .first = file.first_piece,
        .end = file.end_piece_exclusive,
        .piece_count = sess.layout.piece_count,
    }, now) catch return false;
    return true;
}

fn noteGoodAnswer(el: anytype, slot: *const WebSeedSlot, request: *const WebSeedSlot.Request, result: anytype) void {
    const tc = el.getTorrentContext(slot.torrent_id) orelse return;
    const wsm = tc.web_seed_manager orelse return;
    wsm.markAccepted(slot.seed_index, request.file_index);
    // Without memory, the next redirect may do it.
    if (result.moved_to) |to| wsm.markMoved(slot.seed_index, request.file_index, to.url, to.no_local) catch {};
}

/// The bytes of a run are here. Pass each piece on, to be hashed and written.
fn submitPieces(el: anytype, slot: *WebSeedSlot) void {
    // Whoever gives up one of these pieces from now on need not leave it to us.
    slot.state = .hashing;
    defer freeSlot(el, slot);
    const tc = el.getTorrentContext(slot.torrent_id) orelse return;
    const sess = tc.session orelse return;
    const pt = tc.piece_tracker orelse return;
    const run_buf = slot.buf orelse return;

    var dropped = false;
    var offset: usize = 0;
    for (slot.first_piece..slot.first_piece + slot.piece_count) |i| {
        const piece_index: u32 = @intCast(i);
        const size = sess.layout.pieceSize(piece_index) catch return;
        const data = run_buf[offset..][0..size];
        offset += size;
        if (!pt.markArrived(piece_index)) {
            tc.wasted_bytes += size;
            continue;
        }
        el.dropDownloadingPiece(slot.torrent_id, piece_index);
        submitPiece(el, tc, slot, piece_index, data) catch |err| {
            log.debug("web seed piece dropped", .{ .piece = piece_index, .reason = err });
            peer_policy.releaseArrived(el, slot.torrent_id, piece_index);
            dropped = true;
        };
    }
    // The next run can start while these pieces are hashed and written. But if
    // one was dropped, the same would happen again at once.
    const wsm = tc.web_seed_manager orelse return;
    if (dropped) wsm.markFailure(slot.seed_index, el.clock.now()) else wsm.markSuccess(slot.seed_index, slot.total_bytes);
}

fn submitPiece(el: anytype, tc: *const TorrentContext, slot: *WebSeedSlot, piece_index: u32, data: []u8) !void {
    const torrent_id = slot.torrent_id;
    const seed_index = slot.seed_index;
    const hash, const options = peer_policy.expectedHash(tc, piece_index) orelse return error.UnknownHash;
    const buf = if (data.len == slot.buf.?.len) take: {
        // This is the entire allocation. Transfer it exactly once, also
        // when verification fails synchronously.
        slot.buf = null;
        break :take data;
    } else try el.allocator.dupe(u8, data);
    if (el.hasher) |h| {
        errdefer el.allocator.free(buf);
        try h.submitVerifyEx(peer_policy.slotOfWebSeed(seed_index), piece_index, buf, hash, torrent_id, options);
        el.download_budget.hashing += buf.len;
        return;
    }
    // Without hasher threads.
    const check = Hasher.check(buf, hash, options);
    if (check.is_contradiction) peer_policy.stopContradictoryTorrent(el, torrent_id, piece_index);
    if (!check.valid) {
        el.allocator.free(buf);
        return error.WrongHash;
    }
    if (tc.web_seed_manager) |wsm| wsm.markVerified(seed_index);
    disk_io.startPieceWrite(el, torrent_id, piece_index, 0, buf);
}

/// The web seed did not deliver everything.
fn failSlot(el: anytype, slot: *WebSeedSlot) void {
    el.giveBack(slot.torrent_id, .download, slot.bytes_to_ask);
    if (el.getTorrentContext(slot.torrent_id)) |tc| {
        if (tc.web_seed_manager) |wsm| {
            if (slot.only_missing) wsm.markEnded(slot.seed_index) else wsm.markFailure(slot.seed_index, el.clock.now());
        }
    }
    freeSlot(el, slot);
}

/// Give up the pieces that have not arrived.
fn freeSlot(el: anytype, slot: *WebSeedSlot) void {
    const run = slot.*;
    freeMemory(el, slot);
    slot.reset();
    releaseRun(el, run.torrent_id, run.first_piece, run.piece_count);
}

fn freeMemory(el: anytype, slot: *const WebSeedSlot) void {
    el.download_budget.web_reserved -= slot.reserved_bytes;
    if (slot.buf) |buf| el.allocator.free(buf);
    for (&slot.requests) |*request| el.allocator.free(request.url);
}

fn releaseRun(el: anytype, torrent_id: TorrentId, first_piece: u32, count: u32) void {
    for (first_piece..first_piece + count) |i| peer_policy.releaseDownload(el, torrent_id, @intCast(i));
}

/// A piece for the endgame, when each piece has an owner: one that peers have
/// left, or one that they need long for. No other web seed may work on it.
fn slowPeerPiece(el: anytype, torrent_id: TorrentId, pt: *PieceTracker, wsm: *const WebSeedManager, now: i64) ?u32 {
    var it = el.downloading_pieces.valueIterator();
    next: while (it.next()) |dp_ptr| {
        const dp = dp_ptr.*;
        if (dp.torrent_id != torrent_id or !pt.needsPiece(dp.piece_index)) continue;
        if (!wsm.canGive(dp.piece_index, now)) continue;
        for (&el.web_seed_slots) |*slot| {
            if (slot.state == .downloading and slot.torrent_id == torrent_id and
                dp.piece_index >= slot.first_piece and dp.piece_index - slot.first_piece < slot.piece_count) continue :next;
        }
        if (dp.peer_count == 0) return dp.piece_index;
        const age = now - dp.started_at;
        if (age < peer_policy.endgame_patience) continue;
        const left: i64 = dp.blocks_total - dp.blocks_received;
        // The time that the rest takes at the speed so far.
        if (dp.blocks_received == 0 or @divTrunc(left * age, dp.blocks_received) > peer_policy.endgame_patience) return dp.piece_index;
    }
    return null;
}

// ── Tests ────────────────────────────────────────────────

test "WebSeedSlot reset" {
    var slot = WebSeedSlot{
        .state = .downloading,
        .seed_index = 3,
        .torrent_id = 1,
        .first_piece = 10,
        .piece_count = 4,
        .total_bytes = 65536,
        .running = 1,
        .failed = true,
        .started_at = 2,
    };
    slot.reset();
    try std.testing.expectEqual(WebSeedSlot.State.free, slot.state);
    try std.testing.expectEqual(@as(u32, 0), slot.first_piece);
    try std.testing.expectEqual(@as(u32, 0), slot.piece_count);
    try std.testing.expectEqual(@as(u32, 0), slot.total_bytes);
    try std.testing.expectEqual(@as(?[]u8, null), slot.buf);
    try std.testing.expectEqual(@as(u32, 0), slot.started_at);
}

const FakeWebSeedResponseMode = enum {
    honor_range,
    ignore_range_with_200,
    interface_changed,
};

const FakeWebSeedServer = struct {
    data: []const u8,
    expected_range_header: []const u8,
    response_mode: FakeWebSeedResponseMode,
    request_count: u32 = 0,
    validated_range_count: u32 = 0,
    observed_range_buf: [128]u8 = undefined,
    observed_range_len: usize = 0,
    headers_buf: [256]u8 = undefined,

    fn observedRange(self: *const FakeWebSeedServer) []const u8 {
        return self.observed_range_buf[0..self.observed_range_len];
    }

    fn handle(self: *FakeWebSeedServer, job: FakeHttpExecutor.Job) void {
        self.request_count += 1;

        const range_line = findRangeHeader(&job) orelse {
            self.complete(job, .{
                .status = 400,
                .headers = self.formatHeaders("HTTP/1.1 400 Bad Request\r\nContent-Length: 0\r\n"),
                .target_bytes_written = 0,
            });
            return;
        };

        self.observed_range_len = @min(range_line.len, self.observed_range_buf.len);
        @memcpy(self.observed_range_buf[0..self.observed_range_len], range_line[0..self.observed_range_len]);

        if (!std.mem.eql(u8, range_line, self.expected_range_header)) {
            self.complete(job, .{
                .status = 412,
                .headers = self.formatHeaders("HTTP/1.1 412 Precondition Failed\r\nContent-Length: 0\r\n"),
                .target_bytes_written = 0,
            });
            return;
        }
        self.validated_range_count += 1;

        const requested = parseFakeRange(range_line) orelse {
            self.complete(job, .{
                .status = 416,
                .headers = self.formatHeaders("HTTP/1.1 416 Range Not Satisfiable\r\nContent-Length: 0\r\n"),
                .target_bytes_written = 0,
            });
            return;
        };

        switch (self.response_mode) {
            .honor_range => {
                if (requested.end >= self.data.len or requested.start > requested.end) {
                    const headers = std.fmt.bufPrint(
                        &self.headers_buf,
                        "HTTP/1.1 416 Range Not Satisfiable\r\nContent-Range: bytes */{d}\r\nContent-Length: 0\r\n",
                        .{self.data.len},
                    ) catch unreachable;
                    self.complete(job, .{ .status = 416, .headers = headers, .target_bytes_written = 0 });
                    return;
                }

                const body = self.data[requested.start .. requested.end + 1];
                const written = writeToTarget(job, body);
                const headers = std.fmt.bufPrint(
                    &self.headers_buf,
                    "HTTP/1.1 206 Partial Content\r\nContent-Length: {d}\r\nContent-Range: bytes {d}-{d}/{d}\r\n",
                    .{ body.len, requested.start, requested.end, self.data.len },
                ) catch unreachable;
                self.complete(job, .{ .status = 206, .headers = headers, .target_bytes_written = written });
            },
            .ignore_range_with_200 => {
                const written = writeToTarget(job, self.data);
                const headers = std.fmt.bufPrint(
                    &self.headers_buf,
                    "HTTP/1.1 200 OK\r\nContent-Length: {d}\r\n",
                    .{self.data.len},
                ) catch unreachable;
                self.complete(job, .{ .status = 200, .headers = headers, .target_bytes_written = written });
            },
            .interface_changed => {
                self.complete(job, .{ .err = error.NetworkInterfaceChanged });
            },
        }
    }

    fn complete(self: *FakeWebSeedServer, job: FakeHttpExecutor.Job, result: FakeHttpExecutor.RequestResult) void {
        _ = self;
        job.on_complete(job.context, result);
    }

    fn formatHeaders(self: *FakeWebSeedServer, value: []const u8) []const u8 {
        @memcpy(self.headers_buf[0..value.len], value);
        return self.headers_buf[0..value.len];
    }

    fn findRangeHeader(job: *const FakeHttpExecutor.Job) ?[]const u8 {
        for (&job.extra_headers) |*header| {
            const line = header.slice();
            if (line.len == 0) continue;
            const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
            if (std.ascii.eqlIgnoreCase(line[0..colon], "range")) return line;
        }
        return null;
    }

    fn parseFakeRange(line: []const u8) ?struct { start: usize, end: usize } {
        const value = http_text.findHeader(line, "range") orelse return null;
        if (!std.ascii.startsWithIgnoreCase(value, "bytes=")) return null;
        const spec = value["bytes=".len..];
        const dash = std.mem.indexOfScalar(u8, spec, '-') orelse return null;
        const start = std.fmt.parseInt(usize, spec[0..dash], 10) catch return null;
        const end = std.fmt.parseInt(usize, spec[dash + 1 ..], 10) catch return null;
        return .{ .start = start, .end = end };
    }

    fn writeToTarget(job: FakeHttpExecutor.Job, body: []const u8) u32 {
        const target = job.target_buf orelse return 0;
        const start: usize = @intCast(job.target_offset);
        if (start >= target.len) return 0;
        const copy_len = @min(body.len, target.len - start);
        @memcpy(target[start .. start + copy_len], body[0..copy_len]);
        return @intCast(copy_len);
    }
};

const FakeHttpExecutor = struct {
    server: *FakeWebSeedServer,
    submit_count: u32 = 0,

    pub const CompletionFn = *const fn (*anyopaque, RequestResult) void;
    pub const max_extra_headers = 4;

    pub const RequestResult = struct {
        status: u16 = 0,
        body: ?[]const u8 = null,
        headers: ?[]const u8 = null,
        target_bytes_written: u32 = 0,
        err: ?anyerror = null,
        moved_to: ?struct { url: []const u8, no_local: bool } = null,
    };

    pub const max_header_len = 256;

    pub const ExtraHeader = struct {
        data: [max_header_len]u8 = undefined,
        len: u16 = 0,

        pub fn slice(self: *const ExtraHeader) []const u8 {
            return self.data[0..self.len];
        }

        pub fn set(value: []const u8) error{TooLong}!ExtraHeader {
            if (value.len > max_header_len) return error.TooLong;
            var h = ExtraHeader{ .len = @intCast(value.len) };
            @memcpy(h.data[0..value.len], value);
            return h;
        }
    };

    pub const Job = struct {
        context: *anyopaque,
        on_complete: CompletionFn,
        extra_headers: [max_extra_headers]ExtraHeader = @as([max_extra_headers]ExtraHeader, @splat(.{})),
        target_buf: ?[]u8 = null,
        target_offset: u32 = 0,
        accepts: ?*const fn (*anyopaque, u16, []const u8) bool = null,
        no_local: bool = false,

        pub fn initKeepingUrl(context: *anyopaque, on_complete: CompletionFn, _: Url) Job {
            return .{ .context = context, .on_complete = on_complete };
        }
    };

    pub fn submit(self: *FakeHttpExecutor, job: Job) !enum(u64) { only } {
        self.submit_count += 1;
        self.server.handle(job);
        return .only;
    }
};

const FakeClock = struct {
    value: i64 = 100,

    fn now(self: *FakeClock) i64 {
        return self.value;
    }
};

const FakeHasher = struct {
    /// Refuse the next piece.
    fails: bool = false,
    pieces: std.ArrayList(struct { index: u32, buf: []u8 }) = .empty,

    fn submitVerifyEx(
        self: *FakeHasher,
        _: u16,
        piece_index: u32,
        piece_buf: []u8,
        _: [20]u8,
        _: TorrentId,
        _: Hasher.VerifyOptions,
    ) !void {
        if (self.fails) {
            self.fails = false;
            return error.OutOfMemory;
        }
        try self.pieces.append(std.testing.allocator, .{ .index = piece_index, .buf = piece_buf });
    }
};

const FakeIO = struct {
    const Cb = @import("io_interface.zig").Callback;
    const Completion = @import("io_interface.zig").Completion;

    pub fn read(_: *FakeIO, _: anytype, _: *Completion, _: ?*anyopaque, _: Cb) !void {
        return error.UnexpectedRead;
    }

    pub fn write(_: *FakeIO, _: anytype, _: *Completion, _: ?*anyopaque, _: Cb) !void {
        return error.UnexpectedWrite;
    }

    pub fn timeout(_: *FakeIO, _: anytype, _: *Completion, _: ?*anyopaque, _: Cb) !void {
        return error.UnexpectedTimeout;
    }
};

const FakeEventLoop = struct {
    pub const PendingWriteKey = struct {
        piece_index: u32,
        torrent_id: TorrentId,
    };

    pub const PendingWrite = struct {
        write_id: u32,
        piece_index: u32,
        torrent_id: TorrentId,
        slot: u16,
        buf: []u8,
        spans_remaining: u32,
        write_failed: bool = false,
        sched_charges: @import("disk_scheduler.zig").ChargeSet = .{},
    };

    allocator: std.mem.Allocator,
    clock: FakeClock = .{},
    io: FakeIO = .{},
    disk_ops: disk_io.DiskOpOf(FakeEventLoop).Pool = .{},
    download_pool: @import("downloading_piece.zig").DownloadPool = .{},
    data_files: struct {
        pub fn submit(_: *@This(), io: *FakeIO, op: anytype, c: *FakeIO.Completion, ud: ?*anyopaque, cb: FakeIO.Cb) !void {
            if (@hasField(@TypeOf(op), "write")) return io.write(op.write, c, ud, cb);
            return io.read(op.read, c, ud, cb);
        }
    } = .{},
    download_budget: @import("transfer_memory.zig").DownloadBudget = .{},
    web_seed_slots: [max_web_seed_slots]WebSeedSlot = @as([max_web_seed_slots]WebSeedSlot, @splat(.{})),
    torrent_id: TorrentId,
    tc: *TorrentContext,
    hasher: ?*FakeHasher = null,
    http_executor: ?*FakeHttpExecutor = null,
    accounted_download_bytes: u64 = 0,
    has_new_pieces: bool = false,
    draining: bool = false,
    refill_needed: bool = false,
    downloading_pieces: @import("downloading_piece.zig").DownloadingPieceMap = .empty,
    rechecks: std.ArrayList(*@import("recheck.zig").AsyncRecheck) = .empty,
    /// The pieces that the handler wanted to write to disk.
    written: Bitfield = undefined,

    pub fn verificationRoom(_: *const FakeEventLoop) usize {
        return std.math.maxInt(usize);
    }

    pub fn dropDownloadingPiece(_: *FakeEventLoop, _: TorrentId, _: u32) void {}

    pub fn allowance(_: *FakeEventLoop, _: TorrentId, comptime _: anytype) u64 {
        return std.math.maxInt(u64);
    }

    pub fn spend(_: *FakeEventLoop, _: TorrentId, comptime _: anytype, _: u64) void {}

    pub const giveBack = spend;

    pub fn getTorrentContext(self: *FakeEventLoop, torrent_id: TorrentId) ?*TorrentContext {
        if (torrent_id != self.torrent_id) return null;
        return self.tc;
    }

    pub fn createPendingWrite(self: *FakeEventLoop, key: PendingWriteKey, pending_write: PendingWrite) !u32 {
        _ = pending_write;
        try self.written.set(key.piece_index);
        return error.UnexpectedWrite;
    }

    pub fn getPendingWrite(self: *FakeEventLoop, key: PendingWriteKey) ?*PendingWrite {
        _ = self;
        _ = key;
        return null;
    }

    pub fn getPendingWriteById(self: *FakeEventLoop, write_id: u32) ?*PendingWrite {
        _ = self;
        _ = write_id;
        return null;
    }

    pub fn removePendingWriteById(self: *FakeEventLoop, write_id: u32) ?PendingWrite {
        _ = self;
        _ = write_id;
        return null;
    }

    pub fn accountTorrentBytes(self: *FakeEventLoop, torrent_id: TorrentId, dl_bytes: usize, ul_bytes: usize) void {
        _ = ul_bytes;
        if (torrent_id != self.torrent_id) return;
        self.accounted_download_bytes += dl_bytes;
    }

    pub fn markPieceAwaitingDurability(self: *FakeEventLoop, torrent_id: TorrentId, piece_index: u32) !void {
        _ = self;
        _ = torrent_id;
        _ = piece_index;
    }

    pub fn isRechecking(_: *const FakeEventLoop, _: anytype) bool {
        return false;
    }

    pub fn submitTorrentSync(self: *FakeEventLoop, torrent_id: TorrentId, force_even_if_clean: bool) void {
        _ = self;
        _ = torrent_id;
        _ = force_even_if_clean;
    }
};

fn initSingleFileWebSeedManager(allocator: std.mem.Allocator) !WebSeedManager {
    const urls = [_][]const u8{"http://webseed.test/file.bin"};
    return WebSeedManager.init(
        allocator,
        &urls,
        "file.bin",
        false,
        &.{.{ .length = 16, .path = &.{} }},
        8,
        16,
    );
}

fn initFakeTorrentContext(wsm: *WebSeedManager, pt: ?*PieceTracker) TorrentContext {
    const no_fds: []const posix.fd_t = &.{};
    return .{
        .session = null,
        .piece_tracker = pt,
        .shared_fds = no_fds,
        .info_hash = @as([20]u8, @splat(0)),
        .peer_id = @as([20]u8, @splat(0)),
        .web_seed_manager = wsm,
    };
}

test "web seed fake server validates requested Range header through handler flow" {
    var wsm = try initSingleFileWebSeedManager(std.testing.allocator);
    defer wsm.deinit();
    const seed_index = wsm.assignPiece(0, 0).?;

    var tc = initFakeTorrentContext(&wsm, null);
    var el = FakeEventLoop{
        .allocator = std.testing.allocator,
        .torrent_id = 7,
        .tc = &tc,
    };

    var server = FakeWebSeedServer{
        .data = "0123456789abcdef",
        .expected_range_header = "Range: bytes=4-11",
        .response_mode = .honor_range,
    };
    var executor = FakeHttpExecutor{ .server = &server };
    el.http_executor = &executor;

    var run_buf = try std.testing.allocator.alloc(u8, 12);
    defer std.testing.allocator.free(run_buf);
    @memset(run_buf, '.');

    el.web_seed_slots[0] = .{
        .state = .downloading,
        .seed_index = seed_index,
        .torrent_id = el.torrent_id,
        .first_piece = 0,
        .piece_count = 1,
        .total_bytes = @intCast(run_buf.len),
        .buf = run_buf,
        .running = 1, // another one
    };

    try requestFile(&el, &el.web_seed_slots[0], .{
        .file_index = 0,
        .range_start = 4,
        .range_end = 11,
        .buf_offset = 2,
        .length = 8,
    });

    try std.testing.expectEqual(@as(u32, 1), executor.submit_count);
    try std.testing.expectEqual(@as(u32, 1), server.request_count);
    try std.testing.expectEqual(@as(u32, 1), server.validated_range_count);
    try std.testing.expectEqualStrings("Range: bytes=4-11", server.observedRange());
    try std.testing.expectEqualStrings("456789ab", run_buf[2..10]);
    try std.testing.expectEqual(1, el.web_seed_slots[0].running);
    try std.testing.expect(!el.web_seed_slots[0].failed);
    try std.testing.expectEqual(WebSeedSlot.State.downloading, el.web_seed_slots[0].state);
    try std.testing.expectEqual(@as(u64, 8), el.accounted_download_bytes);
}

test "web seed fake server ignored Range response fails handler slot end-to-end" {
    try testInterruptedWebSeedRange(.ignore_range_with_200);
}

test "a network interface switch releases a web seed range without blaming the seed" {
    try testInterruptedWebSeedRange(.interface_changed);
}

fn testInterruptedWebSeedRange(mode: FakeWebSeedResponseMode) !void {
    var initial = try Bitfield.init(std.testing.allocator, 2);
    defer initial.deinit(std.testing.allocator);
    var pt = try PieceTracker.init(std.testing.allocator, 2, 8, 16, &initial, 0);
    defer pt.deinit(std.testing.allocator);
    try std.testing.expect(pt.claimSpecificPiece(0));

    var wsm = try initSingleFileWebSeedManager(std.testing.allocator);
    defer wsm.deinit();
    const seed_index = wsm.assignPiece(0, 0).?;

    var tc = initFakeTorrentContext(&wsm, &pt);
    var el = FakeEventLoop{
        .allocator = std.testing.allocator,
        .torrent_id = 7,
        .tc = &tc,
    };

    var server = FakeWebSeedServer{
        .data = "0123456789abcdef",
        .expected_range_header = "Range: bytes=4-11",
        .response_mode = mode,
    };
    var executor = FakeHttpExecutor{ .server = &server };
    el.http_executor = &executor;

    const run_buf = try std.testing.allocator.alloc(u8, 16);
    @memset(run_buf, '.');

    el.web_seed_slots[0] = .{
        .state = .downloading,
        .seed_index = seed_index,
        .torrent_id = el.torrent_id,
        .first_piece = 0,
        .piece_count = 1,
        .total_bytes = @intCast(run_buf.len),
        .buf = run_buf,
    };

    try requestFile(&el, &el.web_seed_slots[0], .{
        .file_index = 0,
        .range_start = 4,
        .range_end = 11,
        .buf_offset = 0,
        .length = 8,
    });

    try std.testing.expectEqual(@as(u32, 1), server.validated_range_count);
    try std.testing.expectEqualStrings("Range: bytes=4-11", server.observedRange());
    try std.testing.expectEqual(WebSeedSlot.State.free, el.web_seed_slots[0].state);
    const expect_failure = mode != .interface_changed;
    try std.testing.expectEqual(@as(u32, @intFromBool(expect_failure)), wsm.seeds[seed_index].failed_requests);
    try std.testing.expectEqual(@as(u32, @intFromBool(expect_failure)), wsm.seeds[seed_index].consecutive_failures);
    try std.testing.expectEqual(@as(i64, if (expect_failure) 105 else 0), wsm.seeds[seed_index].backoff_until);
    try std.testing.expect(pt.claimSpecificPiece(0));
}

test "web seed fake server may ignore the Range of a whole file" {
    var wsm = try initSingleFileWebSeedManager(std.testing.allocator);
    defer wsm.deinit();
    const seed_index = wsm.assignPiece(0, 0).?;

    var tc = initFakeTorrentContext(&wsm, null);
    var el = FakeEventLoop{
        .allocator = std.testing.allocator,
        .torrent_id = 7,
        .tc = &tc,
    };

    var server = FakeWebSeedServer{
        .data = "0123456789abcdef",
        .expected_range_header = "Range: bytes=0-15",
        .response_mode = .ignore_range_with_200,
    };
    var executor = FakeHttpExecutor{ .server = &server };
    el.http_executor = &executor;

    const run_buf = try std.testing.allocator.alloc(u8, 16);
    defer std.testing.allocator.free(run_buf);
    @memset(run_buf, '.');

    el.web_seed_slots[0] = .{
        .state = .downloading,
        .seed_index = seed_index,
        .torrent_id = el.torrent_id,
        .first_piece = 0,
        .piece_count = 1,
        .total_bytes = @intCast(run_buf.len),
        .buf = run_buf,
        .running = 1, // another one
    };

    try requestFile(&el, &el.web_seed_slots[0], .{
        .file_index = 0,
        .range_start = 0,
        .range_end = 15,
        .buf_offset = 0,
        .length = 16,
    });

    try std.testing.expectEqual(@as(u32, 1), server.validated_range_count);
    try std.testing.expectEqualStrings("Range: bytes=0-15", server.observedRange());
    try std.testing.expectEqual(1, el.web_seed_slots[0].running);
    try std.testing.expect(!el.web_seed_slots[0].failed);
    try std.testing.expectEqualStrings(server.data, run_buf);
}

test "a corrupt piece from a web seed is not written" {
    const a = std.testing.allocator;
    const data = "good....bad.....";
    var hashes: [40]u8 = undefined;
    const Sha1 = @import("../crypto/root.zig").Sha1;
    Sha1.hash(data[0..8], hashes[0..20], .{});
    Sha1.hash("not bad.", hashes[20..40], .{});
    const torrent = try std.mem.concat(a, u8, &.{
        "d8:announce8:http://t4:infod6:lengthi16e4:name1:f12:piece lengthi8e6:pieces40:", &hashes, "ee",
    });
    defer a.free(torrent);
    var session = try @import("../torrent/session.zig").Session.load(a, torrent, "/unused");
    defer session.deinit(a);

    var none = try Bitfield.init(a, 2);
    defer none.deinit(a);
    var pt = try PieceTracker.init(a, 2, 8, 16, &none, 0);
    defer pt.deinit(a);
    try std.testing.expect(pt.claimSpecificPiece(0) and pt.claimSpecificPiece(1));

    var wsm = try initSingleFileWebSeedManager(a);
    defer wsm.deinit();
    var tc = initFakeTorrentContext(&wsm, &pt);
    tc.session = &session;
    tc.shared_fds = &.{50};
    var el = FakeEventLoop{ .allocator = a, .torrent_id = 7, .tc = &tc, .written = none };
    const slot = &el.web_seed_slots[0];
    slot.* = .{ .state = .downloading, .torrent_id = 7, .piece_count = 2, .total_bytes = 16, .buf = try a.dupe(u8, data) };
    submitPieces(&el, slot);
    try std.testing.expect(el.written.has(0));
    try std.testing.expect(!el.written.has(1));
    // The corrupt piece can be downloaded again.
    try std.testing.expect(pt.claimSpecificPiece(1));
}

test "a web seed piece that the hasher refuses is released, and the next one keeps its data" {
    const a = std.testing.allocator;
    const torrent = "d8:announce8:http://t4:infod6:lengthi14e4:name1:f12:piece lengthi8e6:pieces40:" ++ @as([40]u8, @splat('h')) ++ "ee";
    var session = try @import("../torrent/session.zig").Session.load(a, torrent, "/unused");
    defer session.deinit(a);
    var none = try Bitfield.init(a, 2);
    defer none.deinit(a);
    var pt = try PieceTracker.init(a, 2, 8, 14, &none, 0);
    defer pt.deinit(a);
    try std.testing.expect(pt.claimSpecificPiece(0) and pt.claimSpecificPiece(1));

    var wsm = try initSingleFileWebSeedManager(a);
    defer wsm.deinit();
    var tc = initFakeTorrentContext(&wsm, &pt);
    tc.session = &session;
    var hasher = FakeHasher{ .fails = true };
    defer hasher.pieces.deinit(a);
    var el = FakeEventLoop{ .allocator = a, .torrent_id = 7, .tc = &tc, .hasher = &hasher };
    const slot = &el.web_seed_slots[0];
    slot.* = .{ .state = .downloading, .torrent_id = 7, .piece_count = 2, .total_bytes = 14, .buf = try a.dupe(u8, "first...second") };
    submitPieces(&el, slot);

    try std.testing.expectEqual(1, hasher.pieces.items.len);
    const piece = hasher.pieces.items[0];
    defer a.free(piece.buf);
    try std.testing.expectEqual(1, piece.index);
    try std.testing.expectEqualStrings("second", piece.buf);
    try std.testing.expect(pt.claimSpecificPiece(0));
    try std.testing.expect(!pt.claimSpecificPiece(1));
}

test "web seed range response accepts exact 206 Content-Range" {
    const headers = "HTTP/1.1 206 Partial Content\r\n" ++
        "Content-Length: 16\r\n" ++
        "Content-Range: bytes 32-47/1024\r\n";
    try validateRangeResponse(.{
        .status = 206,
        .headers = headers,
        .target_bytes_written = 16,
    }, .{
        .range_start = 32,
        .range_end = 47,
    });
}

test "web seed range response rejects missing or mismatched Content-Range" {
    const missing = "HTTP/1.1 206 Partial Content\r\nContent-Length: 16\r\n";
    try std.testing.expectError(error.InvalidRangeResponse, validateRangeResponse(.{
        .status = 206,
        .headers = missing,
        .target_bytes_written = 16,
    }, .{
        .range_start = 32,
        .range_end = 47,
    }));

    const mismatch = "HTTP/1.1 206 Partial Content\r\n" ++
        "Content-Length: 16\r\n" ++
        "Content-Range: bytes 31-46/1024\r\n";
    try std.testing.expectError(error.InvalidRangeResponse, validateRangeResponse(.{
        .status = 206,
        .headers = mismatch,
        .target_bytes_written = 16,
    }, .{
        .range_start = 32,
        .range_end = 47,
    }));
}

test "web seed range response rejects short target body" {
    const headers = "HTTP/1.1 206 Partial Content\r\n" ++
        "Content-Length: 16\r\n" ++
        "Content-Range: bytes 32-47/1024\r\n";
    try std.testing.expectError(error.InvalidRangeResponse, validateRangeResponse(.{
        .status = 206,
        .headers = headers,
        .target_bytes_written = 15,
    }, .{
        .range_start = 32,
        .range_end = 47,
    }));
}

test "web seed range response rejects 200 OK for nonzero range" {
    const headers = "HTTP/1.1 200 OK\r\nContent-Length: 16\r\n";
    try std.testing.expectError(error.InvalidRangeResponse, validateRangeResponse(.{
        .status = 200,
        .headers = headers,
        .target_bytes_written = 16,
    }, .{
        .range_start = 32,
        .range_end = 47,
    }));
}

test "web seed transfers its single complete buffer to the hasher" {
    const a = std.testing.allocator;
    const torrent = "d4:infod6:lengthi8e4:name1:f12:piece lengthi8e6:pieces20:abcdefghijklmnopqrstee";
    var session = try @import("../torrent/session.zig").Session.load(a, torrent, "/unused");
    defer session.deinit(a);
    var none = try Bitfield.init(a, 1);
    defer none.deinit(a);
    var pt = try PieceTracker.init(a, 1, 8, 8, &none, 0);
    defer pt.deinit(a);
    try std.testing.expect(pt.claimSpecificPiece(0));
    var wsm = try initSingleFileWebSeedManager(a);
    defer wsm.deinit();
    var tc = initFakeTorrentContext(&wsm, &pt);
    tc.session = &session;
    var hasher: FakeHasher = .{};
    defer hasher.pieces.deinit(a);
    var el = FakeEventLoop{ .allocator = a, .torrent_id = 7, .tc = &tc, .hasher = &hasher };
    const slot = &el.web_seed_slots[0];
    const buf = try a.dupe(u8, "abcdefgh");
    el.download_budget.web_reserved = buf.len;
    slot.* = .{ .state = .downloading, .torrent_id = 7, .piece_count = 1, .total_bytes = 8, .buf = buf, .reserved_bytes = 8 };
    submitPieces(&el, slot);
    try std.testing.expectEqual(1, hasher.pieces.items.len);
    defer a.free(hasher.pieces.items[0].buf);
    try std.testing.expect(hasher.pieces.items[0].buf.ptr == buf.ptr);
    try std.testing.expectEqual(0, el.download_budget.web_reserved);
    try std.testing.expectEqual(8, el.download_budget.hashing);
}
