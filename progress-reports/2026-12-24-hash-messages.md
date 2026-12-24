# The Hash Messages of BEP 52

## What Was Wrong

- Messages 21 to 23 named a file by a 4-byte index. BEP 52 has the 32-byte pieces root. No other client understood us, and we rejected each of their requests.
- Base layer 0 meant the hashes of the pieces. In BEP 52 it means those of the 16 KiB blocks.
- The proof had the uncles that BEP 52 leaves out.
- varuna never asked for hashes. A v2 torrent without its piece layers took its pieces and dropped them, for ever.
- A build of a tree read the files and the layout of a torrent that could be gone by then.

## What Changed

- `src/net/hash_exchange.zig`: the format, and the rules for a request. An answer is read in place, so its length field cannot make us allocate.
- `src/io/hash_messages.zig`: both directions (moved out of `protocol.zig`).
- `src/torrent/missing_hashes.zig` replaces `leaf_hashes.zig`: which hashes are missing, who was asked, and what is proven.

**Answering.** The hashes of the pieces come from the torrent, from peers, or from the disk if the file is complete. Those below come from the disk, on the hasher thread, and only if they lead to the hash of the piece. A request that we cannot serve gets a reject with the same 48 bytes.

**Asking.** 512 hashes at a time with the whole proof, two requests per peer, only peers with a piece in that range. A reject or 20 s of silence moves the range to another peer, and this one is left alone for 60 s. A wrong proof ends the connection. No piece is claimed before its hash is known (`PieceTracker.checkable`).

## Rules, and Where They Come From

| Rule | BEP 52 | libtorrent | varuna |
|---|---|---|---|
| Length | 2 or more, power of two, should not exceed 512 | up to 8192 | 2 to 8192; below the pieces 512, or one piece |
| Index | multiple of the length | not checked | multiple of the length |
| Proof layers | the first log2(length) - 1 are left out, but counted | same | same |
| Wrong size of a message | - | disconnects | disconnects |
| Peer that does not read | - | - | removed at 1,024 messages or 16 MiB unsent |

## Proof

- `src/io/hash_messages.zig` has whole messages from a Python program that knows only the BEP. The tests failed before the change.
- `zig build test-qbittorrent`, new cells: `seed-v2-magnet`, `seed-hybrid-magnet`, `leech-v2-hashes-from-peer`, `leech-v2-hashes-restart`. With the daemon from before, `seed-v2-magnet` and `leech-v2-hashes-from-peer` stall at 0%.
- The simulator gives half of the v2 torrents without hashes. Its seeds answer, reject, lie, or say nothing. It has its own code for the trees.
- 12 new entries in `tests/mutants.zon`, all caught.

## Remaining Issues

- The hashes from peers are not saved. After a restart varuna asks again. A recheck of an unfinished file finds nothing then, and in a running daemon neither: it needs the whole file (`recheck.zig`). libtorrent saves its trees.
- A magnet link with only a v2 hash is still refused. The hashes were one thing it lacked; the metadata has to be checked with SHA-256 too.
- A hybrid torrent is checked by its v1 hashes only. One from a magnet link can give v2 hashes only for files that are complete.
- A v2 torrent whose piece length is not a power of two, or is below 16 KiB, is accepted. BEP 52 forbids it. It gets no hash messages.

## Also found

Simulator seed 663 failed with "9 descriptors are open". The daemon was right: it kept six connections to two trackers, three per host, as it may. The check had one limit of 8 for everything. It now counts connections to trackers apart (at most three per tracker) and allows three other descriptors, so it is stricter for all the rest.
