-- @provenance: commit=c932d447 files=[src/storage/huge_page_cache.zig] symbols=[HugePageCache, alloc, free, allocFromFreeRange, collapseTail]

/-!
# Formal Verification of `HugePageCache` (`src/storage/huge_page_cache.zig`)

Unbounded, kernel-checked proofs over arbitrary `capacity`, `size`, and
allocation/free sequences, replacing `formal/z3/proof1_huge_page_cache.py`:

1. **Real list/range structural & partition invariants**:
   `free_ranges : List Range` and `live : List Range` are non-empty intervals
   within `[0, used)`, with `free_ranges` strictly sorted and maximally coalesced
   (no adjacent free ranges and no free range touching `used`), `live` pairwise
   disjoint, `free_ranges ⊔ live` partitioning `[0, used)`, and exact byte sum
   `in_use + sumLen free_ranges = used ≤ capacity`.
2. **Actual loop correctness**:
   Models the exact `allocFromFreeRange` first-fit scan, `findInsertIndex`
   sorted-insertion scan, four-way coalescing, and `collapseTail` loop —
   proving `collapseTail` terminates in ≤ 1 pop from any valid state (and 0 pops
   on interior frees).
3. **Pigeonhole theorem (`free_ranges.length ≤ live.length`)**:
   Proved directly by structural induction without unproved premises: every free
   range's right endpoint `f.endPos < used` is the exact start offset of a
   distinct live range, yielding an injection `free_ranges ↪ live`.
4. **Infallible `free()` & tightest capacity bound**:
   Proves both Zig's `ensureUnusedCapacity(outstanding + 1)` sufficiency and the
   tightest total-capacity bound `(free_ranges.length + outstanding + 1) / 2`
   (plus a tightness witness showing `(n + o) / 2` is insufficient).
5. **Non-vacuity bug witnesses**:
   Concrete reachable traces showing that dropping `collapseTail` or dropping
   coalescing breaks `free_ranges.length ≤ live.length`.
-/

namespace Varuna.HugePageCache

/-- Half-open byte interval `[offset, offset + len)`. -/
structure Range where
  offset : Nat
  len : Nat
  deriving DecidableEq, Repr

@[simp] def Range.endPos (r : Range) : Nat := r.offset + r.len

@[simp] def Range.contains (r : Range) (x : Nat) : Prop :=
  r.offset ≤ x ∧ x < r.endPos

@[simp] def Range.disjoint (a b : Range) : Prop :=
  a.endPos ≤ b.offset ∨ b.endPos ≤ a.offset

theorem Range.disjoint_symm {a b : Range} (h : a.disjoint b) : b.disjoint a := by
  simp only [Range.disjoint] at *; omega

theorem Range.disjoint_not_both {a b : Range} {x : Nat}
    (hd : a.disjoint b) (ha : a.contains x) (hb : b.contains x) : False := by
  simp only [Range.disjoint, Range.contains, Range.endPos] at *; omega

/-- Total bytes across a list of ranges. -/
def sumLen : List Range → Nat
  | [] => 0
  | r :: rs => r.len + sumLen rs

@[simp] theorem sumLen_nil : sumLen [] = 0 := rfl
@[simp] theorem sumLen_cons (r : Range) (rs : List Range) :
    sumLen (r :: rs) = r.len + sumLen rs := rfl

theorem sumLen_append (a b : List Range) : sumLen (a ++ b) = sumLen a + sumLen b := by
  induction a with
  | nil => simp
  | cons r rs ih => simp [ih, Nat.add_assoc]

/-- Whether byte `x` is contained in some range of `rs`. -/
def ListContains (rs : List Range) (x : Nat) : Prop :=
  ∃ r ∈ rs, r.contains x

theorem listContains_nil (x : Nat) : ¬ ListContains [] x := by
  rintro ⟨r, hr, _⟩; cases hr

theorem listContains_cons {r : Range} {rs : List Range} {x : Nat} :
    ListContains (r :: rs) x ↔ r.contains x ∨ ListContains rs x := by
  constructor
  · rintro ⟨q, hq, hqx⟩
    cases hq with
    | head => exact Or.inl hqx
    | tail _ hmem => exact Or.inr ⟨q, hmem, hqx⟩
  · rintro (h | ⟨q, hmem, hqx⟩)
    · exact ⟨r, List.Mem.head _, h⟩
    · exact ⟨q, List.Mem.tail _ hmem, hqx⟩

theorem listContains_append {a b : List Range} {x : Nat} :
    ListContains (a ++ b) x ↔ ListContains a x ∨ ListContains b x := by
  constructor
  · rintro ⟨r, hr, hrx⟩
    rcases List.mem_append.mp hr with ha | hb
    · exact Or.inl ⟨r, ha, hrx⟩
    · exact Or.inr ⟨r, hb, hrx⟩
  · rintro (⟨r, ha, hrx⟩ | ⟨r, hb, hrx⟩)
    · exact ⟨r, List.mem_append_left _ ha, hrx⟩
    · exact ⟨r, List.mem_append_right _ hb, hrx⟩

private theorem list_split_getLast? {α : Type} :
    ∀ {xs : List α} {last : α}, xs.getLast? = some last → xs = xs.dropLast ++ [last]
  | [], _, h => by simp at h
  | [x], last, h => by
    simp only [List.getLast?_singleton, Option.some.injEq] at h
    subst h; rfl
  | x :: y :: rest, last, h => by
    have h' : (y :: rest).getLast? = some last := by simpa using h
    have ih := list_split_getLast? h'
    simp only [List.dropLast_cons_of_ne_nil (List.cons_ne_nil y rest), List.cons_append]
    exact congrArg (x :: ·) ih

/--
Maximally coalesced free-range list strictly below `used`:
every range is non-empty, consecutive ranges have a gap of at least 1 byte
(`r1.endPos < r2.offset`), and the last range ends strictly before `used`.
-/
def FreeWellFormed (used : Nat) : List Range → Prop
  | [] => True
  | [r] => r.len > 0 ∧ r.endPos < used
  | r1 :: r2 :: rest =>
      r1.len > 0 ∧ r1.endPos < r2.offset ∧ FreeWellFormed used (r2 :: rest)

/-- Pairwise disjointness of a list of live ranges. -/
def PairwiseDisjoint : List Range → Prop
  | [] => True
  | r :: rs => (∀ q ∈ rs, r.disjoint q) ∧ PairwiseDisjoint rs

/-- Every live range is non-empty and contained in `[0, used)`. -/
def LiveWellFormed (used : Nat) (ls : List Range) : Prop :=
  (∀ r ∈ ls, r.len > 0 ∧ r.endPos ≤ used) ∧ PairwiseDisjoint ls

-- ============================================================================
-- Structural lemmas for `FreeWellFormed`
-- ============================================================================

theorem FreeWellFormed.mono {u1 u2 : Nat} {fs : List Range}
    (h : FreeWellFormed u1 fs) (hle : u1 ≤ u2) : FreeWellFormed u2 fs := by
  induction fs with
  | nil => trivial
  | cons r rest ih =>
    cases rest with
    | nil =>
      rcases h with ⟨hl, he⟩
      exact ⟨hl, by omega⟩
    | cons r2 rs =>
      rcases h with ⟨hl, hsep, hrest⟩
      exact ⟨hl, hsep, ih hrest⟩

theorem FreeWellFormed.mem_bounds {used : Nat} {fs : List Range}
    (h : FreeWellFormed used fs) :
    ∀ r ∈ fs, r.len > 0 ∧ r.endPos < used := by
  induction fs with
  | nil => intro r hr; cases hr
  | cons r1 rest ih =>
    cases rest with
    | nil =>
      intro r hr
      simp only [List.mem_singleton] at hr
      subst hr
      exact h
    | cons r2 rs =>
      rcases h with ⟨hl1, hsep, hrest⟩
      have h2 := ih hrest r2 (List.Mem.head _)
      intro r hr
      cases hr with
      | head =>
        refine ⟨hl1, ?_⟩
        simp only [Range.endPos] at *; omega
      | tail _ hmem => exact ih hrest r hmem

theorem FreeWellFormed.head_lt_tail {used : Nat} {r1 : Range} {rest : List Range}
    (h : FreeWellFormed used (r1 :: rest)) :
    ∀ r ∈ rest, r1.endPos < r.offset := by
  induction rest generalizing r1 with
  | nil => intro r hr; cases hr
  | cons r2 rs ih =>
    rcases h with ⟨_, hsep, hrest⟩
    have hl2 : r2.len > 0 := (FreeWellFormed.mem_bounds hrest r2 (List.Mem.head _)).1
    intro r hr
    cases hr with
    | head => exact hsep
    | tail _ hmem =>
      have h2r := ih hrest r hmem
      simp only [Range.endPos] at *; omega

theorem FreeWellFormed.tail {used : Nat} {r : Range} {rest : List Range}
    (h : FreeWellFormed used (r :: rest)) : FreeWellFormed used rest := by
  cases rest with
  | nil => trivial
  | cons r2 rs => exact h.2.2

theorem FreeWellFormed.strictly_separated_getElem {used : Nat} {fs : List Range}
    (h : FreeWellFormed used fs) :
    ∀ (i j : Nat) (hi : i < fs.length) (hj : j < fs.length),
      i < j → (fs[i]'hi).endPos < (fs[j]'hj).offset := by
  induction fs with
  | nil => intro i j hi; simp at hi
  | cons r1 rest ih =>
    intro i j hi hj hij
    cases i with
    | zero =>
      cases j with
      | zero => omega
      | succ j' =>
        simp only [List.getElem_cons_zero, List.getElem_cons_succ]
        exact FreeWellFormed.head_lt_tail h _ (List.getElem_mem _)
    | succ i' =>
      cases j with
      | zero => omega
      | succ j' =>
        simp only [List.getElem_cons_succ]
        have hi' : i' < rest.length := by simp only [List.length_cons] at hi; omega
        have hj' : j' < rest.length := by simp only [List.length_cons] at hj; omega
        exact ih (FreeWellFormed.tail h) i' j' hi' hj' (by omega)

theorem FreeWellFormed.endPos_not_in_free {used : Nat} {fs : List Range}
    (h : FreeWellFormed used fs) {f : Range} (hf : f ∈ fs) :
    ¬ ListContains fs f.endPos := by
  induction fs with
  | nil => cases hf
  | cons r1 rest ih =>
    intro ⟨q, hq, hqx⟩
    cases hf with
    | head =>
      cases hq with
      | head => simp only [Range.contains] at hqx; omega
      | tail _ hqmem =>
        have hlt := FreeWellFormed.head_lt_tail h q hqmem
        simp only [Range.contains] at hqx; omega
    | tail _ hfmem =>
      cases hq with
      | head =>
        have hlt := FreeWellFormed.head_lt_tail h f hfmem
        have hfl := (FreeWellFormed.mem_bounds (FreeWellFormed.tail h) f hfmem).1
        simp only [Range.contains, Range.endPos] at *; omega
      | tail _ hqmem =>
        exact ih (FreeWellFormed.tail h) hfmem ⟨q, hqmem, hqx⟩

theorem FreeWellFormed.append_left {used : Nat} {a b : List Range}
    (h : FreeWellFormed used (a ++ b)) : FreeWellFormed used a := by
  induction a with
  | nil => trivial
  | cons r1 rest ih =>
    cases rest with
    | nil =>
      exact FreeWellFormed.mem_bounds h r1 (by simp)
    | cons r2 rs =>
      simp only [List.cons_append] at h
      exact ⟨h.1, h.2.1, ih h.2.2⟩

theorem FreeWellFormed.append_right {used : Nat} {a b : List Range}
    (h : FreeWellFormed used (a ++ b)) : FreeWellFormed used b := by
  induction a with
  | nil => exact h
  | cons r1 rest ih =>
    simp only [List.cons_append] at h
    exact ih (FreeWellFormed.tail h)

theorem FreeWellFormed.append_sep {used : Nat} {a b : List Range}
    (h : FreeWellFormed used (a ++ b)) :
    ∀ x ∈ a, ∀ y ∈ b, x.endPos < y.offset := by
  induction a with
  | nil => intro x hx; cases hx
  | cons r1 rest ih =>
    simp only [List.cons_append] at h
    intro x hx y hy
    cases hx with
    | head =>
      exact FreeWellFormed.head_lt_tail h y (List.mem_append_right _ hy)
    | tail _ hmem =>
      exact ih (FreeWellFormed.tail h) x hmem y hy

theorem FreeWellFormed.of_append {used : Nat} {a b : List Range}
    (ha : FreeWellFormed used a) (hb : FreeWellFormed used b)
    (hsep : ∀ x ∈ a, ∀ y ∈ b, x.endPos < y.offset) :
    FreeWellFormed used (a ++ b) := by
  induction a with
  | nil => exact hb
  | cons r1 rest ih =>
    cases rest with
    | nil =>
      cases b with
      | nil => simpa using ha
      | cons b1 bs =>
        exact ⟨ha.1, hsep r1 (List.Mem.head _) b1 (List.Mem.head _), hb⟩
    | cons r2 rs =>
      exact ⟨ha.1, ha.2.1, ih ha.2.2 (fun x hx y hy => hsep x (List.Mem.tail _ hx) y hy)⟩

theorem FreeWellFormed.shrink_used {u1 u2 : Nat} {fs : List Range}
    (h : FreeWellFormed u1 fs) (hbound : ∀ r ∈ fs, r.endPos < u2) :
    FreeWellFormed u2 fs := by
  induction fs with
  | nil => trivial
  | cons r1 rest ih =>
    cases rest with
    | nil => exact ⟨h.1, hbound r1 (List.Mem.head _)⟩
    | cons r2 rs =>
      exact ⟨h.1, h.2.1, ih h.2.2 (fun r hr => hbound r (List.Mem.tail _ hr))⟩

theorem FreeWellFormed.dropLast_lt {used : Nat} {fs : List Range} {last : Range}
    (h : FreeWellFormed used fs) (hlast : fs.getLast? = some last) :
    ∀ r ∈ fs.dropLast, r.endPos < last.offset := by
  have hsplit : fs = fs.dropLast ++ [last] := list_split_getLast? hlast
  rw [hsplit] at h
  intro r hr
  exact FreeWellFormed.append_sep h r hr last (List.Mem.head _)

-- ============================================================================
-- Structural lemmas for `PairwiseDisjoint` and `List.erase`
-- ============================================================================

theorem PairwiseDisjoint.disjoint_of_mem_ne {ls : List Range} (h : PairwiseDisjoint ls)
    {a b : Range} (ha : a ∈ ls) (hb : b ∈ ls) (hne : a ≠ b) : a.disjoint b := by
  induction ls with
  | nil => cases ha
  | cons x xs ih =>
    cases ha with
    | head =>
      cases hb with
      | head => exact absurd rfl hne
      | tail _ hbm => exact h.1 b hbm
    | tail _ ham =>
      cases hb with
      | head => exact Range.disjoint_symm (h.1 a ham)
      | tail _ hbm => exact ih h.2 ham hbm

theorem PairwiseDisjoint.erase_preserved {ls : List Range} {r : Range}
    (h : PairwiseDisjoint ls) : PairwiseDisjoint (ls.erase r) := by
  induction ls with
  | nil => trivial
  | cons x xs ih =>
    unfold List.erase
    split
    · exact h.2
    · refine ⟨?_, ih h.2⟩
      intro q hq
      exact h.1 q (List.mem_of_mem_erase hq)

theorem PairwiseDisjoint.mem_erase_of_disjoint {ls : List Range} {r q : Range}
    (h : PairwiseDisjoint ls) (hr : r ∈ ls) (hq : q ∈ ls) (hne : q ≠ r) :
    q ∈ ls.erase r := by
  induction ls with
  | nil => cases hr
  | cons x xs ih =>
    unfold List.erase
    split
    · rename_i heq
      have hxr : x = r := beq_iff_eq.mp heq
      subst hxr
      cases hq with
      | head => exact absurd rfl hne
      | tail _ hmem => exact hmem
    · rename_i hne'
      have hxr : x ≠ r := by intro heq; subst heq; simp at hne'
      cases hr with
      | head => exact absurd rfl hxr
      | tail _ hrmem =>
        cases hq with
        | head => exact List.Mem.head _
        | tail _ hqmem => exact List.Mem.tail _ (ih h.2 hrmem hqmem)

theorem PairwiseDisjoint.not_mem_erase_nonEmpty {ls : List Range} {r : Range}
    (h : PairwiseDisjoint ls) (hne : r.len > 0) :
    r ∉ ls.erase r := by
  induction ls with
  | nil => simp
  | cons x xs ih =>
    unfold List.erase
    split
    · rename_i heq
      have hxr : x = r := beq_iff_eq.mp heq
      subst hxr
      intro hmem
      have hd := h.1 x hmem
      simp only [Range.disjoint, Range.endPos] at hd; omega
    · intro hmem
      cases hmem with
      | head =>
        rename_i hne'
        simp at hne'
      | tail _ hmem' => exact ih h.2 hmem'

theorem sumLen_erase {ls : List Range} {r : Range} (hr : r ∈ ls) :
    sumLen ls = r.len + sumLen (ls.erase r) := by
  induction ls with
  | nil => cases hr
  | cons x xs ih =>
    unfold List.erase
    split
    · rename_i heq
      have hxr : x = r := beq_iff_eq.mp heq
      subst hxr; simp
    · rename_i hne'
      have hxr : x ≠ r := by intro heq; subst heq; simp at hne'
      cases hr with
      | head => exact absurd rfl hxr
      | tail _ hrmem =>
        have ih' := ih hrmem
        simp only [sumLen_cons]
        omega

-- ============================================================================
-- Helper: Pigeonhole lemma for lists of `Nat`
-- ============================================================================

private theorem length_le_of_nodup_subset :
    ∀ (a b : List Nat), a.Nodup → (∀ x ∈ a, x ∈ b) → a.length ≤ b.length
  | [], _, _, _ => Nat.zero_le _
  | x :: xs, b, hnd, hsub => by
    have hxb : x ∈ b := hsub x (List.Mem.head _)
    have hx_not_xs : x ∉ xs := (List.nodup_cons.mp hnd).1
    have hnd_xs : xs.Nodup := (List.nodup_cons.mp hnd).2
    have hsub' : ∀ y ∈ xs, y ∈ b.erase x := by
      intro y hy
      have hyb : y ∈ b := hsub y (List.Mem.tail _ hy)
      have hyx : y ≠ x := fun h => hx_not_xs (h ▸ hy)
      exact (List.mem_erase_of_ne hyx).mpr hyb
    have ih := length_le_of_nodup_subset xs (b.erase x) hnd_xs hsub'
    have herase : (b.erase x).length + 1 = b.length := by
      have h1 := List.length_erase_of_mem hxb
      have hpos : 0 < b.length := List.length_pos_of_mem hxb
      omega
    simp only [List.length_cons]
    omega

-- ============================================================================
-- Full State and Invariant
-- ============================================================================

/-- Complete model of `HugePageCache` (including ghost `live` and `free_cap`). -/
structure State where
  capacity : Nat
  used : Nat
  outstanding : Nat
  in_use : Nat
  free_ranges : List Range
  live : List Range
  free_cap : Nat
  deriving DecidableEq, Repr

/--
Full structural, partition, and byte-accounting invariant of `HugePageCache`:
- `used ≤ capacity`
- `free_ranges` is strictly sorted, non-empty, maximally coalesced, and `< used`
- `live` is non-empty, within `[0, used]`, and pairwise disjoint
- `free_ranges` and `live` are disjoint and partition `[0, used)`
- `outstanding = live.length`, `in_use = sumLen live`, `in_use + sumLen free_ranges = used`
-/
structure Valid (s : State) : Prop where
  used_le_cap : s.used ≤ s.capacity
  free_wf : FreeWellFormed s.used s.free_ranges
  live_wf : LiveWellFormed s.used s.live
  disjoint_fl : ∀ x, ListContains s.free_ranges x → ¬ ListContains s.live x
  cover : ∀ x, x < s.used → ListContains s.free_ranges x ∨ ListContains s.live x
  outstanding_eq : s.outstanding = s.live.length
  in_use_eq : s.in_use = sumLen s.live
  byte_sum : s.in_use + sumLen s.free_ranges = s.used

/--
Zig's actual capacity reservation invariant (`ensureUnusedCapacity(outstanding + 1)`
at `src/storage/huge_page_cache.zig:91`).
-/
def CapInvZig (s : State) : Prop :=
  s.free_ranges.length + s.outstanding ≤ s.free_cap

/--
Tightest possible total-capacity reservation invariant:
`ensureTotalCapacity((free_ranges.length + outstanding + 1) / 2)`.
-/
def CapInvTight (s : State) : Prop :=
  (s.free_ranges.length + s.outstanding) / 2 ≤ s.free_cap

-- ============================================================================
-- (c) THE PIGEONHOLE THEOREM: `free_ranges.length ≤ live.length`
-- ============================================================================

private theorem freeEnds_nodup {used : Nat} {fs : List Range}
    (h : FreeWellFormed used fs) :
    (fs.map Range.endPos).Nodup := by
  induction fs with
  | nil => simp
  | cons r1 rest ih =>
    rw [List.map_cons, List.nodup_cons]
    refine ⟨?_, ih (FreeWellFormed.tail h)⟩
    intro hmem
    rw [List.mem_map] at hmem
    rcases hmem with ⟨r2, hr2, heq⟩
    have hlt := FreeWellFormed.head_lt_tail h r2 hr2
    have hpos := (FreeWellFormed.mem_bounds (FreeWellFormed.tail h) r2 hr2).1
    simp only [Range.endPos] at *; omega

/--
Every free range `f ∈ s.free_ranges` has a live range `l ∈ s.live` starting at
its exact right endpoint `l.offset = f.endPos`.
-/
theorem free_range_has_right_live_neighbor {s : State} (hv : Valid s)
    {f : Range} (hf : f ∈ s.free_ranges) :
    ∃ l ∈ s.live, l.offset = f.endPos := by
  have hfb := FreeWellFormed.mem_bounds hv.free_wf f hf
  have hnotfree : ¬ ListContains s.free_ranges f.endPos :=
    FreeWellFormed.endPos_not_in_free hv.free_wf hf
  have hcov := hv.cover f.endPos hfb.2
  have hlive : ListContains s.live f.endPos := by
    cases hcov with
    | inl h => exact absurd h hnotfree
    | inr h => exact h
  rcases hlive with ⟨l, hl, hlx⟩
  refine ⟨l, hl, ?_⟩
  have hprev_free : ListContains s.free_ranges (f.endPos - 1) := by
    refine ⟨f, hf, ?_⟩
    simp only [Range.contains, Range.endPos] at *; omega
  have hprev_not_live : ¬ ListContains s.live (f.endPos - 1) :=
    hv.disjoint_fl (f.endPos - 1) hprev_free
  have hprev_not_l : ¬ l.contains (f.endPos - 1) := fun hc => hprev_not_live ⟨l, hl, hc⟩
  simp only [Range.contains, Range.endPos] at *; omega

/--
**Pigeonhole Theorem**: In any valid `HugePageCache` state, the number of free
ranges never exceeds the number of live (outstanding) allocations.
Proved directly from maximal coalescing + no tail hole + partition, with zero
unproved premises.
-/
theorem free_ranges_le_live {s : State} (hv : Valid s) :
    s.free_ranges.length ≤ s.live.length := by
  have hnd : (s.free_ranges.map Range.endPos).Nodup := freeEnds_nodup hv.free_wf
  have hsub : ∀ e ∈ s.free_ranges.map Range.endPos, e ∈ s.live.map Range.offset := by
    intro e he
    rw [List.mem_map] at he ⊢
    rcases he with ⟨f, hf, rfl⟩
    rcases free_range_has_right_live_neighbor hv hf with ⟨l, hl, hlo⟩
    exact ⟨l, hl, hlo⟩
  have hlen := length_le_of_nodup_subset _ _ hnd hsub
  simpa [List.length_map] using hlen

theorem free_ranges_le_outstanding {s : State} (hv : Valid s) :
    s.free_ranges.length ≤ s.outstanding := by
  rw [hv.outstanding_eq]
  exact free_ranges_le_live hv

-- ============================================================================
-- Exact Model of Zig Loops & Operations
-- ============================================================================

/-- Exact model of `HugePageCache.init` (`src/storage/huge_page_cache.zig:34-71`). -/
def init (capacity : Nat) : State :=
  { capacity := capacity
  , used := 0
  , outstanding := 0
  , in_use := 0
  , free_ranges := []
  , live := []
  , free_cap := 0 }

/-- Exact model of `HugePageCache.reset` (`src/storage/huge_page_cache.zig:161-166`). -/
def reset (s : State) : State :=
  { s with used := 0, free_ranges := [] }

/--
Exact model of `HugePageCache.allocFromFreeRange`
(`src/storage/huge_page_cache.zig:180-194`): first-fit linear scan over
`free_ranges`, removing an exact match or splitting the prefix of a larger range.
-/
def allocFromFreeRange : List Range → Nat → Option (Nat × List Range)
  | [], _ => none
  | r :: rest, size =>
    if r.len < size then
      match allocFromFreeRange rest size with
      | none => none
      | some (off, rest') => some (off, r :: rest')
    else if r.len = size then
      some (r.offset, rest)
    else
      some (r.offset, { offset := r.offset + size, len := r.len - size } :: rest)

/--
Exact model of `HugePageCache.alloc` (`src/storage/huge_page_cache.zig:85-104`)
parameterized by the reservation policy `reserveCap`.
-/
def allocWith (reserveCap : State → Nat) (s : State) (size : Nat) : State × Option Range :=
  if size = 0 then
    (s, some { offset := 0, len := 0 })
  else if size > s.capacity then
    (s, none)
  else
    let sRes := { s with free_cap := max s.free_cap (reserveCap s) }
    match allocFromFreeRange sRes.free_ranges size with
    | some (off, fs') =>
      let r : Range := { offset := off, len := size }
      ({ sRes with
          free_ranges := fs'
          outstanding := sRes.outstanding + 1
          in_use := sRes.in_use + size
          live := r :: sRes.live }, some r)
    | none =>
      if size > sRes.capacity - sRes.used then
        (sRes, none)
      else
        let r : Range := { offset := sRes.used, len := size }
        ({ sRes with
            used := sRes.used + size
            outstanding := sRes.outstanding + 1
            in_use := sRes.in_use + size
            live := r :: sRes.live }, some r)

/-- Zig's actual `ensureUnusedCapacity(outstanding + 1)` reservation (`line 91`). -/
def zigReserve (s : State) : Nat := s.free_ranges.length + s.outstanding + 1

/-- Tightest possible total-capacity reservation `(free_ranges.length + outstanding + 1) / 2`. -/
def tightReserve (s : State) : Nat := (s.free_ranges.length + s.outstanding + 1) / 2

def alloc (s : State) (size : Nat) : State × Option Range :=
  allocWith zigReserve s size

def allocTight (s : State) (size : Nat) : State × Option Range :=
  allocWith tightReserve s size

/--
Exact model of the `insert_index` linear scan (`src/storage/huge_page_cache.zig:130-133`).
-/
def findInsertIndex (fs : List Range) (offset : Nat) : Nat :=
  go fs 0
where
  go : List Range → Nat → Nat
    | [], idx => idx
    | r :: rest, idx => if r.offset < offset then go rest (idx + 1) else idx

/--
Structurally recursive helper for `HugePageCache.collapseTail`
(`src/storage/huge_page_cache.zig:196-204`). With initial fuel `fs.length`,
each iteration pops one element so fuel is never exhausted before the loop ends.
-/
def collapseTailAux : Nat → Nat → List Range → Nat × List Range × Nat
  | 0, used, fs => (used, fs, 0)
  | fuel + 1, used, fs =>
    match fs.getLast? with
    | none => (used, [], 0)
    | some last =>
      if last.endPos = used then
        let (u', fs', steps) := collapseTailAux fuel last.offset fs.dropLast
        (u', fs', steps + 1)
      else
        (used, fs, 0)

/-- Exact model of `HugePageCache.collapseTail`, returning `(new_used, new_free_ranges, pop_count)`. -/
def collapseTail (used : Nat) (fs : List Range) : Nat × List Range × Nat :=
  collapseTailAux fs.length used fs

/--
Exact four-way merge/insert given split `(before, after)` at `insert_index`
(`src/storage/huge_page_cache.zig:137-153`), also returning whether
`insertAssumeCapacity` (the isolated branch) was taken.
-/
def insertOrMergeSplit (before after : List Range) (r : Range) : List Range × Bool :=
  match before.getLast?, after with
  | some p, n :: rest =>
    if p.endPos = r.offset ∧ r.endPos = n.offset then
      (before.dropLast ++ [{ offset := p.offset, len := p.len + r.len + n.len }] ++ rest, false)
    else if p.endPos = r.offset then
      (before.dropLast ++ [{ offset := p.offset, len := p.len + r.len }] ++ (n :: rest), false)
    else if r.endPos = n.offset then
      (before ++ [{ offset := r.offset, len := r.len + n.len }] ++ rest, false)
    else
      (before ++ [r] ++ (n :: rest), true)
  | some p, [] =>
    if p.endPos = r.offset then
      (before.dropLast ++ [{ offset := p.offset, len := p.len + r.len }], false)
    else
      (before ++ [r], true)
  | none, n :: rest =>
    if r.endPos = n.offset then
      ({ offset := r.offset, len := r.len + n.len } :: rest, false)
    else
      (r :: n :: rest, true)
  | none, [] =>
    ([r], true)

/-- Exact four-way merge/insert at `insert_index = findInsertIndex fs r.offset`. -/
def insertOrMerge (fs : List Range) (r : Range) : List Range × Bool :=
  let idx := findInsertIndex fs r.offset
  insertOrMergeSplit (fs.take idx) (fs.drop idx) r

/--
Exact model of `HugePageCache.free` (`src/storage/huge_page_cache.zig:107-156`),
returning `(post_state, needed_isolated_insert, collapse_steps)`.
-/
def freeWithInfo (s : State) (r : Range) : State × Bool × Nat :=
  if r.len = 0 then
    (s, false, 0)
  else
    let out' := s.outstanding - 1
    let inUse' := s.in_use - r.len
    let live' := s.live.erase r
    if r.endPos = s.used then
      let (u', fs', steps) := collapseTail r.offset s.free_ranges
      ({ s with
          used := u'
          outstanding := out'
          in_use := inUse'
          free_ranges := fs'
          live := live' }, false, steps)
    else
      let (fsMerged, isolated) := insertOrMerge s.free_ranges r
      let (u', fs', steps) := collapseTail s.used fsMerged
      ({ s with
          used := u'
          outstanding := out'
          in_use := inUse'
          free_ranges := fs'
          live := live' }, isolated, steps)

def free (s : State) (r : Range) : State :=
  (freeWithInfo s r).1

-- ============================================================================
-- Base Case & Reset Proofs
-- ============================================================================

theorem init_valid (capacity : Nat) :
    Valid (init capacity) ∧ CapInvZig (init capacity) ∧ CapInvTight (init capacity) := by
  refine ⟨?_, ?_, ?_⟩
  · refine ⟨Nat.zero_le _, trivial, ⟨(fun r hr => by cases hr), trivial⟩, ?_, ?_, rfl, rfl, rfl⟩
    · intro x hx; exact absurd hx (listContains_nil x)
    · intro x hx; simp [init] at hx
  · simp [CapInvZig, init]
  · simp [CapInvTight, init]

theorem reset_valid {s : State} (hv : Valid s) (hzero : s.outstanding = 0) :
    Valid (reset s) ∧ (CapInvZig s → CapInvZig (reset s)) ∧ (CapInvTight s → CapInvTight (reset s)) := by
  have hlive_nil : s.live = [] := by
    have : s.live.length = 0 := by have := hv.outstanding_eq; omega
    exact List.eq_nil_of_length_eq_zero this
  have hinuse : s.in_use = 0 := by rw [hv.in_use_eq, hlive_nil]; rfl
  refine ⟨?_, ?_, ?_⟩
  · refine ⟨Nat.zero_le _, trivial, ?_, ?_, ?_, ?_, ?_, ?_⟩
    · rw [reset]; simp [hlive_nil, LiveWellFormed, PairwiseDisjoint]
    · intro x hx; exact absurd hx (listContains_nil x)
    · intro x hx; simp [reset] at hx
    · simp [reset, hlive_nil, hzero]
    · simp [reset, hlive_nil, hinuse]
    · simp [reset, hinuse]
  · intro _; simp [CapInvZig, reset, hzero]
  · intro _; simp [CapInvTight, reset, hzero]

-- ============================================================================
-- `allocFromFreeRange` Loop Correctness & `alloc` Preservation
-- ============================================================================

/-- Specification of `allocFromFreeRange` on any `FreeWellFormed` list. -/
theorem allocFromFreeRange_spec {used size : Nat} {fs fs' : List Range} {off : Nat}
    (hsize : size > 0) (hwf : FreeWellFormed used fs)
    (hres : allocFromFreeRange fs size = some (off, fs')) :
    let r : Range := { offset := off, len := size }
    FreeWellFormed used fs' ∧
    r.endPos < used ∧
    sumLen fs = size + sumLen fs' ∧
    (fs'.length = fs.length - 1 ∨ fs'.length = fs.length) ∧
    (∀ x, r.contains x → ListContains fs x) ∧
    (∀ x, r.contains x → ¬ ListContains fs' x) ∧
    (∀ x, ListContains fs x ↔ r.contains x ∨ ListContains fs' x) := by
  induction fs generalizing fs' off with
  | nil => simp [allocFromFreeRange] at hres
  | cons f rest ih =>
    simp only [allocFromFreeRange] at hres
    by_cases hlt : f.len < size
    · simp only [hlt, ↓reduceIte] at hres
      cases hrec : allocFromFreeRange rest size with
      | none => simp [hrec] at hres
      | some p =>
        rcases p with ⟨off0, rest'⟩
        simp only [hrec, Option.some.injEq, Prod.mk.injEq] at hres
        rcases hres with ⟨rfl, rfl⟩
        have hwf_rest := FreeWellFormed.tail hwf
        have hfb := FreeWellFormed.mem_bounds hwf f (List.Mem.head _)
        obtain ⟨hwf', hend, hsum, hlen, hr_in, hr_notin, hpart⟩ := ih hwf_rest hrec
        have hsep : ∀ q ∈ rest', f.endPos < q.offset := by
          intro q hq
          have hql := (FreeWellFormed.mem_bounds hwf' q hq).1
          have hq_in_rest : ListContains rest q.offset :=
            (hpart q.offset).mpr (Or.inr ⟨q, hq, ⟨Nat.le_refl _, by simp; omega⟩⟩)
          rcases hq_in_rest with ⟨orig, horig, horigc⟩
          have hltf := FreeWellFormed.head_lt_tail hwf orig horig
          simp only [Range.contains] at horigc; omega
        have hwf_cons : FreeWellFormed used (f :: rest') := by
          cases rest' with
          | nil => exact hfb
          | cons q qs => exact ⟨hfb.1, hsep q (List.Mem.head _), hwf'⟩
        have hr_disj_f : ∀ x, ({ offset := off0, len := size } : Range).contains x → ¬ f.contains x := by
          intro x hrx hfx
          have ⟨orig, horig, horigc⟩ := hr_in x hrx
          have hltf := FreeWellFormed.head_lt_tail hwf orig horig
          simp only [Range.contains] at hfx horigc; omega
        refine ⟨hwf_cons, hend, ?_, ?_, ?_, ?_, ?_⟩
        · simp only [sumLen_cons]; omega
        · simp only [List.length_cons]
          rcases hlen with h1 | h2
          · have hpos : rest.length > 0 := by
              cases rest with
              | nil => simp [allocFromFreeRange] at hrec
              | cons _ _ => simp
            left; omega
          · right; omega
        · intro x hrx; exact listContains_cons.mpr (Or.inr (hr_in x hrx))
        · intro x hrx
          rw [listContains_cons]
          rintro (hfx | hrest'x)
          · exact hr_disj_f x hrx hfx
          · exact hr_notin x hrx hrest'x
        · intro x
          rw [listContains_cons, listContains_cons, hpart x]
          constructor
          · rintro (hf | hr | hrest')
            · exact Or.inr (Or.inl hf)
            · exact Or.inl hr
            · exact Or.inr (Or.inr hrest')
          · rintro (hr | hf | hrest')
            · exact Or.inr (Or.inl hr)
            · exact Or.inl hf
            · exact Or.inr (Or.inr hrest')
    · simp only [hlt, ↓reduceIte] at hres
      by_cases heq : f.len = size
      · -- Exact match: `orderedRemove`
        simp only [heq, ↓reduceIte, Option.some.injEq, Prod.mk.injEq] at hres
        rcases hres with ⟨rfl, rfl⟩
        have hfb := FreeWellFormed.mem_bounds hwf f (List.Mem.head _)
        have hfr : f = { offset := f.offset, len := size } := by
          cases f; simp only [Range.mk.injEq, true_and]; exact heq
        refine ⟨FreeWellFormed.tail hwf, ?_, ?_, ?_, ?_, ?_, ?_⟩
        · simp only [Range.endPos] at *; omega
        · simp [sumLen_cons, heq]
        · left; simp
        · intro x hrx; exact ⟨f, List.Mem.head _, by rwa [hfr]⟩
        · intro x hrx ⟨q, hq, hqx⟩
          have hltq := FreeWellFormed.head_lt_tail hwf q hq
          simp only [Range.contains, Range.endPos] at *; omega
        · intro x
          rw [listContains_cons, ← hfr]
      · -- Split match: shrink `f` from the left
        simp only [heq, ↓reduceIte, Option.some.injEq, Prod.mk.injEq] at hres
        rcases hres with ⟨rfl, rfl⟩
        have hgt : size < f.len := by omega
        have hfb := FreeWellFormed.mem_bounds hwf f (List.Mem.head _)
        let f' : Range := { offset := f.offset + size, len := f.len - size }
        have hf'_end : f'.endPos = f.endPos := by simp only [f', Range.endPos]; omega
        have hf'_len : f'.len > 0 := by simp only [f']; omega
        have hwf' : FreeWellFormed used (f' :: rest) := by
          cases rest with
          | nil => exact ⟨hf'_len, by rw [hf'_end]; exact hfb.2⟩
          | cons r2 rs => exact ⟨hf'_len, by rw [hf'_end]; exact hwf.2.1, hwf.2.2⟩
        refine ⟨hwf', ?_, ?_, ?_, ?_, ?_, ?_⟩
        · simp only [Range.endPos] at *; omega
        · simp only [sumLen_cons]; omega
        · right; simp
        · intro x hrx
          refine ⟨f, List.Mem.head _, ?_⟩
          simp only [Range.contains, Range.endPos] at *; omega
        · intro x hrx
          rw [listContains_cons]
          rintro (hf'x | ⟨q, hq, hqx⟩)
          · simp only [f', Range.contains, Range.endPos] at *; omega
          · have hltq := FreeWellFormed.head_lt_tail hwf q hq
            simp only [Range.contains, Range.endPos] at *; omega
        · intro x
          rw [listContains_cons, listContains_cons]
          constructor
          · rintro (hfx | hrx)
            · simp only [f', Range.contains, Range.endPos] at *
              by_cases hx : x < f.offset + size
              · exact Or.inl ⟨hfx.1, hx⟩
              · exact Or.inr (Or.inl ⟨by omega, by omega⟩)
            · exact Or.inr (Or.inr hrx)
          · rintro (hrx | hf'x | hrestx)
            · left; simp only [Range.contains, Range.endPos] at *; omega
            · left; simp only [f', Range.contains, Range.endPos] at *; omega
            · exact Or.inr hrestx

private theorem disjoint_of_not_overlap {a b : Range}
    (ha : a.len > 0) (hb : b.len > 0)
    (hno : ∀ x, a.contains x → ¬ b.contains x) : a.disjoint b := by
  simp only [Range.disjoint, Range.endPos]
  by_cases h1 : a.offset + a.len ≤ b.offset
  · exact Or.inl h1
  · by_cases h2 : b.offset + b.len ≤ a.offset
    · exact Or.inr h2
    · exfalso
      let x := max a.offset b.offset
      have hax : a.contains x := by simp only [x, Range.contains, Range.endPos]; omega
      have hbx : b.contains x := by simp only [x, Range.contains, Range.endPos]; omega
      exact hno x hax hbx

/-- `allocWith` preserves `Valid` for any reservation policy. -/
theorem allocWith_valid (reserveCap : State → Nat) {s : State} (hv : Valid s) (size : Nat) :
    let (s', res) := allocWith reserveCap s size
    Valid s' ∧
    (∀ r, res = some r → size > 0 → r ∈ s'.live ∧ r.len = size ∧ r.endPos ≤ s'.used ∧
      ∀ l ∈ s.live, r.disjoint l) := by
  unfold allocWith
  by_cases hz : size = 0
  · simp only [hz, ↓reduceIte]
    exact ⟨hv, fun _ _ hpos => by omega⟩
  · have hpos : size > 0 := by omega
    simp only [hz, ↓reduceIte]
    by_cases hbig : size > s.capacity
    · simp only [hbig, ↓reduceIte]
      exact ⟨hv, fun _ h => by cases h⟩
    · simp only [hbig, ↓reduceIte]
      cases hfr : allocFromFreeRange s.free_ranges size with
      | some p =>
        rcases p with ⟨off, fs'⟩
        obtain ⟨hwf', hend, hsum, _, hr_in, hr_notin, hpart⟩ :=
          allocFromFreeRange_spec hpos hv.free_wf hfr
        let r : Range := { offset := off, len := size }
        have hr_disj_live : ∀ l ∈ s.live, r.disjoint l := fun l hl =>
          disjoint_of_not_overlap hpos (hv.live_wf.1 l hl).1
            (fun x hrx hlx => hv.disjoint_fl x (hr_in x hrx) ⟨l, hl, hlx⟩)
        dsimp only []
        refine ⟨?_, ?_⟩
        · refine ⟨hv.used_le_cap, hwf', ?_, ?_, ?_, ?_, ?_, ?_⟩
          · refine ⟨?_, ⟨hr_disj_live, hv.live_wf.2⟩⟩
            intro q hq
            cases hq with
            | head => exact ⟨hpos, by simp only [r, Range.endPos] at *; omega⟩
            | tail _ hmem => exact hv.live_wf.1 q hmem
          · intro x hfx
            rw [listContains_cons]
            rintro (hrx | hlx)
            · exact hr_notin x hrx hfx
            · exact hv.disjoint_fl x ((hpart x).mpr (Or.inr hfx)) hlx
          · intro x hx
            rcases hv.cover x hx with hfx | hlx
            · rcases (hpart x).mp hfx with hrx | hf'x
              · exact Or.inr (listContains_cons.mpr (Or.inl hrx))
              · exact Or.inl hf'x
            · exact Or.inr (listContains_cons.mpr (Or.inr hlx))
          · simp [hv.outstanding_eq]
          · simp [hv.in_use_eq, sumLen_cons, Nat.add_comm]
          · have hb := hv.byte_sum
            dsimp only []; omega
        · intro q hq _
          cases hq
          exact ⟨List.Mem.head _, rfl, by simp only [r, Range.endPos] at *; omega, hr_disj_live⟩
      | none =>
        dsimp only []
        by_cases hroom : size > s.capacity - s.used
        · simp only [hroom, ↓reduceIte]
          refine ⟨⟨hv.used_le_cap, hv.free_wf, hv.live_wf, hv.disjoint_fl, hv.cover,
            hv.outstanding_eq, hv.in_use_eq, hv.byte_sum⟩, fun _ h => by cases h⟩
        · simp only [hroom, ↓reduceIte]
          let r : Range := { offset := s.used, len := size }
          have hr_disj_live : ∀ l ∈ s.live, r.disjoint l := fun l hl =>
            Or.inr (hv.live_wf.1 l hl).2
          refine ⟨?_, ?_⟩
          · refine ⟨by dsimp only []; have := hv.used_le_cap; omega,
              FreeWellFormed.mono hv.free_wf (Nat.le_add_right _ _), ?_, ?_, ?_, ?_, ?_, ?_⟩
            · refine ⟨?_, ⟨hr_disj_live, hv.live_wf.2⟩⟩
              intro q hq
              cases hq with
              | head => exact ⟨hpos, Nat.le_refl _⟩
              | tail _ hmem =>
                have hqb := hv.live_wf.1 q hmem
                exact ⟨hqb.1, by dsimp only []; omega⟩
            · intro x hfx
              rw [listContains_cons]
              rintro (hrx | hlx)
              · rcases hfx with ⟨f, hf, hfc⟩
                have hfb := (FreeWellFormed.mem_bounds hv.free_wf f hf).2
                simp only [r, Range.contains, Range.endPos] at *; omega
              · exact hv.disjoint_fl x hfx hlx
            · intro x hx
              dsimp only [] at hx
              by_cases hlt : x < s.used
              · rcases hv.cover x hlt with hfx | hlx
                · exact Or.inl hfx
                · exact Or.inr (listContains_cons.mpr (Or.inr hlx))
              · exact Or.inr (listContains_cons.mpr (Or.inl ⟨by simp; omega, by simp; omega⟩))
            · simp [hv.outstanding_eq]
            · simp [hv.in_use_eq, sumLen_cons, Nat.add_comm]
            · have hb := hv.byte_sum; dsimp only []; omega
          · intro q hq _
            cases hq
            exact ⟨List.Mem.head _, rfl, Nat.le_refl _, hr_disj_live⟩

-- ============================================================================
-- `findInsertIndex`, `insertOrMerge`, `collapseTail` Loop Correctness & `free`
-- ============================================================================

theorem findInsertIndex_go_spec (fs : List Range) (offset base : Nat) :
    let idx := findInsertIndex.go offset fs base
    base ≤ idx ∧ idx ≤ base + fs.length ∧
    (∀ r ∈ fs.take (idx - base), r.offset < offset) ∧
    (∀ r rest, fs.drop (idx - base) = r :: rest → offset ≤ r.offset) := by
  induction fs generalizing base with
  | nil =>
    simp [findInsertIndex.go]
  | cons f rest ih =>
    simp only [findInsertIndex.go]
    by_cases hlt : f.offset < offset
    · simp only [hlt, ↓reduceIte]
      obtain ⟨hge, hle, htake, hdrop⟩ := ih (base + 1)
      have hsub : findInsertIndex.go offset rest (base + 1) - base =
          (findInsertIndex.go offset rest (base + 1) - (base + 1)) + 1 := by omega
      refine ⟨by omega, by simp; omega, ?_, ?_⟩
      · rw [hsub, List.take_succ_cons]
        intro r hr
        cases hr with
        | head => exact hlt
        | tail _ hmem => exact htake r hmem
      · rw [hsub, List.drop_succ_cons]
        exact hdrop
    · simp only [hlt, ↓reduceIte]
      refine ⟨Nat.le_refl _, by simp, by simp, ?_⟩
      intro r rs hdrop
      simp only [Nat.sub_self, List.drop_zero, List.cons.injEq] at hdrop
      rcases hdrop with ⟨rfl, _⟩
      omega

theorem findInsertIndex_spec (fs : List Range) (offset : Nat) :
    let idx := findInsertIndex fs offset
    idx ≤ fs.length ∧
    (∀ r ∈ fs.take idx, r.offset < offset) ∧
    (∀ r rest, fs.drop idx = r :: rest → offset ≤ r.offset) := by
  obtain ⟨_, hle, htake, hdrop⟩ := findInsertIndex_go_spec fs offset 0
  simp only [Nat.zero_add, Nat.sub_zero] at hle htake hdrop
  exact ⟨hle, htake, hdrop⟩

/-- When every free range already ends `< used`, `collapseTailAux` does 0 pops for any fuel. -/
theorem collapseTailAux_zero_pops (fuel : Nat) {used : Nat} {fs : List Range}
    (hstrict : ∀ r ∈ fs, r.endPos < used) :
    collapseTailAux fuel used fs = (used, fs, 0) := by
  cases fuel with
  | zero => rfl
  | succ k =>
    unfold collapseTailAux
    cases hlast : fs.getLast? with
    | none =>
      have hnil : fs = [] := List.getLast?_eq_none_iff.mp hlast
      simp [hnil]
    | some last =>
      have hlt := hstrict last (List.mem_of_getLast? hlast)
      have hne : last.endPos ≠ used := by omega
      simp only [hne, ↓reduceIte]

/-- When every free range already ends `< used`, `collapseTail` does 0 pops (no-op). -/
theorem collapseTail_zero_pops {used : Nat} {fs : List Range}
    (hstrict : ∀ r ∈ fs, r.endPos < used) :
    collapseTail used fs = (used, fs, 0) :=
  collapseTailAux_zero_pops fs.length hstrict

/--
**`collapseTail` loop correctness & ≤ 1 pop theorem**:
From any `FreeWellFormed old_used fs` with every free range ending `≤ new_used`,
`collapseTail new_used fs` performs **at most 1 pop** and restores `FreeWellFormed`!
-/
theorem collapseTail_spec {old_used new_used : Nat} {fs : List Range}
    (hwf : FreeWellFormed old_used fs) (hbound : ∀ r ∈ fs, r.endPos ≤ new_used) :
    let (u', fs', steps) := collapseTail new_used fs
    steps ≤ 1 ∧
    u' ≤ new_used ∧
    FreeWellFormed u' fs' ∧
    (u' + sumLen fs = new_used + sumLen fs') ∧
    (∀ x, x < u' → (ListContains fs' x ↔ ListContains fs x)) ∧
    (∀ x, u' ≤ x → x < new_used → ListContains fs x) ∧
    fs'.length ≤ fs.length := by
  unfold collapseTail
  cases hlen : fs.length with
  | zero =>
    have hnil : fs = [] := List.eq_nil_of_length_eq_zero hlen
    subst hnil
    dsimp only [collapseTailAux]
    exact ⟨Nat.zero_le _, Nat.le_refl _, trivial, rfl,
      fun _ _ => Iff.rfl, fun _ h1 h2 => by omega, Nat.le_refl _⟩
  | succ k =>
    have hne : fs ≠ [] := by intro h; subst h; simp at hlen
    cases hlast : fs.getLast? with
    | none => exact absurd (List.getLast?_eq_none_iff.mp hlast) hne
    | some last =>
      have hsplit : fs = fs.dropLast ++ [last] := list_split_getLast? hlast
      have hdrop_lt : ∀ r ∈ fs.dropLast, r.endPos < last.offset :=
        FreeWellFormed.dropLast_lt hwf hlast
      dsimp only [collapseTailAux]
      rw [hlast]
      by_cases heq : last.endPos = new_used
      · -- Exactly 1 pop, then the next call immediately breaks!
        simp only [heq, ↓reduceIte]
        have hnext : collapseTailAux k last.offset fs.dropLast = (last.offset, fs.dropLast, 0) :=
          collapseTailAux_zero_pops k hdrop_lt
        rw [hnext]
        dsimp only []
        have hwf_drop : FreeWellFormed last.offset fs.dropLast := by
          have hwf_app : FreeWellFormed old_used (fs.dropLast ++ [last]) := hsplit ▸ hwf
          exact FreeWellFormed.shrink_used (FreeWellFormed.append_left hwf_app) hdrop_lt
        have hsum_fs : sumLen fs = sumLen fs.dropLast + last.len := by
          have := congrArg sumLen hsplit
          rw [sumLen_append] at this
          simpa using this
        refine ⟨Nat.le_refl _, ?_, hwf_drop, ?_, ?_, ?_, ?_⟩
        · simp only [Range.endPos] at heq; omega
        · simp only [Range.endPos] at heq; omega
        · intro x hx
          have hcov : ListContains fs x ↔ ListContains fs.dropLast x ∨ ListContains [last] x := by
            rw [← listContains_append, ← hsplit]
          rw [hcov]
          constructor
          · exact Or.inl
          · rintro (h1 | ⟨q, hq, hqc⟩)
            · exact h1
            · simp only [List.mem_singleton] at hq; subst hq
              simp only [Range.contains] at hqc; omega
        · intro x hx1 hx2
          rw [hsplit, listContains_append]
          right
          exact ⟨last, List.Mem.head _, ⟨hx1, by omega⟩⟩
        · simp only [List.length_dropLast]; omega
      · -- 0 pops!
        simp only [heq, ↓reduceIte]
        have hlast_le : last.endPos ≤ new_used := hbound last (List.mem_of_getLast? hlast)
        have hlast_lt : last.endPos < new_used := by omega
        have hall_lt : ∀ r ∈ fs, r.endPos < new_used := by
          intro r hr
          rw [hsplit, List.mem_append] at hr
          rcases hr with hd | hs
          · have := hdrop_lt r hd; simp only [Range.endPos] at *; omega
          · simp only [List.mem_singleton] at hs; subst hs; exact hlast_lt
        refine ⟨Nat.zero_le _, Nat.le_refl _, FreeWellFormed.shrink_used hwf hall_lt,
          trivial, (fun _ _ => trivial), (fun _ h1 h2 => by omega), by omega⟩

/-- Specification of `insertOrMergeSplit` given a valid split `(before, after)`. -/
theorem insertOrMergeSplit_spec {used : Nat} {before after : List Range} {r : Range}
    (hwf : FreeWellFormed used (before ++ after))
    (hr_pos : r.len > 0) (hr_lt : r.endPos < used)
    (hb_le : ∀ p ∈ before, p.endPos ≤ r.offset)
    (ha_ge : ∀ n ∈ after, r.endPos ≤ n.offset) :
    let (fs', isolated) := insertOrMergeSplit before after r
    FreeWellFormed used fs' ∧
    sumLen fs' = sumLen (before ++ after) + r.len ∧
    (∀ x, ListContains fs' x ↔ r.contains x ∨ ListContains (before ++ after) x) ∧
    (if isolated then fs'.length = (before ++ after).length + 1
     else fs'.length ≤ (before ++ after).length) := by
  have hwf_b : FreeWellFormed used before := FreeWellFormed.append_left hwf
  have hwf_a : FreeWellFormed used after := FreeWellFormed.append_right hwf
  have hsep_ba : ∀ x ∈ before, ∀ y ∈ after, x.endPos < y.offset :=
    FreeWellFormed.append_sep hwf
  unfold insertOrMergeSplit
  cases hbl : before.getLast? with
  | none =>
    have hbnil : before = [] := List.getLast?_eq_none_iff.mp hbl
    subst hbnil
    cases after with
    | nil =>
      dsimp only []
      refine ⟨⟨hr_pos, hr_lt⟩, by simp, ?_, by simp⟩
      intro x; simp [listContains_cons, listContains_nil]
    | cons n rest =>
      have hnb := FreeWellFormed.mem_bounds hwf_a n (List.Mem.head _)
      have hrest_wf := FreeWellFormed.tail hwf_a
      have hn_sep : ∀ y ∈ rest, n.endPos < y.offset := FreeWellFormed.head_lt_tail hwf_a
      have hre_le : r.endPos ≤ n.offset := ha_ge n (List.Mem.head _)
      by_cases hmn : r.endPos = n.offset
      · simp only [hmn, ↓reduceIte]
        let m : Range := { offset := r.offset, len := r.len + n.len }
        have hmend : m.endPos = n.endPos := by simp only [m, Range.endPos] at *; omega
        have hmlen : m.len > 0 := by simp only [m]; omega
        have hwf_m : FreeWellFormed used (m :: rest) := by
          cases rest with
          | nil => exact ⟨hmlen, by rw [hmend]; exact hnb.2⟩
          | cons y ys => exact ⟨hmlen, by rw [hmend]; exact hn_sep y (List.Mem.head _), hrest_wf⟩
        refine ⟨hwf_m, ?_, ?_, ?_⟩
        · simp only [List.nil_append, sumLen_cons]; omega
        · intro x
          simp only [List.nil_append, listContains_cons]
          constructor
          · rintro (hmx | hrx)
            · simp only [m, Range.contains, Range.endPos] at *
              by_cases hx : x < n.offset
              · exact Or.inl ⟨hmx.1, by omega⟩
              · exact Or.inr (Or.inl ⟨by omega, by omega⟩)
            · exact Or.inr (Or.inr hrx)
          · rintro (hrx | hnx | hrx)
            · left; simp only [m, Range.contains, Range.endPos] at *; omega
            · left; simp only [m, Range.contains, Range.endPos] at *; omega
            · exact Or.inr hrx
        · simp
      · simp only [hmn, ↓reduceIte]
        refine ⟨⟨hr_pos, by omega, hwf_a⟩, ?_, ?_, by simp⟩
        · simp only [List.nil_append, sumLen_cons]; omega
        · intro x; simp only [List.nil_append, listContains_cons]
  | some p =>
    have hbsp : before = before.dropLast ++ [p] := list_split_getLast? hbl
    have hwf_bd : FreeWellFormed used before.dropLast := FreeWellFormed.append_left (hbsp ▸ hwf_b)
    have hbd_lt : ∀ q ∈ before.dropLast, q.endPos < p.offset := FreeWellFormed.dropLast_lt hwf_b hbl
    have hp_pos : p.len > 0 := (FreeWellFormed.mem_bounds hwf_b p (List.mem_of_getLast? hbl)).1
    have hp_le : p.endPos ≤ r.offset := hb_le p (List.mem_of_getLast? hbl)
    have hsum_b : sumLen before = sumLen before.dropLast + p.len := by
      have := congrArg sumLen hbsp; rw [sumLen_append] at this; simpa using this
    have hlen_b : before.length = before.dropLast.length + 1 := by
      have := congrArg List.length hbsp; simpa using this
    have hcov_b : ∀ x, ListContains before x ↔ ListContains before.dropLast x ∨ p.contains x := by
      intro x
      have h1 : ListContains before x ↔ ListContains (before.dropLast ++ [p]) x :=
        hbsp ▸ Iff.rfl
      rw [h1]
      simp [listContains_append, listContains_cons, listContains_nil]
    cases after with
    | nil =>
      by_cases hmp : p.endPos = r.offset
      · simp only [hmp, ↓reduceIte]
        let m : Range := { offset := p.offset, len := p.len + r.len }
        have hmend : m.endPos = r.endPos := by simp only [m, Range.endPos] at *; omega
        have hmlen : m.len > 0 := by simp only [m]; omega
        have hwf_m : FreeWellFormed used (before.dropLast ++ [m]) :=
          FreeWellFormed.of_append hwf_bd ⟨hmlen, by rw [hmend]; exact hr_lt⟩
            (fun q hq y hy => by
              simp only [List.mem_singleton] at hy; subst hy; exact hbd_lt q hq)
        refine ⟨hwf_m, ?_, ?_, ?_⟩
        · simp only [List.append_nil, sumLen_append, sumLen_cons, sumLen_nil]; omega
        · intro x
          simp only [List.append_nil, listContains_append, listContains_cons, listContains_nil,
            or_false, hcov_b]
          constructor
          · rintro (hbd | hmx)
            · exact Or.inr (Or.inl hbd)
            · simp only [m, Range.contains, Range.endPos] at *
              by_cases hx : x < r.offset
              · exact Or.inr (Or.inr ⟨hmx.1, by omega⟩)
              · exact Or.inl ⟨by omega, by omega⟩
          · rintro (hrx | hbd | hpx)
            · right; simp only [m, Range.contains, Range.endPos] at *; omega
            · exact Or.inl hbd
            · right; simp only [m, Range.contains, Range.endPos] at *; omega
        · simp only [Bool.false_eq_true, ↓reduceIte, List.append_nil, List.length_append,
            List.length_singleton]; omega
      · simp only [hmp, ↓reduceIte]
        have hwf_iso : FreeWellFormed used (before ++ [r]) :=
          FreeWellFormed.of_append hwf_b ⟨hr_pos, hr_lt⟩
            (fun q hq y hy => by
              simp only [List.mem_singleton] at hy; subst hy
              rw [hbsp, List.mem_append] at hq
              rcases hq with hd | hs
              · have := hbd_lt q hd; simp only [Range.endPos] at *; omega
              · simp only [List.mem_singleton] at hs; subst hs; omega)
        refine ⟨hwf_iso, ?_, ?_, ?_⟩
        · simp only [List.append_nil, sumLen_append, sumLen_cons, sumLen_nil, Nat.add_zero]
        · intro x
          simp only [List.append_nil, listContains_append, listContains_cons, listContains_nil, or_false]
          exact Or.comm
        · simp
    | cons n rest =>
      have hnb := FreeWellFormed.mem_bounds hwf_a n (List.Mem.head _)
      have hrest_wf := FreeWellFormed.tail hwf_a
      have hn_sep : ∀ y ∈ rest, n.endPos < y.offset := FreeWellFormed.head_lt_tail hwf_a
      have hre_le : r.endPos ≤ n.offset := ha_ge n (List.Mem.head _)
      by_cases hmp : p.endPos = r.offset <;> by_cases hmn : r.endPos = n.offset
      · -- mergeBoth
        simp only [hmp, hmn, and_self, ↓reduceIte]
        let m : Range := { offset := p.offset, len := p.len + r.len + n.len }
        have hmend : m.endPos = n.endPos := by simp only [m, Range.endPos] at *; omega
        have hmlen : m.len > 0 := by simp only [m]; omega
        have hwf_mr : FreeWellFormed used (m :: rest) := by
          cases rest with
          | nil => exact ⟨hmlen, by rw [hmend]; exact hnb.2⟩
          | cons y ys => exact ⟨hmlen, by rw [hmend]; exact hn_sep y (List.Mem.head _), hrest_wf⟩
        have hwf_all : FreeWellFormed used (before.dropLast ++ [m] ++ rest) := by
          rw [List.append_assoc, List.singleton_append]
          exact FreeWellFormed.of_append hwf_bd hwf_mr (fun q hq y hy => by
            cases hy with
            | head => exact hbd_lt q hq
            | tail _ hmem =>
              have h1 := hbd_lt q hq
              have h2 := hn_sep y hmem
              simp only [Range.endPos] at *; omega)
        refine ⟨hwf_all, ?_, ?_, ?_⟩
        · simp only [sumLen_append, sumLen_cons, sumLen_nil, Nat.add_zero]; omega
        · intro x
          simp only [listContains_append, listContains_cons, listContains_nil, or_false, hcov_b]
          constructor
          · rintro ((hbd | hmx) | hrestx)
            · exact Or.inr (Or.inl (Or.inl hbd))
            · simp only [m, Range.contains, Range.endPos] at *
              by_cases hx1 : x < r.offset
              · exact Or.inr (Or.inl (Or.inr ⟨hmx.1, by omega⟩))
              · by_cases hx2 : x < n.offset
                · exact Or.inl ⟨by omega, by omega⟩
                · exact Or.inr (Or.inr (Or.inl ⟨by omega, by omega⟩))
            · exact Or.inr (Or.inr (Or.inr hrestx))
          · rintro (hrx | (hbd | hpx) | (hnx | hrestx))
            · exact Or.inl (Or.inr (by simp only [m, Range.contains, Range.endPos] at *; omega))
            · exact Or.inl (Or.inl hbd)
            · exact Or.inl (Or.inr (by simp only [m, Range.contains, Range.endPos] at *; omega))
            · exact Or.inl (Or.inr (by simp only [m, Range.contains, Range.endPos] at *; omega))
            · exact Or.inr hrestx
        · simp only [Bool.false_eq_true, ↓reduceIte, List.length_append, List.length_cons,
            List.length_nil]; omega
      · -- mergePrev only
        simp only [hmp, hmn, and_false, ↓reduceIte]
        let m : Range := { offset := p.offset, len := p.len + r.len }
        have hmend : m.endPos = r.endPos := by simp only [m, Range.endPos] at *; omega
        have hmlen : m.len > 0 := by simp only [m]; omega
        have hwf_ma : FreeWellFormed used (m :: n :: rest) :=
          ⟨hmlen, by rw [hmend]; omega, hwf_a⟩
        have hwf_all : FreeWellFormed used (before.dropLast ++ [m] ++ (n :: rest)) := by
          rw [List.append_assoc, List.singleton_append]
          exact FreeWellFormed.of_append hwf_bd hwf_ma (fun q hq y hy => by
            cases hy with
            | head => exact hbd_lt q hq
            | tail _ hmem =>
              have h1 := hbd_lt q hq
              have h2 : p.offset < y.offset := by
                have := hsep_ba p (List.mem_of_getLast? hbl) y hmem
                simp only [Range.endPos] at *; omega
              omega)
        refine ⟨hwf_all, ?_, ?_, ?_⟩
        · simp only [sumLen_append, sumLen_cons, sumLen_nil, Nat.add_zero]; omega
        · intro x
          simp only [listContains_append, listContains_cons, listContains_nil, or_false, hcov_b]
          constructor
          · rintro ((hbd | hmx) | hax)
            · exact Or.inr (Or.inl (Or.inl hbd))
            · simp only [m, Range.contains, Range.endPos] at *
              by_cases hx : x < r.offset
              · exact Or.inr (Or.inl (Or.inr ⟨hmx.1, by omega⟩))
              · exact Or.inl ⟨by omega, by omega⟩
            · exact Or.inr (Or.inr hax)
          · rintro (hrx | (hbd | hpx) | hax)
            · exact Or.inl (Or.inr (by simp only [m, Range.contains, Range.endPos] at *; omega))
            · exact Or.inl (Or.inl hbd)
            · exact Or.inl (Or.inr (by simp only [m, Range.contains, Range.endPos] at *; omega))
            · exact Or.inr hax
        · simp only [Bool.false_eq_true, ↓reduceIte, List.length_append, List.length_cons,
            List.length_nil]; omega
      · -- mergeNext only
        simp only [hmp, hmn, false_and, ↓reduceIte]
        let m : Range := { offset := r.offset, len := r.len + n.len }
        have hmend : m.endPos = n.endPos := by simp only [m, Range.endPos] at *; omega
        have hmlen : m.len > 0 := by simp only [m]; omega
        have hwf_mr : FreeWellFormed used (m :: rest) := by
          cases rest with
          | nil => exact ⟨hmlen, by rw [hmend]; exact hnb.2⟩
          | cons y ys => exact ⟨hmlen, by rw [hmend]; exact hn_sep y (List.Mem.head _), hrest_wf⟩
        have hwf_all : FreeWellFormed used (before ++ [m] ++ rest) := by
          rw [List.append_assoc, List.singleton_append]
          exact FreeWellFormed.of_append hwf_b hwf_mr (fun q hq y hy => by
            cases hy with
            | head =>
              rw [hbsp, List.mem_append] at hq
              rcases hq with hd | hs
              · have := hbd_lt q hd; simp only [m, Range.endPos] at *; omega
              · simp only [List.mem_singleton] at hs; subst hs; simp only [m, Range.endPos] at *; omega
            | tail _ hmem =>
              exact hsep_ba q hq y (List.Mem.tail _ hmem))
        refine ⟨hwf_all, ?_, ?_, ?_⟩
        · simp only [sumLen_append, sumLen_cons, sumLen_nil, Nat.add_zero]; omega
        · intro x
          simp only [listContains_append, listContains_cons, listContains_nil, or_false]
          constructor
          · rintro ((hb | hmx) | hrestx)
            · exact Or.inr (Or.inl hb)
            · simp only [m, Range.contains, Range.endPos] at *
              by_cases hx : x < n.offset
              · exact Or.inl ⟨hmx.1, by omega⟩
              · exact Or.inr (Or.inr (Or.inl ⟨by omega, by omega⟩))
            · exact Or.inr (Or.inr (Or.inr hrestx))
          · rintro (hrx | hb | (hnx | hrestx))
            · exact Or.inl (Or.inr (by simp only [m, Range.contains, Range.endPos] at *; omega))
            · exact Or.inl (Or.inl hb)
            · exact Or.inl (Or.inr (by simp only [m, Range.contains, Range.endPos] at *; omega))
            · exact Or.inr hrestx
        · simp only [Bool.false_eq_true, ↓reduceIte, List.length_append, List.length_cons,
            List.length_nil]; omega
      · -- isolated (both non-empty)
        simp only [hmp, hmn, false_and, ↓reduceIte]
        have hwf_ra : FreeWellFormed used (r :: n :: rest) :=
          ⟨hr_pos, by omega, hwf_a⟩
        have hwf_all : FreeWellFormed used (before ++ [r] ++ (n :: rest)) := by
          rw [List.append_assoc, List.singleton_append]
          exact FreeWellFormed.of_append hwf_b hwf_ra (fun q hq y hy => by
            cases hy with
            | head =>
              rw [hbsp, List.mem_append] at hq
              rcases hq with hd | hs
              · have := hbd_lt q hd; simp only [Range.endPos] at *; omega
              · simp only [List.mem_singleton] at hs; subst hs; omega
            | tail _ hmem =>
              exact hsep_ba q hq y hmem)
        refine ⟨hwf_all, ?_, ?_, ?_⟩
        · simp only [sumLen_append, sumLen_cons, sumLen_nil, Nat.add_zero]; omega
        · intro x
          simp only [listContains_append, listContains_cons, listContains_nil, or_false]
          constructor
          · rintro ((hb | hr') | ha')
            · exact Or.inr (Or.inl hb)
            · exact Or.inl hr'
            · exact Or.inr (Or.inr ha')
          · rintro (hr' | hb | ha')
            · exact Or.inl (Or.inr hr')
            · exact Or.inl (Or.inl hb)
            · exact Or.inr ha'
        · simp only [List.length_append, List.length_cons, List.length_nil]; omega

/-- Specification of `insertOrMerge` for freeing an interior range `r` disjoint from `fs`. -/
theorem insertOrMerge_spec {used : Nat} {fs : List Range} {r : Range}
    (hwf : FreeWellFormed used fs)
    (hr_pos : r.len > 0) (hr_lt : r.endPos < used)
    (hr_disj : ∀ f ∈ fs, r.disjoint f) :
    let (fs', isolated) := insertOrMerge fs r
    FreeWellFormed used fs' ∧
    sumLen fs' = sumLen fs + r.len ∧
    (∀ x, ListContains fs' x ↔ r.contains x ∨ ListContains fs x) ∧
    (if isolated then fs'.length = fs.length + 1 else fs'.length ≤ fs.length) := by
  unfold insertOrMerge
  dsimp only []
  let idx := findInsertIndex fs r.offset
  have hba : fs.take idx ++ fs.drop idx = fs := List.take_append_drop idx fs
  have hwf_ba : FreeWellFormed used (fs.take idx ++ fs.drop idx) := by rw [hba]; exact hwf
  have hwf_a : FreeWellFormed used (fs.drop idx) := FreeWellFormed.append_right hwf_ba
  obtain ⟨_, hbefore_lt, hafter_ge⟩ := findInsertIndex_spec fs r.offset
  have hb_le : ∀ p ∈ fs.take idx, p.endPos ≤ r.offset := by
    intro p hp
    have hlt := hbefore_lt p hp
    have hd := hr_disj p (hba ▸ List.mem_append_left _ hp)
    simp only [Range.disjoint, Range.endPos] at hd ⊢; omega
  have ha_ge : ∀ n ∈ fs.drop idx, r.endPos ≤ n.offset := by
    intro n hn
    cases ha : fs.drop idx with
    | nil => rw [ha] at hn; cases hn
    | cons a1 as =>
      have ha1_ge : r.offset ≤ a1.offset := hafter_ge a1 as ha
      rw [ha] at hn
      have hnl : n.len > 0 := (FreeWellFormed.mem_bounds (ha ▸ hwf_a) n hn).1
      have hn_ge : r.offset ≤ n.offset := by
        cases hn with
        | head => exact ha1_ge
        | tail _ hmem =>
          have h1n := FreeWellFormed.head_lt_tail (ha ▸ hwf_a) n hmem
          have ha1l := (FreeWellFormed.mem_bounds (ha ▸ hwf_a) a1 (List.Mem.head _)).1
          simp only [Range.endPos] at *; omega
      have hd := hr_disj n (hba ▸ List.mem_append_right _ (ha ▸ hn))
      simp only [Range.disjoint, Range.endPos] at hd ⊢; omega
  have hsp := insertOrMergeSplit_spec hwf_ba hr_pos hr_lt hb_le ha_ge
  simpa only [hba] using hsp

/--
Full preservation theorem for `HugePageCache.free`:
- Preserves `Valid`
- `collapseTail` executes **at most 1 pop** (and 0 pops on interior frees)
- `free_ranges.length` increases by at most 1 (and ONLY when `isolated = true`).
-/
theorem freeWithInfo_valid {s : State} (hv : Valid s) {r : Range} (hr : r ∈ s.live) :
    let (s', isolated, steps) := freeWithInfo s r
    Valid s' ∧
    steps ≤ 1 ∧
    (r.endPos < s.used → steps = 0) ∧
    s'.outstanding = s.outstanding - 1 ∧
    s'.free_cap = s.free_cap ∧
    (if isolated then s'.free_ranges.length = s.free_ranges.length + 1
     else s'.free_ranges.length ≤ s.free_ranges.length) := by
  have hrb := hv.live_wf.1 r hr
  have hr_pos : r.len > 0 := hrb.1
  have hr_ne0 : r.len ≠ 0 := by omega
  have hr_disj_free : ∀ f ∈ s.free_ranges, r.disjoint f := fun f hf =>
    disjoint_of_not_overlap hr_pos (FreeWellFormed.mem_bounds hv.free_wf f hf).1
      (fun x hrx hfx => hv.disjoint_fl x ⟨f, hf, hfx⟩ ⟨r, hr, hrx⟩)
  have hsum_erase : sumLen s.live = r.len + sumLen (s.live.erase r) := sumLen_erase hr
  have hlen_erase : (s.live.erase r).length = s.live.length - 1 := List.length_erase_of_mem hr
  have hlive_erase_iff : ∀ x, ListContains (s.live.erase r) x ↔ ListContains s.live x ∧ ¬ r.contains x := by
    intro x
    constructor
    · rintro ⟨q, hq, hqx⟩
      have hqm : q ∈ s.live := List.mem_of_mem_erase hq
      have hqr : q ≠ r := fun heq =>
        PairwiseDisjoint.not_mem_erase_nonEmpty hv.live_wf.2 hr_pos (heq ▸ hq)
      refine ⟨⟨q, hqm, hqx⟩, fun hrx => ?_⟩
      have hd : q.disjoint r := PairwiseDisjoint.disjoint_of_mem_ne hv.live_wf.2 hqm hr hqr
      exact Range.disjoint_not_both hd hqx hrx
    · rintro ⟨⟨q, hqm, hqx⟩, hnrx⟩
      have hqr : q ≠ r := fun heq => hnrx (heq ▸ hqx)
      exact ⟨q, PairwiseDisjoint.mem_erase_of_disjoint hv.live_wf.2 hr hqm hqr, hqx⟩
  unfold freeWithInfo
  simp only [hr_ne0, ↓reduceIte]
  by_cases htail : r.endPos = s.used
  · -- Tail path (`r.endPos = s.used`)
    simp only [htail, ↓reduceIte]
    have hfb_le : ∀ f ∈ s.free_ranges, f.endPos ≤ r.offset := by
      intro f hf
      have hd := hr_disj_free f hf
      have hfb := (FreeWellFormed.mem_bounds hv.free_wf f hf).2
      simp only [Range.disjoint, Range.endPos] at *; omega
    have hct_spec := collapseTail_spec hv.free_wf hfb_le
    revert hct_spec
    generalize collapseTail r.offset s.free_ranges = ct
    rcases ct with ⟨u', fs', steps⟩
    rintro ⟨hsteps, hu'_le, hwf', hsum_ct, hcov_below, hcov_gap, hlen_le⟩
    dsimp only []
    refine ⟨?_, hsteps, (fun hlt => by omega), trivial, trivial, hlen_le⟩
    refine ⟨by dsimp only []; have := hv.used_le_cap; simp only [Range.endPos] at htail; omega,
      hwf', ?_, ?_, ?_, ?_, ?_, ?_⟩
    · refine ⟨?_, PairwiseDisjoint.erase_preserved hv.live_wf.2⟩
      intro q hq
      have hqm := List.mem_of_mem_erase hq
      have hqb := hv.live_wf.1 q hqm
      refine ⟨hqb.1, ?_⟩
      by_cases hle_u' : q.endPos ≤ u'
      · exact hle_u'
      · exfalso
        have hlast_in_q : q.contains (q.endPos - 1) := by
          simp only [Range.contains, Range.endPos]; omega
        have hlast_in_erased : ListContains (s.live.erase r) (q.endPos - 1) := ⟨q, hq, hlast_in_q⟩
        have hnot_r : ¬ r.contains (q.endPos - 1) := ((hlive_erase_iff _).mp hlast_in_erased).2
        by_cases hlt_ro : q.endPos - 1 < r.offset
        · have hfree := hcov_gap (q.endPos - 1) (by omega) hlt_ro
          exact hv.disjoint_fl (q.endPos - 1) hfree ⟨q, hqm, hlast_in_q⟩
        · apply hnot_r
          simp only [Range.contains, Range.endPos] at *; omega
    · intro x hfx hlx
      have hxlt : x < u' := by
        rcases hfx with ⟨f, hf, hfc⟩
        have := (FreeWellFormed.mem_bounds hwf' f hf).2
        simp only [Range.contains] at hfc; omega
      have hfx_old : ListContains s.free_ranges x := (hcov_below x hxlt).mp hfx
      have hlx_old : ListContains s.live x := ((hlive_erase_iff x).mp hlx).1
      exact hv.disjoint_fl x hfx_old hlx_old
    · intro x hx
      dsimp only [] at hx
      have hx_old : x < s.used := by simp only [Range.endPos] at htail; omega
      rcases hv.cover x hx_old with hfx | hlx
      · exact Or.inl ((hcov_below x hx).mpr hfx)
      · refine Or.inr ((hlive_erase_iff x).mpr ⟨hlx, ?_⟩)
        simp only [Range.contains]; omega
    · simp [hv.outstanding_eq, hlen_erase]
    · dsimp only []; rw [hv.in_use_eq]; omega
    · have hb := hv.byte_sum
      dsimp only []
      rw [hv.in_use_eq] at hb ⊢
      simp only [Range.endPos] at htail; omega
  · -- Interior path (`r.endPos < s.used`)
    simp only [htail, ↓reduceIte]
    have hrend_lt : r.endPos < s.used := by have hle := hrb.2; omega
    have him_spec := insertOrMerge_spec hv.free_wf hr_pos hrend_lt hr_disj_free
    revert him_spec
    generalize insertOrMerge s.free_ranges r = im
    rcases im with ⟨fsMerged, isolated⟩
    rintro ⟨hwf_m, hsum_m, hcov_m, hlen_m⟩
    have hct0 : collapseTail s.used fsMerged = (s.used, fsMerged, 0) :=
      collapseTail_zero_pops (fun f hf => (FreeWellFormed.mem_bounds hwf_m f hf).2)
    rw [hct0]
    dsimp only []
    refine ⟨?_, Nat.zero_le _, (fun _ => rfl), trivial, trivial, hlen_m⟩
    refine ⟨hv.used_le_cap, hwf_m, ?_, ?_, ?_, ?_, ?_, ?_⟩
    · refine ⟨fun q hq => hv.live_wf.1 q (List.mem_of_mem_erase hq),
        PairwiseDisjoint.erase_preserved hv.live_wf.2⟩
    · intro x hfx hlx
      rcases (hlive_erase_iff x).mp hlx with ⟨hlx_old, hnrx⟩
      rcases (hcov_m x).mp hfx with hrx | hfx_old
      · exact hnrx hrx
      · exact hv.disjoint_fl x hfx_old hlx_old
    · intro x hx
      rcases hv.cover x hx with hfx | hlx
      · exact Or.inl ((hcov_m x).mpr (Or.inr hfx))
      · by_cases hrx : r.contains x
        · exact Or.inl ((hcov_m x).mpr (Or.inl hrx))
        · exact Or.inr ((hlive_erase_iff x).mpr ⟨hlx, hrx⟩)
    · simp [hv.outstanding_eq, hlen_erase]
    · dsimp only []; rw [hv.in_use_eq]; omega
    · have hb := hv.byte_sum
      dsimp only []
      rw [hv.in_use_eq] at hb ⊢
      omega

theorem free_valid {s : State} (hv : Valid s) {r : Range} (hr : r ∈ s.live) :
    Valid (free s r) :=
  (freeWithInfo_valid hv hr).1

-- ============================================================================
-- (d) Infallible `free()` & Tightest Capacity Bound (Zero Unproved Premises!)
-- ============================================================================

/-- Zig's `alloc` (`ensureUnusedCapacity(outstanding + 1)`) preserves `CapInvZig`. -/
theorem alloc_preserves_capInvZig {s : State} (hv : Valid s) (hc : CapInvZig s) (size : Nat) :
    CapInvZig (alloc s size).1 := by
  unfold alloc allocWith CapInvZig zigReserve at *
  by_cases hz : size = 0
  · simp [hz, hc]
  · simp only [hz, ↓reduceIte]
    by_cases hbig : size > s.capacity
    · simp [hbig, hc]
    · simp only [hbig, ↓reduceIte]
      have hpos : size > 0 := by omega
      cases hfr : allocFromFreeRange s.free_ranges size with
      | some p =>
        rcases p with ⟨off, fs'⟩
        obtain ⟨_, _, _, hlen, _, _, _⟩ := allocFromFreeRange_spec hpos hv.free_wf hfr
        dsimp only []
        rcases hlen with h1 | h2 <;> omega
      | none =>
        dsimp only []
        by_cases hroom : size > s.capacity - s.used <;> simp [hroom] <;> omega

/--
**Infallible `free()` under Zig's reservation**:
`insertAssumeCapacity` NEVER exceeds `free_cap`, and `CapInvZig` is preserved!
-/
theorem free_infallible_zig {s : State} (hv : Valid s) (hc : CapInvZig s) {r : Range} (hr : r ∈ s.live) :
    let (s', isolated, _) := freeWithInfo s r
    (isolated = true → s.free_ranges.length + 1 ≤ s.free_cap) ∧
    s'.free_ranges.length ≤ s'.free_cap ∧
    CapInvZig s' := by
  have hinfo := freeWithInfo_valid hv hr
  have hout_pos : s.outstanding ≥ 1 := by
    rw [hv.outstanding_eq]; exact List.length_pos_of_mem hr
  revert hinfo
  generalize freeWithInfo s r = res
  rcases res with ⟨s', isolated, steps⟩
  rintro ⟨_, _, _, hout', hcap', hlen⟩
  unfold CapInvZig at *
  cases isolated
  · simp only [Bool.false_eq_true, ↓reduceIte] at hlen
    exact ⟨(fun h => by cases h), by omega, by omega⟩
  · simp only [↓reduceIte] at hlen
    exact ⟨fun _ => by omega, by omega, by omega⟩

/-- `allocTight` (`ensureTotalCapacity((n + o + 1) / 2)`) preserves `CapInvTight`. -/
theorem allocTight_preserves_capInvTight {s : State} (hv : Valid s) (hc : CapInvTight s) (size : Nat) :
    CapInvTight (allocTight s size).1 := by
  unfold allocTight allocWith CapInvTight tightReserve at *
  by_cases hz : size = 0
  · simp [hz, hc]
  · simp only [hz, ↓reduceIte]
    by_cases hbig : size > s.capacity
    · simp [hbig, hc]
    · simp only [hbig, ↓reduceIte]
      have hpos : size > 0 := by omega
      cases hfr : allocFromFreeRange s.free_ranges size with
      | some p =>
        rcases p with ⟨off, fs'⟩
        obtain ⟨_, _, _, hlen, _, _, _⟩ := allocFromFreeRange_spec hpos hv.free_wf hfr
        dsimp only []
        rcases hlen with h1 | h2 <;> omega
      | none =>
        dsimp only []
        by_cases hroom : size > s.capacity - s.used <;> simp [hroom] <;> omega

/--
**Infallible `free()` under the tightest capacity bound `(n + o + 1) / 2`**:
Directly deduces `n + 1 ≤ free_cap` on isolated free from our Pigeonhole Theorem
`free_ranges_le_outstanding` applied to the post-state — ZERO unproved premises!
-/
theorem free_infallible_tight {s : State} (hv : Valid s) (hc : CapInvTight s)
    {r : Range} (hr : r ∈ s.live) :
    let (s', isolated, _) := freeWithInfo s r
    (isolated = true → s.free_ranges.length + 1 ≤ s.free_cap) ∧
    s'.free_ranges.length ≤ s'.free_cap ∧
    CapInvTight s' := by
  have hinfo := freeWithInfo_valid hv hr
  have hout_pos : s.outstanding ≥ 1 := by
    rw [hv.outstanding_eq]; exact List.length_pos_of_mem hr
  revert hinfo
  generalize freeWithInfo s r = res
  rcases res with ⟨s', isolated, steps⟩
  rintro ⟨hv', _, _, hout', hcap', hlen⟩
  -- THE KEY STEP: Pigeonhole theorem on the post-state gives `n' ≤ o'`!
  have hpigeon : s'.free_ranges.length ≤ s'.outstanding := free_ranges_le_outstanding hv'
  unfold CapInvTight at *
  cases isolated
  · simp only [Bool.false_eq_true, ↓reduceIte] at hlen
    exact ⟨(fun h => by cases h), by omega, by omega⟩
  · simp only [↓reduceIte] at hlen
    -- Since `n' = n + 1`, `o' = o - 1`, and `n' ≤ o'`, we have `2 * (n + 1) ≤ n + o`,
    -- hence `n + 1 ≤ (n + o) / 2 ≤ free_cap`!
    exact ⟨fun _ => by omega, by omega, by omega⟩

/--
**Tightness Witness**: Weakening the total-capacity reservation by even 1 —
to `(n + o) / 2` — causes `insertAssumeCapacity` to overflow on a 3-step trace
(`alloc 1`, `alloc 1`, `free [0,1)`).
-/
theorem weak_reserve_overflows :
    let weakReserve := fun (s : State) => (s.free_ranges.length + s.outstanding) / 2
    let s0 := init 10
    let (s1, r1) := allocWith weakReserve s0 1
    let (s2, _) := allocWith weakReserve s1 1
    let (s3, isolated, _) := freeWithInfo s2 { offset := 0, len := 1 }
    r1 = some { offset := 0, len := 1 } ∧
    isolated = true ∧
    s3.free_ranges.length > s3.free_cap := by
  decide

-- ============================================================================
-- (e) Non-Vacuity Bug Witnesses
-- ============================================================================

/-- Buggy `free` that omits `collapseTail` on the tail path. -/
def freeNoCollapseTail (s : State) (r : Range) : State :=
  if r.len = 0 then s
  else if r.endPos = s.used then
    { s with
        used := r.offset
        outstanding := s.outstanding - 1
        in_use := s.in_use - r.len
        live := s.live.erase r }
  else
    free s r

/--
**Bug Witness 1 (missing `collapseTail`)**:
`alloc 1; alloc 1; free [0,1); freeNoCollapseTail [1,2)` leaves a stale hole
`[0,1)` with `0` live allocations, violating `free_ranges.length ≤ live.length`!
-/
theorem bug_witness_no_collapseTail :
    let s0 := init 10
    let (s1, _) := alloc s0 1
    let (s2, _) := alloc s1 1
    let s3 := free s2 { offset := 0, len := 1 }
    let s4 := freeNoCollapseTail s3 { offset := 1, len := 1 }
    s4.free_ranges.length = 1 ∧ s4.live.length = 0 ∧ s4.free_ranges.length > s4.live.length := by
  decide

/-- Buggy `free` that inserts without coalescing adjacent free ranges. -/
def freeNoCoalesce (s : State) (r : Range) : State :=
  if r.len = 0 then s
  else if r.endPos = s.used then
    free s r
  else
    let idx := findInsertIndex s.free_ranges r.offset
    let fs' := s.free_ranges.take idx ++ [r] ++ s.free_ranges.drop idx
    { s with
        outstanding := s.outstanding - 1
        in_use := s.in_use - r.len
        free_ranges := fs'
        live := s.live.erase r }

/--
**Bug Witness 2 (missing coalescing)**:
`alloc 1; alloc 1; alloc 1; free [0,1); freeNoCoalesce [1,2)` leaves two adjacent
holes `[0,1), [1,2)` with only 1 live allocation `[2,3)`, violating
`free_ranges.length ≤ live.length`!
-/
theorem bug_witness_no_coalesce :
    let s0 := init 10
    let (s1, _) := alloc s0 1
    let (s2, _) := alloc s1 1
    let (s3, _) := alloc s2 1
    let s4 := free s3 { offset := 0, len := 1 }
    let s5 := freeNoCoalesce s4 { offset := 1, len := 1 }
    s5.free_ranges.length = 2 ∧ s5.live.length = 1 ∧ s5.free_ranges.length > s5.live.length := by
  decide

end Varuna.HugePageCache
