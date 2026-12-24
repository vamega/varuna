# Tests that wait less

`zig build test`, with the programs built before:

| machine | before (f42b7b1) | after (5d6e23f) |
|---|---|---|
| Nexus, x86_64, 12 cores | 383 s (load 6 to 13) | 178 s (load 9 to 12) |
| ARM, 2 cores, `-j1` | 381 s (load about 1) | 272 s (load about 1.5) |

`integration` added about 15 tests in between. `tests.all` alone went from 505 s to 133 s on Nexus at a load of about 10.

## What changed

- SQLite in the tests no longer waits for the disk (`tests/crash_vfs.zig`). A killed process leaves the same files with or without a sync, and for a power failure the layer keeps its own copy of what was synced. The crash tests stop at as many places as before: 452 for a kill, 452 for a power failure, and 231 of each during the upgrade.
- The files of `tests/restore_test.zig` are in `/dev/shm` (`fs.memoryTmpDir`), except for the test about holes in files. The ring syncs those files too, and a busy disk needs seconds for that.
- `SimIO` copies file contents by words instead of bytes, and does not fill its receive queues. A test compares the files with a model that keeps each byte by itself.
- The web server of `tests/received_once_test.zig` offers 256 KiB at a time. `SimIO` hashes a whole buffer each time that a part of it is sent, so 12 MB took most of the time of the test. Its HTTP client uses the simulated clock now: with the real one, a slow machine ran into the timeout of 30 s.
- `tests/side_by_side.zig` checks independent cases of one test on several threads. Magnet links, block counts, speed limits and the seeds of the MSE and smart ban tests use it.

No case, seed or assertion was removed. All 248 seeded bugs are caught (seed 0xff5f2797), 221 of them by the same test as before. The others were new, except `store-stats-lost-when-added-again`: the property test missed it with this seed, and `torrent_store_test` caught it.

After a merge of `integration` (ffdc302) all 266 were run again: 265 were caught, and `hash-result-charged-to-next-peer` did not compile, because 37173f2 had changed the code around it. Repaired, it survived. A peer is blamed only for a piece that it sent alone, by address, so the wrong slot no longer brings a penalty. It still brings trust for a good piece, and no test looked at that. "a hash result does not count for or against the next peer in the slot" (`tests/peer_rules_test.zig`) does now.

## The two bugs that once survived

- `prefetched-pieces-stranded` is caught again since 5993619. Before that, a peer could join its own prefetched piece as if another peer had it, and so went on although the bug was there. This comes from reading the code, not from a run.
- `v2-empty-file-takes-a-piece` was found by a property test with 26 of 40 seeds. A direct test in `src/torrent/layout.zig` finds it always.

## Left as it is

- `tests/magnet_test.zig` still waits about 25 s. Its ticks take up to 100 ms of real time to see that nothing happens. Shorter ticks would watch for less time.
- `tests/io_random_test.zig` syncs a real disk on purpose, because it compares `SimIO` with real backends.

## Open

- When a test in `tests/restore_test.zig` fails, its daemon is not stopped. The hasher thread then reads freed memory, and the crash hides the failure. This happened once on Nexus, after "pieces that finished just before a pause or an exit are saved as finished", while the files were still on the disk. The likely failure is `SyncNeverEnds` from a slow sync.
- One run on ARM, under a sampling profiler, reported a leak in one test. The name was not kept. Later runs were clean: four on ARM, one of them with the profiler, and six on Nexus.
