# macOS swarm scenario addresses

## What changed and why

- Changed endpoint-only multi-daemon scenarios to bind to 127.0.0.1 and rely on the distinct peer ports already assigned by the harness. This covers halves, chain, rate limits, reused-slot, and slow-reader on macOS without changing loopback configuration.
- Kept poison's distinct source-IP requirement. Its preflight now probes each required address on port 0 and skips only when bind returns AddressNotAvailable; other socket and bind errors still fail the check.
- The existing network namespace scenarios continue to print the Linux-only skip marker on macOS.

## What was learned

macOS lo0 on the test machine has 127.0.0.1 only. Before the change, halves failed because peer listeners for 127.0.0.11, .12, and .13 logged BindAddressUnavailable. With portable endpoints, halves, chain, limits, reused-slot, and slow-reader passed. Poison skipped before creating a daemon because 127.0.0.31 was unavailable. The binding namespace scenario printed its existing skip marker.

Commands run:

- `zig build -j1 test-scenarios -- halves` - passed.
- `zig-out/bin/varuna-automation scenarios chain limits reused-slot slow-reader poison` - passed; poison skipped before daemon startup.
- `zig build -j1 test-scenarios -- poison` - passed with the narrowed AddressNotAvailable check.
- `zig-out/bin/varuna-automation scenarios bind-address` - printed `SKIPPED only Linux has network namespaces`.
- `zig fmt --check src/automation/swarm_scenarios.zig` and `git diff --check` - passed.

## Remaining issues

Poison requires distinct local source IPs and is skipped on this Mac unless those loopback aliases are configured. No interface configuration or elevated privileges are needed. The full quick verification set was not run.

Key code: `src/automation/swarm_scenarios.zig:236`, `src/automation/swarm_scenarios.zig:330`, `src/automation/swarm_scenarios.zig:434`.
