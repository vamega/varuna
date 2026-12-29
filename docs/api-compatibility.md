# qBittorrent WebAPI Compatibility

Varuna implements a subset of the [qBittorrent WebAPI v2](https://github.com/qbittorrent/qBittorrent/wiki/WebUI-API-(qBittorrent-5.0)) for compatibility with WebUI clients such as [qui](https://github.com/autobrr/qui) and Flood.

This document tracks which endpoints are implemented, which return placeholder data, and which are explicitly unsupported.

See the [native API use cases](native-api.md) for richer workflows and
[deferred port forwarding](future-features.md#native-management-and-optional-port-forwarding) for UPnP.

## What Was Tested

`zig build test-api-compat` starts varuna and `qbittorrent-nox`, drives both with the same client, and compares what the client sees. Run it in `nix develop .#performance-tools`; without `qbittorrent-nox` or the Python library it prints `SKIPPED`. Nothing leaves the loopback interface.
See the [5.3.2 upgrade report](../progress-reports/2026-12-28-qbittorrent-532-compatibility.md) for implementation notes and validation.

- Last run: **qBittorrent 5.3.2 (WebAPI 2.16.2)** with `qbittorrent-api` 2026.11.0. The performance shell pins this release, and Varuna reports `v5.3.2` / `2.16.2`.
- The client is `scripts/api_compat_client.py`. It uses the library, plus plain requests in the form that Sonarr, Radarr and qui send. Those three programs themselves were not run.
- No torrent has peers in this check, so it does not compare transfer speeds, peer lists, or the change from download to seed. It does compare an existing file's `completed`, `downloaded`, `downloaded_session` and `ratio`. `zig build test-swarm` and `zig build test-qbittorrent` move real data.

### Accepted differences

The list is in `src/automation/api_compat.zig`. Any other difference fails the check, except fields that only varuna has. In short:

- Preferences for features that varuna lacks are missing. Some defaults differ.
- Alternative speed limits give 501.
- `connection_status` is passive: `disconnected` with no peers or DHT nodes, `firewalled` with peers or DHT nodes, and `connected` after a non-local inbound BitTorrent handshake. qBittorrent reports `firewalled` once its listener is up even with no peers or DHT nodes.
- `priority` is 0 while queueing is off, and seeds have a place in the queue.
- The elapsed-time fields (`added_on`, `completion_on`, `last_activity`,
  `seeding_time`, `time_active`, `time_elapsed`) and the average speeds derived
  from them depend on when the two programs ran.
- The `eta` of a seed does not predict its share limit.
- qBittorrent reports failed resolved-address endpoints separately in
  `has_other_announce_error` and tracker rows; Varuna stores announce outcomes
  per tracker URL, not per DNS endpoint.
- `setLocation` to a directory that cannot be created gives 200, and the daemon logs the error.
- If a move ends halfway, the torrent gets the state `error`, and `error_msg` says how many files moved. `start` moves the rest, `setLocation` to the old folder undoes the move, and any other folder gives 409. Only varuna has this field, so the check ignores it.

### Not in the check

- One `torrents/add` request handles every torrent before it replies, so the qBittorrent 5.3.2 status and counts cover the whole request. A request with more than 16 files or 64 KiB no longer starts answering `200` before the last batch is known.
- A successful `torrents/add` returns `200` with `application/json` and `{"added_torrent_ids":[...],"failure_count":N,"pending_count":N,"success_count":N}`. An HTTP(S) `.torrent` URL that is still downloading makes it `202` with `pending_count`. A request that adds nothing (all duplicates included) returns `409` with the plain text `Conflict`.
- After a start, a `POST` that changes a torrent of the last run waits until that torrent is restored, and one for `all` until all are.
- `contentLayout` of `torrents/add` is ignored. `forced` sets `force_start` and bypasses queue limits when the torrent is not added stopped (`stopped=true` ignores it). `cookie` is sent only when fetching a remote HTTP(S) `.torrent` URL, validated against header injection and the 512-byte request limit, and dropped on cross-server redirects. `stopCondition` accepts `None`, `MetadataReceived`, and `FilesChecked` case-sensitively; unknown values mean `None`, `MetadataReceived` stops a magnet right after metadata is saved (or a `.torrent` immediately), and `FilesChecked` stops after the first startup check. `stopped=true` still stops immediately. The one-shot condition is not persisted across a daemon restart.
- Manual `torrents/add` supports `downloadPath` and `useDownloadPath`. An explicit false disables staging. Existing data at the destination takes precedence. With [incomplete storage](../progress-reports/2026-12-25-incomplete-downloads.md), `save_path` is the final directory, while `content_path` and `root_path` reflect where the files are now. After the selected pieces complete, the ordinary move checks apply.
- With a persistent resume database, [saved preferences](../progress-reports/2026-12-25-saved-preferences.md) override TOML one field at a time. These include global rate limits, queue settings, ratio and seeding limits, DHT, PEX, transport settings, `web_seed_max_request_bytes`, the ban list and the fields below. DHT needs an engine at startup. A 503 during persistence can follow a successful live change. Read back the value before retrying. Unsupported fields such as `upnp` can still receive 200.
- `save_path` and `temp_path` are absolute directories for new torrents. Set both `temp_path` and `temp_path_enabled=true` to enable staging. `max_connec` limits new peer admissions (-1 removes the global cap). `encryption` controls peer handshakes (0 preferred, 1 required, 2 disabled). See [effective settings](../progress-reports/2026-12-25-effective-webapi-preferences.md).
- `listen_port` and `current_network_interface` change torrent traffic independently of the WebAPI. An occupied port, unavailable interface or inherited peer listener can prevent a change. See [live peer networking](../progress-reports/2026-12-25-live-peer-network.md) and [DNS and interface binding](bind-settings.md).
- `seeding_time` counts running seconds with all selected pieces complete, including idle seeds. Pauses, queue waits, checks and daemon downtime are excluded. Automatic share-limit actions skip forced torrents. Inactive seeding time counts monotonic running seconds while seeding without payload uploads; any upload resets it to zero, returning to downloading clears it, and stopped/paused/queued/checking/moving/errored/offline time does not advance it. Global `max_inactive_seeding_time_*` preferences, per-torrent `inactive_seeding_time_limit`, and `shareLimitAction` (`Default`, `Stop`, `Remove`, `RemoveWithContent`, `EnableSuperSeeding`) are supported. `max_ratio_act` keeps all four qBittorrent codes (0 stop, 1 remove, 2 enable super-seeding, 3 remove with content); `RemoveWithContent` uses the cross-seed-safe deletion path. Schema v8 adds the inactive counter and per-torrent fields. `time_active` and `time_elapsed` count monotonic seconds while running (checking, fetching metadata, downloading or seeding) and exclude stopped, queued, errored and offline time; the database keeps the active time across restarts, with existing seeding time as its lower bound after the schema migration. `downloaded` and `uploaded` count payload bytes transferred over the wire, not bytes already on disk, while `completed` counts wanted verified bytes. `downloaded_session` and `uploaded_session` (and the `total_*_session` properties) count bytes transferred during the current daemon run, starting at zero after a restart and accumulating across pause/resume. `ratio` and `share_ratio` use qBittorrent's verified-size fallback when downloaded is under 1% of the verified bytes; `global_ratio` is a two-decimal string and `-` when either side is zero. See [transfer accounting](../progress-reports/2026-12-28-transfer-accounting.md) and [share limits](../progress-reports/2026-12-28-share-limits.md).
- `deleteFiles=true` removes only files with no remaining torrent owner. The daemon logs how many files it kept. A scan for directory aliases can delay removal. Distinct hard-link names count separately. See [cross-seeding](../progress-reports/2026-12-25-cross-seed-file-ownership.md).
- The first start of an added torrent looks for its files. If some are there, all of the torrent is checked before it downloads or seeds.
- `skip_checking=true` and qBittorrent 5.3.2's `seedMode` in `torrents/add` both skip that check; either one is enough. The torrent is complete at once, and each piece is checked before the first part of it is sent. A wrong piece is never sent: all of the torrent is then checked, and what is missing is downloaded. If a file is missing or too short, the usual check runs instead. Magnet links ignore the parameter, and so do v2 torrents without the hashes of their pieces.
- `torrents/delete` gives 409 while the files of the torrent are moving.
- A saved torrent that this version cannot load is in the `error` state, and `error_msg` says why. A request to start, check or change it gives 409 `TorrentUnloadable`, except with `hashes=all`, which skips it. Only `torrents/delete` and the queue take it. `deleteFiles` leaves its files if varuna does not know for sure which they are.
- `torrents/add` works at once after a `torrents/delete` with `deleteFiles`. The new torrent has the state `checkingDL` until the old files are gone, and only then uses the disk. It also waits if it is another torrent with files in the same folder. qBittorrent does not wait.
- A magnet link that fetches its metadata. `zig build test-magnets` downloads from magnet links, also from and to qBittorrent.
- qBittorrent 5.3.2 returns `204` for successful login, tracker edits, `addTrackers`, `removeTrackers` and `setTags`, `401` for wrong credentials, and `409` when an add request adds nothing. Varuna follows these response forms while its clients continue to accept legacy `200`/`Ok.` and `200`/`Fails.` replies.
- `addTrackers` and `removeTrackers` accept qBittorrent's `hash` with several hashes separated by `|`, plus `all` and `*`; varuna also takes `hashes`. `setTags` takes `hashes` with the same selection forms.
- `num_seeds`, `num_leechs`, properties `seeds` and `peers`, and sorting by them use connected peers: a connected peer with every piece (or an upload-only peer) is a seed, the rest are leechers. `num_complete`/`seeds_total` and `num_incomplete`/`peers_total` stay the tracker scrape's swarm numbers.
- `torrents/info?sort=share_limits_mode` is accepted; every torrent reports `Default`.
- Per-torrent `share_limit_action` is serialized in torrent info, properties, and sync deltas; it participates in the sync revision. `share_limits_mode` is reported as `Default`, because Varuna does not model alternative per-torrent modes.

### Automatic Torrent Management

`autoTMM=true` on `torrents/add` chooses category paths before the first file
open, ignoring manual paths. `false` selects manual placement. With no flag,
`auto_tmm_enabled` (default false) applies if both `savepath` and `downloadPath`
are empty. `useDownloadPath` alone leaves that decision unchanged in 5.3.2.
Existing torrents migrate to manual mode. `torrents/info` and `sync/maindata`
report `auto_tmm`; `sort=auto_tmm` orders the list by this flag.

An empty `savePath` appends the category component to the parent's resolved
path, starting at the global save directory. Relative overrides start at that
global directory; absolute overrides stand alone. Category names reject dot
components and control bytes. Overrides reject `..`. Configured `allowed_roots`
apply to the derived directories (403 on a direct policy violation).

On `createCategory` and `editCategory`, send `downloadPathEnabled=false` to
disable staging (`download_path: false`), `true` with `downloadPath` to enable
it (string, including `""` for the category under the temporary directory), or
an empty `downloadPathEnabled` to inherit (`null`). Omitted options keep their
values. `ratioLimit`, `seedingTimeLimit`, `inactiveSeedingTimeLimit`,
`shareLimitAction` and `shareLimitsMode` (`Default`, `MatchAll`, `MatchAny`)
are stored and returned as snake_case fields. Varuna also accepts its earlier
snake_case inputs. Category share limits are metadata only: they never trigger
an inherited action such as `RemoveWithContent`.

`torrent_changed_tmm_enabled` (default true) controls reassignment.
`category_changed_tmm_enabled` (false) controls category edits and removals.
`save_path_changed_tmm_enabled` (false) controls default and temporary path
changes. True queues placement; false switches affected torrents to manual
mode, preserving any planned completion path. Varuna consistently includes
inheriting children; 5.3.2 can leave them managed on parent edits or keep
management enabled on removal. An accepted manual move disables management.

Shared names, destination collisions and invalid restored policies can disable
management and raise `autotmm_placement_frozen` until removal, re-enabling or
manual relocation. Split moves recover first. Failed completion moves retain
their staged location and error. See [implementation and tests](../progress-reports/2026-12-28-core-autotmm.md).

## Implemented Endpoints

### Auth
| Endpoint | Status |
|---|---|
| `POST /api/v2/auth/login` | Full |
| `GET /api/v2/auth/logout` | Full |

### App
| Endpoint | Status |
|---|---|
| `GET /api/v2/app/webapiVersion` | Full (returns `2.16.2` as plain text) |
| `GET /api/v2/app/version` | Full (returns `v5.3.2`) |
| `GET /api/v2/app/buildInfo` | Full |
| `GET /api/v2/app/preferences` | Partial. Reports effective paths, interface, port, connection limits, encryption, DHT and transport settings. Unsupported fields can still be placeholders. |
| `POST /api/v2/app/setPreferences` | Partial (form + JSON). See `Update` in `src/daemon/preferences.zig` for supported fields. |
| `GET /api/v2/app/defaultSavePath` | Full |
| `GET /api/v2/app/processInfo` | Full (`{"launch_time": <unix seconds>}` from the daemon start time) |
| `GET /api/v2/app/getFreeSpaceAtPath` | Full (plain decimal bytes for `path`; `-1` for an empty or unreadable path; 400 without `path`) |
| `POST /api/v2/app/shutdown` | Full (optional `timeout` param) |

### Log

`GET /api/v2/log/main` requires an authenticated session. It returns the last
32 status entries in chronological order. Each has an integer `id`, a
`timestamp` in Unix seconds, a numeric `type` and a text `message`.
Varuna publishes [DNS binding events](bind-settings.md#dns) and log output failures.

- A warning (type 4) when the system resolver cannot enforce a configured
  torrent interface or source address, at startup or after a live change.
- An informational message (type 2) when the last binding is removed. If a
  source address remains, the warning is updated with that address instead.
- A critical message (type 8) if all daemon log destinations fail while the
  event loop is running. It contains no paths or raw diagnostics.

Set `normal`, `info`, `warning` or `critical` to `false` to exclude that level.
All default to `true`. Pass `last_known_id` to receive only entries with a
greater ID. For example, `/api/v2/log/main?last_known_id=5` returns entries
after ID 5, including removal messages. IDs begin at zero on each daemon start.
Request the full history after reconnecting. Polling does not create entries.

This is a bounded history. An old warning can remain after it clears. See
[active warnings in the native API proposal](native-api.md#show-active-warnings-and-explain-dns-routing).
[Daemon diagnostics](logging.md) go to stderr by default and optionally to a
file and the [systemd journal](logging.md#systemd-journal). The peer log remains empty.
See [implementation and test notes](../progress-reports/2026-12-25-webapi-status-log.md).

### Transfer
| Endpoint | Status |
|---|---|
| `GET /api/v2/transfer/info` | Full (real DHT node count, speeds, limits, passive connection status) |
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
| `POST /api/v2/torrents/add` | Partial. Accepts multipart, raw, magnet and HTTP(S) URLs, `forced`, `cookie`, and `stopCondition`. See [ignored options](#not-in-the-check). A magnet link can have a v1 hash (`btih`), a v2 hash (`btmh`), or both. For a hybrid torrent, `hash` is the v1 hash unless the link had only a v2 hash. qBittorrent uses the start of the v2 hash. |
| `POST /api/v2/torrents/delete` | With `deleteFiles=false` all files stay. With `true` shared entries stay while another torrent owns them. |
| `POST /api/v2/torrents/stop`, `pause` | Full |
| `POST /api/v2/torrents/start`, `resume` | Full; also retries a torrent in the `error` state |
| `GET /api/v2/torrents/count` | Full |
| `GET /api/v2/torrents/properties` | Full (connected peers and seeds, scrape-based swarm totals, v2 info-hash, creation_date, qBittorrent-style derived stats) |
| `GET /api/v2/torrents/files` | Full (index, availability, piece_range) |
| `GET /api/v2/torrents/trackers` | Public and private [tracker rows](../progress-reports/2026-12-25-tracker-reporting.md) report per-URL tiers, outcomes, messages and counts. Also available with `torrents/info?includeTrackers=true`. |
| `POST /api/v2/torrents/filePrio` | Full |
| `POST /api/v2/torrents/setSequentialDownload` | Full |
| `POST /api/v2/torrents/setShareLimits` | Requires `ratioLimit`, `seedingTimeLimit` and `inactiveSeedingTimeLimit` (minutes). Optional `shareLimitAction` (`Default`, `Stop`, `Remove`, `RemoveWithContent`, `EnableSuperSeeding`) overrides the global action; omitting it keeps the stored action, and unknown names fall back to `Default`. Global `max_ratio_act` supports all four actions. |
| `POST /api/v2/torrents/setDownloadLimit` | Full |
| `POST /api/v2/torrents/setUploadLimit` | Full |
| `GET /api/v2/torrents/downloadLimit` | Full (object from hash to limit) |
| `GET /api/v2/torrents/uploadLimit` | Full (object from hash to limit) |
| `POST /api/v2/torrents/reannounce`, `forceReannounce` | Full |
| `GET /api/v2/torrents/webseeds` | Full. Shows the seeds of `url-list` (BEP 19), which varuna downloads from, and those of `httpseeds` (BEP 17), which it does not use. |
| `POST /api/v2/torrents/toggleFirstLastPiecePrio` | Full |
| `POST /api/v2/torrents/recheck` | Full |
| `POST /api/v2/torrents/setLocation` | Starts a move, or changes the planned destination of an incomplete download. A known shared path can give 409. Check torrent status for later conflicts. See [Varuna Extensions](#varuna-extensions). |
| `POST /api/v2/torrents/setSuperSeeding` | Full |
| `POST /api/v2/torrents/addTrackers` | Full. `204`; `hash` (or `hashes`) takes `h1\|h2`, `all` or `*` |
| `POST /api/v2/torrents/removeTrackers` | Full. `204`; same multi-hash selection |
| `POST /api/v2/torrents/editTracker` | Full (`204`) |
| `GET /api/v2/torrents/connDiagnostics` | Full (Varuna extension) |
| `POST /api/v2/torrents/rename` | Full |
| `POST /api/v2/torrents/toggleSequentialDownload` | Full |
| `POST /api/v2/torrents/setAutoManagement` | `hashes` and `enable` required (400). 200 for accepted changes or unknown hashes. Known ownership conflicts give 409; paths outside storage roots give 403. Moves finish asynchronously. |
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
| `GET /api/v2/torrents/categories` | Full. Each entry has `name`, `savePath`, `download_path`, `ratio_limit`, `seeding_time_limit`, `inactive_seeding_time_limit`, `share_limit_action` and `share_limits_mode` |
| `POST /api/v2/torrents/createCategory` | Accepts `savePath` and the [5.3.2 category options](#automatic-torrent-management) |
| `POST /api/v2/torrents/editCategory` | Full. `savePath` is optional and preserved when omitted |
| `POST /api/v2/torrents/removeCategories` | Full |
| `POST /api/v2/torrents/setCategory` | Full |
| `GET /api/v2/torrents/tags` | Full |
| `POST /api/v2/torrents/createTags` | Full |
| `POST /api/v2/torrents/deleteTags` | Full |
| `POST /api/v2/torrents/addTags` | Full |
| `POST /api/v2/torrents/removeTags` | Full |
| `POST /api/v2/torrents/setTags` | Full (`204`; `hashes` takes `h1\|h2`, `all` or `*`) |

Selective-download completion uses qBittorrent/libtorrent-compatible
accounting. When all wanted pieces are complete but some unwanted pieces
are missing, `progress`, `size`, `amount_left`, and `completed` are based
on wanted bytes and `partial_seed` is true. Tracker announces still use
full-torrent `left` bytes and omit `event=completed` until the complete
torrent is present, so partial seeds continue to announce as peers.

### Sync
| Endpoint | Status |
|---|---|
| `GET /api/v2/sync/maindata` | Full. [Incremental sync](../progress-reports/2026-12-25-incremental-sync.md) uses per-client response IDs, torrent revisions and retained tracker membership. |
| `GET /api/v2/sync/torrentPeers` | One entry per IP and port. The first peer slot for the endpoint supplies both the reply and delta snapshot. See [seeds 1142 and 1938](../progress-reports/2026-12-26-peer-sync-endpoints.md). |

## Varuna Extensions

These endpoints are varuna-native and have no qBittorrent equivalent.
The management extensions use the `/varuna/` path segment. See
[`progress-reports/2026-04-30-async-move-job.md`](../progress-reports/2026-04-30-async-move-job.md)
for the design rationale.

### Runtime metrics

`GET /metrics` returns [Prometheus text](metrics.md) on the WebAPI listener.
It accepts a valid session or an optional read-only `daemon.metrics_token`
in the Authorization bearer header. No other route accepts this token.
Use `varuna-ctl metrics` to save the same aggregate report locally.

### Logging statistics

`GET /api/v2/varuna/log/stats` returns [delivery statistics](logging.md#monitoring-delivery)
for the current daemon. It requires a session (403 without one). Other
application methods return 405. A missing logging backend returns 503.
A configured backend with failed destinations still returns 200 so
operators can inspect the counters. Polling leaves `/api/v2/log/main`
and pending loss reports unchanged. The `console`, `file` and `journal` fields
are null for unconfigured outputs. A journal write counts as delivered
when the kernel accepts the datagram. During [journal recovery](logging.md#journal-recovery)
the state is `retrying`. The fields `retry_attempts` and `recoveries`
count reconnect attempts and successful recoveries. `retry_delay_ms`
is the scheduled wait interval, zero outside backoff. Pending entries
remain distinct from `dropped`. Poll `/api/v2/log/main` for outage and
recovery messages.

### Active runtime warnings

`GET /api/v2/varuna/warnings` returns a live snapshot of conditions that are
active now. It requires a session (403 without one); other methods return 405.
Unlike `/api/v2/log/main`, it never replays history and clears a condition as
soon as the underlying state recovers. The response has `dns` (`backend` one
of `varlink`, `c_ares` or `threadpool`, `binding_enforced`, `bind_device`,
`bind_address`), `file_pool` (`open`, `limit`, `waiting`) and `warnings`, a
list of objects with stable `code`, `severity` (`warning` or `critical`),
`message` and `action`. Codes are `network_binding_unavailable`,
`dns_binding_unenforced`, `webapi_listener_unavailable`,
`log_output_degraded`, `log_outputs_failed`, `file_pool_pressure`, `autotmm_placement_frozen` and
`torrents_in_error`. The snapshot omits tracker URLs, queried hostnames,
passkeys and log paths. The error-torrent check reads session states only and
does not build statistics or hash pieces.

### Preview deleting torrents

`POST /api/v2/varuna/torrents/delete/preview` accepts `hashes=<h1|h2|...>` or
`hashes=all` and evaluates the whole selection without changing sessions,
SQLite or disk. It returns `selected_count`, `blocked` (`hash`, `name`,
`reason` for moving, unloadable, busy or metadata-less torrents),
`will_delete` (`path`, `size`, `torrent_hash`, `torrent_name`),
`will_delete_count`, `will_delete_bytes`, `will_keep` (`path`, `size`,
`reason`, `other_owners` with `hash` and `name`), `will_keep_count` and
`will_keep_bytes`. Shared files are kept while another unselected torrent owns
them; selecting both owners makes a cross-seeded file exclusive. Moving and
unloadable torrents are blocked conservatively, and restoring or unusable
torrents make ownership unresolved (`restore_in_progress`,
`unusable_torrents`, `ownership_unknown`). The returned arrays are capped at
200 entries while the counts and byte sums cover the full selection. File
ownership uses normalized manifest paths; actual deletion still runs the
asynchronous directory alias scan on the ring and re-validates ownership
before unlinking.

### Move preview

`POST /api/v2/varuna/torrents/move/preview` accepts `hashes=<hash>` (or
`hash=<hash>`) and `location=<absolute-path>`. It requires one hash (400 for
invalid selection or path, 404 for an unknown torrent) and returns `hash`,
`name`, `source`, `destination`, `same_destination`, `file_count`,
`total_bytes`, `can_move`, `reason`, `conflicts` and `shared_sources` (each
with `path`, `size`, `reason` and `other_owners`), plus `conflict_count` and
`shared_source_count`. Arrays are capped at 200 entries. Moving, loading,
unfinished-move, checking and unloadable states are reported with `can_move`
false and a stable reason. Destination conflicts are checked against other
Varuna torrents' in-memory manifests, and shared cross-seeded source paths are
listed with their other owners. Previews create no directories and touch no
files; existing non-Varuna files at the destination are not probed on the
event-loop thread and are still rejected atomically by the move job's
no-replace publication during execution.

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

Varuna checks every destination before moving the first file. It then uses
a no-replace rename for each file on the same filesystem. For `EXDEV`, it
copies to an exclusively created staging file, syncs it, publishes with
the same no-replace rule and syncs the destination directory before removing
the source. A late collision leaves the conflicting source and destination
intact. Earlier files may already have moved. See [recovery and retry
options](../progress-reports/2026-12-25-move-collisions.md).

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
| `/api/v2/log/peers` | Always an empty list. The [main log](#log) carries selected status events. |
| `/api/v2/torrentcreator/*`, `/api/v2/app/getDirectoryContent`, `/api/v2/app/sendTestEmail` | 404. |

## Error Handling for Unknown Paths

Varuna returns HTTP 404 with `{"error":"not found"}` for any API path that does not match a known endpoint. This applies to all unsupported endpoints listed above. Unauthenticated requests to any endpoint (except login) receive HTTP 403.

A GET request to an endpoint that changes torrents receives HTTP 405.
Unknown torrents in a list of hashes are skipped, as in qBittorrent.
