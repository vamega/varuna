-- @provenance: commit=c932d447 files=[src/torrent/merkle.zig, src/net/hash_exchange.zig, src/torrent/missing_hashes.zig] symbols=[MerkleTree, Climb, Hashes, Request, MissingHashes]

/-!
# BEP 52 Merkle Tree, Streaming `Climb`, Omitted-Uncle Proofs & `MissingHashes`

Pure stdlib Lean 4 proofs for Varuna's BitTorrent v2 (BEP 52) Merkle machinery:
- `src/torrent/merkle.zig`: bottom-up level-order `MerkleTree`, streaming `Climb`
  accumulator, and `emptyPieceHash` zero-hash tower padding.
- `src/net/hash_exchange.zig`: `Request`, `Hashes`, `encodeHashes`, and
  `Hashes.root` with BEP 52 omitted-uncle accounting.
- `src/torrent/missing_hashes.zig`: `MissingHashes` 512-piece range partition
  and power-of-2 tail padding alignment.
-/

namespace Varuna.Merkle

/-! ## Section 1: Abstract Binary Merkle Tree (Bottom-Up Level-Order vs Indexed Nodes) -/

section MerkleCore

variable {Hash : Type}

/-- One level-order pairing pass, mirroring `merkle.zig:51-59`. -/
def pairLayer (H : Hash → Hash → Hash) : List Hash → List Hash
  | a :: b :: rest => H a b :: pairLayer H rest
  | _ => []

/-- Apply `k` bottom-up pairing passes (`tree.layers[k]` in `MerkleTree`). -/
def layerAt (H : Hash → Hash → Hash) : Nat → List Hash → List Hash
  | 0, xs => xs
  | k + 1, xs => layerAt H k (pairLayer H xs)

/-- Recursive node value at height `l` above the leaves and index `i` in that layer. -/
def treeNode (H : Hash → Hash → Hash) (leaf : Nat → Hash) : Nat → Nat → Hash
  | 0, i => leaf i
  | l + 1, i => H (treeNode H leaf l (2 * i)) (treeNode H leaf l (2 * i + 1))

theorem pairLayer_length (H : Hash → Hash → Hash) :
    ∀ xs : List Hash, (pairLayer H xs).length = xs.length / 2
  | [] => by simp [pairLayer]
  | [_] => by simp [pairLayer]
  | _ :: _ :: rest => by
      simp only [pairLayer, List.length_cons]
      rw [pairLayer_length H rest]
      omega

theorem pairLayer_append (H : Hash → Hash → Hash) :
    ∀ (xs ys : List Hash), xs.length % 2 = 0 →
      pairLayer H (xs ++ ys) = pairLayer H xs ++ pairLayer H ys
  | [], _, _ => rfl
  | [_], _, h => by simp at h
  | a :: b :: rest, ys, h => by
      simp only [List.cons_append, pairLayer]
      congr 1
      apply pairLayer_append
      simp only [List.length_cons] at h
      omega

theorem pairLayer_getElem (H : Hash → Hash → Hash) :
    ∀ (xs : List Hash) (i : Nat) (hi : i < (pairLayer H xs).length),
      (pairLayer H xs)[i] =
        H (xs[2 * i]'(by rw [pairLayer_length] at hi; omega))
          (xs[2 * i + 1]'(by rw [pairLayer_length] at hi; omega))
  | [], _, hi => by simp [pairLayer] at hi
  | [_], _, hi => by simp [pairLayer] at hi
  | a :: b :: rest, 0, _ => rfl
  | a :: b :: rest, i + 1, hi => by
      simp only [pairLayer, List.getElem_cons_succ]
      have hi' : i < (pairLayer H rest).length := by
        simp only [pairLayer, List.length_cons] at hi
        omega
      have ih := pairLayer_getElem H rest i hi'
      simpa [Nat.mul_add] using ih

theorem layerAt_succ_right (H : Hash → Hash → Hash) :
    ∀ (k : Nat) (xs : List Hash),
      layerAt H (k + 1) xs = pairLayer H (layerAt H k xs)
  | 0, _ => rfl
  | k + 1, xs => layerAt_succ_right H k (pairLayer H xs)

theorem layerAt_length (H : Hash → Hash → Hash) :
    ∀ (k : Nat) (xs : List Hash), (layerAt H k xs).length = xs.length / 2 ^ k
  | 0, xs => by simp [layerAt]
  | k + 1, xs => by
      rw [layerAt_succ_right, pairLayer_length, layerAt_length H k xs, Nat.div_div_eq_div_mul,
          Nat.pow_succ]

theorem layerAt_length_pow2 (H : Hash → Hash → Hash) {h k : Nat} {xs : List Hash}
    (hlen : xs.length = 2 ^ h) (hk : k ≤ h) :
    (layerAt H k xs).length = 2 ^ (h - k) := by
  rw [layerAt_length, hlen]
  have hsplit : 2 ^ h = 2 ^ (h - k) * 2 ^ k := by
    rw [← Nat.pow_add]
    congr 1
    omega
  rw [hsplit]
  exact Nat.mul_div_cancel _ (Nat.two_pow_pos k)

theorem layerAt_root_length (H : Hash → Hash → Hash) {h : Nat} {xs : List Hash}
    (hlen : xs.length = 2 ^ h) :
    (layerAt H h xs).length = 1 := by
  simpa using layerAt_length_pow2 H hlen (Nat.le_refl h)

/-- Bottom-up level-order Merkle root of `2^h` leaves (`MerkleTree.root` in `merkle.zig:75`). -/
def merkleRoot (H : Hash → Hash → Hash) (h : Nat) (leaves : List Hash)
    (hlen : leaves.length = 2 ^ h) : Hash :=
  (layerAt H h leaves)[0]'(by rw [layerAt_root_length H hlen]; omega)

theorem getElem_of_list_eq {α : Type} {xs ys : List α} (heq : xs = ys)
    (i : Nat) (hx : i < xs.length) (hy : i < ys.length) :
    xs[i]'hx = ys[i]'hy := by
  subst heq; rfl

theorem layerAt_ofFn_getElem (H : Hash → Hash → Hash) (leaf : Nat → Hash) :
    ∀ (k h : Nat) (hk : k ≤ h) (i : Nat) (hi : i < 2 ^ (h - k)),
      (layerAt H k (List.ofFn (fun j : Fin (2 ^ h) => leaf j.val)))[i]'(by
          rw [layerAt_length_pow2 H (List.length_ofFn) hk]; exact hi) =
        treeNode H leaf k i
  | 0, h, _, i, hi => by
      simp [layerAt, treeNode]
  | k + 1, h, hk, i, hi => by
      have hk' : k ≤ h := by omega
      have hlen : (layerAt H k (List.ofFn (fun j : Fin (2 ^ h) => leaf j.val))).length = 2 ^ (h - k) :=
        layerAt_length_pow2 H List.length_ofFn hk'
      have hpow2 : 2 ^ (h - k) = 2 ^ (h - (k + 1)) * 2 := by
        have : h - k = (h - (k + 1)) + 1 := by omega
        rw [this, Nat.pow_succ]
      have hi_pair : i < (pairLayer H (layerAt H k (List.ofFn (fun j : Fin (2 ^ h) => leaf j.val)))).length := by
        rw [pairLayer_length, hlen, hpow2, Nat.mul_div_cancel _ (by omega)]
        exact hi
      have h_eq : layerAt H (k + 1) (List.ofFn (fun j : Fin (2 ^ h) => leaf j.val)) =
          pairLayer H (layerAt H k (List.ofFn (fun j : Fin (2 ^ h) => leaf j.val))) :=
        layerAt_succ_right H k _
      have h2i : 2 * i < 2 ^ (h - k) := by omega
      have h2i1 : 2 * i + 1 < 2 ^ (h - k) := by omega
      calc
        (layerAt H (k + 1) (List.ofFn (fun j : Fin (2 ^ h) => leaf j.val)))[i]'(by
            rw [layerAt_length_pow2 H List.length_ofFn hk]; exact hi)
          = (pairLayer H (layerAt H k (List.ofFn (fun j : Fin (2 ^ h) => leaf j.val))))[i]'hi_pair :=
            getElem_of_list_eq h_eq i _ hi_pair
        _ = H ((layerAt H k (List.ofFn (fun j : Fin (2 ^ h) => leaf j.val)))[2 * i]'(by rw [hlen]; exact h2i))
              ((layerAt H k (List.ofFn (fun j : Fin (2 ^ h) => leaf j.val)))[2 * i + 1]'(by rw [hlen]; exact h2i1)) :=
            pairLayer_getElem H _ i hi_pair
        _ = treeNode H leaf (k + 1) i := by
            simp only [treeNode]
            rw [layerAt_ofFn_getElem H leaf k h hk' (2 * i) h2i,
                layerAt_ofFn_getElem H leaf k h hk' (2 * i + 1) h2i1]

/-- Bottom-up `merkleRoot` over `2^h` leaves equals the recursive `treeNode H leaf h 0`. -/
theorem merkleRoot_ofFn (H : Hash → Hash → Hash) (leaf : Nat → Hash) (h : Nat) :
    merkleRoot H h (List.ofFn (fun j : Fin (2 ^ h) => leaf j.val)) List.length_ofFn =
      treeNode H leaf h 0 := by
  unfold merkleRoot
  simpa using layerAt_ofFn_getElem H leaf h h (Nat.le_refl h) 0 (by simp)

/-- For any list `leaves` of length `2^h`, its `merkleRoot` equals `treeNode` over its elements. -/
theorem merkleRoot_eq_treeNode (H : Hash → Hash → Hash) {h : Nat} (leaves : List Hash)
    (hlen : leaves.length = 2 ^ h) (fallback : Hash) :
    merkleRoot H h leaves hlen = treeNode H (fun j => leaves.getD j fallback) h 0 := by
  have hof : leaves = List.ofFn (fun j : Fin (2 ^ h) => leaves.getD j.val fallback) := by
    apply List.ext_getElem
    · rw [List.length_ofFn, hlen]
    · intro i hi1 _
      rw [List.getElem_ofFn]
      simp [List.getD_eq_getElem?_getD, hi1]
  have hroot := merkleRoot_ofFn H (fun j => leaves.getD j fallback) h
  unfold merkleRoot at hroot ⊢
  calc
    (layerAt H h leaves)[0]'(by rw [layerAt_root_length H hlen]; omega)
      = (layerAt H h (List.ofFn (fun j : Fin (2 ^ h) => leaves.getD j.val fallback)))[0]'(by
          rw [layerAt_root_length H List.length_ofFn]; omega) :=
        getElem_of_list_eq (congrArg (layerAt H h) hof) 0 _ _
    _ = treeNode H (fun j => leaves.getD j fallback) h 0 := hroot

theorem layerAt_append_pow2 (H : Hash → Hash → Hash) :
    ∀ (k : Nat) (xs ys : List Hash),
      2 ^ k ∣ xs.length →
      layerAt H k (xs ++ ys) = layerAt H k xs ++ layerAt H k ys
  | 0, xs, ys, _ => rfl
  | k + 1, xs, ys, hdvd => by
      have heven : xs.length % 2 = 0 := by
        obtain ⟨m, hm⟩ := hdvd
        rw [hm, Nat.pow_succ, Nat.mul_assoc, Nat.mul_comm 2 m, ← Nat.mul_assoc]
        exact Nat.mul_mod_left _ 2
      simp only [layerAt]
      rw [pairLayer_append H xs ys heven]
      apply layerAt_append_pow2 H k
      rw [pairLayer_length]
      obtain ⟨m, hm⟩ := hdvd
      rw [hm, Nat.pow_succ, Nat.mul_assoc, Nat.mul_comm 2 m, ← Nat.mul_assoc,
          Nat.mul_div_cancel _ (by omega)]
      exact ⟨m, rfl⟩

/-- Splitting equation for bottom-up `merkleRoot`. -/
theorem merkleRoot_append (H : Hash → Hash → Hash) {k : Nat}
    (left right : List Hash) (hl : left.length = 2 ^ k) (hr : right.length = 2 ^ k) :
    merkleRoot H (k + 1) (left ++ right)
        (by rw [List.length_append, hl, hr, Nat.pow_succ]; omega) =
      H (merkleRoot H k left hl) (merkleRoot H k right hr) := by
  have hlayer : layerAt H (k + 1) (left ++ right) =
      pairLayer H (layerAt H k left ++ layerAt H k right) := by
    rw [layerAt_succ_right, layerAt_append_pow2 H k left right (by rw [hl]; exact Nat.dvd_refl _)]
  have hl1 : (layerAt H k left).length = 1 := layerAt_root_length H hl
  have hr1 : (layerAt H k right).length = 1 := layerAt_root_length H hr
  have hpair_gen : ∀ (xs ys : List Hash) (hx : xs.length = 1) (hy : ys.length = 1),
      pairLayer H (xs ++ ys) = [H (xs[0]'(by omega)) (ys[0]'(by omega))] := by
    intro xs ys hx hy
    match xs, hx, ys, hy with
    | [a], _, [b], _ => rfl
  have hpair := hpair_gen (layerAt H k left) (layerAt H k right) hl1 hr1
  unfold merkleRoot
  exact getElem_of_list_eq (hlayer.trans hpair) 0 _ (by simp)

/-! ## Section 2: Streaming `Climb` == Bottom-Up `MerkleTree` (`merkle.zig:159-176`) -/

/-- Number of trailing 1-bits of `n` (`@ctz(~self.count)` in `merkle.zig:166`). -/
def trailingOnes (n : Nat) : Nat :=
  if n % 2 = 1 then 1 + trailingOnes (n / 2) else 0
termination_by n

/-- Number of trailing 0-bits of `n` (`@ctz(self.count)` in `merkle.zig:174`). -/
def trailingZeros (n : Nat) : Nat :=
  if n = 0 then 0
  else if n % 2 = 0 then 1 + trailingZeros (n / 2)
  else 0
termination_by n

theorem trailingZeros_pow2 : ∀ k : Nat, trailingZeros (2 ^ k) = k
  | 0 => by simp [trailingZeros]
  | k + 1 => by
      unfold trailingZeros
      have heven : 2 ^ (k + 1) % 2 = 0 := by rw [Nat.pow_succ]; omega
      have hdiv : 2 ^ (k + 1) / 2 = 2 ^ k := by rw [Nat.pow_succ]; exact Nat.mul_div_cancel _ (by omega)
      simp only [heven, ↓reduceIte, hdiv, trailingZeros_pow2 k]
      simp [Nat.add_comm]

theorem trailingOnes_lt_pow2 : ∀ (k n : Nat), n < 2 ^ k → trailingOnes n ≤ k
  | 0, n, hn => by
      have : n = 0 := by simp at hn; omega
      subst this; simp [trailingOnes]
  | k + 1, n, hn => by
      unfold trailingOnes
      split
      · have hdiv : n / 2 < 2 ^ k := by rw [Nat.pow_succ] at hn; omega
        have ih := trailingOnes_lt_pow2 k (n / 2) hdiv
        omega
      · omega

theorem bit_below_trailingOnes (n j : Nat) (hj : j < trailingOnes n) :
    (n / 2 ^ j) % 2 = 1 := by
  unfold trailingOnes at hj
  split at hj
  · rename_i hodd
    cases j with
    | zero => simpa using hodd
    | succ j' =>
        have hlt : n / 2 < n := by omega
        have hj' : j' < trailingOnes (n / 2) := by omega
        have ih := bit_below_trailingOnes (n / 2) j' hj'
        rwa [Nat.pow_succ', ← Nat.div_div_eq_div_mul]
  · omega
termination_by n

theorem bit_at_trailingOnes (n : Nat) :
    (n / 2 ^ trailingOnes n) % 2 = 0 := by
  unfold trailingOnes
  split
  · rename_i hodd
    have hlt : n / 2 < n := by omega
    have ih := bit_at_trailingOnes (n / 2)
    rw [Nat.add_comm 1, Nat.pow_succ', ← Nat.div_div_eq_div_mul]
    exact ih
  · rename_i heven
    simp only [Nat.pow_zero, Nat.div_one]
    omega
termination_by n

theorem div_pow2_succ_trailingOnes (n j : Nat) (hj : j < trailingOnes n) :
    n / 2 ^ j = 2 * (n / 2 ^ (j + 1)) + 1 := by
  have hbit := bit_below_trailingOnes n j hj
  have hdiv : n / 2 ^ (j + 1) = (n / 2 ^ j) / 2 := by
    rw [Nat.pow_succ, Nat.div_div_eq_div_mul]
  omega

theorem succ_div_pow2_at_trailingOnes (n : Nat) :
    (n + 1) / 2 ^ trailingOnes n = n / 2 ^ trailingOnes n + 1 := by
  unfold trailingOnes
  split
  · rename_i hodd
    have hlt : n / 2 < n := by omega
    have hsucc : (n + 1) / 2 = n / 2 + 1 := by omega
    rw [Nat.add_comm 1, Nat.pow_succ', ← Nat.div_div_eq_div_mul, ← Nat.div_div_eq_div_mul, hsucc]
    exact succ_div_pow2_at_trailingOnes (n / 2)
  · simp
termination_by n

theorem succ_div_pow2_above_trailingOnes (n j : Nat) (hj : trailingOnes n < j) :
    (n + 1) / 2 ^ j = n / 2 ^ j := by
  unfold trailingOnes at hj
  split at hj
  · rename_i hodd
    cases j with
    | zero => omega
    | succ j' =>
        have hlt : n / 2 < n := by omega
        have hsucc : (n + 1) / 2 = n / 2 + 1 := by omega
        rw [Nat.pow_succ', ← Nat.div_div_eq_div_mul, ← Nat.div_div_eq_div_mul, hsucc]
        exact succ_div_pow2_above_trailingOnes (n / 2) j' (by omega)
  · rename_i heven
    cases j with
    | zero => omega
    | succ j' =>
        have hsame : (n + 1) / 2 = n / 2 := by omega
        rw [Nat.pow_succ', ← Nat.div_div_eq_div_mul, ← Nat.div_div_eq_div_mul, hsame]
termination_by n

theorem succ_mod_pow2_below_trailingOnes (n j : Nat) (hj : j < trailingOnes n) :
    ((n + 1) / 2 ^ j) % 2 = 0 := by
  unfold trailingOnes at hj
  split at hj
  · rename_i hodd
    cases j with
    | zero => simp; omega
    | succ j' =>
        have hlt : n / 2 < n := by omega
        have hsucc : (n + 1) / 2 = n / 2 + 1 := by omega
        rw [Nat.pow_succ', ← Nat.div_div_eq_div_mul, hsucc]
        exact succ_mod_pow2_below_trailingOnes (n / 2) j' (by omega)
  · omega
termination_by n

/-- State of streaming `Climb` (`merkle.zig:159-163`), using `Option Hash` so
    that uninitialized slots (`undefined` in Zig) are statically tracked, plus
    `maxHeight` recording the highest index ever written into `left`. -/
structure Climb (Hash : Type) where
  count : Nat
  left : Nat → Option Hash
  maxHeight : Nat

def Climb.empty : Climb Hash :=
  { count := 0, left := fun _ => none, maxHeight := 0 }

/-- Collapses `left[0..h)` into `node`, mirroring
    `for (self.left[0..height]) |sibling| node = hashPair(sibling, node)` (`merkle.zig:167`). -/
def climbFold (H : Hash → Hash → Hash) (left : Nat → Option Hash) :
    Nat → Hash → Option Hash
  | 0, node => some node
  | h + 1, node =>
      match climbFold H left h node with
      | none => none
      | some acc =>
          match left h with
          | none => none
          | some sibling => some (H sibling acc)

/-- `Climb.add` (`merkle.zig:164-170`). -/
def Climb.add (H : Hash → Hash → Hash) (s : Climb Hash) (hash : Hash) : Climb Hash :=
  let h := trailingOnes s.count
  let node := climbFold H s.left h hash
  { count := s.count + 1
    left := fun j => if j = h then node else s.left j
    maxHeight := max s.maxHeight h }

/-- Feed a list of leaves sequentially into `Climb`. -/
def Climb.addList (H : Hash → Hash → Hash) (s : Climb Hash) : List Hash → Climb Hash
  | [] => s
  | x :: xs => Climb.addList H (s.add H x) xs

/-- `Climb.root` (`merkle.zig:172-175`). -/
def Climb.root (s : Climb Hash) : Option Hash :=
  s.left (trailingZeros s.count)

/-- Streaming `rootOf` (`merkle.zig:152-156`). -/
def rootOf (H : Hash → Hash → Hash) (hashes : List Hash) : Option Hash :=
  (Climb.empty.addList H hashes).root

/-- Core binary-counter invariant of `Climb` after feeding `leaf 0, ..., leaf (s.count - 1)`. -/
def ClimbInv (H : Hash → Hash → Hash) (leaf : Nat → Hash) (s : Climb Hash) : Prop :=
  ∀ j : Nat, (s.count / 2 ^ j) % 2 = 1 →
    s.left j = some (treeNode H leaf j (s.count / 2 ^ j - 1))

theorem climbInv_empty (H : Hash → Hash → Hash) (leaf : Nat → Hash) :
    ClimbInv H leaf (Climb.empty : Climb Hash) := by
  intro j h
  simp [Climb.empty] at h

theorem climbFold_eq_treeNode (H : Hash → Hash → Hash) (leaf : Nat → Hash)
    (s : Climb Hash) (hinv : ClimbInv H leaf s) :
    ∀ h : Nat, h ≤ trailingOnes s.count →
      climbFold H s.left h (leaf s.count) = some (treeNode H leaf h (s.count / 2 ^ h))
  | 0, _ => by simp [climbFold, treeNode]
  | h + 1, hh => by
      have hh' : h < trailingOnes s.count := by omega
      have ih := climbFold_eq_treeNode H leaf s hinv h (by omega)
      have hbit := bit_below_trailingOnes s.count h hh'
      have hleft := hinv h hbit
      have hdiv := div_pow2_succ_trailingOnes s.count h hh'
      simp only [climbFold, ih, hleft]
      congr 1
      have hsub : s.count / 2 ^ h - 1 = 2 * (s.count / 2 ^ (h + 1)) := by omega
      rw [hsub, hdiv]
      rfl

theorem climbInv_add (H : Hash → Hash → Hash) (leaf : Nat → Hash)
    (s : Climb Hash) (hinv : ClimbInv H leaf s) :
    ClimbInv H leaf (s.add H (leaf s.count)) := by
  intro j hbit
  simp only [Climb.add] at hbit ⊢
  by_cases hj : j = trailingOnes s.count
  · subst hj
    simp only [↓reduceIte]
    rw [climbFold_eq_treeNode H leaf s hinv (trailingOnes s.count) (Nat.le_refl _)]
    rw [succ_div_pow2_at_trailingOnes]
    simp
  · simp only [hj, ↓reduceIte]
    by_cases hlt : j < trailingOnes s.count
    · have hzero := succ_mod_pow2_below_trailingOnes s.count j hlt
      omega
    · have hgt : trailingOnes s.count < j := by omega
      have hsame := succ_div_pow2_above_trailingOnes s.count j hgt
      rw [hsame] at hbit ⊢
      exact hinv j hbit

/-- Running `Climb.add` on `leaf 0, ..., leaf (n - 1)` maintains `ClimbInv` and height bound. -/
theorem climb_addList_prefix (H : Hash → Hash → Hash) (leaf : Nat → Hash) :
    ∀ n : Nat,
      let s := Climb.empty.addList H (List.ofFn (fun i : Fin n => leaf i.val))
      s.count = n ∧
      ClimbInv H leaf s ∧
      (∀ k, n ≤ 2 ^ k → s.maxHeight ≤ k)
  | 0 => by
      refine ⟨rfl, climbInv_empty H leaf, ?_⟩
      intro k _
      simp [Climb.empty, Climb.addList]
  | n + 1 => by
      have hsplit : List.ofFn (fun i : Fin (n + 1) => leaf i.val) =
          List.ofFn (fun i : Fin n => leaf i.val) ++ [leaf n] := by
        apply List.ext_getElem
        · simp
        · intro i hi1 _
          rw [List.getElem_ofFn]
          by_cases h : i < n
          · rw [List.getElem_append_left (by simp [h]), List.getElem_ofFn]
          · have heq : i = n := by simp at hi1; omega
            subst heq
            rw [List.getElem_append_right (by simp)]
            simp
      have hadd_append : ∀ (s : Climb Hash) (xs ys : List Hash),
          s.addList H (xs ++ ys) = (s.addList H xs).addList H ys := by
        intro s xs ys
        induction xs generalizing s with
        | nil => rfl
        | cons x xs ih => exact ih (s.add H x)
      obtain ⟨hcnt, hinv, hmax⟩ := climb_addList_prefix H leaf n
      have hs : Climb.empty.addList H (List.ofFn (fun i : Fin (n + 1) => leaf i.val)) =
          (Climb.empty.addList H (List.ofFn (fun i : Fin n => leaf i.val))).add H (leaf n) := by
        rw [hsplit, hadd_append]
        rfl
      dsimp only
      rw [hs]
      refine ⟨by simp [Climb.add, hcnt], ?_, ?_⟩
      · have h := climbInv_add H leaf _ hinv
        simpa [hcnt] using h
      · intro k hnk
        have hlt : n < 2 ^ k := by omega
        have ht : trailingOnes n ≤ k := trailingOnes_lt_pow2 k n hlt
        have hm0 := hmax k (by omega)
        simp only [Climb.add, hcnt]
        exact Nat.max_le.mpr ⟨hm0, ht⟩

/-- **Theorem (a)**: For ALL `k : Nat` and ALL `2^k` leaves, streaming `Climb`
    (`rootOf`) produces `some (merkleRoot H k leaves hlen)` with zero uninitialized
    reads and never writes above height `k`. -/
theorem climb_eq_merkleRoot (H : Hash → Hash → Hash) (k : Nat)
    (leaves : List Hash) (hlen : leaves.length = 2 ^ k) :
    let final := Climb.empty.addList H leaves
    final.root = some (merkleRoot H k leaves hlen) ∧ final.maxHeight ≤ k := by
  match leaves, hlen with
  | [], hlen =>
      have := Nat.two_pow_pos k
      simp at hlen
      omega
  | d :: rest, hlen =>
      let leaf : Nat → Hash := fun i => (d :: rest).getD i d
      have hof : List.ofFn (fun i : Fin (2 ^ k) => leaf i.val) = d :: rest := by
        apply List.ext_getElem
        · rw [List.length_ofFn, hlen]
        · intro i _ hi2
          rw [List.getElem_ofFn]
          simp [leaf, List.getD_eq_getElem?_getD, List.getElem?_eq_getElem hi2]
      obtain ⟨hcnt, hinv, hmax⟩ := climb_addList_prefix H leaf (2 ^ k)
      rw [hof] at hcnt hinv hmax
      constructor
      · unfold Climb.root
        rw [hcnt, trailingZeros_pow2]
        have hbit : ((2 ^ k) / 2 ^ k) % 2 = 1 := by
          rw [Nat.div_self (Nat.two_pow_pos k)]
        have hleft := hinv k (by rw [hcnt]; exact hbit)
        rw [hcnt, Nat.div_self (Nat.two_pow_pos k)] at hleft
        simpa [merkleRoot_eq_treeNode H (d :: rest) hlen d, leaf] using hleft
      · exact hmax k (Nat.le_refl _)

theorem rootOf_eq_merkleRoot (H : Hash → Hash → Hash) (k : Nat)
    (leaves : List Hash) (hlen : leaves.length = 2 ^ k) :
    rootOf H leaves = some (merkleRoot H k leaves hlen) :=
  (climb_eq_merkleRoot H k leaves hlen).1

/-! ## Section 3: BEP 52 Omitted-Uncle Proofs (`hash_exchange.zig:20-132`) -/

/-- Sibling index obtained by flipping bit 0 (`index ^ 1` in `hash_exchange.zig:127`). -/
def sibling (idx : Nat) : Nat :=
  if idx % 2 = 0 then idx + 1 else idx - 1

/-- BEP 52 hash request (`Request` in `hash_exchange.zig:20-69`).
    `lengthLog2 = b` represents `length = 2^b`. -/
structure Request where
  baseLayer : Nat
  index : Nat
  lengthLog2 : Nat
  proofLayers : Nat
  deriving DecidableEq, Repr

def Request.length (req : Request) : Nat := 2 ^ req.lengthLog2

/-- Number of uncle hashes carried on the wire (`Request.uncleCount`, `hash_exchange.zig:66-68`).
    When `b ≥ 1`, omits the first `b - 1` layers already derived from the `2^b` hashes;
    when `b = 0`, all `proofLayers` uncles are included. -/
def Request.uncleCount (req : Request) : Nat :=
  if req.lengthLog2 ≥ 1 then req.proofLayers - (req.lengthLog2 - 1) else req.proofLayers

theorem Request.uncleCount_eq_sub (req : Request) :
    req.uncleCount = req.proofLayers - (req.lengthLog2 - 1) := by
  unfold Request.uncleCount
  split <;> simp_all

/-- Validity predicate for a BEP 52 request over a file tree of height `treeHeight`
    (`Request.isValid`, `hash_exchange.zig:56-61`). -/
def Request.isValid (req : Request) (treeHeight : Nat) : Prop :=
  req.baseLayer < treeHeight ∧
  req.index % req.length = 0 ∧
  req.index + req.length ≤ 2 ^ (treeHeight - req.baseLayer) ∧
  (if req.lengthLog2 ≥ 1 then req.proofLayers < treeHeight - req.baseLayer
   else req.proofLayers ≤ treeHeight - req.baseLayer)

/-- Wire payload of `msg_hashes` (`Hashes` in `hash_exchange.zig:72-99`). -/
structure Hashes (Hash : Type) where
  request : Request
  hashes : List Hash
  uncles : List Hash

/-- Encode the `2^b` requested hashes and `uncleCount` uncle hashes from a file tree
    (`encodeHashes`, `hash_exchange.zig:118-132`). -/
def encodeHashes (H : Hash → Hash → Hash) (leaf : Nat → Hash) (req : Request) : Hashes Hash :=
  let b := req.lengthLog2
  let q := req.index / 2 ^ b
  let k := req.uncleCount
  { request := req
    hashes := List.ofFn (fun i : Fin (2 ^ b) => treeNode H leaf req.baseLayer (req.index + i.val))
    uncles := List.ofFn (fun j : Fin k => treeNode H leaf (req.baseLayer + b + j.val) (sibling (q / 2 ^ j.val))) }

/-- Climb `uncles` from an initial subtree root `node` at index `idx`
    (`Hashes.root` loop, `hash_exchange.zig:93-96`). -/
def climbUncles (H : Hash → Hash → Hash) : Hash → Nat → List Hash → Hash
  | node, _, [] => node
  | node, idx, u :: us =>
      let next := if idx % 2 = 0 then H node u else H u node
      climbUncles H next (idx / 2) us

/-- Compute the proven root from a `Hashes` message (`Hashes.root`, `hash_exchange.zig:90-98`). -/
def Hashes.root (H : Hash → Hash → Hash) (msg : Hashes Hash) : Option Hash :=
  match rootOf H msg.hashes with
  | none => none
  | some sub => some (climbUncles H sub (msg.request.index / msg.request.length) msg.uncles)

private theorem mul_pow2_succ (x d : Nat) : x * 2 ^ (d + 1) = (2 * x) * 2 ^ d := by
  rw [Nat.pow_succ, Nat.mul_comm (2 ^ d) 2, ← Nat.mul_assoc, Nat.mul_comm x 2]

private theorem pow2_le_implies_exp_le {a b : Nat} (h : 2 ^ a ≤ 2 ^ b) : a ≤ b := by
  match Nat.lt_or_ge b a with
  | Or.inr hle => exact hle
  | Or.inl hgt =>
      have : 2 ^ b < 2 ^ a := Nat.pow_lt_pow_right (by omega) hgt
      omega

/-- Shifting leaves by `q * 2^b` gives the exact subtree node at layer `l + b`, index `q`. -/
theorem treeNode_shift (H : Hash → Hash → Hash) (leaf : Nat → Hash) (base : Nat) :
    ∀ (b q : Nat),
      treeNode H (fun i => treeNode H leaf base (q * 2 ^ b + i)) b 0 =
        treeNode H leaf (base + b) q
  | 0, q => by simp [treeNode]
  | b + 1, q => by
      have hgen : ∀ (d : Nat) (f : Nat → Hash) (idx : Nat),
          treeNode H f d idx = treeNode H (fun i => f (idx * 2 ^ d + i)) d 0 := by
        intro d
        induction d with
        | zero => intro f idx; simp [treeNode]
        | succ d ih =>
            intro f idx
            simp only [treeNode]
            rw [ih f (2 * idx), ih f (2 * idx + 1),
                ih (fun i => f (idx * 2 ^ (d + 1) + i)) 0,
                ih (fun i => f (idx * 2 ^ (d + 1) + i)) 1]
            congr 1
            · congr 1; funext i; congr 1
              rw [Nat.zero_mul, Nat.zero_add, mul_pow2_succ]
            · congr 1; funext i; congr 1
              rw [Nat.one_mul, mul_pow2_succ, Nat.add_mul, Nat.one_mul, Nat.add_assoc]
      have htree_step : ∀ (f : Nat → Hash) (m : Nat),
          treeNode H f (m + 1) 0 =
            H (treeNode H f m 0) (treeNode H (fun i => f (2 ^ m + i)) m 0) := by
        intro f m
        simp only [treeNode]
        rw [hgen m f 1]
        simp
      rw [htree_step]
      have hL := treeNode_shift H leaf base b (2 * q)
      have hR := treeNode_shift H leaf base b (2 * q + 1)
      have hfnL : (fun i => treeNode H leaf base (q * 2 ^ (b + 1) + i)) =
          (fun i => treeNode H leaf base ((2 * q) * 2 ^ b + i)) := by
        funext i; rw [mul_pow2_succ]
      have hfnR : (fun i => treeNode H leaf base (q * 2 ^ (b + 1) + (2 ^ b + i))) =
          (fun i => treeNode H leaf base ((2 * q + 1) * 2 ^ b + i)) := by
        funext i; rw [mul_pow2_succ, Nat.add_mul, Nat.one_mul, Nat.add_assoc]
      rw [hfnL, hfnR, hL, hR]
      have hadd : base + (b + 1) = (base + b) + 1 := by omega
      rw [hadd]
      rfl

theorem climbUncles_true (H : Hash → Hash → Hash) (leaf : Nat → Hash) :
    ∀ (k startLayer idx : Nat),
      climbUncles H (treeNode H leaf startLayer idx) idx
          (List.ofFn (fun j : Fin k => treeNode H leaf (startLayer + j.val) (sibling (idx / 2 ^ j.val)))) =
        treeNode H leaf (startLayer + k) (idx / 2 ^ k)
  | 0, startLayer, idx => by simp [climbUncles]
  | k + 1, startLayer, idx => by
      have hcons : List.ofFn (fun j : Fin (k + 1) =>
            treeNode H leaf (startLayer + j.val) (sibling (idx / 2 ^ j.val))) =
          treeNode H leaf startLayer (sibling idx) ::
            List.ofFn (fun j : Fin k =>
              treeNode H leaf ((startLayer + 1) + j.val) (sibling ((idx / 2) / 2 ^ j.val))) := by
        apply List.ext_getElem
        · simp
        · intro i _ _
          rw [List.getElem_ofFn]
          cases i with
          | zero => simp
          | succ i' =>
              simp only [List.getElem_cons_succ, List.getElem_ofFn]
              have h1 : startLayer + (i' + 1) = startLayer + 1 + i' := by omega
              have h2 : idx / 2 ^ (i' + 1) = (idx / 2) / 2 ^ i' := by
                rw [Nat.pow_succ', ← Nat.div_div_eq_div_mul]
              rw [h1, h2]
      rw [hcons, climbUncles]
      have hstep : (if idx % 2 = 0 then
            H (treeNode H leaf startLayer idx) (treeNode H leaf startLayer (sibling idx))
          else
            H (treeNode H leaf startLayer (sibling idx)) (treeNode H leaf startLayer idx)) =
          treeNode H leaf (startLayer + 1) (idx / 2) := by
        simp only [sibling, treeNode]
        split
        · rename_i hev
          have h1 : 2 * (idx / 2) = idx := by omega
          rw [h1]
        · rename_i hodd
          have h1 : 2 * (idx / 2) = idx - 1 := by omega
          have h2 : idx - 1 + 1 = idx := by omega
          rw [h1, h2]
      rw [hstep, climbUncles_true H leaf k (startLayer + 1) (idx / 2)]
      have h1 : startLayer + 1 + k = startLayer + (k + 1) := by omega
      have h2 : (idx / 2) / 2 ^ k = idx / 2 ^ (k + 1) := by
        rw [Nat.pow_succ', ← Nat.div_div_eq_div_mul]
      rw [h1, h2]

/-- General layer reached by `Hashes.root (encodeHashes ...)`. -/
theorem encodeHashes_root_layer (H : Hash → Hash → Hash) (leaf : Nat → Hash)
    (req : Request) (halign : req.index % req.length = 0) :
    (encodeHashes H leaf req).root H =
      some (treeNode H leaf (req.baseLayer + req.lengthLog2 + req.uncleCount)
              ((req.index / 2 ^ req.lengthLog2) / 2 ^ req.uncleCount)) := by
  dsimp only [Hashes.root, encodeHashes, Request.length]
  have hmul : (req.index / 2 ^ req.lengthLog2) * 2 ^ req.lengthLog2 = req.index :=
    Nat.div_mul_cancel (Nat.dvd_of_mod_eq_zero halign)
  have hroot : rootOf H (List.ofFn (fun i : Fin (2 ^ req.lengthLog2) =>
      treeNode H leaf req.baseLayer (req.index + i.val))) =
      some (treeNode H leaf (req.baseLayer + req.lengthLog2) (req.index / 2 ^ req.lengthLog2)) := by
    rw [rootOf_eq_merkleRoot H req.lengthLog2 _ List.length_ofFn,
        merkleRoot_ofFn H (fun i => treeNode H leaf req.baseLayer (req.index + i)) req.lengthLog2]
    have hfn : (fun i => treeNode H leaf req.baseLayer (req.index + i)) =
        (fun i => treeNode H leaf req.baseLayer ((req.index / 2 ^ req.lengthLog2) * 2 ^ req.lengthLog2 + i)) := by
      funext i; rw [hmul]
    rw [hfn]
    congr 1
    exact treeNode_shift H leaf req.baseLayer req.lengthLog2 (req.index / 2 ^ req.lengthLog2)
  rw [hroot]
  simp only
  congr 1
  exact climbUncles_true H leaf req.uncleCount (req.baseLayer + req.lengthLog2)
    (req.index / 2 ^ req.lengthLog2)

/-- **Theorem (b.1) Completeness (BEP 52 `b ≥ 1`)**: Encoding any valid aligned
    request with a full proof (`proofLayers = treeHeight - baseLayer - 1`) and
    running `Hashes.root` reconstructs the exact file root `treeNode H leaf treeHeight 0`. -/
theorem encodeHashes_complete (H : Hash → Hash → Hash) (leaf : Nat → Hash)
    (treeHeight : Nat) (req : Request)
    (hb : req.lengthLog2 ≥ 1)
    (hvalid : req.isValid treeHeight)
    (hfull : req.proofLayers = treeHeight - req.baseLayer - 1) :
    (encodeHashes H leaf req).root H = some (treeNode H leaf treeHeight 0) := by
  obtain ⟨hbase, halign, hbound, _⟩ := hvalid
  rw [encodeHashes_root_layer H leaf req halign]
  have hble : req.lengthLog2 ≤ treeHeight - req.baseLayer :=
    pow2_le_implies_exp_le (by unfold Request.length at hbound; omega)
  have hlayer : req.baseLayer + req.lengthLog2 + req.uncleCount = treeHeight := by
    unfold Request.uncleCount
    simp only [hb, ↓reduceIte, hfull]
    omega
  have hq : (req.index / 2 ^ req.lengthLog2) / 2 ^ req.uncleCount = 0 := by
    apply Nat.div_eq_of_lt
    unfold Request.length at hbound
    have hmul : 2 ^ req.lengthLog2 * 2 ^ req.uncleCount = 2 ^ (treeHeight - req.baseLayer) := by
      rw [← Nat.pow_add]
      congr 1
      omega
    have hlt : req.index < 2 ^ req.lengthLog2 * 2 ^ req.uncleCount := by
      have hpos := Nat.two_pow_pos req.lengthLog2
      omega
    exact Nat.div_lt_of_lt_mul hlt
  rw [hlayer, hq]

/-- **Theorem (b.1') Completeness (`b = 0`, single-node proof)**: When `length = 1`
    (`b = 0`) and `proofLayers = treeHeight - baseLayer`, `encodeHashes` includes all
    `proofLayers` uncles and `Hashes.root` reconstructs the exact file root. -/
theorem encodeHashes_complete_single (H : Hash → Hash → Hash) (leaf : Nat → Hash)
    (treeHeight : Nat) (req : Request)
    (hb : req.lengthLog2 = 0)
    (hvalid : req.isValid treeHeight)
    (hfull : req.proofLayers = treeHeight - req.baseLayer) :
    (encodeHashes H leaf req).root H = some (treeNode H leaf treeHeight 0) := by
  obtain ⟨hbase, halign, hbound, _⟩ := hvalid
  rw [encodeHashes_root_layer H leaf req halign]
  have hlayer : req.baseLayer + req.lengthLog2 + req.uncleCount = treeHeight := by
    unfold Request.uncleCount
    simp [hb, hfull]
    omega
  have hq : (req.index / 2 ^ req.lengthLog2) / 2 ^ req.uncleCount = 0 := by
    apply Nat.div_eq_of_lt
    unfold Request.length at hbound
    unfold Request.uncleCount
    simp only [hb, Nat.pow_zero, Nat.div_one, show ¬(0 ≥ 1) by omega, ↓reduceIte, hfull] at hbound ⊢
    omega
  rw [hlayer, hq]

/-- Collision resistance (injectivity) of the pair-hashing function `H`. -/
def CollisionResistant (H : Hash → Hash → Hash) : Prop :=
  ∀ a b c d : Hash, H a b = H c d → a = c ∧ b = d

/-- Climbing backwards through `climbUncles` under collision resistance:
    if `climbUncles H node idx uncles` equals the true ancestor node, then
    `node` equals the true subtree node AND every uncle equals the true sibling. -/
theorem climbUncles_sound (H : Hash → Hash → Hash) (hcr : CollisionResistant H)
    (leaf : Nat → Hash) :
    ∀ (uncles : List Hash) (startLayer idx : Nat) (node : Hash),
      climbUncles H node idx uncles =
        treeNode H leaf (startLayer + uncles.length) (idx / 2 ^ uncles.length) →
      node = treeNode H leaf startLayer idx ∧
      (∀ (j : Nat) (hj : j < uncles.length),
        uncles[j] = treeNode H leaf (startLayer + j) (sibling (idx / 2 ^ j)))
  | [], startLayer, idx, node, heq => by
      simp [climbUncles] at heq
      exact ⟨heq, fun j hj => by simp at hj⟩
  | u :: us, startLayer, idx, node, heq => by
      simp only [climbUncles, List.length_cons] at heq
      have h1 : startLayer + (us.length + 1) = (startLayer + 1) + us.length := by omega
      have h2 : idx / 2 ^ (us.length + 1) = (idx / 2) / 2 ^ us.length := by
        rw [Nat.pow_succ', ← Nat.div_div_eq_div_mul]
      rw [h1, h2] at heq
      obtain ⟨hstep, hus⟩ := climbUncles_sound H hcr leaf us (startLayer + 1) (idx / 2) _ heq
      simp only [treeNode] at hstep
      have hpair : node = treeNode H leaf startLayer idx ∧
          u = treeNode H leaf startLayer (sibling idx) := by
        by_cases hev : idx % 2 = 0
        · simp only [hev, ↓reduceIte] at hstep
          obtain ⟨hl, hr⟩ := hcr _ _ _ _ hstep
          have hL : 2 * (idx / 2) = idx := by omega
          have hR : 2 * (idx / 2) + 1 = sibling idx := by simp [sibling, hev]; omega
          rw [hL] at hl; rw [hR] at hr
          exact ⟨hl, hr⟩
        · simp only [hev, ↓reduceIte] at hstep
          obtain ⟨hl, hr⟩ := hcr _ _ _ _ hstep
          have hL : 2 * (idx / 2) = sibling idx := by simp [sibling, hev]; omega
          have hR : 2 * (idx / 2) + 1 = idx := by omega
          rw [hL] at hl; rw [hR] at hr
          exact ⟨hr, hl⟩
      refine ⟨hpair.1, ?_⟩
      intro j hj
      cases j with
      | zero => simpa using hpair.2
      | succ j' =>
          have hj' : j' < us.length := by simp at hj; omega
          have hrec := hus j' hj'
          have h1' : startLayer + 1 + j' = startLayer + (j' + 1) := by omega
          have h2' : (idx / 2) / 2 ^ j' = idx / 2 ^ (j' + 1) := by
            rw [Nat.pow_succ', ← Nat.div_div_eq_div_mul]
          rw [h1', h2'] at hrec
          simpa using hrec

/-- Climbing backwards down a `2^b`-leaf Merkle subtree under collision resistance. -/
theorem merkleRoot_sound (H : Hash → Hash → Hash) (hcr : CollisionResistant H)
    (leaf : Nat → Hash) (base : Nat) :
    ∀ (b q : Nat) (hashes : List Hash) (hlen : hashes.length = 2 ^ b),
      merkleRoot H b hashes hlen = treeNode H leaf (base + b) q →
      ∀ (i : Nat) (hi : i < hashes.length),
        hashes[i] = treeNode H leaf base (q * 2 ^ b + i)
  | 0, q, hashes, hlen, heq => by
      cases hashes with
      | nil => simp at hlen
      | cons a rest =>
          cases rest with
          | cons _ _ => simp at hlen
          | nil =>
              intro i hi
              have hi0 : i = 0 := by simp at hi; omega
              subst hi0
              simpa [merkleRoot, layerAt] using heq
  | b + 1, q, hashes, hlen, heq => by
      let left := hashes.take (2 ^ b)
      let right := hashes.drop (2 ^ b)
      have hl : left.length = 2 ^ b := by
        simp only [left, List.length_take, hlen]
        have : 2 ^ b ≤ 2 ^ (b + 1) := by rw [Nat.pow_succ]; omega
        omega
      have hr : right.length = 2 ^ b := by
        simp only [right, List.length_drop, hlen]
        rw [Nat.pow_succ]; omega
      have happ : left ++ right = hashes := List.take_append_drop (2 ^ b) hashes
      have hsplit : merkleRoot H (b + 1) hashes hlen =
          H (merkleRoot H b left hl) (merkleRoot H b right hr) := by
        have := merkleRoot_append H left right hl hr
        unfold merkleRoot at this ⊢
        calc
          (layerAt H (b + 1) hashes)[0]'(by rw [layerAt_root_length H hlen]; omega)
            = (layerAt H (b + 1) (left ++ right))[0]'(by
                rw [layerAt_root_length H (by rw [List.length_append, hl, hr, Nat.pow_succ]; omega)]; omega) :=
              getElem_of_list_eq (congrArg (layerAt H (b + 1)) happ.symm) 0 _ _
          _ = H (merkleRoot H b left hl) (merkleRoot H b right hr) := this
      rw [hsplit] at heq
      have hnode : treeNode H leaf (base + (b + 1)) q =
          H (treeNode H leaf (base + b) (2 * q)) (treeNode H leaf (base + b) (2 * q + 1)) := by
        have : base + (b + 1) = (base + b) + 1 := by omega
        rw [this]; rfl
      rw [hnode] at heq
      obtain ⟨heqL, heqR⟩ := hcr _ _ _ _ heq
      have ihL := merkleRoot_sound H hcr leaf base b (2 * q) left hl heqL
      have ihR := merkleRoot_sound H hcr leaf base b (2 * q + 1) right hr heqR
      intro i hi
      by_cases hilt : i < 2 ^ b
      · have hget : hashes[i] = left[i]'(by rw [hl]; exact hilt) := by
          simp [left]
        rw [hget, ihL i (by rw [hl]; exact hilt)]
        congr 1; rw [mul_pow2_succ]
      · have hiR : i - 2 ^ b < right.length := by rw [hr]; omega
        have hget : hashes[i] = right[i - 2 ^ b]'hiR := by
          simp only [right, List.getElem_drop]
          congr 1; omega
        rw [hget, ihR (i - 2 ^ b) hiR]
        congr 1
        rw [mul_pow2_succ, Nat.add_mul, Nat.one_mul]
        omega

/-- **Theorem (b.2) Soundness under Collision Resistance**: For ANY untrusted
    `msg : Hashes Hash` matching the wire framing (`hashes.length = 2^b`,
    `uncles.length = k`, `baseLayer + b + k = treeHeight`, aligned `index = q * 2^b`
    with `q < 2^k`), if `msg.root H = some (treeNode H leaf treeHeight 0)`, then
    EVERY returned hash `msg.hashes[i]` equals the true tree node
    `treeNode H leaf msg.request.baseLayer (msg.request.index + i)`! -/
theorem hashes_root_sound (H : Hash → Hash → Hash) (hcr : CollisionResistant H)
    (leaf : Nat → Hash) (treeHeight : Nat) (msg : Hashes Hash)
    (hlen : msg.hashes.length = msg.request.length)
    (huncles : msg.uncles.length = msg.request.uncleCount)
    (halign : msg.request.index % msg.request.length = 0)
    (hheight : msg.request.baseLayer + msg.request.lengthLog2 + msg.request.uncleCount = treeHeight)
    (hinbounds : msg.request.index / msg.request.length < 2 ^ msg.request.uncleCount)
    (hroot : msg.root H = some (treeNode H leaf treeHeight 0)) :
    ∀ (i : Nat) (hi : i < msg.hashes.length),
      msg.hashes[i] = treeNode H leaf msg.request.baseLayer (msg.request.index + i) := by
  unfold Hashes.root at hroot
  have hlen' : msg.hashes.length = 2 ^ msg.request.lengthLog2 := hlen
  rw [rootOf_eq_merkleRoot H msg.request.lengthLog2 msg.hashes hlen'] at hroot
  simp only [Option.some.injEq] at hroot
  have hq0 : (msg.request.index / msg.request.length) / 2 ^ msg.uncles.length = 0 := by
    rw [huncles]
    exact Nat.div_eq_of_lt hinbounds
  have hH : msg.request.baseLayer + msg.request.lengthLog2 + msg.uncles.length = treeHeight := by
    rw [huncles]; exact hheight
  have hclimb : climbUncles H (merkleRoot H msg.request.lengthLog2 msg.hashes hlen')
      (msg.request.index / msg.request.length) msg.uncles =
      treeNode H leaf (msg.request.baseLayer + msg.request.lengthLog2 + msg.uncles.length)
        ((msg.request.index / msg.request.length) / 2 ^ msg.uncles.length) := by
    rw [hH, hq0]
    exact hroot
  obtain ⟨hsub, _⟩ := climbUncles_sound H hcr leaf msg.uncles
    (msg.request.baseLayer + msg.request.lengthLog2)
    (msg.request.index / msg.request.length) _ hclimb
  have hmul : (msg.request.index / msg.request.length) * 2 ^ msg.request.lengthLog2 =
      msg.request.index :=
    Nat.div_mul_cancel (Nat.dvd_of_mod_eq_zero halign)
  intro i hi
  have := merkleRoot_sound H hcr leaf msg.request.baseLayer msg.request.lengthLog2
    (msg.request.index / msg.request.length) msg.hashes hlen' hsub i hi
  rwa [hmul] at this

/-! ## Section 4: Zero-Hash Padding Commutation (`emptyPieceHash`, `merkle.zig:179-181`) -/

/-- Zero-hash tower: `zeroHash H z 0 = z`, `zeroHash H z (k+1) = H (zeroHash k) (zeroHash k)`. -/
def zeroHash (H : Hash → Hash → Hash) (z : Hash) : Nat → Hash
  | 0 => z
  | k + 1 => H (zeroHash H z k) (zeroHash H z k)

theorem treeNode_zero_const (H : Hash → Hash → Hash) (z : Hash) :
    ∀ (k i : Nat), treeNode H (fun _ => z) k i = zeroHash H z k
  | 0, _ => rfl
  | k + 1, i => by
      simp only [treeNode, zeroHash]
      rw [treeNode_zero_const H z k (2 * i), treeNode_zero_const H z k (2 * i + 1)]

/-- **Theorem (c.1)**: The bottom-up `merkleRoot` of `2^k` zero leaves equals `zeroHash H z k`. -/
theorem merkleRoot_replicate_zero (H : Hash → Hash → Hash) (z : Hash) (k : Nat) :
    merkleRoot H k (List.replicate (2 ^ k) z) (List.length_replicate) = zeroHash H z k := by
  have hof : List.replicate (2 ^ k) z = List.ofFn (fun _ : Fin (2 ^ k) => z) := by
    apply List.ext_getElem
    · simp
    · intro i _ _; simp
  have h := merkleRoot_ofFn H (fun _ => z) k
  rw [treeNode_zero_const] at h
  unfold merkleRoot at h ⊢
  calc
    (layerAt H k (List.replicate (2 ^ k) z))[0]'(by rw [layerAt_root_length H List.length_replicate]; omega)
      = (layerAt H k (List.ofFn (fun _ : Fin (2 ^ k) => z)))[0]'(by
          rw [layerAt_root_length H List.length_ofFn]; omega) :=
        getElem_of_list_eq (congrArg (layerAt H k) hof) 0 _ _
    _ = zeroHash H z k := h

/-- **Theorem (c.2)**: Streaming `emptyPieceHash` (`Climb` over `2^k` zero leaves)
    equals `zeroHash H z k`. -/
theorem climb_emptyPieceHash (H : Hash → Hash → Hash) (z : Hash) (k : Nat) :
    rootOf H (List.replicate (2 ^ k) z) = some (zeroHash H z k) := by
  rw [rootOf_eq_merkleRoot H k (List.replicate (2 ^ k) z) List.length_replicate]
  rw [merkleRoot_replicate_zero]

/-- **Theorem (c.3) Padding Commutation**: In a BEP 52 file tree where each piece
    covers `2^b` blocks and all blocks at index `≥ numPieces * 2^b` are zero (`z`),
    building the piece-level tree of height `p` padded with `zeroHash H z b`
    (`fromPieceHashesPadded` + `emptyPieceHash`) produces the EXACT same root as
    building the full block-level tree of height `b + p`. -/
theorem emptyPieceHash_padding_commutes (H : Hash → Hash → Hash) (z : Hash)
    (blockLeaf : Nat → Hash) (numPieces b : Nat)
    (hpad : ∀ j, numPieces * 2 ^ b ≤ j → blockLeaf j = z) :
    ∀ (p idx : Nat),
      let pieceLeaf : Nat → Hash := fun i =>
        if i < numPieces then treeNode H blockLeaf b i else zeroHash H z b
      treeNode H pieceLeaf p idx = treeNode H blockLeaf (b + p) idx := by
  have hpiece_eq : ∀ i,
      (if i < numPieces then treeNode H blockLeaf b i else zeroHash H z b) =
        treeNode H blockLeaf b i := by
    intro i
    split
    · rfl
    · rename_i hge
      have hge' : numPieces ≤ i := by omega
      have hsub : ∀ (d m : Nat), numPieces * 2 ^ (b - d) ≤ m → d ≤ b →
          treeNode H blockLeaf d m = zeroHash H z d := by
        intro d
        induction d with
        | zero =>
            intro m hm _
            simp only [treeNode, zeroHash]
            exact hpad m (by simpa using hm)
        | succ d ih =>
            intro m hm hdb
            simp only [treeNode, zeroHash]
            have hpow : numPieces * 2 ^ (b - d) = 2 * (numPieces * 2 ^ (b - (d + 1))) := by
              have hbd : b - d = (b - (d + 1)) + 1 := by omega
              rw [hbd, Nat.pow_succ, ← Nat.mul_assoc, Nat.mul_comm _ 2]
            have hmL : numPieces * 2 ^ (b - d) ≤ 2 * m := by rw [hpow]; omega
            have hmR : numPieces * 2 ^ (b - d) ≤ 2 * m + 1 := by rw [hpow]; omega
            rw [ih (2 * m) hmL (by omega), ih (2 * m + 1) hmR (by omega)]
      exact (hsub b i (by simpa using hge') (Nat.le_refl b)).symm
  intro p
  induction p with
  | zero =>
      intro idx
      simpa [treeNode] using hpiece_eq idx
  | succ p ih =>
      intro idx
      change H (treeNode H _ p (2 * idx)) (treeNode H _ p (2 * idx + 1)) =
        H (treeNode H blockLeaf (b + p) (2 * idx)) (treeNode H blockLeaf (b + p) (2 * idx + 1))
      rw [ih (2 * idx), ih (2 * idx + 1)]

end MerkleCore

/-! ## Section 5: `MissingHashes` Range Partition (`missing_hashes.zig:60-65, 131-143, 208-212`) -/

/-- BEP 52 standard chunk size (`hash_exchange.usual_length = 512`). -/
def usualLength : Nat := 512

/-- Number of `step`-sized chunks covering `N` pieces. -/
def numChunks (N step : Nat) : Nat :=
  (N + step - 1) / step

/-- Piece interval `[first, endExcl)` of chunk `c` (`MissingHashes.pieceRange`, `missing_hashes.zig:208-212`). -/
def chunkRange (N step c : Nat) : Nat × Nat :=
  (c * step, min ((c + 1) * step) N)

/-- Membership of piece `p` in chunk `c`. -/
def inChunk (N step c p : Nat) : Prop :=
  let (first, endExcl) := chunkRange N step c
  first ≤ p ∧ p < endExcl

/-- **Theorem (d.1) Coverage (No Gaps)**: For any `step > 0` and any `N`, every
    piece `p < N` belongs to chunk `p / step < numChunks N step`. -/
theorem missingHashes_cover (N step p : Nat) (hstep : 0 < step) (hp : p < N) :
    p / step < numChunks N step ∧ inChunk N step (p / step) p := by
  unfold numChunks inChunk chunkRange
  have hdiv : p / step * step ≤ p := Nat.div_mul_le_self p step
  have hlt : p < (p / step + 1) * step := by
    have := Nat.div_add_mod p step
    have := Nat.mod_lt p hstep
    rw [Nat.add_mul, Nat.one_mul, Nat.mul_comm (p / step) step]
    omega
  refine ⟨?_, hdiv, Nat.lt_min.mpr ⟨hlt, hp⟩⟩
  have hnum : (p / step) * step + step ≤ N + step - 1 := by omega
  have hle := Nat.div_le_div_right (c := step) hnum
  rw [Nat.add_div_right _ hstep, Nat.mul_div_cancel _ hstep] at hle
  omega

/-- **Theorem (d.2) Disjointness (No Overlaps)**: No piece belongs to two distinct chunks. -/
theorem missingHashes_disjoint (N step c₁ c₂ p : Nat)
    (h1 : inChunk N step c₁ p) (h2 : inChunk N step c₂ p) :
    c₁ = c₂ := by
  dsimp only [inChunk, chunkRange] at h1 h2
  have h1_lt : p < (c₁ + 1) * step := (Nat.lt_min.mp h1.2).1
  have h2_lt : p < (c₂ + 1) * step := (Nat.lt_min.mp h2.2).1
  match Nat.lt_trichotomy c₁ c₂ with
  | Or.inl hlt =>
      have : (c₁ + 1) * step ≤ c₂ * step := Nat.mul_le_mul_right step (by omega)
      omega
  | Or.inr (Or.inl heq) => exact heq
  | Or.inr (Or.inr hgt) =>
      have : (c₂ + 1) * step ≤ c₁ * step := Nat.mul_le_mul_right step (by omega)
      omega

/-- **Theorem (d.3) Non-Empty & In-Bounds Chunks**: Every chunk `c < numChunks N step`
    is non-empty and contained in `[0, N)`. -/
theorem missingHashes_chunk_nonempty (N step c : Nat) (hstep : 0 < step)
    (hc : c < numChunks N step) :
    let (first, endExcl) := chunkRange N step c
    first < endExcl ∧ endExcl ≤ N := by
  unfold numChunks at hc
  dsimp only [chunkRange]
  have hle : c + 1 ≤ (N + step - 1) / step := hc
  have hmul : (c + 1) * step ≤ N + step - 1 := by
    calc (c + 1) * step
        ≤ ((N + step - 1) / step) * step := Nat.mul_le_mul_right step hle
      _ ≤ N + step - 1 := Nat.div_mul_le_self _ _
  have hc_lt_N : c * step < N := by
    rw [Nat.add_mul, Nat.one_mul] at hmul
    omega
  refine ⟨Nat.lt_min.mpr ⟨?_, hc_lt_N⟩, Nat.min_le_right _ _⟩
  rw [Nat.add_mul, Nat.one_mul]; omega

/-- **Theorem (d.4) Power-of-2 Tail Padding Alignment (`MissingHashes.request`)**:
    For any `N ≥ 2` and power-of-2 padded layer `padded = 2^m ≥ N`,
    with `step = 2^s` (e.g. `512 = 2^9`) and `reqLen = min step padded`:
    every chunk `c < numChunks N step` has `first = c * step` aligned to `reqLen`,
    `first + reqLen ≤ padded`, and `endExcl - first ≤ reqLen`. -/
theorem missingHashes_request_aligned (N s m c : Nat)
    (hN : 2 ≤ N) (hpad : N ≤ 2 ^ m) (hc : c < numChunks N (2 ^ s)) :
    let step := 2 ^ s
    let padded := 2 ^ m
    let reqLen := min step padded
    let (first, endExcl) := chunkRange N step c
    first % reqLen = 0 ∧ first + reqLen ≤ padded ∧ endExcl - first ≤ reqLen := by
  dsimp only [chunkRange]
  have hstep_pos : 0 < 2 ^ s := Nat.two_pow_pos s
  have hne := missingHashes_chunk_nonempty N (2 ^ s) c hstep_pos hc
  dsimp only [chunkRange] at hne
  by_cases hsm : s ≤ m
  · have hpow_le : 2 ^ s ≤ 2 ^ m := Nat.pow_le_pow_right (by omega) hsm
    have hmin : min (2 ^ s) (2 ^ m) = 2 ^ s := Nat.min_eq_left hpow_le
    rw [hmin]
    refine ⟨Nat.mul_mod_left c (2 ^ s), ?_, ?_⟩
    · have hdiv : 2 ^ m = 2 ^ (m - s) * 2 ^ s := by
        rw [← Nat.pow_add]; congr 1; omega
      have hc_lt : c < 2 ^ (m - s) := by
        match Nat.lt_or_ge c (2 ^ (m - s)) with
        | Or.inl h => exact h
        | Or.inr hge =>
            have : 2 ^ m ≤ c * 2 ^ s := by
              rw [hdiv]; exact Nat.mul_le_mul_right (2 ^ s) hge
            omega
      have hmul := Nat.mul_le_mul_right (2 ^ s) hc_lt
      rw [← hdiv, Nat.succ_mul] at hmul
      exact hmul
    · have h1 : min ((c + 1) * 2 ^ s) N ≤ (c + 1) * 2 ^ s := Nat.min_le_left _ _
      have h2 : (c + 1) * 2 ^ s = c * 2 ^ s + 2 ^ s := by rw [Nat.add_mul, Nat.one_mul]
      omega
  · have hms : m < s := by omega
    have hpow_lt : 2 ^ m < 2 ^ s := Nat.pow_lt_pow_right (by omega) hms
    have hmin : min (2 ^ s) (2 ^ m) = 2 ^ m := Nat.min_eq_right (Nat.le_of_lt hpow_lt)
    have hc0 : c = 0 := by
      have h1 : numChunks N (2 ^ s) = 1 := by
        unfold numChunks
        have hlo : 2 ^ s ≤ N + 2 ^ s - 1 := by omega
        have hhi : N + 2 ^ s - 1 < 2 ^ s * 2 := by omega
        exact Nat.le_antisymm
          (by have := Nat.div_lt_of_lt_mul hhi; omega)
          (Nat.div_pos hlo hstep_pos)
      omega
    subst hc0
    rw [hmin]
    refine ⟨by simp, by simp, ?_⟩
    have : min (1 * 2 ^ s) N ≤ N := Nat.min_le_right _ _
    omega

/-- Specialization of `missingHashes_cover` and `missingHashes_disjoint` to `usualLength = 512`. -/
theorem missingHashes_partition_512 (N p : Nat) (hp : p < N) :
    p / usualLength < numChunks N usualLength ∧
    inChunk N usualLength (p / usualLength) p ∧
    (∀ c, inChunk N usualLength c p → c = p / usualLength) := by
  have hcov := missingHashes_cover N usualLength p (by decide) hp
  exact ⟨hcov.1, hcov.2, fun c hc => missingHashes_disjoint N usualLength c (p / usualLength) p hc hcov.2⟩

/-! ## Section 6: Non-Vacuity Bug Witness (`progress-reports/2026-12-24-hash-messages.md`) -/

/-- Free binary hash tree: canonically collision-resistant (`node` is injective)
    and tracks exact tree depth. -/
inductive FreeHash where
  | leaf (id : Nat)
  | node (left right : FreeHash)
  deriving DecidableEq, Repr

def FreeHash.depth : FreeHash → Nat
  | .leaf _ => 0
  | .node l r => max l.depth r.depth + 1

theorem freeHash_collisionResistant : CollisionResistant FreeHash.node := by
  intro a b c d h
  injection h with hl hr
  exact ⟨hl, hr⟩

theorem freeHash_treeNode_depth (f : Nat → Nat) :
    ∀ (k i : Nat), (treeNode FreeHash.node (fun j => .leaf (f j)) k i).depth = k
  | 0, _ => rfl
  | k + 1, i => by
      simp only [treeNode, FreeHash.depth]
      rw [freeHash_treeNode_depth f k (2 * i), freeHash_treeNode_depth f k (2 * i + 1)]
      simp

theorem freeHash_climbUncles_depth_ge :
    ∀ (us : List FreeHash) (acc : FreeHash) (idx : Nat),
      acc.depth + us.length ≤ (climbUncles FreeHash.node acc idx us).depth
  | [], acc, _ => by simp [climbUncles]
  | u :: us, acc, idx => by
      simp only [climbUncles, List.length_cons]
      have hstep : acc.depth + 1 ≤
          (if idx % 2 = 0 then FreeHash.node acc u else FreeHash.node u acc).depth := by
        split <;> simp [FreeHash.depth] <;> omega
      have ih := freeHash_climbUncles_depth_ge us
        (if idx % 2 = 0 then FreeHash.node acc u else FreeHash.node u acc) (idx / 2)
      omega

/-- Historical buggy uncle count from `progress-reports/2026-12-24-hash-messages.md`:
    failing to omit the first `log2(length) - 1` uncle layers (`proofLayers` instead
    of `proofLayers - (b - 1)`). -/
def buggyUncleCount (req : Request) : Nat := req.proofLayers

/-- **Theorem (e.1) Unbounded Non-Vacuity Bug Witness**: For ANY valid full-proof
    request with `length = 2^b ≥ 4` (`b ≥ 2`), failing to omit the first `b - 1`
    uncle layers sends strictly more uncles (`buggyUncleCount > uncleCount`) and
    ANY payload carrying `buggyUncleCount` uncles causes `Hashes.root` to DISAGREE
    with the true `FreeHash` tree root! -/
theorem bug_witness_unomitted_uncles_breaks_root
    (f : Nat → Nat) (treeHeight : Nat) (req : Request)
    (hb : req.lengthLog2 ≥ 2)
    (hvalid : req.isValid treeHeight)
    (hfull : req.proofLayers = treeHeight - req.baseLayer - 1)
    (buggyUncles : List FreeHash)
    (hbuggyLen : buggyUncles.length = buggyUncleCount req) :
    let leaf : Nat → FreeHash := fun j => .leaf (f j)
    let good := encodeHashes FreeHash.node leaf req
    let buggy : Hashes FreeHash := { request := req, hashes := good.hashes, uncles := buggyUncles }
    buggyUncleCount req > req.uncleCount ∧
    buggy.root FreeHash.node ≠ some (treeNode FreeHash.node leaf treeHeight 0) := by
  obtain ⟨hbase, halign, hbound, _⟩ := hvalid
  have hble : req.lengthLog2 ≤ treeHeight - req.baseLayer :=
    pow2_le_implies_exp_le (by unfold Request.length at hbound; omega)
  constructor
  · unfold buggyUncleCount Request.uncleCount
    have hb1 : req.lengthLog2 ≥ 1 := by omega
    simp only [hb1, ↓reduceIte, hfull]
    omega
  · intro heq
    dsimp only [Hashes.root, encodeHashes] at heq
    have hmul : (req.index / 2 ^ req.lengthLog2) * 2 ^ req.lengthLog2 = req.index :=
      Nat.div_mul_cancel (Nat.dvd_of_mod_eq_zero halign)
    have hroot : rootOf FreeHash.node (List.ofFn (fun i : Fin (2 ^ req.lengthLog2) =>
        treeNode FreeHash.node (fun j => .leaf (f j)) req.baseLayer (req.index + i.val))) =
        some (treeNode FreeHash.node (fun j => .leaf (f j))
          (req.baseLayer + req.lengthLog2) (req.index / 2 ^ req.lengthLog2)) := by
      rw [rootOf_eq_merkleRoot FreeHash.node req.lengthLog2 _ List.length_ofFn,
          merkleRoot_ofFn FreeHash.node
            (fun i => treeNode FreeHash.node (fun j => .leaf (f j)) req.baseLayer (req.index + i))
            req.lengthLog2]
      have hfn : (fun i => treeNode FreeHash.node (fun j => .leaf (f j)) req.baseLayer (req.index + i)) =
          (fun i => treeNode FreeHash.node (fun j => .leaf (f j)) req.baseLayer
            ((req.index / 2 ^ req.lengthLog2) * 2 ^ req.lengthLog2 + i)) := by
        funext i; rw [hmul]
      rw [hfn]
      congr 1
      exact treeNode_shift FreeHash.node (fun j => .leaf (f j)) req.baseLayer
        req.lengthLog2 (req.index / 2 ^ req.lengthLog2)
    rw [hroot] at heq
    simp only [Option.some.injEq] at heq
    have hdepth_ge := freeHash_climbUncles_depth_ge buggyUncles
      (treeNode FreeHash.node (fun j => .leaf (f j))
        (req.baseLayer + req.lengthLog2) (req.index / 2 ^ req.lengthLog2))
      (req.index / req.length)
    rw [heq, freeHash_treeNode_depth, freeHash_treeNode_depth, hbuggyLen] at hdepth_ge
    unfold buggyUncleCount at hdepth_ge
    omega

/-- **Theorem (e.2) Concrete Bug Witness (`h = 3, base = 0, length = 4, proofLayers = 2`)**:
    On a concrete 8-leaf tree, the fixed BEP 52 encoder (1 uncle) matches the true
    root, while including the omitted layer-1 uncle (2 uncles) fails to match. -/
theorem bug_witness_concrete_4leaves :
    let leaf : Nat → FreeHash := fun j => .leaf j
    let req : Request := { baseLayer := 0, index := 0, lengthLog2 := 2, proofLayers := 2 }
    let good := encodeHashes FreeHash.node leaf req
    let buggyUncles := [treeNode FreeHash.node leaf 1 1, treeNode FreeHash.node leaf 2 1]
    let buggy : Hashes FreeHash := { request := req, hashes := good.hashes, uncles := buggyUncles }
    good.uncles.length = 1 ∧
    good.root FreeHash.node = some (treeNode FreeHash.node leaf 3 0) ∧
    buggy.uncles.length = 2 ∧
    buggy.root FreeHash.node ≠ some (treeNode FreeHash.node leaf 3 0) := by
  refine ⟨rfl, ?_, rfl, ?_⟩
  · exact encodeHashes_complete FreeHash.node (fun j => .leaf j) 3
      { baseLayer := 0, index := 0, lengthLog2 := 2, proofLayers := 2 }
      (by decide)
      ⟨by decide, by decide, by decide, by decide⟩
      rfl
  · exact (bug_witness_unomitted_uncles_breaks_root id 3
      { baseLayer := 0, index := 0, lengthLog2 := 2, proofLayers := 2 }
      (by decide)
      ⟨by decide, by decide, by decide, by decide⟩
      rfl
      [treeNode FreeHash.node (fun j => .leaf j) 1 1,
       treeNode FreeHash.node (fun j => .leaf j) 2 1]
      rfl).2

end Varuna.Merkle
