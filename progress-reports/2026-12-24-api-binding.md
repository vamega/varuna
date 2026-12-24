# The WebAPI is bound by its own settings

## What changed

- `network.bind_device` and `network.bind_address` hold for torrent traffic only. `daemon.api_bind` takes one address or a list, also IPv6. `daemon.api_device` takes one interface or a list. [docs/bind-settings.md](../docs/bind-settings.md) has the rules.
- `src/rpc/listen_places.zig` turns both settings into places, one for each socket. It refuses what can never work.
- `src/rpc/server.zig` has a listener for each place. The event loop calls `checkListeners` every 10 seconds, next to the check of the peer listeners (`checkSource` in `src/io/event_loop.zig`). It opens the places that are missing, and closes the listener and the clients of an interface that was removed.
- The sockets come from `src/io/bound_socket.zig`, as those for torrents do. Each place has its own `Source`, so trouble with one does not stop torrents.
- `src/daemon/systemd.zig`: all sockets on `api_port` are for the WebAPI, and peers get another one. Before, peers always got the second one, even if that was the one of the WebAPI.
- `varuna-ctl` and `varuna-tui` choose an address of the list that works on this machine (`apiHost` in `src/config.zig`).
- The daemon warns when the WebAPI is on all networks after the upgrade, and when other machines can connect while the password is the default one.

## What was learned

- The WebAPI checks neither the Host header nor the origin, so there was nothing to change for more than one address.
- A TOML field that takes a string or a list needs its own `tomlIntoStruct`. `Daemon` and `Network` share the rest of it (`setFields`).
- One process can play another machine: `unshare(CLONE_NEWNET)` and `setns` hold for one thread, and a socket stays in the network where it was made (`Neighbour` in `src/automation/bind_settings.zig`).

- A connection from a machine to its own address on `eth1` goes through `lo`, but a socket that is bound to `eth1` gets it, and one that is bound to `lo` does not. This holds for IPv4 and IPv6 (measured with Linux 6.18). We had expected the opposite.

## Left

- The settings are read at the start only. A change needs a restart.
- The startup line shows an address as listening also when the address was removed later. Linux keeps such a socket, and it works again when the address is back.
