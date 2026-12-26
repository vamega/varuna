# Torrent proxies

Set `network.proxy` in `varuna.toml` and restart Varuna.

```toml
[network]
proxy = "socks5h://192.0.2.10:1080"
# proxy_username = "user"
# proxy_password = "password"
```

Use a literal IPv4 address or a bracketed IPv6 address and an explicit port.
The proxy must be reachable from the configured `bind_device` or
`bind_address`. Binding applies to Varuna's side of the connection. The
proxy chooses its own routes and resolver.

| Scheme | Outbound TCP | Outbound UDP |
| --- | --- | --- |
| `socks5h://` or `socks5://` | SOCKS5 CONNECT | SOCKS5 UDP ASSOCIATE |
| `http://` | HTTP/1.1 CONNECT | Disabled |
| `https://` | HTTP/1.1 CONNECT over TLS | Disabled |

The proxy covers TCP peers, magnet metadata fetched from peers, HTTP and
HTTPS trackers and web seeds, and torrents added by URL. Both HTTP proxy
schemes require a server that accepts CONNECT to the destination ports in use.
SOCKS5 credentials use username/password authentication. HTTP proxies use Basic
authentication. Protect the configuration file if it contains credentials.
Both `socks5://` and `http://` send proxy credentials in cleartext on the
proxy hop.

For an HTTPS proxy, Varuna verifies the certificate against the proxy's
literal IP by default. If the certificate identifies a DNS name, set
`network.proxy_tls_name = "proxy.example"` for certificate verification and
SNI. The proxy connection still uses the configured IP. Varuna loads CA bundles
at startup, including a bundle selected by `SSL_CERT_FILE` or
`NIX_SSL_CERT_FILE`.

Direct incoming TCP peer connections are disabled with a proxy. Varuna keeps
its WebAPI listener under the separate `daemon.api_bind` and
`daemon.api_device` settings.

## DNS

Varuna passes each destination hostname to the proxy using the SOCKS5 domain
address type or the HTTP CONNECT authority. In Varuna, `socks5://` and
`socks5h://` both use proxy-side resolution. Proxy mode uses neither the
system resolver nor the Varlink and c-ares resolver policies for torrent
destination names. An IP-literal proxy endpoint removes the need for a local
lookup to reach the proxy itself.

A local DNS override such as `/etc/hosts` does not carry over to the proxy.
The proxy uses its own name resolution, including for private tracker domains.
Varuna's redirect policy rejects redirects to destinations whose address it
cannot verify as public. A proxy-resolved name has no locally verified
address, so a request to such a host can fail after a redirect.

## SOCKS5 UDP

UDP trackers, uTP peers and DHT use the relay returned by UDP ASSOCIATE. DHT
bootstrap names and UDP tracker names go in the relay headers for proxy-side
resolution. The proxy must return a numeric relay address and a usable port.
An unspecified relay IP means the address of the proxy's TCP endpoint.
The control TCP connection stays open for the life of the association.

If the proxy rejects UDP ASSOCIATE, loses the control connection or has an
unreachable relay, Varuna sends no direct UDP. It retries the shared uTP/DHT
association. A later UDP tracker attempt opens its own association. When TCP
peers are enabled, Varuna can still use TCP through the proxy. A TCP-only
SOCKS5 server can carry HTTP(S) trackers and TCP peers, but a torrent that
depends on a UDP tracker needs a UDP-capable proxy. HTTP(S) proxies have the
same TCP-only limitation.

With SOCKS5, Varuna uses an ephemeral local UDP socket for uTP and DHT and
accepts packets from the configured association's relay. Reachability for
unsolicited inbound uTP depends on the proxy's relay and forwarding policy.
A SOCKS5 proxy does not normally provide a public inbound TCP peer port.

## References

- [SOCKS5 addressing and UDP relay](https://www.rfc-editor.org/rfc/rfc1928)
- [SOCKS5 username/password authentication](https://www.rfc-editor.org/rfc/rfc1929)
- [HTTP CONNECT](https://www.rfc-editor.org/rfc/rfc9110.html#name-connect)
- [libtorrent proxy settings](https://www.libtorrent.org/reference-Settings.html#proxy-hostnames)
- [qBittorrent's libtorrent proxy setup](https://github.com/qbittorrent/qBittorrent/blob/master/src/base/bittorrent/sessionimpl.cpp)
