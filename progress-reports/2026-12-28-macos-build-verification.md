# Native macOS build verification

Date: 2026-12-28

## What changed and why

The verify matrix follows the host platform. Linux keeps its epoll, c-ares, VarLink, strace, and Ghostty PTY checks. macOS runs the KqueuePosixIO and KqueueMmapIO bridge tests, typechecks the mmap backend, and cross-typechecks the other macOS architecture. On a Mac host the cross-architecture check selects the pinned SQLite amalgamation because the host system SQLite library cannot link for the other architecture. Swarm step descriptions now refer to native backends.

The native test step already runs the standalone KqueuePosixIO and KqueueMmapIO tests. The bridge tests run directly in verify on macOS, where their kqueue operations execute. Linux keeps its prior quick check set because those bridge tests skip native operations there and only retain size checks. The TUI Ghostty PTY test is scheduled only on Linux. The screen and load harness steps are absent from the Mac build graph and remain documented as Linux-only.

## Setup and findings

Mise was trusted in each Mac worktree and installed the pinned Zig 0.17.1 with the repository config. The compiler path is /Users/madiath/.local/share/mise/installs/zig/0.17.1/zig. BoringSSL and c-ares were initialized from their pinned submodule revisions. Running setup-worktree from the main checkout with -Dtls=none created reference-codebase and shared-cache links in the five assigned worktrees. The flag is needed for this bootstrap because build configuration reads the BoringSSL source manifest before setup-worktree runs.

The expected Homebrew paths for system c-ares and BoringSSL were absent. The Mac native verify check uses vendored BoringSSL and leaves the Linux c-ares checks on Linux.

The pinned dependency now uses the canonical SQLite 3.55.0 autoconf archive and compiles its root `sqlite3.c`. Clean Zig fetches on Mac and Linux both produced package hash `N-V-__8AAO-YygBFgwRAcpxN-_iJL8tKhxAkI-a62VlS2HTE`. The Intel macOS cross-typecheck first passed with temporary source contents equivalent to the archive's `sqlite3.c`. The integrated verifier then passed `macos-types` against the canonical package. See the [SQLite distribution source report](2026-12-28-sqlite-distribution-source.md) for clean fetch and package smoke evidence.

## Checks

These results are from the Mac integration at `db08fd23` before the local rebase.

- Passed at `db08fd23`: `zig build -j2 verify` with nested jobs capped. The Mac quick verifier reported 28 passed, zero failed, and 10 skipped in 421 seconds.
- Skipped checks: Hegel, qBittorrent, TLC, Z3, Valgrind, four Linux namespace cases, and the poison case that needs loopback aliases.
- Passed: native `zig build test` within verify.
- Passed: the Intel macOS cross-typecheck through `macos-types` with the canonical SQLite package.
- Passed: clean arm64 macOS distribution ZIP build and loopback smoke of the extracted daemon, control CLI, and torrent tools.
- Passed: `zig build dist -j2 -Ddist-target=x86_64-linux-musl --summary all`. All eight build steps completed.
- Passed: Linux release ZIP integrity check. All four ELF files had no dynamic loader or dynamic segment.
- Passed: `mise exec -- zig build -j1 test-daemon-seed` at commit `21e01086`.

## References

- `build.zig.zon:45` and `build.zig:2001` identify the canonical SQLite package hash and root source path.
- `build.zig:900` and `build.zig:952` define the kqueue bridge steps.
- `build.zig:1602` and `build.zig:1608` describe the native backend test and performance steps.
- `src/automation/verify.zig:96` and `src/automation/verify.zig:97` classify checks that need native kqueue or Linux strace.
- `src/automation/verify.zig:201`, `src/automation/verify.zig:204`, and `src/automation/verify.zig:220` cover the macOS cross-architecture, SQLite, and bridge checks.
