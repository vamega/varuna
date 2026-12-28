# Passive connection status and the remaining `torrents/add` flags

## What changed and why

Varuna now exposes a passive inbound-reachability status for WebAPI clients and
honors the remaining qBittorrent 5.3.2 `torrents/add` parameters (`forced`,
`cookie`, and `stopCondition`). This removes the placeholder `connected` value
and lets clients and automation send authenticated torrent URLs and stop newly
added torrents without extra requests.

- **Passive `connection_status`**:
  - `EventLoop` records `has_external_inbound_peer` when an inbound TCP or uTP
    peer completes its BitTorrent handshake from a non-local address
    (`!address.isLocal`). The check is in the shared
    `continueInboundHandshake` path, so uTP and TCP behave the same.
  - The flag is cleared when either listener is detached/stopped, when the peer
    network is rebound, and whenever `source.trouble != null`.
  - `EventLoop.connectionStatus()` returns `disconnected` when the loop is
    missing or the binding is in trouble, `connected` after a non-local inbound
    handshake, `firewalled` when peers or DHT nodes are known, and otherwise
    `disconnected`.
  - Both `/api/v2/transfer/info` and `/api/v2/sync/maindata` (`server_state`)
    use the same status string. `/sync/maindata` already writes `server_state`
    on every response, so transitions appear without extra revision state.
- **`forced`**: accepted as a boolean add option and passed to
  `startSessionLocked(..., forced)` so it skips queue limits. It is ignored with
  `stopped=true`, matching qBittorrent 5.3.2, and the saved run state is
  `.forced`.
- **`cookie`**: accepted as a form/multipart parameter, validated at request time
  against control bytes (CR, LF, NUL, other header-breaking controls) and the
  `HttpExecutor` 512-byte cookie limit, and attached to the HTTP executor job
  for remote HTTP(S) `.torrent` fetches. The existing redirect code strips it
  when the redirect crosses servers, and the deferred retry path keeps the
  cloned option while waiting for a VPN/interface. Raw values are never logged.
- **`stopCondition`**: added `StopCondition` (`None`, `MetadataReceived`,
  `FilesChecked`), parsed case-sensitively with unknown/empty values falling
  back to `None`. A magnet link with `MetadataReceived` saves metadata and stops
  before starting the file check/download; a `.torrent` with
  `MetadataReceived` stops immediately at add. `FilesChecked` stops the torrent
  after its first startup verification (or skipped-check startup) instead of
  starting downloads or seeding. The torrent is persisted as `run_state =
  .stopped`, `stopped_by_user` is set, and the one-shot condition is cleared so
  a later manual resume runs normally. `stopped=true` still takes precedence and
  clears the condition.

## What was learned

Empirical checks against the pinned `qbittorrent-nox` 5.3.2 showed:

- `connection_status` is `disconnected` briefly at qBittorrent startup, then
  becomes `firewalled` once libtorrent's listener is up even with zero peers and
  DHT disabled. The WebAPI comparison reaches its `sync/maindata` step after
  that transition, so it still differs from Varuna's requested passive model
  (`disconnected` when it has no peers/DHT and no inbound handshake). The
  `*/connection_status` accepted difference stays in `api_compat.zig` with an
  updated explanation.
- `torrents/add` with `stopped=true&forced=true` sets `force_start=false`; forced
  only matters on start. `forced=true` without stopped gives `forcedMetaDL` /
  `forcedDL`.
- `stopCondition` names are case-sensitive; `fileschecked` and `Bogus` behave as
  `None`. `FilesChecked` also stops when there are no existing files or with
  `skip_checking=true`. `stopped=true` ignores the stop condition on the first
  manual start.
- `MetadataReceived` on an ordinary `.torrent` file stops immediately, because
  metadata is already present.

## Remaining issues / follow-up

- `stop_condition` is intentionally in-memory only (no schema bump). If the
  daemon restarts between add and the trigger, the torrent keeps its saved
  running state and the one-shot condition is lost; it will not stop after the
  following check or metadata arrival.
- `connection_status` cannot be removed from the API comparison accepted list
  until Varuna's status accounts for qBittorrent's listener-ready transition
  (or qBittorrent's timing changes). The current behavior follows the passive
  model specified for Varuna.
- A UI/TUI badge for `connection_status` was not added in this change.

## Key code references

- `src/io/event_loop.zig:79,263,3724-3742` — `ConnectionStatus`,
  `has_external_inbound_peer`, `noteInboundHandshake`, `connectionStatus`.
- `src/io/event_loop.zig:2317,2382,2406,2636,2641,2829` — listener/rebind and
  binding-trouble resets.
- `src/io/peer_steps.zig:187` — unified inbound handshake hook.
- `src/daemon/session_manager.zig:100-106,1008-1014,1124-1151,1169-1190,2129-2150`
  — add options, cookie job, stop conditions, transfer info.
- `src/rpc/handlers.zig:652-691` — `torrents/add` parameter parsing and cookie
  validation.
- `src/rpc/torrent_add.zig:14-20` — `validCookie`.
- `src/daemon/torrent_session.zig:153-164,581,1126-1137,1617-1620,1806-1809,4008-4011`
  — `StopCondition`, one-shot stop handling and magnet metadata stop.
- `src/rpc/torrent_list.zig:282,297` and `src/rpc/sync.zig:421,445` — WebAPI
  status serialization.
- `tests/connection_status_test.zig`, `tests/add_flags_test.zig`,
  `tests/api_endpoints_test.zig`, `tests/restore_test.zig` — new coverage.
