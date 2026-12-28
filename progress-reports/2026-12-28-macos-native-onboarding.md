# Native macOS onboarding and integration checks

The new [native macOS guide](../docs/macos-development.md) records the tested Homebrew `mise` setup, Zig 0.17.1, dependency initialization, cold worktree bootstrap, and the native kqueue test commands. It also names the optional qBittorrent and formal tools that were unavailable on the test Mac.

The native default is `kqueue_posix`. The second backend is `kqueue_mmap`. The local swarm matrix passed across both backends with the repository's tiny tracker fixture. Restart checks passed with `SIGTERM` and `SIGKILL` for both backends. Web-seed, selective-download, `varuna-ctl`, TUI snapshot and a manual SSH PTY check of resize, quit, and SIGTERM terminal restoration also passed.

The captured baseline at `53514da8` used `zig build test -j1` and reported 2,458 passing tests, 31 skips, and two proxy executor DNS poll teardown crashes. `c77ce994` changes those proxy tests to drain the executor before SimIO deinit. At `db08fd23`, the integrated Mac quick verifier passed 28 checks with zero failures and 10 skips, including native `zig build test`. The skipped checks and distribution results are in the [build verification report](2026-12-28-macos-build-verification.md). These results are historical evidence from the Mac integration at `db08fd23`, before the local rebase.

At commit `21e01086`, `mise exec -- zig build -j1 test-daemon-seed` passed on the Mac.

Remaining: the Mac host did not have `qbittorrent-nox`, `tlc`, `z3`, or `valgrind`, so those checks need a host with the corresponding tools. Code references: `build.zig:67`, `src/automation/harness.zig:39`, `src/automation/harness.zig:27`, `src/automation/verify.zig:96`, and `src/automation/verify.zig:195`.
