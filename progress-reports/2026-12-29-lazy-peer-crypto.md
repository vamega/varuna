# Lazy peer crypto state (WT23 / Item #5B)

## What changed
- `Peer.crypto` in `src/io/types.zig` is now `?*mse.PeerCrypto = null` instead of storing a 524-byte `PeerCrypto` inline in every one of the 4,096 peer slots.
- Added `Peer.isEncrypted`, `Peer.encryptBuf`, `Peer.decryptBuf`, `Peer.installCrypto` and `Peer.clearCrypto`. Plaintext installation allocates nothing; installing over an existing encrypted peer reuses its allocation.
- TCP and uTP MSE completion now installs crypto fail-closed: `installCrypto` OOM disconnects immediately instead of continuing an RC4-negotiated stream as plaintext. MSE fallback (TCP and uTP redial) clears old cipher state.
- Peer cleanup, quarantine completion, slot reuse and `EventLoop.deinit` free crypto exactly once. `metadata_handler` keeps its value-typed `PeerCrypto` consumer unchanged.
- Updated direct `.crypto` readers/writers, stale mutant strings, and the existing tests that inspected the peer slot directly.

## Size result
- `@sizeOf(Peer)`: **2216 -> 1696 bytes** (**-520 bytes/peer**), keeping `@sizeOf(mse.PeerCrypto) == 524`.
- At `max_peers = 4096`, the plaintext event loop saves **2,129,920 bytes (~2.03 MiB)**.

## Verification
- New unit/`EventLoopOf(SimIO)` tests cover zero-allocation plaintext handshakes, independent fragmented tx/rx RC4 state, CPU-independent Peer lifetime cleanup (disconnect, quarantine, slot reuse, teardown), OOM fail-closed on TCP/uTP initiator+responder, and fallback cipher clearing.
- New mutants `peer-crypto-oom-continues-plaintext` and `peer-crypto-fallback-keeps-cipher` both caught in `tests/mutants-caught-by.tsv`.
- `zig fmt --check`, `zig build test-fast` (src.root 1675 passed/10 skipped; tests.all 1088 passed/4 skipped), `zig build check-all`, and `zig build test-mutants -- --check` pass.
- Alternating ReleaseFast encrypted TCP seed-burst check (CPU time median, 4 ABBA rotations): within 3% of baseline; checksums identical. Wall-clock median was 0.4051 s baseline vs 0.4157 s after (-2.54% throughput, host load 25); CPU-time median was 0.386 s vs 0.3835 s (+0.65% throughput).

## Key code references
- `src/io/types.zig`: lazy field and helper methods
- `src/io/peer_handler.zig`, `src/io/utp_handler.zig`: MSE install, fail-closed OOM, fallback clear
- `src/io/event_loop.zig`: cleanup and teardown
- `src/io/peer_steps.zig`, `src/io/seed_handler.zig`, `src/daemon/session_manager.zig`: helper call sites
- `tests/sim_mse_handshake_test.zig`, `tests/utp_link_test.zig`: slot/cipher updates
