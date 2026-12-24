# Add a Torrent Right After Its Deletion

## The Problem

After `torrents/delete` with `deleteFiles=true` gave 200, `torrents/add` for the same torrent gave 409 `TorrentBusy` until all files were gone. A magnet link got 200 with `Fails.`, and a torrent from a URL was dropped with only a line in the log. A client such as Sonarr or qui sees no torrent in the list and has no reason to try again.

The refusal was on purpose. The files are deleted in the background, after the resume DB has the removal, and the new torrent would have lost files to that.

## What qBittorrent Does

It takes the add at once and does not wait. A loop with a local web seed deleted a finished torrent with its files, added it again in the next request, let it finish, and compared every file:

| Program | Files | Cycles | Result |
|---|---|---|---|
| qBittorrent 5.1.4 | 200 | 20 | 200 `Ok.`, all files right |
| qBittorrent 5.1.4 | 4,000 | 8 | 200 `Ok.`, all files right |
| varuna before | 200 | 20 | 409 each time, no torrent |
| varuna now | 200 | 100 | 200 `Ok.`, all files right |

## What Changed

- The add always works. A torrent that starts asks `areOldFilesInWay` (`src/daemon/session_manager.zig`) before its first use of the disk. If a deletion runs in its folder, it stays in the state "checking", and `advance` asks again on each pass (`submitStart` in `src/daemon/torrent_session.zig`). This is the one place where files are opened, so it also covers magnet links, resumes and rechecks.
- It compares folders and not hashes. A cross-seed with the same files has the same problem, and empty folders are deleted too.
- After a start, deletions of the last run are not known in detail until all torrents are restored. Until then a new torrent waits if there is any such deletion. Restored torrents do not, because the restorer spares their files.
- A stop, a removal and a second add work while a torrent waits.
- `deletion_done` in the resume DB names the folder as well. The same torrent can now have two deletions at once, and the end of one must not make the DB forget the other.
- The simulator does not accept a refused add any more.

## Remaining Issues

- If the daemon dies while old files are being deleted and the same torrent was added again, the rest of the old files stay. The DB forgets the deletion when the torrent is added, because its files are wanted from then on. Nothing is lost.
- If the resume DB cannot be written for a reason other than a full disk, the deletion waits, and so does the new torrent.
- `setLocation` into a folder that is being deleted does not wait.
- Found on the way: a web seed never delivers a torrent with many small files. A request covers up to 16 MB, but at most 16 files (`max_ranges` in `src/io/web_seed_handler.zig`). With more files the request fails, and the next one is the same. The loop used `web_seed_max_request_bytes = 262144`.
