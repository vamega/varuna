# Drain HTTP executor IO in proxy tests

The SOCKS5 and HTTP CONNECT proxy tests now call `destroyAndDrain()` before deinitializing `SimIO`. The Mac threadpool DNS backend arms a persistent eventfd poll when each HTTP executor is created, including when a test uses a numeric proxy address. `destroy()` stops requests but requires the caller to tick outstanding operations; these tests had no loop tick after teardown, so SimIO correctly reported a borrowed poll at deinit.

The daemon shutdown path already uses `destroyAndDrain()`, which joins the DNS worker, closes the eventfd through the IO backend, and ticks until the poll and request slots are returned. No production change or mutant was needed.

Focused checks passed for both proxy tests on macOS. The initial full native run also exposed a separate fixture timing issue in the kqueue/uTP magnet test; see [the bounded-tick report](2026-12-28-macos-utp-test-bounded-ticks.md).

References: `tests/sim_executors_test.zig`; `src/io/http_executor.zig:518`; `src/io/http_executor.zig:536`; `src/daemon/session_manager.zig:748`.
