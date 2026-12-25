/-
One delegated command, for any files, any edits of the cell, any number of checkpoints and any
number of crashes. `Delegate.tla` holds one file and two crashes, so this file is the proof
beyond those bounds.

`step` is `src/core/delegate.zig`, rule for rule. `World` adds the journal's checkpoint, the hand and
the sandbox's files, and it changes the call only through `step`. `merge` is Zembed's merge of one
apply, path by path: what a landing writes, keeps and refuses. `tests/labs/delegate_model_lab.zig`
compares `step` with the Zig core.
-/

inductive Phase where
  | idle | based | sent | ran | saved | landed | unknown
  deriving DecidableEq, Repr

inductive Outcome where
  | none | ok | conflict | unknown
  deriving DecidableEq, Repr

inductive Stored where
  | none | intent | result | interrupted
  deriving DecidableEq, Repr

structure State where
  phase : Phase := .idle
  outcome : Outcome := .none
  stored : Stored := .none
  deriving DecidableEq

inductive Event where
  | pass | stored_intent | replied | stored_result | answered
  | applied (committed : Bool)
  | restarted (settled : Outcome)

inductive Plan where
  | none | write_base | send | save | answer | apply
  | settle (outcome : Outcome)
  | interrupt
  deriving DecidableEq

/-! ## The core -/

/-- What a restart does with the records of the call. -/
def restart (s : State) (settled : Outcome) : State × Plan :=
  match s.stored with
  | .none => ({ s with phase := .idle, outcome := .none }, .none)
  | .intent => ({ phase := .unknown, outcome := .unknown, stored := .interrupted }, .interrupt)
  | .interrupted => ({ s with phase := .unknown, outcome := .unknown }, .none)
  | .result =>
    if settled = .none then ({ s with phase := .saved, outcome := .none }, .answer)
    else ({ s with phase := .landed, outcome := settled }, .none)

def step (s : State) : Event → State × Plan
  | .pass => if s.phase = .idle then ({ s with phase := .based }, .write_base) else (s, .none)
  | .stored_intent =>
    if s.phase = .based then ({ s with phase := .sent, stored := .intent }, .send) else (s, .none)
  | .replied => if s.phase = .sent then ({ s with phase := .ran }, .save) else (s, .none)
  | .stored_result =>
    if s.phase = .ran then ({ s with phase := .saved, stored := .result }, .answer) else (s, .none)
  | .answered => if s.phase = .saved then (s, .apply) else (s, .none)
  | .applied committed =>
    let outcome := if committed then Outcome.ok else .conflict
    if s.phase = .saved then ({ s with phase := .landed, outcome }, .settle outcome) else (s, .none)
  | .restarted settled => restart s settled

/-! ## The landing

`was` is the base, `next` the command's tree and `ours` the sandbox now. A content is anything a path
can show, so an absent file is one too. -/

section Merge

variable {Path Content : Type}

open Classical in
/-- The files after an apply, or nothing when one path refuses them all. -/
noncomputable def merge (was next ours : Path → Content) : Option (Path → Content) :=
  if ∃ p, next p ≠ was p ∧ ours p ≠ was p ∧ ours p ≠ next p then none
  else some fun p => if next p = was p then ours p else next p

variable {was next ours files : Path → Content}

/-- G4: an edit that the cell made after the base survives. -/
theorem merge_keeps_newer (h : merge was next ours = some files) {p : Path}
    (newer : ours p ≠ was p) : files p = ours p := by
  unfold merge at h
  split at h
  · cases h
  · cases h; grind

/-- G4: a path that the command left alone shows what the sandbox showed. -/
theorem merge_leaves (h : merge was next ours = some files) {p : Path}
    (left : next p = was p) : files p = ours p := by
  unfold merge at h
  split at h
  · cases h
  · cases h; grind

/-- G3: a landing writes every edit of the command. -/
theorem merge_lands (h : merge was next ours = some files) {p : Path}
    (edit : next p ≠ was p) : files p = next p := by
  unfold merge at h
  split at h
  · cases h
  · cases h; grind

/-- G3: a landing refuses exactly when both sides changed one path in two ways. -/
theorem merge_refuses : merge was next ours = none ↔
    ∃ p, next p ≠ was p ∧ ours p ≠ was p ∧ ours p ≠ next p := by
  unfold merge
  split <;> simp_all

/-- A command over files that the cell left alone never conflicts, and its tree lands as it is. -/
theorem merge_alone : merge was next was = some next := by
  unfold merge
  rw [ite_eq_right (by grind)]
  congr 1; funext p; grind

/-- A landing that repeats over its own files changes nothing. -/
theorem merge_again (h : merge was next ours = some files) : merge was next files = some files := by
  have lands := fun p => @merge_lands _ _ _ _ _ _ h p
  unfold merge
  rw [ite_eq_right (by grind)]
  congr 1; funext p; grind

end Merge

/-! ## The world -/

/-- A sandbox: its files, and what its cell read of the call. -/
structure Box (Path Content : Type) where
  files : Path → Content
  /-- `none` until the call settles. -/
  read : Outcome := .none
  /-- The command's changes are in the files. -/
  hand : Bool := false

/-- What the command did: the files it started from and the files it left. -/
structure Reply (Path Content : Type) where
  base : Path → Content
  tree : Path → Content

structure World (Path Content : Type) where
  call : State := {}
  box : Box Path Content
  /-- The latest stored checkpoint. -/
  checkpoint : Box Path Content
  /-- The base of the call that the brain wrote last. -/
  base : Path → Content
  reply : Option (Reply Path Content) := none
  /-- The hand holds the request and has not run it. The hand outlives the brain. -/
  inflight : Bool := false
  runs : Nat := 0
  crashes : Nat := 0

inductive Move (Path Content : Type) where
  | pass | intent
  /-- The hand runs the command, which leaves `tree`. -/
  | run (tree : Path → Content)
  | save | land
  /-- The cell writes any files at any time. -/
  | edit (files : Path → Content)
  /-- Another call of the cell stores a newer checkpoint. -/
  | mark
  | crash

namespace World

variable {Path Content : Type}

/-- The landing of a saved reply, all of it or none. -/
noncomputable def land (w : World Path Content) (r : Reply Path Content) : World Path Content :=
  match merge r.base r.tree w.box.files with
  | none =>
    { w with call := (step w.call (.applied false)).1, box := { w.box with read := .conflict } }
  | some files =>
    { w with call := (step w.call (.applied true)).1, box := { files, read := .ok, hand := true } }

noncomputable def move (w : World Path Content) : Move Path Content → World Path Content
  | .pass =>
    let (call, plan) := step w.call .pass
    if plan = .write_base then { w with call, base := w.box.files } else w
  | .intent =>
    let (call, plan) := step w.call .stored_intent
    if plan = .send then { w with call, checkpoint := w.box, inflight := true } else w
  | .run tree =>
    if w.inflight = false then w
    else
      let ran := { w with inflight := false, runs := w.runs + 1 }
      let (call, plan) := step w.call .replied
      if plan = .save then { ran with call, reply := some { base := w.base, tree } } else ran
  | .save => { w with call := (step w.call .stored_result).1 }
  | .land =>
    match (step w.call .answered).2, w.reply with
    | .apply, some r => w.land r
    | _, _ => w
  | .edit files => { w with box := { w.box with files } }
  | .mark => { w with checkpoint := w.box }
  | .crash =>
    { w with
      call := (step w.call (.restarted w.checkpoint.read)).1
      box := w.checkpoint
      crashes := w.crashes + 1 }

/-- What holds after every move. -/
structure Fine (w : World Path Content) : Prop where
  /-- Nothing went out before the intent. -/
  fresh : w.call.stored = .none →
    (w.call.phase = .idle ∨ w.call.phase = .based) ∧ w.runs = 0 ∧ w.inflight = false
  early : w.call.phase = .idle ∨ w.call.phase = .based → w.call.stored = .none
  sent : w.call.phase = .sent → w.inflight = true ∧ w.call.stored = .intent
  ran : w.call.phase = .ran → w.call.stored = .intent
  saved : w.call.phase = .saved → w.call.stored = .result ∧ w.call.outcome = .none
  landed : w.call.phase = .landed → w.call.stored = .result ∧
    (w.call.outcome = .ok ∨ w.call.outcome = .conflict)
  unknown : w.call.phase = .unknown ↔ w.call.outcome = .unknown
  interrupted : w.call.stored = .interrupted ↔ w.call.phase = .unknown
  once : w.runs + (if w.inflight then 1 else 0) ≤ 1
  reply : w.call.phase = .ran ∨ w.call.stored = .result → w.reply.isSome ∧ w.runs = 1
  read : w.call.phase ≠ .unknown → w.box.read = w.call.outcome
  lost : w.call.phase = .unknown → w.box.read = .none
  kept : w.checkpoint.read ≠ .none → w.call.stored = .result ∧
    (w.checkpoint.read = .ok ∨ w.checkpoint.read = .conflict)
  whole : w.box.hand = true ↔ w.box.read = .ok
  wholeKept : w.checkpoint.hand = true ↔ w.checkpoint.read = .ok
  open_ : w.call.phase ≠ .landed → w.call.phase ≠ .unknown → w.call.outcome = .none

/-- A cell that has not reached its call. -/
def start (files : Path → Content) : World Path Content :=
  { box := { files }, checkpoint := { files }, base := files }

theorem fine_start (files : Path → Content) : Fine (start files) := by
  constructor <;> simp [start]

theorem fine_pass {w : World Path Content} (f : Fine w) : Fine (w.move .pass) := by
  obtain ⟨⟨phase, outcome, stored⟩, box, checkpoint, base, reply, inflight, runs, crashes⟩ := w
  obtain ⟨f1, f2, f3, f4, f5, f6, f7, f8, f9, f10, f11, f12, f13, f14, f15, f16⟩ := f
  simp only at *
  cases phase <;> constructor <;> simp_all [move, step] <;> grind

theorem fine_intent {w : World Path Content} (f : Fine w) : Fine (w.move .intent) := by
  obtain ⟨⟨phase, outcome, stored⟩, box, checkpoint, base, reply, inflight, runs, crashes⟩ := w
  obtain ⟨f1, f2, f3, f4, f5, f6, f7, f8, f9, f10, f11, f12, f13, f14, f15, f16⟩ := f
  simp only at *
  cases phase <;> constructor <;> simp_all [move, step] <;> grind

theorem fine_run {w : World Path Content} (f : Fine w) (tree : Path → Content) : Fine (w.move (.run tree)) := by
  obtain ⟨⟨phase, outcome, stored⟩, box, checkpoint, base, reply, inflight, runs, crashes⟩ := w
  obtain ⟨f1, f2, f3, f4, f5, f6, f7, f8, f9, f10, f11, f12, f13, f14, f15, f16⟩ := f
  simp only at *
  cases phase <;> constructor <;> simp_all [move, step] <;> grind

theorem fine_save {w : World Path Content} (f : Fine w) : Fine (w.move .save) := by
  obtain ⟨⟨phase, outcome, stored⟩, box, checkpoint, base, reply, inflight, runs, crashes⟩ := w
  obtain ⟨f1, f2, f3, f4, f5, f6, f7, f8, f9, f10, f11, f12, f13, f14, f15, f16⟩ := f
  simp only at *
  cases phase <;> constructor <;> simp_all [move, step] <;> grind

theorem fine_edit {w : World Path Content} (f : Fine w) (files : Path → Content) : Fine (w.move (.edit files)) := by
  obtain ⟨⟨phase, outcome, stored⟩, box, checkpoint, base, reply, inflight, runs, crashes⟩ := w
  obtain ⟨f1, f2, f3, f4, f5, f6, f7, f8, f9, f10, f11, f12, f13, f14, f15, f16⟩ := f
  simp only at *
  cases phase <;> constructor <;> simp_all [move] <;> grind

theorem fine_mark {w : World Path Content} (f : Fine w) : Fine (w.move .mark) := by
  obtain ⟨⟨phase, outcome, stored⟩, box, checkpoint, base, reply, inflight, runs, crashes⟩ := w
  obtain ⟨f1, f2, f3, f4, f5, f6, f7, f8, f9, f10, f11, f12, f13, f14, f15, f16⟩ := f
  simp only at *
  cases phase <;> constructor <;> simp_all [move] <;> grind

theorem fine_crash {w : World Path Content} (f : Fine w) : Fine (w.move .crash) := by
  obtain ⟨⟨phase, outcome, stored⟩, box, checkpoint, base, reply, inflight, runs, crashes⟩ := w
  obtain ⟨f1, f2, f3, f4, f5, f6, f7, f8, f9, f10, f11, f12, f13, f14, f15, f16⟩ := f
  simp only at *
  cases stored <;> constructor <;> simp_all [move, step, restart] <;> grind

theorem fine_land {w : World Path Content} (f : Fine w) : Fine (w.move .land) := by
  obtain ⟨⟨phase, outcome, stored⟩, box, checkpoint, base, reply, inflight, runs, crashes⟩ := w
  obtain ⟨f1, f2, f3, f4, f5, f6, f7, f8, f9, f10, f11, f12, f13, f14, f15, f16⟩ := f
  simp only at *
  simp only [move, step]
  split
  · simp only [land]
    split <;> (constructor <;> simp_all [step] <;> grind)
  · constructor <;> assumption

theorem fine_move {w : World Path Content} (f : Fine w) :
    ∀ m : Move Path Content, Fine (w.move m)
  | .pass => fine_pass f
  | .intent => fine_intent f
  | .run tree => fine_run f tree
  | .save => fine_save f
  | .land => fine_land f
  | .edit files => fine_edit f files
  | .mark => fine_mark f
  | .crash => fine_crash f

/-- The world after any moves in any order. -/
noncomputable def play (files : Path → Content) (moves : List (Move Path Content)) :
    World Path Content := moves.foldl move (start files)

theorem fine_play (files : Path → Content) (moves : List (Move Path Content)) :
    Fine (play files moves) := by
  have go : ∀ (moves : List (Move Path Content)) (w : World Path Content), Fine w →
      Fine (moves.foldl move w) := by
    intro moves
    induction moves with
    | nil => exact fun _ f => f
    | cons m _ ih => exact fun w f => ih _ (fine_move f m)
  exact go moves _ (fine_start files)

/-! ## The laws -/

variable (files : Path → Content) (moves : List (Move Path Content))

/-- G1: the command runs at most once, and one that succeeded or conflicted ran. -/
theorem runs_once : (play files moves).runs ≤ 1 ∧
    ((play files moves).call.outcome = .ok ∨ (play files moves).call.outcome = .conflict →
      (play files moves).runs = 1) := by
  have f := fine_play files moves
  exact ⟨by have := f.once; omega, by have := f.reply; have := f.landed; have := f.open_; grind [Fine]⟩

/-- G2: the cell reads an outcome only once the journal holds it. -/
theorem saved_first :
    ((play files moves).call.outcome = .ok ∨ (play files moves).call.outcome = .conflict →
      (play files moves).call.stored = .result) ∧
    ((play files moves).call.outcome = .unknown → (play files moves).call.stored = .interrupted) := by
  have f := fine_play files moves
  exact ⟨by have := f.landed; have := f.open_; grind [Fine], fun h => f.interrupted.2 (f.unknown.2 h)⟩

/-- G3: the command's changes are in the files exactly when the cell read success, whichever
checkpoint a restart restores. -/
theorem whole : (play files moves).box.hand = true ↔ (play files moves).call.outcome = .ok := by
  have f := fine_play files moves
  have := f.whole; have := f.read; have := f.lost; have := f.unknown
  grind

/-- A command whose outcome is unknown stays so: no later move runs it or lands it. -/
theorem unknown_stays {w : World Path Content} (f : Fine w) (h : w.call.outcome = .unknown)
    (m : Move Path Content) : (w.move m).call.outcome = .unknown := by
  have := f.unknown; have := f.interrupted
  cases m <;> simp only [move, step, restart, land] <;> grind

/-- G3, G4: a landing changes the files as `merge` states, or not at all. -/
theorem lands_whole (w : World Path Content) :
    (w.move .land).box.files = w.box.files ∨ ∃ r files, w.reply = some r ∧
      merge r.base r.tree w.box.files = some files ∧ (w.move .land).box.files = files := by
  simp only [move, land]
  grind

/-- G4: no landing takes away an edit that the cell made after the base. -/
theorem newer_edit_stays (w : World Path Content) {r : Reply Path Content} (h : w.reply = some r)
    {p : Path} (newer : w.box.files p ≠ r.base p) : (w.move .land).box.files p = w.box.files p := by
  rcases lands_whole w with e | ⟨r', files, h', m, e⟩
  · rw [e]
  · rw [e]; cases h.symm.trans h'; exact merge_keeps_newer m newer

/-! ## G5: every call ends -/

/-- The steps that the brain and the hand still owe the call. -/
def rank (w : World Path Content) : Nat :=
  match w.call.phase with
  | .idle => 5 | .based => 4 | .sent => 3 | .ran => 2 | .saved => 1 | .landed | .unknown => 0

/-- The step that the call waits for, with the tree that the command would leave. -/
def owed (w : World Path Content) (tree : Path → Content) : Option (Move Path Content) :=
  match w.call.phase with
  | .idle => some .pass | .based => some .intent | .sent => some (.run tree)
  | .ran => some .save | .saved => some .land | .landed | .unknown => none

/-- A call that has not ended always waits for one step, and that step brings the end nearer. -/
theorem owed_progresses {w : World Path Content} (f : Fine w) (tree : Path → Content) :
    (owed w tree = none ∧ (w.call.outcome = .ok ∨ w.call.outcome = .conflict ∨
      w.call.outcome = .unknown)) ∨
    ∃ m, owed w tree = some m ∧ rank (w.move m) < rank w := by
  have := f.sent; have := f.reply; have := f.saved; have := f.landed; have := f.unknown
  cases h : w.call.phase <;> simp_all [owed, rank, move, step]
  · cases held : w.reply with
    | none => simp_all
    | some r => cases e : merge r.base r.tree w.box.files <;> simp_all [land, step]

/-- No other step of the brain, the cell or the hand takes the call back. Only a crash does. -/
theorem rank_falls (w : World Path Content) {m : Move Path Content} (h : m ≠ .crash) :
    rank (w.move m) ≤ rank w := by
  cases m with
  | crash => exact absurd rfl h
  | _ => cases p : w.call.phase <;> grind [move, step, land, rank]

/-- A crash costs at most five steps, whatever the checkpoint held, so a call ends within five
owed steps of the last crash. -/
theorem crash_bounded (w : World Path Content) : rank (w.move .crash) ≤ 5 := by
  simp only [rank]; split <;> omega

end World

/-! ## The executable model

`lean --run Delegate.lean CASES` reads one case per line, the events in order. It prints each plan
and the state after it, and `tests/labs/delegate_model_lab.zig` compares them with the Zig core's. -/

def last {α : Type} [Repr α] (x : α) : String := (reprStr x).splitOn "." |>.getLast!

def renderPlan : Plan → String
  | .none => "none"
  | .write_base => "write_base"
  | .send => "send"
  | .save => "save"
  | .answer => "answer"
  | .apply => "apply"
  | .settle outcome => s!"settle {last outcome}"
  | .interrupt => "interrupt"

def readEvent : String → Option Event
  | "pass" => some .pass
  | "stored_intent" => some .stored_intent
  | "replied" => some .replied
  | "stored_result" => some .stored_result
  | "answered" => some .answered
  | "committed" => some (.applied true)
  | "conflict" => some (.applied false)
  | "restarted_none" => some (.restarted .none)
  | "restarted_ok" => some (.restarted .ok)
  | "restarted_conflict" => some (.restarted .conflict)
  | _ => none

def answer (line : String) : String := Id.run do
  let mut s : State := {}
  let mut out := ""
  for token in (line.splitOn " ").filter (· ≠ "") do
    let some e := readEvent token | return s!"bad event {token}"
    let (next, plan) := step s e
    s := next
    out := out ++ s!"{renderPlan plan} {last s.phase} {last s.outcome} {last s.stored};"
  return out

def main (args : List String) : IO Unit := do
  let [path] := args | throw (IO.userError "usage: lean --run Delegate.lean CASES")
  let out ← IO.getStdout
  for line in (← IO.FS.lines path) do
    out.putStrLn (answer line)
