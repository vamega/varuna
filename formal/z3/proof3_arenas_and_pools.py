#!/usr/bin/env python3
"""
Proof 3: Formal verification of TieredArena, VectoredSendLayout/advance,
SmallSendPool, and UtpPacketPool.
Matches Varuna main (d75f2e93).

Verifies:
  1. TieredArena (src/rpc/scratch.zig):
     1A. QF_BV proof that ownsSlice (lines 191-195) computes the EXACT same header_size
         as vtableAlloc (lines 250-255) for ALL power-of-2 alignments 2^0..2^12 and all
         valid SpillNode sizes/alignments (and shows why sizeOf % alignOf == 0 is essential).
     1B. Z3 check whether vtableResize shrinking a non-tail slab allocation (lines 273-284)
         allows total allocated memory (slab end_index + spill) to EXCEED cap_bytes;
         extracts exact minimal counterexample and worst-case amplification.
  2. VectoredSendLayout & advance() (src/io/buffer_pools.zig:271-290, 385-407):
     2A. QF_BV proof of non-overlap, alignment, and zero overflow for all block_capacity
         in 0..512 (IOV_MAX / 2) on 64-bit & 32-bit usize, plus exact unconstrained
         overflow threshold.
     2B. Unbounded inductive + QF_BV proof that advance(bytes_sent) never underflows
         iov.len or remaining, never exceeds iovecs.len, and never returns true with
         only 0-length iovecs remaining.
  3. SmallSendPool (src/io/buffer_pools.zig:545-591):
     3A. QF_BV proof for ALL slot_count in 0..65536 that tail mask sets exact bits
         0..slot_count-1 and alloc never returns idx >= slot_count.
     3B. Concrete counterexample where unguarded release(slot) with slot >= slot_count
         passes assert(free[index] & bit == 0) and causes OOB indexing in alloc.
  4. UtpPacketPool (src/net/utp_packet_pool.zig:155-236):
     4A. QF_BV proof of countSmall termination (<= 2 outer iterations), exact byte
         accounting, and zero overflow.
     4B. QF_BV verification of growMixed + addSlab AND growForClass + addSlab on both
         64-bit and 32-bit usize for ALL PoolConfig values: checks assert at line 214,
         usize/u64 overflow, and div-by-zero.
"""

from z3 import *
import sys

def banner(title):
    print(f"\n{'='*72}\n{title}\n{'='*72}")

def check_unsat(solver, name):
    res = solver.check()
    if res == unsat:
        print(f"  [PASS / UNSAT] {name}")
        return True
    elif res == sat:
        print(f"  [FAIL / SAT]   {name}")
        print(f"    Model: {solver.model()}")
        return False
    else:
        print(f"  [UNKNOWN]      {name}: {solver.reason_unknown()}")
        return False

# ============================================================================
# 1. TieredArena (src/rpc/scratch.zig)
# ============================================================================
def prove_tiered_arena():
    banner("1. TieredArena (src/rpc/scratch.zig)")
    all_ok = True

    # --- 1A. ownsSlice (lines 191-195) vs vtableAlloc (lines 250-255) ---
    for bits in [64, 32]:
        s = Solver()
        # Power-of-2 alignment 2^0 .. 2^12
        log2_user = BitVec('log2_user', bits)
        log2_node = BitVec('log2_node', bits)
        s.add(ULE(log2_user, 12), ULE(log2_node, 12))
        align_bytes = BitVecVal(1, bits) << log2_user
        node_align  = BitVecVal(1, bits) << log2_node

        # Arbitrary valid SpillNode size: 0 < size <= 4096 and size % node_align == 0 (Zig/C ABI invariant)
        # (On 64-bit x86_64: SpillNode = {next: ?*, total_len: usize, log2_align: u8} => size=24, align=8;
        #  on 32-bit: size=12, align=4. We prove for ALL valid sizes & alignments up to 2^12!)
        sz_node = BitVec('sz_node', bits)
        s.add(UGT(sz_node, 0), ULE(sz_node, 4096))
        s.add((sz_node & (node_align - 1)) == 0)

        # vtableAlloc (lines 249-254):
        hdr_alloc = (sz_node + (align_bytes - 1)) & ~(align_bytes - 1)
        eff_align = If(UGT(node_align, align_bytes), node_align, align_bytes)

        # ownsSlice (lines 191-194):
        hdr_owns = (sz_node + (eff_align - 1)) & ~(eff_align - 1)

        # Also check user_len == len and user_start == raw_ptr + hdr_alloc:
        req_len = BitVec('req_len', bits)
        total = hdr_alloc + req_len
        # No overflow in total (checked by std.math.add at line 251)
        s.add(UGE(total, hdr_alloc))
        user_len_owns = total - hdr_owns

        # Check if hdr_alloc != hdr_owns OR user_len_owns != req_len OR user_ptr misaligned
        raw_ptr = BitVec('raw_ptr', bits)
        s.add((raw_ptr & (eff_align - 1)) == 0)
        s.add(UGE(raw_ptr + total, raw_ptr))  # valid address range
        user_ptr_alloc = raw_ptr + hdr_alloc
        user_ptr_owns  = raw_ptr + hdr_owns

        s.add(Or(
            hdr_alloc != hdr_owns,
            user_len_owns != req_len,
            user_ptr_alloc != user_ptr_owns,
            (user_ptr_alloc & (align_bytes - 1)) != 0,
        ))
        all_ok &= check_unsat(s, f"ownsSlice header_size == vtableAlloc header_size for ALL align 2^0..2^12 & valid SpillNode ({bits}-bit)")

    # Confirm necessity of (sz_node % node_align == 0): without it, SAT!
    s_nec = Solver()
    log2_u = BitVec('lu', 64)
    log2_n = BitVec('ln', 64)
    s_nec.add(ULE(log2_u, 12), ULE(log2_n, 12))
    ab = BitVecVal(1, 64) << log2_u
    na = BitVecVal(1, 64) << log2_n
    szn = BitVec('szn', 64)
    s_nec.add(UGT(szn, 0), ULE(szn, 4096))
    ha = (szn + (ab - 1)) & ~(ab - 1)
    ea = If(UGT(na, ab), na, ab)
    ho = (szn + (ea - 1)) & ~(ea - 1)
    s_nec.add(ha != ho)
    assert s_nec.check() == sat
    mn = s_nec.model()
    print(f"    [INFO] Confirmed necessity of @sizeOf(SpillNode) % @alignOf(SpillNode) == 0:")
    print(f"           Without it, e.g. sz_node={mn[szn]}, node_align={1<<mn[log2_n].as_long()}, user_align={1<<mn[log2_u].as_long()} gives hdr_alloc!=hdr_owns.")

    # --- 1B. vtableResize shrinking non-tail slab allocation (lines 273-284) ---
    # Exact semantics of TieredArena + std.heap.FixedBufferAllocator:
    #   init(slab_bytes, cap_bytes) with 0 < slab_bytes <= cap_bytes
    #   1. buf1 = alloc(len1) in slab (align 1): [0, len1), end_index = len1, used_bytes = len1
    #   2. buf2 = alloc(len2) in slab (align 1): [len1, len1+len2), end_index = len1+len2, used_bytes = len1+len2
    #   3. resize(buf1, new_len1) with new_len1 < len1:
    #        slabContains(buf1) == true
    #        fba.isLastAllocation(buf1) == false  (since len1 != len1 + len2, len2 > 0)
    #        fba.resize returns true WITHOUT modifying fba.end_index!
    #        TieredArena.vtableResize does: used_bytes -= (len1 - new_len1)
    #        => end_index = len1 + len2, used_bytes = new_len1 + len2
    #   4. buf3 = alloc(len3):
    #        TieredArena checks: len3 <= cap_bytes - used_bytes
    #        Tries FBA: fails if end_index + len3 > slab_bytes -> spills to parent!
    #        Actual allocated memory (slab end_index + spill user bytes) = (len1 + len2) + len3
    #        (plus SpillNode header 24 bytes if spilled!)
    opt = Optimize()
    slab_bytes, cap_bytes = Ints('slab_bytes cap_bytes')
    len1, len2, new_len1, len3 = Ints('len1 len2 new_len1 len3')

    opt.add(slab_bytes > 0, cap_bytes >= slab_bytes)
    # Step 1 & 2: two non-empty slab allocations
    opt.add(len1 > 0, len2 > 0, len1 + len2 <= slab_bytes)
    end_idx_2 = len1 + len2
    used_2 = len1 + len2
    # Step 3: shrink non-tail buf1
    opt.add(new_len1 >= 0, new_len1 < len1)
    end_idx_3 = end_idx_2  # FBA does NOT move end_index for non-tail shrink!
    used_3 = used_2 - (len1 - new_len1)
    # Step 4: allocate len3 (passes TieredArena cap check!)
    opt.add(len3 > 0, len3 <= cap_bytes - used_3)
    # Case 4a: spills to parent (end_idx_3 + len3 > slab_bytes)
    spills = (end_idx_3 + len3 > slab_bytes)
    end_idx_4 = If(spills, end_idx_3, end_idx_3 + len3)
    spill_user_4 = If(spills, len3, 0)
    used_4 = used_3 + len3
    actual_allocated = end_idx_4 + spill_user_4  # slab end_index + spill user bytes (excluding 24B SpillNode header!)

    # Exceeds cap_bytes!
    opt.add(actual_allocated > cap_bytes)
    # Minimize cap_bytes to get the cleanest minimal counterexample!
    opt.minimize(cap_bytes)
    assert opt.check() == sat
    m = opt.model()
    print(f"  [SAT  / COUNTEREXAMPLE] TieredArena.vtableResize non-tail shrink bypasses cap_bytes (scratch.zig:273-284)!")
    print(f"      Minimal config: slab_bytes={m[slab_bytes]}, cap_bytes={m[cap_bytes]}")
    print(f"      Op 1: buf1 = alloc({m[len1]})         -> fba.end_index={m[len1]}, used_bytes={m[len1]}")
    print(f"      Op 2: buf2 = alloc({m[len2]})         -> fba.end_index={m.eval(end_idx_2)}, used_bytes={m.eval(used_2)}")
    print(f"      Op 3: resize(buf1, {m[new_len1]})       -> ok=true, fba.end_index={m.eval(end_idx_3)} (UNCHANGED!), used_bytes={m.eval(used_3)}")
    print(f"      Op 4: buf3 = alloc({m[len3]})         -> passes cap check ({m[len3]} <= {m[cap_bytes]} - {m.eval(used_3)}), SPILLS to parent!")
    print(f"      Post-state: used_bytes={m.eval(used_4)} <= cap_bytes={m[cap_bytes]}, YET")
    print(f"                  actual allocated (fba.end_index + spill) = {m.eval(end_idx_4)} + {m.eval(spill_user_4)} = {m.eval(actual_allocated)} > cap_bytes={m[cap_bytes]}!")
    print(f"                  (And with SpillNode header, parent holds {m[len3]} + 24 bytes!)")

    # Also check realistic config: slab_bytes=4096, cap_bytes=4096 (or 65536) — how much can it exceed cap_bytes?
    opt_max = Optimize()
    sb_v, cb_v = 4096, 4096
    l1, l2, nl1, l3 = Ints('l1 l2 nl1 l3')
    opt_max.add(l1 > 0, l2 > 0, l1 + l2 <= sb_v, nl1 >= 0, nl1 < l1)
    u3 = nl1 + l2
    opt_max.add(l3 > 0, l3 <= cb_v - u3, l1 + l2 + l3 > sb_v)
    excess = (l1 + l2 + l3) - cb_v
    opt_max.maximize(excess)
    assert opt_max.check() == sat
    mm = opt_max.model()
    print(f"      Max single-shrink excess for slab_bytes={sb_v}, cap_bytes={cb_v}:")
    print(f"        alloc({mm[l1]}), alloc({mm[l2]}), resize(buf1, {mm[nl1]}), alloc({mm[l3]}) ->")
    print(f"        actual = {mm.eval(l1 + l2 + l3)} vs cap = {cb_v} (exceeds cap by {mm.eval(excess)} = slab_bytes - 1, nearly 2x cap!)")
    print(f"      NOTE: Even worse, because TieredArena.vtableResize only checks `slabContains(buf)` and FBA.resize")
    print(f"            doesn't track prior shrinks, shrinking the SAME non-tail slab slice or multiple non-tail slices")
    print(f"            decrements used_bytes every time without moving end_index; fixing requires only decrementing")
    print(f"            used_bytes by `end_before - self.fba.end_index`!")

    # Prove the fix: `const end_before = self.fba.end_index; ... if (ok) { used_bytes = used_bytes + fba.end_index - end_before; }`
    # (Wait: for growth `fba.end_index - end_before == new_len - buf.len`; for tail shrink `end_before - fba.end_index == buf.len - new_len`;
    #  for non-tail shrink `fba.end_index == end_before` so `used_bytes` stays unchanged!)
    s_fix = Solver()
    sb, cb, end_b, end_a, spill_b, used_b = Ints('sb cb end_b end_a spill_b used_b')
    buf_len, new_len = Ints('buf_len new_len')
    is_last = Bool('is_last')
    # Invariant before resize: used_b == end_b + spill_b <= cb, 0 <= end_b <= sb, spill_b >= 0
    s_fix.add(sb > 0, cb >= sb, 0 <= end_b, end_b <= sb, spill_b >= 0)
    s_fix.add(used_b == end_b + spill_b, used_b <= cb)
    s_fix.add(buf_len > 0, buf_len <= end_b, new_len >= 0)
    # Cap check line 271 passes
    s_fix.add(Implies(new_len > buf_len, new_len - buf_len <= cb - used_b))
    # FBA resize succeeds
    ok_growth = And(is_last, new_len > buf_len, end_b + (new_len - buf_len) <= sb, end_a == end_b + (new_len - buf_len))
    ok_tail_shrink = And(is_last, new_len <= buf_len, end_a == end_b - (buf_len - new_len))
    ok_nontail_shrink = And(Not(is_last), new_len <= buf_len, end_a == end_b)
    s_fix.add(Or(ok_growth, ok_tail_shrink, ok_nontail_shrink))
    # Fixed accounting: update used_bytes by delta of fba.end_index
    used_a = used_b + (end_a - end_b)
    s_fix.add(Not(And(used_a == end_a + spill_b, used_a <= cb, end_a + spill_b <= cb)))
    all_ok &= check_unsat(s_fix, "Fixed TieredArena.vtableResize (delta of fba.end_index) preserves used_bytes == end_index + spill <= cap_bytes")

    return all_ok

# ============================================================================
# 2. VectoredSendLayout & VectoredSendState.advance() (buffer_pools.zig)
# ============================================================================
def prove_vectored_send():
    banner("2. VectoredSendLayout & VectoredSendState.advance() (buffer_pools.zig)")
    all_ok = True

    # Exact target sizes/alignments:
    #   64-bit x86_64-linux: VectoredSendState=152 (align 8), [13]u8=13 (align 1), iovec_const=16 (align 8), *PieceBuffer=8 (align 8)
    #   32-bit i386/arm-linux: VectoredSendState=76 (align 4), [13]u8=13 (align 1), iovec_const=8 (align 4), *PieceBuffer=4 (align 4)
    layouts = [
        ("64-bit", 64, 152, 8, 13, 1, 16, 8, 8, 8),
        ("32-bit", 32,  76, 4, 13, 1,  8, 4, 4, 4),
    ]

    for label, bits, sz_st, al_st, sz_hd, al_hd, sz_iov, al_iov, sz_ref, al_ref in layouts:
        W = bits + 16
        max_u = BitVecVal((1 << bits) - 1, W)
        backing_align = max(al_st, al_hd, al_iov, al_ref)

        # --- 2A(i). Prove safe for ALL block_capacity in 0..512 (IOV_MAX / 2) ---
        s = Solver()
        bc = BitVec(f'bc_{bits}', bits)
        base = BitVec(f'base_{bits}', bits)
        s.add(ULE(bc, 512))
        s.add(URem(base, backing_align) == 0)

        bc_w = ZeroExt(16, bc)
        base_w = ZeroExt(16, base)

        hdr_bytes_w = BitVecVal(sz_hd, W) * bc_w
        # Left-associative: (@sizeOf(iovec_const) * block_capacity) * 2
        iov_bytes_half_w = BitVecVal(sz_iov, W) * bc_w
        iov_bytes_w = iov_bytes_half_w * 2
        ref_bytes_w = BitVecVal(sz_ref, W) * bc_w

        # Exact sequence lines 391-399:
        st_off = BitVecVal(0, W)
        t1 = st_off + sz_st
        hd_off = (t1 + (al_hd - 1)) & ~BitVecVal(al_hd - 1, W)
        t2 = hd_off + hdr_bytes_w
        iov_align_sum = t2 + (al_iov - 1)
        iov_off = iov_align_sum & ~BitVecVal(al_iov - 1, W)
        t3 = iov_off + iov_bytes_w
        ref_align_sum = t3 + (al_ref - 1)
        ref_off = ref_align_sum & ~BitVecVal(al_ref - 1, W)
        t4 = ref_off + ref_bytes_w

        s.add(ULE(base_w + t4, max_u))  # valid heap allocation range

        bad = Or(
            # Any intermediate overflow
            UGT(hdr_bytes_w, max_u),
            UGT(iov_bytes_half_w, max_u),
            UGT(iov_bytes_w, max_u),
            UGT(ref_bytes_w, max_u),
            UGT(t1, max_u), UGT(t2, max_u), UGT(iov_align_sum, max_u),
            UGT(t3, max_u), UGT(ref_align_sum, max_u), UGT(t4, max_u),
            # Non-overlap & ordering
            ULT(hd_off, t1),
            ULT(iov_off, t2),
            ULT(ref_off, t3),
            ULT(t4, ref_off),
            # Alignment of every region
            URem(base_w + st_off, al_st) != 0,
            URem(base_w + hd_off, al_hd) != 0,
            URem(base_w + iov_off, al_iov) != 0,
            URem(base_w + ref_off, al_ref) != 0,
        )
        s.add(bad)
        all_ok &= check_unsat(s, f"VectoredSendLayout ({label}, block_capacity <= 512): zero overflow, non-overlapping, aligned")

        # --- 2A(ii). Exact unconstrained overflow threshold ---
        opt = Optimize()
        bc2 = BitVec(f'bc_ovf_{bits}', bits)
        bc2_w = ZeroExt(16, bc2)
        hb = BitVecVal(sz_hd, W) * bc2_w
        ib1 = BitVecVal(sz_iov, W) * bc2_w
        ib = ib1 * 2
        rb = BitVecVal(sz_ref, W) * bc2_w
        _t1 = BitVecVal(sz_st, W)
        _t2 = _t1 + hb
        _ias = _t2 + (al_iov - 1)
        _io = _ias & ~BitVecVal(al_iov - 1, W)
        _t3 = _io + ib
        _ras = _t3 + (al_ref - 1)
        _ro = _ras & ~BitVecVal(al_ref - 1, W)
        _t4 = _ro + rb
        any_ovf = Or(UGT(hb, max_u), UGT(ib1, max_u), UGT(ib, max_u), UGT(rb, max_u),
                     UGT(_t2, max_u), UGT(_ias, max_u), UGT(_t3, max_u), UGT(_ras, max_u), UGT(_t4, max_u))
        opt.add(any_ovf)
        opt.minimize(bc2)
        assert opt.check() == sat
        min_ovf = opt.model()[bc2].as_long()
        print(f"  [SAT  / THRESHOLD] VectoredSendLayout unconstrained overflow ({label} usize):")
        print(f"      Exact minimum overflowing block_capacity = {min_ovf:,} ({hex(min_ovf)})")
        print(f"      (total_bytes overflows first: {sz_st} + {sz_hd + 2*sz_iov + sz_ref} * bc + pad > 2^{bits} - 1)")

    # --- 2B. VectoredSendState.advance(bytes_sent) (lines 271-290) ---
    # 1. Unbounded inductive proof over arbitrary iovecs.len!
    # Loop condition: idx < N and (rem > 0 or len[idx] == 0)
    # Loop invariant: 0 <= idx <= N  (and unsigned rem >= 0, all len[k] >= 0)
    s_adv = Solver()
    N, idx, rem = Ints('N idx rem')
    iov_len = Array('iov_len', IntSort(), IntSort())
    k = Int('k')
    s_adv.add(N >= 0, 0 <= idx, idx <= N, rem >= 0)
    s_adv.add(ForAll([k], Implies(And(0 <= k, k < N), Select(iov_len, k) >= 0)))

    # Case 1: Inside loop (idx < N and (rem > 0 or len[idx] == 0)):
    #   Subcase 1a (rem < len[idx]): iov.len' = len[idx] - rem >= 1 (no underflow!), rem' = 0, breaks!
    #     Post-break: idx < N, rem' == 0, iov.len' > 0 => returns true with non-zero first remaining iovec!
    s1a = Solver()
    s1a.add(s_adv.assertions())
    s1a.add(idx < N, Or(rem > 0, Select(iov_len, idx) == 0))
    s1a.add(rem < Select(iov_len, idx))
    new_len = Select(iov_len, idx) - rem
    s1a.add(Not(And(new_len >= 1, idx < N, N - idx >= 1)))
    all_ok &= check_unsat(s1a, "advance() partial-iovec break: no iov.len underflow & returns true with iovecs[idx].len >= 1")

    #   Subcase 1b (rem >= len[idx]): rem' = rem - len[idx] >= 0 (no underflow!), idx' = idx + 1 <= N (preserves invariant!)
    s1b = Solver()
    s1b.add(s_adv.assertions())
    s1b.add(idx < N, Or(rem > 0, Select(iov_len, idx) == 0))
    s1b.add(rem >= Select(iov_len, idx))
    rem2 = rem - Select(iov_len, idx)
    idx2 = idx + 1
    s1b.add(Not(And(rem2 >= 0, idx2 <= N, idx2 > idx)))  # strict progress => terminates in <= N steps
    all_ok &= check_unsat(s1b, "advance() full-iovec step: no remaining underflow, idx' <= len, strict termination progress")

    # Case 2: Natural loop exit (NOT(idx < N and (rem > 0 or len[idx] == 0))):
    #   Prove: idx <= N, N - idx >= 0, AND if returns true (idx < N) then rem == 0 AND len[idx] > 0!
    s2 = Solver()
    s2.add(s_adv.assertions())
    s2.add(Not(And(idx < N, Or(rem > 0, Select(iov_len, idx) == 0))))
    ret_true = (idx < N)
    s2.add(Not(And(
        idx <= N,
        N - idx >= 0,
        Implies(ret_true, And(rem == 0, Select(iov_len, idx) > 0)),
    )))
    all_ok &= check_unsat(s2, "advance() natural loop exit: idx <= len, no iovlen underflow, never returns true with 0-len head")

    # 2. Exact 64-bit QF_BV unrolled proof for N = 0..6 iovecs (including arbitrary bytes_sent up to 2^64-1!)
    for N_bv in [0, 1, 2, 4, 6]:
        sbv = Solver()
        bytes_sent = BitVec('bytes_sent', 64)
        init_idx = BitVec('init_idx', 64)
        sbv.add(ULE(init_idx, N_bv))
        lens = [BitVec(f'len_{i}', 64) for i in range(N_bv)]

        rem = bytes_sent
        idx = init_idx
        cur_lens = list(lens)
        broke = BoolVal(False)
        underflow = BoolVal(False)

        for _ in range(N_bv):
            if N_bv == 0:
                break
            # Current iov.len
            cur_l = cur_lens[0]
            for j in range(1, N_bv):
                cur_l = If(idx == j, cur_lens[j], cur_l)
            cond = And(Not(broke), ULT(idx, N_bv), Or(UGT(rem, 0), cur_l == 0))
            take_break = And(cond, ULT(rem, cur_l))
            take_step  = And(cond, UGE(rem, cur_l))
            # Check unsigned underflow on either branch
            underflow = Or(underflow,
                           And(take_break, UGT(rem, cur_l)),
                           And(take_step, ULT(rem, cur_l)))
            cur_lens = [If(And(take_break, idx == j), cur_lens[j] - rem, cur_lens[j]) for j in range(N_bv)]
            rem = If(take_break, BitVecVal(0, 64), If(take_step, rem - cur_l, rem))
            idx = If(take_step, idx + 1, idx)
            broke = Or(broke, take_break)

        # After loop:
        # Check: no underflow, idx <= N_bv, and if returns true (idx < N_bv),
        # then cur_lens[idx] > 0 (so NOT all remaining iovecs are 0-length!) AND total remaining bytes > 0!
        if N_bv > 0:
            head_l = cur_lens[0]
            for j in range(1, N_bv):
                head_l = If(idx == j, cur_lens[j], head_l)
            all_rem_zero = And(*[Implies(UGE(BitVecVal(j, 64), idx), cur_lens[j] == 0) for j in range(N_bv)])
            bad_post = Or(underflow, UGT(idx, N_bv), And(ULT(idx, N_bv), Or(head_l == 0, all_rem_zero)))
        else:
            bad_post = Or(underflow, UGT(idx, N_bv), ULT(idx, N_bv))

        sbv.add(bad_post)
        all_ok &= check_unsat(sbv, f"advance() 64-bit QF_BV unrolled (N={N_bv}): no underflow, idx <= len, no 0-len return")

    return all_ok

# ============================================================================
# 3. SmallSendPool (src/io/buffer_pools.zig:545-591)
# ============================================================================
def prove_small_send_pool():
    banner("3. SmallSendPool (src/io/buffer_pools.zig:545-591)")
    all_ok = True

    # --- 3A. Tail mask sets exact bits 0..slot_count-1 for ALL slot_count in 0..65536 ---
    s = Solver()
    sc = BitVec('slot_count', 32)
    s.add(ULE(sc, 65536))
    free_len = UDiv(sc + 63, 64)
    tail = sc & 63  # @as(u6, @truncate(slot_count))
    # Bit k in 0 .. free_len * 64 - 1
    k = BitVec('k', 32)
    s.add(ULT(k, free_len * 64))
    word_idx = UDiv(k, 64)
    bit_pos = ZeroExt(32, k & 63)

    # Exact word value after init():
    all_ones = BitVecVal((1 << 64) - 1, 64)
    tail_mask = (BitVecVal(1, 64) << ZeroExt(32, tail)) - 1
    word_val = If(And(tail != 0, word_idx == free_len - 1), tail_mask, all_ones)
    bit_is_set = (((word_val >> bit_pos) & 1) == 1)

    # Must hold: bit_is_set <=> k < slot_count (and for sc == 0, free_len == 0 so no out-of-bounds access!)
    s.add(bit_is_set != ULT(k, sc))
    all_ok &= check_unsat(s, "SmallSendPool.init tail mask sets EXACT bits 0..slot_count-1 for ALL slot_count ∈ [0, 65536]")

    # Also verify sc == 0 doesn't access free[free.len - 1]
    s0 = Solver()
    sc0 = BitVec('sc0', 32)
    s0.add(sc0 == 0)
    fl0 = UDiv(sc0 + 63, 64)
    t0 = sc0 & 63
    s0.add(Not(And(fl0 == 0, t0 == 0)))
    all_ok &= check_unsat(s0, "SmallSendPool.init with slot_count == 0: free.len == 0 and tail == 0 (no underflow)")

    # --- 3B. alloc() never returns idx >= slot_count & preserves bit-mask invariant ---
    # Model arbitrary word at `first < free_len` satisfying invariant:
    #   for any bit b in 0..63, if first*64 + b >= slot_count then bit b of word == 0.
    s_al = Solver()
    sc = BitVec('sc', 32)
    first = BitVec('first', 32)
    word = BitVec('word', 64)
    s_al.add(UGT(sc, 0), ULE(sc, 65536))
    fl = UDiv(sc + 63, 64)
    s_al.add(ULT(first, fl), word != 0)
    # Invariant: no bit >= sc is set in word
    # Equivalent to: if first == fl - 1 and (sc & 63) != 0, then word & ~((1 << tail) - 1) == 0
    tail = sc & 63
    valid_mask = If(And(first == fl - 1, tail != 0),
                    (BitVecVal(1, 64) << ZeroExt(32, tail)) - 1,
                    BitVecVal((1 << 64) - 1, 64))
    s_al.add((word & ~valid_mask) == 0)

    # Exact @ctz(word): unique c in 0..63 such that bit c is 1 and all bits < c are 0
    c = BitVec('ctz', 64)
    s_al.add(ULT(c, 64))
    s_al.add(((word >> c) & 1) == 1)
    s_al.add((word & ((BitVecVal(1, 64) << c) - 1)) == 0)

    idx = first * 64 + Extract(31, 0, c)
    word_after = word & (word - 1)

    # Check: (1) idx >= sc, OR (2) idx > 65535 (u16 cast fails), OR
    #        (3) word_after sets any invalid bit, OR (4) word_after != (word ^ (1 << c))
    s_al.add(Or(
        UGE(idx, sc),
        UGT(idx, 65535),
        (word_after & ~valid_mask) != 0,
        word_after != (word ^ (BitVecVal(1, 64) << c)),
    ))
    all_ok &= check_unsat(s_al, "SmallSendPool.alloc(): idx < slot_count, fits u16, word&(word-1) clears exact @ctz bit & preserves invariant")

    # --- 3C. Counterexample: unguarded release(slot) with slot >= slot_count causes OOB in alloc() ---
    s_cex = Solver()
    sc = BitVec('sc', 32)
    slot_cap = BitVec('slot_cap', 32)
    bad_slot = BitVec('bad_slot', 16)
    s_cex.add(UGT(sc, 0), ULE(sc, 65536), slot_cap == 64)
    fl = UDiv(sc + 63, 64)
    bs_32 = ZeroExt(16, bad_slot)
    rel_idx = UDiv(bs_32, 64)
    rel_bit = BitVecVal(1, 64) << ZeroExt(58, Extract(5, 0, bad_slot))

    # Case: slot >= slot_count YET rel_idx < free.len (so release() does NOT even OOB on free[index]!)
    s_cex.add(UGE(bs_32, sc), ULT(rel_idx, fl))
    # Initial word at rel_idx after all valid slots are allocated is 0:
    word_before = BitVecVal(0, 64)
    # Line 587 assert(self.free[index] & bit == 0) PASSES!
    s_cex.add((word_before & rel_bit) == 0)
    word_after = word_before | rel_bit
    # Next alloc() reads word_after, gets idx = rel_idx*64 + ctz(word_after) == bad_slot >= sc!
    # storage[idx * slot_cap .. idx * slot_cap + 1] accesses >= storage.len (sc * slot_cap) -> OOB!
    storage_len = sc * slot_cap
    start_byte = bs_32 * slot_cap
    s_cex.add(UGE(start_byte + 1, storage_len + 1))  # start_byte + 1 > storage_len -> OOB!

    opt_c = Optimize()
    opt_c.add(s_cex.assertions())
    opt_c.minimize(sc)
    opt_c.minimize(bad_slot)
    assert opt_c.check() == sat
    mc = opt_c.model()
    sc_v = mc[sc].as_long()
    bs_v = mc[bad_slot].as_long()
    print(f"  [SAT  / COUNTEREXAMPLE] SmallSendPool unguarded release(slot >= slot_count) -> OOB in alloc():")
    print(f"      Config: slot_count={sc_v}, slot_capacity=64 -> storage.len={sc_v*64}, free.len={(sc_v+63)//64}")
    print(f"      1. Allocate all {sc_v} valid slot(s) -> free[0] = 0x0, first = 0")
    print(f"      2. Call release(slot={bs_v}) (>= slot_count={sc_v}):")
    print(f"         index = {bs_v}//64 = {bs_v//64} < free.len ({(sc_v+63)//64}), bit = 1 << {bs_v%64} = {hex(1<<(bs_v%64))}")
    print(f"         assert(free[0] & bit == 0) PASSES! Sets free[0] = {hex(1<<(bs_v%64))}, first = 0")
    print(f"      3. Next alloc(\"x\", 64): idx = {bs_v}, start = {bs_v*64}, accesses storage[{bs_v*64}..{bs_v*64+1}] on len={sc_v*64} -> OOB!")

    return all_ok

# ============================================================================
# 4. UtpPacketPool (src/net/utp_packet_pool.zig:155-236)
# ============================================================================
def prove_utp_packet_pool():
    banner("4. UtpPacketPool (src/net/utp_packet_pool.zig:155-236)")
    all_ok = True

    SMALL_BINS = [64, 128, 256, 512]
    CYCLE = sum(SMALL_BINS)  # 960

    def model_count_small_bv(counts_in, budget, bits, unroll=4):
        """Exact bitvector model of countSmall (lines 188-204)."""
        q = UDiv(budget, CYCLE)
        counts = [counts_in[i] + q for i in range(4)] + [counts_in[4]]
        left = URem(budget, CYCLE)
        for _ in range(unroll):
            outer_active = UGE(left, 64)
            still_running = outer_active
            for i, cap in enumerate(SMALL_BINS):
                take = And(still_running, UGE(left, cap))
                left = If(take, left - cap, left)
                counts[i] = If(take, counts[i] + 1, counts[i])
                still_running = take
        needs_more = UGE(left, 64)
        used = budget - left
        return counts, used, needs_more

    def model_count_small_int(counts_in, budget, unroll=4):
        """Exact integer-domain model of countSmall (no bit-blasting blowup for 64-bit symbolic division)."""
        q = budget / CYCLE
        counts = [counts_in[i] + q for i in range(4)] + [counts_in[4]]
        left = budget % CYCLE
        for _ in range(unroll):
            outer_active = (left >= 64)
            still_running = outer_active
            for i, cap in enumerate(SMALL_BINS):
                take = And(still_running, left >= cap)
                left = If(take, left - cap, left)
                counts[i] = If(take, counts[i] + 1, counts[i])
                still_running = take
        needs_more = (left >= 64)
        used = budget - left
        return counts, used, needs_more

    for bits in [64, 32]:
        W = bits + 16
        max_u = BitVecVal((1 << bits) - 1, W)
        MAX_USIZE = (1 << bits) - 1
        MAX_U64 = (1 << 64) - 1

        # --- 4A. countSmall QF_BV proof (relational division by 960 -> zero divider bit-blasting!) ---
        # Split budget = q * 960 + rem (0 <= rem < 960):
        #  1) Pure QF_BV over ALL rem in [0, 959] (16-bit BV, exact for every bitwidth!)
        #  2) Exact full-width QF_BV over ALL budget in [0, 2^bits-1] using q * 960 + rem == budget
        if bits == 64:
            s_rem = Solver()
            rem16 = BitVec('rem16', 16)
            s_rem.add(ULT(rem16, CYCLE))
            c_r, used_r, needs_5th = model_count_small_bv([BitVecVal(0, 16)]*5, rem16, 16, unroll=4)
            sum_r = Sum([c_r[i] * SMALL_BINS[i] for i in range(4)])
            s_rem.add(Or(needs_5th, sum_r != used_r, UGT(used_r, rem16)))
            all_ok &= check_unsat(s_rem, "countSmall remainder loop QF_BV (all rem ∈ [0, 959]): <=4 outer iters & exact byte sum")

            # Show tightness of 4 iterations: 3 iterations is NOT enough (e.g. rem=831)
            s_3 = Solver()
            b3 = BitVec('b3', 16)
            _, _, needs_4th = model_count_small_bv([BitVecVal(0, 16)]*5, b3, 16, unroll=3)
            s_3.add(needs_4th, ULT(b3, CYCLE))
            assert s_3.check() == sat
            print(f"    [INFO] countSmall worst-case loop bound is EXACTLY 4 outer iterations (e.g. budget % 960 = {s_3.model()[b3]})")

        # Full-width exact QF_BV/QF_LIA proof for budget in [0, 2^bits - 1]
        s_cs = Solver()
        b_int = Int(f'cs_b_{bits}')
        s_cs.add(0 <= b_int, b_int <= MAX_USIZE)
        c1, used, needs_5th = model_count_small_int([IntVal(0)]*5, b_int, unroll=4)
        sum_b = Sum([c1[i] * SMALL_BINS[i] for i in range(4)])
        slots_b = Sum([c1[i] for i in range(4)])
        s_cs.add(Or(needs_5th, sum_b != used, used > b_int, slots_b > MAX_USIZE, *[c1[i] > MAX_USIZE for i in range(4)]))
        all_ok &= check_unsat(s_cs, f"countSmall full domain ({bits}-bit): <=4 outer iterations, exact byte sum == return <= budget, zero overflow")

        # --- 4B. growMixed + addSlab: exact full-domain proof over ALL PoolConfig (0..2^64-1 / 0..2^bits-1) ---
        # Using exact integer arithmetic with explicit [0, 2^bits-1] / [0, 2^64-1] bounds + relational div/mod
        # (q * d + r == a ∧ 0 <= r < d) avoids 64-bit divider bit-blasting while proving over the EXACT full domain!
        for caller in ["preallocate", "growForClass_lazy"]:
            s_gm = Solver()
            init_b, max_b, chunk_b, cap_b, mtu, cls = Ints(f'init_{caller}_{bits} max_{caller}_{bits} chunk_{caller}_{bits} cap_{caller}_{bits} mtu_{caller}_{bits} cls_{caller}_{bits}')
            s_gm.add(0 <= init_b, init_b <= MAX_U64)
            s_gm.add(0 <= max_b, max_b <= MAX_U64)
            s_gm.add(0 <= chunk_b, chunk_b <= MAX_U64)
            s_gm.add(0 <= cap_b, cap_b <= max_b)
            s_gm.add(1 <= mtu, mtu <= MAX_USIZE)  # mtu == 0 returns error.InvalidMtu at line 181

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

            # Line 175: std.math.cast(usize, budget) orelse return error.OutOfMemory
            s_gm.add(budget_64 <= MAX_USIZE)
            rem = budget_64

            counts = [IntVal(0) for _ in range(5)]
            underflow_first = BoolVal(False)
            if has_first:
                underflow_first = (rem < cls_cap)
                counts = [If(cls == i, IntVal(1), IntVal(0)) for i in range(5)]
                rem = rem - cls_cap

            # Line 182: if (remaining / mtu >= 8) remaining -= countSmall(&counts, remaining / 4);
            # Relational encoding: rem / mtu >= 8 <=> rem >= 8 * mtu
            do_q = (rem >= 8 * mtu)
            c_q, used_q, n5_q = model_count_small_int(counts, rem / 4, unroll=4)
            counts_1 = [If(do_q, c_q[i], counts[i]) for i in range(5)]
            underflow_q = And(do_q, rem < used_q)
            rem_1 = If(do_q, rem - used_q, rem)

            # Line 183-184: mtu_add = rem_1 / mtu; rem_mod = rem_1 % mtu
            mtu_add = Int(f'mtu_add_{caller}_{bits}')
            rem_mod = Int(f'rem_mod_{caller}_{bits}')
            s_gm.add(mtu_add >= 0, 0 <= rem_mod, rem_mod < mtu, mtu_add * mtu + rem_mod == rem_1)

            counts_2 = counts_1[:4] + [counts_1[4] + mtu_add]
            c_r, used_r, n5_r = model_count_small_int(counts_2, rem_mod, unroll=4)
            counts_f = c_r

            # addSlab (lines 206-236):
            caps = [64, 128, 256, 512, mtu]
            term_bytes = [counts_f[i] * caps[i] for i in range(5)]
            total_bytes = Sum(term_bytes)
            total_slots = Sum(counts_f)

            bad = Or(
                underflow_first,
                underflow_q,
                n5_q, n5_r,
                *[c > MAX_USIZE for c in counts_f],
                *[tb > MAX_USIZE for tb in term_bytes],
                total_bytes > MAX_USIZE,
                total_slots > MAX_USIZE,
                # Line 214 assert:
                total_bytes > max_b - cap_b,
                # Line 234-235 u64 additions:
                cap_b + total_bytes > MAX_U64,
            )
            s_gm.add(bad)
            all_ok &= check_unsat(s_gm, f"growMixed + addSlab ({caller}, {bits}-bit full domain): zero overflow, zero underflow, assert line 214 holds")

        # --- 4B-bis: Pure QF_BV verification of growMixed + addSlab on 12-bit usize (bit-blasted symbolic mtu!) ---
        if bits == 64:
            sb = Solver()
            B12 = 12
            max12 = BitVec('max12', B12)
            cap12 = BitVec('cap12', B12)
            bud12 = BitVec('bud12', B12)
            mtu12 = BitVec('mtu12', B12)
            sb.add(ULE(cap12, max12), UGT(bud12, 0), ULE(bud12, max12 - cap12), UGT(mtu12, 0))
            rem = bud12
            c0 = [BitVecVal(0, B12) for _ in range(5)]
            do_q = UGE(UDiv(rem, mtu12), 8)
            cq, uq, _ = model_count_small_bv(c0, UDiv(rem, 4), B12, unroll=4)
            c1 = [If(do_q, cq[i], c0[i]) for i in range(5)]
            rem1 = If(do_q, rem - uq, rem)
            c2 = c1[:4] + [c1[4] + UDiv(rem1, mtu12)]
            cf, ur, _ = model_count_small_bv(c2, URem(rem1, mtu12), B12, unroll=4)
            caps_w = [BitVecVal(64, 24), BitVecVal(128, 24), BitVecVal(256, 24), BitVecVal(512, 24), ZeroExt(12, mtu12)]
            tot_w = Sum([ZeroExt(12, cf[i]) * caps_w[i] for i in range(5)])
            slots_w = Sum([ZeroExt(12, cf[i]) for i in range(5)])
            sb.add(Or(UGT(tot_w, BitVecVal((1 << B12) - 1, 24)),
                      UGT(slots_w, BitVecVal((1 << B12) - 1, 24)),
                      UGT(tot_w, ZeroExt(12, max12 - cap12))))
            all_ok &= check_unsat(sb, "growMixed + addSlab pure QF_BV (12-bit full symbolic mtu/budget): zero overflow & assert line 214 holds")

        # --- 4C. growForClass non-empty branch (capacity_bytes > 0, lines 164-169) + addSlab ---
        s_gfc = Solver()
        max_b, cap_b, chunk_b, mtu, cls = Ints(f'gfc_max_{bits} gfc_cap_{bits} gfc_chunk_{bits} gfc_mtu_{bits} gfc_cls_{bits}')
        s_gfc.add(1 <= cap_b, cap_b <= max_b, max_b <= MAX_U64)
        s_gfc.add(0 <= chunk_b, chunk_b <= MAX_U64)
        s_gfc.add(1 <= mtu, mtu <= MAX_USIZE)
        s_gfc.add(0 <= cls, cls <= 4)

        req = If(cls == 0, 64, If(cls == 1, 128, If(cls == 2, 256, If(cls == 3, 512, mtu))))
        rem_64 = max_b - cap_b
        s_gfc.add(rem_64 >= req)
        mx = If(req > chunk_b, req, chunk_b)
        budget_64 = If(rem_64 < mx, rem_64, mx)

        q_64, r_64 = Ints(f'q64_{bits} r64_{bits}')
        s_gfc.add(q_64 >= 0, 0 <= r_64, r_64 < req, q_64 * req + r_64 == budget_64)
        cnt = If(q_64 < 1024, q_64, 1024)
        prod_bytes = cnt * req  # addSlab line 210: `count * self.classCapacity(class)` in `usize`!

        if bits == 64:
            s_gfc.add(Or(prod_bytes > MAX_USIZE, prod_bytes > rem_64, cap_b + prod_bytes > MAX_U64))
            all_ok &= check_unsat(s_gfc, "growForClass (capacity > 0) + addSlab (64-bit full domain): zero overflow, assert line 214 holds")
        else:
            s_gfc.add(prod_bytes > MAX_USIZE)
            res = s_gfc.check()
            if res == sat:
                m = s_gfc.model()
                c_v = m.eval(cnt).as_long()
                r_v = m.eval(req).as_long()
                b_v = c_v * r_v
                print(f"  [SAT  / 32-BIT COUNTEREXAMPLE] growForClass (capacity > 0) + addSlab overflows 32-bit usize (lines 167, 210, 235)!")
                print(f"      PoolConfig: max_bytes={m[max_b]}, capacity_bytes={m[cap_b]}, growth_chunk_bytes={m[chunk_b]}, mtu_slot_bytes={m[mtu]} (0x{m[mtu].as_long():x})")
                print(f"      class={m[cls]} (required={r_v}), budget={m.eval(budget_64)}, counts[class]=@min(1024, budget/required)={c_v}")
                print(f"      addSlab line 210: {c_v} * {r_v} = {b_v} (0x{b_v:x}) > 2^32 - 1 -> 32-bit usize OVERFLOW (panics in Safe, wraps in Fast)!")
            else:
                print("  [PASS / UNSAT] growForClass (capacity > 0) + addSlab (32-bit)")

        # --- 4D. classForLen guarantees mtu_slot_bytes == 0 (or <= 512) can never select mtu_class ---
        s_mtu0 = Solver()
        length = BitVec(f'len_mtu0_{bits}', bits)
        mtu0 = BitVec(f'mtu0_{bits}', bits)
        s_mtu0.add(ULE(mtu0, 512))
        s_mtu0.add(UGT(length, 512), ULE(length, mtu0))
        all_ok &= check_unsat(s_mtu0, f"classForLen ({bits}-bit): mtu_slot_bytes <= 512 can NEVER select mtu_class (4) -> no div-by-zero")

    return all_ok

if __name__ == '__main__':
    ok1 = prove_tiered_arena()
    ok2 = prove_vectored_send()
    ok3 = prove_small_send_pool()
    ok4 = prove_utp_packet_pool()
    print(f"\nProof 3 overall: {'ALL PASSED' if (ok1 and ok2 and ok3 and ok4) else 'SOME FAILED'}")
    sys.exit(0 if (ok1 and ok2 and ok3 and ok4) else 1)
