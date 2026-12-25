# Refuse to overwrite files when moving a torrent

Moves examine every manifest destination before moving the first file,
including paths for files that were skipped or are missing at the source.
A collision stops the job and names the conflicting path in the move result
and torrent error. The qBittorrent-compatible `setLocation` response still
acknowledges that the job was accepted. The torrent's status reports the
eventual failure. The native move endpoint also exposes the job directly.

Another process can create a destination after the check. Both publication
paths use an atomic no-replace rename. Within one filesystem this moves the
file's name without copying its contents. Across filesystems Varuna copies
into a staging file opened exclusively, syncs the file, publishes it without
replacing the destination and syncs the destination directory before
unlinking the source. An existing staging name is left alone and the job
tries another. The manager waits for outstanding writes and allocations
from the detached torrent before running the move.

A move is incremental. Files published before a late conflict may be at the
destination. If a cross-filesystem move fails after publishing a copy and
before unlinking its source, both remain. Moving back can keep the original.
To retry forward, move the duplicate aside. Recovery keeps a regular file
of the expected size that appears at the intended destination when its
source is absent. The recorded move destination cannot prove a file's
identity if another process replaced it while Varuna was stopped. Exact
verification would require a durable per-file record or checking content
before reusing a file. Abrupt termination may leave a staging file behind.

- `src/storage/move_job.zig:569,964,1028` checks destinations, handles atomic
  rename and stages and publishes cross-filesystem copies.
- `src/daemon/session_manager.zig:2970` waits for the move intent and
  outstanding writes. `noteMoveCollision` reports failures in torrent state.
- `src/io/io_interface.zig:272` and `src/runtime/posix_compat.zig:435` define
  the no-replace operation and map it to the backend. Unsupported
  filesystems fail the job.
- The move simulator tests existing destinations, an exact collision after
  preflight on both publication paths and a colliding staging name.
  `tests/restore_test.zig:2383` checks errors with every source untouched and
  finishing or undoing a move that had already relocated a file.

`zig build test-move-job test-torrent-store` passed, including all 32
focused move tests. An isolated build with the preflight, no-replace and
exclusive-create checks disabled triggered all three new collision
regressions.
