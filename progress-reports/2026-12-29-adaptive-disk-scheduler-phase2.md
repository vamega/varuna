# Adaptive per-domain disk scheduler — Phase 2 (mixed-tier classification, slow lane, download admission, memory isolation)

## What changed and why

Phase 2 keeps the Phase 1 invariant — **no scheduler work queues, no
steady-state heap allocations, and no changes to `LoanHolder` / watchdog
quiescence** — and adds classification and global memory isolation for
mixed-tier pools (bcachefs/ZFS/mergerfs), cold HDD shares, and concurrent
download/write pressure.

- **Fixed 256-entry 4-way `ReadHistory` classifier** (`src/io/disk_scheduler.zig`):
  64 sets × 4 ways keyed by `(domain, domain_generation, torrent_id,
  file_index)` with no heap storage. Missing or expired (>30 s) entries default
  `.multi_device_pool`/`.rotational` to `.slow_read` probation and others to
  `.fast_read`. Successful foreground reads update EWMA (α = 1/8), fast
  (`< 1 ms`) promotion streak, slow (`> 4 ms`) and EWMA (`>= 2 ms`)
  demotion streaks. Writes and rechecks never enter file history.
- **Separate mixed-pool slow lane** (`StorageDomain`): independent
  `slow_cwnd` (1..cwnd/4) and `slow_delay` controller, with `.slow_read`
  never shrinking the fast/domain baseline `cwnd`. Rotational single disks may
  lend up to `readLimit()` to slow reads when no fast demand occurred in 100 ms.
  Oversized slow spans progress only when the device is otherwise idle. Fast
  demand records both foreground/fast timestamps; slow demand records only
  foreground demand so background rechecks yield to slow foreground reads too.
  Slow timeouts halve `slow_cwnd` and suppress slow growth without collapsing
  the main `cwnd` on mixed pools. `Sample` carries `torrent_id`, `file_index`
  and `track_file` (via `DiskSchedule`/`MerkleReadJob`), so completions update
  history automatically.
- **Producer wiring**:
  - Seed reads classify each clipped window (any slow file makes the window
    slow) and pass the exact lane through `probeClippedSpans`,
    `ChargeSet.tryAdmitAll`, `PendingPieceRead.sched_lane`, and
    `DiskOp.sched_lane`. `Charge.bytes` tracks live per-domain `seed_bytes`,
    `write_bytes`, and `recheck_bytes` with checked decrement assertions on
    every release path (including `EventLoop.deinit`).
  - Merkle readers classify new jobs, store `sched_lane`, pass tracked samples
    (`track_file = true`), and release on the same lane.
  - Seed pool keeps a **12.5% reserve** for fast reads: `.slow_read` requests
    defer once `live_bytes + window_storage >= (live_limit * 7) / 8`.
  - Rechecks enforce a **50% single-domain cap** when multiple domains are
    active and cap `.rotational`/`.multi_device_pool` domains at **7/8 of the
    global read/byte budget**, preserving immediate fast-domain headroom.
  - `Scheduler.canAcceptDownload` rejects new pieces when a domain is saturated
    by writes or a single domain's `write_bytes` would exceed half the global
    downstream limit. Wired into `peer_policy.getOrCreateDownloadingPiece`
    (new pieces only; joining existing pieces unaffected) and
    `web_seed_handler.tryAssignWebSeedPieces`.
- **Tests and mutants**: 7 new deterministic tests in
  `tests/disk_scheduler_test.zig` cover mixed-tier pool isolation with hot
  reads/writes p95 targets, correlated cold archive storm vs fast throughput
  (≥95% reference), hot↔cold DiskProfile migration, `ReadHistory` expiry and
  4-way eviction, HDD write-pressure download/web-seed admission with NVMe
  availability, 12.5% seed reserve, and recheck global/domain isolation. Four
  new mutants (`disk-slow-unbounded`, `disk-delay-global-minimum`,
  `disk-download-ignores-domain-write-pressure`,
  `disk-slow-read-no-memory-reserve`) are all caught.

## Review hardening

Follow-up review fixed seven safety, classifier, and test issues:

- **Download starvation and multi-domain/v2 admission**: `canAcceptDownload`
  only applies the half-limit byte cap while writes are present, so an idle
  domain can start one oversized piece. `disk_io.canAcceptDownloadPiece`
  resolves BEP 52 v2 pieces through `layout.v2FileOf` and walks every
  intersecting v1/hybrid file, summing bytes per resolved domain and requiring
  `canAcceptDownload` for every touched domain. Both peer and web-seed new
  piece claims use the shared helper.
- **Recheck starvation and live bytes**: `recheckReserveAllows` uses actual
  `piece_size` for `after_bytes`, preserves globally idle oversized progress,
  and skips the per-domain half cap when that domain is idle. Recheck read
  spans release before CPU hashing while `recheck_bytes` (via the slot charge
  set) stays charged until `clearSlot()` releases the payload after hashing.
- **Seed reserve progress and eviction**: `hasUploadRoom` computes clipped
  window info once (no duplicate scan), evicts unreferenced cache entries
  before deferring slow reads on the 12.5% reserve, allows progress when
  `pool.live_bytes == 0`, and documents `seed_read_bytes` as in-flight seed
  read buffer bytes (total live seed/cache/send memory is
  `piece_buffer_pool.live_bytes`).
- **Classifier/controller precision**: `recordFileLatency` updates
  `ewma_slow_streak` on every sample and checks demotion before promotion;
  `slow_cwnd` clamps after every `cwnd` shrink including timeouts; slow
  sampling uses its own `slow_sample_counter`; slow `DelayController` receives
  only slow-lane outstanding occupancy.
- **Tests**: tightened ReadHistory expiry/backward-clock and baseline
  assertions, exercised real slow-lane backoff, raised the recheck test window
  above half/reserve caps, and added regressions for oversized idle
  download/seed/recheck pieces, multi-domain and v2 download admission, seed
  cache eviction before reserve deferral, and recheck bytes surviving through
  hashing.

Follow-up surgical fixes: `StorageDomain.hasLiveWork()` includes live
`write_bytes`/`recheck_bytes`/`seed_read_bytes` so hashing-only domains count in
`activeDomainCount()` and are never recycled. `buildPieceCharges` returns the
planned non-padding span count (including unresolved `domain == 0` spans) so
the 7/8 global recheck read reserve cannot be slipped past by mixed
known/unknown-device pieces. Recheck reserve tests now unmask the 7/8 global
reserve and the independent 50% per-domain cap, plus regressions for
hashing-only domain retention and unresolved-device read budgeting.

## What was learned

- Classifying a window from its individual clipped file spans is necessary for
  fragmented multi-file pieces: one slow file must not be admitted through the
  fast lane.
- Memory reservations need byte accounting on the same logical charge that
  owns the buffer lifetime (`Charge.bytes`), so OOM/rollback/drop paths release
  with checked assertions instead of ad-hoc counters.
- Production migration reads can still use the previous lane for the first two
  samples until the per-file classifier demotes; after demotion, completions
  feed only `slow_delay` and never pollute the fast baseline.

## Remaining / follow-up

- Sysfs rotational queue probing remains a follow-up; mixed pools rely on the
  conservative `.multi_device_pool` probation default and runtime migration.

## Key code references

- `src/io/disk_scheduler.zig`: `ReadHistory`/`Scheduler.read_history`
  (`classifyRead`, `recordFileLatency`), `StorageDomain.slow_cwnd`/`slow_delay`,
  `slowRule`, `canAcceptDownload`, `onPhysicalStartTracked`,
  `onPhysicalComplete`, `onPhysicalTimeout`, `Charge.bytes` accounting.
- `src/io/seed_handler.zig`: `clippedWindowInfo`, `probeClippedSpans`,
  `slowReadReserveExceeded`, `serveBlockWithCharge`.
- `src/io/recheck.zig`: `buildPieceCharges` bytes, `recheckReserveAllows`.
- `src/io/hash_messages.zig`: Merkle `sched_lane` admission/tracking/release.
- `src/io/peer_policy.zig`: `downloadDomainForPiece` in
  `getOrCreateDownloadingPiece`.
- `src/io/web_seed_handler.zig`: `webSeedCanDownload` in
  `tryAssignWebSeedPieces`.
- `src/io/data_files.zig`, `src/io/disk_io.zig`: `DiskSchedule` tracked sample
  identity and `Charge.bytes`.
- `tests/disk_scheduler_test.zig` (Phase 2 tests); `tests/mutants.zon`
  (four Phase 2 mutants).
