# Keep the uTP magnet fixture tick bounded

The real kqueue/uTP magnet test drives its bare seed `EventLoop` directly. Unlike the `World` fixture’s `MainLoop.tick()`, direct `seed.tick()` calls do not submit a 100 ms wakeup. The seed had only its 30 second periodic-sync timer, so kqueue could sleep for that long while the test's `patience` loop expected each pass to take at most 100 ms.

The test now calls `seed.submitTimeout(100 * std.time.ns_per_ms)` before both direct seed ticks. This restores the fixture's existing timeout contract without changing production scheduling or the test's 300-pass bound.

Focused macOS validation passed: `zig build test -j2 -Dtest-filter="a peer that gave the metadata over uTP is dialed over uTP first for the download"`.

References: `tests/magnet_test.zig:962`; `src/daemon/main_loop.zig:63`; `src/io/event_loop.zig:2856`.
