# Allocations during piece transfers

The [follow-up measurements](2026-12-26-download-pools.md) separate
payload, metadata, control message, queue and status polling costs.

Follow-up to the [libc census](../perf/libc-allocations.md). Start at
`06c7f0d6`. Zig 0.17.1 fast, system c-ares and BoringSSL, io_uring,
glibc on Linux x86-64. Use the previous matched and allocation drivers
with fresh daemon pairs on loopback, a 64 MiB v1 file in tmpfs, disabled
encryption and trackers, 5 ms progress polls and a byte comparison.
Wire blocks stay at 16 KiB. Each step compares adjacent builds.

Each row gives medians. Calls count malloc, calloc, realloc and aligned
requests during transfer, including libraries and polling. Three profiled
transfers per build and row on CPUs 4–7. Measure speed, summed process
CPU seconds and individual peak RSS separately, uninstrumented, on
CPUs 0–3. Twelve transfers per build and row in alternating ABBA and
BAAB groups. CPU resolution is 10 ms per process. Read small speed
changes cautiously, especially on short TCP transfers.

## 1. Downloading piece metadata

Lay out the header, dense block states and aligned delivery column in
one allocation. Keep the payload separately owned for hashing and disk
writes. The 64 KiB TCP profile replaced exactly 1,024 sets of 96, 32 and
128 byte requests with 1,024 requests of 256 bytes. The saving is two
calls per piece, with no reduction in requested metadata bytes.

See `src/io/downloading_piece.zig:297,315,342,563`. The two-allocation
test failed with OutOfMemory on the original layout. It covers zero,
odd and maximum block counts, rollback and payload handoff.

| Piece size and transport | Calls, seed / leech | MiB/s | CPU s | Peak MiB, seed / leech |
|---|---:|---:|---:|---:|
| TCP 64 KiB | 2065 / 7319 → 2065 / 5280 | 1224.5 → 1264.8 | 0.120 → 0.110 | 33.16 / 33.71 → 33.18 / 34.04 |
| TCP 1 MiB | 145 / 648 → 145 / 530 | 443.3 → 436.7 | 0.125 → 0.120 | 35.60 / 37.67 → 35.63 / 38.41 |
| uTP 1 MiB | 166 / 1071 → 166 / 932 | 152.4 → 154.8 | 0.575 → 0.565 | 35.93 / 33.95 → 35.95 / 33.98 |

All 72 timings passed byte comparison. TCP with 1 MiB pieces was 1.5%
slower and the leecher peak rose 0.75 MiB. Recheck these in the final
comparison. 124 focused tests passed, five skipped. The mutation that
started blocks in the requested state was caught.

## 2. Completion reuse

Give the event loop and data file pool separate stacks of up to 32 idle
objects each. This retains at most 13,568 bytes of objects on this host
(304 bytes per span and 120 per file request), plus 528 bytes of stack
metadata. Allocate on demand and free excess slots immediately. Recycle
after the last callback or rejected submission, before invoking the
owner, so it can submit again. Reads, writes and retries share the same
span pool. In the small-piece TCP upload, requested bytes fell from
452,931 to 19,059 with no cap on outstanding work.

See `src/io/completion_pool.zig:7`, `src/io/disk_io.zig:160,235`,
`src/io/seed_handler.zig:367`, `src/io/data_files.zig:413,430` and
`src/io/event_loop.zig:843`.

| Piece size and transport | Calls, seed / leech | MiB/s | CPU s | Peak MiB, seed / leech |
|---|---:|---:|---:|---:|
| TCP 64 KiB | 2065 / 5280 → 18 / 3271 | 1215.2 → 1207.7 | 0.120 → 0.110 | 33.21 / 34.63 → 33.25 / 34.37 |
| TCP 1 MiB | 145 / 530 → 18 / 416 | 454.8 → 465.3 | 0.120 → 0.120 | 35.70 / 37.70 → 35.67 / 37.76 |
| uTP 1 MiB | 166 / 932 → 39 / 816 | 159.5 → 155.0 | 0.570 → 0.565 | 35.96 / 34.00 → 35.96 / 33.95 |

All 72 transfers matched. The uTP median decreased 2.8% with a slight
decrease in CPU time. 199 focused tests passed. Four mutations were
caught, covering capacity, callback reuse and a rejected pin.

## 3. SmartBan attribution

Keep a uniform sender inline in the pending hash map. With 64 KiB pieces
this removed all 1,024 requests for 464 bytes at the old snapshot site
in the first profiled TCP download. With mixed senders the snapshot owns
32 bytes per block instead of 116. The tradeoff is a larger map value
per capacity slot, 48 bytes instead of 16 on this target. Map growth
still allocates. The transfer benchmark has one sender. Tests cover the
mixed path and check the exact requested size.

Take the snapshot only after the hasher accepts the job. Use delivery
addresses, including IPv6 scope, even after a peer disconnects. Skip
unknown and web seed blocks. If copying a mixed list fails, keep the
entry unknown. Discard snapshots on contradictory or orphaned results.
See `src/net/smart_ban.zig:56,80,177,196,225,594,619` and
`src/io/peer_policy.zig:1053,1222,1228,1693`. The move of the
delivery type shifts the step 1 references to
`src/io/downloading_piece.zig:274,292,322,540`.

| Piece size and transport | Calls, seed / leech | MiB/s | CPU s | Peak MiB, seed / leech |
|---|---:|---:|---:|---:|
| TCP 64 KiB | 18 / 3271 → 18 / 2283 | 1247.8 → 1233.0 | 0.110 → 0.110 | 33.25 / 34.01 → 33.25 / 34.17 |
| TCP 1 MiB | 18 / 416 → 18 / 273 | 447.3 → 441.2 | 0.120 → 0.120 | 35.63 / 37.63 → 35.70 / 37.71 |
| uTP 1 MiB | 39 / 816 → 39 / 741 | 156.1 → 155.3 | 0.570 → 0.570 | 36.10 / 34.03 → 35.99 / 34.01 |

All 72 transfers matched. Throughput medians fell 0.6–1.4% while
CPU medians were unchanged. Check with the longer rotation below.
48 focused tests passed and five mutations were caught, including both
ways to lose attribution after slot reuse and a missed release when
the two hashes of a hybrid piece contradict each other.

## All three changes together

Compare `06c7f0d6` directly with `f63d984d`. Both used glibc.
The intermediate commits were `55ebf67b` and `cb8098b5`.
The 64 KiB TCP transfer dropped from seven frequent allocation sites
on the leecher to two, the payload and the metadata block. The seeder
had no site with at least 100 calls in the final sample. Total counts
still vary with progress polling and transport events.

| Piece size and transport | Calls, seed / leech | MiB/s | CPU s | Peak MiB, seed / leech |
|---|---:|---:|---:|---:|
| TCP 64 KiB | 2065 / 7319 → 18 / 2283 | 1246.6 → 1202.8 | 0.110 → 0.115 | 33.18 / 34.06 → 33.25 / 34.87 |
| TCP 1 MiB | 145 / 648 → 18 / 273 | 449.8 → 465.5 | 0.120 → 0.120 | 35.70 / 37.68 → 35.63 / 37.72 |
| uTP 1 MiB | 166 / 1071 → 39 / 741 | 146.6 → 147.2 | 0.600 → 0.620 | 35.93 / 33.98 → 35.99 / 34.05 |

For 64 KiB TCP pieces the median bytes requested from libc during the
transfer fell from 452,931 to 19,059 on the seeder and from 68,415,592
to 67,527,555 on the leecher. The file itself accounts for 67,108,864
bytes on the leecher. Cumulative requested bytes and peak RSS measure
different things. The savings here are primarily in allocator calls.
The 1 MiB uTP seeder actually requested slightly more, 4,283,849 to
4,336,086 bytes.

### Longer runs

Some 64 MiB TCP transfers took about 50 ms, others about 140 ms on
the same build. We repeated with a 256 MiB file and again with 1 GiB for
TCP. We used eight fresh pairs per build and case, twice through
0132, 1203, 2310, 3021. Each group includes every build. Columns give
medians in order of baseline, combined metadata, pools and SmartBan.
The last column compares final throughput with baseline within that
row. The long simulation ran on separate CPUs 10–11 during the 1 GiB
trials.

| File and pieces | MiB/s | Combined CPU seconds | Final vs baseline |
|---|---|---|---:|
| 256 MiB, TCP 64 KiB | 1477.9 / 1518.8 / 1543.0 / 1474.8 | 0.450 / 0.450 / 0.445 / 0.455 | -0.2% |
| 256 MiB, TCP 1 MiB | 1307.3 / 1235.5 / 1319.3 / 1288.2 | 0.460 / 0.460 / 0.450 / 0.465 | -1.5% |
| 256 MiB, uTP 1 MiB | 163.3 / 160.8 / 158.6 / 161.6 | 2.260 / 2.275 / 2.290 / 2.265 | -1.1% |
| 1 GiB, TCP 64 KiB | 1460.9 / 1488.9 / 1504.5 / 1476.7 | 1.960 / 1.950 / 1.935 / 1.955 | +1.1% |
| 1 GiB, TCP 1 MiB | 1220.0 / 1219.3 / 1211.7 / 1211.5 | 2.100 / 2.135 / 2.080 / 2.095 | -0.7% |

On 1 GiB TCP the final CPU median was 5 ms lower than baseline in
both cases, less than a clock tick per process. Median leecher peaks
were **higher**, from 37.39 to 38.31 MiB for small pieces and 39.92
to 40.86 MiB for large pieces. The 256 MiB cases moved in both
directions. No consistent peak memory or CPU saving was established.

The uTP change with pools narrowed
from −2.8% to −1.4% on 256 MiB. The metadata step on 1 MiB TCP pieces
moved from −5.5% at 256 MiB to −0.1% at 1 GiB. SmartBan vs pools for
64 KiB TCP pieces deserves attention. Throughput medians were 4.4% and
1.8% lower on the two longer files. With 1 GiB files, SmartBan was faster in two of eight
groups. The geometric mean of the eight throughput ratios showed a
3.3% decrease.

### Repeats after verification and simulation

Load rose from 2.8 to 7.0 during the first 1 GiB run on this
12-thread host. After the tests exited, load was 1.75. Repeat each
sensitive comparison with 16 transfers per build in ABBA BAAB order
four times on the same CPUs.

- SmartBan vs pools, 1 GiB TCP with 64 KiB pieces. Throughput
  **rose 1.6%** from 1,637.6 to 1,663.7 MiB/s. Combined CPU went
  from 1.750 to 1.755 s. Peak RSS stayed at 32.75 MiB on the seeder
  and rose from 38.89 to 39.94 MiB on the leecher. The earlier
  slowdown did not reproduce.
- Pools vs combined metadata, 256 MiB uTP with 1 MiB pieces.
  Throughput fell 0.7% from 162.33 to 161.21 MiB/s. Combined CPU
  went from 2.275 to 2.285 s. Peak RSS rose from 35.69 to 35.95 MiB
  on the seeder and from 33.79 to 33.99 MiB on the leecher.
  The later build was faster in five of eight groups.

For each adjacent step and for the full change, we applied the rule in
`src/automation/perf_history.zig:28,184` within a run. A warning
requires disjoint ranges and a median change over 5%. No throughput,
CPU or peak RSS comparison triggered it. Smaller effects remain
possible. Keep the previous [quiet-host checklist](2026-12-26-locality-implementation.md#runs-to-repeat-on-a-quiet-host)
for the earlier locality work.

## Verification

All 512 uninstrumented transfers and 36 allocation profiles passed
byte comparison. All 38 checks in `JOBS=2 zig build verify` passed,
including syscall policy, peer transfers and API compatibility.
All 10 targeted mutations were caught.

The 10-minute `zig build sim-daemon-long -- --jobs 2` ran 118 hours
of virtual time. 764 seeds passed and one failed. Reproduce with
`zig build sim-daemon -- --seed 663`. Daemon 1 deletes torrent 0 with
files and tries to add it again at 156.303 s. At 376 s the simulator
expects it absent and finds it listed (`torrent-not-deleted`,
`src/sim/daemon/scenario.zig:1478`). The baseline and all three
steps produced identical traces through the failure, history
`79023c38b53e2e9a`. The cause predates this work. The [subsequent investigation](2026-12-26-seed-663.md)
traced the failure to the daemon accepting an overlong directory.
