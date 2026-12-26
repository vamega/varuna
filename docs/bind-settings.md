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
those connections if it cannot use the selected interface. The Linux
default also applies the device selection to [DNS lookups](#dns).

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
| Names of trackers, web seeds and DHT nodes, `dns = "auto"` (Linux default) | link index for resolved, device binding for fallback | bound c-ares |
| The same names, `dns = "c_ares"` | yes | yes |
| The same names, `dns = "varlink"` | link index for resolved | rejected at startup |
| The same names, `-Ddns=threadpool` (default elsewhere) | Linux blocks new system lookups, other systems choose the route | **no** |
| WebAPI | no | no |

varuna has no local service discovery.

### DNS

Set `dns` under `[network]` in the TOML file and restart the daemon.
One Linux binary supports all three choices. Numeric addresses, localhost
and local aliases from `/etc/hosts` work in every mode.

| `dns` | How Varuna handles other names |
| --- | --- |
| `"auto"` | Prefer systemd-resolved over Varlink. If the service is unavailable, try c-ares with the same binding. |
| `"c_ares"` | Skip Varlink and use the servers in `/etc/resolv.conf`. A server can itself be a local stub. |
| `"varlink"` | Require systemd-resolved for each lookup. Service loss fails the lookup. Varuna never retries it through c-ares. |

Varlink accepts a link index but cannot enforce a source IP. Combining
`"varlink"` with `bind_address` is a configuration error.

| Torrent setting | How the Linux default resolves a name |
| --- | --- |
| No binding | systemd-resolved uses its normal split DNS rules. |
| `bind_device` only | Varuna passes the current link index over Varlink. A down link stops the native lookup. |
| `bind_address`, with or without a device | c-ares uses sockets bound to the source IP and any selected device. |

In auto mode, if the [native service](../progress-reports/2026-12-25-resolved-varlink.md)
is unavailable or the link index cannot be read, Varuna tries c-ares with
the same binding. A failed socket bind stops the request. The next eligible
lookup after five seconds retries Varlink. A negative answer, policy error,
malformed response or timeout ends the lookup. A local stub alone cannot
answer if its service has stopped.

The Linux resolver watches `/etc/hosts` and `/etc/resolv.conf` through the
event loop. Changes to nameservers, `search`, `domain` and `ndots` take
effect without a restart. c-ares uses loopback if no usable server exists.
It skips NSS modules and `HOSTALIASES`. See [resolver limits](../progress-reports/2026-12-25-cares-uring.md).

- `-Ddns=linux` is the Linux default. It bundles c-ares. Use `-Dcares=system`
  for an installed c-ares 1.34 or newer. The older flags `-Ddns=varlink`
  and `-Ddns=c_ares` set the default policy to `"auto"` and `"c_ares"`
  respectively. An explicit TOML setting takes precedence.
- `-Ddns=threadpool` provides the OS resolver and NSS through `getaddrinfo`.
  Only `"auto"` is available in this build.
  On Linux with `bind_device`, only numeric addresses and cache hits work.
  Even a hosts-file alias could cause a system query, so Varuna refuses
  new system lookups. An address alone cannot constrain system DNS routing.
  This build reports bindings at startup and after live interface changes
  in the [WebAPI log](api-compatibility.md#log).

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

With Tailscale, `bind_device = "tailscale0"` selects the interface. Routing
public peers through Tailscale also requires an [exit node](https://tailscale.com/docs/features/exit-nodes/use).
The [Tailscale DNS proxy](https://tailscale.com/docs/reference/quad100)
can forward queries independently. Check its policy too. For a host-wide
guarantee, enforce the permitted routes for forwarding services as well.
See the [interface loss test](../progress-reports/2026-12-25-linux-dns-default.md).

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
