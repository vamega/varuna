# Seed partial windows (WT22 / Item #5A)

## What changed and why

Checked torrent pieces of at least 2 MiB no longer allocate and read the whole
piece for a small seed request. Each request now selects a 256 KiB aligned
window (shifted by 128 KiB when a 128 KiB request crosses a window boundary),
reads only that window from disk, and stores the window base on `PieceBuffer`.

- `src/io/buffer_pools.zig:5-26` adds `PieceBuffer.piece_base` and checked
  `sliceFor(offset, len)` indexing; wire offsets stay piece-relative.
- `src/io/seed_handler.zig:21-175` makes `SeedPieceCache` range-aware
  (`hasCovering`, `getCovering`, `tryPut`) with a strict byte cap that refuses
  oversized buffers without evicting unrelated entries, and `dropPiece` evicts
  every cached window of a piece.
- `src/io/seed_handler.zig:375-604` selects windows, shares pending reads only
  when they cover the block (and require whole-piece reads for unchecked
  pieces), clips planned file spans to the window, and zeroes padding in the
  clipped buffer.
- `src/io/seed_handler.zig:665-835` checks stale-generation state before
  `startCheck` and before `markRight`/`markWrong` in `takeCheck`, retries a
  partial window read as a full piece if its piece became unchecked mid-read,
  asserts whole-piece reads in `startCheck`, and queues responses before
  `tryPut` so an uncached oversized buffer stays alive for leader and followers
  and is released after fan-out.
- `src/io/sim_io.zig` records `disk_read_ops`/`disk_read_bytes` for exact tests.
- `formal/lean/Varuna/Instances/SeedCache.lean` models window identity as
  `PieceId = WindowKey (piece_index, base, len)` and uncached oversized
  completion transitions; `CheckAxioms.lean` audits the new range-key theorem.

## What was learned

- Partial reads must not interact with unchecked pieces: hash verification
  always needs the full piece (`piece_base == 0`), and stale hashes must never
  mutate repaired data.
- The old cache's "oversized piece still cached alone" policy conflicts with a
  strict budget; returning `false` while retaining the caller reference until
  queued sends take their own references keeps the accounting exact.

## Remaining issues

- Only checked seed reads use partial windows; piece-check/verification reads
  still read whole pieces as required.

## Key code references

- `src/io/seed_handler.zig:120` (`tryPut`), `:164` (`dropPiece`), `:375`
  (`seedWindowFor`), `:388` (`pendingReadMatches`), `:565` (span clipping),
  `:682` (`startCheck`), `:702` (`takeCheck`), `:759` (`answerRead`)
- `src/io/buffer_pools.zig:16` (`sliceFor`)
- `formal/lean/Varuna/Instances/SeedCache.lean`
- Tests: `src/io/seed_handler.zig` (12 new SimIO tests with deterministic
  nonperiodic payloads), `tests/mutants.zon` (3 new mutants + updated existing
  seed-handler mutants)
