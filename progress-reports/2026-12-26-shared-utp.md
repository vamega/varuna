# Share uTP DATA packets through send completion

Merge `e4bee5a8` with the shutdown fix on main. Assemble DATA once
in the retransmit pool. For a direct send, lend those bytes to the
backend until the terminal callback. That removes the temporary
datagram and the copy into the send slot. The stream queue still
copies bytes and the UDP slots still have space for control traffic,
relays and backpressure. This saves memory traffic per packet.

An ACK and a completion can arrive in either order. Retain the
original manager only on successful submission. Delay retransmit
header updates while the send holds a reference. A canceled send
releases that manager even if a new listener has taken over.
See `src/io/utp_handler.zig:121,225,804,902`, `src/net/utp.zig:819,1050`,
`src/net/utp_manager.zig:48` and `src/net/utp_packet_pool.zig:113`.

223 focused tests passed. A separate cancellation run passed all 24
tests. Four seeded bugs were caught. Tests cover timeout and ACK
before completion, listener detachment, cancellation after replacement
and reusing the pool slot while a queued copy waits for space
(`src/net/utp.zig:2870`, `src/io/utp_handler.zig:1446,1469,1493`).

[Transfer method](2026-12-26-encrypted-batches.md), uTP only, 1 MiB
pieces. Four untraced runs per build and two traced runs each, twice.
All 24 payloads matched. Medians before and after sharing follow.

| Comparison | MiB/s | Combined CPU s | Peak MiB, seed / download | Seed / download calls |
|---|---:|---:|---:|---:|
| Original branch | 144.6 → 148.3 | 10.590 → 10.405 | 35.72 / 34.28 → 35.61 / 34.15 | 70 / 189.5 → 70 / 178.5 |
| With shutdown fix | 134.0 → 135.2 | 11.335 → 11.310 | 35.73 / 34.13 → 35.61 / 34.24 | 86.5 / 207.5 → 70 / 185.5 |

The integrated run overlapped builds and simulation. Speeds ranged
from 104–157 and 99–144 MiB/s. The middle of the transfer still made
33 seed allocation requests in both builds. The repeat does not
establish a speedup or a general reduction in allocation calls.
Measure a quiet host and a multi-peer swarm with loss before drawing
conclusions about throughput.
