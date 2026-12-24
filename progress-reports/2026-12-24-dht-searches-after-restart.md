# A Restart Goes on With the DHT Searches

## What Was Wrong

After a restart all torrents were new for the DHT, and had their turn in the order of loading. A round takes 30 hours for 50,000 torrents, so with a restart every day the last ones never had a turn. In a test with 60 torrents and 8 short runs, the same 11 were searched each time.

## What Changed

- The resume DB has a column `torrents.dht_searched_on` (schema version 3): when the torrent was last searched, in wall-clock seconds. For a hybrid it is the earlier time of its two swarms.
- The searches of 10 minutes are written together, by the thread that writes everything else about torrents, and also at the exit. A crash loses up to 10 minutes. Those torrents then have their next turn too early, but nobody is passed over.
- A torrent that comes back keeps its place among the others. One that was never searched is before all others, and so is one whose time is in the future.
- A torrent that is new in this run, or that the user stops and starts, still goes first, at every second turn. So does a magnet link.
- The queues are ordered by time now (`std.Treap`), because torrents come back in the order of the queue. This replaces a walk through the list. A torrent still takes less than 128 bytes.
- A download that loses its last peer keeps the time that it waited, which then counts three times. Before, it could go to the front as if it were new. After a restart this would have moved every download there.

## Numbers

Measured again, because the earlier table was older than the last change to the engine. A simulated DHT with a million nodes, of which 25% do not answer.

| Torrents | One round | Packets per second | Pass of the loop |
|---|---|---|---|
| 100 | 15 min | 5.3 | 0.3 µs |
| 5,000 | 3 h | 20.8 | 0.7 µs |
| 50,000 | 30 h | 20.7 | 1.5 µs |

A search takes 45 packets, 8 of them announces. What is above 20 packets per second is for the routing table.

## Remaining Issues

- An older varuna refuses a resume DB that this one has opened.
- With more than about 800 torrents, the DHT still forgets a torrent before its next turn. See [the earlier report](2026-12-23-dht-searches-all-torrents.md).

## Code References

- `src/dht/dht.zig` (`continuePeers`, `searchedOn`, `Search.Turn`), `src/daemon/torrent_session.zig` (`noteDhtSearch`, `continues_last_run`), `src/daemon/session_manager.zig` (`saveDhtSearches`), `src/storage/schema.zig`
- `tests/restore_test.zig` ("a restart goes on with the DHT searches where the last run ended"), and the tests at the end of `src/dht/dht.zig`
