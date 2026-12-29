# Fast Edit-Compile-Test Loop and 5-Tier Test Hierarchy

## What Changed and Why

An audit of 46 historical Varuna agent sessions (5,011 tool calls, 10.7 hours of shell wall time) and today's 88.3 GB Zig cache revealed that ~80% of agent wait time came from four structural bottlenecks rather than formal verification:

1. **Global Zig cache thrashing & per-worktree cache contention (`flake.nix`, `src/automation/main.zig`)**:
   - Multiple `/nix/store/*-zig-0.17.1` store paths from divergent `flake.lock` revisions mapped Zig 0.17's `maker` build runner to the same manifest in `~/.cache/zig/h/`, causing **118–207 s** lock-thrash stalls on cached no-op builds. `flake.nix` now shards `ZIG_GLOBAL_CACHE_DIR` by Zig's Nix store basename while symlinking `p/` to `~/.cache/zig/p` so downloaded packages stay shared.
   - Cross-worktree `ZIG_LOCAL_CACHE_DIR` sharing produced **0% compile hits** across different checkout paths while adding lock contention and midnight cold wipes. `flake.nix` now leaves `ZIG_LOCAL_CACHE_DIR` unset (per-worktree `.zig-cache`), and `setup-worktree` creates a real per-worktree `.zig-cache` and borrows non-shallow submodule objects locally via `--reference` (`vendor/boringssl` init drops from >120 s to ~1 s).

2. **Prebuilt / system C libraries on both Nix and Mise (`flake.nix`, `build.zig`, `build/prebuilt_deps.zig`, `mise.toml`)**:
   - Extracted `llhttp` into a single `b.addLibrary` (collapsing 479 `llhttp.o` copies/day to 1) and added `-Dllhttp=system|bundled` (`VARUNA_DEBUG_LLHTTP`) and `VARUNA_DEBUG_CARES`.
   - Added `pkgs.llhttp` (9.5.0) and a custom `varuna-sim-cares` Nix derivation (`VARUNA_SIM_CARES_PREFIX` / `-Dsim-cares-prefix`) in `flake.nix` so native Nix debug builds compile zero C libraries, including `varuna-sim-daemon`.
   - Added `zig build prebuild-deps` (`mise run deps`) to compile pinned static archives (`boringssl`, `llhttp`, `cares`, `sim_cares`) once into a content-keyed `~/.cache/varuna-deps/<key>/` directory for Mise / macOS / non-Nix Linux worktrees. Release, cross, and `-Ddist-build` builds ignore dev defaults and stay 100% bundled.

3. **Tiered inner-loop tests, deduplicated `compile-all`/`check-all`, and `info_v2` Sema fix (`build.zig`, `build/compile_all.zig`, `build/properties.zig`, `tests/metadata_utp_test.zig`)**:
   - Added `test-unit` (`src/`), `test-int` (`tests/all.zig`), and `test-fast`; made `zig build test -Dtest-filter=...` skip `varuna-sim-daemon`, `mutants --check`, and unrelated binaries; removed the empty 0-test `daemon_tests` (`src/main.zig`).
   - Deduplicated `build/compile_all.zig` (skipping direct `tests/*_test.zig` binaries already covered by `tests/all.zig` and duplicate filtered copies), cutting `compile-all -Dtui=harness` from **92 → 22 targets** and `check-all` from **86 → 15 targets**.
   - Replaced quadratic comptime string concatenation in `tests/metadata_utp_test.zig:25-31` (`info_v2`, which burned 8.6 s of single-threaded Sema and 349 MB RSS) with a fixed comptime buffer.

4. **Parallel `--listen=-` test runner, runtime filtering, fast `test-mutants`, and parallel formal verification (`src/automation/run_tests.zig`, `src/automation/test_binary.zig`, `src/automation/mutants.zig`, `src/automation/formal.zig`, `src/automation/verify.zig`)**:
   - Added `varuna-automation run-tests` speaking Zig's `--listen=-` protocol with work-stealing workers and LPT (longest-first) priority ordering, wired into unfiltered `test`, `test-unit`, `test-int`, `test-fast`, `test-properties`, and zero-recompile runtime-filtered steps `test-rt`, `test-unit-rt`, `test-int-rt`.
   - Upgraded `test-mutants`: worktree-local `zig-out/.mutants/` scratch/lock, lazy per-binary `base` builds, warm persistent worker caches for focused runs, `--hint <substr>`, `--clean`, and filename-stem heuristics.
   - Parallelized `verify-tla` (4 concurrent TLC JVMs) and `verify-z3` (all 5 Z3 scripts concurrently), skipped duplicate `test-properties` inside `verify`'s `test` step (`-Dskip-properties=true`), and raised `verify` default `JOBS` cap from 3 to 4.

5. **Isolated Ghostty PTY harness and slow-test cleanups (`tui-harness/build.zig`, `build/tui.zig`, `build.zig.zon`, `src/io/dns_cares.zig`, `src/rpc/server.zig`, `src/daemon/main_loop.zig`, `tests/magnet_test.zig`, `tests/dht_many_torrents_test.zig`)**:
   - Removed `.ghostty` from root `build.zig.zon` into `tui-harness/build.zig.zon` (keeping implementation under `src/tui/harness/` and `zig-pkg/` outside `src/`), dropping root `configurer` from 55 MB → 34 MB (0.93 s rebuild).
   - Replaced fixed idle waits in `dns_cares.zig`, `rpc/server.zig`, and `magnet_test.zig` (via `MainLoopOf.idle_timeout_ms`, default 100 ms unchanged in production), memoized `Network.closestTo` in `dht_many_torrents_test.zig`, and ran its `{ 20, 200 }` cases via `side_by_side`.

## Measured Before vs After (x86_64-linux, 12 cores)

| Check / Loop | Before | After | Speedup |
|---|---:|---:|---:|
| Cached no-op `zig build` (divergent Zig Nix store paths) | 118–207 s | **0.17 s** | **~700×** |
| `zig build test -Dtest-filter="PeerStore"` | 28.6–164 s | **0.49 s** | **58×+** |
| Zero-recompile runtime filter (`zig build test-unit-rt -- bencode`) | 21–54 s (+51–187 MB) | **0.26 s (+0 MB)** | **80×+** |
| `zig build check-all` (deduplicated) | 35–75 s (86 targets) | **6.48 s** (15 targets) | **5.5×+** |
| `zig build test-unit` (1,555 `src/` unit tests) | 35.9 s | **5.9–6.8 s** | **5.3–6.1×** |
| `zig build test-int` (1,041 `tests/all.zig` tests) | 261.8 s | **35.8 s** | **7.3×** |
| `zig build test-properties` (100 cases / 2000 in `verify`) | 40.4 s / 63.5 s | **12.9 s / 22.5 s** | **2.8–3.1×** |
| Full `zig build test` (all suites + 29×2 sim-daemon) | 252–464 s | **65–76 s** | **3.3–7.1×** |
| `zig build test-mutants -- <1 mutant>` (cold / warm) | 62.8 s / 25.6 s | **11.3 s / 2.57 s** | **5.6–10×** |
| `zig build test-mutants -- --hint importer_test <new>` | 140.7 s | **14.8 s** cold / ~3 s warm | **9.5–43×** |
| `zig build verify-tla` / `verify-z3` (`.#formal`) | 162.3 s / 230.5 s | **6.66 s / 14.01 s** | **16–24×** |
| `zig build verify` (`.#performance-tools`, 38 checks) | 495–576 s | **189–245 s** | **2.2–3.0×** |

## What Was Learned

- Zig 0.17.1 on `x86_64-linux` Debug already defaults to the self-hosted backend (`.use_llvm = false`), which is 5.5–12.5× faster than LLVM; `zig build --watch -fincremental` cuts daemon and `tests.all` edit rebuilds to 0.16–0.25 s with ~0 MB cache growth.
- Putting a subpackage manifest (`build.zig.zon`) inside `src/` caused `zig fmt --check src` to fail on unpacked third-party files under `zig-pkg/`; placing only the 2-file manifest in top-level `tui-harness/` keeps `src/` clean.
- All 4 spot-checked mutants caught by `magnet_test` and `dht_many_torrents_test` (`dead-tracker-holds-up-the-stop`, `pause-without-goodbye`, `dht-few-searches-at-high-speed`, `dht-peerless-torrents-always-first`) remained 4/4 caught after the speedups.

## Key Code References

- `flake.nix:33-112` — `varuna-sim-cares` derivation, `pkgs.llhttp`, `VARUNA_DEBUG_*`, sharded `ZIG_GLOBAL_CACHE_DIR`
- `build/prebuilt_deps.zig:1-310` — content-keyed prebuilt C library cache and `prebuild-deps` step
- `build.zig:74-245`, `387-550` — system/prebuilt C deps, tiered `test-unit`/`test-int`/`test-fast`/`test-rt`, filter-aware `test_step`
- `build/compile_all.zig:1-95` — deduplicated `compile-all` / `check-all`
- `src/automation/run_tests.zig:1-310` — parallel `--listen=-` LPT work-stealing & runtime filter runner
- `src/automation/mutants.zig:46-260`, `882-995` — lazy base builds, warm worker caches, `zig-out/.mutants/` lock, `--hint`
- `src/automation/formal.zig:79-245` — concurrent `runTla` and `runZ3`
- `tui-harness/build.zig`, `tui-harness/build.zig.zon`, `build/tui.zig` — isolated Ghostty PTY harness package
- `AGENTS.md` — 5-tier test hierarchy and change-scope matrix

## Wave 2 Follow-Up (`821e9525..bfe0efa4`)

After a 2-round adversarial review and trace-replay analysis of the 189 s `verify` run, a second wave landed 13 scoped commits across unit/integration/property tests, the `verify` scheduler, cache normalization, and live-daemon E2E harnesses:

1. **Unit, integration, and property test speedups**:
   - `src/io/utp_handler.zig`, `src/storage/move_job.zig`, `src/io/event_loop.zig`, `src/io/peer_handler.zig`: pinned MSE seed (`90` + `0x13` assertion), parallelized `move_job` 16-case fault matrix with per-case leak-checking `SafeAllocator` + small `SimIO`, and added `EventLoop.initBareWithIOCapacity` + parallelized 268-cut handshake test. `test-unit` dropped **5.9–6.8 s → 3.7–4.0 s**.
   - `tests/sim_mse_handshake_test.zig`, `tests/magnet_test.zig`, `tests/dht_many_torrents_test.zig`: pinned MSE prefix seed (`97`), lowered secondary uTP seed `submitTimeout` waits (100 ms → 5 ms with preserved elapsed budget), precomputed immutable 3,000 × 26-byte DHT compact nodes, and replaced bit-by-bit `nodesNear` with byte-oriented `prefixBounds` (verified bit-equivalent across `0..=160` bits).
   - `tests/properties/harness.zig`, `tests/properties/fragments.zig`: kept `checkSlow` unchanged across all 9 other call sites (which catch mutants) and added encryption-only `checkVerySlow` (`@min(options.cases, @max(20, options.cases / 50))` → 20/40/100 cases for `test`/`quick`/`full`). `test-properties` dropped **17.1 s → 5.9 s** (100 cases) and **24.6 s → 12.9 s** (2,000 cases in `verify`).

2. **Scheduler, telemetry, composable escalation, and cache normalization**:
   - `src/automation/run_tests.zig`: monotonic `.awake` per-test timing into contention-free `durations_ms`, `--slowest N` (default 5 on unfiltered runs), optional `--warn-slow-ms` / `VARUNA_WARN_SLOW_MS` (warnings only, never hard-failing on wall time), and `arch`/`jobs`/`seed` summary line.
   - `src/automation/checks.zig`, `src/automation/verify.zig`: two-class mutex+condvar scheduler (`jobs = @min(6, @max(2, cores / 2))`, `max_cpu_heavy = @min(3, @max(1, cores / 4))`, zero head-of-line blocking for lightweight checks) + LPT ordering starting `bind-*` scenarios at `t = 0` alongside `test`.
   - `build.zig`, `src/automation/verify.zig`, `AGENTS.md`: added `test-extra` (`test = test-fast + test-extra` when unfiltered, same 7 `test-binaries`), orthogonal positive `verify -- --group core|types|e2e|formal` (`--group types` runs in **19 s** warm), stricter `verify -- --check-steps` (`Check.covers`, duplicate/stale checks, `.ghostty` guard), and top-of-`AGENTS.md` Quick Verification Ladder.
   - `build.zig`, `flake.nix`, `src/automation/swarm_scenarios.zig`: content-addressed `translateHeader` via `b.addWriteFiles()` (`varuna-<name>.h` + `@embedFile`), exact `-rpath $out/lib` strip from `NIX_LDFLAGS` (keeping per-worktree `.zig-cache` default with `VARUNA_SHARED_ZIG_CACHE=1` opt-in), and `limits` split into parallel `limits-upload` + `limits-download` subprocesses (preserving `limits` alias; **32 s → 15 s** wall).

3. **Live-daemon E2E harnesses**:
   - `src/automation/wire_probe.zig`: phase timing showed 35.7 s of 37.7 s in `reused-slot` was Nagle + delayed ACK across 8×17-byte writes; enabling `TCP_NODELAY` + a single 136-byte write while alternating 8-distinct-piece and same-piece rounds (repairing stale-read coverage around `seed_handler.zig:297-319` coalescing) cut `reused-slot` **38.5–43.9 s → 1.3–3.3 s**.
   - `src/automation/harness.zig`, `src/automation/main.zig`: adaptive completion polling (50–250 ms), explicit `deleteAllTorrents` completion barrier before `clearDir`, checked `/_reset` response, and poll-based accounting check cut `test-web-seed-e2e` **25.8 s → 9.6–9.8 s** solo (**14.2 s** under full `verify` load).
   - `src/automation/api_compat.zig`, `scripts/api_compat_client.py`: precomputed test PBKDF2 hash (-1.6 s), 30 ms `wait_for` polling, `HarnessTimeout` (aborting instead of comparing identical timeouts), per-hash tracker announce counts, exact `synced()` field predicates (fixing a silent `KeyError` bug in `change ratio, in sync`), and replaced redundant `settled()` waits. `test-api-compat` dropped **53.8 s → 38.0–40.4 s** with 0 new `accepted` entries.

### Wave 2 Measured Summary (x86_64-linux, 12 cores)

| Check / Loop | Pre-Wave 1 | Post-Wave 1 | Post-Wave 2 | Total Speedup |
|---|---:|---:|---:|---:|
| `zig build test-unit` (1,558 tests) | 35.9 s | 5.9–6.8 s | **3.7–4.0 s** | **~9×** |
| `zig build test-fast` (2,622 tests) | ~298 s | ~42 s | **41–45 s** (37.1 s `tests.all`) | **~6.9×** |
| `zig build test-properties` (100 / 2,000 cases) | 40.4 s / 63.5 s | 12.9 s / 22.5 s | **5.9 s / 12.9 s** | **5.0–6.8×** |
| `test-scenarios -- reused-slot` | 43.9 s | 43.9 s | **1.3–3.3 s** | **13–33×** |
| `test-scenarios -- limits` | 32.1 s | 32.1 s | **15.0 s** (14.5 + 14.7 s parallel) | **2.1×** |
| `zig build test-web-seed-e2e` | 25.8 s | 25.8 s | **9.6–9.8 s** solo (14.2 s loaded) | **2.7×** |
| `zig build test-api-compat` | 53.8 s | 48.8–53.8 s | **38.0–40.4 s** | **1.4×** |
| `zig build verify -- --group types` (warm) | — | — | **19 s** (6 checks) | new |
| `zig build verify` (`.#performance-tools`, 38 checks) | 495–576 s | 189–245 s | **72–82 s** warm (**111 s** cold `programs`) | **6.0–7.9×** |

### Store-Writer Wakeup & Overlapping `test-api-compat`
- Investigation of Worker 4's one-off 21.79 s `files are gone` timeout falsified a persistent SQLite `fsync` regression on `/tmp` (LUKS+LVM+ext4 NVMe measured `p50=1.5–2.3 ms`, `p99=11.2 ms`, `max=304.6 ms` during full `verify`, and `max=443.8 ms` under a 16-thread ext4 `fsync`+file-create storm).
- Fixed three real delete/move latency gaps without weakening `PRAGMA synchronous=FULL` crash safety:
  - `src/storage/torrent_store_writer.zig`: added `setWaker`/`clearWaker`/`hasWaker`, wakes the attached backend waker on `settle()` outside the mutex, and logs `slow resume DB commit` warnings when `apply()` exceeds `slow_commit_warn_ms` (default 2,000 ms, elided in `sim-daemon`).
  - `src/daemon/session_manager.zig`: lazily attaches cross-thread backend wakers (`IO != SimIO`) to `store_writer` (cleared before `destroy()`), and ticks newly started `DeleteJob`s immediately in `tickDeleteJobs()`.
  - `src/storage/delete_job.zig`: advances non-I/O stage transitions (`stat_padding` → `prepare_cleanup_root` → `open_dir` / `done`) in the same tick instead of yielding to extra 100 ms idle timeouts.
  - Result: `the folder is gone` dropped **274–398 ms → 32 ms**, `files are gone` **121–213 ms → 0 ms**, `moved` **68–88 ms → 34 ms**.
- With those fixes in place, `test-api-compat` passed **6/6** full loaded `verify` overlap runs (`37.5–42.4 s`, 0 unexpected diffs, 0 timeouts), so `.alone = true` was removed in `src/automation/verify.zig` and `test-api-compat` scheduled early via LPT — cutting warm `zig build verify` from **140 s → 72–82 s** (matching the 75.8 s trace-replay prediction).
- Unrelated pre-existing flake noticed during the 6-run gate: `bind-webapi` hit `WrongWarnings` once (`src/automation/bind_settings.zig:680`) because it checked `daemon.stderr.log` before async `io_uring` log writes flushed on daemon stop (all expected warning lines appeared in `daemon.stderr.log` once stopped).
