# Periodic Tracker Announces

## What changed

Added per-session periodic tracker announces for active torrents. The daemon
maintenance sweep now asks each downloading or seeding torrent to announce when
its effective interval has elapsed.

The new config knobs are:

- `network.default_announce_interval`, default `1800` seconds
- `network.min_announce_interval`, default `300` seconds

Tracker responses update the next announce schedule. A response interval of zero
falls back to the default interval, and tracker-provided values below the
minimum are clamped to the minimum. The schedule is also recorded immediately
after submitting announce jobs so failed or slow trackers do not cause a
maintenance-sweep retry loop.

Announce request construction now honors `network.disable_trackers` for
non-private torrents. Private torrents still use trackers.

## What was learned

Varuna already flattened all configured tracker URLs into one deduplicated list
and announced to all of them. Periodic announces therefore reuse the existing
event-less reannounce path rather than introducing tracker-tier selection yet.
That means this step keeps the current "announce to all trackers" behavior while
making it periodic.

HTTP and UDP responses already expose intervals at the torrent-session callback
boundary, so the interval logic belongs in `TorrentSession` instead of the
shared event loop.

## Remaining work

- Add requester-mode tracker selection a la rTorrent.
- Add batched HTTP and UDP scrape support.
- Add private-torrent peer source validation and the
  `enforce_single_tracker_for_private_torrents` startup policy.
- Decide whether `network.disable_trackers` should also suppress periodic
  scrapes for non-private torrents.

## Key references

- `src/config.zig:295` - announce interval config fields
- `src/config.zig:567` - interval validation
- `src/daemon/session_manager.zig:77` - manager-level announce interval config
- `src/daemon/session_manager.zig:715` - per-session config propagation
- `src/main.zig:415` - daemon maintenance sweep calls `maybeAnnounce`
- `src/main.zig:625` - config values copied into the session manager
- `src/daemon/torrent_session.zig:185` - default interval constants
- `src/daemon/torrent_session.zig:241` - per-session announce schedule state
- `src/daemon/torrent_session.zig:1599` - effective interval clamp logic
- `src/daemon/torrent_session.zig:1612` - next announce schedule recording
- `src/daemon/torrent_session.zig:1628` - config application initializes schedule state
- `src/daemon/torrent_session.zig:1647` - announce requests respect disabled trackers for non-private torrents
- `src/daemon/torrent_session.zig:1786` - submitted announces record a retry schedule
- `src/daemon/torrent_session.zig:1837` - UDP announce response interval handling
- `src/daemon/torrent_session.zig:1876` - HTTP announce response interval handling
- `src/daemon/torrent_session.zig:1900` - periodic announce entry point
- `src/daemon/torrent_session.zig:2749` - interval unit tests
