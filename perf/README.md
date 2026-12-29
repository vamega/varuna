# Performance Tooling

Varuna is expected to move toward aggressive `io_uring` usage over time. This directory holds the profiling and syscall-inspection playbook used to measure what the binary actually does today.

Generated artifacts should go under `perf/output/`.

The [memory and locality evaluation](memory-locality.md) separates daemon RSS,
allocator traffic and structure sizes. It also covers the uTP loopback fixture
and the difference between a free buffer limit and a limit on live data.

See [implementation measurements](../progress-reports/2026-12-26-locality-implementation.md) for before and after comparisons.
The [rerun checklist](../progress-reports/2026-12-26-locality-implementation.md#runs-to-repeat-on-a-quiet-host) lists the results most affected by concurrent builds and the commands to repeat them.
The [libc allocation census](libc-allocations.md) includes allocation counts by phase and a comparison with jemalloc and mimalloc.
See [transfer allocator benchmarks](../progress-reports/2026-12-26-transfer-allocators.md) for the subsequent changes to piece lifetimes and allocation rates.

[Download pool measurements](../progress-reports/2026-12-26-download-pools.md) break down transfer requests by size and caller.
[Steady transfer measurements](steady-allocations.md) separate file rechecks, warm-up, sustained traffic and completion on 1 GiB files.

[Reuse encrypted TCP batches](../progress-reports/2026-12-26-encrypted-batches.md)

[Reuse single-span recheck storage](../progress-reports/2026-12-26-recheck-storage.md)

[Keep disk records across bursts](../progress-reports/2026-12-26-disk-records.md)

[Adapt idle download storage to recent demand](../progress-reports/2026-12-26-adaptive-payloads.md)

[Reserve hash results and bound the worker queues](../progress-reports/2026-12-26-hash-queues.md)

[Test plaintext TCP receives into the piece](../progress-reports/2026-12-26-direct-receive.md)

[Cancel rechecks before destroying the hasher](../progress-reports/2026-12-26-recheck-shutdown.md)

[Bound total shutdown with an I/O deadline](../progress-reports/2026-12-26-shutdown-deadline.md)

[Measure direct TCP receives with header lookahead](../progress-reports/2026-12-26-receive-lookahead.md)

[Share uTP DATA packets through send completion](../progress-reports/2026-12-26-shared-utp.md)

[Measure kernel send zero-copy for TCP piece batches](../progress-reports/2026-12-26-sendmsg-zc.md)

[Complete transfer memory and locality work](../progress-reports/2026-12-26-transfer-completion.md)

[Async memory safety audit](../progress-reports/2026-12-26-memory-safety-audit.md)

[Async lifetime handoff completion](../progress-reports/2026-12-26-async-lifetimes-completion.md)
compares five release transfers against the exact main baseline. Peak RSS rose
0.59–0.84 MiB; throughput did not regress in the sampled workload. Host load
differed between runs, so repeat before claiming a CPU or throughput gain.

[Performance audit Waves 1, 1B, and 2](../progress-reports/2026-12-29-performance-audit-waves-1-2.md)
documents all 16 consensus optimizations (WT1–WT16), rejected architectures,
ABBA microbenchmarks, and ReleaseFast end-to-end daemon transfer deltas
(`a01b3a2d..0bdf9548`).
## Runtime metrics

See [runtime metrics](../docs/metrics.md) for a local report, Prometheus
configuration and interpretation. Measure repeated authenticated scrapes
with the same collection fixture as `sync_stats_live`.

```sh
zig build perf-workload -Doptimize=fast -Dtls=system_boringssl -- metrics --iterations=50000 --torrents=1 --peers=1
zig-out/bin/varuna-perf metrics --iterations=50000 --torrents=10000 --peers=1 --scale=10000
zig-out/bin/varuna-perf piece_buffer_cycle --iterations=1500000
zig-out/bin/varuna-perf seed_plaintext_burst --iterations=10000 --scale=8
```

The timer covers session authentication, counter reads, Linux CPU and
peak RSS, rendering and request arena reset. It excludes startup, HTTP
transport and the asynchronous procfs read. Check parent allocations and
divide elapsed nanoseconds by iterations. Compare `piece_buffer_cycle`
and `seed_plaintext_burst` with an uninstrumented build for hot-path cost.
See [results](../progress-reports/2026-12-26-runtime-metrics.md).

## Logging costs

`zig build bench -Doptimize=fast` measures `log_logfmt`, `log_json` and
`log_journal_native` with the same tracker warning and a varying torrent
ID. These measure encoding alone. For transfer comparisons, keep [the logging settings](../docs/logging.md)
and stderr consumer the same across runs. Each enabled destination reserves
512 KiB for record data and 32 KiB for staging, plus queue metadata. Look
for `scope=logging` and `dropped` when measuring a slow consumer. Compare
the [per-destination statistics](../docs/logging.md#monitoring-delivery)
before and after a run. A debug burst can lose records at 96 of 128 slots.
The remaining slots protect higher levels within the same memory budget.
During [journal recovery](../docs/logging.md#journal-recovery), one pending
datagram stays in the existing staging buffer. Compare `retry_attempts`,
`recoveries` and `dropped_by_level` to distinguish a delayed write from
an overflow. The delay doubles from one second up to one minute.

On 2026-12-26 one x86_64 run (Intel Core i5-1235U, Zig 0.17.1, 100,000
records per format) took 457 ns per logfmt record and 849 ns per JSON
record. Other builds were running. Repeat on an idle machine before using
these numbers as a performance threshold.

With the [journal encoder](../docs/logging.md#systemd-journal) enabled in
the benchmark, a separate x86_64 run of `zig build bench -Doptimize=fast
-Dtls=system_boringssl -j1` measured 157 ns for logfmt, 178 ns for JSON
and 107 ns for native journal fields (100,000 records each, Zig 0.17.1).
Other builds were running. The native packet averaged 204 bytes. The
benchmark excludes the socket write per entry, queue contention, journald
and collection. Enabling both line and journal outputs runs both encoders.

## Large collections

`zig build perf-large-install -Doptimize=fast -- --torrents 1000 --existing`
waits for all 1,000 seeds and checks for errors. The harness checks every
torrent for the requested state in each mode. It reports failures, state
counts and Linux descriptor samples. With `--existing`, increasing
`--pieces` increases the amount of real data the harness writes.

The [Linux data file pool](../progress-reports/2026-12-25-data-file-pool.md)
uses up to 512 handles by default. `storage.file_pool_size` sets the requested
capacity. Both are capped at half the soft descriptor limit. Startup batches,
SQLite, sockets and the I/O backend also need descriptors. Run the built
daemon under the desired limit and record the samples separately from peak
RSS. The [bulk queue measurements](../progress-reports/2026-12-25-bulk-queue-operations.md)
time removal of stopped torrents without deleting files.

See [seedbox measurements and next experiments](../progress-reports/2026-12-25-seedbox-performance.md)
for bulk removal and API polling results and the limits of earlier timings.

### WebAPI polling

In `nix develop .#performance-tools` on Linux, run

```sh
zig build perf-large-install -Doptimize=fast -Dtls=system_boringssl -- \
  --poll 21 --torrents 4000 --pieces 1500 --batch 40 --trackers 1
```

`--poll N` creates sparse zero-filled files, skips checking and waits for
all torrents to seed. The daemon disables tracker traffic. `--trackers`
sets the number of shared URLs per torrent from 0 to 32. Use 512 and 513
torrents to cross the sync walk's per-pass budget. Set `VARUNA_PROGRAM`
to the absolute path of another daemon to use the same driver on both builds.

Each case uses persistent loopback connections, three warmups and N timed
requests. The driver checks the initial sync and tracker counts, uses the
last response ID for each client and checks which torrents changed. It
times sending the request through reading the body. Mutations and JSON
checks are outside that interval. Reported CPU time is the change in the
daemon main thread's `/proc/PID/schedstat` runtime. It includes other work
on that thread during the request. Very short requests can finish before
the kernel updates the sample, so a reported zero can mean the time was
too short to measure. The three-client result measures the
whole group, from sending the first request through reading the last reply.
See [results and limitations](../progress-reports/2026-12-25-webapi-polling.md).

To measure the [incremental sync](../progress-reports/2026-12-25-incremental-sync.md)
memory tradeoff, use the in-process allocation counter in the same shell.

```sh
zig build perf-workload -Doptimize=fast -Dtls=system_boringssl -- \
  sync_delta --iterations=25 --torrents=4000 --trackers=8
```

Run again at 50 iterations. Subtract the two `bytes_allocated` totals and
divide by 25 to estimate allocation traffic per additional iteration.
`live_bytes` includes sessions, caches, the initial full response and the
request arena. It measures allocations tracked by the workload, excluding
HTTP and allocator overhead. Compare builds at the same URL count. The
default for `sync_delta` is zero URLs. It reuses the initial response ID
and toggles one row every eight iterations. Use `--poll` for live HTTP
timings with a current response ID.

## Prerequisites

These tools are external Linux packages, not Zig dependencies. The helper steps in `build.zig` expect the following binaries to be present on the host:

- `strace`
- `perf`
- `bpftrace`
- `heaptrack`
- `valgrind` / `cachegrind`
- `pahole`

On many distributions this means packages similar to `strace`, `linux-perf` or `perf`, and `bpftrace`.
With Nix, use `nix develop .#performance-tools` for the `strace` and generic Linux `perf` tooling on top of the default Varuna dev shell.
On Ubuntu and WSL, `/usr/bin/perf` may be a wrapper script that refuses to run unless an exact kernel-matched backend exists. The build helpers in `build.zig` detect and prefer a real backend binary from `/usr/lib/linux-tools.../perf` when one is installed.

## Goals

- Confirm which syscalls are still used directly instead of through `io_uring`.
- Find CPU hotspots and call stacks before optimizing blindly.
- Keep a repeatable workflow for comparing changes across iterations.

## Build-Step Helpers

These commands build `varuna` first and then run it under the selected tool. Pass normal `varuna` CLI arguments after `--`.

`banner` is not a command of the daemon, which ignores it: these examples start the real daemon, with the settings and the data under your HOME, on port 6881 and with DHT. Use another HOME and a configuration file to measure without touching those.

- `zig build trace-syscalls -- banner`
  Writes a full syscall trace to `perf/output/strace.log`.
- `zig build test-scenarios -- bind-settings`
  Reports elapsed time for each [network binding group](../progress-reports/2026-12-25-bind-timing.md) and puts its log under `perf/output/bind-settings-*/`. Set `JOBS=1` to measure them serially.
- `zig build test-scenarios -- bind-dns`
  In a private Linux network, observe DNS and tracker packets before, during and after [loss of a bound interface](../progress-reports/2026-12-25-linux-dns-default.md). Requires unprivileged user and network namespaces and `ip`.
- `zig build test-syscalls`
  Traces daemons in a real transfer and fails on a file or network call outside `io_uring`, with its stack. The exceptions are a table in `src/automation/syscall_policy.zig`.
- `zig build test-syscalls -Ddns=c_ares -Dcares=system`
  Audits the c-ares build, including its startup file reads. The transfer uses numeric addresses. Run `zig build test-dns-cares -Ddns=c_ares -Dcares=system` for loopback nameserver, timeout, TCP fallback and file reload tests.
- `zig build test-dns-cares` (Linux)
  Exercises all three [startup policies](../docs/bind-settings.md#dns) against loopback fixtures, including a stalled service, link selection and recovery.
- `zig build test-sim-executors` and `zig build test-sim-daemon`
  Exercise DNS over virtual sockets with c-ares and a simulated Varlink service. Use `zig build test-properties -Dtest-filter=DNS` for generated disconnects, VPN replacement and parser inputs. See [Varlink restart checks](../progress-reports/2026-12-25-varlink-recovery.md).
- `zig build perf-stat -- banner`
  Writes `perf stat` counters to `perf/output/perf-stat.txt`.
- `zig build perf-record -- banner`
  Writes sampled profiling data to `perf/output/perf.data`.
- `zig build perf-workload -- request_batch --iterations=100000`
  Runs the synthetic workload harness (`zig-out/bin/varuna-perf`) for targeted allocation and cache baselines.
- `zig build perf-swarm-backends`
  Runs the live tracker/seeder/downloader swarm matrix in perf mode through `zig-out/bin/varuna-automation` and writes a throughput summary under `perf/output/backend-swarm-perf-*/summary.tsv`.
- `zig build perf-real-torrents -- --duration 600`
  Runs the real public torrent performance harness through `zig-out/bin/varuna-automation`, using Proxmox, Ubuntu 26, and Deepin by default, and writes samples/summaries under `perf/output/real-torrents-*/`.
- `zig build perf-real-torrent-parity -- --duration 600`
  Runs the same public torrent set through Varuna and qBittorrent for mixed TCP+uTP and uTP-only transport comparisons, writing per-client samples plus an aggregate summary.

## History Of Measurements

`zig build perf-history` answers whether a change made the daemon slower. It builds a release daemon, repeats a transfer between two daemons, measures 500 idle torrents, and appends the results to a file for this machine. It exits with an error if every new value of a number is worse than all earlier ones and the medians differ by more than 5 %. `-- --report` writes the page with the charts, `-- --discard` measures without a record, and `VARUNA_PERF_DIR` moves the data from `~/.local/share/varuna-perf`.

System calls, CPU time and memory are steady enough to compare on a machine that does other work. Throughput is not: between 61 and 148 MiB/s on the same build at a load of 2.5 per core. Set a baseline on a quiet machine.

System calls are counted with `perf stat` where the user may read the trace events of the kernel, else with strace. `-- --strace` counts with both. The two have separate charts.

The perf run also prints how many calls, `io_uring_enter` and receives each block of 16 KiB takes. The strace run prints the calls of each kind. See `progress-reports/2026-12-23-fewer-system-calls.md`.

### Which Tool For System Calls

| Question | Tool |
|---|---|
| Does every file and network call go through the ring? | strace, through `zig build test-syscalls`. It misses no call, and shows the file and the stack of each. |
| How many calls? | `perf stat -e raw_syscalls:sys_enter -p PID`. It is exact and does not slow the daemon. |
| Which calls, and how long do they take? | `perf trace -s`, which can lose events under load, or `bpftrace` as root. |

200,000 tiny calls of `dd` took 0.05 s alone and under `perf stat`, 0.4 s under `perf trace` (which lost 0.2 % of them), and 2.3 s under strace. Do not start a daemon with `perf stat`: SIGTERM ends perf before it writes the count. Attach with `-p`.

`perf` needs these settings, which last until the next boot. They let the group `wheel` read the trace events, and every user measure the kernel:

```bash
sudo mount -o remount,mode=750,gid=wheel /sys/kernel/tracing
sudo sysctl kernel.perf_event_paranoid=1
```

## Live Swarm Backend Perf

Use `perf-swarm-backends` when comparing the production Linux daemon backends through the real swarm path instead of synthetic CPU-only workloads.
The harness uses `src/automation/main.zig`, so it requires `opentracker` on `PATH` and starts one tracker, seeder daemon, and downloader daemon per backend run.

Default run:

```bash
zig build -Doptimize=ReleaseFast perf-swarm-backends
```

Useful overrides:

```bash
BACKENDS="io_uring epoll_posix epoll_mmap" PAYLOAD_BYTES=67108864 RUNS=3 TIMEOUT=240 zig build -Doptimize=ReleaseFast perf-swarm-backends
OUT_DIR=perf/output/manual-backend-swarm BACKENDS="io_uring epoll_posix" PAYLOAD_BYTES=16777216 zig build perf-swarm-backends
```

The perf-mode `summary.tsv` columns are:

```text
run	backend	status	elapsed_seconds	transfer_seconds	payload_bytes	throughput_mib_s	work_dir	log
```

Interpret `throughput_mib_s` as `payload_bytes / transfer_seconds`, where `transfer_seconds` is measured by `varuna-automation swarm` from downloader add until completed progress is observed.
Small payloads are dominated by startup and one-second polling granularity; use larger payloads and multiple `RUNS` for backend deltas that are close together.

## Real Torrent Perf

Use `perf-real-torrents` for Varuna-only public-swarm checks like the Ubuntu/Proxmox/Deepin performance investigation. The harness downloads `.torrent` files with `curl`, starts one Varuna daemon with DHT/PEX enabled, adds all requested torrents, samples `/api/v2/torrents/info`, and writes `samples.tsv` plus `summary.tsv`.

Default run:

```bash
zig build -Doptimize=ReleaseFast perf-real-torrents -- --duration 600
```

Useful overrides:

```bash
zig build -Doptimize=ReleaseFast perf-real-torrents -- --transport utp_only --duration 600
zig build -Doptimize=ReleaseFast perf-real-torrents -- --out-dir perf/output/manual-real --torrent ubuntu=https://distrowatch.com/dwres/torrents/ubuntu-26.04-desktop-amd64.iso.torrent
```

Use `perf-real-torrent-parity` when you need the repeatable qBittorrent control. By default it runs Proxmox, Ubuntu 26, and Deepin across `tcp_and_utp` and `utp_only` for both `varuna` and `qbittorrent`, with one output directory per client/transport and an aggregate `summary.tsv` at the top level. It requires `qbittorrent-nox` on `PATH`; the Nix `performance-tools` shell includes it.

```bash
nix develop .#performance-tools
zig build -Doptimize=ReleaseFast perf-real-torrent-parity -- --duration 600
zig build -Doptimize=ReleaseFast perf-real-torrent-parity -- --client qbittorrent --transport utp_only --duration 600
```

### Post-Stall Live Swarm Snapshot (2026-05-02)

After fixing the sparse-payload false-complete artifact and tracker self-peer stall, a ReleaseFast live matrix with real marked payloads produced these local results:

| Payload | Backend | Status | Transfer seconds | Throughput MiB/s | Notes |
|---------|---------|--------|------------------|------------------|-------|
| 256 MiB | `io_uring` | pass | 23.933 | 10.697 | Complete matrix run, `RUNS=1` |
| 256 MiB | `epoll_posix` | pass | 18.886 | 13.555 | Complete matrix run, `RUNS=1` |
| 256 MiB | `epoll_mmap` | pass | 28.273 | 9.055 | Complete matrix run, `RUNS=1` |
| 1 GiB | `io_uring` | pass | 42.728 | 23.966 | Larger payload reduced startup/polling skew |
| 1 GiB | `epoll_posix` | fail | N/A | N/A | Timed out after 480s at progress 0.0039 |
| 1 GiB | `epoll_mmap` | fail | N/A | N/A | Timed out after 480s at progress 0.0586 |

The 1 GiB readiness-backend failures reached MSE handshake and started from a valid empty downloader recheck, so the next bottleneck investigation should focus on large-transfer request/piece progress after handshake in the epoll-backed paths.

### Stage 1 1 GiB Backend Validation (2026-05-03)

After the epoll same-fd send queue fix, the same ReleaseFast 1 GiB marked-payload matrix passes across all Linux backends:

| Payload | Backend | Status | Transfer seconds | Throughput MiB/s | Output |
|---------|---------|--------|------------------|------------------|--------|
| 1 GiB | `io_uring` | pass | 43.088 | 23.765 | `perf/output/backend-swarm-stage1-1g-20260503/run-1/io_uring/` |
| 1 GiB | `epoll_posix` | pass | 41.367 | 24.754 | `perf/output/backend-swarm-stage1-1g-20260503/run-1/epoll_posix/` |
| 1 GiB | `epoll_mmap` | pass | 44.494 | 23.014 | `perf/output/backend-swarm-stage1-1g-20260503/run-1/epoll_mmap/` |

This closes the earlier 1 GiB readiness-backend no-progress finding for the current tree. Treat these as single-run loopback smoke numbers, not stable throughput rankings.

## Synthetic Workloads

Use `varuna-perf` when you need deterministic allocator and cache comparisons without a real swarm or API client.

- `zig build perf-workload -- list`
- `zig build -Doptimize=ReleaseFast perf-workload -- peer_scan --iterations=20000`
- `zig build -Doptimize=ReleaseFast perf-workload -- peer_scan --iterations=20000 --peers=4096 --scale=8`
- `zig build -Doptimize=ReleaseFast perf-workload -- peer_accept_burst --iterations=4000 --clients=1`
- `zig build -Doptimize=ReleaseFast perf-workload -- request_batch --iterations=100000`
- `zig build -Doptimize=ReleaseFast perf-workload -- piece_buffer_cycle --iterations=5000`
- `zig build -Doptimize=ReleaseFast perf-workload -- seed_batch --iterations=5000`
- `zig build -Doptimize=ReleaseFast perf-workload -- api_get_burst --iterations=4000 --clients=8`
- `zig build -Doptimize=ReleaseFast perf-workload -- api_upload_burst --iterations=1000 --clients=8 --body-bytes=65536`
- `zig build -Doptimize=ReleaseFast perf-workload -- sync_delta --iterations=200 --torrents=64`
- `zig build -Doptimize=ReleaseFast perf-workload -- restore_torrents --torrents=5000 --scale=1500`

Current scenarios:

- `peer_scan`
- `peer_accept_burst`
- `request_batch`
- `piece_buffer_cycle`
- `seed_batch`
- `http_response`
- `api_get_burst`
- `api_upload_burst`
- `extension_decode`
- `ut_metadata_decode`
- `session_load`
- `sync_delta`
- `restore_torrents`

Scenario-specific notes:

- `peer_scan`: `--scale` controls active-slot density. `--scale=1` keeps the table dense; larger values keep fewer slots active and are more representative when you want to measure scan cost instead of connection-state churn.
- `peer_accept_burst`: drives the real shared `EventLoop` listener with inbound loopback TCP connects that immediately disconnect. `--clients` controls concurrent connector threads. Very high iteration counts may hit loopback ephemeral-port limits on some hosts.
- `piece_buffer_cycle`: repeatedly creates, touches, and releases common piece-buffer sizes through the production `EventLoop` allocator path.
- `http_response`: models the API response assembly path, including header formatting and body ownership.
- `api_get_burst`: drives the real RPC server over loopback with one short request per connection. `--clients` controls concurrent client threads.
- `api_upload_burst`: drives the real RPC server with upload-sized POST bodies. `--clients` controls concurrent client threads and `--body-bytes` controls request size.
- `restore_torrents`: reads torrents back from the torrent store as a starting daemon does. `--scale` is the number of pieces of each. It drops the database from the page cache first, and prints a second pass from the cache. Saving 5,000 takes minutes and is not part of the result.
- `session_load`: measures immutable torrent-session metadata setup and teardown.

High-count active-torrent validation currently lives in unit tests rather than `varuna-perf`:

- `zig test src/io/event_loop.zig --test-filter "high torrent counts"`
- `zig build test`

That regression adds `20,000` torrent contexts to the shared EventLoop, validates info-hash lookup, removes one slot, and confirms that the freed slot is reused.

## Direct Tool Usage

Fast syscall summary:

```bash
strace -f -yy -c ./zig-out/bin/varuna banner
```

Full syscall trace:

```bash
strace -f -yy -s 256 -o perf/output/strace.log ./zig-out/bin/varuna banner
```

CPU counters:

```bash
perf stat -d --output perf/output/perf-stat.txt ./zig-out/bin/varuna banner
```

If `/usr/bin/perf` prints `perf not found for kernel ...`, run the real backend directly instead:

```bash
/usr/lib/linux-tools-*/perf stat -d --output perf/output/perf-stat.txt ./zig-out/bin/varuna banner
```

When `perf` is unavailable on WSL because the matching kernel tools package is missing, use `cachegrind` as the cache-miss fallback:

```bash
zig build -Doptimize=ReleaseFast -Dcpu=baseline install
valgrind --tool=cachegrind --cache-sim=yes --branch-sim=yes ./zig-out/bin/varuna-perf request_batch --iterations=5000
```

Use `heaptrack` for stack-attributed allocation traces:

```bash
heaptrack ./zig-out/bin/varuna-perf sync_delta --iterations=50 --torrents=64
heaptrack_print heaptrack.varuna-perf.<pid>.zst
```

Use `pahole` to confirm struct size and field placement:

```bash
pahole ./zig-out/bin/varuna
```

Sampled profile:

```bash
perf record -o perf/output/perf.data --call-graph dwarf ./zig-out/bin/varuna banner
perf report -i perf/output/perf.data
```

And likewise for direct backend invocation:

```bash
/usr/lib/linux-tools-*/perf record -o perf/output/perf.data --call-graph dwarf ./zig-out/bin/varuna banner
/usr/lib/linux-tools-*/perf report -i perf/output/perf.data
```

## eBPF / bpftrace Strategy

Use `bpftrace` when you need targeted kernel-level visibility rather than a full `strace` log.
This generally requires running as root.

Count all syscall entry tracepoints for the running process:

```bash
sudo bpftrace -e 'tracepoint:syscalls:sys_enter_* /comm == "varuna"/ { @[probe] = count(); }'
```

Check whether `io_uring` entry is happening at all:

```bash
sudo bpftrace -e 'tracepoint:syscalls:sys_enter_io_uring_enter /comm == "varuna"/ { @io_uring_enter = count(); }'
```

Look for fallback blocking I/O syscalls:

```bash
sudo bpftrace -e '
tracepoint:syscalls:sys_enter_read /comm == "varuna"/ { @read = count(); }
tracepoint:syscalls:sys_enter_write /comm == "varuna"/ { @write = count(); }
tracepoint:syscalls:sys_enter_recvfrom /comm == "varuna"/ { @recvfrom = count(); }
tracepoint:syscalls:sys_enter_sendto /comm == "varuna"/ { @sendto = count(); }
'
```

## Benchmark Baselines (ReleaseFast, 2026-03-25)

Host: WSL2, kernel 6.6.87.2, x86_64

| Benchmark | Per-iteration | Throughput | Notes |
|-----------|--------------|------------|-------|
| kernel_parser | <1ns | N/A | Compiler optimizes away in release |
| bencode_parse | 79us | 32 MB/s | 200-entry dictionary |
| sha1_256kb | 228us | 1,096 MB/s | Software SHA-1, LLVM auto-vectorized |
| metainfo_parse | 36us | 37 MB/s | Full parse including info_hash |

SHA-1 at 1.1 GB/s means piece verification is not a bottleneck for typical network speeds (<100 MB/s). Hardware SHA-NI would add ~2x but is not urgent.

## Memory Optimization Snapshot (ReleaseFast, 2026-03-31)

Synthetic workload deltas from the first allocation-reduction pass:

| Scenario | Before | After |
|----------|--------|-------|
| `request_batch` | 100,000 allocs, 8.63e8 ns | 0 allocs, 1.20e6 ns |
| `seed_batch` | 45,001 allocs, 1.31 GB transient bytes, 5.10e8 ns | 5,001 allocs, 656 MB transient bytes, 2.27e8 ns |
| `extension_decode` | 200,003 allocs, 1.16e9 ns | 3 allocs (setup only), 1.99e6 ns |
| `ut_metadata_decode` | 50,004 allocs, 4.18e8 ns | 4 allocs (setup only), 1.51e6 ns |
| `sync_delta` | 46,946 allocs, 3.63e7 transient bytes, 1.38e8 ns | 32,491 allocs, 3.61e7 transient bytes, 1.77e8 ns |

Cachegrind deltas on the baseline-CPU build:

- `request_batch`: D1 misses fell from `22,472` to `4,076`, LLd misses from `21,586` to `3,406`.
- `seed_batch`: D1 misses fell from `2,066,789` to `1,240,358`, LLd misses from `825,732` to `415,460`.
- `sync_delta`: D1 misses fell from `127,624` to `80,271`, LLd misses from `73,839` to `41,528`.

## Second Memory Pass Snapshot (ReleaseFast, 2026-03-31)

Synthetic workload deltas from the second allocation pass:

| Scenario | Before | After |
|----------|--------|-------|
| `http_response` | 10,001 allocs, 48.6 MB transient bytes, 9.93e7 ns | 5,001 allocs, 648 KB transient bytes, 4.63e7 ns |
| `session_load` | 14,004 allocs, 5.05e7 ns | 2,004 allocs, 1.33e7 ns |

Interpretation:

- `http_response` improved because the server now keeps handler-owned bodies in place and only allocates a header buffer before issuing `sendmsg`.
- `session_load` improved because immutable session metadata now shares one arena-backed lifetime instead of many independent frees.

## API Listener Snapshot (ReleaseFast, 2026-03-31)

Measured with the real loopback RPC server workloads:

| Scenario | Before | After |
|----------|--------|-------|
| `api_get_burst --iterations=4000 --clients=8` | 8,000 allocs, 33.28 MB transient bytes, ~2.20e8 ns | 0 allocs, 0 transient bytes, `2.13e8 ns` to `2.31e8 ns` |
| `api_upload_burst --iterations=1000 --clients=8 --body-bytes=65536` | 3,000 allocs, 73.97 MB transient bytes, ~1.30e8 ns | 8 allocs, 525 KB retained bytes, `1.24e8 ns` |

Interpretation:

- The measured wins that held up were `accept_multishot`, inline per-client request storage, inline response headers, and bounded per-slot retention of grown upload buffers.
- The burst workloads now send `Connection: close` explicitly so they still measure one request per connection after the server began honoring HTTP/1.1 keep-alive by default.
- A prototype API `recv_multishot` + provided-buffer path was tested and rejected in this pass because teardown overhead erased the latency gain on these workloads.

## Peer Listener Snapshot (ReleaseFast, 2026-04-01)

Measured with the real `EventLoop` inbound listener workload:

| Scenario | Before | After |
|----------|--------|-------|
| `peer_accept_burst --iterations=4000 --clients=1` | `727995472 ns`, `739372927 ns` | `699668951 ns`, `715792574 ns`, `657787147 ns` |
| `peer_accept_burst --iterations=4000 --clients=8` | `150735516 ns`, `158715184 ns` | `151998395 ns`, `164377673 ns` |

Interpretation:

- `accept_multishot` produced a modest but repeatable improvement for the low-concurrency inbound case on this host, roughly `5.8%` against the direct one-shot A/B baseline.
- The more concurrent 8-thread burst was effectively flat/noisy, so do not treat this change as a broad listener throughput breakthrough by itself.

## API Keep-Alive Snapshot (ReleaseFast, 2026-04-01)

Measured with the sequential polling workload against the real loopback RPC server:

| Scenario | Before | After |
|----------|--------|-------|
| `api_get_seq --iterations=4000 --clients=8` | `241075138 ns` | `95649970 ns`, `87088833 ns` |

Interpretation:

- Server-side HTTP/1.1 keep-alive is a real win for WebUI-style polling on this host, roughly `2.5x` to `2.8x` faster on the measured sequential request shape.
- Response-header allocation is now eliminated on the steady-state path, so repeat runs are allocation-free and measured `73276685 ns` and `79175258 ns` on this host.

## API Header / Upload Buffer Reuse Snapshot (ReleaseFast, 2026-04-01)

Measured after switching the server to inline response headers with heap fallback and retaining grown upload receive buffers per slot up to `256 KiB`:

| Scenario | Before | After |
|----------|--------|-------|
| `http_response --iterations=5000` | `5,001` allocs, `648 KB` transient bytes, `4.63e7 ns` | `1` alloc, `8 KB` transient bytes, `1.80e6 ns`, repeat `1.77e6 ns` |
| `api_get_seq --iterations=4000 --clients=8` | `95649970 ns`, `87088833 ns` | `73276685 ns`, `79175258 ns` |
| `api_upload_burst --iterations=1000 --clients=8 --body-bytes=65536` | `2,000` allocs, `65.78 MB` transient bytes, `~1.26e8 ns` | `8` allocs, `525 KB` retained bytes, `123901066 ns` |

Interpretation:

- Inline response headers remove the last steady-state allocation from ordinary API GET responses and make the isolated response assembly benchmark dramatically cheaper.
- Bounded per-slot receive-buffer retention is a good fit for repeated upload-sized requests: it turns per-request heap growth into one retained buffer per active API slot instead of one allocate/free pair per connection.
- This deliberately keeps the retention policy simple and bounded. Uploads larger than the retained cap still allocate on demand, which is the next thing to revisit only if real API traces justify it.

## MSE Responder Snapshot (ReleaseFast, 2026-04-01)

Measured with the synthetic inbound MSE setup workload at `20,000` active torrents:

| Scenario | Before | After |
|----------|--------|-------|
| `mse_responder_prep --iterations=2000 --torrents=20000` | `1.019e9 ns`, `2001` allocs, `800.4 MB` allocated | `52077 ns`, `14` allocs, `3.09 MB` allocated |

Repeat after:

- `35677 ns`

Interpretation:

- Replacing the per-connection copied hash list plus linear `hashReq2` recomputation with a shared lookup table is a very large scale-path win.
- This specifically targets the “many active but mostly idle torrents” case, where inbound peer arrivals should not pay O(torrents) setup cost.

## Tracker HTTP Reuse Potential (ReleaseFast, 2026-04-01)

Measured against a tracker-like loopback HTTP server:

| Scenario | Result |
|----------|--------|
| Former fresh HTTP benchmark, `--iterations=2000` | `730731535 ns`, `704347260 ns` |
| `tracker_http_reuse_potential --iterations=2000` | `282904495 ns`, `272008017 ns` |

Interpretation:

- Reusing a single HTTP connection for repeated tracker-style GETs is about `2.5x` faster in this microbenchmark and eliminates the per-request allocator churn entirely.
- This is still a transport-level lower bound rather than the full production path. The daemon now uses a shared tracker executor with a persistent client, but the executor benchmark below is the honest end-to-end number to use for production comparisons.

## Tracker Announce Executor Snapshot (ReleaseFast, 2026-04-01)

Measured against the real tracker announce path, including request URL building and bencode response parsing:

| Scenario | Result |
|----------|--------|
| Former fresh announce benchmark, `--iterations=2000` | `849301098 ns`, `879521023 ns` |
| `tracker_announce_executor --iterations=2000` | `427559358 ns`, `449506041 ns` |

Interpretation:

- The production daemon path now has a measured win, not just a transport microbenchmark. Sharing tracker I/O and reusing the executor-owned HTTP connection cuts loopback announce time by roughly `1.9x` to `2.0x` on this host.
- The executor-backed path keeps a small amount of live memory at the end of the workload because the persistent client still owns its reusable tracker connection and host metadata.
- This pass still does not run tracker jobs on the shared peer `EventLoop` ring. The current HTTP helper is synchronous, so moving tracker jobs onto that ring would require a dedicated async state machine rather than this executor model.

## Sparse Registry Snapshot (ReleaseFast, 2026-04-01)

Synthetic workload deltas from the active-registry and peer-bookkeeping pass:

| Scenario | Before | After |
|----------|--------|-------|
| `tick_sparse_torrents` | 2.80e9 ns | 1.09e7 ns |
| `peer_churn` | 1.13e9 ns | 3.81e6 ns |
| `sync_delta` | 4,229,117 allocs, 3.26e10 ns | 4,228,317 allocs, 3.21e10 ns |

Interpretation:

- `tick_sparse_torrents` improved because the shared loop now walks dense torrent/peer membership lists instead of cross-product scans over all torrents and peers.
- `peer_churn` improved because peer-list membership checks now use per-peer indices instead of linear duplicate scans.
- `sync_delta` only moved modestly; the cached categories/tags JSON removes some churn, but the poll path is still dominated by torrent snapshot materialization.

## Live `/sync` Stats Snapshot (ReleaseFast, 2026-04-01)

Measured with a shared-loop `SessionManager` workload that stresses `getAllStats()` directly:

| Scenario | Before | After |
|----------|--------|-------|
| `sync_stats_live --iterations=1 --torrents=10000 --peers=1000 --scale=20` | `19509532 ns` | `4886050 ns`, repeat `4046868 ns` |
| `sync_delta --iterations=200 --torrents=10000` | `3.26e10 ns` | `3.19e10 ns` |

Interpretation:

- The live stats path was still paying to rescan torrent peer byte counters even after the sparse registry pass. Caching cumulative upload/download byte totals in `TorrentContext` removes that hot traversal directly.
- The isolated stats workload shows the real win clearly, roughly `3.5x` to `4x` on this host. The full `/sync` delta path improves more modestly because it still spends most of its time allocating snapshots and serializing JSON.
- This pass is intentionally narrower than a full torrent hot-summary registry. It addresses the measured hot spot first and leaves a denser registry for a follow-up if `/sync` still dominates.

## Seed / uTP Experiment Surfaces (ReleaseFast, 2026-04-01)

New benchmark-only workloads added in this pass:

| Scenario | Result |
|----------|--------|
| `piece_buffer_cycle --iterations=5000` | before: `356068992 ns`, `50000` allocs, `27.9 GB` allocated; after: `239873 ns`, repeat `206658 ns`, `11` allocs, `5.59 MB` retained bytes |
| `seed_plaintext_burst --iterations=500 --scale=8` | before: `30384358 ns`, `27940324 ns`, `28669060 ns`; after piece-buffer ownership: `10659949 ns`, `12832968 ns`, `501` allocs, `276 KB`; after pooled send state: `6933360 ns`, repeat `6796282 ns`, `2` allocs, `672 B` retained |
| `seed_send_copy_burst --iterations=200 --scale=8` | `59303132 ns`, `54058775 ns`; `200` allocs, `26.2 MB` transient bytes |
| `seed_sendmsg_burst --iterations=200 --scale=8` | `45529205 ns`, `39205524 ns`; `400` allocs, `72 KB` transient bytes |
| `seed_splice_burst --iterations=200 --scale=8` | `180185989 ns`; `0` allocs |
| `utp_outbound_burst --iterations=200 --scale=64` | `81276385 ns`, `110159182 ns`, `90773293 ns` |

Interpretation:

- `piece_buffer_cycle` measures the production `createPieceBuffer()` / `releasePieceBuffer()` path directly. Pooling common size classes plus wrapper reuse removes almost all piece-buffer allocation churn after warmup.
- `seed_plaintext_burst` is now the production plaintext upload path. Refcounted piece buffers plus tracked vectored `sendmsg` already removed the large payload copy, and pooling the packed send state removed the remaining per-batch allocator churn. On this host the current path is about `4x` faster than the original copy baseline and about `1.8x` faster than the first `sendmsg` landing.
- `seed_sendmsg_burst` is the clearest syscall win so far for plaintext seeding. On the same loopback TCP shape as the contiguous-copy benchmark, vectored header + payload send improved wall-clock time by about `23%` to `33%` and cut transient bytes from `26.2 MB` to `72 KB`.
- `seed_splice_burst` shows why `sendfile` / `splice` are a poor fit for the current BitTorrent upload path. The protocol still needs a per-block header send, `splice(2)` still requires a pipe on one side, and the measured prototype was much slower than either copy or vectored `sendmsg`.
- `READ_FIXED` / `WRITE_FIXED` are not the first lever for this path. They can help if piece-read buffers are pre-registered, but they do not solve message framing or the need to keep piece pages alive until the socket-send CQE arrives.
- Pooling the tracked vectored send blocks removed the last steady-state allocator churn from the plaintext batch path after warmup. `sendmsg_zc` is still optional future work only if real swarm traces show the current plaintext path remains hot.
- The piece cache is now reusable rather than bump-only. Freed pooled piece buffers return to the mapped cache and adjacent free ranges merge back together instead of exhausting the cache after one pass. The mapping can still be hinted with `MADV_HUGEPAGE`, but it no longer depends on explicit `MAP_HUGETLB` provisioning.
- `utp_outbound_burst` is a real loopback UDP path benchmark. A first queue-cleanup prototype removed allocator churn but did not produce a stable wall-clock win, so it was not kept in production.

## Interpretation Notes

- A minimal-client build that still shows `read`, `write`, `connect`, `recvfrom`, or `sendto` is expected until the networking and storage paths are moved to `io_uring`.
- Treat unexpected `openat`, `statx`, `futex`, or timer-heavy behavior as prompts to inspect startup, buffering, and lock behavior.
- Record which command was run and what changed in [DECISIONS.md](../DECISIONS.md) when a profiling pass leads to a design choice.
