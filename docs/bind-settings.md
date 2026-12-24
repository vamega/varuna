# `network.bind_address` and `network.bind_device`

Set these to send all torrent traffic through a VPN. What cannot be sent that way
is not sent at all: varuna never goes back to the default address.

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

## What they hold for

| Traffic | `bind_device` | `bind_address` |
| --- | --- | --- |
| Peers over TCP, both ways, and metadata of magnet links | yes | yes |
| Peers over uTP, both ways, and the DHT (one UDP socket) | yes | yes |
| HTTP and HTTPS trackers, web seeds, torrents added by URL | yes | yes |
| UDP trackers | yes | yes |
| Names of trackers, web seeds and DHT nodes, `-Ddns=c_ares` or `-Ddns=custom` | yes | yes |
| The same names, `-Ddns=threadpool` (the default) | **no** | **no** |
| WebAPI (it has `daemon.api_bind`) | yes | no |

varuna has no local service discovery.

**DNS.** By default the C library looks up the names. It makes its own sockets, or
asks a service such as systemd-resolved, so varuna cannot bind them. Your DNS
server then sees the names of your trackers, but nothing about the torrents, and
the trackers do not see your address. The daemon warns about this when it starts.
Build with `-Ddns=c_ares` to bind these lookups too, or make the VPN the DNS server
of the machine. A server on this machine (`127.0.0.53`) cannot be reached through
`bind_device`.

**WebAPI.** With `bind_device`, clients reach it only over that interface, and not
over `localhost`.

## Rules

- **The other family is left out.** With an IPv4 address, IPv6 peers, trackers, web
  seeds and DHT nodes are not contacted, and the other way round. The log says
  `BindAddressFamily`. If a name has addresses of both
  families, varuna takes one that it can reach. `0.0.0.0` is any address of this
  machine, but only for IPv4; `::` is the same for IPv6.
- **Something that is no address, or no name of an interface, stops the daemon at
  the start.**
- **An address or an interface that does not exist (yet)** does not. The daemon runs
  and the WebAPI answers, but nothing else is sent. The log says once `cannot use
  network.bind_address 10.8.0.2:0: BindAddressUnavailable`. Peers, trackers and web
  seeds do not count these attempts as failures. The daemon looks again every 10
  seconds, starts its listeners when it can, and logs `works again`. It does the
  same when the VPN goes down later. A torrent that is added by its URL meanwhile
  is fetched when the setting works again, if that is within a day. Until then it
  is not in the list of torrents; the log says that it waits. A restart of the
  daemon forgets it. The interface must exist at the start if the WebAPI is to
  listen, because it is bound to it as well.
- An interface that was removed and made again is a new one for the kernel. varuna
  notices and makes its listeners again.
- With one of these settings, a socket for peers from systemd is not used, because
  varuna cannot bind it.

This follows libtorrent, which skips trackers of the other family, binds every
connection, and opens its listeners again when the address appears.

## In the code

`src/io/bound_socket.zig` makes all these sockets; see `open`. A test finds code
that makes one elsewhere (`tests/bound_socket_test.zig`). `zig build test-scenarios
-- bind-settings` runs a daemon in a network of its own, and checks from which
address each kind of server and peer was contacted.
