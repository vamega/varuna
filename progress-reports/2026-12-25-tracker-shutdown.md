# Drain tracker connections after DNS at shutdown

The [Varlink outage test](2026-12-25-varlink-recovery.md) saw the expected
packets and then reported leaked HTTP allocations. The two destination
addresses had no answering tracker. DNS could finish while the executor
still needed a completion for a canceled socket operation. The event loop
could stop before that callback released the last request slot.

On daemon shutdown, stop both executors before ticking their shared IO,
then wait for DNS, event polls and request slots. Ordinary asynchronous
destruction still releases the executor on its last callback. The simulator
now checks memory and descriptors on every graceful exit, including exits
with outstanding requests. A simulated kill still discards process memory.

Before the fix a stalled connect left one pending completion. The same
regression test covers HTTP and UDP. The two shutdown mutations remove
each wait independently. A backend error while draining still leaves the
last callback responsible for release, since freeing a live buffer is unsafe.

See `src/daemon/session_manager.zig:744`, `src/io/http_executor.zig:529`,
`src/tracker/udp_executor.zig:304`, `src/sim/daemon/daemon.zig:225`
and `tests/sim_executors_test.zig:1079`.
