# Runtime metrics for local support and Prometheus

`varuna-ctl metrics` and authenticated `GET /metrics` share a bounded
[Prometheus text report](../docs/metrics.md). Users can send two snapshots
without installing a collector. Monotonic uptime supplies the time between
samples. A collector can use a dedicated read-only credential. All labels
come from fixed sets.

## What changed

- Count payload over the lifetime of the daemon, including after removal.
  Retain packet pressure across listener replacement. Distinguish a cold
  cache, a discarded return, a fallback and a refusal. See
  `src/io/event_loop.zig:1257,2102,2163`, `src/io/downloading_piece.zig:440`,
  `src/io/buffer_pools.zig:32,504,609` and `src/io/peer_policy.zig:266`.
- Read CPU time for the Linux process and the serving thread on demand.
  Coalesce procfs reads through the shared I/O backend. Wait at most one
  HTTP retry for a fresh estimate. A late read leaves the rest usable.
  See `src/io/process_memory.zig:20,57,105`, `src/rpc/handlers.zig:64` and
  `src/rpc/metrics.zig:67,80,109,163,182,204,225`.
- Preserve the text through the CLI. See `src/ctl/main.zig:86` and
  `src/automation/main.zig:1871`.

## Measurements

With a synthetic 8 MiB transfer between two debug daemons on loopback,
each side counted exactly 8,388,608 bytes and the file matched. The
receiver recorded 87 cache hits and 41 misses for 128 pieces. It had no
discards or send pool exhaustion. A miss alone does not show a pool is
too small. The 13,440-byte report contained 107 samples across 73 metric
families. Two CLI captures gave 3.330 seconds between readings and 2.004
process CPU seconds, or 60.2% of one core. The event-loop thread accounted
for 0.292 CPU seconds, or 8.8% of one core. The other 51.4 percentage
points include all worker threads. A profile would be needed to attribute
that time to particular functions. Use the release measurements for overhead.

### Cost on this Linux host

An otherwise idle release daemon on io_uring served 2,000 successive
bearer-authenticated loopback GETs using the shared memory sample. The
change in process CPU time was 44.9 µs per request, including any idle
work. Client wall time was 0.215 ms at the median and 0.477 ms at p99.
Seven further requests spaced 1.1 seconds apart took a median 20.82 ms.
All seven returned RSS. The extra wait is the existing HTTP retry while
other requests can run. Scrapes several seconds apart usually take that
path. These are local measurements on a shared machine.

For the [synthetic workloads](../perf/README.md#runtime-metrics) I used
Zig 0.17.1, fast optimization, system BoringSSL and 11 alternating pairs
on logical CPU 7 of an i5-1235U. An earlier run on a shared
core had large timing swings. With 50,000 requests per run, median
handler time was 4.58 µs for one torrent and 4.42 µs for 10,000 with one
peer. Both used zero parent allocations during the timed loop. This
measures session lookup, counters, CPU samples, rendering and arena reset.
It excludes fixture setup, HTTP, logging destinations, real hash workers
and the procfs read. See `src/perf/workloads.zig:1658`.

For transfer costs without scraping, compare `46ae0e13` with `ed21a4b4`.
The table shows median CPU per iteration, including startup, and the
median of 11 paired percentage changes. Both builds returned identical checksums and allocation counts.

| Workload | Baseline CPU | Metrics CPU | Paired change | Allocations per run |
| --- | ---: | ---: | ---: | ---: |
| Piece buffer, 1,500,000 cycles | 142.56 ns | 146.70 ns | +2.56% | 11 |
| Plaintext seed, 10,000 bursts of eight blocks | 50.46 µs | 49.92 µs | −1.12% | 2 |

Allow for a small buffer accounting cost. The seed result is within run
variation. Neither microbenchmark predicts the change in swarm throughput.

## Checks and limits

- `nix develop .#performance-tools -c zig build verify` passed 38 checks,
  including TCP and uTP under syscall tracing, property tests with
  `-Dproperty-cases=2000`, CLI integration and qBittorrent compatibility.
- `promtool` 3.16.0 accepted the HTTP and CLI reports, the scrape configuration
  syntax and all nine PromQL examples. A temporary Prometheus 3.17.0 scraped
  the loopback daemon with the example job at a one-second interval and
  returned data for every query. The synthetic name, path, peer IP and
  info hash were absent. A token worked only on the exact metrics path.
- Linux io_uring and epoll_posix returned current RSS. Under contention a
  late epoll_posix read was marked unavailable and the next scrape recovered.
  epoll_mmap omits the procfs estimate. Pool bytes and RSS overlap.
- Simulation covers credential scope, a delayed read, sample expiry, shutdown
  and listener replacement. The three seeded mistakes were detected. See
  `tests/api_endpoints_test.zig:963`, `tests/properties/parsers.zig:393`,
  `tests/mutants.zon:6` and `src/automation/syscall_policy.zig:254`.

Next measure event-loop lag and sampled disk and hash queue latency.
Keep high-cardinality detail in the management API and compare CPU profiles
when aggregate process and thread time do not explain a stall. See the
[remaining priorities](../docs/metrics.md#what-to-measure-next).
