# Native macOS development

Native macOS development is supported on Apple silicon only. The daemon uses `kqueue_posix` by default. `kqueue_mmap` is also available for testing.
As on other mmap backends, a disk fault can raise `SIGBUS` and stop the daemon. macOS uses the system resolver, and TLS defaults to the pinned vendored BoringSSL.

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

For a fresh worktree, run these commands from an initialized primary checkout. Create the target first with `git worktree add` and choose an unused branch name:

~~~sh
git worktree add -b macos-native-dev /tmp/varuna-work HEAD

(
  cd /tmp/varuna-work
  /opt/homebrew/bin/mise trust
  /opt/homebrew/bin/mise install
)

# Still in the primary checkout, initialize the new worktree:
/opt/homebrew/bin/mise exec -- zig build setup-worktree -- /tmp/varuna-work
~~~

If the primary checkout has not populated `vendor/boringssl` and setup cannot read its build manifest, bootstrap the worktree with TLS disabled:

~~~sh
/opt/homebrew/bin/mise exec -- zig build -Dtls=none setup-worktree -- /tmp/varuna-work
~~~

Once the setup step has initialized the submodules, ordinary builds use the default vendored TLS backend. To avoid recompiling BoringSSL and llhttp in every new worktree on macOS, populate the content-keyed prebuilt archive cache once:

~~~sh
/opt/homebrew/bin/mise run deps
~~~

`mise.toml` sets `VARUNA_PREBUILT_DEPS="~/.cache/varuna-deps"`, so native debug builds across all worktrees automatically link those prebuilt `.a` archives and rebuild only if a pinned submodule or Zig version changes. Release, cross, and `-Ddist-build` builds ignore the prebuilt cache.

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

The Mac integration run passed the native swarm matrix across `kqueue_posix` and `kqueue_mmap`, restart checks with `SIGTERM` and `SIGKILL` on both backends, web-seed, selective-download, and `varuna-ctl` checks. The `test-tui` snapshot check passed too. The swarm uses the repository's local tracker fixture, so it does not need a public tracker or a separate tracker installation. The repository's `test-tui-pty` Ghostty harness is Linux-only. A manual SSH PTY run on the Mac checked resize, quit, and SIGTERM terminal restoration.

Run the repository verifier with `zig build verify`. Its platform-specific checks depend on the host, and `-- --full` adds longer and optional checks. On the Mac used for the native integration work, `qbittorrent-nox`, `tlc`, `z3`, and `valgrind` were unavailable, so real qBittorrent comparison and formal verification were not part of that run. Syscall tracing with `strace` is Linux-specific. Check the verifier summary for checks that require a different host or optional tools. The latest full suite result is recorded in the [progress report](../progress-reports/2026-12-28-macos-native-onboarding.md). See [formal verification setup](../formal/README.md) for those tools.
