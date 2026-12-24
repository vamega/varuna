# A Peer Without TCP Is Dialed over uTP

With outgoing TCP on, varuna never dialed over uTP. A peer whose TCP port is closed
or filtered was never reached, unless it dialed us.

## What libtorrent does

It dials uTP first for every peer (`torrent_peer.cpp:182`, `torrent.cpp:7573`). If
that fails, it dials TCP at once and never tries uTP with this peer again, unless PEX
says that it has uTP (`peer_connection.cpp:4197`, `peer_list.cpp:1054`). The comment
at our `selectTransport` said that libtorrent prefers TCP, which was wrong.

## The rule

- TCP stays first.
- A dial without a connection (refused, or no answer in 3 s) changes the transport of
  the next one: TCP, uTP, TCP, and so on.
- The first dial over uTP does not wait, but peers that nobody dialed yet come
  before it. All others wait 30, 60, 120, 240 and then 300 seconds, as before.
- A peer that took uTP is dialed there again.
- PEX says that another peer has a connection over uTP with this one: if TCP has
  failed before, the next dial is over uTP. Otherwise the flag changes nothing,
  because libtorrent sets it for nearly every peer.

A peer that is gone gets at most one dial more than before, because each dial counts
for the time until the next one. The price: a peer that has only TCP and comes back
may be found one interval later.

The dials go through `processPeerCandidates` like all others, so the limits, the ban
list, the address family and `source.trouble` hold for them. The encryption mode was
already in the uTP path.

The old code that dialed TCP at once after a uTP timeout is gone. It would have
dialed a dead peer three times in a row.

## Tests

- `tests/utp_peer_test.zig`: the turns and their times, all encryption modes, limits,
  ban list, trouble with the network, no free uTP connection.
- `src/io/protocol.zig`: the PEX flag.
- The simulator: if all daemons can dial over uTP, two of three seeds refuse TCP or
  never answer it. Without the rule, 4 of the seeds 1 to 60 fail (`not-completed`).

## Left

- `src/io/metadata_handler.zig` knows only TCP. A magnet link whose peers have only uTP
  never gets its metadata. This also holds for `utp_only`, where the fetch still uses
  TCP although outgoing TCP is off.
- No hole punching (BEP 55). libtorrent tries it when both transports fail.

Code: `src/io/peer_candidates.zig` (`connectFailed`, `answersOverUtp`),
`src/io/event_loop.zig` (`connectFailed`, `processPeerCandidatesForTorrent`).
