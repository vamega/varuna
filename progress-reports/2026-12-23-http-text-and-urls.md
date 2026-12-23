# HTTP text module, checked URLs, varuna-ctl repair

## What changed and why
- A CR LF in a tracker, web seed, download or redirect URL could add a header to our request. `appendRequest` now rejects control bytes and spaces before it writes anything (`src/io/http_parse.zig:42`).
- `src/net/http_text.zig:10` holds percent-encoding, decoding, header iteration, content length and the form writer. The copies in tracker, web seed, magnet, session and ctl code are gone.
- `src/net/url.zig:23` is the one URL parser. The HTTP executor takes a URL and sets the Host header itself, with the port when it is not the default. Method, cookie and header setters return `error.TooLong` instead of cutting the value.
- A tracker with an invalid URL shows status 4 and "Invalid tracker URL" on its entry.
- `varuna-ctl` builds each request from a table (`src/ctl/cli.zig:133`), escapes values, reports refused requests on stderr and exits with 1. `ban --reason` is gone, because the API has no such field. `--format` defaults to `json`, which is what was always printed.
- The five real IO backends reject `file_pool_workers = 0`.
- `createListenSocket` in `src/main.zig` was never called, so it is deleted.

## What was learned
- The double close reported in `createListenSocket` could not happen, because nothing called the function. The event loop opens the peer listener (`src/io/event_loop.zig:1874`).
- Trackers without a scheme worked before, as HTTP. They still do.

## Checks
- `zig build test-ctl-e2e` runs `varuna-ctl` against a real daemon: `&`, `+` and `%` in values, a ban list with `AT&T`, and exit codes.
- Each new check was removed once to see its test fail.

## Follow-up
- `src/rpc/` still has its own decoder, header search and content length parser. They should use `http_text`.
- The executor still uses the `ParsedUrl` adapter and treats a bad Content-Length as missing. Both go with the request type and response decoder (R5).
- `startTcpListener` leaves `listen_fd` set if its first accept fails, although `errdefer` closes the socket. By reading only.
- The peer listener uses one port. `port_max` has no effect there.
