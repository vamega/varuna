# Native journal output

The [Linux journal destination](../docs/logging.md#systemd-journal) sends a
single datagram per entry through the existing backend, with no libsystemd
dependency. Choose native fields or put JSON or logfmt in MESSAGE. All
three use PRIORITY. The journal has its own queue and delivery counters.

A synthetic journal imported 12 severity and format combinations, three
daemon startup packets and a multiline injection check. We inspected Loki
requests at a local receiver. Alloy 1.22.1 needed explicit relabeling to
preserve priority. Vector 0.64.0 and Fluent Bit 5.1.5 read PRIORITY directly.
[Collector settings](../docs/logging.md#forwarding-journal-priority-to-loki)
preserved every severity in all three. A static musl binary produced the
encoder fixtures. This checks encoding and forwarding through a test
receiver. Downstream storage and retention are outside the test.

Live daemon checks on io_uring and both epoll backends covered independent
file output, missing and disconnected sockets, a full receiver, counters
and shutdown.
The initial implementation disabled a stalled journal until restart.
[Automatic recovery](2026-12-26-journal-recovery.md) supersedes that behavior.
Successful writes can still be rate limited downstream.
See [encoding costs](../perf/README.md#logging-costs).

- `src/logging.zig:128` maps priorities and `src/logging.zig:227` frames binary fields.
- `src/io/log_output.zig:179` separates loss notices and entries. Lines 226 and 422 submit writes and open the socket via `src/io/bound_socket.zig:211`.
- `src/io/log_output.zig:719` exercises all Linux backends and `tests/properties/logging.zig:61` checks arbitrary field values.
