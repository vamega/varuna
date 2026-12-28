# Native macOS build verification

Date: 2026-12-28

## What changed and why

The verify matrix follows the host platform. Linux keeps its epoll, c-ares, VarLink, strace, and Ghostty PTY checks. macOS runs the KqueuePosixIO and KqueueMmapIO bridge tests, typechecks the mmap backend, and cross-typechecks the other macOS architecture. On a Mac host the cross-architecture check selects the pinned SQLite amalgamation because the host system SQLite library cannot link for the other architecture. Swarm step descriptions now refer to native backends.

The native test step already runs the standalone KqueuePosixIO and KqueueMmapIO tests. The bridge tests run directly in verify on macOS, where their kqueue operations execute. Linux keeps its prior quick check set because those bridge tests skip native operations there and only retain size checks. The TUI Ghostty PTY test is scheduled only on Linux; the screen and load harness steps are absent from the Mac build graph and remain documented as Linux-only.

## Setup and findings

Mise was trusted in each Mac worktree and installed the pinned Zig 0.17.1 with the repository config. The compiler path is /Users/madiath/.local/share/mise/installs/zig/0.17.1/zig. BoringSSL and c-ares were initialized from their pinned submodule revisions. Running setup-worktree from the main checkout with -Dtls=none created reference-codebase and shared-cache links in the five assigned worktrees. The flag is needed for this bootstrap because build configuration reads the BoringSSL source manifest before setup-worktree runs.

The expected Homebrew paths for system c-ares and BoringSSL were absent. The Mac native verify check uses vendored BoringSSL and leaves the Linux c-ares checks on Linux.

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
- src/automation/verify.zig:93-110 — platform-specific omitted checks.
- src/automation/verify.zig:200-224 — macOS cross-architecture, backend, DNS, TLS, and bridge checks.
