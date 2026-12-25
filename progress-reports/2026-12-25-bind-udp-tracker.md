# The binding test waited for a UDP tracker retry

In the missing-address scenario, the test tracker recorded UDP connect packets
without answering them. The queue allows an unproven tracker one active request
(`src/io/request_queue.zig:57`). New torrents waited behind the first request.
The executor resends the packet after 15, 30, then 60 seconds
(`src/tracker/udp.zig:342`, `src/tracker/udp_executor.zig:1015`).

Tracing the isolated scenario showed the same two transaction IDs and source
ports in all three batches. The 15-second retries failed while the address was
absent. The retries at 45 and 105 seconds counted for the next two batches.
The last one raced the test's 60-second deadline.

The witness now replies to BEP 15 connects and announces, including those with
a cached connection ID (`src/automation/bind_settings.zig:119`). It checks
source addresses for all contacts. Only an announce with a current torrent's
info hash satisfies the UDP tracker check (`src/automation/bind_settings.zig:61`).
The daemon and the test deadline are unchanged.

| Measured wait in the isolated scenario | Before | After |
| --- | ---: | ---: |
| First address restoration | 18.0 s | 18.0 s |
| Second address restoration | 27.9 s | 17.8 s |
| New batch with the address available | 60.0 s | 0.0 s |
| Entire missing-address scenario | 138.7 s | 66.5 s |

The new batch's first UDP announce arrived 21 ms after submission began,
before the test started waiting. The recovery phases still check for 12 seconds
of silence and allow the ordinary 30-second announce retry to run
(`src/daemon/torrent_session.zig:3160`).
The regression test at `src/automation/bind_settings.zig:708` caught all three
mutations for a silent tracker, a connect mistaken for an announce, and a
stale announce. Run `zig build test-scenarios -- bind-settings` for the real
socket check.
