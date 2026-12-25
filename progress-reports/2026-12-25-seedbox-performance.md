# Where large collections cost time and memory

Astra reviewed the source at `89f09b2a` and the earlier performance reports.
I checked three findings on the working tree with temporary loopback daemons,
generated single-file torrents, queueing off and no trackers or peer discovery.
These are diagnostic timings from a **debug build under concurrent test load**.
Use an optimized build on an idle machine to decide a release budget.

## First measure success, then reduce work

1. **Count every healthy torrent and report descriptor use.** With the child
   process limited to 128 open files, 103 of 200 torrents seeded, 97 reported
   errors and the daemon held 126 descriptors at the sample. With a limit of
   1,024, all 400 seeded and the daemon held 439 to 440 descriptors. A live
   store keeps each file open, including skipped files
   (`src/storage/writer.zig:66,103,120`). The default large-install timing
   samples only the final torrent, and an error can end the wait
   (`src/automation/large_install.zig:111-132`). The earlier
   [50,000-torrent timing](2026-12-24-start-pauses.md) does not establish
   that all 50,000 were active. Record the soft limit, peak descriptors,
   errors by type and a full state count for single- and multi-file loads.
   Document service limits before building a descriptor cache. If needed,
   pin open files through pending I/O and syncs and verify identity on reopen.
2. **Batch queue changes.** Removing all stopped torrents without files in
   one request took 106, 312, 978 and 4,734 ms at 500, 1,000, 2,000 and
   4,000 torrents respectively, one run each. I checked the list was empty
   after each request. Each removal compacts the array and invalidates the
   index, which the next removal rebuilds (`src/daemon/queue_manager.zig:48,86`,
   `src/rpc/handlers.zig:506,604`). Walk a bounded batch per pass, compact
   survivors once and enforce limits once. Preserve order, errors and the
   database tickets that guard deletions. Check concurrent API latency and
   restart behavior with queueing both on and off.
3. **Make polling cheaper for large torrents.** For 400 idle seeds, going
   from 1 to 1,500 pieces raised the median `transfer/info` request from
   3.3–3.7 ms to 6.6–6.9 ms and `sync/maindata` from 7.5–8.5 ms to
   11.2–11.3 ms. Two sets of 15 requests followed two warmups per set.
   The client reused the latest RID and included JSON decoding. These
   synthetic torrents used 64-byte pieces and skip checking to isolate the
   number of entries. Both endpoints build full stats. Each call scans
   availability twice and selective torrents scan their wanted mask too
   (`src/rpc/torrent_list.zig:216`, `src/rpc/sync.zig:221`,
   `src/torrent/piece_tracker.zig:596,611,643`). Start with a counters-only
   transfer summary. Cache availability until peer inventories change and
   maintain wanted totals before considering a new sync protocol.

## Next experiments

- **Bound live upload buffers.** Many peers requesting different pieces can
  retain whole pieces through disk reads and slow sends. The pool limits
  retained free memory. Measure peak live bytes and outstanding file spans
  under backpressure before setting global and per-peer budgets. See
  `src/io/seed_handler.zig:211,268,305` and `src/io/buffer_pools.zig:13,36`.
- **Share immutable metainfo.** Both the daemon and the loaded session own
  the bencoded bytes even after releasing working hashes. At 5,000 torrents
  with 1,500 v1 pieces each, one copy of the hashes alone is about 143 MiB
  (5,000 × 1,500 × 20 bytes, an estimate). Check lifetimes across recheck,
  export, metadata exchange and v2 updates. See
  `src/daemon/torrent_session.zig:649,2248` and `src/torrent/session.zig:101,112,181`.

Defer event loop sharding, transport rewrites and larger recheck windows.
The [previous send experiments](../perf/README.md) and [recheck measurements](2026-12-24-check-pause.md)
support keeping the current design while these narrower changes are measured.
