# Seed queued-response flush before the idle wait

## What changed and why

`EventLoop.tick()` ran `processHashResults` and `serveWaitingRequests` before
blocking in `self.io.tick(1)`, but those passes append piece block responses to
`queued_responses` through `seed_handler.takeCheck`/`answerRead` and
`serveWaitingRequests`. `flushQueuedResponses` only ran after the blocking
tick returned, so a completed `skip_checking` hash check or a waiting request
released by upload tokens waited the full idle timeout (100 ms) before its
block was sent. Plain-TCP `skip_checking` seeding was capped near one piece per
wall-clock tick.

- `src/io/event_loop.zig:2940-2944` now calls
  `seed_handler.flushQueuedResponses(self)` after the pre-tick policy passes and
  before `self.io.tick(1)`. The post-tick flush at `src/io/event_loop.zig:2955`
  remains for responses created by recv/read callbacks inside the I/O tick.
  `flushQueuedResponses` has an O(1) early return when nothing is queued.
- Other pre-tick work submits sends/requests directly to the ring and did not
  need an extra flush. `utpTick` runs before the flush; uTP block responses
  submitted by the flush are copied into uTP packets and flushed immediately by
  `utpSendParts`.
- Added deterministic SimIO regression tests in `src/io/seed_handler.zig:1084`
  (unchecked piece hash completion) and `src/io/seed_handler.zig:1169` (waiting
  request released by rate-limiter tokens). Both use a blocking-tick simulator
  hook and assert the peer receives the PIECE at simulated time 0, before the
  100 ms timeout advances the clock.
- Added mutant `seed-queued-response-waits-for-idle-timeout`
  (`tests/mutants.zon:5791`) removing the pre-tick flush.

## What was learned

Fresh ReleaseFast loopback measurement (64 MiB, 1 MiB pieces, plain TCP,
`skip_checking=true`, disabled trackers/encryption, 127.0.0.51 -> 127.0.0.52)
went from 10.4 / 15.8 / 26.1 MiB/s (median 15.8) before to
732.8 / 805.9 / 657.6 MiB/s (median 732.8) after. No other stall remained in
this path; the transfer now completes in ~80–100 ms including API polling.

## Remaining issues or follow-up

None for this item. The regression tests cover both pre-tick producers of
`queued_responses`.

## Key code references

- `src/io/event_loop.zig:2940-2955` — pre- and post-wait queued response flushes
- `src/io/seed_handler.zig:759-825` — `flushQueuedResponses` batching
- `src/io/seed_handler.zig:1084-1240` — SimIO timeout/ordering regression tests
- `tests/mutants.zon:5791` — `seed-queued-response-waits-for-idle-timeout`
