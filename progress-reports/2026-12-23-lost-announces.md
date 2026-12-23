# Lost announces and chunked tracker replies

## What changed and why
- A torrent that was added after the first one often found no peers. opentracker closes the connection after every reply and does not announce it. The executor kept the dead connection and sent the next announce on it. The result was status 0 without an error, and the next try came half an hour later.
- `retryOnFreshConnection` (`src/io/http_executor.zig`) sends such a request once more on a new connection if no part of the reply has arrived. Only GET is repeated after something was sent. Announces, scrapes, web seed ranges and `.torrent` downloads are all GET. `varuna-ctl` and `varuna-tui` send POST, but use a new executor, so a new connection, for each request.
- The old retry after a failed send skipped the address lookup. It connected to the address that the slot had used before, which could be another server.
- `src/io/http_chunked.zig` decodes chunked bodies. Size lines, extensions and trailers have a limit of 8 KiB, and the body has the same limit as before. Data after the end is dropped, and that connection is not used again.
- `web_seed_handler.zig` no longer needs its own case for dead connections.

## What was learned
- `reannounce` did not help because each request used up one dead connection, and the scrape had left another one. The second reannounce worked. The `announcing` flag was not stuck.
- The terminal test had hidden the problem: it waited for the text "no peers".
- `zig build test-tui-pty` now checks that every torrent is downloaded. It fails without the retry.

## Remaining
- Removing a torrent while a tracker request is in flight hangs the daemon. This is older than this work. See Known Issues in `STATUS.md`.
- A file that is skipped and wanted again before the torrent is complete stays broken. See Known Issues in `STATUS.md`.
- A pooled connection that is dead without a reset or an end still costs the full 30 seconds, and the request is not repeated.
- A reply that ends before its Content-Length still counts as a success.
- The retry over TLS has no test.
