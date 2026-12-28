-- @provenance: commit=c932d447 files=[src/torrent/layout.zig, src/torrent/file_priority.zig] symbols=[Layout, mapPiece, firstFile, pieceInFile, buildPieceMask]

/-!
# Torrent Piece-to-File Layout Bijection, Binary Search & Selective-Download Mask

Pure stdlib Lean 4 proofs for Varuna's v1/hybrid piece layout and file-priority mask:
- `src/torrent/layout.zig`: `Layout`, `firstFile` binary search, `mapPiece` multi-span
  mapping (with 0-length files and BEP 47 padding gaps), and `pieceInFile` inverse.
- `src/torrent/file_priority.zig`: `buildPieceMask` selective-download completeness
  and tightness across boundary pieces.
-/

namespace Varuna.Layout

/-! ## Section 1: File Table & Valid v1/Hybrid `Layout` Model (`layout.zig:6-90`) -/

/-- A file entry in a v1/hybrid torrent (`Layout.File`, `layout.zig:28-36`). -/
structure FileEntry where
  offset : Nat
  length : Nat
  deriving DecidableEq, Repr

/-- Exclusive byte end offset of a file (`file.torrent_offset + file.length`). -/
def FileEntry.endOff (f : FileEntry) : Nat := f.offset + f.length

/-- First piece index overlapping `f` (`layout.zig:292`). -/
def FileEntry.firstPiece (pieceLength : Nat) (f : FileEntry) : Nat :=
  f.offset / pieceLength

/-- Exclusive end piece index of `f` (`layout.zig:293-296`). -/
def FileEntry.endPieceExcl (pieceLength : Nat) (f : FileEntry) : Nat :=
  if f.length = 0 then f.offset / pieceLength
  else (f.offset + f.length + pieceLength - 1) / pieceLength

/-- A v1/hybrid torrent layout (`Layout`, `layout.zig:6-27`). -/
structure Layout where
  pieceLength : Nat
  totalSize : Nat
  files : List FileEntry
  deriving DecidableEq, Repr

/-- Number of pieces (`computePieceCount`, `layout.zig:362-368`). -/
def Layout.pieceCount (lay : Layout) : Nat :=
  (lay.totalSize + lay.pieceLength - 1) / lay.pieceLength

/-- Byte size of piece `p` (`Layout.pieceSize`, `layout.zig:57-72`). -/
def Layout.pieceSize (lay : Layout) (p : Nat) : Nat :=
  if p + 1 < lay.pieceCount then lay.pieceLength
  else lay.totalSize - p * lay.pieceLength

/-- Well-formedness of a v1/hybrid `Layout`: positive `pieceLength` and `totalSize`,
    files sorted and non-overlapping (allowing 0-length files and BEP 47 padding gaps),
    and all files contained within `[0, totalSize]`. -/
structure Layout.Valid (lay : Layout) : Prop where
  pieceLength_pos : 0 < lay.pieceLength
  totalSize_pos : 0 < lay.totalSize
  nonOverlapping : ∀ i j (hi : i < lay.files.length) (hj : j < lay.files.length),
    i < j → lay.files[i].endOff ≤ lay.files[j].offset
  withinTotal : ∀ i (hi : i < lay.files.length),
    lay.files[i].endOff ≤ lay.totalSize

/-- Monotonicity of file end offsets (including 0-length files and padding gaps). -/
theorem Layout.Valid.endOff_mono {lay : Layout} (hval : lay.Valid)
    {i j : Nat} (hi : i < lay.files.length) (hj : j < lay.files.length) (hij : i ≤ j) :
    lay.files[i].endOff ≤ lay.files[j].endOff := by
  by_cases heq : i = j
  · subst heq; exact Nat.le_refl _
  · have hlt : i < j := by omega
    have hno := hval.nonOverlapping i j hi hj hlt
    unfold FileEntry.endOff at hno ⊢
    omega

/-- Monotonicity of file start offsets. -/
theorem Layout.Valid.offset_mono {lay : Layout} (hval : lay.Valid)
    {i j : Nat} (hi : i < lay.files.length) (hj : j < lay.files.length) (hij : i ≤ j) :
    lay.files[i].offset ≤ lay.files[j].offset := by
  by_cases heq : i = j
  · subst heq; exact Nat.le_refl _
  · have hlt : i < j := by omega
    have hno := hval.nonOverlapping i j hi hj hlt
    unfold FileEntry.endOff at hno
    omega

theorem Layout.Valid.pieceCount_pos {lay : Layout} (hval : lay.Valid) :
    0 < lay.pieceCount := by
  unfold Layout.pieceCount
  have h1 := hval.pieceLength_pos
  have h2 := hval.totalSize_pos
  exact Nat.div_pos (by omega) h1

theorem Layout.Valid.pieceStart_lt_totalSize {lay : Layout} (hval : lay.Valid)
    {p : Nat} (hp : p < lay.pieceCount) :
    p * lay.pieceLength < lay.totalSize := by
  unfold Layout.pieceCount at hp
  have hL := hval.pieceLength_pos
  have hle : p + 1 ≤ (lay.totalSize + lay.pieceLength - 1) / lay.pieceLength := hp
  have hmul : (p + 1) * lay.pieceLength ≤ lay.totalSize + lay.pieceLength - 1 := by
    calc (p + 1) * lay.pieceLength
        ≤ ((lay.totalSize + lay.pieceLength - 1) / lay.pieceLength) * lay.pieceLength :=
          Nat.mul_le_mul_right lay.pieceLength hle
      _ ≤ lay.totalSize + lay.pieceLength - 1 := Nat.div_mul_le_self _ _
  rw [Nat.add_mul, Nat.one_mul] at hmul
  omega

theorem Layout.Valid.totalSize_le_pieceCount_mul {lay : Layout} (hval : lay.Valid) :
    lay.totalSize ≤ lay.pieceCount * lay.pieceLength := by
  unfold Layout.pieceCount
  have hL := hval.pieceLength_pos
  have hmod := Nat.mod_lt (lay.totalSize + lay.pieceLength - 1) hL
  have hdiv := Nat.div_add_mod (lay.totalSize + lay.pieceLength - 1) lay.pieceLength
  rw [Nat.mul_comm] at hdiv
  omega

theorem Layout.Valid.pieceSize_pos {lay : Layout} (hval : lay.Valid)
    {p : Nat} (hp : p < lay.pieceCount) :
    0 < lay.pieceSize p := by
  unfold Layout.pieceSize
  split
  · exact hval.pieceLength_pos
  · have := hval.pieceStart_lt_totalSize hp
    omega

theorem Layout.Valid.pieceSize_le {lay : Layout} (hval : lay.Valid)
    {p : Nat} (hp : p < lay.pieceCount) :
    lay.pieceSize p ≤ lay.pieceLength := by
  unfold Layout.pieceSize
  split
  · exact Nat.le_refl _
  · rename_i hlast
    have hpeq : p + 1 = lay.pieceCount := by omega
    have htot := hval.totalSize_le_pieceCount_mul
    rw [← hpeq, Nat.add_mul, Nat.one_mul] at htot
    omega

theorem Layout.Valid.pieceEnd_eq {lay : Layout} (hval : lay.Valid)
    {p : Nat} (hp : p < lay.pieceCount) :
    p * lay.pieceLength + lay.pieceSize p = min ((p + 1) * lay.pieceLength) lay.totalSize := by
  unfold Layout.pieceSize
  split
  · rename_i hnotlast
    have hle : (p + 1) * lay.pieceLength ≤ lay.totalSize := by
      have hp1 : p + 1 < lay.pieceCount := hnotlast
      have := hval.pieceStart_lt_totalSize hp1
      omega
    rw [Nat.min_eq_left hle, Nat.add_mul, Nat.one_mul]
  · rename_i hlast
    have hpeq : p + 1 = lay.pieceCount := by omega
    have htot := hval.totalSize_le_pieceCount_mul
    rw [← hpeq] at htot
    have hlt := hval.pieceStart_lt_totalSize hp
    rw [Nat.min_eq_right htot]
    omega

/-! ## Section 2: `firstFile` Binary Search Exactness (`layout.zig:132-146`) -/

/-- Binary search loop mirroring `Layout.firstFile` (`layout.zig:134-145`). -/
def firstFileLoop (files : List FileEntry) (byteOffset : Nat) (lo hi : Nat) : Nat :=
  if h : lo < hi then
    let mid := lo + (hi - lo) / 2
    if (files.getD mid ⟨0, 0⟩).endOff ≤ byteOffset then
      firstFileLoop files byteOffset (mid + 1) hi
    else
      firstFileLoop files byteOffset lo mid
  else
    lo
termination_by hi - lo

/-- `firstFile` for a byte offset (`layout.zig:132-146`). -/
def firstFileAtByte (files : List FileEntry) (byteOffset : Nat) : Nat :=
  firstFileLoop files byteOffset 0 files.length

/-- `Layout.firstFile(piece_index)` (`layout.zig:132-146`). -/
def Layout.firstFile (lay : Layout) (pieceIdx : Nat) : Nat :=
  firstFileAtByte lay.files (pieceIdx * lay.pieceLength)

/-- Inductive loop invariant for `firstFileLoop`. -/
theorem firstFileLoop_spec (files : List FileEntry) (byteOffset : Nat)
    (hmono : ∀ i j (hi : i < files.length) (hj : j < files.length),
      i ≤ j → files[i].endOff ≤ files[j].endOff)
    (lo hi : Nat)
    (hle : lo ≤ hi) (hhi : hi ≤ files.length)
    (hlo_inv : ∀ i (hi' : i < files.length), i < lo → files[i].endOff ≤ byteOffset)
    (hhi_inv : ∀ i (hi' : i < files.length), hi ≤ i → byteOffset < files[i].endOff) :
    let r := firstFileLoop files byteOffset lo hi
    r ≤ files.length ∧
    (∀ i (hi' : i < files.length), i < r → files[i].endOff ≤ byteOffset) ∧
    (∀ i (hi' : i < files.length), r ≤ i → byteOffset < files[i].endOff) := by
  unfold firstFileLoop
  split
  · rename_i hlt
    dsimp only
    let mid := lo + (hi - lo) / 2
    have hmid_lo : lo ≤ mid := by omega
    have hmid_hi : mid < hi := by omega
    have hmid_len : mid < files.length := by omega
    have hget : files.getD mid ⟨0, 0⟩ = files[mid]'hmid_len := by
      simp [List.getD_eq_getElem?_getD, List.getElem?_eq_getElem hmid_len]
    split
    · rename_i hbefore
      rw [hget] at hbefore
      apply firstFileLoop_spec files byteOffset hmono (mid + 1) hi (by omega) hhi
      · intro i hi' hilt
        have hm := hmono i mid hi' hmid_len (by omega)
        omega
      · exact hhi_inv
    · rename_i hafter
      rw [hget] at hafter
      apply firstFileLoop_spec files byteOffset hmono lo mid hmid_lo (by omega)
      · exact hlo_inv
      · intro i hi' hige
        have hm := hmono mid i hmid_len hi' hige
        omega
  · rename_i hge
    have heq : lo = hi := by omega
    subst heq
    exact ⟨hhi, hlo_inv, hhi_inv⟩
termination_by hi - lo

/-- **Theorem (b) `firstFile` Binary Search Exactness**: For ANY valid layout and
    ANY `byteOffset`, `firstFileAtByte` returns the EXACT minimum file index `r`
    whose `endOff > byteOffset` (or `files.length` if every file ends at or before
    `byteOffset`). -/
theorem firstFileAtByte_exact {lay : Layout} (hval : lay.Valid) (byteOffset : Nat) :
    let r := firstFileAtByte lay.files byteOffset
    r ≤ lay.files.length ∧
    (∀ i (hi : i < lay.files.length), i < r → lay.files[i].endOff ≤ byteOffset) ∧
    (∀ i (hi : i < lay.files.length), r ≤ i → byteOffset < lay.files[i].endOff) := by
  exact firstFileLoop_spec lay.files byteOffset
    (fun i j hi hj hij => hval.endOff_mono hi hj hij)
    0 lay.files.length (Nat.zero_le _) (Nat.le_refl _)
    (fun _ _ h => by omega)
    (fun _ hi h => by omega)

/-- Corollary for `Layout.firstFile`: exact threshold at `pieceIdx * pieceLength`,
    and uniqueness of the returned index. -/
theorem firstFile_exact {lay : Layout} (hval : lay.Valid) (pieceIdx : Nat) :
    let r := lay.firstFile pieceIdx
    let start := pieceIdx * lay.pieceLength
    r ≤ lay.files.length ∧
    (∀ i (hi : i < lay.files.length), i < r ↔ lay.files[i].endOff ≤ start) := by
  obtain ⟨hr_le, hlt, hge⟩ := firstFileAtByte_exact hval (pieceIdx * lay.pieceLength)
  refine ⟨hr_le, fun i hi => ⟨fun h => hlt i hi h, fun h => ?_⟩⟩
  match Nat.lt_or_ge i (lay.firstFile pieceIdx) with
  | Or.inl hlt' => exact hlt'
  | Or.inr hge' =>
      have := hge i hi hge'
      omega

/-! ## Section 3: `mapPiece`, Multi-Span Disjointness & Bijection (`layout.zig:168-231`) -/

/-- A piece-to-file byte span (`Layout.Span`, `layout.zig:38-44`). -/
structure Span where
  fileIndex : Nat
  fileOffset : Nat
  pieceOffset : Nat
  torrentOffset : Nat
  length : Nat
  deriving DecidableEq, Repr

/-- Exact overlap span of file `idx` with piece interval `[pieceStart, pieceEnd)`. -/
def makeOverlapSpan (files : List FileEntry) (pieceStart pieceEnd idx : Nat) : Span :=
  let file := files.getD idx ⟨0, 0⟩
  let overlapStart := max pieceStart file.offset
  let overlapEnd := min pieceEnd file.endOff
  { fileIndex := idx
    fileOffset := overlapStart - file.offset
    pieceOffset := overlapStart - pieceStart
    torrentOffset := overlapStart
    length := overlapEnd - overlapStart }

/-- Scanning loop mirroring `Layout.mapPieceV1` (`layout.zig:183-203`). -/
def mapPieceLoop (files : List FileEntry) (pieceStart pieceEnd idx : Nat) : List Span :=
  if h : idx < files.length then
    let file := files[idx]
    if file.offset ≥ pieceEnd then
      []
    else if file.length = 0 then
      mapPieceLoop files pieceStart pieceEnd (idx + 1)
    else
      let overlapStart := max pieceStart file.offset
      let overlapEnd := min pieceEnd file.endOff
      if overlapStart ≥ overlapEnd then
        mapPieceLoop files pieceStart pieceEnd (idx + 1)
      else
        let span : Span := {
          fileIndex := idx
          fileOffset := overlapStart - file.offset
          pieceOffset := overlapStart - pieceStart
          torrentOffset := overlapStart
          length := overlapEnd - overlapStart
        }
        span :: mapPieceLoop files pieceStart pieceEnd (idx + 1)
  else
    []
termination_by files.length - idx

/-- `Layout.mapPiece` for v1/hybrid layouts (`layout.zig:176-206`). -/
def Layout.mapPiece (lay : Layout) (pieceIdx : Nat) : List Span :=
  let pieceStart := pieceIdx * lay.pieceLength
  let pieceEnd := pieceStart + lay.pieceSize pieceIdx
  mapPieceLoop lay.files pieceStart pieceEnd (lay.firstFile pieceIdx)

/-- `Layout.pieceInFile` for v1/hybrid layouts (`layout.zig:225-231`). -/
def Layout.pieceInFile (lay : Layout) (file : FileEntry) (pieceIdx : Nat) : Nat × Nat :=
  let start := pieceIdx * lay.pieceLength
  (start - file.offset, min (start + lay.pieceLength - file.offset) file.length)

/-- Forward coordinate map `(fileIndex, fileOffset) ↦ (pieceIndex, pieceOffset)`. -/
def Layout.fileByteToPiece (lay : Layout) (fileIdx fileOff : Nat) : Nat × Nat :=
  let g := (lay.files.getD fileIdx ⟨0, 0⟩).offset + fileOff
  (g / lay.pieceLength, g % lay.pieceLength)

/-- Predicate stating that file `i` genuinely overlaps `[pieceStart, pieceEnd)`. -/
def fileOverlaps (f : FileEntry) (pieceStart pieceEnd : Nat) : Prop :=
  0 < f.length ∧ max pieceStart f.offset < min pieceEnd f.endOff

/-- Exact membership characterization of `mapPieceLoop`. -/
theorem mem_mapPieceLoop_iff {lay : Layout} (hval : lay.Valid)
    (pieceStart pieceEnd : Nat) :
    ∀ (idx : Nat) (s : Span),
      s ∈ mapPieceLoop lay.files pieceStart pieceEnd idx ↔
        ∃ (i : Nat) (hi : i < lay.files.length),
          idx ≤ i ∧
          fileOverlaps (lay.files[i]'hi) pieceStart pieceEnd ∧
          s = makeOverlapSpan lay.files pieceStart pieceEnd i := by
  intro idx s
  unfold mapPieceLoop
  split
  · rename_i hidx
    dsimp only
    split
    · rename_i hbreak
      simp only [List.not_mem_nil, false_iff]
      rintro ⟨i, hi, hle, ⟨_, hov⟩, _⟩
      have hmono := hval.offset_mono hidx hi hle
      omega
    · rename_i hnobreak
      split
      · rename_i hzero
        rw [mem_mapPieceLoop_iff hval pieceStart pieceEnd (idx + 1) s]
        constructor
        · rintro ⟨i, hi, hle, hov, hs⟩
          exact ⟨i, hi, by omega, hov, hs⟩
        · rintro ⟨i, hi, hle, hov, hs⟩
          have hne : i ≠ idx := by
            intro heq; subst heq; exact Nat.ne_of_gt hov.1 hzero
          exact ⟨i, hi, by omega, hov, hs⟩
      · rename_i hnonzero
        split
        · rename_i hnoov
          rw [mem_mapPieceLoop_iff hval pieceStart pieceEnd (idx + 1) s]
          constructor
          · rintro ⟨i, hi, hle, hov, hs⟩
            exact ⟨i, hi, by omega, hov, hs⟩
          · rintro ⟨i, hi, hle, hov, hs⟩
            have hne : i ≠ idx := by
              intro heq; subst heq; exact Nat.not_lt_of_ge hnoov hov.2
            exact ⟨i, hi, by omega, hov, hs⟩
        · rename_i hov_idx
          simp only [List.mem_cons]
          rw [mem_mapPieceLoop_iff hval pieceStart pieceEnd (idx + 1) s]
          have hmk : makeOverlapSpan lay.files pieceStart pieceEnd idx =
              { fileIndex := idx
                fileOffset := max pieceStart lay.files[idx].offset - lay.files[idx].offset
                pieceOffset := max pieceStart lay.files[idx].offset - pieceStart
                torrentOffset := max pieceStart lay.files[idx].offset
                length := min pieceEnd lay.files[idx].endOff - max pieceStart lay.files[idx].offset } := by
            unfold makeOverlapSpan
            have hget : lay.files.getD idx ⟨0, 0⟩ = lay.files[idx]'hidx := by
              simp [List.getD_eq_getElem?_getD, List.getElem?_eq_getElem hidx]
            rw [hget]
          constructor
          · rintro (rfl | ⟨i, hi, hle, hov, hs⟩)
            · exact ⟨idx, hidx, Nat.le_refl _, ⟨by omega, by omega⟩, hmk.symm⟩
            · exact ⟨i, hi, by omega, hov, hs⟩
          · rintro ⟨i, hi, hle, hov, hs⟩
            by_cases heq : i = idx
            · subst heq
              left; rw [hs, hmk]
            · right; exact ⟨i, hi, by omega, hov, hs⟩
  · rename_i hout
    simp only [List.not_mem_nil, false_iff]
    rintro ⟨i, hi, hle, _, _⟩
    omega
termination_by idx => lay.files.length - idx

/-- Exact characterization of `Layout.mapPiece`: a span is returned iff its file
    has positive length and genuinely overlaps `[pieceStart, pieceEnd)`. -/
theorem mem_mapPiece_iff {lay : Layout} (hval : lay.Valid) (p : Nat) (s : Span) :
    s ∈ lay.mapPiece p ↔
      ∃ (i : Nat) (hi : i < lay.files.length),
        fileOverlaps (lay.files[i]'hi) (p * lay.pieceLength) (p * lay.pieceLength + lay.pieceSize p) ∧
        s = makeOverlapSpan lay.files (p * lay.pieceLength) (p * lay.pieceLength + lay.pieceSize p) i := by
  dsimp only [Layout.mapPiece]
  rw [mem_mapPieceLoop_iff hval]
  obtain ⟨_, hthresh⟩ := firstFile_exact hval p
  constructor
  · rintro ⟨i, hi, _, hov, hs⟩
    exact ⟨i, hi, hov, hs⟩
  · rintro ⟨i, hi, hov, hs⟩
    have hge : lay.firstFile p ≤ i := by
      match Nat.lt_or_ge i (lay.firstFile p) with
      | Or.inr h => exact h
      | Or.inl hlt =>
          have hend : lay.files[i].endOff ≤ p * lay.pieceLength := (hthresh i hi).mp hlt
          have := hov.2
          omega
    exact ⟨i, hi, hge, hov, hs⟩

/-- **Theorem (a.1) Span Bounds**: Every span returned by `mapPiece` is strictly
    non-empty and in-bounds of BOTH its file `[0, file.length)` AND its piece
    `[0, pieceSize p)`, with matching global torrent offset. -/
theorem mapPiece_in_bounds {lay : Layout} (hval : lay.Valid) {p : Nat}
    {s : Span} (hs : s ∈ lay.mapPiece p) :
    0 < s.length ∧
    ∃ (hi : s.fileIndex < lay.files.length),
      s.fileOffset + s.length ≤ (lay.files[s.fileIndex]'hi).length ∧
      s.pieceOffset + s.length ≤ lay.pieceSize p ∧
      s.torrentOffset = (lay.files[s.fileIndex]'hi).offset + s.fileOffset ∧
      s.torrentOffset = p * lay.pieceLength + s.pieceOffset := by
  rw [mem_mapPiece_iff hval] at hs
  obtain ⟨i, hi, ⟨_, hov⟩, rfl⟩ := hs
  unfold makeOverlapSpan
  have hget : lay.files.getD i ⟨0, 0⟩ = lay.files[i]'hi := by
    simp [List.getD_eq_getElem?_getD, List.getElem?_eq_getElem hi]
  rw [hget]
  dsimp only
  refine ⟨by omega, hi, ?_, ?_, ?_, ?_⟩
  · unfold FileEntry.endOff at hov ⊢; omega
  · omega
  · omega
  · omega

/-- Ordering invariant for `mapPieceLoop`: spans are emitted in strictly increasing
    order of `fileIndex`, with disjoint, non-overlapping torrent and piece intervals. -/
theorem mapPieceLoop_pairwise {lay : Layout} (hval : lay.Valid)
    (pieceStart pieceEnd : Nat) :
    ∀ idx : Nat,
      (mapPieceLoop lay.files pieceStart pieceEnd idx).Pairwise fun s₁ s₂ =>
        s₁.fileIndex < s₂.fileIndex ∧
        s₁.torrentOffset + s₁.length ≤ s₂.torrentOffset ∧
        s₁.pieceOffset + s₁.length ≤ s₂.pieceOffset := by
  intro idx
  unfold mapPieceLoop
  split
  · rename_i hidx
    dsimp only
    split
    · exact List.Pairwise.nil
    · split
      · exact mapPieceLoop_pairwise hval pieceStart pieceEnd (idx + 1)
      · split
        · exact mapPieceLoop_pairwise hval pieceStart pieceEnd (idx + 1)
        · rename_i hov_idx
          apply List.Pairwise.cons
          · intro s₂ hs₂
            rw [mem_mapPieceLoop_iff hval] at hs₂
            obtain ⟨j, hj, hjge, ⟨_, hov_j⟩, rfl⟩ := hs₂
            unfold makeOverlapSpan
            have hget : lay.files.getD j ⟨0, 0⟩ = lay.files[j]'hj := by
              simp [List.getD_eq_getElem?_getD, List.getElem?_eq_getElem hj]
            rw [hget]
            dsimp only
            have hlt : idx < j := by omega
            have hno := hval.nonOverlapping idx j hidx hj hlt
            refine ⟨hlt, ?_, ?_⟩ <;> omega
          · exact mapPieceLoop_pairwise hval pieceStart pieceEnd (idx + 1)
  · exact List.Pairwise.nil
termination_by idx => lay.files.length - idx

/-- **Theorem (a.2) Pairwise Disjointness**: Any two distinct spans returned by
    `mapPiece` (at indices `a < b`) belong to strictly increasing files and are
    strictly disjoint in BOTH piece-byte coordinates AND global torrent coordinates. -/
theorem mapPiece_pairwise_disjoint {lay : Layout} (hval : lay.Valid) (p : Nat) :
    (lay.mapPiece p).Pairwise fun s₁ s₂ =>
      s₁.fileIndex < s₂.fileIndex ∧
      s₁.torrentOffset + s₁.length ≤ s₂.torrentOffset ∧
      s₁.pieceOffset + s₁.length ≤ s₂.pieceOffset :=
  mapPieceLoop_pairwise hval (p * lay.pieceLength) (p * lay.pieceLength + lay.pieceSize p) (lay.firstFile p)

/-- Indexed corollary of `mapPiece_pairwise_disjoint`. -/
theorem mapPiece_spans_disjoint_getElem {lay : Layout} (hval : lay.Valid) (p : Nat)
    {a b : Nat} (ha : a < (lay.mapPiece p).length) (hb : b < (lay.mapPiece p).length)
    (hab : a < b) :
    let s₁ := (lay.mapPiece p)[a]'ha
    let s₂ := (lay.mapPiece p)[b]'hb
    s₁.fileIndex < s₂.fileIndex ∧
    s₁.torrentOffset + s₁.length ≤ s₂.torrentOffset ∧
    s₁.pieceOffset + s₁.length ≤ s₂.pieceOffset :=
  List.pairwise_iff_getElem.mp (mapPiece_pairwise_disjoint hval p) a b ha hb hab

/-- **Theorem (a.3) Forward Map Well-Formedness**: Every valid file byte `(i, off)`
    maps via `fileByteToPiece` to an in-bounds `(p, po)` with `p < pieceCount` and
    `po < pieceSize p`. -/
theorem fileByteToPiece_valid {lay : Layout} (hval : lay.Valid)
    {i off : Nat} (hi : i < lay.files.length) (hoff : off < (lay.files[i]'hi).length) :
    let (p, po) := lay.fileByteToPiece i off
    p < lay.pieceCount ∧ po < lay.pieceSize p := by
  dsimp only [Layout.fileByteToPiece]
  have hget : lay.files.getD i ⟨0, 0⟩ = lay.files[i]'hi := by
    simp [List.getD_eq_getElem?_getD, List.getElem?_eq_getElem hi]
  rw [hget]
  have hL := hval.pieceLength_pos
  have hg_lt : (lay.files[i]'hi).offset + off < lay.totalSize := by
    have hwt := hval.withinTotal i hi
    unfold FileEntry.endOff at hwt
    omega
  have hp : ((lay.files[i]'hi).offset + off) / lay.pieceLength < lay.pieceCount := by
    unfold Layout.pieceCount
    have h1 : ((lay.files[i]'hi).offset + off) / lay.pieceLength * lay.pieceLength ≤
        (lay.files[i]'hi).offset + off := Nat.div_mul_le_self _ _
    have hnum : ((lay.files[i]'hi).offset + off) / lay.pieceLength * lay.pieceLength + lay.pieceLength ≤
        lay.totalSize + lay.pieceLength - 1 := by omega
    have hle := Nat.div_le_div_right (c := lay.pieceLength) hnum
    rw [Nat.add_div_right _ hL, Nat.mul_div_cancel _ hL] at hle
    omega
  refine ⟨hp, ?_⟩
  unfold Layout.pieceSize
  split
  · exact Nat.mod_lt _ hL
  · have hdm := Nat.div_add_mod ((lay.files[i]'hi).offset + off) lay.pieceLength
    rw [Nat.mul_comm] at hdm
    omega

/-- **Theorem (a.4) Injectivity of `fileByteToPiece`**: Distinct valid file bytes
    never map to the same `(pieceIdx, pieceOff)`. -/
theorem fileByteToPiece_injective {lay : Layout} (hval : lay.Valid)
    {i₁ off₁ i₂ off₂ : Nat}
    (hi₁ : i₁ < lay.files.length) (hoff₁ : off₁ < (lay.files[i₁]'hi₁).length)
    (hi₂ : i₂ < lay.files.length) (hoff₂ : off₂ < (lay.files[i₂]'hi₂).length)
    (heq : lay.fileByteToPiece i₁ off₁ = lay.fileByteToPiece i₂ off₂) :
    i₁ = i₂ ∧ off₁ = off₂ := by
  dsimp only [Layout.fileByteToPiece] at heq
  have hget₁ : lay.files.getD i₁ ⟨0, 0⟩ = lay.files[i₁]'hi₁ := by
    simp [List.getD_eq_getElem?_getD, List.getElem?_eq_getElem hi₁]
  have hget₂ : lay.files.getD i₂ ⟨0, 0⟩ = lay.files[i₂]'hi₂ := by
    simp [List.getD_eq_getElem?_getD, List.getElem?_eq_getElem hi₂]
  rw [hget₁, hget₂] at heq
  have hdiv : ((lay.files[i₁]'hi₁).offset + off₁) / lay.pieceLength =
      ((lay.files[i₂]'hi₂).offset + off₂) / lay.pieceLength := congrArg Prod.fst heq
  have hmod : ((lay.files[i₁]'hi₁).offset + off₁) % lay.pieceLength =
      ((lay.files[i₂]'hi₂).offset + off₂) % lay.pieceLength := congrArg Prod.snd heq
  have hg : (lay.files[i₁]'hi₁).offset + off₁ = (lay.files[i₂]'hi₂).offset + off₂ := by
    have h1 := Nat.div_add_mod ((lay.files[i₁]'hi₁).offset + off₁) lay.pieceLength
    have h2 := Nat.div_add_mod ((lay.files[i₂]'hi₂).offset + off₂) lay.pieceLength
    rw [hdiv, hmod] at h1
    omega
  match Nat.lt_trichotomy i₁ i₂ with
  | Or.inl hlt =>
      have hno := hval.nonOverlapping i₁ i₂ hi₁ hi₂ hlt
      unfold FileEntry.endOff at hno; omega
  | Or.inr (Or.inl heqi) =>
      subst heqi
      exact ⟨rfl, by omega⟩
  | Or.inr (Or.inr hgt) =>
      have hno := hval.nonOverlapping i₂ i₁ hi₂ hi₁ hgt
      unfold FileEntry.endOff at hno; omega

/-- **Theorem (a.5) Total Bijection (`mapPiece` Recovers Every File Byte Uniquely)**:
    For every valid file byte `(i, off)` with `off < files[i].length`, letting
    `(p, po) := lay.fileByteToPiece i off`:
    1. `mapPiece p` contains a span `s` covering `(i, off)` at exact piece offset `po`.
    2. For ANY piece `p'` and ANY span `s' ∈ lay.mapPiece p'` covering `(i, off)`,
       necessarily `p' = p`, `s' = s`, and `s'.pieceOffset + (off - s'.fileOffset) = po`. -/
theorem mapPiece_bijection {lay : Layout} (hval : lay.Valid)
    {i off : Nat} (hi : i < lay.files.length) (hoff : off < (lay.files[i]'hi).length) :
    let (p, po) := lay.fileByteToPiece i off
    (∃ s ∈ lay.mapPiece p,
        s.fileIndex = i ∧
        s.fileOffset ≤ off ∧ off < s.fileOffset + s.length ∧
        s.pieceOffset + (off - s.fileOffset) = po) ∧
    (∀ (p' : Nat) (s' : Span),
        s' ∈ lay.mapPiece p' →
        s'.fileIndex = i →
        s'.fileOffset ≤ off → off < s'.fileOffset + s'.length →
        p' = p ∧ s'.pieceOffset + (off - s'.fileOffset) = po) := by
  have hvalid := fileByteToPiece_valid hval hi hoff
  dsimp only [Layout.fileByteToPiece] at hvalid ⊢
  have hget : lay.files.getD i ⟨0, 0⟩ = lay.files[i]'hi := by
    simp [List.getD_eq_getElem?_getD, List.getElem?_eq_getElem hi]
  rw [hget] at hvalid ⊢
  have hL := hval.pieceLength_pos
  have hdm : ((lay.files[i]'hi).offset + off) / lay.pieceLength * lay.pieceLength +
      ((lay.files[i]'hi).offset + off) % lay.pieceLength = (lay.files[i]'hi).offset + off := by
    have := Nat.div_add_mod ((lay.files[i]'hi).offset + off) lay.pieceLength
    rw [Nat.mul_comm] at this
    exact this
  have hpo_lt_size : ((lay.files[i]'hi).offset + off) % lay.pieceLength <
      lay.pieceSize (((lay.files[i]'hi).offset + off) / lay.pieceLength) := hvalid.2
  constructor
  · refine ⟨makeOverlapSpan lay.files
        (((lay.files[i]'hi).offset + off) / lay.pieceLength * lay.pieceLength)
        (((lay.files[i]'hi).offset + off) / lay.pieceLength * lay.pieceLength +
          lay.pieceSize (((lay.files[i]'hi).offset + off) / lay.pieceLength)) i,
      ?_, ?_, ?_, ?_, ?_⟩
    · rw [mem_mapPiece_iff hval]
      refine ⟨i, hi, ⟨by omega, ?_⟩, rfl⟩
      unfold FileEntry.endOff
      omega
    · simp [makeOverlapSpan]
    · unfold makeOverlapSpan; rw [hget]; dsimp only; omega
    · unfold makeOverlapSpan; rw [hget]; dsimp only [FileEntry.endOff]; omega
    · unfold makeOverlapSpan; rw [hget]; dsimp only; omega
  · intro p' s' hs' hfi hlo hhi
    obtain ⟨_, hi', _, hps, htor1, htor2⟩ := mapPiece_in_bounds hval hs'
    have hg_eq : p' * lay.pieceLength + (s'.pieceOffset + (off - s'.fileOffset)) =
        (lay.files[i]'hi).offset + off := by
      have hsame : (lay.files[s'.fileIndex]'hi').offset = (lay.files[i]'hi).offset := by
        simp [hfi]
      omega
    have hpo'_lt : s'.pieceOffset + (off - s'.fileOffset) < lay.pieceLength := by
      have hp' : p' < lay.pieceCount := by
        rw [mem_mapPiece_iff hval] at hs'
        obtain ⟨j, hj, ⟨_, hov⟩, _⟩ := hs'
        have hwt := hval.withinTotal j hj
        have hps_pos : 0 < lay.pieceSize p' := by omega
        match Nat.lt_or_ge p' lay.pieceCount with
        | Or.inl h => exact h
        | Or.inr hge =>
            unfold Layout.pieceSize at hps_pos
            have hnot : ¬(p' + 1 < lay.pieceCount) := by omega
            simp only [hnot, ↓reduceIte] at hps_pos
            have htot := hval.totalSize_le_pieceCount_mul
            have hmul : lay.pieceCount * lay.pieceLength ≤ p' * lay.pieceLength :=
              Nat.mul_le_mul_right lay.pieceLength hge
            omega
      have hle := hval.pieceSize_le hp'
      omega
    have hp'_eq : p' = ((lay.files[i]'hi).offset + off) / lay.pieceLength := by
      rw [← hg_eq, Nat.mul_comm, Nat.mul_add_div hL, Nat.div_eq_of_lt hpo'_lt, Nat.add_zero]
    have hpo'_eq : s'.pieceOffset + (off - s'.fileOffset) =
        ((lay.files[i]'hi).offset + off) % lay.pieceLength := by
      rw [← hg_eq, Nat.mul_comm, Nat.mul_add_mod, Nat.mod_eq_of_lt hpo'_lt]
    exact ⟨hp'_eq, hpo'_eq⟩

/-- **Theorem (a.6) `pieceInFile` Exact Inverse**: For ANY piece `p < lay.pieceCount`
    (including a short last piece!) and ANY span `s ∈ lay.mapPiece p`,
    `lay.pieceInFile lay.files[s.fileIndex] p` returns the EXACT `(s.fileOffset, s.fileOffset + s.length)`
    interval of `s`! -/
theorem pieceInFile_eq_span {lay : Layout} (hval : lay.Valid)
    {p : Nat} (hp : p < lay.pieceCount)
    {s : Span} (hs : s ∈ lay.mapPiece p) :
    ∃ (hi : s.fileIndex < lay.files.length),
      lay.pieceInFile (lay.files[s.fileIndex]'hi) p = (s.fileOffset, s.fileOffset + s.length) := by
  rw [mem_mapPiece_iff hval] at hs
  obtain ⟨i, hi, ⟨_, hov⟩, rfl⟩ := hs
  unfold makeOverlapSpan Layout.pieceInFile
  have hget : lay.files.getD i ⟨0, 0⟩ = lay.files[i]'hi := by
    simp [List.getD_eq_getElem?_getD, List.getElem?_eq_getElem hi]
  rw [hget]
  dsimp only
  refine ⟨hi, ?_⟩
  have hpend := hval.pieceEnd_eq hp
  have hwt := hval.withinTotal i hi
  unfold FileEntry.endOff at hov hwt ⊢
  rw [hpend] at hov ⊢
  have hadd : (p + 1) * lay.pieceLength = p * lay.pieceLength + lay.pieceLength := by
    rw [Nat.add_mul, Nat.one_mul]
  rw [hadd] at hov ⊢
  apply Prod.ext <;> omega

/-! ## Section 4: Selective-Download Boundary-Piece Completeness (`file_priority.zig`) -/

/-- File download priority (`FilePriority`, `file_priority.zig:5-9`). -/
inductive FilePriority where
  | normal
  | high
  | doNotDownload
  deriving DecidableEq, Repr

/-- Piece-wanted bitfield built from per-file priorities (`buildPieceMask`, `file_priority.zig:16-38`). -/
def buildPieceMask (lay : Layout) (priorities : List FilePriority) (p : Nat) : Bool :=
  decide (p < lay.pieceCount) &&
  (List.range lay.files.length).any fun i =>
    let f := lay.files.getD i ⟨0, 0⟩
    let prio := priorities.getD i .doNotDownload
    decide (0 < f.length) &&
    decide (prio ≠ .doNotDownload) &&
    decide (f.firstPiece lay.pieceLength ≤ p) &&
    decide (p < f.endPieceExcl lay.pieceLength)

/-- Exact arithmetic equivalence: for a positive-length file within `totalSize` and
    `p < pieceCount`, piece `p` overlaps `f` iff `f.firstPiece ≤ p < f.endPieceExcl`. -/
theorem fileOverlaps_iff_pieceRange {lay : Layout} (hval : lay.Valid)
    {i p : Nat} (hi : i < lay.files.length) (hp : p < lay.pieceCount) :
    let f := lay.files[i]'hi
    fileOverlaps f (p * lay.pieceLength) (p * lay.pieceLength + lay.pieceSize p) ↔
      0 < f.length ∧ f.firstPiece lay.pieceLength ≤ p ∧ p < f.endPieceExcl lay.pieceLength := by
  dsimp only [fileOverlaps, FileEntry.firstPiece, FileEntry.endPieceExcl, FileEntry.endOff]
  have hL := hval.pieceLength_pos
  have hpend := hval.pieceEnd_eq hp
  have hwt := hval.withinTotal i hi
  unfold FileEntry.endOff at hwt
  rw [hpend]
  have hadd : (p + 1) * lay.pieceLength = p * lay.pieceLength + lay.pieceLength := by
    rw [Nat.add_mul, Nat.one_mul]
  constructor
  · rintro ⟨hpos, hov⟩
    have hne : ¬((lay.files[i]'hi).length = 0) := by omega
    simp only [hne, ↓reduceIte]
    refine ⟨hpos, ?_, ?_⟩
    · -- offset / L ≤ p  <--  offset < (p + 1) * L
      have hlt : (lay.files[i]'hi).offset < (p + 1) * lay.pieceLength := by omega
      have := Nat.div_lt_of_lt_mul (by rw [Nat.mul_comm]; exact hlt)
      omega
    · -- p < (offset + length + L - 1) / L  <--  p * L < offset + length
      have hlt : p * lay.pieceLength < (lay.files[i]'hi).offset + (lay.files[i]'hi).length := by omega
      have hnum : p * lay.pieceLength + lay.pieceLength ≤
          (lay.files[i]'hi).offset + (lay.files[i]'hi).length + lay.pieceLength - 1 := by omega
      have hle := Nat.div_le_div_right (c := lay.pieceLength) hnum
      rw [Nat.add_div_right _ hL, Nat.mul_div_cancel _ hL] at hle
      omega
  · rintro ⟨hpos, hlo, hhi⟩
    have hne : ¬((lay.files[i]'hi).length = 0) := by omega
    simp only [hne, ↓reduceIte] at hhi
    refine ⟨hpos, ?_⟩
    have h1 : (lay.files[i]'hi).offset < (p + 1) * lay.pieceLength := by
      have hdm := Nat.div_add_mod (lay.files[i]'hi).offset lay.pieceLength
      have hmod := Nat.mod_lt (lay.files[i]'hi).offset hL
      have hmul : ((lay.files[i]'hi).offset / lay.pieceLength) * lay.pieceLength ≤ p * lay.pieceLength :=
        Nat.mul_le_mul_right lay.pieceLength hlo
      rw [Nat.mul_comm] at hdm
      rw [hadd]
      omega
    have h2 : p * lay.pieceLength < (lay.files[i]'hi).offset + (lay.files[i]'hi).length := by
      have hmul : (p + 1) * lay.pieceLength ≤
          (lay.files[i]'hi).offset + (lay.files[i]'hi).length + lay.pieceLength - 1 := by
        calc (p + 1) * lay.pieceLength
            ≤ (((lay.files[i]'hi).offset + (lay.files[i]'hi).length + lay.pieceLength - 1) / lay.pieceLength) * lay.pieceLength :=
              Nat.mul_le_mul_right lay.pieceLength hhi
          _ ≤ (lay.files[i]'hi).offset + (lay.files[i]'hi).length + lay.pieceLength - 1 :=
              Nat.div_mul_le_self _ _
      rw [hadd] at hmul
      omega
    omega

/-- **Theorem (c.1) Exact Equivalence of `buildPieceMask` and Wanted Spans**:
    For ANY valid layout, ANY priority list matching `files.length`, and ANY
    piece `p < lay.pieceCount`, `buildPieceMask lay priorities p = true` IF AND
    ONLY IF `lay.mapPiece p` contains a span belonging to a wanted file
    (`priorities[s.fileIndex] ≠ .doNotDownload`). -/
theorem buildPieceMask_iff_exists_wanted_span {lay : Layout} (hval : lay.Valid)
    (priorities : List FilePriority) (hplen : priorities.length = lay.files.length)
    {p : Nat} (hp : p < lay.pieceCount) :
    buildPieceMask lay priorities p = true ↔
      ∃ s ∈ lay.mapPiece p, ∃ (hi : s.fileIndex < lay.files.length),
        priorities[s.fileIndex]'(by omega) ≠ .doNotDownload := by
  unfold buildPieceMask
  simp only [Bool.and_eq_true, decide_eq_true_eq, hp, true_and, List.any_eq_true, List.mem_range]
  constructor
  · rintro ⟨i, hi, ⟨⟨⟨hpos, hprio⟩, hlo⟩, hhi⟩⟩
    have hgetF : lay.files.getD i ⟨0, 0⟩ = lay.files[i]'hi := by
      simp [List.getD_eq_getElem?_getD, List.getElem?_eq_getElem hi]
    have hgetP : priorities.getD i .doNotDownload = priorities[i]'(by omega) := by
      simp [List.getD_eq_getElem?_getD, List.getElem?_eq_getElem (by omega : i < priorities.length)]
    rw [hgetF] at hpos hlo hhi
    rw [hgetP] at hprio
    have hov := (fileOverlaps_iff_pieceRange hval hi hp).mpr ⟨hpos, hlo, hhi⟩
    refine ⟨makeOverlapSpan lay.files (p * lay.pieceLength) (p * lay.pieceLength + lay.pieceSize p) i,
      ?_, hi, hprio⟩
    rw [mem_mapPiece_iff hval]
    exact ⟨i, hi, hov, rfl⟩
  · rintro ⟨s, hs, _, hprio⟩
    rw [mem_mapPiece_iff hval] at hs
    obtain ⟨i, hi, hov, rfl⟩ := hs
    have hsi : (makeOverlapSpan lay.files (p * lay.pieceLength)
        (p * lay.pieceLength + lay.pieceSize p) i).fileIndex = i := rfl
    simp only [hsi] at hprio
    obtain ⟨hpos, hlo, hhi⟩ := (fileOverlaps_iff_pieceRange hval hi hp).mp hov
    refine ⟨i, hi, ?_⟩
    have hgetF : lay.files.getD i ⟨0, 0⟩ = lay.files[i]'hi := by
      simp [List.getD_eq_getElem?_getD, List.getElem?_eq_getElem hi]
    have hgetP : priorities.getD i .doNotDownload = priorities[i]'(by omega) := by
      simp [List.getD_eq_getElem?_getD, List.getElem?_eq_getElem (by omega : i < priorities.length)]
    rw [hgetF, hgetP]
    exact ⟨⟨⟨hpos, hprio⟩, hlo⟩, hhi⟩

/-- **Theorem (c.2) Selective-Download Completeness**: Every byte `(i, off)` of
    every wanted file (`priorities[i] ≠ .doNotDownload`) belongs to a piece marked
    `true` by `buildPieceMask` (including boundary pieces shared with skipped files). -/
theorem buildPieceMask_complete {lay : Layout} (hval : lay.Valid)
    (priorities : List FilePriority) (hplen : priorities.length = lay.files.length)
    {i off : Nat} (hi : i < lay.files.length) (hoff : off < (lay.files[i]'hi).length)
    (hwanted : priorities[i]'(by omega) ≠ .doNotDownload) :
    buildPieceMask lay priorities (lay.fileByteToPiece i off).1 = true := by
  have hp : (lay.fileByteToPiece i off).1 < lay.pieceCount :=
    (fileByteToPiece_valid hval hi hoff).1
  rw [buildPieceMask_iff_exists_wanted_span hval priorities hplen hp]
  obtain ⟨⟨s, hs, hfi, _, _, _⟩, _⟩ := mapPiece_bijection hval hi hoff
  refine ⟨s, hs, by rw [hfi]; exact hi, ?_⟩
  simpa [hfi] using hwanted

/-- **Theorem (c.3) Selective-Download Soundness (Disjoint Pieces Not Wanted)**:
    If every span in `lay.mapPiece p` belongs to a skipped file (including pure
    BEP 47 padding pieces with `mapPiece p = []`), then `buildPieceMask` marks
    piece `p` as `false`. -/
theorem buildPieceMask_disjoint_false {lay : Layout} (hval : lay.Valid)
    (priorities : List FilePriority) (hplen : priorities.length = lay.files.length)
    {p : Nat} (hp : p < lay.pieceCount)
    (hdisj : ∀ s ∈ lay.mapPiece p, ∀ (hi : s.fileIndex < lay.files.length),
      priorities[s.fileIndex]'(by omega) = .doNotDownload) :
    buildPieceMask lay priorities p = false := by
  cases h : buildPieceMask lay priorities p with
  | false => rfl
  | true =>
      obtain ⟨s, hs, hi, hne⟩ := (buildPieceMask_iff_exists_wanted_span hval priorities hplen hp).mp h
      exact absurd (hdisj s hs hi) hne

/-! ## Section 5: Non-Vacuity Bug Witness Theorems -/

/-- Buggy end-piece calculation that forgets `+ pieceLength - 1` (uses floor
    `file_end / piece_length` instead of ceil `(file_end + piece_length - 1) / piece_length`). -/
def buggyBuildPieceMaskNoCeil (lay : Layout) (priorities : List FilePriority) (p : Nat) : Bool :=
  decide (p < lay.pieceCount) &&
  (List.range lay.files.length).any fun i =>
    let f := lay.files.getD i ⟨0, 0⟩
    let prio := priorities.getD i .doNotDownload
    decide (0 < f.length) &&
    decide (prio ≠ .doNotDownload) &&
    decide (f.offset / lay.pieceLength ≤ p) &&
    decide (p < f.endOff / lay.pieceLength)

/-- Buggy selective-download mask that omits boundary pieces (requires ALL files
    overlapping piece `p` to be wanted, instead of ANY overlapping file). -/
def buggyBuildPieceMaskOmitBoundary (lay : Layout) (priorities : List FilePriority) (p : Nat) : Bool :=
  decide (p < lay.pieceCount) &&
  !(lay.mapPiece p).isEmpty &&
  (lay.mapPiece p).all fun s =>
    decide (priorities.getD s.fileIndex .doNotDownload ≠ .doNotDownload)

/-- Concrete 2-file layout mirroring `file_priority.zig:87-122`:
    `file0 = [0, 3)` wanted, `file1 = [3, 10)` skipped, `pieceLength = 4`.
    Piece 0 (`[0, 4)`) is a boundary piece shared by both files. -/
def boundaryWitnessLayout : Layout :=
  { pieceLength := 4
    totalSize := 10
    files := [⟨0, 3⟩, ⟨3, 7⟩] }

def boundaryWitnessPriorities : List FilePriority :=
  [.normal, .doNotDownload]

theorem boundaryWitnessLayout_valid : boundaryWitnessLayout.Valid := by
  refine ⟨by decide, by decide, ?_, ?_⟩
  · intro i j hi hj hlt
    match i, j with
    | 0, 1 => simp [boundaryWitnessLayout, FileEntry.endOff]
    | 0, 0 => omega
    | 1, _ => simp [boundaryWitnessLayout] at hj; omega
    | _ + 2, _ => simp [boundaryWitnessLayout] at hi; omega
    | 0, _ + 2 => simp [boundaryWitnessLayout] at hj; omega
  · intro i hi
    match i with
    | 0 => simp [boundaryWitnessLayout, FileEntry.endOff]
    | 1 => simp [boundaryWitnessLayout, FileEntry.endOff]
    | _ + 2 => simp [boundaryWitnessLayout] at hi; omega

/-- **Theorem (d.1) Bug Witness — Computing End Piece Without `- 1` / Ceil**:
    On `boundaryWitnessLayout`, the fixed `buildPieceMask` marks piece 0 wanted
    (covering wanted byte `(file 0, off 0)`), whereas `buggyBuildPieceMaskNoCeil`
    marks piece 0 `false`, violating selective-download completeness! -/
theorem bug_witness_end_piece_without_ceil :
    boundaryWitnessLayout.Valid ∧
    boundaryWitnessPriorities[0] ≠ .doNotDownload ∧
    (boundaryWitnessLayout.fileByteToPiece 0 0).1 = 0 ∧
    buildPieceMask boundaryWitnessLayout boundaryWitnessPriorities 0 = true ∧
    buggyBuildPieceMaskNoCeil boundaryWitnessLayout boundaryWitnessPriorities 0 = false :=
  ⟨boundaryWitnessLayout_valid, by decide, rfl, by decide, by decide⟩

/-- **Theorem (d.2) Bug Witness — Omitting Boundary Pieces**:
    On `boundaryWitnessLayout`, piece 0 overlaps wanted `file0` and skipped `file1`.
    The fixed `buildPieceMask` marks piece 0 wanted (`true`), whereas
    `buggyBuildPieceMaskOmitBoundary` marks piece 0 `false`, dropping wanted byte `(file 0, off 0)`! -/
theorem bug_witness_omit_boundary_piece :
    boundaryWitnessLayout.Valid ∧
    boundaryWitnessPriorities[0] ≠ .doNotDownload ∧
    (boundaryWitnessLayout.fileByteToPiece 0 0).1 = 0 ∧
    buildPieceMask boundaryWitnessLayout boundaryWitnessPriorities 0 = true ∧
    buggyBuildPieceMaskOmitBoundary boundaryWitnessLayout boundaryWitnessPriorities 0 = false := by
  refine ⟨boundaryWitnessLayout_valid, by decide, rfl, by decide, ?_⟩
  unfold buggyBuildPieceMaskOmitBoundary
  have hmem : makeOverlapSpan boundaryWitnessLayout.files
      (0 * boundaryWitnessLayout.pieceLength)
      (0 * boundaryWitnessLayout.pieceLength + boundaryWitnessLayout.pieceSize 0) 1 ∈
      boundaryWitnessLayout.mapPiece 0 := by
    rw [mem_mapPiece_iff boundaryWitnessLayout_valid]
    refine ⟨1, by decide, ?_, rfl⟩
    simp [fileOverlaps, boundaryWitnessLayout, Layout.pieceSize, Layout.pieceCount, FileEntry.endOff]
  have hall_false : ((boundaryWitnessLayout.mapPiece 0).all fun s =>
      decide (boundaryWitnessPriorities.getD s.fileIndex .doNotDownload ≠ .doNotDownload)) = false := by
    cases h : (boundaryWitnessLayout.mapPiece 0).all (fun s =>
        decide (boundaryWitnessPriorities.getD s.fileIndex .doNotDownload ≠ .doNotDownload)) with
    | false => rfl
    | true =>
        rw [List.all_eq_true] at h
        have hbad := h _ hmem
        simp [makeOverlapSpan, boundaryWitnessPriorities] at hbad
  rw [hall_false]
  simp

end Varuna.Layout
