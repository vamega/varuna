# Native macOS build verification

Date: 2026-12-28

## What changed and why

The verify matrix now follows the host platform. Linux keeps its epoll, c-ares, Varlink, strace, and Ghostty PTY checks. macOS runs the common KqueuePosixIO and KqueueMmapIO bridge tests, typechecks the mmap backend, and cross-typechecks the other macOS architecture. The cross-architecture check selects the pinned SQLite amalgamation because the host system SQLite library cannot link for the other architecture. Swarm step descriptions now refer to native backends.

The TUI Ghostty PTY screen and load steps are absent on macOS, so verify records those as Linux-only. The ordinary native test step still runs the standalone KqueuePosixIO and KqueueMmapIO tests.

## Setup and findings

Mise was trusted in each Mac worktree and installed the pinned Zig 0.17.1 with the repository config. The compiler path is /Users/madiath/.local/share/mise/installs/zig/0.17.1/zig. BoringSSL and c-ares were initialized from their pinned submodule revisions. Running setup-worktree from the main checkout with -Dtls=none created reference-codebase and shared-cache links in the five assigned worktrees. The flag is needed for this bootstrap because build configuration reads the BoringSSL source manifest before setup-worktree runs.

The Mac has no system c-ares or BoringSSL package. The native verify check uses vendored BoringSSL and leaves the Linux c-ares checks on Linux.

The Intel macOS typecheck is configured with sqlite=amalgamation, but its current attempt stops at build.zig.zon:47 because the declared SQLite package hash differs from the fetched package hash. The SQLite archive manifest/addSqlite fix is assigned separately and must land before this check passes.

## Checks

- Passed: zig build -j2 verify -- --check-steps.
- Passed: zig build -j2 check-all -Dio=kqueue_mmap.
- Passed: zig build -j2 test-kqueue-posix-io-bridge test-kqueue-mmap-io-bridge.
- Blocked by the SQLite archive hash mismatch: zig build -j2 check-all -Dtarget=x86_64-macos -Dsqlite=amalgamation -Dtls=none.
- Full quick verify is deferred to the integration worktree after the existing native test failures are incorporated. The temporary wrapper at /tmp/varuna-zig-j2 caps nested Zig builds at two jobs; run the integrated check with JOBS=1 and pass that path using --zig-exe.

## References

- build.zig:903 and build.zig:957 — kqueue bridge step descriptions.
- build.zig:1607 and build.zig:1613 — native backend test and performance descriptions.
- src/automation/verify.zig:96-109 — platform-specific omitted checks.
- src/automation/verify.zig:202-218 — macOS cross-architecture, backend, DNS, TLS, and bridge checks.
