# Formal Verification & C FFI Memory Checks

This directory holds executable formal proofs and models across three complementary
pillars — **Lean 4** (unbounded inductive proofs), **TLA+ / TLC** (bounded reactive
interleavings & temporal liveness), and **Z3** (fixed-width `QF_BV` & `Optimize`
bounds) — alongside a repeatable Valgrind C FFI check.

All four suites run inside the `formal` Nix dev shell:

```sh
nix develop .#formal
zig build verify-lean
zig build verify-tla
zig build verify-z3
zig build test-valgrind
```

`zig build verify` runs all four automatically inside `nix develop .#formal` and
skips them gracefully (with a `.#formal` hint) when `lean`, `tlc`, `z3`, or
`valgrind` are not on `PATH`.

## Division of Labor

| Pillar | Directory / Tool | Best Suited For |
|---|---|---|
| **Interactive Theorem Proving** | `formal/lean/` (`lean4`, std-only, **no Mathlib**) | Unbounded inductive & algebraic proofs (`∀ N`), unified `io_uring` `LoanHolder` Rely-Guarantee ownership, `SimIO`↔`RealIO` refinement, refcount conservation, intrusive data structures, and frozen protocol/math specs |
| **Model Checking** | `formal/tla/` (`tlc`) | Bounded finite-state reactive interleavings, lock/condvar worker races, re-entrant callbacks, and temporal liveness/deadlock checking under weak fairness |
| **SMT Solving** | `formal/z3/` (`z3` + Python) | Exhaustive 32/64-bit `QF_BV` bit-twiddling, struct-layout alignment/overflow checks, and `Optimize` synthesis of exact minimal overflow thresholds |

---

## Lean 4 Proofs (`formal/lean/`)

Pure stdlib Lean 4 (4.29.1, zero Mathlib, completely offline). `zig build verify-lean`
enforces three gates:

1. **Live provenance check** (`-- @provenance: commit=... files=[...] symbols=[...]`):
   every module under `formal/lean/Varuna/` must cite existing Zig source files and
   live symbols in those files.
2. **Kernel check (`lake -d formal/lean build`)**: compiles every proof with zero errors
   and zero warnings.
3. **Zero-`sorry` / standard-axioms-only audit (`CheckAxioms.lean`)**: forbids user
   `axiom` declarations in `Varuna/` and verifies all 113 audited top-level theorems
   depend only on Lean's core axioms (`propext`, `Classical.choice`, `Quot.sound`)
   plus built-in `bv_decide` LRAT reflection where bitvector SAT is used.

Each module pairs positive safety/correctness theorems with **non-vacuity bug
witness theorems** proving that removing key guards breaks the stated invariant.

| Module | Code Modeled | What Is Proved |
|---|---|---|
| `Varuna/IoContract.lean` | `src/io/{io_interface,real_io,sim_io,kernel_loans}.zig` | 16-item `io_uring` kernel-loan contract: unbounded scatter-gather regions, 2-CQE `deadline_parts`, multishot `F_MORE`, `closeSocket` vs bare `close`, `cancel` races, persistent `tick()` failure + bare-`close` UAF bug witness |
| `Varuna/LoanHolder.lean` | `src/io/{io_interface,kernel_loans,buffer_pools}.zig`, `src/net/utp_packet_pool.zig` | Shared `RefPool` (arbitrary heterogeneous sizes, No-UAF, exclusive-mutation `refs==1`, zero-leak quiescence), `GenHandle` monotonic ABA rejection, and compositional `LoanHolder` Rely-Guarantee theorem |
| `Varuna/SimRefinement.lean` | `src/io/{real_io,sim_io,io_interface}.zig` | Behavioral refinement `RealIO` vs `SimIO` (`Hostility.severe`) + 3 explicit gap witnesses (`deadline_parts` 2-CQE, `BlockingOpPool` split, SQ-full `SHUT_RDWR` fallback) |
| `Varuna/Instances/SeedCache.lean` | `src/io/{seed_handler,event_loop,buffer_pools}.zig` | Unbounded refcounted `PieceBuffer` cache across arbitrary `N`, heterogeneous `16 KiB–8 MiB+` sizes, exact window range keys (`PieceIndex × base × len`), uncached oversized completion, `read_followers`, `removeTorrent`, Phase 2→3 drain, anti-deadlock + 2 bug witnesses *(supersedes `SeedCache.tla`)* |
| `Varuna/Instances/UtpSharedPacket.lean` | `src/io/utp_handler.zig`, `src/net/{utp,utp_packet_pool,utp_manager}.zig` | Unbounded manager generations, arbitrary sockets/manager, `u64` `GenHandle` ABA safety, `isShared` (`refs==1`) header-mutation safety, `sendmsg` error rollback + 3 bug witnesses *(supersedes `UtpSharedPacket.tla`)* |
| `Varuna/Instances/FileHandles.lean` | `src/storage/writer.zig` | Refcounted `FileHandles` across `PieceStore` and arbitrarily many sequential abandoned `SyncContext` waits (No-Use-After-Close, No-Double-Close, zero fd leak) + 2 bug witnesses |
| `Varuna/Instances/RpcClientSlot.lean` | `src/rpc/server.zig` | Arbitrary-`N`, arbitrary-generation `.free`/`.open`/`.closing` slab safety across all 4 `ClientOp`s (`recv`, `send`, `pause`, `cancel`) + bug witness |
| `Varuna/Instances/TorrentStoreWriter.lean` | `src/storage/torrent_store_writer.zig` | Arbitrary-ticket fail-closed soundness under OOM (`status(t)==.saved → actuallySaved(t)`), exact `destroy()` loss conservation + inverted-watermark bug witness |
| `Varuna/Merkle.lean` | `src/torrent/{merkle,missing_hashes}.zig`, `src/net/hash_exchange.zig` | Streaming `@ctz` `Climb` == bottom-up `MerkleTree` for all heights `k`, BEP 52 omitted-uncle completeness & collision-resistant soundness, `emptyPieceHash` zero-padding commutation, `MissingHashes` 512-chunk partition + omitted-uncle bug witness |
| `Varuna/Layout.lean` | `src/torrent/{layout,file_priority}.zig` | `firstFile` binary-search exactness, total multi-span file↔piece bijection with 0-length files & BEP 47 padding, `pieceInFile` inverse, `buildPieceMask` selective-download boundary completeness + 2 bug witnesses |
| `Varuna/FileOwners.lean` | `src/daemon/file_owners.zig`, `src/storage/manifest.zig` | XOR-set `Claims` soundness + non-interleaving bug witness, fixed `?[]const u8` `Candidates` alias-scan completeness + single-parent overwrite bug witness, manifest path containment |
| `Varuna/UtpSeq.lean` | `src/net/utp.zig` | `BitVec 16` (`bv_decide`) strict total order of `seqLessThan` on bounded windows `< 2^15` (+ antipodal/3-cycle witnesses), `seq % 256` reorder collision-freedom, SACK encode/decode roundtrip across `65535 → 0` wrap |
| `Varuna/DhtPeerStore.lean` | `src/dht/peer_store.zig` | Eviction loop termination in ≤ 2 steps, denormalized `held` exactness, backward-clock `sweep` witness & `max_expiry` soundness proof, adversarial minority-source anti-starvation + FIFO starvation witness |
| `Varuna/SmartBan.lean` | `src/net/smart_ban.zig`, `src/io/downloading_piece.zig` | Universal honest-peer-never-blamed soundness for `sentAlone` and `onPiecePassed` under multi-source assembly & OOM `.unknown` fallback + 2 bug witnesses |
| `Varuna/QueueManager.lean` | `src/daemon/queue_manager.zig` | `moveManyToEdge` permutation equivalence to repeated single moves (arbitrary duplicates/missing hashes, `.top`/`.bottom`), `enforce` slot-oracle non-flapping invariance + forward-scan bug witness |
| `Varuna/HugePageCache.lean` | `src/storage/huge_page_cache.zig` | Real `List Range` coalescing/partition invariants, `allocFromFreeRange`/`insert_index`/`collapseTail` (≤1 pop), **pigeonhole proof `free_ranges.length ≤ outstanding`**, infallible `free()` & tight `(n+out+1)/2` bound + 2 bug witnesses *(supersedes `proof1` induction/BMC)* |
| `Varuna/DownloadPool.lean` | `src/io/downloading_piece.zig` | Arbitrary `(N, B)` intrusive `next : Fin N → Option (Fin N)` acyclic chain disjointness across `releasePayload`, `takePayload`, `trim`, `clearPayloads` + bug witness *(supersedes `proof2` abstraction/BMC)* |
| `Varuna/BuffersAndBitfield.lean` | `src/io/buffer_pools.zig`, `src/bitfield.zig`, `src/rpc/scratch.zig` | `VectoredSendState.advance` arbitrary-length byte conservation, `Bitfield.hasAny` full byte-skipping loop equivalence, `SmallSendPool` `first`-cursor + mask preservation, `UInt64`-exact `TieredArena` alloc/resize/reset + 2 bug witnesses *(supersedes `proof3`/`proof4` stateful checks)* |

---

## TLA+ / TLC Models (`formal/tla/`)

Each model pairs positive proof configs (must exit `0`) with negative historical
counterexample configs checked for exact TLC violation exit codes (`11` deadlock,
`12` invariant + expected invariant name, `13` liveness — syntax/config exit `150`
always fails):

| Model | Code Modeled | Proof Configs (must pass) | Counterexample Configs (exact violation) |
|---|---|---|---|
| `RpcClientSlot.tla` | `src/rpc/server.zig` (4-op `.free`/`.open`/`.closing` slab with `cancel_op`, `outside_io`, inline/async `closeSocket`, `deinit` `pause_cancelled`) | `RpcClientSlot_fix_slab.cfg`, `RpcClientSlot_fix_slab_gen3.cfg` (7 safety invs + `ShutdownTermination` liveness) | `RpcClientSlot_bug_safety.cfg` (`NoUAF`), `_bug_reset.cfg` (`NoResetInFlight`), `_bug_doubleclose.cfg` (`NoDoubleClose`), `_bug_hang.cfg` (deadlock), `_bug_uncancelled_pause.cfg` (deadlock) |
| `BlockingOpPool.tla` | `src/io/posix_file_pool.zig` (concurrent workers executing `msync` vs ticket-ordered `resize`/`unmap`/`close`/`cancelPendingAt`) | `BlockingOpPool_fix.cfg` (5 safety invs + `WorkDrains` liveness, 49k states) | `BlockingOpPool_bug_close_overtakes.cfg` (`NoStaleFdAccess`), `_bug_cancel_unmaps_early.cfg` (`NoUseAfterUnmap`), `_bug_deadlock.cfg` (deadlock) |

---

## Z3 SMT Proofs (`formal/z3/`)

Focused strictly on fixed-width `QF_BV` arithmetic, alignment, struct layouts,
and `Optimize` minimal threshold synthesis:

| Script | Code Modeled | What Is Proved |
|---|---|---|
| `proof1_huge_page_cache.py` | `src/storage/huge_page_cache.zig` | 32/64-bit `QF_BV` + `Optimize` exact `init(capacity)` `alignForward` overflow bounds across 4 KiB and 16 KiB page sizes |
| `proof2_download_pool_and_blocks.py` | `src/io/downloading_piece.zig`, `src/torrent/{blocks,metainfo}.zig` | 32/64-bit symbolic `MetadataLayout.init(u16)` alignment/overflow, current `blocks.blockCount` (`(ps - 1) / bs + 1`), `max_piece_length` / 512 MiB v2 optimality, `isWholeBlock` `div`/`rem` equivalence & `BlockRef` partition |
| `proof3_arenas_and_pools.py` | `src/rpc/scratch.zig`, `src/io/buffer_pools.zig`, `src/net/utp_packet_pool.zig` | `TieredArena.ownsSlice` alignment + necessity & `Optimize` shrink amplification, symbolic 32/64-bit `VectoredSendLayout`, `SmallSendPool` tail mask / `@ctz` / `Optimize` OOB CEX, `UtpPacketPool` `countSmall` / `growMixed` / fixed 32+64-bit `growForClass` (`maxInt(usize)` cap) |
| `proof4_bitfield_and_caps.py` | `src/bitfield.zig`, `src/io/protocol.zig`, `src/torrent/{metainfo,piece_tracker,missing_hashes}.zig` | `Bitfield.byteCount`, protocol spare-bit shift & `expected_len >= 1`, `hasAny` `u32`-wrap CEX & `u64`-stride `QF_BV`, `max_piece_count` downstream memory ceilings (all 4 `PieceTracker` bitfields ≤ 5 MiB, `MissingHashes` ≤ 65 MiB), `MissingHashes.init` `u64` `alignForward` |
| `proof5_ledbat_and_layout.py` | `src/net/ledbat.zig`, `src/torrent/layout.zig` | `Ledbat.onAck` historical `i64` overflow SAT CEX & fixed `i128` overflow-free bounds, `Layout` `u64` `(n - 1) / pl + 1` ceiling division wrap-freedom |

---

## Valgrind C FFI Check (`zig build test-valgrind`)

Zig's `DebugAllocator` backs small allocations with mmap slabs without Valgrind
`MEMPOOL` client requests, so Valgrind is blind to Zig-managed heap UAFs (those
are caught instead by `LoanCheckingAllocator`, `src/sim/daemon/memory.zig`, and
`DebugAllocator` itself). Valgrind **does** track every C `malloc`/`free` across
the linked C libraries (`BoringSSL`, `llhttp`, `c-ares`, and `sqlite3`).

`zig build test-valgrind` builds `src.root` and `tests.all` with
`-Dcpu=baseline -Dcrypto=stdlib` (avoiding native x86 SHA-NI instructions that
Valgrind's VEX decoder rejects with `SIGILL`) and runs Memcheck
(`--leak-check=full --show-leak-kinds=definite,possible --track-origins=yes --error-exitcode=99`)
over the C FFI test suites. It excludes `io.dns_cares.TestLookup`, which
intentionally inspects a custom `pthread_attr_setstack` buffer after
`pthread_join` (marked no-access by Valgrind on thread exit).

## Modeling Caveats

Formal models verify abstract transition systems and mathematical algorithms
corresponding to the Zig code (an explicit exception to `STYLE.md`'s rule against
testing a separate copy in executable tests). Whenever a modeled state machine,
allocator, or algorithm changes in `src/`, update the matching spec/proof, update
its `-- @provenance:` header, and re-run the suite in `nix develop .#formal`.
