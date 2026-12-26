//! BEP 52: gives peers the hashes of a file's tree, and asks for those that a
//! v2 torrent came without. All this runs on the event loop.

const std = @import("std");
const posix = @import("posix_compat");
const thread = @import("thread_compat");
const hash_exchange = @import("../net/hash_exchange.zig");
const merkle = @import("../torrent/merkle.zig");
const missing_hashes = @import("../torrent/missing_hashes.zig");
const MissingHashes = missing_hashes.MissingHashes;
const MerkleCache = @import("../torrent/merkle_cache.zig").MerkleCache;
const Bitfield = @import("../bitfield.zig").Bitfield;
const PieceTracker = @import("../torrent/piece_tracker.zig").PieceTracker;
const Session = @import("../torrent/session.zig").Session;
const EventLoop = @import("event_loop.zig").EventLoop;
const TorrentContext = @import("types.zig").TorrentContext;
const policy = @import("peer_policy.zig");
const protocol = @import("protocol.zig");
const Waiter = @import("data_files.zig").Waiter;
const hasher_mod = @import("hasher.zig");

const log = @import("../logging.zig").scoped(.hash_messages);

const Request = hash_exchange.Request;

/// A peer that has not answered by then may be slow, but others may be faster.
const answer_timeout_seconds = 20;
/// How long a peer is left alone that did not give the hashes.
const pause_seconds = 60;
/// Of trees over the pieces of a file, for each torrent.
const max_cached_trees = 32;
/// What may wait to be sent to a peer that asks for more hashes. One that does
/// not read the answers must not fill the memory.
const max_unsent_bytes = 16 * 1024 * 1024;
const max_unsent_messages = 1024;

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
    if (hasTooMuchUnsent(self, slot)) return self.removePeer(slot);
    giveAnswer(self, slot, .decode(payload[0..Request.size]));
}

fn hasTooMuchUnsent(self: anytype, slot: u16) bool {
    const peer = &self.peers[slot];
    if (peer.transport == .utp) {
        const manager = self.utp_manager orelse return false;
        const socket = manager.getSocket(peer.utp_slot orelse return false) orelse return false;
        return socket.pendingSendSlice().len > max_unsent_bytes;
    }
    var messages: usize = 0;
    var bytes: usize = 0;
    for (self.pending_sends.items) |send| {
        if (send.slot != slot or send.abandoned) continue;
        messages += 1;
        if (send.storage == .owned) bytes += send.storage.owned.buf.len;
    }
    return messages > max_unsent_messages or bytes > max_unsent_bytes;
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

fn submitJob(self: anytype, tc: *TorrentContext, slot: u16, request: Request, job: MerkleCache.Job) !void {
    const hasher = self.hasher orelse return error.NoHasher;
    if (self.draining) return error.Canceled;
    const cache = tc.merkle_cache.?;
    const layout = &tc.session.?.layout;
    if (job.file_index >= tc.shared_fds.len) return error.NoFile;
    const file = tc.shared_fds[job.file_index];
    if (file == -1) return error.NoFile;
    if (!try cache.addPendingRequest(slot, request, job)) return;
    const work: hasher_mod.Hasher.MerkleJob = .{
        .torrent_id = tc.id,
        .file_index = job.file_index,
        .fd = file,
        .file_length = layout.files[job.file_index].length,
        .piece_length = layout.piece_length,
        .blocks = job.blocks,
    };
    self.merkle_jobs_running += 1;
    if (file >= 0) {
        hasher.submitMerkleJob(work) catch rejectJob(self, work);
    } else {
        const Pin = FilePin(@TypeOf(self.*));
        const pin = self.allocator.create(Pin) catch return rejectJob(self, work);
        pin.* = .{ .el = self, .work = work };
        pin.work.file_key = file;
        const acquired = self.data_files.pin(file, &pin.waiter, pin, Pin.onReady) catch |err| {
            Pin.onReady(pin, err);
            return;
        };
        if (acquired) |fd| Pin.onReady(pin, fd);
    }
}

fn FilePin(comptime EL: type) type {
    return struct {
        const Self = @This();
        el: *EL,
        work: hasher_mod.Hasher.MerkleJob,
        waiter: Waiter = undefined,

        fn onReady(userdata: *anyopaque, result: anyerror!posix.fd_t) void {
            const pin: *Self = @ptrCast(@alignCast(userdata));
            const el = pin.el;
            var work = pin.work;
            el.allocator.destroy(pin);
            work.fd = result catch return rejectJob(el, work);
            const hasher = el.hasher;
            if (!el.draining and hasher != null and el.getTorrentContext(work.torrent_id) != null) {
                if (hasher.?.submitMerkleJob(work)) |_| return else |_| {}
            }
            el.data_files.release(work.file_key);
            rejectJob(el, work);
        }
    };
}

fn rejectJob(self: anytype, work: hasher_mod.Hasher.MerkleJob) void {
    self.merkle_jobs_running -= 1;
    const tc = self.getTorrentContext(work.torrent_id) orelse return;
    const cache = tc.merkle_cache orelse return;
    const requests = cache.finishJob(.{ .file_index = work.file_index, .blocks = work.blocks }) catch return;
    defer self.allocator.free(requests);
    if (self.draining) return;
    for (requests) |pending| reject(self, pending.slot, pending.request);
}

/// Discard any work that the event loop stopped waiting for during shutdown.
/// The hasher joins its workers before returning their leases.
pub fn abandonJobs(self: anytype) void {
    const hasher = self.hasher orelse return;
    const Loop = @TypeOf(self.*);
    const Release = struct {
        fn release(el: *Loop, key: posix.fd_t) void {
            el.merkle_jobs_running -= 1;
            el.data_files.release(key);
        }
    };
    hasher.abandonMerkleJobs(self, Release.release);
}

fn sendHashes(self: anytype, slot: u16, request: Request, tree: hash_exchange.FileTree) !void {
    const payload = try hash_exchange.encodeHashes(self.allocator, request, tree);
    defer self.allocator.free(payload);
    try protocol.submitMessage(self, slot, hash_exchange.msg_hashes, payload);
}

/// Answers the requests that waited for the hasher.
pub fn takeResults(self: anytype) void {
    const hasher = self.hasher orelse return;
    while (hasher.popMerkleResult()) |result| {
        defer if (result.hashes) |hashes| self.allocator.free(hashes);
        self.merkle_jobs_running -= 1;
        self.data_files.release(result.file_key);
        const tc = self.getTorrentContext(result.torrent_id) orelse continue;
        const cache = tc.merkle_cache orelse continue;
        // Without memory they stay, until their peers go.
        const requests = cache.finishJob(.{ .file_index = result.file_index, .blocks = result.blocks }) catch continue;
        defer self.allocator.free(requests);
        const hashes = result.hashes orelse {
            for (requests) |pending| reject(self, pending.slot, pending.request);
            continue;
        };
        if (result.blocks) |range| {
            answerWithBlocks(self, tc, result.file_index, range.first, hashes, requests) catch {
                for (requests) |pending| reject(self, pending.slot, pending.request);
            };
        } else if (cache.buildAndCache(result.file_index, hashes)) |_| {
            for (requests) |pending| giveAnswer(self, pending.slot, pending.request);
        } else |_| {
            for (requests) |pending| reject(self, pending.slot, pending.request);
        }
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
        peer.* = .{ .state = .active_recv_header, .mode = .outbound, .torrent_id = 0, .peer_choking = false };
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

    /// Waits for the hasher until there are so many messages.
    fn waitForSent(self: *Fixture, slot: u16, count: usize) ![]const []const u8 {
        for (0..2000) |_| {
            takeResults(self.el);
            if (self.sent(slot).len >= count) return self.sent(slot);
            thread.sleep(std.time.ns_per_ms);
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
    while (fixture.el.data_files.changes > 0) try fixture.el.io.tick(1);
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
    for (0..max_unsent_messages) |_| try fixture.receive(0, 21, hashes_all[0..48]);
    try testing.expect(fixture.isConnected(0));
    for (0..2) |_| if (fixture.isConnected(0)) try fixture.receive(0, 21, hashes_all[0..48]);
    try testing.expect(!fixture.isConnected(0));
    try testing.expect(fixture.isConnected(1));
}
