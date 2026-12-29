# Disk topology safety (WT26)

## What changed and why
- Replaced flat per-file device IDs with compact `StorageDevice { backing, mount, multi_device_pool }` throughout `PieceStore.file_devices`, `TorrentSession.shared_file_devices`, `TorrentContext`, `AsyncRecheck`, `DiskOp`, `ReadOp`, sync sweeps, and the data-file pool (which keeps `Identity.device` as the mount `st_dev` for inode revalidation).
- Added startup-only Linux topology detection in `src/storage/disk_space.zig`: `fstatfs` classifies bcachefs/Btrfs/ZFS pools, while FUSE probes `user.mergerfs.fullpath`, resolves the branch with `statx(..., SYMLINK_NOFOLLOW)` (and checks whether that branch is itself a multi-device pool), and treats unresolved FUSE as a pool. Non-Linux keeps `StorageDevice.single(st_dev)`. `SimIO.setFileStorageDevice` models mergerfs branches and pools deterministically.
- Refined device-wide fault routing: `SocketNotConnected` follows the mount `st_dev` (dead FUSE daemon), while space/quota, device removal, read-only and timeout faults follow the backing device. `NoSpaceLeft`/`DiskQuota` no longer stop pure read-only seeds (completed or upload-only with no dirty/pending/durability) or read-only rechecks.
- Multi-device pools (bcachefs/Btrfs/ZFS/unresolved FUSE) confirm `DiskIoTimeout` conservatively: the first timeout stops only its source and records `(backing, origin_key, timestamp)` in a 16-entry inline EventLoop table; only a distinct source within 120 s cascades to siblings. Single disks and resolved mergerfs branches still propagate immediately.

## Review refinements
- Prevented a live recheck timeout from self-confirming on a multi-device pool: `liveRecheckFailed` only marks the torrent failed when `recheck.failure_propagated` is already set instead of invoking `failDeviceFrom` a second time.
- Carried each pooled data file's `owner_torrent_id` into eviction timeout callbacks so two dirty files of one detached torrent share an origin key instead of confirming the pool.
- Hardened mergerfs xattr parsing (single trailing NUL only, no embedded NULs), skipped unconfined branch resolution under `allowed_roots` confinement, rejected symlink branches, and made `fsTypeValue` width/sign safe.
- Hardened the timeout confirmation window against backward clocks, refreshed same-origin timestamps, consumed confirmations after cascade, and added read-only recheck and detached-eviction regressions plus `statfs` policy coverage.

## What was learned
- Mergerfs needs two identities at once: the mount `st_dev` remains the identity for `statx` inode revalidation and dead-FUSE routing, while the resolved branch `st_dev` is the right grouping key for space, device and timeout faults.
- Pure seeds can remain healthy through a full backend disk only if all write/durability state is clear (`pending_writes`, `dirty_writes_since_sync`, `pending_resume_durability`); any dirty state keeps the conservative stop.
- The timeout confirmation table needs source-specific keys for rechecks and eviction callbacks, not just torrent IDs, so distinct sources confirm the pool while duplicate callbacks do not.

## Remaining issues / follow-up
- Whole-daemon simulation still reports one virtual device; mergerfs/ZFS scenarios would need per-file topology configuration in `src/sim/daemon/disk.zig`.
- Per-pool in-flight I/O budgeting remains a deferred follow-up.

## Key code references
- `src/io/disk_failure.zig:14`, `:91`, `:102`, `:126` — `StorageDevice`, reader policy, routing, bounded timeout confirmation
- `src/storage/disk_space.zig:17`, `:25`, `:111` — filesystem magic classification, xattr path parsing, topology probe
- `src/storage/writer.zig` — `PieceStore.file_devices` capture
- `src/io/disk_io.zig:327`, `:351` — pure-seed survival and refined `failDeviceFrom`
- `src/io/event_loop.zig:556` — inline timeout confirmation table
- `src/io/sim_io.zig:1144` — `SimIO.setFileStorageDevice`
- `tests/disk_failure_test.zig`, `tests/storage_writer_test.zig` — topology, seed survival, conservative timeout, and SimIO metadata coverage
