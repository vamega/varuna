# `std.Io`, zio and Marionette: What Are varuna's Options?

2026-12-23. Code read: varuna `f7e7e63`, Zig 0.17.1 (and Zig master of today), Marionette `d0e76df` (v0.13.0), zio `15801c1` (after v0.20.1). Our reference copy of zio is `4edd015` from April (v0.9.0) and too old to judge by.
Marks: **[code]** read in source, **[run]** measured here, **[infer]** my judgement.

## Short Answer

**Recommendation: stay on our own IO contract. Do not migrate now.** Take ideas from Marionette, correct two outdated reasons in our docs, and look again when one of the events at the end happens.

**1. Can Marionette replace SimIO?** No, although it is good work and more than a toy.
It simulates programs written against `std.Io`, Zig's standard IO interface. Our daemon is not, so today it could test none of the daemon's IO.
After a migration it could replace much of the simulated disk, network and clock. It would not replace what found most of our memory bugs: it does not track the memory that a running operation has borrowed. I freed a buffer during a read in Marionette: the simulator said nothing, and only Zig's memory allocator reported it, at program exit **[run]**. SimIO stops at the free and names the operation.
It would not replace the whole-daemon simulator either: that one's trackers, seeds, API users and promises are about BitTorrent, and we would have to keep them.

**2. What about fallocate and the rest?** `std.Io` is a fixed list of 106 functions. A backend such as zio *cannot* add one; only the Zig project can. So a missing operation goes *beside* the interface:
- in zio's own API (zio has an open request for fallocate, [#799](https://github.com/lalinsky/zio/issues/799), not done), or
- as a direct system call on the file descriptor, on a helper thread.

Either way, code that calls it is tied to that backend, and Marionette does not simulate it. We would write a simulation switch for each, as `posix_compat.sim` does today. So "only the standard interface" is not reachable for us; a hybrid is.

**3. What is possible?**
- *Standard library's own backends:* no. The io_uring one does not compile in 0.17.1 **[run]** and has no TCP, not even on master **[code]**. The other one uses threads and ordinary system calls, against our main rule.
- *`std.Io` on zio:* technically possible now. zio is real and active. It means rewriting about 21,000 lines of callback code as tasks, to get back what we have.
- *Fork:* only makes sense for small patches to zio, sent upstream. Forking Zig's `std` is a bad trade.
- *Hybrid:* the sound way, if we ever want this style: offer `std.Io` *on top of our loop*, for one new component. SimIO and WorldIO then keep working underneath.

**Does this change earlier decisions?** Not the conclusion, but some reasons in `docs/io-abstraction-plan.md:20-33`:
- "None provides simulation" was true and is no longer.
- "256 KB to 8 MB per fiber" is address space, not memory. I measured about 9 KB per idle task in zio, and more only as deep as the task has ever used its stack **[run]**. Memory alone is no longer a reason against it.
- What still holds: missing operations, the cost of the rewrite, and checks we would lose.

## Terms

- **io_uring:** Linux interface. We put requests in a queue and collect results later, without blocking.
- **Completion and callback (ours):** the caller owns a small record for each request; the loop calls a function when it is done. One thread, no waiting code.
- **`std.Io`:** a table of functions passed around like an allocator. `read()` looks as if it waits.
- **Task / fiber (stackful coroutine):** what makes that possible without one thread each. Every task has its own stack and is parked while it waits.
- **Backend:** what is behind the table: threads, zio, or a simulator.
- **Vtable:** the table of function pointers.

## The Options

Effort is **[infer]**, in focused work by someone who knows the code. Base: 20 production files import the contract (about 19,000 lines without backend parts; 59 callbacks), 59 other files use SimIO.

| Option | Gain | Loss | Effort, step by step? | Risk |
|---|---|---|---|---|
| **(a) `std.Io` on std's backends** | No dependency; Marionette fits | Evented: no TCP. Threaded: a thread per waiting task, all system calls outside io_uring, connect with a timeout panics (`Threaded.zig:12515`) | Not possible for the daemon | Blocked |
| **(b) `std.Io` on zio** | Linear code; three memory bug classes gone; no backends of our own (about 9,700 lines); Marionette for parts | Direct control of operations; SimIO's memory checks; multishot accept; one large 0.x dependency at the core | 20 files, 20,000+ lines rewritten, most tests redone. Months. Steps need two loops in one process | High |
| **(c) Fork zio** | As (b), plus fallocate and socket options where we want them | As (b), and 2,091 commits in 15 months to follow | As (b), plus steady merging | High. Prefer small upstream patches |
| **(c') Fork `std`** | The interface has what we want | Leaves "stable Zig only"; every upgrade is a merge; other backends lack our functions too | As (b) plus the fork | Highest |
| **(d1) `std.Io` on our loop**, for new or isolated parts | Linear code where it helps; SimIO, WorldIO, contract and rule unchanged; std-based libraries usable | We own fibers and an adapter for the 25 or so functions used | 1,500 to 2,500 new lines, then one component at a time. Weeks | Medium, reversible |
| **(d2) Our contract on `zio.ev`** (zio's callback layer) | Same shape as ours. Could retire real, epoll and kqueue backends and the pool | Splice, multishot, full statx, fallocate, our `closeSocket` promise: each needs a patch or workaround | Adapter of about 1,000 lines **[infer]**, no change in the users. Weeks | Medium. The best option *if* backend upkeep becomes the pain |
| **(e) Stay** | Tested code; all checks; no dependency | We keep 15,200 lines of IO code, and callback style | None | Low |

An adapter that offers *our contract on `std.Io`* is not worth building: `std.Io` can start only seven kinds of operation without a task, so connect, timers, file reads at an offset and fsync would each need a task. We would pay for both designs.

**What could be deleted under (b)?** `real_io`, both `epoll_*`, both `kqueue_*` with waiters, and `posix_file_pool`: 9,746 lines. `sim_io` and `kernel_loans` (3,977) only if we give up their checks. The daemon simulator (`src/sim/daemon/`, about 4,700) would stay, with a new lower half.

## Operation Table

"Direct" = one call. "Beside" = not in the interface, use the descriptor and a system call. "Pool" = zio runs a blocking call on its helper threads, as we do for some of these.
zio has two faces: its `std.Io` table (limited like the std column) and its own API `zio.ev`, shown here.

| Our operation | `std.Io` 0.17.1 | `zio.ev` | Marionette (behind `std.Io`) |
|---|---|---|---|
| recv, send | Direct, batchable | Direct | Yes; short transfers come from its TCP windows |
| recvmsg, sendmsg | As `net_receive`/`net_send`, batchable. Control data fields exist (we send none today) | Direct, also many at once | UDP is "experimental in 0.13" and off by default. Control data refused |
| accept | Direct, needs a task | Direct | Yes |
| accept, multishot | Missing | Missing, open [#260](https://github.com/lalinsky/zio/issues/260) | Missing |
| connect with deadline | Option exists. Threaded panics on it | In its runtime API; at `ev` level combine with a timer | Yes |
| socket, bind, listen as steps | Missing: one combined call | Direct | Combined only |
| setsockopt | **Missing** ([zig #35939](https://codeberg.org/ziglang/zig/issues/35939)) | Beside; helpers for some options | Missing |
| `SO_BINDTODEVICE` | **Missing.** Must be set *between* socket and connect, and connect creates the socket itself. So connect must leave the interface too | Beside, works because steps are separate | Missing |
| dual-stack listen (`V6ONLY=0`) | Missing for listen, only for bind | Beside | Families are separate |
| read, write at an offset | Direct, needs a task; not batchable | Direct | Yes; completes before the call returns, may advance time |
| fsync | Direct | Direct | Yes, with loss at a power cut. No setting to make fsync itself fail |
| fdatasync | **Missing**; full fsync only | Direct (`only_data`) | Missing |
| **fallocate** | **Missing** | **Missing**, open #799; possible as pool work | Missing |
| truncate | Direct | Direct | Yes, also "disk full" |
| openat, mkdirat, unlinkat, close | Direct | Direct | Yes |
| renameat with flags | Two forms: replace, keep | The same two | Yes |
| statx | Direct, but no owner, block count or device number. `move_job.zig:905` needs the owner, `disk_space.zig:44-61` the rest | Same gaps | Same |
| getdents | Direct (`Dir.Reader`) | Pool | Yes |
| fchown, fchmod | Direct | Pool | chmod yes, chown refused |
| copy session (splice) | Missing. `fileWriteFilePositional` is similar; zio answers "unimplemented" to it | Missing for file to file | Missing |
| timeout | `sleep` in a task, or a time limit on an operation | Direct | Yes |
| poll on a descriptor | Missing | Direct | Missing |
| cancel one operation | Cancel its task. A batch can only be cancelled as a whole | Direct | Tasks |
| `closeSocket` ends everything on it | Not promised | Not promised | Its own waiters do end |
| registered buffers | Missing | Missing | Missing. We do not use them either: `FixedBufferPool` (`ring.zig:11`) has no caller except its test |
| linking or batching requests | Hidden in the backend | Batched per loop pass; no public linking | None |

## Evidence

### Zig 0.17.1's `std.Io`

Paths under `lib/std/`. The interface is `Io.zig` (`VTable`).

- **`Io.Threaded`** (20,073 lines) is the working default. Every waiting task holds a thread; file calls are ordinary system calls (fsync at `Threaded.zig:8928`), batches use `poll` (`:2831`). Our shims already use it (`src/runtime/fs_compat.zig:19`), as do the tools. That is a good use and should stay.
- **`Io.Evented`** is `Io/Uring.zig` on Linux (6,177 lines).
  - It does not compile in 0.17.1 **[run]**: `Uring.zig:2405` names an operation `net_accept` that `Io.Operation` does not have. This confirms our note of yesterday.
  - TCP functions are stubs that fail (`:774-786`), `net_write` panics (`:2121`), sending and reading return `NetworkDown` (`:2112`, `:2118`). Bind and UDP receive exist.
  - Files are real: read, write, `FSYNC` (`:3786`), `FTRUNCATE` (`:3844`). But I could not run any of it.
  - Each task reserves 60 MB of address space (`:256`), and only by this constant.
  - Zig master today: compiles by our note, same network stubs. [#31723](https://codeberg.org/ziglang/zig/issues/31723), "no networking support", is open since March, without a milestone.
- **Operations without a task do exist:** `Io.Batch` (`Io.zig:578`). You fill slots, wait, and collect what finished. It covers seven kinds in 0.17.1 (streaming file read and write, ioctl, network receive, send, read, write) and eight on master (accept). No connect, no timer, no file offsets, no fsync. It is closest to our model and worth watching.
- **Even std has our kind of bug here:** [#36897](https://codeberg.org/ziglang/zig/issues/36897), `operateTimeout` returns at a timeout while its operation still runs and later writes to a dead stack frame. The code in 0.17.1 still has no cancel there.
- **Fibers in std have open bugs on x86_64:** [#38057](https://codeberg.org/ziglang/zig/issues/38057) (crash in ReleaseSmall) and [#37728](https://codeberg.org/ziglang/zig/issues/37728) (registers, also named for aarch64). Marionette uses these fibers (`src/fiber.zig:12`). zio has its own.
- **[#38100](https://codeberg.org/ziglang/zig/issues/38100), "Add `std.Io.Simulated`"**, was opened two days ago. Zig's lead answered "This is open for contribution"; milestone "Post-1.0". No code yet.

### zio

- One main author plus helpers, 2,091 commits since September 2025, 724 stars, MIT licence, Zig 0.17, aarch64 and x86_64.
- Layers can be used alone: `zio.ev` (callbacks), `zio.coro` (only fibers), `zio.Runtime` (all). `ev` has caller-owned records, callbacks and "rearm", so it is nearly our contract (`src/ev/completion.zig:255-340`).
- Uses io_uring for network, open, read, write, sync, truncate, rename and stat. Permissions, owner and directory lists go to a thread pool (`src/ev/backends/linux/io_uring.zig:962-1131`), much like ours.
- A batch allocates memory for each operation (`src/io.zig:931`). Our contract never does.
- It sometimes calls `accept` directly on the loop thread as a shortcut (`io_uring.zig:661-672`).
- The changelog shows a careful project with real concurrency bugs still being fixed. Breaking changes are normal: it is 0.x.

### Marionette

Size: 45,445 lines in `src/` and 67,672 in all, with about 830 tests; 8 months, 798 commits, 794 of them by one person under two names. MIT, 110 stars, calls itself alpha. Zig 0.17.

| README claim | What the code shows |
|---|---|
| Subset of `std.Io` | True and broad: about 75 of 106 functions are real (`src/io/backend.zig:1557`). Missing: memory maps, links, socket pairs, interface names, sending files. Many refusals are recorded as "unmodeled" instead of pretending to work, which is a good idea |
| Deterministic, replay by seed | True. Every run is executed twice and the traces must match. Failures can be reduced |
| Disk crashes | Stronger than ours in detail: torn sectors, order, file names that need a directory sync, a sweep over all crash points |
| TCP | Much more realistic than SimIO: handshake, windows, retransmission |
| Tasks, deadlocks, cancellation | True, tasks on one thread. **No real threads**: `std.Thread` is forbidden in tested code. Ours has hashing and SQLite threads, and WorldIO does run them in turns |
| Memory | Only failing allocations. Nothing about borrowed buffers |
| Found real bugs | Several, named and linked: two in an HTTP library, fixed upstream, others in a small database |

How hostile is it? An operation runs only when it is ready, in one go and in the order of submission (`src/io/batch.zig:79-106`); a batch cancel does nothing, because nothing is ever half done (`:183`). So its kernel is tidier than SimIO's `Hostility` (`sim_io.zig`): no late writes into a buffer, no cancel that loses a race, no reused descriptor numbers, no failed submit. For blocking-style code this matters less, since the buffer lives on the waiting task's stack.

**A trap:** its files and sockets are invented numbers from 1000 up. A direct `fallocate` on one fails, or hits a real file with that number. So "beside the interface" always needs a simulation switch.

### Measurements (this machine: aarch64, Linux 6.18)

The programs (`exp1` to `exp3`) were throwaway and are not in the repository.

1. **std's io_uring backend:** compile error, as above.
2. **5,000 zio tasks, each waiting in a `std.Io` network read**, one loop, safe build:

| Deepest stack the task ever used | Memory per task | Page tables per task |
|---|---|---|
| almost none | 4.4 KB | 4 KB |
| 16 KB | 20.8 KB | 4 KB |
| 64 KB | 70.0 KB | 4 KB |

   Starting and waking all 5,000 took under 0.3 s, of which 0.2 s was a deliberate wait. Each task makes two memory mappings; Linux's usual limit of 65,530 allows about 32,000 tasks. Memory stays at the task's deepest point while it lives. For our limit of 4,096 peers (default 500) and 64 KB, that is about 290 MB with one task per peer and double with separate readers and writers **[infer]**. At 16 KB it is about 100 MB.
3. **Freed during a read, in Marionette:** the late data went into freed memory, `checkResources` had no complaint. Zig's debug allocator panicked at exit with "write after free". If the memory is a reused slot in an array, as in our peer table, no allocator can see it **[infer]**.

Not measured: throughput. I did not find it decisive, because the other reasons already are.

## What a Change of Shape Means for Us

- **State machines** become straight code: connect, handshake, then a loop. That is a real gain for peers, HTTP and metadata fetch. A peer needs at least two tasks (read and write at once), plus timeouts.
- **Ordering:** today nothing else runs between two lines of a callback. A task can be parked at *every* IO call, so a peer or torrent may be gone when it continues. Pointers into `peers[]` across a call become the new hazard.
- **Stack:** our rule of bounded stacks (`STYLE.md`) becomes important instead of tidy. zio grows stacks by a signal handler; C code such as SQLite and BoringSSL would need care or its own threads.
- **Cancellation:** much cleaner in structure (cancel waits until the task has ended), but every function must pass `error.Canceled` on.
- **Debugging:** better source flow; worse in tools, as `gdb` and `perf` do not show parked tasks.
- **The io_uring rule:** kept in spirit by zio, but we could no longer prove it from our own code. std's direction is the opposite: [#36676](https://codeberg.org/ziglang/zig/issues/36676) asks to use *fewer* io_uring calls.

### Bugs from `docs/whole-daemon-simulation.md`

| | Which |
|---|---|
| **Gone by design** (waiting code; not for `Batch`) | "Send buffers and API answers freed while the kernel sends them"; checks `completion-reused`, `completion-overwritten`, `rearm-after-submit`; `freed-in-flight` when buffer and call are in one task |
| **Less likely** | Slots lost after timeouts; B11 (magnet deleted); B4 (hang on delete or exit), if cancel is used well |
| **Unchanged** | Most: B1 to B3, B5 to B10, B12, mixed torrents, recheck undoing a download, choking peers, 91 times the download, flapping queues, lost settings |
| **New** | State changed while parked; swallowed cancel; deadlock between tasks; tasks nobody waits for; stack overflow; bytes lost when a read is cancelled |

So the change removes a class that SimIO and WorldIO already catch well, and leaves the logic bugs that cost us most.

**Seeded bugs:** of 157 in `tests/mutants.zon`, 4 are in our real backends and go with them. The rest sit in code that would be rewritten, so most must be written anew, and we would lose the proof that our tests can fail exactly while everything moves.

## What I Would Do Instead

In order of value, all small and independent. None is needed soon.

1. Correct `docs/io-abstraction-plan.md:20-33` and link it from `STATUS.md:32`, which gives no reason today.
2. Borrow from Marionette, as ideas or MIT code: names that need a directory sync and torn sectors for our disk; a sweep over every crash point; "unmodeled" records.
3. If a new, separate component would be clearer as straight code, try **(d1)** on it. An experiment with `zio.coro` on SimIO and RealIO already worked (`docs/io-abstraction-plan.md:41`). Good first candidate: the HTTP tracker client; a poor one: peers. The RPC server is harder than it looks, since its handlers touch the state of the main loop.
4. Remove the unused `FixedBufferPool`.
5. Marionette fits a *new* tool or library already written on `std.Io`, today.

## What Would Change This Recommendation

| Fact | How to notice |
|---|---|
| std's io_uring backend gets TCP and is no longer experimental | [#31723](https://codeberg.org/ziglang/zig/issues/31723) closes; each Zig upgrade: `grep Unavailable lib/std/Io/Uring.zig` and compile `exp1` |
| `Io.Batch` gains connect, timers, file offsets and sync. Then our model fits `std.Io` without tasks | `Operation` in `lib/std/Io.zig` at each upgrade |
| `std.Io` gains socket options, a data-only sync and preallocation | #35939, and the same file |
| An official simulator appears, or Marionette reaches 1.0 with borrowed-memory checks | #38100; Marionette releases |
| zio finishes #799 and #260, and reaches 1.0 | Its changelog |
| Our backends cost us more than features do | Commits per month in `src/io/*_io.zig`. Then consider (d2) |
| We want a large library that needs `std.Io` (HTTP/2, TLS) | Then (d1) pays for itself |

Three or more of the first five together would justify a trial with one component.

## Not Verified

- Whether std's io_uring file operations work: nothing compiled, so read only.
- That Zig master compiles: taken from our note of yesterday; I only read its source.
- Throughput and latency of tasks against callbacks. No comparison exists for our load.
- zio's and Marionette's test suites: not run. Marionette's found bugs: read from its records, not repeated.
- zio on x86_64, and its behaviour under a full memory limit.
- All effort numbers. They come from file sizes and the shape of the code, not from a trial.
- Zig's 0.17 release notes do not mention the state of `Evented`; "experimental" is my reading of stubs, panics and open issues.
