# Apple silicon-only macOS support

Removed `x86_64-macos` from the distribution target list and archives. An explicit `-Dtarget=x86_64-macos` selection returns a clear error directing users to `aarch64-macos` on Apple silicon. Linux x86-64 and Arm64 distribution targets remain available.

Linux `zig build verify` keeps the `aarch64-macos` cross-typecheck. Native Mac verification uses its host architecture and kqueue checks, so it no longer schedules a separate Intel cross-typecheck. Earlier Intel cross-build results remain dated historical evidence.

On Apple silicon, `zig fmt build.zig build/dist.zig src/automation/verify.zig`, `git diff --check`, Intel target rejection, supported distribution-target listing, and native `verify -- --check-steps` passed. `JOBS=2 /tmp/varuna-zig-j2 build verify` passed with 27 checks passed, 0 failed, and 10 not run in 275 seconds. The full test suite, native program build, kqueue mmap typecheck, and both kqueue bridge checks passed. Optional checks were skipped because `VARUNA_LIBHEGEL`, `qbittorrent-nox`, `tlc`, `z3`, and `valgrind` were unavailable. Linux network namespace checks are not available on macOS. The poison scenario could not bind `127.0.0.31`.

The target definitions are in `build/dist.zig:3` (distribution target enum), `build.zig:13` (explicit target rejection), and `src/automation/verify.zig:203` (Linux-only macOS cross-typecheck).
