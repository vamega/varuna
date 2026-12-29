# Disk deadline watchdog (Phase 6B)

## What changed and why
- Added `src/io/disk_deadline.zig` (`WatchdogOf(IO)` + `Watch`) with a 60 s default physical deadline, an intrusive deadline-ordered FIFO, and the strict two-phase state machine: logical timeout (`on_timeout`) fires immediately on deadline, a best-effort `io.cancel` is submitted through a single cancel completion, and the original callback receives exactly one synthesized `error.DiskIoTimeout` in the original result variant only after both the target and cancel completions return. No completion, buffer, slot, or store pin is released while either loan is outstanding.
- Watched actual physical submissions in `data_files.submitWatched` / `Request.start` (pool waiters are not watched before physical submit), dirty eviction fsyncs, `disk_io` piece reads/writes, `seed_handler` reads, `recheck` reads, periodic `submitTorrentSync`, and detached `LastSync`. Added `data_files` watchdog/clock/device hooks so eviction timeouts fail the stored device identity and keep dirty state.
- `EventLoop.tick` expires watches before scheduling disk work or blocking in `io.tick(1)`; `MainLoop.tick` caps its wake timeout by `nextDeadlineMs()`; `pendingBufferOperations` includes quarantined/cancel ops. `EventLoop` also tracks per-torrent syncs and destroyed rechecks so retired stores are freed per store rather than globally blocked by an unrelated hung store.
- Recheck timeout records `DiskIoTimeout`, propagates `failDevice` by file device (never by the startup placeholder `torrent_id == 0`), and notifies the owner immediately while `destroy` keeps the recheck and slot buffers pinned until physical reads finish. `nextPendingWriteId` and `nextSeedReadId` skip occupied IDs on wraparound. `RealIO.cancel` documents best-effort semantics.
- `SimIO` gained `fsync_latency_ns`, global `uncancellable_disk`, and per-fd `setUncancellable`; an uncancellable cancel returns an unsuccessful cancel result without performing, expediting, removing, or inline-delivering the target.
- Tests cover the watchdog state machine, data-file eviction timeout, sync/LastSync timeout durability suppression, same-`st_dev` sibling propagation, seeding read buffer pinning, startup recheck timeout versus unrelated torrent id 0, and retired-store isolation. Added four mutants (`disk-timeout-releases-on-cancel-cqe`, `disk-timeout-accepts-late-success`, `disk-timeout-reuses-before-cancel-returns`, `disk-timeout-sync-publishes-durable`) and updated stale mutant patterns. Two restore tests that intentionally jump the simulated clock by 120 s over real I/O raise the watchdog deadline for their time-travel setup.

## What was learned
- Expiration must be sequenced before blocking I/O, but existing tests that simulate long wall-clock jumps with real kernel I/O need an explicit larger watchdog deadline; a real `io_uring` CQE may not have been dispatched yet even when the filesystem work finished.
- `data_files` must own the watch activation inside `Request.start`: watching a queued waiter would arm a deadline before any kernel loan exists. Keeping the `Watch` node in caller/request-stable memory avoids per-op heap allocation and timer SQEs.
- Timeout failure must be communicated through both an immediate logical hook (`failTorrent`/`failDevice`) and a terminal synthesized result; late backend success must be ignored for both callbacks and write/durability state.

## Remaining issues / follow-up
- Hash-exchange Merkle reads and `file_space` fallocate remain outside this pass's watch scope; they still use ordinary `data_files.submit`.
- There is no configuration/WebAPI knob yet for the watchdog timeout (default 60 s on the struct, overridable in code/tests).

## Key code references
- `src/io/disk_deadline.zig:54` — `WatchdogOf` state machine and queue
- `src/io/event_loop.zig:552` — embedded watchdog; `:1420` per-store retirement filter; `:3273`, `:3527` sync timeout hooks
- `src/io/data_files.zig:269` — eviction timeout; `:545` watched physical submission
- `src/io/disk_io.zig:44` — watched piece span submit and timeout failure
- `src/io/recheck.zig:313` — recheck timeout notification
- `src/io/sim_io.zig:172`, `:3342` — hung-disk fault knobs
- `tests/disk_failure_test.zig`, `tests/torrent_sync_test.zig`, `tests/mutants.zon`
