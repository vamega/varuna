# File ownership during deletion and moves

Deleting a torrent with its files now leaves entries claimed by another
torrent, including a stopped torrent. Varuna logs the number of files kept
and deletes the exclusive ones. For bulk deletion, each successful
detachment withdraws its claims. The last owner can delete a shared entry
when all its owners were selected.

File ownership uses path names rather than file inodes. If different parent
paths could name the same entry, a bounded `statx` scan over the daemon I/O
backend compares the parent directory's device and inode along with the
filename. Two hard links with distinct names remain independent. A removal
with possible aliases is queued until the scan completes. A second removal
may report busy while that check runs. A scan error leaves the torrent and
its files in place. An ordinary unambiguous removal keeps its existing
bookkeeping path.

The resume database stores the selected relative names with the removal.
Even if another owner is removed with keep-files before a crash, replay
cannot add back entries excluded by the original selection. Replay also
checks for aliases of restored torrents and saves a narrower selection
before unlinking. Suspect page markers survive partial deletions. The
original behavior for very old deletion rows still starts from their
manifest and checks it against restored ownership.

Moves refuse another torrent's claim at source or destination. The check
includes completion destinations and the two roots of an interrupted move.
For an alias resolved after an asynchronous move was accepted, the job
reports the conflict before relocating the first file. Destination collisions
from unrelated files and late creators also need the no-replace checks in
the move worker.

Coverage includes live deletes, partial overlap across a kill, hard links,
symlinked parent aliases during deletion and replay, and move conflicts.
The checks use a snapshot of directory identities. An external process
repointing paths during an operation and a symlink on a file itself remain
separate cases from aliases of its parent. The native API catalog covers
possible previews and explicit actions for the affected torrents.

A loopback WebAPI trial seeded three torrents. Two shared the same path
and the third used a separate hard link. Removing the first with data
logged one retained file. Removing the third unlinked only its own name.
The surviving torrent kept seeding. A move to a directory with an unrelated
file returned an acknowledgment, then `error_msg` named the conflicting
path. Both files still matched their original contents.

- Claims and asynchronous directory lookups in `src/daemon/file_owners.zig:13`.
- Removal and move checks in `src/daemon/session_manager.zig:1327` and
  `src/daemon/session_manager.zig:2995`.
- Durable selection and replay in `src/storage/torrent_store.zig:226` and
  `src/daemon/torrent_restorer.zig:262`.
- Full daemon regressions in `tests/restore_test.zig:2624`. The store suite
  passed with alias-aware removal, recovery, and move checks.
