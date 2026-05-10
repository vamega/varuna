# Partial Seed Tracker Semantics

## What Changed

- Split wanted-complete from full-torrent-complete in `PieceTracker`.
- `TorrentSession` now reports qBittorrent WebAPI progress, `size`, `amount_left`, and `completed` from wanted bytes.
- Tracker announces keep full-torrent `left` bytes and only send `event=completed` when every piece in the torrent is present.
- `/sync/maindata` change detection now includes both wanted size and full total size.
- API compatibility docs now describe the selective-download accounting and tracker announce behavior.

## What Was Learned

`left=0` is a full-torrent tracker statement, not a wanted-file statement. qBittorrent/libtorrent distinguishes "finished" (wanted pieces complete) from "seeding" (all pieces complete); rTorrent/libtorrent-rakshasa similarly announces tracker `left` from full remaining bytes. Varuna keeps the operational `.seeding` state for wanted-complete partial seeds, but tracker behavior must stay full-torrent based.

## Remaining Issues

- There is still no persisted "completed event already sent" flag. Existing behavior can re-send `event=completed` for full seeds on startup; this change preserves that behavior.
- The all-files-unwanted edge case reports zero wanted size and zero progress. That can be revisited if UI parity shows qBittorrent treats that as 1.0 progress.

## Key References

- `src/torrent/piece_tracker.zig:462` - full-complete helper.
- `src/torrent/piece_tracker.zig:531` - wanted byte counters.
- `src/daemon/torrent_session.zig:1202` - stats now use wanted-byte progress.
- `src/daemon/torrent_session.zig:1584` - completed tracker event gated on full completion.
- `src/daemon/torrent_session.zig:1589` - tracker `left` remains full-torrent bytes.
- `src/rpc/compat.zig:125` - qBittorrent `size` serializes wanted size.
- `src/rpc/compat.zig:181` - fallback helper for stats without wanted size.
- `src/rpc/handlers.zig:2736` - `size` sorting follows wanted size.
- `src/rpc/sync.zig:396` - sync hash includes wanted and total size fields.
- `docs/api-compatibility.md:102` - documented compatibility semantics.
