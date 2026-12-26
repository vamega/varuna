# Share the c-ares entropy path on Linux

Bundled c-ares uses the Linux `getrandom` syscall on glibc and musl.
The build redirects the upstream call to a common Zig implementation.
The simulator resolves the same symbol to its seeded DNS generator, so
transaction IDs and EDNS cookies still replay.

The pinned c-ares version retries a denied `getrandom` indefinitely. Its
random-byte API has no way to return an error to the query. The shared
hook retries interruptions, returns short reads for c-ares to finish, and
stops the process on a permanent error. The direct syscall avoids
libc-specific behavior when obtaining the bytes.

Isolated glibc and musl probes both obtained entropy. Injecting `EINTR`
caused a retry and a persistent `EPERM` ended the process with the c-ares
entropy diagnostic. The fixed-seed whole-daemon simulator produced the
same DNS and tracker metrics as the previous main build. All 38 checks
in `zig build verify` passed, including the live DNS and syscall checks.
The rebuilt x86-64 musl ZIP passed the daemon and tools smoke test.

System c-ares follows the entropy policy of the installed library.

- `build/cares.zig:165` redirects the bundled call.
- `src/io/dns_cares_entropy.zig:9` handles the syscall result.
- `src/sim/daemon/main.zig:24` supplies simulated DNS randomness.
