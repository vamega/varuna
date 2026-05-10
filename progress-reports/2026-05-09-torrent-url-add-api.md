# 2026-05-09 Torrent URL Add API

## What changed
- Extended `/api/v2/torrents/add` so the qBittorrent `urls` field accepts newline-separated magnet links and HTTP(S) `.torrent` URLs, not just a single magnet URI.
- Added a session-manager URL adapter that classifies `urls` entries, registers magnets immediately, and queues HTTP(S) torrent downloads through the existing ring-backed `HttpExecutor`.
- Added basic HTTP redirect handling for fetched torrent URLs, including absolute, scheme-relative, root-relative, and same-directory relative `Location` values.
- Updated compatibility docs and OpenAPI descriptions to reflect remote `.torrent` URL support.

## What was learned
- qBittorrent-compatible frontends such as qui and Flood can hand the backend remote torrent URLs through the `urls` form field. They do not have to download the `.torrent` client-side first.
- The existing `HttpExecutor` already has the response body and headers needed for this path; the missing piece was session-manager glue that turns an HTTP response into `addTorrent`.
- A stale daemon binary reproduces qui's observed `400` as `{"error":"no torrent data"}` because it predates remote URL support. Rebuilding and restarting the daemon with the current source makes the same multipart `urls=` request return `200 OK`, fetch the Distrowatch `.torrent`, and register the torrent.
- A direct queueing unit test that constructed and destroyed a tracker HTTP executor without ticking the event loop exposed an existing teardown hazard: the threadpool-DNS `HttpExecutor` leaves an armed DNS poll completion that can fire after executor destruction. That needs a focused lifecycle fix before adding executor-destruction tests around pending HTTP jobs.

## Remaining issues
- qBittorrent's `/api/v2/app/cookies` / `setCookies` surface is still unsupported. Remote torrent URL fetches work for unauthenticated URLs only.
- Follow-up: fix `HttpExecutor.destroy` so the armed DNS poll completion is cancelled/drained before the executor memory is freed, then add a regression test that verifies a queued torrent URL job survives normal teardown.
- Follow-up: add configurable RPC request/response logging so rejected WebAPI requests can be diagnosed from daemon-side logs without relying on frontend error summaries.

## Key references
- `src/rpc/handlers.zig:504` - `/torrents/add` now passes decoded `urls` to `SessionManager.addTorrentUrls`.
- `src/daemon/session_manager.zig:419` - `addTorrentUrls` handles qBittorrent newline-separated `urls`.
- `src/daemon/session_manager.zig:480` - HTTP(S) torrent URLs are queued on the shared `HttpExecutor`.
- `src/daemon/session_manager.zig:547` - fetched `.torrent` response bodies are added through the normal `addTorrent` path.
- `src/daemon/session_manager.zig:644` - redirect `Location` resolution for torrent URL fetches.
- `src/daemon/session_manager.zig:2661` - parser and redirect regression tests.
- `src/rpc/multipart.zig:297` - curl/qui-style multipart field regression test.
- `docs/api-compatibility.md:45` - compatibility status updated.
- `docs/api/varuna/main.yml:804` - OpenAPI add-torrent request body updated.

## Verification
- `nix develop -c zig build test --summary failures` passed after the implementation and docs updates.
- Live validation: `curl -F urls=https://distrowatch.com/dwres/torrents/deepin-desktop-community-25.1.0-amd64.iso.torrent -F savepath=/tmp/varuna-url-test/downloads http://127.0.0.1:18080/api/v2/torrents/add` returned `200 OK` against a freshly rebuilt daemon, and `/api/v2/torrents/info` listed `deepin-desktop-community-25.1.0-amd64.iso`.
