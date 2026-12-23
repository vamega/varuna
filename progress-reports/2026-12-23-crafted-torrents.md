# Crafted torrents, full disks and fuzz tests

## Crashes from metainfo

Three crafted torrents crashed the daemon. Each has a regression test and,
except for the recursion, a mutant in `tests/mutants.zon`.

- Deep nesting: the search for the info dictionary recursed without a limit
  (`src/torrent/info_hash.zig`).
- A string length near 2^64: the bounds check itself overflowed (same file).
- File lengths whose sum wraps: `layout.build` panicked. The parser now rejects a
  total above 2^63-1 (`src/torrent/metainfo.zig:231`).

Who can reach them:

- An upload through the API: yes, tried on a real daemon. It needs a log-in.
- Metadata of a magnet link: yes, now that magnets start (see
  `2026-12-23-magnet-links.md`). While they did not, a temporary edit that started
  them showed that all three crashed the unfixed daemon and none the fixed one. The
  attacker is whoever made the link, because the metadata must match its hash.
- A DHT packet: no. KRPC has its own parser.

## A crash without a log-in

A multipart field whose headers are followed at once by the boundary, or by the end
of the body, made the parser compute an end before the start
(`src/rpc/multipart.zig`). At that time
`Params.parse` ran before the log-in check in `src/rpc/handlers.zig`, so one request of about 60 bytes to any path stopped a real
Debug and ReleaseSafe daemon without a cookie. Now the check comes first, and only the log-in request reaches the parsers
without a session. The truncation test for this parser
was there for just this kind of bug, but cut its input in half and never reached
the body. Repairing the test found the bug.

## KRPC

The parser ignores data after a message, as libtorrent does
(`dht_tracker.cpp:548`), and a test now records that. It is laxer than libtorrent
in two ways: it does not check the digits of integers in unknown keys, and it
accepts a missing final `e`. Neither does harm, so both stay.

## Disk space

`fallocate` takes all that is free before it reports a full disk. `PieceStore.init`
now compares first what the files need with what is free
(`src/storage/disk_space.zig`). Blocks that a file has already count as present.
When an allocation still fails, the files that this start created are deleted.

Not covered: a file that was there before and was partly extended is not shrunk,
and created directories stay.

The kernel also refuses to allocate 0 bytes, so a torrent with an empty file never
started. Such files are now skipped.

## Fuzz tests

`Smith.slice` reads a 4-byte length before the data, so the corpora of all our
`std.testing.fuzz` tests arrived cut or empty. `src/fuzz_corpus.zig` adds the length.
Four tests stay (PEX, announce, scrape, request parameters). Each catches a planted
bug with only the fuzz tests running; the bugs are in `tests/mutants.zon`. Four went
(bencode, extension handshake, uTP header, multipart), because other tests cover
their entries and also check the result.

## Learned

- A mutant that survives can mean that the code is not needed: the checked addition
  of the file lengths could never fail.
- Run a crafted torrent only on a small tmpfs.
