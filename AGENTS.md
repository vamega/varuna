# Repository Guidelines

## Quick Verification Ladder

| Goal | Command |
|---|---|
| Single unit test | `zig build test-unit -Dtest-filter="..."` |
| Single integration test | `zig build test-int -Dtest-filter="..."` |
| Multiple filters on built binaries | `zig build test-rt -- "..."` |
| Both primary suites | `zig build test-fast` |
| Escalate to full local suite without re-running `test-fast` | `zig build test-extra` (or `zig build test` directly) |
| Escalate to cross-config types / E2E / formal without re-running `test` | `zig build verify -- --group types`, `--group e2e`, `--group formal` |
| Full handover gate | `zig build verify` |
| New regression mutant | `zig build test-mutants -- --hint <substr> <name>` |

Notes: `zig build test -Dtest-filter=...` is incomplete (it skips `test-extra`: properties, `sim-daemon`, `ctl`, `automation`, `kqueue`, `mutants --check`); `test-properties` requires `nix develop`; optional checks (`qbittorrent-nox`, `strace`, formal provers) skip when their tools are absent from `PATH`; keep a per-worktree `.zig-cache/`; never use `-fno-llvm` on `aarch64`. See [Test hierarchy](#test-hierarchy-pick-the-smallest-tier-that-proves-your-change) below for the full scope matrix.

## Current Layout
Keep implementation under `src/`. The current major subsystems are:
- `src/daemon/` - session orchestration, torrent lifecycle, queueing, relocation
- `src/io/` - io_uring event loop, peer handlers, protocol I/O, HTTP client, sockets, async recheck, async metadata fetch
- `src/torrent/` - metainfo parsing, piece tracking, layouts, torrent state, creation
- `src/storage/` - piece storage, verification, state persistence (state_db.zig), disk integrity
- `src/net/` - peer helpers, web seeds, metadata fetch, PEX, uTP
- `src/tracker/` - HTTP/UDP tracker announce and scrape behavior
- `src/dht/` - DHT engine, lookups, KRPC, routing, persistence
- `src/rpc/` - qBittorrent-compatible WebAPI handlers, sync state, auth, HTTP server
- `src/crypto/` - MSE, hashing helpers, RC4, crypto backends
- `src/runtime/` - runtime/kernel probing and startup gating
- `src/sim/` - simulator, virtual peers, deterministic I/O backend for simulation-first tests
- `src/ctl/` - `varuna-ctl` daemon control CLI and the shared URL target parser (`target.zig`) used by `varuna-ctl` and `varuna-tui`
- `src/tui/` - `varuna-tui` terminal client: state (`model.zig`), drawing (`render.zig`), network (`net.zig`), and the harness that shows and tests its screens (`harness/`)
- `src/tools/` - `varuna-tools` (torrent create / inspect / verify, offline qBittorrent and rTorrent collection import dry-run and explicit resume DB apply)
- `src/version.zig` - canonical version from `build.zig.zon` (peer ID prefix, HTTP `User-Agent`, BEP 10 client string, and CLI `--version`)
- `src/bench/` - CPU microbenchmarks (parser, bencode, SHA-1, metainfo) wired through `zig build bench`
- `src/perf/` - benchmarks and profiling helpers exposed through `build.zig`
- `src/automation/` - Zig-based repository automation and harnesses that replace ad hoc shell scripting; intentionally isolated from daemon/core modules

Keep reusable fixtures in `testdata/`. Keep profiling helpers in `perf/` or `src/automation/`.

Read these first when orienting:
- [STYLE.md](STYLE.md) - coding style, design goals, IO abstraction model, simulation-first testing philosophy
- [STATUS.md](STATUS.md) - current implementation state, completed work, known issues, next work
- [progress-reports/2026-04-06-codebase-review.md](progress-reports/2026-04-06-codebase-review.md) - subsystem inventory and review notes
- [docs/api-compatibility.md](docs/api-compatibility.md) - qBittorrent WebAPI compatibility status
- [docs/macos-development.md](docs/macos-development.md) - native macOS toolchain, worktree setup, and kqueue integration checks
- [docs/native-api.md](docs/native-api.md) - transport-neutral use cases, file safety and resource diagnostics for future clients
- [docs/dht-bep52-plan.md](docs/dht-bep52-plan.md) - remaining BEP 52 creation work and longer-range DHT follow-up
- [Collection import Phase 1](progress-reports/2026-12-28-collection-importer-phase1.md) - `varuna-tools import` offline dry-run inspector for qBittorrent and rTorrent
- [Collection import Phase 2](progress-reports/2026-12-28-collection-importer-phase2.md) - explicit offline `resume.db` apply, stopped-by-default state, stat-only revalidation and idempotency

Keep [DECISIONS.md](DECISIONS.md), [STATUS.md](STATUS.md), and [perf/README.md](perf/README.md) current. If new markdown is needed for plans, risks, workflows, or compatibility notes, add it in the right location and link it from `AGENTS.md` and the most relevant existing doc.

## Progress Reports
After meaningful work, add a short file under `progress-reports/` named like `2026-03-27-connect-sqe-dangling-pointer.md` with:
- what changed and why
- what was learned
- remaining issues or follow-up
- key code references (`file:line`)

These reports are institutional memory. Keep them concise but specific.

## Build And Test
Use Zig stable only: `0.17.1` or the latest stable release, never nightly.

Use `mise` for pinned tools in `mise.toml`:
- run `mise trust` in new checkouts/worktrees before `mise exec`
- run `mise install` to install pinned tools

Required local setup:
- SQLite dev package: `libsqlite3-dev` on Ubuntu/Debian
- c-ares dev package (`libc-ares-dev`) for `-Dcares=system` with the Linux resolver
- BoringSSL package when using `-Dtls=system_boringssl`; otherwise initialize `vendor/boringssl`
- Nix default dev shell (`nix develop`) includes the normal build/test harness tools: SQLite, c-ares, BoringSSL, liburing, opentracker, Python, curl, diffutils (`cmp`), zip, pkg-config, and git
- Nix terminal client dev shell (`nix develop .#tui`) adds `rsvg-convert` and fonts for pictures of `varuna-tui`
- Nix performance dev shell (`nix develop .#performance-tools`) adds `strace`, Linux `perf`, and `qbittorrent-nox` for profiling and public-swarm parity checks
- Nix formal verification dev shell (`nix develop .#formal`) adds `lean4`, `tlaplus` (`tlc`), `z3`, Python `z3-solver`, and `valgrind` for `zig build verify-lean`, `zig build verify-tla`, `zig build verify-z3`, and `zig build test-valgrind` (see [formal/README.md](formal/README.md))
- local Linux/io_uring docs for substantial kernel work: `man-db`, `manpages`, `manpages-dev`, `manpages-posix`, `manpages-posix-dev`, `liburing-dev`
- git submodules initialized with `git submodule update --init`
- `vendor/boringssl` and `vendor/c-ares` initialized for default bundled builds, or use the system-link build flags (`-Dtls=system_boringssl -Dcares=system -Dllhttp=system -Dsqlite=system`) or `mise run deps` (`zig build prebuild-deps`)
- the whole-daemon simulator (`varuna-sim-daemon`) uses a custom c-ares build with virtual clock/random hooks; `nix develop` provides a prebuilt `/nix/store` copy via `VARUNA_SIM_CARES_PREFIX` and `zig build prebuild-deps` prebuilds it for Mise/non-Nix Linux
- do not add checked-in `libsqlite3.so` symlinks; use system SQLite from the distro/Nix dev shell or pass Zig `--search-prefix`

### Build speed and disk use

Build inside `nix develop` (or with `mise run deps` on macOS / non-Nix hosts). The Nix dev shells set these variables:
- `VARUNA_DEBUG_TLS=system_boringssl`, `VARUNA_DEBUG_CARES=system`, `VARUNA_DEBUG_LLHTTP=system`, `VARUNA_SIM_CARES_PREFIX=/nix/store/...`: native debug builds link prebuilt dev-shell C libraries instead of compiling `vendor/boringssl`, `vendor/c-ares`, `sim_cares`, and `llhttp` in every worktree. Release, cross, and `-Ddist-build` builds ignore these and always compile the pinned bundled copies. Pass `-Dtls=boringssl -Dcares=bundled -Dllhttp=bundled` to test bundled builds in debug mode.
- `ZIG_GLOBAL_CACHE_DIR=~/.cache/varuna-zig-global/<zig-store-dir>` (with `p/` symlinked to `~/.cache/zig/p`): shards Zig's internal `maker`/`translate-c` cache per Zig Nix store path so concurrent worktrees never lock-thrash, while sharing immutable downloaded packages in `p/`. **Do not run `nix flake update` inside feature worktrees** unless explicitly updating dependencies.
- `ZIG_LOCAL_CACHE_DIR` is intentionally left unset so each worktree keeps its own persistent `.zig-cache/` (avoiding cross-worktree lock contention and midnight cold wipes).
- On Mise (macOS / non-Nix Linux), run `mise run deps` (`zig build prebuild-deps`) once per machine/submodule update to populate the content-keyed `~/.cache/varuna-deps/<key>/` static archive cache (`VARUNA_PREBUILT_DEPS`).

To work faster:
- use `zig build test-unit -Dtest-filter="part of a name"` (~0.5 s) for `src/` inline tests, or `zig build test-int -Dtest-filter="part of a name"` (~0.7 s) for `tests/all.zig`
- use `zig build test-rt -- <substr>...` (or `test-unit-rt` / `test-int-rt`) (~0.25 s, 0 MB cache growth) when running several different filter queries against an already-built binary without recompiling
- use `zig build --watch -fincremental` on `x86_64` for ~0.2 s edit rebuilds with ~0 MB cache growth during tight iteration
- pass `-Dtest-jobs=N` (or `VARUNA_TEST_JOBS=N`) to control parallel `--listen=-` test workers (default: up to 8)
- pass `-j1` on small machines; one compile of the test program needs about 0.6–1 GB of memory
- do not use `-fno-llvm` on aarch64; Zig 0.17.1 then uses memory without limit

To check and free space:
- `du -sh .zig-cache zig-out ~/.cache/varuna-zig-global ~/.cache/varuna-deps ~/.cache/zig/p perf/output`
- delete a whole cache directory, never some of its `o/` entries: Zig then fails with `FileNotFound`
- do not delete a cache while another build uses it
- run `zig build test-mutants -- --clean` to remove `zig-out/.mutants/` worker caches
- `perf/output/` keeps downloaded payloads of performance runs; remove runs you no longer need
- when a worktree is finished, remove it with `git worktree remove` to reclaim its `.zig-cache/` and `zig-out/`

### Worktree setup

`git worktree add` does NOT auto-populate submodules — they start empty in the new tree. After creating a worktree, run:

```
zig build setup-worktree -- <worktree-path>
```

That shallow-initializes (`--depth 1`) `vendor/boringssl` and `vendor/c-ares` (borrowing objects locally with `--reference` from non-shallow main submodule stores so `vendor/boringssl` finishes in ~1 s), symlinks `reference-codebases/` from the main checkout (read-only — never modify reference codebases inside a worktree), and creates a real per-worktree `.zig-cache/` directory alongside per-worktree `zig-out/`. It also marks tracked `reference-codebases/*` gitlinks as `skip-worktree` and adds a local exclude for `/reference-codebases`.

Note: `reference-codebases/*` submodules are *registered* in `.gitmodules` but **not** initialized by `zig build setup-worktree` (the command only creates the symlink). In a fresh main checkout they are empty until you run `git submodule update --init reference-codebases/<name>` explicitly. In worktrees, the symlink resolves to the main checkout's reference-codebases tree, so they appear populated only if main has initialized them.

Reference repos under `reference-codebases/`:
- `libtorrent` - arvidn/libtorrent
- `libtorrent-rakshasa` - rakshasa/libtorrent
- `qbittorrent` - qBittorrent
- `rtorrent` - rakshasa/rtorrent
- `vortex` - Nehliin/vortex
- `qui` - autobrr/qui
- `tigerbeetle` - tigerbeetle/tigerbeetle
- `libxev` - mitchellh/libxev
- `zio` - lalinsky/zio

### Test hierarchy (pick the smallest tier that proves your change)

Do not run `zig build verify` on every edit or for isolated changes. Use the tier that matches your change scope:

1. **Tier 0 — Inner loop (0.25–1 s, run on every edit):**
   - `zig build test-unit -Dtest-filter="part of a name"` (`src/` inline tests, ~0.5 s)
   - `zig build test-int -Dtest-filter="part of a name"` (`tests/all.zig`, ~0.7 s)
   - `zig build test-rt -- <substr>...` (or `test-unit-rt` / `test-int-rt`: zero-recompile runtime filter, ~0.25 s, 0 MB cache growth)
2. **Tier 1 — Subsystem sweep (5–20 s, after finishing a logical unit):**
   - `zig build test-unit` (~6 s parallel) plus the relevant focused step (`test-importer`, `test-api`, `test-tui`, `test-ctl`, `test-automation`, `test-sim-daemon`, etc.)
3. **Tier 2 — Pre-commit gate (~60–80 s, default handover gate for scoped changes):**
   - `zig fmt --check build.zig build src tests tui-harness/build.zig tui-harness/build.zig.zon`
   - `zig build test` (parallel work-stealing `src.root` + `tests.all` + `property-tests` + `test-sim-daemon` + `mutants --check`)
   - `zig build check-all` (~6.5 s deduplicated across all unique roots)
   - `zig build test-mutants -- --hint <test_substr> <new_mutant_names...>` (only the mutant(s) added/touched by your change — ~3–15 s; never run all 895 mutants during feature work)
4. **Tier 3 — Integration gate (~3–4 min, required for cross-cutting EventLoop/IO/storage/daemon lifecycle changes and before merging large PRs to `main`):**
   - `zig build verify` (`-- --quick` default, up to 4 concurrent checks, `JOBS=n` overrides; `-- --small` below 4 cores; `-- --full` for release/deep checks). Every new `build.zig` step must be registered in `src/automation/verify.zig` (`zig build verify -- --check-steps`).
5. **Tier 4 — Formal & deep checks (provenance-scoped / on-demand):**
   - Run `zig build verify-lean` / `verify-tla` / `verify-z3` (in `nix develop .#formal`, ~6–15 s each) **only** when changing a Zig file cited by `-- @provenance:` in `formal/lean/Varuna/`, `formal/tla/`, or `formal/z3/` (see [formal/README.md](formal/README.md)).
   - Run `zig build test-valgrind` **only** when changing C FFI bindings (`tls`, `http_parser`, `dns_cares`, `sqlite`).
   - Run `zig build test-api-compat` when changing `src/rpc/` WebAPI endpoints/fields; run `zig build test-syscalls` when adding daemon I/O.

| Change scope | Required before handover |
|---|---|
| Docs / comments only | Verify links and `git diff` (skip builds) |
| Isolated CLI / tool / TUI (`src/ctl`, `src/tools`, `src/tui`) | `zig fmt --check`, Tier 1 + matching E2E (`test-importer`, `test-ctl-e2e`, `test-tui` / `test-tui-pty`), new mutants (`--hint`) |
| Single daemon subsystem (`dht`, `torrent`, `tracker`, `net`) | Tier 2 (`zig fmt --check`, `zig build test`, `zig build check-all`, new mutants) |
| WebAPI (`src/rpc/`) or shared preferences | Tier 2 + `zig build test-api-compat` (+ `test-tui` if fields changed) |
| EventLoop / IO backends / storage / daemon lifecycle | Tier 3 (`zig build verify`) + `zig build test-syscalls` |
| Formal-modeled files or C FFI | Tier 2/3 + matching `.#formal` check (`verify-lean`/`tla`/`z3` or `test-valgrind`) |

Core commands:
- `zig build test-unit` / `zig build test-int` / `zig build test-fast` / `zig build test-extra` - parallel unit, integration, combined primary suites, or the remaining secondary checks of `test` (`test = test-fast + test-extra` when unfiltered; support `-Dtest-filter=...` and `-Dtest-jobs=N`)
- `zig build test-rt -- <substr>...` (`test-unit-rt`, `test-int-rt`) - zero-recompile runtime-filtered test runs via `--listen=-`
- `zig build test` - full parallel test suite (`test-fast` + `test-extra`; `-Dtest-filter=...` runs only filtered `src/` + `tests/all.zig`, skipping `test-extra`)
- `zig build check-all` / `zig build compile-all` - type-check (~6.5 s) or compile every unique program and test root
- `zig build verify` (`-- --small | --quick | --full`, `-- --group core|types|e2e|formal`, `-- --check-steps`)
- `zig build prebuild-deps` (`mise run deps`) - compile pinned C/C++ static libraries once into `$VARUNA_PREBUILT_DEPS` (`~/.cache/varuna-deps`)
- `zig build dist` - [distribution bundles for Linux and macOS](docs/distribution.md)
- `zig build test-scenarios` - harder transfers between daemons (`-- <name>` runs one)
- `zig build test-bind-device` - socket options and [interface recovery on virtual time](progress-reports/2026-12-25-bind-timing.md)
- `zig build test-scenarios -- bind-settings` - [network binding and fresh UDP announces after recovery](progress-reports/2026-12-25-bind-udp-tracker.md). Use `bind-address`, `bind-webapi`, `bind-peers` or [`bind-dns`](progress-reports/2026-12-25-linux-dns-default.md) to run one group.
- `zig build test-qbittorrent` - transfers with a real qBittorrent (`-- <cell>` runs one; needs `nix develop .#performance-tools`)
- `zig build`
- `zig build test-torrent-session`
- `zig build test-importer` - synthetic filesystem/SQLite-only importer tests; does not run daemon or network fixtures
- `zig build bench`
- `zig build test-mutants -- [--hint SUBSTR] [--clean] [NAME...]` - seeds known bugs from `tests/mutants.zon` using lazy per-binary base builds and warm per-worktree worker caches under `zig-out/.mutants/`. Pass `--hint <test_substr>` for newly added mutants (~3–15 s). Commit updates to `tests/mutants-caught-by.tsv`. Not part of `test`, which only checks that entries still fit the source (`mutants --check`)
- `zig build perf-history -- --runs 7` - measures a transfer and idle torrents, and compares with earlier runs on this machine (`perf/README.md`)
- `zig build test-swarm`
- `zig build perf-swarm-backends`
- `zig build perf-real-torrents -- ...`
- `zig build perf-real-torrent-parity -- ...`
- `zig build test-web-seed-e2e`
- `zig build test-properties` (`-Dproperty-cases=N` for more inputs; a failure prints the command that repeats it)
- `zig build sim-daemon -- --seed N` / `--shrink N` (repeat or shorten a failure of the whole-daemon simulation)
- `zig build sim-daemon-long` (new seeds for 10 minutes; run it after changes to sessions, peers or trackers)
- `zig build test-ctl-e2e`
- `zig build test-syscalls`
- `zig build verify-lean` / `zig build verify-tla` / `zig build verify-z3` / `zig build test-valgrind` - formal models (Lean 4, TLA+/TLC, Z3) and C FFI Valgrind memcheck (needs `nix develop .#formal`; see [formal/README.md](formal/README.md))
- `zig build test-api-compat` - compares the WebAPI with a real qBittorrent (needs `nix develop .#performance-tools`)
- `zig build test-magnets` - magnet links with varuna and a real qBittorrent (needs `nix develop .#performance-tools`)
- `zig build test-restart-e2e` - stops and kills real daemons, and checks that their torrents come back
- `zig build validate-strace -- <strace-summary-file>`
- `zig build trace-syscalls -- ...`
- `zig build perf-stat -- ...`
- `zig build perf-record -- ...`
- `zig fmt .`

Run `zig build --help` for the full list — there are 40+ focused test/sim/buggify/parity targets beyond the ones above (e.g. `test-sim-*`, `test-api`, `test-recheck`, `test-event-loop`, `test-bind-device`, `test-swarm`, `soak-test`).

### Terminal client: see it and test it

An agent can look at `varuna-tui` without a terminal:

- `zig build tui-screen -- --keys 'j j d' --size 80x24` prints the screen after these keys. The daemon is an imitation in memory with fixed torrents.
- `--format snapshot` also shows colours and attributes, one letter per cell. `--format png --out FILE` draws a picture; run it in `nix develop .#tui`, then open the file and look at it.
- `--keys` takes keys (`j`, `enter`, `ctrl-r`), `"typed text"`, `paste:"text"`, `resize:80x24`, `wait:"text"`, `gone:"text"` and `shot:NAME`. `zig build tui-screen -- --help` lists everything.
- `--daemon empty|many|offline|silent|login|error` shows other situations.
- `--real 127.0.0.1:8080` starts the real program in a pseudo-terminal and reads its output with Ghostty's emulator. Set `VARUNA_PASSWORD` to sign in, and begin the keys with `wait:"online"`.
- `zig build test-tui` checks the logic and compares whole screens with `tests/tui/snapshots/`. A failure shows the changed rows, columns and styles. After an intended change: `TUI_ACCEPT=1 zig build test-tui`, then read the diff of the snapshots before you commit.
- `zig build test-tui-pty` runs the real program against two daemons and a tracker on the loopback interface, including HTTPS through a path-prefixed reverse proxy and refused untrusted or mismatched certificates.
- `zig build measure-tui -Doptimize=safe -- 10000` reports the time and memory that the real program needs for a long list. `verify -- --full` runs it with two deltas of each kind.
- `zig build build-tui` installs `zig-out/bin/varuna-tui`; `zig build run-tui -- 127.0.0.1:8080` or `-- --ca-file FILE https://host/prefix` runs it.

Press `P` for [server preferences](progress-reports/2026-12-25-tui-server-preferences.md). Use `[` and `]` to switch groups, Enter to stage edits, and `w` to apply them.

Press `x` for [actions on the selected torrent](progress-reports/2026-12-25-tui-torrent-actions.md). Use `n` to rename, `m` to move its data, `e` to export, or `y` to copy its magnet link.

Press `Q` for [queue and seeding controls](progress-reports/2026-12-25-tui-queue-seeding.md) on the current torrent or the marked torrents.
In the focused Trackers tab, use `a`, `e`, and `Delete` to [manage trackers](progress-reports/2026-12-26-tui-tracker-management.md) for the current torrent.

These steps start a second build with `-Dtui=client` (for `varuna-tui`, using only `vaxis` + `uucode`) or `-Dtui=harness` (delegating the Linux Ghostty PTY harness to its isolated `tui-harness/build.zig.zon` package), so ordinary daemon builds never fetch or compile Ghostty's build graph. `zig build test` does not include them. Draw text only through `put` in `render.zig`: it removes escape sequences from names that strangers chose.

Rules:
- do not declare C structs by hand; include their header in `src/c_headers/` and import the translated module (`system_c`, `cares_c`, `boringssl_c`)
- add practical new commands to `build.zig` instead of one-off shell scripts
- avoid adding new shell scripts for repeatable repo automation; add Zig code under `src/automation/` or a focused tool binary instead
- when touching existing shell-driven workflows, prefer migrating them to `src/automation/` and calling them from `build.zig`
- do not rely on direct-file `zig test src/...`; this repo is wired through `build.zig`
- never hardcode a port that a test binds: bind port 0 and read it back, or use `shell.envPortOrFree` / `shell.portOrFree` in `src/automation/`
- when a subsystem becomes a repeated hotspot, add a focused `zig build <step>` target for it
- for tracker validation, prefer `zig build test-swarm` / `zig build perf-swarm-backends`
- the packaged Ubuntu `opentracker` runs in whitelist mode; pass `--whitelist-hash <info-hash>` to `zig build tracker --`

## io_uring Policy
This is a current operating rule for the daemon, not a design aspiration.

The `varuna` daemon is performance-critical. **All daemon networking and file I/O must go through `io_uring`** via the event loop and ring plumbing in `src/io/`. Do not use `std.fs.File` read/write/sync methods, `std.net.Stream` read/write methods, or raw `posix.connect`/`posix.read`/`posix.write`/`posix.sendto`/`posix.recvfrom` for any daemon I/O. This applies to all paths, not just "hot" paths.

Daemon paths that must use `io_uring`:
- piece storage reads and writes (including recheck/verification)
- peer wire send and receive
- peer TCP connect, accept, and socket creation
- RPC server accept, recv, and send
- HTTP tracker client connect, send, and recv
- UDP tracker client sendto and recvfrom
- metadata fetch (BEP 9) peer connections and wire I/O
- fsync/fdatasync and fallocate
- timers and delays (use timerfd on the ring, not `Thread.sleep`)

`varuna-ctl`, `varuna-tui` and `varuna-tools` are different: standard library I/O is acceptable there.

Allowed daemon exceptions (background threads only):
- SQLite operations -- SQLite blocks, so never call it on the event-loop thread while the loop runs. The resume database has one writer: `src/storage/torrent_store_writer.zig`. The event loop queues a change there and gets a ticket; wait for the ticket before you delete or move files. `src/daemon/torrent_restorer.zig` reads the torrents of the last run on its own thread, and the thread that starts a new torrent reads its old settings. Each opens its own connection. Direct use is fine before the event loop starts and after it ends.
- CPU-bound piece hashing -- the hasher thread pool in `src/io/hasher.zig`
- one-time file creation, directory setup, truncation, and startup filesystem/topology probing (`fstatfs`, `fgetxattr`, `statfs`) during `PieceStore.init`
- one-time `stat` of a torrent's files before they are created, on the thread that starts it (`TorrentSession.checkFiles`)
- Console diagnostics during bootstrap or failure before the backend exists. Live daemon logs use the shared backend, including stderr.
- test helpers that simulate peers or trackers
- `uname` for runtime probing
- sd_notify (`src/daemon/systemd.zig`) -- one-shot AF_UNIX `connect`/`write` to the `$NOTIFY_SOCKET` for `READY=1` / `STOPPING=1`. Best-effort startup/shutdown notification, not on any hot path.

With `-Ddns=linux` (the Linux default), the daemon initializes both c-ares channels before the
event loop runs. Only channel initialization may read system resolver
configuration directly. Live reads of `/etc/hosts` and `/etc/resolv.conf`
use the shared IO backend.
See the [c-ares DNS socket adapter](progress-reports/2026-12-25-cares-uring.md)
and [systemd-resolved Varlink backend](progress-reports/2026-12-25-resolved-varlink.md).

**Do not spawn background threads for I/O.** If something needs to happen concurrently, submit it as io_uring SQEs. Background threads are only for CPU-bound work (hashing) and APIs that cannot use io_uring (SQLite, DNS without c-ares). The multi-tracker announce thread pool and the `startWorker` blocking-I/O patterns are known violations being removed.

When adding daemon I/O, use the ring or event loop and run `zig build test-syscalls`: it traces daemons in a real transfer and names every file or network call outside `io_uring`, with its stack. A new exception needs a rule in `src/automation/syscall_policy.zig` and a line in this section.

See [docs/io_uring_static_violation_analysis.md](docs/io_uring_static_violation_analysis.md) for the static analysis of current and historical violations.

## Key Docs
- [Adaptive per-domain disk scheduler (Phase 1)](progress-reports/2026-12-29-adaptive-disk-scheduler-phase1.md) - fixed-state per-backing-domain read-delay controller, write/read/recheck admission, watchdog physical accounting, SimIO service queues, and `disk_sched_lookup_admit` benchmark
- [Adaptive per-domain disk scheduler (Phase 2)](progress-reports/2026-12-29-adaptive-disk-scheduler-phase2.md) - 256-entry per-file read-history classifier, mixed-pool slow lane, download/web-seed write-pressure admission, and global seed/recheck memory reserves
- [Disk deadline watchdog (Phase 6B)](progress-reports/2026-12-29-disk-deadline-watchdog.md) - 60 s physical deadline queue, best-effort cancellation with target/cancel quiescence, logical `DiskIoTimeout` propagation, hung-disk `SimIO` faults, and per-store retirement isolation
- [Disk device grouping (Phase 6A)](progress-reports/2026-12-29-disk-device-grouping.md) - explicit device-wide fault policy, startup `st_dev` snapshots per file, sibling file-index remapping, recheck propagation, and `SimIO` virtual devices
- [Disk topology safety (WT26)](progress-reports/2026-12-29-disk-topology-safety.md) - `StorageDevice` backing/mount/pool metadata, startup mergerfs and bcachefs/Btrfs/ZFS detection, mount-scoped FUSE faults, pure-seed survival on `ENOSPC`, and conservative multi-device-pool timeout confirmation
- [Adaptive 256 KiB seed windows](progress-reports/2026-12-29-seed-partial-windows.md) & [lazy `PeerCrypto`](progress-reports/2026-12-29-lazy-peer-crypto.md) - partial-piece seeding for `>= 2 MiB` pieces (+ `SeedCache.lean` 113 theorems), fail-closed lazy RC4 (`@sizeOf(Peer)` 2,216→1,696 B)
- [Idle 500-torrent CPU & RSS](progress-reports/2026-12-29-idle-cpu-rss.md) & [seed flush stall](progress-reports/2026-12-29-seed-flush-stall.md) - lazy peer/send pools, 1 s large-collection scan with 0 ms urgent wakeups, and pre-wait `queued_responses` flush (`skip_checking` TCP 15.8→732.8 MiB/s)
- [Performance audit Waves 1, 1B, and 2](progress-reports/2026-12-29-performance-audit-waves-1-2.md) - 16 consensus optimizations (WT1–WT16): lazy uTP `ReorderState`, intrusive TCP send FIFO, 16-entry LRU `SeedPieceCache` (+ `SeedCache.lean`), SIMD JSON escape, grouped `PieceSets`, DHT top-K, uTP reverse index/window, word-parallel bitfields, 2× RC4, `DEFER_TASKRUN` `io_uring`, unchanged `saveDoubt` skip, bounded `TorrentStoreWriter` batching, inline `PeerSyncState` keys, and O(1) `PeerCandidateList`
- [Core AutoTMM](progress-reports/2026-12-28-core-autotmm.md) - deterministic category paths, schema v9, bounded moves, restart recovery and frozen placement warnings
- [qBittorrent 5.3.2 Tier 1 API parity](progress-reports/2026-12-28-qbittorrent-532-tier1-api.md) - `torrents/add` 200/202/409 JSON & `seedMode`, 5.3.2 category option fields & `.`/`..` hardening, connected seed/leech & `peers_total` fixes, `204`/multi-hash trackers & tags, `app/processInfo`, confined `app/getFreeSpaceAtPath`
- [Optional pinned storage roots](progress-reports/2026-12-28-storage-allowed-roots.md) - `[storage] allowed_roots`, pinned directory descriptors, fail-closed Linux `openat2(RESOLVE_BENEATH)` / macOS component-wise `O_NOFOLLOW` containment across IO backends, `PieceStore`/`MoveJob`/`DeleteJob`/file-pool/preferences enforcement
- [Fast edit-compile-test loop and 5-tier test hierarchy](progress-reports/2026-12-28-fast-dev-loop.md) - sharded Zig global cache, prebuilt Nix & Mise C deps (`llhttp`, `c-ares`, `sim_cares`, `BoringSSL`), tiered/runtime-filtered/parallel `--listen=-` test runner, deduplicated `check-all`, fast `test-mutants`, parallel TLC/Z3, isolated Ghostty PTY harness, and slow-test fixes
- [Canonical version identity](progress-reports/2026-12-28-version-identity.md) - `build.zig.zon` as the single version source for binaries, peer IDs, HTTP `User-Agent` and BEP 10 client identification
- [varuna-tui HTTPS](progress-reports/2026-12-28-tui-https.md) - URL targets, path prefixes, custom CA bundles, fail-closed certificate and host verification, and live reverse-proxy tests
- [varuna-ctl HTTPS](progress-reports/2026-12-28-ctl-https.md) - shared target parser, `--url` and `--ca-file` global options, path-prefixed reverse-proxy e2e checks, and fail-closed certificate rejection
- [Lean 4 formal verification suite and audit fixes](progress-reports/2026-12-28-formal-lean-and-audit-fixes.md) - 18 std-only Lean 4 modules (unified `io_uring` `LoanHolder`, BEP 52 Merkle, layout bijection, file ownership, uTP seq/SACK, DHT `PeerStore`, allocators), `BlockingOpPool.tla`, sharpened `QF_BV` Z3 suite, and real fixes in `peer_store`, `file_owners`, `ledbat`, `layout`, and `mutants`
- [Share limits](progress-reports/2026-12-28-share-limits.md) - inactive seeding limits, per-torrent share-limit actions and schema v8 persistence
- [Transfer accounting](progress-reports/2026-12-28-transfer-accounting.md) - wire bytes vs verified bytes, daemon-run session totals, qBittorrent share ratios and persisted monotonic active time
- [Bug audit sweep](progress-reports/2026-12-28-bug-audit-sweep.md) - DHT IPv6 persistence round-trip, OOM-safe `MerkleCache`/`BanList`, epoll re-entrant `tick` guards, and whole-daemon simulator handling of lost requests and slot changes between polls
- [Apple silicon-only macOS support](progress-reports/2026-12-28-macos-arm64-only.md) - distribution target removal, explicit Intel target rejection, and host-aware verification.
- [Native macOS daemon checks](progress-reports/2026-12-28-macos-native-daemon.md) - real kqueue backend validation, Varlink family values, and loopback test portability
- [Native macOS build verification](progress-reports/2026-12-28-macos-build-verification.md) - pinned setup, host-aware verify matrix, and cross-architecture SQLite follow-up
- [Adversarial review fixes and piece-count caps](progress-reports/2026-12-27-astra-review-fixes.md) - torrent creator double-free/double-join, `max_piece_count` cap, overflow-safe bitfields, refcounted abandoned storage waits, and IPv6 DHT reply budgeting
- [Event loop pools and refcounted seed cache](progress-reports/2026-12-27-event-loop-pools-lifetimes.md) - TLC-verified refcounted queued seed responses, deferred UDP listener start, off-stack `SO_RCVBUF`, typed `MessageBufferPool` handles, and Z3-verified pool guards
- [I/O backend and storage wait safety](progress-reports/2026-12-27-io-backend-safety.md) - `RealIO.tick` `EINTR`/CQE fixes, ticket-ordered mmap unmaps, epoll OOM rollback, threadpool DNS job refs, and typed file owners
- [Peer handshakes, direct HTTPS identity, and block bounds](progress-reports/2026-12-27-peer-handshake-tls-blocks.md) - MSE torrent binding, inbound fallback guard, direct HTTPS SAN/IP verification, Z3-verified whole-block checks, and metadata backlog limits
- [Piece limits, OOM cleanup, and TUI safety](progress-reports/2026-12-27-torrent-net-tui-oom.md) - `max_piece_length` cap, `BanList` OOM safety, PEX/torrent OOM fixes, and TUI overflow/NaN fixes
- [Bounded DHT peer store](progress-reports/2026-12-27-dht-bounded-store.md) - fixed SoA table, limits for each source, and damaged DHT rows
- [WebAPI slot lifetimes](progress-reports/2026-12-27-rpc-client-slab.md) - TLC-verified `.closing` connection slab, heap `openListener` wait, and Z3-verified `TieredArena` cap accounting
- [Async lifetime handoff completion](progress-reports/2026-12-26-async-lifetimes-completion.md)
- [Async memory safety audit](progress-reports/2026-12-26-memory-safety-audit.md)
- [Allocation handoff](progress-reports/2026-12-26-handoff.md)
- [Runtime metrics](docs/metrics.md) and [implementation notes](progress-reports/2026-12-26-runtime-metrics.md) - local support reports, Prometheus scraping, CPU and memory pressure
- [Complete transfer memory and locality work](progress-reports/2026-12-26-transfer-completion.md)
- [Measure kernel send zero-copy for TCP piece batches](progress-reports/2026-12-26-sendmsg-zc.md)
- [Share uTP DATA packets through send completion](progress-reports/2026-12-26-shared-utp.md)
- [Measure direct TCP receives with header lookahead](progress-reports/2026-12-26-receive-lookahead.md)
- [Cancel rechecks before destroying the hasher](progress-reports/2026-12-26-recheck-shutdown.md)
- [Bound total shutdown with an I/O deadline](progress-reports/2026-12-26-shutdown-deadline.md)
- [Test plaintext TCP receives into the piece](progress-reports/2026-12-26-direct-receive.md)
- [Reserve hash results and bound the worker queues](progress-reports/2026-12-26-hash-queues.md)
- [Adapt idle download storage to recent demand](progress-reports/2026-12-26-adaptive-payloads.md)
- [Keep disk records across bursts](progress-reports/2026-12-26-disk-records.md)
- [Reuse single-span recheck storage](progress-reports/2026-12-26-recheck-storage.md)
- [Reuse encrypted TCP batches](progress-reports/2026-12-26-encrypted-batches.md)
- [Torrent proxies](docs/proxy.md) and [implementation notes](progress-reports/2026-12-26-torrent-proxies.md) - SOCKS5, HTTP(S) CONNECT, destination DNS and UDP relay behavior
- [Structured logging](docs/logging.md) and [implementation notes](progress-reports/2026-12-26-structured-logging.md) - levels, typed fields, [queue priorities and delivery statistics](progress-reports/2026-12-26-log-priorities.md), [systemd journal output](progress-reports/2026-12-26-journal-output.md), [automatic reconnection](progress-reports/2026-12-26-journal-recovery.md) and [forwarder examples](docs/logging.md#forwarding-journal-priority-to-loki)
- [Runtime DNS and simulation checks](progress-reports/2026-12-25-runtime-dns.md) - Linux resolver policies, simulated DNS servers and mutation tests
- [c-ares entropy on Linux](progress-reports/2026-12-26-cares-linux-entropy.md) - shared getrandom path for glibc and musl and deterministic simulator entropy
- [Varlink restart checks](progress-reports/2026-12-25-varlink-recovery.md) and [late DNS replies](progress-reports/2026-12-26-dns-stale-answers.md) - whole-daemon replay, VPN replacement, resolver reload and DNS packet capture
- [Tracker shutdown](progress-reports/2026-12-25-tracker-shutdown.md) - pending HTTP and UDP operations after DNS completes
- [First cleanup and library checks](progress-reports/2026-12-25-first-cleanup.md) - shared tests, peer properties, SHA-1, c-ares and HTTP parsers
- [HTTP parsing with llhttp](progress-reports/2026-12-25-llhttp.md) - strict request and response framing, limits and tests
- [progress-reports/2026-12-28-macos-native-onboarding.md](progress-reports/2026-12-28-macos-native-onboarding.md) - native Mac setup and integration coverage
- [docs/io-uring-syscalls.md](docs/io-uring-syscalls.md) - syscall reference and current io_uring coverage
- [docs/future-features.md](docs/future-features.md) - deferred and follow-up work only, not a missing-feature inventory
- [docs/utp-packet-pool-plan.md](docs/utp-packet-pool-plan.md) - uTP packet-pool, resend-limit, and high-speed transfer memory plan
- [docs/dht-bep52-plan.md](docs/dht-bep52-plan.md) - planning/follow-up context; check [STATUS.md](STATUS.md) before assuming items are still pending
- [docs/api-compatibility.md](docs/api-compatibility.md) - endpoint coverage, placeholders, unsupported endpoints
- [qBittorrent 5.3.2 WebAPI compatibility baseline](progress-reports/2026-12-28-qbittorrent-532-compatibility.md) - version pin, response changes, per-torrent action serialization, and comparison results
- [Passive connection status and remaining `torrents/add` flags](progress-reports/2026-12-28-connection-status-and-add-flags.md) - passive inbound reachability (`disconnected`/`firewalled`/`connected`), `forced`, `cookie`, and `stopCondition` (`None`, `MetadataReceived`, `FilesChecked`)
- [Active runtime warnings and read-only previews](progress-reports/2026-12-28-warnings-and-previews.md) - `GET /api/v2/varuna/warnings`, delete/move preview endpoints with in-memory manifest ownership, and `varuna-tui` warning/overlay and preview dialogs
- [Client replacement review](progress-reports/2026-12-25-client-replacement-review.md) - qBittorrent and rTorrent trials, file safety, private trackers and migration gaps
- [Private tracker isolation](progress-reports/2026-12-25-private-tracker-isolation.md) and [seeding time](progress-reports/2026-12-25-seeding-time.md) - failover and elapsed time across restarts
- [Seedbox performance](progress-reports/2026-12-25-seedbox-performance.md) - descriptor limits, bulk queue changes, polling and memory
- [Seed 663](progress-reports/2026-12-26-seed-663.md) - manifest path limits and deletion safety
- [Seeds 1142 and 1938](progress-reports/2026-12-26-peer-sync-endpoints.md) - one WebAPI peer entry per address and port
- [Memory and locality](progress-reports/2026-12-26-memory-locality.md) and [measurements](perf/memory-locality.md) - packet pool, metainfo ownership, peer scans, piece selection and SIMD
- [Libc allocation census](perf/libc-allocations.md) - call sites, allocator ownership, and jemalloc and mimalloc comparisons
- [Transfer allocators](progress-reports/2026-12-26-transfer-allocators.md) - reducing allocation traffic during piece transfers
- [Download pools and remaining allocations](progress-reports/2026-12-26-download-pools.md) - exact request sizes and benchmarks
- [Steady transfer allocations](progress-reports/2026-12-26-steady-allocations.md) and [measurements](perf/steady-allocations.md) - rechecks, encrypted batches, burst capacity and payload copies
- [Memory and locality implementation](progress-reports/2026-12-26-locality-implementation.md) - per-change comparisons
- [WebAPI polling](progress-reports/2026-12-25-webapi-polling.md) - response latency, CPU costs, incremental accounting and follow-up measurements
- [Incremental sync](progress-reports/2026-12-25-incremental-sync.md) - tracker membership, torrent revisions, response replay and memory costs
- [File ownership](progress-reports/2026-12-25-cross-seed-file-ownership.md), [move collisions](progress-reports/2026-12-25-move-collisions.md) and [incomplete downloads](progress-reports/2026-12-25-incomplete-downloads.md) - sharing and storage recovery
- [Saved preferences](progress-reports/2026-12-25-saved-preferences.md), [effective values](progress-reports/2026-12-25-effective-webapi-preferences.md) and [live peer networking](progress-reports/2026-12-25-live-peer-network.md) - WebAPI settings and restart behavior
- [System DNS warning](progress-reports/2026-12-25-system-dns-warning.md) and [WebAPI log](progress-reports/2026-12-25-webapi-status-log.md) - VPN binding at startup and after interface changes
- [Tracker reporting](progress-reports/2026-12-25-tracker-reporting.md) - per-URL announce and scrape results
- [Data file pool](progress-reports/2026-12-25-data-file-pool.md) and [bulk queue operations](progress-reports/2026-12-25-bulk-queue-operations.md) - descriptor budget and queue measurements
- [docs/whole-daemon-simulation.md](docs/whole-daemon-simulation.md) - whole daemons on virtual time: what must and must not happen, how to repeat a seed, known bugs
- [docs/sim-test-setup.md](docs/sim-test-setup.md) - sim test API requirements (Phase 0 smart-ban / `EventLoopOf(SimIO)` baseline)
- [docs/multi-source-test-setup.md](docs/multi-source-test-setup.md) - Phase 2A multi-source piece assembly + Phase 2B smart-ban Phase 1-2 test API surface

Before assuming a feature is absent, check [STATUS.md](STATUS.md), recent `progress-reports/`, and the relevant subsystem under `src/`.

## Style
Use `zig fmt`. Prefer small modules, explicit ownership, and low-allocation designs. Use `snake_case` for files/functions/locals and `PascalCase` for types. Keep Linux- and io_uring-specific code explicit.

For the simulation-first testing model and the IO abstraction that backs it, see [STYLE.md](STYLE.md), [docs/simulation-roadmap.md](docs/simulation-roadmap.md), and [docs/io-abstraction-plan.md](docs/io-abstraction-plan.md).

## Testing
Write unit tests inline with `test` blocks. Put broader scenarios under `tests/`. Prioritize protocol correctness, piece verification, persistence safety, and performance regressions. Name tests after behavior, for example `test "rejects invalid bencode length"`. A regression test must fail when its fix is reverted: check that, and add the bug to `tests/mutants.zon`.

Keep the suite cheap to build and run:
- List each new `tests/*_test.zig` file in `tests/all.zig`; a test fails if one is missing. Do not add another program to `test_step`: every test program compiles varuna again.
- Wait for the event a test needs instead of sleeping. `tests/rpc_poll.zig` does this for `ApiServer` tests.
- Simulation tests use `Hasher.simInit`, not hasher threads, so that results do not depend on machine speed.
- Do not pass `-fno-llvm` on aarch64: Zig 0.17.1 then uses memory without limit.

Property tests are in `tests/properties/` and use Hegel, a test-only dependency. Run them in `nix develop`, which sets `VARUNA_LIBHEGEL`; elsewhere they are skipped with a message. For a new parser, round trip or state machine, add a property and a mutant in `tests/mutants.zon` that makes it fail. Keep one input cheap, because shortening repeats it thousands of times.

## Commits And PRs
Use short imperative commit subjects, for example `storage: add piece file mapper`. Keep commits scoped to one subsystem. PRs should include intent, design tradeoffs, test coverage, and benchmark deltas for performance-sensitive changes.

## Scope
Linux + io_uring is the design focus. Private-tracker BEPs come before public-tracker features. Network filesystems are out of scope.

Alternate IO backends exist for narrow reasons:
- `epoll` (`src/io/epoll_posix_io.zig`, `src/io/epoll_mmap_io.zig`) — for users who want to run varuna inside a container or sandbox that blocks the `io_uring` syscalls.
- `kqueue` (`src/io/kqueue_*.zig`) — for development on macOS only.

The mmap variants (`epoll_mmap`, `kqueue_mmap`) do not isolate disk failures. A failed page read, a full disk behind a sparse file, or a file truncated by another program raises SIGBUS in the `memcpy`, and that kills the whole daemon. The other backends get an error code and stop only the affected torrent. Use `epoll_posix` when `io_uring` is not available.

These are not the primary deployment target. New daemon I/O code must still use the ring (see io_uring Policy); the alternate backends ride on the same `EventLoopOf(...)` contract surface so they pick up new behavior automatically when the contract is implemented correctly.
