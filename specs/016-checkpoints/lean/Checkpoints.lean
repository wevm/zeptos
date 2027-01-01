/-
A journal file returns every append that it acknowledged, in order, whatever a crash leaves after
them, and a damaged append is refused instead of dropped. `Checkpoints.tla` model-checks the syncs
and renames around the file. This file proves what its bytes decide, for every file and any checksum,
in core Lean with no library. It also bounds what checkpoints cost.

`frame` and `parse` are `writeFrame` and `parse` of `bindings/zig/host/journal.zig` for version 1, without
the header. `tests/labs/checkpoints_model_lab.zig` compares both with the Zig code.
-/

abbrev Bytes := List UInt8

/-! ## The bytes of a frame -/

/-- `n` as a little-endian u32. -/
def u32 (n : Nat) : Bytes :=
  [UInt8.ofNat n, UInt8.ofNat (n / 256), UInt8.ofNat (n / 65536), UInt8.ofNat (n / 16777216)]

/-- The u32 that starts `b`. -/
def read32 (b : Bytes) : Nat :=
  (b.getD 0 0).toNat + 256 * (b.getD 1 0).toNat + 65536 * (b.getD 2 0).toNat +
    16777216 * (b.getD 3 0).toNat

/-- One append: the length and bytes of each of its records. -/
def payload (records : List Bytes) : Bytes := records.flatMap fun r => u32 r.length ++ r

/-- The first 8 bytes of a frame, which the third field checks. -/
def head (crc : Bytes → UInt32) (p : Bytes) : Bytes := u32 p.length ++ u32 (crc p).toNat

def frame (crc : Bytes → UInt32) (records : List Bytes) : Bytes :=
  let p := payload records
  head crc p ++ (u32 (crc (head crc p)).toNat ++ p)

/-- A frame for each append. -/
def encode (crc : Bytes → UInt32) (appends : List (List Bytes)) : Bytes :=
  appends.flatMap (frame crc)

/-- A length that no frame has, which starts a seal. -/
def endless : Nat := 4294967295

/-- The seal of a file whose last frame ends `at` bytes into it. -/
def sealFor (crc : Bytes → UInt32) (at_ : Nat) : Bytes :=
  let head := u32 endless ++ u32 at_
  head ++ u32 (crc head).toNat

/-- The bytes of the header, which come before those that this file reads. -/
def header : Nat := 8

/-- The file after its header: the frames and a seal. -/
def file (crc : Bytes → UInt32) (appends : List (List Bytes)) : Bytes :=
  encode crc appends ++ sealFor crc (header + (encode crc appends).length)

/-- The records that fill `p`, or none. Each record takes 4 bytes or more, so `fuel` is the length
of `p`. -/
def split (fuel : Nat) (p : Bytes) : Option (List Bytes) :=
  match fuel with
  | 0 => if p.isEmpty then some [] else none
  | fuel + 1 =>
    if p.isEmpty then some []
    else if p.length < 4 ∨ p.length - 4 < read32 p then none
    else (split fuel (p.drop (4 + read32 p))).map (((p.drop 4).take (read32 p)) :: ·)

/-- The frame that starts `b` and the bytes after it, or none. -/
def readFrame (crc : Bytes → UInt32) (b : Bytes) : Option (List Bytes × Bytes) :=
  if b.length < 12 ∨ b.length - 12 < read32 b then none
  else if (crc (b.take 8)).toNat ≠ read32 (b.drop 8) then none
  else
    let p := (b.drop 12).take (read32 b)
    if (crc p).toNat ≠ read32 (b.drop 4) then none
    else (split p.length p).map (·, b.drop (12 + read32 b))

/-! ## Reading a file -/

/-- The frames before the first bad one, and the bytes from it on. -/
def readAll (crc : Bytes → UInt32) (fuel : Nat) (b : Bytes) : List (List Bytes) × Bytes :=
  match fuel with
  | 0 => ([], b)
  | fuel + 1 => match readFrame crc b with
    | none => ([], b)
    | some (records, rest) =>
      let (more, last) := readAll crc fuel rest
      (records :: more, last)

/-- Where a search for a valid frame after the bad one starts: a head whose checksum holds gives the
bad frame's real length. -/
def after (crc : Bytes → UInt32) (b : Bytes) : Nat :=
  if 12 ≤ b.length ∧ (crc (b.take 8)).toNat = read32 (b.drop 8) then 12 + read32 b else 1

def ones (b : UInt8) : Nat := ((List.range 8).filter fun i => b.toNat.testBit i).length

/-- `wasCheckpoint`: the first record's 12 zeros, with at most one bit flipped, and its type. -/
def wasCheckpoint (b : Bytes) : Bool :=
  decide (32 ≤ b.length) && decide ((((b.drop 16).take 12).map ones).sum ≤ 1) && b.getD 28 0 == 6

/-- Whether the seal of a file with `at_` bytes before it starts `b`. -/
def isSeal (crc : Bytes → UInt32) (at_ : Nat) (b : Bytes) : Bool := b.take 12 == sealFor crc at_

/-- Whether a valid frame or a seal starts `b`, which lies `at_` bytes into the file. -/
def answered (crc : Bytes → UInt32) (at_ : Nat) (b : Bytes) : Bool :=
  (readFrame crc b).isSome || isSeal crc at_ b

/-- Whether the bytes `b` from a bad frame on, `at_` bytes into the file, are damage and no torn
append. `first` when no frame comes before them. -/
def damaged (crc : Bytes → UInt32) (first : Bool) (at_ : Nat) (b : Bytes) : Bool :=
  first && wasCheckpoint b ||
    (List.range b.length).any fun i => decide (after crc b ≤ i) && answered crc (at_ + i) (b.drop i)

/-- The records of a file and the length of its frames, or none for one that `open` refuses. What
follows a seal is a torn append. -/
def parse (crc : Bytes → UInt32) (salvage : Bool) (b : Bytes) : Option (List Bytes × Nat) :=
  let (appends, rest) := readAll crc (b.length + 1) b
  let kept := b.length - rest.length
  if !salvage && !isSeal crc (header + kept) rest && damaged crc appends.isEmpty (header + kept) rest
  then none
  else some (appends.flatten, kept)

/-! ## When a checkpoint goes out -/

/-- The bytes a session wrote: records appended, checkpoints, checkpoints that went out early since
the request window forgot ids, and records since the last checkpoint. -/
structure Cost where
  records : Nat := 0
  checkpoints : Nat := 0
  early : Nat := 0
  since : Nat := 0

/-- One turn: its records, the size of the session's state after it, and whether the window forgot
ids. -/
structure Turn where
  records : Nat
  state : Nat
  forgot : Bool

/-- The fewest bytes of records between two checkpoints. -/
def floor : Nat := 16384

def turn (c : Cost) (t : Turn) : Cost :=
  let c := { c with records := c.records + t.records, since := c.since + t.records }
  if t.forgot then
    { c with checkpoints := c.checkpoints + t.state, early := c.early + t.state, since := 0 }
  else if c.since < max t.state floor then c
  else { c with checkpoints := c.checkpoints + t.state, since := 0 }

/-! ## The executable model

`lean --run Checkpoints.lean CASES` reads one case per line, bytes in hexadecimal. `w` writes a
file: records end with `,` and appends with `;`. `o` and `s` read one, as `open` and `salvage`. -/

def crcTable : Array UInt32 := (Array.range 256).map fun i =>
  (List.range 8).foldl (init := UInt32.ofNat i) fun c _ =>
    if c &&& 1 = 1 then (c >>> 1) ^^^ 0xedb88320 else c >>> 1

/-- CRC-32 (ISO-HDLC). -/
def crc32 (b : Bytes) : UInt32 :=
  ~~~ b.foldl (init := 0xffffffff) fun c x =>
    crcTable[((c ^^^ x.toUInt32) &&& 0xff).toNat]! ^^^ (c >>> 8)

def digit (c : Char) : UInt8 :=
  UInt8.ofNat (if c.isDigit then c.toNat - '0'.toNat else c.toNat - 'a'.toNat + 10)

def unhex : List Char → Bytes
  | a :: b :: rest => (digit a * 16 + digit b) :: unhex rest
  | _ => []

def hex (b : Bytes) : String :=
  let digits := "0123456789abcdef".toList.toArray
  String.ofList (b.flatMap fun x => [digits[x.toNat / 16]!, digits[x.toNat % 16]!])

def answer (line : String) : String :=
  match line.splitOn " " with
  | ["w", text] =>
    let appends := (text.splitOn ";").dropLast.map fun a =>
      (a.splitOn ",").dropLast.map (unhex ·.toList)
    hex (file crc32 appends)
  | [mode, text] => match parse crc32 (mode == "s") (unhex text.toList) with
    | none => "refused"
    | some (records, kept) => records.foldl (fun out r => out ++ hex r ++ ",") s!"{kept} "
  | _ => "bad case"

def main (args : List String) : IO Unit := do
  let [path] := args | throw (IO.userError "usage: lean --run Checkpoints.lean CASES")
  let out ← IO.getStdout
  for line in (← IO.FS.lines path) do
    if !line.isEmpty then out.putStrLn (answer line)

/-! # Proofs

`tools/lean.zig` runs the model above without the proofs below, which `zig build proofs` checks. -/

theorem read32_u32 {n : Nat} (small : n < 4294967296) (rest : Bytes) :
    read32 (u32 n ++ rest) = n := by
  simp [read32, u32]
  omega

theorem u32_length (n : Nat) : (u32 n).length = 4 := rfl

theorem split_payload (records : List Bytes) (small : (payload records).length < 4294967296)
    (fuel : Nat) (enough : records.length ≤ fuel) : split fuel (payload records) = some
        records := by
  induction records generalizing fuel with
  | nil => cases fuel <;> simp [split, payload]
  | cons r rs ih =>
    have shape : payload (r :: rs) = u32 r.length ++ (r ++ payload rs) := by simp [payload]
    have len : (payload (r :: rs)).length = 4 + (r.length + (payload rs).length) := by
      rw [shape]; simp [u32_length]
    cases fuel with
    | zero => simp at enough
    | succ fuel =>
      have size : read32 (payload (r :: rs)) = r.length := by
        rw [shape]; exact read32_u32 (by omega) _
      have full : (payload (r :: rs)).isEmpty = false := by
        rw [List.isEmpty_eq_false_iff_exists_mem, shape]; exact ⟨_, List.mem_cons_self⟩
      have take : ((payload (r :: rs)).drop 4).take r.length = r := by
        rw [shape, List.drop_left' (u32_length _), List.take_left' rfl]
      have drop : (payload (r :: rs)).drop (4 + r.length) = payload rs := by
        rw [shape, ← List.drop_drop, List.drop_left' (u32_length _), List.drop_left' rfl]
      rw [split, full, size, take, drop, ih (by omega) fuel (by simpa using enough)]
      simp [len]

/-- An append that fits a frame's length field. -/
def Fits (records : List Bytes) : Prop := (payload records).length < 4294967296

theorem records_le (records : List Bytes) : records.length ≤ (payload records).length := by
  induction records with
  | nil => simp
  | cons r rs ih => simp [payload, u32_length] at *; omega

theorem frame_length (crc : Bytes → UInt32) (records : List Bytes) :
    (frame crc records).length = 12 + (payload records).length := by
  simp [frame, head, u32_length]; omega

section
variable (crc : Bytes → UInt32)

theorem crc_small (p : Bytes) : (crc p).toNat < 4294967296 := UInt32.toNat_lt _

theorem head_length (p : Bytes) : (head crc p).length = 8 := rfl

/-- A frame reads back as the append that wrote it, whatever follows. -/
theorem read_frame {records : List Bytes} (fits : Fits records) (rest : Bytes) :
    readFrame crc (frame crc records ++ rest) = some (records, rest) := by
  have len := frame_length crc records
  have shape : frame crc records ++ rest = head crc (payload records) ++
      (u32 (crc (head crc (payload records))).toNat ++ (payload records ++ rest)) := by simp [frame]
  have a : read32 (frame crc records ++ rest) = (payload records).length := by
    rw [shape, head, List.append_assoc]; exact read32_u32 fits _
  have b : (frame crc records ++ rest).take 8 = head crc (payload records) := by
    rw [shape]; exact List.take_left' (head_length _ _)
  have c : read32 ((frame crc records ++ rest).drop 8) = (crc
      (head crc (payload records))).toNat := by
    rw [shape, List.drop_left' (head_length _ _)]; exact read32_u32 (crc_small _ _) _
  have d : read32 ((frame crc records ++ rest).drop 4) = (crc (payload records)).toNat := by
    rw [shape, head, List.append_assoc, List.drop_left' (u32_length _)]
    exact read32_u32 (crc_small _ _) _
  have e : (frame crc records ++ rest).drop 12 = payload records ++ rest := by
    rw [shape, show 12 = 8 + 4 from rfl, ← List.drop_drop, List.drop_left' (head_length _ _),
      List.drop_left' (u32_length _)]
  have f : (frame crc records ++ rest).drop (12 + (payload records).length) = rest := by
    rw [← List.drop_drop, e, List.drop_left' rfl]
  have size : (frame crc records ++ rest).length = 12 + (payload records).length + rest.length := by
    rw [List.length_append, len]
  simp only [readFrame, a, b, c, d, e, f, size, List.take_left' rfl]
  rw [ite_eq_right (by omega)]
  simp [split_payload records fits _ (records_le _)]

theorem read_short {b : Bytes} (short : b.length < 12) : readFrame crc b = none := by
  simp [readFrame, short]

/-- The frames of `appends` read back, and the reader goes on with what follows them. -/
theorem read_encode (appends : List (List Bytes)) (fits : ∀ a ∈ appends, Fits a) (fuel : Nat)
    (rest : Bytes) :
    readAll crc (appends.length + fuel) (encode crc appends ++ rest) =
      (appends ++ (readAll crc fuel rest).1, (readAll crc fuel rest).2) := by
  induction appends with
  | nil => simp [encode]
  | cons a as ih =>
    have shape : encode crc (a :: as) ++ rest = frame crc a ++ (encode crc as ++ rest) := by
      simp [encode]
    rw [shape, List.length_cons, Nat.add_right_comm, readAll,
      read_frame crc (fits a List.mem_cons_self)]
    simp [ih fun x m => fits x (List.mem_cons_of_mem _ m)]

theorem encode_length (appends : List (List Bytes)) :
    appends.length ≤ (encode crc appends).length := by
  induction appends with
  | nil => simp
  | cons a as ih =>
    have := frame_length crc a
    simp [encode] at *; omega

/-- What `parse` reads of a file that starts with `appends`. -/
theorem parse_encode (salvage : Bool) (appends : List (List Bytes)) (fits : ∀ a ∈ appends, Fits a)
    (rest : Bytes) : ∃ fuel, 0 < fuel ∧
      parse crc salvage (encode crc appends ++ rest) =
        let (more, last) := readAll crc fuel rest
        let kept := (encode crc appends ++ rest).length - last.length
        if !salvage && !isSeal crc (header + kept) last &&
          damaged crc (appends ++ more).isEmpty (header + kept) last then none
        else some ((appends ++ more).flatten, kept) := by
  have le := encode_length crc appends
  refine ⟨(encode crc appends ++ rest).length + 1 - appends.length, by simp; omega, ?_⟩
  have := read_encode crc appends fits
    ((encode crc appends ++ rest).length + 1 - appends.length) rest
  rw [show appends.length + ((encode crc appends ++ rest).length + 1 - appends.length) =
    (encode crc appends ++ rest).length + 1 by simp; omega] at this
  simp only [parse, this]

/-- What `parse` reads when a bad frame follows `appends`. -/
theorem parse_stop (salvage : Bool) (appends : List (List Bytes)) (fits : ∀ a ∈ appends, Fits a)
    {rest : Bytes} (none : readFrame crc rest = none) :
    parse crc salvage (encode crc appends ++ rest) =
      if !salvage && !isSeal crc (header + (encode crc appends).length) rest &&
        damaged crc appends.isEmpty (header + (encode crc appends).length) rest then Option.none
      else some (appends.flatten, (encode crc appends).length) := by
  obtain ⟨fuel, pos, e⟩ := parse_encode crc salvage appends fits rest
  obtain ⟨fuel, rfl⟩ := Nat.exists_eq_succ_of_ne_zero (Nat.pos_iff_ne_zero.1 pos)
  have stop : readAll crc (fuel + 1) rest = ([], rest) := by simp [readAll, none]
  have kept : (encode crc appends ++ rest).length - rest.length = (encode crc appends).length := by
    simp
  simp only [Nat.succ_eq_add_one, stop, kept, List.append_nil] at e
  exact e

theorem seal_length (at_ : Nat) : (sealFor crc at_).length = 12 := rfl

theorem seal_starts (at_ : Nat) (rest : Bytes) : isSeal crc at_ (sealFor crc at_ ++ rest) = true := by
  simp [isSeal, List.take_left' (seal_length crc at_)]

theorem seal_short {b : Bytes} (short : b.length < 12) (at_ : Nat) : isSeal crc at_ b = false := by
  rw [isSeal, beq_eq_false_iff_ne]
  intro e
  have := congrArg List.length e
  rw [seal_length] at this
  simp at this; omega

/-- The head of a seal holds its checksum and names a length that no file has. -/
theorem seal_after {at_ : Nat} {b : Bytes} (h : isSeal crc at_ b = true) :
    after crc b = 12 + endless := by
  have e : b.take 12 = sealFor crc at_ := by simpa [isSeal] using h
  have long : 12 ≤ b.length := by
    have := congrArg List.length e
    rw [seal_length] at this
    simp at this; omega
  have shape : b = (u32 endless ++ u32 at_) ++ (u32 (crc (u32 endless ++ u32 at_)).toNat ++
      b.drop 12) := by
    rw [← List.append_assoc]
    exact (List.take_append_drop 12 b).symm.trans (by rw [e]; rfl)
  have a : read32 b = endless := by
    rw [shape, List.append_assoc]; exact read32_u32 (by decide) _
  have t : b.take 8 = u32 endless ++ u32 at_ := by
    rw [shape]; exact List.take_left' rfl
  have c : read32 (b.drop 8) = (crc (u32 endless ++ u32 at_)).toNat := by
    rw [shape, List.drop_left' (show (u32 endless ++ u32 at_).length = 8 from rfl)]
    exact read32_u32 (crc_small _ _) _
  rw [after, ite_eq_left ⟨long, by rw [t, c]⟩, a]

theorem seal_no_frame (at_ : Nat) : readFrame crc (sealFor crc at_) = none := by
  have a : read32 (sealFor crc at_) = endless := by
    rw [sealFor, List.append_assoc]; exact read32_u32 (by decide) _
  rw [readFrame, a, seal_length, ite_eq_left (.inr (by decide))]

/-- P1 and P2: a whole file returns every record, in order. -/
theorem whole_file (salvage : Bool) (appends : List (List Bytes)) (fits : ∀ a ∈ appends, Fits a) :
    parse crc salvage (file crc appends) =
      some (appends.flatten, (encode crc appends).length) := by
  have := seal_starts crc (header + (encode crc appends).length) []
  rw [List.append_nil] at this
  rw [file, parse_stop crc salvage appends fits (seal_no_frame crc _), this]
  simp

/-- P3: 12 bytes or fewer after the frames, none of them a frame, lose nothing. So a file without a
seal opens, and so does one with a damaged seal. -/
theorem short_tail (salvage : Bool) (appends : List (List Bytes)) (fits : ∀ a ∈ appends, Fits a)
    (tail : Bytes) (none : readFrame crc tail = none) (short : tail.length ≤ 12) :
    parse crc salvage (encode crc appends ++ tail) =
      some (appends.flatten, (encode crc appends).length) := by
  have quiet : ∀ first at_, damaged crc first at_ tail = false := by
    intro first at_
    have kind : wasCheckpoint tail = false := by
      simp [wasCheckpoint]; intro; omega
    have : ((List.range tail.length).any fun i => decide (after crc tail ≤ i) &&
        answered crc (at_ + i) (tail.drop i)) = false := by
      rw [List.any_eq_false]
      intro i m
      by_cases zero : i = 0
      · have : 1 ≤ after crc tail := by rw [after]; split <;> omega
        subst zero; simp; omega
      · have less : (tail.drop i).length < 12 := by
          rw [List.mem_range] at m; simp; omega
        simp [answered, read_short crc less, seal_short crc less]
    simp [damaged, kind, this]
  rw [parse_stop crc salvage appends fits none, quiet]
  simp

/-- P1: whatever bytes follow the acknowledged appends, a file that opens returns them first, and a
salvage always opens. -/
theorem keeps_acknowledged (salvage : Bool) (appends : List (List Bytes))
    (fits : ∀ a ∈ appends, Fits a) (tail : Bytes) :
    (salvage = false ∧ parse crc salvage (encode crc appends ++ tail) = none) ∨
      ∃ more kept, parse crc salvage (encode crc appends ++ tail) =
        some (appends.flatten ++ more, kept) := by
  obtain ⟨fuel, _, e⟩ := parse_encode crc salvage appends fits tail
  rw [e]
  simp only
  split
  · next h => simp at h; exact .inl ⟨h.1.1, rfl⟩
  · exact .inr ⟨(readAll crc fuel tail).1.flatten, _, by rw [List.flatten_append]⟩

/-- A frame cut short is no frame, and nothing after its start reads as one or as a seal. -/
theorem cut_frame {records : List Bytes} (fits : Fits records) {k : Nat}
    (cut : k < (frame crc records).length) (at_ : Nat) :
    readFrame crc ((frame crc records).take k) = none ∧
      ((List.range ((frame crc records).take k).length).any fun i =>
        decide (after crc ((frame crc records).take k) ≤ i) &&
          answered crc (at_ + i) (((frame crc records).take k).drop i)) = false := by
  have full := frame_length crc records
  by_cases k12 : k < 12
  · have short : ((frame crc records).take k).length < 12 := by simp; omega
    refine ⟨read_short crc short, ?_⟩
    rw [List.any_eq_false]
    intro i _
    have less : (((frame crc records).take k).drop i).length < 12 := by simp at short ⊢; omega
    simp [answered, read_short crc less, seal_short crc less]
  · have size : ((frame crc records).take k).length = k := by simp; omega
    have shape : (frame crc records).take k = head crc (payload records) ++
        (u32 (crc (head crc (payload records))).toNat ++ (payload records).take (k - 12)) := by
      rw [frame, List.take_append, List.take_append,
        List.take_of_length_le (by rw [head_length]; omega),
        List.take_of_length_le (by rw [head_length, u32_length]; omega)]
      simp only [head_length, u32_length]
      rw [show k - 8 - 4 = k - 12 by omega]
    have a : read32 ((frame crc records).take k) = (payload records).length := by
      rw [shape, head, List.append_assoc]; exact read32_u32 fits _
    have b : ((frame crc records).take k).take 8 = head crc (payload records) := by
      rw [shape]; exact List.take_left' (head_length _ _)
    have c : read32 (((frame crc records).take k).drop 8) =
        (crc (head crc (payload records))).toNat := by
      rw [shape, List.drop_left' (head_length _ _)]; exact read32_u32 (crc_small _ _) _
    refine ⟨?_, ?_⟩
    · simp only [readFrame, a, size]
      rw [ite_eq_left (by omega)]
    · rw [List.any_eq_false]
      intro i m
      have far : after crc ((frame crc records).take k) = 12 + (payload records).length := by
        rw [after, a, b, c, size, ite_eq_left ⟨by omega, rfl⟩]
      rw [size, List.mem_range] at m
      simp [far]; omega

/-- P2 and P3: an append cut at any byte is dropped whole, and the file opens. -/
theorem torn_append (appends : List (List Bytes)) (fits : ∀ a ∈ appends, Fits a)
    (records : List Bytes) (fit : Fits records) (k : Nat) (cut : k < (frame crc records).length)
    (kind : appends = [] → wasCheckpoint ((frame crc records).take k) = false) :
    parse crc false (encode crc appends ++ (frame crc records).take k) =
      some (appends.flatten, (encode crc appends).length) := by
  obtain ⟨none, quiet⟩ := cut_frame crc fit cut (header + (encode crc appends).length)
  have clean : (appends.isEmpty && wasCheckpoint ((frame crc records).take k)) = false := by
    cases appends with
    | nil => simpa using kind rfl
    | cons a as => rfl
  rw [parse_stop crc false appends fits none, damaged, quiet, clean]
  simp

/-- P2 and P3: an append cut inside its head leaves the rest of the seal it writes over. The append is
dropped whole, and the file opens. -/
theorem torn_over_seal (appends : List (List Bytes)) (fits : ∀ a ∈ appends, Fits a)
    (records : List Bytes) (fit : Fits records) (some_record : records ≠ []) (k : Nat)
    (cut : k < 12) (at_ : Nat) :
    parse crc false (encode crc appends ++ ((frame crc records).take k ++ (sealFor crc at_).drop k)) =
      some (appends.flatten, (encode crc appends).length) := by
  have full := frame_length crc records
  have size : ((frame crc records).take k ++ (sealFor crc at_).drop k).length = 12 := by
    simp [seal_length]; omega
  have pos : 0 < read32 ((frame crc records).take k ++ (sealFor crc at_).drop k) := by
    by_cases k4 : 4 ≤ k
    · have shape : (frame crc records).take k ++ (sealFor crc at_).drop k =
          u32 (payload records).length ++ (((frame crc records).drop 4).take (k - 4) ++
            (sealFor crc at_).drop k) := by
        rw [← List.append_assoc]
        congr 1
        conv => lhs; rw [show k = 4 + (k - 4) by omega, List.take_add]
        congr 1
      rw [shape, read32_u32 fit]
      cases records with
      | nil => exact absurd rfl some_record
      | cons r rs => simp [payload, u32_length]; omega
    · have last : ((frame crc records).take k ++ (sealFor crc at_).drop k).getD 3 0 = 255 := by
        have less : ((frame crc records).take k).length = k := by simp; omega
        rw [List.getD_eq_getElem?_getD, List.getElem?_append_right (by omega), less,
          List.getElem?_drop, show k + (3 - k) = 3 by omega]
        rfl
      rw [read32, last]; simp
  apply short_tail crc false appends fits _ _ (by omega)
  rw [readFrame, ite_eq_left (by omega)]

/-- P4: a bad frame with a valid one or a seal after it is refused. `bad` takes the damaged frame's
place, and its head, if its checksum holds, names no more than its length. -/
theorem damage_refused (appends : List (List Bytes)) (fits : ∀ a ∈ appends, Fits a) (bad : Bytes)
    (rest : Bytes) (some_rest : rest ≠ [])
    (proof : answered crc (header + (encode crc appends).length + bad.length) rest = true)
    (none : readFrame crc (bad ++ rest) = none) (small : bad.length < endless)
    (long : after crc (bad ++ rest) ≤ bad.length) :
    parse crc false (encode crc appends ++ (bad ++ rest)) = Option.none := by
  have unsealed : isSeal crc (header + (encode crc appends).length) (bad ++ rest) = false := by
    rw [Bool.eq_false_iff]
    intro h
    have := seal_after crc h
    omega
  have found : ((List.range (bad ++ rest).length).any fun i =>
      decide (after crc (bad ++ rest) ≤ i) &&
        answered crc (header + (encode crc appends).length + i) ((bad ++ rest).drop i)) = true := by
    rw [List.any_eq_true]
    refine ⟨bad.length, ?_, ?_⟩
    · have := List.length_pos_iff.2 some_rest
      simp; omega
    · simp [long, List.drop_left' rfl, proof]
  rw [parse_stop crc false appends fits none, unsealed, damaged, found]
  simp

/-- P4: damage in an append that a whole one follows is refused. -/
theorem earlier_damage_refused (appends : List (List Bytes)) (fits : ∀ a ∈ appends, Fits a)
    (bad : Bytes) (records : List Bytes) (fit : Fits records) (rest : Bytes)
    (none : readFrame crc (bad ++ (frame crc records ++ rest)) = none)
    (small : bad.length < endless)
    (long : after crc (bad ++ (frame crc records ++ rest)) ≤ bad.length) :
    parse crc false (encode crc appends ++ (bad ++ (frame crc records ++ rest))) = Option.none := by
  apply damage_refused crc appends fits bad _ _ _ none small long
  · intro h
    have size := frame_length crc records
    have := congrArg List.length h
    rw [List.length_append, size, List.length_nil] at this
    omega
  · simp [answered, read_frame crc fit]

/-- P4: damage in the last append is refused while the seal lasts. -/
theorem last_damage_refused (appends : List (List Bytes)) (fits : ∀ a ∈ appends, Fits a)
    (bad : Bytes) (none : readFrame crc (bad ++ sealFor crc (header + (encode crc appends).length +
      bad.length)) = none) (small : bad.length < endless)
    (long : after crc (bad ++ sealFor crc (header + (encode crc appends).length + bad.length)) ≤
      bad.length) :
    parse crc false (encode crc appends ++
      (bad ++ sealFor crc (header + (encode crc appends).length + bad.length))) = Option.none := by
  apply damage_refused crc appends fits bad _ (by simp [sealFor, u32]) _ none small long
  have := seal_starts crc (header + (encode crc appends).length + bad.length) []
  rw [List.append_nil] at this
  simp [answered, this]

/-- P4: a checkpoint that starts the file is refused when damage leaves its record's head. -/
theorem checkpoint_refused (bad : Bytes) (none : readFrame crc bad = none)
    (unsealed : isSeal crc header bad = false) (kind : wasCheckpoint bad = true) :
    parse crc false bad = Option.none := by
  have := parse_stop crc false [] (by simp) none
  simpa [encode, unsealed, damaged, kind] using this

end

/-! ## What checkpoints cost -/

def session (turns : List Turn) : Cost := turns.foldl turn {}

/-- The checkpoints of a session take no more bytes than its records, save the early ones. -/
theorem checkpoints_outweighed (turns : List Turn) :
    (session turns).checkpoints ≤ (session turns).records + (session turns).early := by
  have keep : ∀ (turns : List Turn) (c : Cost),
      c.checkpoints + c.since ≤ c.records + c.early →
      (turns.foldl turn c).checkpoints + (turns.foldl turn c).since ≤
        (turns.foldl turn c).records + (turns.foldl turn c).early := by
    intro turns
    induction turns with
    | nil => intro c h; exact h
    | cons t ts ih =>
      intro c h
      apply ih
      simp only [turn]
      split
      · simp; omega
      · split
        · simp; omega
        · next big => simp at big ⊢; omega
  have := keep turns {} (by simp)
  simp only [session]; omega

/-- After each turn a resume reads the last checkpoint and fewer bytes of records than the
state holds, or than the floor. -/
theorem tail_bounded (turns : List Turn) (t : Turn) :
    (session (turns ++ [t])).since < max t.state floor := by
  simp only [session, List.foldl_append, List.foldl_cons, List.foldl_nil, turn]
  split
  · simp [floor]; omega
  · split
    · assumption
    · simp [floor]; omega
