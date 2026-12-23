# Skipped files take no space

## What changed

- `PieceStore.initWithPriorities` (`src/storage/writer.zig`) opens every file. A wanted file gets its space with `fallocate`. A skipped one gets only its length with `ftruncate`, and does not count when the free space is checked. No file is made shorter.
- A piece that a skipped and a wanted file share is still stored whole. There is no part file.
- When a skipped file is wanted, the event loop takes its space (`src/io/file_space.zig`), one file at a time. The download does not wait for it. If the disk is full, the torrent stops with "disk full: could not allocate ...". An error for a file that was skipped again meanwhile is ignored.
- A paused torrent does this at its next start, and so does a restart before the `fallocate` has ended: the priorities are saved, and the start fills the holes.
- Files of a removed torrent stay open until the kernel has finished (`EventLoop.hasOrphanedDiskOps`).
- A move to another file system copies of a skipped file only the pieces that are finished, in doubt, or on their way to the disk (`TorrentSession.rangesInUse`, `MoveJob.File.ranges`). While a recheck is due, or when the file takes more space than those pieces explain, it copies the whole file, because somebody else may have written to it.
- The mmap backends write to a file without space with `pwrite` (`WriteOp.may_lack_space`). A write to the mapping would end the daemon with SIGBUS on a full disk. Their `fallocate` no longer unmaps a file whose length stays the same, because an `msync` may be using the mapping.

## What was learned

- `add` never lost torrents when the client left: while the server makes a reply in parts, it reads nothing and does not notice. It did lose them when the pause between two parts could not be submitted. It now goes on without the pause (`src/rpc/server.zig`, `stepStream`).
- Some file systems do not report holes, so a file that was skipped at the start always counts as sparse.

## Open

- A file that is skipped later keeps the space it has, and so do the skipped files of existing installs.
- The whole-daemon simulator does not skip files yet.
- The change in `kqueue_mmap_io.zig` was not run on a Mac.
