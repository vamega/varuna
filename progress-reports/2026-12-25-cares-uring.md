# c-ares DNS on the daemon event loop

`zig build -Ddns=c_ares` selects the new adapter for HTTP, UDP trackers and
DHT bootstrap. Add `-Dcares=system` for the Nix shell's c-ares (1.34 or newer).
The default build still uses the system resolver.

## How it works

- Varuna binds and drives UDP and TCP sockets. c-ares owns the DNS wire
  format, CNAMEs, server selection, retries and TCP fallback. Its socket
  callbacks see virtual descriptors. They consume completed operations and
  stage new ones. An unanswered query leaves the loop free for other work.
- Each executor initializes its channel before the loop starts. The built-in
  c-ares file lookup can block, so both channels use DNS-only mode. A shared
  loader checks the paths of `/etc/hosts` and `/etc/resolv.conf` once a second
  through the IO backend, following symlinks. It checks metadata again after
  each read. Early queries wait for the first snapshot. A read failure keeps
  the last good version. A missing file clears its entries.
- Hosts aliases take precedence over DNS. Varuna applies `search`, `domain`
  and `options ndots` before passing absolute names to c-ares. A change
  clears both caches and retries outstanding queries with the original
  five-second deadline. Cancellation suppresses delivery immediately.
  Shutdown waits for pending completions before freeing their storage.

## Limits

The loader accepts up to 4 MiB of hosts data, 65,536 aliases, 32 KiB per
line, and 64 KiB of resolver configuration with eight nameservers and 32
search suffixes. A first read that fails these checks holds external queries
until a valid snapshot or timeout. There is no NSS, `HOSTALIASES`, or scoped
IPv6 nameserver support. The adapter uses a local server at `127.0.0.1`
when no nameserver is available. The separate custom resolver now falls back
only to `127.0.0.53`. Explicit public servers still work.

In a separate loopback trial, c-ares resolved a CNAME and its target address
in one response. A CNAME alone without an address left the name unresolved.
This limitation does not affect aliases in `/etc/hosts`.

A loopback stub may be unreachable from a socket bound to a VPN device.
For native systemd-resolved lookups, a local test resolved `localhost` through
both D-Bus and Varlink. The ring waited for sd-bus readiness, but sd-bus
still made direct socket calls. Varlink used the ring for all client socket
operations. Neither probe is in the daemon.

## Checks

Tests with system and bundled c-ares cover cancellation, source changes,
TCP fallback, replaced symlinks, deleted hosts and pending queries. In an
isolated daemon trial, changing both files redirected a pending lookup in
703 ms while a WebAPI request completed in 0.58 ms. HTTP and UDP hosts
aliases needed no DNS packets. With missing configuration neither resolver
sent queries to the former public fallback. The syscall audit passed and
the tests caught all four new DNS mutants.

The new socket schedule exposed an assumption in the simulated HTTP tracker.
It could answer the tail of a split request that should have gone unanswered.
It now waits for complete headers in `tests/sim_executors_test.zig:307`.
The test at `tests/sim_executors_test.zig:1122` forces short stream transfers
and caught all three tracker mutations. The real c-ares daemon also passed
the network binding and recovery scenario.

See startup in `src/main.zig:452`, file checks in `src/io/dns_files.zig:152`,
reload and socket handling in `src/io/dns_cares_async.zig:298` and
`src/io/dns_cares_async.zig:574`, the pending query test in
`src/io/dns_cares_async_test.zig:284`, and fallback selection in
`src/io/dns_custom/resolv_conf.zig:30`.
