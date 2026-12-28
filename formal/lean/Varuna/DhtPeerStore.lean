-- @provenance: commit=c932d447 files=[src/dht/peer_store.zig] symbols=[PeerStore, announce, inTheWay, remove, sweep]

/-!
Formal verification of the bounded DHT peer store (`src/dht/peer_store.zig`):
- Capacity preservation (`max_peers`, `max_peers_per_hash`, `max_peers_per_source`)
  and eviction loop termination in ≤ 2 steps
- Denormalized `held` exactness across `announce`, `remove`, and `sweep`
- Non-monotonic clock `sweep` skip-guard analysis (proving expiry soundness AND
  exhibiting a real backward-clock clamping edge case in `peer_store.zig:182`)
- Adversarial anti-starvation source-isolation theorem for `2 * held + is_own`
- Non-vacuity bug witness contrasting naive global FIFO eviction

All proofs are std-only Lean 4 (no Mathlib, zero `sorry`, standard axioms only).
-/

namespace Varuna.DhtPeerStore

abbrev Hash := Nat
abbrev Source := Nat

/-- Parameterized capacity limits matching `PeerStore` comptime assertions
    (`src/dht/peer_store.zig:31-35, 52-56`). -/
structure Limits where
  maxPeers : Nat
  maxPerHash : Nat
  maxPerSource : Nat
  hHashLt : maxPerHash < maxPeers
  hSourceLt : maxPerSource < maxPeers
  hHashPos : 0 < maxPerHash
  hSourcePos : 0 < maxPerSource

/-- Production `PeerStore` limits (`src/dht/peer_store.zig:31-35`). -/
def defaultLimits : Limits where
  maxPeers := 4096
  maxPerHash := 100
  maxPerSource := 128
  hHashLt := by decide
  hSourceLt := by decide
  hHashPos := by decide
  hSourcePos := by decide

/-- Production TTL in seconds (`src/dht/peer_store.zig:30`). -/
def defaultTtlSecs : Int := 30 * 60

/-- Model of `PeerStore.Entry` (`src/dht/peer_store.zig:39-50`), keeping all
    fields that participate in eviction, `held` accounting, and expiry.
    `peerId` abstracts `(ip, port, is_ipv6)` for duplicate-peer lookup (`find`). -/
structure Entry where
  infoHash : Hash
  source : Source
  peerId : Nat
  held : Nat
  number : Nat
  expiresAt : Int
deriving DecidableEq, Repr

/-- Sentinel value for empty `next_expiry` (`std.math.maxInt(i64)` in `peer_store.zig:26`). -/
def maxExpirySentinel : Int := (2 ^ 63 : Int) - 1

/-- Model of `PeerStore` (`src/dht/peer_store.zig:23-28`). -/
structure PeerStore where
  entries : List Entry := []
  nextExpiry : Int := maxExpirySentinel
  announces : Nat := 0
deriving DecidableEq, Repr

/-- Count of entries with a given info-hash. -/
def countHash (es : List Entry) (h : Hash) : Nat :=
  es.countP (fun e => e.infoHash == h)

/-- Count of entries with a given source. -/
def countSource (es : List Entry) (src : Source) : Nat :=
  es.countP (fun e => e.source == src)

/-- Denormalized `held` exactness invariant: every entry's `held` equals the
    number of entries currently held by its `source` (`peer_store.zig:42-43`). -/
def HeldExact (es : List Entry) : Prop :=
  ∀ e ∈ es, e.held = countSource es e.source

/-- Full validity invariant for `PeerStore`. -/
structure PeerStore.Valid (lim : Limits) (s : PeerStore) : Prop where
  lenBound : s.entries.length ≤ lim.maxPeers
  hashBound : ∀ h, countHash s.entries h ≤ lim.maxPerHash
  sourceBound : ∀ src, countSource s.entries src ≤ lim.maxPerSource
  heldExact : HeldExact s.entries
  nextExpiryLe : ∀ e ∈ s.entries, s.nextExpiry ≤ e.expiresAt

theorem peerStore_empty_valid (lim : Limits) : PeerStore.Valid lim {} := by
  refine ⟨Nat.zero_le _, ?_, ?_, ?_, ?_⟩
  · intro h; simp [countHash]
  · intro src; simp [countSource]
  · intro e he; cases he
  · intro e he; cases he

/-! ## `swapRemove` Modeling & Algebraic Lemmas (`peer_store.zig:174`) -/

/-- Exact model of `std.MultiArrayList.swapRemove`: replaces `idx` with the last
    element and pops the tail. -/
def swapRemove {α : Type} (xs : List α) (idx : Nat) : List α :=
  if h : idx < xs.length then
    if idx + 1 == xs.length then
      xs.dropLast
    else
      (xs.set idx (xs[xs.length - 1]'(by omega))).dropLast
  else xs

private theorem list_eq_dropLast_append_last {α : Type} (xs : List α) (hne : xs ≠ []) :
    xs = xs.dropLast ++ [xs[xs.length - 1]'(by
      have := List.length_pos_iff.mpr hne; omega)] := by
  induction xs with
  | nil => exact False.elim (hne rfl)
  | cons a tl ih =>
    cases tl with
    | nil => simp
    | cons b tl2 =>
      have hne' : b :: tl2 ≠ [] := List.cons_ne_nil _ _
      have hrec := ih hne'
      simp only [List.dropLast_cons_of_ne_nil hne', List.length_cons,
        Nat.add_sub_cancel, List.cons_append]
      exact congrArg (a :: ·) (by simpa using hrec)

private theorem dropLast_set_of_lt {α : Type} (xs : List α) (idx : Nat) (v : α)
    (hlt : idx + 1 < xs.length) :
    (xs.set idx v).dropLast = xs.dropLast.set idx v := by
  induction xs generalizing idx with
  | nil => simp at hlt
  | cons a tl ih =>
    cases tl with
    | nil => simp at hlt
    | cons b tl2 =>
      cases idx with
      | zero => simp
      | succ k =>
        simp only [List.set_cons_succ, List.dropLast_cons_of_ne_nil (List.cons_ne_nil _ _)]
        have hlt' : k + 1 < (b :: tl2).length := by simp at hlt ⊢; omega
        have hsetNe : (b :: tl2).set k v ≠ [] := by
          intro h
          have hl := congrArg List.length h
          simp at hl
        rw [List.dropLast_cons_of_ne_nil hsetNe, ih k hlt']

private theorem set_eq_take_append_drop {α : Type} (xs : List α) (idx : Nat) (v : α)
    (h : idx < xs.length) :
    xs.set idx v = xs.take idx ++ [v] ++ xs.drop (idx + 1) := by
  induction xs generalizing idx with
  | nil => simp at h
  | cons a tl ih =>
    cases idx with
    | zero => simp
    | succ k =>
      simp only [List.set_cons_succ, List.take_succ_cons, List.drop_succ_cons, List.cons_append]
      rw [ih k (by simp at h; omega)]

private theorem list_eq_take_getElem_drop {α : Type} (xs : List α) (idx : Nat)
    (h : idx < xs.length) :
    xs = xs.take idx ++ [xs[idx]] ++ xs.drop (idx + 1) := by
  induction xs generalizing idx with
  | nil => simp at h
  | cons a tl ih =>
    cases idx with
    | zero => simp
    | succ k =>
      simp only [List.take_succ_cons, List.drop_succ_cons, List.cons_append, List.getElem_cons_succ]
      exact congrArg (a :: ·) (ih k (by simp at h; omega))

private theorem swapRemove_length {α : Type} (xs : List α) (idx : Nat) (h : idx < xs.length) :
    (swapRemove xs idx).length = xs.length - 1 := by
  simp only [swapRemove, h, ↓reduceDIte]
  split <;> simp

private theorem swapRemove_countP {α : Type} (xs : List α) (idx : Nat) (p : α → Bool)
    (h : idx < xs.length) :
    (swapRemove xs idx).countP p = xs.countP p - (if p xs[idx] then 1 else 0) := by
  have hne : xs ≠ [] := by
    intro heq; subst heq; simp at h
  have hsplit := list_eq_dropLast_append_last xs hne
  simp only [swapRemove, h, ↓reduceDIte]
  by_cases hlast : idx + 1 = xs.length
  · have hbeq : (idx + 1 == xs.length) = true := beq_iff_eq.mpr hlast
    simp only [hbeq, ↓reduceIte]
    have hidx : idx = xs.length - 1 := by omega
    have hcnt : xs.countP p = xs.dropLast.countP p + (if p (xs[xs.length - 1]'(by omega)) then 1 else 0) := by
      have := congrArg (List.countP p) hsplit
      simpa [List.countP_append, List.countP_cons, List.countP_nil] using this
    rw [hcnt]
    simp only [hidx]
    omega
  · have hbeq : (idx + 1 == xs.length) = false := beq_false_of_ne hlast
    simp only [hbeq, Bool.false_eq_true, ↓reduceIte]
    have hlt : idx + 1 < xs.length := by omega
    have hltDL : idx < xs.dropLast.length := by simp; omega
    rw [dropLast_set_of_lt xs idx _ hlt]
    rw [set_eq_take_append_drop xs.dropLast idx _ hltDL]
    have hdlEq := list_eq_take_getElem_drop xs.dropLast idx hltDL
    have hgetEq : xs.dropLast[idx]'hltDL = xs[idx]'h := by
      have h1 : (xs.dropLast ++ [xs[xs.length - 1]'(by omega)])[idx]'(by simp; omega) =
          xs.dropLast[idx]'hltDL := List.getElem_append_left hltDL
      have h2 : (xs.dropLast ++ [xs[xs.length - 1]'(by omega)])[idx]'(by simp; omega) =
          xs[idx]'h := by
        congr 1
        exact hsplit.symm
      exact h1.symm.trans h2
    have hxsFull : xs = xs.dropLast.take idx ++ [xs[idx]'h] ++
        xs.dropLast.drop (idx + 1) ++ [xs[xs.length - 1]'(by omega)] := by
      calc xs = xs.dropLast ++ [xs[xs.length - 1]'(by omega)] := hsplit
        _ = (xs.dropLast.take idx ++ [xs.dropLast[idx]'hltDL] ++ xs.dropLast.drop (idx + 1)) ++
              [xs[xs.length - 1]'(by omega)] := by rw [← hdlEq]
        _ = xs.dropLast.take idx ++ [xs[idx]'h] ++ xs.dropLast.drop (idx + 1) ++
              [xs[xs.length - 1]'(by omega)] := by rw [hgetEq]
    have hcnt := congrArg (List.countP p) hxsFull
    simp only [List.countP_append, List.countP_cons, List.countP_nil] at hcnt ⊢
    omega

private theorem swapRemove_mem {α : Type} (xs : List α) (idx : Nat) (h : idx < xs.length)
    {x : α} (hx : x ∈ swapRemove xs idx) : x ∈ xs := by
  have hne : xs ≠ [] := by intro heq; subst heq; simp at h
  have hsplit := list_eq_dropLast_append_last xs hne
  simp only [swapRemove, h, ↓reduceDIte] at hx
  by_cases hlast : idx + 1 = xs.length
  · have hbeq : (idx + 1 == xs.length) = true := beq_iff_eq.mpr hlast
    simp only [hbeq, ↓reduceIte] at hx
    rw [hsplit]
    exact List.mem_append_left _ hx
  · have hbeq : (idx + 1 == xs.length) = false := beq_false_of_ne hlast
    simp only [hbeq, Bool.false_eq_true, ↓reduceIte] at hx
    have hlt : idx + 1 < xs.length := by omega
    have hltDL : idx < xs.dropLast.length := by simp; omega
    rw [dropLast_set_of_lt xs idx _ hlt, set_eq_take_append_drop xs.dropLast idx _ hltDL] at hx
    simp only [List.mem_append, List.mem_cons, List.not_mem_nil, or_false] at hx
    rw [hsplit]
    rcases hx with (h1 | h2) | h3
    · exact List.mem_append_left _ (List.mem_of_mem_take h1)
    · rw [h2]; exact List.mem_append_right _ (List.Mem.head _)
    · exact List.mem_append_left _ (List.mem_of_mem_drop h3)

/-! ## `PeerStore` Operations (`remove`, `append`, `inTheWay`, `announce`, `sweep`) -/

/-- Exact model of `PeerStore.remove` (`src/dht/peer_store.zig:169-175`). -/
def PeerStore.remove (s : PeerStore) (idx : Nat) : PeerStore :=
  if h : idx < s.entries.length then
    let gone := s.entries[idx].source
    let updated := s.entries.map (fun e =>
      if e.source == gone then { e with held := e.held - 1 } else e)
    { s with entries := swapRemove updated idx }
  else s

/-- Exact model of `PeerStore.append` (`src/dht/peer_store.zig:156-167`). -/
def PeerStore.append (s : PeerStore) (entry : Entry) : PeerStore :=
  let withNew := s.entries ++ [entry]
  let cnt := countSource withNew entry.source
  let updated := withNew.map (fun e =>
    if e.source == entry.source then { e with held := cnt } else e)
  { s with entries := updated }

/-- Model of `PeerStore.Oldest` (`src/dht/peer_store.zig:142-154`). -/
structure Oldest where
  index : Option Nat := none
  rank : Nat := 0
  number : Nat := 0
deriving DecidableEq, Repr

def Oldest.offer (self : Oldest) (rank number index : Nat) : Oldest :=
  match self.index with
  | none => { index := some index, rank := rank, number := number }
  | some _ =>
    if rank < self.rank then self
    else if rank == self.rank && number >= self.number then self
    else { index := some index, rank := rank, number := number }

/-- Accumulator state for one pass of `inTheWay` (`peer_store.zig:109-132`). -/
structure ScanState where
  inHash : Nat := 0
  ofSource : Nat := 0
  oldestInHash : Oldest := {}
  oldestOfSource : Oldest := {}
  oldestOfLargest : Oldest := {}
deriving DecidableEq, Repr

def scanStep (h : Hash) (src : Source) (st : ScanState) (e : Entry) (idx : Nat) : ScanState :=
  let isOwn := e.source == src
  let ownBit := if isOwn then 1 else 0
  let ofSource' := if isOwn then st.ofSource + 1 else st.ofSource
  let oldestOfSource' := if isOwn then st.oldestOfSource.offer 0 e.number idx else st.oldestOfSource
  let sameH := e.infoHash == h
  let inHash' := if sameH then st.inHash + 1 else st.inHash
  let oldestInHash' := if sameH then st.oldestInHash.offer ownBit e.number idx else st.oldestInHash
  let oldestOfLargest' := st.oldestOfLargest.offer (2 * e.held + ownBit) e.number idx
  { inHash := inHash'
    ofSource := ofSource'
    oldestInHash := oldestInHash'
    oldestOfSource := oldestOfSource'
    oldestOfLargest := oldestOfLargest' }

def scanEntries (h : Hash) (src : Source) (es : List Entry) : ScanState :=
  let rec go (xs : List Entry) (idx : Nat) (st : ScanState) : ScanState :=
    match xs with
    | [] => st
    | e :: rest => go rest (idx + 1) (scanStep h src st e idx)
  go es 0 {}

/-- Exact model of `PeerStore.inTheWay` (`src/dht/peer_store.zig:108-139`). -/
def PeerStore.inTheWay (lim : Limits) (s : PeerStore) (h : Hash) (src : Source) : Option Nat :=
  let st := scanEntries h src s.entries
  if st.inHash == lim.maxPerHash then st.oldestInHash.index
  else if st.ofSource == lim.maxPerSource then st.oldestOfSource.index
  else if s.entries.length == lim.maxPeers then st.oldestOfLargest.index
  else none

/-- Fuel-bounded model of `while (self.inTheWay(h, src)) |i| self.remove(i);`
    (`src/dht/peer_store.zig:91`). We prove below that fuel `2` ALWAYS suffices. -/
def PeerStore.evictLoop (lim : Limits) : Nat → PeerStore → Hash → Source → PeerStore
  | 0, s, _, _ => s
  | fuel + 1, s, h, src =>
    match s.inTheWay lim h src with
    | none => s
    | some idx => evictLoop lim fuel (s.remove idx) h src

/-- Find an existing entry with the same `(infoHash, source, peerId)` (`peer_store.zig:95-105`). -/
def PeerStore.findIdx (s : PeerStore) (h : Hash) (src : Source) (peerId : Nat) : Option Nat :=
  let rec go (xs : List Entry) (idx : Nat) : Option Nat :=
    match xs with
    | [] => none
    | e :: rest =>
      if e.infoHash == h && e.source == src && e.peerId == peerId then some idx
      else go rest (idx + 1)
  go s.entries 0

/-- Exact model of `PeerStore.announce` (`src/dht/peer_store.zig:63-93`). -/
def PeerStore.announce (lim : Limits) (s : PeerStore)
    (h : Hash) (src : Source) (peerId : Nat) (now ttl : Int) : PeerStore :=
  let expiresAt := now + ttl
  let announces' := s.announces + 1
  let nextExpiry' := min s.nextExpiry expiresAt
  let s1 := { s with announces := announces', nextExpiry := nextExpiry' }
  match s1.findIdx h src peerId with
  | some idx =>
    if hlt : idx < s1.entries.length then
      let old := s1.entries[idx]
      { s1 with entries := s1.entries.set idx { old with number := announces', expiresAt := expiresAt } }
    else s1
  | none =>
    let s2 := s1.evictLoop lim 2 h src
    let entry : Entry :=
      { infoHash := h, source := src, peerId := peerId, held := 0, number := announces', expiresAt := expiresAt }
    s2.append entry

/-- Body of `PeerStore.sweep` (`src/dht/peer_store.zig:183-194`), iterating backward
    from `entries.length - 1` down to `0`, clamping `expiresAt` to `min(expiresAt, latest)`,
    and calling `remove` on expired entries. -/
def PeerStore.sweepLoop (now latest : Int) : Nat → PeerStore → PeerStore
  | 0, s => s
  | k + 1, s =>
    if h : k < s.entries.length then
      let e := s.entries[k]
      let clamped := min e.expiresAt latest
      let s1 := { s with entries := s.entries.set k { e with expiresAt := clamped } }
      if clamped ≤ now then
        sweepLoop now latest k (s1.remove k)
      else
        sweepLoop now latest k { s1 with nextExpiry := min s1.nextExpiry clamped }
    else
      sweepLoop now latest k s

/-- Exact model of `PeerStore.sweep` (`src/dht/peer_store.zig:179-195`). -/
def PeerStore.sweep (s : PeerStore) (now ttl : Int) : PeerStore :=
  let latest := now + ttl
  if now < s.nextExpiry && s.nextExpiry ≤ latest then s
  else
    let s0 := { s with nextExpiry := maxExpirySentinel }
    sweepLoop now latest s0.entries.length s0

/-! ## Part (b): Denormalized `held` Exactness & Capacity Lemmas -/

private theorem countP_map_preserving {α : Type} (xs : List α) (f : α → α) (p : α → Bool)
    (hp : ∀ x, p (f x) = p x) :
    (xs.map f).countP p = xs.countP p := by
  induction xs with
  | nil => rfl
  | cons a tl ih => simp only [List.map_cons, List.countP_cons, hp a, ih]

private theorem remove_countHash (s : PeerStore) (idx : Nat) (h : Hash)
    (hlt : idx < s.entries.length) :
    countHash (s.remove idx).entries h =
      countHash s.entries h - (if s.entries[idx].infoHash == h then 1 else 0) := by
  simp only [PeerStore.remove, hlt, ↓reduceDIte, countHash]
  let gone := s.entries[idx].source
  let f : Entry → Entry := fun e => if e.source == gone then { e with held := e.held - 1 } else e
  have hltMap : idx < (s.entries.map f).length := by simp [hlt]
  rw [swapRemove_countP (s.entries.map f) idx _ hltMap]
  have hfHash : ∀ e, (f e).infoHash = e.infoHash := by
    intro e; simp only [f]; split <;> rfl
  rw [countP_map_preserving s.entries f (fun e => e.infoHash == h) (fun e => by dsimp only; rw [hfHash])]
  simp [hfHash]

private theorem remove_countSource (s : PeerStore) (idx : Nat) (src : Source)
    (hlt : idx < s.entries.length) :
    countSource (s.remove idx).entries src =
      countSource s.entries src - (if s.entries[idx].source == src then 1 else 0) := by
  simp only [PeerStore.remove, hlt, ↓reduceDIte, countSource]
  let gone := s.entries[idx].source
  let f : Entry → Entry := fun e => if e.source == gone then { e with held := e.held - 1 } else e
  have hltMap : idx < (s.entries.map f).length := by simp [hlt]
  rw [swapRemove_countP (s.entries.map f) idx _ hltMap]
  have hfSrc : ∀ e, (f e).source = e.source := by
    intro e; simp only [f]; split <;> rfl
  rw [countP_map_preserving s.entries f (fun e => e.source == src) (fun e => by dsimp only; rw [hfSrc])]
  simp [hfSrc]

private theorem remove_length (s : PeerStore) (idx : Nat) (hlt : idx < s.entries.length) :
    (s.remove idx).entries.length = s.entries.length - 1 := by
  simp only [PeerStore.remove, hlt, ↓reduceDIte]
  rw [swapRemove_length _ idx (by simp [hlt])]
  simp

/-- `remove` preserves denormalized `held` exactness. -/
theorem remove_preserves_heldExact (s : PeerStore) (idx : Nat)
    (hheld : HeldExact s.entries) (hlt : idx < s.entries.length) :
    HeldExact (s.remove idx).entries := by
  intro e he
  rw [remove_countSource s idx e.source hlt]
  simp only [PeerStore.remove, hlt, ↓reduceDIte] at he
  let gone := s.entries[idx].source
  let f : Entry → Entry := fun x => if x.source == gone then { x with held := x.held - 1 } else x
  have heMap : e ∈ s.entries.map f := swapRemove_mem (s.entries.map f) idx (by simp [hlt]) he
  obtain ⟨orig, horig, heq⟩ := List.mem_map.mp heMap
  have horigHeld : orig.held = countSource s.entries orig.source := hheld orig horig
  by_cases hsrc : orig.source = gone
  · have hbeq : (orig.source == gone) = true := beq_iff_eq.mpr hsrc
    have hfe : e = { orig with held := orig.held - 1 } := by
      rw [← heq]; simp only [f, hbeq, ↓reduceIte]
    rw [hfe]
    have hbeq2 : (s.entries[idx].source == orig.source) = true := beq_iff_eq.mpr hsrc.symm
    simp [horigHeld, hbeq2]
  · have hbeq : (orig.source == gone) = false := beq_false_of_ne hsrc
    have hfe : e = orig := by
      rw [← heq]; simp only [f, hbeq, Bool.false_eq_true, ↓reduceIte]
    rw [hfe]
    have hbeq2 : (s.entries[idx].source == orig.source) = false := beq_false_of_ne (Ne.symm hsrc)
    simp [horigHeld, hbeq2]

/-- `remove` preserves `PeerStore.Valid`. -/
theorem remove_preserves_valid (lim : Limits) (s : PeerStore) (idx : Nat)
    (hval : s.Valid lim) (hlt : idx < s.entries.length) :
    (s.remove idx).Valid lim := by
  refine ⟨?_, ?_, ?_, remove_preserves_heldExact s idx hval.heldExact hlt, ?_⟩
  · rw [remove_length s idx hlt]; have := hval.lenBound; omega
  · intro h; rw [remove_countHash s idx h hlt]; have := hval.hashBound h; omega
  · intro src; rw [remove_countSource s idx src hlt]; have := hval.sourceBound src; omega
  · intro e he
    simp only [PeerStore.remove, hlt, ↓reduceDIte] at he ⊢
    let gone := s.entries[idx].source
    let f : Entry → Entry := fun x => if x.source == gone then { x with held := x.held - 1 } else x
    have heMap : e ∈ s.entries.map f := swapRemove_mem (s.entries.map f) idx (by simp [hlt]) he
    obtain ⟨orig, horig, heq⟩ := List.mem_map.mp heMap
    have hexp : e.expiresAt = orig.expiresAt := by
      rw [← heq]; simp only [f]; split <;> rfl
    rw [hexp]
    exact hval.nextExpiryLe orig horig

private theorem append_length (s : PeerStore) (entry : Entry) :
    (s.append entry).entries.length = s.entries.length + 1 := by
  simp [PeerStore.append]

private theorem append_countHash (s : PeerStore) (entry : Entry) (h : Hash) :
    countHash (s.append entry).entries h =
      countHash s.entries h + (if entry.infoHash == h then 1 else 0) := by
  simp only [PeerStore.append, countHash]
  let withNew := s.entries ++ [entry]
  let cnt := countSource withNew entry.source
  let f : Entry → Entry := fun e => if e.source == entry.source then { e with held := cnt } else e
  have hfHash : ∀ e, (f e).infoHash = e.infoHash := by
    intro e; simp only [f]; split <;> rfl
  rw [countP_map_preserving withNew f (fun e => e.infoHash == h) (fun e => by dsimp only; rw [hfHash])]
  simp only [withNew, List.countP_append, List.countP_cons, List.countP_nil]
  split <;> omega

private theorem append_countSource (s : PeerStore) (entry : Entry) (src : Source) :
    countSource (s.append entry).entries src =
      countSource s.entries src + (if entry.source == src then 1 else 0) := by
  let withNew := s.entries ++ [entry]
  let cnt := countSource withNew entry.source
  let f : Entry → Entry := fun e => if e.source == entry.source then { e with held := cnt } else e
  have hfSrc : ∀ e, (f e).source = e.source := by
    intro e; simp only [f]; split <;> rfl
  change (withNew.map f).countP (fun e => e.source == src) =
    s.entries.countP (fun e => e.source == src) + (if entry.source == src then 1 else 0)
  rw [countP_map_preserving withNew f (fun e => e.source == src) (fun e => by dsimp only; rw [hfSrc])]
  simp only [withNew, List.countP_append, List.countP_cons, List.countP_nil]
  split <;> omega

/-- `append` preserves denormalized `held` exactness. -/
theorem append_preserves_heldExact (s : PeerStore) (entry : Entry)
    (hheld : HeldExact s.entries) :
    HeldExact (s.append entry).entries := by
  intro e he
  rw [append_countSource s entry e.source]
  simp only [PeerStore.append] at he
  obtain ⟨orig, horig, heq⟩ := List.mem_map.mp he
  by_cases hsrc : orig.source = entry.source
  · have hbeq : (orig.source == entry.source) = true := beq_iff_eq.mpr hsrc
    have hfe : e = { orig with held := countSource (s.entries ++ [entry]) entry.source } := by
      rw [← heq]; simp only [hbeq, ↓reduceIte]
    rw [hfe]
    simp only [↓reduceIte, countSource, List.countP_append, List.countP_cons,
      List.countP_nil, beq_self_eq_true, hsrc]
  · have hbeq : (orig.source == entry.source) = false := beq_false_of_ne hsrc
    have hfe : e = orig := by
      rw [← heq]; simp only [hbeq, Bool.false_eq_true, ↓reduceIte]
    rw [hfe]
    have horigMem : orig ∈ s.entries := by
      simp only [List.mem_append, List.mem_cons, List.not_mem_nil, or_false] at horig
      rcases horig with hm | heqEntry
      · exact hm
      · exact False.elim (hsrc (heqEntry ▸ rfl))
    have hbeq2 : (entry.source == orig.source) = false := beq_false_of_ne (Ne.symm hsrc)
    simp only [hbeq2, Bool.false_eq_true, ↓reduceIte, Nat.add_zero]
    exact hheld orig horigMem

/-! ## `scanEntries` & `inTheWay` Specification -/

/-- Specification of an `Oldest` accumulator over a prefix `prefixEntries` of `all`. -/
structure OldestSpec (all : List Entry) (scanned : List Entry)
    (pred : Entry → Bool) (rankFn : Entry → Nat) (o : Oldest) : Prop where
  noneIff : o.index = none ↔ ∀ e ∈ scanned, pred e = false
  someProp : ∀ idx, o.index = some idx →
    ∃ hlt : idx < all.length,
      pred all[idx] = true ∧
      o.rank = rankFn all[idx] ∧
      o.number = all[idx].number ∧
      ∀ e ∈ scanned, pred e = true → rankFn e ≤ o.rank

private theorem oldest_empty_spec (all : List Entry) (pred : Entry → Bool) (rankFn : Entry → Nat) :
    OldestSpec all [] pred rankFn {} := by
  refine ⟨by simp, ?_⟩
  intro idx h; cases h

private theorem oldest_skip_spec {all scanned : List Entry} {pred : Entry → Bool}
    {rankFn : Entry → Nat} {o : Oldest} {e : Entry}
    (hspec : OldestSpec all scanned pred rankFn o) (hfalse : pred e = false) :
    OldestSpec all (scanned ++ [e]) pred rankFn o := by
  refine ⟨?_, ?_⟩
  · rw [hspec.noneIff]
    constructor
    · intro hall x hx
      simp only [List.mem_append, List.mem_cons, List.not_mem_nil, or_false] at hx
      rcases hx with hm | heq
      · exact hall x hm
      · rw [heq]; exact hfalse
    · intro hall x hx
      exact hall x (List.mem_append_left _ hx)
  · intro idx hidx
    obtain ⟨hlt, hp, hr, hn, hmax⟩ := hspec.someProp idx hidx
    refine ⟨hlt, hp, hr, hn, ?_⟩
    intro x hx hpx
    simp only [List.mem_append, List.mem_cons, List.not_mem_nil, or_false] at hx
    rcases hx with hm | heq
    · exact hmax x hm hpx
    · rw [heq, hfalse] at hpx; cases hpx

private theorem oldest_offer_spec {all scanned : List Entry} {pred : Entry → Bool}
    {rankFn : Entry → Nat} {o : Oldest} {idx : Nat}
    (hspec : OldestSpec all scanned pred rankFn o)
    (hlt : idx < all.length) (htrue : pred all[idx] = true) :
    OldestSpec all (scanned ++ [all[idx]]) pred rankFn
      (o.offer (rankFn all[idx]) all[idx].number idx) := by
  cases ho : o.index with
  | none =>
    have hnone := hspec.noneIff.mp ho
    simp only [Oldest.offer, ho]
    refine ⟨?_, ?_⟩
    · simp only [reduceCtorEq, false_iff]
      intro hall
      have := hall all[idx] (List.mem_append_right _ (List.Mem.head _))
      rw [htrue] at this; cases this
    · intro j hj
      injection hj with hji
      subst hji
      refine ⟨hlt, htrue, rfl, rfl, ?_⟩
      intro x hx hpx
      simp only [List.mem_append, List.mem_cons, List.not_mem_nil, or_false] at hx
      rcases hx with hm | heq
      · rw [hnone x hm] at hpx; cases hpx
      · rw [heq]; exact Nat.le_refl _
  | some prevIdx =>
    obtain ⟨hprevLt, hprevP, hprevR, hprevN, hprevMax⟩ := hspec.someProp prevIdx ho
    simp only [Oldest.offer, ho]
    by_cases hltR : rankFn all[idx] < o.rank
    · simp only [hltR, ↓reduceIte]
      refine ⟨?_, ?_⟩
      · simp only [ho, reduceCtorEq, false_iff]
        intro hall
        have := hall all[idx] (List.mem_append_right _ (List.Mem.head _))
        rw [htrue] at this; cases this
      · intro j hj
        rw [ho] at hj; injection hj with hji; subst hji
        refine ⟨hprevLt, hprevP, hprevR, hprevN, ?_⟩
        intro x hx hpx
        simp only [List.mem_append, List.mem_cons, List.not_mem_nil, or_false] at hx
        rcases hx with hm | heq
        · exact hprevMax x hm hpx
        · rw [heq]; omega
    · by_cases htie : (rankFn all[idx] == o.rank && decide (all[idx].number ≥ o.number)) = true
      · simp only [hltR, ↓reduceIte, htie]
        have hreq : rankFn all[idx] = o.rank := by
          simp only [Bool.and_eq_true, beq_iff_eq] at htie
          exact htie.1
        refine ⟨?_, ?_⟩
        · simp only [ho, reduceCtorEq, false_iff]
          intro hall
          have := hall all[idx] (List.mem_append_right _ (List.Mem.head _))
          rw [htrue] at this; cases this
        · intro j hj
          rw [ho] at hj; injection hj with hji; subst hji
          refine ⟨hprevLt, hprevP, hprevR, hprevN, ?_⟩
          intro x hx hpx
          simp only [List.mem_append, List.mem_cons, List.not_mem_nil, or_false] at hx
          rcases hx with hm | heq
          · exact hprevMax x hm hpx
          · rw [heq, hreq]; exact Nat.le_refl _
      · have htieF : (rankFn all[idx] == o.rank && decide (all[idx].number ≥ o.number)) = false :=
          Bool.eq_false_iff.mpr htie
        simp only [hltR, ↓reduceIte, htieF, Bool.false_eq_true]
        refine ⟨?_, ?_⟩
        · simp only [reduceCtorEq, false_iff]
          intro hall
          have := hall all[idx] (List.mem_append_right _ (List.Mem.head _))
          rw [htrue] at this; cases this
        · intro j hj
          injection hj with hji; subst hji
          refine ⟨hlt, htrue, rfl, rfl, ?_⟩
          intro x hx hpx
          simp only [List.mem_append, List.mem_cons, List.not_mem_nil, or_false] at hx
          rcases hx with hm | heq
          · have hle := hprevMax x hm hpx
            dsimp only
            omega
          · rw [heq]; exact Nat.le_refl _

private theorem scanEntries_spec (h : Hash) (src : Source) (es : List Entry) :
    let st := scanEntries h src es
    st.inHash = countHash es h ∧
    st.ofSource = countSource es src ∧
    OldestSpec es es (fun e => e.infoHash == h)
      (fun e => if e.source == src then 1 else 0) st.oldestInHash ∧
    OldestSpec es es (fun e => e.source == src) (fun _ => 0) st.oldestOfSource ∧
    OldestSpec es es (fun _ => true)
      (fun e => 2 * e.held + (if e.source == src then 1 else 0)) st.oldestOfLargest := by
  have hgo : ∀ (xs scanned : List Entry) (idx : Nat) (st : ScanState),
      es = scanned ++ xs →
      idx = scanned.length →
      st.inHash = countHash scanned h →
      st.ofSource = countSource scanned src →
      OldestSpec es scanned (fun e => e.infoHash == h)
        (fun e => if e.source == src then 1 else 0) st.oldestInHash →
      OldestSpec es scanned (fun e => e.source == src) (fun _ => 0) st.oldestOfSource →
      OldestSpec es scanned (fun _ => true)
        (fun e => 2 * e.held + (if e.source == src then 1 else 0)) st.oldestOfLargest →
      let res := scanEntries.go h src xs idx st
      res.inHash = countHash es h ∧
      res.ofSource = countSource es src ∧
      OldestSpec es es (fun e => e.infoHash == h)
        (fun e => if e.source == src then 1 else 0) res.oldestInHash ∧
      OldestSpec es es (fun e => e.source == src) (fun _ => 0) res.oldestOfSource ∧
      OldestSpec es es (fun _ => true)
        (fun e => 2 * e.held + (if e.source == src then 1 else 0)) res.oldestOfLargest := by
    intro xs
    induction xs with
    | nil =>
      intro scanned idx st heq _ hih hos hoh hso hol
      have hsc : es = scanned := by simpa using heq
      subst hsc
      exact ⟨hih, hos, hoh, hso, hol⟩
    | cons e rest ih =>
      intro scanned idx st heq hidx hih hos hoh hso hol
      have hlt : idx < es.length := by rw [heq, hidx]; simp
      have hget : es[idx]'hlt = e := by
        have h1 : (scanned ++ e :: rest)[scanned.length]'(by simp) = e := by
          rw [List.getElem_append_right (Nat.le_refl _)]
          simp
        have h2 : es[idx]'hlt = (scanned ++ e :: rest)[scanned.length]'(by simp) := by
          subst hidx
          congr 1
        exact h2.trans h1
      have heq' : es = (scanned ++ [e]) ++ rest := by
        rw [heq, List.append_assoc]; rfl
      have hidx' : idx + 1 = (scanned ++ [e]).length := by
        simp [hidx]
      have hih' : (scanStep h src st e idx).inHash = countHash (scanned ++ [e]) h := by
        simp only [scanStep, countHash, List.countP_append, List.countP_cons, List.countP_nil, hih]
        split <;> omega
      have hos' : (scanStep h src st e idx).ofSource = countSource (scanned ++ [e]) src := by
        simp only [scanStep, countSource, List.countP_append, List.countP_cons, List.countP_nil, hos]
        split <;> omega
      have hoh' : OldestSpec es (scanned ++ [e]) (fun x => x.infoHash == h)
          (fun x => if x.source == src then 1 else 0) (scanStep h src st e idx).oldestInHash := by
        simp only [scanStep]
        cases hmatch : (e.infoHash == h) with
        | true =>
          simp only [↓reduceIte]
          have := oldest_offer_spec hoh hlt (by rw [hget]; exact hmatch)
          simpa [hget] using this
        | false =>
          simp only [Bool.false_eq_true, ↓reduceIte]
          exact oldest_skip_spec hoh hmatch
      have hso' : OldestSpec es (scanned ++ [e]) (fun x => x.source == src) (fun _ => 0)
          (scanStep h src st e idx).oldestOfSource := by
        simp only [scanStep]
        cases hmatch : (e.source == src) with
        | true =>
          simp only [↓reduceIte]
          have := oldest_offer_spec hso hlt (by rw [hget]; exact hmatch)
          simpa [hget] using this
        | false =>
          simp only [Bool.false_eq_true, ↓reduceIte]
          exact oldest_skip_spec hso hmatch
      have hol' : OldestSpec es (scanned ++ [e]) (fun _ => true)
          (fun x => 2 * x.held + (if x.source == src then 1 else 0))
          (scanStep h src st e idx).oldestOfLargest := by
        simp only [scanStep]
        have := oldest_offer_spec hol hlt rfl
        simpa [hget] using this
      exact ih (scanned ++ [e]) (idx + 1) (scanStep h src st e idx)
        heq' hidx' hih' hos' hoh' hso' hol'
  exact hgo es [] 0 {} rfl rfl rfl rfl
    (oldest_empty_spec es _ _) (oldest_empty_spec es _ _) (oldest_empty_spec es _ _)

private theorem exists_mem_of_countP_pos {α : Type} (xs : List α) (p : α → Bool)
    (hpos : 0 < xs.countP p) : ∃ x ∈ xs, p x = true := by
  induction xs with
  | nil => simp at hpos
  | cons a tl ih =>
    cases hp : p a with
    | true => exact ⟨a, List.Mem.head _, hp⟩
    | false =>
      simp only [List.countP_cons, hp, Bool.false_eq_true, ↓reduceIte, Nat.add_zero] at hpos
      obtain ⟨x, hx, hpx⟩ := ih hpos
      exact ⟨x, List.Mem.tail _ hx, hpx⟩

/-! ## Part (a): Eviction Termination in ≤ 2 Steps & Capacity Preservation -/

/-- Exact case analysis of `inTheWay` on any valid store. -/
theorem inTheWay_cases (lim : Limits) (s : PeerStore) (h : Hash) (src : Source)
    (hval : s.Valid lim) :
    (countHash s.entries h = lim.maxPerHash ∧
      ∃ idx, s.inTheWay lim h src = some idx ∧
        ∃ hlt : idx < s.entries.length, s.entries[idx].infoHash = h) ∨
    (countHash s.entries h < lim.maxPerHash ∧
      countSource s.entries src = lim.maxPerSource ∧
      ∃ idx, s.inTheWay lim h src = some idx ∧
        ∃ hlt : idx < s.entries.length, s.entries[idx].source = src) ∨
    (countHash s.entries h < lim.maxPerHash ∧
      countSource s.entries src < lim.maxPerSource ∧
      s.entries.length = lim.maxPeers ∧
      ∃ idx, s.inTheWay lim h src = some idx ∧
        ∃ hlt : idx < s.entries.length,
          ∀ e ∈ s.entries,
            2 * e.held + (if e.source == src then 1 else 0) ≤
            2 * s.entries[idx].held + (if s.entries[idx].source == src then 1 else 0)) ∨
    (countHash s.entries h < lim.maxPerHash ∧
      countSource s.entries src < lim.maxPerSource ∧
      s.entries.length < lim.maxPeers ∧
      s.inTheWay lim h src = none) := by
  have ⟨hih, hos, hoh, hso, hol⟩ := scanEntries_spec h src s.entries
  have hHb := hval.hashBound h
  have hSb := hval.sourceBound src
  have hLb := hval.lenBound
  by_cases hH : countHash s.entries h = lim.maxPerHash
  · left
    refine ⟨hH, ?_⟩
    have hpos : 0 < countHash s.entries h := hH ▸ lim.hHashPos
    obtain ⟨e0, he0, hp0⟩ := exists_mem_of_countP_pos s.entries (fun e => e.infoHash == h) hpos
    cases hidx : (scanEntries h src s.entries).oldestInHash.index with
    | none =>
      have hfalse := hoh.noneIff.mp hidx e0 he0
      rw [hp0] at hfalse; cases hfalse
    | some idx =>
      obtain ⟨hlt, hp, _, _, _⟩ := hoh.someProp idx hidx
      refine ⟨idx, ?_, hlt, eq_of_beq hp⟩
      simp [PeerStore.inTheWay, hih, hH, hidx]
  · have hHlt : countHash s.entries h < lim.maxPerHash := by omega
    have hHbeq : ((scanEntries h src s.entries).inHash == lim.maxPerHash) = false := by
      rw [hih]; exact beq_false_of_ne hH
    by_cases hS : countSource s.entries src = lim.maxPerSource
    · right; left
      refine ⟨hHlt, hS, ?_⟩
      have hpos : 0 < countSource s.entries src := hS ▸ lim.hSourcePos
      obtain ⟨e0, he0, hp0⟩ := exists_mem_of_countP_pos s.entries (fun e => e.source == src) hpos
      cases hidx : (scanEntries h src s.entries).oldestOfSource.index with
      | none =>
        have hfalse := hso.noneIff.mp hidx e0 he0
        rw [hp0] at hfalse; cases hfalse
      | some idx =>
        obtain ⟨hlt, hp, _, _, _⟩ := hso.someProp idx hidx
        refine ⟨idx, ?_, hlt, eq_of_beq hp⟩
        simp [PeerStore.inTheWay, hHbeq, hos, hS, hidx]
    · have hSlt : countSource s.entries src < lim.maxPerSource := by omega
      have hSbeq : ((scanEntries h src s.entries).ofSource == lim.maxPerSource) = false := by
        rw [hos]; exact beq_false_of_ne hS
      by_cases hL : s.entries.length = lim.maxPeers
      · right; right; left
        refine ⟨hHlt, hSlt, hL, ?_⟩
        have hpos : 0 < s.entries.length := by
          have := lim.hHashPos; have := lim.hHashLt; omega
        have he0 : s.entries[0]'hpos ∈ s.entries := List.getElem_mem hpos
        cases hidx : (scanEntries h src s.entries).oldestOfLargest.index with
        | none =>
          have hfalse := hol.noneIff.mp hidx (s.entries[0]'hpos) he0
          cases hfalse
        | some idx =>
          obtain ⟨hlt, _, hr, _, hmax⟩ := hol.someProp idx hidx
          refine ⟨idx, ?_, hlt, ?_⟩
          · simp [PeerStore.inTheWay, hHbeq, hSbeq, hL, hidx]
          · intro e he
            have := hmax e he rfl
            rwa [hr] at this
      · right; right; right
        have hLlt : s.entries.length < lim.maxPeers := by omega
        have hLbeq : (s.entries.length == lim.maxPeers) = false := beq_false_of_ne hL
        exact ⟨hHlt, hSlt, hLlt, by simp [PeerStore.inTheWay, hHbeq, hSbeq, hLbeq]⟩

/-- After `evictLoop lim 2`, `inTheWay` ALWAYS returns `none` and all three
    capacity bounds have strict room for one new entry (termination in ≤ 2 steps). -/
theorem evict_terminates_in_at_most_two_steps (lim : Limits) (s : PeerStore)
    (h : Hash) (src : Source) (hval : s.Valid lim) :
    let s' := s.evictLoop lim 2 h src
    s'.Valid lim ∧
    s'.inTheWay lim h src = none ∧
    countHash s'.entries h < lim.maxPerHash ∧
    countSource s'.entries src < lim.maxPerSource ∧
    s'.entries.length < lim.maxPeers := by
  have h1step_done : ∀ (t : PeerStore), t.Valid lim →
      countHash t.entries h < lim.maxPerHash →
      countSource t.entries src < lim.maxPerSource →
      t.entries.length < lim.maxPeers →
      t.inTheWay lim h src = none := by
    intro t ht hH hS hL
    rcases inTheWay_cases lim t h src ht with
      ⟨heq, _⟩ | ⟨_, heq, _⟩ | ⟨_, _, heq, _⟩ | ⟨_, _, _, hnone⟩
    · omega
    · omega
    · omega
    · exact hnone
  rcases inTheWay_cases lim s h src hval with
    ⟨hH, idx1, hway1, hlt1, hhash1⟩ |
    ⟨hHlt, hS, idx1, hway1, hlt1, hsrc1⟩ |
    ⟨hHlt, hSlt, hL, idx1, hway1, hlt1, _⟩ |
    ⟨hHlt, hSlt, hLlt, hnone⟩
  · -- Branch 1: hash full -> remove idx1 (with infoHash == h)
    let s1 := s.remove idx1
    have hval1 : s1.Valid lim := remove_preserves_valid lim s idx1 hval hlt1
    have hH1 : countHash s1.entries h < lim.maxPerHash := by
      have hrem := remove_countHash s idx1 h hlt1
      have hbeq : (s.entries[idx1].infoHash == h) = true := beq_iff_eq.mpr hhash1
      have hpos := lim.hHashPos
      simp only [hbeq, ↓reduceIte] at hrem
      simp only [s1]; omega
    have hL1 : s1.entries.length < lim.maxPeers := by
      have := remove_length s idx1 hlt1
      have := hval.lenBound
      have := lim.hHashPos; have := lim.hHashLt
      simp only [s1]; omega
    by_cases hS1 : countSource s1.entries src = lim.maxPerSource
    · -- Subcase 1b: source still full -> remove idx2 (2nd and final step)
      rcases inTheWay_cases lim s1 h src hval1 with
        ⟨heq, _⟩ | ⟨_, _, idx2, hway2, hlt2, hsrc2⟩ | ⟨_, _, heq, _⟩ | ⟨_, hSlt', _, _⟩
      · omega
      · let s2 := s1.remove idx2
        have hval2 : s2.Valid lim := remove_preserves_valid lim s1 idx2 hval1 hlt2
        have hH2 : countHash s2.entries h < lim.maxPerHash := by
          have := remove_countHash s1 idx2 h hlt2
          simp only [s2]; omega
        have hS2 : countSource s2.entries src < lim.maxPerSource := by
          have hrem := remove_countSource s1 idx2 src hlt2
          have hbeq : (s1.entries[idx2].source == src) = true := beq_iff_eq.mpr hsrc2
          have hpos := lim.hSourcePos
          simp only [hbeq, ↓reduceIte] at hrem
          simp only [s2]; omega
        have hL2 : s2.entries.length < lim.maxPeers := by
          have := remove_length s1 idx2 hlt2
          simp only [s2]; omega
        have hnone2 : s2.inTheWay lim h src = none := h1step_done s2 hval2 hH2 hS2 hL2
        have hev : s.evictLoop lim 2 h src = s2 := by
          simp [PeerStore.evictLoop, hway1, s1, hway2, s2]
        rw [hev]
        exact ⟨hval2, hnone2, hH2, hS2, hL2⟩
      · omega
      · omega
    · -- Subcase 1a/1c: source has room -> done in 1 step!
      have hS1lt : countSource s1.entries src < lim.maxPerSource := by
        have := hval1.sourceBound src; omega
      have hnone1 : s1.inTheWay lim h src = none := h1step_done s1 hval1 hH1 hS1lt hL1
      have hev : s.evictLoop lim 2 h src = s1 := by
        simp [PeerStore.evictLoop, hway1, s1, hnone1]
      rw [hev]
      exact ⟨hval1, hnone1, hH1, hS1lt, hL1⟩
  · -- Branch 2: hash has room, source full -> done in 1 step!
    let s1 := s.remove idx1
    have hval1 : s1.Valid lim := remove_preserves_valid lim s idx1 hval hlt1
    have hH1 : countHash s1.entries h < lim.maxPerHash := by
      have := remove_countHash s idx1 h hlt1
      simp only [s1]; omega
    have hS1 : countSource s1.entries src < lim.maxPerSource := by
      have hrem := remove_countSource s idx1 src hlt1
      have hbeq : (s.entries[idx1].source == src) = true := beq_iff_eq.mpr hsrc1
      have hpos := lim.hSourcePos
      simp only [hbeq, ↓reduceIte] at hrem
      simp only [s1]; omega
    have hL1 : s1.entries.length < lim.maxPeers := by
      have := remove_length s idx1 hlt1
      have := hval.lenBound; have := lim.hSourcePos; have := lim.hSourceLt
      simp only [s1]; omega
    have hnone1 : s1.inTheWay lim h src = none := h1step_done s1 hval1 hH1 hS1 hL1
    have hev : s.evictLoop lim 2 h src = s1 := by
      simp [PeerStore.evictLoop, hway1, s1, hnone1]
    rw [hev]
    exact ⟨hval1, hnone1, hH1, hS1, hL1⟩
  · -- Branch 3: hash and source have room, table full -> done in 1 step!
    let s1 := s.remove idx1
    have hval1 : s1.Valid lim := remove_preserves_valid lim s idx1 hval hlt1
    have hH1 : countHash s1.entries h < lim.maxPerHash := by
      have := remove_countHash s idx1 h hlt1
      simp only [s1]; omega
    have hS1 : countSource s1.entries src < lim.maxPerSource := by
      have := remove_countSource s idx1 src hlt1
      simp only [s1]; omega
    have hL1 : s1.entries.length < lim.maxPeers := by
      have := remove_length s idx1 hlt1
      have := lim.hHashPos; have := lim.hHashLt
      simp only [s1]; omega
    have hnone1 : s1.inTheWay lim h src = none := h1step_done s1 hval1 hH1 hS1 hL1
    have hev : s.evictLoop lim 2 h src = s1 := by
      simp [PeerStore.evictLoop, hway1, s1, hnone1]
    rw [hev]
    exact ⟨hval1, hnone1, hH1, hS1, hL1⟩
  · -- Branch 4: already room -> 0 steps!
    have hev : s.evictLoop lim 2 h src = s := by
      simp [PeerStore.evictLoop, hnone]
    rw [hev]
    exact ⟨hval, hnone, hHlt, hSlt, hLlt⟩

/-- Any extra fuel beyond 2 is a no-op: the `while` loop never runs a 3rd iteration. -/
theorem evictLoop_converges_at_two (lim : Limits) (fuel : Nat) (s : PeerStore)
    (h : Hash) (src : Source) (hval : s.Valid lim) :
    s.evictLoop lim (fuel + 2) h src = s.evictLoop lim 2 h src := by
  have hnoop : ∀ (n : Nat) (t : PeerStore), t.inTheWay lim h src = none →
      t.evictLoop lim n h src = t := by
    intro n
    induction n with
    | zero => intro t _; rfl
    | succ k _ => intro t hnone; simp [PeerStore.evictLoop, hnone]
  have hstep : ∀ (t : PeerStore), t.Valid lim →
      t.evictLoop lim (fuel + 2) h src = t.evictLoop lim 2 h src := by
    intro t ht
    have h2 := evict_terminates_in_at_most_two_steps lim t h src ht
    cases hway1 : t.inTheWay lim h src with
    | none =>
      simp [PeerStore.evictLoop, hway1]
    | some idx1 =>
      simp only [PeerStore.evictLoop, hway1] at h2 ⊢
      cases hway2 : (t.remove idx1).inTheWay lim h src with
      | none => rfl
      | some idx2 =>
        simp only [hway2] at h2 ⊢
        exact hnoop fuel _ h2.2.1
  exact hstep s hval

/-- `announce` preserves all 3 capacity bounds, denormalized `held` exactness,
    and `nextExpiry ≤ e.expiresAt`. -/
theorem announce_preserves_valid (lim : Limits) (s : PeerStore)
    (h : Hash) (src : Source) (peerId : Nat) (now ttl : Int)
    (hval : s.Valid lim) :
    (s.announce lim h src peerId now ttl).Valid lim := by
  let expiresAt := now + ttl
  let announces' := s.announces + 1
  let s1 : PeerStore := { s with announces := announces', nextExpiry := min s.nextExpiry expiresAt }
  have hval1 : s1.Valid lim := by
    refine ⟨hval.lenBound, hval.hashBound, hval.sourceBound, hval.heldExact, ?_⟩
    intro e he
    have := hval.nextExpiryLe e he
    exact Int.le_trans (Int.min_le_left _ _) this
  simp only [PeerStore.announce]
  cases hfind : s1.findIdx h src peerId with
  | some idx =>
    dsimp only
    split
    · rename_i hlt
      let old := s1.entries[idx]
      let upd : Entry := { old with number := announces', expiresAt := expiresAt }
      have hsetLen : (s1.entries.set idx upd).length = s1.entries.length := List.length_set
      have hsetCountP : ∀ (p : Entry → Bool), p upd = p old →
          (s1.entries.set idx upd).countP p = s1.entries.countP p := by
        intro p hp
        have horig := congrArg (List.countP p) (list_eq_take_getElem_drop s1.entries idx hlt)
        rw [set_eq_take_append_drop s1.entries idx upd hlt, horig]
        simp only [List.countP_append, List.countP_cons, List.countP_nil, Nat.zero_add]
        have hp' : p upd = p s1.entries[idx] := hp
        rw [hp']
      refine ⟨?_, ?_, ?_, ?_, ?_⟩
      · rw [hsetLen]; exact hval1.lenBound
      · intro h'
        show (s1.entries.set idx upd).countP (fun e => e.infoHash == h') ≤ lim.maxPerHash
        rw [hsetCountP _ rfl]
        exact hval1.hashBound h'
      · intro src'
        show (s1.entries.set idx upd).countP (fun e => e.source == src') ≤ lim.maxPerSource
        rw [hsetCountP _ rfl]
        exact hval1.sourceBound src'
      · intro e he
        show e.held = (s1.entries.set idx upd).countP (fun x => x.source == e.source)
        rw [hsetCountP _ rfl]
        rw [set_eq_take_append_drop s1.entries idx upd hlt] at he
        simp only [List.mem_append, List.mem_cons, List.not_mem_nil, or_false] at he
        rcases he with (h1 | h2) | h3
        · exact hval1.heldExact e (List.mem_of_mem_take h1)
        · rw [h2]; exact hval1.heldExact old (List.getElem_mem hlt)
        · exact hval1.heldExact e (List.mem_of_mem_drop h3)
      · intro e he
        rw [set_eq_take_append_drop s1.entries idx upd hlt] at he
        simp only [List.mem_append, List.mem_cons, List.not_mem_nil, or_false] at he
        rcases he with (h1 | h2) | h3
        · exact hval1.nextExpiryLe e (List.mem_of_mem_take h1)
        · rw [h2]; exact Int.min_le_right _ _
        · exact hval1.nextExpiryLe e (List.mem_of_mem_drop h3)
    · exact hval1
  | none =>
    dsimp only
    obtain ⟨hval2, _, hHlt, hSlt, hLlt⟩ := evict_terminates_in_at_most_two_steps lim s1 h src hval1
    let s2 := s1.evictLoop lim 2 h src
    let entry : Entry :=
      { infoHash := h, source := src, peerId := peerId, held := 0, number := announces', expiresAt := expiresAt }
    have hs2Next : s2.nextExpiry = s1.nextExpiry := by
      have hremNext : ∀ (t : PeerStore) (i : Nat), (t.remove i).nextExpiry = t.nextExpiry := by
        intro t i; simp only [PeerStore.remove]; split <;> rfl
      have hevNext : ∀ (n : Nat) (t : PeerStore), (t.evictLoop lim n h src).nextExpiry = t.nextExpiry := by
        intro n
        induction n with
        | zero => intro t; rfl
        | succ k ih =>
          intro t; simp only [PeerStore.evictLoop]
          split
          · rfl
          · rw [ih, hremNext]
      exact hevNext 2 s1
    refine ⟨?_, ?_, ?_, append_preserves_heldExact s2 entry hval2.heldExact, ?_⟩
    · rw [append_length]; dsimp only [s1, expiresAt, announces'] at hLlt; omega
    · intro h'
      rw [append_countHash]
      by_cases heq : h = h'
      · subst heq; simp only [beq_self_eq_true, ↓reduceIte]
        dsimp only [s1, expiresAt, announces'] at hHlt; omega
      · have hbeq : (h == h') = false := beq_false_of_ne heq
        simp only [hbeq, Bool.false_eq_true, ↓reduceIte, Nat.add_zero]
        exact hval2.hashBound h'
    · intro src'
      rw [append_countSource]
      by_cases heq : src = src'
      · subst heq; simp only [beq_self_eq_true, ↓reduceIte]
        dsimp only [s1, expiresAt, announces'] at hSlt; omega
      · have hbeq : (src == src') = false := beq_false_of_ne heq
        simp only [hbeq, Bool.false_eq_true, ↓reduceIte, Nat.add_zero]
        exact hval2.sourceBound src'
    · intro e he
      simp only [PeerStore.append] at he ⊢
      obtain ⟨orig, horig, heq⟩ := List.mem_map.mp he
      have hexp : e.expiresAt = orig.expiresAt := by
        rw [← heq]; split <;> rfl
      rw [hexp]
      simp only [List.mem_append, List.mem_cons, List.not_mem_nil, or_false] at horig
      rcases horig with hm | hentry
      · exact hval2.nextExpiryLe orig hm
      · rw [hentry, hs2Next]
        exact Int.min_le_right _ _

/-- `announce` preserves denormalized `held` exactness. -/
theorem announce_preserves_heldExact (lim : Limits) (s : PeerStore)
    (h : Hash) (src : Source) (peerId : Nat) (now ttl : Int)
    (hval : s.Valid lim) :
    HeldExact (s.announce lim h src peerId now ttl).entries :=
  (announce_preserves_valid lim s h src peerId now ttl hval).heldExact

private theorem set_expiresAt_preserves_valid (lim : Limits) (s : PeerStore)
    (idx : Nat) (newExp : Int) (hlt : idx < s.entries.length)
    (hlen : s.entries.length ≤ lim.maxPeers)
    (hhash : ∀ h, countHash s.entries h ≤ lim.maxPerHash)
    (hsrc : ∀ src, countSource s.entries src ≤ lim.maxPerSource)
    (hheld : HeldExact s.entries) :
    let upd := { s.entries[idx] with expiresAt := newExp }
    let es' := s.entries.set idx upd
    es'.length ≤ lim.maxPeers ∧
    (∀ h, countHash es' h ≤ lim.maxPerHash) ∧
    (∀ src, countSource es' src ≤ lim.maxPerSource) ∧
    HeldExact es' := by
  dsimp only
  let old := s.entries[idx]
  let upd := { old with expiresAt := newExp }
  have hsetCountP : ∀ (p : Entry → Bool), p upd = p old →
      (s.entries.set idx upd).countP p = s.entries.countP p := by
    intro p hp
    have horig := congrArg (List.countP p) (list_eq_take_getElem_drop s.entries idx hlt)
    rw [set_eq_take_append_drop s.entries idx upd hlt, horig]
    simp only [List.countP_append, List.countP_cons, List.countP_nil, Nat.zero_add]
    have hp' : p upd = p s.entries[idx] := hp
    rw [hp']
  refine ⟨by simpa using hlen, ?_, ?_, ?_⟩
  · intro h'; show (s.entries.set idx upd).countP (fun e => e.infoHash == h') ≤ lim.maxPerHash
    rw [hsetCountP _ rfl]; exact hhash h'
  · intro src'; show (s.entries.set idx upd).countP (fun e => e.source == src') ≤ lim.maxPerSource
    rw [hsetCountP _ rfl]; exact hsrc src'
  · intro e he
    show e.held = (s.entries.set idx upd).countP (fun x => x.source == e.source)
    rw [hsetCountP _ rfl]
    rw [set_eq_take_append_drop s.entries idx upd hlt] at he
    simp only [List.mem_append, List.mem_cons, List.not_mem_nil, or_false] at he
    rcases he with (h1 | h2) | h3
    · exact hheld e (List.mem_of_mem_take h1)
    · rw [h2]; exact hheld old (List.getElem_mem hlt)
    · exact hheld e (List.mem_of_mem_drop h3)

/-- Core invariant of `sweepLoop`: all entries at indices `j ≥ k` have already been
    clamped (`now < expiresAt ≤ latest`) and bounded below by `nextExpiry`, while
    capacity bounds and `HeldExact` hold throughout. -/
private theorem sweepLoop_preserves (lim : Limits) (now latest : Int) :
    ∀ (k : Nat) (s : PeerStore),
      k ≤ s.entries.length →
      s.entries.length ≤ lim.maxPeers →
      (∀ h, countHash s.entries h ≤ lim.maxPerHash) →
      (∀ src, countSource s.entries src ≤ lim.maxPerSource) →
      HeldExact s.entries →
      (∀ (j : Nat) (hj : j < s.entries.length), k ≤ j →
        now < s.entries[j].expiresAt ∧
        s.entries[j].expiresAt ≤ latest ∧
        s.nextExpiry ≤ s.entries[j].expiresAt) →
      let res := PeerStore.sweepLoop now latest k s
      res.Valid lim ∧
      ∀ e ∈ res.entries, now < e.expiresAt ∧ e.expiresAt ≤ latest := by
  intro k
  induction k with
  | zero =>
    intro s _ hlen hhash hsrc hheld htail
    simp only [PeerStore.sweepLoop]
    have hall : ∀ e ∈ s.entries, now < e.expiresAt ∧ e.expiresAt ≤ latest ∧ s.nextExpiry ≤ e.expiresAt := by
      intro e he
      obtain ⟨j, hj, hget⟩ := List.getElem_of_mem he
      rw [← hget]
      exact htail j hj (Nat.zero_le _)
    exact ⟨⟨hlen, hhash, hsrc, hheld, fun e he => (hall e he).2.2⟩,
           fun e he => ⟨(hall e he).1, (hall e he).2.1⟩⟩
  | succ k ih =>
    intro s hkLe hlen hhash hsrc hheld htail
    have hlt : k < s.entries.length := by omega
    simp only [PeerStore.sweepLoop, hlt, ↓reduceDIte]
    let e := s.entries[k]
    let clamped := min e.expiresAt latest
    let s1 : PeerStore := { s with entries := s.entries.set k { e with expiresAt := clamped } }
    obtain ⟨hlen1, hhash1, hsrc1, hheld1⟩ :=
      set_expiresAt_preserves_valid lim s k clamped hlt hlen hhash hsrc hheld
    have hs1Len : s1.entries.length = s.entries.length := List.length_set
    have hs1Tail : ∀ (j : Nat) (hj : j < s1.entries.length), k + 1 ≤ j →
        now < s1.entries[j].expiresAt ∧
        s1.entries[j].expiresAt ≤ latest ∧
        s1.nextExpiry ≤ s1.entries[j].expiresAt := by
      intro j hj hkj
      have hjk : k ≠ j := by omega
      have hget : s1.entries[j] = s.entries[j]'(by omega) := List.getElem_set_ne hjk hj
      rw [hget]
      exact htail j (by omega) hkj
    split
    · rename_i hexp
      let s2 := s1.remove k
      have hlt1 : k < s1.entries.length := by rw [hs1Len]; exact hlt
      have hs2Len : s2.entries.length = s1.entries.length - 1 := remove_length s1 k hlt1
      have hlen2 : s2.entries.length ≤ lim.maxPeers := by omega
      have hhash2 : ∀ h, countHash s2.entries h ≤ lim.maxPerHash := by
        intro h; rw [remove_countHash s1 k h hlt1]; exact Nat.le_trans (Nat.sub_le _ _) (hhash1 h)
      have hsrc2 : ∀ src, countSource s2.entries src ≤ lim.maxPerSource := by
        intro src; rw [remove_countSource s1 k src hlt1]; exact Nat.le_trans (Nat.sub_le _ _) (hsrc1 src)
      have hheld2 : HeldExact s2.entries := remove_preserves_heldExact s1 k hheld1 hlt1
      have hs2Next : s2.nextExpiry = s1.nextExpiry := by
        simp [s2, PeerStore.remove, hlt1]
      have hs2Tail : ∀ (j : Nat) (hj : j < s2.entries.length), k ≤ j →
          now < s2.entries[j].expiresAt ∧
          s2.entries[j].expiresAt ≤ latest ∧
          s2.nextExpiry ≤ s2.entries[j].expiresAt := by
        intro j hj hkj
        rw [hs2Next]
        -- In `swapRemove (s1.entries.map f) k`:
        -- `j = k` gets the last element `s1.entries[s1.length - 1]` (index `≥ k + 1`),
        -- `j > k` keeps `s1.entries[j]` (index `≥ k + 1`).
        -- Either way, its `expiresAt` equals some `s1.entries[m].expiresAt` with `m ≥ k + 1`!
        let gone := s1.entries[k].source
        let f : Entry → Entry := fun x => if x.source == gone then { x with held := x.held - 1 } else x
        have hfExp : ∀ x, (f x).expiresAt = x.expiresAt := by
          intro x; simp only [f]; split <;> rfl
        have hlastNe : k + 1 ≠ s1.entries.length := by omega
        have hbeqF : (k + 1 == s1.entries.length) = false := beq_false_of_ne hlastNe
        have hltDrop : k + 1 < (s1.entries.map f).length := by simp; omega
        have hj' : j < (s1.entries.map f).dropLast.length := by simp; omega
        have hs2Eq : s2.entries = ((s1.entries.map f).dropLast).set k
            ((s1.entries.map f)[(s1.entries.map f).length - 1]'(by simp; omega)) := by
          simp only [s2, PeerStore.remove, hlt1, ↓reduceDIte, swapRemove,
            List.length_map, hbeqF, Bool.false_eq_true, ↓reduceIte]
          exact dropLast_set_of_lt (s1.entries.map f) k _ hltDrop
        by_cases hjk : j = k
        · subst hjk
          have hget : s2.entries[j]'hj =
              (s1.entries.map f)[(s1.entries.map f).length - 1]'(by simp; omega) := by
            have h1 : ((((s1.entries.map f).dropLast).set j
                ((s1.entries.map f)[(s1.entries.map f).length - 1]'(by simp; omega)))[j]'(by simp; omega)) =
                (s1.entries.map f)[(s1.entries.map f).length - 1]'(by simp; omega) :=
              List.getElem_set_self (by simp; omega)
            simp only [hs2Eq]
            exact h1
          rw [hget]
          simp only [List.length_map, List.getElem_map, hfExp]
          exact hs1Tail (s1.entries.length - 1) (by omega) (by omega)
        · have hkj' : k + 1 ≤ j := by omega
          have hget : s2.entries[j]'hj = ((s1.entries.map f).dropLast)[j]'hj' := by
            have h1 : ((((s1.entries.map f).dropLast).set k
                ((s1.entries.map f)[(s1.entries.map f).length - 1]'(by simp; omega)))[j]'(by simp; omega)) =
                ((s1.entries.map f).dropLast)[j]'hj' :=
              List.getElem_set_ne (Ne.symm hjk) (by simp; omega)
            simp only [hs2Eq]
            exact h1
          rw [hget, List.getElem_dropLast, List.getElem_map, hfExp]
          exact hs1Tail j (by omega) hkj'
      exact ih s2 (by omega) hlen2 hhash2 hsrc2 hheld2 hs2Tail
    · rename_i hexp
      let s2 : PeerStore := { s1 with nextExpiry := min s1.nextExpiry clamped }
      have hgt : now < clamped := by dsimp only [clamped, e]; omega
      have hclLe : clamped ≤ latest := Int.min_le_right _ _
      have hs2Tail : ∀ (j : Nat) (hj : j < s2.entries.length), k ≤ j →
          now < s2.entries[j].expiresAt ∧
          s2.entries[j].expiresAt ≤ latest ∧
          s2.nextExpiry ≤ s2.entries[j].expiresAt := by
        intro j hj hkj
        by_cases hjk : j = k
        · subst hjk
          have hget : s2.entries[j] = { e with expiresAt := clamped } := by
            simp only [s2, s1]
            exact List.getElem_set_self hj
          rw [hget]
          exact ⟨hgt, hclLe, Int.min_le_right _ _⟩
        · have ⟨ha, hb, hc⟩ := hs1Tail j hj (by omega)
          exact ⟨ha, hb, Int.le_trans (Int.min_le_left _ _) hc⟩
      exact ih s2 (by rw [hs1Len]; omega) hlen1 hhash1 hsrc1 hheld1 hs2Tail

/-- `sweep` preserves `PeerStore.Valid` (all 3 capacity bounds, `HeldExact`, and `nextExpiryLe`). -/
theorem sweep_preserves_valid (lim : Limits) (s : PeerStore) (now ttl : Int)
    (hval : s.Valid lim) :
    (s.sweep now ttl).Valid lim := by
  simp only [PeerStore.sweep]
  split
  · exact hval
  · let s0 : PeerStore := { s with nextExpiry := maxExpirySentinel }
    exact (sweepLoop_preserves lim now (now + ttl) s0.entries.length s0
      (Nat.le_refl _) hval.lenBound hval.hashBound hval.sourceBound hval.heldExact
      (fun j hj hge => by omega)).1

/-- `sweep` preserves denormalized `held` exactness. -/
theorem sweep_preserves_heldExact (lim : Limits) (s : PeerStore) (now ttl : Int)
    (hval : s.Valid lim) :
    HeldExact (s.sweep now ttl).entries :=
  (sweep_preserves_valid lim s now ttl hval).heldExact

/-! ## Part (c): Non-Monotonic Clock `sweep` Skip-Guard Analysis (`peer_store.zig:179-195`) -/

/-- Expiry soundness of the skip-guard: whenever `now < next_expiry`, NO entry in
    the store has expired (`e.expiresAt ≤ now`), even after arbitrary clock jumps. -/
theorem sweep_skip_guard_no_expired (lim : Limits) (s : PeerStore) (now : Int)
    (hval : s.Valid lim) (hlt : now < s.nextExpiry) :
    ∀ e ∈ s.entries, now < e.expiresAt := by
  intro e he
  exact Int.lt_of_lt_of_le hlt (hval.nextExpiryLe e he)

/-- Postcondition whenever the `sweep` body executes (guard does not skip):
    every surviving entry satisfies `now < e.expiresAt ≤ now + ttl`. -/
theorem sweep_body_postcondition (lim : Limits) (s : PeerStore) (now ttl : Int)
    (hval : s.Valid lim) (hnoskip : ¬(now < s.nextExpiry ∧ s.nextExpiry ≤ now + ttl)) :
    ∀ e ∈ (s.sweep now ttl).entries, now < e.expiresAt ∧ e.expiresAt ≤ now + ttl := by
  have hguard : (decide (now < s.nextExpiry) && decide (s.nextExpiry ≤ now + ttl)) = false := by
    cases h : (decide (now < s.nextExpiry) && decide (s.nextExpiry ≤ now + ttl)) with
    | false => rfl
    | true =>
      simp only [Bool.and_eq_true, decide_eq_true_eq] at h
      exact False.elim (hnoskip h)
  simp only [PeerStore.sweep, hguard, Bool.false_eq_true, ↓reduceIte]
  let s0 : PeerStore := { s with nextExpiry := maxExpirySentinel }
  exact (sweepLoop_preserves lim now (now + ttl) s0.entries.length s0
    (Nat.le_refl _) hval.lenBound hval.hashBound hval.sourceBound hval.heldExact
    (fun j hj hge => by omega)).2

/-- **REAL FINDING (`src/dht/peer_store.zig:182`)**:
    When the clock steps backward, `now < next_expiry ∧ next_expiry ≤ now + ttl`
    is NOT sufficient to guarantee `∀ e ∈ entries, e.expiresAt ≤ now + ttl`!
    Constructed via two normal `announce` calls on `defaultLimits` (`ttl = 1800`):
    - Peer 1 announces at `t = 1000` → `expiresAt = 2800`
    - Peer 2 announces at `t = 2000` → `expiresAt = 3800`, `nextExpiry = 2800` (exact min!)
    - Clock jumps backward to `now = 1500` (`latest = 3300`):
      `1500 < 2800 ∧ 2800 ≤ 3300` holds, so `sweep(1500)` skips early and leaves
      Peer 2 with `expiresAt = 3800 > 3300 = now + ttl` unclamped! -/
theorem sweep_skip_guard_backward_clock_bug_witness :
    let s1 := (({} : PeerStore).announce defaultLimits 1 1 1 1000 defaultTtlSecs)
    let s2 := s1.announce defaultLimits 2 2 2 2000 defaultTtlSecs
    let now : Int := 1500
    s2.Valid defaultLimits ∧
    (∀ e ∈ s2.entries, s2.nextExpiry ≤ e.expiresAt) ∧
    (∃ e ∈ s2.entries, e.expiresAt = s2.nextExpiry) ∧
    now < s2.nextExpiry ∧
    s2.nextExpiry ≤ now + defaultTtlSecs ∧
    s2.sweep now defaultTtlSecs = s2 ∧
    ∃ e ∈ (s2.sweep now defaultTtlSecs).entries, now + defaultTtlSecs < e.expiresAt := by
  let s1 := (({} : PeerStore).announce defaultLimits 1 1 1 1000 defaultTtlSecs)
  let s2 := s1.announce defaultLimits 2 2 2 2000 defaultTtlSecs
  have hval1 : s1.Valid defaultLimits :=
    announce_preserves_valid defaultLimits {} 1 1 1 1000 defaultTtlSecs (peerStore_empty_valid defaultLimits)
  have hval2 : s2.Valid defaultLimits :=
    announce_preserves_valid defaultLimits s1 2 2 2 2000 defaultTtlSecs hval1
  refine ⟨hval2, hval2.nextExpiryLe, ?_, ?_, ?_, ?_, ?_⟩
  · exact ⟨{ infoHash := 1, source := 1, peerId := 1, held := 1, number := 1, expiresAt := 2800 },
      by decide, by decide⟩
  · decide
  · decide
  · decide
  · exact ⟨{ infoHash := 2, source := 2, peerId := 2, held := 1, number := 2, expiresAt := 3800 },
      by decide, by decide⟩

/-- Repaired skip-guard soundness: if the store ALSO tracks an upper bound `maxExpiry`
    (`∀ e ∈ entries, e.expiresAt ≤ maxExpiry`) and guards with `now < nextExpiry ∧ maxExpiry ≤ now + ttl`,
    then skipping `sweep` guarantees BOTH no expired entries AND no entry exceeding `now + ttl`. -/
theorem sweep_skip_guard_sound_with_max_expiry (lim : Limits) (s : PeerStore)
    (maxExpiry now ttl : Int) (hval : s.Valid lim)
    (hmax : ∀ e ∈ s.entries, e.expiresAt ≤ maxExpiry)
    (hlo : now < s.nextExpiry) (hhi : maxExpiry ≤ now + ttl) :
    ∀ e ∈ s.entries, now < e.expiresAt ∧ e.expiresAt ≤ now + ttl := by
  intro e he
  exact ⟨sweep_skip_guard_no_expired lim s now hval hlo e he,
         Int.le_trans (hmax e he) hhi⟩

/-! ## Part (d): Adversarial Anti-Starvation Source-Isolation Theorem -/

/-- When the table is full (and neither per-hash nor per-source cap is hit),
    `inTheWay`'s scoring rule `2 * held + is_own` strictly selects a victim from
    a source holding the maximum number of entries across the entire table. -/
theorem inTheWay_table_full_evicts_max_held (lim : Limits) (s : PeerStore)
    (h : Hash) (src : Source) (hval : s.Valid lim)
    (hHlt : countHash s.entries h < lim.maxPerHash)
    (hSlt : countSource s.entries src < lim.maxPerSource)
    (hFull : s.entries.length = lim.maxPeers) :
    ∃ idx, s.inTheWay lim h src = some idx ∧
      ∃ hlt : idx < s.entries.length,
        ∀ e ∈ s.entries, e.held ≤ s.entries[idx].held := by
  rcases inTheWay_cases lim s h src hval with
    ⟨hEq, _⟩ | ⟨_, hEq, _⟩ | ⟨_, _, _, idx, hway, hlt, hmax⟩ | ⟨_, _, hLt, _⟩
  · omega
  · omega
  · refine ⟨idx, hway, hlt, ?_⟩
    intro e he
    have hrank := hmax e he
    by_cases h1 : (e.source == src) = true <;>
    by_cases h2 : (s.entries[idx].source == src) = true <;>
    simp [h1, h2] at hrank <;> omega
  · omega

/-- Anti-Starvation Source Isolation: on a full table (with per-hash and per-source
    room), ANY minority source whose `held` is strictly below the maximum `held` in
    the table can NEVER have any of its entries evicted by a flooding source. -/
theorem minority_source_never_evicted (lim : Limits) (s : PeerStore)
    (h : Hash) (src : Source) (hval : s.Valid lim)
    (hHlt : countHash s.entries h < lim.maxPerHash)
    (hSlt : countSource s.entries src < lim.maxPerSource)
    (hFull : s.entries.length = lim.maxPeers)
    (minorityEntry floodEntry : Entry)
    (hminMem : minorityEntry ∈ s.entries)
    (hfloodMem : floodEntry ∈ s.entries)
    (hstrict : minorityEntry.held < floodEntry.held) :
    ∃ idx, s.inTheWay lim h src = some idx ∧
      ∃ hlt : idx < s.entries.length,
        s.entries[idx].source ≠ minorityEntry.source ∧
        countSource (s.remove idx).entries minorityEntry.source =
          countSource s.entries minorityEntry.source := by
  obtain ⟨idx, hway, hlt, hmaxHeld⟩ :=
    inTheWay_table_full_evicts_max_held lim s h src hval hHlt hSlt hFull
  have hfloodLe : floodEntry.held ≤ s.entries[idx].held := hmaxHeld floodEntry hfloodMem
  have hsrcNe : s.entries[idx].source ≠ minorityEntry.source := by
    intro hsame
    have hvHeld := hval.heldExact s.entries[idx] (List.getElem_mem hlt)
    have hmHeld := hval.heldExact minorityEntry hminMem
    rw [hsame] at hvHeld
    omega
  have hcnt : countSource (s.remove idx).entries minorityEntry.source =
      countSource s.entries minorityEntry.source := by
    rw [remove_countSource s idx minorityEntry.source hlt]
    have hbeq : (s.entries[idx].source == minorityEntry.source) = false := beq_false_of_ne hsrcNe
    simp [hbeq]
  exact ⟨idx, hway, hlt, hsrcNe, hcnt⟩

/-! ## Part (e): Non-Vacuity Bug Witness (Naive Global FIFO Eviction) -/

/-- Naive global FIFO victim selector: picks the entry with lowest `number`,
    ignoring `held`. -/
def naiveFifoVictim (es : List Entry) : Option Nat :=
  let rec go (xs : List Entry) (idx : Nat) (best : Oldest) : Option Nat :=
    match xs with
    | [] => best.index
    | e :: rest => go rest (idx + 1) (best.offer 0 e.number idx)
  go es 0 {}

/-- Toy limits (`maxPeers = 4, maxPerHash = 2, maxPerSource = 3`) for the FIFO witness. -/
def toyLimits : Limits where
  maxPeers := 4
  maxPerHash := 2
  maxPerSource := 3
  hHashLt := by decide
  hSourceLt := by decide
  hHashPos := by decide
  hSourcePos := by decide

/-- Non-vacuity bug witness: on a full store where minority source `1` holds 1 oldest
    entry and flooding source `2` holds 3 newer entries, naive global FIFO evicts
    minority source `1`'s sole entry (starving it to 0), whereas `PeerStore.inTheWay`
    evicts flooding source `2`'s oldest entry and leaves minority source `1` intact. -/
theorem naive_fifo_starves_minority_source :
    let eMin : Entry := { infoHash := 10, source := 1, peerId := 1, held := 1, number := 1, expiresAt := 2000 }
    let eF1  : Entry := { infoHash := 20, source := 2, peerId := 1, held := 3, number := 2, expiresAt := 2000 }
    let eF2  : Entry := { infoHash := 21, source := 2, peerId := 2, held := 3, number := 3, expiresAt := 2000 }
    let eF3  : Entry := { infoHash := 22, source := 2, peerId := 3, held := 3, number := 4, expiresAt := 2000 }
    let store : PeerStore := { entries := [eMin, eF1, eF2, eF3], nextExpiry := 2000, announces := 4 }
    store.Valid toyLimits ∧
    naiveFifoVictim store.entries = some 0 ∧
    countSource (store.remove 0).entries 1 = 0 ∧
    store.inTheWay toyLimits 99 3 = some 1 ∧
    countSource (store.remove 1).entries 1 = 1 := by
  let eMin : Entry := { infoHash := 10, source := 1, peerId := 1, held := 1, number := 1, expiresAt := 2000 }
  let eF1  : Entry := { infoHash := 20, source := 2, peerId := 1, held := 3, number := 2, expiresAt := 2000 }
  let eF2  : Entry := { infoHash := 21, source := 2, peerId := 2, held := 3, number := 3, expiresAt := 2000 }
  let eF3  : Entry := { infoHash := 22, source := 2, peerId := 3, held := 3, number := 4, expiresAt := 2000 }
  let store : PeerStore := { entries := [eMin, eF1, eF2, eF3], nextExpiry := 2000, announces := 4 }
  have hvalid : store.Valid toyLimits := by
    refine ⟨by decide, ?_, ?_, ?_, ?_⟩
    · intro h
      by_cases h1 : h = 10
      · subst h1; decide
      · by_cases h2 : h = 20
        · subst h2; decide
        · by_cases h3 : h = 21
          · subst h3; decide
          · by_cases h4 : h = 22
            · subst h4; decide
            · have b1 : (10 == h) = false := beq_false_of_ne (Ne.symm h1)
              have b2 : (20 == h) = false := beq_false_of_ne (Ne.symm h2)
              have b3 : (21 == h) = false := beq_false_of_ne (Ne.symm h3)
              have b4 : (22 == h) = false := beq_false_of_ne (Ne.symm h4)
              simp [store, eMin, eF1, eF2, eF3, toyLimits, countHash, b1, b2, b3, b4]
    · intro src
      by_cases h1 : src = 1
      · subst h1; decide
      · by_cases h2 : src = 2
        · subst h2; decide
        · have b1 : (1 == src) = false := beq_false_of_ne (Ne.symm h1)
          have b2 : (2 == src) = false := beq_false_of_ne (Ne.symm h2)
          simp [store, eMin, eF1, eF2, eF3, toyLimits, countSource, b1, b2]
    · intro e he
      simp only [store, List.mem_cons, List.not_mem_nil, or_false] at he
      rcases he with rfl | rfl | rfl | rfl <;> decide
    · intro e he
      simp only [store, List.mem_cons, List.not_mem_nil, or_false] at he
      rcases he with rfl | rfl | rfl | rfl <;> decide
  exact ⟨hvalid, rfl, rfl, rfl, rfl⟩

end Varuna.DhtPeerStore
