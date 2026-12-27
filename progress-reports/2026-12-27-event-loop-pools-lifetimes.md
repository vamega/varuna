# Event loop pools and lifetimes

A review of the upload cache, the dials, startup, shutdown and the buffer
pools of the event loop. Every fault below has a test that failed before its
fix and a mutant in `tests/mutants.zon`.

## Seed cache

- `removeTorrent` forgot the key of the cached piece, but not its buffer. The
  buffer counted against `PieceBufferPool.live_limit`, and with a full pool
  `hasUploadRoom` refused every other torrent.
- Each queued answer now holds a reference to its buffer. A displaced piece
  needs no list of its own, so `deferred_piece_buffers` is gone. Cancelling,
  flushing and shutdown release the reference. The answers of a removed peer
  are released by the flush at the end of the pass, not in `removePeer`,
  because a peer can be removed while the flush goes through the queue.
- A uTP batch that failed in the middle was sent again from its first block.
  It now continues with the block that failed.
- One plaintext batch had two parts for each queued block, without a limit.
  Above 512 blocks the kernel refuses the send, and the peer was dropped. A
  batch now ends at `buffer_pools.max_send_blocks`.

## Opening the UDP socket

`processPeerCandidates` opened the UDP socket in the middle of its loop, which
ran callbacks of other operations. One that removed a torrent broke
`dialing_torrents`, and `addManualPeers` calls it with the lock of the session
manager held. The dial now leaves the candidate as it is and sets
`utp_listener_wanted`. `tick` opens the socket right after the dials and dials
again, so the first uTP dial does not wait for another pass. `addUtpPeer`
returns `error.NoUtpListener` without a socket.

After a failure `checkSource` tries the socket again. The candidates no longer
wait then, and change to TCP as before.

## Startup and shutdown

- The value of `SO_RCVBUF` was on the stack of `openUtpListener`. If a tick
  failed, the abandoned request still pointed there. It is a constant now.
- Shutdown did not mark peers that still waited for their socket, so a late
  socket was set up and connected during the drain.
- `initBareWithIO` and `init` leaked what they had when a later step failed.
  `initBareWithIO` owns the I/O backend from the call on, also if it fails. The
  hasher starts last. A hasher without memory is an error now; one whose
  threads cannot start still leaves the event loop without a hasher.

## Pools

- A message buffer carries its class. Before, its length chose the pool, so a
  shortened one went to the wrong pool.
- A packet handle carries the generation of its slot. Before, freeing an old
  handle freed the packet of the next owner.
- `HugePageCache.init` overflowed for a size near the end of the address
  space, and `available` left out the holes.
- A stateless uTP RESET has no slot. Before, it named slot 0, so the
  connection there was flushed.
- Assertions: a double or foreign release in every pool, memory that is still
  in use when a pool ends, and `removePeer` of a free slot.

## Remaining

- `UtpPacketPool.growForClass` limits a growth step to `usize`. No 32-bit
  build runs in the tests, so nothing checks this.
- This report is not linked from `AGENTS.md` yet: other changes in progress
  edit that file.

## Code

- `src/io/seed_handler.zig`: `setCachedPiece`, `dropCachedPiece`,
  `flushQueuedResponses`
- `src/io/event_loop.zig`: `initBareWithIO`, `startWantedUtpListener`,
  `openUtpListener`, phase 1 of `deinit`
- `src/io/buffer_pools.zig`: `MessageBufferPool`, `max_send_blocks`
- `src/net/utp_packet_pool.zig`: `slotOf`
- `src/storage/huge_page_cache.zig`: `free`
