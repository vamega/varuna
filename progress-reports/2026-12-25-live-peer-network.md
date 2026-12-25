# Live peer port and interface changes

`app/setPreferences` can change the TCP and UDP port used by peers and the
interface used for torrent traffic. The WebAPI keeps its own sockets.
`network.port` and `network.port_min` name the same startup setting. A config
with both names must give them the same value. If systemd supplies the peer
socket, Varuna uses its actual port and rejects live attempts to change that
socket. Change the systemd socket unit to change that port.

The API waits until the current batch of I/O completions ends before applying
the preference request. A different port is staged on both required
transports before the old listeners are retired. A same-port interface change
probes the new interface, retires both listeners, and then binds them again.
On failure it restores the previous settings and listeners. If another
process claims the old port in that gap, Varuna reports the bind failure and
retries it periodically. The UDP listener does not allow a second program
to share its port through `SO_REUSEADDR`.

A port change retires uTP connections. A device change also retires TCP peer,
tracker, web seed and metadata connections using the previous interface.
HTTP connection pools, UDP tracker connection IDs and bound DNS sockets are
renewed. For a port-only change, a torrent leaves its old advertised endpoint
before announcing on the new one. An active private torrent keeps its chosen
tracker. A tracker that has the old public address after an interface change
can retain that entry until it expires.

The default resolver sends DNS lookups through the system. A live interface
change logs that limitation, and the c-ares and custom DNS builds apply the
new binding to future lookups.

The kernel-backed `zig build test-bind-device` covers a competing UDP listener
with address reuse enabled, a port change, and a same-port switch to `lo`.
SimIO covers rollback without listener loss, owned interface names, continued
WebAPI service, tracker port updates and deferred RPC dispatch. A loopback
WebAPI smoke test passed with io_uring and epoll_posix. It verified the
collision response, both new sockets, the unknown-interface error and readback
of the saved settings after restart. Separate outbound tests covered older
sockets, retries and c-ares channel renewal. The syscall audit passed.

Whole-daemon seed 268 changed a port, then found the torrent still registered
at its original endpoint after deletion. The tracker keyed members by IP and
port. Adding the old-port `stopped` announce made the seed pass.

- Listener transition and shutdown in `src/io/event_loop.zig:2166`
- Deferral and session updates in `src/rpc/server.zig:642` and
  `src/daemon/session_manager.zig:604`
- Tracker update and port alias in `src/daemon/torrent_session.zig:2747`
  and `src/config.zig:414`
- Real bind checks in `tests/bind_device_test.zig:68`
