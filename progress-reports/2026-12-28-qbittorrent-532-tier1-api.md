# qBittorrent 5.3.2 WebAPI 2.16.2 Tier 1 API gaps

## What changed

- `torrents/add` now answers like qBittorrent 5.3.2:
  `200 application/json` with `added_torrent_ids`, `failure_count`,
  `pending_count` and `success_count`; `202` while an HTTP(S) `.torrent` fetch
  is pending; and `409 text/plain` `Conflict` when nothing is added. Every
  torrent is handled before the status is chosen, so a request with more than
  16 files or 64 KiB no longer commits `200 "Fails."` before the last batch.
  `seedMode` is accepted next to `skip_checking`; either one skips the check.
- Categories carry qBittorrent 5.3.2's option fields (`download_path`,
  `ratio_limit`, `seeding_time_limit`, `inactive_seeding_time_limit`,
  `share_limit_action`, `share_limits_mode`) in memory and serialize them in
  `torrents/categories` and `sync/maindata`. `savePath` is optional on
  `editCategory` and preserved when omitted. Names that are `.`, `..`, contain
  NUL/ASCII control bytes or a `..` path component are refused.
- `num_seeds`/`num_leechs` (and properties `seeds`/`peers`) count connected
  seeds and leechers; `num_complete`/`seeds_total` and
  `num_incomplete`/`peers_total` remain the tracker scrape. `properties.peers_total`
  was reporting the seed count; it now reports `scrape_incomplete`.
- `addTrackers`, `removeTrackers` and `setTags` answer `204`; the tracker
  endpoints accept `hash`/`hashes` with `h1|h2`, `all` and `*`.
- `torrents/info?sort=share_limits_mode` is accepted.
- New `app/processInfo` (`{"launch_time":...}`) and
  `app/getFreeSpaceAtPath` (plain bytes, `-1` for an empty/unreadable path,
  400 without `path`) reuse `storage/disk_space.zig`.
- `varuna-ctl` prints an add summary and still accepts legacy replies;
  `varuna-tui` accepts the new `200`/`202`/`204`/`409` forms.
- `scripts/api_compat_client.py` records add metadata and full category
  objects instead of masking them, and covers `seedMode`, an `editCategory`
  without `savePath`, multi-hash tracker edits, `setTags` `204`,
  `sort=share_limits_mode`, `app/processInfo` and `app/getFreeSpaceAtPath`.

## What was learned

The live 5.3.2 probe produced the exact add JSON (`added_torrent_ids` first
only because QJsonObject sorts keys; array order is request order, lowercase
hex). A duplicate in a mixed request increments `failure_count`; all-duplicate
requests are plain `409 Conflict`. `202` wins over `200` when any URL is still
pending, and `failure_count` can be non-zero with `success_count` zero.

`addTrackers`/`removeTrackers` require `hash` (not `hashes`) and accept
`h1|h2`, `all` and `*`; empty `urls` still returns `204`. `setTags` requires
`hashes`. Categories return `200` with an empty text body.

`seedMode` alone only marks a torrent complete when its files exist; with
missing files 5.3.2 shows the new `missingFiles` state. Varuna models it as
skip-checking, as the API rename intends; the compatibility check adds it with
the data present.

## Validation

- `zig build test` (unit, integration, properties, sim-daemon, mutants --check)
- `zig build check-all`
- `zig build test-api-compat`: 989 values equal, no differences
- `zig build test-tui`, `zig build test-ctl-e2e`, `zig build test-syscalls`
- New mutants caught: `add-ignores-seedMode`,
  `add-streams-before-all-batches-finish`, `properties-peers-total-uses-seeds`,
  `compat-num-seeds-uses-swarm-scrape`, `connected-seed-count-skips-full-bitfield`,
  `editCategory-wipes-savePath-when-left-out`,
  `category-name-allows-dot-components`, `add-trackers-answers-200`,
  `add-trackers-applies-to-first-hash-only`, `set-tags-answers-200`.

## Remaining issues

Category option persistence is deliberately left to the Phase 2B schema v9
migration; options are in-memory only. `share_limits_mode` remains `Default`
for torrents. `getFreeSpaceAtPath` returns `-1` when the filesystem cannot be
read, matching the observed empty-path case; 5.3.2 walks up to the nearest
existing parent, which `disk_space.available` also does for absolute paths.

Key references: `src/rpc/torrent_add.zig` (add walk and JSON),
`src/rpc/handlers.zig` (add status, categories, trackers, app endpoints),
`src/daemon/categories.zig` (category options and name hardening),
`src/io/event_loop.zig` (`connectedSeedCounts`),
`src/daemon/torrent_session.zig` (Stats seed fields),
`src/rpc/compat.zig` and `src/rpc/torrent_list.zig` (peer counts and sort).
