# Bug audit sweep: persistence, OOM, epoll guards, and simulator follow-ups

A sweep of the remaining audit findings found four independent defects in the
daemon and two model gaps in the whole-daemon simulator. Each fix has a
regression test or a replayable simulator seed, and every testable fix has a
mutant in `tests/mutants.zon`.

## What changed and why

- **DHT IPv6 persistence (`src/dht/persistence.zig:265`).** `formatAddress`
  still formatted IPv6 nodes through `Ip6Address.format`, which returns a
  bracketed address with a `:0` port (`[2001:db8::]:0`). `loadNodes` parses the
  stored text with `Ip6Address.parse`, which rejects that form, so every
  persisted IPv6 node was dropped on the next start. Format the bare canonical
  address through `Ip6Address.Unresolved` instead. The format test now expects
  the bare form, and a new in-memory SQLite round-trip test covers compressed
  and full IPv6 addresses.
- **OOM safety in `MerkleCache` and `BanList` (`src/torrent/merkle_cache.zig:126`,
  `src/net/ban_list.zig:243`).**
  - `MerkleCache.finishJob` removed the job from `jobs` before allocating the
    result slice. An `OutOfMemory` left the job gone while its waiting requests
    stayed orphaned in `pending_requests`. It now counts and allocates the
    result slice before touching either list; the regression test fails the
    allocation and then confirms a later finish still delivers both requests.
  - `BanList.clearSource` built an allocated list of keys first and skipped
    keys when allocation failed (`catch continue`), silently keeping bans that
    were meant to be removed. It now scans and removes one match at a time
    without allocating, so an exhausted allocator cannot leave stale bans.
    The regression test runs `clearSource` under a `FailingAllocator`.
- **Epoll re-entrancy guards (`src/io/epoll_posix_io.zig:424`,
  `src/io/epoll_mmap_io.zig:401`).** `tick` forwards a batch from its stack, so
  a callback that calls `tick` again would clobber that batch. Both epoll
  backends now assert `!self.in_tick` and clear it with `defer`, matching
  `RealIO`. The pool and mmap drain helpers no longer return errors they never
  produce. `tests/epoll_network.zig` adds a forked child test that expects the
  panic on both backends; its callback receives a proper `*IO` holder through
  userdata so the guard is checked on the live backend.
  `tests/mutants-caught-by.tsv` records the two epoll mutants against
  `tests.all`.
- **Whole-daemon simulator (`src/sim/daemon/scenario.zig`,
  `src/sim/daemon/daemon.zig`).**
  - A kill or stop while the API client still had queued or unanswered
    requests could leave the model expecting a resume the daemon never saw.
    `Entry.resumed_at` is now updated only when the resume API call answers;
    `change(.resume)` saves the previous value in `resumed_before`, and
    `stopped()` restores it for entries marked unsure. This keeps the disk-error
    grace from assuming an undelivered (or unsaved) resume.
  - Queue movement counts are now refreshed from event-level evidence: after
    every daemon main-loop pass, the simulator hashes each session's slot
    contribution (presence, completion, busy/error/force-start class) and the
    queue limits, and calls `forgetFlips` when that changes. A torrent that
    finishes or fails between two 5-second polls no longer makes another
    torrent look like it flapped in and out of the queue.
  - Seeds 1342 and 2024, the two previously open replays, are now in the fixed
    `test-sim-daemon` seed list in `build.zig`.

## What was learned

- IPv6 formatting bugs can hide in both directions: an `Ip6Address` formatted
  with its port cannot be parsed back by `Ip6Address.parse`, even though the
  string looks valid to a human. Round-trip tests catch this where substring
  checks do not.
- A function that mutates two owned lists and then allocates can leave them
  inconsistent on OOM. Allocate the result before either mutation.
- The simulator's poll-based model missed real slot-availability transitions
  between polls. Observing the daemon after each main-loop pass distinguishes
  legitimate completion/busy transitions from queue-policy flaps without
  weakening the `queue-flaps` check.
- `ConnectOp.deadline_ns` is now implemented and maps expired connects to
  `ConnectionTimedOut` in `RealIO`, both epoll backends, kqueue, and SimIO, so
  the old STATUS.md warning is stale. Completion seeding in
  `TorrentSession.checkSeedTransition` and `integrateSeedIntoEventLoop` also
  no longer waits for a full recheck.

## Verification

- Five new mutants added to `tests/mutants.zon` for the DHT IPv6 format, the
  `MerkleCache` allocation order, `BanList.clearSource` OOM behavior, and both
  epoll re-entrant `tick` guards. All five were caught by their new tests.
- Focused tests passed: `DhtPersistence` IPv6 tests, `MerkleCache.finishJob`,
  `BanList.clearSource`, and both epoll re-entrant tick tests.
- `zig build check-all -Dio=epoll_posix` and `-Dio=epoll_mmap` passed.
- `zig build test-sim-daemon` passed all 29 fixed seeds, including seeds 1342
  and 2024; a multi-seed run (`--seeds 1..150 --minutes 3`) passed.
- `zig fmt --check build.zig build src tests` and `zig build verify` passed.
