# Whole-Daemon Simulation

## What Changed

- `src/sim/daemon/` runs one to three complete daemons in a simulated world. Each run is one seed in its own process.
- `src/daemon/main_loop.zig` holds the main loop for `main.zig` and the simulator. The seams in `src/runtime/` are chosen at compile time (`posix_compat.sim`).
- Steps: `test-sim-daemon` (part of `test`, 1 to 3 s), `sim-daemon`, `sim-daemon-long`, `sim-daemon-build`.
- The full description, with all promises and the proof that each check can fail, is in `docs/whole-daemon-simulation.md`.

## What Was Learned

- The bugs that the old suite missed were mostly silence: nothing wrong happened, because nothing happened. A deadline after the faults stop finds them (`Run.settle` in `scenario.zig`).
- A check for waste belongs beside a check for progress. Every download completed, and one of them fetched 91 times its size.
- One known bug hides others. Switches in `known.zig` keep runs away from it, and must be deleted with the fix.
- The first difference between aarch64 and x86_64 was the free disk space of the machine, in an API answer. `--hashes` prints a hash of each run, to compare machines.
- After a clean exit the simulator kept the old allocations, and blamed them on the next exit. Check the simulator first when a report looks odd.
- Deadlines have to follow the policy of the daemon. Announce retries back off to 30 minutes, so 900 s after the last fault was too short.

- A late packet of the process before a restart looked like a new request. A check that spans a restart must know which process it sees.
- The model of a user has to follow the answers: a call without an answer may have happened or not.

## Remaining Issues

- Three bugs are open; see Known Issues in `STATUS.md`.
- Hostile requests, disk errors, bad peers, v2 torrents, uTP, DHT and web seeds are not simulated yet.
- When a change moves the timing, a fixed seed of `test-sim-daemon` may lose an event. `--pick` names new ones.
