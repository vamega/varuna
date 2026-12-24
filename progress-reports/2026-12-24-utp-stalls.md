# uTP Transfers That Stall

## What Changed

- qBittorrent stopped getting data from varuna over uTP, mostly after a restart of varuna. The cause is a selective ACK (SACK) with more than 32 bytes. `stripExtensions` dropped the whole datagram, so varuna saw no ACK and no request any more, until its timeout closed the connection.
- libtorrent sends as many bytes as its reorder buffer spans, up to about 120, and not a multiple of four. Its buffer gets that long when a burst from us overflows its UDP socket. varuna now takes any length, and uses the first 64 bytes (`src/net/utp.zig:88`). The length of an extension never makes it drop a datagram, unless the datagram ends before the extension does.
- Losses (`src/net/utp.zig:871`): a SACK shows which packets are lost. Each is sent again once, and the window is cut once. Before, one packet was sent again and again, and that used up the resends of the connection.
- Timeouts (`src/net/utp.zig:682`): only a connection that waits for something has one. An ACK of something new ends the backoff. Only timeouts without an answer count against the limit.
- Resends (`src/net/utp.zig:745`) respect the window, and none is lost when many are due.
- A closed window is probed at least every 5 s. The tick also sends what waits, so it does not need an ACK first (`src/io/utp_handler.zig:1111`).
- Small ones: an ACK for something never sent, a late packet with an old window, a round-trip time from an ACK that waited for another packet, a delay of zero in LEDBAT, and more than 64 timeouts at once.

## Evidence

- `seed-restart-utp-plain` on Nexus, four at once: 16 of 108 runs stalled without the fix, 0 of 116 with it. All six stalls that were captured contain a SACK over 32 bytes, and so do all 20 captured runs with the fix.
- With `tc netem loss 1%`, seeding takes 11 to 15 s, before 74 to 87 s. With 3%, all eight runs failed before, and seven of eight pass.
- `tests/utp_link_test.zig` joins two event loops with a simulated link. Without the fix, 50 of 300 seeds failed. With it, 5000 seeds had no stall.
- A clean simulated link gives the same speed as before (5 MiB in 290 ms).

## What Was Learned

- The first captures looked as if fast resends caused the reset. They only made it come sooner. The last ACK before the reset did cover the packet that "nobody answered".
- An end that ignores malformed input should ignore the part it does not understand, not the packet around it.
- The link test found two mistakes that the review of the code had not: a SACK for later packets must not restart the timer of the first one, and an ACK that was late must not count as a round trip.

## Remaining Issues

- With artificial loss, about 1 run in 20 still stalls (1% loss, varuna leeches; 3%, varuna seeds). In all seven captures, qBittorrent lacks an ACK for one packet and then sends nothing more, not even ACKs for our data that arrived. libtorrent gives up a socket without a RESET when one packet was sent three times, and the rate fits that. It is not proven: the captures do not show packets that the link lost.
- varuna cannot see such an end while it waits for nothing itself. A keep-alive over uTP would show it.
- After a connection ends, varuna connects again after 18 to 30 s, and qBittorrent after 60 s.
- The captures are on Nexus, in `.zig-cache/utp-captures` of the worktree `properties`, with the tools that made them.
