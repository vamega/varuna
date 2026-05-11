# Top-level compat imports

## What changed

- Lifted inline imports of the filesystem, networking, POSIX, sync, thread, and time compatibility modules to file-scope aliases across `src/` and `tests/`.
- Kept call sites on the existing compatibility module names so this is a mechanical cleanup before removing individual shims.
- Resolved a local name collision in `src/perf/workloads.zig` by naming the imported thread shim `thread_compat`.

## What was learned

- The only compile issue from the mechanical rewrite was import alias shadowing an existing loop capture named `thread`; the top-level import rule is otherwise compatible with the current Zig 0.16 tree.
- The change kept the remaining time-shim removal easy to review because every active import was discoverable from file scope before the follow-up removal.

## Verification

- `nix develop --command zig fmt src tests`
- `nix develop --command zig build --summary failures`
- `nix develop --command zig build test --summary failures`

## Key references

- `src/main.zig:5`
- `src/daemon/torrent_session.zig:2`
- `src/io/http_executor.zig:2`
- `src/perf/workloads.zig:2`
