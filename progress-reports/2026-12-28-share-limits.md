# Inactive seeding limits and per-torrent share-limit actions

qBittorrent's share limits had two gaps in varuna: inactive seeding time was
never tracked, and every automatic action used only a collapsed global
`max_ratio_act` (stop or remove keeping files). qBittorrent 5.1.4 also supports
`EnableSuperSeeding` and `RemoveWithContent`, and a per-torrent
`shareLimitAction` override for `torrents/add` and `torrents/setShareLimits`.

## What changed

- **Inactive seeding clock.** `TorrentSession` now keeps a monotonic
  `inactive_seeding_time` counter alongside `seeding_time` and `active_time`.
  It advances only while a torrent is running in `.seeding` with no payload
  upload. Any payload upload observed on the main loop resets it to zero, and
  leaving seeding for downloading clears it. Pauses, queue waits, checks, moves,
  errors and daemon downtime pause it without charging the offline interval, so
  a restart or manual pause cannot trigger early removal. Whole seconds are
  checkpointed to SQLite on state exits, staggered five-minute checkpoints and
  shutdown. The upload hook runs in `stepSession`, `tickActiveSessions`,
  `checkShareLimits` and shutdown, comparing `baseline_uploaded + ul_total`
  against the last observed value.
- **Limits and WebAPI.** Added global `max_inactive_seeding_time_enabled` and
  `max_inactive_seeding_time` preferences in TOML, `SessionManager`, the saved
  preferences table and `app/preferences` / `app/setPreferences`. Per-torrent
  `inactive_seeding_time_limit` defaults to `-2` (inherit global), with `-1`
  meaning unlimited and `>= 0` minutes. `torrents/info` and `sync/maindata`
  report the real `inactive_seeding_time_limit` and
  `max_inactive_seeding_time`; list sorting and sync revision hashing cover the
  new fields, while the wall-clock `inactive_seeding_time` is skipped in the
  sync hash so idle seeds do not emit a delta every second. The accepted
  api-compat difference for inactive seeding fields is gone.
- **Per-torrent action and global `max_ratio_act`.** `ShareLimitAction` lives in
  `src/share_limit_action.zig` and covers `Default`, `Stop`, `Remove`,
  `RemoveWithContent`, and `EnableSuperSeeding`. Global `max_ratio_act`
  preserves all four qBittorrent codes (0 Stop, 1 Remove, 2 EnableSuperSeeding,
  3 RemoveWithContent) and maps out-of-range values to 0 as qBittorrent does.
  `checkShareLimits` resolves the effective action per torrent and applies it
  outside the manager lock:
  - `Stop` pauses the torrent.
  - `Remove` removes it and keeps the files.
  - `RemoveWithContent` uses the existing ownership-checked, event-loop
    `DeleteJob` path from `torrents/delete` with `deleteFiles=true`, so files
    shared with another torrent are preserved and active moves/unloadable
    sessions are never force-deleted.
  - `EnableSuperSeeding` calls `setSuperSeeding(true)` and is idempotent: once
    `super_seeding` is already true, the limit returns no action so scans do not
    keep firing or logging.
  Force-started torrents and staging (`final_path`) torrents remain exempt.
- **Persistence (schema v7 -> v8).** One migration adds
  `torrents.inactive_seeding_time` (default 0),
  `share_limits.inactive_seeding_time_limit` (default -2) and
  `share_limits.share_limit_action` (default 0 = `Default`). Existing v7
  databases keep their ratio/seeding limits and counters; missing columns start
  with the documented defaults, and invalid action integers are rejected as
  damaged rows.
- **WebAPI parity with qBittorrent 5.1.4.** `POST /api/v2/torrents/setShareLimits`
  now requires `ratioLimit`, `seedingTimeLimit` and `inactiveSeedingTimeLimit`
  (400 when any is missing, as in qBittorrent 5.1.4) and accepts an optional
  `shareLimitAction`. An omitted action keeps the stored per-torrent action;
  unknown names parse to `Default`, matching qBittorrent's `toEnum`. The action
  parameter is not part of qBittorrent 5.1.4's `setShareLimits` handler, but
  varuna accepts it for per-torrent control as requested. `torrents/add` now
  wires `ratioLimit`, `seedingTimeLimit`, `inactiveSeedingTimeLimit` and
  `shareLimitAction`. `torrents/properties` also surfaces the per-torrent
  `inactive_seeding_time_limit` extension. qBittorrent 5.1.4 does not expose a
  per-torrent action field in `torrents/info`, `sync/maindata` or
  `torrents/properties`, so varuna keeps the action internal and stores it.
- **TUI.** Server preferences gained the two inactive-seeding settings and the
  four action labels. The queue share-limits dialog gained an inactive-seeding
  field and sends `inactiveSeedingTimeLimit` with ratio and seeding time.
  Snapshots were updated for the new field; per-torrent action selection in the
  TUI dialog remains a follow-up.

## Verification

- `zig build test` passes, including new tests in `tests/restore_test.zig`
  (inactive clock/upload reset/pause/recheck/restart/checkpoint, all four limit
  actions, `Default`/global inheritance, forced-start exemption, idempotent
  super-seeding, and cross-seed-safe `RemoveWithContent`),
  `tests/api_share_limits_test.zig` (setShareLimits/add/preferences/info
  round-trips, parameter validation, action names, saved-preference restart),
  `tests/torrent_store_test.zig` (v7 -> v8 migration and defaults),
  `tests/sim_resume_backend_test.zig`, and inline session/manager tests.
- `zig build test-mutants` catches the new mutants:
  `inactive-seeding-limit-ignored`, `inactive-time-keeps-upload-count`,
  `inactive-time-counts-pauses`, `inactive-time-not-restored`,
  `per-torrent-share-action-ignored`, `global-share-action-collapsed`, and
  `super-seeding-limit-repeats`.
- `zig build test-api-compat` against qBittorrent 5.1.4 (WebAPI 2.11.4) passes
  with the inactive-seeding accepted difference removed.
- `zig build test-tui` passes after accepting the updated `share-limits.snap`,
  and `zig build test-tui-pty` passes all 37 steps (including the share-limits
  dialog against a real daemon).
- `docs/api-compatibility.md`, `STATUS.md`, `DECISIONS.md` and `AGENTS.md` were
  updated.

## Notes and follow-ups

- qBittorrent 5.1.4 itself does not store `shareLimitAction` in
  `torrents/setShareLimits` (only `torrents/add` and its GUI use it). Varuna
  accepts and persists it on both endpoints; omitting it preserves the existing
  value.
- The TUI share-limits dialog can set per-torrent inactive seeding time but
  does not yet offer a per-torrent action selector.
- `varuna-tools import` does not read `qBt-inactiveSeedingTimeLimit` or
  `qBt-shareLimitAction` yet; existing `qBt-ratioLimit` / `qBt-seedingTimeLimit`
  handling was left unchanged.

## Key references

- Action enum and mapping: `src/share_limit_action.zig`
- Inactive clock and upload observation: `src/daemon/torrent_session.zig:1115-1205`
- Limits, effective values and actions: `src/daemon/session_manager.zig:3303-3455`
- Schema migration: `src/storage/schema.zig:12,84-90`
- Persistence: `src/storage/torrent_store.zig:89-101,457-466,694-710,939-968`, `src/storage/state_db.zig:50-62`, `src/daemon/torrent_restorer.zig:419-431`
- WebAPI: `src/rpc/handlers.zig:691-692,1383-1404`, `src/rpc/compat.zig:180-195`, `src/rpc/torrent_list.zig:710-725`
- Preferences/config: `src/daemon/preferences.zig:28-29`, `src/config.zig:283-285,588-589`, `src/main.zig:628-629`
- TUI: `src/tui/settings.zig:94-99`, `src/tui/model.zig:195-200,1379-1428`, `src/tui/render.zig:1047-1056`
