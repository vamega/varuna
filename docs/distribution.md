# Build distribution bundles

Use Zig 0.17.1 and the `zip` command. Initialize the build dependencies from
the checkout, then build the bundles.

```sh
git submodule update --init vendor/boringssl vendor/c-ares
zig build dist
```

On Linux, `nix develop -c zig build dist` provides the pinned toolchain and
`zip`. Zig fetches the pinned SQLite amalgamation and Zig packages on the
first build that needs them.

The build uses ReleaseSafe and baseline CPUs. Each archive contains four
executables at its root.

- `varuna` runs the daemon and its WebAPI.
- `varuna-tui` opens the terminal interface.
- `varuna-ctl` controls the daemon from the command line.
- `varuna-tools` creates, inspects, and verifies torrents offline.

| Target | Archive in `zig-out/dist/` |
| --- | --- |
| Linux x86-64 | `varuna-x86_64-linux-musl.zip` |
| Linux Arm64 | `varuna-aarch64-linux-musl.zip` |
| macOS Apple silicon | `varuna-aarch64-macos.zip` |

Varuna supports macOS distribution on Apple silicon only. Intel macOS is not a supported build or distribution target.

Extract the archive for the destination system and run `./varuna`. Open
`./varuna-tui` on the same machine to connect to the daemon. The daemon reads
its normal configuration and creates its runtime files as usual.

Individual binaries are also available in `zig-out/dist/<target>/bin/`.
Build a single target with `zig build dist -Ddist-target=aarch64-macos`, or
use `--prefix /path/to/output` to put the `dist/` directory elsewhere.
Pass `-j1` to build one target at a time and reduce peak memory use.

The Linux binaries statically link musl and all project libraries. The Linux
daemon retains its runtime choice of io_uring or epoll.

The current toolchain targets macOS 15 and later. The macOS binaries
statically link third-party libraries and load Apple's
`libSystem`, which ships with macOS. This gives each program a single file
to install. See [Apple's static linking guidance](https://developer.apple.com/library/archive/qa/qa1118/_index.html).

For public macOS downloads, Developer ID signing of the executables and
notarization of the ZIP are separate release steps. See
[Apple's packaging guide](https://developer.apple.com/documentation/xcode/packaging-mac-software-for-distribution).

Windows distribution is deferred until the daemon and clients have a
Windows I/O backend.
