# DNS when systemd-resolved restarts

The [whole-daemon simulator](../docs/whole-daemon-simulation.md) now serves
ResolveHostname over a virtual Unix stream. During faults, the service can
drop a request, refuse new connections for seven seconds and come back.
The fixed seeds require direct DNS during automatic fallback and new Varlink
requests after recovery in both modes. A port 53 connection in forced
Varlink mode fails before the network can lose the packet.

The generated property keeps a c-ares lookup pending on a simulated VPN.
The next lookup probes Varlink at five seconds. Replacing the VPN earlier
cancels the old lookup and probes immediately with the new link index.
The property caught mutations that extended the wait by one millisecond
or carried it across a source change.

In `zig build test-scenarios -- bind-dns`, the Linux daemon makes real
connections to the addresses returned before and after a restart. The
capture spans both a disconnect and a refused connection. Hosts without
a Varlink socket to mount over exercise service absence in this check.
The virtual tests run independently of the host service.
The restart scenario also exposed a [tracker shutdown leak](2026-12-25-tracker-shutdown.md)
after successful name resolution.

With `dns-forced-varlink-leaks` injected, seed 376 reported `dns-leaked`
and the Linux capture caught a UDP packet to port 53 on the VPN. Even
bound DNS violates the forced policy. Automatic mode permits bound
fallback. These tests cannot observe where a real local proxy forwards
requests. A [follow-up property](2026-12-26-dns-stale-answers.md) delivers
old DNS answers as the service restarts and the nameserver list changes.

Key code is in `src/sim/daemon/world.zig:1259`,
`src/sim/daemon/scenario.zig:1266`, `tests/properties/dns.zig:55` and
`src/automation/bind_settings.zig:798`.
