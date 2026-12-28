# Formal Verification & C FFI Memory Checks

This directory holds executable formal models (TLA+ / TLC) and SMT proofs (Z3)
covering Varuna's async ownership state machines, custom allocators, and
protocol bounds, alongside a repeatable Valgrind C FFI check.

All three suites run inside the `formal` Nix dev shell:

```sh
nix develop .#formal
zig build verify-tla
zig build verify-z3
zig build test-valgrind
```

`zig build verify` runs these automatically inside `nix develop .#formal` and
skips them gracefully when `tlc`, `z3`, or `valgrind` are not on `PATH`.

## TLA+ / TLC Models (`formal/tla/`)

Each model verifies both **positive proof configs** (current `main` — must pass
with 0 invariant/liveness violations) and **historical counterexample configs**
(modeling bugs fixed on 2026-12-27 — must fail with a counterexample, confirming
the invariants are non-vacuous):

| Model | Code Modeled | Proof Configs (must pass) | Counterexample Configs (must fail) |
|---|---|---|---|
| `RpcClientSlot.tla` | `src/rpc/server.zig` (`ApiClient` `.free`/`.open`/`.closing` slab, `closeListener`, `pause_op` cancel, `deinit`) | `RpcClientSlot_fix_slab.cfg`, `RpcClientSlot_fix_slab_gen3.cfg` (7 safety invs + `ShutdownTermination` liveness) | `RpcClientSlot_bug_safety.cfg`, `RpcClientSlot_bug_reset.cfg`, `RpcClientSlot_bug_doubleclose.cfg`, `RpcClientSlot_bug_hang.cfg` |
| `SeedCache.tla` | `src/io/seed_handler.zig`, `src/io/event_loop.zig` (refcounted `QueuedBlockResponse`, `PieceBuffer` refcounts, `removeTorrent`, shutdown) | `SeedCache_refcounted.cfg`, `SeedCache_refcounted_3buf.cfg` (10 invariants, 455k states) | `SeedCache_bug.cfg`, `SeedCache_bug_deadlock.cfg` |
| `UtpSharedPacket.tla` | `src/io/utp_handler.zig`, `src/net/utp.zig`, `src/net/utp_packet_pool.zig`, `src/net/utp_manager.zig` (shared DATA packets, in-place retransmit guard, listener replacement) | `UtpSharedPacket.cfg`, `UtpSharedPacket_3sends.cfg` (9 invariants, 468k states) | — |

## Z3 SMT Proofs (`formal/z3/`)

| Script | Code Modeled | What Is Proved |
|---|---|---|
| `proof1_huge_page_cache.py` | `src/storage/huge_page_cache.zig` | Inductive range-partition & coalescing invariants, `ensureUnusedCapacity(outstanding + 1)` sufficiency, tightest capacity bound, and O(1) neighbor non-overlap & `init` overflow guards |
| `proof2_download_pool_and_blocks.py` | `src/io/downloading_piece.zig`, `src/torrent/blocks.zig`, `src/torrent/metainfo.zig` | `DownloadPool` index-recycling disjointness (`U ∪ F = [0, |U|+|F|)`), `trim()` safety, `MetadataLayout` alignment/no-overflow on 32/64-bit, `max_piece_length` bounds, and `isWholeBlock` pairwise-disjoint ownership |
| `proof3_arenas_and_pools.py` | `src/rpc/scratch.zig`, `src/io/buffer_pools.zig`, `src/net/utp_packet_pool.zig` | `TieredArena` `ownsSlice` header alignment exactness + inner-shrink counterexample & fix, `VectoredSendLayout` & `advance()` safety, `SmallSendPool` tail mask & `release` bounds, `UtpPacketPool` `countSmall`/`growMixed` budget math |
| `proof4_bitfield_and_caps.py` | `src/bitfield.zig`, `src/io/protocol.zig`, `src/torrent/metainfo.zig`, `src/torrent/missing_hashes.zig`, `src/rpc/scratch.zig` | Overflow-free `Bitfield.byteCount`, `Bitfield.hasAny` `u64` stride, exact spare-bit formula, `max_piece_count` downstream memory ceilings (`PieceTracker` ≤ 5 MiB, `MissingHashes` ≤ 65 MiB), `MissingHashes.init` `u64` `alignForward`, and `TieredArena` alignment-padding cap preservation |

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

Formal models verify abstract transition systems corresponding to the Zig code;
they do not parse Zig ASTs or LLVM IR directly. Whenever a modeled state machine
or allocator changes in `src/`, update the matching spec/proof and re-run the
suite in `nix develop .#formal`.
