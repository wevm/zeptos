/-
A restart runs no tool call again and reads every log this core wrote, for every turn, every batch
size and every sequence of crashes. `Journal.tla` model-checks the laws with at most 4 steps and
3 crashes. This file proves them with no bound, in core Lean with no library.

`step` and `fold` are `step` and `fold` of `src/core/journal.zig`, rule for rule, over lists in
place of arrays. `fold` reads a log with `scan`, one record at a time, so what holds of a log holds
of each start of it, which is what a crash leaves. `tests/labs/journal_model_lab.zig` compares both
with the Zig code.
-/

inductive Kind where
  | model | external | safe | compact | nested
  deriving DecidableEq

def Kind.call : Kind → Bool
  | .model | .compact => true
  | _ => false

inductive Ty where
  | intent | result | interrupted | finished | cancelling
  deriving DecidableEq

structure Rec where
  step : Nat
  type : Ty
  kind : Kind
  input : Nat
  offset : Nat
  deriving DecidableEq

inductive Phase where
  | running | finished | refused | yielded
  deriving DecidableEq

inductive Stage where
  | steps | close
  deriving DecidableEq

inductive SP where
  | wait | act | done
  deriving DecidableEq

structure Slot where
  input : Nat := 0
  barrier : Nat := 0
  kind : Kind := .model
  phase : SP := .done
  deriving DecidableEq

structure Nest where
  ordinal : Nat := 0
  step : Nat := 0
  barrier : Nat := 0
  phase : SP := .done
  deriving DecidableEq

structure State where
  /-- The most steps one batch holds. -/
  cap : Nat
  phase : Phase := .running
  stage : Stage := .steps
  step : Nat := 0
  batch : Nat := 0
  made : Nat := 0
  stored : Nat := 0
  /-- The begun steps of the open batch, from step `batch`. -/
  slots : List Slot := []
  log : List Rec := []
  nests : List Nest := []
  nested : Nat := 0
  cut : Nat := 0
  replied : Bool := false
  cancelling : Bool := false
  eager : Bool := false

structure Begin where
  kind : Kind
  input : Nat
  joins : Bool

inductive Event where
  | begin (b : Begin)
  | result (k : Nat)
  | finish
  | skip
  | stored
  | pump
  | ended
  | nest (slot step : Nat)
  | nest_result (slot : Nat)
  | nest_cancel (slot : Nat)
  | recover
  | cancel
  | yield (step : Nat) (quiet : Bool)

inductive Plan where
  | none
  | append (r : Rec)
  | run (k : Nat)
  | replay (r : Rec)
  | interrupted (r : Rec)
  | refuse
  | end
  | run_nested (slot : Nat)
  | cancel
  | yielded
  deriving DecidableEq

/-! ## Reading a log -/

structure Scan where
  batch : Nat := 0
  /-- The kind of each step of the last batch, and whether it has its outcome. -/
  slots : List (Kind × Bool) := []
  nested : Nat := 0
  nests : List Nest := []
  cancelling : Bool := false
  closed : Bool := false

def Scan.total (s : Scan) : Nat := s.batch + s.slots.length

def openAt (l : List Nest) (o : Nat) : Option Nat :=
  l.findIdx? (fun n => n.phase ≠ .done && n.ordinal == o)

def freeAt (l : List Nest) : Option Nat := l.findIdx? (fun n => n.phase = .done)

def openCount (l : List Nest) : Nat := l.countP (fun n => n.phase ≠ .done)

def scanNested (s : Scan) (r : Rec) : Option Scan :=
  if r.offset ≠ 0 ∨ s.total ≤ r.step then none
  else match r.type with
    | .intent =>
      if r.input ≠ s.nested then none
      else match freeAt s.nests with
        | none => none
        | some i => some { s with
            nested := s.nested + 1
            nests := s.nests.set i { ordinal := s.nested, step := r.step, phase := .act } }
    | _ => match openAt s.nests r.input with
      | none => none
      | some i =>
        if (s.nests.getD i {}).step ≠ r.step then none
        else some { s with nests := s.nests.set i { s.nests.getD i {} with phase := .done } }

/-- A record of step `r.step` in the open batch of `s`. -/
def scanStep (cap : Nat) (s : Scan) (r : Rec) : Option Scan :=
  if s.slots.length < r.offset then none
  else if r.offset = s.slots.length then
    if r.type ≠ .intent ∨ cap ≤ s.slots.length then none
    else some { s with slots := s.slots ++ [(r.kind, false)] }
  else match s.slots[r.offset]? with
    | none => none
    | some (kind, done) =>
      if r.type = .intent ∨ done ∨ kind ≠ r.kind ∨ (r.type = .interrupted ∧ r.kind.call) then none
      else some { s with slots := s.slots.set r.offset (kind, true) }

def settledScan (s : Scan) : Bool := s.slots.all (·.2)

def scan (cap : Nat) (s : Scan) (r : Rec) : Option Scan :=
  if s.closed then none
  else match r.type with
    | .cancelling =>
      if s.cancelling ∨ r.offset ≠ 0 ∨ s.total = 0 ∨ s.total < r.step then none
      else some { s with cancelling := true }
    | .finished =>
      if r.offset ≠ 0 ∨ r.step ≠ s.total ∨ settledScan s = false ∨ openCount s.nests ≠ 0 then none
      else some { s with closed := true }
    | t =>
      if s.cancelling ∧ t = .intent then none
      else if r.kind = .nested then scanNested s r
      else if r.step < r.offset then none
      else if r.step - r.offset = s.batch then scanStep cap s r
      else if r.step - r.offset ≠ s.total ∨ settledScan s = false then none
      else scanStep cap { s with batch := r.step - r.offset, slots := [] } r

def scanAll (cap nestCap : Nat) (log : List Rec) : Option Scan :=
  log.foldlM (scan cap) { nests := List.replicate nestCap {} }

/-- The state a restart begins from, or none for a log this core never writes. -/
def fold (cap nestCap : Nat) (log : List Rec) : Option State :=
  (scanAll cap nestCap log).map fun s =>
    { cap, log, made := log.length, stored := log.length, nests := s.nests, nested := s.nested,
      cut := openCount s.nests, cancelling := s.cancelling,
      phase := if s.closed then .finished else .running }

/-! ## One event -/

def settled (l : List Slot) : Bool := l.all (·.phase = .done)

def ready (s : State) (slot : Slot) : Bool := decide (slot.barrier ≤ s.stored)

def mayBegin (s : State) (joins : Bool) : Bool :=
  s.phase = .running && s.stage = .steps && s.cut = 0 &&
    if joins then decide (0 < s.slots.length) && decide (s.slots.length < s.cap)
    else decide (0 < s.cap) && settled s.slots

def isIntent (r : Rec) : Bool := r.type = .intent && r.kind ≠ .nested

def isOutcome (r : Rec) : Bool := (r.type = .result || r.type = .interrupted) && r.kind ≠ .nested

def replayed (s : State) : Bool := s.log.all fun r => !isIntent r || decide (r.step < s.step)

def mayFinish (s : State) : Bool := mayBegin s false && openCount s.nests = 0 && replayed s

def mayNest (s : State) (k : Nat) : Bool :=
  s.phase = .running && s.stage = .steps && s.cut = 0 && decide (k < s.step) && !s.cancelling

/-- What the opened log holds of step `k`. -/
def intentOf (s : State) (k : Nat) : Option Rec :=
  s.log.find? fun r => isIntent r && r.step == k

def outcomeOf (s : State) (k : Nat) : Option Rec :=
  s.log.find? fun r => isOutcome r && r.step == k

def nestRec (n : Nest) (t : Ty) : Rec := ⟨n.step, t, .nested, n.ordinal, 0⟩

/-- The first waiting step, then nested call, whose barrier the store holds. -/
def next (s : State) : State × Plan :=
  match s.slots.findIdx? (fun x => x.phase = .wait && ready s x) with
  | some i =>
    ({ s with slots := s.slots.set i { s.slots.getD i {} with phase := .act } }, .run (s.batch + i))
  | none => match s.nests.findIdx? (fun n => n.phase = .wait && decide (n.barrier ≤ s.stored)) with
    | some i =>
      ({ s with nests := s.nests.set i { s.nests.getD i {} with phase := .act } }, .run_nested i)
    | none => (s, .none)

/-- `s` with the next step begun as `slot`. -/
def push (s : State) (slot : Slot) : State :=
  { s with step := s.step + 1, slots := s.slots ++ [slot] }

/-- What must be stored before a model call goes out again. -/
def resend (s : State) : Nat := if s.eager then 0 else s.made

/-- The next step begins as the next one of the open batch, which may be empty. -/
def beginStep (s : State) (b : Begin) : State × Plan :=
  let offset := s.slots.length
  match outcomeOf s s.step with
  | some r =>
    if r.kind ≠ b.kind ∨ r.input ≠ b.input ∨ r.offset ≠ offset then
      ({ s with phase := .refused }, .refuse)
    else (push s ⟨b.input, 0, b.kind, .done⟩, .replay r)
  | none => match intentOf s s.step with
    | none =>
      if s.cancelling then (s, .cancel)
      else ({ push s ⟨b.input, if s.eager && b.kind.call then 0 else s.made + 1, b.kind, .wait⟩ with
        made := s.made + 1 }, .append ⟨s.step, .intent, b.kind, b.input, offset⟩)
    | some r =>
      if r.kind ≠ b.kind ∨ r.offset ≠ offset ∨ (r.input ≠ b.input ∧ b.kind.call = false) then
        ({ s with phase := .refused }, .refuse)
      else if b.kind.call then
        if s.cancelling then (push s ⟨b.input, s.made, b.kind, .act⟩, .cancel)
        else
          let slot : Slot := ⟨b.input, resend s, b.kind, .wait⟩
          if ready s slot then (push s { slot with phase := .act }, .run s.step)
          else (push s slot, .none)
      else ({ push s ⟨b.input, 0, b.kind, .done⟩ with made := s.made + 1 },
        .interrupted ⟨s.step, .interrupted, b.kind, b.input, offset⟩)

def begin (s : State) (b : Begin) : State × Plan :=
  beginStep (if b.joins then s else { s with batch := s.step, slots := [] }) b

/-- Begins the next step without acting, when the opened log holds it: done with a stored outcome,
else acting, so the run's end gives it one. -/
def skipOne (s : State) : State :=
  match intentOf s s.step with
  | none => s
  | some r =>
    let slot : Slot := ⟨r.input, 0, r.kind, if (outcomeOf s s.step).isSome then .done else .act⟩
    if r.offset = 0 ∧ settled s.slots then push { s with batch := s.step, slots := [] } slot
    else if r.offset = s.slots.length then push s slot
    else s

def skipAll (s : State) : Nat → State
  | 0 => s
  | n + 1 => skipOne (skipAll s n)

/-- What the host may send: `step` in Zig asserts it. -/
def valid (s : State) : Event → Bool
  | .begin b => mayBegin s b.joins && b.kind ≠ .nested
  | .result k => s.phase = .running && s.stage = .steps && decide (s.batch ≤ k) &&
      decide (k < s.step) && (s.slots.getD (k - s.batch) {}).phase = .act &&
      ready s (s.slots.getD (k - s.batch) {})
  | .finish => mayFinish s
  | .skip => s.phase = .running && s.stage = .steps && s.cut = 0
  | .stored => decide (s.stored < s.made)
  | .pump => true
  | .ended => s.phase = .running && s.stage = .close && s.stored = s.made
  | .nest slot k => mayNest s k && decide (slot < s.nests.length) &&
      (s.nests.getD slot {}).phase = .done
  | .nest_result slot => s.phase = .running && s.stage = .steps && s.cut = 0 &&
      (s.nests.getD slot {}).phase = .act && decide ((s.nests.getD slot {}).barrier ≤ s.stored)
  | .nest_cancel slot => s.phase = .running && s.stage = .steps && s.cut = 0 &&
      (s.nests.getD slot {}).phase ≠ .done
  | .recover => s.phase = .running && s.stage = .steps
  | .cancel => s.phase = .running && decide (0 < s.made)
  | .yield k _ => s.phase = .running && s.stage = .steps && decide (s.batch ≤ k) &&
      decide (k < s.step) && (s.slots.getD (k - s.batch) {}).phase = .act &&
      (s.slots.getD (k - s.batch) {}).kind.call

def endNest (s : State) (i : Nat) (t : Ty) : State × Plan :=
  let n := s.nests.getD i {}
  ({ s with nests := s.nests.set i { n with phase := .done }, made := s.made + 1 },
    .append (nestRec n t))

def step (s : State) : Event → State × Plan
  | .begin b => begin s b
  | .result k =>
    let slot := s.slots.getD (k - s.batch) {}
    ({ s with
        made := s.made + 1
        slots := s.slots.set (k - s.batch) { slot with phase := .done }
        replied := s.replied || (slot.kind.call && !s.cancelling) },
      .append ⟨k, .result, slot.kind, slot.input, k - s.batch⟩)
  | .finish => ({ s with made := s.made + 1, stage := .close },
      .append ⟨s.step, .finished, .model, 0, 0⟩)
  | .skip => (skipAll s s.log.length, .none)
  | .stored =>
    let s := { s with stored := s.stored + 1 }
    if s.phase ≠ .running then (s, .none)
    else match s.stage with
      | .close => (s, if s.stored = s.made then .end else .none)
      | .steps => next s
  | .pump => if s.phase ≠ .running ∨ s.stage ≠ .steps then (s, .none) else next s
  | .ended => ({ s with phase := .finished }, .none)
  | .nest slot k =>
    let n : Nest := ⟨s.nested, k, s.made + 1, .wait⟩
    ({ s with nests := s.nests.set slot n, nested := s.nested + 1, made := s.made + 1 },
      .append (nestRec n .intent))
  | .nest_result slot => endNest s slot .result
  | .nest_cancel slot => endNest s slot .interrupted
  | .recover =>
    if s.cut = 0 then (s, .none)
    else match s.nests.findIdx? (·.phase = .act) with
      | none => (s, .none)
      | some i => endNest { s with cut := s.cut - 1 } i .interrupted
  | .cancel =>
    if s.cancelling ∨ s.stage ≠ .steps then (s, .none)
    else ({ s with cancelling := true, made := s.made + 1 },
      .append ⟨s.step, .cancelling, .model, 0, 0⟩)
  | .yield k quiet =>
    if !quiet ∨ !s.replied ∨ s.cancelling ∨ s.stored ≠ s.made ∨ openCount s.nests ≠ 0 ∨
        k ≠ s.batch ∨ s.step ≠ s.batch + 1 then (s, .none)
    else ({ s with phase := .yielded }, .yielded)

/-! ## The world -/

/-- One process and its store: the records of the turn in the order they were made, and what ran.
`ran` holds the tool steps that acted and `calls` the nested calls, over every process. -/
structure World where
  s : State
  all : List Rec
  ran : List Nat := []
  calls : List Nat := []

def recs : Plan → List Rec
  | .append r | .interrupted r => [r]
  | _ => []

/-- The tool step that a plan lets act. A model call changes nothing, so it may act again. -/
def runs (s : State) : Plan → List Nat
  | .run k => if (s.slots.getD (k - s.batch) {}).kind.call then [] else [k]
  | _ => []

def nestRuns (s : State) : Plan → List Nat
  | .run_nested i => [(s.nests.getD i {}).ordinal]
  | _ => []

/-- `w` after the core answered with `x`. -/
def World.take (w : World) (x : State × Plan) : World :=
  ⟨x.1, w.all ++ recs x.2, w.ran ++ runs x.1 x.2, w.calls ++ nestRuns x.1 x.2⟩

def act (w : World) (e : Event) : World := if valid w.s e then w.take (step w.s e) else w

inductive Move where
  | act (e : Event)
  /-- The process dies, and the store kept the first `kept` records: every one it acknowledged, and
  maybe some it had not. The next process may send model calls beside their intents. -/
  | crash (kept : Nat) (eager : Bool)

def move (w : World) : Move → World
  | .act e => act w e
  | .crash kept eager =>
    if kept < w.s.stored then w
    else match fold w.s.cap w.s.nests.length (w.all.take kept) with
      | none => w
      | some s => { w with s := { s with eager }, all := w.all.take kept }

def start (cap nestCap : Nat) (eager : Bool) : World :=
  { s := { cap, nests := List.replicate nestCap {}, eager }, all := [] }

/-- The world after `ms`, from a session that begins. -/
def run (w : World) (ms : List Move) : World := ms.foldl move w

/-! ## The executable model

`lean --run Journal.lean CASES` reads one case per line. `t CAP NESTS EAGER` starts a turn, and its
events follow, a crash too. `f CAP NESTS` reads a log. The model prints the plan and the state after
each event, and `tests/labs/journal_model_lab.zig` compares them with the Zig core's. -/

def kindOf : String → Option Kind
  | "m" => some .model
  | "e" => some .external
  | "s" => some .safe
  | "c" => some .compact
  | "n" => some .nested
  | _ => none

def typeOf : String → Option Ty
  | "i" => some .intent
  | "r" => some .result
  | "x" => some .interrupted
  | "f" => some .finished
  | "c" => some .cancelling
  | _ => none

def showKind : Kind → String
  | .model => "m"
  | .external => "e"
  | .safe => "s"
  | .compact => "c"
  | .nested => "n"

def showType : Ty → String
  | .intent => "i"
  | .result => "r"
  | .interrupted => "x"
  | .finished => "f"
  | .cancelling => "c"

def showPhase : SP → String
  | .wait => "w"
  | .act => "a"
  | .done => "d"

def showRec (r : Rec) : String :=
  s!"{showType r.type}{showKind r.kind}{r.step},{r.input},{r.offset}"

def showPlan : Plan → String
  | .none => "none"
  | .append r => s!"append:{showRec r}"
  | .run k => s!"run:{k}"
  | .replay r => s!"replay:{showRec r}"
  | .interrupted r => s!"interrupted:{showRec r}"
  | .refuse => "refuse"
  | .end => "end"
  | .run_nested i => s!"run_nested:{i}"
  | .cancel => "cancel"
  | .yielded => "yielded"

def bit (b : Bool) : String := if b then "1" else "0"

def showState (s : State) : String :=
  let phase := match s.phase with
    | .running => "running"
    | .finished => "finished"
    | .refused => "refused"
    | .yielded => "yielded"
  let slots := s.slots.map fun x => s!"{showKind x.kind}{showPhase x.phase}{x.barrier},{x.input}"
  let nests := s.nests.map fun n => s!"{showPhase n.phase}{n.barrier},{n.ordinal},{n.step}"
  let may := bit (mayBegin s false) ++ bit (mayBegin s true) ++ bit (mayFinish s)
  let nest := if mayNest s (s.step - 1) then (freeAt s.nests).elim "-" toString else "-"
  let counts := s!"{s.step},{s.batch},{s.made},{s.stored},{s.nested},{s.cut}"
  let flags := bit (s.stage = .close) ++ bit s.replied ++ bit s.cancelling
  s!"|{phase}{flags}|{counts}|{";".intercalate slots}|{";".intercalate nests}|{may}{nest}"

def numbers (t : String) : Option (List Nat) := (t.splitOn ",").mapM String.toNat?

def parseRec (t : String) : Option Rec := do
  let type ← typeOf (t.take 1).toString
  let kind ← kindOf ((t.drop 1).take 1).toString
  let [step, input, offset] ← numbers (t.drop 2).toString | none
  return { step, type, kind, input, offset }

def parseMove (t : String) : Option Move := do
  let rest := (t.drop 1).toString
  match (t.take 1).toString with
  | "b" | "j" =>
    return .act (.begin ⟨← kindOf (rest.take 1).toString, ← (rest.drop 1).toString.toNat?,
        t.startsWith "j"⟩)
  | "r" => return .act (.result (← rest.toNat?))
  | "f" => return .act .finish
  | "k" => return .act .skip
  | "s" => return .act .stored
  | "p" => return .act .pump
  | "e" => return .act .ended
  | "n" =>
    let [slot, k] ← numbers rest | none
    return .act (.nest slot k)
  | "o" => return .act (.nest_result (← rest.toNat?))
  | "x" => return .act (.nest_cancel (← rest.toNat?))
  | "v" => return .act .recover
  | "c" => return .act .cancel
  | "y" =>
    let [k, quiet] ← numbers rest | none
    return .act (.yield k (quiet = 1))
  | "K" =>
    let [kept, eager] ← numbers rest | none
    return .crash kept (eager = 1)
  | _ => none

def answer (line : String) : String := Id.run do
  match (line.splitOn " ").filter (· ≠ "") with
  | "f" :: cap :: nests :: log =>
    let some records := log.mapM parseRec | return "bad log"
    match fold cap.toNat! nests.toNat! records with
    | none => return "refused"
    | some s => return showState s
  | "t" :: cap :: nests :: eager :: moves =>
    let mut w := start cap.toNat! nests.toNat! (eager = "1")
    let mut out := ""
    for token in moves do
      let some m := parseMove token | return s!"bad move {token}"
      let plan := match m with
        | .act e => if valid w.s e then showPlan (step w.s e).2 else "invalid"
        | .crash _ _ => "crash"
      w := move w m
      out := out ++ plan ++ showState w.s ++ " "
    return out
  | _ => return "bad case"

def main (args : List String) : IO Unit := do
  let [path] := args | throw (IO.userError "usage: lean --run Journal.lean CASES")
  let out ← IO.getStdout
  for line in (← IO.FS.lines path) do
    if !line.isEmpty then out.putStrLn (answer line)

/-! # Proofs

`tools/lean.zig` runs the model above without the proofs below, which `zig build proofs` checks. -/

/-! ## What an accepted log says -/

/-- `l` holds the intent of step `k`. -/
def Began (l : List Rec) (k : Nat) : Prop := ∃ r ∈ l, isIntent r = true ∧ r.step = k

/-- `l` holds an outcome of step `k`. -/
def Ended (l : List Rec) (k : Nat) : Prop := ∃ r ∈ l, isOutcome r = true ∧ r.step = k

/-- `l` holds the intent of nested call `o`. -/
def Nested (l : List Rec) (o : Nat) : Prop :=
  ∃ r ∈ l, r.type = .intent ∧ r.kind = .nested ∧ r.input = o

/-- A record of a step: its intent or its outcome. -/
def ofStep (r : Rec) : Bool := isIntent r || isOutcome r

/-- The ordinal and step of a nested call without an outcome. -/
def Nest.key (n : Nest) : List (Nat × Nat) := if n.phase = .done then [] else [(n.ordinal, n.step)]

def keys (l : List Nest) : List (Nat × Nat) := l.flatMap Nest.key

/-- What a log that `scan` accepted says, against the scan's state. -/
structure Reads (cap nestCap : Nat) (l : List Rec) (s : Scan) : Prop where
  began : ∀ k, Began l k ↔ k < s.total
  ended : ∀ k, Ended l k → k < s.total
  before : ∀ k, k < s.batch → Ended l k
  slots : ∀ (i : Nat) (x : Kind × Bool), s.slots[i]? = some x → (x.2 = true ↔ Ended l (s.batch + i))
  place : ∀ (i : Nat) (x : Kind × Bool), s.slots[i]? = some x →
    ∀ r ∈ l, ofStep r = true → r.step = s.batch + i → r.offset = i ∧ r.kind = x.1
  agree : ∀ r ∈ l, ∀ r' ∈ l, ofStep r = true → ofStep r' = true → r.step = r'.step →
    r.offset = r'.offset ∧ r.kind = r'.kind
  nested : ∀ o, Nested l o → o < s.nested
  cancels : s.cancelling = true ↔ ∃ r ∈ l, r.type = .cancelling
  closes : s.closed = true ↔ ∃ r ∈ l, r.type = .finished
  first : l ≠ [] → 0 < s.total ∨ s.closed = true
  width : s.slots.length ≤ cap
  slotsOf : s.nests.length = nestCap
  known : ∀ (i : Nat) (n : Nest), s.nests[i]? = some n → n.phase ≠ .done → n.ordinal < s.nested
  held : ∀ (i : Nat) (n : Nest), s.nests[i]? = some n → n.phase ≠ .done → n.step < s.total
  quiet : ∀ (i : Nat) (n : Nest), s.nests[i]? = some n → n.phase ≠ .wait
  apart : ∀ (i j : Nat) (n m : Nest), s.nests[i]? = some n → s.nests[j]? = some m → n.phase ≠ .done
      → m.phase ≠ .done →
    n.ordinal = m.ordinal → i = j

theorem began_snoc (l : List Rec) (r : Rec) (k : Nat) :
    Began (l ++ [r]) k ↔ Began l k ∨ (isIntent r = true ∧ r.step = k) := by
  simp [Began, or_and_right, exists_or]

theorem ended_snoc (l : List Rec) (r : Rec) (k : Nat) :
    Ended (l ++ [r]) k ↔ Ended l k ∨ (isOutcome r = true ∧ r.step = k) := by
  simp [Ended, or_and_right, exists_or]

theorem nested_snoc (l : List Rec) (r : Rec) (o : Nat) :
    Nested (l ++ [r]) o ↔ Nested l o ∨ (r.type = .intent ∧ r.kind = .nested ∧ r.input = o) := by
  simp [Nested, or_and_right, exists_or]

theorem type_snoc (l : List Rec) (r : Rec) (t : Ty) :
    (∃ q ∈ l ++ [r], q.type = t) ↔ (∃ q ∈ l, q.type = t) ∨ r.type = t := by
  simp [or_and_right, exists_or]

theorem agree_snoc {l : List Rec} {r : Rec}
    (old : ∀ q ∈ l, ∀ q' ∈ l, ofStep q = true → ofStep q' = true → q.step = q'.step →
      q.offset = q'.offset ∧ q.kind = q'.kind)
    (new : ofStep r = true → ∀ q ∈ l, ofStep q = true → q.step = r.step →
      q.offset = r.offset ∧ q.kind = r.kind) :
    ∀ q ∈ l ++ [r], ∀ q' ∈ l ++ [r], ofStep q = true → ofStep q' = true → q.step = q'.step →
      q.offset = q'.offset ∧ q.kind = q'.kind := by
  intro q hq q' hq' o o' same
  rcases List.mem_append.1 hq with m | m <;> rcases List.mem_append.1 hq' with m' | m'
  · exact old q m q' m' o o' same
  · have e := List.mem_singleton.1 m'; rw [e] at o' same ⊢; exact new o' q m o same
  · have e := List.mem_singleton.1 m; rw [e] at o same ⊢
    have := new o q' m' o' same.symm; exact ⟨this.1.symm, this.2.symm⟩
  · rw [List.mem_singleton.1 m, List.mem_singleton.1 m']; exact ⟨rfl, rfl⟩

theorem scan_nil (nestCap cap : Nat) :
    Reads cap nestCap [] { nests := List.replicate nestCap {} } := by
  constructor <;> simp [Began, Ended, Nested, Scan.total, List.getElem?_replicate]
  all_goals (intros; subst_vars; simp_all)

/-- A record of no step and no nested call leaves the steps as they were. -/
theorem reads_mark {cap nestCap : Nat} {l : List Rec} {s : Scan} (h : Reads cap nestCap l s)
    (r : Rec)
    (mark : r.type = .finished ∨ r.type = .cancelling) (some : 0 < s.total ∨ r.type = .finished)
        (t : Scan)
    (same : t = { s with cancelling := t.cancelling, closed := t.closed })
    (hc : t.cancelling = (s.cancelling || decide (r.type = .cancelling)))
    (hf : t.closed = (s.closed || decide (r.type = .finished))) :
    Reads cap nestCap (l ++ [r]) t := by
  have ni : isIntent r = false := by rcases mark with m | m <;> simp [isIntent, m]
  have no : isOutcome r = false := by rcases mark with m | m <;> simp [isOutcome, m]
  have nn : r.type ≠ .intent := by rcases mark with m | m <;> simp [m]
  have ns : ofStep r = false := by simp [ofStep, ni, no]
  obtain ⟨a1, a2, a3, a4, a5, a6, a7, a8, a9, a10, a11, a12, a13, a16, a14, a15⟩ := h
  have total : t.total = s.total := by rw [same]; rfl
  have e1 : t.batch = s.batch := by rw [same]
  have e2 : t.slots = s.slots := by rw [same]
  have e3 : t.nested = s.nested := by rw [same]
  have e4 : t.nests = s.nests := by rw [same]
  constructor
  · intro k; rw [began_snoc, total, ← a1]; simp [ni]
  · intro k; rw [ended_snoc, total]; simpa [no] using a2 k
  · intro k; rw [ended_snoc, e1]; intro h; exact .inl (a3 k h)
  · intro i x; rw [ended_snoc, e1, e2]; simpa [no] using a4 i x
  · intro i x; rw [e1, e2]; intro g q hq os
    rcases List.mem_append.1 hq with hq | hq
    · exact a5 i x g q hq os
    · simp at hq; subst hq; simp [ns] at os
  · exact agree_snoc a6 (by simp [ns])
  · intro o; rw [nested_snoc, e3]; simpa [nn] using a7 o
  · rw [hc, type_snoc, ← a8]; simp
  · rw [hf, type_snoc, ← a9]; simp
  · intro _; rw [total, hf]; simpa using some.imp_right .inr
  · rw [e2]; exact a11
  · rw [e4]; exact a12
  · rw [e3, e4]; exact a13
  · rw [total, e4]; exact a16
  · rw [e4]; exact a14
  · rw [e4]; exact a15

theorem set_get {α : Type} (l : List α) (i j : Nat) (a : α) (x : α) (h : (l.set i a)[j]? = some x) :
    (i = j ∧ x = a) ∨ (i ≠ j ∧ l[j]? = some x) := by
  rw [List.getElem?_set] at h
  split at h
  · split at h <;> simp_all
  · exact .inr ⟨by assumption, h⟩

theorem freeAt_some {l : List Nest} {i : Nat} (h : freeAt l = some i) :
    ∃ n, l[i]? = some n ∧ n.phase = .done := by
  obtain ⟨lt, p, _⟩ := List.findIdx?_eq_some_iff_getElem.1 h
  exact ⟨l[i], List.getElem?_eq_getElem lt, by simpa using p⟩

theorem openAt_some {l : List Nest} {o i : Nat} (h : openAt l o = some i) :
    ∃ n, l[i]? = some n ∧ n.phase ≠ .done ∧ n.ordinal = o := by
  obtain ⟨lt, p, _⟩ := List.findIdx?_eq_some_iff_getElem.1 h
  exact ⟨l[i], List.getElem?_eq_getElem lt, by simpa using p⟩

/-- A nested call's record leaves the steps as they were. -/
theorem reads_nested {cap nestCap : Nat} {l : List Rec} {s t : Scan} (h : Reads cap nestCap l s)
    (r : Rec) (kind : r.kind = .nested) (ty : r.type ≠ .finished ∧ r.type ≠ .cancelling)
    (ok : scanNested s r = some t) : Reads cap nestCap (l ++ [r]) t := by
  have ni : isIntent r = false := by simp [isIntent, kind]
  have no : isOutcome r = false := by simp [isOutcome, kind]
  have ns : ofStep r = false := by simp [ofStep, ni, no]
  obtain ⟨a1, a2, a3, a4, a5, a6, a7, a8, a9, a10, a11, a12, a13, a16, a14, a15⟩ := h
  have shape : t.batch = s.batch ∧ t.slots = s.slots ∧ t.cancelling = s.cancelling ∧
      t.closed = s.closed ∧ 0 < s.total := by
    unfold scanNested at ok
    repeat' split at ok
    all_goals simp at ok
    all_goals (subst ok; simp; omega)
  obtain ⟨e1, e2, e5, e6, some⟩ := shape
  have total : t.total = s.total := by simp [Scan.total, e1, e2]
  have calls : (∀ o, Nested (l ++ [r]) o → o < t.nested) ∧ t.nests.length = nestCap ∧
      (∀ (i : Nat) (n : Nest), t.nests[i]? = .some n → n.phase ≠ .done → n.ordinal < t.nested) ∧
      (∀ (i : Nat) (n : Nest), t.nests[i]? = .some n → n.phase ≠ .done → n.step < s.total) ∧
      (∀ (i : Nat) (n : Nest), t.nests[i]? = .some n → n.phase ≠ .wait) ∧
      (∀ (i j : Nat) (n m : Nest), t.nests[i]? = .some n → t.nests[j]? = .some m → n.phase ≠ .done →
        m.phase ≠ .done → n.ordinal = m.ordinal → i = j) := by
    unfold scanNested at ok
    split at ok
    · simp at ok
    · split at ok
      · split at ok
        · simp at ok
        · next isInt num =>
          split at ok
          · simp at ok
          · next i free =>
            simp at ok; subst ok
            refine ⟨?_, by simp [a12], ?_, ?_, ?_, ?_⟩
            · intro o; rw [nested_snoc]; rintro (h | ⟨_, _, h⟩)
              · have := a7 o h; simp; omega
              · simp at num; simp; omega
            · intro j n g op
              rcases set_get _ _ _ _ _ g with ⟨_, e⟩ | ⟨_, g⟩
              · subst e; simp
              · have := a13 j n g op; simp; omega
            · intro j n g op
              rcases set_get _ _ _ _ _ g with ⟨_, e⟩ | ⟨_, g⟩
              · subst e; simp; omega
              · exact a16 j n g op
            · intro j n g
              rcases set_get _ _ _ _ _ g with ⟨_, e⟩ | ⟨_, g⟩
              · subst e; simp
              · exact a14 j n g
            · intro j j' n m g g' op op' same
              rcases set_get _ _ _ _ _ g with ⟨x, e⟩ | ⟨x, g⟩ <;>
                rcases set_get _ _ _ _ _ g' with ⟨y, e'⟩ | ⟨y, g'⟩
              · omega
              · subst e; have := a13 j' m g' op'; simp at same; omega
              · subst e'; have := a13 j n g op; simp at same; omega
              · exact a15 j j' n m g g' op op' same
      · next notInt =>
        split at ok
        · simp at ok
        · split at ok
          · simp at ok
          · simp at ok; subst ok
            refine ⟨?_, by simp [a12], ?_, ?_, ?_, ?_⟩
            · intro o; rw [nested_snoc]; rintro (h | ⟨h, _, _⟩)
              · exact a7 o h
              · exact absurd h (by simpa using notInt)
            · intro j n g op
              rcases set_get _ _ _ _ _ g with ⟨_, e⟩ | ⟨_, g⟩
              · subst e; simp at op
              · exact a13 j n g op
            · intro j n g op
              rcases set_get _ _ _ _ _ g with ⟨_, e⟩ | ⟨_, g⟩
              · subst e; simp at op
              · exact a16 j n g op
            · intro j n g
              rcases set_get _ _ _ _ _ g with ⟨_, e⟩ | ⟨_, g⟩
              · subst e; simp
              · exact a14 j n g
            · intro j j' n m g g' op op' same
              rcases set_get _ _ _ _ _ g with ⟨x, e⟩ | ⟨x, g⟩ <;>
                rcases set_get _ _ _ _ _ g' with ⟨y, e'⟩ | ⟨y, g'⟩
              · omega
              · subst e; simp at op
              · subst e'; simp at op'
              · exact a15 j j' n m g g' op op' same
  obtain ⟨c1, c2, c3, c6, c4, c5⟩ := calls
  constructor
  · intro k; rw [began_snoc, total, ← a1]; simp [ni]
  · intro k; rw [ended_snoc, total]; simpa [no] using a2 k
  · intro k; rw [ended_snoc, e1]; intro h; exact .inl (a3 k h)
  · intro i x; rw [ended_snoc, e1, e2]; simpa [no] using a4 i x
  · intro i x; rw [e1, e2]; intro g q hq os
    rcases List.mem_append.1 hq with hq | hq
    · exact a5 i x g q hq os
    · simp at hq; subst hq; simp [ns] at os
  · exact agree_snoc a6 (by simp [ns])
  · exact c1
  · rw [e5, type_snoc, ← a8]; simp [ty.2]
  · rw [e6, type_snoc, ← a9]; simp [ty.1]
  · intro _; rw [total]; exact .inl some
  · rw [e2]; exact a11
  · exact c2
  · exact c3
  · rw [total]; exact c6
  · exact c4
  · exact c5

/-- A step's record in the open batch. -/
theorem reads_step {cap nestCap : Nat} {l : List Rec} {s t : Scan} (h : Reads cap nestCap l s)
    (r : Rec) (kind : r.kind ≠ .nested) (ty : r.type ≠ .finished ∧ r.type ≠ .cancelling)
    (place : r.step = s.batch + r.offset) (ok : scanStep cap s r = some t) :
    Reads cap nestCap (l ++ [r]) t := by
  obtain ⟨a1, a2, a3, a4, a5, a6, a7, a8, a9, a10, a11, a12, a13, a16, a14, a15⟩ := h
  have nn : ∀ o, ¬ (r.type = .intent ∧ r.kind = .nested ∧ r.input = o) := by simp [kind]
  unfold scanStep at ok
  split at ok
  · simp at ok
  · split at ok
    · next last =>
      split at ok
      · simp at ok
      · next cond =>
        -- The intent of the next step.
        simp at ok; subst ok
        simp only [not_or, Decidable.not_not, Nat.not_le] at cond
        obtain ⟨int, room⟩ := cond
        have ni : isIntent r = true := by simp [isIntent, int, kind]
        have no : isOutcome r = false := by simp [isOutcome, int]
        have fresh : ∀ q ∈ l, ofStep q = true → q.step < s.total := by
          intro q hq os
          simp only [ofStep, Bool.or_eq_true] at os
          rcases os with os | os
          · exact (a1 _).1 ⟨q, hq, os, rfl⟩
          · exact a2 _ ⟨q, hq, os, rfl⟩
        have at_ : r.step = s.total := by simp [Scan.total]; omega
        constructor
        · intro k; rw [began_snoc, a1]; simp [ni, Scan.total] at *; omega
        · intro k; rw [ended_snoc]; simp only [no]; intro h
          have := a2 k (by simpa using h); simp [Scan.total] at *; omega
        · intro k h; exact (ended_snoc _ _ _).2 (.inl (a3 k h))
        · intro i x g; rw [ended_snoc]; simp only [no]
          simp only [List.getElem?_append] at g
          split at g
          · simpa using a4 i x g
          · next far =>
            have : i = s.slots.length := by
              have := (List.getElem?_eq_some_iff.1 g).1; simp at this; omega
            subst this
            simp at g; subst g
            simp; intro bad; have := a2 _ bad; simp [Scan.total] at this
        · intro i x g q hq os hs
          simp only [List.getElem?_append] at g
          rcases List.mem_append.1 hq with hq | hq
          · have := fresh q hq os
            split at g
            · exact a5 i x g q hq os hs
            · simp [Scan.total] at *; omega
          · simp at hq; subst hq
            split at g
            · simp at *; omega
            · simp at *
              have : i = s.slots.length := by omega
              subst this; simp at g; subst g; simp; omega
        · exact agree_snoc a6 fun _ q m o same => by have := fresh q m o; omega
        · intro o; rw [nested_snoc]; intro h
          rcases h with h | h
          · exact a7 o h
          · exact absurd h (nn o)
        · rw [type_snoc, ← a8]; simp [ty.2]
        · rw [type_snoc, ← a9]; simp [ty.1]
        · intro _; left; simp [Scan.total]; omega
        · simp; omega
        · exact a12
        · exact a13
        · intro i n g op; have := a16 i n g op; simp [Scan.total] at *; omega
        · exact a14
        · exact a15
    · next notLast =>
      split at ok
      · simp at ok
      · next k0 done g0 =>
        split at ok
        · simp at ok
        · next cond =>
          -- The outcome of a step of the batch.
          simp at ok; subst ok
          simp only [not_or, Bool.not_eq_true, Decidable.not_not] at cond
          obtain ⟨int, undone, same, _⟩ := cond
          have lt : r.offset < s.slots.length := by omega
          have ni : isIntent r = false := by simp [isIntent, int]
          have no : isOutcome r = true := by
            obtain ⟨t1, t2⟩ := ty
            simp [isOutcome, kind]; cases h : r.type <;> simp_all
          have total : ({ s with slots := s.slots.set r.offset (k0, true) } :
              Scan).total = s.total := by
            simp [Scan.total]
          have within : r.step < s.total := by simp [Scan.total]; omega
          obtain ⟨own, hown, iown, sown⟩ := (a1 r.step).2 within
          have ownOf : ofStep own = true := by simp [ofStep, iown]
          have fits := a5 _ _ g0 own hown ownOf (by omega)
          constructor
          · intro k; rw [began_snoc, total, ← a1]; simp [ni]
          · intro k; rw [ended_snoc, total]; rintro (h | ⟨_, h⟩)
            · exact a2 k h
            · omega
          · intro k h; exact (ended_snoc _ _ _).2 (.inl (a3 k h))
          · intro i x g; rw [ended_snoc]
            rcases set_get _ _ _ _ _ g with ⟨e, v⟩ | ⟨e, g⟩
            · subst v; subst e; simp [no, place]
            · rw [a4 i x g]; simp only [no, true_and]
              constructor
              · exact .inl
              · rintro (h | h)
                · exact h
                · omega
          · intro i x g q hq os hs
            simp only at hs
            have both : ∃ y, s.slots[i]? = some y ∧ y.1 = x.1 := by
              rcases set_get _ _ _ _ _ g with ⟨e, v⟩ | ⟨e, g⟩
              · subst e; subst v; exact ⟨_, g0, rfl⟩
              · exact ⟨x, g, rfl⟩
            obtain ⟨y, gy, ey⟩ := both
            rcases List.mem_append.1 hq with hq | hq
            · rw [← ey]; exact a5 i y gy q hq os hs
            · simp at hq; subst hq
              have : i = q.offset := by omega
              subst this
              rw [g0] at gy; simp at gy; subst gy
              exact ⟨rfl, by rw [← ey, same]⟩
          · refine agree_snoc a6 fun _ q m o eq => ?_
            have := a6 q m own hown o ownOf (by omega)
            exact ⟨by omega, by rw [this.2, fits.2]; exact same⟩
          · intro o; rw [nested_snoc]; intro h
            rcases h with h | h
            · exact a7 o h
            · exact absurd h (nn o)
          · rw [type_snoc, ← a8]; simp [ty.2]
          · rw [type_snoc, ← a9]; simp [ty.1]
          · intro _; left; rw [total]; omega
          · simpa using a11
          · exact a12
          · exact a13
          · rw [total]; exact a16
          · exact a14
          · exact a15

theorem settled_all {s : Scan} (h : settledScan s = true) (i : Nat) (x : Kind × Bool)
    (g : s.slots[i]? = some x) : x.2 = true := by
  have := List.all_eq_true.1 h x (List.mem_of_getElem? g)
  exact this

/-- A settled batch gives way to an empty one. -/
theorem reads_batch {cap nestCap : Nat} {l : List Rec} {s : Scan} (h : Reads cap nestCap l s)
    (all : settledScan s = true) :
    Reads cap nestCap l { s with batch := s.total, slots := [] } := by
  obtain ⟨a1, a2, a3, a4, a5, a6, a7, a8, a9, a10, a11, a12, a13, a16, a14, a15⟩ := h
  have total : ({ s with batch := s.total, slots := [] } : Scan).total = s.total := by
    simp [Scan.total]
  constructor
  · intro k; rw [total]; exact a1 k
  · intro k; rw [total]; exact a2 k
  · intro k h
    simp only at h
    by_cases old : k < s.batch
    · exact a3 k old
    · have lt : k - s.batch < s.slots.length := by simp [Scan.total] at h; omega
      have g := List.getElem?_eq_getElem lt
      have := (a4 _ _ g).1 (settled_all all _ _ g)
      rwa [show s.batch + (k - s.batch) = k by omega] at this
  · intro i x g; simp at g
  · intro i x g; simp at g
  · exact a6
  · exact a7
  · exact a8
  · exact a9
  · rw [total]; exact a10
  · simp
  · exact a12
  · exact a13
  · rw [total]; exact a16
  · exact a14
  · exact a15

theorem reads_scan {cap nestCap : Nat} {l : List Rec} {s t : Scan} (h : Reads cap nestCap l s)
    (r : Rec) (ok : scan cap s r = some t) : Reads cap nestCap (l ++ [r]) t := by
  unfold scan at ok
  split at ok
  · simp at ok
  · next openLog =>
    split at ok
    · next ty =>
      split at ok
      · simp at ok
      · next cond =>
        simp at ok; subst ok
        exact reads_mark h r (.inr ty) (by left; simp at cond; omega) _ rfl (by simp [ty])
            (by simp [ty])
    · next ty =>
      split at ok
      · simp at ok
      · next cond =>
        simp only [not_or, Decidable.not_not, Bool.not_eq_false] at cond
        obtain ⟨_, c2, c3, c4⟩ := cond
        simp at ok; subst ok
        exact reads_mark h r (.inl ty) (.inr ty) _ rfl (by simp [ty]) (by simp [ty])
    · next n1 n2 =>
      split at ok
      · simp at ok
      · split at ok
        · next kind => exact reads_nested h r kind ⟨n2, n1⟩ ok
        · next kind =>
          split at ok
          · simp at ok
          · split at ok
            · next le here => exact reads_step h r kind ⟨n2, n1⟩ (by omega) ok
            · split at ok
              · simp at ok
              · next le away cond =>
                simp only [not_or, Decidable.not_not, Bool.not_eq_false] at cond
                have := reads_batch h cond.2
                exact reads_step (by rw [cond.1] at ok ⊢; exact this) r kind ⟨n2, n1⟩
                    (by simp; omega) ok

/-- Only an empty log leaves the open batch empty. -/
theorem scan_full {cap : Nat} {s t : Scan} {r : Rec} (h : s.slots = [] → s.batch = 0)
    (ok : scan cap s r = some t) : t.slots = [] → t.batch = 0 := by
  have inBatch : ∀ u : Scan, scanStep cap u r = some t → t.slots ≠ [] := by
    intro u ok
    unfold scanStep at ok
    repeat' split at ok
    all_goals simp at ok
    · subst ok; simp
    · next g _ => subst ok; intro e; simp at e; rw [e] at g; simp at g
  unfold scan scanNested at ok
  repeat' split at ok
  all_goals first
    | (intro e; exact absurd e (inBatch _ ok))
    | (simp at ok; done)
    | (simp at ok; subst ok; exact h)

theorem keys_set {l : List Nest} {i : Nat} {old : Nest} (n : Nest) (g : l[i]? = some old) :
    (keys (l.set i n) ++ old.key).Perm (keys l ++ n.key) := by
  induction l generalizing i with
  | nil => simp at g
  | cons x xs ih =>
    cases i with
    | zero =>
      simp at g; subst g
      simp only [List.set_cons_zero, keys, List.flatMap_cons]
      rw [List.perm_iff_count]; intro a; simp only [List.count_append]; omega
    | succ i =>
      have := ih (by simpa using g)
      simp only [List.set_cons_succ, keys, List.flatMap_cons] at *
      rw [List.perm_iff_count] at *; intro a; have := this a
      simp only [List.count_append] at *; omega

theorem keys_length (l : List Nest) : (keys l).length = openCount l := by
  induction l with
  | nil => rfl
  | cons x xs ih =>
    simp only [keys, List.flatMap_cons, List.length_append, openCount, List.countP_cons] at *
    rw [ih]; unfold Nest.key; split <;> simp_all; omega

theorem mem_keys {l : List Nest} {o k : Nat} :
    (o, k) ∈ keys l ↔ ∃ (i : Nat) (n : Nest), l[i]? = some n ∧ n.phase ≠ .done ∧ n.ordinal = o ∧
        n.step = k := by
  simp only [keys, List.mem_flatMap]
  constructor
  · rintro ⟨n, m, h⟩
    obtain ⟨i, g⟩ := List.mem_iff_getElem?.1 m
    unfold Nest.key at h; split at h <;> simp at h
    exact ⟨i, n, g, by assumption, h.1.symm, h.2.symm⟩
  · rintro ⟨i, n, g, op, rfl, rfl⟩
    exact ⟨n, List.mem_of_getElem? g, by simp [Nest.key, op]⟩

/-- A free place in one of two lists with the same open calls is one in the other. -/
theorem free_too {a b : List Nest} (same : (keys a).Perm (keys b)) (len : a.length = b.length)
    {i : Nat} {n : Nest} (g : a[i]? = some n) (d : n.phase = .done) : ∃ j, freeAt b = some j := by
  cases h : freeAt b with
  | some j => exact ⟨j, rfl⟩
  | none =>
    exfalso
    have all := List.findIdx?_eq_none_iff.1 h
    have full : openCount b = b.length := by
      apply List.countP_eq_length.2; intro x m; have := all x m; simpa using this
    have notFull : openCount a < a.length := by
      apply Nat.lt_of_le_of_ne List.countP_le_length
      intro e; have := List.countP_eq_length.1 e n (List.mem_of_getElem? g); simp [d] at this
    have := same.length_eq
    rw [keys_length, keys_length] at this
    omega

/-- The steps, against the records. -/
structure Steps (s : State) (all : List Rec) (ran : List Nat) : Prop where
  len : s.step = s.batch + s.slots.length
  made : s.made = all.length
  stored : s.stored ≤ s.made
  log : ∃ m, m ≤ s.stored ∧ s.log = all.take m
  fresh : ∀ r ∈ all, ofStep r = true → s.step ≤ r.step → r ∈ s.log
  before : ∀ k, k < s.batch → Ended all k
  slots : ∀ (i : Nat) (x : Slot), s.slots[i]? = some x →
      (x.phase = .done ↔ Ended all (s.batch + i)) ∧
    ∃ r ∈ all, isIntent r = true ∧ r.step = s.batch + i ∧ r.offset = i ∧ r.kind = x.kind
  waits : ∀ (i : Nat) (x : Slot), s.slots[i]? = some x → x.phase = .wait → x.kind.call = false →
    x.barrier ≤ s.made ∧ Began (all.take x.barrier) (s.batch + i) ∧ ¬ s.batch + i ∈ ran
  acted : ∀ k ∈ ran, Began (all.take s.stored) k
  once : ran.Nodup

/-- The nested calls, against the records. -/
structure Calls (s : State) (all : List Rec) (calls : List Nat) : Prop where
  waits : ∀ (i : Nat) (n : Nest), s.nests[i]? = some n → n.phase = .wait →
    n.barrier ≤ s.made ∧ Nested (all.take n.barrier) n.ordinal ∧ ¬ n.ordinal ∈ calls
  known : ∀ (i : Nat) (n : Nest), s.nests[i]? = some n → n.phase ≠ .done → n.ordinal < s.nested
  apart : ∀ (i j : Nat) (n m : Nest), s.nests[i]? = some n → s.nests[j]? = some m → n.phase ≠ .done
      →
    m.phase ≠ .done → n.ordinal = m.ordinal → i = j
  acted : ∀ o ∈ calls, Nested (all.take s.stored) o
  once : calls.Nodup

/-- What a restart would read, against the process. -/
structure Links (nestCap : Nat) (s : State) (all : List Rec) (t : Scan) : Prop where
  scan : scanAll s.cap nestCap all = some t
  reads : Reads s.cap nestCap all t
  full : t.slots = [] → t.batch = 0
  width : s.nests.length = nestCap
  nested : t.nested = s.nested
  cancels : t.cancelling = s.cancelling
  same : (keys s.nests).Perm (keys t.nests)
  within : s.step ≤ t.total
  closed : t.closed = true → ¬ (s.phase = .running ∧ s.stage = .steps)

def Good (nestCap : Nat) (w : World) : Prop :=
  Steps w.s w.all w.ran ∧ Calls w.s w.all w.calls ∧ ∃ t, Links nestCap w.s w.all t

theorem scanAll_snoc (cap nestCap : Nat) (l : List Rec) (r : Rec) :
    scanAll cap nestCap (l ++ [r]) = (scanAll cap nestCap l).bind (scan cap · r) := by
  simp only [scanAll, List.foldlM_append, List.foldlM_cons, List.foldlM_nil]
  cases List.foldlM (scan cap) { nests := List.replicate nestCap {} } l <;> simp

theorem began_mono {l l' : List Rec} (sub : ∀ r ∈ l, r ∈ l') {k : Nat} : Began l k → Began l' k :=
  fun ⟨r, m, h⟩ => ⟨r, sub r m, h⟩

theorem ended_mono {l l' : List Rec} (sub : ∀ r ∈ l, r ∈ l') {k : Nat} : Ended l k → Ended l' k :=
  fun ⟨r, m, h⟩ => ⟨r, sub r m, h⟩

theorem nested_mono {l l' : List Rec} (sub : ∀ r ∈ l, r ∈ l') {k : Nat} : Nested l k → Nested l'
    k :=
  fun ⟨r, m, h⟩ => ⟨r, sub r m, h⟩

theorem mem_take {l : List Rec} {n : Nat} : ∀ r ∈ l.take n, r ∈ l := fun _ => List.mem_of_mem_take

theorem take_mono {l : List Rec} {a b : Nat} (h : a ≤ b) : ∀ r ∈ l.take a, r ∈ l.take b := by
  intro r m
  rw [show l.take a = (l.take b).take a by rw [List.take_take, Nat.min_eq_left h]] at m
  exact List.mem_of_mem_take m

/-- The books of a record that names no step: only `made` moves. -/
theorem steps_mark {s : State} {all : List Rec} {ran : List Nat} (h : Steps s all ran) (r : Rec)
    (not : ofStep r = false) : Steps { s with made := s.made + 1 } (all ++ [r]) ran := by
  obtain ⟨h1, h2, h3, ⟨m, h4, h5⟩, h6, h7, h8, h9, h10, h11⟩ := h
  have no : isOutcome r = false := by simp [ofStep] at not; exact not.2
  have cut : ∀ b, b ≤ s.made → (all ++ [r]).take b = all.take b := fun b le =>
    List.take_append_of_le_length (by omega)
  have sub : ∀ q ∈ all, q ∈ all ++ [r] := fun q m => List.mem_append_left _ m
  constructor
  · exact h1
  · simp [h2]
  · simp; omega
  · exact ⟨m, h4, by rw [cut m (by omega)]; exact h5⟩
  · intro q hq os; rcases List.mem_append.1 hq with hq | hq
    · exact h6 q hq os
    · rw [List.mem_singleton.1 hq, not] at os; simp at os
  · intro k lt; exact ended_mono sub (h7 k lt)
  · intro i x g
    obtain ⟨a, q, m, b⟩ := h8 i x g
    refine ⟨?_, q, sub q m, b⟩
    rw [ended_snoc]; simpa [no] using a
  · intro i x g w c
    obtain ⟨a, b, d⟩ := h9 i x g w c
    exact ⟨by simp; omega, by rw [cut _ a]; exact b, d⟩
  · intro k m; rw [cut _ h3]; exact h10 k m
  · exact h11

theorem calls_mark {s : State} {all : List Rec} {calls : List Nat} (h : Calls s all calls) (r : Rec)
    (made : s.made = all.length) (stored : s.stored ≤ s.made) :
    Calls { s with made := s.made + 1 } (all ++ [r]) calls := by
  obtain ⟨h1, h2, h3, h4, h5⟩ := h
  have cut : ∀ b, b ≤ s.made → (all ++ [r]).take b = all.take b := fun b le =>
    List.take_append_of_le_length (by omega)
  refine ⟨?_, h2, h3, ?_, h5⟩
  · intro i n g w
    obtain ⟨a, b, d⟩ := h1 i n g w
    exact ⟨by simp; omega, by rw [cut _ a]; exact b, d⟩
  · intro o m; rw [cut _ stored]; exact h4 o m

/-- The scan goes on with one more record. -/
theorem links_snoc {nestCap : Nat} {s s' : State} {all : List Rec} {t t' : Scan} {r : Rec}
    (h : Links nestCap s all t) (ok : _root_.scan s.cap t r = some t') (cap : s'.cap = s.cap)
    (width : s'.nests.length = nestCap) (nested : t'.nested = s'.nested)
    (cancels : t'.cancelling = s'.cancelling) (same : (keys s'.nests).Perm (keys t'.nests))
    (within : s'.step ≤ t'.total)
    (closed : t'.closed = true → ¬ (s'.phase = .running ∧ s'.stage = .steps)) :
    Links nestCap s' (all ++ [r]) t' := by
  refine ⟨?_, ?_, scan_full h.full ok, width, nested, cancels, same, within, closed⟩
  · rw [cap, scanAll_snoc, h.scan]; exact ok
  · rw [cap]; exact reads_scan h.reads r ok

theorem links_keep {nestCap : Nat} {s s' : State} {all : List Rec} {t : Scan}
    (h : Links nestCap s all t) (cap : s'.cap = s.cap) (width : s'.nests.length = s.nests.length)
    (nested : s'.nested = s.nested) (cancels : s'.cancelling = s.cancelling)
    (same : (keys s'.nests).Perm (keys s.nests)) (within : s'.step ≤ t.total)
    (closed : s'.phase = .running ∧ s'.stage = .steps → s.phase = .running ∧ s.stage = .steps) :
    Links nestCap s' all t := by
  obtain ⟨h1, h2, h3, h4, h5, h6, h7, h8, h9⟩ := h
  exact ⟨by rw [cap]; exact h1, by rw [cap]; exact h2, h3, by rw [width]; exact h4,
    by rw [nested]; exact h5, by rw [cancels]; exact h6, same.trans h7, within,
    fun c x => h9 c (closed x)⟩

theorem getD_get {α : Type} {l : List α} {i : Nat} {x d : α} (g : l[i]? = some x) :
    l.getD i d = x := by simp [List.getD_eq_getElem?_getD, g]

theorem good_next {nestCap : Nat} {w : World} (h : Good nestCap w) : Good nestCap
    (w.take (next w.s)) := by
  obtain ⟨hs, hc, t, hl⟩ := h
  unfold next
  split
  · next i found =>
    obtain ⟨lt, p, _⟩ := List.findIdx?_eq_some_iff_getElem.1 found
    have g : w.s.slots[i]? = some w.s.slots[i] := List.getElem?_eq_getElem lt
    generalize hx : w.s.slots[i] = x at g p
    simp only [ready, Bool.and_eq_true, decide_eq_true_eq] at p
    obtain ⟨wait, le⟩ := p
    have lt' : i < w.s.slots.length := lt
    refine ⟨?_, ?_, t, ?_⟩
    · obtain ⟨h1, h2, h3, h4, h5, h6, h7, h8, h9, h10⟩ := hs
      have none : ¬ Ended w.all (w.s.batch + i) := by
        intro e; have := ((h7 i x g).1).2 e; rw [wait] at this; cases this
      constructor
      · simpa [World.take] using h1
      · simpa [World.take, recs] using h2
      · exact h3
      · simpa [World.take, recs] using h4
      · simpa [World.take, recs] using h5
      · simpa [World.take, recs] using h6
      · intro j y gj
        simp only [World.take, recs, List.append_nil] at *
        rcases set_get _ _ _ _ _ gj with ⟨e, v⟩ | ⟨e, gj⟩
        · subst e; subst v; rw [getD_get g]
          exact ⟨by simpa using none, (h7 i x g).2⟩
        · exact h7 j y gj
      · intro j y gj wj cj
        simp only [World.take, recs, List.append_nil] at *
        rcases set_get _ _ _ _ _ gj with ⟨e, v⟩ | ⟨e, gj⟩
        · subst v; simp at wj
        · obtain ⟨a, b, c⟩ := h8 j y gj wj cj
          refine ⟨a, b, ?_⟩
          intro m; rcases List.mem_append.1 m with m | m
          · exact c m
          · simp only [runs] at m; split at m <;> simp at m; omega
      · intro k m
        simp only [World.take, recs, List.append_nil] at *
        rcases List.mem_append.1 m with m | m
        · exact h9 k m
        · simp only [runs, Nat.add_sub_cancel_left, List.getD_eq_getElem?_getD,
            List.getElem?_set_self lt', Option.getD_some, g] at m
          split at m
          · simp at m
          · next c =>
            simp at m; subst m
            exact began_mono (take_mono le) (h8 i x g wait (by simpa using c)).2.1
      · simp only [World.take]
        rw [List.nodup_append]
        refine ⟨h10, ?_, ?_⟩
        · simp only [runs]; split <;> simp
        · intro a ma b mb
          simp only [runs, Nat.add_sub_cancel_left, List.getD_eq_getElem?_getD,
            List.getElem?_set_self lt', Option.getD_some, g] at mb
          split at mb
          · simp at mb
          · next c =>
            simp at mb; subst mb; intro e; subst e
            exact (h8 i x g wait (by simpa using c)).2.2 ma
    · obtain ⟨h1, h2, h3, h4, h5⟩ := hc
      constructor <;> simpa [World.take, recs, nestRuns] using by assumption
    · simp only [World.take, recs, List.append_nil]
      exact links_keep hl rfl rfl rfl rfl (List.Perm.refl _) hl.within (fun x => x)
  · split
    · next i found =>
      obtain ⟨lt, p, _⟩ := List.findIdx?_eq_some_iff_getElem.1 found
      have g : w.s.nests[i]? = some w.s.nests[i] := List.getElem?_eq_getElem lt
      generalize hx : w.s.nests[i] = n at g p
      simp only [Bool.and_eq_true, decide_eq_true_eq] at p
      obtain ⟨wait, le⟩ := p
      have lt' : i < w.s.nests.length := lt
      have op : n.phase ≠ .done := by rw [wait]; simp
      refine ⟨?_, ?_, t, ?_⟩
      · obtain ⟨h1, h2, h3, h4, h5, h6, h7, h8, h9, h10⟩ := hs
        constructor <;> simpa [World.take, recs, runs] using by assumption
      · obtain ⟨h1, h2, h3, h4, h5⟩ := hc
        simp only [World.take, recs, List.append_nil, nestRuns, List.getD_eq_getElem?_getD,
          List.getElem?_set_self lt', Option.getD_some, g]
        constructor
        · intro j m gj wj
          rcases set_get _ _ _ _ _ gj with ⟨e, v⟩ | ⟨e, gj⟩
          · subst v; simp at wj
          · obtain ⟨a, b, c⟩ := h1 j m gj wj
            refine ⟨a, b, ?_⟩
            intro x; rcases List.mem_append.1 x with x | x
            · exact c x
            · exact e (h3 i j n m g gj op (by rw [wj]; simp) (List.mem_singleton.1 x).symm)
        · intro j m gj oj
          rcases set_get _ _ _ _ _ gj with ⟨e, v⟩ | ⟨e, gj⟩
          · subst v; exact h2 i n g op
          · exact h2 j m gj oj
        · intro j j' a b ga gb oa ob same
          rcases set_get _ _ _ _ _ ga with ⟨x, e⟩ | ⟨x, ga⟩ <;>
            rcases set_get _ _ _ _ _ gb with ⟨y, e'⟩ | ⟨y, gb⟩
          · omega
          · subst e; subst x; exact h3 i j' n b g gb op ob same
          · subst e'; subst y; exact h3 j i a n ga g oa op same
          · exact h3 j j' a b ga gb oa ob same
        · intro o m
          rcases List.mem_append.1 m with m | m
          · exact h4 o m
          · rw [List.mem_singleton.1 m]; exact nested_mono (take_mono le) (h1 i n g wait).2.1
        · rw [List.nodup_append]
          refine ⟨h5, by simp, ?_⟩
          intro a ma b mb e
          rw [List.mem_singleton.1 mb] at e; subst e
          exact (h1 i n g wait).2.2 ma
      · simp only [World.take, recs, List.append_nil]
        refine links_keep hl rfl (by simp) rfl rfl ?_ hl.within (fun x => x)
        have := keys_set { n with phase := .act } g
        simp only [Nest.key, op, ite_false, reduceCtorEq] at this
        simp only [List.getD_eq_getElem?_getD, g, Option.getD_some]
        exact (List.perm_append_right_iff _).1 this
    · simpa [World.take, recs, runs, nestRuns, Good] using ⟨hs, hc, t, hl⟩

/-! ## The records a process makes -/

theorem open_log {nestCap : Nat} {s : State} {all : List Rec} {t : Scan} (h : Links nestCap s all t)
    (on : s.phase = .running ∧ s.stage = .steps) : t.closed = false := by
  cases c : t.closed with
  | false => rfl
  | true => exact absurd on (h.closed c)

/-- A step with its intent and no outcome is in the last batch of the log. -/
theorem locate {cap nestCap : Nat} {all : List Rec} {t : Scan} (h : Reads cap nestCap all t)
    {r : Rec}
    (m : r ∈ all) (int : isIntent r = true) (no : ¬ Ended all r.step) :
    r.step = t.batch + r.offset ∧ t.slots[r.offset]? = some (r.kind, false) := by
  have lt := (h.began r.step).1 ⟨r, m, int, rfl⟩
  have ge : t.batch ≤ r.step := by
    apply Nat.le_of_not_lt; intro lt; exact no (h.before _ lt)
  have small : r.step - t.batch < t.slots.length := by simp [Scan.total] at lt; omega
  have g := List.getElem?_eq_getElem small
  have sum : t.batch + (r.step - t.batch) = r.step := by omega
  have p := h.place _ _ g r m (by simp [ofStep, int]) sum.symm
  have d := h.slots _ _ g
  rw [sum] at d
  refine ⟨by omega, ?_⟩
  rw [p.1, g, p.2]
  cases e : t.slots[r.step - t.batch] with
  | mk k b => rw [e] at d; cases b with
    | false => rfl
    | true => exact absurd (d.1 rfl) no

theorem scan_outcome {cap : Nat} {t : Scan} (r : Rec) (openLog : t.closed = false)
    (ty : r.type = .result ∨ (r.type = .interrupted ∧ r.kind.call = false))
        (kind : r.kind ≠ .nested)
    (place : r.step = t.batch + r.offset) (slot : t.slots[r.offset]? = some (r.kind, false)) :
    _root_.scan cap t r = some { t with slots := t.slots.set r.offset (r.kind, true) } := by
  have lt := (List.getElem?_eq_some_iff.1 slot).1
  have first : r.step - r.offset = t.batch := by omega
  have le : ¬ r.step < r.offset := by omega
  have in_ : ¬ t.slots.length < r.offset := by omega
  have ne : ¬ r.offset = t.slots.length := by omega
  rcases ty with ty | ⟨ty, c⟩
  · simp only [_root_.scan, scanStep, openLog, ty, kind, first, le, in_, ne, slot]; simp
  · simp only [_root_.scan, scanStep, openLog, ty, kind, first, le, in_, ne, slot, c]; simp

theorem kind_of {r : Rec} (h : isIntent r = true) : r.kind ≠ .nested ∧ r.type = .intent := by
  simp [isIntent] at h; exact ⟨h.2, h.1⟩

/-- A step of the open batch gets its outcome. -/
theorem good_outcome {nestCap : Nat} {s s' : State} {all : List Rec} {ran calls : List Nat}
    (h : Good nestCap ⟨s, all, ran, calls⟩) (on : s.phase = .running ∧ s.stage = .steps)
    {i : Nat} {x : Slot} (g : s.slots[i]? = some x) (undone : x.phase ≠ .done) (r : Rec)
    (ty : r.type = .result ∨ (r.type = .interrupted ∧ r.kind.call = false))
    (rec : r = ⟨s.batch + i, r.type, x.kind, r.input, i⟩)
    (after : s' = { s with
      made := s.made + 1, slots := s.slots.set i { x with phase := .done }, replied := s'.replied
          }) :
    Good nestCap ⟨s', all ++ [r], ran, calls⟩ := by
  have hs : Steps s all ran := h.1
  have hc : Calls s all calls := h.2.1
  obtain ⟨t, hl⟩ := h.2.2
  have hl : Links nestCap s all t := hl
  obtain ⟨done, own, mown, iown, sown, oown, kown⟩ := hs.slots i x g
  have no : ¬ Ended all (s.batch + i) := fun e => undone (done.2 e)
  have rstep : r.step = s.batch + i := by rw [rec]
  have roff : r.offset = i := by rw [rec]
  have rkind : r.kind = x.kind := by rw [rec]
  have kind : r.kind ≠ .nested := by rw [rkind, ← kown]; exact (kind_of iown).1
  have out : isOutcome r = true := by
    rcases ty with ty | ⟨ty, _⟩ <;> simp [isOutcome, ty, kind]
  have notInt : isIntent r = false := by rcases ty with ty | ⟨ty, _⟩ <;> simp [isIntent, ty]
  obtain ⟨place, slot⟩ := locate hl.reads mown iown (by rw [sown]; exact no)
  have ok := scan_outcome (cap := s.cap) r (open_log hl on) ty kind (by omega)
    (by rw [roff, ← oown, slot, rkind, kown])
  have hc' := calls_mark hc r hs.made hs.stored
  refine ⟨?_, ?_, _, links_snoc hl ok (by rw [after]) (by rw [after]; exact hl.width)
    (by rw [after]; exact hl.nested) (by rw [after]; exact hl.cancels)
        (by rw [after]; exact hl.same)
    (by rw [after]; simpa [Scan.total] using hl.within)
    (by rw [after]; simpa using hl.closed)⟩
  · obtain ⟨h1, h2, h3, ⟨m, h4, h5⟩, h6, h7, h8, h9, h10, h11⟩ := hs
    have cut : ∀ b, b ≤ s.made → (all ++ [r]).take b = all.take b := fun b le =>
      List.take_append_of_le_length (by omega)
    have sub : ∀ q ∈ all, q ∈ all ++ [r] := fun q m => List.mem_append_left _ m
    have small := (List.getElem?_eq_some_iff.1 g).1
    rw [after]
    constructor
    · simpa using h1
    · simp [h2]
    · simp only; omega
    · exact ⟨m, h4, by rw [cut m (by omega)]; exact h5⟩
    · intro q hq os le; rcases List.mem_append.1 hq with hq | hq
      · exact h6 q hq os le
      · rw [List.mem_singleton.1 hq] at le; simp only at le; omega
    · intro k lt; exact ended_mono sub (h7 k lt)
    · intro j y gj
      rw [ended_snoc]
      rcases set_get _ _ _ _ _ gj with ⟨e, v⟩ | ⟨e, gj⟩
      · subst e; subst v
        exact ⟨by simp [out, rstep], own, sub _ mown, iown, sown, oown, kown⟩
      · obtain ⟨a, q, m, b⟩ := h8 j y gj
        refine ⟨?_, q, sub q m, b⟩
        rw [a]; simp only [out, true_and, rstep]
        constructor
        · exact .inl
        · rintro (h | h)
          · exact h
          · omega
    · intro j y gj w c
      rcases set_get _ _ _ _ _ gj with ⟨e, v⟩ | ⟨e, gj⟩
      · subst v; simp at w
      · obtain ⟨a, b, d⟩ := h9 j y gj w c
        exact ⟨by simp only; omega, by rw [cut _ a]; exact b, d⟩
    · intro k m; rw [cut _ h3]; exact h10 k m
    · exact h11
  · rw [after]
    obtain ⟨a, b, c, d, e⟩ := hc'
    exact ⟨a, b, c, d, e⟩

theorem get_snoc {α : Type} (l : List α) (a x : α) (j : Nat) (h : (l ++ [a])[j]? = some x) :
    l[j]? = some x ∨ (j = l.length ∧ x = a) := by
  rw [List.getElem?_append] at h
  split at h
  · exact .inl h
  · have : j = l.length := by have := (List.getElem?_eq_some_iff.1 h).1; simp at this; omega
    subst this; simp at h; exact .inr ⟨rfl, h.symm⟩

/-- The next step takes its place in the batch with nothing new in the log. -/
theorem good_push {nestCap : Nat} {s : State} {all : List Rec} {ran calls : List Nat}
    (h : Good nestCap ⟨s, all, ran, calls⟩) (slot : Slot) (own : Rec) (mown : own ∈ all)
    (iown : isIntent own = true) (sown : own.step = s.step) (oown : own.offset = s.slots.length)
    (kown : own.kind = slot.kind) (state : slot.phase = .done ↔ Ended all s.step)
    (wait : slot.phase = .wait → slot.kind.call = true) :
    Good nestCap ⟨push s slot, all, ran, calls⟩ := by
  have hs : Steps s all ran := h.1
  have hc : Calls s all calls := h.2.1
  obtain ⟨t, hl⟩ := h.2.2
  have hl : Links nestCap s all t := hl
  have within := (hl.reads.began s.step).1 ⟨own, mown, iown, sown⟩
  refine ⟨?_, ?_, t, links_keep hl rfl rfl rfl rfl (List.Perm.refl _) within (fun x => x)⟩
  · obtain ⟨h1, h2, h3, h4, h5, h6, h7, h8, h9, h10⟩ := hs
    simp only [push]
    constructor
    · simp; omega
    · exact h2
    · exact h3
    · exact h4
    · intro q hq os le; simp only at le; exact h5 q hq os (by omega)
    · exact h6
    · intro j y gj
      rcases get_snoc _ _ _ _ gj with gj | ⟨e, v⟩
      · exact h7 j y gj
      · subst v; subst e; simp only [← h1]
        exact ⟨state, own, mown, iown, sown, oown, kown⟩
    · intro j y gj w c
      rcases get_snoc _ _ _ _ gj with gj | ⟨e, v⟩
      · exact h8 j y gj w c
      · subst v; rw [wait w] at c; simp at c
    · exact h9
    · exact h10
  · obtain ⟨a, b, c, d, e⟩ := hc
    exact ⟨a, b, c, d, e⟩

/-- A step that no record names begins with its intent. -/
theorem good_intent {nestCap : Nat} {s : State} {all : List Rec} {ran calls : List Nat}
    (h : Good nestCap ⟨s, all, ran, calls⟩) (on : s.phase = .running ∧ s.stage = .steps)
    (room : s.slots.length < s.cap) (go : s.cancelling = false) (new : ¬ Began all s.step)
    (slot : Slot) (wait : slot.phase = .wait) (kind : slot.kind ≠ .nested)
    (barrier : slot.kind.call = false → slot.barrier = s.made + 1) (input : Nat) :
    Good nestCap ⟨{ push s slot with made := s.made + 1 },
      all ++ [⟨s.step, .intent, slot.kind, input, s.slots.length⟩], ran, calls⟩ := by
  have hs : Steps s all ran := h.1
  have hc : Calls s all calls := h.2.1
  obtain ⟨t, hl⟩ := h.2.2
  have hl : Links nestCap s all t := hl
  have last : s.step = t.total := by
    have := hl.within
    have := mt (hl.reads.began s.step).2 new
    omega
  have fresh : ¬ Ended all s.step := by intro e; have := hl.reads.ended _ e; omega
  have openLog := open_log hl on
  have calm : t.cancelling = false := by rw [hl.cancels]; exact go
  have len := hs.len
  generalize hr : (⟨s.step, .intent, slot.kind, input, s.slots.length⟩ : Rec) = r
  have rstep : r.step = s.step := by rw [← hr]
  have roff : r.offset = s.slots.length := by rw [← hr]
  have rkind : r.kind = slot.kind := by rw [← hr]
  have rtype : r.type = .intent := by rw [← hr]
  have rint : isIntent r = true := by simp [isIntent, rtype, rkind, kind]
  have rout : isOutcome r = false := by simp [isOutcome, rtype]
  -- The log takes it, in the open batch or as the first step of the next.
  have ok : ∃ t', _root_.scan s.cap t r = some t' ∧ t'.total = s.step + 1 ∧ t'.nests = t.nests ∧
      t'.nested = t.nested ∧ t'.cancelling = t.cancelling ∧ t'.closed = t.closed := by
    have le : ¬ r.step < r.offset := by omega
    have first : r.step - r.offset = s.batch := by omega
    by_cases same : s.batch = t.batch
    · have width : t.slots.length = r.offset := by simp [Scan.total] at last; omega
      refine ⟨{ t with slots := t.slots ++ [(r.kind, false)] }, ?_, ?_, rfl, rfl, rfl, rfl⟩
      · have room' : ¬ s.cap ≤ r.offset := by omega
        simp [_root_.scan, scanStep, openLog, rtype, rkind, kind, first, le, same, calm, width,
            room']
      · simp [Scan.total] at *; omega
    · have empty : s.slots = [] := by
        cases e : s.slots.length with
        | zero => exact List.length_eq_zero_iff.1 e
        | succ n =>
          exfalso
          have g := List.getElem?_eq_getElem (show n < s.slots.length by omega)
          obtain ⟨_, own, mown, iown, sown, oown, _⟩ := hs.slots _ _ g
          by_cases low : t.batch ≤ own.step
          · have small : own.step - t.batch < t.slots.length := by
              simp [Scan.total] at last; omega
            have := (hl.reads.place _ _ (List.getElem?_eq_getElem small) own mown
              (by simp [ofStep, iown]) (by omega)).1
            omega
          · have : t.slots = [] := by
              apply List.length_eq_zero_iff.1; simp [Scan.total] at last; omega
            have := hl.full this
            omega
      have zero : r.offset = 0 := by rw [roff, empty]; rfl
      have all_ : settledScan t = true := by
        apply List.all_eq_true.2
        intro x m
        obtain ⟨i, gx⟩ := List.mem_iff_getElem?.1 m
        have small := (List.getElem?_eq_some_iff.1 gx).1
        apply (hl.reads.slots i x gx).2
        apply hs.before
        simp [empty, Scan.total] at *; omega
      refine ⟨{ t with batch := s.step, slots := [(r.kind, false)] }, ?_, ?_, rfl, rfl, rfl, rfl⟩
      · have room' : ¬ s.cap = 0 := by omega
        have away : ¬ t.total = t.batch := by simp [empty] at len; omega
        simp [_root_.scan, scanStep, openLog, rtype, rkind, kind, calm, zero, rstep, last, all_,
            room', away]
      · simp [Scan.total]
  obtain ⟨t', ok, total, e1, e2, e3, e4⟩ := ok
  refine ⟨?_, ?_, t', links_snoc hl ok rfl hl.width (by rw [e2]; exact hl.nested)
    (by rw [e3]; exact hl.cancels) (by rw [e1]; exact hl.same) (by rw [total]; exact Nat.le_refl _)
    (by rw [e4]; exact hl.closed)⟩
  · obtain ⟨h1, h2, h3, ⟨m, h4, h5⟩, h6, h7, h8, h9, h10, h11⟩ := hs
    have cut : ∀ b, b ≤ s.made → (all ++ [r]).take b = all.take b := fun b le =>
      List.take_append_of_le_length (by omega)
    have sub : ∀ q ∈ all, q ∈ all ++ [r] := fun q m => List.mem_append_left _ m
    have mine : r ∈ all ++ [r] := by simp
    simp only [push]
    constructor
    · simp; omega
    · simp [h2]
    · simp only; omega
    · exact ⟨m, h4, by rw [cut m (by omega)]; exact h5⟩
    · intro q hq os le; simp only at le; rcases List.mem_append.1 hq with hq | hq
      · exact h6 q hq os (by omega)
      · rw [List.mem_singleton.1 hq] at le; omega
    · intro k lt; exact ended_mono sub (h7 k lt)
    · intro j y gj
      rw [ended_snoc]
      rcases get_snoc _ _ _ _ gj with gj | ⟨e, v⟩
      · obtain ⟨a, q, m, b⟩ := h8 j y gj
        exact ⟨by simpa [rout] using a, q, sub q m, b⟩
      · subst v; subst e
        refine ⟨?_, r, mine, rint, by simp only; omega, roff, rkind⟩
        simp only [← h1, wait, rout]; simpa using fresh
    · intro j y gj w c
      rcases get_snoc _ _ _ _ gj with gj | ⟨e, v⟩
      · obtain ⟨a, b, d⟩ := h9 j y gj w c
        exact ⟨by simp only; omega, by rw [cut _ a]; exact b, d⟩
      · subst v; subst e
        have b := barrier c
        refine ⟨by simp only; omega, ?_, ?_⟩
        · rw [List.take_of_length_le (by simp; omega)]
          exact ⟨r, mine, rint, by simp only; omega⟩
        · intro m; rw [← h1] at m; exact new (began_mono mem_take (h10 _ m))
    · intro k m; rw [cut _ h3]; exact h10 k m
    · exact h11
  · obtain ⟨a, b, c, d, e⟩ := calls_mark hc r hs.made hs.stored
    exact ⟨a, b, c, d, e⟩

theorem steps_of {s s' : State} {all : List Rec} {ran : List Nat} (h : Steps s all ran)
    (same : (s'.step, s'.batch, s'.slots, s'.made, s'.stored, s'.log) =
      (s.step, s.batch, s.slots, s.made, s.stored, s.log)) : Steps s' all ran := by
  simp only [Prod.mk.injEq] at same
  obtain ⟨e1, e2, e3, e4, e5, e6⟩ := same
  obtain ⟨h1, h2, h3, h4, h5, h6, h7, h8, h9, h10⟩ := h
  constructor <;> (try simp only [e1, e2, e3, e4, e5, e6]) <;> assumption

theorem calls_of {s s' : State} {all : List Rec} {calls : List Nat} (h : Calls s all calls)
    (same : (s'.nests, s'.nested, s'.made, s'.stored) = (s.nests, s.nested, s.made, s.stored)) :
    Calls s' all calls := by
  simp only [Prod.mk.injEq] at same
  obtain ⟨e1, e2, e3, e4⟩ := same
  obtain ⟨h1, h2, h3, h4, h5⟩ := h
  constructor <;> (try simp only [e1, e2, e3, e4]) <;> assumption

/-- Every step that the log holds began in this process, and the turn may finish. -/
theorem finish_total {nestCap : Nat} {s : State} {all : List Rec} {ran : List Nat} {t : Scan}
    (hs : Steps s all ran) (hl : Links nestCap s all t) (r : replayed s = true) :
        s.step = t.total := by
  have := hl.within
  by_cases lt : s.step < t.total
  · exfalso
    obtain ⟨q, m, int, e⟩ := (hl.reads.began s.step).2 lt
    have inLog := hs.fresh q m (by simp [ofStep, int]) (by omega)
    have := List.all_eq_true.1 r q inLog
    simp [int] at this; omega
  · omega

theorem good_finish {nestCap : Nat} {s : State} {all : List Rec} {ran calls : List Nat}
    (h : Good nestCap ⟨s, all, ran, calls⟩) (may : mayFinish s = true) :
    Good nestCap ⟨{ s with made := s.made + 1, stage := .close },
      all ++ [⟨s.step, .finished, .model, 0, 0⟩], ran, calls⟩ := by
  have hs : Steps s all ran := h.1
  have hc : Calls s all calls := h.2.1
  obtain ⟨t, hl⟩ := h.2.2
  have hl : Links nestCap s all t := hl
  simp only [mayFinish, mayBegin, Bool.and_eq_true, decide_eq_true_eq] at may
  obtain ⟨⟨⟨⟨⟨on1, on2⟩, _⟩, most⟩, quiet⟩, rep⟩ := may
  simp only [Bool.false_eq_true, ite_false, Bool.and_eq_true] at most
  have done := most.2
  have last := finish_total hs hl rep
  have settledLog : settledScan t = true := by
    apply List.all_eq_true.2
    intro x m
    obtain ⟨i, g⟩ := List.mem_iff_getElem?.1 m
    have small := (List.getElem?_eq_some_iff.1 g).1
    apply (hl.reads.slots i x g).2
    by_cases old : t.batch + i < s.batch
    · exact hs.before _ old
    · have len := hs.len
      have small' : t.batch + i - s.batch < s.slots.length := by simp [Scan.total] at last; omega
      have g' := List.getElem?_eq_getElem small'
      have d := List.all_eq_true.1 done _ (List.mem_of_getElem? g')
      have e := ((hs.slots _ _ g').1).1 (by simpa using d)
      rwa [show s.batch + (t.batch + i - s.batch) = t.batch + i by omega] at e
  have none : openCount t.nests = 0 := by
    have := hl.same.length_eq; rw [keys_length, keys_length] at this; omega
  have ok : _root_.scan s.cap t ⟨s.step, .finished, .model, 0, 0⟩ = some
      { t with closed := true } := by
    simp [_root_.scan, open_log hl ⟨on1, on2⟩, last, settledLog, none]
  exact ⟨steps_of (steps_mark hs _ rfl) rfl, calls_of (calls_mark hc _ hs.made hs.stored) rfl, _,
    links_snoc hl ok rfl hl.width hl.nested hl.cancels hl.same hl.within (by simp)⟩

theorem good_cancel {nestCap : Nat} {s : State} {all : List Rec} {ran calls : List Nat}
    (h : Good nestCap ⟨s, all, ran, calls⟩) (on : s.phase = .running ∧ s.stage = .steps)
    (some : 0 < s.made) (go : s.cancelling = false) :
    Good nestCap ⟨{ s with cancelling := true, made := s.made + 1 },
      all ++ [⟨s.step, .cancelling, .model, 0, 0⟩], ran, calls⟩ := by
  have hs : Steps s all ran := h.1
  have hc : Calls s all calls := h.2.1
  obtain ⟨t, hl⟩ := h.2.2
  have hl : Links nestCap s all t := hl
  have openLog := open_log hl on
  have pos : 0 < t.total := by
    have := hl.reads.first (by intro e; have := hs.made; simp [e] at this; omega)
    simpa [openLog] using this
  have ok : _root_.scan s.cap t ⟨s.step, .cancelling, .model, 0, 0⟩ =
      Option.some { t with cancelling := true } := by
    have a : ¬ t.total = 0 := by omega
    have b : ¬ t.total < s.step := by have := hl.within; omega
    have c : t.cancelling = false := by rw [hl.cancels]; exact go
    simp [_root_.scan, openLog, a, b, c]
  exact ⟨steps_of (steps_mark hs _ rfl) rfl, calls_of (calls_mark hc _ hs.made hs.stored) rfl, _,
    links_snoc hl ok rfl hl.width hl.nested rfl hl.same hl.within (by simpa using hl.closed)⟩

theorem good_nest {nestCap : Nat} {s : State} {all : List Rec} {ran calls : List Nat}
    (h : Good nestCap ⟨s, all, ran, calls⟩) (on : s.phase = .running ∧ s.stage = .steps)
    (go : s.cancelling = false) {k : Nat} (begun : k < s.step) {i : Nat} {old : Nest}
    (g : s.nests[i]? = some old) (free : old.phase = .done) :
    Good nestCap ⟨{ s with
        nests := s.nests.set i ⟨s.nested, k, s.made + 1, .wait⟩
        nested := s.nested + 1, made := s.made + 1 },
      all ++ [⟨k, .intent, .nested, s.nested, 0⟩], ran, calls⟩ := by
  have hs : Steps s all ran := h.1
  have hc : Calls s all calls := h.2.1
  obtain ⟨t, hl⟩ := h.2.2
  have hl : Links nestCap s all t := hl
  obtain ⟨j, fj⟩ := free_too hl.same (by rw [hl.width, hl.reads.slotsOf]) g free
  obtain ⟨n, gj, dj⟩ := freeAt_some fj
  have ok : _root_.scan s.cap t ⟨k, .intent, .nested, s.nested, 0⟩ = some { t with
      nested := t.nested + 1
      nests := t.nests.set j { ordinal := t.nested, step := k, phase := .act } } := by
    have a : ¬ t.total ≤ k := by have := hl.within; omega
    have c : t.cancelling = false := by rw [hl.cancels]; exact go
    simp [_root_.scan, scanNested, open_log hl on, a, c, hl.nested, fj]
  have fresh : ∀ o, Nested all o → o < s.nested := by
    intro o m; rw [← hl.nested]; exact hl.reads.nested o m
  refine ⟨steps_of (steps_mark hs _ rfl) rfl, ?_, _,
    links_snoc hl ok rfl (by simp [hl.width]) (by simp [hl.nested]) hl.cancels ?_ hl.within
      (by simpa using hl.closed)⟩
  · obtain ⟨h1, h2, h3, h4, h5⟩ := hc
    have made := hs.made
    have stored := hs.stored
    have cut : ∀ b, b ≤ s.made → ∀ r, (all ++ [r]).take b = all.take b := fun b le r =>
      List.take_append_of_le_length (by omega)
    constructor
    · intro j n gn w
      rcases set_get _ _ _ _ _ gn with ⟨e, v⟩ | ⟨e, gn⟩
      · subst v
        refine ⟨Nat.le_refl _, ?_, ?_⟩
        · rw [List.take_of_length_le (by simp; omega)]
          exact ⟨⟨k, .intent, .nested, s.nested, 0⟩, by simp, rfl, rfl, rfl⟩
        · intro m; have := fresh _ (nested_mono mem_take (h4 _ m)); simp at this
      · obtain ⟨a, b, c⟩ := h1 j n gn w
        exact ⟨by simp only; omega, by rw [cut _ a]; exact b, c⟩
    · intro j n gn op
      rcases set_get _ _ _ _ _ gn with ⟨e, v⟩ | ⟨e, gn⟩
      · subst v; simp
      · have := h2 j n gn op; simp only; omega
    · intro j j' a b ga gb oa ob same
      rcases set_get _ _ _ _ _ ga with ⟨x, e⟩ | ⟨x, ga⟩ <;>
        rcases set_get _ _ _ _ _ gb with ⟨y, e'⟩ | ⟨y, gb⟩
      · omega
      · subst e; have := h2 j' b gb ob; simp only at same; omega
      · subst e'; have := h2 j a ga oa; simp only at same; omega
      · exact h3 j j' a b ga gb oa ob same
    · intro o m; simp only; rw [cut _ stored]; exact h4 o m
    · exact h5
  · have a := keys_set ⟨s.nested, k, s.made + 1, .wait⟩ g
    have b := keys_set { ordinal := t.nested, step := k, phase := .act } gj
    simp only [Nest.key, free, dj, ite_true, reduceCtorEq, ite_false, List.append_nil, hl.nested]
        at a b
    simp only [hl.nested]
    exact a.trans ((hl.same.append_right _).trans b.symm)

/-- A nested call gets its outcome. -/
theorem good_nested {nestCap : Nat} {s : State} {all : List Rec} {ran calls : List Nat}
    (h : Good nestCap ⟨s, all, ran, calls⟩) (on : s.phase = .running ∧ s.stage = .steps)
    {i : Nat} {n : Nest} (g : s.nests[i]? = some n) (op : n.phase ≠ .done) {ty : Ty}
    (kind : ty = .result ∨ ty = .interrupted) (left : Nat) :
    Good nestCap ⟨{ s with
        cut := left
        nests := s.nests.set i { n with phase := .done }, made := s.made + 1 },
      all ++ [nestRec n ty], ran, calls⟩ := by
  have hs : Steps s all ran := h.1
  have hc : Calls s all calls := h.2.1
  obtain ⟨t, hl⟩ := h.2.2
  have hl : Links nestCap s all t := hl
  have there : (n.ordinal, n.step) ∈ keys t.nests :=
    hl.same.mem_iff.1 (mem_keys.2 ⟨i, n, g, op, rfl, rfl⟩)
  obtain ⟨j', m', gj', op', eo', es'⟩ := mem_keys.1 there
  have found : ∃ j, openAt t.nests n.ordinal = some j := by
    cases e : openAt t.nests n.ordinal with
    | some j => exact ⟨j, rfl⟩
    | none =>
      have := List.findIdx?_eq_none_iff.1 e m' (List.mem_of_getElem? gj')
      simp [op', eo'] at this
  obtain ⟨j, fj⟩ := found
  obtain ⟨m, gj, opj, eo⟩ := openAt_some fj
  have : j = j' := hl.reads.apart j j' m m' gj gj' opj op' (by rw [eo, eo'])
  subst this
  have em : m = m' := by rw [gj] at gj'; exact Option.some.inj gj'
  rw [← em] at es'
  clear em gj' op' eo' m'
  have named : n.step < t.total := by rw [← es']; exact hl.reads.held j m gj opj
  have ok : _root_.scan s.cap t (nestRec n ty) = some { t with
      nests := t.nests.set j { m with phase := .done } } := by
    have a : ¬ t.total ≤ n.step := by omega
    rcases kind with kind | kind <;> subst kind <;>
      simp [_root_.scan, scanNested, nestRec, open_log hl on, a, fj, es', gj]
  refine ⟨steps_of (steps_mark hs _ (by simp [ofStep, isIntent, isOutcome, nestRec])) rfl, ?_, _,
    links_snoc hl ok rfl (by simp [hl.width]) hl.nested hl.cancels ?_ hl.within
      (by simpa using hl.closed)⟩
  · obtain ⟨h1, h2, h3, h4, h5⟩ := calls_mark hc (nestRec n ty) hs.made hs.stored
    constructor
    · intro j n gn w
      rcases set_get _ _ _ _ _ gn with ⟨e, v⟩ | ⟨e, gn⟩
      · subst v; simp at w
      · exact h1 j n gn w
    · intro j n gn op
      rcases set_get _ _ _ _ _ gn with ⟨e, v⟩ | ⟨e, gn⟩
      · subst v; simp at op
      · exact h2 j n gn op
    · intro j j' a b ga gb oa ob same
      rcases set_get _ _ _ _ _ ga with ⟨x, e⟩ | ⟨x, ga⟩
      · subst e; simp at oa
      · rcases set_get _ _ _ _ _ gb with ⟨y, e'⟩ | ⟨y, gb⟩
        · subst e'; simp at ob
        · exact h3 j j' a b ga gb oa ob same
    · exact h4
    · exact h5
  · have a := keys_set { n with phase := .done } g
    have b := keys_set { m with phase := .done } gj
    simp only [Nest.key, op, opj, ite_true, ite_false, List.append_nil, eo, es'] at a b
    simp only [eo, es']
    exact (List.perm_append_right_iff _).1 (a.trans (hl.same.trans b.symm))

/-! ## Every event keeps the books -/

/-- An open batch whose steps all ended gives way to an empty one. -/
theorem good_batch {nestCap : Nat} {s : State} {all : List Rec} {ran calls : List Nat}
    (h : Good nestCap ⟨s, all, ran, calls⟩) (done : settled s.slots = true) :
    Good nestCap ⟨{ s with batch := s.step, slots := [] }, all, ran, calls⟩ := by
  have hs : Steps s all ran := h.1
  have hc : Calls s all calls := h.2.1
  obtain ⟨t, hl⟩ := h.2.2
  have hl : Links nestCap s all t := hl
  refine ⟨?_, calls_of hc rfl, t,
    links_keep hl rfl rfl rfl rfl (List.Perm.refl _) hl.within (fun x => x)⟩
  obtain ⟨h1, h2, h3, h4, h5, h6, h7, h8, h9, h10⟩ := hs
  constructor
  · simp
  · exact h2
  · exact h3
  · exact h4
  · exact h5
  · intro k lt
    simp only at lt
    by_cases old : k < s.batch
    · exact h6 k old
    · have g := List.getElem?_eq_getElem (show k - s.batch < s.slots.length by omega)
      have d := List.all_eq_true.1 done _ (List.mem_of_getElem? g)
      have e := (h7 _ _ g).1.1 (by simpa using d)
      rwa [show s.batch + (k - s.batch) = k by omega] at e
  · intro i x g; simp at g
  · intro i x g; simp at g
  · exact h9
  · exact h10

theorem good_refuse {nestCap : Nat} {s : State} {all : List Rec} {ran calls : List Nat}
    (h : Good nestCap ⟨s, all, ran, calls⟩) (p : Phase) (off : p ≠ .running) :
    Good nestCap ⟨{ s with phase := p }, all, ran, calls⟩ := by
  obtain ⟨hs, hc, t, hl⟩ := h
  exact ⟨steps_of hs rfl, calls_of hc rfl, t,
    links_keep hl rfl rfl rfl rfl (List.Perm.refl _) hl.within (fun x => absurd x.1 off)⟩

theorem set_last (l : List Slot) (a b : Slot) : (l ++ [a]).set l.length b = l ++ [b] := by simp

theorem take_none {w : World} (s : State) (p : Plan) (r : recs p = []) (a : runs s p = [])
    (b : nestRuns s p = []) : w.take (s, p) = ⟨s, w.all, w.ran, w.calls⟩ := by
  simp [World.take, r, a, b]

theorem good_beginStep {nestCap : Nat} {s : State} {all : List Rec} {ran calls : List Nat}
    (h : Good nestCap ⟨s, all, ran, calls⟩) (on : s.phase = .running ∧ s.stage = .steps)
    (room : s.slots.length < s.cap) (b : Begin) (kind : b.kind ≠ .nested) :
    Good nestCap (World.take ⟨s, all, ran, calls⟩ (beginStep s b)) := by
  have hs : Steps s all ran := h.1
  obtain ⟨t, hl⟩ := h.2.2
  have hl : Links nestCap s all t := hl
  have logged : ∀ r ∈ s.log, r ∈ all := by
    obtain ⟨m, _, e⟩ := hs.log; rw [e]; exact mem_take
  -- What the log lacks for the next step, no process made.
  have known : ∀ r ∈ all, ofStep r = true → r.step = s.step → r ∈ s.log :=
    fun r m o e => hs.fresh r m o (by omega)
  unfold beginStep
  simp only
  split
  · next r found =>
    have p := List.find?_some found
    simp only [Bool.and_eq_true, beq_iff_eq] at p
    have m := logged r (List.mem_of_find?_eq_some found)
    split
    · rw [take_none _ _ rfl rfl rfl]; exact good_refuse h _ (by simp)
    · next same =>
      simp only [not_or, Decidable.not_not] at same
      have ended : Ended all s.step := ⟨r, m, p.1, p.2⟩
      obtain ⟨own, mown, iown, sown⟩ := (hl.reads.began _).2 (hl.reads.ended _ ended)
      have fits := hl.reads.agree own mown r m (by simp [ofStep, iown]) (by simp [ofStep, p.1])
        (by omega)
      rw [take_none _ _ rfl rfl rfl]
      exact good_push h _ own mown iown sown (by rw [fits.1]; exact same.2.2)
        (by rw [fits.2]; exact same.1) (by simpa using ended) (by simp)
  · next noOut =>
    have fresh : ¬ Ended all s.step := by
      rintro ⟨r, m, o, e⟩
      have := List.find?_eq_none.1 noOut r (known r m (by simp [ofStep, o]) e)
      simp [o, e] at this
    split
    · next noInt =>
      split
      · rw [take_none _ _ rfl rfl rfl]; exact h
      · next go =>
        have new : ¬ Began all s.step := by
          rintro ⟨r, m, i, e⟩
          have := List.find?_eq_none.1 noInt r (known r m (by simp [ofStep, i]) e)
          simp [i, e] at this
        have := good_intent h on room (by simpa using go) new
          ⟨b.input, if s.eager && b.kind.call then 0 else s.made + 1, b.kind, .wait⟩ rfl kind
          (by intro c; simp only at c; simp [c]) b.input
        simpa [World.take, recs, runs, nestRuns] using this
    · next r found =>
      have p := List.find?_some found
      simp only [Bool.and_eq_true, beq_iff_eq] at p
      have m := logged r (List.mem_of_find?_eq_some found)
      split
      · rw [take_none _ _ rfl rfl rfl]; exact good_refuse h _ (by simp)
      · next same =>
        simp only [not_or, Decidable.not_not] at same
        split
        · next call =>
          split
          · rw [take_none _ _ rfl rfl rfl]
            exact good_push h _ r m p.1 p.2 same.2.1 same.1 (by simpa using fresh) (by simp)
          · split
            · have := good_push h ⟨b.input, resend s, b.kind, .act⟩ r m p.1 p.2
                same.2.1 same.1 (by simpa using fresh) (by simp)
              have len := hs.len
              have quiet : runs (push s ⟨b.input, resend s, b.kind, .act⟩)
                  (.run s.step) = [] := by
                have at_ : s.step - s.batch = s.slots.length := by omega
                simp [runs, push, at_, call]
              simpa [World.take, recs, quiet, nestRuns] using this
            · rw [take_none _ _ rfl rfl rfl]
              exact good_push h _ r m p.1 p.2 same.2.1 same.1 (by simpa using fresh)
                  (by simp [call])
        · next call =>
          have pushed := good_push h ⟨b.input, 0, b.kind, .act⟩ r m p.1 p.2 same.2.1 same.1
            (by simpa using fresh) (by simp)
          have len := hs.len
          have := good_outcome (s' := { push s ⟨b.input, 0, b.kind, .done⟩ with made := s.made + 1
              })
            pushed on (i := s.slots.length) (x := ⟨b.input, 0, b.kind, .act⟩)
            (by simp [push]) (by simp) ⟨s.step, .interrupted, b.kind, b.input, s.slots.length⟩
            (.inr ⟨rfl, by simpa using call⟩) (by simp [push]; omega) (by simp [push])
          simpa [World.take, recs, runs, nestRuns] using this

theorem good_skip {nestCap : Nat} {s : State} {all : List Rec} {ran calls : List Nat}
    (h : Good nestCap ⟨s, all, ran, calls⟩) : Good nestCap ⟨skipOne s, all, ran, calls⟩ := by
  have hs : Steps s all ran := h.1
  have logged : ∀ r ∈ s.log, r ∈ all := by
    obtain ⟨m, _, e⟩ := hs.log; rw [e]; exact mem_take
  unfold skipOne
  split
  · exact h
  · next r found =>
    have p := List.find?_some found
    simp only [Bool.and_eq_true, beq_iff_eq] at p
    have m := logged r (List.mem_of_find?_eq_some found)
    -- What the log lacks for the next step, no process made.
    have state : (outcomeOf s s.step).isSome = true ↔ Ended all s.step := by
      rw [outcomeOf, List.find?_isSome]
      constructor
      · rintro ⟨q, mq, o⟩
        simp only [Bool.and_eq_true, beq_iff_eq] at o
        exact ⟨q, logged q mq, o.1, o.2⟩
      · rintro ⟨q, mq, o, e⟩
        exact ⟨q, hs.fresh q mq (by simp [ofStep, o]) (by omega), by simp [o, e]⟩
    dsimp only
    split
    · next first =>
      exact good_push (good_batch h first.2) _ r m p.1 p.2 first.1 rfl
        (by simp only [← state]; split <;> simp_all) (by simp only; split <;> simp)
    · split
      · next fits =>
        exact good_push h _ r m p.1 p.2 fits rfl
          (by simp only [← state]; split <;> simp_all) (by simp only; split <;> simp)
      · exact h

theorem get_of {α : Type} {l : List α} {i : Nat} {d : α} (h : i < l.length) :
    l[i]? = some (l.getD i d) := by simp [List.getD_eq_getElem?_getD, h]

theorem get_nest {l : List Nest} {i : Nat} (h : (l.getD i {}).phase ≠ .done) :
    l[i]? = some (l.getD i {}) := by
  apply get_of
  apply Nat.lt_of_not_le; intro le
  simp [List.getD_eq_getElem?_getD, List.getElem?_eq_none le] at h

theorem good_act {nestCap : Nat} {w : World} (h : Good nestCap w) (e : Event) :
    Good nestCap (act w e) := by
  obtain ⟨s, all, ran, calls⟩ := w
  unfold act
  split
  case isFalse => exact h
  case isTrue ok =>
  have hs : Steps s all ran := h.1
  cases e with
  | begin b =>
    simp only [valid, mayBegin, Bool.and_eq_true, decide_eq_true_eq] at ok
    obtain ⟨⟨⟨⟨on1, on2⟩, _⟩, most⟩, kind⟩ := ok
    simp only [step, begin]
    cases j : b.joins with
    | true =>
      simp only [j, ite_true, Bool.and_eq_true, decide_eq_true_eq] at most ⊢
      exact good_beginStep h ⟨on1, on2⟩ most.2 b kind
    | false =>
      simp only [j, Bool.false_eq_true, ite_false, Bool.and_eq_true, decide_eq_true_eq] at most ⊢
      exact good_beginStep (good_batch h most.2) ⟨on1, on2⟩ most.1 b kind
  | result k =>
    simp only [valid, Bool.and_eq_true, decide_eq_true_eq] at ok
    obtain ⟨⟨⟨⟨⟨on1, on2⟩, low⟩, high⟩, acts⟩, _⟩ := ok
    have g : s.slots[k - s.batch]? = some (s.slots.getD (k - s.batch) {}) :=
      get_of (by have := hs.len; omega)
    exact good_outcome h ⟨on1, on2⟩ g (by rw [acts]; simp)
      ⟨k, .result, (s.slots.getD (k - s.batch) {}).kind, (s.slots.getD (k - s.batch) {}).input,
        k - s.batch⟩ (.inl rfl) (by simp only; congr; omega) rfl |> fun x => by
          simpa [World.take, step, recs, runs, nestRuns] using x
  | finish =>
    simpa [World.take, step, recs, runs, nestRuns] using good_finish h ok
  | skip =>
    simp only [step]; rw [take_none _ _ rfl rfl rfl]
    have all_ : ∀ n, Good nestCap ⟨skipAll s n, all, ran, calls⟩ := by
      intro n
      induction n with
      | zero => exact h
      | succ n ih => exact good_skip ih
    exact all_ _
  | stored =>
    simp only [valid, decide_eq_true_eq] at ok
    have more : Good nestCap ⟨{ s with stored := s.stored + 1 }, all, ran, calls⟩ := by
      have hc : Calls s all calls := h.2.1
      obtain ⟨t, hl⟩ := h.2.2
      refine ⟨?_, ?_, t, links_keep hl rfl rfl rfl rfl (List.Perm.refl _) hl.within (fun x => x)⟩
      · obtain ⟨h1, h2, h3, ⟨m, h4, h5⟩, h6, h7, h8, h9, h10, h11⟩ := hs
        exact ⟨h1, h2, ok, ⟨m, by simp only; omega, h5⟩, h6, h7, h8, h9,
          fun k m => began_mono (take_mono (Nat.le_succ _)) (h10 k m), h11⟩
      · obtain ⟨h1, h2, h3, h4, h5⟩ := hc
        exact ⟨h1, h2, h3, fun o m => nested_mono (take_mono (Nat.le_succ _)) (h4 o m), h5⟩
    simp only [step]
    split
    · rw [take_none _ _ rfl rfl rfl]; exact more
    · split
      · split <;> (rw [take_none _ _ rfl rfl rfl]; exact more)
      · exact good_next more
  | pump =>
    simp only [step]
    split
    · rw [take_none _ _ rfl rfl rfl]; exact h
    · exact good_next h
  | ended =>
    simp only [step]; rw [take_none _ _ rfl rfl rfl]; exact good_refuse h _ (by simp)
  | nest slot k =>
    simp only [valid, mayNest, Bool.and_eq_true, decide_eq_true_eq, Bool.not_eq_true'] at ok
    obtain ⟨⟨⟨⟨⟨⟨on1, on2⟩, _⟩, begun⟩, go⟩, lt⟩, free⟩ := ok
    simpa [World.take, step, recs, runs, nestRuns, nestRec] using
      good_nest h ⟨on1, on2⟩ go begun (get_of lt) free
  | nest_result slot =>
    simp only [valid, Bool.and_eq_true, decide_eq_true_eq] at ok
    obtain ⟨⟨⟨⟨on1, on2⟩, _⟩, acts⟩, _⟩ := ok
    have op : (s.nests.getD slot {}).phase ≠ .done := by rw [acts]; simp
    simpa [World.take, step, endNest, recs, runs, nestRuns] using
      good_nested h ⟨on1, on2⟩ (get_nest op) op (.inl rfl) s.cut
  | nest_cancel slot =>
    simp only [valid, Bool.and_eq_true, decide_eq_true_eq] at ok
    obtain ⟨⟨⟨on1, on2⟩, _⟩, op⟩ := ok
    simpa [World.take, step, endNest, recs, runs, nestRuns] using
      good_nested h ⟨on1, on2⟩ (get_nest op) op (.inr rfl) s.cut
  | recover =>
    simp only [valid, Bool.and_eq_true, decide_eq_true_eq] at ok
    simp only [step]
    split
    · rw [take_none _ _ rfl rfl rfl]; exact h
    · split
      · rw [take_none _ _ rfl rfl rfl]; exact h
      · next i found =>
        obtain ⟨lt, p, _⟩ := List.findIdx?_eq_some_iff_getElem.1 found
        have g : s.nests[i]? = some (s.nests.getD i {}) := get_of lt
        have op : (s.nests.getD i {}).phase ≠ .done := by
          have : s.nests.getD i {} = s.nests[i] := by simp [List.getD_eq_getElem?_getD, lt]
          rw [this]; simp only [decide_eq_true_eq] at p; rw [p]; simp
        simpa [World.take, endNest, recs, runs, nestRuns] using
          good_nested h ok g op (.inr rfl) (s.cut - 1)
  | cancel =>
    simp only [valid, Bool.and_eq_true, decide_eq_true_eq] at ok
    simp only [step]
    split
    · rw [take_none _ _ rfl rfl rfl]; exact h
    · next go =>
      simp only [not_or, Decidable.not_not, Bool.not_eq_true] at go
      simpa [World.take, recs, runs, nestRuns] using good_cancel h ⟨ok.1, go.2⟩ ok.2 go.1
  | yield k quiet =>
    simp only [step]
    split
    · rw [take_none _ _ rfl rfl rfl]; exact h
    · rw [take_none _ _ rfl rfl rfl]; exact good_refuse h _ (by simp)

/-! ## Crashes -/

theorem reads_more {cap nestCap : Nat} (l' : List Rec) {l : List Rec} {s t : Scan}
    (h : Reads cap nestCap l s) (f : s.slots = [] → s.batch = 0)
    (ok : l'.foldlM (scan cap) s = some t) :
    Reads cap nestCap (l ++ l') t ∧ (t.slots = [] → t.batch = 0) := by
  induction l' generalizing l s with
  | nil => simp at ok; subst ok; simpa using ⟨h, f⟩
  | cons r rs ih =>
    rw [List.foldlM_cons] at ok
    cases e : scan cap s r with
    | none => rw [e] at ok; simp at ok
    | some u =>
      rw [e] at ok
      have := ih (reads_scan h r e) (scan_full f e) (by simpa using ok)
      simpa using this

theorem reads_all {cap nestCap : Nat} {l : List Rec} {t : Scan}
    (ok : scanAll cap nestCap l = some t) :
    Reads cap nestCap l t ∧ (t.slots = [] → t.batch = 0) := by
  simpa using reads_more l (scan_nil nestCap cap) (by simp) ok

/-- `scan` accepts each start of a log it accepts. -/
theorem scan_start {cap nestCap : Nat} {l l' : List Rec} {t : Scan}
    (ok : scanAll cap nestCap (l ++ l') = some t) :
    ∃ u, scanAll cap nestCap l = some u ∧ l'.foldlM (scan cap) u = some t := by
  unfold scanAll at *
  rw [List.foldlM_append] at ok
  cases e : l.foldlM (scan cap) { nests := List.replicate nestCap {} } with
  | none => rw [e] at ok; simp at ok
  | some u => rw [e] at ok; exact ⟨u, rfl, by simpa using ok⟩

/-- A crash leaves a log that the next process reads, wherever it cuts the records. -/
theorem crash_reads {nestCap : Nat} {w : World} (h : Good nestCap w) (kept : Nat) :
    ∃ s, fold w.s.cap w.s.nests.length (w.all.take kept) = some s := by
  obtain ⟨_, _, t, hl⟩ := h
  have ok := hl.scan
  rw [← List.take_append_drop kept w.all] at ok
  obtain ⟨u, e, _⟩ := scan_start ok
  simp only [fold, hl.width, e, Option.map_some]
  exact ⟨_, rfl⟩

theorem good_move {nestCap : Nat} {w : World} (h : Good nestCap w) (m : Move) :
    Good nestCap (move w m) := by
  cases m with
  | act e => exact good_act h e
  | crash kept eager =>
    simp only [move]
    split
    · exact h
    · next enough =>
      split
      · exact h
      · next s found =>
        obtain ⟨hs, hc, t, hl⟩ := h
        simp only [fold, Option.map_eq_some_iff] at found
        obtain ⟨u, ok, e⟩ := found
        rw [hl.width] at ok
        obtain ⟨r, f⟩ := reads_all ok
        have keep : w.s.stored ≤ kept := by omega
        have same : (w.all.take kept).take (w.all.take kept).length = w.all.take kept :=
          List.take_length
        have grow : ∀ q ∈ w.all.take w.s.stored, q ∈ (w.all.take kept).take
            (w.all.take kept).length := by
          rw [same]; exact take_mono keep
        subst e
        refine ⟨?_, ?_, u, ok, r, f, r.slotsOf, rfl, rfl, List.Perm.refl _, Nat.zero_le _, ?_⟩
        · constructor
          · rfl
          · rfl
          · exact Nat.le_refl _
          · exact ⟨_, Nat.le_refl _, same.symm⟩
          · intro q m _ _; exact m
          · intro k lt; exact absurd lt (Nat.not_lt_zero _)
          · intro i x g; simp at g
          · intro i x g; simp at g
          · intro k m; exact began_mono grow (hs.acted k m)
          · exact hs.once
        · constructor
          · intro i n g wait; exact absurd wait (r.quiet i n g)
          · exact r.known
          · exact r.apart
          · intro o m; exact nested_mono grow (hc.acted o m)
          · exact hc.once
        · intro c; simp [c]

theorem good_start (cap nestCap : Nat) (eager : Bool) : Good nestCap (start cap nestCap eager) := by
  have none : keys (List.replicate nestCap ({} : Nest)) = [] := by
    simp [keys, List.flatMap_replicate, Nest.key]
  refine ⟨?_, ?_, { nests := List.replicate nestCap {} }, rfl, scan_nil _ _, by simp,
    by simp [start], rfl, rfl, List.Perm.refl _, Nat.zero_le _, by simp⟩
  · constructor <;> simp [start]
  · constructor <;> simp [start, List.getElem?_replicate]
    all_goals (intros; subst_vars; simp_all)

theorem good_run {nestCap : Nat} (ms : List Move) {w : World} (h : Good nestCap w) :
    Good nestCap (run w ms) := by
  induction ms generalizing w with
  | nil => exact h
  | cons m ms ih => exact ih (good_move h m)

/-! ## The laws -/

section
variable (cap nestCap : Nat) (eager : Bool) (ms : List Move)

/-- J4: no tool call runs twice, top-level or nested, whatever crashes come between. -/
theorem tool_at_most_once :
    (run (start cap nestCap eager) ms).ran.Nodup ∧ (run (start cap nestCap eager) ms).calls.Nodup :=
  have h := good_run ms (good_start cap nestCap eager)
  ⟨h.1.once, h.2.1.once⟩

/-- J3: the store holds the intent of each tool call that ran. -/
theorem intent_before_effect :
    let w := run (start cap nestCap eager) ms
    (∀ k ∈ w.ran, Began (w.all.take w.s.stored) k) ∧
      ∀ o ∈ w.calls, Nested (w.all.take w.s.stored) o :=
  have h := good_run ms (good_start cap nestCap eager)
  ⟨h.1.acted, h.2.1.acted⟩

/-- J8 rests on this: a restart always reads its log, wherever the crash cut it. -/
theorem restart_reads (kept : Nat) :
    let w := run (start cap nestCap eager) ms
    ∃ s, fold w.s.cap w.s.nests.length (w.all.take kept) = some s :=
  crash_reads (good_run ms (good_start cap nestCap eager)) kept

end

theorem begin_runs (s : State) (b : Begin) (k : Nat) (len : s.step = s.batch + s.slots.length) :
    (beginStep s b).2 = .run k → ∃ (i : Nat) (x : Slot),
      (beginStep s b).1.slots[i]? = some x ∧ x.phase = .act ∧ k = (beginStep s b).1.batch + i := by
  unfold beginStep
  simp only
  repeat' split
  all_goals intro e
  all_goals simp at e
  subst e
  exact ⟨s.slots.length, _, List.getElem?_concat_length, rfl, len⟩

/-- J5: a step that acts, a model call too, has no outcome in the log. -/
theorem acts_without_outcome {nestCap : Nat} {w : World} (h : Good nestCap w) (e : Event) (k : Nat)
    (ok : valid w.s e = true) (acts : (step w.s e).2 = .run k) :
    ¬ Ended (w.take (step w.s e)).all k := by
  have h' := good_act h e
  simp only [act, ok, ite_true] at h'
  -- The slot of `k` acts in the state after `e`, and an acting slot has no outcome.
  have slot : ∃ (i : Nat) (x : Slot), (step w.s e).1.slots[i]? = some x ∧ x.phase = .act ∧
      k = (step w.s e).1.batch + i := by
    have nextRuns : ∀ s : State, (next s).2 = .run k → ∃ (i : Nat) (x : Slot),
        (next s).1.slots[i]? = some x ∧ x.phase = .act ∧ k = (next s).1.batch + i := by
      intro s e
      unfold next at *
      split at e
      · next i found =>
        obtain ⟨lt, _, _⟩ := List.findIdx?_eq_some_iff_getElem.1 found
        simp at e
        exact ⟨i, _, List.getElem?_set_self lt, rfl, e.symm⟩
      · split at e <;> simp at e
    cases e with
    | begin b =>
      simp only [step, begin] at acts ⊢
      cases j : b.joins <;> simp only [j, Bool.false_eq_true, ite_false, ite_true] at acts ⊢
      · exact begin_runs _ b k (by simp) acts
      · exact begin_runs _ b k h.1.len acts
    | stored =>
      revert acts; simp only [step]
      split
      · intro e; simp at e
      · split
        · split <;> (intro e; simp at e)
        · exact nextRuns _
    | pump =>
      revert acts; simp only [step]
      split
      · intro e; simp at e
      · exact nextRuns _
    | recover => simp only [step, endNest] at acts; repeat' split at acts <;> simp at acts
    | cancel => simp only [step] at acts; split at acts <;> simp at acts
    | yield k quiet => simp only [step] at acts; split at acts <;> simp at acts
    | _ => simp [step, endNest] at acts
  obtain ⟨i, x, g, a, rfl⟩ := slot
  intro bad
  have := (h'.1.slots i x g).1.2 bad
  rw [a] at this; cases this

/-! What holds of every log that this core wrote, since `scan` accepts it. -/

theorem scans_at {cap nestCap : Nat} {l l' : List Rec} {r : Rec} {t : Scan}
    (ok : scanAll cap nestCap (l ++ r :: l') = some t) :
    ∃ u v, scanAll cap nestCap l = some u ∧ scan cap u r = some v ∧
      l'.foldlM (scan cap) v = some t := by
  obtain ⟨u, a, b⟩ := scan_start ok
  rw [List.foldlM_cons] at b
  cases e : scan cap u r with
  | none => rw [e] at b; simp at b
  | some v => rw [e] at b; exact ⟨u, v, a, e, by simpa using b⟩

/-- J7 and J14: the finished record is the last, and every step with an intent has its outcome. -/
theorem finished_is_last {nestCap : Nat} {w : World} (h : Good nestCap w) (l l' : List Rec)
    (r : Rec)
    (log : w.all = l ++ r :: l') (fin : r.type = .finished) :
    l' = [] ∧ ∀ k, Began l k → Ended l k := by
  obtain ⟨_, _, t, hl⟩ := h
  have ok := hl.scan
  rw [log] at ok
  obtain ⟨u, v, a, b, c⟩ := scans_at ok
  have hu := (reads_all a).1
  simp only [scan, fin] at b
  split at b
  · simp at b
  · split at b
    · simp at b
    · next cond =>
      simp only [not_or, Decidable.not_not, Bool.not_eq_false] at cond
      simp at b
      constructor
      · cases l' with
        | nil => rfl
        | cons q qs => rw [← b, List.foldlM_cons] at c; simp [scan] at c
      · intro k m
        have lt := (hu.began k).1 m
        by_cases old : k < u.batch
        · exact hu.before k old
        · have g := List.getElem?_eq_getElem (show k - u.batch < u.slots.length by
            simp [Scan.total] at lt; omega)
          have := (hu.slots _ _ g).1 (settled_all cond.2.2.1 _ _ g)
          rwa [show u.batch + (k - u.batch) = k by omega] at this

/-- J9: a step's intent follows the intents of all steps before it, and the outcomes of all steps
before its batch. -/
theorem batch_in_order {nestCap : Nat} {w : World} (h : Good nestCap w) (l l' : List Rec) (r : Rec)
    (log : w.all = l ++ r :: l') (int : isIntent r = true) :
    (∀ k, k < r.step → Began l k) ∧ (∀ k, k < r.step - r.offset → Ended l k) := by
  obtain ⟨_, _, t, hl⟩ := h
  have ok := hl.scan
  rw [log] at ok
  obtain ⟨u, v, a, b, _⟩ := scans_at ok
  have hu := (reads_all a).1
  obtain ⟨kind, ty⟩ := kind_of int
  simp only [scan, ty] at b
  -- An intent takes the place after the open batch, so its offset is the batch's length.
  have fits : ∀ s : Scan, scanStep w.s.cap s r = some v → r.offset = s.slots.length := by
    intro s e
    unfold scanStep at e
    split at e
    · simp at e
    · split at e
      · assumption
      · split at e
        · simp at e
        · simp [ty] at e
  repeat' split at b
  all_goals first
    | (simp at b; done)
    | exact absurd (by assumption) kind
    | skip
  · have len := fits _ b
    exact ⟨fun k lt => (hu.began k).2 (by simp [Scan.total]; omega),
      fun k lt => hu.before k (by omega)⟩
  · next cond =>
    simp only [not_or, Decidable.not_not, Bool.not_eq_false] at cond
    have len := fits _ b
    simp only [List.length_nil] at len
    exact ⟨fun k lt => (hu.began k).2 (by omega),
      fun k lt => (reads_batch hu cond.2).before k (by simp only; omega)⟩

/-- J12: no intent follows the cancelling record. -/
theorem cancel_holds {nestCap : Nat} {w : World} (h : Good nestCap w) (l l' : List Rec) (r : Rec)
    (log : w.all = l ++ r :: l') (can : r.type = .cancelling) : ∀ q ∈ l', q.type ≠ .intent := by
  obtain ⟨_, _, t, hl⟩ := h
  have ok := hl.scan
  intro q m int
  obtain ⟨a, b, e⟩ := List.append_of_mem m
  rw [log, e, show l ++ r :: (a ++ q :: b) = (l ++ r :: a) ++ q :: b by simp] at ok
  obtain ⟨u, v, x, y, _⟩ := scans_at ok
  have : u.cancelling = true := (reads_all x).1.cancels.2 ⟨r, by simp, can⟩
  simp [scan, int, this] at y

/-! No step or nested call acts in a process that opened a cancelled turn. -/

/-- A cancelled turn in which nothing waits to act. -/
structure Quiet (s : State) : Prop where
  cancelled : s.cancelling = true
  slots : ∀ x ∈ s.slots, x.phase ≠ .wait
  nests : ∀ n ∈ s.nests, n.phase ≠ .wait

theorem quiet_next {s : State} (h : Quiet s) : next s = (s, .none) := by
  have a : s.slots.findIdx? (fun x => x.phase = .wait && ready s x) = none :=
    List.findIdx?_eq_none_iff.2 fun x m => by simp [h.slots x m]
  have b : s.nests.findIdx? (fun n => n.phase = .wait && decide (n.barrier ≤ s.stored)) = none :=
    List.findIdx?_eq_none_iff.2 fun n m => by simp [h.nests n m]
  simp only [next, a, b]

theorem quiet_end {s : State} (h : Quiet s) (i : Nat) (t : Ty) : Quiet (endNest s i t).1 :=
  ⟨h.cancelled, h.slots, fun n m => by
    rcases List.mem_or_eq_of_mem_set m with m | rfl
    · exact h.nests n m
    · simp⟩

theorem quiet_begin {s : State} (h : Quiet s) (b : Begin) :
    Quiet (beginStep s b).1 ∧ ∀ k, (beginStep s b).2 ≠ .run k ∧ (beginStep s b).2 ≠ .run_nested
        k := by
  have add : ∀ x : Slot, x.phase ≠ .wait → ∀ y ∈ s.slots ++ [x], y.phase ≠ .wait := by
    intro x p y m
    rcases List.mem_append.1 m with m | m
    · exact h.slots y m
    · simp at m; rwa [m]
  unfold beginStep
  simp only [h.cancelled, ite_true]
  repeat' split
  all_goals refine ⟨⟨by simp [push, h.cancelled], ?_, h.nests⟩, by simp⟩
  all_goals first
    | exact h.slots
    | exact add _ (by simp)

theorem quiet_skip {s : State} (h : Quiet s) : Quiet (skipOne s) := by
  unfold skipOne
  dsimp only
  repeat' split
  all_goals first
    | exact h
    | refine ⟨h.cancelled, fun x m => ?_, h.nests⟩
      simp only [push, List.mem_append, List.mem_singleton, List.not_mem_nil, false_or] at m
      first
        | (subst m; simp)
        | (rcases m with m | m
           · exact h.slots x m
           · subst m; simp)

theorem quiet_step {s : State} (h : Quiet s) (e : Event) (ok : valid s e = true) :
    Quiet (step s e).1 ∧ ∀ k, (step s e).2 ≠ .run k ∧ (step s e).2 ≠ .run_nested k := by
  cases e with
  | begin b =>
    simp only [step, begin]
    split
    · exact quiet_begin h b
    · exact quiet_begin (s := { s with batch := s.step, slots := [] })
        ⟨h.cancelled, by simp, h.nests⟩ b
  | result k =>
    refine ⟨⟨h.cancelled, fun x m => ?_, h.nests⟩, by simp [step]⟩
    rcases List.mem_or_eq_of_mem_set m with m | rfl
    · exact h.slots x m
    · simp
  | skip =>
    refine ⟨?_, by simp [step]⟩
    have all_ : ∀ n, Quiet (skipAll s n) := by
      intro n
      induction n with
      | zero => exact h
      | succ n ih => exact quiet_skip ih
    exact all_ _
  | stored =>
    have h' : Quiet { s with stored := s.stored + 1 } := ⟨h.cancelled, h.slots, h.nests⟩
    simp only [step]
    split
    · exact ⟨h', by simp⟩
    · split
      · exact ⟨h', by intro k; split <;> simp⟩
      · rw [quiet_next h']; exact ⟨h', by simp⟩
  | pump =>
    simp only [step]
    split
    · exact ⟨h, by simp⟩
    · rw [quiet_next h]; exact ⟨h, by simp⟩
  | nest slot k => simp [valid, mayNest, h.cancelled] at ok
  | nest_result slot => exact ⟨quiet_end h slot _, by simp [step, endNest]⟩
  | nest_cancel slot => exact ⟨quiet_end h slot _, by simp [step, endNest]⟩
  | recover =>
    simp only [step]
    split
    · exact ⟨h, by simp⟩
    · split
      · exact ⟨h, by simp⟩
      · exact ⟨quiet_end (s := { s with cut := s.cut - 1 }) ⟨h.cancelled, h.slots, h.nests⟩ _ _,
          by simp [endNest]⟩
  | cancel => simp only [step, h.cancelled, true_or, ite_true]; exact ⟨h, by simp⟩
  | yield k quiet =>
    simp only [step, h.cancelled, true_or, or_true, ite_true]; exact ⟨h, by simp⟩
  | finish => exact ⟨⟨h.cancelled, h.slots, h.nests⟩, by simp [step]⟩
  | ended => exact ⟨⟨h.cancelled, h.slots, h.nests⟩, by simp [step]⟩

/-- `s` after `es`, without the events that the host may not send. -/
def play (s : State) (es : List Event) : State :=
  es.foldl (fun s e => if valid s e then (step s e).1 else s) s

/-- J12: in a process that opened a cancelled turn, no step and no nested call acts, whatever
events come. -/
theorem cancelled_restart_acts_not {cap nestCap : Nat} {log : List Rec} {s : State}
    (found : fold cap nestCap log = some s) (c : s.cancelling = true) (es : List Event)
        (e : Event) :
    let t := play s es
    valid t e = true → ∀ k, (step t e).2 ≠ .run k ∧ (step t e).2 ≠ .run_nested k := by
  intro t ok
  have start : Quiet s := by
    simp only [fold, Option.map_eq_some_iff] at found
    obtain ⟨u, scanned, e⟩ := found
    subst e
    refine ⟨c, by simp, fun n m => ?_⟩
    obtain ⟨i, g⟩ := List.mem_iff_getElem?.1 m
    exact (reads_all scanned).1.quiet i n g
  have all : ∀ (es : List Event) (s : State), Quiet s →
      Quiet (play s es) := by
    intro es
    induction es with
    | nil => intro s h; exact h
    | cons e es ih =>
      intro s h
      apply ih
      dsimp only
      split
      · next v => exact (quiet_step h e v).1
      · exact h
  exact (quiet_step (all es s start) e ok).2

/-! A restart ends each nested call a crash cut off before any step of the turn begins. -/

/-- The turn a restart opened, before its first step: `cut` counts the calls still to end. -/
structure Fresh (s : State) : Prop where
  slots : s.slots = []
  cut : s.cut = openCount s.nests
  nests : ∀ n ∈ s.nests, n.phase ≠ .wait

theorem fresh_step {s : State} (h : Fresh s) (e : Event) (ok : valid s e = true) :
    ((∃ b, e = .begin b) ∨ e = .skip ∨ ∃ slot k, e = .nest slot k) ∧ openCount s.nests = 0 ∨
      Fresh (step s e).1 := by
  have idle : ∀ m, Fresh { s with stored := m } := fun m => ⟨h.slots, h.cut, h.nests⟩
  have still : ∀ m, next { s with stored := m } = ({ s with stored := m }, .none) := by
    intro m
    have b : s.nests.findIdx? (fun n => n.phase = .wait && decide (n.barrier ≤ m)) = none :=
      List.findIdx?_eq_none_iff.2 fun n m => by simp [h.nests n m]
    simp only [next, h.slots, List.findIdx?_nil, b]
  have closed : s.cut = 0 → ∀ slot, (s.nests.getD slot {}).phase = .done := by
    intro c slot
    have none := List.countP_eq_zero.1 (h.cut ▸ c : openCount s.nests = 0)
    cases g : s.nests[slot]? with
    | none => simp [g]
    | some n => simpa [g] using none n (List.mem_of_getElem? g)
  cases e with
  | begin b =>
    simp only [valid, mayBegin, Bool.and_eq_true, decide_eq_true_eq] at ok
    exact .inl ⟨.inl ⟨b, rfl⟩, h.cut ▸ ok.1.1.2⟩
  | nest slot k =>
    simp only [valid, mayNest, Bool.and_eq_true, decide_eq_true_eq] at ok
    exact .inl ⟨.inr (.inr ⟨slot, k, rfl⟩), h.cut ▸ ok.1.1.1.1.2⟩
  | result k => simp [valid, h.slots] at ok
  | yield k quiet => simp [valid, h.slots] at ok
  | nest_result slot =>
    simp only [valid, Bool.and_eq_true, decide_eq_true_eq] at ok
    have := closed ok.1.1.2 slot
    rw [ok.1.2] at this; cases this
  | nest_cancel slot =>
    simp only [valid, Bool.and_eq_true, decide_eq_true_eq] at ok
    exact absurd (closed ok.1.2 slot) (by simpa using ok.2)
  | stored =>
    right
    simp only [step]
    split
    · exact idle _
    · split
      · exact idle _
      · rw [still]; exact idle _
  | pump =>
    right
    simp only [step]
    split
    · exact h
    · rw [show s = { s with stored := s.stored } from rfl, still]; exact h
  | recover =>
    right
    simp only [step]
    split
    · exact h
    · split
      · exact h
      · next i found =>
        obtain ⟨lt, act, _⟩ := List.findIdx?_eq_some_iff_getElem.1 found
        refine ⟨h.slots, ?_, fun n m => ?_⟩
        · simp only [endNest, openCount]
          rw [List.countP_set lt, h.cut]
          simp at act
          simp [act, openCount]
        · rcases List.mem_or_eq_of_mem_set m with m | rfl
          · exact h.nests n m
          · simp
  | cancel => right; simp only [step]; split <;> exact ⟨h.slots, h.cut, h.nests⟩
  | skip =>
    simp only [valid, Bool.and_eq_true, decide_eq_true_eq] at ok
    exact .inl ⟨.inr (.inl rfl), h.cut ▸ ok.2⟩
  | finish => exact .inr ⟨h.slots, h.cut, h.nests⟩
  | ended => exact .inr ⟨h.slots, h.cut, h.nests⟩

/-- J10: a restart begins or skips its first step, and begins its first nested call, only once each
nested call that a crash cut off has its interrupted record. -/
theorem cut_calls_end_first {cap nestCap : Nat} {log : List Rec} {s : State}
    (found : fold cap nestCap log = some s) (es : List Event) (e : Event)
    (none : ∀ x ∈ es, (∀ b, x ≠ .begin b) ∧ x ≠ .skip ∧ ∀ slot k, x ≠ .nest slot k) :
    let t := play s es
    valid t e = true → ((∃ b, e = .begin b) ∨ e = .skip ∨ ∃ slot k, e = .nest slot k) →
      openCount t.nests = 0 := by
  intro t ok first
  have start : Fresh s := by
    simp only [fold, Option.map_eq_some_iff] at found
    obtain ⟨u, scanned, e⟩ := found
    subst e
    refine ⟨rfl, rfl, fun n m => ?_⟩
    obtain ⟨i, g⟩ := List.mem_iff_getElem?.1 m
    exact (reads_all scanned).1.quiet i n g
  have all : ∀ (es : List Event) (s : State), Fresh s →
      (∀ x ∈ es, (∀ b, x ≠ .begin b) ∧ x ≠ .skip ∧ ∀ slot k, x ≠ .nest slot k) →
      Fresh (play s es) := by
    intro es
    induction es with
    | nil => intro s h _; exact h
    | cons e es ih =>
      intro s h none
      refine ih _ ?_ fun x m => none x (List.mem_cons_of_mem _ m)
      dsimp only
      split
      · next v =>
        rcases fresh_step h e v with ⟨w, _⟩ | w
        · have := none e List.mem_cons_self
          rcases w with ⟨b, w⟩ | w | ⟨slot, k, w⟩
          · exact absurd w (this.1 b)
          · exact absurd w this.2.1
          · exact absurd w (this.2.2 slot k)
        · exact w
      · exact h
  have h : Fresh t := all es s start none
  have := h.cut
  rcases first with ⟨b, rfl⟩ | rfl | ⟨slot, k, rfl⟩
  · simp only [valid, mayBegin, Bool.and_eq_true, decide_eq_true_eq] at ok
    rw [← this]; exact ok.1.1.2
  · simp only [valid, Bool.and_eq_true, decide_eq_true_eq] at ok
    rw [← this]; exact ok.2
  · simp only [valid, mayNest, Bool.and_eq_true, decide_eq_true_eq] at ok
    rw [← this]; exact ok.1.1.1.1.2
