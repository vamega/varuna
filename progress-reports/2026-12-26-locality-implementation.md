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

## 2. Metainfo lifetime

Loaded v1 sessions borrow stable outer bytes. v2 and hybrid loads keep
their own copy so replacing piece layers is safe. Drop the temporary
parse tree and restore hash views from immutable input on recheck.
Three runs per side with 2,000 v1 seeds, 1,500 pieces, batches of 40 and
three polling iterations gave 286.5 → 130.4 MiB median post-poll RSS
and 308.1 → 171.9 MiB median peak. All seeds became ready.

| Transport | MiB/s before → after | CPU s before → after |
|---|---:|---:|
| TCP | 482 → 534 | 0.240 → 0.230 |
| uTP | 97.1 → 104.6 | 0.940 → 0.815 |

All 24 files matched. Timing ranges overlap. See
`src/torrent/session.zig:67`, `src/torrent/metainfo.zig:208` and
`src/daemon/torrent_session.zig:1077`.

## 3. WebAPI response storage

Release request spills after the final send or close. Limit spills including
headers to 256 MiB per server, with a 64 MiB per-request payload cap.
Copy contiguous hashes under the manager lock, then format into a single
exact-sized response. In two runs each, eight persistent clients fetching
20,000 hashes one at a time added 41.11 → 1.08 MiB of daemon RSS. Both
returned 860,001 bytes per response. All 65 focused tests passed.

| Transport | MiB/s before → after | CPU s before → after |
|---|---:|---:|
| TCP | 780 → 830 | 0.160 → 0.150 |
| uTP | 119.4 → 118.2 | 0.735 → 0.740 |

All 24 files matched. The uTP difference is within the observed variation
(107–132 and 108–127 MiB/s). See `src/rpc/server.zig:754`,
`src/rpc/scratch.zig:232`, `src/daemon/session_manager.zig:4021` and
`src/rpc/handlers.zig:1884`.

## 4. Piece cleanup and block locality

Track four distinct holder slots per piece, including prefetch. Check the
actual pointer on reuse. Fall back to all peers on overflow or unknown
membership. This avoids dependence on a fallible torrent index. A cursor
tracks holes. Request scans touch 8 bytes per block. The separate endpoint
stores IPv4 or scoped IPv6 in at most 32 more bytes, down from 124 bytes
combined. At 256 blocks that saves 21 KiB before per-piece bookkeeping.

| Transport | MiB/s before → after | CPU s before → after |
|---|---:|---:|
| TCP | 801 → 1,176 | 0.155 → 0.110 |
| uTP | 149.9 → 124.4 | 0.585 → 0.685 |
| uTP, CPUs 0–3, 16 runs each | 101.8 → 110.4 | 0.845 → 0.780 |

The first uTP decline did not reproduce with fixed CPU placement. All 56
files matched. Peak RSS changed by less than 0.2 MiB in each median.
54 focused tests passed. See `src/io/downloading_piece.zig:23,86` and
`src/io/peer_policy.zig:785,1158`.

## 5. Transfer budgets

Charge uploads at allocated capacity through the last send reference. Defer
uncached reads at 128 MiB and slow uTP sends at 4 MiB queued per peer.
Limit download prefetch against assemblies, web runs, hashing and writes
at 128 MiB. Allow primary work and existing pieces to progress. These
are soft admission limits, not RSS ceilings. Give single-piece web runs
directly to hashing. Preserve huge-page free ranges even on allocator failure.

| Transport | MiB/s before → after | CPU s before → after |
|---|---:|---:|
| TCP | 720 → 997 | 0.135 → 0.120 |
| uTP | 71.7 → 82.0 | 1.205 → 1.060 |

All 24 files matched. Neither single-peer test filled the budgets.
Median peak RSS changed by at most 0.16 MiB per side. The timing ranges
overlap. Focused tests exercise admission, lifetime and allocation failures.
See `src/io/transfer_memory.zig:4`, `src/io/seed_handler.zig`,
`src/io/web_seed_handler.zig` and `src/storage/huge_page_cache.zig`.

A separate admission probe retained one 4 MiB upload per request for 64
requests, wrote the bytes, released each batch and retried. Three runs per
side measured 256 → 128 MiB live, 257.94 → 129.95 MiB process peak and
0.156 → 0.151 CPU seconds. Both served 64 with checksum 2016. This probes
the real pool and admission predicate in isolation. It does not model
network fairness. The 10-minute simulation through this stage and the
file lookup passed 648 seeds, 100 hours of virtual time.

## 6. File lookup

Search monotone byte ends in v1/hybrid and file-aligned piece ends in v2.
Try the scratch slice first. Count and allocate only on overflow.
20,000 nonsequential plans across 10,000 files took 47,118 → 175 ns
per lookup (three timed passes, CPU 0, checksum 427670000). 80 focused
tests passed. No persistent index is needed.

| Transport | MiB/s before → after | CPU s before → after |
|---|---:|---:|
| TCP | 847 → 688 | 0.160 → 0.165 |
| uTP | 24.4 → 28.8 | 1.480 → 1.465 |
| TCP, CPUs 0–3, 16 each | 335 → 308 | 0.165 → 0.170 |
| TCP, CPUs 4–7, 16 each | 184 → 176 | 0.210 → 0.205 |
| TCP, CPUs 4–7, 256 MiB, 12 each | 598 → 618 | 0.730 → 0.720 |
| TCP, CPUs 0–3, lighter load, 8 each | 749 → 860 | 0.145 → 0.125 |

All 128 files matched. The initial small-file throughput drop during
heavy contention did not repeat on the longer or quieter trials. In
the long run median seeder/leecher peaks were 32.8/32.7 → 32.7/32.7 MiB.
See `src/torrent/layout.zig:132`, `src/storage/verify.zig:114` and
`src/bench/main.zig`.

## 7. Inventory and piece selection

Visit only set candidate bits in wire order. Update full groups of 16
counters with portable saturating Zig vectors, with a scalar tail.
Three passes on CPU 0 with identical checksums and no extra persistent
storage gave 424,414 → 5,601 ns per join and leave for 20,000 pieces at
50% density. Selection took 64,125 → 26,078 ns per claim with 50 partial
peers and 90 → 73 ns with full peers. These are isolated timings on
a contended host. The bitfield scan benchmark now omits its incorrect
bandwidth estimate. 62 focused tests passed.

| Transport | MiB/s before → after | CPU s before → after |
|---|---:|---:|
| TCP | 231 → 182 | 0.200 → 0.200 |
| uTP | 38.2 → 34.5 | 1.365 → 1.395 |
| TCP, CPUs 0–3, lighter load, 8 each | 964 → 1,005 | 0.130 → 0.130 |
| uTP, CPUs 0–3, lighter load, 8 each | 91.0 → 88.4 | 0.985 → 0.970 |

All 56 files matched. Median peaks moved by less than 1 MiB per side.
The repeat uTP ranges overlap at 78–102 and 49–105 MiB/s. A small change
in either direction remains possible. See `src/torrent/piece_tracker.zig:253,365`
and `src/bench/main.zig:275`.

## 8. Peer timers

Move the two authoritative timestamps into a dense array indexed by
stable peer slot. Clear them on reuse. Most checks can skip the rest of
the peer. On this 64-bit target the peer shrinks from 2,160 to 2,144 bytes,
with 16 bytes per slot in one new allocation. Five passes over 4,096
shuffled peers with eight expired requests per scan took 188.4 → 38.8 µs
per scan, same timeout checksum. No material change to total bytes.
179 focused tests passed. See `src/io/types.zig:98`,
`src/io/peer_policy.zig:1316` and `src/io/event_loop.zig:4004`.

| Transport, 8 each | MiB/s before → after | CPU s before → after |
|---|---:|---:|
| TCP, CPUs 0–3 | 859 → 336 | 0.130 → 0.180 |
| uTP, CPUs 0–3 | 89.7 → 46.7 | 0.965 → 1.140 |
| TCP, CPUs 4–7 | 253 → 203 | 0.185 → 0.200 |
| uTP, CPUs 4–7 | 58.1 → 51.1 | 1.285 → 1.380 |

During the first run the allocator trace ran on other cores partway
through the comparison. Host load varied sharply even after pinning.
All 64 payloads matched. Repeat with one transfer at a time alternating
binaries on the same fixture before deciding whether to keep it.

The additional run alternated the two binaries after **each** transfer
on one fixture per transport, 12 runs per side on CPUs 0–3. TCP measured
259 → 318 MiB/s and 0.180 → 0.180 CPU seconds. uTP measured
31.6 → 33.5 MiB/s and 1.160 → 1.165 CPU seconds. Median peaks varied
by less than 0.4 MiB. All 48 files matched. The large drop did not
repeat with this tighter pairing. Keep the compact timers for the measured
scan benefit. No claim of higher single-peer throughput follows from it.
The host also ran other builds and simulations.

## 9. Queue locality

Use a deque of datagrams. Keep the head in place while all send slots
are busy. No additional descriptor layer is necessary. The 8,192-slot
small send pool now uses 1 KiB of bitmap storage instead of 8 KiB of
flags. With 0, 500 and 4,096 lower slots occupied, the isolated median
claim/copy/release times were respectively 1 → 6, 299 → 2 and 2,636 → 2 ns
(five runs, CPU 7). The empty pool paid a small extra cost. These short,
repetitive loops estimate the cost of searching. Their absolute timings
depend on compiler optimization and scheduling.

Fix the benchmark's IPv4 source, reject empty bursts and validate each
datagram's length and byte ramp on both builds. Five runs of 250 bursts
of 256 datagrams on CPU 6 took 1.137 → 0.419 s median. Both had 388,136
peak requested bytes after setup and checksum 10181651792197099606.

| Transport, 8 each | MiB/s before → after | CPU s before → after |
|---|---:|---:|
| TCP, CPUs 0–3 | 671 → 634 | 0.155 → 0.130 |
| uTP, CPUs 0–3 | 72.8 → 77.2 | 0.975 → 1.080 |
| TCP, alternating each transfer, CPUs 4–7 | 111 → 120 | 0.240 → 0.235 |

All 48 files matched. Median peaks in the first two rows changed by less
than 0.15 MiB per process. The uTP CPU increase on the short transfer
warrants watching alongside the burst improvement. 235 focused tests
passed plus a separate run covering slot reuse, exhaustion and retries.
See `src/io/buffer_pools.zig:511`, `src/io/utp_handler.zig:221,279`,
`src/perf/workloads.zig:1443,1927`.

The first full compile caught an unrelated queue access in the session
manager test that I changed during the deque conversion. Restored its
array access at `src/daemon/session_manager.zig:4648`. This is test-only
and has no effect on the measured release binaries.

## 10. Direct uTP framing

Reserve each frame in the application stream before changing its contents
or advancing encryption. Copy a PIECE header and the shared read buffer
directly into it. This removes one intermediate pooled buffer and one
16,397-byte malloc per full block. Three instrumented uploads per version
gave 4,262 → 198 allocation or resize calls and 68.14 → 4.16 MiB requested
per 64 MiB upload. Counts cover the entire seeder during the transfer.
These are cumulative bytes. Median process peaks moved by less than
0.4 MiB on either transport in the incremental test.

| Comparison | MiB/s before → after | CPU s before → after |
|---|---:|---:|
| TCP, framing only, CPUs 0–3 | 99.5 → 84.9 | 0.200 → 0.205 |
| uTP, framing only, CPUs 0–3 | 18.5 → 17.3 | 1.210 → 1.215 |
| TCP, original to step 10, CPUs 4–7 | 70.8 → 113.7 | 0.330 → 0.220 |
| uTP, original to step 10, CPUs 4–7 | 20.0 → 18.1 | 1.495 → 1.505 |

Ten runs per side, all 80 files matched. These interleaved comparisons
alternated ABBA and BAAB. Both builds had very wide timing ranges.
Repeat with all six orders of three builds twice each on CPUs 0–3,
12 transfers per build and transport, all 72 files matched.

| Metric | Original | Through step 9 | Through step 10 |
|---|---:|---:|---:|
| TCP MiB/s | 96.5 | 193.6 | 171.1 |
| TCP CPU s | 0.305 | 0.175 | 0.175 |
| uTP MiB/s | 27.2 | 28.5 | 33.8 |
| uTP CPU s | 1.195 | 1.175 | 1.140 |
| uTP peak MiB, seed / leech | 105.5 / 103.6 | 35.1 / 33.1 | 34.9 / 33.0 |

The uTP decline did not repeat. Step 10 changes only the uTP path.
TCP wall speed was lower than step 9 in both comparisons despite the
unchanged TCP code. In the repeat, TCP ranges were 166–244 and 118–322
MiB/s at steps 9 and 10. Avoid assigning a precise speed effect to framing
from this shared machine. 190 focused tests passed including 24 daemon
simulation seeds. See `src/io/utp_handler.zig:741,800`,
`src/net/utp.zig:573` and `src/io/seed_handler.zig:179`.

## 11. Send window

Keep the exact-size API for datagram callers. For the ordered stream,
choose the fragment length and encode the header in one call. This
scans outstanding packets once. No new counters, memory or changes to
the retransmit and probe rules. 201 focused tests passed. Mutating the
window limit made the new test fail. See `src/net/utp.zig:539,547,708`
and `src/io/utp_handler.zig:758`.

With 256 outstanding records and changing ACK flags, 200,000 decisions
took 1,144 → 658 ns each, median of six runs on CPU 7, checksum 209494992.
A lighter-load repeat of step 10 alone on CPUs 4–7 gave 82.0 → 82.5 MiB/s
and 1.050 → 1.040 CPU s on uTP. All 16 files matched.

A balanced comparison on CPUs 0–3 interleaved the original and steps
10, 11 and 12. Step 11 raised median uTP throughput from 103.2 to 112.3
MiB/s. Combined CPU went from 0.835 to 0.755 s and process peaks from
35.0/32.9 to 35.2/33.0 MiB. See the next section for all four builds.

## Allocator decision

The [libc census](../perf/libc-allocations.md) covers startup, idle, API
polls and transfer-time calls. It includes 18 byte-checked instrumented
transfers and 108 uninstrumented allocator comparisons over two CPU sets.
Keep libc. Investigate grouping piece metadata and recycling bounded
completion objects if their costs persist in larger swarms. See
`src/main.zig`, `src/io/downloading_piece.zig` and `src/io/disk_io.zig`.

## 12. Defer stream compaction until append

Advance a cursor on a partial drain. Reset it on a full drain. Reclaim
consumed space on append using the existing 64 KiB or half-full threshold.
The operation still copies only live bytes and retains the same allocation
on an empty queue. See `src/net/utp.zig:586,606,1081,2813`. A deliberate
early reset on a partial drain failed the new test.

Six runs per build on CPU 7, each with 80 drains of 1 MiB in 1,380-byte
packets, gave 7,840,820 → 0 internal bytes shifted per drain and 6.45 →
0.13 ms. With 48 interleaved 16 KiB appends, shifts fell from 18,668,396
to 13,657,380 bytes, 13.63 → 6.99 ms. Both patterns retained 1,572,992
bytes of queue capacity at both steps. The checksums were 7660800 and
13404480. The combined window, drain and mixed probe consumed 1.570,
1.484 and 0.569 CPU seconds at steps 10, 11 and 12 respectively.

### Interleaved transfer comparison

Same fixture within each transport, 12 runs per build, all 96 files
matched. The host had less competing work during this comparison.
Some trials overlapped other tests and measurements on other CPUs.

| Metric | Original | Step 10 | Step 11 | Step 12 |
|---|---:|---:|---:|---:|
| TCP MiB/s | 768.9 | 1099.6 | 1026.8 | 1051.5 |
| TCP CPU s | 0.170 | 0.125 | 0.130 | 0.135 |
| TCP peak MiB, seed / leech | 32.1 / 31.1 | 32.2 / 33.1 | 32.3 / 33.2 | 32.3 / 33.4 |
| uTP MiB/s | 104.6 | 103.2 | 112.3 | 124.0 |
| uTP CPU s | 0.805 | 0.835 | 0.755 | 0.700 |
| uTP peak MiB, seed / leech | 105.4 / 103.6 | 35.0 / 32.9 | 35.2 / 33.0 | 35.1 / 32.9 |

The final two steps only touch uTP. TCP shows variation even with no
change to the transfer path. Peak TCP leecher RSS increased by 2.3 MiB
against the original in this run. uTP throughput ranges for the original
and step 12 were 74–137 and 78–137 MiB/s. This experiment predates the
concurrent logging and TUI integration. The driver used a new daemon pair
per transfer. The measurements do not show behavior after days of churn.

Within the 12 groups of four, step 12 used less combined CPU than the
original 11 times on each transport. It finished faster in 11 TCP and
10 uTP groups. The TCP leecher used more peak memory in 11 groups.

A separate rotation on CPUs 4–7 used all ten builds through step 9,
ten checked TCP transfers apiece. Seeder/leecher median peaks went from
30.33/31.08 to 31.35/31.81 MiB. The leecher increase was present in all
ten paired groups. No individual step consistently explained the larger
2.3 MiB difference in the four-build run. Combined CPU went from 0.290
to 0.195 s and throughput from 172 to 190 MiB/s. Step 9 followed a
397 MiB/s median at step 8, but the paired speed differences ranged from
−79% to +88% with median −13%, and median paired CPU change was zero.
Host load rose from 17 to 33 during the rotation. Retest that pair.

## Integrated comparison

The last release build at `05bb36d8` includes the concurrent logging and
terminal changes from main. All six orders of the original, optimization
series alone and integrated build ran twice per transport on CPUs 0–3.
All 72 files matched. The load average ranged around 30–40 again.

| Metric | Original | Step 12 alone | Integrated |
|---|---:|---:|---:|
| TCP MiB/s | 126.6 | 177.8 | 189.5 |
| TCP CPU s | 0.285 | 0.185 | 0.190 |
| TCP peak MiB, seed / leech | 30.33 / 31.15 | 30.41 / 31.55 | 30.87 / 32.23 |
| uTP MiB/s | 34.6 | 41.8 | 44.8 |
| uTP CPU s | 1.165 | 1.030 | 1.010 |
| uTP peak MiB, seed / leech | 105.31 / 103.68 | 35.08 / 33.07 | 35.45 / 33.56 |

The integrated build consumed less CPU than the original in every group.
It transferred faster in 12 of 12 TCP and 8 of 12 uTP groups. TCP leecher
peak RSS was higher in all 12 groups. This is a consistent tradeoff.
Nine additional allocation-profiled transfers gave 181 calls per 64 MiB
uTP upload. For the full counts see the [integrated census](../perf/libc-allocations.md#calls-in-the-integrated-build).

The complete set includes 1,072 timed transfers and 27 separately profiled
transfers. All passed byte comparison. The raw archive contains the CSV
rows and versions, modified measurement drivers, allocator probe, isolated
workloads and build verification summaries. Compare within a run. Do not
sum independent RSS experiments.

## Verification

Two completed runs of `JOBS=2 zig build verify` passed all 38 default
checks, including the syscall check, peer scenarios, and WebAPI parity.
The last run used `05bb36d8`. Another main change drained tracker sockets
at shutdown. On the combined tree `2569daaa`, the uTP, tracker-shutdown
and mutation filters passed 280 tests with 5 skipped, plus all 24 short
simulation seeds. The tracker change arrived after the release builds.
These loopback transfers disabled trackers.

Two ten-minute simulations passed 648 seeds through step 6 and 179
through step 9. In scratch copies the corresponding focused tests also
caught 14 deliberately seeded faults, including early reclamation, bad
window admission, partial-frame corruption and stale peer deadlines.
This was a targeted check, not the full mutation suite.

## Runs to repeat on a quiet host

The one-minute load average exceeded 40 on this 12-thread machine. Keep the call
counts, sizes, checked payloads and copy counts. Treat throughput and CPU
rankings as provisional. No run here certifies swarm throughput or fairness.

1. Compare the original with the shipped build over both transports first.
   Repeat the last two changes on one fixture to separate the effect of
   the send window from the queue cursor. Check aggregate CPU per GiB and
   process peaks alongside the speed of each transfer.
2. Repeat the reversals on TCP at steps 6, 7, 8 and 9, and on uTP at steps
   4, 7, 9 and 10. Include the longer TCP fixture for file lookup. Check
   the upload limit with slow receivers and many peers. Single-peer
   transfers never filled both budgets.
3. Repeat the three allocator timings in rotation on idle CPUs before
   considering a new default. A longer add/remove cycle should measure steady and
   post-churn RSS. Do not use the counting library for timing.

Use the local binaries in `perf/output/locality-implementation` and
`zig-out/bin/varuna-tools` in the main checkout. The measurement archive
contains the driver patches and version key for rebuilding them if the
ignored output directory is cleaned. In the main checkout enter
`nix develop .#performance-tools`. Confirm there are no competing builds
or large transfers and record `uptime` before and after. Use the same CPU
set for all variants. This balanced sequence gives 12 fresh pairs per
build and transport. The driver runs a byte comparison for every pair.

```sh
export AUDIT_ROOT="$PWD/perf/output/locality-implementation"
order=s0,s12,s13,s13,s12,s0,s12,s13,s0,s0,s13,s12,s13,s0,s12,s12,s0,s13
export AUDIT_ARMS="$order,$order"
set -o pipefail
AUDIT_MODE=tcp_only AUDIT_LENGTH=65536 taskset -c 0-3 \
  "$AUDIT_ROOT/matched/bin/varuna-automation" perf-history 2>&1 | grep -E '^(case |audit |\$ cmp )'
AUDIT_MODE=utp_only AUDIT_LENGTH=1048576 taskset -c 0-3 \
  "$AUDIT_ROOT/matched/bin/varuna-automation" perf-history 2>&1 | grep -E '^(case |audit |\$ cmp )'
```

Here `s0` is the original, `s12` the optimization series and `s13` the
build at `05bb36d8` including logging and terminal integration. To repeat
the four builds from the step 12 table use the following order in the
same commands.

```sh
order=s0,s10,s12,s11,s10,s11,s0,s12,s11,s12,s10,s0,s12,s0,s11,s10
export AUDIT_ARMS="$order,$order,$order"
```

For any two adjacent steps replace the order with eight alternating
groups in ABBA, BAAB order, e.g. `s6,s7,s7,s6,s7,s6,s6,s7` four times.
For the allocator check use `alloc-perf/bin/varuna-automation` under
the same root with `jemalloc` and `mimalloc` set to the paths in the
corresponding `.lib` files. Leave `libc` unset. Use this order on both transports.

```sh
export jemalloc="$(cat "$AUDIT_ROOT/jemalloc.lib")"
export mimalloc="$(cat "$AUDIT_ROOT/mimalloc.lib")"
unset libc
export AUDIT_ARMS="$(grep '^case tcp_only ' "$AUDIT_ROOT/allocator.ab" | cut -d' ' -f3 | paste -sd, -)"
```

If a drop repeats, alternate the builds again with a longer payload and
profile the affected path before attributing the difference to a specific
change.
