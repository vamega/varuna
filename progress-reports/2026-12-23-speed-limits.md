# Speed limits that hold

## What changed and why

- **Download limits.** The limiter counted bytes only after they had arrived, so a full pipeline of requests went far over the limit: 311,296 bytes in the first 16 ms where 282,722 were allowed. Now a request pays for its block when it is sent (`EventLoop.allowance`, `spend`, `giveBack`). It gets the bytes back when the block will not come: on a choke, a cancel, or when the peer leaves. Peers take turns, so the first in the list does not get everything.
- **Upload limits.** A request over the limit was dropped, and the peer waited for its timeout. Now it waits in `peer.waiting_requests` (at most 512) and is served later, one block per peer in turn (`src/io/seed_handler.zig`).
- **Token buckets have debt** (`src/io/rate_limiter.zig`). A block that is larger than what is left is allowed, and the next one waits longer. Setting the same rate again gives no new burst.
- **Web seeds** keep to the download limit. A run of pieces pays when it is asked for.
- **Web seeds of v2 torrents with several files.** Every v2 file starts at a new piece, but the byte ranges were computed as `index * piece_length`. The daemon asked for the wrong bytes, or stopped with an integer overflow. Nothing covered this.
- **A cancelled delete job closes its directories** (`src/storage/delete_job.zig`). When the daemon stopped while it deleted files, directories stayed open until the process ended. The simulator found it.

## What was learned

- The simulated UDP socket of a test needs the IPv4-mapped form of 127.0.0.1, and `SimIO` allows one `recvmsg` per socket.
- `test-restart-e2e` depended on the speed of the machine. It now sets a download limit.

## Tests

- `tests/speed_limit_test.zig`: download and upload, per torrent and global, over TCP and uTP. The limit holds, and it can be changed, set again and removed during a transfer.
- `tests/peer_rules_test.zig`, `tests/received_once_test.zig`: the bytes that are given back, waiting requests, web seeds, v2 web seeds.
- The daemon simulator gives a third of its torrents a download limit and fails with `limit-exceeded` (`src/sim/daemon/scenario.zig`).
- `limits` in `test-swarm` is no longer a known bug.
- `tests/mutants.zon` has seven more bugs.

## Left

- A web seed run that fails does not get its bytes back, so a broken web seed slows a limited download.
- The simulator does not check upload limits.
- Not about limits, but found by the simulator on the way (`sim-daemon -- --seed 872` on af518fb; later changes moved the timing, not the bug): a move renames a file, and then the sync of the target folder fails because of a bad disk. The move counts as failed and the torrent keeps its old folder, but the file is in the new one. The torrent stops with `FileNotFound`, and a resume does not help (`src/storage/move_job.zig`, stage `fsync_dir`).
