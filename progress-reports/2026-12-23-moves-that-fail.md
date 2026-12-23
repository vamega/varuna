# Moves that fail halfway

## What was wrong

A move that failed after its first rename left the torrent with the old folder, while some files were in the new one. The daemon forgot the new folder, so a resume ended with `FileNotFound`. A recheck created empty files at the old place and downloaded the data again. `sim-daemon -- --seed 872` on af518fb shows it: the rename worked, the sync of the target folder did not.

Tests that fail every operation in turn found more:

- **A cross-disk move could not be continued.** `rename` reports `EXDEV` before it looks for the file, so a file that had moved already stopped the job with `FileNotFound`. A daemon killed halfway could not finish such a move either.
- **The source was deleted before the new folder was synced.** A power cut could lose both names of a file.
- **A failed deletion of the source deleted the copy**, although nobody knows after an I/O error whether the source is still there.
- **The owner and mode of a folder** could fail a move after all files had moved, and for good.

## Design

The resume DB already keeps the target from before the first rename until the end, and the next start repeats the move. This is now the rule for every failure:

- If a file may be at the new place (`MoveJob.split`), the target stays saved, and the torrent stops with an error that says how to go on. A resume, a forced start, a restart of the daemon or the same move again does the rest. If nothing moved, the target is forgotten and the torrent goes on, as before.
- `setLocation` to the old folder undoes the move. A third folder is refused with 409 until the files are together, because the DB knows two places.
- A recheck finishes the move first. If files are in neither place, it starts over at the old one, as before.

It works from any point because of one rule: **a file at the old place is whole, and it counts. The one at the new place counts only if there is none at the old place.** So a copy gets a temporary name first (`.varuna-move-<hash>`), and the source goes only when copy, name and new folders are synced. When a move is undone, a file that is still at the old place is never overwritten.

Moving the files back at once after a failure was the other choice. It needs the disk that just failed, and it can fail in the same ways.

## Also

What a web seed does not send is given back to the download limit (`web_seed_handler.zig`). What did arrive of a broken answer still counts.

## Tests

- `src/storage/move_job.zig`: one operation fails, or all from there on, or it works but reports an error; for each operation of a rename and of a copy, then the same in the second try, which repeats or undoes the move. The same for a cancel at each step. After every job each file must be whole in the place that counts.
- `tests/restore_test.zig`: seven ways to repair a real move that stopped, after an error and after a cancel.
- `tests/received_once_test.zig`: a web seed that refuses, and one that closes the connection halfway.
- The daemon simulator accepts no missing file after a failed move any more.
- `tests/mutants.zon` has nine more bugs.

## Left

- Removing a torrent with its files after a failed move deletes only those in the old folder.
- A power cut between two jobs is not simulated: `SimIO` keeps names without a sync. The order of the operations is tested instead.
