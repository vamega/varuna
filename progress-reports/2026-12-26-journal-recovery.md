# Reconnect after a journal outage

A one-second timeout used to disable journal output until restart. The
[journal consumer](../docs/logging.md#journal-recovery) now opens a fresh
socket on the shared backend and retries the same datagram. A socket can
connect while the receiver is still stalled, so only a successful write
resets backoff. The delay doubles from 1 to 60 seconds. Shutdown skips it.

Live checks on io_uring and both epoll backends filled a private receiver,
resumed it or replaced its socket, and compared the replay with file logs.
They also stopped the daemon during an outage with and without a healthy
file. With the journal as the only output, all three formats recovered
after two write timeouts. Simulated faults cover delayed completions,
overflow and shutdown.

We ran the [collector examples](../docs/logging.md#forwarding-journal-priority-to-loki)
against a private journal with four severities, a replayed startup record
and an unrelated unit. Alloy, Vector and Fluent Bit sent only the five
Varuna entries with native fields and priority to a local Loki test receiver.
The queue remains bounded. An outage can overflow it, and socket acceptance
cannot guarantee journald retention or Loki ingestion.

- `src/io/log_output.zig:291` schedules delays and `src/io/log_output.zig:480` advances the reconnect.
- `src/daemon/main_loop.zig:56` keeps idle retries running and `src/io/event_loop.zig:2574` reports transitions.
- `tests/properties/logging.zig:8` checks failure sequences. `tests/api_endpoints_test.zig:895` covers idle recovery and WebAPI counters.
