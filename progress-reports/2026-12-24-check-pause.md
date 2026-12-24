# The Pause While Many Added Torrents Are Checked

Adding 4,000 torrents with existing files stopped the API for up to 940 ms at a time.

## Cause

The event loop itself was blocked, so peers waited too. A timer around each part of a pass showed, on the aarch64 machine:

- The slowest passes took 350 to 520 ms, and more than 95 % of that was in `processHashResults`. The thread used only 10 to 12 ms of CPU.
- Inside it, `io.read` took 519 of 522 ms, and one single call 199 ms. When the submission queue is full, `RealIO` submits it. The likely reason that this sleeps: 1,000 and more reads were waiting, the queue of the disk holds 256 requests, and the kernel waits for a free one in `io_uring_enter`.
- Freeing buffers, planning, logging and the lock of the hasher took about 1 ms together.

Each check reads 4 pieces at once, but nothing limited the number of checks. 300 to 440 ran together.

The slow add requests had the same cause. The same loop answers them, so they waited when checks began before the last request. When all requests came first, they took 0.15 s before the fix too.

## Fix

- All checks share a budget of 64 pieces and 64 MiB (`recheck.Budget`, `src/io/recheck.zig`). A piece spread over many files counts once for each file. The last piece may go beyond the limit, so a piece of any size can be checked.
- In each pass `EventLoop.fillRechecks` gives free room to the oldest checks.
- `tickSessions` looked at every torrent that waits for a check in every pass. Now it takes 512 at a time (`busy_walk_part`). Without this the fix made Nexus about 9 % slower, because there are more passes now.

## Numbers

4,000 torrents of 1 MiB with 64 pieces each, 50 in a request, release builds, page cache dropped first. Three runs each, in turns.
`zig build perf-large-install -Doptimize=ReleaseFast -- --existing --torrents 4000 --pieces 64 --batch 50`

| | aarch64 before | after | Nexus before | after |
|---|---|---|---|---|
| Requests | 2.3, 0.14, 0.15 s | 0.16, 0.14, 0.35 s | 1.06, 1.17, 1.12 s | 0.25, 0.19, 0.17 s |
| Requests and checks, until all seed | 42.3, 42.3, 42.3 s | 43.0, 42.9, 43.1 s | 2.57, 2.62, 2.29 s | 2.65, 2.43, 2.44 s |
| Longest pause of the API | 824, 814, 832 ms | 22, 44, 16 ms | 14, 59, 12 ms | 70, 5, 6 ms |
| Memory, at most | 199, 202, 202 MiB | 167, 171, 168 MiB | 162, 164, 180 MiB | 175, 160, 167 MiB |

Before is a00d4f9, after is the code of 588c8d9.

On the aarch64 machine the checks take about 0.7 s (1.6 %) longer. It is there in every run. The disk gives about 95 MB/s, and with fewer waiting reads the kernel may merge fewer of them. The measurement also asks the API ten times as often when the answers come fast. Which of the two costs the time is not known. To count a piece as read as soon as it goes to the hasher did not help, so that is not in the code.

Nexus has a fast NVMe disk with a queue of 1,023 requests, and had no long pauses before. There the add requests got faster (1.1 s to 0.2 s), and the checks that ran during them now run after them.

Other limits, before the change to `tickSessions`: 32 pieces took 3.2 to 3.6 s in all on Nexus. 128 were not faster than 64 there. On aarch64 one run each gave 43.2 s with 32, and 42.6 s with 128.

## Remaining Issues

- The limit does not adapt to the disk. A disk with a shorter queue, or one that is busy with writes, can still block the loop for a short time.
- Reads for uploads have no such limit together. This was not measured.
