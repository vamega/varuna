# One silent request, a small DHT, and the DHT at exit

## One request without an answer

A tracker can answer for most torrents and say nothing about one: a wrong path, `https` on an `http` port, a UDP tracker that ignores a hash it does not know. The executors took one timeout as proof that the server was down, and failed every request that waited for it. Announces come again, but a `stopped` does not, so the tracker kept us in those swarms.

Now (`src/io/request_queue.zig`):

- A server that cannot be reached (DNS, connect, no UDP connection id) still fails its whole line at once.
- A server that can be reached but does not answer gets up to three requests: one, then two together. If none is answered, the rest fail. Any answer starts the count again.

The cost: a tracker that accepts connections and never answers is given up after 60 s instead of 30 s, and holds two slots of eight in the second half. For UDP, once a connection id is known, it is up to 240 s instead of 120 s.

Left: if three torrents or more hang in a row and no other request is answered meanwhile, the rest of the line is still lost.

## A DHT with fewer than eight nodes

Still broken in the merged code: a bootstrap ended only with eight nodes. With fewer it began again in every tick, and no torrent was ever searched or announced. Now a bootstrap ends with its lookups. If it knows any node, the searches start. It looks for more nodes when it has learned of new ones, or after a minute (`src/dht/dht.zig`, `tick`). The DHT of the simulator had ten nodes to get around this; it has three now.

Left: the addresses of the bootstrap nodes are resolved and pinged once, at the start. Without a network at that moment the DHT stays empty until a peer or another node contacts us.

## The engine after exit

`EventLoop.deinit` still receives datagrams while it says goodbye to uTP peers, and the daemon has freed the DHT engine by then. The fix was there, the test was not. It sends a DHT ping just before `deinit`, with a uTP packet on its way.

## Tests

- `tests/sim_executors_test.zig`: a request without an answer does not cost other torrents theirs (HTTP and UDP)
- `tests/dht_few_nodes_test.zig`
- `tests/event_loop_health_test.zig`: a DHT message that arrives during the exit does not reach the engine
- The simulator checks goodbyes also after strange trackers were added, which it left out before, and counts `dht_searches`.

Seed 1462 failed with `downloaded-too-much`. The daemon was right: near the end it asked a second peer for six blocks, each once, and the check allowed four for a torrent with pieces of 16 KiB. It allows eight blocks at least now.
