# Keep disk records across bursts

Retain up to 256 idle disk spans and 256 file requests per loop.
Other completion pools keep their own limits. This adds up to 92.75
KiB of idle objects and 3.5 KiB of pointers on x86-64. Nothing limits
work already in flight. See `src/io/completion_pool.zig:11,44`,
`src/io/disk_io.zig:23` and `src/io/data_files.zig:94`.

Plain 64 KiB TCP compared with `e6e6b3d9`. Each of the 304-byte and
120-byte request counts fell from 2,775–3,117 to 133–180. Median
downloader calls fell from 9,107 to 3,574. Requested bytes varied
from 203 to 205 MB because the large payloads still dominate.
Throughput was 1,580 → 1,557 MiB/s, combined CPU 1.810 → 1.815 s
and peak RSS 34.51 / 42.20 → 34.45 / 42.87 MiB. The throughput ranges
overlap. Check the combined effect after changing the payload cache.

All 12 files matched. 74 focused tests passed and restoring the old
limit failed the repeated burst test.

Use the [transfer method](2026-12-26-encrypted-batches.md) for this comparison. Optimized builds of later changes can run on separate physical cores. Treat small timing shifts as inconclusive.
