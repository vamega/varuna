# Finish asynchronous memory ownership handoff

The safety branch was merged into an isolated worktree and reconciled with the recheck fix already on main. Torrent removal scans the fixed peer slots so an incomplete allocation-backed membership index cannot leave a peer using a discarded piece. Displaced seed cache buffers link through their existing wrappers until queued sends release them. See `src/io/event_loop.zig:1268` and `src/io/seed_handler.zig:55`. The two focused mutations were caught.

The four remaining audit findings were reproduced or resolved. A failed backend tick can leave a socket opening or startup wait in flight. Those waits now own their completions on the heap and release themselves after the terminal callback. An abandoned socket opening closes any descriptor it receives. The simulator can inject a tick failure before completion. See `src/io/bound_socket.zig:334`, `src/io/event_loop.zig:2005,2043`, and `src/io/sim_io.zig:1224`.

The simulator now tracks every borrowed iovec. Eight regions remain inline and a long vectored operation allocates overflow storage only for extra regions. Its test lends twelve payload regions and checks every region through release. See `src/io/kernel_loans.zig:89,153,268`. The overflow allocation applies to simulation only.

Torrent removal and cache displacement no longer append to dynamic arrays. Synchronous listener and probe waits now allocate one small owner each, outside steady transfers. Simulated loans gain two list headers per live operation, and payloads beyond eight regions allocate overflow storage. These are safety and lifecycle changes. Throughput was not timed during this pass because host load exceeded 80 while verification ran.

A rejected persistence ticket can no longer appear saved if the writer cannot extend its rejection list. Status fails closed from the first unrecorded rejection, while the total rejected count remains accurate. Subsequent genuinely saved tickets may be reported rejected in this rare state. See `src/storage/torrent_store_writer.zig:57,116,243,258`.

Shutdown now refuses to free buffers when the backend cannot retire pending I/O. It checks the initial drain, later file-pool changes, and logging writes or control operations. A persistent injected tick error demonstrates the initial drain failure. This can terminate the process if the kernel remains unable to complete or cancel operations. That is preferable to freeing buffers it may still access. See `src/io/event_loop.zig:830,840,996` and `src/io/log_output.zig:279,304,535`.

An abandoned wait whose backend never delivers a terminal completion retains its small heap owner. There is no safe point to free a kernel-borrowed completion in that state. The shutdown guard terminates rather than freeing outstanding buffer owners.

Focused tests passed for each path. Mutation checks and full verification are recorded separately after completion. The handoff's older DNS experiment branches are outside this safety work and were not merged.
