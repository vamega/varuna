# Memory and locality changes

Following the [evaluation](../perf/memory-locality.md), compare each release
binary with its predecessor. Starting point caec73b5. Zig 0.17.1 fast,
system c-ares and BoringSSL, Linux io_uring on the same i5-1235U.
Use fresh daemon pairs on loopback, generated 64 MiB v1 payload in tmpfs,
no encryption or tracker, direct connection, 5 ms progress polls, then cmp.
TCP uses 64 KiB pieces, uTP 1 MiB. Each comparison alternates groups of
three in A B B A order, six transfers per side and transport. Figures are
medians. CPU is summed seeder and leecher seconds per transfer, sampled at
10 ms resolution. RSS is from Linux process status. Other builds shared
the host, so compare within rows and treat small differences as noise.

## 1. Packet slabs

One stable payload slab per growth replaces per-packet allocation. Start
with 8 MiB, replenish depleted bins, keep the 256 MiB limit. Account for
capacity and use without scanning all slots. Two logins per binary measured
99.64 → 29.05 MiB RSS before torrents. uTP seeder/leecher median peak fell
from 105.7/103.7 to 35.1/33.2 MiB. All 24 files matched.

| Transport | MiB/s before → after | CPU s before → after |
|---|---:|---:|
| TCP | 604 → 638 | 0.200 → 0.200 |
| uTP | 95.2 → 95.8 | 0.950 → 0.925 |

See `src/net/utp_packet_pool.zig:136` and `src/config.zig:388`. Check
sustained high-loss swarms before extrapolating these single-peer results.
