# Hostile SimIO

## What Changed

`SimIO` used to be kinder than a kernel: operations ended in order, at once, in full, and nobody noticed when a buffer was freed too early. Now the seed decides how it misbehaves, within the contract.

- **Hostility.** Completions are held back and reordered. Data arrives just before the callback. Transfers are short. A cancel can lose. Callbacks run inside `closeSocket`, `cancel` and `connect`. Descriptor numbers are reused, lowest first. `.standard` is the default and never prevents progress; `.severe` also fails submissions and operations and loses datagrams.
- **Enforcement.** `src/io/kernel_loans.zig` tracks all memory that an operation borrows. SimIO panics, and names the operation, when a completion is reset, a buffer is changed or freed, a descriptor is closed with work in flight or used after its close. Receive buffers hold junk until the callback. `LoanCheckingAllocator` refuses to free lent memory. `checkAllReturned` finds what was never given back. None of this can be switched off.
- **Contract.** `src/io/io_interface.zig` items 9 to 16 say what was open before. `tests/io_random_test.zig` checks them with the same random operations on SimIO, io_uring and both epoll backends, and fails if a real backend does something that SimIO never does.
- **Simulations.** `tests/sim_executors_test.zig` uses the HTTP and UDP executors, DNS queries, metadata fetches and event loop peers in an ordinary way, with random timing.

## Bugs Fixed

- Peers: a send buffer was freed in flight; short handshakes were never finished; two messages could mix on one stream; a download could stall when a prefetching peer delivered the last block.
- `EventLoop.deinit` freed peers while operations were running. With `epoll_posix` a pool worker then read a freed socket option and crashed with EFAULT.
- Blocking-op pool: a queued operation could run after its descriptor was closed, or on another file with the same number. `closeFd` now ends queued operations and waits for running ones. The list of results could also overflow.
- epoll: a descriptor was used after a callback had closed it; `WouldBlock` was delivered as a result; connect deadlines were ignored. io_uring reported a deadline as a cancel.
- UDP tracker: a packet was overwritten while it was being sent. DNS: a query failed when it moved to the next server.

## Measurement On Old Code

SimIO was copied onto `eb22e9f`. "Existing" means the simulations of that commit; they did not reach these four places, so the general ones were added.

| Known bug | Existing | New general simulation |
|---|---|---|
| HTTP slot reused after a timeout | not reached | 12 of 30 seeds; the others hit a neighbouring lifetime bug first |
| DNS query freed with completions pending | not reached | 15 of 30 seeds; the others hit another misuse first |
| Metadata sockets never closed | not reached | 22 of 30 seeds |
| UDP slots lost after a timeout | not reached | not found |

The UDP executor was right by the contract. The bug was in `RealIO.closeSocket`, which did not end a recv, so no simulation on SimIO can show it. The random contract test does: with the cancel removed from today's `RealIO` it fails at seed 3.

The existing simulations did find the peer bugs above.

## What Was Learned

- A simulator that is more exact than the contract hides bugs. One that is stricter than the kernel wastes time: a stale page cache after a failed fsync looked like a daemon bug, until it turned out that the daemon drops the cache with a system call that SimIO does not see. Tests now call `SimIO.dropPageCache`.
- Panics on the first broken rule hide later bugs. Fix the first one and run again.

## Remaining Issues

- `src/rpc/server.zig` `apiAcceptComplete` returns `.rearm` for every error, also after its listener was canceled. `submitRecv` there resets a completion that may be in flight. Found by reading.
- When `RealIO` cannot submit a rearmed operation, the operation is lost without a callback.
- If a message cannot be queued after RC4 encrypted it, the stream is out of step with the peer.
- The mmap backends can use a file after `closeSocket` when its mapping was still being set up.
- kqueue was only compiled, not run.

## Commands

- `zig build test-sim-executors -Dsim-seeds=N -Dsim-first-seed=N`: many seeds; `zig build test` runs 10.
- `zig build test-io-random`, `zig build test-io-parity`, `zig build test-sim-hostility`

## Key References

- `src/io/sim_io.zig` - `Hostility`, `closeSocket`, `checkAllReturned`
- `src/io/kernel_loans.zig` - borrowed memory
- `src/io/posix_file_pool.zig` - `closeFd`
- `src/io/event_loop.zig` - `drainRemainingCqes`
