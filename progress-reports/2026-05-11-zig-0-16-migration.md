# Zig 0.16 Migration

## What changed

- Moved the pinned toolchain to Zig 0.16.0 in `mise.toml`, `flake.nix`, `build.zig.zon`, and `AGENTS.md`.
- Updated the TOML dependency to the current upstream `main` package hash.
- Added narrow compatibility modules for stdlib API churn while keeping Varuna's existing IO abstraction:
  - `src/net/std_net_compat.zig`
  - `src/runtime/fs_compat.zig`
  - `src/runtime/posix_compat.zig`
  - `src/runtime/process_compat.zig`
  - `src/runtime/sync_compat.zig`
  - `src/runtime/thread_compat.zig`
  - `src/runtime/time_compat.zig`
- Migrated executable entry points to Zig 0.16 `std.process.Init.Minimal` startup context.
- Replaced BoringSSL `@cImport` in `src/io/tls.zig` with explicit extern declarations for the small TLS API surface Varuna uses.
- Updated affected code for Zig 0.16 stdlib changes: ArrayList initialization, enum conversion, fuzz callbacks, `std.crypto.random`, filesystem/process APIs, signal types, `PROT` flags, and writer APIs.

## What was learned

- Zig 0.16's new `std.Io` reaches a lot of stdlib surfaces, but Varuna does not need to migrate daemon networking or disk IO to it. The compatibility shims let command-line tools, tests, and one-time setup code bridge stdlib changes while daemon IO continues through Varuna's event-loop contract.
- Translating BoringSSL headers under Zig 0.16 trips over macro-expanded pragma handling in stack declarations. Manual externs are smaller and more stable for the current TLS usage.
- `zig fmt .` walks initialized `reference-codebases/` submodules. Those formatter-only changes were reverted; future formatting should target Varuna-owned paths.

## Remaining follow-up

- Old historical notes in `STATUS.md` still mention Zig 0.15.2 where they describe past incidents; those were left unchanged because they are historical context.
- Watch Zig 0.16 package-cache behavior. Local `zig-pkg/` output is now ignored alongside `.zig-cache/`.

## Verification

- `nix develop --command zig version` -> `0.16.0`
- `nix develop --command zig build test --summary failures`
- `nix develop --command zig build test -Dtls=none --summary failures`
- `nix develop --command zig fmt .`
- `nix develop --command zig build --summary failures`

## Key references

- `build.zig` - shared compatibility imports and build wiring.
- `build.zig.zon` - Zig 0.16 minimum version and TOML dependency hash.
- `src/runtime/process_compat.zig` - Zig 0.16 process startup bridge.
- `src/runtime/fs_compat.zig` - old-shape filesystem facade over `std.Io`.
- `src/io/tls.zig` - manual BoringSSL extern surface.
- `src/io/signal.zig` - Zig 0.16 signal enum handling.
