//! The pieces of a torrent that was added with `skip_checking`. The user says
//! that its files are complete, so it seeds without a check.
//!
//! No piece is sent before its hash was compared once: `seed_handler` does that
//! with the bytes that it has read for the peer. If a piece is wrong or a file
//! is too short, the session checks the whole torrent.

const Bitfield = @import("../bitfield.zig").Bitfield;

pub const UncheckedPieces = struct {
    /// Not compared with their hashes yet.
    pieces: Bitfield,
    /// The resume DB does not know the latest `pieces`.
    changed: bool = false,
    /// The first piece that turned out wrong.
    wrong_piece: ?u32 = null,

    pub fn markRight(self: *UncheckedPieces, piece: u32) void {
        self.pieces.clear(piece);
        self.changed = true;
    }

    pub fn markWrong(self: *UncheckedPieces, piece: u32) void {
        if (self.wrong_piece == null) self.wrong_piece = piece;
    }
};
