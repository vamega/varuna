# Repeated requests in the endgame

## What was wrong

- At the end of a download, `tryFillPipeline` filled the free pipeline of a peer
  with blocks that others had been asked for. It started at the first block on
  every call and recorded nothing. So one peer got the same request again and
  again, and sent the block each time. The whole-daemon simulator found this in
  123 of its seeds 1..200.
- Every ReleaseFast daemon crashed as soon as a torrent was added. The `Statfs`
  struct in `src/storage/disk_space.zig` had 112 bytes, and the kernel writes 120.

## What changed

- The endgame begins for a peer when it owes us nothing and we have nothing else
  to ask it for. It then gets one block that another peer owes us
  (`src/io/peer_policy.zig`, "Phase 3"). libtorrent does the same.
- Before that, such a peer gets the free blocks of its pieces, also beyond its
  fair share. Before, they waited for slower peers while the quick one
  downloaded duplicates.
- A block is asked of two peers at most, and once of each. `BlockInfo` in
  `src/io/downloading_piece.zig` holds both slots, so a request allocates nothing.
- When the block arrives, `settleRequests` sends `cancel` to the other peer. A
  block of the wrong size does not.
- When a peer chokes us or leaves, or a request cannot be sent, the block stays
  with the other peer. Without another peer it can be asked for again.
- `total_wasted` now also counts blocks that arrive for nothing.
- `zig build test-swarm` takes `SEEDERS=N`, and prints the speed and how much
  arrived more than once.

## Numbers

Loopback on Nexus, ReleaseFast, 256 MiB, TCP, medians. "Wasted" is what arrived
for nothing, as a part of the torrent.

| pieces, seeders | runs each | MiB/s before | MiB/s now | wasted before | wasted now |
|---|---|---|---|---|---|
| 256 KiB, 1 | 9 | 56 | 65 | 0 | 0 |
| 256 KiB, 3 | 11 | 70 | 70 | 1.2% | 0.02% |
| 256 KiB, 10 | 12 | 61 | 82 | 4.0% | 0.2% |
| 4 MiB, 1 | 9 | 60 | 64 | 0 | 0 |
| 4 MiB, 3 | 25 | 49 | 41 | 2.9% | 0.01% |
| 4 MiB, 10 | 11 | 72 | 75 | 11% | 0.07% |

Other work kept the machine busy, and equal runs differ by up to five times. So
the speeds only show that there is no large loss. In 14 more pairs of the case
"4 MiB, 3 seeders", the time of each 10% was printed. The slow runs lose their
time before 80%, where all peers still get new pieces and both versions do the
same. The last 20%, with the endgame, took 1.26 s before and takes 0.89 s now
(medians). The rows with one seeder were measured before free blocks came first;
that part needs two peers on a piece.

`downloaded` is still 1% to 11% above the size of the torrent. These are whole
pieces that are fetched again, see below.

Whole-daemon simulator with `--with repeated_requests`, seeds 1..200: 128 failed
before and 27 fail now. Seed 280 passes.

## What remains

- 25 of the 27 are `asked-again` or `downloaded-too-much`. In the 22 that were
  run again, each repeat starts with a piece that had already arrived. Such a
  piece still counts as open while it is hashed and written, so the whole piece
  is fetched again. This is the next change.
- The other two fail without this change too. Seeds 66 and 258 report
  `queue-flaps`. Seed 191 reports `wrong-content`: a torrent is deleted directly
  before the daemon stops, and is added again later. The daemon then calls it
  complete, but the files have other bytes. The cause is not known. Shortest run:
  `zig build sim-daemon -- --seed 191 --only 9,10,13,14,20,26,27`.
- Varuna does not support `reject` (BEP 6), so a peer cannot refuse one request.
