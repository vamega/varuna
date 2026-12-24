# Pauses of the event loop while torrents start

The event loop stood still for 20 to 30 ms at a time while many torrents started. A temporary trace of wall and CPU time per part of a pass (not committed) showed why. In the long passes nearly all time was in making and joining threads, and little of it was CPU time.

## Causes and changes

- **Five threads and a ring for each torrent.** A start made one thread. That thread made a ring of its own, and the ring made four threads for operations that the kernel does not know, each with 1 MiB of memory. All of it went away after one torrent. The event loop waited for the kernel, which maps and unmaps memory for one thread at a time. Now at most eight threads take all starts, and each keeps its ring (`src/io/worker_pool.zig`, `getStartWorkers` in `src/io/event_loop.zig`, `initOneshotFor` in `src/io/backend.zig`).
- **Start threads as important as the event loop.** On two cores they pushed it aside each time they got work. They now run at nice 10 (`lowerPriority` in `src/runtime/thread_compat.zig`, Linux only).
- **A walk along the whole queue in one pass** to find torrents that wait for a start. It now looks at 512 places in a pass and goes on from there (`tickStarts` in `src/daemon/session_manager.zig`). If the order changed on the way, it walks again.
- **Scrapes of up to 512 torrents in one pass**, 14 ms of CPU time, because torrents that started together are due together. Now at most 32 announces and scrapes on schedule go out in a pass, and the others wait for the next visit 5 s later (`tickActiveSessions`).

## Also fixed

- With `disable_trackers` a torrent still scraped its trackers (`maybeScrape` in `src/daemon/torrent_session.zig`).
- A torrent that is removed takes back a start that has not begun (`Job.cancel`). Otherwise it would wait for the starts of others, which may hang on a disk that is gone.

## Measurements

`zig build perf-large-install -Doptimize=ReleaseFast` on ARM with two cores. The prober shares them with the daemon.

| | before | after |
|---|---|---|
| 2,000 torrents in one request: until all run | 2.7 s | 1.3 s |
| longest pause | 26.2 ms | 8.1 ms |
| replies slower than 5 ms | 211 of 409 | 3 of 986 |
| load at the begin | 1.12 | 1.76 |
| 50,000 torrents, one in a request: until all run | 90.7 s | 28.6 s |
| longest pause | 19.4 ms | 15.1 ms |
| replies slower than 5 ms | 928 of 29,453 | 11 of 19,287 |
| memory after that | 761 MiB | 575 MiB |
| load at the begin | 0.98 | 2.15 |

`perf-large-install` now prints how many replies took longer than 5 ms, and how long it takes until the last torrent runs.

## What is left

- A few pauses of 5 to 15 ms with 50,000 torrents. One part is the growth of the hash maps, which move all entries when they double (about 8 to 13 ms of CPU time at 50,000, a few times in all). The other part is wall time without CPU time: other threads and programs had the two cores.
- The tests count work and not time: threads and rings, places of the queue in a pass, torrents that ask a tracker in a pass.
- `test-qbittorrent -- seed-restart-utp-plain` stalled in `verify -- --full` and in 2 of the next 12 runs, at a load of 12 to 17. In 30 more runs it passed, and so did 30 runs without this change next to them. The log shows that varuna came back, connected again, and then got nothing, which fits the uTP connection that varuna does not end properly (see `2026-12-23-seed-restart-stall.md`), but the cause is not proven.
