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

Both destinations use the same format and threshold. Levels in increasing
order are `debug`, `info`, `warn` and `error`. Formats are `logfmt` and `json`.
Omit `file` for stderr alone. Set `console = false` for file alone. Disabling
both is a configuration error.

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
Redirect stderr to see diagnostics as they happen.

## Overload and failure

- Each destination has room for 128 records and one 32 KiB batch. A record
  fits in 4096 bytes including its newline. If a field overflows, the
  encoder omits it and subsequent fields and adds `truncated=true`. An
  oversized message gets a short replacement.
- When a queue fills, the producer counts the new record as dropped for
  that destination. The next batch reports `scope=logging`, `msg="log queue full"`,
  `destination` and `dropped`. The warning bypasses the level filter and
  the queue. It needs no further producer. Check both destinations since
  one can fall behind independently.
- A short write retries the remaining bytes. A zero write or an error
  disables that destination. A console write has a one-second deadline on
  Linux io_uring. The readiness backends use a timed poll in their existing
  file pool. The remaining destination reports `msg="log write failed"`,
  including the reason, unwritten bytes and queued record count. If a file
  was the sole destination, the daemon switches to stderr and replays
  from the first unfinished record. A failed file can end with a partial
  line. Restart to reopen a failed destination.
- If all outputs fail during operation, transfers continue, the WebAPI
  status history gains a critical entry and the daemon exits nonzero on
  shutdown. No logger can deliver a loss count to an unwritable destination.
  On normal shutdown the daemon drains accepted batches and closes the
  file. There is no per-record fsync. A crash, forced exit or power loss
  can lose records, including pending warnings.

## Writing a diagnostic

```zig
const log = @import("logging").scoped(.tracker);
log.warn("announce failed", .{ .host = host, .torrent_id = id, .reason = err });
```

Use a stable message and pass values as named fields. Keep identifiers
first so they survive an oversized detail field. Avoid expensive argument
construction since Zig evaluates arguments before the level check.
[The facade](../src/logging.zig) filters and encodes on the calling thread
using fixed storage. A `Sink` borrows one complete line until its `send`
returns. An adapter that retains it must copy the bytes. A different
encoder can replace `encode` without changing callers. The standard logger
bridge also handles messages from dependencies.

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

A systemd service with `StandardError=journal` can already forward these
lines as [journal messages](https://man7.org/linux/man-pages/man7/systemd.journal-fields.7.html).
A collector can parse `MESSAGE` as JSON or logfmt. Native journal fields
are deferred. They would need an adapter before line encoding to map
`msg` to `MESSAGE`, severity to `PRIORITY` and application fields to
`VARUNA_*`, plus backend-managed transport. A byte sink alone lacks those
typed fields.
