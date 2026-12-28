# WebAPI transfer totals, session bytes, share ratios and active time

The WebAPI mixed bytes transferred over the network with bytes already on disk,
reported lifetime totals as session totals, and computed `time_active` from the
wall-clock time since the torrent was added. A torrent restored from existing
files therefore claimed to have downloaded its whole size, and a stopped torrent
kept accruing active time.

## What changed

- `downloaded` / `total_downloaded` now count payload bytes transferred by peers
  and web seeds (`baseline_downloaded + speed.dl_total`), never verified bytes
  found on disk. `completed` remains the wanted verified bytes on disk.
- `downloaded_session` / `total_downloaded_session` and the upload counterparts
  report bytes transferred in this daemon run. They start at zero on startup or
  restore, do not include the SQLite lifetime baseline, and accumulate across
  pause and resume within the same run. Seed data already on disk contributes
  zero session bytes.
- Share ratio matches [qBittorrent 5.1.4](https://github.com/qbittorrent/qBittorrent/blob/release-5.1.4/src/base/bittorrent/torrentimpl.cpp#L1539-L1553):
  `all_time_upload / all_time_download`, except that when transferred download
  is under 1% of the verified total it falls back to the verified total. A zero
  denominator with uploads reports the unreachable sentinel `-1`; zero uploads
  reports `0`. The same ratio is used by the WebAPI, sorting and
  `checkShareLimits`.
- `global_ratio` in `/api/v2/sync/maindata` is a two-decimal string and is `-`
  when downloaded or uploaded is zero, matching qBittorrent.
- `time_active` / `time_elapsed` are now monotonic seconds while running:
  checking, fetching metadata, downloading or seeding count; stopped, paused,
  queued, errored and daemon downtime do not. A pending stop during a startup
  check cancels the active interval. A live recheck leaves the active interval
  running while it excludes the same time from `seeding_time`. The value is
  persisted as whole seconds in `torrents.active_time` at state transitions,
  staggered five-minute checkpoints and shutdown.
- `dl_speed_avg`, `up_speed_avg` and `popularity` use the same active and
  seeding durations as qBittorrent (`time_active - seeding_time` for download,
  `time_active` for upload and active months for popularity). `version = 7` of
  the resume schema adds `torrents.active_time` with a migration that keeps the
  old `seeding_time` as its lower bound for existing rows; the restorer clamps
  the same invariant.
- `TorrentList` sorts `time_active`, `downloaded_session` and
  `uploaded_session` by their real values. Sync revision hashing skips
  `time_active` as a wall-clock field, so an idle torrent does not force a delta
  every second.

## Verification

- `zig build test-api-compat` against qBittorrent 5.1.4 (WebAPI 2.11.4) passes
  with the old accepted differences for downloaded/session bytes, ratio and
  `global_ratio` removed; only timing-dependent fields remain accepted.
- `zig build test-qbittorrent -- seed-tcp-plain leech-tcp-plain` passes with
  varuna's transferred byte count equal to the payload.
- `tests/restore_test.zig` drives an injected clock through imported files,
  a live check, a lifetime + session transfer accounting round, pause/resume and
  a restart: imported files have `completed == size` and `downloaded == 0`,
  session bytes start at zero after restart and accumulate across pause/resume,
  active time freezes while paused, excludes downtime and resumes after start.
- `tests/torrent_store_test.zig` covers the version 7 column, patch round trip
  and migration of an old database's seeding time into active time.
- New mutants cover counting verified bytes as downloaded, adding the baseline
  to session bytes, wall-clock active time, skipping checking time, dropping
  the active-time save, removing the ratio fallback and rendering a zero upload
  ratio.

## Notes and follow-ups

- `libtorrent`'s per-torrent `total_payload_download` / `total_payload_upload`
  (qBittorrent's `downloaded_session` / `uploaded_session`) reset when a torrent
  is stopped and started, while the WebAPI description says "since program
  open". Varuna keeps the daemon-run meaning requested for this change,
  accumulating across pause/resume until the daemon restarts. If exact
  libtorrent reset-on-pause behavior is wanted later, clear the session counters
  when a torrent leaves the active state as well.
- Internal moves still pause the session through `pause()`, so time spent
  internally moving files is not counted as active; qBittorrent's `Moving`
  state keeps `active_time` running. Moves are normally short and user-visible
  stop/resume behavior is unchanged.
- `seeding_time` in `finished_duration` can differ from qBittorrent by a second
  around completion checks because the two clients start at different times;
  `time_active` has the same timing tolerance in `test-api-compat`.

## Key references

- Transfer counters, ratio and active time: `src/daemon/torrent_session.zig:334-341,575-595,1112-1166,2111-2140,2297-2335,4106-4130`
- Session aggregation, share limits and checkpoints: `src/daemon/session_manager.zig:2074-2108,2334-2350,3366-3390,3454-3505,3770-3910`
- WebAPI mapping: `src/rpc/compat.zig:170-182`, `src/rpc/handlers.zig:974-1045`, `src/rpc/sync.zig:416-482,640-656`, `src/rpc/torrent_list.zig:653-730`
- Persistence: `src/storage/schema.zig:12-84`, `src/storage/torrent_store.zig:83-150`, `src/daemon/torrent_restorer.zig:424-436`
- Tests: `tests/restore_test.zig:643-740`, `tests/torrent_store_test.zig:88-109,470-535`, `src/daemon/torrent_session.zig:4638-4805`, `src/rpc/sync.zig:1217-1232`
