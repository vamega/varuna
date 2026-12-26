# Structured diagnostics on the shared backend

Daemon, client and library diagnostics now use [named fields](../docs/logging.md)
and one level threshold. JSON and logfmt share a fixed encoder. Help, reports
and command output keep their formats. No new dependencies or workers.

A full console pipe exposed a shutdown stall. A closed reader could kill
the process before a file write completed. The daemon now ignores SIGPIPE
and bounds console waits. On Linux, live checks on io_uring, epoll_posix and
epoll_mmap covered append across restarts, file permissions, level filtering,
missing parents, a full device, blocked and closed pipes, and the authenticated
critical warning when all outputs fail. Simulated short writes, overflow
counts, malformed wire strings and the real pipe deadline each caught their
[seeded fault](../tests/mutants.zon). See [encoding costs](../perf/README.md#logging-costs).

A slow sink can still lose records with a count. There is no crash durability,
rotation or native journal transport. Measure transfer latency under sustained
debug logging before considering a separate ring.

- `src/logging.zig:25` installs a sink and `src/logging.zig:104` encodes fields.
- `src/main.zig:65` configures logging. `src/io/event_loop.zig:2544` submits
  after transfers and `src/io/event_loop.zig:830` drains before backend teardown.
- `src/io/log_output.zig:26` reserves records, `src/io/log_output.zig:205`
  handles failures and `src/io/log_output.zig:265` starts simulation tests.
- `src/io/real_io.zig:1444` tests a stalled pipe. `src/tui/main.zig:18` keeps
  diagnostics off the active screen. `src/bench/main.zig:47` measures encoding.
