# Native macOS onboarding and integration checks

The new [native macOS guide](../docs/macos-development.md) records the tested Homebrew `mise` setup, Zig 0.17.1, dependency initialization, cold worktree bootstrap, and the native kqueue test commands. It also names the optional qBittorrent and formal tools that were unavailable on the test Mac.

The native default is `kqueue_posix`; the second backend is `kqueue_mmap`. The local swarm matrix passed across both backends with the repository's tiny tracker fixture. Restart checks passed with `SIGTERM` and `SIGKILL` for both backends. Web-seed, selective-download, `varuna-ctl`, TUI snapshot and a manual SSH PTY check of resize, quit, and SIGTERM terminal restoration also passed.

The latest full native `zig build test -j2` run had 2,458 passing tests, 31 skips, and two crashes in HTTP proxy SimIO DNS poll teardown; that path is still under investigation.

Remaining: the Mac host did not have `qbittorrent-nox`, `tlc`, `z3`, or `valgrind`, so those checks need a host with the corresponding tools. See [native IO backend selection](../build.zig:67), [backend matrix defaults](../src/automation/harness.zig:39), [restart matrix cases](../src/automation/harness.zig:27), and [verification platform checks](../src/automation/verify.zig:96) plus [optional tool requirements](../src/automation/verify.zig:195).
