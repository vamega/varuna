# Whole-daemon simulation, third round: lying peers, private torrents, v2

## What changed

- `src/sim/daemon/seed.zig` (`Lie`): peers that send wrong data or wrong
  metadata, promise and do not send, claim pieces, flood, or send unasked blocks.
- `src/sim/daemon/dht.zig` and PEX in the seeds: a stranger that only these know,
  so that a private torrent that listens to them is seen.
- `src/sim/daemon/content.zig`: v2 and hybrid torrents, also hybrid magnets.
- `src/sim/daemon/disk.zig`: only the written pages of a file take space.
- `tests/received_once_test.zig`: the web seed download failed when it took longer
  than 30 real seconds, as on a slow machine.
- Strange upload limits for torrents that exist (`limitAnswered`).
- Checks and proofs: `docs/whole-daemon-simulation.md`.

## Bugs found and fixed

- The peer that sent the last block of a shared piece was blamed if the piece was
  wrong. Now only a peer that sent all of it (`SmartBan.sentAlone`).
- Smart ban finds the bad block only when the piece is right the next time. If the
  bad peer always takes part, that never happens. A piece that was wrong is now
  taken from one peer only (`DownloadingPiece.one_peer_only`). libtorrent does the
  same with its "parole" mode.
- The ban for too many wrong pieces did not reach the other torrents
  (`ban_list_dirty`).
- `checkPeerTimeouts` skipped peers that dialed us, so two silent ones could hold
  a block for ever.
- A peer that dialed us and said nothing had no time of last activity, and so kept
  its slot for ever (`handleAccepted` in `src/io/peer_handler.zig`).
- Sequential mode never came back to a piece that one peer did not have
  (`claimSequentialLocked`).
- `EventLoop.deinit` gave late datagrams to a freed DHT engine.

## Found, not fixed here

- BEP 52 hash messages (21 to 23) carry a 4-byte file index. The standard has the
  32-byte pieces root, so no other client understands them.
- Magnet links with only a v2 hash are refused.
- A tracker that never answers makes the daemon treat its whole host as silent, so
  the goodbyes of other torrents to that host are left out.
- With fewer than 8 DHT nodes the daemon bootstraps again about 10 times a second
  and never searches.
- Automatic bans are lost at a restart, as in libtorrent.

## What was learned

- A liar next to one honest peer proves little: both of the piece bugs needed
  either a lifted ban or two liars at once.
- The rule "blame only who is certainly guilty" needs a way to become certain. The
  first fix without that way made a download hang.

## Left

- See "Not Done Yet" in `docs/whole-daemon-simulation.md`.
