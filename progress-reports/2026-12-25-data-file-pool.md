# Bounded data files on Linux

Each torrent used to keep a descriptor for each file while it was running.
The daemon now keeps a path and the device and inode recorded at startup.
The event loop checks the opened descriptor before passing it to a caller.
Reopening cannot create or truncate a file. A different identity stops the
operation. The file must still be regular.

Reads, writes, allocations, rechecks, syncs and Merkle jobs pin their files
until the result is taken. Concurrent misses for the same file share one
open. When no slot is free, requests wait for the least recently used idle
handle. Eviction flushes dirty data before close. A failed flush remains
visible to later operations and resume accounting. The pool keeps counts
of hits, opens, evictions and peak slots for future diagnostics.

`storage.file_pool_size = 0` requests 512 handles. The soft descriptor
limit caps the cache at half that limit and leaves additional room on small
hosts. At most eight startup workers open short batches outside the cache.
The limit also scales the number of workers and batch size. SQLite, sockets,
the I/O backends and other open files still share the process limit. Check
the startup warning and configure `LimitNOFILE` for the expected peers.

## Checks

- With a soft and hard limit of 128, `perf-large-install` with 400 existing
  three-piece torrents, batches of 40 and a 64-handle pool reported 400
  seeds, zero errors and 106 descriptors after settling and after the idle
  check. These samples measure file descriptors. Kernel memory and net
  process memory savings have not been measured.
- A separate local trial started 32 torrents of 65 files each. An initial
  fixed batch of eight per worker hit the limit of 128 on one torrent.
  After scaling worker counts and batches, all 32 seeded on three runs
  at 128 (sampled peaks of 105, 105 and 106) and one at 64 (45).
- Two loopback daemons with one cached file each transferred 65 files,
  four files per full piece. Both same-filesystem and cross-filesystem
  placement passed. The latter staged in tmpfs and completed on disk.
  Each trial compared the bytes of every file, checked the staging names
  were gone and restarted the receiver to check seeding and saved settings.
- Simulation tests cover overlapping writes, a failed eviction flush and a
  changed inode. The Merkle test removes a torrent while its file is pinned.

The `halves` scenario could send both peer addresses before one daemon finished
opening files under load. It now waits for an active torrent before adding
peers (`src/automation/swarm_scenarios.zig:230`). Both partial seeds and
the empty receiver finished with matching data on replay.

Files can still churn when the active working set exceeds the pool. Compare
throughput and kernel memory across pool sizes before tuning the default.
See the [original measurements](2026-12-25-seedbox-performance.md) and
[performance tooling](../perf/README.md#large-collections).

- Budget and startup in `src/main.zig:214` and `src/io/data_files.zig:22`.
- Initialization in `src/storage/writer.zig:128` and `src/daemon/torrent_session.zig:2139`.
- Pinning and eviction in `src/io/data_files.zig:148,224`.
- Synchronization and worker lifetime in `src/io/event_loop.zig:2769` and `src/io/hash_messages.zig:538`.
