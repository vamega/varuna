# Installs With Many Torrents

varuna works with 50,000 torrents, and its resume database stays small.

## What Changed

- **Torrent list**: replies about all torrents are made in parts, so a reply can be larger than one buffer and does not hold up the event loop.
- **Many torrents in one request** (`src/rpc/torrent_add.zig`, `AddWalk`): 16 torrents or 64 KiB per pass. One large torrent file is still parsed in one go.
- **Passes of the event loop** (`src/io/event_loop.zig`, `processPeerCandidates`, `setWebSeeds`): a pass looked at each torrent three times: for a peer to connect to, for a web seed, and for its speed. Now it looks at torrents that have such work, and at all of them once a second.
- **Resume database, version 2** (`src/storage/piece_sets.zig`): one bit per finished piece instead of one row. The upgrade is one transaction, then a `VACUUM`. An older varuna refuses the new file.
- **Queueing turned off**: waiting torrents start.
- **`completed` announce**: it is kept until a tracker has confirmed it, also behind another announce.
- **Changes right after a start** (`src/rpc/handlers.zig`, `Response.again`): a change of a torrent that is still restored was answered with 200 and forgotten. The request now waits for the torrent.
- **Settings cleared right after an add** (`src/daemon/torrent_session.zig`, `changed_settings`): the start of the torrent no longer brings the old value back.

## Measured

`zig build perf-large-install`, ReleaseFast on ARM. A second client asks for something all the time, and a pause is the longest time that it waited.

| | 20,000 before | 20,000 now | 50,000 now |
| --- | --- | --- | --- |
| Add all | 102 s | 34 s | 85 s |
| `torrents/info` | fails with 500 | 33.5 MiB in 0.2 s | 84 MiB in 0.6 s |
| Longest pause during it | 73 ms | 2.6 ms | 5.1 ms |
| CPU, 35 s without other requests | 99 % | 3 % | 5 % |
| Memory | 330 MiB | 313 MiB | 749 MiB |

- 2,000 torrents in one request: longest pause 111 ms before, 23 ms now. For stopped torrents it is 56 ms and 3 ms, so what is left comes from starting torrents. The request itself takes 0.7 s, before 0.1 s.
- Four torrents of 150,000 pieces: longest pause 41 ms before, 29 ms now.
- Database of 5,000 torrents with 1,500 pieces each: 671 MiB before, 149 MiB now, nearly all of it torrent files. A start reads the finished pieces in 34 ms, before 1.3 s.
- Upgrade of 7.5 million finished pieces: 14 s at the first start, and the file goes from 525 MiB to 1.3 MiB (without torrent files).

## Open

- Files that are skipped still take disk space when they are created with `fallocate`.
- The DHT searches for at most 4096 hashes (`src/dht/dht.zig`, `max_registered_searches`). Torrents above that get no peers from it.
