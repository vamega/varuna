# Drain HTTP executor IO in proxy tests

The SOCKS5 and HTTP CONNECT proxy tests now call `destroyAndDrain()` before deinitializing `SimIO`. The Mac threadpool DNS backend arms a persistent eventfd poll when each HTTP executor is created, including when a test uses a numeric proxy address. `destroy()` stops requests but requires the caller to tick outstanding operations; these tests had no loop tick after teardown, so SimIO correctly reported a borrowed poll at deinit.

The daemon shutdown path already uses `destroyAndDrain()`, which joins the DNS worker, closes the eventfd through the IO backend, and ticks until the poll and request slots are returned. No production change or mutant was needed.

Focused checks passed for both proxy tests on macOS. A full native run later blocked in the separate kqueue/uTP magnet test at `tests/magnet_test.zig:961` and was stopped; that hang is under investigation.

References: `tests/sim_executors_test.zig`; `src/io/http_executor.zig:518`; `src/io/http_executor.zig:536`; `src/daemon/session_manager.zig:748`.
