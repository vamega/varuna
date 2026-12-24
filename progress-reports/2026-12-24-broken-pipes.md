# A closed connection could end the daemon

## The problem

`test-restart-e2e` failed on macOS because the daemon ended with SIGPIPE. A send on a connection that the other side has closed raises this signal, and the default is to end the process. io_uring never raises it, so the normal Linux build is safe. The epoll backends and the kqueue backends call `sendto` and `sendmsg` without `MSG_NOSIGNAL`, so any peer or WebAPI client could end the daemon by hanging up at the wrong moment.

## The change

- Each epoll and kqueue backend ignores SIGPIPE when it is made (`ignoreBrokenPipes` in `src/runtime/posix_compat.zig`). The send then fails with `error.BrokenPipe`, as on io_uring.
- The test of `src/automation/test_binary.zig` no longer needs `/proc`.

## Tests

- `tests/io_backend_parity_test.zig`: a send to a peer that is gone does not end the process. It sets the signal back to its default first, because the Zig test program ignores it already. That is why no unit test saw this before.
- Two entries in `tests/mutants.zon`, one for each epoll backend. A mutant for kqueue would need macOS.

## What was learned

`verify -- --full` runs only one plain transfer with the epoll backends (`test-swarm-backends`). Tests in which peers and clients leave run with io_uring only. macOS runs them with kqueue, and so found a bug of both.

## Left

Run `test-restart-e2e` with an epoll backend in `verify -- --full`. `auto` falls back to `epoll_posix` where io_uring is blocked, so users get it without asking.
