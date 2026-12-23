# Files that are skipped and wanted again

## What changed and why
- The piece hashes were freed when all *wanted* pieces were complete. A file that was wanted later could then not be verified, so it was downloaded over and over. They are now freed only when every piece is on disk and no recheck runs (`peer_policy.onPieceVerifiedAndPersisted`).
- `Session.zeroPieceHash` is gone. It overwrote the hash of each finished piece, which freed no memory. A recheck in the middle of a download then rejected those pieces. They were downloaded again, failed against the zeros, and the honest peer was banned. No skipped file was needed for that.
- `TorrentSession.checkSeedTransition` also goes from seeding back to downloading, and asks the tracker for peers.
- `disk_io.startPieceWrite` skipped files without a handle and still claimed the piece. It now stops the torrent with an error.

## What was learned
- The daemon opens and allocates every file, also a skipped one. So a piece shared by a wanted and a skipped file is stored whole, and no part file is needed. The price is that skipping a file does not save disk space.
- The missing handle could not happen in the daemon: only tests use `PieceStore.initWithPriorities`. The old Known Issue was wrong about that.

## Remaining
- Pieces that finish while a recheck runs may be marked missing and downloaded again.
- Not allocating skipped files needs a part file for the shared pieces.

Tests: `tests/skipped_files_test.zig`. On every pass it compares each claimed piece with the disk and checks that nobody is banned.
