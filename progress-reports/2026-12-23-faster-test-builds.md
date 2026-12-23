# Faster Test Builds

## What Changed

- `zig build test` builds all of `tests/` as one program (`tests/all.zig`). Before, each file was its own program, and each compiled varuna again.
- `-Dtest-filter="part of a name"` builds and runs only matching tests.
- RPC tests wait for the client socket (`tests/rpc_poll.zig`) instead of sleeping for a fixed time.
- The multi-source test uses a 2 MiB piece, hashed once. Most of its time was SHA-1 in Debug mode.
- Three simulation tests used real hasher threads with a fixed tick budget, so they failed on a fast x86_64 machine. They now hash on the test thread.
- In the Nix shells, debug builds link the prebuilt BoringSSL instead of compiling `vendor/boringssl`. Release and cross builds are unchanged.
- In the Nix shells, all checkouts share one Zig cache per day under `~/.cache/varuna-zig`, and caches older than yesterday are deleted.
- `tracker`, `setup-worktree`, and `validate-strace` no longer build the daemon.

## Measurements

aarch64, 2 cores, `-j1`:

| | Before | After |
|---|---|---|
| Clean build and full suite | 822 s | 96 s (345 s with the vendored BoringSSL) |
| After an edit in `src/`, full suite | about 520 s (458 s compile + 61 s run, from the clean run) | 88 s |
| After an edit, one filtered test | not measured | 24 s |
| After an edit, `test-safety` | not measured | 4 s |
| Peak memory | 878 MB | 999 MB |

x86_64, after an edit, full suite: 173 s to 37 s of CPU time, and about 2 GB to 0.7 GB peak. Wall time only fell from 29 s to 26 s, because that machine already built the programs in parallel and one program runs its tests in sequence.

## What Was Learned

- Zig reuses results between identical trees at different paths: with a shared cache, the second checkout took under 1 s instead of 25 s (x86_64). The vendored BoringSSL was not reused that way.
- Zig never deletes cache entries. The main checkout had grown to 18 GB, mostly 756 old test programs.
- Deleting only some of a cache's `o/` directories breaks the next build. Deleting the whole cache is safe.
- Zig 0.17 caches the result of `build.zig` and does not notice changed environment variables. `Graph.poisonCache` makes it run every time, which costs about 30 ms.
- After a cache hit, a stack trace can show source paths from the checkout that built the program first.
- Zig 0.17.1 with `-fno-llvm` on aarch64 uses memory without limit, even for an empty program.
- One test binary needs about 150 MB, so several can run at once; the compiler is what needs memory.

## Follow-Up

- The slowest tests left are the MSE 32-seed sweep (4 s on x86_64) and the multi-source tests (2.5 s each).
- Outside the Nix shells (mise, macOS), neither the prebuilt BoringSSL nor the shared cache is set up.

## Key References

- `tests/all.zig`, `tests/rpc_poll.zig`
- `build.zig` - `defaultTlsBackend`, test filter and combined program
- `flake.nix` - `sharedZigCache`, `VARUNA_DEBUG_TLS`
