# Peer sync: inline endpoint keys and pre-sized snapshots

## What changed and why
- `/api/v2/sync/torrentPeers` (`PeerSyncState`) previously heap-allocated one
  `"ip:port"` / `"[ipv6]:port"` string per connected peer on every poll and
  walked/freed every key when a snapshot was evicted.
- Replaced the per-peer string keys with `PeerEndpointKey` (`src/rpc/sync.zig:722`),
  stored inline up to 64 bytes (`len: u8, buf: [64]u8`). Real IPv4/IPv6 endpoints
  fit with room to spare; only synthetic keys longer than 64 bytes fall back to a
  heap slice, tracked by `Snapshot.has_heap_keys` so `Snapshot.deinit` is O(1) for
  the common inline case.
- The snapshot map is now `std.HashMapUnmanaged(PeerEndpointKey, u64, Context, 80)`
  (`src/rpc/sync.zig:521`), pre-sized with `ensureTotalCapacity(peers.len)` before
  the loop (one map allocation, no rehash).
- The JSON output buffer is pre-sized via `Writer.Allocating.initCapacity`
  (`src/rpc/sync.zig:574`), capped at 1 MiB, while keeping `std.json.Stringify`
  and `PeerJson` byte-for-byte identical (including `json_body.Text` escaping and
  `utp: ?UtpSocket.Snapshot`).
- Endpoint formatting, duplicate-endpoint first-slot behavior, delta unchanged /
  changed / removed handling, and current snapshot publication on success remain
  unchanged.

## What was learned
- `std.HashMapUnmanaged` still makes one allocation per map growth, so
  `ensureTotalCapacity` reduces snapshot state allocations from N per-peer strings
  plus repeated map growth to exactly one allocation per poll.
- A counting allocator test over 50 mixed IPv4/IPv6 peers confirms one allocation
  per `computeDelta` on `PeerSyncState.allocator`.

## Tests and mutants
- Added unit tests for IPv4/IPv6 bracketing, already-bracketed IPv6, >64-byte
  inline fallback, IPv6 delta changes/removals, long-key snapshot cleanup, and
  one-allocation-per-poll behavior (`src/rpc/sync.zig:1340`–`1509`).
- Updated existing `peer-sync-repeats-key` / `peer-sync-publishes-failed-rid`
  anchors and added `peer-sync-double-brackets-ipv6` to `tests/mutants.zon`;
  `tests/mutants-caught-by.tsv` updated for the new caught mutant.

## Remaining issues / follow-up
- `std.json.Stringify` reflection remains for changed peers; unchanged peers emit
  nothing. Direct `json_body` writes could be explored if profiling shows peer JSON
  serialization is still hot.
