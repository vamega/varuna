# Magnet links, and tracker requests that can be cancelled

## What changed and why

- **A tracker request has a handle.** `submit` of the HTTP and the UDP executor returns it, and `cancel(handle)` ends the request (`src/io/http_executor.zig:524`, `src/tracker/udp_executor.zig:310`). After `cancel` returns, the callback never runs and the target buffer is never written. `cancel` does not wait: the slot stays reserved until the kernel has given back the operation. A handle is never used twice, so a late `cancel` does nothing. Call it on the event-loop thread; a callback may call it too.
- **Removal does not wait.** Before, `TorrentSession.stop` waited on the event-loop thread for a request that only this thread could finish. Now the session cancels its requests (`src/daemon/torrent_session.zig:2047`). The daemon also frees sessions and executors at exit, and does not leak them.
- **Magnet links start.** `advanceMagnet` (`src/daemon/torrent_session.zig:2357`) runs in each pass of the main loop. It announces when that is due and hands peers to the fetch. The metadata then makes the magnet an ordinary torrent, which goes through the usual check (`useMetadata`, line 2445).
- **Each metadata peer has its own copy** (`src/io/metadata_handler.zig`). With the shared buffer, one wrong piece from one peer spoiled the result for all.
- **Each peer has its own retry time**: 5 seconds, doubled up to 15 minutes. A new peer is asked at once.
- **An announce that fails is repeated** after 30 seconds, doubled up to the interval, with the same event (`announceFailed`, line 2213). Before, a torrent waited a whole interval. This is for all torrents.
- **One pass of the main loop is a module** (`src/daemon/main_loop.zig`), so that tests can run it.

## What was learned

- qBittorrent keeps the name of the link (`dn`) after it has the metadata. varuna now does the same. A link without a name gets the name in the metadata.
- libtorrent bans its own IP address after it connected to itself, and a tracker returns that address. When all programs of a test use 127.0.0.1, qBittorrent then refuses all of them, and the reason is nowhere in its log. `zig build test-magnets` gives qBittorrent 127.0.0.2.
- qBittorrent closes the connection of a login request with `Accept-Encoding: identity`.
- A global retry time for all peers is wrong: a magnet that waits for its first seeder would ask this seeder once, and then wait for up to 15 minutes.

## Tests

- `tests/magnet_test.zig`: the real main loop, session manager and event loop, with a tracker and peers on loopback. Removal, pause and resume in each phase, lying and silent peers, private torrents, no tracker, duplicates, names, and crafted metadata (deep lists, a huge string length, file lengths that overflow). A removal with an announce or a scrape that never gets an answer.
- `tests/executor_lifetime_test.zig`: cancel in each phase of a request. `tests/sim_executors_test.zig` cancels at random times on the hostile SimIO.
- `zig build test-magnets`: varuna to varuna, qBittorrent to varuna, varuna to qBittorrent. It compares the files.
- `tests/mutants.zon` has three more bugs.

## Remaining

See Known Issues in `STATUS.md`: no `have` after a recheck of a running torrent, slow uTP with qBittorrent, and the kinds of links that varuna does not read. Also:

- Web-seed requests of a removed torrent are not cancelled.
- After the metadata arrives, a torrent can be over the queue limit for about 5 seconds.
- A restart loses a magnet link, like every other torrent. To restore one, store the link (hash, name, trackers), the save path, the usual options, and `keep_name`; and the metadata when it arrives.
