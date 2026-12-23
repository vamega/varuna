# Count system calls with perf

## What changed and why
`zig build perf-history` counts system calls with `perf stat` where the user may, else with strace. strace stops the daemon at each call. `zig build test-syscalls` keeps strace: it needs every call, with its file and its stack, and `perf trace` can lose events.

## What was learned
- One release build on x86_64, 256 MiB, three transfers each, calls per MB (median): seeder 203.6 with perf and 203.7 with strace, leecher 378.4 and 389.0. So the earlier counts of strace were sound. The cause of the 3 % at the leecher was not looked for; perf attaches only after the start of the daemon.
- perf as the parent of the daemon dies at SIGTERM and writes no count. It has to attach.
- Reading trace events takes a remount of tracefs with `gid=`: `mode=755` opens the directory, but the files stay readable for root and its group only.

## Remaining
- The two settings in `perf/README.md` are lost at a reboot.
- `perf-history` with perf was not run on aarch64. `perf stat` itself works there.

## Code
- `src/automation/perf_history.zig`: `attachPerf`, `perfCanCount`, `parsePerfCount`
