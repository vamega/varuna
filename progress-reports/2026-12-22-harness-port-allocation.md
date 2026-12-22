# Harness Port Allocation

## What Changed

- `varuna-automation` no longer has default ports for the processes it starts. `PortAllocator` picks ports that are free for TCP and UDP. It avoids the kernel's ephemeral range and starts at a random offset.
- Port variables and flags (`PORT_BASE`, `API_PORT`, `--port-base`, ...) still pin ports. In `daemon-seed`, the seeder's API port is now `SEED_API_PORT` instead of `SEED_PORT + 1`.
- `waitForService` replaced `waitForTcp`. It fails at once and prints the log tail when the child exits. The old wait ran to its timeout, or talked to an unrelated program on the same port.
- Harness daemons run with their own `HOME`. They used to open the developer's `~/.local/share/varuna/dht.db`.
- A pinned port that is already taken is now an error. Before, the harness could log in to the program holding it.
- Work directories get random names and are never shared. Two concurrent runs once got the same timestamp name and overwrote each other.
- `--strace-dir` no longer hangs at shutdown. strace ignores SIGTERM while it is the parent, so it now runs with `-D`.
- `validate-strace` rejects raw traces. It only understands `strace -c` tables and passed everything else.

## What Was Learned

- Two failures led here. `test-daemon-seed` used port 8080, which another program held. `test-large-transfer` used ports from 40000 up, inside the ephemeral range.
- The unit tests did not need changes. Those that open sockets bind port 0; the literal ports elsewhere are only data or go through SimIO.

## Remaining Issues

- Another process can still take a port between the probe and the bind. The run then fails with the daemon's own error.
- `docker-conformance` uses the ports published by its compose file.
- `zig build trace-syscalls`, `perf-stat`, and `perf-record` run the daemon with the user's own configuration, including its ports.
- Public-torrent runs now start with an empty DHT table and a random peer port. Set `PEER_PORT` to use a forwarded port.
- Work directories under `/tmp/varuna-*` are not removed.

## Key References

- `src/automation/PortAllocator.zig`
- `src/automation/shell.zig` - `waitForService`, `spawnLogged`, `envPortOrFree`
- `src/automation/main.zig` - `SwarmPortChoices`, `startTracker`, `startDaemon`
