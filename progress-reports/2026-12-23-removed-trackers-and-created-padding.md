# Goodbyes to Removed Trackers, and Padding in Our Own Torrents

## What Changed

- **A tracker that the user removes or edits gets `stopped`**, once for each swarm that it has the torrent in. Nothing goes to a tracker that never got an announce, or to one that stays under the same URL. The announce that is on its way to it is let go, as on a pause; those of the other trackers go on.
- **Adding or editing a tracker announces only to the new one**, with `started`. Before, it announced to all trackers of the torrent, and the new one did not get `started`. If the torrent was not known anywhere, the announce is a normal round.
- **Rounds.** An announce to all trackers is a round. Only its answers decide when the next one is. The announce to a new tracker is outside, so its answer or failure moves nothing for the others.
- **`varuna-tools create --hybrid` writes padding files** (BEP 47, BEP 52) after each file that does not end with its piece, also after the last one. A torrent with one file has none. `--pad-files` does the same for v1.
- **Order of the files.** They are sorted by one path component after the other. The old order compared whole paths, so `a-b/x` came before `a/y`, and the keys of the file tree were not sorted, which bencode does not allow.
- **Files with the same content** gave the same key twice in `piece layers`. Now it is there once.

## What Was Learned

- qBittorrent 5.1.4 answers the upload of an old hybrid torrent with several files as if it were good, but it never appears in its list. The new one has the same info dictionary as the one that qBittorrent makes from the same files, byte for byte, so both hashes are equal.
- libtorrent up to 2.0.7 made hybrids without padding after the last file. Newer versions make it, as BEP 52 wants, and read both.
- qBittorrent with libtorrent 2 makes no v1 torrent with padding, so for `--pad-files` the check is that it accepts and seeds ours.

## Remaining Issues

- Hybrid torrents of several files that older versions made stay invalid. They must be made again.
- Two URLs of one tracker, for example with HTTP and UDP: removing one tells the tracker `stopped`, and it forgets the torrent until the next announce over the other.
- The simulator does not add, remove or edit trackers that work.

## Code References

- `src/daemon/torrent_session.zig` (`leaveTracker`, `sendGoodbyes`, `submitAnnounces`, `announceToNewTrackers`), `src/daemon/session_manager.zig` (`editTracker`)
- `src/torrent/create.zig` (`FileEntry`, `createDirectory`, `emitPieceLayers`)
- `tests/magnet_test.zig` (`TwoTrackers`), `src/automation/qbittorrent.zig` (`leech-our-hybrid`, `leech-our-padded-v1`)
