# Bound what other DHT nodes can do to memory and startup

## What changed

- **Peer store** (`src/dht/peer_store.zig`). One `get_peers` token is bound to
  an address, not to an info-hash, so one node could announce any number of
  hashes. Each took a list of its own, and a sweep removed at most 16 of them:
  after 20,000 announces and their expiry, 19,984 were left. Now all peers are
  in one table of 4,096 rows with a column for each field (266,240 bytes),
  allocated at the first announce. Torrents exist only through their peers, so
  they have the same limit.
- **Who has to go.** A source has at most 128 places and replaces its own
  oldest. A source is an IPv4 address or an IPv6 /64. In a torrent with 100
  peers a source replaces its own peer first. A full table takes the oldest
  place of the source with the most.
- **Sweep.** It removes everything that expired, and returns at once if nothing
  can have expired. `get_peers` does not sweep any more, because it skips
  expired peers anyway.
- **New engines** (`src/dht/dht.zig`, `initInPlace`). `create` set each field by
  hand and forgot `proxied_bootstrap`, so an answer with an 8-byte transaction
  ID was compared with uninitialized memory. `init` and `create` now share one
  struct literal, where a field without a value does not compile.
- **Saved nodes** (`src/dht/persistence.zig`, `src/dht/routing_table.zig`).
  A port outside 1 to 65535 skips the row. It is read as 64 bits, or 2^32 + 6881
  would pass for 6881. Differences of times saturate. A time in the future
  counts as never, or the node would count as good until then.

## What was learned

- The forgotten field did no visible harm in Debug builds: 0xaa bytes give a
  time long ago, so the entries looked expired. Only the check for `null` fails
  without the fix, not the packet.
- The store was measured in a separate program with `-O safe`, on a busy
  machine: 19 us for an announce to a
  full table, 1.5 us for a `get_peers`, and 6 ms to remove all 4,096 peers at
  once when each has another source.
- `std.mem.eql` for 20 bytes dominated these scans. A look at the first four
  bytes before it made announces 2.5 times as fast, and 15 times in Debug.

## Limits and follow-up

- Many real addresses can still displace others: with more than 4,096 sources,
  or 100 for one torrent, the oldest go.
- A client with more than 128 torrents in a very small DHT is found for the
  newest 128 only on each node.
- Not changed: an answer with 100 IPv6 peers does not fit in 1,500 bytes, so
  `encodeGetPeersResponseFull` fails and `respondGetPeers` sends nothing.
- Not changed: `formatAddress` saves IPv6 nodes as `[address]:0`, which
  `resolveIp` rejects, so they are saved but never loaded.
