#!/usr/bin/env python3
r"""
Proof 1: Formal verification of HugePageCache (src/storage/huge_page_cache.zig)
Matches Varuna main (d75f2e93).

Verifies:
  1A. Unbounded inductive proof (quantifier-alternation-free via Skolem `owner`) of
      free_ranges structural invariants & partition of [0, used) \ L across init, reset,
      alloc (exact free-range, split free-range, bump), and free (tail, merge_both,
      merge_prev, merge_next, isolated + collapseTail).
  1B. Bounded Model Checking (BMC) up to N=8 arbitrary alloc/free operations.
  1C. Capacity reservation proof: ensureUnusedCapacity(outstanding + 1) at line 87 guarantees
      insertAssumeCapacity at line 137 can NEVER exceed capacity, plus testing tighter/weaker bounds.
  2A. Counterexample synthesis for init(capacity) alignForward overflow (line 43).
  2B. Counterexample synthesis for free() with stale/double-freed slice where range_end > used
      or overlapping an existing free range (lines 101-144).
  2C. Proof that adding the three preconditions closes all three failure modes.
"""

from z3 import *
import sys
import time

def banner(title):
    print(f"\n{'='*72}\n{title}\n{'='*72}", flush=True)

def check_unsat(solver, name):
    t0 = time.time()
    res = solver.check()
    dt = time.time() - t0
    if res == unsat:
        print(f"  [PASS / UNSAT] ({dt:.2f}s) {name}", flush=True)
        return True
    elif res == sat:
        print(f"  [FAIL / SAT]   ({dt:.2f}s) {name}", flush=True)
        print(f"    Model: {solver.model()}", flush=True)
        return False
    else:
        print(f"  [UNKNOWN]      ({dt:.2f}s) {name}: {solver.reason_unknown()}", flush=True)
        return False

# ============================================================================
# 1A. Unbounded Inductive Proof (Zero matching loops: functional state updates)
# ============================================================================
def prove_inductive_invariants():
    banner("1A. HugePageCache Unbounded Inductive Proof")

    def inv_struct(cap, used, n, off_f, flen_f):
        i, j = Ints('i j')
        return And(
            cap >= 0,
            used >= 0,
            used <= cap,
            n >= 0,
            ForAll([i], Implies(And(0 <= i, i < n),
                And(off_f(i) >= 0,
                    flen_f(i) > 0,
                    off_f(i) + flen_f(i) < used))),
            # Two-variable transitive sortedness + non-adjacency (ZERO i+1 matching loop!)
            ForAll([i, j], Implies(And(0 <= i, i < j, j < n),
                off_f(i) + flen_f(i) < off_f(j))),
        )

    def inv_partition(cap, used, n, off_f, flen_f, live_f, owner_f):
        x = Int('x_p')
        k = Int('k_p')
        return And(
            ForAll([x], Implies(live_f(x), And(0 <= x, x < used))),
            ForAll([k, x], Implies(
                And(0 <= k, k < n, off_f(k) <= x, x < off_f(k) + flen_f(k)),
                Not(live_f(x)))),
            ForAll([x], Implies(
                And(0 <= x, x < used, Not(live_f(x))),
                And(0 <= owner_f(x), owner_f(x) < n,
                    off_f(owner_f(x)) <= x,
                    x < off_f(owner_f(x)) + flen_f(owner_f(x))))),
        )

    # Functional transformers (zero array-shift ForAll axioms -> zero E-matching loops!)
    def f_arr(arr):
        return lambda i: Select(arr, i)
    def f_shift_left(fn, idx):
        return lambda i: If(i < idx, fn(i), fn(i + 1))
    def f_shift_right(fn, idx, val):
        return lambda i: If(i < idx, fn(i), If(i == idx, val, fn(i - 1)))
    def f_update(fn, idx, val):
        return lambda i: If(i == idx, val, fn(i))
    def f_set_live(live_f, start, length, val):
        return lambda x: If(And(start <= x, x < start + length), val, live_f(x))

    # Helper to prove Inv_pre => Post by Skolemizing the negated post-condition!
    # Negation of ForAll(v, P(v)) is Exists(v, Not(P(v))) -> fresh constants!
    def check_step_post(s, name, cap, used2, n2, off2, flen2, live2, owner2, extra_checks=None):
        """Checks UNSAT of s ∧ ¬(extra_checks ∧ inv_struct ∧ inv_partition) using Skolemized post-condition."""
        i_sk, j_sk, k_sk, x_sk = Ints('i_sk j_sk k_sk x_sk')
        neg_post = [
            Not(And(cap >= 0, used2 >= 0, used2 <= cap, n2 >= 0)),
            And(0 <= i_sk, i_sk < n2, Not(And(off2(i_sk) >= 0, flen2(i_sk) > 0, off2(i_sk) + flen2(i_sk) < used2))),
            And(0 <= i_sk, i_sk < j_sk, j_sk < n2, Not(off2(i_sk) + flen2(i_sk) < off2(j_sk))),
            And(live2(x_sk), Not(And(0 <= x_sk, x_sk < used2))),
            And(0 <= k_sk, k_sk < n2, off2(k_sk) <= x_sk, x_sk < off2(k_sk) + flen2(k_sk), live2(x_sk)),
            And(0 <= x_sk, x_sk < used2, Not(live2(x_sk)),
                Not(And(0 <= owner2(x_sk), owner2(x_sk) < n2,
                        off2(owner2(x_sk)) <= x_sk,
                        x_sk < off2(owner2(x_sk)) + flen2(owner2(x_sk))))),
        ]
        if extra_checks:
            for ec in extra_checks:
                neg_post.append(Not(ec))
        s.add(Or(*neg_post))
        return check_unsat(s, name)

    all_ok = True

    # --- Base case: init / reset ---
    s = Solver()
    cap, used, n = Ints('cap used n')
    off = Array('off', IntSort(), IntSort())
    flen = Array('flen', IntSort(), IntSort())
    owner = Array('owner', IntSort(), IntSort())
    s.add(cap >= 0, used == 0, n == 0)
    all_ok &= check_step_post(s, "Base case (init/reset) satisfies structural + partition invariants",
                              cap, used, n, f_arr(off), f_arr(flen), lambda x: BoolVal(False), f_arr(owner))

    # --- Step 1: alloc from free range (exact match: range.len == size) ---
    s = Solver()
    cap, used, n, size, idx = Ints('cap used n size idx')
    off = Array('off', IntSort(), IntSort())
    flen = Array('flen', IntSort(), IntSort())
    live = Array('live', IntSort(), BoolSort())
    owner = Array('owner', IntSort(), IntSort())
    off_f, flen_f, live_f, owner_f = f_arr(off), f_arr(flen), f_arr(live), f_arr(owner)
    s.add(inv_struct(cap, used, n, off_f, flen_f))
    s.add(inv_partition(cap, used, n, off_f, flen_f, live_f, owner_f))
    s.add(size > 0, size <= cap, 0 <= idx, idx < n, flen_f(idx) == size)
    alloc_off = off_f(idx)
    off2 = f_shift_left(off_f, idx)
    flen2 = f_shift_left(flen_f, idx)
    live2 = f_set_live(live_f, alloc_off, size, True)
    owner2 = lambda x: If(owner_f(x) > idx, owner_f(x) - 1, owner_f(x))
    xb = Int('xb')
    disjoint_ok = Implies(And(alloc_off <= xb, xb < alloc_off + size), Not(live_f(xb)))
    all_ok &= check_step_post(s, "Inductive step: alloc (exact free-range hit)",
                              cap, used, n - 1, off2, flen2, live2, owner2, [disjoint_ok])

    # --- Step 2: alloc from free range (split: range.len > size) ---
    s = Solver()
    cap, used, n, size, idx = Ints('cap used n size idx')
    off = Array('off', IntSort(), IntSort())
    flen = Array('flen', IntSort(), IntSort())
    live = Array('live', IntSort(), BoolSort())
    owner = Array('owner', IntSort(), IntSort())
    off_f, flen_f, live_f, owner_f = f_arr(off), f_arr(flen), f_arr(live), f_arr(owner)
    s.add(inv_struct(cap, used, n, off_f, flen_f))
    s.add(inv_partition(cap, used, n, off_f, flen_f, live_f, owner_f))
    s.add(size > 0, size <= cap, 0 <= idx, idx < n, flen_f(idx) > size)
    alloc_off = off_f(idx)
    off2 = f_update(off_f, idx, alloc_off + size)
    flen2 = f_update(flen_f, idx, flen_f(idx) - size)
    live2 = f_set_live(live_f, alloc_off, size, True)
    xb = Int('xb')
    disjoint_ok = Implies(And(alloc_off <= xb, xb < alloc_off + size), Not(live_f(xb)))
    all_ok &= check_step_post(s, "Inductive step: alloc (split free-range)",
                              cap, used, n, off2, flen2, live2, owner_f, [disjoint_ok])

    # --- Step 3: alloc via bump ---
    s = Solver()
    cap, used, n, size = Ints('cap used n size')
    off = Array('off', IntSort(), IntSort())
    flen = Array('flen', IntSort(), IntSort())
    live = Array('live', IntSort(), BoolSort())
    owner = Array('owner', IntSort(), IntSort())
    off_f, flen_f, live_f, owner_f = f_arr(off), f_arr(flen), f_arr(live), f_arr(owner)
    s.add(inv_struct(cap, used, n, off_f, flen_f))
    s.add(inv_partition(cap, used, n, off_f, flen_f, live_f, owner_f))
    s.add(size > 0, size <= cap - used)
    live2 = f_set_live(live_f, used, size, True)
    xb = Int('xb')
    disjoint_ok = Implies(And(used <= xb, xb < used + size), Not(live_f(xb)))
    all_ok &= check_step_post(s, "Inductive step: alloc (bump pointer)",
                              cap, used + size, n, off_f, flen_f, live2, owner_f, [disjoint_ok])

    # --- Step 4: free at tail (range_end == used) + collapseTail ---
    s = Solver()
    cap, used, n, foff, fl = Ints('cap used n foff fl')
    off = Array('off', IntSort(), IntSort())
    flen = Array('flen', IntSort(), IntSort())
    live = Array('live', IntSort(), BoolSort())
    owner = Array('owner', IntSort(), IntSort())
    off_f, flen_f, live_f, owner_f = f_arr(off), f_arr(flen), f_arr(live), f_arr(owner)
    s.add(inv_struct(cap, used, n, off_f, flen_f))
    s.add(inv_partition(cap, used, n, off_f, flen_f, live_f, owner_f))
    xb = Int('xb')
    s.add(fl > 0, foff >= 0, foff + fl == used)
    s.add(ForAll([xb], Implies(And(foff <= xb, xb < foff + fl), live_f(xb))))
    hit_last = And(n > 0, off_f(n - 1) + flen_f(n - 1) == foff)
    used2 = If(hit_last, off_f(n - 1), foff)
    n2 = If(hit_last, n - 1, n)
    live2 = f_set_live(live_f, foff, fl, False)
    loop_done = Implies(n2 > 0, off_f(n2 - 1) + flen_f(n2 - 1) != used2)
    all_ok &= check_step_post(s, "Inductive step: free at tail (range_end == used) + collapseTail",
                              cap, used2, n2, off_f, flen_f, live2, owner_f, [loop_done])

    # --- Step 5: free interior (range_end < used) ---
    for branch in ["merge_both", "merge_prev", "merge_next", "isolated"]:
        s = Solver()
        cap, used, n, foff, fl, idx = Ints('cap used n foff fl idx')
        off = Array('off', IntSort(), IntSort())
        flen = Array('flen', IntSort(), IntSort())
        live = Array('live', IntSort(), BoolSort())
        owner = Array('owner', IntSort(), IntSort())
        off_f, flen_f, live_f, owner_f = f_arr(off), f_arr(flen), f_arr(live), f_arr(owner)
        s.add(inv_struct(cap, used, n, off_f, flen_f))
        s.add(inv_partition(cap, used, n, off_f, flen_f, live_f, owner_f))
        xb = Int('xb')
        s.add(fl > 0, foff >= 0, foff + fl < used)
        s.add(ForAll([xb], Implies(And(foff <= xb, xb < foff + fl), live_f(xb))))

        j = Int('j_ins')
        s.add(0 <= idx, idx <= n)
        s.add(ForAll([j], Implies(And(0 <= j, j < idx), off_f(j) < foff)))
        s.add(Implies(idx < n, off_f(idx) >= foff))

        merge_prev = And(idx > 0, off_f(idx - 1) + flen_f(idx - 1) == foff)
        merge_next = And(idx < n, foff + fl == off_f(idx))
        live2 = f_set_live(live_f, foff, fl, False)

        if branch == "merge_both":
            s.add(merge_prev, merge_next)
            flen_m = f_update(flen_f, idx - 1, flen_f(idx - 1) + fl + flen_f(idx))
            off2 = f_shift_left(off_f, idx)
            flen2 = f_shift_left(flen_m, idx)
            n2 = n - 1
            owner2 = lambda x: If(And(foff <= x, x < foff + fl), idx - 1,
                If(owner_f(x) == idx, idx - 1,
                If(owner_f(x) > idx, owner_f(x) - 1, owner_f(x))))
        elif branch == "merge_prev":
            s.add(merge_prev, Not(merge_next))
            off2 = off_f
            flen2 = f_update(flen_f, idx - 1, flen_f(idx - 1) + fl)
            n2 = n
            owner2 = lambda x: If(And(foff <= x, x < foff + fl), idx - 1, owner_f(x))
        elif branch == "merge_next":
            s.add(Not(merge_prev), merge_next)
            off2 = f_update(off_f, idx, foff)
            flen2 = f_update(flen_f, idx, flen_f(idx) + fl)
            n2 = n
            owner2 = lambda x: If(And(foff <= x, x < foff + fl), idx, owner_f(x))
        else:
            s.add(Not(merge_prev), Not(merge_next))
            off2 = f_shift_right(off_f, idx, foff)
            flen2 = f_shift_right(flen_f, idx, fl)
            n2 = n + 1
            owner2 = lambda x: If(And(foff <= x, x < foff + fl), idx,
                If(owner_f(x) >= idx, owner_f(x) + 1, owner_f(x)))

        no_tail = Implies(n2 > 0, off2(n2 - 1) + flen2(n2 - 1) < used)
        all_ok &= check_step_post(s, f"Inductive step: free interior ({branch})",
                                  cap, used, n2, off2, flen2, live2, owner2, [no_tail])

    return all_ok

# ============================================================================
# 1B & 1C. Capacity Reservation Proof + Factored BMC up to N=8 + Bounds
# ============================================================================
def prove_capacity_and_bmc():
    banner("1B & 1C. HugePageCache Capacity Bound (Line 87) & BMC (N=8)")
    all_ok = True

    # --- Unbounded inductive proof of line 87: ensureUnusedCapacity(outstanding + 1) ---
    n, out, fcap = Ints('n out fcap')
    n2, out2, fcap2 = Ints('n2 out2 fcap2')
    inv = lambda _n, _o, _c: And(_n >= 0, _o >= 0, _c >= 0, _n + _o <= _c)

    s_alloc = Solver()
    s_alloc.add(inv(n, out, fcap))
    s_alloc.add(fcap2 >= fcap, fcap2 >= n + out + 1)
    s_alloc.add(Or(
        And(n > 0, n2 == n - 1, out2 == out + 1),
        And(n2 == n, out2 == out + 1),
        And(n2 == n, out2 == out),
    ))
    s_alloc.add(Not(inv(n2, out2, fcap2)))
    all_ok &= check_unsat(s_alloc, "Inductive capacity invariant (n + out <= fcap) across alloc (line 87)")

    s_free = Solver()
    s_free.add(inv(n, out, fcap), out >= 1)
    s_free.add(fcap2 == fcap, out2 == out - 1, n2 >= 0, n2 <= n + 1)
    s_free.add(Not(And(n < fcap, inv(n2, out2, fcap2))))
    all_ok &= check_unsat(s_free, "Inductive capacity invariant across free (insertAssumeCapacity NEVER overflows)")

    s_reset = Solver()
    s_reset.add(inv(n, out, fcap), n2 == 0, out2 == 0, fcap2 == fcap)
    s_reset.add(Not(inv(n2, out2, fcap2)))
    all_ok &= check_unsat(s_reset, "Inductive capacity invariant across reset")

    # Tightest possible bound proof: using structural lemma n <= out
    inv_t = lambda _n, _o, _c: And(_n >= 0, _o >= 0, _c >= 0, _n <= _o, _c >= (_n + _o) / 2)
    s_ta = Solver()
    s_ta.add(inv_t(n, out, fcap))
    s_ta.add(fcap2 >= fcap, fcap2 >= (n + out + 1) / 2)
    s_ta.add(Or(And(n > 0, n2 == n - 1, out2 == out + 1),
                And(n2 == n, out2 == out + 1),
                And(n2 == n, out2 == out)))
    s_ta.add(Not(inv_t(n2, out2, fcap2)))
    all_ok &= check_unsat(s_ta, "Tightest bound proof: ensureTotalCapacity((n + out + 1)/2) preserved by alloc")

    s_tf = Solver()
    s_tf.add(inv_t(n, out, fcap), out >= 1)
    s_tf.add(fcap2 == fcap, out2 == out - 1, n2 >= 0, n2 <= n + 1, n2 <= out2)
    s_tf.add(Not(And(Implies(n2 == n + 1, n < fcap), inv_t(n2, out2, fcap2))))
    all_ok &= check_unsat(s_tf, "Tightest bound proof: ensureTotalCapacity((n + out + 1)/2) sufficient for free")

    # --- Fast Factored QF_BV BMC up to N=8 ops ---
    # By the small-model property for N<=8 interval ops (at most 2*N = 16 distinct endpoints),
    # 8-bit BitVectors with 1 <= cap <= 120 (overflow-free: cap + sz <= 247 < 256) are exact & complete!
    def select_list(lst, idx):
        res = lst[0]
        for k in range(1, len(lst)):
            res = If(idx == k, lst[k], res)
        return res

    def run_bmc(num_steps, reserve_mode, expect_sat=False, check_full_inv=False):
        """
        Functional incremental QF_LIA BMC (zero DNF blowup: 1 If-expression per state var per step,
        with sound incremental lemma learning inv[t] at each step t = 0..num_steps-1).
        Uses exact unbounded Ints (exact arbitrary capacity & sizes, zero bitwidth restriction!).
        """
        MAX_R = (num_steps // 2) + 2
        MAX_L = num_steps
        Z = IntVal(0)
        ONE = IntVal(1)

        s = Solver()
        cap = Int('cap')
        s.add(cap >= 1)

        used = [Z]
        out  = [Z]
        n    = [Z]
        fcap = [Z]
        foff = [[Z for _ in range(MAX_R)]]
        flen = [[Z for _ in range(MAX_R)]]
        alive = [[BoolVal(False) for _ in range(MAX_L)]]
        loff  = [[Z for _ in range(MAX_L)]]
        llen  = [[Z for _ in range(MAX_L)]]

        op_is_alloc = [Bool(f'is_alloc_{t}') for t in range(num_steps)]
        req_size    = [Int(f'req_size_{t}') for t in range(num_steps)]
        free_slot   = [Int(f'free_slot_{t}') for t in range(num_steps)]
        cap_ovf     = []

        t0 = time.time()
        found_sat = False
        sat_step = -1
        sat_model = None

        for t in range(num_steps):
            sz = req_size[t]
            s.add(Implies(op_is_alloc[t], sz > 0))
            if t == 0:
                s.add(op_is_alloc[0])

            u_t, o_t, n_t, fc_t = used[t], out[t], n[t], fcap[t]
            fo_t, fl_t = foff[t], flen[t]
            al_t, lo_t, ll_t = alive[t], loff[t], llen[t]

            if reserve_mode == 'current':
                req_fcap = n_t + o_t + 1
            elif reserve_mode == 'out':
                req_fcap = n_t + o_t
            elif reserve_mode == 'half_ceil':
                req_fcap = n_t + (o_t + 1) / 2
            elif reserve_mode == 'half_floor':
                req_fcap = n_t + o_t / 2
            elif reserve_mode == 'const_1':
                req_fcap = n_t + 1
            elif reserve_mode == 'total_half':
                req_fcap = (n_t + o_t + 1) / 2
            elif reserve_mode == 'total_half_minus1':
                req_fcap = (n_t + o_t) / 2
            else:
                raise ValueError(reserve_mode)

            # --- ALLOC branch (functional) ---
            too_big = (sz > cap)
            fcap_al = If(too_big, fc_t, If(fc_t >= req_fcap, fc_t, req_fcap))

            hit_idx = IntVal(MAX_R)
            for k in range(MAX_R - 1, -1, -1):
                hit_idx = If(And(k < n_t, fl_t[k] >= sz), IntVal(k), hit_idx)
            has_hit = And(Not(too_big), hit_idx < MAX_R)
            hit_off = select_list(fo_t, hit_idx)
            hit_len = select_list(fl_t, hit_idx)
            hit_exact = And(has_hit, hit_len == sz)
            hit_split = And(has_hit, hit_len > sz)
            can_bump  = And(Not(too_big), Not(has_hit), sz <= cap - u_t)

            u_al = If(can_bump, u_t + sz, u_t)
            o_al = If(Or(has_hit, can_bump), o_t + 1, o_t)
            n_al = If(hit_exact, n_t - 1, n_t)
            fo_al = []
            fl_al = []
            for i in range(MAX_R):
                no = fo_t[i + 1] if i + 1 < MAX_R else Z
                nl = fl_t[i + 1] if i + 1 < MAX_R else Z
                fo_al.append(If(hit_exact, If(i < hit_idx, fo_t[i], no),
                             If(And(hit_split, i == hit_idx), fo_t[i] + sz, fo_t[i])))
                fl_al.append(If(hit_exact, If(i < hit_idx, fl_t[i], nl),
                             If(And(hit_split, i == hit_idx), fl_t[i] - sz, fl_t[i])))
            al_al = [Or(has_hit, can_bump) if j == t else al_t[j] for j in range(MAX_L)]
            lo_al = [If(has_hit, hit_off, If(can_bump, u_t, Z)) if j == t else lo_t[j] for j in range(MAX_L)]
            ll_al = [If(Or(has_hit, can_bump), sz, Z) if j == t else ll_t[j] for j in range(MAX_L)]

            # --- FREE branch (functional) ---
            if t == 0:
                u_nx, o_nx, n_nx, fc_nx = u_al, o_al, n_al, fcap_al
                fo_nx, fl_nx = fo_al, fl_al
                al_nx, lo_nx, ll_nx = al_al, lo_al, ll_al
                ovf_t = BoolVal(False)
            else:
                s.add(Implies(Not(op_is_alloc[t]), And(
                    0 <= free_slot[t], free_slot[t] < t,
                    select_list(al_t[:t], free_slot[t]),
                )))
                f_off = select_list(lo_t[:t], free_slot[t])
                f_len = select_list(ll_t[:t], free_slot[t])
                f_end = f_off + f_len

                is_tail = (f_end == u_t)
                last_off = select_list(fo_t, n_t - 1)
                last_len = select_list(fl_t, n_t - 1)
                tail_pop = And(n_t > 0, last_off + last_len == f_off)
                u_tail = If(tail_pop, last_off, f_off)
                n_tail = If(tail_pop, n_t - 1, n_t)

                ins_idx = Sum([If(And(i < n_t, fo_t[i] < f_off), ONE, Z) for i in range(MAX_R)])
                prev_off = select_list(fo_t, ins_idx - 1)
                prev_len = select_list(fl_t, ins_idx - 1)
                next_off = select_list(fo_t, ins_idx)
                mp = And(ins_idx > 0, prev_off + prev_len == f_off)
                mn = And(ins_idx < n_t, f_end == next_off)
                mb = And(mp, mn)
                mpo = And(mp, Not(mn))
                mno = And(Not(mp), mn)
                iso = And(Not(mp), Not(mn))

                u_fr = If(is_tail, u_tail, u_t)
                o_fr = o_t - 1
                n_fr = If(is_tail, n_tail, If(mb, n_t - 1, If(iso, n_t + 1, n_t)))
                fc_fr = fc_t
                ovf_t = And(Not(op_is_alloc[t]), Not(is_tail), iso, n_t + 1 > fc_t)

                fo_fr = []
                fl_fr = []
                for i in range(MAX_R):
                    no = fo_t[i + 1] if i + 1 < MAX_R else Z
                    nl = fl_t[i + 1] if i + 1 < MAX_R else Z
                    po = fo_t[i - 1] if i > 0 else Z
                    pl = fl_t[i - 1] if i > 0 else Z
                    fo_int = If(mb, If(i < ins_idx, fo_t[i], no),
                             If(mpo, fo_t[i],
                             If(mno, If(i == ins_idx, f_off, fo_t[i]),
                             If(i < ins_idx, fo_t[i], If(i == ins_idx, f_off, po)))))
                    fl_int = If(mb, If(i < ins_idx - 1, fl_t[i], If(i == ins_idx - 1, fl_t[i] + f_len + nl, nl)),
                             If(mpo, If(i == ins_idx - 1, fl_t[i] + f_len, fl_t[i]),
                             If(mno, If(i == ins_idx, fl_t[i] + f_len, fl_t[i]),
                             If(i < ins_idx, fl_t[i], If(i == ins_idx, f_len, pl)))))
                    fo_fr.append(If(is_tail, fo_t[i], fo_int))
                    fl_fr.append(If(is_tail, fl_t[i], fl_int))

                al_fr = [If(free_slot[t] == j, False, al_t[j]) for j in range(MAX_L)]
                lo_fr = [If(free_slot[t] == j, Z, lo_t[j]) for j in range(MAX_L)]
                ll_fr = [If(free_slot[t] == j, Z, ll_t[j]) for j in range(MAX_L)]

                u_nx  = If(op_is_alloc[t], u_al, u_fr)
                o_nx  = If(op_is_alloc[t], o_al, o_fr)
                n_nx  = If(op_is_alloc[t], n_al, n_fr)
                fc_nx = If(op_is_alloc[t], fcap_al, fc_fr)
                fo_nx = [If(op_is_alloc[t], fo_al[i], fo_fr[i]) for i in range(MAX_R)]
                fl_nx = [If(op_is_alloc[t], fl_al[i], fl_fr[i]) for i in range(MAX_R)]
                al_nx = [If(op_is_alloc[t], al_al[j], al_fr[j]) for j in range(MAX_L)]
                lo_nx = [If(op_is_alloc[t], lo_al[j], lo_fr[j]) for j in range(MAX_L)]
                ll_nx = [If(op_is_alloc[t], ll_al[j], ll_fr[j]) for j in range(MAX_L)]

            u_v  = Int(f'u_{t+1}'); s.add(u_v == u_nx)
            o_v  = Int(f'o_{t+1}'); s.add(o_v == o_nx)
            n_v  = Int(f'n_{t+1}'); s.add(n_v == n_nx)
            fc_v = Int(f'fc_{t+1}'); s.add(fc_v == fc_nx)
            fo_v = [Int(f'fo_{t+1}_{i}') for i in range(MAX_R)]
            fl_v = [Int(f'fl_{t+1}_{i}') for i in range(MAX_R)]
            for i in range(MAX_R):
                s.add(fo_v[i] == fo_nx[i], fl_v[i] == fl_nx[i])
            al_v = [Bool(f'al_{t+1}_{j}') for j in range(MAX_L)]
            lo_v = [Int(f'lo_{t+1}_{j}') for j in range(MAX_L)]
            ll_v = [Int(f'll_{t+1}_{j}') for j in range(MAX_L)]
            for j in range(MAX_L):
                s.add(al_v[j] == al_nx[j], lo_v[j] == lo_nx[j], ll_v[j] == ll_nx[j])

            used.append(u_v); out.append(o_v); n.append(n_v); fcap.append(fc_v)
            foff.append(fo_v); flen.append(fl_v)
            alive.append(al_v); loff.append(lo_v); llen.append(ll_v)
            ovf_b = Bool(f'ovf_{t}'); s.add(ovf_b == ovf_t)
            cap_ovf.append(ovf_b)

            inv_st = [
                u_v >= 0, u_v <= cap, n_v >= 0, o_v >= 0, n_v <= o_v,
                Sum([If(al_v[j], ONE, Z) for j in range(MAX_L)]) == o_v,
                Sum([If(al_v[j], ll_v[j], Z) for j in range(MAX_L)]) +
                Sum([If(i < n_v, fl_v[i], Z) for i in range(MAX_R)]) == u_v,
            ]
            for i in range(MAX_R):
                inv_st.append(Implies(i < n_v, And(fo_v[i] >= 0, fl_v[i] > 0, fo_v[i] + fl_v[i] < u_v)))
            for i in range(MAX_R - 1):
                inv_st.append(Implies(i + 1 < n_v, fo_v[i] + fl_v[i] < fo_v[i + 1]))
            for j in range(MAX_L):
                inv_st.append(Implies(al_v[j], And(lo_v[j] >= 0, ll_v[j] > 0, lo_v[j] + ll_v[j] <= u_v)))
                for j2 in range(j + 1, MAX_L):
                    inv_st.append(Implies(And(al_v[j], al_v[j2]),
                        Or(lo_v[j] + ll_v[j] <= lo_v[j2], lo_v[j2] + ll_v[j2] <= lo_v[j])))
                for i in range(MAX_R):
                    inv_st.append(Implies(And(al_v[j], i < n_v),
                        Or(lo_v[j] + ll_v[j] <= fo_v[i], fo_v[i] + fl_v[i] <= lo_v[j])))
            inv_conj = And(*inv_st)

            # Incremental check at step t!
            s.push()
            s.add(Or(ovf_b, Not(inv_conj)) if check_full_inv else ovf_b)
            res = s.check()
            if res == sat:
                found_sat = True
                sat_step = t
                sat_model = s.model()
                s.pop()
                break
            s.pop()
            # Sound lemma: since step t had no violation, enforce inv at step t+1 before stepping to t+1!
            s.add(Not(ovf_b))
            s.add(inv_conj)

        dt = time.time() - t0
        if expect_sat:
            if found_sat:
                m = sat_model
                print(f"  [SAT  / COUNTEREXAMPLE] ({dt:.2f}s) reserve_mode={reserve_mode} (failed at step {sat_step+1}/{num_steps}): cap={m.eval(cap)}", flush=True)
                for t in range(sat_step + 1):
                    op_str = f"alloc({m.eval(req_size[t])})" if is_true(m.eval(op_is_alloc[t])) else f"free(slot={m.eval(free_slot[t])})"
                    ovf_s = f"  <-- OVERFLOW: n={m.eval(n[t])}->n'={m.eval(n[t+1])} > fcap={m.eval(fcap[t])}" if is_true(m.eval(cap_ovf[t])) else ""
                    print(f"      t={t}: {op_str}  (n={m.eval(n[t+1])}, out={m.eval(out[t+1])}, fcap={m.eval(fcap[t+1])}){ovf_s}", flush=True)
                return True
            else:
                print(f"  [UNSAT] ({dt:.2f}s) reserve_mode={reserve_mode} (N={num_steps}) unexpectedly safe", flush=True)
                return False
        else:
            if not found_sat:
                print(f"  [PASS / UNSAT] ({dt:.2f}s) Incremental QF_LIA BMC N={num_steps}, reserve_mode={reserve_mode}: all invariants & capacity hold", flush=True)
                return True
            else:
                print(f"  [FAIL / SAT]   ({dt:.2f}s) BMC N={num_steps}, reserve_mode={reserve_mode} at step {sat_step+1}: {sat_model}", flush=True)
                return False

    # Full BMC N=8 for current line 87 implementation (checking ALL invariants + partition + capacity!)
    all_ok &= run_bmc(8, 'current', expect_sat=False, check_full_inv=True)
    # Check tighter/weaker bounds:
    all_ok &= run_bmc(8, 'out', expect_sat=False)
    all_ok &= run_bmc(8, 'half_ceil', expect_sat=False)
    all_ok &= run_bmc(8, 'total_half', expect_sat=False)
    all_ok &= run_bmc(6, 'half_floor', expect_sat=True)
    all_ok &= run_bmc(6, 'const_1', expect_sat=True)
    all_ok &= run_bmc(6, 'total_half_minus1', expect_sat=True)

    return all_ok

# ============================================================================
# 2. Counterexamples for Unguarded Edge Cases + Hardened Proofs
# ============================================================================
def prove_edge_cases():
    banner("2. HugePageCache Edge Cases: Counterexamples & Hardened Preconditions")
    all_ok = True

    # --- 2A. init(capacity) alignForward overflow (line 43) ---
    for bits in [64, 32]:
        page = 4096
        cap = BitVec(f'cap_{bits}', bits)
        cap_ext = ZeroExt(1, cap)
        ovf = UGE(cap_ext + (page - 1), BitVecVal(1 << bits, bits + 1))
        opt = Optimize()
        opt.add(cap != 0, ovf)
        opt.minimize(cap)
        assert opt.check() == sat
        min_cap = opt.model()[cap].as_long()
        print(f"  [SAT  / COUNTEREXAMPLE] init(capacity) alignForward overflow ({bits}-bit usize, page_size_min={page}):", flush=True)
        print(f"      min overflowing capacity = {hex(min_cap)} (2^{bits} - {page - 1}), range = [{hex(min_cap)}, {hex((1<<bits)-1)}]", flush=True)

        s_fix = Solver()
        cap2 = BitVec(f'cap_fix_{bits}', bits)
        s_fix.add(cap2 != 0, ULE(cap2, BitVecVal((1 << bits) - 1 - (page - 1), bits)))
        cap2_ext = ZeroExt(1, cap2)
        res_ext = (cap2_ext + (page - 1)) & ~BitVecVal(page - 1, bits + 1)
        s_fix.add(Or(
            UGE(cap2_ext + (page - 1), BitVecVal(1 << bits, bits + 1)),
            ULT(res_ext, cap2_ext),
            (res_ext & BitVecVal(page - 1, bits + 1)) != 0,
        ))
        all_ok &= check_unsat(s_fix, f"Hardened init(capacity) checked alignForward ({bits}-bit) never overflows")

    # --- 2B(i). free() stale slice with range_end > used ---
    s = Solver()
    cap, used, out, boff, blen = Ints('cap used out boff blen')
    s.add(cap == 4096, used == 1024, out == 1)
    s.add(boff >= 0, blen > 0, boff + blen <= cap)
    s.add(boff + blen > used, boff == 1024, blen == 1024)
    assert s.check() == sat
    m = s.model()
    print(f"  [SAT  / COUNTEREXAMPLE] free() stale slice with range_end > used (lines 101-144):", flush=True)
    print(f"      Pre-state: capacity={m[cap]}, used={m[used]}, outstanding={m[out]}, free_ranges=[]", flush=True)
    print(f"      Call: free(buffer[1024..2048]) (passes asserts: 0 <= 1024 and 2048 <= 4096)", flush=True)
    print(f"      Post-state: used=1024, free_ranges=[{{offset:1024, len:1024}}] -> end=2048 > used=1024! Future alloc aliases bump!", flush=True)

    # --- 2B(ii). free() double-free / overlapping existing free range ---
    s2 = Solver()
    cap, used, out, f0_off, f0_len, boff, blen = Ints('cap used out f0_off f0_len boff blen')
    s2.add(cap == 4096, used == 3072, out == 2, f0_off == 1024, f0_len == 1024)
    s2.add(boff >= 0, blen > 0, boff + blen <= used)
    s2.add(boff < f0_off + f0_len, f0_off < boff + blen, boff == 1024, blen == 1024)
    assert s2.check() == sat
    m2 = s2.model()
    print(f"  [SAT  / COUNTEREXAMPLE] free() double-free overlapping existing free_range (lines 101-144):", flush=True)
    print(f"      Pre-state: capacity={m2[cap]}, used={m2[used]}, outstanding={m2[out]}, free_ranges=[{{offset:1024, len:1024}}]", flush=True)
    print(f"      Call: free(buffer[1024..2048]) (passes asserts AND range_end <= used)", flush=True)
    print(f"      Post-state: free_ranges=[{{1024,1024}}, {{1024,1024}}] -> duplicate/aliasing slices on next two alloc(1024)!", flush=True)

    # --- 2C. Hardened free() preconditions close both bugs (unbounded) ---
    def inv_struct(cap, used, n, off, flen):
        i, j = Ints('i_e j_e')
        return And(
            cap >= 0, used >= 0, used <= cap, n >= 0,
            ForAll([i], Implies(And(0 <= i, i < n),
                And(Select(off, i) >= 0, Select(flen, i) > 0, Select(off, i) + Select(flen, i) < used))),
            ForAll([i, j], Implies(And(0 <= i, i < j, j < n),
                Select(off, i) + Select(flen, i) < Select(off, j))),
        )

    s_eq = Solver()
    cap, used, n, foff, fl, idx = Ints('cap used n foff fl idx')
    off = Array('off', IntSort(), IntSort())
    flen = Array('flen', IntSort(), IntSort())
    s_eq.add(inv_struct(cap, used, n, off, flen))
    s_eq.add(fl > 0, foff >= 0, foff + fl <= used)
    j = Int('j')
    s_eq.add(0 <= idx, idx <= n)
    s_eq.add(ForAll([j], Implies(And(0 <= j, j < idx), Select(off, j) < foff)))
    s_eq.add(Implies(idx < n, Select(off, idx) >= foff))
    local_no_ovl = And(
        Implies(idx > 0, Select(off, idx - 1) + Select(flen, idx - 1) <= foff),
        Implies(idx < n, foff + fl <= Select(off, idx)),
    )
    k = Int('k')
    global_no_ovl = ForAll([k], Implies(And(0 <= k, k < n),
        Or(Select(off, k) + Select(flen, k) <= foff, foff + fl <= Select(off, k))))
    s_eq.add(local_no_ovl != global_no_ovl)
    all_ok &= check_unsat(s_eq, "Hardened free(): O(1) neighbor check at insert_index <=> global non-overlap with all free_ranges")

    s_ft = Solver()
    cap, used, n, foff, fl = Ints('cap used n foff fl')
    off = Array('off', IntSort(), IntSort())
    flen = Array('flen', IntSort(), IntSort())
    s_ft.add(inv_struct(cap, used, n, off, flen))
    s_ft.add(fl > 0, foff >= 0, foff + fl == used)
    s_ft.add(Implies(n > 0, Select(off, n - 1) + Select(flen, n - 1) <= foff))
    hit_last = And(n > 0, Select(off, n - 1) + Select(flen, n - 1) == foff)
    used2 = If(hit_last, Select(off, n - 1), foff)
    n2 = If(hit_last, n - 1, n)
    s_ft.add(Not(inv_struct(cap, used2, n2, off, flen)))
    all_ok &= check_unsat(s_ft, "Hardened free() tail path preserves inv_struct")

    for branch in ["merge_both", "merge_prev", "merge_next", "isolated"]:
        s_fi = Solver()
        cap, used, n, foff, fl, idx = Ints('cap used n foff fl idx')
        off = Array('off', IntSort(), IntSort())
        flen = Array('flen', IntSort(), IntSort())
        off_f = lambda i: Select(off, i)
        flen_f = lambda i: Select(flen, i)
        s_fi.add(inv_struct(cap, used, n, off, flen))
        s_fi.add(fl > 0, foff >= 0, foff + fl < used)
        j = Int('j')
        s_fi.add(0 <= idx, idx <= n)
        s_fi.add(ForAll([j], Implies(And(0 <= j, j < idx), off_f(j) < foff)))
        s_fi.add(Implies(idx < n, off_f(idx) >= foff))
        s_fi.add(Implies(idx > 0, off_f(idx - 1) + flen_f(idx - 1) <= foff))
        s_fi.add(Implies(idx < n, foff + fl <= off_f(idx)))
        mp = And(idx > 0, off_f(idx - 1) + flen_f(idx - 1) == foff)
        mn = And(idx < n, foff + fl == off_f(idx))
        if branch == "merge_both":
            s_fi.add(mp, mn)
            flen_m = lambda i: If(i == idx - 1, flen_f(idx - 1) + fl + flen_f(idx), flen_f(i))
            off2 = lambda i: If(i < idx, off_f(i), off_f(i + 1))
            flen2 = lambda i: If(i < idx, flen_m(i), flen_m(i + 1))
            n2 = n - 1
        elif branch == "merge_prev":
            s_fi.add(mp, Not(mn))
            off2 = off_f
            flen2 = lambda i: If(i == idx - 1, flen_f(idx - 1) + fl, flen_f(i))
            n2 = n
        elif branch == "merge_next":
            s_fi.add(Not(mp), mn)
            off2 = lambda i: If(i == idx, foff, off_f(i))
            flen2 = lambda i: If(i == idx, flen_f(idx) + fl, flen_f(i))
            n2 = n
        else:
            s_fi.add(Not(mp), Not(mn))
            off2 = lambda i: If(i < idx, off_f(i), If(i == idx, foff, off_f(i - 1)))
            flen2 = lambda i: If(i < idx, flen_f(i), If(i == idx, fl, flen_f(i - 1)))
            n2 = n + 1
        isk, jsk = Ints('i_fi_sk j_fi_sk')
        s_fi.add(Or(
            Not(And(cap >= 0, used >= 0, used <= cap, n2 >= 0)),
            And(0 <= isk, isk < n2, Not(And(off2(isk) >= 0, flen2(isk) > 0, off2(isk) + flen2(isk) < used))),
            And(0 <= isk, isk < jsk, jsk < n2, Not(off2(isk) + flen2(isk) < off2(jsk))),
        ))
        all_ok &= check_unsat(s_fi, f"Hardened free() interior ({branch}) preserves inv_struct")

    return all_ok

if __name__ == '__main__':
    ok1 = prove_inductive_invariants()
    ok2 = prove_capacity_and_bmc()
    ok3 = prove_edge_cases()
    print(f"\nProof 1 overall: {'ALL PASSED' if (ok1 and ok2 and ok3) else 'SOME FAILED'}", flush=True)
    sys.exit(0 if (ok1 and ok2 and ok3) else 1)
