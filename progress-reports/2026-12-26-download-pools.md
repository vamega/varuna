# Remaining transfer allocations

Starting at `3ccf6bb3` after the [first allocator changes](2026-12-26-transfer-allocators.md).
Same Linux x86-64 loopback harness, Zig 0.17.1 fast, system c-ares and
BoringSSL, glibc and io_uring. No encryption or trackers. All transfers
use fresh daemon pairs and compare the output with the source.

## What the counters mean

Count malloc, calloc, realloc and aligned requests from both the daemon
and linked libraries between connect and completion. Group by exact size
and caller. A resize counts its new requested size, including bytes that
may already exist. This is cumulative demand, not simultaneous live
memory, bandwidth, or bytes obtained from the kernel. The 64 MiB file
was in tmpfs. The progress client polled every 5 ms. Faster transfers
usually need fewer polls.

In the first 64 KiB piece TCP profile of the baseline:

- **Downloader**. 1,024 requests of 65,536 bytes held incoming data.
  1,024 requests of 256 bytes each held the piece header and four
  entries in each metadata column. The 16 KiB wire blocks land in
  the payload directly. There were also 35 disk spans of 304 bytes and
  35 file requests of 120 bytes. The rest included connection setup,
  status polling and shared libraries. For 1 MiB pieces the same file
  needs 64 payloads and 64 metadata blocks of 2,656 bytes.
- **TCP seeder**. 18 calls requested 19,059 bytes. One 16,397 byte
  allocation is the first buffer from the existing message pool. It
  holds a standard block plus 13 bytes of framing. Three send states
  of 208, 264 and 368 bytes account for another 840 bytes. The
  remaining 14 requests total 1,822 bytes. Warming these pools before
  use would shift work to startup for every daemon.
- **uTP seeder, 1 MiB pieces**. Most bytes come from growing a
  per-connection queue of application data waiting for the transport
  window. The first run grew that queue ten times up to 1,497,446
  bytes. Separate retransmission records and the receive buffer
  account for some of the rest.

See `src/io/buffer_pools.zig:174,302`, `src/io/event_loop.zig:4105`
and `src/net/utp.zig:594` on the baseline.

## Per-change results

Medians for 64 MiB. Allocation profiles used CPUs 4–7 and three trials
per case. Timings used CPUs 0–3 without instrumentation and 12 trials
per build, alternating ABBA and BAAB. CPU is the sum for the two
processes sampled at 10 ms resolution. RSS is each process's own high
water mark. Throughput is sensitive to timer and polling delays on
these short transfers.

### 1. Piece metadata

Keep at most one idle allocation per power-of-two block count from 1
to 256. This costs at most 21,304 bytes of idle metadata on this build,
plus the slots. Other sizes and concurrent excess use the backing
allocator. Reinitialize every header and block state. Unreceived
delivery records are never read. The first sampled 64 KiB TCP transfer
went from 1,024 metadata requests to four. The 1 MiB case fell from
64 to two. Payload ownership is unchanged.

See `src/io/downloading_piece.zig:296,316,344,622,650` and
`src/io/peer_policy.zig:267,1060,1082`. 82 focused tests passed
and two mutations were caught.

| Piece size and transport | Calls, seed / leech | MiB/s | CPU s | Peak MiB, seed / leech |
|---|---:|---:|---:|---:|
| TCP 64 KiB | 18 / 2239 → 18 / 1222 | 1257.4 → 1251.8 | 0.110 → 0.110 | 33.25 / 33.87 → 33.13 / 33.84 |
| TCP 1 MiB | 18 / 273 → 18 / 255 | 442.9 → 448.4 | 0.120 → 0.120 | 35.67 / 37.73 → 35.64 / 38.18 |
| uTP 1 MiB | 39 / 763 → 39 / 690 | 151.7 → 156.0 | 0.580 → 0.560 | 35.93 / 34.03 → 35.95 / 33.94 |
