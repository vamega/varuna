# Small Gaps after the Bind Settings

## The restore test that failed once

"a file that is skipped takes its space when it is wanted, and moves without its
holes" failed in `Daemon.settle`, right after it started the move, with
`DaemonNeverIdle`. It was not the loop that waits for `.allocated`, and not the file
system that reports holes.

It is the test. `settle` gave the daemon 5,000 passes of about 1 ms. This is the only
test in the file on a real disk, and a move syncs each file and folder. With 20
programs that write and sync 100 MB files next to it on ext4, one `settle` took
18,074 passes and 19.9 s, and then the test passed; with 12 of them 4,223 passes.
Without load it is less than 500. xfs needed at most 1,518. Now `settle` and the loop
wait up to 120 s by the clock (`tests/restore_test.zig`).

## A torrent added by its URL while the VPN is down

It was lost: the API said yes, and the log had one warning. Now the URL waits until the
bind settings work, for at most a day (`tickTorrentUrlFetches` in
`src/daemon/session_manager.zig`). A fetch that was on its way when the VPN went down
waits too. Meanwhile it is not in the list of torrents, and the log says that it
waits. A restart of the daemon forgets it.

## Bans of peers that sent bad data

qBittorrent does keep them over a restart. libtorrent puts `banned_peers` into the
resume data of each torrent (`torrent.cpp:7198`, `write_resume_data.cpp:264`), reads
them back (`torrent.cpp:2190`), and qBittorrent writes and reads all of that
(`bencoderesumedatastorage.cpp:306` and `429`).

varuna already saved such a ban, but only if the user changed the list of bans later.
Now it saves each one at once (`banBadPeer` in `src/io/event_loop.zig`, `saveNewBans`
in the session manager), as one row, because the list can have many thousands of
ranges. The difference that stays: in varuna the ban is for all torrents and shows up
in `banned_IPs`, where the user can remove it.

The whole-daemon simulator no longer forgets bans when a daemon restarts: `ban-lost`.
A kill may lose a ban that is younger than 10 s, and a call that lifts the bans may be
on its way. Seeds 1 to 1200 pass and check 68 bans after a restart. Without the
saving, 21 of the seeds 1 to 600 fail with `ban-lost`.

## `stopped` for a tracker that is down

Nothing changed. libtorrent sends `stopped` once, with a timeout of 5 s, and does not
try again. To do more, varuna would have to keep a removed torrent for its trackers.
The tracker forgets the torrent anyway when no more announces come.

## The peer socket of systemd

`peerSocket` in `src/daemon/systemd.zig` has a unit test. `test-scenarios --
bind-settings` starts a daemon as systemd does, and shakes hands through the second
socket; with a bind setting that socket stays unused.

## One thread for `Source.trouble`

The code of c-ares runs only inside our calls to it, because `ARES_OPT_EVENT_THREAD` is
not set. These calls come from the HTTP and UDP executors, which only the event loop
ticks. Debug builds now check it (`report` in `src/io/bound_socket.zig`).

## Left

- URLs that wait are not saved.
- With the default DNS backend, a lookup that fails in the seconds before varuna
  notices that the VPN is down still loses the URL.
