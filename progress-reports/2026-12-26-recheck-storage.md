# Reuse single-span recheck storage

Once a hash returns, pass its exact payload to the next admitted
read. Free it immediately if the budget is full, the length changes
or no work remains. Keep one span and one pointer per slot and create
a stable read operation on first use. Canceled reads still drain.
The hash worker owns a submitted buffer until the result returns.
See `src/io/recheck.zig:109,493,728,756,810,990` and
`tests/recheck_test.zig:1436`.

Compared with `c9b7558e` on 64 KiB pieces, calls during adding and
checking the seed fell from 67,241 to 1,713 and cumulative requests
from 1,089,367,991 to 4,749,431 bytes. The 16,384 repeated reads used
four payload allocations. Median check time was 450 → 446 ms, CPU
1.08 → 1.07 s and peak RSS 32.57 → 32.51 MiB. Transfer throughput
was 1,547 → 1,563 MiB/s, CPU 1.89 → 1.87 s and peak RSS 34.57 /
41.72 → 34.51 / 42.41 MiB. All 12 files matched.

67 focused tests passed. Both losing the returned buffer and freeing
a buffer during hashing failed tests. Multi-span pieces still allocate
overflow storage. Measure those separately before pooling them.

Use the [transfer method](2026-12-26-encrypted-batches.md) for this comparison. Optimized builds of later changes can run on separate physical cores. Treat small timing shifts as inconclusive.
