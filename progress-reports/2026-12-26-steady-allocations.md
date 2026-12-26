# Where steady transfers still allocate

[Measurements and code paths](../perf/steady-allocations.md) for 1 GiB
transfers extend the [earlier short profiles](2026-12-26-download-pools.md).
The docs now describe on-demand allocation, the incoming block copy
and vectored TCP sends. Both experimental builds stayed outside the
daemon source tree.

- The probe saw zero allocations or frees in the middle of all eight
  uncapped plaintext TCP seed runs. Pooling two encrypted batch sizes in
  a trial removed all 16,516–17,690 calls per window. See
  `src/io/seed_handler.zig:145` and `src/io/buffer_pools.zig:186`.
- Raising idle capacity for downloads and disk operations reduced median
  calls from 4,661 to 152 at 64 KiB. Every 4 MiB piece bypasses the
  current pool. See `src/io/downloading_piece.zig:326`.
- SHA-1 itself made zero calls in 17,408 checks. Reading a file for
  recheck still makes four recurring allocations per single-span
  piece. See `src/storage/verify.zig:37` and `src/io/recheck.zig:749`.

All 90 transfers passed byte comparison. All 38 checks in
`zig build verify` passed on the unchanged daemon. The apparent
encrypted throughput loss on a busy host did not repeat. Median
throughput rose 0.2% with unchanged CPU on the quieter rerun.

Start with encrypted batches and reuse of the four recheck slots.
Evaluate mixed sizes, slow writes and many peers before raising limits.
Then bound the hash queues and measure receiving into the final piece
slice while keeping verification ahead of disk writes.
