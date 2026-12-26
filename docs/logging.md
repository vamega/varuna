# Structured logging

By default the daemon writes logfmt to stderr at `info` and above. To also
append JSON to a file, put this in `varuna.toml` and restart the daemon.

```toml
[logging]
level = "info"
format = "json"
console = true
file = "/var/log/varuna/events.log"
```

Stderr and the file share a format. All outputs share a level threshold. Levels in increasing
order are `debug`, `info`, `warn` and `error`. Formats are `logfmt` and `json`.
Omit `file` for stderr alone. Set `console = false` for file alone. At least
one of stderr, a file or the [systemd journal](#systemd-journal) must be enabled.

Create the parent directory first and give the daemon write access. Paths
are literal, relative to the working directory unless absolute. The daemon
opens the file once with append and no-follow flags. A newly created file
has mode 0600 subject to the umask. Existing permissions stay in effect.
Use a dedicated path outside the download tree. Restart after rotating the
file. Failure to open the requested file stops startup with a diagnostic on
stderr. Configuration errors before settings load use the defaults.

## Reading events

Each line is a single record. `ts_ms` is Unix time in milliseconds. Combine
`scope` and `msg` with fields such as `info_hash`, `torrent_id`, `address`,
`host` and `reason`. For example, the same event can look like either of
these lines.

```text
ts_ms=1798000000000 level=warn scope=tracker msg="announce failed" host=tracker.example.org torrent_id=42 reason=Timeout
{"ts_ms":1798000000000,"level":"warn","scope":"tracker","msg":"announce failed","host":"tracker.example.org","torrent_id":42,"reason":"Timeout"}
```

For JSON, filter errors and loss reports with
`jq -c 'select(.level == "error" or .dropped > 0 or .truncated == true)' events.log`.
For logfmt, a Loki query might use `{job="varuna"} | logfmt | level="error"`.
Keep high-cardinality values such as torrent IDs in the records.

JSON retains integer and boolean types. The encoder quotes strings as
needed in logfmt, escapes control characters and represents high bytes in
malformed UTF-8 as Unicode escapes. Logs can include private paths, torrent
names, hashes and IP addresses. Protect the file and restrict access to
forwarded logs. Log tracker hosts only. Never add credentials, complete
announce URLs, magnet links, cookies or raw requests to fields.

Daemon diagnostics are separate from the short authenticated
[WebAPI status history](api-compatibility.md#log). Command results, help,
terminal screens, test reports and simulator protocols keep their own text
formats. CLI errors go to stderr. The control and terminal clients use the
configured format after reading configuration. The standalone tools use
the default format. Clients never append to the daemon's file. The terminal
client buffers up to 16 KiB of diagnostics while drawing on a terminal,
then prints them and any overflow count when the screen is restored.
The terminal buffer leaves 4 KiB for each higher severity. Redirect stderr
to see diagnostics as they happen.

## Systemd journal

On Linux, edit the existing `[logging]` section of the daemon's TOML
configuration and restart Varuna. Use this for the journal alone.

```toml
[logging]
level = "info"
console = false
journal = "native"
```

To keep a separate file, add `format = "json"` and
`file = "/var/log/varuna/events.log"` to that same section and create
the writable parent directory. Leave `console` on only if you want a
second copy on stderr. Many systemd units already send stderr to the
journal, so both can appear in the same journal with different priorities.

| `journal` | What journald receives |
|---|---|
| `"off"` (default) | No direct journal traffic. |
| `"native"` | Human-readable `MESSAGE`, plus individual `VARUNA_*` fields. |
| `"json"` | One JSON object in `MESSAGE`. |
| `"logfmt"` | One logfmt line in `MESSAGE`. |

All three enabled modes set `SYSLOG_IDENTIFIER=varuna` and the standard
[PRIORITY field](https://www.freedesktop.org/software/systemd/man/latest/systemd.journal-fields.html).
The journal adds fields such as `_SYSTEMD_UNIT` and `_PID`. The mode is
independent of the console and file `format`.

| Varuna level | Journal priority | Alloy keyword |
|---|---|---|
| `debug` | 7 | `debug` |
| `info` | 6 | `info` |
| `warn` | 4 | `warning` |
| `error` | 3 | `error` |

Native mode uses `MESSAGE` for `msg`. Each other key gets the prefix
`VARUNA_` and an uppercase name. For example, a tracker warning has
`PRIORITY=4`, `VARUNA_LEVEL=warn`, `VARUNA_SCOPE=tracker`,
`VARUNA_TS_MS=1798000000000`, `VARUNA_TORRENT_ID=42` and
`VARUNA_REASON=Timeout`. Journal values are bytes. Choose JSON if downstream
software needs number and boolean types in the message.

Replace `varuna.service` throughout this guide with your system unit.
For a daemon run outside a unit, use `journalctl -t varuna`.

```sh
# Inspect priority, message and native fields from the last ten direct entries
journalctl _SYSTEMD_UNIT=varuna.service _TRANSPORT=journal -n 10 -o json-pretty

# Warnings and errors in any journal mode
journalctl -u varuna.service -p warning

# Exact field matches in native mode
journalctl -u varuna.service VARUNA_SCOPE=tracker VARUNA_TORRENT_ID=42

# Parse the message in JSON mode
journalctl _SYSTEMD_UNIT=varuna.service _TRANSPORT=journal -o cat | jq 'select(.scope == "tracker")'
```

Varuna connects to `/run/systemd/journal/socket` during startup. To use a
different local receiver, set `journal_socket` to its absolute Unix datagram
socket path. The daemon fails startup if it cannot connect to an explicitly
configured journal. Check the socket path and service permissions in that
case. After startup, [reconnection is automatic](#journal-recovery).

The daemon uses the [native protocol](https://systemd.io/JOURNAL_NATIVE_PROTOCOL/)
on the shared I/O backend. Each write carries one complete entry of at most
4096 bytes including the envelope. A value containing a newline or NUL
uses a length prefix in native mode. A successful write means the socket
accepted the entry. Journald may still [rate limit](https://man7.org/linux/man-pages/man5/journald.conf.5.html)
or rotate records. Track collector failures separately from Varuna counters.

### Journal recovery

A write has a one-second deadline. If it times out or the receiver goes
away, Varuna retains that whole entry. The daemon opens a fresh socket at
the configured path after 1 second, then after 2, 4, 8, 16, 32 and finally
60 seconds between failures. It continues retrying at the one-minute cap.
Only a successful write resets the delay. Other outputs and transfers
continue during the wait.

The original entry goes first. Later records keep their order, timestamps
and priorities. During a long outage the [bounded queue](#overload-and-failure)
can overflow. Check `journal.dropped_by_level` while the journal is down.
On recovery the journal receives a loss report if records were dropped.
The authenticated WebAPI history at `/api/v2/log/main` reports the outage
and recovery. See [delivery counters](#monitoring-delivery) for details.

If shutdown begins during backoff, Varuna skips the remaining delay and
makes one final attempt. If an attempt is already in progress, it finishes
that attempt. A further failure ends journal delivery.
The queue lives in memory and does not survive a process restart.

## Forwarding journal priority to Loki

Choose **one** collector. Each example reads `varuna.service` and sends
native fields and severity to a local Loki instance. Substitute your
Loki address and configure TLS and authentication for your deployment.
Grant the collector's service account permission to read the system
journal. Check access by running `journalctl _SYSTEMD_UNIT=varuna.service -n 1`
as that account. Restart the collector after changing group membership.

All three inputs read `PRIORITY`. The examples preserve it explicitly. Keep
high-cardinality values such as torrent IDs and peer addresses in the
message or [structured metadata](https://grafana.com/docs/loki/latest/get-started/labels/structured-metadata/).
Vector and Fluent Bit require Loki to accept structured metadata for these
examples. Review the journal fields you forward for private data.

### Grafana Alloy

[Alloy's journal source](https://grafana.com/docs/alloy/latest/reference/components/loki/loki.source.journal/)
forwards `MESSAGE` by default. It removes internal journal labels before
forwarding. Apply the rules on the source to retain the numeric priority
and level name. Check Alloy's documented `adm` and `systemd-journal` group
requirements on your distribution.

```hcl
loki.write "varuna" {
    endpoint {
        url = "http://127.0.0.1:3100/loki/api/v1/push"
    }
}

loki.relabel "priority" {
    forward_to = []
    rule {
        target_label = "job"
        replacement  = "varuna"
    }
    rule {
        source_labels = ["__journal_priority"]
        target_label  = "priority"
    }
    rule {
        source_labels = ["__journal_priority_keyword"]
        target_label  = "level"
    }
}

loki.source.journal "varuna" {
    matches        = "_SYSTEMD_UNIT=varuna.service"
    format_as_json = true
    relabel_rules  = loki.relabel.priority.rules
    forward_to     = [loki.write.varuna.receiver]
}
```

This includes the whole journal entry. To keep selected fields only,
set `format_as_json = false` and relabel fields like
`__journal_varuna_scope`. For JSON and logfmt modes, set it to false to keep
the original line ready for LogQL's `| json` or `| logfmt`. The example
uses `level="warning"` for priority 4. The original line uses `level=warn`.

### Vector

[Vector's journald source](https://vector.dev/docs/reference/configuration/sources/journald/)
uses `journalctl`. Make sure it is available to Vector. This TOML sends the
full event to the [Loki sink](https://vector.dev/docs/reference/configuration/sinks/loki/)
and attaches priority to each line.

```toml
[sources.varuna]
type = "journald"
include_units = ["varuna.service"]

[sinks.varuna_loki]
type = "loki"
inputs = ["varuna"]
endpoint = "http://127.0.0.1:3100"
encoding.codec = "json"
labels.job = "varuna"
structured_metadata.priority = "{{ PRIORITY }}"
```

Vector puts `MESSAGE` in `message`. Set `encoding.codec = "text"` for
Varuna's JSON or logfmt line alone. The priority mapping still applies.

### Fluent Bit

[Fluent Bit's systemd input](https://docs.fluentbit.io/manual/data-pipeline/inputs/systemd)
retains `PRIORITY` and the native fields. This classic configuration
routes only the matching tag to the
[Loki output](https://docs.fluentbit.io/manual/data-pipeline/outputs/loki).

```ini
[INPUT]
    Name           systemd
    Tag            varuna
    Systemd_Filter _SYSTEMD_UNIT=varuna.service

[OUTPUT]
    Name                loki
    Match               varuna
    Host                127.0.0.1
    Port                3100
    Labels              job=varuna
    Line_Format         json
    Structured_Metadata priority=$PRIORITY
```

If the input lowercases keys, use `$priority`. The JSON record includes
`MESSAGE`. With Varuna's JSON or logfmt mode, parse that field a second
time to access its contents.

### Check delivery

In Loki, query `{job="varuna"} | priority="4"` for warnings. Use
`{job="varuna"} | json | VARUNA_SCOPE="tracker"` to find native tracker
events. If no events arrive, compare the unit name, collector permissions,
and time range with `journalctl`. Check the collector's own logs for
rejected requests. Varuna cannot observe a failed forwarder.

## Overload and failure

- Each destination has room for 128 records and a 32 KiB staging buffer.
  Each record fits in 4096 bytes including framing. If a field overflows,
  the encoder omits it and subsequent fields and adds `truncated=true`
  (`VARUNA_TRUNCATED=true` in native mode). An oversized message gets a
  short replacement.
- Each destination admits records according to its current queue depth.
  Debug stops at 96 occupied slots, info at 112 and warnings at 120. Errors
  can use all 128 slots. This leaves room for eight warnings and eight
  errors during an info flood. Accepted records keep their order. Once
  the queue drains below a level's threshold it accepts that level again.
- A rejected record increments that destination's overflow count. A
  diagnostic reports `scope=logging`, `msg="log queue full"`, `destination`,
  `dropped` and `dropped_debug`, `dropped_info`, `dropped_warn`, `dropped_error`.
  These are counts since the previous report. The report has severity
  `error` if any error was lost and `warn` otherwise. It bypasses the level
  filter and the queue, even if no more records arrive. During sustained
  overload the journal alternates notices with queued records.
- A short console or file write retries the remaining bytes. A short
  journal write fails the destination so a suffix can never become a new
  entry. Other journal errors trigger [automatic recovery](#journal-recovery).
  A zero write or error disables a console or file destination. Console and
  journal writes have a one-second deadline on Linux io_uring. The
  readiness backends use a timed poll in their existing
  file pool. Each surviving destination reports `msg="log write failed"`,
  including the reason, unwritten bytes and queued record count. If a file
  was the sole destination, the daemon switches to stderr and replays
  from the first unfinished record. A failed file can end with a partial
  line. Restart to reopen a permanently failed destination.
- If all outputs fail during operation, transfers continue, the WebAPI
  status history gains a critical entry and the daemon exits nonzero if
  all outputs are still unavailable at shutdown.
  On normal shutdown the daemon drains accepted batches and closes the
  file and journal socket. There is no per-record fsync. A crash, forced
  exit or power loss can lose records, including pending warnings.

## Monitoring delivery

Poll `GET /api/v2/varuna/log/stats` with an authenticated WebAPI session.
For example, with a cookie file from login, the following prints queue
occupancy and loss by level for each configured destination.

```sh
curl -fsS -b cookies.txt http://127.0.0.1:8080/api/v2/varuna/log/stats |
  jq '.queue_capacity as $size | {console, file, journal} | to_entries[] |
      select(.value != null) | {destination: .key, state: .value.state,
        percent_full: (100 * .value.queue_depth / $size),
        losses: .value.dropped_by_level, retries: .value.retry_attempts,
        delay_ms: .value.retry_delay_ms, recoveries: .value.recoveries}'
```

Counters start at zero each time the daemon starts. Reading them never
acknowledges an overflow or resets a counter. The snapshot includes
`queue_capacity`, `admission_limits`, and `offered_by_level`. The latter
counts each record once after level filtering, before fan-out. Each of
`console`, `file` and `journal` is either `null` for an unconfigured output
or an object with the following fields.

| Fields | Meaning |
|---|---|
| `state` | `healthy`, `retrying`, `fallback_stderr` or `failed`. A file-only stream keeps its counters under `file` after switching to stderr. |
| `last_error`, `write_failures` | Most recent write or reconnect error name or `null`, and number of failed writes. The last error remains visible after recovery. |
| `retry_attempts`, `recoveries` | Journal reconnect attempts and outages ended by successful writes. Both are zero for other destinations. |
| `retry_delay_ms` | Scheduled backoff interval in milliseconds, zero during a retry or when healthy. This value stays fixed during the wait. |
| `queue_depth`, `queue_high_water` | Current and peak occupied slots, including producer reservations. A batch already removed for writing is separate. |
| `pending_bytes`, `write_in_flight` | Bytes remaining in the current batch and whether a write is outstanding. |
| `records_written`, `bytes_written` | Complete application records and bytes accepted by the backend. Bytes include internal notices and partial writes. |
| `dropped`, `dropped_by_level` | Cumulative losses for this destination. A permanently failed stream includes abandoned records and subsequent attempts. |
| `overflow` | The subset of losses due to queue admission limits. |

Compare consecutive counts to detect new losses. A record can reach one
destination while the other drops it. Adding their losses can count the
same record more than once. A fallback replay counts a completed record once.
Producers can log during a poll, so counts can briefly differ across
destinations. Responses contain no path, message text or raw log fields.

## Writing a diagnostic

```zig
const log = @import("logging").scoped(.tracker);
log.warn("announce failed", .{ .host = host, .torrent_id = id, .reason = err });
```

Use a stable message and pass values as named fields. Keep identifiers
first so they survive an oversized detail field. Avoid expensive argument
construction since Zig evaluates arguments before the level check.
[The facade](../src/logging.zig) filters and encodes on the calling thread
using fixed storage. A `Sink` gets the severity and borrows the requested
line and journal datagram until its `send` returns. An adapter that retains
either must copy the bytes. A different encoder can replace `encode`
without changing callers. The standard logger bridge also handles
messages from dependencies.

## Design choices

[The daemon consumer](../src/io/log_output.zig) submits at most one write
per destination per event-loop turn after transfer work. A batch stays
owned until its completion. Sequential [stream writes](https://man7.org/linux/man-pages/man3/io_uring_prep_write.3.html)
use the current file offset. A separate ring could isolate submission
and completion slots. It would need its own polling, wakeups and shutdown
coordination and would still share CPU time and the disk. Measure transfer
latency under sustained logging before adding it.

[Priority inversion](https://docs.kernel.org/locking/rt-mutex-design.html)
can occur when high-priority work waits for a lock held by a lower-priority
task that cannot run. Here producers reserve slots with atomics. If a
producer pauses before publishing, delivery can wait at its slot while
transfers keep running. Ring pressure and disk contention can still
increase latency. A synchronous write could stall all peers. Waiting on a
full queue from the event loop could deadlock its only consumer. The daemon
has no synchronous mode. A bounded queue, uninterrupted producers and
lossless delivery cannot all be guaranteed when the reader stops.

We reviewed three libraries.

- [log.zig](https://github.com/karlseguin/log.zig#important-notes) has
  reusable buffers, both encodings and a custom writer. Its documented
  attribute and pool exhaustion behavior would require extra checks for
  visible loss.
- [slog](https://github.com/sam701/slog) shows how scopes, levels and named
  fields keep call sites small. Varuna needs a single threshold.
- [zlog](https://github.com/hendriknielaender/zlog) has batching and
  redaction facilities. Its asynchronous runtime owns work that Varuna
  needs to schedule on the selected backend, including simulated I/O.

Varuna uses a small local implementation so completion lifetime, reporting
and shutdown stay under the existing event loop's control.
