# Canonical Varuna version identity (0.1.0)

## What changed and why

Varuna's version was implicit: `build.zig.zon` said `0.0.0`, peer IDs used
`-VR0001-`, HTTP requests sent `varuna/0.1`, and BEP 10 extension handshakes
advertised only `varuna`. There was also no `--version` flag on any program.

- `build.zig.zon` now carries the canonical version `0.1.0`. `build.zig` reads
  it with `@import("build.zig.zon").version` and passes it through
  `build_options` for both the normal and whole-daemon-simulator modules, so
  the root `varuna` module, daemon, ctl, tools and nested TUI build all agree.
- New `src/version.zig` (exported as `varuna.version`) validates the
  `major.minor.patch` string at compile time and derives `string`, `major`,
  `minor`, `patch`, `user_agent`, `bep10_client` and `peer_id_prefix`.
- `peer_id.zig` uses the derived `-VR0100-` Azureus-style prefix. Version
  components use one BEP 20 / Azureus base-36 digit (`0`-`9`, `A`-`Z` for
  10-35), so `0.10.2` encodes as `-VR0A20-`; a component over 35 fails at
  compile time. `src/net/peer_id.zig` decodes the same prefix as
  `Varuna 0.1.0`.
- HTTP request defaults and the executor send `User-Agent: Varuna/0.1.0` for
  tracker announces, web seeds and `varuna-ctl`/`varuna-tui` API calls.
- BEP 10 extension handshakes advertise `v: Varuna 0.1.0`.
- `varuna`, `varuna-ctl`, `varuna-tui` and `varuna-tools` accept `--version`
  and `-V`, print `<program> 0.1.0` and exit 0. `varuna-ctl --version` needs
  no daemon; `varuna-tui --version` needs no terminal. `varuna-ctl version`
  remains the daemon WebAPI version query.
- qBittorrent-compatible `/api/v2/app/version` (`v5.3.2`) and
  `/api/v2/app/webapiVersion` (`2.16.2`) are intentionally unchanged.

## What was learned

`@import("build.zig.zon")` works in Zig 0.17.1 build scripts and gives the
parsed manifest; keeping the value in the shared `build_options` avoids
duplicating strings across binaries and the separately built simulator module.
The existing Azureus parser trimmed trailing zeroes (`-VR0100-` showed
`Varuna 0.1`), so Varuna needs explicit base-36 decoding to report all three
version components (`Varuna 0.1.0`).

## Remaining issues or follow-up

No tags were created; `0.1.0` stays the early-stage version for now. A future
release process only needs to update `build.zig.zon` and every identity and
CLI version follows at compile time.

## Key code references

- `build.zig.zon:12` — canonical `.version = "0.1.0"`
- `build.zig:11`, `build.zig:105`, `build.zig:1523` — manifest read and options
- `src/version.zig:11-87` — compile-time parse and derived identities
- `src/root.zig:18` — `varuna.version` export
- `src/torrent/peer_id.zig:5` — `prefix = app_version.peer_id_prefix`
- `src/net/peer_id.zig:16-63` — Varuna base-36 identification
- `src/io/http_parse.zig:28`, `src/io/http_executor.zig:1197` — User-Agent
- `src/net/extensions.zig:33` — BEP 10 `v` client string
- `src/main.zig:43-57`, `src/ctl/main.zig:41-51`, `src/tui/main.zig:273-276`,
  `src/app.zig:70-73` — `--version`/`-V`
- `src/automation/main.zig:1854-1862`, `src/automation/main.zig:1916-1925`,
  `src/tui/harness/real_test.zig:68-77` — CLI version integration coverage
- `tests/mutants.zon` — version prefix, User-Agent and BEP 10 mutants
