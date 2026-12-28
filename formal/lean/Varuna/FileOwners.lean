-- @provenance: commit=c932d447 files=[src/daemon/file_owners.zig, src/storage/manifest.zig] symbols=[Owner, Candidates, Claims, mayBelongToAnother, validateComponent]

/-!
Formal verification of file ownership claims, candidate alias-scan completeness,
and manifest path containment from `src/daemon/file_owners.zig` and
`src/storage/manifest.zig`.

All proofs are std-only Lean 4 (no Mathlib, zero `sorry`, standard axioms only).
-/

namespace Varuna.FileOwners

/-! ## Part (a): XOR-Set `Claims` Soundness (`src/daemon/file_owners.zig`) -/

/-- Owner identifier, matching `Owner = enum(usize)` on 64-bit targets. -/
abbrev Owner := BitVec 64

/-- Per-path claim entry, matching `Claims.Claim` in `src/daemon/file_owners.zig:194-199`. -/
structure Claim where
  count : Nat := 0
  ownersXor : Owner := 0#64
  lastAdded : Option Owner := none
  lastRemoved : Option Owner := none
deriving DecidableEq, Repr

/-- One file-list iteration in `Claims.addFiles` (`file_owners.zig:226-229`). -/
def Claim.addStep (c : Claim) (o : Owner) : Claim :=
  if c.lastAdded == some o then c
  else
    { c with
      count := c.count + 1
      ownersXor := c.ownersXor ^^^ o
      lastAdded := some o }

/-- Applying `addStep` `n` times for the same owner (models duplicate paths within one `addFiles` call). -/
def Claim.addBatch (c : Claim) (o : Owner) : Nat → Claim
  | 0 => c
  | n + 1 => (c.addStep o).addBatch o n

/-- One file-list iteration in `Claims.removeFiles` (`file_owners.zig:239-243`). -/
def Claim.removeStep (c : Claim) (o : Owner) : Claim :=
  if c.lastRemoved == some o then c
  else
    { c with
      count := c.count - 1
      ownersXor := c.ownersXor ^^^ o
      lastRemoved := some o }

/-- Applying `removeStep` `n` times for the same owner (models duplicate paths within one `removeFiles` call). -/
def Claim.removeBatch (c : Claim) (o : Owner) : Nat → Claim
  | 0 => c
  | n + 1 => (c.removeStep o).removeBatch o n

/-- File-map branch of `Claims.mayBelongToAnother` (`file_owners.zig:267-269`). -/
def Claim.mayBelongToAnother (c : Claim) (o : Owner) : Bool :=
  c.count > 1 || (c.count == 1 && c.ownersXor != o)

/-- Ground-truth XOR fold of a list of owners. -/
def xorList (s : List Owner) : Owner :=
  s.foldr (· ^^^ ·) 0#64

private theorem xorList_nil : xorList [] = 0#64 := rfl

private theorem xorList_cons (a : Owner) (s : List Owner) :
    xorList (a :: s) = a ^^^ xorList s := rfl

private theorem xor_cancel_left (a b : Owner) : a ^^^ (a ^^^ b) = b := by
  rw [← BitVec.xor_assoc, BitVec.xor_self, BitVec.zero_xor]

private theorem xor_cancel_right (a b : Owner) : (a ^^^ b) ^^^ b = a := by
  rw [BitVec.xor_assoc, BitVec.xor_self, BitVec.xor_zero]

private theorem xorList_erase_of_mem {s : List Owner} {o : Owner} (hmem : o ∈ s) :
    xorList (s.erase o) = xorList s ^^^ o := by
  induction s with
  | nil => cases hmem
  | cons a tl ih =>
    simp only [List.erase_cons]
    by_cases h : a == o
    · have ha : a = o := eq_of_beq h
      subst ha
      simp only [h, ↓reduceIte, xorList_cons]
      rw [BitVec.xor_comm (a ^^^ xorList tl) a, xor_cancel_left]
    · have hfalse : (a == o) = false := Bool.eq_false_iff.mpr h
      simp only [hfalse, Bool.false_eq_true, ↓reduceIte, xorList_cons]
      have hne : o ≠ a := fun heq => h (beq_iff_eq.mpr heq.symm)
      have hmem' : o ∈ tl := by
        cases hmem with
        | head => exact False.elim (hne rfl)
        | tail _ htl => exact htl
      rw [ih hmem', BitVec.xor_assoc]

private theorem addBatch_of_lastAdded_eq (c : Claim) (o : Owner) (n : Nat)
    (h : c.lastAdded = some o) : c.addBatch o n = c := by
  induction n with
  | zero => rfl
  | succ k ih =>
    simp only [Claim.addBatch, Claim.addStep, h, beq_self_eq_true, ↓reduceIte]
    exact ih

private theorem addBatch_succ_of_ne (c : Claim) (o : Owner) (n : Nat)
    (hne : c.lastAdded ≠ some o) :
    c.addBatch o (n + 1) =
      { c with
        count := c.count + 1
        ownersXor := c.ownersXor ^^^ o
        lastAdded := some o } := by
  have hbeq : (c.lastAdded == some o) = false := beq_false_of_ne hne
  simp only [Claim.addBatch, Claim.addStep, hbeq, Bool.false_eq_true, ↓reduceIte]
  exact addBatch_of_lastAdded_eq _ o n rfl

private theorem removeBatch_of_lastRemoved_eq (c : Claim) (o : Owner) (n : Nat)
    (h : c.lastRemoved = some o) : c.removeBatch o n = c := by
  induction n with
  | zero => rfl
  | succ k ih =>
    simp only [Claim.removeBatch, Claim.removeStep, h, beq_self_eq_true, ↓reduceIte]
    exact ih

private theorem removeBatch_succ_of_ne (c : Claim) (o : Owner) (n : Nat)
    (hne : c.lastRemoved ≠ some o) :
    c.removeBatch o (n + 1) =
      { c with
        count := c.count - 1
        ownersXor := c.ownersXor ^^^ o
        lastRemoved := some o } := by
  have hbeq : (c.lastRemoved == some o) = false := beq_false_of_ne hne
  simp only [Claim.removeBatch, Claim.removeStep, hbeq, Bool.false_eq_true, ↓reduceIte]
  exact removeBatch_of_lastRemoved_eq _ o n rfl

/-- Ground-truth state coupled with `Claim` under the contiguous-per-owner protocol. -/
structure TrackedClaim where
  claim : Claim := {}
  owners : List Owner := []
  added : List Owner := []
  removed : List Owner := []
deriving DecidableEq, Repr

/-- Coupling invariant between `Claim` and the ground-truth owner set `owners`. -/
structure TrackedClaim.Inv (t : TrackedClaim) : Prop where
  nodup : t.owners.Nodup
  ownersSubAdded : ∀ o, o ∈ t.owners → o ∈ t.added
  lastAddedMem : ∀ o, t.claim.lastAdded = some o → o ∈ t.added
  lastRemovedMem : ∀ o, t.claim.lastRemoved = some o → o ∈ t.removed
  countEq : t.claim.count = t.owners.length
  xorEq : t.claim.ownersXor = xorList t.owners

/-- Initial empty claim satisfies the invariant. -/
theorem trackedClaim_init_inv : TrackedClaim.Inv {} := by
  refine ⟨List.nodup_nil, ?_, ?_, ?_, rfl, rfl⟩
  · intro _ h; cases h
  · intro _ h; cases h
  · intro _ h; cases h

/-- One contiguous `addFiles` batch for owner `o` (appearing `n + 1` times in `files`). -/
def TrackedClaim.addOwnerBatch (t : TrackedClaim) (o : Owner) (n : Nat) : TrackedClaim :=
  { claim := t.claim.addBatch o (n + 1)
    owners := o :: t.owners
    added := o :: t.added
    removed := t.removed }

/-- Contiguous per-owner `addFiles` preserves the XOR-set invariant. -/
theorem trackedClaim_addOwnerBatch_inv (t : TrackedClaim) (o : Owner) (n : Nat)
    (hinv : t.Inv) (hfresh : o ∉ t.added) :
    (t.addOwnerBatch o n).Inv := by
  have hlastNe : t.claim.lastAdded ≠ some o := fun heq => hfresh (hinv.lastAddedMem o heq)
  have hnotOwner : o ∉ t.owners := fun hmem => hfresh (hinv.ownersSubAdded o hmem)
  have hbatch := addBatch_succ_of_ne t.claim o n hlastNe
  refine ⟨?_, ?_, ?_, ?_, ?_, ?_⟩
  · exact List.nodup_cons.mpr ⟨hnotOwner, hinv.nodup⟩
  · intro x hx
    cases hx with
    | head => exact List.Mem.head _
    | tail _ htl => exact List.Mem.tail _ (hinv.ownersSubAdded x htl)
  · intro x hx
    simp only [TrackedClaim.addOwnerBatch, hbatch] at hx
    injection hx with hxo
    subst hxo
    exact List.Mem.head _
  · intro x hx
    simp only [TrackedClaim.addOwnerBatch, hbatch] at hx
    exact hinv.lastRemovedMem x hx
  · simp only [TrackedClaim.addOwnerBatch, hbatch, List.length_cons, hinv.countEq]
  · simp only [TrackedClaim.addOwnerBatch, hbatch, xorList_cons, hinv.xorEq]
    exact BitVec.xor_comm _ _

/-- One contiguous `removeFiles` batch for owner `o` (appearing `n + 1` times in `files`). -/
def TrackedClaim.removeOwnerBatch (t : TrackedClaim) (o : Owner) (n : Nat) : TrackedClaim :=
  { claim := t.claim.removeBatch o (n + 1)
    owners := t.owners.erase o
    added := t.added
    removed := o :: t.removed }

/-- Contiguous per-owner `removeFiles` preserves the XOR-set invariant. -/
theorem trackedClaim_removeOwnerBatch_inv (t : TrackedClaim) (o : Owner) (n : Nat)
    (hinv : t.Inv) (hmem : o ∈ t.owners) (hfresh : o ∉ t.removed) :
    (t.removeOwnerBatch o n).Inv := by
  have hlastNe : t.claim.lastRemoved ≠ some o := fun heq => hfresh (hinv.lastRemovedMem o heq)
  have hbatch := removeBatch_succ_of_ne t.claim o n hlastNe
  refine ⟨?_, ?_, ?_, ?_, ?_, ?_⟩
  · exact hinv.nodup.erase o
  · intro x hx
    exact hinv.ownersSubAdded x (List.mem_of_mem_erase hx)
  · intro x hx
    simp only [TrackedClaim.removeOwnerBatch, hbatch] at hx
    exact hinv.lastAddedMem x hx
  · intro x hx
    simp only [TrackedClaim.removeOwnerBatch, hbatch] at hx
    injection hx with hxo
    subst hxo
    exact List.Mem.head _
  · simp only [TrackedClaim.removeOwnerBatch, hbatch, hinv.countEq]
    rw [List.length_erase_of_mem hmem]
  · simp only [TrackedClaim.removeOwnerBatch, hbatch, hinv.xorEq]
    exact (xorList_erase_of_mem hmem).symm

/-- Soundness of `mayBelongToAnother`: when it returns `false`, every active
    owner in the ground-truth set must equal `owner`. -/
theorem mayBelongToAnother_false_implies_sole_owner (t : TrackedClaim) (owner : Owner)
    (hinv : t.Inv) (hfalse : t.claim.mayBelongToAnother owner = false) :
    ∀ o ∈ t.owners, o = owner := by
  intro o ho
  cases hs : t.owners with
  | nil =>
    rw [hs] at ho
    cases ho
  | cons a tl =>
    cases tl with
    | nil =>
      rw [hs] at ho
      have hoa : o = a := by
        cases ho with
        | head => rfl
        | tail _ h => cases h
      have hcount : t.claim.count = 1 := by
        rw [hinv.countEq, hs]
        rfl
      have hxor : t.claim.ownersXor = a := by
        rw [hinv.xorEq, hs, xorList_cons, xorList_nil, BitVec.xor_zero]
      simp only [Claim.mayBelongToAnother, hcount, hxor] at hfalse
      have hneFalse : (a != owner) = false := by
        simpa using hfalse
      have hao : a = owner := by
        simpa [bne_iff_ne] using hneFalse
      exact hoa.trans hao
    | cons b rest =>
      have hcount : t.claim.count = rest.length + 2 := by
        rw [hinv.countEq, hs]
        simp
      have hgt : t.claim.count > 1 := by omega
      have htrue : t.claim.mayBelongToAnother owner = true := by
        simp [Claim.mayBelongToAnother, hgt]
      rw [htrue] at hfalse
      cases hfalse

/-- Exact characterization: under the protocol invariant, `mayBelongToAnother owner`
    is `true` iff the ground-truth set contains some owner distinct from `owner`. -/
theorem mayBelongToAnother_iff_other_owner (t : TrackedClaim) (owner : Owner)
    (hinv : t.Inv) :
    t.claim.mayBelongToAnother owner = true ↔ ∃ o ∈ t.owners, o ≠ owner := by
  constructor
  · intro htrue
    cases hs : t.owners with
    | nil =>
      have hcount : t.claim.count = 0 := by rw [hinv.countEq, hs]; rfl
      simp [Claim.mayBelongToAnother, hcount] at htrue
    | cons a tl =>
      cases tl with
      | nil =>
        have hcount : t.claim.count = 1 := by rw [hinv.countEq, hs]; rfl
        have hxor : t.claim.ownersXor = a := by
          rw [hinv.xorEq, hs, xorList_cons, xorList_nil, BitVec.xor_zero]
        simp only [Claim.mayBelongToAnother, hcount, hxor] at htrue
        have hne : a ≠ owner := by
          simpa [bne_iff_ne] using htrue
        exact ⟨a, List.Mem.head _, hne⟩
      | cons b rest =>
        have hnodup := hinv.nodup
        rw [hs] at hnodup
        have hab : a ≠ b := by
          have hna := (List.nodup_cons.mp hnodup).1
          intro heq
          exact hna (heq ▸ List.Mem.head _)
        by_cases hao : a = owner
        · exact ⟨b, List.Mem.tail _ (List.Mem.head _), fun hbo => hab (hao.trans hbo.symm)⟩
        · exact ⟨a, List.Mem.head _, hao⟩
  · rintro ⟨o, ho, hne⟩
    cases hval : t.claim.mayBelongToAnother owner with
    | true => rfl
    | false =>
      exact False.elim (hne (mayBelongToAnother_false_implies_sole_owner t owner hinv hval o ho))

/-! ## Part (b): Non-Vacuity Bug Witness (Interleaving Breaks `last_added` Dedup) -/

/-- Interleaving `add(A), add(B), add(A)` bypasses `last_added` deduplication,
    corrupting both `count` (3 instead of 2) and `owners_xor` (`B` instead of `A ^^^ B`).
    Removing `B` and `A` then leaves a phantom claim (`count = 1, xor = A`). -/
theorem interleaved_add_corrupts_claim :
    let ownerA : Owner := 0x1000#64
    let ownerB : Owner := 0x2000#64
    let c3 := (({} : Claim).addStep ownerA).addStep ownerB |>.addStep ownerA
    let c5 := (c3.removeStep ownerB).removeStep ownerA
    ownerA ≠ ownerB ∧
    c3.count = 3 ∧
    c3.count ≠ ([ownerA, ownerB] : List Owner).length ∧
    c3.ownersXor = ownerB ∧
    c3.ownersXor ≠ xorList [ownerA, ownerB] ∧
    c5.count = 1 ∧
    c5.ownersXor = ownerA ∧
    c5.mayBelongToAnother ownerB = true := by
  decide

/-! ## Part (c): Fixed `Candidates` Alias-Scan Completeness (`file_owners.zig:148-191`) -/

abbrev Dir := String
abbrev Name := String

/-- Resolved absolute path decomposed into `(dirname, basename)`. -/
structure FilePath where
  dir : Dir
  name : Name
deriving DecidableEq, Repr

/-- Fixed `Candidates` with `parent_for_name : Name → Option (Option Dir)`:
    - `none`: no candidate has this basename
    - `some (some d)`: all candidates with this basename live in directory `d`
    - `some none`: at least two distinct candidate directories share this basename -/
structure Candidates where
  files : List FilePath := []
  parentForName : Name → Option (Option Dir) := fun _ => none

/-- Exact model of `Candidates.add` (`src/daemon/file_owners.zig:157-168`). -/
def Candidates.add (c : Candidates) (fp : FilePath) : Candidates :=
  let updated :=
    match c.parentForName fp.name with
    | none => some (some fp.dir)
    | some none => some none
    | some (some existing) =>
      if existing == fp.dir then some (some existing) else some none
  { files := fp :: c.files
    parentForName := fun n => if n == fp.name then updated else c.parentForName n }

/-- Build `Candidates` from a list of candidate files. -/
def Candidates.ofList (fps : List FilePath) : Candidates :=
  fps.foldl Candidates.add {}

/-- Whether a claimed file triggers inclusion in `AliasScan` (`file_owners.zig:177-186`). -/
def Candidates.needsScanFor (c : Candidates) (fp : FilePath) : Bool :=
  match c.parentForName fp.name with
  | none => false
  | some none => true
  | some (some parent) => parent != fp.dir

/-- Model of `Candidates.scan` returning the set of scanned directories (`file_owners.zig:170-190`). -/
def Candidates.scan (c : Candidates) (claimed : List FilePath) : Option (List Dir) :=
  let matchedDirs := (claimed.filter c.needsScanFor).map FilePath.dir
  if matchedDirs.isEmpty then none
  else some (matchedDirs ++ c.files.map FilePath.dir)

/-- Exact invariant characterizing `parentForName` in terms of `files`. -/
structure Candidates.Inv (c : Candidates) : Prop where
  noneIff : ∀ n, c.parentForName n = none ↔ ∀ fp ∈ c.files, fp.name ≠ n
  uniqueIff : ∀ n d, c.parentForName n = some (some d) ↔
    (∃ fp ∈ c.files, fp.name = n) ∧ (∀ fp ∈ c.files, fp.name = n → fp.dir = d)
  multiIff : ∀ n, c.parentForName n = some none ↔
    ∃ fp1 ∈ c.files, ∃ fp2 ∈ c.files, fp1.name = n ∧ fp2.name = n ∧ fp1.dir ≠ fp2.dir

private theorem candidates_empty_inv : Candidates.Inv {} := by
  refine ⟨?_, ?_, ?_⟩
  · intro n; simp
  · intro n d; simp
  · intro n; simp

private theorem candidates_add_inv (c : Candidates) (fp : FilePath) (hinv : c.Inv) :
    (c.add fp).Inv := by
  refine ⟨?_, ?_, ?_⟩
  · intro n
    by_cases hne : n = fp.name
    · subst hne
      simp only [Candidates.add, beq_self_eq_true, ↓reduceIte]
      constructor
      · intro h
        cases hcur : c.parentForName fp.name with
        | none => simp [hcur] at h
        | some v =>
          cases v with
          | none => simp [hcur] at h
          | some ex =>
            by_cases hex : ex == fp.dir <;> simp [hcur, hex] at h
      · intro hall
        exact False.elim (hall fp (List.Mem.head _) rfl)
    · have hbeq : (n == fp.name) = false := beq_false_of_ne hne
      simp only [Candidates.add, hbeq, Bool.false_eq_true, ↓reduceIte]
      rw [hinv.noneIff n]
      constructor
      · intro hall x hx
        cases hx with
        | head => exact Ne.symm hne
        | tail _ htl => exact hall x htl
      · intro hall x hx
        exact hall x (List.Mem.tail _ hx)
  · intro n d
    by_cases hne : n = fp.name
    · subst hne
      simp only [Candidates.add, beq_self_eq_true, ↓reduceIte]
      cases hcur : c.parentForName fp.name with
      | none =>
        have hno := (hinv.noneIff fp.name).mp hcur
        simp only [Option.some.injEq]
        constructor
        · intro heq
          subst heq
          refine ⟨⟨fp, List.Mem.head _, rfl⟩, ?_⟩
          intro x hx hxn
          cases hx with
          | head => rfl
          | tail _ htl => exact False.elim (hno x htl hxn)
        · rintro ⟨_, hall⟩
          exact hall fp (List.Mem.head _) rfl
      | some v =>
        cases v with
        | none =>
          obtain ⟨fp1, h1, fp2, h2, hn1, hn2, hdiff⟩ := (hinv.multiIff fp.name).mp hcur
          simp only [Option.some.injEq, reduceCtorEq, false_iff]
          rintro ⟨_, hall⟩
          have hd1 := hall fp1 (List.Mem.tail _ h1) hn1
          have hd2 := hall fp2 (List.Mem.tail _ h2) hn2
          exact hdiff (hd1.trans hd2.symm)
        | some ex =>
          obtain ⟨⟨fp0, h0, hn0⟩, hall0⟩ := (hinv.uniqueIff fp.name ex).mp hcur
          by_cases hex : ex = fp.dir
          · subst hex
            simp only [beq_self_eq_true, ↓reduceIte, Option.some.injEq]
            constructor
            · intro heq
              subst heq
              refine ⟨⟨fp, List.Mem.head _, rfl⟩, ?_⟩
              intro x hx hxn
              cases hx with
              | head => rfl
              | tail _ htl => exact hall0 x htl hxn
            · rintro ⟨_, hall⟩
              exact hall fp (List.Mem.head _) rfl
          · have hbeq : (ex == fp.dir) = false := beq_false_of_ne hex
            simp only [hbeq, Bool.false_eq_true, ↓reduceIte, Option.some.injEq, reduceCtorEq, false_iff]
            rintro ⟨_, hall⟩
            have hd0 := hall fp0 (List.Mem.tail _ h0) hn0
            have hdf := hall fp (List.Mem.head _) rfl
            have hex0 := hall0 fp0 h0 hn0
            exact hex (hex0.symm.trans (hd0.trans hdf.symm))
    · have hbeq : (n == fp.name) = false := beq_false_of_ne hne
      simp only [Candidates.add, hbeq, Bool.false_eq_true, ↓reduceIte]
      rw [hinv.uniqueIff n d]
      constructor
      · rintro ⟨⟨fp0, h0, hn0⟩, hall⟩
        refine ⟨⟨fp0, List.Mem.tail _ h0, hn0⟩, ?_⟩
        intro x hx hxn
        cases hx with
        | head => exact False.elim (hne hxn.symm)
        | tail _ htl => exact hall x htl hxn
      · rintro ⟨⟨fp0, h0, hn0⟩, hall⟩
        have h0' : fp0 ∈ c.files := by
          cases h0 with
          | head => exact False.elim (hne hn0.symm)
          | tail _ htl => exact htl
        exact ⟨⟨fp0, h0', hn0⟩, fun x hx hxn => hall x (List.Mem.tail _ hx) hxn⟩
  · intro n
    by_cases hne : n = fp.name
    · subst hne
      simp only [Candidates.add, beq_self_eq_true, ↓reduceIte]
      cases hcur : c.parentForName fp.name with
      | none =>
        have hno := (hinv.noneIff fp.name).mp hcur
        simp only [Option.some.injEq, reduceCtorEq, false_iff]
        rintro ⟨fp1, h1, fp2, h2, hn1, hn2, hdiff⟩
        have heq1 : fp1 = fp := by
          cases h1 with
          | head => rfl
          | tail _ htl => exact False.elim (hno fp1 htl hn1)
        have heq2 : fp2 = fp := by
          cases h2 with
          | head => rfl
          | tail _ htl => exact False.elim (hno fp2 htl hn2)
        subst heq1; subst heq2
        exact hdiff rfl
      | some v =>
        cases v with
        | none =>
          obtain ⟨fp1, h1, fp2, h2, hn1, hn2, hdiff⟩ := (hinv.multiIff fp.name).mp hcur
          simp only [true_iff]
          exact ⟨fp1, List.Mem.tail _ h1, fp2, List.Mem.tail _ h2, hn1, hn2, hdiff⟩
        | some ex =>
          obtain ⟨⟨fp0, h0, hn0⟩, hall0⟩ := (hinv.uniqueIff fp.name ex).mp hcur
          by_cases hex : ex = fp.dir
          · subst hex
            simp only [beq_self_eq_true, ↓reduceIte, Option.some.injEq, reduceCtorEq, false_iff]
            rintro ⟨fp1, h1, fp2, h2, hn1, hn2, hdiff⟩
            have hd1 : fp1.dir = fp.dir := by
              cases h1 with
              | head => rfl
              | tail _ htl => exact hall0 fp1 htl hn1
            have hd2 : fp2.dir = fp.dir := by
              cases h2 with
              | head => rfl
              | tail _ htl => exact hall0 fp2 htl hn2
            exact hdiff (hd1.trans hd2.symm)
          · have hbeq : (ex == fp.dir) = false := beq_false_of_ne hex
            simp only [hbeq, Bool.false_eq_true, ↓reduceIte, true_iff]
            have hex0 := hall0 fp0 h0 hn0
            exact ⟨fp0, List.Mem.tail _ h0, fp, List.Mem.head _, hn0, rfl, hex0.symm ▸ hex⟩
    · have hbeq : (n == fp.name) = false := beq_false_of_ne hne
      simp only [Candidates.add, hbeq, Bool.false_eq_true, ↓reduceIte]
      rw [hinv.multiIff n]
      constructor
      · rintro ⟨fp1, h1, fp2, h2, hn1, hn2, hdiff⟩
        exact ⟨fp1, List.Mem.tail _ h1, fp2, List.Mem.tail _ h2, hn1, hn2, hdiff⟩
      · rintro ⟨fp1, h1, fp2, h2, hn1, hn2, hdiff⟩
        have h1' : fp1 ∈ c.files := by
          cases h1 with
          | head => exact False.elim (hne hn1.symm)
          | tail _ htl => exact htl
        have h2' : fp2 ∈ c.files := by
          cases h2 with
          | head => exact False.elim (hne hn2.symm)
          | tail _ htl => exact htl
        exact ⟨fp1, h1', fp2, h2', hn1, hn2, hdiff⟩

private theorem candidates_foldl_inv (c : Candidates) (fps : List FilePath) (hinv : c.Inv) :
    (fps.foldl Candidates.add c).Inv := by
  induction fps generalizing c with
  | nil => exact hinv
  | cons fp rest ih =>
    exact ih (c.add fp) (candidates_add_inv c fp hinv)

private theorem candidates_foldl_files_mem (c : Candidates) (fps : List FilePath) (x : FilePath) :
    x ∈ (fps.foldl Candidates.add c).files ↔ x ∈ c.files ∨ x ∈ fps := by
  induction fps generalizing c with
  | nil => simp
  | cons fp rest ih =>
    simp only [List.foldl_cons, ih, Candidates.add, List.mem_cons]
    exact ⟨fun h => by rcases h with (h | h) | h; exact Or.inr (Or.inl h); exact Or.inl h; exact Or.inr (Or.inr h),
           fun h => by rcases h with h | h | h; exact Or.inl (Or.inr h); exact Or.inl (Or.inl h); exact Or.inr h⟩

theorem candidates_ofList_inv (fps : List FilePath) : (Candidates.ofList fps).Inv :=
  candidates_foldl_inv {} fps candidates_empty_inv

theorem candidates_ofList_mem (fps : List FilePath) (x : FilePath) :
    x ∈ (Candidates.ofList fps).files ↔ x ∈ fps := by
  simpa [Candidates.ofList] using candidates_foldl_files_mem {} fps x

/-- Alias-Scan Completeness: for ANY candidate list and ANY claimed list, if some
    candidate and some claimed file share a basename in DIFFERENT parent directories,
    `Candidates.scan` ALWAYS returns `some dirs` containing BOTH directories. -/
theorem candidates_scan_complete (candList claimed : List FilePath)
    (cand cl : FilePath) (hcand : cand ∈ candList) (hcl : cl ∈ claimed)
    (hname : cand.name = cl.name) (hdir : cand.dir ≠ cl.dir) :
    ∃ dirs, (Candidates.ofList candList).scan claimed = some dirs ∧
      cand.dir ∈ dirs ∧ cl.dir ∈ dirs := by
  let c := Candidates.ofList candList
  have hinv : c.Inv := candidates_ofList_inv candList
  have hcand' : cand ∈ c.files := (candidates_ofList_mem candList cand).mpr hcand
  have hneeds : c.needsScanFor cl = true := by
    simp only [Candidates.needsScanFor]
    cases hcur : c.parentForName cl.name with
    | none =>
      have hno := (hinv.noneIff cl.name).mp hcur
      exact False.elim (hno cand hcand' hname)
    | some v =>
      cases v with
      | none => rfl
      | some parent =>
        have hall := ((hinv.uniqueIff cl.name parent).mp hcur).2
        have hpar : cand.dir = parent := hall cand hcand' hname
        have hne : parent ≠ cl.dir := hpar ▸ hdir
        simpa [bne_iff_ne] using hne
  have hclFilt : cl ∈ claimed.filter c.needsScanFor :=
    List.mem_filter.mpr ⟨hcl, hneeds⟩
  have hclDir : cl.dir ∈ (claimed.filter c.needsScanFor).map FilePath.dir :=
    List.mem_map.mpr ⟨cl, hclFilt, rfl⟩
  have hcandDir : cand.dir ∈ c.files.map FilePath.dir :=
    List.mem_map.mpr ⟨cand, hcand', rfl⟩
  have hnonempty : ((claimed.filter c.needsScanFor).map FilePath.dir).isEmpty = false := by
    cases hxs : (claimed.filter c.needsScanFor).map FilePath.dir with
    | nil => rw [hxs] at hclDir; cases hclDir
    | cons _ _ => rfl
  refine ⟨(claimed.filter c.needsScanFor).map FilePath.dir ++ c.files.map FilePath.dir, ?_, ?_, ?_⟩
  · simp [Candidates.scan, c, hnonempty]
  · exact List.mem_append_right _ hcandDir
  · exact List.mem_append_left _ hclDir

/-- Converse soundness: if `Candidates.scan` returns `none`, then no candidate and
    claimed file share a basename in different parent directories. -/
theorem candidates_scan_none_implies_no_cross_dir_alias (candList claimed : List FilePath)
    (hnone : (Candidates.ofList candList).scan claimed = none) :
    ∀ cand ∈ candList, ∀ cl ∈ claimed, cand.name = cl.name → cand.dir = cl.dir := by
  intro cand hcand cl hcl hname
  by_cases hdir : cand.dir = cl.dir
  · exact hdir
  · obtain ⟨dirs, hsome, _, _⟩ :=
      candidates_scan_complete candList claimed cand cl hcand hcl hname hdir
    rw [hsome] at hnone
    cases hnone

/-! ## Part (d): Non-Vacuity Bug Witness (Historical Single-Parent Overwrite Bug) -/

/-- Historical buggy `Candidates` storing only `Name → Option Dir` and overwriting on `put`. -/
structure BuggyCandidates where
  files : List FilePath := []
  parentForName : Name → Option Dir := fun _ => none

def BuggyCandidates.add (c : BuggyCandidates) (fp : FilePath) : BuggyCandidates :=
  { files := fp :: c.files
    parentForName := fun n => if n == fp.name then some fp.dir else c.parentForName n }

def BuggyCandidates.ofList (fps : List FilePath) : BuggyCandidates :=
  fps.foldl BuggyCandidates.add {}

def BuggyCandidates.needsScanFor (c : BuggyCandidates) (fp : FilePath) : Bool :=
  match c.parentForName fp.name with
  | none => false
  | some parent => parent != fp.dir

def BuggyCandidates.scan (c : BuggyCandidates) (claimed : List FilePath) : Option (List Dir) :=
  let matchedDirs := (claimed.filter c.needsScanFor).map FilePath.dir
  if matchedDirs.isEmpty then none
  else some (matchedDirs ++ c.files.map FilePath.dir)

/-- Historical bug witness: when candidates contain `/dir1/shared.bin` and `/dir2/shared.bin`
    and `claims` owns `/dir2/shared.bin`, the old overwrite model returns `none` (missing the
    potential `/dir1` ↔ `/dir2` symlink alias!), whereas the fixed `Candidates` scans both dirs. -/
theorem buggy_candidates_misses_alias :
    let cand1 : FilePath := ⟨"/dir1", "shared.bin"⟩
    let cand2 : FilePath := ⟨"/dir2", "shared.bin"⟩
    let claim : FilePath := ⟨"/dir2", "shared.bin"⟩
    cand1.name = claim.name ∧
    cand1.dir ≠ claim.dir ∧
    (BuggyCandidates.ofList [cand1, cand2]).scan [claim] = none ∧
    ∃ dirs, (Candidates.ofList [cand1, cand2]).scan [claim] = some dirs ∧
      "/dir1" ∈ dirs ∧ "/dir2" ∈ dirs := by
  refine ⟨rfl, by decide, rfl, ?_⟩
  exact candidates_scan_complete
    [⟨"/dir1", "shared.bin"⟩, ⟨"/dir2", "shared.bin"⟩]
    [⟨"/dir2", "shared.bin"⟩]
    ⟨"/dir1", "shared.bin"⟩
    ⟨"/dir2", "shared.bin"⟩
    (List.Mem.head _)
    (List.Mem.head _)
    rfl
    (by decide)

/-! ## Part (e): Manifest Path Containment (`src/storage/manifest.zig:168-190`) -/

/-- Byte-level path component, matching Zig `[]const u8`. -/
abbrev Component := List UInt8

def maxNameBytes : Nat := 255
def byteNul : UInt8 := 0
def byteDot : UInt8 := 46       -- '.'
def byteSlash : UInt8 := 47     -- '/'
def byteBackslash : UInt8 := 92 -- '\\'

/-- Component validator matching `validateComponent` in `src/storage/manifest.zig:168-190`
    for a given platform path separator `sep` (`'/'` on POSIX). Also rejects leading `'/'`
    (absolute paths), empty components, `.`, `..`, NUL bytes, and overlong names. -/
def validateComponentForSep (sep : UInt8) (comp : Component) : Bool :=
  !comp.isEmpty &&
  comp.length <= maxNameBytes &&
  comp != [byteDot] &&
  comp != [byteDot, byteDot] &&
  comp.head? != some byteSlash &&
  !comp.contains byteNul &&
  !comp.contains sep

/-- Cross-platform strict component validator rejecting both `'/'` and `'\\'`. -/
def validateComponent (comp : Component) : Bool :=
  validateComponentForSep byteSlash comp && !comp.contains byteBackslash

/-- A validated relative path is a non-empty list of validated components
    (matching `joinValidatedPathWithoutRoot` / `validatePath` in `manifest.zig:139-166`). -/
def validateRelativePath (comps : List Component) : Bool :=
  !comps.isEmpty && comps.all validateComponent

/-- POSIX-exact variant matching `manifest.zig:168-190` on Linux/macOS (`fs.path.sep == '/'`). -/
def validateRelativePathPosix (comps : List Component) : Bool :=
  !comps.isEmpty && comps.all (validateComponentForSep byteSlash)

/-- Every `validateComponent`-accepted component is also accepted on POSIX. -/
theorem validateComponent_implies_posix (comp : Component)
    (h : validateComponent comp = true) :
    validateComponentForSep byteSlash comp = true := by
  simp only [validateComponent, Bool.and_eq_true] at h
  exact h.1

private theorem contains_eq_false_iff_not_mem (l : List UInt8) (b : UInt8) :
    l.contains b = false ↔ b ∉ l := by
  simp

/-- Individual safety properties implied by POSIX `validateComponentForSep byteSlash`. -/
theorem validateComponent_posix_props (comp : Component)
    (h : validateComponentForSep byteSlash comp = true) :
    comp ≠ [] ∧
    comp.length ≤ maxNameBytes ∧
    comp ≠ [byteDot] ∧
    comp ≠ [byteDot, byteDot] ∧
    comp.head? ≠ some byteSlash ∧
    byteNul ∉ comp ∧
    byteSlash ∉ comp := by
  simp only [validateComponentForSep, Bool.and_eq_true, Bool.not_eq_true',
    bne_iff_ne, List.isEmpty_eq_false_iff, decide_eq_true_eq,
    contains_eq_false_iff_not_mem] at h
  rcases h with ⟨⟨⟨⟨⟨⟨hne, hlen⟩, hdot⟩, hdotdot⟩, hhead⟩, hnul⟩, hslash⟩
  exact ⟨hne, hlen, hdot, hdotdot, hhead, hnul, hslash⟩

/-- Individual safety properties implied by strict `validateComponent` (including no `'\\'`). -/
theorem validateComponent_props (comp : Component)
    (h : validateComponent comp = true) :
    comp ≠ [] ∧
    comp.length ≤ maxNameBytes ∧
    comp ≠ [byteDot] ∧
    comp ≠ [byteDot, byteDot] ∧
    comp.head? ≠ some byteSlash ∧
    byteNul ∉ comp ∧
    byteSlash ∉ comp ∧
    byteBackslash ∉ comp := by
  simp only [validateComponent, Bool.and_eq_true, Bool.not_eq_true',
    contains_eq_false_iff_not_mem] at h
  obtain ⟨h1, h2, h3, h4, h5, h6, h7⟩ := validateComponent_posix_props comp h.1
  exact ⟨h1, h2, h3, h4, h5, h6, h7, h.2⟩

/-- Abstract directory-stack path resolution starting from `root` (stored in normal order).
    Returns `none` if any component escapes above `root`, is absolute, empty, or contains
    embedded separators/NUL. -/
def resolveFromRoot (root : List Component) : List Component → Option (List Component)
  | [] => some root
  | c :: rest =>
    if c.isEmpty || c.head? == some byteSlash || c.contains byteSlash || c.contains byteNul then
      none
    else if c == [byteDot] then
      resolveFromRoot root rest
    else if c == [byteDot, byteDot] then
      match root with
      | [] => none
      | _ => resolveFromRoot root.dropLast rest
    else
      resolveFromRoot (root ++ [c]) rest

/-- Path Containment Theorem (POSIX `manifest.zig`): resolving any validated relative path
    from any `root` succeeds with exact path `root ++ rel` (so `root` is always a strict prefix
    and no parent traversal or absolute escape can occur). -/
theorem manifest_path_containment_posix (root rel : List Component)
    (hval : validateRelativePathPosix rel = true) :
    resolveFromRoot root rel = some (root ++ rel) ∧
    root.length < (root ++ rel).length := by
  simp only [validateRelativePathPosix, Bool.and_eq_true, Bool.not_eq_true',
    List.isEmpty_eq_false_iff, List.all_eq_true] at hval
  rcases hval with ⟨hne, hall⟩
  have hresolve : ∀ (r xs : List Component),
      (∀ c ∈ xs, validateComponentForSep byteSlash c = true) →
      resolveFromRoot r xs = some (r ++ xs) := by
    intro r xs
    induction xs generalizing r with
    | nil =>
      intro _
      simp [resolveFromRoot]
    | cons c rest ih =>
      intro hxs
      have hc := validateComponent_posix_props c (hxs c (List.Mem.head _))
      rcases hc with ⟨hcNe, _, hcDot, hcDotDot, hcHead, hcNul, hcSlash⟩
      have hEmpty : c.isEmpty = false := List.isEmpty_eq_false_iff.mpr hcNe
      have hHeadB : (c.head? == some byteSlash) = false := beq_false_of_ne hcHead
      have hSlashB : c.contains byteSlash = false := (contains_eq_false_iff_not_mem c byteSlash).mpr hcSlash
      have hNulB : c.contains byteNul = false := (contains_eq_false_iff_not_mem c byteNul).mpr hcNul
      have hDotB : (c == [byteDot]) = false := beq_false_of_ne hcDot
      have hDotDotB : (c == [byteDot, byteDot]) = false := beq_false_of_ne hcDotDot
      simp only [resolveFromRoot, hEmpty, hHeadB, hSlashB, hNulB, hDotB, hDotDotB,
        Bool.or_self, Bool.false_eq_true, ↓reduceIte]
      rw [ih (r ++ [c]) (fun x hx => hxs x (List.Mem.tail _ hx))]
      simp [List.append_assoc]
  refine ⟨hresolve root rel hall, ?_⟩
  have hlenPos : 0 < rel.length := List.length_pos_iff.mpr hne
  simp only [List.length_append]
  omega

/-- Path Containment Theorem (strict validator also rejecting `'\\'`). -/
theorem manifest_path_containment (root rel : List Component)
    (hval : validateRelativePath rel = true) :
    resolveFromRoot root rel = some (root ++ rel) ∧
    root.length < (root ++ rel).length ∧
    ∀ c ∈ rel, byteBackslash ∉ c := by
  simp only [validateRelativePath, Bool.and_eq_true, Bool.not_eq_true',
    List.isEmpty_eq_false_iff, List.all_eq_true] at hval
  rcases hval with ⟨hne, hall⟩
  have hposix : validateRelativePathPosix rel = true := by
    simp only [validateRelativePathPosix, Bool.and_eq_true, Bool.not_eq_true',
      List.isEmpty_eq_false_iff, List.all_eq_true]
    exact ⟨hne, fun c hc => validateComponent_implies_posix c (hall c hc)⟩
  obtain ⟨hres, hlt⟩ := manifest_path_containment_posix root rel hposix
  exact ⟨hres, hlt, fun c hc => (validateComponent_props c (hall c hc)).2.2.2.2.2.2.2⟩

/-- Join components with `'/'` (`joinValidatedPathWithoutRoot` in `manifest.zig:146-166`). -/
def joinWithSlash : List Component → List UInt8
  | [] => []
  | [c] => c
  | c :: rest => c ++ [byteSlash] ++ joinWithSlash rest

/-- Joining a validated relative path produces a non-empty relative byte sequence
    that never starts with `'/'` and contains no NUL byte. -/
theorem joinWithSlash_safe (rel : List Component)
    (hval : validateRelativePathPosix rel = true) :
    let joined := joinWithSlash rel
    joined ≠ [] ∧ joined.head? ≠ some byteSlash ∧ byteNul ∉ joined := by
  simp only [validateRelativePathPosix, Bool.and_eq_true, Bool.not_eq_true',
    List.isEmpty_eq_false_iff, List.all_eq_true] at hval
  rcases hval with ⟨hne, hall⟩
  cases rel with
  | nil => exact False.elim (hne rfl)
  | cons c rest =>
    have hc := validateComponent_posix_props c (hall c (List.Mem.head _))
    have hnulRest : ∀ xs : List Component,
        (∀ x ∈ xs, validateComponentForSep byteSlash x = true) →
        byteNul ∉ joinWithSlash xs := by
      intro xs
      induction xs with
      | nil => intro _; simp [joinWithSlash]
      | cons a tl ih =>
        intro hxs
        have haNul := (validateComponent_posix_props a (hxs a (List.Mem.head _))).2.2.2.2.2.1
        cases tl with
        | nil => simpa [joinWithSlash] using haNul
        | cons b tl2 =>
          simp only [joinWithSlash, List.mem_append, List.mem_cons, List.not_mem_nil, or_false]
          rintro ((h | h) | h)
          · exact haNul h
          · cases h
          · exact ih (fun x hx => hxs x (List.Mem.tail _ hx)) h
    cases rest with
    | nil =>
      exact ⟨hc.1, hc.2.2.2.2.1, hc.2.2.2.2.2.1⟩
    | cons d tl =>
      have hcNonEmpty : c ≠ [] := hc.1
      have hcHead : c.head? ≠ some byteSlash := hc.2.2.2.2.1
      have hjoinNe : c ++ [byteSlash] ++ joinWithSlash (d :: tl) ≠ [] := by
        intro h
        cases c with
        | nil => exact hcNonEmpty rfl
        | cons _ _ => simp at h
      have hjoinHead : (c ++ [byteSlash] ++ joinWithSlash (d :: tl)).head? ≠ some byteSlash := by
        cases c with
        | nil => exact False.elim (hcNonEmpty rfl)
        | cons b bs =>
          simpa using hcHead
      exact ⟨hjoinNe, hjoinHead, hnulRest (c :: d :: tl) hall⟩

end Varuna.FileOwners
