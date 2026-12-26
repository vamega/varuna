# Varuna native API use cases

This is a design record. The proposed operations below have no public contract yet.
REST, GraphQL and other designs are open. The comparison baseline is qBittorrent
5.1.4 (WebAPI 2.11.4), which existing clients can continue to use through Varuna's
compatibility layer. See [current compatibility and extensions](api-compatibility.md).

## First use cases

### Preview cross-seed deletion

The compatibility request offers a list of torrent hashes and a yes/no flag for
deleting data. There is no preview or way to return individual file decisions
in that contract. [qBittorrent delete operation](https://github.com/qbittorrent/qBittorrent/wiki/WebUI-API-%28qBittorrent-5.0%29#delete-torrents).

Removing a torrent record leaves its files in place. When a client requests
data deletion, the normal policy removes only directory entries used exclusively
by the selected torrents. A native preview should report, for the entire
selection, which entries would be removed, which would be kept, and which other
torrents use each kept entry. Include stopped and restoring torrents and
account for jobs that are changing file locations. Report path, affected
torrent ID and name, and file length. A file's length does not predict how
much disk space will be freed.

For example, A and B both use `/seed/movie.mkv`. Removing A leaves that entry
for B. If C uses a separate hard link at `/imports/movie.mkv`, removal of
`/seed/movie.mkv` would leave C's entry and the underlying file contents intact.
Two directory entries can share an inode. Two path spellings can also reach a
single entry, for example through a symlink to its parent directory. Resolve
ownership by the entry that will be unlinked, and keep entries whose ownership
cannot be determined.

A client might ask to preview deletion of A and see that one unique subtitle
will be removed and two paths used by B will be preserved. It can then choose
to remove A and its unique data, remove A alone, or cancel. Revalidate the
approved entries and their ownership when executing. Report changes that
invalidate the preview and allow the client to request a new one.

Deleting shared entries too is a separate, explicit capability to consider.
The plan would identify torrents that would lose all wanted files and be paused,
as well as torrents that would lose some files and need priorities updated and
affected pieces invalidated. A piece can cross from a selected file into a
skipped file. Varuna currently stores those boundary bytes in the skipped file,
so this policy needs a way to keep deleted files absent before it can promise
that the remaining torrents will keep seeding. See [current piece storage](../src/storage/writer.zig).

### Plan, follow and recover a move

The qBittorrent location change accepts hashes and a destination and returns
an ordinary mutation response. Varuna already offers job IDs, progress,
cancellation and commit as extensions. [qBittorrent location change](https://github.com/qbittorrent/qBittorrent/wiki/WebUI-API-%28qBittorrent-5.0%29#set-torrent-location).
[Varuna move extensions](api-compatibility.md#async-file-move).

A future move preview can show every source and destination, conflicts, and
expected actions. Offer a different destination, or consider explicit reuse
only after verifying the required torrent pieces, including pieces that span
files. A move must never overwrite an existing destination implicitly. A
preview can go stale while the job is waiting or copying and another program
creates the destination. Enforce the no-overwrite rule during publication as
well. Retain source entries used by other torrents by copying or declining the
move.

Distinguish data safety from rollback. A same-filesystem rename changes a
file's location without copying it. Across filesystems the job stages and
syncs the copy, publishes it, and later unlinks the source. In either case
some files can already be at the destination when a later file fails. For
example, if the fourth file has a name conflict, report which three files
moved, which stayed at the source, and whether the operator can resume, roll
back, or select a different destination. Any recovery operation must check
current paths and preserve copies whose identity it cannot establish. Use the
same planning and execution rules for automatic completion moves, the native
API and compatibility calls. [Move implementation](../src/storage/move_job.zig).

### Diagnose runtime health and configuration

| Operator question | What a native API could expose |
| --- | --- |
| Why do new torrents fail to start? | File descriptors in use, soft and hard limits, peak and sample time, and usage by data files, sockets and other resources where measurable. Show usable headroom, the count of files waiting for capacity, and whether the service needs a higher limit. If a bounded file pool is available, show its configured capacity, open and pinned handles, and whether requests are waiting. |
| Which setting takes effect? | Effective and requested values, source (built-in default, startup config, saved API preference or temporary override), whether the value is saved or pending restart, and why a requested value was rejected or could not take effect. A reset should reveal the value underneath the override. For example, a temporary 10 MiB/s cap can revert to a persistent 50 MiB/s setting. |
| Is my peer port or network binding working? | Actual TCP and UDP listener addresses and ports, selected interface, missing interfaces, bind errors and retry state, which DNS backend uses the torrent interface, and whether the socket was supplied by systemd. Report local listening separately from verified external reachability. |
| Did this tracker receive my announce? | Per-tracker announce and scrape results, last attempt and last success, next retry, consecutive failures, current tracker selection and recent failover reason. Hybrid torrents may have independent results for their v1 and v2 swarms. Show the source and age of each count and distinguish unknown from zero. |
| Why is this torrent idle? | A specific wait reason such as queued for a slot, recovering a move, checking files, missing metadata, no reachable peers, or waiting for the configured interface. Expose the next relevant retry or operator action. |

qBittorrent exposes preference values and tracker status, tier, counts and
message. Varuna also has a torrent error message and connection-attempt counters.
The native additions above explain where a value came from or why a specific
operation stalled. Tracker URLs and errors can contain passkeys. Redact those
in diagnostics and event output. [qBittorrent preferences](https://github.com/qbittorrent/qBittorrent/wiki/WebUI-API-%28qBittorrent-5.0%29#get-application-preferences).
[qBittorrent tracker rows](https://github.com/qbittorrent/qBittorrent/wiki/WebUI-API-%28qBittorrent-5.0%29#get-torrent-trackers).
[Varuna connection diagnostics](api-compatibility.md#torrents).
[Bind settings](bind-settings.md).
[Large collection benchmark](../src/automation/large_install.zig).

### Share measurements with a future Prometheus endpoint

A dashboard may ask which torrent stalled. Monitoring usually needs to know
how many torrents stalled and whether the number is growing. Keep the
collection-wide measurements available even when no WebAPI client has
requested a torrent list. These metrics are proposals.

| Question | Suggested source and semantics |
| --- | --- |
| How much payload is moving? | Count bytes at [transfer accounting](../src/io/event_loop.zig) for the lifetime of the process. Keep separate counters for received payload and upload payload submitted for sending. Derive a rate in Prometheus. Rechecks, imports and removing a torrent should leave both counters alone. |
| How many peers and data files are open? | Read the existing peer count and the [data file pool](../src/io/data_files.zig) count and capacity as gauges. The pool covers data files only. Give any slower sample of total process descriptors a timestamp. |
| How many torrents need attention? | Keep a small set of counts by state. A transition subtracts one from the old state and adds one to the new state. Include restore, removal and failed starts. Reconcile against the session list in bounded steps as a check. |
| Is the API healthy? | Accumulate request counts and a latency histogram with a fixed set of route names and outcomes. Keep request parameters out of the labels. |

The qBittorrent transfer summary has a different lifetime. For example,
importing 50 GiB of verified files can add 50 GiB to the displayed download
total on a machine that received zero bytes from peers. Removing that torrent
can lower the displayed total. Expose that value as a gauge if needed.

An event-loop owner can update counters on the existing events and publish a
small snapshot for multiple readers. A scrape would format the snapshot
without traversing torrents, calculating hashes, creating a sync response ID
or performing file I/O. For example, if a peer delivers 16 KiB, increment
the process download counter by 16,384 bytes at the existing accounting
point. Two scrapers can each read the same counter without resetting it.
Only a process restart resets it. For state gauges, initialize the count on
insertion and remove it on deletion. Centralize transitions and test that
their totals agree with a fresh count after each simulated action.

Give slower samples an age and an explicit unavailable state.
Avoid torrent hashes, paths, tags, peer addresses and tracker URLs as
labels. They can reveal private data and create unbounded time series.
Keep per-torrent investigation in the authenticated management API.
See [Prometheus instrumentation guidance](https://prometheus.io/docs/practices/instrumentation/)
and [label guidance](https://prometheus.io/docs/practices/naming/).

### Compute changes incrementally

Start with a dependency that has a clear owner. A peer inventory change makes
one availability value stale. Several changes before the next read still need
just one recalculation. A global counter is another special case where each
event supplies an exact increment. A general [incremental computation
engine](https://github.com/janestreet/incremental) would also track dependencies
between derived views and schedule recomputation. Consider that cost if
clients eventually define many overlapping, reusable queries.

The [WebAPI sync journal](../progress-reports/2026-12-25-incremental-sync.md)
keeps the latest observed change per name. The daemon still samples each
torrent during a poll. A future change feed could record updates at the
source and identify affected rows directly. Give each client its own cursor, keep
removals and distinguish deletion followed by a new add of the same hash.
Take a watermark before streaming and retain changes made during delivery
for the next response. Fall back to a fresh snapshot after restart or a gap.
Compare each replay to a fresh full view in simulation, including overlapping
clients, canceled replies, rates falling to zero, time-derived fields, queue
reordering and tracker membership edits. A journal that combines changes to
the same row cannot serve as a reliable history of every completion event.

### Show active warnings and explain DNS routing

An operator who selects `wg0` needs to know whether the selection covers DNS.
The system resolver follows host policy. A tracker connection can use `wg0`
while a DNS query for its hostname goes over the home network. Host policy can
also send both through the VPN. A client should describe the lack of a routing
guarantee without claiming it observed a leak.

The [qBittorrent main log](https://github.com/qbittorrent/qBittorrent/wiki/WebUI-API-%28qBittorrent-5.0%29#get-log)
can carry warning and informational events. A dashboard needs to answer
“What needs attention now?” even if it joined late, missed the event that
cleared a warning, or reconnected after a daemon restart.

- Return a snapshot of active conditions. Give each a stable code such as
  `dns_binding_unenforced`, a severity, the affected settings and their
  origins, when the condition began, and the action an operator can take.
  Allow clients to follow changes and resolutions and refresh the snapshot
  after a gap in history.
- Include the selected resolver, torrent interface and source address. Report
  whether Varuna binds DNS sockets or the host controls routing. Keep actual
  reachability and observed routes separate and allow an unknown result.
  Omit queried names, tracker URLs and credentials.
- For example, selecting `wg0` with the system resolver raises a warning.
  Explain the [bound resolver options](bind-settings.md#dns), the need for a
  reachable DNS server and whether switching requires a different build.
  Removing the interface while a source address remains updates the warning.
  Removing both clears it. A failed change leaves the old condition intact.
  Clearing the warning does not establish that a VPN protects the connection.

## Other candidates

| Workflow | Gap and proposed behavior |
| --- | --- |
| Run jobs from automation | Track URL adds and magnet metadata retrieval, rechecks, deletes, moves and imports by operation ID. Report queued, running, complete, failed and canceled states with per-item outcomes. Put results that survive restart behind a documented retention policy. Explain which work can still be canceled. Today a native move can be polled by ID. qBittorrent add and recheck use torrent actions and do not provide a common job contract. |
| Import an existing client collection | Preview discovered torrents, missing and existing files, renamed paths, duplicate torrents, and which priorities and limits carry over. Apply in bounded batches and retain per-item results. Repeating an import should recognize items already imported. Varuna's `skip_checking` handles one add containing already present files. It does not import session settings. |
| React to completion and recovery | Provide ordered events for torrent completion, files ready at their final location, move or recheck failure, and capacity changes. A companion service could run imports and schedules from a saved cursor. Plan for restart and explicit resync after missed events. qBittorrent's `maindata` offers snapshots and deltas rather than a replayable event history. |
| Manage a large collection | Allow filtered, bounded listings and narrow field selection. For batch priority changes, start, stop or removal, state whether the selection was fixed at submission and return each item's result. For example, an automation script can see which of 500 selected torrents were stopped, missing or already moving. |
| Read accurate transfer and disk counters | Separate bytes verified on disk, bytes downloaded in the current or prior runs, and bytes announced to each tracker. Show free space and active reservations per storage location, particularly when incomplete downloads and completed data use different filesystems. |

[qBittorrent add](https://github.com/qbittorrent/qBittorrent/wiki/WebUI-API-%28qBittorrent-5.0%29#add-new-torrent).
[qBittorrent sync](https://github.com/qbittorrent/qBittorrent/wiki/WebUI-API-%28qBittorrent-5.0%29#get-main-data).

## Contract choices to settle

- Put file-safety policy and durable mutations in shared daemon operations.
  Test compatibility and native clients against the same ownership and move
  rules. Keep compatibility differences, including retained shared files and
  rejected destination collisions, documented for automation authors.
- Distinguish an accepted request from a committed change and from a finished
  job. Decide which job and torrent identifiers survive restart. Make a retried
  request discover its original result where repeating the mutation would have
  consequences. Return stable error reasons with context for user interfaces.
- Set replay, result retention and pagination bounds before adding subscriptions
  or accepting very large jobs. Authenticate operations, scope destructive
  permissions separately from reads, and redact credentials and paths where
  callers lack access. Keep scheduling and watch directories in external tools
  in keeping with [Varuna's scope](future-features.md#will-not-implement).
- Decide the transport after trying representative workflows. A terminal client
  needs a compact query and clear progress. A browser wants partial state and
  perhaps push updates. Automation needs stable IDs, predictable retries and
  clear failures. Compare REST resources and GraphQL queries or mutations by
  how well they support these workflows and by their cost in the daemon.
