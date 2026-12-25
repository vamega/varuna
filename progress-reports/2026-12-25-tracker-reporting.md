# Independent tracker reporting

The WebAPI used to call the first public tracker working while the torrent
was active, even when that tracker never answered. It assigned the most
recent torrent-wide scrape counts to that first tracker. Now every HTTP and
UDP job carries the configured tracker URL through its callback. The
`torrents/trackers` and `torrents/info?includeTrackers=true` rows use the
announce outcome, message, tier and counts of that URL. An empty peer list
is a successful announce. The number of peers in an announce reply and the
seed and leecher counts in a scrape are different measurements.

An announce failure leaves the timestamp and counts of the last success
available. A scrape can answer when an announce fails and vice versa. Scrape
results are retained per URL, and newer announce counts can fill the same
seed and leecher fields. A scrape missing the requested hash or its counts
does not report zero. A hybrid uses one successful snapshot without
adding the two swarms together. Torrent-wide aggregate statistics keep their
existing meaning. The daemon records submission times, success times,
the most recent failure and its text, and consecutive failures separately
for announces and scrapes. It exposes the
scheduled torrent-wide announce time internally for eligible trackers. More
diagnostics can be exposed when Varuna has a native API.

HTTP replies report the tracker's bencoded rejection or warning when
present, or the HTTP status and transport error. The maximum stored message
is 512 bytes, and WebAPI JSON replaces invalid UTF-8. UDP error datagrams must
match the outstanding transaction. A cached connection ID gets one refresh
before the daemon reports a rejection. A rejection with a newly issued ID
ends the request. The daemon no longer logs the tracker URL on a failed
goodbye or logs UDP rejection text.

Removal or replacement of a URL cancels its outstanding scrape and retires
its results. A private failover still drops the previous tracker peers and
candidates before asking for more. Private magnet links discard the
pre-metadata tracker results when the private flag is discovered. A
network-interface change cancels in-flight outcomes without charging remote
trackers a failure.

- Tracker operations and lifetimes live in `src/tracker/status.zig:6` and
  `src/daemon/torrent_session.zig:3181,3319`.
- Row projection and JSON text handling live in
  `src/daemon/session_manager.zig:3570` and `src/rpc/torrent_list.zig:252`.
- `tests/sim_executors_test.zig` exercises two public tracker URLs with
  different outcomes and counts, removal during a scrape, private tracker
  failover, and a real UDP packet sequence for a cached ID rejection.
- The daemon and tests that borrow a session share cleanup in
  `src/daemon/torrent_session.zig:2867`. Seven fixtures previously left
  history allocations behind. All seven passed with leak detection.
- A Hegel property checks failure, success and cancellation histories for
  arbitrary sequences of hybrid replies in `tests/properties/tracker_status.zig:8`.
