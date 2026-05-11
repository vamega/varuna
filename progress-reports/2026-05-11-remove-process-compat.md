# Remove Process Compatibility Module

## What changed

- Removed `src/runtime/process_compat.zig` and its `build.zig` module wiring.
- Updated executable entry points to call Zig 0.16 process startup APIs directly:
  - `init.args.toSlice(...)` for argv
  - `init.environ.createMap(...)` for automation environment capture
- Moved the TLS CA-path environment lookup into `src/io/tls.zig` as a tiny local helper instead of importing a project-level process adapter.

## What was learned

- `process_compat` was not carrying much architectural value. Its argument conversion was local startup glue, and its environment-map wrapper maps cleanly to Zig 0.16 APIs.

## Remaining follow-up

- The remaining compatibility modules are larger and touch core data shapes or IO-oriented APIs. `net_compat` and `posix_compat` should be handled separately.

## Verification

- `nix develop --command zig fmt build.zig src/main.zig src/automation/main.zig src/automation/shell.zig src/ctl/main.zig src/tools/main.zig src/perf/main.zig src/io/tls.zig`
- `nix develop --command zig build test-ctl --summary failures`
- `nix develop --command zig build --summary failures`
- `nix develop --command zig build -Dtls=none --summary failures`

## Key references

- `build.zig`
- `src/main.zig`
- `src/automation/main.zig`
- `src/automation/shell.zig`
- `src/ctl/main.zig`
- `src/tools/main.zig`
- `src/perf/main.zig`
- `src/io/tls.zig`
