# Torrents Survive a Restart

A restarted daemon knew none of its torrents. Now they come back with everything the user set.

## What Changed

- `src/storage/torrent_store.zig` holds each torrent in one row. A list of changes is one transaction. `src/storage/schema.zig` gives the database a version: older ones are upgraded, newer ones are refused.
- `src/storage/torrent_store_writer.zig` is the only thread that writes. The event loop queues a change and gets a ticket.
- `src/daemon/torrent_restorer.zig` reads and parses torrents on its own thread. `SessionManager.tickRestore` (`src/daemon/session_manager.zig`) adopts them in slices of 5 ms.
- Files are deleted (`startDeletionLocked`) or moved (`startSavedMove`) only after the ticket is saved. An unfinished deletion or move is repeated at the next start.
- `TorrentSession.checkFiles` (`src/daemon/torrent_session.zig`) stops a torrent whose files are missing, and creates nothing. This error is not saved, so the next start tries again.
- `saveDoubt` saves disk errors and the pieces that are not synced yet. Only those are read again after a restart.
- A torrent that is complete when it starts announces `started`, not `completed`. Otherwise each restart would count as a download of every seed.
- Magnet links come back too, and get DHT peers. The metainfo is saved as soon as a link has its metadata.
- A torrent that is added starts without pieces, whatever an old database says. If one of its files exists, a check reads them, as libtorrent does.
- A pause syncs the last pieces after the torrent left the event loop (`EventLoop.startLastSync`) and then records them. An exit syncs in its drain. `POST /api/v2/app/shutdown` skipped that drain and no longer does. If the sync fails or is cut short, the pieces are saved as doubtful and read again.
- A move first looks for all files. A move that was given up is forgotten. A deletion spares files that another torrent has, and waits for its disk.
- On a full disk, files are deleted before the removal is saved. A kill at that moment brings the torrent back with an error.
- The daemon does not start without a place for its database, or if it cannot read categories, tags or bans.
- The torrent list needs less memory for each request. It failed above about 3,700 torrents.
- `SqliteBackend` resets each cached statement. One that was left open blocked later writes. Failed writes are now logged with the reason, about once a minute.

## Measured

5,000 seeds of 1,500 pieces, ReleaseFast, on a machine with a load of about 20. The API answers after 0.1 s. All torrents seed after 14.5 s with a cold database, and after 6.9 s from the page cache. The slowest `app/version` request took 476 ms cold and 63 ms cached.

## Tests

- `zig build test-torrent-store` ends the daemon at every database write and at every pass of the main loop during an add, a move and a removal.
- `zig build test-restart-e2e` stops real daemons with SIGTERM and SIGKILL in the middle of a download.
- `tests/mutants.zon` has the bugs that were used to check the tests. Later safety checks had hidden two of the first ones, so the tests no longer noticed them. They have their own tests now.
- The whole-daemon simulator ran 160 seeds with this branch in a copy that was changed to load torrents by itself. 156 passed. In the other four the model was wrong: two deletions got no answer before the exit, one request was still on its way, and one torrent was added while its files were being deleted, which is refused with 409.

## What Was Learned

- The daemon allocates disk space for a file when it starts, also for a sparse file that is complete. A measurement with sparse files filled the disk of the test machine.
- A test that fails is not proof until the reason was read. The first version of the list test failed because it had no event loop.

- During an exit the daemon asked for more pieces and threw away each one that arrived, until its 10 s were over: 77 MB for a torrent of 30 MB (`completePieceDownload` in `src/io/peer_policy.zig`). Now it saves what is on its way and asks for nothing. Only the transfer with a real qBittorrent showed this.

## Remaining

- First announces are spread only by the pace of the restore, so 5,000 torrents announce within about 7 to 15 seconds. A tracker gets one request until it answers, and then up to 8 (UDP) or 3 (HTTP) at a time. A dead one holds up only its own torrents (`src/io/request_queue.zig`).
- A move to free space on a full disk waits until its plan can be saved.
- The torrent list reaches the 64 MiB limit of a request somewhere between 6,000 and 10,000 torrents.
- One row for each finished piece makes the database large: 672 MiB for the 5,000 torrents.
- `queue_positions` and `info_hash_v2` are no longer used by the daemon.
- AGENTS.md still describes the shared `ResumeDb` connection, which is gone.
- A qBittorrent that is downloading often shows no interest in a restarted seed that connects to it (`test-qbittorrent -- seed-restart`). It happens on `integration` as well (5 of 6 runs there). The cause is unknown.
