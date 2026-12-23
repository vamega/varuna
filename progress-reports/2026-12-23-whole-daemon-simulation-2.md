# Whole-daemon simulation, second round: hostile requests and bad disks

## What changed

- `src/sim/daemon/hostile.zig`: dictionary words, broken UTF-8 and extreme
  integers in every parameter of every endpoint, in names, categories, save
  paths and preferences, and in whole .torrent files.
- `src/sim/daemon/disk.zig`: disks that are full, flaky, broken, read-only or
  gone, and syncs that fail and lose pages.
- New checks: `wrote-outside`, `foreign-file-changed`, `injected-header`,
  `text-changed`, `disk-error-hidden`, `file-not-deleted`. `torrent-error`,
  `setting-lost` and `wrong-content` now cover disk errors, names and categories.

## Bugs found and fixed

- A torrent with a disk error that the user stopped was started by a recheck,
  because the state "error" hid the stop. `stopped_by_user` in
  `src/daemon/torrent_session.zig` keeps it, and `forceRecheck` reads it.
- `max_ratio` accepted `nan`, `inf` and `1e999`; `/app/preferences` was then not
  JSON (`PreferencesUpdate.parse` in `src/rpc/handlers.zig`).
- `banPeers` declared an empty body as JSON (`handleBanPeers`).

## What was learned

- The older fixes for B1, B2 and B12 and the disk error work hold in all seeds.
- A hostile value proves nothing if it cannot arrive. Tracker addresses with CR LF
  had port 80, where nothing listens, so the first breakage was not seen.
- An answer can be older than a change: an old list showed the error of a torrent
  that was already deleted and added again.
- A process that ends must give back its descriptors in the simulator too. The
  first version let them live on in the next process and blamed that one.
- After a failed sync the next one succeeds. Only dropping the clean pages shows
  that the data is gone.

## Left

- `hashes` takes ` ALL ` as all torrents, also for a delete. qBittorrent takes
  only `all`.
- See "Not Done Yet" in `docs/whole-daemon-simulation.md`.
