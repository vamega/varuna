# Cancel rechecks before destroying the hasher

A pending recheck could finish its read during a shutdown tick for
another operation. It still held the original hasher pointer. The
simulated UDP send in the regression test forces that tick after the
old shutdown order destroyed the hasher. This is a daemon bug.

Bring the recheck fix and reproduction from `378cde56` into this
worktree. Set the shutdown flag, retire all rechecks before draining
hash results and reject a new check with `error.Canceled`. A closing
slot waits for outstanding reads and cancellations. Buffers already
given to the hasher remain its responsibility. See
`src/io/event_loop.zig:711,714,3256`, `src/io/recheck.zig:457,560`
and `tests/recheck_test.zig:325,340`.

141 focused tests passed and five skipped. The reproduction caught
restoring the old order. A second test caught removing the admission
guard while the hasher was still alive. The peer index and seed cache
changes on the same branch are separate work.

On a 1 GiB file with 64 KiB pieces, median recheck time went from
453 to 455 ms, seed CPU from 1.08 to 1.10 s, peak RSS stayed at
32.47 MiB and both builds made 1,707 allocation requests during add
and check. Transfer throughput went from 1,578 to 1,575 MiB/s, combined
CPU from 1.84 to 1.85 s. All 12 files matched. Use the [previous
method](2026-12-26-encrypted-batches.md). Another verification run
was in progress. These small differences are inconclusive.
