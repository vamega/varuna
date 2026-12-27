# Keep a WebAPI slot until the kernel is done with it

When an interface disappeared, the WebAPI closed its connections and reset
their slots at once. A receive, send or pause could still be in flight, so the
kernel wrote into freed memory, a callback that ran inside `closeSocket` closed
the descriptor again, and the lost completion kept shutdown waiting for ever.

## What changed

- A slot is `free`, `open` or `closing`. `closeClient` forgets the descriptor
  before it closes it, and cancels a pause. The last callback frees the buffers
  and the slot. A closing slot takes no new connection
  (`src/rpc/server.zig:631,768,781,799`).
- Shutdown uses the same path, and asks again for a cancel that the backend had
  no room for (`src/rpc/server.zig:247`).
- The wait for `listen` is on the heap. If a tick fails, its callback frees it.
  It was on the stack of a function that had returned (`src/rpc/server.zig:152`).
- A reply whose header finds no memory frees its body and closes the
  connection. Its `errdefer`s were in a function that returns `void`, so they
  never ran (`src/rpc/server.zig:660`).
- `TieredArena` counts what the slab really holds. It gave back the bytes of a
  shrunk inner allocation, which the slab keeps until the reset, and it did not
  count padding. Both let an arena pass its cap
  (`src/rpc/scratch.zig:235,276`).

## What was learned

- `errdefer` in a function without an error union compiles and does nothing.
- On `SimIO` a pause that is not canceled hangs `deinit`, because `tick` does
  not move the clock. On a real backend it only delays the shutdown.

## Tests

`tests/rpc_server_sim_test.zig:141` loses the interface while a connection is
idle, sends, uploads or pauses, with callbacks inside `closeSocket` and without.
Each case failed before the change. Ten mutants cover the four fixes.

## Remaining

While all 64 slots are open or closing, new connections are refused, as before.
No benchmark was run: a request does the same submits and allocations as before.
