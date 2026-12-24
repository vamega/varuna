# Old padding files

## What was wrong

Versions before 2026-12-23 wrote the padding files (BEP 47) of a torrent to the
disk, usually in `.pad/`. The manifest does not have them any more, so a removal
with files left them, and with them the folder of the torrent.

## What changed

A removal with files now also looks at the padding files, after the real files
are gone. It deletes one only if all of this is true:

1. The metainfo of the torrent names it as padding, with a valid path, and with a
   length that is not zero and not more than a piece.
2. It is a regular file. A symlink is not followed.
3. It has exactly that length, and all its bytes are zero. The job reads it.
4. No other torrent has a real file at that path, now or where it moves to. The
   job asks this just before it deletes. While the restorer runs, it waits.

If a torrent of the resume DB could not be restored, or has not loaded its files,
nobody knows rule 4, and all padding files stay.

The same holds for a removal that a kill stopped and the next start finishes.
A start deletes nothing else. All of the work is on the ring.

## What stays

- Files of another size or with data.
- Padding files at the old place after a move, and those of a torrent that was
  removed without files.
- After a kill: all padding files, if other torrents have all the real files.
- Another torrent may name the same path as padding too. That does not protect
  the file, because varuna does not read it.

Paths are compared as text. If another torrent reaches the same folder through a
symlink, rule 4 does not see it. Then a file of that torrent could be lost, but
only one that is all zero and has the listed length. A recheck gets it back.
Likewise, a user who writes to the file between the read and the delete loses that.

## Code

- `src/storage/manifest.zig`: `paddingFiles`
- `src/storage/delete_job.zig`: `Padding`, `Owner`, the stages `stat_padding` to `unlink_padding`
- `src/daemon/session_manager.zig`: `spareSharedPadding`, `keepSharedPadding`
- `src/daemon/torrent_restorer.zig`: `makeDeleteJob`
- `tests/restore_test.zig`: the tests with `Padded`
- `tests/mutants.zon`: `old-padding-*` and `padding-*`
