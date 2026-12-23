# Open bugs in the IO code

Follow-up of `2026-12-23-hostile-sim-io.md`. Each fix has a test that failed before it, and a seeded bug in `tests/mutants.zon`.

## What Changed

- **API server at exit**: `deinit` freed answers and receive buffers that the kernel still used, and the accept was submitted again on the closed listener. `deinit` now ticks until every operation has ended. Found by the whole-daemon simulation.
- **Rearm that fails**: when a backend could not submit an operation again after `.rearm`, the operation was lost without a callback. On io_uring the tick also stopped, and dropped the other results that it had already collected. The operation now ends with the error at the next tick (`src/io/failed_rearms.zig`, all backends; `SimIO` does the same when hostile).
- **Full ring**: `RealIO.tick` failed when the submission queue was full and the pool had just woken it. Nothing emptied the queue then, so every later tick failed too.
- **RC4**: a message was encrypted before it was queued. If queueing failed, the peer could not read anything after it. `submitPendingSend` now encrypts, when nothing can fail any more. A send that the backend refuses stays queued and is tried once more at the next tick; then the peer is dropped.
- **Half-open count**: a failed connect was taken off twice, so more connects than the limit could run. `Peer.half_open` says if a peer is counted.
- **mmap backends**: a mapping that was ready only after `closeSocket` was installed for the closed descriptor, and the next file with that number got its content. Two leaks were next to it: a resize or a write that was canceled in the queue never unmapped the old mapping, and two first reads at once made two mappings.
- **Page cache**: `posix_compat.dropCleanPages` tells tests that it was called, so `tests/disk_failure_test.zig` fails when the daemon stops doing it.
- Four fixes of the first report had no test that failed without them: one send per peer at a time, the last block of a prefetched piece, prefetched pieces without a current one, and the restarted listener. They have one now (`tests/peer_rules_test.zig`).

## Not A Bug

`submitRecv` in the API server reset the completion, but never while it was in flight: a client has one operation at a time, and closes only from its callback. The reset is gone all the same, so that the backend would refuse a second one.

## What Was Learned

- A seeded bug can survive because the simulator is too kind. The listener test needed a longer delay than the default, or the old accept always ended before the new socket was open.
- `/proc/self/maps` has size 0, so a read that trusts the size finds no mappings, and a check for "not mapped" always passes.

## Remaining Issues

- The kqueue versions of the backend fixes are only compiled, not run.
- A connect or cancel that ends at once and whose callback returns `.rearm` still reports a failed submit to the caller (epoll). No caller does that.

## Key References

- `src/rpc/server.zig` - `deinit`, `ops_in_flight`
- `src/io/event_loop.zig` - `submitPendingSend`, `retryStalledSends`, `startHalfOpen`
- `src/io/epoll_mmap_io.zig` - `abandonMmapSetups`, `installMappedRegion`
