# Memory use and locality

Profiled release daemons with generated seed collections and byte-checked
TCP and uTP transfers. Compared isolated prototypes for ownership, buffer
compaction, scan scope, file lookup, piece selection and vector operations.
The [evaluation](../perf/memory-locality.md) records inputs, ranges and
limitations. Daemon code and defaults are unchanged.

- Reducing the initial uTP pool to 8 MiB and sharing v1 input between
  session layers lowered median post-poll RSS from 365 to 223 MiB across
  2,000 seeds of 1,500 pieces each. Tiny torrents saw little gain from
  sharing bytes. Test growth under loss and preserve v2 input lifetimes.
- The piece completion path walks 4,096 peer slots. Make the existing
  per-torrent index reliable on allocation failure before using it here.
  The narrower scan used 23% less median TCP leecher CPU under lighter
  load. Delaying uTP compaction gave inconsistent results.
- Keep 16 KiB requests. Budget live whole pieces and pending sends.
  WebAPI spills can remain until a slot is reused. Test releasing them
  after response cleanup. Vectorized availability updates merit a separate
  differential test against scalar inventory processing.

All 38 default `zig build verify` checks passed on the original code.
All 72 transfer comparison outputs matched the source bytes.

Key code includes `src/net/utp_packet_pool.zig:139`,
`src/torrent/session.zig:101`, `src/daemon/torrent_session.zig:2509`,
`src/io/peer_policy.zig:1158`, `src/io/event_loop.zig:1318`,
`src/io/downloading_piece.zig:83`, `src/rpc/server.zig:754` and
`src/torrent/piece_tracker.zig:252`.
