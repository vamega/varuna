-- @provenance: commit=c932d447 files=[src/storage/torrent_store_writer.zig] symbols=[TorrentStoreWriter, submit, status, settle, destroy, rejection_tracking_lost_from]
/-!
# Fail-Closed Persistence Ticket Soundness (`src/storage/torrent_store_writer.zig`)

Before deleting or moving torrent data on disk, the event loop submits a
database change to `TorrentStoreWriter` and waits for `status(ticket) == .saved`.
If recording a rejected ticket in `self.rejected` runs out of memory, the writer
sets the monotonic watermark `rejection_tracking_lost_from` and fails closed on
every subsequent ticket.

Proves for **arbitrary** ticket counts (`Nat`) and **arbitrary** OOM schedules:
1. **Fail-Closed Soundness**: `status(t) = .saved → actuallySaved(t)` (never reports
   a rejected or unsettled ticket as saved).
2. **Exact Loss Conservation**: `destroy`'s formula
   `(submitted - settled) + rejected.length + unrecorded_rejections` equals the
   exact ground-truth count of unsaved tickets.
3. **Non-Vacuity Bug Witness**: inverting the watermark (`t < first`, matching
   `tests/mutants.zon` `store-rejection-history-oom-reports-saved`) falsely
   reports a rejected ticket as `.saved`.
-/

namespace Varuna.Instances.TorrentStoreWriter

inductive TicketStatus where
  | waiting
  | saved
  | rejected
  deriving DecidableEq, Repr

structure WriterState where
  submitted         : Nat
  settled           : Nat
  rejected          : List Nat
  lostFrom          : Option Nat
  unrecorded        : Nat
  /-- Ground-truth oracle: whether ticket `t` (1-indexed) was actually committed to SQLite. -/
  actuallySaved     : Nat → Bool
  /-- Ground-truth count of rejected tickets settled so far. -/
  trueRejectedCount : Nat

def WriterState.initial : WriterState where
  submitted := 0
  settled := 0
  rejected := []
  lostFrom := none
  unrecorded := 0
  actuallySaved := fun _ => false
  trueRejectedCount := 0

/-- Exact mirror of `TorrentStoreWriter.status` (`torrent_store_writer.zig:116-126`). -/
def WriterState.status (s : WriterState) (t : Nat) : TicketStatus :=
  if t > s.settled then .waiting
  else match s.lostFrom with
    | some first =>
      if t ≥ first then .rejected
      else if t ∈ s.rejected then .rejected else .saved
    | none =>
      if t ∈ s.rejected then .rejected else .saved

/-- Exact mirror of `TorrentStoreWriter.destroy`'s loss count (`torrent_store_writer.zig:95`). -/
def WriterState.reportedLost (s : WriterState) : Nat :=
  (s.submitted - s.settled) + s.rejected.length + s.unrecorded

def WriterState.trueLost (s : WriterState) : Nat :=
  (s.submitted - s.settled) + s.trueRejectedCount

/-- Strengthened inductive invariant linking OOM-degraded state to ground truth. -/
def WriterState.inv (s : WriterState) : Prop :=
  s.settled ≤ s.submitted ∧
  s.rejected.length + s.unrecorded = s.trueRejectedCount ∧
  (∀ f, s.lostFrom = some f → f ≤ s.settled) ∧
  (∀ t, 1 ≤ t → t ≤ s.settled → s.actuallySaved t = false →
    (t ∈ s.rejected ∨ (∃ first, s.lostFrom = some first ∧ t ≥ first))) ∧
  (∀ t, t > s.settled → s.actuallySaved t = false)

theorem WriterState.initial_inv : WriterState.initial.inv := by
  refine ⟨Nat.le_refl 0, rfl, ?_, ?_, ?_⟩
  · intro f hf; cases hf
  · intro t h1 h2; simp [WriterState.initial] at h2; omega
  · intro _ _; rfl

inductive WriterStep : WriterState → WriterState → Prop where
  | submit (s : WriterState) :
      WriterStep s { s with submitted := s.submitted + 1 }

  | settleSaved (s : WriterState)
      (hWaiting : s.settled < s.submitted) :
      WriterStep s { s with
        settled := s.settled + 1
        actuallySaved := fun x => if x = s.settled + 1 then true else s.actuallySaved x }

  | settleRejectedOk (s : WriterState)
      (hWaiting : s.settled < s.submitted) :
      WriterStep s { s with
        settled := s.settled + 1
        rejected := (s.settled + 1) :: s.rejected
        trueRejectedCount := s.trueRejectedCount + 1 }

  | settleRejectedOom (s : WriterState)
      (hWaiting : s.settled < s.submitted) :
      WriterStep s { s with
        settled := s.settled + 1
        unrecorded := s.unrecorded + 1
        lostFrom := match s.lostFrom with | some f => some f | none => some (s.settled + 1)
        trueRejectedCount := s.trueRejectedCount + 1 }

theorem writer_step_preserves_inv {s s' : WriterState}
    (hInv : s.inv) (hStep : WriterStep s s') :
    s'.inv := by
  rcases hInv with ⟨hLe, hCnt, hLfLe, hCov, hFuture⟩
  cases hStep with
  | submit =>
    dsimp only [WriterState.inv]
    refine ⟨by omega, hCnt, hLfLe, hCov, hFuture⟩
  | settleSaved hWaiting =>
    dsimp only [WriterState.inv]
    refine ⟨by omega, hCnt, ?_, ?_, ?_⟩
    · intro f hf; have := hLfLe f hf; omega
    · intro x h1 h2 hNotSaved
      by_cases hEq : x = s.settled + 1
      · subst hEq; simp at hNotSaved
      · simp only [hEq, ↓reduceIte] at hNotSaved
        exact hCov x h1 (by omega) hNotSaved
    · intro x hx
      have hNe : x ≠ s.settled + 1 := by omega
      simp only [hNe, ↓reduceIte]
      exact hFuture x (by omega)
  | settleRejectedOk hWaiting =>
    dsimp only [WriterState.inv]
    refine ⟨by omega, by simp; omega, ?_, ?_, ?_⟩
    · intro f hf; have := hLfLe f hf; omega
    · intro x h1 h2 hNotSaved
      by_cases hEq : x = s.settled + 1
      · subst hEq; exact Or.inl (List.mem_cons_self ..)
      · rcases hCov x h1 (by omega) hNotSaved with hIn | hLost
        · exact Or.inl (List.mem_cons_of_mem _ hIn)
        · exact Or.inr hLost
    · intro x hx
      exact hFuture x (by omega)
  | settleRejectedOom hWaiting =>
    dsimp only [WriterState.inv]
    refine ⟨by omega, by omega, ?_, ?_, ?_⟩
    · intro f hf
      cases hOld : s.lostFrom with
      | none =>
        rw [hOld] at hf; injection hf with hfEq; omega
      | some f0 =>
        rw [hOld] at hf; injection hf with hfEq; subst hfEq
        have := hLfLe f0 hOld; omega
    · intro x h1 h2 hNotSaved
      by_cases hEq : x = s.settled + 1
      · subst hEq
        cases hOld : s.lostFrom with
        | none => exact Or.inr ⟨s.settled + 1, by simp, Nat.le_refl _⟩
        | some f0 =>
          have := hLfLe f0 hOld
          exact Or.inr ⟨f0, by simp, by omega⟩
      · rcases hCov x h1 (by omega) hNotSaved with hIn | ⟨f0, hOld, hGe⟩
        · exact Or.inl hIn
        · exact Or.inr ⟨f0, by simp [hOld], hGe⟩
    · intro x hx
      exact hFuture x (by omega)

/-- Theorem 1 (Fail-Closed Soundness for ALL `u64` tickets and ALL OOM schedules):
    Whenever `status(t) = .saved`, ticket `t` was genuinely committed to SQLite! -/
theorem writer_fail_closed_sound (s : WriterState) (hInv : s.inv)
    (t : Nat) (hGe1 : 1 ≤ t) (hSaved : s.status t = .saved) :
    s.actuallySaved t = true := by
  rcases hInv with ⟨_, _, _, hCov, _⟩
  unfold WriterState.status at hSaved
  by_cases hGt : t > s.settled
  · simp [hGt] at hSaved
  · simp only [hGt, ↓reduceIte] at hSaved
    have hLe : t ≤ s.settled := by omega
    cases hAct : s.actuallySaved t
    · exfalso
      rcases hCov t hGe1 hLe hAct with hIn | ⟨first, hLf, hGeFirst⟩
      · cases hLf' : s.lostFrom with
        | none => simp [hLf', hIn] at hSaved
        | some f =>
          simp only [hLf'] at hSaved
          by_cases hTf : t ≥ f
          · simp [hTf] at hSaved
          · simp [hTf, hIn] at hSaved
      · simp [hLf, hGeFirst] at hSaved
    · rfl

/-- Theorem 2 (Exact Loss Conservation): `destroy()`'s reported loss count ALWAYS
    equals the true count of waiting + rejected tickets, even after arbitrary OOMs. -/
theorem writer_loss_conservation (s : WriterState) (hInv : s.inv) :
    s.reportedLost = s.trueLost := by
  unfold WriterState.reportedLost WriterState.trueLost
  have := hInv.2.1
  omega

/-- Non-Vacuity Bug Witness (`tests/mutants.zon` `store-rejection-history-oom-reports-saved`):
    Inverting `ticket >= first` to `ticket < first` causes a rejected OOM ticket
    (`t = 2`, `actuallySaved 2 = false`) to be falsely reported as `.saved`! -/
def buggyStatus (s : WriterState) (t : Nat) : TicketStatus :=
  if t > s.settled then .waiting
  else match s.lostFrom with
    | some first =>
      if t < first then .rejected
      else if t ∈ s.rejected then .rejected else .saved
    | none =>
      if t ∈ s.rejected then .rejected else .saved

theorem bug_inverted_watermark_reports_rejected_as_saved :
    ∃ s : WriterState, s.inv ∧
      buggyStatus s 2 = .saved ∧ s.actuallySaved 2 = false := by
  let s : WriterState := {
    submitted := 2
    settled := 2
    rejected := []
    lostFrom := some 2
    unrecorded := 1
    actuallySaved := fun x => x == 1
    trueRejectedCount := 1
  }
  have hInv : s.inv := by
    refine ⟨Nat.le_refl 2, rfl, ?_, ?_, ?_⟩
    · intro f hf; injection hf with h; subst h; exact Nat.le_refl 2
    · intro t h1 h2 hNot
      have hLe2 : t ≤ 2 := h2
      have ht2 : t = 2 := by
        have hNe1 : t ≠ 1 := by intro h; subst h; simp [s] at hNot
        omega
      subst ht2
      exact Or.inr ⟨2, rfl, Nat.le_refl 2⟩
    · intro t ht
      have hGt2 : t > 2 := ht
      have hNe1 : (t == 1) = false := beq_false_of_ne (by omega)
      exact hNe1
  refine ⟨s, hInv, ?_, rfl⟩
  decide

end Varuna.Instances.TorrentStoreWriter
