-- @provenance: commit=c932d447 files=[src/io/downloading_piece.zig] symbols=[DownloadPool, takePayload, releasePayload, trim, clearPayloads]

/-!
# Formal Verification of `DownloadPool` (`src/io/downloading_piece.zig`)

Unbounded, kernel-checked proofs over arbitrary `N : Nat` payload slots and
`B : Nat` size bins, replacing `formal/z3/proof2_download_pool_and_blocks.py`'s
`next[]`-free abstraction and `M=4, B=2, STEPS=8` BMC:

1. **Real intrusive linked-list graph model**:
   Models the exact `next : Fin N → Option (Fin N)` pointer array,
   `bins : Fin B → Bin N` (`head`, `count`, `low`), `unused : Option (Fin N)`,
   `payload_count`, and `retained_bytes`, with an inductive `Chain` predicate
   enforcing finite acyclic chains of exact length `count`, pairwise disjoint
   across `unused` and every bin, whose union is the exact prefix
   `{ i : Fin N | i.val < payload_count + unused_len }`.
2. **Full operations & loops**:
   Proves `init`, `releasePayload` (both `unused = none` fresh-slot path and
   `unused = some i` recycled-slot path — never colliding with any in-use slot),
   `takePayload` (popping from `bin b`, pushing onto `unused`, updating
   `low := min low (count - 1)`), `trim` (actual loop popping `low` items from
   every bin, proving `.?` never fails), and `clearPayloads` (actual loop
   draining every bin and resetting `unused := none`) preserve the full
   intrusive linked-list invariant.
3. **Non-vacuity bug witness**:
   Concrete reachable trace showing that reusing `payload_count` when
   `unused ≠ none` collides with a live in-use slot in another bin.
-/

namespace Varuna.DownloadPool

/-- Functional point update on `Fin K → α`. -/
def fupdate {K : Nat} {α : Type} (f : Fin K → α) (k : Fin K) (v : α) : Fin K → α :=
  fun x => if x = k then v else f x

@[simp] theorem fupdate_same {K : Nat} {α : Type} (f : Fin K → α) (k : Fin K) (v : α) :
    fupdate f k v k = v := by
  simp [fupdate]

@[simp] theorem fupdate_ne {K : Nat} {α : Type} (f : Fin K → α) {k x : Fin K} (v : α)
    (h : x ≠ k) : fupdate f k v x = f x := by
  simp [fupdate, h]

/-- Sum of `f : Fin B → Nat` over all `b : Fin B`. -/
def sumFin {B : Nat} (f : Fin B → Nat) : Nat :=
  (List.finRange B).foldr (fun b acc => f b + acc) 0

private theorem sumList_zero {α : Type} (xs : List α) :
    xs.foldr (fun _ acc => 0 + acc) 0 = 0 := by
  induction xs with
  | nil => rfl
  | cons _ rest ih => rw [List.foldr_cons, ih]

private theorem nodup_finRange (B : Nat) : (List.finRange B).Nodup := by
  rw [List.Nodup, List.pairwise_iff_getElem]
  intro i j hi hj hij heq
  simp only [List.getElem_finRange] at heq
  have : i = j := congrArg Fin.val heq
  omega

theorem sumFin_zero (B : Nat) : sumFin (fun (_ : Fin B) => 0) = 0 :=
  sumList_zero (List.finRange B)

private theorem sumList_fupdate {B : Nat} :
    ∀ (xs : List (Fin B)) (f : Fin B → Nat) (b : Fin B) (v : Nat),
      xs.Nodup → b ∈ xs →
      xs.foldr (fun x acc => fupdate f b v x + acc) 0 + f b =
      xs.foldr (fun x acc => f x + acc) 0 + v
  | [], _, _, _, _, hmem => by cases hmem
  | x :: rest, f, b, v, hnd, hmem => by
    have hx_not_rest : x ∉ rest := (List.nodup_cons.mp hnd).1
    have hnd_rest : rest.Nodup := (List.nodup_cons.mp hnd).2
    cases hmem with
    | head =>
      have hrest_eq : rest.foldr (fun y acc => fupdate f x v y + acc) 0 =
          rest.foldr (fun y acc => f y + acc) 0 := by
        clear hnd hnd_rest
        induction rest with
        | nil => rfl
        | cons y ys ih =>
          have hxy : y ≠ x := fun h => hx_not_rest (h ▸ List.Mem.head _)
          have hxn : x ∉ ys := fun h => hx_not_rest (List.Mem.tail _ h)
          simp only [List.foldr_cons, fupdate_ne _ _ hxy, ih hxn]
      simp only [List.foldr_cons, fupdate_same, hrest_eq]
      omega
    | tail _ hmem_rest =>
      have hxb : x ≠ b := fun h => hx_not_rest (h ▸ hmem_rest)
      have ih := sumList_fupdate rest f b v hnd_rest hmem_rest
      simp only [List.foldr_cons, fupdate_ne _ _ hxb]
      omega

theorem sumFin_fupdate {B : Nat} (f : Fin B → Nat) (b : Fin B) (v : Nat) :
    sumFin (fupdate f b v) + f b = sumFin f + v :=
  sumList_fupdate (List.finRange B) f b v (nodup_finRange B) (List.mem_finRange b)

private theorem sumList_ge_mem {α : Type} :
    ∀ (xs : List α) (f : α → Nat) {a : α}, a ∈ xs → f a ≤ xs.foldr (fun x acc => f x + acc) 0
  | [], _, _, h => by cases h
  | x :: rest, f, a, h => by
    simp only [List.foldr_cons]
    cases h with
    | head => omega
    | tail _ hmem =>
      have ih := sumList_ge_mem rest f hmem
      omega

theorem sumFin_ge {B : Nat} (f : Fin B → Nat) (b : Fin B) : f b ≤ sumFin f :=
  sumList_ge_mem (List.finRange B) f (List.mem_finRange b)

theorem sumFin_congr {B : Nat} {f g : Fin B → Nat} (h : ∀ b, f b = g b) :
    sumFin f = sumFin g := by
  unfold sumFin
  have hfn : (fun b acc => f b + acc) = (fun b acc => g b + acc) := by
    funext b acc; rw [h b]
  rw [hfn]

private theorem sumList_eq_zero_iff {α : Type} :
    ∀ (xs : List α) (f : α → Nat),
      xs.foldr (fun x acc => f x + acc) 0 = 0 ↔ ∀ x ∈ xs, f x = 0
  | [], _ => by simp
  | x :: rest, f => by
    simp only [List.foldr_cons]
    constructor
    · intro h y hy
      cases hy with
      | head => omega
      | tail _ hmem => exact (sumList_eq_zero_iff rest f).mp (by omega) y hmem
    · intro hall
      have hx := hall x (List.Mem.head _)
      have hrest := (sumList_eq_zero_iff rest f).mpr (fun y hy => hall y (List.Mem.tail _ hy))
      omega

theorem sumFin_eq_zero_iff {B : Nat} (f : Fin B → Nat) :
    sumFin f = 0 ↔ ∀ b : Fin B, f b = 0 := by
  rw [sumFin, sumList_eq_zero_iff]
  exact ⟨fun h b => h b (List.mem_finRange b), fun h b _ => h b⟩

-- ============================================================================
-- (a) Real Intrusive Linked-List Graph Model
-- ============================================================================

/-- Finite acyclic chain starting at `head` through pointer array `next`. -/
inductive Chain {N : Nat} (next : Fin N → Option (Fin N)) :
    Option (Fin N) → List (Fin N) → Prop where
  | nil : Chain next none []
  | cons {i : Fin N} {xs : List (Fin N)} :
      i ∉ xs →
      Chain next (next i) xs →
      Chain next (some i) (i :: xs)

theorem Chain.nodup {N : Nat} {next : Fin N → Option (Fin N)}
    {h : Option (Fin N)} {xs : List (Fin N)} (hc : Chain next h xs) : xs.Nodup := by
  induction hc with
  | nil => simp
  | cons hnotin _ ih => exact List.nodup_cons.mpr ⟨hnotin, ih⟩

theorem Chain.det {N : Nat} {next : Fin N → Option (Fin N)}
    {h : Option (Fin N)} {xs ys : List (Fin N)}
    (hx : Chain next h xs) (hy : Chain next h ys) : xs = ys := by
  induction hx generalizing ys with
  | nil => cases hy; rfl
  | cons _ _ ih =>
    cases hy with
    | cons _ hys => exact congrArg (_ :: ·) (ih hys)

theorem Chain.head_none_iff {N : Nat} {next : Fin N → Option (Fin N)}
    {h : Option (Fin N)} {xs : List (Fin N)} (hc : Chain next h xs) :
    h = none ↔ xs = [] := by
  cases hc <;> simp

/-- **Frame Lemma**: updating `next` at a slot `j ∉ xs` preserves `Chain next h xs`. -/
theorem Chain.frame {N : Nat} {next : Fin N → Option (Fin N)}
    {h : Option (Fin N)} {xs : List (Fin N)}
    (hc : Chain next h xs) {j : Fin N} (v : Option (Fin N)) (hj : j ∉ xs) :
    Chain (fupdate next j v) h xs := by
  induction hc with
  | nil => exact Chain.nil
  | cons hnotin htail ih =>
    rename_i i rest
    have hij : i ≠ j := fun heq => hj (heq ▸ List.Mem.head _)
    have hjrest : j ∉ rest := fun hm => hj (List.Mem.tail _ hm)
    refine Chain.cons hnotin ?_
    rw [fupdate_ne next v hij]
    exact ih hjrest

/-- **Push Lemma**: prepending `i ∉ xs` onto chain `h` with `next[i] := h`. -/
theorem Chain.push {N : Nat} {next : Fin N → Option (Fin N)}
    {h : Option (Fin N)} {xs : List (Fin N)}
    (hc : Chain next h xs) {i : Fin N} (hi : i ∉ xs) :
    Chain (fupdate next i h) (some i) (i :: xs) := by
  refine Chain.cons hi ?_
  rw [fupdate_same]
  exact Chain.frame hc h hi

/-- **Pop Lemma**: extracting the head and tail of a non-empty chain. -/
theorem Chain.pop {N : Nat} {next : Fin N → Option (Fin N)}
    {i : Fin N} {xs : List (Fin N)} (hc : Chain next (some i) xs) :
    ∃ tail, xs = i :: tail ∧ i ∉ tail ∧ Chain next (next i) tail := by
  cases hc with
  | cons hnotin htail => exact ⟨_, rfl, hnotin, htail⟩

/-- Single size-class bin in `DownloadPool` (`src/io/downloading_piece.zig:330-334`). -/
structure Bin (N : Nat) where
  head : Option (Fin N)
  count : Nat
  low : Nat
  deriving DecidableEq, Repr

/-- Exact intrusive linked-list model of `DownloadPool` for arbitrary `N` slots and `B` bins. -/
structure Pool (N B : Nat) where
  next : Fin N → Option (Fin N)
  bins : Fin B → Bin N
  unused : Option (Fin N)
  payload_count : Nat
  retained_bytes : Nat

/--
Full intrusive linked-list witness invariant of `DownloadPool`:
- `unused` and every `bins b` form finite acyclic `Chain`s in `p.next`
- `bins[b].count` is the exact chain length, and `bins[b].low ≤ bins[b].count`
- all chains (all bins and `unused`) are pairwise disjoint
- `payload_count = ∑ b, bins[b].count`, `retained_bytes = ∑ b, bins[b].count * sizes b ≤ limit`
- the union of all chains equals the exact prefix `{ i : Fin N | i.val < payload_count + unusedList.length }`.
-/
structure ValidWitness {N B : Nat} (sizes : Fin B → Nat) (limit : Nat) (p : Pool N B)
    (binList : Fin B → List (Fin N)) (unusedList : List (Fin N)) : Prop where
  unused_chain : Chain p.next p.unused unusedList
  bin_chain : ∀ b : Fin B, Chain p.next (p.bins b).head (binList b)
  bin_count_eq : ∀ b : Fin B, (p.bins b).count = (binList b).length
  bin_low_le : ∀ b : Fin B, (p.bins b).low ≤ (p.bins b).count
  disjoint_bin_unused : ∀ (b : Fin B) (i : Fin N), i ∈ binList b → i ∉ unusedList
  disjoint_bins : ∀ (b1 b2 : Fin B), b1 ≠ b2 → ∀ (i : Fin N), i ∈ binList b1 → i ∉ binList b2
  payload_count_eq : p.payload_count = sumFin (fun b => (p.bins b).count)
  retained_bytes_eq : p.retained_bytes = sumFin (fun b => (p.bins b).count * sizes b)
  retained_le_limit : p.retained_bytes ≤ limit
  prefix_cover : ∀ i : Fin N,
    ((∃ b : Fin B, i ∈ binList b) ∨ i ∈ unusedList) ↔ i.val < p.payload_count + unusedList.length
  total_le_N : p.payload_count + unusedList.length ≤ N

def Valid {N B : Nat} (sizes : Fin B → Nat) (limit : Nat) (p : Pool N B) : Prop :=
  ∃ binList unusedList, ValidWitness sizes limit p binList unusedList

/-- Helper: pigeonhole on lists of `Fin N` proves `payload_count + unusedList.length ≤ N`
from chain acyclicity and pairwise disjointness alone. -/
private theorem fin_length_le_of_nodup_subset {N : Nat} :
    ∀ (a b : List (Fin N)), a.Nodup → (∀ x ∈ a, x ∈ b) → a.length ≤ b.length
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
    have ih := fin_length_le_of_nodup_subset xs (b.erase x) hnd_xs hsub'
    have herase : (b.erase x).length + 1 = b.length := by
      have h1 := List.length_erase_of_mem hxb
      have hpos : 0 < b.length := List.length_pos_of_mem hxb
      omega
    simp only [List.length_cons]
    omega

private theorem flatMap_nodup_of_disjoint {N B : Nat}
    (f : Fin B → List (Fin N))
    (hnd_each : ∀ b, (f b).Nodup)
    (hdisj : ∀ b1 b2, b1 ≠ b2 → ∀ i, i ∈ f b1 → i ∉ f b2) :
    ∀ (bs : List (Fin B)), bs.Nodup →
      (bs.flatMap f).Nodup ∧
      (bs.flatMap f).length = bs.foldr (fun b acc => (f b).length + acc) 0
  | [], _ => by simp
  | b :: rest, hnd => by
    have hb_not_rest : b ∉ rest := (List.nodup_cons.mp hnd).1
    have hnd_rest : rest.Nodup := (List.nodup_cons.mp hnd).2
    obtain ⟨hnd_fm, hlen_fm⟩ := flatMap_nodup_of_disjoint f hnd_each hdisj rest hnd_rest
    rw [List.flatMap_cons, List.nodup_append]
    refine ⟨⟨hnd_each b, hnd_fm, ?_⟩, ?_⟩
    · intro i hi j hj heq
      subst heq
      rw [List.mem_flatMap] at hj
      rcases hj with ⟨b2, hb2, hib2⟩
      have hne : b ≠ b2 := fun h => hb_not_rest (h ▸ hb2)
      exact hdisj b b2 hne i hi hib2
    · simp only [List.length_append, List.foldr_cons, hlen_fm]

/-- `total_le_N` is in fact a theorem of chain acyclicity + pairwise disjointness! -/
theorem total_slots_le_N {N B : Nat} {p : Pool N B}
    {binList : Fin B → List (Fin N)} {unusedList : List (Fin N)}
    (huc : Chain p.next p.unused unusedList)
    (hbc : ∀ b, Chain p.next (p.bins b).head (binList b))
    (hcnt : ∀ b, (p.bins b).count = (binList b).length)
    (hdu : ∀ b i, i ∈ binList b → i ∉ unusedList)
    (hdb : ∀ b1 b2, b1 ≠ b2 → ∀ i, i ∈ binList b1 → i ∉ binList b2)
    (hpc : p.payload_count = sumFin (fun b => (p.bins b).count)) :
    p.payload_count + unusedList.length ≤ N := by
  let allBins := (List.finRange B).flatMap binList
  obtain ⟨hnd_bins, hlen_bins⟩ := flatMap_nodup_of_disjoint binList
    (fun b => (hbc b).nodup) hdb (List.finRange B) (nodup_finRange B)
  have hnd_all : (allBins ++ unusedList).Nodup := by
    rw [List.nodup_append]
    refine ⟨hnd_bins, huc.nodup, ?_⟩
    intro i hi j hj heq
    subst heq
    rw [List.mem_flatMap] at hi
    rcases hi with ⟨b, _, hib⟩
    exact hdu b i hib hj
  have hle := fin_length_le_of_nodup_subset (allBins ++ unusedList) (List.finRange N)
    hnd_all (fun x _ => List.mem_finRange x)
  have hpc_eq : p.payload_count = allBins.length := by
    rw [hpc, hlen_bins]
    exact sumFin_congr hcnt
  simp only [List.length_append, List.length_finRange] at hle
  omega

-- ============================================================================
-- (b) Exact Models of Operations & Loops
-- ============================================================================

/-- Empty initial `DownloadPool` (`DownloadPool{}`). -/
def init (N B : Nat) : Pool N B :=
  { next := fun _ => none
  , bins := fun _ => { head := none, count := 0, low := 0 }
  , unused := none
  , payload_count := 0
  , retained_bytes := 0 }

/--
Exact model of `DownloadPool.takePayload` (`src/io/downloading_piece.zig:341-353`).
Returns `some (slot, post_pool)` when bin `b` is non-empty, `none` otherwise.
-/
def takePayload {N B : Nat} (sizes : Fin B → Nat) (p : Pool N B) (b : Fin B) :
    Option (Fin N × Pool N B) :=
  match (p.bins b).head with
  | none => none
  | some i =>
    let cur := p.bins b
    let newCount := cur.count - 1
    let newBin : Bin N :=
      { head := p.next i
      , count := newCount
      , low := min cur.low newCount }
    some (i,
      { next := fupdate p.next i p.unused
      , bins := fupdate p.bins b newBin
      , unused := some i
      , payload_count := p.payload_count - 1
      , retained_bytes := p.retained_bytes - sizes b })

/--
Exact model of `DownloadPool.releasePayload` (`src/io/downloading_piece.zig:356-372`),
returning `(post_pool, chosen_slot_if_retained)`.
-/
def releasePayload {N B : Nat} (sizes : Fin B → Nat) (limit : Nat)
    (p : Pool N B) (b : Fin B) : Pool N B × Option (Fin N) :=
  if hlt : p.payload_count < N then
    if p.retained_bytes + sizes b ≤ limit then
      let i : Fin N := match p.unused with
        | none => ⟨p.payload_count, hlt⟩
        | some u => u
      let newUnused : Option (Fin N) := match p.unused with
        | none => none
        | some u => p.next u
      let cur := p.bins b
      let newBin : Bin N :=
        { head := some i
        , count := cur.count + 1
        , low := cur.low }
      ({ next := fupdate p.next i cur.head
       , bins := fupdate p.bins b newBin
       , unused := newUnused
       , payload_count := p.payload_count + 1
       , retained_bytes := p.retained_bytes + sizes b }, some i)
    else
      (p, none)
  else
    (p, none)

/-- Inner loop `for (0..k) |_| allocator.free(self.takePayload(size).?)` of `trim` / `clearPayloads`. -/
def takeN {N B : Nat} (sizes : Fin B → Nat) (b : Fin B) :
    Nat → Pool N B → Option (Pool N B)
  | 0, p => some p
  | k + 1, p =>
    match takePayload sizes p b with
    | none => none
    | some (_, p') => takeN sizes b k p'

/-- One bin iteration of `DownloadPool.trim` (`src/io/downloading_piece.zig:379-384`). -/
def trimBin {N B : Nat} (sizes : Fin B → Nat) (b : Fin B) (p : Pool N B) :
    Option (Pool N B) :=
  match takeN sizes b (p.bins b).low p with
  | none => none
  | some p' =>
    let cur := p'.bins b
    some { p' with bins := fupdate p'.bins b { cur with low := cur.count } }

/-- Exact model of `DownloadPool.trim` (`src/io/downloading_piece.zig:376-385`) across all `B` bins. -/
def trim {N B : Nat} (sizes : Fin B → Nat) (p : Pool N B) : Option (Pool N B) :=
  (List.finRange B).foldlM (fun acc b => trimBin sizes b acc) p

/-- One bin iteration of `DownloadPool.clearPayloads` (`src/io/downloading_piece.zig:388-391`). -/
def clearBin {N B : Nat} (sizes : Fin B → Nat) (b : Fin B) (p : Pool N B) :
    Option (Pool N B) :=
  takeN sizes b (p.bins b).count p

/-- Exact model of `DownloadPool.clearPayloads` (`src/io/downloading_piece.zig:387-394`). -/
def clearPayloads {N B : Nat} (sizes : Fin B → Nat) (p : Pool N B) : Option (Pool N B) :=
  match (List.finRange B).foldlM (fun acc b => clearBin sizes b acc) p with
  | none => none
  | some p' => some { p' with unused := none }

-- ============================================================================
-- Proofs of Invariant Preservation
-- ============================================================================

theorem init_valid (N B : Nat) (sizes : Fin B → Nat) (limit : Nat) :
    Valid sizes limit (init N B) := by
  refine ⟨fun _ => [], [], ?_⟩
  refine ⟨Chain.nil, (fun _ => Chain.nil), (fun _ => rfl), (fun _ => Nat.zero_le _),
    (fun _ _ h => by cases h), (fun _ _ _ _ h => by cases h), ?_, ?_, Nat.zero_le _, ?_, Nat.zero_le _⟩
  · exact (sumFin_zero B).symm
  · have hz : (fun b : Fin B => 0 * sizes b) = (fun _ => 0) := by funext b; simp
    simp only [init, hz]; exact (sumFin_zero B).symm
  · intro i
    simp only [init, List.not_mem_nil, exists_false, or_self, List.length_nil, Nat.add_zero,
      Nat.not_lt_zero]

/--
**`releasePayload` correctness**:
- Whenever `releasePayload` retains a slot `i`, `i` is NOT currently in ANY bin
  (zero in-use collision on BOTH `unused = none` and `unused = some u` paths!)
- Preserves the full intrusive linked-list invariant `Valid`.
-/
theorem releasePayload_valid {N B : Nat} {sizes : Fin B → Nat} {limit : Nat} {p : Pool N B}
    {binList : Fin B → List (Fin N)} {unusedList : List (Fin N)}
    (hw : ValidWitness sizes limit p binList unusedList) (b : Fin B) :
    let (p', chosen) := releasePayload sizes limit p b
    Valid sizes limit p' ∧
    (∀ i, chosen = some i → (∀ b' : Fin B, i ∉ binList b')) := by
  unfold releasePayload
  by_cases hlt : p.payload_count < N
  · simp only [hlt, ↓reduceDIte]
    by_cases hlim : p.retained_bytes + sizes b ≤ limit
    · simp only [hlim, ↓reduceIte]
      cases hun : p.unused with
      | none =>
        -- Fresh-slot path: `unused = none` => `unusedList = []`, `i = ⟨payload_count, hlt⟩`
        have hul_nil : unusedList = [] := (hw.unused_chain.head_none_iff).mp hun
        let i : Fin N := ⟨p.payload_count, hlt⟩
        have hi_not_in_any_bin : ∀ b' : Fin B, i ∉ binList b' := by
          intro b' him
          have hcov := (hw.prefix_cover i).mp (Or.inl ⟨b', him⟩)
          simp only [i, hul_nil, List.length_nil, Nat.add_zero] at hcov
          omega
        let binList' : Fin B → List (Fin N) := fupdate binList b (i :: binList b)
        refine ⟨⟨binList', [], ?_⟩, fun j hj => by cases hj; exact hi_not_in_any_bin⟩
        refine ⟨Chain.nil, ?_, ?_, ?_, ?_, ?_, ?_, ?_, hlim, ?_, ?_⟩
        · -- bin chains
          intro b'
          by_cases hbb : b' = b
          · subst hbb
            simp only [fupdate_same, binList']
            exact Chain.push (hw.bin_chain b') (hi_not_in_any_bin b')
          · simp only [fupdate_ne _ _ hbb, binList']
            exact Chain.frame (hw.bin_chain b') (p.bins b).head (hi_not_in_any_bin b')
        · -- bin counts
          intro b'
          by_cases hbb : b' = b
          · subst hbb; simp [binList', hw.bin_count_eq b']
          · simp [binList', hbb, hw.bin_count_eq b']
        · -- bin low ≤ count
          intro b'
          by_cases hbb : b' = b
          · subst hbb; simp only [fupdate_same]; have := hw.bin_low_le b'; omega
          · simp only [fupdate_ne _ _ hbb]; exact hw.bin_low_le b'
        · -- disjoint bin / unused
          intro _ _ _; simp
        · -- disjoint bins
          intro b1 b2 hne k hk1 hk2
          by_cases h1 : b1 = b
          · subst h1
            have h2 : b2 ≠ b1 := fun h => hne h.symm
            simp only [binList', fupdate_same, fupdate_ne _ _ h2] at hk1 hk2
            cases hk1 with
            | head => exact hi_not_in_any_bin b2 hk2
            | tail _ hm => exact hw.disjoint_bins b1 b2 hne k hm hk2
          · by_cases h2 : b2 = b
            · subst h2
              simp only [binList', fupdate_ne _ _ h1, fupdate_same] at hk1 hk2
              cases hk2 with
              | head => exact hi_not_in_any_bin b1 hk1
              | tail _ hm => exact hw.disjoint_bins b1 b2 hne k hk1 hm
            · simp only [binList', fupdate_ne _ _ h1, fupdate_ne _ _ h2] at hk1 hk2
              exact hw.disjoint_bins b1 b2 hne k hk1 hk2
        · -- payload_count_eq
          dsimp only []
          have hfn : (fun x => (fupdate p.bins b { head := some i, count := (p.bins b).count + 1, low := (p.bins b).low } x).count) =
              fupdate (fun x => (p.bins x).count) b ((p.bins b).count + 1) := by
            funext x; by_cases hxb : x = b <;> simp [hxb]
          rw [hfn]
          have hs := sumFin_fupdate (fun x => (p.bins x).count) b ((p.bins b).count + 1)
          have hpc := hw.payload_count_eq
          omega
        · -- retained_bytes_eq
          dsimp only []
          have hfn : (fun x => (fupdate p.bins b { head := some i, count := (p.bins b).count + 1, low := (p.bins b).low } x).count * sizes x) =
              fupdate (fun x => (p.bins x).count * sizes x) b (((p.bins b).count + 1) * sizes b) := by
            funext x; by_cases hxb : x = b <;> simp [hxb]
          rw [hfn]
          have hs := sumFin_fupdate (fun x => (p.bins x).count * sizes x) b (((p.bins b).count + 1) * sizes b)
          have hrb := hw.retained_bytes_eq
          have hmul : ((p.bins b).count + 1) * sizes b = (p.bins b).count * sizes b + sizes b := by
            rw [Nat.add_mul, Nat.one_mul]
          omega
        · -- prefix_cover
          intro k
          dsimp only []
          simp only [List.not_mem_nil, or_false, List.length_nil, Nat.add_zero]
          constructor
          · rintro ⟨b', hkb'⟩
            by_cases hbb : b' = b
            · subst hbb
              simp only [binList', fupdate_same] at hkb'
              cases hkb' with
              | head => simp only [i]; omega
              | tail _ hm =>
                have hcov := (hw.prefix_cover k).mp (Or.inl ⟨b', hm⟩)
                simp only [hul_nil, List.length_nil, Nat.add_zero] at hcov; omega
            · simp only [binList', fupdate_ne _ _ hbb] at hkb'
              have hcov := (hw.prefix_cover k).mp (Or.inl ⟨b', hkb'⟩)
              simp only [hul_nil, List.length_nil, Nat.add_zero] at hcov; omega
          · intro hklt
            by_cases hkeq : k.val = p.payload_count
            · have hki : k = i := Fin.ext hkeq
              exact ⟨b, by simp [binList', hki]⟩
            · have hkold : k.val < p.payload_count + unusedList.length := by
                simp only [hul_nil, List.length_nil, Nat.add_zero]; omega
              rcases (hw.prefix_cover k).mpr hkold with ⟨b', hkb'⟩ | hku
              · by_cases hbb : b' = b
                · subst hbb; exact ⟨b', by simp [binList', hkb']⟩
                · exact ⟨b', by simp [binList', hbb, hkb']⟩
              · rw [hul_nil] at hku; cases hku
        · -- total_le_N
          simp only [List.length_nil, Nat.add_zero]; omega
      | some u =>
        -- Recycled-slot path: pop `u` from `unused`
        have huc : Chain p.next (some u) unusedList := hun ▸ hw.unused_chain
        obtain ⟨utail, hul_eq, hu_not_utail, hchain_utail⟩ := huc.pop
        have hu_mem : u ∈ unusedList := hul_eq ▸ List.Mem.head _
        have hu_not_in_any_bin : ∀ b' : Fin B, u ∉ binList b' :=
          fun b' him => hw.disjoint_bin_unused b' u him hu_mem
        let binList' : Fin B → List (Fin N) := fupdate binList b (u :: binList b)
        refine ⟨⟨binList', utail, ?_⟩, fun j hj => by cases hj; exact hu_not_in_any_bin⟩
        refine ⟨?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, hlim, ?_, ?_⟩
        · -- unused chain
          exact Chain.frame hchain_utail (p.bins b).head hu_not_utail
        · -- bin chains
          intro b'
          by_cases hbb : b' = b
          · subst hbb
            simp only [fupdate_same, binList']
            exact Chain.push (hw.bin_chain b') (hu_not_in_any_bin b')
          · simp only [fupdate_ne _ _ hbb, binList']
            exact Chain.frame (hw.bin_chain b') (p.bins b).head (hu_not_in_any_bin b')
        · -- bin counts
          intro b'
          by_cases hbb : b' = b
          · subst hbb; simp [binList', hw.bin_count_eq b']
          · simp [binList', hbb, hw.bin_count_eq b']
        · -- bin low ≤ count
          intro b'
          by_cases hbb : b' = b
          · subst hbb; simp only [fupdate_same]; have := hw.bin_low_le b'; omega
          · simp only [fupdate_ne _ _ hbb]; exact hw.bin_low_le b'
        · -- disjoint bin / unused
          intro b' k hkb' hku
          by_cases hbb : b' = b
          · subst hbb
            simp only [binList', fupdate_same] at hkb'
            cases hkb' with
            | head => exact hu_not_utail hku
            | tail _ hm => exact hw.disjoint_bin_unused b' k hm (hul_eq ▸ List.Mem.tail _ hku)
          · simp only [binList', fupdate_ne _ _ hbb] at hkb'
            exact hw.disjoint_bin_unused b' k hkb' (hul_eq ▸ List.Mem.tail _ hku)
        · -- disjoint bins
          intro b1 b2 hne k hk1 hk2
          by_cases h1 : b1 = b
          · subst h1
            have h2 : b2 ≠ b1 := fun h => hne h.symm
            simp only [binList', fupdate_same, fupdate_ne _ _ h2] at hk1 hk2
            cases hk1 with
            | head => exact hu_not_in_any_bin b2 hk2
            | tail _ hm => exact hw.disjoint_bins b1 b2 hne k hm hk2
          · by_cases h2 : b2 = b
            · subst h2
              simp only [binList', fupdate_ne _ _ h1, fupdate_same] at hk1 hk2
              cases hk2 with
              | head => exact hu_not_in_any_bin b1 hk1
              | tail _ hm => exact hw.disjoint_bins b1 b2 hne k hk1 hm
            · simp only [binList', fupdate_ne _ _ h1, fupdate_ne _ _ h2] at hk1 hk2
              exact hw.disjoint_bins b1 b2 hne k hk1 hk2
        · -- payload_count_eq
          dsimp only []
          have hfn : (fun x => (fupdate p.bins b { head := some u, count := (p.bins b).count + 1, low := (p.bins b).low } x).count) =
              fupdate (fun x => (p.bins x).count) b ((p.bins b).count + 1) := by
            funext x; by_cases hxb : x = b <;> simp [hxb]
          rw [hfn]
          have hs := sumFin_fupdate (fun x => (p.bins x).count) b ((p.bins b).count + 1)
          have hpc := hw.payload_count_eq
          omega
        · -- retained_bytes_eq
          dsimp only []
          have hfn : (fun x => (fupdate p.bins b { head := some u, count := (p.bins b).count + 1, low := (p.bins b).low } x).count * sizes x) =
              fupdate (fun x => (p.bins x).count * sizes x) b (((p.bins b).count + 1) * sizes b) := by
            funext x; by_cases hxb : x = b <;> simp [hxb]
          rw [hfn]
          have hs := sumFin_fupdate (fun x => (p.bins x).count * sizes x) b (((p.bins b).count + 1) * sizes b)
          have hrb := hw.retained_bytes_eq
          have hmul : ((p.bins b).count + 1) * sizes b = (p.bins b).count * sizes b + sizes b := by
            rw [Nat.add_mul, Nat.one_mul]
          omega
        · -- prefix_cover
          intro k
          dsimp only []
          have hsum_eq : p.payload_count + 1 + utail.length = p.payload_count + unusedList.length := by
            rw [hul_eq, List.length_cons]; omega
          rw [hsum_eq, ← hw.prefix_cover k]
          constructor
          · rintro (⟨b', hkb'⟩ | hku)
            · by_cases hbb : b' = b
              · subst hbb
                simp only [binList', fupdate_same] at hkb'
                cases hkb' with
                | head => exact Or.inr hu_mem
                | tail _ hm => exact Or.inl ⟨b', hm⟩
              · simp only [binList', fupdate_ne _ _ hbb] at hkb'
                exact Or.inl ⟨b', hkb'⟩
            · exact Or.inr (hul_eq ▸ List.Mem.tail _ hku)
          · rintro (⟨b', hkb'⟩ | hku)
            · by_cases hbb : b' = b
              · subst hbb; exact Or.inl ⟨b', by simp [binList', hkb']⟩
              · exact Or.inl ⟨b', by simp [binList', hbb, hkb']⟩
            · rw [hul_eq] at hku
              cases hku with
              | head => exact Or.inl ⟨b, by simp [binList']⟩
              | tail _ hm => exact Or.inr hm
        · -- total_le_N
          have htot := hw.total_le_N
          rw [hul_eq, List.length_cons] at htot
          dsimp only []; omega
    · simp only [hlim, ↓reduceIte]
      exact ⟨⟨binList, unusedList, hw⟩, fun _ h => by cases h⟩
  · simp only [hlt, ↓reduceDIte]
    exact ⟨⟨binList, unusedList, hw⟩, fun _ h => by cases h⟩

/--
**`takePayload` correctness**:
- Succeeds iff `(p.bins b).count > 0`
- Preserves `Valid` (including `low ≤ count` and exact prefix coverage)
- Decrements `(p.bins b).count` by 1 and leaves all other bins untouched.
-/
theorem takePayload_valid {N B : Nat} {sizes : Fin B → Nat} {limit : Nat} {p : Pool N B}
    (hv : Valid sizes limit p) (b : Fin B) (hpos : (p.bins b).count > 0) :
    ∃ i p', takePayload sizes p b = some (i, p') ∧
      Valid sizes limit p' ∧
      (p'.bins b).count = (p.bins b).count - 1 ∧
      (∀ b' : Fin B, b' ≠ b → p'.bins b' = p.bins b') := by
  rcases hv with ⟨binList, unusedList, hw⟩
  cases hh : (p.bins b).head with
  | none =>
    have hnil : binList b = [] := (hw.bin_chain b).head_none_iff.mp hh
    have hcnt := hw.bin_count_eq b
    rw [hnil] at hcnt
    simp at hcnt
    omega
  | some i =>
    have hbc : Chain p.next (some i) (binList b) := hh ▸ hw.bin_chain b
    obtain ⟨btail, hbl_eq, hi_not_btail, hchain_btail⟩ := hbc.pop
    have hi_mem : i ∈ binList b := hbl_eq ▸ List.Mem.head _
    have hi_not_unused : i ∉ unusedList := hw.disjoint_bin_unused b i hi_mem
    have hi_not_other : ∀ b' : Fin B, b' ≠ b → i ∉ binList b' :=
      fun b' hne hm => hw.disjoint_bins b b' hne.symm i hi_mem hm
    have hcnt_b : (p.bins b).count = btail.length + 1 := by
      rw [hw.bin_count_eq b, hbl_eq, List.length_cons]
    have hpc_ge : (p.bins b).count ≤ p.payload_count := by
      rw [hw.payload_count_eq]; exact sumFin_ge (fun x => (p.bins x).count) b
    have hrb_ge : (p.bins b).count * sizes b ≤ p.retained_bytes := by
      rw [hw.retained_bytes_eq]; exact sumFin_ge (fun x => (p.bins x).count * sizes x) b
    let newBin : Bin N :=
      { head := p.next i
      , count := (p.bins b).count - 1
      , low := min (p.bins b).low ((p.bins b).count - 1) }
    let p' : Pool N B :=
      { next := fupdate p.next i p.unused
      , bins := fupdate p.bins b newBin
      , unused := some i
      , payload_count := p.payload_count - 1
      , retained_bytes := p.retained_bytes - sizes b }
    let binList' : Fin B → List (Fin N) := fupdate binList b btail
    refine ⟨i, p', ?_, ⟨binList', i :: unusedList, ?_⟩, by simp [p', newBin],
      fun b' hne => by simp [p', hne]⟩
    · simp [takePayload, hh, p', newBin]
    · refine ⟨?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_⟩
      · -- unused chain
        exact Chain.push hw.unused_chain hi_not_unused
      · -- bin chains
        intro b'
        by_cases hbb : b' = b
        · subst hbb
          simp only [p', newBin, binList', fupdate_same]
          exact Chain.frame hchain_btail p.unused hi_not_btail
        · simp only [p', binList', fupdate_ne _ _ hbb]
          exact Chain.frame (hw.bin_chain b') p.unused (hi_not_other b' hbb)
      · -- bin counts
        intro b'
        by_cases hbb : b' = b
        · subst hbb; simp only [p', newBin, binList', fupdate_same]; omega
        · simp only [p', binList', fupdate_ne _ _ hbb]; exact hw.bin_count_eq b'
      · -- bin low ≤ count
        intro b'
        by_cases hbb : b' = b
        · subst hbb; simp only [p', newBin, fupdate_same]; exact Nat.min_le_right _ _
        · simp only [p', fupdate_ne _ _ hbb]; exact hw.bin_low_le b'
      · -- disjoint bin / unused
        intro b' k hkb' hku
        by_cases hbb : b' = b
        · subst hbb
          simp only [binList', fupdate_same] at hkb'
          cases hku with
          | head => exact hi_not_btail hkb'
          | tail _ hm => exact hw.disjoint_bin_unused b' k (hbl_eq ▸ List.Mem.tail _ hkb') hm
        · simp only [binList', fupdate_ne _ _ hbb] at hkb'
          cases hku with
          | head => exact hi_not_other b' hbb hkb'
          | tail _ hm => exact hw.disjoint_bin_unused b' k hkb' hm
      · -- disjoint bins
        intro b1 b2 hne k hk1 hk2
        by_cases h1 : b1 = b
        · subst h1
          have h2 : b2 ≠ b1 := fun h => hne h.symm
          simp only [binList', fupdate_same, fupdate_ne _ _ h2] at hk1 hk2
          exact hw.disjoint_bins b1 b2 hne k (hbl_eq ▸ List.Mem.tail _ hk1) hk2
        · by_cases h2 : b2 = b
          · subst h2
            simp only [binList', fupdate_ne _ _ h1, fupdate_same] at hk1 hk2
            exact hw.disjoint_bins b1 b2 hne k hk1 (hbl_eq ▸ List.Mem.tail _ hk2)
          · simp only [binList', fupdate_ne _ _ h1, fupdate_ne _ _ h2] at hk1 hk2
            exact hw.disjoint_bins b1 b2 hne k hk1 hk2
      · -- payload_count_eq
        simp only [p']
        have hfn : (fun x => (fupdate p.bins b newBin x).count) =
            fupdate (fun x => (p.bins x).count) b ((p.bins b).count - 1) := by
          funext x; by_cases hxb : x = b <;> simp [hxb, newBin]
        rw [hfn]
        have hs := sumFin_fupdate (fun x => (p.bins x).count) b ((p.bins b).count - 1)
        have hpc := hw.payload_count_eq
        omega
      · -- retained_bytes_eq
        simp only [p']
        have hfn : (fun x => (fupdate p.bins b newBin x).count * sizes x) =
            fupdate (fun x => (p.bins x).count * sizes x) b (((p.bins b).count - 1) * sizes b) := by
          funext x; by_cases hxb : x = b <;> simp [hxb, newBin]
        rw [hfn]
        have hs := sumFin_fupdate (fun x => (p.bins x).count * sizes x) b (((p.bins b).count - 1) * sizes b)
        have hrb := hw.retained_bytes_eq
        have hmul : (p.bins b).count * sizes b = ((p.bins b).count - 1) * sizes b + sizes b := by
          rw [hcnt_b, Nat.add_sub_cancel, Nat.add_mul, Nat.one_mul]
        omega
      · -- retained_le_limit
        simp only [p']; have := hw.retained_le_limit; omega
      · -- prefix_cover
        intro k
        simp only [p', List.length_cons]
        have hsum_eq : p.payload_count - 1 + (unusedList.length + 1) = p.payload_count + unusedList.length := by
          omega
        rw [hsum_eq, ← hw.prefix_cover k]
        constructor
        · rintro (⟨b', hkb'⟩ | hku)
          · by_cases hbb : b' = b
            · subst hbb
              simp only [binList', fupdate_same] at hkb'
              exact Or.inl ⟨b', hbl_eq ▸ List.Mem.tail _ hkb'⟩
            · simp only [binList', fupdate_ne _ _ hbb] at hkb'
              exact Or.inl ⟨b', hkb'⟩
          · cases hku with
            | head => exact Or.inl ⟨b, hi_mem⟩
            | tail _ hm => exact Or.inr hm
        · rintro (⟨b', hkb'⟩ | hku)
          · by_cases hbb : b' = b
            · subst hbb
              rw [hbl_eq] at hkb'
              cases hkb' with
              | head => exact Or.inr (List.Mem.head _)
              | tail _ hm => exact Or.inl ⟨b', by simp only [binList', fupdate_same]; exact hm⟩
            · exact Or.inl ⟨b', by simp [binList', hbb, hkb']⟩
          · exact Or.inr (List.Mem.tail _ hku)
      · -- total_le_N
        simp only [p', List.length_cons]
        have := hw.total_le_N; omega

/--
**Inner-loop proof (`takeN`)**:
For any `k ≤ (p.bins b).count`, calling `takePayload` `k` times NEVER returns
`none`, preserves `Valid`, decreases `(p.bins b).count` by `k`, and preserves
all other bins `b' ≠ b`.
-/
theorem takeN_valid {N B : Nat} {sizes : Fin B → Nat} {limit : Nat} (b : Fin B) :
    ∀ (k : Nat) (p : Pool N B),
      Valid sizes limit p → k ≤ (p.bins b).count →
      ∃ p', takeN sizes b k p = some p' ∧
        Valid sizes limit p' ∧
        (p'.bins b).count = (p.bins b).count - k ∧
        (∀ b' : Fin B, b' ≠ b → p'.bins b' = p.bins b')
  | 0, p, hv, _ => ⟨p, rfl, hv, by simp, fun _ _ => rfl⟩
  | k + 1, p, hv, hle => by
    obtain ⟨i, p1, htake, hv1, hcnt1, hother1⟩ := takePayload_valid hv b (by omega)
    obtain ⟨p2, hrec, hv2, hcnt2, hother2⟩ := takeN_valid b k p1 hv1 (by omega)
    refine ⟨p2, ?_, hv2, by omega, fun b' hne => by rw [hother2 b' hne, hother1 b' hne]⟩
    simp [takeN, htake, hrec]

/-- `trimBin` never fails `.?` (since `low ≤ count`) and preserves `Valid`. -/
theorem trimBin_valid {N B : Nat} {sizes : Fin B → Nat} {limit : Nat}
    (b : Fin B) {p : Pool N B} (hv : Valid sizes limit p) :
    ∃ p', trimBin sizes b p = some p' ∧ Valid sizes limit p' := by
  have hlow : (p.bins b).low ≤ (p.bins b).count := by
    rcases hv with ⟨_, _, hw⟩; exact hw.bin_low_le b
  obtain ⟨p1, htn, hv1, _, _⟩ := takeN_valid b (p.bins b).low p hv hlow
  rcases hv1 with ⟨binList, unusedList, hw1⟩
  let cur := p1.bins b
  let p2 : Pool N B := { p1 with bins := fupdate p1.bins b { cur with low := cur.count } }
  refine ⟨p2, by simp [trimBin, htn, p2, cur], ⟨binList, unusedList, ?_⟩⟩
  refine ⟨hw1.unused_chain, ?_, ?_, ?_, hw1.disjoint_bin_unused, hw1.disjoint_bins,
    ?_, ?_, hw1.retained_le_limit, hw1.prefix_cover, hw1.total_le_N⟩
  · intro b'
    by_cases hbb : b' = b
    · subst hbb; simp only [p2, fupdate_same, cur]; exact hw1.bin_chain b'
    · simp only [p2, fupdate_ne _ _ hbb]; exact hw1.bin_chain b'
  · intro b'
    by_cases hbb : b' = b
    · subst hbb; simp only [p2, fupdate_same, cur]; exact hw1.bin_count_eq b'
    · simp only [p2, fupdate_ne _ _ hbb]; exact hw1.bin_count_eq b'
  · intro b'
    by_cases hbb : b' = b
    · subst hbb; simp only [p2, fupdate_same, cur]; exact Nat.le_refl _
    · simp only [p2, fupdate_ne _ _ hbb]; exact hw1.bin_low_le b'
  · simp only [p2]
    rw [hw1.payload_count_eq]
    apply sumFin_congr; intro b'
    by_cases hbb : b' = b <;> simp [hbb, cur]
  · simp only [p2]
    rw [hw1.retained_bytes_eq]
    apply sumFin_congr; intro b'
    by_cases hbb : b' = b <;> simp [hbb, cur]

private theorem trim_foldlM_valid {N B : Nat} {sizes : Fin B → Nat} {limit : Nat} :
    ∀ (bs : List (Fin B)) (p : Pool N B),
      Valid sizes limit p →
      ∃ p', bs.foldlM (fun acc b => trimBin sizes b acc) p = some p' ∧ Valid sizes limit p'
  | [], p, hv => ⟨p, rfl, hv⟩
  | b :: rest, p, hv => by
    obtain ⟨p1, htb, hv1⟩ := trimBin_valid b hv
    obtain ⟨p2, hrec, hv2⟩ := trim_foldlM_valid rest p1 hv1
    refine ⟨p2, ?_, hv2⟩
    simp [List.foldlM_cons, bind, Option.bind, htb, hrec]

/--
**`trim` full loop correctness**:
Iterating `trimBin` across all `B` bins NEVER fails `.?` and preserves the full
intrusive linked-list invariant `Valid`.
-/
theorem trim_valid {N B : Nat} {sizes : Fin B → Nat} {limit : Nat} {p : Pool N B}
    (hv : Valid sizes limit p) :
    ∃ p', trim sizes p = some p' ∧ Valid sizes limit p' :=
  trim_foldlM_valid (List.finRange B) p hv

private theorem clear_foldlM_valid {N B : Nat} {sizes : Fin B → Nat} {limit : Nat} :
    ∀ (bs : List (Fin B)) (p : Pool N B),
      Valid sizes limit p →
      ∃ p', bs.foldlM (fun acc b => clearBin sizes b acc) p = some p' ∧
        Valid sizes limit p' ∧
        (∀ b ∈ bs, (p'.bins b).count = 0) ∧
        (∀ b : Fin B, b ∉ bs → p'.bins b = p.bins b)
  | [], p, hv => ⟨p, rfl, hv, (fun _ h => by cases h), (fun _ _ => rfl)⟩
  | b :: rest, p, hv => by
    obtain ⟨p1, htn, hv1, hcnt1, hother1⟩ := takeN_valid b (p.bins b).count p hv (Nat.le_refl _)
    have hcb : clearBin sizes b p = some p1 := htn
    obtain ⟨p2, hrec, hv2, hzero2, hother2⟩ := clear_foldlM_valid rest p1 hv1
    refine ⟨p2, ?_, hv2, ?_, ?_⟩
    · simp [List.foldlM_cons, bind, Option.bind, hcb, hrec]
    · intro x hx
      cases hx with
      | head =>
        by_cases hbr : b ∈ rest
        · exact hzero2 b hbr
        · rw [hother2 b hbr]; omega
      | tail _ hm => exact hzero2 x hm
    · intro x hnot
      have hxb : x ≠ b := fun h => hnot (h ▸ List.Mem.head _)
      have hxr : x ∉ rest := fun h => hnot (List.Mem.tail _ h)
      rw [hother2 x hxr, hother1 x hxb]

/--
**`clearPayloads` full loop correctness**:
Draining every bin and setting `unused := none` NEVER fails `.?`, restores
`Valid` with `payload_count = 0`, `retained_bytes = 0`, `unused = none`, and
every bin empty (`head = none`, `count = 0`, `low = 0`).
-/
theorem clearPayloads_valid {N B : Nat} {sizes : Fin B → Nat} {limit : Nat} {p : Pool N B}
    (hv : Valid sizes limit p) :
    ∃ p', clearPayloads sizes p = some p' ∧
      Valid sizes limit p' ∧
      p'.payload_count = 0 ∧
      p'.retained_bytes = 0 ∧
      p'.unused = none ∧
      (∀ b : Fin B, (p'.bins b).head = none ∧ (p'.bins b).count = 0 ∧ (p'.bins b).low = 0) := by
  obtain ⟨p1, hfold, hv1, hzero, _⟩ := clear_foldlM_valid (List.finRange B) p hv
  have hall0 : ∀ b : Fin B, (p1.bins b).count = 0 := fun b => hzero b (List.mem_finRange b)
  rcases hv1 with ⟨binList, unusedList, hw1⟩
  have hbl_nil : ∀ b : Fin B, binList b = [] := by
    intro b
    have hlen : (binList b).length = 0 := by rw [← hw1.bin_count_eq b]; exact hall0 b
    exact List.eq_nil_of_length_eq_zero hlen
  have hhead_none : ∀ b : Fin B, (p1.bins b).head = none :=
    fun b => (hw1.bin_chain b).head_none_iff.mpr (hbl_nil b)
  have hlow0 : ∀ b : Fin B, (p1.bins b).low = 0 := by
    intro b; have := hw1.bin_low_le b; have := hall0 b; omega
  have hpc0 : p1.payload_count = 0 := by
    rw [hw1.payload_count_eq, sumFin_eq_zero_iff]; exact hall0
  have hrb0 : p1.retained_bytes = 0 := by
    rw [hw1.retained_bytes_eq, sumFin_eq_zero_iff]; intro b; simp [hall0 b]
  let p2 : Pool N B := { p1 with unused := none }
  refine ⟨p2, by simp [clearPayloads, hfold, p2], ⟨fun _ => [], [], ?_⟩, hpc0, hrb0, rfl,
    fun b => ⟨hhead_none b, hall0 b, hlow0 b⟩⟩
  refine ⟨Chain.nil, (fun b => by simp only [p2, hhead_none b]; exact Chain.nil),
    (fun b => by simp [p2, hall0 b]), (fun b => by simp [p2, hlow0 b]),
    (fun _ _ h => by cases h), (fun _ _ _ _ h => by cases h),
    hw1.payload_count_eq, hw1.retained_bytes_eq, hw1.retained_le_limit, ?_, ?_⟩
  · intro i
    simp only [p2, hpc0, List.not_mem_nil, exists_false, or_self, List.length_nil, Nat.add_zero,
      Nat.not_lt_zero]
  · simp only [p2, hpc0, List.length_nil, Nat.add_zero]; exact Nat.zero_le _

-- ============================================================================
-- (c) Non-Vacuity Bug Witness
-- ============================================================================

/--
Buggy `releasePayload` that ignores `p.unused` and always uses `p.payload_count`
as the slot index (`src/io/downloading_piece.zig:364` without the `unused` pop).
-/
def releasePayloadBuggy {N B : Nat} (sizes : Fin B → Nat) (limit : Nat)
    (p : Pool N B) (b : Fin B) : Pool N B × Option (Fin N) :=
  if hlt : p.payload_count < N then
    if p.retained_bytes + sizes b ≤ limit then
      let i : Fin N := ⟨p.payload_count, hlt⟩
      let cur := p.bins b
      let newBin : Bin N :=
        { head := some i
        , count := cur.count + 1
        , low := cur.low }
      ({ next := fupdate p.next i cur.head
       , bins := fupdate p.bins b newBin
       , unused := p.unused
       , payload_count := p.payload_count + 1
       , retained_bytes := p.retained_bytes + sizes b }, some i)
    else
      (p, none)
  else
    (p, none)

/--
**Bug Witness (omitting `unused` pop)**:
With `N = 2` slots and `B = 2` bins:
1. `releasePayload` bin 0 -> slot 0 in bin 0
2. `releasePayload` bin 1 -> slot 1 in bin 1
3. `takePayload` bin 0 -> slot 0 moved to `unused`, slot 1 still live in bin 1 (`payload_count = 1`)
4. `releasePayloadBuggy` bin 0 picks `i = payload_count = 1`, which COLLIDES with
   bin 1's live head `some 1`!
-/
theorem bug_witness_omit_unused_pop :
    let sizes : Fin 2 → Nat := fun _ => 16384
    let limit := 65536
    let b0 : Fin 2 := ⟨0, by decide⟩
    let b1 : Fin 2 := ⟨1, by decide⟩
    let p0 := init 2 2
    let (p1, _) := releasePayload sizes limit p0 b0
    let (p2, _) := releasePayload sizes limit p1 b1
    match takePayload sizes p2 b0 with
    | none => False
    | some (_, p3) =>
      let (_, buggySlot) := releasePayloadBuggy sizes limit p3 b0
      p3.unused = some ⟨0, by decide⟩ ∧
      (p3.bins b1).head = some ⟨1, by decide⟩ ∧
      buggySlot = some ⟨1, by decide⟩ ∧
      buggySlot = (p3.bins b1).head := by
  exact ⟨rfl, rfl, rfl, rfl⟩

end Varuna.DownloadPool
