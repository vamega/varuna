# Native macOS development

The native macOS daemon uses `kqueue_posix` by default. `kqueue_mmap` is also available for testing; as on the other mmap backends, a disk fault can raise `SIGBUS` and stop the daemon. macOS uses the system resolver, and TLS defaults to the pinned vendored BoringSSL.

## Toolchain and checkout

The tested Apple Silicon setup uses the pinned tools in `mise.toml`. Trust the checkout, install its versions, and confirm Zig:

~~~sh
/opt/homebrew/bin/mise trust
/opt/homebrew/bin/mise install
/opt/homebrew/bin/mise exec -- zig version
~~~

The version should be `0.17.1`. Initialize the pinned C dependency submodules before a normal build:

~~~sh
git submodule update --init vendor/boringssl vendor/c-ares
~~~

For a fresh worktree, start from the primary checkout and let the repository setup step initialize the build dependencies and link its shared Zig cache:

~~~sh
/opt/homebrew/bin/mise exec -- zig build setup-worktree -- /tmp/varuna-work
~~~

If the primary checkout has not populated `vendor/boringssl` and setup cannot read its build manifest, bootstrap the worktree with TLS disabled:

~~~sh
/opt/homebrew/bin/mise exec -- zig build -Dtls=none setup-worktree -- /tmp/varuna-work
~~~

Once the setup step has initialized the submodules, ordinary builds use the default vendored TLS backend.

## Build and exercise the native backends

From the checkout, the default build selects `kqueue_posix`:

~~~sh
/opt/homebrew/bin/mise exec -- zig build
/opt/homebrew/bin/mise exec -- zig build test
/opt/homebrew/bin/mise exec -- zig build build-tui
/opt/homebrew/bin/mise exec -- zig build test-tui
~~~

Run the native integration checks when changing daemon or backend behavior:

~~~sh
/opt/homebrew/bin/mise exec -- zig build test-swarm-backends
/opt/homebrew/bin/mise exec -- zig build test-restart-e2e
/opt/homebrew/bin/mise exec -- zig build test-web-seed-e2e
/opt/homebrew/bin/mise exec -- zig build test-selective-download
/opt/homebrew/bin/mise exec -- zig build test-ctl-e2e
~~~

The native backend matrix exercises both `kqueue_posix` and `kqueue_mmap`. Restart coverage sends both `SIGTERM` and `SIGKILL` through each backend. The swarm uses the repository's local tracker fixture, so it does not need a public tracker or a separate tracker installation. `test-tui` checks the snapshots. The repository's `test-tui-pty` Ghostty harness is Linux-only; on the Mac, a manual SSH PTY run checked resize, quit, and SIGTERM terminal restoration.

The latest full native `zig build test -j2` run still had two crashes in HTTP proxy SimIO DNS poll teardown; the failing path is under investigation. This is separate from the native integration checks listed above.

Run the repository verifier with `zig build verify`. Its platform-specific checks depend on the host, and `-- --full` adds longer and optional checks. On the Mac used for the native integration work, `qbittorrent-nox`, `tlc`, `z3`, and `valgrind` were unavailable, so real qBittorrent comparison and formal verification were not part of that run. Syscall tracing with `strace` is Linux-specific. Check the verifier summary for checks that require a different host or optional tools. See [formal verification setup](../formal/README.md) for those tools.
