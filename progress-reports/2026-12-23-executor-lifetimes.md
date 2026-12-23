# Tracker Executor I/O Lifetimes

## What Changed

On io_uring, `close(fd)` does not end a recv that is already waiting on the socket. The HTTP and UDP tracker executors assumed that it did.

- `RealIO.closeSocket` now cancels everything on the fd (`IORING_OP_ASYNC_CANCEL` by fd) before it closes it. Every waiting operation completes, normally with `error.OperationCanceled`. `io_interface.zig` states this as contract item 8, and `SimIO.closeSocket` delivers the same completions on a later tick.
- `HttpExecutor`: a finished request moves its slot to `.closing`. The slot, its `Completion` and its receive buffer are reused only after the last operation returns. Requests that fail before any I/O (bad URL, early DNS failure) now call `on_complete`.
- `UdpTrackerExecutor`: same rule. A timeout returns the slot and socket. A retransmit re-arms the recv if it ended, and is not sent before the socket is connected.
- `destroy` on both executors frees the memory after the last completion.
- Both executors join the DNS workers before they close the eventfd that the workers write to.
- Custom DNS: a query stays allocated until its socket and timer operations return.
- Metadata fetch: a socket whose creation finishes after the fetch ended is closed.

The rule: `on_complete` runs as soon as the result is known, because the kernel never holds the caller's buffer. Received bytes land in the slot's own `recv_tmp` and are copied only while the request is active. Everything the kernel can reach stays allocated until the last callback.

## What Was Learned

- The worst case was remote: a web seed that answered after the 30 s timeout made the daemon copy the reply into a freed piece buffer. The end-to-end test crashed on the old code.
- `shutdown` before `close` is not a general substitute for cancel. It does not wake a poll on an eventfd, and on a UDP socket it looks like an empty datagram.
- Cancel by fd needs Linux 5.19. Varuna already requires 6.6.
- SimIO hid the bug because its `closeSocket` completed the recv at once. Matching Linux broke only one test, which had expected the old error name.
- The epoll backends already ended waiting operations in `closeSocket`.
- Submission needs room for a linked pair or a cancel: with a ring smaller than the number of operations, `closeSocket` and arming used to fail with `SubmissionQueueFull`.

## Model

The `ol_http_fixed` and `ol_udp_fixed` configurations of the `OpLifecycle` TLA+ model match this design (wake on close, reuse after drain) and pass. A copy with a `socket` operation, which close cannot wake but which always finishes, also passes: 55 states for HTTP, 163 for UDP. The configurations for the old code still fail.

## Remaining Issues

- `kqueue_posix_io.zig` and `kqueue_mmap_io.zig` do not keep contract item 8. They need to remove the parked kevents and timers of an fd in `closeSocket`, `cancel` and the connect deadline, and complete those operations as canceled.
- `EventLoop.deinit` drains peer operations for at most 32 non-blocking ticks and then frees the peers. It does not count what is still in flight.
- Requests still queued when an executor is destroyed do not get `on_complete`.

## Key References

- `src/io/io_interface.zig:38` - contract items 7 and 8
- `src/io/real_io.zig:205` - `closeSocket`, `cancelAllOn`
- `src/io/sim_io.zig:1402` - `closeSocket`
- `src/io/http_executor.zig:417`, `:1312` - `destroy`, `completeSlot` to `releaseSlot`
- `src/tracker/udp_executor.zig:248`, `:912` - the same for UDP
- `src/io/dns_custom/query.zig:186` - deferred `destroy`
- `tests/executor_lifetime_test.zig` - behaviour tests, including the web seed
- `tests/io_backend_parity_test.zig` - `closeSocket` on every Linux backend
