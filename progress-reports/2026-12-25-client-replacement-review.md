# Replacing qBittorrent or rTorrent on Linux

Reviewed `89f09b2a` with isolated daemons, generated data and loopback trackers.
The transfer engine is ready for a trial with a separate data directory. Keep
automatic moves and removal with files out of that trial. Follow-up changes
addressed private tracker failover and elapsed seeding time. The reproductions
below describe the original revision.

## Fix before moving a collection

1. **Protect shared files and occupied destinations.** I added two private v1
   torrents with different `source` fields for the same 8 KiB `shared.bin`,
   waited for both to seed and restarted. Deleting one with `deleteFiles=true`
   removed the path. The other still reported 100% immediately afterwards.
   In a separate run, `setLocation` for one replaced an unrelated file of the
   same name at the destination and left the other torrent without its path.
   Check ownership across active, stopped and moving torrents. Refuse conflicting
   moves and spare shared files on deletion. Test both operations across a crash.
   See `src/daemon/session_manager.zig:1120`, `src/storage/move_job.zig:933`
   and the protection during recovery in `src/daemon/torrent_restorer.zig:217`.
2. **Private tracker failover (fixed in [follow-up](2026-12-25-private-tracker-isolation.md)).** With `private=1` and two healthy HTTP
   trackers in separate tiers, both received `started`. The parser flattens
   tiers and the daemon submits every URL. Preserve [BEP 12 tiers](https://www.bittorrent.org/beps/bep_0012.html).
   For [BEP 27](https://www.bittorrent.org/beps/bep_0027.html), use one tracker
   at a time, switch on failure and drop the old peers and candidates. Report
   actual replies and errors for each tracker. See `src/torrent/metainfo.zig:436`,
   `src/daemon/torrent_session.zig:2701` and `src/daemon/session_manager.zig:2851`.
3. **Seeding time (fixed in [follow-up](2026-12-25-seeding-time.md)) and transfer totals (open).** I stopped a new seed for three seconds.
   Its `seeding_time` jumped from zero to three on resume. The share limit
   uses that clock and can pause or remove a torrent early. Persist elapsed
   seeding intervals across stops and restarts. Separate verified bytes from
   transferred bytes too. The WebAPI counted 8,192 downloaded bytes for the
   existing file while the tracker correctly saw zero. See
   `src/daemon/torrent_session.zig:921,1894,1971,2519` and `src/daemon/session_manager.zig:2516`.
4. **Make settings reliable.** One `app/setPreferences` request returned 200.
   Reading back showed that `save_path` and `encryption` stayed unchanged.
   The global `dl_limit` changed from 0 to 12345 and reverted on restart.
   Adding with `forced=true` and `autoTMM=true` left both flags false.
   Test readback, effective behavior and persistence for each supported field.
   See `src/rpc/handlers.zig:572,669,2111` and `src/main.zig:211`.

## Proposed file safety rules

These are design recommendations. The current API can still unlink shared
files or overwrite a destination.

- **Remove torrent only** should work without a warning. For **remove with
  data**, preview the whole selection together. Name every other affected
  torrent, including stopped ones, its hash, paths, bytes and how many wanted
  files it would lose. A separate hard link that survives unlinking the
  selected name still has its data. Resolve actual directory entries, including
  aliases, and include pending moves and torrents still restoring.
- Let the user **keep shared files** by default and delete only unshared
  files. For example, removing A could delete its two unique files and keep
  three files used by B and C. A client without a preview should get a 409
  with the conflicts before anything changes. A confirmation must match the
  same paths and owners when the operation runs.
- **Delete shared files too** should be a separate, explicit choice. Pause
  fully affected torrents and retain their settings. For partial overlap,
  mark lost files skipped, invalidate affected pieces and recheck what
  remains. Pause if nothing wanted remains or the missing files cannot be
  kept absent. Today even skipped files are opened and may be recreated for
  shared boundary pieces (`src/storage/writer.zig:66,103,644`). A separate
  place for those bytes is needed before promising uninterrupted seeding.
  Stop writes, persist the plan and affected torrent changes before unlinking,
  and recover the same plan after a crash.
- **Move** should check every target before changing the first file. Name
  conflicts and offer a different folder or an explicit recheck of existing
  data. Keep the original paths and data on failure. Preserve shared source
  paths by copying or decline the move. Never take equal lengths as proof of
  equal contents. Reuse requires piece verification across file boundaries.
- Enforce no replacement at the final rename too, because another process
  can create a file after the preview. For cross-device moves, copy to an
  exclusively created temporary file, sync it and publish without replacement.
  Keep a durable record of each published file before removing any source.
  On retry distinguish this job's outputs from files placed there by someone
  else. Test late collisions and crashes at each step.

## Replacement workflows

- **Migration** should start with a dry run over qBittorrent resume data or
  an rTorrent session directory. Match hashes and paths, flag renamed
  files and conflicts, preserve priorities, labels, limits and stopped state,
  and verify a second import and rollback. Today [skip checking](2026-12-24-skip-checking.md)
  helps seed existing files. It does not import client settings.
- **qBittorrent** automation can depend on [automatic management](https://github.com/qbittorrent/qBittorrent/wiki/WebUI-API-%28qBittorrent-5.0%29),
  separate incomplete and final paths, completion moves and inactive seeding
  limits. Exercise add, download, import, restart and removal in real Sonarr,
  Radarr and qui installations. The [API comparison](../docs/api-compatibility.md)
  sends representative requests. Choose a supported browser client and document
  intentional exclusions such as file renames, search and RSS. Account for
  pending URL adds that [disappear on restart](2026-12-24-small-gaps.md).
- **rTorrent** users have a terminal client in `src/tui/model.zig:901`.
  XML-RPC and SCGI compatibility are out of scope. Existing scripts can
  migrate to the WebAPI. Consider completion events, labels and views for
  users moving workflows. The [scope notes](../docs/future-features.md#will-not-implement)
  put watching and scheduling outside the daemon.
- **Deployment** needs a Varuna quick start. `README.md:1` installs qui.
  Document service startup, backup and restore, local API credentials, remote
  HTTPS termination and [DNS binding for VPN users](../docs/bind-settings.md).
  The default resolver ignores interface binding. Sites relying on
  [automatic port forwarding](https://www.qbittorrent.org/) or a proxy
  need separate setup or new support in Varuna.
  Test [lossy uTP](2026-12-24-utp-stalls.md) and [hybrid magnet verification](2026-12-24-v2-checks.md)
  before relying on those paths.

## Evidence

### Follow-up investigation

The [seedbox review](2026-12-25-seedbox-performance.md) ranks descriptor
limits, bulk queue changes and polling costs. The [tracker](2026-12-25-private-tracker-isolation.md)
and [seeding time](2026-12-25-seeding-time.md) reports describe the fixes and
their regressions. All 33 checks in `zig build verify` passed on the updated
tree. The WebAPI comparison matched 865 values within its existing exceptions.
All 33 qBittorrent transfer cases, three magnet cases and the restart tests
also passed.

The first long simulation passed 1,024 seeds. A further run found a shutdown
race in seed 1077, fixed in the tracker work. Repeating from 1025 for ten
minutes after the fix passed 1,216 seeds and reported three failures.

- **Duplicate WebAPI peer keys**. Seed 1938 fails on `89f09b2a` and the
  working tree. `sync/torrentPeers` writes `10.0.0.1:6881` twice in one
  object. A strict parser rejects the response. Decide which connection
  represents each address and port and use it consistently for full replies,
  deltas and snapshot ownership. See `src/rpc/sync.zig:502,524,583,665`.
  Replay with `zig build sim-daemon -- --seed 1938 --only 8,9,26,27,28,29`.
  [Fixed with seed 1142](2026-12-26-peer-sync-endpoints.md).
- **Unsent resume during a crash**. Seed 1342 fails with `torrent-error`
  at 146 seconds on both revisions. The simulated disk refuses syncs for
  156 seconds. Torrent 1 fails a sync at 60 seconds. A rejected preference
  request containing `max_ratio` leads the simulator to request a resume
  just before a kill at 106 seconds. Instrumenting the original revision
  showed that torrent 1's resume was still in the client queue. Only torrent
  0's resume reached the daemon. Torrent 1 correctly restored the old disk
  error. The simulator should account for requests lost at shutdown. See
  `src/sim/daemon/scenario.zig:679,861,1405`, `src/sim/daemon/api_client.zig:46`
  and `src/daemon/torrent_restorer.zig:400`.
  Replay with `zig build sim-daemon -- --seed 1342 --only 0,1,2,3,7,10`.
- **Queue transitions missed between polls**. Seed 2024 passes on the
  original revision and reports `queue-flaps` on the working tree. Logging
  the queue decisions showed torrent 1 downloading at 372.972 s. It
  finished again by 375.570 s. This freed an upload slot for torrent 2 and
  then reclaimed it. Both polls at 371 and 376 seconds saw torrent 1
  seeding. Add event-level evidence of slot changes to the simulator before
  changing queue policy. See `src/daemon/queue_manager.zig:151` and
  `src/sim/daemon/scenario.zig:1424`.
  Replay with `zig build sim-daemon -- --seed 2024 --only 0,1,3,7,8,9,11,14,16,17,18,21,23,25,28,29,30,31,32,33,34,35`.

### Original revision

- All 33 checks in `zig build verify` (quick) passed in the Nix performance
  shell. The qBittorrent 5.1.4 API check matched 866 values. Its exceptions
  include 161 missing preference fields (`src/automation/api_compat.zig:28`).
- `zig build test-qbittorrent test-magnets test-restart-e2e -j1` passed with
  qBittorrent 5.1.4, including 33 transfer cases and three magnet cases.
- With qBittorrent 5.3.1 and the same Python client, `varuna-automation api-compat`
  found 30 differences outside the accepted list, including repeated fields.
  Examples include login and duplicate-add responses, share limit actions and
  tracker errors. Varuna targets 5.1.4 (WebAPI 2.11.4).
- A separate TCP check with rTorrent 0.16.29 transferred a private 2 MiB v1
  torrent byte for byte in both directions. With Varuna seeding, the first run
  made no progress in 25 seconds. With a five-second announce interval the
  transfer started after Varuna announced again. Varuna initiated both successful
  connections. The cause of the initial delay is open. Add both dial directions
  to the repeatable suite alongside `src/automation/qbittorrent.zig:40`.
