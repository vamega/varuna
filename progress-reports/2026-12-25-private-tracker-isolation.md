# Private tracker isolation

Private torrents select one tracker in announce-list tier order. A successful
reply, including an empty peer list, keeps that tracker in use. If it fails,
the torrent tries the remaining trackers in tier order, then backs off. Both
swarms of a private hybrid use the same tracker. Private tracker edits and
scrapes follow that selection. The WebAPI shows the tier and latest announce
outcome for each private tracker, plus scrape counts for the active tracker.

Switching clears old connections, queued candidates, and scrape requests
before the new tracker gets an announce. The connection rule also covers
manual peer additions. A magnet link can discover peers through several
sources before it knows the private flag. Once it receives private metadata,
it releases those memberships and discovers download peers again through its
selected tracker.

The whole-daemon simulator now expects fresh membership on one tracker for
private torrents in quiet runs. A SimIO test drives two HTTP trackers through
successful startup, refusal and failover, a reannounce after the old tracker
recovers, and removal with a scrape still in flight.

In a loopback trial with a real daemon and a private v1 torrent, only the
primary received `started` while healthy. After it refused a reannounce,
the backup received `started`. The WebAPI showed status 4 on the primary
and 2 on the backup. It returned `TrackerFailure` in place of the tracker's
specific rejection text. Preserving that detail and reporting independent
public tracker outcomes remain follow-ups.

Whole-daemon seed 1077 stopped a private hybrid while its first announce
was connecting. Cancelling it sent a goodbye to a tracker that had never
seen the join. During shutdown or a pause, a request that has started now
finishes before its goodbye. Switching trackers still cancels old requests.
The seed now passes. See `src/daemon/torrent_session.zig:2746` and
`tests/sim_executors_test.zig:479`.

The failover test, tier round-trip property, and private magnet and
peer-admission tests passed on Zig 0.17.1. The failover test caught four
seeded bugs covering parallel announces, stale peers, backup scrapes and
a cancelled join.

- Metainfo parsing preserves tracker tiers in `src/torrent/metainfo.zig:437` and `src/daemon/torrent_session.zig:3350`.
- Switching selects a tracker and cleans up its predecessor's state in `src/daemon/torrent_session.zig:2697`, `src/daemon/torrent_session.zig:2804`, and `src/io/event_loop.zig:1468`.
- The WebAPI reports tracker status in `src/daemon/session_manager.zig:2841`. The regression checks run in `tests/sim_executors_test.zig:365` and `src/sim/daemon/scenario.zig:1290`.
