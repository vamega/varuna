# Collection importer Phase 2: offline resume DB apply

## What changed and why

Extended `varuna-tools import` from a read-only qBittorrent/rTorrent inspector
to an explicit offline apply tool. `--apply` requires `--resume-db <path>` and
is stopped-by-default; `--start-state preserve` keeps source paused/active
state. `--include-incomplete`, `--batch-size`, and `--atomic` control eligibility
and transaction boundaries. Payload paths are revalidated with `stat` only,
and source metainfo is processed in a per-item arena. No importer code starts
the daemon or opens a network socket.

Apply persists normalized categories, tags, priorities, rate/share limits,
tracker overrides, transfer totals and v2 hashes through `TorrentStore`.
Reports keep tracker passkeys redacted; only the database receives the original
tracker URL. Existing hashes are skipped, including hybrids matched by full v2
hash, making repeated applies idempotent. Incomplete imports are stopped,
marked `needs_recheck`, and do not receive unchecked pieces.

## What was learned

- `TorrentSession.skipCheck()` saves a big-endian `Bitfield` with every valid
  piece set. `TorrentRestorer` requires `unchecked_pieces` to have exactly
  `Bitfield.byteCount(piece_count)` bytes. It separately rejects incomplete
  files before honoring that optimization, so selective torrents get the
  unchecked bitfield only when every manifest file exists at its exact size.
- `files_created = false` is required for the first start to recognize the
  skip-check contract. A missing skipped file therefore receives no unchecked
  bitfield and is rechecked safely.
- The resume DB stores full v2 hashes separately from the canonical 20-byte
  torrent key; duplicate detection must consult both.

## Verification and remaining follow-up

- `timeout 180 nix develop --command zig build test-importer -j1` passed.
- `nix develop --command zig fmt --check build.zig build src tests` passed.
- All five Phase 2 safety mutants were caught by the synthetic apply/restore
  fixture.
- `nix develop .#performance-tools --command zig build verify` passed with 38
  checks, 0 failures; the 4 Lean/TLA+/Z3/Valgrind checks were not run because
  those tools are available only in the formal dev shell.
- Tracker URL edits are represented as remove/add overrides where the source
  collection has a different effective URL set. Source-only tier changes for
  identical URLs are not modeled separately.

## Key code references

- `src/app.zig` — import flags, mandatory explicit DB target and dispatch
- `src/tools/importer.zig` — `apply`, stat-only revalidation, share-limit parsing,
  tracker redaction and JSON/human outcomes
- `src/storage/torrent_store.zig` — streamed batch transactions and full-v2
  identity checks
- `src/daemon/torrent_session.zig` — `skipCheck` bitfield contract and first-start
  file checks
- `src/daemon/torrent_restorer.zig` — persisted row validation and restoration
- `tests/importer_test.zig` — synthetic offline apply, idempotency, incomplete
  import, tracker redaction and failure rollback fixtures
