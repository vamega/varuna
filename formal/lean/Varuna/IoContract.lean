-- @provenance: commit=c932d447 files=[src/io/io_interface.zig, src/io/real_io.zig, src/io/sim_io.zig, src/io/kernel_loans.zig] symbols=[Completion, CallbackAction, closeSocket, RealState, Loan]
/-!
# Varuna Abstract `io_uring` / `io_interface.zig` Kernel-Loan Model

Models the 16-item backend/caller contract in `src/io/io_interface.zig` and the
runtime loan tracker in `src/io/kernel_loans.zig`, including:
- Arbitrary scatter-gather `LoanedRegion` lists (`msghdr`/`iovec`)
- Pre-callback `in_flight` clearing, multishot `IORING_CQE_F_MORE`, and
  unordered 2-CQE linked-timeout barriers (`deadline_parts`)
- `closeSocket` (`IORING_OP_ASYNC_CANCEL` + `IORING_ASYNC_CANCEL_ALL`) vs.
  bare `close` (which does NOT cancel armed `recv` on Linux `io_uring`)
- Unordered `cancel` / target races and `pendingCancels` reuse guard
- Inline callbacks during `closeSocket`/`cancel`/`connect`
- Persistent `tick()` failure preserving all active kernel loans
-/

namespace Varuna.IoContract

abbrev Addr := Nat
abbrev CompId := Nat
abbrev FdId := Nat

inductive RegionKind where
  | outgoing
  | incoming
  | shared
  deriving DecidableEq, Repr

structure LoanedRegion where
  addr : Addr
  len  : Nat
  kind : RegionKind
  deriving DecidableEq, Repr

def LoanedRegion.covers (r : LoanedRegion) (a : Addr) : Prop :=
  r.addr ≤ a ∧ a < r.addr + r.len

inductive OpKind where
  | recv | send | sendmsg | read | write
  | connect | accept | timeout | poll
  | fsync | fallocate | close | cancel
  deriving DecidableEq, Repr

inductive CompPhase where
  | idle
  | inFlight
      (kind : OpKind)
      (fd : Option (FdId × Nat))
      (regions : List LoanedRegion)
      (multishot : Bool)
      (deadlineParts : Nat)
      (pendingCancels : Nat)
  | failedRearm (kind : OpKind) (regions : List LoanedRegion)
  deriving DecidableEq, Repr

def CompPhase.isActive : CompPhase → Bool
  | .idle => false
  | .inFlight .. => true
  | .failedRearm .. => true

def CompPhase.regions : CompPhase → List LoanedRegion
  | .idle => []
  | .inFlight _ _ rs _ _ _ => rs
  | .failedRearm _ rs => rs

def CompPhase.usesFd (p : CompPhase) (fd : FdId) (gen : Nat) : Prop :=
  match p with
  | .inFlight _ (some (f, g)) _ _ _ _ => f = fd ∧ g = gen
  | _ => False

inductive FdState where
  | free (nextGen : Nat)
  | openFd (gen : Nat) (isSocket : Bool)
  | canceling (gen : Nat)
  deriving DecidableEq, Repr

/-- Abstract state of an IO backend plus memory/descriptor liveness. -/
structure KernelState where
  comps        : CompId → CompPhase
  fds          : FdId → FdState
  memAlive     : Addr → Bool
  uafFault     : Bool := false
  mutFault     : Bool := false
  doubleClose  : Bool := false
  fdAliasFault : Bool := false

def KernelState.initial : KernelState where
  comps := fun _ => .idle
  fds := fun _ => .free 0
  memAlive := fun _ => false

/-- An address `a` is currently lent to the kernel by some active completion. -/
def KernelState.isLent (s : KernelState) (a : Addr) : Prop :=
  ∃ c r, r ∈ (s.comps c).regions ∧ r.covers a

/-- An address `a` is currently lent as `.outgoing` or `.incoming` (caller must not mutate). -/
def KernelState.isImmutableLoan (s : KernelState) (a : Addr) : Prop :=
  ∃ c r, r ∈ (s.comps c).regions ∧ r.covers a ∧ r.kind ≠ .shared

/-- Some active completion currently targets `(fd, gen)`. -/
def KernelState.fdInUse (s : KernelState) (fd : FdId) (gen : Nat) : Prop :=
  ∃ c, (s.comps c).usesFd fd gen

/-- Global safety predicate for the `io_uring` contract. -/
def KernelState.safe (s : KernelState) : Prop :=
  s.uafFault = false ∧
  s.mutFault = false ∧
  s.doubleClose = false ∧
  s.fdAliasFault = false ∧
  (∀ a, s.isLent a → s.memAlive a = true) ∧
  (∀ c fd gen, (s.comps c).usesFd fd gen →
    match s.fds fd with
    | .openFd g _ => g = gen
    | .canceling g => g = gen
    | .free _ => False)

def updateFn {α β : Type} [DecidableEq α] (f : α → β) (k : α) (v : β) : α → β :=
  fun x => if x = k then v else f x

/-- Well-behaved transition relation enforcing caller + backend contract items 7-15. -/
inductive Step : KernelState → KernelState → Prop where
  | allocAddr (s : KernelState) (a : Addr)
      (hDead : s.memAlive a = false) :
      Step s { s with memAlive := updateFn s.memAlive a true }

  | freeAddr (s : KernelState) (a : Addr)
      (hAlive : s.memAlive a = true)
      (hNotLent : ¬ s.isLent a) :
      Step s { s with memAlive := updateFn s.memAlive a false }

  | callerMutate (s : KernelState) (a : Addr)
      (hAlive : s.memAlive a = true)
      (hNotImm : ¬ s.isImmutableLoan a) :
      Step s s

  | openFd (s : KernelState) (fd : FdId) (g : Nat) (isSock : Bool)
      (hFree : s.fds fd = .free g) :
      Step s { s with fds := updateFn s.fds fd (.openFd g isSock) }

  /-- Item 7 & 11: successful submission borrows completion and all scatter-gather regions. -/
  | submitOk (s : KernelState) (c : CompId) (k : OpKind) (fd : Option (FdId × Nat))
      (rs : List LoanedRegion) (ms : Bool) (parts : Nat)
      (hIdle : s.comps c = .idle)
      (hParts : parts ≥ 1)
      (hMem : ∀ r ∈ rs, ∀ a, r.covers a → s.memAlive a = true)
      (hFd : ∀ f g, fd = some (f, g) → ∃ isSock, s.fds f = .openFd g isSock) :
      Step s { s with comps := updateFn s.comps c (.inFlight k fd rs ms parts 0) }

  /-- Item 7: a failed submission (`SubmissionQueueFull`, OOM) borrows NOTHING. -/
  | submitFail (s : KernelState) (c : CompId) :
      Step s s

  /-- Linked-timeout partial CQE: `deadline_parts` decrements from `p + 2` to `p + 1`,
      keeping the completion and all regions borrowed (`real_io.zig:370-395`). -/
  | deliverPartialDeadline (s : KernelState) (c : CompId) (k : OpKind)
      (fd : Option (FdId × Nat)) (rs : List LoanedRegion) (ms : Bool) (p pc : Nat)
      (hIn : s.comps c = .inFlight k fd rs ms (p + 2) pc) :
      Step s { s with comps := updateFn s.comps c (.inFlight k fd rs ms (p + 1) pc) }

  /-- Multishot intermediate CQE (`IORING_CQE_F_MORE`): completion stays borrowed. -/
  | deliverMultishotMore (s : KernelState) (c : CompId) (k : OpKind)
      (fd : Option (FdId × Nat)) (rs : List LoanedRegion) (pc : Nat)
      (hIn : s.comps c = .inFlight k fd rs true 1 pc) :
      Step s s

  /-- Final CQE delivery: clears completion to `.idle` BEFORE callback runs. -/
  | deliverFinal (s : KernelState) (c : CompId) (k : OpKind)
      (fd : Option (FdId × Nat)) (rs : List LoanedRegion) (ms : Bool) (pc : Nat)
      (hIn : s.comps c = .inFlight k fd rs ms 1 pc)
      (hNoCancels : pc = 0) :
      Step s { s with comps := updateFn s.comps c .idle }

  /-- Item 14: submit a cancel targeting `c`, incrementing `pendingCancels`. -/
  | submitCancel (s : KernelState) (c : CompId) (k : OpKind)
      (fd : Option (FdId × Nat)) (rs : List LoanedRegion) (ms : Bool) (parts pc : Nat)
      (hIn : s.comps c = .inFlight k fd rs ms parts pc) :
      Step s { s with comps := updateFn s.comps c (.inFlight k fd rs ms parts (pc + 1)) }

  /-- Item 14: cancel CQE finishes (target may finish before or after; target stays
      unreusable while `pendingCancels > 0`). -/
  | finishCancel (s : KernelState) (c : CompId) (k : OpKind)
      (fd : Option (FdId × Nat)) (rs : List LoanedRegion) (ms : Bool) (parts pc : Nat)
      (hIn : s.comps c = .inFlight k fd rs ms parts (pc + 1)) :
      Step s { s with comps := updateFn s.comps c (.inFlight k fd rs ms parts pc) }

  /-- Item 8: `closeSocket(fd)` issues `IORING_OP_ASYNC_CANCEL(ALL)` and transitions
      `.openFd g true -> .canceling g`. Existing ops remain tracked until final CQE! -/
  | closeSocketBegin (s : KernelState) (fd : FdId) (g : Nat)
      (hOpen : s.fds fd = .openFd g true) :
      Step s { s with fds := updateFn s.fds fd (.canceling g) }

  /-- Item 8 & 15: once all ops on `(fd, g)` have drained, `fd` returns to `.free (g + 1)`. -/
  | finishCloseFd (s : KernelState) (fd : FdId) (g : Nat)
      (hCanceling : s.fds fd = .canceling g)
      (hUnused : ¬ s.fdInUse fd g) :
      Step s { s with fds := updateFn s.fds fd (.free (g + 1)) }

  /-- Item 8 & 15: bare `close` is only valid when nothing uses `(fd, g)`. -/
  | bareClose (s : KernelState) (fd : FdId) (g : Nat) (isSock : Bool)
      (hOpen : s.fds fd = .openFd g isSock)
      (hUnused : ¬ s.fdInUse fd g) :
      Step s { s with fds := updateFn s.fds fd (.free (g + 1)) }

  /-- Persistent `io.tick()` failure leaves every in-flight loan untouched (`writer.zig:546-564`). -/
  | tickFail (s : KernelState) :
      Step s s

/-- Reflexive transitive closure of a transition relation. -/
inductive Star {α : Type} (R : α → α → Prop) : α → α → Prop where
  | refl (x : α) : Star R x x
  | step {x y z : α} : R x y → Star R y z → Star R x z

theorem initial_safe : KernelState.initial.safe := by
  refine ⟨rfl, rfl, rfl, rfl, ?_, ?_⟩
  · intro a ⟨c, r, hr, _⟩
    simp [KernelState.initial, CompPhase.regions] at hr
  · intro c fd gen h
    simp [KernelState.initial, CompPhase.usesFd] at h

theorem step_preserves_safe {s s' : KernelState} (hSafe : s.safe) (hStep : Step s s') :
    s'.safe := by
  rcases hSafe with ⟨hUaf, hMut, hDc, hAlias, hMemAlive, hFdLive⟩
  cases hStep with
  | allocAddr a _ =>
    refine ⟨hUaf, hMut, hDc, hAlias, ?_, hFdLive⟩
    intro x hLent
    by_cases hEq : x = a
    · simp [updateFn, hEq]
    · simp [updateFn, hEq]; exact hMemAlive x hLent
  | freeAddr a _ hNotLent =>
    refine ⟨hUaf, hMut, hDc, hAlias, ?_, hFdLive⟩
    intro x hLent
    by_cases hEq : x = a
    · subst hEq; exact absurd hLent hNotLent
    · simp [updateFn, hEq]; exact hMemAlive x hLent
  | callerMutate =>
    exact ⟨hUaf, hMut, hDc, hAlias, hMemAlive, hFdLive⟩
  | openFd fd g isSock hFree =>
    refine ⟨hUaf, hMut, hDc, hAlias, hMemAlive, ?_⟩
    intro c f gen hUse
    have hOld := hFdLive c f gen hUse
    by_cases hEq : f = fd
    · subst hEq; rw [hFree] at hOld; exact False.elim hOld
    · simp [updateFn, hEq]; exact hOld
  | submitOk c k fd rs ms parts _ _ hMem hFd =>
    refine ⟨hUaf, hMut, hDc, hAlias, ?_, ?_⟩
    · intro x ⟨c', r, hr, hCov⟩
      by_cases hEq : c' = c
      · subst hEq; simp [updateFn, CompPhase.regions] at hr; exact hMem r hr x hCov
      · simp [updateFn, hEq] at hr; exact hMemAlive x ⟨c', r, hr, hCov⟩
    · intro c' f gen hUse
      by_cases hEq : c' = c
      · subst hEq
        simp only [updateFn, CompPhase.usesFd] at hUse
        cases fd with
        | none => exact False.elim hUse
        | some fg =>
          rcases fg with ⟨f0, g0⟩
          rcases hUse with ⟨rfl, rfl⟩
          rcases hFd f0 g0 rfl with ⟨isSock, hOpen⟩
          rw [hOpen]
      · simp [updateFn, hEq] at hUse; exact hFdLive c' f gen hUse
  | submitFail =>
    exact ⟨hUaf, hMut, hDc, hAlias, hMemAlive, hFdLive⟩
  | deliverPartialDeadline c k fd rs ms p pc hIn =>
    refine ⟨hUaf, hMut, hDc, hAlias, ?_, ?_⟩
    · intro x ⟨c', r, hr, hCov⟩
      by_cases hEq : c' = c
      · subst hEq
        simp only [updateFn, CompPhase.regions] at hr
        exact hMemAlive x ⟨c', r, by rw [hIn]; exact hr, hCov⟩
      · simp [updateFn, hEq] at hr; exact hMemAlive x ⟨c', r, hr, hCov⟩
    · intro c' f gen hUse
      by_cases hEq : c' = c
      · subst hEq
        simp only [updateFn, ↓reduceIte, CompPhase.usesFd] at hUse
        exact hFdLive c' f gen (by rw [hIn]; cases fd with | none => exact hUse | some fg => exact hUse)
      · simp [updateFn, hEq] at hUse; exact hFdLive c' f gen hUse
  | deliverMultishotMore =>
    exact ⟨hUaf, hMut, hDc, hAlias, hMemAlive, hFdLive⟩
  | deliverFinal c k fd rs ms pc _ _ =>
    refine ⟨hUaf, hMut, hDc, hAlias, ?_, ?_⟩
    · intro x ⟨c', r, hr, hCov⟩
      by_cases hEq : c' = c
      · subst hEq; simp [updateFn, CompPhase.regions] at hr
      · simp [updateFn, hEq] at hr; exact hMemAlive x ⟨c', r, hr, hCov⟩
    · intro c' f gen hUse
      by_cases hEq : c' = c
      · subst hEq; simp [updateFn, CompPhase.usesFd] at hUse
      · simp [updateFn, hEq] at hUse; exact hFdLive c' f gen hUse
  | submitCancel c k fd rs ms parts pc hIn =>
    refine ⟨hUaf, hMut, hDc, hAlias, ?_, ?_⟩
    · intro x ⟨c', r, hr, hCov⟩
      by_cases hEq : c' = c
      · subst hEq
        simp only [updateFn, ↓reduceIte, CompPhase.regions] at hr
        exact hMemAlive x ⟨c', r, by rw [hIn]; exact hr, hCov⟩
      · simp [updateFn, hEq] at hr; exact hMemAlive x ⟨c', r, hr, hCov⟩
    · intro c' f gen hUse
      by_cases hEq : c' = c
      · subst hEq
        simp only [updateFn, ↓reduceIte, CompPhase.usesFd] at hUse
        exact hFdLive c' f gen (by rw [hIn]; cases fd with | none => exact hUse | some fg => exact hUse)
      · simp [updateFn, hEq] at hUse; exact hFdLive c' f gen hUse
  | finishCancel c k fd rs ms parts pc hIn =>
    refine ⟨hUaf, hMut, hDc, hAlias, ?_, ?_⟩
    · intro x ⟨c', r, hr, hCov⟩
      by_cases hEq : c' = c
      · subst hEq
        simp only [updateFn, ↓reduceIte, CompPhase.regions] at hr
        exact hMemAlive x ⟨c', r, by rw [hIn]; exact hr, hCov⟩
      · simp [updateFn, hEq] at hr; exact hMemAlive x ⟨c', r, hr, hCov⟩
    · intro c' f gen hUse
      by_cases hEq : c' = c
      · subst hEq
        simp only [updateFn, ↓reduceIte, CompPhase.usesFd] at hUse
        exact hFdLive c' f gen (by rw [hIn]; cases fd with | none => exact hUse | some fg => exact hUse)
      · simp [updateFn, hEq] at hUse; exact hFdLive c' f gen hUse
  | closeSocketBegin fd g hOpen =>
    refine ⟨hUaf, hMut, hDc, hAlias, hMemAlive, ?_⟩
    intro c f gen hUse
    have hOld := hFdLive c f gen hUse
    by_cases hEq : f = fd
    · subst hEq; simp only [updateFn, ↓reduceIte]; rw [hOpen] at hOld; exact hOld
    · simp only [updateFn, hEq, ↓reduceIte]; exact hOld
  | finishCloseFd fd g hCanceling hUnused =>
    refine ⟨hUaf, hMut, hDc, hAlias, hMemAlive, ?_⟩
    intro c f gen hUse
    have hOld := hFdLive c f gen hUse
    by_cases hEq : f = fd
    · subst hEq; rw [hCanceling] at hOld; subst hOld; exact absurd ⟨c, hUse⟩ hUnused
    · simp only [updateFn, hEq, ↓reduceIte]; exact hOld
  | bareClose fd g isSock hOpen hUnused =>
    refine ⟨hUaf, hMut, hDc, hAlias, hMemAlive, ?_⟩
    intro c f gen hUse
    have hOld := hFdLive c f gen hUse
    by_cases hEq : f = fd
    · subst hEq; rw [hOpen] at hOld; subst hOld; exact absurd ⟨c, hUse⟩ hUnused
    · simp only [updateFn, hEq, ↓reduceIte]; exact hOld
  | tickFail =>
    exact ⟨hUaf, hMut, hDc, hAlias, hMemAlive, hFdLive⟩

theorem star_preserves_safe {s s' : KernelState} (hSafe : s.safe) (hReach : Star Step s s') :
    s'.safe := by
  induction hReach with
  | refl => exact hSafe
  | step hStep _ ih => exact ih (step_preserves_safe hSafe hStep)

/-- Master kernel-loan invariant over arbitrarily long execution traces. -/
theorem io_contract_always_safe {s : KernelState} (hReach : Star Step KernelState.initial s) :
    s.safe :=
  star_preserves_safe initial_safe hReach

/-- Item 7: `deadline_parts = 2` keeps every loaned region active after the first CQE. -/
theorem deadline_parts_holds_loan_after_first_cqe
    (s : KernelState) (c : CompId) (k : OpKind) (fd : Option (FdId × Nat))
    (rs : List LoanedRegion) (ms : Bool) (pc : Nat) (r : LoanedRegion) (a : Addr)
    (hr : r ∈ rs) (hCov : r.covers a) :
    let s' := { s with comps := updateFn s.comps c (.inFlight k fd rs ms 1 pc) }
    s'.isLent a := by
  exact ⟨c, r, by simp [updateFn, CompPhase.regions, hr], hCov⟩

/-- Persistent `tick()` failure never releases any active kernel loan. -/
theorem tick_fail_preserves_loans (s : KernelState) (a : Addr) (hLent : s.isLent a) :
    ∃ s', Step s s' ∧ s'.isLent a :=
  ⟨s, Step.tickFail s, hLent⟩

/-! ### Non-Vacuity Bug Witness: Bare `close(fd)` Under Armed `io_uring` `recv`

Models the historical bug in `progress-reports/2026-12-23-executor-lifetimes.md:5-19`:
closing an fd without cancelling an armed `recv` and freeing the buffer causes the
surviving kernel `recv` to write into freed memory (`uafFault = true`).
-/

inductive BuggyBareCloseStep : KernelState → KernelState → Prop where
  | valid {s s'} : Step s s' → BuggyBareCloseStep s s'
  | buggyCloseAndFree (s : KernelState) (fd : FdId) (g : Nat) (a : Addr)
      (hOpen : s.fds fd = .openFd g true)
      (hAlive : s.memAlive a = true) :
      BuggyBareCloseStep s
        { s with
            fds := updateFn s.fds fd (.free (g + 1))
            memAlive := updateFn s.memAlive a false }
  | kernelWritesSurvivingRecv (s : KernelState) (c : CompId) (fd : FdId) (g : Nat)
      (r : LoanedRegion) (rs : List LoanedRegion) (a : Addr)
      (hIn : s.comps c = .inFlight .recv (some (fd, g)) rs false 1 0)
      (hr : r ∈ rs) (hCov : r.covers a) (hDead : s.memAlive a = false) :
      BuggyBareCloseStep s { s with uafFault := true }

/-- Non-vacuity witness: dropping the `¬ s.fdInUse fd g` / `¬ s.isLent a` guard
    yields a 5-step reachable trace that triggers `uafFault = true` (`¬ s.safe`). -/
theorem bug_bare_close_causes_uaf :
    ∃ s, Star BuggyBareCloseStep KernelState.initial s ∧ ¬ s.safe := by
  let r : LoanedRegion := ⟨100, 1, .incoming⟩
  let s1 := { KernelState.initial with memAlive := updateFn KernelState.initial.memAlive 100 true }
  let s2 := { s1 with fds := updateFn s1.fds 3 (.openFd 0 true) }
  let s3 := { s2 with comps := updateFn s2.comps 0 (.inFlight .recv (some (3, 0)) [r] false 1 0) }
  let s4 := { s3 with fds := updateFn s3.fds 3 (.free 1), memAlive := updateFn s3.memAlive 100 false }
  let s5 := { s4 with uafFault := true }
  refine ⟨s5, ?_, ?_⟩
  · apply Star.step (BuggyBareCloseStep.valid (Step.allocAddr KernelState.initial 100 rfl))
    apply Star.step (BuggyBareCloseStep.valid (Step.openFd s1 3 0 true rfl))
    have hSubmit : Step s2 s3 := by
      apply Step.submitOk s2 0 .recv (some (3, 0)) [r] false 1 rfl (by omega)
      · intro r' hr' a hCov
        simp only [List.mem_singleton] at hr'
        subst hr'
        have ha : a = 100 := Nat.le_antisymm (Nat.lt_succ_iff.mp hCov.2) hCov.1
        subst ha
        simp [s2, s1, updateFn]
      · intro f g hEq
        injection hEq with hPair
        injection hPair with hf hg
        subst hf; subst hg
        exact ⟨true, by simp [s2, updateFn]⟩
    have hCov100 : r.covers 100 := ⟨Nat.le_refl 100, by decide⟩
    exact Star.step (BuggyBareCloseStep.valid hSubmit)
      (Star.step (BuggyBareCloseStep.buggyCloseAndFree s3 3 0 100 (by simp [s3, s2, updateFn]) (by simp [s3, s2, s1, updateFn]))
        (Star.step (BuggyBareCloseStep.kernelWritesSurvivingRecv s4 0 3 0 r [r] 100 (by simp [s4, s3, updateFn]) (by simp) hCov100 (by simp [s4, updateFn]))
          (Star.refl s5)))
  · intro hSafe
    have : s5.uafFault = false := hSafe.1
    simp [s5] at this

end Varuna.IoContract
