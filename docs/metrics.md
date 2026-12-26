# Runtime metrics

To investigate a running daemon, start with two snapshots. Varuna only
answers requests. It stores no history and sends nothing to the project.

```sh
varuna-ctl metrics > before.prom
# Reproduce the problem, then take another snapshot.
varuna-ctl metrics > after.prom
```

Use the CLI on the daemon's machine with the usual WebAPI configuration.
No monitoring service or new configuration is needed. Read the `# HELP`
lines or filter the samples with `grep '^varuna_' after.prom`. If installed,
`promtool check metrics < after.prom` checks the format.

For a support request, include the two files, Varuna build or commit,
OS, I/O backend and what you were doing. A third sample after the workload
stops helps distinguish reuse from continued growth. A single sample can
show a past peak or exhaustion. It cannot date the event or measure a rate.

To compare two files without Prometheus, check that `varuna_start_time_seconds`
stayed the same and that `varuna_uptime_seconds` increased. Subtract the first
uptime from the second to get the interval. This clock excludes suspend time.
Divide each counter change by that interval. For example, an extra 6 CPU
seconds and 60 MiB received over 30 seconds mean 20% of one core and 2 MiB/s.
Use samples from the same process and discard an interval if counters fell.

Review the files before sharing. They reveal activity levels, byte totals,
start time and some limits. There are no torrent identifiers, peer addresses,
tracker URLs, paths, log messages, request parameters or credentials. Share
only the response body. Keep the configuration, tokens, cookies and full
logs private.

## Scrape with Prometheus

`GET /metrics` uses the existing WebAPI listener and binding policy.
A valid WebAPI session works. For continuous monitoring, give Prometheus
a separate read-only bearer token. This avoids renewing sessions or giving
the collector the management password. Bearer access is disabled by default.

1. Generate 32 random bytes encoded as 64 hexadecimal characters, for example
   with `openssl rand -hex 32`. Store the same value in the daemon configuration
   and in a file readable by Prometheus. Protect both files. Put only the value
   in the credentials file.
2. Add the setting under the existing `[daemon]` table and restart Varuna.
   Substitute the generated value for the placeholder. Invalid lengths and
   non-hex characters are rejected at startup.

```toml
[daemon]
metrics_token = "<replace with 64 hex characters>"
```

3. Add a scrape job. This example assumes both processes share a loopback
   interface and the WebAPI uses its default port.

```yaml
scrape_configs:
  - job_name: varuna
    scrape_interval: 30s
    metrics_path: /metrics
    authorization:
      type: Bearer
      credentials_file: /etc/prometheus/varuna.token
    static_configs:
      - targets: ['127.0.0.1:8080']
```

Use the [Prometheus HTTP configuration](https://prometheus.io/docs/prometheus/latest/configuration/configuration/#http_config)
for credentials. The daemon serves plain HTTP. Keep it on loopback or use
a protected connection such as a TLS proxy for remote monitoring. Expose
only the exact metrics route through the proxy. Anyone with a token can see
the aggregates. To revoke it, remove or replace the setting and restart.
The token cannot create a session or authorize any other route. Query
parameters are unsupported. A denied request returns 403, an authorized
non-GET request returns 405 and a missing event loop returns 503.

## Read a report

Counters end in `_total` and increase over the daemon lifetime. Gauges can
fall. Peak gauges retain short bursts after the pressure subsides. Repeated
polls preserve all counters. Some series are absent when the corresponding
subsystem or OS facility is unavailable. The table omits the `varuna_` prefix.

| Question | Where to look | How to interpret it |
| --- | --- | --- |
| Is the event loop CPU-bound? | `process_cpu_seconds_total`, `event_loop_cpu_seconds_total` | Divide each change by elapsed seconds. A change of 45 over 30 seconds is 1.5 cores. The event-loop thread is included in the process. A busy loop with idle workers warrants a profile of the loop. The remainder includes hashing, SQLite and other threads. |
| How much is resident now? | `process_resident_memory_bytes`, `process_resident_by_type_bytes`, `process_peak_resident_memory_bytes` | Compare anonymous, file and shared memory with the workload. Anonymous memory includes the heap, stacks and anonymous mappings. The breakdown describes the same RSS. The peak and current estimates can differ slightly even at a high water mark. |
| Is the host under pressure? | `process_major_page_faults_total`, `process_involuntary_context_switches_total` | Compare rates with throughput and CPU. These signals alone cannot attribute a stall to a disk, scheduler or memory limit. |
| Is payload moving? | `payload_received_bytes_total`, `payload_submitted_bytes_total`, `torrents`, `peer_slots_used`, `peer_connections_*` | Receive accounting includes accepted peer blocks and web-seed payload. Upload accounting is at submission. Neither represents confirmed delivery, total network traffic or verified file size. Imports, rechecks and removal leave the counters alone. |
| Where is download memory held? | `download_bytes{stage}`, `download_limit_bytes`, `admission_deferrals_total{reason}` | Compare assembly, verification, writing and web reservations. A full downstream budget delays new claims. Prefetch also considers partial pieces. The limits are soft so that existing work can finish. A deferral counts a failed check, including retries. |
| Are idle buffers useful? | `cache_retained_bytes{pool}`, `download_cache_*`, `cache_allocations_total`, `cache_discards_total` | A miss can be a cold start or an uncacheable length. Discards count eligible returns beyond an idle capacity. Routine download trimming is separate. Look for sustained misses together with discards before increasing retention. |
| Are uploads using the heap? | `upload_buffer_bytes{storage}`, `upload_buffer_peak_bytes`, `upload_mapping_*`, `upload_heap_allocations_total`, `upload_limit_bytes` | The mapping size includes unused address space. A mapping miss may reuse an idle heap buffer. Compare mapping misses with actual allocations. Live upload buffers include size-class rounding and buffers pinned by sends. |
| Are sends running out of slots? | `send_pool_bytes`, `send_slots_*`, `send_pool_exhaustions_total` | A full small-message pool permits fallback. Oversize messages bypass it. Exhausting pending-send records can prevent submission. Compare peaks with capacity even when current use is low. |
| Did uTP run out of room? | `utp_packet_*` | Compare small and MTU slot occupancy with the matching slab capacity. One class can run out while another is empty. A failed growth can also count as an allocation failure. Current gauges cover the attached listener. Peaks and counters survive replacement. |
| Are files or hashes backing up? | `data_file_*`, `pending_piece_*`, `hash_jobs`, `hash_jobs_capacity`, `hash_workers`, `recheck_*` | The file pool includes handles opening or closing and excludes other process descriptors. Hash jobs include running work and results waiting for collection. Recheck memory includes reads and hashing. Compare write backlog with the download writing stage. |
| Is monitoring or logging itself struggling? | `api_clients`, `api_slab_bytes`, `api_spill_*`, `api_spills_total`, `api_refusals_total`, `log_*` | A scrape uses one WebAPI slot. Spills count individual allocations past the slab. Refusals count allocation attempts that reached a budget. Log loss is per destination. See [delivery diagnostics](logging.md#monitoring-delivery) for severity and fallback details. |

**Do not add the memory gauges to estimate RSS.** A live mapped upload is
part of the mapping. A web reservation may overlap a copied piece. File
mappings may be only partially resident. The report does not attribute every
allocator page, kernel socket buffer, SQLite page, torrent manifest or peer
structure. If anonymous RSS grows after the visible pools settle, compare
successive idle samples and use the [allocation census](../perf/libc-allocations.md)
or [profiling tools](../perf/README.md) to narrow it down.

### Useful PromQL

Process CPU as a percentage of one core, then the event-loop share on the
same scale. Process CPU can exceed 100%.

```promql
100 * rate(varuna_process_cpu_seconds_total[5m])
100 * rate(varuna_event_loop_cpu_seconds_total[5m])
```

Payload throughput in bytes per second, then pressure in the last 15 minutes.

```promql
rate(varuna_payload_received_bytes_total[5m])
rate(varuna_payload_submitted_bytes_total[5m])
increase(varuna_send_pool_exhaustions_total[15m])
increase(varuna_utp_packet_allocation_failures_total[15m])
rate(varuna_admission_deferrals_total[5m])
```

Resident memory and idle buffers in MiB. Plot them separately.

```promql
varuna_process_resident_memory_bytes / 1048576
varuna_cache_retained_bytes / 1048576
```

Start with trends during a known workload. Use [rate](https://prometheus.io/docs/prometheus/latest/querying/functions/#rate)
on counters before aggregating across instances. Prometheus's own `up` and
`scrape_duration_seconds` can show when a daemon stops answering. A stopped
event loop cannot report its own condition through this listener.

## Cost and sampling

The loop increments integers on existing transfer, cache and admission events.
No per-packet timestamps, allocation tracing, exporter thread or periodic
metrics timer is required. The handler reads existing counts and checks the
fixed 64 WebAPI slots. It does not enumerate torrents, peers, files, log
messages or packet slabs. It reserves 24 KiB in the request arena and fails
the whole response if it outgrows that bound. See the
[measurement procedure](../perf/README.md#runtime-metrics).

On Linux, two [getrusage calls](https://man7.org/linux/man-pages/man2/getrusage.2.html)
sample the process and the serving thread on demand. The current memory
estimate uses the first 2 KiB of [procfs status](https://man7.org/linux/man-pages/man5/proc_pid_status.5.html)
through the shared backend on io_uring and epoll_posix. A first authenticated
request opens one descriptor, retained until shutdown. Concurrent requests
share at most one read per second. A request waiting for that read yields
once for the existing 20 ms HTTP retry. The event loop continues servicing
other clients. A late, failed, incomplete or unavailable sample sets
`varuna_process_memory_sample_available` to zero and omits current RSS.
A fresh sample carries its age in seconds. These are inexpensive Linux
estimates. The mmap backend cannot map this procfs file. The simulator
uses injected data and never reads host process statistics.

## Why use Prometheus text first?

One [text format](https://prometheus.io/docs/instrumenting/exposition_formats/)
works with a local CLI, curl, promtool and a Prometheus server. Operators
choose whether to retain history. No service enrollment, remote destination,
push retries or credentials for the management API are required for scraping.
Use the WebAPI for per-torrent inspection and [structured logs](logging.md)
to explain individual failures.

| Alternative | When it would help | Tradeoff here |
| --- | --- | --- |
| Versioned JSON | Support bundles, typed local reports, multiple samples or native clients | Would need a second representation for scraping. Add a CLI conversion when a consumer needs one. |
| OpenMetrics | Exemplars, richer metadata or a collector requiring that protocol | Add explicit negotiation and framing if needed. The current endpoint always returns Prometheus text 0.0.4. |
| [OTLP](https://opentelemetry.io/docs/specs/otlp/) | Sites with an existing telemetry pipeline | Direct export needs transport, buffering, failure handling and configuration. An operator can bridge a scrape outside the daemon. |
| Host exporter or profiler | Machine limits, disk queue depth, CPU throttling, off-CPU time and exact call stacks | Complements the application metrics. The host cannot explain which Varuna pool deferred work. |
| Periodic log lines | Events immediately before an outage when no scraper is present | Always-on logging adds writes, retention policy and noise. Prefer explicit local capture first. |

## What to measure next

1. **Stalls and latency.** Record timer lateness against the scheduled
   deadline. Separate time asleep in the backend from time dispatching work.
   Measure disk reads, writes, fsync and verification from admission to
   completion on a sampled subset. Start with a small number of fixed
   [histogram buckets](https://prometheus.io/docs/practices/histograms/)
   and report sample counts. Include time spent waiting in a queue separately
   from service time. Benchmark the timing calls before enabling them.
2. **Reliability.** Count verification outcomes, waste, disk retries by
   bounded error category, and failed submissions. Publish the resume
   writer's queued bytes, oldest pending ticket age, rejected changes and
   disk-full state from its owner. Never query SQLite during a scrape.
3. **Network and discovery.** Compare attempts, handshake outcomes, timeouts
   and retransmits by transport. Track DNS fallback, proxy failures, tracker
   outcomes by protocol, DHT queue drops, and metadata or web-seed retries.
   Use fixed categories and keep endpoint-specific investigation in the
   authenticated WebAPI.
4. **Collection and API.** Maintain torrent counts by state on transitions,
   including restore, failure and removal. Reconcile against simulated
   session lists. Count completed API requests by route group and status
   class, with latency measured once across retries and streamed responses.
5. **Memory attribution and offline evidence.** Add owner-maintained totals
   for manifests, piece maps, per-peer queues, SQLite backlog and the largest
   remaining allocations. Consider an opt-in bounded CLI recording with
   elapsed time and build information for intermittent stalls. Keep capture
   local and inspectable, and test redaction with synthetic private data.

Follow the [instrumentation guidance](https://prometheus.io/docs/practices/instrumentation/)
on bounded labels. Every new metric needs a unit, owner, reset rule and
diagnostic question. Keep totals independent of WebAPI polling.
