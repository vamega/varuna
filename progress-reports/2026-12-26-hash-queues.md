# Reserve hash results and bound the worker queues

Replace shifts under the queue lock with rings for 2,048 verification
jobs and 256 Merkle jobs. Each verification reserves one result until
the loop collects it. Swap two arrays on drain. A worker needs no heap
growth to return a piece. Keep Merkle's separate result reservation.
Reject a full queue before taking ownership. Admission counts pending
reads, partial pieces and web runs conservatively, so reads in the hash
queue can reduce available capacity twice. Allow joins to partial pieces
and reserve the last 64 places from new peer claims.

See `src/io/hasher.zig:17,60,270,337,1011`, `src/io/event_loop.zig:3286`,
`src/io/peer_policy.zig:268`, `src/io/recheck.zig:33`,
`src/io/seed_handler.zig:212` and `src/io/web_seed_handler.zig:139`.

Plain TCP, 64 KiB pieces against `7e7ee8b2`. Median throughput went
from 1,664 to 1,668 MiB/s, combined CPU from 1.770 to 1.775 s and peak
RSS from 34.29 / 42.24 to 34.54 / 42.81 MiB for seed / download.
The arrays cost space even at low load. Recheck calls went from 1,713
to 1,707. Download calls fluctuated from 629 to 554. The main benefit
is guaranteed handoff and constant dequeue cost. All 12 files matched.
130 focused tests passed and three mutations were caught. A forced
allocation failure covers filling, rejecting, draining and reusing the
queue. Check long backlogs and fairness under mixed workloads next.

Use the [transfer method](2026-12-26-encrypted-batches.md) for this comparison. Optimized builds of later changes can run on separate physical cores. Treat small timing shifts as inconclusive.
