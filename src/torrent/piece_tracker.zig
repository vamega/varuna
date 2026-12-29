const std = @import("std");
const sync = @import("sync_compat");
const Bitfield = @import("../bitfield.zig").Bitfield;

/// Thread-safe coordinator for piece assignment across multiple download workers.
/// Workers call claimPiece to get exclusive ownership of a piece, completePiece
/// when done, or releasePiece if they fail mid-download.
///
/// Supports two optional modes:
/// - **Selective download**: a `wanted` bitfield masks out pieces belonging
///   exclusively to skipped files. Unwanted pieces are never claimed and do not
///   count towards completion.
/// - **Sequential download**: when `sequential` is true, `claimPiece` returns
///   the lowest-index eligible piece instead of the rarest, enabling streaming
///   playback while downloading.
pub const PieceTracker = struct {
    mutex: sync.Mutex = .{},
    progress_cond: sync.Condition = .{},
    complete: Bitfield,
    /// Somebody downloads the piece, or it has arrived. Nobody else may claim it.
    in_progress: Bitfield,
    /// All bytes of the piece are in memory, and wait for their hash or for the
    /// disk. A subset of `in_progress`.
    arrived: Bitfield,
    /// Optional mask of pieces we actually want. null = want everything.
    wanted: ?Bitfield,
    /// Number of pieces we need (wanted.count when selective, else piece_count).
    wanted_count: u32,
    /// Cached count of pieces that are both wanted AND complete. Maintained
    /// incrementally on `complete.set()` and recomputed in `setWanted` /
    /// `swapWanted`. Reading it is O(1), so `wantedRemaining()` and
    /// `isPartialSeed()` no longer scan piece_count bits per call. Hot in
    /// the per-tick `peer_policy.checkPartialSeed` loop at high torrent
    /// counts.
    wanted_completed_count: u32 = 0,
    /// Read under the mutex. Mutate through the peer availability methods.
    availability: []u16,
    /// Null after a change to the per-piece availability counts.
    distributed_copies: ?f64,
    piece_count: u32,
    total_size: u64,
    piece_length: u32,
    bytes_complete: u64,
    /// Lowest piece index known to be unclaimed (not complete and not in-progress).
    /// Scans in claimPiece start here instead of 0, skipping the fully-claimed prefix.
    scan_hint: u32 = 0,
    /// No unclaimed piece is rarer than this. It may be too low, never too high, so
    /// claimPiece may stop at the first piece it finds with this availability.
    min_availability: u16 = 0,
    /// When true, claimPiece uses sequential (lowest-index) selection instead of
    /// rarest-first. This allows streaming playback while downloading.
    sequential: bool = false,
    /// Pieces that claimPiece tries before all others, in this order. Used for
    /// the first and last pieces of each file. Owned; empty for no preference.
    preferred: []const u32 = &.{},
    /// If set, only these pieces can be checked, and no other is claimed.
    checkable: ?*const Bitfield = null,

    pub fn init(
        allocator: std.mem.Allocator,
        piece_count: u32,
        piece_length: u32,
        total_size: u64,
        initial_complete: *const Bitfield,
        initial_bytes_complete: u64,
    ) !PieceTracker {
        var complete = try Bitfield.init(allocator, piece_count);
        errdefer complete.deinit(allocator);
        @memcpy(complete.bits, initial_complete.bits);
        complete.count = initial_complete.count;

        var in_progress = try Bitfield.init(allocator, piece_count);
        errdefer in_progress.deinit(allocator);

        var arrived = try Bitfield.init(allocator, piece_count);
        errdefer arrived.deinit(allocator);

        const availability = try allocator.alloc(u16, piece_count);
        errdefer allocator.free(availability);
        @memset(availability, 0);

        // Advance scan_hint past any initially-complete pieces.
        var hint: u32 = 0;
        while (hint < piece_count and initial_complete.has(hint)) : (hint += 1) {}

        return .{
            .complete = complete,
            .in_progress = in_progress,
            .arrived = arrived,
            .wanted = null,
            .wanted_count = piece_count,
            // No `wanted` mask yet, so every complete piece counts as wanted.
            .wanted_completed_count = initial_complete.count,
            .availability = availability,
            .distributed_copies = if (piece_count == 0) -1.0 else 0.0,
            .piece_count = piece_count,
            .total_size = total_size,
            .piece_length = piece_length,
            .bytes_complete = initial_bytes_complete,
            .scan_hint = hint,
            .min_availability = 0,
        };
    }

    pub fn deinit(self: *PieceTracker, allocator: std.mem.Allocator) void {
        allocator.free(self.availability);
        self.complete.deinit(allocator);
        self.in_progress.deinit(allocator);
        self.arrived.deinit(allocator);
        if (self.wanted) |*w| w.deinit(allocator);
        allocator.free(self.preferred);
        self.* = undefined;
    }

    /// Set the wanted piece mask for selective download. Caller transfers
    /// ownership of the Bitfield to the PieceTracker. Passing null clears
    /// the mask (want everything).
    pub fn setWanted(self: *PieceTracker, wanted: ?Bitfield) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        self.wanted = wanted;
        self.wanted_count = if (wanted) |w| w.count else self.piece_count;
        self.wanted_completed_count = computeWantedCompletedCount(self);
        // Reset scan hint since the wanted set changed.
        self.scan_hint = 0;
        self.min_availability = 0;
    }

    /// Apply a recheck-derived completion state in place. Used by the
    /// live force-recheck path to avoid tearing down the PieceTracker
    /// (whose `complete` Bitfield the EventLoop holds a `*const Bitfield`
    /// pointer into via `setTorrentCompletePieces`). Reuses the existing
    /// bits storage so the EL's pointer stays valid; only the bit values
    /// change. Availability counts are preserved — peer Have/bitfield
    /// announces remain valid across a recheck.
    ///
    /// **Surgical `in_progress` preservation.** Per-piece truth table on
    /// the `(was_in_progress, now_complete)` pair:
    ///
    /// | Pre-recheck                     | Recheck result          | Action                |
    /// |---------------------------------|-------------------------|-----------------------|
    /// | `in_progress`, bitfield=0       | piece complete on disk  | drop claim, bitfield=1 (rare race) |
    /// | `in_progress`, bitfield=0       | piece incomplete        | **keep claim**, bitfield=0 (surgical) |
    /// | not `in_progress`, bitfield=1   | piece complete on disk  | no change             |
    /// | not `in_progress`, bitfield=1   | piece incomplete        | bitfield=0            |
    /// | not `in_progress`, bitfield=0   | (any)                   | follow recheck        |
    ///
    /// The "keep claim" branch is the optimization. When peer A is mid-
    /// downloading piece N with blocks 0..7 already in `dp.buf`, and the
    /// recheck correctly finds piece N incomplete-on-disk (some blocks
    /// haven't flushed yet), the prior heavy clear would zero `in_progress`
    /// and force the picker to re-claim piece N — which would discard the
    /// existing DP/buf state and have peer A re-request blocks 0..7. The
    /// surgical update keeps the in_progress bit so the picker treats N
    /// as still claimed; the existing DP keeps serving deliveries; peer A
    /// continues from where it left off.
    ///
    /// The rare race-case (`in_progress` AND `now_complete`) drops the
    /// claim — the recheck's verified bytes are already on disk, so any
    /// in-flight download for that piece is now redundant work. The
    /// existing DownloadingPiece for such a row-1 piece is left alone:
    /// when in-flight blocks finish arriving, `completePieceDownload`
    /// will hash and call `completePiece`, which returns false as a
    /// duplicate of the already-complete bit. PieceTracker can't observe
    /// the DP map directly, so it can't proactively destroy the DP.
    ///
    /// Equivalent algorithm: `new_in_progress[i] = old_in_progress[i]
    /// AND NOT new_complete[i]`.
    pub fn applyRecheckResult(
        self: *PieceTracker,
        new_complete: *const Bitfield,
        new_bytes_complete: u64,
    ) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        std.debug.assert(new_complete.bits.len == self.complete.bits.len);
        std.debug.assert(self.in_progress.bits.len == self.complete.bits.len);

        // Drop in_progress claims for pieces the recheck found complete.
        // For pieces still incomplete, the existing in_progress bit is
        // preserved (the surgical optimization). Done BEFORE overwriting
        // self.complete so we read the new_complete mask directly.
        var idx: u32 = 0;
        while (idx < self.piece_count) : (idx += 1) {
            if (self.in_progress.has(idx) and new_complete.has(idx)) {
                // Rare race: piece was in-flight but the recheck found
                // verified bytes on disk. Caller must also abandon the DP.
                self.clearInProgress(idx);
            }
            // All other rows of the truth table leave in_progress unchanged.
        }

        @memcpy(self.complete.bits, new_complete.bits);
        self.complete.count = new_complete.count;
        self.bytes_complete = new_bytes_complete;
        // Pieces preserved as in_progress sit in the picker's "claimed"
        // band; scan_hint=0 lets the next claim scan advance past them
        // and any newly-completed pieces in lock-step. min_availability
        // resets because the unclaimed/in_progress partition shifted.
        self.scan_hint = 0;
        self.min_availability = 0;
        self.wanted_completed_count = computeWantedCompletedCount(self);
    }

    /// Atomically replace the wanted mask and return the old one so the
    /// caller can free it outside the lock. This avoids requiring the
    /// PieceTracker to know the allocator.
    pub fn swapWanted(self: *PieceTracker, new_wanted: ?Bitfield) ?Bitfield {
        self.mutex.lock();
        defer self.mutex.unlock();
        const old = self.wanted;
        self.wanted = new_wanted;
        self.wanted_count = if (new_wanted) |w| w.count else self.piece_count;
        self.wanted_completed_count = computeWantedCompletedCount(self);
        self.scan_hint = 0;
        self.min_availability = 0;
        return old;
    }

    /// Enable or disable sequential download mode.
    pub fn setSequential(self: *PieceTracker, enabled: bool) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        self.sequential = enabled;
        // Reset hints -- sequential starts from the beginning.
        if (enabled) {
            self.scan_hint = 0;
            self.min_availability = 0;
        }
    }

    /// Replace the pieces to claim first. Takes ownership of `pieces` and
    /// returns the old list, which the caller must free.
    pub fn swapPreferred(self: *PieceTracker, pieces: []const u32) []const u32 {
        self.mutex.lock();
        defer self.mutex.unlock();
        const old = self.preferred;
        self.preferred = pieces;
        return old;
    }

    /// Report that a peer has a specific piece (from have message).
    pub fn addAvailability(self: *PieceTracker, piece_index: u32) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (piece_index < self.piece_count) {
            self.incrementAvailability(piece_index);
        }
    }

    // Each big-endian word holds 16 piece flags in wire order.
    // Update only complete groups. Bitfield.has checks the scalar tail.
    fn updateGroups(self: *PieceTracker, bf: *const Bitfield, comptime add: bool) u32 {
        const V = @Vector(16, u16);
        const masks: V = .{ 32768, 16384, 8192, 4096, 2048, 1024, 512, 256, 128, 64, 32, 16, 8, 4, 2, 1 };
        const zero: V = @splat(0);
        const one: V = @splat(1);
        const end = @min(self.piece_count, bf.piece_count) & ~@as(u32, 15);
        var minimum: V = @splat(self.min_availability);
        var changed = false;
        var i: u32 = 0;
        while (i < end) : (i += 16) {
            const word = std.mem.readInt(u16, bf.bits[i / 8 ..][0..2], .big);
            if (word == 0) continue;
            const lanes: V = @splat(word);
            const delta = @select(u16, (lanes & masks) != zero, one, zero);
            const before: V = self.availability[i..][0..16].*;
            const after = if (add) before +| delta else before -| delta;
            self.availability[i..][0..16].* = after;
            changed = changed or @reduce(.Or, before != after);
            if (!add) minimum = @min(minimum, @select(u16, before != after, after, minimum));
        }
        if (changed) self.distributed_copies = null;
        if (!add) self.min_availability = @reduce(.Min, minimum);
        return end;
    }

    /// Report a full bitfield from a peer (from bitfield message).
    pub fn addBitfieldAvailability(self: *PieceTracker, bitfield_data: *const Bitfield) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        var index = self.updateGroups(bitfield_data, true);
        while (index < @min(self.piece_count, bitfield_data.piece_count)) : (index += 1) {
            if (bitfield_data.has(index)) {
                self.incrementAvailability(index);
            }
        }
    }

    fn incrementAvailability(self: *PieceTracker, index: u32) void {
        if (self.availability[index] == std.math.maxInt(u16)) return;
        self.availability[index] += 1;
        self.distributed_copies = null;
    }

    /// Remove availability for all pieces a peer had (on disconnect).
    pub fn removeBitfieldAvailability(self: *PieceTracker, bitfield_data: *const Bitfield) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        var index = self.updateGroups(bitfield_data, false);
        while (index < @min(self.piece_count, bitfield_data.piece_count)) : (index += 1) {
            if (bitfield_data.has(index) and self.availability[index] > 0) {
                self.availability[index] -= 1;
                self.distributed_copies = null;
                self.min_availability = @min(self.min_availability, self.availability[index]);
            }
        }
    }

    /// Return true when a piece is eligible for claiming (wanted and not complete).
    fn isEligible(self: *const PieceTracker, index: u32) bool {
        if (self.complete.has(index)) return false;
        if (self.wanted) |w| {
            if (!w.has(index)) return false;
        }
        return true;
    }

    fn mayClaim(self: *const PieceTracker, index: u32) bool {
        if (self.checkable) |checkable| if (!checkable.has(index)) return false;
        return self.isEligible(index);
    }

    /// Sets `checkable`, or tells that it has more pieces than before.
    pub fn setCheckable(self: *PieceTracker, checkable: ?*const Bitfield) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        self.checkable = checkable;
        self.scan_hint = 0;
        self.min_availability = 0;
    }

    /// Claim an uncompleted, unassigned piece that the given peer has.
    ///
    /// Selection strategy depends on `sequential`:
    /// - **false** (default): rarest-first among eligible pieces.
    /// - **true**: lowest-index eligible piece the peer has.
    ///
    /// Pieces outside the `wanted` mask are never claimed.
    ///
    /// The caller is then the only owner of the piece. In the endgame, others
    /// may help with it, but they never claim it (`peer_policy.zig`).
    pub fn claimPiece(self: *PieceTracker, peer_has: ?*const Bitfield) ?u32 {
        self.mutex.lock();
        defer self.mutex.unlock();

        for (self.preferred) |index| {
            if (!self.mayClaim(index) or self.in_progress.has(index)) continue;
            if (peer_has) |bf| {
                if (!bf.has(index)) continue;
            }
            self.in_progress.set(index) catch return null;
            return index;
        }
        if (self.sequential) {
            return self.claimSequentialLocked(peer_has);
        }
        return self.claimRarestFirstLocked(peer_has);
    }

    fn maskByte(field: *const Bitfield, byte: usize) u8 {
        if (byte >= field.bits.len) return 0;
        const remaining = field.piece_count - byte * 8;
        if (remaining >= 8) return field.bits[byte];
        return field.bits[byte] & (@as(u8, 255) << @intCast(8 - remaining));
    }

    fn tailByteMask(piece_count: u32) u8 {
        const rem = piece_count % 8;
        if (rem == 0) return 0xFF;
        return @as(u8, 0xFF) << @intCast(8 - rem);
    }

    /// Pieces in `byte` that are unclaimed, not complete, and allowed by the
    /// wanted and checkable masks, in MSB-first wire order.
    fn eligibleByte(self: *const PieceTracker, byte: usize) u8 {
        var mask = ~(self.complete.bits[byte] | self.in_progress.bits[byte]);
        if (self.wanted) |wanted| mask &= maskByte(&wanted, byte);
        if (self.checkable) |checkable| mask &= maskByte(checkable, byte);
        if (byte + 1 == self.complete.bits.len) mask &= tailByteMask(self.piece_count);
        return mask;
    }

    /// First globally eligible unclaimed piece at or after `start`, or
    /// `piece_count` when there is none.
    fn nextEligibleFrom(self: *const PieceTracker, start: u32) u32 {
        if (start >= self.piece_count) return self.piece_count;
        const bits = self.complete.bits;
        const start_byte: usize = @intCast(start / 8);
        const start_mask: u8 = @as(u8, 0xFF) >> @intCast(start % 8);
        var byte: usize = start_byte;
        while (byte < bits.len) : (byte += 1) {
            var mask = self.eligibleByte(byte);
            if (byte == start_byte) mask &= start_mask;
            if (mask != 0) {
                const bit: u3 = @intCast(@clz(mask));
                return @intCast(byte * 8 + bit);
            }
        }
        return self.piece_count;
    }

    /// Rarest-first selection (the original algorithm, extended with wanted mask).
    fn claimRarestFirstLocked(self: *PieceTracker, peer_has: ?*const Bitfield) ?u32 {
        var best_index: ?u32 = null;
        var best_availability: u16 = std.math.maxInt(u16);
        var has_unassigned = false;
        var new_hint: u32 = self.piece_count;
        var rarest: u16 = std.math.maxInt(u16);

        // Skip eight unavailable pieces at once. Preserve MSB-first tie
        // order, and count candidates this peer lacks for the global hint.
        var byte: usize = self.scan_hint / 8;
        outer: while (byte < self.complete.bits.len) : (byte += 1) {
            var mask = ~(self.complete.bits[byte] | self.in_progress.bits[byte]);
            if (self.wanted) |wanted| mask &= maskByte(&wanted, byte);
            if (self.checkable) |checkable| mask &= maskByte(checkable, byte);
            while (mask != 0) {
                const bit: u3 = @intCast(@clz(mask));
                mask &= ~(@as(u8, 128) >> bit);
                const index: u32 = @intCast(byte * 8 + bit);
                if (index < self.scan_hint or index >= self.piece_count) continue;
                if (index < new_hint) new_hint = index;
                has_unassigned = true;

                const avail = self.availability[index];
                rarest = @min(rarest, avail);
                if (avail < best_availability) {
                    if (peer_has) |bf| {
                        if (!bf.has(index)) continue;
                    }
                    best_availability = avail;
                    best_index = index;
                    if (avail <= self.min_availability) break :outer;
                }
            }
        } else {
            // Every unclaimed piece was looked at, so this is exact.
            self.min_availability = rarest;
        }

        if (best_index) |idx| {
            self.in_progress.set(idx) catch return null;
            if (idx == new_hint) {
                self.scan_hint = self.nextEligibleFrom(idx + 1);
            } else {
                self.scan_hint = new_hint;
            }
            return idx;
        }

        if (has_unassigned) {
            self.scan_hint = new_hint;
        }

        return null;
    }

    /// Sequential selection: pick the lowest-index eligible unclaimed piece.
    fn claimSequentialLocked(self: *PieceTracker, peer_has: ?*const Bitfield) ?u32 {
        if (self.scan_hint >= self.piece_count) return null;
        const bits = self.complete.bits;
        const start_byte: usize = @intCast(self.scan_hint / 8);
        const start_mask: u8 = @as(u8, 0xFF) >> @intCast(self.scan_hint % 8);
        // The first piece that this peer does not have, but others may.
        var skipped: ?u32 = null;
        var byte: usize = start_byte;
        while (byte < bits.len) : (byte += 1) {
            var mask = self.eligibleByte(byte);
            if (byte == start_byte) mask &= start_mask;
            if (mask == 0) continue;

            var pick = mask;
            if (peer_has) |bf| {
                const have = mask & maskByte(bf, byte);
                if (have == 0) {
                    const bit: u3 = @intCast(@clz(mask));
                    const index: u32 = @intCast(byte * 8 + bit);
                    if (skipped == null) skipped = index;
                    continue;
                }
                if (skipped == null) {
                    const first_eligible: u3 = @intCast(@clz(mask));
                    const first_have: u3 = @intCast(@clz(have));
                    if (first_eligible != first_have) {
                        const index: u32 = @intCast(byte * 8 + first_eligible);
                        if (skipped == null) skipped = index;
                    }
                }
                pick = have;
            }

            const bit: u3 = @intCast(@clz(pick));
            const index: u32 = @intCast(byte * 8 + bit);
            self.in_progress.set(index) catch return null;
            if (skipped) |first| {
                self.scan_hint = first;
                return index;
            }
            // Advance scan_hint past this piece.
            self.scan_hint = self.nextEligibleFrom(index + 1);
            return index;
        }

        return null;
    }

    /// Try to claim a specific piece index (for building contiguous runs).
    /// Returns true if the piece was successfully claimed, false if it is
    /// already complete, already in-progress, or not wanted.
    pub fn claimSpecificPiece(self: *PieceTracker, piece_index: u32) bool {
        self.mutex.lock();
        defer self.mutex.unlock();

        if (piece_index >= self.piece_count) return false;
        if (!self.mayClaim(piece_index)) return false;
        if (self.in_progress.has(piece_index)) return false;

        self.in_progress.set(piece_index) catch return false;
        return true;
    }

    /// All bytes of a piece are in memory. Returns false if another copy came
    /// first; then the caller must drop its own. Until `completePiece` or
    /// `releasePiece`, nobody downloads the piece again.
    pub fn markArrived(self: *PieceTracker, piece_index: u32) bool {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.complete.has(piece_index) or self.arrived.has(piece_index)) return false;
        self.in_progress.set(piece_index) catch return false;
        self.arrived.set(piece_index) catch return false;
        return true;
    }

    pub fn hasArrived(self: *PieceTracker, piece_index: u32) bool {
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.arrived.has(piece_index);
    }

    /// The bytes of an arrived piece are lost. It stays claimed, for whoever
    /// still downloads it.
    pub fn forgetArrived(self: *PieceTracker, piece_index: u32) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        self.arrived.clear(piece_index);
    }

    /// Mark a piece as fully downloaded and verified.
    /// Returns false if it was complete before.
    pub fn completePiece(self: *PieceTracker, piece_index: u32, piece_length: u32) bool {
        self.mutex.lock();
        defer self.mutex.unlock();

        if (self.complete.has(piece_index)) {
            return false;
        }
        self.clearInProgress(piece_index);
        self.complete.set(piece_index) catch return false;
        self.bytes_complete += piece_length;
        // Maintain wanted_completed_count incrementally (O(1) hot-path
        // replacement for the per-call piece_count scan).
        if (self.wanted) |w| {
            if (w.has(piece_index)) self.wanted_completed_count += 1;
        } else {
            self.wanted_completed_count += 1;
        }
        self.progress_cond.signal();
        return true;
    }

    /// Wait for progress (piece completion) with a timeout.
    /// Returns true if signaled, false on timeout.
    pub fn waitForProgress(self: *PieceTracker, timeout_ns: u64) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        self.progress_cond.timedWait(&self.mutex, timeout_ns) catch {};
    }

    /// Release a claimed piece back to the pool (peer disconnected or failed).
    pub fn releasePiece(self: *PieceTracker, piece_index: u32) void {
        self.mutex.lock();
        defer self.mutex.unlock();

        self.clearInProgress(piece_index);
        // The released piece is now unclaimed; pull scan_hint back if needed.
        if (piece_index < self.scan_hint) {
            self.scan_hint = piece_index;
        }
        if (piece_index < self.piece_count) {
            self.min_availability = @min(self.min_availability, self.availability[piece_index]);
        }
    }

    /// Whether the piece is wanted and not complete.
    pub fn needsPiece(self: *PieceTracker, piece_index: u32) bool {
        self.mutex.lock();
        defer self.mutex.unlock();
        return piece_index < self.piece_count and self.isEligible(piece_index);
    }

    pub fn isPieceComplete(self: *PieceTracker, piece_index: u32) bool {
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.complete.has(piece_index);
    }

    /// Count completed pieces in the range [start, end_exclusive) under a single lock.
    /// Used by RPC handlers to compute per-file progress without per-piece locking.
    pub fn countCompleteInRange(self: *PieceTracker, start: u32, end_exclusive: u32) u32 {
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.complete.countRange(start, end_exclusive);
    }

    /// Returns true when all *wanted* pieces are complete.
    /// With no wanted mask this is equivalent to "all pieces complete".
    pub fn isComplete(self: *PieceTracker) bool {
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.wantedRemaining() == 0;
    }

    /// Returns true only when every piece in the torrent is complete.
    pub fn isFullComplete(self: *PieceTracker) bool {
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.complete.count == self.piece_count;
    }

    /// BEP 21: returns true when all *wanted* pieces are complete but there are
    /// pieces in the torrent we don't have (i.e., we have a selective download
    /// mask and all masked-in pieces are done, but the torrent is not fully
    /// complete). This makes us a "partial seed".
    pub fn isPartialSeed(self: *PieceTracker) bool {
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.isPartialSeedLocked();
    }

    fn isPartialSeedLocked(self: *const PieceTracker) bool {
        // Must have a wanted mask with fewer pieces than the full torrent
        const w = self.wanted orelse return false;
        if (w.count >= self.piece_count) return false;
        // All wanted pieces must be complete
        return self.wantedRemaining() == 0 and self.complete.count < self.piece_count;
    }

    pub fn completedCount(self: *PieceTracker) u32 {
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.complete.count;
    }

    /// Number of wanted pieces that are complete.
    pub fn wantedCompletedCount(self: *PieceTracker) u32 {
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.wantedCompletedCountLocked();
    }

    fn wantedCompletedCountLocked(self: *const PieceTracker) u32 {
        return self.wanted_completed_count;
    }

    /// Recompute `wanted_completed_count` from scratch by scanning every
    /// bit in the wanted ∩ complete intersection. Called only on
    /// wanted-mask transitions and rechecks. Caller must hold `self.mutex`.
    fn computeWantedCompletedCount(self: *const PieceTracker) u32 {
        const w = self.wanted orelse return self.complete.count;
        return self.complete.countIntersection(w);
    }

    /// Number of wanted pieces still remaining (not yet complete).
    fn wantedRemaining(self: *const PieceTracker) u32 {
        return self.wanted_count - self.wantedCompletedCountLocked();
    }

    /// Convert a subset's cached piece count to bytes using the tracker geometry.
    fn bytesForPieces(self: *const PieceTracker, count: u32, includes_last: bool) u64 {
        const nominal = @as(u64, self.piece_length);
        if (!includes_last) return nominal * count;

        const prior_pieces_size = nominal * @as(u64, self.piece_count - 1);
        const last_size = self.total_size -| prior_pieces_size;
        return nominal * (count - 1) + last_size;
    }

    /// Total bytes selected by the wanted mask. With no mask, this is the
    /// torrent's full size.
    pub fn wantedSize(self: *PieceTracker) u64 {
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.wantedSizeLocked();
    }

    fn wantedSizeLocked(self: *const PieceTracker) u64 {
        const w = self.wanted orelse return self.total_size;
        return self.bytesForPieces(self.wanted_count, w.has(self.piece_count -| 1));
    }

    /// Verified bytes that are inside the wanted mask. With no mask, this is
    /// identical to bytesComplete().
    pub fn wantedBytesComplete(self: *PieceTracker) u64 {
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.wantedBytesCompleteLocked();
    }

    fn wantedBytesCompleteLocked(self: *const PieceTracker) u64 {
        const w = self.wanted orelse return self.bytes_complete;
        const last_piece = self.piece_count -| 1;
        return self.bytesForPieces(self.wanted_completed_count, w.has(last_piece) and self.complete.has(last_piece));
    }

    /// Bytes still missing from the wanted mask. This differs from
    /// bytesRemaining(), which intentionally uses full-torrent bytes for
    /// tracker announces.
    pub fn wantedBytesRemaining(self: *PieceTracker) u64 {
        self.mutex.lock();
        defer self.mutex.unlock();

        const w = self.wanted orelse return self.total_size - self.bytes_complete;
        const last_piece = self.piece_count -| 1;
        return self.bytesForPieces(self.wantedRemaining(), w.has(last_piece) and !self.complete.has(last_piece));
    }

    /// qBittorrent/libtorrent-style distributed copies metric.
    /// Integer part is the minimum per-piece peer availability; fractional
    /// part is the fraction of pieces with more than that minimum.
    pub fn distributedCopies(self: *PieceTracker) f64 {
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.distributedCopiesLocked();
    }

    fn distributedCopiesLocked(self: *PieceTracker) f64 {
        if (self.distributed_copies) |copies| return copies;

        var min_avail: u16 = std.math.maxInt(u16);
        for (self.availability) |avail| {
            if (avail < min_avail) min_avail = avail;
        }

        var pieces_above_min: u32 = 0;
        for (self.availability) |avail| {
            if (avail > min_avail) pieces_above_min += 1;
        }

        const copies = @as(f64, @floatFromInt(min_avail)) +
            (@as(f64, @floatFromInt(pieces_above_min)) / @as(f64, @floatFromInt(self.piece_count)));
        self.distributed_copies = copies;
        return copies;
    }

    pub const ProgressStats = struct {
        pieces_have: u32 = 0,
        wanted_size: u64 = 0,
        wanted_downloaded: u64 = 0,
        verified: u64 = 0,
        partial_seed: bool = false,
        availability: f64 = 0,
    };

    /// Values displayed together in the WebAPI, sampled under one lock.
    pub fn progressStats(self: *PieceTracker) ProgressStats {
        self.mutex.lock();
        defer self.mutex.unlock();
        return .{
            .pieces_have = self.complete.count,
            .wanted_size = self.wantedSizeLocked(),
            .wanted_downloaded = self.wantedBytesCompleteLocked(),
            .verified = self.bytes_complete,
            .partial_seed = self.isPartialSeedLocked(),
            .availability = self.distributedCopiesLocked(),
        };
    }

    pub fn bytesRemaining(self: *PieceTracker) u64 {
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.total_size - self.bytes_complete;
    }

    pub fn bytesComplete(self: *PieceTracker) u64 {
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.bytes_complete;
    }

    fn clearInProgress(self: *PieceTracker, piece_index: u32) void {
        self.in_progress.clear(piece_index);
        self.arrived.clear(piece_index);
    }
};

// ── Tests ─────────────────────────────────────────────────

test "claim and complete pieces" {
    var bf = try Bitfield.init(std.testing.allocator, 8);
    defer bf.deinit(std.testing.allocator);

    var tracker = try PieceTracker.init(std.testing.allocator, 8, 4, 32, &bf, 0);
    defer tracker.deinit(std.testing.allocator);

    const p0 = tracker.claimPiece(null);
    try std.testing.expectEqual(@as(?u32, 0), p0);

    const p1 = tracker.claimPiece(null);
    try std.testing.expectEqual(@as(?u32, 1), p1);

    _ = tracker.completePiece(0, 4);
    try std.testing.expectEqual(@as(u32, 1), tracker.completedCount());
    try std.testing.expectEqual(@as(u64, 4), tracker.bytesComplete());
    try std.testing.expect(!tracker.isComplete());

    // Piece 0 should not be claimable again
    // Next claim should skip 0 (complete) and 1 (in_progress)
    const p2 = tracker.claimPiece(null);
    try std.testing.expectEqual(@as(?u32, 2), p2);
}

test "release returns piece to pool" {
    var bf = try Bitfield.init(std.testing.allocator, 4);
    defer bf.deinit(std.testing.allocator);

    var tracker = try PieceTracker.init(std.testing.allocator, 4, 4, 16, &bf, 0);
    defer tracker.deinit(std.testing.allocator);

    const p0 = tracker.claimPiece(null).?;
    tracker.releasePiece(p0);

    // Should be claimable again
    const p0_again = tracker.claimPiece(null);
    try std.testing.expectEqual(@as(?u32, 0), p0_again);
}

test "claim respects peer availability" {
    var bf = try Bitfield.init(std.testing.allocator, 4);
    defer bf.deinit(std.testing.allocator);

    var tracker = try PieceTracker.init(std.testing.allocator, 4, 4, 16, &bf, 0);
    defer tracker.deinit(std.testing.allocator);

    // Peer only has pieces 2 and 3
    var peer_bf = try Bitfield.init(std.testing.allocator, 4);
    defer peer_bf.deinit(std.testing.allocator);
    try peer_bf.set(2);
    try peer_bf.set(3);

    const claimed = tracker.claimPiece(&peer_bf);
    try std.testing.expectEqual(@as(?u32, 2), claimed);
}

test "skips initially complete pieces" {
    var bf = try Bitfield.init(std.testing.allocator, 4);
    defer bf.deinit(std.testing.allocator);
    try bf.set(0);
    try bf.set(1);

    var tracker = try PieceTracker.init(std.testing.allocator, 4, 4, 16, &bf, 8);
    defer tracker.deinit(std.testing.allocator);

    const claimed = tracker.claimPiece(null);
    try std.testing.expectEqual(@as(?u32, 2), claimed);
    try std.testing.expectEqual(@as(u64, 8), tracker.bytesRemaining());
}

test "rarest-first selects piece with lowest availability" {
    var bf = try Bitfield.init(std.testing.allocator, 4);
    defer bf.deinit(std.testing.allocator);

    var tracker = try PieceTracker.init(std.testing.allocator, 4, 4, 16, &bf, 0);
    defer tracker.deinit(std.testing.allocator);

    // Piece 0: available from 3 peers
    // Piece 1: available from 1 peer (rarest)
    // Piece 2: available from 5 peers
    // Piece 3: available from 2 peers
    tracker.addAvailability(0);
    tracker.addAvailability(0);
    tracker.addAvailability(0);
    tracker.addAvailability(1);
    tracker.addAvailability(2);
    tracker.addAvailability(2);
    tracker.addAvailability(2);
    tracker.addAvailability(2);
    tracker.addAvailability(2);
    tracker.addAvailability(3);
    tracker.addAvailability(3);

    // Should pick piece 1 (rarest, count=1)
    const first = tracker.claimPiece(null);
    try std.testing.expectEqual(@as(?u32, 1), first);

    // Next should be piece 3 (count=2)
    const second = tracker.claimPiece(null);
    try std.testing.expectEqual(@as(?u32, 3), second);

    // Next should be piece 0 (count=3)
    const third = tracker.claimPiece(null);
    try std.testing.expectEqual(@as(?u32, 0), third);
}

test "distributedCopies reports complete copies plus partial copy fraction" {
    const allocator = std.testing.allocator;
    var complete = try Bitfield.init(allocator, 4);
    defer complete.deinit(allocator);

    var tracker = try PieceTracker.init(allocator, 4, 16, 64, &complete, 0);
    defer tracker.deinit(allocator);

    var peer = try Bitfield.init(allocator, 4);
    defer peer.deinit(allocator);
    for (0..4) |i| try peer.set(@intCast(i));
    tracker.addBitfieldAvailability(&peer);
    tracker.addAvailability(2);
    tracker.addAvailability(3);

    try std.testing.expectApproxEqAbs(@as(f64, 1.5), tracker.distributedCopies(), 0.0001);
    tracker.removeBitfieldAvailability(&peer);
    try std.testing.expectApproxEqAbs(@as(f64, 0.5), tracker.distributedCopies(), 0.0001);
}

test "distributedCopies keeps its cache when availability does not change" {
    const allocator = std.testing.allocator;
    var empty = try Bitfield.init(allocator, 2);
    defer empty.deinit(allocator);
    var peer = try Bitfield.init(allocator, 2);
    defer peer.deinit(allocator);
    try peer.set(0);

    var tracker = try PieceTracker.init(allocator, 2, 16, 32, &empty, 0);
    defer tracker.deinit(allocator);

    for (0..std.math.maxInt(u16)) |_| tracker.addAvailability(0);
    try std.testing.expectEqual(@as(f64, 0.5), tracker.distributedCopies());

    tracker.addAvailability(0);
    tracker.addAvailability(2);
    tracker.addBitfieldAvailability(&peer);
    tracker.addBitfieldAvailability(&empty);
    peer.clear(0);
    try peer.set(1);
    tracker.removeBitfieldAvailability(&peer);
    try std.testing.expectEqual(@as(?f64, 0.5), tracker.distributed_copies);

    _ = tracker.completePiece(0, 16);
    tracker.applyRecheckResult(&empty, 0);
    tracker.setWanted(try Bitfield.init(allocator, 2));
    try std.testing.expectEqual(@as(?f64, 0.5), tracker.distributed_copies);
}

test "wanted bytes account for empty and single-piece torrents" {
    const allocator = std.testing.allocator;
    var empty = try Bitfield.init(allocator, 0);
    defer empty.deinit(allocator);

    var no_pieces = try PieceTracker.init(allocator, 0, 16, 0, &empty, 0);
    defer no_pieces.deinit(allocator);
    no_pieces.setWanted(try Bitfield.init(allocator, 0));
    try std.testing.expectEqual(@as(f64, -1.0), no_pieces.distributedCopies());
    try std.testing.expectEqual(@as(u64, 0), no_pieces.wantedSize());
    try std.testing.expectEqual(@as(u64, 0), no_pieces.wantedBytesComplete());
    try std.testing.expectEqual(@as(u64, 0), no_pieces.wantedBytesRemaining());

    var complete = try Bitfield.init(allocator, 1);
    defer complete.deinit(allocator);
    try complete.set(0);
    var tracker = try PieceTracker.init(allocator, 1, 16, 7, &complete, 7);
    defer tracker.deinit(allocator);

    var wanted = try Bitfield.init(allocator, 1);
    try wanted.set(0);
    tracker.setWanted(wanted);
    try std.testing.expectEqual(@as(u64, 7), tracker.wantedSize());
    try std.testing.expectEqual(@as(u64, 7), tracker.wantedBytesComplete());
    try std.testing.expectEqual(@as(u64, 0), tracker.wantedBytesRemaining());

    complete.clear(0);
    tracker.applyRecheckResult(&complete, 0);
    try std.testing.expectEqual(@as(u64, 0), tracker.wantedBytesComplete());
    try std.testing.expectEqual(@as(u64, 7), tracker.wantedBytesRemaining());
}

test "addBitfieldAvailability updates counts" {
    var bf = try Bitfield.init(std.testing.allocator, 8);
    defer bf.deinit(std.testing.allocator);

    var tracker = try PieceTracker.init(std.testing.allocator, 8, 4, 32, &bf, 0);
    defer tracker.deinit(std.testing.allocator);

    // Peer has pieces 0, 2, 4
    var peer_bf = try Bitfield.init(std.testing.allocator, 8);
    defer peer_bf.deinit(std.testing.allocator);
    try peer_bf.set(0);
    try peer_bf.set(2);
    try peer_bf.set(4);
    tracker.addBitfieldAvailability(&peer_bf);

    try std.testing.expectEqual(@as(u16, 1), tracker.availability[0]);
    try std.testing.expectEqual(@as(u16, 0), tracker.availability[1]);
    try std.testing.expectEqual(@as(u16, 1), tracker.availability[2]);
    try std.testing.expectEqual(@as(u16, 0), tracker.availability[3]);
    try std.testing.expectEqual(@as(u16, 1), tracker.availability[4]);
}

test "a claimed piece is not claimed again" {
    var bf = try Bitfield.init(std.testing.allocator, 3);
    defer bf.deinit(std.testing.allocator);

    var tracker = try PieceTracker.init(std.testing.allocator, 3, 4, 12, &bf, 0);
    defer tracker.deinit(std.testing.allocator);

    // Complete pieces 0 and 1
    _ = tracker.claimPiece(null); // claim 0
    _ = tracker.completePiece(0, 4);
    _ = tracker.claimPiece(null); // claim 1
    _ = tracker.completePiece(1, 4);

    // Claim piece 2 (last one)
    const first_claim = tracker.claimPiece(null);
    try std.testing.expectEqual(@as(?u32, 2), first_claim);

    try std.testing.expectEqual(null, tracker.claimPiece(null));

    // Of two copies, the first one counts, also before it is complete.
    try std.testing.expect(tracker.markArrived(2));
    try std.testing.expect(!tracker.markArrived(2));
    try std.testing.expectEqual(null, tracker.claimPiece(null));

    // Lost on its way to the disk: it can be downloaded again.
    tracker.releasePiece(2);
    try std.testing.expect(!tracker.hasArrived(2));
    try std.testing.expectEqual(2, tracker.claimPiece(null));
    try std.testing.expect(tracker.markArrived(2));

    try std.testing.expect(tracker.completePiece(2, 4));
    // Duplicate completion returns false
    try std.testing.expect(!tracker.completePiece(2, 4));
    try std.testing.expect(tracker.isComplete());
}

test "wanted mask skips unwanted pieces" {
    var bf = try Bitfield.init(std.testing.allocator, 4);
    defer bf.deinit(std.testing.allocator);

    var tracker = try PieceTracker.init(std.testing.allocator, 4, 4, 16, &bf, 0);
    defer tracker.deinit(std.testing.allocator);

    // Only want pieces 0 and 3
    var wanted = try Bitfield.init(std.testing.allocator, 4);
    try wanted.set(0);
    try wanted.set(3);
    tracker.setWanted(wanted);

    const first = tracker.claimPiece(null);
    try std.testing.expectEqual(@as(?u32, 0), first);

    const second = tracker.claimPiece(null);
    try std.testing.expectEqual(@as(?u32, 3), second);

    try std.testing.expectEqual(null, tracker.claimPiece(null));

    // Complete both wanted pieces -> isComplete should be true
    _ = tracker.completePiece(0, 4);
    _ = tracker.completePiece(3, 4);
    try std.testing.expect(tracker.isComplete());

    // Even though pieces 1 and 2 are not complete
    try std.testing.expectEqual(@as(u32, 2), tracker.completedCount());
    try std.testing.expectEqual(@as(u32, 2), tracker.wantedCompletedCount());
}

test "sequential mode returns pieces in order" {
    var bf = try Bitfield.init(std.testing.allocator, 4);
    defer bf.deinit(std.testing.allocator);

    var tracker = try PieceTracker.init(std.testing.allocator, 4, 4, 16, &bf, 0);
    defer tracker.deinit(std.testing.allocator);

    tracker.setSequential(true);

    // Add high availability for piece 0, low for piece 3
    // Sequential should still pick piece 0 first (ignores availability).
    tracker.addAvailability(0);
    tracker.addAvailability(0);
    tracker.addAvailability(0);
    tracker.addAvailability(3);

    const first = tracker.claimPiece(null);
    try std.testing.expectEqual(@as(?u32, 0), first);

    const second = tracker.claimPiece(null);
    try std.testing.expectEqual(@as(?u32, 1), second);

    const third = tracker.claimPiece(null);
    try std.testing.expectEqual(@as(?u32, 2), third);

    const fourth = tracker.claimPiece(null);
    try std.testing.expectEqual(@as(?u32, 3), fourth);
}

test "sequential mode comes back to pieces that the last peer did not have" {
    var initial = try Bitfield.init(std.testing.allocator, 4);
    defer initial.deinit(std.testing.allocator);
    var tracker = try PieceTracker.init(std.testing.allocator, 4, 4, 16, &initial, 0);
    defer tracker.deinit(std.testing.allocator);
    tracker.setSequential(true);

    var partial = try Bitfield.init(std.testing.allocator, 4);
    defer partial.deinit(std.testing.allocator);
    try partial.set(2);
    try std.testing.expectEqual(@as(?u32, 2), tracker.claimPiece(&partial));
    for ([_]?u32{ 0, 1, 3, null }) |piece| try std.testing.expectEqual(piece, tracker.claimPiece(null));
}

test "sequential mode respects wanted mask" {
    var bf = try Bitfield.init(std.testing.allocator, 6);
    defer bf.deinit(std.testing.allocator);

    var tracker = try PieceTracker.init(std.testing.allocator, 6, 4, 24, &bf, 0);
    defer tracker.deinit(std.testing.allocator);

    tracker.setSequential(true);

    // Only want pieces 1, 3, 5
    var wanted = try Bitfield.init(std.testing.allocator, 6);
    try wanted.set(1);
    try wanted.set(3);
    try wanted.set(5);
    tracker.setWanted(wanted);

    const first = tracker.claimPiece(null);
    try std.testing.expectEqual(@as(?u32, 1), first);

    const second = tracker.claimPiece(null);
    try std.testing.expectEqual(@as(?u32, 3), second);

    const third = tracker.claimPiece(null);
    try std.testing.expectEqual(@as(?u32, 5), third);
}

test "isComplete with wanted mask ignores unwanted pieces" {
    var bf = try Bitfield.init(std.testing.allocator, 4);
    defer bf.deinit(std.testing.allocator);

    var tracker = try PieceTracker.init(std.testing.allocator, 4, 4, 16, &bf, 0);
    defer tracker.deinit(std.testing.allocator);

    // Want only piece 0
    var wanted = try Bitfield.init(std.testing.allocator, 4);
    try wanted.set(0);
    tracker.setWanted(wanted);

    try std.testing.expect(!tracker.isComplete());

    _ = tracker.completePiece(0, 4);
    try std.testing.expect(tracker.isComplete());

    // Pieces 1, 2, 3 are not complete but also not wanted
    try std.testing.expectEqual(@as(u32, 1), tracker.completedCount());
}

// ── BEP 21: Partial Seed Tests ─────────────────────────

test "isPartialSeed returns false without wanted mask" {
    var bf = try Bitfield.init(std.testing.allocator, 4);
    defer bf.deinit(std.testing.allocator);

    var tracker = try PieceTracker.init(std.testing.allocator, 4, 4, 16, &bf, 0);
    defer tracker.deinit(std.testing.allocator);

    // No wanted mask -- even if all pieces complete, not a partial seed
    _ = tracker.completePiece(0, 4);
    _ = tracker.completePiece(1, 4);
    _ = tracker.completePiece(2, 4);
    _ = tracker.completePiece(3, 4);
    try std.testing.expect(!tracker.isPartialSeed());
}

test "isPartialSeed returns false when wanted mask covers all pieces" {
    var bf = try Bitfield.init(std.testing.allocator, 4);
    defer bf.deinit(std.testing.allocator);

    var tracker = try PieceTracker.init(std.testing.allocator, 4, 4, 16, &bf, 0);
    defer tracker.deinit(std.testing.allocator);

    // Want all 4 pieces -- full seed, not partial
    var wanted = try Bitfield.init(std.testing.allocator, 4);
    try wanted.set(0);
    try wanted.set(1);
    try wanted.set(2);
    try wanted.set(3);
    tracker.setWanted(wanted);

    _ = tracker.completePiece(0, 4);
    _ = tracker.completePiece(1, 4);
    _ = tracker.completePiece(2, 4);
    _ = tracker.completePiece(3, 4);
    try std.testing.expect(!tracker.isPartialSeed());
}

test "isPartialSeed returns true when wanted pieces complete but torrent incomplete" {
    var bf = try Bitfield.init(std.testing.allocator, 4);
    defer bf.deinit(std.testing.allocator);

    var tracker = try PieceTracker.init(std.testing.allocator, 4, 4, 16, &bf, 0);
    defer tracker.deinit(std.testing.allocator);

    // Want only pieces 0 and 1 (selective download)
    var wanted = try Bitfield.init(std.testing.allocator, 4);
    try wanted.set(0);
    try wanted.set(1);
    tracker.setWanted(wanted);

    // Complete only the wanted pieces
    _ = tracker.completePiece(0, 4);
    try std.testing.expect(!tracker.isPartialSeed()); // not yet -- piece 1 still missing

    _ = tracker.completePiece(1, 4);
    try std.testing.expect(tracker.isPartialSeed()); // all wanted done, 2 & 3 missing

    // Also verify isComplete returns true (all wanted are done)
    try std.testing.expect(tracker.isComplete());
    // But total completion is only 2 of 4
    try std.testing.expectEqual(@as(u32, 2), tracker.completedCount());
}

test "isPartialSeed transitions to false when all pieces complete" {
    var bf = try Bitfield.init(std.testing.allocator, 4);
    defer bf.deinit(std.testing.allocator);

    var tracker = try PieceTracker.init(std.testing.allocator, 4, 4, 16, &bf, 0);
    defer tracker.deinit(std.testing.allocator);

    // Want only pieces 0 and 1
    var wanted = try Bitfield.init(std.testing.allocator, 4);
    try wanted.set(0);
    try wanted.set(1);
    tracker.setWanted(wanted);

    _ = tracker.completePiece(0, 4);
    _ = tracker.completePiece(1, 4);
    try std.testing.expect(tracker.isPartialSeed());

    // Complete remaining pieces (e.g., user changed file priorities)
    _ = tracker.completePiece(2, 4);
    _ = tracker.completePiece(3, 4);
    // Still partial seed because wanted mask only covers 2 pieces
    // but all pieces are complete, so complete.count == piece_count
    try std.testing.expect(!tracker.isPartialSeed());
}

test "wanted byte counters distinguish selected completion from full completion" {
    var bf = try Bitfield.init(std.testing.allocator, 4);
    defer bf.deinit(std.testing.allocator);

    var tracker = try PieceTracker.init(std.testing.allocator, 4, 4, 16, &bf, 0);
    defer tracker.deinit(std.testing.allocator);

    var wanted = try Bitfield.init(std.testing.allocator, 4);
    try wanted.set(0);
    try wanted.set(1);
    tracker.setWanted(wanted);

    _ = tracker.completePiece(0, 4);
    _ = tracker.completePiece(1, 4);

    try std.testing.expect(tracker.isComplete());
    try std.testing.expect(tracker.isPartialSeed());
    try std.testing.expect(!tracker.isFullComplete());
    try std.testing.expectEqual(@as(u64, 8), tracker.wantedSize());
    try std.testing.expectEqual(@as(u64, 8), tracker.wantedBytesComplete());
    try std.testing.expectEqual(@as(u64, 0), tracker.wantedBytesRemaining());
    try std.testing.expectEqual(@as(u64, 8), tracker.bytesRemaining());
}

test "wanted_completed_count cache stays consistent across complete and setWanted" {
    var bf = try Bitfield.init(std.testing.allocator, 8);
    defer bf.deinit(std.testing.allocator);

    var tracker = try PieceTracker.init(std.testing.allocator, 8, 4, 32, &bf, 0);
    defer tracker.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(u32, 0), tracker.wantedCompletedCount());
    try std.testing.expect(!tracker.isPartialSeed());

    try std.testing.expect(tracker.completePiece(0, 4));
    try std.testing.expectEqual(@as(u32, 1), tracker.wantedCompletedCount());

    var wanted = try Bitfield.init(std.testing.allocator, 8);
    try wanted.set(0);
    try wanted.set(1);
    try wanted.set(2);
    tracker.setWanted(wanted);
    try std.testing.expectEqual(@as(u32, 1), tracker.wantedCompletedCount());

    try std.testing.expect(tracker.completePiece(1, 4));
    try std.testing.expectEqual(@as(u32, 2), tracker.wantedCompletedCount());

    try std.testing.expect(tracker.completePiece(5, 4));
    try std.testing.expectEqual(@as(u32, 2), tracker.wantedCompletedCount());

    try std.testing.expect(tracker.completePiece(2, 4));
    try std.testing.expectEqual(@as(u32, 3), tracker.wantedCompletedCount());
    try std.testing.expect(tracker.isPartialSeed());

    var wider = try Bitfield.init(std.testing.allocator, 8);
    try wider.set(0);
    try wider.set(1);
    try wider.set(2);
    try wider.set(5);
    try wider.set(6);
    if (tracker.swapWanted(wider)) |old| {
        var old_mut = old;
        old_mut.deinit(std.testing.allocator);
    }
    try std.testing.expectEqual(@as(u32, 4), tracker.wantedCompletedCount());
    try std.testing.expect(!tracker.isPartialSeed());
}

test "wanted_completed_count cache initialised from initial_complete" {
    var bf = try Bitfield.init(std.testing.allocator, 8);
    defer bf.deinit(std.testing.allocator);
    try bf.set(0);
    try bf.set(2);
    try bf.set(4);

    var tracker = try PieceTracker.init(std.testing.allocator, 8, 4, 32, &bf, 12);
    defer tracker.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(u32, 3), tracker.wantedCompletedCount());
}

test "wanted_completed_count cache resets when wanted mask is removed" {
    var bf = try Bitfield.init(std.testing.allocator, 8);
    defer bf.deinit(std.testing.allocator);

    var tracker = try PieceTracker.init(std.testing.allocator, 8, 4, 32, &bf, 0);
    defer tracker.deinit(std.testing.allocator);

    var wanted = try Bitfield.init(std.testing.allocator, 8);
    try wanted.set(0);
    try wanted.set(1);
    tracker.setWanted(wanted);

    try std.testing.expect(tracker.completePiece(0, 4));
    try std.testing.expect(tracker.completePiece(1, 4));
    try std.testing.expect(tracker.completePiece(5, 4));
    try std.testing.expectEqual(@as(u32, 2), tracker.wantedCompletedCount());

    if (tracker.swapWanted(null)) |old| {
        var old_mut = old;
        old_mut.deinit(std.testing.allocator);
    }
    try std.testing.expectEqual(@as(u32, 3), tracker.wantedCompletedCount());
}

// ── completePiece clears in_progress ─────────────────────

test "completePiece clears in_progress bit" {
    var bf = try Bitfield.init(std.testing.allocator, 4);
    defer bf.deinit(std.testing.allocator);

    var tracker = try PieceTracker.init(std.testing.allocator, 4, 4, 16, &bf, 0);
    defer tracker.deinit(std.testing.allocator);

    // Step 1: claim a piece and verify it is marked in_progress
    const p0 = tracker.claimPiece(null).?;
    try std.testing.expectEqual(@as(u32, 0), p0);
    try std.testing.expect(tracker.in_progress.has(p0));
    try std.testing.expect(!tracker.complete.has(p0));

    // Step 2: complete the piece and verify in_progress is cleared
    const first_completion = tracker.completePiece(p0, 4);
    try std.testing.expect(first_completion);
    try std.testing.expect(tracker.complete.has(p0));
    try std.testing.expect(!tracker.in_progress.has(p0));

    // Step 3: verify cleared in_progress does not block scan_hint advancement.
    // Claim the next two pieces so that scan_hint advances past them.
    const p1 = tracker.claimPiece(null).?;
    try std.testing.expectEqual(@as(u32, 1), p1);
    _ = tracker.completePiece(p1, 4);

    const p2 = tracker.claimPiece(null).?;
    try std.testing.expectEqual(@as(u32, 2), p2);
    _ = tracker.completePiece(p2, 4);

    // Next claim must advance to piece 3, not revisit piece 0.
    const p3 = tracker.claimPiece(null).?;
    try std.testing.expectEqual(@as(u32, 3), p3);

    // Step 4: duplicate completion returns false (endgame dedup)
    try std.testing.expect(!tracker.completePiece(p0, 4));
}

test "completePiece in_progress count decrements correctly" {
    var bf = try Bitfield.init(std.testing.allocator, 4);
    defer bf.deinit(std.testing.allocator);

    var tracker = try PieceTracker.init(std.testing.allocator, 4, 4, 16, &bf, 0);
    defer tracker.deinit(std.testing.allocator);

    // Initially no pieces in progress
    try std.testing.expectEqual(@as(u32, 0), tracker.in_progress.count);

    // Claim two pieces
    _ = tracker.claimPiece(null); // piece 0
    _ = tracker.claimPiece(null); // piece 1
    try std.testing.expectEqual(@as(u32, 2), tracker.in_progress.count);

    // Complete piece 0 -- count should drop to 1
    _ = tracker.completePiece(0, 4);
    try std.testing.expectEqual(@as(u32, 1), tracker.in_progress.count);
    try std.testing.expect(!tracker.in_progress.has(0));
    try std.testing.expect(tracker.in_progress.has(1));

    // Complete piece 1 -- count should drop to 0
    _ = tracker.completePiece(1, 4);
    try std.testing.expectEqual(@as(u32, 0), tracker.in_progress.count);
}

test "claimSpecificPiece claims adjacent pieces for contiguous runs" {
    var bf = try Bitfield.init(std.testing.allocator, 8);
    defer bf.deinit(std.testing.allocator);

    var tracker = try PieceTracker.init(std.testing.allocator, 8, 256, 2048, &bf, 0);
    defer tracker.deinit(std.testing.allocator);

    // Claim piece 0 normally
    const p0 = tracker.claimPiece(null);
    try std.testing.expectEqual(@as(?u32, 0), p0);

    // Claim adjacent pieces specifically for a contiguous run
    try std.testing.expect(tracker.claimSpecificPiece(1));
    try std.testing.expect(tracker.claimSpecificPiece(2));
    try std.testing.expect(tracker.claimSpecificPiece(3));

    // All four should be in-progress
    try std.testing.expectEqual(@as(u32, 4), tracker.in_progress.count);

    // Can't claim already in-progress pieces
    try std.testing.expect(!tracker.claimSpecificPiece(0));
    try std.testing.expect(!tracker.claimSpecificPiece(1));

    // Can't claim out-of-bounds
    try std.testing.expect(!tracker.claimSpecificPiece(8));

    // Complete piece 2 and verify it can't be claimed again
    _ = tracker.completePiece(2, 256);
    try std.testing.expect(!tracker.claimSpecificPiece(2));

    // Release piece 3 and verify it can be claimed again
    tracker.releasePiece(3);
    try std.testing.expect(tracker.claimSpecificPiece(3));
}

test "preferred pieces are claimed before the others" {
    const allocator = std.testing.allocator;
    var empty = try Bitfield.init(allocator, 6);
    defer empty.deinit(allocator);
    var tracker = try PieceTracker.init(allocator, 6, 4, 24, &empty, 0);
    defer tracker.deinit(allocator);
    tracker.setSequential(true);
    allocator.free(tracker.swapPreferred(try allocator.dupe(u32, &.{ 5, 3 })));

    for ([_]u32{ 5, 3, 0, 1, 2, 4 }) |expected| {
        try std.testing.expectEqual(expected, tracker.claimPiece(null));
    }

    // A piece that failed goes back to the front.
    tracker.releasePiece(3);
    try std.testing.expectEqual(3, tracker.claimPiece(null));
}

test "bitfield inventory matches scalar counts and caches at group boundaries" {
    const a = std.testing.allocator;
    const max = std.math.maxInt(u16);
    var rng = std.Random.DefaultPrng.init(731);
    for ([_]u32{ 0, 1, 15, 16, 17, 31, 32, 33, 65 }) |count| {
        var empty = try Bitfield.init(a, count);
        defer empty.deinit(a);
        var tracker = try PieceTracker.init(a, count, 1, count, &empty, 0);
        defer tracker.deinit(a);
        for ([_]u32{ count -| 1, count, count + 1 }) |peer_count| {
            var peer = try Bitfield.init(a, peer_count);
            defer peer.deinit(a);
            rng.random().bytes(peer.bits);
            for ([_]u16{ 0, 1, 17, max }) |base| {
                for ([_]bool{ false, true }) |add| {
                    @memset(tracker.availability, base);
                    tracker.min_availability = base;
                    tracker.distributed_copies = 1.5;
                    if (add) tracker.addBitfieldAvailability(&peer) else tracker.removeBitfieldAvailability(&peer);
                    var changed = false;
                    var minimum: u16 = base;
                    for (tracker.availability, 0..) |actual, index| {
                        const delta = @as(u16, @intFromBool(peer.has(@intCast(index))));
                        const expected = if (add) base +| delta else base -| delta;
                        try std.testing.expectEqual(expected, actual);
                        changed = changed or expected != base;
                        minimum = @min(minimum, expected);
                    }
                    try std.testing.expectEqual(minimum, tracker.min_availability);
                    try std.testing.expectEqual(changed, tracker.distributed_copies == null);
                }
            }
        }
    }
}

test "rarest-first mask respects partial bytes and leaves a skipped piece for another peer" {
    const a = std.testing.allocator;
    var empty = try Bitfield.init(a, 35);
    defer empty.deinit(a);
    var tracker = try PieceTracker.init(a, 35, 1, 35, &empty, 0);
    defer tracker.deinit(a);
    var wanted = try Bitfield.init(a, 35);
    for ([_]u32{ 0, 7, 9, 16, 17, 34 }) |index| try wanted.set(index);
    tracker.setWanted(wanted);
    var allowed = try Bitfield.init(a, 17);
    defer allowed.deinit(a);
    for ([_]u32{ 1, 7, 9, 16 }) |index| try allowed.set(index);
    allowed.bits[2] = 255; // Flags outside piece_count must be ignored.
    tracker.setCheckable(&allowed);
    var peer = try Bitfield.init(a, 35);
    defer peer.deinit(a);
    try peer.set(16);
    try std.testing.expectEqual(@as(?u32, 16), tracker.claimPiece(&peer));
    try std.testing.expectEqual(@as(?u32, 7), tracker.claimPiece(null));
    try std.testing.expectEqual(@as(?u32, 9), tracker.claimPiece(null));
    try std.testing.expectEqual(@as(?u32, null), tracker.claimPiece(null));
}

fn refMayClaim(
    complete: Bitfield,
    wanted: ?Bitfield,
    checkable: ?*const Bitfield,
    index: u32,
) bool {
    if (complete.has(index)) return false;
    if (wanted) |w| {
        if (!w.has(index)) return false;
    }
    if (checkable) |c| {
        if (!c.has(index)) return false;
    }
    return true;
}

fn refClaimSequential(
    piece_count: u32,
    complete: Bitfield,
    in_progress: *Bitfield,
    wanted: ?Bitfield,
    checkable: ?*const Bitfield,
    scan_hint: *u32,
    peer_has: ?*const Bitfield,
) ?u32 {
    var index: u32 = scan_hint.*;
    var skipped: ?u32 = null;
    while (index < piece_count) : (index += 1) {
        if (!refMayClaim(complete, wanted, checkable, index)) continue;
        if (in_progress.has(index)) continue;

        if (peer_has) |bf| {
            if (!bf.has(index)) {
                if (skipped == null) skipped = index;
                continue;
            }
        }

        in_progress.set(index) catch unreachable;
        if (skipped) |first| {
            scan_hint.* = first;
            return index;
        }
        var next = index + 1;
        while (next < piece_count and
            (!refMayClaim(complete, wanted, checkable, next) or in_progress.has(next) or complete.has(next))) : (next += 1)
        {}
        scan_hint.* = next;
        return index;
    }
    return null;
}

fn refCountCompleteInRange(complete: Bitfield, start: u32, end_exclusive: u32) u32 {
    var count: u32 = 0;
    var idx = start;
    while (idx < end_exclusive) : (idx += 1) {
        if (complete.has(idx)) count += 1;
    }
    return count;
}

fn refCountIntersection(a: Bitfield, b: Bitfield) u32 {
    const limit = @min(a.piece_count, b.piece_count);
    var count: u32 = 0;
    var i: u32 = 0;
    while (i < limit) : (i += 1) {
        if (a.has(i) and b.has(i)) count += 1;
    }
    return count;
}

fn testDirtySpareBits(bf: *Bitfield) void {
    const rem = bf.piece_count % 8;
    if (rem != 0 and bf.bits.len > 0) {
        const valid: u8 = @as(u8, 0xFF) << @intCast(8 - rem);
        bf.bits[bf.bits.len - 1] |= ~valid;
    }
}

test "sequential claim matches the scalar reference with masks, peers, and hints" {
    const allocator = std.testing.allocator;
    const piece_counts = [_]u32{ 0, 1, 7, 8, 9, 15, 16, 17, 63, 64, 65, 130 };
    for (piece_counts) |count| {
        for (0..4) |seed| {
            var prng = std.Random.DefaultPrng.init(0x1000_0000 + @as(u64, count) * 100 + seed);
            const rng = prng.random();

            var complete = try Bitfield.init(allocator, count);
            defer complete.deinit(allocator);
            for (0..count) |idx| {
                if (rng.uintLessThan(u8, 100) < 35) try complete.set(@intCast(idx));
            }
            testDirtySpareBits(&complete);

            var tracker = try PieceTracker.init(allocator, count, 1, count, &complete, 0);
            defer tracker.deinit(allocator);
            tracker.setSequential(true);
            testDirtySpareBits(&tracker.complete);

            for (0..count) |idx| {
                if (rng.uintLessThan(u8, 100) < 20) try tracker.in_progress.set(@intCast(idx));
            }

            if (seed % 2 == 0) {
                var wanted = try Bitfield.init(allocator, count);
                for (0..count) |idx| {
                    if (rng.uintLessThan(u8, 100) < 55) try wanted.set(@intCast(idx));
                }
                testDirtySpareBits(&wanted);
                tracker.setWanted(wanted);
            }

            var allowed_opt: ?Bitfield = null;
            defer if (allowed_opt) |*allowed| allowed.deinit(allocator);
            if (seed % 3 == 1) {
                const allowed_count = if (count >= 3) count - 2 else count;
                var allowed = try Bitfield.init(allocator, allowed_count);
                for (0..allowed_count) |idx| {
                    if (rng.uintLessThan(u8, 100) < 60) try allowed.set(@intCast(idx));
                }
                testDirtySpareBits(&allowed);
                allowed_opt = allowed;
            }
            if (allowed_opt) |*allowed| tracker.setCheckable(allowed) else tracker.setCheckable(null);

            tracker.scan_hint = if (count == 0) 0 else rng.uintLessThan(u32, count + 1);
            var ref_hint = tracker.scan_hint;
            var ref_in_progress = try Bitfield.init(allocator, count);
            defer ref_in_progress.deinit(allocator);
            @memcpy(ref_in_progress.bits, tracker.in_progress.bits);
            ref_in_progress.count = tracker.in_progress.count;

            var peer0 = try Bitfield.init(allocator, count);
            defer peer0.deinit(allocator);
            for (0..count) |idx| {
                if (rng.uintLessThan(u8, 100) < 40) try peer0.set(@intCast(idx));
            }
            testDirtySpareBits(&peer0);

            const smaller_count = if (count > 0) count - 1 else 0;
            var peer1 = try Bitfield.init(allocator, smaller_count);
            defer peer1.deinit(allocator);
            for (0..smaller_count) |idx| {
                if (rng.uintLessThan(u8, 100) < 50) try peer1.set(@intCast(idx));
            }
            testDirtySpareBits(&peer1);

            const larger_count = count + 5;
            var peer2 = try Bitfield.init(allocator, larger_count);
            defer peer2.deinit(allocator);
            for (0..larger_count) |idx| {
                if (rng.uintLessThan(u8, 100) < 30) try peer2.set(@intCast(idx));
            }
            testDirtySpareBits(&peer2);

            const peer_variants = [_]?*const Bitfield{ &peer0, &peer1, &peer2, null };
            for (0..count + 2) |step| {
                const peer = peer_variants[step % peer_variants.len];
                const expected = refClaimSequential(
                    count,
                    tracker.complete,
                    &ref_in_progress,
                    tracker.wanted,
                    tracker.checkable,
                    &ref_hint,
                    peer,
                );
                const actual = tracker.claimPiece(peer);
                try std.testing.expectEqual(expected, actual);
                try std.testing.expectEqual(ref_hint, tracker.scan_hint);
                try std.testing.expectEqualSlices(u8, ref_in_progress.bits, tracker.in_progress.bits);
                try std.testing.expectEqual(ref_in_progress.count, tracker.in_progress.count);
            }

            // countCompleteInRange and wanted completion match scalar scans,
            // including dirty spare bits and out-of-range bounds.
            for ([_]u32{ 0, 1, 7, 8, 15, 16, 63, 64, count -| 1, count, count + 1 }) |start| {
                for ([_]u32{ 0, 1, 7, 8, 15, 16, 63, 64, count -| 1, count, count + 1 }) |end| {
                    try std.testing.expectEqual(
                        refCountCompleteInRange(tracker.complete, start, end),
                        tracker.countCompleteInRange(start, end),
                    );
                }
            }
            const expected_wanted_complete = if (tracker.wanted) |w|
                refCountIntersection(tracker.complete, w)
            else
                tracker.complete.count;
            try std.testing.expectEqual(expected_wanted_complete, tracker.wantedCompletedCount());
            try std.testing.expectEqual(expected_wanted_complete, tracker.computeWantedCompletedCount());
        }
    }
}
