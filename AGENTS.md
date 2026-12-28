# Repository Guidelines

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
- `vendor/boringssl` and `vendor/c-ares` initialized for default bundled builds, or use the system-link build flags with matching system packages
- the whole-daemon simulator, including `zig build test` on Linux, uses `vendor/c-ares` for virtual time and randomness even with `-Dcares=system`
- do not add checked-in `libsqlite3.so` symlinks; use system SQLite from the distro/Nix dev shell or pass Zig `--search-prefix`

### Build speed and disk use

Build inside `nix develop`. The shell sets two variables that matter here:
- `VARUNA_DEBUG_TLS=system_boringssl`: native debug builds link a prebuilt BoringSSL instead of compiling it. Release and cross builds always compile `vendor/boringssl`. Pass `-Dtls=boringssl` to test the vendored copy in a debug build.
- `ZIG_LOCAL_CACHE_DIR=~/.cache/varuna-zig/<date>`: all checkouts share one Zig cache per day, so a new worktree reuses finished builds. Entering a shell deletes caches older than yesterday.

To work faster:
- run one part of the suite with `zig build test -Dtest-filter="part of a name"` or a focused step such as `test-safety`
- pass `-j1` on small machines; one compile of the test program needs about 1 GB of memory
- do not use `-fno-llvm` on aarch64; Zig 0.17.1 then uses memory without limit

To check and free space:
- `du -sh ~/.cache/varuna-zig/* .zig-cache .claude/worktrees/*/.zig-cache perf/output`
- every edit and rebuild adds roughly 200 MB, and Zig never deletes any of it
- delete a whole cache directory, never some of its `o/` entries: Zig then fails with `FileNotFound`. A full rebuild takes about 30 s on x86_64 and 100 s on a 2-core aarch64 machine
- do not delete a cache while another build uses it
- `.zig-cache/` in a checkout is used by builds outside the Nix shell and for test temporary files
- `perf/output/` keeps downloaded payloads of performance runs; remove runs you no longer need
- when a worktree is finished, delete its `.zig-cache/` or remove the worktree

### Worktree setup

`git worktree add` does NOT auto-populate submodules — they start empty in the new tree. After creating a worktree, run:

```
zig build setup-worktree -- <worktree-path>
```

That shallow-initializes (`--depth 1`) the build-dep submodules `vendor/boringssl` + `vendor/c-ares`, symlinks `reference-codebases/` from the main checkout (read-only — never modify reference codebases inside a worktree, the symlink reaches main's submodule pointers), and symlinks `.zig-cache/` to the main checkout so worker builds share the compiler cache. `zig-out/` stays per-worktree so branch builds do not overwrite each other's binaries. The automation command also marks the tracked `reference-codebases/*` gitlinks as `skip-worktree` in the worker checkout and adds local excludes for setup symlinks, so those artifacts do not appear in `git status`.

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

Before you hand over a change, run `zig build verify` (1 to 3 minutes on 12 idle cores, 10 when they are busy and everything must be compiled; `-- --full` runs every check, and a machine with fewer than 4 cores gets the smaller `-- --small` set). It runs at most three checks at a time (`JOBS=n` changes that), prints one line for each at the end with its result, time and log, and exits non-zero if one fails. It also compiles what `zig build` and `zig build test` leave out: the terminal client, the soak test, and the epoll and macOS code. A new build step must be added to `src/automation/verify.zig`, either to run or to leave out with a reason. A `known bug` is a check that a daemon bug fails today; it turns into a failure when the bug is fixed, and then its `known_bug` mark must go.

Core commands:
- `zig build verify`
- `zig build dist` - [distribution bundles for Linux and macOS](docs/distribution.md)
- `zig build compile-all` / `zig build check-all` - compile or only type-check every program and test
- `zig build test-scenarios` - harder transfers between daemons (`-- <name>` runs one)
- `zig build test-bind-device` - socket options and [interface recovery on virtual time](progress-reports/2026-12-25-bind-timing.md)
- `zig build test-scenarios -- bind-settings` - [network binding and fresh UDP announces after recovery](progress-reports/2026-12-25-bind-udp-tracker.md). Use `bind-address`, `bind-webapi`, `bind-peers` or [`bind-dns`](progress-reports/2026-12-25-linux-dns-default.md) to run one group.
- `zig build test-qbittorrent` - transfers with a real qBittorrent (`-- <cell>` runs one; needs `nix develop .#performance-tools`)
- `zig build`
- `zig build test`
- `zig build test -Dtest-filter="part of a test name"` (repeatable; the fastest way to run one test)
- `zig build test-torrent-session`
- `zig build test-importer` - synthetic filesystem/SQLite-only importer tests; does not run daemon or network fixtures
- `zig build bench`
- `zig build test-mutants -- [NAME...]` - seeds known bugs from `tests/mutants.zon` and lists the ones that `test` misses. It runs the likely tests first and all of `test` only for a bug that they miss, so one bug takes about 15 s, or a few minutes if it is new, and all of them about 30 minutes. A survivor takes 10 minutes. Commit what it writes to `tests/mutants-caught-by.tsv`: the next run starts with those tests. Not part of `test`, which only checks that the entries still fit the source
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
- `zig build measure-tui -Doptimize=safe -- 10000` reports the time and memory that the real program needs for a long list. `test-tui-pty` runs it with two deltas of each kind.
- `zig build build-tui` installs `zig-out/bin/varuna-tui`; `zig build run-tui -- 127.0.0.1:8080` or `-- --ca-file FILE https://host/prefix` runs it.

Press `P` for [server preferences](progress-reports/2026-12-25-tui-server-preferences.md). Use `[` and `]` to switch groups, Enter to stage edits, and `w` to apply them.

Press `x` for [actions on the selected torrent](progress-reports/2026-12-25-tui-torrent-actions.md). Use `n` to rename, `m` to move its data, `e` to export, or `y` to copy its magnet link.

Press `Q` for [queue and seeding controls](progress-reports/2026-12-25-tui-queue-seeding.md) on the current torrent or the marked torrents.
In the focused Trackers tab, use `a`, `e`, and `Delete` to [manage trackers](progress-reports/2026-12-26-tui-tracker-management.md) for the current torrent.

These steps start a second build with `-Dtui=client` or `-Dtui=harness`, so other builds never fetch or compile the terminal packages. `zig build test` does not include them. Draw text only through `put` in `render.zig`: it removes escape sequences from names that strangers chose.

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
- one-time file creation, directory setup, and truncation during `PieceStore.init`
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
