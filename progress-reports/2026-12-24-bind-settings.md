# Both bind settings hold for every socket

People set `network.bind_address` or `network.bind_device` to a VPN and trust that
nothing goes out another way. That was not so. [docs/bind-settings.md](../docs/bind-settings.md)
says what holds now.

## Before

| Socket | `bind_device` | `bind_address` |
| --- | --- | --- |
| Peers over TCP, metadata, TCP listener | respected | respected |
| uTP and DHT | respected, but a failure was only a warning | ignored |
| HTTP trackers, web seeds, torrents by URL, UDP trackers | ignored | ignored |
| c-ares | set after the connect, errors ignored | ignored |
| Custom DNS | respected, errors ignored | ignored |

## What changed

- One function makes the sockets and binds them: `open` in
  `src/io/bound_socket.zig:181`. What cannot be bound fails. Without a setting it
  costs no extra operation. A test reads the source for sockets made elsewhere.
- `EventLoop.checkSource` (`src/io/event_loop.zig:2086`) looks every 10 seconds
  whether the address and the interface exist, and starts missing listeners again.
  In between, peers, web seeds, magnet links and the DHT wait, so that they are not
  punished for a failure of ours. A listener that failed for another reason, such as
  a port in use, is also tried again. Before, uTP and the DHT stayed off.
- With an address, the UDP socket has its family. Before, it was always one for IPv6
  that also served IPv4. `udp_ipv6_unreachable` keeps its meaning only without an
  address of the user.

## Found on the way

- The c-ares backend bound its socket in a callback that c-ares calls after the
  connect. Now it uses the one before (`src/io/dns_cares.zig:109`).
- A listening socket for peers from systemd was taken, but nobody accepted on it.
- Turning uTP off at runtime left its peers in their slots, where the next uTP
  connections could be taken for them (`stopUtpListener`).

## Learned

- The routing table does not follow the source address. `bind_address` alone does not
  choose the interface.
- After an interface is removed, its sockets are dead for good, also when the name
  comes back. `getsockopt(SO_BINDTODEVICE)` says `ENODEV` then.
- Any user can make a network and a hosts file of his own (`unshare --user --net
  --mount`), so a test can play the well-known DHT nodes on their real port.

## Left

- The default DNS backend cannot be bound.
- `bind_device` also holds for the WebAPI, which makes it unreachable over `localhost`.
- A torrent that is added by its URL while the VPN is down is not tried again.
