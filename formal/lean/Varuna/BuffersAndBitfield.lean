-- @provenance: commit=c932d447 files=[src/io/buffer_pools.zig, src/bitfield.zig, src/rpc/scratch.zig] symbols=[VectoredSendState, advance, SmallSendPool, Bitfield, hasAny, TieredArena]

/-!
# Formal Verification of `VectoredSendState`, `Bitfield`, `SmallSendPool`, and `TieredArena`

Unbounded, kernel-checked std-only Lean 4 proofs replacing the inductive and
stateful portions of `formal/z3/proof3_arenas_and_pools.py` and
`formal/z3/proof4_bitfield_and_caps.py`:

1. **`VectoredSendState.advance()`** (`src/io/buffer_pools.zig:321-340`):
   Arbitrary-length termination, no underflow, `idx' ≤ iovecs.length`, never
   returning `true` with `iovecs[idx'] = 0`, and exact unconditional byte
   conservation `sumRemaining (advance s sent).1 = sumRemaining s - sent`.
2. **`Bitfield.hasAny` & `Bitfield.byteCount`** (`src/bitfield.zig:23-44, 77-80`):
   `byteCount` exactness and overflow freedom for all `UInt32`; `UInt64` loop
   stride no-wrap and bounds safety (plus historical `UInt32` wraparound
   witness); and full semantic equivalence of the byte-skipping + bit-testing
   loop:
   `hasAny bf first end = true ↔ ∃ k, first.toNat ≤ k ∧ k < min end.toNat bf.piece_count.toNat ∧ bitAt bf k = true`.
3. **`SmallSendPool`** (`src/io/buffer_pools.zig:619-674`):
   Exact `BitVec 64` tail-mask and `word &&& (word - 1)` lowest-bit clearing
   theorems, plus full stateful induction over `init`, `alloc`, and `release`
   proving cursor invariant `∀ w < first, free[w] = 0`, tail-mask preservation,
   `alloc` never missing any free slot `< slot_count`, and a bug witness for
   unguarded `release(slot ≥ slot_count)`.
4. **`TieredArena`** (`src/rpc/scratch.zig:139-144, 238-301`):
   `UInt64`-exact transition model covering `vtableAlloc` (slab + padding
   rollback + spill), `vtableResize` (tail grow, tail shrink, inner shrink),
   and `reset`, proving `used_bytes ≤ cap_bytes`, `used_bytes = fba_end + spill_bytes`,
   and zero unsigned underflow/overflow.
5. **Non-vacuity bug witness**:
   Concrete reachable trace proving that the historical `TieredArena`
   inner-shrink bug (`used_bytes -= (old - new)` when `fba_end` did not move)
   breaks `used_bytes = fba_end + spill_bytes` and exceeds `cap_bytes`.
-/

namespace Varuna.BuffersAndBitfield

-- ============================================================================
-- (a) `VectoredSendState.advance()` (`src/io/buffer_pools.zig:321-340`)
-- ============================================================================

namespace VectoredSend

/-- Model of `VectoredSendState` tracking iovec lengths and current index. -/
structure State where
  iovecs : List Nat
  idx : Nat
  deriving DecidableEq, Repr

/-- Total unsent bytes remaining from `s.idx` onward. -/
def sumRemaining (s : State) : Nat :=
  (s.iovecs.drop s.idx).foldr (· + ·) 0

private theorem list_drop_eq_cons {xs : List Nat} {i : Nat} (h : i < xs.length) :
    xs.drop i = xs[i] :: xs.drop (i + 1) := by
  induction xs generalizing i with
  | nil => simp at h
  | cons x rest ih =>
    cases i with
    | zero => simp
    | succ i' =>
      simp only [List.drop_succ_cons, List.getElem_cons_succ]
      exact ih (by simp at h; omega)

private theorem list_drop_set_eq_cons {xs : List Nat} {i v : Nat} (h : i < xs.length) :
    (xs.set i v).drop i = v :: xs.drop (i + 1) := by
  induction xs generalizing i with
  | nil => simp at h
  | cons x rest ih =>
    cases i with
    | zero => simp
    | succ i' =>
      simp only [List.set_cons_succ, List.drop_succ_cons]
      exact ih (by simp at h; omega)

/--
Exact model of the `while` loop in `VectoredSendState.advance`
(`src/io/buffer_pools.zig:325-335`), returning `(iovecs', idx', remaining', steps)`.
-/
def advanceLoop (iovecs : List Nat) (idx remaining : Nat) : List Nat × Nat × Nat × Nat :=
  if h : idx < iovecs.length then
    if remaining > 0 || iovecs[idx] == 0 then
      if remaining < iovecs[idx] then
        (iovecs.set idx (iovecs[idx] - remaining), idx, 0, 1)
      else
        let (iovs', idx', rem', steps) := advanceLoop iovecs (idx + 1) (remaining - iovecs[idx])
        (iovs', idx', rem', steps + 1)
    else
      (iovecs, idx, remaining, 0)
  else
    (iovecs, idx, remaining, 0)
termination_by iovecs.length - idx

/-- Exact model of `VectoredSendState.advance(bytes_sent)` (`src/io/buffer_pools.zig:321-340`). -/
def advance (s : State) (bytes_sent : Nat) : State × Bool :=
  let (iovs', idx', _, _) := advanceLoop s.iovecs s.idx bytes_sent
  ({ iovecs := iovs', idx := idx' }, decide (idx' < iovs'.length))

/--
Full inductive specification of `advanceLoop`:
- Terminates in `≤ iovecs.length - idx` iterations
- Preserves `iovecs.length` and `idx ≤ idx' ≤ iovecs.length` (no `iovlen` underflow)
- If `idx' < iovecs'.length`, then `rem' = 0` AND `iovecs'[idx'] > 0`
- Exact unconditional byte conservation:
  `sumRemaining { iovecs := iovs', idx := idx' } = sumRemaining { iovecs, idx } - remaining`.
-/
theorem advanceLoop_spec (iovecs : List Nat) (idx remaining : Nat) (hidx : idx ≤ iovecs.length) :
    let (iovs', idx', rem', steps) := advanceLoop iovecs idx remaining
    iovs'.length = iovecs.length ∧
    idx ≤ idx' ∧
    idx' ≤ iovs'.length ∧
    steps ≤ iovecs.length - idx ∧
    (∀ h : idx' < iovs'.length, rem' = 0 ∧ iovs'[idx']'h > 0) ∧
    sumRemaining { iovecs := iovs', idx := idx' } =
      sumRemaining { iovecs := iovecs, idx := idx } - remaining := by
  unfold advanceLoop
  by_cases hlt : idx < iovecs.length
  · simp only [hlt, ↓reduceDIte]
    by_cases hcond : (remaining > 0 || iovecs[idx] == 0) = true
    · simp only [hcond, ↓reduceIte]
      by_cases hpart : remaining < iovecs[idx]
      · -- Partial iovec break: `iovecs[idx] - remaining ≥ 1` (no underflow!)
        simp only [hpart, ↓reduceIte]
        have hlen_set : (iovecs.set idx (iovecs[idx] - remaining)).length = iovecs.length :=
          List.length_set
        refine ⟨hlen_set, Nat.le_refl _, by omega, by omega, ?_, ?_⟩
        · intro h'
          refine ⟨trivial, ?_⟩
          rw [List.getElem_set_self]
          omega
        · unfold sumRemaining
          rw [list_drop_set_eq_cons hlt, list_drop_eq_cons hlt]
          simp only [List.foldr_cons]
          omega
      · -- Full iovec step: `remaining - iovecs[idx] ≥ 0` (no underflow!), recurse on `idx + 1`
        simp only [hpart, ↓reduceIte]
        obtain ⟨hlen, hge, hle, hsteps, hhead, hsum⟩ :=
          advanceLoop_spec iovecs (idx + 1) (remaining - iovecs[idx]) (by omega)
        refine ⟨hlen, by omega, hle, by omega, hhead, ?_⟩
        have hdrop : sumRemaining { iovecs := iovecs, idx := idx } =
            iovecs[idx] + sumRemaining { iovecs := iovecs, idx := idx + 1 } := by
          unfold sumRemaining
          rw [list_drop_eq_cons hlt, List.foldr_cons]
        rw [hsum, hdrop]
        omega
    · -- Natural exit with `remaining = 0` and `iovecs[idx] > 0`
      have hcondf : (remaining > 0 || iovecs[idx] == 0) = false := Bool.eq_false_iff.mpr hcond
      simp only [hcondf, Bool.false_eq_true, ↓reduceIte]
      have hrem0 : remaining = 0 := by
        cases hgt : decide (remaining > 0)
        · simp only [decide_eq_false_iff_not] at hgt; omega
        · simp [hgt] at hcondf
      have hcur_pos : iovecs[idx] > 0 := by
        cases hz : (iovecs[idx] == 0)
        · simp only [beq_eq_false_iff_ne] at hz; omega
        · simp [hz] at hcondf
      refine ⟨trivial, Nat.le_refl _, by omega, Nat.zero_le _, ?_, ?_⟩
      · intro _; exact ⟨hrem0, hcur_pos⟩
      · simp [hrem0]
  · -- Loop condition `idx < iovecs.length` is false: `idx = iovecs.length`
    simp only [hlt, ↓reduceDIte]
    refine ⟨trivial, Nat.le_refl _, hidx, Nat.zero_le _, (fun h => False.elim h), ?_⟩
    unfold sumRemaining
    have hdrop_nil : iovecs.drop idx = [] := List.drop_eq_nil_of_le (by omega)
    simp [hdrop_nil]
termination_by iovecs.length - idx

/--
**Main `VectoredSendState.advance` Correctness & Byte Conservation Theorem**:
For any valid state (`s.idx ≤ s.iovecs.length`) and arbitrary `bytes_sent : Nat`:
1. `s'.iovecs.length = s.iovecs.length` and `s.idx ≤ s'.idx ≤ s'.iovecs.length`
2. Never returns `true` with a zero-length head iovec (`s'.iovecs[s'.idx] > 0` and `sumRemaining s' > 0`)
3. Exact byte conservation: `sumRemaining s' = sumRemaining s - bytes_sent`.
-/
theorem advance_correct (s : State) (hidx : s.idx ≤ s.iovecs.length) (bytes_sent : Nat) :
    let (s', more) := advance s bytes_sent
    s'.iovecs.length = s.iovecs.length ∧
    s.idx ≤ s'.idx ∧
    s'.idx ≤ s'.iovecs.length ∧
    (more = true → ∃ h : s'.idx < s'.iovecs.length, s'.iovecs[s'.idx]'h > 0 ∧ sumRemaining s' > 0) ∧
    (more = false → s'.idx = s'.iovecs.length ∧ sumRemaining s' = 0) ∧
    sumRemaining s' = sumRemaining s - bytes_sent := by
  unfold advance
  have hsp := advanceLoop_spec s.iovecs s.idx bytes_sent hidx
  revert hsp
  generalize advanceLoop s.iovecs s.idx bytes_sent = res
  rcases res with ⟨iovs', idx', rem', steps⟩
  rintro ⟨hlen, hge, hle, _, hhead, hsum⟩
  dsimp only []
  refine ⟨hlen, hge, hle, ?_, ?_, hsum⟩
  · intro hmore
    have hlt : idx' < iovs'.length := of_decide_eq_true hmore
    have hpos := (hhead hlt).2
    refine ⟨hlt, hpos, ?_⟩
    unfold sumRemaining
    rw [list_drop_eq_cons hlt, List.foldr_cons]
    omega
  · intro hdone
    have hnlt : ¬ (idx' < iovs'.length) := of_decide_eq_false hdone
    have heq : idx' = iovs'.length := by omega
    refine ⟨heq, ?_⟩
    unfold sumRemaining
    have hnil : iovs'.drop idx' = [] := List.drop_eq_nil_of_le (by omega)
    simp [hnil]

end VectoredSend

-- ============================================================================
-- (b) `Bitfield.byteCount` & `Bitfield.hasAny` (`src/bitfield.zig:23-44, 77-80`)
-- ============================================================================

namespace Bitfield

/-- Exact model of `Bitfield.byteCount` (`src/bitfield.zig:77-80`). -/
def byteCount (piece_count : UInt32) : UInt64 :=
  if piece_count == 0 then 0
  else ((piece_count - 1) / 8).toUInt64 + 1

/-- `byteCount` equals exact `⌈piece_count / 8⌉` and fits in `≤ 2^29` without overflow. -/
theorem byteCount_spec (piece_count : UInt32) :
    (byteCount piece_count).toNat = (piece_count.toNat + 7) / 8 ∧
    (byteCount piece_count).toNat ≤ 2 ^ 29 := by
  unfold byteCount
  have hlt : piece_count.toNat < 2 ^ 32 := piece_count.toBitVec.isLt
  by_cases hz : piece_count = 0
  · subst hz; simp
  · have hpos : 0 < piece_count.toNat := by
      have : piece_count.toNat ≠ 0 := fun h => hz (UInt32.eq_of_toBitVec_eq (BitVec.eq_of_toNat_eq h))
      omega
    have hne : (piece_count == 0) = false := by simp [hz]
    simp only [hne, Bool.false_eq_true, ↓reduceIte]
    have hsub : (piece_count - 1).toNat = piece_count.toNat - 1 := by
      rw [UInt32.toNat_sub_of_le]
      · simp
      · exact UInt32.le_iff_toNat_le.mpr (by simp; omega)
    have hdiv : ((piece_count - 1) / 8).toNat = (piece_count.toNat - 1) / 8 := by
      rw [UInt32.toNat_div, hsub]; rfl
    have hadd : (((piece_count - 1) / 8).toUInt64 + 1).toNat = (piece_count.toNat - 1) / 8 + 1 := by
      rw [UInt64.toNat_add, UInt32.toNat_toUInt64, hdiv]
      simp only [UInt64.toNat_one]
      have hbound : (piece_count.toNat - 1) / 8 + 1 < 2 ^ 64 := by omega
      exact Nat.mod_eq_of_lt hbound
    rw [hadd]
    omega

/-- Model of `Bitfield` (`src/bitfield.zig:4-8`). -/
structure State where
  bits : Array UInt8
  piece_count : UInt32
  h_len : bits.size = (byteCount piece_count).toNat

private theorem byteIdx_lt_size (bf : State) {k : Nat} (hk : k < bf.piece_count.toNat) :
    k / 8 < bf.bits.size := by
  rw [bf.h_len, (byteCount_spec bf.piece_count).1]
  omega

/-- Exact specification of `Bitfield.has` (`src/bitfield.zig:23-29`). -/
def bitAt (bf : State) (k : Nat) : Bool :=
  if hk : k < bf.piece_count.toNat then
    let byteIdx := k / 8
    let shift : UInt8 := UInt8.ofNat (7 - k % 8)
    (bf.bits[byteIdx]'(byteIdx_lt_size bf hk) &&& (1 <<< shift)) != 0
  else
    false

/-- A zero byte implies every piece bit inside that byte is `false`. -/
theorem bitAt_false_of_zero_byte (bf : State) {k : Nat} (hk : k < bf.piece_count.toNat)
    (hzero : bf.bits[k / 8]'(byteIdx_lt_size bf hk) = 0) :
    bitAt bf k = false := by
  unfold bitAt
  simp only [hk, ↓reduceDIte, hzero]
  simp

private theorem min_u64_toNat (a b : UInt64) : (min a b).toNat = min a.toNat b.toNat := by
  show (if a ≤ b then a else b).toNat = if a.toNat ≤ b.toNat then a.toNat else b.toNat
  by_cases h : a ≤ b
  · have h' : a.toNat ≤ b.toNat := UInt64.le_iff_toNat_le.mp h
    simp [h, h']
  · have h' : ¬ (a.toNat ≤ b.toNat) := fun hc => h (UInt64.le_iff_toNat_le.mpr hc)
    simp [h, h']

/--
**`UInt64` loop stride no-wrap and bounds safety** (`src/bitfield.zig:33-42`):
Whenever `i < min end piece_count` (in `UInt64`), neither `i + 8` nor `i + 1`
wraps `UInt64`, `i / 8 < byteCount piece_count`, and `i` fits in `UInt32`.
-/
theorem hasAny_u64_stride_safe (piece_count end_ : UInt32) (i : UInt64)
    (hi : i < min end_.toUInt64 piece_count.toUInt64) :
    (i + 8).toNat = i.toNat + 8 ∧
    i < i + 8 ∧
    (i + 1).toNat = i.toNat + 1 ∧
    i < i + 1 ∧
    (i / 8).toNat < (byteCount piece_count).toNat ∧
    i.toNat < 2 ^ 32 := by
  have hpc_lt : piece_count.toNat < 2 ^ 32 := piece_count.toBitVec.isLt
  have hi_lt_min : i.toNat < min end_.toNat piece_count.toNat := by
    have h1 := UInt64.lt_iff_toNat_lt.mp hi
    rw [min_u64_toNat, UInt32.toNat_toUInt64, UInt32.toNat_toUInt64] at h1
    exact h1
  have hi_lt_pc : i.toNat < piece_count.toNat := by omega
  have hi_u32 : i.toNat < 2 ^ 32 := by omega
  have hadd8 : (i + 8).toNat = i.toNat + 8 := by
    rw [UInt64.toNat_add]
    have : (8 : UInt64).toNat = 8 := rfl
    rw [this]
    exact Nat.mod_eq_of_lt (by omega)
  have hadd1 : (i + 1).toNat = i.toNat + 1 := by
    rw [UInt64.toNat_add]
    have : (1 : UInt64).toNat = 1 := rfl
    rw [this]
    exact Nat.mod_eq_of_lt (by omega)
  have hdiv8 : (i / 8).toNat = i.toNat / 8 := by
    rw [UInt64.toNat_div]; rfl
  have hbc := (byteCount_spec piece_count).1
  refine ⟨hadd8, ?_, hadd1, ?_, ?_, hi_u32⟩
  · exact UInt64.lt_iff_toNat_lt.mpr (by omega)
  · exact UInt64.lt_iff_toNat_lt.mpr (by omega)
  · rw [hdiv8, hbc]; omega

/--
Historical `UInt32` stride bug witness: in 32-bit arithmetic, `i = 0xFFFF_FFF8`
is aligned (`i % 8 = 0`) and `< 0xFFFF_FFFF`, yet `i + 8` wraps around to `0`!
-/
theorem old_u32_hasAny_stride_wraps :
    let i : UInt32 := 0xFFFF_FFF8
    let limit : UInt32 := 0xFFFF_FFFF
    i < limit ∧ i % 8 = 0 ∧ i + 8 < i := by
  decide

/--
Exact model of the `while (i < limit)` loop in `Bitfield.hasAny`
(`src/bitfield.zig:32-44`) using `UInt64` loop counter `i`.
-/
def hasAnyLoop (bf : State) (limit : UInt64) (hlim : limit.toNat ≤ bf.piece_count.toNat)
    (i : UInt64) : Bool :=
  if hlt : i < limit then
    have hi_lt_lim : i.toNat < limit.toNat := UInt64.lt_iff_toNat_lt.mp hlt
    have hi_lt_pc : i.toNat < bf.piece_count.toNat := Nat.lt_of_lt_of_le hi_lt_lim hlim
    have hpc_lt : bf.piece_count.toNat < 2 ^ 32 := bf.piece_count.toBitVec.isLt
    have hbyte : (i / 8).toNat < bf.bits.size := by
      have hd : (i / 8).toNat = i.toNat / 8 := by rw [UInt64.toNat_div]; rfl
      rw [hd]
      exact byteIdx_lt_size bf hi_lt_pc
    if i % 8 == 0 && bf.bits[(i / 8).toNat]'hbyte == 0 then
      have hdec : limit.toNat - (i + 8).toNat < limit.toNat - i.toNat := by
        have hadd8 : (i + 8).toNat = i.toNat + 8 := by
          rw [UInt64.toNat_add]
          have : (8 : UInt64).toNat = 8 := rfl
          rw [this]
          exact Nat.mod_eq_of_lt (by omega)
        omega
      hasAnyLoop bf limit hlim (i + 8)
    else if bitAt bf i.toNat then
      true
    else
      have hdec : limit.toNat - (i + 1).toNat < limit.toNat - i.toNat := by
        have hadd1 : (i + 1).toNat = i.toNat + 1 := by
          rw [UInt64.toNat_add]
          have : (1 : UInt64).toNat = 1 := rfl
          rw [this]
          exact Nat.mod_eq_of_lt (by omega)
        omega
      hasAnyLoop bf limit hlim (i + 1)
  else
    false
termination_by limit.toNat - i.toNat

/-- Exact model of `Bitfield.hasAny` (`src/bitfield.zig:32-44`). -/
def hasAny (bf : State) (first end_ : UInt32) : Bool :=
  let limit : UInt64 := min end_.toUInt64 bf.piece_count.toUInt64
  have hlim : limit.toNat ≤ bf.piece_count.toNat := by
    rw [min_u64_toNat, UInt32.toNat_toUInt64, UInt32.toNat_toUInt64]
    exact Nat.min_le_right _ _
  hasAnyLoop bf limit hlim first.toUInt64

theorem hasAnyLoop_iff (bf : State) (limit : UInt64) (hlim : limit.toNat ≤ bf.piece_count.toNat)
    (i : UInt64) :
    hasAnyLoop bf limit hlim i = true ↔
      ∃ k, i.toNat ≤ k ∧ k < limit.toNat ∧ bitAt bf k = true := by
  unfold hasAnyLoop
  by_cases hlt : i < limit
  · simp only [hlt, ↓reduceDIte]
    have hi_lt_lim : i.toNat < limit.toNat := UInt64.lt_iff_toNat_lt.mp hlt
    have hi_lt_pc : i.toNat < bf.piece_count.toNat := Nat.lt_of_lt_of_le hi_lt_lim hlim
    have hpc_lt : bf.piece_count.toNat < 2 ^ 32 := bf.piece_count.toBitVec.isLt
    have hadd8 : (i + 8).toNat = i.toNat + 8 := by
      rw [UInt64.toNat_add]
      have : (8 : UInt64).toNat = 8 := rfl
      rw [this]; exact Nat.mod_eq_of_lt (by omega)
    have hadd1 : (i + 1).toNat = i.toNat + 1 := by
      rw [UInt64.toNat_add]
      have : (1 : UInt64).toNat = 1 := rfl
      rw [this]; exact Nat.mod_eq_of_lt (by omega)
    have hdiv8 : (i / 8).toNat = i.toNat / 8 := by rw [UInt64.toNat_div]; rfl
    have hmod8 : (i % 8).toNat = i.toNat % 8 := by rw [UInt64.toNat_mod]; rfl
    have hbyte : (i / 8).toNat < bf.bits.size := by rw [hdiv8]; exact byteIdx_lt_size bf hi_lt_pc
    by_cases hskip : (i % 8 == 0 && bf.bits[(i / 8).toNat]'hbyte == 0) = true
    · -- Fast byte-skip branch: `i % 8 = 0` and `bits[i / 8] = 0`, jump by `+ 8`
      simp only [hskip, ↓reduceIte]
      have hboth := Bool.and_eq_true_iff.mp hskip
      have himod0 : i.toNat % 8 = 0 := by
        have := beq_iff_eq.mp hboth.1
        rw [← hmod8, this]; rfl
      have hzero_byte : bf.bits[i.toNat / 8]'(byteIdx_lt_size bf hi_lt_pc) = 0 := by
        have h1 := beq_iff_eq.mp hboth.2
        simpa [hdiv8] using h1
      have hdec : limit.toNat - (i + 8).toNat < limit.toNat - i.toNat := by omega
      rw [hasAnyLoop_iff bf limit hlim (i + 8)]
      constructor
      · rintro ⟨k, hk1, hk2, hbit⟩
        exact ⟨k, by omega, hk2, hbit⟩
      · rintro ⟨k, hk1, hk2, hbit⟩
        by_cases hk8 : k < i.toNat + 8
        · exfalso
          have hk_lt_pc : k < bf.piece_count.toNat := Nat.lt_of_lt_of_le hk2 hlim
          have hkdiv : k / 8 = i.toNat / 8 := by omega
          have hkz : bf.bits[k / 8]'(byteIdx_lt_size bf hk_lt_pc) = 0 := by
            simpa [hkdiv] using hzero_byte
          have hf := bitAt_false_of_zero_byte bf hk_lt_pc hkz
          rw [hf] at hbit; cases hbit
        · exact ⟨k, by omega, hk2, hbit⟩
    · -- Bit-test branch: test `bitAt bf i`, else step `+ 1`
      have hskipf : (i % 8 == 0 && bf.bits[(i / 8).toNat]'hbyte == 0) = false :=
        Bool.eq_false_iff.mpr hskip
      simp only [hskipf, Bool.false_eq_true, ↓reduceIte]
      by_cases hbi : bitAt bf i.toNat = true
      · simp only [hbi, ↓reduceIte, true_iff]
        exact ⟨i.toNat, Nat.le_refl _, hi_lt_lim, hbi⟩
      · have hbif : bitAt bf i.toNat = false := Bool.eq_false_iff.mpr hbi
        simp only [hbif, Bool.false_eq_true, ↓reduceIte]
        have hdec : limit.toNat - (i + 1).toNat < limit.toNat - i.toNat := by omega
        rw [hasAnyLoop_iff bf limit hlim (i + 1)]
        constructor
        · rintro ⟨k, hk1, hk2, hbit⟩
          exact ⟨k, by omega, hk2, hbit⟩
        · rintro ⟨k, hk1, hk2, hbit⟩
          have hne : k ≠ i.toNat := fun heq => hbi (heq ▸ hbit)
          exact ⟨k, by omega, hk2, hbit⟩
  · simp only [hlt, ↓reduceDIte, Bool.false_eq_true, false_iff]
    rintro ⟨k, hk1, hk2, _⟩
    have hge : limit.toNat ≤ i.toNat := by
      by_cases hlt' : i.toNat < limit.toNat
      · exact absurd (UInt64.lt_iff_toNat_lt.mpr hlt') hlt
      · omega
    omega
termination_by limit.toNat - i.toNat

/--
**Main `Bitfield.hasAny` Full Loop Semantic Equivalence Theorem**:
For any valid bitfield `bf` and arbitrary `first end_ : UInt32`:
`hasAny bf first end_ = true ↔ ∃ k, first.toNat ≤ k ∧ k < min end_.toNat bf.piece_count.toNat ∧ bitAt bf k = true`.
-/
theorem hasAny_iff (bf : State) (first end_ : UInt32) :
    hasAny bf first end_ = true ↔
      ∃ k, first.toNat ≤ k ∧ k < min end_.toNat bf.piece_count.toNat ∧ bitAt bf k = true := by
  unfold hasAny
  rw [hasAnyLoop_iff, min_u64_toNat]
  simp only [UInt32.toNat_toUInt64]

end Bitfield

-- ============================================================================
-- (c) `SmallSendPool` Full Stateful Cursor & Mask Invariant
--     (`src/io/buffer_pools.zig:619-674`)
-- ============================================================================

namespace SmallSendPool

/-- Number of 64-bit bitmap words for `slot_count` slots. -/
def numWords (slot_count : Nat) : Nat := (slot_count + 63) / 64

/-- Valid-bit mask for word `w` given `slot_count` (`src/io/buffer_pools.zig:634-637`). -/
def wordMask (slot_count w : Nat) : BitVec 64 :=
  if w = numWords slot_count - 1 ∧ slot_count % 64 ≠ 0 then
    (1#64 <<< (slot_count % 64)) - 1#64
  else
    BitVec.allOnes 64

/-- Bit-exactness of `(1#64 <<< t) - 1#64` for `t < 64`. -/
theorem tail_mask_getLsbD (t b : Nat) (ht : t < 64) :
    ((1#64 <<< t) - 1#64).getLsbD b = decide (b < t) := by
  have hpow : 2 ^ t < 2 ^ 64 := Nat.pow_lt_pow_right (by decide) ht
  have hpos : 1 ≤ 2 ^ t := Nat.one_le_two_pow
  have htoNat : ((1#64 <<< t) - 1#64).toNat = 2 ^ t - 1 := by
    simp [BitVec.toNat_sub, BitVec.toNat_shiftLeft]
    omega
  rw [← BitVec.testBit_toNat, htoNat, Nat.testBit_two_pow_sub_one]

/--
**`SmallSendPool.init` tail-mask exactness**:
For all `slot_count`, every word `w < numWords slot_count`, and every
bit `b < 64`, bit `b` of `wordMask slot_count w` is `1` iff `w * 64 + b < slot_count`.
-/
theorem wordMask_getLsbD (slot_count w b : Nat)
    (hw : w < numWords slot_count) (hb : b < 64) :
    (wordMask slot_count w).getLsbD b = decide (w * 64 + b < slot_count) := by
  unfold wordMask numWords at *
  by_cases hcond : w = (slot_count + 63) / 64 - 1 ∧ slot_count % 64 ≠ 0
  · rw [if_pos hcond]
    rw [tail_mask_getLsbD (slot_count % 64) b (Nat.mod_lt _ (by decide))]
    have hlt_iff : b < slot_count % 64 ↔ w * 64 + b < slot_count := by omega
    by_cases h : b < slot_count % 64
    · simp [h, hlt_iff.mp h]
    · have h2 : ¬ (w * 64 + b < slot_count) := fun hc => h (hlt_iff.mpr hc)
      simp [h, h2]
  · rw [if_neg hcond]
    simp only [BitVec.getLsbD_allOnes, hb, decide_true]
    have hlt : w * 64 + b < slot_count := by omega
    simp [hlt]

/-- `slot_count = 0` produces `numWords = 0` and `tail = 0` (no `free.len - 1` underflow). -/
theorem init_zero_safe : numWords 0 = 0 ∧ 0 % 64 = 0 := ⟨rfl, rfl⟩

/-- Lowest set bit index (`@ctz(word)`) of a 64-bit word (returns `64` iff `w = 0`). -/
def ctzAux (w : BitVec 64) : Nat → Nat
  | 0 => 64
  | fuel + 1 =>
    let bit := 64 - (fuel + 1)
    if w.getLsbD bit then bit else ctzAux w fuel

def ctz64 (w : BitVec 64) : Nat := ctzAux w 64

private theorem ctzAux_spec (w : BitVec 64) :
    ∀ (fuel : Nat), fuel ≤ 64 →
      (∀ k, k < 64 - fuel → w.getLsbD k = false) →
      (ctzAux w fuel < 64 ∧ w.getLsbD (ctzAux w fuel) = true ∧
        ∀ k, k < ctzAux w fuel → w.getLsbD k = false) ∨
      (ctzAux w fuel = 64 ∧ ∀ k, k < 64 → w.getLsbD k = false)
  | 0, _, hall => Or.inr ⟨rfl, hall⟩
  | fuel + 1, hle, hall => by
    unfold ctzAux
    by_cases hbit : w.getLsbD (64 - (fuel + 1)) = true
    · simp only [hbit, ↓reduceIte]
      exact Or.inl ⟨by omega, trivial, hall⟩
    · have hfalse : w.getLsbD (64 - (fuel + 1)) = false := Bool.eq_false_iff.mpr hbit
      simp only [hfalse, Bool.false_eq_true, ↓reduceIte]
      apply ctzAux_spec w fuel (by omega)
      intro k hk
      by_cases hkeq : k = 64 - (fuel + 1)
      · exact hkeq ▸ hfalse
      · exact hall k (by omega)

theorem ctz64_spec {w : BitVec 64} (hne : w ≠ 0#64) :
    ctz64 w < 64 ∧
    w.getLsbD (ctz64 w) = true ∧
    ∀ k, k < ctz64 w → w.getLsbD k = false := by
  rcases ctzAux_spec w 64 (Nat.le_refl _) (fun k hk => by omega) with h | ⟨_, hall⟩
  · exact h
  · exfalso
    apply hne
    apply BitVec.eq_of_getLsbD_eq
    intro k hk
    simp only [BitVec.getLsbD_zero]
    exact hall k hk

/--
**Kernighan's trick exactness (`word & (word - 1) == word ^ (1 << @ctz(word))`)**:
Clearing the lowest set bit with `w &&& (w - 1)` flips ONLY bit `c = ctz64 w`!
-/
theorem clear_lowest_bit (w : BitVec 64) (c : Nat) (hc : c < 64)
    (hset : w.getLsbD c = true) (hlow : ∀ k, k < c → w.getLsbD k = false) :
    (w &&& (w - 1#64)) = (w ^^^ (1#64 <<< c)) := by
  have hw_pos : 0 < w.toNat := by
    by_cases hz : w.toNat = 0
    · have : w.getLsbD c = false := by rw [← BitVec.testBit_toNat, hz]; simp
      simp [hset] at this
    · omega
  have hmod_low : w.toNat % 2 ^ c = 0 := by
    apply Nat.eq_of_testBit_eq
    intro k
    rw [Nat.testBit_mod_two_pow]
    by_cases hkc : k < c
    · simp only [hkc, decide_true, Bool.true_and, Nat.zero_testBit]
      rw [BitVec.testBit_toNat]
      exact hlow k hkc
    · simp [hkc]
  have hdiv_odd : (w.toNat / 2 ^ c) % 2 = 1 := by
    have h1 := hset
    rw [← BitVec.testBit_toNat, Nat.testBit, Nat.shiftRight_eq_div_pow, Nat.one_and_eq_mod_two] at h1
    rcases Nat.mod_two_eq_zero_or_one (w.toNat / 2 ^ c) with h0 | h1'
    · rw [h0] at h1; simp at h1
    · exact h1'
  let q := w.toNat / 2 ^ (c + 1)
  have hdecomp : w.toNat = 2 ^ (c + 1) * q + 2 ^ c := by
    have h1 := Nat.div_add_mod w.toNat (2 ^ c)
    have h2 := Nat.div_add_mod (w.toNat / 2 ^ c) 2
    rw [hmod_low, Nat.add_zero] at h1
    rw [hdiv_odd] at h2
    have hq : w.toNat / 2 ^ c / 2 = q := by
      simp only [q, Nat.div_div_eq_div_mul, ← Nat.pow_succ]
    rw [hq] at h2
    have hpow : 2 ^ (c + 1) = 2 ^ c * 2 := Nat.pow_succ 2 c
    calc w.toNat = 2 ^ c * (w.toNat / 2 ^ c) := h1.symm
      _ = 2 ^ c * (2 * q + 1) := by rw [← h2]
      _ = (2 ^ c * 2) * q + 2 ^ c := by rw [Nat.mul_add, Nat.mul_one, Nat.mul_assoc]
      _ = 2 ^ (c + 1) * q + 2 ^ c := by rw [← hpow]
  have hsub_toNat : (w - 1#64).toNat = w.toNat - 1 := by
    rw [BitVec.toNat_sub]
    have hlt := w.isLt
    simp only [BitVec.toNat_ofNat]
    omega
  have hsub_decomp : (w - 1#64).toNat = 2 ^ (c + 1) * q + (2 ^ c - 1) := by
    rw [hsub_toNat, hdecomp]
    have : 1 ≤ 2 ^ c := Nat.one_le_two_pow
    omega
  apply BitVec.eq_of_getLsbD_eq
  intro k hk
  simp only [BitVec.getLsbD_and, BitVec.getLsbD_xor, BitVec.getLsbD_shiftLeft,
    BitVec.getLsbD_one]
  by_cases hkc : k < c
  · have hwk : w.getLsbD k = false := hlow k hkc
    have hnot : ¬ (c ≤ k) := by omega
    simp [hwk, hnot]
  · by_cases heq : k = c
    · subst heq
      have hsub_k : (w - 1#64).getLsbD k = false := by
        rw [← BitVec.testBit_toNat, hsub_decomp, Nat.testBit, Nat.shiftRight_eq_div_pow,
          Nat.one_and_eq_mod_two]
        have hpow : 2 ^ (k + 1) = 2 ^ k * 2 := Nat.pow_succ 2 k
        have hdiv : (2 ^ (k + 1) * q + (2 ^ k - 1)) / 2 ^ k = 2 * q := by
          rw [hpow, Nat.mul_assoc, Nat.mul_add_div (Nat.two_pow_pos k)]
          have hlt : 2 ^ k - 1 < 2 ^ k := by have := Nat.two_pow_pos k; omega
          rw [Nat.div_eq_of_lt hlt, Nat.add_zero]
        rw [hdiv]
        simp
      rw [hset, hsub_k]
      simp [hk]
    · have hgt : c < k := by omega
      have hsub_eq : (w - 1#64).getLsbD k = w.getLsbD k := by
        rw [← BitVec.testBit_toNat, ← BitVec.testBit_toNat, hsub_decomp, hdecomp]
        simp only [Nat.testBit, Nat.shiftRight_eq_div_pow]
        rcases Nat.pow_dvd_pow 2 hgt with ⟨m, hm⟩
        have h1 : (2 ^ (c + 1) * q + (2 ^ c - 1)) / 2 ^ k = q / m := by
          rw [hm, ← Nat.div_div_eq_div_mul, Nat.mul_add_div (Nat.two_pow_pos (c + 1))]
          have hlt : 2 ^ c - 1 < 2 ^ (c + 1) := by rw [Nat.pow_succ]; have := Nat.two_pow_pos c; omega
          rw [Nat.div_eq_of_lt hlt, Nat.add_zero]
        have h2 : (2 ^ (c + 1) * q + 2 ^ c) / 2 ^ k = q / m := by
          rw [hm, ← Nat.div_div_eq_div_mul, Nat.mul_add_div (Nat.two_pow_pos (c + 1))]
          have hlt : 2 ^ c < 2 ^ (c + 1) := by rw [Nat.pow_succ]; have := Nat.two_pow_pos c; omega
          rw [Nat.div_eq_of_lt hlt, Nat.add_zero]
        rw [h1, h2]
      have hne0 : k - c ≠ 0 := by omega
      simp [hsub_eq, hne0]

private theorem getLsbD_one_shiftLeft_ne (c k : Nat) (hne : k ≠ c) :
    (1#64 <<< c).getLsbD k = false := by
  simp only [BitVec.getLsbD_shiftLeft, BitVec.getLsbD_one]
  by_cases hlt : k < c
  · simp [hlt]
  · have : k - c ≠ 0 := by omega
    simp [hlt, this]

private theorem getLsbD_one_shiftLeft_self (c : Nat) (hc : c < 64) :
    (1#64 <<< c).getLsbD c = true := by
  simp [hc]

/-- Stateful model of `SmallSendPool` (`src/io/buffer_pools.zig:619-674`). -/
structure Pool where
  free : Array (BitVec 64)
  slot_count : Nat
  first : Nat
  deriving DecidableEq, Repr

/-- Whether slot `s` is currently free in `p`'s bitmap. -/
def slotIsFree (p : Pool) (s : Nat) : Bool :=
  if h : s / 64 < p.free.size then
    (p.free[s / 64]'h).getLsbD (s % 64)
  else
    false

/-- Full stateful cursor and tail-mask invariant of `SmallSendPool`. -/
structure Inv (p : Pool) : Prop where
  slot_le : p.slot_count ≤ 65536
  size_eq : p.free.size = numWords p.slot_count
  first_le : p.first ≤ p.free.size
  cursor_zero : ∀ (w : Nat), w < p.first → ∀ (hws : w < p.free.size), p.free[w]'hws = 0#64
  mask_valid : ∀ (w : Nat) (hw : w < p.free.size),
    (p.free[w]'hw &&& ~~~(wordMask p.slot_count w)) = 0#64

/-- Exact model of `SmallSendPool.init` (`src/io/buffer_pools.zig:629-639`). -/
def init (slot_count : Nat) : Pool :=
  { free := Array.ofFn (fun (w : Fin (numWords slot_count)) => wordMask slot_count w.val)
  , slot_count := slot_count
  , first := 0 }

/--
Structurally recursive helper for the `while (self.first < self.free.len)` loop
in `SmallSendPool.alloc` (`src/io/buffer_pools.zig:649-660`). With initial fuel
`free.size - cur`, each iteration increments `cur` by 1 until `cur = free.size`.
-/
def allocLoopAux : Nat → Array (BitVec 64) → Nat → Option Nat × Array (BitVec 64) × Nat
  | 0, free, cur => (none, free, cur)
  | fuel + 1, free, cur =>
    if h : cur < free.size then
      let word := free[cur]'h
      if word == 0#64 then
        allocLoopAux fuel free (cur + 1)
      else
        let idx := cur * 64 + ctz64 word
        let free' := free.set cur (word &&& (word - 1#64)) h
        (some idx, free', cur)
    else
      (none, free, cur)

/-- Exact model of `SmallSendPool.alloc` (`src/io/buffer_pools.zig:647-663`). -/
def alloc (p : Pool) : Option Nat × Pool :=
  let (res, free', first') := allocLoopAux (p.free.size - p.first) p.free p.first
  (res, { p with free := free', first := first' })

/-- Exact model of `SmallSendPool.release` (`src/io/buffer_pools.zig:665-673`). -/
def release (p : Pool) (slot : Nat) : Pool :=
  let index := slot / 64
  let bit : BitVec 64 := 1#64 <<< (slot % 64)
  if h : index < p.free.size then
    { p with
        free := p.free.set index ((p.free[index]'h) ||| bit) h
        first := min p.first index }
  else
    p

/-- `init` establishes `Inv` and marks every slot `< slot_count` free. -/
theorem init_inv (slot_count : Nat) (hle : slot_count ≤ 65536) :
    Inv (init slot_count) ∧
    ∀ s < slot_count, slotIsFree (init slot_count) s = true := by
  refine ⟨⟨hle, by simp [init], Nat.zero_le _, (fun w hw _ => by simp [init] at hw), ?_⟩, ?_⟩
  · intro w hw
    simp only [init, Array.getElem_ofFn]
    apply BitVec.eq_of_getLsbD_eq
    intro k hk
    simp [hk]
  · intro s hs
    have hw : s / 64 < numWords slot_count := by simp only [numWords]; omega
    unfold slotIsFree
    simp only [init, Array.size_ofFn, hw, ↓reduceDIte, Array.getElem_ofFn]
    rw [wordMask_getLsbD slot_count (s / 64) (s % 64) hw (Nat.mod_lt _ (by decide))]
    have : s / 64 * 64 + s % 64 < slot_count := by omega
    simp [this]

private theorem mask_bit_bound {slot_count w b : Nat} {word : BitVec 64}
    (hw : w < numWords slot_count) (hb : b < 64)
    (hmask : (word &&& ~~~(wordMask slot_count w)) = 0#64)
    (hset : word.getLsbD b = true) :
    w * 64 + b < slot_count := by
  have hz : (word &&& ~~~(wordMask slot_count w)).getLsbD b = false := by
    rw [hmask]; simp
  rw [BitVec.getLsbD_and, BitVec.getLsbD_not, hset, wordMask_getLsbD slot_count w b hw hb] at hz
  simp only [hb, decide_true, Bool.true_and] at hz
  by_cases hlt : w * 64 + b < slot_count
  · exact hlt
  · simp [hlt] at hz

private theorem allocLoopAux_spec (slot_count : Nat) :
    ∀ (fuel : Nat) (free : Array (BitVec 64)) (cur : Nat),
      fuel = free.size - cur →
      free.size = numWords slot_count →
      cur ≤ free.size →
      (∀ (w : Nat), w < cur → ∀ (hws : w < free.size), free[w]'hws = 0#64) →
      (∀ (w : Nat) (hw : w < free.size), (free[w]'hw &&& ~~~(wordMask slot_count w)) = 0#64) →
      let (res, free', first') := allocLoopAux fuel free cur
      free'.size = free.size ∧
      first' ≤ free'.size ∧
      (∀ (w : Nat), w < first' → ∀ (hws : w < free'.size), free'[w]'hws = 0#64) ∧
      (∀ (w : Nat) (hw : w < free'.size), (free'[w]'hw &&& ~~~(wordMask slot_count w)) = 0#64) ∧
      (∀ idx, res = some idx →
        idx < slot_count ∧
        (∀ hw : idx / 64 < free.size, (free[idx / 64]'hw).getLsbD (idx % 64) = true) ∧
        (∀ hw : idx / 64 < free'.size, (free'[idx / 64]'hw).getLsbD (idx % 64) = false) ∧
        (∀ s, s ≠ idx →
          ∀ (h1 : s / 64 < free.size) (h2 : s / 64 < free'.size),
            (free'[s / 64]'h2).getLsbD (s % 64) = (free[s / 64]'h1).getLsbD (s % 64))) ∧
      (res = none → ∀ (w : Nat) (hw : w < free.size), free[w]'hw = 0#64)
  | 0, free, cur, hfuel, _, hcur, hzero, hmask => by
    have heq : cur = free.size := by omega
    dsimp only [allocLoopAux]
    refine ⟨rfl, hcur, hzero, hmask, (fun _ h => by cases h), fun _ w hw => hzero w (heq ▸ hw) hw⟩
  | fuel + 1, free, cur, hfuel, hsize, hcur, hzero, hmask => by
    have hlt : cur < free.size := by omega
    unfold allocLoopAux
    simp only [hlt, ↓reduceDIte]
    by_cases hw0 : ((free[cur]'hlt) == 0#64) = true
    · simp only [hw0, ↓reduceIte]
      have hweq0 : free[cur]'hlt = 0#64 := beq_iff_eq.mp hw0
      have hzero' : ∀ (w : Nat) (hw : w < cur + 1) (hws : w < free.size), free[w]'hws = 0#64 := by
        intro w hw hws
        by_cases hwc : w = cur
        · subst hwc; exact hweq0
        · exact hzero w (by omega) hws
      exact allocLoopAux_spec slot_count fuel free (cur + 1) (by omega) hsize (by omega) hzero' hmask
    · have hw0f : ((free[cur]'hlt) == 0#64) = false := Bool.eq_false_iff.mpr hw0
      simp only [hw0f, Bool.false_eq_true, ↓reduceIte]
      have hne0 : (free[cur]'hlt) ≠ 0#64 := fun heq => hw0 (beq_iff_eq.mpr heq)
      obtain ⟨hctz_lt, hctz_set, hctz_low⟩ := ctz64_spec hne0
      have hclear : ((free[cur]'hlt) &&& ((free[cur]'hlt) - 1#64)) =
          ((free[cur]'hlt) ^^^ (1#64 <<< ctz64 (free[cur]'hlt))) :=
        clear_lowest_bit (free[cur]'hlt) (ctz64 (free[cur]'hlt)) hctz_lt hctz_set hctz_low
      have hsize' : (free.set cur ((free[cur]'hlt) &&& ((free[cur]'hlt) - 1#64)) hlt).size = free.size :=
        Array.size_set _
      have hidx_lt : cur * 64 + ctz64 (free[cur]'hlt) < slot_count :=
        mask_bit_bound (hsize ▸ hlt) hctz_lt (hmask cur hlt) hctz_set
      have hidx_div : (cur * 64 + ctz64 (free[cur]'hlt)) / 64 = cur := by omega
      have hidx_mod : (cur * 64 + ctz64 (free[cur]'hlt)) % 64 = ctz64 (free[cur]'hlt) := by omega
      refine ⟨hsize', by rw [hsize']; omega, ?_, ?_, ?_, (fun h => by cases h)⟩
      · intro w hw hws
        have hne_wc : cur ≠ w := by omega
        rw [Array.getElem_set_ne hlt _ hne_wc]
        exact hzero w hw (hsize' ▸ hws)
      · intro w hw
        by_cases hwc : w = cur
        · subst hwc
          rw [Array.getElem_set_self, hclear]
          apply BitVec.eq_of_getLsbD_eq
          intro k hk
          have hm0 : ((free[w]'hlt) &&& ~~~(wordMask slot_count w)).getLsbD k = false := by
            rw [hmask w hlt]; simp
          rw [BitVec.getLsbD_and] at hm0
          rw [BitVec.getLsbD_and, BitVec.getLsbD_xor, BitVec.getLsbD_zero]
          by_cases hkc : k = ctz64 (free[w]'hlt)
          · subst hkc
            rw [hctz_set, getLsbD_one_shiftLeft_self _ hctz_lt]
            rfl
          · rw [getLsbD_one_shiftLeft_ne _ k hkc, Bool.xor_false]
            exact hm0
        · have hne_cw : cur ≠ w := fun h => hwc h.symm
          rw [Array.getElem_set_ne hlt _ hne_cw]
          exact hmask w (hsize' ▸ hw)
      · intro j hj
        cases hj
        refine ⟨hidx_lt, ?_, ?_, ?_⟩
        · intro _; simp only [hidx_div, hidx_mod]; exact hctz_set
        · intro _
          simp only [hidx_div, hidx_mod]
          rw [Array.getElem_set_self, hclear, BitVec.getLsbD_xor, hctz_set,
            getLsbD_one_shiftLeft_self _ hctz_lt]
          rfl
        · intro s hs h1 h2
          by_cases hsd : s / 64 = cur
          · have hsm : s % 64 ≠ ctz64 (free[cur]'hlt) := by
              intro hm; apply hs; omega
            simp only [hsd]
            rw [Array.getElem_set_self, hclear, BitVec.getLsbD_xor,
              getLsbD_one_shiftLeft_ne _ _ hsm, Bool.xor_false]
          · have hne_cs : cur ≠ s / 64 := fun h => hsd h.symm
            rw [Array.getElem_set_ne hlt _ hne_cs]

/--
**`SmallSendPool.alloc` Full Stateful Theorem**:
- Preserves `Inv` (including cursor invariant `∀ w < first', free'[w] = 0` and tail mask)
- Any returned slot `idx` satisfies `idx < slot_count` (fits in `u16`), flips ONLY `idx` from free to allocated
- **Never misses a free slot**: if `∃ s < slot_count, slotIsFree p s = true`, then `alloc p` returns `some idx`!
-/
theorem alloc_correct {p : Pool} (hinv : Inv p) :
    let (res, p') := alloc p
    Inv p' ∧
    (∀ idx, res = some idx →
      idx < p.slot_count ∧ idx < 65536 ∧
      slotIsFree p idx = true ∧ slotIsFree p' idx = false ∧
      ∀ s, s ≠ idx → slotIsFree p' s = slotIsFree p s) ∧
    ((∃ s, s < p.slot_count ∧ slotIsFree p s = true) → res.isSome = true) := by
  unfold alloc
  have hsp := allocLoopAux_spec p.slot_count (p.free.size - p.first) p.free p.first rfl
    hinv.size_eq hinv.first_le hinv.cursor_zero hinv.mask_valid
  revert hsp
  generalize allocLoopAux (p.free.size - p.first) p.free p.first = res
  rcases res with ⟨opt, free', first'⟩
  rintro ⟨hsize, hfirst, hzero, hmask, hsome, hnone⟩
  dsimp only []
  refine ⟨⟨hinv.slot_le, by rw [hsize, hinv.size_eq], hfirst, hzero, hmask⟩, ?_, ?_⟩
  · intro idx hopt
    obtain ⟨hlt, hwas, hnow, hother⟩ := hsome idx hopt
    have hw : idx / 64 < p.free.size := by rw [hinv.size_eq, numWords]; omega
    have hw' : idx / 64 < free'.size := hsize ▸ hw
    refine ⟨hlt, by have := hinv.slot_le; omega, ?_, ?_, ?_⟩
    · simp only [slotIsFree, hw, ↓reduceDIte]; exact hwas hw
    · simp only [slotIsFree, hw', ↓reduceDIte]; exact hnow hw'
    · intro s hne
      unfold slotIsFree
      by_cases hs : s / 64 < p.free.size
      · have hs' : s / 64 < free'.size := hsize ▸ hs
        simp only [hs, hs', ↓reduceDIte]
        exact hother s hne hs hs'
      · have hs' : ¬ (s / 64 < free'.size) := by omega
        simp only [hs, hs', ↓reduceDIte]
  · rintro ⟨s, hslt, hsfree⟩
    cases opt with
    | some _ => rfl
    | none =>
      exfalso
      have hw : s / 64 < p.free.size := by rw [hinv.size_eq, numWords]; omega
      have hfw : p.free[s / 64]'hw = 0#64 := hnone rfl (s / 64) hw
      unfold slotIsFree at hsfree
      simp only [hw, ↓reduceDIte, hfw, BitVec.getLsbD_zero] at hsfree
      cases hsfree

/--
**`SmallSendPool.release` Full Stateful Theorem**:
For any valid `slot < p.slot_count`, `release p slot` preserves `Inv` (both the
cursor invariant `∀ w < min first (slot / 64), free'[w] = 0` AND the tail mask!)
and sets ONLY bit `slot` to `true`.
-/
theorem release_correct {p : Pool} (hinv : Inv p) {slot : Nat} (hslot : slot < p.slot_count) :
    let p' := release p slot
    Inv p' ∧
    slotIsFree p' slot = true ∧
    (∀ s, s ≠ slot → slotIsFree p' s = slotIsFree p s) := by
  have hidx_lt : slot / 64 < p.free.size := by rw [hinv.size_eq, numWords]; omega
  unfold release
  simp only [hidx_lt, ↓reduceDIte]
  have hsize' : (p.free.set (slot / 64) ((p.free[slot / 64]'hidx_lt) ||| (1#64 <<< (slot % 64))) hidx_lt).size =
      p.free.size := Array.size_set _
  refine ⟨⟨hinv.slot_le, by dsimp only []; rw [hsize', hinv.size_eq],
    by dsimp only []; rw [hsize']; have := hinv.first_le; omega, ?_, ?_⟩, ?_, ?_⟩
  · -- cursor invariant: `w < min p.first (slot / 64)` implies `w < p.first` and `w ≠ slot / 64`
    intro w hw hws
    dsimp only [] at hw hws ⊢
    have hw_first : w < p.first := Nat.lt_of_lt_of_le hw (Nat.min_le_left _ _)
    have hw_idx : w < slot / 64 := Nat.lt_of_lt_of_le hw (Nat.min_le_right _ _)
    have hne : slot / 64 ≠ w := by omega
    rw [Array.getElem_set_ne hidx_lt _ hne]
    exact hinv.cursor_zero w hw_first (hsize' ▸ hws)
  · -- tail-mask invariant: bit `slot % 64` lies inside `wordMask p.slot_count (slot / 64)`!
    intro w hw
    dsimp only [] at hw ⊢
    by_cases hwi : w = slot / 64
    · subst hwi
      rw [Array.getElem_set_self]
      apply BitVec.eq_of_getLsbD_eq
      intro k hk
      have hm0 : ((p.free[slot / 64]'hidx_lt) &&& ~~~(wordMask p.slot_count (slot / 64))).getLsbD k = false := by
        rw [hinv.mask_valid (slot / 64) hidx_lt]; simp
      rw [BitVec.getLsbD_and] at hm0
      rw [BitVec.getLsbD_and, BitVec.getLsbD_or, BitVec.getLsbD_zero]
      by_cases hks : k = slot % 64
      · subst hks
        have hwm : (wordMask p.slot_count (slot / 64)).getLsbD (slot % 64) = true := by
          rw [wordMask_getLsbD p.slot_count (slot / 64) (slot % 64) (hinv.size_eq ▸ hidx_lt)
            (Nat.mod_lt _ (by decide))]
          have : (slot / 64) * 64 + slot % 64 < p.slot_count := by omega
          simp [this]
        rw [BitVec.getLsbD_not, hwm]; simp
      · rw [getLsbD_one_shiftLeft_ne _ k hks, Bool.or_false]
        exact hm0
    · have hne : slot / 64 ≠ w := fun h => hwi h.symm
      rw [Array.getElem_set_ne hidx_lt _ hne]
      exact hinv.mask_valid w (hsize' ▸ hw)
  · -- `slotIsFree p' slot = true`
    have hlt' : slot / 64 < (p.free.set (slot / 64) ((p.free[slot / 64]'hidx_lt) ||| (1#64 <<< (slot % 64))) hidx_lt).size :=
      hsize' ▸ hidx_lt
    unfold slotIsFree
    dsimp only []
    simp only [hlt', ↓reduceDIte]
    rw [Array.getElem_set_self, BitVec.getLsbD_or,
      getLsbD_one_shiftLeft_self _ (Nat.mod_lt _ (by decide)), Bool.or_true]
  · -- other slots unchanged
    intro s hne
    unfold slotIsFree
    dsimp only []
    by_cases hs : s / 64 < p.free.size
    · have hs' : s / 64 < (p.free.set (slot / 64) ((p.free[slot / 64]'hidx_lt) ||| (1#64 <<< (slot % 64))) hidx_lt).size :=
        hsize' ▸ hs
      simp only [hs, hs', ↓reduceDIte]
      by_cases hsd : s / 64 = slot / 64
      · have hsm : s % 64 ≠ slot % 64 := by
          intro hm; apply hne; omega
        simp only [hsd]
        rw [Array.getElem_set_self, BitVec.getLsbD_or,
          getLsbD_one_shiftLeft_ne _ _ hsm, Bool.or_false]
      · have hne_is : slot / 64 ≠ s / 64 := fun h => hsd h.symm
        rw [Array.getElem_set_ne hidx_lt _ hne_is]
    · have hs' : ¬ (s / 64 < (p.free.set (slot / 64) ((p.free[slot / 64]'hidx_lt) ||| (1#64 <<< (slot % 64))) hidx_lt).size) := by
        rw [hsize']; exact hs
      simp only [hs, hs', ↓reduceDIte]

/--
Non-vacuity witness: releasing an invalid `slot = 1 ≥ slot_count = 1` sets an
out-of-range tail bit and causes the next `alloc` to return `idx = 1 ≥ slot_count`!
-/
theorem bug_witness_unguarded_release_oob :
    let p0 := init 1
    let (_, p1) := alloc p0
    let p2 := release p1 1
    let (res, _) := alloc p2
    res = some 1 ∧ 1 ≥ p0.slot_count := by
  decide

end SmallSendPool

-- ============================================================================
-- (d) & (e) `TieredArena` `UInt64`-Exact Cap & Accounting + Bug Witness
--           (`src/rpc/scratch.zig:139-144, 238-301`)
-- ============================================================================

namespace TieredArena

/-- `UInt64`-exact state model of `TieredArena` (`src/rpc/scratch.zig:85-104`). -/
structure State where
  slab_bytes : UInt64
  cap_bytes : UInt64
  fba_end : UInt64
  spill_bytes : UInt64
  used_bytes : UInt64
  deriving DecidableEq, Repr

/--
Exact `UInt64` invariant of `TieredArena`:
- `0 < slab_bytes ≤ cap_bytes`
- `fba_end ≤ slab_bytes`
- `used_bytes ≤ cap_bytes`
- `used_bytes.toNat = fba_end.toNat + spill_bytes.toNat` (exact, no wrap!)
-/
structure Inv (s : State) : Prop where
  slab_pos : 0 < s.slab_bytes.toNat
  slab_le_cap : s.slab_bytes ≤ s.cap_bytes
  fba_le_slab : s.fba_end ≤ s.slab_bytes
  used_le_cap : s.used_bytes ≤ s.cap_bytes
  used_eq : s.used_bytes.toNat = s.fba_end.toNat + s.spill_bytes.toNat

/-- No unsigned underflow in `self.used_bytes - self.fba.end_index` (`scratch.zig:294`). -/
theorem Inv.spilled_no_underflow {s : State} (h : Inv s) :
    s.fba_end ≤ s.used_bytes ∧ s.used_bytes - s.fba_end = s.spill_bytes := by
  have hle : s.fba_end.toNat ≤ s.used_bytes.toNat := by have := h.used_eq; omega
  refine ⟨UInt64.le_iff_toNat_le.mpr hle, ?_⟩
  apply UInt64.eq_of_toBitVec_eq
  apply BitVec.eq_of_toNat_eq
  have hsub := UInt64.toNat_sub_of_le s.used_bytes s.fba_end (UInt64.le_iff_toNat_le.mpr hle)
  have hu := h.used_eq
  change (s.used_bytes - s.fba_end).toNat = s.spill_bytes.toNat
  omega

/-- Exact model of `TieredArena.init` (`src/rpc/scratch.zig:114-124`). -/
def init (slab_bytes cap_bytes : UInt64) : State :=
  { slab_bytes := slab_bytes
  , cap_bytes := cap_bytes
  , fba_end := 0
  , spill_bytes := 0
  , used_bytes := 0 }

/-- Exact model of `TieredArena.reset` (`src/rpc/scratch.zig:139-144`). -/
def reset (s : State) : State :=
  { s with fba_end := 0, spill_bytes := 0, used_bytes := 0 }

/--
Exact `UInt64` model of `TieredArena.vtableAlloc` (`src/rpc/scratch.zig:238-284`):
- Rejects immediately if `len > cap_bytes - used_bytes`
- Tries slab with alignment padding `pad`: succeeds iff `pad + len` fits in
  `slab_bytes - fba_end` AND `taken = pad + len ≤ cap_bytes - used_bytes`
- Otherwise rolls back `fba_end` and spills `len` bytes to parent (if `parent_ok`).
-/
def vtableAlloc (s : State) (len pad : UInt64) (parent_ok : Bool) : State × Bool :=
  if len > s.cap_bytes - s.used_bytes then
    (s, false)
  else
    if pad ≤ s.slab_bytes - s.fba_end && len ≤ (s.slab_bytes - s.fba_end) - pad then
      let taken := pad + len
      if taken ≤ s.cap_bytes - s.used_bytes then
        ({ s with
            fba_end := s.fba_end + taken
            used_bytes := s.used_bytes + taken }, true)
      else
        if parent_ok then
          ({ s with
              spill_bytes := s.spill_bytes + len
              used_bytes := s.used_bytes + len }, true)
        else
          (s, false)
    else
      if parent_ok then
        ({ s with
            spill_bytes := s.spill_bytes + len
            used_bytes := s.used_bytes + len }, true)
      else
        (s, false)

/--
Exact `UInt64` model of `TieredArena.vtableResize` (`src/rpc/scratch.zig:286-301`):
- Cap precheck: if `new_len > buf_len` and `new_len - buf_len > cap_bytes - used_bytes`, refuse
- Non-slab (spilled) slices: refuse
- Slab slices: compute `spilled = used_bytes - fba_end`, run FBA resize (tail
  grow/shrink moves `fba_end`; inner shrink succeeds leaving `fba_end` unchanged;
  inner grow fails), and set `used_bytes = spilled + fba_end'`.
-/
def vtableResize (s : State) (buf_len new_len : UInt64) (in_slab is_last : Bool) : State × Bool :=
  if new_len > buf_len && (new_len - buf_len) > (s.cap_bytes - s.used_bytes) then
    (s, false)
  else if !in_slab then
    (s, false)
  else
    let spilled := s.used_bytes - s.fba_end
    let (fba_end', ok) :=
      if is_last then
        if new_len ≤ buf_len then
          (s.fba_end - (buf_len - new_len), true)
        else if (new_len - buf_len) ≤ (s.slab_bytes - s.fba_end) then
          (s.fba_end + (new_len - buf_len), true)
        else
          (s.fba_end, false)
      else if new_len ≤ buf_len then
        (s.fba_end, true)
      else
        (s.fba_end, false)
    ({ s with fba_end := fba_end', used_bytes := spilled + fba_end' }, ok)

theorem init_inv (slab_bytes cap_bytes : UInt64)
    (hpos : 0 < slab_bytes.toNat) (hle : slab_bytes ≤ cap_bytes) :
    Inv (init slab_bytes cap_bytes) := by
  refine ⟨hpos, hle, UInt64.le_iff_toNat_le.mpr (Nat.zero_le _),
    UInt64.le_iff_toNat_le.mpr (Nat.zero_le _), rfl⟩

theorem reset_inv {s : State} (h : Inv s) : Inv (reset s) := by
  refine ⟨h.slab_pos, h.slab_le_cap, UInt64.le_iff_toNat_le.mpr (Nat.zero_le _),
    UInt64.le_iff_toNat_le.mpr (Nat.zero_le _), rfl⟩

private theorem u64_add_toNat {a b : UInt64} (h : a.toNat + b.toNat < 2 ^ 64) :
    (a + b).toNat = a.toNat + b.toNat := by
  rw [UInt64.toNat_add]; exact Nat.mod_eq_of_lt h

private theorem u64_sub_toNat {a b : UInt64} (h : b.toNat ≤ a.toNat) :
    (a - b).toNat = a.toNat - b.toNat :=
  UInt64.toNat_sub_of_le a b (UInt64.le_iff_toNat_le.mpr h)

private theorem u64_le_of_not_gt {a b : UInt64} (h : ¬ (a > b)) : a.toNat ≤ b.toNat := by
  by_cases hlt : b.toNat < a.toNat
  · exact absurd (UInt64.lt_iff_toNat_lt.mpr hlt) h
  · omega

private theorem u64_lt_of_not_le {a b : UInt64} (h : ¬ (a ≤ b)) : b.toNat < a.toNat := by
  by_cases hle : a.toNat ≤ b.toNat
  · exact absurd (UInt64.le_iff_toNat_le.mpr hle) h
  · omega

/-- **`TieredArena.vtableAlloc` `UInt64`-exact invariant preservation** (slab, rollback, and spill). -/
theorem vtableAlloc_inv {s : State} (h : Inv s) (len pad : UInt64) (parent_ok : Bool) :
    Inv (vtableAlloc s len pad parent_ok).1 := by
  have hcap_lt : s.cap_bytes.toNat < 2 ^ 64 := s.cap_bytes.toBitVec.isLt
  have hslab_le : s.slab_bytes.toNat ≤ s.cap_bytes.toNat := UInt64.le_iff_toNat_le.mp h.slab_le_cap
  have hfba_le : s.fba_end.toNat ≤ s.slab_bytes.toNat := UInt64.le_iff_toNat_le.mp h.fba_le_slab
  have hused_le : s.used_bytes.toNat ≤ s.cap_bytes.toNat := UInt64.le_iff_toNat_le.mp h.used_le_cap
  have hrem_cap : (s.cap_bytes - s.used_bytes).toNat = s.cap_bytes.toNat - s.used_bytes.toNat :=
    u64_sub_toNat hused_le
  have hrem_slab : (s.slab_bytes - s.fba_end).toNat = s.slab_bytes.toNat - s.fba_end.toNat :=
    u64_sub_toNat hfba_le
  unfold vtableAlloc
  by_cases hgt : len > s.cap_bytes - s.used_bytes
  · simp only [hgt, ↓reduceIte]; exact h
  · simp only [hgt, ↓reduceIte]
    have hlen_le_cap : len.toNat ≤ s.cap_bytes.toNat - s.used_bytes.toNat := by
      have := u64_le_of_not_gt hgt; omega
    have hspill_inv : Inv (if parent_ok then
        ({ s with spill_bytes := s.spill_bytes + len, used_bytes := s.used_bytes + len }, true)
        else (s, false)).1 := by
      cases parent_ok
      · simp only [Bool.false_eq_true, ↓reduceIte]; exact h
      · simp only [↓reduceIte]
        have hsp_add : (s.spill_bytes + len).toNat = s.spill_bytes.toNat + len.toNat :=
          u64_add_toNat (by have := h.used_eq; omega)
        have hus_add : (s.used_bytes + len).toNat = s.used_bytes.toNat + len.toNat :=
          u64_add_toNat (by omega)
        refine ⟨h.slab_pos, h.slab_le_cap, h.fba_le_slab,
          UInt64.le_iff_toNat_le.mpr (by dsimp only []; rw [hus_add]; omega), ?_⟩
        dsimp only []
        rw [hus_add, hsp_add, h.used_eq]; omega
    by_cases hslab : (pad ≤ s.slab_bytes - s.fba_end && len ≤ (s.slab_bytes - s.fba_end) - pad) = true
    · simp only [hslab, ↓reduceIte]
      have hboth := Bool.and_eq_true_iff.mp hslab
      have hpad_le : pad.toNat ≤ s.slab_bytes.toNat - s.fba_end.toNat := by
        have := UInt64.le_iff_toNat_le.mp (of_decide_eq_true hboth.1)
        omega
      have hlen_le_sub : len.toNat ≤ (s.slab_bytes.toNat - s.fba_end.toNat) - pad.toNat := by
        have h1 := UInt64.le_iff_toNat_le.mp (of_decide_eq_true hboth.2)
        have h2 : ((s.slab_bytes - s.fba_end) - pad).toNat =
            (s.slab_bytes.toNat - s.fba_end.toNat) - pad.toNat := by
          rw [u64_sub_toNat (by rw [hrem_slab]; exact hpad_le), hrem_slab]
        omega
      have htaken : (pad + len).toNat = pad.toNat + len.toNat := u64_add_toNat (by omega)
      by_cases hcap_ok : pad + len ≤ s.cap_bytes - s.used_bytes
      · -- Slab allocation succeeds
        simp only [hcap_ok, ↓reduceIte]
        have htk_le_cap : (pad + len).toNat ≤ s.cap_bytes.toNat - s.used_bytes.toNat := by
          have := UInt64.le_iff_toNat_le.mp hcap_ok; omega
        have hfba_add : (s.fba_end + (pad + len)).toNat = s.fba_end.toNat + (pad + len).toNat :=
          u64_add_toNat (by omega)
        have hus_add : (s.used_bytes + (pad + len)).toNat = s.used_bytes.toNat + (pad + len).toNat :=
          u64_add_toNat (by omega)
        refine ⟨h.slab_pos, h.slab_le_cap,
          UInt64.le_iff_toNat_le.mpr (by dsimp only []; rw [hfba_add]; omega),
          UInt64.le_iff_toNat_le.mpr (by dsimp only []; rw [hus_add]; omega), ?_⟩
        dsimp only []
        rw [hus_add, hfba_add, h.used_eq]; omega
      · -- Padding exceeded cap -> rollback `fba_end` and spill!
        simp only [hcap_ok, ↓reduceIte]
        exact hspill_inv
    · have hslabf : (pad ≤ s.slab_bytes - s.fba_end && len ≤ (s.slab_bytes - s.fba_end) - pad) = false :=
        Bool.eq_false_iff.mpr hslab
      simp only [hslabf, Bool.false_eq_true, ↓reduceIte]
      exact hspill_inv

/--
**`TieredArena.vtableResize` `UInt64`-exact invariant preservation**:
Covers tail grow, tail shrink, inner shrink (leaving `fba_end` unchanged),
and non-slab refusal; proves `used_bytes ≤ cap_bytes`, `used_bytes = fba_end + spill_bytes`,
and no unsigned underflow in `used_bytes - fba_end`.
-/
theorem vtableResize_inv {s : State} (h : Inv s) (buf_len new_len : UInt64)
    (in_slab is_last : Bool)
    (hlast_bound : in_slab = true → is_last = true → buf_len ≤ s.fba_end) :
    Inv (vtableResize s buf_len new_len in_slab is_last).1 := by
  have hcap_lt : s.cap_bytes.toNat < 2 ^ 64 := s.cap_bytes.toBitVec.isLt
  have hslab_le : s.slab_bytes.toNat ≤ s.cap_bytes.toNat := UInt64.le_iff_toNat_le.mp h.slab_le_cap
  have hfba_le : s.fba_end.toNat ≤ s.slab_bytes.toNat := UInt64.le_iff_toNat_le.mp h.fba_le_slab
  have hused_le : s.used_bytes.toNat ≤ s.cap_bytes.toNat := UInt64.le_iff_toNat_le.mp h.used_le_cap
  have hrem_cap : (s.cap_bytes - s.used_bytes).toNat = s.cap_bytes.toNat - s.used_bytes.toNat :=
    u64_sub_toNat hused_le
  have hrem_slab : (s.slab_bytes - s.fba_end).toNat = s.slab_bytes.toNat - s.fba_end.toNat :=
    u64_sub_toNat hfba_le
  obtain ⟨_, hspilled_eq⟩ := Inv.spilled_no_underflow h
  unfold vtableResize
  by_cases hcap_fail : (new_len > buf_len && (new_len - buf_len) > (s.cap_bytes - s.used_bytes)) = true
  · simp only [hcap_fail, ↓reduceIte]; exact h
  · have hcap_failf : (new_len > buf_len && (new_len - buf_len) > (s.cap_bytes - s.used_bytes)) = false :=
      Bool.eq_false_iff.mpr hcap_fail
    simp only [hcap_failf, Bool.false_eq_true, ↓reduceIte]
    cases in_slab
    · simp only [Bool.not_false, ↓reduceIte]; exact h
    · simp only [Bool.not_true, Bool.false_eq_true, ↓reduceIte]
      rw [hspilled_eq]
      have hnoop : Inv { s with fba_end := s.fba_end, used_bytes := s.spill_bytes + s.fba_end } := by
        have hadd : (s.spill_bytes + s.fba_end).toNat = s.spill_bytes.toNat + s.fba_end.toNat :=
          u64_add_toNat (by have := h.used_eq; omega)
        refine ⟨h.slab_pos, h.slab_le_cap, h.fba_le_slab,
          UInt64.le_iff_toNat_le.mpr (by dsimp only []; rw [hadd]; have := h.used_eq; omega), ?_⟩
        dsimp only []; rw [hadd]; omega
      cases is_last
      · -- Inner slab allocation: shrink leaves `fba_end` unchanged, grow fails!
        by_cases hle : new_len ≤ buf_len
        · simp only [Bool.false_eq_true, ↓reduceIte, hle]; exact hnoop
        · simp only [Bool.false_eq_true, ↓reduceIte, hle]; exact hnoop
      · -- Last slab allocation (`buf_len ≤ s.fba_end`)
        simp only [↓reduceIte]
        have hbuf_le : buf_len.toNat ≤ s.fba_end.toNat :=
          UInt64.le_iff_toNat_le.mp (hlast_bound rfl rfl)
        by_cases hshrink : new_len ≤ buf_len
        · -- Tail shrink: `fba_end' = fba_end - (buf_len - new_len)`
          simp only [hshrink, ↓reduceIte]
          have hnl_le : new_len.toNat ≤ buf_len.toNat := UInt64.le_iff_toNat_le.mp hshrink
          have hdelta : (buf_len - new_len).toNat = buf_len.toNat - new_len.toNat :=
            u64_sub_toNat hnl_le
          have hfba' : (s.fba_end - (buf_len - new_len)).toNat =
              s.fba_end.toNat - (buf_len.toNat - new_len.toNat) := by
            rw [u64_sub_toNat (by omega), hdelta]
          have hus' : (s.spill_bytes + (s.fba_end - (buf_len - new_len))).toNat =
              s.spill_bytes.toNat + (s.fba_end - (buf_len - new_len)).toNat :=
            u64_add_toNat (by have := h.used_eq; omega)
          refine ⟨h.slab_pos, h.slab_le_cap,
            UInt64.le_iff_toNat_le.mpr (by dsimp only []; rw [hfba']; omega),
            UInt64.le_iff_toNat_le.mpr (by dsimp only []; rw [hus', hfba']; have := h.used_eq; omega), ?_⟩
          dsimp only []; rw [hus']; omega
        · -- Tail grow
          simp only [hshrink, ↓reduceIte]
          have hgt_nat : buf_len.toNat < new_len.toNat := u64_lt_of_not_le hshrink
          have hgt : buf_len < new_len := UInt64.lt_iff_toNat_lt.mpr hgt_nat
          have hdelta : (new_len - buf_len).toNat = new_len.toNat - buf_len.toNat :=
            u64_sub_toNat (Nat.le_of_lt hgt_nat)
          have hdelta_le_cap : (new_len - buf_len).toNat ≤ s.cap_bytes.toNat - s.used_bytes.toNat := by
            have h1 : decide (new_len > buf_len) = true := decide_eq_true hgt
            by_cases h2 : (new_len - buf_len) > (s.cap_bytes - s.used_bytes)
            · exfalso; apply hcap_fail; simp [h1, h2]
            · have := u64_le_of_not_gt h2; omega
          by_cases hfits : (new_len - buf_len) ≤ (s.slab_bytes - s.fba_end)
          · simp only [hfits, ↓reduceIte]
            have hfits_nat : (new_len - buf_len).toNat ≤ s.slab_bytes.toNat - s.fba_end.toNat := by
              have := UInt64.le_iff_toNat_le.mp hfits; omega
            have hfba' : (s.fba_end + (new_len - buf_len)).toNat =
                s.fba_end.toNat + (new_len - buf_len).toNat :=
              u64_add_toNat (by omega)
            have hus' : (s.spill_bytes + (s.fba_end + (new_len - buf_len))).toNat =
                s.spill_bytes.toNat + (s.fba_end + (new_len - buf_len)).toNat :=
              u64_add_toNat (by have := h.used_eq; omega)
            refine ⟨h.slab_pos, h.slab_le_cap,
              UInt64.le_iff_toNat_le.mpr (by dsimp only []; rw [hfba']; omega),
              UInt64.le_iff_toNat_le.mpr (by dsimp only []; rw [hus', hfba']; have := h.used_eq; omega), ?_⟩
            dsimp only []; rw [hus']; omega
          · simp only [hfits, ↓reduceIte]
            exact hnoop

-- ============================================================================
-- (e) Non-Vacuity Bug Witness: Historical `TieredArena` Inner-Shrink Bug
-- ============================================================================

/--
Historical buggy `vtableResize` that subtracted `(buf_len - new_len)` from
`used_bytes` on EVERY successful shrink, even when `is_last = false` and
`fba_end` did not move!
-/
def vtableResizeBuggy (s : State) (buf_len new_len : UInt64)
    (in_slab is_last : Bool) : State × Bool :=
  if new_len > buf_len && (new_len - buf_len) > (s.cap_bytes - s.used_bytes) then
    (s, false)
  else if !in_slab then
    (s, false)
  else if is_last then
    vtableResize s buf_len new_len true true
  else if new_len ≤ buf_len then
    ({ s with used_bytes := s.used_bytes - (buf_len - new_len) }, true)
  else
    (s, false)

/--
**Non-Vacuity Bug Witness (`scratch.zig:509-519` regression)**:
With `slab_bytes = 64, cap_bytes = 64`:
1. `alloc(48)` -> `fba_end = 48, used = 48`
2. `alloc(16)` -> `fba_end = 64, used = 64`
3. `vtableResizeBuggy(48 → 0, in_slab := true, is_last := false)`:
   breaks `used_bytes = fba_end + spill_bytes` (`16 ≠ 64 + 0`)!
4. `alloc(32)` -> passes the cap check and spills 32 bytes, driving actual
   memory `fba_end + spill_bytes = 96 > 64 = cap_bytes`!
Meanwhile, the fixed `vtableResize` preserves `used_bytes = 64` and refuses
the 32-byte allocation!
-/
theorem bug_witness_inner_shrink_exceeds_cap :
    let s0 := init 64 64
    let (s1, ok1) := vtableAlloc s0 48 0 true
    let (s2, ok2) := vtableAlloc s1 16 0 true
    let (s3_bug, ok3_bug) := vtableResizeBuggy s2 48 0 true false
    let (s4_bug, ok4_bug) := vtableAlloc s3_bug 32 0 true
    let (s3_fix, ok3_fix) := vtableResize s2 48 0 true false
    let (_, ok4_fix) := vtableAlloc s3_fix 32 0 true
    ok1 = true ∧ ok2 = true ∧
    ok3_bug = true ∧
    s3_bug.used_bytes.toNat ≠ s3_bug.fba_end.toNat + s3_bug.spill_bytes.toNat ∧
    ok4_bug = true ∧
    s4_bug.fba_end.toNat + s4_bug.spill_bytes.toNat = 96 ∧
    s4_bug.fba_end.toNat + s4_bug.spill_bytes.toNat > s4_bug.cap_bytes.toNat ∧
    ok3_fix = true ∧ s3_fix.used_bytes = 64 ∧ ok4_fix = false := by
  decide

end TieredArena

end Varuna.BuffersAndBitfield
