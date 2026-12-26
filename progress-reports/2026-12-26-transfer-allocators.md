# Allocations during piece transfers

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
