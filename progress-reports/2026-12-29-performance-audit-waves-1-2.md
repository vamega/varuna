# Performance Audit & Optimization Campaign (Waves 1, 1B, and 2)

## Summary
An independent blind performance audit by Gemini 4 Neon and GPT-6.3 Astra identified 16 high-leverage optimizations across networking/uTP, `io_uring`, disk read/write amplification, cryptography, RPC serialization, bitfield/piece selection, and peer/resume bookkeeping. Each worktree (WT1–WT16) was implemented in isolation, adversarially reviewed for memory/concurrency/formal soundness, measured with alternating ABBA ReleaseFast benchmarks on CPU 0, verified with `zig build verify` (38/38), Lean 4 (112/112 theorems, 0 sorry), TLA+ (11/11), and Z3 (5/5), and merged into `main` (`a01b3a2d..0bdf9548`).

## Architectural Consensus (What We Kept vs. Rejected)
- **Adopted**: targeted pools/slabs, generational handles, hot/cold struct splits (lazy `ReorderState`), intrusive O(1) FIFOs and reverse indices, associative LRU seed caching, SIMD/word-parallel inner loops, `IORING_SETUP_DEFER_TASKRUN` with layered `EINVAL` fallback, and scoped SQLite write batching under `PRAGMA synchronous=FULL`.
- **Explicitly rejected**: full archetype ECS, full `Peer` SoA rewrite, global jemalloc/mimalloc switch (prior census showed libc + pools already beat both on RSS and throughput), daemon-wide or per-tick bump arenas (incompatible with asynchronous `io_uring` buffer lifetimes), `SENDMSG_ZC` / `splice` / `SQPOLL` (previously measured worse on loopback/typical seedboxes), and weakening SQLite durability (`PRAGMA synchronous=NORMAL`).

## End-to-End Daemon Results (`a01b3a2d` → `0bdf9548`)
ReleaseFast (`-Doptimize=fast`) real-daemon loopback transfers, 3× alternating ABBA per profile (all payloads verified byte-for-byte with `cmp`, verified seeder via `recheck`):

| Workload | Baseline (`a01b3a2d`) | Final (`0bdf9548`) | Throughput Δ | Combined CPU Δ | Seeder / Leecher Peak RSS |
|---|---|---|---|---|---|
| TCP plain 128 MiB (1 seed → 4 leech) | 684.8–1,385.0 MiB/s | **2,233.5–2,237.7 MiB/s** | **+61% to +227%** | **-13.5% to -42.9%** (seeder **-47% to -78%**) | 37.7–39.7/36.1 → 51.9–53.0/37.5 MiB |
| TCP encrypted (MSE/RC4) 256 MiB (1v1) | 356.5–371.6 MiB/s | **472.8–502.2 MiB/s** | **+27.2% to +40.9%** | **-32.0% to -32.7%** | 37.0/36.1 → 52.0–53.1/37.8 MiB |
| uTP encrypted (MSE/RC4) 128 MiB (1v1) | 113.9–127.9 MiB/s | **141.0–163.7 MiB/s** | **+23.8% to +28.0%** | **-24.4% to -27.7%** | 38.4/36.6 → 54.6–55.7/38.1 MiB |
| uTP plain 128 MiB (1v1) | 150.0–172.8 MiB/s | **167.8–204.4 MiB/s** | **+11.9% to +18.3%** | **-12.1% to -21.6%** | 38.4/36.6 → 54.6–55.6/37.9 MiB |
| TCP plain 256 MiB (1v1) | 1,128.7–1,157.6 MiB/s | 1,089.8–1,128.1 MiB/s | Flat (-2.5% to -3.4%) | Flat (0.0% to +5.4%) | 37.1/37.3 → 51.9–53.1/38.7 MiB |

*Note*: Seeder peak RSS rises ~15–16 MiB as expected from the bounded 16-entry × 1 MiB associative `SeedPieceCache` (leecher RSS stays flat at ~38 MiB). Official `zig build perf-history` measured **1,155.6 MiB/s** median plain TCP (`0.45 s/GB` seeder CPU, `1.01 s/GB` leecher CPU).

## Microbenchmark Results (WT1–WT16, ReleaseFast ABBA on CPU 0)

### Wave 1 (`a01b3a2d` → `07637dd1`)
- **WT1 (`perf/utp-receive`)** — `src/net/utp.zig`, `src/net/utp_manager.zig`, `src/io/utp_handler.zig`: lazy heap-allocated `?*ReorderState`, O(1) empty SACK/reorder fast paths, compact `ProcessResult`/`PacketResult`, `@fieldParentPtr` UDP slots.
  - `@sizeOf(UtpSocket)`: `10,672 → 440 B` (**24.3×**); `@sizeOf(PacketResult)`: `4,296 → 216 B` (**19.9×**).
  - `utp_inorder_data`: `226 → 27 ns` (**8.37×**); `utp_mgr_inorder_data`: `527 → 64 ns` (**8.23×**); `utp_outbound_burst`: **-7.9%**.
- **WT2 (`perf/tcp-send-fifo`)** — `src/io/event_loop.zig`, `src/io/protocol.zig`, `src/io/types.zig`: intrusive per-peer `PendingSend` FIFO, `active_index` O(1) global swap-remove, direct CQE dispatch, O(1) `hasTooMuchUnsent`.
  - `tcp_send_fifo_256p`: `4,909 → 3,830 ns` (**1.28×** incl. SimIO overhead).
- **WT3 (`perf/seed-cache`)** — `src/io/seed_handler.zig`, `src/io/types.zig`, `formal/lean/Varuna/Instances/SeedCache.lean`: 16-entry inline LRU `SeedPieceCache`, piece-scoped write invalidation, torrent `seed_cache_generation`, retry without rate-limit double-charge; strengthened Lean 4 proofs (`EvictUnreferencedStep` progress and `(cache.map (·.buf)).Nodup`).
  - `seed_interleaved_8p`: `91,380 → 240 ns/block` (**380.8×**); disk reads `6,400 → 8`; read amp `16.00× → 0.02×`.
- **WT4 (`perf/rpc-json`)** — `src/rpc/json_body.zig`, `src/rpc/sync.zig`: 16-byte SIMD ASCII-run JSON escape + direct `SyncWalk` streaming.
  - `json_escape_text`: `151 → 22 ns` (**6.86×**, `484 → 3,635 MB/s`); `sync_delta`: **-6.8%** time, `404 → 0` resizes.
- **WT5 (`perf/piece-sets-recheck`)** — `src/storage/piece_sets.zig`, `src/io/recheck.zig`: stack-sorted 512-piece row grouping in `PieceSets.add` + O(log N) `layout.v2FileOf` in `AsyncRecheck`.
  - `piece_sets_alt_400`: `384,592 → 8,759 ns` (**43.9×**, `400 → 4` SQLite row writes).
- **WT6 (`perf/dht-top-k`)** — `src/dht/routing_table.zig`: 64 B top-K pointer selection in `RoutingTable.findClosest` + `never_inline` fallback.
  - `dht_find_closest_1k`: `85,859 → 20,766 ns` (**4.13×**; `184 KiB → 64 B` stack).

### Wave 1B (`07637dd1` → `6d093e8d`)
- **WT7 (`perf/utp-owner-index`)** — `src/io/event_loop.zig`, `src/io/utp_handler.zig`: direct `utp_slot → peer_slot` reverse index.
  - `utp_owner_lookup_3k`: `1,514 → 1 ns` (**~1,500×**).
- **WT8 (`perf/peer-maintenance`)** — `src/io/peer_policy.zig`, `src/io/have.zig`, `src/io/protocol.zig`: gate whole-second peer maintenance scans + borrowed small `HAVE` frames.
  - `peer_maint_same_sec_1k`: `1,941 → 2 ns` (**~970×**).
- **WT9 (`perf/utp-window`)** — `src/net/utp.zig`: incremental `outstanding_bytes` tracking instead of scanning `out_buf`.
  - `utp_window_256`: `157 → 1–2 ns` (**~100×**).
- **WT10 (`perf/bitfield-words`)** — `src/bitfield.zig`, `src/torrent/piece_tracker.zig`: word-parallel (`u64`) bitfield range/count/intersection scans and sequential piece picker fast path.
  - `bitfield_range_20k`: `12,650 → 96 ns` (**131.8×**); `piece_picker_seq_20k`: `39 → 28 ns` (**1.39×**).
- **WT11 (`perf/rc4`)** — `src/crypto/rc4.zig`: expanded keystream state table + chunked in-place XOR (`@sizeOf(Rc4) == 258` unchanged).
  - `rc4_16k_inplace`: `418 → 875 MB/s` (**2.09×**).
- **WT12 (`perf/uring-experiment`)** — `src/io/real_io.zig`, `src/io/backend.zig`: `IORING_SETUP_SINGLE_ISSUER | IORING_SETUP_COOP_TASKRUN | IORING_SETUP_DEFER_TASKRUN` with layered `EINVAL` fallback, 512 SQ / 64 CQE batching, `.acquire` `IORING_SQ_TASKRUN` check, single-syscall `tick(0)` `enter`.
  - `api_get_seq`: **-16.2% to -39%** latency; `peer_accept_burst`: **-4.4%**; `api_get_burst`: **-2.9%**; `utp_outbound_burst`: **-2.6%**.

### Wave 2 (`6d093e8d` → `0bdf9548`)
- **WT13 (`perf/resume-doubt`)** — `src/daemon/torrent_session.zig`, `src/io/types.zig`, `src/io/event_loop.zig`, `src/daemon/torrent_restorer.zig`: `pending_resume_gen` + `context_epoch` + `doubt_dirty` tracking, persistence-active guard, and 4 KiB stack bitfield path.
  - `save_doubt_20k_unchanged`: `4,842 → 2 ns` (**2,421×**; `500 → 0` redundant SQLite writes).
- **WT14 (`perf/resume-batching`)** — `src/storage/torrent_store_writer.zig`, `src/daemon/session_manager.zig`: scoped `beginBatch()`/`endBatch()` corking around `tickActiveSessions` and `saveProgress` with bounded pressure drain (`256` changes or `backlog_bytes_max / 2`), preserving `PRAGMA synchronous=FULL` and `TorrentStoreWriter.lean` ticket invariants.
  - Coalesces 64-torrent tick updates into **1 SQLite commit** per tick (deterministic tests & mutant caught; Lean 4 verified).
- **WT15 (`perf/peer-sync`)** — `src/rpc/sync.zig`: inline 64-byte `PeerEndpointKey` value keys (with safe heap fallback for `>64 B`) and pre-sized snapshot maps / JSON buffers.
  - `peer_sync_delta_200p`: `103,000 → 500` snapshot heap allocations (**206× reduction**); `67,634 → 60,858 ns` (**-10.0%**).
- **WT16 (`perf/candidate-index`)** — `src/io/peer_candidates.zig`, `src/io/event_loop.zig`: O(1) `HashMapUnmanaged` index normalized identically to `addressEql` (including IPv4-mapped IPv6), `clear()` helper, and `unattempted_count`/`first_unattempted`/`earliest_retry_at` hints.
  - `candidate_find_3k`: `22,169 → 44 ns` (**504×**); `candidate_backoff_poll_3k`: `2,393 → <1 ns` (**>2,000×**).

## Verification
- `zig build verify` (quick, 38 checks incl. `test`, `test-properties`, `test-tui-pty`, `test-api-compat`, `test-syscalls`, cross-backend types, scenarios): **38/38 passed**.
- Formal suites (`nix develop .#formal`): **Lean 4 112/112 theorems (0 sorry)**, **TLA+ 11/11**, **Z3 5/5**.
- New regression mutants added to `tests/mutants.zon` and recorded in `tests/mutants-caught-by.tsv` for all waves.

## Deferred Follow-Up Projects
1. **Async BEP 52 Merkle disk reads**: remove blocking `pread` in `src/io/hasher.zig` by routing Merkle block reads through `io_uring`.
2. **Multishot UDP `PBUF_RING`**: evaluate `IORING_OP_RECVMSG_MULTISHOT` + provided buffer rings for high-PPS uTP/DHT receive paths.
3. **Adaptive partial-piece seed reads**: for multi-MiB pieces (`>= 4 MiB`), read sub-piece slabs on cold single-block requests instead of whole pieces.
4. **Registered files & fixed buffers**: evaluate `IORING_REGISTER_FILES` / `IORING_REGISTER_BUFFERS` for long-lived hot piece-pool buffers and data FDs.
5. **Investigate `skip_checking` plain-TCP transfer pacing**: during benchmarking, seeding with `skip_checking=true` (on-first-read verification via `src/io/unchecked_pieces.zig`) capped plain TCP at ~10–18 MiB/s vs. >1,000 MiB/s after `recheck`; worth profiling separately.
