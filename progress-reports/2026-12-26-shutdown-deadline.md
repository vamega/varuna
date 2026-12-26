# Bound the whole shutdown

`shutdown_timeout` used to end only the transfer drain. Final persistence,
thread joins and event-loop I/O cleanup then had no time budget. A shutdown
`tick(1)` waits for one completion, not one second, so a 30-second setting
could not imply exit by 30, 45 or 60 seconds.

At the first positive stop request, arm a monotonic I/O timeout for the full
budget. Do not let another request extend it. End transfer draining early:
reserve the smaller of 10 seconds and one third of the budget, but at least
one second. For 30 seconds this means up to 20 seconds of transfer draining
and 10 seconds for persistence and teardown. Keep the timer active through
event-loop shutdown, including completion waits. At expiry, exit the process
without freeing buffers that the kernel may still own. Cancel and retire the
timer when cleanup succeeds. A setting of zero skips transfer draining and
allows up to one second to send a WebAPI reply and complete teardown before
forcing process exit. A zero request during an existing drain, or a second
stop signal, exits immediately and may cut off an API reply. See
`src/io/event_loop.zig:649,684,727,790,1069,2786` and
`src/rpc/handlers.zig:1759`. The signal-handler fallback arms the deadline
before final persistence even though it cannot resume transfer draining
after the global shutdown flag is set (`src/main.zig:432`).

The timer needs a functioning event-loop dispatch. A stalled SQLite or hasher
thread join, uninterruptible kernel wait, or backend deadlock can prevent its
callback from running. The OS service manager remains the external fallback.
For a unit without `ExecStop`, use `TimeoutStopSec=35s` with a Varuna budget
of 30 seconds for `systemctl stop`. This leaves five seconds for scheduling
and signal delivery; it is not a hard mathematical guarantee that exit occurs
at 30 seconds. A WebAPI shutdown does not start a systemd stop job and does
not get the external fallback. Service managers should monitor process exit
rather than treating the Varuna budget as a promise that cleanup succeeds.

Tests cover the 30-second simulated timer, the 20-second drain deadline,
repeat stop requests, timer retirement, and zero timeout. The deadline
mutation is caught when it doubles the timeout. The first full `verify` run
passed 37 checks but exposed a broken `varuna-ctl shutdown --timeout 0` reply:
exiting inside the handler closed the connection before sending `Ok.`. A
one-second ceiling for zero restored that reply; the focused shutdown tests,
real control CLI scenario, and real restart scenarios pass after the fix.
The next full `verify` run passed 37 checks; the tracker goodbye scenario
failed only because it asserted the old shutdown log text. Restoring that
text kept its existing diagnostic contract, and the focused scenario passes.
The final `zig build verify` passed all 38 checks in 368 seconds.
This adds one timer only during shutdown, so steady transfer allocation and
CPU paths are unchanged. No throughput benchmark was run for this
shutdown-only change. A real stalled worker or broken I/O backend still
requires the service manager's fallback.
