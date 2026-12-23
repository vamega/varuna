# Bugs found by the whole-daemon simulation: queueing, folders, lost requests

Follow-up of `2026-12-23-simulation-bugs.md`.

## What changed and why
- **Queueing stopped and started torrents.** There were four causes (`src/daemon/queue_manager.zig`):
  - A torrent that was checked or fetched its metadata gave its slot away, so another one started, and one of them was stopped again. Every torrent that runs or prepares to run holds its slot now.
  - A finished torrent that was queued counted as a download. Once started it became an upload, went over that limit, and was queued again. `TorrentSession.isFinished` now decides, also before the torrent is loaded.
  - After a restart each torrent was in the queue twice: once from the database and once from its restore. It took two slots, so the limits were halved.
  - A torrent whose files move gave its slot away and took it back at the end. It keeps it now.
  - `enforce` first decides who has a slot, from the order of the queue alone, and then starts only what fits next to the torrents that still run.
- **A `files` list with one entry lost its folder.** It always means a folder now (BEP 3, libtorrent, qBittorrent). Files that exist are not moved. If the new place is empty and the old one has a file of the right size, the daemon logs both paths and forgets its saved pieces, because it would otherwise seed zeros (`checkFileWithoutFolder`).
- **Blocks stayed claimed when their request could not be queued.** `submitPendingSend` cannot fail any more, but there can still be no memory or no free buffer for the message, and uTP can refuse it. `releaseUnsentRequests` gives the blocks back. A uTP flush that fails is no longer an error for the caller, because the data is in the stream and is sent later.
- **No "completed" announce when a download ended during a recheck.** The recheck set the state to seeding itself. It now leaves that to `checkSeedTransition` if pieces were downloaded meanwhile.
- **A web seed piece that the hasher refuses** was fixed on another branch at the same time. The test for it is from here.

## What was learned
- The simulator did not show the double entries at first: they looked like the first two causes. It took a run with those fixed.
- With at most five torrents, the default limits of five never apply. Test queueing with limits of two.
- The simulator does not show the folder bug. The tests are in `src/storage/manifest.zig`, `tests/disk_failure_test.zig` and `zig build test-api-compat`.

## Remaining
- A torrent that is resumed ahead of a running one waits in the queue until the next pass, up to 5 s.
- When queueing is turned off, torrents that are queued stay queued.
- `scheduleWantedCompletionAnnounce` drops the "completed" event if another announce is in flight.
- Simulation seed 1027 leaks 256 KB when the daemon stops half a second after a torrent was added. It did so before these changes.

Tests: `src/daemon/queue_manager.zig`, `tests/disk_failure_test.zig`, `tests/peer_rules_test.zig`. Ten seeded bugs in `tests/mutants.zon`.
