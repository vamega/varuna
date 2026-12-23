# Bugs found by the whole-daemon simulation: removed torrents, rechecks, chokes

## What changed and why
- **Blocks of a removed torrent joined the next one.** `removeTorrent` left partly downloaded pieces in `downloading_pieces`, keyed by torrent id and piece. The id was given out again, so the next torrent added its own blocks to them, failed the hash, and banned honest peers.
  - `removeTorrent` now drops those pieces (`EventLoop.discardDownloadingPieces`). It also frees the web seed manager, which leaked, and clears `complete_pieces`, which pointed into the freed piece tracker.
  - A torrent id is now an index (20 bits) plus a generation (12 bits), and is never given out twice (`types.TorrentId`). A slot whose generations are used up stays empty. Before, `takeFreeTorrentId` had to know every kind of work that may be open, and it missed one.
  - Peer slots have a count too (`EventLoop.slot_generations`). A late hash result changed the trust of the next peer in the slot, and a late block read was sent to it.
- **A recheck undid pieces that were downloaded while it ran.** The result of the recheck replaced the list of complete pieces, also for pieces that it had read before they were written. `AsyncRecheck.notePieceWritten` now records them, and they count as complete. The other cause, hashes overwritten with zeros, was fixed in `2026-12-23-skipped-files.md`. That alone makes simulation seeds 149 and 366 pass. No seed tried so far needs `notePieceWritten`; the tests in `tests/disk_failure_test.zig` do.
  - `persistNewCompletions` does not save a piece that a recheck has found broken since it was written.
- **A peer that chokes us kept its piece.** Its requests were dropped, but it still counted in the fair share of blocks and as one of the three peers of the piece. Peers that had done their share waited, and nothing woke them.
  - The peer now leaves the piece (`peer_policy.leaveCurrentPiece`). Waiting peers get work again when another peer leaves (`refillWaitingPeers`). Pieces that all peers left are finished before new ones are started (`resumeAbandonedPiece`). varuna has no fast extension, so a choke always drops all requests, as in libtorrent.

## What was learned
- A number that is used again needs a check in every place that keeps it. A number that is never used again needs none.
- A recheck started at startup has torrent id 0. Match rechecks by session, not by id.

## Remaining
- `web_seed_handler.submitPiecesToHasher` skips a piece on an error without moving on in the buffer or releasing the piece. Found by reading, not reproduced.
- Blocks stay claimed if their request cannot be queued.
- A download that ends during a recheck goes to seeding without a "completed" announce.
- Still open from the simulation: queueing that stops and starts torrents, and the folder of a torrent whose `files` list has one entry.

Tests: `tests/peer_rules_test.zig`, `tests/disk_failure_test.zig`. Seven seeded bugs in `tests/mutants.zon`.
