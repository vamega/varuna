# Finish asynchronous memory ownership handoff

The safety branch was merged into an isolated worktree and reconciled with the recheck fix already on main. Torrent removal scans the fixed peer slots so an incomplete allocation-backed membership index cannot leave a peer using a discarded piece. Displaced seed cache buffers link through their existing wrappers until queued sends release them. See `src/io/event_loop.zig:1268` and `src/io/seed_handler.zig:55`. The two focused mutations were caught.

The four remaining audit findings were reproduced or resolved. A failed backend tick can leave a socket opening or startup wait in flight. Those waits now own their completions on the heap and release themselves after the terminal callback. An abandoned socket opening closes any descriptor it receives. The simulator can inject a tick failure before completion. See `src/io/bound_socket.zig:340`, `src/io/event_loop.zig:2005,2043`, and `src/io/sim_io.zig:1224`.

The simulator now tracks every borrowed iovec. Eight regions remain inline and a long vectored operation allocates overflow storage only for extra regions. Its test lends twelve payload regions and checks every region through release. See `src/io/kernel_loans.zig:89,153,268`. The overflow allocation applies to simulation only.

Torrent removal and cache displacement no longer append to dynamic arrays. Synchronous listener and probe waits now allocate one small owner each, outside steady transfers. Simulated loans gain two list headers per live operation, and payloads beyond eight regions allocate overflow storage. These are safety and lifecycle changes. Initial timing was postponed while host load exceeded 80; the paired release measurement below was taken later.

A rejected persistence ticket can no longer appear saved if the writer cannot extend its rejection list. Status fails closed from the first unrecorded rejection, while the total rejected count remains accurate. Subsequent genuinely saved tickets may be reported rejected in this rare state. See `src/storage/torrent_store_writer.zig:57,116,243,258`.

Shutdown now refuses to free buffers when the backend cannot retire pending I/O. It checks the initial drain, later file-pool changes, and logging writes or control operations. A persistent injected tick error demonstrates the initial drain failure. This can terminate the process if the kernel remains unable to complete or cancel operations. That is preferable to freeing buffers it may still access. See `src/io/event_loop.zig:831,844,996` and `src/io/log_output.zig:283,334,633`.

The branch also absorbed the journal recovery work that reached main during validation. The logging lifetime guard now covers reconnect close, socket and connect operations. A failed startup wait leaves the control completion in flight, so journal cleanup waits rather than submitting a close through that same completion. Tests exercise a failed tick during reconnect and the failed startup wait. Both new mutants were caught. See `src/io/log_output.zig:283,478,495,505,1037,1170`.

An abandoned wait whose backend never delivers a terminal completion retains its small heap owner. There is no safe point to free a kernel-borrowed completion in that state. The shutdown guard terminates rather than freeing outstanding buffer owners.

Focused tests passed for each path. The targeted mutation runs caught the regressions for each changed path, including the two journal retry cases. An unfiltered `zig build test -j1` passed, and standard `zig build verify` passed all 38 checks. `sim-daemon-long` passed 1,646 seeds, 254 hours of virtual time, and 3,976 shutdowns in 601 seconds. The handoff's older DNS experiment branches are outside this safety work and were not merged.

## Paired release measurement

`zig build perf-history -- --runs 5` measured the pinned main baseline `36904c00` and safety code at `bccca4fc` separately on the same x86_64 host. Only documentation edits were uncommitted during the branch measurement. It transferred a 256 MiB in-memory TCP fixture, verified every copy, discarded one warm-up transfer per build, and measured 500 idle torrents. Both binaries were built before timing. The values are medians of five runs except idle memory.

| Metric | Main | Safety branch |
|---|---:|---:|
| Transfer throughput, MiB/s | 911 (884–1,213) | 1,178 (1,114–1,480) |
| Seeder CPU, s/GiB | 0.596 | 0.447 |
| Downloader CPU, s/GiB | 1.229 | 1.043 |
| Seeder peak RSS, MiB | 34.11 | 34.70 |
| Downloader peak RSS, MiB | 34.23 | 35.07 |
| Idle RSS with 500 torrents, MiB | 35.56 | 36.34 |

No throughput regression appeared in these samples. The RSS rise was 0.59 MiB for the seeder, 0.84 MiB for the downloader, and 0.77 MiB while idle. The host had different background load at the start of the baseline and branch runs (0.35 and 0.19 per core), and throughput ranges overlapped. The CPU and throughput differences therefore do not establish a speedup from these cold-path lifetime changes. Repeat the paired runs on a quiet host before using them as a performance threshold. The local raw records are in `/tmp/varuna-safety-perf-history-01a2b3b5/history.tsv`.
