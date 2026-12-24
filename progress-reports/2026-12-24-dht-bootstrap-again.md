# The DHT Without a Network at the Start

## What changed

- The names of the bootstrap nodes were resolved once, with blocking DNS, before the event loop started. Without a network the DHT stayed empty until a restart, and the start waited for DNS timeouts.
- Now the event loop asks (`src/io/dht_handler.zig`, `askBootstrapNodes`). `DhtEngine.needsBootstrapNodes` says when: at the start, and when nobody has answered for 20 minutes. The next attempts come after 1, 2, 4, 8 and then every 15 minutes. Any answer ends this.
- Why 20 minutes: each bucket is refreshed every 15 minutes, so a daemon with living nodes hears one more often than that.
- The names go through the DNS resolver of the UDP tracker executor, as a job of the new kind `resolve`. The daemon has no resolver or thread that it did not have before, but the executor now exists from the start if the DHT is on, also without a torrent.
- With 8 or more nodes from the last run, those get a minute to answer first.
- Dead nodes come last in `RoutingTable.findClosest`, and do not count as known for a bootstrap. Before, a table full of dead nodes hid the one that answered, so lookups never reached it. When all are dead they are still tried, because the network may be back.
- An IPv6 route that was missing once turned off IPv6 for DHT and uTP until a restart. Each new attempt gives it another chance.

## Tests

- `tests/dht_bootstrap_test.zig`: event loop, executor and engine with simulated time. DNS fails, then the packets are lost, then the nodes answer. All nodes disappear for 8 hours and others come. The DHT is off. Saved nodes are dead. The clock is set back. The name `router.test` comes from the cache of the resolver, so nobody is asked.
- The simulator: in some runs the DHT is silent for the first 1 to 200 s. `dht_late_searches` counts searches after that, and the short run requires it.
- Seed 407 failed with `honest-peer-banned`. That was the simulator: what reached a silent host was held back piece by piece, so later bytes of a TCP connection could pass earlier ones, and a PEX message landed inside a block. Each socket now holds its bytes in order (`src/sim/daemon/world.zig`, `arrive`). The simulator now fails if bytes arrive out of order (`simulator-mixed-bytes`); without the fix, seed 13 of the short list does.

## Left

- Each name gives one address, IPv4 where both exist. The old code pinged the IPv6 address too. A daemon with both now learns of IPv6 nodes only from others.
- An exit can wait for a DNS query that is running, as with tracker names.
- While all nodes of a bucket are dead, the engine refreshes it every 5 s. That is old. It helps to find out soon that the network is back, but it is more traffic than needed.
