# Where varuna listens and connects

Torrents and the WebAPI have settings of their own. Neither changes the other.

Set the incoming peer port with `network.port`. The older `network.port_min`
alias must agree if both are present. A WebAPI change to `listen_port` or
`current_network_interface` takes effect live and overrides TOML on restart
with a persistent resume database. A forwarded port must also be mapped by
the VPN or container host. Varuna does not change that mapping. With socket
activation, change the peer listener in the systemd socket unit. See the
[rebind and rollback behavior](../progress-reports/2026-12-25-live-peer-network.md).

| | Interfaces | Addresses |
| --- | --- | --- |
| Torrents | `network.bind_device` | `network.bind_address` |
| WebAPI | `daemon.api_device` | `daemon.api_bind` |

For example, torrents over a VPN, and the WebAPI for this machine and the home
network:

```toml
[daemon]
api_device = ["lo", "eth1"]

[network]
bind_device = "wg0"
```

## Torrents

Set `bind_device` to route torrent connections through a VPN. Varuna stops
those connections if it cannot use the selected interface. By default the
operating system still decides where [DNS lookups](#dns) go.

```toml
[network]
bind_device = "wg0"        # the interface
bind_address = "10.8.0.2"  # the local address
```

Each works alone, and both work together.

- `bind_device` decides which way the packets go. On Linux this is the stronger
  one. Kernels before 5.7 allow it only with `CAP_NET_RAW`.
- `bind_address` only decides which source address the packets have. The routing
  table still chooses the interface. With a VPN that is not the default route,
  you also need a routing rule for this address, or `bind_device`.

### What they hold for

| Traffic | `bind_device` | `bind_address` |
| --- | --- | --- |
| Peers over TCP, both ways, and metadata of magnet links | yes | yes |
| Peers over uTP, both ways, and the DHT (one UDP socket) | yes | yes |
| HTTP and HTTPS trackers, web seeds, torrents added by URL | yes | yes |
| UDP trackers | yes | yes |
| Names of trackers, web seeds and DHT nodes, `-Ddns=c_ares` or `-Ddns=custom` | yes | yes |
| The same names, `-Ddns=varlink` | link index for resolved, device binding for fallback | bound c-ares |
| The same names, `-Ddns=threadpool` (the default) | **no** | **no** |
| WebAPI | no | no |

varuna has no local service discovery.

### DNS

The default build uses the system resolver (`getaddrinfo`). For example, a
connection to `tracker.example` can go through `wg0` while the lookup of
`tracker.example` goes to the DNS server on your home network. The system
may already route DNS through your VPN, but Varuna cannot enforce that choice.

With this resolver, Varuna logs a warning at startup if `network.bind_device`
or `network.bind_address` is set, including settings restored from the WebAPI.
It also warns after a successful change to `current_network_interface` if a
torrent binding is still in effect. WebAPI listener settings alone do not
trigger the warning. Authenticated clients can read it through the
[qBittorrent main log](api-compatibility.md#log). Removing the last torrent
binding adds a later informational entry and leaves the original warning in
the history.

Choose a resolver at build time to control DNS routing.

- `zig build -Ddns=varlink -Dcares=system` prefers systemd-resolved on Linux.
  With no binding, resolved chooses the links. With `bind_device` alone,
  Varuna sends that device's current interface index. If Varuna cannot read
  the index, it uses c-ares bound to that device. With `bind_address` set,
  it always uses bound c-ares because resolved cannot select an exact source
  IP. If the [native service](../progress-reports/2026-12-25-resolved-varlink.md)
  is missing, Varuna uses c-ares and retries the service on a lookup after
  five seconds. A negative answer, policy error, or timeout ends the lookup.

- `zig build -Ddns=c_ares -Dcares=system` uses the c-ares library in the Nix
  development shell. Omit `-Dcares=system` to use an initialized `vendor/c-ares`.
  The daemon needs c-ares 1.34 or newer. It checks `/etc/hosts` before DNS.
  About once a second it checks that file and `/etc/resolv.conf` for changes
  through the event loop. Changes to nameservers, `search`, `domain` and
  `ndots` take effect without a restart. This backend skips `HOSTALIASES`
  and NSS modules. See [resolver limits](../progress-reports/2026-12-25-cares-uring.md).
- `zig build -Ddns=custom` uses Varuna's built-in resolver. If no usable DNS
  server is configured, it tries only the local stub at `127.0.0.53`.

The systemd-resolved stub at `127.0.0.53` applies
[split DNS routing](https://www.freedesktop.org/software/systemd/man/latest/systemd-resolved.service.html).
For example, `~corp.example` on the VPN routes `tracker.corp.example` to
that link's DNS servers. Equally specific matches can query several links.
A normal DNS request to the stub cannot specify a link. Binding the client
socket to `wg0` may make the loopback stub unreachable.

For strict VPN routing, configure a DNS server reachable through the VPN
for c-ares, including fallback. Varuna controls its own sockets. The system
resolver controls its upstream traffic. A list of upstream addresses in
`/etc/resolv.conf` alone does not convey split DNS rules.

### Rules

- **The other family is left out.** With an IPv4 address, IPv6 peers, trackers, web
  seeds and DHT nodes are not contacted, and the other way round. The log says
  `BindAddressFamily`. If a name has addresses of both
  families, varuna takes one that it can reach. `0.0.0.0` is any address of this
  machine, but only for IPv4; `::` is the same for IPv6.
- **Something that is no address, or no name of an interface, stops the daemon at
  the start.**
- **An address or an interface that does not exist (yet)** does not. The daemon runs
  and the WebAPI answers, but torrent connections wait. The log says once `cannot use
  network.bind_address 10.8.0.2:0: BindAddressUnavailable`. Peers, trackers and web
  seeds do not count these attempts as failures. The daemon looks again every 10
  seconds, starts its listeners when it can, and logs `works again`. It does the
  same when the VPN goes down later. A torrent that is added by its URL meanwhile
  is fetched when the setting works again, if that is within a day. Until then it
  is not in the list of torrents; the log says that it waits. A restart of the
  daemon forgets it.
- An interface that was removed and made again is a new one for the kernel. varuna
  notices and makes its listeners again.
- With one of these settings, a socket for peers from systemd is not used, because
  varuna cannot bind it.

This follows libtorrent, which skips trackers of the other family, binds every
connection, and opens its listeners again when the address appears.

## WebAPI

| `api_bind` | `api_device` | The WebAPI listens at |
| --- | --- | --- |
| not set | not set | 127.0.0.1 |
| addresses | not set | these addresses, on any interface |
| not set | interfaces | all addresses, IPv4 and IPv6, but only for what comes in over these interfaces |
| addresses | interfaces | these addresses, and only for what comes in over these interfaces |

Both take one string or a list. The port is `api_port` everywhere.

```toml
api_bind = ["127.0.0.1", "::1", "192.168.1.5"]
```

- **`lo` is 127.0.0.1 and `::1`.** Without it in `api_device`, programs on this
  machine do not reach the WebAPI there. `varuna-ctl` and `varuna-tui` need it, as
  they ask 127.0.0.1 if `api_bind` is not set.
- **`eth1` is its addresses, for this machine too.** What a program sends to an
  address of `eth1` on its own machine goes through `lo` (`tcpdump` shows it there),
  but for this setting Linux counts it as coming in over `eth1`.
- **An address does not say which interface.** With `api_bind = "192.168.1.5"`,
  Linux also takes connections to this address that come in over another interface.
  `api_device` stops that.
- `0.0.0.0` is all of IPv4 and `::` all of IPv6. Neither opens the other one.
- **What can never work stops the daemon at the start**, and the log says why: an
  empty list, a text that is no address or no name of an interface, a loopback
  address without `lo` in `api_device`, or an address that starts with `fe80:`
  without `api_device`. So does a port that is in use.
- **An address or interface that does not exist (yet)** does not, and the other
  places work. The log says `the WebAPI does not listen at`. The daemon looks again
  every 10 seconds, and logs `the WebAPI listens at`. The same happens when an
  interface is removed and made again.
- **Sockets from systemd** are used in place of these settings, and the log says so
  if they are set. All sockets on `api_port` are for the WebAPI, or the first one if
  none is. The first of the others is for peers.
- The WebAPI has no encryption. The daemon warns if other machines can connect
  while the password is still the default one.

**Upgrade.** `network.bind_device` used to hold for the WebAPI too. With
`api_bind = "0.0.0.0"` it was then only reachable there, and now it is on all
networks. The daemon warns about this. `api_device = "wg0"` brings the old
behaviour back.

## In the code

`src/io/bound_socket.zig` makes the sockets. `src/rpc/listen_places.zig` chooses
where the WebAPI listens. `zig build test-bind-device` checks the socket options
and runs `tests/bound_socket_test.zig`. Its simulator advances the daemon clock
through outages and can replace an interface between two listener checks.

`zig build test-scenarios -- bind-settings` runs three [groups in separate Linux
networks](../progress-reports/2026-12-25-bind-timing.md). To run one, replace
`bind-settings` with its name.

- `bind-address` removes and restores an address. The UDP tracker must see an
  [announce for a torrent in each batch](../progress-reports/2026-12-25-bind-udp-tracker.md),
  even when the daemon reuses a connection ID.
- `bind-webapi` contacts the WebAPI from another machine over two interfaces,
  removes and recreates one, and checks the address and interface settings.
- `bind-peers` checks source addresses and transports, device loss and recovery,
  and sockets inherited from systemd.
