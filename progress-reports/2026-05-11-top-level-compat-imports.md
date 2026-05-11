# Top-level compat imports

## What changed

- Lifted inline imports of `fs_compat`, `net_compat`, `posix_compat`, `sync_compat`, `thread_compat`, and `time_compat` to file-scope aliases across `src/` and `tests/`.
- Kept call sites on the existing compatibility module names so this is a mechanical cleanup before removing individual shims.
- Resolved a local name collision in `src/perf/workloads.zig` by naming the imported thread shim `thread_compat`.

## What was learned

- The only compile issue from the mechanical rewrite was import alias shadowing an existing loop capture named `thread`; the top-level import rule is otherwise compatible with the current Zig 0.16 tree.
- The change keeps remaining shim removal easier to review because `@import("time_compat")` is now discoverable from file scope.

## Verification

- `nix develop --command zig fmt src tests`
- `nix develop --command zig build --summary failures`
- `nix develop --command zig build test --summary failures`

## Key references

- `src/main.zig:5`
- `src/daemon/torrent_session.zig:2`
- `src/io/http_executor.zig:2`
- `src/perf/workloads.zig:2`
