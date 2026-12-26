# Reuse encrypted TCP batches

The [investigation](../perf/steady-allocations.md) found that encrypted
TCP needed a private copy larger than one framed block. Keep four
32,794-byte and four 49,191-byte buffers per loop on demand. The send
still owns its buffer across short completions. See
`src/io/buffer_pools.zig:174,213`, `src/io/completion_pool.zig:11`
and `src/io/event_loop.zig:3825,3998`.

The following reports use Zig 0.17.1 fast, system c-ares and BoringSSL,
Linux x86-64 io_uring and a 1 GiB v1 file on tmpfs. One fresh loopback
pair per transfer, no trackers. Alternate previous and new builds in
ABBA BAAB order on CPUs 0–3. Report medians of throughput, combined
process CPU and each process's peak RSS. Then run ABBA separately with
a glibc probe, counting allocation calls including resizes. The middle
window starts with the first reply at or above 20% and ends before
the final poll at or below 80%. Compare every downloaded file.

Forced encryption and 1 MiB pieces, starting at `1da7a20d`. Seeder calls
from connection to completion fell from 31,827 to 19. Each new run
requested one buffer of each batch size. One or two first uses still
fell in the middle window. Throughput went from 359.0 to 358.4 MiB/s,
CPU from 6.160 to 6.155 s, peak RSS from 34.76 / 33.02 to 35.71 /
33.91 MiB. The peaks include checks and startup. Throughput ranges
overlapped. Check many concurrent encrypted sends before raising caps.

All 12 files matched. 36 focused tests passed and bypassing the pair
pool failed the reuse test.
