# Disk device grouping (Phase 6A)

## What changed and why
- Added explicit device-wide fault policy in `src/io/disk_failure.zig` (`isDeviceWide`): only `NoSpaceLeft`, `DiskQuota`, `NoDevice`, `ReadOnlyFileSystem`, `SocketNotConnected` and the pre-wired `DiskIoTimeout` propagate across files of one `st_dev`. File-local `.unavailable` errors (`FileNotFound`, `StaleFileHandle`, `AccessDenied`, `InputOutput`, …) stay torrent-local.
- Captured startup-only device identity per data file as `?u64` (never using `0` as “unknown”): pooled entries already carry `Identity.device` behind `Pool.deviceOf`; direct `PieceStore` entries snapshot `disk_space.deviceOf(fd)` into an owned `file_devices` slice, duplicated into `TorrentSession.shared_file_devices` and borrowed by `TorrentContext` and `AsyncRecheck`.
- Refactored `disk_io.failTorrent` into `markFailed`, `deviceForFile`, `failDevice` and `failTorrent`. Device-wide failures stop every active torrent and recheck whose own files sit on that device, remap the sibling’s `file_index` to its local matching index, clear the sibling’s `piece_index`, preserve first-failure-wins, and do not propagate transitively through a multi-device sibling’s other device. Startup rechecks (placeholder `torrent_id == 0`) match by file devices; idle failed rechecks are completed only after all matches are marked because callbacks may mutate `el.rechecks`.
- Added `SimIO` virtual device support (`SimFile.device`, `setFileDevice`, `statx` `dev_major`/`dev_minor` for path and raw fds) so tests can create distinct virtual devices and exercise device ID `0` vs `null`.

## What was learned
- `.unavailable` is a reserved-files policy class, not a device-wide one: `FileNotFound` and `StaleFileHandle` are filesystem-local and must not cross torrents.
- Sibling failures must carry the sibling’s own manifest file index before `enterDiskError` indexes the local manifest; copying the origin’s index would go out of bounds when the sibling has fewer files.
- Waking failed rechecks can run session callbacks that cancel and remove entries from `EventLoop.rechecks`; marking all matches first and using `failure_propagated` avoids both list mutation and recursive device re-propagation.

## Remaining issues / follow-up
- Phase 6B (hung-disk watchdog / cancellation) can now classify `DiskIoTimeout` as `.unavailable` and propagate device-wide through the existing `isDeviceWide`/`failDevice` path.
- Whole-daemon simulation currently reports one device (`dev_major = 8`); multi-device grouping there would need virtual per-mount device IDs in `src/sim/daemon/disk.zig` if scenarios need it.

## Key code references
- `src/io/disk_failure.zig:58` — `isDeviceWide` policy
- `src/io/data_files.zig:108` — `Pool.deviceOf`
- `src/storage/writer.zig:76`, `src/storage/writer.zig:118`, `src/storage/writer.zig:200` — `PieceStore.file_devices` startup capture
- `src/storage/disk_space.zig:71` — host device extraction (guarded for simulated descriptors)
- `src/io/types.zig:303`, `src/io/recheck.zig:83` — borrowed device slices
- `src/io/disk_io.zig:178`, `src/io/disk_io.zig:232` — `failTorrent` / `failDevice` propagation
- `src/io/recheck.zig:303`, `src/io/recheck.zig:333` — recheck device matching and failure
- `src/io/sim_io.zig:1117`, `src/io/sim_io.zig:2896` — `SimIO` virtual devices
- `src/daemon/torrent_session.zig:2935`, `src/daemon/torrent_session.zig:2954` — session device snapshots
- `tests/disk_failure_test.zig` — device grouping, remapping, recheck and session-error coverage
