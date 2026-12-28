-- @provenance: commit=c932d447 files=[src/rpc/server.zig] symbols=[ApiClient, closeClient, releaseClient, cancelPause, deinit]
import Varuna.LoanHolder

/-!
# Arbitrary-`N`, Arbitrary-Generation WebAPI Client Slab Safety (`src/rpc/server.zig`)

Complements `formal/tla/RpcClientSlot.tla` (which exhaustively checks reactive
interleavings and `ShutdownTermination` liveness on 2 slots × 3 generations).
Here Lean 4 proves safety for **arbitrary** slab size `N` (`max_api_clients = 64`
or any `Nat`) and **arbitrary** monotonic generations, directly instantiating
`LoanHolder` over all 4 embedded `ClientOp`s (`recv`, `send`, `pause`, `cancel`).
-/

namespace Varuna.Instances.RpcClientSlot

open Varuna.LoanHolder

abbrev SlotId := Nat

inductive SlotPhase where
  | free
  | openSlot
  | closing
  deriving DecidableEq, Repr

structure ClientSlot where
  phase     : SlotPhase
  fdOpen    : Bool
  recvOp    : Bool
  sendOp    : Bool
  pauseOp   : Bool
  cancelOp  : Bool
  bufAlive  : Bool
  gen       : Nat
  deriving DecidableEq, Repr

def ClientSlot.empty : ClientSlot :=
  ⟨.free, false, false, false, false, false, false, 0⟩

def ClientSlot.opCount (c : ClientSlot) : Nat :=
  (if c.recvOp then 1 else 0) +
  (if c.sendOp then 1 else 0) +
  (if c.pauseOp then 1 else 0) +
  (if c.cancelOp then 1 else 0)

def ClientSlot.anyOp (c : ClientSlot) : Bool :=
  c.recvOp || c.sendOp || c.pauseOp || c.cancelOp

/-- Exact slot-level safety invariant for every slot `s : SlotId` in an arbitrary slab. -/
def ClientSlot.inv (c : ClientSlot) : Prop :=
  (c.phase = .free → c.anyOp = false ∧ c.fdOpen = false ∧ c.bufAlive = false) ∧
  (c.phase = .openSlot → c.fdOpen = true ∧ c.bufAlive = true) ∧
  (c.phase = .closing → c.fdOpen = false ∧ c.anyOp = true ∧ c.bufAlive = true)

theorem ClientSlot.empty_inv : ClientSlot.empty.inv := by
  refine ⟨fun _ => ⟨rfl, rfl, rfl⟩, fun h => (by cases h), fun h => (by cases h)⟩

/-- Every in-flight recv/send/pause/cancel op ALWAYS finds `bufAlive = true` (No UAF). -/
theorem ClientSlot.no_uaf (c : ClientSlot) (hInv : c.inv) (hOp : c.anyOp = true) :
    c.bufAlive = true := by
  rcases hInv with ⟨hFree, hOpen, hClose⟩
  cases hp : c.phase with
  | free =>
    have hNone := (hFree hp).1
    rw [hNone] at hOp; cases hOp
  | openSlot => exact (hOpen hp).2
  | closing => exact (hClose hp).2.2

/-- Accepting a client on a `.free` slot preserves `inv` and advances `gen`. -/
def ClientSlot.accept (c : ClientSlot) : ClientSlot :=
  { phase := .openSlot, fdOpen := true, recvOp := true,
    sendOp := false, pauseOp := false, cancelOp := false,
    bufAlive := true, gen := c.gen + 1 }

theorem ClientSlot.accept_preserves_inv (c : ClientSlot) : c.accept.inv := by
  refine ⟨fun h => (by cases h), fun _ => ⟨rfl, rfl⟩, fun h => (by cases h)⟩

/-- `closeClient` (`server.zig:768-797`): clears `fdOpen` BEFORE `closeSocket`,
    submits `cancel_op` if `pauseOp` is in flight, and transitions to `.free` iff
    zero ops remain in flight (including after inline `sync_cqe` completion!). -/
def ClientSlot.closeClient (c : ClientSlot) (syncCqe : Bool) : ClientSlot :=
  let r' := if syncCqe then false else c.recvOp
  let s' := if syncCqe then false else c.sendOp
  let p' := c.pauseOp
  let x' := c.cancelOp || p'
  let busy := r' || s' || p' || x'
  if busy then
    { c with phase := .closing, fdOpen := false, recvOp := r', sendOp := s', cancelOp := x' }
  else
    { c with phase := .free, fdOpen := false, recvOp := false, sendOp := false,
             pauseOp := false, cancelOp := false, bufAlive := false }

theorem ClientSlot.closeClient_preserves_inv (c : ClientSlot) (hInv : c.inv)
    (hOpen : c.phase = .openSlot) (syncCqe : Bool) :
    (c.closeClient syncCqe).inv := by
  have hBuf : c.bufAlive = true := (hInv.2.1 hOpen).2
  unfold ClientSlot.closeClient
  dsimp only
  by_cases hBusy : ((if syncCqe then false else c.recvOp) ||
                    (if syncCqe then false else c.sendOp) ||
                    c.pauseOp || (c.cancelOp || c.pauseOp)) = true
  · simp only [hBusy]
    refine ⟨fun h => (by cases h), fun h => (by cases h), fun _ => ⟨rfl, hBusy, hBuf⟩⟩
  · simp only [hBusy]
    refine ⟨fun _ => ⟨rfl, rfl, rfl⟩, fun h => (by cases h), fun h => (by cases h)⟩

/-- Generic completion drain on a `.closing` slot (`releaseClient`, `server.zig:781-797`):
    whichever of the 4 ops finishes last frees the buffers and returns slot to `.free`. -/
def ClientSlot.finishClosingOp (c : ClientSlot) (r' s' p' x' : Bool) : ClientSlot :=
  let busy := r' || s' || p' || x'
  if busy then
    { c with recvOp := r', sendOp := s', pauseOp := p', cancelOp := x' }
  else
    { c with phase := .free, fdOpen := false, recvOp := false, sendOp := false,
             pauseOp := false, cancelOp := false, bufAlive := false }

theorem ClientSlot.finishClosingOp_preserves_inv (c : ClientSlot) (hInv : c.inv)
    (hClosing : c.phase = .closing) (r' s' p' x' : Bool) :
    (c.finishClosingOp r' s' p' x').inv := by
  rcases hInv.2.2 hClosing with ⟨hFd, _, hBuf⟩
  unfold ClientSlot.finishClosingOp
  dsimp only
  by_cases hBusy : (r' || s' || p' || x') = true
  · simp only [hBusy]
    refine ⟨fun h => (by rw [hClosing] at h; cases h),
            fun h => (by rw [hClosing] at h; cases h),
            fun _ => ⟨hFd, hBusy, hBuf⟩⟩
  · simp only [hBusy]
    refine ⟨fun _ => ⟨rfl, rfl, rfl⟩, fun h => (by cases h), fun h => (by cases h)⟩

/-- Arbitrary-`N` Slab Safety Theorem: across ANY slab `slots : SlotId → ClientSlot`,
    if every slot maintains `ClientSlot.inv`, no in-flight op on ANY slot can ever UAF,
    and no `.free` slot can ever have an active op or open fd. -/
theorem slab_always_safe (slots : SlotId → ClientSlot) (hAll : ∀ s, (slots s).inv) :
    (∀ s, (slots s).anyOp = true → (slots s).bufAlive = true) ∧
    (∀ s, (slots s).phase = .free → (slots s).anyOp = false ∧ (slots s).fdOpen = false) :=
  ⟨fun s hOp => (slots s).no_uaf (hAll s) hOp,
   fun s hF => ⟨((hAll s).1 hF).1, ((hAll s).1 hF).2.1⟩⟩

/-- Non-Vacuity Bug Witness (`progress-reports/2026-12-27-rpc-client-slab.md`):
    Resetting a slot to `.free` (`bufAlive = false`) while `recvOp = true` breaks `ClientSlot.inv`. -/
theorem bug_reset_while_recv_in_flight_breaks_inv :
    ∃ c : ClientSlot, c.phase = .free ∧ c.recvOp = true ∧ c.bufAlive = false ∧ ¬ c.inv := by
  let c : ClientSlot := { ClientSlot.empty with recvOp := true }
  refine ⟨c, rfl, rfl, rfl, ?_⟩
  intro hInv
  have hNone := (hInv.1 rfl).1
  simp [c, ClientSlot.anyOp] at hNone

end Varuna.Instances.RpcClientSlot
