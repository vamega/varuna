# Varuna

Varuna is a BitTorrent daemon and set of companion command-line tools written in Zig. It is designed primarily for Linux using a single-threaded `io_uring` event loop, with a focus on private-tracker compatibility, predictable file handling, and a qBittorrent v2-compatible WebAPI.

## Project Status

Varuna has been developed with substantial AI assistance under human guidance and review. The codebase is under active development and continues to change.

Core downloading, seeding, private-tracker handling, persistence, and WebAPI compatibility work today and are covered by automated tests, deterministic whole-daemon simulation, and comparison checks against qBittorrent. Even so, rough edges and bugs can still surface under real-world setups. If you are trying Varuna for the first time, test it with a separate configuration, resume database, and download directory, and keep backups of anything you cannot easily replace.

## Included Programs

| Program | Purpose |
| --- | --- |
| `varuna` | The BitTorrent daemon and HTTP WebAPI server. |
| `varuna-tui` | Keyboard-driven terminal client for managing a running daemon. |
| `varuna-ctl` | Command-line client for scripting and controlling the daemon over its WebAPI. |
| `varuna-tools` | Standalone offline torrent utilities and qBittorrent/rTorrent collection import. |

## What It Supports

- **BitTorrent protocol**: v1, v2, and hybrid torrents (BEP 52, including Merkle proof / hash exchange and dual-hash verification on hybrids), HTTP/HTTPS and UDP trackers (BEP 15), multi-tracker tiers (BEP 12), periodic scrape, private torrent enforcement (BEP 27: disables DHT, PEX, and manual peer additions; uses one tracker at a time with failover), magnet links (BEP 9), Extension Protocol (BEP 10), DHT (BEP 5 and BEP 32 IPv6), PEX (BEP 11), uTP with LEDBAT congestion control and per-direction TCP/uTP transport controls (BEP 29), MSE/PE encryption (BEP 6), web seeds (BEP 19), super-seeding (BEP 16), partial seeds (BEP 21), IPv6 peers (BEP 7), selective and sequential downloads, per-block corrupt-peer banning (smart ban), and optional peer-ID masquerading (`network.masquerade_as`).
- **Storage and data safety**: SQLite resume database in WAL mode; pieces are recorded as complete only after an `fsync`/`fdatasync` barrier; disk errors isolate and stop only the affected torrent (recording the error in `error_msg`) rather than taking down the daemon; deletion with data removal preserves files still owned by cross-seeded torrents; asynchronous file moves check destinations before moving, refuse to overwrite existing files, and can recover or roll back if interrupted; optional staging directory for incomplete downloads (`temp_path`); `skip_checking` support for importing existing libraries with piece verification before first upload.
- **Networking**: Separate interface and address binding for torrent traffic (`network.bind_device`, `network.bind_address`) and the WebAPI (`daemon.api_device`, `daemon.api_bind`), with automatic listener recovery when interfaces disappear and return; Linux DNS routing via systemd-resolved over Varlink with device-bound `c-ares` fallback (or explicit `c_ares` / `varlink` modes); outbound torrent proxies over `socks5://` / `socks5h://` (including UDP ASSOCIATE for UDP trackers, uTP, and DHT) and `http://` / `https://` CONNECT, with proxy-side hostname resolution.
- **WebAPI**: Provides qBittorrent WebAPI v2 compatibility so existing WebUIs (such as qui or Flood) and automation tools can talk to Varuna, alongside a small set of `/api/v2/varuna/*` extensions for async move jobs and logging delivery counters. The compatibility baseline is **qBittorrent `5.3.2` / WebAPI `2.16.2`**, verified by `zig build test-api-compat`.
- **Logging**: Structured `logfmt` or `json` output to stderr and/or an append file, plus direct Linux systemd journal output (`native`, `json`, or `logfmt`) with bounded queues, severity-reserved slots, automatic journal reconnection, and delivery statistics at `GET /api/v2/varuna/log/stats`.
- **I/O backends**:
  - **Linux**: `io_uring` is the primary backend (requires Linux 6.6+, 6.8+ preferred). The default `daemon.io_backend = "auto"` selects `io_uring` when available and falls back to `epoll_posix` in environments where `io_uring` is blocked or unavailable. Setting `io_backend = "io_uring"` fails startup if `io_uring` cannot be used.
  - **macOS**: `kqueue_posix` is available for local development and testing.
  - **mmap variants** (`epoll_mmap`, `kqueue_mmap`): available as alternatives, but do not isolate disk failures — a read error, full sparse file, or external file truncation raises `SIGBUS` and terminates the daemon. Prefer `io_uring` or `epoll_posix` for normal operation.

### Out of Scope and Current Limits

- **No RSS, search plugins, or watch folders**: Use external tools or sidecars that add torrents through `/api/v2/torrents/add` or `varuna-ctl add`.
- **No built-in time-based alt-speed scheduler**: Use `cron` with `varuna-ctl set-dl-limit` / `set-ul-limit` if you need scheduled rate limits.
- **No in-place file or folder renaming**: `renameFile` and `renameFolder` return HTTP 501. Keep Varuna's paths aligned with the torrent metadata and use hard links in a separate directory tree if you need another layout.
- **No network filesystems**: Local filesystems only; NFS, SMB, and similar mounts are out of scope.
- **No rTorrent XML-RPC or SCGI**: Control is through the qBittorrent-compatible WebAPI, `varuna-ctl`, or `varuna-tui`.
- **No built-in TLS on the WebAPI**: The HTTP API is unencrypted. Keep it bound to loopback or place it behind a TLS reverse proxy.
- **No automatic port forwarding (UPnP / NAT-PMP)**: Forward the peer port explicitly on your router or VPN.
- **No BEP 34 (DNS TXT tracker preferences) or Local Service Discovery (LSD)**.
- **No Windows support yet**: Windows builds are deferred until a Windows I/O backend exists.

## Building

### Prerequisites

- **Zig 0.17.1** (exact stable release; pinned in `flake.nix` and `mise.toml`).
- **Git submodules** for bundled C dependencies (`vendor/boringssl` and `vendor/c-ares`):
  ```sh
  git submodule update --init vendor/boringssl vendor/c-ares
  ```
- **SQLite development files** (`libsqlite3-dev` on Debian/Ubuntu), or pass `-Dsqlite=amalgamation` to let Zig fetch and compile the pinned SQLite amalgamation.
- Alternatively, on Linux with Nix, `nix develop` provides Zig 0.17.1, SQLite, c-ares, BoringSSL, liburing, and the test dependencies in one shell.
- Native macOS toolchain setup and the tested kqueue workflows are in [docs/macos-development.md](docs/macos-development.md).

### Building Locally

Build `varuna`, `varuna-ctl`, and `varuna-tools` into `zig-out/bin/`:

```sh
zig build -Doptimize=ReleaseSafe
```

Build the terminal client (`varuna-tui`) into `zig-out/bin/varuna-tui` (built separately so regular daemon builds do not fetch terminal UI dependencies):

```sh
zig build build-tui -Doptimize=ReleaseSafe
```

Useful build flags:
- `-Dsqlite=system|bundled|amalgamation` — SQLite linking strategy (default `system` for local builds, `amalgamation` for `dist`).
- `-Dtls=boringssl|system_boringssl|none` — TLS backend for HTTPS trackers, web seeds, HTTPS proxies, and `varuna-tui`/`varuna-ctl` connections (default `boringssl`; `nix develop` sets `VARUNA_DEBUG_TLS=system_boringssl` for faster debug builds).
- `-Dcares=bundled|system` — c-ares linking strategy for Linux DNS (`system` requires c-ares 1.34+).
- `-Ddns=linux|threadpool` — DNS resolver implementation (default `linux` on Linux, `threadpool` on macOS).
- `-Dcrypto=varuna|stdlib|boringssl` — SHA-1 / crypto implementation (default `varuna`, which uses runtime x86-64 SHA-NI / Arm64 SHA1 hardware detection with software fallback).

### Building Portable Distribution Archives

Requires `zip` (included in `nix develop`):

```sh
zig build dist
```

This builds `ReleaseSafe` baseline-CPU ZIP archives under `zig-out/dist/` containing all four binaries (`varuna`, `varuna-tui`, `varuna-ctl`, `varuna-tools`) for Linux x86-64/Arm64 (statically linked with musl) and Apple silicon macOS (macOS 15+). Pass `-Ddist-target=x86_64-linux-musl` (or another target from [docs/distribution.md](docs/distribution.md)) to build a single target, and `-j1` to reduce peak memory usage.

## Quick Start

### 1. Create a Configuration File

`varuna` does not take a `--config` flag; at startup it checks these locations in order and uses the first file it finds:

1. `./varuna.toml` (current working directory)
2. `/etc/varuna/config.toml`
3. `$XDG_CONFIG_HOME/varuna/config.toml`
4. `~/.config/varuna/config.toml`

If no file is found, built-in defaults apply. If a discovered file is malformed, startup aborts rather than falling back to defaults.

A minimal `~/.config/varuna/config.toml`:

```toml
[daemon]
api_bind = "127.0.0.1"
api_port = 8080
api_username = "admin"
api_password = "change-this-password"
shutdown_timeout = 10

[storage]
data_dir = "/srv/varuna/downloads"
resume_db = "/srv/varuna/state/resume.db"
# Optional staging directory for incomplete downloads:
# temp_path = "/srv/varuna/incomplete"
# temp_path_enabled = true

[network]
port = 6881
encryption = "preferred" # forced, preferred, enabled, or disabled
dht = true
pex = true
# Optional VPN interface binding (see docs/bind-settings.md):
# bind_device = "wg0"

[logging]
level = "info"    # debug, info, warn, or error
format = "logfmt" # logfmt or json
console = true

[performance]
hasher_threads = 4
# piece_cache_size = 0 # 0 uses the 64 MiB default
```

If `storage.data_dir` is omitted, the daemon defaults to `/tmp/varuna-downloads`, so setting it explicitly is recommended. Note that preferences changed later through the WebAPI are saved in `resume.db` and take precedence over matching TOML fields on restart.

### 2. Start the Daemon

```sh
./zig-out/bin/varuna
```

The WebAPI listens on `http://127.0.0.1:8080` by default (default login: `admin` / `adminadmin` if unchanged in config).

### 3. Connect and Manage Torrents

**Terminal client (`varuna-tui`)**:

```sh
# Connects using the address and credentials from your Varuna config:
./zig-out/bin/varuna-tui

# Or connect to a specific daemon over plain HTTP:
VARUNA_PASSWORD="change-this-password" ./zig-out/bin/varuna-tui 127.0.0.1:8080

# Connect to a remote daemon behind a TLS reverse proxy, optionally mounted at a path prefix:
VARUNA_PASSWORD="change-this-password" ./zig-out/bin/varuna-tui https://box.example/varuna

# Trust a private or self-signed reverse proxy CA. Host name/IP and certificate verification stay enabled:
./zig-out/bin/varuna-tui --ca-file /etc/ssl/private/proxy-ca.pem https://box.example/varuna
```

The target may be `host:port` (HTTP, port 8080 when omitted), `http://host[:port][/prefix]` (default port 80), or `https://host[:port][/prefix]` (default port 443, including `[::1]` IPv6 addresses). HTTPS also reads `SSL_CERT_FILE` / `NIX_SSL_CERT_FILE`; an invalid or untrusted certificate is refused before login.

You can also pass `--username NAME`, `--password-file FILE`, `--ca-file FILE`, or `--colour rgb|256|none|auto`. Press `?` inside the interface for the key list (`j`/`k` to move, `space` to pause/resume, `a` to add, `d` to remove, `/` to search, `P` for server preferences, `x` for torrent actions, `Q` for queue and seeding controls, `q` to quit).

**Command-line client (`varuna-ctl`)**:

```sh
# List torrents (use --format human for indented JSON):
./zig-out/bin/varuna-ctl --format human list

# Add a .torrent file or magnet link:
./zig-out/bin/varuna-ctl add /path/to/file.torrent --save-path /srv/varuna/downloads
./zig-out/bin/varuna-ctl add 'magnet:?xt=urn:btih:...'

# Import already-complete files without an upfront full recheck (verified before first upload):
./zig-out/bin/varuna-ctl add /path/to/file.torrent --save-path /srv/varuna/downloads --skip-checking

# Pause, resume, check stats, or stop the daemon cleanly:
./zig-out/bin/varuna-ctl pause <info-hash>
./zig-out/bin/varuna-ctl resume <info-hash>
./zig-out/bin/varuna-ctl --format human stats
./zig-out/bin/varuna-ctl shutdown

# Connect to a remote daemon behind a TLS reverse proxy (with an optional path prefix):
./zig-out/bin/varuna-ctl --url https://box.example/varuna metrics
./zig-out/bin/varuna-ctl --url https://box.example/varuna --ca-file /etc/ssl/private/proxy-ca.pem list

# Or target a plain HTTP address explicitly:
./zig-out/bin/varuna-ctl --url 127.0.0.1:8080 list
```

`--url` accepts `host[:port]` (HTTP, default port 8080), `http://host[:port][/prefix]` (default 80), or `https://host[:port][/prefix]` (default 443, including IPv6 such as `https://[::1]:8443`). Without `--url` it uses the config file's address over HTTP. `--ca-file FILE` trusts a private or self-signed CA; system roots and `SSL_CERT_FILE` / `NIX_SSL_CERT_FILE` are read too, and certificate and host name/IP verification stay enabled.

Run `varuna-ctl --help` for the full command list (including `move`, tracker editing, banlist management, queue priorities, and `api get|post`).

**Standalone torrent tools (`varuna-tools`)**:

```sh
./zig-out/bin/varuna-tools create -a https://tracker.example/announce -p -o release.torrent /path/to/data
./zig-out/bin/varuna-tools inspect release.torrent
./zig-out/bin/varuna-tools verify release.torrent /path/to/parent-dir
# Inspect a qBittorrent BT_backup or rTorrent session directory (read-only):
./zig-out/bin/varuna-tools import --format json /path/to/collection
# Apply only to an explicitly named Varuna resume DB; imported torrents stay stopped:
./zig-out/bin/varuna-tools import --apply --resume-db /path/to/resume.db /path/to/collection
```

Collection import never starts the daemon or opens network sockets. It reads
source metadata, validates payload locations with `stat` only, and never reads
payload bytes. `--apply` is the only write mode and writes only the explicit
`--resume-db` target; incomplete files require `--include-incomplete`, and
`--atomic` makes the whole import one SQLite transaction. Tracker passkeys are
redacted from reports.

**WebUIs**: Point any qBittorrent v2-compatible client (such as qui or Flood) at `http://127.0.0.1:8080` with the configured username and password.

## Deployment Notes

### systemd Service Example

`varuna` natively supports `sd_notify` (`READY=1` / `STOPPING=1`) without linking `libsystemd`, and can also inherit listening sockets via systemd socket activation (`sd_listen_fds`). For socket activation, sockets bound to `api_port` are used for the WebAPI, and an additional socket is used for the peer listener (unless `network.bind_device` or `network.bind_address` is set).

```ini
[Unit]
Description=Varuna BitTorrent Daemon
After=network-online.target
Wants=network-online.target

[Service]
Type=notify
User=varuna
Group=varuna
WorkingDirectory=/var/lib/varuna
ExecStart=/usr/local/bin/varuna
Restart=on-failure
RestartSec=5s

# Set slightly above daemon.shutdown_timeout (default 10s) as a hard fallback.
TimeoutStopSec=15s

# Raise file descriptor limits for large torrent collections and peer counts.
LimitNOFILE=65536

[Install]
WantedBy=multi-user.target
```

Place the daemon configuration at `/etc/varuna/config.toml` (or `/var/lib/varuna/varuna.toml`). If you enable direct systemd journal logging (`journal = "native"` under `[logging]`), set `console = false` to avoid duplicate entries from stderr capture.

### Security

- The WebAPI speaks plain HTTP. Leave `daemon.api_bind` on `127.0.0.1` (the default) and use an SSH tunnel or a TLS-terminating reverse proxy if you need remote access.
- Change `daemon.api_username` and `daemon.api_password` from the defaults (`admin` / `adminadmin`). The daemon logs a warning if the WebAPI is bound remotely with the default password.
- Protect your config file permissions (`chmod 600`) if it contains WebAPI or proxy credentials.

### State Files and Backups

- **Configuration**: `varuna.toml`, `/etc/varuna/config.toml`, `$XDG_CONFIG_HOME/varuna/config.toml`, or `~/.config/varuna/config.toml`.
- **Resume database**: `~/.local/share/varuna/resume.db` by default (or the path set in `storage.resume_db`). This SQLite database stores added torrents and their metainfo, known-complete pieces, lifetime transfer counters, categories, tags, queue positions, tracker overrides, and WebAPI-saved preference overrides. Because SQLite runs in WAL mode, stop `varuna` before copying `resume.db` (or use `sqlite3 ... ".backup ..."`).
- **DHT state**: `~/.local/share/varuna/dht.db`. Stores the DHT node ID and cached routing-table nodes; it is ephemeral and can be deleted independently without affecting torrents.

### Further Configuration Guides

- **VPN interface binding, WebAPI binding, and Linux DNS**: [docs/bind-settings.md](docs/bind-settings.md)
- **Outbound SOCKS5 and HTTP(S) torrent proxies**: [docs/proxy.md](docs/proxy.md)
- **Structured logging, systemd journal, and Loki forwarding**: [docs/logging.md](docs/logging.md)

## Testing and Verification

Varuna relies on several layers of automated checks:

- `zig build test` — unit tests, protocol/parser fuzz tests, backend parity tests, and short deterministic whole-daemon simulation seeds.
- `zig build verify` — aggregated check suite covering tests, multi-daemon transfer scenarios, syscall-policy enforcement (`io_uring` check), cross-platform compilation checks, and optional external checks when available.
- `zig build test-tui` and `zig build test-tui-pty` — in-memory snapshot tests and pseudo-terminal tests for `varuna-tui`.
- `zig build sim-daemon -- --seed N` / `zig build sim-daemon-long` — deterministic whole-daemon simulation on virtual time with simulated networks, DNS, disks, and restarts ([docs/whole-daemon-simulation.md](docs/whole-daemon-simulation.md)).
- `zig build test-api-compat` and `zig build test-qbittorrent` — automated API and transfer comparison against a real `qbittorrent-nox` (requires `nix develop .#performance-tools`).
- `zig build verify-tla`, `zig build verify-z3`, and `zig build test-valgrind` — TLA+/TLC models, Z3 SMT proofs, and Valgrind C FFI memory checks (requires `nix develop .#formal`; see [formal/README.md](formal/README.md)).

## Documentation Index

- [STATUS.md](STATUS.md) — current implementation state, completed work, and open follow-ups
- [DECISIONS.md](DECISIONS.md) — architecture and product decision log
- [STYLE.md](STYLE.md) — design priorities, I/O abstraction, and simulation-first testing model
- [docs/api-compatibility.md](docs/api-compatibility.md) — qBittorrent WebAPI v2 endpoint coverage, known differences, and Varuna extensions
- [docs/bind-settings.md](docs/bind-settings.md) — torrent and WebAPI interface/address binding and Linux DNS policies
- [docs/proxy.md](docs/proxy.md) — SOCKS5 and HTTP(S) proxy setup and UDP relay behavior
- [docs/logging.md](docs/logging.md) — structured logging, systemd journal output, delivery stats, and collector configs
- [docs/distribution.md](docs/distribution.md) — building static Linux and macOS distribution archives
- [docs/whole-daemon-simulation.md](docs/whole-daemon-simulation.md) — running and reproducing deterministic whole-daemon simulations
- [docs/native-api.md](docs/native-api.md) — design notes for future native management workflows
- [docs/future-features.md](docs/future-features.md) — deferred work and explicitly out-of-scope features
- [formal/README.md](formal/README.md) — TLA+ models, Z3 proofs, and Valgrind C FFI checks
- [perf/README.md](perf/README.md) — benchmarks, profiling helpers, and memory/allocation measurements
