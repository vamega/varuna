# Steady transfer allocations

The [implementation reports](../progress-reports/2026-12-26-encrypted-batches.md)
start with the smaller encrypted batch pools. The results below describe
the original experiments.

Follow-up to the [download pool measurements](../progress-reports/2026-12-26-download-pools.md).
The baseline is `350aa685`. The production daemon uses
`std.heap.c_allocator` and shares the event loop across torrents
(`src/main.zig:33,181`). Two experimental builds tested whether a
few pools explain most calls.

## What happens between 20% and 80%

1 GiB v1 file on tmpfs, one loopback peer pair, io_uring, no trackers.
Linux x86-64, Zig 0.17.1 fast, system BoringSSL and c-ares. Count libc
allocation requests on all threads from the first progress reply at or
above 20% until the last query at or below 80% begins. Exclude setup,
recheck, ramp-up and finish. Three fresh pairs per case, two for 4 MiB.
Intervals vary slightly with polling. Each transfer passed `cmp`.

| Transport and piece size | Seeder calls | Downloader calls | Fresh download payloads |
|---|---:|---:|---:|
| Plain TCP 64 KiB | 0 | 4,300–4,739 | 1,519–1,679 |
| Plain TCP 1 MiB | 0 | 47–57 | 35–46 |
| Plain TCP 4 MiB | 0 | 152–153 | 150–151 |
| Plain TCP 64 KiB, 64 MiB/s upload limit | 68 | 124–142 | 4–13 |
| Encrypted TCP 1 MiB | 16,516–17,690 | 3 | 0 |
| Plain uTP 1 MiB | 33 | 57–58 | 0 |

The glibc probe recorded malloc, calloc, realloc, posix_memalign,
aligned_alloc and non-null frees with caller, thread and monotonic
time. The table excludes frees. Requested bytes include the full size
of each resize. They cannot measure live memory, memory traffic or
kernel allocations. Internal library calls can bypass interposition.

The eight uncapped plaintext TCP seeders also made **zero frees** in
these short windows. Pooled send state and references to cached pieces
survive until the vectored send completes. More peers, cold reads,
longer batches or pieces spanning more than eight files can still grow
storage. See `src/io/seed_handler.zig:45,71,315,580` and
`src/io/buffer_pools.zig:14`.

Longer windows include periodic persistence. SQLite made 66 of the 68
seeder calls and 102 of the 124–142 downloader calls at the upload
limit. On uTP it made 32 and 50 respectively. Other sources included
arena growth, resume bitfield copies and growing lists. See
`src/daemon/torrent_session.zig:4089` and `src/io/event_loop.zig:3131`.

## Checking data

A warmed `storage.verify.checkPiece` loop made zero intercepted
allocations or frees across 16,384 checks at 64 KiB and 1,024 at 1 MiB.
Half passed and half failed. A 12,345-byte control allocation before
each loop was visible. SHA-1 uses fixed state and the supplied bytes.
Job and result lists can grow independently. Whole-file v2 Merkle jobs
also allocate scratch and hash arrays. See `src/storage/verify.zig:37`,
`src/crypto/sha1.zig:22` and `src/io/hasher.zig:280,317,407,416,458`.

The seeder's **disk recheck** before connecting showed four recurring
requests per piece. At 64 KiB there were 16,384 each of a 65,536-byte
payload, 512-byte read operation, 136-byte pointer list and 32-byte
allocation consistent with one file span. The last caller resolved only
to Zig's allocator. These four sizes alone account for 65,536 requests,
including 1 GiB of cumulative payload demand. At 1 MiB the same pattern
occurred 1,024 times. At 4 MiB it occurred 256 times.

Reuse scratch in the four existing recheck slots. Start with inline
span storage via `planPieceVerificationWithScratch` and a stable read
record for the common single span. Keep overflow for fragmented files.
Return a payload to the slot only after hashing finishes. Cancellation
and teardown can outlive the slot or the recheck itself. Preserve the
shared read and byte budgets and the hasher's right to free an orphan.
See `src/io/recheck.zig:123,472,516,712,749,758,797,810` and
`src/storage/verify.zig:115,146`.

## Two experiments

**Encrypted TCP seeding.** The existing pool ends at 16,397 bytes,
one full 16 KiB block with framing. Encryption needs private writable
storage. Every observed allocation in the three middle windows went
through the copied batch path. There were 51,341 pairs of full blocks
(32,794 bytes each) and 417 triples (49,191 bytes each). See
`src/io/seed_handler.zig:145,589` and `src/io/buffer_pools.zig:174,186`.

The trial retained up to 32 of each exact size per loop, allocated
on demand. That permits 2.50 MiB of extra idle payloads at saturation.
Each run needed just one of each, about 80 KiB. All three seeding
windows fell to zero calls and zero frees. The copy and encryption
remain. Try a smaller shared byte cap before shipping, and exercise
partial sends, cancellation and peer churn.

**Plain TCP downloading.** In the first fast 64 KiB window, 1,632
payloads and 1,549 pairs of disk operations (304 bytes) and file
requests (120 bytes) explain 4,730 of 4,739 calls. Payload allocations
occurred in 89 of 332 one-millisecond bins, up to 36 in one bin.
At the upload limit they occurred in just one or two bins per run.

A piece remains live until the last disk write finishes. Work can
accumulate across receive, hashing and storage. When many pieces finish
together the idle pools drop the excess, forcing allocations on the
next wave. The current 32 slots and 4 MiB can hold 32 idle 64 KiB pieces
or four 1 MiB pieces. Only powers of two from 16 KiB to 1 MiB qualify.
Both 4 MiB runs allocated **all 256 pieces** over the whole transfer.
See `src/io/downloading_piece.zig:296,326,395`,
`src/io/completion_pool.zig:8`, `src/io/data_files.zig:430` and
`src/io/disk_io.zig:235,280`.

The second trial raised the three slot limits to 256 and the idle
payload limit to 16 MiB. It kept the same eligible sizes. Median
downloader calls fell from 4,661 to 152 at 64 KiB and from 47 to 12
at 1 MiB. Median fresh payloads fell from 1,632 to 45 and 36 to 3.
Try the small records separately first. Another 224 pairs cost at
most 92.75 KiB of idle objects plus 3.5 KiB of pointers on this build.
The larger payload cache allows up to 12 MiB of extra idle data.
Both are shared across torrents. Neither limit caps active memory.

## From peer connection through completion

These medians include warm-up and finish, excluding the initial recheck.
The seeder experiment changes only message storage. The downloader
experiment changes payload and disk request storage together.

| Profile and measured process | Calls, current → trial | Requested bytes, current → trial |
|---|---:|---:|
| Encrypted TCP 1 MiB seeder | 28,478 → 19 | 935,094,042 → 104,308 |
| Plain TCP 64 KiB downloader | 8,066 → 560 | 179,290,052 → 9,899,416 |
| Plain TCP 1 MiB downloader | 199 → 132 | 83,952,636 → 12,648,444 |

## Timing without tracing

Eight 1 GiB transfers per build and row on CPUs 0–3. Run ABBA then
BAAB, twice. A is the current daemon and B is one experiment. Medians
include transfer time from connection to the completion poll, summed
process CPU at 10 ms resolution and each process's own peak RSS.
All 64 timed transfers and 26 traced transfers passed byte comparison.

| TCP experiment | MiB/s | Combined CPU s | Peak MiB, seed / download |
|---|---:|---:|---:|
| Larger pools, 64 KiB | 1,708.7 → 1,728.7 | 1.725 → 1.715 | 33.93 / 40.87 → 34.48 / 43.41 |
| Larger pools, 1 MiB | 1,503.6 → 1,604.7 | 1.750 → 1.730 | 34.80 / 43.57 → 35.57 / 43.25 |
| Encrypted batches, 1 MiB, busy | 350.0 → 336.4 | 6.230 → 6.505 | 34.80 / 33.07 → 35.71 / 33.95 |
| Encrypted batches, 1 MiB, repeat | 348.0 → 348.7 | 6.155 → 6.155 | 34.80 / 33.05 → 35.66 / 33.93 |

Throughput ranges overlapped in every comparison. Host load rose
during runs 8–11 of the first encrypted rotation. Three of those
four were on B. The 3.9% drop did not repeat after verification
on a quieter host. Allocation counts fell much more clearly than CPU
time. Peak RSS includes initialization, recheck, live work and pages
retained by libc. Both processes ran the same binary in each pair.
The RSS differences cannot be attributed entirely to idle buffers.

The [earlier 3 MiB rise](../progress-reports/2026-12-26-download-pools.md#final-check)
is a reasonable cost on this workload. Its throughput results fit
ordinary variation. These trials cannot exclude small regressions or
predict the cost of a multi-peer swarm on slow storage.

## Payload copies

On TCP the daemon receives the body and up to four bytes of the next
length, decrypts in place if needed, then copies each accepted block
into its piece. The hasher reads that piece and disk writes reference
its spans. Plain TCP seeding uses ordinary vectored `sendmsg` with
separate framing and payload references. This avoids building another
contiguous message. It gives no guarantee of kernel zero-copy.
See `src/io/peer_steps.zig:26,78`,
`src/io/protocol.zig:195,248`, `src/io/downloading_piece.zig:138`,
`src/io/peer_policy.zig:1044,1217`, `src/io/disk_io.zig:203,248`,
`src/io/event_loop.zig:3925` and `src/io/real_io.zig:510,528,550`.

Try receiving a plaintext TCP block into the final piece slice after
validating the 13-byte header against an outstanding exclusive request.
Pin ownership until the final receive completion even on cancellation.
Fall back to the buffered path for duplicates, competing endgame
requests, control messages and encryption. Measure the extra receive
submissions against one saved application copy per block. Keep
verification before writing. A socket-to-file splice would bypass the
bytes the verifier needs, requiring staging or another read.
Linux [splice](https://man7.org/linux/man-pages/man2/splice.2.html)
needs a pipe and the kernel can still copy pages. [io_uring zero-copy
receive](https://docs.kernel.org/networking/iou-zcrx.html) targets
the network receive copy and needs NIC header splitting, queue
configuration and flow steering.

Two other paths merit separate bandwidth tests.

- uTP copies outgoing data into a temporary datagram, retransmission
  storage and a send slot. Share immutable payloads only while tracking
  both acknowledgement and I/O completion. Incoming out-of-order
  packets need owned storage. See `src/io/utp_handler.zig:131,692,790`
  and `src/net/utp.zig:1054,1130`.
- Web seeds duplicate slices of multi-piece responses. A shared run
  with counted references can avoid the copies but one slow write can
  retain the whole run. See `src/io/web_seed_handler.zig:182,484`.

## Recommended order

Aim for zero calls to libc after the transfer pools have warmed for
a given piece size and concurrency. Keep separate counters for pool
misses, active bytes, idle bytes, queue depth and work delayed for
lack of space. Track process-wide allocations separately.

1. Pool common encrypted batches. Then reuse the four recheck slots.
2. Grow download storage lazily by size class under a shared byte
   limit. Retain capacity across short gaps and trim it when quiet.
   Include common larger pieces when there is room. Use a free list per
   size to avoid longer searches. Keep small completion records separate. Measure slow disks, mixed sizes,
   many peers and a burst followed by idle before changing defaults.
   Pieces from multiple senders can also need a copy of the delivery
   metadata while hashing (`src/net/smart_ban.zig:93`).
3. Reserve work and result slots together. A bounded FIFO avoids
   shifting every waiting hash job under the lock on dequeue.
   Withhold speculative requests before work starts when full.
   Reserve enough space to finish partial pieces and drain completions.
   Today the 128 MiB download budget is soft, and a failed result
   append can discard completed work. See `src/io/transfer_memory.zig:4`
   and `src/io/hasher.zig:407,416,431`. Merkle jobs already reserve a
   result at submission (`src/io/hasher.zig:299`).
4. Benchmark direct receive only after counting copies and submissions.
   Keep the current buffered path as a control.

A hard limit trades utilization for predictability when a disk stalls.
Preallocating the worst case per peer wastes space on idle peers.
Resetting an arena per tick would invalidate pieces still held by hash
workers, disk operations or the kernel. Use pools with explicit return
points and leave libc as the backing allocator for growth.
