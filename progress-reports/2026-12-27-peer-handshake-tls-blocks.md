# Check what peers and HTTPS servers claim

Five groups of bugs let a peer or server do more than it should. Each has a test
that failed before the fix, and mutants in `tests/mutants.zon`.

## What changed

- An encrypted inbound peer could use the key of torrent A and then join torrent
  B. It stayed in the list of A, so removing the peers of A could not finish. The
  peer now joins once, after the BitTorrent handshake, and only the torrent of
  its key. Torrents are compared, not hashes, because a hybrid has two
  (`rememberMseTorrent` and `continueInboundHandshake` in `src/io/peer_steps.zig`).
- When an inbound peer gave up its encryption handshake, we dialed it back. Only
  outbound peers are redialed now, and none during shutdown (`redial` in
  `src/io/peer_handler.zig` and `src/io/utp_handler.zig`).
- Direct HTTPS accepted a valid certificate of any other host. The name or
  address is now always checked (`init_on_context` in `src/io/tls.zig`).
- A PIECE message could cover the blocks of other peers, who then got the blame,
  or leave a part of its own block empty. Only one whole block at its own offset
  is taken (`isWholeBlock` in `src/io/downloading_piece.zig`). A block index past
  the piece and a piece with more than 65535 blocks are refused.
- A peer could ask for metadata without reading the answers. It now has the limit
  that already applied to hash requests (`hasTooMuchUnsent` in
  `src/io/protocol.zig`).
- Without hasher threads, a write that failed at once left the piece claimed. The
  piece leaves the registry before the write starts now
  (`completePieceDownload` in `src/io/peer_policy.zig`).

## What was learned

- `EventLoop.addInboundPeer`, which only tests use, attached the peer early and
  hid the difference to the real accept path. It waits for the handshake now.
- Torrent IDs contain a generation. The ID that a peer keeps from its encryption
  handshake never matches a later torrent in the same place.
- Tests with blocks of a few bytes do not work any more. A block has 16 KiB,
  except the last one of a piece.

## Follow-up

- A rejected block leaves its request open until the usual timeout.
- HTTPS trackers and web seeds whose certificate does not name their host fail
  now. There is no setting to accept them.
