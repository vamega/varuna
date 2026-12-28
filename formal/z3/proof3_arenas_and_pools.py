#!/usr/bin/env python3
"""
Z3 SMT Proof 3: Fixed-Width Bitvector Alignment, Layout, Bit-Twiddling & Budget Proofs
for TieredArena, VectoredSendLayout, SmallSendPool, and UtpPacketPool.

Note: Stateful/inductive proofs (arbitrary-length `VectoredSendState.advance()`
byte conservation, `SmallSendPool.first` cursor induction, and UInt64-exact
`TieredArena` alloc/resize/reset preservation) have been migrated to
kernel-checked Lean 4 in:
  `formal/lean/Varuna/BuffersAndBitfield.lean`

This script retains the pure QF_BV + Optimize checks where Z3 shines:
  3.1 TieredArena.ownsSlice vs vtableAlloc header-size alignment + Optimize shrink amplification
  3.2 VectoredSendLayout symbolic 32/64-bit alignment/overflow + Optimize threshold
  3.3 SmallSendPool tail mask, @ctz / word&(word-1), and Optimize OOB counterexample
  3.4 UtpPacketPool countSmall (exact 4-iteration tightness), growMixed + addSlab, and
      the fixed 32/64-bit growForClass (`maxInt(usize)` cap at utp_packet_pool.zig:173).
"""

import sys
from z3 import (
    And,
    BitVec,
    BitVecVal,
    BoolVal,
    Extract,
    If,
    Int,
    IntVal,
    Ints,
    Not,
    Optimize,
    Or,
    Solver,
    Sum,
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


def prove_tiered_arena_bv() -> None:
    print("=== 3.1 TieredArena.ownsSlice alignment & Optimize shrink amplification ===")
    for bits in (64, 32):
        s = Solver()
        log2_user = BitVec("log2_user", bits)
        log2_node = BitVec("log2_node", bits)
        s.add(ULE(log2_user, 12), ULE(log2_node, 12))
        align_bytes = BitVecVal(1, bits) << log2_user
        node_align = BitVecVal(1, bits) << log2_node

        sz_node = BitVec("sz_node", bits)
        s.add(UGT(sz_node, 0), ULE(sz_node, 4096), (sz_node & (node_align - 1)) == 0)

        hdr_alloc = (sz_node + (align_bytes - 1)) & ~(align_bytes - 1)
        eff_align = If(UGT(node_align, align_bytes), node_align, align_bytes)
        hdr_owns = (sz_node + (eff_align - 1)) & ~(eff_align - 1)

        req_len = BitVec("req_len", bits)
        total = hdr_alloc + req_len
        s.add(UGE(total, hdr_alloc))
        user_len_owns = total - hdr_owns

        raw_ptr = BitVec("raw_ptr", bits)
        s.add((raw_ptr & (eff_align - 1)) == 0, UGE(raw_ptr + total, raw_ptr))
        user_ptr_alloc = raw_ptr + hdr_alloc
        user_ptr_owns = raw_ptr + hdr_owns

        s.add(
            Or(
                hdr_alloc != hdr_owns,
                user_len_owns != req_len,
                user_ptr_alloc != user_ptr_owns,
                (user_ptr_alloc & (align_bytes - 1)) != 0,
            )
        )
        expect_unsat(s, f"TieredArena ownsSlice == vtableAlloc header_size ({bits}-bit)")

    # Confirm necessity of `@sizeOf(SpillNode) % @alignOf(SpillNode) == 0`
    s_nec = Solver()
    lu, ln, szn = BitVec("lu", 64), BitVec("ln", 64), BitVec("szn", 64)
    s_nec.add(ULE(lu, 12), ULE(ln, 12), UGT(szn, 0), ULE(szn, 4096))
    ab, na = BitVecVal(1, 64) << lu, BitVecVal(1, 64) << ln
    ha = (szn + (ab - 1)) & ~(ab - 1)
    ea = If(UGT(na, ab), na, ab)
    ho = (szn + (ea - 1)) & ~(ea - 1)
    s_nec.add(ha != ho)
    assert s_nec.check() == sat
    print("  [SAT  / NECESSITY] Confirmed @sizeOf(SpillNode) % @alignOf(SpillNode) == 0 is required")

    # Optimize worst-case single-shrink cap bypass of the historical bug (`slab_bytes - 1`)
    opt_max = Optimize()
    sb_v, cb_v = 4096, 4096
    l1, l2, nl1, l3 = Ints("l1 l2 nl1 l3")
    opt_max.add(l1 > 0, l2 > 0, l1 + l2 <= sb_v, nl1 >= 0, nl1 < l1)
    u3 = nl1 + l2
    opt_max.add(l3 > 0, l3 <= cb_v - u3, l1 + l2 + l3 > sb_v)
    excess = (l1 + l2 + l3) - cb_v
    opt_max.maximize(excess)
    assert opt_max.check() == sat
    assert opt_max.model().eval(excess).as_long() == sb_v - 1
    print(f"  [SAT  / OPTIMIZE] Historical non-tail shrink worst-case excess = {sb_v - 1} (slab_bytes - 1)")


def prove_vectored_send_layout() -> None:
    print("=== 3.2 VectoredSendLayout — symbolic 32/64-bit QF_BV & Optimize threshold ===")
    for bits in (64, 32):
        W = bits + 16
        max_u = BitVecVal((1 << bits) - 1, W)

        # Symbolic struct sizes/alignments (instead of brittle hardcoded struct sizes)
        s = Solver()
        bc = BitVec(f"bc_{bits}", bits)
        base = BitVec(f"base_{bits}", bits)
        sz_st, al_st = BitVec(f"sz_st_{bits}", bits), BitVec(f"al_st_{bits}", bits)
        sz_iov, al_iov = BitVec(f"sz_iov_{bits}", bits), BitVec(f"al_iov_{bits}", bits)
        sz_ref, al_ref = BitVec(f"sz_ref_{bits}", bits), BitVec(f"al_ref_{bits}", bits)
        sz_hd = BitVecVal(13, bits)

        s.add(ULE(bc, 512))
        s.add(Or(al_st == 4, al_st == 8, al_st == 16))
        s.add(Or(al_iov == 4, al_iov == 8))
        s.add(Or(al_ref == 4, al_ref == 8))
        s.add(UGE(al_st, al_iov), UGE(al_st, al_ref))
        s.add(UGT(sz_st, 0), ULE(sz_st, 512), (sz_st & (al_st - 1)) == 0)
        s.add(UGT(sz_iov, 0), ULE(sz_iov, 32), (sz_iov & (al_iov - 1)) == 0)
        s.add(UGT(sz_ref, 0), ULE(sz_ref, 16), (sz_ref & (al_ref - 1)) == 0)
        s.add((base & (al_st - 1)) == 0)

        bc_w, base_w = ZeroExt(16, bc), ZeroExt(16, base)
        sz_st_w, al_st_w = ZeroExt(16, sz_st), ZeroExt(16, al_st)
        sz_hd_w = ZeroExt(16, sz_hd)
        sz_iov_w, al_iov_w = ZeroExt(16, sz_iov), ZeroExt(16, al_iov)
        sz_ref_w, al_ref_w = ZeroExt(16, sz_ref), ZeroExt(16, al_ref)

        hdr_bytes_w = sz_hd_w * bc_w
        iov_bytes_half_w = sz_iov_w * bc_w
        iov_bytes_w = iov_bytes_half_w * 2
        ref_bytes_w = sz_ref_w * bc_w

        t1 = sz_st_w
        t2 = t1 + hdr_bytes_w
        iov_align_sum = t2 + (al_iov_w - 1)
        iov_off = iov_align_sum & ~(al_iov_w - 1)
        t3 = iov_off + iov_bytes_w
        ref_align_sum = t3 + (al_ref_w - 1)
        ref_off = ref_align_sum & ~(al_ref_w - 1)
        t4 = ref_off + ref_bytes_w

        s.add(ULE(base_w + t4, max_u))
        s.add(
            Or(
                UGT(hdr_bytes_w, max_u),
                UGT(iov_bytes_half_w, max_u),
                UGT(iov_bytes_w, max_u),
                UGT(ref_bytes_w, max_u),
                UGT(t2, max_u),
                UGT(iov_align_sum, max_u),
                UGT(t3, max_u),
                UGT(ref_align_sum, max_u),
                UGT(t4, max_u),
                ULT(iov_off, t2),
                ULT(ref_off, t3),
                ULT(t4, ref_off),
                ((base_w + iov_off) & (al_iov_w - 1)) != 0,
                ((base_w + ref_off) & (al_ref_w - 1)) != 0,
            )
        )
        expect_unsat(
            s,
            f"VectoredSendLayout ({bits}-bit, symbolic sizes, bc <= 512): zero overflow, disjoint, aligned",
        )


def prove_small_send_pool_bv() -> None:
    print("=== 3.3 SmallSendPool tail mask, @ctz, & Optimize OOB CEX ===")
    # 3A: Tail mask exactness
    s = Solver()
    sc = BitVec("slot_count", 32)
    k = BitVec("k", 32)
    s.add(ULE(sc, 65536))
    free_len = UDiv(sc + 63, 64)
    tail = sc & 63
    s.add(ULT(k, free_len * 64))
    word_idx = UDiv(k, 64)
    bit_pos = ZeroExt(32, k & 63)
    all_ones = BitVecVal((1 << 64) - 1, 64)
    tail_mask = (BitVecVal(1, 64) << ZeroExt(32, tail)) - 1
    word_val = If(And(tail != 0, word_idx == free_len - 1), tail_mask, all_ones)
    bit_is_set = ((word_val >> bit_pos) & 1) == 1
    s.add(bit_is_set != ULT(k, sc))
    expect_unsat(s, "SmallSendPool.init tail mask sets EXACT bits 0..slot_count-1 for all slot_count <= 65536")

    # 3B: alloc() @ctz / word&(word-1)
    s_al = Solver()
    sc, first, word, c = BitVec("sc", 32), BitVec("first", 32), BitVec("word", 64), BitVec("ctz", 64)
    s_al.add(UGT(sc, 0), ULE(sc, 65536))
    fl = UDiv(sc + 63, 64)
    s_al.add(ULT(first, fl), word != 0)
    tail = sc & 63
    valid_mask = If(
        And(first == fl - 1, tail != 0),
        (BitVecVal(1, 64) << ZeroExt(32, tail)) - 1,
        BitVecVal((1 << 64) - 1, 64),
    )
    s_al.add((word & ~valid_mask) == 0)
    s_al.add(ULT(c, 64), ((word >> c) & 1) == 1, (word & ((BitVecVal(1, 64) << c) - 1)) == 0)
    idx = first * 64 + Extract(31, 0, c)
    word_after = word & (word - 1)
    s_al.add(
        Or(
            UGE(idx, sc),
            UGT(idx, 65535),
            (word_after & ~valid_mask) != 0,
            word_after != (word ^ (BitVecVal(1, 64) << c)),
        )
    )
    expect_unsat(s_al, "SmallSendPool.alloc(): idx < slot_count, fits u16, word&(word-1) clears exact @ctz bit")

    # 3C: Minimal OOB counterexample without `assert(slot < slot_count)`
    opt_c = Optimize()
    sc_c, slot_cap, bad_slot = BitVec("sc_c", 32), BitVec("slot_cap", 32), BitVec("bad_slot", 16)
    opt_c.add(UGT(sc_c, 0), ULE(sc_c, 65536), slot_cap == 64)
    fl_c = UDiv(sc_c + 63, 64)
    bs_32 = ZeroExt(16, bad_slot)
    opt_c.add(UGE(bs_32, sc_c), ULT(UDiv(bs_32, 64), fl_c))
    opt_c.minimize(sc_c)
    opt_c.minimize(bad_slot)
    assert opt_c.check() == sat
    assert opt_c.model()[sc_c].as_long() == 1 and opt_c.model()[bad_slot].as_long() == 1
    print("  [SAT  / OPTIMIZE] Minimal unguarded release OOB: slot_count=1, bad_slot=1")


def prove_utp_packet_pool_budget() -> None:
    print("=== 3.4 UtpPacketPool countSmall, growMixed + addSlab, & fixed growForClass ===")
    SMALL_BINS = [64, 128, 256, 512]
    CYCLE = sum(SMALL_BINS)  # 960

    def model_count_small_bv(counts_in, budget, unroll=4):
        q = UDiv(budget, CYCLE)
        counts = [counts_in[i] + q for i in range(4)] + [counts_in[4]]
        left = URem(budget, CYCLE)
        for _ in range(unroll):
            still = UGE(left, 64)
            for i, cap in enumerate(SMALL_BINS):
                take = And(still, UGE(left, cap))
                left = If(take, left - cap, left)
                counts[i] = If(take, counts[i] + 1, counts[i])
                still = take
        return counts, budget - left, UGE(left, 64)

    def model_count_small_int(counts_in, budget, unroll=4):
        q = budget / CYCLE
        counts = [counts_in[i] + q for i in range(4)] + [counts_in[4]]
        left = budget % CYCLE
        for _ in range(unroll):
            still = left >= 64
            for i, cap in enumerate(SMALL_BINS):
                take = And(still, left >= cap)
                left = If(take, left - cap, left)
                counts[i] = If(take, counts[i] + 1, counts[i])
                still = take
        return counts, budget - left, left >= 64

    # Remainder loop QF_BV (all rem in [0, 959]) + exactness of 4-iteration bound
    s_rem = Solver()
    rem16 = BitVec("rem16", 16)
    s_rem.add(ULT(rem16, CYCLE))
    c_r, used_r, needs_5th = model_count_small_bv([BitVecVal(0, 16)] * 5, rem16, unroll=4)
    s_rem.add(Or(needs_5th, Sum([c_r[i] * SMALL_BINS[i] for i in range(4)]) != used_r, UGT(used_r, rem16)))
    expect_unsat(s_rem, "countSmall remainder loop QF_BV (rem < 960): <=4 iters & exact byte sum")

    s_3 = Solver()
    b3 = BitVec("b3", 16)
    _, _, needs_4th = model_count_small_bv([BitVecVal(0, 16)] * 5, b3, unroll=3)
    s_3.add(needs_4th, ULT(b3, CYCLE))
    assert s_3.check() == sat
    print(f"  [SAT  / TIGHTNESS] countSmall requires 4th iteration (e.g. rem = {s_3.model()[b3]})")

    for bits in (64, 32):
        MAX_USIZE = (1 << bits) - 1
        MAX_U64 = (1 << 64) - 1

        s_cs = Solver()
        b_int = Int(f"cs_b_{bits}")
        s_cs.add(0 <= b_int, b_int <= MAX_USIZE)
        c1, used, needs_5th = model_count_small_int([IntVal(0)] * 5, b_int, unroll=4)
        s_cs.add(
            Or(
                needs_5th,
                Sum([c1[i] * SMALL_BINS[i] for i in range(4)]) != used,
                used > b_int,
                Sum([c1[i] for i in range(4)]) > MAX_USIZE,
                *[c1[i] > MAX_USIZE for i in range(4)],
            )
        )
        expect_unsat(s_cs, f"countSmall full domain ({bits}-bit): <=4 iters, exact sum, zero overflow")

        for caller in ("preallocate", "growForClass_lazy"):
            s_gm = Solver()
            init_b, max_b, chunk_b, cap_b, mtu, cls = Ints(
                f"init_{caller}_{bits} max_{caller}_{bits} chunk_{caller}_{bits} "
                f"cap_{caller}_{bits} mtu_{caller}_{bits} cls_{caller}_{bits}"
            )
            s_gm.add(
                0 <= init_b, init_b <= MAX_U64,
                0 <= max_b, max_b <= MAX_U64,
                0 <= chunk_b, chunk_b <= MAX_U64,
                0 <= cap_b, cap_b <= max_b,
                1 <= mtu, mtu <= MAX_USIZE,
            )
            cls_cap = If(cls == 0, 64, If(cls == 1, 128, If(cls == 2, 256, If(cls == 3, 512, mtu))))
            if caller == "preallocate":
                capped = If(init_b < max_b, init_b, max_b)
                s_gm.add(capped > cap_b)
                budget_64 = capped - cap_b
                has_first = False
            else:
                s_gm.add(cap_b == 0, 0 <= cls, cls <= 4)
                rem_cfg = max_b - cap_b
                s_gm.add(rem_cfg >= cls_cap)
                mx = If(cls_cap > chunk_b, cls_cap, chunk_b)
                budget_64 = If(rem_cfg < mx, rem_cfg, mx)
                has_first = True

            s_gm.add(budget_64 <= MAX_USIZE)
            rem = budget_64
            counts = [IntVal(0) for _ in range(5)]
            underflow_first = BoolVal(False)
            if has_first:
                underflow_first = rem < cls_cap
                counts = [If(cls == i, IntVal(1), IntVal(0)) for i in range(5)]
                rem = rem - cls_cap

            do_q = rem >= 8 * mtu
            c_q, used_q, n5_q = model_count_small_int(counts, rem / 4, unroll=4)
            counts_1 = [If(do_q, c_q[i], counts[i]) for i in range(5)]
            underflow_q = And(do_q, rem < used_q)
            rem_1 = If(do_q, rem - used_q, rem)

            mtu_add, rem_mod = Int(f"mtu_add_{caller}_{bits}"), Int(f"rem_mod_{caller}_{bits}")
            s_gm.add(mtu_add >= 0, 0 <= rem_mod, rem_mod < mtu, mtu_add * mtu + rem_mod == rem_1)
            counts_2 = counts_1[:4] + [counts_1[4] + mtu_add]
            counts_f, _, n5_r = model_count_small_int(counts_2, rem_mod, unroll=4)

            caps = [64, 128, 256, 512, mtu]
            term_bytes = [counts_f[i] * caps[i] for i in range(5)]
            total_bytes = Sum(term_bytes)
            s_gm.add(
                Or(
                    underflow_first, underflow_q, n5_q, n5_r,
                    *[c > MAX_USIZE for c in counts_f],
                    *[tb > MAX_USIZE for tb in term_bytes],
                    total_bytes > MAX_USIZE,
                    Sum(counts_f) > MAX_USIZE,
                    total_bytes > max_b - cap_b,
                    cap_b + total_bytes > MAX_U64,
                )
            )
            expect_unsat(s_gm, f"growMixed + addSlab ({caller}, {bits}-bit full domain): zero overflow")

        # 4C: Verify CURRENT `growForClass` (`@min(..., maxInt(usize))` at utp_packet_pool.zig:173)
        s_gfc = Solver()
        max_b, cap_b, chunk_b, mtu, cls = Ints(
            f"gmax_{bits} gcap_{bits} gchunk_{bits} gmtu_{bits} gcls_{bits}"
        )
        s_gfc.add(
            0 < cap_b, cap_b <= max_b, max_b <= MAX_U64,
            0 <= chunk_b, chunk_b <= MAX_U64,
            1 <= mtu, mtu <= MAX_USIZE,
            0 <= cls, cls <= 4,
        )
        req = If(cls == 0, 64, If(cls == 1, 128, If(cls == 2, 256, If(cls == 3, 512, mtu))))
        rem_64 = max_b - cap_b
        s_gfc.add(rem_64 >= req)
        mx = If(req > chunk_b, req, chunk_b)
        cap_mx = If(mx < MAX_USIZE, mx, MAX_USIZE)
        budget_64 = If(rem_64 < cap_mx, rem_64, cap_mx)
        q_64, r_64 = Ints(f"q64_{bits} r64_{bits}")
        s_gfc.add(q_64 >= 0, 0 <= r_64, r_64 < req, q_64 * req + r_64 == budget_64)
        cnt = If(q_64 < 1024, q_64, 1024)
        prod_bytes = cnt * req
        s_gfc.add(Or(cnt < 1, prod_bytes > MAX_USIZE, prod_bytes > rem_64, cap_b + prod_bytes > MAX_U64))
        expect_unsat(s_gfc, f"Current growForClass (`maxInt(usize)` cap) + addSlab ({bits}-bit): zero overflow")


if __name__ == "__main__":
    prove_tiered_arena_bv()
    prove_vectored_send_layout()
    prove_small_send_pool_bv()
    prove_utp_packet_pool_budget()
    print("\nALL PROOF 3 CHECKS PASSED")
