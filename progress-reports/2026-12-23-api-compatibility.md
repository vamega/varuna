# WebAPI Compatibility

## What Changed

- `zig build test-api-compat` drives varuna and qBittorrent 5.1.4 with the same client and fails on any difference that is not on its list (`src/automation/api_compat.zig:28`, `scripts/api_compat_client.py`). The first run found 339 differences.
- A request body is parsed once, by its content type (`src/rpc/params.zig`). Before, text inside an uploaded torrent file could choose the save path.
- Replies carry text that is not valid UTF-8 as text (`src/rpc/json_body.zig`). Before, it became a list of numbers.
- One function applies a request to a list of torrents (`src/rpc/handlers.zig:497`). It skips unknown torrents, as qBittorrent does.
- The options of `torrents/add` take effect before the torrent starts (`src/daemon/session_manager.zig:40`).
- State names, share limits, trackers and other fields match (`src/rpc/compat.zig:18`). A stopped torrent can be rechecked and stays stopped.
- `sync/maindata` reports removed categories, tags and trackers, and the real free space (`src/rpc/sync.zig:54`).
- `setLocation` starts a move and commits it (`src/daemon/session_manager.zig`, `setLocation`). A move no longer fails on a missing file (`src/storage/move_job.zig`).
- A GET can no longer change torrents (`src/rpc/handlers.zig:256`).
- `src/rpc/` uses `src/net/http_text.zig`. Parameter names are decoded, and one malformed escape leaves the whole name or value as it is, as qBittorrent does (`src/rpc/params.zig`). A bad or conflicting Content-Length gives 400. A request without headers no longer crashes the daemon; it needed no login. Every error reply of the server itself closes the connection; before, a bad request on a kept connection was answered again and again (`src/rpc/server.zig`).
- A move that ends halfway puts the torrent in the `error` state. `error_msg` says how many files moved, and a resume rechecks first (`src/daemon/session_manager.zig`, `endMoveJob`).
- The start worker collects its results in `Started`, and the main thread adopts them (`src/daemon/torrent_session.zig`, `Started`). Before, it wrote the metainfo, trackers, category and limits while the API read them.

The decisions about versions, `setLocation` and free space are in `DECISIONS.md`.

## What Was Learned

- The two programs must both be observed. The source of qBittorrent and its documentation disagree with its replies in several places, such as `priority` without queueing.
- `std.hash.autoHashStrat` with `.Deep` follows only one level of slices. A list of strings needs `.DeepRecursive`, or the hash depends on addresses.
- The start worker held the mutex of its session while it created files, so `sync/maindata`, and with it every peer, waited. The slowest reply after an add, in a debug build on NVMe:

  | Torrent | Before | After |
  | --- | --- | --- |
  | 1 file of 100 GB | 82 ms | 3 ms |
  | 5,000 files of 1 MB | 183 ms | 17 ms |
  | 50,000 files of 4 kB | 2,489 ms | 11 ms |
- qBittorrent 5.1.4 crashes on a request with `Accept-Encoding: identity`, which the HTTP client of Python sends by default.
- qBittorrent delays a reannounce until the minimum interval of the tracker has passed, so the test tracker sends a short one.

## Verified

On Linux x86_64: `zig build test`, `test-swarm` and `test-api-compat` pass. The five regression tests that the check cannot replace fail when their fixes are reverted. So do the later tests for the start worker, form decoding, a request without headers and a bad Content-Length. One comparison with qBittorrent 5.3.1 showed 31 more differences, listed in `docs/api-compatibility.md`.

## Remaining

- `torrents/add` parses the metainfo on the event loop: 20 to 34 ms for the first torrent above, and 3 to 5 s for the third (debug build).
- For a parameter that is given twice, varuna uses the first value and qBittorrent the last. In a query, qBittorrent 5.1.4 turns some malformed escapes into other bytes; varuna keeps them as text.

- Sonarr, Radarr and qui were not run, only requests in their form.
- An announce is lost when the tracker closed the pooled connection and sent no `Connection: close` (`src/io/http_executor.zig:975`). The test tracker sends that header, so the check does not show this.
- Magnet links never fetch their metadata, and deleting a torrent waits for an unanswered announce. Both are outside `src/rpc/`.
- After a restart the daemon does not restore its torrents.
