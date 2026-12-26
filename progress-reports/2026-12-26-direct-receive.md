# Test plaintext TCP receives into the piece

The [experimental patch](../perf/experiments/direct-receive.patch)
applies with `git apply` at `34acdfee` in a disposable checkout.
Only use for the controlled single-peer benchmark. It receives the
message ID and coordinates first and checks for an exclusive, aligned
16 KiB request before lending a piece slice to TCP. The receive holds
the piece through cancellation. Competing writes cannot overlap it.
Verification still precedes disk writes. See patched
`src/io/peer_steps.zig:40,57,63`, `src/io/protocol.zig:27` and
`src/io/event_loop.zig:4133`.

1 MiB pieces, plain TCP. Against `34acdfee`, throughput dropped
from 1,288 to 1,086 MiB/s. CPU rose from 1.980 to 2.220 s. Peak RSS
went from 34.79 / 40.94 to 34.77 / 39.09 MiB, seed / download.
Download calls were 121.5 and 116.5. A second comparison with
`direct_enabled = false` also favoured buffered receive (1,221 vs
976 MiB/s), with substantial timing noise.

A separate ABBA run with the same counters saw 65,751–65,768 peer
receives in the control and 196,613–196,615 with direct placement.
Every one of the 65,536 blocks avoided a copy, saving 1 GiB of
application copies while nearly tripling receives. All 28 files matched.
155 focused tests passed, five skipped. The additional submissions and
the untested races around reassigning requests make this unsuitable
for release. Keep lookahead. Try a design that preserves one receive
per block before reconsidering it.

Use the [transfer method](2026-12-26-encrypted-batches.md) for this comparison. Optimized builds of later changes can run on separate physical cores. Treat small timing shifts as inconclusive.
