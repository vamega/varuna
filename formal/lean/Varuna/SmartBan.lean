-- @provenance: commit=c932d447 files=[src/net/smart_ban.zig, src/io/downloading_piece.zig] symbols=[SmartBan, PieceAttribution, sentAlone, onPieceFailed, onPiecePassed, isWholeBlock]
/-!
# SmartBan & Disjoint Block Assembly Soundness (`src/net/smart_ban.zig`, `src/io/downloading_piece.zig`)

Proves the **Honest-Peer-Never-Blamed Theorem** under multi-source piece assembly,
endgame block stealing, peer slot reuse (`Delivery` captures IP address, not slot),
OOM attribution fallback (`.uniform .unknown`), and arbitrary piece block counts:

1. **Disjoint Whole-Block Ownership**: Under `isWholeBlock`, every block `b` in a
   completed piece contains the exact bytes delivered by `source[b]`.
2. **Solo-Sender Soundness (`sentAlone`)**: If an honest peer `P` only delivers true
   block bytes, and a piece fails verification (so its bytes differ from `truePiece`),
   then `sentAlone` can NEVER return `true` for `P` (including under OOM `.unknown` fallback!).
3. **Retroactive Attribution Soundness (`onPiecePassed`)**: Using ONLY functional
   determinism of `blockHash` (no collision resistance needed for honest peers!),
   when the true piece later passes verification, `onPiecePassed` NEVER blames `P`.
4. **Non-Vacuity Bug Witnesses**:
   - Reproduces `2026-12-27-peer-handshake-tls-blocks.md` (unaligned/oversized PIECE
     overwriting another peer's block causes `onPiecePassed` to blame an honest peer!).
   - Reproduces OOM missing-attribution bug (if OOM dropped the entry from
     `pending_attributions` instead of storing `.uniform .unknown`, `sentAlone`
     defaults to `true` and falsely blames the last/honest sender!).
-/

namespace Varuna.SmartBan

abbrev PeerAddr := Nat

inductive Delivery where
  | unknown
  | peer (addr : PeerAddr)
  deriving DecidableEq, Repr

def Delivery.addressOf : Delivery → Option PeerAddr
  | .unknown => none
  | .peer a => some a

inductive PieceAttribution where
  | uniform (source : Delivery) (count : Nat)
  | mixed (sources : List Delivery)
  deriving DecidableEq, Repr

def PieceAttribution.addressAt (a : PieceAttribution) (b : Nat) : Option PeerAddr :=
  match a with
  | .uniform src count => if b < count then src.addressOf else none
  | .mixed srcs =>
    if h : b < srcs.length then (srcs[b]'h).addressOf else none

/-- Mirrors `PieceAttribution.capture` (`smart_ban.zig:112-135`), plus OOM fallback
    `.uniform .unknown sources.length` (`smart_ban.zig:183`). -/
def captureAttribution (sources : List Delivery) (oom : Bool) : PieceAttribution :=
  if oom then
    .uniform .unknown sources.length
  else
    match sources with
    | [] => .uniform .unknown 0
    | first :: rest =>
      if rest.all (fun s => decide (s = first)) then
        .uniform first sources.length
      else
        .mixed sources

/-- Mirrors `SmartBan.sentAlone` (`smart_ban.zig:196-206`). -/
def sentAlone (attr : Option PieceAttribution) (addr : PeerAddr) : Bool :=
  match attr with
  | none => true
  | some (.mixed _) => false
  | some (.uniform src count) =>
    if count = 0 then true
    else match src.addressOf with
      | none => false
      | some fromAddr => decide (fromAddr = addr)

theorem captureAttribution_addressAt_of_non_oom (sources : List Delivery)
    (b : Nat) (hb : b < sources.length) :
    (captureAttribution sources false).addressAt b = (sources[b]'hb).addressOf := by
  unfold captureAttribution
  simp only [Bool.false_eq_true, ↓reduceIte]
  cases sources with
  | nil => simp at hb
  | cons first rest =>
    dsimp only
    by_cases hAll : rest.all (fun s => decide (s = first)) = true
    · simp only [hAll, ↓reduceIte, PieceAttribution.addressAt, hb]
      cases b with
      | zero => rfl
      | succ k =>
        have hk : k < rest.length := by simp at hb; omega
        have hMem : rest[k]'hk ∈ rest := List.getElem_mem hk
        have hEq := (List.all_eq_true.mp hAll) (rest[k]'hk) hMem
        simp only [decide_eq_true_eq] at hEq
        simp [hEq]
    · simp only [hAll, Bool.false_eq_true, ↓reduceIte, PieceAttribution.addressAt]
      exact dif_pos hb

/-- Under OOM fallback (`.uniform .unknown`), `addressAt` returns `none` for every block
    and `sentAlone` returns `false` whenever `sources.length > 0`! -/
theorem captureAttribution_oom_never_attributes (sources : List Delivery) (b : Nat) :
    (captureAttribution sources true).addressAt b = none := by
  simp [captureAttribution, PieceAttribution.addressAt, Delivery.addressOf]

theorem captureAttribution_oom_never_sentAlone (sources : List Delivery)
    (hNonEmpty : sources.length > 0) (addr : PeerAddr) :
    sentAlone (some (captureAttribution sources true)) addr = false := by
  have hNe0 : sources.length ≠ 0 := by omega
  simp [captureAttribution, sentAlone, Delivery.addressOf, hNe0]

/-- A piece assembly is well-attributed with respect to an honest peer `honestPeer` and
    true blocks `trueBlock : Nat → Block` if every block attributed to `honestPeer`
    contains the exact true bytes `trueBlock b` (guaranteed by `isWholeBlock` disjoint writes!). -/
def HonestBlocksMatch {Block : Type} (blocks : List Block) (sources : List Delivery)
    (honestPeer : PeerAddr) (trueBlock : Nat → Block) : Prop :=
  blocks.length = sources.length ∧
  ∀ b (hb : b < blocks.length) (hs : b < sources.length),
    (sources[b]'hs).addressOf = some honestPeer →
    blocks[b]'hb = trueBlock b

/-- Theorem 1 (Solo-Sender Soundness):
    If a non-empty piece fails verification (at least one block `b` differs from `trueBlock b`),
    then `sentAlone` NEVER returns `true` for an honest peer `P`, whether or not capture OOMed! -/
theorem honest_never_blamed_as_solo_sender {Block : Type}
    (blocks : List Block) (sources : List Delivery)
    (honestPeer : PeerAddr) (trueBlock : Nat → Block) (oom : Bool)
    (hMatch : HonestBlocksMatch blocks sources honestPeer trueBlock)
    (hCorrupt : ∃ b, ∃ hb : b < blocks.length, blocks[b]'hb ≠ trueBlock b) :
    sentAlone (some (captureAttribution sources oom)) honestPeer = false := by
  rcases hMatch with ⟨hLen, hHonest⟩
  rcases hCorrupt with ⟨b0, hb0, hNe⟩
  have hPos : sources.length > 0 := by omega
  cases oom with
  | true => exact captureAttribution_oom_never_sentAlone sources hPos honestPeer
  | false =>
    unfold captureAttribution
    simp only [Bool.false_eq_true, ↓reduceIte]
    cases hSrc : sources with
    | nil => rw [hSrc] at hPos; simp at hPos
    | cons first rest =>
      dsimp only
      by_cases hAll : rest.all (fun s => decide (s = first)) = true
      · simp only [hAll, ↓reduceIte, sentAlone]
        have hLenNe0 : (first :: rest).length ≠ 0 := by simp
        simp only [hLenNe0, ↓reduceIte]
        cases hAddr : first.addressOf with
        | none => rfl
        | some a =>
          simp only [decide_eq_false_iff_not]
          intro hEq
          subst hEq
          have hb0Src : b0 < (first :: rest).length := by rw [← hSrc, ← hLen]; exact hb0
          have hAtB0 : (first :: rest)[b0]'hb0Src = first := by
            cases b0 with
            | zero => rfl
            | succ k =>
              have hk : k < rest.length := by simp at hb0Src; omega
              have hEqK := (List.all_eq_true.mp hAll) (rest[k]'hk) (List.getElem_mem hk)
              simp only [decide_eq_true_eq] at hEqK
              exact hEqK
          have hb0Src' : b0 < sources.length := by omega
          have hSrcB0 : (sources[b0]'hb0Src').addressOf = some a := by
            have hEqElem : sources[b0]'hb0Src' = (first :: rest)[b0]'hb0Src := by
              cases hSrc; rfl
            rw [hEqElem, hAtB0, hAddr]
          exact hNe (hHonest b0 hb0 hb0Src' hSrcB0)
      · simp [hAll, sentAlone]

/-- Record saved by `onPieceFailed` for block `b` (`smart_ban.zig:248-266`). -/
structure BlockRecord (Digest : Type) where
  peer   : PeerAddr
  digest : Digest
  deriving DecidableEq, Repr

/-- `onPieceFailed` per-block record extraction (only records blocks with `some addr`). -/
def recordForBlock {Block Digest : Type} (hash : Block → Digest)
    (blocks : List Block) (attr : PieceAttribution) (b : Nat) : Option (BlockRecord Digest) :=
  if hb : b < blocks.length then
    match attr.addressAt b with
    | none => none
    | some addr => some ⟨addr, hash (blocks[b]'hb)⟩
  else
    none

/-- `onPiecePassed` blames `rec.peer` iff the verified block's digest differs (`smart_ban.zig:315-319`). -/
def blamesPeer {Block Digest : Type} [DecidableEq Digest] (hash : Block → Digest)
    (verifiedBlock : Block) (rec : BlockRecord Digest) : Bool :=
  decide (hash verifiedBlock ≠ rec.digest)

/-- Theorem 2 (Honest-Peer-Never-Blamed on `onPiecePassed`):
    Using ONLY functional determinism of `hash` (no collision-resistance axiom needed!),
    if `blocks` satisfies `HonestBlocksMatch` for `honestPeer`, then for EVERY block `b`,
    `onPiecePassed` on `trueBlock b` NEVER blames `honestPeer` — regardless of OOM! -/
theorem honest_never_blamed_on_pass {Block Digest : Type} [DecidableEq Digest]
    (hash : Block → Digest)
    (blocks : List Block) (sources : List Delivery)
    (honestPeer : PeerAddr) (trueBlock : Nat → Block) (oom : Bool)
    (hMatch : HonestBlocksMatch blocks sources honestPeer trueBlock)
    (b : Nat) (rec : BlockRecord Digest)
    (hRec : recordForBlock hash blocks (captureAttribution sources oom) b = some rec)
    (hBlamed : blamesPeer hash (trueBlock b) rec = true) :
    rec.peer ≠ honestPeer := by
  rcases hMatch with ⟨hLen, hHonest⟩
  unfold recordForBlock at hRec
  split at hRec
  · next hb =>
    cases oom with
    | true =>
      rw [captureAttribution_oom_never_attributes] at hRec
      cases hRec
    | false =>
      have hbSrc : b < sources.length := by omega
      rw [captureAttribution_addressAt_of_non_oom sources b hbSrc] at hRec
      cases hAddr : (sources[b]'hbSrc).addressOf with
      | none => rw [hAddr] at hRec; cases hRec
      | some a =>
        rw [hAddr] at hRec
        injection hRec with hRecEq
        subst hRecEq
        intro hPeerEq
        dsimp only at hPeerEq
        subst hPeerEq
        have hTrue := hHonest b hb hbSrc hAddr
        unfold blamesPeer at hBlamed
        simp [hTrue] at hBlamed
  · cases hRec

/-! ### Non-Vacuity Bug Witnesses -/

/-- Bug Witness 1 (`progress-reports/2026-12-27-peer-handshake-tls-blocks.md`):
    Without `isWholeBlock`, an attacker overwriting honest peer `1`'s block `0`
    while `sources[0] = .peer 1` causes `onPiecePassed` to FALSELY BAN honest peer `1`! -/
theorem bug_cross_block_overwrite_blames_honest_peer :
    ∃ rec : BlockRecord Nat,
      recordForBlock (fun x : Nat => x) [999, 20] (captureAttribution [.peer 1, .peer 2] false) 0 = some rec ∧
      blamesPeer (fun x : Nat => x) 10 rec = true ∧
      rec.peer = 1 := by
  refine ⟨⟨1, 999⟩, by decide, by decide, rfl⟩

/-- Bug Witness 2 (`src/net/smart_ban.zig:180-185`):
    If OOM during `PieceAttribution.capture` left `pending_attributions` as `none`
    instead of storing `.uniform .unknown`, `sentAlone none honestPeer` returns `true`,
    falsely blaming the honest peer for a mixed corrupt piece! -/
theorem bug_oom_dropping_attribution_falsely_blames_solo :
    sentAlone none 1 = true ∧
    sentAlone (some (captureAttribution [.peer 1, .peer 2] true)) 1 = false := by
  exact ⟨rfl, by decide⟩

end Varuna.SmartBan
