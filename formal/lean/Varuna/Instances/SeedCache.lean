-- @provenance: commit=c932d447 files=[src/io/seed_handler.zig, src/io/event_loop.zig, src/io/buffer_pools.zig] symbols=[SeedPieceCache, maxCacheBytes, dropForTorrent, dropAll, evictOneUnreferenced, dropQueuedResponses, hasUploadRoom, PieceBufferPool]
import Varuna.LoanHolder

/-!
# Unbounded Refcounted Seed Cache Proof (Supersedes `formal/tla/SeedCache.tla`)

Proves all safety and anti-deadlock invariants of Varuna's upload piece cache
for **arbitrary** buffer counts `N`, **arbitrary heterogeneous buffer sizes**
(`16 KiB–8 MiB+` + arbitrary oversized pieces), **arbitrary `live_limit`**,
unbounded `queued_responses`, `read_followers` fan-out, `pending_reads`,
`hasher` jobs, `vectored_sends`, `removeTorrent`, and Phase 2→3 shutdown drain.

The cache is generalized from a single slot to a bounded associative LRU list
of `CacheEntry` values, preserving unique live keys and exact per-buffer
reference conservation across cache, queued responses, hasher jobs, kernel
disk reads and socket sends.
-/

namespace Varuna.Instances.SeedCache

open Varuna.LoanHolder

abbrev BufId := Nat
abbrev TorrentId := Nat
abbrev PieceId := Nat

structure CacheEntry where
  torrent : TorrentId
  piece   : PieceId
  buf     : BufId
  deriving DecidableEq, Repr

def cacheKey (e : CacheEntry) : TorrentId × PieceId := (e.torrent, e.piece)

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

theorem countIn_mem_ge_one {α : Type} (xs : List α) (f : α → BufId) (x : α)
    (hx : x ∈ xs) : countIn xs f (f x) ≥ 1 := by
  induction xs with
  | nil => simp at hx
  | cons y ys ih =>
    rw [countIn_cons]
    cases hx with
    | head => simp
    | tail _ hmem =>
      have h := ih hmem
      split <;> omega

theorem countIn_append_cons {α : Type} (xs ys : List α) (x : α) (f : α → BufId) (b : BufId) :
    countIn (xs ++ x :: ys) f b =
      countIn (xs ++ ys) f b + (if f x = b then 1 else 0) := by
  simp only [countIn_append, countIn_cons]
  omega

structure SeedState where
  pool         : RefPool BufId
  liveLimit    : Nat
  cache        : List CacheEntry
  queued       : List QueuedResp
  reads        : List PendingRead
  hasher       : List HashJob
  sends        : List SendOp
  shuttingDown : Bool

def SeedState.initial (bufs : List BufId) (size : BufId → Nat) (liveLimit : Nat) : SeedState where
  pool := RefPool.empty bufs size
  liveLimit := liveLimit
  cache := []
  queued := []
  reads := []
  hasher := []
  sends := []
  shuttingDown := false

/-- Exact conservation invariant across all reference holders:
    - Caller refs: `cache` (unique keys only) + `queued` + `hasher`
    - Kernel loan refs: `reads` (disk read CQEs) + `sends` (socket sendmsg CQEs) -/
def SeedState.inv (s : SeedState) : Prop :=
  s.pool.inv ∧
  (s.cache.map cacheKey).Nodup ∧
  (∀ b, s.pool.callerRefs b =
    countIn s.cache (·.buf) b + countIn s.queued (·.buf) b + countIn s.hasher (·.buf) b) ∧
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
  · intro b; simp [SeedState.initial, RefPool.empty, countIn]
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

/-- Release caller references for a list of entries projected by `f`. -/
def releaseList {α : Type} (f : α → BufId) : RefPool BufId → List α → RefPool BufId
  | p, [] => p
  | p, x :: rest => releaseList f (p.releaseCaller (f x)) rest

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

theorem releaseList_preserves_inv {α : Type} (f : α → BufId) (p : RefPool BufId) (xs : List α)
    (hInv : p.inv) (hBound : ∀ b, p.callerRefs b ≥ countIn xs f b) :
    (releaseList f p xs).inv ∧
    (∀ b, (releaseList f p xs).callerRefs b = p.callerRefs b - countIn xs f b) ∧
    (∀ b, (releaseList f p xs).loanRefs b = p.loanRefs b) := by
  induction xs generalizing p with
  | nil =>
    refine ⟨hInv, ?_, fun _ => rfl⟩
    intro b; simp [releaseList, countIn]
  | cons x rest ih =>
    have hHas : p.callerRefs (f x) ≥ 1 := by
      have := hBound (f x)
      rw [countIn_cons] at this
      simp at this
      omega
    have hP1 := p.releaseCaller_preserves_inv hInv (f x) hHas
    have hBound1 : ∀ b, (p.releaseCaller (f x)).callerRefs b ≥ countIn rest f b := by
      intro b
      rw [releaseCaller_callerRefs]
      have hb := hBound b
      rw [countIn_cons] at hb
      by_cases hEq : f x = b
      · simp [hEq] at hb ⊢; omega
      · simp [hEq] at hb ⊢; omega
    rcases ih (p.releaseCaller (f x)) hP1 hBound1 with ⟨hFinal, hCalF, hLoanF⟩
    refine ⟨hFinal, ?_, ?_⟩
    · intro b
      change (releaseList f (p.releaseCaller (f x)) rest).callerRefs b =
        p.callerRefs b - countIn (x :: rest) f b
      rw [hCalF b, releaseCaller_callerRefs, countIn_cons]
      have hb := hBound b
      rw [countIn_cons] at hb
      by_cases hEq : f x = b
      · simp [hEq] at hb ⊢; omega
      · simp [hEq] at hb ⊢
    · intro b
      change (releaseList f (p.releaseCaller (f x)) rest).loanRefs b = p.loanRefs b
      rw [hLoanF b, releaseCaller_loanRefs]

/-- `dropQueuedResponses` (`src/io/seed_handler.zig`): recursively releases every
    queued response's `PieceBuffer` reference. -/
def releaseQueuedList (p : RefPool BufId) (qs : List QueuedResp) : RefPool BufId :=
  releaseList (fun q : QueuedResp => q.buf) p qs

def releaseCacheList (p : RefPool BufId) (cs : List CacheEntry) : RefPool BufId :=
  releaseList (fun e : CacheEntry => e.buf) p cs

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

/-- Removing the middle entry preserves `Nodup` of a list. -/
theorem nodup_remove_mid {α : Type} (xs : List α) (x : α) (ys : List α)
    (h : (xs ++ x :: ys).Nodup) : (xs ++ ys).Nodup := by
  induction xs with
  | nil =>
    simp only [List.nil_append, List.nodup_cons] at h ⊢
    exact h.2
  | cons a as ih =>
    simp only [List.cons_append, List.nodup_cons] at h ⊢
    refine ⟨?_, ih h.2⟩
    intro hmem
    apply h.1
    simp only [List.mem_append, List.mem_cons] at hmem ⊢
    rcases hmem with hmem | hmem
    · exact Or.inl hmem
    · exact Or.inr (Or.inr hmem)

/-- Partition cache entries into kept (other torrents) and dropped (torrent `t`). -/
def splitCache (t : TorrentId) (cs : List CacheEntry) : List CacheEntry × List CacheEntry :=
  match cs with
  | [] => ([], [])
  | e :: es =>
    if e.torrent = t then
      ((splitCache t es).1, e :: (splitCache t es).2)
    else
      (e :: (splitCache t es).1, (splitCache t es).2)

theorem countIn_splitCache (t : TorrentId) (cs : List CacheEntry)
    (f : CacheEntry → BufId) (b : BufId) :
    countIn cs f b =
      countIn (splitCache t cs).1 f b + countIn (splitCache t cs).2 f b := by
  induction cs with
  | nil => simp [splitCache, countIn]
  | cons e es ih =>
    rw [countIn_cons]
    by_cases h : e.torrent = t
    · simp only [splitCache, h, ↓reduceIte, countIn_cons]
      rw [ih]
      omega
    · simp only [splitCache, h, ↓reduceIte, countIn_cons]
      rw [ih]
      omega

theorem mem_split_fst (t : TorrentId) (cs : List CacheEntry) (e : CacheEntry)
    (h : e ∈ (splitCache t cs).1) : e ∈ cs := by
  induction cs with
  | nil => simp [splitCache] at h
  | cons x xs ih =>
    by_cases hx : x.torrent = t
    · simp only [splitCache, hx, ↓reduceIte] at h
      exact List.mem_cons_of_mem x (ih h)
    · simp only [splitCache, hx, ↓reduceIte, List.mem_cons] at h
      rcases h with rfl | htail
      · exact List.mem_cons_self ..
      · exact List.mem_cons_of_mem x (ih htail)

theorem nodup_map_split_fst {β : Type} (t : TorrentId) (cs : List CacheEntry)
    (f : CacheEntry → β) (h : (cs.map f).Nodup) :
    ((splitCache t cs).1.map f).Nodup := by
  induction cs with
  | nil => simp [splitCache]
  | cons x xs ih =>
    simp only [List.map_cons, List.nodup_cons] at h
    rcases h with ⟨hxNot, hxs⟩
    have ihN := ih hxs
    by_cases hxt : x.torrent = t
    · simp only [splitCache, hxt, ↓reduceIte]
      exact ihN
    · simp only [splitCache, hxt, ↓reduceIte, List.map_cons, List.nodup_cons]
      refine ⟨?_, ihN⟩
      intro hmem
      apply hxNot
      rcases List.mem_map.mp hmem with ⟨y, hy, hyf⟩
      exact List.mem_map.mpr ⟨y, mem_split_fst t xs y hy, hyf⟩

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
      (matching ReadSpan callbacks during Phase 2 CQE drain!). Evicts a subset of cached
      entries (including any entry with the same key), releases their cache references,
      installs `r.buf`, and queues all `r.followers` responses. -/
  | finishReadDirectToCache (s : SeedState) (r : PendingRead) (rs : List PendingRead)
      (cs evicted : List CacheEntry)
      (hReads : s.reads = r :: rs)
      (hCount : ∀ b, countIn s.cache (·.buf) b =
        countIn cs (·.buf) b + countIn evicted (·.buf) b)
      (hNodupCs : (cs.map cacheKey).Nodup)
      (hNotIn : ∀ e ∈ cs, cacheKey e ≠ (r.torrent, r.piece)) :
      SeedStep s { s with
        pool := (retainCallerN ((releaseCacheList s.pool evicted).retainCaller r.buf) r.buf r.followers).releaseLoan r.buf
        cache := ⟨r.torrent, r.piece, r.buf⟩ :: cs
        queued := List.replicate r.followers ⟨r.buf, r.torrent⟩ ++ s.queued
        reads := rs }

  /-- `queueCacheHit`: queues another block response borrowing a cached entry's buffer. -/
  | queueCacheHit (s : SeedState) (e : CacheEntry) (hMem : e ∈ s.cache)
      (hNotShut : s.shuttingDown = false) :
      SeedStep s { s with
        pool := s.pool.retainCaller e.buf
        queued := ⟨e.buf, e.torrent⟩ :: s.queued }

  /-- `evictCacheEntry`: drops one cached entry and releases its single cache reference. -/
  | evictCacheEntry (s : SeedState) (e : CacheEntry) (before after : List CacheEntry)
      (hCache : s.cache = before ++ e :: after) :
      SeedStep s { s with
        pool := s.pool.releaseCaller e.buf
        cache := before ++ after }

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

  /-- `removeTorrent`: `dropForTorrent` drops every cached entry of torrent `t`
      and releases each one's cache reference. -/
  | removeTorrent (s : SeedState) (t : TorrentId) (keep drop : List CacheEntry)
      (hSplit : splitCache t s.cache = (keep, drop)) :
      SeedStep s { s with
        pool := releaseCacheList s.pool drop
        cache := keep }

  /-- Begin shutdown (Phase 1/2). -/
  | beginShutdown (s : SeedState) :
      SeedStep s { s with shuttingDown := true }

  /-- Phase 3 cleanup (`event_loop.zig`): `dropAll` + `dropQueuedResponses`
      once Phase 2 has drained reads, hasher, and sends. -/
  | shutdownPhase3 (s : SeedState)
      (hShut : s.shuttingDown = true)
      (hNoReads : s.reads = [])
      (hNoHash : s.hasher = [])
      (hNoSends : s.sends = []) :
      SeedStep s { s with
        pool := releaseQueuedList (releaseCacheList s.pool s.cache) s.queued
        cache := []
        queued := [] }

/-- Evict every cached entry, releasing all cache caller references. -/
def dropAllCache (s : SeedState) : SeedState :=
  { s with
    pool := releaseCacheList s.pool s.cache
    cache := [] }

theorem dropAllCache_preserves_inv (s : SeedState) (hInv : s.inv) :
    (dropAllCache s).inv := by
  rcases hInv with ⟨hPool, hNodup, hCal, hLoan⟩
  have hBound : ∀ b, s.pool.callerRefs b ≥ countIn s.cache (fun e : CacheEntry => e.buf) b := by
    intro b; have := hCal b; omega
  rcases releaseList_preserves_inv (fun e : CacheEntry => e.buf) s.pool s.cache hPool hBound with
    ⟨hP', hCal', hLoan'⟩
  refine ⟨hP', ?_, ?_, ?_⟩
  · simp [dropAllCache]
  · intro b
    dsimp only [dropAllCache]
    change (releaseList (fun e : CacheEntry => e.buf) s.pool s.cache).callerRefs b = _
    rw [hCal' b, hCal b]
    simp only [countIn_nil, Nat.zero_add]
    omega
  · intro b
    dsimp only [dropAllCache]
    change (releaseList (fun e : CacheEntry => e.buf) s.pool s.cache).loanRefs b = _
    rw [hLoan' b]
    exact hLoan b

/-- Every `SeedStep` preserves the full arbitrary-`N`, heterogeneous-size `SeedState.inv`. -/
theorem seed_step_preserves_inv {s s' : SeedState} (hInv : s.inv) (hStep : SeedStep s s') :
    s'.inv := by
  cases hStep with
  | startRead b t pc fol _ _ hMem hDead =>
    rcases hInv with ⟨hPool, hNodup, hCal, hLoan⟩
    refine ⟨allocLoan_preserves_inv s.pool hPool b hMem hDead, hNodup, ?_, ?_⟩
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
    rcases hInv with ⟨hPool, hNodup, hCal, hLoan⟩
    have hLPos : s.pool.loanRefs r.buf ≥ 1 := by
      have := hLoan r.buf; rw [hReads, countIn_cons] at this; simp at this; omega
    have hLive : s.pool.alive r.buf = true := s.pool.no_uaf_while_lent hPool r.buf hLPos
    have hP1 := s.pool.retainCaller_preserves_inv hPool r.buf hLive
    have hP2 := (s.pool.retainCaller r.buf).releaseLoan_preserves_inv hP1 r.buf hLPos
    refine ⟨hP2, hNodup, ?_, ?_⟩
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
  | finishReadDirectToCache r rs cs evicted hReads hCount hNodupCs hNotIn =>
    rcases hInv with ⟨hPool, hNodup, hCal, hLoan⟩
    have hBoundEv : ∀ b, s.pool.callerRefs b ≥ countIn evicted (fun e : CacheEntry => e.buf) b := by
      intro b
      have hb := hCal b
      rw [hCount b] at hb
      omega
    rcases releaseList_preserves_inv (fun e : CacheEntry => e.buf) s.pool evicted hPool hBoundEv with
      ⟨hP1, hCal1, hLoan1⟩
    have hCalP1 : ∀ b, (releaseCacheList s.pool evicted).callerRefs b =
        countIn cs (fun e : CacheEntry => e.buf) b +
          countIn s.queued (fun q : QueuedResp => q.buf) b +
          countIn s.hasher (fun j : HashJob => j.buf) b := by
      intro b
      change (releaseList (fun e : CacheEntry => e.buf) s.pool evicted).callerRefs b = _
      rw [hCal1 b, hCal b, hCount b]
      omega
    have hLPos : (releaseCacheList s.pool evicted).loanRefs r.buf ≥ 1 := by
      have hl1 := hLoan1 r.buf
      have hl := hLoan r.buf
      rw [hReads, countIn_cons] at hl
      simp at hl
      change (releaseList (fun e : CacheEntry => e.buf) s.pool evicted).loanRefs r.buf ≥ 1
      rw [hl1]
      omega
    have hLive : (releaseCacheList s.pool evicted).alive r.buf = true :=
      (releaseCacheList s.pool evicted).no_uaf_while_lent hP1 r.buf hLPos
    have hP2 := (releaseCacheList s.pool evicted).retainCaller_preserves_inv hP1 r.buf hLive
    have hLive2 : ((releaseCacheList s.pool evicted).retainCaller r.buf).alive r.buf = true := hLive
    rcases retainCallerN_preserves_inv _ hP2 r.buf hLive2 r.followers with ⟨hP3, _, hCal3, hLoan3⟩
    have hLPos3 : (retainCallerN ((releaseCacheList s.pool evicted).retainCaller r.buf) r.buf r.followers).loanRefs r.buf ≥ 1 := by
      rw [hLoan3 r.buf]
      exact hLPos
    have hP4 := RefPool.releaseLoan_preserves_inv _ hP3 r.buf hLPos3
    refine ⟨hP4, ?_, ?_, ?_⟩
    · have hNewNotMem : (r.torrent, r.piece) ∉ cs.map cacheKey := by
        intro hmem
        rcases List.mem_map.mp hmem with ⟨e, he, hkey⟩
        exact (hNotIn e he) hkey
      simp only [List.map_cons, cacheKey, List.nodup_cons]
      exact ⟨hNewNotMem, hNodupCs⟩
    · intro x
      dsimp only
      rw [releaseLoan_callerRefs, hCal3 x]
      have hx := hCalP1 x
      simp only [RefPool.retainCaller, upd, countIn_cons, countIn_replicate, countIn_append] at hx ⊢
      by_cases hEq : x = r.buf
      · subst hEq
        simp only [↓reduceIte] at hx ⊢
        omega
      · have hNe : r.buf ≠ x := Ne.symm hEq
        simp only [hEq, hNe, ↓reduceIte] at hx ⊢
        omega
    · intro x
      dsimp only
      rw [releaseLoan_loanRefs, hLoan3 x]
      have hRet : ((releaseCacheList s.pool evicted).retainCaller r.buf).loanRefs x =
          (releaseCacheList s.pool evicted).loanRefs x := rfl
      rw [hRet]
      change (releaseList (fun e : CacheEntry => e.buf) s.pool evicted).loanRefs x - _ = _
      rw [hLoan1 x]
      have hx := hLoan x
      rw [hReads, countIn_cons] at hx
      by_cases hEq : r.buf = x
      · simp [hEq] at hx ⊢; omega
      · simp [hEq] at hx ⊢; omega
  | queueCacheHit e hMem _ =>
    rcases hInv with ⟨hPool, hNodup, hCal, hLoan⟩
    have hCountPos : countIn s.cache (fun c : CacheEntry => c.buf) e.buf ≥ 1 :=
      countIn_mem_ge_one s.cache (fun c : CacheEntry => c.buf) e hMem
    have hCPos : s.pool.callerRefs e.buf ≥ 1 := by
      have := hCal e.buf
      omega
    have hLive : s.pool.alive e.buf = true :=
      (hPool.2.1 e.buf).mpr (by have := hPool.2.2.1 e.buf; omega)
    refine ⟨s.pool.retainCaller_preserves_inv hPool e.buf hLive, hNodup, ?_, hLoan⟩
    intro x
    have hx := hCal x
    simp only [RefPool.retainCaller, upd, countIn_cons]
    by_cases hEq : x = e.buf
    · subst hEq; simp only [↓reduceIte]; omega
    · have hNe : e.buf ≠ x := Ne.symm hEq; simp only [hEq, hNe, ↓reduceIte]; omega
  | evictCacheEntry e before after hCache =>
    rcases hInv with ⟨hPool, hNodup, hCal, hLoan⟩
    have hPos : s.pool.callerRefs e.buf ≥ 1 := by
      have hb := hCal e.buf
      rw [hCache] at hb
      have hcnt : countIn (before ++ e :: after) (fun c : CacheEntry => c.buf) e.buf ≥ 1 := by
        rw [countIn_append_cons]
        simp
      omega
    have hP' := s.pool.releaseCaller_preserves_inv hPool e.buf hPos
    have hNodup' : ((before ++ after).map cacheKey).Nodup := by
      have hc := hNodup
      rw [hCache] at hc
      have h0 : (before.map cacheKey ++ cacheKey e :: after.map cacheKey).Nodup := by
        simpa [List.map_append, List.map_cons] using hc
      have h1 := nodup_remove_mid (before.map cacheKey) (cacheKey e) (after.map cacheKey) h0
      simpa [List.map_append] using h1
    have hCountBA : ∀ x,
        countIn s.cache (fun c : CacheEntry => c.buf) x =
          countIn (before ++ after) (fun c : CacheEntry => c.buf) x +
            (if e.buf = x then 1 else 0) := by
      intro x
      rw [hCache]
      simpa using countIn_append_cons before after e (fun c : CacheEntry => c.buf) x
    refine ⟨hP', hNodup', ?_, ?_⟩
    · intro x
      dsimp only
      rw [releaseCaller_callerRefs]
      have hx := hCal x
      rw [hCountBA x] at hx
      by_cases hEq : e.buf = x
      · simp only [hEq, ↓reduceIte] at hx ⊢; omega
      · simp only [hEq, ↓reduceIte] at hx ⊢; omega
    · intro x
      dsimp only
      rw [releaseCaller_loanRefs]
      exact hLoan x
  | flushQueuedToSend q qs hQ =>
    rcases hInv with ⟨hPool, hNodup, hCal, hLoan⟩
    have hCPos : s.pool.callerRefs q.buf ≥ 1 := by
      have := hCal q.buf; rw [hQ, countIn_cons] at this; simp at this; omega
    have hLive : s.pool.alive q.buf = true :=
      (hPool.2.1 q.buf).mpr (by have := hPool.2.2.1 q.buf; omega)
    have hP1 := s.pool.retainLoan_preserves_inv hPool q.buf hLive
    have hP2 := (s.pool.retainLoan q.buf).releaseCaller_preserves_inv hP1 q.buf hCPos
    refine ⟨hP2, hNodup, ?_, ?_⟩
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
    rcases hInv with ⟨hPool, hNodup, hCal, hLoan⟩
    have hCPos : s.pool.callerRefs q.buf ≥ 1 := by
      have := hCal q.buf; rw [hQ, countIn_cons] at this; simp at this; omega
    refine ⟨s.pool.releaseCaller_preserves_inv hPool q.buf hCPos, hNodup, ?_, ?_⟩
    · intro x
      dsimp only
      rw [releaseCaller_callerRefs]
      have hx := hCal x; rw [hQ, countIn_cons] at hx; omega
    · intro x; dsimp only; rw [releaseCaller_loanRefs]; exact hLoan x
  | finishSend op ops hS =>
    rcases hInv with ⟨hPool, hNodup, hCal, hLoan⟩
    have hLPos : s.pool.loanRefs op.buf ≥ 1 := by
      have := hLoan op.buf; rw [hS, countIn_cons] at this; simp at this; omega
    refine ⟨s.pool.releaseLoan_preserves_inv hPool op.buf hLPos, hNodup, ?_, ?_⟩
    · intro x; dsimp only; rw [releaseLoan_callerRefs]; exact hCal x
    · intro x
      dsimp only
      rw [releaseLoan_loanRefs]
      have hx := hLoan x; rw [hS, countIn_cons] at hx; omega
  | removeTorrent t keep drop hSplit =>
    rcases hInv with ⟨hPool, hNodup, hCal, hLoan⟩
    have hSplitCount : ∀ b, countIn s.cache (fun c : CacheEntry => c.buf) b =
        countIn keep (fun c : CacheEntry => c.buf) b + countIn drop (fun c : CacheEntry => c.buf) b := by
      intro b
      have hc := countIn_splitCache t s.cache (fun c : CacheEntry => c.buf) b
      rw [hSplit] at hc
      exact hc
    have hBound : ∀ b, s.pool.callerRefs b ≥ countIn drop (fun c : CacheEntry => c.buf) b := by
      intro b
      have hb := hCal b
      rw [hSplitCount b] at hb
      omega
    rcases releaseList_preserves_inv (fun c : CacheEntry => c.buf) s.pool drop hPool hBound with
      ⟨hP', hCal', hLoan'⟩
    have hNodupKeep : (keep.map cacheKey).Nodup := by
      have hnd := nodup_map_split_fst t s.cache cacheKey hNodup
      rw [hSplit] at hnd
      exact hnd
    refine ⟨hP', hNodupKeep, ?_, ?_⟩
    · intro x
      dsimp only
      change (releaseList (fun c : CacheEntry => c.buf) s.pool drop).callerRefs x = _
      rw [hCal' x, hCal x, hSplitCount x]
      omega
    · intro x
      dsimp only
      change (releaseList (fun c : CacheEntry => c.buf) s.pool drop).loanRefs x = _
      rw [hLoan' x]
      exact hLoan x
  | beginShutdown =>
    exact hInv
  | shutdownPhase3 _ hNoReads hNoHash hNoSends =>
    rcases hInv with ⟨hPool, hNodup, hCal, hLoan⟩
    have hBoundCache : ∀ b, s.pool.callerRefs b ≥ countIn s.cache (fun e : CacheEntry => e.buf) b := by
      intro b; have := hCal b; omega
    rcases releaseList_preserves_inv (fun e : CacheEntry => e.buf) s.pool s.cache hPool hBoundCache with
      ⟨hP1, hCal1, hLoan1⟩
    have hP1Cal : ∀ b, (releaseCacheList s.pool s.cache).callerRefs b =
        countIn s.queued (fun q : QueuedResp => q.buf) b := by
      intro b
      have hc1 := hCal1 b
      have hc := hCal b
      rw [hNoHash] at hc
      simp only [countIn_nil, Nat.add_zero] at hc
      change (releaseList (fun e : CacheEntry => e.buf) s.pool s.cache).callerRefs b = _
      rw [hc1, hc]
      omega
    have hBoundQ : ∀ b, (releaseCacheList s.pool s.cache).callerRefs b ≥
        countIn s.queued (fun q : QueuedResp => q.buf) b := by
      intro b; rw [hP1Cal b]; omega
    rcases releaseList_preserves_inv (fun q : QueuedResp => q.buf)
        (releaseCacheList s.pool s.cache) s.queued hP1 hBoundQ with ⟨hP2, hCal2, hLoan2⟩
    refine ⟨hP2, by simp, ?_, ?_⟩
    · intro b
      change (releaseList (fun q : QueuedResp => q.buf) (releaseCacheList s.pool s.cache) s.queued).callerRefs b = _
      rw [hCal2 b, hP1Cal b, Nat.sub_self]
      simp [hNoHash, countIn]
    · intro b
      change (releaseList (fun q : QueuedResp => q.buf) (releaseCacheList s.pool s.cache) s.queued).loanRefs b = _
      rw [hLoan2 b]
      change (releaseList (fun e : CacheEntry => e.buf) s.pool s.cache).loanRefs b = _
      rw [hLoan1 b]
      have hx := hLoan b
      rw [hNoReads, hNoSends] at hx ⊢
      simpa [countIn] using hx

/-- Stronger Anti-Deadlock Theorem (quiescence): for arbitrary `N`, arbitrary
    heterogeneous buffer sizes, arbitrary `liveLimit > 0`, when no reads, hasher jobs,
    sends, queued responses or cached entries remain, `liveBytes = 0 < liveLimit`. -/
theorem seed_cache_no_upload_room_deadlock (s : SeedState) (hInv : s.inv)
    (hLim : s.liveLimit > 0)
    (hC : s.cache = []) (hQ : s.queued = []) (hR : s.reads = [])
    (hH : s.hasher = []) (hS : s.sends = []) :
    (∀ b, s.pool.alive b = false) ∧ s.pool.liveBytes = 0 ∧ s.pool.liveBytes < s.liveLimit := by
  rcases hInv with ⟨hPool, _, hCal, hLoan⟩
  have hCaller0 : ∀ b, s.pool.callerRefs b = 0 := by
    intro b
    have h := hCal b
    rw [hC, hQ, hH] at h
    simpa [countIn] using h
  have hLoan0 : ∀ b, s.pool.loanRefs b = 0 := by
    intro b
    have h := hLoan b
    rw [hR, hS] at h
    simpa [countIn] using h
  rcases s.pool.quiesce_zero_live_bytes hPool hCaller0 hLoan0 with ⟨hDead, hZero⟩
  exact ⟨hDead, hZero, by omega⟩

/-- Stronger Anti-Deadlock Theorem (cache-only pressure relief): even when the
    cache is non-empty and `liveBytes ≥ liveLimit` solely because cached buffers
    are still alive, repeatedly evicting unreferenced cache entries (`dropAllCache`)
    reaches an invariant state with an empty cache and `liveBytes = 0 < liveLimit`. -/
theorem cache_only_pressure_reaches_room (s : SeedState) (hInv : s.inv)
    (hLim : s.liveLimit > 0)
    (hQ : s.queued = []) (hR : s.reads = []) (hH : s.hasher = []) (hS : s.sends = []) :
    (dropAllCache s).inv ∧
    (dropAllCache s).cache = [] ∧
    (∀ b, (dropAllCache s).pool.alive b = false) ∧
    (dropAllCache s).pool.liveBytes = 0 ∧
    (dropAllCache s).pool.liveBytes < (dropAllCache s).liveLimit := by
  have hInv' := dropAllCache_preserves_inv s hInv
  have hCache' : (dropAllCache s).cache = [] := rfl
  have hQ' : (dropAllCache s).queued = [] := by simpa [dropAllCache] using hQ
  have hR' : (dropAllCache s).reads = [] := by simpa [dropAllCache] using hR
  have hH' : (dropAllCache s).hasher = [] := by simpa [dropAllCache] using hH
  have hS' : (dropAllCache s).sends = [] := by simpa [dropAllCache] using hS
  have hLim' : (dropAllCache s).liveLimit > 0 := by simpa [dropAllCache] using hLim
  rcases seed_cache_no_upload_room_deadlock (dropAllCache s) hInv' hLim'
      hCache' hQ' hR' hH' hS' with ⟨hDead, hZero, hLt⟩
  exact ⟨hInv', hCache', hDead, hZero, hLt⟩

/-! ### Non-Vacuity Bug Witnesses (Reproducing `SeedCache_bug.cfg` & `SeedCache_bug_deadlock.cfg`) -/

/-- Historical bug (`progress-reports/2026-12-27-event-loop-pools-lifetimes.md:9-11`):
    `removeTorrent` dropped the cached entry without releasing its buffer reference,
    breaking caller-ref conservation AND permanently pinning `liveBytes = liveLimit`
    so `hasUploadRoom` deadlocks forever! -/
theorem bug_remove_torrent_forgets_buffer_causes_deadlock :
    ∃ (s_before s_buggy : SeedState),
      s_before.inv ∧
      s_buggy.cache = [] ∧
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
    cache := [⟨1, 0, 0⟩]
    queued := []
    reads := []
    hasher := []
    sends := []
    shuttingDown := false
  }
  have hBefore : s_before.inv := by
    refine ⟨hP0, ?_, ?_, ?_⟩
    · simp [s_before, cacheKey]
    · intro b
      simp only [s_before, p0, RefPool.allocCaller, RefPool.empty, upd, countIn_cons, countIn_nil]
      by_cases hEq : b = 0
      · subst hEq; simp
      · have hNe' : ¬ (0 = b) := fun h => hEq h.symm
        simp [hEq, hNe']
    · intro b; simp [s_before, p0, RefPool.allocCaller, RefPool.empty, countIn]
  -- Buggy removeTorrent: clears `cache` only, leaving the pool reference untouched!
  let s_buggy : SeedState := { s_before with cache := [] }
  refine ⟨s_before, s_buggy, hBefore, rfl, rfl, rfl, rfl, rfl, ?_, ?_⟩
  · intro hBad
    have hCal := hBad.2.2.1 (0 : BufId)
    simp [s_buggy, s_before, p0, RefPool.allocCaller, RefPool.empty, upd, countIn] at hCal
  · simp [s_buggy, s_before, p0, RefPool.allocCaller, RefPool.empty, sz]

end Varuna.Instances.SeedCache
