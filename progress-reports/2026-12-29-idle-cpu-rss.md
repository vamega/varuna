# Idle 500-torrent CPU and daemon RSS

## What changed

- **Idle CPU:** `SessionManager.tickSessions` now only visits every session on
  every main-loop pass when there are at most `SessionScan.per_pass_max = 64`
  sessions. Larger collections are visited once per second, matching the
  existing "many torrents" behavior for more than `part_size` sessions. With
  500 idle seeds this cuts `stepSession` calls from 5,000/s to 500/s.
- **Idle and leecher RSS:** the daemon event loop uses lazy peer-slot
  initialization (`EventLoop.initBareLazy`) and a lazy `PendingSendPool`.
  Previously startup zeroed 4,096 `Peer` slots (2,216 B each) and initialized
  16,384 `PendingSend` slots (304 B each), touching about 13.4 MiB of anon
  pages even with zero peers. Slots now become resident as first claimed;
  runtime connection limits up to `max_peers` still work.

## Evidence

- `perf record -F 4999 -g` on the idle 500-torrent daemon showed ~53% of CPU
  samples in `tickSessions` -> `stepSession` (43.9% inlined `stepSession`,
  9.1% caller), dominated by `checkDiskFailure`/`getTorrentContext` and
  `observeUpload`.
- `/proc/<pid>/smaps` on a zero-torrent daemon exposed a 13.4 MiB resident
  anonymous mapping from the preallocated peer and tracked-send pools.
- ABBA idle 500-torrent (20 s windows, ReleaseFast): CPU `0.20–0.25%` ->
  `0.05–0.10%` of a core; `VmRSS` `43.4–45.4 MiB` -> `27.6–29.6 MiB`.
- ABBA 1v1 256 MiB plain TCP transfer: throughput unchanged within noise
  (both ~265–1360 MiB/s on a loaded host); leecher `VmHWM` `39.6–41.7 MiB` ->
  `25.2–28.3 MiB`; seeder `VmHWM` `51.8–53.0 MiB` -> `39.4–39.6 MiB`.
  1-to-4 transfer likewise kept throughput and cut leecher `VmHWM` from
  `40–54 MiB` to `24.8–28.9 MiB`.

## Review fixes

- Lazy peer bounds now check `peer_initialized` in `getPeerView`,
  `attachUtpPeerOwner`, and `findPeerByUtpSlot`; sim diagnostics iterate
  `peerSlots()`.
- `PendingSendPool.release` asserts `idx < self.fresh` before reading the
  slot's union.
- Urgent session work no longer waits for the one-second scan:
  forced rechecks enroll in `SessionManager.busy` on both live and restart
  paths, and disk failures / completed downloads append to the event loop's
  O(1)-empty `urgent_torrents` list, which `tickSessions` drains before the
  periodic scan. Idle ticks only read an empty list length. Urgent lookup
  also resolves hybrid torrents keyed by their truncated v2 hash and checks
  the session's attached `torrent_id`.
- Added regression tests and mutants for the lazy peer view, the pending-send
  fresh cursor, and the many-session scan cadence.

## Remaining

- Idle per-torrent heap cost is roughly 8 KiB per torrent (500 torrents add
  ~4 MiB over an empty daemon); not touched here.

## Key references

- `src/daemon/session_scan.zig:23` (`per_pass_max`)
- `src/daemon/session_manager.zig:3929` (step scan period selection)
- `src/daemon/session_manager.zig:5308` (regression test)
- `src/io/event_loop.zig:623` (`initBareLazy`), `:268` (`peer_initialized`),
  `:4561` (`peerSlots`), `:4569` (`allocSlot`)
- `src/io/buffer_pools.zig:526` (`PendingSendPool` fresh cursor)
- `src/main.zig:205` (daemon uses lazy loop)
