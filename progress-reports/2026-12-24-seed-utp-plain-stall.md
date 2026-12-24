# The Stall of seed-utp-plain At 2 %

## Result

The stall did not come back, and its cause is not proven. The next one prints what is needed to find it.

## Old Logs

Both logs are from daemons without the fix for long selective ACKs (c3e427c, `2026-12-24-utp-stalls.md`).

- `seed-utp-plain`, 0.022, 2026-12-23 22:40 EST, 1 of 75 cells in a mix with six jobs. varuna closed the connection about two seconds after the torrent was added, while it waited for the next message. The log does not say why.
- `seed-utp-encrypted`, 0.019, 2026-12-23 19:04 EST, in a full `verify`. No close in the log. So the stall was not special to plain connections.

## Runs

On Nexus, x86_64, all with commit 6dfc901, except where the table says "old": the daemon of 19c1ecc, the last commit before the fix. Times are medians, then the longest.

| Cell | Runs | Stalls | Transfer, s | Whole cell, s |
|---|---|---|---|---|
| seed-utp-plain | 50 | 0 | 7.0, 9.9 | 12.4, 17.0 |
| seed-utp-encrypted | 50 | 0 | 6.7, 9.3 | 13.1, 17.9 |
| seed-tcp-plain | 50 | 0 | 6.2, 7.3 | 11.9, 16.8 |
| seed-tcp-encrypted | 50 | 0 | 6.3, 7.5 | 11.3, 15.6 |
| seed-utp-plain, old | 40 | 0 | 7.1, 8.9 | |
| seed-utp-plain, old, six at once | 120 | 0 | 9.1, 10.8 | |
| seed-utp-plain, qBittorrent stopped for 0.2, 0.5 or 1 s, after each half second | 60 | 0 | up to 15.3 | |
| the same, old | 60 | 0 | up to 16.9 | |

The first four rows ran one at a time, in turns, at a load of 1.6 to 15.4.

## What This Proves

- 0 of 50 means less than about 6 % (95 % confidence). The stall was seen once in 75 cells of a mix, so 50 runs could easily miss it.
- The old daemon does not stall in these runs either. So they do not show that c3e427c fixed it. It fits: a long selective ACK made varuna deaf until it closed the connection. But stopping qBittorrent made selective ACKs of more than 32 bytes in 14 of 60 old runs, and all of those went on.
- uTP is not slower in a way that points to short stalls: its median is within 1 s of TCP, and its longest run is 2.6 s longer.

## What Changed

- A cell prints what both sides know when nothing moved for 1.5, 4 and 10 s, and at the end (`src/automation/qbittorrent.zig:80`). Before, it did so only after 25 s, when the connection was long gone. It adds the unread bytes and the dropped datagrams of both UDP sockets, and the log of qBittorrent. No limit changed, and nothing is tried again.
- `sync/torrentPeers` has a field `utp`: sequence numbers, the window of the peer, timeouts, and how long the peer is silent (`src/net/utp.zig:674`).
- Checked with a link that drops all UDP in the middle of a transfer: the output shows the first packet without an answer, the timeouts, and the close.

## Remaining Issues

- libtorrent keeps no log that we can read, so only its WebAPI shows its side.
