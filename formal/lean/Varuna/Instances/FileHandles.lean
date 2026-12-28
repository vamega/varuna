-- @provenance: commit=c932d447 files=[src/storage/writer.zig] symbols=[PieceStore, FileHandles, Sizing, Batch, SyncContext]
/-!
# Abandoned Storage Wait & Refcounted `FileHandles` Proof (`src/storage/writer.zig`)

Models the reference-counted `FileHandles` and `Sizing.Batch` abandonment design
landed in `efc591d5` (`progress-reports/2026-12-27-astra-review-fixes.md:14-15`):

- A live `PieceStore` holds 1 owner ref on `FileHandles`.
- Whenever `sync` fails `drain` (`drain_attempts = 3`) with `pending > 0` ops still
  in flight, it marks `SyncContext.abandoned = true` and calls `shared_files.retain()`.
- **Arbitrarily many** sequential abandoned `SyncContext` waits can coexist.
- Each completing CQE decrements `ctx.pending`; when `ctx.abandoned ∧ ctx.pending == 0`,
  it destroys `ctx` and calls `shared_files.release()`.
- `PieceStore.deinit` calls `shared_files.release()`.
- `FileHandles.files` are closed **if and only if** `owners` reaches 0 — proving:
  1. **No Use-After-Close**: no in-flight `fsync` ever touches closed descriptors.
  2. **No Double-Close**: descriptors close at most once.
  3. **No Permanent FD Leak**: once the store deinits AND every abandoned sync drains,
     `owners = 0` and the descriptors ARE closed.
-/

namespace Varuna.Instances.FileHandles

structure AbandonedSync where
  pending : Nat
  deriving DecidableEq, Repr

structure StoreWaitState where
  storeLive     : Bool
  owners        : Nat
  fdsClosed     : Bool
  closeCount    : Nat
  abandoned     : List AbandonedSync

def StoreWaitState.initial : StoreWaitState where
  storeLive := true
  owners := 1
  fdsClosed := false
  closeCount := 0
  abandoned := []

def activeCount (l : List AbandonedSync) : Nat := l.length

/-- Core invariant across arbitrarily many concurrent abandoned `SyncContext`s. -/
def StoreWaitState.inv (s : StoreWaitState) : Prop :=
  s.owners = (if s.storeLive then 1 else 0) + s.abandoned.length ∧
  (∀ ctx ∈ s.abandoned, ctx.pending ≥ 1) ∧
  (s.fdsClosed = true ↔ s.owners = 0) ∧
  s.closeCount = (if s.fdsClosed then 1 else 0)

theorem StoreWaitState.initial_inv : StoreWaitState.initial.inv := by
  refine ⟨by simp [StoreWaitState.initial], ?_, by simp [StoreWaitState.initial], by simp [StoreWaitState.initial]⟩
  intro ctx h; simp [StoreWaitState.initial] at h

inductive StoreWaitStep : StoreWaitState → StoreWaitState → Prop where
  /-- A `sync` wait fails `drain` with `k ≥ 1` ops still in flight: calls `retain()`. -/
  | abandonSync (s : StoreWaitState) (k : Nat)
      (hStore : s.storeLive = true)
      (hPos : k ≥ 1) :
      StoreWaitStep s { s with
        owners := s.owners + 1
        abandoned := ⟨k⟩ :: s.abandoned }

  /-- An op finishes on an abandoned sync that still has `k + 1` ops left (`k ≥ 1`). -/
  | syncOpPartial (s : StoreWaitState) (pre post : List AbandonedSync) (k : Nat)
      (hPos : k ≥ 1)
      (hEq : s.abandoned = pre ++ ⟨k + 1⟩ :: post) :
      StoreWaitStep s { s with
        abandoned := pre ++ ⟨k⟩ :: post }

  /-- The LAST op finishes on an abandoned sync (`pending = 1 → 0`): destroys ctx and
      calls `FileHandles.release()`, closing fds iff `owners` drops to 0! -/
  | syncOpFinal (s : StoreWaitState) (pre post : List AbandonedSync)
      (hEq : s.abandoned = pre ++ ⟨1⟩ :: post) :
      StoreWaitStep s { s with
        owners := s.owners - 1
        fdsClosed := s.fdsClosed || ((s.owners - 1) == 0)
        closeCount := s.closeCount + (if (s.owners - 1) == 0 then 1 else 0)
        abandoned := pre ++ post }

  /-- `PieceStore.deinit`: calls `FileHandles.release()`, closing fds iff `owners` drops to 0! -/
  | storeDeinit (s : StoreWaitState)
      (hStore : s.storeLive = true) :
      StoreWaitStep s { s with
        storeLive := false
        owners := s.owners - 1
        fdsClosed := s.fdsClosed || ((s.owners - 1) == 0)
        closeCount := s.closeCount + (if (s.owners - 1) == 0 then 1 else 0) }

theorem store_wait_step_preserves_inv {s s' : StoreWaitState}
    (hInv : s.inv) (hStep : StoreWaitStep s s') :
    s'.inv := by
  rcases hInv with ⟨hOwn, hPend, hClosed, hCnt⟩
  cases hStep with
  | abandonSync k hStore hPos =>
    have hOpen : s.fdsClosed = false := by
      cases hc : s.fdsClosed
      · rfl
      · have := hClosed.mp hc; rw [hStore] at hOwn; simp at hOwn; omega
    refine ⟨?_, ?_, ?_, hCnt⟩
    · simp [hStore] at hOwn ⊢; omega
    · intro ctx hMem
      cases hMem with
      | head => exact hPos
      | tail _ h => exact hPend ctx h
    · simp [hOpen]
  | syncOpPartial pre post k hPos hEq =>
    refine ⟨?_, ?_, hClosed, hCnt⟩
    · rw [hOwn, hEq]; simp
    · intro ctx hMem
      simp only [List.mem_append, List.mem_cons] at hMem
      rcases hMem with hPre | rfl | hPost
      · exact hPend ctx (by rw [hEq]; simp [hPre])
      · exact hPos
      · exact hPend ctx (by rw [hEq]; simp [hPost])
  | syncOpFinal pre post hEq =>
    have hOwnPos : s.owners ≥ 1 := by rw [hOwn, hEq]; simp; omega
    have hOpen : s.fdsClosed = false := by
      cases hc : s.fdsClosed
      · rfl
      · have := hClosed.mp hc; omega
    refine ⟨?_, ?_, ?_, ?_⟩
    · rw [hOwn, hEq]; simp; omega
    · intro ctx hMem
      simp only [List.mem_append] at hMem
      rcases hMem with hPre | hPost
      · exact hPend ctx (by rw [hEq]; simp [hPre])
      · exact hPend ctx (by rw [hEq]; simp [hPost])
    · by_cases hZ : s.owners - 1 = 0
      · simp [hOpen, hZ]
      · have hB : (s.owners - 1 == 0) = false := beq_false_of_ne hZ
        simp [hOpen, hB, hZ]
    · by_cases hZ : s.owners - 1 = 0
      · simp [hOpen, hZ] at hCnt ⊢; omega
      · have hB : (s.owners - 1 == 0) = false := beq_false_of_ne hZ
        simp [hOpen, hB] at hCnt ⊢; exact hCnt
  | storeDeinit hStore =>
    have hOwnPos : s.owners ≥ 1 := by rw [hOwn, hStore]; simp
    have hOpen : s.fdsClosed = false := by
      cases hc : s.fdsClosed
      · rfl
      · have := hClosed.mp hc; omega
    refine ⟨?_, hPend, ?_, ?_⟩
    · rw [hOwn, hStore]; simp
    · by_cases hZ : s.owners - 1 = 0
      · simp [hOpen, hZ]
      · have hB : (s.owners - 1 == 0) = false := beq_false_of_ne hZ
        simp [hOpen, hB, hZ]
    · by_cases hZ : s.owners - 1 = 0
      · simp [hOpen, hZ] at hCnt ⊢; omega
      · have hB : (s.owners - 1 == 0) = false := beq_false_of_ne hZ
        simp [hOpen, hB] at hCnt ⊢; exact hCnt

/-- Safety Corollary 1 (No Use-After-Close): while ANY abandoned sync has ops in flight
    (or the store is live), the descriptors are NEVER closed. -/
theorem file_handles_no_close_while_in_flight (s : StoreWaitState) (hInv : s.inv)
    (ctx : AbandonedSync) (hMem : ctx ∈ s.abandoned) :
    s.fdsClosed = false := by
  rcases hInv with ⟨hOwn, _, hClosed, _⟩
  have hLenPos : s.abandoned.length ≥ 1 := List.length_pos_of_mem hMem
  cases hc : s.fdsClosed
  · rfl
  · have h0 := hClosed.mp hc
    omega

/-- Safety Corollary 2 (No Double-Close): `closeCount ≤ 1` always. -/
theorem file_handles_no_double_close (s : StoreWaitState) (hInv : s.inv) :
    s.closeCount ≤ 1 := by
  have hCnt := hInv.2.2.2
  cases hc : s.fdsClosed <;> simp [hc] at hCnt <;> omega

/-- Safety Corollary 3 (No Permanent FD Leak): once `PieceStore` deinits and all
    abandoned syncs complete, descriptors close exactly once (`closeCount = 1`). -/
theorem file_handles_closed_once_all_drained (s : StoreWaitState) (hInv : s.inv)
    (hStoreDead : s.storeLive = false) (hNoSync : s.abandoned = []) :
    s.owners = 0 ∧ s.fdsClosed = true ∧ s.closeCount = 1 := by
  rcases hInv with ⟨hOwn, _, hClosed, hCnt⟩
  have hO0 : s.owners = 0 := by rw [hOwn, hStoreDead, hNoSync]; simp
  have hC : s.fdsClosed = true := hClosed.mpr hO0
  have h1 : s.closeCount = 1 := by rw [hCnt, hC]; rfl
  exact ⟨hO0, hC, h1⟩

/-! ### Non-Vacuity Bug Witnesses (Matching `tests/mutants.zon` `storage-*`) -/

/-- Bug Witness 1 (`storage-store-closes-files-in-flight`):
    Closing `self.files` directly in `PieceStore.deinit` while an abandoned `SyncContext`
    still has `pending ≥ 1` closes fds while ops are in flight (`¬ inv`). -/
theorem bug_store_deinit_closes_while_sync_in_flight :
    ∃ s_bad : StoreWaitState,
      s_bad.fdsClosed = true ∧ (∃ ctx ∈ s_bad.abandoned, ctx.pending ≥ 1) ∧ ¬ s_bad.inv := by
  let s_bad : StoreWaitState := {
    storeLive := false
    owners := 1
    fdsClosed := true
    closeCount := 1
    abandoned := [⟨1⟩]
  }
  refine ⟨s_bad, rfl, ⟨⟨1⟩, by simp [s_bad], Nat.le_refl 1⟩, ?_⟩
  intro hInv
  have h0 := hInv.2.2.1.mp rfl
  simp [s_bad] at h0

/-- Bug Witness 2 (`storage-abandoned-sync-leaks-fds`):
    Forgetting `shared.release()` when the last abandoned sync finishes leaves
    `storeLive = false ∧ abandoned = []`, yet `owners = 1` and `fdsClosed = false` (FD leak!). -/
theorem bug_abandoned_sync_forgets_release_leaks_fds :
    ∃ s_bad : StoreWaitState,
      s_bad.storeLive = false ∧ s_bad.abandoned = [] ∧ s_bad.fdsClosed = false ∧ ¬ s_bad.inv := by
  let s_bad : StoreWaitState := {
    storeLive := false
    owners := 1
    fdsClosed := false
    closeCount := 0
    abandoned := []
  }
  refine ⟨s_bad, rfl, rfl, rfl, ?_⟩
  intro hInv
  have hOwn := hInv.1
  simp [s_bad] at hOwn

end Varuna.Instances.FileHandles
