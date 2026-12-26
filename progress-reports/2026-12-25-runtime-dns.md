# One Linux resolver and DNS in simulation

Both daemon executors read the same [startup policy](../docs/bind-settings.md#dns).
`auto` keeps the existing Linux behavior. Forced `varlink` fails the lookup
if the service disappears. Forced `c_ares` skips Varlink, even if it is
listening. All three use the shared file snapshot. Restart to change modes.
The threadpool build remains available for NSS and other platforms.

The separate Zig DNS codec, query state machine and scripted IO harness
were removed. The cache and nameserver parser remain. SimIO and the
whole-daemon simulator now run the c-ares adapter. One in four whole-daemon
seeds uses named trackers. Under load, seed 100 gave different traces
despite matching outcomes. c-ares adapts its timers to observed latency.
Its simulator-only build now reads the virtual clock and a separate seeded
random stream. Replay compares every packet byte, including transaction
IDs and EDNS cookies. SimIO unit tests share the normal library and drive
the outer deadline. Real loopback tests cover retries and TCP fallback.

## What the tests showed

- A generated Varlink disconnect exposed a temporary slice in the new
  loopback default. The address now has static storage. Keep generating
  reply cuts and callback orderings around the fallback decision.
- Tests caught all 16 seeded DNS mutations, including dropped interface
  binding, failed timer submission and an incorrect deadline. The generated
  property itself caught both fallback after a partial reply and fallback
  in forced Varlink mode.
- The hostile executor tests passed 500 seeds. DNS changed the timing of
  an unrelated wrong-hash event. Adding seeds 78 and 100 restored coverage.
  All 24 fixed whole-daemon seeds passed twice with every event required.
  Another 240 seeds (161 through 400) replayed identically, covering
  2,065 DNS questions in 37 hours of virtual time.
- In `zig build test-scenarios -- bind-dns`, the same binary ran all three
  modes in a private network. Packet capture saw no traffic on the competing
  link and no DNS packets when forced Varlink lost its service. This tests
  Varuna's sockets. A local resolver still controls its own forwarding.

Key code is in `src/config.zig:294`, `src/main.zig:452`,
`src/io/dns_cares_async.zig:355`, `src/sim/daemon/main.zig:17`,
`src/sim/daemon/scenario.zig:291`, `src/sim/daemon/scenario.zig:1245`,
`tests/sim_executors_test.zig:1079`, `tests/properties/dns.zig:13` and
`src/automation/bind_settings.zig:709`.
