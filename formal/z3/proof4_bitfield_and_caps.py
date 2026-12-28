#!/usr/bin/env python3
"""
Z3 SMT Proof 4: Bitfield QF_BV Overflow Safety, Protocol Spare-Bit Math,
Piece-Count Operational Caps (with all 4 PieceTracker bitfields), and
MissingHashes Alignment Math.

Note:
  - Full `Bitfield.hasAny` byte-skipping loop equivalence
    (`hasAny bf first end = true <-> exists k in [first, limit), bitAt bf k`)
    and UInt64-exact `TieredArena` alloc/resize/reset preservation have been
    migrated to kernel-checked Lean 4 in:
      `formal/lean/Varuna/BuffersAndBitfield.lean`
"""

import sys
from z3 import (
    And,
    BitVec,
    BitVecVal,
    If,
    Int,
    Not,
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


def prove_bitfield_byte_count() -> None:
    print("=== 4.1 Bitfield.byteCount (`src/bitfield.zig:77`) ===")
    s = Solver()
    n = BitVec("n", 32)
    s.add(UGT(ZeroExt(32, n) + BitVecVal(7, 64), BitVecVal(0xFFFF_FFFF, 64)))
    expect_sat("old u32 (n + 7) overflows near maxInt(u32)", s)

    for bits in (32, 64):
        s = Solver()
        n = BitVec("n", 32)
        new_bc = If(
            n == BitVecVal(0, 32),
            BitVecVal(0, bits),
            ZeroExt(bits - 32, UDiv(n - BitVecVal(1, 32), BitVecVal(8, 32))) + BitVecVal(1, bits),
        )
        n64 = ZeroExt(32, n)
        exact_ceil = UDiv(n64 + BitVecVal(7, 64), BitVecVal(8, 64))
        new_bc64 = ZeroExt(64 - bits, new_bc) if bits < 64 else new_bc
        no_wrap = ULE(new_bc64, BitVecVal(1 << 29, 64))
        s.add(Or(new_bc64 != exact_ceil, Not(no_wrap)))
        expect_unsat(f"Bitfield.byteCount exact & overflow-free ({bits}-bit)", s)


def prove_protocol_spare_bits() -> None:
    print("=== 4.2 Protocol bitfield spare-bit math (`src/io/protocol.zig:122`) ===")
    s = Solver()
    n = BitVec("n", 32)
    n64 = ZeroExt(32, n)
    expected_len = If(
        n == BitVecVal(0, 32),
        BitVecVal(0, 64),
        UDiv(n64 - BitVecVal(1, 64), BitVecVal(8, 64)) + BitVecVal(1, 64),
    )
    exact_spare = expected_len * BitVecVal(8, 64) - n64
    formula_spare = URem(BitVecVal(8, 32) - URem(n, BitVecVal(8, 32)), BitVecVal(8, 32))
    formula_spare64 = ZeroExt(32, formula_spare)

    shift_invalid = And(
        UGT(formula_spare, BitVecVal(0, 32)),
        Or(
            ULT(BitVecVal(8, 32) - formula_spare, BitVecVal(1, 32)),
            UGT(BitVecVal(8, 32) - formula_spare, BitVecVal(7, 32)),
            expected_len == BitVecVal(0, 64),
        ),
    )
    s.add(Or(formula_spare64 != exact_spare, shift_invalid))
    expect_unsat("protocol spare-bit formula exact, expected_len >= 1, & shift in u3 for all u32", s)


def prove_bitfield_has_any_stride() -> None:
    print("=== 4.3 Bitfield.hasAny u64 stride QF_BV (`src/bitfield.zig:32`) ===")
    s = Solver()
    i32, limit32 = BitVec("i", 32), BitVec("limit", 32)
    s.add(ULT(i32, limit32), URem(i32, BitVecVal(8, 32)) == BitVecVal(0, 32))
    s.add(ULT(i32 + BitVecVal(8, 32), i32))
    expect_sat("old u32 hasAny stride wraps at 0xFFFF_FFF8", s)

    s = Solver()
    pc, end, i = BitVec("piece_count", 32), BitVec("end", 32), BitVec("i", 64)
    limit = If(ULT(end, pc), ZeroExt(32, end), ZeroExt(32, pc))
    bc = If(
        pc == BitVecVal(0, 32),
        BitVecVal(0, 64),
        UDiv(ZeroExt(32, pc) - BitVecVal(1, 64), BitVecVal(8, 64)) + BitVecVal(1, 64),
    )
    s.add(ULT(i, limit))
    s.add(
        Or(
            ULE(i + BitVecVal(8, 64), i),
            ULE(i + BitVecVal(1, 64), i),
            UGE(UDiv(i, BitVecVal(8, 64)), bc),
            UGT(i, BitVecVal(0xFFFF_FFFF, 64)),
        )
    )
    expect_unsat("new u64 hasAny stride never wraps or indexes OOB", s)


def prove_max_piece_count_and_missing_hashes() -> None:
    print("=== 4.4 max_piece_count (all 4 PieceTracker bitfields) & MissingHashes.init ===")
    MAX_PIECES = 2 * 1024 * 1024  # 2,097,152

    # PieceTracker (`src/torrent/piece_tracker.zig:19-26`):
    #   4 bitfields (complete, in_progress, arrived, wanted: ?Bitfield) + availability ([]u16)
    #   At 2^21 pieces: 4 * 256 KiB + 4 MiB = exactly 5 MiB.
    # MissingHashes: [][32]u8 + known bitfield <= 65 MiB.
    s = Solver()
    pc = Int("piece_count")
    s.add(pc >= 0, pc <= MAX_PIECES)
    bf_bytes = (pc + 7) / 8
    tracker_bytes = 4 * bf_bytes + 2 * pc
    missing_bytes = 32 * pc + bf_bytes
    s.add(Or(tracker_bytes > 5 * 1024 * 1024, missing_bytes > 65 * 1024 * 1024))
    expect_unsat("downstream PieceTracker (4 bitfields + availability) <= 5 MiB and MissingHashes <= 65 MiB", s)

    # MissingHashes.init u64 alignForward + ceilPowerOfTwoAssert safety under max_piece_count <= 2^21
    s = Solver()
    first_p, end_p = BitVec("first_piece", 32), BitVec("end_piece", 32)
    s.add(ULT(first_p, end_p))
    span = ZeroExt(32, end_p - first_p)
    step = BitVecVal(512, 64)
    aligned = UDiv(span + step - BitVecVal(1, 64), step) * step
    max_pushed = aligned - step
    s.add(Or(ULT(aligned, span), UGT(max_pushed, BitVecVal(0xFFFF_FFFF, 64))))
    expect_unsat("MissingHashes.init u64 alignForward never overflows and pushed first fits in u32", s)


if __name__ == "__main__":
    prove_bitfield_byte_count()
    prove_protocol_spare_bits()
    prove_bitfield_has_any_stride()
    prove_max_piece_count_and_missing_hashes()
    print("\nALL PROOF 4 CHECKS PASSED")
