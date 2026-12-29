# Varuna Decision Log

This file is the living record of product, architecture, and workflow decisions for Varuna.
Update it whenever scope changes, constraints are widened or tightened, profiling strategy changes, or a notable implementation tradeoff is chosen.
Use [STATUS.md](STATUS.md) for the running list of completed work, next work, and currently known issues.

## Active Constraints

- Client ingestion supports `.torrent` files and magnet links (BEP 9).
- DHT, PEX, LSD, uTP, and MSE are in scope for the daemon.
- The primary runtime is a Linux daemon with a shared `io_uring` event loop and a qBittorrent-compatible WebAPI.
- Existing rTorrent users can move to Varuna's TUI, CLI and WebAPI. Implementing rTorrent XML-RPC or SCGI is outside the compatibility target.
- Hot-path daemon I/O stays on `io_uring`; blocking SQLite work remains off the event-loop thread.
- Private-tracker correctness and compatibility still take priority over feature breadth.

## Decision Entries

### 2026-12-28 Keep deterministic AutoTMM in core with minimal persisted state and explicit containment

Automatic Torrent Management (AutoTMM) stays in the daemon core because initial
path placement must resolve before `PieceStore.init` touches disk (required by
Sonarr, Radarr, `cross-seed`, and `qui`), atomic category-freeze updates require
a single compound SQLite `Change` in `TorrentStoreWriter` (batch retries replay
one `Change` at a time), and storage placement must not depend on an external
sidecar being online.

Keep schema v9 minimal: add only two columns on `torrents` (`auto_tmm`, with
migration default `false`, and `move_purpose` distinguishing `move_to_final`
from `move_between_staging_roots` so staging moves preserve `final_path`) plus
extended `categories` options. Derive desired paths deterministically on startup
rather than caching them on disk. When a preflight relocation hits a definitive
conflict (shared cross-seeded source or destination collision), automatically
freeze `auto_tmm = false`, keep `save_path` and `content_path` truthful at the
actual coherent disk location, and emit an active warning in
`GET /api/v2/varuna/warnings`. Run bulk category or preference policy moves
through a bounded reconciliation queue over the existing `MoveJob`.

Unconditionally reject `.`, `..`, NUL, and control characters in category names.
Add an optional `[storage] allowed_roots` setting (empty/unrestricted by default
for qBittorrent parity); when configured, enforce fail-closed
descriptor-relative containment via Linux `openat2(RESOLVE_BENEATH)` and macOS
component-wise `openat(O_DIRECTORY|O_NOFOLLOW)` so intermediate directory
symlinks cannot escape.

### 2026-12-28 Keep the daemon as the sole filesystem owner with an out-of-process Native Command and Event Bus

Keep `varuna` as the sole filesystem owner of torrent data. UIs (`qui`, a future
custom WebUI, `varuna-tui`), `varuna-ctl`, and external plugins never require
local filesystem permissions matching `varuna`: they can run under
`DynamicUser=yes` or on a separate host, speaking only over HTTPS or a local
`AF_UNIX` socket. Direct file and archive downloads stay daemon-mediated: over
HTTPS via manifest-scoped `io_uring` streaming
(`GET /api/v2/torrents/downloadFile` with `Range`, plus optional native
uncompressed `.tar`/store-`.zip` streaming); over a local `AF_UNIX` socket,
optionally via `SO_PEERCRED` local auth and `SCM_RIGHTS` read-only
file-descriptor handoff for zero-copy streaming without giving the UI directory
or path access.

Do not embed Lua, JavaScript, or drop-in qBittorrent/rTorrent script runtimes,
search providers, or RSS fetchers in the daemon core. Route all mutations
through one validated typed command boundary with scoped capability tokens,
torrent incarnation IDs, idempotency keys, expected revisions, and namespaced
`plugin_data`. Expose a two-tier event bus: an always-on, zero-disk-cost bounded
in-memory live ring addressed by `(boot_epoch, seq)` (over HTTP cursor, SSE, or
`AF_UNIX`, with snapshot resync on gap or restart) plus an opt-in transactional
SQLite durable outbox for coarse lifecycle milestones. Explicitly distinguish
`torrent.download_completed` from `torrent.storage_ready` (verified files in
their final `save_path`), and redact tracker passkeys and secrets by default.
See the [native command and event bus architecture](docs/native-api.md#native-command-and-event-bus-architecture).

### 2026-12-28 Report passive connection status and keep add stop conditions in memory

Keep `connection_status` passive and derived from observed facts:
`disconnected` when there is no network source, binding trouble exists, or there
are no peers or DHT nodes; `firewalled` when peers or DHT nodes exist without a
remote inbound proof; and `connected` after a non-local inbound TCP or uTP
BitTorrent handshake. Listener teardown/rebind and binding trouble forget the
proof. The `*/connection_status` API-comparison
accepted difference remains because qBittorrent reports `firewalled` as soon as
its libtorrent listener is ready, even with no peers or DHT nodes. For
`torrents/add`, validate `cookie` against header controls and the HTTP job's
512-byte limit, send it only on remote `.torrent` fetches (redirects strip it
across servers), ignore `forced` when `stopped=true`, and keep the one-shot
`stopCondition` in memory rather than adding a schema column: a daemon restart
before the trigger leaves the torrent running under its saved run state. See the
[report](progress-reports/2026-12-28-connection-status-and-add-flags.md).

### 2026-12-28 Target qBittorrent 5.3.2 for WebAPI compatibility

The compatibility baseline is **qBittorrent 5.3.2 / WebAPI 2.16.2**. The performance shell uses an exact 5.3.2 source override, while other shells keep their nixpkgs package. Varuna reports the matching version pair, follows the 5.3.2 response forms, serializes per-torrent share actions in torrent info/properties/sync, and retains client support for older `200` login/add responses. The compatibility check and TUI selector cover this contract. This supersedes the 5.1.4 comparison baseline and the earlier 5.3.2 upgrade target.

### 2026-12-28 Keep collection import offline and stopped by default

`varuna-tools import` never starts the daemon or opens network sockets. Inspection
is read-only; `--apply` requires an explicit `--resume-db` and writes only that
database. Revalidate manifest paths with `stat` immediately before apply, never
read payload bytes, and keep the source collection unchanged. Imported torrents
start stopped unless `--start-state preserve` is explicitly selected. Incomplete
files require `--include-incomplete` and are saved stopped with a fresh recheck.
Batch transactions bound normal apply memory and rollback scope; `--atomic`
streams source entries through one transaction without retaining their metainfo
buffers. See the
[Phase 2 collection importer report](progress-reports/2026-12-28-collection-importer-phase2.md).

### 2026-12-28 Split formal verification across Lean 4, TLA+, and Z3 by tool strength

Keep `formal/` organized into three complementary pillars inside `nix develop .#formal` instead of forcing one solver past its limits:
- **Lean 4 (`formal/lean/`, std-only, no Mathlib)** owns unbounded inductive data structures (`HugePageCache`, `DownloadPool`, `BuffersAndBitfield`), algebraic refcount/ownership conservation (`IoContract`/`LoanHolder`, `SeedCache`, `UtpSharedPacket`, `FileHandles`, `TorrentStoreWriter`), and frozen protocol/math specifications (BEP 52 Merkle, layout bijection, `file_owners`, uTP modular seq/SACK, DHT `PeerStore`, `SmartBan`, `QueueManager`). Every module carries a `-- @provenance:` header checked against live Zig files/symbols, pairs safety proofs with non-vacuity bug witnesses, and passes a zero-`sorry` `CheckAxioms.lean` audit.
- **TLA+ / TLC (`formal/tla/`)** owns bounded reactive interleavings, fine-grained multi-thread lock/condvar races, and temporal liveness under weak fairness (`RpcClientSlot.tla`, `BlockingOpPool.tla`), with strict TLC exit-code and invariant-name verification on negative bug configs.
- **Z3 (`formal/z3/`)** owns fixed-width 32/64-bit `QF_BV` arithmetic, alignment, struct layouts, and `Optimize` minimal-threshold discovery (`proof1`–`proof5`).

See [formal/README.md](formal/README.md) and the [implementation report](progress-reports/2026-12-28-formal-lean-and-audit-fixes.md).

### 2026-12-28 Keep inactive seeding time monotonic and reset it on upload

qBittorrent 5.1.4 derives inactive seeding time from libtorrent's time since
the last upload or download, which continues across pauses and daemon
downtime. That would charge a stopped torrent or an offline daemon for time
when it could not seed. Keep a monotonic counter for seconds while the torrent
is running in `.seeding` with no payload upload. A payload upload observed on
the main loop resets it to zero, and leaving seeding for downloading clears it.
Stopped, paused, queued, checking, moving, errored and offline time pauses the
counter. Persist whole seconds in schema v8 (`torrents.inactive_seeding_time`
plus `share_limits.inactive_seeding_time_limit` and `share_limits.share_limit_action`)
at transitions, staggered five-minute checkpoints and shutdown. See the
[share-limits report](progress-reports/2026-12-28-share-limits.md).

### 2026-12-28 Resolve share-limit actions per torrent

Keep qBittorrent's four global `max_ratio_act` codes (stop, remove, enable
super-seeding, remove with content) instead of collapsing the last two. Let a
per-torrent action override the global one; `Default` inherits it. A
`RemoveWithContent` action must use the same ownership-checked event-loop
deletion path as `torrents/delete` with `deleteFiles=true`, so shared files
survive and active moves or unloadable torrents are never force-deleted.
Enabling super-seeding is idempotent: already-super-seeding torrents produce no
action. `torrents/setShareLimits` requires all three limits as qBittorrent 5.1.4
does, and accepting `shareLimitAction` there is a varuna extension that preserves
the stored action when omitted; unknown names map to `Default`.

### 2026-12-27 Keep the peers of the DHT in one table of fixed size

Anybody can announce any info-hash to a DHT node, so the store must have
a limit that does not depend on what others send. Use one table of 4,096
peers, allocated at the first announce, and scan it instead of keeping an
index: there is nothing to keep consistent, and no choice of hashes makes
a scan longer. An IPv4 address or an IPv6 /64 has at most 128 places. A
full table takes places from the source that has the most, so that a flood
does not push out nodes with few announces. See the
[report](progress-reports/2026-12-27-dht-bounded-store.md).

### 2026-12-26 Make shutdown_timeout cover the whole stop

Start one deadline at the first stop request and keep its I/O timer armed
through event-loop teardown. Reserve at most 10 seconds, and at least one
third of short budgets, for persistence and cleanup. Do not extend the
deadline on repeated requests. At expiry, stop the process without freeing
memory still loaned to I/O. Zero skips draining but allows up to one second
for a WebAPI reply and final cleanup. Leave a few more seconds in
`TimeoutStopSec` for thread or backend stalls that prevent an in-process
timer callback. See the
[shutdown deadline report](progress-reports/2026-12-26-shutdown-deadline.md).

### 2026-12-26 Use one bundled c-ares entropy path on Linux

Use the Linux `getrandom` syscall on glibc and musl. Retry interruptions
and stop on permanent errors because c-ares cannot report an entropy
failure to its query caller. The simulator supplies seeded bytes at the
same call site. See the [entropy implementation notes](progress-reports/2026-12-26-cares-linux-entropy.md).

### 2026-12-26 Bundle the daemon and clients per distribution target

Build Linux releases against static musl and link macOS releases to
`libSystem`. Compile third-party libraries for each target from pinned
sources. Put the daemon, terminal client, control CLI, and offline torrent
tools in one ZIP per target. Windows distribution needs a Windows I/O
backend. See the [distribution workflow](docs/distribution.md).

### 2026-12-26 Fail closed when asynchronous ownership cannot be proved

Keep wait completions alive until their terminal callback. A rejected database ticket remains rejected when allocation loses its history. Stop shutdown before freeing buffers still loaned to the backend. See the [completion report](progress-reports/2026-12-26-async-lifetimes-completion.md).

### 2026-12-26 Make torrent teardown and deferred cache release independent of allocations

Scan fixed peer slots during torrent removal, since an earlier allocation failure can leave the optional membership index incomplete. Link displaced seed cache buffers through their existing wrappers until queued responses release them. See the [memory safety audit](progress-reports/2026-12-26-memory-safety-audit.md).
### 2026-12-26 Share one metrics report between operators and Prometheus

Use [Prometheus text](docs/metrics.md) on the existing WebAPI listener.
The CLI uses a session. A separate optional read-only bearer credential
lets a scraper avoid the management login. All labels come from fixed
sets. No collection service, daemon-side history or periodic export is
required. Count pressure at the owning pool so short bursts survive the
interval between scrapes. Sample CPU and resident memory on demand.
Keep per-torrent questions in the management API and leave detailed CPU
attribution to a profiler.

### 2026-12-26 Measure kernel send zero-copy for TCP piece batches

Keep regular io_uring sendmsg for TCP piece batches. The SENDMSG_ZC loopback experiment copied every sampled send and reduced throughput by 57.5 percent while using 15.7 percent more CPU. Preserve the patch for a physical NIC trial. See the [report](progress-reports/2026-12-26-sendmsg-zc.md).

### 2026-12-26 Share uTP DATA packets through send completion

Build each outgoing DATA packet in the retransmit pool. A direct send holds the packet and its original listener until completion. Keep a separate copy for a queued or relayed datagram. This removes two copies on the common path with no clear change in transfer speed. See the [report](progress-reports/2026-12-26-shared-utp.md).

### 2026-12-26 Cancel rechecks before destroying the hasher

Retire the producers of hash work before freeing the worker pool. Recheck callbacks hold their own hasher pointer and can run on a later backend tick. See the [report](progress-reports/2026-12-26-recheck-shutdown.md).

### 2026-12-26 Keep the TCP receive lookahead

A separate receive for the destination and another for the next
length cost more on loopback than one block copy. Keep the buffered
path until a design can also avoid those extra submissions.
The [original experiment](progress-reports/2026-12-26-direct-receive.md)
tripled receive submissions. [Vectored lookahead](progress-reports/2026-12-26-receive-lookahead.md)
recovered most of them for large pieces but still cost CPU.

### 2026-12-26 Reserve verify results on admission

Use a fixed FIFO for 2,048 piece jobs with two result buffers. A worker
can always publish an accepted job, even when the backing allocator
fails. Leave 64 positions when adding download claims, count pending
reads and web runs, and let partial pieces finish. Reassess if stalled
hashing hurts seed reads or rechecks. See the [queue measurements](progress-reports/2026-12-26-hash-queues.md).

### 2026-12-26 Bound encrypted upload reuse

Pool exact two- and three-block frames for encrypted TCP. They stay
private until the last send completion. Retain at most four of each
size per event loop and allocate on demand. Split or unusual lengths
keep their existing release path. See [encrypted upload tests](progress-reports/2026-12-26-encrypted-batches.md).

### 2026-12-26 Reuse piece storage at two different points

The event loop can recycle detached metadata as soon as the hasher
accepts a piece. The payload must survive hashing and all disk spans.
Keep exact backing allocations so failures and shutdown can still
free them directly. The initial idle limit was 32 buffers and 4 MiB.
[The adaptive cache](progress-reports/2026-12-26-adaptive-payloads.md)
allows 256 buffers and 16 MiB across the loop. Trim unused capacity
after a full sampling interval. Use a separate small
peer message pool and size the contiguous uTP send queue for framed
bursts. See [transfer measurements](progress-reports/2026-12-26-download-pools.md)
for the increase in some peak memory measurements.

Measure startup, sustained work and completion separately. Count
libc requests by caller and size, then time the same workload with
tracing off. [The 1 GiB profiles](perf/steady-allocations.md)
show how a short transfer can miss both repeated bursts and periodic
persistence work.

Small torrent status replies can use each client's existing arena.
The WebAPI peer snapshot is different. It must live past a request,
and a single connection must represent each endpoint consistently.
[Use the first matching slot](progress-reports/2026-12-26-peer-sync-endpoints.md)
and publish the snapshot only after serialization succeeds.

### 2026-12-26 Reject unsupported manifest paths before registration

Use the platform component and full path limits at manifest creation.
A torrent with an unresolvable parent can stop the ownership scan of
a whole batch. Keep that scan conservative on errors to protect shared
files. See [seed 663](progress-reports/2026-12-26-seed-663.md).

### 2026-12-26 Fail closed for torrent proxy routing

Use a literal proxy endpoint so startup requires no DNS lookup. Pass
destination names to the proxy and apply device or address binding to the
proxy connection. Use SOCKS5 UDP ASSOCIATE for tracker datagrams, uTP and DHT.
UDP waits for a live relay, and HTTP CONNECT supports only TCP. The WebAPI
keeps its own binding. See the [proxy configuration and limits](docs/proxy.md).

### 2026-12-26 Retry a stalled or replaced systemd journal

Keep the one-second delivery deadline so a stalled reader cannot hold a
write indefinitely. [Reconnect on the shared backend](docs/logging.md#journal-recovery)
with a fresh socket and replay the complete undelivered datagram. Wait
one second after the first failure and double the interval up to one
minute. Only an accepted write proves the reader can make progress.
Keep the existing queue limits and overflow counters. A missing requested
socket at startup still fails fast, and shutdown skips the remaining delay.

### 2026-12-26 Send journal entries through the daemon backend

Use the [native journal protocol](docs/logging.md#systemd-journal) directly
on Linux. A connected Unix datagram socket keeps each entry atomic, avoids
a libsystemd dependency and allows the backend to bound the wait. Keep the
journal opt-in. Encode typed fields before line formatting for native mode.
Offer JSON and logfmt in `MESSAGE` for collectors which forward only that
field. Set `PRIORITY` in every mode. A write completion reports socket
acceptance. Journald retention and downstream delivery are independent.

### 2026-12-26 Reserve log capacity by severity

Keep one FIFO per destination. Use [admission limits](docs/logging.md#overload-and-failure)
of 96, 112, 120 and 128 slots for debug through error. Reserving space
makes lower levels lose capacity earlier, but lets concurrent producers
keep their existing slot ownership. Keep cumulative loss counts separate
from the cursor for the next overflow report. Expose the counters through
an authenticated Varuna extension so they remain readable during an outage.

### 2026-12-26 Reuse disk completions and group piece metadata

The piece header, block states and sender addresses die together. Keep
them in one aligned allocation. The payload outlives them through hashing
and disk I/O. Keep the common SmartBan sender inline until verification
finishes and copy compact endpoints only for mixed pieces. The pending
map pays for a larger value in each slot.

Keep up to 32 idle disk spans and 32 idle file requests per loop. Both
stay at stable addresses through retries. Bursts can allocate more and
release the excess at completion. This limits the [retained memory](progress-reports/2026-12-26-transfer-allocators.md)
while letting a completion callback reuse a slot immediately.

### 2026-12-26 Keep libc and bound transfer storage by lifetime

Keep the C allocator as the release daemon's backing allocator. Both
alternatives used more memory with 2,000 seeds in the [allocator comparison](perf/libc-allocations.md).
Use a shared lifetime for immutable v1 metainfo and retain independent
ownership for replaceable layers. Allocate uTP payloads in stable slabs,
starting at 8 MiB with the existing 256 MiB limit. Keep 16 KiB wire
blocks. Separate 128 MiB soft upload and download budgets defer work
under pressure while preserving progress on incomplete pieces. They do
not cap process RSS. See the [implementation measurements](progress-reports/2026-12-26-locality-implementation.md).

### 2026-12-26 Use the shared backend for daemon diagnostics

Use [typed log fields and a small sink interface](docs/logging.md). Encode per format
and copy to preallocated queues. Submit at most one batch per destination
after transfer work. This keeps writers off the event loop's critical path
without a second ring or a logging thread. A synchronous wait on the loop
could prevent its own completion. Bound memory and report every queue
overflow with a count. The daemon drains on orderly shutdown. Crash durability
remains outside this contract.

### 2026-12-25 Select Linux DNS at startup

Use one Linux resolver with [three startup modes](docs/bind-settings.md#dns).
Keep auto as the default. An explicit Varlink choice must fail closed when
resolved is unavailable. Direct c-ares lets deployments use a specific DNS
server without probing Varlink. Both simulators can now drive the same
adapter through virtual sockets, so retire the separate Zig DNS transport
and codec. Keep the shared cache and configuration parser. See the
[simulation and mutation checks](progress-reports/2026-12-25-runtime-dns.md)
and [Varlink outage coverage](progress-reports/2026-12-25-varlink-recovery.md).

### 2026-12-25 Scope Linux DNS to the selected torrent interface

Linux targets default to Varlink with device-bound c-ares fallback.
The daemon can delegate split DNS to systemd-resolved and still run on
machines without that service. A device index can outlive a working link,
so the daemon checks its state as well. A proxy controls its own onward
queries. See [binding and interface loss](progress-reports/2026-12-25-linux-dns-default.md).

Keep the system resolver for other platforms and for deployments using
NSS. On Linux, a bound device rules out new `getaddrinfo` calls because
the [outage test](docs/bind-settings.md#dns) caught them on the wrong link.

### 2026-12-25 Reuse tracker membership and record the latest change by name

Keep the sync cache local to the WebAPI. A poll samples the current transfer
counters and a revision of the inputs to an idle torrent's displayed row.
Only compare full stats when the revision changes, the row is active or
the requesting client needs a copy. Tracker sources have a separate cache.
The reverse index owns its URLs and changes only as sync observes membership
edits. This keeps polling work off the peer protocol's update path.

Retain the latest value or removal for each name. A slow client can miss
intermediate states but must converge to the same view as a new client.
Any feature requiring every event needs a different delivery guarantee.
See [incremental sync](progress-reports/2026-12-25-incremental-sync.md).
Defer global transfer counters until the monitoring work can establish
their lifetime and reconcile them with the WebAPI's totals.

### 2026-12-25 Reduce the work of each WebAPI poll

Keep the sync walk bounded per event-loop pass. Combine short fragments
across passes and request TCP_NODELAY on accepted WebAPI connections so
the last fragment of a multi-part response can leave immediately. Read
only the data a query needs. Reuse wanted-piece counts and invalidate
availability when the peer inventory changes. Keep one definition of
the qBittorrent byte totals shared by summaries and full torrent rows.

The [polling measurements](progress-reports/2026-12-25-webapi-polling.md)
inform the next steps. Use explicit dependencies for the current queries.
For [runtime monitoring](docs/metrics.md),
count payload as it moves. The sum over current torrents can change when
an operator imports or removes a torrent.

### 2026-12-25 Use Varlink for systemd-resolved lookups

The [Varlink backend](progress-reports/2026-12-25-resolved-varlink.md)
can pass a link index while keeping all Unix socket operations on the ring.
It leaves search and split DNS routing to resolved. Only loss of the local
service or a missing method permits retrying a native request through
c-ares. A negative answer or policy error must never trigger an independent
lookup. A source IP requires bound c-ares sockets from the start.

### 2026-12-25 Drive c-ares DNS through the event loop

The [c-ares adapter](progress-reports/2026-12-25-cares-uring.md) gives
c-ares control of DNS messages, retry and TCP fallback. Varuna binds and
drives the sockets. The HTTP and UDP channels share a live snapshot of
`/etc/hosts` and `/etc/resolv.conf`. This keeps synchronous file reads
out of lookups. A changed snapshot invalidates cached answers and restarts
pending lookups within their original deadlines. The custom resolver falls
back only to the local stub when it has no configured server.

### 2026-12-25 Keep safety rules in the daemon

All clients share the same ownership checks for [deletion](progress-reports/2026-12-25-cross-seed-file-ownership.md)
and [relocation](progress-reports/2026-12-25-move-collisions.md). The daemon
protects a shared directory entry, lets a separate hard link go, and publishes
each moved file without replacing an existing name. An interrupted move
can span two directories. [Incomplete downloads](progress-reports/2026-12-25-incomplete-downloads.md)
reuse that recovery path.

The WebAPI keeps the qBittorrent response shapes. Keep richer outcomes,
individual tracker histories and setting origins in the daemon. A saved API
change wins over an explicit TOML field, which wins over the default.
The [native API catalog](docs/native-api.md) leaves the transport open.
Automatic router port forwarding is [deferred](docs/future-features.md#native-management-and-optional-port-forwarding).

Only explicitly selected operator messages go into the authenticated
[WebAPI log](docs/api-compatibility.md#log). Raw stderr can include tracker
passkeys and other private data. Keep a bounded history in memory and make
current warnings a separate [native API use case](docs/native-api.md#show-active-warnings-and-explain-dns-routing).

The Linux event loop owns a [bounded file pool](progress-reports/2026-12-25-data-file-pool.md).
An in-flight operation pins its descriptor. Dirty data must cross a sync
barrier before eviction can count as a successful flush. Bulk queue changes
apply each torrent's persistence rules and reconcile the ordered queue once.

### 2026-12-28 Report wire bytes, daemon-run session bytes and active time

Keep bytes transferred over the network separate from verified bytes already on
disk. `downloaded` follows the wire counters; `completed` follows the verified
wanted pieces. The share ratio uses qBittorrent 5.1.4's verified-size fallback
when the transferred denominator is under 1% of the verified bytes, and reports
`-1` for an unreachable ratio. `global_ratio` follows the same rule and prints
`-` when either side is zero.

Count `downloaded_session` and `uploaded_session` for the current daemon run:
zero on startup or restore, excluding the SQLite lifetime baseline, and
accumulating across pause/resume while the daemon stays up. This follows the
WebAPI description "since program open"; libtorrent's per-torrent payload
counters reset on pause, which varuna does not do.

Count `time_active` with the monotonic clock while a torrent is running
(checking, fetching metadata, downloading or seeding), excluding stopped,
queued, errored and daemon downtime. Save whole seconds with the existing
resume DB at transitions, staggered five-minute checkpoints and shutdown. A
schema v7 migration adds the column and keeps the stored seeding time as the
active time lower bound for old rows.

### 2026-12-25 Count finished intervals for seeding limits

Follow [qBittorrent 5.1.4](https://github.com/qbittorrent/qBittorrent/blob/release-5.1.4/src/base/bittorrent/torrentimpl.cpp#L913-L916)
and use the [libtorrent definition of finished duration](https://www.libtorrent.org/reference-Torrent_Status.html).
Count elapsed time while all wanted pieces are available, including idle and
selective seeds. Keep the first completion date separate. Force start suspends
automatic share-limit actions while the counter continues.

Use a monotonic clock within a run and the existing whole seconds in the
resume DB between runs. Save at each exit from seeding and on shutdown.
Stagger checkpoints across five minutes by info hash so a restart of many
idle seeds does not make them all write on the same pass. After a crash, the
last unsaved interval is lost. Guessing it from the wall clock would charge
the torrent for time offline and could trigger early removal.

### 2026-12-25 — Share llhttp between the client and WebAPI

Use the generated C release of llhttp 9.5.0 with its default checks. Zig pins the commit and package hash. The parser consumes slices in the event loop and pauses at headers and message boundaries. Varuna keeps responsibility for I/O, TLS, size limits, outgoing messages, body storage and connection reuse.

Servers that send duplicate lengths, combine transfer coding with a length, or omit the blank line after the last chunk now fail. Keep both directions consistent and cover those cases in the [framing tests](progress-reports/2026-12-25-llhttp.md).

### 2026-12-24: The WebAPI Is Bound By Its Own Settings

Context:
`network.bind_device` also bound the WebAPI. With a VPN it did not answer on localhost, and the daemon did not start while the VPN was down. The user wants torrents on one interface, and the WebAPI only on localhost or on others.

Decision:
- `[network]` holds for torrent traffic only. `daemon.api_bind` takes addresses and `daemon.api_device` interfaces, one or a list. Both together must both hold.
- With only `api_device`, the WebAPI listens at all addresses of both families, for what comes in over these interfaces. The default of 127.0.0.1 holds only if neither is set.
- There is one socket for each address and interface. A place that does not exist yet is tried again. A place that can never work, or a port in use, stops the start.
- With `api_bind = "0.0.0.0"` or `"::"` and `bind_device`, the daemon warns after the upgrade, and does not refuse.

Reasoning:
- `api_device = "eth1"` with the default address would mean 127.0.0.1 on eth1, where nobody can connect.
- Binding the socket to the interface is stronger than looking up its addresses: it follows changes of the address, and it refuses connections that come in elsewhere.
- Going back to a wider place when one fails would offer the WebAPI where the user did not want it.
- Without `lo` in `api_device`, 127.0.0.1 does not work. The daemon does not add `lo` by itself, because the setting would then mean more than it says.

### 2026-12-24: A Saved Torrent That Cannot Be Loaded Is Shown And Left Alone

Context:
Stricter checks of the metainfo, or damage in the resume DB, made a restart drop a torrent with only a line in the log.

Decision:
- It stays in the list in the `error` state, with the reason. It does not start, and nobody can change it. The user can move it in the queue or delete it.
- Its rows in the resume DB stay as they are until then, so that a later version may load it. Adding the same torrent again is refused, too. The user deletes it first, without its files.
- `deleteFiles` deletes its files only if the saved metainfo is valid, has the right hash, and no move was going on. Otherwise all files stay, and the log names the folder.

Reasoning:
- Good defaults for a damaged field would let the torrent run, but the next save would replace what was there.

### 2026-12-24: Hybrid Torrents Are Checked By Both Hashes

Context:
A hybrid torrent has a v1 and a v2 description of its files. varuna used only the v1 part. If the parts disagree, v1 and v2 clients share a swarm but not the data.

Decision:
- A hybrid torrent is refused if its parts do not have the same files, at the same places, with the same names and sizes. Empty files may differ, and the padding after the last file is optional, as in libtorrent.
- Downloads and rechecks compute both hashes of a piece. If exactly one is right, the torrent stops with an error, and no peer is blamed. There is no setting.
- If only the v1 hash is wrong and the padding of the piece is not zero, the piece is wrong, not the torrent. The v2 hash does not cover the padding, so a peer could stop a torrent otherwise.
- A hybrid torrent from a link with only a v2 hash keeps the start of that hash as its `hash`. All other hybrid torrents have the v1 hash there. qBittorrent uses the v2 hash for all of them.

Reasoning:
- Both hashes cost up to 56% of the speed of a core: 706 MB/s instead of 1619 MB/s for v1 alone on an i5-1235U, and 603 instead of 892 MB/s on the ARM machine. A download at 1 Gbit/s then takes 18% of a core instead of 8%, and 21% instead of 14% on ARM. Several threads hash, and in a recheck even one is faster than most disks.
- A new `hash` when the metadata arrives would break API clients that hold the old one.

### 2026-12-24: The DHT Search Speed Follows The Number Of Torrents

Context:
All DHT searches together sent at most 20 packets per second. With more than about 800 torrents, nodes forgot a torrent before its next turn. libtorrent searches every torrent each 15 minutes and rTorrent each 20, and neither limits what its own searches send.

Decision:
- The aim is one search for each torrent every 15 minutes. The packets per second follow from the number of torrents.
- 20 packets per second are always allowed, as before.
- `network.dht_max_packets_per_second` is the limit. The default is 200, and 1 to 2000 are accepted.
- A download that wants peers has three turns in 15 minutes and counts as three torrents, so that the others do not wait for it.

Reasoning:
- 200 packets per second are about 25 KB/s and give 5,000 torrents a turn every 18 minutes, and some 8,000 one every 30 minutes, when nodes forget them.
- Without a limit, 50,000 torrents would send some 2,500 packets per second to ever new addresses. A NAT router with a small table then drops other connections.
- More than 2,000 packets per second do not fit in the 16 bits of a transaction ID, because an ID is in use for 15 seconds.

Follow-up triggers:
- If users report that routers fail with the default, lower it.
- If someone runs 50,000 public torrents and needs all of them on the DHT, look at several sockets or node IDs.

### 2026-12-23: Follow the WebAPI of qBittorrent 5.1.4

Context:
varuna said that it was v5.0.0 with WebAPI 2.9.3. No qBittorrent release had both. Clients choose the names of requests and the features they show by these versions.

Decision:
- Report `v5.1.4` and WebAPI `2.11.4`, which belong together, and compare varuna with exactly that release in `zig build test-api-compat`.
- Accept old and new names of requests in any case (`pause` and `stop`, `paused` and `stopped`, `origUrl` and `url`).

Reasoning:
- From WebAPI 2.11.0 on, Sonarr, Radarr, `go-qbittorrent` (used by qui) and `qbittorrent-api` use `stop` and `start`. qui needs 2.11.4 for `setTags` and `includeTrackers`, which varuna now has.
- WebAPI 2.16 (qBittorrent 5.3.1) replies differently, such as 204 for a login. A client that sees a newer version may expect that.
- The version also promises things that varuna lacks, such as creating torrents. Those requests give 404.

Follow-up triggers:
- When the Nix shell gets a newer qBittorrent, run the check, adopt the new replies, and raise both versions together.

### 2026-12-23: `setLocation` Starts The Move And Returns

Context:
`setLocation` gave 400, because qBittorrent's call was thought to return only after the move. That was wrong: qBittorrent queues the move and returns at once.

Decision:
- `setLocation` starts the existing `MoveJob` and returns. The daemon commits the new path itself when the job succeeds. Meanwhile the state is `moving`.
- If the job fails before any file moved, the torrent resumes at its old path. If some files moved, it stays stopped, because it would download those again.
- `POST /api/v2/varuna/torrents/move` stays for clients that want progress, cancellation, and their own commit.

Reasoning:
- The event-loop thread never waits for the disk, so the old objection does not apply.
- The daemon creates the new directory after the reply, so a bad path is in the log, not in the reply. qBittorrent gives 409. Checking first would be a blocking call on the event-loop thread.

### 2026-12-23: Report Real Free Space With A Cached `statfs`

Context:
`free_space_on_disk` was always 100 GiB. Automation tools use it to decide whether to download.

Decision:
- Call `statfs` on the default save path when `sync/maindata` is read, at most every 10 seconds. If the call fails, report 100 GiB.

Reasoning:
- `io_uring` has no `statfs` operation. The call reads counters that a local filesystem keeps in memory, and network filesystems are out of scope.
- A thread and a queue for one such call would cost more than they save.

Follow-up triggers:
- If the call shows up in a latency profile, move it to a worker thread.

### 2026-12-23: C Struct Layouts Come From The Headers

Context:
`struct statfs` was written down in Zig 8 bytes too short, so the kernel wrote past it and release builds crashed. Its size differs between systems.

Decision:
- `build.zig` translates the headers in `src/c_headers/` for the target. Code imports the result as `system_c`, `cares_c` or `boringssl_c`. No C struct is declared by hand.
- Linux uses the struct of the kernel (`asm/statfs.h`) with the system call, because the C libraries differ and the translation of musl's `statvfs` has no fields. macOS uses `statvfs`.

Reasoning:
- A check of the size when the daemon starts would find the mistake later than the build does, and would still need the right number from somewhere.
- `-Dcares=system` links whatever c-ares version is installed, and `ares_options` grows between versions.

### 2026-12-23: Do Not Split The Large Files Yet

Context:
Several branches at once change `event_loop.zig`, the torrent session, and `build.zig`, so they conflict. Splitting the code by owner would let more work run in parallel.

Decision:
- Defer it. Resolve the conflicts as they come. The refactorings accepted in the review (see "Refactoring Review Outcomes") go ahead where a bug fix needs them.
- If it is done later, split by who owns the data, not by file size: first `build.zig` and `src/automation/main.zig`, then the API handlers and `SessionManager`, then announces and magnets out of `TorrentSession`, last the state in `EventLoop`.

Reasoning:
- Moving this code now would conflict with nearly every open branch.
- Five files write the fields of a peer directly. More files alone would hide such conflicts from Git instead of removing them.

Follow-up triggers:
- Merges keep breaking behavior without a Git conflict, or resolving them takes longer than the work itself.

### 2026-12-23: Build The Terminal Client On libvaxis, Outside The Normal Build

Context:
`varuna-tui` needs a terminal library, and its screens must be testable without a person looking at them.

Decision:
- Use libvaxis for the client and Ghostty's terminal emulator for the test harness. Both are pinned by commit and hash, without a fork.
- Build them only in a nested build with `-Dtui=client` or `-Dtui=harness`. `zig build` and `zig build test` neither fetch nor compile them.

Reasoning:
- Five libraries were tried with Zig 0.17.1. With zigzag, the runner-up, a torrent name with escape sequences erased the screen. libvaxis dropped them. Torrent names come from strangers.
- The emulator shares no code with libvaxis except the Unicode tables, so the two do not hide each other's mistakes.
- A lazy package is fetched as soon as `build.zig` asks for it, whatever step runs. Only a nested build keeps the daemon's build small.

Follow-up triggers:
- `zig build test` does not cover the client. A change to the WebAPI needs `zig build test-tui-pty` as well.

### 2026-12-23: Stop One Torrent On A Disk Error

Context:
Disk errors were logged and dropped. A failed write was downloaded and written again without limit, a failed fsync was retried at the next interval, and a recheck counted unreadable pieces as missing.

Decision:
- One classification function (`disk_failure.classify`) and one failure path (`disk_io.failTorrent`, then `TorrentSession.checkDiskFailure`) serve every read, write, sync, and recheck.
- Retries belong to the single operation: 250 ms, 1 s, 4 s, then the torrent stops. While any operation is waiting to retry, the torrent claims no new pieces, so the operations in flight bound the total.
- A failed fsync is never retried. Linux may drop the dirty pages and report success the next time.
- A torrent id is not reused while any write, read, sync, hash, or web-seed transfer that could carry it is in flight. This replaces a generation number in every key.
- Only an fsync makes a piece eligible for the resume DB. A pause keeps the list of unsynced pieces, and resume verifies them.

Reasoning:
- Counting retries for each operation needs no reset rule: an operation that succeeds is gone. A torrent-wide counter must decide which success clears it.
- A generation would have to pass through the pending-write map, the read list, the hasher queue, and the sync context. Checking for in-flight work is one function, and the only cost is an extra slot in the torrent list.

Follow-up triggers:
- Hung I/O or many torrents on one disk in practice: add per-operation deadlines, then group torrents by `st_dev`.

### 2026-04-02: Simplify TorrentSession To The Daemon Runtime Path

Context:
`TorrentSession` had accumulated both the current daemon runtime path and an older standalone/per-session network path. That left the type carrying nullable fields for a local event loop, per-session tracker ring/DNS fallback, and duplicated startup branches even though in-repo daemon construction always wires sessions to the shared event loop and shared tracker executor.

Decision:
- Remove the standalone `TorrentSession` startup path and keep only the daemon/shared-event-loop path.
- Remove the per-session tracker fallback machinery (`announce_ring`, per-session DNS resolver, detached announce/scrape worker threads).
- Keep tracker work on the shared `TrackerExecutor` only.
- Deduplicate `SessionManager.addTorrent()` and `addMagnet()` through shared session-configuration and registration helpers.
- Make `forceReannounce()` use a regular re-announce job instead of routing through the completed-announce path.

Reasoning:
- Carrying two runtime architectures inside `TorrentSession` obscured ownership, duplicated startup logic, and kept old fallback branches alive in the main daemon type.
- The shared tracker executor is now the production path, so keeping per-session tracker I/O code around was maintenance baggage, not resilience.
- The `addTorrent()`/`addMagnet()` duplication was straightforward setup duplication and not an intentional behavioral split.

Validation:
- `mise exec -- zig build test` passes.

Follow-up triggers:
- If an out-of-repo embedding mode genuinely still needs standalone session startup, it should live in a separate type instead of reintroducing daemon-only branches into `TorrentSession`.

### 2026-04-02: Keep Torrent Stats Reads Side-Effect Free

Context:
`TorrentSession.getStats()` was mutating `state` and `completion_on` when piece completion was observed. That let API polling change torrent state without running the rest of the real completion-transition work such as seed setup and tracker announce scheduling.

Decision:
- Make `getStats()` compute an effective reported state without mutating session state.
- Keep completion-state mutation in `checkSeedTransition()`, which remains the main-thread transition point.
- Add regression coverage for “stats reads do not mutate” and “checkSeedTransition is the mutation point.”

Reasoning:
- Read paths should not carry hidden state transitions.
- The download-to-seed transition has real side effects, so it needs one canonical mutating path.

Validation:
- `mise exec -- zig build test` passes.

Follow-up triggers:
- If more session state starts being derived on read, split the stats snapshot logic into a dedicated immutable snapshot helper instead of reintroducing mutation into accessors.

### 2026-04-02: Remove The Piece-Cache Huge-Page Toggle And Extra Preference Fields

Context:
After removing `MAP_HUGETLB`, the `performance.use_huge_pages` config option and the extra `piece_cache_allocated` / `piece_cache_huge_pages` preference fields no longer reflected a meaningful user-facing choice. They were just leftover compatibility baggage around an mmap-backed cache that now always tries `MADV_HUGEPAGE`.

Decision:
- Remove `performance.use_huge_pages` and always initialize the piece cache from `performance.piece_cache_size` (`0` = default `64 MiB`).
- Keep `MADV_HUGEPAGE` as the internal hinting behavior for the cache mapping.
- Remove `piece_cache_allocated` and `piece_cache_huge_pages` from `GET /api/v2/app/preferences`.
- Keep only `piece_cache_enabled` in the preferences response, keyed to whether the cache mapping is actually allocated.

Reasoning:
- There is no longer a meaningful explicit-huge-page mode to configure.
- The two extra preference fields are Varuna-specific metrics, not qBittorrent-compatible preference data.

Validation:
- `mise exec -- zig build test` passes.

Follow-up triggers:
- If the remaining piece-cache status should be exposed, move it to a dedicated metrics or diagnostics endpoint instead of expanding `app/preferences` with more runtime fields.

### 2026-04-01: Pool Plaintext `sendmsg` State Blocks By Batch Capacity

Context:
After piece-buffer pooling, the remaining steady allocator cost on the plaintext upload path was one packed vectored-send-state allocation per batch. The production `seed_plaintext_burst` workload still showed `501` allocs for `500` iterations even though payload copies were already gone.

Decision:
- Add a bounded `VectoredSendPool` to `EventLoop`.
- Pool packed vectored-send backing blocks by batch-capacity class (`1` through `64` blocks, rounded up by power-of-two style classes).
- Reuse the `VectoredSendState` object in-place because it already lives at the front of the packed backing block.
- Keep exact heap allocation for rare batches larger than the pooled classes.

Reasoning:
- The packed state blocks are small and regular, so pooling them is cheap and predictable.
- This is a better fit than a resettable arena because send completion is asynchronous; blocks must stay alive until the send CQE arrives.
- Reusing the entire packed block keeps all header, iovec, and retained-piece-ref storage in one object and avoids fragmenting the allocator with tiny per-batch lifetimes.

Measured effect:
- `seed_plaintext_burst --iterations=500 --scale=8` moved from `12176541 ns`, `501` allocs, `500` frees, `276096` bytes allocated to `6933360 ns`, repeat `6796282 ns`, `2` allocs, `0` frees, `672` retained bytes.

Follow-up triggers:
- If real swarm traces show many batch sizes above the current pooled classes, extend the class table from measurement.
- If the encrypted upload path becomes a bottleneck, it still needs separate work because it uses the copied contiguous-buffer path, not the plaintext vectored-send path.

### 2026-04-01: Pool Common Piece Buffer Sizes Instead Of Reallocating Them

Context:
Even after the huge-page cache became reusable, `createPieceBuffer()` still allocated and destroyed `PieceBuffer` wrappers constantly, and heap-backed piece buffers still churned when the huge-page cache was disabled or temporarily exhausted. Seed reads and upload-side piece caching naturally cycle through a small set of common piece sizes, so repeated allocate/free of those buffers was unnecessary.

Decision:
- Add a `PieceBufferPool` to `EventLoop`.
- Reuse `PieceBuffer` wrappers through an intrusive free list.
- Retain heap-backed piece buffers in common size classes (`16 KiB` through `8 MiB`) with a bounded global retained-byte cap (`64 MiB`) and a per-class count cap (`8`).
- Keep preferring the huge-page cache first when it is configured; fall back to the retained heap pool only when no huge-page slice is available.

Reasoning:
- Common torrent piece sizes repeat constantly. Keeping a bounded set of buffers for those sizes is much cheaper than re-allocating them on every seed read.
- Wrapper pooling matters too; otherwise the code would still allocate and destroy a `PieceBuffer` object for every create/release cycle.
- The pool is deliberately bounded so it improves steady-state churn without letting rare large sizes accumulate unbounded retained memory.

Measured effect:
- `piece_buffer_cycle --iterations=5000` moved from `50000` allocs / `50000` frees / `27935320000` bytes allocated / `356068992 ns` to `11` allocs / `0` frees / `5587408` retained bytes / `239873 ns`.
- Repeat after: `206658 ns`.

Follow-up triggers:
- If real swarm traces show many sizes outside the current class table, extend or tune the size classes from measurement instead of guessing.
- If plaintext seeding still shows wrapper-side allocation in production traces, pool the packed vectored-send state separately; this pass only eliminates piece-buffer churn.

### 2026-04-01: Huge-Page Piece Cache Must Reuse Freed Slices

Context:
The shared event loop already had an optional huge-page-backed piece cache for seed reads, but the original implementation was only a bump allocator. Once it carved through the mapped region once, later piece-buffer releases did not return space to the cache, so the daemon eventually fell back to the general allocator even under a stable steady-state workload.

Decision:
- Keep the same `mmap` / `MAP_HUGETLB` / `MADV_HUGEPAGE` initialization strategy.
- Replace the one-way bump-only behavior with a reusable free-range allocator inside `HugePageCache`.
- Return pooled piece buffers to the cache from `releasePieceBuffer()` instead of just skipping `free()` for them.
- Merge adjacent freed ranges and collapse free space back into the bump tail when possible.

Reasoning:
- “Huge-page cache” that exhausts permanently after one pass is not acceptable for a long-running seeding daemon.
- Piece sizes are usually stable for a given torrent set, so a simple reusable range allocator is enough to recover the mapped region without adding a second separate pool layer first.
- This keeps the existing configuration surface and fallback behavior intact while fixing the actual lifetime bug.

Validation:
- `zig build test` passes.
- New unit tests cover range reuse and adjacent-range merging in `src/storage/huge_page_cache.zig`.

Follow-up triggers:
- If piece-buffer allocation still shows up in profiles after this fix, the next step is a real `PieceBuffer` wrapper pool on top of the reusable cache so wrapper objects and common-sized backing buffers both get reused.

### 2026-04-02: Remove Explicit MAP_HUGETLB From The Piece Cache

Context:
The piece cache is useful, but explicit `MAP_HUGETLB` support made the feature look like it required system-wide huge-page provisioning. That is unnecessary operational complexity for this daemon, especially when the main benefit we want is simply giving the kernel a good transparent-huge-page candidate for large, reusable piece buffers.

Decision:
- Remove the explicit `MAP_HUGETLB` mapping path from `HugePageCache`.
- Keep the mmap-backed piece cache and optionally apply `madvise(MADV_HUGEPAGE)` to that mapping.
- Preserve the existing config shape for compatibility, but redefine `performance.use_huge_pages` as a transparent-huge-page hint toggle rather than explicit huge-page allocation.
- Keep the existing API preference field wired to whether the huge-page hint is enabled, not to explicit huge-page provisioning.

Reasoning:
- Users should not have to pre-allocate huge pages or tune `vm.nr_hugepages` just to benefit from the piece cache.
- The piece cache still benefits from stable mmap-backed storage, and `MADV_HUGEPAGE` is the right low-friction hint for that region.
- This keeps the cache reusable and simple while removing a misleading feature distinction between explicit huge pages and transparent huge pages.

Validation:
- `mise exec -- zig build test` passes.

Follow-up triggers:
- If we later decide the piece cache should always be enabled when `piece_cache_size` is set, remove the remaining `use_huge_pages` naming ambiguity entirely instead of carrying the compatibility flag forever.
- If the free-range metadata itself becomes hot, replace the generic range list with size-class free lists tuned for common piece sizes.

### 2026-04-01: Eliminate Steady-State API Header Allocs And Reuse Upload Buffers Per Slot

Context:
The API server had already removed full response-body copies and gained HTTP/1.1 keep-alive, but two steady-state costs remained:
- every response still allocated one header buffer before `sendmsg`
- one-request-per-connection uploads still allocated and freed a large receive buffer on every connection close

Decision:
- Add an inline response-header buffer to each API client and write headers directly into that fixed storage when they fit, with heap fallback only for unusually large header sets.
- Add `responseHeaderLength()` and `writeResponseHeader()` helpers so the server and perf harness share the same header assembly path.
- Retain grown per-slot receive buffers across client teardown up to `256 KiB` instead of freeing them immediately on disconnect.
- Keep the burst harness explicitly sending `Connection: close` so the “one request per connection” workload stays comparable after HTTP/1.1 keep-alive became the correct server default.

Reasoning:
- Normal qBittorrent-compatible API responses have small, predictable headers, so fixed per-client storage is cheaper and simpler than allocating a transient header slice every time.
- Bounded per-slot receive-buffer retention amortizes upload request-body growth without allowing one pathological upload to pin multi-megabyte buffers indefinitely.
- The retention cap keeps worst-case idle memory for this optimization bounded to about `16 MiB` (`64 * 256 KiB`) even if every API slot previously handled an upload-sized request.
- The benchmark harness needed to be explicit about connection semantics; once the server correctly honored HTTP/1.1 keep-alive by default, the old “read until close” burst client no longer represented a short-lived-connection workload.

Measured effect:
- `http_response --iterations=5000` moved from `5,001` allocs / `648 KB` transient bytes / `4.63e7 ns` to `1` alloc / `8 KB` transient bytes / `1.77e6 ns`.
- `api_get_burst --iterations=4000 --clients=8` moved from `4,000` allocs / `512 KB` transient bytes / `~2.20e8 ns` to `0` allocs / `0` transient bytes / `2.13e8 ns` to `2.31e8 ns` on this host.
- `api_get_seq --iterations=4000 --clients=8` remained allocation-free and measured `7.33e7 ns` and `7.92e7 ns` in repeat runs.
- `api_upload_burst --iterations=1000 --clients=8 --body-bytes=65536` moved from `2,000` allocs / `65.78 MB` transient bytes / `~1.26e8 ns` to `8` allocs / `525 KB` retained bytes / `1.24e8 ns`.

Follow-up triggers:
- If large API uploads above `256 KiB` become common, either tune the retention cap with real traces or move to a small shared receive-buffer pool.
- If response metadata grows enough that heap fallback becomes common, increase the inline header size based on measurement rather than guessing.

### 2026-04-01: Keep Peer Listener `accept_multishot`, But Only On Measured Low-Concurrency Evidence

Context:
The shared peer listener still submitted one accept SQE per inbound connection. Earlier review suggested `accept_multishot` should be an easy `io_uring` win, but unlike the API path there was no workload that exercised the real `EventLoop` accept handler, peer-slot allocation, and handshake-recv arming sequence.

Decision:
- Add a real `peer_accept_burst` workload to `varuna-perf` that drives loopback inbound TCP connections through the production `EventLoop` listener path.
- Change the peer listener from one-shot `accept` to `accept_multishot`.
- Only re-arm accept from `handleAccept()` when the kernel drops `IORING_CQE_F_MORE` or returns an error that terminates the multishot stream.

Reasoning:
- The peer listener change is small and does not alter peer ownership or handshake state.
- A loopback inbound benchmark is sufficient to answer the narrow question of whether repeated accept re-submission is measurable on this host.
- The measured improvement is workload-dependent: it shows up when connections arrive more serially, which is closer to the expected “mostly idle seeding torrent” pattern than a dense 8-thread connection flood.

Measured effect:
- `peer_accept_burst --iterations=4000 --clients=1`
  one-shot baseline: `727995472 ns`, `739372927 ns`
  multishot: `699668951 ns`, `715792574 ns`, `657787147 ns`
  average improvement vs the one-shot baseline used for the A/B check: about `5.8%`
- `peer_accept_burst --iterations=4000 --clients=8`
  one-shot baseline: `150735516 ns`, `158715184 ns`
  multishot: `151998395 ns`, `164377673 ns`
  result: effectively flat/noisy on this host

Follow-up triggers:
- If inbound peer bursts in real swarm traces are often highly concurrent, do not assume this listener change is a large end-to-end win by itself.
- The next `io_uring` network experiments should focus on uTP receive and large seed sends, where the remaining syscall and copy costs are more substantial than accept re-submission.

### 2026-03-31: Keep API `accept_multishot`, Reject API `recv_multishot` For Now

Context:
The API server still paid one heap allocation per client request for its receive buffer and re-submitted a fresh accept SQE after every incoming connection. Earlier profiling suggested `accept_multishot`, `recv_multishot`, and provided-buffer rings were the next obvious `io_uring` wins, but they needed end-to-end measurement instead of assuming the newer opcodes would help automatically.

Decision:
- Add two real socket-level API burst workloads to `varuna-perf`: `api_get_burst` for short request/response traffic and `api_upload_burst` for upload-sized request bodies.
- Keep `accept_multishot` on the API listener.
- Replace the per-client initial heap receive buffer with an inline `8 KiB` request buffer and only allocate heap storage when a request actually outgrows it.
- Do not keep the API `recv_multishot` + provided-buffer implementation in this pass.

Reasoning:
- `accept_multishot` is low-risk and directly removes one accept re-submission per inbound connection.
- The inline receive buffer removes the dominant short-request allocation without adding lifecycle complexity.
- The `recv_multishot` prototype did reduce allocator churn, but on this workload it required extra shutdown/cancel bookkeeping on teardown and did not deliver a convincing latency win once the full request lifecycle was measured.
- Keeping only the measured win is better than landing a more complex receive path on faith.

Measured effect:
- `api_get_burst --iterations=4000 --clients=8` stayed effectively flat on wall time (`~220.29 ms` before vs `~220.43 ms` average after) while dropping alloc calls from `8000` to `4000` and transient bytes from `33.28 MB` to `512 KB`.
- `api_upload_burst --iterations=1000 --clients=8 --body-bytes=65536` improved from `~129.54 ms` to `~126.19 ms` average while dropping alloc calls from `3000` to `2000` and transient bytes from `73.97 MB` to `65.78 MB`.

Follow-up triggers:
- Revisit API `recv_multishot` only if a broader HTTP design change also removes the teardown cost, for example persistent connections or a request parser that does not rely on connection close.
- The next `io_uring` networking pass should target the peer listener accept path and then uTP `recvmsg_multishot`, each behind its own benchmark.

### 2026-03-31: Shared Event Loop Torrent Registry Uses Dynamic `u32` IDs

Context:
The shared daemon `EventLoop` capped active torrents at 64 because it stored torrent state in a fixed `[64]?TorrentContext` table and used `u8` torrent IDs throughout the peer, uTP, hasher, and session-integration code. Inbound TCP/uTP handshakes and DHT results also linearly scanned that table by info-hash, and disk-write CQEs encoded `torrent_id` inside the 40-bit `user_data.context`, which prevented widening IDs cleanly.

Decision:
- Replace the fixed torrent table with a dynamically sized slot array, a free-list, and stable `u32` torrent IDs.
- Add a hash map from inbound info-hash to torrent ID for O(1) routing of inbound TCP handshakes, inbound uTP handshakes, DHT peer results, and MSE responder completion.
- Replace disk-write CQE correlation with a dedicated per-write ID, so `torrent_id` no longer needs to fit inside `user_data.context`.
- Change inbound MSE responder setup from a fixed `[64][20]u8` hash list to a dynamically allocated slice built from the current active torrent IDs.
- Avoid eager per-torrent PEX-state allocation and skip speed-counter work when there are no connected peers.

Reasoning:
- The fixed array was the actual architectural cap for active torrents in daemon mode, not just a type-size problem.
- Tens of thousands of mostly idle seeding torrents require lookup by info-hash, not repeated scans over all registered torrents on each inbound connection.
- Write IDs decouple CQE matching from torrent-ID width and are safer than overpacking multiple identities into 40 context bits.
- Idle-seeding scale needs not only more slots, but also lower background work when there are zero peers attached.

Validation:
- `zig build test` passes with the new dynamic registry.
- A new regression test adds `20,000` torrent contexts, validates hashed lookup, removes one slot, and confirms slot reuse with a new info-hash.

Follow-up triggers:
- If `/sync` polling or periodic torrent housekeeping shows up with very large torrent counts, add a hot torrent-summary registry instead of pulling state from full `TorrentSession` objects on demand.
- If idle seeding still spends measurable time in housekeeping, rate-limit or event-drive partial-seed state checks instead of scanning all active torrents every tick.

### 2026-03-31: Second Memory Pass Uses Session Arenas And API Vectored Sends

Context:
The first allocation pass removed most of the short-lived churn in request batching, seed batching, extension decode, and `/sync/maindata`, but two obvious ownership costs remained:
- `Session.load` still spread long-lived torrent metadata across many small general-allocator allocations.
- The API server still concatenated HTTP headers and body into a fresh response buffer even when the handler already owned the body.

Decision:
- Make `Session.load` allocate the session-owned torrent bytes, metainfo, layout, and manifest from a session-local `ArenaAllocator`, and tear the whole session down by destroying that arena.
- Change the API server send path to build only the HTTP header buffer, then send header and body as separate iovecs via `io_uring` `sendmsg`.
- Extend the synthetic `peer_scan` workload so active density can be varied with `--scale`, which makes sparse-table scan behavior measurable instead of assuming a dense active set.

Reasoning:
- Session metadata is immutable after load and naturally shares a lifetime, so an arena removes allocator bookkeeping and fragmentation without complicating ownership.
- The API server was paying for one avoidable full-body copy per response. Keeping handler-owned bodies alive until send completion is simpler and cheaper than rebuilding the entire response payload.
- Sparse active-peer density is the case where the earlier active-slot scan change should help most, so the harness needs a direct way to exercise it.

Measured effect:
- `http_response` fell from `10,001` allocs / `48.6 MB` transient bytes / `9.93e7 ns` to `5,001` allocs / `648 KB` transient bytes / `4.63e7 ns`.
- `session_load` fell from `14,004` allocs / `5.05e7 ns` to `2,004` allocs / `1.33e7 ns`.

Follow-up triggers:
- If API polling still shows up in end-to-end profiles, add per-client request arenas and reuse for request-body growth.
- The peer path still needs a real hot/cold split or SoA conversion if scan-side cache pressure remains measurable after the active-slot pass.

### 2026-03-24: Minimal Client Contract

Context:
The repository had parsing and layout foundations but no end-to-end transfer path.

Decision:
- Build the smallest useful torrent client first.
- Limit the first contract to `.torrent` files, compact tracker peers, one active peer, and sequential block requests.
- Optimize for correctness and testability before concurrency or richer tracker behavior.

Reasoning:
- This creates a real download path quickly.
- It keeps failure modes understandable while storage, protocol, and tracker code are still young.
- It gives a clean baseline before parallel peer scheduling and `io_uring` transport work land.

Follow-up triggers:
- Widen peer concurrency only after the single-peer path is stable and measured.
- Expand tracker behavior only after verified compatibility needs justify it.

### 2026-03-24: Torrent Session Ownership

Context:
Metainfo parsing stored slices into the caller-provided `.torrent` buffer, which is unsafe for a CLI that reads the file and then frees that buffer.

Decision:
- `Session.load` now duplicates the torrent bytes and owns that backing storage for the lifetime of the session.

Reasoning:
- Prevents borrowed-slice lifetime bugs in real file-backed execution.
- Keeps metainfo, piece hashes, and path slices stable without deep-copying every field.

### 2026-03-24: Storage Commit Strategy

Context:
The first client path needed a simple write flow that stayed correct across single-file and multi-file torrents.

Decision:
- Create target directories and files up front.
- Verify each piece hash before writing it.
- Use piece-to-file span mapping to write verified data directly to the correct offsets.

Reasoning:
- Keeps disk writes deterministic and easy to test.
- Avoids persisting corrupted data from bad peer payloads.

### 2026-03-24: Resume Via Full Piece Recheck

Context:
The first minimal client always redownloaded the torrent payload, even when valid data already existed on disk.

Decision:
- Recheck all on-disk pieces before announcing to the tracker.
- Reuse pieces whose SHA-1 hashes already match the torrent metadata.
- Skip tracker and peer work entirely when the target data is already complete.

Reasoning:
- This gives the minimal client a real resume path without introducing resume databases yet.
- It keeps correctness simple because reuse is gated by the same piece-hash verification used for downloads.
- Skipping network activity for already-complete data avoids making tracker claims that the current one-shot CLI cannot back up with seeding behavior.

Current behavior:
- Existing files are opened and extended to the target sizes if needed.
- Every piece is re-read and hash-checked before download starts.
- Only missing or invalid pieces are requested from the peer.

### 2026-03-24: Minimal Seeding And Local Swarm Verification

Context:
The next milestone after resume support was proving that two `varuna` instances could transfer a torrent through a real tracker, without building tracker logic into the client yet.

Decision:
- Add a minimal seed mode that only runs when all torrent data already verifies on disk.
- Keep the seeding contract narrow: one listening socket, one inbound peer, sequential block serving, and exit after the downloader disconnects.
- Add `varuna inspect` so scripts can read the torrent info hash without duplicating metainfo parsing logic.
- Use the Ubuntu-packaged `opentracker` binary as the current external tracker helper, wrapped by `zig build tracker --`.
- Whitelist torrent info hashes explicitly when starting that tracker, because the packaged `opentracker` build rejects unlisted torrents.
- Keep `zig build test-swarm` / `varuna-automation swarm` as the reproducible local proof path for one seed and one downloader.

Reasoning:
- This gets the project to a real swarm milestone quickly while keeping peer-state and lifetime rules simple.
- Requiring a full recheck before seeding avoids serving corrupt or partial data.
- `varuna inspect` keeps tracker bootstrapping and future debugging workflows inside the project instead of pushing them into ad hoc parsing scripts.
- Using a packaged tracker is faster than building tracker support in Zig before peer/storage behavior is settled.

Current behavior:
- `varuna seed` listens on one configured TCP port and announces with `left=0`.
- `varuna download` and `varuna seed` can run concurrently against the local tracker helper.
- The current external tracker demo has been verified with `zig build test-swarm`.

### 2026-03-24: Performance Inspection Workflow

Context:
Varuna is intended to move toward heavy `io_uring` usage, so the project needs a repeatable way to see which syscalls still escape that path.

Decision:
- Keep the operational playbook in [perf/README.md](perf/README.md).
- Add build-step helpers for `strace`, `perf stat`, and `perf record`.
- Treat syscall mix checks as a routine validation tool when storage or networking code changes.

Current tooling strategy:
- Use `zig build trace-syscalls -- ...` for full syscall traces written to `perf/output/strace.log`.
- Use `zig build perf-stat -- ...` for high-level counters written to `perf/output/perf-stat.txt`.
- Use `zig build perf-record -- ...` for sampled call stacks written to `perf/output/perf.data`.
- Use `strace -f -yy -c` when a fast syscall summary is enough.
- Use `bpftrace`/eBPF for targeted confirmation of `io_uring` entry/completion behavior and for spotting fallback syscalls such as `read`, `write`, `sendto`, `recvfrom`, `epoll_wait`, or blocking disk I/O.

Follow-up triggers:
- Add dedicated `io_uring` tracepoints and regression checks once the transport and storage paths actually use `io_uring`.

### 2026-03-24: WSL Profiling Findings

Context:
The profiling helpers were exercised on WSL2 after installing tracing tools.

Findings:
- `zig build trace-syscalls -- banner` works and writes `perf/output/strace.log`.
- `strace -f -yy -c` shows the current binary is still using conventional syscalls; there is no `io_uring` activity yet.
- The Ubuntu `/usr/bin/perf` wrapper on this host refuses to run without an exact kernel-matched `linux-tools-<kernel>` backend for `6.6.87.2-microsoft-standard-WSL2`.
- `bpftrace` requires root privileges, which is expected and should be treated as part of the workflow requirements.

Implication:
- Keep `strace` as the default unprivileged syscall audit path.
- Treat `perf` and `bpftrace` as environment-dependent tools whose availability must be verified per machine.

### 2026-03-31: WSL Perf Backend Detection

Context:
On this Ubuntu 24.04 WSL host, `perf` is installed, but `/usr/bin/perf` is only a wrapper script. That wrapper fails because it wants an exact `linux-tools-6.6.87.2-microsoft-standard-WSL2` backend path, even though a usable backend exists at `/usr/lib/linux-tools-6.8.0-106/perf`.

Decision:
- Teach the profiling build steps to resolve a real `perf` backend from `/usr/lib/linux-tools/.../perf` or `/usr/lib/linux-tools-.../perf` before falling back to plain `perf`.
- Keep `perf stat` and `perf record` wired through those build steps so the profiling workflow remains one command.

Reasoning:
- The failure mode on WSL is a wrapper-script packaging problem, not a hard requirement for root or a proof that `perf` is unusable on the host.
- Calling the real backend directly keeps the workflow working without local symlink hacks or shell aliases.
- This preserves normal Linux behavior because the fallback is still plain `perf` when no backend binary is found.

Current behavior:
- `zig build perf-stat -- ...` and `zig build perf-record -- ...` now bypass the broken wrapper automatically when a backend binary is installed.
- On this WSL host, software counters and sampled profiles work through `/usr/lib/linux-tools-6.8.0-106/perf`.
- Several hardware counters (`cycles`, `instructions`, `branches`) still report `<not supported>`, which appears to be a WSL/kernel capability limit rather than a build-step issue.

### 2026-03-25: Safety, Quality, And Throughput Improvements

Context:
Code review revealed safety bugs, duplicated logic, missing protocol events, and a serial block download path that paid one full RTT per 16KB block.

Decisions:
- Replace all `@panic` calls in bencode type-checking helpers (`expectDict`, `expectBytes`, `expectPositiveU64`, etc.) with proper error returns. These helpers process untrusted input from `.torrent` files and tracker responses.
- Unify `PieceSet` (verify.zig) and `PieceAvailability` (client.zig) into a shared `Bitfield` type in `src/bitfield.zig`.
- Filter self-peers (127.0.0.1 and 0.0.0.0 on the client's own port) from tracker responses before attempting connections.
- Send best-effort `completed` tracker event after successful download and `stopped` event on seed exit and download failure. Errors from these announces are silently ignored.
- Pipeline up to 5 block requests per piece instead of the previous send-one-wait-one pattern. Handle choke during pipeline by clearing outstanding requests and re-requesting after unchoke.
- Expand the benchmark suite to cover bencode parsing, SHA-1 piece hashing, and metainfo parsing throughput.

Reasoning:
- The `@panic` on untrusted input was a crasher bug; malformed `.torrent` files or bad tracker responses would kill the process.
- Shared `Bitfield` eliminates ~50 lines of duplicated bit-manipulation logic and creates a reusable primitive for future multi-peer work.
- Self-peer filtering eliminates wasted connection attempts in local tracker workflows.
- Tracker events are required for private tracker compatibility and proper peer list hygiene.
- Request pipelining is the single largest throughput improvement for the single-peer model. With 50ms RTT, serial requests cap throughput at ~320KB/s; pipelining 5 raises it to ~1.6MB/s.

### 2026-03-25: io_uring Transition For Hot-Path I/O

Context:
The project targets io_uring for all performance-critical I/O. The codebase was using conventional blocking syscalls (`pread64`, `pwrite64`, `read`, `write`, `sendto`, `recvfrom`) for file and network operations.

Decision:
- Create `src/io/ring.zig` wrapping `std.os.linux.IoUring` with blocking convenience methods (submit one SQE, wait for one CQE per call).
- Route all hot-path file I/O (`PieceStore.readPiece`, `writePiece`, `sync`) through `Ring.pread_all`, `pwrite_all`, `fsync`.
- Route all peer wire protocol I/O through `Ring.send_all` and `Ring.recv_exact`.
- Add `src/net/transport.zig` with `tcpConnect` and `tcpAccept` that create sockets conventionally but connect/accept via io_uring.
- Keep file creation/setup, HTTP tracker, and stdout logging as conventional I/O (not hot path).
- Add io_uring availability probe to startup banner.

Reasoning:
- Blocking wrappers maintain the current synchronous code structure while routing all I/O through `io_uring_enter` instead of individual syscalls.
- This is the correct foundation before a full async event loop (which requires multi-peer concurrency to justify).
- Vortex (reference codebase) also keeps file open, HTTP tracker, and logging as conventional I/O.
- The Ring entry count (16) is sufficient for blocking mode; it will increase when batched event loop lands.

Follow-up triggers:
- Convert to batched event loop when multi-peer concurrency is implemented.
- Replace `std.http.Client` with ring-based HTTP when tracker round-trip time becomes a bottleneck.
- Consider registered file descriptors and buffer rings for further kernel overhead reduction.

### 2026-03-28: Speed Restrictions via Token Bucket

Context:
Rate limiting is a standard feature in BitTorrent clients. Users need to control bandwidth usage per-torrent and globally.

Decision:
- Use token bucket algorithm with 1-second burst capacity (capacity = rate in bytes/sec).
- Rate limiting happens at the event loop level, not at the kernel/socket level.
- Download throttling: skip piece assignment and pipeline filling when bucket is empty. Already-received data is still processed (we cannot un-receive bytes from io_uring).
- Upload throttling: drop piece requests from peers when bucket is empty. Peers will re-request.
- Per-torrent limits checked first, then global limits. Both must allow the transfer.
- A rate of 0 means unlimited (all operations pass through with no overhead).
- API follows qBittorrent conventions for compatibility with existing frontends.

Reasoning:
- Token bucket is the industry standard for BitTorrent rate limiting (libtorrent, qBittorrent, rtorrent all use variants).
- Non-blocking throttling (skip work instead of sleep) maintains the io_uring event loop policy: no blocking calls on the event loop thread.
- Checking tokens in `tryAssignPieces`/`tryFillPipeline` is more efficient than throttling at the socket level, because it avoids submitting io_uring SQEs that would just be delayed.
- Dropping upload requests when throttled is simpler and more efficient than queuing them. Peers implement retry logic per the BitTorrent protocol.

Follow-up triggers:
- Consider SO_MAX_PACING_RATE for kernel-level pacing if application-level throttling proves too coarse.
- Add rate limit persistence across daemon restarts (currently only in-memory and config file).

Explicitly out of scope:
- Time-based alternative speed scheduling (qBittorrent's "alt speed" scheduler). Varuna will not implement automatic time-of-day speed switching. Users who need scheduled rate changes should use external tooling (cron + varuna-ctl) to set limits at desired times.

### 2026-03-30: Peer Exchange (BEP 11)

Context:
PEX is the standard mechanism for BitTorrent peers to exchange peer lists without relying solely on tracker announces. The BEP 10 extension protocol was already implemented, and ut_pex was advertised in the handshake (disabled for private torrents).

Decision:
- Implement BEP 11 with delta encoding: each PEX message contains only peers added/dropped since the last exchange with that particular peer.
- Use per-peer PexState to track previously sent peer sets, and per-torrent TorrentPexState for the current connected peer set.
- Allocate PEX state lazily (on first use) so private torrents and non-PEX peers have zero overhead.

### 2026-03-31: Memory Baseline Workflow And First Allocation Reduction Pass

Context:
The daemon had several clear allocation-heavy paths, but there was no repeatable way to compare them without live swarm traffic. The current host is WSL2, and `perf stat` / `perf record` are blocked until the matching `linux-tools-6.6.87.2-microsoft-standard-WSL2` package is installed.

Decision:
- Add a dedicated synthetic workload binary, `varuna-perf`, for stable before/after measurements of peer scans, request batching, seed batching, `/sync/maindata`, metadata parsing, and session loading.
- Measure allocation churn in that binary with an in-process counting allocator.
- On WSL hosts where `perf` is unavailable, use `cachegrind` for cache-miss comparisons and `heaptrack` for stack-attributed allocation traces.
- Land the first low-risk memory pass before attempting a full peer/uTP hot/cold split:
  - piece-verification planning now accepts caller scratch spans with heap fallback,
  - tracked sends use a fixed small-send pool for small async buffers,
  - seed batching keeps block descriptors into the piece buffer instead of heap-copying every block,
  - `/sync/maindata` uses fixed `[40]u8` snapshot keys and a request arena for transient JSON work,
  - BEP 10 and BEP 9 control-message decoders use fixed-shape parsers instead of allocating bencode trees,
  - scan-heavy peer-policy code iterates dense active-slot lists instead of walking every peer slot.

Reasoning:
- The synthetic harness makes the allocator and cache effects reproducible without needing a real swarm or WebUI client in the loop.
- The WSL `perf` limitation is an environment issue, not a code issue, so the workflow needs a documented fallback instead of blocking optimization work.
- These changes target the highest-yield short-lived allocations first and reduce memory traffic without changing public behavior.

Follow-up triggers:
- If the peer-policy scans are still prominent after the active-slot pass, split hot peer state from cold per-peer storage and benchmark a fuller SoA layout.
- Apply the same request-arena pattern to other RPC endpoints that still materialize temporary object graphs.
- Connect to PEX-discovered peers through the existing addPeerForTorrent machinery, respecting all connection limits.
- Cap added/dropped lists at 50 peers per message and enforce 60-second intervals per peer, as recommended by BEP 11.

### 2026-04-01: Sparse Torrent Tick And Peer-Churn Registry Pass

Context:
The shared event loop had already been widened to support many more torrents, but the hot periodic paths still paid for repeated scans over peer and torrent collections. The remaining `/sync` path also rebuilt categories/tags JSON on every poll, and peer-list bookkeeping still used linear duplicate checks.

Decision:
- Keep a dense per-torrent peer slot list and a `torrents_with_peers` list so periodic torrent work only touches active torrents.
- Add per-peer indices for the idle and active peer lists so `markIdle` / `unmarkIdle` / `markActivePeer` / `unmarkActivePeer` are O(1).
- Cache category and tag JSON in the daemon stores and reuse that cache from `/sync/maindata`.
- Add benchmark surfaces in `src/perf/workloads.zig` for `tick_sparse_torrents`, `peer_churn`, and `sync_delta` so the hot paths can be measured before and after layout changes.

Reasoning:
- The sparse-torrent benchmark showed that cross-product scans are the real cost, not allocation churn, when most torrents are idle seeds.
- Peer-churn work validated that the linear membership scans were pure overhead; the O(1) index change removes them entirely.
- `/sync` still benefits from cache reuse, but the biggest wins came from reducing traversal work first.

Follow-up triggers:
- If `/sync` continues to dominate, move more torrent state into a dedicated hot-summary registry instead of deriving it from live torrent/session objects on every poll.
- If seed or uTP profiles still show allocator or syscall overhead after these registry changes, revisit plaintext scatter/gather and outbound UDP queueing with the same benchmark discipline.

Reasoning:
- Delta encoding is required by BEP 11 and minimizes bandwidth (only changes are sent).
- Lazy allocation avoids wasting memory for private torrents where PEX is forbidden.
- Reusing addPeerForTorrent ensures PEX connections go through the same limit checks, dedup, and half-open tracking as tracker-discovered peers.
- The tick-based approach (scanning peers each cycle) is simple and correct; the connected peer set is always accurate even if peers disconnect between PEX messages.

Follow-up triggers:
- Add PEX-specific connection rate limiting if PEX amplification becomes a concern.
- Add integration test with multiple daemon instances exchanging peers via PEX.

### 2026-03-30: Magnet Link Support (BEP 9)

Context:
Magnet links are the dominant way users share torrents. The daemon already advertised ut_metadata in BEP 10 handshakes but did not implement the metadata download protocol.

Decision:
- Implement BEP 9 metadata download as a synchronous background thread operation, not through the async event loop.
- Metadata fetch runs before the normal download path: announce to trackers with just the info-hash, connect to peers one at a time, perform BEP 10 + BEP 9 handshake, download metadata pieces sequentially.
- Once metadata is verified (SHA-1 matches info-hash), synthesize a minimal .torrent file and fall through to the normal Session.load/download path.
- Serve metadata to peers who request it via the event loop's protocol handler (using tracked sends for io_uring buffer safety).
- Extension handshake now includes metadata_size when we have torrent data.
- API follows qBittorrent convention: `urls=` parameter in the add endpoint accepts magnet URIs.

Reasoning:
- Running metadata fetch on a background thread (blocking Ring) keeps the code simple and avoids adding metadata assembly state to every peer slot in the event loop. Metadata download is a one-time operation per torrent.
- Synthesizing .torrent bytes from the info dictionary allows the rest of the codebase (Session, PieceStore, tracker announces) to work unchanged.
- Serving metadata to other peers via the event loop is important for swarm health and is a relatively small addition.
- The 10 MiB metadata size cap guards against malicious peers.

Follow-up triggers:
- Add parallel metadata piece requests when multiple peers are available.
- Add retry logic across peers if metadata hash verification fails.
- Support trackerless magnets once DHT is implemented.

### 2026-04-01: Keep API Connections Alive And Precompute MSE Responder Matches

Context:
The existing `api_get_seq` workload was dominated by repeated accept/connect/close churn for WebUI-style polling, and the inbound MSE responder path still allocated and copied all active torrent hashes per connection before recomputing `hashReq2` linearly across them.

Decision:
- Keep HTTP/1.1 connections alive by default in the RPC server, reusing the client slot and buffered receive storage across sequential requests unless the client explicitly sends `Connection: close`.
- Parse request framing into a consumed-length result so the server can retain pipelined leftovers in the receive buffer instead of forcing one-request-per-connection behavior.
- Maintain a shared `req2 -> info_hash` lookup table in the shared event loop and initialize inbound MSE responder handshakes from that lookup instead of heap-copying the torrent hash list into every peer.
- Add explicit perf workloads for sequential API polling, MSE responder preparation, and tracker HTTP reuse potential.

Reasoning:
- The sequential RPC workload improved from `2.41e8 ns` to `9.56e7 ns` and `8.71e7 ns` on repeat runs with the same `4000` requests / `8` clients shape, which is a large enough win to justify the extra request-framing logic.
- The MSE responder-prep workload improved from `1.019e9 ns`, `2001` allocs, and `800 MB` of churn to `5.21e4 ns` / `3.57e4 ns` and only setup-time map allocations at `20,000` torrents, which is exactly the kind of scale-path improvement the shared daemon needs.
- A tracker-like loopback benchmark showed strong microbenchmark upside for connection reuse (`~7.31e8 ns` / `7.04e8 ns` fresh versus `~2.83e8 ns` / `2.72e8 ns` reused for `2000` requests), but that result is still benchmark-only. The current daemon still needs a broader shared tracker-client ownership model before reusing connections across real torrent sessions.

Follow-up triggers:
- If WebUI polling remains prominent, consider header-buffer reuse in the API server so the keep-alive path also cuts the remaining per-response header allocation.
- If tracker reuse is pursued in production, do it as a shared executor/pool across torrent sessions instead of a per-session connection cache.

### 2026-04-01: Share Tracker I/O And Reuse HTTP Tracker Connections

Context:
The daemon-side tracker path still spawned detached announce/scrape threads and lazily created per-session tracker rings. A loopback benchmark already showed strong upside for HTTP keep-alive, but that transport reuse was not wired into the real announce/scrape path.

Decision:
- Add a shared `TrackerExecutor` for daemon-side announces and scrapes. It owns one ring, one DNS resolver, and one persistent HTTP client instead of letting each `TorrentSession` lazily create tracker I/O state.
- Route `SessionManager.forceReannounce`, seed-transition completion announces, and periodic scrapes through that executor. Keep the old per-session detached-thread path only as a fallback when no shared executor is attached.
- Extend the HTTP tracker path with optional plain-HTTP keep-alive reuse, owned by the executor's client. HTTPS and UDP tracker requests still use one-shot transports.
- Add a real benchmark surface for the production tracker path: the former fresh-request path versus `tracker_announce_executor`.
- Do not move tracker jobs onto the shared peer `EventLoop` ring in this pass.

Reasoning:
- The real announce-path benchmark improved from `8.49e8 ns` / `8.80e8 ns` fresh to `4.28e8 ns` / `4.50e8 ns` through the shared executor at `2000` requests. That is a repeatable `~1.9x` to `2.0x` win on this host.
- Sharing tracker I/O state removes the per-session ring ownership model without introducing a general threadpool. There is one worker and one queue for tracker jobs.
- Using the main peer `EventLoop` ring safely would require turning tracker HTTP/HTTPS/UDP flows into proper asynchronous state machines. The former synchronous HTTP API would stall peer processing if called directly on the shared peer loop thread.

Follow-up triggers:
- If HTTP tracker reuse still matters after this pass, teach the executor-owned client to pool more than the current small set of plain HTTP endpoints and measure mixed-tracker workloads.
- If the daemon needs tracker work on the main peer ring, first redesign tracker I/O as incrementally-driven state machines with explicit CQE routing instead of calling the current synchronous HTTP helper on the peer loop thread.

### 2026-04-01: Cache Live Torrent Byte Totals For `/sync` Stats

Context:
The sparse peer/torrent registry pass removed the worst cross-product scans, but the live stats path still rebuilt per-torrent byte totals by summing every attached peer inside `getSpeedStats()` and `updateSpeedCounters()`. A dedicated workload was needed to measure the live `SessionManager.getAllStats()` path, not just `/sync` JSON formatting.

Decision:
- Add `downloaded_bytes` and `uploaded_bytes` to `TorrentContext` and update them incrementally when piece payload bytes are received or sent.
- Make `EventLoop.getSpeedStats()` and `peer_policy.updateSpeedCounters()` read those cached totals instead of rescanning each torrent's peer list.
- Add a live synthetic workload, `sync_stats_live`, that builds a shared-loop `SessionManager` with `10k` torrents and sparse active peers, then measures the hot stats path directly.
- Keep `seed_plaintext_burst` and `utp_outbound_burst` in the perf harness as measurement surfaces, but do not land new production changes for those paths in this pass.

Reasoning:
- The new live-stats workload improved from `19,509,532 ns` to `4,886,050 ns` and `4,046,868 ns` on repeat runs at `10,000` torrents / `1,000` peers / `scale=20`, which is a large enough win to justify the narrow cache.
- This is a smaller and safer change than a full torrent hot-summary registry. The expensive part of the current path was repeated byte aggregation, not queue position lookup or JSON emission.
- The cached totals also fix semantics: torrent byte totals are now cumulative across peer disconnects instead of being derived only from currently attached peers.
- A first outbound uTP queue cleanup pass removed allocator churn, but benchmark time stayed noisy and roughly flat, so it was explicitly rejected for now instead of being carried as speculative complexity.

Follow-up triggers:
- If `/sync/maindata` still dominates at very high torrent counts, move more fields into a dedicated hot registry rather than repeatedly walking `TorrentSession` objects.
- Revisit seed plaintext scatter/gather only if the new `seed_plaintext_burst` workload justifies the buffer-lifetime refactor needed for a correct `sendmsg` path.
- Revisit uTP queueing only with a design that can show a clear wall-clock win, not just fewer allocations.

### 2026-04-01: Seed Upload Syscall Feasibility Favors `sendmsg`, Not `splice`

Context:
The remaining obvious seeding opportunity is the plaintext upload path, which still copies piece payloads into one contiguous heap buffer before each send. The question was whether to pursue vectored `sendmsg`, `sendmsg_zc`, `splice`/`sendfile`, or fixed buffers for the upload path.

Decision:
- Add benchmark-only workload surfaces for:
  - contiguous copy over TCP: `seed_send_copy_burst`
  - vectored header + piece slices over TCP: `seed_sendmsg_burst`
  - file-to-pipe-to-socket transfer via `io_uring` `splice`: `seed_splice_burst`
- Do not land a production seed `sendmsg` path yet.
- Do not pursue `splice` / `sendfile` for the current seed path.
- Do not prioritize `READ_FIXED` / `WRITE_FIXED` for seeding yet.

Reasoning:
- On the same TCP benchmark shape (`200` iterations, `8` blocks per burst), vectored `sendmsg` improved from roughly `54` to `59 ms` down to roughly `39` to `46 ms`, about a `23%` to `33%` win, and reduced transient bytes from `26.2 MB` to `72 KB`.
- `splice` was much slower on the same shape, around `149` to `180 ms`. That lines up with the extra syscall/CQE count and the fact that BitTorrent piece framing still needs a separate header send per block.
- `sendfile` is not the right abstraction for the current daemon design. `io_uring` exposes `splice`, and `sendfile` semantics still do not solve the header problem, multi-file block spans, or MSE encryption.
- `READ_FIXED` / `WRITE_FIXED` help the disk-buffer layer, not the socket-framing layer. They could reduce piece-read buffer churn, but they do not remove the need to keep message headers and payload pages alive across the socket send. The current huge-page piece cache already addresses part of that memory/TLB problem.
- The real blocker for a production vectored seed send is buffer lifetime: queued responses currently reference cached piece buffers that can be replaced before the send CQE arrives. A correct `sendmsg` implementation needs explicit ownership, likely refcounted piece-buffer objects or equivalent tracked lifetimes.

Follow-up triggers:
- If the plaintext upload path matters in real swarms, implement tracked vectored sends with explicit piece-buffer ownership and partial-send fallback.
- Consider `sendmsg_zc` only after that ownership model exists, because zero-copy notifications add CQE complexity but do not remove the lifetime requirement.

### 2026-04-01: Land Plaintext Seed `sendmsg` with Owned Piece Buffers

Context:
The benchmark-only feasibility pass showed that plaintext scatter/gather was promising, but the production seed path still copied every block into a contiguous buffer because queued piece slices did not survive safely across async send completion.

Decision:
- Add refcounted seed `PieceBuffer` objects and use them for pending reads, the cached piece, deferred cache release, and queued seed responses.
- Extend tracked peer sends so `PendingSend` can own either a contiguous buffer or a stable vectored-send state with header storage, iovecs, and retained piece-buffer references.
- Use vectored `sendmsg` for plaintext seed uploads only.
- Keep the contiguous copy path for encrypted peers, because MSE still needs in-place encryption over one contiguous buffer.

Reasoning:
- The production-path workload `seed_plaintext_burst --iterations=500 --scale=8` improved from roughly `27.9` to `30.4 ms` down to roughly `12.5` to `13.0 ms`, about a `2.2x` to `2.4x` win.
- Transient bytes on that same workload dropped from `65.6 MB` down to `276 KB`, which is the main memory win for the upload path.
- The first production implementation allocated four small objects per send batch. Folding the vectored send state into one backing allocation reduced that to one small allocation per batch, bringing allocation count to `1001` on the benchmark instead of the initial `2001`.
- Partial-send handling now resubmits either contiguous or vectored sends through the same tracked-send path, so the new seed path does not need a second completion mechanism.

Follow-up triggers:
- If plaintext seeding remains hot in real swarms, pool or inline the vectored send state so allocation count also drops below the old copy path.
- Consider `sendmsg_zc` only after validating the new ownership model under real workloads; it does not remove the lifetime requirement.

### 2026-04-01: Pack Plaintext Seed Send State into One Allocation

Context:
The first production plaintext `sendmsg` path removed the large payload copy and cut transient bytes sharply, but it still allocated a `VectoredSendState` object plus a separate backing block for every batch. That doubled alloc-call count on `seed_plaintext_burst` from `501` to `1001`.

Decision:
- Pack the `VectoredSendState` struct into the same backing allocation as the batch headers, iovecs, and retained piece-buffer references.
- Keep the rest of the ownership model unchanged: refcounted `PieceBuffer` pages still outlive the socket CQE, and partial sends still resubmit through the tracked send path.

Reasoning:
- The production-path workload `seed_plaintext_burst --iterations=500 --scale=8` improved from the first `sendmsg` landing at roughly `12.5` to `13.0 ms` down to roughly `10.7` to `12.8 ms`.
- Alloc-call count dropped from `1001` back to `501`, matching the old copy path while keeping the new low transient memory footprint of `276 KB`.
- This change is low risk because it does not alter CQE routing, rate accounting, or the plaintext/encrypted path split. It only changes how the tracked vectored send state is allocated.

Follow-up triggers:
- If plaintext seeding is still hot under real swarm traffic, consider pooling the packed vectored send blocks or trying `sendmsg_zc`.
- Keep the encrypted copy path unless MSE gains a separate framing/encryption strategy.

### 2026-12-23: Refactoring Review Outcomes

Context:
An adversarial review of the architecture made twelve recommendations (R1 to R12) and found bugs that shared a few causes: the same text parsed in several places, and requests whose owner could disappear. The owner wants modular code that is hard to misuse, without a cost on hot paths.

Decision:

| Recommendation | Judgement | State |
|---|---|---|
| R1 one state machine for piece assignment | Accept | After the disk-error merge. The stall bug is fixed first |
| R2 cancellable requests with a handle | Accept | After the disk-error merge |
| R3 parse a request body once, by content type | Accept | In progress with API compatibility |
| R4 one checked `Url` type, executor builds the Host header | Accept | Done, `src/net/url.zig` |
| R5 pure response decoder | Accept | Next in the HTTP code |
| R6 one module for HTTP text | Accept | Done, `src/net/http_text.zig`. `src/rpc/` moves after its branch merges |
| R7 one path that applies preferences | Accept | In progress with API compatibility |
| R8 table-driven `varuna-ctl` with exit codes | Accept | Done |
| R9 JSON text type for names that are not UTF-8 | Accept | In progress with API compatibility |
| R10 session lifecycle out of `main.zig` | Accept | After R2, together with the magnet fixes |
| R11 merge the epoll pair and the kqueue pair | Accept, low priority | Later. `src/io/kqueue_waiters.zig` is already shared |
| R12 guard rails and dead code | Accept in part | Done, except for the double close in `createListenSocket`: nothing called that function, so it was deleted |

Reasoning:
- `http_parse.appendRequest` is the only writer of HTTP requests, so the check against injected headers is there, and not in each caller.
- Raw spaces in web seed URLs and redirects are sent as `%20`. The review suggested rejecting them, but such URLs are published and worked before. Control bytes are always rejected.
- `ban --reason` was removed from `varuna-ctl`, because the API has no such field and the value was dropped without a message.
- A login in a URL is accepted but not sent, as before.

Follow-up triggers:
- If a tracker or web seed needs a login from the URL, add an `Authorization` header in the executor.

### 2026-12-23: Property Tests With Hegel

Context:
Parsers read what trackers, peers and users send. The hand-written fuzz tests feed random bytes, which most parsers refuse at the first byte, and they check only that nothing crashes. A property test makes structured input, checks what the result means, and shortens the input that fails.

Decision:
- Use `hegel-zig` 0.1.0 with `libhegel` 0.48.0, both pinned by hash. Only the test binary of `zig build test-properties` links it.
- The engine is a prebuilt native library. Nix fetches it once into the store and names it in `VARUNA_LIBHEGEL`. `build.zig` never downloads it. Without the variable the build works, and says that the property tests were skipped.
- `zig build test` runs 100 inputs for each property, `verify` 2,000, `verify -- --full` 5,000. The six slow ones get a fiftieth of that, but at least 100.
- Each property has at least one mutant in `tests/mutants.zon`, so that it is known to fail.
- `tests/properties/harness.zig` turns a crash, an endless loop, a leak and a too large allocation into an ordinary failure, because the library cannot survive them.

Reasoning:
- Shortening is what makes a failure readable, and it is the part that is expensive to write. Hegel shortens through the choices of the generator, so generators need no code for it.
- The earlier `std.testing.fuzz` tests misread their corpora and checked almost nothing, and nobody noticed. Hence the mutants.

Follow-up triggers:
- If `hegel-zig` does not follow the next Zig release, keep the generators and replace the engine: only `harness.zig` and the `draw` calls depend on it.
- If the prebuilt library is no longer acceptable, build it from source in Nix.

### 2026-12-24: `skip_checking` Trusts the Files, but Never Sends an Unchecked Piece

Context:
A new torrent with existing files is checked before it seeds. Users who import a large collection from another client want to skip that. The files may still be wrong.

Decision:
- Do as libtorrent's `seed_mode`: the torrent is complete at once, each piece is checked before its first upload, and a wrong piece ends the mode with a check of the whole torrent.
- A missing or short file ends it before the start, with the usual check. A longer file is accepted. libtorrent does the same.
- The flag is dropped and saved as dropped before any file is created.
- Which pieces are unchecked is saved in a new column, not in `unverified_pieces`, which a start reads back.
- The hash of a piece comes from the .torrent bytes in memory, and the piece from the read that the upload needs anyway.

Reasoning:
- A block with wrong bytes can get varuna banned by its peers, and on a private tracker it can hurt the account of the user. A check before the first upload costs one hash of data that is in memory already.
- One wrong piece means that the promise was wrong, so nothing else about the files can be trusted either.

Follow-up triggers:
- If users have v2 torrents without piece hashes in a large collection, ask peers for the hashes first.
- If other clients hang on unanswered requests, add the reject message of BEP 6.
