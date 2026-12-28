# Collection Importer Phase 1 (`varuna-tools import`)

## What changed and why

Added a strictly offline, read-only dry-run inspector for migrating existing
qBittorrent and rTorrent collections into Varuna. It is Phase 1 from the
[native API import workflow](../docs/native-api.md#other-candidates) and the
[client replacement review](2026-12-25-client-replacement-review.md): inspect
and classify a collection without contacting trackers, starting the daemon,
modifying source files, or reading/rehashing payload data.

### CLI

`varuna-tools import [options] <source-dir>` with `--from auto|qbittorrent|rtorrent`,
repeatable `--path-map OLD=NEW`, `--resume-db <path>` (read-only
`SQLITE_OPEN_READONLY`), `--format human|json`, `--limit N`, and `--help`.

### Formats

- **qBittorrent `BT_backup/`**: pairs `*.fastresume` with `*.torrent`; flags
  orphan `.torrent` files. Reads display name, save/download paths, category,
  tags, paused/sequential/super-seeding flags, `file_priority`, `mapped_files`
  (flagged as `renamed_files` because Varuna keeps metainfo paths),
  rate/share limits, `qBt-contentLayout` (flagged when it changes root
  layout), transfer/time metadata, and tracker overrides. Verifies v1 and v2
  info-hashes against the torrent.
- **rTorrent session directory**: pairs `*.torrent.rtorrent` with
  `*.torrent` and optional `*.torrent.libtorrent_resume`. Resolves the
  rTorrent single-file vs multi-file `directory` semantics (`<parent>/<name>`
  becomes Varuna `save_path = <parent>`), flags renamed root folders and
  filename/hex hash mismatches, reads `custom1`..`custom5` labels (percent
  decoded), `state`, throttle/tied-file warnings, resume per-file priorities
  (`0/1/2` → `0/1/6`), completion totals, mtimes and bitfield piece counts.

### Validation and cross-item checks

Local payload validation uses `stat` only (existence, kind, exact byte size)
against Varuna's `storage.manifest.build` paths; file contents are never read
or rehashed. Each item gets `data_status` (`ready`, `missing_files`,
`size_mismatch`, `renamed_conflict`, `unparseable`) and
`eligible_for_skip_checking`. Cross-item checks report duplicate info-hashes,
shared file paths for cross-seeding, and already-imported hashes from a
read-only Varuna `resume.db`. Tracker URLs are reduced to scheme + host[:port]
in output, dropping paths, queries, fragments and userinfo so passkeys cannot
leak.

## What was learned

- rTorrent session state's `directory` is not always Varuna's `save_path`:
  multi-file transfers usually include the torrent folder itself. Both
  `directory` ending in `<name>` and older layouts storing the parent directly
  are handled, while a genuinely renamed root folder becomes a conflict.
- `SQLITE_OPEN_READONLY` was missing from the minimal SQLite binding; adding it
  lets the importer check `torrents.info_hash` without changing the DB. The
  missing-DB path is checked before opening so SQLite cannot create a file.
- Keeping redaction as a small pure function makes passkey safety directly
  testable and mutation-tested.

## Phase 2 follow-up

Phase 2 adds the explicit offline `--apply --resume-db <path>` path, bounded
transactions, stat-only apply-time revalidation, stopped-by-default imports,
incomplete opt-in, idempotency (including full v2 hashes), and per-item
outcomes. See [the Phase 2 report](2026-12-28-collection-importer-phase2.md).
- Renamed files (`mapped_files`) and renamed rTorrent root folders remain
  conflicts rather than automatic moves/copies until storage supports safe
  cross-root relocation.
- qBittorrent tracker overrides use `trackers` list comparison; edits/removals
  can be surfaced more explicitly if needed. rTorrent `throttle_name` has no
  Varuna equivalent, so only a warning is emitted.
- The inspector now uses per-item temporary arenas and copies only report
  fields, so large source metainfo/state files do not accumulate across items.
- Identical tracker URLs whose tier changes are not represented as a distinct
  override; source URL additions/removals are carried over.

## Verification

- `zig build test` (targeted importer filters plus full suite before merge)
- `zig build verify`
- Mutants added: `importer-forgets-mapped-files-warning`,
  `importer-rtorrent-keeps-own-directory`, `importer-leaks-tracker-passkey`,
  `importer-skips-file-size-mismatch`; all caught and recorded in
  `tests/mutants-caught-by.tsv`.

## Key code references

- `src/tools/importer.zig:167` — `inspect` directory scan and cross-item checks
- `src/tools/importer.zig:396` — qBittorrent inspection
- `src/tools/importer.zig:505` — rTorrent inspection
- `src/tools/importer.zig:636` — stat-only manifest validation
- `src/tools/importer.zig:922` — tracker passkey redaction
- `src/tools/importer.zig:1001` — rTorrent directory resolution
- `src/tools/importer.zig:1123` — read-only resume DB lookup
- `src/tools/importer.zig:1201` / `:1283` — human and JSON renderers
- `src/app.zig:90` / `:349` — CLI dispatch and argument parsing
- `src/storage/sqlite3.zig:17` — `SQLITE_OPEN_READONLY`
- `tests/importer_test.zig` — synthetic fixture integration and CLI tests
- `tests/mutants.zon:5305` — importer mutants
