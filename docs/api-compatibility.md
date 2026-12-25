# qBittorrent WebAPI Compatibility

Varuna implements a subset of the [qBittorrent WebAPI v2](https://github.com/qbittorrent/qBittorrent/wiki/WebUI-API-(qBittorrent-5.0)) for compatibility with WebUI clients such as [qui](https://github.com/autobrr/qui) and Flood.

This document tracks which endpoints are implemented, which return placeholder data, and which are explicitly unsupported.

See the [native API use cases](native-api.md) for richer workflows and
[deferred port forwarding](future-features.md#native-management-and-optional-port-forwarding) for UPnP.

## What Was Tested

`zig build test-api-compat` starts varuna and `qbittorrent-nox`, drives both with the same client, and compares what the client sees. Run it in `nix develop .#performance-tools`; without `qbittorrent-nox` or the Python library it prints `SKIPPED`. Nothing leaves the loopback interface.

- Last run against qBittorrent 5.1.4 (WebAPI 2.11.4) with `qbittorrent-api` 2025.11.1. varuna reports the same two versions.
- The client is `scripts/api_compat_client.py`. It uses the library, plus plain requests in the form that Sonarr, Radarr and qui send. Those three programs themselves were not run.
- No torrent has peers in this check, so it does not compare speeds, peer lists, or the change from download to seed. `zig build test-swarm` moves real data.

### Accepted differences

The list is in `src/automation/api_compat.zig`. Any other difference fails the check, except fields that only varuna has. In short:

- Preferences for features that varuna lacks are missing. Some defaults differ.
- Alternative speed limits give 501.
- `connection_status` is `connected` whenever the event loop runs. varuna does not test whether peers can reach it.
- `priority` is 0 while queueing is off, and seeds have a place in the queue.
- `downloaded`, and `ratio` with it, includes data that was on disk already.
- `time_active` includes the time that a torrent was stopped.
- The `eta` of a seed does not predict its share limit.
- There is no limit on inactive seeding.
- `setLocation` to a directory that cannot be created gives 200, and the daemon logs the error.
- If a move ends halfway, the torrent gets the state `error`, and `error_msg` says how many files moved. `start` moves the rest, `setLocation` to the old folder undoes the move, and any other folder gives 409. Only varuna has this field, so the check ignores it.

### Not in the check

- One `torrents/add` request adds its torrents a few at a time. It adds all of them, also when the client leaves early.
- After a start, a `POST` that changes a torrent of the last run waits until that torrent is restored, and one for `all` until all are.
- `contentLayout`, `autoTMM`, `inactiveSeedingTimeLimit`, `stopCondition` and `cookie` of `torrents/add` are ignored.
- The first start of an added torrent looks for its files. If some are there, all of the torrent is checked before it downloads or seeds.
- `skip_checking=true` in `torrents/add` skips that check, as in qBittorrent. The torrent is complete at once, and each piece is checked before the first part of it is sent. A wrong piece is never sent: all of the torrent is then checked, and what is missing is downloaded. If a file is missing or too short, the usual check runs instead. Magnet links ignore the parameter, and so do v2 torrents without the hashes of their pieces.
- `torrents/delete` gives 409 while the files of the torrent are moving.
- A saved torrent that this version cannot load is in the `error` state, and `error_msg` says why. A request to start, check or change it gives 409 `TorrentUnloadable`, except with `hashes=all`, which skips it. Only `torrents/delete` and the queue take it. `deleteFiles` leaves its files if varuna does not know for sure which they are.
- `torrents/add` works at once after a `torrents/delete` with `deleteFiles`. The new torrent has the state `checkingDL` until the old files are gone, and only then uses the disk. It also waits if it is another torrent with files in the same folder. qBittorrent does not wait.
- A magnet link that fetches its metadata. `zig build test-magnets` downloads from magnet links, also from and to qBittorrent.
- qBittorrent 5.3.1 (WebAPI 2.16) was compared once. It differs further: a login gives 204, a wrong password 401, a duplicate torrent 409, and there are new fields for tracker errors and share limit actions.

## Implemented Endpoints

### Auth
| Endpoint | Status |
|---|---|
| `POST /api/v2/auth/login` | Full |
| `GET /api/v2/auth/logout` | Full |

### App
| Endpoint | Status |
|---|---|
| `GET /api/v2/app/webapiVersion` | Full (returns `2.11.4` as plain text) |
| `GET /api/v2/app/version` | Full (returns `v5.1.4`) |
| `GET /api/v2/app/buildInfo` | Full |
| `GET /api/v2/app/preferences` | Full (40+ fields) |
| `POST /api/v2/app/setPreferences` | Full (form + JSON) |
| `GET /api/v2/app/defaultSavePath` | Full |
| `POST /api/v2/app/shutdown` | Full (optional `timeout` param) |

### Transfer
| Endpoint | Status |
|---|---|
| `GET /api/v2/transfer/info` | Full (real DHT node count, speeds, limits) |
| `GET /api/v2/transfer/speedLimitsMode` | Full |
| `POST /api/v2/transfer/toggleSpeedLimitsMode` | 501 — intentionally unsupported. Varuna supports direct global limits through `setDownloadLimit`/`setUploadLimit` but not qBittorrent's alternate speed-limit mode. |
| `GET /api/v2/transfer/downloadLimit` | Full |
| `GET /api/v2/transfer/uploadLimit` | Full |
| `POST /api/v2/transfer/setDownloadLimit` | Full |
| `POST /api/v2/transfer/setUploadLimit` | Full |
| `POST /api/v2/transfer/banPeers` | Full |
| `POST /api/v2/transfer/unbanPeers` | Full |
| `GET /api/v2/transfer/bannedPeers` | Full |
| `POST /api/v2/transfer/importBanList` | Full |

### Torrents
| Endpoint | Status |
|---|---|
| `GET /api/v2/torrents/info` | Full (40+ fields, v2 info-hash, scrape data). Varuna extension: `error_msg` says why a torrent is in the `error` state (empty otherwise); also in `/sync/maindata` |
| `POST /api/v2/torrents/add` | Full (multipart + raw, newline-separated magnet and HTTP(S) `.torrent` URLs via `urls`). A magnet link may have a v1 hash (`btih`), a v2 hash (`btmh`), or both. The `hash` of a hybrid torrent is its v1 hash, unless its link had only the v2 hash; qBittorrent always shows the start of the v2 hash. `infohash_v1`, `infohash_v2` and `magnet_uri` are as in qBittorrent |
| `POST /api/v2/torrents/delete` | Full (with --delete-files) |
| `POST /api/v2/torrents/stop`, `pause` | Full |
| `POST /api/v2/torrents/start`, `resume` | Full; also retries a torrent in the `error` state |
| `GET /api/v2/torrents/count` | Full |
| `GET /api/v2/torrents/properties` | Full (scrape-based peers/seeds totals, v2 info-hash, creation_date, qBittorrent-style derived stats) |
| `GET /api/v2/torrents/files` | Full (index, availability, piece_range) |
| `GET /api/v2/torrents/trackers` | Full (with msg field) |
| `POST /api/v2/torrents/filePrio` | Full |
| `POST /api/v2/torrents/setSequentialDownload` | Full |
| `POST /api/v2/torrents/setDownloadLimit` | Full |
| `POST /api/v2/torrents/setUploadLimit` | Full |
| `GET /api/v2/torrents/downloadLimit` | Full (object from hash to limit) |
| `GET /api/v2/torrents/uploadLimit` | Full (object from hash to limit) |
| `POST /api/v2/torrents/reannounce`, `forceReannounce` | Full |
| `GET /api/v2/torrents/webseeds` | Full. Shows the seeds of `url-list` (BEP 19), which varuna downloads from, and those of `httpseeds` (BEP 17), which it does not use. |
| `POST /api/v2/torrents/toggleFirstLastPiecePrio` | Full |
| `POST /api/v2/torrents/recheck` | Full |
| `POST /api/v2/torrents/setLocation` | Full. Starts the move and returns, as in qBittorrent. The path changes when the move is done. For progress and cancellation use `POST /api/v2/varuna/torrents/move` (see [Varuna Extensions](#varuna-extensions) below). |
| `POST /api/v2/torrents/setSuperSeeding` | Full |
| `POST /api/v2/torrents/addTrackers` | Full |
| `POST /api/v2/torrents/removeTrackers` | Full |
| `POST /api/v2/torrents/editTracker` | Full |
| `GET /api/v2/torrents/connDiagnostics` | Full (Varuna extension) |
| `POST /api/v2/torrents/rename` | Full |
| `POST /api/v2/torrents/toggleSequentialDownload` | Full |
| `POST /api/v2/torrents/setAutoManagement` | `enable=false` does nothing. `enable=true` gives 501 — auto-management requires per-category save paths, post-completion move hooks (io_uring), and PieceStore mapping updates. Use `POST /api/v2/varuna/torrents/move` manually or automate via `varuna-ctl move`. |
| `POST /api/v2/torrents/setForceStart` | Full (bypasses queue limits) |
| `GET /api/v2/torrents/pieceStates` | Full |
| `GET /api/v2/torrents/pieceHashes` | Full (v1 only) |
| `GET /api/v2/torrents/pieceAvailability` | Full (per-piece peer availability counts) |
| `POST /api/v2/torrents/renameFile` | 501 — intentionally unsupported. Varuna keeps torrent data paths tied to the torrent's metainfo/storage manifest. Users who want alternate names or layouts should create hard links to completed files in a separate directory tree. |
| `POST /api/v2/torrents/renameFolder` | 501 — intentionally unsupported for the same reason as `renameFile`. Build alternate organization with hard links outside Varuna's managed save path instead of renaming files in place. |
| `GET /api/v2/torrents/export` | Full |
| `POST /api/v2/torrents/addPeers` | Full |

File and folder rename policy: Varuna does not implement qBittorrent's
per-torrent virtual file/folder rename endpoints. The daemon's storage layer is
designed around the paths declared by the torrent metadata plus the current save
root. Renaming individual files inside that tree would require coordinated
active-download quiescing, manifest remapping, resume-state persistence, and
careful recovery behavior. If users want a friendlier or domain-specific layout,
the supported approach is to leave Varuna's real data files in place and create
hard links to completed files under a separate directory structure. Hard links
must be on the same filesystem and point at files, not directories; edits through
either path affect the same underlying file.

### Categories & Tags
| Endpoint | Status |
|---|---|
| `GET /api/v2/torrents/categories` | Full |
| `POST /api/v2/torrents/createCategory` | Full |
| `POST /api/v2/torrents/editCategory` | Full |
| `POST /api/v2/torrents/removeCategories` | Full |
| `POST /api/v2/torrents/setCategory` | Full |
| `GET /api/v2/torrents/tags` | Full |
| `POST /api/v2/torrents/createTags` | Full |
| `POST /api/v2/torrents/deleteTags` | Full |
| `POST /api/v2/torrents/addTags` | Full |
| `POST /api/v2/torrents/removeTags` | Full |
| `POST /api/v2/torrents/setTags` | Full |

Selective-download completion uses qBittorrent/libtorrent-compatible
accounting. When all wanted pieces are complete but some unwanted pieces
are missing, `progress`, `size`, `amount_left`, and `completed` are based
on wanted bytes and `partial_seed` is true. Tracker announces still use
full-torrent `left` bytes and omit `event=completed` until the complete
torrent is present, so partial seeds continue to announce as peers.

### Sync
| Endpoint | Status |
|---|---|
| `GET /api/v2/sync/maindata` | Full (delta protocol, rid-based, Wyhash change detection) |
| `GET /api/v2/sync/torrentPeers` | Full (real peer data, speeds, client names) |

## Varuna Extensions

These endpoints are varuna-native and have no qBittorrent equivalent.
Clients reaching them have explicitly opted into varuna's design (the
`/varuna/` path segment makes the dependency explicit). See
[`progress-reports/2026-04-30-async-move-job.md`](../progress-reports/2026-04-30-async-move-job.md)
for the design rationale.

### Async file-move

`setLocation` starts the same job and commits it by itself. This endpoint
returns a job id, so a client can follow the progress, cancel, and decide when
to commit.

| Endpoint | Status |
|---|---|
| `POST /api/v2/varuna/torrents/move` | Start a move. Body: `hashes=<info-hash>&location=<absolute-path>`. Returns `202 Accepted` with `{"id": <u64>}`. |
| `GET /api/v2/varuna/torrents/move/<id>` | Snapshot progress. Returns `{"id":...,"state":"created\|running\|succeeded\|failed\|canceled","bytes_copied":...,"total_bytes":...,"files_done":...,"total_files":...,"used_rename":bool,"error":"..."}`. |
| `POST /api/v2/varuna/torrents/move/<id>/cancel` | Request cancellation. Idempotent. Worker observes between files. If some files have moved, starting the torrent moves the rest. |
| `POST /api/v2/varuna/torrents/move/<id>/commit` | Apply the destination path to the torrent's `save_path` and unpause. Required after `succeeded` so that the daemon doesn't write to the new location while the move is still in flight. |
| `DELETE /api/v2/varuna/torrents/move/<id>` | Forget a terminal job's bookkeeping. |

State machine: `created → running → {succeeded, failed, canceled}`.
Every job is in exactly one state at a time; once a terminal state is
reached the bookkeeping persists until the operator calls `DELETE`.

The MoveJob state machine first tries `renameat(2)` for each manifest
file, giving same-filesystem moves the constant-time namespace path.
Cross-filesystem `EXDEV` falls through to an event-loop copy path that
opens the source/destination and copies via file -> pipe -> file
`splice(2)` chunks, followed by destination fsync, source unlink, and
parent-directory fsync. `copy_file_range(2)` is intentionally not used
on the io_uring backend today because Linux exposes no native io_uring
opcode for it; a backend-owned threadpool version is only a future
profiling-driven option.

## Derived Values

`free_space_on_disk` is the free space of the default save path, read at most
every 10 seconds. It is 100 GiB if the filesystem does not answer.

Implemented derived fields: `total_wasted`, `dl_speed_avg`, `up_speed_avg`,
`total_peer_connections`, `availability`, and `popularity`.

## Unsupported -- Will Not Implement

These endpoints are explicitly out of scope for Varuna.

| Endpoint | Reason |
|---|---|
| Time-based alt-speed scheduling | Use `cron` + `varuna-ctl` instead. See `docs/future-features.md`. |
| `/api/v2/rss/*` | RSS feed management and auto-downloading rules are outside Varuna's core torrent-control scope. |
| `/api/v2/search/*` | qBittorrent's Python-backed torrent index/search plugin system is outside Varuna's scope. Use external indexers/automation and add torrents through the normal add API. |

## Unsupported -- Could Be Added Later

These endpoints do nothing useful yet but could be added if there is demand.

| Endpoint | Notes |
|---|---|
| `/api/v2/log/*` | Always an empty list. varuna logs to stderr. |
| `/api/v2/torrentcreator/*`, `/api/v2/app/getDirectoryContent`, `/api/v2/app/sendTestEmail` | 404. |

## Error Handling for Unknown Paths

Varuna returns HTTP 404 with `{"error":"not found"}` for any API path that does not match a known endpoint. This applies to all unsupported endpoints listed above. Unauthenticated requests to any endpoint (except login) receive HTTP 403.

A GET request to an endpoint that changes torrents receives HTTP 405.
Unknown torrents in a list of hashes are skipped, as in qBittorrent.
