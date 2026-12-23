# WebAPI Compatibility

## What Changed

- `zig build test-api-compat` drives varuna and qBittorrent 5.1.4 with the same client and fails on any difference that is not on its list (`src/automation/api_compat.zig:28`, `scripts/api_compat_client.py`). The first run found 339 differences.
- A request body is parsed once, by its content type (`src/rpc/params.zig`). Before, text inside an uploaded torrent file could choose the save path.
- Replies carry text that is not valid UTF-8 as text (`src/rpc/json_body.zig`). Before, it became a list of numbers.
- One function applies a request to a list of torrents (`src/rpc/handlers.zig:497`). It skips unknown torrents, as qBittorrent does.
- The options of `torrents/add` take effect before the torrent starts (`src/daemon/session_manager.zig:40`).
- State names, share limits, trackers and other fields match (`src/rpc/compat.zig:18`). A stopped torrent can be rechecked and stays stopped.
- `sync/maindata` reports removed categories, tags and trackers, and the real free space (`src/rpc/sync.zig:54`).
- `setLocation` starts a move and commits it (`src/daemon/session_manager.zig:1608`). A move no longer fails on a missing file (`src/storage/move_job.zig`).
- A GET can no longer change torrents (`src/rpc/handlers.zig:256`).

The decisions about versions, `setLocation` and free space are in `DECISIONS.md`.

## What Was Learned

- The two programs must both be observed. The source of qBittorrent and its documentation disagree with its replies in several places, such as `priority` without queueing.
- `std.hash.autoHashStrat` with `.Deep` follows only one level of slices. A list of strings needs `.DeepRecursive`, or the hash depends on addresses.
- qBittorrent delays a reannounce until the minimum interval of the tracker has passed, so the test tracker sends a short one.

## Verified

On Linux x86_64: `zig build test`, `test-swarm` and `test-api-compat` pass. The five regression tests that the check cannot replace fail when their fixes are reverted. One comparison with qBittorrent 5.3.1 showed 31 more differences, listed in `docs/api-compatibility.md`.

## Remaining

- Sonarr, Radarr and qui were not run, only requests in their form.
- An announce is lost when the tracker closed the pooled connection and sent no `Connection: close` (`src/io/http_executor.zig:1354`). The test tracker sends that header, so the check does not show this.
- Magnet links never fetch their metadata, and deleting a torrent waits for an unanswered announce. Both are outside `src/rpc/`.
- After a restart the daemon does not restore its torrents.
