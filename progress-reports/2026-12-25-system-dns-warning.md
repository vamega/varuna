# System DNS and torrent bindings

The default resolver uses `getaddrinfo` (`src/net/std_net_compat.zig:394`).
The host may route DNS through a VPN, but Varuna cannot select the interface
for this call. The [binding guide](../docs/bind-settings.md#dns) describes
the c-ares and custom builds for users who need Varuna to bind DNS sockets.

Startup and successful interface changes now share a warning that identifies
the effective binding and gives both build options (`src/main.zig:397`,
`src/io/event_loop.zig:2246`, `src/io/dns.zig:48`). The warning is also available
in the [WebAPI log](2026-12-25-webapi-status-log.md). Startup previously claimed
all traffic was bound. Redirecting both streams to a file also let the next
stdout flush overwrite part of the warning. The daemon now writes stdout in
streaming mode (`src/app.zig:10`).

Loopback tests with all three builds checked startup, saved overrides, live
changes, rejected and repeated requests, port changes, unbinding and combined
logs. Mutation tests caught a missing address-only warning and overwritten
output (`src/io/dns.zig:214`, `src/app.zig:352`).

In an isolated Linux network namespace, two virtual interfaces had routes to
the same test DNS server. Varuna used `bind_device = "vpn0"`. When the kernel
preferred `home0`, the system lookup sent packets only over `home0`. Both
optional resolvers sent them only over `vpn0`. When the kernel preferred
`vpn0`, all three used it. Both optional resolvers also followed live WebAPI
switches from `vpn0` to `home0` and back for fresh names. This checked outbound
routing with virtual links and required no external network or VPN provider.
