# Late DNS replies during systemd-resolved recovery

The [restart checks](2026-12-25-varlink-recovery.md) left a c-ares lookup
unanswered. The new property gives a simulated UDP server the real A and
AAAA questions. It first proves the old answer works and fills the cache.
Then it changes the nameserver in the simulated `/etc/resolv.conf` and
brings back Varlink on the same VPN before the five-second retry.

Each generated input exercises zero, one and two old replies processed by
c-ares before the file watcher publishes the change. Even when c-ares has
finished, the caller may still be waiting for the resolver's next tick.
Only the new Varlink address may reach that caller, exactly once. The old
cache entry must disappear and late packets must leave the cache empty.

The property caught all three mutations that kept the old query, its
completed result or the warm cache. The existing resolver passed unchanged.
The guarantee starts when Varuna sees the new snapshot. The simulation
cannot detect a change before the file watcher publishes it.

Run `zig build test-properties "-Dtest-filter=DNS reload" --seed=0x51a1e -Dproperty-cases=50000`.
The slow property uses 1,000 inputs at this setting. Repeat the mutations
with `zig build test-mutants -- --seed 0xc0ffee dns-reload-keeps-answer dns-reload-keeps-cache dns-reload-keeps-query`.

See `tests/properties/dns.zig:122`, `tests/mutants.zon:192`,
`src/io/dns_files.zig:160` and `src/io/dns_cares_async.zig:328`.
