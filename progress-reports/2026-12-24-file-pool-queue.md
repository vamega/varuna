# Torrents with more than 256 files on epoll and kqueue

- `zig build test-web-seed-e2e` failed on macOS: a torrent of 300 files stopped
  at once with `disk I/O error: could not open …: PendingQueueFull`.
- Giving files their length (`src/storage/writer.zig`, `sizeFiles`) and syncing
  them (`src/io/event_loop.zig`, `submitTorrentSync` and `LastSync`) submit one
  operation per file. The thread pool of the readiness backends refused more
  than 256 waiting operations. So such a torrent could fail to be added, and its
  syncs could fail. io_uring is not affected: these operations do not go
  through the pool there, unless the kernel lacks them.
- The queue now grows (`src/io/posix_file_pool.zig`, `submit`). Callers own the
  completions, so they already limit how many operations there are.
- Workers took the first operation by moving all others. `takeFirst` moves them
  only when half of the list was taken.

## Learned

The unit tests never had more than 256 files on these backends. The end-to-end
test found it because it now has a torrent of 300 files, and macOS uses kqueue.

## Follow-up

- `closeFd` still looks at every waiting operation for each file it closes.
