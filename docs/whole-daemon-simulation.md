# Whole-Daemon Simulation

One to three complete varuna daemons run in one process, in a world that is
simulated: clock, network, disks, trackers, other BitTorrent clients and API
users. A seed decides everything. The same seed gives the same run, on aarch64
and on x86_64.

The code is in `src/sim/daemon/`. `SimIO` and its tests check one component
under a hostile IO backend. This simulator checks what the components do
together, and above all that good things still happen after trouble.

## Use

| Command | What it does |
|---|---|
| `zig build test-sim-daemon` | 25 short seeds, each twice. Part of `zig build test` |
| `zig build verify -- --full` | Also runs seeds 1 to 150, for a minute at most |
| `zig build sim-daemon-long` | New seeds for 10 minutes; `-- --minutes N` changes that |
| `zig build sim-daemon -- --seed 42` | One run, with a report at the end |
| `zig build sim-daemon -- --shrink 42` | Leaves out operations while the same check fails, then prints the short command |
| `zig build sim-daemon -- --seed 42 --only 3,5 --verbose` | A short run with everything that happens |
| `zig build sim-daemon -- --seeds 1..400 --pick` | Names few short seeds in which every kind of event happens |
| `zig build sim-daemon -- --seeds 1..300 --hashes 2> FILE` | A hash of each run, to compare with another machine or build |
| `zig build sim-daemon -- --against FILE` | Runs the seeds of `FILE` here and names those that run differently |

A failure prints the check, the last events, the settings, the list of
operations and the command that repeats it. A seed keeps its meaning only while the daemon does the same things
at the same times, so note the commit with the seed.

**When `test-sim-daemon` says that something never happened**, and the change is
right, the fixed seeds lost an event because the timing moved. Use `--pick` and
put the new list into `build.zig`. It also names the kinds of events that are
rare: make those more likely in the scenario, or the list breaks again soon.

**When a seed runs differently on another machine**, the daemon or the simulator
used something of the machine, or memory that it must not use. Compare the
output of `--seed N --verbose --events` on both: the first line that differs
shows where they part. Everything that goes into the hash is there, also the
contents of segments and datagrams. No hashes are kept in the repository, because
almost every change to the daemon changes them. Compare on aarch64 and x86_64
after work on the simulator. The daemon cannot open files of the real machine
(`refuseRealPath`) and sees no environment variables.

**After a kill in the middle of a change** the daemon may have saved it or not.
The torrent is then "unsure": what the first list after the restart shows
counts, and the pieces are not checked. The same holds for a call that got no
answer before the daemon stopped.

**Unfixed bugs.** `known.zig` has one switch for each known bug that is not
fixed. While it is off, runs avoid the bug or do not check for it. `--with NAME`
turns it on. Whoever fixes a bug deletes the switch.

## What Is Real and What Is Not

Real: the main loop (`src/daemon/main_loop.zig`), sessions, event loop, uTP, peer
protocol with encryption and PEX, piece logic, hashing, resume database (SQLite
in `/dev/shm`), tracker executors, DNS code, metadata fetch, API server and
handlers.

Simulated by `World` and `WorldIO`:

- **Time** jumps to the next event. One run covers about 10 minutes and costs
  about 2 CPU seconds in a Debug build.
- **Threads** are real, but only one runs at a time, and the simulator chooses
  when it changes. This includes the threads that write to and read from the
  resume database. This finds deadlocks, not data races.
- **Network:** segments are delayed and cut, connects fail or get no answer,
  hosts go silent, datagrams are lost, repeated and reordered.
- **DNS** uses the daemon's Linux resolver. One in four seeds uses named
  trackers. Seeds with remainder 4 or 8 modulo 16 use automatic or forced
  Varlink respectively. The others with named trackers use c-ares directly.
  In a fault run the simulated service answers the first request, disconnects
  on the next and refuses connections for seven virtual seconds. The short
  suite requires c-ares fallback and requests after recovery in both modes.
  See the [restart checks](../progress-reports/2026-12-25-varlink-recovery.md).
  The simulator builds its own copy of `vendor/c-ares`, even when the
  daemon uses a system library. Its clock and random bytes come from the
  simulated world, so retries use virtual time and replay compares complete
  packets, including transaction IDs and EDNS cookies. These hooks are
  private to the simulator. Loopback tests also cover TCP fallback.
- **Disk:** written pages reach the durable layer only by a sync. A power cut
  keeps a random part of the rest. A disk has 64 MiB and can be full. It, or one
  file on it, can fail at random, always, only when it syncs, be read-only or be
  gone. After a failed sync the kernel believes that the pages are written, so
  they are lost when it needs the memory.
- **Memory:** addresses are not reused, so a freed buffer that an operation
  still refers to is found at once, and so are double frees and leaks.
- **Trackers** (HTTP and UDP), **seeds** and **API clients** are written for the
  simulator and are strict: they fail the run when a daemon breaks the protocol.
  Leechers are the other daemons, and one peer that asks for one block of each piece.

`WorldIO` is not `SimIO`, because several daemons share disks, network and
clock, and because their worker threads must take turns. Both keep to
`src/io/io_interface.zig`.

A run has four parts. Up to 45 random operations by API users with random
faults; then the faults stop and every torrent has to complete; then everything
is deleted and has to be given back; then the daemons exit. One run in four has
no faults, with stricter limits. Each run switches kinds of trouble on and off at
random (swarm testing), because all kinds at once hide each other.

**Hostile requests** (`hostile.zig`, half of the runs) put words from a dictionary
(`&savepath=`, CR LF, `..`, quotes, NUL), broken UTF-8 and extreme integers into
every parameter of every endpoint. Requests that change a torrent name one that
does not exist, because otherwise the model would not know the right state. Only
the upload limit of a torrent also gets strange values: the model knows which of
them count.
Names, categories, comments, save paths, preferences and whole .torrent files
get such values too, and there the result is checked. Before the end the run sets
the preferences back.

**Hostile peers** (`seed.zig`, `Lie`) are there in some runs, always next to an
honest seed. One of them sends wrong data (10, 50 or 100% of its blocks), never
sends what it owes, sends half of it, claims pieces that it does not have or
serve, floods, or sends blocks that nobody asked for. It may also give wrong metadata for
magnet links. Some dial the daemons, and they never get better.

**Private torrents, PEX, DHT.** One torrent in three is private. With PEX and the
DHT on, a stranger is known only from there: seeds and DHT nodes (`dht.zig`) tell
about it for every torrent. The DHT has 3 nodes, fewer than a bucket holds.
They accept an announce only with the token that they gave.

**uTP** (`utp.zig`). Of 8 daemons, 4 use only TCP, 1 takes both, 1 uses only uTP and
2 dial only over uTP. If all daemons of a run can dial over uTP, two of three seeds
take no TCP: they refuse it or never answer. Then some daemons dial over TCP first
and must go on over uTP, also for the metadata of magnet links. The seeds
have their own implementation of BEP 29, without code of the daemon, and with
habits of other clients: late ACKs, selective ACKs that are missing, short or longer
than 40 bytes, an unknown extension, small windows, and sequence numbers that
soon wrap. Each pair of hosts has a fixed delay. A run loses 0, 1, 3 or 10% of the
packets; 2% come twice and 3% late, up to 4 times the delay. This stops with the
other faults. varuna ends a connection after 3 resends and dials again later, so a
lost connection alone is no failure. Every uTP connection must belong to a peer, or to a
metadata fetch.
Some hostile peers dial over uTP.

**Torrents added with `skip_checking`** are about one in five of those from a file. Their
files are there. Half of these have one wrong byte, and some lack a file or its end. A
peer that has nothing (`Seed.takes`) dials the daemon and asks for every piece. At the
end a damaged torrent must be right again. A piece that nobody asked for may still be
wrong then, so the operator starts a check.

**v1, v2 and hybrid torrents** (`content.zig`) have their own file trees, piece
layers and padding files. A hybrid is in both swarms. Magnet links of hybrids
have the v1 hash and sometimes the v2 hash as well. Half of the v2 torrents come
without the hashes of their pieces, so the daemon has to ask for them (BEP 52). A
seed answers, rejects, says nothing, or gives wrong ones.

## Promises

Each promise has both sides: what must never happen, and what must happen, by
when and under which conditions. "Proof" is a deliberate breakage of the daemon,
or a real bug, that makes the check fail.

| Operation | Must happen | Must never happen | Check | Proof |
|---|---|---|---|---|
| DNS | Retry Varlink after service recovery | Connect to port 53 in forced Varlink mode or bypass the healthy service before its first outage in auto mode | `dns-leaked` | seed 376 with `dns-forced-varlink-leaks` |
| Add | The torrent is listed within 20 s | A valid torrent is refused, except while the files of the same torrent are deleted, at most 60 s | `torrent-lost`, `add-rejected` | see below |
| Download | Complete at most 300 s after the last change without faults, 2400 s after faults stop. Every torrent has a seed and a tracker | Wrong bytes; a complete torrent without its files | `not-completed`, `wrong-content`, `file-missing` | B3, B4, B6, B9; write at a wrong offset; the bug with one-entry folders |
| Download, no faults and no changes | | More than 110% of its size plus four pieces from seeds | `downloaded-too-much` | two real bugs, one of them with 91 times the size |
| Download limit, no faults and no changes | | Seeds send more than the limit allows since the torrent was added: a second at once, the rest over time, and four blocks | `limit-exceeded` | requests that do not count |
| Request | | One peer is asked more than 10 times for a block; a request outside the piece | `asked-again`, `bad-peer-message` | the same bugs; request twice the block length |
| Verify | | An honest peer is banned | `honest-peer-banned` | stale pieces, recheck during a download; two real bugs |
| Wrong data | A peer that sent more than 40 wrong blocks is banned. Blocks that it sends after the ban do not count, because it does not know yet that the connection ended. The download completes in the same time as without it | A daemon opens a connection to a peer 30 s after it banned it, for any torrent. A ban is gone after a restart; a kill may lose those of the last 10 s | `liar-not-banned`, `not-completed`, `banned-peer-used`, `ban-lost` | see below |
| Upload | | A block with other bytes than the torrent has, also to a hostile peer, and also from a torrent added with `skip_checking` over damaged files | `bad-block-sent` | see below |
| Private torrent | One tracker has the torrent's swarms during a run without faults | PEX offered or sent, a search in the DHT, a peer that no tracker told about, fresh membership on multiple trackers | `private-leaked`, `private-peer-source`, `private-multiple-trackers`, `not-in-swarm` | see below |
| Hybrid torrent | It is in both swarms, and complete from either | A padding file on the disk | `not-in-swarm`, `still-in-swarm`, `padding-on-disk` | see below |
| Strange upload limit | A number is taken and kept, also after a restart; other text is refused and changes nothing | | `wrong-answer`, `setting-lost` | see below |
| Pause | Quiet after 60 s, or 300 s while UDP requests are repeated. Without faults, no tracker has it in the swarm after 60 s | Any request or announce later | `paused-but-active`, `still-in-swarm` | pause that only changes the answer; pause without `stopped` |
| Delete | Not listed after 20 s; sessions, peers, request slots and descriptors are given back. Without faults, no tracker has it in the swarm after 60 s | Any traffic later; `stopped` to a tracker that does not have it, in runs without faults and strange requests | `torrent-not-deleted`, `deleted-but-active`, `not-given-back`, `still-in-swarm`, `left-twice` | delete that keeps the session; peers not freed |
| Restart, kill, power cut: torrents | Within 20 s each torrent is listed as before: path, upload limit, tags, stopped or running. This holds for a change that was answered before a clean stop, or 10 s before a kill | A deleted torrent comes back | `torrent-lost`, `torrent-not-deleted`, `wrong-run-state`, `wrong-path`, `setting-lost` | see below |
| Restart, kill, power cut: pieces | Every piece that the API reported before a clean stop is kept, and those reported 60 s before a kill | Such a piece is downloaded again | `downloaded-again` | pieces never saved |
| Settings, path and run state at any time | They are as the user set them, 20 s after the call (120 s for a move) | | the same | see below |
| Announce | Often enough to complete. In runs without faults, a public torrent running for 60 s has joined every configured tracker | More than 20 times in a minute; a wrong or missing field | `announce-flood`, `not-in-swarm`, `bad-announce`, `bad-scrape`, `bad-http-request` | announce at every pass; see below |
| Queue | | A torrent goes in or out more than twice while nothing happens | `queue-flaps` | the bug with flapping queues |
| API call | A correct answer within 10 s while the daemon runs | Status 500, broken JSON, names that are not text, progress outside 0 to 1, the state "error" | `api-no-answer`, `api-bad-http`, `api-login-failed`, `api-internal-error`, `api-bad-json`, `api-name-not-text`, `api-bad-value`, `torrent-error` | B8; see below |
| One pass of the main loop | Ends within 5 s | Polls without end | `thread-blocked`, `busy-loop` | B4; see below |
| Exit | Within 40 s, including cancellation of outstanding tracker requests | Memory or descriptors left on any graceful shutdown | `exit-late`, `memory-leaked`, `descriptors-leaked` | [Tracker shutdown regression](../progress-reports/2026-12-25-tracker-shutdown.md) |
| Any request, any .torrent file | | A file or folder outside the save paths; a change to a file of someone else; a header made from a parameter | `wrote-outside`, `foreign-file-changed`, `injected-header` | B2; see below |
| Name, category | They come back as they were sent, also after a restart; a name loses only its line ends | | `text-changed`, `setting-lost` | see below |
| Disk error, full disk | A torrent that cannot write for 60 s shows an error. After a repair and a start it completes with the right bytes | Other torrents show an error; finished pieces that a failed sync lost count as good | `disk-error-hidden`, `torrent-error`, `wrong-content` | see below |
| Delete with files | The files are gone at the end | | `file-not-deleted` | see below |
| IO operation | | Memory freed or a completion reused while in flight; a descriptor closed twice; rearm after submit | `freed-in-flight`, `freed-twice`, `completion-reused`, `completion-overwritten`, `closed-twice`, `rearm-after-submit` | send buffers and API answers freed in flight; see below |

**Runs in which nothing happens do not pass.** Each run counts 78 kinds of events
(`World.Counter`): completed downloads, restarts, kills, each fault, each API
operation, checked files. `--require` fails a batch in which one of them never
happened.

### Proof that the checks can fail

Each breakage ran with seeds 1 to 60 at 9bea7ec, which pass without it. The number says in
how many of them the check failed.

| Breakage | Check |
|---|---|
| Write a file at a wrong offset | `wrong-content` 26, `honest-peer-banned` 31 |
| Write only one byte of each part | `wrong-content` 23, `honest-peer-banned` 37 |
| Delete keeps the session | `torrent-not-deleted` 53, `add-rejected` 7 |
| Pause only changes the answer | `wrong-run-state` 17; `paused-but-active` 2 of 40 before that check existed |
| Pause, or removal, without `stopped` | `still-in-swarm` 17 and 81, of seeds 1 to 300 |
| The announce under way is cancelled at a pause | `left-twice` or `still-in-swarm` 4, of seeds 1 to 300 |
| Peers of a removed torrent are not freed | `not-given-back` 56, crash 4 |
| Peer sockets are not closed | `not-given-back` 26, `exit-late` 16, `thread-blocked` 12, `api-no-answer` 3, `descriptors-leaked` 3 |
| Finished pieces are never saved | `downloaded-again` 14 |
| Request twice the block length | `bad-peer-message` 60 |
| Announce at every pass, or never again | `announce-flood` 46, `not-completed` 14 |
| Announce without port, scrape with a short hash, HTTP without Host | `bad-announce` 57, `bad-scrape` 55, `bad-http-request` 57 |
| Every torrent starts after a restart, or none | `wrong-run-state` 2, 26 |
| Upload limit or tags are not restored | `setting-lost` 19 |
| A removal is not saved | `torrent-not-deleted` 3, `setting-lost` 1 |
| A finished move is not saved | `torrent-error` 6, `wrong-path` 1 |
| No torrent comes back after a restart | `torrent-lost` 30 |
| API: half a JSON text, status 500, no length, no cookie, no answer | `api-bad-json` 60, `api-internal-error` 60, `api-bad-http` 60, `api-login-failed` 60, `api-no-answer` 57 |
| Progress in percent | `api-bad-value` 60 |
| Resume sets the state "error" | `torrent-error` 57 |
| Close twice; rearm after submit; reuse or overwrite a completion | `closed-twice` 60, `rearm-after-submit` 60, `completion-reused` 60, `completion-overwritten` 60 |
| The main loop polls without end | `busy-loop` 60 |
| `prefetched-piece-not-finished` in `tests/mutants.zon` | `not-completed` 8, `freed-twice` 2 |
| `peer-slot-no-quarantine` in `tests/mutants.zon` | `completion-overwritten` 57, `freed-in-flight` 3 |

These ran in the second round with seeds 1 to 150, which pass without them:

| Breakage | Check |
|---|---|
| Accept `..` in the paths of a torrent | `wrote-outside` 1, `not-given-back` 2 |
| Accept any path in a torrent | `foreign-file-changed` 2, `wrote-outside` 1, `not-given-back` 4 |
| Read an uploaded .torrent file as a form (B1) | `add-rejected` 98 |
| Accept control bytes in tracker addresses and requests (B2) | `injected-header` 2, `bad-http-request` 3 |
| Offset -2^63 overflows (B12) | crash 1 |
| Do not report write errors | `disk-error-hidden` 1 |
| Ignore sync errors, or take them as success | `wrong-content` 4 and 8, `honest-peer-banned` 2 and 1, `disk-error-hidden` 1 and 0 |
| Do not doubt the pieces of a failed sync | `wrong-content` 6, `honest-peer-banned` 2 |
| Check the pieces from the page cache after a disk error | `wrong-content` 6 |
| A disk error stops another torrent too | `torrent-error` 2, crash 1 |
| Delete all files but the last | `file-not-deleted` 147 |
| A new name is not saved; a category is not restored | `setting-lost` 2; 1 |
| Cut a name, or a category, at 10 bytes | `setting-lost` 2; `text-changed` 3 |
| An empty answer called JSON; a ratio of `nan` accepted | `api-bad-json` 9; 2 |
| A recheck starts a stopped torrent that has an error | `paused-but-active` 1 of the seeds 1001 to 1800 |

These ran in the third round with seeds 1 to 150, or 1 to 400 where it says so.
Both pass without them:

| Breakage | Check |
|---|---|
| Nobody is banned for wrong data | `liar-not-banned` 8 |
| The peer that sends the last block is blamed | `honest-peer-banned` 1 of 400 |
| A banned peer stays connected | `banned-peer-used` 4 of 400 |
| PEX is offered for private torrents | `private-leaked` 89 |
| Private torrents are searched in the DHT | `private-leaked` 6 |
| Peers from PEX are used for private torrents | `private-peer-source` 13 |
| Any v2 piece, or any v1 piece, is taken | `wrong-content` 19 and 40, `liar-not-banned` 2 and 1 |
| Wrong metadata is taken | `not-completed` 1 |
| Padding files are files | `padding-on-disk` 41 |
| Text counts as an upload limit of 0; numbers above 2^31 are refused | `wrong-answer` 1; 1 |
| A wrong piece is shared again the next time | `asked-again` 1 of 400 |
| Sequential mode skips pieces for good | `not-completed` 1 |
| A peer that dials and says nothing is kept | `not-given-back` 1 of 400 |
| The ban reaches only one torrent; a peer that dialed may owe blocks for ever; the DHT engine is used after its end | none of 400. Each was found on an older commit, see below. The first two have tests in `tests/peer_rules_test.zig` and `src/io/peer_policy.zig` |

This ran on 2026-12-24 with seeds 1 to 150, which pass without it:

| Breakage | Check |
|---|---|
| Pieces of a torrent added with `skip_checking` are sent without a check | `bad-block-sent` 13, `honest-peer-banned` 3, `liar-not-banned` 1 |

No answer header contains text from a request today, so `injected-header` was seen
to fail only for trackers.

Not proven by a breakage: `deleted-but-active`, `not-in-swarm`,
`memory-leaked` and `start-failed`. `file-missing`, `queue-flaps`,
`api-name-not-text`, `asked-again` and `downloaded-too-much` failed on real bugs.

### What it does not see

The simulator does not replace focused tests. When the announces of a swarm are
not kept in order, or `stopped` goes to a tracker that never had an announce,
seeds 1 to 300 pass: a resume right after a pause is rare. `tests/magnet_test.zig`
has both cases. Of about 65 seeded bugs in
`tests/mutants.zon`, seeds 1 to 60 found 6: `hash-always-valid`,
`pendingsend-early-release-07f4093`, `two-sends-per-peer`,
`prefetched-piece-not-finished`,
`peer-slot-no-quarantine` and `layout-piece-offset-0`. One seed found
`api-server-freed-in-flight` before the last merges, and none does now.
`endgame-asks-again-and-again` is not found: a peer gets a block of another one only when it owes us
nothing, so the bug no longer repeats a request ten times. Of the 22 that came with
the restart work they found one, `magnet-metainfo-not-saved` (13 of these ran
with only 46 seeds). The others are mostly about hostile peers, private torrents, encryption, uTP, web seeds, rate
limits and login, which the seeds do not have yet. This count is from the first
round, before hostile requests and disk errors. Bugs in a short
time window, such as `delete-files-before-saved`, need the focused test that
stops the daemon at every write.

## The Bugs, and What Would Have Found Them

"Unaimed" means: the general run found it, and no check or operation was made for it.

| Bug | Why the suite missed it | Cheapest check | Simulator |
|---|---|---|---|
| B1 a torrent file chooses its directory | No test sent such a comment | Fuzz the upload parser with dictionary words | Yes since the second round |
| B2 header injection by a tracker URL | The same | The same | Yes since the second round |
| B3 downloads stop for ever | Tests had one peer, or answers in order | Any run with choking peers that must complete | Unaimed |
| B4 delete or exit hangs while a tracker is silent | No test had a silent tracker and a real session | Limit on one pass of the main loop | Unaimed |
| B5 chunked replies | Test trackers always sent a length | A tracker that uses all of HTTP/1.1 | Yes, by the tracker's random framing |
| B6 lost announce on an idle connection | Test trackers never closed connections | Tracker with an idle limit | Yes, by the tracker that closes idle connections |
| B7 `varuna-ctl` loses data | It is another program | Round trip through its encoder | No |
| B8 a name that is not JSON text | Names were ASCII | Random bytes in names, and a strict reader | Yes, by random names |
| B9 magnets never start | Tests called the metadata fetch directly | Add a magnet through the API | Yes, by the operation |
| B10 announce storm of a magnet | Hidden by B9 | `announce-flood` | Possible now, not seen since the fix |
| B11 use after free when a magnet is deleted | Hidden by B9 | Lifetime checks | Possible now, not seen since the fix |
| B12 panic at offset -2^63 | Numbers were small | Extreme integers in every parameter | Yes since the second round, in 1 of 150 seeds |
| Tracker slots lost after timeouts | Close ended a receive in SimIO, but not in Linux | Contract test on real io_uring | Only the effect: `not-given-back` |
| HTTP executor, c-ares lifetimes | The same; c-ares was never simulated | Contract test, thread sanitizer | The old code was not measured; c-ares no |

### Found by the simulator, unknown before

| Bug | State | Seed on the commit before its fix |
|---|---|---|
| Pieces of a removed torrent join the next one: mixed data, honest peers banned | fixed | 41, 100, 353 |
| A recheck during a download undoes it, and every piece fails | fixed | 149, 366 |
| A choking peer keeps its blocks: the download stops | fixed | 421, 199 |
| Send buffers and API answers freed while the kernel sends them | fixed | 1, 7, 8 |
| Shutdown waits for ever for a tracker | fixed | 3, 20 |
| Huge limits crash the daemon | fixed | 74, 103, 239 |
| Pause is ignored during a check | fixed | 111 |
| Torrents flap in the queue and announce each time | fixed | 15, 285, 307 |
| A `files` list with one entry loses its folder | fixed | 9, 12, 15 with its switch |
| One block is requested again and again: 91 times the size of a torrent downloaded | fixed | 2, 4, 5 |
| A piece is fetched again while it is hashed or written | fixed | 2, 5, 61 on 676e497, with its switch |
| A pause or delete for a torrent that is still restored after a start is answered with 200 and forgotten | fixed | 73, 354 |
| A peer that dials the daemon and says nothing keeps its slot for ever | fixed | 165 without the fix |
| A tag or limit that is removed right after the torrent was added comes back (`adoptStarted`) | fixed | 725 on 746e093 |
| A torrent that a disk error stopped and the user then stopped starts after a recheck | fixed | 1066 without the fix |
| `max_ratio` of `nan`, `inf` or `1e999` is accepted, and `/app/preferences` is no longer JSON | fixed | 43, 46 without the fix |
| `banPeers` calls its empty answer JSON | fixed | 6, 26, 35 without the fix |
| An honest peer is banned: the peer that sends the last block of a shared piece was blamed for it | fixed | 69 on 40f17a2 without the fix |
| A banned peer stays connected for other torrents | fixed | 60, the same |
| A piece that one bad peer spoils each time is shared each time, so nobody is to blame and it never completes | fixed | 173 on 4246098 |
| Two peers that dialed the daemon and send nothing block a piece for ever | fixed | 682 on 4246098 |
| Sequential download stops for ever when a peer lacks earlier pieces | fixed | 177 on 40f17a2 |
| The DHT engine is used after it was freed at exit | fixed | 16, 83 without the fix |
| A hash request for a hybrid torrent crashes the daemon | fixed by 43dc8ee | 331 before the merge of 43dc8ee |
| A move renames a file, then the sync of the folder fails: the torrent goes on at the old path without the file | fixed by `daemon/move-errors` | 94 on 1e87774 with `--all` |
| The transfer totals keep a statement open, so pieces are not saved | fixed | 40, 56, 66 |
| Pieces of the last 30 s are lost at a pause or exit | fixed | 154 |
| Adding a known torrent with another path counts as complete | fixed | 754 before the last merges |
| A peer that sends all of a bad piece and leaves before its hash is known crashes the daemon, over TCP too | fixed | 533, 658 without the fix |
| A banned peer may connect again over uTP | fixed | 40, 49 without the fix |
| Over uTP, a peer without encryption is never tried again in plaintext | fixed | 18 without the fix |
| Files of a deleted torrent that a failed sync lost count as good when it is added again | fixed | 438 on 9b0d935, `--only 0,1,10` |
| [An overlong parent prevents bulk deletion](../progress-reports/2026-12-26-seed-663.md) | fixed | 663 on 3db348f0, `--only 16,18,25` |
| [Duplicate peer endpoints in WebAPI replies](../progress-reports/2026-12-26-peer-sync-endpoints.md) | fixed | 1142 on 3ccf6bb3, `--only 1,2,3,4,19`, also 1938 |
| After a restart, a v2 torrent without piece hashes loses all pieces of an unfinished file, if one of them was not synced | fixed | 981 on 19e2550 with the fix of the bad piece |

## What It Cannot Find

- Data races, because only one thread runs at a time.
- Kernel behaviour outside the IO contract, and errors in the real backends.
  `tests/io_random_test.zig` compares those with `SimIO`.
- The host's real systemd-resolved, its forwarding decisions and kernel routing.
  `zig build test-scenarios -- bind-dns` checks real socket binding in private namespaces.
- TLS, CPU-specific code such as SHA-1 on aarch64, stack size, speed.
- `varuna-ctl` and the terminal client.
- A mistake that both ends share. The seeds have no encryption, so two daemons
  with the same wrong key would agree. Fixed test vectors find that.

## Not Done Yet

Roughly by value:

1. Web seeds, and seeds with encryption.
2. SQLite after a power cut, and on a broken or full disk. It is in `/dev/shm`,
   outside the simulated disk.
3. Hostile parameters for torrents that exist, other than the upload limit. The
   right result needs a model of the endpoint.
4. Simulated peers that download a whole torrent. Now only daemons do.

## Ideas That Were Rejected

- **Whole daemon on `SimIO`.** It has one ring and no shared network or disk.
- **Record and replay of real runs** (as rr does). It repeats a failure, but it
  does not find any, and needs hardware counters.
- **Comparing with another client** (differential testing). qBittorrent does not
  run on virtual time, so runs differ by timing alone. The API comparison in
  `src/automation/api_compat.zig` does this where it works. Inside the simulator
  the expected result is known anyway: the content of the torrent.
- **Coverage-guided seeds.** One seed is one long run, so a small change of the
  input changes everything after it. `--require` gives the useful part.
- **A model of the whole daemon** that predicts each state. It would repeat the
  daemon. The promises above need only the end state and time limits.
- **Checking only invariants.** They held in B3, B4, B6 and B9: nothing wrong
  happened, because nothing happened.

Published work that this uses: Groce et al., "Swarm Testing" (ISSTA 2012);
Zeller and Hildebrandt, "Simplifying and Isolating Failure-Inducing Input" (2002)
for `--shrink`; the simulators of FoundationDB and TigerBeetle (VOPR), including
the second phase in which faults stop and progress is required.

## Changes in the Daemon

All are in place at compile time and cost nothing in the daemon:
`posix_compat.sim` is null unless the root file declares `varuna_sim`. Clock,
random numbers, sleep, locks, worker threads, the opening of files and the free
disk space ask it first. `backend.initForDaemon` creates the IO backend, and
`main_loop.zig` holds the main loop that `main.zig` and the simulator share.
