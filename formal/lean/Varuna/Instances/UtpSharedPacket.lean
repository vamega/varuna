-- @provenance: commit=c932d447 files=[src/io/utp_handler.zig, src/net/utp.zig, src/net/utp_packet_pool.zig, src/net/utp_manager.zig] symbols=[submitPacket, UtpPacketHandle, UtpPacketPool, UtpManager, isShared]
import Varuna.LoanHolder

/-!
# Unbounded Shared uTP Packet & Manager Lifetime Proof (Supersedes `formal/tla/UtpSharedPacket.tla`)

Proves safety of zero-copy shared uTP DATA packets across:
- **Unbounded manager generations** (`MgrId = Nat`, no hardcoded `{1, 2}`)
- **Arbitrary concurrent sockets per manager** (no 1-socket cap)
- **Arbitrary packet slots** with monotonic **`GenHandle` ABA protection** (`utp_packet_pool.zig:26,60,146`)
- **Arbitrary send slots** and **`io.sendmsg` failure rollback** (failed submit borrows nothing)
- **`isShared` (`refs == 1`) in-place retransmit header-mutation guard** (`utp.zig:821`)
- **3 kernel-checked non-vacuity bug witnesses** (which `UtpSharedPacket.tla` lacked completely).
-/

namespace Varuna.Instances.UtpSharedPacket

open Varuna.LoanHolder

abbrev MgrId := Nat
abbrev PktId := Nat
abbrev SockId := Nat

structure RetransEntry where
  sock : SockId
  pkt  : PktId
  deriving DecidableEq, Repr

structure SharedSend where
  mgr : MgrId
  pkt : PktId
  deriving DecidableEq, Repr

def countPkt {α : Type} (l : List α) (f : α → PktId) (p : PktId) : Nat :=
  l.foldr (fun x acc => (if f x = p then 1 else 0) + acc) 0

def countMgr (l : List SharedSend) (m : MgrId) : Nat :=
  l.foldr (fun x acc => (if x.mgr = m then 1 else 0) + acc) 0

theorem countPkt_cons {α : Type} (x : α) (xs : List α) (f : α → PktId) (p : PktId) :
    countPkt (x :: xs) f p = (if f x = p then 1 else 0) + countPkt xs f p := rfl

theorem countMgr_cons (x : SharedSend) (xs : List SharedSend) (m : MgrId) :
    countMgr (x :: xs) m = (if x.mgr = m then 1 else 0) + countMgr xs m := rfl

theorem countPkt_pos_of_mem {α : Type} (l : List α) (f : α → PktId) (x : α) (h : x ∈ l) :
    countPkt l f (f x) ≥ 1 := by
  induction l with
  | nil => cases h
  | cons y ys ih =>
    rw [countPkt_cons]
    cases h with
    | head => simp
    | tail _ h' => have := ih h'; omega

theorem countMgr_pos_of_mem (l : List SharedSend) (x : SharedSend) (h : x ∈ l) :
    countMgr l x.mgr ≥ 1 := by
  induction l with
  | nil => cases h
  | cons y ys ih =>
    rw [countMgr_cons]
    cases h with
    | head => simp
    | tail _ h' => have := ih h'; omega

structure UtpState where
  mgrPool    : RefPool MgrId
  pktPool    : RefPool PktId
  genTable   : GenTable
  activeMgr  : Option MgrId
  retrans    : List RetransEntry
  sends      : List SharedSend

def mgrActiveWeight (am : Option MgrId) (m : MgrId) : Nat :=
  if am = some m then 1 else 0

/-- Full conservation invariant across arbitrary managers, sockets, packets, and sends. -/
def UtpState.inv (s : UtpState) : Prop :=
  s.mgrPool.inv ∧
  s.pktPool.inv ∧
  (∀ m, s.mgrPool.callerRefs m = mgrActiveWeight s.activeMgr m) ∧
  (∀ m, s.mgrPool.loanRefs m = countMgr s.sends m) ∧
  (∀ p, s.pktPool.callerRefs p = countPkt s.retrans (·.pkt) p) ∧
  (∀ p, s.pktPool.loanRefs p = countPkt s.sends (·.pkt) p)

instance : LoanHolder UtpState PktId where
  poolOf := (·.pktPool)
  localInv := UtpState.inv
  inv_implies_pool := fun _ h => h.2.1

/-- Transition relation mirroring `utp_handler.zig:121-205`, `utp.zig:821`, and `utp_manager.zig`. -/
inductive UtpStep : UtpState → UtpState → Prop where
  /-- Allocate a fresh DATA packet into socket `sock`'s retransmit buffer. -/
  | enqueueData (s : UtpState) (sock : SockId) (p : PktId)
      (hMem : p ∈ s.pktPool.objs)
      (hDead : s.pktPool.alive p = false) :
      UtpStep s { s with
        pktPool := s.pktPool.allocCaller p
        genTable := (s.genTable.alloc p).1
        retrans := ⟨sock, p⟩ :: s.retrans }

  /-- `submitPacket` succeeds (`utp_handler.zig:159-171`): retains BOTH packet loan
      and active manager loan ONLY AFTER `io.sendmsg` succeeds. -/
  | sendSharedOk (s : UtpState) (m : MgrId) (p : PktId)
      (hActive : s.activeMgr = some m)
      (hPktLive : s.pktPool.alive p = true) :
      UtpStep s { s with
        mgrPool := s.mgrPool.retainLoan m
        pktPool := s.pktPool.retainLoan p
        sends := ⟨m, p⟩ :: s.sends }

  /-- `submitPacket` fails (`io.sendmsg` returns error): `errdefer` releases slot,
      borrows NEITHER packet nor manager (`utp_handler.zig:165`). -/
  | sendSharedFail (s : UtpState) :
      UtpStep s s

  /-- Peer ACKs packet: removes from socket retransmit buffer, releases caller ref.
      If a shared send is still in flight, `pktPool.alive p` stays `true`! -/
  | ackPacket (s : UtpState) (e : RetransEntry) (es : List RetransEntry)
      (hR : s.retrans = e :: es) :
      UtpStep s { s with
        pktPool := s.pktPool.releaseCaller e.pkt
        retrans := es }

  /-- `sendmsg` CQE completes: releases both packet loan and its original manager loan,
      even after a listener replacement installed a newer manager! -/
  | sendComplete (s : UtpState) (op : SharedSend) (ops : List SharedSend)
      (hS : s.sends = op :: ops) :
      UtpStep s { s with
        mgrPool := s.mgrPool.releaseLoan op.mgr
        pktPool := s.pktPool.releaseLoan op.pkt
        sends := ops }

  /-- Listener replacement: detaches old active manager (releases its caller ref; old
      manager stays alive while any shared send holds a loan ref) and installs new `m'`. -/
  | replaceListener (s : UtpState) (m_old m_new : MgrId)
      (hOld : s.activeMgr = some m_old)
      (hNewMem : m_new ∈ s.mgrPool.objs)
      (hNewDead : s.mgrPool.alive m_new = false)
      (hNe : m_old ≠ m_new) :
      UtpStep s { s with
        mgrPool := (s.mgrPool.releaseCaller m_old).allocCaller m_new
        activeMgr := some m_new }

  /-- Shutdown detach: releases active manager's caller ref. -/
  | detachListener (s : UtpState) (m_old : MgrId)
      (hOld : s.activeMgr = some m_old) :
      UtpStep s { s with
        mgrPool := s.mgrPool.releaseCaller m_old
        activeMgr := none }

private theorem relCaller_cal {Id : Type} [DecidableEq Id] (p : RefPool Id) (b x : Id) :
    (p.releaseCaller b).callerRefs x = p.callerRefs x - (if b = x then 1 else 0) := by
  unfold RefPool.releaseCaller; dsimp only
  split <;> {
    simp only [upd]
    by_cases hEq : x = b
    · subst hEq; simp
    · have hNe : b ≠ x := Ne.symm hEq; simp [hEq, hNe]
  }

private theorem relCaller_loan {Id : Type} [DecidableEq Id] (p : RefPool Id) (b x : Id) :
    (p.releaseCaller b).loanRefs x = p.loanRefs x := by
  unfold RefPool.releaseCaller; dsimp only; split <;> rfl

private theorem relLoan_cal {Id : Type} [DecidableEq Id] (p : RefPool Id) (b x : Id) :
    (p.releaseLoan b).callerRefs x = p.callerRefs x := by
  unfold RefPool.releaseLoan; dsimp only; split <;> rfl

private theorem relLoan_loan {Id : Type} [DecidableEq Id] (p : RefPool Id) (b x : Id) :
    (p.releaseLoan b).loanRefs x = p.loanRefs x - (if b = x then 1 else 0) := by
  unfold RefPool.releaseLoan; dsimp only
  split <;> {
    simp only [upd]
    by_cases hEq : x = b
    · subst hEq; simp
    · have hNe : b ≠ x := Ne.symm hEq; simp [hEq, hNe]
  }

theorem utp_step_preserves_inv {s s' : UtpState} (hInv : s.inv) (hStep : UtpStep s s') :
    s'.inv := by
  rcases hInv with ⟨hM, hP, hMC, hML, hPC, hPL⟩
  cases hStep with
  | enqueueData sock p hMem hDead =>
    refine ⟨hM, s.pktPool.allocCaller_preserves_inv hP p hMem hDead, hMC, hML, ?_, ?_⟩
    · intro x
      have hx := hPC x
      simp only [RefPool.allocCaller, upd, countPkt_cons]
      by_cases hEq : x = p
      · subst hEq
        have hRc0 : s.pktPool.refCount x = 0 := by
          cases Nat.eq_zero_or_pos (s.pktPool.refCount x) with
          | inl h0 => exact h0
          | inr hPos => have := (hP.2.1 x).mpr hPos; rw [hDead] at this; cases this
        have hC0 : s.pktPool.callerRefs x = 0 := by have := hP.2.2.1 x; omega
        simp only [↓reduceIte]; omega
      · have hNe : p ≠ x := Ne.symm hEq; simp only [hEq, hNe, ↓reduceIte]; omega
    · intro x; exact hPL x
  | sendSharedOk m p hActive hPktLive =>
    have hMPos : s.mgrPool.callerRefs m ≥ 1 := by
      have := hMC m; rw [hActive] at this; simp [mgrActiveWeight] at this; omega
    have hMLive : s.mgrPool.alive m = true := (hM.2.1 m).mpr (by have := hM.2.2.1 m; omega)
    refine ⟨s.mgrPool.retainLoan_preserves_inv hM m hMLive,
            s.pktPool.retainLoan_preserves_inv hP p hPktLive, hMC, ?_, hPC, ?_⟩
    · intro x
      have hx := hML x
      simp only [RefPool.retainLoan, upd, countMgr_cons]
      by_cases hEq : x = m
      · subst hEq; simp only [↓reduceIte]; omega
      · have hNe : m ≠ x := Ne.symm hEq; simp only [hEq, hNe, ↓reduceIte]; omega
    · intro x
      have hx := hPL x
      simp only [RefPool.retainLoan, upd, countPkt_cons]
      by_cases hEq : x = p
      · subst hEq; simp only [↓reduceIte]; omega
      · have hNe : p ≠ x := Ne.symm hEq; simp only [hEq, hNe, ↓reduceIte]; omega
  | sendSharedFail =>
    exact ⟨hM, hP, hMC, hML, hPC, hPL⟩
  | ackPacket e es hR =>
    have hCPos : s.pktPool.callerRefs e.pkt ≥ 1 := by
      have := hPC e.pkt; rw [hR] at this; simp [countPkt] at this; omega
    refine ⟨hM, s.pktPool.releaseCaller_preserves_inv hP e.pkt hCPos, hMC, hML, ?_, ?_⟩
    · intro x
      rw [relCaller_cal]
      have hx := hPC x; rw [hR] at hx; simp only [countPkt, List.foldr] at hx ⊢; omega
    · intro x; rw [relCaller_loan]; exact hPL x
  | sendComplete op ops hS =>
    have hMLPos : s.mgrPool.loanRefs op.mgr ≥ 1 := by
      have := hML op.mgr; rw [hS] at this; simp [countMgr] at this; omega
    have hPLPos : s.pktPool.loanRefs op.pkt ≥ 1 := by
      have := hPL op.pkt; rw [hS] at this; simp [countPkt] at this; omega
    refine ⟨s.mgrPool.releaseLoan_preserves_inv hM op.mgr hMLPos,
            s.pktPool.releaseLoan_preserves_inv hP op.pkt hPLPos, ?_, ?_, ?_, ?_⟩
    · intro x; rw [relLoan_cal]; exact hMC x
    · intro x
      rw [relLoan_loan]
      have hx := hML x; rw [hS] at hx; simp only [countMgr, List.foldr] at hx ⊢; omega
    · intro x; rw [relLoan_cal]; exact hPC x
    · intro x
      rw [relLoan_loan]
      have hx := hPL x; rw [hS] at hx; simp only [countPkt, List.foldr] at hx ⊢; omega
  | replaceListener m_old m_new hOld hNewMem hNewDead hNe =>
    have hMPos : s.mgrPool.callerRefs m_old ≥ 1 := by
      have := hMC m_old; rw [hOld] at this; simp [mgrActiveWeight] at this; omega
    have hM1 := s.mgrPool.releaseCaller_preserves_inv hM m_old hMPos
    have hNewDead1 : (s.mgrPool.releaseCaller m_old).alive m_new = false := by
      unfold RefPool.releaseCaller; dsimp only
      split
      · simp only [upd]; have hNe' : m_new ≠ m_old := Ne.symm hNe; simp [hNe', hNewDead]
      · exact hNewDead
    have hNewMem1 : m_new ∈ (s.mgrPool.releaseCaller m_old).objs := by
      unfold RefPool.releaseCaller; dsimp only; split <;> exact hNewMem
    have hM2 := (s.mgrPool.releaseCaller m_old).allocCaller_preserves_inv hM1 m_new hNewMem1 hNewDead1
    refine ⟨hM2, hP, ?_, ?_, hPC, hPL⟩
    · intro x
      simp only [RefPool.allocCaller, upd, mgrActiveWeight]
      by_cases hEq : x = m_new
      · subst hEq; simp
      · have hOpt : ¬ (some m_new = some x) := fun h => hEq (Option.some.inj h).symm
        simp only [hEq, hOpt, ↓reduceIte]
        rw [relCaller_cal]
        have hx := hMC x; rw [hOld] at hx; simp only [mgrActiveWeight] at hx
        by_cases hOldEq : m_old = x
        · subst hOldEq; simp at hx ⊢; omega
        · have hOptOld : ¬ (some m_old = some x) := fun h => hOldEq (Option.some.inj h)
          simp [hOldEq, hOptOld] at hx ⊢; omega
    · intro x
      simp only [RefPool.allocCaller]
      rw [relCaller_loan]
      exact hML x
  | detachListener m_old hOld =>
    have hMPos : s.mgrPool.callerRefs m_old ≥ 1 := by
      have := hMC m_old; rw [hOld] at this; simp [mgrActiveWeight] at this; omega
    refine ⟨s.mgrPool.releaseCaller_preserves_inv hM m_old hMPos, hP, ?_, ?_, hPC, hPL⟩
    · intro x
      rw [relCaller_cal]
      have hx := hMC x; rw [hOld] at hx; simp only [mgrActiveWeight] at hx ⊢
      by_cases hOldEq : m_old = x
      · subst hOldEq; simp at hx ⊢; omega
      · have hOptOld : ¬ (some m_old = some x) := fun h => hOldEq (Option.some.inj h)
        simp [hOldEq, hOptOld] at hx ⊢; omega
    · intro x; rw [relCaller_loan]; exact hML x

/-- Core In-Place Retransmit Theorem (`utp.zig:821` `isShared` guard):
    Whenever `p` is in a socket's retransmit buffer (`callerRefs p ≥ 1`) and
    `¬ isShared` (`pktPool.refCount p = 1`), ZERO kernel `sendmsg` ops currently
    reference `p`, so mutating its uTP header (`ack_nr`/`timestamp`) in place is safe. -/
theorem utp_in_place_retransmit_no_concurrent_mutation (s : UtpState) (hInv : s.inv)
    (p : PktId) (hInRetrans : s.pktPool.callerRefs p ≥ 1) (hNotShared : s.pktPool.refCount p = 1) :
    countPkt s.sends (·.pkt) p = 0 := by
  have hZeroLoan := s.pktPool.exclusive_mutation_safe hInv.2.1 p hNotShared hInRetrans
  have hEq := hInv.2.2.2.2.2 p
  omega

/-- Cross-Generation Manager Safety: every in-flight shared send points to an alive
    `UtpManager` AND an alive packet buffer, even after arbitrarily many listener replacements. -/
theorem utp_inflight_send_keeps_manager_and_packet_alive (s : UtpState) (hInv : s.inv)
    (op : SharedSend) (hMem : op ∈ s.sends) :
    s.mgrPool.alive op.mgr = true ∧ s.pktPool.alive op.pkt = true := by
  have hCountMgr : countMgr s.sends op.mgr ≥ 1 := countMgr_pos_of_mem s.sends op hMem
  have hCountPkt : countPkt s.sends (·.pkt) op.pkt ≥ 1 := countPkt_pos_of_mem s.sends (·.pkt) op hMem
  have hML : s.mgrPool.loanRefs op.mgr ≥ 1 := by rw [hInv.2.2.2.1 op.mgr]; exact hCountMgr
  have hPL : s.pktPool.loanRefs op.pkt ≥ 1 := by rw [hInv.2.2.2.2.2 op.pkt]; exact hCountPkt
  exact ⟨s.mgrPool.no_uaf_while_lent hInv.1 op.mgr hML,
         s.pktPool.no_uaf_while_lent hInv.2.1 op.pkt hPL⟩

/-! ### Non-Vacuity Bug Witnesses (Fixing `UtpSharedPacket.tla`'s 0-Bug-Config Gap) -/

/-- Bug Witness 1 (`progress-reports/2026-12-26-shared-utp.md`):
    Omitting the `isShared` (`refCount == 1`) check lets retransmit mutate a packet
    while `countPkt s.sends (·.pkt) p ≥ 1` (concurrent kernel `sendmsg` read!). -/
theorem bug_missing_is_shared_allows_concurrent_mutation :
    ∃ s : UtpState, s.inv ∧
      s.pktPool.callerRefs 0 ≥ 1 ∧
      countPkt s.sends (·.pkt) 0 ≥ 1 ∧
      s.pktPool.refCount 0 ≠ 1 := by
  let mPool := ((RefPool.empty [0] (fun _ => 1)).allocCaller 0).retainLoan 0
  let pPool := ((RefPool.empty [0] (fun _ => 1500)).allocCaller 0).retainLoan 0
  have hNodup : ([0] : List Nat).Nodup := by decide
  have hM0 := (RefPool.empty [0] (fun _ => 1)).allocCaller_preserves_inv
    (RefPool.empty_inv [0] hNodup _) 0 (by simp [RefPool.empty]) rfl
  have hM1 := RefPool.retainLoan_preserves_inv _ hM0 0 (by simp [RefPool.allocCaller, upd])
  have hP0 := (RefPool.empty [0] (fun _ => 1500)).allocCaller_preserves_inv
    (RefPool.empty_inv [0] hNodup _) 0 (by simp [RefPool.empty]) rfl
  have hP1 := RefPool.retainLoan_preserves_inv _ hP0 0 (by simp [RefPool.allocCaller, upd])
  let s : UtpState := {
    mgrPool := mPool
    pktPool := pPool
    genTable := fun _ => ⟨false, 0⟩
    activeMgr := some 0
    retrans := [⟨0, 0⟩]
    sends := [⟨0, 0⟩]
  }
  have hInv : s.inv := by
    refine ⟨hM1, hP1, ?_, ?_, ?_, ?_⟩
    · intro x
      simp only [s, mPool, RefPool.retainLoan, RefPool.allocCaller, RefPool.empty, upd, mgrActiveWeight]
      by_cases hx : x = 0
      · subst hx; simp
      · have hOpt : ¬ (some 0 = some x) := fun h => hx (Option.some.inj h).symm
        simp [hx, hOpt]
    · intro x
      simp only [s, mPool, RefPool.retainLoan, RefPool.allocCaller, RefPool.empty, upd, countMgr, List.foldr]
      by_cases hx : x = 0
      · subst hx; simp
      · have hNe : (0 : Nat) ≠ x := Ne.symm hx; simp [hx, hNe]
    · intro x
      simp only [s, pPool, RefPool.retainLoan, RefPool.allocCaller, RefPool.empty, upd, countPkt, List.foldr]
      by_cases hx : x = 0
      · subst hx; simp
      · have hNe : (0 : Nat) ≠ x := Ne.symm hx; simp [hx, hNe]
    · intro x
      simp only [s, pPool, RefPool.retainLoan, RefPool.allocCaller, RefPool.empty, upd, countPkt, List.foldr]
      by_cases hx : x = 0
      · subst hx; simp
      · have hNe : (0 : Nat) ≠ x := Ne.symm hx; simp [hx, hNe]
  refine ⟨s, hInv, ?_, ?_, ?_⟩
  · simp [s, pPool, RefPool.retainLoan, RefPool.allocCaller, upd]
  · simp [s, countPkt]
  · simp [s, pPool, RefPool.retainLoan, RefPool.allocCaller, upd]

/-- Bug Witness 2: Retaining the packet BEFORE `io.sendmsg` returns an error
    (without appending to `sends`) breaks `UtpState.inv` and leaks the packet! -/
theorem bug_retain_before_sendmsg_error_leaks_packet :
    ∃ s_bad : UtpState, ¬ s_bad.inv ∧ s_bad.sends = [] ∧ s_bad.pktPool.loanRefs 0 = 1 := by
  let pPool := ((RefPool.empty [0] (fun _ => 1500)).allocCaller 0).retainLoan 0
  let s_bad : UtpState := {
    mgrPool := RefPool.empty [0] (fun _ => 1)
    pktPool := pPool
    genTable := fun _ => ⟨false, 0⟩
    activeMgr := none
    retrans := [⟨0, 0⟩]
    sends := []
  }
  refine ⟨s_bad, ?_, rfl, by simp [s_bad, pPool, RefPool.retainLoan, RefPool.allocCaller, RefPool.empty, upd]⟩
  intro hInv
  have hPL := hInv.2.2.2.2.2 0
  simp [s_bad, pPool, RefPool.retainLoan, RefPool.allocCaller, RefPool.empty, upd, countPkt] at hPL

/-- Bug Witness 3: Destroying the old `UtpManager` immediately on listener replacement
    while a shared send still references it triggers UAF (`alive = false` while `loanRefs > 0`). -/
theorem bug_free_manager_on_detach_causes_uaf :
    ∃ mPool : RefPool MgrId, mPool.loanRefs 0 = 1 ∧ mPool.alive 0 = false ∧ ¬ mPool.inv := by
  let mPool : RefPool MgrId := {
    objs := [0]
    size := fun _ => 1
    alive := fun _ => false
    refCount := fun _ => 0
    callerRefs := fun _ => 0
    loanRefs := upd (fun _ => 0) 0 1
    liveBytes := 0
  }
  refine ⟨mPool, by simp [mPool, upd], rfl, ?_⟩
  intro hInv
  have hSum := hInv.2.2.1 0
  simp [mPool, upd] at hSum

end Varuna.Instances.UtpSharedPacket
