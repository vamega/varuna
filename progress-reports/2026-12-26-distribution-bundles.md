# Distribution bundles

`zig build dist` builds the daemon, TUI, control CLI, and torrent tools with
baseline CPUs for Linux and macOS on x86-64 and Arm64. Each target gets a
ZIP and a directory of individual executables. See the
[distribution workflow](../docs/distribution.md).

The SQLite amalgamation is pinned in the Zig package manifest. SQLite's
C symbols resolve through either the system library or the compiled
amalgamation. The amalgamation keeps automatic initialization so the first
database open works in the daemon. Zig's musl exposes `getrandom`, which
c-ares already supports as an entropy source. The simulator still supplies
its own deterministic bytes. Linux I/O uses the kernel's message-header
types for both io_uring and epoll, since musl's libc headers use narrower
length fields.

`zig build verify` passed all 38 checks on x86-64 Linux, including the
terminal client and daemon syscall checks. The four ZIPs each contain
four executable files that match their installed binaries. Neither Linux
target has an ELF interpreter or a shared-library dependency. Every macOS
binary links only to `libSystem.B.dylib`.

From the extracted x86-64 Linux ZIP, the daemon opened its SQLite database
and answered the control CLI over loopback. The TUI displayed its help,
and the torrent tools created, inspected, and verified a torrent. A
single-target build also installed successfully under a custom prefix.

Windows distribution needs a native I/O backend. Native runtime checks on
macOS and Arm64 Linux are follow-up work, as is signing macOS binaries
for public downloads.

- `build/dist.zig:12` defines the target matrix and ZIP installation.
- `build.zig:1969` selects the SQLite linkage and amalgamation.
- `build/cares.zig:160` selects the c-ares entropy API on musl.
- `src/runtime/posix_compat.zig:54` uses kernel message headers on Linux.
- `src/automation/verify.zig:220` includes the matrix in full verification.
