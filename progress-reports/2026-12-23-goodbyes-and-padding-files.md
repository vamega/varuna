# Goodbyes to Trackers, and Padding Files

## What Changed

- **`stopped` to trackers.** A torrent that is paused, fails or is removed says `stopped` to each tracker and swarm to which it announced itself, and so does each torrent when the daemon ends (`TorrentSession.leaveTrackers`). The request belongs to the event loop, so neither the API nor the removal waits for it.
- **Order.** Announces have an `order`, which is the swarm. `RequestQueueOf` runs the requests with one `order` to one server one after the other, in the order in which they were made. A `started` after a resume, also from a new session of the same torrent, waits until `stopped` has ended.
- **No `stopped` without an announce.** An announce that still waits in the queue is cancelled, and nothing is said. One that has started may reach the tracker, so it goes on without the session (`letGo`), and `stopped` follows it.
- **Padding files (BEP 47)** are no files any more. The parser drops them and keeps `File.padding_before` and `Metainfo.padding_at_end`. `Layout.mapPiece` gives spans only for bytes that have a place on the disk. `Layout.zeroPadding` fills the rest with zeros when a piece is read. Writers skip it. A piece can have no span at all.
- **`addPieceLayers`** checks the layer of a root once, however many files have this root.
- **Simulator:** checks `still-in-swarm`, `not-in-swarm` and `left-twice`. A stop in the simulator did not wait for the trackers, because it set the drain fields by hand; now it calls `startDraining`.

## What Was Learned

- To cancel a request that has left does not undo it. The tracker may get `started` after `stopped` when both use their own connection.
- The v2 hashes of a hybrid torrent cover the file, not the zeros after it. The old code hashed the padding too, so the last piece of a file was wrong in the answers to v2 hash requests.
- Web seed ranges were placed one after the other in the buffer. That holds only while the files have no gaps.

## Remaining Issues

- Padding files that an older version wrote stay on the disk, usually in `.pad/`. A removal with files does not delete them.
- `varuna-tools create --hybrid` still makes no padding.
- A pause that waits for a dead tracker: `stopped` fails with the request before it, and is not repeated.
- The simulator does not find a wrong order of announces; `tests/magnet_test.zig` does.

## Code References

- `src/daemon/torrent_session.zig` (`leaveTrackers`, `letGoOfAnnounces`), `src/io/request_queue.zig` (`firstReady`)
- `src/torrent/metainfo.zig` (`parseMultiFileList`, `isPadding`, `addPieceLayers`), `src/torrent/layout.zig` (`zeroPadding`)
- `src/io/hasher.zig` (`hashFilePiece`), `src/io/web_seed_handler.zig`, `src/daemon/torrent_restorer.zig` (`prioritiesOf`)
- `tests/padding_files_test.zig`, `tests/magnet_test.zig`, `src/sim/daemon/scenario.zig` (`checkSwarms`)
