# Where Varuna calls libc

This census predates the three [transfer allocator changes](../progress-reports/2026-12-26-transfer-allocators.md).
See the [download pool and polling measurements](../progress-reports/2026-12-26-download-pools.md)
and [steady transfer measurements](steady-allocations.md)
for the subsequent results. The site counts, request sizes and line
numbers below refer to the original builds.

Measured on December 26, 2026, Linux x86-64, Zig 0.17.1 fast, system
BoringSSL and c-ares. See the [change-by-change transfer measurements](../progress-reports/2026-12-26-locality-implementation.md)
for payloads, CPU timing and caveats.

## Calls in the integrated build

Use these figures for the release build with all twelve changes and
the concurrent logging and terminal changes at `05bb36d8`. Three
additional fresh pairs per configuration, nine byte comparisons.
Each transfer carried 64 MiB. Counts include library activity and
progress polling. All rows are medians. Requested bytes include
repeated use of the same storage.

| Operation | Allocation and resize calls | Requested MiB |
|---|---:|---:|
| TCP through first API login | 14,449 | 38.32 |
| uTP through first API login | 14,453 | 46.78 |
| Settled seed, one second | 0 | 0 |
| 100 one-torrent list requests, 64 KiB pieces | 1,100 | 1.48 |
| TCP upload, 64 KiB pieces | 2,065 | 0.43 |
| TCP download, 64 KiB pieces | 7,360 | 65.30 |
| TCP upload, 1 MiB pieces | 145 | 0.04 |
| TCP download, 1 MiB pieces | 636 | 64.81 |
| uTP upload, 1 MiB pieces | 181 | 4.16 |
| uTP download, 1 MiB pieces | 1,150 | 65.49 |

In short, a quiet seed can make no calls over a short interval.
Transfers still allocate frequently, especially for small pieces.
The separate measurements below identify callers and isolate the
effect of changing the uTP framing path.

## Which allocator owns what

There are two direct uses of `std.heap.c_allocator` under `src/`.

- `src/main.zig:33` chooses the root allocator. Debug runs use the leak
  checker. All other daemon builds pass the C allocator down through
  configuration, the manager and the event loop. `src/main.zig:35,70,163`
  uses arenas for arguments, the startup summary and preferences.
- `src/sim/daemon/world.zig:34` selects it for the simulator.

The allocator is passed by value. A call to `self.allocator.create(T)`
can therefore reach malloc with no mention of libc in that file.
An arena also needs a backing allocator for growth and sometimes for
resetting retained capacity. Application calls, malloc calls, new pages
and resident bytes are four different measurements.

| Lifetime | Storage in use | Evidence in the code |
|---|---|---|
| Whole daemon | Fixed peer and completion storage, small send bitmap, per-client base slabs and log queues | `src/io/event_loop.zig:562–600`, `src/io/buffer_pools.zig:425,511`, `src/rpc/server.zig:1023`, `src/io/log_output.zig:20` |
| Recycled across transfers | uTP packet slabs, size classes for upload pieces, message and vectored send pools, optional huge-page cache | `src/net/utp_packet_pool.zig:204`, `src/io/buffer_pools.zig:13,174,271` |
| One parsed torrent or batch | Session arena, temporary parse tree, queued SQLite writer batch | `src/torrent/session.zig:83–89`, `src/storage/torrent_store_writer.zig:59,104,147` |
| One API operation | Request slab and bounded spills, separate arenas for list and sync walks, growable output writer | `src/rpc/scratch.zig:73`, `src/rpc/torrent_list.zig:46,65,210`, `src/rpc/sync.zig:121`, `src/rpc/body_stream.zig:49` |
| Independent asynchronous lifetimes | Download payload, block state, attribution, read/write completions and file-pool requests | `src/io/downloading_piece.zig:303–337`, `src/io/peer_policy.zig:1709`, `src/io/disk_io.zig:234`, `src/io/data_files.zig:428` |
| Variable queues and worker results | Per-socket application stream, growing lists and tables, Merkle work buffers and returned hashes | `src/net/utp.zig:581`, `src/io/hasher.zig:457–475` |

## Allocation census

A temporary shared library interposed the dynamic symbols for malloc,
calloc, realloc, posix_memalign, aligned_alloc and free on just the test
daemons. Counters included linked libraries. The probe counted requests
including realloc, recorded requested sizes and the immediate return
address, and forwarded to glibc. Internal library calls that bypass
these symbols and direct mappings are outside the count. Symbolized
with addr2line including inlined frames. Allocation profiling and timing
used separate runs.

The table describes the build through the deque change (`88fba1c7`),
before removing per-block uTP framing buffers. Medians of three fresh
runs per configuration. Startup ends at the first successful API login.
The one-second idle sample and 100 list calls use the seeder after the
single torrent finished checking. The transfer starts at connection
and ends at the first completed poll. Leecher counts include polling.
All transfers used 64 MiB and a byte comparison. The two TCP rows use
the same data and different torrent piece sizes. The wire block stayed
at 16 KiB.

| Operation | Allocation and resize calls | Requested MiB | Non-null frees |
|---|---:|---:|---:|
| TCP-only daemon through login | 14,448 | 37.78 | 11,414 |
| uTP-only daemon through login | 14,452 | 46.25 | 11,414 |
| Settled seed, one second | 0 | 0 | 0 |
| 100 calls to torrents/info, one torrent, 64 KiB pieces | 1,100 | 1.48 | 1,000 |
| TCP upload, 64 KiB pieces | 2,065 | 0.42 | 2,052 |
| TCP download, 64 KiB pieces | 7,366 | 65.30 | 7,323 |
| TCP upload, 1 MiB pieces | 145 | 0.04 | 132 |
| TCP download, 1 MiB pieces | 625 | 64.80 | 593 |
| uTP upload, 1 MiB pieces | 4,262 | 68.14 | 4,228 |
| uTP download, 1 MiB pieces | 1,104 | 65.47 | 1,020 |

Most startup calls came from shared libraries. The 109 calls originating
in the main TCP executable requested 31.47 MiB,
including 16 MiB for 64 base API slabs. The rest of the process accounted
for the large call count. Some statically linked code also lives in the
executable. This attribution is based on the immediate return address.

One list request averaged six arena allocations, one arena reset that
allocated, one list walk, one stream and two writer operations (including
one realloc). Passing a new arena to every handler would leave most of
that work intact. Check whether the last part can avoid retaining scratch
just before deinit, and measure a small initial writer buffer for short
lists. Preserve streaming lifetimes across sends and cancellation.

For 1,024 pieces on TCP, 7,168 of the leecher calls were accounted for
by seven sites occurring once per piece. Four allocate the exact payload,
two arrays and the downloading-piece object. The others are a SmartBan
snapshot, a write completion and a file-pool request. The seeder made
1,024 read completion allocations and 1,024 file-pool request allocations.
A single file per piece was used. Multi-file spans can multiply I/O
requests. Larger pieces shrink this overhead but raise live bytes per
assembly. Torrent creators choose piece size, so a client needs to handle
both cases.

## Direct uTP framing

The uTP seeder made 4,096 temporary 16,397-byte allocations for 4,096
blocks. In the first profiled transfer they all came from the old
`utpSendMessage` at `src/io/utp_handler.zig:803`. That buffer copied
a 13-byte header plus one wire block before copying it again into
the socket. The new path reserves a complete frame in the socket's
ordered byte queue, copies the header and block there and encrypts only
the appended bytes. It also avoids staging the block in a pooled message
buffer. The shared disk read buffer keeps its existing lifetime.

After this change, three fresh uTP uploads measured 166, 199 and 198
allocation or resize calls. The median fell from 4,262 to 198 (95%).
Median requested bytes fell from 68.14 to 4.16 MiB. The total includes
activity outside the framing code, so the median difference need not
equal the exact number of removed temporary buffers. Peak RSS need
not fall by 64 MiB. Those allocations previously overlapped very little.

The TCP upload counts stayed at 2,065 and 145. TCP download counts were
7,386 and 632. The uTP leecher counted 1,391 calls, up from 1,104. Median
leecher progress polls increased from 51 to 70 as the host slowed.
This experiment measures all traffic in each window. Polling accounts
for a variable share of the total.

See `src/net/utp.zig:581–597`, `src/io/utp_handler.zig:740–751,784–801`
and `src/io/seed_handler.zig:179`.

## Specializations identified in this census

1. Test one aligned allocation for the object and its two metadata
   arrays, keeping separate slices for hot block state and delivery
   addresses. That can avoid two calls per piece, or 2,048 of 7,366
   in the small-piece TCP case. Keep the payload independent because
   it transfers to hashing and disk writes.
2. Test bounded free lists for the 304-byte span operations and 112-byte
   file-pool request objects. Return slots on the final callback,
   including failure, cancellation and reentrant callbacks. With full
   reuse these account for roughly another 2,048 leecher calls and
   2,048 seeder calls in that case. These are ceilings, not measured
   savings. Avoid preallocating the worst case for every peer.
3. Investigate compact SmartBan snapshots for normal traffic. Preserve
   scoped IPv6 addresses across slot reuse. Keep a hard retained-byte
   limit on any future download buffer cache and compare it with libc's
   existing reuse before retaining a second copy of that capacity.

A daemon-wide arena could only reclaim memory when the daemon exits.
A per-tick arena could reclaim a still-referenced buffer. Group objects
whose lifetimes actually end together. Continue passing allocators
explicitly and using failure injection in tests.

## Allocator comparison

Keep libc as the default. On this machine both alternatives retained
more memory in the large-collection test. Neither produced a consistent
CPU or throughput improvement. The transfer timing ranges overlap.

The three columns used the same uninstrumented release binary through
the deque change. Load the alternate allocator only into each test
daemon via LD_PRELOAD. Dynamic loader binding logs confirmed redirection
of the allocation functions. This changes allocation in linked libraries
as well as Zig. It does not model replacing just the Zig allocator.

| Median | glibc | jemalloc 5.4.0 | mimalloc 3.5.3 |
|---|---:|---:|---:|
| 2,000 seeds, RSS after polls (MiB) | 121.04 | 135.65 | 176.62 |
| TCP seeder / leecher peak (MiB) | 32.35 / 32.07 | 34.34 / 35.53 | 37.73 / 35.17 |
| uTP seeder / leecher peak (MiB) | 35.10 / 33.10 | 42.72 / 37.28 | 68.57 / 42.87 |
| TCP CPU seconds, both daemons | 0.18 | 0.19 | 0.20 |
| TCP MiB/s | 189.4 | 161.7 | 152.7 |
| uTP CPU seconds, both daemons | 1.23 | 1.21 | 1.27 |
| uTP MiB/s | 31.6 | 30.3 | 25.3 |

For collections, three fresh processes per allocator, rotating order on
CPUs 10 and 11. 2,000 ready v1 seeds with 1,500 pieces, existing files,
batches of 40, checking skipped, three poll iterations. RSS ranges were
117.9–123.1, 135.4–135.8 and 171.6–177.2 MiB respectively. For transfers,
nine fresh pairs per allocator per transport on CPUs 0–3, rotating order,
64 MiB each. All 54 files matched. The host was heavily loaded. TCP
throughput ranges were 82–287, 84–228 and 95–383 MiB/s. uTP ranges were
13–51, 22–51 and 17–49 MiB/s. No tuning, long-running fragmentation or
multi-day swarm tests were performed. Revisit this choice on a dedicated
host if memory remains elevated after collection churn, if allocation
stacks dominate CPU profiles, or if measurements point to lock contention.

## Repeat under lighter load

On CPUs 4–7 with the same binaries, placement within each comparison,
order and fixtures, all 54 additional files matched. Some runs overlapped
tests on the host. This repeat also showed no consistent CPU advantage
for either alternate allocator.

| Median | glibc | jemalloc | mimalloc |
|---|---:|---:|---:|
| TCP seeder / leecher peak (MiB) | 32.28 / 31.56 | 36.07 / 35.48 | 67.89 / 67.84 |
| uTP seeder / leecher peak (MiB) | 35.23 / 33.09 | 41.77 / 37.29 | 87.90 / 73.84 |
| TCP CPU seconds, both daemons | 0.14 | 0.14 | 0.14 |
| TCP MiB/s | 839.2 | 829.9 | 830.7 |
| uTP CPU seconds, both daemons | 1.16 | 1.18 | 1.14 |
| uTP MiB/s | 77.5 | 73.4 | 76.3 |

The CPU set differs from the first experiment. Compare allocators within
a table. The two experiments cannot separate CPU placement from load.
