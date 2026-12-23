# c-ares Callback Lifetime

## What Changed

`resolveWithCares` gave c-ares a pointer to a stack-local result. When the lookup timed out, the query stayed on the channel. The callback ran later and wrote into the dead stack frame.

- Two events run that callback: `ares_destroy` in `deinit`, and a later lookup that reads the late reply or c-ares' own timeout. `resolveOnce` reached the first one on every timeout.
- Timing did not matter. c-ares waits 5 s for its first try and then retries, so the query is still pending when the 5 s lookup returns.
- Each lookup now shares a heap-allocated `Request` with the callback. Whichever side finishes last frees it.
- The same rule covers the other early returns after the query starts: `epoll_create1` and `epoll_wait` errors, and the "no sockets" path.

`ares_cancel` was not used because it ends every query on the channel, including other lookups. A channel per lookup would also be safe, but it would read the system DNS configuration again on each cache miss.

## What Was Learned

- The tests run a lookup on a stack they own, fill that stack with a pattern after the thread exits, and then look for changed bytes. This makes a write to a dead frame visible without relying on a crash.
- With the dead stack made inaccessible instead, the old code crashed in `caresAddrInfoCallback`, called from `ares_destroy`.
- c-ares copies the host name and the hints, so they may stay on the stack. The `bind_device` cell is freed after `ares_destroy`, which is the right order.
- Each HTTP or UDP tracker executor has its own channel and uses it only from the event-loop thread.

## Remaining Issues

None of these were reproduced; they come from reading the code.

- `resolveAsync` in the c-ares backend blocks the event loop for up to 5 s, and it uses epoll instead of `io_uring`.
- If two threads did share a resolver, one could process the other's reply without waking it. The other lookup would then finish only when its wait expires.
- The c-ares `init` leaks the channel if allocating the `bind_device` cell fails.
- Thread-pool backend: both executors close `dns_event_fd` before the resolver joins its workers. A worker that finishes in between writes to a closed, possibly reused, descriptor.
- Custom backend: `Query.start` arms its total timeout before `openSocket`. If `openSocket` fails, `ResolveJob.start` frees the query while the timer still points to it.
- Custom backend: finished jobs are freed on the next executor tick without checking that their cancelled timers have completed.

## Key References

- `src/io/dns_cares.zig:170` - `Request`
- `src/io/dns_cares.zig:541` - `releaseRequest`
- `src/io/dns_cares.zig:564` - callback for an abandoned lookup
- `src/io/dns_cares.zig:1004` - lifetime tests, run with `zig build test-dns-cares -Ddns=c_ares`
- `src/io/http_executor.zig:456`, `src/tracker/udp_executor.zig:287` - event descriptor closed early
- `src/io/dns_custom/query.zig:216`, `src/io/dns_custom/resolver.zig:156` - query freed with its timer armed
