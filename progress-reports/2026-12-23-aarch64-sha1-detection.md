# AArch64 SHA-1 Detection

## What Changed

- `detectAarch64Sha1` asks libc's `getauxval` when libc is linked and `std.os.linux.getauxval` otherwise. The daemon links libc, so it had always used software SHA-1 on aarch64.
- The inline assembly enables the `sha2` extension itself. Before, `sha1.zig` failed to compile for aarch64 CPU targets without SHA-1, such as `-Dcpu=baseline`.
- New tests compare the hardware path with `std.crypto.hash.Sha1` and check detection against `/proc/cpuinfo`.
- `zig build test-sha1-aarch64` runs them for native and baseline CPUs, in Debug, ReleaseSafe and ReleaseFast, with and without libc. It is a separate step, because twelve builds are too slow for `zig build test`.

ReleaseFast `zig build bench`, ten interleaved runs before and after, `sha1_varuna_256kb`: median 510 MB/s (503-512) before, 935 MB/s (932-939) after.

## What Was Learned

- `std.os.linux.getauxval` reads a pointer that only Zig's own startup code sets. With libc it returns 0 and reports no error.
- The assembly round itself was correct; no hash results changed.
- `varuna_mod` sets no optimize mode, so its inline tests run in Debug even with `-Doptimize=ReleaseFast`. Code that depends on optimization needs its own test target.

## Remaining Issues

- OpenSSL reaches about 1835 MB/s on the same machine. A likely cause, not measured, is that `arm_sha1h` and the round helpers move E between general and vector registers every four rounds.
- The `sha1_direct_shani_*` benchmarks run the software round on aarch64.
- Only the LLVM backend was tested. The self-hosted aarch64 backend uses unbounded memory on Zig 0.17.1.
- No CPU without SHA-1 was available, so the software fallback was not run on one.

## Key References

- `src/crypto/sha1.zig:188` - detection
- `src/crypto/sha1.zig:693` - assembly helpers
- `src/crypto/sha1.zig:1006` - hardware tests
- `build.zig:315` - `test-sha1-aarch64`
