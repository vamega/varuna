# Incremental WebAPI sync

This follows up on [polling tests 6 and 7](2026-12-25-webapi-polling.md#what-to-try-next).
The public `sync/maindata` response and client protocol stay the same.

* Each session caches its effective tracker list and invalidates it when
  metadata arrives or overrides change. Sync maintains both directions of
  the tracker index, so removing a torrent touches only its trackers.
  For a large shared tracker, a response keeps a copy of any remaining
  hashes before yielding mid-array. This lets another request change the
  index safely (`src/daemon/torrent_session.zig:3753`,
  `src/rpc/tracker_index.zig:55,104`, `src/rpc/sync.zig:371`).
* Sync fingerprints the inputs to an idle torrent's displayed row. A
  session instance number distinguishes a new torrent with the same info
  hash. When the fingerprint matches and the client's response ID covers
  the last change, the daemon skips building and hashing full stats.
  Active transfers and magnets awaiting metadata use full stats
  (`src/daemon/session_manager.zig:2108`,
  `src/daemon/torrent_session.zig:2074,2092`).
* A journal keeps the latest value signature or removal per key. It can
  select up to 512 recent keys directly for replay. Larger selections
  scan stable indices in batches. Above 1,000 removals, the next poll
  without an overlapping response compacts the history. Older clients
  then receive a full update. If the index runs out of memory, sync drops
  dependent revisions and requires a fresh snapshot
  (`src/rpc/sync_journal.zig:41,84,110`, `src/rpc/sync.zig:54,233,266`).

The journal records what clients observe. Intermediate changes can
coalesce. Every poll still visits all sessions to sample revisions and
sum counters. Adding a field that should trigger a delta requires checking
both the revision and the full stats hash. Global totals (8) remain
deferred until [Prometheus](../docs/native-api.md#share-measurements-with-a-future-prometheus-endpoint).

## Benchmarks

Compared `9b42e720` with both changes using the same [loopback
driver](../perf/README.md#webapi-polling), Zig 0.17.1,
`-Doptimize=fast -Dtls=system_boringssl` and Linux io_uring. The driver
and daemon shared two physical cores of an i5-1235U. Each idle seed had
1,500 pieces. The daemon sent no announces. The driver checked the
initial tracker memberships, exact changed hashes, and seed counts
before and after polling. Each case used three warmups and 21 measured
requests per run over persistent connections. Build order alternated.

The table shows the median of each statistic from three rounds after
verification finished. Values are milliseconds before → after. CPU is
daemon main-thread runtime. Three clients means the entire concurrent
group, from the first request to the last response.

| Seeds | Shared URLs | Sync request | Median elapsed | p95 elapsed | Median CPU |
| ---: | ---: | --- | ---: | ---: | ---: |
| 513 | 1 | Unchanged | 0.54 → 0.16 | 0.61 → 0.19 | 0.49 → 0.12 |
| 4,000 | 0 | Unchanged | 4.71 → 2.04 | 4.99 → 2.16 | 4.64 → 1.94 |
| 4,000 | 1 | Unchanged | 6.30 → 2.13 | 6.62 → 2.24 | 6.20 → 2.03 |
| 4,000 | 1 | One change | 6.36 → 2.18 | 6.54 → 2.40 | 6.27 → 2.09 |
| 4,000 | 1 | Five changes | 6.50 → 2.30 | 6.70 → 2.43 | 6.41 → 2.17 |
| 4,000 | 1 | Three clients | 15.81 → 4.75 | 16.96 → 4.97 | 15.67 → 4.62 |
| 4,000 | 8 | Unchanged | 10.86 → 2.08 | 12.16 → 2.32 | 10.69 → 2.00 |
| 10,000 | 1 | Unchanged | 16.56 → 6.46 | 17.72 → 6.79 | 16.44 → 6.33 |
| 10,000 | 1 | Three clients | 40.88 → 13.97 | 42.52 → 15.47 | 40.66 → 13.76 |

At 4,000 seeds the extra CPU cost of going from zero to eight shared
URLs fell from about 6 ms to 0.06 ms. The scan still costs more as the
collection grows. At 10,000 seeds, three clients polling once per second
would use about 1.4% of one core for sync. These idle results do not
predict the cost when many torrents are transferring.

Three earlier rounds ran under heavy compilation and test load. At 4,000
seeds with one URL, unchanged median latency fell from 13.31 to 5.41 ms.
With eight it fell from 21.02 to 5.97 ms. With zero, median latency fell
from 9.46 to 5.85 ms but p95 rose from 9.79 to 11.54 ms. That p95 increase
did not recur in the quieter runs. The local measurements keep all 60 runs.

### Memory

For the separate in-process [allocation test](../perf/README.md#webapi-polling),
both builds used the same `sync_delta` workload with 4,000 torrents and
0, 1 or 8 shared URLs (`src/perf/workloads.zig:1569`). Live bytes include
the sessions and warmup response. Allocation traffic per iteration is
the difference between the 50 and 25 iteration runs divided by 25.
These are tracked allocations, excluding HTTP buffers and allocator overhead.

| URLs | Extra live bytes | Allocated bytes per iteration | Calls per iteration |
| ---: | ---: | ---: | ---: |
| 0 | 141,748 | 248,754 → 250,810 | 6 → 6 |
| 1 | 942,650 | 252,134 → 254,190 | 6 → 6 |
| 8 | 3,280,008 | 1,213,426 → 265,066 | 9 → 7 |

At one shared URL the extra state costs about 0.90 MiB. At eight it
costs 3.13 MiB and saves 78% of allocation traffic per iteration.
Live bytes stayed constant from 25 to 50 iterations in each case.
The retained index grows with the number of distinct URLs and memberships.

## Checks

Three interleaved readers exposed a real error in an early version. One
reader could miss a replacement because a deletion and an addition left
the live count unchanged. The walk now also checks the deletion count.
Tests compare replayed deltas with fresh snapshots after missed responses,
overlapping writes, disconnects, tracker edits, removals and re-adds.
Other cases exercise allocation failures and a 10,000-member tracker
(`src/rpc/sync.zig:950,983,1067`, `tests/sync_incremental_test.zig:229,344`,
`tests/api_sync_export_test.zig:467`, `src/rpc/tracker_index.zig:198,271,326`).

All 46 focused tests and 36 default `zig build verify` checks passed,
including syscall tracing, property tests and the qBittorrent comparison.
Tests caught all 13 targeted mutations. A separate five-minute whole-daemon
simulation passed 244 seeds (38 virtual hours). Verification used an
isolated copy of the polling changes on `9b42e720` to exclude concurrent
terminal client work.
