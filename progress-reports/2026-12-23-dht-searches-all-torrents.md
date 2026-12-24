# The DHT Searches for All Torrents, in Turn

## What Was Wrong

- **The limit of 4,096** was ours, not one of the DHT. Torrents after it got no search and no announce.
- **More than 16 torrents starved.** Every 5 minutes all torrents were due at once, in the order of the list. The first 16 got the lookups, and the others were passed over until the next time, when the same 16 came first. With 60 torrents in a simulated DHT, most of them were searched once and never again.
- With 4,096 torrents, the loop tried to start a search for each of them in each pass. That cost 115 µs per pass.
- An answer to a lookup that had been stopped went to the next lookup in the same slot, so the peers of one torrent could be given to another one.

## What Changed

- `DhtEngine.searches` is a map without a limit, and each torrent is in one of three queues: new, wanting (a download without peers) and rest. To add, remove, ask again and pick are all O(1).
- **Turns.** Whoever has waited longest is next. Wanting counts three times. A new torrent goes first, but if others have waited longer, only every second time.
- **Intervals.** At least 5 minutes between two searches for a download without peers, and 15 minutes for the others, as in libtorrent.
- **A search ends when the 8 closest nodes that are alive have answered**, because they hold the peers of the torrent. Before, it went on for up to 256 nodes. A download without peers still does that when nobody waits.
- **At most 20 packets per second** for all torrents together. 14 of the 16 lookups may be for torrents, so the routing table always has room for its own.
- A seed that starts takes its turn like the others. It no longer takes a lookup out of order.
- A torrent that stops is removed from the DHT also if only a requery had put it there.

## Numbers

From a simulated DHT with a million nodes, of which 25% do not answer. A search takes about 45 packets, 8 of them announces.

| Torrents | One round | Packets per second |
|---|---|---|
| 100 | 15 min | 5.5 |
| 5,000 | 3 h | 20 |
| 50,000 | 30 h | 20 |

Before, with 3,000 nodes: 4,096 torrents took 9 h for their only round, with 21 queries per second and 170 for each search. The new pass of the loop costs 3 µs with 50,000 torrents (ReleaseFast), and a torrent takes less than 128 bytes.

## The Choice

A node forgets an announce after 30 minutes (BEP 5; libtorrent keeps it for 45). 20 packets per second renew about 840 torrents in that time. With more, peers find each torrent on the DHT only some of the time. To keep 50,000 there all the time would take about 1,250 packets per second. libtorrent starts a search for every torrent each 15 minutes without a limit on what it sends, which is about 2,500 for 50,000. We stay below the traffic that varuna had before. The constant is `search_packets_per_second`. (Replaced on [2026-12-24](2026-12-24-dht-search-speed.md): the speed follows the number of torrents, up to a setting.)

## Remaining Issues

- Fixed on [2026-12-24](2026-12-24-dht-searches-after-restart.md): after a restart all torrents were new, so a daemon with 50,000 torrents that restarts every day never got to the last ones.
- A lookup waits 15 seconds for a node that is dead.
- The rate of the public DHT was not measured.

## Code References

- `src/dht/dht.zig` (`Search`, `nextSearch`, `longestWaiting`, `startSearches`, `driveLookups`, `lookupOf`), `src/dht/lookup.zig` (`closestAnswered`)
- `src/daemon/torrent_session.zig` (`tellDhtOfPeers`, `stopDhtSearch`)
- `tests/dht_many_torrents_test.zig`, `tests/private_torrent_dht_test.zig`, `tests/magnet_test.zig`
