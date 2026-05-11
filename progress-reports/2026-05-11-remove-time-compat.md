# Remove time compatibility shim

## What changed

- Removed the Zig 0.15-style time compatibility module and its build wiring.
- Moved `runtime.Clock.real` onto Zig 0.16 `std.Io.Timestamp` directly.
- Replaced active wall-clock callers with `runtime.Clock.realClock()` where the Varuna module is available, and small file-local `std.Io.Timestamp` helpers in standalone helper binaries/tests.
- Replaced benchmark elapsed timers with file-local `std.Io.Timestamp.now(..., .awake)` timers.

## What was learned

- Standalone helper targets (`varuna-automation`, `varuna-perf`, and the direct kqueue source tests) cannot import sibling source files outside their module root. Those paths either use their existing `varuna` module dependency or direct `std.Io.Timestamp` calls.
- The kqueue backend deadline helper is intentionally backend-internal timekeeping, so it now reads `.awake` directly instead of routing through `runtime.Clock`.

## Verification

- `nix develop --command zig fmt build.zig src tests`
- `nix develop --command zig build --summary failures`
- `nix develop --command zig build test --summary failures`
- Searched for the removed module name across the repository; no active references remain.
- `git diff --check -- . ':(exclude)reference-codebases/**'`

## Key references

- `build.zig:93`
- `src/runtime/clock.zig:53`
- `src/bench/main.zig:5`
- `src/io/kqueue_posix_io.zig:1186`
- `src/io/kqueue_mmap_io.zig:1215`
