# A piece that has arrived is not downloaded again

## What was wrong

- A piece counted as open until its last byte was on the disk. In the endgame,
  `claimPiece` gave open pieces to anybody. So a peer or a web seed that became
  free fetched a whole piece again while it was hashed or written.
- `claimPiece` gave out pieces that others had claimed. When the second one gave
  up, it released the claim of the first, and a third could start.

## What changed

- `PieceTracker` has a third state, `arrived`: all bytes are in memory. Peers and
  web seeds call `markArrived`. The first copy wins, and a second one is dropped.
  A wrong hash or a failed write calls `releaseArrived` (`src/io/peer_policy.zig`),
  and the piece can be claimed again.
- `claimPiece` gives out only pieces that nobody has. In the endgame, peers join
  the `DownloadingPiece` of other peers (`joinablePiece`).
- A web seed takes a piece from peers only if they have left it or are slow
  (`slowPeerPiece` in `src/io/web_seed_handler.zig`), and a peer helps a web seed
  only after 10 seconds (`slowWebSeedPiece`). If the web seed is first, the peers
  get a `cancel`.
- `releaseDownload` gives a piece back only if nobody else downloads it.
- A block of a prefetched piece was counted twice in `inflight_requests` when the
  peer had no current piece (`src/io/protocol.zig`). That happens only in between
  two steps, if at all, but the condition is right now.

## Numbers

| check | before part A or B | now |
|---|---|---|
| Whole-daemon simulator, `--with repeated_requests`, seeds 1..200 | 21 fail | 0 fail |
| `downloaded` of `test-swarm`, 64 MiB, 1, 3 and 10 seeders | 1% to 11% too much | exact |
| `downloaded` of the five web seed scenarios | 31% to 262% too much | exact |
| `leech-utp-plain` and `leech-utp-encrypted`, load of 20 on 12 cores | 23% too much, once | exact |

The endgame still sends some blocks twice, at most 0.6% in those runs. They count
as `total_wasted`.

## Tests

- The simulator checks `asked-again` and `downloaded-too-much` in every run now.
  The switch `repeated_requests` is gone. Seeds 1..300 pass.
- `tests/received_once_test.zig` counts every block that peers and a web seed
  send, with slow hashes and writes. One source: each block once. Several peers:
  twice at most.
- `test-swarm` and `test-web-seed-e2e` fail now if `downloaded` is not exactly
  the size of the torrent, or if more than a tenth is wasted.
- Six mutants in `tests/mutants.zon`, from `prefetched-block-counted-twice` on.
