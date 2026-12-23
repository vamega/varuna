# Silent trackers, `have` messages, web seeds of removed torrents, uTP

## What changed and why

- **A silent tracker holds up nobody else.** All UDP requests waited in one list for 32 slots, and one request to a dead tracker takes two minutes. So 5,000 torrents on a dead tracker kept all others waiting for hours. Now each server has its own line, and the servers take turns (`src/io/request_queue.zig`). A server that has not answered yet gets one request at a time, then up to 8 (UDP) or 3 (HTTP). When a request ends without a sign of life from its server, all that wait for this server fail with it. HTTP already had a limit per host, but its waiting requests each ran into their own timeout.
- **Peers learn new pieces.** varuna never sent `have`, except in super-seeding. A peer knew only the bitfield from the start of the connection. `src/io/have.zig` now collects the new pieces of a torrent and tells the peers once per pass of the event loop. After a recheck that finds pieces missing, the peers are disconnected, and we connect again to those that we had connected to: BitTorrent has no message to take a piece back. libtorrent does the same.
- **Removing a torrent ends its web seed requests** (`web_seed_handler.cancelTorrent`). Before, they went on up to the largest request and held a slot. They could not write into freed memory: the event loop kept the buffer until the last answer. The web seed manager of a removed torrent leaked, and a range that could not be submitted left its slot busy for good.
- **uTP.** The extension handshake over uTP had no `metadata_size`, so qBittorrent could not load a magnet link from varuna over uTP. It had to wait until one of its connections was TCP. Also, a peer stayed when the other side had ended its uTP connection. The next connection in the same slot was taken for that peer, and was reset. And connections that we open over uTP sent no bitfield.

## What was learned

- The tests in `src/io/utp_handler.zig`, `src/io/http_chunked.zig` and `src/net/address.zig` never ran, because the `test` block of their `root.zig` did not name them. A new file with tests must be named there.
- libtorrent asks the DHT for a magnet link until the metadata says that the torrent is private (`torrent::should_announce_dht`), and qBittorrent then clears the peer list. varuna does the same.
- At the end of a download, varuna often fetches the last piece twice from the same peer, because a piece counts as open while it is hashed and written. Fixed later, see `2026-12-23-arrived-pieces.md`.

## Tests

- `tests/sim_executors_test.zig`: 1,000 requests to a silent tracker and 20 to a good one, in virtual time.
- `tests/skipped_files_test.zig`: `have` after a download and after a recheck, and a recheck that misses pieces.
- `tests/executor_lifetime_test.zig`: a torrent with a running web seed request is removed, or the program ends.
- `src/io/utp_handler.zig`: one uTP peer after the other. `zig build test-magnets` runs with uTP, and the client starts before the seeder.
- `tests/mutants.zon` has six more bugs.
