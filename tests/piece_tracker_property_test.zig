//! `PieceTracker` against a model made of plain sets. A tracker that disagrees
//! starves a peer, downloads a piece twice or picks a common piece over a rare one.

const std = @import("std");
const varuna = @import("varuna");
const property = @import("property.zig");
const PieceTracker = varuna.torrent.piece_tracker.PieceTracker;
const Bitfield = varuna.bitfield.Bitfield;

const Op = enum { connect, disconnect, have, claim, complete, release, want, want_all, recheck, restore };
const Command = struct { op: Op, peer: u2, arg: u8 };

const pieces = 8;
const piece_length = 16;
const final_piece_length = 13;
const total_size = (pieces - 1) * piece_length + final_piece_length;

/// The connected peers, each with the set of pieces it has.
const Peers = [4]?u8;

test "PieceTracker follows its model" {
    try property.check(Command, 2_000, followsModel);
}

fn followsModel(commands: []const Command) !void {
    const a = std.testing.allocator;
    var none = try bitfield(0);
    defer none.deinit(a);
    var tracker = try PieceTracker.init(a, pieces, piece_length, total_size, &none, 0);
    defer tracker.deinit(a);

    var peers: Peers = @splat(null);
    var done: u8 = 0;
    var busy: u8 = 0;
    var wanted: u8 = 0xff;
    if (tracker.distributedCopies() != 0.0) return error.WrongDistributedCopies;

    for (commands) |c| {
        const peer = &peers[c.peer];
        const piece: u3 = @truncate(c.arg);
        const bit = @as(u8, 1) << piece;
        var arg_set = try bitfield(c.arg);
        defer arg_set.deinit(a);

        switch (c.op) {
            .connect => if (peer.* == null) {
                peer.* = c.arg;
                tracker.addBitfieldAvailability(&arg_set);
            },
            .disconnect => if (peer.*) |has| {
                var set = try bitfield(has);
                defer set.deinit(a);
                tracker.removeBitfieldAvailability(&set);
                peer.* = null;
            },
            .have => if (peer.*) |has| if (has & bit == 0) {
                peer.* = has | bit;
                tracker.addAvailability(piece);
            },
            .complete => if ((busy | done) & bit != 0) {
                // A second copy does not count.
                if (tracker.completePiece(piece, pieceLength(piece)) != (done & bit == 0)) return error.WrongCompletion;
                busy &= ~bit;
                done |= bit;
            },
            .release => if (busy & bit != 0) {
                tracker.releasePiece(piece);
                busy &= ~bit;
            },
            .want, .want_all => {
                var old = tracker.swapWanted(if (c.op == .want) try bitfield(c.arg) else null);
                if (old) |*o| o.deinit(a);
                wanted = if (c.op == .want) c.arg else 0xff;
            },
            .recheck => {
                tracker.applyRecheckResult(&arg_set, bytes(c.arg));
                done = c.arg;
                busy &= ~done;
            },
            .restore => {
                const restored = try PieceTracker.init(a, pieces, piece_length, total_size, &arg_set, bytes(c.arg));
                tracker.deinit(a);
                tracker = restored;
                peers = @splat(null);
                done = c.arg;
                busy = 0;
                wanted = 0xff;
            },
            .claim => if (peer.*) |has| {
                var set = try bitfield(has);
                defer set.deinit(a);
                const claimed = tracker.claimPiece(&set);
                const open = wanted & ~done;
                const free = open & ~busy & has;
                if (free != 0) {
                    const got: u3 = @intCast(claimed orelse return error.StarvedPeer);
                    if (free >> got & 1 == 0) return error.ClaimedPieceIsNotFree;
                    for (0..pieces) |i| {
                        const other: u3 = @intCast(i);
                        if (free >> other & 1 == 1 and copies(peers, other) < copies(peers, got)) return error.NotTheRarest;
                    }
                    busy |= @as(u8, 1) << got;
                } else if (claimed != null) return error.ClaimedPieceIsNotFree;
            },
        }

        var availability: [pieces]u16 = undefined;
        for (&availability, 0..) |*count, i| {
            count.* = copies(peers, @intCast(i));
            if (tracker.availability[i] != count.*) return error.WrongAvailability;
        }
        const min = std.mem.min(u16, &availability);
        var above_min: u32 = 0;
        for (availability) |count| above_min += @intFromBool(count > min);
        const distributed = @as(f64, @floatFromInt(min)) + @as(f64, @floatFromInt(above_min)) / pieces;
        if (tracker.distributedCopies() != distributed) return error.WrongDistributedCopies;
        if (tracker.distributedCopies() != distributed) return error.WrongCachedDistributedCopies;
        if (tracker.completedCount() != @popCount(done)) return error.WrongCompletedCount;
        if (tracker.wantedCompletedCount() != @popCount(done & wanted)) return error.WrongWantedCompletedCount;
        if (tracker.bytesComplete() != bytes(done)) return error.WrongBytesComplete;
        if (tracker.wantedSize() != bytes(wanted)) return error.WrongWantedSize;
        if (tracker.wantedBytesComplete() != bytes(done & wanted)) return error.WrongWantedBytesComplete;
        if (tracker.wantedBytesRemaining() != bytes(wanted & ~done)) return error.WrongWantedBytesRemaining;
    }
}

fn pieceLength(piece: u3) u32 {
    return if (piece == pieces - 1) final_piece_length else piece_length;
}

fn bytes(set: u8) u64 {
    var total: u64 = 0;
    for (0..pieces) |i| {
        const piece: u3 = @intCast(i);
        if (set >> piece & 1 != 0) total += pieceLength(piece);
    }
    return total;
}

fn bitfield(set: u8) !Bitfield {
    var b = try Bitfield.init(std.testing.allocator, pieces);
    b.importBitfield(&.{@bitReverse(set)});
    return b;
}

fn copies(peers: Peers, piece: u3) u16 {
    var n: u16 = 0;
    for (peers) |has| n += if (has) |set| set >> piece & 1 else 0;
    return n;
}
