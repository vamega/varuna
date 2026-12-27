# Six lifetime bugs in the I/O backends, DNS, storage and deletions

Each bug has a test that failed before its fix. The numbers are the commits on
`safety/io-backends-dns-storage`.

## What changed

1. **`RealIO.tick`** (`src/io/real_io.zig:252,303`)
   - A signal during the wait made `tick` fail with `SignalInterrupt`. The
     kernel reports a signal only if it took no submission, so `tick` waits
     again.
   - A wakeup in the middle of a batch drained the pool. Without memory for
     the results, `tick` returned and the rest of the copied batch was never
     dispatched: those operations stayed in flight for ever. The pool is now
     drained only after the batch, and `dispatchCqe` cannot fail.
   - `tick` asserts that a callback does not call it again. The batch is on
     its stack.
2. **Waits of `PieceStore`** (`src/storage/writer.zig:539,611,681`). A failed
   `tick` ended the wait with operations in flight. Their memory was freed and
   the files were closed. One helper now does every wait: a signal is no
   failure, and other errors get three attempts in a row. After that
   - a start or a sync leaves its state on the heap until the last operation
     ends, and leaves the files open (`files_in_flight` for a store);
   - `writePiece` and `readPiece` panic, because their caller frees the piece
     buffer as soon as they return.
3. **Threadpool DNS** (`src/io/dns_threadpool.zig:306`). A job began with a
   reference for a worker. A lookup that found the queue full or the pool
   stopped released only its own, so the job leaked. The queue takes the second
   reference when it accepts the job.
4. **epoll backends** (`src/io/epoll_posix_io.zig:802,1018`,
   `src/io/epoll_mmap_io.zig:823,1192`). A timer or a registration that found
   no memory returned the error and left the completion in flight, so it could
   never be submitted again. The kqueue backends already cleared it.
5. **Mappings** (`src/io/posix_file_pool.zig:453,488,518`,
   `src/io/epoll_mmap_io.zig:1132`, `src/io/kqueue_mmap_io.zig:761`). `msync`
   runs on a worker with the mapping that stays installed. A resize on another
   worker, the cancellation of a queued resize, and the installation of a
   larger mapping all unmapped it at once. Workers now note the order in which
   they took their operations. One that unmaps first waits for the older
   operations on its descriptor. A canceled one leaves an `.unmap` in its place
   in the queue, and `unmapFd` queues one for the backend.
6. **Deletions of the last run** (`src/daemon/session_manager.zig:1726`,
   `src/daemon/file_owners.zig:11`). Such a deletion asked who else has its
   files as owner 0, which was also the owner of the claim for the torrents
   that this run could not load. The claim was skipped, and without another
   torrent in the list nothing was checked at all. The deletion now stays in
   the database for a run that knows every torrent. `Owner` is a type with
   separate values for the two.

## What was learned

- `io_uring_enter` returns the number of submissions and hides `EINTR` when it
  submitted something. A test for the signal has to flush the queue first.
  Kernel 7.3 still returns `EINTR` for a stop and a continue without a handler.
- A worker that waits for a descriptor must still count as running on it.
  Otherwise a later close overtakes it, and the operation runs on whatever file
  has the number by then. Hence the order of the workers and not a plain
  "wait, then register".
- The tests of `src/daemon/file_owners.zig` were never part of the suite:
  `src/daemon/root.zig` did not name the file.
- `zig fmt` 0.17.1 rewrites `@enumFromInt` and `@intFromEnum` to
  `@fromBackingInt` and `@backingInt`.

## Tests

- `src/io/real_io.zig`: a child is stopped and continued in `tick(1)`; a
  wakeup between two receives of one batch finds no memory; a callback calls
  `tick`.
- `tests/storage_writer_test.zig`: `SimIO` fails every tick during a start and
  a sync, under `LoanCheckingAllocator`. `src/storage/writer.zig`: signals
  during both waits.
- `src/io/dns_threadpool.zig`: a full queue and a stopped pool, for both kinds
  of lookup, with the testing allocator.
- `tests/epoll_network.zig`: a timer, a receive and a poll without memory, then
  again, on both epoll backends.
- `tests/io_backend_parity_test.zig`: a held `msync` with a resize on another
  worker, with a canceled resize, and with a larger mapping.
- `tests/restore_test.zig`, `src/daemon/file_owners.zig`: a deletion of the
  last run with an unusable torrent.

## Remaining

- After a backend failure the files of a start or a sync are never closed, and
  the state is freed only if the backend delivers the operations later. That is
  the safe side of a backend that no longer works.
- Nothing tests the panic of `writePiece` and `readPiece`, or `unmapFd` without
  memory for its place in the queue.
- `drainPool` of the epoll backends has the same shape as the old `RealIO`
  loop. Its dispatch functions cannot fail today, but their types still say
  that they can. `fireExpiredTimers` there was not reviewed.
- The `in_tick` assertion exists only in `RealIO`.
- This report is not linked from `AGENTS.md`, which this branch does not touch.
- No benchmark was run. The pool takes one more counter under a lock it holds
  already, and `tick` drains the pool once per pass instead of once per wakeup.
