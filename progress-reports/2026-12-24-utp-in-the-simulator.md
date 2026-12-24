# uTP in the Whole-Daemon Simulator

Half of the simulated daemons now use uTP, over links that lose, repeat and delay
packets. The simulated peers have their own uTP, written from BEP 29 without code
of the daemon (`src/sim/daemon/utp.zig`). `docs/whole-daemon-simulation.md` says
what it does.

## Bugs in the daemon, fixed

- **A peer could crash the daemon, over TCP too.** It sent all blocks of a bad piece
  and left before the hash was known. The daemon then read the address of a free
  slot (`src/io/peer_policy.zig:1230`).
- **Banned peers could connect over uTP** (`src/io/utp_handler.zig:600`). Only the
  TCP accept looked at the ban list.
- **No second try in plaintext over uTP** (`peerClosedUtp`, `src/io/utp_handler.zig:572`).
  With `encryption = "preferred"`, a peer without encryption was dialed with
  encryption again and again. Over TCP the daemon falls back.

Each has a test (`tests/peer_rules_test.zig`, `tests/utp_peer_test.zig`) and an entry
in `tests/mutants.zon`.

## Bugs that are open

- **Seed 438 on 9b0d935, `--only 0,1,10`: `wrong-content`.** The disk fails a sync. The
  torrent is deleted but its files stay, and it is added again. The recheck reads
  pages from memory that never reached the disk, and says that they are good. A
  recheck after a disk error already goes past the page cache
  (`bypass_page_cache`), but a new torrent does not know of the error. Doing it
  for every new torrent with files costs time in large libraries.
- **Seed 981 on 19e2550 plus the fix of the bad piece: `downloaded-again`.** The daemon
  asks for piece 0 again that it had before a restart. This happens without uTP.

## Mistakes in the simulator

- The model of a move was wrong when the daemon was killed after it accepted the
  move and the disk had failed: a later start may finish it (seed 124).
- The answer to an add read the sessions of a daemon that was ending (seed 158).

## What was learned

- With outgoing TCP on, varuna never dials over uTP. A peer that is reachable only
  over uTP is then never reached, unless it dials us.
- 12 of the first 60 seeds failed for one reason, the missing plaintext retry. No
  test had a uTP peer that speaks no encryption.

## Left

- The seeds have no encryption, and none of them downloads over uTP.
- A peer that answers MSE over uTP with garbage and stays is not tried in plaintext.
