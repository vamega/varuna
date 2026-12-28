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

## Remaining issues / follow-up

- Run the focused synthetic importer suite, the targeted mutants, and the
  repository verification matrix before merging. The full suite includes
  unrelated local-network scenarios and was not used as an importer test
  harness; `zig build test-importer` exists for the offline fixture coverage.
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
