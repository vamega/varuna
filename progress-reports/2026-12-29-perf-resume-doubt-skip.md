# Skip redundant resume-doubt saves

## What changed and why

`TorrentSession.saveDoubt()` ran on every periodic `persistNewCompletions()` tick while a torrent was active. Even when the pending durability list, unverified bitfield and startup recheck flag had not changed, it allocated a full bitfield, built the doubt mask and submitted an SQLite `UPDATE torrents SET unverified_pieces = ?`.

- `TorrentContext` now has `pending_resume_gen: u64`, incremented when `pending_resume_durability` is appended to or drained by `finishTorrentSync`, and reset when the torrent context is removed. It also has a unique `context_epoch` per `addTorrentContext` call so a reused `TorrentId` is still a different context.
- `TorrentSession` tracks `doubt_dirty`, the last successfully saved torrent id, context epoch, pending generation, and recheck flag. `saveDoubt()` does nothing while the torrent is unstored or has no store writer, returns in O(1) when all saved indicators still match, and only marks the state clean after `savePatchOk()` succeeds; rejected submissions (`StoreBacklogFull`) leave it dirty for the next tick.
- The doubt mask is built in a 4096-byte stack buffer for torrents up to 32768 pieces, matching `Bitfield.set` MSB-first bit order; only larger torrents allocate a heap `Bitfield`.
- Every mutation of `unverified_pieces`, `startup_recheck_requested` or `doubt_saved` marks `doubt_dirty`, including restore, recheck completion, `noteUnverified`, `noteSynced`, disk errors and session-manager forced rechecks.

## What was learned

The saved doubt state can be identified exactly without a full bitfield comparison because the pending list is mutated in only two places and gets a monotonic generation, while the unverified bitfield and recheck flag only change through tracked session mutations. The stack buffer also covers typical torrents (up to 32768 pieces) without allocation.

## Remaining issues or follow-up

`saveCheckedPieces()` still ignores a failed `.pieces_checked` save result; that is pre-existing behavior outside this change. No follow-up required for the periodic doubt-save path.

## Key code references

- `src/io/types.zig`: `TorrentContext.pending_resume_gen`
- `src/io/event_loop.zig`: `finishTorrentSync`, `markPieceAwaitingDurability`, `removeTorrent`
- `src/daemon/torrent_session.zig`: `TorrentSession.saveDoubt`, `savePatchOk`, doubt dirty tracking and unit tests
- `src/daemon/torrent_restorer.zig`: restore dirty marking
- `src/daemon/session_manager.zig`: forced recheck dirty marking
