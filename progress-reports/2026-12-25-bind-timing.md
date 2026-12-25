# Where the network binding test spends its time

After the [UDP tracker fix](2026-12-25-bind-udp-tracker.md), timing the
serial scenario on Linux gave 159.7 s. Times are rounded, excluding the build.

| Phase | Time | Main cost |
| --- | ---: | --- |
| Missing address | 65.7 s | Two 12 s leak checks, then 18.0 and 18.6 s for announcements. Detecting the second outage took 4.4 s. |
| WebAPI | 47.8 s | Adding and removing the LAN twice waited for four 10 s listener probes. The rest covers daemon startup, configuration and reachability. |
| Missing device | 26.8 s | Three leak checks totaling 14 s, interface detection and listener restarts. |
| IPv4, IPv6 and device | 16.0 s | Six daemon runs across TCP and uTP. |
| systemd sockets | 3.3 s | Two inherited socket configurations and handshake checks. |

`zig build test-scenarios -- bind-settings` took 65.8 s with three independent
Linux networks. `bind-address` took 65.8 s, `bind-webapi` 46.5 s and `bind-peers`
44.8 s. Both runs exercised the same 17 daemon configurations, 106 curl
requests, nine contact checks and two systemd socket checks. The leak checks,
timeouts and retry schedule are unchanged. The groups share the `JOBS` limit
with other scenarios in `verify` (`src/automation/swarm_scenarios.zig:28`,
`src/automation/bind_settings.zig:382`).

For quick feedback, `zig build test-bind-device` ran 25 tests in about a
second after compilation. `SimIO` now remembers which sockets lost their
device, including when a replacement appears between probes
(`src/io/sim_io.zig:925`, `src/io/bound_socket.zig:113`). The virtual-time
test in `tests/bound_socket_test.zig:533` caught four mutations that kept
stale TCP, UDP or WebAPI sockets or treated a same-name replacement as the
old device. The model has loopback and one simulated VPN. Keep the Linux
scenarios for actual packet sources, routing, cross-interface access and
inherited descriptors.
