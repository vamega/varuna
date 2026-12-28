# Native macOS daemon checks — 2026-12-28

## What changed

- dns_varlink.parseReply now reads systemd Varlink address-family values as Linux wire constants, 2 and 10, independent of the host sockaddr ABI. Darwin uses 30 for AF_INET6, which had caused scoped IPv6 replies to be skipped.
- The socket-activation grouping test now uses SO_REUSEADDR and a wildcard bind for its duplicate-port case. Darwin only configures 127.0.0.1 on lo0; the previous 127.0.0.2 test bind correctly failed with EADDRNOTAVAIL.
- Added a mutation that changes the Varlink IPv6 family value to Darwin’s 30; the existing interface-selection test catches it on every host.

## What was learned

- Native kqueue_posix and kqueue_mmap test steps pass, and the default Mac daemon builds. The previous systemd failure was a fixture assumption, not an errno conversion defect.
- A full native zig build test -j2 run exposed additional web-seed and pooled-writer test failures; those are being investigated separately.

## Validation

- zig build test-kqueue-posix-io -j2
- zig build test-kqueue-mmap-io -j2
- zig build -j2
- Focused Mac unit filters for c-ares Varlink rejects malformed frames and picks the requested interface, and the sockets of systemd are divided by their port
- zig build -j2 test-mutants -- varlink-uses-macos-af-inet6 — caught by the Varlink interface-selection test.

## Key references

- src/io/dns_varlink.zig:60
- src/daemon/systemd.zig:87
- tests/mutants.zon:5304
