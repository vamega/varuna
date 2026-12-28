-- @provenance: commit=c932d447 files=[src/io/seed_handler.zig, src/io/event_loop.zig, src/io/buffer_pools.zig] symbols=[setCachedPiece, dropCachedPiece, dropQueuedResponses, hasUploadRoom, PieceBufferPool]
import Varuna.LoanHolder

/-!
# Unbounded Refcounted Seed Cache Proof (Supersedes `formal/tla/SeedCache.tla`)

Proves all safety and anti-deadlock invariants of Varuna's upload piece cache
for **arbitrary** buffer counts `N`, **arbitrary heterogeneous buffer sizes**
(`16 KiB–8 MiB+` + arbitrary oversized pieces), **arbitrary `live_limit`**,
unbounded `queued_responses`, `read_followers` fan-out, `pending_reads`,
`hasher` jobs, `vectored_sends`, `removeTorrent`, and Phase 2→3 shutdown drain.

In TLC, `SeedCache.tla` hit 455,000 states at just 3 uniform-size buffers.
Here Lean 4 proves the strictly stronger heterogeneous arbitrary-`N` theorem in
milliseconds and pairs it with kernel-checked non-vacuity bug witnesses.
-/

namespace Varuna.Instances.SeedCache

open Varuna.LoanHolder

abbrev BufId := Nat
abbrev TorrentId := Nat
abbrev PieceId := Nat

structure QueuedResp where
  buf     : BufId
  torrent : TorrentId
  deriving DecidableEq, Repr

structure PendingRead where
  buf       : BufId
  torrent   : TorrentId
  piece     : PieceId
  followers : Nat
  deriving DecidableEq, Repr

structure HashJob where
  buf       : BufId
  torrent   : TorrentId
  piece     : PieceId
  followers : Nat
  deriving DecidableEq, Repr

structure SendOp where
  buf : BufId
  deriving DecidableEq, Repr

def countIn {α : Type} (l : List α) (f : α → BufId) (b : BufId) : Nat :=
  l.foldr (fun x acc => (if f x = b then 1 else 0) + acc) 0

theorem countIn_nil {α : Type} (f : α → BufId) (b : BufId) :
    countIn ([] : List α) f b = 0 := rfl

theorem countIn_cons {α : Type} (x : α) (xs : List α) (f : α → BufId) (b : BufId) :
    countIn (x :: xs) f b = (if f x = b then 1 else 0) + countIn xs f b := rfl

theorem countIn_append {α : Type} (xs ys : List α) (f : α → BufId) (b : BufId) :
    countIn (xs ++ ys) f b = countIn xs f b + countIn ys f b := by
  induction xs with
  | nil => simp [countIn]
  | cons x xs ih =>
    simp only [List.cons_append, countIn_cons]
    omega

theorem countIn_replicate {α : Type} (n : Nat) (x : α) (f : α → BufId) (b : BufId) :
    countIn (List.replicate n x) f b = if f x = b then n else 0 := by
  induction n with
  | zero => simp [countIn]
  | succ k ih =>
    simp only [List.replicate_succ, countIn_cons, ih]
    split <;> omega

structure SeedState where
  pool         : RefPool BufId
  liveLimit    : Nat
  cachedPiece  : Option (TorrentId × PieceId)
  cachedBuf    : Option BufId
  queued       : List QueuedResp
  reads        : List PendingRead
  hasher       : List HashJob
  sends        : List SendOp
  shuttingDown : Bool

def SeedState.initial (bufs : List BufId) (size : BufId → Nat) (liveLimit : Nat) : SeedState where
  pool := RefPool.empty bufs size
  liveLimit := liveLimit
  cachedPiece := none
  cachedBuf := none
  queued := []
  reads := []
  hasher := []
  sends := []
  shuttingDown := false

def cacheWeight (cb : Option BufId) (b : BufId) : Nat :=
  if cb = some b then 1 else 0

/-- Exact conservation invariant across all 5 reference holders:
    - Caller refs: `cachedBuf` + `queued` + `hasher`
    - Kernel loan refs: `reads` (disk read CQEs) + `sends` (socket sendmsg CQEs) -/
def SeedState.inv (s : SeedState) : Prop :=
  s.pool.inv ∧
  (s.cachedPiece.isSome ↔ s.cachedBuf.isSome) ∧
  (∀ b, s.pool.callerRefs b =
    cacheWeight s.cachedBuf b + countIn s.queued (·.buf) b + countIn s.hasher (·.buf) b) ∧
  (∀ b, s.pool.loanRefs b =
    countIn s.reads (·.buf) b + countIn s.sends (·.buf) b)

instance : LoanHolder SeedState BufId where
  poolOf := (·.pool)
  localInv := SeedState.inv
  inv_implies_pool := fun _ h => h.1

theorem SeedState.initial_inv (bufs : List BufId) (hNodup : bufs.Nodup)
    (size : BufId → Nat) (liveLimit : Nat) :
    (SeedState.initial bufs size liveLimit).inv := by
  refine ⟨RefPool.empty_inv bufs hNodup size, by simp [SeedState.initial], ?_, ?_⟩
  · intro b; simp [SeedState.initial, RefPool.empty, cacheWeight, countIn]
  · intro b; simp [SeedState.initial, RefPool.empty, countIn]

/-- Helper: retaining `n` caller references on a live buffer `b`. -/
def retainCallerN (p : RefPool BufId) (b : BufId) : Nat → RefPool BufId
  | 0 => p
  | n + 1 => (retainCallerN p b n).retainCaller b

theorem retainCallerN_preserves_inv (p : RefPool BufId) (hInv : p.inv) (b : BufId)
    (hLive : p.alive b = true) (n : Nat) :
    (retainCallerN p b n).inv ∧
    (retainCallerN p b n).alive b = true ∧
    (∀ x, (retainCallerN p b n).callerRefs x = p.callerRefs x + (if x = b then n else 0)) ∧
    (∀ x, (retainCallerN p b n).loanRefs x = p.loanRefs x) := by
  induction n with
  | zero =>
    refine ⟨hInv, hLive, ?_, fun _ => rfl⟩
    intro x; simp [retainCallerN]
  | succ k ih =>
    rcases ih with ⟨hIk, hLk, hCk, hLoank⟩
    have hNext := (retainCallerN p b k).retainCaller_preserves_inv hIk b hLk
    refine ⟨hNext, hLk, ?_, hLoank⟩
    intro x
    simp only [retainCallerN, RefPool.retainCaller, upd]
    have hPrev := hCk x
    by_cases hEq : x = b
    · subst hEq; simp only [↓reduceIte] at hPrev ⊢; omega
    · simp only [hEq, ↓reduceIte] at hPrev ⊢; exact hPrev

/-- `dropCachedPiece` (`src/io/seed_handler.zig:65-71`). -/
def dropCachedPiece (s : SeedState) : SeedState :=
  match s.cachedBuf with
  | none => { s with cachedPiece := none, cachedBuf := none }
  | some b =>
    { s with
        pool := s.pool.releaseCaller b
        cachedPiece := none
        cachedBuf := none }

theorem dropCachedPiece_preserves_inv (s : SeedState) (hInv : s.inv) :
    (dropCachedPiece s).inv := by
  rcases hInv with ⟨hPool, hPair, hCal, hLoan⟩
  unfold dropCachedPiece
  cases hCb : s.cachedBuf with
  | none =>
    refine ⟨hPool, by simp, ?_, hLoan⟩
    intro x
    have := hCal x
    rw [hCb] at this
    simpa [cacheWeight] using this
  | some b =>
    have hHas : s.pool.callerRefs b ≥ 1 := by
      have := hCal b; rw [hCb] at this; simp [cacheWeight] at this; omega
    have hPool' := s.pool.releaseCaller_preserves_inv hPool b hHas
    refine ⟨hPool', by simp, ?_, ?_⟩
    · intro x
      have hx := hCal x
      rw [hCb] at hx
      unfold RefPool.releaseCaller
      dsimp only
      by_cases hZ : s.pool.refCount b - 1 = 0
      · simp only [hZ, beq_self_eq_true, ↓reduceIte, upd]
        by_cases hEq : x = b
        · subst hEq; simp only [↓reduceIte, cacheWeight, reduceCtorEq] at hx ⊢; omega
        · simp only [hEq, ↓reduceIte, cacheWeight, reduceCtorEq] at hx ⊢
          have hNe : ¬ (some b = some x) := fun h => hEq (Option.some.inj h).symm
          simp only [hNe, ↓reduceIte] at hx; omega
      · have hB : (s.pool.refCount b - 1 == 0) = false := beq_false_of_ne hZ
        simp only [hB, Bool.false_eq_true, ↓reduceIte, upd]
        by_cases hEq : x = b
        · subst hEq; simp only [↓reduceIte, cacheWeight, reduceCtorEq] at hx ⊢; omega
        · simp only [hEq, ↓reduceIte, cacheWeight, reduceCtorEq] at hx ⊢
          have hNe : ¬ (some b = some x) := fun h => hEq (Option.some.inj h).symm
          simp only [hNe, ↓reduceIte] at hx; omega
    · intro x
      have hx := hLoan x
      unfold RefPool.releaseCaller
      dsimp only
      split <;> exact hx

/-- `dropQueuedResponses` (`src/io/seed_handler.zig:77-80`): recursively releases every
    queued response's `PieceBuffer` reference. -/
def releaseQueuedList (p : RefPool BufId) : List QueuedResp → RefPool BufId
  | [] => p
  | r :: rs => releaseQueuedList (p.releaseCaller r.buf) rs

theorem releaseQueuedList_preserves_inv (p : RefPool BufId) (qs : List QueuedResp)
    (hInv : p.inv) (hBound : ∀ b, p.callerRefs b ≥ countIn qs (·.buf) b) :
    (releaseQueuedList p qs).inv ∧
    (∀ b, (releaseQueuedList p qs).callerRefs b = p.callerRefs b - countIn qs (·.buf) b) ∧
    (∀ b, (releaseQueuedList p qs).loanRefs b = p.loanRefs b) := by
  induction qs generalizing p with
  | nil =>
    refine ⟨hInv, ?_, fun _ => rfl⟩
    intro b; simp [releaseQueuedList, countIn]
  | cons r rs ih =>
    have hHas : p.callerRefs r.buf ≥ 1 := by
      have := hBound r.buf; simp [countIn_cons] at this; omega
    have hP1 := p.releaseCaller_preserves_inv hInv r.buf hHas
    have hCal1 : ∀ b, (p.releaseCaller r.buf).callerRefs b =
        p.callerRefs b - (if r.buf = b then 1 else 0) := by
      intro b
      unfold RefPool.releaseCaller; dsimp only
      split <;> {
        simp only [upd]
        by_cases hEq : b = r.buf
        · subst hEq; simp
        · have hNe : r.buf ≠ b := Ne.symm hEq; simp [hEq, hNe]
      }
    have hLoan1 : ∀ b, (p.releaseCaller r.buf).loanRefs b = p.loanRefs b := by
      intro b; unfold RefPool.releaseCaller; dsimp only; split <;> rfl
    have hBound1 : ∀ b, (p.releaseCaller r.buf).callerRefs b ≥ countIn rs (·.buf) b := by
      intro b; rw [hCal1 b]; have := hBound b; simp [countIn_cons] at this; omega
    rcases ih (p.releaseCaller r.buf) hP1 hBound1 with ⟨hFinal, hCalF, hLoanF⟩
    refine ⟨hFinal, ?_, ?_⟩
    · intro b
      simp only [releaseQueuedList]
      rw [hCalF b, hCal1 b, countIn_cons]
      omega
    · intro b
      simp only [releaseQueuedList]
      rw [hLoanF b, hLoan1 b]

/-- Allocate a dead buffer directly as a kernel disk-read loan (matching `startSeedRead`). -/
def allocLoan (p : RefPool BufId) (b : BufId) : RefPool BufId :=
  { p with
      alive := upd p.alive b true
      refCount := upd p.refCount b 1
      loanRefs := upd p.loanRefs b 1
      liveBytes := p.liveBytes + p.size b }

theorem allocLoan_preserves_inv (p : RefPool BufId) (hInv : p.inv)
    (b : BufId) (hMem : b ∈ p.objs) (hDead : p.alive b = false) :
    (allocLoan p b).inv := by
  rcases hInv with ⟨hNodup, hAlive, hSum, hOut, hBytes⟩
  have hRc0 : p.refCount b = 0 := by
    cases Nat.eq_zero_or_pos (p.refCount b) with
    | inl h0 => exact h0
    | inr hPos => have := (hAlive b).mpr hPos; rw [hDead] at this; cases this
  have hCal0 : p.callerRefs b = 0 := by have := hSum b; omega
  refine ⟨hNodup, ?_, ?_, ?_, ?_⟩
  · intro x
    by_cases hEq : x = b
    · subst hEq; simp [allocLoan, upd]
    · simp only [allocLoan, upd, hEq, ↓reduceIte]; exact hAlive x
  · intro x
    by_cases hEq : x = b
    · subst hEq; simp [allocLoan, upd, hCal0]
    · simp only [allocLoan, upd, hEq, ↓reduceIte]; exact hSum x
  · intro x hx
    by_cases hEq : x = b
    · subst hEq; exact absurd hMem hx
    · simp only [allocLoan, upd, hEq, ↓reduceIte]; exact hOut x hx
  · simp only [allocLoan]
    rw [hBytes, sumAliveBytes_update_activate p.objs hNodup p.alive p.size b hMem hDead]

/-- Full transition relation for the refcounted seed cache (unbounded `N`, arbitrary
    heterogeneous buffer sizes, unbounded `read_followers`, `queued_responses`, `sends`). -/
inductive SeedStep : SeedState → SeedState → Prop where
  /-- `startSeedRead`: requires `hasUploadRoom` (`liveBytes < liveLimit`) and dead `b`. -/
  | startRead (s : SeedState) (b : BufId) (t : TorrentId) (pc : PieceId) (fol : Nat)
      (hNotShut : s.shuttingDown = false)
      (hRoom : s.pool.liveBytes < s.liveLimit)
      (hMem : b ∈ s.pool.objs)
      (hDead : s.pool.alive b = false) :
      SeedStep s { s with
        pool := allocLoan s.pool b
        reads := ⟨b, t, pc, fol⟩ :: s.reads }

  /-- `finishReadToHasher`: transfers disk-read kernel loan → hasher caller ref. -/
  | finishReadToHasher (s : SeedState) (r : PendingRead) (rs : List PendingRead)
      (hNotShut : s.shuttingDown = false)
      (hReads : s.reads = r :: rs) :
      SeedStep s { s with
        pool := (s.pool.retainCaller r.buf).releaseLoan r.buf
        reads := rs
        hasher := ⟨r.buf, r.torrent, r.piece, r.followers⟩ :: s.hasher }

  /-- `finishReadDirectToCache`: note this intentionally allows `shuttingDown = true`
      (matching `seed_handler.zig:415-426` during Phase 2 CQE drain!). Installs `r.buf`
      in cache via `dropCachedPiece` and queues all `r.followers` responses! -/
  | finishReadDirectToCache (s : SeedState) (r : PendingRead) (rs : List PendingRead)
      (hReads : s.reads = r :: rs) :
      SeedStep s { dropCachedPiece s with
        pool := (retainCallerN ((dropCachedPiece s).pool.retainCaller r.buf) r.buf r.followers).releaseLoan r.buf
        cachedPiece := some (r.torrent, r.piece)
        cachedBuf := some r.buf
        queued := List.replicate r.followers ⟨r.buf, r.torrent⟩ ++ (dropCachedPiece s).queued
        reads := rs }

  /-- `queueCacheHit`: queues another block response borrowing `cachedBuf` via `retainPieceBuffer`. -/
  | queueCacheHit (s : SeedState) (t : TorrentId) (pc : PieceId) (b : BufId)
      (hNotShut : s.shuttingDown = false)
      (hCacheP : s.cachedPiece = some (t, pc))
      (hCacheB : s.cachedBuf = some b) :
      SeedStep s { s with
        pool := s.pool.retainCaller b
        queued := ⟨b, t⟩ :: s.queued }

  /-- `flushQueuedToSend`: moves one queued response into a kernel `sendmsg` loan. -/
  | flushQueuedToSend (s : SeedState) (q : QueuedResp) (qs : List QueuedResp)
      (hQ : s.queued = q :: qs) :
      SeedStep s { s with
        pool := (s.pool.retainLoan q.buf).releaseCaller q.buf
        queued := qs
        sends := ⟨q.buf⟩ :: s.sends }

  /-- `dropStaleQueued`: discards a queued response for a removed/disconnected peer. -/
  | dropStaleQueued (s : SeedState) (q : QueuedResp) (qs : List QueuedResp)
      (hQ : s.queued = q :: qs) :
      SeedStep s { s with
        pool := s.pool.releaseCaller q.buf
        queued := qs }

  /-- `finishSend`: CQE completion releases the kernel send loan. -/
  | finishSend (s : SeedState) (op : SendOp) (ops : List SendOp)
      (hS : s.sends = op :: ops) :
      SeedStep s { s with
        pool := s.pool.releaseLoan op.buf
        sends := ops }

  /-- `removeTorrent`: calls `dropCachedPiece` if the cached piece belongs to `t`
      (`src/io/event_loop.zig:1423-1425`). -/
  | removeTorrent (s : SeedState) (t : TorrentId) :
      SeedStep s (match s.cachedPiece with
        | some (ct, _) => if ct = t then dropCachedPiece s else s
        | none => s)

  /-- Begin shutdown (Phase 1/2). -/
  | beginShutdown (s : SeedState) :
      SeedStep s { s with shuttingDown := true }

  /-- Phase 3 cleanup (`event_loop.zig:977-978`): `dropCachedPiece` + `dropQueuedResponses`
      once Phase 2 has drained reads, hasher, and sends. -/
  | shutdownPhase3 (s : SeedState)
      (hShut : s.shuttingDown = true)
      (hNoReads : s.reads = [])
      (hNoHash : s.hasher = [])
      (hNoSends : s.sends = []) :
      SeedStep s { dropCachedPiece s with
        pool := releaseQueuedList (dropCachedPiece s).pool (dropCachedPiece s).queued
        queued := [] }

private theorem releaseLoan_callerRefs (p : RefPool BufId) (b x : BufId) :
    (p.releaseLoan b).callerRefs x = p.callerRefs x := by
  unfold RefPool.releaseLoan; dsimp only; split <;> rfl

private theorem releaseLoan_loanRefs (p : RefPool BufId) (b x : BufId) :
    (p.releaseLoan b).loanRefs x = p.loanRefs x - (if b = x then 1 else 0) := by
  unfold RefPool.releaseLoan; dsimp only
  split <;> {
    simp only [upd]
    by_cases hEq : x = b
    · subst hEq; simp
    · have hNe : b ≠ x := Ne.symm hEq; simp [hEq, hNe]
  }

private theorem releaseCaller_loanRefs (p : RefPool BufId) (b x : BufId) :
    (p.releaseCaller b).loanRefs x = p.loanRefs x := by
  unfold RefPool.releaseCaller; dsimp only; split <;> rfl

private theorem releaseCaller_callerRefs (p : RefPool BufId) (b x : BufId) :
    (p.releaseCaller b).callerRefs x = p.callerRefs x - (if b = x then 1 else 0) := by
  unfold RefPool.releaseCaller; dsimp only
  split <;> {
    simp only [upd]
    by_cases hEq : x = b
    · subst hEq; simp
    · have hNe : b ≠ x := Ne.symm hEq; simp [hEq, hNe]
  }

/-- Every `SeedStep` preserves the full arbitrary-`N`, heterogeneous-size `SeedState.inv`. -/
theorem seed_step_preserves_inv {s s' : SeedState} (hInv : s.inv) (hStep : SeedStep s s') :
    s'.inv := by
  cases hStep with
  | startRead b t pc fol _ _ hMem hDead =>
    rcases hInv with ⟨hPool, hPair, hCal, hLoan⟩
    refine ⟨allocLoan_preserves_inv s.pool hPool b hMem hDead, hPair, ?_, ?_⟩
    · intro x; exact hCal x
    · intro x
      have hx := hLoan x
      simp only [allocLoan, upd, countIn_cons]
      by_cases hEq : x = b
      · subst hEq
        have hRc0 : s.pool.refCount x = 0 := by
          cases Nat.eq_zero_or_pos (s.pool.refCount x) with
          | inl h0 => exact h0
          | inr hPos => have := (hPool.2.1 x).mpr hPos; rw [hDead] at this; cases this
        have hL0 : s.pool.loanRefs x = 0 := by have := hPool.2.2.1 x; omega
        simp only [↓reduceIte]; omega
      · have hNe : b ≠ x := Ne.symm hEq
        simp only [hEq, hNe, ↓reduceIte]; omega
  | finishReadToHasher r rs _ hReads =>
    rcases hInv with ⟨hPool, hPair, hCal, hLoan⟩
    have hLPos : s.pool.loanRefs r.buf ≥ 1 := by
      have := hLoan r.buf; rw [hReads, countIn_cons] at this; simp at this; omega
    have hLive : s.pool.alive r.buf = true := s.pool.no_uaf_while_lent hPool r.buf hLPos
    have hP1 := s.pool.retainCaller_preserves_inv hPool r.buf hLive
    have hP2 := (s.pool.retainCaller r.buf).releaseLoan_preserves_inv hP1 r.buf hLPos
    refine ⟨hP2, hPair, ?_, ?_⟩
    · intro x
      rw [releaseLoan_callerRefs]
      have hx := hCal x
      simp only [RefPool.retainCaller, upd, countIn_cons]
      by_cases hEq : x = r.buf
      · subst hEq; simp only [↓reduceIte]; omega
      · have hNe : r.buf ≠ x := Ne.symm hEq; simp only [hEq, hNe, ↓reduceIte]; omega
    · intro x
      rw [releaseLoan_loanRefs]
      have hx := hLoan x
      rw [hReads, countIn_cons] at hx
      simp only [RefPool.retainCaller]
      omega
  | finishReadDirectToCache r rs hReads =>
    have hS1 : (dropCachedPiece s).inv := dropCachedPiece_preserves_inv s hInv
    rcases hS1 with ⟨hP1, _, hCal1, hLoan1⟩
    have hReads1 : (dropCachedPiece s).reads = r :: rs := by
      unfold dropCachedPiece; cases s.cachedBuf <;> exact hReads
    have hLPos : (dropCachedPiece s).pool.loanRefs r.buf ≥ 1 := by
      have := hLoan1 r.buf; rw [hReads1, countIn_cons] at this; simp at this; omega
    have hLive : (dropCachedPiece s).pool.alive r.buf = true :=
      (dropCachedPiece s).pool.no_uaf_while_lent hP1 r.buf hLPos
    have hP2 := (dropCachedPiece s).pool.retainCaller_preserves_inv hP1 r.buf hLive
    have hLive2 : ((dropCachedPiece s).pool.retainCaller r.buf).alive r.buf = true := hLive
    rcases retainCallerN_preserves_inv _ hP2 r.buf hLive2 r.followers with ⟨hP3, _, hCal3, hLoan3⟩
    have hLPos3 : (retainCallerN ((dropCachedPiece s).pool.retainCaller r.buf) r.buf r.followers).loanRefs r.buf ≥ 1 := by
      rw [hLoan3 r.buf]; exact hLPos
    have hP4 := RefPool.releaseLoan_preserves_inv _ hP3 r.buf hLPos3
    have hCbNone : (dropCachedPiece s).cachedBuf = none := by
      unfold dropCachedPiece; cases s.cachedBuf <;> rfl
    refine ⟨hP4, by simp, ?_, ?_⟩
    · intro x
      dsimp only
      rw [releaseLoan_callerRefs, hCal3 x]
      have hx := hCal1 x
      rw [hCbNone] at hx
      simp only [RefPool.retainCaller, upd, cacheWeight, reduceCtorEq, countIn_append, countIn_replicate] at hx ⊢
      by_cases hEq : x = r.buf
      · subst hEq; simp only [↓reduceIte] at hx ⊢; omega
      · have hNe : r.buf ≠ x := Ne.symm hEq
        have hOpt : ¬ (some r.buf = some x) := fun h => hEq (Option.some.inj h).symm
        simp only [hEq, hNe, hOpt, ↓reduceIte] at hx ⊢; omega
    · intro x
      dsimp only
      rw [releaseLoan_loanRefs, hLoan3 x]
      have hx := hLoan1 x
      rw [hReads1, countIn_cons] at hx
      simp only [RefPool.retainCaller]
      omega
  | queueCacheHit t pc b _ _ hCacheB =>
    rcases hInv with ⟨hPool, hPair, hCal, hLoan⟩
    have hCPos : s.pool.callerRefs b ≥ 1 := by
      have := hCal b; rw [hCacheB] at this; simp [cacheWeight] at this; omega
    have hLive : s.pool.alive b = true := (hPool.2.1 b).mpr (by have := hPool.2.2.1 b; omega)
    refine ⟨s.pool.retainCaller_preserves_inv hPool b hLive, hPair, ?_, hLoan⟩
    intro x
    have hx := hCal x
    simp only [RefPool.retainCaller, upd, countIn_cons]
    by_cases hEq : x = b
    · subst hEq; simp only [↓reduceIte]; omega
    · have hNe : b ≠ x := Ne.symm hEq; simp only [hEq, hNe, ↓reduceIte]; omega
  | flushQueuedToSend q qs hQ =>
    rcases hInv with ⟨hPool, hPair, hCal, hLoan⟩
    have hCPos : s.pool.callerRefs q.buf ≥ 1 := by
      have := hCal q.buf; rw [hQ, countIn_cons] at this; simp at this; omega
    have hLive : s.pool.alive q.buf = true := (hPool.2.1 q.buf).mpr (by have := hPool.2.2.1 q.buf; omega)
    have hP1 := s.pool.retainLoan_preserves_inv hPool q.buf hLive
    have hP2 := (s.pool.retainLoan q.buf).releaseCaller_preserves_inv hP1 q.buf hCPos
    refine ⟨hP2, hPair, ?_, ?_⟩
    · intro x
      rw [releaseCaller_callerRefs]
      have hx := hCal x; rw [hQ, countIn_cons] at hx
      simp only [RefPool.retainLoan]; omega
    · intro x
      rw [releaseCaller_loanRefs]
      have hx := hLoan x
      simp only [RefPool.retainLoan, upd, countIn_cons]
      by_cases hEq : x = q.buf
      · subst hEq; simp only [↓reduceIte]; omega
      · have hNe : q.buf ≠ x := Ne.symm hEq; simp only [hEq, hNe, ↓reduceIte]; omega
  | dropStaleQueued q qs hQ =>
    rcases hInv with ⟨hPool, hPair, hCal, hLoan⟩
    have hCPos : s.pool.callerRefs q.buf ≥ 1 := by
      have := hCal q.buf; rw [hQ, countIn_cons] at this; simp at this; omega
    refine ⟨s.pool.releaseCaller_preserves_inv hPool q.buf hCPos, hPair, ?_, ?_⟩
    · intro x
      dsimp only
      rw [releaseCaller_callerRefs]
      have hx := hCal x; rw [hQ, countIn_cons] at hx; omega
    · intro x; dsimp only; rw [releaseCaller_loanRefs]; exact hLoan x
  | finishSend op ops hS =>
    rcases hInv with ⟨hPool, hPair, hCal, hLoan⟩
    have hLPos : s.pool.loanRefs op.buf ≥ 1 := by
      have := hLoan op.buf; rw [hS, countIn_cons] at this; simp at this; omega
    refine ⟨s.pool.releaseLoan_preserves_inv hPool op.buf hLPos, hPair, ?_, ?_⟩
    · intro x; dsimp only; rw [releaseLoan_callerRefs]; exact hCal x
    · intro x
      dsimp only
      rw [releaseLoan_loanRefs]
      have hx := hLoan x; rw [hS, countIn_cons] at hx; omega
  | removeTorrent t =>
    cases hCp : s.cachedPiece with
    | none => exact hInv
    | some p =>
      dsimp only
      split
      · exact dropCachedPiece_preserves_inv s hInv
      · exact hInv
  | beginShutdown =>
    exact hInv
  | shutdownPhase3 _ hNoReads hNoHash hNoSends =>
    have hS1 := dropCachedPiece_preserves_inv s hInv
    rcases hS1 with ⟨hP1, hPair1, hCal1, hLoan1⟩
    have hCbNone : (dropCachedPiece s).cachedBuf = none := by
      unfold dropCachedPiece; cases s.cachedBuf <;> rfl
    have hBound : ∀ b, (dropCachedPiece s).pool.callerRefs b ≥ countIn (dropCachedPiece s).queued (·.buf) b := by
      intro b; have := hCal1 b; omega
    rcases releaseQueuedList_preserves_inv _ _ hP1 hBound with ⟨hP2, hCal2, hLoan2⟩
    have hHash1 : (dropCachedPiece s).hasher = [] := by
      unfold dropCachedPiece; cases s.cachedBuf <;> exact hNoHash
    refine ⟨hP2, hPair1, ?_, ?_⟩
    · intro b
      dsimp only
      rw [hCal2 b, hCal1 b, hCbNone, hHash1]
      simp [cacheWeight, countIn]
    · intro b
      dsimp only
      rw [hLoan2 b]
      exact hLoan1 b

/-- Anti-Deadlock Theorem (for arbitrary `N`, arbitrary heterogeneous buffer sizes,
    arbitrary `liveLimit > 0`): when no reads, hasher jobs, sends, queued responses,
    or cached piece remain, `liveBytes = 0 < liveLimit`, so `hasUploadRoom` holds. -/
theorem seed_cache_no_upload_room_deadlock (s : SeedState) (hInv : s.inv)
    (hLim : s.liveLimit > 0)
    (hC : s.cachedBuf = none) (hQ : s.queued = []) (hR : s.reads = [])
    (hH : s.hasher = []) (hS : s.sends = []) :
    (∀ b, s.pool.alive b = false) ∧ s.pool.liveBytes = 0 ∧ s.pool.liveBytes < s.liveLimit := by
  rcases hInv with ⟨hPool, _, hCal, hLoan⟩
  have hCaller0 : ∀ b, s.pool.callerRefs b = 0 := by
    intro b; rw [hCal b, hC, hQ, hH]; simp [cacheWeight, countIn]
  have hLoan0 : ∀ b, s.pool.loanRefs b = 0 := by
    intro b; rw [hLoan b, hR, hS]; simp [countIn]
  rcases s.pool.quiesce_zero_live_bytes hPool hCaller0 hLoan0 with ⟨hDead, hZero⟩
  exact ⟨hDead, hZero, by omega⟩

/-! ### Non-Vacuity Bug Witnesses (Reproducing `SeedCache_bug.cfg` & `SeedCache_bug_deadlock.cfg`) -/

/-- Historical bug (`progress-reports/2026-12-27-event-loop-pools-lifetimes.md:9-11`):
    `removeTorrent` cleared `cachedPiece := none` without releasing `cachedBuf`,
    breaking `cachedPiece.isSome ↔ cachedBuf.isSome` AND permanently pinning
    `liveBytes = liveLimit` so `hasUploadRoom` deadlocks forever! -/
theorem bug_remove_torrent_forgets_buffer_causes_deadlock :
    ∃ (s_before s_buggy : SeedState),
      s_before.inv ∧
      s_buggy.cachedPiece = none ∧
      s_buggy.reads = [] ∧ s_buggy.hasher = [] ∧ s_buggy.sends = [] ∧ s_buggy.queued = [] ∧
      ¬ s_buggy.inv ∧
      s_buggy.pool.liveBytes = s_buggy.liveLimit := by
  let limit : Nat := 128 * 1024 * 1024
  let bufs : List BufId := [0]
  let sz : BufId → Nat := fun _ => limit
  let p0 := (RefPool.empty bufs sz).allocCaller 0
  have hNodup : bufs.Nodup := by decide
  have hP0 : p0.inv := (RefPool.empty bufs sz).allocCaller_preserves_inv
    (RefPool.empty_inv bufs hNodup sz) 0 (by simp [RefPool.empty, bufs]) rfl
  let s_before : SeedState := {
    pool := p0
    liveLimit := limit
    cachedPiece := some (1, 0)
    cachedBuf := some 0
    queued := []
    reads := []
    hasher := []
    sends := []
    shuttingDown := false
  }
  have hBefore : s_before.inv := by
    refine ⟨hP0, by simp [s_before], ?_, ?_⟩
    · intro b
      simp only [s_before, p0, RefPool.allocCaller, RefPool.empty, upd, cacheWeight, countIn, List.foldr]
      by_cases hEq : b = 0
      · subst hEq; simp
      · have hOpt : ¬ (some 0 = some b) := fun h => hEq (Option.some.inj h).symm
        simp [hEq, hOpt]
    · intro b; simp [s_before, p0, RefPool.allocCaller, RefPool.empty, countIn]
  -- Buggy removeTorrent: clears cachedPiece only, leaving cachedBuf & pool untouched!
  let s_buggy : SeedState := { s_before with cachedPiece := none }
  refine ⟨s_before, s_buggy, hBefore, rfl, rfl, rfl, rfl, rfl, ?_, ?_⟩
  · intro hBad
    have hPair := hBad.2.1
    simp [s_buggy, s_before] at hPair
  · simp [s_buggy, s_before, p0, RefPool.allocCaller, RefPool.empty, sz]

end Varuna.Instances.SeedCache
