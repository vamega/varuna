# Zig 0.17 Migration

## What Changed

- The build, Nix shell, and mise now use Zig 0.17.1. The zig-toml dependency moved to its `zig-0.17` branch.
- `@cImport` is gone in Zig 0.17, so the BoringSSL crypto and c-ares bindings are hand-written externs. Their struct sizes and offsets were compared with the real C headers on aarch64.
- Build steps pass user arguments with `addPassthruArgs()`. Because Zig 0.17 caches the configure phase, `build.zig` and `build/boringssl.zig` declare the files and host tools they inspect.
- `zig fmt` renamed the deprecated enum builtins (`@intFromEnum` to `@backingInt`, `@enumFromInt` to `@fromBackingInt`).
- Varuna keeps its own IO contract. `docs/io-abstraction-plan.md` records why `std.Io` was not adopted.

These builds were already broken on Zig 0.16 and now work:

- `-Ddns=c_ares`: `posix_compat` had no epoll wrappers.
- `-Dtls=system_boringssl`: pkg-config linked OpenSSL instead.
- `-Dcrypto=boringssl`: the Merkle zero hash called an extern function at comptime.

## Remaining Issues

- Only aarch64 Linux was tested. On x86_64, Debug builds reject the SHA-NI assembly.
- The macOS `kqueue` targets did not compile at this point. Fixed in `2026-12-23-macos-kqueue.md`.
- Fixed since: hardware SHA-1 was never used on aarch64. See [2026-12-23-aarch64-sha1-detection.md](2026-12-23-aarch64-sha1-detection.md).
- Fixed on 2026-12-23: `dns_cares.zig` returned `DnsTimeout` while c-ares still held a pointer to the caller's stack. See [the report](2026-12-23-cares-callback-lifetime.md).

## Key References

- `build.zig`, `build/boringssl.zig`, `build/cares.zig`
- `src/crypto/boringssl.zig`, `src/io/dns_cares.zig` - manual C bindings
- `src/runtime/posix_compat.zig:208` - epoll wrappers
- `src/crypto/sha1.zig:188` - aarch64 detection (since fixed)
