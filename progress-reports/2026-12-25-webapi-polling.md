# WebAPI polling on large collections

The original daemon took 1.20 ms for an unchanged sync of 512 seeds and
41.98 ms for 513. Both replies were 816 bytes. The extra pass split the
reply into small writes. Varuna now keeps short fragments across yields and
requests TCP_NODELAY on accepted WebAPI sockets. The medians are 0.82 and
0.82 ms. A five-row change with 32 URLs per torrent also crossed the 16 KiB
flush threshold. Buffering alone still took 51 ms in a trial. With both
changes the 22,928-byte response took 5.58 ms, down from 46.41 ms originally.
The server continues to yield after each bounded scan and stream large bodies
(`src/rpc/server.zig:355,551,684`, `src/rpc/sync.zig:135,200`).

## Results

Compared `2821e914` with the updated daemon using the same
[polling driver](../perf/README.md#webapi-polling) on Linux with io_uring,
Zig 0.17.1, `-Doptimize=fast -Dtls=system_boringssl`, persistent loopback
connections and two physical cores shared by the driver and daemon.
Each cell is the median of three run statistics, reversing build order in
the middle run. Each run used three warmups and 21 samples per case.
Other checks ran on the machine, so absolute timings can vary. The
driver checks all synthetic seeds before and after
polling and validates the sync changes (`src/automation/polling.zig:52`).

4,000 idle seeds, 1,500 pieces each, one shared tracker URL, no announces.
All values are milliseconds before → after. CPU is main-thread runtime.
The three-client row covers the entire group.

| Request | Median elapsed | p95 elapsed | Median CPU |
| --- | ---: | ---: | ---: |
| Transfer summary | 7.91 → 0.63 | 8.65 → 0.77 | 7.81 → 0.60 |
| First 50 torrents | 8.75 → 0.35 | 9.56 → 0.42 | 8.53 → 0.27 |
| First 50 by name | 11.80 → 5.08 | 12.58 → 5.27 | 11.62 → 4.90 |
| First 50 by download speed | 9.52 → 2.90 | 10.03 → 2.98 | 9.34 → 2.74 |
| Category with no matches | 7.67 → 0.55 | 8.13 → 0.70 | 7.54 → 0.51 |
| Sync, unchanged | 42.04 → 8.83 | 43.89 → 9.22 | 12.38 → 8.66 |
| Sync, one changed torrent | 42.83 → 9.12 | 45.75 → 9.38 | 14.18 → 8.96 |
| Sync, five changed torrents | 42.74 → 8.79 | 43.78 → 9.72 | 12.56 → 8.68 |
| Sync, three concurrent clients | 46.01 → 22.69 | 49.95 → 23.44 | 36.90 → 22.46 |

At 10,000 idle seeds with the same piece and tracker counts, the median
first page took 18.43 → 0.29 ms and the transfer summary 19.48 → 2.26 ms.
Unchanged sync took 42.93 → 16.97 ms elapsed and 28.87 → 16.85 ms CPU.
Three clients took 71.91 → 42.03 ms elapsed and 71.26 → 41.80 ms CPU
for the group. At one poll per second each, that is about 4.2% of one
core. The group still processes the collection three times.

The 4,000 one-piece case was noisy. Median unchanged sync CPU in the
first three runs went from 6.93 to 8.21 ms. Four extra alternating runs
gave 6.10 → 6.08 ms CPU and 41.97 → 6.26 ms elapsed. There is little
piece work to save here. The reliable improvement was in elapsed time.

Transfer summaries read byte totals and speeds directly. Plain pages copy
only the requested hashes. High offsets still walk earlier keys. Filtered
and sorted queries read the fields they need and can fall back to full
stats for complex sort keys (`src/daemon/torrent_session.zig:1971,1991`,
`src/daemon/session_manager.zig:1955`, `src/rpc/torrent_list.zig:61,275,653`).

In `zig build bench` with the same build flags, 10,000 repeated reads of
a 10,000-piece torrent averaged 20,803 → 55 ns for selected size plus
completed bytes and 4,734 → 10 ns for availability. Checksums matched.
Selected bytes reuse the maintained counts and correct for the last piece.
Availability still scans after a change in peer inventory
(`src/torrent/piece_tracker.zig:264,275,593,638`).

The separate in-process `varuna-perf sync_delta` workload at 4,000 torrents
used six allocation calls per additional iteration in both builds, comparing
25 with 50 iterations. Peak tracked memory increased by 64,000 bytes, or
16 bytes per session. This workload includes setup, reuses its original
response ID and excludes HTTP buffers.

## Polling during a transfer

A separate loopback check used 4,000 idle seeds and one 128 MiB TCP
transfer to a fixed updated receiver. A client requested sync every
100 ms on the sender. Another requested the version every 5 ms in both
the control and sync runs. Each completed transfer was checked byte for
byte. After warmup, two rounds in opposite build order gave ten samples
per condition. These are medians across the completed rounds.

| Seeder | MiB/s without sync | MiB/s with sync | Median sync | Version probe p95 with sync |
| --- | ---: | ---: | ---: | ---: |
| Original | 214.9 | 215.2 | 10.77 ms | 2.27 ms |
| Updated | 210.8 | 212.3 | 7.11 ms | 0.88 ms |

During the second round one control transfer from the original seeder
stalled at 40% and timed out after 15 seconds with sync off. The entire
original-seeder block passed on retry. The cause is unknown. Throughput
varied more between trials than between conditions. Version probes include
client and scheduling delays and give only a proxy for event-loop latency.

## Checks

The default `zig build verify` run passed all 36 checks, including the
qBittorrent comparison, syscall tracing, simulation and property tests.
The documented `perf-large-install` command also ran with 513 seeds.

The piece model checks 2,000 random command sequences including rechecks,
restores, wanted masks and peer arrivals and departures. Nine targeted
mutations were caught, including sending short fragments, leaving Nagle
enabled and retaining stale availability. The longer simulation passed
257 seeds covering 40 virtual hours. The extra socket operation changed
simulation timing. The old short run missed rate-limited completions, so
`--pick` selected 22 seeds from 60. Replaying them twice with `--require`
covered every required event, including five rate-limited completions.

## What to try next

The [follow-up measurements](2026-12-25-incremental-sync.md) cover 6 and 7.
Global totals remain deferred until Prometheus work begins.

6. **Tracker membership** is the first candidate for tracker-heavy installs.
   With zero, one and eight URLs per torrent, unchanged sync used 6.90,
   8.66 and 15.17 ms of CPU. This includes URL handling and hashing as well
   as building the reverse index (`src/rpc/sync.zig:234-249`). Measure these
   separately before choosing how much to retain. Test tracker edits,
   metadata arrival, removals and overlapping clients.
7. **Change tracking** would help frequent polls of mostly idle collections.
   The unchanged and five-change CPU times are nearly identical. A version
   per row can save hashing but still needs a full walk. A bounded change
   journal could skip the walk. Test replay against full snapshots before
   relying on it, especially across removals and missed updates. Prioritize
   this for many clients sharing the same mostly idle state.
8. **Global WebAPI totals** can wait. A 0.60 ms scan once a second takes
   about 0.06% of one core here. Future [Prometheus metrics](../docs/native-api.md#share-measurements-with-a-future-prometheus-endpoint)
   should count payload events independently of the set of loaded torrents.
