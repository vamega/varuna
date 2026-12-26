# Adapt idle download storage to recent demand

Reuse exact powers of two from 16 KiB to 8 MiB. Ten free lists share
256 indices and 16 MiB per loop. Store links separately from bytes
on disk. Every five seconds, release the minimum number idle for the
whole preceding interval. A final completion or teardown still clears
the pool. The 128 MiB live budget is unchanged. See
`src/io/downloading_piece.zig:296,326,359` and `src/io/event_loop.zig:2614`.

Plain TCP compared with `3d63b7f1`. Calls and requested bytes count
the downloader from connection to completion. MB is decimal.

| Piece | Calls | MB | MiB/s | CPU s | Peak MiB, seed / download |
|---|---:|---:|---:|---:|---:|
| 64 KiB | 3,625 → 722 | 209 → 13.5 | 1,714 → 1,695 | 1.730 → 1.735 | 34.45 / 44.25 → 34.29 / 43.26 |
| 1 MiB | 184 → 127 | 72.9 → 12.1 | 1,560 → 1,544 | 1.750 → 1.750 | 34.71 / 43.73 → 34.71 / 41.62 |
| 4 MiB | 356 → 105 | 1,074 → 18.9 | 1,151 → 1,212 | 2.045 → 2.050 | 46.56 / 46.83 → 46.37 / 46.50 |

4 MiB payload allocations fell from 256 to four or five. Throughput
ranges overlapped. All 36 files matched, 40 focused tests passed and
four mutations were caught. The short transfers do not exercise quiet
trimming. A virtual-time unit test covers mixed lengths, high demand
and idle intervals. Measure slow storage before enlarging the cache.

Use the [transfer method](2026-12-26-encrypted-batches.md) for this comparison. Optimized builds of later changes can run on separate physical cores. Treat small timing shifts as inconclusive.
