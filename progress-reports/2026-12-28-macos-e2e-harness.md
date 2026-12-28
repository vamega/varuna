# Native macOS e2e harness

## What changed and why

- Centralized the host default, alternate, and matrix IO backend lists in `src/automation/harness.zig:19` so live checks select kqueue on macOS and keep the existing io_uring/epoll choices on Linux.
- Updated `src/automation/main.zig:477` and `src/automation/main.zig:1243` so the native backend swarm matrix runs kqueue_posix plus kqueue_mmap, and alternate builds start from the host default. Direct daemon-seed, web-seed, selective-download, and large-transfer commands now build the host default too.
- Updated `src/automation/restart.zig:117` to run TERM and KILL for both Mac backends. Linux retains one signal case per alternate backend.

## What was learned

The Mac has no opentracker, but the checked-in tiny tracker exercised the localhost torrent flows. The native backend matrix and the default swarm, daemon-seed, web-seed, restart, and selective-download scenarios all passed with payload comparisons. Restart covered kqueue_posix TERM/KILL and kqueue_mmap TERM/KILL; preferences and torrent state survived the restarts.

Commands run:

- `zig build -j2 test-swarm-backends` - passed for kqueue_posix and kqueue_mmap.
- `zig build -j2 test-swarm` - passed.
- `zig build -j2 test-daemon-seed` - passed.
- `zig build -j1 test-web-seed-e2e` - passed all nine cases.
- `zig build -j1 test-restart-e2e` - passed all four signal/backend cases.
- `zig build -j1 test-selective-download` - passed.
- `zig fmt --check src/automation/harness.zig src/automation/main.zig src/automation/restart.zig` and `git diff --check` - passed.

## Remaining issues

`qbittorrent-nox` and the Python qBittorrent API package are absent, so qBittorrent compatibility was not exercised. The broader `zig build test -j2` run reported Mac-specific DNS, systemd errno, web-seed long-URL, and storage-writer expectation failures. The DNS focused check passed after a core fix; the remaining failures are being handled by the daemon and native-test work.

Key code: `src/automation/harness.zig:19`, `src/automation/main.zig:477`, `src/automation/main.zig:1243`, `src/automation/restart.zig:117`.
