# Adaptive per-domain disk scheduler — Phase 1 (measurement + admission)

## What changed and why

Phase 1 adds a fixed-state adaptive scheduler that measures per-device read
service times and applies bounded admission/backpressure at Varuna's existing
deferral points. It deliberately owns **no** work queue, payload buffer, or
completion; physical deadline quiescence and `LoanHolder` ownership are
unchanged.

- **Sub-millisecond monotonic clock**: `Clock.monotonicUs()` in
  `src/runtime/clock.zig:108`; watched submission boundaries read it once and
  derive both the watchdog deadline base and the latency timestamp.
- **New `src/io/disk_scheduler.zig`**:
  - `Lane` (`write`, `fast_read`, `slow_read`, `recheck`), `Profile`, `DomainId`,
    `Sample`, `Charge`/`ChargeSet` (4 inline entries + rare heap fallback),
    and bounded `DelayController` (8 × 2-second minimum buckets over 16 s,
    EWMA α=1/8, 20–250 ms epochs, target delay clamp, AIMD backoff/ramp,
    1-in-32 sampling after fast-stable and 1 s full sampling after congestion).
  - `Scheduler` with 64 reusable domains plus reserved domain `0`, keyed on
    `StorageDevice.backing` (not `mount`) with 60 s idle-only recycling and
    generation invalidation. Admission reserves 1/8 writes, gives fast reads
    write pressure awareness, allows oversized progress when the device is
    only logically busy with that piece, and grants rechecks at most one
    250 ms progress slot under recent foreground demand.
  - Physical accounting decrements before completion processing; zero-µs
    successful reads are recorded as 1 µs; failed/canceled/timeout/0-byte-EOF
    reads never pollute the read baseline. Timeouts suppress growth for 1 s
    and halve `cwnd` without releasing the physical charge until the target CQE.
- **Existing deferral-point wiring**:
  - Seed reads: allocation-free clipped-span domain probing in
    `hasUploadRoom` before `PieceBuffer` allocation
    (`src/io/seed_handler.zig:432`), with logical charges held on
    `PendingPieceRead` and released on answer/drop/finish.
  - Writes/fsyncs: unconditional write-lane admission on `startPieceWrite`,
    torrent sync and data-file eviction (`src/io/disk_io.zig:424`,
    `src/io/event_loop.zig` sync paths, `src/io/data_files.zig`).
  - Rechecks: admission before consuming `next_piece` or allocating payload,
    charges released on read finish/fail/cancel; rotating
    `recheck_fill_cursor` in `fillRechecks` shares grants fairly while
    preserving budget-first ordering (`src/io/recheck.zig:1011`,
    `src/io/event_loop.zig:3969`).
  - BEP 52 Merkle readers: admission only for new (non-coalesced) jobs,
    scalar physical tickets around chunk reads (`src/io/hash_messages.zig`).
  - Watchdog: `WatchNode` carries `Sample`; `rollbackSubmit`, `expireOne`, and
    `onTargetDone` feed scheduler accounting without altering quiescence
    (`src/io/disk_deadline.zig:135`).
- **`SimIO` service-capacity queues**: optional bounded `DiskProfile` queues
  with earliest-available-worker scheduling
  (`src/io/sim_io.zig:268`, `:1163`); files without a profile keep the legacy
  latency model.
- **Tests, mutants, benchmark**: 26 deterministic `tests/disk_scheduler_test.zig`
  scenarios cover NVMe/HDD isolation, mergerfs branches, RAID/SimIO capacity,
  burst recovery, recheck fairness (including 1-piece budget alternation),
  zero-delay, rollback/short-read/cancel/hung-target quiescence, fragmented
  multi-domain pieces, fifth-domain write-OOM charge preservation, atomic
  multi-domain grant rollback, early-cancel/16 s idle-gap sampling, and table
  recycling. Six targeted mutants were added and all are caught
  (`tests/mutants.zon`). `disk_sched_lookup_admit` in `src/bench/main.zig:461`
  measured **4 ns/op** at `-Doptimize=fast` (0 allocations).

## Review hardening

Follow-up review fixes: unadmitted write-charge OOM uses `discard` instead of
releasing unrelated live writes; recheck fill rotation persists across budget
exhaustion, adjusts for removed entries, and no longer resubmits immediately
when multiple rechecks are active; multi-domain admission is atomic (all checks
before any commit, denial diagnostics only on denying domains); timestamps use
optionals, `findIndex` is bounds-correct, idle-gap sampling samples the first
renewed read, `setProfile` preserves live counters, and decrements are asserted;
early-canceled targets decrement physical without read-latency samples; Merkle
reader creation OOM avoids duplicate rejects; and denied seed reads requeue
with upload tokens refunded instead of being dropped. Final hardening also
completes rechecks whose trailing pieces are known-complete after a deferred
`fill()`, and uses `total_samples` (not `last_sample_us`) for the 16 s idle
resampling guard so `t = 0` simulated samples resample correctly.

## What was learned

- Admission must bind to real span counts and resolved domains before payload
  allocation; probing per-domain with a fixed `[domain_slots]u32` stack array
  avoids allocations even for heavily fragmented multi-file pieces.
- Rotating recheck fill order only on actual progress keeps same-domain grant
  fairness without disturbing the existing shared-budget FIFO expectations
  (the many-torrents budget test depends on greedy ordering when the budget
  itself, not a device window, is the limiter).
- `SimIO` queue tests need fake peers to stay unchoked and active-tested
  peers to be marked active; otherwise `EventLoop.tick` clears queued seed
  requests or stalls waiting-request service.

## Remaining / follow-up

- Phase 2 (separate worktree): per-file 256-entry latency classifier,
  separate mixed-pool `slow_cwnd`, download/web-seed admission, and global
  memory/verifier reservations.
- `Domain 0` (unknown device/overflow) intentionally remains unthrottled;
  sysfs rotational probing is still left to the profile inference/Phase 2
  classifier path.

## Key code references

- `src/io/disk_scheduler.zig:195` `DelayController`; `:447` `Scheduler`;
  `:498` `resolve`; `:636` `probeAdmit`; `:653` `tryAdmit`; `:711`
  `onPhysicalStart`; `:739` `onPhysicalComplete`; `:773` `onPhysicalTimeout`.
- `src/runtime/clock.zig:108` `monotonicUs`.
- `src/io/disk_deadline.zig:135,179,239` physical rollback/timeout/complete.
- `src/io/seed_handler.zig:432` clipped counts; `:490` probe; `:752` charge
  transfer; `:814` release on read finish.
- `src/io/recheck.zig:964` `buildPieceCharges`; `:1011` `submitNextPiece`;
  `src/io/event_loop.zig:3969` `fillRechecks`.
- `src/io/hash_messages.zig:277,427,652,759` Merkle admission/physical tickets.
- `src/io/sim_io.zig:268` `DiskProfile`; `:1163` `setDiskQueue`.
- `src/bench/main.zig:461` `benchDiskSchedLookupAdmit`.
- `tests/disk_scheduler_test.zig`; `tests/mutants.zon` (six `disk-*` mutants).
