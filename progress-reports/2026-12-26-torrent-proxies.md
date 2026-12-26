# Torrent proxies

- Added startup SOCKS5, HTTP CONNECT and HTTPS CONNECT proxies for outbound
  torrent traffic. The numeric proxy endpoint can be bound to a device or
  address. HTTPS proxies verify their identity against CA bundles loaded at
  startup. See [configuration and routing](../docs/proxy.md).
- SOCKS5 carries tracker and DHT bootstrap names in UDP relay headers and
  HTTP destination names in CONNECT requests. libtorrent uses these address
  forms and keeps the TCP control socket alive for UDP ASSOCIATE. Varuna uses
  one association for DHT and uTP and a separate one per UDP tracker request.
  The relay is mandatory while a proxy is configured. Named DHT bootstrap
  pings use random transaction IDs because Varuna cannot know the numeric
  address to match before the proxy resolves it.
- Numeric relay replies and unfragmented datagrams cover the supported UDP
  path. Proxied HTTP redirects that require verification of a public address
  are limited to IP literals. HTTP and HTTPS proxies require CONNECT and
  disable torrent UDP.

Verification

- Live io_uring trials exercised SOCKS5, HTTP CONNECT, nested TLS through
  HTTPS CONNECT, a proxied peer download, and rejection of a wrong proxy
  certificate name. A SOCKS5 relay trial carried a UDP tracker exchange,
  named DHT bootstrap pings and a uTP SYN, with no direct tracker datagrams.
- `zig build verify` passed all 38 checks, including the syscall check and
  comparison with qBittorrent. The four proxy mutants were caught by the
  integration, property or unit tests.
- The ten-minute whole-daemon simulation passed 334 seeds on the feature
  branch before its final integration with main.

Code references

- `src/io/proxy.zig:1` handles proxy framing and negotiation.
- `src/io/proxy_association.zig:1` owns each SOCKS5 UDP control connection.
- `src/io/proxy_tls.zig:1` drives HTTPS proxy TLS through the asynchronous IO backend.
- `src/io/dht_handler.zig:40` sends named bootstrap pings through the relay.
- `src/tracker/udp_executor.zig:702` starts an association before sending tracker traffic.
- `tests/sim_executors_test.zig:1361` checks proxy-side DNS, UDP relay and control loss, and HTTP proxy credentials.
