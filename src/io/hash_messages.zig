//! BEP 52: gives peers the hashes of a file's tree, and asks for those that a
//! v2 torrent came without. All this runs on the event loop.

const std = @import("std");
const posix = @import("posix_compat");
const hash_exchange = @import("../net/hash_exchange.zig");
const merkle = @import("../torrent/merkle.zig");
const missing_hashes = @import("../torrent/missing_hashes.zig");
const MissingHashes = missing_hashes.MissingHashes;
const MerkleCache = @import("../torrent/merkle_cache.zig").MerkleCache;
const Bitfield = @import("../bitfield.zig").Bitfield;
const PieceTracker = @import("../torrent/piece_tracker.zig").PieceTracker;
const Session = @import("../torrent/session.zig").Session;
const EventLoop = @import("event_loop.zig").EventLoop;
const EventLoopOf = @import("event_loop.zig").EventLoopOf;
const sim_io_mod = @import("sim_io.zig");
const SimIO = sim_io_mod.SimIO;
const io_interface = @import("io_interface.zig");
const types = @import("types.zig");
const TorrentContext = types.TorrentContext;
const TorrentId = types.TorrentId;
const policy = @import("peer_policy.zig");
const protocol = @import("protocol.zig");
const Waiter = @import("data_files.zig").Waiter;
const hasher_mod = @import("hasher.zig");
const disk_io = @import("disk_io.zig");
const disk_scheduler = @import("disk_scheduler.zig");

const log = @import("logging").scoped(.hash_messages);

const Request = hash_exchange.Request;

/// A peer that has not answered by then may be slow, but others may be faster.
const answer_timeout_seconds = 20;
/// How long a peer is left alone that did not give the hashes.
const pause_seconds = 60;
/// Of trees over the pieces of a file, for each torrent.
const max_cached_trees = 32;
/// Maximum concurrent async BEP 52 Merkle readers across the event loop.
pub const max_merkle_readers: usize = 16;
/// Maximum combined `chunk_buf` + `hashes` bytes held by active readers.
/// Enforced unconditionally, including when no readers are currently active.
pub const max_merkle_reader_bytes: usize = 32 * 1024 * 1024;

pub fn addTorrent(self: anytype, tc: *TorrentContext) !void {
    const session = tc.session orelse return;
    const missing = try MissingHashes.init(self.allocator, &session.layout) orelse return;
    tc.missing_hashes = self.allocator.create(MissingHashes) catch |err| {
        var unused = missing;
        unused.deinit();
        return err;
    };
    tc.missing_hashes.?.* = missing;
    if (tc.piece_tracker) |tracker| tracker.setCheckable(&tc.missing_hashes.?.known);
}

pub fn forgetTorrent(self: anytype, tc: *TorrentContext) void {
    cancelTorrentJobs(self, tc.id);
    if (tc.merkle_cache) |cache| {
        cache.deinit();
        self.allocator.destroy(cache);
        tc.merkle_cache = null;
    }
    if (tc.missing_hashes) |missing| {
        if (tc.piece_tracker) |tracker| tracker.setCheckable(null);
        missing.deinit();
        self.allocator.destroy(missing);
        tc.missing_hashes = null;
    }
}

pub fn tick(self: anytype) void {
    takeResults(self);
    const now = self.clock.now();
    if (now == self.hashes_asked_at) return;
    self.hashes_asked_at = now;
    // Backwards: a peer that cannot be asked is removed.
    var i = self.active_peer_slots.items.len;
    while (i > 0) {
        i -= 1;
        if (i < self.active_peer_slots.items.len) ask(self, self.active_peer_slots.items[i]);
    }
}

// ── Asking ───────────────────────────────────────────────

/// Asks a peer for hashes that are missing, if it can have some. It may be
/// asked while it chokes us.
pub fn ask(self: anytype, slot: u16) void {
    const peer = &self.peers[slot];
    const tc = self.getTorrentContext(peer.torrent_id) orelse return;
    const missing = tc.missing_hashes orelse return;
    if (!isConnected(self, slot)) return;
    const now = self.clock.now();
    if (missing.giveUp(slot, now - answer_timeout_seconds)) peer.ask_hashes_after = now + pause_seconds;
    if (self.draining or tc.upload_only or now < peer.ask_hashes_after) return;
    if (tc.piece_tracker) |tracker| if (tracker.isFullComplete()) return;
    const pieces = if (peer.availability) |*pieces| pieces else return;
    while (missing.countAsked(slot) < MissingHashes.max_asked_per_peer) {
        const range = (missing.takeFor(pieces, slot, now) catch return) orelse return;
        const request = missing.request(range);
        log.debug("requesting hashes", .{
            .slot = slot,
            .hashes = request.length,
            .start = request.index,
            .file_index = range.file_index,
        });
        protocol.submitMessage(self, slot, hash_exchange.msg_hash_request, &request.encode()) catch return self.removePeer(slot);
    }
}

pub fn handleHashes(self: anytype, slot: u16, payload: []const u8) void {
    const peer = &self.peers[slot];
    const answer = hash_exchange.Hashes.decode(payload) catch return self.removePeer(slot);
    const tc = self.getTorrentContext(peer.torrent_id) orelse return;
    const missing = tc.missing_hashes orelse return;
    // It may come too late.
    const range = missing.takeAnswered(slot, answer.request) orelse return;
    if (!std.mem.eql(u8, &answer.root(), &answer.request.pieces_root)) {
        log.debug("wrong hashes", .{ .slot = slot, .file_index = range.file_index });
        missing.putBack(range);
        return self.removePeer(slot);
    }
    missing.store(range, answer.hashes);
    // The next `tryAssignPieces` finds pieces for the peers that wait.
    if (tc.piece_tracker) |tracker| tracker.setCheckable(&missing.known);
    ask(self, slot);
}

pub fn handleReject(self: anytype, slot: u16, payload: []const u8) void {
    const peer = &self.peers[slot];
    const tc = self.getTorrentContext(peer.torrent_id) orelse return;
    const missing = tc.missing_hashes orelse return;
    const range = missing.takeAnswered(slot, .decode(payload[0..Request.size])) orelse return;
    log.debug("no hashes for file", .{ .slot = slot, .file_index = range.file_index });
    missing.putBack(range);
    peer.ask_hashes_after = self.clock.now() + pause_seconds;
}

// ── Answering ────────────────────────────────────────────

pub fn handleRequest(self: anytype, slot: u16, payload: []const u8) void {
    if (protocol.hasTooMuchUnsent(self, slot)) return self.removePeer(slot);
    giveAnswer(self, slot, .decode(payload[0..Request.size]));
}

/// Every request gets the hashes or a reject, at once or when the hasher has
/// read the file.
fn giveAnswer(self: anytype, slot: u16, request: Request) void {
    // An answer before this one may have removed the peer.
    if (!isConnected(self, slot)) return;
    const is_answered = tryAnswer(self, slot, request) catch |err| blk: {
        log.debug("no hashes", .{ .slot = slot, .reason = err });
        break :blk false;
    };
    if (!is_answered) reject(self, slot, request);
}

fn isConnected(self: anytype, slot: u16) bool {
    const state = self.peers[slot].state;
    return state == .active_recv_header or state == .active_recv_body;
}

fn reject(self: anytype, slot: u16, request: Request) void {
    if (!isConnected(self, slot)) return;
    protocol.submitMessage(self, slot, hash_exchange.msg_hash_reject, &request.encode()) catch self.removePeer(slot);
}

fn tryAnswer(self: anytype, slot: u16, request: Request) !bool {
    const tc = self.getTorrentContext(self.peers[slot].torrent_id) orelse return false;
    const session = tc.session orelse return false;
    const layout = &session.layout;
    const v2_files = layout.v2_files orelse return false;
    if (!missing_hashes.hasTree(layout)) return false;
    const file_index: u32 = for (v2_files, 0..) |file, i| {
        if (file.length > 0 and std.mem.eql(u8, &file.pieces_root, &request.pieces_root)) break @intCast(i);
    } else return false;
    const file = layout.files[file_index];
    const height = merkle.heightOf(file.length);
    // The numbers of blocks have 32 bits here, enough for 64 TiB.
    if (height > 32 or !request.isValid(height)) return false;

    if (tc.merkle_cache == null) {
        const cache = try self.allocator.create(MerkleCache);
        errdefer self.allocator.destroy(cache);
        cache.* = try .init(self.allocator, layout, v2_files, max_cached_trees);
        tc.merkle_cache = cache;
    }
    const cache = tc.merkle_cache.?;
    const complete = tc.complete_pieces orelse return false;
    const pieces = try pieceTree(tc, cache, file_index) orelse {
        if (!cache.isFileComplete(file_index, complete)) return false;
        try submitJob(self, tc, slot, request, .{ .file_index = file_index });
        return true;
    };
    const blocks_per_piece = merkle.leavesPerPiece(layout.piece_length, file.length);
    const piece_layer = std.math.log2_int(u32, blocks_per_piece);
    if (request.base_layer >= piece_layer) {
        try sendHashes(self, slot, request, .{ .pieces = pieces, .piece_layer = piece_layer });
        return true;
    }

    // The hashes below those of the pieces are on no list. A request for them
    // reads whole pieces, so it gets no more than BEP 52 speaks of.
    if (request.length > @max(hash_exchange.usual_length, blocks_per_piece)) return false;
    const first_piece = (request.index << @intCast(request.base_layer)) / blocks_per_piece;
    const piece_count = @max(1, (request.length << @intCast(request.base_layer)) / blocks_per_piece);
    for (0..piece_count) |i| {
        const piece = file.first_piece + first_piece + i;
        if (piece < file.end_piece_exclusive and !complete.has(@intCast(piece))) return false;
    }
    try submitJob(self, tc, slot, request, .{
        .file_index = file_index,
        .blocks = .{ .first = first_piece * blocks_per_piece, .count = piece_count * blocks_per_piece },
    });
    return true;
}

/// The tree over the pieces of a file. Null if it takes the whole file to
/// compute it.
fn pieceTree(tc: *TorrentContext, cache: *MerkleCache, file_index: u32) !?*const merkle.MerkleTree {
    if (cache.getTree(file_index)) |tree| return tree;
    const file = cache.v2_files[file_index];
    if (file.length <= cache.layout.piece_length) return try cache.buildAndCache(file_index, &.{file.pieces_root});
    if (file.piece_layer) |hashes| return try cache.buildAndCache(file_index, hashes);
    const missing = tc.missing_hashes orelse return null;
    return try cache.buildAndCache(file_index, missing.ofFile(file_index) orelse return null);
}

/// Event-loop-driven asynchronous BEP 52 Merkle reader.
///
/// Pins the file in `data_files` (when pooled), reads one chunk at a time
/// through the shared IO contract (`io_uring` / `epoll` / `kqueue` / `SimIO`),
/// hands each filled chunk to the CPU-only `Hasher`, and answers all waiting
/// peers once the file's piece or block hashes are complete.
pub fn MerkleReadJob(comptime EL: type) type {
    return struct {
        const Self = @This();

        el: *EL,
        id: u64,
        torrent_id: TorrentId,
        file_index: u32,
        blocks: ?hasher_mod.Hasher.BlockRange,
        /// A logical descriptor pool key (< -1) or a direct fd (>= 0).
        file_key: posix.fd_t,
        /// The active OS/SimIO fd once pinned (or `file_key` when >= 0).
        fd: posix.fd_t = -1,
        file_length: u64,
        piece_length: u32,
        leaf_count: u32,
        blocks_per_read: usize,

        chunk_buf: []u8,
        hashes: [][32]u8,

        completion: io_interface.Completion = .{},
        cancel_completion: io_interface.Completion = .{},
        pin_waiter: Waiter = undefined,

        pinned: bool = false,
        pin_pending: bool = false,
        read_in_flight: bool = false,
        cancel_in_flight: bool = false,
        hash_in_flight: bool = false,
        canceled: bool = false,
        failed: bool = false,
        notified: bool = false,
        lifecycle_depth: u32 = 0,

        next_chunk: usize = 0,
        chunk_hash_count: usize = 0,
        chunk_offset: u64 = 0,
        chunk_want: usize = 0,
        chunk_got: usize = 0,
        /// Logical scheduler admission held by this reader until finalize.
        sched_domain: disk_scheduler.DomainId = 0,
        sched_generation: u32 = 0,
        sched_spans: u32 = 0,
        sched_lane: disk_scheduler.Lane = .fast_read,
        /// Scalar physical-operation ticket around one in-flight chunk read.
        physical_sample: disk_scheduler.Sample = .{},

        fn enterLifecycle(self: *Self) void {
            self.lifecycle_depth += 1;
        }

        fn leaveLifecycle(self: *Self) void {
            std.debug.assert(self.lifecycle_depth > 0);
            self.lifecycle_depth -= 1;
            if (self.lifecycle_depth == 0) {
                self.maybeFinalize();
            }
        }

        fn memoryBytes(self: *const Self) usize {
            return self.chunk_buf.len + self.hashes.len * @sizeOf([32]u8);
        }

        fn maybeFinalize(self: *Self) void {
            if (self.lifecycle_depth != 0) return;
            if (!self.canceled and !self.failed and !self.notified) return;
            if (self.pin_pending or self.read_in_flight or self.cancel_in_flight or self.hash_in_flight) return;

            const el = self.el;
            for (el.merkle_readers.items, 0..) |candidate, i| {
                if (candidate == self) {
                    _ = el.merkle_readers.swapRemove(i);
                    break;
                }
            }
            el.merkle_jobs_running -= 1;
            el.merkle_reader_bytes -= self.memoryBytes();
            if (self.sched_spans != 0) {
                if (comptime @hasField(@TypeOf(el.*), "disk_scheduler")) {
                    el.disk_scheduler.releaseCharged(.{
                        .domain = self.sched_domain,
                        .generation = self.sched_generation,
                        .spans = self.sched_spans,
                    }, self.sched_lane);
                }
                self.sched_spans = 0;
            }
            if (self.pinned) {
                self.pinned = false;
                el.data_files.release(self.file_key);
            }
            el.allocator.free(self.chunk_buf);
            el.allocator.free(self.hashes);
            el.allocator.destroy(self);
        }

        fn start(self: *Self) void {
            self.enterLifecycle();
            defer self.leaveLifecycle();

            if (self.file_key >= 0) {
                self.fd = self.file_key;
                self.startNextChunk();
                return;
            }
            self.pin_pending = true;
            const acquired = self.el.data_files.pin(self.file_key, &self.pin_waiter, self, onPinReady) catch {
                self.pin_pending = false;
                self.failAndRetire();
                return;
            };
            if (acquired) |fd| {
                self.pin_pending = false;
                self.pinned = true;
                self.fd = fd;
                self.startNextChunk();
            }
        }

        fn onPinReady(userdata: *anyopaque, result: anyerror!posix.fd_t) void {
            const self: *Self = @ptrCast(@alignCast(userdata));
            self.enterLifecycle();
            defer self.leaveLifecycle();

            std.debug.assert(self.pin_pending);
            self.pin_pending = false;

            const fd = result catch {
                self.failAndRetire();
                return;
            };
            self.pinned = true;
            self.fd = fd;

            const el = self.el;
            if (self.canceled or el.draining or el.getTorrentContext(self.torrent_id) == null) {
                self.canceled = true;
                self.notifyFailureIfNeeded();
                return;
            }
            self.startNextChunk();
        }

        fn startNextChunk(self: *Self) void {
            if (self.blocks) |range| {
                if (self.next_chunk >= range.count) {
                    self.completeSuccess();
                    return;
                }
                const count = @min(self.blocks_per_read, range.count - self.next_chunk);
                const offset = (@as(u64, range.first) + @as(u64, self.next_chunk)) * merkle.block_size;
                const max_bytes: u64 = @as(u64, count) * merkle.block_size;
                const want: usize = @intCast(@min(max_bytes, self.file_length -| offset));
                if (want == 0) {
                    // Remaining blocks lie past EOF; `self.hashes` is already zero-padded.
                    self.completeSuccess();
                    return;
                }
                self.chunk_hash_count = count;
                self.chunk_offset = offset;
                self.chunk_want = want;
                self.chunk_got = 0;
                self.submitRead();
                return;
            }

            if (self.next_chunk >= self.hashes.len) {
                self.completeSuccess();
                return;
            }
            const offset = @as(u64, self.next_chunk) * @as(u64, self.piece_length);
            const want: usize = @intCast(@min(@as(u64, self.piece_length), self.file_length -| offset));
            if (want == 0) {
                self.completeSuccess();
                return;
            }
            self.chunk_hash_count = 1;
            self.chunk_offset = offset;
            self.chunk_want = want;
            self.chunk_got = 0;
            self.submitRead();
        }

        fn submitRead(self: *Self) void {
            std.debug.assert(!self.read_in_flight and !self.cancel_in_flight and !self.hash_in_flight and !self.pin_pending);
            std.debug.assert(self.chunk_got < self.chunk_want);
            self.completion = .{};
            self.read_in_flight = true;
            self.physical_sample = .{};
            if (comptime @hasField(@TypeOf(self.el.*), "disk_scheduler")) {
                const now_us = loopNowUs(self.el);
                self.physical_sample = self.el.disk_scheduler.onPhysicalStartTracked(
                    self.sched_domain,
                    self.sched_lane,
                    now_us,
                    self.torrent_id,
                    self.file_index,
                    true,
                );
            }
            self.el.data_files.submit(
                &self.el.io,
                .{ .read = .{
                    .fd = self.fd,
                    .buf = self.chunk_buf[self.chunk_got..self.chunk_want],
                    .offset = self.chunk_offset + self.chunk_got,
                } },
                &self.completion,
                self,
                onReadComplete,
            ) catch {
                if (comptime @hasField(@TypeOf(self.el.*), "disk_scheduler")) {
                    self.el.disk_scheduler.onPhysicalRollback(self.physical_sample);
                }
                self.physical_sample = .{};
                self.read_in_flight = false;
                self.failAndRetire();
            };
        }

        fn onReadComplete(
            userdata: ?*anyopaque,
            _: *io_interface.Completion,
            result: io_interface.Result,
        ) io_interface.CallbackAction {
            const self: *Self = @ptrCast(@alignCast(userdata.?));
            self.enterLifecycle();
            defer self.leaveLifecycle();

            self.read_in_flight = false;
            const el = self.el;
            const canceled = self.canceled or el.draining or el.getTorrentContext(self.torrent_id) == null;
            if (comptime @hasField(@TypeOf(el.*), "disk_scheduler")) {
                const sample = self.physical_sample;
                self.physical_sample = .{};
                var success = switch (result) {
                    .read => |r| if (r) |n| n > 0 else |_| false,
                    else => false,
                };
                if (canceled) success = false;
                const now_us = if (comptime @hasField(@TypeOf(el.*), "clock")) loopNowUs(el) else sample.started_us;
                el.disk_scheduler.onPhysicalComplete(sample, now_us, success);
            }

            if (canceled) {
                self.canceled = true;
                self.notifyFailureIfNeeded();
                return .disarm;
            }

            const n = result.read catch {
                self.failAndRetire();
                return .disarm;
            };
            if (n == 0) {
                self.failAndRetire();
                return .disarm;
            }
            std.debug.assert(n <= self.chunk_want - self.chunk_got);
            self.chunk_got += n;
            if (self.chunk_got < self.chunk_want) {
                self.submitRead();
                return .disarm;
            }

            const hasher = el.hasher orelse {
                self.failAndRetire();
                return .disarm;
            };
            self.hash_in_flight = true;
            hasher.submitMerkleChunk(.{
                .job_id = self.id,
                .buf = self.chunk_buf[0..self.chunk_want],
                .out = self.hashes[self.next_chunk..][0..self.chunk_hash_count],
                .kind = if (self.blocks != null) .blocks else .{ .piece = self.leaf_count },
            }) catch {
                self.hash_in_flight = false;
                self.failAndRetire();
                return .disarm;
            };
            return .disarm;
        }

        fn onCancelComplete(
            userdata: ?*anyopaque,
            _: *io_interface.Completion,
            _: io_interface.Result,
        ) io_interface.CallbackAction {
            const self: *Self = @ptrCast(@alignCast(userdata.?));
            self.enterLifecycle();
            defer self.leaveLifecycle();

            self.cancel_in_flight = false;
            return .disarm;
        }

        fn onHashComplete(self: *Self) void {
            self.enterLifecycle();
            defer self.leaveLifecycle();

            std.debug.assert(self.hash_in_flight);
            self.hash_in_flight = false;
            const el = self.el;

            if (self.canceled or el.draining or el.getTorrentContext(self.torrent_id) == null) {
                self.canceled = true;
                self.notifyFailureIfNeeded();
                return;
            }

            self.next_chunk += self.chunk_hash_count;
            self.startNextChunk();
        }

        fn completeSuccess(self: *Self) void {
            const el = self.el;
            self.notified = true;
            const tc = el.getTorrentContext(self.torrent_id) orelse return;
            const cache = tc.merkle_cache orelse return;
            const job: MerkleCache.Job = .{ .file_index = self.file_index, .blocks = self.blocks };
            const requests = cache.finishJob(job) catch {
                // OOM allocating the request snapshot: clear the job in-place
                // so future matching requests never coalesce onto a dead reader.
                cache.dropJob(job);
                if (self.blocks == null) _ = cache.buildAndCache(self.file_index, self.hashes) catch {};
                return;
            };
            defer el.allocator.free(requests);
            if (el.draining) return;

            if (self.blocks) |range| {
                answerWithBlocks(el, tc, self.file_index, range.first, self.hashes, requests) catch {
                    for (requests) |pending| reject(el, pending.slot, pending.request);
                };
            } else if (cache.buildAndCache(self.file_index, self.hashes)) |_| {
                for (requests) |pending| giveAnswer(el, pending.slot, pending.request);
            } else |_| {
                for (requests) |pending| reject(el, pending.slot, pending.request);
            }
        }

        fn failAndRetire(self: *Self) void {
            self.failed = true;
            self.notifyFailureIfNeeded();
        }

        fn notifyFailureIfNeeded(self: *Self) void {
            if (self.notified) return;
            self.notified = true;
            _ = rejectCacheJob(self.el, self.torrent_id, .{ .file_index = self.file_index, .blocks = self.blocks });
        }

        fn cancel(self: *Self) void {
            self.enterLifecycle();
            defer self.leaveLifecycle();

            self.canceled = true;
            self.notified = true;
            self.cancelRead();
        }

        fn cancelRead(self: *Self) void {
            if (!self.read_in_flight or self.cancel_in_flight) return;
            if (self.completion.op == .none) return;
            self.cancel_completion = .{};
            self.cancel_in_flight = true;
            self.el.io.cancel(
                .{ .target = &self.completion },
                &self.cancel_completion,
                self,
                onCancelComplete,
            ) catch {
                self.cancel_in_flight = false;
            };
        }
    };
}

const ReaderSizing = struct {
    buf_len: usize,
    hash_count: usize,
    total_bytes: usize,
};

fn readerSizing(file_length: u64, piece_length: u32, job: MerkleCache.Job) !ReaderSizing {
    const buf_len: usize = @max(piece_length, merkle.block_size);
    const hash_count: usize = if (job.blocks) |range|
        range.count
    else
        std.math.cast(usize, try std.math.divCeil(u64, file_length, piece_length)) orelse return error.OutOfMemory;
    const hashes_bytes = std.math.mul(usize, hash_count, @sizeOf([32]u8)) catch return error.OutOfMemory;
    const total_bytes = std.math.add(usize, buf_len, hashes_bytes) catch return error.OutOfMemory;
    return .{ .buf_len = buf_len, .hash_count = hash_count, .total_bytes = total_bytes };
}

fn submitJob(self: anytype, tc: *TorrentContext, slot: u16, request: Request, job: MerkleCache.Job) !void {
    if (self.hasher == null) return error.NoHasher;
    if (self.draining) return error.Canceled;
    const cache = tc.merkle_cache.?;
    const layout = &tc.session.?.layout;
    if (job.file_index >= tc.shared_fds.len) return error.NoFile;
    const file = tc.shared_fds[job.file_index];
    if (file == -1) return error.NoFile;

    const file_length = layout.files[job.file_index].length;
    const piece_length = layout.piece_length;
    const sizing = try readerSizing(file_length, piece_length, job);

    const new_reader = !cache.hasPendingJob(job);
    var admitted_domain: disk_scheduler.DomainId = 0;
    var admitted_generation: u32 = 0;
    var admitted_lane: disk_scheduler.Lane = .fast_read;
    // Coalescing onto an already-running reader allocates zero new reader bytes
    // and bypasses admission. New readers are bounded by both count, combined
    // buffer/hash memory, and per-domain foreground-read admission.
    if (new_reader) {
        if (self.merkle_readers.items.len >= max_merkle_readers or
            self.merkle_reader_bytes +| sizing.total_bytes > self.merkle_reader_bytes_limit)
        {
            return error.TooManyMerkleReaders;
        }
        if (comptime @hasField(@TypeOf(self.*), "disk_scheduler")) {
            const now_ms = loopNowMs(self);
            const domain = self.disk_scheduler.resolve(disk_io.deviceForFile(self, tc, job.file_index), now_ms);
            const lane = self.disk_scheduler.classifyRead(domain, tc.id, job.file_index, now_ms);
            if (!self.disk_scheduler.tryAdmit(domain, lane, 1, now_ms)) return error.DiskReadDeferred;
            if (domain != 0) {
                admitted_domain = domain;
                admitted_generation = self.disk_scheduler.domains[domain].generation;
                admitted_lane = lane;
            }
        }
    }
    errdefer if (admitted_domain != 0) {
        if (comptime @hasField(@TypeOf(self.*), "disk_scheduler")) {
            self.disk_scheduler.releaseCharged(.{
                .domain = admitted_domain,
                .generation = admitted_generation,
                .spans = 1,
            }, admitted_lane);
        }
    };

    const added = try cache.addPendingRequest(slot, request, job);
    if (!added) {
        if (admitted_domain != 0) {
            if (comptime @hasField(@TypeOf(self.*), "disk_scheduler")) {
                self.disk_scheduler.releaseCharged(.{
                    .domain = admitted_domain,
                    .generation = admitted_generation,
                    .spans = 1,
                }, admitted_lane);
            }
            admitted_domain = 0;
        }
        return;
    }

    const reader = createReader(
        self,
        tc.id,
        file,
        file_length,
        piece_length,
        job,
        sizing,
        .{ .domain = admitted_domain, .generation = admitted_generation, .lane = admitted_lane },
    ) catch |err| {
        if (!rejectCacheJob(self, tc.id, job)) return err;
        // `rejectCacheJob` already sent msg_hash_reject to waiting peers.
        // Release our admission and return normally so giveAnswer does not
        // emit a second duplicate reject.
        if (admitted_domain != 0) {
            if (comptime @hasField(@TypeOf(self.*), "disk_scheduler")) {
                self.disk_scheduler.releaseCharged(.{
                    .domain = admitted_domain,
                    .generation = admitted_generation,
                    .spans = 1,
                }, admitted_lane);
            }
            admitted_domain = 0;
        }
        return;
    };
    admitted_domain = 0;
    reader.start();
}

fn loopNowMs(el: anytype) i64 {
    if (comptime @hasField(@TypeOf(el.*), "clock")) {
        if (comptime @hasDecl(@TypeOf(el.clock), "monotonicMs")) return el.clock.monotonicMs();
    }
    return 0;
}

fn loopNowUs(el: anytype) u64 {
    if (comptime @hasField(@TypeOf(el.*), "clock")) {
        if (comptime @hasDecl(@TypeOf(el.clock), "monotonicUs")) return el.clock.monotonicUs();
    }
    return 0;
}

const ReaderAdmission = struct {
    domain: disk_scheduler.DomainId = 0,
    generation: u32 = 0,
    lane: disk_scheduler.Lane = .fast_read,
};

fn createReader(
    self: anytype,
    torrent_id: TorrentId,
    file_key: posix.fd_t,
    file_length: u64,
    piece_length: u32,
    job: MerkleCache.Job,
    sizing: ReaderSizing,
    admission: ReaderAdmission,
) !*MerkleReadJob(@TypeOf(self.*)) {
    const Reader = MerkleReadJob(@TypeOf(self.*));

    try self.merkle_readers.ensureUnusedCapacity(self.allocator, 1);

    const chunk_buf = try self.allocator.alloc(u8, sizing.buf_len);
    errdefer self.allocator.free(chunk_buf);

    const hashes = try self.allocator.alloc([32]u8, sizing.hash_count);
    errdefer self.allocator.free(hashes);
    if (job.blocks != null) @memset(hashes, merkle.zero_hash);

    const reader = try self.allocator.create(Reader);
    const job_id = self.next_merkle_job_id;
    self.next_merkle_job_id +%= 1;
    if (self.next_merkle_job_id == 0) self.next_merkle_job_id = 1;

    reader.* = .{
        .el = self,
        .id = job_id,
        .torrent_id = torrent_id,
        .file_index = job.file_index,
        .blocks = job.blocks,
        .file_key = file_key,
        .file_length = file_length,
        .piece_length = piece_length,
        .leaf_count = merkle.leavesPerPiece(piece_length, file_length),
        .blocks_per_read = sizing.buf_len / merkle.block_size,
        .chunk_buf = chunk_buf,
        .hashes = hashes,
        .sched_domain = admission.domain,
        .sched_generation = admission.generation,
        .sched_spans = if (admission.domain != 0) 1 else 0,
        .sched_lane = admission.lane,
    };

    self.merkle_readers.appendAssumeCapacity(reader);
    self.merkle_jobs_running += 1;
    self.merkle_reader_bytes += reader.memoryBytes();
    return reader;
}

fn findReader(self: anytype, job_id: u64) ?*MerkleReadJob(@TypeOf(self.*)) {
    for (self.merkle_readers.items) |reader| {
        if (reader.id == job_id) return reader;
    }
    return null;
}

/// Removes `job` from `MerkleCache` and sends `msg_hash_reject` to waiting peers.
/// Returns `false` if `finishJob` hit OOM and fell back to allocation-free `dropJob`.
fn rejectCacheJob(self: anytype, torrent_id: TorrentId, job: MerkleCache.Job) bool {
    const tc = self.getTorrentContext(torrent_id) orelse return true;
    const cache = tc.merkle_cache orelse return true;
    const requests = cache.finishJob(job) catch {
        cache.dropJob(job);
        return false;
    };
    defer self.allocator.free(requests);
    if (self.draining) return true;
    for (requests) |pending| reject(self, pending.slot, pending.request);
    return true;
}

fn cancelTorrentJobs(self: anytype, torrent_id: TorrentId) void {
    var i: usize = 0;
    while (i < self.merkle_readers.items.len) {
        const reader = self.merkle_readers.items[i];
        if (reader.torrent_id == torrent_id) reader.cancel();
        if (i < self.merkle_readers.items.len and self.merkle_readers.items[i] == reader) i += 1;
    }
}

/// Cancel all active Merkle readers so no new chunks are submitted during shutdown.
/// In-flight IO reads stay alive until their CQEs complete in Phase 2 drain.
pub fn cancelAll(self: anytype) void {
    var i: usize = 0;
    while (i < self.merkle_readers.items.len) {
        const reader = self.merkle_readers.items[i];
        reader.cancel();
        if (i < self.merkle_readers.items.len and self.merkle_readers.items[i] == reader) i += 1;
    }
}

/// Discard any work that the event loop stopped waiting for during shutdown.
/// The hasher joins its workers before returning chunk ownership; readers that
/// still have an in-flight IO read or cancel stay alive until Phase 2 drains CQEs.
pub fn abandonJobs(self: anytype) void {
    cancelAll(self);
    const hasher = self.hasher orelse return;
    const Loop = @TypeOf(self.*);
    const Abandon = struct {
        fn onChunk(el: *Loop, job_id: u64) void {
            const reader = findReader(el, job_id) orelse return;
            reader.enterLifecycle();
            defer reader.leaveLifecycle();
            reader.hash_in_flight = false;
            reader.canceled = true;
            reader.notified = true;
        }
    };
    hasher.abandonMerkleJobs(self, Abandon.onChunk);
}

fn sendHashes(self: anytype, slot: u16, request: Request, tree: hash_exchange.FileTree) !void {
    const payload = try hash_exchange.encodeHashes(self.allocator, request, tree);
    defer self.allocator.free(payload);
    try protocol.submitMessage(self, slot, hash_exchange.msg_hashes, payload);
}

/// Advances Merkle readers whose CPU-only chunk hash finished.
pub fn takeResults(self: anytype) void {
    const hasher = self.hasher orelse return;
    while (hasher.popMerkleResult()) |result| {
        const reader = findReader(self, result.job_id) orelse continue;
        reader.onHashComplete();
    }
}

fn answerWithBlocks(
    self: anytype,
    tc: *TorrentContext,
    file_index: u32,
    first_block: u32,
    hashes: []const [32]u8,
    requests: []const MerkleCache.PendingRequest,
) !void {
    const layout = &tc.session.?.layout;
    var blocks = try merkle.MerkleTree.fromPieceHashes(self.allocator, hashes);
    defer blocks.deinit();
    const pieces = try pieceTree(tc, tc.merkle_cache.?, file_index) orelse return error.NoTree;
    const piece_layer = std.math.log2_int(u32, merkle.leavesPerPiece(layout.piece_length, layout.files[file_index].length));
    const from_disk = blocks.layers[piece_layer];
    const expected = pieces.layers[0][first_block >> @intCast(piece_layer) ..][0..from_disk.len];
    if (!std.mem.eql(u8, std.mem.sliceAsBytes(from_disk), std.mem.sliceAsBytes(expected))) return error.FileChanged;
    const tree: hash_exchange.FileTree = .{ .pieces = pieces, .piece_layer = piece_layer, .blocks = &blocks, .first_block = first_block };
    for (requests) |pending| {
        if (!isConnected(self, pending.slot)) continue;
        sendHashes(self, pending.slot, pending.request, tree) catch reject(self, pending.slot, pending.request);
    }
}

// ── Tests ────────────────────────────────────────────────

const testing = std.testing;

fn fromHex(comptime hex: []const u8) [hex.len / 2]u8 {
    @setEvalBranchQuota(100_000);
    var bytes: [hex.len / 2]u8 = undefined;
    _ = std.fmt.hexToBytes(&bytes, hex) catch unreachable;
    return bytes;
}

// The tree of a file of 5 pieces of 32 KiB, and messages about it. They come
// from a program that knows only the text of BEP 52, not from varuna. The byte
// `i` of the file is `i % 251`.
const file_size = 4 * 32768 + 20000;
const file_size_text = "151072";
const root = fromHex(
    "1cb0f8e8dd90f3dcffd5d87879d4021ac7d03bdf446c84e0e5fe074c8bb62ded",
);
const layer = fromHex(
    "d9e13d0b676ad681164ef0b7b5910d1328ea83a047cad57e619d76bbe3a08525e28097eaaa55956702cf8195d1a551dbabb63e3d679b294cf33d506a6b5ef479" ++
        "c652249676984ba0be8db1d26efa9e0c67cd14299b02eaab326419a0f91a1aecac13964b51d3110275d8500b340b92fd2ac4bab61bd18eef21651b1e26ec4a78" ++
        "63e5db4c752b68f813772b7a2803ca2113e6275032304636e433870dba122068",
);
/// The pieces 4 and 5, with both uncles.
const hashes_4_5 = fromHex(
    "1cb0f8e8dd90f3dcffd5d87879d4021ac7d03bdf446c84e0e5fe074c8bb62ded0000000100000004000000020000000263e5db4c752b68f813772b7a2803ca21" ++
        "13e6275032304636e433870dba122068f5a5fd42d16a20302798ef6ed309979b43003d2320d9f0e8ea9831a92759fb4bdb56114e00fdd4c1f85c892bf35ac9a8" ++
        "9289aaecb1ebd0a96cde606a748b5d7109fcc645f49bdda7719fde41331e0a48e3c6cef3c7e8d812e16dd60c39c7cc99",
);
/// The pieces 0 to 3. The first of the two proof layers follows from them.
const hashes_0_3 = fromHex(
    "1cb0f8e8dd90f3dcffd5d87879d4021ac7d03bdf446c84e0e5fe074c8bb62ded00000001000000000000000400000002d9e13d0b676ad681164ef0b7b5910d13" ++
        "28ea83a047cad57e619d76bbe3a08525e28097eaaa55956702cf8195d1a551dbabb63e3d679b294cf33d506a6b5ef479c652249676984ba0be8db1d26efa9e0c" ++
        "67cd14299b02eaab326419a0f91a1aecac13964b51d3110275d8500b340b92fd2ac4bab61bd18eef21651b1e26ec4a781515f5c25154c6dc8fee73400b3cb2c7" ++
        "10cd60f7884904acdc4ddb11b07ac88c",
);
/// The whole layer of the pieces, with the padding.
const hashes_all = fromHex(
    "1cb0f8e8dd90f3dcffd5d87879d4021ac7d03bdf446c84e0e5fe074c8bb62ded00000001000000000000000800000002d9e13d0b676ad681164ef0b7b5910d13" ++
        "28ea83a047cad57e619d76bbe3a08525e28097eaaa55956702cf8195d1a551dbabb63e3d679b294cf33d506a6b5ef479c652249676984ba0be8db1d26efa9e0c" ++
        "67cd14299b02eaab326419a0f91a1aecac13964b51d3110275d8500b340b92fd2ac4bab61bd18eef21651b1e26ec4a7863e5db4c752b68f813772b7a2803ca21" ++
        "13e6275032304636e433870dba122068f5a5fd42d16a20302798ef6ed309979b43003d2320d9f0e8ea9831a92759fb4bf5a5fd42d16a20302798ef6ed309979b" ++
        "43003d2320d9f0e8ea9831a92759fb4bf5a5fd42d16a20302798ef6ed309979b43003d2320d9f0e8ea9831a92759fb4b",
);
/// The blocks 8 and 9, which are the piece 4.
const hashes_blocks = fromHex(
    "1cb0f8e8dd90f3dcffd5d87879d4021ac7d03bdf446c84e0e5fe074c8bb62ded00000000000000080000000200000003bf8a65753fbddfbc0bbd58f933e4db81" ++
        "61236fc1e82c7e2cfe03f179a0a02a8c176eb81c930965a9873f233a8c308486498514466813366213ac4b6b83148ff4f5a5fd42d16a20302798ef6ed309979b" ++
        "43003d2320d9f0e8ea9831a92759fb4bdb56114e00fdd4c1f85c892bf35ac9a89289aaecb1ebd0a96cde606a748b5d7109fcc645f49bdda7719fde41331e0a48" ++
        "e3c6cef3c7e8d812e16dd60c39c7cc99",
);

const start_of_torrent = "d4:infod9:file treed1:ad0:d6:lengthi" ++ file_size_text ++ "e11:pieces root32:" ++ root ++
    "eee12:meta versioni2e4:name1:a12:piece lengthi32768ee";
const torrent_without_layer = start_of_torrent ++ "e";
const torrent_with_layer = start_of_torrent ++ "12:piece layersd32:" ++ root ++ "160:" ++ layer ++ "ee";

/// A torrent in an event loop, with peers that have all of it.
const Fixture = struct {
    el: *EventLoop,
    session: *Session,
    tracker: *PieceTracker,
    complete: *Bitfield,
    dir: std.testing.TmpDir,
    fds: [1]posix.fd_t,

    fn init(self: *Fixture, torrent: []const u8, has: enum { nothing, everything }) !void {
        const allocator = testing.allocator;
        self.session = try allocator.create(Session);
        self.session.* = try Session.loadForDownload(allocator, torrent, "/srv/torrents");
        const count = self.session.pieceCount();
        self.complete = try allocator.create(Bitfield);
        self.complete.* = try .init(allocator, count);
        if (has == .everything) for (0..count) |i| try self.complete.set(@intCast(i));
        self.tracker = try allocator.create(PieceTracker);
        self.tracker.* = try .init(allocator, count, 32768, file_size, self.complete, self.complete.count);

        self.dir = testing.tmpDir(.{});
        const file = try self.dir.dir.createFile(testing.io, "a", .{ .read = true });
        self.fds = .{file.handle};
        var bytes: [file_size]u8 = undefined;
        for (&bytes, 0..) |*byte, i| byte.* = @intCast(i % 251);
        try file.writeStreamingAll(testing.io, &bytes);

        self.el = try allocator.create(EventLoop);
        self.el.* = try .initBare(allocator, 1);
        self.el.hasher.?.setWaker(self.el.io.waker());
        _ = try self.el.addTorrent(self.session, self.tracker, &self.fds, @splat(0));
        self.el.getTorrentContext(0).?.complete_pieces = self.complete;
        for (0..2) |slot| try self.addPeer(@intCast(slot));
    }

    fn deinit(self: *Fixture) void {
        const allocator = testing.allocator;
        self.el.removeTorrent(0);
        self.el.deinit();
        allocator.destroy(self.el);
        self.tracker.deinit(allocator);
        allocator.destroy(self.tracker);
        self.complete.deinit(allocator);
        allocator.destroy(self.complete);
        self.session.deinit(allocator);
        allocator.destroy(self.session);
        posix.close(self.fds[0]);
        self.dir.cleanup();
    }

    fn addPeer(self: *Fixture, slot: u16) !void {
        const peer = &self.el.peers[slot];
        peer.* = .{
            .state = .active_recv_header,
            .mode = .outbound,
            .torrent_id = 0,
            .peer_choking = false,
            // Dummy peer with no socket: keep framed messages in `pending_sends`
            // without submitting `send(fd = -1)` to the ring while ticking reads.
            .send_stalled = true,
        };
        try self.el.getTorrentContext(0).?.peer_slots.append(testing.allocator, slot);
        self.el.markActivePeer(slot);
    }

    fn receive(self: *Fixture, slot: u16, id: u8, payload: []const u8) !void {
        const body = try std.mem.concat(testing.allocator, u8, &.{ &.{id}, payload });
        defer testing.allocator.free(body);
        self.el.peers[slot].body_buf = body;
        protocol.processMessage(self.el, slot);
        self.el.peers[slot].body_buf = null;
    }

    fn isConnected(self: *Fixture, slot: u16) bool {
        return self.el.peers[slot].state == .active_recv_header;
    }

    /// The messages to a peer with an id from 21 to 23, one after the other.
    fn sent(self: *Fixture, slot: u16) []const []const u8 {
        const messages = struct {
            var list: [16][]const u8 = undefined;
        };
        var count: usize = 0;
        for (self.el.pending_sends.items) |send| {
            if (send.slot != slot or send.abandoned) continue;
            const frame = send.storage.owned.buf;
            if (frame.len < 5 or frame[4] < 21 or frame[4] > 23) continue;
            std.debug.assert(std.mem.readInt(u32, frame[0..4], .big) == frame.len - 4);
            messages.list[count] = frame[4..];
            count += 1;
        }
        return messages.list[0..count];
    }

    /// Drives async IO and the hasher until `count` messages are queued.
    fn waitForSent(self: *Fixture, slot: u16, count: usize) ![]const []const u8 {
        for (0..2000) |_| {
            try self.el.io.tick(0);
            takeResults(self.el);
            if (self.sent(slot).len >= count) return self.sent(slot);
            try self.el.submitTimeout(std.time.ns_per_ms);
            try self.el.io.tick(1);
        }
        return error.NoAnswer;
    }
};

test "a hash request is answered with the hashes and their uncles" {
    for ([_][]const u8{ torrent_with_layer, torrent_without_layer }) |torrent| {
        var fixture: Fixture = undefined;
        try fixture.init(torrent, .everything);
        defer fixture.deinit();
        for ([_][]const u8{ &hashes_4_5, &hashes_0_3, &hashes_all, &hashes_blocks }, 1..) |answer, count| {
            try fixture.receive(0, 21, answer[0..48]);
            const message = (try fixture.waitForSent(0, count))[count - 1];
            try testing.expectEqual(22, message[0]);
            try testing.expectEqualSlices(u8, answer, message[1..]);
        }
    }
}

test "a pooled Merkle job keeps its descriptor until the result is taken after torrent removal" {
    if (comptime @import("builtin").os.tag != .linux) return error.SkipZigTest;
    const linux = std.os.linux;
    const allocator = testing.allocator;
    var fixture: Fixture = undefined;
    try fixture.init(torrent_with_layer, .everything);
    defer fixture.deinit();

    // Inline hashing lets the test choose exactly when to take the result.
    const real_hasher = fixture.el.hasher.?;
    const inline_hasher = try hasher_mod.Hasher.simInit(allocator, 1);
    real_hasher.deinit();
    allocator.destroy(real_hasher);
    fixture.el.hasher = inline_hasher;

    const path = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}/a", .{&fixture.dir.sub_path});
    defer allocator.free(path);
    var info: linux.Statx = undefined;
    const rc = linux.statx(fixture.fds[0], "", linux.AT.EMPTY_PATH, linux.STATX.BASIC_STATS, &info);
    try testing.expectEqual(.SUCCESS, linux.errno(rc));
    fixture.el.data_files = .init(allocator, &fixture.el.io, 1);
    const keys = [_]posix.fd_t{try fixture.el.data_files.add(path, .{
        .device = @as(u64, info.dev_major) << 32 | info.dev_minor,
        .inode = info.ino,
    })};
    var retired = false;
    defer if (!retired) fixture.el.data_files.retire(&keys);
    fixture.el.getTorrentContext(0).?.shared_fds = &keys;

    try fixture.receive(0, 21, hashes_blocks[0..48]);
    try testing.expectEqual(1, fixture.el.merkle_jobs_running);
    // Drive the pool open/statx and the async io_uring read until the chunk
    // has been handed to the inline hasher (sitting in `merkle_results`).
    while (fixture.el.data_files.changes > 0 or !fixture.el.hasher.?.hasPendingWork()) try fixture.el.io.tick(1);
    fixture.el.removeTorrent(0);
    fixture.el.data_files.retire(&keys);
    retired = true;
    try testing.expectEqual(1, fixture.el.data_files.count);
    try testing.expectEqual(0, fixture.el.data_files.changes);

    takeResults(fixture.el);
    try testing.expectEqual(0, fixture.el.merkle_jobs_running);
    while (fixture.el.data_files.changes > 0) try fixture.el.io.tick(1);
    try testing.expectEqual(0, fixture.el.data_files.count);
}

test "the hashes of the pieces are asked for if the torrent does not have them" {
    var fixture: Fixture = undefined;
    try fixture.init(torrent_without_layer, .nothing);
    defer fixture.deinit();
    try testing.expectEqual(null, policy.expectedHash(fixture.el.getTorrentContext(0).?, 4));
    try fixture.receive(0, 5, &.{0xf8});
    const messages = fixture.sent(0);
    try testing.expectEqual(1, messages.len);
    try testing.expectEqual(21, messages[0][0]);
    try testing.expectEqualSlices(u8, hashes_all[0..48], messages[0][1..]);

    try fixture.receive(0, 22, &hashes_all);
    try testing.expect(fixture.isConnected(0));
    for (0..5) |piece| {
        _, const options = policy.expectedHash(fixture.el.getTorrentContext(0).?, @intCast(piece)).?;
        try testing.expectEqualSlices(u8, layer[piece * 32 ..][0..32], &options.expected_hash_v2);
    }
}

test "what cannot be answered is rejected with the same words" {
    var fixture: Fixture = undefined;
    try fixture.init(torrent_with_layer, .everything);
    defer fixture.deinit();
    fixture.complete.clear(4);
    const good: Request = .decode(hashes_4_5[0..48]);
    const cases = [_]Request{
        .{ .pieces_root = @splat(9), .base_layer = 1, .index = 4, .length = 2, .proof_layers = 2 },
        // There are 8 pieces with the padding, and 16 blocks.
        .{ .pieces_root = root, .base_layer = 1, .index = 8, .length = 2, .proof_layers = 2 },
        .{ .pieces_root = root, .base_layer = 1, .index = 0, .length = 16, .proof_layers = 0 },
        .{ .pieces_root = root, .base_layer = 1, .index = 4, .length = 2, .proof_layers = 3 },
        .{ .pieces_root = root, .base_layer = 4, .index = 0, .length = 2, .proof_layers = 0 },
        .{ .pieces_root = root, .base_layer = 1, .index = 1, .length = 2, .proof_layers = 2 },
        .{ .pieces_root = root, .base_layer = 1, .index = 0, .length = 0, .proof_layers = 2 },
        // The blocks of the piece 4, which is not there.
        .decode(hashes_blocks[0..48]),
    };
    for (cases, 1..) |request, count| {
        try fixture.receive(0, 21, &request.encode());
        const messages = fixture.sent(0);
        try testing.expectEqual(count, messages.len);
        try testing.expectEqual(23, messages[count - 1][0]);
        try testing.expectEqualSlices(u8, &request.encode(), messages[count - 1][1..]);
    }
    try testing.expect(fixture.isConnected(0));
    // The hashes of the pieces do not need the pieces.
    try fixture.receive(1, 21, &good.encode());
    try testing.expectEqualSlices(u8, &hashes_4_5, fixture.sent(1)[0][1..]);
}

test "blocks that changed on the disk are not given as the right ones" {
    var fixture: Fixture = undefined;
    try fixture.init(torrent_with_layer, .everything);
    defer fixture.deinit();
    _ = try posix.pwrite(fixture.fds[0], "x", 4 * 32768);
    try fixture.receive(0, 21, hashes_blocks[0..48]);
    try testing.expectEqual(23, (try fixture.waitForSent(0, 1))[0][0]);
}

test "hash messages of a wrong size end the connection" {
    for ([_]struct { u8, []const u8 }{
        .{ 21, hashes_4_5[0..20] },
        .{ 21, hashes_4_5[0..47] },
        .{ 21, hashes_4_5[0..49] },
        .{ 21, "" },
        .{ 22, hashes_4_5[0..47] },
        .{ 22, hashes_4_5[0..48] },
        .{ 22, hashes_4_5[0 .. hashes_4_5.len - 32] },
        .{ 22, &(hashes_4_5 ++ @as([32]u8, @splat(0))) },
        .{ 23, hashes_4_5[0..20] },
    }) |case| {
        var fixture: Fixture = undefined;
        try fixture.init(torrent_without_layer, .nothing);
        defer fixture.deinit();
        try fixture.receive(0, case[0], case[1]);
        try testing.expect(!fixture.isConnected(0));
    }
}

test "no piece is asked for before its hash is there" {
    var fixture: Fixture = undefined;
    try fixture.init(torrent_without_layer, .nothing);
    defer fixture.deinit();
    try fixture.receive(0, 5, &.{0xf8});
    policy.tryAssignPieces(fixture.el);
    try testing.expectEqual(null, fixture.el.peers[0].current_piece);
    try fixture.receive(0, 22, &hashes_all);
    policy.tryAssignPieces(fixture.el);
    try testing.expect(fixture.el.peers[0].current_piece != null);
}

test "another peer is asked if one does not give the hashes" {
    var wrong = hashes_all;
    wrong[60] ^= 1;
    for ([_]enum { rejects, lies, is_silent, leaves }{ .rejects, .lies, .is_silent, .leaves }) |behavior| {
        var fixture: Fixture = undefined;
        try fixture.init(torrent_without_layer, .nothing);
        defer fixture.deinit();
        fixture.el.clock = .simAtSecs(1000);
        try fixture.receive(0, 5, &.{0xf8});
        try fixture.receive(1, 5, &.{0x08});
        try testing.expectEqual(0, fixture.sent(1).len);
        switch (behavior) {
            .rejects => try fixture.receive(0, 23, hashes_all[0..48]),
            .lies => try fixture.receive(0, 22, &wrong),
            .is_silent => fixture.el.clock = .simAtSecs(1000 + answer_timeout_seconds + 1),
            .leaves => fixture.el.removePeer(0),
        }
        try testing.expectEqual(behavior == .rejects or behavior == .is_silent, fixture.isConnected(0));
        fixture.el.hashes_asked_at = 0;
        tick(fixture.el);
        if (behavior == .is_silent) {
            fixture.el.hashes_asked_at = 0;
            tick(fixture.el);
        }
        try testing.expectEqual(1, fixture.sent(1).len);
        if (behavior == .is_silent) {
            // Nobody waits for this answer any more.
            try fixture.receive(0, 22, &wrong);
            try testing.expect(fixture.isConnected(0));
        }
        try fixture.receive(1, 22, &hashes_all);
        try testing.expect(policy.expectedHash(fixture.el.getTorrentContext(0).?, 4) != null);
    }
}

test "a peer that reads no answers does not get any number of them" {
    var fixture: Fixture = undefined;
    try fixture.init(torrent_with_layer, .everything);
    defer fixture.deinit();
    for (0..protocol.max_unsent_messages) |_| try fixture.receive(0, 21, hashes_all[0..48]);
    try testing.expect(fixture.isConnected(0));
    for (0..2) |_| if (fixture.isConnected(0)) try fixture.receive(0, 21, hashes_all[0..48]);
    try testing.expect(!fixture.isConnected(0));
    try testing.expect(fixture.isConnected(1));
}

const SimEventLoop = EventLoopOf(SimIO);

const SimFixture = struct {
    allocator: std.mem.Allocator,
    el: *SimEventLoop,
    session: *Session,
    tracker: *PieceTracker,
    complete: *Bitfield,
    fds: [1]posix.fd_t = .{-1},
    pooled: bool = false,
    retired: bool = false,
    el_deinited: bool = false,

    const InitOptions = struct {
        allocator: ?std.mem.Allocator = null,
        seed: u64 = 1,
        faults: sim_io_mod.FaultConfig = .{},
        hostility: sim_io_mod.Hostility = .none,
        pooled: bool = false,
        file_bytes: ?[]const u8 = null,
    };

    fn defaultBytes() [file_size]u8 {
        var bytes: [file_size]u8 = undefined;
        for (&bytes, 0..) |*byte, i| byte.* = @intCast(i % 251);
        return bytes;
    }

    fn init(self: *SimFixture, torrent: []const u8, opts: InitOptions) !void {
        const allocator = opts.allocator orelse testing.allocator;
        self.* = .{
            .allocator = allocator,
            .el = undefined,
            .session = undefined,
            .tracker = undefined,
            .complete = undefined,
            .pooled = opts.pooled,
        };
        self.session = try allocator.create(Session);
        self.session.* = try Session.loadForDownload(allocator, torrent, "/srv/torrents");
        const count = self.session.pieceCount();
        self.complete = try allocator.create(Bitfield);
        self.complete.* = try .init(allocator, count);
        for (0..count) |i| try self.complete.set(@intCast(i));
        self.tracker = try allocator.create(PieceTracker);
        self.tracker.* = try .init(
            allocator,
            count,
            self.session.layout.piece_length,
            self.session.layout.total_size,
            self.complete,
            self.complete.count,
        );

        const io = try SimIO.init(allocator, .{
            .seed = opts.seed,
            .faults = opts.faults,
            .hostility = opts.hostility,
        });
        self.el = try allocator.create(SimEventLoop);
        self.el.* = try SimEventLoop.initBareWithIOCapacity(allocator, io, 0, 8);
        self.el.hasher = try hasher_mod.Hasher.simInit(allocator, opts.seed);
        self.el.hasher.?.setWaker(self.el.io.waker());

        const default_data = defaultBytes();
        const data = opts.file_bytes orelse &default_data;

        if (opts.pooled) {
            try self.el.io.setPathBytes("/a", data);
            const id = try statSimPath(&self.el.io, "/a");
            self.el.data_files = .init(allocator, &self.el.io, 1);
            self.fds = .{try self.el.data_files.add("/a", id)};
        } else {
            const direct_fd: posix.fd_t = 42;
            try self.el.io.setFileBytes(direct_fd, data);
            self.fds = .{direct_fd};
        }

        _ = try self.el.addTorrent(self.session, self.tracker, &self.fds, @splat(0));
        self.el.getTorrentContext(0).?.complete_pieces = self.complete;
        for (0..2) |slot| try self.addPeer(@intCast(slot));
    }

    fn statSimPath(io: *SimIO, path: [:0]const u8) !@import("data_files.zig").Identity {
        const linux = std.os.linux;
        const Probe = struct {
            result: ?io_interface.Result = null,
            c: io_interface.Completion = .{},
            fn done(ud: ?*anyopaque, _: *io_interface.Completion, res: io_interface.Result) io_interface.CallbackAction {
                const p: *@This() = @ptrCast(@alignCast(ud.?));
                p.result = res;
                return .disarm;
            }
            fn wait(p: *@This(), sim: *SimIO) !io_interface.Result {
                for (0..100) |_| {
                    if (p.result) |r| return r;
                    try sim.tick(0);
                }
                return error.OperationStalled;
            }
        };
        var open_p: Probe = .{};
        try io.openat(.{ .dir_fd = posix.AT.FDCWD, .path = path, .flags = .{ .ACCMODE = .RDWR } }, &open_p.c, &open_p, Probe.done);
        const fd = try (try open_p.wait(io)).openat;
        var info: linux.Statx = undefined;
        var stat_p: Probe = .{};
        try io.statx(.{ .dir_fd = fd, .path = "", .flags = linux.AT.EMPTY_PATH, .buf = &info }, &stat_p.c, &stat_p, Probe.done);
        try (try stat_p.wait(io)).statx;
        var close_p: Probe = .{};
        try io.close(.{ .fd = fd }, &close_p.c, &close_p, Probe.done);
        try (try close_p.wait(io)).close;
        return .{ .device = 0, .inode = info.ino };
    }

    fn deinit(self: *SimFixture) void {
        const allocator = self.allocator;
        if (!self.el_deinited) {
            self.el.removeTorrent(0);
            if (self.pooled and !self.retired) {
                self.el.data_files.retire(&self.fds);
                self.retired = true;
            }
            self.el.deinit();
            self.el_deinited = true;
        }
        allocator.destroy(self.el);
        self.tracker.deinit(allocator);
        allocator.destroy(self.tracker);
        self.complete.deinit(allocator);
        allocator.destroy(self.complete);
        self.session.deinit(allocator);
        allocator.destroy(self.session);
    }

    fn addPeer(self: *SimFixture, slot: u16) !void {
        const peer = &self.el.peers[slot];
        peer.* = .{
            .state = .active_recv_header,
            .mode = .outbound,
            .torrent_id = 0,
            .peer_choking = false,
            .send_stalled = true,
        };
        try self.el.getTorrentContext(0).?.peer_slots.append(self.allocator, slot);
        self.el.markActivePeer(slot);
    }

    fn receive(self: *SimFixture, slot: u16, id: u8, payload: []const u8) !void {
        const body = try std.mem.concat(testing.allocator, u8, &.{ &.{id}, payload });
        defer testing.allocator.free(body);
        self.el.peers[slot].body_buf = body;
        protocol.processMessage(self.el, slot);
        self.el.peers[slot].body_buf = null;
    }

    fn sent(self: *SimFixture, slot: u16) []const []const u8 {
        const messages = struct {
            var list: [32][]const u8 = undefined;
        };
        var count: usize = 0;
        for (self.el.pending_sends.items) |send| {
            if (send.slot != slot or send.abandoned) continue;
            const frame = send.storage.owned.buf;
            if (frame.len < 5 or frame[4] < 21 or frame[4] > 23) continue;
            std.debug.assert(std.mem.readInt(u32, frame[0..4], .big) == frame.len - 4);
            messages.list[count] = frame[4..];
            count += 1;
        }
        return messages.list[0..count];
    }

    fn driveUntilSent(self: *SimFixture, slot: u16, count: usize) ![]const []const u8 {
        for (0..10_000) |_| {
            try self.el.io.tick(0);
            takeResults(self.el);
            if (self.sent(slot).len >= count) return self.sent(slot);
            try self.el.io.tick(1);
        }
        return error.NoAnswer;
    }
};

test "async Merkle reads handle hostile short reads and chained block jobs" {
    var fixture: SimFixture = undefined;
    try fixture.init(torrent_without_layer, .{
        .seed = 42,
        .pooled = true,
        .hostility = .{
            .short_file = 0.85,
            .delay = 0.5,
            .late_effect = 0.5,
            .inline_callback = 0.5,
        },
    });
    defer fixture.deinit();

    // Ask for sub-piece blocks first on a torrent without piece layers:
    // this builds the whole-file piece tree via short async reads, caches it,
    // then chains into a follow-up block-range reader reusing the same pooled file.
    for ([_][]const u8{ &hashes_blocks, &hashes_4_5, &hashes_0_3, &hashes_all }, 1..) |answer, count| {
        try fixture.receive(0, 21, answer[0..48]);
        const message = (try fixture.driveUntilSent(0, count))[count - 1];
        try testing.expectEqual(@as(u8, 22), message[0]);
        try testing.expectEqualSlices(u8, answer, message[1..]);
    }
    try testing.expectEqual(@as(u32, 0), fixture.el.merkle_jobs_running);
    try testing.expectEqual(@as(usize, 0), fixture.el.merkle_readers.items.len);
}

test "async Merkle reads reject waiting peers on disk read error and recover" {
    var fixture: SimFixture = undefined;
    try fixture.init(torrent_without_layer, .{
        .seed = 7,
        .faults = .{ .read_error_probability = 1.0 },
    });
    defer fixture.deinit();

    // Coalesce two peers onto the same failing job.
    try fixture.receive(0, 21, hashes_all[0..48]);
    try fixture.receive(1, 21, hashes_all[0..48]);
    try testing.expectEqual(@as(u32, 1), fixture.el.merkle_jobs_running);

    const reject0 = (try fixture.driveUntilSent(0, 1))[0];
    const reject1 = (try fixture.driveUntilSent(1, 1))[0];
    try testing.expectEqual(@as(u8, 23), reject0[0]);
    try testing.expectEqualSlices(u8, hashes_all[0..48], reject0[1..]);
    try testing.expectEqual(@as(u8, 23), reject1[0]);
    try testing.expectEqualSlices(u8, hashes_all[0..48], reject1[1..]);
    try testing.expectEqual(@as(u32, 0), fixture.el.merkle_jobs_running);
    try testing.expectEqual(@as(usize, 0), fixture.el.merkle_readers.items.len);

    // After the disk recovers, a fresh request succeeds cleanly.
    fixture.el.io.config.faults.read_error_probability = 0.0;
    try fixture.receive(0, 21, hashes_all[0..48]);
    const ok = (try fixture.driveUntilSent(0, 2))[1];
    try testing.expectEqual(@as(u8, 22), ok[0]);
    try testing.expectEqualSlices(u8, &hashes_all, ok[1..]);
    try testing.expectEqual(@as(u32, 0), fixture.el.merkle_jobs_running);
}

test "async Merkle reads reject truncated files on unexpected EOF" {
    const full = SimFixture.defaultBytes();
    var fixture: SimFixture = undefined;
    try fixture.init(torrent_without_layer, .{
        .seed = 9,
        .file_bytes = full[0 .. file_size - 1],
    });
    defer fixture.deinit();

    try fixture.receive(0, 21, hashes_all[0..48]);
    const msg = (try fixture.driveUntilSent(0, 1))[0];
    try testing.expectEqual(@as(u8, 23), msg[0]);
    try testing.expectEqualSlices(u8, hashes_all[0..48], msg[1..]);
    try testing.expectEqual(@as(u32, 0), fixture.el.merkle_jobs_running);
}

test "sub-piece block request entirely past EOF completes without issuing a zero-byte read" {
    var fixture: SimFixture = undefined;
    try fixture.init(torrent_with_layer, .{
        .seed = 11,
        // Any issued `io.read` would fail with EIO and produce a reject (23).
        .faults = .{ .read_error_probability = 1.0 },
    });
    defer fixture.deinit();

    const past_eof: Request = .{
        .pieces_root = root,
        .base_layer = 0,
        .index = 10,
        .length = 2,
        .proof_layers = 3,
    };
    try fixture.receive(0, 21, &past_eof.encode());
    const msg = (try fixture.driveUntilSent(0, 1))[0];
    try testing.expectEqual(@as(u8, 22), msg[0]);
    const decoded = try hash_exchange.Hashes.decode(msg[1..]);
    try testing.expectEqual(@as(usize, 2), decoded.hashes.len);
    try testing.expectEqual(merkle.zero_hash, decoded.hashes[0]);
    try testing.expectEqual(merkle.zero_hash, decoded.hashes[1]);
    try testing.expectEqualSlices(u8, &root, &decoded.root());
    try testing.expectEqual(@as(u32, 0), fixture.el.merkle_jobs_running);
}

test "canceling an in-flight Merkle read on torrent removal drains loans and releases pin" {
    for ([_]sim_io_mod.Hostility{
        .{ .cancel_loses = 0.0, .inline_callback = 0.0 },
        .{ .cancel_loses = 1.0, .inline_callback = 0.0 },
        .{ .cancel_loses = 0.0, .inline_callback = 1.0 },
    }) |hostility| {
        var fixture: SimFixture = undefined;
        try fixture.init(torrent_without_layer, .{
            .seed = 13,
            .pooled = true,
            .faults = .{ .read_latency_ns = 10 * std.time.ns_per_ms },
            .hostility = hostility,
        });
        defer fixture.deinit();

        try fixture.receive(0, 21, hashes_all[0..48]);
        try testing.expectEqual(@as(u32, 1), fixture.el.merkle_jobs_running);
        // Advance until open+statx finish and the async read is in flight.
        while (fixture.el.data_files.changes > 0) try fixture.el.io.tick(1);
        try testing.expectEqual(@as(usize, 1), fixture.el.merkle_readers.items.len);
        try testing.expect(fixture.el.merkle_readers.items[0].read_in_flight);

        fixture.el.removeTorrent(0);
        fixture.el.data_files.retire(&fixture.fds);
        fixture.retired = true;

        var ticks: usize = 0;
        while ((fixture.el.merkle_jobs_running > 0 or fixture.el.data_files.count > 0 or fixture.el.data_files.changes > 0) and ticks < 1000) : (ticks += 1) {
            try fixture.el.io.tick(1);
        }
        try testing.expectEqual(@as(u32, 0), fixture.el.merkle_jobs_running);
        try testing.expectEqual(@as(usize, 0), fixture.el.merkle_readers.items.len);
        try testing.expectEqual(@as(usize, 0), fixture.el.data_files.count);
    }
}

test "event loop shutdown cancels Merkle jobs in pin_pending, read_in_flight, and hash_in_flight states" {
    const Phase = enum { pin_pending, read_in_flight, read_in_flight_cancel_loses, hash_in_flight };
    for ([_]Phase{ .pin_pending, .read_in_flight, .read_in_flight_cancel_loses, .hash_in_flight }) |phase| {
        var fixture: SimFixture = undefined;
        try fixture.init(torrent_without_layer, .{
            .seed = 17,
            .pooled = true,
            .faults = .{ .read_latency_ns = 10 * std.time.ns_per_ms },
            .hostility = if (phase == .read_in_flight_cancel_loses)
                .{ .cancel_loses = 1.0, .inline_callback = 0.5 }
            else
                .{ .inline_callback = 0.5 },
        });
        defer fixture.deinit();

        try fixture.receive(0, 21, hashes_all[0..48]);
        try testing.expectEqual(@as(u32, 1), fixture.el.merkle_jobs_running);

        switch (phase) {
            .pin_pending => {
                try testing.expect(fixture.el.merkle_readers.items[0].pin_pending);
            },
            .read_in_flight, .read_in_flight_cancel_loses => {
                while (fixture.el.data_files.changes > 0) try fixture.el.io.tick(1);
                try testing.expect(fixture.el.merkle_readers.items[0].read_in_flight);
            },
            .hash_in_flight => {
                var steps: usize = 0;
                while ((fixture.el.data_files.changes > 0 or !fixture.el.hasher.?.hasPendingWork()) and steps < 100) : (steps += 1) {
                    try fixture.el.io.advance(10 * std.time.ns_per_ms);
                }
                try testing.expect(fixture.el.hasher.?.hasPendingWork());
                try testing.expect(fixture.el.merkle_readers.items[0].hash_in_flight);
            },
        }

        // Retire the pool key as `closeStore` would on teardown, then tear down
        // the EventLoop directly while the Merkle job is mid-flight.
        fixture.el.data_files.retire(&fixture.fds);
        fixture.retired = true;
        fixture.el.deinit();
        fixture.el_deinited = true;
    }
}

test "active Merkle readers enforce count and byte caps while allowing coalescing and reclaiming budget" {
    const allocator = testing.allocator;
    const piece_len: u32 = 32 * 1024;
    const num_pieces: usize = max_merkle_readers + 2; // 18 pieces => height 6 (64 blocks)
    const big_size: usize = num_pieces * piece_len;
    const data = try allocator.alloc(u8, big_size);
    defer allocator.free(data);
    for (data, 0..) |*b, i| b.* = @intCast((i * 7 + 3) % 251);

    var piece_hashes: [num_pieces][32]u8 = undefined;
    for (0..num_pieces) |p| {
        piece_hashes[p] = merkle.pieceHash(data[p * piece_len ..][0..piece_len], 2);
    }
    var tree = try merkle.MerkleTree.fromPieceHashesPadded(allocator, &piece_hashes, merkle.emptyPieceHash(piece_len));
    defer tree.deinit();
    const big_root = tree.root();

    var torrent_buf: std.ArrayList(u8) = .empty;
    defer torrent_buf.deinit(allocator);
    try torrent_buf.print(allocator, "d4:infod9:file treed1:ad0:d6:lengthi{d}e11:pieces root32:", .{big_size});
    try torrent_buf.appendSlice(allocator, &big_root);
    try torrent_buf.print(allocator, "eee12:meta versioni2e4:name1:a12:piece lengthi{d}ee12:piece layersd32:", .{piece_len});
    try torrent_buf.appendSlice(allocator, &big_root);
    try torrent_buf.print(allocator, "{d}:", .{num_pieces * 32});
    try torrent_buf.appendSlice(allocator, std.mem.sliceAsBytes(&piece_hashes));
    try torrent_buf.appendSlice(allocator, "ee");

    // 1. Reader count cap: fill all `max_merkle_readers` slots, verify distinct
    //    overflow is rejected, coalescing onto an active reader still attaches,
    //    and finishing reclaims all slots and byte accounting.
    {
        var fixture: SimFixture = undefined;
        try fixture.init(torrent_buf.items, .{
            .seed = 23,
            .file_bytes = data,
            .faults = .{ .read_latency_ns = 10 * std.time.ns_per_ms },
        });
        defer fixture.deinit();

        for (0..max_merkle_readers) |p| {
            const req: Request = .{
                .pieces_root = big_root,
                .base_layer = 0,
                .index = @intCast(p * 2),
                .length = 2,
                .proof_layers = 5,
            };
            try fixture.receive(0, 21, &req.encode());
        }
        try testing.expectEqual(max_merkle_readers, fixture.el.merkle_readers.items.len);
        const expected_bytes = max_merkle_readers * (piece_len + 2 * @sizeOf([32]u8));
        try testing.expectEqual(expected_bytes, fixture.el.merkle_reader_bytes);

        // Distinct 17th request is immediately rejected with msg_hash_reject (23).
        const overflow_req: Request = .{
            .pieces_root = big_root,
            .base_layer = 0,
            .index = @intCast(max_merkle_readers * 2),
            .length = 2,
            .proof_layers = 5,
        };
        try fixture.receive(1, 21, &overflow_req.encode());
        try testing.expectEqual(@as(usize, 1), fixture.sent(1).len);
        try testing.expectEqual(@as(u8, 23), fixture.sent(1)[0][0]);
        try testing.expectEqualSlices(u8, &overflow_req.encode(), fixture.sent(1)[0][1..]);
        try testing.expectEqual(max_merkle_readers, fixture.el.merkle_readers.items.len);

        // Coalescing onto already-running reader #0 succeeds even at the cap.
        const coalesce_req: Request = .{
            .pieces_root = big_root,
            .base_layer = 0,
            .index = 0,
            .length = 2,
            .proof_layers = 5,
        };
        try fixture.receive(1, 21, &coalesce_req.encode());
        try testing.expectEqual(@as(usize, 1), fixture.sent(1).len); // no reject
        try testing.expectEqual(max_merkle_readers, fixture.el.merkle_readers.items.len);

        // Advance time so all 16 active readers finish.
        try fixture.el.io.advance(10 * std.time.ns_per_ms);
        takeResults(fixture.el);
        try testing.expectEqual(@as(usize, max_merkle_readers), fixture.sent(0).len);
        for (fixture.sent(0)) |msg| try testing.expectEqual(@as(u8, 22), msg[0]);
        try testing.expectEqual(@as(usize, 2), fixture.sent(1).len);
        try testing.expectEqual(@as(u8, 22), fixture.sent(1)[1][0]); // coalesced request answered
        try testing.expectEqual(@as(usize, 0), fixture.el.merkle_readers.items.len);
        try testing.expectEqual(@as(usize, 0), fixture.el.merkle_reader_bytes);

        // Capacity is reclaimed: retrying the previously rejected 17th request succeeds.
        try fixture.receive(1, 21, &overflow_req.encode());
        try fixture.el.io.advance(10 * std.time.ns_per_ms);
        takeResults(fixture.el);
        try testing.expectEqual(@as(usize, 3), fixture.sent(1).len);
        try testing.expectEqual(@as(u8, 22), fixture.sent(1)[2][0]);
        try testing.expectEqual(@as(usize, 0), fixture.el.merkle_reader_bytes);
    }

    // 2. Byte cap: enforced unconditionally even when 0 readers are active,
    //    rejects a second distinct reader exceeding `merkle_reader_bytes_limit`,
    //    while a coalescing request onto the active reader still attaches.
    {
        var fixture: SimFixture = undefined;
        try fixture.init(torrent_buf.items, .{
            .seed = 29,
            .file_bytes = data,
            .faults = .{ .read_latency_ns = 10 * std.time.ns_per_ms },
        });
        defer fixture.deinit();

        const one_reader_bytes = piece_len + 2 * @sizeOf([32]u8);
        const req0: Request = .{ .pieces_root = big_root, .base_layer = 0, .index = 0, .length = 2, .proof_layers = 5 };
        const req1: Request = .{ .pieces_root = big_root, .base_layer = 0, .index = 2, .length = 2, .proof_layers = 5 };

        // Even with 0 active readers, a request exceeding the byte cap is rejected without allocating.
        fixture.el.merkle_reader_bytes_limit = 16 * 1024;
        try fixture.receive(0, 21, &req0.encode());
        try testing.expectEqual(@as(usize, 0), fixture.el.merkle_readers.items.len);
        try testing.expectEqual(@as(usize, 0), fixture.el.merkle_reader_bytes);
        try testing.expectEqual(@as(usize, 1), fixture.sent(0).len);
        try testing.expectEqual(@as(u8, 23), fixture.sent(0)[0][0]);
        try testing.expectEqualSlices(u8, &req0.encode(), fixture.sent(0)[0][1..]);

        // Room for exactly one reader: first reader fits, second distinct reader is rejected.
        fixture.el.merkle_reader_bytes_limit = one_reader_bytes;
        try fixture.receive(0, 21, &req0.encode());
        try testing.expectEqual(@as(usize, 1), fixture.el.merkle_readers.items.len);
        try testing.expectEqual(one_reader_bytes, fixture.el.merkle_reader_bytes);

        // Second distinct reader hits byte cap -> rejected.
        try fixture.receive(1, 21, &req1.encode());
        try testing.expectEqual(@as(usize, 1), fixture.sent(1).len);
        try testing.expectEqual(@as(u8, 23), fixture.sent(1)[0][0]);

        // Coalescing onto req0 still succeeds.
        try fixture.receive(1, 21, &req0.encode());
        try testing.expectEqual(@as(usize, 1), fixture.sent(1).len);

        try fixture.el.io.advance(10 * std.time.ns_per_ms);
        takeResults(fixture.el);
        try testing.expectEqual(@as(usize, 2), fixture.sent(0).len);
        try testing.expectEqual(@as(u8, 22), fixture.sent(0)[1][0]);
        try testing.expectEqual(@as(u8, 22), fixture.sent(1)[1][0]);
        try testing.expectEqual(@as(usize, 0), fixture.el.merkle_reader_bytes);
    }
}

test "finishJob OOM drops MerkleCache job in-place instead of stranding future requests" {
    // Test both success-path (`completeSuccess`) and failure-path (`rejectCacheJob`) OOM.
    for ([_]bool{ false, true }) |inject_read_error| {
        var failing = testing.FailingAllocator.init(testing.allocator, .{});
        var fixture: SimFixture = undefined;
        try fixture.init(torrent_with_layer, .{
            .allocator = failing.allocator(),
            .seed = 31,
            .faults = .{ .read_error_probability = if (inject_read_error) 1.0 else 0.0 },
        });
        defer {
            failing.fail_index = std.math.maxInt(usize);
            fixture.deinit();
        }

        try fixture.receive(0, 21, hashes_blocks[0..48]);
        try testing.expectEqual(@as(u32, 1), fixture.el.merkle_jobs_running);
        const cache = fixture.el.getTorrentContext(0).?.merkle_cache.?;
        try testing.expectEqual(@as(usize, 1), cache.jobs.items.len);

        if (inject_read_error) {
            // Fail the allocation inside `cache.finishJob` called by `rejectCacheJob`.
            failing.fail_index = failing.alloc_index;
            try fixture.el.io.tick(1);
        } else {
            // Let the read complete into `SimHasher`, then fail `cache.finishJob` in `completeSuccess`.
            while (!fixture.el.hasher.?.hasPendingWork()) try fixture.el.io.tick(1);
            failing.fail_index = failing.alloc_index;
            takeResults(fixture.el);
        }

        // Job must be dropped cleanly from `MerkleCache` (never stranded!).
        try testing.expectEqual(@as(u32, 0), fixture.el.merkle_jobs_running);
        try testing.expectEqual(@as(usize, 0), fixture.el.merkle_readers.items.len);
        try testing.expectEqual(@as(usize, 0), fixture.el.merkle_reader_bytes);
        try testing.expectEqual(@as(usize, 0), cache.jobs.items.len);
        try testing.expectEqual(@as(usize, 0), cache.pending_requests.items.len);

        // Restore allocations and disk health: a retry starts a fresh reader and answers!
        failing.fail_index = std.math.maxInt(usize);
        fixture.el.io.config.faults.read_error_probability = 0.0;
        try fixture.receive(0, 21, hashes_blocks[0..48]);
        try testing.expectEqual(@as(u32, 1), fixture.el.merkle_jobs_running);
        const msg = (try fixture.driveUntilSent(0, 1))[0];
        try testing.expectEqual(@as(u8, 22), msg[0]);
        try testing.expectEqualSlices(u8, &hashes_blocks, msg[1..]);
        try testing.expectEqual(@as(usize, 0), fixture.el.merkle_reader_bytes);
    }
}

test "synchronous read submit failure after data_files.pin releases pin and rejects peer" {
    var fixture: SimFixture = undefined;
    try fixture.init(torrent_with_layer, .{
        .seed = 37,
        .pooled = true,
    });
    defer fixture.deinit();

    try fixture.receive(0, 21, hashes_blocks[0..48]);
    try testing.expectEqual(@as(u32, 1), fixture.el.merkle_jobs_running);
    try testing.expect(fixture.el.merkle_readers.items[0].pin_pending);

    // Step one op at a time: tick 1 completes `openat` and submits `statx`.
    fixture.el.io.config.max_ops_per_tick = 1;
    try fixture.el.io.tick(1);
    try testing.expectEqual(@as(usize, 1), fixture.el.data_files.changes);
    try testing.expect(fixture.el.merkle_readers.items[0].pin_pending);

    // Inject synchronous `SubmissionQueueFull` on the next submit (`io.read` inside `onPinReady`).
    fixture.el.io.config.hostility.submit_failure = 1.0;
    try fixture.el.io.tick(1);
    fixture.el.io.config.hostility.submit_failure = 0.0;
    fixture.el.io.config.max_ops_per_tick = 1024;

    // Reader must have rejected the peer, released its pin, and cleaned up completely.
    try testing.expectEqual(@as(usize, 1), fixture.sent(0).len);
    try testing.expectEqual(@as(u8, 23), fixture.sent(0)[0][0]);
    try testing.expectEqualSlices(u8, hashes_blocks[0..48], fixture.sent(0)[0][1..]);
    try testing.expectEqual(@as(u32, 0), fixture.el.merkle_jobs_running);
    try testing.expectEqual(@as(usize, 0), fixture.el.merkle_readers.items.len);
    try testing.expectEqual(@as(usize, 0), fixture.el.merkle_reader_bytes);

    // Retiring the pooled key closes the descriptor cleanly (pin was released!).
    fixture.el.removeTorrent(0);
    fixture.el.data_files.retire(&fixture.fds);
    fixture.retired = true;
    while (fixture.el.data_files.changes > 0) try fixture.el.io.tick(1);
    try testing.expectEqual(@as(usize, 0), fixture.el.data_files.count);
}
