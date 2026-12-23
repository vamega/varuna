# Disk Error Isolation

## What Changed

A disk error now stops only the torrent it hits. The torrent goes to the `error` state, its peers are disconnected, and `error_msg` in the API says what failed, for example `disk full: could not write /data/a.bin (piece 384): NoSpaceLeft`. It stays stopped until it is resumed through the API.

| Error | Reaction |
|---|---|
| EIO and unknown errors on read or write | 3 retries (250 ms, 1 s, 4 s), then stop |
| ENOSPC, EDQUOT | stop at once, "disk full" |
| ENOENT, ENODEV, ENXIO, ESTALE, EROFS, EACCES, EPERM, unexpected end of file on a seed read | stop at once, "storage unavailable" |
| any fsync error | stop at once, never retried |
| our own queue is full, or the operation was cancelled | drop the operation; the torrent keeps running |

The four copies of the piece-write code are now one, `disk_io.startPieceWrite`. Seed reads use the same operation type. The recheck has its own read loop with the same retry policy.

Related bugs fixed on the way:

- **Torrent id reuse.** A late write, sync, or hash result of a removed torrent was charged to the next torrent with the same id. Ids now wait until that work has drained.
- **Fd reuse.** The files of a stopped torrent were closed while its reads and writes could still be waiting in the ring or in a blocking pool. Another file could get the same fd and receive the data. `EventLoop.closeStore` now keeps the files open until no op of a removed torrent is left. A short write is also no longer continued once its torrent is gone.
- **Pause recorded unsynced pieces.** Detaching came before persisting, so the fallback scan recorded every complete piece. The scan is gone. Unsynced pieces are noted and verified on resume.
- **Startup rechecks shared torrent id 0.** Hash results could go to the wrong recheck, and cancelling one could cancel another. Each recheck now has its own id.
- **The seed cache was keyed by piece only.** Two torrents could serve each other's data.
- **EOPNOTSUPP was not mapped for io_uring,** so the fallback from fallocate to truncate never ran there.
- **SimIO kept the pending bytes after a failed fsync.** It now drops them, as Linux may. Before this, the simulator hid the fsync bug.

## What Was Learned

- After a failed fsync the page cache can hold data that is not on disk, and the next fsync can report success. Resume therefore syncs, drops the clean pages with `fadvise(DONTNEED)`, and reads the pieces back.
- That recheck proves that the kernel returned the right bytes after it was asked to drop its cache. It does not prove that they are on the medium: the kernel may ignore the advice, and the drive has a cache of its own.
- On a full disk, `fallocate` fails first, so the usual report is "could not open" at start. Write errors appear only with sparse files or without preallocation.

## Tests

`tests/disk_failure_test.zig` runs real sessions on `EventLoopOf(SimIO)` with a fault on one fd. Each test was checked to fail when its fix is removed.

A real daemon also ran two torrents, one on a 20 MiB tmpfs that was filled. That torrent stopped with "disk full" while the other completed. Resuming while the disk was still full stopped it again. After space was freed, resuming completed it with correct contents. This was a one-off script; it is not a `zig build` step because it needs user namespaces.

## Remaining Issues

- Hung I/O is not detected. It needs a deadline and a cancel for each operation.
- Torrents on one disk fail one by one, and there is no request limit for each disk. Both need grouping by `st_dev`.
- The error is not stored across a daemon restart. The torrent starts again. Unsynced pieces are not in the resume DB, so they are downloaded again.
- `epoll_mmap` and `kqueue_mmap` can still die from SIGBUS.
- If a disk is unmounted, resuming creates the files in the empty mount directory.
- Shutdown can wait up to 4 s for a retry timer.
- In endgame a peer can be asked for a piece whose write is still in flight, so a slow disk causes duplicate downloads. This is older than this change; it stops while a disk operation waits to retry.
- One of about 130 runs of the whole test program failed, and its log was lost. The new tests alone passed 480 runs under load.

## Key References

- `src/io/disk_failure.zig:20` - classification; `:63` - retry delays
- `src/io/disk_io.zig:104` - retry or stop; `:160` - `failTorrent`; `:168` - `startPieceWrite`
- `src/io/event_loop.zig:960` - id reuse; `:975` - closing files; `:2506` - sync result
- `src/io/recheck.zig:241` - recheck reads
- `src/daemon/torrent_session.zig:507` - `checkDiskFailure`; `:1623` - page cache drop
- `src/io/sim_io.zig:764` - per-fd faults
