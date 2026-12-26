# Memory and data locality in Varuna

December 26, 2026 · commit `aaa508bb` · Linux x86-64 · Zig 0.17.1

Start with the uTP packet pool for an idle daemon, v1 metainfo for a large
collection and the peer scan for active downloads. For predictable peak
memory, account for buffers between allocation and the last send or disk
completion. The SIMD work with the best evidence is updating piece
availability when peers join.

This evaluation describes the original algorithms and defaults at the
commit above. See the [subsequent changes and benchmarks](../progress-reports/2026-12-26-locality-implementation.md)
and [libc allocation census](libc-allocations.md) for the implementation.

| Order | Change to try | What would justify shipping it |
|---|---|---|
| 1 | Lower initial uTP memory using the existing setting | Reduced idle RSS with acceptable packet-pool growth pauses and throughput at peak load |
| 2 | Share immutable v1 bytes and release WebAPI spills promptly | Lower collection and post-request RSS with lifetime and failure tests passing |
| 3 | Limit piece cleanup to the owning torrent and add a block cursor | Less CPU per GiB with correct cancellation and peer reuse under simulation |
| 4 | Charge live transfer and response bytes | Bounded high-water marks, fair progress and no stalled transfers under slow writes and sends |
| 5 | Narrow large file lookups, mask picker candidates, vectorize inventory updates | Improvements on the target mix of multi-file torrents and peer churn |
| 6 | Split selected peer fields and use smaller queue entries | Remaining scans and queue copies are material in whole-daemon profiles |

## What changes resident memory

Each cell is **daemon RSS in MiB after WebAPI polling** for 2,000 single-file
v1 seeds with 1,500 pieces each. Values are medians of three fresh processes,
with the full observed range in parentheses. Every run listed all 2,000
seeds in the expected state. The initial packet pool varies independently
of the 256 MiB growth limit. Both transports remain enabled.

| Loaded session | 64 MiB initial uTP pool | 8 MiB initial uTP pool |
|---|---:|---:|
| Current ownership | 365 (350–370) | 298 (290–309) |
| Borrow v1 input at startup | 280 (273–285) | 223 (208–230) |

The two changes together saved **142 MiB, about 39%**, on these fixtures.
That is a difference of medians. Startup concurrency and allocator retention
vary. A collection of tiny torrents will get much less from sharing input.
At 1,000 seeds with one piece each, post-poll RSS was 115 MiB with the
current defaults and 116 MiB with borrowing alone.

### 1. Reduce the upfront cost of uTP

The harness logged in before the first sample. DHT, PEX and announces were
off. Changing only `network.utp_packet_pool_initial_bytes` gave these results.

| Initial packet bytes | RSS before adding torrents | Slots in a separate pool probe | Live bytes requested by pool |
|---|---:|---:|---:|
| 0 | 28.5 MiB | 0 | 0 |
| 1 MiB | 29.6 MiB | 1,659 | 1,151,832 |
| 8 MiB | 37.4 MiB | 13,240 | 9,175,144 |
| 64 MiB | 99.5 MiB | 105,860 | 73,084,176 |

The default probe made 105,861 allocation calls, plus resizes or remaps.
Each packet gets a separate allocation. The difference between requested
bytes and the capacity metric includes a growing slot array. The metric
counts only payload capacity. See `src/main.zig:257–276`,
`src/net/utp_packet_pool.zig:79–106,139–203` and `src/config.zig:376–388`.

The first configuration to test in deployment is the existing option

```toml
[network]
utp_packet_pool_initial_bytes = "8MiB"
```

On three 64 MiB uTP transfers per setting, median seeder/leecher peak RSS
fell from 105.8/103.7 to 43.6/41.7 MiB. Median throughput was 123 and
127 MiB/s respectively. The ranges overlapped (107–126 and 124–142).
All six downloaded files matched. These runs establish the memory saving
on one connection. They cannot establish throughput parity on a busy WAN.

Use stable slabs per size class and a free stack of indices. Grow the
class under pressure, keeping room for control packets. The current mixed
growth can spend much of the remaining budget on other classes. A zero
start shifts an 8 MiB growth and thousands of allocations onto a live
path. Before changing the default, exercise many connections, loss,
retransmits and a closed receive window. Track per-class in-use peaks,
growth latency, failures and p99 event-loop pauses. Keep handles valid
through both retransmission and kernel ownership.

### 2. Give one owner to immutable metainfo

`TorrentSession.create` copies the input. The start worker calls
`Session.load`, which duplicates it into the session arena and copies the
v1 hash table to a separate heap allocation. A full seed releases that
working table. The two encoded copies remain. See
`src/daemon/torrent_session.zig:699,1372–1383,2507–2511` and
`src/torrent/session.zig:91–137,181–221`.

A separate counting allocator over libc measured the following **live
bytes of one loaded Session**, excluding its caller's input, file store,
tracker, SQLite and HTTP buffers. The synthetic path and names were short.

| Pieces | Encoded input | Loading for download | After freePieces | Seed borrowing input |
|---:|---:|---:|---:|---:|
| 1 | 90 | 786 | 766 | 1,056 |
| 1,500 | 30,076 | 75,176 | 45,176 | 1,056 |
| 20,000 | 400,078 | 1,000,178 | 600,178 | 1,056 |

The bytes saved can exceed one copy because the first large allocation
also determines arena capacity. The experiment changed only the start
worker's load for torrents without a v2 hash. Keep an owning loader for
callers that discard their input. Borrow only from a stable immutable
owner, covering delayed starts, failed starts, removal, export, BEP 9,
recheck and resume. `saveHashes` frees and replaces the v2 backing bytes
(`src/daemon/torrent_session.zig:4139–4151`). A raw borrowed slice there
would dangle. Retain the original generation or keep v2 and hybrid separate.

As a second step, consider using the v1 hash slice directly while preserving
the logical verification state. The fallback in `Session.pieceHash` already
reads the original bytes. Preserve the distinction between verified and
unchecked data, including verification on first upload after skip checking.

**Many files have a separate cost.** The bencode tree is temporary, but
freeing its nodes in a long-lived arena cannot reclaim most of them after
later allocations. A probe gave the parser its own temporary arena, discarded
it after parsing and counted retained session bytes. For 1,000 one-byte
files that reduced 804,308 to 392,520 bytes. For 10,000 files it reduced
5,545,346 to 3,916,020. Measure peak during parsing too. Check every path,
tracker URL and piece layer for references into the disposable tree before
shipping this (`src/torrent/metainfo.zig:199–210,412–451`).

## Live data needs its own budget

Keep the **16 KiB wire block**. The 64-request download target represents
at most 1 MiB of ordinary requested payload per peer. The message pool
already fits one such block plus 13 bytes of framing and retains at most
32 spares, about 512 KiB. Long messages get their own allocation. The
upload path accepts requests up to 128 KiB and caps requests waiting on
the upload limiter at 512 per peer. These bounds leave out larger backing
allocations with different lifetimes.

| Path | Where memory goes | Recommended change |
|---|---|---|
| Peer download | One current piece and up to three prefetched pieces. Shared downloads allocate a whole exact-sized buffer, block records and a wrapper. Hashing and writes can outlive the peer's work. | Charge each distinct buffer once before claiming a piece. Hold its charge through hash and write completion or cancellation. Reduce prefetch first under pressure. |
| Seed upload | A cache miss reads an entire piece. Duplicate requests can follow a pending read. A slow vectored send retains the backing piece. | Limit live bytes and outstanding spans globally and per peer. Keep existing coalescing by torrent and piece. For verified data, try range reads on isolated requests and whole pieces for sequential bursts. |
| Web seed | Up to 16 slots, normally targeting 16 MiB each. Whole pieces can take a run past the target. The handler duplicates each piece before handing it to the hasher. | Budget the run and downstream data together. First transfer ownership directly for a single exact-sized piece. For larger runs test slices against the risk of one slow write pinning the entire run. |
| Recheck and v2 | Recheck already has shared read and byte thresholds. The v2 cache limits the number of trees to 32 per torrent. Tree sizes vary with file geometry. | Extend byte accounting to tree storage and temporary hashes. Keep recheck concurrency unchanged until there is measured headroom. |

For scale, 128 distinct 4 MiB reads hold 512 MiB for 2 MiB of requested
16 KiB blocks. This is arithmetic for a scattered workload, not a measured
peak. Retain whole-piece verification for unchecked seeds and v2 padding
rules. Ensure forward progress when one valid piece exceeds a soft target.
Do not release credits while a backend, retry, hasher or send still owns data.

The daemon maps a 64 MiB piece cache by default even when the configured
size is zero. Pages become resident as touched. The heap fallback retains
up to another 64 MiB of **free** storage, at most eight buffers per size.
Neither limit caps in-use memory. Classes jump from 16 to 64 to 256 KiB,
so 32 and 128 KiB pieces can use twice the requested capacity. Add those
classes if a size histogram supports it. Above 8 MiB the pool uses exact
sizes. Track requested, rounded, retained and live bytes separately.

Code paths include `src/io/peer_policy.zig:28–32,261–285,529–538,574–586,655–706`,
`src/io/downloading_piece.zig:260–298`, `src/io/seed_handler.zig:201–216,241–366,402–476`,
`src/io/event_loop.zig:3452–3459`, `src/io/buffer_pools.zig:13–73,139–198`,
`src/io/web_seed_handler.zig:18–26,136–175,443–480`, `src/io/recheck.zig:18–30`
and `src/io/hash_messages.zig:31,186–190`.

A loopback check also found a cost to large pieces. Each row is the median
of three fresh TCP transfers of the same 64 MiB payload with standard
16 KiB blocks. The upper end of the range costs memory even with one peer.

| Piece size | Seeder peak MiB | Leecher peak MiB | Leecher CPU seconds |
|---|---:|---:|---:|
| 64 KiB | 32.4 | 30.8 | 0.12 |
| 256 KiB | 32.3 | 31.6 | 0.09 |
| 1 MiB | 34.9 | 33.8 | 0.08 |
| 4 MiB | 49.8 | 42.0 | 0.09 |

Piece length is fixed by the torrent. For creation, measure the smaller
metadata and verification cost of large pieces against these buffer costs
and time to first completed piece. This sample gives no universal optimum.

## Eliminate broad scans before changing layout

### Piece completion

On a TCP download with 64 KiB pieces, `detachAllPeersExcept` accounted
for 16% of efficiency-core and 51% of performance-core user cycle samples
from the two daemons. The latter had only 484 samples. These are different
CPU populations. The function walks all 4,096 slots when one piece finishes
and can compact unrelated prefetch lists. A single connection pays for
the maximum number of peers.

The event loop already knows the slots for each torrent. In an isolated
benchmark with a single matching pointer, empty prefetch queues, shuffled
slots and a checksum in place of the idle callback, restricting iteration
to 100 slots took 0.32 µs versus 27.4 µs. For 500 it took 1.89 µs versus
27.8 µs. These are per-call medians, including the current cleanup logic.

First guarantee membership. `peer_slots.append` can fail and leave an
unindexed peer. Reserve before publishing the peer or fall back to a full
scan on incomplete membership or a missing context. Verify callback
reentrancy, swap removal, slot reuse, teardown, endgame duplicates, web
seeds and prefetched references before freeing the piece. An intrusive
list of holders per piece is a further option if large individual swarms
are still costly. See `src/io/peer_policy.zig:1049–1057,1157–1178` and
`src/io/event_loop.zig:1318–1350`.

### Where a structure of arrays helps

On this build, Zig places `last_activity` at byte 1,208 of a 2,160-byte
`Peer` and `state` at byte 2,156. The full array takes 8.44 MiB and gets
initialized at startup. Three embedded I/O completions take 696 bytes per
peer, crypto 524 and opening state 184. The default connection limit is
500 and can change live. The pending send table reserves a further
4.38 MiB and the small send buffers 2 MiB. Reservation and RSS differ.

For a read-only policy predicate over state, mode, send status and activity
time, these were median nanoseconds per **whole shuffled pass**, five
trials on CPU 0. All variants visited the same indices with equal results.

| Slots visited | Current Peer array | 16-byte record | Field columns via Zig MultiArrayList |
|---:|---:|---:|---:|
| 500 | 784 | 537 | 420 |
| 4,096 | 8,461 | 4,942 | 3,825 |

Hardware counts over each complete benchmark process, including setup
and both sizes, were 6.22 million generic cache misses for the large
records, 0.53 million for compact records and 0.53 million for columns.
These counters do not measure DRAM bytes. The test omits state updates,
and the columns' advantage could shrink on a write-heavy workload.

Keep stable slots, completions, callback parent pointers and generations.
Move the few fields a policy pass actually consumes together and give them
one authoritative owner. Pilot columns for activity, rates and eligibility
if a high-frequency pass still dominates. Making all peer state columnar
would scatter the fields used together in individual callbacks. Allocate
infrequently used handshake or encryption state lazily only after measuring
the workload mix. Keep the existing dense active and per-torrent lists.
Use a free-index stack or bitmap for slot allocation and a per-peer FIFO of
indices for pending sends if the linear searches show up under backpressure.
See `src/io/types.zig:23,98–252`, `src/io/event_loop.zig:561–589,3795,3995`,
`src/io/buffer_pools.zig:527` and `src/config.zig:300`.

### Block state and attribution

`BlockInfo` uses 124 bytes on this target. A nullable delivery address
uses 116. A 4 MiB piece has 256 entries, or 31 KiB, and a SmartBan snapshot
can copy a further 29 KiB of addresses. Keep request state and the two
slot IDs dense. Store delivery identity separately, ideally as an index
into a per-piece table of immutable endpoints. Hand ownership to hash
completion. A slot ID alone can later identify the wrong peer. Preserve
address equality, IPv4 and IPv6 scope, web seeds and failure attribution.
Splitting the fields alone improves locality without reducing total bytes.

`nextUnrequestedBlock` starts at zero each time. Issuing 256 requests can
inspect 32,896 entries before the final exhaustion check. A cursor using the
same records gave these median times to reset and request every block, with
one peer, no churn and matching checksums.

| Blocks | Current ns | Cursor ns |
|---:|---:|---:|
| 16 | 93 | 36 |
| 64 | 1,275 | 182 |
| 256 | 12,881 | 821 |
| 1,024 | 169,492 | 4,757 |

Try the cursor first. Move it back on every release, peer loss, rollback
and reset. For frequent holes, compare a bitmap with word-level scans.
Retain the separate rules for endgame and one-peer retries.
See `src/io/downloading_piece.zig:14–40,83,145–164,267` and
`src/io/peer_policy.zig:632,702,756,1685`.

### File lookup

`planPieceSpansWithScratch` counts spans, then the layout can count again
and walk the files to fill the output. A prototype narrowed the v1 input
slice by binary searching monotone file **byte ends** and stopping at the
piece end, then used the existing planner and rebased indices. For 20,000
varying accesses to one aligned 16 KiB piece per file, the median ns per
plan changed as follows. The sums of the resolved indices matched.

| Files | Current ns | Narrowed ns |
|---:|---:|---:|
| 1 | 10 | 11 |
| 100 | 221 | 14 |
| 1,000 | 2,006 | 58 |
| 10,000 | 19,665 | 96 |

This is attractive for large multi-file collections. Reuse the located
range for counting and filling. Keep tiny layouts simple. Verify empty
files, boundary pieces, padding, holes, multi-span writes and v2 alignment.
End-piece values around empty files need special care. Check v2 size and
offset lookups separately. See `src/storage/verify.zig:119–127` and
`src/torrent/layout.zig:156,184,193`.

## SIMD and bitsets

### First SIMD candidate — piece availability

The current addition checks each bit and conditionally increments a
saturating `u16` counter under a mutex. The mixed-density case branches
unpredictably. An AVX2 prototype read 16 bits in wire order, selected
sixteen increments, used Zig vector saturating addition and reduced a
change mask to invalidate the distributed-copies cache. Disassembly showed
`vpaddusw`. Every counter was checked against its expected value.

| Fraction present | Scalar µs per bitfield | Vector µs per bitfield |
|---:|---:|---:|
| 1% | 15.21 | 1.30 |
| 50% | 79.90 | 1.38 |
| 100% | 19.52 | 1.38 |

These are medians of five runs, each adding the same 20,000-piece field
2,000 times with the same locking. Branch misses across the benchmark
fell from 83.9 million to 0.17 million. The counters were cache-hot, the
length was divisible by 16 and the counters never saturated. This path
runs on inventory changes. The gain will depend on churn and piece count.

First skip removing an empty old field. Compare the vector version with
word-at-a-time zero skipping and set-bit iteration for sparse fields.
For replacement, consider processing only changed words after checking
the exact semantics of removal followed by addition at saturation.
Retain a portable scalar path. Differential tests should cover uneven
lengths, final padding, MSB-first bit order, empty fields, saturation,
decrement at zero, duplicate messages, disconnection, minimum availability
and cache invalidation. Time the whole handler on x86-64 and AArch64.
See `src/torrent/piece_tracker.zig:252–280`, `src/io/protocol.zig:134` and
`src/io/event_loop.zig:2400`.

An independent memory option for idle torrents is lazy allocation of the
two-byte-per-piece availability array. It takes 5.72 MiB across 2,000
torrents of 1,500 pieces and 38.1 MiB across 1,000 of 20,000. Three base
bitmaps together use about 0.375 bytes per piece. Preserve zero-inventory
stats and handle allocation failure before accepting peer contributions.
Do this only if enough long-lived sessions have no inventory.
See `src/torrent/piece_tracker.zig:59–81,646` and
`src/daemon/session_manager.zig:4008–4016`.

### Picker and hashing

Five paired runs of the 20,000-piece picker with 50 peers gave a median
44.68 µs per claim with peers starting half full, falling to 18.95 µs
with a byte mask. With full seeds the medians were 74 and 76 ns. Both
implementations claimed all 20,000 pieces and gave matching order-sensitive
checksums in each case. The runs used the same deterministic availability
changes. This compared only the rarest-first path.

For rarest-first selection, first mask out complete, in-progress, unwanted
and uncheckable pieces a byte or word at a time. Iterate remaining bits
in order with a leading-zero count. Compute the global minimum and scan
hint over all eligible pieces before excluding pieces the current peer
lacks. Preserve the first tie, preferred pieces and sequential mode.
See `src/torrent/piece_tracker.zig:315–381` and `src/bench/main.zig:276`.

The stock SHA-1 benchmark reported SHA-NI on this host. Active SHA-1
reached about 1,824 MiB/s for 1 MiB input versus 499 for the standard
library comparison. For 4 MiB pieces v1, v2 and hybrid reached about
1,818, 1,470 and 809 MiB/s respectively. Keep the accelerated path
and streaming Merkle stack. Measure data movement and hash-worker queue
depth before spending effort on additional vector code.
See `src/crypto/sha1.zig:127–147,222–235` and `src/torrent/merkle.zig:133–170`.

## uTP transmit path

With 1 MiB pieces, flushing pending data took 32.5% and 31.5% of sampled
user cycles on efficiency and performance cores. The generic memcpy
routine accounted for another 22.2% and 12.2% across **all** callers.
Packet creation took 6.2% and 7.5%. A symbol sample alone cannot attribute
each copy to a particular queue.

1. **Calculate the window once.** The flush loop checks the window. Packet
   creation checks again, scanning outstanding packets for in-flight bytes
   and resend state. Each packet record is 64 bytes, with as many as 512
   records. Combine the decision and packet creation, keeping the existing
   checks for other callers. Consider incremental counters only after a
   differential simulation of ACK, selective ACK, loss, wrap and retry.
2. **Bound the unpacketized stream.** The packet pool covers a different
   lifetime. Put a high-water mark on the application queue and stop new
   reads before the peer stalls. Reserve space for a whole frame, write
   header and payload directly into it, then encrypt exactly once after
   admission. Keep retransmit storage and submitted buffers alive until
   each owner releases them.
3. **Measure compaction.** The current queue shifts the tail after 64 KiB
   consumed or half the array. Draining exactly 1 MiB in 1,380-byte chunks,
   with no new writes, models 7,840,820 bytes moved. Waiting for half
   reduces the model to 1,038,504. Waiting longer may grow the allocation
   when appends interleave. A segmented queue or circular buffer avoids
   moving the tail but needs a two-span packetization path.
4. **Check send queue depth.** Priority insertion and front removal can
   move 1,624-byte records. Draining 256 by ordered front removal would
   shift 50.6 MiB. This is a hypothetical backlog. Record depth and bytes
   shifted first. If material, queue small indices into stable packet
   storage, retaining priority, coalescing and connection generations.

See `src/io/utp_handler.zig:221–243,277–288,739–807`,
`src/io/seed_handler.zig:179–196` and
`src/net/utp.zig:539–544,573–589,640–652,689–702,1057–1070`.

## Allocators, queues and clients

### Server response lifetime

Eight persistent clients each fetched `pieceHashes` for the same v1
torrent with 20,000 pieces. The requests ran one at a time. Each returned
HTTP 200 and 860,001 bytes. The measurements below are for the daemon,
with an 8 MiB initial uTP pool. Both runs showed the same pattern.

| State | Run 1 RSS MiB | Run 2 RSS MiB |
|---|---:|---:|
| Before | 41.8 | 41.4 |
| One client | 46.9 | 46.5 |
| Eight clients | 82.9 | 82.6 |
| After close | 82.9 | 82.6 |
| After eight new small requests on reused slots | 64.6 | 64.3 |

A second binary reset each arena immediately after response cleanup in
`closeClient`. Both runs went from 41.8 MiB before the requests to 83.0
with eight clients and **64.7 MiB at close**, a drop of 18.3 MiB. Reusing
the slots made no further difference. This change shortens retention.
It does not reduce the peak or recover the full RSS increase. Reducing
temporary allocations in the handler is the next step.

The per-slot slab is a good fit for small requests. The 64 × 256 KiB
slabs reserve 16 MiB. The nominal limit of 64 MiB per request adds up to
4 GiB across slots, before headers or allocator overhead. These are
limits and reservations. The large response reparses metainfo under the
manager lock, builds a slice of individually allocated hex strings, then
encodes JSON. Arena free is a no-op. A closing slot saves the arena with
its spills until another request or teardown. RSS may stay high even
after the parent allocator receives the memory back.

- Release spills when the final response drains or the client closes.
  Release the stream and owned body first and keep the slab. Check partial
  sends, deferred replies, cancellation, pipelining and slot reuse.
- Stream the hex array from a lifetime-safe snapshot or write it once into
  an exactly sized response. Avoid holding the manager lock across sends.
- Add a server-wide live spill budget and test growth through resize and
  remap. The allocation path checks the cap, but slab resize does not
  repeat the check. Count alignment and spill headers separately.

See `src/rpc/server.zig:18–50,754–778,1041–1047,1094`,
`src/rpc/scratch.zig:132–136,232–307`,
`src/daemon/session_manager.zig:4020–4047` and `src/rpc/handlers.zig:1879–1896`.

### Where the current allocators work

- Release daemons use libc. The stock workload tool wraps a debug allocator
  (`src/main.zig:17`, `src/perf/main.zig:9`). In two collection runs
  with `MALLOC_ARENA_MAX=2`, virtual size dropped to 861–867 MiB from about
  1,340 MiB. RSS of 353 and 360 MiB overlapped the default range.
  There is no convincing evidence here for a global allocator change.
- The stock counters showed zero parent allocations for 10,000 request
  batches and 1,000 small API iterations with four clients. Plaintext
  seed bursts made two allocations totaling 712 bytes in 1,000 iterations.
  Cycling 5,000 piece buffers made 11 allocations totaling 5,587,408 bytes.
  Keep pooling and vectored plaintext sends. These tests exclude much
  setup and exercise limited payload bytes, disk and backpressure.
- `sync_delta` with 1,000 torrents and one tracker added 1,854,350 bytes
  and 150 allocations going from 25 to 50 iterations. That is 74,174
  bytes and six allocations per extra iteration with the same ending live
  bytes. The fixture uses a fixed 64 MiB arena. For frequent updates,
  check snapshot copying and profile the real streaming response before
  considering stable numeric IDs with generation checks. See
  `src/perf/workloads.zig:1612`, `src/rpc/sync.zig:140–166` and
  `src/daemon/session_manager.zig:1956–1964`.
- **Fix two allocation-failure paths.** The huge-page cache grants a
  range before the fallible wrapper allocation. A failed wrapper loses
  that range until reset or teardown. Return the range on error or secure
  the wrapper first. Returning a non-adjacent range can also fail silently
  if free-list insertion needs memory. Reserve bookkeeping capacity ahead
  of time or store free links inside returned space where alignment allows.
  Add failing-allocator tests for both. See `src/io/buffer_pools.zig:44–45`
  and `src/storage/huge_page_cache.zig:128`.

### Other opportunities to measure under load

| Subsystem | Evidence from layout and code | Next check |
|---|---|---|
| Peer discovery | A 168-byte candidate costs about 492 KiB for a full list of 3,000 per torrent. Lookup is linear. A DHT lookup is 84,032 bytes, including 256 candidates at 216 bytes each. | Histogram actual occupancy. Use compact endpoints, sort candidate indices and test indexed deduplication for large lists. Retain swarm identity. Consider swapping DHT output buffers on drain. |
| Trackers and hashing | A 4,112-byte HTTP job carries inline URL, cookie and headers. Hash and Merkle workers remove the first item of an array. | Measure queue length during startup and rechecks. For long queues use stable job storage with small descriptors, and a head index or FIFO ring for worker jobs. |
| Resume database | The writer checks the waiting arena against 256 MiB before cloning a change. A batch being written has a separate arena. | Account for both batches and the incoming clone. Keep the single writer and ticket ordering. Exercise slow storage and retry. |
| Terminal client | In a separate 10,000-torrent, five-iteration safe build, the first 17.4 MiB list left 13 MiB RSS with a 77 MiB peak. After deltas it used 14 MiB with a 79 MiB peak. | Keep the per-reply arena. Profile overlapping response, decoded rows and persistent strings during full refresh. Prioritize the daemon first. |

References include `src/io/peer_candidates.zig:6,17,51,105`,
`src/dht/lookup.zig:31,44,289`, `src/dht/dht.zig:957,972`,
`src/io/http_executor.zig:557,702`, `src/io/request_queue.zig:94`,
`src/io/hasher.zig:279,390–406`, `src/storage/torrent_store_writer.zig:32,99–106,153`,
`src/tui/net.zig:67,90` and `src/tui/store.zig:96`.

## What carried over to real transfers

The experimental binary restricted piece cleanup to the torrent's peer
list and removed the 64 KiB trigger for pending uTP data compaction. TCP
uses only the first change. uTP uses both, so its result cannot be
attributed to compaction alone. No other experimental changes were used.

Each row compares six stock transfers against six experimental transfers.
The first series ran under concurrent build load. The second restricted
the driver and both daemons to CPUs 0 and 2 on separate performance cores.
Other processes could still use those CPUs. The final series ran with
lighter host load and normal scheduling. Each pair of runs used the 64
and 8 MiB initial settings in that order. TCP skips the uTP pool.
All **72** output files matched the source.

| Transport and piece | CPU placement | Median CPU seconds, stock → experiment | Median MiB/s, stock → experiment |
|---|---|---:|---:|
| TCP, 64 KiB | Lighter load | 0.110 → 0.085 leecher | 834 → 894 |
| TCP, 64 KiB | Busy host | 0.200 → 0.125 leecher | 204 → 371 |
| TCP, 64 KiB | CPUs 0 and 2 | 0.205 → 0.105 leecher | 189 → 286 |
| uTP, 1 MiB | Lighter load | 0.395 → 0.415 seeder | 113 → 109 |
| uTP, 1 MiB | Busy host | 0.775 → 0.625 seeder | 51 → 60 |
| uTP, 1 MiB | CPUs 0 and 2 | 0.580 → 0.500 seeder | 67 → 71 |

CPU measures the side doing the relevant work. All three TCP series used
less median leecher CPU. The reduction was about 23% under lighter load.
The throughput ranges there overlapped (734–846 and 383–1,024 MiB/s).
This supports fixing the peer index and using it on completion, especially
for small pieces. It gives little confidence in a specific throughput gain.

The uTP CPU improvement under contention disappeared with lighter load.
Keep the current compaction trigger pending separate trials that measure
queue occupancy, reallocations and copied bytes with loss and stalled
readers. The initial packet-pool experiment is independent of this result.

## Measurement conditions and repeatability

- Intel Core i5-1235U with 12 logical CPUs, 12 MiB shared L3, AVX2 and
  SHA-NI. Linux 7.3.8. Native Zig 0.17.1 fast builds with system BoringSSL
  in the performance Nix shell, except the safe terminal-client run.
- The collection driver sampled Linux `VmRSS`, `RssAnon`, `VmSize` and
  `VmHWM` before adding torrents, after settling and after polling.
  It used the repository's existing-file fixture, skipped initial checking,
  used one shared tracker URL and ran three polling iterations. Each
  synthetic piece was 16 KiB except the final 100 bytes. File cache outside
  the process and other processes are outside this comparison. RSS
  includes shared mappings.
- For transfers, fresh daemon pairs exchanged a 64 MiB generated payload
  on loopback using tmpfs, direct peer connection, disabled encryption
  and no tracker. Timing ran from connect through the first complete
  progress poll, with 5 ms between polls. CPU seconds are per-process
  differences over that interval, with 0.01 s resolution. Peaks include
  startup and seeder verification. Each result required a byte comparison.
- Separate profiles used `perf record -F 997 -e cycles:u` across four
  transfers per transport. Reports used `--comms=varuna --percentage=relative
  --sort symbol --no-children`. Startup and rechecking are included.
  Kernel, I/O wait and unrelated processes are outside those percentages.
  Other builds ran on this host. Small differences in elapsed time are
  inconclusive. No WAN, long-lived public swarm, SSD saturation, NUMA
  or ARM measurements were made.
- Allocation probes counted requested live bytes through a counting
  allocator over libc. Type sizes came from Zig `@sizeOf` and field
  offsets from `@offsetOf`. Isolated kernels were pinned to CPU 0.
  Compare checksums as well as time. Repeated hot input and read-only
  scans are useful for selecting experiments but overstate some gains.

Starting points for a fresh baseline in `nix develop .#performance-tools`

```sh
zig build install bench -Doptimize=fast -Dtls=system_boringssl
zig build perf-large-install -Doptimize=fast -Dtls=system_boringssl -- --torrents 2000 --pieces 1500 --poll 3 --trackers 1
zig build perf-workload -Doptimize=fast -Dtls=system_boringssl -- sync_delta --iterations=50 --torrents=1000 --trackers=1
zig build measure-tui -Doptimize=safe -- 10000 5
```

The stock targets do not include the scratch variants, per-phase RSS
samples or the custom transport comparisons. One benchmark needs attention
before use. The stock `utp_outbound_burst` returned checksum zero and
`AddressFamilyNotSupported` here. Its IPv4 sender followed the path for
dual-stack sockets. Setting the fixture's source address to IPv4 loopback
gave checksum `15236499977662239309` and zero tracked allocations after
setup in 1,000 iterations. Require a nonempty receive count and byte
checks in that benchmark. See `src/perf/workloads.zig:1918` and
`src/io/utp_handler.zig:138`.

Also correct the throughput denominator in `src/bench/main.zig:250–272`.
`bitfield_scan_10k` stops on the first missing piece, so 1,000 iterations
test 500,500 positions while the work estimate charges 10 million.
The picker numbers above time completed claims directly.
