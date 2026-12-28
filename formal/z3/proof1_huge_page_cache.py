#!/usr/bin/env python3
"""
Z3 SMT Proof 1: HugePageCache `init(capacity)` alignForward QF_BV Bounds
(src/storage/huge_page_cache.zig:36-46).

Note: The unbounded inductive range-partition, coalescing, `allocFromFreeRange` /
`insert_index` / `collapseTail` loop specs, pigeonhole lemma
(`free_ranges.length <= outstanding`), and infallible `free()` capacity proofs
have been migrated to kernel-checked Lean 4 in:
  `formal/lean/Varuna/HugePageCache.lean`

This script retains the pure fixed-width QF_BV + Optimize checks where Z3 excels:
exact 32/64-bit minimum overflowing `capacity` thresholds across 4 KiB (Linux)
and 16 KiB (Apple Silicon macOS) page sizes, and verification of the checked
`alignForward` guard.
"""

import sys
from z3 import (
    BitVec,
    BitVecVal,
    Or,
    Solver,
    Optimize,
    UGE,
    ULE,
    ULT,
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


def prove_init_align_forward() -> None:
    print("=== 1. HugePageCache.init alignForward QF_BV bounds (`src/storage/huge_page_cache.zig:36`) ===")
    for bits in (64, 32):
        for page in (4096, 16384):
            cap = BitVec(f"cap_{bits}_{page}", bits)
            cap_ext = ZeroExt(1, cap)
            ovf = UGE(cap_ext + (page - 1), BitVecVal(1 << bits, bits + 1))

            opt = Optimize()
            opt.add(cap != 0, ovf)
            opt.minimize(cap)
            assert opt.check() == sat
            min_cap = opt.model()[cap].as_long()
            assert min_cap == (1 << bits) - (page - 1)
            print(
                f"  [SAT  / THRESHOLD] {bits}-bit usize, page={page}: "
                f"min overflowing capacity = {hex(min_cap)} (2^{bits} - {page - 1})",
                flush=True,
            )

            # Verify current guard: `capacity <= maxInt(usize) - (page - 1)`
            # prevents overflow and guarantees aligned_cap >= capacity and page-aligned.
            s_fix = Solver()
            cap2 = BitVec(f"cap_fix_{bits}_{page}", bits)
            s_fix.add(cap2 != 0, ULE(cap2, BitVecVal((1 << bits) - 1 - (page - 1), bits)))
            cap2_ext = ZeroExt(1, cap2)
            res_ext = (cap2_ext + (page - 1)) & ~BitVecVal(page - 1, bits + 1)
            s_fix.add(
                Or(
                    UGE(cap2_ext + (page - 1), BitVecVal(1 << bits, bits + 1)),
                    ULT(res_ext, cap2_ext),
                    (res_ext & BitVecVal(page - 1, bits + 1)) != 0,
                )
            )
            expect_unsat(
                s_fix,
                f"HugePageCache.init guarded alignForward ({bits}-bit, page={page}) never overflows",
            )


if __name__ == "__main__":
    prove_init_align_forward()
    print("\nALL PROOF 1 CHECKS PASSED")
