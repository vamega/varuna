# macOS Build And Two Bugs It Exposed

## What Changed

- `zig build` and `zig build test` work on macOS (arm64), with `kqueue_posix` as the default backend there. The kqueue backends had never run on a real kernel.
- `posix_compat` uses libc on other systems. It called raw Linux system calls before, which kill a macOS process.
- `posix_compat.eventfd` is a UDP socket connected to itself on macOS, and `signal.zig` uses the signal handler to write to it, because macOS has neither eventfd nor signalfd.
- Linux backends are imported only on Linux.

## Bugs That Also Affected Linux

- **One SIGTERM skipped the graceful drain.** The event loop never read the signalfd, so its poll fired again at once and counted as a second signal. The daemon left without the drain and its "stopped" announces.
- **Every `varuna-ctl` command hung.** Its HTTP client ran a backend with no pool workers (f9df784), but sockets are created on a pool worker (044e571).

Both have a test that failed, or hung, before the fix.

## What Was Learned

- Zig analyses all tests in every file that a build reaches, so a Linux-only file must be imported conditionally, not just used conditionally.
- `StatxOp.flags` holds Linux `AT` values, which differ on macOS.
- BSD allows a wildcard bind next to a loopback socket when SO_REUSEADDR is set, so a free-port check must try both.

## Remaining

- No peer transfer has been run on macOS. `test-swarm` needs opentracker, and `flake.nix` has no macOS shell.
- `bind_device` fails on macOS instead of being ignored.
- `test-swarm` does not use `varuna-ctl`, which is why the hang went unnoticed.

## Key References

- `src/runtime/posix_compat.zig`, `src/io/signal.zig`, `src/io/backend.zig`
- `src/io/event_loop.zig` - `signalPollComplete`
- `src/ctl/api_client.zig` - `Client.request`
