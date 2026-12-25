# First cleanup and library checks

Removed nine uncalled private functions, unused imports and obsolete announce jitter notes. There is no change to live I/O, protocol handling, hash selection or dependencies.

- The shared DNS checks verify expiry on the original key, the latest address, and port substitution through both resolver APIs. The old expiry examples looked up another address. See `src/io/dns_resolver_tests.zig:22`.
- Both RC4 implementations use the same known answers and exact BEP 6 offset check. Both epoll variants run the same socket scenarios. Kqueue cancellation checks every operation tag. See `src/crypto/backend.zig:97`, `tests/epoll_network.zig:14` and `src/io/kqueue_checks.zig:21`.
- SimIO now exercises the 1 MiB frame limit and the 128 KiB upload limit through live peer handlers. Hegel checks HAVE, REQUEST and PIECE fields against independent big-endian reads. Fixed wire examples remain. See `tests/peer_rules_test.zig:271`, `tests/peer_rules_test.zig:293` and `tests/properties/parsers.zig:79`.

The targeted mutation run caught all 14 selected bugs, including nine new entries. The runner confirmed each by repeating its detector with and without the edit. This sample covers the changed behavior and does not give a score for the whole catalog.

## Measurements and follow-up

Five repeats of the same fast benchmark binary on a busy x86-64 host with SHA-NI gave these median MiB/s. The benchmark prints MB/s but divides by 1,048,576 (`src/bench/main.zig:39`). Build with `zig build bench -Doptimize=fast -Dcrypto=boringssl -Dtls=system_boringssl`.

| Input | Zig 0.17.1 | Varuna | System BoringSSL |
| --- | ---: | ---: | ---: |
| 256 KiB | 486 | 1,628 | 1,865 |
| 1 MiB | 488 | 1,694 | 1,865 |

Keep the independent Varuna implementation. These numbers cover hashing alone. The optional c-ares adapter waits in the calling thread (`src/io/dns_cares.zig:173`). A temporary loopback probe measured a 6 µs cache hit and a 50.3 ms wait with a silent server and a 50 ms test timeout. Check event-loop progress during a missed lookup before expanding its use.

In standalone probes, [llhttp 9.5.0](https://github.com/nodejs/llhttp/releases/tag/release/v9.5.0) and [zttp HTTP/1](https://github.com/Kludex/zttp/blob/54c75e55c35f41e5d536bf13f4e2c711eb566a6e/src/core/h1/reader.zig) each parsed a POST and three response bodies (length, chunked with trailer, EOF) across 240 fragment sizes in total per parser. llhttp built unchanged. The zttp probe isolated HTTP/1, updated four table initializers and excluded incompatible reader and writer tests for Zig 0.17.1. Before adoption compare memory, ownership and framing behavior in `src/io/http_executor.zig:1345`, including web-seed target buffers, redirects and connection reuse. No parser was integrated.
