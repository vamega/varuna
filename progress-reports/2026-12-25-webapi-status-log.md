# DNS warnings through the WebAPI

The authenticated qBittorrent main log formerly returned an empty array.
It now serves the last 32 selected status entries with stable IDs for the
daemon run, Unix timestamps in seconds, severity filters and an exclusive
`last_known_id` cursor. The event loop copies each message into bounded
storage before an interface change can invalidate the old name. Reading the
log never creates events. Other stderr output stays private.

The default resolver reports the effective binding at startup and after
successful changes. Removing the last binding adds an informational entry.
The [native API proposal](../docs/native-api.md#show-active-warnings-and-explain-dns-routing)
describes how to report current conditions even if a client missed that entry.

An isolated qBittorrent 5.1.4 instance confirmed the field names, zero-based
IDs, seconds, severity filters and exclusive cursor. The Python qBittorrent
client read the log from loopback Varuna daemons built with
all three resolvers. Checks covered rejected and repeated changes, severity
filters, cursor polling, restart, binding by address and removal. More than
32 events exercised eviction. Client-visible warnings appeared only with
the system resolver. Three mutation tests caught a repeated ID, early eviction
and a warning reported at the wrong severity.

The first verification run also found a collision in the live rebind test.
The kernel chose a free UDP port and opening TCP there failed. The test now
reserves the same number for both protocols before releasing TCP for the
daemon (`tests/bind_device_test.zig:60`). The focused binary passed 20 runs.

- Storage and filtering in `src/runtime/status_log.zig:24` and `src/rpc/handlers.zig:227`
- Startup and live reporting in `src/main.zig:397`, `src/io/event_loop.zig:2246` and `src/io/dns.zig:48`
- Request and simulated network tests in `tests/api_endpoints_test.zig:53` and `tests/bound_socket_test.zig:331`
