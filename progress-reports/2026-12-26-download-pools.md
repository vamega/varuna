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
  entries in each metadata column. Each accepted 16 KiB block is
  [copied from the message body into the piece](../perf/steady-allocations.md#payload-copies).
  There were also 35 disk spans of 304 bytes and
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

### 2. Payloads after writing

Keep at most 32 idle exact allocations totalling at most 4 MiB per loop.
Only power-of-two sizes between 16 KiB and 1 MiB qualify. A short tail
can match only its exact length. A bounded reverse search favours the
most recent return. A miss takes the same allocation as before. An
arena reset during a tick could invalidate pieces in the hasher, on
disk or still shared by peers. A slab would require a new release
protocol in the hasher. The existing allocator can still free any
checked-out buffer on errors or shutdown.

Recycle peer data after the last successful write span. Clear spare
payloads on completion when there is no further assembly, hashing or
writing, when the last torrent leaves, and at loop teardown. Failed or
orphaned writes and web seed buffers bypass retention. Simulated
peer tests check that the returned buffer is used on the next piece
and released on completion. See `src/io/downloading_piece.zig:309,386,707`,
`src/io/disk_io.zig:280`, `src/io/peer_policy.zig:1742`,
`src/io/event_loop.zig:1324` and `tests/peer_rules_test.zig:1430`.

In the first sampled 64 KiB TCP run 22 payload requests served 1,024
pieces. The 1 MiB cases made five requests on TCP and three on uTP.
Across the three profiles for small pieces the median total requested
by the downloader fell from 67,249,660 to 1,587,538 bytes. The same
64 MiB still went through the pipeline.

| Piece size and transport | Calls, seed / leech | MiB/s | CPU s | Peak MiB, seed / leech |
|---|---:|---:|---:|---:|
| TCP 64 KiB | 18 / 1222 → 18 / 221 | 1224.1 → 1235.9 | 0.115 → 0.110 | 33.13 / 34.44 → 33.14 / 35.17 |
| TCP 1 MiB | 18 / 255 → 18 / 156 | 449.4 → 449.2 | 0.120 → 0.120 | 35.66 / 37.67 → 35.70 / 37.60 |
| uTP 1 MiB | 39 / 690 → 39 / 618 | 156.6 → 153.2 | 0.560 → 0.560 | 35.99 / 33.88 → 35.95 / 34.02 |

148 focused tests passed, two skipped. Three mutations were caught.
Two mutation tests were running during this short comparison. Check
the uTP change and the small-piece peak in the longer rotation.

### 3. Message sizes

Use the existing completion pool for two sizes. Keep up to 32 idle
512-byte buffers in addition to the existing 32 block buffers. Each
loop adds a 264-byte pointer stack on this build. A control-only
receiver can avoid a 16,397-byte buffer. The first TCP downloader
profile used one of each, costing one more 512-byte allocation.
Larger bitfields or extended messages can still need a block buffer
or an exact allocation. See `src/io/buffer_pools.zig:174,201` and
`src/io/completion_pool.zig:8`. 26 tests passed and two mutations
were caught.

TCP seeder requests fell from 19,059 to 3,174 bytes for 64 KiB pieces,
with the same 18 calls. The median downloader count for TCP 1 MiB
includes ten progress polls after the change and five before it. In
the runs with five polls each, the totals were 150 and 156 before,
152 after. The status client matters more to those counts than the
message pools.

| Piece size and transport | Calls, seed / leech | MiB/s | CPU s | Peak MiB, seed / leech |
|---|---:|---:|---:|---:|
| TCP 64 KiB | 18 / 221 → 18 / 217 | 1189.0 → 1226.9 | 0.115 → 0.110 | 33.14 / 35.26 → 33.10 / 35.20 |
| TCP 1 MiB | 18 / 156 → 18 / 210 | 463.3 → 454.1 | 0.120 → 0.120 | 35.70 / 37.58 → 35.60 / 37.56 |
| uTP 1 MiB | 39 / 618 → 39 / 652 | 156.9 → 156.7 | 0.560 → 0.560 | 35.95 / 33.95 → 35.86 / 33.86 |

### 4. uTP send queue

Keep each connection's byte queue contiguous so encryption and
packetization can operate on the appended frame. Leave small sends
on the existing growth policy. On growth above 64 KiB, allow a
power-of-two burst plus 64 KiB for headers and cursor space. Preserve
the same compaction threshold, atomic append on failure, flow control
and retransmission storage. This is a growth policy, not a hard cap.
An irregular burst just past a threshold can reserve more than the
previous policy. A pool of queues would also retain large buffers
across connections.

In the first 1 MiB piece uTP profile, ten requests totalling 4,152,547
bytes became eight totalling 2,433,568. The last capacity went from
1,494,981 to 1,114,112. Across the three profiles median total seeder
requests fell from 4,241,132 to 2,598,757 bytes. See
`src/net/utp.zig:594,1081,2798`. 210 tests passed and the previous
growth policy failed the new capacity test.

| Piece size and transport | Calls, seed / leech | MiB/s | CPU s | Peak MiB, seed / leech |
|---|---:|---:|---:|---:|
| TCP 64 KiB | 18 / 217 → 18 / 215 | 1245.6 → 1247.1 | 0.110 → 0.110 | 33.01 / 34.66 → 33.01 / 34.53 |
| TCP 1 MiB | 18 / 210 → 18 / 207 | 455.7 → 482.7 | 0.110 → 0.110 | 35.53 / 37.63 → 35.51 / 37.20 |
| uTP 1 MiB | 39 / 652 → 37 / 641 | 156.9 → 161.5 | 0.570 → 0.565 | 35.80 / 33.89 → 35.76 / 33.82 |

### 5. Status polling

The harness calls `/api/v2/torrents/info` on the downloader until done.
Each call already had a 256 KiB request slab. The list walk, hash
selection, scratch arena, response writer and stream still used the
manager allocator. In separate batches of 100 polls against a single
seeding torrent all nine samples made 1,100 calls requesting 1.55 MB.
All nine now make zero. One second of idle time also used zero.

Use the request allocator for up to eight torrents or a single hash,
excluding tracker details. Eight leaves about 32 KiB per row of
slab space, roughly twice the total requests observed for one row.
The count is a sizing hint. The arena can spill up to the existing
limits and stays alive through the final send. Keep independent storage
for larger listings and tracker expansions. See `src/rpc/handlers.zig:604`,
`src/rpc/server.zig:38,725,1095`, `src/rpc/torrent_list.zig:64,207`,
`src/rpc/body_stream.zig:48` and `tests/rpc_arena_test.zig:548`.

110 tests passed, five skipped. The test caught a change back to the
manager allocator. The allocation profiles overlapped verification.
For 1 MiB uTP the median downloader count fell by 539 calls, matching
the cost of 49 polls on a single seeding torrent. The number of fresh
payloads still depends on the depth of the pipeline.

| Piece size and transport | Calls, seed / leech | MiB/s | CPU s | Peak MiB, seed / leech |
|---|---:|---:|---:|---:|
| TCP 64 KiB | 18 / 215 → 18 / 174 | 1248.0 → 1240.8 | 0.110 → 0.110 | 32.82 / 35.01 → 33.04 / 33.68 |
| TCP 1 MiB | 18 / 207 → 18 / 99 | 446.2 → 450.7 | 0.115 → 0.120 | 35.21 / 37.24 → 35.61 / 37.92 |
| uTP 1 MiB | 37 / 641 → 37 / 102 | 155.9 → 153.3 | 0.565 → 0.570 | 35.46 / 33.65 → 35.82 / 33.91 |

## Repeat comparisons

The host was quieter after the first verification run. Repeat the
64 MiB profiles three times per case, interleaving the baseline
`3ccf6bb3` and the five changes through `2cc8496e`. Compare each timing
on a separate 256 MiB file. Rotate the baseline, metadata, payload and
all five changes in balanced groups, eight times per build and case.
The tests cover one peer pair, one file, no loss and a fast tmpfs.
They do not establish the memory cost for a multi-peer swarm or slow
storage.

| Transport and piece size | Downloader calls | Downloader requested bytes | Seeder calls | Seeder requested bytes |
|---|---:|---:|---:|---:|
| TCP 64 KiB | 2,257 → 172 | 67,519,688 → 1,640,821 | 18 → 18 | 19,059 → 3,174 |
| TCP 1 MiB | 350 → 97 | 67,506,908 → 4,239,651 | 18 → 18 | 19,058 → 3,173 |
| uTP 1 MiB | 763 → 102 | 68,114,111 → 3,218,201 | 39 → 37 | 4,257,017 → 2,598,757 |

TCP with 64 KiB pieces used 16, 24 and 26 fresh payloads, plus four
metadata allocations per run. The amount of concurrent work matters.
Storage can have several writes outstanding while new pieces arrive.
Each buffer can be reused only after its last owner releases it.

| Transport and piece size | MiB/s | Combined CPU s | Peak MiB, seed / leech |
|---|---:|---:|---:|
| TCP 64 KiB | 1,505.0 → 1,589.7 | 0.460 → 0.440 | 31.75 / 37.56 → 31.64 / 38.53 |
| TCP 1 MiB | 1,113.4 → 1,251.1 | 0.485 → 0.470 | 35.48 / 38.67 → 35.48 / 39.98 |
| uTP 1 MiB | 161.1 → 163.5 | 2.310 → 2.245 | 35.76 / 33.93 → 35.82 / 33.85 |

CPU medians fell 2.8–4.3%. Median throughput rose 1.5–12.4% with
considerable spread on TCP. The apparent short uTP slowdown at the
payload step did not repeat. That step went from 162.9 to 165.0 MiB/s.
Peak TCP downloader RSS increased by 0.97 and 1.32 MiB across the
full series. The pools reduce allocator traffic, with a tradeoff in
retained pages. Keep the byte limits and check a multi-peer workload
with slow writes before raising them.

## Final check

The long simulation also found [duplicate WebAPI peer keys](2026-12-26-peer-sync-endpoints.md)
on the baseline. After the fix in `97eeb4d9`, all 38 checks in
`zig build verify` passed. The second ten-minute simulation passed
1,210 seeds, covering 186 hours of virtual time. The 27 fixed seeds
ran twice, including 663, 1142 and 1938. All 13 targeted mutations
were caught.

After both checks finished, compare that build directly to `3ccf6bb3`.
Eight transfers per build and case in alternating ABBA and BAAB
groups. Same CPU pinning, no allocation instrumentation.

| File, transport and piece size | MiB/s | Combined CPU s | Peak MiB, seed / leech |
|---|---:|---:|---:|
| 1 GiB, TCP 64 KiB | 1,576.8 → 1,556.7 | 1.825 → 1.840 | 34.46 / 38.83 → 34.30 / 41.93 |
| 1 GiB, TCP 1 MiB | 1,393.7 → 1,410.3 | 1.850 → 1.785 | 35.36 / 40.67 → 35.39 / 43.68 |
| 256 MiB, uTP 1 MiB | 156.2 → 159.3 | 2.350 → 2.290 | 35.65 / 33.68 → 35.66 / 33.79 |

Throughput medians moved −1.3%, +1.2% and +2.0% respectively. The
ranges overlap. There is no consistent speedup or evidence of a large
throughput loss. A smaller effect could be hidden by timing variation.
The 1 GiB TCP tests both showed about 3 MiB higher median peak RSS
on the downloader. Account for this increase in memory budgets even
though those ranges also overlapped.

## Smaller pool trial

Compare `97eeb4d9` with a scratch build changing only the idle
payload limits to eight buffers and 1 MiB. Eight 1 GiB TCP transfers
per build and piece size in alternating ABBA and BAAB groups.

| TCP piece size | MiB/s | Combined CPU s | Peak MiB, downloader |
|---|---:|---:|---:|
| 64 KiB | 1,705.5 → 1,670.1 | 1.750 → 1.750 | 42.10 → 41.34 |
| 1 MiB | 1,369.3 → 1,430.8 | 1.860 → 1.930 | 42.60 → 42.30 |

The smaller limit recovered less than 1 MiB of median peak RSS in
both cases, with overlapping ranges. Throughput moved in opposite
directions and CPU time increased for 1 MiB pieces. Idle capacity
alone does not explain the observed RSS difference. Live pieces and
pages retained by libc can also contribute.

## Final allocation counts

The last 64 MiB profiles rotated the baseline, merged build and
smaller-pool trial three times per case. The table compares the
baseline to the merged build. Medians include all transfer activity
and linked libraries. Bytes are cumulative requests to libc. No
status poll on the new builds required a libc allocation in the
separate batches of 100 polls.

| Transport and piece size | Downloader calls | Downloader bytes | Seeder calls | Seeder bytes |
|---|---:|---:|---:|---:|
| TCP 64 KiB | 2,267 → 171 | 67,530,614 → 1,710,357 | 18 → 18 | 19,059 → 3,174 |
| TCP 1 MiB | 288 → 97 | 67,413,465 → 4,239,651 | 18 → 18 | 19,058 → 3,173 |
| uTP 1 MiB | 752 → 102 | 68,099,600 → 3,218,201 | 39 → 37 | 4,333,621 → 2,598,757 |

Compared with the merged build, the smaller pool increased median
payload requests for 64 KiB pieces from 25 to 54.
Total downloader calls went from 171 to 215 and requested bytes from
1,710,357 to 3,614,933. The 1 MiB cases had similar allocation counts
with both budgets. Keep the 32-buffer, 4 MiB idle limit. No additional
initial reservation or replacement of the libc allocator is needed.

Across all experiments, 536 timed transfers and 99 allocation profiles
passed byte comparison. Use the separate timings and profiles for
each comparison. Host load, in-flight requests and the number of polls
vary between experiments.
