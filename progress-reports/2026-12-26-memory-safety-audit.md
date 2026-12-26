# Audit asynchronous buffer lifetimes

The later [completion report](2026-12-26-async-lifetimes-completion.md) records the fixes and verification of the findings below.

An independent code review traced ownership across recheck, peer removal,
seed cache, uTP, simulated kernel loans and startup/shutdown waits.
The review found two concrete hazards and one leak. The recheck fix
was also merged independently into main as `5a0483e2`. The peer
removal and seed cache fixes remain on
`fix/async-memory-lifetimes-01a2b06a`. Full verification passed all
38 checks in 497 seconds on the busy host.

- `src/io/event_loop.zig:713,735,830,3254` originally destroyed
  the hasher before canceling rechecks. A pending read could finish
  during a later shutdown tick and submit through the freed pointer
  at `src/io/recheck.zig:457`. The new test in
  `tests/recheck_test.zig` crashed before the change. Cancel rechecks
  before destroying the hasher and refuse new rechecks in shutdown.
- `src/io/event_loop.zig:1267,1327,1351` used an allocating snapshot
  of the torrent's peer index. Allocation failure or an earlier
  membership append failure could leave a live peer pointing at a
  partial piece that removal then freed. Scan the fixed peer array on
  removal. A test leaves a live peer out of the index and checks that
  removal closes it and empties the piece registry.
- `src/io/seed_handler.zig:55,472,533` could leak a displaced cache
  buffer if appending to the deferred release list failed. Link
  buffers through their existing wrapper until the queued responses
  have flushed. A test covers multiple displaced buffers.

The audit also identified **unfixed risks requiring separate review**.
`src/io/bound_socket.zig:343` and several startup waits in
`src/io/event_loop.zig:2033,2309` keep completion objects on the
stack and return if a backend tick fails before the callback. A later
completion could then touch dead stack memory. `src/io/kernel_loans.zig:38,134`
stops recording regions after eight, so simulation can miss changes to
later iovecs. `src/storage/torrent_store_writer.zig:236` may lose a
rejected persistence ticket on allocation failure and report it as
saved. The bounded shutdown drain at `src/io/event_loop.zig:999`
warns yet continues freeing buffers if operations are still in
flight. These were source-level findings, not reproduced crashes in
this branch.

Simplify future ownership by keeping every operation's context alive
until its terminal completion and by using loop-owned stable records
for waits. Make acquisition, submission and release explicit states.
Avoid allocating snapshots to decide what must be freed. Extend the
simulated loan checker to cover every iovec and use failing allocators
at the transition to shutdown, detach and cancellation. The uTP
branch `perf/utp-shared-send-01a2b06a` carries a separate ref-counted
packet lifetime test for ACK before send completion.

Use the [transfer method](2026-12-26-encrypted-batches.md) for this comparison. Optimized builds of later changes can run on separate physical cores. Treat small timing shifts as inconclusive.
