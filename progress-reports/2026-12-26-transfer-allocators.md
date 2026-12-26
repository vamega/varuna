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
