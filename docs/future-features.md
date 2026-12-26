# Future Features

Deferred features, follow-up work, and historical completion notes. This is not a source-of-truth inventory of what the codebase currently lacks.

Before treating an item as unimplemented, check:
- [STATUS.md](../STATUS.md) for the current implementation state
- the relevant subsystem under `src/`
- recent reports in `../progress-reports/`

Several major areas that used to be planned work already exist in the tree, including uTP, UDP tracker support, DHT, PEX, magnet support, and encryption. Items in this document are either completed historical milestones, deferred work, or remaining follow-up within those areas.

## Native management and optional port forwarding

Keep [native API use cases](native-api.md) independent of the transport.
Existing automation can keep using the qBittorrent WebAPI.

**Deferred — UPnP port forwarding.** Consider opt-in router mappings for the
peer TCP and UDP ports. Keep the management API out of these mappings.
Report which interface and external port each mapping uses, lease expiry,
renewal errors and conflicts. Remove only mappings Varuna created when the
listener changes or shuts down. Test with a simulated gateway before using
a real router. A successful local bind alone cannot establish reachability.
Until this exists, leave `upnp` disabled and use explicit port forwarding.

## 0. ~~Blocking Call Removal~~ (DONE)

Seed async pread is implemented via `IORING_OP_READ` with piece cache and batched block sends.

## 1. ~~systemd-notify support~~ (DONE)

Implemented in `src/daemon/systemd.zig`. Sends `READY=1` after API server is listening and `STOPPING=1` on shutdown. Uses standard POSIX `AF_UNIX`/`SOCK_DGRAM` socket (one-time setup, not hot path). No libsystemd dependency. Supports both filesystem and abstract (`@`-prefixed) sockets.

## 2. ~~SHA-NI and hardware-accelerated SHA-1~~ (DONE)

Implemented in `src/crypto/sha1.zig` with runtime CPU detection and multi-architecture support:

- **x86_64 SHA-NI**: `sha1rnds4`, `sha1nexte`, `sha1msg1`, `sha1msg2` via inline assembly. Runtime detection via CPUID (leaf 7 for SHA, leaf 1 for SSE4.1).
- **AArch64 SHA1 Crypto Extensions**: `sha1c`, `sha1p`, `sha1m`, `sha1h`, `sha1su0`, `sha1su1` via inline assembly. Runtime detection via `getauxval(AT_HWCAP)` checking `HWCAP_SHA1`.
- **Software fallback**: Same algorithm as `std.crypto.hash.Sha1` for CPUs without hardware support.

Detection runs once on first use, result cached in `std.atomic.Value`. A binary compiled on a generic x86_64 target (without `-Dcpu=native`) will still use SHA-NI when run on a capable CPU.

All `std.crypto.hash.Sha1` usages in the codebase replaced with `src/crypto/sha1.zig`.

Note: Zig std lib SHA-256 already has SHA-NI acceleration. SHA-256 for BEP 52 (BitTorrent v2) would use std lib directly.

## 3. ~~uTP support (BEP 29)~~ (DONE)

Core protocol implemented in `src/net/utp.zig`, `src/net/ledbat.zig`, `src/net/utp_manager.zig`:
- Packet header encoding/decoding (20-byte BEP 29 header, all 5 packet types)
- Selective ACK extension
- UtpSocket connection state machine (IDLE -> SYN_SENT/SYN_RECV -> CONNECTED -> FIN_SENT/CLOSED/RESET)
- Three-way handshake (SYN, SYN-ACK, data)
- LEDBAT congestion control (delay-based, 100ms target, slow start + congestion avoidance)
- RTT estimation with Karn's algorithm
- Receive reorder buffer for out-of-order packets
- UtpManager multiplexer: routes packets by connection_id, accept queue for inbound connections

**All integration items completed:**
- ~~Register UDP socket with io_uring event loop (`IORING_OP_RECVMSG` / `IORING_OP_SENDMSG`)~~ DONE
- ~~Add `utp_recv` / `utp_send` OpType variants to event_loop.zig~~ DONE
- ~~Wire UtpManager into PeerState so uTP and TCP peers coexist in the same session~~ DONE
- ~~Outbound retransmission buffer with actual payload tracking~~ DONE
- ~~Timer integration for RTO-based retransmission~~ DONE
- ~~Outbound uTP connections (connect, handshake, peer wire bridge)~~ DONE
- ~~Transport selection wiring: all peer sources (DHT, tracker, PEX) use uTP~~ DONE

Config:
```toml
[network]
enable_utp = true  # default: true
```

Runtime toggle via API: `POST /api/v2/app/setPreferences` with `enable_utp=true|false`.

### High-Speed uTP Packet Pool Follow-Up

The current dynamic outbound uTP buffer removes the old fixed inline socket
footprint, but retained retransmit packets still use per-socket dynamic storage
with full datagram copies. The next pass should move retained packet bytes into
a daemon-preallocated two-class packet pool, add libtorrent-compatible timeout
and resend-limit config, and expose pool pressure diagnostics. See
[utp-packet-pool-plan.md](utp-packet-pool-plan.md).

### ~~Advanced Transport Disposition~~ (DONE)

Implemented in `src/config.zig` as `TransportDisposition` packed struct. Inspired by uTorrent's `bt.transp_disposition` bitfield:

  1 allows outgoing TCP connections
  2 allows outgoing uTP connections
  4 allows incoming TCP connections
  8 allows incoming uTP connections

Config (TOML):
```toml
[network]
# Preset string: "all", "tcp_and_utp", "tcp_only", "utp_only"
transport = "all"

# Or fine-grained list of individual flags:
transport = ["tcp_inbound", "tcp_outbound", "utp_inbound", "utp_outbound"]

# Asymmetric example (TCP receive, uTP send):
transport = ["tcp_inbound", "utp_outbound"]

# Legacy enable_utp = true/false still works for backwards compatibility
```

Runtime toggle via API: `POST /api/v2/app/setPreferences` with granular fields (`outgoing_tcp`, `outgoing_utp`, `incoming_tcp`, `incoming_utp`), integer bitfield (`transport_disposition`), or legacy `enable_utp` (all three forms supported, granular fields take precedence).

GET `/api/v2/app/preferences` returns both the legacy `enable_utp` boolean and the new granular fields plus `transport_disposition` integer.

Enforcement:
- `selectTransport()` in `event_loop.zig` respects outgoing TCP/uTP flags
- With both outgoing flags, a peer is dialed over TCP first. If there is no connection, uTP comes next, at once the first time and later in turns with TCP, in the usual times between two attempts (`PeerCandidateList.connectFailed` in `peer_candidates.zig`). The metadata of a magnet link goes the same way: uTP at once when TCP fails, and no TCP with `utp_only` (`metadata_handler.zig`).
- `peer_handler.zig:handleAccept` rejects inbound TCP when `incoming_tcp` is disabled
- `utp_handler.zig:acceptUtpConnection` rejects inbound uTP when `incoming_utp` is disabled
- UDP listener startup gated on whether any uTP direction is enabled (or DHT is on)

## 4. ~~SO_BINDTODEVICE support~~ (DONE)

Implemented in `src/io/bound_socket.zig`, together with `bind_address`. See [bind-settings.md](bind-settings.md) for what they hold for. Also added port range support (`port_min`/`port_max`).

Config:
```toml
[network]
bind_device = "wg0"       # restrict to this interface
bind_address = "10.0.0.1"  # bind to specific IP
port_min = 6881            # port range start
port_max = 6889            # port range end
```

## 5. ~~systemd socket activation~~ (DONE)

Implemented in `src/daemon/systemd.zig`. Checks `$LISTEN_FDS` and `$LISTEN_PID` at startup per sd_listen_fds(3). If present, uses fd 3+ instead of creating listen sockets. Supports multiple inherited fds (those on `api_port` for the API server, another one for peers). Sets FD_CLOEXEC on inherited fds. Integrated into daemon startup in `src/main.zig` and `src/rpc/server.zig` (initWithFds).

## 6. ~~UDP tracker support (BEP 15)~~ (DONE)

Implemented in `src/tracker/udp.zig` (protocol encode/decode and connection-cache primitives) and `src/tracker/udp_executor.zig` (io_uring-based async executor).

- **Protocol layer**: Full BEP 15 packet encode/decode for connect, announce, scrape, and error responses. Transaction ID generation, connection ID caching with 2-minute TTL, compact peer parsing (IPv4 + IPv6).
- **io_uring executor** (`UdpTrackerExecutor`): Async state machine for the daemon. Uses `IORING_OP_SENDMSG` / `IORING_OP_RECVMSG` on the shared ring. DNS offloaded to background threads. Retransmission timer with BEP 15 exponential backoff. Connection ID cache shared across requests.
- **Daemon integration**: `UdpTrackerExecutor` wired into the event loop (`udp_tracker_send` / `udp_tracker_recv` OpTypes). Torrent sessions auto-detect `udp://` URLs and route announces and scrapes through the UDP executor. HTTP URLs continue through the `HttpExecutor`.
- **Tests**: unit tests cover packet encode/decode, connection cache, retransmission timeouts, error responses, and compact peer parsing; async executor tests cover the live network state machine.

### BEP 34 DNS Tracker Preferences (Deferred)

Varuna does not currently support BEP 34. Tracker hosts are resolved with normal
A/AAAA DNS lookups, and tracker URLs are taken from `announce`,
`announce-list`, magnet `tr=` parameters, and user tracker overrides. The client
does not query TXT records for `BITTORRENT` entries or synthesize preferred
`UDP:` / `TCP:` tracker endpoints from DNS.

This is filed as a low-priority compatibility follow-up. Many private trackers
publish explicit HTTP(S) or UDP announce URLs and do not require BEP 34 for
normal operation. Implementing this would require TXT record support in the DNS
resolver plus tracker URL selection logic that applies the BEP 34 preference
order without overriding explicit private-tracker announce URLs unexpectedly.

## 7. DHT (BEP 5) and PEX (BEP 11) Follow-up

Distributed Hash Table for trackerless peer discovery and Peer Exchange for discovering peers through existing connections are implemented. Remaining work is follow-up and refinement rather than initial bring-up.

See [dht-bep52-plan.md](dht-bep52-plan.md) for the detailed implementation plan covering DHT module layout, routing table design, KRPC protocol, io_uring integration, and phasing.

## 7a. ~~BEP 52 (BitTorrent v2 / Hybrid Torrents)~~ -- Phase 1-5 DONE

All phases implemented:
- **Phase 1-3**: version detection (v1/v2/hybrid), v2 file tree parsing (`src/torrent/file_tree.zig`), SHA-256 Merkle tree (`src/torrent/merkle.zig`), v2 info-hash calculation, file-aligned piece layout, dual-hash verification (SHA-1/SHA-256), hasher thread pool SHA-256 support.
- **Phase 4**: peer wire handshake dual info-hash matching (`src/io/peer_handler.zig`, `src/io/event_loop.zig`), tracker announce with v2 info-hash (`src/tracker/announce.zig`), resume DB schema for v2 info-hash (`src/storage/resume.zig`), BEP 52 v2 reserved bit in handshake (`src/net/peer_wire.zig`).
- **Phase 5**: hash request/hashes/hash reject message exchange (`src/net/hash_exchange.zig`), Merkle proof exchange (`src/io/protocol.zig`), per-file Merkle tree cache (`src/torrent/merkle_cache.zig`), per-file Merkle root verification for multi-piece v2 files (`src/storage/verify.zig`).

See [dht-bep52-plan.md](dht-bep52-plan.md) for the full plan.

## 8. ~~Magnet links (BEP 9)~~ (DONE)

Download torrent metadata from peers via the extension protocol. Implemented: magnet URI parsing, metadata download via ut_metadata, metadata serving to peers, CLI and API support. Remaining: parallel piece requests and further trackerless-magnet polish on top of the existing DHT implementation.

## 9. ~~Encryption (BEP 6 / MSE)~~ (DONE)

Implemented in `src/crypto/mse.zig` and `src/crypto/rc4.zig`:

- **DH key exchange**: 768-bit prime from BEP 6, custom big-integer arithmetic (U768), modular exponentiation
- **RC4 stream cipher**: KSA + PRGA, 1024-byte discard per BEP 6
- **SKEY identification**: HASH('req1', S), HASH('req2', SKEY) ^ HASH('req3', S) pattern
- **Crypto negotiation**: crypto_provide/crypto_select bitmask, supports plaintext (0x01) and RC4 (0x02)
- **Both roles**: initiator (outbound) and responder (inbound) handshake implementations
- **Configurable modes**: forced (RC4 only), preferred (RC4 > plaintext), enabled (both), disabled (plaintext only)
- **Event loop integration**: transparent encrypt/decrypt in peer_handler.zig recv path, protocol.zig and seed_handler.zig send paths
- **API**: encryption mode exposed via qBittorrent-compatible preferences endpoint

Config:
```toml
[network]
encryption = "preferred"  # forced, preferred, enabled, disabled
```

Remaining work for full production readiness:
- Async MSE handshake state machine in the event loop (currently has blocking Ring-based handshake for tools)
- Automatic MSE fallback: try encrypted first, fall back to plaintext on failure
- Connection-level MSE initiation before BT handshake in the event loop connect flow

## DHT Improvements

### Done

- ~~**Persist routing table to SQLite**~~: Saves to `~/.local/share/varuna/dht.db` on shutdown, loads on startup. Warm table skips bootstrap entirely.
- ~~**Parallel bootstrap**~~: Two parallel `find_node` lookups (own ID + random) with full K=8 fan-out. Cold bootstrap completes in ~1 second.
- ~~**`forceRequery` on torrent integration**~~: Fixes race where DHT peers were found before the torrent was registered in the event loop.

### Remaining

- **Seed from PEX-discovered nodes**: when PEX messages arrive with DHT port info, add those nodes to the routing table immediately.
- **Bootstrap from connected peers**: after BT handshake, if the peer sent a PORT message (BEP 5), ping that node as a bootstrap entry.
- **Pull-based peer delivery model**: Switch DHT from a push-based global queue to a pull/callback model (like libtorrent) where the torrent initiates its own DHT search and receives peers via callback. This would eliminate the `forceRequery` workaround. Low priority — the current approach is functionally correct. See [dht-callback-model.md](dht-callback-model.md) for full analysis.

## Persistence Backend Follow-Up

SQLite remains the production persistence layer for resume state and DHT state.
There is still value in tracking an alternate persistence backend for simpler
deployments and deterministic testing.

Feature request:
- Add backend-shaped persistence adapters for the resume DB and DHT persistence
  layer.
- Keep SQLite as the default adapter.
- Provide a simple file-backed adapter as an initial alternative. A bencoded
  file format is sufficient for a first version because the data is trusted
  daemon-owned state, not peer-supplied network input.
- Cover resume data needed for restart correctness: known-complete pieces,
  transfer totals, per-torrent limits, queue positions, tags/categories, tracker
  overrides, and v2 info-hash state.
- Cover DHT data needed for warm startup: node ID and persisted routing-table
  nodes.
- Make the adapter shape usable from simulator/fault-injection tests without
  requiring SQLite or real filesystem behavior.

This is not currently scheduled. See
[sqlite-simulation-and-replacement.md](sqlite-simulation-and-replacement.md) for
the deeper design study and tradeoffs around simulating or replacing SQLite.

## API Compatibility

See [api-compatibility.md](api-compatibility.md) for the full qBittorrent WebAPI compatibility matrix, including which endpoints are implemented, which return placeholder data, and which are explicitly unsupported or deferred.

## ~~Graceful Shutdown~~ (DONE)

Implemented in `src/io/event_loop.zig` (draining state, drain deadline, `hasPendingTransferWork`), `src/io/peer_policy.zig` (skip piece assignment during drain), `src/io/web_seed_handler.zig` (skip web seed assignment during drain), `src/io/peer_handler.zig` (reject inbound connections during drain), `src/daemon/torrent_session.zig` (`leaveTrackers`), `src/main.zig` (drain orchestration, final state persistence).

On SIGTERM/SIGINT:
1. **Stop accepting new work**: `tryAssignPieces` and `tryAssignWebSeedPieces` return immediately, `handleAccept` rejects inbound connections, `addPeerForTorrent` and `addUtpPeer` return `error.ShuttingDown`.
2. **Drain in-flight transfers**: pending disk writes, hasher jobs, and active piece downloads are allowed to complete.
3. **Timeout**: configurable `shutdown_timeout` (default 10s) covers draining and final cleanup. The drain ends early to reserve time for cleanup; when the full budget expires, the process exits if the event loop can dispatch its deadline.
4. **Persist state**: resume DB writes flushed at drain start and again before final exit.
5. **Send tracker stopped event**: `event=stopped` announces submitted to all trackers (fire-and-forget) at drain start.
6. **Double-signal escape hatch**: a second SIGTERM/SIGINT during drain forces immediate shutdown.

Config:
```toml
[daemon]
shutdown_timeout = 10  # seconds, 0 = skip drain, 1s cleanup ceiling
```

An explicit WebAPI `timeout=0` during an existing drain forces immediate exit
and may cut off its own reply.

For a 30-second budget, transfer draining can use up to 20 seconds and final
cleanup gets the remaining 10. A normal stop may finish earlier. The shutdown
deadline remains armed through event-loop teardown, including waits for I/O
completions. A blocked thread join or a backend that cannot dispatch any
completion can still prevent an in-process deadline from firing. For a
systemd-managed daemon, set `TimeoutStopSec=35s` (assuming no `ExecStop` step)
as a separate hard-kill fallback for `systemctl stop`. systemd's clock begins
when it starts the stop job, so leave a few seconds for signal delivery and
scheduling. A WebAPI shutdown does not start a systemd stop job and therefore
does not get this external fallback.

For a 30-second Varuna setting, a systemd drop-in can contain:

```ini
[Service]
TimeoutStopSec=35s
```

## Smart Ban

Peer penalization based on hash failures. Phase 0 is implemented; Phases 1-2 are planned. Based on [libtorrent's smart ban algorithm](https://blog.libtorrent.org/2011/11/smart-ban/).

### Phase 0: Basic trust-point banning (implemented)

`hashfails: u8` and `trust_points: i8` fields on the `Peer` struct (`src/io/types.zig`). On piece hash failure in `processHashResults` (`src/io/peer_policy.zig`), the peer that downloaded the failed piece is penalized: `trust_points` decremented by 2, `hashfails` incremented. At `trust_points <= -7` the peer's IP is banned via `ban_list.banIp()` and disconnected. On hash success, negative `trust_points` recover by 1 (slow recovery). Web seed sentinel slots are excluded (handled by `WebSeedManager`). `hashfails` is exposed in the `/api/v2/sync/torrentPeers` response.

### Phase 1: Smart ban data structures

New file `src/net/smart_ban.zig` with a `SmartBan` struct:

```
block_hashes: HashMap((torrent_id, piece_index, block_index) -> {peer_address, sha1_digest})
```

- `recordFailedPiece(torrent_id, piece_index, piece_data, block_size, peer_address)` — compute per-block SHA-1 digests and store them. Called when a piece fails hash verification.
- `checkPassedPiece(torrent_id, piece_index, piece_data, block_size) -> []Address` — compare stored digests from the failed download against the now-verified data. Return addresses of peers whose blocks changed (sent corrupt data).
- `clearTorrent(torrent_id)` — free entries when a torrent is removed or becomes a seed.

Memory: ~42 bytes per block entry. A 1MB piece with 16KB blocks = 64 entries = ~2.7KB per failed piece. Even 1000 concurrent failures = ~2.7MB.

### Phase 2: Integration

Wire `SmartBan` into `processHashResults` in `src/io/peer_policy.zig`:
- On hash failure: call `recordFailedPiece` with the piece buffer (still in memory, no disk read needed)
- On hash success: call `checkPassedPiece`, ban any returned addresses via `ban_list`
- On torrent removal/seed: call `clearTorrent`

Add `smart_ban: ?*SmartBan` field to `EventLoop`. Event-loop-thread-only, no mutex needed.

### Simplifications vs libtorrent

- **No async disk reads**: libtorrent's smart_ban reads blocks back from disk because the cache may evict them. Varuna hashes directly from the in-memory piece buffer at the point of hash-result processing.
- **Single peer per piece**: libtorrent uses `get_downloaders()` for multi-source piece attribution. Varuna currently downloads each piece from one peer, so all blocks are attributed to the same peer. The data structure is block-level for future-proofing.
- **No `force_copy` issue**: no disk cache eviction race.

### Multi-source piece assembly (prerequisite for full smart ban)

Currently each piece is downloaded entirely from one peer. Multi-source assembly — requesting different blocks of the same piece from different peers simultaneously — is needed for the smart ban algorithm to show its full value. Without it, a failed piece always implicates exactly one peer (making basic trust-point banning sufficient). Multi-source assembly is planned as a follow-up after smart ban Phase 0-2.

## Will Not Implement

### Time-based alternative speed scheduling

qBittorrent offers an "alt speed" scheduler that automatically switches between normal and reduced speed limits based on time of day. Varuna will not implement this. Users who need scheduled rate changes should use external tooling (e.g., `cron` + `varuna-ctl setDownloadLimit`/`setUploadLimit`) to adjust limits at desired times. This keeps the daemon simpler and avoids embedding a scheduler for a feature that cron handles better.

### Watch folder auto-add

Monitoring a directory for new `.torrent` files and auto-adding them is out of scope for the varuna daemon. This functionality should be implemented as a separate lightweight daemon that watches the folder and uses the varuna API (`/api/v2/torrents/add`) to add torrents. Tools like `inotifywait` + a shell script, or a purpose-built sidecar, are better suited for this than embedding filesystem watching into the torrent daemon.

### RSS feed auto-download

Monitoring RSS feeds for new torrents (e.g., for TV show automation) is out of scope for the varuna daemon. This should be a separate daemon/service that polls RSS feeds, filters entries, and uses the varuna API to add matching torrents. Keeping RSS parsing, feed scheduling, and filter rule management out of the torrent daemon avoids unnecessary complexity and allows users to choose their preferred RSS tooling.
