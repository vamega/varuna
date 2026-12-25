# systemd-resolved over Varlink

`zig build -Ddns=varlink` enables native lookups with c-ares fallback for
HTTP, UDP trackers and DHT bootstrap. In the Nix shell add `-Dcares=system`
to use the installed library. The default remains `-Ddns=threadpool`.

## Routing and fallback

- Local hosts entries, numeric addresses and localhost still resolve locally.
  Varuna passes the original hostname to `io.systemd.Resolve.ResolveHostname`
  over a Unix socket. Resolved applies its own search and routing rules.
  One connection per request lets cancellation close just that request.
  The shared IO backend handles socket operations and interface index reads.
- A selected device supplies `ifindex` from `/sys/class/net/<device>/ifindex`.
  If the index is unavailable, Varuna uses bound c-ares. A specific source
  address always uses c-ares because resolved cannot enforce that address.
  See [split DNS and binding](../docs/bind-settings.md#dns).
- Missing service, missing method and disconnect before any response allow
  c-ares to finish the same job within its five-second deadline. Each executor
  retries the local service on the next eligible lookup after five seconds,
  even for cached fallback answers. Varuna leaves native caching to resolved.
- NXDOMAIN, refusals, failed validation, partial or malformed responses and
  timeouts do not trigger a second lookup. Replies are bounded at 16 KiB.
  The fallback depends on the servers in `/etc/resolv.conf` being reachable.
  A stub served by a stopped systemd-resolved cannot answer those queries.

## Verification

A daemon connected to a loopback tracker by resolving `_localdnsstub` through
the machine's actual systemd-resolved socket. In an isolated network, a
scripted Varlink server verified the selected link, single-label names, HTTP
and UDP lookups, and service loss and recovery. A silent query left the
WebAPI responsive. The test used loopback for link selection. VPN upstream
routing depends on the host configuration.

`zig build test-dns-cares -Ddns=varlink -Dcares=system` runs these local
fixtures without requiring a running system service. Property tests cover
framing, escaping, address bytes and link selection. Three mutations were
caught, including fallback on a negative answer.

See channel setup in `src/main.zig:452`, backend selection and recovery in
`src/io/dns_cares_async.zig:342`, parsing and transport in
`src/io/dns_varlink.zig:45` and `src/io/dns_varlink.zig:80`, and recovery,
privacy and cancellation tests in `src/io/dns_cares_async_test.zig:522`.
