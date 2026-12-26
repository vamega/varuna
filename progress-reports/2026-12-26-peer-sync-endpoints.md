# WebAPI peer endpoints

During verification of [download pools](2026-12-26-download-pools.md),
seed 1142 exposed the [previously reported duplicate JSON key](2026-12-25-client-replacement-review.md#follow-up-investigation).
The baseline `3ccf6bb3` fails too. Reproduce on the earlier build with
`zig build sim-daemon -- --seed 1142 --only 1,2,3,4,19`. Inbound and
outbound uTP connections share the same address and port.

The daemon emitted every connection under its IP and port in
`sync/torrentPeers`. The saved hash map could hold only one value for
that endpoint and leaked the displaced key. The first connection in
peer-slot order now represents the endpoint in full replies, changes
and removals. When it goes, a remaining connection can supply changed
fields. Removal means the last connection went away.

Build the snapshot while encoding the reply. Hash each representative
once, free duplicate keys immediately and publish only after successful
serialization. On allocation failure, discard the pending snapshot
and preserve the previous revision. The fixed suite now runs 27 seeds
twice. Full and reduced replays of 663, 1142 and 1938 passed twice.
Tests cover strict parsing, replacement, removal, torrent isolation
and all allocation failure points. Both mutations were caught.

See `src/daemon/session_manager.zig:4171,4191`,
`src/rpc/sync.zig:544,578,618,1164,1211` and `build.zig:1531`.

For a focused debug comparison, use 64 distinct ports on localhost
and a borrowed list of peers. Seven batches of 150 replies of each
kind after one warm-up, with a counting allocator on fixed request
storage and another on the libc-backed snapshot. Median thread CPU
time per reply, on a busy host, gives an indication of the size of
the work. This omits peer discovery, I/O and request parsing.

| Reply | Request allocations | Request bytes | CPU ms |
|---|---:|---:|---:|
| Full | 74 → 1 | 94,645 → 76,757 | 2.337 → 1.976 |
| Unchanged | 74 → 1 | 18,019 → 131 | 0.889 → 0.391 |

Persistent storage still took 69 allocations requesting 15,472 bytes
per snapshot. The request counts exclude in-place growth. These are
allocator calls within the request slab, separate from the libc counts
in the download report. The same-size replies contained no duplicates
in this comparison. The regression tests use colliding endpoints.
