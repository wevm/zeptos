/-
Framing a server-sent event stream does not depend on how the network cuts it. The fuzz test of
`src/core/sse.zig` compares three chunks with a whole input. This file proves the claim for every
input and every division into chunks, in core Lean with no library.

`push` and `drain` are `Framer.push` and the host's loop over `Framer.next` in `src/core/sse.zig`.
`emit` is the WHATWG rule applied one byte at a time, which cannot see a chunk boundary.
`framer_reads_bytes` proves that the framer emits what `emit` emits. `split_free`,
`cut_emits_prefix` and `ends_with_blank` follow. `tests/labs/sse_model_lab.zig` compares the
framer here with the Zig code.

A byte is a natural number, so the proofs hold for bytes in particular.
-/

abbrev Bytes := List Nat

/-! ## The framer -/

/-- Splits at the first CR or LF: the line, whether CR ended it, and the bytes after. `lineEnd`. -/
def splitLine : Bytes → Option (Bytes × Bool × Bytes)
  | [] => none
  | b :: bs =>
    if b = 10 then some ([], false, bs)
    else if b = 13 then some ([], true, bs)
    else (splitLine bs).map fun (line, cr, rest) => (b :: line, cr, rest)

theorem splitLine_shorter (bs : Bytes) (line : Bytes) (cr : Bool) (rest : Bytes)
    (h : splitLine bs = some (line, cr, rest)) : rest.length < bs.length := by
  induction bs generalizing line cr rest with
  | nil => simp [splitLine] at h
  | cons b bs ih =>
    unfold splitLine at h
    split at h
    · simp_all
    · split at h
      · simp_all
      · cases hs : splitLine bs with
        | none => simp [hs] at h
        | some r =>
          obtain ⟨l, c, r⟩ := r
          have := ih l c r hs
          simp [hs] at h
          obtain ⟨_, _, rfl⟩ := h
          simp; omega

/-- A line feed after a carriage return belongs to the line before it. -/
def dropLf (skip : Bool) : Bytes → Bytes
  | b :: bs => if skip = true ∧ b = 10 then bs else b :: bs
  | [] => []

theorem dropLf_shorter (skip : Bool) (bs : Bytes) : (dropLf skip bs).length ≤ bs.length := by
  unfold dropLf
  split
  · split <;> simp
  · simp

/-- The lines before the next blank line, whether CR ended the blank line, and the bytes after.
Nothing when no blank line arrived yet: the first loop of `nextEvent`. -/
def scan (skip : Bool) (bs : Bytes) : Option (List Bytes × Bool × Bytes) :=
  match _h : splitLine (dropLf skip bs) with
  | none => none
  | some ([], cr, rest) => some ([], cr, rest)
  | some (b :: line, cr, rest) =>
    (scan cr rest).map fun (lines, cr, rest) => ((b :: line) :: lines, cr, rest)
termination_by bs.length
decreasing_by
  have := splitLine_shorter _ _ _ _ _h
  have := dropLf_shorter skip bs
  omega

theorem scan_none (skip : Bool) (bs : Bytes) (h : splitLine (dropLf skip bs) = none) :
    scan skip bs = none := by
  unfold scan; split <;> simp_all

theorem scan_blank (skip cr : Bool) (bs rest : Bytes)
    (h : splitLine (dropLf skip bs) = some ([], cr, rest)) :
    scan skip bs = some ([], cr, rest) := by
  unfold scan; split <;> simp_all

theorem scan_line (skip cr : Bool) (b : Nat) (line bs rest : Bytes)
    (h : splitLine (dropLf skip bs) = some (b :: line, cr, rest)) :
    scan skip bs =
      (scan cr rest).map fun (lines, cr, rest) => ((b :: line) :: lines, cr, rest) := by
  rw [scan]; split <;> simp_all

/-- Reasons about `scan` line by line, on the input that is left. -/
theorem scan_cases (P : Bool → Bytes → Prop)
    (none : ∀ skip bs, splitLine (dropLf skip bs) = none → P skip bs)
    (blank : ∀ skip bs cr rest, splitLine (dropLf skip bs) = some ([], cr, rest) → P skip bs)
    (line : ∀ skip bs b l cr rest, splitLine (dropLf skip bs) = some (b :: l, cr, rest) →
      P cr rest → P skip bs) (skip : Bool) (bs : Bytes) : P skip bs := by
  match h : splitLine (dropLf skip bs) with
  | .none => exact none skip bs h
  | some ([], cr, rest) => exact blank skip bs cr rest h
  | some (b :: l, cr, rest) =>
    exact line skip bs b l cr rest h (scan_cases P none blank line cr rest)
termination_by bs.length
decreasing_by
  have := splitLine_shorter _ _ _ _ h
  have := dropLf_shorter skip bs
  omega

theorem scan_shorter (skip : Bool) (bs : Bytes) : ∀ lines cr rest,
    scan skip bs = some (lines, cr, rest) → rest.length < bs.length := by
  refine scan_cases (fun skip bs => ∀ lines cr rest,
    scan skip bs = some (lines, cr, rest) → rest.length < bs.length) ?_ ?_ ?_ skip bs
  · intro skip bs h lines cr rest hs; simp [scan_none skip bs h] at hs
  · intro skip bs cr rest h lines cr' rest' hs
    have := splitLine_shorter _ _ _ _ h
    have := dropLf_shorter skip bs
    simp [scan_blank skip cr bs rest h] at hs
    obtain ⟨_, _, rfl⟩ := hs
    omega
  · intro skip bs b l cr rest h ih lines cr' rest' hs
    have := splitLine_shorter _ _ _ _ h
    have := dropLf_shorter skip bs
    rw [scan_line skip cr b l bs rest h] at hs
    cases hr : scan cr rest with
    | none => simp [hr] at hs
    | some r =>
      obtain ⟨ls, c, r⟩ := r
      have := ih ls c r hr
      simp [hr] at hs
      obtain ⟨_, _, rfl⟩ := hs
      omega

def colon : Nat := 58
def space : Nat := 32
def keyData : Bytes := [100, 97, 116, 97]
def keyEvent : Bytes := [101, 118, 101, 110, 116]
def bom : Bytes := [239, 187, 191]
def maxName : Nat := 64

/-- A line's field name and value, without the one space after the colon. `classify`. -/
def field (line : Bytes) : Bytes × Bytes :=
  let key := line.takeWhile (· ≠ colon)
  let value := (line.dropWhile (· ≠ colon)).drop 1
  (key, if value.head? = some space then value.drop 1 else value)

/-- What the framer emits: an event's name and data, or the error for a name past the bound. -/
inductive Out where
  | event (name data : Bytes)
  | tooLarge
  deriving DecidableEq, Repr

/-- The event of a block of lines, `none` when no line held data. The second loop of `nextEvent`. -/
def assemble (name : Bytes) (data : Option Bytes) : List Bytes → Option Out
  | [] => data.map (.event name)
  | line :: lines =>
    let (key, value) := field line
    if key = keyData then
      assemble name (some (match data with | none => value | some d => d ++ 10 :: value)) lines
    else if key = keyEvent then
      if maxName < value.length then some .tooLarge else assemble value data lines
    else assemble name data lines

structure Framer where
  first : Bool := true
  /-- The previous line ended in CR, so a leading LF belongs to it. -/
  skip : Bool := false
  /-- The unread input. -/
  buf : Bytes := []
  /-- The error was returned. The host stops there, so later input emits nothing. -/
  dead : Bool := false

/-- `next` on input whose byte order mark is settled, repeated until it returns no event. -/
def blocks (skip : Bool) (bs : Bytes) : List Out × Framer :=
  match _h : scan skip bs with
  | none => ([], { first := false, skip, buf := bs })
  | some (lines, cr, rest) =>
    if assemble [] none lines = some .tooLarge then
      ([.tooLarge], { first := false, skip := cr, buf := rest, dead := true })
    else
      let next := blocks cr rest
      ((assemble [] none lines).toList ++ next.1, next.2)
termination_by bs.length
decreasing_by exact scan_shorter _ _ _ _ _ _h

/-- Whether `bs` could still become a byte order mark. -/
def unsettled (bs : Bytes) : Bool := bs.length < 3 && bs.isPrefixOf bom

def stripBom (bs : Bytes) : Bytes := if bom.isPrefixOf bs then bs.drop 3 else bs

/-- The host's loop: `next` until it returns no event. -/
def drain (f : Framer) : List Out × Framer :=
  if f.dead then ([], f)
  else if f.first then
    if unsettled f.buf then ([], f) else blocks f.skip (stripBom f.buf)
  else blocks f.skip f.buf

/-- `push`, which fails when the unread input would exceed the buffer of `cap` bytes. -/
def push (cap : Nat) (f : Framer) (chunk : Bytes) : Option Framer :=
  if cap - f.buf.length < chunk.length then none else some { f with buf := f.buf ++ chunk }

/-- The events of `chunks`, or nothing when a push fails. -/
def run (cap : Nat) (f : Framer) : List Bytes → Option (List Out × Framer)
  | [] => some ([], f)
  | chunk :: chunks =>
    match push cap f chunk with
    | none => none
    | some f =>
      match run cap (drain f).2 chunks with
      | none => none
      | some (outs, g) => some ((drain f).1 ++ outs, g)

/-! ## The rule, one byte at a time -/

structure Reader where
  skip : Bool := false
  line : Bytes := []
  lines : List Bytes := []
  dead : Bool := false

/-- A line break ends the line. A blank line ends the event. -/
def endLine (r : Reader) (cr : Bool) : Option Out × Reader :=
  if r.line = [] then
    let out := assemble [] none r.lines
    (out, { skip := cr, dead := decide (out = some .tooLarge) })
  else (none, { r with skip := cr, line := [], lines := r.lines ++ [r.line] })

def step (r : Reader) (b : Nat) : Option Out × Reader :=
  if r.dead then (none, r)
  else if r.skip = true ∧ b = 10 then (none, { r with skip := false })
  else if b = 10 then endLine r false
  else if b = 13 then endLine r true
  else (none, { r with skip := false, line := r.line ++ [b] })

/-- What `bs` emits, from `r`. -/
def emit (r : Reader) : Bytes → List Out
  | [] => []
  | b :: bs => (step r b).1.toList ++ emit (step r b).2 bs

/-- The events of a whole input. -/
def events (input : Bytes) : List Out := emit {} (stripBom input)

/-! ## The framer emits what the rule emits -/

theorem emit_dead (r : Reader) (h : r.dead = true) (bs : Bytes) : emit r bs = [] := by
  induction bs with
  | nil => rfl
  | cons b bs ih => simp [emit, step, h, ih]

theorem emit_dropLf (skip : Bool) (lines : List Bytes) (bs x : Bytes) (h : bs ≠ []) :
    emit { skip, lines } (bs ++ x) = emit { lines } (dropLf skip bs ++ x) := by
  cases bs with
  | nil => exact absurd rfl h
  | cons b bs =>
    unfold dropLf
    by_cases hs : skip = true ∧ b = 10
    · simp [emit, step, hs]
    · simp only [hs, ite_false, List.cons_append, emit, step]
      by_cases h1 : b = 10 <;> by_cases h2 : b = 13 <;> simp_all [endLine]

/-- A whole line reads as its bytes and then its break. -/
theorem emit_line (bs : Bytes) : ∀ line cr rest x l lines,
    splitLine bs = some (line, cr, rest) →
    emit { line := l, lines } (bs ++ x) =
      (endLine { line := l ++ line, lines } cr).1.toList ++
        emit (endLine { line := l ++ line, lines } cr).2 (rest ++ x) := by
  induction bs with
  | nil => intro line cr rest x l lines h; simp [splitLine] at h
  | cons b bs ih =>
    intro line cr rest x l lines h
    unfold splitLine at h
    by_cases h1 : b = 10
    · simp [h1] at h; obtain ⟨rfl, rfl, rfl⟩ := h; simp [emit, step, h1]
    · by_cases h2 : b = 13
      · simp [h2] at h; obtain ⟨rfl, rfl, rfl⟩ := h; simp [emit, step, h2]
      · simp only [h1, h2, ite_false] at h
        cases hs : splitLine bs with
        | none => simp [hs] at h
        | some r =>
          obtain ⟨l', c, r⟩ := r
          simp [hs] at h
          obtain ⟨rfl, rfl, rfl⟩ := h
          have := ih l' c r x (l ++ [b]) lines hs
          simpa [emit, step, h1, h2] using this

/-- Bytes with no line break emit nothing. -/
theorem emit_open (bs : Bytes) : ∀ l lines, splitLine bs = none →
    emit { line := l, lines } bs = [] := by
  induction bs with
  | nil => intro l lines _; rfl
  | cons b bs ih =>
    intro l lines h
    unfold splitLine at h
    by_cases h1 : b = 10
    · simp [h1] at h
    · by_cases h2 : b = 13
      · simp [h2] at h
      · simp only [h1, h2, ite_false, Option.map_eq_none_iff] at h
        simpa [emit, step, h1, h2] using ih (l ++ [b]) lines h

theorem splits_nonempty (skip : Bool) (bs : Bytes) (r : Bytes × Bool × Bytes)
    (h : splitLine (dropLf skip bs) = some r) : bs ≠ [] := by
  intro e; subst e; simp [dropLf, splitLine] at h

/-- A scanned block reads as its assembled event, and the reader starts over after it. -/
theorem emit_block (skip : Bool) (bs : Bytes) : ∀ found cr rest x lines,
    scan skip bs = some (found, cr, rest) →
    emit { skip, lines } (bs ++ x) =
      (assemble [] none (lines ++ found)).toList ++
        emit { skip := cr, dead := decide (assemble [] none (lines ++ found) = some .tooLarge) }
          (rest ++ x) := by
  refine scan_cases (fun skip bs => ∀ found cr rest x lines,
    scan skip bs = some (found, cr, rest) →
    emit { skip, lines } (bs ++ x) =
      (assemble [] none (lines ++ found)).toList ++
        emit { skip := cr, dead := decide (assemble [] none (lines ++ found) = some .tooLarge) }
          (rest ++ x)) ?_ ?_ ?_ skip bs
  · intro skip bs h found cr rest x lines hs; simp [scan_none skip bs h] at hs
  · intro skip bs cr rest h found cr' rest' x lines hs
    rw [scan_blank skip cr bs rest h] at hs
    simp at hs; obtain ⟨rfl, rfl, rfl⟩ := hs
    rw [emit_dropLf skip lines bs x (splits_nonempty _ _ _ h), emit_line _ _ _ _ x [] lines h]
    simp [endLine]
  · intro skip bs b l cr rest h ih found cr' rest' x lines hs
    rw [scan_line skip cr b l bs rest h] at hs
    cases hr : scan cr rest with
    | none => simp [hr] at hs
    | some r =>
      obtain ⟨ls, c, r⟩ := r
      simp [hr] at hs; obtain ⟨rfl, rfl, rfl⟩ := hs
      rw [emit_dropLf skip lines bs x (splits_nonempty _ _ _ h), emit_line _ _ _ _ x [] lines h]
      simpa [endLine] using ih ls c r x (lines ++ [b :: l]) hr

/-- Input with no blank line yet emits nothing. -/
theorem emit_partial (skip : Bool) (bs : Bytes) : ∀ lines,
    scan skip bs = none → emit { skip, lines } bs = [] := by
  refine scan_cases (fun skip bs => ∀ lines,
    scan skip bs = none → emit { skip, lines } bs = []) ?_ ?_ ?_ skip bs
  · intro skip bs h lines _
    by_cases e : bs = []
    · subst e; rfl
    · have := emit_dropLf skip lines bs [] e
      simp only [List.append_nil] at this
      rw [this]; exact emit_open _ [] lines h
  · intro skip bs cr rest h lines hs; simp [scan_blank skip cr bs rest h] at hs
  · intro skip bs b l cr rest h ih lines hs
    rw [scan_line skip cr b l bs rest h, Option.map_eq_none_iff] at hs
    have h1 := emit_dropLf skip lines bs [] (splits_nonempty _ _ _ h)
    have h2 := emit_line _ _ _ _ [] [] lines h
    simp only [List.append_nil] at h1 h2
    rw [h1, h2]
    simpa [endLine] using ih (lines ++ [b :: l]) hs

/-- The reader that continues where a settled framer stands. -/
def Framer.reader (f : Framer) : Reader := { skip := f.skip, dead := f.dead }

theorem blocks_emit (skip : Bool) (bs : Bytes) :
    (blocks skip bs).2.first = false ∧
    emit (blocks skip bs).2.reader (blocks skip bs).2.buf = [] ∧
    ∀ x, emit { skip } (bs ++ x) =
      (blocks skip bs).1 ++ emit (blocks skip bs).2.reader ((blocks skip bs).2.buf ++ x) := by
  unfold blocks
  split
  · next h =>
    refine ⟨rfl, ?_, fun x => rfl⟩
    exact emit_partial skip bs [] h
  · next lines cr rest h =>
    have shorter := scan_shorter _ _ _ _ _ h
    have hb := fun x => emit_block skip bs lines cr rest x [] h
    simp only [List.nil_append] at hb
    split
    · next bad =>
      refine ⟨rfl, emit_dead _ rfl _, fun x => ?_⟩
      rw [hb x]
      simp [bad, Framer.reader]
    · next good =>
      have ih := blocks_emit cr rest
      refine ⟨ih.1, ih.2.1, fun x => ?_⟩
      rw [hb x]
      have := ih.2.2 x
      simp [good, this]
termination_by bs.length
decreasing_by exact shorter

/-! ## The byte order mark -/

theorem strip_append (bs x : Bytes) (h : unsettled bs = false) :
    stripBom (bs ++ x) = stripBom bs ++ x := by
  unfold unsettled stripBom bom at *
  match bs with
  | [] => simp at h
  | [a] => simp [List.isPrefixOf] at h ⊢; simp_all [Ne.symm]
  | [a, b] =>
    simp [List.isPrefixOf] at h ⊢
    intro e1 e2; exact absurd e2.symm (h e1.symm)
  | a :: b :: c :: t => simp [List.isPrefixOf]; split <;> simp

theorem unsettled_open (bs : Bytes) (h : unsettled bs = true) :
    stripBom bs = bs ∧ splitLine bs = none := by
  unfold unsettled bom at h
  match bs with
  | [] => simp [stripBom, bom, splitLine]
  | [a] => simp [List.isPrefixOf] at h; subst h; decide
  | [a, b] => simp [List.isPrefixOf] at h; obtain ⟨rfl, rfl⟩ := h; decide
  | a :: b :: c :: t => simp at h; omega

/-! ## The laws -/

/-- What is left to emit for a framer whose next input is `x`. -/
def rest (f : Framer) (x : Bytes) : List Out :=
  if f.first then emit f.reader (stripBom (f.buf ++ x)) else emit f.reader (f.buf ++ x)

theorem drain_rest (f : Framer) (h : f.first = true → f.skip = false ∧ f.dead = false) :
    ((drain f).2.first = true → (drain f).2.skip = false ∧ (drain f).2.dead = false) ∧
    rest (drain f).2 [] = [] ∧ ∀ x, rest f x = (drain f).1 ++ rest (drain f).2 x := by
  unfold drain
  split
  · next dead =>
    have quiet : ∀ x, rest f x = [] := by
      intro x; unfold rest; split <;> exact emit_dead _ dead _
    exact ⟨h, quiet [], fun x => by simp⟩
  · next alive =>
    split
    · next first =>
      split
      · next u =>
        refine ⟨h, ?_, fun x => by simp⟩
        have := unsettled_open f.buf u
        obtain ⟨hs, hd⟩ := h first
        simp only [rest, first, ite_true, List.append_nil, this.1, Framer.reader, hs, hd]
        exact emit_open _ [] [] this.2
      · next u =>
        have hb := blocks_emit f.skip (stripBom f.buf)
        simp only [Bool.not_eq_true] at u alive
        refine ⟨by simp [hb.1], by simpa [rest, hb.1] using hb.2.1, fun x => ?_⟩
        simp only [rest, first, ite_true, hb.1, strip_append f.buf x u, Framer.reader, alive]
        simpa [Framer.reader] using hb.2.2 x
    · next first =>
      have hb := blocks_emit f.skip f.buf
      simp only [Bool.not_eq_true] at first alive
      refine ⟨by simp [hb.1], by simpa [rest, hb.1] using hb.2.1, fun x => ?_⟩
      simp only [rest, first, hb.1, Framer.reader, alive]
      simpa [Framer.reader] using hb.2.2 x

theorem run_rest (cap : Nat) (chunks : List Bytes) : ∀ (f : Framer) outs g,
    (f.first = true → f.skip = false ∧ f.dead = false) → rest f [] = [] →
    run cap f chunks = some (outs, g) → outs = rest f chunks.flatten := by
  induction chunks with
  | nil => intro f outs g _ quiet h; simp [run] at h; simp [quiet, h.1]
  | cons chunk chunks ih =>
    intro f outs g good _ h
    unfold run push at h
    split at h
    · simp at h
    · next p hp =>
      split at hp
      · simp at hp
      · simp at hp; subst hp
        have d := drain_rest { f with buf := f.buf ++ chunk } good
        split at h
        · simp at h
        · next o g' hr =>
          simp at h; obtain ⟨rfl, rfl⟩ := h
          rw [ih _ o g' d.1 d.2.1 hr]
          have := d.2.2 chunks.flatten
          simpa [rest, Framer.reader] using this.symm

/-- S1: whatever the chunks, a framer whose buffer never overflowed emits the events that the
rule reads from the whole input. -/
theorem framer_reads_bytes (cap : Nat) (chunks : List Bytes) (outs : List Out) (f : Framer)
    (h : run cap {} chunks = some (outs, f)) : outs = events chunks.flatten := by
  have quiet : rest {} [] = [] := by decide
  simpa [rest, events, Framer.reader] using run_rest cap chunks {} outs f (by simp) quiet h

/-- S1: two ways to cut one input emit the same events. -/
theorem split_free (cap cap' : Nat) (a b : List Bytes) (outs outs' : List Out) (f g : Framer)
    (same : a.flatten = b.flatten) (ha : run cap {} a = some (outs, f))
    (hb : run cap' {} b = some (outs', g)) : outs = outs' := by
  rw [framer_reads_bytes cap a outs f ha, framer_reads_bytes cap' b outs' g hb, same]

theorem emit_append (a b : Bytes) : ∀ r, ∃ r', emit r (a ++ b) = emit r a ++ emit r' b := by
  induction a with
  | nil => exact fun r => ⟨r, rfl⟩
  | cons x a ih =>
    intro r
    obtain ⟨r', h⟩ := ih (step r x).2
    exact ⟨r', by simp [emit, h]⟩

/-- S2: a stream cut anywhere emitted a prefix of the events of the whole stream. -/
theorem cut_emits_prefix (a b : Bytes) : ∃ more, events (a ++ b) = events a ++ more := by
  unfold events
  cases u : unsettled a with
  | true =>
    have := unsettled_open a u
    exact ⟨events (a ++ b), by simp [this.1, emit_open a [] [] this.2, events]⟩
  | false =>
    obtain ⟨r, h⟩ := emit_append (stripBom a) b {}
    exact ⟨_, by rw [strip_append a b u, h]⟩

/-- S2: an event leaves the framer only at the line break that ends a blank line. -/
theorem ends_with_blank (r : Reader) (b : Nat) (out : Out) (h : (step r b).1 = some out) :
    r.line = [] ∧ (b = 10 ∨ b = 13) := by
  unfold step endLine at h
  (repeat' split at h) <;> simp_all

/-- S2: a stream cut before the blank line of its first event emits nothing. -/
theorem cut_is_silent (a : Bytes) (h : scan false (stripBom a) = none) : events a = [] :=
  emit_partial false _ [] h

theorem field_shorter (line : Bytes) : (field line).2.length ≤ line.length := by
  have : ((line.dropWhile (· ≠ colon)).drop 1).length ≤ line.length := by
    have := (List.dropWhile_suffix (l := line) (· ≠ colon)).length_le
    simp only [List.length_drop]; omega
  simp only [field]
  split <;> simp only [List.length_drop] at * <;> omega

/-- The bytes of `lines` in the buffer, each with its one-byte break at least. -/
def size (lines : List Bytes) : Nat := (lines.map (·.length + 1)).sum

/-- S3: an event's data is shorter than the lines it came from, so the framer joins it in place,
and its name keeps the bound. -/
theorem event_fits (lines : List Bytes) : ∀ name data n d,
    name.length ≤ maxName → assemble name data lines = some (.event n d) →
    n.length ≤ maxName ∧ d.length ≤ size lines + (data.map (·.length)).getD 0 := by
  induction lines with
  | nil =>
    intro name data n d hn h
    cases data <;> simp [assemble] at h
    obtain ⟨rfl, rfl⟩ := h
    simp [size, hn]
  | cons line lines ih =>
    intro name data n d hn h
    have shorter := field_shorter line
    have total : size (line :: lines) = line.length + 1 + size lines := by simp [size]
    unfold assemble at h
    simp only at h
    split at h
    · have := ih _ _ n d hn h
      cases data <;> simp at this ⊢ <;> omega
    · split at h
      · split at h
        · simp at h
        · next short => have := ih _ _ n d (by omega) h; omega
      · have := ih _ _ n d hn h; omega

/-- S3: a buffer with room for a partial event of `e` bytes and a read of `r` bytes takes every
read while the partial event keeps its bound. The engine sizes it so, from `event_bytes` and
`read_bytes`. -/
theorem push_fits (e r : Nat) (f : Framer) (chunk : Bytes) (hf : f.buf.length ≤ e)
    (hc : chunk.length ≤ r) : (push (e + r) f chunk).isSome := by
  unfold push
  split
  · omega
  · simp

/-! ## The executable model

`lean --run Sse.lean CASES` reads one case per line: the buffer's size, then each chunk in hex, or
`-` for an empty one. It prints the events of each chunk, then whether the start and a line feed
are still open and how many bytes are unread. -/

def hexDigit (c : Char) : Nat :=
  if c.isDigit then c.toNat - '0'.toNat else c.toNat - 'a'.toNat + 10

def unhex : List Char → Bytes
  | a :: b :: rest => (hexDigit a * 16 + hexDigit b) :: unhex rest
  | _ => []

def hex (bs : Bytes) : String :=
  String.ofList (bs.flatMap fun b => [Nat.digitChar (b / 16), Nat.digitChar (b % 16)])

def Out.render : Out → String
  | .event name data => s!"{hex name}:{hex data};"
  | .tooLarge => "large;"

def answer (line : String) : String := Id.run do
  let tokens := (line.splitOn " ").filter (· ≠ "")
  let some cap := (tokens[0]?).bind String.toNat? | return "bad size"
  let mut f : Framer := {}
  let mut out := ""
  for token in tokens.drop 1 do
    let some pushed := push cap f (unhex token.toList) | return out ++ "full"
    let (outs, next) := drain pushed
    f := next
    out := out ++ String.join (outs.map Out.render)
    if f.dead then return out
    out := out ++ s!"{f.first.toNat}{f.skip.toNat}{f.buf.length} "
  return out

def main (args : List String) : IO Unit := do
  let [path] := args | throw (IO.userError "usage: lean --run Sse.lean CASES")
  let out ← IO.getStdout
  for line in (← IO.FS.lines path) do
    out.putStrLn (answer line)
