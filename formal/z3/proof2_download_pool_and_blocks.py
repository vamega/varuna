#!/usr/bin/env python3
"""
Z3 SMT Proof 2: MetadataLayout Alignment/Overflow, Block Geometry (`blocks.zig`),
`max_piece_length` / v2 Power-of-2 Optimality, and `isWholeBlock` / `BlockRef`
Disjointness & Coverage (QF_BV + Optimize).

Note: The unbounded arbitrary-(N, B) intrusive linked-list (`next[]`) proof of
`DownloadPool` (`takePayload`, `releasePayload`, `trim`, `clearPayloads`) has
been migrated to kernel-checked Lean 4 in:
  `formal/lean/Varuna/DownloadPool.lean`

Provenance:
  - src/io/downloading_piece.zig (`MetadataLayout.init`, `isWholeBlock`, `markBlockReceived`)
  - src/torrent/blocks.zig (`blockCount`)
  - src/torrent/metainfo.zig (`max_piece_length`)
  - src/io/peer_policy.zig (`std.math.cast(u16, block_count)`)
"""

import sys
from z3 import (
    And,
    BitVec,
    BitVecVal,
    If,
    Int,
    Not,
    Optimize,
    Or,
    Solver,
    UDiv,
    UGE,
    UGT,
    ULE,
    ULT,
    URem,
    ZeroExt,
    sat,
    unsat,
)


def expect_unsat(solver: Solver, desc: str) -> None:
    res = solver.check()
    if res != unsat:
        print(f"  [FAIL] {desc}: expected UNSAT, got {res}: {solver.model()}", flush=True)
        sys.exit(1)
    print(f"  [PASS / UNSAT] {desc}", flush=True)


def prove_metadata_layout() -> None:
    print("=== 2.1 MetadataLayout.init(count: u16) — 64-bit & 32-bit symbolic QF_BV ===")
    for bits in (64, 32):
        s = Solver()
        count = BitVec(f"count_{bits}", 16)
        count_u = ZeroExt(bits - 16, count)

        sz_dp = BitVec(f"sz_dp_{bits}", bits)
        al_dp = BitVec(f"al_dp_{bits}", bits)
        sz_bi = BitVec(f"sz_bi_{bits}", bits)
        al_bi = BitVec(f"al_bi_{bits}", bits)
        sz_del = BitVec(f"sz_del_{bits}", bits)
        al_del = BitVec(f"al_del_{bits}", bits)

        s.add(Or(al_bi == 1, al_bi == 2, al_bi == 4, al_bi == 8))
        s.add(Or(al_del == 1, al_del == 2, al_del == 4, al_del == 8))
        s.add(Or(al_dp == 4, al_dp == 8, al_dp == 16))
        s.add(UGE(al_dp, al_bi), UGE(al_dp, al_del))
        s.add(UGT(sz_dp, 0), ULE(sz_dp, 256), (sz_dp & (al_dp - 1)) == 0)
        s.add(UGT(sz_bi, 0), ULE(sz_bi, 8), (sz_bi & (al_bi - 1)) == 0)
        s.add(UGT(sz_del, 0), ULE(sz_del, 32), (sz_del & (al_del - 1)) == 0)

        base = BitVec(f"base_{bits}", bits)
        s.add((base & (al_dp - 1)) == 0)

        W = bits + 16
        c_w = ZeroExt(16, count_u)
        sz_dp_w = ZeroExt(16, sz_dp)
        sz_bi_w = ZeroExt(16, sz_bi)
        sz_del_w = ZeroExt(16, sz_del)
        al_del_w = ZeroExt(16, al_del)
        max_u = BitVecVal((1 << bits) - 1, W)

        bi_bytes_w = c_w * sz_bi_w
        end_w = sz_dp_w + bi_bytes_w
        align_sum_w = end_w + (al_del_w - 1)
        offset_w = align_sum_w & ~(al_del_w - 1)
        del_bytes_w = c_w * sz_del_w
        size_w = offset_w + del_bytes_w

        base_w = ZeroExt(16, base)
        s.add(ULE(base_w + size_w, max_u))

        bad = Or(
            UGT(bi_bytes_w, max_u),
            UGT(end_w, max_u),
            UGT(align_sum_w, max_u),
            UGT(del_bytes_w, max_u),
            UGT(size_w, max_u),
            ULT(end_w, sz_dp_w),
            ULT(offset_w, end_w),
            ULT(size_w, offset_w),
            (base_w & (ZeroExt(16, al_dp) - 1)) != 0,
            ((base_w + sz_dp_w) & (ZeroExt(16, al_bi) - 1)) != 0,
            ((base_w + offset_w) & (al_del_w - 1)) != 0,
            (size_w - offset_w) != c_w * sz_del_w,
        )
        s.add(bad)
        expect_unsat(
            s,
            f"MetadataLayout.init(count: u16) ({bits}-bit): zero overflow, non-overlapping, aligned",
        )


def prove_blocks_and_piece_length() -> None:
    print("=== 2.2 blocks.blockCount & metainfo.max_piece_length ===")
    BLOCK_SIZE = 16384
    MAX_V1 = 65535 * BLOCK_SIZE
    MAX_V2 = 512 * 1024 * 1024
    MAX_U32 = (1 << 32) - 1

    # 1. Exact historical u32 overflow threshold of old `(piece_size + block_size) - 1`
    ps = BitVec("ps", 32)
    opt1 = Optimize()
    opt1.add(UGT(ZeroExt(32, ps) + BitVecVal(BLOCK_SIZE, 64), BitVecVal(MAX_U32, 64)))
    opt1.minimize(ps)
    assert opt1.check() == sat
    assert opt1.model()[ps].as_long() == (1 << 32) - BLOCK_SIZE
    print(f"  [SAT  / THRESHOLD] Old `(piece_size + 16384) - 1` wraps at piece_size = {hex((1<<32) - BLOCK_SIZE)}")

    # 2. Prove CURRENT `blocks.blockCount` (`(piece_size - 1) / block_size + 1`, blocks.zig:11)
    #    is exact and overflow-free for ALL u32 piece_size > 0 and ALL u32 block_size > 0.
    s_cur = Solver()
    ps_i, bs_i, q, r, qe, re = Int("ps"), Int("bs"), Int("q"), Int("r"), Int("qe"), Int("re")
    s_cur.add(
        ps_i >= 1, ps_i <= MAX_U32,
        bs_i >= 1, bs_i <= MAX_U32,
        ps_i - 1 == q * bs_i + r, r >= 0, r < bs_i,
        ps_i + bs_i - 1 == qe * bs_i + re, re >= 0, re < bs_i,
    )
    s_cur.add(Or(q + 1 != qe, q + 1 < 1, q + 1 > MAX_U32))
    expect_unsat(s_cur, "Current blocks.blockCount `(ps - 1) / bs + 1` exact & wrap-free for all u32 > 0")

    # 3. Exact u16 truncation threshold (`65535 * 16384 + 1`)
    opt2 = Optimize()
    ps2 = BitVec("ps2", 32)
    bc2 = UDiv(ZeroExt(32, ps2) - 1, BitVecVal(BLOCK_SIZE, 64)) + 1
    opt2.add(UGT(ps2, 0), UGT(bc2, BitVecVal(65535, 64)))
    opt2.minimize(ps2)
    assert opt2.check() == sat
    assert opt2.model()[ps2].as_long() == MAX_V1 + 1
    print(f"  [SAT  / THRESHOLD] u16 block_count overflows at piece_size = {MAX_V1 + 1:,} (65535 * 16384 + 1)")

    # 4. Prove `piece_length <= max_piece_length` guarantees `1 <= blockCount <= 65535`
    #    and `block_index * 16384 < piece_size` with zero u32 overflow.
    s_cap = Solver()
    pl = BitVec("pl", 32)
    psz = BitVec("psz", 32)
    bi = BitVec("bi", 32)
    bs_w = BitVecVal(BLOCK_SIZE, 64)
    pl_w, psz_w, bi_w = ZeroExt(32, pl), ZeroExt(32, psz), ZeroExt(32, bi)
    s_cap.add(UGT(pl, 0), ULE(pl, BitVecVal(MAX_V1, 32)))
    s_cap.add(UGT(psz, 0), ULE(psz, pl))
    bc_exact = UDiv(psz_w - 1, bs_w) + 1
    s_cap.add(ULT(bi_w, bc_exact))
    consumed_w = bi_w * bs_w
    s_cap.add(
        Or(
            bc_exact == 0,
            UGT(bc_exact, BitVecVal(65535, 64)),
            UGT(consumed_w, BitVecVal(MAX_U32, 64)),
            UGE(consumed_w, psz_w),
        )
    )
    expect_unsat(s_cap, f"piece_length <= {MAX_V1:,} guarantees 1 <= blockCount <= 65535 and valid offsets")

    # 5. Prove 512 MiB is the exact maximum power-of-2 piece length for v2/hybrid torrents.
    s_v2 = Solver()
    pl2 = BitVec("pl2", 32)
    s_v2.add(pl2 != 0, (pl2 & (pl2 - 1)) == 0, UGT(pl2, BitVecVal(MAX_V2, 32)))
    bc_v2 = UDiv(ZeroExt(32, pl2) - 1, bs_w) + 1
    s_v2.add(ULE(bc_v2, BitVecVal(65535, 64)))
    expect_unsat(s_v2, "Every power-of-2 piece_length > 512 MiB exceeds 65535 blocks (512 MiB optimal)")


def prove_is_whole_block_and_partition() -> None:
    print("=== 2.3 isWholeBlock equivalence & BlockRef partition (QF_BV) ===")
    BS = 16384

    # 1. Exact equivalence of Zig's actual guard (`downloading_piece.zig:138-139, 251-254`):
    #    `(block_offset / 16384 == block_index && block_offset % 16384 == 0)`
    #    <=> `block_offset == block_index * 16384` (for all block_index <= 65535).
    s_eq = Solver()
    bo = BitVec("block_offset", 32)
    bi = BitVec("block_index", 32)
    bs32 = BitVecVal(BS, 32)
    s_eq.add(ULE(bi, BitVecVal(65535, 32)))
    zig_guard = And(UDiv(bo, bs32) == bi, URem(bo, bs32) == BitVecVal(0, 32))
    mul_form = ZeroExt(32, bo) == ZeroExt(32, bi) * BitVecVal(BS, 64)
    s_eq.add(zig_guard != mul_form)
    expect_unsat(s_eq, "isWholeBlock div/rem guard <=> exact block_offset == block_index * 16384")

    # 2. Prove P1 (in-bounds & positive), P2 (pairwise disjoint), P3 (complete coverage)
    blen = BitVec("blen", 64)
    btot = BitVec("btot", 64)
    i = BitVec("i", 64)
    j = BitVec("j", 64)
    x = BitVec("x", 64)
    bs = BitVecVal(BS, 64)

    base_constraints = [
        UGT(blen, 0),
        ULE(blen, BitVecVal(65535 * BS, 64)),
        btot == UDiv(blen - 1, bs) + 1,
    ]

    def blk_off(idx):
        return idx * bs

    def blk_len(idx):
        rem = blen - blk_off(idx)
        return If(ULT(rem, bs), rem, bs)

    def blk_end(idx):
        return blk_off(idx) + blk_len(idx)

    s_p1 = Solver()
    s_p1.add(base_constraints)
    s_p1.add(ULT(i, btot))
    s_p1.add(
        Not(
            And(
                ULT(blk_off(i), blen),
                UGT(blk_len(i), 0),
                ULE(blk_len(i), bs),
                ULE(blk_end(i), blen),
                ULE(blk_end(i), BitVecVal((1 << 32) - 1, 64)),
            )
        )
    )
    expect_unsat(s_p1, "BlockRef (P1): in-bounds, positive len <= 16384, zero u32/usize overflow")

    s_p2 = Solver()
    s_p2.add(base_constraints)
    s_p2.add(ULT(i, btot), ULT(j, btot), i != j)
    s_p2.add(ULT(blk_off(i), blk_end(j)), ULT(blk_off(j), blk_end(i)))
    expect_unsat(s_p2, "BlockRef (P2): pairwise-disjoint block byte ranges for ALL i != j")

    s_p3 = Solver()
    s_p3.add(base_constraints)
    s_p3.add(ULT(x, blen))
    owner_i = UDiv(x, bs)
    s_p3.add(Not(And(ULT(owner_i, btot), ULE(blk_off(owner_i), x), ULT(x, blk_end(owner_i)))))
    expect_unsat(s_p3, "BlockRef (P3): complete buffer coverage for EVERY byte x in [0, buf_len)")


if __name__ == "__main__":
    prove_metadata_layout()
    prove_blocks_and_piece_length()
    prove_is_whole_block_and_partition()
    print("\nALL PROOF 2 CHECKS PASSED")
