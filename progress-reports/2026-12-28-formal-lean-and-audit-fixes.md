# Lean 4 Formal Verification Suite, TLA+/Z3 Hardening, and Codebase Fixes

## What Changed and Why

### 1. Lean 4 Verification Suite (`formal/lean/`, `zig build verify-lean`)
Added `pkgs.lean4` (4.29.1, std-only, zero Mathlib) to `flake.nix` `devShells.formal`, wired `zig build verify-lean` into `build.zig`, `src/automation/formal.zig`, `src/automation/main.zig`, and `src/automation/verify.zig`, and built **18 verified Lean 4 modules** (107 audited top-level theorems in `CheckAxioms.lean`, zero `sorry`, zero warnings, standard core + built-in `bv_decide` axioms only):

- **Unified `io_uring` `IoContract` + `LoanHolder` + `SimIO`/`RealIO` refinement:**
  - `Varuna/IoContract.lean` & `Varuna/LoanHolder.lean`: formalizes `src/io/io_interface.zig`'s 16-item contract, `RefPool` (arbitrary heterogeneous sizes, No-UAF, exclusive mutation `refs == 1`, zero-leak quiescence), and `GenHandle` ABA rejection.
  - `Varuna/SimRefinement.lean`: proves `SimIO` (`Hostility.severe`) covers core `RealIO` behaviors and documents 3 explicit gaps (`deadline_parts` 2-CQE interleaving, `BlockingOpPool` split, SQ-full `SHUT_RDWR` fallback).
  - `Varuna/Instances/{SeedCache,UtpSharedPacket,FileHandles,RpcClientSlot,TorrentStoreWriter}.lean`: unbounded proofs superseding `SeedCache.tla` (455k states at 3 uniform buffers) and `UtpSharedPacket.tla` (468k states at 2×2×3 with 0 bug configs), plus `PieceStore.FileHandles` arbitrary abandoned sync waits, arbitrary-`N` WebAPI slab safety, and `TorrentStoreWriter` arbitrary-ticket fail-closed soundness.
- **Frozen protocol & algorithm kernels (brand-new coverage):**
  - `Varuna/Merkle.lean` (BEP 52 streaming `@ctz` `Climb` == bottom-up `MerkleTree`, omitted-uncle soundness/completeness, zero-padding commutation, `MissingHashes` 512-chunk partition).
  - `Varuna/Layout.lean` (`firstFile` binary search, total v1/hybrid file↔piece bijection with 0-length files & BEP 47 padding, `buildPieceMask` boundary completeness).
  - `Varuna/FileOwners.lean` (XOR-set `Claims`, fixed `Candidates` alias-scan completeness, manifest path containment).
  - `Varuna/UtpSeq.lean` (`BitVec 16` `bv_decide` strict total order on `< 2^15` windows, `seq % 256` reorder collision-freedom, SACK roundtrip across wraparound).
  - `Varuna/DhtPeerStore.lean` (eviction termination in ≤ 2 steps, `held` exactness, backward-clock `sweep` soundness with `max_expiry`, adversarial minority-source anti-starvation).
  - `Varuna/SmartBan.lean` (honest-peer-never-blamed soundness for `sentAlone` and `onPiecePassed` under multi-source & OOM `.unknown` fallback).
  - `Varuna/QueueManager.lean` (`moveManyToEdge` permutation equivalence to repeated single moves, `enforce` slot-oracle non-flapping invariance).
- **Inductive allocator & buffer proofs migrated from Z3:**
  - `Varuna/HugePageCache.lean` (proves the pigeonhole lemma `free_ranges.length ≤ outstanding` that `proof1` had assumed, plus real `allocFromFreeRange`/`insert_index`/`collapseTail` loops and tight `(n+out+1)/2` capacity bound).
  - `Varuna/DownloadPool.lean` (real arbitrary-`(N, B)` intrusive `next[]` acyclic chain disjointness across `releasePayload`, `takePayload`, `trim`, `clearPayloads`).
  - `Varuna/BuffersAndBitfield.lean` (`VectoredSendState.advance` arbitrary-length byte conservation, `Bitfield.hasAny` full byte-skipping loop equivalence, `SmallSendPool` `first`-cursor + mask preservation, `UInt64`-exact `TieredArena`).

`src/automation/formal.zig:runLean` enforces live provenance checking (`-- @provenance:` headers verified against existing Zig files and symbols), rejects user `axiom` declarations, runs `lake -d formal/lean build`, and parses multi-line `#print axioms` output from `CheckAxioms.lean`.

### 2. TLA+ & Z3 Fixes and Re-Scoping
- **`formal/tla/RpcClientSlot.tla`**: Fixed write-only `pause_cancelled` bug (`PauseCqe` now requires `deiniting => pause_cancelled[s]`), added 4th async op `cancel_op`, `outside_io`, `ServerDeinit(sync_cqe)`, and `RpcClientSlot_bug_uncancelled_pause.cfg`.
- **`formal/tla/BlockingOpPool.tla`**: Added new TLA+ spec for `src/io/posix_file_pool.zig` concurrent worker `msync`/`resize`/`unmap`/`close`/`cancelPendingAt` ordering (`BlockingOpPool_fix.cfg`: 49,410 states, `WorkDrains` liveness + 3 historical bug counterexamples).
- **`src/automation/formal.zig`**: Tightened `runTla` negative checks to require exact TLC violation exit codes (`11` deadlock, `12` invariant + named invariant, `13` liveness) so syntax/config errors (exit `150`) can never pass as confirmed counterexamples.
- **Removed `SeedCache.tla` and `UtpSharedPacket.tla`** (superseded by unbounded Lean 4 proofs + non-vacuity witnesses).
- **Sharpened `formal/z3/proof1`–`proof4` + added `proof5_ledbat_and_layout.py`**: Removed superseded Python induction/BMC and tautological constant-pinned checks, fixed stale formulas (`blocks.zig:11`, `isWholeBlock`, `utp_packet_pool.zig:173` `maxInt(usize)`, 4 `PieceTracker` bitfields), generalized `HugePageCache.init` to 4 KiB/16 KiB pages and `VectoredSendLayout` to symbolic struct sizes, and verified `Ledbat.onAck` `i128` bounds and `Layout` `u64` ceiling division.

### 3. Real Codebase & Test Harness Bugs Fixed
- **`src/dht/peer_store.zig:27,69,182`** *(caught directly by proving `Varuna.DhtPeerStore` in Lean 4!)*: `sweep()` checked `self.next_expiry <= latest` (minimum expiry), letting an older peer hide a newer peer past `now + ttl` on a backward clock jump. Added `max_expiry` tracking, 2-peer regression test, and mutant `dht-peer-store-backward-clock-uses-min-expiry`.
- **`src/daemon/file_owners.zig:148-179`**: `Candidates.parent_for_name` stored only one parent per basename, overwriting earlier parents in multi-directory batches and allowing symlink aliases to skip `AliasScan`. Changed to `?[]const u8` (`null` = multiple candidate parents → always scan), added regression test and mutant `file-owners-candidate-overwrites-parent`.
- **`src/net/ledbat.zig:127-140`**: `window_factor * delay_factor` overflowed signed `i64` for small `target_delay_us` (`< 2801`) and large `bytes_acked`/`queuing_delay`. Widened intermediates to `i128`, clamped `increase`/`decrease` safely, added regression test, mutant `ledbat-gain-overflows-i64`, and Z3 proof.
- **`src/torrent/layout.zig:296,332,366`**: Switched `u64` ceiling divisions to `(n - 1) / piece_length + 1` (overflow-free across all `u64`), with regression test, mutant `layout-compute-piece-count-wraps-u64`, and Z3 proof.
- **`src/automation/mutants.zig:192-272`**: Fixed test-index drift between original and mutated binaries by resolving `mutated.names()` by test name (`mapIndicesByName`), fixing misattributions such as `removed-torrent-keeps-cached-buffer` in `tests/mutants-caught-by.tsv`.
- **`tests/rpc_arena_buggify_test.zig:100-108`**: Fixed dead-code `if (op < 5)` branch by rolling a separate `tier` so early-spill (`<= 8 KiB`) and cap-edge allocations actually run.
- **`src/storage/torrent_store_writer.zig:110,282-312`**: Replaced by-value recursive `clone` (which built a 13 KiB stack frame and emitted an LLVM `-0x3000(%rsp)` stack probe that failed `zig build test-valgrind`) with in-place `cloneInto`, bringing Valgrind C FFI memcheck to 0 errors / 0 bytes lost across 24M allocations.
- **`src/io/dns_cares_async_test.zig:107-125`**: Retried UDP+TCP port-0 binding on `error.AddressInUse` so parallel `verify` runs do not flake when another process holds the same TCP port.

## What Was Learned
- **Three formal tools have sharply distinct sweet spots in Varuna:** Lean 4 beats Z3 on any inductive data structure or loop (`HugePageCache`, `DownloadPool`, `Bitfield.hasAny`, `Merkle`, `Layout`) and beats TLA+ on algebraic refcount conservation (`SeedCache`, `UtpSharedPacket`), while TLA+ beats Lean on reactive multi-op/worker-thread interleavings with temporal liveness (`RpcClientSlot`, `BlockingOpPool`), and Z3 beats Lean on fast `QF_BV` + `Optimize` threshold synthesis.
- **Formalization catches real code bugs immediately:** Requiring an exact proof of `PeerStore.sweep`'s skip-guard exposed the 2-peer `next_expiry` vs `max_expiry` backward-clock bug that the existing 1-peer unit test could not see.
- **Z3 relational division matters:** Writing Euclidean division relationally (`q * d + r == x ∧ 0 <= r < d`) solved `proof5` in `<0.1 s` where symbolic `Int` division / 128-bit `UDiv` timed out.
- **Lean 4.29.1 `bv_decide` axioms:** `#print axioms` wraps long lists across lines and emits internal `._native.bv_decide.ax_*` reflection axioms; pairing multi-line parsing with a source-level ban on user `axiom` declarations keeps the axiom gate airtight.

## Remaining Issues / Follow-Up
- Consider closing the 3 documented `SimIO` vs `RealIO` behavioral gaps witnessed in `Varuna/SimRefinement.lean` (2-CQE `deadline_parts` interleaving, `BlockingOpPool` flush split, SQ-full `shutdown` fallback on `poll`).
- Run `zig build test-mutants` across all new mutants when the shared `.zig-cache/mutants` lock is idle if any batch run was deferred, and keep `formal/lean/` provenance commits updated when modeled files change.

## Key References
- `formal/README.md`, `formal/lean/Varuna.lean`, `formal/lean/CheckAxioms.lean`
- `src/automation/formal.zig`, `src/automation/mutants.zig:192-310`
- `formal/tla/RpcClientSlot.tla`, `formal/tla/BlockingOpPool.tla`
- `formal/z3/proof1_huge_page_cache.py` through `proof5_ledbat_and_layout.py`
- `src/dht/peer_store.zig:27,69,179-197`, `src/daemon/file_owners.zig:148-188`, `src/net/ledbat.zig:127-140`, `src/torrent/layout.zig:296,332,366`, `tests/rpc_arena_buggify_test.zig:100-108`
