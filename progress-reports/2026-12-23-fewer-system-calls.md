# Fewer system calls for each block

## What changed

- **Hash wakeups.** Hasher threads wrote to an eventfd that nothing waited for, and every pass of the loop read it. A finished hash therefore had to wait until something else woke the loop. Now each backend has a `waker()` (`src/io/io_interface.zig:754`). In `RealIO` one read of an eventfd is armed on the ring at a time, for the pool and the hasher together (`src/io/real_io.zig:430`).
- **Empty enters.** The second `tick(0)` of a pass is now `flush()`, which does not enter the kernel if nothing is queued (`src/io/real_io.zig:282`).
- **Memory for blocks.** Messages use the buffers of `MessageBufferPool` again (`src/io/buffer_pools.zig:167`). It keeps at most 32 spare ones, 0.5 MiB.
- **Allocator.** Release builds use the malloc of the C library. Debug builds keep the debug allocator, because `verify` relies on its leak check (`src/main.zig:13`).
- **Reads for uploads.** A request that arrived while its piece was being read started another read of the whole piece. Now it waits for the first read (`src/io/seed_handler.zig:276`).

## Numbers

Release build, 256 MiB over plain TCP between two daemons on one machine, both pinned to the same four performance cores, medians of 7 runs:

| | before | after |
|---|---|---|
| Throughput | 327 MiB/s | 616 MiB/s |
| CPU, seeder | 2.42 s/GB | 0.75 s/GB |
| CPU, leecher | 3.09 s/GB | 1.90 s/GB |
| Peak memory, seeder | 94.5 MiB | 33.2 MiB |
| Peak memory, leecher | 31.8 MiB | 34.4 MiB |
| Memory with 500 idle torrents | 39.4 MiB | 40.6 MiB |

Calls for each block of 16 KiB, from a run under strace:

| | before | after |
|---|---|---|
| Seeder | `io_uring_enter` 2.07, `read` 1.03 | `io_uring_enter` 2.03, `futex` 0.07 |
| Leecher | `io_uring_enter` 2.01, `munmap` 2.13, `mmap` 1.06, `read` 1.00 | `io_uring_enter` 2.02, `futex` 0.06 |

## What was learned

- Few enters were empty: 2 % on the leecher and 1 % on the seeder. The two for each block come from a chain: the body is asked for only after the header has arrived.
- A faster loop alone made the seeder slower (up to 13 s/GB), because more requests arrived during a read, and each started its own. Look at CPU time and not only at the number of calls.
- `std.heap.smp_allocator` needed more CPU time (2.20 s/GB on the leecher) and more memory with idle torrents (46.3 MiB) than malloc.
- On a CPU with performance and efficiency cores, pin both daemons before you compare CPU time.

## What keeps it this way

- `tests/io_backend_parity_test.zig`: a finished hash wakes a loop that waits for something else.
- `tests/received_once_test.zig`: a block that arrives needs less than half an allocation.
- `tests/peer_rules_test.zig`: a piece is read once for all requests that wait for it.
- `zig build test-syscalls`: fails if the loop thread reads an eventfd more than 50 times.

## Left

- One receive for each message instead of two. This is a proposal, not built.
- An encrypted batch of several blocks is longer than a pooled buffer, so it still has one allocation.
- `SimHasher` does not wake the loop for results that it delays on purpose.
- No test notices if `flush` enters the kernel for nothing.
