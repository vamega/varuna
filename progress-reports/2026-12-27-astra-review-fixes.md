# Review fixes: torrent creation, piece-count limits, storage waits, and protocol edge cases

An adversarial review of the 30 memory-safety commits through `be1ceabb` validated the high-risk refactors and surfaced 9 remaining bugs plus 4 hardening nits; exercising the `maxInt(u32)` pure-v2 test fixture also exposed a live 137.4 GiB OOM-DoS vector in `MissingHashes.init`.

## What changed and why

- **Torrent creation lifecycle (`src/torrent/create.zig:342, 529, 600`):**
  - Removed the inner `defer allocator.free(full)` inside `collectFiles`'s directory branch that double-freed `full` alongside the outer `errdefer` on recursive error.
  - Cleared `spawned = 0` immediately after joining workers in `hashPiecesParallel` so returning `error.HashWorkerFailed` does not join the same threads a second time in `errdefer`.
  - Added `errdefer allocator.free(ple.layer_data)` before `piece_layer_entries.append` during hybrid directory creation.
- **Piece-count ceiling and overflow-safe bitfields (`src/torrent/metainfo.zig:16, 179, 250, 275`, `src/torrent/missing_hashes.zig:60`, `src/bitfield.zig:32, 76`, `src/io/protocol.zig:116`):**
  - Enforced `metainfo.max_piece_count = 2 * 1024 * 1024` (matching libtorrent's default `max_pieces`) after piece-layer validation so a 100-byte crafted pure-v2 `.torrent` cannot request 137.4 GiB in `MissingHashes.init` or 8.6 GiB in `PieceTracker.init`.
  - Made `Bitfield.byteCount`, `Bitfield.hasAny`, `protocol.zig` bitfield/spare-bit validation, and `MissingHashes.init`'s `alignForward` overflow-safe up to `maxInt(u32)` as defense-in-depth.
- **Abandoned storage waits (`src/storage/writer.zig:76, 188, 468, 560-740`):**
  - Added reference-counted `FileHandles` for live `PieceStore.sync` and pre-copied `owned_files` for transient `init`/`initPooled` batches so descriptors close once both the store and all in-flight operations finish, rather than leaking permanently after backend recovery.
- **Protocol, DHT, seeder, and FFI hardening:**
  - `src/io/protocol.zig:187` and `src/io/peer_policy.zig:831`: refresh `request_started_at` only after accepting a valid whole block that settles a request owed by this peer.
  - `src/dht/dht.zig:894`: budget `get_peers` responses within a 1,452-byte IPv6-safe UDP payload so 100-peer IPv6 swarms emit as many peers as fit instead of silently failing encoding.
  - `src/io/seed_handler.zig:525`: require `r.slot_generation == self.slot_generations[slot]` in `cancelQueuedResponse`.
  - `src/io/real_io.zig:1523`: close unused socketpair ends immediately after `fork`, handle EOF for `SkipZigTest`, bound `/proc` polling, and reap child processes on every error path.
  - `src/net/utp_packet_pool.zig:26, 60, 146`: widen slot/handle generations to `u64`, increment once per final release, and assert `handle.buf.ptr == slot.ptr`.
  - `src/io/tls.zig:171`: reject empty hostnames and hostnames containing embedded NUL bytes before BoringSSL C identity checks.
  - `src/storage/huge_page_cache.zig:74, 161`: assert `in_use == 0` alongside `outstanding == 0` in `reset()` and `deinit()`.
  - `src/net/ban_list.zig:290-380`: propagate `OutOfMemory` from `listBans`, `listRanges`, and `getBannedIpsString` instead of silently omitting entries.

## Verification

- All 20 new and updated mutants in `tests/mutants.zon` were caught (`0` survived, `0` unsure, `0` stale).
- `zig fmt --check build.zig build src tests`, `zig build test -j1`, `zig build check-all`, and `zig build test-syscalls` all passed.
