-- @provenance: commit=c932d447 files=[src/net/utp.zig] symbols=[seqLessThan, max_reorder_buf, buildSelectiveAck, processAck, deliverReordered]

import Std.Tactic.BVDecide

/-!
Formal verification of uTP 16-bit circular sequence arithmetic, reorder-buffer
slot collision-freedom, `deliverReordered` delivery order, and BEP 29 SACK
bitmask encode/decode roundtrip from `src/net/utp.zig`.

All proofs are std-only Lean 4 (no Mathlib, zero `sorry`, standard axioms only).
-/

namespace Varuna.UtpSeq

/-- Maximum out-of-order packets buffered (`src/net/utp.zig:171`). -/
def maxReorderBuf : Nat := 256

/-- Maximum unacknowledged outbound packets (`src/net/utp.zig:176`). -/
def maxOutBuf : Nat := 512

/-- SACK bitmask length in bytes (`src/net/utp.zig:142`): 32 bytes = 256 bits. -/
def ackSackBytes : Nat := 32

/-- Circular 16-bit sequence comparison, matching `seqLessThan` in `src/net/utp.zig:147-152`:
    `@as(i16, @bitCast(a -% b)) < 0`. -/
def seqLessThan (a b : BitVec 16) : Bool :=
  decide ((a - b).toInt < 0)

/-- Signed circular difference `a - b`, matching `seqDiff` in `src/net/utp.zig:155-157`. -/
def seqDiff (a b : BitVec 16) : Int :=
  (a - b).toInt

/-- Bridge from `decide ((a - b).toInt < 0)` to `BitVec.slt` for `bv_decide`. -/
theorem seqLessThan_eq_slt (a b : BitVec 16) :
    seqLessThan a b = BitVec.slt (a - b) 0#16 := by
  simp [seqLessThan, BitVec.slt]

private theorem seqDiff_lt_zero_iff_slt (a b : BitVec 16) :
    seqDiff a b < 0 ↔ BitVec.slt (a - b) 0#16 = true := by
  simp [seqDiff, BitVec.slt]

private theorem seqDiff_nonneg_iff_sle (a b : BitVec 16) :
    0 ≤ seqDiff a b ↔ BitVec.sle 0#16 (a - b) = true := by
  simp [seqDiff, BitVec.sle]

/-! ## Part (a): Strict Total Order on Bounded Windows (`< 32768`) -/

/-- Exact order isomorphism on any half-circle window `[start, start + 32768)`
    modulo `2^16`, including across `0xFFFF → 0x0000` wraparound. -/
theorem seqLessThan_window_iff (start i j : BitVec 16)
    (hi : i < 32768#16) (hj : j < 32768#16) :
    seqLessThan (start + i) (start + j) = true ↔ i < j := by
  rw [seqLessThan_eq_slt]
  constructor
  · intro h; bv_decide
  · intro h; bv_decide

/-- Global irreflexivity of `seqLessThan`. -/
theorem seqLessThan_irrefl (a : BitVec 16) :
    seqLessThan a a = false := by
  rw [seqLessThan_eq_slt]
  bv_decide

/-- Asymmetry on any window of diameter `< 2^15`. -/
theorem seqLessThan_window_asymm (start i j : BitVec 16)
    (hi : i < 32768#16) (hj : j < 32768#16)
    (hlt : seqLessThan (start + i) (start + j) = true) :
    seqLessThan (start + j) (start + i) = false := by
  rw [seqLessThan_eq_slt] at hlt ⊢
  bv_decide

/-- Transitivity on any window of diameter `< 2^15`. -/
theorem seqLessThan_window_trans (start i j k : BitVec 16)
    (hi : i < 32768#16) (hj : j < 32768#16) (hk : k < 32768#16)
    (hij : seqLessThan (start + i) (start + j) = true)
    (hjk : seqLessThan (start + j) (start + k) = true) :
    seqLessThan (start + i) (start + k) = true := by
  rw [seqLessThan_eq_slt] at hij hjk ⊢
  bv_decide

/-- Totality (trichotomy) on any window of diameter `< 2^15`. -/
theorem seqLessThan_window_total (start i j : BitVec 16)
    (hi : i < 32768#16) (hj : j < 32768#16)
    (hne : start + i ≠ start + j) :
    seqLessThan (start + i) (start + j) = true ∨
    seqLessThan (start + j) (start + i) = true := by
  rw [seqLessThan_eq_slt, seqLessThan_eq_slt]
  bv_decide

/-- Specialization to the outbound retransmit window (`out_buf ≤ 512`, `utp.zig:176`). -/
theorem seqLessThan_outbuf_window_iff (start i j : BitVec 16)
    (hi : i < 512#16) (hj : j < 512#16) :
    seqLessThan (start + i) (start + j) = true ↔ i < j := by
  rw [seqLessThan_eq_slt]
  bv_decide

/-- Specialization to the inbound reorder window (`reorder_buf ≤ 256`, `utp.zig:171`). -/
theorem seqLessThan_reorder_window_iff (start i j : BitVec 16)
    (hi : i < 256#16) (hj : j < 256#16) :
    seqLessThan (start + i) (start + j) = true ↔ i < j := by
  rw [seqLessThan_eq_slt]
  bv_decide

/-- Concrete wraparound sanity check across `0xFFFF → 0x0000`. -/
theorem seqLessThan_wraparound_witness :
    seqLessThan 0xFFFE#16 0x0001#16 = true ∧
    seqLessThan 0x0001#16 0xFFFE#16 = false ∧
    seqLessThan 0xFFFF#16 0x0000#16 = true := by
  decide

/-! ## Part (b): Non-Vacuity Bug Witnesses (Global Asymmetry & Transitivity Failure) -/

/-- At antipodal distance `0x8000`, `a - (a + 0x8000) = 0x8000 = -32768 < 0` in BOTH
    directions, so `seqLessThan` fails asymmetry globally. -/
theorem seqLessThan_antipodal_both_true (a : BitVec 16) :
    seqLessThan a (a + 0x8000#16) = true ∧
    seqLessThan (a + 0x8000#16) a = true := by
  rw [seqLessThan_eq_slt, seqLessThan_eq_slt]
  bv_decide

/-- Explicit witness that `seqLessThan` is NOT globally asymmetric. -/
theorem seqLessThan_not_globally_asymm :
    ∃ a b : BitVec 16, seqLessThan a b = true ∧ seqLessThan b a = true :=
  ⟨0#16, 0x8000#16, seqLessThan_antipodal_both_true 0#16⟩

/-- Explicit 3-cycle witness that `seqLessThan` is NOT globally transitive. -/
theorem seqLessThan_not_globally_trans :
    ∃ a b c : BitVec 16,
      seqLessThan a b = true ∧ seqLessThan b c = true ∧ seqLessThan c a = true :=
  ⟨0#16, 25000#16, 50000#16, by decide⟩

/-! ## Part (c): Reorder Buffer Collision-Freedom (`seq % 256`) & `deliverReordered` -/

/-- Distinct offsets in `[1, 256)` from `ack_nr` map to distinct `seq % 256` slots
    (`src/net/utp.zig:1119-1126`), even across `0xFFFF → 0x0000` wraparound. -/
theorem reorder_slot_collision_free (ackNr d1 d2 : BitVec 16)
    (h1lo : 1#16 ≤ d1) (h1hi : d1 < 256#16)
    (h2lo : 1#16 ≤ d2) (h2hi : d2 < 256#16)
    (hne : d1 ≠ d2) :
    (ackNr + d1) % 256#16 ≠ (ackNr + d2) % 256#16 := by
  bv_decide

/-- Exact `bufferReorder` window (`offset = seqDiff(seq, ack_nr + 1) ∈ [0, 256)`):
    all 255 buffered future packets AND the missing gap packet (`offset = 0`) have
    pairwise distinct `seq % 256` slots. -/
theorem reorder_window_slots_distinct (ackNr o1 o2 : BitVec 16)
    (h1 : o1 < 256#16) (h2 : o2 < 256#16) (hne : o1 ≠ o2) :
    ((ackNr + 1#16) + o1) % 256#16 ≠ ((ackNr + 1#16) + o2) % 256#16 := by
  bv_decide

/-- Reorder buffer slot index `seq % 256` represented as `BitVec 8`. -/
def reorderSlot (seq : BitVec 16) : BitVec 8 :=
  (seq % 256#16).truncate 8

private theorem reorderSlot_ne_of_mod_ne (a b : BitVec 16)
    (h : a % 256#16 ≠ b % 256#16) : reorderSlot a ≠ reorderSlot b := by
  simp only [reorderSlot]
  bv_decide

/-- Abstract reorder buffer mapping slot `seq % 256` to `Option seq_nr`. -/
abbrev ReorderBuf := BitVec 8 → Option (BitVec 16)

/-- Model of `deliverReordered` (`src/net/utp.zig:1168-1186`) bounded by `steps ≤ 256`.
    Returns `(newAckNr, newBuf, deliveredSeqs)`. -/
def deliverReorderedSteps : Nat → BitVec 16 → ReorderBuf → BitVec 16 × ReorderBuf × List (BitVec 16)
  | 0, ackNr, buf => (ackNr, buf, [])
  | fuel + 1, ackNr, buf =>
    let nextSeq := ackNr + 1#16
    let idx := reorderSlot nextSeq
    match buf idx with
    | some s =>
      if s == nextSeq then
        let buf' : ReorderBuf := fun i => if i == idx then none else buf i
        let (finalAck, finalBuf, rest) := deliverReorderedSteps fuel nextSeq buf'
        (finalAck, finalBuf, nextSeq :: rest)
      else
        (ackNr, buf, [])
    | none => (ackNr, buf, [])

/-- Helper: contiguous sequence list `[start + 1, ..., start + k]` modulo `2^16`. -/
def seqRange (start : BitVec 16) : Nat → List (BitVec 16)
  | 0 => []
  | k + 1 => (start + 1#16) :: seqRange (start + 1#16) k

private theorem add_ofNat_succ (x : BitVec 16) (k : Nat) :
    x + 1#16 + BitVec.ofNat 16 k = x + BitVec.ofNat 16 (k + 1) := by
  have h1 : (1#16 : BitVec 16) + BitVec.ofNat 16 k = BitVec.ofNat 16 (k + 1) := by
    apply BitVec.eq_of_toNat_eq
    simp only [BitVec.toNat_add, BitVec.toNat_ofNat]
    omega
  rw [BitVec.add_assoc, h1]

/-- Inductive delivery correctness of `deliverReordered`: if contiguous packets
    `ackNr + 1, ..., ackNr + k` (`k ≤ 255`) are stored at their `seq % 256` slots
    (and `ackNr + k + 1` is absent), then `deliverReorderedSteps` delivers all `k`
    packets in exact order across wraparound and advances `ackNr` to `ackNr + k`. -/
theorem deliverReordered_contiguous (k : Nat) (hk : k ≤ 255)
    (ackNr : BitVec 16) (buf : ReorderBuf)
    (hpresent : ∀ (j : Nat), j < k →
      buf (reorderSlot (ackNr + 1#16 + BitVec.ofNat 16 j)) =
        some (ackNr + 1#16 + BitVec.ofNat 16 j))
    (hgap : buf (reorderSlot (ackNr + 1#16 + BitVec.ofNat 16 k)) ≠
      some (ackNr + 1#16 + BitVec.ofNat 16 k)) :
    let res := deliverReorderedSteps maxReorderBuf ackNr buf
    res.1 = ackNr + BitVec.ofNat 16 k ∧
    res.2.2 = seqRange ackNr k := by
  have hgen : ∀ (fuel k : Nat), k < fuel → k ≤ 255 →
      ∀ (ackNr : BitVec 16) (buf : ReorderBuf),
        (∀ j, j < k →
          buf (reorderSlot (ackNr + 1#16 + BitVec.ofNat 16 j)) =
            some (ackNr + 1#16 + BitVec.ofNat 16 j)) →
        buf (reorderSlot (ackNr + 1#16 + BitVec.ofNat 16 k)) ≠
          some (ackNr + 1#16 + BitVec.ofNat 16 k) →
        (deliverReorderedSteps fuel ackNr buf).1 = ackNr + BitVec.ofNat 16 k ∧
        (deliverReorderedSteps fuel ackNr buf).2.2 = seqRange ackNr k := by
    intro fuel
    induction fuel with
    | zero => intro k hlt; omega
    | succ fuel ih =>
      intro k hlt hk' ackNr buf hp hg
      cases k with
      | zero =>
        simp only [deliverReorderedSteps, BitVec.add_zero, seqRange] at hg ⊢
        cases hslot : buf (reorderSlot (ackNr + 1#16)) with
        | none => exact ⟨rfl, rfl⟩
        | some s =>
          have hne : s ≠ ackNr + 1#16 := by
            intro heq
            exact hg (by simpa [heq] using hslot)
          have hbeq : (s == ackNr + 1#16) = false := beq_false_of_ne hne
          simp [hbeq]
      | succ k' =>
        have h0 := hp 0 (Nat.zero_lt_succ k')
        simp only [BitVec.add_zero] at h0
        simp only [deliverReorderedSteps, h0, beq_self_eq_true, ↓reduceIte, seqRange]
        let buf' : ReorderBuf :=
          fun i => if i == reorderSlot (ackNr + 1#16) then none else buf i
        have hslotNe : ∀ j, j < k' + 1 →
            reorderSlot (ackNr + 1#16 + 1#16 + BitVec.ofNat 16 j) ≠
              reorderSlot (ackNr + 1#16) := by
          intro j hj
          have hlt256 : BitVec.ofNat 16 (j + 1) < 256#16 := by
            show (BitVec.ofNat 16 (j + 1)).toNat < (256#16 : BitVec 16).toNat
            simp only [BitVec.toNat_ofNat]
            omega
          have hne0 : BitVec.ofNat 16 (j + 1) ≠ 0#16 := by
            intro heq
            have h := congrArg BitVec.toNat heq
            simp only [BitVec.toNat_ofNat] at h
            omega
          have hmodNe := reorder_window_slots_distinct ackNr (BitVec.ofNat 16 (j + 1)) 0#16
            hlt256 (by decide) hne0
          have hrew : (ackNr + 1#16) + BitVec.ofNat 16 (j + 1) =
              ackNr + 1#16 + 1#16 + BitVec.ofNat 16 j := by
            exact (add_ofNat_succ (ackNr + 1#16) j).symm
          rw [hrew, BitVec.add_zero] at hmodNe
          exact reorderSlot_ne_of_mod_ne _ _ hmodNe
        have hp' : ∀ j, j < k' →
            buf' (reorderSlot (ackNr + 1#16 + 1#16 + BitVec.ofNat 16 j)) =
              some (ackNr + 1#16 + 1#16 + BitVec.ofNat 16 j) := by
          intro j hj
          have hne := hslotNe j (by omega)
          have hbeq : (reorderSlot (ackNr + 1#16 + 1#16 + BitVec.ofNat 16 j) ==
              reorderSlot (ackNr + 1#16)) = false := beq_false_of_ne hne
          simp only [buf', hbeq, Bool.false_eq_true, ↓reduceIte]
          have hrew := add_ofNat_succ (ackNr + 1#16) j
          rw [hrew]
          exact hp (j + 1) (by omega)
        have hg' : buf' (reorderSlot (ackNr + 1#16 + 1#16 + BitVec.ofNat 16 k')) ≠
            some (ackNr + 1#16 + 1#16 + BitVec.ofNat 16 k') := by
          have hne := hslotNe k' (Nat.lt_succ_self k')
          have hbeq : (reorderSlot (ackNr + 1#16 + 1#16 + BitVec.ofNat 16 k') ==
              reorderSlot (ackNr + 1#16)) = false := beq_false_of_ne hne
          simp only [buf', hbeq, Bool.false_eq_true, ↓reduceIte]
          have hrew := add_ofNat_succ (ackNr + 1#16) k'
          rw [hrew]
          exact hg
        have ⟨hrec1, hrec2⟩ := ih k' (by omega) (by omega) (ackNr + 1#16) buf' hp' hg'
        refine ⟨?_, ?_⟩
        · rw [hrec1, add_ofNat_succ]
        · rw [hrec2]
  exact hgen maxReorderBuf k (by unfold maxReorderBuf; omega) hk ackNr buf hpresent hgap

/-! ## Part (d): SACK Bitmask Encode/Decode Roundtrip (`utp.zig:123-137, 885-890, 1007-1023`) -/

/-- Compute SACK bit index `seq - (ack_nr + 2)` (`utp.zig:888, 1015`). -/
def sackBitIndex (ackNr seq : BitVec 16) : BitVec 16 :=
  seq - (ackNr + 2#16)

/-- Decode sequence number `ack_nr + 2 + k` from bit index `k`. -/
def sackDecodeSeq (ackNr k : BitVec 16) : BitVec 16 :=
  ackNr + 2#16 + k

/-- Encode→Decode roundtrip on `[ack_nr + 2, ack_nr + 258)` modulo `2^16`:
    every bit index `k < 256` decodes to a sequence number `seq` that is strictly
    after `ack_nr` (so `processAck` enters the SACK branch), has non-negative
    `seqDiff(seq, ack_nr + 2)`, and re-encodes back to `k`. -/
theorem sack_encode_decode_seq (ackNr k : BitVec 16) (hk : k < 256#16) :
    let seq := sackDecodeSeq ackNr k
    seqLessThan ackNr seq = true ∧
    0 ≤ seqDiff seq (ackNr + 2#16) ∧
    sackBitIndex ackNr seq = k := by
  dsimp only [sackDecodeSeq, sackBitIndex]
  rw [seqLessThan_eq_slt, seqDiff_nonneg_iff_sle]
  bv_decide

/-- Decode→Encode roundtrip: any sequence number in `[ack_nr + 2, ack_nr + 258)`
    (non-negative signed difference `< 256`) reconstructs identically from its
    SACK bit index, even across `0xFFFF → 0x0000` wraparound. -/
theorem sack_decode_encode_seq (ackNr seq : BitVec 16)
    (hlo : 0 ≤ seqDiff seq (ackNr + 2#16))
    (hhi : seq - (ackNr + 2#16) < 256#16) :
    sackDecodeSeq ackNr (sackBitIndex ackNr seq) = seq := by
  dsimp only [sackDecodeSeq, sackBitIndex]
  rw [seqDiff_nonneg_iff_sle] at hlo
  bv_decide

/-- Byte/bit decomposition `(k / 8, k % 8)` in `SelectiveAck.setBit`/`isAcked`
    (`src/net/utp.zig:124-136`) is a bijection on `k < 256` with `byte_idx < 32`. -/
theorem sack_byte_bit_bijection (k1 k2 : BitVec 16)
    (h1 : k1 < 256#16) (h2 : k2 < 256#16) :
    (k1 / 8#16 = k2 / 8#16 ∧ k1 % 8#16 = k2 % 8#16) ↔ k1 = k2 := by
  bv_decide

theorem sack_byte_idx_in_bounds (k : BitVec 16) (hk : k < 256#16) :
    k / 8#16 < 32#16 := by
  bv_decide

/-- 32-byte SACK bitmask matching `SelectiveAck.bitmask[0..32]` (`utp.zig:95, 142`). -/
abbrev SackMask := BitVec 16 → BitVec 8

def SackMask.empty : SackMask := fun _ => 0#8

/-- Exact model of `SelectiveAck.setBit` (`src/net/utp.zig:132-137`). -/
def SackMask.setBit (m : SackMask) (bitIndex : BitVec 16) : SackMask :=
  let byteIdx := bitIndex / 8#16
  let bitIdx : BitVec 8 := (bitIndex % 8#16).truncate 8
  if byteIdx < 32#16 then
    fun i => if i == byteIdx then m i ||| (1#8 <<< bitIdx) else m i
  else m

/-- Exact model of `SelectiveAck.isAcked` (`src/net/utp.zig:123-129`). -/
def SackMask.isAcked (m : SackMask) (bitIndex : BitVec 16) : Bool :=
  let byteIdx := bitIndex / 8#16
  let bitIdx : BitVec 8 := (bitIndex % 8#16).truncate 8
  if byteIdx < 32#16 then
    (m byteIdx &&& (1#8 <<< bitIdx)) != 0#8
  else false

private theorem byte_bit_set_self (b : BitVec 8) (k : BitVec 16) (hk : k < 256#16) :
    ((b ||| (1#8 <<< (k % 8#16).truncate 8)) &&& (1#8 <<< (k % 8#16).truncate 8)) ≠ 0#8 := by
  bv_decide

private theorem byte_bit_set_other (b : BitVec 8) (k1 k2 : BitVec 16)
    (h1 : k1 < 256#16) (h2 : k2 < 256#16) (hne : k1 % 8#16 ≠ k2 % 8#16) :
    ((b ||| (1#8 <<< (k1 % 8#16).truncate 8)) &&& (1#8 <<< (k2 % 8#16).truncate 8)) =
      (b &&& (1#8 <<< (k2 % 8#16).truncate 8)) := by
  bv_decide

/-- Reading the bit just set by `SackMask.setBit` always returns `true`. -/
theorem sack_setBit_isAcked_self (m : SackMask) (k : BitVec 16) (hk : k < 256#16) :
    (m.setBit k).isAcked k = true := by
  have hlt := sack_byte_idx_in_bounds k hk
  simp only [SackMask.setBit, SackMask.isAcked, hlt, ↓reduceIte, beq_self_eq_true, bne_iff_ne]
  exact byte_bit_set_self (m (k / 8#16)) k hk

/-- Setting bit `k1` does not disturb any distinct bit `k2` (`k1, k2 < 256`). -/
theorem sack_setBit_isAcked_ne (m : SackMask) (k1 k2 : BitVec 16)
    (h1 : k1 < 256#16) (h2 : k2 < 256#16) (hne : k1 ≠ k2) :
    (m.setBit k1).isAcked k2 = m.isAcked k2 := by
  have hlt1 := sack_byte_idx_in_bounds k1 h1
  have hlt2 := sack_byte_idx_in_bounds k2 h2
  simp only [SackMask.setBit, SackMask.isAcked, hlt1, hlt2, ↓reduceIte]
  by_cases hbyte : k2 / 8#16 = k1 / 8#16
  · have hbitNe : k1 % 8#16 ≠ k2 % 8#16 := by
      intro hbit
      exact hne ((sack_byte_bit_bijection k1 k2 h1 h2).mp ⟨hbyte.symm, hbit⟩)
    simp only [hbyte, beq_self_eq_true, ↓reduceIte]
    rw [byte_bit_set_other (m (k1 / 8#16)) k1 k2 h1 h2 hbitNe]
  · have hbeq : (k2 / 8#16 == k1 / 8#16) = false := beq_false_of_ne hbyte
    simp [hbeq]

/-- Exact model of `buildSelectiveAck` over a list of buffered sequence numbers
    (`src/net/utp.zig:1007-1023`). -/
def buildSelectiveAck (ackNr : BitVec 16) (buffered : List (BitVec 16)) : SackMask :=
  buffered.foldl (fun m seq =>
    if decide (0 ≤ seqDiff seq (ackNr + 2#16)) && decide (sackBitIndex ackNr seq < 256#16) then
      m.setBit (sackBitIndex ackNr seq)
    else m) SackMask.empty

/-- Exact model of the SACK branch in `processAck` (`src/net/utp.zig:885-890`). -/
def processAckSack (ackNr : BitVec 16) (mask : SackMask) (seq : BitVec 16) : Bool :=
  if !seqLessThan ackNr seq then true
  else decide (0 ≤ seqDiff seq (ackNr + 2#16)) && mask.isAcked (sackBitIndex ackNr seq)

private theorem buildSelectiveAck_foldl_isAcked (ackNr : BitVec 16) (m : SackMask)
    (buffered : List (BitVec 16)) (k : BitVec 16) (hk : k < 256#16) :
    (buffered.foldl (fun acc seq =>
      if decide (0 ≤ seqDiff seq (ackNr + 2#16)) && decide (sackBitIndex ackNr seq < 256#16) then
        acc.setBit (sackBitIndex ackNr seq)
      else acc) m).isAcked k = true ↔
    (m.isAcked k = true ∨ sackDecodeSeq ackNr k ∈ buffered) := by
  induction buffered generalizing m with
  | nil => simp
  | cons s rest ih =>
    simp only [List.foldl_cons, List.mem_cons]
    rw [ih]
    by_cases hcond : decide (0 ≤ seqDiff s (ackNr + 2#16)) && decide (sackBitIndex ackNr s < 256#16)
    · simp only [hcond, ↓reduceIte]
      simp only [Bool.and_eq_true, decide_eq_true_eq] at hcond
      rcases hcond with ⟨hlo, hhi⟩
      by_cases heq : sackBitIndex ackNr s = k
      · rw [heq, sack_setBit_isAcked_self m k hk]
        have hseq : sackDecodeSeq ackNr k = s := by
          rw [← heq]
          exact sack_decode_encode_seq ackNr s hlo hhi
        simp [hseq]
      · rw [sack_setBit_isAcked_ne m (sackBitIndex ackNr s) k hhi hk heq]
        have hseqNe : sackDecodeSeq ackNr k ≠ s := by
          intro hseq
          have hidx := (sack_encode_decode_seq ackNr k hk).2.2
          rw [hseq] at hidx
          exact heq hidx
        simp [hseqNe]
    · simp only [hcond, Bool.false_eq_true, ↓reduceIte]
      have hseqNe : sackDecodeSeq ackNr k ≠ s := by
        intro hseq
        have ⟨_, hlo, hidx⟩ := sack_encode_decode_seq ackNr k hk
        rw [hseq] at hlo hidx
        have hhi : sackBitIndex ackNr s < 256#16 := hidx ▸ hk
        have htrue : (decide (0 ≤ seqDiff s (ackNr + 2#16)) &&
            decide (sackBitIndex ackNr s < 256#16)) = true := by
          simp [hlo, hhi]
        exact hcond htrue
      simp [hseqNe]

/-- End-to-end SACK Roundtrip Theorem: for ANY `ack_nr`, ANY buffered sequence list,
    and ANY future packet `seq = ack_nr + 2 + k` with `0 ≤ k < 256` (including across
    `0xFFFF → 0x0000` wraparound), `processAck` marks `seq` selectively acknowledged
    iff `seq` was present in `buildSelectiveAck`'s buffered packets. -/
theorem buildSelectiveAck_processAck_roundtrip (ackNr : BitVec 16)
    (buffered : List (BitVec 16)) (k : BitVec 16) (hk : k < 256#16) :
    let seq := sackDecodeSeq ackNr k
    processAckSack ackNr (buildSelectiveAck ackNr buffered) seq = true ↔
    seq ∈ buffered := by
  dsimp only
  have ⟨hlt, hlo, hidx⟩ := sack_encode_decode_seq ackNr k hk
  simp only [processAckSack, hlt, Bool.not_true, Bool.false_eq_true, ↓reduceIte,
    hlo, decide_true, Bool.true_and, hidx, buildSelectiveAck]
  rw [buildSelectiveAck_foldl_isAcked ackNr SackMask.empty buffered k hk]
  have hempty : SackMask.empty.isAcked k = false := by
    have hlt32 := sack_byte_idx_in_bounds k hk
    simp [SackMask.isAcked, SackMask.empty, hlt32]
  simp [hempty]

end Varuna.UtpSeq
