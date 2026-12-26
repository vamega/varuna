# Measure direct TCP receives with header lookahead

Apply the [first experiment](../perf/experiments/direct-receive.patch)
then [this addition](../perf/experiments/receive-lookahead.patch) at
`9cc712c6` for single-peer benchmarking only. A vectored receive
targets the exclusive piece slice and up to 13 bytes of the next
message. Feed the surplus through the stream parser, including partial
headers and small control messages. See the patched sources
`src/io/peer_handler.zig:506,725`, `src/io/peer_steps.zig:99`.

[Transfer method](2026-12-26-encrypted-batches.md), two ABBA BAAB
rotations per size plus ABBA with libc tracing. Medians from buffered
to direct. Counts cover the whole download after connection.

| Piece | MiB/s | CPU s | Peak MiB, seed / download | Downloader calls |
|---|---:|---:|---:|---:|
| 64 KiB | 1,452 → 1,422 | 1.990 → 2.035 | 34.54 / 44.72 → 35.08 / 43.70 | 584.5 → 667.5 |
| 1 MiB | 1,355 → 1,343 | 1.830 → 1.880 | 34.79 / 42.38 → 35.15 / 43.46 | 123 → 127 |

The trial placed all 65,536 blocks directly in each run. It took
65,792–66,194 receives at 1 MiB and 103,670–106,965 at 64 KiB.
A preliminary 1 MiB run with counters in both builds saw 65,726–65,862
receives in the control. The initial comparisons with and without
control counters favoured direct throughput by 2.0% and 1.2%. That
did not repeat in the larger samples. Timing ranges overlapped.
Another verification ran concurrently. All 64 files matched.

Keep this experimental. The increased CPU and mixed timing offer
little reason to risk delayed cancellation, reassigned requests or
a second sender finishing a block while the first receive is pending.
Exercise those races in simulation before any deployment.
