# The Same Run on Every Machine

Of the simulator's seeds 1 to 150, 22 ran differently on aarch64 and x86_64. There were two causes.

- **A bug of the daemon.** `Lookup.getToken` (`src/dht/lookup.zig:241`) looped over the candidates by value and returned a slice of
  that copy. In Debug builds on aarch64 the next call had overwritten it, so every `announce_peer` had a wrong token and every node refused
  it: varuna found peers over the DHT, but nobody found it there. ReleaseSafe and ReleaseFast on both machines, and Debug on x86_64, happened
  to leave the bytes alone (60 seeds each, with the bug put back). The bug is as old as the DHT code.
- **The machine showed through.** The daemon read the real `/etc/resolv.conf`. With two name servers instead of one, a lookup that got no
  answer took longer. The simulator now has its own (`src/sim/daemon/hooks.zig:78`), with one to three servers by seed, hides the
  environment, and fails the run when the daemon opens any other real file through `fs_compat`.

The simulator did not see the bug because its DHT nodes gave a fixed token and never looked at what came back. They check it now, as real
nodes do, and fail the run (`bad-dht-token`).

## Learned

- `for (items) |x| return x.buffer[0..]` compiles without a warning. A search of `src/` and `tests/` for slices of loop copies, of
  parameters by value and of local arrays found no other case.
- The hash of a run held only the length of what was sent. It now holds the contents, so a wrong byte shows at once.
- No hashes are recorded for `test-sim-daemon`, because almost every change to the daemon changes them. `--hashes` on one machine and
  `--against FILE` on the other compare them (`src/sim/daemon/main.zig:144`); `--events` shows where two runs part.
- `adds_during_deletion` happened in 1 of 1000 seeds. A user now sometimes adds a torrent again right after deleting it with its files
  (`src/sim/daemon/scenario.zig:557`). `--pick` names the kinds of events that are still rare.

## Left

- Nothing answers DNS requests in the simulated world, so only failed lookups are covered.
- The search was by pattern, so a slice that escapes through a second function would not show.
