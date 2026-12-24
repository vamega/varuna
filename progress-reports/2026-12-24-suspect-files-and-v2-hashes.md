# Suspect Files, and the Hashes of v2 Pieces

Two faults that the whole-daemon simulator found.

## A check trusted pages that never reached the disk (seed 438)

When the kernel cannot write a page, it reports that once and then takes the page
for written. The right bytes stay in memory until the kernel needs the space. A
torrent knew this about its own files, but the knowledge went away with it. The
next torrent with these files checked the pages in memory, and said they are good.

`src/daemon/suspect_files.zig` keeps a list of places: info-hash, save path plus
top folder, and boot ID. It is in the resume DB (table `suspect_files`, schema 4).

**An entry is made**
- when a torrent stops with an error of a write or a sync, and
- when a torrent is removed without its files while data waits for a sync. In seed
  438 nobody had seen the error yet at this moment.

**An entry is used** when any torrent with files at, below or above the place starts,
or is rechecked by the user. It syncs its files and drops their pages first
(`bypass_page_cache`). All others read from memory as before.

**An entry goes away**
- when the same torrent started there, because it has synced and dropped all of its
  files. Another torrent has only seen its own, so it does not end the entry.
- when the daemon deletes the files.
- at a reboot. The pages do not survive that, so an entry with another boot ID is
  deleted at the start. The list has at most one entry per torrent and place since
  the last boot.

A move by the daemon takes the entry along.

**Limits.** An entry is lost if the resume DB is on the same broken disk and the
daemon ends before it can write; until then the list in memory works. Files that
somebody else moves, and a second path through a symbolic link, are not recognised.
macOS has no boot ID here, and cannot drop pages either.

## A restart lost all pieces of a v2 file (seed 981)

The torrent came without piece hashes. varuna got them from peers but did not save
them. Pieces that were written and not synced are checked at the next start. For v2
this checked everything, not only those pieces. Without hashes an unfinished file
cannot be checked, so all its pieces were dropped, also those that were synced. The
promise "a piece that the API reported before a clean stop is kept" was right, and
the daemon broke it. The check in the simulator is unchanged.

- The proven hashes now go into the stored .torrent file (`piece layers`, which are not
  part of the info-hash): when all are known, and at a pause or exit what is known
  (`MissingHashes.addToTorrent`). A restart asks no peer again, a user can recheck an
  unfinished v2 torrent, and an exported .torrent file is complete.
- Only the pieces in doubt are read, as for v1 (`src/io/recheck.zig`, `nextStep`).
- If hashes are still missing, only the pieces in doubt are dropped.

**Limit.** A file with more than 512 pieces gets its hashes in several parts. If the
daemon stops when some are there, pieces in doubt of that file are fetched again. A
recheck by the user then finds nothing in the unfinished file, as before.

## Also

The simulator counted the descriptor of a hostile peer that had just dialed as lost
(seed 70 on this branch). It now allows for exactly those peers.
