#!/usr/bin/env python3
"""
Z3 SMT Proof 5: LEDBAT i128 Congestion-Avoidance Bounds & Layout u64 Ceiling Division.

Provenance:
  - src/net/ledbat.zig (`Ledbat.onAck` i128 gain/clamp math)
  - src/torrent/layout.zig (`computePieceCount`, `buildV1`, `buildV2`)
"""

import sys
from z3 import (
    And,
    BitVec,
    BitVecVal,
    If,
    Int,
    Or,
    Solver,
    UGT,
    ULT,
    ZeroExt,
    sat,
    unsat,
)


def expect_unsat(name: str, solver: Solver) -> None:
    res = solver.check()
    if res != unsat:
        print(f"FAIL [{name}]: expected UNSAT, got {res}: {solver.model()}")
        sys.exit(1)
    print(f"PASS [{name}]: UNSAT (proved)")


def expect_sat(name: str, solver: Solver) -> None:
    res = solver.check()
    if res != sat:
        print(f"FAIL [{name}]: expected SAT counterexample, got {res}")
        sys.exit(1)
    print(f"PASS [{name}]: SAT counterexample verified ({solver.model()})")


def prove_ledbat_on_ack() -> None:
    print("=== 5.1 Ledbat.onAck congestion-avoidance bounds (`src/net/ledbat.zig:127-139`) ===")
    MSS = 1400
    MIN_CWND = 1400
    MAX_CWND = 1024 * 1024
    MAX_U32 = (1 << 32) - 1
    MIN_I64 = -(1 << 63)
    MIN_I128 = -(1 << 127)
    MAX_I128 = (1 << 127) - 1

    # 1. Non-vacuity counterexample: historical i64 `window_factor * delay_factor` overflows!
    s_bug = Solver()
    ba, cw, qd, td = Int("bytes_acked"), Int("cwnd"), Int("queuing_delay"), Int("target_delay")
    wf, rw, df, rd = Int("wf"), Int("rw"), Int("df"), Int("rd")
    s_bug.add(
        cw >= MIN_CWND, cw <= MAX_CWND,
        ba >= cw, ba <= MAX_U32,
        qd >= 0, qd <= MAX_U32,
        td >= 1, td <= MAX_U32,
        qd > td,
        wf * cw + rw == ba * MSS, rw >= 0, rw < cw,
        df * td + rd == (qd - td) * MSS, rd >= 0, rd < td,
        -(wf * df) < MIN_I64,
    )
    expect_sat("old i64 window_factor * delay_factor overflows signed i64", s_bug)

    # 2. Fixed i128 intermediates never overflow i128 for ALL u32 inputs, and clamped
    #    increase/decrease fit in u32 and preserve cwnd in [min_cwnd, max_cwnd].
    s_fix = Solver()
    ba, cw, qd, td = Int("ba"), Int("cw"), Int("qd"), Int("td")
    wf, rw, df_abs, rd, gain = Int("wf"), Int("rw"), Int("df_abs"), Int("rd"), Int("gain")
    s_fix.add(
        cw >= 1, cw <= MAX_U32,
        ba >= cw, ba <= MAX_U32,
        qd >= 0, qd <= MAX_U32,
        td >= 1, td <= MAX_U32,
    )
    ot = td - qd
    ot_abs = If(ot >= 0, ot, -ot)
    max_factor = MAX_U32 * MSS
    s_fix.add(
        wf >= 0, wf * cw + rw == ba * MSS, rw >= 0, rw < cw,
        df_abs >= 0, df_abs * td + rd == ot_abs * MSS, rd >= 0, rd < td,
        gain >= -max_factor * max_factor, gain <= max_factor * max_factor,
    )
    inc = If(gain > MAX_CWND, MAX_CWND, gain)
    dec_cap = If(cw >= MIN_CWND, cw - MIN_CWND, 0)
    dec = If(-gain > dec_cap, dec_cap, -gain)
    cw_next = If(
        gain > 0,
        If(cw + inc > MAX_CWND, MAX_CWND, cw + inc),
        If(gain < 0, If(cw - dec < MIN_CWND, MIN_CWND, cw - dec), cw),
    )
    cw_final = If(cw_next < MIN_CWND, MIN_CWND, cw_next)
    s_fix.add(
        Or(
            wf > max_factor,
            df_abs > max_factor,
            max_factor > MAX_I128,
            max_factor * max_factor > MAX_I128,
            -(max_factor * max_factor) < MIN_I128,
            And(gain > 0, Or(inc < 0, inc > MAX_U32)),
            And(gain < 0, Or(dec < 0, dec > cw, dec > MAX_U32)),
            And(cw <= MAX_CWND, Or(cw_final < MIN_CWND, cw_final > MAX_CWND)),
        )
    )
    expect_unsat("fixed i128 Ledbat.onAck never overflows and keeps cwnd in [min_cwnd, max_cwnd]", s_fix)


def prove_layout_u64_ceil() -> None:
    print("=== 5.2 Layout u64 ceiling division (`src/torrent/layout.zig:296,332,366`) ===")
    s_old = Solver()
    total, pl = BitVec("total", 64), BitVec("pl", 32)
    s_old.add(UGT(total, 0), UGT(pl, 1))
    s_old.add(ULT(total + ZeroExt(32, pl) - BitVecVal(1, 64), total))
    expect_sat("old u64 (total_size + piece_length - 1) wraps near maxInt(u64)", s_old)

    MAX_U64 = (1 << 64) - 1
    MAX_U32 = (1 << 32) - 1
    s_new = Solver()
    t, p, q, r, qe, re = Int("t"), Int("p"), Int("q"), Int("r"), Int("qe"), Int("re")
    s_new.add(
        t >= 1, t <= MAX_U64,
        p >= 1, p <= MAX_U32,
        t - 1 == q * p + r, r >= 0, r < p,
        t + p - 1 == qe * p + re, re >= 0, re < p,
    )
    s_new.add(Or(q + 1 != qe, q + 1 < 1, q + 1 > MAX_U64))
    expect_unsat("new u64 (total - 1) / piece_length + 1 is exact and wrap-free for all u64>0, u32>0", s_new)


if __name__ == "__main__":
    prove_ledbat_on_ack()
    prove_layout_u64_ceil()
    print("\nALL PROOF 5 CHECKS PASSED")
