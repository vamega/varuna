# Bulk queue operations

A WebAPI request that deletes many torrents marks each successful removal
then compacts the ordered queue and updates its index in one pass.
Unknown torrents are skipped, a busy torrent stays in place, and the
response still reports the first error after attempting the other removals.
Each successful removal keeps its own SQLite writer ticket. File deletion
can start only after the removed sessions have stopped. The queue decides
who can start after the removals are complete.

Moving a selection to the top or bottom now copies surviving entries once.
It preserves the ordering produced by individual moves in request order,
including repeated hashes. Relative priority requests still swap adjacent
entries and save each swap. All four priority actions enforce the active
limits once per request.

The old delete handler invalidated its index after each removal, then
rebuilt it to find the next entry. That repeated work was quadratic.
Repeated enforcement added more full-queue passes when queueing was on.

## Loopback comparison

One run for each size and queue setting. Both daemons used Debug builds on
the same machine under concurrent build load. Each request deleted every
stopped magnet link with `deleteFiles=false`. A separate request verified
that the torrent list was empty after the timed request.

| Torrents | Queueing | Previous | Batched |
|---:|---|---:|---:|
| 1,000 | Off | 259 ms | 141 ms |
| 4,000 | Off | 4,878 ms | 203 ms |
| 8,000 | Off | 24,228 ms | 501 ms |
| 1,000 | On | 1,424 ms | 92 ms |
| 4,000 | On | 25,538 ms | 441 ms |
| 8,000 | On | Exceeded 60 s client timeout | 449 ms |

Timed requests still include per-torrent session shutdown and writer
submission. Very large requests can delay other event-loop work while those
operations run. Future latency measurements should use optimized builds and
include concurrent transfers and API requests.

The isolated WebAPI suite passed all 85 tests. Restoring per-torrent queue
compaction and reversing the duplicate-selection rule each failed the
corresponding regression. The focused queue and restart suite passed 14 tests.

## Deterministic queue coverage

The short whole-daemon simulation previously observed a queue transition
in seed 634. Its earlier run took about 76 simulated seconds to acquire
magnet metadata and later observed a seed entering the queue. The same
magnet acquired metadata in about one second in the updated build, and
the run no longer observed that transition. Seed 9 replaces seed 465 in
the 20-seed suite and exercises six queue transitions. Both runs of each
seed still have to match, every counter is still required, and the
flapping check still runs.

## References

- Queue compaction and edge moves in `src/daemon/queue_manager.zig:101,147`.
- Removal and priority coordination in `src/daemon/session_manager.zig:1225,2047`.
- Regression tests exercise duplicate selections, unknown hashes, busy
  torrents, survivor order and compacting once in
  `tests/api_endpoints_test.zig:628,666`.
- The restart regression checks the saved queue order and removed torrents in
  `tests/restore_test.zig:639`.
