# Linux DNS default and interface loss

Linux builds now prefer systemd-resolved over Varlink, with c-ares on
Varuna's IO backend as fallback. Other targets keep the system resolver.
See [binding settings](../docs/bind-settings.md#dns) and the original
[Varlink integration](2026-12-25-resolved-varlink.md).

- A down interface can still have an index. Check its operational state
  through the ring before a native request. Keep the index on the request
  and the device binding on every fallback socket. Cancel pending lookups
  when the source fails. Reject embedded NULs before socket setup.
- The old Linux threadpool build sent DNS over the competing route in the
  test below. It now refuses new system lookups with a device binding.
  Keep it for unbound NSS and non-Linux targets. The Zig resolver supports
  deterministic simulation. Its cache and configuration parser also serve
  the default backend.

`zig build test-scenarios -- bind-dns` creates two virtual links in a
private network. The kernel prefers `home0`. On a host with a resolved
socket a private listener checks the requested `vpn0` index and drops
the connection. Packet capture saw fallback DNS and IPv4 and IPv6 TCP
and UDP tracker traffic on `vpn0` before and after its replacement, and
none on `home0` during the run. The c-ares, custom and guarded threadpool
builds also passed. The tests caught all four mutations covering a lookup
on a down link, retry after link loss, an embedded NUL and unbound system
resolution.

This measures daemon traffic. An external resolver or VPN proxy controls
forwarding after it accepts a request. An active tunnel device also cannot
prove that the VPN has a working route to the public internet.

Key code is in `build.zig:20`, `src/io/dns_varlink.zig:156`,
`src/io/dns_cares_async.zig:503`, `src/io/dns_threadpool.zig:95`,
`src/io/bound_socket.zig:43` and `src/automation/bind_settings.zig:709`.
