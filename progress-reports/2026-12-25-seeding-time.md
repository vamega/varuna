# Seeding time across stops and restarts

The daemon used the difference between now and the original completion date
when a seed resumed. A stop could therefore exhaust a share limit. The
[qBittorrent counter](https://github.com/qbittorrent/qBittorrent/blob/release-5.1.4/src/base/bittorrent/torrentimpl.cpp#L913-L916)
uses libtorrent's [finished duration](https://www.libtorrent.org/reference-Torrent_Status.html).
An idle torrent counts while it has every selected piece, including a torrent
with some files skipped. [Transmission](https://github.com/transmission/transmission/blob/main/libtransmission/torrent.h#L1096-L1111)
also carries forward earlier intervals and adds time only while running.

Varuna now adds monotonic intervals in the seeding state. A pause, queue
demotion, move, check, disk error or return to downloading ends the interval.
The original completion date stays intact. The WebAPI and share limits use
the same counter. As in [qBittorrent](https://github.com/qbittorrent/qBittorrent/blob/release-5.1.4/src/base/bittorrent/sessionimpl.cpp#L2141-L2198),
force start exempts a torrent from automatic actions and a zero-minute limit
is due on the first check.

Whole seconds go to the existing database on state changes, shutdown and
staggered five-minute checkpoints. A crash can lose time since the last
successful checkpoint. Old stored seconds are retained. The database lacks
the history to reconstruct previous pauses.

The test advances the injected clock through a stop, recheck and restart.
The one-minute limit triggers after 60 seconds of seeding. Another test
recovers a checkpoint after a simulated crash. With wall time substituted,
the first test reported 3,740 seconds where it expected 20. A real loopback
seed showed one second before and after a three-second pause. With the same
file, qBittorrent 5.1.4 showed five seconds throughout the pause and six on
resume. In a two-file trial with Varuna the timer stopped at two seconds
when a missing file became wanted, then kept those seconds after the file
was skipped again and the daemon restarted. The general `time_active`
field, inactivity rules and transfer totals are separate follow-ups.

- Counter and persistence in `src/daemon/torrent_session.zig:939,957,3601`
- Restoration and limits in `src/daemon/torrent_restorer.zig:392` and `src/daemon/session_manager.zig:2517,2592,2625`
- Regression tests in `tests/restore_test.zig:364,401` and mutant `seeding-time-includes-stops`
