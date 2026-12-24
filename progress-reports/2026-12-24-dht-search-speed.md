# The DHT Search Speed Follows the Number of Torrents

## What Was Wrong

All DHT searches together sent at most 20 packets per second. That is one turn every 15 minutes for 400 torrents. A node forgets an announce after 30 minutes, so with more than about 800 torrents, peers found each of them only some of the time.

A second fault came up on the way. When a node answered with another ID than expected, as after a restart of that node, its search waited for it forever. The search never announced the torrent, and kept one of the 14 places.

## What Changed

- The speed is what one search every 15 minutes for each torrent needs, but at least 20 packets per second. A hybrid counts as two. A private torrent is not registered and does not count.
- A download that wants peers has a turn every 5 minutes and counts as three. Otherwise 300 such downloads would keep 20 others waiting for half an hour.
- `network.dht_max_packets_per_second` is the limit: 200 by default, 1 to 2000. Other values are refused at the start. A negative or huge number for any setting of `[network]` is now refused too; before, it was undefined behaviour in a release build.
- The budget counts milliseconds, and one pass of the event loop spends at most a tenth of a second's packets, and a few more. Before, up to 47 packets went out in one pass.
- Queries that wait for an answer are in a ring that is indexed by the transaction ID. It starts with 64 places and grows as needed. Finding a query, and the ones that timed out, does not walk through the others.
- Lookups that have something to do are in a list. The others are not visited. Up to three quarters of the packets per second may run as searches at once.
- A node with a new ID counts as gone, and the search goes on.

The order of the turns, the places after a restart and the answers to other nodes are as before.

## Numbers

A simulated DHT with a million nodes, of which 25% do not answer. ReleaseFast on ARM, load 2.4 to 3.6, CPU time of `tick`, which runs every 100 ms. The memory is that of the whole engine.

| Torrents | | One round | Packets per second | Average pass | Longest pass | Memory |
|---|---|---|---|---|---|---|
| 100 | before | 15 min | 5.5 | 1.6 µs | 0.2 ms | 1.5 MB |
| | after | 15 min | 5.2 | 1.0 µs | 0.1 ms | 1.4 MB |
| 1,000 | before | 36 min | 20.8 | 3.4 µs | 0.7 ms | 1.7 MB |
| | after | 15 min | 46.6 | 5.4 µs | 0.2 ms | 3.1 MB |
| 5,000 | before | 3 h | 20.8 | 3.5 µs | 0.7 ms | 2.1 MB |
| | after | 17.5 min | 200 | 24 µs | 0.6 ms | 10 MB |
| 50,000 | before | 30 h | 20.7 | 3.3 µs | 0.6 ms | 7 MB |
| | after | 2.9 h | 200 | 24 µs | 0.7 ms | 15 MB |

A search takes 42 to 47 packets. The speed is computed with 50. No pass sent more than 34 packets.

## What Was Learned

- The test "a restart goes on with the DHT searches where the last run ended" relied on 8 searches in the first pass. It now runs until 8 have begun, however fast that goes.
- 2,000 packets per second are the most that 16-bit transaction IDs allow with a timeout of 15 seconds. The ring then has 32,768 places, which take 5 MB.

## Remaining Issues

- The public DHT was not used, so the effect on real routers with a small NAT table is not known. The setting's description says what to do.
- 50,000 torrents still have a turn only every 3 hours with the default.
- The packets of the routing table and the answers to other nodes are not part of the budget, as before.

## Code References

- `src/dht/dht.zig` (`packetsPerSecond`, `addCredit`, `PendingQueries`, `driveLookups`, `beginLookup`)
- `src/config.zig` (`dht_max_packets_per_second`), `src/main.zig` (`initDht`)
- `tests/dht_many_torrents_test.zig`, `tests/restore_test.zig`, and the tests at the end of `src/dht/dht.zig`
